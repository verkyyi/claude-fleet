// fleet task runner — `node src/main.ts` (docs/dev/TASK-RUNNER.md).
//
//   TASK_RUNNER_HUB_URL          the hub (in the cluster: its Service, http://ccquota-hub.fleet-hub.svc.cluster.local)
//   TASK_RUNNER_TOKEN_FILE       the service token's file (a Secret mount), read once at start
//   TASK_RUNNER_CREDPROXY        the cluster credential proxy (http://fleet-credproxy.fleet-workers.svc.cluster.local)
//   TASK_RUNNER_ID               this runner's name in the claims (default: the hostname)
//   TASK_RUNNER_CONCURRENCY      turns at once (default 3)
//   TASK_RUNNER_WORKDIR          where each turn's directories go (default /tmp/tasks)
//   TASK_RUNNER_CODEX_MODEL      Codex's model when the task names none ("" = Codex's default)
//   TASK_RUNNER_REQUIRE_SANDBOX  1 (default): a Claude turn whose shell sandbox cannot start fails instead of running unsandboxed
//   TASK_RUNNER_SITE             aws (default) · ack (the Shenzhen ACK cluster: Codex only — src/site.ts)
//   TASK_RUNNER_AGENTS           claude,codex (default); an ack runner keeps codex alone
//   TASK_RUNNER_ENGINES          full,light (default) · full · light — light = in-process SDK runs, no shell (src/light.ts);
//                                light alone: a node with no shell sandbox (ack) — no full turn is ever taken
//   TASK_RUNNER_LIGHT_CONCURRENCY light turns at once, beside the full ones (default 16)
//   TASK_RUNNER_LIGHT_CODEX_MODEL a light Codex turn's model when the task names none (default TASK_RUNNER_CODEX_MODEL, else gpt-6-sol)
//
// The token is never put in any child's environment: each agent gets PATH,
// HOME, its proxy's address and the turn's own pass, nothing else.
import { readFileSync } from "node:fs";
import { dirname } from "node:path";
import { hostname } from "node:os";
import { claudeAgent, codexAgent } from "./agents.ts";
import { claudeLight, codexLight, createFetchCache, type LightAgent } from "./light.ts";
import type { Agent } from "./engine.ts";
import { httpHub } from "./hub.ts";
import { enginesConfig, siteConfig, type EngineName } from "./site.ts";
import { createWorker } from "./worker.ts";

const env = (k: string, d = "") => (process.env[k] ?? d).trim();
const hubURL = env("TASK_RUNNER_HUB_URL");
const tokenFile = env("TASK_RUNNER_TOKEN_FILE", "/var/run/task-runner/token");
const credproxy = env("TASK_RUNNER_CREDPROXY", "http://fleet-credproxy.fleet-workers.svc.cluster.local").replace(/\/+$/, "");
const runner = env("TASK_RUNNER_ID") || hostname().replace(/[^A-Za-z0-9._-]/g, "-").slice(0, 60);

let token = "";
try {
  token = readFileSync(tokenFile, "utf8").trim();
} catch {
  /* said below */
}
if (!hubURL || !token) {
  console.error(`task-runner: missing ${!hubURL ? "TASK_RUNNER_HUB_URL" : `the token (${tokenFile})`}; not starting`);
  process.exit(2);
}

const agentsCfg = {
  credproxy,
  requireSandbox: env("TASK_RUNNER_REQUIRE_SANDBOX", "1") !== "0",
  denyRead: [dirname(tokenFile)],
  codexModel: env("TASK_RUNNER_CODEX_MODEL"),
  ...(env("TASK_RUNNER_CLAUDE_BIN") ? { claudePath: env("TASK_RUNNER_CLAUDE_BIN") } : {}),
  ...(env("TASK_RUNNER_CODEX_BIN") ? { codexPath: env("TASK_RUNNER_CODEX_BIN") } : {}),
};
// the token leaves the process's own environment too (it never was there by default)
delete process.env.TASK_RUNNER_TOKEN;

let where;
try {
  where = siteConfig(process.env);
} catch (e) {
  console.error(`task-runner: ${(e as Error).message}; not starting`);
  process.exit(2);
}
if (where.dropped.length) console.log(`task-runner: site ${where.site} runs ${where.agents.join(",")} only (not ${where.dropped.join(",")})`);
let engines: EngineName[] = [];
try {
  engines = enginesConfig(process.env);
} catch (e) {
  console.error(`task-runner: ${(e as Error).message}; not starting`);
  process.exit(2);
}
const fullOn = engines.includes("full");
const lightOn = engines.includes("light");

// only the agents this runner runs are built: an ack runner never builds
// Claude's; a light-only runner builds no full agent at all
const agents: Record<string, Agent> = {};
if (fullOn && where.agents.includes("claude")) agents.claude = claudeAgent(agentsCfg);
if (fullOn && where.agents.includes("codex")) agents.codex = codexAgent(agentsCfg);

// the light engine: the same agents, in-process (an ack runner: Codex alone, as above)
const lightCfg = { credproxy, codexModel: env("TASK_RUNNER_LIGHT_CODEX_MODEL") || agentsCfg.codexModel, cache: createFetchCache(),
  ...(agentsCfg.claudePath ? { claudePath: agentsCfg.claudePath } : {}) };
const lightAgents: Record<string, LightAgent> = {};
if (lightOn && where.agents.includes("claude")) lightAgents.claude = claudeLight(lightCfg);
if (lightOn && where.agents.includes("codex")) lightAgents.codex = codexLight(lightCfg);

const worker = createWorker({
  hub: httpHub(hubURL, token, runner, fetch, { site: where.site, agents: where.agents, ...(lightOn ? { engines } : {}) }),
  engine: { workRoot: env("TASK_RUNNER_WORKDIR", "/tmp/tasks"), agents },
  // no full slots on a light-only runner: its claims say engines [light]
  concurrency: fullOn ? Math.max(1, Math.min(8, Number(env("TASK_RUNNER_CONCURRENCY", "3")) || 3)) : 0,
  ...(lightOn ? { light: { agents: lightAgents, concurrency: Math.max(1, Math.min(24, Number(env("TASK_RUNNER_LIGHT_CONCURRENCY", "16")) || 16)) } } : {}),
});

process.on("SIGTERM", () => {
  console.log("task-runner: SIGTERM — no new claims; running turns get 60 s");
  void worker.stop(60_000).then(() => process.exit(0));
});
console.log(`task-runner: ${runner} (site ${where.site}: ${where.agents.join(",")} · engines ${engines.join(",")}) claiming from ${hubURL} (models via ${credproxy})`);
await worker.loop();
