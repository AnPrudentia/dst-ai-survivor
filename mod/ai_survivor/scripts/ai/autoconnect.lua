-- Auto-connect: o cliente headless entra no servidor sozinho.
--
-- Sem isto o run_bot_headless.sh sobe o jogo e PARA no menu -- nao existe
-- argumento de linha de comando no DST pra conectar num IP, e dentro do Xvfb
-- nao ha ninguem pra clicar.
--
-- c_connect so funciona fora de partida (consolecommands.lua:477 testa
-- InGamePlay), entao a tentativa acontece no menu e para sozinha quando o
-- mundo carrega. No cliente de uma pessoa, que entra no jogo pela interface,
-- isto nunca dispara: ao chegar em jogo InGamePlay() ja e true.
--
-- O endereco e a SENHA vem do bridge (GET /connect), que por sua vez le
-- ~/.config/secrets/dst.env. Senha de servidor nao fica em arquivo de mod,
-- que e copiado, versionado e lido por qualquer coisa.

local A = {}
AISURVIVOR.autoconnect = A

A.tentativas = 0
A.proxima = 0
A.conectando = false
A.destino = nil
A.task = nil

local MAX_TENTATIVAS = 30
local GAP = 4

local function log(...)
    GLOBAL.print("[ai_survivor][conn]", ...)
    if AISURVIVOR.telemetry ~= nil then AISURVIVOR.telemetry.event("conn", ...) end
end

local function parar()
    if A.task ~= nil then
        A.task:Cancel()
        A.task = nil
    end
end

local function tentar()
    -- Com personagem no mundo: nada a fazer, mas a task CONTINUA viva. Se o
    -- bot morrer, ele volta pra tela de personagem e e aqui que se resolve.
    --
    -- O teste e ThePlayer, NAO InGamePlay(). InGamePlay ja e true na tela de
    -- escolha de personagem -- ela faz parte da partida. Usando InGamePlay o
    -- codigo concluia "ja estou jogando" enquanto o servidor contava zero
    -- jogadores, e ficava de prontidao pra sempre sem nunca escolher ninguem.
    if GLOBAL.ThePlayer ~= nil then
        if not A.avisou_em_jogo then
            log("com personagem no mundo - auto-connect de prontidao")
            A.avisou_em_jogo = true
        end
        A.tentativas = 0
        A.pedidos_personagem = 0
        return
    end
    A.avisou_em_jogo = false

    if A.tentativas >= MAX_TENTATIVAS then
        if A.tentativas == MAX_TENTATIVAS then
            log("sem conseguir conectar em", MAX_TENTATIVAS, "tentativas - esperando")
            A.tentativas = A.tentativas + 1
        end
        -- Nao mata a task: o servidor pode voltar. So espera mais entre
        -- tentativas pra nao martelar.
        A.proxima = AISURVIVOR.now() + 30
        A.tentativas = MAX_TENTATIVAS
        return
    end

    local now = AISURVIVOR.now()
    if now < A.proxima then return end
    A.proxima = now + GAP

    -- Primeiro descobre pra onde ir. O bridge so responde com destino quando
    -- foi iniciado com AI_SURVIVOR_AUTOCONNECT=1, entao um bridge comum nunca
    -- arrasta um cliente pra dentro de servidor nenhum.
    if A.destino == nil then
        if A.conectando then return end
        A.conectando = true
        local ok = GLOBAL.pcall(function()
            GLOBAL.TheSim:QueryServer(AISURVIVOR.cfg.bridge_url .. "/connect",
                function(result, is_successful)
                    A.conectando = false
                    if not is_successful or result == nil then return end
                    local decoded, data = GLOBAL.pcall(GLOBAL.json.decode, result)
                    if not decoded or GLOBAL.type(data) ~= "table" then return end
                    if data.ip == nil or data.ip == "" then
                        log("bridge nao tem destino configurado - auto-connect desligado")
                        parar()
                        return
                    end
                    A.destino = data
                    log("destino:", data.ip .. ":" .. GLOBAL.tostring(data.port))
                end, "GET")
        end)
        if not ok then A.conectando = false end
        return
    end

    -- Ja conectado mas fora de partida = tela de escolha de personagem.
    -- Isso acontece sempre que o bot MORRE: o jogo apaga a sessao
    -- ("Deleting user: session/...") e espera alguem escolher de novo. Dentro
    -- do Xvfb nao ha ninguem pra clicar, e sem isto o bot morre uma vez e
    -- nunca mais volta -- foi exatamente o que aconteceu no teste de
    -- sobrevivencia.
    local conectado = false
    local okc, v = GLOBAL.pcall(function() return GLOBAL.TheNet:GetIsClient() end)
    if okc then conectado = v and true or false end

    -- Dentro da partida mas sem personagem = tela de escolha. E o estado em
    -- que o bot fica depois de morrer.
    local na_partida = false
    local okg, g = GLOBAL.pcall(function() return GLOBAL.InGamePlay() end)
    if okg then na_partida = g and true or false end

    -- So pede personagem com a TELA DE PERSONAGEM de fato na frente.
    --
    -- Antes bastava "conectado e sem ThePlayer", e isso valia em dois estados
    -- errados. Logo depois da morte, o proprio jogo esta mandando o pedido de
    -- retomada da sessao ("Attempting to send resume request"); o nosso
    -- SendSpawnRequestToServer chegou junto, o servidor criou o WX-78 e no
    -- mesmo segundo o cliente caiu. E depois da queda GetIsClient() continua
    -- true: o bot passou 290 tentativas pedindo personagem numa conexao morta.
    -- A tela que o jogo empurra pra escolher e "LobbyScreen"
    -- (screens/redux/lobbyscreen.lua:512, empurrada em mainfunctions.lua:2039).
    local tela = nil
    GLOBAL.pcall(function()
        local s = GLOBAL.TheFrontEnd:GetActiveScreen()
        tela = s ~= nil and s.name or nil
    end)
    if conectado and tela == "LobbyScreen" then
        A.pedidos_personagem = (A.pedidos_personagem or 0) + 1
        local quem = AISURVIVOR.cfg.character or "wx78"

        -- SendSpawnRequestToServer, e nao SendLobbyCharacterRequestToServer.
        --
        -- O segundo so vale nos modos que esperam todos os jogadores (Forge,
        -- Gorge): lobbyscreen.lua usa aquele dentro de
        -- `if GetGameModeProperty("lobbywaitforallplayers")`. Em survival e
        -- endless o caminho e StartGame -> OnUserPickedCharacter ->
        -- SendSpawnRequestToServer (mainfunctions.lua:2027). Pedindo pelo
        -- outro, o servidor ignorava -- 50 tentativas sem nenhum efeito.
        if A.pedidos_personagem <= 3 or A.pedidos_personagem % 10 == 0 then
            log("na tela de personagem, pedindo", quem,
                "(tentativa " .. A.pedidos_personagem .. ")")
        end
        GLOBAL.pcall(function()
            GLOBAL.TheNet:SendSpawnRequestToServer(quem)
        end)
        return
    end

    -- Conectado, sem personagem e sem tela de personagem: transicao (morte,
    -- carregamento do mundo). Esperar e o certo; c_connect aqui nao faz nada.
    if conectado and na_partida then return end

    A.tentativas = A.tentativas + 1
    local d = A.destino
    log("tentativa", A.tentativas, "->", d.ip .. ":" .. GLOBAL.tostring(d.port))

    local ok, aceitou = GLOBAL.pcall(function()
        return GLOBAL.c_connect(d.ip, d.port, d.password)
    end)
    if ok and aceitou then
        A.pediu_conexao = true
        log("conexao aceita, carregando o mundo")
    end
