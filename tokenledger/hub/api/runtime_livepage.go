package api

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"html"
	"net/http"
	"net/url"
	"regexp"
	"slices"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

const (
	signedPartnerHost = "cn.getlivepage.com"
	livePageWebOrigin = "https://getlivepage.com"
)

func (s *Server) runtimePartnerReady() bool {
	return len(s.RuntimeSigner) == ed25519.PrivateKeySize || s.LivePage.ready()
}

func (s *Server) personalPageOrigin() string {
	if len(s.RuntimeSigner) == ed25519.PrivateKeySize {
		return "https://" + signedPartnerHost
	}
	return livePageWebOrigin
}

// The signed channel targets a fixed region and signs each consent or owner
// action only once. It is independent of the legacy, in-cluster trial partner.
func (s *Server) runtimePartner(ctx context.Context, action, secret string, body, dst any) error {
	if !s.runtimePartnerReady() {
		return errors.New("LivePage signup is not configured on this hub")
	}
	if action != "provision" && action != "open" && action != "revoke" {
		return errors.New("unknown partner action")
	}
	headers := map[string]string{}
	if secret != "" {
		headers["Authorization"] = "Bearer " + secret
	}
	data, err := json.Marshal(body)
	if err != nil {
		return err
	}
	if len(s.RuntimeSigner) == ed25519.PrivateKeySize {
		path := "/partners/tokenman/v1/" + action
		endpoint := s.personalPageOrigin() + path
		stamp, nonce := fmt.Sprint(time.Now().Unix()), runtimeRand()
		msg := fmt.Sprintf("tokenman-livepage-v1\nPOST\n%s\n%s\n%s\n%s\n%x\n%x", signedPartnerHost, path, stamp, nonce,
			sha256.Sum256([]byte(headers["Authorization"])), sha256.Sum256(data))
		headers["X-Tokenman-Time"] = stamp
		headers["X-Tokenman-Nonce"] = nonce
		headers["X-Tokenman-Signature"] = base64.RawURLEncoding.EncodeToString(ed25519.Sign(s.RuntimeSigner, []byte(msg)))
		return runtimeJSON(ctx, s.remoteHTTP(endpoint, "", ""), "POST", endpoint, "application/json", bytes.NewReader(data), headers, dst)
	}
	client := *s.LivePage.client()
	client.CheckRedirect = noRuntimeRedirect
	headers["X-Partner-Token"] = s.LivePage.Key
	return runtimeJSON(ctx, &client, "POST", strings.TrimRight(s.LivePage.URL, "/")+"/internal/partner/tokenman/"+action, "application/json", bytes.NewReader(data), headers, dst)
}

func (s *Server) runtimeRevokePartner(ctx context.Context, c runtimeConnection) bool {
	if c.Auth != "tokenman" || c.Secret == "" {
		return true
	}
	var reply struct{ Revoked bool }
	return s.runtimePartner(ctx, "revoke", c.Secret, struct{}{}, &reply) == nil && reply.Revoked
}

func (s *Server) runtimeSignup(ctx context.Context, pid string, d *runtimeDocument, consent bool) (any, error) {
	if !consent {
		return nil, errors.New("confirm private LivePage activation")
	}
	if old, ok := d.Connections["livepage"]; ok && old.Auth != "tokenman" {
		return nil, errors.New("disconnect the existing LivePage account first")
	}
	if d.Subject == "" {
		d.Subject = runtimeRand()
		if e := s.runtimeSave(pid, d); e != nil {
			return nil, e
		}
	}
	var resp struct {
		User      struct{ ID string }
		Workspace struct{ ID, Name string }
		Token     struct {
			Plain   string
			Expires time.Time `json:"expires_at"`
		}
	}
	now := time.Now().UTC()
	e := s.runtimePartner(ctx, "provision", "", map[string]any{"subject": d.Subject, "consent_terms": "tokenman-livepage-v1", "consent_at": now.Format(time.RFC3339)}, &resp)
	if e != nil || resp.User.ID == "" || resp.Workspace.ID == "" || resp.Token.Plain == "" || !resp.Token.Expires.After(now) {
		return nil, errors.New("LivePage did not confirm signup")
	}
	c, _ := runtimeTarget("livepage", "livepage", "", "tokenman")
	c.Secret, c.Workspace, c.SpaceName, c.User, c.Expires = resp.Token.Plain, resp.Workspace.ID, resp.Workspace.Name, resp.User.ID, resp.Token.Expires
	for _, t := range livePageRuntimeTools() {
		c.Tools[t.Name] = t.Digest
	}
	old := d.Connections["livepage"]
	if old.User == c.User && old.Workspace == c.Workspace {
		c.Generation = old.Generation
	}
	d.Connections[c.ID] = c
	// Give each user a ready-to-run profile, pinned to this connection.
	ref := d.livePageProfile(c)
	if e = s.runtimeSave(pid, d); e != nil {
		s.runtimeRevokePartner(ctx, c)
		return nil, e
	}
	remote := s.runtimeRevokePartner(ctx, old)
	return map[string]any{"connection": runtimeConnectionView(c), "profile": ref, "previous_revoked": remote}, nil
}

