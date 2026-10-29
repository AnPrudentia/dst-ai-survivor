#!/usr/bin/env bash
# Sobe a ponte do Jev com a chave do Vercel AI Gateway, sem expor o valor.
set -euo pipefail
cd "$(dirname "$0")"
set -a; source "$HOME/.config/secrets/vercel.env"; set +a
exec node jev_sidecar.mjs
