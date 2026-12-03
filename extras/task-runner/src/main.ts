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
//
// The token is never put in any child's environment: each agent gets PATH,
// HOME, its proxy's address and the turn's own pass, nothing else.
import { readFileSync } from "node:fs";
import { dirname } from "node:path";
import { hostname } from "node:os";
import { claudeAgent, codexAgent } from "./agents.ts";
import { httpHub } from "./hub.ts";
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

const worker = createWorker({
  hub: httpHub(hubURL, token, runner),
  engine: { workRoot: env("TASK_RUNNER_WORKDIR", "/tmp/tasks"), agents: { claude: claudeAgent(agentsCfg), codex: codexAgent(agentsCfg) } },
  concurrency: Math.max(1, Math.min(8, Number(env("TASK_RUNNER_CONCURRENCY", "3")) || 3)),
});

process.on("SIGTERM", () => {
  console.log("task-runner: SIGTERM — no new claims; running turns get 60 s");
  void worker.stop(60_000).then(() => process.exit(0));
});
console.log(`task-runner: ${runner} claiming from ${hubURL} (models via ${credproxy})`);
await worker.loop();
