package api

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"errors"
	"html"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/schedule"
)

func runtimeRig(t *testing.T) (*harness, string) {
	t.Helper()
	h, tok := runnerRig(t)
	sl, err := credvault.NewSealer(bytes.Repeat([]byte{8}, 32))
	if err != nil {
		t.Fatal(err)
	}
	h.srv.Vault = &credvault.Vault{Store: h.srv.Store, Sealer: sl}
	runnerSet(t, h, TaskRunnerKey, "all")
	h.srv.FleetPublicURL = "https://test.example.org"
	h.srv.MCPPublicURL = h.srv.FleetPublicURL
	return h, tok
}

type runtimeRT func(*http.Request) (*http.Response, error)

func (f runtimeRT) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func runtimeBrowser(t *testing.T, s *Server, pid, path string, body any, status int) (*httptest.ResponseRecorder, map[string]any) {
	t.Helper()
	method := "GET"
	if body != nil {
		method = "POST"
	}
	data, _ := json.Marshal(body)
	req := httptest.NewRequest(method, s.FleetPublicURL+path, bytes.NewReader(data))
	req.Header.Set("Origin", s.FleetPublicURL)
	req.Header.Set("Content-Type", "application/json")
	req = req.WithContext(context.WithValue(withViewer(req.Context(), pid), principalKey{}, pid))
	w := httptest.NewRecorder()
	s.handleRuntime(w, req)
	if w.Code != status {
		t.Fatalf("runtime HTTP %s: status %d, want %d: %.180s", method, w.Code, status, w.Body.String())
	}
	var out map[string]any
	if status == 200 {
		if err := json.Unmarshal(w.Body.Bytes(), &out); err != nil {
			t.Error(err)
		}
	}
	return w, out
}

func runtimeAction(t *testing.T, h *harness, person string, body map[string]any) map[string]any {
	t.Helper()
	_, res := runtimeBrowser(t, h.srv, person, runtimePath, body, 200)
	return res
}

// Optional contract test. Start the in-memory LivePage test fixture and set
// TOKENMAN_TEST_LIVEPAGE to its loopback URL. No real account or key is used.
func localRuntimeFixture(t *testing.T) (*harness, string) {
	t.Helper()
	raw := os.Getenv("TOKENMAN_TEST_LIVEPAGE")
	if raw == "" {
		t.Skip("requires loopback LivePage fixture")
	}
	if !regexp.MustCompile("^http://127[.]0[.]0[.]1:[0-9]+$").MatchString(raw) {
		t.Fatal("loopback fixture required")
	}
	h, tok := runtimeRig(t)
	s := h.srv
	s.LivePage = &LivePagePartner{URL: raw, Key: "tokenman-test-only"}
	if testSeed := os.Getenv("TOKENMAN_TEST_SIGNED_SEED"); testSeed != "" {
		seed, err := base64.StdEncoding.DecodeString(testSeed)
		if err != nil || len(seed) != ed25519.SeedSize {
			t.Fatal("invalid in-memory test seed")
		}
		s.RuntimeSigner = ed25519.NewKeyFromSeed(seed)
	}
	u, _ := url.Parse(raw)
	s.runtimeTransport = runtimeRT(func(r *http.Request) (*http.Response, error) {
		if r.URL.Host != "getlivepage.com" && r.URL.Host != signedPartnerHost {
			return nil, errors.New("unrecognized test host")
		}
		rq := r.Clone(r.Context())
		rq.URL.Scheme, rq.URL.Host, rq.Host = u.Scheme, u.Host, r.URL.Host
		return http.DefaultTransport.RoundTrip(rq)
	})
	return h, tok
}

