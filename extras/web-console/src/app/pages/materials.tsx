// 快速物料台 (phase 1): pick a scene pack, a product and a topic → one
// finished piece — a textless hero image from one of three models, its copy,
// the platform's size. Everything the page draws comes from the hub's tables
// (GET /v1/materials/config: packs, products and their facts, drivers,
// limits) — nothing is listed twice. The Chinese title, the QR code and the
// brand mark (the fact book's brand) are set here on a canvas over the image: an image model writes
// Chinese wrong, so it is never asked to.
import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import QRCode from "qrcode";
import { Copy, Download, ImageDown, Loader2, RefreshCw, Sparkles } from "lucide-react";
import { toast } from "sonner";
import { Button } from "@/components/ui/button";
import { Badge } from "@/components/ui/badge";
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from "@/components/ui/card";
import { Label } from "@/components/ui/label";
import { Textarea } from "@/components/ui/textarea";
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from "@/components/ui/select";
import { cn } from "@/lib/utils";
import { usePage, useShell } from "../Shell";

type Fact = { value: string; source: string };
type Section = { key: string; label: string; needs: string[] };
type Pack = { key: string; label: string; hint: string; platform: string; width: number; height: number; layout: string; qr: boolean; sections: Section[] };
type Product = { id: string; name: string; positioning: Fact | null; selling_points: Fact[] | null; prices: Fact[] | null; cases: Fact[] | null; url: Fact | null; has: Record<string, boolean> };
// sub: the image comes out of the subscription pool (cost 0, metered as pool usage); why: not ready, why
type Driver = { name: string; label: string; model: string; ready: boolean; why?: string; sub?: boolean };
type Limit = { limit: number; used: number; reset: string };
type Config = { facts_configured: boolean; brand: string; packs: Pack[]; products: Product[]; drivers: Driver[]; fact_words: Record<string, string>; facts_version: string;
  default_driver?: string; default_note?: string;
  limits: Record<string, Limit>; text: { engine: string; model: string; ready: boolean } };
type CopyOut = { title: string; subtitle?: string; sections: Record<string, string>; hashtags?: string[] };
type Missing = { section: string; label: string; needs: string[] };
type Item = { id: string; pack: string; product: string; topic: string; driver: string; model: string; state: string; error?: string;
  copy?: CopyOut; missing?: Missing[]; width: number; height: number; cost_usd: number; asset?: string; created: string };

async function call<T>(path: string, body?: unknown): Promise<T> {
  const r = await fetch(`/v1/materials/${path}`, { method: body ? "POST" : "GET", cache: "no-store",
    headers: body ? { "Content-Type": "application/json", "X-Fleet-Webchat": "1" } : {}, ...(body ? { body: JSON.stringify(body) } : {}) });
  const j = await r.json().catch(() => ({}));
  if (!r.ok) throw Object.assign(new Error(j.error || (r.status === 403 || r.status === 404 ? "物料台未对你开放" : `请求失败（${r.status}）`)), { body: j });
  return j as T;
}

export default function MaterialsPage() {
  usePage("快速物料台");
  const { me } = useShell();
  if (!me) return <div className="p-8" role="status">正在读取…</div>;
  return me.materials ? <Desk /> : <div className="p-8" role="status">404 · 页面不存在</div>;
}

