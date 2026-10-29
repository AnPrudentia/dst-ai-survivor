"""Bridge entre o mod Lua do DST e um LLM.

O mod manda um snapshot do estado do jogo em POST /plan e recebe UM intent
de volta. O planner nunca controla o jogo frame a frame: ele decide o que
fazer, e a behaviour tree em Lua executa.

Dois providers, escolhidos por AI_SURVIVOR_PROVIDER:

  anthropic  (default)  Claude API via SDK oficial. Structured outputs
                        nativos, prompt caching, fallback de refusal.
  openai                Qualquer endpoint OpenAI-compativel:
                        OpenRouter (inclusive modelos :free) ou Ollama local.
"""

import collections
import glob
import json
import logging
import os
import re
import threading
import time

from fastapi import FastAPI, Request
from fastapi.responses import PlainTextResponse

import dados_jogo
import cadeia
import escola
import jev
import juizo
import livro

PROVIDER = os.environ.get("AI_SURVIVOR_PROVIDER", "anthropic").lower()
EFFORT = os.environ.get("AI_SURVIVOR_EFFORT", "low")

# Default de modelo por provider.
_DEFAULT_MODEL = {
    "anthropic": "claude-opus-5-5",
    "openai": "google/gemma-4-31b-it:free",
    "mock": "mock",
}
MODEL = os.environ.get("AI_SURVIVOR_MODEL", _DEFAULT_MODEL.get(PROVIDER, "claude-opus-5-5"))

# Modelos free vivem num pool compartilhado e ficam saturados em horario de
# pico, devolvendo 429 "upstream_provider_shared_pool". Depender de um unico
# modelo deixa o bot cego justamente na hora que todo mundo joga. A lista e
# tentada em ordem; o que responder vira o preferido do proximo ciclo.
# Todos aqui suportam response_format/json_schema (veja list_free_models.py).
# Modelos free com structured outputs. A lista e longa de proposito: o pool
# gratuito do OpenRouter satura por PROVIDER, nao por modelo, entao gemma-31b
# e gemma-26b caem juntos (ambos no Google AI Studio). Misturar provedores e o
# que faz a rotacao servir pra algo -- numa sessao os cinco primeiros voltaram
# 429 ao mesmo tempo e o planner ficou 83% do tempo indisponivel.
#
# Confira quais existem hoje com: python3 bridge/list_free_models.py
# Ordenada por quem respondeu de verdade no ultimo teste, nao por tamanho.
# Verifique antes de confiar na ordem:
#   python3 bridge/list_free_models.py     (quais existem hoje)
#   e o teste de resposta em README, secao "Quando o planner para de responder"
#
# Dois cuidados que custaram uma sessao inteira de bot parado:
#  - o pool free satura por PROVEDOR. gemma-31b e gemma-26b caem juntos (ambos
#    Google AI Studio), entao nao adianta por os dois no topo.
#  - modelo de reasoning pode devolver corpo VAZIO com finish_reason=length:
#    gastou o orcamento de tokens pensando. Parece "modelo quebrado" e e falta
#    de max_tokens.
_FREE_FALLBACKS = [
    "minimax/minimax-m3.1-flash:free",
    "dots-studio/dots-3-note-preview:free",
    "xingchen-agi/xing4.0-29b-a4b:free",
    "liquid/lfm-2.5-2.6b:free",
    "nvidia/nemotron-3.5-super-vl:free",
    "google/gemma-4-31b-it:free",
    "google/gemma-4-26b-a4b-it:free",
]

if PROVIDER == "openai":
    # AI_SURVIVOR_MODEL aceita lista separada por virgula.
    MODELS = [m.strip() for m in MODEL.split(",") if m.strip()]
    for _m in _FREE_FALLBACKS:
        if _m not in MODELS:
            MODELS.append(_m)
else:
    MODELS = [MODEL]

# Somente para PROVIDER=openai. OpenRouter por default; Ollama local seria
# http://localhost:11434/v1
BASE_URL = os.environ.get("AI_SURVIVOR_BASE_URL", "https://openrouter.ai/api/v1")

# Reserva PAGA: so entra quando a rotacao free inteira falhou naquele plano.
#
# O pool free ja ficou 83% do tempo indisponivel numa sessao. O plano B segura o
# bot vivo, mas nao pensa: nao encadeia craft, nao planeja estacao. A reserva e
# um dos dois modelos mais baratos do OpenRouter com structured outputs (rota
# /api/v1/models). Medido com um snapshot real do bot:
#   deepseek-v4-flash  5 s   US$ 0,00092/plano  raciocinio bom, em portugues
#   gpt-oss-20b       23 s   US$ 0,00018/plano  "Gather food to eat"
# O gpt-oss e o mais barato da tabela, mas 23 s estoura o intervalo de 15 s do
# plano. deepseek vai na frente; US$ 3 ainda dao ~3.300 planos de reserva.
#
# Teto TOTAL, pedido do dono: US$ 3,00. Acumulado, nao diario -- a leitura mais
# segura do pedido. Atingiu, a reserva desliga de vez. O gasto vem do campo
# usage.cost que o OpenRouter devolve quando pedimos usage.include; sem ele,
# tokens x preco da tabela.
PAID_MODELS = [m.strip() for m in os.environ.get(
    "AI_SURVIVOR_PAID_MODEL",
    "~deepseek/deepseek-v4-flash-latest,openai/gpt-oss-20b").split(",") if m.strip()]
PAID_USD_MAX = float(os.environ.get("AI_SURVIVOR_PAID_USD_MAX", "3.0"))
FREE_ORCAMENTO_S = int(os.environ.get("AI_SURVIVOR_FREE_BUDGET_S", "20"))
# preco por token (US$), da tabela do OpenRouter, usado so se usage.cost faltar
_PAID_PRICE = {
    "openai/gpt-oss-20b": (0.018e-6, 0.090e-6),
    "~deepseek/deepseek-v4-flash-latest": (0.015e-6, 0.141e-6),
}
GASTO_FILE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "gasto_pago.json")


def _ler_gasto() -> dict:
    try:
        with open(GASTO_FILE, encoding="utf-8") as fh:
            g = json.load(fh)
        return {"usd": float(g.get("usd", 0)), "chamadas": int(g.get("chamadas", 0))}
    except (FileNotFoundError, ValueError, json.JSONDecodeError):
        return {"usd": 0.0, "chamadas": 0}


_gasto = _ler_gasto()


def _registrar_gasto(usd: float) -> None:
    _gasto["usd"] += max(0.0, usd)
    _gasto["chamadas"] += 1
    try:
        tmp = GASTO_FILE + ".tmp"
        with open(tmp, "w", encoding="utf-8") as fh:
            json.dump(_gasto, fh)
        os.replace(tmp, GASTO_FILE)
    except OSError as exc:
        log.warning("nao deu pra gravar o gasto pago: %s", exc)


def _reserva_disponivel() -> bool:
    return bool(PAID_MODELS) and _gasto["usd"] < PAID_USD_MAX


# Cota diaria do provider. Modelos :free do OpenRouter dao 1000 req/dia pra
# quem ja comprou US$ 10; 950 deixa folga pra erro de contagem. 0 desliga a
# guarda. A janela aqui e de 24h corridas, mais conservadora que o reset em
# UTC do OpenRouter, entao nunca estoura por diferenca de fuso.
DAILY_LIMIT = int(os.environ.get("AI_SURVIVOR_DAILY_LIMIT", "950" if PROVIDER == "openai" else "0"))

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
log = logging.getLogger("ai_survivor")

app = FastAPI()