func TestRuntimeLocalLivePage(t *testing.T) {
	h, _ := localRuntimeFixture(t)
	s := h.srv
	ctx := context.Background()
	runtimeBrowser(t, s, pAlice, runtimePath, map[string]any{"action": "runtime_signup", "consent": false}, 400)
	signup := runtimeAction(t, h, pAlice, map[string]any{"action": "runtime_signup", "consent": true})
	if signup["profile"] != "livepage@1" {
		t.Fatal("no default profile")
	}
	runtimeAction(t, h, pAlice, map[string]any{"action": "runtime_test", "id": "livepage"})
	_, d, e := s.runtimeProfileFor(pAlice, "livepage@1")
	if e != nil {
		t.Fatal(e)
	}
	c := d.Connections["livepage"]
	if c.Secret == "" || c.Auth != "tokenman" || c.User == "" || c.Workspace == "" {
		t.Fatal("incomplete connection")
	}
	task := store.RunnerTask{Principal: pAlice, ID: 7, Turn: 1}
	write := func(value string) map[string]any {
		t.Helper()
		out, e := s.runtimeLivePage(ctx, task, c, "save_private_page", map[string]any{"title": "Daily note", "html": "<h1>" + html.EscapeString(value) + "</h1>"}, func() bool { return true })
		if e != nil {
			t.Fatal(e)
		}
		receipt := out.(map[string]any)
		if receipt["status"] != "published" || receipt["url"] != s.FleetPublicURL+runtimeOpen+"rt7" || receipt["version_id"] == "" {
			t.Fatalf("unconfirmed receipt: %v", receipt["status"])
		}
		return receipt
	}
	a := write("day one")
	b := write("same operation")
	if b["version_id"] != a["version_id"] {
		t.Fatal("duplicate write")
	}
	p1, _ := s.Store.RuntimePage(pAlice, "rt7")
	task.Turn++
	b = write("day two")
	p2, _ := s.Store.RuntimePage(pAlice, "rt7")
	if p1.Page == "" || p2.Page != p1.Page || a["version_id"] == b["version_id"] {
		t.Fatal("page identity changed or update missed")
	}
	v, e := s.runtimeLivePage(ctx, task, c, "read_page", nil, func() bool { return true })
	if e != nil || !strings.Contains(asString(v.(map[string]any)["body"]), "day two") {
		t.Fatalf("read back: %v", e)
	}
	// An edit made in LivePage itself must not be overwritten by a
	// later follow-up running with the previous Tokenman receipt.
	client := s.runtimeSpace(c)
	if _, err := client.rpc(ctx, "initialize", map[string]any{"protocolVersion": "2025-03-26", "capabilities": map[string]any{}, "clientInfo": map[string]string{"name": "fixture", "version": "1"}}); err != nil {
		t.Fatal(err)
	}
	if _, err := client.rpc(ctx, "notifications/initialized", map[string]any{}); err != nil {
		t.Fatal(err)
	}
	other, err := client.tool(ctx, "publish_file", map[string]any{"workspace": c.Workspace, "proposal_id": p2.Page, "content": "<h1>Edited in LivePage</h1>", "filename": "index.html", "quiet": true, "hold": true})
	if err != nil || other["status"] != "published" || other["version_id"] == p2.Version {
		t.Fatal("external write failed")
	}
	task.Turn++
	if _, err = s.runtimeLivePage(ctx, task, c, "save_private_page", map[string]any{"title": "New", "html": "<h1>Stale write</h1>"}, func() bool { return true }); err == nil {
		t.Fatal("overwrote a newer LivePage edit")
	}
	if after, err := s.Store.RuntimePage(pAlice, "rt7"); err != nil || after.Version != p2.Version || after.State != "published" {
		t.Fatal("conflict damaged original receipt")
	}
	runtimeBrowser(t, s, pBob, runtimeOpen+"rt7", nil, 404)
	w, _ := runtimeBrowser(t, s, pAlice, runtimeOpen+"rt7", nil, 303)
	if !strings.HasPrefix(w.Header().Get("Location"), s.personalPageOrigin()+"/o/") {
		t.Fatal("missing private jump")
	}
	dis := runtimeAction(t, h, pAlice, map[string]any{"action": "runtime_disconnect", "id": "livepage"})
	if dis["remote_revoked"] != true {
		t.Fatal("revocation did not reach LivePage")
	}
	runtimeBrowser(t, s, pAlice, runtimeOpen+"rt7", nil, 404)
	if _, e = s.testRuntimeLivePage(ctx, c); e == nil {
		t.Fatal("old credential still active")
	}
	runtimeAction(t, h, pAlice, map[string]any{"action": "runtime_signup", "consent": true})
	if _, _, err := s.runtimeProfileFor(pAlice, "livepage@1"); err == nil {
		t.Error("reconnected grant restored old profile")
	}
	d, _ = s.runtimeLoad(pAlice)
	if d.Connections["livepage"].Workspace != c.Workspace {
		t.Error("lost personal workspace")
	}
	runtimeBrowser(t, s, pAlice, runtimeOpen+"rt7", nil, 303)
	t.Log("fresh identity, private create, dedup, read, update, owner jump, remote revoke and reconnect passed")
}

