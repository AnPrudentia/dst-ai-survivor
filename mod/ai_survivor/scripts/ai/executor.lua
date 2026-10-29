-- Traduz o intent do planner em acoes do cliente.
--
-- As assinaturas abaixo foram lidas de scripts.zip do jogo instalado
-- (networkclientrpc.lua e components/playercontroller.lua), nao chutadas.
--
-- Para trabalho no mundo nao montamos RPC na mao: pedimos ao
-- playercontroller a acao contextual do alvo (a mesma da barra de espaco) e
-- mandamos executar. O jogo resolve qual acao cabe (CHOP, MINE, PICK, PICKUP)
-- pela tag do alvo e pela ferramenta. Muito mais robusto que escolher action
-- code na mao.

local TheSim = GLOBAL.TheSim
local math = GLOBAL.math

local E = {}
AISURVIVOR.executor = E

E.current = nil     -- intent em execucao
E.started_at = 0
E.target_ent = nil  -- alvo TRAVADO do intent atual
E.last_work_log = 0
E.no_action_since = 0 -- desde quando o alvo nao oferece acao (0 = oferece)
E.last_action_id = nil -- ultima acao que o jogo resolveu pro alvo (CHOP, PICK...)
E.diag_at = 0          -- proximo instante em que vale logar o diagnostico
E.best_dist = nil      -- menor distancia ja alcancada do alvo atual
E.chase_since = nil    -- quando comecou a perseguicao do alvo atual
E.acted = false        -- o alvo atual ja aceitou pelo menos uma acao
E.build_pedido = nil   -- receita cuja reserva de material esta em transito
E.build_em = 0
E.esgotados = {}       -- alvos que nao oferecem acao: GUID -> quando expira
E.inalcancaveis = {}   -- alvos sem caminho: GUID -> quando expira
E.said = {}           -- palavras das ultimas falas, pra nao repetir a ideia
E.last_say_at = -1000

local function log(...)
    AISURVIVOR.log("exec", ...)
end

-- Recusa do NOSSO lado, no mesmo canal que o jogo usa pras recusas dele.
--
-- Antes o motivo ficava so no log: o planner pedia "build firepit" sem ter
-- rocks, o executor dizia "sem ingredientes" pra ninguem, e o pedido voltava
-- igual no ciclo seguinte. Agora vai pro snapshot junto com ultima_falha, e o
-- planner le o porque antes de repetir.
local function recusar(acao, motivo)
    AISURVIVOR.ultima_falha = {
        acao = GLOBAL.tostring(acao),
        motivo = GLOBAL.tostring(motivo),
        em = AISURVIVOR.simnow(),
    }
    log(acao, "recusado:", motivo)
end

local function pcontroller()
    local p = GLOBAL.ThePlayer
    return p ~= nil and p.components ~= nil and p.components.playercontroller or nil
end

local function rpc(name, ...)
    local id = GLOBAL.RPC[name]
    if id == nil then
        log("RPC desconhecido:", name)
        return false
    end
    GLOBAL.SendRPCToServer(id, ...)
    return true
end

-- RPC.LeftClick exige (action, x, z) numeros e platform_relative BOOL.
-- Passar nil em platform_relative derruba a validacao com
-- "Invalid LeftClick RPC" no log do servidor.
function E.move_to(x, z)
    if GLOBAL.type(x) ~= "number" or GLOBAL.type(z) ~= "number" then
        log("move_to com coordenada invalida")
        return false
    end
    return rpc("LeftClick", GLOBAL.ACTIONS.WALKTO.code, x, z,
               nil, nil, nil, nil, nil, nil, false)
end

-- O personagem esta executando alguma acao agora?
local function is_doing()
    local pc = pcontroller()
    if pc == nil or pc.IsDoingOrWorking == nil then return false end
    local ok, v = GLOBAL.pcall(function() return pc:IsDoingOrWorking() end)
    return ok and v or false
end

-- O personagem esta TRAVADO, nao apenas ocupado?
--
-- Diferenca que custou um teste de chop: cortar arvore leva varias
-- machadadas e o personagem fica em "doing" todo esse tempo, legitimamente.
-- Com o limite de 3 s e so o teste de "doing", o destrave abortava o corte
-- no meio -- eu tinha criado um bug com a correcao de outro.
--
-- A assinatura do deadlock de predicao e outra: doing E sem poder andar.
-- No travamento real o log dizia locomote=false; no corte normal, true.
local function esta_travado()
    local pc = pcontroller()
    if pc == nil then return false end
    if not is_doing() then return false end
    local ok, pode = GLOBAL.pcall(function() return pc:CanLocomote() end)
    return ok and not pode
end

-- Tira o personagem de um deadlock de predicao.
--
-- O cliente que preve entra em "doshortaction" no instante em que uma acao e
-- prevista e fica la esperando o servidor confirmar. Se o RPC nao chegou no
-- servidor, a confirmacao nunca vem: busy=true, doing=true,
-- CanLocomote=false, e o personagem nao anda nem age mais -- travado de
-- verdade, nao so para o bot.
--
-- Mandar o servidor pra idle NAO resolve: o estado preso e local. Quem tem de
-- limpar e o cliente.
function E.unstick(motivo)
    local p = GLOBAL.ThePlayer
    if p == nil then return false end
    local ok = GLOBAL.pcall(function()
        p:ClearBufferedAction()
        if p.components.locomotor ~= nil then p.components.locomotor:Stop() end
        if p.sg ~= nil then p.sg:GoToState("idle") end

        -- O inventario tem o PROPRIO lock, separado do stategraph:
        -- inventory_classified._busy, lido por IsBusy() antes de qualquer uso
        -- de item. Com ele preso, nenhum EAT ou EQUIP passa -- e passa calado,
        -- porque a funcao simplesmente retorna. Foi o que travou o char depois
        -- de uma rajada de EAT.
        local inv = p.replica ~= nil and p.replica.inventory or nil
        if inv ~= nil and inv.classified ~= nil then
            inv.classified._busy = false
        end
    end)
    log("destravando o personagem:", motivo or "?", "->", ok and "ok" or "falhou")
    E.no_action_since = 0
    E.target_ent = nil
    E.current = nil
    return ok
end

-- Resolve a acao contextual DESTE alvo e manda executar.
--
-- Por que nao DoActionButton(): ele chama GetActionButtonAction() sem alvo, e
-- ai o jogo escolhe sozinho a primeira entidade acionavel num raio de 6 --
-- que pode ser qualquer coisa menos o que o planner pediu.
--
-- Por que nao DoAction(buffaction) tambem: num cliente que preve, DoAction so
-- chama locomotor:PreviewAction(). Quem avisa o servidor e o `preview_cb` do
-- buffaction, e quem define esse callback e quem CRIOU a acao -- DoActionButton
-- e OnLeftClick cada um define o seu. O buffaction que sai de
-- GetActionButtonAction vem cru, sem preview_cb: o cliente rodava a animacao
-- de colher e nao mandava RPC nenhum. A cenoura continuava intacta no servidor
-- e o bot ficava presto em "doing", onde GetActionButtonAction passa a devolver
-- nil pra sempre ("sem acao disponivel").
--
-- Entao reproduzimos o bloco final do DoActionButton (playercontroller.lua
-- :2282), que e o unico que amarra o preview local ao RPC ActionButton.
function E.act_on(ent)
    local pc = pcontroller()
    if pc == nil or ent == nil or pc.GetActionButtonAction == nil then return false end

    local got, buffaction = GLOBAL.pcall(function() return pc:GetActionButtonAction(ent) end)
    if not got or buffaction == nil then
        -- GetActionButtonAction devolve nil por varios motivos e nao diz qual.
        -- Repetimos os testes do fonte (playercontroller.lua:2096) pra que o
        -- log aponte a causa em vez de so dizer "sem acao".
        if AISURVIVOR.cfg.debug and is_doing()
           and E.diag_at ~= nil and AISURVIVOR.simnow() > E.diag_at then
            E.diag_at = AISURVIVOR.simnow() + 4
            local function tf(f)
                local okx, v = GLOBAL.pcall(f)
                return okx and GLOBAL.tostring(v) or "?"
            end
            log("diag:",
                "busy=" .. tf(function() return pc:IsBusy() end),
                "doing=" .. tf(function() return pc:IsDoingOrWorking() end),
                "enabled=" .. tf(function() return (pc:IsEnabled()) end),
                "remote_action=" .. tf(function() return pc.remote_controls[GLOBAL.CONTROL_ACTION] end),
                "locomote=" .. tf(function() return pc:CanLocomote() end),
                "visivel=" .. tf(function() return ent.entity:IsVisible() end),
                "sg=" .. tf(function()
                    if GLOBAL.ThePlayer.sg == nil then return "nil" end
                    return GLOBAL.ThePlayer.sg.currentstate ~= nil
                        and GLOBAL.ThePlayer.sg.currentstate.name or "?"
                end),
                "buffered=" .. tf(function()
                    local b = GLOBAL.ThePlayer:GetBufferedAction()
                    return b ~= nil and (b.action ~= nil and b.action.id or "?") or "nenhum"
                end))
        end
        return false
    end

    local ok = GLOBAL.pcall(function()
        if pc.ismastersim then
            pc.locomotor:PushAction(buffaction, true)
        elseif pc.locomotor == nil then
            -- Cliente sem predicao: manda o RPC na hora.
            if buffaction.action.pre_action_cb ~= nil then
                buffaction.action.pre_action_cb(buffaction)
            end
            pc:RemoteActionButton(buffaction)
        elseif pc:CanLocomote() then
            if buffaction.action ~= GLOBAL.ACTIONS.WALKTO then
                buffaction.preview_cb = function()
                    pc:RemoteActionButton(buffaction)
                end
            end
            pc.locomotor:PreviewAction(buffaction, true)
        else
            return
        end
    end)

    if ok and AISURVIVOR.cfg.debug then
        E.last_action_id = buffaction.action ~= nil and buffaction.action.id or "?"
    end
    return ok
end

