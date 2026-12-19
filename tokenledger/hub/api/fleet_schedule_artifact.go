package api

import (
	"context"
	"encoding/json"
	"errors"
	"html"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/schedule"
)

// A task's result page (2026-12-19, the founder's call: «one task, one
// LivePage»). With fleet.schedule_artifact on for its owner, a succeeded run
// is written to the task's own private LivePage page in the owner's personal
// space — the same page every run, a new version each time — and only then is
// the WeChat card sent: its line is the result's first line, its tap lands on
// that page through Tokenman's own open road (runtimeOpen: in WeChat the
// silent sign-in, then LivePage's one-time owner code), so nobody signs in by
// hand. Everything rides the signed LivePage channel of the cloud runtime
// (runtime_livepage.go); a person with no LivePage connection gets one opened
// for them (runtimeSignup), unless fleet.runtime_signup is off.
//
// A page that cannot be written after the notice's retries still sends the
// card, with today's link (the schedule in the console): a broken page never
// costs anyone their result. Off (the default) changes nothing.
const (
	ScheduleArtifactKey  = "fleet.schedule_artifact"
	scheduleArtifactKind = "schedule_artifact"
)

func init() {
	hubSettings[ScheduleArtifactKey] = hubSetting{def: "off",
		help:  "a task's result as its own private LivePage page, the WeChat card linking to it: off | on (everyone) | principals comma-separated",
		check: checkScheduleArtifact}
}

func checkScheduleArtifact(_ *Server, v string) (string, string) {
	v = strings.TrimSpace(v)
	switch strings.ToLower(v) {
	case "on", "*":
		return "on", ""
	case "off":
		return "off", ""
	}
	var out []string
	for _, p := range strings.Split(v, ",") {
		if p = strings.TrimSpace(p); p == "" {
			continue
		}
		if !regionPrincipalRE.MatchString(p) {
			return "", ScheduleArtifactKey + ": " + p + " is not a principal (gh:<id>, p:<uuid>, …)"
		}
		out = append(out, p)
	}
	if len(out) == 0 {
		return "", ScheduleArtifactKey + ` is off | on | principals comma-separated, or "" for the default (off)`
	}
	return strings.Join(out, ","), ""
}

// scheduleArtifactOn says whether pid's task results become their page.
func (s *Server) scheduleArtifactOn(pid string) bool {
	v := strings.TrimSpace(s.setting(ScheduleArtifactKey))
	switch strings.ToLower(v) {
	case "", "off":
		return false
	case "on", "*":
		return true
	}
	for _, p := range strings.Split(v, ",") {
		if strings.TrimSpace(p) == pid {
			return true
		}
	}
	return false
}

// scheduleArtifactNotice writes the page notice for a run the card waits on.
func (s *Server) scheduleArtifactNotice(run store.ScheduleRun) bool {
	n := store.Notice{ID: "na-schedule-" + run.ID, Kind: scheduleArtifactKind, Owner: run.Owner, Refs: []string{run.ID}}
	if e := s.Store.EnqueueNotice(n, time.Now()); e != nil {
		prior, err := s.Store.Notice(n.ID)
		if err != nil || prior == nil || prior.Owner != run.Owner {
			return false
		}
	}
	s.notifyKick()
	return true
}

// scheduleCard writes the WeChat card for run (after its page, or without one).
func (s *Server) scheduleCard(run store.ScheduleRun) {
	n := store.Notice{ID: "nt-schedule-" + run.ID, Kind: "schedule_result", Owner: run.Owner, Prefer: store.NotifyWeChat, Refs: []string{run.ID}}
	if e := s.Store.EnqueueNotice(n, time.Now()); e == nil {
		s.notifyKick()
	}
}

func (s *Server) scheduleWantsCard(run store.ScheduleRun, row store.Schedule) bool {
	var snapshot struct {
		Consent schedule.Delivery `json:"consent"`
	}
	_ = json.Unmarshal(run.Delivery, &snapshot)
	return snapshot.Consent.WeChat && row.Spec.Delivery.WeChat && !row.Spec.Deleted
}

