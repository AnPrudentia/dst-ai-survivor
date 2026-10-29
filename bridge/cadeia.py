"""O proximo passo concreto rumo a uma receita, calculado e nao adivinhado.

O Jev decide um passo por vez e nao monta cadeia na cabeca. Com a aula
"researchlab" e nada na mochila, ele ficou 10 minutos alternando entre
explorar, comer e atacar passarinho -- nenhuma opcao dizia que o caminho era:

    researchlab <- log <- cortar pinheiro <- axe <- twigs + flint <- colher

Aqui a cadeia sai dos dados do jogo, sem tabela escrita a mao:
  - receitas e ingredientes: o catalogo (AllRecipes, via livro);
  - de onde vem cada coisa: o Scrapbook (livro.fontes_de);
  - a ferramenta de cada trabalho: workable do Scrapbook (CHOP -> axe...);
  - estacao de craft que destrava a receita: deps das craftingstation;
  - onde as coisas estao: o raio do snapshot e os marcos que ele ja viu.

O planejamento fica no codigo; a escolha entre seguir a cadeia ou cuidar da
fome, do frio, de um perigo, continua com quem decide (Jev ou LLM).
"""

from __future__ import annotations

import dados_jogo
import livro

PROFUNDIDADE = 6
FERRAMENTA = {"CHOP": "axe", "MINE": "pickaxe", "DIG": "shovel"}
VERBO = {"gather": "gather", "chop": "chop", "mine": "mine", "attack": "attack"}


class _Ctx:
    def __init__(self, snapshot: dict, marcos: dict | None, rumos: list | None):
        eu = snapshot.get("self") or {}
        self.tenho: dict = {}
        for i in eu.get("inventory") or []:
            if i.get("prefab"):
                self.tenho[i["prefab"]] = self.tenho.get(i["prefab"], 0) + int(i.get("qty") or 1)
        for pf in (eu.get("equipped") or {}).values():
            self.tenho[pf] = self.tenho.get(pf, 0) + 1
        self.perto = {g["prefab"]: g for g in snapshot.get("nearby") or [] if g.get("prefab")}
        self.pode = set((snapshot.get("craft") or {}).get("pode") or [])
        self.marcos = marcos or {}
        self.rumos = rumos or []
        self.receitas = {r["n"]: r for r in livro.catalogo().get("receitas") or []}
        self.produto = {(r.get("p") or n): n for n, r in self.receitas.items()}
        self.estacoes = livro._estacoes()


def serve_de(prefab: str, ferramenta: str) -> bool:
    """goldenaxe e multitool_axe_pickaxe servem de axe; pickaxe NAO serve."""
    if ferramenta == "axe" and prefab.endswith("pickaxe") and "axe_pickaxe" not in prefab:
        return False
    return prefab.endswith(ferramenta) or f"{ferramenta}_" in prefab


def _ferramenta_ok(c: _Ctx, trabalho: str) -> bool:
    nome = FERRAMENTA.get(trabalho)
    return nome is None or any(serve_de(pf, nome) for pf in c.tenho)


def _passo(verbo, alvo, motivo, x=0.0, z=0.0) -> dict:
    return {"action": verbo, "target": alvo, "x": x, "z": z, "say": "", "reason": motivo}