func livePageRuntimeTools() []runtimeTool {
	empty := map[string]any{"type": "object", "properties": map[string]any{}, "additionalProperties": false}
	return []runtimeTool{
		{Name: "save_private_page", Digest: "save-private-v1", Description: "Create or update this task's private LivePage HTML report. One write per turn. Never share externally. Return the confirmed owner URL only after status published.", Schema: map[string]any{"type": "object", "properties": map[string]any{"title": map[string]any{"type": "string", "maxLength": 160}, "html": map[string]any{"type": "string", "maxLength": 100000}}, "required": []string{"title", "html"}, "additionalProperties": false}},
		{Name: "page_status", Digest: "status-v1", Description: "Check this task's LivePage version and private delivery receipt.", Schema: empty, ReadOnly: true},
		{Name: "read_page", Digest: "read-v1", Description: "Read the last confirmed version of this task's private report.", Schema: empty, ReadOnly: true},
	}
}

func (s *Server) runtimePageIDs(t store.RunnerTask) (string, string, error) {
	key := t.Ref()
	op := fmt.Sprintf("%s/%d", key, t.Turn)
	// runnerNew appends "#<item>" to every client key, including keys that
	// start with "schedule:". A scheduler-generated run ID never contains '#'.
	if id, ok := strings.CutPrefix(t.IdemKey, taskRunnerScheduleIdem); ok && !strings.Contains(id, "#") {
		run, e := s.Store.ScheduleRun(t.Principal, id)
		if e != nil {
			return "", "", errors.New("schedule unavailable")
		}
		key = run.ScheduleID
		op = fmt.Sprintf("%s/%s/%d", key, run.Slot, t.Turn)
	}
	return key, op, nil
}

func runtimePageBinding(c runtimeConnection) string { return scheduleHash(c.User, c.Workspace) }

func (s *Server) runtimeOrigin() string {
	if s.MCPPublicURL != "" {
		return strings.TrimRight(s.MCPPublicURL, "/")
	}
	return strings.TrimRight(s.FleetPublicURL, "/")
}
func (s *Server) runtimePageReceipt(c runtimeConnection, p store.RuntimePage) map[string]any {
	out := map[string]any{"status": p.State}
	if p.Version != "" {
		out["version_id"] = p.Version
	}
	if p.State == "published" {
		if c.Auth == "tokenman" {
			out["url"] = s.runtimeOrigin() + runtimeOpen + url.PathEscape(p.Key)
		} else {
			out["url"] = p.URL
		}
	}
	return out
}

func runtimePageResult(p *store.RuntimePage, m map[string]any) {
	p.Version = asString(m["version_id"])
	p.State = "unconfirmed"
	if p.Version == "" || m["partial"] == true {
		return
	}
	if m["held"] == true || m["awaiting_release"] == true {
		p.State = "held"
		return
	}
	status := asString(m["status"])
	switch status {
	case "published":
		link, _ := m["default_link"].(map[string]any)
		visibility := asString(m["visibility"])
		address := asString(m["url"])
		if visibility == "" {
			visibility = asString(link["visibility"])
		}
		if address == "" {
			address = asString(link["url"])
		}
		u, e := runtimeURL(address)
		if visibility != "private" || e != nil || u.Query().Has("k") {
			return
		}
		p.State, p.URL = "published", address
	case "failed", "rejected", "abandoned":
		p.State = "failed"
	default:
		if status != "" {
			p.State = "processing"
		}
	}
}