function Desk() {
  const [cfg, setCfg] = useState<Config | null>(null);
  const [history, setHistory] = useState<Item[]>([]);
  const [pack, setPack] = useState("moments");
  const [product, setProduct] = useState("");
  const [topic, setTopic] = useState("");
  const [driver, setDriver] = useState("");
  const [current, setCurrent] = useState<Item | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");

  const reload = useCallback(async () => {
    const [c, h] = await Promise.all([call<Config>("config"), call<{ items: Item[] }>("history")]);
    setCfg(c);
    setHistory(h.items);
    setProduct((p) => p || c.products.find((x) => x.has.positioning)?.id || "");
    setDriver((d) => d || c.default_driver || c.drivers.find((x) => x.ready)?.name || c.drivers[0]?.name || "");
  }, []);
  useEffect(() => { reload().catch((e) => setError(String(e.message || e))); }, [reload]);

  // a running piece: read it until it ends
  useEffect(() => {
    if (!current || current.state !== "running") return;
    const timer = setInterval(async () => {
      try {
        const it = await call<Item>(`item/${current.id}`);
        if (it.state !== "running") { setCurrent(it); void reload(); if (it.state === "failed") toast.error(it.error || "生成失败"); }
      } catch { /* the next tick tries again */ }
    }, 2000);
    return () => clearInterval(timer);
  }, [current, reload]);

  const packDef = cfg?.packs.find((p) => p.key === pack);
  const prodDef = cfg?.products.find((p) => p.id === product);
  const lacking = useMemo(() => (packDef && prodDef ? packDef.sections.filter((s) => s.needs.some((n) => !prodDef.has[n])) : []), [packDef, prodDef]);
  const img = cfg?.limits.image;
  const over = !!img && img.used >= img.limit;

  const start = async (body: Record<string, string>) => {
    setBusy(true); setError("");
    try {
      const it = await call<Item>("generate", body);
      setCurrent(it);
      void reload();
    } catch (e) {
      setError((e as Error).message);
    } finally { setBusy(false); }
  };

  if (!cfg) return <div className="p-8" role="status">{error || "正在读取…"}</div>;
  return (
    <div className="mx-auto grid max-w-6xl gap-4 p-4 lg:grid-cols-[360px_1fr]">
      <Card>
        <CardHeader>
          <CardTitle className="flex items-center gap-2"><Sparkles className="size-4" />{cfg.brand ? `${cfg.brand} ` : ""}快速物料台</CardTitle>
          <CardDescription>
            今日图片 {img?.used ?? 0}/{img?.limit ?? 0} 张{over ? "（已用完，北京时间明天 0 点恢复）" : ""}
          </CardDescription>
        </CardHeader>
        <CardContent className="grid gap-4">
          {cfg.facts_configured ? null : (
            <div role="alert" className="rounded-lg border border-destructive/50 p-3 text-sm">
              <div className="font-medium">事实库未配置</div>
              <div className="text-muted-foreground text-xs">文案里的产品、价格、案例只从事实库来；管理员配置后才能生成。</div>
            </div>
          )}
          <div className="grid gap-2">
            <Label>场景包</Label>
            <div className="grid grid-cols-2 gap-2">
              {cfg.packs.map((p) => (
                <button key={p.key} type="button" onClick={() => setPack(p.key)}
                  className={cn("rounded-lg border p-2 text-start text-sm", pack === p.key ? "border-primary bg-muted" : "hover:bg-muted/50")}>
                  <div className="font-medium">{p.label}</div>
                  <div className="text-muted-foreground text-xs">{p.width}×{p.height}</div>
                </button>
              ))}
            </div>
            {packDef ? <p className="text-muted-foreground text-xs">{packDef.hint}</p> : null}
          </div>
          <div className="grid gap-2">
            <Label>产品</Label>
            <Select value={product} onValueChange={setProduct}>
              <SelectTrigger><SelectValue placeholder="选择产品" /></SelectTrigger>
              <SelectContent>
                {cfg.products.map((p) => (
                  <SelectItem key={p.id} value={p.id} disabled={!p.has.positioning}>{p.name}{p.has.positioning ? "" : "（事实库缺定位）"}</SelectItem>
                ))}
              </SelectContent>
            </Select>
            {lacking.length ? (
              <p className="text-xs text-amber-700 dark:text-amber-400">
                {`事实库缺 ${[...new Set(lacking.flatMap((s) => s.needs.filter((n) => !prodDef?.has[n])))].map((n) => cfg.fact_words[n] || n).join("、")}，不生成「${lacking.map((s) => s.label).join("」「")}」`}
              </p>
            ) : null}
          </div>
          <div className="grid gap-2">
            <Label htmlFor="mat-topic">主题</Label>
            <Textarea id="mat-topic" rows={3} maxLength={300} value={topic} onChange={(e) => setTopic(e.target.value)}
              placeholder="这次要推什么？例如：新年团队版限时开通" />
          </div>
          <div className="grid gap-2">
            <Label>出图模型</Label>
            <Select value={driver} onValueChange={setDriver}>
              <SelectTrigger><SelectValue /></SelectTrigger>
              <SelectContent>
                {cfg.drivers.map((d) => <SelectItem key={d.name} value={d.name} disabled={!d.ready}>{d.label}{d.ready ? "" : d.sub ? "（不可用）" : "（未配置）"}</SelectItem>)}
              </SelectContent>
            </Select>
            {cfg.drivers.find((d) => d.name === driver)?.sub ? <p className="text-muted-foreground text-xs" data-testid="mat-sub">走平台订阅，不另计费</p> : null}
            {cfg.default_note ? <p className="text-muted-foreground text-xs" role="note">{cfg.default_note}</p> : null}
          </div>
          {!cfg.text.ready ? <p className="text-destructive text-xs">文案通道未配置，暂时只能换模型重出已有的作品</p> : null}
          <Button disabled={busy || over || !cfg.facts_configured || !topic.trim() || !product || !driver || current?.state === "running"}
            onClick={() => start({ pack, product, topic: topic.trim(), driver })}>
            {busy || current?.state === "running" ? <Loader2 className="animate-spin" /> : <Sparkles />}生成一件成品
          </Button>
          {error ? <p className="text-destructive text-sm" role="alert">{error}</p> : null}
        </CardContent>
      </Card>

      <div className="grid min-w-0 gap-4">
        {current ? <Result cfg={cfg} item={current} busy={busy || over} onRedraw={(d) => start({ from: current.id, driver: d })} /> : (
          <Card><CardContent className="text-muted-foreground p-8 text-sm">选场景包、产品，写一句主题，点「生成一件成品」。成品与历史都存在 hub 上，随时能找回、下载。</CardContent></Card>
        )}
        <Card>
          <CardHeader><CardTitle className="text-base">历史</CardTitle></CardHeader>
          <CardContent>
            {history.length === 0 ? <p className="text-muted-foreground text-sm">还没有生成过</p> : (
              <div className="grid grid-cols-2 gap-3 sm:grid-cols-3 md:grid-cols-4">
                {history.map((h) => (
                  <button key={h.id} type="button" onClick={() => setCurrent(h)}
                    className={cn("overflow-hidden rounded-lg border text-start text-xs", current?.id === h.id && "border-primary")}>
                    <div className="bg-muted flex aspect-square items-center justify-center">
                      {h.asset ? <img src={h.asset} alt="" loading="lazy" className="size-full object-cover" /> :
                        <span className="text-muted-foreground">{h.state === "running" ? "生成中…" : "失败"}</span>}
                    </div>
                    <div className="p-2">
                      <div className="truncate font-medium">{h.copy?.title || h.topic}</div>
                      <div className="text-muted-foreground truncate">
                        {cfg.packs.find((p) => p.key === h.pack)?.label} · {cfg.products.find((p) => p.id === h.product)?.name} · {h.driver}
                      </div>
                      <div className="text-muted-foreground">{new Date(h.created).toLocaleString()}</div>
                    </div>
                  </button>
                ))}
              </div>
            )}
          </CardContent>
        </Card>
      </div>
    </div>
  );
}