func TestRuntimeLocalOAuth(t *testing.T) {
	h, _ := localRuntimeFixture(t)
	s := h.srv
	ctx := context.Background()
	res, e := s.CallSessionTool(agentReq(pAlice, "runtime:manage"), "runtime_connect", map[string]any{"id": "livepage", "preset": "livepage", "auth": "oauth"})
	if e != nil {
		t.Fatal(e)
	}
	ticket := res.(map[string]string)["ticket"]
	input := map[string]any{"action": "runtime_test", "ticket": ticket, "authorize": true}
	runtimeBrowser(t, s, pBob, runtimePath, input, 400)
	begin := runtimeAction(t, h, pAlice, input)
	u, e := url.Parse(asString(begin["authorize"]))
	if e != nil || u.Host != "getlivepage.com" {
		t.Fatal("bad grant URL")
	}
	form := u.Query()
	form.Set("decision", "allow")
	var response struct{ Redirect string }
	if e = runtimeJSON(ctx, s.remoteHTTP("", "", ""), "POST", "https://getlivepage.com/oauth/authorize", "application/x-www-form-urlencoded", strings.NewReader(form.Encode()), nil, &response); e != nil {
		t.Fatalf("consent: %v", e)
	}
	cb, e := url.Parse(response.Redirect)
	if e != nil || cb.Path != runtimeCallback || cb.Query().Get("code") == "" {
		t.Fatal("no authorization code")
	}
	runtimeBrowser(t, s, pBob, cb.RequestURI(), nil, 400)
	w, _ := runtimeBrowser(t, s, pAlice, cb.RequestURI(), nil, 303)
	if !strings.HasSuffix(w.Header().Get("Location"), "#runtime="+ticket) {
		t.Fatal("lost approval ticket")
	}
	runtimeBrowser(t, s, pAlice, cb.RequestURI(), nil, 400)
	review := runtimeAction(t, h, pAlice, map[string]any{"action": "runtime_test", "ticket": ticket})
	if review["status"] != "review" || asString(review["workspace"]) == "" || asString(review["workspace_id"]) == "" {
		t.Fatal("missing workspace selection")
	}
	runtimeAction(t, h, pAlice, map[string]any{"action": "runtime_confirm", "ticket": ticket, "tools": map[string]string{"save_private_page": "save-private-v1", "page_status": "status-v1"}})
	_, d, e := s.runtimeProfileFor(pAlice, "livepage@1")
	if e != nil {
		t.Fatal(e)
	}
	c := d.Connections["livepage"]
	if c.Auth != "oauth" || c.OAuth == nil || c.OAuth.Refresh == "" || c.User == "" || c.Workspace == "" {
		t.Fatal("missing grant or identity")
	}
	c.Expires = time.Now().Add(-time.Minute)
	d.Connections["livepage"] = c
	if e = s.runtimeSave(pAlice, d); e != nil {
		t.Fatal(e)
	}
	results := make(chan runtimeConnection, 4)
	for i := 0; i < cap(results); i++ {
		go func() {
			r, err := s.runtimeRefresh(ctx, pAlice, c)
			if err != nil {
				t.Errorf("refresh: %v", err)
			}
			results <- r
		}()
	}
	refreshed := <-results
	for i := 1; i < cap(results); i++ {
		if other := <-results; other.Secret != refreshed.Secret {
			t.Fatal("parallel calls rotated the token twice")
		}
	}
	if refreshed.Workspace != c.Workspace || refreshed.Secret == c.Secret {
		t.Fatal("did not renew the same workspace")
	}
	runtimeAction(t, h, pAlice, map[string]any{"action": "runtime_test", "id": "livepage"})
	out, e := s.runtimeLivePage(ctx, store.RunnerTask{Principal: pAlice, ID: 31, Turn: 1}, refreshed, "save_private_page", map[string]any{"title": "Existing account", "html": "<h1>Existing account</h1>"}, func() bool { return true })
	if e != nil || out.(map[string]any)["status"] != "published" {
		t.Fatalf("existing workspace: %v", e)
	}
	t.Log("existing account OAuth, PKCE, state replay, owner check, workspace pin, refresh and private write passed")
}