func (s *Server) runtimeSpace(c runtimeConnection) *scheduleSpace {
	client := s.remoteHTTP("", "", "")
	origin := livePageWebOrigin
	if c.Auth == "tokenman" && len(s.RuntimeSigner) == ed25519.PrivateKeySize {
		origin = s.personalPageOrigin()
	} else if c.Auth == "tokenman" {
		copy := *s.LivePage.client()
		copy.CheckRedirect = noRuntimeRedirect
		client = &copy
		origin = s.LivePage.URL
	}
	return &scheduleSpace{server: &Server{LivePage: &LivePagePartner{URL: origin, HTTP: client}}, token: c.Secret}
}

func (s *Server) runtimeLivePage(ctx context.Context, t store.RunnerTask, c runtimeConnection, name string, args map[string]any, allowed func() bool) (any, error) {
	key, op, e := s.runtimePageIDs(t)
	if e != nil {
		return nil, e
	}
	return s.runtimeReport(ctx, t.Principal, key, op, c, name, args, allowed, nil)
}

func (s *Server) runtimeReport(ctx context.Context, pid, key, op string, c runtimeConnection, name string, args map[string]any, allowed func() bool, previous *string) (any, error) {
	p, e := s.Store.RuntimePage(pid, key)
	if e != nil {
		return nil, errors.New("page record unavailable")
	}
	binding := runtimePageBinding(c)
	if p.Binding != "" && p.Binding != binding {
		return nil, errors.New("the original account is required to access this report")
	}
	if name == "page_status" && p.State != "processing" {
		return s.runtimePageReceipt(c, p), nil
	}
	if name == "read_page" && p.State != "published" {
		return nil, errors.New("this task has no confirmed report")
	}
	if c.Auth == "tokenman" && !s.runtimePartnerReady() {
		return nil, errors.New("LivePage connection unavailable")
	}
	client := s.runtimeSpace(c)
	if _, e = client.rpc(ctx, "initialize", map[string]any{"protocolVersion": "2025-03-26", "capabilities": map[string]any{}, "clientInfo": map[string]string{"name": "tokenman", "version": "1"}}); e != nil {
		return nil, e
	}
	if _, e = client.rpc(ctx, "notifications/initialized", map[string]any{}); e != nil {
		return nil, e
	}
	call := func(tool string, input map[string]any) (map[string]any, error) {
		if !allowed() {
			return nil, errors.New("permission expired")
		}
		input["workspace"] = c.Workspace
		return client.tool(ctx, tool, input)
	}
	switch name {
	case "page_status":
		result, err := call("get_version", map[string]any{"version_id": p.Version})
		if err != nil {
			return nil, err
		}
		if asString(result["version_id"]) != p.Version {
			return nil, errors.New("version mismatch")
		}
		runtimePageResult(&p, result)
	case "read_page":
		result, err := call("read_version", map[string]any{"version_id": p.Version})
		if err != nil {
			return nil, err
		}
		if asString(result["version_id"]) != p.Version {
			return nil, errors.New("version mismatch")
		}
		body := asString(result["body"])
		return map[string]any{"version_id": p.Version, "body": clip(body, 100000), "truncated": len(body) > 100000 || result["truncated"] == true}, nil
	case "save_private_page":
		title, html := strings.TrimSpace(asString(args["title"])), asString(args["html"])
		if title == "" || len([]rune(title)) > 160 || len(html) > 256<<10 || strings.TrimSpace(html) == "" || len(args) != 2 {
			return nil, errors.New("provide a title and HTML")
		}
		if !allowed() {
			return nil, errors.New("permission expired")
		}
		// Reconcile the provider's current *and* latest versions. Someone
		// may have edited or staged this document outside Tokenman. Do
		// this before reserving a write so conflicts leave no stuck lock.
		base := p.Version
		if p.Page != "" && p.State == "published" && p.Operation != op {
			head, err := call("list_versions", map[string]any{"proposal_id": p.Page, "limit": 1})
			versions, _ := head["versions"].([]any)
			if err != nil || head["partial"] == true || head["proposal_id"] != p.Page || base == "" || head["current_version_id"] != base || len(versions) == 0 {
				return nil, errors.New("could not confirm the current LivePage version")
			}
			latest, _ := versions[0].(map[string]any)
			if latest["version_id"] != base || latest["is_current"] != true {
				return nil, errors.New("LivePage has another version. Review it before writing")
			}
		} else {
			base = ""
		}
		if previous == nil {
			previous = &p.Version
		}
		started, err := s.Store.BeginRuntimePage(pid, key, binding, op, previous)
		if err != nil {
			return nil, errors.New("page unavailable")
		}
		if !started {
			receipt, err := s.Store.RuntimePageOperation(pid, key, op)
			if err != nil || receipt.Binding != binding || receipt.Operation != op {
				return nil, errors.New("another page write needs confirmation")
			}
			return s.runtimePageReceipt(c, receipt), nil
		}
		p, err = s.Store.RuntimePage(pid, key)
		if err != nil || p.Operation != op || p.Binding != binding {
			return nil, errors.New("page lock unavailable")
		}
		p.Operation, p.Binding, p.State = op, binding, "writing"
		if p.Page == "" {
			created, err := call("create_proposal", map[string]any{"title": title, "internal": true, "new_page": true, "allow_copy": false})
			if err != nil {
				return nil, err
			}
			link, _ := created["default_link"].(map[string]any)
			p.Page = asString(created["proposal_id"])
			if p.Page == "" || link["visibility"] != "private" || created["partial"] == true {
				return nil, errors.New("private page creation not confirmed")
			}
			if err = s.Store.SaveRuntimePage(pid, p); err != nil {
				return nil, err
			}
		}
		publish := map[string]any{"proposal_id": p.Page, "content": html, "filename": "index.html", "quiet": true, "hold": true}
		if base != "" {
			// Workspaces supporting incremental publishing also enforce the
			// base revision at the provider's point of mutation.
			publish["base_version"] = base
		}
		result, err := call("publish_file", publish)
		if err != nil {
			p.State = "unconfirmed"
			_ = s.Store.SaveRuntimePage(pid, p)
			return nil, err
		}
		runtimePageResult(&p, result)
	default:
		return nil, errors.New("unsupported LivePage action")
	}
	if e = s.Store.SaveRuntimePage(pid, p); e != nil {
		return nil, e
	}
	return s.runtimePageReceipt(c, p), nil
}