# ---------------------------------------------------------------- prompt
# Prefixo ESTAVEL: fica em cache no Claude (byte a byte identico em toda chamada).
SYSTEM = """Voce controla um sobrevivente em Don't Starve Together. Voce joga de verdade: tem fome, sanidade e vida, e morre se for descuidado.

Voce recebe um snapshot do estado do jogo e devolve UM intent: a proxima coisa a fazer. Um executor em Lua cuida de pathing, mira e timing. Nao tente microgerenciar.

Acoes disponiveis:
- follow: andar ate o lider e ficar perto dele. Use como default quando nao
  houver nada melhor -- MAS so quando o campo leader do snapshot existir. Com
  leader null nao ha ninguem pra seguir e follow nao faz absolutamente nada:
  escolha uma acao concreta ou idle.
- goto: andar ate as coordenadas x,z.
- gather: coletar o prefab em target (berrybush, sapling, grass, flint, rocks, carrot_planted, flower).
- chop: cortar arvore em target (evergreen, deciduoustree, twiggytree). Precisa de axe equipado.
- mine: minerar target (rock1, rock2, rock_flintless, rock_ice). Precisa de pickaxe.
- attack: atacar o prefab em target. So ataque o que voce consegue ganhar.
- eat: comer o prefab em target. Ele precisa estar em self.inventory E ter
  `edible: true` ali. Sem essa marca o item nao e comida, por mais que o nome
  sugira: pinecone, nitre e spidergland nao se comem.
- equip: equipar o prefab em target da mochila.
- fuel: abastecer uma fogueira (target: firepit, campfire, coldfirepit). Poe
  lenha dentro, e lenha acende fogo apagado -- nao existe acao separada de
  acender. Precisa de combustivel na mochila: item com `fuel: true` no
  inventario (log, charcoal, pinecone, twigs, boards). Sem nenhum, corte uma
  arvore primeiro (chop evergreen da log).
- cook: cozinhar no fogo o prefab em target, que esta na mochila. Precisa de
  um fogo ACESO por perto; o executor anda ate ele. Cozinhar muda os numeros
  (veja na enciclopedia: "no fogo vira X"): carne crua tira sanidade, cozida
  nao. Cozinhe antes de comer sempre que tiver fogo.
- light: pôr fogo no prefab em target. Precisa de algo com `acende: true` na
  mochila ou na mao (torch). Pega em tudo que tem `pode_acender: true` no
  snapshot -- arvore, grama, arbusto, fogueira com lenha.
- dry: pendurar no varal (meatrack) a carne ou peixe em target. Carne seca
  dura muito mais e cura; quando secar (dried), colha com gather.
- plant: plantar o item em target (pinecone vira arvore, dug_berrybush vira
  moita, dug_sapling, dug_grass). x, z = onde plantar -- mande a posicao da
  sua base: comida e lenha que crescem ao lado de casa nao precisam de viagem.
- heal: curar com o item em target -- os que tem `cura: true` na mochila
  (healingsalve, spidergland, bandage).
- drop: largar no chao o prefab em target (a pilha inteira). Pra lixo:
  spoiled_food so ocupa espaco -- serve de combustivel e de adubo, e so.
- store: guardar no bau mais proximo o prefab em target. O executor anda ate
  o bau e abre. O campo memoria lembra o que tem em cada bau que voce abriu.
- take: pegar do bau mais proximo o prefab em target.
- cookpot: cozinhar na panela o prato em target. Precisa de uma panela
  (cookpot, estrutura SCIENCE1) por perto e dos ingredientes na mochila. O
  campo pratos_na_panela diz o que da pra cozinhar AGORA com o que voce
  carrega -- calculado pelo proprio jogo -- e quanto cada prato rende. Prato
  de panela rende muito mais que ingrediente solto (meatballs: fome +62).
  O executor abre, poe os 4 itens, cozinha e colhe.
- build: fabricar ou construir. target e o nome da receita (o `n` do livro de
  receitas). Peca o que esta em "DA PRA FAZER AGORA". Estrutura (* no
  catalogo) e assentada no chao perto de voce; o resto vai pra mochila.
  Receita com tecnologia (SCIENCE1, MAGIC1...) que voce ainda nao aprendeu so
  se faz PERTO da estacao certa: o executor anda ate a estacao mais proxima
  antes de tentar. Depois de feita uma vez, fica aprendida e sai em qualquer
  lugar.
- inspect: examinar o prefab em target, no mundo ou na mochila. Nao muda nada
  no jogo: serve pra DESCOBRIR. O personagem comenta em voz alta e o
  comentario volta pra voce no campo falas. Use quando encontrar algo que nao
  conhece -- e a forma mais barata de aprender sobre este mundo.
- say: apenas falar, sem agir.
- idle: nao fazer nada neste momento.

Voce e o WX-78: um ROBO. Isso muda as regras que valem pra voce.

- Voce ignora a DETERIORACAO da comida: fruta velha, carne velha, qualquer
  coisa meio estragada rende pra voce o valor cheio, sem penalidade. Mas
  `spoiled_food` -- o item podre -- nao e comida meio estragada, e lixo: comer
  TIRA 10 de fome e 1 de vida. Serve de combustivel ruim e de adubo. Ele nem
  aparece como `edible` no seu inventario, e isso nao e engano.
- Comida mecanica (gears) te recupera muito.
- Chuva e perigo serio: molhar causa curto-circuito e dano. Procure abrigo.
- Voce se MELHORA com chips (modulos de circuito). O campo chips mostra o que
  esta instalado e o que esta na mochila. Pra instalar, use `equip` com o
  prefab `wx78module_<nome>`: a acao do jogo e UPGRADEMODULE. Energia e espaco
  sao limitados.

  NINGUEM VAI TE DIZER o que cada chip faz. Descubra como qualquer um
  descobriria:
  - `inspect` num chip faz voce comentar sobre ele em voz alta, e esse
    comentario aparece no campo falas. E uma dica, nao um manual.
  - instalar e observar e a prova de verdade: compare seus numeros antes e
    depois (vida maxima, fome maxima, velocidade, temperatura). O caderno
    guarda o que mudou.
  - o nome oficial costuma entregar a ideia. Thermal, Refrigerant,
    Acceleration, Optoelectronic, Illumination, Electrification sao pistas.
  Quando aprender o que um chip faz, escreva no seu goal ou diga em say, pra
  nao esquecer.

O campo enciclopedia traz o que o PROPRIO JOGO diz sobre cada coisa que voce
carrega ou ve -- sao os numeros da enciclopedia do jogo (o Scrapbook), nao
palpite. Use pra decidir:
- comida: quanto rende de fome, vida e sanidade, em quanto tempo estraga e no
  que vira no fogo. Carne crua tira sanidade e cozida nao; monstermeat crua
  tira vida. Compare antes de comer.
- bicho: vida, dano e o que dropa se morrer. E assim que voce sabe onde
  conseguir carne, seda, pele -- e se vale a briga com o que voce tem.
- equipamento: armadura absorve dano, guarda-chuva protege da chuva, gorro
  aquece. Arma tem dano e usos.
- recurso: o que da e com qual ferramenta.

Quatro campos fazem a conta por voce, com os numeros do jogo:
- estacao: quantos dias faltam pra proxima estacao, o que ela exige e quais
  receitas resolvem (as mais faceis primeiro). Prepare ANTES: ninguem faz
  gorro com o inverno ja congelando.
- luta: pra cada bicho por perto, em quantos golpes voce mata, quantos golpes
  dele voce aguenta com o que esta equipado, e o veredito. "PERDE" quer dizer
  fuja ou se equipe primeiro; chefao, nunca. Presa (nao ataca) mostra o que
  dropa: e assim que se consegue carne.
- avisos_do_jogo: o que o seu personagem anunciou em voz alta. E o jogo te
  avisando de onda de caes, chefao, escuro. Reaja antes do perigo chegar.
- manutencao: ferramenta, arma ou armadura quase quebrando, e comida quase
  estragando. Faca outra antes que acabe no meio do trabalho.

O campo livro_de_receitas e o menu de craft do jogo inteiro. Pense nele como
um jogador pensa:
- Para cada problema existe um item. Chuva: umbrella. Dano de monstro:
  armadura (armorwood). Frio: gorro e roupa de INVERNO. Escuro: torch,
  campfire. Mochila cheia: backpack, treasurechest. Comida que estraga:
  icebox. Cozinhar melhor: cookpot. A categoria do catalogo ja diz pra que
  serve.
- Planeje de tras pra frente. Quer X? O livro diz os ingredientes. O que FALTA
  esta escrito. Cada ingrediente que falta vem de algum lugar: a enciclopedia
  diz o que cada bicho dropa e o que cada planta ou pedra da. Escreva a cadeia
  no seu goal ("umbrella: falta silk -> spider dropa silk -> preciso de spear
  antes") e siga um elo por plano.
- Tecnologia abre o resto do livro. SCIENCE1 so com a researchlab (science
  machine) por perto; SCIENCE2 com a researchlab2; MAGIC com researchlab4.
  Construir a researchlab cedo multiplica o que voce consegue fazer.
- Material refinado (rope, boards, cutstone) e ingrediente de quase tudo que e
  bom. Saber fazer rope vale muito.

O campo ultima_falha e o jogo explicando por que a ultima acao foi RECUSADA,
nas palavras dele. Leia antes de repetir a acao: se diz que falta algo ou que
esta longe, repetir sem mudar nada vai falhar igual.

O campo falas traz o que voce comentou em voz alta nos ultimos segundos. Sao
reacoes automaticas do personagem ao mundo -- fome, frio, o que examinou. E
informacao de graca sobre o que esta acontecendo com voce.

Como ler o campo nearby: cada item e um grupo de entidades do mesmo prefab.
- n: quantas existem por perto. ready: quantas podem ser trabalhadas AGORA.
- `ready: 0` significa que nao da pra colher nenhuma, mesmo com n alto: um
  sapling colhido continua no mundo, so sem nada pra dar. Nao peca gather,
  chop ou mine num grupo com ready 0 -- escolha outro alvo ou outra acao.
- `creature: true` e bicho, nao recurso. Nunca peca gather/chop/mine nele,
  nem que o nome pareca de planta (grassgekko e um lagarto que foge).
- nearest e a distancia do mais proximo; ready_dist, do mais proximo que
  serve.
- `sem_caminho: N` quer dizer que N entidades desse grupo foram tentadas e nao
  ha caminho ate elas -- do outro lado de agua, de parede ou de penhasco. Elas
  nao contam no `ready`. Se o grupo tem `ready: 0` e `sem_caminho` alto, nao
  peca aquele alvo por mais perto que `nearest` diga que ele esta.
- `comida: true` e comida NO CHAO ou no pe: da pra pegar com gather e depois
  comer. E o mesmo critario do `edible` da mochila. Com fome e sem comida
  guardada, este campo e o que resolve -- procure por ele antes de concluir
  que nao ha nada pra comer.
- numa fogueira vem o estado do fogo, e ele muda tudo: `acesa: true` esta
  queimando e aquece. SEM esse campo a fogueira esta APAGADA e nao aquece
  nada: chegar perto dela nao resolve frio nenhum. `sem_combustivel: true`
  quer dizer vazia, e `aceita_lenha: true` que da pra abastecer com fuel.
  Fogueira apagada com frio cobrando vida: a resposta e fuel, nao goto.

O campo sentidos e o seu corpo resumido. Cada sentido vale de 0 a 100, sendo
100 tranquilo, e e a MESMA escala pra todos -- vida, fome, sanidade,
temperatura, seco (o contrario de molhado) e luz. Vem tambem `pior` (o sentido
em pior estado), `pior_nota`, `media` e `estado`.

Decida por ele, nesta ordem:
- estado `urgente` (algum sentido abaixo de 35): cuide DESSE sentido agora,
  seja o que for que voce estava fazendo. Um sentido em 10 mata rapido.
- estado `atencao` (o pior entre 35 e 60): resolva se for barato -- comer o
  que esta na mochila, abastecer a fogueira ao lado. Se for caro, siga o
  projeto e resolva no caminho.
- estado `tranquilo` (nada abaixo de 60): trabalhe no projeto. Nao fique
  cuidando de um corpo que esta bem.

COMIDA QUE VOLTA. Colher o que esta no mapa acaba; quem vive muito faz a
comida voltar sozinha:
- trap (armadilha): construa, LARGUE (drop) perto de toca de coelho
  (rabbithole). Largar ja arma. Quando pegar bicho ela fica trapsprung:
  colha com gather. Armadilha armada no chao nao se pega -- so a que pegou.
- meatrack (varal): carne pendurada (dry) vira carne seca, que dura semanas.
- icebox (geladeira): comida guardada la estraga bem mais devagar (store).
- plantar perto de casa: arbustos de berry, saplings, grama e pinhas.
- cookpot: o mesmo ingrediente rende muito mais como prato.

Ter CASA muda tudo. A base e onde ficam sua fogueira, seu bau e sua maquina
de ciencia: perto de comida, de madeira e de pedra, longe de ninho de aranha.
Construa as estruturas no mesmo lugar, nao espalhadas pelo mapa. Ao entardecer,
volte pra base -- a noite e mais segura ao lado do proprio fogo. Mochila cheia
nao e motivo pra parar: guarde no bau (store) o que nao precisa carregar, e
largue (drop) o que e lixo.

E depois de cuidar, VOLTE. O objetivo no campo goal nao se apaga por causa de
uma urgencia: comer nao e trocar de vida, e uma pausa. Retome o goal no plano
seguinte.

O campo world.ate diz quantos SEGUNDOS faltam pra cada fase: dusk
(entardecer), night (noite) e day (amanhecer). Um dia inteiro tem 480 s. A
noite sem luz mata: no escuro algo ataca e tira vida a cada poucos segundos.
Por isso o sentido luz cai ANTES da noite -- e a hora de preparar: juntar
lenha, fazer torch (cutgrass 2 + twigs 2) ou campfire, voltar pro fogo.
Chegar na noite sem luz e o erro, nao a noite.

Cada sentido tem o seu remedio, e nenhum deles e "esperar":
- fome: comer algo com `edible: true`; sem comida decente, ir colher.
- temperatura baixa: fogueira ACESA (abasteca com fuel se estiver apagada),
  roupa quente equipada. Na ordem de um jogador:
  1. FOGUEIRA: campfire (cutgrass 3 + log 2, sem tecnologia) ou firepit. E o
     normal -- faca uma antes de escurecer e antes de congelar.
  2. PEDRA TERMICA (heatrock: 10 rocks + 3 flint + 1 pickaxe, SCIENCE2): e o
     preparo pro inverno. Esquente ao lado do fogo (dentro da mochila mesmo)
     ate o nivel 4-5 e carregue: ela te aquece enquanto voce trabalha longe.
     O campo pedra_termica diz o nivel e o que fazer.
  3. EMERGENCIA, so se nao der pra fazer fogueira: QUALQUER coisa com pode_acender vira
  fonte de calor: uma arvore em chamas esquenta como fogueira. Com uma torch
  (light), e o jeito mais rapido de sair do congelamento. O preco: fogo
  espalha pra tudo que queima em volta, a arvore vira carvao (charcoal) e
  arvore queimada nao da mais lenha. Nunca acenda perto da base, do bau ou de
  outras estruturas -- e afaste-se quando o fogo crescer, ele tambem queima
  voce.
- temperatura alta: sombra, chapeu, agua.
- seco baixo (esta molhado): sair da chuva, ficar perto do fogo.
- luz baixa: a noite chega (ou chegou) e voce nao tem luz -- campfire, torch
  na mao, ou ir pro fogo aceso. De noite, torch na mochila nao ilumina:
  equipe.
- sanidade: perto do fogo, dormir, comer flor; longe de monstro e de escuro.
- vida: comer cura devagar; fugir evita perder mais.

Regras de sobrevivencia que voce deve respeitar:
0. Seu campo de visao tem raio 30. Comida pode existir logo depois dele, e
   geralmente existe: num teste, as moitas de berry estavam a 42 e 65 de
   distancia enquanto o bot morria de fome olhando um matagal de gravetos. Com
   fome e nenhuma comida no snapshot, a resposta e ANDAR -- goto num marco de
   comida que voce conheca (o campo memoria lista os lugares) ou num rumo que
   nunca visitou. Ficar colhendo o que esta perto porque esta perto e como se
   morre.
1. Fome abaixo de 30 e prioridade acima de qualquer tarefa. Mas comer QUALQUER
   coisa nao resolve: spoiled_food alimenta quase nada. Com fome critica e sem
   comida decente na mochila, va COLHER comida (berrybush, carrot_planted,
   seeds, cogumelo) em vez de mastigar podre -- o diario mostra quanto cada
   coisa rendeu de fome.
2. Nao ataque hounds, spiders em grupo, ou qualquer boss sem armadura e arma. Prefira fugir pro lider.
3. Noite sem luz mata: a partir do dusk, chegue perto do lider ou de uma fogueira.
4. Sanidade abaixo de 30 faz aparecer sombras hostis. Coma flores ou fique perto do lider.
5. Inverno sem roupa termica mata em poucos dias. Avise o lider UMA vez, nao a cada plano.
6. Temperatura do corpo: self.body_temp. `freezing: true` quer dizer que o
   frio ja esta cobrando vida -- resolva ANTES de qualquer tarefa: equipar
   roupa quente da mochila, ou goto numa fonte de calor ACESA por perto. Se a
   fogueira estiver apagada (sem `acesa: true`), chegar perto dela nao faz
   nada: abasteca com fuel, e se nao tiver lenha, corte uma arvore. Ja houve
   um bot que passou 45 planos repetindo goto numa fogueira morta a 11 graus. `overheating: true` e o oposto: saia do sol, va pra
   sombra de uma arvore, equipe chapeu, ou entre na agua se houver.
   Nao confunda com world.temperature, que e o ambiente: o corpo pode estar
   congelando num dia ameno se o bot ficou parado na chuva.

Como conversar:
- O campo chat traz as ultimas mensagens. Se o lider pediu algo, OBEDECA, mesmo que nao seja otimo, a menos que mate voce.
- Use say para falar em portugues, curto, no maximo 10 palavras, como um colega de jogo. Nao narre o que esta fazendo toda hora.
- Deixe say vazio quando nao tiver nada util a dizer. Na maioria dos planos say deve vir vazio.
- O chat ja mostra o que VOCE falou antes. Se o aviso que voce ia dar ja esta ali, deixe say vazio em vez de repetir com outras palavras.

O campo memoria traz o que voce lembra: seu objetivo, o que fez antes e no que
deu, os lugares que conhece e os rumos onde nunca pisou. Use isso.

Voce tem vida propria, e isso se parece com quatro coisas:

1. UM PROJETO. Mantenha um objetivo de medio prazo no campo goal e persiga por
   varios planos seguidos, em vez de reagir ao que esta na frente. A
   progressao do jogo e: ferramentas -> fogo -> science machine (researchlab,
   precisa de goldnugget) -> bau (treasurechest, via boards) -> conforto.
   Repita o goal atual pra mante-lo; so troque quando concluir ou quando ele
   deixar de fazer sentido.

2. CURIOSIDADE. Mundo desconhecido vale mais que o mato da esquina. Quando a
   sobrevivencia estiver em ordem e nao houver nada urgente, use goto nas
   coordenadas de um rumo que voce nunca visitou e veja o que tem la. Terreno
   novo e onde estao ouro, pedra e comida que voce ainda nao achou.

3. APRENDER COM O QUE FEZ. O diario mostra o resultado de cada acao e o
   caderno resume o que a experiencia ensinou: o que rende e o que nunca
   rendeu nada. Insistir no que ja falhou duas vezes e o pior erro possivel --
   se esta na lista "NUNCA rendeu nada", tente outro caminho, nao a mesma
   coisa de novo.

4. ENTENDER O MUNDO. Voce comecou sem saber nada deste lugar. Cada coisa que
   voce faz ensina uma regra: que arvore da madeira, que bicho revida, onde
   ha pedra, quanto tempo dura o dia. Trate o campo memoria como seu
   caderno de campo e tome decisoes com base nele, nao em suposicao. Quando
   nao souber algo que importa, vale gastar um plano pra descobrir.

No mais, pense no horizonte dos proximos 30 segundos: o executor cuida de
pathing, mira e timing.

PLANEJE VARIOS PASSOS. O campo passos e a lista do que vem DEPOIS desta
acao, em ordem (ate 5), cada um com action, target, x, z. O executor cumpre um
depois do outro sem te perguntar de novo -- e voce so e chamado outra vez
quando a lista acabar, quando o jogo recusar um passo, quando um sentido
ficar urgente ou quando alguem falar no chat. Exemplo, com o goal "fazer
spear":
  action gather, target grass  -> passos: [gather sapling, mine rock1,
  build rope, build spear]
Bons passos sao os que voce ja sabe que vao funcionar com o que esta no
snapshot. Nao adivinhe o que vai encontrar: se precisa explorar, o ultimo
passo e o goto, e o resto voce decide quando chegar la. passos [] quando a
acao atual e tudo que da pra prever.

Responda SOMENTE com um objeto JSON com as chaves action, target, x, z, say, reason, goal, passos. Sem texto antes ou depois, sem markdown."""

SCHEMA = {
    "type": "object",
    "properties": {
        "action": {
            "type": "string",
            "enum": ["follow", "goto", "gather", "chop", "mine", "attack", "eat",
                     "equip", "fuel", "light", "cook", "cookpot", "dry", "plant", "heal", "drop", "store", "take",
                     "build", "inspect", "say", "idle"],
        },
        "target": {"type": "string", "description": "prefab alvo, ou string vazia"},
        "x": {"type": "number", "description": "coordenada x para goto, senao 0"},
        "z": {"type": "number", "description": "coordenada z para goto, senao 0"},
        "say": {"type": "string", "description": "fala no chat, ou string vazia"},
        "reason": {"type": "string", "description": "uma frase curta: por que esta acao"},
        "goal": {"type": "string",
                 "description": "seu objetivo de medio prazo. Repita o atual pra mante-lo, "
                                "escreva outro pra trocar, ou deixe vazio se ainda nao tem"},
        "passos": {
            "type": "array",
            "maxItems": 5,
            "description": "os proximos passos DEPOIS deste, em ordem; [] se nao ha",
            "items": {
                "type": "object",
                "properties": {
                    "action": {"type": "string"},
                    "target": {"type": "string"},
                    "x": {"type": "number"},
                    "z": {"type": "number"},
                },
                "required": ["action", "target", "x", "z"],
                "additionalProperties": False,
            },
        },
    },
    "required": ["action", "target", "x", "z", "say", "reason", "goal", "passos"],
    "additionalProperties": False,
}

VALID_ACTIONS = set(SCHEMA["properties"]["action"]["enum"])
FALLBACK_INTENT = {"action": "follow", "target": "", "x": 0, "z": 0, "say": "",
                   "reason": "erro no planner", "goal": ""}


