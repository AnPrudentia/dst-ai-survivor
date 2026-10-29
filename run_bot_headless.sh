#!/usr/bin/env bash
# Sobe o cliente do bot sem janela nenhuma: Xvfb + OpenGL por software.
#
# O bot precisa da PROPRIA conta Steam. Nao e escolha de design: a Steam nao
# roda o mesmo jogo duas vezes na mesma conta, e o servidor DST nao aceita dois
# jogadores com o mesmo KU id. Nao ha atalho pelo servidor -- ele nunca recebe
# senha nem token reutilizavel de jogador, so um token de sessao ja validado
# pela Klei, que expira.
#
#   ./run_bot_headless.sh login     login interativo, UMA vez, com janela
#   ./run_bot_headless.sh           sobe o bot sem janela
#   ./run_bot_headless.sh ver       mostra a tela do :99 por VNC
#
# Pra VALIDAR o headless sem ter uma segunda conta, da pra usar a sua propria:
#
#   BOT_HOME="$HOME" ./run_bot_headless.sh
#
# Isso reaproveita a credencial que a Steam ja tem em cache, sem copiar nada.
# Exige fechar o DST aberto antes, porque a Steam nao roda o mesmo jogo duas
# vezes na mesma conta. Serve pra provar que Xvfb, mod e auto-connect
# funcionam; nao serve pra testar "follow", que precisa de dois jogadores.
#
# O login precisa de janela por causa do Steam Guard, que pede o codigo do
# celular/email da conta. Depois dele, a credencial fica em cache no BOT_HOME
# e as execucoes seguintes sao headless de verdade.
set -euo pipefail
cd "$(dirname "$0")"
source find_dst.sh

RES="${RES:-854x480x24}"
XDISPLAY="${XDISPLAY:-:99}"
# HOME separado: e o que permite o bot usar OUTRA conta Steam sem derrubar a
# sessao de quem esta jogando nesta maquina. Os 4,1 GB do jogo sao
# compartilhados por symlink, nao duplicados.
BOT_HOME="${BOT_HOME:-$HOME/bot-home}"

MODO="${1:-run}"

preparar_home() {
    # Com BOT_HOME = HOME real nao ha nada a preparar, e mexer nos symlinks da
    # instalacao de verdade seria um otimo jeito de quebrar a sua Steam.
    if [ "$BOT_HOME" = "$HOME" ]; then
        return 0
    fi
    local dstreal
    dstreal=$(find_dst)
    mkdir -p "$BOT_HOME/.local/share/Steam/steamapps/common" "$BOT_HOME/.steam"
    ln -sfn "$BOT_HOME/.local/share/Steam" "$BOT_HOME/.steam/steam"
    ln -sfn "$BOT_HOME/.local/share/Steam" "$BOT_HOME/.steam/root"
    ln -sfn "$dstreal" "$BOT_HOME/.local/share/Steam/steamapps/common/$(basename "$dstreal")"
    cp -n "$HOME/.local/share/Steam/steamapps/appmanifest_322330.acf" \
          "$BOT_HOME/.local/share/Steam/steamapps/" 2>/dev/null || true
    cat > "$BOT_HOME/.local/share/Steam/steamapps/libraryfolders.vdf" <<EOF
"libraryfolders"
{
	"0"
	{
		"path"		"$BOT_HOME/.local/share/Steam"
		"label"		""
		"apps"
		{
			"322330"		"0"
		}
	}
}
EOF
}

garantir_mod_forcado() {
    # Dentro do Xvfb nao ha como habilitar o mod pelo menu Mods. ForceEnableMod
    # resolve, e o proprio comentario do arquivo da Klei diz que e pra isso.
    local dstreal ms
    dstreal=$(find_dst)
    ms="$dstreal/mods/modsettings.lua"
    if [ -f "$ms" ] && ! grep -q '^ForceEnableMod("ai_survivor")' "$ms"; then
        printf '\n-- AI Survivor: o cliente headless nao tem menu pra habilitar mod.\nForceEnableMod("ai_survivor")\n' >> "$ms"
        echo "ForceEnableMod(\"ai_survivor\") adicionado em modsettings.lua"
    fi
}

