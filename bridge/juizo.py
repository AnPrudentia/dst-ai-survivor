"""Juizo: estacoes, lutas, avisos e manutencao, com os numeros do jogo.

Tudo aqui transforma dados que o bot ja tem (snapshot + enciclopedia + livro de
receitas) em frases que um jogador pensaria: "o inverno chega em 3 dias e eu
nao tenho gorro", "tres aranhas: com a lanca eu mato cada uma em 3 golpes, mas
sem armadura aguento 5 golpes delas -- arriscado", "minha picareta esta em 12%".

Nenhum valor de item, bicho ou receita e escrito aqui. O que e escrito sao as
REGRAS do jogo que nao estao em tabela nenhuma: a ordem das estacoes, o dano
de quem luta sem arma.
"""

from __future__ import annotations

import math

import dados_jogo
import livro

# Ordem das estacoes no DST (sem mod de mundo): outono, inverno, primavera, verao.
PROXIMA = {"autumn": "winter", "winter": "spring", "spring": "summer", "summer": "autumn"}
ESTACAO_PT = {"autumn": "outono", "winter": "inverno", "spring": "primavera", "summer": "verao"}

# Dano de quem bate sem arma (TUNING.UNARMED_DAMAGE).
DANO_SEM_ARMA = 10

# Quantos golpes seus cabem entre dois golpes de um bicho comum. O jogador ataca
# a cada ~0,4 s; aranha, cao e porco a cada 2-3 s. O Scrapbook nao traz o
# periodo de ataque de cada bicho, entao a conta usa 2 -- conservadora.
GOLPES_SEUS_POR_GOLPE_DELE = 2


def _o_que_tenho(snapshot: dict, baus: dict | None = None) -> set:
    eu = snapshot.get("self") or {}
    tenho = {i.get("prefab") for i in eu.get("inventory") or [] if i.get("prefab")}
    tenho |= set((eu.get("equipped") or {}).values())
    for b in (baus or {}).values():
        tenho |= set((b.get("itens") or {}).keys())
    return tenho


# Filtro do MENU DE CRAFT do jogo pra cada estacao. E o jogo dizendo o que
# serve pra cada uma -- a pedra termica esta em INVERNO e VERAO, o
# guarda-chuva em CHUVA. Somado ao criterio da enciclopedia (isolamento,
# impermeabilidade), que cobre o que nao esta no filtro.
FILTRO_DO_MENU = {"winter": "WINTER", "spring": "RAIN", "summer": "SUMMER"}


def _serve_para(estacao: str, prefab: str, receita: dict | None = None) -> bool:
    if receita is not None and FILTRO_DO_MENU.get(estacao) in (receita.get("cats") or []):
        return True
    d = dados_jogo.info(prefab)
    if estacao == "winter":
        return bool(d.get("insulator")) and d.get("insulator_type") != "summer"
    if estacao == "spring":
        return (d.get("waterproofer") or 0) >= 0.2
    if estacao == "summer":
        return bool(d.get("insulator")) and d.get("insulator_type") == "summer"
    return False


def bloco_estacao(snapshot: dict, baus: dict | None = None) -> str:
    mundo = snapshot.get("world") or {}
    agora, faltam = mundo.get("season"), mundo.get("season_days_left")
    if agora not in PROXIMA or not isinstance(faltam, (int, float)):
        return ""
    vem = PROXIMA[agora]
    linhas = [f"ESTACAO: {ESTACAO_PT[agora]}, faltam {int(faltam)} dias pro {ESTACAO_PT[vem]}."]

    o_que = {
        "winter": "INVERNO congela: o ar fica abaixo de zero e o corpo perde vida no frio. "
                  "Precisa de: fogueira (campfire/firepit) onde parar; pedra termica "
                  "(heatrock) pra andar longe do fogo; roupa que aquece; estoque de "
                  "lenha e comida guardada.",
        "spring": "PRIMAVERA chove quase o tempo todo. Molhado derruba a sanidade e "
                  "faz soltar o que esta na mao -- e o WX-78 leva DANO de chuva.",
        "summer": "VERAO superaquece e incendeia o que esta seco. Precisa de algo que "
                  "refresque e de cuidado com fogo perto da base.",
        "autumn": "OUTONO e a estacao amena: hora de juntar estoque.",
    }[vem]
    linhas.append("  " + o_que)

    if vem in ("winter", "spring", "summer"):
        tenho = _o_que_tenho(snapshot, baus)
        ja_tem = sorted(p for p in tenho if _serve_para(vem, p))
        opcoes = []
        for r in (livro.catalogo().get("receitas") or []):
            prod = r.get("p") or r["n"]
            if _serve_para(vem, prod, r) and livro._alcancavel(r):
                # Mais facil primeiro: sem tecnologia antes de SCIENCE2, e menos
                # ingredientes antes de mais. O colete do Bearger aquece mais,
                # mas exige matar um chefao.
                nivel = sum(livro._tech(r).values())
                custo = sum(n for _, n in livro._ing(r))
                ing = ", ".join(f"{n} {a}" for a, n in livro._ing(r))
                opcoes.append((nivel, custo, f"{r['n']} = {ing}"
                               + (f" [{r['tech']}]" if r.get("tech") else "")
                               + f" ({dados_jogo.descrever(prod)})"))
        opcoes = [t for _, _, t in sorted(opcoes)]
        if ja_tem:
            linhas.append("  Voce ja tem: " + ", ".join(ja_tem))
        if opcoes:
            linhas.append("  O livro tem pra isso: " + "; ".join(opcoes[:10]))
        if faltam <= 3 and not ja_tem:
            linhas.append(f"  >>> {int(faltam)} dias e nada pronto: isto vira o objetivo AGORA.")
        elif faltam <= 7 and not ja_tem:
            linhas.append("  >>> Comece a preparar: e o proximo projeto depois do atual.")
    return "\n".join(linhas)