function Result({ cfg, item, busy, onRedraw }: { cfg: Config; item: Item; busy: boolean; onRedraw: (driver: string) => void }) {
  const pack = cfg.packs.find((p) => p.key === item.pack);
  const product = cfg.products.find((p) => p.id === item.product);
  const [other, setOther] = useState(cfg.drivers.find((d) => d.ready && d.name !== item.driver)?.name || "");
  const canvas = useRef<HTMLCanvasElement>(null);
  const [drawn, setDrawn] = useState(false);

  useEffect(() => {
    setDrawn(false);
    if (!item.asset || !pack || !canvas.current) return;
    let live = true;
    void compose(canvas.current, item, pack, cfg.brand, pack.qr ? product?.url?.value : undefined).then(() => { if (live) setDrawn(true); });
    return () => { live = false; };
  }, [item, pack, product, cfg.brand]);

  const download = () => {
    canvas.current?.toBlob((b) => {
      if (!b) return;
      const a = document.createElement("a");
      a.href = URL.createObjectURL(b);
      a.download = `${cfg.brand || "物料"}-${pack?.label || item.pack}-${item.id}.png`;
      a.click();
      setTimeout(() => URL.revokeObjectURL(a.href), 5000);
    }, "image/png");
  };
  const copyText = (t: string) => navigator.clipboard.writeText(t).then(() => toast.success("已复制"), () => toast.error("复制失败"));
  const all = item.copy ? [item.copy.title, item.copy.subtitle, ...(pack?.sections || []).map((s) => item.copy!.sections[s.key]).filter(Boolean),
    (item.copy.hashtags || []).map((h) => `#${h}`).join(" ")].filter(Boolean).join("\n\n") : "";

  return (
    <Card>
      <CardHeader>
        <CardTitle className="flex flex-wrap items-center gap-2 text-base">
          {pack?.label} · {product?.name}
          <Badge variant="outline">{item.driver}</Badge>
          {item.state === "running" ? <Badge><Loader2 className="animate-spin" />生成中</Badge> : null}
          {item.state === "failed" ? <Badge variant="destructive">失败</Badge> : null}
          {cfg.drivers.find((d) => d.name === item.driver)?.sub ? <Badge variant="secondary">订阅</Badge>
            : item.cost_usd ? <span className="text-muted-foreground text-xs font-normal">${item.cost_usd.toFixed(3)}</span> : null}
        </CardTitle>
        <CardDescription>{item.topic}</CardDescription>
      </CardHeader>
      <CardContent className="grid gap-4 md:grid-cols-2">
        <div className="grid content-start gap-2">
          {item.state === "failed" ? <p className="text-destructive text-sm" role="alert">{item.error}</p> : null}
          {item.state === "running" ? <div className="bg-muted flex aspect-square items-center justify-center rounded-lg text-sm">正在写文案、出图，约 1–2 分钟…</div> : null}
          <canvas ref={canvas} className={cn("w-full rounded-lg border", !item.asset && "hidden")} aria-label="成品预览" />
          {item.asset ? (
            <div className="flex flex-wrap gap-2">
              <Button size="sm" onClick={download} disabled={!drawn}><Download />下载成品</Button>
              <Button size="sm" variant="outline" asChild><a href={`${item.asset}?download=1`}><ImageDown />下载原图</a></Button>
            </div>
          ) : null}
          {item.copy ? (
            <div className="flex flex-wrap items-center gap-2">
              <Select value={other} onValueChange={setOther}>
                <SelectTrigger className="h-8 w-48"><SelectValue placeholder="换一个模型" /></SelectTrigger>
                <SelectContent>
                  {cfg.drivers.map((d) => <SelectItem key={d.name} value={d.name} disabled={!d.ready}>{d.label}</SelectItem>)}
                </SelectContent>
              </Select>
              <Button size="sm" variant="outline" disabled={busy || !other || item.state === "running"} onClick={() => onRedraw(other)}><RefreshCw />换模型重出</Button>
            </div>
          ) : null}
        </div>
        <div className="grid content-start gap-3 text-sm">
          {item.copy ? (
            <>
              <div className="flex items-center justify-between"><span className="font-medium">配套文案</span>
                <Button size="sm" variant="ghost" onClick={() => copyText(all)}><Copy />复制全部</Button></div>
              <Block label="标题" text={item.copy.title} onCopy={copyText} />
              {item.copy.subtitle ? <Block label="副标题" text={item.copy.subtitle} onCopy={copyText} /> : null}
              {(pack?.sections || []).filter((s) => item.copy!.sections[s.key]).map((s) => <Block key={s.key} label={s.label} text={item.copy!.sections[s.key]} onCopy={copyText} />)}
              {item.copy.hashtags?.length ? <Block label="话题" text={item.copy.hashtags.map((h) => `#${h}`).join(" ")} onCopy={copyText} /> : null}
            </>
          ) : null}
          {item.missing?.length ? (
            <div className="rounded-lg border border-dashed p-3 text-xs">
              <div className="mb-1 font-medium">没有生成的部分</div>
              {item.missing.map((m) => <div key={m.section}>「{m.label}」：事实库缺 {m.needs.map((n) => cfg.fact_words[n] || n).join("、")}</div>)}
            </div>
          ) : null}
        </div>
      </CardContent>
    </Card>
  );
}

