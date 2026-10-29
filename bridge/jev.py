"""Cerebro por escolha: o Jev escolhe entre acoes LEGAIS, montadas aqui.

O LLM de texto recebia o snapshot e inventava um intent; metade das falhas do
diario era acao que nao existia ali ("gather" de algo fora do raio, "build" de
receita sem material, "follow" sem lider). O Jev (TypeSafe AI) funciona ao
contrario: recebe o estado e uma lista FECHADA de opcoes, cada uma com nome e
descricao, e devolve qual escolher e o peso de cada uma. Opcao inventada vira
impossivel -- ele so escolhe entre o que o jogo permite agora.

As opcoes saem do mesmo snapshot que o planner ja recebe:
  - o que o plano B faria (a regra de seguranca, sempre presente);
  - o proximo passo da fila, se houver;
  - comer/cozinhar o que esta na mochila, com os numeros da enciclopedia;
  - fabricar o que da pra fabricar agora (craft.pode);
  - colher, cortar, minerar o que esta pronto no raio, dizendo o que rende e
    se e ingrediente que falta pro objetivo;
  - atacar, abastecer o fogo, equipar, voltar pra base, explorar.

O Jev mora no Vercel AI Gateway e so tem cliente em TypeScript; a chamada vai
pela ponte em jev/jev_sidecar.mjs (porta 8790).
"""

from __future__ import annotations

import json
import logging
import os
import time
import urllib.error
import urllib.request

import cadeia
import dados_jogo
import juizo
import livro

log = logging.getLogger("ai_survivor")

URL = os.environ.get("AI_SURVIVOR_JEV_URL", "http://127.0.0.1:8790/avaliar")
# Preco do typesafe-ai/jev no Gateway (GET ai-gateway.vercel.sh/v1/models):
# US$ 0,042 por milhao de tokens de entrada; saida nao cobra.
USD_POR_TOKEN = float(os.environ.get("AI_SURVIVOR_JEV_USD_TOKEN", "0.000000042"))
TIMEOUT_S = 25

MAX_BUILD = 8
MAX_COLETA = 10
MAX_ATAQUE = 3
MAX_EQUIP = 3


def ativo() -> bool:
    return (os.environ.get("AI_SURVIVOR_CEREBRO") or "").lower() == "jev"


# ------------------------------------------------------------------ opcoes

def _num(v):
    return v if isinstance(v, (int, float)) else None


def _tem(snapshot: dict, prefab: str) -> bool:
    eu = snapshot.get("self") or {}
    if prefab in (eu.get("equipped") or {}).values():
        return True
    return any(i.get("prefab") == prefab for i in eu.get("inventory") or [])


def _ferramenta(snapshot: dict, trabalho: str) -> bool:
    """Tem na mao ou na mochila algo que faz CHOP/MINE (axe, pickaxe...)."""
    alvo = {"CHOP": ("axe",), "MINE": ("pickaxe",)}.get(trabalho, ())
    eu = snapshot.get("self") or {}
    itens = list((eu.get("equipped") or {}).values()) + [
        i.get("prefab") or "" for i in eu.get("inventory") or []]
    return any(cadeia.serve_de(p or "", t) for t in alvo for p in itens)


