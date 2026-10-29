#!/usr/bin/env bash
# Controle do mundo de laboratorio do AI Survivor.
#
# O laboratorio usa as MESMAS portas do Cluster_1 (10999 / 27018 / 8768 /
# 10995), porque o firewall da rede libera so aquelas. Isso significa que os
# dois NAO rodam ao mesmo tempo: 'start' salva e para o Cluster_1 antes de
# subir o laboratorio, e 'stop' religa o Cluster_1.
#
# O mundo do laboratorio nasce sem noite, sem inimigos e sem bosses -- mas COM
# dano de frio e calor, que sao o gatilho de "se aquecer"/"se resfriar" que
# queremos testar.
#
# O console do servidor aceita Lua pelo stdin: mandamos comandos por screen,
# que e o mesmo que digitar na janela do servidor.

set -euo pipefail

HOST=${DST_HOST:?defina DST_HOST=usuario@ip-do-servidor}
LAB=Cluster_Test
LAB_SCREEN=dsttest
PROD=Cluster_1
PORT=10999
BIN_DIR="/home/steam/Steam/steamapps/common/Don't Starve Together Dedicated Server/bin64"
BIN=dontstarve_dedicated_server_nullrenderer_x64
KLEI=/home/steam/.klei/DoNotStarveTogether
LAB_LOG="$KLEI/$LAB/Master/server_log.txt"

# Tudo roda como o usuario steam: o binario e o Steam runtime esperam o HOME
# dele, e e quem ja e dono dos clusters.
#
# O comando vai pelo STDIN de um bash remoto, nao na linha de comando. Duas
# razoes: o shell do servidor e fish, com regras de quote proprias, e o caminho
# do servidor tem um apostrofo ("Don't Starve Together Dedicated Server") que
# quebra qualquer tentativa de aninhar quotes.
as_steam() { ssh -o ConnectTimeout=20 "$HOST" "sudo -n -u steam bash -s" <<< "$1"; }

running() { as_steam "screen -ls || true" 2>/dev/null | grep -q "\.$1	"; }

# Manda uma linha de Lua pro console de um screen.
#
# Nao use 'screen -X stuff "<lua>"': o texto atravessa ssh, sudo e screen, e
# cada camada reinterpreta quote, parentese e acento -- o Lua chega quebrado.
# O par readreg/paste le o comando de um ARQUIVO, sem passar por shell nenhum.
send_lua() {
    local alvo="$1" lua="$2"
    printf '%s\n' "$lua" | ssh -o ConnectTimeout=20 "$HOST" "cat > /tmp/dstlab.lua"
    as_steam "cp /tmp/dstlab.lua /tmp/dstlab_steam.lua
screen -S $alvo -p 0 -X readreg p /tmp/dstlab_steam.lua
screen -S $alvo -p 0 -X paste p"
}

lab_lua() { send_lua "$LAB_SCREEN" "$1"; }

player_lua() {
    # AllPlayers[1] e o bot (unico jogador do laboratorio).
    echo "local p=AllPlayers[1] if p==nil then print('[lab] nenhum jogador conectado') return end $1"
}

start_shard() {
    local cluster="$1" shard="$2" tela="$3"
    as_steam "cd \"$BIN_DIR\" && screen -d -m -S $tela ./$BIN -cluster $cluster -shard $shard"
}

# Espera o shard sinalizar que terminou de carregar.
aguarda_pronto() {
    local log="$1" rotulo="$2" limite=${3:-40}
    for i in $(seq 1 "$limite"); do
        sleep 3
        if as_steam "grep -c 'Sim paused\|Telling Client our new session' '$log' 2>/dev/null || true" | grep -qv '^0$'; then
            echo "  $rotulo pronto em ~$((i * 3))s"
            return 0
        fi
    done
    echo "  $rotulo nao sinalizou em $((limite * 3))s -- confira: $0 log"
    return 1
}