# O cliente do jogo esta rodando?
#
# Nem `pgrep -f` nem `pgrep -x` servem aqui. Com -f, o padrao casa com a
# propria linha de comando de quem procura, e o script acusa um cliente aberto
# que e ele mesmo (o mesmo laco que ja matou um shell neste projeto, via
# pkill -f). Com -x, o nome do processo e truncado em 15 caracteres pelo
# kernel e "dontstarve_steam_x64" tem 20, entao nunca casa.
#
# O executavel real em /proc/PID/exe nao tem nenhuma das duas fragilidades:
# um shell que menciona o binario no comando tem exe = /bin/bash.
cliente_rodando() {
    local pid alvo
    for pid in $(pgrep -u "$USER" -f dontstarve_steam 2>/dev/null); do
        alvo=$(readlink "/proc/$pid/exe" 2>/dev/null) || continue
        case "$alvo" in
            *dontstarve_steam*) return 0 ;;
        esac
    done
    return 1
}

subir_xvfb() {
    if ! xdpyinfo -display "$XDISPLAY" >/dev/null 2>&1; then
        echo "subindo Xvfb em $XDISPLAY ($RES)"
        Xvfb "$XDISPLAY" -screen 0 "$RES" -nolisten tcp >/dev/null 2>&1 &
        for _ in $(seq 1 50); do
            xdpyinfo -display "$XDISPLAY" >/dev/null 2>&1 && return 0
            sleep 0.2
        done
        echo "Xvfb nao subiu" >&2
        return 1
    fi
}

case "$MODO" in

login)
    preparar_home
    garantir_mod_forcado
    echo "Abrindo a Steam do bot NA SUA TELA (display ${DISPLAY:-:0})."
    echo "Faca login com a conta do bot e marque 'lembrar senha'."
    echo "O Steam Guard vai pedir o codigo do email/celular DAQUELA conta."
    echo
    echo "HOME do bot: $BOT_HOME  (a sua sessao nao e tocada)"
    echo
    HOME="$BOT_HOME" exec steam -no-browser
    ;;

ver)
    command -v x11vnc >/dev/null 2>&1 || {
        echo "x11vnc nao instalado. instale com: pkexec dnf install -y x11vnc" >&2
        exit 1
    }
    echo "VNC em localhost:5900 (sem senha, so local). conecte com um cliente VNC."
    exec x11vnc -display "$XDISPLAY" -localhost -nopw -forever
    ;;