def _obter(c: _Ctx, item: str, n: int, rastro: list, vistos: set):
    """Passo pra conseguir `n` de `item`. None se ja tem ou se nao ha caminho."""
    if c.tenho.get(item, 0) >= n:
        return None
    if item in vistos or len(rastro) > PROFUNDIDADE:
        return None
    vistos = vistos | {item}
    rastro = rastro + [item]
    via = " <- ".join(rastro)

    # 1. Esta solto no chao, no raio: catar.
    g = c.perto.get(item)
    if g and not g.get("creature"):
        return _passo("gather", item, f"{via}: ha {item} a {g.get('nearest')}")

    # 2. Se fabrica (rope, boards, axe...): fabricar, ou ir atras do material.
    receita = c.receitas.get(c.produto.get(item, item))
    if receita is not None and livro._alcancavel(receita):
        p = _fabricar(c, receita, rastro, vistos)
        if p is not None:
            return p

    # 3. Vem do mundo: o que estiver no raio primeiro, depois o que ele ja viu.
    fontes = livro.fontes_de(item)
    def achar(lugar: dict, fonte: str):
        # O mundo chama de "evergreen" o que o Scrapbook lista como
        # "evergreen_normal"/"evergreen_tall": casa pelo nome-base.
        if fonte in lugar:
            return fonte, lugar[fonte]
        for visto, v in lugar.items():
            if livro.casa_fonte(visto, fonte):
                return visto, v
        return None, None

    for perto_primeiro in (True, False):
        for fonte, como in fontes.items():
            nome_visto, achado = achar(c.perto if perto_primeiro else c.marcos, fonte)
            g = achado if perto_primeiro else None
            xz = achado if not perto_primeiro else None
            if (perto_primeiro and not g) or (not perto_primeiro and not xz):
                continue
            if como == "attack":
                continue  # caçar e decisao de risco: fica pra quem decide
            trabalho = dados_jogo.info(fonte).get("workable")
            fonte = nome_visto  # agir sobre o que existe no mundo
            if como in ("chop", "mine") and not _ferramenta_ok(c, trabalho):
                ferramenta = FERRAMENTA[trabalho]
                p = _obter(c, ferramenta, 1, rastro, vistos)
                if p is not None:
                    return p
                continue
            if perto_primeiro:
                return _passo(VERBO[como], fonte, f"{via}: {como} {fonte} a {g.get('nearest')}")
            return _passo("goto", fonte, f"{via}: {fonte} visto em {xz[0]},{xz[1]}", xz[0], xz[1])

    return None


def _fabricar(c: _Ctx, receita: dict, rastro: list, vistos: set):
    nome = receita["n"]
    if nome in c.pode:
        return _passo("build", nome, " <- ".join(rastro) + f": fabricar {nome}")

    # Falta material: o primeiro ingrediente que falta e que tem caminho.
    for ing, n in livro._ing(receita):
        if ing.startswith("decrease_") or ing.endswith("_material"):
            continue
        if c.tenho.get(ing, 0) >= n:
            continue
        p = _obter(c, ing, n, rastro, vistos)
        if p is not None:
            return p

    # Material completo e ainda nao sai: falta a estacao de craft.
    falta_material = any(c.tenho.get(i, 0) < n for i, n in livro._ing(receita)
                         if not i.startswith("decrease_") and not i.endswith("_material"))
    if not falta_material and receita.get("tech"):
        estacoes = c.estacoes.get(nome) or []
        conhecida = next((e for e in estacoes if e in c.perto or e in c.marcos), None)
        if conhecida and conhecida not in c.perto:
            xz = c.marcos[conhecida]
            return _passo("goto", conhecida, " <- ".join(rastro) + f": ir ate {conhecida}", xz[0], xz[1])
        if conhecida:
            return _passo("build", nome, " <- ".join(rastro) + f": fabricar {nome} ao lado de {conhecida}")
        for e in estacoes:
            if e in c.receitas:
                p = _fabricar(c, c.receitas[e], rastro + [e], vistos | {e})
                if p is not None:
                    return p
    return None


def proximo_passo(snapshot: dict, receita_nome: str, marcos: dict | None = None,
                  rumos: list | None = None) -> dict | None:
    """Intent do proximo passo rumo a `receita_nome`, ou explorar se nada se ve.

    O motivo traz a cadeia inteira ("researchlab <- log <- axe <- flint: ...")
    pra quem decide saber POR QUE aquele passo.
    """
    c = _Ctx(snapshot, marcos, rumos)
    receita = c.receitas.get(receita_nome)
    if receita is None:
        return None
    p = _fabricar(c, receita, [receita_nome], {receita_nome})
    if p is not None:
        return p

    # Nada no raio nem na memoria leva ao que falta: andar pra terra nova,
    # dizendo o que se procura.
    if c.rumos:
        faltam = [i for i, n in livro._ing(receita) if c.tenho.get(i, 0) < n] \
            or [f"uma estacao de craft ({', '.join((c.estacoes.get(receita_nome) or ['?'])[:2])})"]
        r = c.rumos[0]
        return _passo("goto", "", f"{receita_nome}: nada por perto da {', '.join(faltam[:3])}; "
                      f"explorando a {r['rumo']}", r["x"], r["z"])
    return None
