// Optional Go integration fixture. Model responses are scripted locally.
// The real worker, SDK clients, tool bridge and service calls run as shipped.
import assert from "node:assert/strict";
import { createServer } from "node:http";
import { mkdtempSync, rmSync } from "node:fs";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { claudeAgent, codexAgent } from "../src/agents.ts";
import { claudeLight, codexLight } from "../src/light.ts";
import { createWorker } from "../src/worker.ts";
import { httpHub } from "../src/hub.ts";

async function read(stream) {
  const chunks = [];
  for await (const chunk of stream) chunks.push(chunk);
  return JSON.parse(Buffer.concat(chunks).toString("utf8"));
}
const { url, credential, engine, agent, scenario } = await read(process.stdin);
assert.match(url, /^http:\/\/127\.0\.0\.1:\d+$/);
const answer = "Verified response";
let counter = 0, found = false, received = false;
const server = createServer(async (req, res) => {
  if (!req.url.includes("/responses") && !req.url.includes("/messages")) { res.writeHead(404).end(); return; }
  const body = await read(req);
  const id = ++counter;
  const tools = body.tools || [];
  const history = JSON.stringify(body.input ?? body.messages ?? []);
  const report = scenario === "report";
  const source = /https:\/\/learn\.microsoft\.com\/[A-Za-z0-9\-_/]+/.exec(history)?.[0];
  const target = !report ? "source_find" : source ? "save_private_page" : "microsoft_docs_search";
  const remote = tools.find(t => t.name?.includes(target));
  const namespace = tools.find(t => t.tools?.some(v => v.name?.includes(target)));
  const fn = namespace?.tools.find(v => v.name?.includes(target)) || remote;
  if (fn) found = true;
  const result = report ? !!source && history.includes("published") && history.includes("version_id") : history.includes("public result");
  if (result) received = true;
  const use = !result && !!fn && id < 4;
  const args = !report ? { query: "sample" } : source
    ? { title: "Public documentation", html: "<h1>Azure Functions</h1><p>" + source + "</p>" }
    : { query: "What is Azure Functions?" };
  if (id === 1 && !fn) console.error("missing tool", tools.map(t => t.name || t.type).slice(0, 30));
  const send = obj => res.write("event: " + obj.type + "\ndata: " + JSON.stringify(obj) + "\n\n");
  res.writeHead(200, { "content-type": "text/event-stream" });
  if (agent === "codex") {
    const text = { type: "output_text", text: answer, annotations: [] };
    const item = use || engine === "light"
      ? { type: "function_call", id: "fc_" + id, call_id: "call_" + id, name: use ? fn.name : "final_answer",
          ...(use && namespace ? { namespace: namespace.name } : {}), arguments: JSON.stringify(use ? args : { answer }), status: "completed" }
      : { type: "message", id: "msg_" + id, role: "assistant", status: "completed", content: [text] };
    const resp = { id: "resp_" + id, object: "response", created_at: 1, status: "completed", model: body.model, output: [item],
      usage: { input_tokens: 100, output_tokens: 20, total_tokens: 120, input_tokens_details: { cached_tokens: 0 }, output_tokens_details: { reasoning_tokens: 0 } } };
    send({ type: "response.created", sequence_number: 0, response: { ...resp, status: "in_progress", usage: null, output: [] } });
    send({ type: "response.output_item.added", sequence_number: 1, output_index: 0, item: { ...item, status: "in_progress",
      ...(item.type === "message" ? { content: [] } : { arguments: "" }) } });
    send({ type: "response.output_item.done", sequence_number: 2, output_index: 0, item });
    send({ type: "response.completed", sequence_number: 3, response: resp });
  } else {
    const msg = { id: "msg_" + id, type: "message", role: "assistant", model: body.model,
      content: [], usage: { input_tokens: 100, output_tokens: 0 }, stop_sequence: null, stop_reason: null };
    const block = use ? { type: "tool_use", id: "toolu_" + id, name: fn.name, input: {} } : { type: "text", text: "" };
    const input = engine === "light" ? { arguments_json: JSON.stringify(args) } : args;
    const delta = use ? { type: "input_json_delta", partial_json: JSON.stringify(input) } : { type: "text_delta", text: answer };
    send({ type: "message_start", message: msg });
    send({ type: "content_block_start", index: 0, content_block: block });
    send({ type: "content_block_delta", index: 0, delta });
    send({ type: "content_block_stop", index: 0 });
    send({ type: "message_delta", delta: { stop_reason: use ? "tool_use" : "end_turn", stop_sequence: null }, usage: { output_tokens: 20 } });
    send({ type: "message_stop" });
  }
  res.end();
});
await new Promise(resolve => server.listen(0, "127.0.0.1", resolve));
const workRoot = mkdtempSync(join(tmpdir(), "runtime-worker-"));
const options = { credproxy: "http://127.0.0.1:" + server.address().port,
  codexModel: "gpt-5.4", denyRead: [], requireSandbox: true };
const done = Promise.withResolvers();
const hub = httpHub(url, credential, "contract", fetch, { engines: [engine], agents: [agent] });
const finish = hub.result;
hub.result = async (id, res) => {
  await finish(id, res);
  if (!res.ok) console.error("turn failed", res.error_code, String(res.error).replace(/http[^ ]+/g, "[url]").slice(0, 360));
  done.resolve();
};
const worker = createWorker({
  hub, concurrency: engine === "light" ? 0 : 1, heartbeatMs: 5000,
  engine: { workRoot, agents: { codex: codexAgent(options), claude: claudeAgent(options) } },
  light: { agents: { codex: codexLight(options), claude: claudeLight(options) }, concurrency: engine === "light" ? 1 : 0 },
});
const timer = setTimeout(() => done.reject(Error("runtime worker timed out")), 54000);
try {
  assert.equal(await worker.tick(), 1);
  await done.promise;
  assert.ok(found && received, "expected both tool discovery and receipt, got " + [found, received, counter]);
} finally {
  clearTimeout(timer);
  await worker.stop(500);
  server.closeAllConnections();
  server.close();
  rmSync(workRoot, { recursive: true });
}