func runtimeClaim(t *testing.T, h *harness, tok string) map[string]any {
	t.Helper()
	if tasks := runnerClaim(t, h, tok, "legacy", 1); len(tasks) > 0 {
		t.Fatal("legacy runner claimed a profile task")
	}
	st, out := svcDo(t, h, http.MethodPost, TaskRunnerPath+"claim", tok, map[string]any{"runner": "cloud", "runtime_v1": true, "max": 1})
	tasks, _ := out["tasks"].([]any)
	if st != 200 || len(tasks) != 1 {
		t.Fatalf("claim status %d, tasks %d", st, len(tasks))
	}
	task := tasks[0].(map[string]any)
	if task["profile"] == nil || asString(task["tool_lease"]) == "" {
		t.Fatal("unversioned claim")
	}
	return task
}
func runtimeBridge(t *testing.T, h *harness, tok string, task, args map[string]any, want int) map[string]any {
	t.Helper()
	in := map[string]any{"runner": "cloud", "lease": task["tool_lease"], "turn": task["turn"], "attempt": task["attempt"]}
	for k, v := range args {
		in[k] = v
	}
	status, reply := svcDo(t, h, http.MethodPost, TaskRunnerPath+asString(task["id"])+"/mcp", tok, in)
	if status != want {
		t.Fatalf("bridge %v: HTTP %d, want %d (%v)", in["action"], status, want, reply["error"])
	}
	return reply
}
func runtimeFinish(t *testing.T, h *harness, tok string, task map[string]any, summary string) {
	t.Helper()
	status, reply := svcDo(t, h, http.MethodPost, TaskRunnerPath+asString(task["id"])+"/result", tok, map[string]any{"runner": "cloud", "ok": true, "final": summary, "turn": task["turn"], "attempt": task["attempt"]})
	if status != 200 {
		t.Fatalf("result: HTTP %d (%v)", status, reply["error"])
	}
}
func runtimeSchedule(t *testing.T, h *harness, ref string, now time.Time, page bool) store.Schedule {
	t.Helper()
	request := map[string]any{"name": "Daily notes", "prompt": "summarize the news", "at": runnerScheduleAt(now, 2*time.Minute), "idempotency_key": runnerKey("scheduled"), "profile": ref, "delivery": map[string]any{"livepage": page}}
	if _, err := h.srv.CallSessionTool(agentReq(pAlice, "worker:start"), "schedule_create", request); err == nil {
		t.Fatal("profile without grant")
	}
	if _, err := h.srv.CallSessionTool(agentReq(pAlice, "worker:start", "runtime:use"), "schedule_create", request); err != nil {
		t.Fatal(err)
	}
	schedules, err := h.srv.Store.Schedules(pAlice)
	if err != nil || len(schedules) != 1 || schedules[0].Spec.Profile != ref || schedules[0].Endpoint != taskRunnerEndpoint {
		t.Fatalf("scheduled definition: %v", err)
	}
	return schedules[0]
}
func TestRuntimeLocalScheduledDelivery(t *testing.T) {
	h, tok := localRuntimeFixture(t)
	s := h.srv
	now := time.Now().Truncate(time.Minute)
	runtimeAction(t, h, pAlice, map[string]any{"action": "runtime_signup", "consent": true})
	row := runtimeSchedule(t, h, "livepage@1", now, true)
	var first store.RuntimePage
	for i := 0; i < 2; i++ {
		tick := now.AddDate(0, 0, i)
		s.taskRunnerSchedules(tick)
		s.taskRunnerSchedules(tick)
		task := runtimeClaim(t, h, tok)
		if task["profile"] != "livepage@1" {
			t.Fatal("wrong profile")
		}
		reply := runtimeBridge(t, h, tok, task, map[string]any{"action": "list"}, 200)
		if len(reply["tools"].([]any)) != 3 {
			t.Fatal("unexpected tools")
		}
		if i == 0 {
			args := map[string]any{"action": "call", "connection": "livepage", "name": "save_private_page", "arguments": map[string]any{"title": "Report", "html": "<h1>Agent report</h1>"}}
			result := runtimeBridge(t, h, tok, task, args, 200)["result"].(map[string]any)
			if result["status"] != "published" {
				t.Fatal("private page not published")
			}
			first, _ = s.Store.RuntimePage(pAlice, row.Spec.ID)
		}
		runtimeFinish(t, h, tok, task, "<summary> & conclusion")
		runtimeBridge(t, h, tok, task, map[string]any{"action": "list"}, 409)
		s.taskRunnerSchedules(tick.Add(time.Minute))
		runs := runnerScheduleRuns(t, h, row.Spec.ID)
		if len(runs) != i+1 || runs[0].State != "succeeded" {
			t.Fatalf("run %d not settled", i+1)
		}
		run := runs[0]
		notice, err := s.Store.Notice("np-schedule-" + run.ID)
		if err != nil || notice == nil {
			t.Fatal("missing notice")
		}
		for j := 0; j < 2; j++ {
			s.schedulePageDelivery(context.Background(), *notice, tick)
		}
		updated, _ := s.Store.ScheduleRun(pAlice, run.ID)
		var info map[string]any
		if json.Unmarshal(updated.Delivery, &info) != nil || info["livepage"] != "sent" || info["profile"] != "livepage@1" || info["url"] != s.FleetPublicURL+runtimeOpen+row.Spec.ID {
			t.Fatalf("delivery %d: %s", i+1, updated.Delivery)
		}
		current, _ := s.Store.RuntimePage(pAlice, row.Spec.ID)
		if current.Page != first.Page || current.Version == "" || current.Version != info["version_id"] || (current.Version == first.Version) != (i == 0) {
			t.Fatal("published an extra page, or lost a version")
		}
	}
	out, e := s.runtimeScheduleDelivery(context.Background(), runnerScheduleRuns(t, h, row.Spec.ID)[1], "livepage@1")
	if e != nil || out["version_id"] != first.Version {
		t.Fatalf("late notice overwrote a page: %v", e)
	}
	t.Log("two occurrences, one report, one version per slot, agent write reused and delayed notice deduplicated")
}

