import { ScheduleReceipt } from "../ScheduleReceipt";
import { scheduleReceipt, type ScheduleReceipt as Receipt } from "@/shared/schedule-receipt";
import { useEffect, useRef, useState } from "react";
import { Link, Navigate, useLocation, useNavigate } from "react-router";
import { Button } from "@/components/ui/button";
import { DropdownMenu, DropdownMenuContent, DropdownMenuItem, DropdownMenuTrigger } from "@/components/ui/dropdown-menu";
import { Input } from "@/components/ui/input";
import { Textarea } from "@/components/ui/textarea";
import { Checkbox } from "@/components/ui/checkbox";
import { tr } from "@/shared/i18n";
import { RUNTIME, scheduleEnvironment, type Runtime } from "../runtime";
import { sendJSON } from "@/shared/api";
import { usePage, useShell } from "../Shell";

import { useSchedules, scheduleDate as date, schedulePath, recurrence, scheduleStatus, AgentChip, type Spec, type ScheduleRow as Row, type Run } from "../schedules";

type Reply = { action?: string; schedule?: Row; runs?: Run[] };
const initial = (): Spec => ({ id: "", revision: 0, name: "", prompt: "", at: "07:00", timezone: "Asia/Shanghai", enabled: true, deleted: false, delivery: { wechat: false, livepage: false } });
const panel = "rounded-xl border bg-card p-4 sm:p-5 space-y-3";
const words: Record<string, string> = {
  scheduled: tr("等待运行", "Scheduled"), running: tr("运行中", "Running"), waiting: tr("等待运行条件", "Waiting"),
  retrying: tr("等待重试", "Retrying"), ok: tr("已完成", "Completed"), succeeded: tr("已完成", "Completed"),
  failed: tr("运行失败", "Failed"), stopped: tr("已暂停", "Paused"), pending: tr("等待确认", "Pending"),
  synced: tr("已登记", "Registered"), sent: tr("已发送", "Sent"), undelivered: tr("未送达", "Undelivered"),
  publishing: tr("发布中", "Publishing"), processing: tr("处理中或待审核", "Processing or awaiting review"),
  unconfirmed: tr("投递未确认", "Unconfirmed"), cancelled: tr("已取消", "Cancelled"),
};
// compat-1v: 下一批删 — old bookmarks and result notices keep their destination.
export default function SchedulesPage() {
  const { search } = useLocation();
  const id = new URLSearchParams(search).get("id");
  return <Navigate replace to={id ? schedulePath(id) : "/?schedules=1"} />;
}
export function SchedulePanel() {
  usePage(tr("定时任务", "Schedules"));
  const { me } = useShell();
  const [runtime, setRuntime] = useState<Runtime | null>(null);
  const { rows, error: feedError, refresh, read, expired } = useSchedules();
  const readOnly = expired || !me || !!(me.read_only || me.view_as);
  const go = useNavigate();
  const { search, state } = useLocation();
  const selected = new URLSearchParams(search).get("schedule");
  const selection = useRef(selected); selection.current = selected;
  const seed = state as { profile?: string; prompt?: string; name?: string; agent?: Spec["agent"]; repo?: string } | null;
  const [error, setError] = useState("");
  const [created, setCreated] = useState<Receipt | null>(null);
  const [edit, setEdit] = useState<Spec | null>(null);
  // Use the schedule reader so a background 401 never discards a draft.
  const needsProfiles = !!edit && !edit.repo && !readOnly;
  useEffect(() => {
    if (!needsProfiles) { setRuntime(null); return; }
    let active = true;
    void read<Runtime>(RUNTIME).then(data => {
      if (active && Array.isArray(data?.profiles)) setRuntime(data);
    });
    return () => { active = false; };
  }, [needsProfiles, read]);
  useEffect(() => { setEdit(selected === "new" ? { ...initial(), ...seed } : null); setDeleting(null); setError(""); }, [selected, seed]);
  const [preview, setPreview] = useState<number | null>(null);
  const [previewError, setPreviewError] = useState(false);
  const [busy, setBusy] = useState(false);
  const [runs, setRuns] = useState<Run[] | null>(null);
  const [deleting, setDeleting] = useState<Row | null>(null);
  useEffect(() => {
    setPreview(null); setPreviewError(false);
    if (!edit) return;
    let live = true;
    const q = new URLSearchParams({ preview: "1", timezone: edit.timezone, ...(edit.cron ? { cron: edit.cron } : { at: edit.at ?? "" }) });
    const timer = setTimeout(async () => { const data = await read<{ next_run: number }>(`/v1/schedules?${q}`); if (live) { setPreview(data?.next_run ?? null); setPreviewError(!data); } }, 250);
    return () => { live = false; clearTimeout(timer); };
  }, [edit?.at, edit?.cron, edit?.timezone, !!edit, read]);
  const idem = useRef<{ signature: string; key: string } | null>(null);
  const [detail, setDetail] = useState<Row | null>(null);
  const [runsVersion, setRunsVersion] = useState(0);
  useEffect(() => {
    setRuns(null); setDetail(null);
    if (!selected || selected === "new") return;
    let live = true, lastRead = "";
    const readRuns = async () => {
      const data = await read<Reply>(`/v1/schedules?id=${encodeURIComponent(selected)}`);
      if (!live) return;
      if (data) {
        setRuns(data.runs ?? []); setDetail(data.schedule ?? null);
        const resultKey = (data.runs ?? []).map(r => `${r.id}:${r.state}:${r.ended}`).join("|");
        if (!document.hidden && !readOnly && resultKey && resultKey !== lastRead) {
          const acknowledged = await read("/v1/schedules", { method: "POST", headers: { "Content-Type": "application/json", Accept: "application/json" }, body: JSON.stringify({ action: "read", id: selected, idempotency_key: crypto.randomUUID() }) });
          if (live && acknowledged) { lastRead = resultKey; await refresh(); }
        }
      } else setError(tr("暂时无法读取任务详情，请稍后重试。", "Could not read schedule details. Please retry."));
    };
    void readRuns(); const timer = setInterval(() => { if (!document.hidden) void readRuns(); }, 15000);
    return () => { live = false; clearInterval(timer); };
  }, [selected, readOnly, refresh, read, runsVersion]);
  async function act(action: string, spec: Spec) {
    if (busy || readOnly) return;
    const requestedSelection = selected;
    const body = action === "create" || action === "update" ? { action, ...(spec.id ? { id: spec.id, revision: spec.revision } : {}), name: spec.name, prompt: spec.prompt, ...scheduleEnvironment(spec), ...(action === "create" && spec.profile && !spec.enabled ? { start_paused: true } : {}), ...(spec.cron ? { cron: spec.cron } : { at: spec.at }), timezone: spec.timezone, delivery: spec.delivery, ...(spec.push ? { push: spec.push } : {}) } : { action, id: spec.id, revision: spec.revision };
    const signature = JSON.stringify(body);
    if (!idem.current || idem.current.signature !== signature) idem.current = { signature, key: crypto.randomUUID() };
    setBusy(true); setError("");
    const result = await sendJSON<Reply>("POST", "/v1/schedules", { ...body, idempotency_key: idem.current.key });
    setBusy(false);
    if (selection.current !== requestedSelection) { await refresh(); return; }
    if (!result.ok) { setError(result.error || tr("请求未确认，请重试。", "Request not confirmed. Retry.")); return; }
    if (action === "create") setCreated(scheduleReceipt("schedule", result.data));
    idem.current = null; setEdit(null); setDeleting(null); await refresh(); setRunsVersion(v => v + 1);
    if (action === "delete") go("/?schedules=1");
    else if (result.data?.schedule) go(schedulePath(result.data.schedule.spec.id), { replace: action !== "create" });
  }
  const selectedRow = rows?.find(r => r.spec.id === selected) ?? (detail?.spec.id === selected ? detail : null);
  const editFromLink = new URLSearchParams(search).get("edit") === "1";
  const editOpened = useRef("");
  useEffect(() => {
    if (!editFromLink) { editOpened.current = ""; return; }
    if (selectedRow && editOpened.current !== selectedRow.spec.id) {
      editOpened.current = selectedRow.spec.id; setEdit(structuredClone(selectedRow.spec));
    }
  }, [editFromLink, selectedRow]);
  const actions = (row: Row, compact = false) => <ScheduleActions row={row} compact={compact} disabled={busy || readOnly} act={act} edit={() => setEdit(structuredClone(row.spec))} remove={() => setDeleting(row)} />;
  return <div className="mx-auto max-w-5xl space-y-5 p-4 md:p-6">
    <header className="space-y-3 border-b pb-4">
      <div className="flex flex-wrap items-center justify-between gap-3"><h1 className="text-xl font-semibold">⏰ {selectedRow?.spec.name || tr("定时任务", "Schedules")}</h1>
        {selectedRow && !edit ? actions(selectedRow) : <div className="flex gap-2"><Button variant="ghost" size="sm" onClick={() => go("/")}>{tr("‹ 会话", "‹ Sessions")}</Button>{!edit && <Button size="sm" disabled={readOnly} onClick={() => go(schedulePath("new"))}>{tr("＋ 新建", "+ New")}</Button>}</div>}
      </div>
      {selectedRow && !edit ? <><div className="flex flex-wrap items-center gap-x-5 gap-y-2 text-sm text-muted-foreground"><span>{recurrence(selectedRow.spec)} · {selectedRow.spec.timezone === "Asia/Shanghai" ? tr("北京时间", "Beijing time") : selectedRow.spec.timezone}</span><AgentChip spec={selectedRow.spec} /><span>{deliveryLabel(selectedRow.spec)}</span><span>{tr("下次", "Next")} {date(selectedRow.spec.enabled ? selectedRow.observed.next_run : undefined, selectedRow.spec.timezone)}</span></div><p className="text-xs text-muted-foreground">{scheduleStatus(selectedRow)} · {tr("运行使用你自己的额度。", "Runs use your own allowance.")}</p></> : !edit && <p className="text-xs text-muted-foreground">{tr("已建", "Saved")} {rows?.length ?? "—"} / 10 · {tr("最快每小时一次，每天最多 24 次计划运行", "Hourly or slower; up to 24 planned runs a day")}</p>}
    </header>
    {created && created.id === selected && !edit && <ScheduleReceipt receipt={created} />}
    {feedError && <p role="status" className="text-sm text-muted-foreground">{feedError}{expired && <a href="/app/signin" className="ml-2 underline">{tr("重新登录", "Sign in again")}</a>}</p>}
    {error && <p role="alert" className="rounded-lg border border-destructive p-3 text-sm text-destructive">{error}</p>}
    {edit && <form className={panel} onSubmit={e => { e.preventDefault(); void act(edit.id ? "update" : "create", edit); }}>
      <h2 className="font-semibold">{edit.id ? tr("编辑任务", "Edit schedule") : tr("新建任务", "New schedule")}</h2>
      <label className="block space-y-1"><span>{tr("名称", "Name")}</span><Input required maxLength={120} value={edit.name} onChange={e => setEdit({ ...edit, name: e.target.value })} /></label>
      <label className="block space-y-1"><span>{tr("要做什么", "What should it do?")}</span><Textarea required maxLength={16000} rows={4} value={edit.prompt} onChange={e => setEdit({ ...edit, prompt: e.target.value })} /></label>
      {(edit.profile || (!edit.repo && runtime?.runner && (!edit.id || selectedRow?.machine === "task-runner"))) && <label className="block space-y-1">
        <span>{tr("云端 Agent 版本", "Cloud agent version")}</span>
        <select className="h-9 w-full rounded-md border bg-background px-3 text-sm" value={edit.profile || ""} onChange={e => setEdit({ ...edit, profile: e.target.value, enabled: !edit.id && !e.target.value ? true : edit.enabled })}>
          <option value="">{tr("单独设置", "Configure separately")}</option>
          {edit.profile && !runtime?.profiles.some(p => p.profile === edit.profile) && <option value={edit.profile}>{edit.profile}</option>}
          {runtime?.profiles.map(p => <option key={p.profile} value={p.profile} disabled={!p.ready}>{p.profile} · {p.agent}{p.ready ? "" : tr("（需重新授权）", " (needs review)")}</option>)}
        </select>
        <span className="block text-xs text-muted-foreground">{tr("任务固定在所选版本，保存新版不会自动替换。", "The schedule stays on this version until you change it.")} <Link to="/me/agents" className="underline">{tr("管理配置", "Manage profiles")}</Link></span>
      </label>}
      {!edit.profile && <label className="block space-y-1"><span>{tr("Agent 类型", "Agent type")}</span><select className="h-9 w-full rounded-md border bg-background px-3 text-sm" value={edit.agent ?? ""} onChange={e => setEdit({ ...edit, agent: e.target.value as Spec["agent"] })}><option value="">{tr("跟随 fleet 默认", "Fleet default")}</option><option value="claude">Claude</option><option value="codex">Codex</option></select></label>}
      {!edit.profile && (edit.id ? selectedRow?.machine !== "task-runner" : !runtime?.runner) && <McpField mcp={edit.mcp} onChange={mcp => setEdit({ ...edit, mcp })} />}
      <div className="grid gap-3 sm:grid-cols-2"><label className="block space-y-1"><span>{tr("每天的时间", "Daily time")}</span><Input type="time" disabled={!!edit.cron} value={edit.at ?? "07:00"} onChange={e => setEdit({ ...edit, at: e.target.value })} /></label><label className="block space-y-1"><span>{tr("时区", "Timezone")}</span><Input required value={edit.timezone} onChange={e => setEdit({ ...edit, timezone: e.target.value })} /></label></div>
      <details><summary className="cursor-pointer py-2 text-sm">{tr("自定义重复时间", "Custom recurrence")}</summary><label className="block space-y-1"><span className="text-sm">{tr("五段 cron，留空则每天运行", "Five-field cron; leave empty for daily")}</span><Input value={edit.cron ?? ""} placeholder="0 7 * * 1-5" onChange={e => setEdit({ ...edit, cron: e.target.value })} /></label></details>
      <p className="text-sm">{edit.cron || tr("每天", "Every day") + " " + edit.at} · {edit.timezone === "Asia/Shanghai" ? tr("北京时间", "Beijing time") : edit.timezone}</p>
      {!edit.id && edit.profile && <label className="flex items-center gap-2">
        <Checkbox checked={!edit.enabled} onCheckedChange={v => setEdit({ ...edit, enabled: v !== true })} />
        {tr("保存后先暂停", "Save paused")}
      </label>}
      <p role="status" className="text-sm text-muted-foreground">{!edit.enabled && !previewError ? tr("暂停期间可用「立即运行」试跑。选择「恢复」后才会按时执行。", "Use Run now to try it while paused. Choose Resume to start scheduled runs.") : preview ? `${tr("下次运行", "Next run")}: ${date(preview, edit.timezone)}` : previewError ? tr("请检查时间和时区，暂时无法预览。", "Check the time and timezone; preview unavailable.") : tr("正在预览时间…", "Previewing time…")}</p>
      <fieldset className="space-y-2"><legend className="mb-2 text-sm font-medium">{tr("结果投递（始终保存在站内）", "Delivery (always saved here)")}</legend>
        <label className="block space-y-1"><span className="text-sm">{tr("推到我微信", "My WeChat")}</span><select aria-label={tr("推到我微信", "My WeChat")} className="h-9 w-full rounded-md border bg-background px-3 text-sm" value={pushMode(edit)} onChange={e => { const push = e.target.value as NonNullable<Spec["push"]>; setEdit({ ...edit, push, notify: push === "change" ? "change" : "", delivery: { ...edit.delivery, wechat: push !== "never" } }); }}>
          <option value="every">{tr("每次运行都推送", "Every run")}</option>
          <option value="change">{tr("有变化才推送", "Only when the result changed")}</option>
          <option value="never">{tr("不推送", "Never")}</option>
        </select>{pushMode(edit) === "change" && <span className="block text-xs text-muted-foreground">{tr("每次运行由 Agent 对比上一次的结果，没有新内容就不推送；结果页照常更新。", "Each run, the agent compares with the last result and skips the card when nothing changed; the result page still updates.")}</span>}</label>
        {edit.profile && <label className="flex items-center gap-2"><Checkbox checked={edit.delivery.livepage} onCheckedChange={v => setEdit({ ...edit, delivery: { ...edit.delivery, livepage: v === true } })} />{tr("发到私密活页", "Private live page")}</label>}
        {edit.profile && edit.delivery.livepage && <p className="text-sm text-muted-foreground">{edit.profile ? tr("当前版本需要启用活页的 save_private_page。每次更新同一私密页。", "Enable save_private_page in this version. Each run updates the same private report.") : tr("首次发布会用你已绑定的微信为你开通个人活页，只有你能查看。", "Your linked WeChat will be used to open your private live-page account on first publish.")}</p>}
      </fieldset>
      <div className="flex gap-2"><Button disabled={busy || readOnly} type="submit">{busy ? tr("保存中…", "Saving…") : tr("保存任务", "Save schedule")}</Button><Button type="button" variant="outline" onClick={() => { setEdit(null); if (selected === "new") go("/?schedules=1"); }}>{tr("取消", "Cancel")}</Button></div>
    </form>}
    {!edit && !selected && (rows === null ? <p role="status">{tr("正在读取…", "Loading…")}</p> : rows.length === 0 ? <div className={panel}><h2 className="font-semibold">{tr("创建第一个定时任务", "Create your first schedule")}</h2><p>{tr("例如：每天早上 7 点整理群日报。首次使用会自动准备你的运行环境。", "For example: summarize the group chat every morning at 7. Your runtime is prepared automatically.")}</p></div> : rows.map(row => <article className={`${panel} ${failed(row) ? "border-destructive/40" : ""}`} key={row.spec.id}>
      <div className="flex items-start justify-between gap-3"><Link to={schedulePath(row.spec.id)} className="min-w-0 break-words font-semibold">{row.spec.name}</Link><span className={`shrink-0 text-xs ${failed(row) ? "text-destructive" : row.observed.status === "running" ? "text-blue-600" : "text-muted-foreground"}`}>{scheduleStatus(row)}</span></div>
      <div className="flex flex-wrap items-center gap-1 text-xs text-muted-foreground">{recurrence(row.spec)} · {row.spec.timezone === "Asia/Shanghai" ? tr("北京时间", "Beijing time") : row.spec.timezone} <AgentChip spec={row.spec} /></div>
      <p className="text-xs text-muted-foreground">{tr("上次", "Last")}: {date(row.observed.last_run, row.spec.timezone)} · {tr("下次", "Next")}: {date(row.spec.enabled ? row.observed.next_run : undefined, row.spec.timezone)}</p>
      {(row.sync_note || row.observed.last_error || row.observed.last_line) && <p className={`line-clamp-2 break-words text-xs ${failed(row) ? "text-destructive" : "text-muted-foreground"}`}>{row.sync_note || row.observed.last_error || row.observed.last_line}</p>}
      {actions(row, true)}
    </article>))}
    {selectedRow && !edit && (selectedRow.sync_note || selectedRow.observed.stale || !selectedRow.spec.enabled) && <p role="status" className="text-xs text-muted-foreground">{selectedRow.sync_note || (selectedRow.observed.stale ? tr("运行状态尚未更新，显示上次记录。", "Runtime status is stale; showing the last observation.") : tr("暂停未来运行；已经开始的本次会继续。立即运行一次后仍保持暂停。", "Future runs are paused. An active run continues. A manual run keeps the schedule paused."))}</p>}
    {deleting && <div role="alertdialog" aria-label={tr("删除任务", "Delete schedule")} className={panel}><p>{tr("删除后不再自动运行；正在运行的本次继续，已有结果保留 30 天。", "Stops future runs. An active run continues; results remain for 30 days.")} <b>{deleting.spec.name}</b></p><div className="flex gap-2"><Button variant="destructive" disabled={busy || readOnly} onClick={() => void act("delete", deleting.spec)}>{tr("确认删除", "Delete")}</Button><Button variant="outline" onClick={() => setDeleting(null)}>{tr("取消", "Cancel")}</Button></div></div>}
    {selected && selected !== "new" && !edit && <section className="space-y-3"><h2 className="text-sm font-medium text-muted-foreground">{tr("运行记录 · 点一行打开那次会话", "Run history · select a row to open its conversation")}</h2>
      {runs === null ? <p>{tr("正在读取…", "Loading…")}</p> : runs.length === 0 ? <p className={panel}>{tr("还没有运行记录。", "No runs yet.")}</p> : <RunHistory runs={runs} zone={selectedRow?.spec.timezone ?? "Asia/Shanghai"} />}
    </section>}
    {selectedRow && !edit && <section className="space-y-3"><h2 className="text-sm font-medium text-muted-foreground">{tr("要做什么", "Prompt")}</h2><pre className="whitespace-pre-wrap break-words rounded-xl border bg-card p-4 font-mono text-xs leading-relaxed">{selectedRow.spec.prompt}</pre><p className="break-words font-mono text-xs text-muted-foreground">{tr("日志末行", "Last log line")} · {selectedRow.observed.last_line || "—"}</p></section>}
  </div>;
}
// Which MCP servers each run starts: every one ("*", the default) or only those named.
function McpField({ mcp, onChange }: { mcp?: string[]; onChange: (mcp: string[]) => void }) {
  const only = !!mcp && mcp[0] !== "*";
  const [text, setText] = useState(only ? mcp.join(" ") : "");
  return <div className="space-y-1"><label className="flex items-center gap-2"><Checkbox checked={only} onCheckedChange={v => onChange(v === true ? mcpNames(text) : ["*"])} />{tr("只启动指定的 MCP 服务", "Start only the MCP servers named here")}</label>
    {only && <><Input aria-label={tr("MCP 服务名", "MCP server names")} value={text} placeholder="space github" onChange={e => { setText(e.target.value); onChange(mcpNames(e.target.value)); }} />
      <span className="block text-xs text-muted-foreground">{tr("用空格或逗号分隔，按运行机器上的名字填写；fleet 自带的始终可用，留空则只有它们。机器上没有的会跳过。", "Separate with spaces or commas, as named on the machine that runs it. Fleet's own are always available; leave empty for only those. Names the machine lacks are skipped.")}</span></>}
  </div>;
}
const mcpNames = (text: string) => Array.from(new Set(text.split(/[\s,，、]+/).filter(Boolean)));
const failed = (row: Row) => row.observed.status === "failed" || row.observed.last_result === "failed";
const pushMode = (s: Spec): NonNullable<Spec["push"]> => s.push ?? (!s.delivery.wechat ? "never" : s.notify === "change" ? "change" : "every");
export const deliveryLabel = (s: Spec) => [tr("站内通知", "In-app notice"), ...(s.delivery.wechat ? [s.notify === "change" ? tr("本人微信（有变化才推）", "My WeChat (on change)") : tr("本人微信", "My WeChat")] : []), ...(s.delivery.livepage ? [tr("私密活页", "Private live page")] : [])].join(" · ");
function ScheduleActions({ row, compact, disabled, act, edit, remove }: { row: Row; compact: boolean; disabled: boolean; act: (action: string, spec: Spec) => Promise<void>; edit: () => void; remove: () => void }) {
  const s = row.spec, locked = disabled || s.deleted;
  return <div className="flex flex-wrap items-center gap-2">
    {compact && <Button asChild size="sm" variant="outline"><Link to={schedulePath(s.id)}>{row.observed.status === "running" ? tr("查看本次", "Current run") : tr("查看记录", "History")}</Link></Button>}
    {(!compact || failed(row)) && <Button size="sm" disabled={locked || row.sync_state !== "synced" || row.observed.status === "running"} onClick={() => void act("run-now", s)}>▶ {tr("立即运行", "Run now")}</Button>}
    <Button size="sm" variant="outline" disabled={locked} onClick={() => void act(s.enabled ? "pause" : "resume", s)}>{s.enabled ? tr("⏸ 暂停", "⏸ Pause") : tr("▶ 恢复", "▶ Resume")}</Button>
    {!compact && <Button size="sm" variant="outline" disabled={locked} onClick={edit}>{tr("编辑", "Edit")}</Button>}
    <DropdownMenu><DropdownMenuTrigger asChild><Button size="sm" variant="outline" aria-label={tr("更多任务操作", "More schedule actions")}>⋯</Button></DropdownMenuTrigger><DropdownMenuContent align="end">
      {compact && <DropdownMenuItem disabled={locked || row.sync_state !== "synced" || row.observed.status === "running"} onSelect={() => void act("run-now", s)}>{tr("立即运行", "Run now")}</DropdownMenuItem>}
      {compact && <DropdownMenuItem disabled={locked} onSelect={edit}>{tr("编辑", "Edit")}</DropdownMenuItem>}
      <DropdownMenuItem className="text-destructive" disabled={locked} onSelect={remove}>{tr("删除", "Delete")}</DropdownMenuItem>
    </DropdownMenuContent></DropdownMenu>
  </div>;
}
const columns = "grid grid-cols-2 items-start gap-2 px-3 py-3 sm:grid-cols-[9rem_8rem_minmax(0,1fr)_9rem]";
function RunHistory({ runs, zone }: { runs: Run[]; zone: string }) {
  return <div className="overflow-hidden rounded-xl border bg-card" role="table" aria-label={tr("运行记录", "Run history")}>
    <div role="row" className={`${columns} hidden bg-muted/40 text-xs text-muted-foreground sm:grid`}>{[tr("时间", "Time"), tr("结果", "Result"), tr("结论", "Conclusion"), tr("投递", "Delivery")].map(t => <span role="columnheader" key={t}>{t}</span>)}</div>
    {runs.map(run => {
      const summary = (run.summary || run.error || tr("正在等待本次最终结论…", "Waiting for the final answer…")).split("\n")[0];
      const duration = run.ended > run.started && run.started > 0 ? `${Math.max(1, Math.round((run.ended - run.started) / 60))} ${tr("分", "min")}` : "";
      const cells = <><span role="cell" className="text-xs">{date(run.started, zone)}</span><span role="cell"><span className={`inline-block rounded-full px-2 py-0.5 text-xs ${run.state === "failed" ? "bg-destructive/10 text-destructive" : run.state === "running" ? "bg-blue-500/10 text-blue-600" : run.state === "ok" || run.state === "succeeded" ? "bg-emerald-500/10 text-emerald-700" : "bg-muted text-muted-foreground"}`}>{words[run.state] ?? run.state} {duration}</span>{run.attempt > 1 && <span className="mt-1 block text-xs text-muted-foreground">{tr("重试", "Retry")} {run.attempt - 1}</span>}</span><span role="cell" className="col-span-2 min-w-0 text-sm sm:col-span-1"><span className="line-clamp-2 break-words">{summary}</span>{run.delivery.profile && <span className="mr-2 text-xs text-muted-foreground">{run.delivery.profile}</span>}{run.session_id && <span className="text-xs text-clay">{tr("打开会话", "Open conversation")} ›</span>}</span><span role="cell" className="col-span-2 flex flex-wrap gap-1 sm:col-span-1">{[[run.delivery.wechat_channel === "email" ? tr("邮件（微信未送达）", "Email (WeChat unavailable)") : tr("微信", "WeChat"), run.delivery.wechat], [tr("活页", "Live page"), run.delivery.livepage]].filter(([, state]) => state).map(([channel, state]) => <span key={channel} className={`rounded-full px-2 py-0.5 text-xs ${state === "sent" ? "bg-emerald-500/10 text-emerald-700" : "bg-muted text-muted-foreground"}`}>{channel} · {words[state!] ?? state}</span>)}{!run.delivery.wechat && !run.delivery.livepage && "—"}</span></>;
      return <div key={run.id} className="border-t first:border-0">{/^rt[0-9]+$/.test(run.session_id) ? <a role="row" className={`${columns} text-foreground no-underline hover:bg-muted/50`} href={"/app/s/" + run.session_id}>{cells}</a> : run.session_id ? <Link role="row" className={`${columns} text-foreground no-underline hover:bg-muted/50 focus-visible:bg-muted`} to={`/s/${encodeURIComponent("fid:" + run.session_id)}`} aria-label={`${tr("打开完整对话", "Open conversation")} · ${date(run.started, zone)}`}>{cells}</Link> : <div role="row" className={columns}>{cells}</div>}{run.delivery.url && <a className="mx-3 mb-3 inline-block text-xs text-clay underline" href={run.delivery.url} target="_blank" rel="noreferrer">{tr("打开私密活页", "Open private live page")}</a>}</div>;
    })}
  </div>;
}