// scheduleArtifactDelivery writes run's result to its task's page, then sends
// the card; a page still processing is asked again later.
func (s *Server) scheduleArtifactDelivery(ctx context.Context, n store.Notice, now time.Time) {
	finish := func(state string) { _ = s.Store.FinishNotice(n.ID, state, "livepage", now) }
	if len(n.Refs) != 1 {
		finish(store.NoticeUndelivered)
		return
	}
	run, e := s.Store.ScheduleRun(n.Owner, n.Refs[0])
	if e != nil {
		s.retryNotice(n, now, "schedule artifact", []string{"result unavailable"})
		return
	}
	row, e := s.Store.Schedule(n.Owner, run.ScheduleID)
	if e != nil || row.Spec.Deleted {
		finish(store.NoticeUndelivered)
		return
	}
	var delivery map[string]any
	_ = json.Unmarshal(run.Delivery, &delivery)
	if delivery == nil {
		delivery = map[string]any{}
	}
	save := func() {
		b, _ := json.Marshal(delivery)
		_ = s.Store.ScheduleDelivery(n.Owner, run.ID, b)
	}
	card := func() {
		if s.scheduleWantsCard(run, row) {
			s.scheduleCard(run)
		}
	}
	if asString(delivery["artifact"]) == "sent" {
		card()
		finish(store.NoticeSent)
		return
	}
	url, state, err := s.scheduleArtifactPublish(ctx, run, row, now)
	switch {
	case err == nil && state == "published" && url != "":
		delivery["artifact"], delivery["artifact_url"] = "sent", url
		save()
		card()
		finish(store.NoticeSent)
	case n.Attempts >= notifyRetries:
		// give the page up, never the result: the card goes with today's link
		why := "page not confirmed"
		if err != nil {
			why = err.Error()
		}
		delivery["artifact"], delivery["artifact_error"] = "failed", clip(why, 200)
		save()
		card()
		_ = s.Store.HubAudit(notifyActor, "notify.undelivered", n.Owner, "ok", "schedule artifact · "+why+" · card sent without the page", now)
		finish(store.NoticeUndelivered)
	default:
		why := state
		if err != nil {
			why = err.Error()
		}
		s.retryNotice(n, now, "schedule artifact", []string{why})
	}
}

// scheduleArtifactPublish writes (or settles) run's version of its task page:
// the page's owner URL and its state.
func (s *Server) scheduleArtifactPublish(ctx context.Context, run store.ScheduleRun, row store.Schedule, now time.Time) (string, string, error) {
	pid := run.Owner
	d, err := s.runtimeLoad(pid)
	if err != nil {
		return "", "", err
	}
	conn, ok := d.Connections["livepage"]
	// a Tokenman-opened space whose key is spent (90 days) is opened again —
	// the same person, the same space (LivePage finds them by the subject)
	if expiring := ok && conn.Auth == "tokenman" && !conn.Expires.IsZero() && !now.Add(time.Hour).Before(conn.Expires); !ok || expiring {
		if !s.settingOn(runtimeSignupKey) {
			return "", "", errors.New("LivePage activation is paused")
		}
		if _, err = s.runtimeSignup(ctx, pid, d, true); err != nil {
			return "", "", err
		}
		if d, err = s.runtimeLoad(pid); err != nil {
			return "", "", err
		}
		conn = d.Connections["livepage"]
	}
	c, err := s.runtimeRefresh(ctx, pid, conn)
	if err != nil {
		return "", "", err
	}
	key := row.Spec.ID
	op := key + "/" + run.Slot + "/1" // as runtimePageIDs names an occurrence: the agent's own write is reused
	allowed := func() bool {
		r, e := s.Store.Schedule(pid, key)
		return e == nil && !r.Spec.Deleted && s.scheduleArtifactOn(pid) && ctx.Err() == nil
	}
	page, err := s.Store.RuntimePageOperation(pid, key, op)
	if err != nil {
		return "", "", err
	}
	if page.Operation != "" && page.Binding != runtimePageBinding(c) {
		return "", "", errors.New("the page belongs to another LivePage account")
	}
	name, args := "save_private_page", map[string]any{"title": clipRunes(row.Spec.Name, 160), "html": scheduleArtifactHTML(row.Spec, run, now)}
	if page.Operation == op {
		if page.State != "processing" {
			r := s.runtimePageReceipt(c, page)
			return asString(r["url"]), asString(r["status"]), nil
		}
		name, args = "page_status", map[string]any{}
	}
	out, err := s.runtimeReport(ctx, pid, key, op, c, name, args, allowed, nil)
	if err != nil {
		return "", "", err
	}
	s.scheduleSpaceAfterPublish(ctx, pid, key, c, allowed)
	r, _ := out.(map[string]any)
	return asString(r["url"]), asString(r["status"]), nil
}

