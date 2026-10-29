-- Monta o snapshot compacto do estado do jogo que vai pro planner.
-- Roda no CLIENTE, entao tudo sai de replicas (nao de components).

local TheSim = GLOBAL.TheSim
local TheWorld = nil -- resolvido em runtime
local math = GLOBAL.math
local table = GLOBAL.table

local P = {}
AISURVIVOR.perception = P

local function round(v, places)
    local m = 10 ^ (places or 2)
    return math.floor(v * m + 0.5) / m
end

-- Valor maximo de um atributo, quando a replica expoe.
function P.maximo(rc)
    if rc == nil then return nil end
    for _, metodo in GLOBAL.ipairs({ "Max", "GetMax", "MaxHealth", "GetMaxHealth" }) do
        if rc[metodo] ~= nil then
            local ok, v = GLOBAL.pcall(function() return rc[metodo](rc) end)
            if ok and GLOBAL.type(v) == "number" then return math.floor(v) end
        end
    end
    return nil
end

local function pct(replica_component)
    if replica_component == nil then return nil end
    local ok, v = GLOBAL.pcall(function() return replica_component:GetPercent() end)
    if ok and v ~= nil then return round(v * 100, 0) end
    return nil
end

-- Uma entidade esta pronta pra ser trabalhada agora? As tags abaixo sao as
-- mesmas que o playercontroller consulta pra montar a acao do botao de acao
-- (GetPickupAction, em components/playercontroller.lua).
local WORKABLE_TAGS = {
    "pickable", "harvestable", "readyforharvest", "donecooking", "dried",
    -- armadilha que pegou bicho (components/trap.lua:13); colher e o botao de acao
    "trapsprung",
    "CHOP_workable", "MINE_workable", "HAMMER_workable", "DIG_workable",
    "_inventoryitem",
}

local function ACTIONABLE(e)
    for _, t in GLOBAL.ipairs(WORKABLE_TAGS) do
        if e:HasTag(t) then return true end
    end
    return false
end

-- Tags que classificam uma entidade como relevante pro planner.
--
-- Cuidado medido na pratica: a tag "workable" NAO EXISTE no DST. Cada
-- entidade trabalhavel recebe "<ACAO>_workable" -- CHOP_workable numa arvore,
-- MINE_workable numa pedra. Com "workable" na lista, arvore e pedra nunca
-- entravam no snapshot: de 41 entidades num raio de 30, passava 1.
--
-- E o efeito colateral era pior que a cegueira. O planner continuava pedindo
-- "chop evergreen" porque evergreen esta citado no prompt -- ou seja, ele
-- inventava o alvo a partir da lista de acoes, sem ver arvore nenhuma. O
-- executor nao achava, e parecia bug do executor.
local INTERESTING = {
    "_health", "pickable", "harvestable", "readyforharvest", "structure",
    "player", "monster", "hostile", "cookable",
    "edible_MEAT", "edible_VEGGIE", "edible_BERRY", "edible_GENERIC",
    "_inventoryitem", "donecooking", "dried", "campfire", "burnt", "trapsprung",
    -- as de trabalho, com o sufixo que o jogo usa de verdade:
    "CHOP_workable", "MINE_workable", "HAMMER_workable", "DIG_workable",
    "NET_workable",
}