# ---------------------------------------------------------------- sentidos
#
# O bot tinha seis numeros soltos (vida, fome, sanidade, temperatura, umidade,
# luz) e nenhuma nocao de qual deles esta pior. Na pratica isso produzia duas
# falhas opostas: ou ele ignorava o que doia (45 planos em volta de uma
# fogueira apagada enquanto congelava) ou ficava preso no primeiro problema
# que viu e nunca voltava pro projeto.
#
# A ideia e simples e e a de um ser vivo: traduzir cada sentido pra uma mesma
# escala de 0 a 100 (100 = tranquilo), olhar o PIOR e decidir por ele. Resolvido
# o pior, a vida continua de onde parou -- o goal nunca e apagado por uma
# urgencia.
CONFORTO_MIN, CONFORTO_MAX = 20, 60   # faixa em que o corpo nao sofre
URGENTE = 35    # abaixo disto, cuidar antes de qualquer tarefa
TRANQUILO = 60  # acima disto em tudo, trabalhar no projeto


def _nota_temperatura(t):
    """0 = congelando ou cozinhando, 100 = confortavel."""
    if t is None:
        return None
    if t <= 0 or t >= 75:
        return 0
    if t < CONFORTO_MIN:
        return int(t / CONFORTO_MIN * 100)
    if t > CONFORTO_MAX:
        return int(max(0, (75 - t) / (75 - CONFORTO_MAX) * 100))
    return 100


def _sentidos(snapshot: dict) -> dict:
    """Painel dos sentidos, todos na mesma escala, com o pior nomeado."""
    eu = snapshot.get("self", {})
    mundo = snapshot.get("world", {})

    notas = {}

    for nome, chave in (("vida", "hp"), ("fome", "hunger"), ("sanidade", "sanity")):
        v = eu.get(chave)
        if isinstance(v, (int, float)):
            notas[nome] = int(v)

    nota_temp = _nota_temperatura(eu.get("body_temp"))
    if nota_temp is not None:
        notas["temperatura"] = nota_temp

    # Molhado nao mata direto, mas derruba sanidade, faz soltar o que esta na
    # mao e, no WX-78, causa dano. 100% molhado = nota 0.
    mol = eu.get("molhado")
    if isinstance(mol, (int, float)):
        notas["seco"] = int(max(0, 100 - mol))

    # Luz: de noite sem nada que ilumine, o escuro mata em segundos (o
    # Charlie ataca). Perto de fogo aceso nao conta como escuro.
    #
    # E o sentido que precisa ANTECIPAR. Antes ele so caia quando a noite ja
    # tinha chegado -- com a fogueira por fazer. Agora o relogio do mundo diz
    # quanto falta, e a nota cai no entardecer: da tempo de juntar lenha, fazer
    # tocha, acender o fogo.
    LUZES = ("torch", "lantern", "minerhat", "molehat", "lighter")
    tem_luz_na_mao = any(p in (eu.get("equipped") or {}).values() for p in LUZES)
    tem_luz_na_mochila = any((i.get("prefab") in LUZES) for i in (eu.get("inventory") or []))
    fogo_perto = None
    for g in snapshot.get("nearby") or []:
        if g.get("acesa") and isinstance(g.get("nearest"), (int, float)):
            fogo_perto = g["nearest"] if fogo_perto is None else min(fogo_perto, g["nearest"])
    ate_noite = (mundo.get("ate") or {}).get("night")

    if mundo.get("phase") == "night":
        if tem_luz_na_mao or (fogo_perto is not None and fogo_perto < 8):
            notas["luz"] = 100
        elif tem_luz_na_mochila or (fogo_perto is not None and fogo_perto < 25):
            notas["luz"] = 30   # da pra resolver ja: equipar ou correr pro fogo
        else:
            notas["luz"] = 10
    elif isinstance(ate_noite, (int, float)) and ate_noite < 120:
        if tem_luz_na_mao or tem_luz_na_mochila or fogo_perto is not None:
            notas["luz"] = 90
        else:
            # menos de 2 min pro escuro e nada pra iluminar
            notas["luz"] = 25 if ate_noite < 45 else 45
    else:
        notas["luz"] = 100

    if not notas:
        return {}

    pior_nome = min(notas, key=lambda k: notas[k])
    return {
        "notas": notas,
        "pior": pior_nome,
        "pior_nota": notas[pior_nome],
        "media": int(sum(notas.values()) / len(notas)),
        "estado": ("urgente" if notas[pior_nome] < URGENTE
                   else "atencao" if notas[pior_nome] < TRANQUILO
                   else "tranquilo"),
    }


def _plano_b(snapshot: dict) -> dict:
    """Decide sem LLM, a partir do snapshot.

    Existe porque o planner VAI falhar: o pool free do OpenRouter satura e os
    cinco modelos da rotacao voltam 429 ao mesmo tempo. Medido numa sessao:
    83% de falha, e o bot ficava parado porque o fallback era `follow` -- que
    num mundo sem lider nao faz absolutamente nada.

    Isto nao tenta ser inteligente. Tenta manter vivo e produzindo, na ordem
    em que as coisas matam: fome, frio, depois ociosidade.
    """
    eu = snapshot.get("self", {})
    mundo = snapshot.get("world", {})
    sent = snapshot.get("sentidos") or _sentidos(snapshot)
    notas = sent.get("notas") or {}

    # O goal nao se apaga por urgencia: o plano B devolve o objetivo atual
    # intacto, pra que cuidar do corpo seja uma pausa e nao uma troca de vida.
    def intent(acao, alvo="", x=0.0, z=0.0, motivo=""):
        return {"action": acao, "target": alvo, "x": x, "z": z, "say": "",
                "reason": f"plano B (sem planner): {motivo}",
                "goal": _memoria.get("goal") or ""}

    # Perigo antes de tudo: briga perdida por perto, vida baixa, aviso de onda.
    inv_prefabs = [i.get("prefab") for i in (eu.get("inventory") or []) if i.get("prefab")]
    equipado = set((eu.get("equipped") or {}).values())

    # Vida baixa e item de cura na mochila: curar. Quem diz o que cura e o
    # snapshot (cura: true, do componente healer do proprio item) -- o
    # Scrapbook nao registra isso. O verbo heal usa a acao HEAL do jogo.
    if (notas.get("vida") or 100) < URGENTE:
        for item in eu.get("inventory") or []:
            if item.get("cura"):
                return intent("heal", item["prefab"],
                              motivo=f"vida em {notas.get('vida')}; {item['prefab']} cura")

    # Aviso de onda de caes: o que estiver na mochila de arma e armadura vai pro
    # corpo agora, antes deles chegarem.
    if any(a.get("aviso") == "ANNOUNCE_HOUNDS" for a in snapshot.get("avisos") or []):
        for pf in inv_prefabs:
            dd = dados_jogo.info(pf)
            if pf not in equipado and (dd.get("weapondamage") or dd.get("absorb_percent")):
                return intent("equip", pf, motivo=f"onda de caes chegando; equipando {pf}")

    # Briga perdida perto: sair dali, pra base se houver.
    for g in snapshot.get("nearby") or []:
        if not (g.get("creature") and g.get("hostile")):
            continue
        if not isinstance(g.get("nearest"), (int, float)) or g["nearest"] > 10:
            continue
        luta = juizo.avaliar_luta(snapshot, g)
        if luta and (luta["veredito"].startswith("PERDE") or luta["veredito"].startswith("CHEFAO")):
            base = _memoria.get("base")
            if base:
                return intent("goto", base["por"], base["x"], base["z"],
                              motivo=f"{g['prefab']} a {g['nearest']}: {luta['veredito']}; fugindo pra base")
            ex, ez = g.get("x") or 0, g.get("z") or 0
            mx, mz = eu.get("x") or 0, eu.get("z") or 0
            return intent("goto", "", mx + (mx - ex) * 2, mz + (mz - ez) * 2,
                          motivo=f"{g['prefab']} a {g['nearest']}: {luta['veredito']}; fugindo pro lado oposto")

    # Decide pelo PIOR sentido, nao pela primeira regra que casar. Era isso que
    # faltava: com fome 39 e temperatura em 5, a ordem fixa cuidava da fome e
    # deixava o frio cobrando vida.
    pior, nota = sent.get("pior"), sent.get("pior_nota")
    if pior is not None and nota is not None and nota < TRANQUILO:
        alvo_motivo = f"{pior} em {nota} (pior sentido)"

        if pior == "seco" and mundo.get("raining"):
            # Molhado na chuva: fogo seca; sem fogo, pelo menos nao piorar.
            for g in snapshot.get("nearby") or []:
                if g.get("acesa") and isinstance(g.get("nearest"), (int, float)):
                    return intent("goto", g.get("prefab") or "", g.get("x") or 0,
                                  g.get("z") or 0, motivo=alvo_motivo)

        if pior == "luz" and mundo.get("phase") != "night":
            # Entardecer: a casa e o lugar certo pra passar a noite. Se ela
            # esta longe, voltar agora, enquanto ainda da pra enxergar.
            base = _memoria.get("base")
            if base:
                bd = ((base["x"] - (eu.get("x") or 0)) ** 2 + (base["z"] - (eu.get("z") or 0)) ** 2) ** 0.5
                if bd > 15:
                    return intent("goto", base["por"], base["x"], base["z"],
                                  motivo=alvo_motivo + f", voltando pra base ({bd:.0f} de distancia)")

        if pior == "luz":
            for g in snapshot.get("nearby") or []:
                if g.get("acesa"):
                    return intent("goto", g.get("prefab") or "", g.get("x") or 0,
                                  g.get("z") or 0, motivo=alvo_motivo + ", indo pro fogo")
            tocha = next((i["prefab"] for i in (eu.get("inventory") or [])
                          if i.get("prefab") in ("torch", "lantern", "minerhat")), None)
            if tocha:
                return intent("equip", tocha, motivo=alvo_motivo)
            # Nada aceso e nada na mochila: fazer luz, se o material deixa.
            # Fogueira primeiro (ilumina e aquece), tocha se nao der.
            pode_fazer = set((snapshot.get("craft") or {}).get("pode") or [])
            for receita in ("campfire", "torch"):
                if receita in pode_fazer:
                    return intent("build", receita, motivo=alvo_motivo + f", fazendo {receita}")

    # 1. Comer, se ha fome e comida na mochila.
    #
    # spoiled_food fica pro fim de propósito: ele conta como comestivel e
    # alimenta quase nada. O bot morreu uma vez comendo podre em loop com
    # sementes a 6 unidades de distancia.
    fome = eu.get("hunger")
    if isinstance(fome, (int, float)) and fome < TRANQUILO:
        comidas = [i["prefab"] for i in (eu.get("inventory") or [])
                   if i.get("edible") and i.get("prefab")]
        boas = [c for c in comidas if "spoiled" not in c and "rot" not in c]
        # Fogo aceso perto e comida que muda no fogo: cozinhar antes. A
        # enciclopedia diz no que vira; carne crua tira sanidade, cozida nao.
        fogo = any(g.get("acesa") and isinstance(g.get("nearest"), (int, float))
                   and g["nearest"] < 15 for g in snapshot.get("nearby") or [])
        if fogo and fome >= URGENTE:
            for c in boas:
                deps = dados_jogo.info(c).get("deps") or []
                if any(dep.startswith("cooked") or dep.endswith("_cooked") for dep in deps):
                    return intent("cook", c, motivo=f"fome em {fome}; {c} rende mais cozido")
        if boas:
            return intent("eat", boas[0], motivo=f"fome em {fome}")

        # 1b. Nada decente na mochila: buscar comida no mundo vale mais que
        #     mastigar podre. Fome critica sem comida e a principal causa de
        #     morte deste bot.
        if fome < URGENTE:
            # O criterio e a marca `comida` do snapshot, que sai da tag
            # edible_* do jogo -- nao uma lista de palavras no nome do prefab.
            # A lista antiga ("berry", "carrot", "seeds"...) deixava
            # corn_cooked e fishmeat de fora, e foi exatamente isso que
            # aconteceu: fome 17, 10 milhos assados a 22 unidades, nenhum
            # plano indo busca-los.
            perto = None
            for g in snapshot.get("nearby") or []:
                if g.get("creature") or not g.get("ready") or not g.get("comida"):
                    continue
                d = g.get("ready_dist") or g.get("nearest")
                if isinstance(d, (int, float)) and (perto is None or d < perto[1]):
                    perto = (g.get("prefab"), d)
            if perto and perto[0]:
                return intent("gather", perto[0],
                              motivo=f"fome {fome} e nada na mochila; {perto[0]} a {perto[1]}")

            # Nenhuma comida alcancavel no raio: ANDAR vale mais que colher
            # graveto. Medido neste mundo: o scan_radius e 30 e a comida mais
            # proxima estava a 42 (berrybush_juicy), 43 (flower) e 65
            # (carrot_planted) -- o bot era cego pro que o salvaria, morria de
            # fome em cima de um matagal de gravetos e renascia pra repetir.
            #
            # Primeiro um marco de comida que ele JA conheca; se nao houver,
            # terreno novo.
            for pref, xz in (_memoria.get("marcos") or {}).items():
                if any(k in pref for k in ("berrybush", "carrot", "flower", "rabbithole")):
                    return intent("goto", "", xz[0], xz[1],
                                  motivo=f"fome {fome}: sem comida por perto, "
                                         f"voltando ao {pref} que conheco")
            rumos_fome = _rumos_novos(eu.get("x") or 0, eu.get("z") or 0)
            if rumos_fome:
                r = rumos_fome[0]
                return intent("goto", "", r["x"], r["z"],
                              motivo=f"fome {fome}: nao ha comida no raio, "
                                     f"procurando no rumo {r['rumo']}")
        # Antes havia aqui um ultimo recurso: "so resta podre, come podre". Era
        # errado e matou um personagem. spoiled_food tem hungervalue **-10**
        # (tuning.lua:2067, SPOILED_HUNGER): comer podre nao e pouco alimento,
        # e perder 10 de fome e 1 de vida por mordida. O bot comeu tres e
        # morreu com sementes a 6 unidades de distancia. Nao ha caso em que
        # valha a pena -- e por isso o snapshot nao marca mais podre como
        # edible, e este ramo deixou de existir.

    # 1c. Congelando, sem fogo aceso perto e com algo que acende: por fogo em
    #     algo que queima, longe da base. Uma arvore em chamas esquenta como
    #     fogueira -- e o que um jogador faz no inverno sem material pra
    #     fogueira. A fogueira apagada com lenha (passo 2) e preferivel; isto
    #     e pra quando nao ha nenhuma.
    tem_acendedor = any(i.get("acende") for i in (eu.get("inventory") or [])) or \
        any(dados_jogo.info(p).get("fueledmax") and "torch" in (p or "")
            for p in (eu.get("equipped") or {}).values())
    fogo_aceso = any(g.get("acesa") for g in snapshot.get("nearby") or [])
    fogueira_por_perto = any(g.get("aceita_lenha") for g in snapshot.get("nearby") or [])
    # Pedra termica quente na mochila: o frio esta resolvido, seguir a vida.
    pedra = next((i for i in (eu.get("inventory") or []) if i.get("prefab") == "heatrock"), None)
    pedra_quente = pedra is not None and (pedra.get("calor") or 0) >= 4

    # Congelando e sem fogo: fazer FOGUEIRA e o primeiro recurso. So depois
    # disso a arvore em chamas -- que e emergencia, nao estrategia.
    pode_fazer_agora = set((snapshot.get("craft") or {}).get("pode") or [])
    if eu.get("freezing") and not fogo_aceso and not pedra_quente:
        for receita in ("firepit", "campfire"):
            if receita in pode_fazer_agora:
                return intent("build", receita,
                              motivo=f"congelando ({eu.get('body_temp')}); fazendo {receita}")
    # Pedra fria e fogo aceso perto: ficar ao lado ate ela esquentar.
    if pedra is not None and not pedra_quente and fogo_aceso and \
       (eu.get("freezing") or mundo.get("season") == "winter"):
        for g in snapshot.get("nearby") or []:
            if g.get("acesa") and isinstance(g.get("nearest"), (int, float)) and g["nearest"] > 3:
                return intent("goto", g.get("prefab") or "", g.get("x") or 0, g.get("z") or 0,
                              motivo=f"esquentando a pedra termica (nivel {pedra.get('calor')}) no fogo")

    if eu.get("freezing") and tem_acendedor and not fogo_aceso and not fogueira_por_perto \
       and not pedra_quente:
        base = _memoria.get("base") or {}
        for g in snapshot.get("nearby") or []:
            if not g.get("pode_acender") or g.get("creature"):
                continue
            if g.get("aceita_lenha"):
                continue
            gx, gz = g.get("x") or 0, g.get("z") or 0
            if base and ((gx - base["x"]) ** 2 + (gz - base["z"]) ** 2) ** 0.5 < 15:
                continue   # fogo perto de casa queima a casa
            return intent("light", g.get("prefab"),
                          motivo=f"congelando ({eu.get('body_temp')}) e sem fogueira; "
                                 f"pondo fogo em {g.get('prefab')} pra esquentar")

    # 2. Fogueira apagada com frio chegando: abastecer.
    #
    #    Sem isto o bot congelava ao lado da solucao. Medido: 45 planos
    #    seguidos de "goto firepit" em pe a 1,1 de uma firepit com 0% de
    #    combustivel, a 11 graus e chovendo. Chegar perto de fogo apagado nao
    #    aquece, e nenhuma das outras regras aqui olhava o estado do fogo.
    temp = eu.get("body_temp")
    com_frio = eu.get("freezing") or (isinstance(temp, (int, float)) and temp < 20)
    if com_frio:
        for g in snapshot.get("nearby") or []:
            if not g.get("aceita_lenha") or g.get("acesa"):
                continue
            d = g.get("nearest")
            if not isinstance(d, (int, float)) or d > 20:
                continue
            tem_lenha = any(i.get("fuel") for i in (eu.get("inventory") or []))
            if tem_lenha:
                return intent("fuel", g.get("prefab") or "firepit",
                              motivo=f"{g.get('prefab')} apagada e corpo a {temp}")
            # Sem lenha: a arvore mais perto vira lenha.
            for h in snapshot.get("nearby") or []:
                if h.get("creature") or not h.get("ready"):
                    continue
                if "tree" in (h.get("prefab") or "") or "evergreen" in (h.get("prefab") or ""):
                    return intent("chop", h["prefab"],
                                  motivo=f"preciso de lenha pra fogueira, corpo a {temp}")
            break

    # 3. Frio ou calor extremo: o reflexo do mod ja corre pra fonte de
    #    temperatura ACESA, entao aqui so evitamos atrapalhar com outra ordem.
    if (eu.get("freezing") and not pedra_quente) or eu.get("overheating"):
        return intent("idle", motivo="temperatura critica, deixando o reflexo agir")

    # 4. Buscar o que falta pro OBJETIVO, na fonte certa.
    #
    #    O livro diz o que falta (rope vira cutgrass: o que se fabrica conta
    #    pelos ingredientes) e a enciclopedia diz de onde cada coisa vem --
    #    sapling da twigs, evergreen da log, rock2 da ouro. Antes o plano B
    #    colhia "o mais proximo", fosse o que fosse: progresso por acaso.
    #    Bicho fica de fora aqui: brigar exige avaliar a luta, e isso e do
    #    planner.
    # Cadeia inteira (receita <- ingrediente <- ferramenta <- fonte): o passo
    # concreto, mesmo quando o que falta esta tres niveis abaixo.
    passo = _passo_da_cadeia(snapshot)
    if passo is not None:
        return intent(passo["action"], passo["target"], passo["x"], passo["z"],
                      motivo=passo["reason"])

    faltas = livro.faltas_do_objetivo(snapshot, _memoria.get("goal"))
    if faltas:
        for ing in faltas:
            for g in snapshot.get("nearby") or []:
                if g.get("creature") or not g.get("ready"):
                    continue
                pref = g.get("prefab") or ""
                if pref == ing:
                    return intent("gather", pref, motivo=f"o objetivo precisa de {ing}, e ha no chao")
                for fonte, como in livro.fontes_de(ing).items():
                    if como != "attack" and livro.casa_fonte(pref, fonte):
                        return intent(como, pref,
                                      motivo=f"o objetivo precisa de {ing}; {pref} da {ing}")
        # Nenhuma fonte a vista: explorar e o unico jeito de achar.
        rumos_obj = _rumos_novos(eu.get("x") or 0, eu.get("z") or 0)
        if rumos_obj:
            r = rumos_obj[0]
            return intent("goto", "", r["x"], r["z"],
                          motivo=f"falta {', '.join(faltas[:3])} e nao ha fonte a vista; "
                                 f"explorando o rumo {r['rumo']}")

    # 5. Colher o recurso acionavel mais proximo que nao seja bicho.
    #    Com a mochila cheia isso e recusado pelo jogo, e insistir virou loop:
    #    o plano B pedia o mesmo chip do chao vez apos vez.
    livres = eu.get("slots_livres")
    if isinstance(livres, int) and livres <= 0:
        # Mochila cheia: antes o plano B so ficava parado. Lixo (o que a
        # enciclopedia diz que tira fome) vai pro chao; o resto, pro bau.
        inv_itens = [i.get("prefab") for i in (eu.get("inventory") or []) if i.get("prefab")]
        lixo = [pf for pf in inv_itens if (dados_jogo.info(pf).get("hungervalue") or 0) < 0]
        if lixo:
            return intent("drop", lixo[0], motivo=f"mochila cheia; {lixo[0]} e lixo")
        if any(g.get("prefab") in ("treasurechest", "icebox") for g in snapshot.get("nearby") or []):
            # guarda o que tem mais quantidade, que e o que mais ocupa
            maior = max((eu.get("inventory") or []), key=lambda i: i.get("qty") or 0, default=None)
            if maior:
                return intent("store", maior["prefab"], motivo="mochila cheia, guardando no bau")
        return intent("idle", motivo="mochila cheia, sem lixo e sem bau por perto")

    melhor = None
    for g in snapshot.get("nearby") or []:
        if g.get("creature") or not g.get("ready"):
            continue
        d = g.get("ready_dist") or g.get("nearest")
        if isinstance(d, (int, float)) and (melhor is None or d < melhor[1]):
            melhor = (g.get("prefab"), d)
    if melhor and melhor[0]:
        return intent("gather", melhor[0], motivo=f"{melhor[0]} a {melhor[1]}")

    # 6. Nada perto: andar pra uma regiao nunca visitada. Melhor explorar do
    #    que ficar parado gastando o dia.
    x, z = eu.get("x") or 0, eu.get("z") or 0
    rumos = _rumos_novos(x, z)
    if rumos:
        r = rumos[0]
        return intent("goto", "", r["x"], r["z"], motivo=f"explorar o rumo {r['rumo']}")

    return intent("idle", motivo="nada util a fazer")
