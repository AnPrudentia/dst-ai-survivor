#!/usr/bin/env bash
# Sobe o bridge usando um modelo gratuito do OpenRouter.
# Antes: export OPENROUTER_API_KEY=sk-or-...
set -euo pipefail
cd "$(dirname "$0")"

export AI_SURVIVOR_PROVIDER=openai
# Default no modelo que respondeu no ultimo teste. gemma-4-31b ficou no fim da
# fila: o pool compartilhado dele vive saturado (429 upstream_provider_shared_pool).
export AI_SURVIVOR_MODEL="${AI_SURVIVOR_MODEL:-minimax/minimax-m3.1-flash:free}"
export AI_SURVIVOR_DAILY_LIMIT="${AI_SURVIVOR_DAILY_LIMIT:-950}"

# Convencao do dono: segredos ficam em ~/.config/secrets/*.env com mode 600.
SECRETS="$HOME/.config/secrets/openrouter.env"
if [ -z "${OPENROUTER_API_KEY:-}" ] && [ -f "$SECRETS" ]; then
    set +u
    . "$SECRETS"
    set -u
    export OPENROUTER_API_KEY
fi

if [ -z "${OPENROUTER_API_KEY:-}" ]; then
    echo "OPENROUTER_API_KEY nao encontrada." >&2
    echo "Esperava no ambiente ou em $SECRETS" >&2
    exit 1
fi

echo "modelo: $AI_SURVIVOR_MODEL | cota: $AI_SURVIVOR_DAILY_LIMIT/dia"
exec .venv/bin/uvicorn server:app --host 0.0.0.0 --port 8777