def montar(snapshot: dict, ctx: dict) -> dict:
    """nome -> {"intent": {...}, "descricao": {...}}. Nomes unicos e legiveis."""
    eu = snapshot.get("self") or {}
    goal = ctx.get("goal") or ""
    faltas = set(ctx.get("faltas") or [])
    ops: dict = {}

    def add(nome, verbo, alvo="", x=0.0, z=0.0, **desc):
        if nome in ops:
            return
        ops[nome] = {
            "intent": {"action": verbo, "target": alvo, "x": x, "z": z, "say": "",
                       "reason": "", "goal": goal},
            "descricao": {k: v for k, v in desc.items() if v not in (None, "", [])},
        }

    # Regra de seguranca: o que o plano B faria. Sempre ha pelo menos esta.
    def viavel(it):
        # Cortar/minerar sem a ferramenta o executor recusa: nao e opcao.
        if it["action"] == "chop":
            return _ferramenta(snapshot, "CHOP")
        if it["action"] == "mine":
            return _ferramenta(snapshot, "MINE")
        return True

    pb = ctx.get("plano_b")
    if pb and viavel(pb):
        add("regra_de_seguranca", pb["action"], pb.get("target") or "",
            pb.get("x") or 0, pb.get("z") or 0,
            acao=f"{pb['action']} {pb.get('target') or ''}".strip(),
            por_que=(pb.get("reason") or "").replace("plano B (sem planner): ", ""))

    # O passo da cadeia do objetivo, calculado no codigo (cadeia.py). O Jev
    # decide um passo por vez; a cadeia e quem sabe que researchlab passa por
    # machado, graveto e pedra.
    elo = ctx.get("cadeia")
    if elo and viavel(elo):
        add("avancar_objetivo", elo["action"], elo.get("target") or "",
            elo.get("x") or 0, elo.get("z") or 0,
            acao=f"{elo['action']} {elo.get('target') or ''}".strip(),
            cadeia=elo.get("reason"),
            efeito="o proximo passo concreto rumo ao objetivo/aula")

    passo = ctx.get("proximo_da_fila")
    if passo and viavel(passo):
        add("continuar_plano", passo["action"], passo.get("target") or "",
            passo.get("x") or 0, passo.get("z") or 0,
            acao=f"{passo['action']} {passo.get('target') or ''}".strip(),
            por_que="proximo passo do plano que voce ja tinha")

    # Comer e cozinhar o que esta na mochila.
    fogo = any(g.get("acesa") and (_num(g.get("nearest")) or 99) < 15
               for g in snapshot.get("nearby") or [])
    for item in eu.get("inventory") or []:
        pf = item.get("prefab")
        if not pf or not item.get("edible"):
            continue
        if (_num(eu.get("hunger")) or 0) >= 85:
            continue  # barriga cheia: comer agora so desperdica
        info = dados_jogo.descrever(pf, eu.get("prefab"))
        add(f"comer_{pf}", "eat", pf, efeito=info or "comida", tenho=item.get("qty"))
        deps = dados_jogo.info(pf).get("deps") or []
        if fogo and any(d.startswith("cooked") or d.endswith("_cooked") for d in deps):
            add(f"cozinhar_{pf}", "cook", pf, efeito="assa no fogo aceso perto; cozido rende mais e nao tira sanidade")

    # Fabricar o que da agora. Primeiro o que o objetivo cita.
    pode = list((snapshot.get("craft") or {}).get("pode") or [])
    pode.sort(key=lambda n: (n.lower() not in goal.lower(), n))
    cat = {r["n"]: r for r in livro.catalogo().get("receitas") or []}
    for nome in pode[:MAX_BUILD]:
        r = cat.get(nome) or {}
        add(f"fabricar_{nome}", "build", nome,
            o_que_e=r.get("desc"), gasta=", ".join(r.get("ing") or []),
            enciclopedia=dados_jogo.descrever(r.get("p") or nome, eu.get("prefab")),
            e_o_objetivo=(nome.lower() in goal.lower()) or None)

    # Colher / cortar / minerar / atacar no raio, do mais perto pro mais longe.
    grupos = sorted((g for g in snapshot.get("nearby") or [] if g.get("prefab")),
                    key=lambda g: _num(g.get("ready_dist")) or _num(g.get("nearest")) or 99)
    n_coleta = n_ataque = 0
    for g in grupos:
        pf = g["prefab"]
        d = _num(g.get("ready_dist")) or _num(g.get("nearest"))
        if g.get("sem_caminho") and not g.get("ready"):
            continue
        info = dados_jogo.info(pf)
        rende = info.get("deps") or []
        ajuda = sorted(faltas & set(rende)) or None
        if g.get("creature"):
            if n_ataque >= MAX_ATAQUE:
                continue
            luta = juizo.avaliar_luta(snapshot, g)
            add(f"atacar_{pf}", "attack", pf, distancia=d,
                veredito=(luta or {}).get("veredito"),
                se_morrer_dropa=", ".join(rende[:5]), da_o_que_falta=ajuda)
            n_ataque += 1
            continue
        if n_coleta >= MAX_COLETA:
            continue
        trabalho = info.get("workable")
        # "ready" no snapshot so diz que ha acao; pinheiro chega com ready 23.
        # Colher e so o que a enciclopedia diz que se colhe, ou item solto.
        colhivel = info.get("pickable") or info.get("type") in ("item", "food") \
            or info.get("subcat") == "farmplant" or not info
        if g.get("ready") and colhivel and trabalho not in ("CHOP", "MINE"):
            add(f"colher_{pf}", "gather", pf, distancia=d, prontos=g.get("ready"),
                rende=", ".join(rende[:4]), da_o_que_falta=ajuda)
            n_coleta += 1
        elif trabalho in ("CHOP", "MINE") and _ferramenta(snapshot, trabalho):
            verbo = "chop" if trabalho == "CHOP" else "mine"
            add(f"{'cortar' if verbo == 'chop' else 'minerar'}_{pf}", verbo, pf,
                distancia=d, rende=", ".join(rende[:4]), da_o_que_falta=ajuda)
            n_coleta += 1
        if g.get("aceita_lenha") and any(i.get("fuel") for i in eu.get("inventory") or []):
            add(f"abastecer_{pf}", "fuel", pf, distancia=d,
                estado="apagada" if g.get("sem_combustivel") else ("acesa" if g.get("acesa") else None))

    # Equipar arma, armadura ou chapeu que esta na mochila.
    equipado = set((eu.get("equipped") or {}).values())
    n_equip = 0
    for item in eu.get("inventory") or []:
        pf = item.get("prefab")
        if not pf or pf in equipado or n_equip >= MAX_EQUIP:
            continue
        dd = dados_jogo.info(pf)
        if dd.get("weapondamage") or dd.get("absorb_percent") or dd.get("insulator") \
                or dd.get("waterproofer") or pf in ("axe", "pickaxe", "torch"):
            add(f"equipar_{pf}", "equip", pf, efeito=dados_jogo.descrever(pf, eu.get("prefab")))
            n_equip += 1

    base = ctx.get("base")
    if base:
        bd = ((base["x"] - (eu.get("x") or 0)) ** 2 + (base["z"] - (eu.get("z") or 0)) ** 2) ** 0.5
        if bd > 8:
            add("voltar_pra_base", "goto", base.get("por") or "", base["x"], base["z"],
                distancia=round(bd), base=base.get("por"))

    # O que falta pro objetivo e nao ha no raio: explorar com proposito.
    vistos = {g.get("prefab") for g in snapshot.get("nearby") or []}
    procurar = []
    for ing in ctx.get("faltas") or []:
        fontes = [f for f in livro.fontes_de(ing) if f not in vistos][:3]
        if fontes:
            procurar.append(f"{ing} (vem de {', '.join(fontes)})")
    for rumo in (ctx.get("rumos") or [])[:2]:
        add(f"explorar_{rumo['rumo']}", "goto", "", rumo["x"], rumo["z"],
            efeito="anda ate terreno que voce nunca visitou",
            procurando=("; ".join(procurar[:4]) or None),
            ajuda_o_objetivo=bool(procurar) or None)

    add("esperar", "idle", efeito="fica parado um ciclo")
    return ops


