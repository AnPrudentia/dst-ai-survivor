"""Escola de craft: o bot passa por todas as receitas que consegue alcancar.

Tres etapas, na ordem que o dono pediu:

1. "kit"      -- saber FABRICAR cada receita. O laboratorio da os ingredientes
                 pelo console e o bridge manda `build <receita>` direto, sem
                 LLM. Testa a mecanica: RPC, placer, estacao de craft. O que
                 falhar aqui e defeito do executor, nao do cerebro.
2. fontes     -- saber DE ONDE vem cada ingrediente (relatorio_fontes, rota
                 GET /escola/fontes). Sai do Scrapbook e do proprio catalogo.
3. "sozinho"  -- coletar e fabricar por conta propria: a aula vira o objetivo
                 do planner e ninguem da nada.

O universo da escola nao e escrito a mao: comeca nas receitas sem tecnologia e
cresce pelas estacoes que dao pra construir com elas (researchlab destrava
SCIENCE1, que tem researchlab2...), ate parar de crescer. As estacoes de cada
receita vem dos `deps` das entradas `craftingstation` do Scrapbook.

Um craft so conta quando o JOGO confirma: o mod escuta o "buildsuccess" que o
servidor empurra ao jogador quando o item sai ou a estrutura assenta.
"""

from __future__ import annotations

import json
import logging
import os
import queue
import subprocess
import threading
import time

import dados_jogo
import livro

log = logging.getLogger("ai_survivor")

AQUI = os.path.dirname(os.path.abspath(__file__))
ESTADO = os.path.join(AQUI, "escola.json")
TEST_SERVER = os.path.join(os.path.dirname(AQUI), "test_server.sh")

PRAZO_KIT_S = 90        # aula com kit: o material ja esta na mao
PRAZO_SOZINHO_S = 900   # sozinho: coletar leva tempo de verdade
KIT_DE_NOVO_S = 30      # material nao chegou na mochila: dar de novo

_estado: dict = {"modo": None, "feitas": {}, "puladas": {}, "atual": None}
_aula: dict = {}        # aula em andamento (so em memoria)
_lock = threading.Lock()


def carregar() -> None:
    global _estado
    try:
        with open(ESTADO, encoding="utf-8") as fh:
            _estado.update(json.load(fh))
    except (FileNotFoundError, json.JSONDecodeError):
        pass
    _estado["modo"] = os.environ.get("AI_SURVIVOR_ESCOLA") or _estado.get("modo")


def _salvar() -> None:
    try:
        with open(ESTADO, "w", encoding="utf-8") as fh:
            json.dump(_estado, fh, ensure_ascii=False, indent=1)
    except OSError as exc:
        log.warning("escola: nao gravou estado: %s", exc)


def modo() -> str | None:
    return _estado.get("modo")


def definir_modo(novo: str | None) -> None:
    # Trocar de etapa recomeca a lista; o que foi feito com kit fica guardado
    # como "kit_feitas" -- e o registro de COMO se faz cada coisa.
    if novo != _estado.get("modo") and _estado.get("modo") == "kit":
        _estado["kit_feitas"] = _estado.get("feitas") or {}
        _estado["kit_puladas"] = _estado.get("puladas") or {}
        _estado["feitas"], _estado["puladas"] = {}, {}
    _estado["modo"] = novo or None
    _aula.clear()
    _salvar()


# ------------------------------------------------------------- universo

def _receitas() -> dict:
    return {r["n"]: r for r in livro.catalogo().get("receitas") or []}


def _produto(r: dict) -> str:
    return r.get("p") or r["n"]


