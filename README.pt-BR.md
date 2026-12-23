# AI Survivor — companion de IA para Don't Starve Together

Um sobrevivente controlado por Claude que entra no servidor como player de verdade,
joga ao seu lado e conversa pelo chat do jogo.

## Arquitetura

```
  Seu PC                        Bot (PC com GPU)              Rede
  ┌──────────────┐              ┌──────────────────┐
  │ DST cliente  │              │ DST cliente      │
  │ (voce joga)  │              │ + mod ai_survivor│
  └──────┬───────┘              └────┬────────┬────┘
         │                           │        │ HTTP /plan
         └───────────┬───────────────┘        ▼
                     ▼                  ┌───────────┐
          <IP-DO-SERVIDOR> (Cluster_1)    │  bridge   │──► Claude API
          servidor dedicado, SEM mod    │  (Python) │
                                        └───────────┘
```

O servidor dedicado **não muda em nada**. O mod é client-side e roda somente no
cliente do bot. O LLM é planejador: devolve um intent (`chop`, `follow`, `attack`...)
e a behaviour tree em Lua executa pathing, mira e timing.

## Pré-requisitos

1. **Segunda licença de DST / segunda conta Klei.** Duas sessões com a mesma conta
   se expulsam. Não tem como contornar.
2. **Uma máquina com GPU para o cliente do bot.** Pode ser o seu PC rodando duas
   instâncias (DST é leve: 640x480, settings no mínimo), ou um segundo PC.
   O servidor em `<IP-DO-SERVIDOR>` **não serve**: 4 cores, sem GPU, e já roda
   outros serviços em produção.
3. Chave da Claude API (`ANTHROPIC_API_KEY`) ou `ant auth login`.

## Instalação

### 1. Bridge (na sua máquina)

```bash
cd bridge
python3 -m venv .venv && . .venv/bin/activate
pip install -r requirements.txt
export ANTHROPIC_API_KEY=sk-ant-...
uvicorn server:app --host 0.0.0.0 --port 8777
```

Para usar OpenRouter (inclusive modelos `:free`) ou Ollama local em vez da
Claude API, veja **Provider e custo** abaixo.

Teste: `curl localhost:8777/health`

### 2. Mod (no cliente do bot)

Copie `mod/ai_survivor/` para a pasta de mods do DST:

- Linux: `~/.steam/steam/steamapps/common/Don't Starve Together/mods/ai_survivor/`
- Windows: `C:\Program Files (x86)\Steam\steamapps\common\Don't Starve Together\mods\ai_survivor\`

Edite `mod/ai_survivor/config.lua` e aponte `bridge_url` para o IP da máquina do bridge
(ex.: `http://192.168.1.50:8777`). Coloque `leader_name` com o seu nick exato no jogo.

Habilite o mod no menu Mods do cliente do bot. **Não habilite no seu cliente.**

### 3. Entrar no jogo

Conecte os dois clientes em `<IP-DO-SERVIDOR>` (Cluster_1). O bot fala
"companion online" no chat quando o loop sobe.

## Rodar o cliente do bot sem janela (headless)

Nao existe cliente headless oficial: a Klei so compila o `nullrenderer` para o
**servidor**. Mas o cliente real roda dentro de um Xvfb com OpenGL por
software, sem janela e sem GPU.

```bash
./run_bot_headless.sh login      # UMA vez, com janela: login da conta do bot
./run_bot_headless.sh            # 854x480, llvmpipe, audio dummy
./run_bot_headless.sh ver        # espiar a tela do :99 por VNC
RES=1280x720x24 ./run_bot_headless.sh
```

### O bot precisa de conta Steam propria

Nao e escolha de design, sao tres limites somados: a Steam nao roda o mesmo
jogo duas vezes na mesma conta, o servidor DST recusa dois jogadores com o
mesmo KU id, e o binario instalado e `dontstarve_steam_x64` -- a build Steam,
que inicializa o `steamclient` pra validar a licenca.

### Como a autenticacao funciona de verdade

Sao duas identidades em cadeia, e vale saber qual e qual. Do log de uma
conexao real:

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

A Steam emite um ticket de sessao assinado, a Klei troca esse ticket por um
**KU id**, e o servidor valida as duas pontas -- registra `userid` (o KU) e
`netid` (o SteamID) e confere o SteamID direto com a Steam.

Disso saem tres consequencias praticas:

- **O KU id e a identidade no jogo.** O save e indexado por ele
  (`[Shard] Read save location file for (KU_XXXXXXXX)`), e o adminlist tambem.
- **Conta Steam nova -> SteamID novo -> KU id novo.** E exatamente isso que faz
  o bot ser outro jogador, com save e inventario proprios, podendo entrar ao
  mesmo tempo que voce.
- **Nao existe atalho pelo servidor.** Ele nunca recebe senha nem token
  reutilizavel de jogador: o ticket e assinado pela Steam e expira. O que fica
  no disco do servidor e o nick nos logs e o KU id -- identificador, nao
  credencial. O `cluster_token.txt` que existe la e token do **servidor**,
  emitido pra conta dona do cluster.

Caminho recomendado: toda compra de DST na Steam vem com uma **segunda copia
presenteavel** no inventario. Crie uma conta Steam nova, presenteie o jogo pra
ela e faca `./run_bot_headless.sh login` com ela. O bot ganha identidade
propria e passa a jogar ao mesmo tempo que voce.

### HOME isolado

`BOT_HOME` (padrao `~/bot-home`) e o que permite a segunda conta Steam sem
derrubar a sessao de quem esta jogando na maquina. Os 4,1 GB do jogo sao
compartilhados por symlink, nao duplicados -- o diretorio do bot ocupa ~20 KB
mais o runtime da Steam.

Pra VALIDAR o headless sem ter a segunda conta ainda:

```bash
BOT_HOME="$HOME" ./run_bot_headless.sh
```

Reaproveita a credencial em cache da sua Steam, sem copiar nada. Exige fechar
o DST aberto antes (o script checa e recusa). Prova que Xvfb, mod e
auto-connect funcionam; nao serve pra testar `follow`, que precisa de dois
jogadores no mundo.

### Auto-connect

O DST **nao tem argumento de linha de comando pra conectar num IP**, e dentro
do Xvfb nao ha ninguem pra clicar em "Jogar" -- sem auto-connect o headless
sobe e para no menu. `scripts/ai/autoconnect.lua` resolve: no menu, pergunta
ao bridge (`GET /connect`) pra onde ir e chama `c_connect`, que so funciona
fora de partida (`consolecommands.lua:477` testa `InGamePlay`). No cliente de
uma pessoa isso nunca dispara, porque ao chegar em jogo `InGamePlay()` ja e
true.

O endereco e a senha ficam em `~/.config/secrets/dst.env` (mode 600), nunca em
arquivo de mod -- que e copiado pra pasta de mods, versionado e lido por
qualquer coisa. E o bridge so responde com destino se foi iniciado assim:

```bash
AI_SURVIVOR_AUTOCONNECT=1 ./bridge/run_openrouter.sh
```

Sem esse interruptor, `GET /connect` devolve destino nulo. Um bridge comum
nunca arrasta o cliente de alguem pra dentro de um servidor.

### Entrar sozinho, e voltar depois de morrer

Conectar nao basta: ao entrar, e TODA VEZ que o bot morre, o jogo volta pra
tela de escolha de personagem. Dentro do Xvfb nao ha ninguem pra clicar, e sem
tratar isso o bot morria uma vez e nunca mais voltava.