# ---------------------------------------------------------------- producao
prod_stop() {
    local algum=0
    for tela in world caves; do
        if running "$tela"; then
            algum=1
            echo "  salvando e encerrando $PROD/$tela..."
            # c_shutdown() sem argumento SALVA antes de encerrar: ele cai em
            # ShardGameIndex:SaveCurrent(Shutdown, true). Lido do fonte, em
            # scripts/consolecommands.lua.
            send_lua "$tela" "c_save()" || true
            sleep 3
            send_lua "$tela" "c_shutdown()" || true
        fi
    done
    [ "$algum" = 0 ] && { echo "  $PROD nao estava rodando"; return 0; }

    for i in $(seq 1 20); do
        sleep 2
        running world || running caves || { echo "  $PROD encerrado em ~$((i * 2))s"; return 0; }
    done
    echo "  $PROD nao encerrou sozinho; forcando o screen"
    as_steam "screen -S world -X quit 2>/dev/null || true
screen -S caves -X quit 2>/dev/null || true"
}

prod_start() {
    if running world; then echo "  $PROD ja esta rodando"; return 0; fi
    echo "  subindo $PROD/Master..."
    start_shard "$PROD" Master world
    aguarda_pronto "$KLEI/$PROD/Master/server_log.txt" "Master" || true
    echo "  subindo $PROD/Caves..."
    start_shard "$PROD" Caves caves
    echo "  $PROD de volta no ar."
}

case "${1:-help}" in

start)
    if running "$LAB_SCREEN"; then
        echo "o laboratorio ja esta rodando. use: $0 status"
        exit 0
    fi
    echo "O laboratorio usa a porta $PORT, a mesma do $PROD: os dois nao cabem juntos."
    echo "1/2 parando o $PROD (com save)..."
    prod_stop
    echo "2/2 subindo o laboratorio..."
    start_shard "$LAB" Master "$LAB_SCREEN"
    aguarda_pronto "$LAB_LOG" "laboratorio" || true
    "$0" status
    ;;

stop)
    echo "1/2 parando o laboratorio..."
    if running "$LAB_SCREEN"; then
        lab_lua "c_shutdown()" || true
        sleep 6
        as_steam "screen -S $LAB_SCREEN -X quit 2>/dev/null || true"
    else
        echo "  nao estava rodando"
    fi
    echo "2/2 religando o $PROD..."
    prod_start
    ;;

# Para quando quiser trocar sem passar pelo outro lado.
prod-start) prod_start ;;
prod-stop)  prod_stop  ;;

status)
    echo "=== screens ==="
    as_steam "screen -ls || true" 2>&1 | grep -E "dsttest|world|caves" || echo "(nenhum servidor DST rodando)"
    echo "=== porta $PORT ==="
    ssh -o ConnectTimeout=20 "$HOST" "ss -lunH | grep ':$PORT ' || echo 'fechada'"
    echo "=== quem esta no ar ==="
    if running "$LAB_SCREEN"; then echo "LABORATORIO (sem perigos)"; fi
    if running world; then echo "$PROD (mundo de verdade)"; fi
    echo "=== ultimas linhas do log do laboratorio ==="
    as_steam "tail -8 '$LAB_LOG' 2>/dev/null || echo '(sem log ainda)'"
    ;;

log) as_steam "tail -${2:-40} '$LAB_LOG'" ;;

cmd)
    lab_lua "${2:?uso: $0 cmd '<lua>'}"
    echo "enviado."
    ;;

