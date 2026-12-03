package api

import (
	"encoding/json"
	"html/template"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// The console's address for a runner task, /app/s/rt<n> (a runner row's url),
// is a small read-only page the hub draws itself: the console's session page
// knows a pod's sessions only. The person who owns the task reads its turns
// and outputs; anyone else gets the 404 an unknown session gets. To talk to
// the task, an agent uses session_say as before.

// runnerPageRef is the rt<n> of a runner page's path, 0 when p is not one;
// oid is the output a /o/<id> under it names (0: the page itself).
func runnerPageRef(p string) (id, oid int64) {
	ref, ok := strings.CutPrefix(p, AppPrefix+"/s/")
	if !ok {
		return 0, 0
	}
	ref, out, hasOut := strings.Cut(strings.TrimSuffix(ref, "/"), "/o/")
	id = store.ParseRunnerTaskRef(ref)
	if id == 0 || !hasOut {
		return id, 0
	}
	n, err := strconv.ParseInt(out, 10, 64)
	if err != nil || n <= 0 || strconv.FormatInt(n, 10) != out {
		return 0, 0
	}
	return id, n
}

var runnerPageTmpl = template.Must(template.New("runner").Parse(`<!DOCTYPE html>
<html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="robots" content="noindex,nofollow">{{if .Live}}<meta http-equiv="refresh" content="10">{{end}}
<title>{{.Ref}} · {{.Title}}</title>
<style>
body{font:15px/1.55 -apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;max-width:860px;margin:0 auto;padding:20px;color:#1f2328;background:#fff}
@media (prefers-color-scheme:dark){body{color:#e6edf3;background:#0d1117}.turn{border-color:#30363d}.meta,.k{color:#8b949e}pre{background:#161b22}}
h1{font-size:20px;margin:0 0 4px}.meta{color:#59636e;font-size:13px;margin-bottom:18px}
.turn{border-left:3px solid #d0d7de;padding:4px 12px;margin:10px 0;white-space:pre-wrap;word-break:break-word}
.user{border-color:#0969da}.assistant{border-color:#1a7f37}.system{border-color:#cf222e}
.k{color:#59636e;font-size:12px}pre{background:#f6f8fa;padding:10px;overflow:auto;font-size:13px}
</style></head><body>
<h1>{{.Title}}</h1>
<div class="meta">{{.Ref}} · {{.Agent}}{{if .Model}} · {{.Model}}{{end}} · {{.State}} · 第 {{.Turn}} 轮 · 更新于 {{.Updated}}{{if .Live}} · 每 10 秒刷新{{end}}</div>
{{if .More}}<div class="k">（更早的内容未显示）</div>{{end}}
{{range .Events}}<div class="turn {{.Role}}"><div class="k">{{.Role}} · {{.Kind}} · 第 {{.Turn}} 轮</div>{{.Text}}</div>
{{end}}
{{if .Outputs}}<h2 style="font-size:16px">输出（outputs/，保留 30 天）</h2>
<ul>{{range .Outputs}}<li><a href="{{.URL}}" rel="noopener">{{.Path}}</a> <span class="k">{{.Size}} 字节 · 第 {{.Turn}} 轮</span></li>
{{end}}</ul>{{end}}
{{if .Files}}<h2 style="font-size:16px">工作目录里的文本文件</h2>
{{range .Files}}<details><summary>{{.Path}} ({{len .Content}} 字节)</summary><pre>{{.Content}}</pre></details>
{{end}}{{end}}
<p class="k">只读页面。要继续这个任务，请在你的 Agent 里对 {{.Ref}} 用 session_say。</p>
</body></html>`))

// serveRunnerPage draws the read-only page of the caller's own runner task.
func (s *Server) serveRunnerPage(w http.ResponseWriter, r *http.Request, id int64) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		http.NotFound(w, r)
		return
	}
	pid := principalOf(r.Context())
	t, err := s.Store.RunnerTask(id)
	if err != nil || pid == "" || t.Principal != pid {
		http.NotFound(w, r)
		return
	}
	evs, more, err := s.Store.RunnerEvents(t.ID, 200)
	if err != nil {
		http.Error(w, "could not read the task", http.StatusInternalServerError)
		return
	}
	var files []runnerFile
	if t.FilesJSON != "" {
		_ = json.Unmarshal([]byte(t.FilesJSON), &files)
	}
	type outLink struct {
		Path, URL string
		Size      int64
		Turn      int
	}
	var outs []outLink
	if list, err := s.Store.RunnerOutputs(t.ID); err == nil {
		for _, o := range list {
			outs = append(outs, outLink{Path: o.Path, URL: runnerOutputPath(t, o.ID), Size: o.Size, Turn: o.Turn})
		}
	}
	title := t.Title
	if title == "" {
		title = t.Ref()
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Robots-Tag", "noindex, nofollow")
	w.Header().Set("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'")
	_ = runnerPageTmpl.Execute(w, map[string]any{
		"Ref": t.Ref(), "Title": title, "Agent": t.Agent, "Model": t.Model, "State": t.State, "Turn": t.Turn,
		"Updated": t.Updated.In(time.FixedZone("CST", 8*3600)).Format("2006-01-02 15:04"),
		"Live":    t.State == store.RunnerQueued || t.State == store.RunnerRunning,
		"Events":  evs, "More": more, "Files": files, "Outputs": outs,
	})
}