Tres detalhes, cada um descoberto errando:

**`SendSpawnRequestToServer`, nao `SendLobbyCharacterRequestToServer`.** O
segundo so vale nos modos que esperam todos os jogadores (Forge, Gorge) --
`lobbyscreen.lua` o chama dentro de
`if GetGameModeProperty("lobbywaitforallplayers")`. Em survival e endless o
caminho e `StartGame` -> `OnUserPickedCharacter` ->
`SendSpawnRequestToServer` (`mainfunctions.lua:2027`). Pedindo pelo outro, o
servidor simplesmente ignora: 50 tentativas, nenhum efeito, nenhum erro.

**O teste de "ja estou jogando" e `ThePlayer ~= nil`, nao `InGamePlay()`.**
`InGamePlay()` ja e true na tela de escolha de personagem -- ela faz parte da
partida. Com o teste errado o codigo concluia "ja estou jogando" enquanto o
servidor contava zero jogadores, e ficava de prontidao pra sempre.

**Dois ganchos de tela, nao um.** Ao carregar o mundo o jogo descarrega o Lua
inteiro (`lua_close` / `ReleaseAll` no client_log), e a task do auto-connect
morre com `TheGlobalInstance`. Depois da morte o jogo volta direto pro lobby,
sem passar pelo menu. Por isso o mod se arma em
`screens/redux/multiplayermainscreen` **e** em `screens/redux/lobbyscreen`.

O personagem escolhido vem de `character` no `config.lua`.

### Mod habilitado sem menu

Dentro do Xvfb nao da pra habilitar o mod em Mods. O script acrescenta
`ForceEnableMod("ai_survivor")` ao `mods/modsettings.lua` -- que e exatamente
o uso que o comentario da propria Klei naquele arquivo recomenda pra
desenvolvimento.

### Duas coisas que valem saber

1. **Headless implica software rendering.** Xvfb nao tem backend DRM, entao
   dentro dele a GL e sempre llvmpipe, mesmo com GPU na maquina. Medido neste
   notebook: llvmpipe com OpenGL 4.6, muito acima do ~2.1 que o DST pede.
2. **Da pra rodar no VPS, mas nao faca.** Sem GPU necessaria, o cliente
   caberia em `<IP-DO-SERVIDOR>` -- que tem 4 cores e ja roda outros servicos
   e o proprio servidor do DST. Rasterizacao por software disputaria
   CPU com producao.

## Validação obrigatória antes de contar com isso

Duas coisas no código ainda não foram testadas contra o jogo rodando:

**a) `TheSim:QueryServer` existe e faz POST.** É a única saída de rede do sandbox
Lua do DST. No console do jogo (`ctrl+F1`):

```lua
TheSim:QueryServer("http://SEU_IP:8777/health", function(r,ok,code) print(ok, code, r) end, "GET")
```

Se não funcionar, o plano B é `TheSim:SetPersistentString` escrevendo em
`~/.klei/DoNotStarveTogether/client_save/` e o bridge observando o arquivo
com inotify. Funciona, adiciona ~1s de latência.

**b) Os nomes de RPC.** No console:

```lua
for k,v in pairs(RPC) do print(k) end
```

Confirme `LeftClick` e `UseItemFromInvTile`. Se divergirem, só
`scripts/ai/executor.lua` muda.

### Teste solo com a sua propria conta

Nao precisa da segunda conta pra validar o pipeline. Logue com a sua, habilite
o mod e deixe ele pilotar o seu personagem enquanto voce assiste:

```bash
./run_bot_headless.sh                 # ou abra normal, pela Steam
x11vnc -display :99 -localhost -nopw  # pra ver a tela
```

Em `config.lua`, ponha `leader_name = nil` durante o teste solo: com voce
sendo o proprio bot, nao existe lider pra seguir e toda acao `follow` viraria
no-op silencioso.

O que o teste solo cobre: percepcao, HTTP pro bridge, intent, execucao de
acao, fala no chat, reflexos e a guarda de cota. O que ele nao cobre: dois
clientes ao mesmo tempo.

**Nao fique logado no DST com a mesma conta em duas maquinas.** A Steam
permite varios logins, mas so uma sessao de jogo por conta: o segundo login
derruba o primeiro.

## Provider e custo

O bridge fala com tres tipos de backend. Escolha por variavel de ambiente.

### Claude API (default)

```bash
export ANTHROPIC_API_KEY=sk-ant-...
export AI_SURVIVOR_MODEL=claude-opus-5-5   # ou claude-sonnet-5-5 / claude-haiku-5-5
```

| Modelo | Custo estimado |
|---|---|
| Opus 5.5 (default) | ~US$ 3 a 5 / hora |
| Sonnet 5.5 | ~US$ 1,50 a 2,70 / hora |
| Haiku 5.5 | ~US$ 0,15 / hora |

Structured outputs nativos, prompt caching (90% mais barato na releitura do
prompt estavel) e fallback server-side de refusal.

### OpenRouter, inclusive modelos gratuitos

```bash
./bridge/run_openrouter.sh
```

A chave sai de `~/.config/secrets/openrouter.env` automaticamente (convencao
de segredos da maquina, mode 600). `OPENROUTER_API_KEY` no ambiente tambem
funciona e tem prioridade.

O script ja seta `AI_SURVIVOR_PROVIDER=openai`, o modelo e a cota.

**Rotacao automatica de modelos.** Modelo `:free` do OpenRouter cai por dois
motivos que nao sao culpa sua: o pool compartilhado do provider satura (429
`upstream_provider_shared_pool`) e, com alguma frequencia, a resposta chega
vazia. O bridge trata os dois casos trocando de modelo:

- 5 modelos free com structured outputs na lista de fallback
- o ultimo que funcionou vira o preferido (`_preferred`) e e tentado primeiro
- `max_retries=1` no SDK: insistir num modelo saturado custa 3 requisicoes
- resposta vazia tambem conta como modelo ruim, com orcamento de 2 tentativas
- `GET /health` mostra `model_ativo` e a lista de `fallbacks`

Limites free: 20 req/min, 50/dia sem credito, **1000/dia** para quem ja comprou
US$ 10 em creditos alguma vez. Com `plan_interval = 15` sao ~240 chamadas/hora,
ou ~4 horas de jogo por dia. Para trocar
de modelo: `AI_SURVIVOR_MODEL=minimax/minimax-m3.1-flash:free ./bridge/run_openrouter.sh`

Veja quais modelos estao gratuitos **agora** (eles rotacionam sem aviso):

```bash
python3 bridge/list_free_models.py
```

Prefira um com `structured=sim`. Sem isso o bridge pede JSON por prompt e
depende do parser tolerante, que funciona mas erra mais.

**O limite de requisicoes e o problema, nao o modelo.** Modelos `:free`:

| Limite | Significa |
|---|---|
| 20 req/min | Ok: o loop faz ~4 |
| 50 req/dia (nunca comprou credito) | ~5 minutos de jogo. Inviavel |
| **1000 req/dia** (comprou US$ 10 alguma vez, permanente) | o caso aqui |

`config.lua` ja esta ajustado pra essa cota: `plan_interval = 15` da ~4
chamadas/min, ~240/hora, ou **~4 horas de jogo por dia**. Para render mais,
suba `plan_interval` e deixe os reflexos em `scripts/ai/reflex.lua` carregarem
a sobrevivencia.