// Opt-in checks use public documentation and anonymous discovery only. A
// provider's metadata is not evidence of successful third-party account use.
func TestRuntimePublicPresets(t *testing.T) {
	if os.Getenv("TOKENMAN_TEST_PUBLIC_MCP") != "1" {
		t.Skip("opt-in public discovery")
	}
	s := &Server{}
	for _, p := range runtimePresets {
		for _, auth := range p.Auth {
			if auth != "none" && auth != "oauth" && len(p.Auth) > 1 {
				continue
			}
			t.Run(p.ID, func(t *testing.T) {
				t.Parallel()
				ctx, cancel := context.WithTimeout(context.Background(), 55*time.Second)
				defer cancel()
				c, e := runtimeTarget(p.ID, p.ID, "", auth)
				if e != nil {
					t.Fatal(e)
				}
				if _, registered := runtimeProviderFor(p.ID); registered || (auth != "none" && auth != "oauth") {
					// No operator key or member token in the public test.
					// Verify that the documented endpoint answers, without
					// creating a provider app or involving a real account.
					body := strings.NewReader(`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"tokenman","version":"1"}}}`)
					req, err := http.NewRequestWithContext(ctx, "POST", c.URL, body)
					if err != nil {
						t.Fatal(err)
					}
					req.Header.Set("Content-Type", "application/json")
					req.Header.Set("Accept", "application/json, text/event-stream")
					reply, err := s.remoteHTTP(c.URL, "", "").Do(req)
					if err != nil {
						t.Fatal(err)
					}
					reply.Body.Close()
					if reply.StatusCode != 401 && reply.StatusCode != 403 && reply.StatusCode != 200 {
						t.Fatalf("unexpected public status %d", reply.StatusCode)
					}
					t.Logf("%s: %s required, anonymous initialize returned HTTP %d", p.ID, auth, reply.StatusCode)
					return
				}
				if auth == "oauth" {
					if _, _, err := s.runtimeMetadata(ctx, c); err != nil {
						t.Fatal(err)
					}
					t.Logf("%s: OAuth metadata, public registration and S256 advertised", p.ID)
					return
				}
				tools, err := s.runtimeDiscover(ctx, c)
				if err != nil {
					t.Fatal(err)
				}
				var names []string
				for _, v := range tools {
					names = append(names, v.Name)
				}
				t.Logf("%s: tools/list %v", p.ID, names)
			})
		}
	}
}

