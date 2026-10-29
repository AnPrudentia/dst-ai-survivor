-- Conhecimento do jogo que um jogador ve: o menu de craft inteiro e a panela.
--
-- Substitui a lista de 18 receitas escrita a mao que vivia no executor. Ela
-- tinha o defeito de toda tabela escrita a mao neste projeto: o bot nao sabia
-- que existe guarda-chuva, armadura, panela, nem que a science machine destrava
-- dezenas de coisas -- porque ninguem tinha escrito. Aqui a fonte e o proprio
-- jogo, em tempo de execucao:
--
--   AllRecipes          todas as receitas, ingredientes, nivel de tecnologia
--   builder replica     CanLearn (o personagem pode fazer), KnowsRecipe (ja
--                       aprendeu ou esta perto da maquina certa), HasIngredients
--   CRAFTING_FILTERS    as categorias do menu (ferramentas, luz, armadura...)
--   STRINGS             nome e descricao que o menu mostra
--   cooking             a logica da panela: IsCookingIngredient, CalculateRecipe
--   scrapbookdata       a enciclopedia do jogo (quanto cada comida alimenta)

local K = {}
AISURVIVOR.knowledge = K

local function log(...)
    AISURVIVOR.log("know", ...)
end

-- Techs que nao fazem parte da progressao normal: santuarios de evento,
-- lojas de NPC, festas sazonais. O menu so as mostra perto da estacao
-- correspondente, e o bot nao tem como "ir buscar" uma Hermit Crab.
local TECH_FORA = {
    CARNIVAL_PRIZESHOP = true, CARNIVAL_HOSTSHOP = true, CARNIVAL_GOLFPROPS = true,
    WINTERSFEASTCOOKING = true, HERMITCRABSHOP = true, RABBITKINGSHOP = true,
    WANDERINGTRADERSHOP = true, ORPHANAGE = true, MADSCIENCE = true,
    PERDOFFERING = true, WARGOFFERING = true, PIGOFFERING = true,
    CARRATOFFERING = true, BEEFOFFERING = true, CATCOONOFFERING = true,
    RABBITOFFERING = true, DRAGONOFFERING = true, WORMOFFERING = true,
    KNIGHTOFFERING = true, VAULT_REFINE = true,
}

-- Filtros do menu que nao sao categoria de verdade.
local FILTRO_FORA = {
    FAVORITES = true, CRAFTING_STATION = true, SPECIAL_EVENT = true,
    MODS = true, EVERYTHING = true,
}

local function builder()
    local p = GLOBAL.ThePlayer
    return p ~= nil and p.replica ~= nil and p.replica.builder or nil
end

local function upper(s) return GLOBAL.string.upper(s or "") end

-- Nivel de tecnologia como texto curto: "SCIENCE1", "SCIENCE2+MAGIC1", nil.
local function tech_txt(level)
    if level == nil then return nil end
    local partes = {}
    for tech, n in GLOBAL.pairs(level) do
        if GLOBAL.type(n) == "number" and n > 0 then
            table.insert(partes, tech .. n)
        end
    end
    if #partes == 0 then return nil end
    table.sort(partes)
    return table.concat(partes, "+")
end

local function fora_da_progressao(level)
    if level == nil then return false end
    for tech, n in GLOBAL.pairs(level) do
        if GLOBAL.type(n) == "number" and n > 0 and TECH_FORA[tech] then return true end
    end
    return false
end

-- Categoria principal (a primeira) e TODAS as categorias de cada receita. A
-- pedra termica, por exemplo, esta nos filtros INVERNO e VERAO do menu;
-- guardando so a primeira, ela aparecia como coisa de verao.
local function categorias()
    local mapa, todas = {}, {}
    local filtros = GLOBAL.CRAFTING_FILTERS
    if filtros == nil then return mapa, todas end
    for nome, f in GLOBAL.pairs(filtros) do
        if not FILTRO_FORA[nome] and GLOBAL.type(f.recipes) == "table" then
            for _, r in GLOBAL.ipairs(f.recipes) do
                if mapa[r] == nil then mapa[r] = nome end
                todas[r] = todas[r] or {}
                table.insert(todas[r], nome)
            end
        end
    end
    return mapa, todas
end

local function ingredientes(lista, out)
    for _, ing in GLOBAL.ipairs(lista or {}) do
        if ing.type ~= nil then
            table.insert(out, ing.type .. ":" .. GLOBAL.tostring(ing.amount or 1))
        end
    end
end