var runtimeOpenCode = regexp.MustCompile(`^[a-zA-Z0-9_-]{32}$`)

func (s *Server) runtimeOpenPage(w http.ResponseWriter, r *http.Request, pid string) {
	c, e := s.runtimeLoad(pid)
	if e != nil {
		httpError(w, 404, "not found")
		return
	}
	conn := c.Connections["livepage"]
	key := strings.TrimPrefix(r.URL.Path, runtimeOpen)
	p, e := s.Store.RuntimePage(pid, key)
	if e != nil || p.State != "published" || p.Binding != runtimePageBinding(conn) || conn.Auth != "tokenman" {
		httpError(w, 404, "not found")
		return
	}
	var reply struct{ Code string }
	if e = s.runtimePartner(r.Context(), "open", conn.Secret, map[string]string{"proposal_id": p.Page, "workspace": conn.Workspace}, &reply); e != nil || !runtimeOpenCode.MatchString(reply.Code) {
		httpError(w, 409, "check the LivePage connection in your account")
		return
	}
	w.Header().Set("Referrer-Policy", "no-referrer")
	// Only the service call uses the regional API. The author toolbar and
	// /owner/home need the host-only cookie on LivePage's web origin.
	http.Redirect(w, r, livePageWebOrigin+"/o/"+reply.Code, http.StatusSeeOther)
}

func (s *Server) testRuntimeLivePage(ctx context.Context, c runtimeConnection) (any, error) {
	if c.Auth == "tokenman" && !s.runtimePartnerReady() {
		return nil, errors.New("partner integration unavailable")
	}
	m := s.runtimeSpace(c)
	if _, e := m.rpc(ctx, "initialize", map[string]any{"protocolVersion": "2025-03-26", "capabilities": map[string]any{}, "clientInfo": map[string]string{"name": "tokenman", "version": "1"}}); e != nil {
		return nil, e
	}
	if _, e := m.rpc(ctx, "notifications/initialized", map[string]any{}); e != nil {
		return nil, e
	}
	listed, e := m.rpc(ctx, "tools/list", map[string]any{})
	if e != nil {
		return nil, e
	}
	items, _ := listed["tools"].([]any)
	have := map[string]bool{}
	for _, v := range items {
		m, _ := v.(map[string]any)
		have[asString(m["name"])] = true
	}
	for _, tool := range []string{"create_proposal", "publish_file", "get_version", "read_version", "list_versions"} {
		if !have[tool] {
			return nil, errors.New("LivePage tool unavailable: " + tool)
		}
	}
	return map[string]any{"status": "ok", "workspace": c.SpaceName}, nil
}

