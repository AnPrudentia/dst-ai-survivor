"""Livro de receitas: o menu de craft do jogo, do jeito que o planner precisa ler.

O catalogo vem do mod (knowledge.lua le AllRecipes em tempo de execucao) uma
vez por encarnacao, via POST /receitas. A cada plano o mod manda so o estado
dinamico: tecnologia ao alcance, receitas ja aprendidas de vez e o que da pra
fazer agora.

O bloco que vai pro prompt tem dois niveis, porque o catalogo inteiro de um
personagem passa de 200 receitas:

- DETALHE (descricao do menu, numeros da enciclopedia, o que falta) so para o
  que importa agora: o que da pra fazer, o que esta a 2 ingredientes ou menos e
  o que aparece no objetivo dele.
- CATALOGO compacto de tudo que a progressao normal alcanca, agrupado pelas
  categorias do menu -- e assim que ele SABE que existe guarda-chuva,
  armadura, panela, mesmo sem ter nada pra fazer um.

Tecnologia rara (ruinas, celestial, sombra) entra numa linha de resumo.
"""

from __future__ import annotations

import json
import logging
import os
import re

import dados_jogo

log = logging.getLogger("ai_survivor")

AQUI = os.path.dirname(os.path.abspath(__file__))
CACHE = os.path.join(AQUI, "receitas.json")

# Progressao que o bot alcanca andando pelo mundo: sem tecnologia, science
# machine e alchemy engine (SCIENCE 1-2), prestihatitator e shadow manipulator
# (MAGIC 1-2). O resto exige estacao rara e vai so no resumo.
ALCANCE = {"SCIENCE": 2, "MAGIC": 2}

CATEGORIA_PT = {
    "CHARACTER": "DO PERSONAGEM", "TOOLS": "FERRAMENTAS", "LIGHT": "LUZ E FOGO",
    "PROTOTYPERS": "ESTACOES DE CRAFT", "REFINE": "MATERIAIS REFINADOS",
    "WEAPONS": "ARMAS", "ARMOUR": "ARMADURA", "CLOTHING": "ROUPAS",
    "RESTORATION": "CURA", "MAGIC": "MAGIA", "DECOR": "DECORACAO",
    "STRUCTURES": "ESTRUTURAS", "CONTAINERS": "GUARDAR COISAS", "COOKING": "COZINHA",
    "GARDENING": "PLANTIO", "FISHING": "PESCA", "SEAFARING": "MAR",
    "RIDING": "MONTARIA", "WINTER": "INVERNO", "SUMMER": "VERAO", "RAIN": "CHUVA",
}
ORDEM_CATEGORIA = list(CATEGORIA_PT)

# Categorias que entram so com nomes, sem ingredientes: existem e o bot deve
# saber que existem, mas nao sao o que mantem ele vivo agora. Com tudo
# detalhado o livro passava de 13 mil caracteres (~4 mil tokens) por plano.
SO_NOMES = {"DECOR", "SEAFARING", "FISHING", "RIDING"}

# Nivel 10 em tudo e TECH.LOST: receita que so se aprende achando a planta
# (blueprint) no mundo. Nao e estacao rara, e outra coisa.
NIVEL_BLUEPRINT = 10

_catalogo: dict = {"personagem": None, "receitas": []}


def carregar_cache() -> None:
    global _catalogo
    try:
        with open(CACHE, encoding="utf-8") as fh:
            _catalogo = json.load(fh)
        log.info("livro de receitas: %d receitas (cache, %s)",
                 len(_catalogo.get("receitas") or []), _catalogo.get("personagem"))
    except (FileNotFoundError, json.JSONDecodeError):
        pass


def receber(pacote: dict) -> int:
    global _catalogo
    lista = pacote.get("receitas") or []
    _catalogo = {"personagem": pacote.get("personagem"), "receitas": lista}
    try:
        with open(CACHE, "w", encoding="utf-8") as fh:
            json.dump(_catalogo, fh, ensure_ascii=False)
    except OSError as exc:
        log.warning("nao deu pra gravar o livro de receitas: %s", exc)
    log.info("livro de receitas recebido: %d receitas (%s)", len(lista), pacote.get("personagem"))
    return len(lista)


def catalogo() -> dict:
    return _catalogo


def _tech(r: dict) -> dict:
    out = {}
    for parte in (r.get("tech") or "").split("+"):
        m = re.match(r"([A-Z_]+?)(\d+)$", parte)
        if m:
            out[m.group(1)] = int(m.group(2))
    return out


def _alcancavel(r: dict) -> bool:
    if r.get("cat") == "CHARACTER":
        return True
    for tech, n in _tech(r).items():
        if n > ALCANCE.get(tech, 0):
            return False
    return True


def _ing(r: dict) -> list[tuple[str, int]]:
    out = []
    for s in r.get("ing") or []:
        nome, _, n = s.rpartition(":")
        try:
            out.append((nome, int(float(n))))
        except ValueError:
            continue
    return out


