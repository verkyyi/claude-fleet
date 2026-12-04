// Sites (docs/dev/TASK-RUNNER.md «Sites»): an ack runner runs Codex only and says so when it claims.
import { test } from "node:test";
import assert from "node:assert/strict";
import { enginesConfig, siteConfig } from "../src/site.ts";
import { httpHub } from "../src/hub.ts";

test("site config: aws runs both by default, ack keeps codex alone, nonsense refuses to start", () => {
  assert.deepEqual(siteConfig({}), { site: "aws", agents: ["claude", "codex"], dropped: [] });
  assert.deepEqual(siteConfig({ TASK_RUNNER_SITE: "ack" }), { site: "ack", agents: ["codex"], dropped: ["claude"] });
  assert.deepEqual(siteConfig({ TASK_RUNNER_SITE: "ACK", TASK_RUNNER_AGENTS: "codex" }), { site: "ack", agents: ["codex"], dropped: [] });
  assert.throws(() => siteConfig({ TASK_RUNNER_SITE: "ack", TASK_RUNNER_AGENTS: "claude" }), /run nothing/);
  assert.throws(() => siteConfig({ TASK_RUNNER_SITE: "mars" }), /aws or ack/);
  assert.throws(() => siteConfig({ TASK_RUNNER_AGENTS: "gemini" }), /claude, codex/);
});

test("engines: full,light by default, light alone for a node with no shell sandbox, nonsense refuses", () => {
  assert.deepEqual(enginesConfig({}), ["full", "light"]);
  assert.deepEqual(enginesConfig({ TASK_RUNNER_ENGINES: "full" }), ["full"]);
  assert.deepEqual(enginesConfig({ TASK_RUNNER_ENGINES: " Light " }), ["light"]);
  assert.deepEqual(enginesConfig({ TASK_RUNNER_ENGINES: "light,full,light" }), ["light", "full"]);
  assert.throws(() => enginesConfig({ TASK_RUNNER_ENGINES: "" }), /empty/);
  assert.throws(() => enginesConfig({ TASK_RUNNER_ENGINES: "," }), /empty/);
  assert.throws(() => enginesConfig({ TASK_RUNNER_ENGINES: "heavy" }), /full, light/);
});

test("the claim says the runner's site and agents", async () => {
  const bodies: any[] = [];
  const fake = (async (_url: string, init: { body: string }) => {
    bodies.push(JSON.parse(init.body));
    return new Response(JSON.stringify({ tasks: [] }), { status: 200 });
  }) as unknown as typeof fetch;
  await httpHub("http://hub", "tok", "r1", fake, { site: "ack", agents: ["codex"] }).claim(2);
  await httpHub("http://hub", "tok", "r1", fake).claim(1);
  assert.equal(bodies[0].site, "ack");
  assert.deepEqual(bodies[0].agents, ["codex"]);
  assert.equal(bodies[0].runner, "r1");
  assert.ok(!("site" in bodies[1]) && !("agents" in bodies[1]), "an old-style claim stays as it was");
});
