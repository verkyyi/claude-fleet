// TrialBar.tsx — a trial member's own limits, always in sight (claude-fleet
// T796): one line over every page, phone and computer alike — 「试用 · 剩 6 天 ·
// 已用 12 万 / 300 万 tokens · 同时 1 个会话」. A day or less left, or 80 % of the
// tokens used, turns it clay; ended or used up, red, saying why. From 将到期 on
// it offers 申请转正 (POST /v1/me/trial/upgrade), which marks the person's row
// in the admin's 成员 list and tells every admin on WeChat (T805); asked, it
// says so. Before that the 用量 page carries a quiet 申请转正 of its own
// (UpgradeAsk). Off /v1/me/usage's `trial`; nothing when the person is on no
// trial.
//
// Where a plan is on sale (`trial.buy`, me_trial.go) buying is what lifts a
// trial, so the bar's button and the 用量 page's line are 开通套餐 (/me/plan) and
// 申请转正 is not offered — an ask nobody answers is worse than none. With
// nothing on sale it is all as above.
import { useState, type FC } from "react";
import { Link } from "react-router";
import { toast } from "sonner";
import { Hourglass } from "lucide-react";
import { Button } from "@/components/ui/button";
import { cn } from "@/lib/utils";
import { fmtTokens, fmtWhen, tr } from "@/shared/i18n";
import { sendJSON, type Trial } from "@/shared/api";
import { viewAs } from "@/shared/viewAs";

const days = (n: number) => (n <= 0 ? tr("今天到期", "ends today") : tr(`剩 ${n} 天`, n === 1 ? "1 day left" : `${n} days left`));

// The line's parts, in order; the person reads them left to right.
export function trialParts(t: Trial): string[] {
  const p: string[] = [];
  if (t.state === "expired") p.push(tr(`已于 ${fmtWhen(t.until)} 结束`, `ended ${fmtWhen(t.until)}`));
  else if (t.days_left != null) p.push(days(t.days_left));
  if (t.tokens) p.push(tr(`已用 ${fmtTokens(t.used_tokens)} / ${fmtTokens(t.tokens)} tokens`, `${fmtTokens(t.used_tokens)} / ${fmtTokens(t.tokens)} tokens used`));
  else if (t.usd) p.push(tr(`已用 $${(t.spent_usd || 0).toFixed(2)} / $${t.usd}`, `$${(t.spent_usd || 0).toFixed(2)} / $${t.usd} used`));
  if (t.sessions) p.push(tr(`同时 ${t.sessions} 个会话`, t.sessions === 1 ? "1 session at a time" : `${t.sessions} sessions at a time`));
  return p;
}

// What the person may do about it, said when it binds.
function trialWhy(t: Trial): string {
  if (t.buy && t.state === "expired") return tr("新的请求会被拒，开通套餐后继续使用。", "New requests are refused — get a plan to carry on.");
  if (t.buy && t.state === "spent") return tr("试用额度已用完，新的请求会被拒，开通套餐后继续使用。", "Your trial tokens are used up — new requests are refused until you get a plan.");
  if (t.state === "expired") return tr("新的请求会被拒，申请转正后继续使用。", "New requests are refused — ask to become a member to carry on.");
  if (t.state === "spent") return tr("试用额度已用完，新的请求会被拒，申请转正后继续使用。", "Your trial tokens are used up — new requests are refused until you become a member.");
  return "";
}

// askUpgrade is 申请转正, said as a toast; both entries go through it.
export async function askUpgrade(trial: Trial, onAsked: (t: Trial) => void) {
  const r = await sendJSON<{ upgrade_asked: string }>("POST", "/v1/me/trial/upgrade", {});
  if (r.ok) {
    onAsked({ ...trial, upgrade_asked: r.data.upgrade_asked });
    toast.success(tr("已提交转正申请，管理员会尽快处理", "Asked — an admin will take it from here"));
  } else toast.error(r.error || tr("没提交上，稍后再试", "Could not send it — try again later"));
}