# ---------------------------------------------------------------- cenarios
cenario)
    # Monta um cenario isolado em volta do bot: limpa tudo que distrai num
    # raio grande e spawna so o que se quer testar.
    #
    # Existe porque o bot e NOMADE: ele colhe, anda, colhe de novo. Um cenario
    # montado num ponto fixo fica 70 unidades atras em um minuto, e o teste
    # mede outra coisa. Aqui o cenario nasce onde ele esta, e o resto do mapa
    # proximo fica vazio -- a acao que se quer testar passa a ser a unica
    # escolha razoavel pro planner.
    P=${2:?uso: $0 cenario <prefab> [quantos] [raio-limpo]}
    N=${3:-4}
    RAIO=${4:-40}
    lab_lua "$(player_lua "local x,y,z=p.Transform:GetWorldPosition() local n=0 for k,v in pairs(Ents) do if v.prefab~=nil and v.Transform~=nil and v~=p then local vx,vy,vz=v.Transform:GetWorldPosition() if math.sqrt((vx-x)^2+(vz-z)^2)<$RAIO then local pf=v.prefab if pf=='sapling' or pf=='grass' or pf=='flower' or pf=='carrot_planted' or pf=='seeds' or pf=='twigs' or pf=='cutgrass' or pf:find('berrybush') or pf:find('rock') or pf:find('evergreen') or pf:find('tree') or pf=='flint' or pf=='rabbit' or pf=='butterfly' or pf=='crow' or pf=='robin' or pf=='robin_winter' or pf=='puffin' or pf=='mole' or pf=='perd' or pf=='grassgekko' then v:Remove() n=n+1 end end end end print('[lab] limpei '..n..' entidades num raio de $RAIO') local feitos=0 for i=1,$N do local e=SpawnPrefab('$P') if e~=nil then local ang=i*(2*math.pi/$N) e.Transform:SetPosition(x+math.cos(ang)*7,0,z+math.sin(ang)*7) if e.components.growable~=nil then e.components.growable:SetStage(3) end feitos=feitos+1 end end print('[lab] cenario: '..feitos..' x $P a 7 do bot, resto limpo')")"
    echo "cenario montado: $N x $P a 7 do bot, raio de $RAIO limpo."
    ;;

spawn)
    # Spawna perto do bot. c_spawn sozinho usa a posicao do cursor do console,
    # que nao existe num servidor dedicado: por isso posicionamos na mao.
    P=${2:?uso: $0 spawn <prefab> [quantos]}; N=${3:-1}
    lab_lua "$(player_lua "local x,y,z=p.Transform:GetWorldPosition() for i=1,$N do local e=SpawnPrefab('$P') if e~=nil then e.Transform:SetPosition(x+math.random(-5,5),0,z+math.random(-5,5)) end end print('[lab] spawnei $N x $P')")"
    echo "spawnei $N x $P perto do bot."
    ;;

give)
    P=${2:?uso: $0 give <prefab> [quantos]}; N=${3:-1}
    lab_lua "$(player_lua "for i=1,$N do local e=SpawnPrefab('$P') if e~=nil then p.components.inventory:GiveItem(e) end end print('[lab] dei $N x $P')")"
    echo "dei $N x $P pro bot."
    ;;

fome)
    V=${2:?uso: $0 fome <0-100>}
    lab_lua "$(player_lua "p.components.hunger:SetPercent($V/100) print('[lab] fome -> $V')")"
    echo "fome do bot -> $V"
    ;;

vida)
    V=${2:?uso: $0 vida <0-100>}
    lab_lua "$(player_lua "p.components.health:SetPercent($V/100) print('[lab] vida -> $V')")"
    echo "vida do bot -> $V"
    ;;

sanidade)
    V=${2:?uso: $0 sanidade <0-100>}
    lab_lua "$(player_lua "p.components.sanity:SetPercent($V/100) print('[lab] sanidade -> $V')")"
    echo "sanidade do bot -> $V"
    ;;

temp)
    # Empurra a temperatura do corpo direto, sem esperar a estacao.
    # Abaixo de 0 o bot comeca a congelar; acima de 70, a superaquecer.
    V=${2:?uso: $0 temp <graus, ex: -5 ou 75>}
    lab_lua "$(player_lua "p.components.temperature:SetTemperature($V) print('[lab] temperatura -> $V')")"
    echo "temperatura do bot -> $V graus"
    ;;

