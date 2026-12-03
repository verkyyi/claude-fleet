// The loop: claim up to the free slots, run each turn with a heartbeat that
// carries its progress and hears a stop, hand the end in.
import { runTurn, type EngineConfig, type Task, type TurnResult } from "./engine.ts";
import type { Hub } from "./hub.ts";

export interface WorkerConfig {
  hub: Hub;
  engine: EngineConfig;
  concurrency: number;
  heartbeatMs?: number;
  idleMs?: number;
  log?: (line: string) => void;
}

export const createWorker = (c: WorkerConfig) => {
  const log = c.log ?? ((l: string) => console.log(l));
  const running = new Map<string, AbortController>();
  let stopping = false;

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
      const res = await runTurn(c.engine, t, (kind, text) => pending.push({ kind, text }), stop.signal);
      if (stop.signal.aborted && String((stop.signal.reason as Error)?.message) === "stopped") res.error_code = "stopped";
      await beat();
      return res;
    } finally {
      clearInterval(hb);
      clearTimeout(timer);
      running.delete(t.id);
    }
  };

  const handle = async (t: Task) => {
    const started = Date.now();
    const res = await runOne(t);
    for (let i = 0; i < 3; i++) {
      try {
        await c.hub.result(t.id, res);
        break;
      } catch (err) {
        log(`task-runner: ${t.id}: result: ${(err as Error).message}`);
        await new Promise((r) => setTimeout(r, 2000 * (i + 1)));
      }
    }
    log(`task-runner: ${t.id} turn ${t.turn} ${t.agent} ${res.ok ? "ok" : res.error_code} ${Math.round((Date.now() - started) / 1000)}s`);
  };

  return {
    running,
    /** One claim pass: how many turns it started. */
    async tick(): Promise<number> {
      const free = c.concurrency - running.size;
      if (free <= 0 || stopping) return 0;
      const tasks = await c.hub.claim(free);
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
