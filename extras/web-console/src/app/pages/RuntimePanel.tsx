import { useEffect, useRef, useState, type ReactNode } from "react";
import { Link, useLocation, useNavigate } from "react-router";
import {
  ArrowUpRight, Bot, CalendarClock, Check, ChevronRight, CircleAlert, Cloud, FileLock2,
  KeyRound, LoaderCircle, Pencil, Play, Plug, Plus, Search, ShieldCheck, Unplug,
} from "lucide-react";
import { Button } from "@/components/ui/button";
import { Badge } from "@/components/ui/badge";
import { Card, CardContent } from "@/components/ui/card";
import { Checkbox } from "@/components/ui/checkbox";
import { Dialog, DialogContent, DialogDescription, DialogHeader, DialogTitle } from "@/components/ui/dialog";
import { Input } from "@/components/ui/input";
import { Textarea } from "@/components/ui/textarea";
import { cn } from "@/lib/utils";
import { tr } from "@/shared/i18n";
import { sendJSON, useLoad } from "@/shared/api";
import { Failed, Loading, PageHeader } from "../parts";
import { useShell } from "../Shell";
import { RUNTIME, authName, selectedTools, toolCount, type Connection, type Preset, type Profile, type Review, type Runtime } from "../runtime";

const field = "flex min-w-0 flex-col gap-1.5 text-sm font-medium";
const hint = "text-sm font-normal leading-relaxed text-muted-foreground";
const select = "h-9 w-full min-w-0 rounded-md border bg-background px-2 text-sm font-normal";
const categories: Record<string, string> = {
  all: tr("全部", "All"), research: tr("调研", "Research"), finance: tr("财经", "Finance"),
  collaboration: tr("协作", "Team"), engineering: tr("开发", "Developer"), business: tr("业务", "Business"),
};
const environment = (p: Pick<Profile, "engine" | "site">) => [
  p.engine === "auto" ? tr("自动选择", "Auto") : p.engine === "light" ? tr("轻量", "Light") : tr("代码沙箱", "Full"),
  p.site === "auto" ? tr("自动区域", "Auto region") : p.site === "cn" ? tr("中国内地", "Mainland China") : tr("全球", "Global"),
].join(" · ");
const authLabel = (name: string) => name === "none" ? tr("免密", "Public") : authName(name);
const toolsLabel = (n: number) => tr(n + " 个工具", n + (n === 1 ? " tool" : " tools"));
const action = <T,>(name: string, args: object) => sendJSON<T>("POST", RUNTIME, { action: "runtime_" + name, ...args });
const failed = (why?: string) => why || tr("请求未确认。请先刷新检查结果。", "Request unconfirmed. Refresh to check the result.");
const ErrorNote = ({ message }: { message: string }) => message ?
  <div role="alert" className="text-destructive flex items-start gap-2 text-sm wrap-anywhere"><CircleAlert className="mt-0.5 size-4 shrink-0" />{message}</div> : null;

function Modal({ title, sub, children, close, busy }: { title: string; sub: string; children: ReactNode; close: () => void; busy: boolean }) {
  return <Dialog open onOpenChange={v => !v && !busy && close()}>
    <DialogContent showCloseButton={!busy} className="max-h-[90dvh] overflow-y-auto p-5 sm:max-w-xl sm:p-6 [&>*]:min-w-0">
      <DialogHeader className="pr-5 text-left">
        <DialogTitle>{title}</DialogTitle><DialogDescription>{sub}</DialogDescription>
      </DialogHeader>
      {children}
    </DialogContent>
  </Dialog>;
}

type Connect = { preset?: Preset; ticket?: string; signup?: boolean; existing?: Connection };
type ModalProps = { data: Runtime; close: () => void; saved: (message: string) => void };

