// The member UI and the schedule editor consume the same redacted view.
export const RUNTIME = "/v1/me/runtime";
export type Preset = {
  tier: "builtin" | "marketplace";
  id: string; name: string; registered?: boolean; setup_required?: boolean; category: string; url: string; auth: string[]; docs: string; zh: string; en: string;
};
export type Connection = {
  tier: Preset["tier"] | "custom";
  id: string; preset: string; endpoint?: string; host: string; auth: string; status: string; workspace?: string; tools: string[];
};
export type Picks = Record<string, string[]>;
export type Profile = {
  profile: string; name: string; revision: number; agent: string; model: string; engine: string;
  site: string; instructions?: string; tools: Picks; ready: boolean;
};
export type Runtime = {
  connections: Connection[]; presets: Preset[]; profiles: Profile[]; models: Record<string, string[] | null>;
  remote: boolean; recent?: { ref: string; url: string; updated: number; version_id: string }[] | null;
  sealed: boolean; runner: boolean; livepage_signup: boolean; light: boolean; cn: boolean; tokens_left?: number;
};
export type Review = {
  id: string; ticket: string; auth: string; host?: string; endpoint?: string; status: string;
  account?: string; workspace_id?: string; workspace?: string; authorize?: string; profile?: string; remote_revoked?: boolean; remote_revocation?: string;
  catalog?: { name: string; digest: string; description: string; inputSchema: unknown; read_only: boolean }[];
};

export function scheduleEnvironment(spec: { profile?: string; agent?: string; repo?: string; mcp?: string[] }) {
  if (spec.profile) return { profile: spec.profile };
  return { agent: spec.agent ?? "", repo: spec.repo ?? "", ...(spec.mcp ? { mcp: spec.mcp } : {}), ...(spec.profile === "" ? { profile: "" } : {}) };
}

export function selectedTools(picks: Picks, id: string, tool: string, checked: boolean): Picks {
  const next = { ...picks };
  const before = Object.hasOwn(picks, id) ? picks[id] : [];
  const list = checked ? Array.from(new Set([...before, tool])) : before.filter(n => n !== tool);
  if (list.length) next[id] = list;
  else delete next[id];
  return next;
}

export const toolCount = (p: Picks) => Object.values(p).flat().length;
export const authName = (auth: string) => ({ oauth: "OAuth", bearer: "Bearer", "x-api-key": "X-API-Key", tokenman: "Tokenman" }[auth] || auth);