def universo() -> list[str]:
    """Receitas alcancaveis, em ordem de aula: camada por camada de estacao,
    estacoes primeiro dentro da camada (destravam a camada seguinte)."""
    R = _receitas()
    estacoes = livro._estacoes()
    eh_estacao = {n for n, r in R.items()
                  if dados_jogo.info(_produto(r)).get("subcat") == "craftingstation"}
    camada = {n: 0 for n, r in R.items() if not r.get("tech")}
    k = 0
    while True:
        k += 1
        novo = {n for n, r in R.items() if n not in camada
                and any(e in camada and _produto(R[e]) in (estacoes.get(n) or [])
                        for e in eh_estacao)}
        # estacoes.get(n) lista PREFABS de estacao; a receita da estacao pode
        # ter outro nome (researchlab4 -> prefab researchlab4). Casa pelo produto.
        if not novo:
            break
        for n in novo:
            camada[n] = k
    return sorted(camada, key=lambda n: (camada[n], n not in eh_estacao,
                                         len(R[n].get("ing") or []), n))


def _ingredientes(r: dict) -> list[tuple[str, int]]:
    return [(nome, n) for nome, n in livro._ing(r)
            if not nome.startswith("decrease_") and not nome.endswith("_material")]


# --------------------------------------------------------------- etapa 2

def relatorio_fontes() -> dict:
    """Cada ingrediente do universo -> de onde vem. Vazio = buraco a cobrir."""
    R = _receitas()
    out: dict = {}
    for n in universo():
        for ing, _ in _ingredientes(R[n]):
            if ing in out:
                continue
            fontes = livro.fontes_de(ing)
            info = dados_jogo.info(ing)
            if not fontes and info.get("subcat") == "oceanfish":
                fontes = {"oceano": "pescar"}
            elif not fontes and info.get("type") == "item" and info.get("deps"):
                # Item sem fonte no mundo que lista outros como deps e montado
                # a partir deles (bluemooneye = bluegem + moonrockcrater).
                fontes = {"+".join(info["deps"]): "combinar"}
            if ing in R:
                fontes = dict(fontes, **{"(craft)": R[ing]["n"]})
            out[ing] = fontes
    return out


# --------------------------------------------------------------- console

_fila_console: "queue.Queue[tuple[str, threading.Event]]" = queue.Queue()


def _trabalhador_console() -> None:
    # UM comando por vez: test_server.sh grava o Lua num arquivo fixo no
    # servidor (/tmp/dstlab.lua) antes de colar no console. Dois ao mesmo
    # tempo sobrescreviam o arquivo -- o kit de uma aula sumia e a limpeza
    # da outra rodava duas vezes.
    while True:
        lua, pronto = _fila_console.get()
        try:
            subprocess.run([TEST_SERVER, "cmd", lua], capture_output=True,
                           timeout=60, check=False)
        except Exception as exc:  # noqa: BLE001 -- so log, a aula segue
            log.warning("escola: console falhou: %s", exc)
        pronto.set()


threading.Thread(target=_trabalhador_console, daemon=True).start()


def _console(lua: str, esperar: bool = False) -> None:
    """Manda Lua pro servidor do laboratorio. Com esperar, so volta depois
    que o servidor executou (o plano roda numa thread propria, pode esperar)."""
    pronto = threading.Event()
    _fila_console.put((lua, pronto))
    if esperar:
        pronto.wait(20)


def _dar_kit(ingredientes: list[tuple[str, int]], esperar: bool = False,
             zerar: bool = False) -> None:
    # zerar: mochila vazia antes do kit. Sem isso ela enchia de sobra das
    # aulas anteriores e o kit novo caia no chao ("sem ingredientes").
    #
    # Guarda o maior GUID do kit: o que for criado depois e produto da aula,
    # e so isso a limpeza pode apagar.
    itens = ",".join(f"{{'{p}',{n}}}" for p, n in ingredientes)
    limpa = ("for _,i in ipairs(inv:FindItems(function() return true end)) do i:Remove() end "
             "for _,s in pairs(EQUIPSLOTS) do local i=inv:GetEquippedItem(s) if i~=nil then i:Remove() end end "
             if zerar else "")
    _console(
        "local p=AllPlayers[1] if p==nil then return end local inv=p.components.inventory local m=0 "
        + limpa +
        f"for _,it in ipairs({{{itens}}}) do for i=1,it[2] do local e=SpawnPrefab(it[1]) "
        "if e~=nil then m=math.max(m,e.GUID) inv:GiveItem(e) end end end "
        "TheWorld._escola_marco=m print('[escola] kit entregue')", esperar)