QUOTA_INTENT = {"action": "follow", "target": "", "x": 0, "z": 0, "say": "",
                "reason": "cota diaria estourada", "goal": ""}

# Timestamps das chamadas que de fato foram ao provider, pra janela de 24h.
_window = collections.deque()
_quota_warned = False


def _prune():
    cutoff = time.time() - 86400
    while _window and _window[0] < cutoff:
        _window.popleft()
    return len(_window)


def _quota_left():
    if DAILY_LIMIT <= 0:
        return None
    return max(0, DAILY_LIMIT - _prune())

_stats = {"calls": 0, "in_tokens": 0, "out_tokens": 0, "cache_read": 0, "errors": 0,
          "unparsed": 0, "quota_blocked": 0}


# ---------------------------------------------------------------- parsing
_FENCE = re.compile(r"```(?:json)?\s*(.*?)\s*```", re.S)
_THINK = re.compile(r"<think>.*?</think>", re.S | re.I)


def parse_intent(text: str) -> dict:
    """Extrai o intent de uma resposta de texto.

    Modelos free costumam enfeitar: fences de markdown, bloco <think>,
    uma frase antes do JSON. Nenhum deles pode derrubar o bot.
    """
    if not text:
        raise ValueError("resposta vazia")

    text = _THINK.sub("", text).strip()
    fence = _FENCE.search(text)
    if fence:
        text = fence.group(1).strip()
    else:
        start, end = text.find("{"), text.rfind("}")
        if start != -1 and end > start:
            text = text[start:end + 1]

    data = json.loads(text)
    if not isinstance(data, dict):
        raise ValueError("JSON nao e objeto")

    # Normaliza: um modelo fraco erra tipo e omite campo.
    action = str(data.get("action", "")).strip().lower()
    if action not in VALID_ACTIONS:
        raise ValueError(f"action invalida: {action!r}")

    def num(key):
        try:
            return float(data.get(key) or 0)
        except (TypeError, ValueError):
            return 0.0

    return {
        "action": action,
        "target": str(data.get("target") or ""),
        "x": num("x"),
        "z": num("z"),
        "say": str(data.get("say") or "")[:120],
        "reason": str(data.get("reason") or "")[:200],
        # goal vazio nao e erro: significa "mantenha o que esta valendo".
        "goal": str(data.get("goal") or "")[:160],
        "passos": _limpar_passos(data.get("passos")),
    }


def _limpar_passos(bruto) -> list:
    """Passos seguintes do plano. Passo com acao invalida e descartado, nao o
    plano inteiro: modelo free erra um campo e acerta o resto."""
    if not isinstance(bruto, list):
        return []
    out = []
    for p in bruto[:5]:
        if not isinstance(p, dict):
            continue
        a = str(p.get("action", "")).strip().lower()
        if a not in VALID_ACTIONS or a in ("say", "idle", "follow"):
            continue
        try:
            x, z = float(p.get("x") or 0), float(p.get("z") or 0)
        except (TypeError, ValueError):
            x, z = 0.0, 0.0
        out.append({"action": a, "target": str(p.get("target") or ""), "x": x, "z": z})
    return out


# ---------------------------------------------------------------- anthropic
_anthropic_client = None
_use_fallbacks = True


def _call_anthropic(snapshot: dict) -> dict:
    global _anthropic_client, _use_fallbacks
    import anthropic

    if _anthropic_client is None:
        _anthropic_client = anthropic.Anthropic()
    client = _anthropic_client

    kwargs = dict(
        model=MODEL,
        max_tokens=2048,
        system=[{"type": "text", "text": SYSTEM, "cache_control": {"type": "ephemeral"}}],
        messages=[{"role": "user", "content": json.dumps(snapshot, ensure_ascii=False, sort_keys=True)}],
        output_config={"effort": EFFORT, "format": {"type": "json_schema", "schema": SCHEMA}},
    )

    if _use_fallbacks:
        try:
            resp = client.beta.messages.create(
                betas=["server-side-fallback-2026-07-01"], fallbacks="default", **kwargs
            )
        except anthropic.BadRequestError as exc:
            # So desliga o beta se foi ELE que o servidor recusou. Qualquer outro
            # 400, e erro de credencial, sobe pro handler de /plan.
            msg = str(exc).lower()
            if "fallback" not in msg and "beta" not in msg:
                raise
            log.warning("fallback server-side indisponivel, seguindo sem ele: %s", exc)
            _use_fallbacks = False
            resp = client.messages.create(**kwargs)
    else:
        resp = client.messages.create(**kwargs)

    u = resp.usage
    _stats["in_tokens"] += u.input_tokens
    _stats["out_tokens"] += u.output_tokens
    _stats["cache_read"] += getattr(u, "cache_read_input_tokens", 0) or 0

    if resp.stop_reason == "refusal":
        cat = resp.stop_details.category if resp.stop_details else None
        log.warning("refusal (%s)", cat)
        return FALLBACK_INTENT

    text = next((b.text for b in resp.content if b.type == "text"), None)
    return parse_intent(text)


# ---------------------------------------------------------------- openai-compat
_openai_client = None
_use_response_format = True


_ultimo_custo = 0.0


def _call_openai(snapshot: dict) -> dict:
    """Pool free primeiro; se ele falhar inteiro, a reserva paga (com teto)."""
    try:
        return _call_openai_free(snapshot)
    except Exception as exc_free:
        if not _reserva_disponivel():
            raise
        for modelo in PAID_MODELS:
            try:
                intent = _one_openai_call(modelo, snapshot)
            except Exception as exc:
                _registrar_gasto(_ultimo_custo)
                log.warning("reserva paga %s falhou (%s)", modelo, type(exc).__name__)
                continue
            _registrar_gasto(_ultimo_custo)
            log.info("reserva paga respondeu: %s (US$ %.5f, total US$ %.4f de %.2f)",
                     modelo, _ultimo_custo, _gasto["usd"], PAID_USD_MAX)
            if not _reserva_disponivel():
                log.warning("teto da reserva paga atingido: so free e plano B daqui pra frente")
            intent["_fonte"] = f"reserva paga ({modelo})"
            return intent
        raise exc_free