// scheduleHeadline is a result's first meaningful line, as the card shows it.
func scheduleHeadline(text string) string {
	for _, line := range strings.Split(text, "\n") {
		line = strings.TrimSpace(mdStrip.ReplaceAllString(strings.TrimSpace(line), ""))
		line = strings.NewReplacer("**", "", "__", "", "`", "").Replace(line)
		if line == "" || strings.Trim(line, "-=*_| ") == "" {
			continue
		}
		return line
	}
	return ""
}

var mdStrip = regexp.MustCompile(`^(#{1,6}\s+|[-*+]\s+|\d+[.)]\s+|>\s*)`)

// scheduleArtifactHTML is the page: the task, this run's result, when it runs
// next, the credit. Everything the model wrote is escaped first; the light
// Markdown it uses (headings, lists, bold, code, links, tables) is drawn after.
func scheduleArtifactHTML(spec schedule.Spec, run store.ScheduleRun, now time.Time) string {
	loc, err := time.LoadLocation(spec.Timezone)
	if err != nil || spec.Timezone == "" {
		loc = chinaTZ
	}
	at := time.Unix(run.Ended, 0)
	if run.Ended == 0 {
		at = now
	}
	meta := "本期 · " + at.In(loc).Format("01-02 15:04")
	if spec.Enabled && spec.Cron+spec.At != "" {
		if next, e := schedule.Preview(spec, now); e == nil && !next.IsZero() {
			meta += "　下次 · " + next.In(loc).Format("01-02 15:04")
		}
	}
	var b strings.Builder
	b.WriteString(`<!doctype html><html lang="zh"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>`)
	b.WriteString(html.EscapeString(spec.Name))
	b.WriteString(`</title><style>
body{margin:0;background:#f6f7f9;color:#1f2329;font:16px/1.75 -apple-system,BlinkMacSystemFont,"PingFang SC","Helvetica Neue",sans-serif}
main{max-width:46rem;margin:0 auto;padding:20px 18px 40px}
header{padding:6px 0 14px;border-bottom:1px solid #e5e6eb;margin-bottom:18px}
header h1{font-size:22px;line-height:1.35;margin:0 0 6px}
.meta{color:#646a73;font-size:13px}
article{background:#fff;border-radius:12px;padding:18px 18px 8px;box-shadow:0 1px 2px rgba(0,0,0,.04);overflow-wrap:anywhere}
article h2{font-size:18px;margin:18px 0 8px}article h3{font-size:16px;margin:16px 0 6px}
article ul,article ol{padding-left:1.3em}article li{margin:4px 0}
article code{background:#f2f3f5;border-radius:4px;padding:1px 4px;font-size:14px}
article pre{background:#f2f3f5;border-radius:8px;padding:10px;overflow-x:auto;font-size:13px}
article table{border-collapse:collapse;display:block;overflow-x:auto;font-size:14px;margin:10px 0}
article th,article td{border:1px solid #e5e6eb;padding:6px 8px;text-align:left;white-space:nowrap}
article a{color:#1f6feb}
.past{color:#8f959e;font-size:13px;margin:16px 2px 0}
footer{color:#8f959e;font-size:12px;text-align:center;margin-top:28px}
</style></head><body><main><header><h1>`)
	b.WriteString(html.EscapeString(spec.Name))
	b.WriteString(`</h1><div class="meta">`)
	b.WriteString(html.EscapeString(meta))
	b.WriteString(`</div></header><article>`)
	b.WriteString(renderLightMarkdown(run.Summary))
	b.WriteString(`</article><p class="past">每次运行更新这一页，往期结果保留在页面的历史版本里。</p><footer>Tokenman</footer></main></body></html>`)
	return b.String()
}