-- A tag "edible" NAO EXISTE. O jogo marca por tipo de comida:
-- edible_VEGGIE, edible_MEAT, edible_BERRY... (components/edible.lua faz
-- AddTag("edible_"..foodtype)). Com a tag generica, TODO item vinha com
-- edible=nil e o bot ficou com fome 44 carregando 20 berries e 6 cenouras
-- sem saber que eram comida -- o mesmo erro da tag "workable".
--
-- QUAIS tipos o jogador come nao e opiniao, e FOODGROUP.OMNI (constants.lua
-- :2047), a dieta que o eater do personagem recebe: MEAT, VEGGIE, INSECT,
-- SEEDS, GENERIC, GOODIES. Seis, e nada mais.
--
-- Isto aqui era uma lista escrita a mao com onze tipos, e os extras nao eram
-- inofensivos: ELEMENTAL entrou "porque pedra tambem alimenta alguem", e com
-- isso o snapshot passou a chamar flint de comida (prefabs/flint.lua:43,
-- foodtype ELEMENTAL, hungervalue 1 -- comida de Rock Lobster, nao do
-- jogador). Um bot com fome 7 ia "comer" pedra. Ler do jogo em vez de
-- escrever a lista resolve a classe inteira do erro.
local function dieta(player)
    local tipos = {}
    local omni = GLOBAL.FOODGROUP ~= nil and GLOBAL.FOODGROUP.OMNI or nil
    if omni ~= nil and omni.types ~= nil then
        for _, t in GLOBAL.ipairs(omni.types) do
            table.insert(tipos, t)
        end
    else
        -- FOODGROUP indisponivel: os seis tipos do OMNI, por extenso.
        tipos = { "MEAT", "VEGGIE", "INSECT", "SEEDS", "GENERIC", "GOODIES" }
    end
    -- WX-78 e o unico que come engrenagem: eater:SetCanEatGears()
    -- (prefabs/wx78.lua:755).
    if player ~= nil and player.prefab == "wx78" then
        table.insert(tipos, GLOBAL.FOODTYPE ~= nil and GLOBAL.FOODTYPE.GEARS or "GEARS")
    end
    return tipos
end

-- Preenchido no inicio de cada snapshot, pra nao refazer a lista por item.
P._dieta = { "MEAT", "VEGGIE", "INSECT", "SEEDS", "GENERIC", "GOODIES" }

-- Itens que o jogo marca como comestiveis e que NAO alimentam: o valor
-- nutricional e negativo.
--
-- spoiled_food tem edible_GENERIC como qualquer comida, mas
-- prefabs/spoiledfood.lua:142 usa TUNING.SPOILED_HUNGER, que vale **-10**
-- (tuning.lua:2067), e SPOILED_HEALTH = -1. Comer podre TIRA fome e vida.
--
-- Isto custou um personagem: com 20 de fome o bot comeu podre tres vezes
-- seguidas -- -30 de fome -- e morreu com sementes a 6 unidades. O cliente
-- nao ve hungervalue (o componente edible e do servidor), entao a unica forma
-- de nao chamar isso de comida e saber o numero. Fica aqui, com a referencia.
--
-- spoiled_food continua util: fuelvalue = SMALL_FUEL (spoiledfood.lua:136) e
-- adubo. So nao se come.
local NAO_ALIMENTA = { spoiled_food = true }

local function is_edible(item)
    if NAO_ALIMENTA[item.prefab] then return false end
    -- A regra geral vem da enciclopedia do jogo: fome negativa nao e comida.
    -- Cobre spoiled_fish_small, spoiled_fish e o que mais vier num patch.
    local K = AISURVIVOR.knowledge
    if K ~= nil and K.fome_de ~= nil then
        local fome = K.fome_de(item.prefab)
        if fome ~= nil and fome < 0 then return false end
    end
    for _, t in GLOBAL.ipairs(P._dieta) do
        if item:HasTag("edible_" .. t) then return true end
    end
    return false
end

local function stack_size(item)
    if item == nil then return 1 end
    local ok, n = GLOBAL.pcall(function()
        return item.replica.stackable ~= nil and item.replica.stackable:StackSize() or 1
    end)
    return (ok and n) or 1
end

local function classificado(item)
    local r = item.replica ~= nil and item.replica.inventoryitem or nil
    return r ~= nil and r.classified or nil
end

local function desgaste(item)
    local c = classificado(item)
    if c == nil or c.percentused == nil then return nil end
    local ok, v = GLOBAL.pcall(function() return c.percentused:value() end)
    if not ok or v == nil or v == 255 then return nil end
    return v
end

local function frescor(item)
    local c = classificado(item)
    if c == nil or c.perish == nil then return nil end
    local ok, v = GLOBAL.pcall(function() return c.perish:value() end)
    if not ok or v == nil or v == 63 then return nil end
    return round(v / 62 * 100, 0)
end

