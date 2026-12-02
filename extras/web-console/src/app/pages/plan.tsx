// plan.tsx — 我的 · 套餐: Tokenman's 收银 (hub tm_plan.go). What the person
// has (tokens left, when the plan ends, a yearly plan's months to come), what
// is on sale, a WeChat Pay QR code for an order (polled until paid), and the
// orders so far. Only the person's own /v1/me/plan and /v1/me/plan/orders.
// Stock shadcn/ui only.
import { useEffect, useState, type FC } from "react";
import QRCode from "qrcode";
import { CheckCircle2 } from "lucide-react";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from "@/components/ui/card";
import { Dialog, DialogContent, DialogDescription, DialogHeader, DialogTitle } from "@/components/ui/dialog";
import { Progress } from "@/components/ui/progress";
import { Skeleton } from "@/components/ui/skeleton";
import { fmtTokens, tr } from "@/shared/i18n";
import { getJSON, sendJSON, useLoad } from "@/shared/api";
import { Failed, PageHeader } from "../parts";
import { usePage } from "../Shell";

type Grant = { kind: string; tokens: number; used: number; starts: string; expires: string };
type PlanState = { customer: boolean; plan_until?: string; left: number; granted: number; upcoming: number; grants?: Grant[] };
type Product = { id: string; name: string; price_fen: number; tokens: number; months: number; kind: string; note: string };
type Order = { id: string; product: string; name: string; amount_fen: number; status: string; created: string; paid_at?: string };
type PlanAnswer = { enabled: boolean; plan: PlanState; products: Product[] | null; orders: Order[]; invoice: string };
type Placed = { id: string; code_url: string; amount_fen: number; name: string; expires: string };

const yuan = (fen: number) => "¥" + (fen / 100).toFixed(fen % 100 ? 2 : 0);
const day = (t?: string) => (t ? new Date(t).toLocaleDateString("zh-CN", { year: "numeric", month: "2-digit", day: "2-digit" }) : "—");
const STATUS: Record<string, [string, string]> = { created: ["待支付", "Unpaid"], paid: ["已支付", "Paid"], closed: ["已关闭", "Closed"] };

const PayQR: FC<{ url: string }> = ({ url }) => {
  const [src, setSrc] = useState("");
  useEffect(() => { void QRCode.toDataURL(url, { width: 220, margin: 2 }).then(setSrc); }, [url]);
  // an <img>, not a canvas: inside WeChat a long press can save or recognise it
  return src ? <img src={src} alt={tr("微信支付二维码", "WeChat Pay QR code")} className="mx-auto size-[220px] rounded-lg border" /> : <Skeleton className="mx-auto size-[220px]" />;
};

// One order being paid: its QR code until the hub says paid, closed, or the code expires.
const PayDialog: FC<{ placed: Placed | null; onClose: (paid: boolean) => void }> = ({ placed, onClose }) => {
  const [status, setStatus] = useState("created");
  useEffect(() => {
    setStatus("created");
    if (!placed) return;
    let live = true;
    const tick = async () => {
      const o = await getJSON<{ status: string }>(`/v1/me/plan/orders?id=${encodeURIComponent(placed.id)}`);
      if (!live) return;
      if (o?.status) setStatus(o.status);
      if (!o || o.status === "created") setTimeout(tick, 2500);
    };
    const t = setTimeout(tick, 2500);
    return () => { live = false; clearTimeout(t); };
  }, [placed]);
  const paid = status === "paid";
  return (
    <Dialog open={!!placed} onOpenChange={(o) => { if (!o) onClose(paid); }}>
      <DialogContent className="sm:max-w-sm">
        <DialogHeader>
          <DialogTitle>{placed?.name}</DialogTitle>
          <DialogDescription>{placed ? yuan(placed.amount_fen) : ""}</DialogDescription>
        </DialogHeader>
        {paid ? (
          <div className="flex flex-col items-center gap-3 py-6 text-center">
            <CheckCircle2 className="text-primary size-12" aria-hidden />
            <p className="text-[15px] font-medium">{tr("支付成功，额度已到账", "Paid — your tokens are in")}</p>
            <p className="text-muted-foreground text-[13px]">{tr("暂停的定时任务会在下一次运行时自动恢复。", "Paused schedules resume on their next run.")}</p>
            <Button className="mt-2 rounded-full" onClick={() => onClose(true)}>{tr("好的", "Done")}</Button>
          </div>
        ) : status === "closed" ? (
          <p className="text-muted-foreground py-6 text-center text-[14px]">{tr("订单已关闭（超过 30 分钟未支付）。请重新下单。", "This order closed (unpaid for 30 minutes). Please order again.")}</p>
        ) : placed ? (
          <div className="flex flex-col gap-3 py-2">
            <PayQR url={placed.code_url} />
            <p className="text-muted-foreground text-center text-[13px] leading-relaxed">
              {tr("请用微信扫一扫支付。在手机上可长按二维码识别，或截图后在「扫一扫」里从相册选取。", "Scan with WeChat to pay. On a phone, long-press the code or scan a screenshot from your album.")}
            </p>
            <p className="text-muted-foreground text-center text-[12px]">{tr("支付后此页自动更新", "This page updates once you have paid")}</p>
          </div>
        ) : null}
      </DialogContent>
    </Dialog>
  );
};