estacao)
    S=${2:?uso: $0 estacao <autumn|winter|spring|summer>}
    lab_lua "TheWorld:PushEvent('ms_setseason','$S') print('[lab] estacao -> $S')"
    echo "estacao -> $S"
    ;;

escola)
    # Mundo de aula: outono que nunca acaba, so dia, sem caes de caca.
    # Outono e a unica estacao com duracao > 0 e ja e a atual: seasons.lua
    # entra em MODES.always e nunca avanca. Os segmentos valem pra todas as
    # estacoes (OnSetSeasonClockSegs usa o primeiro como padrao).
    lab_lua "TheWorld:PushEvent('ms_setseason','autumn') for _,s in ipairs({'winter','spring','summer'}) do TheWorld:PushEvent('ms_setseasonlength',{season=s,length=0}) end TheWorld:PushEvent('ms_setseasonlength',{season='autumn',length=20}) TheWorld:PushEvent('ms_setseasonclocksegs',{autumn={day=16,dusk=0,night=0}}) TheWorld:PushEvent('ms_setphase','day') if TheWorld.components.hounded~=nil then TheWorld.components.hounded:SpawnModeNever() end print('[lab] escola: outono fixo, so dia, sem caes', TheWorld.state.season, TheWorld.state.phase)"
    echo "escola: outono fixo, so dia, sem caes de caca"
    ;;
diaseguinte)
    lab_lua "TheWorld:PushEvent('ms_nextcycle') print('[lab] pulei um dia')"
    echo "pulei um dia."
    ;;

fogueira)
    # Uma firepit spawnada nasce com InitializeFuelLevel(0): existe, mas esta
    # APAGADA e nao aquece nada. Isso custou um teste inteiro -- o bot andou
    # 40 unidades ate ela e continuou congelando.
    D=${2:-8}
    lab_lua "$(player_lua "local x,y,z=p.Transform:GetWorldPosition() local f=SpawnPrefab('firepit') if f==nil then print('[lab] nao consegui criar a fogueira') return end f.Transform:SetPosition(x+$D,0,z) local fu=f.components.fueled if fu~=nil then fu:InitializeFuelLevel(fu.maxfuel or 300) end print('[lab] fogueira ACESA a $D do bot, combustivel '..tostring(fu~=nil and fu.currentfuel or '?'))")"
    echo "fogueira acesa a $D do bot."
    ;;

guardiao)
    # Mantem o personagem vivo durante os testes SEM usar invencibilidade.
    #
    # A referencia da task vive em TheWorld._lab_guard, nao numa global: o DST
    # carrega strict.lua, que recusa criar global nova com
    # "variable '_X' is not declared". A versao anterior usava global e falhava
    # TODA vez -- e falhava calada, porque so o print de confirmacao nao saia.
    # Resultado: eu anunciava protecao que nao existia enquanto o personagem
    # passava fome. Confira sempre o print, nao o envio do comando.
    #
    # Nao use SetInvincible pra isso: temperature.lua:318 retorna de OnUpdate
    # quando health:IsInvincible(), ou seja, a temperatura do corpo CONGELA no
    # valor atual. Um teste de frio com god mode ligado mede nada -- o valor
    # fica parado em -10 pra sempre e parece que o reflexo nao funcionou.
    #
    # Em vez disso, uma task no mundo devolve vida quando ela cai da metade.
    # Fome, frio, sanidade e dano seguem funcionando normalmente.
    V=${2:-on}
    case "$V" in
        on|ON|1)
            # Cuida de vida E fome. A fome entrou aqui porque, durante os
            # testes, ela caia sozinha enquanto a atencao estava noutro bug --
            # e quem jogava tinha que parar pra comer na mao. Os dois limites
            # ficam baixos (50% e 35%) pra que fome e dano continuem sendo
            # sentidos pelo bot: o snapshot ainda ve fome caindo, o reflexo
            # ainda dispara, so nao morre.
            lab_lua "if TheWorld._lab_guard~=nil then TheWorld._lab_guard:Cancel() end TheWorld._lab_guard=TheWorld:DoPeriodicTask(2,function() local p=AllPlayers[1] if p==nil or p:HasTag('playerghost') then return end if p.components.health~=nil and p.components.health:GetPercent()<0.5 then p.components.health:SetPercent(1) end if p.components.hunger~=nil and p.components.hunger:GetPercent()<0.35 then p.components.hunger:SetPercent(1) local inv=p.components.inventory if inv~=nil and inv:FindItem(function(i) return i.prefab=='berries' end)==nil then local b=SpawnPrefab('berries') if b~=nil then b.components.stackable:SetStackSize(20) inv:GiveItem(b) end end end end) print('[lab] guardiao LIGADO: vida >=50%, fome >=35%, berries reabastecidas')"
            echo "guardiao ligado: vida e fome garantidas, berries reabastecidas."
            ;;
        off|OFF|0)
            lab_lua "if TheWorld._lab_guard~=nil then TheWorld._lab_guard:Cancel() TheWorld._lab_guard=nil end print('[lab] guardiao DESLIGADO')"
            echo "guardiao desligado."
            ;;
        *) echo "uso: $0 guardiao on|off"; exit 1 ;;
    esac
    ;;