-- Nivel de calor da pedra termica (heatrock), de 1 (congelada) a 5 (muito
-- quente), relativo ao ambiente. O jogo troca o icone pra "heat_rock<n>"
-- (prefabs/heatrock.lua:84) e o cliente recebe o nome da imagem como HASH
-- (inventoryitem_classified.image) -- entao compara com o hash de cada nivel.
local _hash_pedra = nil
local function calor_da_pedra(item)
    if item.prefab ~= "heatrock" then return nil end
    local c = classificado(item)
    if c == nil or c.image == nil then return nil end
    if _hash_pedra == nil then
        _hash_pedra = {}
        for n = 1, 5 do
            _hash_pedra[GLOBAL.hash("heat_rock" .. n .. ".tex")] = n
            _hash_pedra[GLOBAL.hash("heat_rock" .. n)] = n
        end
    end
    local ok, h = GLOBAL.pcall(function() return c.image:value() end)
    if not ok or h == nil or h == 0 then return 3 end   -- imagem padrao = nivel neutro
    return _hash_pedra[h]
end

function P.inventory(player)
    local out = {}
    local inv = player.replica ~= nil and player.replica.inventory or nil
    if inv == nil then return out end

    local ok, items = GLOBAL.pcall(function() return inv:GetItems() end)
    if not ok or items == nil then return out end

    for slot, item in GLOBAL.pairs(items) do
        if item ~= nil and item.prefab ~= nil then
            table.insert(out, {
                slot = slot,
                prefab = item.prefab,
                qty = stack_size(item),
                edible = is_edible(item) or nil,
                -- Combustivel de fogueira. A tag vem de fueled.lua, que faz
                -- AddTag(fueltype.."_fuel") -- BURNABLE_fuel numa tora, num
                -- graveto, num pinhao. Sem este campo o planner nao tinha como
                -- saber que o graveto na mochila resolve a fogueira apagada.
                fuel = item:HasTag("BURNABLE_fuel") or nil,
                -- As duas barrinhas do icone, que o jogador ve: desgaste
                -- (inventoryitem_classified.percentused, 255 = nao gasta) e
                -- frescor (perish, 0-62; 63 = nao estraga).
                uso = desgaste(item),
                fresco = frescor(item),
                -- Cura (healingsalve, spidergland, bandage). O Scrapbook nao
                -- registra quanto cura, mas o cliente sabe se o item TEM o
                -- componente: a lista de componentes de acao e replicada
                -- (componentactions.lua:3232, HasActionComponent).
                cura = (item.HasActionComponent ~= nil and item:HasActionComponent("healer")) or nil,
                -- Acende fogo (tocha, isqueiro): componente lighter. Com ele,
                -- tudo que tem pode_acender no mundo pega fogo -- inclusive
                -- arvore (componentactions.lua:1480, acao LIGHT).
                acende = (item.HasActionComponent ~= nil and item:HasActionComponent("lighter")) or nil,
                calor = calor_da_pedra(item),
            })
        end
    end
    return out
end

