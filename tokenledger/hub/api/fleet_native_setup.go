package api

import (
	"errors"
	"fmt"
	"html/template"
	"net/http"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

const nativeSettingPage = "/admin/settings/" + NativeHandoffKey

// Only these three read-only destinations survive sign-in. A return address
// carries no grant. Both the admin and owner gates run on the new request.
func nativeReturnOK(to string) bool {
	if to == nativeSettingPage {
		return true
	}
	if task, ok := strings.CutPrefix(to, NativeSetupPath+"?task="); ok {
		n := store.ParseTaskRef(task)
		return n > 0 && task == store.TaskRef(n)
	}
	run, ok := strings.CutPrefix(to, NativeHandoffPath+"?run=")
	return ok && store.IsFleetID(run)
}

func rememberNativeReturn(w http.ResponseWriter, r *http.Request) bool {
	to := r.URL.RequestURI()
	if r.Method == http.MethodGet && wantsHTML(r) && nativeReturnOK(to) {
		http.SetCookie(w, &http.Cookie{Name: entryReturnCookie, Value: to, Path: "/",
			HttpOnly: true, SameSite: http.SameSiteLaxMode, Secure: isHTTPS(r), MaxAge: int(loginCookieTTL.Seconds())})
	}
	return false
}

var nativeSetupPage = template.Must(template.New("native-setup").Parse(nativePageHead + `
<h1>{{.Title}}</h1>
<section><b>{{.Task}}</b>　{{.Machine}} · {{.Login}}<br>
Fleet ID　<code>{{.ID}}</code><br>原生会话　<code>{{.Native}}</code></section>
{{if .Ready}}{{if .Claude}}<p>只允许这条 Claude 任务申请执行权，每次仍需本人确认。不会启动任务、改变 Codex 设置、登录厂商或发消息。</p>{{else}}<p>当前设置为关闭。只允许上面这条任务申请接回，直到管理员关闭或更改设置。订阅仍由 Hub 分配。</p>
<p>保存不会启动 Codex 或发送消息。每次接管仍需任务本人确认。</p>{{end}}
<form method="post"><input type="hidden" name="review" value="{{.Review}}">
<button name="action" value="select">只为 {{.Task}} 开放申请</button></form>
{{else}}<p>{{.Note}}</p>{{end}}
<p><a href="/admin/settings/{{.Key}}">查看接管设置</a></p></main></html>`))

// Same administrator and policy middleware as the settings console, with a
// narrower scope. Resolve only the signed-in administrator's own task, never
// an arbitrary owner, credential, subscription or UUID from the address.
func (s *Server) handleNativeSetup(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	nativePageHeaders(w)
	if r.Method != http.MethodGet && r.Method != http.MethodPost {
		w.Header().Set("Allow", "GET, POST")
		httpError(w, 405, "GET or POST only")
		return
	}
	p, err := s.FleetPrincipal(r)
	if err != nil || roleOf(r.Context()) != roleAdmin || sessionOf(r.Context()) == nil ||
		p.API || p.Grant != nil || p.Worker != nil || !isPerson(p.Person) || p.Person != p.Actor || viewAsAsked(r) != "" {
		httpError(w, 403, "请用拥有该任务的 Hub 管理员身份登录。")
		return
	}
	if !nativeReturnOK(r.URL.RequestURI()) || r.URL.Path != NativeSetupPath {
		httpError(w, 400, "invalid task reference")
		return
	}
	task := r.URL.Query().Get("task")
	t, err := s.Store.ResolveFleetTask(p.Person, task)
	if err != nil || t.Owner != p.Person || t.Ref != task || !store.IsFleetID(t.FID) {
		httpError(w, 404, "当前登录身份下没有这条任务。")
		return
	}
	rec, err := s.Store.FleetIDOf(p.Person, t.FID)
	if err != nil || len(rec.Natives) == 0 || !p.sees(rec.Machine, rec.Login) {
		httpError(w, 409, "原节点或会话未核实，已保留设置。")
		return
	}
	id := rec.Natives[len(rec.Natives)-1].Native
	key, selectTask := NativeHandoffKey, s.Store.SelectNativeHandoff
	if rec.Agent == "claude" {
		key, selectTask = NativeClaudeHandoffKey, s.Store.SelectNativeClaudeHandoff
	}
	if (rec.Agent != "claude" && rec.Agent != "codex") || !store.IsFleetID(id) || !coldIdentityFor(nativeIntent{Task: task, ID: t.FID, Native: id}, t, rec, p.Person, rec.Agent) {
		httpError(w, 409, "当前任务不符合原生接管条件，已保留设置。")
		return
	}
	settings, err := s.Store.FleetSettingsNow()
	if err != nil {
		httpError(w, 503, "无法核对接管设置，请稍后重试。")
		return
	}
	current := settings[key]
	review := key + "/" + fmt.Sprintf("%s/%s/%s/%d/%d/%s/%s/%s", task, t.FID, id, t.Generation, rec.Seq, rec.EndpointID, rec.Machine, rec.Login)
	if r.Method == http.MethodPost {
		r.Body = http.MaxBytesReader(w, r.Body, 1024)
		if !sameOrigin(r) || r.Header.Get("Content-Type") != "application/x-www-form-urlencoded" ||
			r.ParseForm() != nil || len(r.PostForm) != 2 || len(r.PostForm["review"]) != 1 ||
			len(r.PostForm["action"]) != 1 || r.PostForm.Get("action") != "select" || r.PostForm.Get("review") != review {
			httpError(w, 400, "核对信息已变化，请重新打开原任务。")
			return
		}
		if current != "" && current != "off" {
			httpError(w, 409, "接管设置已经变化，未覆盖原值。")
			return
		}
		now := time.Now()
		if err := selectTask(t.FID, now); err != nil {
			if errors.Is(err, store.ErrHandoffChanged) {
				httpError(w, 409, "接管设置已经变化，未覆盖原值。")
			} else {
				httpError(w, 503, "无法保存接管设置，请先核对当前值。")
			}
			return
		}
		s.settingAudit(actorOf(r), key, current, t.FID, now)
		current = t.FID
	}
	title, note := "仅开放这条任务的申请？", ""
	switch current {
	case "", "off":
	case t.FID:
		title, note = "已开放接管申请", "返回 Fleet Native 继续。请在本人确认页核对本次执行的节点和目录。"
	default:
		title, note = "已保留现有设置", "另一条任务已开放申请，未更改任何设置。"
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	_ = nativeSetupPage.Execute(w, map[string]any{"Claude": rec.Agent == "claude", "Key": key, "Task": task, "ID": t.FID, "Native": id, "Machine": rec.Machine,
		"Login": rec.Login, "Review": review, "Ready": note == "", "Title": title, "Note": note})
}
