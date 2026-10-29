-- Canal HTTP do mod pro bridge Python.
--
-- TheSim:QueryServer e a unica saida de rede do sandbox Lua do DST.
-- Assinatura: TheSim:QueryServer(url, callback, method, post_data)
-- callback(result_string, is_successful, result_code)
--
-- Por que o fluxo tem duas fases em vez de um POST que devolve o intent:
-- o QueryServer corta a conexao por volta de 10 s. O modelo free leva 9-12 s
-- pra responder, e metade dos planos morria no timeout (log do mod:
-- "falhou: http 100") enquanto o bridge calculava um intent pra ninguem.
--
--   fase 1  POST /plan    manda o snapshot, volta em milissegundos
--   fase 2  GET  /intent  a cada POLL_GAP, ate o intent estar pronto
--
-- Assim a latencia do LLM nao compete mais com o timeout do jogo: nenhuma
-- requisicao fica aberta tempo suficiente pra ser cortada.
--
-- Cuidado aprendido na pratica: quando nada responde na porta, o callback
-- pode simplesmente nunca ser chamado. Sem o timeout abaixo, inflight fica
-- true pra sempre e o planner congela calado.

local TheSim = GLOBAL.TheSim
local json = GLOBAL.json

local B = {}
AISURVIVOR.bridge = B

B.inflight = false        -- requisicao HTTP aberta agora (POST ou GET)
B.inflight_since = 0
B.waiting = false         -- o bridge aceitou o snapshot e esta planejando
B.waiting_since = 0
B.next_poll = 0
B.last_error = nil
B.ok_count = 0
B.fail_count = 0

local TIMEOUT = 8         -- por requisicao; as duas fases sao curtas agora
local POLL_GAP = 1.0      -- intervalo entre GETs enquanto o plano nao sai
local WAIT_LIMIT = 45     -- desiste de esperar o planner e libera outro POST

local function log(...)
    AISURVIVOR.log("bridge", ...)
end

local function fail(msg)
    B.inflight = false
    B.fail_count = B.fail_count + 1
    B.last_error = msg
    log("falhou:", msg)
end

-- Decodifica a resposta das duas rotas. Devolve a tabela ou nil.
local function decode(result)
    local ok, data = GLOBAL.pcall(json.decode, result)
    if not ok or GLOBAL.type(data) ~= "table" then
        log("resposta nao parseavel:", GLOBAL.tostring(result):sub(1, 200))
        return nil
    end
    return data
end

-- Trata o corpo que veio de /plan ou /intent. on_intent so e chamado quando
-- ha mesmo um intent pronto.
local function handle(data, on_intent)
    local status = data.status

    if data.action ~= nil then          -- intent pronto (ready, ou erro rapido)
        B.waiting = false
        B.ok_count = B.ok_count + 1
        log("intent:", data.action, data.target or "", "|", data.reason or "")
        on_intent(data)
        return
    end

    if status == "started" or status == "busy" or status == "pending" then
        if not B.waiting then
            B.waiting = true
            B.waiting_since = AISURVIVOR.now()
        end
        B.next_poll = AISURVIVOR.now() + POLL_GAP
        return
    end

    -- "idle" sem intent: nada a buscar. Pode acontecer se outro GET levou o
    -- resultado antes. Para de esperar e deixa o planner pedir de novo.
    B.waiting = false
    if status ~= "idle" then
        B.fail_count = B.fail_count + 1
        B.last_error = "status inesperado: " .. GLOBAL.tostring(status)
        log(B.last_error)
    end
end

local function request(url, method, body, on_intent)
    B.inflight = true
    B.inflight_since = AISURVIVOR.now()

    local ok, err = GLOBAL.pcall(function()
        TheSim:QueryServer(url, function(result, is_successful, result_code)
            B.inflight = false
            if not is_successful or result == nil then
                fail("http " .. GLOBAL.tostring(result_code))
                return
            end
            local data = decode(result)
            if data == nil then
                B.fail_count = B.fail_count + 1
                B.last_error = "json invalido"
                return
            end
            handle(data, on_intent)
        end, method, body)
    end)

    if not ok then
        B.inflight = false
        B.fail_count = B.fail_count + 1
        B.last_error = "QueryServer indisponivel: " .. GLOBAL.tostring(err)
        log(B.last_error, "<- precisa do plano B (SetPersistentString + watcher)")
        return false
    end
    return true
end

-- Fase 1: entrega o snapshot. Nao espera o LLM.
function B.plan(snapshot, on_intent)
    if B.inflight then
        log("pulando: requisicao anterior ainda em voo")
        return false
    end
    if B.waiting then
        log("pulando: bridge ainda planejando o snapshot anterior")
        return false
    end

    local encoded_ok, body = GLOBAL.pcall(json.encode, snapshot)
    if not encoded_ok then
        log("falha ao serializar o snapshot:", GLOBAL.tostring(body))
        return false
    end

    local url = AISURVIVOR.cfg.bridge_url .. "/plan"
    log("POST", url, "(" .. #body .. " bytes)")
    return request(url, "POST", body, on_intent)
end

-- Chamado a cada tick: destrava requisicao perdida e busca o plano pronto.
function B.tick(on_intent)
    local now = AISURVIVOR.now()

    if B.inflight and (now - B.inflight_since) > TIMEOUT then
        fail("sem resposta em " .. TIMEOUT .. "s - o bridge esta rodando em "
             .. AISURVIVOR.cfg.bridge_url .. "?")
    end

    if not B.waiting then return end

    if (now - B.waiting_since) > WAIT_LIMIT then
        B.waiting = false
        B.fail_count = B.fail_count + 1
        B.last_error = "planner nao respondeu em " .. WAIT_LIMIT .. "s"
        log(B.last_error)
        return
    end

    if B.inflight or now < B.next_poll then return end
    request(AISURVIVOR.cfg.bridge_url .. "/intent", "GET", nil, on_intent)
end

-- Canal separado do planner. Um GET de desenvolvimento nunca pode ocupar a
-- vaga de uma requisicao de plano, nem falsear ok_count/fail_count.
B.dev_inflight = false

function B.dev_get(path, cb)
    if B.dev_inflight then return false end
    B.dev_inflight = true
    local ok = GLOBAL.pcall(function()
        TheSim:QueryServer(AISURVIVOR.cfg.bridge_url .. path, function(result, is_successful)
            B.dev_inflight = false
            if not is_successful or result == nil then return end
            local decoded, data = GLOBAL.pcall(json.decode, result)
            if decoded and GLOBAL.type(data) == "table" then cb(data) end
        end, "GET")
    end)
    if not ok then B.dev_inflight = false end
    return ok
end

-- Compatibilidade: o nome antigo so fazia a parte do timeout.
function B.check_timeout()
    B.tick(function() end)
end
