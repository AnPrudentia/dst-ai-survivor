-- Editado na mao. Configuration_options do DST so aceita listas fechadas,
-- por isso a URL do bridge vive aqui.
return {
    -- Onde o bridge Python esta escutando.
    bridge_url = "http://127.0.0.1:8777",

    -- Intervalo entre chamadas ao planner (segundos).
    -- 15s = ~4 chamadas/min = ~240/hora. Com a cota de 1000/dia do OpenRouter
    -- free, isso da ~4 horas de jogo por dia.
    plan_interval = 15,

    -- Piso absoluto entre duas chamadas, mesmo quando alguem fala no chat.
    -- Impede que conversa no servidor queime a cota.
    min_plan_gap = 5,

    -- Nome que o bot responde no chat. Mensagem que contem isso dispara
    -- replanejamento imediato. nil = so o lider dispara.
    chat_trigger = "ada",

    -- Raio de percepcao em unidades do mundo (1 tile = 4).
    scan_radius = 30,

    -- Quantas entidades no maximo vao no snapshot.
    max_entities = 25,

    -- Nick exato do dono que o bot deve seguir e obedecer.
    -- TESTE SOLO: nil porque o bot esta pilotando a propria conta do dono,
    -- e nao existe outro player pra seguir.
    -- Quando o bot tiver conta propria, volte para: leader_name = "<seu nick>"
    leader_name = nil,

    -- Logs no client_log.txt.
    debug = true,

    -- Hot-reload: o mod consulta GET /dev no bridge a cada 3 s e, quando o
    -- mtime dos .lua instalados muda, recarrega os modulos de IA do disco sem
    -- fechar o jogo. Deixe false num bot em uso de verdade -- nao e so o
    -- custo das consultas, e que uma edicao a meio caminho entraria no ar.
    dev_reload = true,

    -- Telemetria: empurra estado e eventos pro bridge 1x/s, servidos em
    -- GET /state e GET /events. E assim que se acompanha o bot em tempo real,
    -- sem depender do client_log.txt, que e bufferizado.
    telemetry = true,

    -- Auto-connect: entra no servidor sozinho, direto do menu. E o que falta
    -- pro cliente headless servir pra algo -- dentro do Xvfb nao ha ninguem
    -- pra clicar em "Jogar".
    --
    -- O endereco e a senha NAO ficam aqui: vem de GET /connect no bridge, que
    -- le ~/.config/secrets/dst.env. E o bridge so responde com destino se foi
    -- iniciado com AI_SURVIVOR_AUTOCONNECT=1.
    auto_connect = true,

    -- Personagem que o bot escolhe no lobby, inclusive depois de morrer.
    -- wx78 e um robo: come engrenagem, nao estraga com comida podre, toma
    -- dano de chuva e se melhora com chips.
    character = "wx78",
}
