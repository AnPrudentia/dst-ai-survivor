"""O que o jogo sabe sobre cada coisa, lido do proprio jogo.

A fonte e o Scrapbook -- a enciclopedia que o jogador abre dentro do DST
(screens/redux/scrapbookdata.lua, dentro de data/databundles/scripts.zip). Tem
1.883 entradas: quanto cada comida rende de fome/vida/sanidade e em quanto tempo
estraga, a vida e o dano de cada bicho e o que ele dropa, a absorcao de cada
armadura, o dano de cada arma, quanto um guarda-chuva protege da chuva, o que
cada estacao de craft destrava.

Por que daqui e nao de uma tabela escrita a mao: toda tabela escrita a mao
neste projeto acabou errada. A lista de tipos de comida marcava flint como
comida; o prompt afirmava que comida podre nao fazia mal ao WX-78 (faz: -10 de
fome). O Scrapbook e gerado pelo jogo a partir dos prefabs
(d_createscrapbookdata, em debugcommands.lua), entao acompanha cada patch sem
ninguem mexer aqui.

O arquivo e um literal de tabela Lua. scrapbook2json.lua roda ele no `lua` de
verdade e cospe JSON; o resultado fica em cache em dados_jogo.json, refeito
quando o scripts.zip muda (atualizacao do jogo).
"""

from __future__ import annotations

import json
import logging
import os
import shutil
import subprocess
import tempfile
import zipfile

log = logging.getLogger("ai_survivor")

AQUI = os.path.dirname(os.path.abspath(__file__))
CACHE = os.path.join(AQUI, "dados_jogo.json")
CONVERSOR = os.path.join(AQUI, "scrapbook2json.lua")
DENTRO_DO_ZIP = "scripts/screens/redux/scrapbookdata.lua"

SEG_POR_DIA = 480  # TUNING.TOTAL_DAY_TIME: 16 segmentos de 30 s

_dados: dict = {}


def _achar_zip(mod_dir: str | None) -> str | None:
    """scripts.zip mora em <jogo>/data/databundles; o mod, em <jogo>/mods/<mod>."""
    candidatos = []
    if mod_dir:
        jogo = os.path.dirname(os.path.dirname(os.path.abspath(mod_dir)))
        candidatos.append(os.path.join(jogo, "data", "databundles", "scripts.zip"))
    candidatos.append(os.path.expanduser(
        "~/.local/share/Steam/steamapps/common/Don't Starve Together/data/databundles/scripts.zip"))
    for c in candidatos:
        if os.path.isfile(c):
            return c
    return None


def carregar(mod_dir: str | None) -> int:
    """Carrega o Scrapbook. Devolve quantas entradas ficaram disponiveis."""
    global _dados
    zpath = _achar_zip(mod_dir)
    mtime = os.path.getmtime(zpath) if zpath else None

    try:
        with open(CACHE, encoding="utf-8") as fh:
            cache = json.load(fh)
        if cache.get("fonte_mtime") == mtime or zpath is None:
            _dados = cache.get("dados") or {}
            log.info("scrapbook: %d entradas (cache)", len(_dados))
            return len(_dados)
    except (FileNotFoundError, json.JSONDecodeError):
        pass

    if zpath is None:
        log.warning("scrapbook: scripts.zip nao encontrado; o bot vai jogar sem enciclopedia")
        return 0
    if shutil.which("lua") is None:
        log.warning("scrapbook: interpretador `lua` nao instalado; sem enciclopedia")
        return 0

    tmp = tempfile.mkdtemp(prefix="dst_scrapbook_")
    try:
        with zipfile.ZipFile(zpath) as z:
            z.extract(DENTRO_DO_ZIP, tmp)
        fonte = os.path.join(tmp, DENTRO_DO_ZIP)
        saida = subprocess.run(["lua", CONVERSOR, fonte], capture_output=True,
                               text=True, timeout=60, check=True)
        _dados = json.loads(saida.stdout)
    except Exception as exc:
        log.warning("scrapbook: falhou ao converter (%s); sem enciclopedia", exc)
        return 0
    finally:
        shutil.rmtree(tmp, ignore_errors=True)

    with open(CACHE, "w", encoding="utf-8") as fh:
        json.dump({"fonte_mtime": mtime, "dados": _dados}, fh, ensure_ascii=False)
    log.info("scrapbook: %d entradas (extraido de %s)", len(_dados), zpath)
    return len(_dados)


def info(prefab: str | None) -> dict:
    """Entrada do Scrapbook. Se o nome do mundo nao existe la, a variante.

    O mundo chama de 'evergreen' o pinheiro que o Scrapbook so tem como
    'evergreen_tall', 'evergreen_normal'... Sem esta volta, a enciclopedia nao
    dizia nada do pinheiro -- e o bot, com machado na mochila, reacendia a
    fogueira com graveto (15 s) sem saber que o pinheiro da log (45 s).
    """
    nome = prefab or ""
    if nome in _dados:
        return _dados[nome]
    if not nome:
        return {}
    for sufixo in ("_normal", "_tall", "_short"):
        if nome + sufixo in _dados:
            return _dados[nome + sufixo]
    for chave in sorted(_dados):
        if chave.startswith(nome + "_"):
            return _dados[chave]
    return {}


def _num(v) -> str:
    if isinstance(v, float) and not v.is_integer():
        return f"{v:.1f}"
    return str(int(v)) if isinstance(v, (int, float)) else str(v)


def _sinal(v) -> str:
    return ("+" if v >= 0 else "") + _num(v)


