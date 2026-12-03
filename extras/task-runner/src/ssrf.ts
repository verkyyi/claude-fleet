// The light engine's network gate (docs/dev/TASK-RUNNER.md «Engines»): web_fetch
// runs IN the runner's process, inside the cluster, where it could reach far
// more than an outsider — pod and Service addresses, the cloud metadata service
// (169.254.169.254 on AWS, 100.100.100.200 on Alibaba Cloud), loopback ports with
// no auth. A copy (not an import) of the guard the 活页 report worker uses
// (core/space/src/upload/fetch-url.ts):
//
//   1. scheme http or https only; no user:pass@ in the URL
//   2. no internal host names: localhost · single-label · *.local / *.internal /
//      *.svc / *.cluster.local / …
//   3. an IP literal must be public (IPv4 private / loopback / link-local /
//      shared / reserved refused; IPv6 only 2000::/3 global unicast, an
//      IPv4-mapped address judged as its IPv4)
//   4. EVERY address the name resolves to must be public — checked in the
//      request's own `lookup`, so what is judged is what the connection is
//      made to: DNS rebinding (public when asked, private when connecting) has
//      no gap
//
// Redirects are followed by hand and every hop passes 1–4 again. Connections
// use this module's own Agents, never http(s).globalAgent: an environment proxy
// (NODE_USE_ENV_PROXY) would connect to the proxy and never call the lookup.
import { Agent as HttpsAgent, request as httpsRequest, type RequestOptions } from "node:https";
import { Agent as HttpAgent, request as httpRequest, type ClientRequest, type IncomingMessage } from "node:http";
import { lookup as dnsLookup, type LookupAddress } from "node:dns";
import { isIP } from "node:net";

export const FETCH_URL_MAX_LEN = 2048;

export class FetchUrlError extends Error {
  readonly code: string;
  constructor(code: string, message: string) {
    super(message);
    this.code = code;
  }
}

const BLOCKED_HOSTS = new Set(["localhost", "metadata", "metadata.google.internal", "kubernetes", "kubernetes.default"]);
const BLOCKED_SUFFIXES = [".local", ".localhost", ".internal", ".svc", ".cluster.local", ".lan", ".home.arpa", ".intranet", ".corp"];

const v4ToInt = (ip: string): number => ip.split(".").reduce((a, o) => (a << 8) + Number(o), 0) >>> 0;
/** Non-public IPv4 ranges (IANA special-purpose, globally reachable = false, plus multicast and reserved). */
const V4_BLOCKED: Array<[number, number]> = ([
  ["0.0.0.0", 8], ["10.0.0.0", 8], ["100.64.0.0", 10], ["127.0.0.0", 8], ["169.254.0.0", 16], ["172.16.0.0", 12],
  ["192.0.0.0", 24], ["192.0.2.0", 24], ["192.88.99.0", 24], ["192.168.0.0", 16], ["198.18.0.0", 15],
  ["198.51.100.0", 24], ["203.0.113.0", 24], ["224.0.0.0", 4], ["240.0.0.0", 4],
] as Array<[string, number]>).map(([base, bits]) => [v4ToInt(base), bits]);

const isPublicV4 = (ip: string): boolean => {
  const n = v4ToInt(ip);
  return !V4_BLOCKED.some(([base, bits]) => (n >>> (32 - bits)) === (base >>> (32 - bits)));
};

/** IPv6 as 8 16-bit groups (an embedded IPv4 tail too); null when unreadable. */
const v6Groups = (ip: string): number[] | null => {
  let s = ip.toLowerCase().split("%")[0]!;
  const tail = s.match(/(\d+\.\d+\.\d+\.\d+)$/);
  if (tail) {
    if (isIP(tail[1]!) !== 4) return null;
    const n = v4ToInt(tail[1]!);
    s = s.slice(0, -tail[1]!.length) + `${(n >>> 16).toString(16)}:${(n & 0xffff).toString(16)}`;
  }
  const halves = s.split("::");
  if (halves.length > 2) return null;
  const parse = (h: string) => (h ? h.split(":").map((g) => parseInt(g, 16)) : []);
  const head = parse(halves[0]!);
  const rest = halves.length === 2 ? parse(halves[1]!) : [];
  const fill = halves.length === 2 ? 8 - head.length - rest.length : 0;
  const all = [...head, ...Array(Math.max(fill, 0)).fill(0), ...rest];
  return all.length === 8 && all.every((g) => Number.isInteger(g) && g >= 0 && g <= 0xffff) ? all : null;
};