Tres coisas protegem a cota:

1. `plan_interval = 15` em `config.lua` - ritmo base.
2. `min_plan_gap = 5` - piso rigido: nada chama o planner antes disso, nem
   pedido no chat.
3. `AI_SURVIVOR_DAILY_LIMIT=950` no bridge - janela de 24h corridas. Ao
   estourar, `/plan` devolve `follow` sem tocar na rede, e o bot segue vivo
   somente com os reflexos. Veja o saldo em `curl localhost:8777/health`
   (`quota_left`).

Conversa de outros players no servidor nao gasta cota: so mensagem do
`leader_name` ou que contenha o `chat_trigger` (default `ada`) dispara
replanejamento imediato.

Modelos pagos do OpenRouter nao tem cap publicado, e os baratos saem por
centavos de dolar por hora.

### Ollama local: gratis de verdade, sem limite

```bash
export AI_SURVIVOR_PROVIDER=openai
export AI_SURVIVOR_BASE_URL=http://localhost:11434/v1
export AI_SURVIVOR_MODEL=qwen3:8b
```

Sem chave, sem cap, sem rede. O custo e VRAM: um modelo 8B quantizado ocupa
~5 a 6 GB, e o cliente do DST do bot ja esta usando a mesma GPU. Com 12 GB ou
mais cabe junto; abaixo disso, rode o Ollama em outra maquina da rede.

Escolher entre 10 acoes a cada 25 segundos e uma tarefa facil: um 8B da conta.

## Mundo de laboratorio

Testar logica de sobrevivencia no mundo de verdade e caro: morrer custa
inventario, o inverno chega, e cada erro do bot vira um problema real para quem
joga ali. O `test_server.sh` sobe um mundo de laboratorio no lugar do
Cluster_1.

**Os dois nao rodam juntos.** O firewall da rede libera so as portas do
Cluster_1, entao o laboratorio usa exatamente as mesmas (10999 / 27018 / 8768
/ 10995) e o mesmo `cluster_token.txt`. Por isso a troca e orquestrada:

```bash
./test_server.sh start    # salva e para o Cluster_1, sobe o laboratorio (~35 s)
./test_server.sh status   # diz qual dos dois esta no ar
./test_server.sh stop     # para o laboratorio, religa o Cluster_1
```

O `start` manda `c_save()` e depois `c_shutdown()` nos dois shards do
Cluster_1 antes de encerrar. `c_shutdown()` sem argumento salva por conta
propria -- ele cai em `ShardGameIndex:SaveCurrent(Shutdown, true)`, lido de
`scripts/consolecommands.lua` -- e o `c_save()` antes e redundancia de
proposito, porque o mundo do outro lado tem mais de mil dias.

Confira `./test_server.sh status` antes de jogar no mundo de verdade: se o
laboratorio estiver no ar, o Cluster_1 esta parado.

O cliente conecta no endereco de sempre (`<IP-DO-SERVIDOR>:10999`), com a mesma
senha do Cluster_1. Na lista de servidores o nome e **AI Survivor Lab** -- e
como ele se registra online de verdade (`Server registered via geo DNS`), da
pra entrar pela lista, sem `c_connect`.

### O que o mundo tem e nao tem

Sem noite (`day = "onlyday"`), sem inimigo nenhum, sem boss, sem evento
climatico, sem caca. Com coelhos, toupeiras, borboletas e passaros, que nao
revidam. Recursos em `often` e regrowth `always`.

**Dano de frio e calor ficam ligados de proposito**, porque "se aquecer" e "se
resfriar" sao justamente comportamentos que o bot precisa aprender. O controle
vem por comando, nao por desligar o sistema.

Morrer nao atrapalha o teste: `ghostenabled = none` (respawn direto) e
`healthpenalty = none`.

As ~110 chaves de `worldgenoverride.lua` foram lidas de
`scripts/map/customize.lua` do servidor instalado. Isso importa: chave errada
e **ignorada em silencio**. O proprio jogo faz um sanity-check no boot e
reclama no log (`WARNING! Found override 'x', but this doesn't match any known
option`) -- vale conferir depois de editar.

### Controlar o cenario

```bash
./test_server.sh fome 20          # dispara o eat
./test_server.sh vida 30          # dispara o reflexo de fuga
./test_server.sh temp -5          # congelando: testa "se aquecer"
./test_server.sh temp 75          # superaquecendo: testa "se resfriar"
./test_server.sh estacao winter   # frio de verdade, pela estacao
./test_server.sh spawn rabbit 3   # caca sem risco
./test_server.sh spawn spider 2   # perigo, quando for de proposito
./test_server.sh give axe
./test_server.sh onde             # posicao e status do bot
./test_server.sh curar
./test_server.sh fogueira 8       # fogueira ACESA a 8 unidades
./test_server.sh guardiao on      # nao deixa morrer durante o teste
./test_server.sh cmd '<lua>'      # qualquer coisa no console do servidor
```

Os comandos chegam no console do servidor por `screen -X readreg` + `paste`,
nao por `screen -X stuff`: o texto atravessa ssh, sudo e screen, e cada camada
reinterpreta quote, parentese e acento. Lendo de arquivo, o Lua chega intacto.
Pelo mesmo motivo os comandos remotos vao pelo **stdin** de um bash -- o shell
do usuario e fish, e o caminho do servidor tem um apostrofo
(`Don't Starve Together Dedicated Server`) que quebra qualquer aninhamento.

> O `dont_starve_server_start.sh` que ja existe no host (em `/home/steam`) faz
> o mesmo start, mas e interativo (menu com `read`), por isso nao serve pra
> automatizar. Cuidado com a opcao 6: `killall screen` mata todos os screens do
> usuario steam de uma vez, sem salvar. Aqui cada parada passa por
> `c_shutdown()` e mira um screen pelo nome.

## Hot-reload: trocar codigo sem fechar o jogo

O ciclo de teste era editar, instalar, fechar o DST, abrir, logar, conectar,
sair do ESC: ~3 minutos por tentativa. Agora:

```bash
vim mod/ai_survivor/scripts/ai/executor.lua
./install_mod.sh        # o jogo recarrega em ate 3 s
```

Como funciona: o bridge expoe `GET /dev` com o mtime mais recente dos `.lua`
**instalados**, e o mod consulta a cada 3 s. Quando o numero muda, ele
recarrega os modulos do disco com `kleiloadlua` + `setfenv`, que e exatamente
o que o `modimport` do jogo faz (`scripts/mods.lua:345`). O codigo nao viaja
por HTTP: o bridge so avisa que mudou.

A rede de seguranca esta no proprio `kleiloadlua`: ele devolve uma **string**
quando o arquivo tem erro de sintaxe e uma function quando compila. Arquivo
quebrado nunca roda, o modulo anterior continua no ar e o log diz onde esta o
erro. Recarregar zera o estado dos modulos (intent em andamento, alvo travado),
o que e desejado: o proximo tick planeja do zero.

`modmain.lua` e `devreload.lua` ficam fora da lista -- mexer neles ainda exige
reiniciar o jogo. `config.lua` entra, entao `plan_interval` e `leader_name`
mudam em quente.

Desligue com `dev_reload = false` em `config.lua` num bot em uso de verdade:
o risco nao e o custo das consultas, e uma edicao a meio caminho entrar no ar.

