#!/usr/bin/env python3
"""Acompanha o bot em tempo real, pela telemetria que o mod empurra pro bridge.

Substitui o "tail -f no client_log.txt | grep". O log do DST e bufferizado,
entao o que se le ali esta sempre atrasado, e texto solto obriga a inventar um
regex novo pra cada pergunta. Aqui o estado e estruturado e chega 1x/s.

    ./watch.py              painel: estado + ultimos eventos, atualizando
    ./watch.py --eventos    log corrido, so as linhas novas
    ./watch.py --tag exec   so os eventos de um modulo (exec, bridge, reflex, dev)
    ./watch.py --grep fome  so os eventos cujo texto casa
    ./watch.py --uma-vez    imprime uma vez e sai (bom pra script)
"""
import argparse
import json
import os
import sys
import time
import urllib.error
import urllib.request

URL = os.environ.get("AI_SURVIVOR_BRIDGE", "http://127.0.0.1:8777")


def pega(rota):
    try:
        with urllib.request.urlopen(URL + rota, timeout=3) as r:
            return json.load(r)
    except (urllib.error.URLError, OSError, json.JSONDecodeError, TimeoutError):
        return None


def linha_estado(d):
    if d is None:
        return ["bridge sem resposta em " + URL]
    if d.get("sem_telemetria"):
        return ["sem telemetria: " + str(d.get("dica", ""))]
    if not d.get("player"):
        return ["jogo aberto, mas sem personagem no mundo"]

    idade = d.get("idade", 0)
    fresco = "ao vivo" if idade < 3 else "ATRASADO %ss" % idade
    out = [
        "%s em %s,%s   [%s]" % (d.get("prefab", "?"), d.get("x"), d.get("z"), fresco),
        "  vida %s  fome %s  sanidade %s  temp %s"
        % (d.get("hp"), d.get("fome"), d.get("san"), d.get("temp")),
    ]

    if d.get("intent"):
        linha = "  intent: %s %s" % (d["intent"], d.get("intent_target") or "")
        linha = linha.rstrip()
        if d.get("alvo_dist") is not None:
            linha += "  (alvo %s a %s)" % (d.get("alvo"), d["alvo_dist"])
        if d.get("intent_idade") is not None:
            linha += "  ha %ss" % d["intent_idade"]
        out.append(linha)
    else:
        out.append("  intent: nenhum")

    extras = []
    if d.get("planejando"):
        extras.append("planejando")
    if d.get("pausado"):
        extras.append("JOGO PAUSADO")
    if d.get("eventos_perdidos"):
        extras.append("eventos perdidos: %s" % d["eventos_perdidos"])

    rodape = "  ticks %s  ok/fail %s/%s  recargas %s" % (
        d.get("ticks"), d.get("ok"), d.get("fail"), d.get("recargas"))
    if extras:
        rodape += "  | " + ", ".join(extras)
    out.append(rodape)

    if d.get("ultimo_erro"):
        out.append("  ultimo erro: %s" % d["ultimo_erro"])
    return out


def fmt_evento(e):
    return "%8s  [%-6s] %s" % (e.get("t"), e.get("tag", ""), e.get("msg", ""))


def rota_eventos(args, n):
    rota = "/events?n=%d" % n
    if args.tag:
        rota += "&tag=" + args.tag
    if args.grep:
        rota += "&grep=" + urllib.request.quote(args.grep)
    return rota


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--eventos", action="store_true", help="log corrido, so linhas novas")
    ap.add_argument("--tag", help="filtra por modulo: exec, bridge, reflex, dev")
    ap.add_argument("--grep", help="filtra por texto do evento")
    ap.add_argument("--uma-vez", action="store_true", help="imprime uma vez e sai")
    ap.add_argument("--intervalo", type=float, default=2.0)
    args = ap.parse_args()

    # Modo log corrido: imprime so o que ainda nao foi mostrado, usando o seq
    # que o mod atribui a cada evento.
    if args.eventos:
        visto = 0
        primeira = True
        while True:
            d = pega(rota_eventos(args, 60))
            if d:
                novos = [e for e in reversed(d.get("events", []))
                         if e.get("seq", 0) > visto]
                if primeira:
                    novos = novos[-20:]   # nao despeja o buffer inteiro no inicio
                    primeira = False
                for e in novos:
                    print(fmt_evento(e), flush=True)
                if novos:
                    visto = max(e.get("seq", 0) for e in novos)
            if args.uma_vez:
                return
            time.sleep(args.intervalo)

    while True:
        if not args.uma_vez:
            print("\033[2J\033[H", end="")
        print("=== AI Survivor ===")
        for l in linha_estado(pega("/state")):
            print(l)
        print()
        titulo = "ultimos eventos"
        if args.tag:
            titulo += " de '%s'" % args.tag
        if args.grep:
            titulo += " com '%s'" % args.grep
        print("--- %s ---" % titulo)
        d = pega(rota_eventos(args, 14))
        if d:
            for e in reversed(d.get("events", [])):
                print(fmt_evento(e))
        if args.uma_vez:
            return
        print("\n(ctrl-c pra sair)")
        time.sleep(args.intervalo)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(0)