func runtimePublicProfile(t *testing.T, h *harness, engine string) string {
	t.Helper()
	s := h.srv
	s.runtimeTransport = nil
	runtimeAction(t, h, pAlice, map[string]any{"action": "runtime_signup", "consent": true})
	review := runtimeAction(t, h, pAlice, map[string]any{"action": "runtime_connect", "id": "ms-learn", "preset": "ms-learn", "auth": "none"})
	const tool = "microsoft_docs_search"
	var chosen string
	for _, raw := range review["catalog"].([]any) {
		v := raw.(map[string]any)
		if v["name"] == tool {
			chosen = asString(v["digest"])
		}
	}
	if chosen == "" {
		t.Fatal("docs search not found")
	}
	runtimeAction(t, h, pAlice, map[string]any{"action": "runtime_confirm", "ticket": review["ticket"], "tools": map[string]string{tool: chosen}})
	runtimeAction(t, h, pAlice, map[string]any{"action": "runtime_save", "name": "docs", "engine": engine, "instructions": "Report the public documentation only.", "tools": map[string][]string{"ms-learn": {tool}, "livepage": {"save_private_page", "read_page"}}})
	return tool
}

func TestRuntimePublicReadToLocalLivePage(t *testing.T) {
	if os.Getenv("TOKENMAN_TEST_PUBLIC_MCP") != "1" {
		t.Skip("opt-in public read")
	}
	h, tok := localRuntimeFixture(t)
	s := h.srv
	// Use the same public service as the scheduled test, this time with
	// a user-supplied URL and no preset, configured entirely through MCP.
	s.runtimeTransport = nil
	runtimeAction(t, h, pAlice, map[string]any{"action": "runtime_signup", "consent": true})
	const tool = "microsoft_docs_search"
	const id = "my-docs"
	manage := func(name string, args map[string]any) map[string]any {
		t.Helper()
		v, err := s.CallSessionTool(agentReq(pAlice, "runtime:manage"), name, args)
		if err != nil {
			t.Fatal(err)
		}
		return v.(map[string]any)
	}
	v := manage("runtime_connect", map[string]any{"id": id, "url": "https://learn.microsoft.com/api/mcp", "auth": "none"})
	chosen := map[string]string{}
	for _, entry := range v["catalog"].([]runtimeTool) {
		if entry.Name == tool {
			chosen[tool] = entry.Digest
		}
	}
	manage("runtime_confirm", map[string]any{"ticket": v["ticket"], "tools": chosen})
	created := manage("runtime_save", map[string]any{"name": "custom", "revision": 0, "tools": map[string][]string{id: {tool}, "livepage": {"save_private_page", "read_page"}}})
	runtimeAction(t, h, pAlice, map[string]any{"action": "runtime_run", "idempotency_key": runnerKey("public"), "text": "Find Microsoft Learn documentation on Azure Functions", "profile": created["profile"]})
	task := runtimeClaim(t, h, tok)
	list := runtimeBridge(t, h, tok, task, map[string]any{"action": "list"}, 200)
	if len(list["tools"].([]any)) != 3 {
		t.Fatal("approval mismatch")
	}
	data := runtimeBridge(t, h, tok, task, map[string]any{"action": "call", "connection": id, "name": tool, "arguments": map[string]any{"query": "What is Azure Functions?"}}, 200)
	raw, _ := json.Marshal(data["result"])
	if !strings.Contains(strings.ToLower(string(raw)), "azure") || !bytes.Contains(raw, []byte("learn.microsoft.com")) {
		t.Fatal("no public data")
	}
	page := runtimeBridge(t, h, tok, task, map[string]any{"action": "call", "connection": "livepage", "name": "save_private_page", "arguments": map[string]any{"title": "Public documentation", "html": "<h1>Microsoft Learn</h1><pre>" + html.EscapeString(string(raw)) + "</pre>"}}, 200)
	if page["result"].(map[string]any)["status"] != "published" {
		t.Fatal("page not ready")
	}
	read := runtimeBridge(t, h, tok, task, map[string]any{"action": "call", "connection": "livepage", "name": "read_page", "arguments": map[string]any{}}, 200)
	if !strings.Contains(asString(read["result"].(map[string]any)["body"]), "learn.microsoft.com") {
		t.Fatal("page missing source")
	}
	runtimeFinish(t, h, tok, task, "finished")
	t.Logf("MCP custom URL and tool selection, Web dispatch, Microsoft Learn %d bytes, private page read-back passed", len(raw))
}