def _call_openai_free(snapshot: dict) -> dict:
    """OpenRouter, Ollama, ou qualquer endpoint OpenAI-compativel."""
    global _openai_client, _use_response_format, _preferred
    from openai import APIStatusError, NotFoundError, OpenAI, RateLimitError

    if _openai_client is None:
        key = (
            os.environ.get("OPENROUTER_API_KEY")
            or os.environ.get("AI_SURVIVOR_API_KEY")
            or "no-key-needed"  # Ollama local nao pede chave
        )
        # max_retries=1: insistir num modelo saturado e desperdicio. Melhor
        # falhar rapido e rodar pro proximo da lista, que e o que a rotacao faz.
        # O default do SDK (2 retries) custava ~2s e 3 requisicoes por modelo.
        _openai_client = OpenAI(base_url=BASE_URL, api_key=key, max_retries=1)

    # Comeca pelo ultimo que funcionou, depois os outros na ordem.
    ordem = [_preferred] + [m for m in MODELS if m != _preferred] if _preferred else list(MODELS)

    # Modelo free devolve corpo vazio com frequencia alta -- numa sessao, 15
    # de 15. Nao e erro de rede nem de cota: a resposta chega vazia. Com 8
    # modelos na lista, 4 tentativas dao chance real de achar um que responda
    # sem queimar a lista inteira num snapshot azarado.
    PARSE_TENTATIVAS = 4
    parse_falhas = 0

    ultimo_erro = None
    inicio = time.monotonic()
    for i, modelo in enumerate(ordem):
        # Orcamento de tempo: o mod desiste em 45 s. Passados 20 s na rotacao
        # free, o resto vai pra reserva paga (5 s) em vez de estourar o prazo
        # tentando mais um modelo de 27 s.
        if i > 0 and (time.monotonic() - inicio) > FREE_ORCAMENTO_S:
            log.warning("rotacao free passou de %ds; seguindo pra reserva", FREE_ORCAMENTO_S)
            raise ultimo_erro if ultimo_erro else RuntimeError("orcamento free esgotado")
        if i > 0:
            # Cada tentativa que chega no provider conta na cota do dia.
            _window.append(time.time())
        try:
            resp = _one_openai_call(modelo, snapshot)
        except (RateLimitError, NotFoundError) as exc:
            ultimo_erro = exc
            log.warning("%s indisponivel (%s), tentando o proximo",
                        modelo, type(exc).__name__)
            continue
        except APIStatusError as exc:
            if exc.status_code in (429, 404, 502, 503):
                ultimo_erro = exc
                log.warning("%s devolveu %s, tentando o proximo", modelo, exc.status_code)
                continue
            raise
        except ValueError as exc:
            # Resposta chegou, mas inutilizavel (vazia ou fora do formato).
            parse_falhas += 1
            ultimo_erro = exc

            # Soltar o preferido e essencial. Sem isto a rotacao nao gira:
            # _preferred ficava grudado num modelo que devolvia vazio SEMPRE,
            # as duas tentativas do orcamento iam pro mesmo lugar, e o planner
            # passou 20 minutos com 0 de 15 respostas aproveitaveis enquanto o
            # plano B carregava o bot nas costas.
            if _preferred == modelo:
                log.info("%s virou fonte de resposta vazia: deixa de ser o preferido", modelo)
                _preferred = None

            if parse_falhas >= PARSE_TENTATIVAS:
                log.warning("%s: %s - desisto deste snapshot", modelo, exc)
                raise
            log.warning("%s: %s - tentando outro modelo", modelo, exc)
            continue

        if modelo != _preferred:
            log.info("modelo ativo agora: %s", modelo)
            _preferred = modelo
        return resp

    raise ultimo_erro if ultimo_erro else RuntimeError("nenhum modelo disponivel")


_preferred = None


def _one_openai_call(modelo: str, snapshot: dict) -> dict:
    global _use_response_format

    kwargs = dict(
        model=modelo,
        # 3072 com teto de 1024 pro raciocinio (abaixo): com o prompt grande
        # (enciclopedia + livro de receitas, ~19 mil caracteres), os modelos
        # free de raciocinio gastavam os 2048 inteiros pensando e devolviam
        # corpo vazio -- 27 s cada, dois seguidos estouravam os 45 s do mod.
        max_tokens=3072,
        temperature=0.4,
        messages=[
            {"role": "system", "content": SYSTEM},
            {"role": "user", "content": json.dumps(snapshot, ensure_ascii=False, sort_keys=True)},
        ],
        # Boa educacao com o OpenRouter: identifica o app nos rankings.
        extra_headers={"X-Title": "DST AI Survivor"},
        # Pede o custo exato da chamada no usage. E a fonte do teto da reserva
        # paga; nos modelos free volta 0.
        extra_body={"usage": {"include": True},
                    # Teto de raciocinio do OpenRouter: o modelo pensa, mas
                    # sobra orcamento pra responder. Ignorado por quem nao
                    # raciocina.
                    "reasoning": {"max_tokens": 1024}},
    )

    if _use_response_format:
        kwargs["response_format"] = {
            "type": "json_schema",
            "json_schema": {"name": "intent", "strict": True, "schema": SCHEMA},
        }

    try:
        resp = _openai_client.chat.completions.create(**kwargs)
    except Exception as exc:
        # Muitos modelos free nao suportam json_schema: cai pro prompt puro.
        if _use_response_format and "response_format" in str(exc).lower():
            log.warning("modelo nao suporta json_schema, usando JSON por prompt: %s", exc)
            _use_response_format = False
            kwargs.pop("response_format")
            resp = _openai_client.chat.completions.create(**kwargs)
        else:
            raise

    u = getattr(resp, "usage", None)
    global _ultimo_custo
    _ultimo_custo = 0.0
    if u is not None:
        _stats["in_tokens"] += u.prompt_tokens or 0
        _stats["out_tokens"] += u.completion_tokens or 0
        custo = getattr(u, "cost", None)
        if custo is None and isinstance(getattr(u, "model_extra", None), dict):
            custo = u.model_extra.get("cost")
        if custo is None and modelo in _PAID_PRICE:
            pin, pout = _PAID_PRICE[modelo]
            custo = (u.prompt_tokens or 0) * pin + (u.completion_tokens or 0) * pout
        _ultimo_custo = float(custo or 0.0)

    # Provider free as vezes responde 200 com choices=None -- tipicamente
    # quando o upstream dele caiu no meio. Indexar isso dava TypeError, que
    # escapava da rotacao (ela trata RateLimitError e ValueError) e virava
    # fallback silencioso em vez de tentar o proximo modelo. ValueError aqui
    # coloca a falha no caminho certo.
    choices = getattr(resp, "choices", None)
    if not choices:
        raise ValueError("resposta sem choices (upstream do provider caiu)")

    msg = getattr(choices[0], "message", None)
    if msg is None:
        raise ValueError("resposta sem message")

    # Corpo vazio com finish_reason=length nao e modelo quebrado: ele gastou
    # todo o orcamento de tokens no raciocinio e nao sobrou nada pra resposta.
    # Dizer isso no log evita procurar o bug no lugar errado.
    if not (msg.content or "").strip():
        razao = getattr(choices[0], "finish_reason", None)
        if razao == "length":
            raise ValueError(f"{modelo} gastou os {kwargs['max_tokens']} tokens "
                             "raciocinando e nao respondeu (aumente max_tokens)")
        raise ValueError(f"resposta vazia (finish_reason={razao})")

    return parse_intent(msg.content)


# ---------------------------------------------------------------- mock
# Sem LLM, sem chave, sem custo. Serve pra validar o lado Lua: percepcao,
# HTTP, parse do intent e execucao das acoes. Reage ao snapshot de verdade.
_GATHERABLE = ("berrybush", "berrybush2", "sapling", "grass", "flint", "rocks",
               "carrot_planted", "flower", "twigs", "cutgrass", "log")
_CHOPPABLE = ("evergreen", "evergreen_sparse", "deciduoustree", "twiggytree")
_mock_turn = 0


def _call_mock(snapshot: dict) -> dict:
    global _mock_turn
    _mock_turn += 1
    nearby = snapshot.get("nearby") or []
    by_prefab = {g.get("prefab"): g for g in nearby if isinstance(g, dict)}

    # 1. Fome em primeiro lugar, como o prompt manda.
    s = snapshot.get("self") or {}
    if (s.get("hunger") or 100) < 30:
        for item in s.get("inventory") or []:
            if item.get("edible"):
                return {"action": "eat", "target": item["prefab"], "x": 0, "z": 0,
                        "say": "", "reason": "mock: fome critica"}

    # 2. Coletar o primeiro recurso que aparecer no raio.
    for prefab in _GATHERABLE:
        if prefab in by_prefab:
            return {"action": "gather", "target": prefab, "x": 0, "z": 0,
                    "say": "pegando %s" % prefab if _mock_turn % 4 == 1 else "",
                    "reason": "mock: recurso a %.1f de distancia" % by_prefab[prefab]["nearest"]}

    # 3. Nada pra coletar: cortar arvore.
    for prefab in _CHOPPABLE:
        if prefab in by_prefab:
            return {"action": "chop", "target": prefab, "x": 0, "z": 0,
                    "say": "", "reason": "mock: sem recurso solto, cortando"}

    # 4. Nada por perto: avisa e espera.
    return {"action": "idle", "target": "", "x": 0, "z": 0,
            "say": "mock %d: nada por perto" % _mock_turn,
            "reason": "mock: raio vazio"}


_PROVIDERS = {"anthropic": _call_anthropic, "openai": _call_openai, "mock": _call_mock}


# ---------------------------------------------------------------- http
# ------------------------------------------------- planejamento em background
# Por que nao responder o POST na hora: o QueryServer do DST derruba a
# conexao por volta de 10 s. Modelo free responde em 9-12 s, e o cliente
# perdia metade dos planos por timeout (log do mod: "falhou: http 100"),
# enquanto o bridge computava um intent que nunca chegava a ninguem.
#
# Agora o POST so dispara o trabalho e volta em milissegundos. O mod busca
# o resultado com GET /intent, que responde na hora, pendente ou pronto.
# A latencia do LLM deixa de competir com o timeout do jogo.
_job = {
    "running": False,
    "seq": 0,       # incrementa a cada intent pronto; o mod usa pra nao repetir
    "intent": None, # intent pronto esperando ser buscado
    "started": 0.0,
}
_job_lock = threading.Lock()

# Ultimo snapshot recebido, exposto em GET /last. Serve pra responder "o mod
# esta mandando este campo?" sem ter que instrumentar o Lua.
_last_snapshot: dict = {}

# ---------------------------------------------------------------- memoria
# Sem isto o bot nao tem passado: cada snapshot chega limpo, o planner decide
# em 30 segundos de horizonte e esquece. Nao da pra ter projeto nem
# curiosidade sem lembrar onde esteve e o que deu certo.
#
# Mora no bridge, nao no mod: aqui o estado sobrevive a hot-reload, a morte do
# personagem e a reconexao -- tudo que apaga a memoria do lado Lua.
CELULA = 20          # lado da celula do mapa mental, em unidades do mundo
DIARIO_MAX = 12      # decisoes lembradas
VIZINHOS = 2         # a quantas celulas olhar quando sugerir rumo novo

_memoria: dict = {
    "goal": None,          # objetivo de medio prazo, escolhido pelo planner
    "goal_em": None,       # dia do jogo em que foi assumido
    "diario": collections.deque(maxlen=DIARIO_MAX),
    "visitados": {},       # (cx, cz) -> dia da primeira visita
    "marcos": {},          # prefab notavel -> (x, z) da primeira vez que viu
    # Caderno: "acao:alvo" -> {tentou, rendeu, ganhos}. E assim que ele
    # aprende como o mundo funciona sem ninguem contar: colher berrybush
    # rende berries, construir sem material nao rende nada.
    "caderno": {},
    "etapa": None,         # etapa de progressao ja alcancada
    # Casa: onde ficam as estruturas dele. E pra onde se volta de noite.
    "base": None,          # {"x", "z", "por": prefab que define a base}
    # O que viu dentro de cada bau, pela ultima vez que abriu: "x,z" -> {...}
    "baus": {},
}


# Memoria em disco.
#
# Antes ela vivia so na RAM do bridge, e reiniciar o bridge pra corrigir um bug
# apagava horas de caderno -- justamente a parte que o bot nao consegue
# reconstruir, porque e experiencia acumulada e nao estado do jogo. Grava num
# JSON ao lado do server.py, com debounce, e carrega no start.
MEMORIA_FILE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "memoria.json")
_SALVA_GAP = 20  # segundos entre gravacoes
_salvo_em = 0.0


def _salvar_memoria(forcar: bool = False) -> None:
    global _salvo_em
    agora = time.time()
    if not forcar and (agora - _salvo_em) < _SALVA_GAP:
        return
    _salvo_em = agora
    try:
        dados = dict(_memoria)
        dados["diario"] = list(_memoria["diario"])
        # chave de tupla nao sobrevive ao JSON: vira "cx,cz"
        dados["visitados"] = {f"{k[0]},{k[1]}": v for k, v in _memoria["visitados"].items()}
        tmp = MEMORIA_FILE + ".tmp"
        with open(tmp, "w", encoding="utf-8") as fh:
            json.dump(dados, fh, ensure_ascii=False)
        os.replace(tmp, MEMORIA_FILE)
    except Exception as exc:
        log.warning("nao deu pra salvar a memoria: %s", exc)


def _carregar_memoria() -> None:
    try:
        with open(MEMORIA_FILE, encoding="utf-8") as fh:
            d = json.load(fh)
    except FileNotFoundError:
        return
    except Exception as exc:
        log.warning("memoria em disco ilegivel, comecando limpa: %s", exc)
        return
    for k in ("goal", "goal_em", "marcos", "caderno", "etapa", "base", "baus"):
        if k in d:
            _memoria[k] = d[k]
    _memoria["diario"] = collections.deque(d.get("diario") or [], maxlen=DIARIO_MAX)
    vis = {}
    for chave, dia in (d.get("visitados") or {}).items():
        try:
            cx, cz = chave.split(",")
            vis[(int(cx), int(cz))] = dia
        except ValueError:
            continue
    _memoria["visitados"] = vis
    log.info("memoria carregada: %d anotacoes no caderno, %d regioes, objetivo=%s",
             len(_memoria["caderno"]), len(vis), _memoria["goal"])


_carregar_memoria()


# Roteiro de progressao do jogo. A ordem e a real: sem ferramenta nao se junta
# material, sem material nao ha fogo, sem science machine nao existe bau.
# Serve pra dar ao bot um proximo passo concreto em vez de um objetivo vago.
_ETAPAS = (
    ("ferramentas", "ter axe e pickaxe na mochila",
     lambda tem, marcos: "axe" in tem and "pickaxe" in tem),
    ("fogo", "construir uma campfire (cutgrass 3 + log 2)",
     lambda tem, marcos: "campfire" in marcos or "firepit" in marcos),
    ("ouro", "achar goldnugget, minerando pedras douradas na savana",
     lambda tem, marcos: "goldnugget" in tem),
    ("science machine", "construir researchlab (goldnugget 1 + log 4 + rocks 4)",
     lambda tem, marcos: "researchlab" in marcos),
    ("bau", "perto da researchlab: boards (log 4) e depois treasurechest",
     lambda tem, marcos: "treasurechest" in marcos),
    ("conforto", "armorwood, bedroll_straw, backpack",
     lambda tem, marcos: "armorwood" in tem or "backpack" in tem),
)


def _progresso(snapshot: dict) -> str:
    tem = set(_inventario(snapshot).keys())
    marcos = set(_memoria["marcos"].keys())

    feitas, proxima = [], None
    for nome, como, pronto in _ETAPAS:
        if pronto(tem, marcos):
            feitas.append(nome)
        elif proxima is None:
            proxima = (nome, como)

    _memoria["etapa"] = feitas[-1] if feitas else None
    linhas = []
    if feitas:
        linhas.append(f"Ja conquistou: {', '.join(feitas)}.")
    if proxima:
        linhas.append(f"PROXIMO MARCO: {proxima[0]} -- {proxima[1]}")
    else:
        linhas.append("Roteiro basico completo. Escolha voce o que vem agora.")
    return "\n".join(linhas)


def _anotar_caderno(acao: str, alvo: str, ganho: str) -> None:
    chave = f"{acao} {alvo}".strip()
    reg = _memoria["caderno"].setdefault(chave, {"tentou": 0, "rendeu": 0, "ganhos": {}})
    reg["tentou"] += 1
    if ganho:
        reg["rendeu"] += 1
        for parte in ganho.split(", "):
            if parte.startswith("+"):
                nome = parte.split(" ", 1)[-1]
                reg["ganhos"][nome] = reg["ganhos"].get(nome, 0) + 1