end

-- Queda de conexao, sem ninguem pra clicar.
--
-- OnNetworkDisconnect (mainfunctions.lua:1810) mostra um popup e so volta ao
-- menu quando alguem aperta OK (doquit -> DoRestart). No Xvfb o bot ficava
-- naquele popup pra sempre. Aqui o original roda normalmente -- inclusive
-- SerializeUserSession, que guarda a sessao -- e, alguns segundos depois, o
-- bot faz o que o botao faria: DoRestart(false), de volta ao menu, onde o
-- auto-connect recomeca do zero.
local REINICIO_APOS_QUEDA = 5

local function instalar_gancho_queda()
    if A._gancho_queda or GLOBAL.OnNetworkDisconnect == nil then return end
    local original = GLOBAL.OnNetworkDisconnect
    GLOBAL.OnNetworkDisconnect = function(message, ...)
        log("conexao caiu:", GLOBAL.tostring(message), "- voltando ao menu em",
            REINICIO_APOS_QUEDA, "s")
        local r = { original(message, ...) }
        local host = GLOBAL.TheGlobalInstance
        if host ~= nil and host.DoStaticTaskInTime ~= nil then
            host:DoStaticTaskInTime(REINICIO_APOS_QUEDA, function()
                GLOBAL.pcall(function() GLOBAL.DoRestart(false) end)
            end)
        end
        return GLOBAL.unpack(r)
    end
    A._gancho_queda = true
end

-- Chamado do modmain quando cfg.auto_connect e true.
function A.start()
    instalar_gancho_queda()
    -- A task morre a cada recarga de Lua do jogo, entao start() e chamado de
    -- novo em cada tela. Agendar duas vezes faria duas tentativas por segundo.
    if A.task ~= nil then return end

    local host = GLOBAL.TheGlobalInstance
    if host == nil or host.DoStaticPeriodicTask == nil then
        log("TheGlobalInstance ainda nao existe - auto-connect nao agendado")
        return
    end
    -- staticScheduler: fora de partida o relogio de simulacao nao anda.
    A.task = host:DoStaticPeriodicTask(1, tentar)
    log("auto-connect armado")
end
