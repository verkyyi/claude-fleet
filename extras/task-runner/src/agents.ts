// The two agents, each through its own SDK, both through the cluster
// credential proxy with the turn's pass as their API key (docs/dev/TASK-RUNNER.md
// «The model pass»). The SDKs are imported lazily: the tests never load them.
import { mkdirSync } from "node:fs";
import { join } from "node:path";
import type { Agent, AgentRun, AgentOutcome } from "./engine.ts";

export interface AgentsConfig {
  /** The cluster credential proxy, e.g. http://fleet-credproxy.fleet-workers.svc.cluster.local */
  credproxy: string;
  /** Refuse to run when the agent's shell sandbox cannot start. */
  requireSandbox: boolean;
  /** Paths a Claude task's shell may never read (the runner's token mount). */
  denyRead: string[];
  /** Codex's model when the task names none ("" = Codex's own default). */
  codexModel: string;
  claudePath?: string;
  codexPath?: string;
}

type Msg = { type: string; subtype?: string; session_id?: string; result?: string; is_error?: boolean;
  usage?: Record<string, number>; message?: { content?: Array<{ type: string; name?: string; input?: Record<string, unknown> }> };
  errors?: string[] };

const toolLine = (name: string, input: Record<string, unknown> | undefined): string => {
  if (name.startsWith("mcp__")) return name;
  const arg = input?.file_path ?? input?.path ?? input?.command ?? input?.pattern ?? input?.url ?? input?.query ?? "";
  return `${name}${arg ? " " + String(arg).slice(0, 120) : ""}`;
};

export const claudeAgent = (c: AgentsConfig, load = () => import("@anthropic-ai/claude-agent-sdk")): Agent => ({
  threadDir: ".claude/projects",
  env: (pass) => ({
    ANTHROPIC_BASE_URL: `${c.credproxy}/v1/proxy/anthropic`,
    ANTHROPIC_AUTH_TOKEN: pass,
    DISABLE_TELEMETRY: "1",
    DISABLE_AUTOUPDATER: "1",
    CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC: "1",
    CLAUDE_AGENT_SDK_CLIENT_APP: "fleet-task-runner/0.1",
  }),
  async run(r: AgentRun): Promise<AgentOutcome> {
    const { query } = (await load()) as unknown as { query: (a: { prompt: string; options: Record<string, unknown> }) => AsyncIterable<Msg> };
    const abort = new AbortController();
    r.signal.addEventListener("abort", () => abort.abort(r.signal.reason), { once: true });
    const options: Record<string, unknown> = {
      cwd: r.work,
      env: { ...r.env, CLAUDE_CONFIG_DIR: join(r.home, ".claude") },
      abortController: abort,
      permissionMode: "bypassPermissions",
      allowDangerouslySkipPermissions: true,
      settingSources: [],
      sandbox: {
        enabled: true,
        failIfUnavailable: c.requireSandbox,
        autoAllowBashIfSandboxed: true,
        allowUnsandboxedCommands: false,
        filesystem: { denyRead: c.denyRead },
        // the turn's pass and the runner's token mount are unset / unreadable for the shell
        credentials: {
          envVars: [{ name: "ANTHROPIC_AUTH_TOKEN", mode: "deny" }],
          files: c.denyRead.map((path) => ({ path, mode: "deny" })),
        },
      },
    };
    if (r.mcpURL) {
      options.mcpServers = { tokenman: { type: "http", url: r.mcpURL, alwaysLoad: true } };
      options.strictMcpConfig = true;
    }
    if (r.model) options.model = r.model;
    if (r.resume) options.resume = r.resume;
    if (c.claudePath) options.pathToClaudeCodeExecutable = c.claudePath;
    let threadId = r.resume, final = "", failed: string | undefined, usage: Record<string, number> | undefined;
    for await (const m of query({ prompt: r.prompt, options })) {
      if (m.session_id) threadId = m.session_id;
      if (m.type === "assistant") {
        for (const b of m.message?.content ?? []) if (b.type === "tool_use" && b.name) r.onProgress("tool", toolLine(b.name, b.input));
      } else if (m.type === "result") {
        usage = m.usage;
        if (m.subtype === "success" && !m.is_error) final = m.result ?? "";
        else failed = (m.errors ?? []).join("; ") || m.result || m.subtype || "the turn failed";
      }
    }
    return { threadId, final, usage, failed };
  },
});