// Tokens stay in the input until submitted to the signed-in same-origin endpoint.
// A handoff from MCP always displays the actual destination before authorization.
function ConnectDialog({ data, close, saved, draft }: ModalProps & { draft: Connect }) {
  const { preset, existing, ticket, signup } = draft;
  const [id, setId] = useState(existing?.id || preset?.id || "");
  const [url, setURL] = useState(existing?.endpoint || "");
  const [auth, setAuth] = useState(existing?.auth === "tokenman" ? "oauth" : existing?.auth || preset?.auth.find(a => a !== "tokenman") || "none");
  const [review, setReview] = useState<Review>();
  const [picked, setPicked] = useState<Set<string>>(() => new Set());
  const [search, setSearch] = useState("");
  const [busy, setBusy] = useState(!!ticket);
  const [error, setError] = useState("");
  const [consent, setConsent] = useState(false);
  const key = useRef<HTMLInputElement>(null);
  const live = preset?.id === "livepage" || review?.id === "livepage";
  const reviewing = review?.status === "review";
  const authorizing = review?.status === "authorization_required";
  const method = review?.auth || auth;
  const replaces = data.connections.find(c => c.id === (review?.id || id));
  const needsKey = method === "bearer" || method === "x-api-key";

  useEffect(() => {
    if (!ticket) return;
    let current = true;
    void action<Review>("test", { ticket }).then(r => {
      if (!current) return;
      setBusy(false);
      if (r.ok) setReview(r.data);
      else setError(failed(r.error));
    });
    return () => { current = false; };
  }, [ticket]);

  async function submit() {
    if (busy) return;
    setError(""); setBusy(true);
    const secret = key.current?.value;
    if (key.current) key.current.value = "";
    const result = signup ? await action<Review>("signup", { consent })
      : reviewing ? await action<Review>("confirm", {
        ticket: review.ticket, tools: Object.fromEntries(review.catalog!.filter(t => picked.has(t.name)).map(t => [t.name, t.digest])),
      }) : authorizing ? await action<Review>("test", { ticket: review.ticket, authorize: true, secret })
      : await action<Review>("connect", { id, preset: preset?.id, url: preset ? undefined : url.trim(), auth, secret });
    if (!result.ok) { setBusy(false); setError(failed(result.error)); return; }
    if (reviewing || signup) {
      saved(signup ? tr("个人活页已开通，可用 ", "Your personal LivePage is ready. Use ") + result.data.profile
        : tr("已连接 ", "Connected ") + result.data.id);
      return;
    }
    let value = result.data;
    if (value.status === "authorization_required" && !value.endpoint) {
      const pending = await action<Review>("test", { ticket: value.ticket });
      if (!pending.ok) { setBusy(false); setError(failed(pending.error)); return; }
      value = pending.data;
    }
    if (value.authorize?.startsWith("https://")) { window.location.assign(value.authorize); return; }
    setReview(value); setBusy(false);
  }
  const currentPreset = preset || data.presets.find(p => p.id === review?.id);
  return <Modal close={close} busy={busy}
    title={signup ? tr("用 Tokenman 开通活页", "Activate LivePage") : reviewing ? tr("选择允许的工具", "Approve tools")
      : currentPreset?.name || (ticket ? tr("继续连接", "Continue setup") : tr("自定义远程 MCP", "Custom remote MCP"))}
    sub={signup ? tr("无需另外注册。首次使用会创建个人空间。", "Get a personal workspace without a second sign-up.")
      : reviewing ? tr("云端 Agent 只能使用你勾选的工具。服务新增或变更工具后需要重新确认。", "Only selected tools are allowed. New and changed tools require review.")
      : tr("核对服务地址。只在这里输入密钥，不要发到对话中。", "Verify the service address. Enter keys here and keep them out of chat.")}>
    <form className="min-w-0 space-y-4" onSubmit={e => { e.preventDefault(); void submit(); }}>
      {signup ? <>
        <div className="bg-muted/60 space-y-2 rounded-xl p-4 text-sm leading-relaxed">
          <p>{tr("Tokenman 会向活页发送专用的随机标识。可创建、更新和回读当前任务的私密页面，其他任务的作品不会自动开放。", "Tokenman shares a random identifier with LivePage. This allows creating, updating and reading the current task’s private page.")}</p>
          <p>{tr("获准使用运行配置的连接器还可以直接保存、更新和读取由连接器创建的私密活页。", "Connectors allowed to use profiles can also save, update and read private pages created through the connector.")}</p>
          <p>{tr("已有活页账号？返回选择「关联已有账号」。两个空间的作品不会自动合并。", "Already have a workspace? Go back and choose Link existing account. Pages remain in their original workspace.")}</p>
        </div>
        <label className="flex items-start gap-2 text-sm"><Checkbox className="mt-0.5" checked={consent} onCheckedChange={v => setConsent(v === true)} />{tr("同意开通个人空间并授权以上操作", "I agree to create the workspace and allow these actions")}</label>
      </> : reviewing ? <>
        <div className="text-sm wrap-anywhere"><strong>{review.id}</strong> · {review.host}
          {review.account && <div className="mt-1">{tr("活页账号", "LivePage account")} · {review.account}</div>}
          {review.workspace && <div className="mt-1">{tr("目标空间", "Workspace")} · {review.workspace}</div>}
          {review.workspace_id && <div className={hint}>{tr("空间 ID", "Workspace ID")} · {review.workspace_id}</div>}
        </div>
        <Input value={search} onChange={e => setSearch(e.target.value)} placeholder={tr("搜索工具", "Find a tool")} aria-label={tr("搜索工具", "Find a tool")} />
        <div className="max-h-[39dvh] divide-y overflow-auto rounded-xl border">
          {review.catalog!.filter(t => t.name.toLowerCase().includes(search.trim().toLowerCase())).map(tool => <div key={tool.name} className="space-y-1 p-3">
            <label className="flex cursor-pointer items-start gap-2 text-sm">
              <Checkbox className="mt-0.5" checked={picked.has(tool.name)} onCheckedChange={v => {
                const next = new Set(picked); if (v === true) next.add(tool.name); else next.delete(tool.name); setPicked(next);
              }} />
              <span className="min-w-0 flex-1 font-mono text-[13px] font-medium wrap-anywhere">{tool.name}</span>
              <Badge variant={tool.read_only ? "secondary" : "outline"}>{tool.read_only ? tr("标为只读", "Marked read-only") : tr("可能写入", "May write")}</Badge>
            </label>
            <details className="ml-6 text-xs leading-relaxed text-muted-foreground wrap-anywhere"><summary className="line-clamp-2 cursor-pointer">{tool.description || tr("查看参数", "View parameters")}</summary>
              <p className="mt-2 whitespace-pre-line">{tool.description}</p><pre className="mt-2 overflow-auto whitespace-pre-wrap">{JSON.stringify(tool.inputSchema, null, 2)}</pre>
            </details>
          </div>)}
        </div>
        {live && <p className={hint}>{tr("私密页仅空间成员可见。自动生成的 livepage 配置只包含勾选的工具。", "Private pages are visible to workspace members. The livepage profile includes only your choices.")}</p>}
      </> : ticket && !review ? null : <>
        {preset || authorizing ? <div className="bg-muted/60 rounded-lg p-3 text-sm wrap-anywhere">
          <div className="font-medium">{review?.id || id} · {authLabel(method)}</div>
          <p className={hint}>{review?.endpoint || preset?.url}</p>
        </div> : <>
          <label className={field}>{tr("连接标识", "Connection ID")}<Input required disabled={!!existing} pattern="[a-z][a-z0-9_\-]{0,30}" value={id} onChange={e => setId(e.target.value)} placeholder="my-source" /></label>
          <label className={field}>{tr("服务地址", "Endpoint")}<Input required type="url" readOnly={!!existing?.endpoint} pattern="https://.*" value={url} onChange={e => setURL(e.target.value)} placeholder="https://example.com/mcp" /><span className={hint}>{tr("公网 HTTPS（443 端口）· Streamable HTTP · 地址中请勿附带密钥或查询参数", "Public HTTPS (443) · Streamable HTTP · Keep credentials and query parameters out of the URL")}</span></label>
        </>}
        {!authorizing && !live && <label className={field}>{tr("授权方式", "Authentication")}<select className={select} value={auth} onChange={e => setAuth(e.target.value)}>
          {(preset?.auth || ["none", "oauth", "bearer", "x-api-key"]).map(v => <option key={v} value={v}>{authLabel(v)}</option>)}
        </select></label>}
        {needsKey && <label className={field}>{tr("密钥", "Key")}<Input required type="password" autoComplete="off" ref={key} maxLength={8192} /></label>}
        {method === "oauth" && <p className={hint}>{live ? tr("请在活页授权页选择账号和默认空间。返回后可核对目标，再选择工具。", "Choose your LivePage account and default workspace, then verify them here.") : currentPreset?.registered ? tr("将在服务方页面申请只读授权，返回后核对并选择工具。", "Approve read access with the provider, then review the tools here.") : tr("服务需支持 OAuth 动态客户端注册和 PKCE。授权后会回到这里。", "The service needs OAuth dynamic registration and PKCE. You’ll return here after authorization.")}</p>}
        {currentPreset?.docs && <a href={currentPreset.docs} target="_blank" rel="noreferrer" className="inline-flex items-center gap-1 text-sm underline">{tr("服务文档", "Service docs")}<ArrowUpRight className="size-3.5" /></a>}
      </>}
      {replaces && !signup && <p className={hint}>{tr("替换连接后，使用旧授权的 Agent 和定时任务需要重新选择工具和版本。", "After replacement, review tools and select a new profile version for affected schedules.")}</p>}
      <ErrorNote message={error} />
      <div className="flex flex-wrap items-center justify-end gap-2">
        <Button type="button" variant="outline" disabled={busy} onClick={close}>{tr("取消", "Cancel")}</Button>
        <Button disabled={busy || (signup && !consent) || (reviewing && (!picked.size || picked.size > 64)) || (!!ticket && !review)}>
          {busy && <LoaderCircle className="animate-spin" />}
          {signup ? tr("同意并开通", "Activate") : reviewing ? tr("允许所选工具", "Allow tools") + " · " + picked.size
            : authorizing && method === "oauth" ? tr("前往授权", "Authorize") : method === "oauth" ? tr("核对授权", "Review authorization") : tr("测试并选择工具", "Test and choose tools")}
        </Button>
      </div>
    </form>
  </Modal>;
}