## Acompanhar o bot em tempo real

```bash
./watch.py                 # painel: estado + ultimos eventos, atualizando
./watch.py --eventos       # log corrido, so as linhas novas
./watch.py --tag exec      # so um modulo: exec, bridge, reflex, dev
./watch.py --grep fome     # so os eventos cujo texto casa
./watch.py --uma-vez       # imprime uma vez e sai (bom pra script)
```

Por que isto existe em vez de `tail -f client_log.txt | grep`: a escrita do log
do DST e bufferizada, entao o que se le ali esta sempre atrasado -- durante o
desenvolvimento isso faz um bug parecer corrigido (ou nao corrigido) por vários
segundos. E texto solto obriga a inventar um regex novo pra cada pergunta.

O mod empurra `POST /telemetry` uma vez por segundo com um retrato do estado
mais a fila de eventos desde o ultimo envio. O bridge serve em:

| rota | o que devolve |
|---|---|
| `GET /state` | estado agora, com `idade` em segundos pra denunciar telemetria velha |
| `GET /events?n=30&tag=exec&grep=fome` | eventos recentes, filtraveis |
| `GET /last` | o snapshot cru que o planner recebeu |

`AISURVIVOR.log` e o ponto unico: tudo que vai pro client_log alimenta a
telemetria com o mesmo texto, entao os dois nunca divergem. A fila tem limite
de 60 eventos entre envios e o buffer do bridge guarda 400 -- quando algo e
descartado, `eventos_perdidos` aparece no estado, porque perder evento calado
seria pior que perder evento.

Canal proprio, separado do planner: telemetria nunca ocupa a vaga de uma
requisicao de plano nem mexe nos contadores dela.

## Vida propria: memoria, proposito e aprendizado

O desenho original era deliberadamente burro: um intent de cada vez, horizonte
de 30 segundos, nenhum passado. Isso basta pra sobreviver e nao basta pra nada
alem disso -- sem memoria nao existe projeto, e sem projeto o bot so reage ao
mato que esta na frente dele.

A camada cognitiva mora no **bridge**, nao no mod. Nao e detalhe de
implementacao: ali o estado sobrevive a hot-reload, a morte do personagem e a
reconexao, que e exatamente o que apaga tudo no lado Lua.

### O que o bot lembra

`GET /memoria` mostra tudo. Vai no prompt a cada chamada, compacto:

```
OBJETIVO ATUAL (voce mesmo escolheu, no dia 12): construir fogueira
O que voce fez antes, e no que deu:
  dia 14: build torch -> +1 torch, -2 cutgrass, -2 twigs
  dia 14: build axe -> +1 axe, -1 twigs, -1 flint
Voce aprendeu que funciona: build axe -> axe (2 de 5)
NUNCA rendeu nada, pare de tentar: gather deciduoustree (0 de 3)
NAO da pra construir NADA agora -- falta material. Colete antes: ...
Mochila quase cheia (1 espaco).
Ja conquistou: ferramentas.
PROXIMO MARCO: fogo -- construir uma campfire (cutgrass 3 + log 2)
Territorio explorado: 4 regioes.
Nunca foi para: norte (x=-190, z=-370), leste (x=-150, z=-330)
```

Quatro mecanismos, e o que cada um resolve:

**Objetivo (`goal`).** O proprio planner escreve e o bridge mantem entre
chamadas. Sem isso ele recomeçava do zero a cada 15 segundos.

**Em disco, em `bridge/memoria.json`.** A memoria vivia so na RAM do bridge, e
reiniciar o bridge pra corrigir um bug apagava horas de caderno -- justamente
a parte que o bot nao consegue reconstruir, porque e experiencia acumulada e
nao estado do jogo. Grava com debounce de 20 s e carrega no start:
`memoria carregada: 14 anotacoes no caderno, 6 marcos`.

**Diario com RESULTADO.** Cada entrada compara o inventario e os atributos
antes e depois. E a parte que importa: um diario de intencoes seria so uma
lista do que ele quis fazer, e repetir intencao e justamente o vicio que
queremos tirar. O delta e o unico feedback honesto de "funcionou".

**Caderno.** Agrega por acao+alvo: quantas vezes tentou, quantas renderam, o
que rendeu. Produz duas listas no prompt -- o que funciona e o que **nunca**
funcionou. A segunda vale mais que a primeira.

**Roteiro de progressao.** Etapas na ordem real do jogo (ferramentas -> fogo
-> ouro -> science machine -> bau -> conforto), detectadas pelo que ele tem e
pelo que ja construiu. O prompt mostra sempre o proximo marco concreto, em vez
de pedir "tenha um objetivo".

### Curiosidade

O mundo e dividido em celulas de 20 unidades e o bridge marca cada uma que o
bot pisa. Dai sai "territorio explorado: N regioes" e, melhor, a lista de
rumos onde ele **nunca** foi, com coordenada pronta pra usar em `goto`. Sem
isso, "seja curioso" no prompt nao tem como virar acao.

### Aprender sozinho, e nao receber a resposta

Tinha uma tabela escrita a mao no prompt dizendo o que cada chip do WX-78
fazia. Foi retirada: aquilo e cola, nao aprendizado. O que ficou:

- **a etiqueta que o jogo mostra.** Nome oficial do item e do chip. Ler isso
  nao e trapaca, e perceber -- qualquer jogador le.
- **`inspect`.** Examinar nao muda nada no mundo, faz o personagem comentar em
  voz alta, e o comentario volta pro planner no campo `falas`. Pro chip
  termico o WX-78 diz "NO HUDDLING AROUND ME FOR WARMTH, FLESHLINGS": e uma
  dica, nao um manual. E a acao mais barata de aprendizado que existe.
- **medir o efeito.** O snapshot manda `hp_max`, `fome_max`, `san_max`, e o
  caderno registra quando um deles muda. Instalar um chip e ver o numero subir
  e a unica prova de verdade do que ele faz.

### A voz do mundo

Duas fontes que existiam desde sempre e eu nao estava lendo:

**`ultima_falha`** -- o evento `actionfailed` carrega `data.reason`, que o jogo
usa pra fazer o personagem reclamar em voz alta
(`player_common.lua` -> `GetActionFailString`). E o jogo explicando POR QUE
recusou a acao. Isso faltou em todos os bugs desta sessao: o bot mandava RPC,
nada acontecia, e nenhum dos dois lados dizia nada.

As recusas do nosso proprio executor entram no mesmo canal
(`recusar()` em `executor.lua`). Antes o motivo ficava so no log: o planner
pedia `build firepit` sem ter rocks, o executor dizia "sem ingredientes" pra
ninguem, e o pedido voltava igual no ciclo seguinte.

**`falas`** -- as falas automaticas do personagem, capturadas por volta no
`talker:Say`. Sao reacoes ao mundo em linguagem natural: fome, frio, o que
examinou. Informacao de graca, e o planner le texto melhor que numero.

## O bot entende o jogo: craft, comida, panela, mundo

