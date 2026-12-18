// The light engine (docs/dev/TASK-RUNNER.md «Engines»): one turn as an
// in-process SDK run with NO shell, NO files, NO sandbox — web search, a guarded
// web fetch (ssrf.ts), the answer, or escalate. Many run at once in one process;
// no directory or HOME is made for a Codex turn.
//
//   Codex   @openai/agents (agents-core + agents-openai), the Responses API on
//           the Codex subscription through the credential proxy's codex road,
//           the turn's pass as its key. Tools: hosted web_search, web_fetch,
//           final_answer, escalate. Runs on aws and ack alike.
//   Claude  the Claude Agent SDK with our own short system prompt (not the
//           claude_code preset), settingSources [], an empty working directory,
//           built-in tools WebSearch + WebFetch only, our final_answer +
//           escalate as an in-process MCP server; everything else disallowed
//           and denied. aws only — the hub never hands an ack runner a Claude
//           turn, and the ack image carries no Claude SDK at all.
//
// escalate ends the run at once: the hub queues the same turn on the full
// engine (once a turn) and says why in the task's events.
import { mkdtempSync, rmSync, mkdirSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createPageFetcher, createFetchCache, webFetch, type FetchCache, type PageFetcher } from "./fetch.ts";
import { baseEnv, clip, leaksSecret } from "./util.ts";
import type { Task, TurnResult } from "./engine.ts";

export const LIGHT_SYSTEM = [
  "You are a task agent working for one person. You have NO shell, NO files and NO code execution:",
  "you can search the web, read web pages, think and write.",
  "Do the task well and completely, then give the whole answer — the text the person will read — with final_answer.",
  "Cite the pages you used as links where it helps the reader.",
  "If the task truly needs something you cannot do here — running code or commands, installing packages,",
  "reading or writing files, processing a spreadsheet or dataset, working in a repository —",
  "call escalate with one short sentence saying why, and stop. Do not escalate for anything search, reading and writing can do.",
].join(" ");

const FINAL_DESC = "Give the finished answer the person will read (Markdown). Ends the task.";
const ESCALATE_DESC = "Hand this task to the full engine (a sandbox with a shell and files) when it truly needs code, commands or files. Give one short sentence why. Ends this run.";
const FETCH_DESC = "GET one public http(s) web page: its status, final URL, title and plain text (≤ 12000 characters). Internal and private addresses are refused.";

/** The person's earlier lines and answers, then the new line. */
export const lightPrompt = (t: Task): string => {
  const h = t.history ?? [];
  if (!h.length) return t.prompt;
  const past = h.map((x) => `${x.role === "user" ? "The person" : "You"}: ${x.text}`).join("\n\n");
  return `Earlier in this conversation:\n\n${past}\n\nThe person now says:\n\n${t.prompt}`;
};

export interface LightConfig {
  credproxy: string;
  /** Codex's model when the task names none */
  codexModel: string;
  maxTurns?: number;
  maxFetches?: number;
  fetchPage?: PageFetcher;
  cache?: FetchCache | null;
  claudePath?: string;
}

export interface LightRun {
  t: Task;
  signal: AbortSignal;
  onProgress: (kind: "tool" | "note", text: string) => void;
}

/** What a light agent ends with. */
interface LightOutcome { final: string; escalate?: string; usage?: Record<string, number>; failed?: string }

/** The tool state one run shares: the fetch cap, its answer, its escalation. */
const runState = (c: LightConfig, onProgress: LightRun["onProgress"]) => {
  const fetchPage = c.fetchPage ?? createPageFetcher();
  const maxFetches = c.maxFetches ?? 20;
  const s = {
    final: undefined as string | undefined,
    escalate: undefined as string | undefined,
    fetches: 0, cacheHits: 0, searches: 0,
    async fetch(url: string): Promise<string> {
      onProgress("tool", `WebFetch ${String(url).slice(0, 120)}`);
      if (s.fetches >= maxFetches) return JSON.stringify({ error: "fetch_limit", message: `the ${maxFetches} fetches of this run are used up; answer with what you have` });
      const r = await webFetch(fetchPage, c.cache ?? null, String(url ?? ""));
      if (r.cached) s.cacheHits++;
      else s.fetches++;
      return r.json;
    },
  };
  return s;
};

// --- Codex ------------------------------------------------------------------------

type AgentsCore = typeof import("@openai/agents-core");
type AgentsOpenAI = typeof import("@openai/agents-openai");
type OpenAIMod = typeof import("openai");
type Zod = typeof import("zod");
export interface CodexLightModules { core: AgentsCore; oai: AgentsOpenAI; openai: OpenAIMod; zod: Zod }