function ProfileDialog({ data, saved, close, base }: ModalProps & { base?: Profile }) {
  const [name, setName] = useState(base?.name || "");
  const [instructions, setInstructions] = useState(base?.instructions || "");
  const [agent, setAgent] = useState(base?.agent || "codex");
  const [model, setModel] = useState(base?.model || "");
  const [site, setSite] = useState(base?.site || "auto");
  const [engine, setEngine] = useState(base?.engine || "auto");
  const [tools, setTools] = useState(base?.ready ? base.tools : {});
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");
  const count = toolCount(tools);
  const canCN = agent === "codex" && engine === "light" && data.cn && data.light;
  const invalid = (site === "cn" && !canCN) || (engine === "light" && !data.light);
  async function save() {
    if (busy) return;
    setBusy(true); setError("");
    const r = await action<{ profile: string }>("save", { name, revision: base?.revision || 0, instructions, agent, model, engine, site, tools });
    if (!r.ok) { setBusy(false); setError(failed(r.error)); return; }
    saved(tr("已保存 ", "Saved ") + r.data.profile);
  }
  return <Modal busy={busy} close={close} title={base ? tr("保存新版本", "Save a new version") : tr("新建云端 Agent", "New cloud agent")}
    sub={tr("即时任务和定时任务可以共用同一版本。保存新版后，已有任务仍使用原版本。", "Use the same version for runs and schedules. Saving a new version leaves existing tasks unchanged.")}>
    <form className="min-w-0 space-y-4" onSubmit={e => { e.preventDefault(); void save(); }}>
      <label className={field}>{tr("Agent 标识", "Agent ID")}<Input value={name} disabled={!!base} onChange={e => setName(e.target.value)} required placeholder="daily-brief" maxLength={31} pattern="[a-z][a-z0-9_\-]{0,30}" />
        <span className={hint}>{tr("小写字母开头，可用数字、短横线和下划线。", "Start with a lowercase letter. Digits, hyphens and underscores are allowed.")}</span>
      </label>
      <label className={field}>{tr("工作说明", "Instructions")}<Textarea rows={3} maxLength={4000} value={instructions} onChange={e => setInstructions(e.target.value)}
        placeholder={tr("例如，每次调研都保留来源，把结论更新到本任务的私密活页。", "For each brief, cite sources and update this task’s private LivePage.")} /></label>
      <div className="grid grid-cols-2 gap-3">
        <label className={field}>{tr("执行程序", "Agent")}<select className={select} value={agent} onChange={e => { setAgent(e.target.value); setModel(""); if (site === "cn") setSite("auto"); }}>
          <option value="codex">Codex</option><option value="claude">Claude Code</option>
        </select></label>
        <label className={field}>{tr("模型", "Model")}<select className={select} value={model} onChange={e => setModel(e.target.value)}>
          <option value="">{tr("订阅默认", "Default")}</option>{(data.models[agent] || []).map(n => <option key={n}>{n}</option>)}
        </select></label>
        <label className={field}>{tr("运行环境", "Environment")}<select className={select} value={engine} onChange={e => { setEngine(e.target.value); if (site === "cn") setSite("auto"); }}>
          <option value="auto">{tr("自动选择", "Automatic")}</option>
          <option value="light" disabled={!data.light}>{tr("轻量联网", "Light")}</option>
          <option value="full">{tr("代码沙箱", "Full sandbox")}</option>
        </select></label>
        <label className={field}>{tr("运行区域", "Region")}<select className={select} value={site} onChange={e => setSite(e.target.value)}>
          <option value="auto">{tr("自动选择", "Automatic")}</option><option value="global">{tr("全球", "Global")}</option>
          <option value="cn" disabled={!canCN}>{tr("中国内地", "Mainland China")}</option>
        </select></label>
      </div>
      <p className={hint}>{tr("任务使用你的模型额度和临时目录。轻量模式不含终端。中国内地仅支持已开放的 Codex 轻量模式。", "Runs use your model allowance and a temporary directory. Light mode has no shell. Mainland China requires Codex light.")}</p>
      <fieldset className="grid min-w-0 gap-2">
        <legend className="mb-2 text-sm font-medium">{tr("允许使用的工具", "Allowed tools")} · {count}/32</legend>
        {base && !base.ready && <p className={hint}>{tr("原授权已失效，请重新选择工具。", "Review the connections and select tools again.")}</p>}
        {!data.connections.length && <p className={hint}>{tr("可先保存，连接插件后再添加工具。", "You can add tools after connecting a service.")}</p>}
        {data.connections.map(c => <details key={c.id} className="rounded-lg border p-3" open={data.connections.length === 1 || undefined}>
          <summary className="cursor-pointer text-sm font-medium wrap-anywhere">{c.id} · {tools[c.id]?.length || 0}/{c.tools.length} <span className="font-normal text-muted-foreground">{c.workspace || c.host}</span></summary>
          <div className="mt-2 grid gap-2">
            {c.tools.map(n => <label key={n} className="flex cursor-pointer items-start gap-2 font-mono text-[13px] wrap-anywhere">
              <Checkbox className="mt-0.5" disabled={c.status !== "connected"} checked={!!tools[c.id]?.includes(n)} onCheckedChange={v => setTools(selectedTools(tools, c.id, n, v === true))} />
              {n}</label>)}
          </div>
        </details>)}
      </fieldset>
      <ErrorNote message={invalid ? tr("请重新选择可用的区域与环境。", "Select an available region and engine.") : error} />
      <div className="flex justify-end gap-2">
        <Button variant="outline" disabled={busy} type="button" onClick={close}>{tr("取消", "Cancel")}</Button>
        <Button disabled={busy || invalid || count > 32 || Object.keys(tools).length > 8}>{busy && <LoaderCircle className="animate-spin" />}{tr("保存版本", "Save version")} {1 + (base?.revision || 0)}</Button>
      </div>
    </form>
  </Modal>;
}

