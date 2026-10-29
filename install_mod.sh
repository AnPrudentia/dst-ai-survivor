#!/usr/bin/env bash
# Copia o mod ai_survivor para a pasta de mods do DST.
# Rode depois de instalar o Don't Starve Together pela Steam.
set -euo pipefail
cd "$(dirname "$0")"
source find_dst.sh

dst=$(find_dst)
target="$dst/mods/ai_survivor"
mkdir -p "$dst/mods"
rm -rf "$target"
cp -r mod/ai_survivor "$target"

echo "mod instalado em:"
echo "  $target"
echo
echo "Agora:"
echo "  1. Abra o DST, menu Mods, habilite 'AI Survivor'"
echo "  2. Suba o bridge:  OPENROUTER_API_KEY=sk-or-... ./bridge/run_openrouter.sh"
echo "  3. Conecte em <IP-DO-SERVIDOR> (Cluster_1)"