# ------------------------------------------------------------------ estado

def _estado(snapshot: dict, ctx: dict) -> dict:
    eu = snapshot.get("self") or {}
    mundo = snapshot.get("world") or {}
    estado = {
        "personagem": eu.get("prefab"),
        "vida_pct": eu.get("hp"), "fome_pct": eu.get("hunger"), "sanidade_pct": eu.get("sanity"),
        "temperatura_corpo": eu.get("body_temp"),
        "congelando": eu.get("freezing") or None, "superaquecendo": eu.get("overheating") or None,
        "molhado": eu.get("molhado") or None,
        "dia": mundo.get("day"), "fase": mundo.get("phase"), "estacao": mundo.get("season"),
        "dias_restantes_na_estacao": mundo.get("season_days_left"),
        "chovendo": mundo.get("raining") or None, "temperatura_ar": mundo.get("temperature"),
        "segundos_ate_a_proxima_fase": mundo.get("ate"),
        "mochila": [f"{i.get('prefab')} x{i.get('qty') or 1}" for i in eu.get("inventory") or []],
        "slots_livres": eu.get("slots_livres"),
        "equipado": eu.get("equipped"),
        "objetivo": ctx.get("goal") or None,
        "falta_para_o_objetivo": ctx.get("faltas") or None,
        "aula": ctx.get("aula") or None,
        "sentidos": (snapshot.get("sentidos") or {}).get("notas"),
        "avisos_do_jogo": [a.get("aviso") for a in snapshot.get("avisos") or []] or None,
        "ultima_acao_recusada": snapshot.get("ultima_falha"),
        "o_que_fez_antes": ctx.get("diario") or None,
    }
    return {k: v for k, v in estado.items() if v not in (None, "", [], {})}