def _estacoes() -> dict:
    """Receita -> estacoes que a destravam, dos `deps` do Scrapbook."""
    mapa: dict = {}
    for prefab, e in (dados_jogo._dados or {}).items():
        if e.get("subcat") == "craftingstation":
            for dep in e.get("deps") or []:
                mapa.setdefault(dep, []).append(prefab)
    return mapa


def _falta(r: dict, tenho: dict) -> list[str]:
    falta = []
    for nome, n in _ing(r):
        # Ingrediente de personagem (vida, sanidade) e de tecnologia nao se coleta.
        if nome.startswith("decrease_") or nome.endswith("_material"):
            continue
        if tenho.get(nome, 0) < n:
            falta.append(f"{nome} {n - tenho.get(nome, 0)}")
    return falta


def _linha_detalhe(r: dict, tenho: dict, sabe: set, estacoes: dict, personagem: str | None) -> str:
    nome = r["n"]
    ing = ", ".join(f"{a} {b}" for a, b in _ing(r))
    partes = [f"  {nome}" + (f" \"{r['nome']}\"" if r.get("nome") else "")
              + (" [estrutura]" if r.get("estr") else "") + f": {ing}"]
    if r.get("tech"):
        if nome in sabe:
            partes.append("ja aprendida, faz em qualquer lugar")
        else:
            onde = estacoes.get(nome) or estacoes.get(r.get("p") or "") or []
            partes.append(f"precisa {r['tech']}" + (f", aprende perto de {onde[0]}" if onde else ""))
    falta = _falta(r, tenho)
    if falta:
        partes.append("FALTA: " + ", ".join(falta))
    if r.get("desc"):
        partes.append(r["desc"])
    stats = dados_jogo.descrever(r.get("p") or nome, personagem)
    if stats:
        partes.append(stats)
    return " | ".join(partes)


def bloco(snapshot: dict, goal: str | None) -> str:
    receitas = _catalogo.get("receitas") or []
    if not receitas:
        return ""

    eu = snapshot.get("self") or {}
    personagem = eu.get("prefab")
    craft = snapshot.get("craft") or {}
    pode = set(craft.get("pode") or [])
    sabe = set(craft.get("aprendidas") or [])
    tenho: dict = {}
    for item in eu.get("inventory") or []:
        if item.get("prefab"):
            tenho[item["prefab"]] = tenho.get(item["prefab"], 0) + int(item.get("qty") or 1)

    estacoes = _estacoes()
    por_nome = {r["n"]: r for r in receitas}
    goal_txt = (goal or "").lower()

    agora = [por_nome[n] for n in sorted(pode) if n in por_nome]
    quase, no_goal = [], []
    for r in receitas:
        if r["n"] in pode or not _alcancavel(r):
            continue
        tipos_faltando = len(_falta(r, tenho))
        tem_algo = any(tenho.get(a, 0) > 0 for a, _ in _ing(r))
        if 0 < tipos_faltando <= 2 and tem_algo and r.get("cat") not in SO_NOMES:
            quase.append(r)
        if goal_txt and re.search(r"\b" + re.escape(r["n"].lower()) + r"\b", goal_txt):
            no_goal.append(r)

    def quanto_falta(r):
        return sum(max(0, n - tenho.get(a, 0)) for a, n in _ing(r))
    quase.sort(key=quanto_falta)

    tech_txt = craft.get("tech") or "nenhuma (sem estacao de craft por perto)"
    linhas = [f"LIVRO DE RECEITAS (o menu de craft do jogo). Tecnologia ao seu alcance agora: {tech_txt}."]

    def secao(titulo, lista, limite):
        if not lista:
            return
        linhas.append(titulo)
        for r in lista[:limite]:
            linhas.append(_linha_detalhe(r, tenho, sabe, estacoes, personagem))

    secao("DA PRA FAZER AGORA:", agora, 15)
    secao("NO SEU OBJETIVO:", [r for r in no_goal if r["n"] not in pode], 6)
    secao("FALTA POUCO (no maximo 2 tipos de ingrediente, os mais perto primeiro):",
          [r for r in quase if r not in no_goal], 10)

    # Catalogo compacto, por categoria do menu.
    grupos: dict = {}
    raros: dict = {}
    blueprint = 0
    for r in receitas:
        t = _tech(r)
        if _alcancavel(r):
            grupos.setdefault(r.get("cat") or "OUTROS", []).append(r)
        elif t and min(t.values()) >= NIVEL_BLUEPRINT:
            blueprint += 1
        else:
            for tech, n in t.items():
                if n > ALCANCE.get(tech, 0):
                    raros[tech] = raros.get(tech, 0) + 1
    linhas.append("CATALOGO COMPLETO (nome: quantidade+ingrediente; tecnologia; * = estrutura). "
                  "Tudo isto existe e voce pode fazer um dia:")
    for cat in ORDEM_CATEGORIA + ["OUTROS"]:
        lista = grupos.get(cat)
        if not lista:
            continue
        titulo = CATEGORIA_PT.get(cat, cat)
        if cat in SO_NOMES:
            linhas.append(f"  {titulo} ({len(lista)} receitas): "
                          + ", ".join(r["n"] for r in lista))
            continue
        itens = []
        for r in lista:
            # Quantidade ANTES do nome: "1wx78module_maxsanity1" e legivel,
            # "wx78module_maxsanity11" nao -- o nome ja termina em numero.
            ing = " ".join(f"{b}{a}" for a, b in _ing(r))
            itens.append(f"{r['n']}{'*' if r.get('estr') else ''}: {ing}"
                         + (f" {r['tech']}" if r.get("tech") else ""))
        linhas.append(f"  {titulo}: " + " | ".join(itens))
    if raros:
        linhas.append("  TECNOLOGIA RARA (estacoes de ruinas, lua e sombra): "
                      + ", ".join(f"{t} {n} receitas" for t, n in sorted(raros.items())))
    if blueprint:
        linhas.append(f"  {blueprint} receitas so se aprendem achando a planta (blueprint) no mundo.")
    return "\n".join(linhas)