/**
 * Whether an address is public. Anything unreadable is false (the failing
 * direction is "do not fetch"). IPv6: 2000::/3 only, minus 2001::/23, the
 * documentation ranges and 6to4 (2002::/16 can embed a private IPv4).
 */
export const isPublicIp = (addr: string): boolean => {
  const ip = String(addr ?? "").trim().replace(/^\[|\]$/g, "");
  const fam = isIP(ip);
  if (fam === 4) return isPublicV4(ip);
  if (fam !== 6) return false;
  const g = v6Groups(ip);
  if (!g) return false;
  if (g.slice(0, 5).every((x) => x === 0) && g[5] === 0xffff) return isPublicV4(`${g[6]! >>> 8}.${g[6]! & 0xff}.${g[7]! >>> 8}.${g[7]! & 0xff}`);
  if ((g[0]! & 0xe000) !== 0x2000) return false;
  if ((g[0] === 0x2001 && (g[1]! < 0x0200 || g[1] === 0x0db8)) || g[0] === 0x2002) return false;
  if (g[0] === 0x3fff && g[1]! < 0x1000) return false;
  return true;
};

const isInternalName = (host: string): boolean => {
  const h = host.replace(/\.+$/, "");
  return BLOCKED_HOSTS.has(h) || !h.includes(".") || BLOCKED_SUFFIXES.some((s) => h.endsWith(s));
};

/** Rules 1–3 (no network): the parsed URL, or a FetchUrlError. Rule 4 is at connect time (guardedLookup). */
export const checkFetchUrl = (raw: string): URL => {
  const s = String(raw ?? "").trim();
  if (!s) throw new FetchUrlError("fetch_url_required", "no URL given");
  if (s.length > FETCH_URL_MAX_LEN) throw new FetchUrlError("fetch_url_too_long", `the URL is over ${FETCH_URL_MAX_LEN} characters`);
  let u: URL;
  try { u = new URL(s); } catch { throw new FetchUrlError("fetch_url_malformed", "the URL cannot be read"); }
  if (u.protocol !== "https:" && u.protocol !== "http:") throw new FetchUrlError("fetch_url_scheme", `only http(s) URLs are fetched (this is ${u.protocol.replace(/:$/, "")})`);
  if (u.username || u.password) throw new FetchUrlError("fetch_url_userinfo", "a URL with user:pass@ is not fetched");
  const host = u.hostname.toLowerCase().replace(/^\[|\]$/g, "");
  if (!host) throw new FetchUrlError("fetch_url_malformed", "the URL has no host");
  if (isIP(host)) {
    if (!isPublicIp(host)) throw new FetchUrlError("fetch_url_private", `${host} is not a public address`);
  } else if (isInternalName(host)) {
    throw new FetchUrlError("fetch_url_internal", `${host} is an internal name`);
  }
  return u;
};

export type Resolver = (host: string) => Promise<LookupAddress[]>;

const defaultResolver: Resolver = (host) => new Promise((resolve, reject) => {
  dnsLookup(host, { all: true, verbatim: true }, (err, addrs) => (err ? reject(err) : resolve(addrs)));
});

type LookupCb = (err: NodeJS.ErrnoException | null, address: string | LookupAddress[], family?: number) => void;

/**
 * The request's lookup: the connection is made to exactly the addresses this
 * lets through. Unresolvable ⇒ fetch_url_unresolvable; ANY answer not public ⇒
 * fetch_url_private (never pick a public one among them — that helps a bypass).
 */
export const guardedLookup = (resolve: Resolver = defaultResolver) =>
  (host: string, opts: { all?: boolean } | number | undefined, cb: LookupCb): void => {
    resolve(host).then((addrs) => {
      if (!addrs.length) return cb(new FetchUrlError("fetch_url_unresolvable", `${host} does not resolve`) as NodeJS.ErrnoException, "");
      const bad = addrs.find((a) => !isPublicIp(a.address));
      if (bad) return cb(new FetchUrlError("fetch_url_private", `${host} resolves to a non-public address (${bad.address})`) as NodeJS.ErrnoException, "");
      if (typeof opts === "object" && opts?.all) return cb(null, addrs);
      return cb(null, addrs[0]!.address, addrs[0]!.family);
    }, () => cb(new FetchUrlError("fetch_url_unresolvable", `${host} does not resolve`) as NodeJS.ErrnoException, ""));
  };

export type RequestFn = (url: URL, options: RequestOptions, cb: (res: IncomingMessage) => void) => ClientRequest;

export interface FetchedFile { bytes: Buffer; contentType: string | null; finalUrl: string; status: number }
export type UrlFetcher = (url: string) => Promise<FetchedFile>;

