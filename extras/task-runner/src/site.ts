// Where this runner runs and what it may run (docs/dev/TASK-RUNNER.md «Sites»).
//
//   TASK_RUNNER_SITE    aws (default) · ack — the Shenzhen ACK cluster
//   TASK_RUNNER_AGENTS  claude,codex (default) — what it says it runs when it claims
//
// An ack runner runs Codex ONLY: Claude may not run inside ACK. The hub holds
// that rule itself (it never hands an ack runner a Claude turn); here the
// claude agent is not even built, and its image carries no Claude SDK or CLI.
export type Site = "aws" | "ack";
export type AgentName = "claude" | "codex";

export interface SiteConfig {
  site: Site;
  agents: AgentName[];
  /** what was asked for and dropped, for the start line */
  dropped: string[];
}

export const siteConfig = (env: Record<string, string | undefined>): SiteConfig => {
  const raw = (env.TASK_RUNNER_SITE ?? "").trim().toLowerCase();
  if (raw !== "" && raw !== "aws" && raw !== "ack") throw new Error(`TASK_RUNNER_SITE is aws or ack, not ${JSON.stringify(raw)}`);
  const site: Site = raw === "ack" ? "ack" : "aws";
  const asked = (env.TASK_RUNNER_AGENTS ?? "claude,codex").split(",").map((a) => a.trim().toLowerCase()).filter(Boolean);
  const agents: AgentName[] = [];
  const dropped: string[] = [];
  for (const a of asked) {
    if (a !== "claude" && a !== "codex") throw new Error(`TASK_RUNNER_AGENTS is a list of claude, codex, not ${JSON.stringify(a)}`);
    if (site === "ack" && a !== "codex") dropped.push(a);
    else if (!agents.includes(a)) agents.push(a);
  }
  if (agents.length === 0) throw new Error(`this runner would run nothing (site ${site}, agents ${asked.join(",") || "none"})`);
  return { site, agents, dropped };
};

export type EngineName = "full" | "light";

/** TASK_RUNNER_ENGINES: full,light (default) · full · light. light alone is a
 *  runner whose node cannot start a shell sandbox (the ack nodes: no user
 *  namespaces) — it never takes a full turn; the hub runs those in aws. */
export const enginesConfig = (env: Record<string, string | undefined>): EngineName[] => {
  const asked = (env.TASK_RUNNER_ENGINES ?? "full,light").split(",").map((e) => e.trim().toLowerCase()).filter(Boolean);
  const out: EngineName[] = [];
  for (const e of asked) {
    if (e !== "full" && e !== "light") throw new Error(`TASK_RUNNER_ENGINES is full, light or full,light, not ${JSON.stringify(asked.join(","))}`);
    if (!out.includes(e)) out.push(e);
  }
  if (out.length === 0) throw new Error("TASK_RUNNER_ENGINES is empty: this runner would run nothing");
  return out;
};