def _meu_dano(eu: dict) -> tuple[float, str]:
    for prefab in (eu.get("equipped") or {}).values():
        dano = dados_jogo.info(prefab).get("weapondamage")
        if isinstance(dano, (int, float)) and dano > 0:
            return float(dano), prefab
    return float(DANO_SEM_ARMA), "sem arma"


def _minha_absorcao(eu: dict) -> tuple[float, str]:
    melhor, nome = 0.0, "sem armadura"
    for prefab in (eu.get("equipped") or {}).values():
        a = dados_jogo.info(prefab).get("absorb_percent")
        if isinstance(a, (int, float)) and a > melhor:
            melhor, nome = float(a), prefab
    return melhor, nome


def avaliar_luta(snapshot: dict, grupo: dict) -> dict | None:
    d = dados_jogo.info(grupo.get("prefab"))
    vida_dele, dano_dele = d.get("health"), d.get("damage")
    if not isinstance(vida_dele, (int, float)) or vida_dele <= 0:
        return None
    try:
        dano_dele = float(str(dano_dele).split("-")[-1]) if dano_dele else 0.0
    except ValueError:
        dano_dele = 0.0

    eu = snapshot.get("self") or {}
    meu_dano, arma = _meu_dano(eu)
    absorve, armadura = _minha_absorcao(eu)
    hp_max = eu.get("hp_max") or 100
    minha_vida = (eu.get("hp") or 0) / 100 * hp_max
    n = max(1, int(grupo.get("n") or 1)) if grupo.get("hostile") else 1

    golpes_para_matar = math.ceil(vida_dele / meu_dano) * n
    golpes_dele = math.ceil(golpes_para_matar / GOLPES_SEUS_POR_GOLPE_DELE)
    dano_por_golpe = dano_dele * (1 - absorve)
    aguento = math.floor(minha_vida / dano_por_golpe) if dano_por_golpe > 0 else 999
    if dano_por_golpe <= 0:
        veredito = "sem risco (ele nao ataca)"
    elif d.get("type") == "giant":
        veredito = "CHEFAO: nao lute"
    elif aguento >= golpes_dele * 3:
        veredito = "ganha com folga"
    elif aguento >= golpes_dele:
        veredito = "arriscado"
    else:
        veredito = "PERDE: fuja ou se equipe antes"
    return {"prefab": grupo.get("prefab"), "n": n, "dist": grupo.get("nearest"),
            "golpes_para_matar": golpes_para_matar, "aguento": aguento,
            "arma": arma, "armadura": armadura, "veredito": veredito,
            "loot": (d.get("deps") or [])[:6]}


def bloco_luta(snapshot: dict) -> str:
    linhas, presas = [], []
    for g in snapshot.get("nearby") or []:
        if not g.get("creature"):
            continue
        a = avaliar_luta(snapshot, g)
        if a is None:
            continue
        if a["veredito"].startswith("sem risco"):
            # Bicho que nao ataca e PRESA: o que importa e o que ele dropa.
            if a["loot"]:
                presas.append(f"  {a['prefab']} a {a['dist']}: presa, mata em "
                              f"{a['golpes_para_matar']} golpes; dropa {', '.join(a['loot'])}")
            continue
        quem = f"{a['prefab']} x{a['n']}" if a["n"] > 1 else a["prefab"]
        linhas.append(
            f"  {quem} a {a['dist']}: voce mata em {a['golpes_para_matar']} golpes ({a['arma']}), "
            f"aguenta {a['aguento']} golpes dele ({a['armadura']}) -> {a['veredito']}"
            + (f"; dropa {', '.join(a['loot'])}" if a["loot"] else ""))
    if not linhas and not presas:
        return ""
    return ("SE FOR BRIGAR (conta com os numeros da enciclopedia e o que voce tem "
            "equipado):\n" + "\n".join((linhas + presas)[:10]))