def _dias(seg) -> str:
    d = seg / SEG_POR_DIA
    return f"{d:.0f} dias" if d >= 1.5 else f"{d:.1f} dia"


# A dieta de um jogador e FOODGROUP.OMNI (constants.lua:2047). O WX-78 soma
# GEARS (prefabs/wx78.lua:755, eater:SetCanEatGears). Os outros foodtypes que
# aparecem no Scrapbook -- ELEMENTAL (pedra), ROUGHAGE (graveto, grama), WOOD
# -- sao comida de bicho: rock lobster, beefalo, castor. Mostrar "fome +9" num
# graveto seria convidar o bot a mastigar graveto.
DIETA_JOGADOR = {"MEAT", "VEGGIE", "INSECT", "SEEDS", "GENERIC", "GOODIES"}
DIETA_EXTRA = {"wx78": {"GEARS"}}


def dieta(personagem: str | None) -> set:
    return DIETA_JOGADOR | DIETA_EXTRA.get(personagem or "", set())


def descrever(prefab: str | None, personagem: str | None = None) -> str:
    """Uma linha curta com o que importa pra decidir. Vazio se nao ha nada."""
    d = info(prefab)
    if not d:
        return ""
    partes = []
    tipo = d.get("type")

    if "hungervalue" in d and d.get("foodtype") in dieta(personagem):
        partes.append(f"come: fome {_sinal(d.get('hungervalue', 0))} "
                      f"vida {_sinal(d.get('healthvalue', 0))} "
                      f"sanidade {_sinal(d.get('sanityvalue', 0))}")
        if d.get("perishable"):
            partes.append(f"estraga em {_dias(d['perishable'])}")
        cozido = [x for x in d.get("deps") or []
                  if x.startswith("cooked") or x.endswith("_cooked")]
        seco = [x for x in d.get("deps") or [] if x.endswith("_dried")]
        if cozido:
            partes.append(f"no fogo vira {cozido[0]}")
        if seco:
            partes.append(f"no varal vira {seco[0]}")

    if tipo in ("creature", "giant"):
        if d.get("health"):
            partes.append(f"vida {_num(d['health'])}")
        if d.get("damage"):
            partes.append(f"dano {_num(d['damage'])}")
        if d.get("sanityaura") and d["sanityaura"] < 0:
            partes.append("perto dele a sanidade cai")
        loot = d.get("deps") or []
        if loot:
            partes.append("se morrer dropa: " + ", ".join(loot[:6]))
        if tipo == "giant":
            partes.append("CHEFAO")

    if d.get("armor"):
        partes.append(f"armadura {_num(d['armor'])}, absorve "
                      f"{_num(d.get('absorb_percent', 0) * 100)}% do dano")
    if d.get("weapondamage"):
        partes.append(f"arma: dano {_num(d['weapondamage'])}")
    if d.get("finiteuses"):
        partes.append(f"{_num(d['finiteuses'])} usos")
    if d.get("waterproofer"):
        partes.append(f"protege {_num(d['waterproofer'] * 100)}% da chuva")
    if d.get("insulator"):
        quente = d.get("insulator_type") != "summer"
        partes.append(f"{'aquece' if quente else 'refresca'} "
                      f"(isolamento {_num(d['insulator'])})")
    if d.get("dapperness"):
        partes.append(f"sanidade {_sinal(d['dapperness'] * 60)}/min equipado")
    if d.get("fueledmax") and tipo == "item":
        partes.append(f"dura {_dias(d['fueledmax'])} de uso")

    if tipo == "thing":
        if d.get("pickable"):
            partes.append("colhe: " + ", ".join((d.get("deps") or [])[:3]))
        elif d.get("workable") in ("CHOP", "MINE", "DIG"):
            ferramenta = {"CHOP": "axe", "MINE": "pickaxe", "DIG": "shovel"}[d["workable"]]
            loot = ", ".join((d.get("deps") or [])[:4])
            partes.append(f"precisa de {ferramenta}" + (f", da: {loot}" if loot else ""))
        if d.get("subcat") == "craftingstation":
            partes.append(f"estacao de craft: destrava {len(d.get('deps') or [])} receitas")

    if tipo == "thing" and d.get("fueledmax") and d.get("fueledtype1") == "BURNABLE":
        partes.append(f"fogueira: cabe {_num(d['fueledmax'])} s de combustivel")

    if d.get("fuelvalue") and d.get("fueltype") == "BURNABLE":
        partes.append(f"queima por {_num(d['fuelvalue'])} s numa fogueira")

    return "; ".join(partes)


def bloco_conhecimento(snapshot: dict, limite: int = 40) -> str:
    """O que a enciclopedia diz sobre o que o bot carrega e o que ele ve."""
    if not _dados:
        return ""
    personagem = (snapshot.get("self") or {}).get("prefab")
    vistos, linhas = set(), []

    def add(prefab, origem):
        if not prefab or prefab in vistos or len(linhas) >= limite:
            return
        desc = descrever(prefab, personagem)
        if desc:
            vistos.add(prefab)
            linhas.append(f"  {prefab} ({origem}): {desc}")

    eu = snapshot.get("self", {})
    for item in eu.get("inventory") or []:
        add(item.get("prefab"), "mochila")
    for slot, prefab in (eu.get("equipped") or {}).items():
        add(prefab, "equipado")
    for g in snapshot.get("nearby") or []:
        add(g.get("prefab"), f"a {g.get('nearest')}")

    if not linhas:
        return ""
    return ("O QUE A ENCICLOPEDIA DO JOGO DIZ sobre o que voce carrega e ve "
            "(numeros do proprio jogo, nao palpite):\n" + "\n".join(linhas))