-- Catalogo estatico: o que este personagem pode, um dia, fabricar. Montado
-- uma vez por encarnacao (CanLearn depende das tags do personagem).
function K.catalogo()
    local b = builder()
    local todas = GLOBAL.AllRecipes
    if b == nil or todas == nil then return nil end

    local cats, cats_todas = categorias()
    local out = {}
    for nome, r in GLOBAL.pairs(todas) do
        local valida = not r.is_deconstruction_recipe
            and not fora_da_progressao(r.level)
            and (r.require_special_event == nil
                 or (GLOBAL.IsSpecialEventActive ~= nil
                     and GLOBAL.IsSpecialEventActive(r.require_special_event)))
        if valida then
            local ok, pode = GLOBAL.pcall(function() return b:CanLearn(nome) end)
            valida = ok and pode
        end
        if valida then
            local ing = {}
            ingredientes(r.ingredients, ing)
            ingredientes(r.character_ingredients, ing)
            ingredientes(r.tech_ingredients, ing)
            local produto = r.product or nome
            table.insert(out, {
                n = nome,
                p = produto ~= nome and produto or nil,
                q = (r.numtogive or 1) > 1 and r.numtogive or nil,
                ing = ing,
                tech = tech_txt(r.level),
                estr = r.placer ~= nil or nil,
                -- nounlock: so se faz NA estacao, nunca se aprende de vez.
                so_na_estacao = r.nounlock == true or nil,
                cat = cats[nome],
                cats = cats_todas[nome],
                nome = GLOBAL.STRINGS.NAMES[upper(produto)],
                desc = GLOBAL.STRINGS.RECIPE_DESC[upper(r.description or nome)]
                    or GLOBAL.STRINGS.RECIPE_DESC[upper(produto)],
            })
        end
    end
    table.sort(out, function(a, c) return a.n < c.n end)
    K._nomes = {}
    for _, r in GLOBAL.ipairs(out) do table.insert(K._nomes, r.n) end
    return out
end