function RunDialog({ data, close, config }: ModalProps & { config: Profile }) {
  const [text, setText] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");
  const [preview, setPreview] = useState<Profile>();
  const [opened, setOpened] = useState("");
  const idem = useRef("");
  async function submit() {
    if (busy || !text.trim()) return;
    setBusy(true); setError("");
    const args = { text, profile: config.profile };
    if (!preview) {
      const r = await action<Profile>("preview", args);
      if (r.ok) setPreview(r.data); else setError(failed(r.error));
    } else {
      if (!idem.current) idem.current = crypto.randomUUID();
      const r = await action<{ sessions: { id?: string; state: string; error?: string | { message?: string } }[] }>("run", { ...args, idempotency_key: idem.current });
      if (!r.ok) setError(failed(r.error));
      else {
        const first = r.data.sessions[0];
        if (first?.state === "opened" && first.id) setOpened(first.id);
        else setError(failed(typeof first?.error === "string" ? first.error : first?.error?.message));
      }
    }
    setBusy(false);
  }
  return <Modal title={tr("运行一次", "Run once") + " · " + config.profile} busy={busy} close={close}
    sub={tr("先查看执行环境、授权服务和模型，再确认派发。", "Check the environment, services and model before dispatch.")}>
    {opened ? <div role="status" className="space-y-4">
      <p>{tr("任务已提交，可在任务页查看执行进度。", "Submitted. Follow progress on the task page.")}</p>
      <Button asChild><a href={"/app/s/" + encodeURIComponent(opened)}>{tr("查看任务", "Open task")} {opened} <ArrowUpRight /></a></Button>
    </div> : <form className="min-w-0 space-y-4" onSubmit={e => { e.preventDefault(); void submit(); }}>
      <Textarea required rows={4} maxLength={16000} disabled={busy} aria-label={tr("任务内容", "Task")} value={text}
        placeholder={tr("希望 Agent 做什么？", "What should the agent do?")}
        onChange={e => { setText(e.target.value); setPreview(undefined); idem.current = ""; setError(""); }} />
      {preview && <div className="bg-muted/60 space-y-2 rounded-lg p-4 text-sm wrap-anywhere">
        <p className="font-medium">{preview.agent} · {preview.model || tr("默认模型", "Default model")} · {environment(preview)}</p>
        {Object.entries(preview.tools).map(([id, names]) => {
          const c = data.connections.find(c => c.id === id);
          return <p key={id}><strong>{id}</strong> {c?.workspace || c?.host}<br /><span className="font-mono text-xs">{names.join(", ")}</span></p>;
        })}
        <p className={hint}>{tr("调用这些服务时会向其发送相关参数，可能产生第三方费用。", "Tool arguments are sent to the listed services. Provider fees may apply.")}</p>
      </div>}
      <ErrorNote message={error} />
      <div className="flex flex-wrap justify-end gap-2">
        <Button asChild type="button" variant="outline" disabled={busy}><Link to="/?schedule=new" state={{ profile: config.profile, prompt: text }}><CalendarClock />{tr("改为定时", "Schedule")}</Link></Button>
        <Button disabled={busy || !text.trim()}>{busy && <LoaderCircle className="animate-spin" />}{preview ? tr("确认派发", "Dispatch") : tr("预览本次运行", "Preview run")}</Button>
      </div>
    </form>}
  </Modal>;
}