func (d *runtimeDocument) livePageProfile(c runtimeConnection) string {
	var names []string
	for _, t := range livePageRuntimeTools() {
		if c.Tools[t.Name] != "" {
			names = append(names, t.Name)
		}
	}
	p := runtimeProfile{Name: "livepage", Agent: "codex", Site: "auto", Engine: "auto", Tools: map[string][]string{"livepage": names}, Pins: map[string]string{"livepage": c.Generation}}
	for _, existing := range d.Profiles {
		if existing.Name == p.Name && existing.Revision > p.Revision {
			p.Revision = existing.Revision
		}
	}
	if p.Revision > 0 && d.Profiles[p.ref()].Pins["livepage"] == c.Generation {
		return p.ref()
	}
	p.Revision++
	d.Profiles[p.ref()] = p
	return p.ref()
}

// A schedule's delivery uses the profile admitted for that occurrence, never
// a replacement account or the legacy trial credential. The runner may
// already have produced the page itself. Settle that receipt first.
func (s *Server) runtimeScheduleDelivery(ctx context.Context, run store.ScheduleRun, ref string) (map[string]any, error) {
	pid := run.Owner
	task, err := s.Store.RunnerTaskByIdem(pid, taskRunnerScheduleIdem+run.ID)
	if err != nil || run.State != "succeeded" || task.Ref() != run.SessionID || task.Runtime != ref {
		return nil, errors.New("original run unavailable")
	}
	task.Turn = 1
	key, op, err := s.runtimePageIDs(task)
	if err != nil || key != run.ScheduleID {
		return nil, errors.New("unrecognized page operation")
	}
	profile, d, err := s.runtimeProfileFor(pid, ref)
	if err != nil || !slices.Contains(profile.Tools["livepage"], "save_private_page") {
		return nil, errors.New("LivePage grant unavailable")
	}
	c, err := s.runtimeRefresh(ctx, pid, d.Connections["livepage"])
	if err != nil {
		return nil, err
	}
	allowed := func() bool {
		row, e := s.Store.Schedule(pid, key)
		if e != nil || row.Spec.Deleted || !row.Spec.Delivery.LivePage || row.Spec.Profile != ref {
			return false
		}
		_, _, e = s.runtimeProfileFor(pid, ref)
		return e == nil && ctx.Err() == nil
	}
	if !allowed() {
		return nil, errors.New("delivery permission changed")
	}
	page, err := s.Store.RuntimePageOperation(pid, key, op)
	if err != nil {
		return nil, err
	}
	if page.Operation != "" && page.Binding != runtimePageBinding(c) {
		return nil, errors.New("target changed")
	}
	name := "save_private_page"
	if page.Operation == op {
		if page.State != "processing" {
			return s.runtimePageReceipt(c, page), nil
		}
		name = "page_status"
	}
	if page.Operation == "" {
		// A later occurrence may have finished before a delayed notice ran.
		runs, err := s.Store.ScheduleRuns(pid, key)
		if err != nil {
			return nil, err
		}
		for _, other := range runs {
			if other.Started > run.Started {
				return map[string]any{"status": "superseded"}, nil
			}
		}
	}
	title := run.SessionTitle()
	if title == "" {
		title = "Scheduled report"
	}
	content := "<!doctype html><html><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><title>" + html.EscapeString(title) + "</title><body style=\"max-width:48rem;margin:auto;padding:24px;font:16px/1.8 system-ui\"><h1>" + html.EscapeString(title) + "</h1><div style=\"white-space:pre-wrap;overflow-wrap:anywhere\">" + html.EscapeString(run.Summary) + "</div></body></html>"
	result, err := s.runtimeReport(ctx, pid, key, op, c, name, map[string]any{"title": title, "html": content}, allowed, nil)
	if err != nil {
		return nil, err
	}
	return result.(map[string]any), nil
}