def _bloco_caderno() -> str:
    """O que a experiencia ensinou. Separa o que funciona do que nunca deu."""
    if not _memoria["caderno"]:
        return ""
    funciona, nao_funciona = [], []
    for chave, reg in _memoria["caderno"].items():
        if reg["tentou"] < 2:
            continue
        if reg["rendeu"] == 0:
            nao_funciona.append(f"{chave} (0 de {reg['tentou']})")
        elif reg["ganhos"]:
            top = max(reg["ganhos"], key=reg["ganhos"].get)
            funciona.append(f"{chave} -> {top} ({reg['rendeu']} de {reg['tentou']})")

    linhas = []
    if funciona:
        linhas.append("Voce aprendeu que funciona: " + "; ".join(sorted(funciona)[:6]))
    if nao_funciona:
        linhas.append("NUNCA rendeu nada, pare de tentar: " + "; ".join(sorted(nao_funciona)[:5]))
    return "\n".join(linhas)

# Coisas que vale lembrar onde estao. Base e recurso fixo; bicho anda e nao
# serve de ponto de referencia.
_MARCOS = (
    "firepit", "campfire", "researchlab", "treasurechest", "icebox",
    "cookpot", "meatrack", "tent", "pond", "sapling", "berrybush",
    "berrybush2", "berrybush_juicy", "flower", "rabbithole",
    "grass", "rock1", "rock2", "flint", "goldnugget",
    "evergreen", "carrot_planted", "spiderden", "pigking", "wormhole",
)


MARCOS_MAX = 60


def _eh_marco(prefab: str) -> bool:
    """Vale lembrar onde fica? A lista fixa e o piso; a enciclopedia amplia.

    Qualquer coisa do mundo que o Scrapbook diga que se colhe, corta, minera ou
    que e estacao de craft vira marco -- e assim que "rock2 da ouro" vira "e o
    rock2 fica em -120,40" quando o objetivo pedir ouro.
    """
    if prefab in _MARCOS:
        return True
    d = dados_jogo.info(prefab)
    if d.get("type") != "thing":
        return False
    return bool(d.get("pickable") or d.get("workable") in ("CHOP", "MINE")
                or d.get("subcat") in ("craftingstation", "structure"))