# ------------------------------------------------------ o que falta, e onde
#
# Planejar de tras pra frente precisa de duas respostas: o que falta pro
# objetivo, e de onde cada coisa vem. A segunda sai dos `deps` do Scrapbook:
# numa planta ou pedra sao o que ela da (sapling -> twigs), num bicho e o que
# ele dropa (spider -> silk). Nada disso e escrito aqui.

def receitas_do_objetivo(goal: str | None) -> list[dict]:
    goal_txt = (goal or "").lower()
    if not goal_txt:
        return []
    out = []
    for r in _catalogo.get("receitas") or []:
        if re.search(r"\b" + re.escape(r["n"].lower()) + r"\b", goal_txt):
            out.append(r)
    return out


def faltas_do_objetivo(snapshot: dict, goal: str | None) -> list[str]:
    """Ingredientes que faltam pras receitas citadas no objetivo, em ordem."""
    eu = snapshot.get("self") or {}
    tenho: dict = {}
    for item in eu.get("inventory") or []:
        if item.get("prefab"):
            tenho[item["prefab"]] = tenho.get(item["prefab"], 0) + int(item.get("qty") or 1)
    por_nome = {r["n"]: r for r in _catalogo.get("receitas") or []}
    faltas: list[str] = []

    def somar(r, mult, nivel):
        for nome, n in _ing(r):
            if nome.startswith("decrease_") or nome.endswith("_material"):
                continue
            precisa = n * mult
            if tenho.get(nome, 0) >= precisa:
                continue
            # Ingrediente que se FABRICA (rope de cutgrass, boards de log):
            # o que falta de verdade e o ingrediente dele. Um nivel basta --
            # e o que um jogador faz de cabeca.
            sub = por_nome.get(nome)
            if sub is not None and nivel == 0 and _alcancavel(sub):
                somar(sub, precisa - tenho.get(nome, 0), 1)
            elif nome not in faltas:
                faltas.append(nome)

    for r in receitas_do_objetivo(goal):
        somar(r, 1, 0)
    return faltas


def casa_fonte(prefab_visto: str, fonte: str) -> bool:
    """O mundo chama de 'evergreen' o que o Scrapbook chama de 'evergreen_tall'.

    Prefixo so vale quando o nome visto NAO existe no Scrapbook. Sem essa
    condicao, 'flower' casava com 'flower_withered' -- outra planta, a que da
    cutgrass -- e o plano B mandava colher flor pra fazer corda.
    """
    if prefab_visto == fonte:
        return True
    if prefab_visto in (dados_jogo._dados or {}):
        return False
    return fonte.startswith(prefab_visto + "_")


def fontes_de(ingrediente: str) -> dict:
    """prefab -> como se obtem ('gather', 'chop', 'mine', 'attack')."""
    out = {}
    for prefab, e in (dados_jogo._dados or {}).items():
        if ingrediente not in (e.get("deps") or []):
            continue
        tipo = e.get("type")
        if tipo in ("creature", "giant"):
            out[prefab] = "attack"
        elif tipo == "thing":
            trabalho = e.get("workable")
            # Planta de horta: nasce de semente plantada e se colhe madura.
            # No Scrapbook ela so tem workable DIG (arrancar), por isso
            # pumpkin e watermelon ficavam sem fonte nenhuma.
            if e.get("subcat") == "farmplant":
                out[prefab] = "gather"
            elif e.get("pickable"):
                out[prefab] = "gather"
            elif trabalho == "CHOP":
                out[prefab] = "chop"
            elif trabalho == "MINE":
                out[prefab] = "mine"

    # Mais facil primeiro: colher, depois ferramenta, depois briga -- e entre
    # bichos, o de menos vida (o Scrapbook lista gears no bishop e no chefao
    # do mesmo jeito; quem le a lista em ordem alfabetica ia atras do chefao).
    custo = {"gather": 0, "chop": 1, "mine": 1, "attack": 2}

    def chave(kv):
        e = dados_jogo._dados.get(kv[0]) or {}
        gigante = 1 if e.get("type") == "giant" else 0
        try:
            vida = float(e.get("health") or 0)
        except (TypeError, ValueError):
            vida = 0.0
        return (custo.get(kv[1], 3), gigante, vida, kv[0])

    return dict(sorted(out.items(), key=chave))
