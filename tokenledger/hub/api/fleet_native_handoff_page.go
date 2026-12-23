package api

import (
	"html/template"
	"net/http"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/fleetid"
)

const nativePageHead = `<!doctype html>
<html lang="zh-CN"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>{{.Task}} · Fleet Native</title><style>
:root{color-scheme:light dark;font:16px/1.65 system-ui,-apple-system,sans-serif}
body{margin:0}main{max-width:35rem;padding:5vh 6vw;margin:auto}
small{letter-spacing:.08em;opacity:.75}h1{font-size:1.55rem;font-weight:600;line-height:1.4}
section{border-block:1px solid #858c9b66;margin-block:2em;padding-block:1em}
code{font-size:.9em;overflow-wrap:anywhere}button{font:inherit;border:0;border-radius:.65em;cursor:pointer;padding:.65em 1.1em;margin-right:.6em}
button[value=approve],button[value=select]{background:#14674d;color:white}
button:focus-visible{outline-offset:4px}p{margin:1em 0}b{font-weight:600}
</style><main><small>FLEET NATIVE　/　{{if .Claude}}CLAUDE{{else}}CODEX{{end}}</small>`

var nativePage = template.Must(template.New("native").Parse(nativePageHead + `
<h1>{{.Title}}</h1>
<section><b>{{.Task}}</b>　{{.Machine}} · {{.Login}}<br>
工作目录　<code>{{.Workspace}}</code><br>
原生会话　<code>{{.Native}}</code><br>交接编号　<code>{{.Run}}</code></section>
{{if .Pending}}{{if .Claude}}
<p>仅允许原设备在上方目录为这条 Claude 会话取得一次执行权。确认后两分钟内有效，执行最长 {{.Hours}} 小时。停止后交还，不能重复启动。</p>
<p>这次确认不登录厂商、不分配新的订阅、不授权按量计费。执行权与模型可用性分别核验，工具审批仍由本人决定。</p>
{{else}}<p>允许这台设备在原项目接回此会话一次。Hub 会按现有订阅策略分配账号。接管期间，Classic 暂停唤醒这条任务。</p>
<p>确认后请在两分钟内回到终端启动。本次执行授权最长 {{.Hours}} 小时，提前退出时撤销，不自动续期。你仍需亲自发送首条消息，并在 Codex 里决定是否批准操作。</p>{{end}}
<form method="post"><input type="hidden" name="run" value="{{.Run}}">
<button name="action" value="decline">拒绝</button><button name="action" value="approve">确认本次接管</button></form>
{{else}}<p>{{.Note}}</p>{{end}}
</main></html>`))

func nativePageHeaders(w http.ResponseWriter) {
	w.Header().Set("X-Frame-Options", "DENY")
	w.Header().Set("Referrer-Policy", "no-referrer")
	w.Header().Set("Content-Security-Policy", "default-src 'none'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'; style-src 'unsafe-inline'")
}

// The UI never posts a subscription, worker, login or arbitrary native ID.
// Loading or refreshing the page cannot start or approve anything.
func (s *Server) handoffPage(w http.ResponseWriter, r *http.Request, p fleetPrincipal) {
	nativePageHeaders(w)
	key := r.URL.Query().Get("run")
	if !store.IsFleetID(key) || len(r.URL.Query()["run"]) != 1 {
		httpError(w, 400, "invalid run")
		return
	}
	a, err := s.Store.NativeHandoffForOwner(p.Person, key)
	_, id, bad := fleetid.ParseWorkerID(a.Worker)
	if err != nil || bad != nil {
		httpError(w, 404, "no personal handoff")
		return
	}
	now := time.Now()
	i := nativeIntent{Task: a.Task, ID: id, Native: a.Native, Run: a.Run}
	current, rec, err := s.selectedNative(i, p.Person, a.Endpoint, now, a.Provider)
	if err != nil || !p.sees(rec.Machine, rec.Login) || current != a {
		httpError(w, 409, "task or device changed")
		return
	}
	if r.Method == http.MethodPost {
		r.Body = http.MaxBytesReader(w, r.Body, 1024)
		if !sameOrigin(r) || r.ParseForm() != nil || len(r.PostForm) != 2 || len(r.PostForm["run"]) != 1 ||
			len(r.PostForm["action"]) != 1 || r.PostForm.Get("run") != key {
			httpError(w, 400, "invalid review")
			return
		}
		choice := r.PostForm.Get("action")
		target := map[string]string{"approve": "approved", "decline": "declined"}[choice]
		if target == "" || s.Store.AdvanceNativeHandoff(a, target, now) != nil {
			httpError(w, 409, "review expired or changed")
			return
		}
		http.Redirect(w, r, NativeHandoffPath+"?run="+key, http.StatusSeeOther)
		return
	}
	if r.Method != http.MethodGet {
		httpError(w, 405, "GET or POST only")
		return
	}
	state, until, err := s.Store.NativeHandoffState(a)
	if err != nil {
		httpError(w, 409, "handoff has changed")
		return
	}
	if (state == "requested" || state == "approved") && now.Unix() >= until {
		state = "expired"
	}
	title := map[string]string{"requested": "允许接回原会话吗？", "approved": "已确认本次接管", "declined": "已拒绝", "admitting": "正在核对执行资格", "claimed": "本次交接已使用", "released": "任务已退出", "expired": "本次申请已过期"}[state]
	note := "请返回终端核对交接状态。"
	if state == "approved" {
		note = "请在确认后的两分钟内回到原终端启动。尚未发送消息。"
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	_ = nativePage.Execute(w, map[string]any{"Claude": a.Provider == "claude", "Task": a.Task, "Machine": rec.Machine, "Login": rec.Login, "Native": a.Native, "Workspace": a.Workspace, "Run": a.Run, "Pending": state == "requested", "Title": title, "Note": note, "Hours": SessionCredTTL.Hours()})
}