INSTRUCOES = {
    "pergunta": "Qual destas acoes o robo deve fazer AGORA? Escolha exatamente uma opcao legal.",
    "regras": ("Don't Starve Together. Vida, fome e sanidade em percentual; vida 0 e morte. "
               "Temperatura do corpo abaixo de 0 congela e tira vida; acima de 70 superaquece. "
               "Opcoes com 'da_o_que_falta' rendem ingrediente que falta para o objetivo."),
    "prioridades": [
        "Nao morrer: vida, fome e temperatura em perigo vem antes de tudo.",
        "Nao repetir a acao que o jogo acabou de recusar (ultima_acao_recusada).",
        "Avancar no objetivo/aula: a opcao avancar_objetivo e o proximo passo calculado da cadeia inteira; prefira ela quando nada urgente pede outra coisa.",
        "Preferir o que esta perto a o que esta longe; explorar so quando nada perto ajuda.",
        "Esperar e a pior opcao quando ha qualquer coisa util a fazer.",
    ],
}


# ------------------------------------------------------------------ chamada

def decidir(snapshot: dict, ctx: dict) -> tuple[dict, float]:
    """Devolve (intent, custo_usd). Levanta excecao se a ponte falhar."""
    ops = montar(snapshot, ctx)
    criterios = {nome: o["descricao"] or None for nome, o in ops.items()}
    pedido = {
        "state": _estado(snapshot, ctx),
        "questions": {"acao": {"type": "choice", "instructions": INSTRUCOES,
                               "criteria": criterios}},
    }
    corpo = json.dumps(pedido, ensure_ascii=False).encode("utf-8")
    req = urllib.request.Request(URL, data=corpo, headers={"content-type": "application/json"})
    t0 = time.monotonic()
    try:
        with urllib.request.urlopen(req, timeout=TIMEOUT_S) as resp:
            r = json.loads(resp.read())
    except urllib.error.HTTPError as exc:
        raise RuntimeError(f"jev {exc.code}: {exc.read()[:300]!r}") from exc

    resposta = (r.get("answers") or {}).get("acao") or {}
    escolha = resposta.get("choice")
    if escolha not in ops:
        raise ValueError(f"jev escolheu opcao fora da lista: {escolha!r}")

    tokens = ((r.get("usage") or {}).get("inputTokens")) or len(corpo) // 4
    custo = tokens * USD_POR_TOKEN
    pesos = resposta.get("probabilities") or {}
    top = sorted(pesos.items(), key=lambda kv: -kv[1])[:3]
    intent = dict(ops[escolha]["intent"])
    intent["reason"] = (f"jev: {escolha} ({pesos.get(escolha, 0):.0%}); depois "
                        + ", ".join(f"{n} {p:.0%}" for n, p in top if n != escolha))
    log.info("jev: %s entre %d opcoes, %d tokens, US$ %.5f, %.0f ms | %s",
             escolha, len(ops), tokens, custo, (time.monotonic() - t0) * 1000,
             ", ".join(f"{n} {p:.2f}" for n, p in top))
    return intent, custo
