# AI Survivor — AI companion for Don't Starve Together

[Original Portuguese README](README.pt-BR.md)

A Claude-controlled survivor that joins the server as a real player, plays alongside you, and talks through in-game chat.

> English translation of the original project README. Commands, configuration keys, API routes, identifiers, and literal log messages retain their original spellings. Version-specific implementation claims, measurements, and prices are the original author's reports, not newly verified results.

## Architecture

```
  Your PC                      Bot (PC with GPU)             Network
  ┌──────────────┐              ┌──────────────────┐
  │ DST client   │              │ DST client       │
  │ (you play)   │              │ + ai_survivor mod│
  └──────┬───────┘              └────┬────────┬────┘
         │                           │        │ HTTP /plan
         └───────────┬───────────────┘        ▼
                     ▼                  ┌───────────┐
          <IP-DO-SERVIDOR> (Cluster_1)    │  bridge   │──► Claude API
          dedicated server, NO mod       │  (Python) │
                                        └───────────┘
```

The dedicated server **does not change at all**. The mod is client-side and runs only on the bot's client. The LLM is a planner: it returns an intent (`chop`, `follow`, `attack`...) and the Lua behavior tree handles pathfinding, aiming, and timing.

## Prerequisites

1. **A second DST license / second Klei account.** Two sessions using the same account disconnect each other. There is no workaround.
2. **A machine with a GPU for the bot's client.** This can be your own PC running two instances (DST is lightweight at 640x480 with minimum settings), or a second PC. The original author's server at `<IP-DO-SERVIDOR>` is unsuitable: four cores, no GPU, and already running production services.
3. A Claude API key (`ANTHROPIC_API_KEY`) or `ant auth login`.

## Installation

### 1. Bridge (on your machine)

```bash
cd bridge
python3 -m venv .venv && . .venv/bin/activate
pip install -r requirements.txt
export ANTHROPIC_API_KEY=sk-ant-...
uvicorn server:app --host 0.0.0.0 --port 8777
```

To use OpenRouter (including `:free` models) or local Ollama instead of the Claude API, see **Provider and cost** below.

Test: `curl localhost:8777/health`

### 2. Mod (on the bot's client)

Copy `mod/ai_survivor/` to DST's mods directory:

- Linux: `~/.steam/steam/steamapps/common/Don't Starve Together/mods/ai_survivor/`
- Windows: `C:\Program Files (x86)\Steam\steamapps\common\Don't Starve Together\mods\ai_survivor\`

Edit `mod/ai_survivor/config.lua` and point `bridge_url` to the IP address of the bridge machine (e.g. `http://192.168.1.50:8777`). Set `leader_name` to your exact in-game nickname.

Enable the mod in the bot client's Mods menu. **Do not enable it in your own client.**

### 3. Join the game

Connect both clients to `<IP-DO-SERVIDOR>` (Cluster_1). The bot says "companion online" in chat when its loop starts.

## Running the bot client without a window (headless)

There is no official headless client: Klei only compiles the `nullrenderer` for the **server**. The real client can, however, run inside Xvfb with software OpenGL, no window, and no GPU.

```bash
./run_bot_headless.sh login      # ONCE, with a window: log into the bot account
./run_bot_headless.sh            # 854x480, llvmpipe, dummy audio
./run_bot_headless.sh ver        # view display :99 via VNC
RES=1280x720x24 ./run_bot_headless.sh
```

### The bot needs its own Steam account

This is not a design choice but the combination of three constraints: Steam won't run the same game twice on one account; the DST server rejects two players with the same KU ID; and the installed binary is `dontstarve_steam_x64`, the Steam build that initializes `steamclient` to validate the license.

### How authentication actually works

There are two linked identities. It is useful to know which is which. From the log of an actual connection:

```
cliente:   SteamID: 7656119XXXXXXXXXX
cliente:   [Steam] Auth Session Ticket requested... -> Got Auth Session Ticket
cliente:   [200] Account Communication Success
cliente:   Logging in as KU_XXXXXXXX
servidor:  Client authenticated: (KU_XXXXXXXX) <nick>
servidor:  [Steam] Authenticated host '7656119XXXXXXXXXX'
servidor:  [ClientObject] Initialized (authenticated):
             userid=KU_XXXXXXXX netid=7656119XXXXXXXXXX admin=1
```

Steam issues a signed session ticket, Klei exchanges it for a **KU ID**, and the server validates both ends. It records `userid` (KU) and `netid` (SteamID), checking the SteamID directly with Steam.

Three practical consequences:

- **The KU ID is the in-game identity.** Saves and the admin list use it as their index (`[Shard] Read save location file for (KU_XXXXXXXX)`).
- **New Steam account -> new SteamID -> new KU ID.** This is what makes the bot a separate player with its own inventory and save, able to connect at the same time as you.
- **There is no shortcut through the server.** It never receives a password or reusable player token. The ticket is signed by Steam and expires. The server disk retains the nickname in logs and KU ID, an identifier rather than a credential. Its `cluster_token.txt` is a **server** token issued to the cluster owner's account.

The author's recommended approach: DST purchases on Steam include a **second giftable copy** in the inventory. Create a new Steam account, gift it the game, and run `./run_bot_headless.sh login` with it. The bot gains its own identity and can play alongside you.

### Isolated HOME

`BOT_HOME` (default `~/bot-home`) allows the second Steam account to run without disconnecting the person playing on that machine. The game's 4.1 GB is shared via symbolic links rather than duplicated. The bot directory occupies about 20 KB plus the Steam runtime.

To VALIDATE headless mode before obtaining the second account:

```bash
BOT_HOME="$HOME" ./run_bot_headless.sh
```

This reuses your cached Steam credential without copying anything. You must close your existing DST session first (the script checks and refuses otherwise). It establishes whether Xvfb, the mod and auto-connect work; it cannot test `follow`, which requires two players in the world.

### Auto-connect

DST **has no command-line argument for connecting to an IP**, and nobody inside Xvfb can click Play. Without auto-connect the headless client starts and stops at the menu. `scripts/ai/autoconnect.lua` solves this: at the menu it asks the bridge (`GET /connect`) where to go and calls `c_connect`, which works only outside a match (`consolecommands.lua:477` checks `InGamePlay`). On a normal human-operated client this does not trigger when already in the game because `InGamePlay()` is already true.

