package api

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

func TestProfileFromEnv(t *testing.T) {
	for in, want := range map[string]string{"": "", "  ": "", "full": "", "task": ProfileTask, " Task ": ProfileTask} {
		got, err := ProfileFromEnv(func(string) string { return in })
		if err != nil || got != want {
			t.Errorf("CCQUOTA_PROFILE=%q: got %q, %v; want %q", in, got, err, want)
		}
	}
	if _, err := ProfileFromEnv(func(string) string { return "chat" }); err == nil {
		t.Error("CCQUOTA_PROFILE=chat: want a refusal")
	}
}

// Unset, the profile is not in the chain at all and changes no answer.
func TestTaskProfileOffAddsNothing(t *testing.T) {
	s := &Server{LiveStore: NewLive()}
	fullServer(s)
	mux := s.routes()
	if got, ok := s.taskProfileGate(mux).(*routeMux); !ok || got != mux {
		t.Fatal("profile unset: the gate must hand back the mux itself")
	}
	h, _ := podRig(t)
	if !h.srv.sparesOn() || !h.srv.clusterPoolOn() {
		t.Fatal("profile unset: fleet.spares=on must still keep spares")
	}
}

// Every route the profile turns off is one server.go really mounts: a
// renamed route must not slip past the gate unnoticed.
func TestTaskProfileRoutesMounted(t *testing.T) {
	s := &Server{LiveStore: NewLive()}
	fullServer(s)
	mounted := map[string]bool{}
	for _, p := range s.routes().patterns {
		mounted[p] = true
	}
	for _, p := range taskProfileOffExact {
		if !mounted[p] {
			t.Errorf("taskProfileOffExact names %q, which Handler does not mount", p)
		}
	}
	for _, pre := range taskProfileOffPrefix {
		found := false
		for p := range mounted {
			if strings.HasPrefix(p, pre) {
				found = true
			}
		}
		if !found {
			t.Errorf("taskProfileOffPrefix names %q, under which Handler mounts nothing", pre)
		}
	}
}

func TestTaskProfileGate(t *testing.T) {
	s := &Server{Profile: ProfileTask}
	reached := ""
	h := s.taskProfileGate(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		reached = r.URL.Path
		w.WriteHeader(http.StatusTeapot)
	}))
	off := append([]string{}, taskProfileOffExact...)
	off = append(off, "/v1/chat/send", "/v1/chat/", "/v1/term/connect", "/v1/term/home", "/v1/term/client", "/v1/term/client/actions")
	for _, p := range off {
		reached = ""
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, p, nil))
		var body map[string]any
		_ = json.Unmarshal(rec.Body.Bytes(), &body)
		if rec.Code != http.StatusNotFound || body["error"] != "task_profile" || reached != "" {
			t.Errorf("%s under the task profile: %d %v (reached %q), want 404 task_profile", p, rec.Code, body, reached)
		}
	}
	// What a task hub keeps: MCP, OAuth, payments, tasks, schedules, service
	// tenants, a node's own roads (a start's attachments, credentials, the
	// relay credential check) and the status page's relay canary.
	kept := []string{
		"/mcp", OAuthTokenPath, TmPlanPath, FleetTasksPath, FleetTasksPath + "/T1",
		SchedulesPath, NodeSchedulesPath, NodeTasksPath, SvcPrefix + "x", NodeSvcRunsPath + "/r1",
		"/v1/node/attachment/a1", "/v1/node/credentials", RelayCheckPath, ReachCanaryPath,
		"/v1/fleet/settings", "/v1/me", "/healthz", "/version", "/app",
	}
	for _, p := range kept {
		reached = ""
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, p, nil))
		if rec.Code != http.StatusTeapot || reached != p {
			t.Errorf("%s under the task profile: %d, reached %q; want it served", p, rec.Code, reached)
		}
	}
}

// Under the task profile no person pod is kept, provisioned, slept, woken or
// rolled, whatever the settings say.
func TestTaskProfilePodsOff(t *testing.T) {
	h, ops, pods, acts, _ := sleepRig(t, 2)
	setHubSetting(t, h.srv, SparesKey, "on")
	setHubSetting(t, h.srv, UserPodSleepKey, "on")
	setHubSetting(t, h.srv, UserPodSleepIdleKey, "1")
	h.srv.Profile = ProfileTask
	if h.srv.sparesOn() || h.srv.clusterPoolOn() {
		t.Fatal("task profile: spares / the cluster pool must be off")
	}
	if h.srv.replenishSpares(time.Now(), true) {
		t.Fatal("task profile: a spare was asked for")
	}
	now := time.Now()
	for i := 0; i < 3; i++ {
		at := now.Add(time.Duration(i) * time.Hour)
		for _, p := range pods {
			acts[p] = quietAt(at)
		}
		if got := h.srv.PodSleepTick(at); got != nil {
			t.Fatalf("task profile: tick %d put %v to sleep", i, got)
		}
	}
	if ok, err := h.srv.Store.SetPodAsleep(pods[1], now); err != nil || !ok {
		t.Fatal(ok, err)
	}
	if h.srv.wakeUserPod(pods[1], "connect", now) {
		t.Fatal("task profile: a sleeping pod was woken")
	}
	if got := h.srv.PodRollTick(now, true); got != nil {
		t.Fatalf("task profile: rolled %v", got)
	}
	if got := h.srv.PodChannelTick(now); got != nil {
		t.Fatalf("task profile: channel moved %v", got)
	}
	ops.quiet(100 * time.Millisecond)
	if cp := sleepOf(t, h, pods[0]); cp.Sleep == store.PodAsleep {
		t.Fatal("task profile: a quiet pod is asleep")
	}
}

// Through the whole chain: the gate answers before the route's own gate.
func TestTaskProfileThroughHandler(t *testing.T) {
	h := newFleetHarness(t)
	h.srv.Profile = ProfileTask
	for _, p := range []string{PodChannelPath, "/v1/chat/send", "/v1/term/connect"} {
		rec := httptest.NewRecorder()
		h.srv.Handler().ServeHTTP(rec, httptest.NewRequest(http.MethodGet, p, nil))
		if rec.Code != http.StatusNotFound || !strings.Contains(rec.Body.String(), "task_profile") {
			t.Errorf("%s: %d %s, want 404 task_profile", p, rec.Code, rec.Body.String())
		}
	}
	rec := httptest.NewRecorder()
	h.srv.Handler().ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/healthz", nil))
	if rec.Code != http.StatusOK {
		t.Errorf("/healthz under the task profile: %d", rec.Code)
	}
}