export const loadCodexLight = async (): Promise<CodexLightModules> => {
  const [core, oai, openai, zod] = await Promise.all([import("@openai/agents-core"), import("@openai/agents-openai"), import("openai"), import("zod")]);
  core.setTracingDisabled(true);
  return { core, oai, openai, zod };
};

/**
 * The Codex backend's quirk (the report worker's, measured 2026-10/11): after a
 * turn that used the hosted web_search the final `response.completed` carries an
 * EMPTY output — the reasoning, the search and the answer appeared only as
 * `response.output_item.done` events in the stream. The SDK reads only the
 * final output, so it never sees the answer and loops to MaxTurnsExceeded; this
 * fills an empty output from the streamed items. `_getResponseForSDKOutput` is
 * the SDK's internal hook: @openai/agents-* is pinned to 0.21.0 for it. It also
 * meters each response's usage.
 */
const codexModelClass = (m: CodexLightModules) => class CodexResponsesModel extends m.oai.OpenAIResponsesModel {
  streamed: unknown[] = [];
  usage = { input_tokens: 0, cached_input_tokens: 0, output_tokens: 0, model_calls: 0, searches: 0 };
  async *getStreamedResponse(request: Parameters<InstanceType<AgentsOpenAI["OpenAIResponsesModel"]>["getStreamedResponse"]>[0]) {
    this.streamed = [];
    for await (const ev of super.getStreamedResponse(request)) {
      const raw = ev as { type?: string; event?: { type?: string; item?: { type?: string }; response?: { usage?: Record<string, unknown> } } };
      if (raw.type === "model" && raw.event?.type === "response.output_item.done" && raw.event.item) {
        this.streamed.push(raw.event.item);
        if (raw.event.item.type === "web_search_call") this.usage.searches++;
      } else if (raw.type === "model" && raw.event?.type === "response.completed") {
        const u = raw.event.response?.usage ?? {};
        const n = (v: unknown) => (typeof v === "number" && Number.isFinite(v) && v >= 0 ? v : 0);
        this.usage.model_calls++;
        this.usage.input_tokens += n(u.input_tokens);
        this.usage.output_tokens += n(u.output_tokens);
        this.usage.cached_input_tokens += n((u.input_tokens_details as Record<string, unknown> | undefined)?.cached_tokens);
      }
      yield ev;
    }
  }
  _getResponseForSDKOutput(response: { output?: unknown[] }) {
    return Array.isArray(response?.output) && response.output.length === 0 && this.streamed.length ? { ...response, output: this.streamed } : response;
  }
};

/** The tool names a light Codex run is given (the test holds the list). */
export const CODEX_LIGHT_TOOLS = ["web_search", "web_fetch", "final_answer", "escalate"];

export const codexLight = (c: LightConfig, load: () => Promise<CodexLightModules> = loadCodexLight) => async (r: LightRun): Promise<LightOutcome> => {
  const m = await load();
  const s = runState(c, r.onProgress);
  const Model = codexModelClass(m);
  const client = new m.openai.default({ baseURL: `${c.credproxy}/v1/proxy/codex`, apiKey: r.t.pass, timeout: 180_000, maxRetries: 1 });
  const model = new Model(client as never, r.t.model || c.codexModel || "gpt-6-sol");
  const z = m.zod.z;
  const tools = [
    ...(r.t.runtime?.tools ?? []).map(t => m.core.tool({
      name: t.alias, description: t.description || t.name, parameters: t.inputSchema as never, strict: false,
      execute: async (args: unknown) => r.t.runtime!.call(t.alias, args),
    })),
    m.oai.webSearchTool(),
    m.core.tool({ name: "web_fetch", description: FETCH_DESC, parameters: z.object({ url: z.string() }),
      execute: async ({ url }: { url: string }) => s.fetch(url) }),
    m.core.tool({ name: "final_answer", description: FINAL_DESC, parameters: z.object({ answer: z.string() }),
      execute: async ({ answer }: { answer: string }) => { s.final = answer; return "delivered"; } }),
    m.core.tool({ name: "escalate", description: ESCALATE_DESC, parameters: z.object({ reason: z.string() }),
      execute: async ({ reason }: { reason: string }) => { s.escalate = reason || "it needs a shell or files"; r.onProgress("note", `escalate: ${clip(s.escalate, 200)}`); return "handed over"; } }),
  ];
  const agent = new m.core.Agent({
    name: "task", instructions: LIGHT_SYSTEM, model, tools: tools as never,
    // the Codex subscription takes store:false + streaming only
    modelSettings: { store: false },
    toolUseBehavior: { stopAtToolNames: ["final_answer", "escalate"] },
  });
  const result = await m.core.run(agent, lightPrompt(r.t), { stream: true, maxTurns: c.maxTurns ?? 16, signal: r.signal });
  await result.completed;
  if (result.error) throw result.error;
  const usage = { ...model.usage, fetches: s.fetches, fetch_cache_hits: s.cacheHits };
  if (s.escalate) return { final: "", escalate: s.escalate, usage };
  const final = s.final ?? String(result.finalOutput ?? "");
  return { final, usage };
};