const tierLabel = (tier: Connection["tier"]) => tier === "builtin" ? tr("平台内置", "Built in")
  : tier === "custom" ? tr("自定义服务", "Custom service") : tr("官方预设", "Marketplace");

function PresetBrowser({ data, connect, disabled }: { data: Runtime; connect: (d: Connect) => void; disabled: boolean }) {
  const [query, setQuery] = useState("");
  const [filter, setFilter] = useState("all");
  const results = data.presets.filter(p => p.id !== "livepage" && (filter === "all" || filter === p.category)
    && [p.name, p.id, p.en, p.zh, p.url].join(" ").toLowerCase().includes(query.trim().toLowerCase()));
  return <section className="space-y-3">
    <div className="flex flex-wrap items-center justify-between gap-2">
      <h3 className="font-semibold">{tr("远程 MCP 插件", "Remote MCP services")}</h3>
      <Button size="sm" variant="outline" disabled={disabled} onClick={() => connect({})}><Plus />{tr("自定义服务", "Custom service")}</Button>
    </div>
    <div className="relative">
      <Search className="absolute top-2.5 left-3 size-4 text-muted-foreground" />
      <Input className="pl-9" value={query} placeholder={tr("按服务或任务搜索", "Search by service or task")} aria-label={tr("搜索插件", "Search services")} onChange={e => setQuery(e.target.value)} />
    </div>
    <div className="flex flex-wrap gap-1">
      {Object.entries(categories).map(([id, label]) => <Button key={id} size="sm" variant={id === filter ? "secondary" : "ghost"} aria-pressed={filter === id}
        className="h-8 px-2.5 text-[13px]" onClick={() => setFilter(id)}>{label}</Button>)}
    </div>
    {(["builtin", "marketplace"] as const).map(tier => {
      const list = results.filter(p => p.tier === tier || (!p.tier && tier === "marketplace"));
      if (!list.length) return null;
      return <section className="space-y-2 pt-1" key={tier} aria-label={tierLabel(tier)}>
        <h4 className="flex items-center gap-2 text-sm font-semibold">{tierLabel(tier)}<span className="text-xs font-normal text-muted-foreground">{list.length}</span></h4>
        {tier === "builtin" && <p className={hint}>{tr("搜索和网页读取由第三方提供，免填密钥。选好工具后，执行任务时会向服务方发送查询内容。", "These search and reading services work without a key. Approved tools send your query to the provider when used.")}</p>}
        <div className="grid gap-2 sm:grid-cols-2">
          {list.map(p => {
            const c = data.connections.find(c => c.id === p.id);
            return <button type="button" key={p.id} disabled={disabled || p.setup_required} onClick={() => connect({ preset: p, existing: c })}
              className="group flex min-w-0 cursor-pointer items-center justify-between gap-2 rounded-xl border bg-card p-3 text-left transition-colors hover:bg-muted/60 focus-visible:ring-2 focus-visible:ring-ring disabled:opacity-60">
              <span className="grid min-w-0 gap-1">
                <span className="flex items-center gap-1.5 text-sm font-semibold">{p.name}{c && <Check className="size-4 text-emerald-600" />}</span>
                <span className="text-[13px] leading-snug text-muted-foreground">{tr(p.zh, p.en)}</span>
                <span className="text-xs font-medium text-muted-foreground">{p.setup_required ? tr("需管理员配置 OAuth", "Admin OAuth setup required") : p.auth.map(authLabel).join(" · ")}</span>
              </span>
              <ChevronRight className="size-4 shrink-0 text-muted-foreground group-hover:text-foreground" />
            </button>;
          })}
        </div>
      </section>;
    })}
    {!results.length && <p role="status" className={hint}>{tr("无匹配服务。可添加自定义地址。", "No results. You can add a custom URL.")}</p>}
  </section>;
}

