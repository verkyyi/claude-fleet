// What every turn needs, whichever agent runs it: the throwaway directories,
// the child's environment (an ALLOWLIST — nothing of the runner's own), the
// thread archive, the files a turn leaves and the leak check on its output.
import { existsSync, mkdirSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { dirname, join, relative, resolve, sep } from "node:path";
import { gunzipSync, gzipSync } from "node:zlib";

export interface TaskFile { path: string; content: string }

/** A relative path that stays inside its directory and is not hidden. */
export const safeRelPath = (p: string): boolean => {
  if (!p || p.length > 200 || p.startsWith("/") || p.includes("\\") || p.includes("\0")) return false;
  return p.split("/").every((seg) => seg !== "" && seg !== "." && seg !== ".." && !seg.startsWith("."));
};

/** Writes files under root (an unsafe path is skipped); how many were written. */
export const seedDir = (root: string, files: ReadonlyArray<TaskFile> | undefined): number => {
  let n = 0;
  for (const f of files ?? []) {
    if (!safeRelPath(f.path)) continue;
    const to = resolve(root, f.path);
    if (!to.startsWith(resolve(root) + sep)) continue;
    mkdirSync(dirname(to), { recursive: true });
    writeFileSync(to, f.content);
    n++;
  }
  return n;
};

/** The text files a turn left: hidden entries and node_modules skipped, binary-looking files skipped. */
export const collectDir = (root: string, lim: { maxFiles: number; maxBytes: number }): TaskFile[] => {
  const out: TaskFile[] = [];
  let bytes = 0;
  const walk = (dir: string): boolean => {
    for (const name of readdirSync(dir).sort()) {
      if (name.startsWith(".") || name === "node_modules") continue;
      const abs = join(dir, name);
      const st = statSync(abs);
      if (st.isDirectory()) {
        if (!walk(abs)) return false;
        continue;
      }
      if (!st.isFile()) continue;
      if (out.length >= lim.maxFiles || bytes + st.size > lim.maxBytes) return false;
      const buf = readFileSync(abs);
      if (buf.includes(0)) continue; // not text
      bytes += st.size;
      out.push({ path: relative(root, abs).split(sep).join("/"), content: buf.toString("utf8") });
    }
    return true;
  };
  if (existsSync(root)) walk(root);
  return out;
};

/** A file the task hands back from outputs/: any bytes, base64. */
export interface TaskOutput { path: string; data: string; size: number }

/** Everything under root (outputs/), binary included, hidden entries skipped; stops at the limits. */
export const collectOutputs = (root: string, lim: { maxFiles: number; maxBytes: number }): { outputs: TaskOutput[]; dropped: number } => {
  const outputs: TaskOutput[] = [];
  let bytes = 0;
  let dropped = 0;
  const walk = (dir: string) => {
    for (const name of readdirSync(dir).sort()) {
      if (name.startsWith(".")) continue;
      const abs = join(dir, name);
      const st = statSync(abs);
      if (st.isDirectory()) {
        walk(abs);
        continue;
      }
      if (!st.isFile()) continue;
      const rel = relative(root, abs).split(sep).join("/");
      if (!safeRelPath(rel) || outputs.length >= lim.maxFiles || bytes + st.size > lim.maxBytes) {
        dropped++;
        continue;
      }
      bytes += st.size;
      outputs.push({ path: rel, data: readFileSync(abs).toString("base64"), size: st.size });
    }
  };
  if (existsSync(root)) walk(root);
  return { outputs, dropped };
};

/** A directory tree as gzip+base64 of {relative path: base64 content}; "" when empty or over max. */
export const packDir = (dir: string, max: number, omitSecrets: string[] = []): string => {
  if (!existsSync(dir)) return "";
  let sensitive = false;
  const files: Record<string, string> = {};
  const walk = (d: string) => {
    for (const e of readdirSync(d, { withFileTypes: true })) {
      const f = join(d, e.name);
      if (e.isDirectory()) walk(f);
      else if (e.isFile()) {
        const name = relative(dir, f).split(sep).join("/");
        const data = readFileSync(f);
        if (omitSecrets.some(secret => secret && (data.includes(secret) || name.includes(secret)))) {
          sensitive = true;
          return;
        }
        files[name] = data.toString("base64");
      }
    }
  };
  walk(dir);
  if (sensitive || !Object.keys(files).length) return "";
  const packed = gzipSync(Buffer.from(JSON.stringify(files))).toString("base64");
  return packed.length > max ? "" : packed;
};

/** Puts packDir's output back under dir; false when there was nothing usable. */
export const unpackDir = (packed: string, dir: string): boolean => {
  if (!packed) return false;
  let files: Record<string, string>;
  try {
    files = JSON.parse(gunzipSync(Buffer.from(packed, "base64")).toString("utf8"));
  } catch {
    return false;
  }
  const root = resolve(dir);
  let n = 0;
  for (const [rel, b64] of Object.entries(files)) {
    const to = resolve(root, rel);
    if (!to.startsWith(root + sep) || rel.split("/").includes("..")) continue;
    mkdirSync(dirname(to), { recursive: true });
    writeFileSync(to, Buffer.from(b64, "base64"));
    n++;
  }
  return n > 0;
};

/**
 * Whether any text carries the secret (plain, base64, base64url, hex, reversed,
 * or with its separators dropped). A shell in the task can read its agent's
 * environment, so the pass cannot be hidden from it; it is stopped at the exit.
 */
export const leaksSecret = (secret: string, texts: Iterable<string>): boolean => {
  if (secret.length < 8) return false;
  const forms = [secret, Buffer.from(secret).toString("base64").replace(/=+$/, ""), Buffer.from(secret).toString("base64url"),
    Buffer.from(secret).toString("hex"), [...secret].reverse().join(""), secret.replace(/[-_.]/g, "")].filter((x) => x.length >= 8);
  for (const t of texts) {
    const flat = t.replace(/\s+/g, "");
    const lower = flat.toLowerCase();
    if (forms.some((f) => flat.includes(f) || lower.includes(f.toLowerCase()))) return true;
  }
  return false;
};

/** The base of every child's environment: nothing the runner holds. */
export const baseEnv = (home: string, path = process.env.PATH || "/usr/local/bin:/usr/bin:/bin"): Record<string, string> => ({
  PATH: path,
  HOME: home,
  LANG: "C.UTF-8",
  TMPDIR: join(home, "tmp"),
});

/** A turn's own directories under root: removed whole after the turn. */
export const turnDirs = (root: string, ref: string) => {
  const dir = join(root, ref);
  rmSync(dir, { recursive: true, force: true });
  const home = join(dir, "home"), work = join(dir, "work");
  for (const d of [home, work, join(home, "tmp")]) mkdirSync(d, { recursive: true, mode: 0o700 });
  return { dir, home, work };
};

export const clip = (s: string, n: number): string => (s.length <= n ? s : s.slice(0, n) + "…");
