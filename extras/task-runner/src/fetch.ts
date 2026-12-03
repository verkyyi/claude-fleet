// The light engine's web_fetch (a copy of the 活页 report worker's
// reports/runner/fetch-page.ts + fetch-cache.ts): GET through the SSRF gate
// (ssrf.ts), ≤ 4 hops, 15 s, ≤ 2 MB, scripts / styles / tags stripped, back to
// the model as {status, finalUrl, title, text ≤ 12000 characters}. A page that
// opened (status < 400) is kept in this process for 30 minutes under its
// normalized URL (utm_* and #fragment dropped), so turns running side by side
// do not each fetch the same page; the cache lives only as long as the process.
import { createUrlFetcher, FetchUrlError, type FetcherOpts, type UrlFetcher } from "./ssrf.ts";

export const PAGE_TEXT_MAX = 12_000;
export const FETCH_UA = "fleet-task-runner/1 (+https://tokenman.io)";

export interface FetchedPage { status: number; finalUrl: string; title: string; text: string }
export type PageFetcher = (url: string) => Promise<FetchedPage>;

const ENTITIES: Record<string, string> = { amp: "&", lt: "<", gt: ">", quot: '"', apos: "'", nbsp: " ", "#39": "'" };
const decode = (s: string): string => s
  .replace(/&#x([0-9a-f]{1,6});/gi, (_, h: string) => { const n = parseInt(h, 16); return n > 0 && n < 0x110000 ? String.fromCodePoint(n) : " "; })
  .replace(/&#(\d{1,7});/g, (_, d: string) => { const n = Number(d); return n > 0 && n < 0x110000 ? String.fromCodePoint(n) : " "; })
  .replace(/&([a-z]+|#39);/gi, (m, k: string) => ENTITIES[k.toLowerCase()] ?? m);

/** HTML → plain text: scripts, styles, noscript, svg, comments and tags out, whitespace folded. */
export const pageText = (body: string, contentType: string | null): { title: string; text: string } => {
  const html = !contentType || /html|xml/i.test(contentType) || /^\s*</.test(body);
  if (!html) return { title: "", text: body.replace(/\s+/g, " ").trim() };
  const title = decode((body.match(/<title[^>]*>([\s\S]*?)<\/title>/i)?.[1] ?? "").replace(/\s+/g, " ").trim());
  const text = decode(body
    .replace(/<!--[\s\S]*?-->/g, " ")
    .replace(/<(script|style|noscript|svg|template|title)\b[\s\S]*?<\/\1\s*>/gi, " ")
    .replace(/<[^>]+>/g, " "))
    .replace(/\s+/g, " ").trim();
  return { title, text };
};

const TEXTY = /^(text\/|application\/(json|xml|xhtml\+xml|rss\+xml|atom\+xml|ld\+json))/i;

export const createPageFetcher = (o: Pick<FetcherOpts, "request" | "resolve"> & { fetcher?: UrlFetcher } = {}): PageFetcher => {
  const get = o.fetcher ?? createUrlFetcher({ ...o, userAgent: FETCH_UA, timeoutMs: 15_000, maxBytes: 2 * 1024 * 1024, maxRedirects: 4 });
  return async (url) => {
    const f = await get(url);
    const ct = f.contentType;
    if (ct && !TEXTY.test(ct)) return { status: f.status, finalUrl: f.finalUrl, title: "", text: `(not a text page: ${ct.split(";")[0]}, ${f.bytes.length} bytes)` };
    const { title, text } = pageText(f.bytes.toString("utf8"), ct);
    return { status: f.status, finalUrl: f.finalUrl, title: title.slice(0, 300), text: text.slice(0, PAGE_TEXT_MAX) };
  };
};

/** The cache key: utm_* and #fragment dropped, host lower-cased; unreadable ⇒ the trimmed string. */
export const normalizeFetchUrl = (raw: string): string => {
  const s = String(raw ?? "").trim();
  try {
    const u = new URL(s);
    u.hash = "";
    for (const k of [...u.searchParams.keys()]) if (/^utm_/i.test(k)) u.searchParams.delete(k);
    u.hostname = u.hostname.toLowerCase();
    return u.toString();
  } catch { return s; }
};

/** An in-process TTL cache of fetch results (the JSON handed to the model). */
export const createFetchCache = (ttlMs = 30 * 60_000, max = 500, now = () => Date.now()) => {
  const m = new Map<string, { at: number; json: string }>();
  return {
    get(url: string): string | null {
      const k = normalizeFetchUrl(url);
      const e = m.get(k);
      if (!e) return null;
      if (now() - e.at > ttlMs) { m.delete(k); return null; }
      return e.json;
    },
    set(url: string, json: string) {
      const k = normalizeFetchUrl(url);
      m.delete(k);
      m.set(k, { at: now(), json });
      while (m.size > max) m.delete(m.keys().next().value as string);
    },
    get size() { return m.size; },
  };
};
export type FetchCache = ReturnType<typeof createFetchCache>;

/**
 * One web_fetch call as the model sees it: the page, or {error, message}
 * (a code and one sentence — never a stack). Cached when it opened.
 */
export const webFetch = async (fetchPage: PageFetcher, cache: FetchCache | null, url: string): Promise<{ json: string; cached: boolean }> => {
  const hit = cache?.get(url);
  if (hit) return { json: hit, cached: true };
  try {
    const page = await fetchPage(url);
    const json = JSON.stringify(page);
    if (page.status < 400) cache?.set(url, json);
    return { json, cached: false };
  } catch (e) {
    const code = e instanceof FetchUrlError ? e.code : "fetch_failed";
    const message = e instanceof FetchUrlError ? e.message : "the page could not be opened";
    return { json: JSON.stringify({ error: code, message }), cached: false };
  }
};
