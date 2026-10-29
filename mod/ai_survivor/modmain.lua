-- AI Survivor: companion de IA que joga DST como um player de verdade.
-- Mod CLIENT-SIDE. Habilite somente no cliente do bot, nunca no seu.

GLOBAL.setmetatable(env, { __index = function(t, k) return GLOBAL.rawget(GLOBAL, k) end })

AISURVIVOR = {}
AISURVIVOR.cfg = GLOBAL.kleiloadlua(MODROOT .. "config.lua")()
AISURVIVOR.chat = {}          -- ultimas mensagens do chat
AISURVIVOR.last_plan = 0
AISURVIVOR.force_plan = false

-- Guardados pro hot-reload: kleiloadlua le o arquivo do disco e setfenv dá a
-- ele o mesmo ambiente que o modimport daria. Ver scripts/ai/devreload.lua.
AISURVIVOR.modroot = MODROOT
AISURVIVOR.modenv = env

local cfg = AISURVIVOR.cfg

-- Dois relogios, cada um pra uma coisa:
--
-- now()    GetStaticTime() = TheSim:GetStaticTick(). Nao para nunca. Serve pro
--          que e independente do jogo: timeout de requisicao HTTP e o proprio
--          agendamento do loop.
-- simnow() GetTime() = TheSim:GetTick(). Congela no "Server Autopaused", que e
--          exatamente o que o dono faz de proposito apertando ESC pra nao
--          gastar tempo de jogo.
--
-- A cadencia do planner e a idade do intent usam simnow(), e isso e
-- deliberado: com o jogo pausado o bot nao consegue agir, entao chamar o LLM
-- seria queimar cota a troco de nada. Pausa parada = zero gasto.
function AISURVIVOR.now()
    return GLOBAL.GetStaticTime ~= nil and GLOBAL.GetStaticTime() or GLOBAL.GetTime()
end

function AISURVIVOR.simnow()
    return GLOBAL.GetTime()
end

-- Detecta pausa comparando o tempo de simulacao entre ticks. Nao depende de
-- API de rede nenhuma: se o relogio do jogo nao andou, o jogo esta parado.
AISURVIVOR.last_simtime = -1
AISURVIVOR.paused = false

-- Intent que nao conclui em STALE_INTENT segundos e descartado, pro planner
-- ter outra chance em vez de ficar preso num alvo inalcancavel.
local STALE_INTENT = 45

-- Ponto unico de log: escreve no client_log E alimenta a telemetria, pra que
-- acompanhar o bot nao dependa de ler arquivo bufferizado.
function AISURVIVOR.log(tag, ...)
    if not AISURVIVOR.cfg.debug then return end
    GLOBAL.print("[ai_survivor]" .. (tag ~= "" and ("[" .. tag .. "]") or ""), ...)
    if AISURVIVOR.telemetry ~= nil then
        AISURVIVOR.telemetry.event(tag ~= "" and tag or "loop", ...)
    end
end

local function log(...)
    AISURVIVOR.log("", ...)
end

modimport("scripts/ai/knowledge.lua")
modimport("scripts/ai/perception.lua")
modimport("scripts/ai/bridge.lua")
modimport("scripts/ai/executor.lua")
modimport("scripts/ai/reflex.lua")
modimport("scripts/ai/telemetry.lua")
modimport("scripts/ai/autoconnect.lua")
modimport("scripts/ai/devreload.lua")

-- ---------------------------------------------------------------- chat
-- Guarda as ultimas mensagens pro planner ter contexto de conversa.
--
-- Nao toda mensagem dispara replanejamento: conversa de outros players no
-- servidor queimaria a cota diaria do provider. So o lider, ou uma mensagem
-- que chama o bot pelo nome, vale uma chamada.
local function is_for_me(name, message)
    if cfg.leader_name ~= nil and name == cfg.leader_name then return true end
    if cfg.chat_trigger ~= nil then
        return GLOBAL.string.find(GLOBAL.string.lower(message), GLOBAL.string.lower(cfg.chat_trigger), 1, true) ~= nil
    end
    return false
end

-- A propria fala do bot volta pelo chat. Sem este filtro ela se dispara
-- sozinha: o bot diz "nada", o chat_trigger "ada" casa, e cada fala vira
-- uma chamada nova ao planner queimando cota.
local function is_me(name)
    local me = GLOBAL.ThePlayer ~= nil and GLOBAL.ThePlayer.name or nil
    return me ~= nil and name == me
end

local function remember_chat(name, message)
    if message == nil or message == "" then return end
    name, message = GLOBAL.tostring(name), GLOBAL.tostring(message)
    GLOBAL.table.insert(AISURVIVOR.chat, { who = name, text = message })
    while #AISURVIVOR.chat > 8 do GLOBAL.table.remove(AISURVIVOR.chat, 1) end

    if not is_me(name) and is_for_me(name, message) then
        AISURVIVOR.force_plan = true
        log("chamado por", name, ":", message)
    end
end