var (
	mdBold = regexp.MustCompile(`\*\*([^*]+)\*\*`)
	mdCode = regexp.MustCompile("`([^`]+)`")
	mdLink = regexp.MustCompile(`\[([^\]]+)\]\((https?://[^\s)]+)\)`)
	mdURL  = regexp.MustCompile(`(^|[\s(（])(https?://[^\s<)）]+)`)
	mdHead = regexp.MustCompile(`^(#{1,6})\s+(.*)$`)
	mdUL   = regexp.MustCompile(`^\s*[-*+]\s+(.*)$`)
	mdOL   = regexp.MustCompile(`^\s*\d+[.)]\s+(.*)$`)
	mdRule = regexp.MustCompile(`^\s*([-*_]\s*){3,}$`)
	mdSep  = regexp.MustCompile(`^\s*\|?\s*:?-{2,}:?\s*(\|\s*:?-{2,}:?\s*)*\|?\s*$`)
)

func mdInline(s string) string {
	s = html.EscapeString(s)
	s = mdCode.ReplaceAllString(s, "<code>$1</code>")
	s = mdBold.ReplaceAllString(s, "<strong>$1</strong>")
	s = mdLink.ReplaceAllString(s, `<a href="$2" rel="noopener">$1</a>`)
	if !strings.Contains(s, "<a ") {
		s = mdURL.ReplaceAllString(s, `$1<a href="$2" rel="noopener">$2</a>`)
	}
	return s
}

func mdCells(line string) []string {
	line = strings.TrimSpace(line)
	line = strings.TrimSuffix(strings.TrimPrefix(line, "|"), "|")
	cells := strings.Split(line, "|")
	for i := range cells {
		cells[i] = strings.TrimSpace(cells[i])
	}
	return cells
}

// renderLightMarkdown draws the Markdown a model's report uses. Not a full
// Markdown: what it does not know stays a paragraph, escaped.
func renderLightMarkdown(text string) string {
	lines := strings.Split(strings.ReplaceAll(text, "\r\n", "\n"), "\n")
	var b strings.Builder
	list := ""
	var para []string
	flushPara := func() {
		if len(para) > 0 {
			b.WriteString("<p>" + strings.Join(para, "<br>") + "</p>")
			para = nil
		}
	}
	closeList := func() {
		if list != "" {
			b.WriteString("</" + list + ">")
			list = ""
		}
	}
	for i := 0; i < len(lines); i++ {
		line := lines[i]
		trim := strings.TrimSpace(line)
		switch {
		case strings.HasPrefix(trim, "```"):
			flushPara()
			closeList()
			var code []string
			for i++; i < len(lines) && !strings.HasPrefix(strings.TrimSpace(lines[i]), "```"); i++ {
				code = append(code, lines[i])
			}
			b.WriteString("<pre>" + html.EscapeString(strings.Join(code, "\n")) + "</pre>")
		case trim == "":
			flushPara()
			closeList()
		case mdHead.MatchString(trim):
			flushPara()
			closeList()
			m := mdHead.FindStringSubmatch(trim)
			lvl := len(m[1]) + 1
			if lvl > 4 {
				lvl = 4
			}
			tag := string(rune('0' + lvl))
			b.WriteString("<h" + tag + ">" + mdInline(m[2]) + "</h" + tag + ">")
		case mdRule.MatchString(trim):
			flushPara()
			closeList()
			b.WriteString("<hr>")
		case strings.HasPrefix(trim, "|") && i+1 < len(lines) && mdSep.MatchString(lines[i+1]):
			flushPara()
			closeList()
			b.WriteString("<table><thead><tr>")
			for _, c := range mdCells(trim) {
				b.WriteString("<th>" + mdInline(c) + "</th>")
			}
			b.WriteString("</tr></thead><tbody>")
			for i += 2; i < len(lines) && strings.HasPrefix(strings.TrimSpace(lines[i]), "|"); i++ {
				b.WriteString("<tr>")
				for _, c := range mdCells(lines[i]) {
					b.WriteString("<td>" + mdInline(c) + "</td>")
				}
				b.WriteString("</tr>")
			}
			i--
			b.WriteString("</tbody></table>")
		case mdUL.MatchString(line) || mdOL.MatchString(line):
			flushPara()
			kind, m := "ul", mdUL.FindStringSubmatch(line)
			if m == nil {
				kind, m = "ol", mdOL.FindStringSubmatch(line)
			}
			if list != kind {
				closeList()
				b.WriteString("<" + kind + ">")
				list = kind
			}
			b.WriteString("<li>" + mdInline(m[1]) + "</li>")
		case strings.HasPrefix(trim, ">"):
			flushPara()
			closeList()
			b.WriteString("<blockquote>" + mdInline(strings.TrimSpace(strings.TrimPrefix(trim, ">"))) + "</blockquote>")
		default:
			closeList()
			para = append(para, mdInline(trim))
		}
	}
	flushPara()
	closeList()
	return b.String()
}