export interface FetcherOpts {
  /** tests: the request function (default: http(s).request with guardedLookup) */
  request?: RequestFn;
  resolve?: Resolver;
  timeoutMs?: number;
  maxBytes?: number;
  maxRedirects?: number;
  userAgent?: string;
}

const REDIRECT = new Set([301, 302, 303, 307, 308]);

/** This module's own Agents (no reuse): never the globalAgent an env proxy may replace. */
export const FETCH_AGENTS = { http: new HttpAgent({ keepAlive: false }), https: new HttpsAgent({ keepAlive: false }) } as const;

export const guardedRequest = (lookup: ReturnType<typeof guardedLookup>): RequestFn => (u, opts, cb) => u.protocol === "http:"
  ? httpRequest(u, { ...opts, agent: FETCH_AGENTS.http, lookup: lookup as never }, cb)
  : httpsRequest(u, { ...opts, agent: FETCH_AGENTS.https, lookup: lookup as never }, cb);

/** A GET with the gate on every hop, a byte cap counted as it reads, one deadline for all hops. */
export const createUrlFetcher = (o: FetcherOpts = {}): UrlFetcher => {
  const lookup = guardedLookup(o.resolve);
  const request: RequestFn = o.request ?? guardedRequest(lookup);
  const timeoutMs = o.timeoutMs ?? 15_000;
  const maxRedirects = o.maxRedirects ?? 4;
  const maxBytes = o.maxBytes ?? 2 * 1024 * 1024;
  return async (raw) => {
    const deadline = Date.now() + timeoutMs;
    let cur = checkFetchUrl(raw);
    for (let hop = 0; ; hop++) {
      const left = deadline - Date.now();
      if (left <= 0) throw new FetchUrlError("fetch_timeout", `not fetched within ${Math.round(timeoutMs / 1000)} s`);
      const got = await new Promise<{ res: IncomingMessage; body: Buffer | null }>((resolve, reject) => {
        let req: ClientRequest | null = null;
        const timer = setTimeout(() => {
          const e = new FetchUrlError("fetch_timeout", `not fetched within ${Math.round(timeoutMs / 1000)} s`);
          req?.destroy(e);
          reject(e);
        }, left);
        const done = (fn: () => void) => { clearTimeout(timer); fn(); };
        try {
          req = request(cur, { method: "GET", headers: { "user-agent": o.userAgent ?? "fleet-task-runner/1", accept: "*/*", "accept-encoding": "identity" } }, (res) => {
            const status = res.statusCode ?? 0;
            if (REDIRECT.has(status)) { res.resume(); return done(() => resolve({ res, body: null })); }
            const declared = Number(res.headers["content-length"]);
            if (Number.isFinite(declared) && declared > maxBytes) { req!.destroy(); return done(() => reject(new FetchUrlError("fetch_too_large", `over ${maxBytes} bytes`))); }
            const chunks: Buffer[] = [];
            let n = 0;
            res.on("data", (c: Buffer) => {
              n += c.length;
              if (n > maxBytes) { req!.destroy(); done(() => reject(new FetchUrlError("fetch_too_large", `over ${maxBytes} bytes`))); return; }
              chunks.push(c);
            });
            res.on("end", () => done(() => resolve({ res, body: Buffer.concat(chunks) })));
            res.on("error", (e) => done(() => reject(e)));
          });
          req.on("error", (e) => done(() => reject(e)));
          req.end();
        } catch (e) { done(() => reject(e)); }
      }).catch((e: unknown) => {
        if (e instanceof FetchUrlError) throw e;
        const code = (e as NodeJS.ErrnoException)?.code ?? "";
        throw new FetchUrlError("fetch_failed", `cannot fetch ${cur.hostname} (${code || (e as Error)?.message || "connection failed"})`);
      });
      const status = got.res.statusCode ?? 0;
      if (REDIRECT.has(status)) {
        const loc = got.res.headers.location;
        if (!loc) throw new FetchUrlError("fetch_http_status", `a ${status} redirect with no location`);
        if (hop >= maxRedirects) throw new FetchUrlError("fetch_too_many_redirects", `more than ${maxRedirects} redirects`);
        let next: string;
        try { next = new URL(loc, cur).toString(); } catch { throw new FetchUrlError("fetch_url_malformed", "the redirect cannot be read"); }
        cur = checkFetchUrl(next); // every hop through the gate again
        continue;
      }
      const ct = got.res.headers["content-type"];
      return { bytes: got.body ?? Buffer.alloc(0), contentType: typeof ct === "string" ? ct : null, finalUrl: cur.toString(), status };
    }
  };
};