local function hook_chat()
    local ok = GLOBAL.pcall(function()
        GLOBAL.ChatHistory:AddChatHistoryListener(function(chat_type, name, prefab, message)
            remember_chat(name, message)
        end)
    end)
    if not ok then log("ChatHistory indisponivel: contexto de conversa desligado") end
end

-- ------------------------------------------------------- falhas e falas
-- Guarda a ultima recusa do jogo e as ultimas falas automaticas do
-- personagem. As duas coisas vao no snapshot: sao a voz do mundo explicando
-- o que o bot nao consegue ver sozinho.
AISURVIVOR.ultima_falha = nil
AISURVIVOR.falas = {}

function AISURVIVOR.hook_falhas(player)
    if player == nil or player.ListenForEvent == nil then return end
    if player._aisurvivor_hooked then return end
    player._aisurvivor_hooked = true

    player:ListenForEvent("actionfailed", function(inst, data)
        if data == nil or data.action == nil then return end
        local acao = data.action.action ~= nil and data.action.action.id or "?"
        local motivo = data.reason or "sem motivo declarado"
        AISURVIVOR.ultima_falha = {
            acao = GLOBAL.tostring(acao),
            motivo = GLOBAL.tostring(motivo),
            em = AISURVIVOR.simnow(),
        }
        AISURVIVOR.log("falha", acao, "recusada:", motivo)
    end)

    -- Falas automaticas do personagem. O WX-78 comenta o que examina, avisa
    -- de fome e de frio: e informacao do jogo em linguagem natural, que o
    -- planner le melhor que qualquer numero.
    local ok = GLOBAL.pcall(function()
        local talker = player.components ~= nil and player.components.talker or nil
        if talker == nil or talker.Say == nil then return end
        local say_original = talker.Say
        talker.Say = function(self, texto, ...)
            if texto ~= nil and texto ~= "" then
                GLOBAL.table.insert(AISURVIVOR.falas, {
                    texto = GLOBAL.tostring(texto),
                    em = AISURVIVOR.simnow(),
                })
                while #AISURVIVOR.falas > 6 do
                    GLOBAL.table.remove(AISURVIVOR.falas, 1)
                end
            end
            return say_original(self, texto, ...)
        end
    end)
    if not ok then log("nao consegui escutar as falas do personagem") end
end

-- ---------------------------------------------------------------- loop
-- O intent pode chegar pela resposta do POST ou, no caso normal, por um
-- GET /intent alguns segundos depois. Mesmo destino nos dois casos.
function AISURVIVOR.on_intent(intent)
    AISURVIVOR.executor.apply(intent)
end

local function plan_now()
    local snapshot = AISURVIVOR.perception.snapshot(cfg)
    if snapshot == nil then
        -- Caminho silencioso que me custou uma sessao de debug: sem este log,
        -- snapshot nil parecia "o bridge nao respondeu".
        log("snapshot nil: ThePlayer ou TheWorld ainda nao prontos")
        return
    end
    snapshot.chat = AISURVIVOR.chat
    snapshot.current_action = AISURVIVOR.executor.current and AISURVIVOR.executor.current.action or "none"

    AISURVIVOR.bridge.plan(snapshot, AISURVIVOR.on_intent)
end

-- Heartbeat: sem isto, um loop que nao roda e um loop que nao loga, e os
-- dois sao indistinguiveis no client_log.
AISURVIVOR.ticks = 0

local function tick()
    AISURVIVOR.ticks = AISURVIVOR.ticks + 1
    local n = AISURVIVOR.ticks
    local beat = n <= 3 or n % 40 == 0   -- primeiros 3 ticks, depois a cada 20s

    if GLOBAL.ThePlayer == nil then
        if beat then log("tick", n, "- ThePlayer nil, aguardando") end
        return
    end

    -- Antes de qualquer coisa, e mesmo com o jogo pausado: recarregar codigo
    -- durante a pausa e o caso mais comum de todos.
    AISURVIVOR.devreload.tick()
    AISURVIVOR.telemetry.tick()

    local simnow = AISURVIVOR.simnow()
    local E = AISURVIVOR.executor

    AISURVIVOR.paused = (simnow == AISURVIVOR.last_simtime)
    AISURVIVOR.last_simtime = simnow

    -- Busca o plano pronto e destrava requisicao que nunca voltou. Roda antes
    -- do teste de pausa de proposito: o plano pedido antes do ESC precisa ser
    -- recolhido, senao o bridge fica marcado como "planejando" pra sempre.
    -- Rede nao pausa, entao relogio estatico la dentro.
    AISURVIVOR.bridge.tick(AISURVIVOR.on_intent)

    -- Tela que pausa o mundo (placa recem-assentada abre a de escrever, e
    -- ela chama SetAutopaused): sem fechar, o servidor fica parado pra sempre.
    if E.fechar_telas ~= nil then E.fechar_telas() end

    if AISURVIVOR.paused then
        if beat then log("tick", n, "- jogo pausado, sem planejar (zero gasto)") end
        return
    end

    -- Intent preso: solta pro planner decidir de novo. Idade em tempo de jogo,
    -- que e o tempo que o bot realmente teve pra agir.
    if E.current ~= nil and (simnow - E.started_at) > STALE_INTENT then
        log("intent", E.current.action, E.current.target or "",
            "sem concluir em", GLOBAL.math.floor(simnow - E.started_at) .. "s, descartando")
        E.current = nil
        E.target_ent = nil
    end

    -- Reflexo tem prioridade: se disparou, nao executa o intent neste tick.
    if AISURVIVOR.reflex.tick() then
        if beat then log("tick", n, "- reflexo assumiu") end
        return
    end

    E.tick()

    local since = simnow - AISURVIVOR.last_plan
    local due = since >= cfg.plan_interval
    local idle = E.current == nil

    if beat then
        local px, pz = 0, 0
        if GLOBAL.ThePlayer.Transform ~= nil then
            local x, _, z = GLOBAL.ThePlayer.Transform:GetWorldPosition()
            px, pz = GLOBAL.math.floor(x), GLOBAL.math.floor(z)
        end
        log("tick", n,
            "| pos:", px .. "," .. pz,
            "| intent:", idle and "nenhum" or E.current.action,
            "| since:", GLOBAL.math.floor(since),
            "| inflight:", AISURVIVOR.bridge.inflight,
            "| planejando:", AISURVIVOR.bridge.waiting,
            "| ok/fail:", AISURVIVOR.bridge.ok_count .. "/" .. AISURVIVOR.bridge.fail_count)
    end

    -- Piso rigido: nada chama o planner antes disso, nem pedido no chat.
    if since < cfg.min_plan_gap then return end

    if AISURVIVOR.force_plan or (due and idle) or since >= (cfg.plan_interval * 4) then
        AISURVIVOR.force_plan = false
        AISURVIVOR.last_plan = simnow
        plan_now()
    end
