//go:build runtime_integration

package api

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"os/exec"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// Exercise the production member bundle against the actual person cookie,
// hub router, store and in-memory LivePage application.
func TestRuntimeBrowserContract(t *testing.T) {
	if os.Getenv("TOKENMAN_TEST_BROWSER") != "1" {
		t.Skip("opt-in browser check")
	}
	h, _ := localRuntimeFixture(t)
	runtimeFixtureHost(h.srv, "tools.example.org", &runtimeFixture{})
	setup, e := h.srv.CallSessionTool(agentReq(pAlice, "runtime:manage"), "runtime_connect", map[string]any{"id": "source", "auth": "bearer", "url": "https://tools.example.org/mcp"})
	if e != nil {
		t.Fatal(e)
	}
	ticket := setup.(map[string]string)["ticket"]
	if _, e = h.srv.CallSessionTool(agentReq(pAlice, "runtime:manage"), "runtime_save", map[string]any{"name": "from-mcp", "revision": 0, "tools": map[string][]string{}}); e != nil {
		t.Fatal(e)
	}
	// Exercise the actual aggregate in both time windows. Four people
	// mention finance, so no finance group may be rendered.
	h.srv.Admins = []string{pBob}
	for i := 0; i < 6; i++ {
		title, offset := "新闻周报", -2
		if i < 4 {
			title += " 财经"
		}
		if i == 5 {
			offset = -10
		}
		task, _, e := h.srv.Store.CreateRunnerTask(store.RunnerTask{Principal: fmt.Sprintf("private-fixture-%d", i), Agent: "codex", Title: title, Prompt: "anonymous-test-input", IdemKey: "schedule:fixture"}, time.Now().UTC().AddDate(0, 0, offset))
		if e != nil {
			t.Fatal(e)
		}
		if e = h.srv.Store.RecordRuntimeUse(task.ID, 1, "livepage", i < 5); e != nil {
			t.Fatal(e)
		}
	}
	if st, _ := jsonAsPerson(t, h, http.MethodGet, runtimeStats+"?days=14", pBob, nil); st != 400 {
		t.Fatalf("admin invalid window HTTP %d", st)
	}
	js := exec.Command("node", "../../../extras/web-console/test/runtime-browser.mjs")
	testCookie := personCookie(pAlice, "Fixture")
	b, _ := json.Marshal(map[string]string{"url": h.http.URL, "name": testCookie.Name, "value": testCookie.Value, "ticket": ticket, "key": runtimeFakeKey, "admin": personCookie(pBob, "Reviewer").Value})
	js.Stdin = bytes.NewReader(b)
	out, e := js.CombinedOutput()
	if e != nil {
		t.Fatalf("browser: %v\n%s", e, out)
	}
	t.Logf("%s", out)
	rows, e := h.srv.Store.Schedules(pAlice)
	if e != nil || len(rows) != 1 || rows[0].Spec.Profile != "daily@1" || rows[0].Spec.Enabled || rows[0].Spec.Delivery.WeChat || !rows[0].Spec.Delivery.LivePage {
		t.Fatal("schedule did not retain the chosen version, pause and private delivery")
	}
	tasks, e := h.srv.Store.RunnerTasksOf(pAlice, time.Now().Add(-time.Hour))
	if e != nil || len(tasks) != 1 || tasks[0].Runtime != "daily@1" {
		t.Fatal("run did not use profile")
	}
	if st, _ := jsonAsPerson(t, h, http.MethodGet, runtimeStats, pAlice, nil); st != 403 {
		t.Fatalf("stats view: %d", st)
	}
	listing, e := h.srv.CallSessionTool(agentReq(pAlice, "runtime:use"), "runtime_list", map[string]any{})
	if e != nil || len(listing.(map[string]any)["profiles"].([]map[string]any)) != 4 {
		t.Fatal("MCP cannot see Web profile versions")
	}
	d, e := h.srv.runtimeLoad(pAlice)
	if e != nil || len(d.Connections["source"].Tools) != 1 || d.Connections["source"].Tools["find"] == "" || len(d.Connections["browser"].Tools) != 1 {
		t.Fatal("custom services did not retain their selection")
	}
	if _, e = h.srv.CallSessionTool(agentReq(pAlice, "runtime:manage"), "runtime_save", map[string]any{"name": "connected", "revision": 0, "tools": map[string][]string{"browser": {"find"}}}); e != nil {
		t.Fatal(e)
	}
	runtimeClean(t, listing)
}
