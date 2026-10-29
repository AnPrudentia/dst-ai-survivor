# Localiza a instalacao do Don't Starve Together.
# Uso: source find_dst.sh && find_dst   -> ecoa o caminho, ou falha.
GAME="Don't Starve Together"

find_dst() {
    local candidates=(
        "$HOME/.steam/steam/steamapps/common/$GAME"
        "$HOME/.local/share/Steam/steamapps/common/$GAME"
        "$HOME/.var/app/com.valvesoftware.Steam/.local/share/Steam/steamapps/common/$GAME"
    )

    # Bibliotecas extras declaradas pela propria Steam.
    local vdf
    for vdf in "$HOME/.steam/steam/steamapps/libraryfolders.vdf" \
               "$HOME/.local/share/Steam/steamapps/libraryfolders.vdf"; do
        [ -f "$vdf" ] || continue
        local path
        while read -r path; do
            candidates+=("$path/steamapps/common/$GAME")
        done < <(grep -oP '"path"\s*"\K[^"]+' "$vdf" 2>/dev/null || true)
    done

    local c
    for c in "${candidates[@]}"; do
        if [ -d "$c" ]; then echo "$c"; return 0; fi
    done

    echo "DST nao encontrado. Instale pela Steam primeiro." >&2
    echo "Procurei em:" >&2
    printf '  %s\n' "${candidates[@]}" >&2
    return 1
}