The address and password reside in `~/.config/secrets/dst.env` (mode 600), never in a mod file that gets copied, versioned and read by other code. The bridge only returns a destination when started like this:

```bash
AI_SURVIVOR_AUTOCONNECT=1 ./bridge/run_openrouter.sh
```

Without that switch, `GET /connect` returns a null destination. An ordinary bridge will not pull somebody's client into a server.

### Joining alone and returning after death

Connecting is not enough: on joining, and EVERY TIME the bot dies, the game returns to character selection. Nobody can click inside Xvfb. Without handling this, the bot would die once and never return.

Three details, each discovered through failed attempts:

**Use `SendSpawnRequestToServer`, not `SendLobbyCharacterRequestToServer`.** The second only applies to modes that wait for all players (Forge, Gorge). `lobbyscreen.lua` calls it inside `if GetGameModeProperty("lobbywaitforallplayers")`. In Survival and Endless the route is `StartGame` -> `OnUserPickedCharacter` -> `SendSpawnRequestToServer` (`mainfunctions.lua:2027`). The server simply ignores the other request: 50 attempts, no effect, no error.

**The test for "I'm already playing" is `ThePlayer ~= nil`, not `InGamePlay()`.** `InGamePlay()` is already true on the character selection screen, which is part of the match. With the wrong check, the code concluded that it was playing while the server counted zero players, and remained idle indefinitely.

**Two screen hooks, not one.** When the world loads, the game unloads all Lua (`lua_close` / `ReleaseAll` in client_log), and the auto-connect task dies with `TheGlobalInstance`. After death it goes straight to the lobby, bypassing the menu. The mod therefore activates on both `screens/redux/multiplayermainscreen` **and** `screens/redux/lobbyscreen`.

The chosen character comes from `character` in `config.lua`.

### Enabling the mod without the menu

Inside Xvfb, no one can enable the mod in the Mods menu. The script adds `ForceEnableMod("ai_survivor")` to `mods/modsettings.lua`, exactly the development use recommended in Klei's own comment in that file.

### Two useful things to know

1. **Headless means software rendering.** Xvfb has no DRM backend, so GL inside it is always llvmpipe, even on a machine with a GPU. The author's laptop reported llvmpipe with OpenGL 4.6, well above the approximately 2.1 DST requires.
2. **It can run on the VPS, but do not do it on the author's production host.** With no GPU needed, the client could fit on `<IP-DO-SERVIDOR>`, which has four cores and already runs other services and the DST server itself. Software rendering would compete with production for CPU.

## Required validation before relying on this

Two things in the code had not yet been tested against a running game when this section was written:

**a) `TheSim:QueryServer` exists and performs POST.** It is the only network exit from DST's Lua sandbox. In the game console (`ctrl+F1`):

```lua
TheSim:QueryServer("http://SEU_IP:8777/health", function(r,ok,code) print(ok, code, r) end, "GET")
```

If it does not work, plan B is `TheSim:SetPersistentString` writing to `~/.klei/DoNotStarveTogether/client_save/` and the bridge monitoring the file with inotify. The alternative adds about one second of latency.

**b) RPC names.** In the console:

```lua
for k,v in pairs(RPC) do print(k) end
```

Confirm `LeftClick` and `UseItemFromInvTile`. If they differ, only `scripts/ai/executor.lua` changes.

### Solo test with your own account

You do not need the second account to validate the pipeline. Log in with yours, enable the mod and let it pilot your character while you watch:

```bash
./run_bot_headless.sh                 # or launch normally through Steam
x11vnc -display :99 -localhost -nopw  # to view the screen
```

In `config.lua`, set `leader_name = nil` during the solo test. With you as the bot, there is no leader to follow and every `follow` action would become a silent no-op.

The solo test covers perception, HTTP communication with the bridge, intent, action execution, chat, reflexes and quota protection. It does not cover two simultaneous clients.

**Do not log into DST using the same account on two machines.** Steam permits multiple logins, but only one game session per account: the second login disconnects the first.

## Provider and cost

The bridge supports three backend types. Choose through environment variables. The following prices, catalog names and limits are preserved from the original author's documentation; check your provider's current information before relying on them.

### Claude API (default)

```bash
export ANTHROPIC_API_KEY=sk-ant-...
export AI_SURVIVOR_MODEL=claude-opus-5-5   # or claude-sonnet-5-5 / claude-haiku-5-5
```

| Model | Estimated cost |
|---|---|
| Opus 5.5 (default) | ~US$3–5/hour |
| Sonnet 5.5 | ~US$1.50–2.70/hour |
| Haiku 5.5 | ~US$0.15/hour |

Native structured outputs, prompt caching (90% cheaper when rereading a stable prompt), and server-side refusal fallback.

### OpenRouter, including free models

```bash
./bridge/run_openrouter.sh
```