// UpgradeAsk: the 用量 page's quiet 申请转正 while the trial runs normally —
// one muted line under the limit; asked, it says so.
export const UpgradeAsk: FC<{ trial: Trial; onAsked: (t: Trial) => void }> = ({ trial, onAsked }) => {
  const [busy, setBusy] = useState(false);
  if (trial.buy)
    return (
      <p className="text-muted-foreground px-1 text-xs" data-upgrade="plan">
        {tr("想一直用下去？", "Want to keep using it?")}{" "}
        <Link to="/me/plan" className="underline underline-offset-2 hover:text-foreground">{tr("开通套餐", "Get a plan")}</Link>
      </p>
    );
  if (trial.upgrade_asked)
    return <p className="text-muted-foreground px-1 text-xs" data-upgrade="asked">{tr(`已于 ${fmtWhen(trial.upgrade_asked)} 申请转正，等管理员处理`, `Asked to become a member ${fmtWhen(trial.upgrade_asked)} — waiting on an admin`)}</p>;
  return (
    <p className="text-muted-foreground px-1 text-xs" data-upgrade="ask">
      {tr("想一直用下去？", "Want to keep using it?")}{" "}
      <button type="button" className="underline underline-offset-2 hover:text-foreground disabled:opacity-50" disabled={busy || !!viewAs}
        onClick={async () => { setBusy(true); await askUpgrade(trial, onAsked); setBusy(false); }}>
        {tr("申请转正", "Ask to become a member")}
      </button>
    </p>
  );
};

export const TrialBar: FC<{ trial: Trial | null; onAsked: (t: Trial) => void }> = ({ trial, onAsked }) => {
  const [busy, setBusy] = useState(false);
  if (!trial) return null;
  const over = trial.state === "expired" || trial.state === "spent";
  const soon = trial.state === "soon";
  const ask = async () => {
    setBusy(true);
    await askUpgrade(trial, onAsked);
    setBusy(false);
  };
  return (
    <div role="status" data-trial={trial.state}
      className={cn("flex flex-none flex-wrap items-center gap-x-2.5 gap-y-1 border-b px-4 py-1.5 text-xs",
        over ? "border-destructive/30 bg-destructive/10 text-destructive" : soon ? "border-clay-line bg-clay-soft text-clay" : "border-border/70 bg-muted/40 text-muted-foreground")}>
      <Hourglass className="size-3.5 shrink-0" aria-hidden />
      <span className="min-w-0 flex-1">
        <b className="font-semibold">{tr("试用", "Trial")}</b>
        {trialParts(trial).map((p) => <span key={p}> · {p}</span>)}
        {over ? <span className="block sm:inline"> <span className="hidden sm:inline">— </span>{trialWhy(trial)}</span> : null}
      </span>
      {!trial.buy && (over || soon) ? (
        <Link to="/me/plan" className="shrink-0 font-semibold underline underline-offset-2">{tr("开通套餐", "Get a plan")}</Link>
      ) : null}
      {trial.buy && (over || soon) ? (
        <Button asChild size="sm" variant={over ? "destructive" : "outline"} className="h-6 shrink-0 rounded-full px-2.5 text-[11px]" data-trial-plan>
          <Link to="/me/plan">{tr("开通套餐", "Get a plan")}</Link>
        </Button>
      ) : trial.upgrade_asked && !trial.buy ? (
        <span className="shrink-0 opacity-90">{tr("已申请转正", "Asked to become a member")}</span>
      ) : over || soon ? (
        <Button size="sm" variant={over ? "destructive" : "outline"} className="h-6 shrink-0 rounded-full px-2.5 text-[11px]"
          disabled={busy || !!viewAs} onClick={ask}>
          {tr("申请转正", "Ask to become a member")}
        </Button>
      ) : (
        <Link to="/me/usage" className="shrink-0 underline-offset-2 hover:underline">{tr("用量", "Usage")}</Link>
      )}
    </div>
  );
};