# Avisos que o personagem da em voz alta (ANNOUNCE_* da tabela de falas). A
# chave e do jogo; aqui so o que ela significa pra quem joga.
SIGNIFICADO_AVISO = {
    "ANNOUNCE_HOUNDS": "uma ONDA DE CAES DE CACA (hound) chega em segundos. Equipe arma e "
                       "armadura, ou corra pra perto de algo que lute junto (porcos, abelhas). "
                       "Sozinho e sem equipamento, a onda mata.",
    "ANNOUNCE_DEERCLOPS": "um CHEFAO (Deerclops) vem ai e destroi estruturas. Afaste-se da base.",
    "ANNOUNCE_CHARLIE": "o ESCURO vai atacar AGORA. Luz imediatamente: tocha na mao ou fogo.",
    "ANNOUNCE_CHARLIE_ATTACK": "o escuro ATACOU. Luz ja, ou morre.",
    "ANNOUNCE_WORMS": "minhocas gigantes por perto (cavernas): saia do lugar.",
    "ANNOUNCE_BEES": "abelhas atacando: afaste-se da colmeia.",
}


def bloco_avisos(snapshot: dict) -> str:
    out = []
    for a in snapshot.get("avisos") or []:
        chave = a.get("aviso")
        sentido = SIGNIFICADO_AVISO.get(chave)
        out.append(f"  ha {a.get('ha')} s voce avisou {chave}" + (f": {sentido}" if sentido else ""))
    return ("AVISOS QUE VOCE MESMO DEU (o jogo te avisa assim):\n" + "\n".join(out)) if out else ""


def bloco_manutencao(snapshot: dict) -> str:
    eu = snapshot.get("self") or {}
    linhas = []
    for prefab, uso in (eu.get("equipped_uso") or {}).items():
        if isinstance(uso, (int, float)) and uso <= 20:
            linhas.append(f"  {prefab} equipado esta em {uso}%: faca outro antes que quebre")
    for item in eu.get("inventory") or []:
        uso, fresco = item.get("uso"), item.get("fresco")
        if isinstance(uso, (int, float)) and uso <= 15:
            linhas.append(f"  {item.get('prefab')} na mochila esta em {uso}%")
        if item.get("edible") and isinstance(fresco, (int, float)) and fresco <= 30:
            linhas.append(f"  {item.get('prefab')} vai estragar logo ({fresco}% fresco): "
                          "coma, cozinhe ou ponha na geladeira")
    return ("DESGASTE E VALIDADE:\n" + "\n".join(linhas[:6])) if linhas else ""


def bloco_pedra(snapshot: dict) -> str:
    """Estado da pedra termica, com o que fazer em cada nivel.

    Mecanismo lido em prefabs/heatrock.lua: a pedra tem 5 niveis relativos ao
    ar em volta (limiares -30, -10, +10, +30) e, carregada, emite -10, 10, 25,
    40 ou 60 graus. Esquenta perto de fogo -- inclusive dentro da mochila --
    e esfria aos poucos longe dele. Cada troca de nivel gasta um pouco dela.
    """
    eu = snapshot.get("self") or {}
    pedras = [i for i in eu.get("inventory") or [] if i.get("prefab") == "heatrock"]
    if not pedras:
        return ""
    nivel = pedras[0].get("calor")
    nome = {1: "congelada", 2: "fria", 3: "neutra (temperatura do ar)",
            4: "quente", 5: "muito quente"}.get(nivel, "?")
    acao = {1: "esfria voce: so serve no verao. Esquente no fogo.",
            2: "ainda esfria: fique perto do fogo ate ela passar do nivel 3.",
            3: "nao aquece nem esfria. Fique perto do fogo ate o nivel 4 ou 5.",
            4: "esta te aquecendo. Pode se afastar do fogo; volte quando cair pra 3.",
            5: "aquecendo bem. E a hora de sair pra trabalhar longe do fogo."}.get(nivel, "")
    uso = pedras[0].get("uso")
    return (f"PEDRA TERMICA na mochila: nivel {nivel}/5, {nome}. {acao}"
            + (f" Desgaste: {uso}% restante." if isinstance(uso, (int, float)) else ""))