func TestRuntimeLocalLegacySchedule(t *testing.T) {
	local, _ := localRuntimeFixture(t)
	h, _, _ := livePageHarness(t)
	s := h.srv
	s.LivePage = local.srv.LivePage
	now := time.Now()
	row, e := s.Store.SaveSchedule(pAlice, "create", "create", store.Schedule{Endpoint: "node", Spec: schedule.Spec{ID: "schedule-page", Revision: 1, Name: "Private test", Prompt: "summarize", At: "07:00", Timezone: "Asia/Shanghai", Enabled: true, Delivery: schedule.Delivery{LivePage: true}}}, 0, now)
	if e != nil {
		t.Fatal(e)
	}
	if e = s.Store.ScheduleSynced(row, "synced", "", "{}"); e != nil {
		t.Fatal(e)
	}
	var previous string
	for _, slot := range []string{"first", "second"} {
		run, e := s.Store.AdmitSchedule(pAlice, "node", row.Spec.ID, slot, 1, 1, false, now)
		if e != nil {
			t.Fatal(e)
		}
		run, e = s.Store.FinishSchedule(pAlice, "node", run.ID, "succeeded", "offline sample "+slot, "", "fid", now)
		if e != nil {
			t.Fatal(e)
		}
		n := store.Notice{ID: "page-notice-" + slot, Kind: "schedule_page", Owner: pAlice, Refs: []string{run.ID}}
		if e = s.Store.EnqueueNotice(n, now); e != nil {
			t.Fatal(e)
		}
		s.schedulePageDelivery(context.Background(), n, now)
		s.schedulePageDelivery(context.Background(), n, now)
		run, _ = s.Store.ScheduleRun(pAlice, run.ID)
		var delivery map[string]any
		_ = json.Unmarshal(run.Delivery, &delivery)
		page, _, _ := s.Store.SchedulePage(pAlice, row.Spec.ID)
		if delivery["livepage"] != "sent" || page == "" || (previous != "" && page != previous) {
			t.Fatalf("legacy %s: %v", slot, delivery["livepage"])
		}
		previous = page
		now = now.Add(24 * time.Hour)
	}
	c, _ := s.Store.PartnerCred(pAlice, store.PartnerSchedulePage)
	if !c.Live(now) {
		t.Error("missing schedule key")
	}
	if old, _ := s.Store.PartnerCred(pAlice, store.PartnerLivePage); old != nil {
		t.Error("overwrote trial")
	}
	s.revokeScheduleKey(pAlice, "disabled", now)
	c, _ = s.Store.PartnerCred(pAlice, store.PartnerSchedulePage)
	if c.Live(now) || !c.RemoteDone {
		t.Error("revoke incomplete")
	}
}

