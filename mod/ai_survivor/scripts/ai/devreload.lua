-- Hot-reload dos modulos de IA: trocar codigo sem fechar o jogo.
--
-- O ciclo de teste era: editar, ./install_mod.sh, fechar o DST, abrir, logar,
-- conectar, sair do ESC. Tres minutos por tentativa. Agora e: editar,
-- ./install_mod.sh, esperar 3 s.
--
-- Como funciona: o bridge expoe GET /dev com o mtime mais recente dos .lua
-- instalados. Quando esse numero muda, este modulo recarrega os arquivos do
-- DISCO com kleiloadlua -- a mesma funcao que o modimport do jogo usa
-- (scripts/mods.lua:345). O codigo nao viaja por HTTP; o bridge so avisa.
--
-- A rede de seguranca esta em kleiloadlua: ele devolve uma STRING quando o
-- arquivo tem erro de sintaxe e uma function quando compila. Arquivo quebrado
-- nunca roda, o modulo anterior continua no ar e o log diz onde esta o erro.

local D = {}
AISURVIVOR.devreload = D

-- devreload.lua nao esta nesta lista de proposito: e quem faz o recarregamento.
-- Mexer nele ainda exige reiniciar o jogo.
local RELOADABLE = {
    "scripts/ai/knowledge.lua",
    "scripts/ai/perception.lua",
    "scripts/ai/bridge.lua",
    "scripts/ai/executor.lua",
    "scripts/ai/reflex.lua",
    "scripts/ai/telemetry.lua",
}

D.version = nil       -- ultimo mtime visto no bridge
D.next_check = 0
D.reloads = 0

local CHECK_GAP = 3   -- segundos entre consultas ao /dev

local function log(...)
    GLOBAL.print("[ai_survivor][dev]", ...)
    if AISURVIVOR.telemetry ~= nil then AISURVIVOR.telemetry.event("dev", ...) end
end

local function load_one(rel)
    local chunk = GLOBAL.kleiloadlua(AISURVIVOR.modroot .. rel)

    if chunk == nil then
        log("nao achei o arquivo:", rel)
        return false
    end
    if GLOBAL.type(chunk) == "string" then
        -- Erro de sintaxe: o modulo antigo segue valendo.
        log("ERRO DE SINTAXE, mantendo a versao anterior de", rel)
        log("  ", chunk)
        return false
    end

    GLOBAL.setfenv(chunk, AISURVIVOR.modenv)
    local ok, err = GLOBAL.pcall(chunk)
    if not ok then
        log("erro ao executar", rel, ":", GLOBAL.tostring(err))
        return false
    end
    return true
end

function D.reload()
    local ok_n, fail_n = 0, 0
    for _, rel in GLOBAL.ipairs(RELOADABLE) do
        if load_one(rel) then ok_n = ok_n + 1 else fail_n = fail_n + 1 end
    end

    -- config.lua e uma tabela pura: nao precisa de ambiente, mas tambem pode
    -- mudar em quente (plan_interval, debug, leader_name).
    local cfg_chunk = GLOBAL.kleiloadlua(AISURVIVOR.modroot .. "config.lua")
    if GLOBAL.type(cfg_chunk) == "function" then
        local ok, nova = GLOBAL.pcall(cfg_chunk)
        if ok and GLOBAL.type(nova) == "table" then
            AISURVIVOR.cfg = nova
        end
    end

    -- Recarregar zera o estado dos modulos (cada arquivo faz um `local X = {}`
    -- novo). Isso e desejado: intent em andamento e alvo travado morrem com o
    -- codigo velho, e o proximo tick planeja do zero.
    D.reloads = D.reloads + 1
    log("recarreguei", ok_n, "modulos" .. (fail_n > 0 and (", " .. fail_n .. " falharam") or "")
        .. " (recarga #" .. D.reloads .. ")")
    return fail_n == 0
end

function D.tick()
    if not AISURVIVOR.cfg.dev_reload then return end

    local now = AISURVIVOR.now()
    if now < D.next_check then return end
    D.next_check = now + CHECK_GAP

    AISURVIVOR.bridge.dev_get("/dev", function(data)
        if GLOBAL.type(data.v) ~= "number" then return end
        if D.version == nil then
            D.version = data.v         -- primeira leitura: so registra
            return
        end
        if data.v ~= D.version then
            log("codigo novo no disco, recarregando")
            D.version = data.v
            D.reload()
        end
    end)
end
