package api

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/schedule"
)

type scheduleListBody struct {
	Schedules []json.RawMessage `json:"schedules"`
	Limits    map[string]int    `json:"limits"`
	Used      map[string]int    `json:"used"`
	Others    *[]scheduleOther  `json:"others"`
}

// Task PVG9: one owner's limits raised by the hub's config, everyone else on
// the documented defaults; the list shows what is enforced, and a login sees
// in full what its owner's other logins hold, and may edit it.
func TestScheduleLimitsOverridePerOwner(t *testing.T) {
	h, token, _ := newVaultHarness(t)
	ep, err := h.srv.Store.EndpointByTokenHash(HashToken(token))
	if err != nil {
		t.Fatal(err)
	}
	h.srv.ScheduleLimits = store.ScheduleOverrides{pAlice: {Tasks: 12, DailySlots: 72, DailyStarts: 31, Concurrent: 3}}
	now := time.Now()
	spec := func(id, at, cron string) schedule.Spec {
		return schedule.Spec{ID: id, Revision: 1, Name: id, Prompt: "secret prompt", At: at, Cron: cron, Timezone: "Asia/Shanghai", Enabled: true}
	}
	here, err := h.srv.Store.SaveScheduleWithin(h.srv.scheduleLimitsFor(pAlice), pAlice, "here", "here", store.Schedule{Endpoint: ep.ID, Hostname: "mac-c", Login: "alice", Spec: spec("schedule-here", "", "7 * * * *")}, 0, now)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = h.srv.Store.SaveScheduleWithin(h.srv.scheduleLimitsFor(pAlice), pAlice, "there", "there", store.Schedule{Endpoint: "ep-other", Hostname: "mac-z", Login: "alice2", Spec: spec("schedule-there", "08:00", "")}, 0, now); err != nil {
		t.Fatal(err)
	}
	if _, err = h.srv.Store.SaveSchedule("bob", "bob", "bob", store.Schedule{Endpoint: "ep-bob", Spec: spec("schedule-bob", "", "9 * * * *")}, 0, now); err != nil {
		t.Fatal(err)
	}

	node := func(method, path, body string) *httptest.ResponseRecorder {
		r := httptest.NewRequest(method, path, bytes.NewBufferString(body))
		r.Header.Set("Authorization", "Bearer "+token)
		w := httptest.NewRecorder()
		h.srv.handleNodeSchedules(w, r)
		return w
	}
	web := func(owner, method, body string) *httptest.ResponseRecorder {
		r := httptest.NewRequest(method, SchedulesPath, bytes.NewBufferString(body))
		w := httptest.NewRecorder()
		h.srv.scheduleRequest(w, r, owner, nil)
		return w
	}
	decode := func(w *httptest.ResponseRecorder) scheduleListBody {
		t.Helper()
		if w.Code != 200 {
			t.Fatal(w.Code, w.Body.String())
		}
		var b scheduleListBody
		if err := json.Unmarshal(w.Body.Bytes(), &b); err != nil {
			t.Fatal(err)
		}
		return b
	}

	// The node's list: the override, this login's one schedule, and the other
	// login's as a full row beside the flat fields an older reader knows.
	w := node("GET", NodeSchedulesPath, "")
	b := decode(w)
	if fmt.Sprint(b.Limits) != fmt.Sprint(map[string]int{"tasks": 12, "daily_slots": 72, "daily_starts": 31, "concurrent": 3, "run_minutes": 240, "idle_minutes": 20}) {
		t.Fatal("limits", b.Limits)
	}
	if len(b.Schedules) != 1 || b.Others == nil || len(*b.Others) != 1 {
		t.Fatal("split", w.Body.String())
	}
	o := (*b.Others)[0]
	if o.ID != "schedule-there" || o.Name != "schedule-there" || o.Login != "alice2" || o.Hostname != "mac-z" || o.At != "08:00" ||
		o.Timezone != "Asia/Shanghai" || !o.Enabled || o.Slots != 1 || o.Spec.Prompt != "secret prompt" || o.Spec.Revision != 1 || o.Online {
		t.Fatalf("other: %+v", o)
	}
	if b.Used["tasks"] != 2 || b.Used["daily_slots"] != 25 {
		t.Fatal("used", b.Used)
	}
	if bytes.Contains(w.Body.Bytes(), []byte("schedule-bob")) || bytes.Count(w.Body.Bytes(), []byte("secret prompt")) != 2 {
		t.Fatal("leak", w.Body.String())
	}
	// Another owner's schedule is not there to edit from here.
	if w := node("POST", NodeSchedulesPath, `{"action":"pause","id":"schedule-bob","revision":1,"idempotency_key":"pause-bob"}`); w.Code != 404 {
		t.Fatal("edited another owner's schedule", w.Code, w.Body.String())
	}

	// The web list: everything, no "others"; bob on the defaults.
	if b := decode(web(pAlice, "GET", "")); len(b.Schedules) != 2 || b.Others != nil || b.Limits["daily_slots"] != 72 {
		t.Fatalf("web: %+v", b)
	}
	if b := decode(web("bob", "GET", "")); fmt.Sprint(b.Limits) != fmt.Sprint(map[string]int{"tasks": 10, "daily_slots": 24, "daily_starts": 30, "concurrent": 1, "run_minutes": 240, "idle_minutes": 20}) {
		t.Fatal("default owner", b.Limits)
	}

	// Create: bob's hourly task already holds 24 slots; alice's 25 of 72.
	create := `{"action":"create","idempotency_key":"%s","name":"Hourly","prompt":"p","cron":"17 * * * *"}`
	if w := web("bob", "POST", fmt.Sprintf(create, "bob-2")); w.Code != 429 {
		t.Fatal("default owner past 24 slots", w.Code, w.Body.String())
	}
	if w := web(pAlice, "POST", fmt.Sprintf(create, "alice-2")); w.Code != 200 {
		t.Fatal("override slots", w.Code, w.Body.String())
	}

	// Admit: 30 starts used today, the 31st is the override's.
	_ = h.srv.Store.ScheduleSynced(here, "synced", "", "{}")
	for i := 0; i < 30; i++ {
		slot := fmt.Sprintf("manual-%d", i)
		_ = h.srv.Store.ScheduleManual(pAlice, here.Spec.ID, slot, now)
		run, err := h.srv.Store.AdmitScheduleWithin(h.srv.scheduleLimitsFor(pAlice), pAlice, ep.ID, here.Spec.ID, slot, 1, 1, true, now)
		if err != nil {
			t.Fatal(i, err)
		}
		if _, err = h.srv.Store.FinishSchedule(pAlice, ep.ID, run.ID, "succeeded", "done", "", "fid", now); err != nil {
			t.Fatal(err)
		}
	}
	conn := &nodeConn{canSchedule: true, canScheduleAgent: true}
	h.srv.nodes.put(ep.ID, conn)
	defer h.srv.nodes.drop(ep.ID, conn)
	admit := func(slot string) *httptest.ResponseRecorder {
		_ = h.srv.Store.ScheduleManual(pAlice, here.Spec.ID, slot, now)
		return node("POST", NodeSchedulesPath+"/admit", fmt.Sprintf(`{"id":"%s","revision":1,"slot":"%s","attempt":1,"manual":true}`, here.Spec.ID, slot))
	}
	w31 := admit("manual-31")
	if w31.Code != 200 {
		t.Fatal("31st start under the override", w31.Code, w31.Body.String())
	}
	// Issue #5800: the admission tells the runner how long the run may go on.
	var adm struct {
		RunLimits map[string]int `json:"run_limits"`
	}
	if err := json.Unmarshal(w31.Body.Bytes(), &adm); err != nil || fmt.Sprint(adm.RunLimits) != fmt.Sprint(map[string]int{"base_minutes": 60, "run_minutes": 240, "idle_minutes": 20}) {
		t.Fatal("run limits", w31.Body.String(), err)
	}
	run, _ := h.srv.Store.ScheduleRun(pAlice, here.Spec.ID+"-manual-31-1")
	// a run on the person's own machine that ends with the closing block: the
	// block is taken off its result, its line and verdict kept on the run
	fin, _ := json.Marshal(map[string]string{"run_id": run.ID, "state": "succeeded", "session_id": "fid",
		"summary": "新招呼 6 人\n\n[[TOKENMAN]]\n摘要: 新招呼 6 人，1 人已发两问\n变化: 无\n记住:\nr195\n[[/TOKENMAN]]"})
	if w := node("POST", NodeSchedulesPath+"/finish", string(fin)); w.Code != 200 {
		t.Fatal("finish", w.Code, w.Body.String())
	}
	done, _ := h.srv.Store.ScheduleRun(pAlice, run.ID)
	var kept struct {
		Brief   string    `json:"brief"`
		Changed *bool     `json:"changed"`
		State   taskState `json:"state"`
	}
	_ = json.Unmarshal(done.Delivery, &kept)
	if done.Summary != "新招呼 6 人" || kept.Brief != "新招呼 6 人，1 人已发两问" || kept.Changed == nil || *kept.Changed || kept.State.Memory != "r195" {
		t.Fatalf("own-machine finish: summary %q delivery %s", done.Summary, done.Delivery)
	}
	if w := admit("manual-32"); w.Code != 429 {
		t.Fatal("32nd start", w.Code, w.Body.String())
	}
}