// resultPagePrefix is a task's result page as the card links it.
const resultPagePrefix = AppPrefix + "/r/"

// serveResultPage opens key's result page as its signed-in owner: LivePage's
// one-time owner code (runtimeOpenPage), or the page's own address for a
// linked LivePage account. A page that is not there (yet) lands on the task.
func (s *Server) serveResultPage(w http.ResponseWriter, r *http.Request, key string) {
	pid := principalOf(r.Context())
	back := AppPrefix + "/schedules?id=" + url.QueryEscape(key)
	if pid == "" || doorOf(r.Context()) == doorAgent || viewAsOf(r.Context()) != nil || strings.ContainsAny(key, "/?#") {
		http.Redirect(w, r, back, http.StatusSeeOther)
		return
	}
	p, err := s.Store.RuntimePage(pid, key)
	if err != nil || p.State != "published" {
		_ = s.Store.HubAudit(pid, "schedule.result_page.open", pid, "fallback", key+" · no published page", time.Now())
		http.Redirect(w, r, back, http.StatusSeeOther)
		return
	}
	// every tap is counted (opens, second opens: /tmp/tm-art/track.sql)
	_ = s.Store.HubAudit(pid, "schedule.result_page.open", pid, "ok", key, time.Now())
	d, err := s.runtimeLoad(pid)
	if err == nil {
		if c := d.Connections["livepage"]; c.Auth != "tokenman" && p.URL != "" && p.Binding == runtimePageBinding(c) {
			http.Redirect(w, r, p.URL, http.StatusSeeOther)
			return
		}
	}
	w.Header().Set("Cache-Control", "no-store")
	r2 := r.Clone(r.Context())
	r2.URL.Path = runtimeOpen + key
	s.runtimeOpenPage(&resultOpenWriter{ResponseWriter: w, back: back, r: r}, r2, pid)
}

// resultOpenWriter turns runtimeOpenPage's refusals into the task's own page.
type resultOpenWriter struct {
	http.ResponseWriter
	back    string
	r       *http.Request
	swallow bool
}

func (o *resultOpenWriter) WriteHeader(code int) {
	if code >= 400 {
		o.swallow = true
		http.Redirect(o.ResponseWriter, o.r, o.back, http.StatusSeeOther)
		return
	}
	o.ResponseWriter.WriteHeader(code)
}

func (o *resultOpenWriter) Write(b []byte) (int, error) {
	if o.swallow {
		return len(b), nil
	}
	return o.ResponseWriter.Write(b)
}