func TestRuntimeLocalDirectAcrossLogins(t *testing.T) {
	h, _ := localRuntimeFixture(t)
	s := h.srv
	runnerSet(t, h, TaskRunnerKey, "off")
	identities := map[string]bool{}
	for _, pid := range []string{pAlice, "wechat:sample", "email:sample"} {
		if s.taskRunnerFor(pid) {
			t.Fatal("test requires a non-runner account")
		}
		runtimeAction(t, h, pid, map[string]any{"action": "runtime_signup", "consent": true})
		v := runtimeAction(t, h, pid, map[string]any{"action": "runtime_signup", "consent": true})
		if v["profile"] != "livepage@1" {
			t.Fatal("duplicate default profile")
		}
		d, e := s.runtimeLoad(pid)
		if e != nil || identities[d.Subject] || len(d.Subject) != 64 || strings.Contains(d.Subject, pid) {
			t.Fatal("unbound or reused identity")
		}
		identities[d.Subject] = true
		runnerSet(t, h, runtimeSignupKey, "off", runtimeRemoteKey, "off", runtimeCloudKey, "off")
		args := map[string]any{"profile": "livepage@1", "html": "<h1>First</h1>", "title": "Direct", "idempotency_key": "create-test"}
		if _, e := s.CallSessionTool(agentReq(pid, "worker:start"), "livepage_save", args); e == nil {
			t.Fatal("legacy permission wrote a page")
		}
		caller := agentReq(pid, "runtime:use")
		call := func(action string, params map[string]any) map[string]any {
			t.Helper()
			v, e := s.CallSessionTool(caller, action, params)
			if e != nil {
				t.Fatal(e)
			}
			runtimeClean(t, v, d.Connections["livepage"].Secret)
			return v.(map[string]any)
		}
		page := call("livepage_save", args)
		if page["status"] != "published" || page["url"] == nil || page["version_id"] == nil || page["page_ref"] == nil {
			t.Fatal("no private receipt")
		}
		if call("livepage_save", args)["version_id"] != page["version_id"] {
			t.Fatal("saved twice")
		}
		recent := runtimeAction(t, h, pid, map[string]any{"action": "runtime_list"})["recent"].([]any)
		if len(recent) != 1 || recent[0].(map[string]any)["url"] != page["url"] {
			t.Fatal("missing private history")
		}
		query := map[string]any{"profile": "livepage@1", "page_ref": page["page_ref"]}
		if call("livepage_status", query)["version_id"] != page["version_id"] {
			t.Fatal("lost version")
		}
		args["page_ref"] = page["page_ref"]
		args["idempotency_key"] = "update-test"
		if _, e = s.CallSessionTool(caller, "livepage_save", args); e == nil {
			t.Fatal("unconditional overwrite")
		}
		args["expected_version"], args["html"] = page["version_id"], "<p>Second</p>"
		updated := call("livepage_save", args)
		if updated["url"] != page["url"] || updated["version_id"] == page["version_id"] {
			t.Fatal("update receipt")
		}
		if call("livepage_save", args)["version_id"] != updated["version_id"] {
			t.Fatal("duplicate update")
		}
		args["idempotency_key"] = "stale-test"
		if _, e = s.CallSessionTool(caller, "livepage_save", args); e == nil {
			t.Fatal("accepted stale version")
		}
		read := call("livepage_read", query)
		if !strings.Contains(asString(read["body"]), "Second") || read["version_id"] != updated["version_id"] {
			t.Fatal("incorrect page")
		}
		if _, e = s.CallSessionTool(agentReq(pBob, "runtime:use"), "livepage_read", query); e == nil {
			t.Fatal("different owner")
		}
		query["page_ref"] = "rt7"
		if _, e = s.CallSessionTool(caller, "livepage_read", query); e == nil {
			t.Fatal("accessed a task page")
		}
		runnerSet(t, h, runtimeSignupKey, "on", runtimeRemoteKey, "on", runtimeCloudKey, "on")
		s.eraseLivePage(pid, time.Now())
		if _, e = s.testRuntimeLivePage(context.Background(), d.Connections["livepage"]); e == nil {
			t.Fatal("erased account retained access")
		}
	}
}