def _limpar() -> None:
    # Tudo que nasceu depois do kit, menos estacao de craft (as aulas
    # seguintes precisam dela) e menos jogador. Limpar so o prefab do produto
    # nao bastava: cerca, muro e afins assentam com outro nome, e em 2 h as
    # estacoes ficaram cercadas -- "nao chego em researchlab3".
    _console(
        "local p=AllPlayers[1] if p==nil then return end local m=TheWorld._escola_marco or 0 "
        "local inv=p.components.inventory local n=0 "
        "for _,i in ipairs(inv:FindItems(function(i) return i.GUID>m end)) do i:Remove() n=n+1 end "
        "for _,s in pairs(EQUIPSLOTS) do local i=inv:GetEquippedItem(s) if i~=nil and i.GUID>m then i:Remove() n=n+1 end end "
        "local x,y,z=p.Transform:GetWorldPosition() "
        "for _,e in ipairs(TheSim:FindEntities(x,y,z,30,nil,{'player','prototyper','INLIMBO','FX'})) do "
        "if e.GUID>m and (e.components.inventoryitem~=nil or e:HasTag('structure') or e:HasTag('wall') or e.components.workable~=nil) then e:Remove() n=n+1 end end "
        "print('[escola] limpei',n)")


# ------------------------------------------------------------- andamento

def _tenho(snapshot: dict) -> dict:
    out: dict = {}
    for item in (snapshot.get("self") or {}).get("inventory") or []:
        if item.get("prefab"):
            out[item["prefab"]] = out.get(item["prefab"], 0) + int(item.get("qty") or 1)
    return out


def _proxima() -> str | None:
    feitas, puladas = _estado["feitas"], _estado["puladas"]
    for n in universo():
        if n not in feitas and n not in puladas:
            return n
    # Fim da lista: cada pulada ganha UMA segunda chance -- a primeira pode
    # ter caido num defeito ja corrigido (servidor pausado, estacao errada).
    for n, v in puladas.items():
        if not v.get("segunda_chance"):
            v["segunda_chance"] = True
            return n
    return None


def observar(snapshot: dict) -> None:
    """Chamado a cada snapshot: registra crafts confirmados pelo jogo."""
    if not modo():
        return
    feitas_agora = (snapshot.get("craft") or {}).get("feitas") or []
    dia = (snapshot.get("world") or {}).get("day")
    R = _receitas()
    with _lock:
        for nome in feitas_agora:
            if nome in _estado["feitas"]:
                continue
            r = R.get(nome) or {}
            # Como fez: o que entrou, que tecnologia pediu e a estacao que
            # estava perto. E isso que a etapa "sozinho" vai reaproveitar.
            _estado["feitas"][nome] = {
                "dia": dia, "modo": modo(),
                "ingredientes": r.get("ing"), "tech": r.get("tech"),
                "estacao": [e.get("prefab") for e in snapshot.get("nearby") or []
                            if dados_jogo.info(e.get("prefab")).get("subcat") == "craftingstation"][:1],
            }
            _estado["puladas"].pop(nome, None)
            log.info("escola: FEZ %s (%d/%d)", nome, len(_estado["feitas"]), len(universo()))
            if modo() == "kit":
                _limpar()
            if _aula.get("nome") == nome:
                _aula.clear()
        if feitas_agora:
            _salvar()

        # Aula vencida: registra por que e segue. A lista de puladas e o
        # mapa do que ainda nao funciona.
        if _aula and time.monotonic() - _aula["inicio"] > _aula["prazo"]:
            falha = snapshot.get("ultima_falha") or {}
            motivo = falha.get("motivo") or _aula.get("ultima_falha") or "sem confirmacao do jogo no prazo"
            antes = _estado["puladas"].get(_aula["nome"]) or {}
            _estado["puladas"][_aula["nome"]] = {"motivo": motivo, "modo": modo(), "dia": dia,
                                                 "segunda_chance": antes.get("segunda_chance", False)}
            log.info("escola: PULOU %s (%s)", _aula["nome"], motivo)
            if modo() == "kit":
                _limpar()
            _aula.clear()
            _salvar()
        elif _aula:
            falha = snapshot.get("ultima_falha") or {}
            if falha.get("motivo"):
                _aula["ultima_falha"] = falha["motivo"]


