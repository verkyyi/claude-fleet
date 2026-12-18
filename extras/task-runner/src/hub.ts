// The runner's three routes on the hub's service door (api/task_runner.go).
import type { Task, TurnResult } from "./engine.ts";

export interface Hub {
  mcp?(task: Task, body: Record<string, unknown>, signal: AbortSignal): Promise<any>;
  /** max turns; maxFull of them full (light-capable runners only; undefined = max) */
  claim(max: number, maxFull?: number): Promise<Task[]>;
  events(id: string, events: Array<{ kind: string; text: string }>): Promise<{ cancel: boolean; gone: boolean }>;
  result(id: string, r: TurnResult): Promise<void>;
}

export class HubError extends Error {
  status: number;
  constructor(status: number, msg: string) {
    super(msg);
    this.status = status;
  }
}

export const httpHub = (base: string, token: string, runner: string, fetchFn: typeof fetch = fetch,
  where: { site?: string; agents?: string[]; engines?: string[] } = {}): Hub => {
  const post = async (path: string, body: unknown, timeoutMs = 30_000, signal?: AbortSignal): Promise<{ status: number; json: any }> => {
    const res = await fetchFn(`${base.replace(/\/+$/, "")}/v1/svc/tasks/${path}`, {
      method: "POST",
      headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
      body: JSON.stringify({ runner, ...(body as object) }),
      signal: signal ? AbortSignal.any([AbortSignal.timeout(timeoutMs), signal]) : AbortSignal.timeout(timeoutMs),
      redirect: "error",
    });
    const text = await res.text();
    let json: any = null;
    try { json = JSON.parse(text); } catch { /* a plain-text refusal */ }
    return { status: res.status, json };
  };
  return {
    async claim(max, maxFull) {
      // a long poll: the hub holds an empty claim up to wait_s for a new turn
      // site + agents: the hub hands this runner only its own pool's turns;
      // engines: what it runs (none said: full only) — no full slot free ⇒ light only
      let engines = where.engines;
      if (engines?.includes("light") && maxFull === 0) engines = ["light"];
      const r = await post("claim", { max, runtime_v1: true, wait_s: 20, ...(where.site ? { site: where.site } : {}),
        ...(where.agents ? { agents: where.agents } : {}),
        ...(engines ? { engines } : {}), ...(engines && maxFull ? { max_full: maxFull } : {}) }, 45_000);
      if (r.status !== 200) throw new HubError(r.status, `claim: HTTP ${r.status} ${String(r.json?.error ?? "").slice(0, 160)}`);
      return (r.json?.tasks ?? []) as Task[];
    },
    async mcp(task, body, signal) {
      const r = await post(task.id + "/mcp", { ...body, lease: task.tool_lease, turn: task.turn, attempt: task.attempt }, 55_000, signal);
      if (r.status !== 200 || !r.json) throw new HubError(r.status, "MCP connection or lease unavailable");
      return r.json;
    },
    async events(id, events) {
      const r = await post(`${id}/events`, { events });
      if (r.status === 409 || r.status === 404) return { cancel: true, gone: true };
      if (r.status !== 200) throw new HubError(r.status, `events: HTTP ${r.status}`);
      return { cancel: Boolean(r.json?.cancel), gone: false };
    },
    async result(id, res) {
      const r = await post(`${id}/result`, res, 120_000);
      if (r.status !== 200 && r.status !== 409) throw new HubError(r.status, `result: HTTP ${r.status} ${String(r.json?.error ?? "").slice(0, 160)}`);
    },
  };
};