-- Clique esquerdo numa entidade, com a acao que o jogo oferece pra ele.
--
-- Abrir container (RUMMAGE) NAO e acao do botao de acao: vem do componente
-- container como acao de CENA (componentactions.lua:300), a do clique. O
-- E.act_on usa GetActionButtonAction e nunca recebia RUMMAGE -- medido: 30 s
-- de "abrindo a panela" com a panela fechada. Aqui a acao sai de
-- GetSceneActions e vai pelo mesmo caminho do OnLeftClick
-- (playercontroller.lua:4869): preview local + RPC.LeftClick no preview_cb,
-- com platform_relative booleano.
function E.clicar(ent, quer)
    local pc = pcontroller()
    local p = GLOBAL.ThePlayer
    local picker = p ~= nil and p.components ~= nil and p.components.playeractionpicker or nil
    if pc == nil or picker == nil or ent == nil then return false end

    local alvo_ids = {}
    for _, id in GLOBAL.ipairs(quer or {}) do alvo_ids[id] = true end
    local escolhida, vistas = nil, {}
    for _, right in GLOBAL.ipairs({ false, true }) do
        local ok, acts = GLOBAL.pcall(function() return picker:GetSceneActions(ent, right) end)
        if ok and acts ~= nil then
            for _, ba in GLOBAL.ipairs(acts) do
                if ba.action ~= nil then
                    table.insert(vistas, ba.action.id)
                    if escolhida == nil and alvo_ids[ba.action.id] then escolhida = ba end
                end
            end
        end
    end
    if escolhida == nil then
        local agora = AISURVIVOR.simnow()
        if (agora - (E._clicar_log or -100)) > 4 then
            E._clicar_log = agora
            log("clique em", GLOBAL.tostring(ent.prefab), "sem", table.concat(quer or {}, "/"),
                "; o jogo oferece:", #vistas > 0 and table.concat(vistas, ",") or "nada")
        end
        return false
    end

    local x, _, z = ent.Transform:GetWorldPosition()
    local ba = escolhida
    local function manda()
        GLOBAL.SendRPCToServer(GLOBAL.RPC.LeftClick, ba.action.code, x, z, ent,
                               true, nil, nil, ba.action.mod_name, nil, false)
    end
    return GLOBAL.pcall(function()
        if pc.ismastersim then
            pc.locomotor:PushAction(ba, true)
        elseif pc.locomotor == nil then
            manda()
        elseif pc:CanLocomote() then
            ba.preview_cb = manda
            pc.locomotor:PreviewAction(ba, true)
        end
    end)
end

-- DoAttackButton(retarget) cuida do RPC por conta propria: ele monta o
-- preview_cb que chama RemoteAttackButton (playercontroller.lua:2282+), ao
-- contrario do DoAction. Por isso aqui nao precisamos montar nada.
--
-- E ele aceita presa pacifica sem Ctrl: GetAttackTarget devolve o force_target
-- direto quando isretarget e true, sem exigir force_attack. Coelho, portanto,
-- e atacavel pelo bot, que nao tem teclado pra segurar Ctrl.
function E.attack(ent)
    local pc = pcontroller()
    if pc == nil or pc.DoAttackButton == nil then
        log("playercontroller sem DoAttackButton")
        return false
    end
    return GLOBAL.pcall(function() pc:DoAttackButton(ent) end)
end

-- Usa um item do inventario pela acao que o JOGO diz existir nele.
--
-- Antes montavamos RPC.UseItemFromInvTile com ACTIONS.EAT.code na mao. Um
-- action code que nao se aplica ao item e descartado do lado do servidor sem
-- aviso nenhum: o planner pedia "eat" a cada 15 s, o RPC saia, nada acontecia
-- e a fome continuava caindo. Sem log, os dois lados pareciam corretos.
--
-- playeractionpicker:GetInventoryActions(item, right) e a lista real de acoes
-- do clique no inventario. Quando a acao pedida nao esta nela, o log diz quais
-- estavam -- que e a informacao que faltava pra entender a falha.
local function inventory_actions(item)
    local p = GLOBAL.ThePlayer
    local picker = p ~= nil and p.components ~= nil and p.components.playeractionpicker or nil
    if picker == nil or item == nil then return {} end
    local found = {}
    for _, right in GLOBAL.ipairs({ true, false }) do
        local ok, acts = GLOBAL.pcall(function() return picker:GetInventoryActions(item, right) end)
        if ok and acts ~= nil then
            for _, a in GLOBAL.ipairs(acts) do
                if a.action ~= nil then GLOBAL.table.insert(found, a) end
            end
        end
    end
    return found
end

function E.use_item(item, wanted, prefab)
    if item == nil then
        -- No chao, por perto? Dizer isso muda a decisao: o bot morreu
        -- congelado pedindo "equip walterhat" com o chapeu no chao.
        local no_chao = prefab ~= nil and E.find(prefab, 20) or nil
        if no_chao ~= nil then
            -- distancia calculada aqui: dist_to so e declarado mais abaixo
            -- no arquivo, e chamar local antes da declaracao da nil em runtime.
            local d = 0
            GLOBAL.pcall(function()
                local px, _, pz = GLOBAL.ThePlayer.Transform:GetWorldPosition()
                local ix, _, iz = no_chao.Transform:GetWorldPosition()
                d = GLOBAL.math.sqrt((ix - px) ^ 2 + (iz - pz) ^ 2)
            end)
            recusar(wanted .. " " .. GLOBAL.tostring(prefab), "nao esta na mochila; esta no CHAO a "
                    .. GLOBAL.math.floor(d * 10) / 10 .. " -- pegue com gather antes")
        else
            recusar(wanted .. " " .. GLOBAL.tostring(prefab), "este item nao esta no inventario")
        end
        return false
    end

    -- Acha a acao REAL que o jogo oferece pra este item. O action code sai
    -- daqui e nao de ACTIONS[wanted].code: foi exatamente essa a diferenca
    -- entre funcionar e nao funcionar. Um codigo que nao corresponde a uma
    -- acao valida pro item e descartado pelo servidor sem aviso nenhum.
    local escolhida, disponiveis = nil, {}
    for _, a in GLOBAL.ipairs(inventory_actions(item)) do
        GLOBAL.table.insert(disponiveis, a.action.id)
        if a.action.id == wanted then escolhida = a end
    end
    if escolhida == nil then
        recusar(wanted .. " " .. item.prefab,
                "este item nao aceita " .. wanted .. "; aceita: " ..
                (#disponiveis > 0 and GLOBAL.table.concat(disponiveis, ",") or "nada"))
        return false
    end

    -- Personagem ocupado: o servidor descarta. Nao insista -- insistir em
    -- cima do lock do inventario foi o que prendeu o personagem antes.
    local pl = GLOBAL.ThePlayer
    if pl == nil then return false end
    if pl:HasTag("busy") or (pl.sg ~= nil and pl.sg:HasStateTag("busy")) then
        return false
    end
    local inv = pl.replica ~= nil and pl.replica.inventory or nil
    if inv ~= nil and inv.classified ~= nil and inv.classified._busy then
        return false
    end

    -- Mandamos o RPC na mao, com a assinatura lida de networkclientrpc.lua:
    --   ControllerUseItemOnSelfFromInvTile(player, action, item, mod_name)
    --   UseItemFromInvTile(player, action, item, controlmods, mod_name)
    --
    -- Por que nao a replica (inv:ControllerUseItemOnSelfFromInvTile) nem
    -- DoAction: as duas tem caminhos que terminam em "return" silencioso no
    -- cliente. O sintoma foi medido, nao suposto: 10 eventos "berries -> EAT"
    -- em 45 s com o estoque intacto em 8 e a fome caindo de 20 pra 12.
    local code = escolhida.action.code
    local mod_name = escolhida.action.mod_name

    local ok
    if wanted == "EQUIP" then
        ok = GLOBAL.pcall(function()
            GLOBAL.SendRPCToServer(GLOBAL.RPC.UseItemFromInvTile, code, item, nil, mod_name)
        end)
    else
        ok = GLOBAL.pcall(function()
            GLOBAL.SendRPCToServer(GLOBAL.RPC.ControllerUseItemOnSelfFromInvTile,
                                   code, item, mod_name)
        end)
    end

    if ok then
        log(item.prefab, "->", wanted, "(code " .. GLOBAL.tostring(code) .. ")")
    else
        log("falhou ao mandar RPC de", wanted, "em", item.prefab)
    end
    return ok
end

-- O planner comenta a cada plano, e varios planos seguidos chegam a mesma
-- conclusao com palavras diferentes ("precisamos de roupa termica", "preciso
-- de roupa termica", "faltam 3 dias de inverno"). Sem freio, o bot enche o
-- chat repetindo a mesma ideia.
local SAY_GAP = 90      -- segundos entre falas comuns
local SAY_HISTORY = 4   -- falas lembradas pra comparacao
local SAY_OVERLAP = 0.4 -- fracao de palavras em comum que ja conta como repeticao

-- Comparar o texto inteiro nao pega a repeticao que incomoda, porque as
-- palavras mudam. Comparar o conjunto de palavras longas pega.
local function keywords(msg)
    local set, n = {}, 0
    for w in GLOBAL.string.gmatch(GLOBAL.string.lower(msg), "[%a]+") do
        if #w >= 5 and not set[w] then
            set[w] = true
            n = n + 1
        end
    end
    return set, n
end

local function repeticao(msg)
    local novo, n = keywords(msg)
    if n == 0 then return false end
    for _, antigo in GLOBAL.ipairs(E.said) do
        local comuns = 0
        for w in GLOBAL.pairs(novo) do
            if antigo[w] then comuns = comuns + 1 end
        end
        if (comuns / n) >= SAY_OVERLAP then return true end
    end
    return false
end

-- force=true pula o freio: aviso de reflexo (perigo, noite) sempre sai.
function E.say(msg, force)
    if msg == nil or msg == "" then return false end
    msg = GLOBAL.tostring(msg)

    local now = AISURVIVOR.simnow()
    if not force then
        if (now - E.last_say_at) < SAY_GAP then return false end
        if repeticao(msg) then
            log("fala repetida, calado:", msg)
            return false
        end
    end

    local ok = GLOBAL.pcall(function() GLOBAL.TheNet:Say(msg) end)
    if ok then
        GLOBAL.table.insert(E.said, (keywords(msg)))
        while #E.said > SAY_HISTORY do GLOBAL.table.remove(E.said, 1) end
        E.last_say_at = now
    end
    return ok
end

local function dist_to(ent)
    local player = GLOBAL.ThePlayer
    if player == nil or ent == nil or not ent:IsValid() then return nil end
    local px, _, pz = player.Transform:GetWorldPosition()
    local ex, _, ez = ent.Transform:GetWorldPosition()
    return math.sqrt((ex - px) ^ 2 + (ez - pz) ^ 2)
end

function E.find(prefab, radius)
    local player = GLOBAL.ThePlayer
    if player == nil or prefab == nil or prefab == "" then return nil end
    local x, y, z = player.Transform:GetWorldPosition()
    local ents = TheSim:FindEntities(x, y, z, radius or AISURVIVOR.cfg.scan_radius,
                                     nil, { "FX", "NOCLICK", "INLIMBO" })
    local agora = AISURVIVOR.simnow()
    for _, e in GLOBAL.ipairs(ents) do
        if e.prefab == prefab and e:IsValid() then
            -- Alvo esgotado continua existindo no mundo. Um sapling colhido
            -- vira um sapling "pelado": mesma entidade, mesmo prefab, sem a
            -- tag pickable. Sem esta lista o bot escolhia o mesmo arbusto que
            -- ele proprio acabou de colher, de novo e de novo.
            local expira = E.esgotados[e.GUID]
            local sem_caminho = E.inalcancaveis[e.GUID]
            if sem_caminho ~= nil and agora > sem_caminho then
                E.inalcancaveis[e.GUID] = nil
                sem_caminho = nil
            end
            if (expira == nil or agora > expira) and sem_caminho == nil then
                E.esgotados[e.GUID] = nil
                return e
            end
        end
    end
    return nil
end

-- Marca o alvo como esgotado por um tempo. Recursos voltam (regrowth), entao
-- a marca expira em vez de ser definitiva.
local ESGOTADO_TTL = 90

-- Sem caminho ate o alvo e outra coisa, e dura muito mais: agua nao seca em 90
-- segundos. Com o TTL curto o bot voltava a escolher o mesmo milho do outro
-- lado do lago a cada minuto e meio, com fome 0 -- e cada tentativa custava os
-- 12 s do teste de progresso.
--
-- Nao e definitivo porque o mundo muda: ponte, barco, terreno novo. Dez
-- minutos de jogo e tempo de o bot estar em outro lugar.
local INALCANCAVEL_TTL = 600

-- Raio da "ilha" marcada junto. Sem caminho e propriedade do LUGAR, nao da
-- entidade: havia 9 corn_cooked e 5 fishmeat_small amontoados do outro lado da
-- agua, e marcar um por vez fez o bot gastar 12 s em cada -- com fome 0, ate
-- morrer de novo. Tudo a ate 5 unidades do alvo travado esta do mesmo lado.
local ILHA_RAIO = 5

function E.marcar_inalcancavel(ent)
    if ent == nil or ent.GUID == nil then return end
    local expira = AISURVIVOR.simnow() + INALCANCAVEL_TTL
    E.inalcancaveis[ent.GUID] = expira
    GLOBAL.pcall(function()
        local x, y, z = ent.Transform:GetWorldPosition()
        for _, vizinho in GLOBAL.ipairs(TheSim:FindEntities(x, y, z, ILHA_RAIO, nil,
                                                             { "FX", "NOCLICK", "INLIMBO" })) do
            if vizinho.GUID ~= nil and vizinho ~= GLOBAL.ThePlayer then
                E.inalcancaveis[vizinho.GUID] = expira
            end
        end
    end)
    local agora = AISURVIVOR.simnow()
    for guid, expira in GLOBAL.pairs(E.inalcancaveis) do
        if agora > expira then E.inalcancaveis[guid] = nil end
    end
end

function E.marcar_esgotado(ent)
    if ent == nil or ent.GUID == nil then return end
    E.esgotados[ent.GUID] = AISURVIVOR.simnow() + ESGOTADO_TTL
    -- Limpa o que ja expirou pra tabela nao crescer pra sempre.
    local agora = AISURVIVOR.simnow()
    for guid, expira in GLOBAL.pairs(E.esgotados) do
        if agora > expira then E.esgotados[guid] = nil end
    end
end

-- O alvo e bicho? Alguns prefabs de criatura tem nome de recurso e enganam o
-- planner: ele pediu "gather grassgekko" raciocinando que grama serve pra
-- fabricar, mas grassgekko e um lagarto que imita grama -- e foge. O bot
-- perseguiu de 17,8 pra 4,7 e depois pra 11, perdendo terreno.
--
-- Criatura tem replica.health; mato e arvore nao tem.
local function is_creature(ent)
    if ent == nil or ent.replica == nil then return false end
    return ent.replica.health ~= nil or ent.replica.combat ~= nil
end

function E.find_inventory(prefab)
    local player = GLOBAL.ThePlayer
    local inv = player ~= nil and player.replica ~= nil and player.replica.inventory or nil
    if inv == nil then return nil end
    local ok, items = GLOBAL.pcall(function() return inv:GetItems() end)
    if not ok or items == nil then return nil end
    for _, item in GLOBAL.pairs(items) do
        if item ~= nil and item.prefab == prefab then return item end
    end
    return nil
end

-- Examina algo: item da mochila ou entidade do mundo.
function E.inspect(alvo)
    if alvo == nil or alvo == "" then return false end
    local pl = GLOBAL.ThePlayer
    if pl == nil then return false end

    -- Primeiro na mochila, que e o caso dos chips.
    local item = E.find_inventory(alvo)
    if item ~= nil then
        local inv = pl.replica ~= nil and pl.replica.inventory or nil
        if inv ~= nil and inv.InspectItemFromInvTile ~= nil then
            local ok = GLOBAL.pcall(function() inv:InspectItemFromInvTile(item) end)
            log("examinando", alvo, ok and "(mochila)" or "- falhou")
            return ok
        end
    end

    -- Senao, no mundo: o jogo monta a acao de examinar pro alvo.
    local ent = E.find(alvo)
    if ent == nil then
        log("nao achei", alvo, "pra examinar")
        return false
    end
    local pc = pcontroller()
    if pc == nil or pc.GetInspectButtonAction == nil then return false end
    local got, act = GLOBAL.pcall(function() return pc:GetInspectButtonAction(ent) end)
    if not got or act == nil then
        log(alvo, "nao e examinavel agora")
        return false
    end
    local ok = GLOBAL.pcall(function() pc:DoAction(act) end)
    log("examinando", alvo, ok and "(no mundo)" or "- falhou")
    return ok
end

-- ------------------------------------------------------------- construcao
--
-- Declarado aqui, ANTES de E.build. Em Lua o local se resolve lexicalmente:
-- declarar depois da funcao deixa a variavel nil dentro dela, e foi assim que
-- um "attempt to compare nil with number" derrubou o loop inteiro do mod.
local BUILD_TIMEOUT = 6  -- se a reserva nao confirmar nisso, pede de novo

--
-- Receitas que valem pra sobrevivencia e pra montar base. Lista curada de
-- proposito: AllRecipes tem centenas, e mandar todas no snapshot inflaria o
-- payload sem ajudar o planner a decidir.
--
-- A ordem aqui e a ordem de progressao real do jogo: ferramenta, luz, fogo,
-- a science machine que destrava o resto, e so depois bau e conforto.
-- Ingredientes conferidos em scripts/recipes.lua.
-- O que da pra fabricar vem de knowledge.lua, que le AllRecipes do jogo.
-- Aqui morava uma lista de 18 receitas escrita a mao -- o bot nao sabia que
-- existia guarda-chuva, armadura ou panela porque ninguem tinha escrito.

local function builder()
    local p = GLOBAL.ThePlayer
    return p ~= nil and p.replica ~= nil and p.replica.builder or nil
end

-- A receita e possivel AGORA? Checa as duas coisas separadamente porque os
-- motivos sao diferentes e o planner precisa saber qual: sem tecnologia ele
-- tem que construir a science machine; sem ingrediente, tem que coletar.
-- Placa, lapide e afins abrem a tela de escrever ao serem assentadas
-- (PlayerHud:ShowWriteableWidget usa OpenScreenUnderPause). Escreve algo
-- curto e fecha: fechar sem escrever deixa a placa presa a este escritor.
function E.fechar_telas()
    local hud = GLOBAL.ThePlayer ~= nil and GLOBAL.ThePlayer.HUD or nil
    local tela = hud ~= nil and hud.writeablescreen or nil
    if tela == nil then return end
    GLOBAL.pcall(function()
        if tela.writeable ~= nil and tela.writeable.replica.writeable ~= nil then
            tela.writeable.replica.writeable:Write(GLOBAL.ThePlayer, "WX-78")
        end
    end)
    GLOBAL.pcall(function() hud:CloseWriteableWidget() end)
    log("fechei a tela de escrever")
end

function E.pode_construir(nome)
    local b = builder()
    local r = GLOBAL.AllRecipes ~= nil and GLOBAL.AllRecipes[nome] or nil
    if b == nil or r == nil then return false, "receita desconhecida" end

    -- KnowsRecipe so conta o que ja foi aprendido (ou a tecnologia inata do
    -- personagem). A da maquina ao lado vem de GetTechTrees -- e o mesmo par
    -- que o menu de craft usa (craftingmenu_hud.lua). So com KnowsRecipe o
    -- bot, colado na researchlab, dizia "sem tecnologia" pra toda SCIENCE1.
    local ok_tech, sabe = GLOBAL.pcall(function()
        return b:KnowsRecipe(r) or GLOBAL.CanPrototypeRecipe(r.level, b:GetTechTrees())
    end)
    if not ok_tech or not sabe then return false, "sem tecnologia" end

    local ok_ing, tem = GLOBAL.pcall(function() return b:HasIngredients(r) end)
    if not ok_ing or not tem then return false, "sem ingredientes" end

    return true, nil
end

-- Acha um ponto valido pra assentar a estrutura.
--
-- Nao basta "perto do bot": o jogo recusa terreno inadequado, sobreposicao e
-- o min_spacing da receita (firepit pede 2.5). Entao testamos pontos num
-- anel ao redor e deixamos CanBuildAtPoint decidir, em vez de supor.
local function ponto_para(r)
    local p = GLOBAL.ThePlayer
    local b = builder()
    if p == nil or b == nil then return nil end
    local px, _, pz = p.Transform:GetWorldPosition()

    for _, raio in GLOBAL.ipairs({ 3, 4.5, 6 }) do
        for passo = 0, 7 do
            local ang = passo * (GLOBAL.math.pi / 4)
            local x = px + GLOBAL.math.cos(ang) * raio
            local z = pz + GLOBAL.math.sin(ang) * raio
            local pt = GLOBAL.Vector3(x, 0, z)
            local ok, serve = GLOBAL.pcall(function()
                return b:CanBuildAtPoint(pt, r, 0)
            end)
            if ok and serve then return x, z end
        end
    end
    return nil
end

-- Constroi ou fabrica. Devolve true quando terminou (com sucesso ou nao) e
-- false quando falta mais um tick -- estrutura precisa de dois passos.
function E.build(nome)
    if nome == nil or nome == "" then return true end

    local pode, motivo = E.pode_construir(nome)

    -- Sem tecnologia: a receita existe, mas so se aprende PERTO da maquina
    -- certa (science machine, alchemy engine...). Prototipar e isso: o bonus
    -- de tecnologia so vale com o personagem ao lado da estacao. Entao vamos
    -- ate a estacao mais proxima e tentamos de la. Se mesmo ao lado ela nao
    -- basta, e porque precisa de uma maquina melhor -- e o planner precisa
    -- saber disso, nao de um "sem tecnologia" seco.
    if not pode and motivo == "sem tecnologia" then
        local p = GLOBAL.ThePlayer
        local px, py, pz = p.Transform:GetWorldPosition()
        -- O cliente nao sabe que tecnologia cada estacao da (o componente
        -- prototyper e do servidor). Entao tenta da mais perto pra mais longe
        -- e risca a que nao serviu: ir sempre na mais perto prendia o bot ao
        -- lado da seafaring_prototyper querendo SCIENCE2.
        if E.estacoes_riscadas == nil or E.estacoes_riscadas.receita ~= nome then
            E.estacoes_riscadas = { receita = nome }
        end
        local estacoes = TheSim:FindEntities(px, py, pz, 40, { "prototyper" })
        local perto, riscou = nil, false
        for _, e in GLOBAL.ipairs(estacoes) do
            -- So estacao que se constroi conta. O corvo do Cawnival
            -- (carnival_host) tambem tem a tag prototyper, voa, e o bot ficou
            -- correndo atras dele parado no mesmo lugar.
            if GLOBAL.AllRecipes[e.prefab] == nil then
                -- ignora
            elseif E.estacoes_riscadas[e.GUID] then
                riscou = true
            else
                perto = e
                break
            end
        end
        if perto == nil and riscou then
            E.estacoes_riscadas = nil
            recusar("build " .. nome, "passei por todas as estacoes de craft por perto e nenhuma tem a "
                    .. "tecnologia que esta receita pede; construa a estacao certa")
            return true
        end
        if perto == nil then
            local r = GLOBAL.AllRecipes[nome]
            recusar("build " .. nome, "precisa de tecnologia "
                    .. GLOBAL.tostring(r ~= nil and r.level ~= nil and (function()
                        local t = {}
                        for k, v in GLOBAL.pairs(r.level) do
                            if GLOBAL.type(v) == "number" and v > 0 then table.insert(t, k .. v) end
                        end
                        return table.concat(t, "+")
                    end)() or "?")
                    .. " e nao ha nenhuma estacao de craft por perto; construa uma (researchlab da SCIENCE1)")
            return true
        end
        local d = dist_to(perto)
        if d ~= nil and d > 3 then
            -- Sem chegar mais perto em 8 s, o caminho nao existe: risca.
            local agora = AISURVIVOR.simnow()
            local r = E.estacoes_riscadas
            if r.indo ~= perto.GUID or d < (r.melhor or 1e9) - 0.3 then
                r.indo, r.melhor, r.desde_ida = perto.GUID, d, agora
            elseif agora - r.desde_ida > 8 then
                r[perto.GUID] = true
                log("build", nome, ": nao chego em", perto.prefab, "- tentando outra")
                return false
            end
            local ex, _, ez = perto.Transform:GetWorldPosition()
            E.move_to(ex, ez)
            return false
        end
        -- Ao lado e ainda sem tecnologia. O bonus da estacao chega pela rede
        -- um instante depois de chegar (o servidor reavalia o prototyper
        -- periodicamente); julgar na hora riscava ate a researchlab.
        local agora = AISURVIVOR.simnow()
        if E.estacoes_riscadas.ao_lado ~= perto.GUID then
            E.estacoes_riscadas.ao_lado = perto.GUID
            E.estacoes_riscadas.desde = agora
            return false
        end
        if agora - (E.estacoes_riscadas.desde or agora) < 2 then
            return false
        end
        -- Esperou e nada: esta nao serve, proxima.
        E.estacoes_riscadas[perto.GUID] = true
        log("build", nome, ": ", perto.prefab, "nao tem a tecnologia, tentando outra")
        return false
    end

    if not pode then
        -- Com a build ja reservada os ingredientes sairam do inventario, e
        -- HasIngredients passa a dizer "sem ingredientes". Nesse caso seguir
        -- em frente e o certo: falta so assentar.
        local b0 = builder()
        local reservado = false
        if b0 ~= nil then
            local ok, v = GLOBAL.pcall(function() return b0:IsBuildBuffered(nome) end)
            reservado = ok and v or false
        end
        if not reservado then
            recusar("build " .. nome, motivo)
            return true
        end
    end

    local b = builder()
    local r = GLOBAL.AllRecipes[nome]
    local rpc_id = r ~= nil and r.rpc_id or nil
    if b == nil or GLOBAL.type(rpc_id) ~= "number" then
        log("receita sem rpc_id:", nome)
        return true
    end

    -- Parar antes de construir. O caminho do cliente que preve so manda o RPC
    -- dentro de `elseif self:CanLocomote()`, e andando isso e false -- nao sai
    -- RPC nem erro.
    local pc = pcontroller()
    if pc ~= nil and pc.locomotor ~= nil then
        GLOBAL.pcall(function() pc.locomotor:Stop() end)
    end

    -- Item simples: um passo, cai na mochila.
    if r.placer == nil then
        local ok = GLOBAL.pcall(function()
            GLOBAL.SendRPCToServer(GLOBAL.RPC.MakeRecipeFromMenu, rpc_id, nil)
        end)
        AISURVIVOR.ultimo_build = nome
        log(ok and "fabricando" or "falhou ao fabricar", nome)
        return true
    end

    -- Estrutura: DOIS passos, e e isso que faltava.
    --
    -- builder:MakeRecipeAtPoint (components/builder.lua) exige
    -- `self:IsBuildBuffered(recipe.name)` antes de assentar qualquer coisa.
    -- E o mesmo que a interface faz: clicar na receita no menu reserva os
    -- ingredientes e poe o placer na mao (BufferBuild), e so o clique
    -- seguinte, no chao, constroi.
    --
    -- Sem o primeiro passo o segundo e descartado em silencio -- nem o
    -- servidor chamando MakeRecipeAtPoint direto criava a fogueira, o que foi
    -- o que descartou a suspeita de RPC.
    local ok_buf, reservado = GLOBAL.pcall(function() return b:IsBuildBuffered(nome) end)
    if not (ok_buf and reservado) then
        if E.build_pedido ~= nome or (AISURVIVOR.simnow() - (E.build_em or 0)) > BUILD_TIMEOUT then
            E.build_pedido = nome
            E.build_em = AISURVIVOR.simnow()
            local ok = GLOBAL.pcall(function()
                GLOBAL.SendRPCToServer(GLOBAL.RPC.BufferBuild, rpc_id)
            end)
            log(ok and "reservando material pra" or "falhou ao reservar", nome)
        end
        -- Devolve false: o assentamento vem no proximo tick, quando o
        -- servidor tiver confirmado a reserva.
        return false
    end

    local x, z = ponto_para(r)
    if x == nil then
        recusar("build " .. nome, "nenhum lugar valido por perto: terreno ou espacamento")
        return true
    end

    local ok = GLOBAL.pcall(function()
        GLOBAL.SendRPCToServer(GLOBAL.RPC.MakeRecipeAtPoint,
                               rpc_id, x, z, 0, nil, nil, false)
    end)
    AISURVIVOR.ultimo_build = nome
    log(ok and "assentando" or "falhou ao assentar", nome,
        "em", GLOBAL.math.floor(x) .. "," .. GLOBAL.math.floor(z))
    E.build_pedido = nil
    return true
end

-- Aproxima do alvo e, quando da pra agir, aperta espaco.
local WORK_RANGE = 3.5
local PATIENCE = 5       -- tolerancia a recusa transitoria antes de desistir do alvo
local ARRIVE_RANGE = 2.5 -- distancia que conta como "cheguei" num goto
local STUCK_LIMIT = 8    -- segundos travado antes de forcar o destrave. Alto de
                         -- proposito: derrubar uma arvore leva varias
                         -- machadadas e nao pode ser confundido com travamento.
local GIVE_UP_GAIN = 3   -- folga base; soma-se um quarto da distancia do alvo
local CHASE_MIN = 4      -- segundos de perseguicao antes de julgar afastamento
local ACTED_GRACE = 1.5  -- espera curta depois de agir, so pra animacao fechar
local SEM_PROGRESSO = 12 -- segundos andando sem encurtar a distancia
local PASSO_MINIMO = 0.3 -- encurtar menos que isso nao conta como progresso

-- Alvo inalcancavel: a distancia NAO aumenta, ela trava.
--
-- A regra de desistencia que existia olhava alvo se AFASTANDO (presa que
-- foge). Nao cobria o caso que matou o bot: milho cozido a 7,7 do outro lado
-- da agua. O log repetia "corn_cooked a 7.7 - andando" com o decimal
-- identico, cinquenta vezes, enquanto a fome ia de 27 a 0 -- e o planner, que
-- recebia o intent como "em andamento", nunca foi avisado de que aquele
-- caminho nao existia.
--
-- Entao o teste e progresso, nao afastamento: se em 12 s de caminhada a
-- melhor distancia nao encurtou nem 0,3, nao ha caminho.
local function travou_sem_chegar(now)
    return E.progresso_em ~= nil and (now - E.progresso_em) > SEM_PROGRESSO
end

local function registrar_progresso(d, now)
    if E.best_dist == nil or d < (E.best_dist - PASSO_MINIMO) then
        E.best_dist = d
        E.progresso_em = now
    elseif E.progresso_em == nil then
        E.progresso_em = now
    end
end

local function work_on(prefab)
    -- Alvo TRAVADO: refazer o find a cada tick faz o bot perseguir "o mais
    -- proximo", que muda enquanto ele caminha, e ele nunca chega em nenhum.
    -- Escolhe uma vez e persegue aquele ate acabar ou sumir.
    if E.target_ent == nil or not E.target_ent:IsValid() or E.target_ent.prefab ~= prefab then
        E.target_ent = E.find(prefab)
        if E.target_ent == nil then
            -- Recusa, e nao so log: sem ela a fila de passos nao sabia que o
            -- passo falhou e seguia pro proximo -- mandou fabricar machado com
            -- os gravetos que este gather nunca trouxe.
            recusar("gather " .. GLOBAL.tostring(prefab),
                    "nao ha " .. GLOBAL.tostring(prefab) .. " pronto pra colher por perto")
            E.current = nil
            return
        end
        if is_creature(E.target_ent) then
            recusar("gather " .. prefab, "isto e uma criatura, nao um recurso")
            E.target_ent = nil
            E.current = nil
            return
        end
        E.best_dist = nil   -- alvo novo, recomeca a medir a aproximacao
        E.progresso_em = nil
        E.chase_since = nil
        E.acted = false
    end

    local ent = E.target_ent
    local d = dist_to(ent)
    if d == nil then
        E.target_ent = nil
        return
    end

    local now = AISURVIVOR.simnow()
    local verbose = (now - E.last_work_log) >= 2
    if verbose then E.last_work_log = now end

    if d > WORK_RANGE then
        -- Perdendo terreno: ou o alvo se move, ou o caminho esta bloqueado.
        -- Em qualquer um dos casos insistir e andar em circulos.
        -- Tolerancia PROPORCIONAL, nao fixa. Com margem fixa de 3, um alvo a
        -- 23 unidades era abandonado so por desviar de uma arvore no caminho:
        -- "sapling esta se afastando (22.9 -> 26.2)". Sapling nao anda.
        -- O pathing do jogo nao vai em linha reta, e quanto mais longe o
        -- alvo, mais desvio cabe no trajeto.
        local folga = GIVE_UP_GAIN + (E.best_dist or d) * 0.25
        if E.best_dist ~= nil and d > (E.best_dist + folga)
           and (now - (E.chase_since or now)) > CHASE_MIN then
            log(prefab, "esta se afastando (", GLOBAL.math.floor(E.best_dist * 10) / 10,
                "->", GLOBAL.math.floor(d * 10) / 10, ") - desistindo")
            E.target_ent = nil
            E.current = nil
            E.best_dist = nil
            return
        end
        registrar_progresso(d, now)
        if E.chase_since == nil then E.chase_since = now end

        -- Caminho inexistente: desiste, marca o alvo e CONTA pro planner.
        -- Sem a recusa ele pediria o mesmo alvo no plano seguinte.
        if travou_sem_chegar(now) then
            log(prefab, "a", GLOBAL.math.floor(d * 10) / 10,
                "- distancia travada por", SEM_PROGRESSO, "s, desistindo")
            E.marcar_inalcancavel(ent)
            recusar(prefab, "nao consigo chegar nele: andei "
                    .. SEM_PROGRESSO .. "s e a distancia ficou em "
                    .. GLOBAL.math.floor(d * 10) / 10
                    .. ". Deve haver agua ou parede no caminho; escolha outro alvo")
            E.target_ent = nil
            E.current = nil
            E.best_dist = nil
            E.progresso_em = nil
            return
        end

        local ex, _, ez = ent.Transform:GetWorldPosition()
        E.move_to(ex, ez)
        E.no_action_since = 0
        if verbose then
            log(prefab, "a", GLOBAL.math.floor(d * 10) / 10, "- andando")
        end
    elseif E.act_on(ent) then
        E.no_action_since = 0
        E.acted = true          -- este alvo ja aceitou uma acao
        if verbose then
            log(prefab, "ao alcance -", E.last_action_id or "agindo")
        end
    else
        -- Recusa aqui nao quer dizer "nao ha nada a fazer". O proprio
        -- playercontroller devolve nil enquanto o RPC anterior nao foi
        -- confirmado pelo servidor ("don't want to spam the action button") e
        -- durante a animacao de trabalho. Soltar o alvo na primeira recusa
        -- fazia o bot abandonar o capim que estava colhendo 2 s antes.
        if E.no_action_since == 0 then E.no_action_since = now end
        local esperando = now - E.no_action_since

        -- Se este alvo JA aceitou uma acao e agora nao oferece mais nada, ele
        -- acabou -- o arbusto foi colhido, a arvore caiu. Nao ha o que esperar:
        -- antes o bot ficava os 5 s da paciencia parado na frente de um
        -- berrybush vazio antes de procurar o proximo.
        if E.acted and not is_doing() and esperando > ACTED_GRACE then
            log(prefab, "colhido - procurando outro")
            E.marcar_esgotado(ent)
            E.target_ent = nil
            E.current = nil
            E.no_action_since = 0
            E.acted = false
            return
        end

        if esperando > STUCK_LIMIT and esta_travado() then
            -- Nao e recusa transitoria: o personagem esta parado numa acao que
            -- o servidor nunca vai confirmar. Soltar o alvo aqui nao ajudaria,
            -- porque ele continuaria sem conseguir agir nem andar.
            E.unstick("preso em acao por " .. GLOBAL.math.floor(esperando) .. "s")
        elseif esperando > PATIENCE then
            -- Estado limpo e nenhuma acao: este alvo especifico acabou (ja foi
            -- colhido, falta ferramenta, ou nao era trabalhavel). Marca pra
            -- procurar outro em vez de voltar neste.
            log(prefab, "nao oferece acao - marcando como esgotado e procurando outro")
            E.marcar_esgotado(ent)
            E.target_ent = nil
            E.current = nil
            E.no_action_since = 0
        end
    end
end

-- Usa um item do inventario EM CIMA de uma entidade do mundo -- dar lenha pra
-- fogueira, costurar, consertar. E um caminho diferente do use_item: ali o
-- alvo e o proprio personagem, aqui o alvo e outra entidade e o RPC leva esse
-- alvo explicito.
--
-- O alvo explicito e o detalhe que importa. O caminho do cliente
-- (PlayerController:DoControllerUseItemOnSceneFromInvTile) manda o RPC SEM
-- target: quem joga com controle esta mirando, e o servidor resolve o alvo
-- pela mira. O bot nao tem mira. Mas o RPC aceita target
-- (networkclientrpc.lua:773, optentity(target)), e e assim que
-- RemoteControllerUseItemOnSceneFromInvTile manda -- com buffaction.target.
--
-- A acao sai de GetUseItemActions(alvo, item), nunca de ACTIONS.ADDFUEL.code
-- escrito na mao. Alem da licao antiga (code montado na mao e descartado em
-- silencio), aqui tem um motivo a mais: chovendo, o jogo troca ADDFUEL por
-- ADDWETFUEL (componentactions.lua:1314, inst:GetIsWet()). Quem decide isso e
-- o jogo; pedir a acao errada e perder o RPC calado.
function E.use_item_on(item, target, aceitas)
    local pc = pcontroller()
    local p = GLOBAL.ThePlayer
    if pc == nil or p == nil or item == nil or target == nil then return false end

    local picker = p.components ~= nil and p.components.playeractionpicker or nil
    if picker == nil then
        log("sem playeractionpicker")
        return false
    end

    local quer, filtrando = {}, false
    for _, id in GLOBAL.ipairs(aceitas or {}) do quer[id] = true filtrando = true end

    local escolhida, disponiveis = nil, {}
    for _, right in GLOBAL.ipairs({ false, true }) do
        local ok, acts = GLOBAL.pcall(function()
            return picker:GetUseItemActions(target, item, right)
        end)
        if ok and acts ~= nil then
            for _, ba in GLOBAL.ipairs(acts) do
                if ba.action ~= nil then
                    GLOBAL.table.insert(disponiveis, ba.action.id)
                    if escolhida == nil and (not filtrando or quer[ba.action.id]) then
                        escolhida = ba
                    end
                end
            end
        end
    end

    if escolhida == nil then
        recusar(item.prefab .. " -> " .. GLOBAL.tostring(target.prefab),
                "o jogo nao oferece essa acao; oferece: " ..
                (#disponiveis > 0 and GLOBAL.table.concat(disponiveis, ",") or "nada"))
        return false
    end

    -- Ocupado: o servidor descarta o RPC em silencio. Os dois travamentos
    -- conhecidos, o do stategraph e o lock proprio do inventario.
    --
    -- Devolve o MOTIVO, e nao so false. Antes quem chamava nao distinguia
    -- "ocupado agora" de "nao da": cozinhar e abastecer encerravam o intent na
    -- hora, sem log nenhum -- medido no teste do cook, intent recebido e nada
    -- aconteceu. Ocupado e passageiro; quem chama tenta de novo no tick seguinte.
    local inv = p.replica ~= nil and p.replica.inventory or nil
    if p:HasTag("busy") or (p.sg ~= nil and p.sg:HasStateTag("busy"))
       or (inv ~= nil and inv.classified ~= nil and inv.classified._busy) then
        local agora = AISURVIVOR.simnow()
        if (agora - (E._ocupado_log or -100)) > 3 then
            E._ocupado_log = agora
            log("ocupado, esperando pra", escolhida.action.id, "em", GLOBAL.tostring(target.prefab))
        end
        return false, "ocupado"
    end

    local ba = escolhida
    local function manda()
        GLOBAL.SendRPCToServer(GLOBAL.RPC.ControllerUseItemOnSceneFromInvTile,
                               ba.action.code, item, ba.target or target,
                               ba.action.mod_name)
    end

    local enviado = false
    local ok = GLOBAL.pcall(function()
        if pc.ismastersim then
            pc.locomotor:PushAction(ba, true)
            enviado = true
        elseif pc.locomotor == nil then
            if ba.action.pre_action_cb ~= nil then ba.action.pre_action_cb(ba) end
            manda()
            enviado = true
        elseif pc:CanLocomote() then
            -- O preview_cb e o unico lugar de onde o RPC sai no cliente que
            -- preve: PreviewAction anda ate o alvo e dispara o callback na
            -- hora de agir. Sem ele, animacao sem RPC -- o bug que fazia o
            -- personagem colher no vazio.
            ba.preview_cb = function() manda() end
            pc.locomotor:PreviewAction(ba, true)
            enviado = true
        end
    end)

    if ok and enviado then
        log(item.prefab, "->", ba.action.id, "em", GLOBAL.tostring(target.prefab))
        return true
    end
    if not ok then log("falhou ao mandar", ba.action.id, "em", GLOBAL.tostring(target.prefab)) end
    return false
end

-- Combustivel que vale a pena queimar, do melhor pro pior. Nao e lista de
-- adivinhacao: quem decide se o item serve e a tag BURNABLE_fuel, checada
-- abaixo. Esta ordem so evita queimar o que tem uso melhor (grama vira corda,
-- graveto vira ferramenta) antes da tora e do carvao.
--
-- spoiled_food vem primeiro de proposito, embora renda pouco (SMALL_FUEL):
-- queimar nao custa nada, porque comer custa -- hungervalue -10. Lixo antes
-- de material.
local LENHA = { "spoiled_food", "log", "charcoal", "pinecone", "twigs", "cutgrass", "boards" }

function E.abastecer(prefab_alvo)
    local p = GLOBAL.ThePlayer
    if p == nil then return true end

    local alvo = E.find(prefab_alvo or "firepit", 20)
    if alvo == nil then
        recusar("fuel " .. GLOBAL.tostring(prefab_alvo), "nao achei isso por perto")
        return true
    end

    -- Aceita combustivel? A tag e do jogo (fueled.lua, fueltype.."_fueled").
    if not alvo:HasTag("BURNABLE_fueled") then
        recusar("fuel " .. alvo.prefab, "isto nao aceita lenha")
        return true
    end

    local item = nil
    for _, prefab in GLOBAL.ipairs(LENHA) do
        local cand = E.find_inventory(prefab)
        if cand ~= nil and cand:HasTag("BURNABLE_fuel") then item = cand break end
    end
    -- Nada na lista: aceita qualquer coisa da mochila que o jogo marque como
    -- combustivel (tabua, pinhao, o que apareceu) -- MENOS comida.
    --
    -- Isto nao e preciosismo. No DST quase toda comida tem BURNABLE_fuel, e
    -- spoiled_food tambem: medido aqui, o bot tinha 77 de comida podre e zero
    -- de lenha, com 17 pinheiros a 3,5 de distancia. Queimar o estoque teria
    -- sido pessimo duas vezes -- comida podre rende quase nada de fogo, e pro
    -- WX-78, que e robo, podre continua sendo comida.
    if item == nil then
        for _, linha in GLOBAL.ipairs(AISURVIVOR.perception.inventory(p)) do
            if linha.fuel and not linha.edible then
                local cand = E.find_inventory(linha.prefab)
                if cand ~= nil then item = cand break end
            end
        end
    end
    if item == nil then
        -- A recusa volta pro planner no campo ultima_falha, com o caminho
        -- dito por extenso. Quem decide cortar arvore e ele, nao o executor.
        recusar("fuel " .. alvo.prefab,
                "nao tenho lenha; so comida, e comida nao se queima. "
                .. "Corte uma arvore primeiro (chop evergreen) pra ter log")
        return true
    end

    local d = dist_to(alvo)
    if d ~= nil and d > WORK_RANGE then
        local ax, _, az = alvo.Transform:GetWorldPosition()
        E.move_to(ax, az)
        return false
    end

    -- Para antes de mandar: o caminho do cliente so emite RPC com
    -- CanLocomote(), e caminhando ele responde false.
    GLOBAL.pcall(function() if p.components.locomotor ~= nil then p.components.locomotor:Stop() end end)

    local _, motivo = E.use_item_on(item, alvo, { "ADDFUEL", "ADDWETFUEL" })
    return motivo ~= "ocupado"
end

-- Cozinha um item da mochila num fogo aceso.
--
-- E a acao COOK do jogo: item com a tag "cookable" num alvo com a tag
-- "cooker" (componentactions.lua decide isso; firepit.lua e campfire.lua
-- fazem AddTag("cooker")). O fogo precisa estar ACESO -- fogueira apagada nao
-- cozinha, e o jogo nem oferece a acao.
--
-- Vale a pena porque muda os numeros, e a enciclopedia mostra: meat cru tira
-- 10 de sanidade, cookedmeat nao tira e cura 3. Berries cozidas rendem 12,5 de
-- fome em vez de 9,4.
function E.cozinhar(prefab)
    local item = E.find_inventory(prefab)
    if item == nil then
        recusar("cook " .. GLOBAL.tostring(prefab), "nao tenho isso na mochila")
        return true
    end
    if not item:HasTag("cookable") then
        recusar("cook " .. prefab, "isto nao se cozinha no fogo")
        return true
    end

    local p = GLOBAL.ThePlayer
    local px, py, pz = p.Transform:GetWorldPosition()
    local fogo = nil
    for _, e in GLOBAL.ipairs(TheSim:FindEntities(px, py, pz, 30, { "cooker", "fire" })) do
        fogo = e
        break
    end
    if fogo == nil then
        recusar("cook " .. prefab, "nenhum fogo ACESO por perto; acenda uma fogueira (fuel) ou faca uma campfire")
        return true
    end

    local d = dist_to(fogo)
    if d ~= nil and d > WORK_RANGE then
        local agora = AISURVIVOR.simnow()
        if (agora - (E._cook_log or -100)) > 3 then
            E._cook_log = agora
            log("cook", prefab, "- indo pro", fogo.prefab, "a", GLOBAL.math.floor(d * 10) / 10)
        end
        local fx, _, fz = fogo.Transform:GetWorldPosition()
        E.move_to(fx, fz)
        return false
    end
    GLOBAL.pcall(function() if p.components.locomotor ~= nil then p.components.locomotor:Stop() end end)
    local _, motivo = E.use_item_on(item, fogo, { "COOK" })
    return motivo ~= "ocupado"
end

-- Panela: cozinhar um prato de 4 ingredientes.
--
-- Cinco passos, cada um esperando a confirmacao do servidor antes do proximo
-- -- e o protocolo de container, o lugar com mais chance de RPC descartado em
-- silencio. Cada passo foi lido na fonte:
--
--   1. achar a panela: tag "stewer" (components/stewer.lua:52)
--   2. abrir: a acao do botao de acao nela e RUMMAGE; vai por E.act_on
--   3. por os 4 itens: RPC.MoveInvItemFromAllOfSlot(slot, panela). A panela nao
--      empilha (containers.lua, acceptsstacks = false), e nesse caso o jogo
--      move UM item e devolve o resto da pilha ao mesmo slot
--      (container.lua, "non-stacking container") -- entao e um RPC por item
--   4. cozinhar: RPC.DoWidgetButtonAction(ACTIONS.COOK.code, panela), o mesmo
--      que o botao "Cozinhar" do widget manda (containers.lua:381)
--   5. colher: quando aparece a tag "donecooking", E.act_on de novo (HARVEST)
--
-- Os ingredientes vem da simulacao do proprio jogo (knowledge.pratos_possiveis
-- usa cooking.CalculateRecipe), nao de receita escrita aqui.
local PANELA_PASSO = 0.8   -- segundos entre RPCs de item: tempo do servidor responder

local function itens_do_container(c)
    local out = {}
    local ok, itens = GLOBAL.pcall(function() return c:GetItems() end)
    if ok and itens ~= nil then
        for _, it in GLOBAL.pairs(itens) do
            if it ~= nil and it.prefab ~= nil then out[it.prefab] = (out[it.prefab] or 0) + 1 end
        end
    end
    return out
end

local function slot_na_mochila(prefab)
    local p = GLOBAL.ThePlayer
    local inv = p ~= nil and p.replica ~= nil and p.replica.inventory or nil
    if inv == nil then return nil end
    local ok, itens = GLOBAL.pcall(function() return inv:GetItems() end)
    if not ok or itens == nil then return nil end
    for slot, it in GLOBAL.pairs(itens) do
        if it ~= nil and it.prefab == prefab then return slot end
    end
    return nil
end

function E.panela(prato)
    local p = GLOBAL.ThePlayer
    local K = AISURVIVOR.knowledge
    local agora = AISURVIVOR.simnow()

    -- 1. a panela
    local px, py, pz = p.Transform:GetWorldPosition()
    local panela = TheSim:FindEntities(px, py, pz, 30, { "stewer" })[1]
    if panela == nil then
        recusar("cookpot " .. GLOBAL.tostring(prato),
                "nao ha panela por perto; construa uma (build cookpot, precisa SCIENCE1)")
        return true
    end

    -- Prato pronto la dentro (nosso ou de antes): colher primeiro.
    if panela:HasTag("donecooking") then
        local d = dist_to(panela)
        if d ~= nil and d > WORK_RANGE then
            local x, _, z = panela.Transform:GetWorldPosition()
            E.move_to(x, z)
            return false
        end
        if E.act_on(panela) or E.clicar(panela, { "HARVEST" }) then
            log("panela pronta - colhendo")
            E._panela = nil
            return true
        end
        return false
    end

    -- Cozinhando: esperar ao lado.
    if E._panela ~= nil and E._panela.cozinhando then
        if (agora - E._panela.cozinhando) > 3 and (agora - (E._panela_log or -100)) > 5 then
            E._panela_log = agora
            log("panela cozinhando", GLOBAL.tostring(E._panela.prato), "- esperando")
        end
        return false
    end

    -- Ingredientes: a combinacao que a simulacao do jogo achou pra este prato.
    if E._panela == nil or E._panela.prato ~= prato then
        local combo = nil
        local inv = AISURVIVOR.perception.inventory(p)
        for _, opc in GLOBAL.ipairs((K ~= nil and K.pratos_possiveis(inv)) or {}) do
            if opc.prato == prato then combo = opc.com break end
        end
        if combo == nil then
            recusar("cookpot " .. GLOBAL.tostring(prato),
                    "com o que esta na mochila esse prato nao sai; veja o campo panela")
            return true
        end
        local alvo = {}
        for _, pf in GLOBAL.ipairs(combo) do alvo[pf] = (alvo[pf] or 0) + 1 end
        E._panela = { prato = prato, alvo = alvo, ultimo = -100 }
        log("panela:", prato, "com", table.concat(combo, ", "))
    end

    -- 2. chegar e abrir
    local d = dist_to(panela)
    if d ~= nil and d > 2.5 then
        local x, _, z = panela.Transform:GetWorldPosition()
        E.move_to(x, z)
        return false
    end
    local c = panela.replica ~= nil and panela.replica.container or nil
    if c == nil then
        recusar("cookpot " .. prato, "a panela nao tem container (esta cozinhando?)")
        E._panela = nil
        return true
    end
    local aberta = false
    GLOBAL.pcall(function() aberta = c:IsOpenedBy(p) end)
    if not aberta then
        if (agora - E._panela.ultimo) > PANELA_PASSO * 2 then
            E._panela.ultimo = agora
            GLOBAL.pcall(function() if p.components.locomotor ~= nil then p.components.locomotor:Stop() end end)
            E.clicar(panela, { "RUMMAGE" })
            log("abrindo a panela")
        end
        return false
    end

    -- 3. um item por vez, esperando o servidor entre eles
    if (agora - E._panela.ultimo) < PANELA_PASSO then return false end
    local dentro = itens_do_container(c)
    for pf, n in GLOBAL.pairs(E._panela.alvo) do
        if (dentro[pf] or 0) < n then
            local slot = slot_na_mochila(pf)
            if slot == nil then
                recusar("cookpot " .. prato, "acabou " .. pf .. " na mochila no meio do caminho")
                E._panela = nil
                return true
            end
            E._panela.ultimo = agora
            GLOBAL.pcall(function()
                GLOBAL.SendRPCToServer(GLOBAL.RPC.MoveInvItemFromAllOfSlot, slot, panela)
            end)
            log("panela <-", pf, "(slot " .. slot .. ")")
            return false
        end
    end

    -- 4. cheia com o que queriamos: cozinhar
    local cheia = false
    GLOBAL.pcall(function() cheia = c:IsFull() end)
    if not cheia then return false end
    GLOBAL.pcall(function()
        GLOBAL.SendRPCToServer(GLOBAL.RPC.DoWidgetButtonAction,
                               GLOBAL.ACTIONS.COOK.code, panela, GLOBAL.ACTIONS.COOK.mod_name)
    end)
    E._panela.cozinhando = agora
    log("panela: COZINHAR", prato)
    return false
end

-- ------------------------------------------------------ mochila e bau
--
-- A mochila do WX-78 tem 15 espacos e enche rapido -- num teste, de comida
-- podre. Tres verbos resolvem isso, com os RPCs lidos em networkclientrpc.lua:
--
--   drop  RPC.DropItemFromInvTile(item, single)        single=false: a pilha
--   store RPC.MoveInvItemFromAllOfSlot(slot, bau)      o bau aceita pilha
--   take  RPC.MoveItemFromAllOfSlot(slot, bau, nil)    nil = pra mochila
--
-- store e take exigem o bau ABERTO por quem pede (container:IsOpenedBy nos
-- dois handlers). Abrir e a acao do botao de acao (RUMMAGE), via E.act_on.

-- Bau: container que e estrutura e nao e panela.
local function achar_bau(raio)
    local p = GLOBAL.ThePlayer
    local x, y, z = p.Transform:GetWorldPosition()
    for _, e in GLOBAL.ipairs(TheSim:FindEntities(x, y, z, raio or 30,
                                                  { "_container", "structure" },
                                                  { "stewer", "burnt", "FX", "INLIMBO" })) do
        return e
    end
    return nil
end

local function abrir(bau, rotulo)
    local p = GLOBAL.ThePlayer
    local d = dist_to(bau)
    if d ~= nil and d > 2.5 then
        local x, _, z = bau.Transform:GetWorldPosition()
        E.move_to(x, z)
        return false
    end
    local c = bau.replica ~= nil and bau.replica.container or nil
    if c == nil then return false end
    local aberto = false
    GLOBAL.pcall(function() aberto = c:IsOpenedBy(p) end)
    if aberto then return true end
    local agora = AISURVIVOR.simnow()
    if (agora - (E._abrir_em or -100)) > 1.6 then
        E._abrir_em = agora
        GLOBAL.pcall(function() if p.components.locomotor ~= nil then p.components.locomotor:Stop() end end)
        E.clicar(bau, { "RUMMAGE" })
        log(rotulo, "- abrindo", bau.prefab)
    end
    return false
end

function E.largar(prefab)
    local item = E.find_inventory(prefab)
    if item == nil then
        recusar("drop " .. GLOBAL.tostring(prefab), "nao tenho isso na mochila")
        return true
    end
    GLOBAL.pcall(function() GLOBAL.SendRPCToServer(GLOBAL.RPC.DropItemFromInvTile, item, false) end)
    log("largando", prefab)
    return true
end

function E.guardar(prefab)
    local bau = achar_bau()
    if bau == nil then
        recusar("store " .. GLOBAL.tostring(prefab),
                "nao ha bau por perto; construa um (treasurechest: 3 boards, SCIENCE1)")
        return true
    end
    local slot = nil
    do
        local inv = GLOBAL.ThePlayer.replica.inventory
        local ok, itens = GLOBAL.pcall(function() return inv:GetItems() end)
        if ok and itens ~= nil then
            for s, it in GLOBAL.pairs(itens) do
                if it ~= nil and it.prefab == prefab then slot = s break end
            end
        end
    end
    if slot == nil then
        -- Ja saiu da mochila (o RPC anterior pegou): concluido.
        if E._guardando == prefab then
            log("guardado:", prefab, "em", bau.prefab)
            E._guardando = nil
            return true
        end
        recusar("store " .. GLOBAL.tostring(prefab), "nao tenho isso na mochila")
        return true
    end
    if not abrir(bau, "store " .. prefab) then return false end
    local agora = AISURVIVOR.simnow()
    if (agora - (E._mover_em or -100)) < 0.8 then return false end
    E._mover_em = agora
    E._guardando = prefab
    GLOBAL.pcall(function() GLOBAL.SendRPCToServer(GLOBAL.RPC.MoveInvItemFromAllOfSlot, slot, bau) end)
    log("bau <-", prefab, "(slot " .. slot .. ")")
    return false
end

function E.pegar(prefab)
    local bau = achar_bau()
    if bau == nil then
        recusar("take " .. GLOBAL.tostring(prefab), "nao ha bau por perto")
        return true
    end
    if not abrir(bau, "take " .. GLOBAL.tostring(prefab)) then return false end
    local c = bau.replica.container
    local slot = nil
    local ok, itens = GLOBAL.pcall(function() return c:GetItems() end)
    if ok and itens ~= nil then
        for s, it in GLOBAL.pairs(itens) do
            if it ~= nil and it.prefab == prefab then slot = s break end
        end
    end
    if slot == nil then
        if E._pegando == prefab then
            log("peguei:", prefab, "do", bau.prefab)
            E._pegando = nil
            return true
        end
        recusar("take " .. GLOBAL.tostring(prefab), "isso nao esta no " .. bau.prefab)
        return true
    end
    local agora = AISURVIVOR.simnow()
    if (agora - (E._mover_em or -100)) < 0.8 then return false end
    E._mover_em = agora
    E._pegando = prefab
    GLOBAL.pcall(function() GLOBAL.SendRPCToServer(GLOBAL.RPC.MoveItemFromAllOfSlot, slot, bau, nil) end)
    log("bau ->", prefab, "(slot " .. slot .. ")")
    return false
end

-- ------------------------------------------------------ comida que volta
--
-- Varal (meatrack): carne seca dura muito mais e cura. A acao DRY e um item
-- com a tag "dryable" num varal com a tag "candry" (components/dryer.lua:5,
-- "candry" quando vazio; "drying" secando; "dried" pronto). Colher o que
-- secou e o botao de acao, que ja cobre "dried" em gather.
function E.secar(prefab)
    local item = E.find_inventory(prefab)
    if item == nil then
        recusar("dry " .. GLOBAL.tostring(prefab), "nao tenho isso na mochila")
        return true
    end
    if not item:HasTag("dryable") then
        recusar("dry " .. prefab, "isto nao seca no varal (so carne e peixe)")
        return true
    end
    local p = GLOBAL.ThePlayer
    local px, py, pz = p.Transform:GetWorldPosition()
    local varal = TheSim:FindEntities(px, py, pz, 30, { "candry" })[1]
    if varal == nil then
        recusar("dry " .. prefab, "nenhum varal vazio por perto; construa um meatrack (SCIENCE1)")
        return true
    end
    local d = dist_to(varal)
    if d ~= nil and d > WORK_RANGE then
        local vx, _, vz = varal.Transform:GetWorldPosition()
        E.move_to(vx, vz)
        return false
    end
    GLOBAL.pcall(function() if p.components.locomotor ~= nil then p.components.locomotor:Stop() end end)
    local _, motivo = E.use_item_on(item, varal, { "DRY" })
    return motivo ~= "ocupado"
end

-- Plantar: pinhao vira arvore (lenha que volta), arbusto desenterrado vira
-- moita perto de casa.
--
-- RPC.ControllerActionButtonDeploy(item, x, z, rot, isreleased, platform,
-- platform_relative) -- platform_relative e checkbool OBRIGATORIO, a mesma
-- armadilha do MakeRecipeAtPoint. O ponto e validado antes por
-- inventoryitem:CanDeploy, que o cliente responde sozinho
-- (inventoryitem_replica.lua:327), em vez de mandar e torcer.
--
-- O centro vem do intent (x, z): o bridge manda a posicao da base. Sem ela,
-- planta ao redor do proprio bot.
function E.plantar(prefab, cx, cz)
    local item = E.find_inventory(prefab)
    if item == nil then
        recusar("plant " .. GLOBAL.tostring(prefab), "nao tenho isso na mochila")
        return true
    end
    local p = GLOBAL.ThePlayer
    local ii = item.replica ~= nil and item.replica.inventoryitem or nil
    local okd, pode = GLOBAL.pcall(function() return ii:IsDeployable(p) end)
    if not (okd and pode) then
        recusar("plant " .. prefab, "isto nao se planta")
        return true
    end
    local px, _, pz = p.Transform:GetWorldPosition()
    if GLOBAL.type(cx) ~= "number" or (cx == 0 and cz == 0) then cx, cz = px, pz end

    local alvo_x, alvo_z = nil, nil
    for raio = 2, 10, 2 do
        for k = 0, 7 do
            local ang = k * GLOBAL.math.pi / 4
            local x, z = cx + raio * GLOBAL.math.cos(ang), cz + raio * GLOBAL.math.sin(ang)
            local ok, valido = GLOBAL.pcall(function()
                return ii:CanDeploy(GLOBAL.Vector3(x, 0, z), nil, p, 0)
            end)
            if ok and valido then alvo_x, alvo_z = x, z break end
        end
        if alvo_x ~= nil then break end
    end
    if alvo_x == nil then
        recusar("plant " .. prefab, "nenhum lugar valido pra plantar por perto")
        return true
    end

    local d = GLOBAL.math.sqrt((alvo_x - px) ^ 2 + (alvo_z - pz) ^ 2)
    if d > 3 then
        E.move_to(alvo_x, alvo_z)
        return false
    end
    GLOBAL.pcall(function() if p.components.locomotor ~= nil then p.components.locomotor:Stop() end end)
    GLOBAL.pcall(function()
        GLOBAL.SendRPCToServer(GLOBAL.RPC.ControllerActionButtonDeploy,
                               item, alvo_x, alvo_z, nil, nil, nil, false)
    end)
    log("plantando", prefab, "em", GLOBAL.math.floor(alvo_x) .. "," .. GLOBAL.math.floor(alvo_z))
    return true
end

-- Acender fogo em qualquer coisa que queima: arvore, grama, arbusto,
-- fogueira com lenha. E a acao LIGHT do jogo: item com o componente
-- "lighter" (tocha) num alvo com a tag "canlight" (burnable.lua:8). Fogo
-- aquece -- e espalha, e o que queima vira cinza.
local function acendedor()
    local p = GLOBAL.ThePlayer
    local inv = p.replica ~= nil and p.replica.inventory or nil
    if inv == nil then return nil end
    local ok, itens = GLOBAL.pcall(function() return inv:GetItems() end)
    if ok and itens ~= nil then
        for _, it in GLOBAL.pairs(itens) do
            if it ~= nil and it.HasActionComponent ~= nil and it:HasActionComponent("lighter") then
                return it
            end
        end
    end
    local okh, mao = GLOBAL.pcall(function() return inv:GetEquippedItem(GLOBAL.EQUIPSLOTS.HANDS) end)
    if okh and mao ~= nil and mao.HasActionComponent ~= nil and mao:HasActionComponent("lighter") then
        return mao
    end
    return nil
end

function E.acender(prefab)
    local tocha = acendedor()
    if tocha == nil then
        recusar("light " .. GLOBAL.tostring(prefab),
                "nao tenho com que acender; faca uma torch (cutgrass 2 + twigs 2)")
        return true
    end
    local p = GLOBAL.ThePlayer
    local px, py, pz = p.Transform:GetWorldPosition()
    local alvo = nil
    for _, e in GLOBAL.ipairs(TheSim:FindEntities(px, py, pz, 20, { "canlight" }, { "INLIMBO", "fire" })) do
        if e.prefab == prefab then alvo = e break end
    end
    if alvo == nil then
        recusar("light " .. GLOBAL.tostring(prefab), "nada com esse nome que pegue fogo por perto")
        return true
    end
    local d = dist_to(alvo)
    if d ~= nil and d > WORK_RANGE then
        local ax, _, az = alvo.Transform:GetWorldPosition()
        E.move_to(ax, az)
        return false
    end
    GLOBAL.pcall(function() if p.components.locomotor ~= nil then p.components.locomotor:Stop() end end)
    local _, motivo = E.use_item_on(tocha, alvo, { "LIGHT" })
    return motivo ~= "ocupado"
end

function E.apply(intent)
    E.current = intent
    E.target_ent = nil                   -- intent novo, alvo novo
    E.no_action_since = 0
    E.best_dist = nil
    E.progresso_em = nil
    E.chase_since = nil
    E.acted = false
    E.started_at = AISURVIVOR.simnow()   -- idade do intent em tempo de jogo
    if intent.say ~= nil and intent.say ~= "" then E.say(intent.say) end
    E.tick()
end

function E.tick()
    local intent = E.current
    local player = GLOBAL.ThePlayer
    if intent == nil or player == nil or player.Transform == nil then return end

    local a = intent.action

    if a == "follow" then
        local l = AISURVIVOR.perception.leader(player, AISURVIVOR.cfg.leader_name)
        if l == nil then
            E.current = nil
        elseif l.dist > 4 then
            E.move_to(l.x, l.z)
        end

    elseif a == "goto" then
        -- O x/z do planner e um palpite: ele le coordenadas do snapshot e as
        -- repete, as vezes devolvendo a propria posicao do bot. Quando o alvo
        -- e um prefab que esta por perto, a posicao real dele vale mais.
        local x, z = intent.x, intent.z
        if intent.target ~= nil and intent.target ~= "" then
            if E.target_ent == nil or not E.target_ent:IsValid() then
                E.target_ent = E.find(intent.target)
            end
            if E.target_ent ~= nil then
                local ex, _, ez = E.target_ent.Transform:GetWorldPosition()
                x, z = ex, ez
            end
        end

        if GLOBAL.type(x) ~= "number" or GLOBAL.type(z) ~= "number" then
            log("goto sem destino valido:", intent.target or "?", "- descartando")
            E.current = nil
            return
        end

        -- Sem este teste o goto nunca terminava: o bot chegava (ou ja estava
        -- no lugar) e o intent seguia ativo ate o descarte por idade, 45 s
        -- depois, com o planner travado nesse tempo. Aconteceu 2x na sessao
        -- de teste, com "goto firepit" partindo de dentro da base.
        local px, _, pz = player.Transform:GetWorldPosition()
        local d = math.sqrt((x - px) ^ 2 + (z - pz) ^ 2)
        local agora_goto = AISURVIVOR.simnow()
        if d <= ARRIVE_RANGE then
            log("cheguei em", intent.target or "destino", "- intent concluido")
            E.current = nil
        else
            registrar_progresso(d, agora_goto)
            -- Destino inalcancavel trava igual ao alvo de coleta: o planner
            -- manda coordenada do outro lado da agua e o bot andaria contra a
            -- margem ate o intent morrer de velhice.
            if travou_sem_chegar(agora_goto) then
                log("destino travado a", GLOBAL.math.floor(d * 10) / 10, "- desistindo")
                recusar("goto " .. (intent.target or "destino"),
                        "nao da pra chegar ai: andei " .. SEM_PROGRESSO
                        .. "s e a distancia ficou em " .. GLOBAL.math.floor(d * 10) / 10)
                E.current = nil
                E.best_dist = nil
                E.progresso_em = nil
                return
            end
            E.move_to(x, z)
        end

    elseif a == "gather" or a == "chop" or a == "mine" then
        work_on(intent.target)

    elseif a == "attack" then
        -- Alvo travado, igual ao trabalho: presa foge, e refazer o find a cada
        -- tick faz o bot trocar de coelho no meio da perseguicao.
        if E.target_ent == nil or not E.target_ent:IsValid()
           or E.target_ent.prefab ~= intent.target then
            E.target_ent = E.find(intent.target)
            if E.target_ent == nil then
                log("nao achei", GLOBAL.tostring(intent.target), "pra atacar")
                E.current = nil
                return
            end
            E.best_dist = nil
            E.chase_since = nil
        end

        local ent = E.target_ent

        -- Alvo morto: objetivo cumprido. O cadaver vira item no chao, e pegar
        -- isso e decisao do planner, nao continuacao deste intent.
        local morto = false
        local okm, v = GLOBAL.pcall(function()
            local h = ent.replica ~= nil and ent.replica.health or nil
            return h ~= nil and h:IsDead()
        end)
        if okm and v then morto = true end
        if morto then
            log(intent.target, "morreu - intent concluido")
            E.target_ent = nil
            E.current = nil
            return
        end

        local d = dist_to(ent)
        if d == nil then
            E.target_ent = nil
            return
        end

        -- Alcance real da arma equipada, nao um numero chutado: com estilingue
        -- da pra atirar de longe, no soco precisa colar.
        local alcance = 3
        local okr, r = GLOBAL.pcall(function()
            local c = player.replica ~= nil and player.replica.combat or nil
            return c ~= nil and c:GetAttackRangeWithWeapon() or nil
        end)
        if okr and GLOBAL.type(r) == "number" and r > 0 then alcance = r end

        local now2 = AISURVIVOR.simnow()
        local verbose2 = (now2 - E.last_work_log) >= 2
        if verbose2 then E.last_work_log = now2 end

        if d > alcance then
            -- Presa realmente foge, entao aqui a folga e maior -- mas ainda
            -- proporcional, senao cacar algo a 20 unidades e impossivel.
            local folga = GIVE_UP_GAIN * 2 + (E.best_dist or d) * 0.5
            if E.best_dist ~= nil and d > (E.best_dist + folga)
               and (now2 - (E.chase_since or now2)) > CHASE_MIN then
                log(intent.target, "fugiu demais (", GLOBAL.math.floor(E.best_dist * 10) / 10,
                    "->", GLOBAL.math.floor(d * 10) / 10, ") - desistindo")
                E.target_ent = nil
                E.current = nil
                return
            end
            if E.best_dist == nil or d < E.best_dist then E.best_dist = d end
            if E.chase_since == nil then E.chase_since = now2 end
            local ex, _, ez = ent.Transform:GetWorldPosition()
            E.move_to(ex, ez)
            if verbose2 then
                log(intent.target, "a", GLOBAL.math.floor(d * 10) / 10,
                    "- perseguindo (alcance", GLOBAL.math.floor(alcance * 10) / 10 .. ")")
            end
        else
            E.attack(ent)
            if verbose2 then
                log(intent.target, "a", GLOBAL.math.floor(d * 10) / 10, "- atacando")
            end
        end

    elseif a == "inspect" then
        -- Examinar e a acao mais barata de aprendizado: nao muda o mundo, mas
        -- faz o personagem comentar, e o comentario volta pro planner pelo
        -- campo falas. E assim que ele descobre o que um chip ou um bicho e,
        -- em vez de receber a resposta escrita no prompt.
        E.inspect(intent.target)
        E.current = nil

    elseif a == "build" then
        -- Nao limpa o intent na primeira passada: estrutura precisa de dois
        -- ticks (reservar material, depois assentar).
        if E.build(intent.target) then E.current = nil end

    elseif a == "eat" then
        E.use_item(E.find_inventory(intent.target), "EAT", intent.target)
        E.current = nil

    elseif a == "equip" then
        E.use_item(E.find_inventory(intent.target), "EQUIP", intent.target)
        E.current = nil

    elseif a == "light" then
        if E.acender(intent.target) then E.current = nil end

    elseif a == "dry" then
        if E.secar(intent.target) then E.current = nil end

    elseif a == "plant" then
        if E.plantar(intent.target, intent.x, intent.z) then E.current = nil end

    elseif a == "heal" then
        -- Curar com item (healingsalve, spidergland, honey...): a acao HEAL do
        -- jogo, no proprio personagem -- o mesmo caminho do EAT.
        E.use_item(E.find_inventory(intent.target), "HEAL", intent.target)
        E.current = nil

    elseif a == "drop" then
        E.largar(intent.target)
        E.current = nil

    elseif a == "store" then
        if E.guardar(intent.target) then E.current = nil end

    elseif a == "take" then
        if E.pegar(intent.target) then E.current = nil end

    elseif a == "cookpot" then
        if E.panela(intent.target) then E.current = nil end

    elseif a == "cook" then
        if E.cozinhar(intent.target) then E.current = nil end

    elseif a == "fuel" then
        -- Igual ao build: nao termina na primeira passada, porque pode ser
        -- preciso caminhar ate a fogueira antes de poder abastecer.
        if E.abastecer(intent.target) then E.current = nil end

    else -- idle, say, ou acao desconhecida
        E.current = nil
    end
end


-- Recarregar o modulo com o personagem preso e o caso mais comum de todos:
-- foi um bug no executor que o prendeu. Destrava na hora, antes do primeiro
-- tick do codigo novo.
--
-- Sao DOIS travamentos diferentes, e so checar um deixava o outro passar:
-- o stategraph preso em "doing" (predicao sem confirmacao) e o lock do
-- inventario (_busy), que prende EAT e EQUIP sem mexer no stategraph.
if GLOBAL.ThePlayer ~= nil then
    local preso_acao = esta_travado()
    local preso_inv = false
    local p0 = GLOBAL.ThePlayer
    local inv0 = p0.replica ~= nil and p0.replica.inventory or nil
    if inv0 ~= nil and inv0.classified ~= nil and inv0.classified._busy then
        preso_inv = true
    end
    if preso_acao or preso_inv then
        E.unstick("hot-reload com o personagem preso ("
                  .. (preso_acao and "acao" or "")
                  .. ((preso_acao and preso_inv) and "+" or "")
                  .. (preso_inv and "inventario" or "") .. ")")
    end
end