def aula(snapshot: dict) -> dict | None:
    """A aula em andamento (abre a proxima se nao houver)."""
    if not modo():
        return None
    with _lock:
        if not _aula:
            nome = _proxima()
            if nome is None:
                return None
            _aula.update(nome=nome, inicio=time.monotonic(), kit_em=0.0, zerar=True,
                         prazo=PRAZO_KIT_S if modo() == "kit" else PRAZO_SOZINHO_S)
            _estado["atual"] = nome
            log.info("escola: aula %s (%s)", nome, modo())
        return dict(_aula)


def intent_kit(snapshot: dict) -> dict | None:
    """Etapa 1: da o material que falta e manda fabricar."""
    a = aula(snapshot)
    if a is None:
        return None
    r = _receitas()[a["nome"]]
    tenho = _tenho(snapshot)
    falta = [(p, n - tenho.get(p, 0)) for p, n in _ingredientes(r) if tenho.get(p, 0) < n]
    agora = time.monotonic()
    if (falta or a.get("zerar")) and agora - a["kit_em"] > KIT_DE_NOVO_S:
        # Espera o servidor entregar: o build que sai daqui confere os
        # ingredientes no cliente, e sem esperar ele chegava antes do kit.
        # Primeira entrega da aula: mochila zerada e kit inteiro.
        if a.get("zerar"):
            falta = _ingredientes(r)
        _dar_kit(falta, esperar=True, zerar=bool(a.get("zerar")))
        # O console devolve ao colar; o servidor executa no frame seguinte e
        # o inventario ainda precisa replicar pro cliente.
        time.sleep(2)
        with _lock:
            _aula["kit_em"] = agora
            _aula["zerar"] = False
    return {"action": "build", "target": a["nome"], "x": 0, "z": 0, "say": "",
            "reason": f"aula {a['nome']}", "goal": f"fabricar {a['nome']}"}


def bloco_prompt(snapshot: dict) -> str:
    """Etapa 3: a aula vira o objetivo do planner."""
    a = aula(snapshot)
    if a is None:
        return ""
    r = _receitas()[a["nome"]]
    ing = ", ".join(f"{p} {n}" for p, n in _ingredientes(r))
    fontes = []
    for p, _ in _ingredientes(r):
        f = livro.fontes_de(p)
        if f:
            fontes.append(f"{p}: " + ", ".join(f"{v} {k}" for k, v in list(f.items())[:3]))
    como = ""
    kit = (_estado.get("kit_feitas") or {}).get(a["nome"]) or {}
    if kit.get("estacao"):
        como = f"\nNa aula com material dado voce fez isso ao lado de {kit['estacao'][0]}."
    return (f"AULA DE CRAFT ({len(_estado['feitas'])}/{len(universo())} feitas): fabrique "
            f"{a['nome']} ({ing}; tecnologia {r.get('tech') or 'nenhuma'}). Colete o que falta "
            "e fabrique voce mesmo. Este e o seu objetivo agora."
            + ("\nDe onde vem: " + "; ".join(fontes) if fontes else "") + como)


def status() -> dict:
    u = universo()
    return {"modo": modo(), "aula": _aula.get("nome"), "total": len(u),
            "feitas": len(_estado["feitas"]), "puladas": _estado["puladas"],
            "proximas": [n for n in u if n not in _estado["feitas"]
                         and n not in _estado["puladas"]][:10]}
