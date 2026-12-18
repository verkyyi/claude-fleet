import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, writeFileSync, rmSync } from "node:fs";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { httpHub, type Hub } from "../src/hub.ts";
import type { Task, TurnResult } from "../src/engine.ts";
import { turnMessage } from "../src/engine.ts";
import { attachRuntime } from "../src/runtime.ts";
import { packDir } from "../src/util.ts";
import { createWorker } from "../src/worker.ts";

const fresh = (engine: "light" | "full"): Task => ({
  id: "rt9", agent: "codex", engine, prompt: "look up", deadline_s: 600, lease_s: 90,
  pass: "fake-model-pass", turn: 2, attempt: 1, profile: "news@1", tool_lease: "private-turn-value",
});
const tools = [{ connection: "docs", name: "search.docs", inputSchema: { type: "object" }, description: "Search docs" }];
const fixture = () => {
  const requests: Record<string, any>[] = [];
  const hub = httpHub("https://hub.example", "service-test", "runner1", async (url, init) => {
    const body = JSON.parse(String(init?.body));
    requests.push({ url, body });
    assert.equal(init?.redirect, "error");
    assert.equal(new Headers(init?.headers).get("Authorization"), "Bearer service-test");
    return Response.json(body.action === "list" ? { tools, instructions: "Keep citations" } : { result: "confirmed" });
  });
  return { hub, requests };
};
test("light tool discovery, alias resolution and turn lease stay with the worker", async () => {
  const task = fresh("light");
  const { hub, requests } = fixture();
  await hub.claim(1);
  assert.equal(requests[0].body.runtime_v1, true);
  const lines: string[] = [];
  const rt = await attachRuntime(hub, task, new AbortController().signal, (_, msg) => lines.push(msg));
  assert.equal(rt.url, undefined);
  assert.match(task.prompt, /Keep citations/);
  assert.doesNotMatch(task.prompt, /private-turn-value|service-test|fake-model-pass/);
  const alias = rt.tools[0].alias;
  assert.match(alias, /^[a-z0-9_-]+$/);
  await assert.rejects(rt.call("search.docs", {}));
  await assert.rejects(rt.call(alias, []));
  assert.equal(await rt.call(alias, { query: "private argument" }), '"confirmed"');
  assert.deepEqual(lines, ["docs.search.docs"]);
  assert.deepEqual(requests[2], { url: "https://hub.example/v1/svc/tasks/rt9/mcp",
    body: { runner: "runner1", action: "call", connection: "docs", name: "search.docs", arguments: { query: "private argument" },
      lease: task.tool_lease, turn: 2, attempt: 1 } });
  rt.close();
  await assert.rejects(rt.call(alias, {}));
  assert.equal(requests.length, 3);
});

test("full MCP loopback exposes only approved aliases and ends at cancellation", async () => {
  const task = fresh("full");
  const { hub, requests } = fixture();
  const stop = new AbortController();
  const rt = await attachRuntime(hub, task, stop.signal, () => {});
  task.runtime = rt;
  const endpoint = rt.url!;
  const path = new URL(endpoint).pathname;
  const root = mkdtempSync(join(tmpdir(), "runtime-test-"));
  const rpc = async (method: string, params: unknown = {}) => {
    const res = await fetch(endpoint, { method: "POST", body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }) });
    return (await res.json()).result;
  };
  try {
    assert.match(endpoint, /^http:\/\/127\.0\.0\.1:\d+\/mcp\/[a-f0-9]{64}$/);
    assert.equal((await fetch(new URL("/mcp", endpoint), { method: "POST" })).status, 404);
    assert.equal((await fetch(endpoint, { method: "POST", headers: { Origin: "https://other.example" } })).status, 404);
    assert.equal((await rpc("initialize", { protocolVersion: "2025-06-18" })).protocolVersion, "2025-06-18");
    const catalog = await rpc("tools/list");
    assert.equal(catalog.tools.length, 1);
    assert.doesNotMatch(JSON.stringify(catalog), /private-turn-value|service-test|fake-model-pass/);
    assert.equal((await rpc("tools/call", { name: "other" })).isError, true);
    const answer = await rpc("tools/call", { name: catalog.tools[0].name, arguments: { query: "hi" } });
    assert.equal(answer.content[0].text, '"confirmed"');
    assert.equal(requests.length, 2);
    assert.doesNotMatch(turnMessage(task, "Failure " + endpoint), /\/mcp/);
    writeFileSync(join(root, "thread.jsonl"), JSON.stringify({ endpoint }));
    assert.equal(packDir(root, 4000, [path]), "");
    stop.abort();
    await assert.rejects(rpc("tools/list"));
    await assert.rejects(rt.call(catalog.tools[0].name, {}));
  } finally {
    rt.close();
    rmSync(root, { force: true, recursive: true });
  }
});

test("profile never degrades to plain execution on a missing capability", async () => {
  const done = Promise.withResolvers<TurnResult>();
  let started = false;
  const hub: Hub = {
    claim: async () => [fresh("light")],
    events: async () => ({ cancel: false, gone: false }),
    result: async (_id, result) => { done.resolve(result); },
  };
  const worker = createWorker({ hub, engine: { agents: {}, workRoot: tmpdir() }, concurrency: 0,
    light: { concurrency: 1, agents: { codex: async () => { started = true; return { final: "bad" }; } } }, log() {} });
  assert.equal(await worker.tick(), 1);
  assert.equal((await done.promise).error_code, "runtime_unavailable");
  assert.equal(started, false);
  await worker.stop(500);
});