// --- Claude -----------------------------------------------------------------------

/** Every built-in tool a light Claude run may NOT have (on top of `tools` naming only the two). */
export const CLAUDE_LIGHT_DENY = ["Bash", "BashOutput", "KillShell", "KillBash", "Write", "Edit", "MultiEdit", "Read", "Glob", "Grep",
  "LS", "NotebookEdit", "NotebookRead", "Task", "Agent", "TodoWrite", "ExitPlanMode", "SlashCommand", "Skill", "Monitor",
  "ListMcpResourcesTool", "ReadMcpResourceTool", "PowerShell"];
export const CLAUDE_LIGHT_MCP = "light";
export const CLAUDE_LIGHT_ALLOW = ["WebSearch", "WebFetch", `mcp__${CLAUDE_LIGHT_MCP}__final_answer`, `mcp__${CLAUDE_LIGHT_MCP}__escalate`];

type ClaudeMsg = { type: string; subtype?: string; result?: string; is_error?: boolean; usage?: Record<string, number>;
  message?: { content?: Array<{ type: string; name?: string; input?: Record<string, unknown> }> }; errors?: string[] };
type ClaudeSDK = {
  query: (a: { prompt: string; options: Record<string, unknown> }) => AsyncIterable<ClaudeMsg>;
  createSdkMcpServer: (o: { name: string; version?: string; tools: unknown[] }) => unknown;
  tool: (name: string, desc: string, shape: Record<string, unknown>, handler: (a: Record<string, string>) => Promise<unknown>) => unknown;
  /** zod's z (the SDK's tool shapes are zod) */
  z: { string(): unknown };
};

export const loadClaudeLight = async (): Promise<ClaudeSDK> => {
  const [sdk, zod] = await Promise.all([import("@anthropic-ai/claude-agent-sdk"), import("zod")]);
  return { ...(sdk as unknown as Omit<ClaudeSDK, "z">), z: zod.z };
};

/** A light Claude run's options (the test reads them: no Bash, whatever the prompt asks). */
export const claudeLightOptions = (c: LightConfig, a: { cwd: string; configDir: string; pass: string; model?: string; abort: AbortController;
  mcp: unknown; remote?: string[] }): Record<string, unknown> => {
  const allowed = [...CLAUDE_LIGHT_ALLOW, ...(a.remote ?? []).map(n => "mcp__light__" + n)];
  const o: Record<string, unknown> = {
    cwd: a.cwd,
    env: {
      ...baseEnv(a.configDir),
      CLAUDE_CONFIG_DIR: a.configDir,
      ANTHROPIC_BASE_URL: `${c.credproxy}/v1/proxy/anthropic`,
      ANTHROPIC_AUTH_TOKEN: a.pass,
      DISABLE_TELEMETRY: "1",
      DISABLE_AUTOUPDATER: "1",
      CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC: "1",
      CLAUDE_AGENT_SDK_CLIENT_APP: "fleet-task-runner/0.1 light",
    },
    abortController: a.abort,
    systemPrompt: LIGHT_SYSTEM,
    settingSources: [],
    tools: ["WebSearch", "WebFetch"],
    allowedTools: allowed,
    disallowedTools: CLAUDE_LIGHT_DENY,
    // anything not on the list is refused, never asked
    canUseTool: async (name: string) => allowed.includes(name)
      ? { behavior: "allow", updatedInput: undefined }
      : { behavior: "deny", message: `${name} is not available here: no shell, no files. If the task needs it, call escalate.` },
    permissionMode: "default",
    mcpServers: { [CLAUDE_LIGHT_MCP]: a.mcp },
    strictMcpConfig: true,
    maxTurns: c.maxTurns ?? 16,
  };
  if (a.model) o.model = a.model;
  if (c.claudePath) o.pathToClaudeCodeExecutable = c.claudePath;
  return o;
};