Tudo que o bot sabe sobre o jogo vem do proprio jogo, lido em tempo de
execucao. Nenhuma tabela de receita, comida ou bicho e escrita a mao -- toda
que existiu neste projeto acabou errada (flint como comida, "comida podre nao
faz mal ao WX-78", 18 receitas fixas que escondiam guarda-chuva e armadura).

| fonte | onde | o que da |
| --- | --- | --- |
| Scrapbook (`screens/redux/scrapbookdata.lua`) | `bridge/dados_jogo.py` | 1.883 entradas: fome/vida/sanidade/validade de cada comida, vida/dano/loot de cada bicho, armadura, arma, chuva, isolamento, o que cada estacao destrava |
| `AllRecipes` + builder replica | `scripts/ai/knowledge.lua` | as 543 receitas do WX-78, ingredientes, tecnologia, descricao do menu; o que ja aprendeu e o que da pra fazer agora |
| `cooking.CalculateRecipe` | `knowledge.lua` | os pratos que a panela faria com o que esta na mochila -- a mesma funcao que o servidor usa |
| `clock:GetTimeUntilPhase` | `perception.lua` | segundos ate entardecer, noite e dia |
| `STRINGS.CHARACTERS.<PERSONAGEM>.ANNOUNCE_*` | `perception.lua` | reconhece os avisos que o personagem fala ("SOMETHING IS COMING" = onda de caes) |

O Scrapbook e convertido uma vez por versao do jogo (`scrapbook2json.lua` roda
no `lua` de verdade) e fica em cache em `bridge/dados_jogo.json`. O catalogo de
receitas o mod manda uma vez por encarnacao (`POST /receitas`).

### O que vai no prompt a cada plano

- `enciclopedia`: o que o jogo diz de cada coisa que ele carrega e ve
  (`monstermeat: fome +18.8 vida -20 sanidade -15; no fogo vira cookedmonstermeat`).
- `livro_de_receitas`: o que da pra fazer agora, o que falta pras receitas do
  objetivo, o que esta a 2 ingredientes, e o catalogo inteiro por categoria do
  menu. ~13 mil caracteres -- caro em texto, barato em dinheiro (US$ 0,00006
  por plano na reserva paga).
- `estacao`: dias pra proxima estacao, o que ela exige, as receitas que
  resolvem, das mais faceis pras mais dificeis.
- `luta`: pra cada bicho por perto, em quantos golpes voce mata e quantos
  golpes dele aguenta com o que esta equipado, com veredito.
- `avisos_do_jogo`, `manutencao` (ferramenta quase quebrando, comida quase
  estragando), `pratos_na_panela`.
- `sentidos`: seis sentidos na mesma escala de 0 a 100 -- vida, fome,
  sanidade, temperatura, seco e luz -- com o pior nomeado. A luz cai no
  ENTARDECER, antes da noite, pra dar tempo de fazer fogo.

### Verbos

`follow goto gather chop mine attack eat equip fuel cook cookpot dry plant
heal drop store take build inspect say idle`. Os novos:

- `fuel` lenha na fogueira (lenha acende: `firepit.lua:52` chama `Ignite`)
- `cook` no fogo aceso; `cookpot` na panela (abrir, 4 itens, cozinhar, colher)
- `dry` no varal; `plant` com `ControllerActionButtonDeploy`
- `heal` com item que tem o componente `healer`
- `drop`, `store`, `take` -- mochila e bau
- `build` de receita com tecnologia anda ate a estacao de craft mais proxima

### Fila de passos

O planner devolve o passo atual e ate 5 seguintes (`passos`). Quando o executor
termina um passo, o bridge entrega o proximo na hora, sem chamar o LLM. O LLM
so volta quando a fila acaba, o jogo recusa um passo, um sentido fica urgente,
chega mensagem no chat ou o plano passa de 4 minutos. Uma mesma falha nao
dispara replanejamento duas vezes.

### Casa

A base e a estacao de craft se houver, senao o bau, senao a fogueira. O
entardecer leva o bot de volta; a mochila cheia vira `drop` do lixo (o que a
enciclopedia diz que tira fome) ou `store` no bau. O que ele viu dentro de
cada bau fica na memoria -- o jogo so mostra o conteudo de um container pra
quem o abre, igual a um jogador.

### Reserva paga do cerebro

Quando o pool free inteiro falha num plano, entra `~deepseek/deepseek-v4-flash-latest`
(5 s, US$ 0,00092 por plano, medido com snapshot real) e, se ele falhar,
`openai/gpt-oss-20b` (mais barato, mas 23 s -- estoura o intervalo de 15 s).
**Teto total de US$ 3,00**, acumulado em `bridge/gasto_pago.json`; atingiu,
desliga de vez. `AI_SURVIVOR_PAID_USD_MAX` e `AI_SURVIVOR_PAID_MODEL` ajustam.
O gasto aparece em `/health` e o diario marca quando a decisao foi paga.

## Quando o planner para de responder

Modelo free falha de varias formas, e cada uma pede uma reacao diferente. Um
teste de sobrevivencia de 20 minutos acabou com **15 de 15 respostas
inutilizaveis** -- o bot sobreviveu inteiro no plano B, sem o LLM decidir nada.
Vale saber distinguir:

| sintoma | causa | o que fazer |
|---|---|---|
| `RateLimitError`, `upstream_provider_shared_pool` | pool gratis do provedor saturado | trocar de modelo, de preferencia de **outro provedor** |
| `NotFoundError` | modelo saiu do catalogo | tirar da lista |
| corpo vazio, `finish_reason=length` | gastou os tokens RACIOCINANDO | aumentar `max_tokens` |
| corpo vazio, outro `finish_reason` | provedor com problema | trocar de modelo |

O pool satura por **provedor**, nao por modelo: `gemma-4-31b` e
`gemma-4-26b-a4b` caem juntos, porque os dois sao Google AI Studio. Uma lista
de fallback com quatro modelos do mesmo provedor nao e fallback nenhum.

Pra descobrir quem responde agora:

```bash
python3 bridge/list_free_models.py      # quais modelos free existem hoje
```

E um teste de resposta de verdade, que e o que importa:

```python
r = cli.chat.completions.create(model=m, max_tokens=120,
        messages=[{"role":"system","content":"Responda SO com JSON."},
                  {"role":"user","content":'Devolva {"ok":true}'}])
print(r.choices[0].message.content, r.choices[0].finish_reason)
```

Dois erros meus que mantiveram o planner morto por 20 minutos, mesmo com
modelos disponiveis:

1. **`_preferred` grudado.** O modelo preferido ficava fixo num que devolvia
   vazio sempre, e as duas tentativas do orcamento iam pro mesmo lugar. A
   rotacao existia e nao girava. Hoje o preferido e solto na primeira resposta
   inutilizavel.
2. **O default apontava pro pior.** `run_openrouter.sh` começava por
   `gemma-4-31b`, justamente o que vivia em 429, e ele e sempre o primeiro da
   fila.

### Plano B: sobreviver sem o planner

`_plano_b()` no bridge decide a partir do snapshot, sem LLM. Nao tenta ser
inteligente; tenta manter vivo, na ordem em que as coisas matam:

1. comer, se ha fome e comida de verdade na mochila
2. temperatura critica: ficar quieto e deixar o reflexo do mod agir
3. colher o recurso acionavel mais proximo que nao seja bicho
4. nada por perto: andar pra uma regiao nunca visitada

Com mochila cheia ele devolve `idle`, porque colher seria recusado -- insistir
ali virou loop uma vez, pedindo o mesmo item do chao sem parar.

O fallback anterior era `follow`, que num mundo sem lider **nao faz nada**: o
bot passou minutos parado enquanto a fome caia. Um fallback que nao age e pior
que nenhum, porque esconde o problema.

## Armadilhas que custaram caro

Tudo abaixo foi descoberto testando, nao lendo documentacao. Cada item custou
pelo menos uma sessao -- e tres personagens.

**`DoAction(buffaction)` nao avisa o servidor.** Num cliente que preve, ele so
chama `locomotor:PreviewAction()`. Quem manda o RPC e o `preview_cb` do
buffaction, e quem define esse callback e quem CRIOU a acao: `DoActionButton`
define o seu, `OnLeftClick` o dele. O buffaction que sai de
`GetActionButtonAction(alvo)` vem cru, sem callback nenhum. Resultado: o
cliente rodava a animacao de colher, o recurso ficava intacto no servidor, e o
personagem **travava** em `doshortaction` com `CanLocomote=false` -- sem andar
nem agir, nao so pro bot. Mandar o servidor pra `idle` nao resolve: o estado
preso e local. Ver `E.act_on` e `E.unstick` em `executor.lua`.

**Action code montado na mao e descartado em silencio.** `RPC.UseItemFromInvTile`
com `ACTIONS.EAT.code` num item que nao aceita EAT: o RPC sai, nada acontece,
nenhum log dos dois lados. O planner pedia "eat" a cada 15 s enquanto a fome
caia. Pergunte ao jogo quais acoes existem
(`playeractionpicker:GetInventoryActions`) e execute uma delas.

**Fogueira no snapshot sem o estado do fogo = 45 planos perdidos.** O bot
passou tres horas e meia em pe a **1,1 de uma firepit com 0% de combustivel,
apagada**, a 11 graus e chovendo, repetindo `goto firepit` -- 45 anotacoes no
caderno, todas marcadas como "rendeu". Nada no snapshot distinguia fogo aceso
de fogo morto, entao o planner raciocinava certo ("preciso ficar no firepit
para aquecer") sobre um mundo que ele nao conseguia enxergar; e o reflexo de
temperatura corria pra mesma fogueira morta. O mesmo padrao das tags `edible`
e `workable` que faltavam: a cegueira nao da erro, da decisao absurda.

As tres tags sao do jogo e **chegam ao cliente** -- `burnable.lua` faz
`AddOrRemoveTag("fire", burning)`, e `componentactions.lua`, que roda no
cliente, decide acoes com elas:

| tag | significado |
| --- | --- |
| `fire` | queimando agora (`acesa` no snapshot) |
| `canlight` | apagada e acendivel |
| `fueldepleted` | sem combustivel |
| `BURNABLE_fueled` | aceita lenha (`aceita_lenha`) |

**Nao existe acao de "acender" uma fogueira sem tocha: lenha acende.**
`firepit.lua:52` (`onfuelchange`) chama `burnable:Ignite()` quando a secao de
combustivel sobe e ela nao esta queimando. Ou seja, `ADDFUEL` resolve os dois
problemas de uma vez -- por isso o vocabulario ganhou `fuel` e nao `light`.

**E a acao de abastecer nao e sempre `ADDFUEL`.** Chovendo, o jogo troca por
`ADDWETFUEL` (`componentactions.lua:1314`, `inst:GetIsWet()`). Pedir a errada
perde o RPC calado -- a mesma armadilha do action code montado na mao. Quem
escolhe e o jogo, via `GetUseItemActions(alvo, item)`. Medido na correcao:
`twigs -> ADDWETFUEL em firepit`, e no servidor `fuel 0% -> 4%,
IsBurning() = true`.

**Item do inventario no alvo precisa de target explicito no RPC.** O caminho
do cliente (`PlayerController:DoControllerUseItemOnSceneFromInvTile`) manda o
RPC **sem** target: quem joga de controle esta mirando, e o servidor resolve
pela mira. O bot nao tem mira. Mas o RPC aceita target
(`networkclientrpc.lua:773`, `optentity(target)`), e e assim que
`RemoteControllerUseItemOnSceneFromInvTile` manda. Ver `E.use_item_on`.

**O ambiente do mod nao tem `next`, `unpack` nem `pcall`.** `CreateEnvironment`
(`mods.lua`) da ao mod so `pairs ipairs print math table type string tostring
require Class TUNING GLOBAL`, sem metatable de fallback. Um `next(t)` solto da
erro em runtime; tem que ser `GLOBAL.next`. Funcao declarada sem `local` vira
global do mod -- no servidor, o `strict.lua` recusa (o guardiao que falhou 3x).

**O `json.encode` do DST gera escape que o JSON padrao recusa.** O catalogo de
97 KB voltou "Invalid \escape" na coluna 1782: descricao do menu com apostrofo
vira `\'`. Regex de "barra nao seguida de escape valido" nao serve -- quebra a
barra escapada seguida de letra. O bridge le os escapes aos pares
(`_json_tolerante`).

**Queda de conexao abre um popup que espera alguem clicar OK.**
`OnNetworkDisconnect` (`mainfunctions.lua:1810`) so volta ao menu pelo botao. No
Xvfb o bot ficou parado ali. O auto-connect embrulha a funcao e chama
`DoRestart(false)` 5 s depois.

**Pedir personagem fora da tela de personagem derruba a conexao.** Logo depois
da morte o jogo manda a retomada da sessao sozinho; o `SendSpawnRequestToServer`
do bot chegou junto, o servidor criou o WX-78 e o cliente caiu no mesmo
segundo. Depois disso `GetIsClient()` continuava `true` e o bot pediu personagem
290 vezes numa conexao morta. So pede com `LobbyScreen` ativa.

**"Ocupado" que encerra o intent e falha calada.** `use_item_on` devolvia `false`
com o personagem ocupado, e `cook`/`fuel` davam o intent por terminado -- intent
recebido, nada aconteceu, nenhum log. Agora devolve o motivo e quem chama tenta
no tick seguinte.

**Container que nao empilha recebe UM item por RPC.** A panela tem
`acceptsstacks = false`; `MoveInvItemFromAllOfSlot` move um e devolve o resto da
pilha ao mesmo slot (`container.lua`, "non-stacking container"). Encher a
panela sao 4 RPCs.

**Sem caminho e propriedade do lugar, nao da entidade.** Havia 9 `corn_cooked`
do outro lado da agua. Marcando um por vez, o bot gastou 12 s em cada -- e
morreu de fome de novo. Agora tudo a 5 unidades do alvo travado e marcado
junto, por 10 minutos.

**O delta de aprendizado atravessava a morte.** O par morte/renascimento caiu
em cima de um `gather corn_cooked`, e o caderno registrou que colher milho
rende +100 de vida e +53 de fome. O snapshot carrega `encarnacao` (o GUID muda
quando o jogo recria o personagem); a morte vira entrada propria no diario.

**`spoiled_food` nao e comida: comer TIRA 10 de fome e 1 de vida.** Ele carrega
`edible_GENERIC` como qualquer alimento, entao qualquer teste por tag o aceita
-- mas `prefabs/spoiledfood.lua:142` usa `TUNING.SPOILED_HUNGER`, que vale
**-10** (`tuning.lua:2067`), e `SPOILED_HEALTH = -1`. Nao e "alimenta pouco":
alimenta negativo.

Isso custou um personagem. Com fome 20 o bot comeu podre tres vezes seguidas
(-30 de fome) com sementes a 6,4 de distancia, e eu tinha ajudado de duas
formas: o plano B tinha um "ultimo recurso: so resta podre, come podre", e o
prompt afirmava que "comida podre nao te faz mal porque voce e um robo". A
segunda frase era minha invencao a partir do nome do personagem. O que o WX-78
tem de verdade e `eater:SetIgnoresSpoilage(true)` (`prefabs/wx78.lua:754`):
ele ignora a DETERIORACAO -- carne velha rende o valor cheio pra ele. Mas
`spoiled_food` e outro prefab, com valor negativo proprio, e isso vale pra
todo mundo.

Hoje `perception.lua` nao marca mais podre como `edible`, o ramo do plano B
deixou de existir e o prompt diz o numero. O oposto tambem importa: podre
**serve** de combustivel (`fuelvalue = SMALL_FUEL`) e de adubo.

**Quase toda comida e combustivel de fogueira, e isso e uma armadilha.** A tag
`BURNABLE_fuel` esta nas toras, nos gravetos -- e em praticamente todo
alimento, berries e milho assado incluidos. Sem filtro, `E.abastecer` queima o
jantar. Hoje o fallback de combustivel pula o que e `edible` e devolve a
recusa por extenso ("so tenho comida, e comida nao se queima; corte uma
arvore"), que chega ao planner em `ultima_falha` -- quem decide cortar a
arvore e ele.

O podre e a excecao que fecha a conta: como ele deixou de contar como `edible`
(acima), o filtro nao o protege, e e isso que se quer. `spoiled_food` esta em
primeiro lugar na lista de combustivel, antes da tora: queimar lixo nao custa
nada, e queimar graveto ou grama custa a ferramenta e a corda que eles viriam
a ser. Com 77 unidades na mochila, foi assim que a fogueira voltou a acender
sem gastar material.

**As tags `edible` e `workable` nao existem.** O jogo marca por TIPO:
`edible_VEGGIE`, `edible_MEAT`, `edible_BERRY` (de `AddTag("edible_"..foodtype)`
em components/edible.lua) e `CHOP_workable`, `MINE_workable`. Procurar a tag
generica nao da erro -- da `false` em tudo, sempre. O bot ficou com fome 44
carregando 20 berries e 6 cenouras, sem saber que eram comida, e o plano B,
que escolhe comida por essa flag, nao via nada pra comer.

**A tag `workable` nao existe.** Cada entidade trabalhavel recebe
`<ACAO>_workable`: `CHOP_workable` numa arvore, `MINE_workable` numa pedra. Com
`"workable"` no filtro de percepcao, arvore e pedra NUNCA entravam no snapshot
-- de 41 entidades num raio de 30, passava 1. E o efeito colateral enganava:
o planner continuava pedindo `chop evergreen` porque evergreen esta citado no
prompt, ou seja, inventava o alvo a partir da lista de acoes sem ver arvore
nenhuma, e a culpa parecia ser do executor.

**Action code nao se pega de tabela, nem da internet.** Em `actions.lua`:

```lua
table.insert(ACTION_IDS, k)
v.code = #ACTION_IDS        -- a POSICAO de insercao
```

O code e o indice numa tabela percorrida com `pairs`, que em Lua nao garante
ordem. Uma lista de codes copiada de um wiki fica errada na proxima
atualizacao do jogo, porque inserir uma acao renumera as seguintes -- e o
sintoma de um code errado e RPC descartado em silencio, sem erro em nenhum dos
dois lados. Leia o code em runtime, da BufferedAction que o jogo acabou de
oferecer, nunca de uma lista.

**Usar item de inventario tem seu proprio caminho.** `DoAction` e a replica
(`inv:ControllerUseItemOnSelfFromInvTile`) tem ramos que terminam em `return`
silencioso no cliente. O que funciona e mandar o RPC na mao com o code da acao
real: `RPC.ControllerUseItemOnSelfFromInvTile(code, item, mod_name)` pra comer,
`RPC.UseItemFromInvTile(code, item, nil, mod_name)` pra equipar. Medicao do
antes e depois: 8 berries e fome 20, dez eventos `berries -> EAT`, 45 s --
estoque intacto em 8 e fome caida pra 12. Depois da correcao: 3 berries
consumidas, fome 20 -> 41.

**O inventario tem um lock proprio.** `inventory_classified._busy`, lido por
`IsBusy()` antes de qualquer uso de item. Com ele preso nenhum EAT ou EQUIP
passa, e passa calado. Insistir em cima dele prende o personagem -- um
travamento diferente do stategraph, que exige limpar os dois.

**"Ocupado" nao e "travado".** Derrubar uma arvore leva varias machadadas e o
personagem fica em `doing` todo esse tempo, legitimamente. Um destrave
automatico que olhe so `IsDoingOrWorking()` aborta o corte no meio. A
assinatura do deadlock de predicao e `doing` **e** `CanLocomote() == false`.

**`strict.lua` recusa global nova.** `_MINHA_VAR = x` no console do servidor
falha com `variable '_MINHA_VAR' is not declared` -- e falha so no print, que
nao sai. Guarde estado em campo de entidade (`TheWorld._lab_guard`). Isto me
custou tres personagens: eu anunciava um guardiao que nunca tinha sido criado.
Confira sempre o print de confirmacao, nunca o envio do comando.

**`steam -applaunch` ignora o seu DISPLAY.** Ele so manda um comando IPC pro
Steam que JA esta rodando, e esse Steam lanca o jogo no ambiente dele --
inclusive no display dele. Resultado medido: a janela abriu no `:0`, na cara de
quem estava usando a maquina, com o Xvfb ignorado por completo. Lance a mesma
cadeia que o Steam usaria, mas como processo seu:
`SteamLinuxRuntime_soldier/_v2-entry-point --verb=waitforexitandrun --
SteamLinuxRuntime/scout-on-soldier-entry-point-v2 -- bin64/dontstarve_steam_x64`.

**O cliente precisa rodar de dentro de `data/`.** Shaders, anim e bundles sao
resolvidos por caminho relativo. Lancado de outro diretorio ele morre com
`Missing Shader 'shaders/font.ksh'` e um assert em `HWEffect.cpp(87)` -- o
arquivo existe, dentro de `data/databundles/shaders.zip`. O servidor dedicado
roda igual: o cwd do processo dele e `.../Dedicated Server/data`.

**`TheGlobalInstance` nao existe quando o modmain roda.** Ele nasce em
`main.lua:441`, depois dos mods. Agendar task nele direto do modmain falha
("TheGlobalInstance ainda nao existe"). A tela de multiplayer e construida bem
depois: `AddClassPostConstruct("screens/redux/multiplayermainscreen", ...)` e o
gancho que pega o menu com tudo pronto e ainda sem partida.

**Detectar o cliente por nome de processo tem duas armadilhas.** `pgrep -f`
casa com a propria linha de comando de quem procura, entao o script acusa um
cliente aberto que e ele mesmo -- o mesmo laco que ja matou um shell aqui via
`pkill -f`. E `pgrep -x` nao serve porque o kernel trunca o nome em 15
caracteres e `dontstarve_steam_x64` tem 20. O que funciona e ler
`/proc/PID/exe`: um shell que menciona o binario tem `exe = /bin/bash`.

**Editar o mod no projeto nao muda nada no jogo.** O jogo le a copia em
`mods/ai_survivor`. Rode `./install_mod.sh` -- eu perdi uma rodada de teste
depurando um auto-connect que nunca tinha sido instalado, e a pista estava na
lista de `modimport` do client_log, onde o arquivo novo nao aparecia.

**Invencibilidade congela a temperatura.** `temperature.lua:318` retorna de
`OnUpdate` quando `health:IsInvincible()`. Um teste de frio com god mode
ligado mede nada: o valor fica parado e parece que o reflexo nao funcionou.

**Firepit spawnada nasce apagada.** `InitializeFuelLevel(0)`: ela existe, da
pra ver, e nao aquece. O bot andou 40 unidades ate ela e continuou congelando.

**O bot e nomade.** Ele colhe, anda, colhe de novo -- 70 unidades em um
minuto. Cenario de teste montado num ponto fixo mede outra coisa dois minutos
depois. Use `./test_server.sh cenario <prefab>`, que monta em volta de onde
ele esta e limpa o resto.

**Recurso colhido continua existindo.** Um sapling colhido e a mesma entidade,
mesmo prefab, so sem a tag `pickable`. Sem a lista de esgotados do executor, o
bot reescolhia o arbusto que acabou de colher. Por isso o snapshot manda
`ready` por grupo, e nao so `n`.

**Prefab com nome de recurso pode ser bicho.** O planner pediu
`gather grassgekko` raciocinando que grama serve pra fabricar. Grassgekko e um
lagarto que imita grama e foge: o bot perseguiu de 17,8 pra 4,7 e depois pra
11, perdendo terreno.

**Alvo inalcancavel nao se afasta: ele TRAVA.** A regra de desistencia olhava
alvo que ganha distancia (presa que foge) e nao cobria o caso que matou um
personagem: `corn_cooked` a 7,7 do outro lado da agua. O log repetiu
`corn_cooked a 7.7 - andando` cinquenta vezes, com o decimal identico,
enquanto a fome ia de 27 a 0 -- e o planner, que recebia o intent como "em
andamento", nunca foi avisado de que aquele caminho nao existia; ele
reafirmava o mesmo alvo a cada plano. O teste certo e progresso, nao
afastamento: 12 s de caminhada sem encurtar 0,3 significa que nao ha caminho.
Desiste, marca o alvo e manda a recusa pro planner, que e quem escolhe outro.
Vale para `goto` tambem.

**A dieta do personagem esta em `FOODGROUP.OMNI`, nao na sua cabeca.**
`constants.lua:2047` lista os seis tipos que um jogador come: MEAT, VEGGIE,
INSECT, SEEDS, GENERIC, GOODIES. A lista que eu havia escrito a mao tinha
onze, e os extras nao eram inofensivos: com ELEMENTAL dentro, o snapshot
passou a chamar **flint de comida** (`prefabs/flint.lua:43`, foodtype
ELEMENTAL, hungervalue 1 -- isso e comida de Rock Lobster). Um bot com fome 7
ia mastigar pedra. O WX-78 ganha GEARS por cima, de
`eater:SetCanEatGears()` (`prefabs/wx78.lua:755`).

**`edible` no inventario nao basta: comida no CHAO tambem precisa de marca.**
Por muito tempo so os itens da mochila vinham marcados, e o planner nao tinha
como saber que o milho assado a 22 unidades era comida. Com a mochila cheia de
podre (que nao alimenta) e 10 milhos por perto, nenhum plano foi busca-los. O
grupo em `nearby` agora traz `comida: true`, pelo mesmo critario do
inventario. E o plano B parou de decidir por uma lista de palavras no nome do
prefab ("berry", "carrot"...), que deixava `corn_cooked` e `fishmeat` de fora.

**Tolerancia de perseguicao tem que ser proporcional.** Com margem fixa de 3
unidades, um alvo a 23 era abandonado so por o pathing desviar de uma arvore:
"sapling esta se afastando (22.9 -> 26.2)". Sapling nao anda.

**Chave invalida em `worldgenoverride.lua` e ignorada sem erro.** O jogo faz
sanity-check no boot, reclama no log e sobe com o default. Duas das minhas
passaram batido: `lunar_mutations` (nao existe) e
`dropeverythingondespawn = "none"` (validos: `default`, `always`). Depois de
editar: `grep "WARNING! Found" .../Master/server_log.txt`

**O console do servidor executa linha por linha.** Um `local` declarado na
primeira linha nao existe na segunda.

**`world_size = "small"` falha na geracao.** O mundo de 50 nao cabe todas as
tarefas: 3 tentativas perdidas antes de pegar. Use `medium`.

## Arquivos

```
README.md                     este arquivo
install_mod.sh                copia o mod pra pasta de mods do DST
run_bot_headless.sh           cliente sem janela (login | run | ver)
find_dst.sh                   acha a instalacao do jogo (find_dst())
test_server.sh                laboratorio: start/stop/status/log/cmd/cenario/
                              spawn/give/fome/vida/sanidade/temp/estacao/
                              diaseguinte/curar/onde/fogueira/guardiao
watch.py                      acompanha o bot em tempo real
                              (--eventos --tag --grep --uma-vez)

bridge/server.py              planner HTTP + memoria, caderno, sentidos, fila, plano B
bridge/dados_jogo.py          enciclopedia do jogo (Scrapbook) e descricoes
bridge/scrapbook2json.lua     converte o Scrapbook em JSON (roda no `lua`)
bridge/livro.py               livro de receitas, o que falta, de onde cada coisa vem
bridge/juizo.py               estacoes, lutas, avisos, desgaste e validade
bridge/memoria.json           memoria em disco (gerado; sobrevive a restart)
bridge/diario.md              diario legivel do bot (gerado)
bridge/dados_jogo.json        cache do Scrapbook (gerado por versao do jogo)
bridge/receitas.json          cache do catalogo de receitas (gerado)
bridge/gasto_pago.json        gasto acumulado da reserva paga (gerado)
bridge/run_openrouter.sh      sobe o bridge num modelo free do OpenRouter
bridge/list_free_models.py    lista os modelos :free disponiveis

mod/ai_survivor/modmain.lua   loop de 0,5 s, log unico (AISURVIVOR.log),
                              hook_falhas e ganchos de tela
mod/ai_survivor/config.lua    bridge_url, intervalos, chat_trigger, raio de
                              visao, leader_name, personagem, flags de dev

scripts/ai/knowledge.lua      catalogo de receitas, estado do craft, panela
scripts/ai/perception.lua     snapshot: vitais, umidade, inventario (edible,
                              fuel, cura, desgaste, frescor), equipado, nearby
                              (ready, comida, fogo, sem_caminho), relogio,
                              bau aberto, avisos, ultima_falha, falas
scripts/ai/bridge.lua         POST /plan + GET /intent (duas fases)
scripts/ai/executor.lua       intent -> acao, unstick, build (ate a estacao),
                              use_item, use_item_on, fuel, cook, cookpot, dry,
                              plant, drop/store/take, alvo sem caminho
scripts/ai/reflex.lua         comer, fugir, temperatura, avisar da noite
scripts/ai/devreload.lua      hot-reload dos modulos de IA
scripts/ai/telemetry.lua      empurra estado e eventos 1x/s pro bridge
scripts/ai/autoconnect.lua    conecta no servidor e escolhe personagem sozinho
```

Rotas do bridge: `POST /plan`, `GET /intent`, `GET /health`, `GET /last`,
`GET /state`, `GET /events?n=&tag=&grep=`, `GET /memoria`, `GET /diario`,
`GET /sentidos`, `GET|POST /receitas`, `GET /dev`, `GET /connect`,
`POST /telemetry`, `POST /forcar`.