-- Quantos slots ainda cabem. A replica expoe de formas diferentes por
-- versao, entao tentamos as conhecidas em vez de supor uma.
function P.slots_livres(player)
    local inv = player.replica ~= nil and player.replica.inventory or nil
    if inv == nil then return nil end
    for _, metodo in GLOBAL.ipairs({ "NumFreeSlots", "GetNumFreeSlots" }) do
        if inv[metodo] ~= nil then
            local ok, v = GLOBAL.pcall(function() return inv[metodo](inv) end)
            if ok and GLOBAL.type(v) == "number" then return v end
        end
    end
    -- Sem metodo: deduz do total menos o ocupado.
    local ok, total = GLOBAL.pcall(function() return inv:GetNumSlots() end)
    if ok and GLOBAL.type(total) == "number" then
        return math.max(0, total - #P.inventory(player))
    end
    return nil
end

-- Desgaste do que esta equipado, por prefab: a ferramenta na mao e a
-- armadura no corpo sao as que quebram no meio do trabalho ou da briga.
function P.equipped_uso(player)
    local out = {}
    local inv = player.replica ~= nil and player.replica.inventory or nil
    if inv == nil then return nil end
    for _, eslot in GLOBAL.ipairs({ GLOBAL.EQUIPSLOTS.HANDS, GLOBAL.EQUIPSLOTS.HEAD, GLOBAL.EQUIPSLOTS.BODY }) do
        local ok, item = GLOBAL.pcall(function() return inv:GetEquippedItem(eslot) end)
        if ok and item ~= nil then
            local u = desgaste(item)
            if u ~= nil then out[item.prefab] = u end
        end
    end
    return GLOBAL.next(out) ~= nil and out or nil
end

function P.equipped(player)
    local out = {}
    local inv = player.replica ~= nil and player.replica.inventory or nil
    if inv == nil then return out end
    for _, eslot in GLOBAL.ipairs({ GLOBAL.EQUIPSLOTS.HANDS, GLOBAL.EQUIPSLOTS.HEAD, GLOBAL.EQUIPSLOTS.BODY }) do
        local ok, item = GLOBAL.pcall(function() return inv:GetEquippedItem(eslot) end)
        if ok and item ~= nil then out[eslot] = item.prefab end
    end
    return out
end

-- Entidades por perto, agrupadas por prefab pra nao estourar o payload.
function P.nearby(player, radius, cap)
    local x, y, z = player.Transform:GetWorldPosition()
    local ents = TheSim:FindEntities(x, y, z, radius, nil, { "FX", "NOCLICK", "DECOR", "INLIMBO" })
    local groups, order = {}, {}

    for _, e in GLOBAL.ipairs(ents) do
        if e ~= player and e.prefab ~= nil and e:IsValid() then
            local relevant = false
            for _, tag in GLOBAL.ipairs(INTERESTING) do
                if e:HasTag(tag) then relevant = true break end
            end
            if relevant then
                local ex, _, ez = e.Transform:GetWorldPosition()
                local d = round(math.sqrt((ex - x) ^ 2 + (ez - z) ^ 2), 1)
                local g = groups[e.prefab]
                if g == nil then
                    g = { prefab = e.prefab, n = 0, ready = 0, nearest = d,
                          x = round(ex, 1), z = round(ez, 1),
                          hostile = (e:HasTag("hostile") or e:HasTag("monster")) or nil,
                          -- Criatura tem health/combat. Alguns bichos tem nome
                          -- de recurso (grassgekko) e o planner pedia pra
                          -- colher: marcar evita o pedido impossivel.
                          creature = (e.replica ~= nil and
                              (e.replica.health ~= nil or e.replica.combat ~= nil)) or nil }
                    groups[e.prefab] = g
                    table.insert(order, g)
                end
                -- Estado do fogo, por grupo (qualquer membro aceso basta).
                --
                -- Isto nasceu de um travamento medido: o bot passou 45 planos
                -- repetindo "goto firepit" em pe a 1,1 de uma firepit com 0%
                -- de combustivel, apagada, a 11 graus e chovendo. O snapshot
                -- dizia "firepit perto" e nada mais, entao o planner concluia
                -- certo sobre um mundo que ele nao conseguia enxergar --
                -- exatamente o padrao das tags edible/workable que faltavam.
                --
                -- As tres tags sao do jogo e chegam ao cliente (burnable.lua
                -- faz AddOrRemoveTag("fire", burning) e componentactions.lua,
                -- que roda no cliente, decide acoes com elas):
                --   fire         -> queimando agora
                --   canlight     -> apagada e acendivel
                --   fueldepleted -> sem combustivel
                -- Comida NO MUNDO, com o mesmo critario do inventario.
                --
                -- Faltava: `edible` so era marcado nos itens da mochila, e o
                -- planner nao tinha como saber que o corn_cooked no chao a 22
                -- unidades era comida. Medido: fome em 17, mochila com 75 de
                -- podre (que nao alimenta) e 10 milhos assados perto, sem
                -- nenhum plano ir busca-los. O plano B tambem decidia por uma
                -- lista de palavras no nome do prefab ("berry", "carrot"...),
                -- que deixava corn_cooked e fishmeat de fora.
                if is_edible(e) then g.comida = true end
                if e:HasTag("fire") then g.acesa = true end
                if e:HasTag("canlight") then g.pode_acender = true end
                if e:HasTag("fueldepleted") then g.sem_combustivel = true end
                if e:HasTag("BURNABLE_fueled") then g.aceita_lenha = true end
                g.n = g.n + 1

                -- "ready" conta quantos do grupo PODEM ser trabalhados agora.
                -- Um sapling colhido continua no mundo, mesmo prefab, so sem a
                -- tag: sem este numero o planner pedia "gather sapling" olhando
                -- um matagal de arbustos que o proprio bot acabou de colher.
                -- Alvo que o executor ja tentou e nao conseguiu alcancar nao
                -- entra na conta de "pronto".
                --
                -- Sem isto a correcao do travamento resolvia metade do
                -- problema: o executor desistia em 12 s, mas o snapshot
                -- seguinte continuava anunciando "corn_cooked ready 9 a 4.2",
                -- o planner pedia de novo com toda razao, e o bot gastava 12 s
                -- a cada plano -- com fome 0. Quem sabe que nao ha caminho e o
                -- executor; e o snapshot que tem que contar isso ao planner.
                local E_ = AISURVIVOR.executor
                local sem_caminho = false
                if E_ ~= nil and E_.inalcancaveis ~= nil then
                    local quando = E_.inalcancaveis[e.GUID]
                    sem_caminho = quando ~= nil and AISURVIVOR.simnow() <= quando
                end
                if sem_caminho then
                    g.sem_caminho = (g.sem_caminho or 0) + 1
                elseif ACTIONABLE(e) then
                    g.ready = g.ready + 1
                    if g.ready == 1 or d < (g.ready_dist or 1e9) then
                        g.ready_dist = d
                    end
                end

                if d < g.nearest then
                    g.nearest, g.x, g.z = d, round(ex, 1), round(ez, 1)
                end
            end
        end
    end

    table.sort(order, function(a, b) return a.nearest < b.nearest end)
    local out = {}
    for i = 1, math.min(#order, cap or 25) do table.insert(out, order[i]) end

    -- Diagnostico: o servidor via 5 evergreens a menos de 30 do bot e o
    -- snapshot chegava com nearby vazio. Sem estes numeros nao da pra saber
    -- se o problema e o raio, o filtro de tags ou o corte final.
    if AISURVIVOR.cfg.debug and (P._diag_at == nil or AISURVIVOR.now() > P._diag_at) then
        P._diag_at = AISURVIVOR.now() + 10
        AISURVIVOR.log("perc", "nearby: raio=" .. GLOBAL.tostring(radius)
            .. " cap=" .. GLOBAL.tostring(cap)
            .. " FindEntities=" .. GLOBAL.tostring(#ents)
            .. " relevantes=" .. GLOBAL.tostring(#order)
            .. " devolvidos=" .. GLOBAL.tostring(#out))
    end

    return out
end

function P.leader(player, leader_name)
    local best, best_d = nil, 99999
    for _, p in GLOBAL.ipairs(GLOBAL.AllPlayers or {}) do
        if p ~= player and p:IsValid() then
            local name = p.name or (p.Network ~= nil and p.Network:GetClientName()) or "?"
            if leader_name == nil or name == leader_name then
                local px, _, pz = p.Transform:GetWorldPosition()
                local x, _, z = player.Transform:GetWorldPosition()
                local d = math.sqrt((px - x) ^ 2 + (pz - z) ^ 2)
                if d < best_d then best, best_d = { name = name, x = round(px, 1), z = round(pz, 1), dist = round(d, 1) }, d end
            end
        end
    end
    return best
end

-- O que ha dentro do bau que o bot esta com aberto agora. O jogo so manda o
-- conteudo de um container pro cliente que o abriu -- e e o mesmo pra um
-- jogador: ele so sabe o que tem no bau olhando. O bridge guarda o que viu.
function P.bau_aberto(player)
    local x, y, z = player.Transform:GetWorldPosition()
    for _, e in GLOBAL.ipairs(TheSim:FindEntities(x, y, z, 6, { "_container", "structure" },
                                                  { "stewer", "burnt", "INLIMBO" })) do
        local c = e.replica ~= nil and e.replica.container or nil
        local aberto = false
        if c ~= nil then GLOBAL.pcall(function() aberto = c:IsOpenedBy(player) end) end
        if aberto then
            local itens = {}
            GLOBAL.pcall(function()
                for _, it in GLOBAL.pairs(c:GetItems() or {}) do
                    if it ~= nil and it.prefab ~= nil then
                        itens[it.prefab] = (itens[it.prefab] or 0) + stack_size(it)
                    end
                end
            end)
            local ex, _, ez = e.Transform:GetWorldPosition()
            return { prefab = e.prefab, x = round(ex, 1), z = round(ez, 1), itens = itens }
        end
    end
    return nil
end

-- Avisos que o personagem da em voz alta, reconhecidos pela tabela de falas
-- do proprio jogo (STRINGS.CHARACTERS.<PERSONAGEM>.ANNOUNCE_*). O WX-78 diz
-- "SOMETHING IS COMING" quando vem uma onda de caes de caca -- e a mesma pista
-- que um jogador ouve. Sem isto o bot lia a frase mas nao sabia que era aviso.
local _avisos_idx, _avisos_de = nil, nil

local function indice_avisos(prefab)
    if _avisos_de == prefab and _avisos_idx ~= nil then return _avisos_idx end
    local idx = {}
    local tab = GLOBAL.STRINGS.CHARACTERS[GLOBAL.string.upper(prefab or "")]
        or GLOBAL.STRINGS.CHARACTERS.GENERIC
    for chave, v in GLOBAL.pairs(tab or {}) do
        if GLOBAL.type(chave) == "string" and chave:sub(1, 9) == "ANNOUNCE_" then
            if GLOBAL.type(v) == "string" then
                idx[v] = chave
            elseif GLOBAL.type(v) == "table" then
                for _, frase in GLOBAL.pairs(v) do
                    if GLOBAL.type(frase) == "string" then idx[frase] = chave end
                end
            end
        end
    end
    _avisos_idx, _avisos_de = idx, prefab
    return idx
end

function P.avisos(player)
    local idx = indice_avisos(player.prefab)
    local out, vistos = {}, {}
    local agora = AISURVIVOR.simnow()
    for _, f in GLOBAL.ipairs(AISURVIVOR.falas or {}) do
        local chave = idx[f.texto]
        if chave ~= nil and (agora - f.em) < 60 and not vistos[chave] then
            vistos[chave] = true
            table.insert(out, { aviso = chave, ha = round(agora - f.em, 0) })
        end
    end
    if #out == 0 then return nil end
    return out
end

function P.relogio()
    local w = GLOBAL.TheWorld
    local clock = w ~= nil and w.net ~= nil and w.net.components ~= nil
        and w.net.components.clock or nil
    if clock == nil or clock.GetTimeUntilPhase == nil then return nil end
    local out = {}
    for _, fase in GLOBAL.ipairs({ "dusk", "night", "day" }) do
        local ok, seg = GLOBAL.pcall(function() return clock:GetTimeUntilPhase(fase) end)
        if ok and GLOBAL.type(seg) == "number" then out[fase] = round(seg, 0) end
    end
    return out
end

function P.snapshot(cfg)
    local player = GLOBAL.ThePlayer
    TheWorld = GLOBAL.TheWorld
    if player == nil or TheWorld == nil or player.Transform == nil then return nil end

    local x, _, z = player.Transform:GetWorldPosition()
    local r = player.replica or {}

    -- A dieta depende do personagem (o WX-78 come engrenagem) e e lida do
    -- jogo, nao escrita aqui.
    P._dieta = dieta(player)

    -- Temperatura do CORPO (a do ambiente ja vai em world.temperature).
    -- O componente temperature e so do servidor; o cliente recebe o valor
    -- decodificado em player_classified.currenttemperature
    -- (prefabs/player_classified.lua:238).
    local body = nil
    local classified = player.player_classified
    if classified ~= nil and classified.currenttemperature ~= nil then
        body = round(classified.currenttemperature, 0)
    end

    -- Margem de 5 graus pra avisar ANTES do dano comecar, nao depois.
    local overheat_at = GLOBAL.TUNING ~= nil and GLOBAL.TUNING.OVERHEAT_TEMP or 70
    local freezing = (body ~= nil and body < 5) or nil
    local overheating = (body ~= nil and body > (overheat_at - 5)) or nil

    -- Umidade, em percentual. O componente moisture e do servidor, mas o
    -- classified replica os dois netvars (player_classified.lua:1437-1438).
    -- Importa muito pro WX-78, que leva dano de chuva, e importa pra todo
    -- mundo: molhado derruba sanidade e faz o personagem derrubar o que tem
    -- na mao.
    local molhado = nil
    if classified ~= nil and classified.moisture ~= nil and classified.maxmoisture ~= nil then
        local okm, v = GLOBAL.pcall(function()
            local mx = classified.maxmoisture:value()
            if mx == nil or mx <= 0 then return nil end
            return round(classified.moisture:value() / mx * 100, 0)
        end)
        if okm then molhado = v end
    end

    local inv = P.inventory(player)

    return {
        self = {
            prefab = player.prefab,

            -- Identidade desta ENCARNACAO. Quando o bot morre, o jogo o
            -- devolve ao lobby e recria a entidade: GUID novo.
            --
            -- Sem isso o aprendizado atravessava a morte. O bridge compara
            -- dois snapshots pra saber no que uma acao deu, e o par
            -- morte/renascimento caiu em cima de um "gather corn_cooked":
            -- o caderno registrou que colher milho rende +100 de vida, +53 de
            -- fome e dois itens -- quando na verdade foi perder o inventario,
            -- morrer e nascer de novo. A licao mais errada possivel, gravada
            -- na tabela que decide o que ele tenta.
            encarnacao = player.GUID,
            hp = pct(r.health),
            hunger = pct(r.hunger),
            sanity = pct(r.sanity),
            body_temp = body,
            freezing = freezing,
            overheating = overheating,
            molhado = molhado,

            -- Maximos, nao so o percentual. Sem eles nao da pra PERCEBER o
            -- efeito de um chip: vida em 100% nao diz se o maximo subiu de
            -- 150 pra 200. E o unico jeito de aprender medindo.
            hp_max = P.maximo(r.health),
            fome_max = P.maximo(r.hunger),
            san_max = P.maximo(r.sanity),
            x = round(x, 1),
            z = round(z, 1),
            equipped = P.equipped(player),
            equipped_uso = P.equipped_uso(player),
            inventory = inv,

            -- Espaco livre na mochila. Sem isto o planner manda colher com a
            -- mochila cheia e a acao e recusada em silencio -- e e tambem o
            -- motivo pratico pra querer um bau.
            slots_livres = P.slots_livres(player),
        },
        world = {
            day = TheWorld.state.cycles and (TheWorld.state.cycles + 1) or nil,
            phase = TheWorld.state.phase,
            season = TheWorld.state.season,
            season_days_left = TheWorld.state.remainingdaysinseason,
            raining = TheWorld.state.israining or nil,
            temperature = TheWorld.state.temperature and round(TheWorld.state.temperature, 0) or nil,
            -- Segundos ate cada fase. E o que deixa o bot ANTECIPAR: sem isto
            -- ele so sabia que era noite depois de escurecer, quando a
            -- fogueira ja tinha que estar pronta. Vem do relogio do mundo
            -- (components/clock.lua:100, GetTimeUntilPhase), que mora em
            -- TheWorld.net e e replicado pro cliente.
            ate = P.relogio(),
            cave = TheWorld:HasTag("cave") or nil,
        },
        leader = P.leader(player, cfg.leader_name),
        nearby = P.nearby(player, cfg.scan_radius, cfg.max_entities),
        -- O que da pra fabricar AGORA. Sem esta lista o planner chuta receita
        -- e o pedido morre no executor: ele nao tem como saber que falta
        -- goldnugget pra science machine ou que bau exige ficar perto dela.
        -- Craft: o que da pra fazer agora, a tecnologia ao alcance (com a
        -- maquina por perto) e o que ja foi aprendido de vez. O catalogo
        -- inteiro vai ao bridge separado, uma vez por encarnacao.
        bau_aberto = P.bau_aberto(player),
        avisos = P.avisos(player),
        craft = AISURVIVOR.knowledge ~= nil and AISURVIVOR.knowledge.estado_craft() or nil,
        -- Pratos que a panela faria com o que esta na mochila, calculados pela
        -- mesma funcao que o servidor usa ao cozinhar.
        panela = AISURVIVOR.knowledge ~= nil and AISURVIVOR.knowledge.pratos_possiveis(inv) or nil,

        -- A voz do mundo: por que a ultima acao foi recusada, e o que o
        -- personagem andou comentando. Sem isto o planner so ve numeros e
        -- repete o que nao funciona.
        ultima_falha = P.falha_recente(),
        falas = P.falas_recentes(),

        -- Chips do WX-78. Ele e um robo: o que esta instalado muda o que ele
        -- aguenta, e o que esta na mochila e uma melhoria a um clique.
        chips = P.chips(player),
    }
end

-- Falha recente o bastante pra ainda ser relevante.
local FALHA_VALIDA = 30

function P.falha_recente()
    local f = AISURVIVOR.ultima_falha
    if f == nil then return nil end
    if (AISURVIVOR.simnow() - f.em) > FALHA_VALIDA then return nil end
    return { acao = f.acao, motivo = f.motivo }
end

function P.falas_recentes()
    local out = {}
    local agora = AISURVIVOR.simnow()
    for _, f in GLOBAL.ipairs(AISURVIVOR.falas or {}) do
        if (agora - f.em) < 60 then table.insert(out, f.texto) end
    end
    if #out == 0 then return nil end
    return out
end

-- Chips instalados e chips na mochila.
--
-- O componente upgrademoduleowner e do servidor; no cliente o espelho esta no
-- classified do WX-78, com a contagem e a lista. Quando nao der pra ler a
-- lista, pelo menos a quantidade ja diz se ha espaco.
function P.chips(player)
    local out = { instalados = nil, na_mochila = nil, energia = nil }

    -- Metodos conferidos em components/upgrademoduleowner.lua:143.
    -- GetModuleTypes nao existe -- era chute meu, e chute silencioso: a
    -- checagem `~= nil` escondia o erro e o campo vinha sempre vazio.
    GLOBAL.pcall(function()
        local c = player.components ~= nil and player.components.upgrademoduleowner or nil
        if c == nil then return end
        if c.GetAllModules ~= nil then
            local lista = {}
            for _, m in GLOBAL.pairs(c:GetAllModules() or {}) do
                local nome = (GLOBAL.type(m) == "table" and m.prefab) or GLOBAL.tostring(m)
                if GLOBAL.string.sub(nome, 1, 11) == "wx78module_" then
                    nome = GLOBAL.string.sub(nome, 12)
                end
                table.insert(lista, nome)
            end
            if #lista > 0 then out.instalados = lista end
        end
        if c.GetNumModules ~= nil then
            local ok2, n = GLOBAL.pcall(function() return c:GetNumModules() end)
            if ok2 and GLOBAL.type(n) == "number" then out.slots_usados = n end
        end
    end)

    -- Chips carregados: prefab que comeca com wx78module_.
    local mochila = {}
    for _, item in GLOBAL.ipairs(P.inventory(player)) do
        local pref = item.prefab or ""
        if GLOBAL.string.sub(pref, 1, 11) == "wx78module_" then
            table.insert(mochila, GLOBAL.string.sub(pref, 12))
        end
    end
    if #mochila > 0 then out.na_mochila = mochila end

    if out.instalados == nil and out.na_mochila == nil then return nil end
    return out
end

-- Receitas possiveis neste instante, dentro da lista curada do executor.
-- Roda a cada snapshot, entao e so uma varredura curta: ~18 receitas.
