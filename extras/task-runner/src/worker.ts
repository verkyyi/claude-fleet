// The loop: claim up to the free slots, run each turn with a heartbeat that
// carries its progress and hears a stop, hand the end in. Full turns (a CLI
// and a sandbox each) and light turns (in-process, light.ts) have slots apart.
import { attachRuntime } from "./runtime.ts";
import { runTurn, turnMessage, type EngineConfig, type Task, type TurnResult } from "./engine.ts";
import { runLightTurn, type LightAgent } from "./light.ts";
import type { Hub } from "./hub.ts";

export interface WorkerConfig {
  hub: Hub;
  engine: EngineConfig;
  concurrency: number;
  /** the light engine's agents (none: this runner runs full only) and its slots */
  light?: { agents: Record<string, LightAgent | undefined>; concurrency: number };
  heartbeatMs?: number;
  idleMs?: number;
  log?: (line: string) => void;
}

export const createWorker = (c: WorkerConfig) => {
  const log = c.log ?? ((l: string) => console.log(l));
  const running = new Map<string, AbortController>();
  const lightRunning = new Set<string>();
  let stopping = false;
  const isLight = (t: Task) => t.engine === "light";

  const runOne = async (t: Task): Promise<TurnResult> => {
    const stop = new AbortController();
    running.set(t.id, stop);
    const timer = setTimeout(() => stop.abort(new Error("timeout")), Math.max(60, t.deadline_s - 30) * 1000);
    let pending: Array<{ kind: string; text: string }> = [];
    const beat = async () => {
      const batch = pending.splice(0, 50);
      try {
        const r = await c.hub.events(t.id, batch);
        if (r.cancel && !stop.signal.aborted) stop.abort(new Error(r.gone ? "lease_lost" : "stopped"));
      } catch (err) {
        pending = batch.concat(pending); // try them again at the next beat
        log(`task-runner: ${t.id}: heartbeat: ${(err as Error).message}`);
      }
    };
    const hb = setInterval(() => void beat(), c.heartbeatMs ?? 20_000);
    try {
      const progress = (kind: "tool" | "note", text: string) => { pending.push({ kind, text: turnMessage(t, text) }); };
      if (t.profile) {
        try { t.runtime = await attachRuntime(c.hub, t, stop.signal, progress); }
        catch { return { ok: false, final: "", error_code: "runtime_unavailable", error: "Check the cloud profile and its MCP connections." }; }
      }
      const res = isLight(t)
        ? await runLightTurn(c.light?.agents ?? {}, t, progress, stop.signal)
        : await runTurn(c.engine, t, progress, stop.signal);
      if (res.error) res.error = turnMessage(t, res.error);
      if (stop.signal.aborted && String((stop.signal.reason as Error)?.message) === "stopped") res.error_code = "stopped";
      await beat();
      return res;
    } finally {
      t.runtime?.close();
      clearInterval(hb);
      clearTimeout(timer);
      running.delete(t.id);
    }
  };

  const handle = async (t: Task) => {
    const started = Date.now();
    if (isLight(t)) lightRunning.add(t.id);
    let res: TurnResult;
    try {
      res = await runOne(t);
    } finally {
      lightRunning.delete(t.id);
    }
    for (let i = 0; i < 3; i++) {
      try {
        await c.hub.result(t.id, res);
        break;
      } catch (err) {
        log(`task-runner: ${t.id}: result: ${(err as Error).message}`);
        await new Promise((r) => setTimeout(r, 2000 * (i + 1)));
      }
    }
    log(`task-runner: ${t.id} turn ${t.turn} ${t.agent} ${t.engine ?? "full"} ${res.ok ? "ok" : res.escalate ? "escalated" : res.error_code} ${Math.round((Date.now() - started) / 1000)}s`);
  };

  return {
    running,
    /** One claim pass: how many turns it started. */
    async tick(): Promise<number> {
      if (stopping) return 0;
      const freeFull = Math.max(0, c.concurrency - (running.size - lightRunning.size));
      const freeLight = c.light ? Math.max(0, c.light.concurrency - lightRunning.size) : 0;
      if (freeFull + freeLight <= 0) return 0;
      const tasks = c.light ? await c.hub.claim(freeFull + freeLight, freeFull) : await c.hub.claim(freeFull);
      for (const t of tasks) void handle(t);
      return tasks.length;
    },
    async loop() {
      while (!stopping) {
        let got = 0;
        try {
          got = await this.tick();
        } catch (err) {
          log(`task-runner: claim: ${(err as Error).message}`);
        }
        if (!got) await new Promise((r) => setTimeout(r, c.idleMs ?? 1000)); // the claim itself waited
      }
    },
    /** Stop claiming; give running turns until graceMs, then abort them (the hub re-queues). */
    async stop(graceMs: number) {
      stopping = true;
      const until = Date.now() + graceMs;
      while (running.size && Date.now() < until) await new Promise((r) => setTimeout(r, 500));
      for (const a of running.values()) a.abort(new Error("shutdown"));
    },
  };
};