curar)
    lab_lua "$(player_lua "p.components.health:SetPercent(1) p.components.hunger:SetPercent(1) p.components.sanity:SetPercent(1) p.components.temperature:SetTemperature(25) print('[lab] bot restaurado')")"
    echo "bot com vida, fome, sanidade e temperatura normais."
    ;;

onde)
    lab_lua "$(player_lua "local x,y,z=p.Transform:GetWorldPosition() print(string.format('[lab] %s em %.0f,%.0f | vida %.0f fome %.0f san %.0f temp %.0f', tostring(p.name), x, z, p.components.health:GetPercent()*100, p.components.hunger:GetPercent()*100, p.components.sanity:GetPercent()*100, p.components.temperature:GetCurrent()))")"
    sleep 2
    as_steam "grep '\[lab\]' '$LAB_LOG' | tail -3"
    ;;

*)
    cat <<AJUDA
Mundo de laboratorio do AI Survivor.

ATENCAO: o laboratorio usa a porta $PORT, a mesma do $PROD, porque o firewall
da rede libera so essa. Os dois nao rodam juntos.

  $0 start      salva e para o $PROD, sobe o laboratorio
  $0 stop       para o laboratorio, religa o $PROD
  $0 status     quem esta no ar agora
  $0 log [n]

Estado do bot:
  $0 fome 20              fome em 20% (dispara o eat)
  $0 vida 30              vida em 30% (dispara o reflexo de fuga)
  $0 sanidade 20
  $0 temp -5              congelando (testa "se aquecer")
  $0 temp 75              superaquecendo (testa "se resfriar")
  $0 curar                tudo normal de novo
  $0 guardiao on|off      nao deixa morrer, sem congelar a temperatura
  $0 onde                 posicao e status atuais

Mundo:
  $0 cenario evergreen 4  limpa o entorno e deixa so isso (teste isolado)
  $0 spawn rabbit 3       caca sem risco de dano
  $0 spawn spider 2       perigo, quando for de proposito
  $0 give axe
  $0 fogueira [dist]      fogueira ACESA a N unidades (default 8)
  $0 escola               outono fixo, so dia, sem caes (aulas de craft)
  $0 estacao winter       frio de verdade, pela estacao
  $0 diaseguinte
  $0 cmd '<lua>'          qualquer Lua no console do servidor

O cliente conecta no mesmo endereco de sempre (<IP-DO-SERVIDOR>:$PORT), com a
mesma senha do $PROD. O nome na lista e "AI Survivor Lab".
AJUDA
    ;;
esac
