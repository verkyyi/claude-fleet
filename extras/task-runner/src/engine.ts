// One turn of one task: a fresh HOME and work directory, the agent's SDK run
// with an allowlisted environment, the result handed back. The two agents
// differ only in how they are started and where they keep their thread.
import { mkdirSync, rmSync } from "node:fs";
import { join } from "node:path";
import { baseEnv, clip, collectDir, collectOutputs, leaksSecret, packDir, seedDir, turnDirs, unpackDir, type TaskFile, type TaskOutput } from "./util.ts";

/** A claimed turn, as the hub hands it (api/task_runner.go runnerTaskView). */
export interface Task {
  id: string;
  agent: "claude" | "codex";
  /** full (the CLI, a sandboxed shell — absent from an older hub) or light (light.ts) */
  engine?: "full" | "light";
  model?: string;
  turn: number;
  attempt: number;
  prompt: string;
  thread_id?: string;
  archive?: string;
  files?: TaskFile[];
  deadline_s: number;
  lease_s: number;
  pass: string;
  /** a light turn after the first: the conversation's earlier lines and answers */
  history?: Array<{ role: "user" | "assistant"; text: string }>;
}

export interface TurnResult {
  ok: boolean;
  final: string;
  thread_id?: string;
  archive?: string;
  files?: TaskFile[];
  /** What the task left in outputs/ (any bytes): the hub keeps them (S3, else Postgres). */
  outputs?: TaskOutput[];
  usage?: Record<string, number>;
  error_code?: string;
  error?: string;
  /** a light turn that needs the full engine, and why: the hub queues it there (once a turn) */
  escalate?: string;
}

/** What an agent adapter is given for one turn. */
export interface AgentRun {
  home: string;
  work: string;
  env: Record<string, string>;
  prompt: string;
  model?: string;
  resume?: string;
  signal: AbortSignal;
  onProgress: (kind: "tool" | "note", text: string) => void;
}

export interface AgentOutcome {
  threadId?: string;
  final: string;
  usage?: Record<string, number>;
  failed?: string;
}

/** One agent: how to start it, and where under HOME its threads live. */
export interface Agent {
  /** The directory (relative to HOME) whose contents resume a thread. */
  threadDir: string;
  /** The child environment's provider half: base URL and the pass. */
  env(pass: string): Record<string, string>;
  run(r: AgentRun): Promise<AgentOutcome>;
}

export interface EngineConfig {
  workRoot: string;
  agents: Record<string, Agent>;
  archiveMax?: number;
  files?: { maxFiles: number; maxBytes: number };
  outputs?: { maxFiles: number; maxBytes: number };
  keep?: boolean;
}

/** Where a task leaves files to hand back, under its working directory. */
export const OUTPUTS = "outputs";
const OUTPUTS_NOTE = "(Files you want to hand back to the person — reports, images, data — go in ./outputs/ in the working directory; they are kept for 30 days.)";

export const runTurn = async (cfg: EngineConfig, t: Task, onProgress: AgentRun["onProgress"], signal: AbortSignal): Promise<TurnResult> => {
  const agent = cfg.agents[t.agent];
  if (!agent) return { ok: false, final: "", error_code: "agent_unavailable", error: `no ${t.agent} on this runner` };
  const { dir, home, work } = turnDirs(cfg.workRoot, t.id);
  try {
    seedDir(work, t.files);
    mkdirSync(join(work, OUTPUTS), { recursive: true });
    let resume = t.thread_id || undefined;
    let prompt = t.prompt;
    if (resume && !(t.archive && unpackDir(t.archive, join(home, agent.threadDir)))) {
      // the archive ran out (14 days) or was too big to keep: a fresh thread
      onProgress("note", "the earlier conversation is no longer kept; this turn starts fresh with the files it left");
      resume = undefined;
      prompt = `(This continues an earlier task whose conversation is no longer available; its files are in the working directory.)\n\n${t.prompt}`;
    }
    if (t.turn <= 1 && !resume) prompt = `${prompt}\n\n${OUTPUTS_NOTE}`;
    const env = { ...baseEnv(home), ...agent.env(t.pass) };
    const out = await agent.run({ home, work, env, prompt, model: t.model, resume, signal, onProgress });
    const files = collectDir(work, cfg.files ?? { maxFiles: 20, maxBytes: 512 * 1024 });
    const { outputs, dropped } = collectOutputs(join(work, OUTPUTS), cfg.outputs ?? { maxFiles: 20, maxBytes: 25 * 1024 * 1024 });
    if (dropped) onProgress("note", `${dropped} file(s) in ${OUTPUTS}/ were over the limits (20 files, 25 MB) and not kept`);
    if (leaksSecret(t.pass, [out.final, ...files.map((f) => f.content), ...outputs.map((o) => Buffer.from(o.data, "base64").toString("latin1"))])) {
      return { ok: false, final: "", thread_id: out.threadId, error_code: "secret_leak", error: "the output carried the turn's model pass; it was dropped" };
    }
    const archive = out.threadId ? packDir(join(home, agent.threadDir), cfg.archiveMax ?? 12 * 1024 * 1024) : "";
    if (out.failed) {
      return { ok: false, final: out.final, thread_id: out.threadId, archive, files, outputs, usage: out.usage, error_code: "turn_failed", error: clip(out.failed, 900) };
    }
    return { ok: true, final: out.final, thread_id: out.threadId, archive, files, outputs, usage: out.usage };
  } catch (err) {
    const why = signal.aborted ? String((signal.reason as Error | undefined)?.message ?? "aborted") : "";
    return { ok: false, final: "", error_code: why === "timeout" ? "turn_timeout" : why ? "aborted" : "engine_error",
      error: clip(String((err as Error)?.message ?? err), 900) };
  } finally {
    if (!cfg.keep) rmSync(dir, { recursive: true, force: true });
  }
};