The key loads automatically from `~/.config/secrets/openrouter.env` (the machine's secrets convention, mode 600). `OPENROUTER_API_KEY` in the environment also works and takes precedence.

The script sets `AI_SURVIVOR_PROVIDER=openai`, the model, and the quota.

**Automatic model rotation.** An OpenRouter `:free` model can fail for two reasons outside your control: the provider's shared pool saturates (429 `upstream_provider_shared_pool`), or a response frequently comes back empty. The bridge handles both by switching models:

- Five free models with structured outputs in the fallback list.
- The last successful model becomes the preferred one (`_preferred`) and is tried first.
- `max_retries=1` in the SDK: persisting with a saturated model costs three requests.
- Empty responses also count as a bad model, with a two-attempt budget.
- `GET /health` reports `model_ativo` and the `fallbacks` list.

Free limits reported by the author: 20 requests/minute, 50/day without credit, **1,000/day** for anyone who has purchased US$10 in credits. With `plan_interval = 15`, that is about 240 calls/hour or four hours of play per day. To switch models: `AI_SURVIVOR_MODEL=minimax/minimax-m3.1-flash:free ./bridge/run_openrouter.sh`.

See which models are free **now** (they rotate without notice):

```bash
python3 bridge/list_free_models.py
```

Prefer one with `structured=sim`. Otherwise the bridge asks for JSON in the prompt and relies on the tolerant parser, which works but is more error-prone.

**The request limit is the problem, not the model.** For `:free` models:

| Limit | Meaning |
|---|---|
| 20 req/min | OK: the loop makes about four |
| 50 req/day (never purchased credit) | About five minutes of play; impractical |
| **1,000 req/day** (purchased US$10 at some point, permanent) | The author's case |

`config.lua` already targets this quota: `plan_interval = 15` gives about four calls/minute, 240/hour, or **four hours of play per day**. To extend play time, raise `plan_interval` and let the reflexes in `scripts/ai/reflex.lua` handle survival.

Three things protect the quota:

1. `plan_interval = 15` in `config.lua`: base rate.
2. `min_plan_gap = 5`: hard minimum; nothing calls the planner sooner, not even chat requests.
3. `AI_SURVIVOR_DAILY_LIMIT=950` in the bridge: rolling 24-hour window. Once exceeded, `/plan` returns `follow` without accessing the network; the bot survives using reflexes alone. Check balance with `curl localhost:8777/health` (`quota_left`).

Other players' chat does not consume quota: only a message from `leader_name` or containing `chat_trigger` (default `ada`) triggers immediate replanning.

Paid OpenRouter models have no published cap in the original author's account, and inexpensive ones cost cents per hour.

### Local Ollama: genuinely free, without a request limit

```bash
export AI_SURVIVOR_PROVIDER=openai
export AI_SURVIVOR_BASE_URL=http://localhost:11434/v1
export AI_SURVIVOR_MODEL=qwen3:8b
```

No key, no cap, no external network. The cost is VRAM: a quantized 8B model takes roughly 5–6 GB, and the bot's DST client uses the same GPU. With 12 GB or more they can coexist; below that, run Ollama on another machine on the network.

Choosing among ten actions every 25 seconds is an easy task for an 8B model according to the author.

## Laboratory world

Testing survival logic in the real world is expensive: death costs inventory, winter arrives, and every bot mistake becomes a real problem for the people playing there. `test_server.sh` starts a laboratory world in place of Cluster_1.

**The two do not run together.** The author's network firewall only allows Cluster_1's ports, so the laboratory uses exactly the same ones (10999 / 27018 / 8768 / 10995) and the same `cluster_token.txt`. The switch is orchestrated:

```bash
./test_server.sh start    # save and stop Cluster_1, start the laboratory (~35 s)
./test_server.sh status   # show which server is running
./test_server.sh stop     # stop the laboratory, restart Cluster_1
```

`start` sends `c_save()` and then `c_shutdown()` to both Cluster_1 shards before stopping them. `c_shutdown()` without arguments saves on its own, falling through to `ShardGameIndex:SaveCurrent(Shutdown, true)`, as read in `scripts/consolecommands.lua`. The earlier `c_save()` is intentionally redundant because the author's other world is more than a thousand days old.

Check `./test_server.sh status` before playing in the real world. If the laboratory is running, Cluster_1 is stopped.

The client connects to the usual address (`<IP-DO-SERVIDOR>:10999`) with the same Cluster_1 password. In the server list its name is **AI Survivor Lab**. Since it actually registers online (`Server registered via geo DNS`), you can join through the list without `c_connect`.

### What the world includes and excludes

No night (`day = "onlyday"`), enemies, bosses, weather events, or hunting events. Rabbits, moleworms, butterflies and birds are present and do not fight back. Resources are set to `often` and regrowth to `always`.

**Cold and heat damage remain enabled on purpose**, because warming up and cooling down are exactly what the bot needs to learn. Control comes from commands, not from disabling the system.

Death does not disrupt tests: `ghostenabled = none` (direct respawn) and `healthpenalty = none`.

Approximately 110 keys in `worldgenoverride.lua` were read from the installed server's `scripts/map/customize.lua`. This matters because incorrect keys are **silently ignored**. The game itself performs a sanity check at boot and complains in its log (`WARNING! Found override 'x', but this doesn't match any known option`). Check it after editing.

### Controlling the scenario

```bash
./test_server.sh fome 20          # trigger eat
./test_server.sh vida 30          # trigger the escape reflex
./test_server.sh temp -5          # freezing: test warming up
./test_server.sh temp 75          # overheating: test cooling down
./test_server.sh estacao winter   # actual cold from the season
./test_server.sh spawn rabbit 3   # risk-free hunting
./test_server.sh spawn spider 2   # danger, when deliberately testing it
./test_server.sh give axe
./test_server.sh onde             # bot position and status
./test_server.sh curar
./test_server.sh fogueira 8       # LIT campfire eight units away
./test_server.sh guardiao on      # prevent death during the test
./test_server.sh cmd '<lua>'      # any command in the server console
```

Commands reach the server console through `screen -X readreg` + `paste`, not `screen -X stuff`: the text passes through SSH, sudo and screen, each of which reinterprets quotes, parentheses and accents. Reading from a file keeps the Lua intact. For the same reason remote commands go through a Bash **stdin**; the user's shell is fish, and the server path includes an apostrophe (`Don't Starve Together Dedicated Server`) that breaks nesting.

> The existing `dont_starve_server_start.sh` on the author's host (in `/home/steam`) does the same startup, but is interactive (a menu using `read`), so it is unsuitable for automation. Beware option 6: `killall screen` kills all the steam user's screens at once without saving. Here each stop goes through `c_shutdown()` and targets a screen by name.

## Hot reload: changing code without closing the game

The test cycle used to be edit, install, close DST, open it, log in, connect, leave the ESC menu: about three minutes per attempt. Now:

```bash
vim mod/ai_survivor/scripts/ai/executor.lua
./install_mod.sh        # the game reloads within three seconds
```

How it works: the bridge exposes `GET /dev` with the latest mtime of the **installed** Lua files, and the mod checks every three seconds. When it changes, the mod reloads modules from disk using `kleiloadlua` + `setfenv`, exactly as the game's `modimport` does (`scripts/mods.lua:345`). Code does not travel over HTTP; the bridge only indicates a change.

The safety net is in `kleiloadlua` itself: it returns a **string** for a syntax error and a function when it compiles successfully. Broken files never run, the previous module stays active, and the log shows where the error is. Reloading clears module state (current intent, locked target), which is desirable: the next tick plans again from scratch.

`modmain.lua` and `devreload.lua` are not on the list; modifying them still requires restarting the game. `config.lua` is included, so `plan_interval` and `leader_name` change live.

Disable this with `dev_reload = false` in `config.lua` for a bot in actual use. The risk is not the query cost but an unfinished edit going live.

## Monitoring the bot in real time

```bash
./watch.py                 # dashboard: live state and latest events
./watch.py --eventos       # streaming log, new lines only
./watch.py --tag exec      # one module only: exec, bridge, reflex, dev
./watch.py --grep fome     # only events with matching text
./watch.py --uma-vez       # print once and exit (good for scripts)
```

Why this exists instead of `tail -f client_log.txt | grep`: DST log writes are buffered, so what you read is always delayed. During development this can make a bug appear fixed (or unfixed) for several seconds. Unstructured text also requires inventing a new regex for every question.

The mod pushes `POST /telemetry` once a second with a snapshot and the events accumulated since the last send. The bridge serves:

| Route | Returns |
|---|---|
| `GET /state` | Current state, with `idade` in seconds to expose stale telemetry |
| `GET /events?n=30&tag=exec&grep=fome` | Recent, filterable events |
| `GET /last` | The raw snapshot the planner received |

`AISURVIVOR.log` is the single source: everything sent to client_log also feeds telemetry with the same text, so the two never diverge. The queue is limited to 60 events between sends, and the bridge buffer holds 400. When anything is discarded, `eventos_perdidos` appears in state, because silently losing events would be worse than losing events.

Telemetry uses its own channel, separate from the planner. It never takes a plan request's slot or changes its counters.

## A life of its own: memory, purpose and learning

The original design was deliberately simple: one intent at a time, a 30-second horizon, and no past. That is enough for survival but nothing beyond it. Without memory there is no project, and without a project the bot only reacts to the vegetation immediately in front of it.

The cognitive layer lives in the **bridge**, not the mod. This is not just an implementation detail: state there survives a hot reload, character death and reconnection, all of which wipe the Lua side.

### What the bot remembers

`GET /memoria` shows everything. A compact version goes into the prompt with every call. Here is the original example with an English explanation, leaving the real schema and prompt language unchanged:

```
CURRENT GOAL (you chose it yourself on day 12): build a campfire
What you did before, and how it turned out:
  day 14: build torch -> +1 torch, -2 cutgrass, -2 twigs
  day 14: build axe -> +1 axe, -1 twigs, -1 flint
You learned this works: build axe -> axe (2 of 5)
NEVER yielded anything; stop trying: gather deciduoustree (0 of 3)
You cannot build ANYTHING now — materials missing. Gather first: ...
Backpack almost full (1 slot).
Already achieved: tools.
NEXT MILESTONE: fire — build a campfire (cutgrass 3 + log 2)
Explored territory: 4 regions.
Never visited: north (x=-190, z=-370), east (x=-150, z=-330)
```

The mechanisms and what each solves:

**Goal (`goal`).** The planner writes it itself and the bridge keeps it between calls. Without this, it started over every 15 seconds.

**On disk, in `bridge/memoria.json`.** Memory used to live only in bridge RAM. Restarting the bridge to fix a bug erased hours of notes, precisely the part the bot cannot reconstruct: accumulated experience rather than game state. Writes use a 20-second debounce and load at startup. The log `memoria carregada: 14 anotacoes no caderno, 6 marcos` means 14 notebook entries and six milestones loaded.

**Journal with RESULTS.** Every entry compares inventory and attributes before and after. That is the part that matters. A journal of intentions would only list what the bot wanted to do, and repeating intentions is precisely the habit we want to remove. The delta is the only honest feedback that something worked.

**Notebook.** Aggregates by action and target: attempts, successful attempts, and yield. It produces two prompt lists: what works and what has **never** worked. The second is more valuable.

**Progression roadmap.** Stages follow the game's actual order (tools -> fire -> gold -> science machine -> chest -> comfort), detected from possessions and constructions. The prompt always presents the next concrete milestone instead of saying "have a goal."

### Curiosity

The world is divided into 20-unit cells and the bridge marks each one the bot enters. This gives "explored territory: N regions" and, more usefully, directions the bot has **never** traveled, with coordinates ready for `goto`. Without this, "be curious" in a prompt cannot become an action.

### Learning independently rather than receiving the answer

There used to be a hand-written table in the prompt explaining every WX-78 chip. It was removed because that is a cheat sheet, not learning. What remains:

- **The label the game displays.** The official item and chip names. Reading them is perception, not cheating; any player can read them.
- **`inspect`.** Inspecting changes nothing in the world, makes the character speak aloud, and returns the comment to the planner in `falas`. For the thermal chip WX-78 says "NO HUDDLING AROUND ME FOR WARMTH, FLESHLINGS": a clue, not a manual. It is the cheapest learning action.
- **Measuring effects.** The snapshot sends `hp_max`, `fome_max`, and `san_max`, and the notebook records when any changes. Installing a chip and seeing the number increase is the actual evidence of what it does.

### The voice of the world

Two sources had always existed but the author was not reading them:

**`ultima_falha`**: the `actionfailed` event includes `data.reason`, which the game uses to make the character complain aloud (`player_common.lua` -> `GetActionFailString`). The game is explaining WHY it rejected the action. This was missing from every bug in that session: the bot sent an RPC, nothing happened, and neither side said anything.

The executor's own refusals enter the same channel (`recusar()` in `executor.lua`). Previously the reason was only logged: the planner asked for `build firepit` without rocks, the executor said "missing ingredients" to nobody, and the same request came back next cycle.

**`falas`**: the character's automatic speech, captured by wrapping `talker:Say`. These are natural-language reactions to the world: hunger, cold, inspections. Free information, and the planner reads text better than numbers.

## The bot understands the game: crafting, food, crock pot, world

Everything the bot knows about the game comes from the game itself at runtime. No recipe, food or creature table is handwritten. Every such table in this project proved wrong (flint as food, "spoiled food does not harm WX-78," 18 fixed recipes hiding umbrellas and armor).

| Source | Where | What it provides |
|---|---|---|
| Scrapbook (`screens/redux/scrapbookdata.lua`) | `bridge/dados_jogo.py` | 1,883 entries: hunger/health/sanity/spoilage of food, health/damage/loot of creatures, armor, weapons, rain protection, insulation, what each station unlocks |
| `AllRecipes` + builder replica | `scripts/ai/knowledge.lua` | WX-78's 543 recipes, ingredients, technology, menu descriptions, what has been learned and what can be made now |
| `cooking.CalculateRecipe` | `knowledge.lua` | Crock pot dishes possible with current inventory, using the same function as the server |
| `clock:GetTimeUntilPhase` | `perception.lua` | Seconds until dusk, night and day |
| `STRINGS.CHARACTERS.<PERSONAGEM>.ANNOUNCE_*` | `perception.lua` | Recognizes spoken warnings ("SOMETHING IS COMING" = hound wave) |

The Scrapbook is converted once per game version (`scrapbook2json.lua` runs on actual Lua) and cached in `bridge/dados_jogo.json`. The mod sends the recipe catalog once per incarnation (`POST /receitas`).

### What goes into every planning prompt

- `enciclopedia`: what the game says about each item carried or seen (`monstermeat`: hunger +18.8, health -20, sanity -15; roasting produces `cookedmonstermeat`).
- `livro_de_receitas`: what can be crafted now, what is missing for recipes related to the goal, recipes only two ingredients away, and the entire catalog by menu category. About 13,000 characters; expensive in text, cheap in money (US$0.00006 per plan in the author's paid reserve).
- `estacao`: days until the next season, its requirements, recipes that address them from easiest to hardest.
- `luta`: for each nearby creature, hits needed to kill it, how many of its hits the bot can withstand with equipped items, and a verdict.
- `avisos_do_jogo`, `manutencao` (tool near breaking, food near spoiling), `pratos_na_panela`.
- `sentidos`: six senses on the same 0–100 scale — health, hunger, sanity, temperature, dryness and light — with the worst identified. Light falls at DUSK, before night, allowing time to make a fire.

### Verbs

`follow goto gather chop mine attack eat equip fuel cook cookpot dry plant heal drop store take build inspect say idle`. New ones:

- `fuel`: wood on a campfire (wood ignites it: `firepit.lua:52` calls `Ignite`).
- `cook`: on an active fire; `cookpot`: in the crock pot (open, add four items, cook, harvest).
- `dry`: drying rack; `plant`: with `ControllerActionButtonDeploy`.
- `heal`: with an item that has the `healer` component.
- `drop`, `store`, `take`: backpack and chest.
- `build`: for recipes requiring technology, walk to the nearest crafting station.

### Step queue

The planner returns the current step and up to five subsequent ones (`passos`). When the executor finishes a step, the bridge immediately hands it the next without calling the LLM. The LLM returns only when the queue ends, the game rejects a step, a sense becomes urgent, a chat message arrives, or a plan exceeds four minutes. The same failure does not trigger replanning twice.

### Home

The base is the crafting station if present, otherwise the chest, otherwise the fire. Dusk takes the bot back; a full backpack prompts `drop` for rubbish (what the encyclopedia says reduces hunger) or `store` in a chest. Contents seen inside each chest are remembered. As with a player, the game only shows a container's contents to whoever opens it.

### Paid reserve for the brain

When the entire free pool fails on a plan, `~deepseek/deepseek-v4-flash-latest` takes over (5 seconds, US$0.00092 per plan measured with a real snapshot). If that fails, `openai/gpt-oss-20b` is used (cheaper but 23 seconds, beyond the 15-second interval).

**Total cap of US$3.00**, accumulated in `bridge/gasto_pago.json`. Once reached, it switches off permanently. `AI_SURVIVOR_PAID_USD_MAX` and `AI_SURVIVOR_PAID_MODEL` configure it. Spending appears in `/health`, and the journal records paid decisions.

## When the planner stops responding

Free models fail in different ways, each requiring a different reaction. A 20-minute survival test ended with **15 of 15 unusable responses**: the bot survived the whole time on plan B without any LLM decisions.

| Symptom | Cause | Action |
|---|---|---|
| `RateLimitError`, `upstream_provider_shared_pool` | Provider's free pool saturated | Switch models, preferably to a different **provider** |
| `NotFoundError` | Model removed from catalog | Remove it from the list |
| Empty body, `finish_reason=length` | Tokens consumed by REASONING | Increase `max_tokens` |
| Empty body, another `finish_reason` | Provider problem | Switch models |

Pools saturate by **provider**, not model: `gemma-4-31b` and `gemma-4-26b-a4b` fail together because both are Google AI Studio. A fallback list of four models from one provider is no fallback at all.

To find what is responding now:

```bash
python3 bridge/list_free_models.py      # which free models exist today
```

And an actual response test, which is what matters:

```python
r = cli.chat.completions.create(model=m, max_tokens=120,
        messages=[{"role":"system","content":"Responda SO com JSON."},
                  {"role":"user","content":'Devolva {"ok":true}'}])
print(r.choices[0].message.content, r.choices[0].finish_reason)
```

The example messages mean “Reply only with JSON” and “Return {\"ok\":true}”; the original literal test input is retained.

Two mistakes kept the author's planner dead for 20 minutes, even with models available:

1. **Stuck `_preferred`.** The preferred model stayed fixed on one always returning empty, and both budgeted attempts went to it. Rotation existed but did not rotate. Now the preferred model is released on the first unusable response.
2. **The default pointed to the worst model.** `run_openrouter.sh` started with `gemma-4-31b`, the model constantly returning 429, always first in the queue.

### Plan B: survival without the planner

`_plano_b()` in the bridge decides from the snapshot without an LLM. It does not try to be clever; it tries to stay alive in the order in which things kill:

1. Eat if hungry and real food is in the backpack.
2. Critical temperature: stay still and let the mod's reflex act.
3. Gather the nearest actionable resource that is not a creature.
4. Nothing nearby: walk to a never-visited region.

With a full backpack it returns `idle`, since gathering would be refused. Insisting once caused a loop repeatedly requesting the same ground item.

The previous fallback was `follow`, which in a leaderless world **does nothing**. The bot stood still for minutes while hunger fell. A fallback that does not act is worse than none because it conceals the problem.

## Costly pitfalls

Everything below was discovered through testing, rather than reading documentation. Each item cost the original author at least one session — and in total, three characters.

**`DoAction(buffaction)` does not notify the server.** On a predicting client it only calls `locomotor:PreviewAction()`. The buffaction's `preview_cb` sends the RPC, and whoever CREATED the action sets that callback: `DoActionButton` sets its own, `OnLeftClick` sets its own. The buffaction returned from `GetActionButtonAction(target)` is raw, with no callback. The result: the client played the gathering animation while the resource remained intact on the server, and the character became **stuck** in `doshortaction` with `CanLocomote=false`, unable to move or act — even for a human. Sending the server to `idle` does not fix it because the stuck state is local. See `E.act_on` and `E.unstick` in `executor.lua`.

**A manually assembled action code is silently discarded.** `RPC.UseItemFromInvTile` with `ACTIONS.EAT.code` on an item that does not accept EAT sends the RPC, but nothing happens and neither side logs anything. The planner requested "eat" every 15 seconds as hunger fell. Ask the game what actions exist (`playeractionpicker:GetInventoryActions`) and execute one of them.

**A fire in the snapshot without fire state = 45 wasted plans.** The bot spent three and a half hours standing **1.1 units from an extinguished firepit with 0% fuel**, in rain at 11 degrees, repeating `goto firepit`. There were 45 notebook entries, all marked successful. Nothing in the snapshot distinguished a burning fire from a dead one. The planner reasoned correctly ("I need to stay near the firepit to warm up") about a world it could not see, and the temperature reflex ran to the same dead fire. This is the same pattern as the missing `edible` and `workable` tags: blindness produces no error, just absurd decisions.

The tags belong to the game and **reach the client**. `burnable.lua` calls `AddOrRemoveTag("fire", burning)`, and client-side `componentactions.lua` chooses actions with them:

| Tag | Meaning |
|---|---|
| `fire` | Currently burning (`acesa` in snapshot) |
| `canlight` | Extinguished and can be lit |
| `fueldepleted` | Out of fuel |
| `BURNABLE_fueled` | Accepts wood (`aceita_lenha`) |

**There is no separate action to light a fire without a torch: adding wood lights it.** `firepit.lua:52` (`onfuelchange`) calls `burnable:Ignite()` when the fuel section rises and the fire is not burning. Thus `ADDFUEL` solves both problems at once. That is why the vocabulary gained `fuel` rather than `light`.

**And fueling is not always `ADDFUEL`.** In rain the game switches to `ADDWETFUEL` (`componentactions.lua:1314`, `inst:GetIsWet()`). Asking for the wrong one silently loses the RPC, the same trap as constructing action codes by hand. The game chooses through `GetUseItemActions(target, item)`. Measured after correction: `twigs -> ADDWETFUEL em firepit` and on the server fuel 0% -> 4%, `IsBurning() = true`.

**An inventory item used on a target needs an explicit target in its RPC.** The client path (`PlayerController:DoControllerUseItemOnSceneFromInvTile`) sends the RPC **without** a target. A controller user is aiming, and the server resolves the aim. The bot has no aim, but the RPC accepts target (`networkclientrpc.lua:773`, `optentity(target)`), and that is how `RemoteControllerUseItemOnSceneFromInvTile` sends it. See `E.use_item_on`.

**The mod environment has no `next`, `unpack` or `pcall`.** `CreateEnvironment` (`mods.lua`) gives the mod only `pairs ipairs print math table type string tostring require Class TUNING GLOBAL`, without a fallback metatable. A bare `next(t)` fails at runtime; it must be `GLOBAL.next`. A function declared without `local` becomes a mod global. On the server `strict.lua` rejects it (the guardian failed three times).

**DST's `json.encode` generates escapes standard JSON rejects.** The 97 KB catalog returned "Invalid \escape" at column 1782: an apostrophe in a menu description becomes `\'`. A regex for "backslash not followed by a valid escape" does not work: it breaks an escaped backslash followed by a letter. The bridge reads escapes in pairs (`_json_tolerante`).

**Connection loss opens a popup waiting for someone to click OK.** `OnNetworkDisconnect` (`mainfunctions.lua:1810`) only returns to the menu through the button. The bot got stuck there inside Xvfb. Auto-connect wraps the function and calls `DoRestart(false)` five seconds later.

**Requesting a character outside the character screen disconnects.** Immediately after death the game itself sends session resumption. The bot's `SendSpawnRequestToServer` arrived at the same time, the server created WX-78, and the client disconnected in the same second. After that `GetIsClient()` remained `true` and the bot requested a character 290 times on a dead connection. Only request with `LobbyScreen` active.

**"Busy" ending an intent is a silent failure.** `use_item_on` returned `false` with the character busy, and `cook`/`fuel` treated the intent as finished — received intent, no effect, no log. Now it returns the reason and the caller retries on the next tick.

**A non-stacking container receives ONE item per RPC.** The crock pot has `acceptsstacks = false`; `MoveInvItemFromAllOfSlot` moves one and returns the remaining stack to the same slot (`container.lua`, "non-stacking container"). Filling the pot requires four RPCs.

**No path is a property of the place, not the entity.** Nine `corn_cooked` were on the other side of water. Marking one at a time cost 12 seconds each, and the bot starved again. Now everything within five units of the stuck target is marked together for ten minutes.

**The learning delta crossed death.** A death/respawn pair overlapped `gather corn_cooked` and the notebook recorded that gathering corn gave +100 health and +53 hunger. The snapshot now includes `encarnacao` (the GUID changes when the game recreates the character); death gets its own journal entry.

**`spoiled_food` is not food: eating it SUBTRACTS 10 hunger and 1 health.** It has `edible_GENERIC` like any food, so tag tests accept it. But `prefabs/spoiledfood.lua:142` uses `TUNING.SPOILED_HUNGER`, which is **-10** (`tuning.lua:2067`), and `SPOILED_HEALTH = -1`. It does not feed a little; it feeds negatively.

This cost a character. At 20 hunger the bot ate rot three times in a row (-30 hunger) with seeds 6.4 units away. The author contributed in two ways: plan B had "last resort: only rot left, eat rot," and the prompt claimed "spoiled food cannot hurt you because you are a robot." That was an invented inference from the character's name. WX-78 actually has `eater:SetIgnoresSpoilage(true)` (`prefabs/wx78.lua:754`): it ignores DETERIORATION, so old meat yields full value. But `spoiled_food` is a separate prefab with its own negative value, applicable to everyone.

Now `perception.lua` no longer marks rot `edible`, the plan B branch is removed, and the prompt gives the number. The opposite also matters: rot **does** serve as fuel (`fuelvalue = SMALL_FUEL`) and fertilizer.

**Almost all food is fire fuel, which is a trap.** `BURNABLE_fuel` is present on logs, twigs and nearly every food, including berries and roasted corn. Unfiltered, `E.abastecer` burns dinner. Now the fuel fallback skips anything marked `edible` and returns a textual refusal ("I only have food and food must not be burned; chop a tree"). This reaches the planner in `ultima_falha`; the planner makes the decision to chop.

Rot is the exception that makes the rule work: because it stopped counting as `edible`, the filter no longer protects it, as intended. `spoiled_food` is first on the fuel list, before logs. Burning trash costs nothing; burning twigs or grass costs the tools and rope they could become. With 77 units in the backpack, the fire was relit without spending materials.

**The `edible` and `workable` tags do not exist.** The game marks by TYPE: `edible_VEGGIE`, `edible_MEAT`, `edible_BERRY` (from `AddTag("edible_"..foodtype)` in components/edible.lua) and `CHOP_workable`, `MINE_workable`. Looking up generic tags returns false for everything without an error. The bot had 44 hunger while carrying 20 berries and six carrots, unaware that they were food. Plan B, which selects food using this flag, saw nothing edible.

**The `workable` tag does not exist.** Each workable entity gets `<ACAO>_workable`: `CHOP_workable` on a tree, `MINE_workable` on a rock. With `"workable"` in the perception filter, trees and rocks NEVER appeared in the snapshot. Only one of 41 entities within radius 30 passed. The misleading side effect was the planner still asking for `chop evergreen` because evergreen appeared in the prompt, inventing a target from the action list without seeing a tree and making the executor look at fault.

**Action codes cannot be taken from a table or the internet.** In `actions.lua`:

```lua
table.insert(ACTION_IDS, k)
v.code = #ACTION_IDS        -- the insertion POSITION
```

The code is an index into a table iterated with `pairs`, which does not guarantee order in Lua. A wiki's list of codes becomes wrong with a game update because inserting an action renumbers the following ones. A bad code manifests as an RPC silently discarded, with no error on either side. Read the code at runtime from the BufferedAction just offered by the game, never from a list.

**Using an inventory item has its own path.** `DoAction` and the replica (`inv:ControllerUseItemOnSelfFromInvTile`) have branches ending in a silent client-side `return`. What works is sending the RPC manually with the actual action code: `RPC.ControllerUseItemOnSelfFromInvTile(code, item, mod_name)` to eat, `RPC.UseItemFromInvTile(code, item, nil, mod_name)` to equip. Before: eight berries, hunger 20, ten `berries -> EAT` events, 45 seconds — stock still eight and hunger down to 12. After: three berries consumed, hunger 20 -> 41.

**Inventory has its own lock.** `inventory_classified._busy`, read by `IsBusy()` before every item use. If stuck, no EAT or EQUIP passes, silently. Persisting locks the character — a different deadlock from the stategraph, requiring both to be cleared.

**"Busy" is not "stuck".** Felling a tree takes several swings and the character legitimately remains `doing` throughout. An automatic unlock checking only `IsDoingOrWorking()` interrupts chopping halfway. The prediction deadlock signature is `doing` **and** `CanLocomote() == false`.

**`strict.lua` rejects a new global.** `_MINHA_VAR = x` in the server console fails with `variable '_MINHA_VAR' is not declared`, and only the print reveals the failure (it does not appear). Store state in an entity field (`TheWorld._lab_guard`). This cost the author three characters: a guardian was announced but never created. Always check the confirmation print rather than the sending of the command.

**`steam -applaunch` ignores your DISPLAY.** It sends IPC to the Steam process ALREADY running, and that Steam launches the game in its own environment, including its own display. Observed result: the window opened on `:0` in front of the person using the machine, ignoring Xvfb entirely. Launch the same process chain Steam would use, but as your own process:
`SteamLinuxRuntime_soldier/_v2-entry-point --verb=waitforexitandrun -- SteamLinuxRuntime/scout-on-soldier-entry-point-v2 -- bin64/dontstarve_steam_x64`.

**The client must run inside `data/`.** Shaders, animations and bundles resolve by relative paths. Launched elsewhere, it dies with `Missing Shader 'shaders/font.ksh'` and an assertion in `HWEffect.cpp(87)`. The file exists inside `data/databundles/shaders.zip`. The dedicated server runs the same way: its process cwd is `.../Dedicated Server/data`.

**`TheGlobalInstance` does not exist when modmain runs.** It is created in `main.lua:441`, after mods. Scheduling a task on it directly from modmain fails ("TheGlobalInstance does not exist yet"). The multiplayer screen is constructed much later: `AddClassPostConstruct("screens/redux/multiplayermainscreen", ...)` catches the menu with everything ready and before a match.

**Detecting a client by process name has two traps.** `pgrep -f` matches the searcher's own command line, so the script detects itself as an open client — the same trap that previously killed a shell using `pkill -f`. `pgrep -x` does not work because the kernel truncates names to 15 characters and `dontstarve_steam_x64` has 20. Reading `/proc/PID/exe` works: a shell mentioning the binary has `exe = /bin/bash`.

**Editing the mod in the project does not change the game.** The game reads the copy in `mods/ai_survivor`. Run `./install_mod.sh`. The author lost a test round debugging an auto-connect that had never been installed; the clue was the client_log `modimport` list, where the new file was absent.

**Invincibility freezes temperature.** `temperature.lua:318` returns from `OnUpdate` when `health:IsInvincible()`. A cold test with god mode on measures nothing: the value stays fixed and the reflex appears broken.

**A spawned firepit begins extinguished.** `InitializeFuelLevel(0)`: it exists and is visible but gives no warmth. The bot walked 40 units to it and kept freezing.

**The bot is nomadic.** It gathers, walks and gathers again, covering 70 units in a minute. A test scenario built at a fixed point measures something else two minutes later. Use `./test_server.sh cenario <prefab>`, which builds around the bot and clears the rest.

**A gathered resource still exists.** A harvested sapling is the same entity and prefab, merely without the `pickable` tag. Without the executor's exhausted-resource list, the bot chose the bush it just harvested. The snapshot therefore sends `ready` per group, not only `n`.

**A prefab named like a resource may be a creature.** The planner asked for `gather grassgekko`, reasoning that grass is useful for crafting. Grassgekko is a lizard that mimics grass and flees. The bot chased it from 17.8 to 4.7 and then 11 units, losing ground.

**An unreachable target does not move away: it gets STUCK.** The abandonment rule looked for a target gaining distance (fleeing prey) and did not cover a case that killed a character: `corn_cooked` 7.7 units away across water. The log repeated `corn_cooked a 7.7 - andando` 50 times with identical decimals while hunger fell from 27 to zero. The planner saw the intent as in progress and was never told no path existed; it reaffirmed the target each plan. The correct test is progress, not separation: 12 seconds of walking without closing the distance by 0.3 means no path. Abandon, mark the target and send refusal to the planner, which chooses another. This also applies to `goto`.

**The character's diet is in `FOODGROUP.OMNI`, not in your head.** `constants.lua:2047` lists six player food types: MEAT, VEGGIE, INSECT, SEEDS, GENERIC, GOODIES. The author's hand-written list had eleven, and the extras were not harmless. Including ELEMENTAL made the snapshot call **flint food** (`prefabs/flint.lua:43`, foodtype ELEMENTAL, hungervalue 1 — Rock Lobster food). A bot at seven hunger would chew stone. WX-78 additionally receives GEARS through `eater:SetCanEatGears()` (`prefabs/wx78.lua:755`).

**Inventory `edible` is not enough: food on the GROUND must be marked too.** For a long time only backpack items were marked, and the planner had no way to know that roasted corn 22 units away was food. With a backpack full of rot (which does not feed it) and ten corn nearby, no plan went to get them. The `nearby` group now includes `comida: true` using the same criterion as inventory. Plan B stopped selecting by words in prefab names ("berry", "carrot"...), which excluded `corn_cooked` and `fishmeat`.

**Chase tolerance must be proportional.** With a fixed margin of three units, a target 23 units away was abandoned simply because pathfinding detoured around a tree: "sapling is moving away (22.9 -> 26.2)". Saplings do not walk.

**An invalid key in `worldgenoverride.lua` is ignored without an error.** The game sanity-checks at boot, complains in the log and starts with defaults. Two of the author's slipped by: `lunar_mutations` (nonexistent) and `dropeverythingondespawn = "none"` (valid: `default`, `always`). After editing: `grep "WARNING! Found" .../Master/server_log.txt`.

**The server console executes line by line.** A `local` declared on the first line does not exist on the second.

**`world_size = "small"` fails generation.** The size-50 world cannot fit all tasks; three attempts failed before one worked. Use `medium`.

## Files

```
README.md                     this file (English)
README.pt-BR.md               original Portuguese README
install_mod.sh                copies the mod to DST's mods directory
run_bot_headless.sh           windowless client (login | run | ver)
find_dst.sh                   finds game installation (find_dst())
test_server.sh                laboratory: start/stop/status/log/cmd/cenario/
                              spawn/give/fome/vida/sanidade/temp/estacao/
                              diaseguinte/curar/onde/fogueira/guardiao
watch.py                      monitors the bot in real time
                              (--eventos --tag --grep --uma-vez)

bridge/server.py              HTTP planner + memory, notebook, senses, queue, plan B
bridge/dados_jogo.py          game encyclopedia (Scrapbook) and descriptions
bridge/scrapbook2json.lua     converts Scrapbook to JSON (runs in Lua)
bridge/livro.py               recipe book, missing items, sources of each item
bridge/juizo.py               seasons, fights, warnings, wear and spoilage
bridge/memoria.json           disk memory (generated; survives restart)
bridge/diario.md              readable bot journal (generated)
bridge/dados_jogo.json        Scrapbook cache (generated per game version)
bridge/receitas.json          recipe catalog cache (generated)
bridge/gasto_pago.json        accumulated paid-reserve spending (generated)
bridge/run_openrouter.sh      starts the bridge using an OpenRouter free model
bridge/list_free_models.py    lists available :free models

mod/ai_survivor/modmain.lua   0.5 s loop, single log (AISURVIVOR.log),
                              hook_falhas and screen hooks
mod/ai_survivor/config.lua    bridge_url, intervals, chat_trigger, vision radius,
                              leader_name, character, development flags

scripts/ai/knowledge.lua      recipe catalog, crafting state, crock pot
scripts/ai/perception.lua     snapshot: vitals, wetness, inventory (edible,
                              fuel, healing, wear, freshness), equipment, nearby
                              (ready, comida, fogo, sem_caminho), clock,
                              open chest, warnings, ultima_falha, falas
scripts/ai/bridge.lua         POST /plan + GET /intent (two phases)
scripts/ai/executor.lua       intent -> action, unstick, build (to station),
                              use_item, use_item_on, fuel, cook, cookpot, dry,
                              plant, drop/store/take, unreachable target
scripts/ai/reflex.lua         eating, fleeing, temperature, night warnings
scripts/ai/devreload.lua      hot reload of AI modules
scripts/ai/telemetry.lua      pushes state and events to bridge 1x/s
scripts/ai/autoconnect.lua    connects to the server and selects character
```

Bridge routes: `POST /plan`, `GET /intent`, `GET /health`, `GET /last`,
`GET /state`, `GET /events?n=&tag=&grep=`, `GET /memoria`, `GET /diario`,
`GET /sentidos`, `GET|POST /receitas`, `GET /dev`, `GET /connect`,
`POST /telemetry`, `POST /forcar`.
