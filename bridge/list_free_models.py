#!/usr/bin/env python3
"""Lista os modelos gratuitos do OpenRouter agora.

Modelos :free entram e saem do catalogo sem aviso, entao rode isto antes de
fixar um AI_SURVIVOR_MODEL. A coluna structured diz se o modelo aceita
response_format/json_schema: sem isso o bridge cai pro JSON por prompt,
que funciona mas erra mais.

Uso: python3 list_free_models.py
"""

import json
import urllib.request

URL = "https://openrouter.ai/api/v1/models"


def main():
    with urllib.request.urlopen(URL, timeout=30) as r:
        models = json.load(r)["data"]

    free = [
        m for m in models
        if float(m["pricing"].get("prompt", 1)) == 0
        and float(m["pricing"].get("completion", 1)) == 0
        and m["id"].endswith(":free")
    ]
    free.sort(key=lambda m: (not _structured(m), -(m.get("context_length") or 0)))

    print(f"{len(free)} modelos gratuitos de {len(models)} no catalogo\n")
    print(f"{'modelo':<52} {'ctx':>9}  structured")
    print("-" * 78)
    for m in free:
        print(f"{m['id']:<52} {m.get('context_length') or 0:>9}  {'sim' if _structured(m) else 'nao'}")
    print("\nPrefira um com structured=sim.")
    print("Limites free hoje: 20 req/min, 50 req/dia (1000/dia se ja comprou US$ 10).")


def _structured(m):
    sup = m.get("supported_parameters") or []
    return "response_format" in sup or "structured_outputs" in sup


if __name__ == "__main__":
    main()