type DialogState = { kind: "connect"; draft: Connect } | { kind: "edit"; base?: Profile }
  | { kind: "run"; config: Profile } | { kind: "disconnect"; connection: Connection };

export function RuntimePanel({ plugins }: { plugins: boolean }) {
  const { me } = useShell();
  const { hash } = useLocation();
  const nav = useNavigate();
  const { data, failed: unavailable, reload } = useLoad<Runtime>(RUNTIME);
  const [dialog, setDialog] = useState<DialogState>();
  const [busy, setBusy] = useState("");
  const [error, setError] = useState("");
  const [message, setMessage] = useState("");
  const [versions, setVersions] = useState<Record<string, string>>({});
  const locked = !me || !!me.view_as || !!me.read_only || !data?.sealed;
  const live = data?.presets.find(p => p.id === "livepage");
  const account = data?.connections.find(c => c.id === "livepage");
  useEffect(() => {
    if (!data || locked) return;
    const ticket = /^#runtime=([a-f0-9]{64})$/.exec(hash)?.[1];
    if (ticket) setDialog({ kind: "connect", draft: { ticket } });
    else if (hash === "#livepage" && !account) setDialog({ kind: "connect", draft: { preset: live, signup: true } });
  }, [hash, data, locked, account, live]);
  if (unavailable) return <Failed what={tr("云端配置", "Cloud settings")} onRetry={reload} />;
  if (!data) return <Loading n={2} />;

  function close() {
    setDialog(undefined); setError("");
    if (hash) nav("/me/agents" + (plugins ? "?view=plugins" : ""), { replace: true });
  }
  function saved(message: string) {
    close(); setMessage(message); setVersions({}); reload();
  }
  function connect(draft: Connect) { setDialog({ kind: "connect", draft }); }
  async function connectionAction(c: Connection, remove: boolean) {
    if (busy) return;
    setBusy(c.id); setError(""); setMessage("");
    const response = await action<Review>(remove ? "disconnect" : "test", { id: c.id });
    setBusy("");
    if (!response.ok) { setError(failed(response.error)); return; }
    if (!remove) setMessage(c.id + tr(" 连接测试通过", " connection verified"));
    else saved(c.id + tr(" 已断开。", " disconnected. ") + (response.data.remote_revoked === false || response.data.remote_revocation ?
      tr("请在服务方核对并撤销授权。", "Also review and revoke access at the provider.") : ""));
  }
  const props = { data, saved, close };
  const showStatus = (c: Connection) => <div className="flex flex-wrap items-center gap-1">
    <Button size="sm" variant="outline" disabled={locked || !!busy || c.status === "setup_required" || (c.id !== "livepage" && !data.remote)} onClick={() => connectionAction(c, false)}>
      {busy === c.id ? <LoaderCircle className="animate-spin" /> : <ShieldCheck />}{tr("测试", "Test")}
    </Button>
    <Button size="sm" variant="ghost" disabled={locked || !!busy || c.status === "setup_required" || (c.id !== "livepage" && !data.remote) || (c.auth === "tokenman" && !data.livepage_signup)} onClick={() => connect({
      existing: c, preset: data.presets.find(p => p.id === c.preset), signup: c.auth === "tokenman",
    })}>{tr("重新连接", "Reconnect")}</Button>
    <Button size="sm" variant="ghost" className="text-destructive" disabled={locked || !!busy}
      onClick={() => { setError(""); setDialog({ kind: "disconnect", connection: c }); }}><Unplug />{tr("断开", "Disconnect")}</Button>
  </div>;
  const others = data.connections.filter(c => c.id !== "livepage");
  const profiles = [...new Set(data.profiles.map(p => p.name))];
  return <div className="space-y-5">
    <PageHeader title={plugins ? tr("MCP 插件", "MCP services") : tr("我的云端 Agent", "My cloud agents")}
      sub={plugins ? tr("选择内置工具、浏览官方预设，或添加自己的远程服务。每个服务单独授权。", "Choose built-in tools, browse the marketplace or add a custom service. Approve each connection separately.") :
        tr("配置一次，在 Web 和 WorkBuddy 里运行或定时派发。", "Save once and run or schedule from the web and WorkBuddy.")}
      action={plugins ? undefined : <Button size="sm" disabled={locked} onClick={() => setDialog({ kind: "edit" })}><Plus />{tr("新建 Agent", "New agent")}</Button>} />
    {!data.sealed && <ErrorNote message={tr("当前服务尚未配置加密存储，暂时不能添加连接。", "Encrypted storage is unavailable. Setup is disabled.")} />}
    {error && dialog?.kind !== "disconnect" && <ErrorNote message={error} />}
    {message && <p role="status" className="flex items-center gap-2 text-sm"><Check className="size-4 text-emerald-600" />{message}</p>}
    {live && <Card className="gap-0 overflow-hidden border-clay/20 bg-clay/[.045] py-4 shadow-none">
      <CardContent className="flex items-start gap-3 px-4">
        <div className="bg-clay/10 text-clay grid size-10 shrink-0 place-items-center rounded-xl"><FileLock2 className="size-5" /></div>
        <div className="min-w-0 flex-1 space-y-2.5">
          <div>
            <h3 className="flex flex-wrap items-center gap-2 font-semibold">{tr("活页 LivePage", "LivePage")} <Badge variant="outline">{tierLabel("builtin")}</Badge></h3>
            <p className={cn(hint, "mt-1 wrap-anywhere")}>{account ?
              [account.workspace, authLabel(account.auth), account.status === "expired" ? tr("授权已过期", "Access expired") : toolsLabel(account.tools.length)].join(" · ") :
              tr("让 Agent 把结果写入私密活页。定时任务每次更新同一页，链接保持不变。", "Let agents write private reports. Each scheduled update keeps the same page link.")}</p>
          </div>
          {account?.tools.includes("save_private_page") && <p className={hint}>{tr("已授权的连接器可用 livepage_save 直接保存成果，无需启动云端任务。", "Authorized connectors can use livepage_save directly without starting a cloud task.")}</p>}
          {account ? showStatus(account) : <div className="flex flex-wrap gap-2">
            <Button size="sm" disabled={locked || !data.livepage_signup} onClick={() => connect({ preset: live, signup: true })}>{tr("用 Tokenman 免注册开通", "Activate with Tokenman")}</Button>
            <Button size="sm" variant="outline" disabled={locked} onClick={() => connect({ preset: live })}>{tr("关联已有账号", "Link existing account")}</Button>
          </div>}
          {!!data.recent?.length && <details className="text-sm">
            <summary className="cursor-pointer font-medium">{tr("最近的私密活页", "Recent private pages")} · {data.recent.length}</summary>
            <ul className="mt-1 divide-y">
              {data.recent.map(v => <li key={v.ref}>
                <a href={v.url} target="_blank" rel="noreferrer" className="flex flex-wrap items-center gap-x-2 gap-y-1 py-2 text-sm hover:underline">
                  <span>{v.ref.startsWith("lp-") ? tr("连接器", "Connector") : v.ref.startsWith("rt") ? tr("云端任务", "Cloud task") : tr("定时任务", "Schedule")} · {v.ref.slice(-6)}</span>
                  <span className={hint}>{new Date(v.updated * 1000).toLocaleString()}</span>
                  <ArrowUpRight className="size-3.5" />
                </a>
              </li>)}
            </ul>
          </details>}
          {!account && !data.livepage_signup && <p className={hint}>{tr("免注册开通暂不可用，仍可关联已有账号。", "Instant activation is unavailable. You can link an existing account.")}</p>}
        </div>
      </CardContent>
    </Card>}

    {plugins ? <>
      {others.length > 0 && <section>
        <h3 className="font-semibold">{tr("已连接", "Connected")} · {others.length}</h3>
        <div className="divide-y">{others.map(c => <div className="flex flex-wrap items-center justify-between gap-2 py-3" key={c.id}>
          <div className="min-w-0 text-sm wrap-anywhere">
            <strong>{c.id}</strong> · {tierLabel(c.tier)} · {authLabel(c.auth)}
            <p className={hint}>{c.host} · {c.status === "setup_required" ? tr("需管理员配置 OAuth", "Admin OAuth setup required") : c.status === "expired" ? tr("授权已过期", "Access expired") : toolsLabel(c.tools.length)}</p>
          </div>
          {showStatus(c)}
        </div>)}</div>
      </section>}
      {!data.remote && <p className={hint}>{tr("第三方 MCP 暂停使用，仍可断开连接。内置活页可单独使用。", "Third-party services are paused. You can still disconnect them and use LivePage.")}</p>}
      <PresetBrowser data={data} connect={connect} disabled={locked || !data.remote} />
    </> : <>
      <div className="flex flex-wrap items-center justify-between gap-2 text-sm text-muted-foreground">
        <span className="flex items-center gap-1.5"><Cloud className="size-4" />{data.runner ? tr("云端任务已开放", "Cloud tasks available") : tr("当前账号尚未开放云端执行", "Cloud execution unavailable for this account")}</span>
        {data.tokens_left != null && <Link className="hover:underline" to="/me/plan">{tr("剩余 ", "Remaining ")}{data.tokens_left.toLocaleString()} tokens</Link>}
      </div>
      {!profiles.length && <div className="space-y-3 rounded-xl border border-dashed p-5">
        <Bot className="text-muted-foreground size-6" />
        <p className="font-medium">{tr("从一个常做的任务开始", "Start with a recurring task")}</p>
        <p className={hint}>{tr("例如，连接一个调研工具，再建一个每周整理行业动态的 Agent。开通活页会自动生成一个可用配置。", "Connect a research tool for a weekly digest, or activate LivePage to get your first profile.")}</p>
        <Button size="sm" variant="outline" asChild><Link to="?view=plugins"><Plug />{tr("浏览 MCP 插件", "Browse MCP services")}</Link></Button>
      </div>}
      {profiles.map(name => {
        const history = data.profiles.filter(p => p.name === name);
        const current = history.find(p => p.profile === versions[name]) || history[0];
        const disabled = locked || !current.ready || !data.runner;
        return <Card key={name} className="py-4 shadow-none"><CardContent className="space-y-3 px-4">
          <div className="flex flex-wrap items-center justify-between gap-2">
            <h3 className="flex min-w-0 items-center gap-2 font-semibold wrap-anywhere"><Bot className="size-4 shrink-0" />{name}</h3>
            <select className={cn(select, "h-8 w-auto max-w-full font-mono text-xs")} aria-label={name + tr(" 版本", " version")}
              value={current.profile} onChange={e => setVersions({ ...versions, [name]: e.target.value })}>
              {history.map(p => <option key={p.profile}>{p.profile}</option>)}
            </select>
          </div>
          <p className={hint}>{current.agent} · {current.model || tr("默认模型", "Default model")} · {environment(current)} · {toolsLabel(toolCount(current.tools))}</p>
          {current.instructions && <p className="line-clamp-3 whitespace-pre-line text-sm wrap-anywhere">{current.instructions}</p>}
          {Object.entries(current.tools).map(([id, tools]) => <details key={id} className="text-sm wrap-anywhere">
            <summary className="cursor-pointer">{id} · {toolsLabel(tools.length)}</summary>
            <div className="pl-4 font-mono text-xs text-muted-foreground">{tools.join(" · ")}</div>
          </details>)}
          {!current.ready && <ErrorNote message={tr("请检查授权或使用新版本。", "Check permissions or select a new version.")} />}
          <div className="flex flex-wrap gap-2">
            <Button size="sm" disabled={disabled} onClick={() => setDialog({ kind: "run", config: current })}><Play />{tr("运行一次", "Run once")}</Button>
            <Button size="sm" variant="outline" disabled={disabled} onClick={() => nav("/?schedule=new", { state: { profile: current.profile } })}><CalendarClock />{tr("新建定时", "Schedule")}</Button>
            {name !== "livepage" && current === history[0] && <Button variant="ghost" size="sm" disabled={locked} onClick={() => setDialog({ kind: "edit", base: current })}><Pencil />{tr("编辑", "Edit")}</Button>}
          </div>
        </CardContent></Card>;
      })}
    </>}
    {dialog?.kind === "connect" && <ConnectDialog {...props} draft={dialog.draft} />}
    {dialog?.kind === "edit" && <ProfileDialog {...props} base={dialog.base} />}
    {dialog?.kind === "run" && <RunDialog {...props} config={dialog.config} />}
    {dialog?.kind === "disconnect" && <Modal busy={!!busy} close={close} title={tr("断开连接", "Disconnect") + " · " + dialog.connection.id}
      sub={tr("相关 Agent 和定时任务将无法继续使用这次授权。已生成的作品仍保留在原空间。", "Affected agents and schedules will lose access. Existing pages stay in their original workspace.")}>
      <ErrorNote message={error} />
      <div className="flex justify-end gap-2">
        <Button variant="outline" onClick={close} disabled={!!busy}>{tr("取消", "Cancel")}</Button>
        <Button variant="destructive" disabled={!!busy} onClick={() => connectionAction(dialog.connection, true)}>{tr("确认断开", "Disconnect")}</Button>
      </div>
    </Modal>}
  </div>;
}