run)
    # Credencial em cache? Sem ela o jogo abre e para na tela de login, dentro
    # de um Xvfb que ninguem ve -- falha silenciosa classica.
    if [ ! -d "$BOT_HOME/.local/share/Steam/config" ]; then
        echo "ERRO: a Steam do bot nunca foi logada neste HOME ($BOT_HOME)." >&2
        echo "Rode primeiro:  $0 login" >&2
        echo "Ou, pra so validar o headless com a sua conta:" >&2
        echo "  BOT_HOME=\"\$HOME\" $0" >&2
        exit 1
    fi

    # Com a mesma conta nao ha como ter dois clientes: a Steam bloqueia o
    # segundo e, mesmo que nao bloqueasse, o servidor recusa dois jogadores
    # com o mesmo KU id. Avisar aqui evita um Xvfb que sobe e nao faz nada.
    if [ "$BOT_HOME" = "$HOME" ] && cliente_rodando; then
        echo "ERRO: ja existe um cliente DST aberto nesta conta." >&2
        echo "Feche o jogo antes, ou use um BOT_HOME com outra conta Steam." >&2
        exit 1
    fi

    preparar_home
    garantir_mod_forcado

    dst=$(find_dst)
    bin="$dst/bin64/dontstarve_steam_x64"
    [ -x "$bin" ] || bin="$dst/bin/dontstarve_steam"
    if [ ! -x "$bin" ]; then
        echo "binario do cliente nao encontrado em $dst" >&2
        exit 1
    fi

    subir_xvfb

    # O runtime vive na instalacao real da Steam, nao no BOT_HOME (que so tem
    # symlinks e credencial).
    HOME_STEAMAPPS="$HOME/.local/share/Steam/steamapps/common"
    [ -d "$HOME_STEAMAPPS" ] || HOME_STEAMAPPS="$HOME/.steam/steam/steamapps/common"

    # Xvfb nao tem backend DRM: dentro dele a GL e sempre llvmpipe. Explicitar
    # evita que o driver tente a Vega e falhe.
    export LIBGL_ALWAYS_SOFTWARE=1
    export SDL_AUDIODRIVER=dummy
    export DISPLAY="$XDISPLAY"
    export HOME="$BOT_HOME"

    if ! pgrep -u "$USER" -x steam >/dev/null 2>&1; then
        echo "subindo a Steam do bot em $XDISPLAY"
        steam -silent -no-browser >/dev/null 2>&1 &
        for _ in $(seq 1 120); do
            pgrep -u "$USER" -x steam >/dev/null 2>&1 && break
            sleep 0.5
        done
    fi

    # O auto-connect vive no mod (scripts/ai/autoconnect.lua) e pega o destino
    # em GET /connect, porque o DST nao tem argumento de linha de comando pra
    # conectar num IP. O bridge so responde se AI_SURVIVOR_AUTOCONNECT=1.
    if ! curl -s --max-time 2 "${AI_SURVIVOR_BRIDGE:-http://127.0.0.1:8777}/connect" \
         | grep -q '"ip": *"' ; then
        echo "AVISO: o bridge nao tem destino de auto-connect."
        echo "       suba o bridge com AI_SURVIVOR_AUTOCONNECT=1, senao o bot"
        echo "       vai ficar parado no menu."
    fi

    echo "iniciando o cliente do bot (llvmpipe, audio dummy, HOME=$BOT_HOME)"
    echo "pra ver a tela:  $0 ver"

    # Lancar pelo SteamLinuxRuntime, nao por `steam -applaunch`.
    #
    # `-applaunch` so manda um comando IPC pro Steam que JA esta rodando, e
    # esse Steam lanca o jogo no ambiente DELE -- inclusive no DISPLAY dele.
    # Resultado medido: a janela abriu no :0, na cara de quem estava usando a
    # maquina, ignorando o Xvfb por completo.
    #
    # O cliente tambem nao roda sozinho: depende do runtime (soldier +
    # pressure-vessel) pra montar as bibliotecas. Entao chamamos a mesma
    # cadeia que o Steam usaria, mas como processo nosso, que respeita o
    # DISPLAY e as variaveis que exportamos aqui.
    steamapps="$HOME_STEAMAPPS"
    soldier="$steamapps/SteamLinuxRuntime_soldier/_v2-entry-point"
    scout="$steamapps/SteamLinuxRuntime/scout-on-soldier-entry-point-v2"

    export SteamAppId=322330
    export SteamGameId=322330

    # O CWD tem que ser data/. O jogo resolve shaders, anim e bundles por
    # caminho relativo: lancado de outro diretorio ele sobe, falha com
    # "Missing Shader 'shaders/font.ksh'" e morre num assert do renderlib.
    # O servidor dedicado roda do mesmo jeito -- o cwd do processo dele e
    # ".../Dedicated Server/data".
    cd "$dst/data"

    if [ -x "$soldier" ] && [ -x "$scout" ]; then
        "$soldier" --verb=waitforexitandrun -- "$scout" -- "$bin" >/dev/null 2>&1 &
    else
        echo "runtime da Steam nao encontrado; tentando o binario direto"
        "$bin" >/dev/null 2>&1 &
    fi

    echo "aguardando o processo do jogo aparecer..."
    for _ in $(seq 1 90); do
        if cliente_rodando; then
            echo "cliente no ar em $XDISPLAY"
            break
        fi
        sleep 1
    done

    if ! cliente_rodando; then
        echo "o cliente nao subiu. veja a tela com: $0 ver" >&2
        exit 1
    fi

    # Fica em primeiro plano enquanto o jogo viver, pra que parar este script
    # seja o jeito natural de acompanhar o bot.
    while cliente_rodando; do sleep 5; done
    echo "cliente encerrou."
    ;;

*)
    echo "uso: $0 [login|run|ver]" >&2
    exit 1
    ;;
esac