export const claudeLight = (c: LightConfig, load: () => Promise<ClaudeSDK> = loadClaudeLight) =>
  async (r: LightRun): Promise<LightOutcome> => {
    const sdk = await load();
    const z = sdk.z;
    const s = runState(c, r.onProgress);
    // Claude Code needs a working directory and a config directory: both empty, both gone after
    const dir = mkdtempSync(join(tmpdir(), "light-"));
    const cwd = join(dir, "w"), configDir = join(dir, "c");
    mkdirSync(cwd);
    mkdirSync(configDir);
    const abort = new AbortController();
    const onAbort = () => abort.abort(r.signal.reason);
    r.signal.addEventListener("abort", onAbort, { once: true });
    const text = (t: string) => ({ content: [{ type: "text", text: t }] });
    const mcp = sdk.createSdkMcpServer({ name: CLAUDE_LIGHT_MCP, version: "1.0.0", tools: [
      ...(r.t.runtime?.tools ?? []).map(t => sdk.tool(t.alias,
        (t.description || t.name) + "\nPass arguments_json as a JSON object string matching " + JSON.stringify(t.inputSchema),
        { arguments_json: z.string() }, async ({ arguments_json }) => {
          try { return text(await r.t.runtime!.call(t.alias, JSON.parse(arguments_json))); }
          catch { return { ...text("Tool failed or unconfirmed. Verify before retrying."), isError: true }; }
        })),
      sdk.tool("final_answer", FINAL_DESC, { answer: z.string() }, async ({ answer }) => { s.final = answer; return text("delivered"); }),
      sdk.tool("escalate", ESCALATE_DESC, { reason: z.string() }, async ({ reason }) => {
        s.escalate = reason || "it needs a shell or files";
        r.onProgress("note", `escalate: ${clip(s.escalate, 200)}`);
        return text("handed over; stop now");
      }),
    ] });
    let final = "", failed: string | undefined, usage: Record<string, number> | undefined;
    try {
      const options = claudeLightOptions(c, { cwd, configDir, pass: r.t.pass, model: r.t.model, abort, mcp, remote: r.t.runtime?.tools.map(t => t.alias) });
      for await (const m of sdk.query({ prompt: lightPrompt(r.t), options })) {
        if (m.type === "assistant") {
          for (const b of m.message?.content ?? []) if (b.type === "tool_use" && b.name) r.onProgress("tool", `${b.name}${!b.name.startsWith("mcp__") && (b.input?.url || b.input?.query) ? " " + String(b.input.url ?? b.input.query).slice(0, 120) : ""}`);
        } else if (m.type === "result") {
          usage = m.usage;
          if (m.subtype === "success" && !m.is_error) final = m.result ?? "";
          else failed = (m.errors ?? []).join("; ") || m.result || m.subtype || "the turn failed";
        }
        if (s.escalate) break; // escalate ends the run at once
      }
    } catch (e) {
      if (!s.escalate) throw e;
    } finally {
      r.signal.removeEventListener("abort", onAbort);
      if (!abort.signal.aborted) abort.abort(new Error("done"));
      rmSync(dir, { recursive: true, force: true });
    }
    const u: Record<string, number> = {};
    for (const [k, v] of Object.entries(usage ?? {})) if (typeof v === "number") u[k] = v;
    u.fetches = s.fetches;
    if (s.escalate) return { final: "", escalate: s.escalate, usage: u };
    return { final: s.final ?? final, usage: u, failed: s.final === undefined ? failed : undefined };
  };

// --- the turn ---------------------------------------------------------------------

export type LightAgent = (r: LightRun) => Promise<LightOutcome>;

/** One light turn: run it, check its answer for the pass, hand back the result (never files). */
export const runLightTurn = async (agents: Record<string, LightAgent | undefined>, t: Task, onProgress: LightRun["onProgress"], signal: AbortSignal): Promise<TurnResult> => {
  const agent = agents[t.agent];
  if (!agent) return { ok: false, final: "", error_code: "agent_unavailable", error: `no light ${t.agent} on this runner` };
  try {
    const out = await agent({ t, signal, onProgress });
    if (leaksSecret(t.pass, [out.final, out.escalate ?? ""])) {
      return { ok: false, final: "", error_code: "secret_leak", error: "the output carried the turn's model pass; it was dropped", usage: out.usage };
    }
    if (out.escalate) return { ok: false, final: "", escalate: clip(out.escalate, 500), usage: out.usage };
    if (out.failed) return { ok: false, final: out.final, usage: out.usage, error_code: "turn_failed", error: clip(out.failed, 900) };
    if (!out.final.trim()) return { ok: false, final: "", usage: out.usage, error_code: "turn_failed", error: "the run ended with no answer" };
    return { ok: true, final: out.final, usage: out.usage };
  } catch (err) {
    const why = signal.aborted ? String((signal.reason as Error | undefined)?.message ?? "aborted") : "";
    return { ok: false, final: "", error_code: why === "timeout" ? "turn_timeout" : why ? "aborted" : "engine_error",
      error: clip(String((err as Error)?.message ?? err), 900) };
  }
};

export { createFetchCache };