end

local started = false
local function start()
    if started then return end
    started = true
    log("iniciando. bridge:", cfg.bridge_url)
    hook_chat()

    -- staticScheduler, nao o scheduler normal: DoPeriodicTask roda em tempo de
    -- jogo e congela junto com o "Server Autopaused", que acontece sempre que
    -- o unico player para de se mexer. O loop do agente nao pode parar com ele.
    local task = GLOBAL.ThePlayer:DoStaticPeriodicTask(0.5, tick)
    AISURVIVOR.loop_owner = GLOBAL.ThePlayer
    log("loop agendado:", task ~= nil and "ok" or "FALHOU")

    AISURVIVOR.executor.say("companion online")
end

-- O auto-connect vive FORA do AddPlayerPostInit: ele tem que rodar no menu,
-- quando ainda nao existe player nenhum. E o unico pedaco do mod assim.
--
-- E nao pode ser armado aqui direto: TheGlobalInstance, que e quem agenda a
-- task, so nasce em main.lua:441 -- depois do modmain rodar. Medido no
-- headless: "TheGlobalInstance ainda nao existe - auto-connect nao agendado".
--
-- A tela inicial de multiplayer e construida bem depois disso, entao e o
-- gancho certo: quando ela aparece, ha o que agendar e ainda nao ha partida.
if cfg.auto_connect then
    -- Dois ganchos, porque sao dois momentos diferentes e os dois acontecem:
    --
    --  multiplayermainscreen -- menu inicial: conectar no servidor.
    --  lobbyscreen           -- tela de escolha de personagem, que aparece ao
    --                           entrar e TODA VEZ que o bot morre.
    --
    -- Nao da pra armar so uma vez no boot: ao carregar o mundo o jogo
    -- descarrega o Lua inteiro (lua_close / ReleaseAll no client_log), e a
    -- task morre junto com TheGlobalInstance. Depois da morte o jogo volta
    -- direto pro lobby, sem passar pelo menu -- sem este segundo gancho o bot
    -- morria uma vez e nunca mais voltava.
    local function armar()
        if AISURVIVOR.autoconnect ~= nil then
            AISURVIVOR.autoconnect.start()
        end
    end
    AddClassPostConstruct("screens/redux/multiplayermainscreen", armar)
    AddClassPostConstruct("screens/redux/lobbyscreen", armar)
end

AddPlayerPostInit(function(player)
    player:DoTaskInTime(2, function()
        if GLOBAL.ThePlayer == nil or player ~= GLOBAL.ThePlayer then return end

        -- Trocar de shard (entrar na caverna) destroi a entidade do player e
        -- cria outra. A task antiga morre com ela, entao o loop precisa ser
        -- reagendado na entidade nova.
        if started and AISURVIVOR.loop_owner ~= GLOBAL.ThePlayer then
            log("player trocou de shard, reagendando o loop")
            started = false
        end

        start()

        -- O jogo sabe POR QUE uma acao falhou e diz em voz alta: o evento
        -- actionfailed carrega data.reason, que player_common.lua transforma
        -- na fala do personagem (GetActionFailString). Capturar isso e o que
        -- faltou em todos os bugs desta sessao -- o bot mandava RPC, nada
        -- acontecia, e nenhum dos dois lados explicava.
        AISURVIVOR.hook_falhas(player)
    end)
end)
