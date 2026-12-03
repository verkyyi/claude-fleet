package api

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

func vantagePost(t *testing.T, s *Server, key string, body any) (int, string) {
	t.Helper()
	b, _ := json.Marshal(body)
	r := httptest.NewRequest(http.MethodPost, HealthVantagePath, bytes.NewReader(b))
	if key != "" {
		r.Header.Set("Authorization", "Bearer "+key)
	}
	w := httptest.NewRecorder()
	s.handleHealthVantage(w, r)
	return w.Code, w.Body.String()
}

func TestHealthVantageIngestIncidentAndPublicView(t *testing.T) {
	h, _, _ := rolesHarness(t)
	s := h.srv
	t.Setenv("CCQUOTA_HEALTH_VANTAGES", `{"cn":"g-cn","us":"g-us","xx":"g-xx"}`)
	now := time.Now()
	for id, key := range map[string]string{"g-cn": "tm_cn_key", "g-us": "tm_us_key"} {
		must(t, s.Store.AddAgentGrant(store.AgentGrant{ID: id, Person: "p:probe", Name: "probe", Client: "other", Kind: store.AgentGrantPAT,
			Scopes: []string{"fleet:read"}, CreatedAt: now, ExpiresAt: now.Add(24 * time.Hour)}, HashToken(key)))
	}
	minute := func(back int) int64 { return now.Add(-time.Duration(back) * time.Minute).Unix() }
	ok := []vantageResult{}
	for i := 30; i >= 4; i-- { // 27 good minutes, then three bad ones
		ok = append(ok, vantageResult{At: minute(i), Target: "mcp", OK: true, MS: int64(400 + i)}, vantageResult{At: minute(i), Target: "site", OK: true, MS: 300})
	}
	if code, _ := vantagePost(t, s, "", map[string]any{"vantage": "cn", "results": ok}); code != 401 {
		t.Fatalf("no key: %d", code)
	}
	if code, _ := vantagePost(t, s, "tm_us_key", map[string]any{"vantage": "cn", "results": ok}); code != 403 {
		t.Fatalf("another vantage's key: %d", code)
	}
	// unknown targets and minutes out of range are dropped, not refused
	extra := append(ok, vantageResult{At: minute(1), Target: "secret-host", OK: true}, vantageResult{At: now.Add(-3 * time.Hour).Unix(), Target: "mcp", OK: true})
	code, body := vantagePost(t, s, "tm_cn_key", map[string]any{"vantage": "cn", "results": extra})
	if code != 200 || !strings.Contains(body, `"kept":54`) {
		t.Fatalf("report: %d %s", code, body)
	}
	// a resent minute is kept as first written
	if code, body := vantagePost(t, s, "tm_cn_key", map[string]any{"vantage": "cn", "results": ok[:2]}); code != 200 {
		t.Fatalf("resend: %d %s", code, body)
	}
	bad := []vantageResult{}
	for i := 3; i >= 1; i-- {
		bad = append(bad, vantageResult{At: minute(i), Target: "mcp", OK: false, MS: 8000}, vantageResult{At: minute(i), Target: "site", OK: true, MS: 300})
	}
	if code, body := vantagePost(t, s, "tm_cn_key", map[string]any{"vantage": "cn", "results": bad}); code != 200 {
		t.Fatalf("bad minutes: %d %s", code, body)
	}
	evs, err := s.Store.HealthEvents(now.Add(-time.Hour))
	must(t, err)
	if len(evs) != 1 || evs[0].Component != "vantage-cn" || evs[0].Ended != 0 {
		t.Fatalf("incident: %+v", evs)
	}
	snap, err := s.publicHealthSnapshot(time.Now())
	must(t, err)
	if len(snap.Events) != 1 || snap.Events[0].Component != "vantage-cn" {
		t.Fatalf("public events: %+v", snap.Events)
	}
	if _, leaked := snap.Components["vantage-cn"]; leaked {
		t.Fatal("a vantage is not an entry component")
	}
	if len(snap.Vantages) != 2 {
		t.Fatalf("vantages: %+v", snap.Vantages)
	}
	cn, us := snap.Vantages[0], snap.Vantages[1]
	if cn.ID != "cn" || cn.State != "failed" || us.ID != "us" || us.State != "offline" || len(us.Targets) != 0 {
		t.Fatalf("states: %+v / %+v", cn, us)
	}
	var mcp *vantageTargetView
	for i := range cn.Targets {
		if cn.Targets[i].Target == "mcp" {
			mcp = &cn.Targets[i]
		}
	}
	if mcp == nil || mcp.D24.SuccessRate == nil || *mcp.D24.SuccessRate != 27.0/30 || mcp.D24.P50MS == nil || *mcp.D24.P50MS < 404 || *mcp.D24.P95MS > 430 {
		t.Fatalf("mcp stats: %+v", mcp)
	}
	raw, _ := json.Marshal(snap)
	for _, forbidden := range []string{"secret-host", "g-cn", "p:probe", "dns_ms"} {
		if strings.Contains(string(raw), forbidden) {
			t.Fatalf("public leak %s: %s", forbidden, raw)
		}
	}
	// recovery: one good minute ends the incident; the state follows at once
	if code, _ := vantagePost(t, s, "tm_cn_key", map[string]any{"vantage": "cn", "results": []vantageResult{{At: now.Unix(), Target: "mcp", OK: true, MS: 410}}}); code != 200 {
		t.Fatal("recover")
	}
	evs, _ = s.Store.HealthEvents(now.Add(-time.Hour))
	if evs[0].Ended == 0 {
		t.Fatalf("incident not resolved: %+v", evs)
	}
	snap, _ = s.publicHealthSnapshot(time.Now())
	if snap.Vantages[0].State != "ok" {
		t.Fatalf("state after recovery: %+v", snap.Vantages[0])
	}
}

func TestVantageOfflineIsNotFailed(t *testing.T) {
	now := time.Now()
	old := now.Add(-10 * time.Minute).Truncate(time.Minute).UnixMilli()
	vs := []publicVantage{{ID: "cn", At: old}}
	got := vantageStates(vs, []store.HealthProbe{{Component: "vantage-cn", At: old, State: "failed"}}, now)
	if got[0].State != "offline" {
		t.Fatalf("a silent vantage reads %s", got[0].State)
	}
	if vs[0].State != "" {
		t.Fatal("cached slice mutated")
	}
}

func TestScheduleStatThresholds(t *testing.T) {
	x := scheduleStatOf(store.ScheduleDeliveryHealth{Runs: 19, Succeeded: 19, Notices: 5, NoticesSent: 5})
	if x.SuccessRate != nil || x.NoticeRate != nil {
		t.Fatal("small samples must read as a dash")
	}
	x = scheduleStatOf(store.ScheduleDeliveryHealth{Runs: 40, Succeeded: 30, Notices: 20, NoticesSent: 19})
	if *x.SuccessRate != 0.75 || *x.NoticeRate != 0.95 {
		t.Fatalf("%+v", x)
	}
}

func TestScheduleRoadHealthStuck(t *testing.T) {
	st := tmStore(t)
	now := time.Now()
	h, err := st.ScheduleRoadHealth(now.Add(-24*time.Hour), now, 15*time.Minute, 3*time.Hour)
	must(t, err)
	if h.Stuck != 0 || h.Runs != 0 {
		t.Fatalf("empty: %+v", h)
	}
}