export default function PlanPage() {
  usePage(tr("套餐", "Plan"));
  const load = useLoad<PlanAnswer>("/v1/me/plan");
  const [placed, setPlaced] = useState<Placed | null>(null);
  const [busy, setBusy] = useState("");
  const [err, setErr] = useState("");
  const buy = async (p: Product) => {
    setBusy(p.id); setErr("");
    const r = await sendJSON<Placed>("POST", "/v1/me/plan/orders", { product: p.id });
    setBusy("");
    if (r.ok) setPlaced(r.data); else setErr(r.error || tr("下单失败，请稍后再试", "Could not place the order — try again shortly"));
  };
  if (load.failed) return <div className="mx-auto w-full max-w-3xl px-4 py-5 md:px-6 md:py-8"><Failed what={tr("套餐", "your plan")} onRetry={load.reload} /></div>;
  const d = load.data;
  const plan = d?.plan;
  const running = !!plan?.plan_until && Date.parse(plan.plan_until) > Date.now();
  const products = (d?.products || []).filter((p) => p.kind !== "addon" || running);
  return (
    <div className="mx-auto flex w-full max-w-3xl flex-col gap-4 px-4 py-5 md:px-6 md:py-8">
      <PageHeader title={tr("套餐", "Plan")} sub={tr("按 token 计（输入 + 输出 + 缓存写入）；额度用完任务暂停，不会自动扣费。", "Counted in tokens (input + output + cache writes). When they run out your tasks pause — nothing is charged by itself.")} />
      <Card>
        <CardHeader>
          <CardTitle>{!d ? <Skeleton className="h-6 w-40" /> : running ? tr("基础套餐", "Basic plan") : plan?.customer ? tr("套餐已到期", "Plan ended") : tr("还没有套餐", "No plan yet")}</CardTitle>
          <CardDescription>
            {running ? tr(`有效期至 ${day(plan!.plan_until)}，续费后未用完的额度继续有效`, `Runs until ${day(plan!.plan_until)}; unused tokens carry over when you renew`)
              : plan?.customer ? tr("续费后任务自动恢复，不用重建", "Renew and your tasks resume — nothing to recreate")
              : tr("试用结束后，开通套餐即可继续使用定时任务和长任务", "After your trial, a plan keeps your schedules and long tasks running")}
          </CardDescription>
        </CardHeader>
        {plan?.customer ? (
          <CardContent className="flex flex-col gap-2">
            <div className="flex items-baseline justify-between gap-3">
              <span className="font-display text-[28px] leading-none font-semibold">{fmtTokens(plan.left)}</span>
              <span className="text-muted-foreground text-[13px]">{tr(`本期共 ${fmtTokens(plan.granted)} token`, `of ${fmtTokens(plan.granted)} tokens this period`)}</span>
            </div>
            <Progress value={plan.granted > 0 ? Math.round((plan.left / plan.granted) * 100) : 0} />
            {plan.upcoming > 0 ? <p className="text-muted-foreground text-[13px]">{tr(`年付剩余月份还会陆续发放 ${fmtTokens(plan.upcoming)} token`, `${fmtTokens(plan.upcoming)} more tokens arrive month by month`)}</p> : null}
          </CardContent>
        ) : null}
      </Card>

      {d && !d.enabled ? (
        <Card><CardContent className="text-muted-foreground text-[14px]">{tr("在线购买即将开通。", "Online purchase opens soon.")}</CardContent></Card>
      ) : (
        <div className="grid gap-3 sm:grid-cols-3">
          {!d ? [0, 1, 2].map((i) => <Skeleton key={i} className="h-40 rounded-xl" />) : products.map((p) => (
            <Card key={p.id} className="gap-3">
              <CardHeader>
                <CardTitle className="text-[15px]">{p.name.replace(/^Tokenman /, "")}</CardTitle>
                <CardDescription className="text-[13px] leading-relaxed">{p.note}</CardDescription>
              </CardHeader>
              <CardContent className="mt-auto flex items-center justify-between gap-2">
                <span className="font-display text-[22px] font-semibold">{yuan(p.price_fen)}</span>
                <Button size="sm" className="rounded-full" disabled={!!busy} onClick={() => void buy(p)}>
                  {busy === p.id ? tr("下单中…", "Ordering…") : p.kind === "addon" ? tr("购买", "Buy") : running ? tr("续费", "Renew") : tr("开通", "Subscribe")}
                </Button>
              </CardContent>
            </Card>
          ))}
        </div>
      )}
      {err ? <p className="text-destructive text-[13px]">{err}</p> : null}

      {d?.orders?.length ? (
        <Card className="gap-0 py-0">
          <CardHeader className="py-4"><CardTitle className="text-[15px]">{tr("订单", "Orders")}</CardTitle><CardDescription className="text-[13px]">{d.invoice}</CardDescription></CardHeader>
          <CardContent className="divide-y px-0">
            {d.orders.map((o) => (
              <div key={o.id} className="flex items-center gap-3 px-6 py-3 text-[13px]">
                <div className="min-w-0 flex-1">
                  <p className="truncate">{(o.name || o.product).replace(/^Tokenman /, "")}</p>
                  <p className="text-muted-foreground truncate font-mono text-[11px]">{o.id} · {day(o.paid_at || o.created)}</p>
                </div>
                <span>{yuan(o.amount_fen)}</span>
                <Badge variant={o.status === "paid" ? "default" : "outline"}>{tr(...(STATUS[o.status] || [o.status, o.status]))}</Badge>
              </div>
            ))}
          </CardContent>
        </Card>
      ) : null}
      <PayDialog placed={placed} onClose={() => { setPlaced(null); load.reload(); }} />
    </div>
  );
}
