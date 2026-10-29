// Ponte entre o bridge (Python) e o Jev, da TypeSafe AI.
//
// O Jev nao e um modelo de texto: e um modelo de AVALIACAO. Recebe um estado,
// perguntas tipadas (choice / score / boolean) e as opcoes legais de cada
// uma, e devolve a escolha com a distribuicao de probabilidade. Ele so existe
// no Vercel AI Gateway (typesafe-ai/jev), e o unico cliente e o SDK `ai` do
// TypeScript -- dai esta ponte em vez de chamar direto do Python.
//
// POST /avaliar  {state, questions}  ->  {answers, usage, confidence, ms}
// GET  /saude                        ->  {ok, modelo}
//
// A chave vem de AI_GATEWAY_KEY (~/.config/secrets/vercel.env, carregado
// por run_jev.sh). Escuta so em 127.0.0.1.

import http from "node:http";
import { createGateway, experimental_evaluate } from "ai";

const PORTA = Number(process.env.JEV_PORT || 8790);
const MODELO = process.env.JEV_MODEL || "typesafe-ai/jev";
const TIMEOUT_MS = Number(process.env.JEV_TIMEOUT_MS || 20000);

const apiKey = process.env.AI_GATEWAY_KEY;
if (!apiKey) {
  console.error("AI_GATEWAY_KEY ausente: rode por run_jev.sh");
  process.exit(1);
}
const gateway = createGateway({ apiKey });
const modelo = gateway.evaluationModel(MODELO);

function responder(res, status, corpo) {
  res.writeHead(status, { "content-type": "application/json" });
  res.end(JSON.stringify(corpo));
}

async function avaliar(pedido) {
  const t0 = Date.now();
  const r = await experimental_evaluate({
    model: modelo,
    state: pedido.state,
    questions: pedido.questions,
    maxRetries: 1,
    abortSignal: AbortSignal.timeout(TIMEOUT_MS),
  });
  return {
    answers: r.answers,
    usage: r.usage ?? null,
    confidence: r.providerMetadata?.typesafe?.confidence ?? null,
    ms: Date.now() - t0,
  };
}

http.createServer((req, res) => {
  if (req.method === "GET" && req.url === "/saude") {
    return responder(res, 200, { ok: true, modelo: MODELO });
  }
  if (req.method !== "POST" || req.url !== "/avaliar") {
    return responder(res, 404, { erro: "use POST /avaliar" });
  }
  let bruto = "";
  req.on("data", (c) => { bruto += c; });
  req.on("end", async () => {
    let pedido;
    try {
      pedido = JSON.parse(bruto);
    } catch {
      return responder(res, 400, { erro: "json invalido" });
    }
    try {
      responder(res, 200, await avaliar(pedido));
    } catch (e) {
      // Sem o corpo da requisicao no log: ele carrega o estado inteiro.
      console.error("jev falhou:", e?.name, e?.message?.slice(0, 300));
      responder(res, 502, { erro: `${e?.name}: ${e?.message?.slice(0, 300)}` });
    }
  });
}).listen(PORTA, "127.0.0.1", () => {
  console.log(`jev: ${MODELO} em http://127.0.0.1:${PORTA}`);
});
