// The light Codex run against the REAL @openai/agents-* (pinned 0.21.0) and a
// fake Responses endpoint on loopback: the empty-final-output quirk is filled
// from the streamed items (the SDK's internal hook), usage is metered, a
// final_answer / escalate call ends the run. Skipped where the SDK is not
// installed (the selftest runs without node_modules; the image build has it).
import { test } from "node:test";
import assert from "node:assert/strict";
import { createServer, type IncomingMessage, type ServerResponse } from "node:http";
import type { AddressInfo } from "node:net";
import { codexLight, runLightTurn } from "../src/light.ts";
import type { Task } from "../src/engine.ts";

let have = true;
try { await import("@openai/agents-core"); } catch { have = false; }

const PASS = "fcp-h2.eyJ2IjoyfQ.c2lnbmF0dXJl";
const task = (over: Partial<Task> = {}): Task => ({ id: "rt1", agent: "codex", engine: "light", turn: 1, attempt: 1,
  prompt: "say hi", deadline_s: 600, lease_s: 90, pass: PASS, ...over });

/** A Responses endpoint whose final response.completed has output [] (the Codex quirk). */
const fakeResponses = async (first: { name: string; args: Record<string, string> }) => {
  const seen: Array<{ auth?: string; path?: string; body: any }> = [];
  const srv = createServer((req: IncomingMessage, res: ServerResponse) => {
    let body = "";
    req.on("data", (c) => (body += c));
    req.on("end", () => {
      seen.push({ auth: req.headers.authorization, path: req.url, body: JSON.parse(body || "{}") });
      res.writeHead(200, { "content-type": "text/event-stream" });
      const call = seen.length === 1 ? first : { name: "final_answer", args: { answer: "complete" } };
      const item = { type: "function_call", id: "fc_" + seen.length, call_id: "call_" + seen.length, name: call.name, arguments: JSON.stringify(call.args), status: "completed" };
      const resp = { id: "resp_" + seen.length, object: "response", created_at: 1, status: "completed", model: "gpt-x", output: [] as unknown[],
        usage: { input_tokens: 120, output_tokens: 30, total_tokens: 150, input_tokens_details: { cached_tokens: 40 }, output_tokens_details: { reasoning_tokens: 0 } } };
      const send = (o: object) => res.write(`event: ${(o as { type: string }).type}\ndata: ${JSON.stringify(o)}\n\n`);
      send({ type: "response.created", sequence_number: 0, response: { ...resp, status: "in_progress", usage: null } });
      send({ type: "response.output_item.added", sequence_number: 1, output_index: 0, item: { ...item, status: "in_progress", arguments: "" } });
      send({ type: "response.output_item.done", sequence_number: 2, output_index: 0, item });
      send({ type: "response.completed", sequence_number: 3, response: resp });
      res.end();
    });
  });
  await new Promise<void>((r) => srv.listen(0, "127.0.0.1", r));
  return { url: `http://127.0.0.1:${(srv.address() as AddressInfo).port}`, seen, close: () => srv.close() };
};

test("real SDK: final_answer through an empty final output, metered", { skip: !have && "the Agents SDK is not installed" }, async () => {
  const f = await fakeResponses({ name: "final_answer", args: { answer: "Hello from the light engine." } });
  try {
    const res = await runLightTurn({ codex: codexLight({ credproxy: f.url, codexModel: "gpt-x" }) }, task(), () => {}, AbortSignal.timeout(20_000));
    assert.equal(res.ok, true, JSON.stringify(res));
    assert.equal(res.final, "Hello from the light engine.");
    assert.equal(res.usage?.input_tokens, 120);
    assert.equal(res.usage?.cached_input_tokens, 40);
    assert.equal(res.usage?.output_tokens, 30);
    assert.equal(f.seen.length, 1, "the run stopped at final_answer");
    assert.equal(f.seen[0].path, "/v1/proxy/codex/responses");
    assert.equal(f.seen[0].auth, `Bearer ${PASS}`);
    assert.equal(f.seen[0].body.store, false);
    assert.equal(f.seen[0].body.stream, true);
    const names = (f.seen[0].body.tools as Array<{ type: string; name?: string }>).map((t) => t.name ?? t.type).sort();
    assert.deepEqual(names, ["escalate", "final_answer", "web_fetch", "web_search"]);
  } finally {
    f.close();
  }
});

test("real SDK: escalate ends the run with its reason", { skip: !have && "the Agents SDK is not installed" }, async () => {
  const f = await fakeResponses({ name: "escalate", args: { reason: "needs a python script" } });
  try {
    const res = await runLightTurn({ codex: codexLight({ credproxy: f.url, codexModel: "gpt-x" }) }, task(), () => {}, AbortSignal.timeout(20_000));
    assert.equal(res.ok, false);
    assert.equal(res.escalate, "needs a python script");
    assert.equal(f.seen.length, 1);
  } finally {
    f.close();
  }
});

test("real SDK: invokes a custom MCP tool with the approved schema and receives its output", { skip: !have && "the Agents SDK is not installed" }, async () => {
  const alias = "t0_source_search";
  const f = await fakeResponses({ name: alias, args: { query: "docs" } });
  const calls: unknown[] = [];
  const inputSchema = { type: "object", properties: { query: { type: "string" } }, required: ["query"] };
  try {
    const runtime = {
      tools: [{ alias, name: "search", connection: "source", description: "Search documents", inputSchema }],
      call: async (name: string, args: unknown) => { calls.push({ name, args }); return "Search receipt 123"; },
      close: () => {},
    };
    const res = await runLightTurn({ codex: codexLight({ credproxy: f.url, codexModel: "gpt-x" }) },
      task({ runtime, profile: "demo@1", tool_lease: "test-only-nonce" }), () => {}, AbortSignal.timeout(20_000));
    assert.equal(res.ok, true, JSON.stringify(res));
    assert.equal(res.final, "complete");
    assert.deepEqual(calls, [{ name: alias, args: { query: "docs" } }]);
    assert.equal(f.seen.length, 2);
    const tool = f.seen[0].body.tools.find((x: {name: string}) => x.name === alias);
    assert.equal(tool.parameters.properties.query.type, "string");
    assert.equal(tool.strict, false);
    assert.match(JSON.stringify(f.seen[1].body.input), /Search receipt 123/);
    assert.doesNotMatch(JSON.stringify(f.seen.map(r => r.body)), /test-only-nonce/);
  } finally { f.close(); }
});
