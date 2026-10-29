-- Telemetria: o que o bot esta fazendo AGORA, sem passar pelo client_log.
--
-- Depender do client_log.txt pra acompanhar o bot tem dois problemas: a
-- escrita e bufferizada (o que voce le esta atrasado) e a saida e texto solto,
-- que obriga a inventar regex pra cada pergunta nova.
--
-- Aqui o mod empurra, a cada TELEM_GAP segundos, um retrato do estado mais a
-- fila de eventos desde o ultimo envio. O bridge guarda e serve em
-- GET /state e GET /events, que respondem na hora.
--
-- Canal proprio, separado do planner: telemetria nunca pode ocupar a vaga de
-- uma requisicao de plano nem mexer nos contadores dela.

local T = {}
AISURVIVOR.telemetry = T

T.fila = {}
T.next_send = 0
T.seq = 0
T.inflight = false
T.dropped = 0

local TELEM_GAP = 1.0   -- segundos entre envios
local FILA_MAX = 60     -- eventos guardados entre dois envios

-- Registra um evento. Chamado pelo AISURVIVOR.log, entao tudo que vai pro
-- client_log aparece aqui tambem, com o mesmo texto.
function T.event(tag, ...)
    if not AISURVIVOR.cfg.telemetry then return end

    local partes = {}
    for i = 1, GLOBAL.select("#", ...) do
        partes[#partes + 1] = GLOBAL.tostring((GLOBAL.select(i, ...)))
    end

    if #T.fila >= FILA_MAX then
        -- Fila cheia: perde o mais antigo, mas conta. Perder evento calado
        -- seria pior que perder evento.
        GLOBAL.table.remove(T.fila, 1)
        T.dropped = T.dropped + 1
    end

    T.seq = T.seq + 1
    GLOBAL.table.insert(T.fila, {
        seq = T.seq,
        t = GLOBAL.math.floor(AISURVIVOR.now() * 10) / 10,
        tag = tag,
        msg = GLOBAL.table.concat(partes, " "),
    })
end

-- Retrato do estado agora. De proposito compacto: isto vai pela rede 1x/s.
local function estado()
    local player = GLOBAL.ThePlayer
    if player == nil then return { player = false } end

    local E = AISURVIVOR.executor
    local B = AISURVIVOR.bridge
    local r = player.replica or {}

    local function p100(rc)
        if rc == nil then return nil end
        local ok, v = GLOBAL.pcall(function() return rc:GetPercent() end)
        return (ok and v ~= nil) and GLOBAL.math.floor(v * 100) or nil
    end

    local x, z = nil, nil
    if player.Transform ~= nil then
        local px, _, pz = player.Transform:GetWorldPosition()
        x, z = GLOBAL.math.floor(px), GLOBAL.math.floor(pz)
    end

    local temp = nil
    local c = player.player_classified
    if c ~= nil and c.currenttemperature ~= nil then
        temp = GLOBAL.math.floor(c.currenttemperature)
    end

    -- Distancia ao alvo travado: e a pergunta que eu mais faco olhando o log.
    local alvo, alvo_dist = nil, nil
    if E ~= nil and E.target_ent ~= nil and E.target_ent:IsValid() then
        alvo = E.target_ent.prefab
        if player.Transform ~= nil then
            local tx, _, tz = E.target_ent.Transform:GetWorldPosition()
            local px, _, pz = player.Transform:GetWorldPosition()
            alvo_dist = GLOBAL.math.floor(
                GLOBAL.math.sqrt((tx - px) ^ 2 + (tz - pz) ^ 2) * 10) / 10
        end
    end

    return {
        player = true,
        prefab = player.prefab,
        x = x, z = z,
        hp = p100(r.health),
        fome = p100(r.hunger),
        san = p100(r.sanity),
        temp = temp,
        intent = (E ~= nil and E.current ~= nil) and E.current.action or nil,
        intent_target = (E ~= nil and E.current ~= nil) and E.current.target or nil,
        alvo = alvo,
        alvo_dist = alvo_dist,
        intent_idade = (E ~= nil and E.current ~= nil)
            and GLOBAL.math.floor(AISURVIVOR.simnow() - E.started_at) or nil,
        pausado = AISURVIVOR.paused or nil,
        ticks = AISURVIVOR.ticks,
        planejando = B ~= nil and B.waiting or nil,
        ok = B ~= nil and B.ok_count or nil,
        fail = B ~= nil and B.fail_count or nil,
        ultimo_erro = B ~= nil and B.last_error or nil,
        recargas = AISURVIVOR.devreload ~= nil and AISURVIVOR.devreload.reloads or nil,
        eventos_perdidos = T.dropped > 0 and T.dropped or nil,
    }
end

function T.tick()
    if not AISURVIVOR.cfg.telemetry then return end
    if T.inflight then return end

    local now = AISURVIVOR.now()
    if now < T.next_send then return end
    T.next_send = now + TELEM_GAP

    local pacote = { state = estado(), events = T.fila }
    local ok, body = GLOBAL.pcall(GLOBAL.json.encode, pacote)
    if not ok then
        T.fila = {}
        return
    end

    -- Esvazia a fila agora, nao no callback: se a requisicao falhar, e melhor
    -- perder um segundo de eventos do que reenviar tudo em dobro depois.
    T.fila = {}

    T.inflight = true
    local sent = GLOBAL.pcall(function()
        GLOBAL.TheSim:QueryServer(AISURVIVOR.cfg.bridge_url .. "/telemetry",
            function() T.inflight = false end, "POST", body)
    end)
    if not sent then T.inflight = false end
end
