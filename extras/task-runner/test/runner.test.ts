// The runner without an SDK or a hub: a fake agent and an in-memory hub.
import { test } from "node:test";
import assert from "node:assert/strict";
import { existsSync, mkdtempSync, readFileSync, readdirSync, writeFileSync, mkdirSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { runTurn, type Agent, type AgentRun, type Task } from "../src/engine.ts";
import { leaksSecret, packDir, unpackDir, safeRelPath } from "../src/util.ts";
import { createWorker } from "../src/worker.ts";
import { codexAgent, claudeAgent } from "../src/agents.ts";

const PASS = "fcp-h2.eyJ2IjoyfQ.c2lnbmF0dXJl";

const task = (over: Partial<Task> = {}): Task => ({ id: "rt1", agent: "claude", turn: 1, attempt: 1, prompt: "write hi.txt",
  deadline_s: 600, lease_s: 90, pass: PASS, ...over });

// a fake agent: writes a file, records what it was given, keeps a "thread" under HOME
const fakeAgent = (seen: AgentRun[], behave: (r: AgentRun) => Promise<string> = async () => "done"): Agent => ({
  threadDir: ".fake/threads",
  env: (pass) => ({ FAKE_KEY: pass, FAKE_URL: "http://proxy/v1/proxy/anthropic" }),
  async run(r) {
    seen.push(r);
    const final = await behave(r);
    mkdirSync(join(r.home, ".fake/threads"), { recursive: true });
    writeFileSync(join(r.home, ".fake/threads/th-1.jsonl"), `turn for ${r.prompt}\n`);
    writeFileSync(join(r.work, "hi.txt"), "hi\n");
    r.onProgress("tool", "Write hi.txt");
    return { threadId: "th-1", final, usage: { input_tokens: 10 } };
  },
});

test("a turn: allowlisted env, its files and thread come back, its directory goes", async () => {
  const root = mkdtempSync(join(tmpdir(), "tr-"));
  const seen: AgentRun[] = [];
  process.env.SECRET_OF_THE_RUNNER = "must-not-pass";
  const res = await runTurn({ workRoot: root, agents: { claude: fakeAgent(seen) } }, task(), () => {}, new AbortController().signal);
  assert.equal(res.ok, true);
  assert.equal(res.final, "done");
  assert.equal(res.thread_id, "th-1");
  assert.deepEqual(res.files, [{ path: "hi.txt", content: "hi\n" }]);
  assert.ok(res.archive && res.archive.length > 0);
  const env = seen[0].env;
  assert.deepEqual(Object.keys(env).sort(), ["FAKE_KEY", "FAKE_URL", "HOME", "LANG", "PATH", "TMPDIR"]);
  assert.equal(env.FAKE_KEY, PASS);
  assert.equal(readdirSync(root).length, 0, "the turn's directory is removed");
});

test("a follow-up resumes from the archive and sees the last turn's files", async () => {
  const root = mkdtempSync(join(tmpdir(), "tr-"));
  const seen: AgentRun[] = [];
  const first = await runTurn({ workRoot: root, agents: { claude: fakeAgent(seen) } }, task(), () => {}, new AbortController().signal);
  const seen2: AgentRun[] = [];
  let had = "";
  const agent = fakeAgent(seen2, async (r) => {
    had = readFileSync(join(r.home, ".fake/threads/th-1.jsonl"), "utf8") + readFileSync(join(r.work, "hi.txt"), "utf8");
    return "again";
  });
  const res = await runTurn({ workRoot: root, agents: { claude: agent } },
    task({ turn: 2, prompt: "more", thread_id: "th-1", archive: first.archive, files: first.files }), () => {}, new AbortController().signal);
  assert.equal(res.ok, true);
  assert.equal(seen2[0].resume, "th-1");
  assert.match(had, /turn for write hi\.txt/);
  assert.match(had, /hi/);
  // no archive: a fresh thread, said
  const notes: string[] = [];
  const seen3: AgentRun[] = [];
  await runTurn({ workRoot: root, agents: { claude: fakeAgent(seen3) } }, task({ turn: 3, thread_id: "th-1" }), (k, t) => { if (k === "note") notes.push(t); }, new AbortController().signal);
  assert.equal(seen3[0].resume, undefined);
  assert.match(seen3[0].prompt, /no longer available/);
  assert.equal(notes.length, 1);
});

test("files under outputs/ come back whole (binary too), over the limits they are dropped", async () => {
  const root = mkdtempSync(join(tmpdir(), "tr-"));
  const seen: AgentRun[] = [];
  const notes: string[] = [];
  const agent = fakeAgent(seen, async (r) => {
    mkdirSync(join(r.work, "outputs", "img"), { recursive: true });
    writeFileSync(join(r.work, "outputs", "img", "a.png"), Buffer.from([0x89, 0x50, 0x00, 0xff]));
    writeFileSync(join(r.work, "outputs", "big.bin"), Buffer.alloc(64));
    writeFileSync(join(r.work, "outputs", ".hidden"), "x");
    return "done";
  });
  const res = await runTurn({ workRoot: root, agents: { claude: agent }, outputs: { maxFiles: 20, maxBytes: 32 } }, task(),
    (kind, text) => { if (kind === "note") notes.push(text); }, new AbortController().signal);
  assert.equal(res.ok, true);
  assert.deepEqual(res.outputs, [{ path: "img/a.png", data: Buffer.from([0x89, 0x50, 0x00, 0xff]).toString("base64"), size: 4 }]);
  assert.ok(notes.some((n) => n.includes("1 file(s) in outputs/")), notes.join("|"));
  assert.match(seen[0].prompt, /\.\/outputs\//, "the first turn is told where outputs go");
});

test("an output carrying the pass is dropped", async () => {
  const root = mkdtempSync(join(tmpdir(), "tr-"));
  const b64 = Buffer.from(PASS).toString("base64");
  const res = await runTurn({ workRoot: root, agents: { claude: fakeAgent([], async () => `here: ${b64}`) } }, task(), () => {}, new AbortController().signal);
  assert.equal(res.ok, false);
  assert.equal(res.error_code, "secret_leak");
  assert.equal(res.final, "");
  assert.equal(leaksSecret(PASS, [[...PASS].reverse().join("")]), true);
  assert.equal(leaksSecret(PASS, ["nothing here"]), false);
});

test("paths: archive and seed stay inside their directory", () => {
  const root = mkdtempSync(join(tmpdir(), "tr-"));
  const src = join(root, "src");
  mkdirSync(join(src, "a"), { recursive: true });
  writeFileSync(join(src, "a/x"), "1");
  const packed = packDir(src, 1 << 20);
  assert.equal(unpackDir(packed, join(root, "dst")), true);
  assert.equal(readFileSync(join(root, "dst/a/x"), "utf8"), "1");
  assert.equal(unpackDir("not base64 gzip", join(root, "dst2")), false);
  for (const bad of ["../x", "/etc/passwd", ".hidden", "a/../../x", ""]) assert.equal(safeRelPath(bad), false, bad);
  assert.equal(safeRelPath("a/b.txt"), true);
});

test("the worker: claims to its free slots, beats, hears a stop, hands in", async () => {
  const root = mkdtempSync(join(tmpdir(), "tr-"));
  const results: Array<[string, any]> = [];
  const beats: string[] = [];
  let queue: Task[] = [task({ id: "rt1" }), task({ id: "rt2" })];
  let stopRt2 = false;
  const hub = {
    async claim(max: number) { const got = queue.slice(0, max); queue = queue.slice(max); return got; },
    async events(id: string, evs: any[]) { beats.push(`${id}:${evs.length}`); return { cancel: id === "rt2" && stopRt2, gone: false }; },
    async result(id: string, r: any) { results.push([id, r]); },
  };
  const slow: Agent = { threadDir: ".x", env: () => ({}),
    async run(r) {
      await new Promise<void>((res, rej) => { const t = setTimeout(res, 2000); r.signal.addEventListener("abort", () => { clearTimeout(t); rej(new Error("aborted")); }); });
      return { final: "slow done" };
    } };
  const w = createWorker({ hub, engine: { workRoot: root, agents: { claude: fakeAgent([]), codex: slow } }, concurrency: 1, heartbeatMs: 50, log: () => {} });
  assert.equal(await w.tick(), 1);
  assert.equal(await w.tick(), 0, "no free slot");
  while (w.running.size) await new Promise((r) => setTimeout(r, 20));
  queue = [task({ id: "rt2", agent: "codex" })];
  assert.equal(await w.tick(), 1);
  stopRt2 = true;
  while (w.running.size) await new Promise((r) => setTimeout(r, 20));
  await new Promise((r) => setTimeout(r, 50));
  const byId = Object.fromEntries(results);
  assert.equal(byId.rt1.ok, true);
  assert.equal(byId.rt2.ok, false);
  assert.equal(byId.rt2.error_code, "stopped");
  assert.ok(beats.some((b) => b === "rt1:1"), `progress went up: ${beats}`);
});

test("agents point their CLI at the proxy with the pass and nothing else", () => {
  const cfg = { credproxy: "http://cp", requireSandbox: true, denyRead: ["/var/run/task-runner"], codexModel: "" };
  const ce = claudeAgent(cfg).env(PASS);
  assert.equal(ce.ANTHROPIC_BASE_URL, "http://cp/v1/proxy/anthropic");
  assert.equal(ce.ANTHROPIC_AUTH_TOKEN, PASS);
  assert.ok(!("ANTHROPIC_API_KEY" in ce));
  assert.deepEqual(codexAgent(cfg).env(PASS), { FLEET_TASK_PASS: PASS });
  assert.equal(existsSync("/nonexistent-sdk"), false);
});

test("the claude adapter: sandbox on, resume, model, progress (a fake SDK)", async () => {
  let got: any;
  const fake = async () => ({
    query: (a: any) => { got = a; return (async function* () {
      yield { type: "system", subtype: "init", session_id: "s-9" };
      yield { type: "assistant", message: { content: [{ type: "tool_use", name: "Write", input: { file_path: "a.txt" } }] } };
      yield { type: "result", subtype: "success", result: "fine", usage: { input_tokens: 3 }, session_id: "s-9" };
    })(); } });
  const a = claudeAgent({ credproxy: "http://cp", requireSandbox: true, denyRead: ["/run/t"], codexModel: "" }, fake as any);
  const prog: string[] = [];
  const out = await a.run({ home: "/h", work: "/w", env: { PATH: "/bin" }, prompt: "p", model: "sonnet", resume: "s-1",
    signal: new AbortController().signal, onProgress: (_k, t) => prog.push(t) });
  assert.equal(out.threadId, "s-9");
  assert.equal(out.final, "fine");
  assert.deepEqual(prog, ["Write a.txt"]);
  assert.equal(got.options.resume, "s-1");
  assert.equal(got.options.model, "sonnet");
  assert.equal(got.options.cwd, "/w");
  assert.equal(got.options.sandbox.enabled, true);
  assert.equal(got.options.sandbox.allowUnsandboxedCommands, false);
  assert.deepEqual(got.options.sandbox.filesystem.denyRead, ["/run/t"]);
  assert.deepEqual(got.options.sandbox.credentials.envVars, [{ name: "ANTHROPIC_AUTH_TOKEN", mode: "deny" }]);
  assert.deepEqual(got.options.settingSources, []);
  assert.equal(got.options.env.CLAUDE_CONFIG_DIR, "/h/.claude");
});