-- Envia o catalogo ao bridge. POST unico; refeito a cada encarnacao, porque
-- a lista depende do personagem.
function K.enviar_catalogo()
    local cat = K.catalogo()
    if cat == nil then return false end
    local ok_json, corpo = GLOBAL.pcall(GLOBAL.json.encode, {
        personagem = GLOBAL.ThePlayer ~= nil and GLOBAL.ThePlayer.prefab or nil,
        receitas = cat,
    })
    if not ok_json then
        log("nao deu pra codificar o catalogo")
        return false
    end
    GLOBAL.pcall(function()
        GLOBAL.TheSim:QueryServer(AISURVIVOR.cfg.bridge_url .. "/receitas",
            function(_, is_successful, code)
                if is_successful then
                    log("catalogo enviado:", #cat, "receitas,", #corpo, "bytes")
                else
                    log("bridge recusou o catalogo (http", GLOBAL.tostring(code) .. ")")
                    K._enviado_para = nil
                end
            end, "POST", corpo)
    end)
    return true
end

-- Estado do craft AGORA: tecnologia disponivel (com a maquina por perto),
-- receitas ja aprendidas de vez e o que da pra fazer neste instante.
function K.estado_craft()
    local b = builder()
    local p = GLOBAL.ThePlayer
    if b == nil or p == nil then return nil end

    -- Reenvia o catalogo quando o personagem muda (morte, troca).
    if K._enviado_para ~= p.GUID then
        if K.enviar_catalogo() then K._enviado_para = p.GUID end
    end

    -- Craft confirmado pelo proprio jogo: o servidor so empurra o
    -- "buildsuccess" (builder.build, player_classified.lua) quando o item saiu
    -- ou a estrutura assentou. O nome vem do ultimo pedido do executor -- o
    -- evento nao diz qual receita foi.
    if K._ouvindo ~= p.GUID then
        K._ouvindo = p.GUID
        K._feitas = {}
        p:ListenForEvent("buildsuccess", function()
            if AISURVIVOR.ultimo_build ~= nil then
                table.insert(K._feitas, AISURVIVOR.ultimo_build)
            end
            -- Acabou de fabricar: o mundo mudou, vale pedir o proximo passo
            -- ja (o piso min_plan_gap continua valendo).
            AISURVIVOR.force_plan = true
        end)
    end
    if K._nomes == nil then return nil end

    local tech = nil
    GLOBAL.pcall(function() tech = tech_txt(b:GetTechTrees()) end)

    local sabe, pode = {}, {}
    local classified = b.classified
    for _, nome in GLOBAL.ipairs(K._nomes) do
        local r = GLOBAL.AllRecipes[nome]
        if r ~= nil then
            local aprendida = false
            if classified ~= nil and classified.recipes ~= nil and classified.recipes[nome] ~= nil then
                local okv, v = GLOBAL.pcall(function() return classified.recipes[nome]:value() end)
                aprendida = okv and v or false
            end
            if aprendida and r.level ~= nil and tech_txt(r.level) ~= nil then
                table.insert(sabe, nome)
            end
            local ok1, conhece = GLOBAL.pcall(function()
                return b:KnowsRecipe(r) or GLOBAL.CanPrototypeRecipe(r.level, b:GetTechTrees())
            end)
            if ok1 and conhece then
                local ok2, tem = GLOBAL.pcall(function() return b:HasIngredients(r) end)
                if ok2 and tem then table.insert(pode, nome) end
            end
        end
    end
    local feitas = K._feitas or {}
    K._feitas = {}
    return { tech = tech, aprendidas = sabe, pode = pode, feitas = feitas }
end

-- --------------------------------------------------------------- panela
--
-- A panela recebe 4 ingredientes e o prato depende das TAGS deles (carne 1,
-- vegetal 1, fruta 0.5, monstro...), nao dos nomes. Nao da pra ensinar isso
-- por lista: sao ~80 receitas com testes em codigo. Mas o proprio jogo
-- calcula -- cooking.CalculateRecipe(panela, {4 prefabs}) e a mesma funcao que
-- o servidor usa ao cozinhar. Aqui ela roda nas combinacoes possiveis da
-- mochila e devolve o que da pra cozinhar agora.
local cooking = nil
local MAX_TIPOS = 8   -- tipos de ingrediente considerados (os mais numerosos)

local function combinacoes(tipos, contagem)
    local out, atual = {}, {}
    local function rec(inicio, falta)
        if falta == 0 then
            table.insert(out, { GLOBAL.unpack(atual) })
            return
        end
        for i = inicio, #tipos do
            local t = tipos[i]
            local usados = 0
            for _, x in GLOBAL.ipairs(atual) do if x == t then usados = usados + 1 end end
            if usados < contagem[t] then
                table.insert(atual, t)
                rec(i, falta - 1)
                table.remove(atual)
            end
        end
    end
    rec(1, 4)
    return out
end

function K.pratos_possiveis(inventario)
    if cooking == nil then
        local ok, mod = GLOBAL.pcall(GLOBAL.require, "cooking")
        if not ok then return nil end
        cooking = mod
    end

    local contagem, tipos = {}, {}
    for _, linha in GLOBAL.ipairs(inventario or {}) do
        local pf = linha.prefab
        if pf ~= nil and cooking.IsCookingIngredient(pf) then
            if contagem[pf] == nil then table.insert(tipos, pf) end
            contagem[pf] = (contagem[pf] or 0) + (linha.qty or 1)
        end
    end
    if #tipos == 0 then return nil end

    -- Assinatura da mochila: so recalcula quando o que importa mudou.
    table.sort(tipos, function(a, b) return contagem[a] > contagem[b] end)
    while #tipos > MAX_TIPOS do table.remove(tipos) end
    local assinatura = {}
    for _, t in GLOBAL.ipairs(tipos) do
        table.insert(assinatura, t .. "=" .. GLOBAL.math.min(contagem[t], 4))
    end
    table.sort(assinatura)
    local chave = table.concat(assinatura, ",")
    if chave == K._panela_chave then return K._panela_cache end

    local pratos, vistos = {}, {}
    for _, combo in GLOBAL.ipairs(combinacoes(tipos, contagem)) do
        local ok, prato = GLOBAL.pcall(cooking.CalculateRecipe, "cookpot", combo)
        if ok and prato ~= nil and prato ~= "wetgoop" and not vistos[prato] then
            vistos[prato] = true
            table.insert(pratos, { prato = prato, com = combo })
        end
    end
    K._panela_chave, K._panela_cache = chave, (#pratos > 0 and pratos or nil)
    return K._panela_cache
end

-- --------------------------------------------------------- enciclopedia
--
-- Uma parte do Scrapbook tambem e util aqui no cliente: saber se algo
-- alimenta antes de chama-lo de comida. spoiled_food e spoiled_fish_small tem
-- tag de comida e hungervalue -10; a lista NAO_ALIMENTA da percepcao so sabia
-- do primeiro.
local scrapbook = nil

function K.fome_de(prefab)
    if scrapbook == nil then
        local ok, dados = GLOBAL.pcall(GLOBAL.require, "screens/redux/scrapbookdata")
        scrapbook = ok and dados or false
    end
    if not scrapbook then return nil end
    local e = scrapbook[prefab]
    return e ~= nil and e.hungervalue or nil
end
