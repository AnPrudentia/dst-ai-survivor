-- Reflexos locais: rodam em Lua puro, sem LLM, sem latencia.
-- Sao eles que impedem o bot de morrer enquanto espera o planner.
-- Um reflexo que dispara PREEMPTA o intent atual.

local R = {}
AISURVIVOR.reflex = R

local function log(...)
    AISURVIVOR.log("reflex", ...)
end

local function pct(rc)
    if rc == nil then return 100 end
    local ok, v = GLOBAL.pcall(function() return rc:GetPercent() end)
    return (ok and v ~= nil) and v * 100 or 100
end

-- Fontes de calor e de frio. Nomes conferidos nos prefabs do jogo.
local AQUECE = { "firepit", "campfire", "coldfirepit_lit", "dwarfstar", "nightlight" }
local ESFRIA = { "coldfirepit", "endothermic_fire", "endothermicfirepit" }

-- Raio maior que o scan_radius do snapshot (30) de proposito: o caso que mata
-- e justamente a fogueira estar fora do campo de visao do planner, que ai
-- responde "sem fonte de calor por perto" e nao faz nada.
local HEAT_SEARCH = 60

-- Limiar de fome em que o reflexo assume a mordida.
--
-- 35 e o mesmo numero que o bridge chama de URGENTE no painel de sentidos, e
-- isso e de proposito: com 25 aqui e 35 la, a faixa entre os dois sobrava pro
-- planner, que gastava um plano de 15 s inteiro pra comer UMA berry (+4 de
-- fome). O reflexo come de graca, de 6 em 6 segundos, e o planner fica com o
-- projeto -- que e a divisao de trabalho que se quer.
local FOME_REFLEXO = 35

-- Tempo minimo entre duas mordidas do reflexo.
--
-- 3 s nao bastou: o inventario tem um lock proprio (_busy) que espera a
-- confirmacao do servidor, e mandar EAT em cima dele faz a chamada ser
-- descartada em silencio -- e, repetido, prende o personagem. 6 s dá folga
-- pra animacao fechar e o lock liberar.
local EAT_COOLDOWN = 6

-- Temperatura do corpo pelo classified; o componente e so do servidor.
local function body_temp(player)
    local c = player.player_classified
    if c == nil or c.currenttemperature == nil then return nil end
    return c.currenttemperature
end

-- Comida: melhor item comestivel na mochila (heuristica simples por prefab).
local FOOD_PRIORITY = {
    "cookedmeat", "meatballs", "cookedsmallmeat", "berries_cooked", "cookedmonstermeat",
    "berries", "carrot", "cave_banana", "seeds_cooked", "butterflymuffin",
}

function R.tick()
    local player = GLOBAL.ThePlayer
    if player == nil or player.replica == nil then return false end
    local r = player.replica
    local E = AISURVIVOR.executor

    -- 1. Fome critica: comer o melhor item disponivel.
    --
    -- O cooldown nao e enfeite: o tick roda a cada 0,5 s e a fome so sobe
    -- depois que o servidor processa a comida. Sem ele o reflexo mandava EAT
    -- de novo antes do primeiro terminar -- 7 cenouras em 3 segundos, o
    -- estoque inteiro numa mordida.
    local agora = AISURVIVOR.simnow()
    if pct(r.hunger) < FOME_REFLEXO and (agora - (R._last_eat or -100)) > EAT_COOLDOWN then
        for _, prefab in GLOBAL.ipairs(FOOD_PRIORITY) do
            local item = E.find_inventory(prefab)
            -- So assume o tick se a acao de fato saiu. Retornar true numa
            -- falha fazia o reflexo bloquear o executor a cada 0,5 s sem
            -- comer nada, e sem ninguem chamar o planner pra mudar de plano.
            if item ~= nil and E.use_item(item, "EAT", prefab) then
                log("fome critica, comendo", prefab)
                R._last_eat = agora
                return true
            end
        end
    end

    -- 2. Vida critica com hostil por perto: corre pro lider.
    if pct(r.health) < 35 then
        local hostiles = AISURVIVOR.perception.nearby(player, 12, 5)
        for _, g in GLOBAL.ipairs(hostiles) do
            if g.hostile and g.nearest < 10 then
                local l = AISURVIVOR.perception.leader(player, AISURVIVOR.cfg.leader_name)
                if l ~= nil then
                    log("vida baixa + hostil, fugindo pro lider")
                    E.current = nil
                    E.move_to(l.x, l.z)
                    return true
                end
            end
        end
    end

    -- 3. Congelando ou superaquecendo: ir pra fonte de temperatura.
    --
    -- Isto e reflexo e nao decisao do planner por dois motivos. Primeiro, o
    -- frio cobra vida continuamente: esperar 15 s pelo proximo plano custa
    -- caro. Segundo, e principal: a fogueira costuma estar FORA do
    -- scan_radius, e ai o planner responde com toda razao "sem fonte de calor
    -- por perto" e escolhe outra coisa. Aconteceu no teste: o bot chegou a
    -- 32 de vida raciocinando certo sobre um mundo que ele nao conseguia ver.
    local temp = body_temp(player)
    if temp ~= nil then
        local quer, lista = nil, nil
        if temp < 5 then
            quer, lista = "calor", AQUECE
        elseif temp > 60 then
            quer, lista = "sombra", ESFRIA
        end

        if lista ~= nil then
            for _, prefab in GLOBAL.ipairs(lista) do
                local ent = E.find(prefab, HEAT_SEARCH)
                -- Fogueira APAGADA nao aquece, e correr pra ela foi
                -- literalmente o que quase matou o bot: a 11 graus,
                -- chovendo, ele ficou colado numa firepit com 0% de
                -- combustivel. A tag "fire" vem de burnable.lua
                -- (AddOrRemoveTag("fire", burning)) e chega ao cliente.
                if ent ~= nil and quer == "calor" and not ent:HasTag("fire") then
                    ent = nil
                end
                if ent ~= nil then
                    local ex, _, ez = ent.Transform:GetWorldPosition()
                    local px, _, pz = player.Transform:GetWorldPosition()
                    local d = GLOBAL.math.sqrt((ex - px) ^ 2 + (ez - pz) ^ 2)
                    if d > 3 then
                        if not R._warned_temp then
                            log("temperatura em", GLOBAL.math.floor(temp),
                                "- indo pro", prefab, "a", GLOBAL.math.floor(d))
                            R._warned_temp = true
                        end
                        E.current = nil
                        E.move_to(ex, ez)
                        return true
                    end
                    -- Ja esta junto da fonte: deixa o planner trabalhar.
                    R._warned_temp = false
                    break
                end
            end
        else
            R._warned_temp = false
        end
    end

    -- 4. Noite sem luz equipada: avisa no chat (uma vez por noite).
    local w = GLOBAL.TheWorld
    if w ~= nil and w.state.isnight then
        if not R._warned_night then
            local eq = AISURVIVOR.perception.equipped(player)
            if eq[GLOBAL.EQUIPSLOTS.HANDS] == nil then
                E.say("sem luz na mao e ja e noite", true)
            end
            R._warned_night = true
        end
    else
        R._warned_night = false
    end

    return false
end