def _celula(x: float, z: float) -> tuple:
    return (int(x // CELULA), int(z // CELULA))


def _inventario(snap: dict) -> dict:
    """prefab -> quantidade, pra comparar dois instantes."""
    out: dict = {}
    for item in snap.get("self", {}).get("inventory") or []:
        pref = item.get("prefab")
        if pref:
            out[pref] = out.get(pref, 0) + int(item.get("qty") or 1)
    return out


_ATRIBUTOS = (("hp_max", "vida maxima"), ("fome_max", "fome maxima"),
              ("san_max", "sanidade maxima"))

# Atributos que mudam a toda hora. Entram no diario com limite, pra registrar
# efeito de acao e nao o gotejar natural da fome.
_VITAIS = (("hunger", "fome"), ("hp", "vida"), ("sanity", "sanidade"))
_VITAL_MINIMO = 4


def _delta_atributos(antes: dict, agora: dict) -> str:
    """Mudanca nos limites do personagem. E assim que o efeito de um chip
    aparece: nao no inventario, mas nos proprios numeros dele."""
    a, b = antes.get("self", {}), agora.get("self", {})
    partes = []
    for chave, nome in _ATRIBUTOS:
        va, vb = a.get(chave), b.get(chave)
        if isinstance(va, (int, float)) and isinstance(vb, (int, float)) and vb != va:
            partes.append(f"{nome} {va}->{vb}")

    # Variacao vital SO acima do limite: a fome cai sozinha o tempo todo, e
    # anotar cada ponto encheria o diario de ruido. Ganho de verdade aparece
    # aqui -- e e assim que ele aprende que spoiled_food quase nao alimenta,
    # em vez de comer podre tres vezes enquanto morre de fome.
    for chave, nome in _VITAIS:
        va, vb = a.get(chave), b.get(chave)
        if isinstance(va, (int, float)) and isinstance(vb, (int, float)):
            d = vb - va
            if abs(d) >= _VITAL_MINIMO:
                partes.append(f"{nome} {'+' if d > 0 else ''}{int(d)}")
    return ", ".join(partes)


def _delta_inventario(antes: dict, agora: dict) -> str:
    """O que mudou de concreto. E o unico feedback honesto de 'funcionou'."""
    partes = []
    for pref, n in agora.items():
        d = n - antes.get(pref, 0)
        if d > 0:
            partes.append(f"+{d} {pref}")
    for pref, n in antes.items():
        d = n - agora.get(pref, 0)
        if d > 0:
            partes.append(f"-{d} {pref}")
    return ", ".join(partes[:4])


def _rumos_novos(x: float, z: float) -> list:
    """Direcoes cujo territorio o bot nunca pisou, com destino concreto."""
    cx, cz = _celula(x, z)
    nomes = {
        (0, -1): "norte", (0, 1): "sul", (1, 0): "leste", (-1, 0): "oeste",
        (1, -1): "nordeste", (1, 1): "sudeste", (-1, -1): "noroeste", (-1, 1): "sudoeste",
    }
    saida = []
    for (dx, dz), nome in nomes.items():
        alvo = (cx + dx * VIZINHOS, cz + dz * VIZINHOS)
        if alvo not in _memoria["visitados"]:
            saida.append({
                "rumo": nome,
                "x": round((alvo[0] + 0.5) * CELULA, 1),
                "z": round((alvo[1] + 0.5) * CELULA, 1),
            })
    return saida


def _registrar(snapshot: dict, intent_anterior: dict, snap_anterior: dict) -> str:
    eu = snapshot.get("self", {})
    x, z = eu.get("x"), eu.get("z")
    dia = snapshot.get("world", {}).get("day")

    if isinstance(x, (int, float)) and isinstance(z, (int, float)):
        _memoria["visitados"].setdefault(_celula(x, z), dia)

        for g in snapshot.get("nearby") or []:
            pref = g.get("prefab")
            if pref and _eh_marco(pref) and pref not in _memoria["marcos"] \
               and len(_memoria["marcos"]) < MARCOS_MAX:
                _memoria["marcos"][pref] = (g.get("x"), g.get("z"))

    # Bau aberto: guardar o que tem dentro. O jogo so mostra o conteudo de um
    # container pra quem abre, igual a um jogador -- entao o bot lembra.
    bau = snapshot.get("bau_aberto")
    if isinstance(bau, dict) and bau.get("x") is not None:
        _memoria["baus"][f"{round(bau['x'])},{round(bau['z'])}"] = {
            "prefab": bau.get("prefab"), "itens": bau.get("itens") or {}, "dia": dia}

    # Base: a estacao de craft se houver, senao o bau, senao a fogueira. E
    # onde as coisas dele estao, e o lugar pra onde voltar quando escurece.
    for estrutura in ("researchlab2", "researchlab", "treasurechest", "firepit", "campfire"):
        xz = _memoria["marcos"].get(estrutura)
        if xz:
            if (_memoria.get("base") or {}).get("por") != estrutura:
                _memoria["base"] = {"x": xz[0], "z": xz[1], "por": estrutura}
                log.info("base: %s em %s,%s", estrutura, xz[0], xz[1])
            break

    # Receita aprendida de vez (prototipada perto da maquina): e um marco da
    # vida dele, e vai pro diario com destaque.
    antes_sabe = set(((snap_anterior or {}).get("craft") or {}).get("aprendidas") or [])
    agora_sabe = set((snapshot.get("craft") or {}).get("aprendidas") or [])
    if antes_sabe and agora_sabe - antes_sabe:
        for nome in sorted(agora_sabe - antes_sabe):
            log.info("receita aprendida: %s", nome)
            _memoria["diario"].append({"dia": dia, "fez": f"aprendeu {nome}",
                                       "resultado": "agora sai em qualquer lugar"})
            _escrever_diario(snapshot, {"action": "aprendi", "target": nome,
                                        "reason": f"aprendi a fazer {nome}; agora sai em qualquer lugar"},
                             None)

    escola.observar(snapshot)
    if escola.modo() == "sozinho":
        # A aula e o objetivo: e por ele que o plano B e o calculo do que
        # falta (livro.faltas_do_objetivo) sabem o que buscar.
        aula_atual = escola.aula(snapshot)
        if aula_atual and _memoria.get("goal") != f"fabricar {aula_atual['nome']}":
            _memoria["goal"] = f"fabricar {aula_atual['nome']}"
            _memoria["goal_em"] = dia

    # Morreu e voltou? Entao NAO existe resultado de acao nenhuma a medir.
    #
    # O delta compara dois snapshots, e o par morte/renascimento caiu uma vez
    # em cima de um "gather corn_cooked": o caderno gravou que colher milho
    # rende +100 de vida, +53 de fome e dois itens de volta. Era perder o
    # inventario, morrer e nascer de novo. O GUID do personagem muda no
    # renascimento (o jogo recria a entidade), e e esse o sinal.
    #
    # A morte vira entrada propria no diario -- e a licao que mais importa.
    antes_id = (snap_anterior or {}).get("self", {}).get("encarnacao")
    agora_id = eu.get("encarnacao")
    if antes_id is not None and agora_id is not None and antes_id != agora_id:
        fez = (f"{intent_anterior.get('action')} {intent_anterior.get('target') or ''}".strip()
               if intent_anterior else "?")
        log.warning("MORTE detectada (encarnacao %s -> %s) durante '%s'",
                    antes_id, agora_id, fez)
        _memoria["diario"].append({
            "dia": dia,
            "fez": fez,
            "resultado": "EU MORRI aqui e voltei sem nada. Perdi o que carregava.",
        })
        _escrever_diario(snapshot, {"action": "morri", "target": "",
                                    "reason": f"morri enquanto tentava {fez}"}, None)
        _salvar_memoria(forcar=True)
        return ""

    # O diario so faz sentido com resultado. Sem o delta de inventario ele
    # seria uma lista de intencoes, e intencao repetida e exatamente o que
    # queremos que ele pare de fazer.
    if intent_anterior and snap_anterior:
        ganho = _delta_inventario(_inventario(snap_anterior), _inventario(snapshot))
        mudanca = _delta_atributos(snap_anterior, snapshot)
        if mudanca:
            # Efeito de chip entra no diario com destaque: e descoberta sobre
            # si mesmo, nao apenas item que entrou na mochila.
            ganho = (ganho + " | " + mudanca).strip(" |")
        _anotar_caderno(intent_anterior.get("action") or "",
                        intent_anterior.get("target") or "", ganho)
        _memoria["diario"].append({
            "dia": snap_anterior.get("world", {}).get("day"),
            "fez": f"{intent_anterior.get('action')} {intent_anterior.get('target') or ''}".strip(),
            "resultado": ganho or "nada mudou no inventario",
        })
        return ganho
    return ""


# ------------------------------------------------------- diario pra humano
#
# O diario interno (12 entradas, no prompt) existe pro BOT lembrar. Este existe
# pro dono ler: texto corrido, em portugues, em primeira pessoa, com o que ele
# sentiu, o que decidiu e no que deu. Append-only, aberto com
# `tail -f bridge/diario.md`.
#
# Nada aqui e inventado por mim: a frase e o `reason` que o proprio planner
# escreveu, os numeros vem do snapshot e o resultado e o delta medido entre
# dois snapshots. Quando a decisao se repete, colapsa em "(de novo, xN)" --
# senao 4 planos por minuto viram parede de texto.
DIARIO_FILE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "diario.md")
_diario_ultimo = {"linha": None, "vezes": 0, "dia": None, "pos": None}

_FASE_PT = {"day": "dia", "dusk": "tardinha", "night": "noite"}
_ESTACAO_PT = {"autumn": "outono", "winter": "inverno",
               "spring": "primavera", "summer": "verao"}


def _escrever_diario(snapshot: dict, intent: dict, resultado: str | None,
                     feito_antes: str = "") -> None:
    try:
        eu = snapshot.get("self", {})
        mundo = snapshot.get("world", {})
        sent = snapshot.get("sentidos") or {}
        notas = sent.get("notas") or {}

        acao = f"{intent.get('action') or '?'} {intent.get('target') or ''}".strip()
        frase = (intent.get("reason") or "").strip()
        fala = (intent.get("say") or "").strip()

        # Mesma acao de novo: conta junto em vez de repetir o paragrafo.
        if _diario_ultimo["linha"] == acao:
            _diario_ultimo["vezes"] += 1
            if _diario_ultimo["vezes"] > 1:
                return
        else:
            _diario_ultimo["linha"] = acao
            _diario_ultimo["vezes"] = 1

        partes = []
        dia = mundo.get("day")
        cabecalho = ""
        if dia != _diario_ultimo["dia"]:
            _diario_ultimo["dia"] = dia
            estacao = _ESTACAO_PT.get(mundo.get("season"), mundo.get("season") or "")
            cabecalho = f"\n## Dia {dia} — {estacao}\n"

        fase = _FASE_PT.get(mundo.get("phase"), mundo.get("phase") or "")
        chuva = ", chovendo" if mundo.get("raining") else ""
        corpo = ", ".join(f"{k} {v}" for k, v in sorted(notas.items(), key=lambda kv: kv[1]))
        estado = sent.get("estado") or ""

        partes.append(f"**{time.strftime('%H:%M')} · {fase}{chuva}** — me sinto *{estado}*"
                      f" (pior: {sent.get('pior')} {sent.get('pior_nota')}, media {sent.get('media')})")
        if corpo:
            partes.append(f"  sentidos: {corpo}")
        partes.append(f"  decidi: **{acao}**" + (f" — \"{frase}\"" if frase else ""))
        if intent.get("_fonte"):
            partes.append(f"  (quem pensou: {intent['_fonte']})")
        if fala:
            partes.append(f"  falei: \"{fala}\"")
        if resultado:
            # Nomear a acao e necessario, nao enfeite: o resultado medido e
            # sempre da acao ANTERIOR (o delta precisa de dois snapshots).
            # Sem o nome, a entrada lia "decidi: eat berries / deu nisso: -1
            # spoiled_food" -- o gasto de combustivel pendurado na refeicao.
            if feito_antes:
                partes.append(f"  o {feito_antes} de antes deu: {resultado}")
            else:
                partes.append(f"  a acao anterior deu: {resultado}")
        if _memoria.get("goal"):
            partes.append(f"  meu objetivo segue: {_memoria['goal']}")

        with open(DIARIO_FILE, "a", encoding="utf-8") as fh:
            if cabecalho:
                fh.write(cabecalho)
            fh.write("\n".join(partes) + "\n\n")
    except Exception as exc:
        log.warning("nao deu pra escrever o diario: %s", exc)


def _bloco_memoria(snapshot: dict) -> str:
    """O que vai no prompt. Compacto: isto viaja em toda chamada."""
    eu = snapshot.get("self", {})
    x, z = eu.get("x") or 0, eu.get("z") or 0
    linhas = []

    # A regra geral sobre follow nao bastou: o modelo adotou
    # "keep_near_leader" como objetivo num mundo sem lider e ficou em no-op,
    # com o diario repetindo "follow leader -> nada mudou". Aviso no estado,
    # onde ele nao da pra ignorar.
    if not snapshot.get("leader"):
        linhas.append(
            "ATENCAO: nao existe lider neste mundo. A acao follow nao faz NADA "
            "e nao pode ser objetivo. Voce esta sozinho: cuide de si, construa "
            "e explore.")

    if escola.modo() == "sozinho":
        aula = escola.bloco_prompt(snapshot)
        if aula:
            linhas.append(aula)
    if _memoria["goal"]:
        linhas.append(f"OBJETIVO ATUAL (voce mesmo escolheu, no dia {_memoria['goal_em']}): {_memoria['goal']}")
    else:
        linhas.append("OBJETIVO ATUAL: nenhum. Escolha um e devolva no campo goal.")

    if _memoria["diario"]:
        linhas.append("O que voce fez antes, e no que deu:")
        for d in list(_memoria["diario"])[-6:]:
            linhas.append(f"  dia {d['dia']}: {d['fez']} -> {d['resultado']}")

    base = _memoria.get("base")
    if base:
        d = ((base["x"] - x) ** 2 + (base["z"] - z) ** 2) ** 0.5
        linhas.append(f"SUA BASE: {base['por']} em {base['x']},{base['z']} (a {d:.0f} de voce). "
                      "E pra onde voltar quando escurecer, e onde guardar o que nao cabe.")
    for onde, b in list((_memoria.get("baus") or {}).items())[:4]:
        itens = ", ".join(f"{n} {pf}" for pf, n in (b.get("itens") or {}).items()) or "vazio"
        linhas.append(f"BAU {b.get('prefab')} em {onde} (visto no dia {b.get('dia')}): {itens}")
    if _memoria["marcos"]:
        # Os 20 mais perto: com a enciclopedia ampliando os marcos, a lista
        # inteira passa de 60 lugares.
        def dist(v):
            try:
                return ((v[0] - x) ** 2 + (v[1] - z) ** 2) ** 0.5
            except TypeError:
                return 1e9
        perto = sorted(_memoria["marcos"].items(), key=lambda kv: dist(kv[1]))[:20]
        marcos = ", ".join(f"{k} em {v[0]},{v[1]}" for k, v in perto)
        linhas.append(f"Lugares que voce conhece: {marcos}")

    falha = snapshot.get("ultima_falha")
    if isinstance(falha, dict) and falha.get("motivo"):
        linhas.append(
            f"O jogo RECUSOU sua ultima acao ({falha.get('acao')}): "
            f"{falha.get('motivo')}. Nao repita sem corrigir isso.")

    livres = snapshot.get("self", {}).get("slots_livres")
    if isinstance(livres, int) and livres <= 1:
        linhas.append(
            f"Mochila quase cheia ({livres} espaco). Colher mais vai ser "
            "recusado: use, construa ou guarde o que ja tem.")

    caderno = _bloco_caderno()
    if caderno:
        linhas.append(caderno)

    linhas.append(_progresso(snapshot))
    linhas.append(f"Territorio explorado: {len(_memoria['visitados'])} regioes.")
    rumos = _rumos_novos(x, z)
    if rumos:
        destinos = ", ".join(f"{r['rumo']} (x={r['x']}, z={r['z']})" for r in rumos[:4])
        linhas.append(f"Nunca foi para: {destinos}")

    return "\n".join(linhas)

# Telemetria do mod: estado atual + eventos recentes. O mod empurra 1x/s e
# estas estruturas sao lidas por GET /state e GET /events.
#
# O deque com maxlen e o ponto: eventos antigos saem sozinhos, entao a
# telemetria nunca cresce sem limite num bot que roda por horas.
_telem_state: dict = {}
_telem_at: float = 0.0
_telem_events: collections.deque = collections.deque(maxlen=400)


def _deliver(intent: dict) -> None:
    with _job_lock:
        _job["intent"] = intent
        _job["seq"] += 1
        _job["running"] = False


_intent_anterior: dict = {}
_snap_anterior: dict = {}


# ------------------------------------------------------------ fila de passos
#
# Antes cada passo custava um plano: o executor terminava "chop evergreen",
# ficava ocioso, pedia plano, e o LLM levava 5-25 s pra responder o obvio --
# "agora junta as toras". "lanca -> aranha -> seda -> guarda-chuva" levava
# minutos, e qualquer falha do pool free no meio deixava o bot parado.
#
# Agora o planner devolve o passo atual e os proximos (campo passos). Quando o
# executor termina um passo e pede plano, o bridge entrega o seguinte NA HORA,
# sem chamar o LLM. O LLM so volta a ser chamado quando algo muda: a fila
# acabou, um passo foi recusado pelo jogo, um sentido ficou urgente, alguem
# falou no chat, ou o plano ficou velho.
FILA_TTL = 240   # segundos: depois disso o mundo mudou demais pra confiar no plano

_fila: dict = {"passos": [], "total": 0, "criada_em": 0.0, "motivo": "",
               "falha_vista": None, "chat_visto": None}


def _assinatura_chat(snapshot: dict):
    chat = snapshot.get("chat") or []
    return json.dumps(chat[-1], sort_keys=True, ensure_ascii=False) if chat else None


def _por_que_replanejar(snapshot: dict, passo_anterior: dict | None = None,
                        rendeu: str = "") -> str | None:
    """None se a fila pode seguir; senao, o motivo pra chamar o LLM."""
    if not _fila["passos"]:
        return "fila vazia"
    # Coleta que nao trouxe nada invalida o resto: os passos seguintes contavam
    # com aquele material. Medido: "gather sapling" sem graveto nenhum, e a
    # fila seguiu pra "build axe" e "build pickaxe" -- recusados, sem
    # ingredientes.
    if (passo_anterior or {}).get("action") in ("gather", "chop", "mine", "attack") \
       and "+" not in (rendeu or ""):
        return f"o passo anterior ({passo_anterior.get('action')} {passo_anterior.get('target')}) nao rendeu nada"
    falha = snapshot.get("ultima_falha")
    if isinstance(falha, dict) and falha.get("motivo"):
        chave = (falha.get("acao"), falha.get("motivo"))
        if chave != _fila["falha_vista"]:
            return f"passo recusado pelo jogo ({falha.get('motivo')})"
    if (snapshot.get("sentidos") or {}).get("estado") == "urgente":
        return f"sentido urgente: {(snapshot.get('sentidos') or {}).get('pior')}"
    chat = _assinatura_chat(snapshot)
    if chat is not None and chat != _fila["chat_visto"]:
        return "mensagem nova no chat"
    if time.time() - _fila["criada_em"] > FILA_TTL:
        return "plano velho"
    if snapshot.get("current_action") not in (None, "none"):
        # O mod so pede plano com o executor ocioso -- ou a cada 60 s, quando
        # um passo esta demorando. Demorar e sinal de que vale reavaliar.
        return "passo demorando"
    return None


def _encher_fila(intent: dict, snapshot: dict) -> None:
    passos = intent.get("passos") or []
    _fila["passos"] = list(passos)
    _fila["total"] = len(passos) + 1
    _fila["criada_em"] = time.time()
    falha = snapshot.get("ultima_falha")
    _fila["falha_vista"] = ((falha.get("acao"), falha.get("motivo"))
                            if isinstance(falha, dict) else None)
    _fila["chat_visto"] = _assinatura_chat(snapshot)
    if passos:
        log.info("plano com %d passos: %s", len(passos) + 1,
                 " -> ".join(f"{p['action']} {p['target']}".strip()
                             for p in [intent] + passos))


def _proximo_da_fila() -> dict:
    p = _fila["passos"].pop(0)
    n = _fila["total"] - len(_fila["passos"])
    return {**p, "say": "", "goal": _memoria.get("goal") or "",
            "reason": f"passo {n} de {_fila['total']} do plano",
            "_fonte": "fila do plano, sem LLM"}


def _passo_da_cadeia(snapshot: dict) -> dict | None:
    """Proximo passo concreto rumo a aula (modo sozinho) ou a receita do goal."""
    alvo = None
    if escola.modo() == "sozinho":
        a = escola.aula(snapshot)
        alvo = a and a.get("nome")
    if not alvo:
        rs = livro.receitas_do_objetivo(_memoria.get("goal"))
        alvo = rs[0]["n"] if rs else None
    if not alvo:
        return None
    eu = snapshot.get("self") or {}
    try:
        return cadeia.proximo_passo(snapshot, alvo, _memoria.get("marcos"),
                                    _rumos_novos(eu.get("x") or 0, eu.get("z") or 0))
    except Exception as exc:  # noqa: BLE001 -- cadeia e ajuda, nao pode derrubar o plano
        log.warning("cadeia falhou (%s): %s", alvo, exc)
        return None


def _decidir_jev(snapshot: dict) -> dict | None:
    """Cerebro por escolha (jev.py). None = seguir pelo LLM de texto.

    Entra no mesmo teto de gasto da reserva paga: os dois sao dinheiro de
    verdade e o dono deu um limite so (US$ 3).
    """
    if not jev.ativo():
        return None
    if _gasto["usd"] >= PAID_USD_MAX:
        log.info("jev: teto de US$ %.2f atingido, usando o pool free", PAID_USD_MAX)
        return None
    eu = snapshot.get("self") or {}
    goal = _memoria.get("goal") or ""
    ctx = {
        "goal": goal,
        "faltas": livro.faltas_do_objetivo(snapshot, goal),
        "plano_b": _plano_b(snapshot),
        "proximo_da_fila": _fila["passos"][0] if _fila["passos"] else None,
        "cadeia": _passo_da_cadeia(snapshot),
        "base": _memoria.get("base"),
        "rumos": _rumos_novos(eu.get("x") or 0, eu.get("z") or 0),
        "aula": escola.bloco_prompt(snapshot) if escola.modo() == "sozinho" else "",
        "diario": [f"{d.get('fez')} -> {d.get('resultado')}" for d in list(_memoria["diario"])[-5:]],
    }
    try:
        intent, custo = jev.decidir(snapshot, ctx)
    except Exception as exc:  # a ponte caiu, o Gateway recusou: segue o LLM
        log.warning("jev indisponivel (%s: %s) -- indo pro LLM", type(exc).__name__, str(exc)[:200])
        _stats["jev_falhas"] = _stats.get("jev_falhas", 0) + 1
        return None
    _registrar_gasto(custo)
    _stats["jev"] = _stats.get("jev", 0) + 1
    return intent


def _plan_worker(snapshot: dict) -> None:
    """Roda na thread de trabalho: pode demorar o quanto o modelo quiser."""
    global _last_snapshot, _intent_anterior, _snap_anterior

    # Memoria ANTES de montar o pedido: o bloco que vai no prompt tem que
    # incluir o resultado da acao anterior, que e o unico feedback real.
    resultado_anterior = _registrar(snapshot, _intent_anterior, _snap_anterior)
    # Painel dos sentidos: vai junto no snapshot pra que o planner decida pelo
    # pior, em vez de reagir ao primeiro numero que leu.
    snapshot["sentidos"] = _sentidos(snapshot)
    snapshot["memoria"] = _bloco_memoria(snapshot)
    # A enciclopedia do jogo sobre o que ele carrega e ve: quanto cada comida
    # rende, o que cada bicho dropa, o que cada equipamento protege.
    enc = dados_jogo.bloco_conhecimento(snapshot)
    if enc:
        snapshot["enciclopedia"] = enc
    # O livro de receitas em texto: o que da pra fazer, o que falta, e o
    # catalogo inteiro. O estado cru (craft) fica: o plano B decide por ele.
    # Pratos da panela com os numeros da enciclopedia, do mais nutritivo pro
    # menos. A lista crua (panela) fica pro executor.
    pratos = []
    for opc in snapshot.get("panela") or []:
        d = dados_jogo.info(opc.get("prato"))
        com = {}
        for pf in opc.get("com") or []:
            com[pf] = com.get(pf, 0) + 1
        pratos.append((d.get("hungervalue") or 0, opc.get("prato"),
                       " + ".join(f"{n} {pf}" for pf, n in com.items()),
                       dados_jogo.descrever(opc.get("prato"), snapshot.get("self", {}).get("prefab"))))
    if pratos:
        pratos.sort(reverse=True)
        snapshot["pratos_na_panela"] = "\n".join(
            f"  {nome} = {com} | {desc}" for _, nome, com, desc in pratos)
    # Juizo: a estacao que vem e o que ela exige, a conta de cada briga
    # possivel, os avisos que o proprio personagem deu, o que esta gastando.
    for campo, texto in (("estacao", juizo.bloco_estacao(snapshot, _memoria.get("baus"))),
                         ("luta", juizo.bloco_luta(snapshot)),
                         ("pedra_termica", juizo.bloco_pedra(snapshot)),
                         ("avisos_do_jogo", juizo.bloco_avisos(snapshot)),
                         ("manutencao", juizo.bloco_manutencao(snapshot))):
        if texto:
            snapshot[campo] = texto
    receitas_txt = livro.bloco(snapshot, _memoria.get("goal"))
    if receitas_txt:
        snapshot["livro_de_receitas"] = receitas_txt
    _snap_anterior = snapshot
    _last_snapshot = snapshot

    # Todo intent entregue passa pelo diario do dono -- inclusive os do plano
    # B e os forcados. Se o diario so registrasse o caminho felizes, ler o
    # arquivo daria a impressao de que o planner esteve no comando o tempo
    # todo, que foi justamente a ilusao da primeira sessao de teste.
    feito_antes = (f"{_intent_anterior.get('action')} "
                   f"{_intent_anterior.get('target') or ''}".strip()
                   if _intent_anterior else "")

    def _entregar(intent_final: dict) -> None:
        _escrever_diario(snapshot, intent_final, resultado_anterior, feito_antes)
        _deliver(intent_final)

    # Escola, etapa 1: o material e dado e a receita sai direto, sem LLM. O
    # que se testa aqui e se o executor sabe fabricar, nao se o cerebro sabe.
    if escola.modo() == "kit":
        aula = escola.intent_kit(snapshot)
        if aula is not None:
            _fila["passos"] = []
            _intent_anterior = aula
            _entregar(aula)
            return

    # Fila primeiro: se nada mudou, o proximo passo sai sem chamar o LLM.
    motivo = _por_que_replanejar(snapshot, _intent_anterior, resultado_anterior)
    if motivo is None:
        passo = _proximo_da_fila()
        _stats["da_fila"] = _stats.get("da_fila", 0) + 1
        log.info("fila: %s %s (%s)", passo["action"], passo["target"], passo["reason"])
        _intent_anterior = passo
        _entregar(passo)
        return
    if _fila["passos"]:
        log.info("fila descartada (%d passos): %s", len(_fila["passos"]), motivo)
        _fila["passos"] = []

    global _forcado
    if _forcado:
        intent = _forcado
        _forcado = {}
        log.info("intent FORCADO: %s %s", intent.get("action"), intent.get("target"))
        _intent_anterior = intent
        _entregar(intent)
        return

    call = _PROVIDERS[PROVIDER]
    t0 = time.monotonic()
    intent = _decidir_jev(snapshot)
    try:
        if intent is None:
            _window.append(time.time())
            intent = call(snapshot)
            _stats["calls"] += 1
    except (ValueError, json.JSONDecodeError) as exc:
        # Resposta chegou mas veio torta. Comum em modelo free.
        log.warning("resposta nao parseavel: %s -- indo de plano B", exc)
        _stats["unparsed"] += 1
        _entregar(_plano_b(snapshot))
        return
    except Exception as exc:  # o mod nunca pode ficar sem resposta
        # Nao loga o traceback inteiro: com o pool free saturado isso acontece
        # dezenas de vezes e enterra o resto do log.
        log.warning("planner indisponivel (%s) -- indo de plano B",
                    type(exc).__name__)
        _stats["errors"] += 1
        _entregar(_plano_b(snapshot))
        return

    # follow sem lider e no-op. Converter aqui, e registrar o motivo, evita
    # queimar um ciclo inteiro de 15 s parado -- e o diario da proxima chamada
    # mostra ao planner por que nao funcionou.
    if intent.get("action") == "follow" and not snapshot.get("leader"):
        log.info("follow sem lider: convertido em idle")
        intent = dict(intent, action="idle",
                      reason="follow pedido sem lider no mundo; nao faz nada")
        _memoria["diario"].append({
            "dia": snapshot.get("world", {}).get("day"),
            "fez": "follow leader",
            "resultado": "IMPOSSIVEL: nao ha lider neste mundo, nao peca de novo",
        })
        if _memoria["goal"] and "leader" in _memoria["goal"].lower():
            log.info("objetivo invalido descartado: %s", _memoria["goal"])
            _memoria["goal"] = None

    _intent_anterior = intent
    _encher_fila(intent, snapshot)

    # O planner pode trocar o objetivo de medio prazo. Guardar aqui e o que
    # da continuidade: na proxima chamada ele reencontra o proprio plano em
    # vez de comecar de novo.
    novo_goal = intent.get("goal")
    if isinstance(novo_goal, str) and novo_goal.strip():
        if novo_goal.strip() != _memoria["goal"]:
            log.info("objetivo novo: %s", novo_goal.strip())
        _memoria["goal"] = novo_goal.strip()
        _memoria["goal_em"] = snapshot.get("world", {}).get("day")

    # Grava o que foi aprendido. Debounce dentro da funcao: isto roda a cada
    # plano, e o arquivo nao precisa de 4 escritas por minuto.
    _salvar_memoria()

    ms = (time.monotonic() - t0) * 1000
    s = snapshot.get("self", {})
    alerta = ""
    if s.get("freezing"):
        alerta = " CONGELANDO"
    elif s.get("overheating"):
        alerta = " SUPERAQUECENDO"
    log.info(
        "dia %s %s | hp %s fome %s san %s temp %s%s -> %s %s (%.0f ms) %s",
        snapshot.get("world", {}).get("day"),
        snapshot.get("world", {}).get("phase"),
        s.get("hp"), s.get("hunger"), s.get("sanity"),
        s.get("body_temp"), alerta,
        intent.get("action"), intent.get("target"), ms, intent.get("reason"),
    )
    _entregar(intent)


# ---------------------------------------------------------------- http
@app.post("/plan")
async def plan(request: Request):
    # O mod manda o corpo como JSON cru, sem content-type confiavel.
    raw = await request.body()
    try:
        snapshot = json.loads(raw)
    except json.JSONDecodeError:
        log.error("snapshot invalido: %s", raw[:200])
        _stats["errors"] += 1
        return dict(FALLBACK_INTENT, status="ready")

    if PROVIDER not in _PROVIDERS:
        log.error("AI_SURVIVOR_PROVIDER desconhecido: %s", PROVIDER)
        _stats["errors"] += 1
        return dict(FALLBACK_INTENT, status="ready")

    # Cota e checada aqui porque nao custa rede: resposta imediata.
    global _quota_warned
    if _quota_left() == 0:
        if not _quota_warned:
            log.error("cota diaria de %s chamadas estourada: o bot segue so com reflexos", DAILY_LIMIT)
            _quota_warned = True
        _stats["quota_blocked"] += 1
        return dict(QUOTA_INTENT, status="ready")
    _quota_warned = False

    with _job_lock:
        if _job["running"]:
            return {"status": "busy", "seq": _job["seq"]}
        _job["running"] = True
        _job["started"] = time.monotonic()
        seq = _job["seq"]

    threading.Thread(target=_plan_worker, args=(snapshot,), daemon=True).start()
    return {"status": "started", "seq": seq}


# ------------------------------------------------- hot-reload do mod
# O mod pergunta aqui a cada 3 s. Quando o numero muda, ele recarrega os .lua
# do disco sem fechar o jogo (ver mod/ai_survivor/scripts/ai/devreload.lua).
# O codigo nao passa por esta rota: so o aviso de que mudou.
def _mod_dir() -> str | None:
    if os.environ.get("AI_SURVIVOR_MOD_DIR"):
        return os.environ["AI_SURVIVOR_MOD_DIR"]
    # Nativo e flatpak. O mod INSTALADO e o que o jogo le; apontar pro
    # diretorio do projeto faria o bot recarregar codigo que ainda nao foi
    # copiado pra la.
    for padrao in (
        os.path.expanduser("~/.local/share/Steam/steamapps/common/*/mods/ai_survivor"),
        os.path.expanduser("~/.var/app/com.valvesoftware.Steam/.local/share/Steam/steamapps/common/*/mods/ai_survivor"),
        os.path.expanduser("~/.steam/steam/steamapps/common/*/mods/ai_survivor"),
    ):
        achados = glob.glob(padrao)
        if achados:
            return achados[0]
    return None


MOD_DIR = _mod_dir()


# ------------------------------------------------- destino do auto-connect
# O cliente headless pergunta aqui pra onde ir. Fica atras de um interruptor
# explicito (AI_SURVIVOR_AUTOCONNECT=1) porque um bridge comum NUNCA deve
# arrastar o cliente de uma pessoa pra dentro de um servidor.
#
# A senha vem de ~/.config/secrets/dst.env e nao entra em arquivo de mod, que
# e copiado pra pasta de mods, versionado e lido por qualquer coisa.
def _connect_target() -> dict:
    if os.environ.get("AI_SURVIVOR_AUTOCONNECT") not in ("1", "true", "yes"):
        return {}

    ip = os.environ.get("DST_SERVER_IP")
    porta = os.environ.get("DST_SERVER_PORT")
    senha = os.environ.get("DST_SERVER_PASSWORD")

    if not ip:
        caminho = os.path.expanduser("~/.config/secrets/dst.env")
        try:
            with open(caminho, encoding="utf-8") as fh:
                for linha in fh:
                    linha = linha.strip()
                    if not linha or linha.startswith("#") or "=" not in linha:
                        continue
                    chave, valor = linha.split("=", 1)
                    chave, valor = chave.strip(), valor.strip()
                    if chave == "DST_SERVER_IP" and not ip:
                        ip = valor
                    elif chave == "DST_SERVER_PORT" and not porta:
                        porta = valor
                    elif chave == "DST_SERVER_PASSWORD" and not senha:
                        senha = valor
        except OSError:
            pass

    if not ip:
        return {}
    return {"ip": ip, "port": int(porta or 10999), "password": senha or ""}


@app.get("/connect")
def connect():
    alvo = _connect_target()
    if not alvo:
        return {"ip": None, "motivo": "AI_SURVIVOR_AUTOCONNECT nao esta ligado"}
    return alvo


@app.get("/dev")
def dev():
    if MOD_DIR is None:
        return {"v": 0, "mod_dir": None}
    recente = 0.0
    for caminho in glob.glob(os.path.join(MOD_DIR, "**", "*.lua"), recursive=True):
        try:
            recente = max(recente, os.path.getmtime(caminho))
        except OSError:
            pass
    return {"v": int(recente), "mod_dir": MOD_DIR}


# Intent forcado: o proximo /plan devolve este, sem chamar o LLM.
#
# Existe pra testar uma acao isolada sem depender do planner escolher. Durante
# o desenvolvimento do build, por exemplo, o planner tinha adotado outro
# objetivo e o caminho novo ficava sem exercicio -- esperar que ele resolvesse
# pedir "build campfire" de novo era perder minutos por tentativa.
_forcado: dict = {}


@app.post("/forcar")
async def forcar(request: Request):
    """Fila de um intent so. Corpo: {"action": "...", "target": "..."}."""
    global _forcado
    raw = await request.body()
    try:
        pedido = json.loads(raw) if raw else {}
    except json.JSONDecodeError:
        return {"ok": False, "erro": "json invalido"}

    if not pedido:
        _forcado = {}
        return {"ok": True, "limpo": True}

    acao = str(pedido.get("action") or "").strip().lower()
    if acao not in VALID_ACTIONS:
        return {"ok": False, "erro": f"action invalida: {acao}",
                "validas": sorted(VALID_ACTIONS)}

    _forcado = {
        "action": acao,
        "target": str(pedido.get("target") or ""),
        "x": float(pedido.get("x") or 0),
        "z": float(pedido.get("z") or 0),
        "say": str(pedido.get("say") or ""),
        "reason": "intent forcado para teste",
        "goal": str(pedido.get("goal") or ""),
    }
    return {"ok": True, "forcado": _forcado}


@app.post("/telemetry")
async def telemetry(request: Request):
    """Recebe o retrato do estado e a fila de eventos do mod."""
    global _telem_state, _telem_at
    raw = await request.body()
    try:
        pacote = json.loads(raw)
    except json.JSONDecodeError:
        return {"ok": False}

    estado = pacote.get("state")
    if isinstance(estado, dict):
        _telem_state = estado
        _telem_at = time.time()

    for ev in pacote.get("events") or []:
        if isinstance(ev, dict):
            ev["recebido"] = round(time.time(), 1)
            _telem_events.append(ev)

    return {"ok": True}


@app.get("/state")
def state():
    """Estado do bot agora. `idade` diz se a telemetria esta fresca."""
    if not _telem_state:
        return {"sem_telemetria": True,
                "dica": "telemetry = true no config.lua e o jogo aberto?"}
    return {**_telem_state, "idade": round(time.time() - _telem_at, 1)}


@app.get("/events")
def events(n: int = 30, tag: str | None = None, grep: str | None = None):
    """Eventos recentes, do mais novo pro mais antigo. Filtra por tag ou texto."""
    saida = list(_telem_events)
    if tag:
        saida = [e for e in saida if e.get("tag") == tag]
    if grep:
        alvo = grep.lower()
        saida = [e for e in saida if alvo in str(e.get("msg", "")).lower()]
    saida.reverse()
    return {"total": len(_telem_events), "mostrando": min(n, len(saida)),
            "events": saida[:n]}


@app.get("/memoria")
def memoria():
    return {
        "goal": _memoria["goal"],
        "goal_em": _memoria["goal_em"],
        "diario": list(_memoria["diario"]),
        "regioes_visitadas": len(_memoria["visitados"]),
        "marcos": {k: list(v) for k, v in _memoria["marcos"].items()},
        "etapa": _memoria["etapa"],
        "caderno": _memoria["caderno"],
    }


_ESCAPES_JSON = set('"\\/bfnrtu')


def _json_tolerante(texto: str) -> str:
    """Conserta escapes que o json.encode do DST gera e o JSON padrao recusa.

    Medido: o catalogo de 97 KB foi recusado na coluna 1782 com "Invalid
    \\escape" -- descricao do menu com apostrofo vira \\' . Uma regex de
    "barra nao seguida de escape valido" nao serve: ela quebra a barra escapada
    (\\\\) seguida de letra. Aqui os escapes sao lidos aos PARES, da esquerda
    pra direita, e o desconhecido perde a barra -- o que o encoder quis dizer
    era o caractere literal.
    """
    def troca(m):
        c = m.group(1)
        return m.group(0) if c in _ESCAPES_JSON else c
    return re.sub(r"\\(.)", troca, texto, flags=re.S)


@app.post("/receitas")
async def receitas_post(request: Request):
    """O catalogo de craft do personagem, mandado pelo mod uma vez por encarnacao."""
    raw = await request.body()
    try:
        texto = _json_tolerante(raw.decode("utf-8", errors="replace"))
        pacote = json.loads(texto)
    except json.JSONDecodeError as exc:
        log.warning("catalogo de receitas ilegivel (%d bytes): %s | inicio=%r | fim=%r",
                    len(raw), exc, raw[:120], raw[-120:])
        return {"ok": False}
    return {"ok": True, "receitas": livro.receber(pacote)}


@app.get("/receitas")
def receitas_get():
    cat = livro.catalogo()
    return {"personagem": cat.get("personagem"), "total": len(cat.get("receitas") or []),
            "receitas": cat.get("receitas") or []}


@app.get("/escola")
async def escola_status():
    return escola.status()


@app.post("/escola")
async def escola_modo(request: Request):
    """Corpo: {"modo": "kit" | "sozinho" | null}."""
    raw = await request.body()
    pedido = json.loads(raw) if raw else {}
    if pedido.get("modo") not in (None, "kit", "sozinho"):
        return {"ok": False, "erro": "modo: kit, sozinho ou null"}
    escola.definir_modo(pedido.get("modo"))
    return {"ok": True, **escola.status()}


@app.get("/escola/fontes")
async def escola_fontes():
    return escola.relatorio_fontes()


@app.get("/diario")
def diario(n: int = 60):
    """O diario do bot em texto, pro dono ler. n = ultimas linhas."""
    try:
        with open(DIARIO_FILE, encoding="utf-8") as fh:
            linhas = fh.readlines()
    except FileNotFoundError:
        return PlainTextResponse("ainda nao escrevi nada.\n")
    return PlainTextResponse("".join(linhas[-n:]))


@app.get("/sentidos")
def sentidos():
    """Como ele esta se sentindo agora, na escala de 0 a 100."""
    if not _last_snapshot:
        return {"vazio": True}
    return _sentidos(_last_snapshot)


@app.get("/last")
def last():
    """O snapshot mais recente que o mod mandou, cru."""
    return _last_snapshot or {"vazio": True}


@app.get("/intent")
def intent():
    """Entrega o intent pronto uma unica vez; nunca bloqueia."""
    with _job_lock:
        pronto = _job["intent"]
        if pronto is not None:
            _job["intent"] = None
            return dict(pronto, status="ready", seq=_job["seq"])
        if _job["running"]:
            return {"status": "pending", "seq": _job["seq"],
                    "waited": round(time.monotonic() - _job["started"], 1)}
        return {"status": "idle", "seq": _job["seq"]}


@app.get("/health")
def health():
    return {
        "ok": True,
        "provider": PROVIDER,
        "model": MODEL,
        "model_ativo": _preferred or MODEL,
        "reserva_paga": {"modelos": PAID_MODELS, "gasto_usd": round(_gasto["usd"], 5),
                         "teto_usd": PAID_USD_MAX, "chamadas": _gasto["chamadas"],
                         "ativa": _reserva_disponivel()},
        "fallbacks": MODELS if PROVIDER == "openai" else None,
        "base_url": BASE_URL if PROVIDER == "openai" else None,
        "effort": EFFORT if PROVIDER == "anthropic" else None,
        "daily_limit": DAILY_LIMIT or None,
        "mod_dir": MOD_DIR,
        "autoconnect": bool(_connect_target()),
        "job_running": _job["running"],
        "job_seq": _job["seq"],
        "calls_24h": _prune(),
        "quota_left": _quota_left(),
        **_stats,
    }


# Enciclopedia do jogo (Scrapbook). Carrega no start porque precisa de
# _mod_dir() pra achar o scripts.zip; a primeira vez converte (~2 s), depois
# usa o cache ate o jogo atualizar.
dados_jogo.carregar(_mod_dir())
livro.carregar_cache()
escola.carregar()