type CodexEvent = { type: string; thread_id?: string; usage?: Record<string, number>; error?: { message?: string }; message?: string;
  item?: { type: string; text?: string; command?: string; query?: string; server?: string; tool?: string; changes?: Array<{ path: string }> } };
type CodexThread = { id: string | null; runStreamed(input: string, o?: { signal?: AbortSignal }): Promise<{ events: AsyncIterable<CodexEvent> }> };
type CodexCtor = new (o: Record<string, unknown>) => { startThread(o: Record<string, unknown>): CodexThread; resumeThread(id: string, o: Record<string, unknown>): CodexThread };

export const CODEX_PROVIDER = "fleet";
export const CODEX_PASS_ENV = "FLEET_TASK_PASS";

export const codexAgent = (c: AgentsConfig, load = () => import("@openai/codex-sdk")): Agent => ({
  threadDir: ".codex/sessions",
  env: (pass) => ({ [CODEX_PASS_ENV]: pass }),
  async run(r: AgentRun): Promise<AgentOutcome> {
    const { Codex } = (await load()) as unknown as { Codex: CodexCtor };
    const model = r.model || c.codexModel;
    const config: Record<string, unknown> = {
      model_provider: CODEX_PROVIDER,
      model_providers: { [CODEX_PROVIDER]: { name: CODEX_PROVIDER, base_url: `${c.credproxy}/v1/proxy/codex`, env_key: CODEX_PASS_ENV, wire_api: "responses" } },
      features: { apps: false, plugins: false },
      analytics: { enabled: false },
    };
    if (r.mcpURL) {
      // Non-interactive runs cannot answer an approval prompt. Only the
      // per-turn aliases the user approved on this revision are eligible.
      if (!r.approvedAliases?.length) throw Error("missing tool approval");
      config.mcp_servers = { tokenman: {
        url: r.mcpURL, required: true, tool_timeout_sec: 60,
        enabled_tools: r.approvedAliases,
        tools: Object.fromEntries(r.approvedAliases.map(alias => [alias, { approval_mode: "approve" }])),
      } };
    }
    if (model) config.model = model;
    // codex refuses a CODEX_HOME that does not exist (the throwaway home starts empty)
    const codexHome = join(r.home, ".codex");
    mkdirSync(codexHome, { recursive: true, mode: 0o700 });
    const codex = new Codex({ ...(c.codexPath ? { codexPathOverride: c.codexPath } : {}), config,
      env: { ...r.env, CODEX_HOME: codexHome } });
    const opts = { workingDirectory: r.work, skipGitRepoCheck: true, sandboxMode: "workspace-write", networkAccessEnabled: true,
      webSearchMode: "live", approvalPolicy: "never" };
    const thread = r.resume ? codex.resumeThread(r.resume, opts) : codex.startThread(opts);
    let threadId = r.resume, final = "", failed: string | undefined, usage: Record<string, number> | undefined;
    const { events } = await thread.runStreamed(r.prompt, { signal: r.signal });
    for await (const e of events) {
      if (e.type === "thread.started" && e.thread_id) threadId = e.thread_id;
      else if (e.type === "turn.completed") usage = e.usage;
      else if (e.type === "turn.failed") failed = e.error?.message ?? "the turn failed";
      else if (e.type === "error") failed = e.message ?? "error";
      else if (e.type === "item.started" && e.item) {
        if (e.item.type === "command_execution") r.onProgress("tool", `Bash ${String(e.item.command ?? "").slice(0, 120)}`);
        else if (e.item.type === "web_search") r.onProgress("tool", `WebSearch ${String(e.item.query ?? "").slice(0, 120)}`);
        else if (e.item.type === "mcp_tool_call") r.onProgress("tool", `${e.item.server}.${e.item.tool}`);
      } else if (e.type === "item.completed" && e.item) {
        if (e.item.type === "agent_message") final = e.item.text ?? "";
        else if (e.item.type === "file_change") r.onProgress("tool", `Write ${(e.item.changes ?? []).map((x) => x.path.split("/").pop()).join(", ").slice(0, 120)}`);
      }
    }
    return { threadId: thread.id ?? threadId, final, usage, failed };
  },
});