function Block({ label, text, onCopy }: { label: string; text: string; onCopy: (t: string) => void }) {
  return (
    <div className="rounded-lg border p-3">
      <div className="text-muted-foreground mb-1 flex items-center justify-between text-xs">{label}
        <button type="button" className="hover:text-foreground" onClick={() => onCopy(text)} aria-label={`复制${label}`}><Copy className="size-3.5" /></button></div>
      <div className="whitespace-pre-wrap">{text}</div>
    </div>
  );
}

const FONT = `"PingFang SC", "Noto Sans SC", "Microsoft YaHei", sans-serif`;

// compose draws the finished piece: the image cover-fit to the pack's size,
// a band where the title goes, the title and subtitle, the brand mark (none without a brand) and
// (for a pack that wants one) the product's link as a QR code.
async function compose(cv: HTMLCanvasElement, item: Item, pack: Pack, brand: string, qrURL?: string) {
  const W = pack.width, H = pack.height;
  cv.width = W; cv.height = H;
  const ctx = cv.getContext("2d")!;
  const img = new Image();
  img.src = item.asset!;
  await img.decode();
  const s = Math.max(W / img.width, H / img.height);
  ctx.drawImage(img, (W - img.width * s) / 2, (H - img.height * s) / 2, img.width * s, img.height * s);
  const title = item.copy?.title || "", sub = item.copy?.subtitle || "";
  const unit = Math.min(W, H);
  const pad = Math.round(unit * 0.07);
  let box: { x: number; y: number; w: number; h: number };
  if (pack.layout === "cover") box = { x: 0, y: 0, w: Math.round(W * 0.55), h: H };
  else if (pack.layout === "poster") box = { x: 0, y: 0, w: W, h: Math.round(H * 0.34) };
  else box = { x: 0, y: Math.round(H * 0.64), w: W, h: H - Math.round(H * 0.64) };
  const g = pack.layout === "cover" ? ctx.createLinearGradient(0, 0, box.w, 0)
    : pack.layout === "poster" ? ctx.createLinearGradient(0, 0, 0, box.h) : ctx.createLinearGradient(0, box.y, 0, H);
  const dark = "rgba(0,0,0,0.62)", clear = "rgba(0,0,0,0)";
  if (pack.layout === "card" || pack.layout === "square") { g.addColorStop(0, clear); g.addColorStop(1, dark); } else { g.addColorStop(0, dark); g.addColorStop(1, clear); }
  ctx.fillStyle = g;
  ctx.fillRect(box.x, box.y, box.w, box.h);

  ctx.fillStyle = "#fff";
  ctx.textBaseline = "top";
  const tSize = Math.round(unit * (pack.layout === "cover" ? 0.13 : 0.085));
  const sSize = Math.round(tSize * 0.5);
  const tLines = wrap(ctx, title, `700 ${tSize}px ${FONT}`, box.w - pad * 2, 2);
  const sLines = sub ? wrap(ctx, sub, `400 ${sSize}px ${FONT}`, box.w - pad * 2, 2) : [];
  const blockH = tLines.length * tSize * 1.25 + (sLines.length ? sSize * 0.6 + sLines.length * sSize * 1.35 : 0);
  let y = pack.layout === "card" || pack.layout === "square" ? H - pad * 1.6 - blockH : pack.layout === "cover" ? (H - blockH) / 2 : pad * 1.4;
  ctx.shadowColor = "rgba(0,0,0,0.35)"; ctx.shadowBlur = Math.round(unit * 0.01);
  ctx.font = `700 ${tSize}px ${FONT}`;
  for (const l of tLines) { ctx.fillText(l, box.x + pad, y); y += tSize * 1.25; }
  if (sLines.length) {
    y += sSize * 0.6;
    ctx.font = `400 ${sSize}px ${FONT}`;
    for (const l of sLines) { ctx.fillText(l, box.x + pad, y); y += sSize * 1.35; }
  }
  // the mark
  const mSize = Math.round(unit * 0.035);
  ctx.font = `600 ${mSize}px ${FONT}`;
  ctx.textBaseline = "alphabetic";
  if (brand) {
    const mw = ctx.measureText(brand).width;
    const mx = W - pad - mw, my = pack.layout === "poster" ? pad + mSize : H - pad * 0.6;
    ctx.fillText(brand, pack.layout === "cover" ? W - pad - mw : mx, pack.layout === "cover" ? H - pad * 0.6 : my);
  }
  ctx.shadowBlur = 0;
  if (qrURL) {
    const q = document.createElement("canvas");
    const size = Math.round(unit * 0.2);
    await QRCode.toCanvas(q, qrURL, { width: size, margin: 1 });
    const qx = W - pad - size, qy = H - pad * 1.4 - size - mSize;
    ctx.fillStyle = "#fff";
    ctx.fillRect(qx - 8, qy - 8, size + 16, size + 16);
    ctx.drawImage(q, qx, qy, size, size);
  }
}

// wrap breaks Chinese (or mixed) text to width, character by character, in
// at most max lines — the last one ends in … when it was cut.
function wrap(ctx: CanvasRenderingContext2D, text: string, font: string, width: number, max: number): string[] {
  ctx.font = font;
  const out: string[] = [];
  let line = "";
  for (const ch of Array.from(text)) {
    if (ctx.measureText(line + ch).width > width && line) {
      out.push(line);
      line = ch;
      if (out.length === max) break;
    } else line += ch;
  }
  if (out.length < max && line) out.push(line);
  else if (out.length === max && line && out.join("").length < text.length) out[max - 1] = out[max - 1].slice(0, -1) + "…";
  return out;
}
