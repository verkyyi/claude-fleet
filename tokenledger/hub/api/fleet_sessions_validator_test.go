package api

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"regexp"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket/wsjson"

	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
)

// The fleet_sessions validator covers what a reader of the list can see, not
// when a node last reported (BREAK-IT hubsess-validator-beats). These tests
// hold both halves: a heartbeat that only says "still here" keeps a long poll
// parked to its deadline, and every change a list draws releases it at once.

type lpAnswer struct {
	status int
	tag    string
	body   map[string]any
	at     time.Time
	err    error
}

// lpAsk is one conditional fleet_sessions read at the viewer's door.
func lpAsk(ctx context.Context, h *harness, query, inm string) lpAnswer {
	req, _ := http.NewRequestWithContext(ctx, http.MethodGet, h.http.URL+"/v1/fleet/fleet_sessions"+query, nil)
	req.Header.Set("Authorization", "Bearer "+viewerToken)
	if inm != "" {
		req.Header.Set("If-None-Match", inm)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return lpAnswer{err: err, at: time.Now()}
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(resp.Body)
	var body map[string]any
	_ = json.Unmarshal(raw, &body)
	return lpAnswer{status: resp.StatusCode, tag: resp.Header.Get("ETag"), body: body, at: time.Now()}
}

// connectBeatingNode is connectFakeNode with a stated cadence: a node that
// says it beats every ms milliseconds reads lost lostAfterBeats beats later.
func connectBeatingNode(t *testing.T, h *harness, label string, ms int) *fakeNode {
	t.Helper()
	c := dialNode(t, h, h.enroll(t, label))
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	m, _ := control.New(control.TypeHello, control.Hello{HeartbeatMS: ms, AgentVersion: "test"})
	if err := wsjson.Write(ctx, c, m); err != nil {
		t.Fatal(err)
	}
	var reply control.Message
	if err := wsjson.Read(ctx, c, &reply); err != nil || reply.Type != control.TypeWelcome {
		t.Fatalf("hello: %v %+v", err, reply)
	}
	return &fakeNode{t: t, conn: c}
}

// beatRecorded sends one heartbeat and waits until the hub recorded it.
func beatRecorded(t *testing.T, h *harness, n *fakeNode, host, user, machine string, fleets ...control.Fleet) {
	t.Helper()
	before := h.srv.sessionsChanged.lastFired()
	n.beat(host, user, machine, fleets...)
	waitFor(t, 3*time.Second, "the heartbeat recorded", func() bool {
		return h.srv.sessionsChanged.lastFired().After(before)
	})
}

func workersJSON(t *testing.T, ws ...map[string]any) []byte {
	t.Helper()
	raw, err := json.Marshal(ws)
	if err != nil {
		t.Fatal(err)
	}
	return raw
}

func boardDigestOf(a lpAnswer) string {
	b, _ := a.body["board"].(map[string]any)
	d, _ := b["digest"].(string)
	return d
}

// A heartbeat that changes only liveness (when the hub heard the node) or a
// load reading (a session's memory) does not move the validator, and a held
// request stays held through it — to its deadline, then the 304.
func TestFleetSessionsValidatorIgnoresLiveness(t *testing.T) {
	// The list's digest takes a last-heard time in boardHeardBucket steps:
	// keep the test's few seconds inside one step.
	if left := boardHeardBucket - time.Now().Unix()%boardHeardBucket; left < 8 {
		time.Sleep(time.Duration(left+1) * time.Second)
	}
	h := newFleetHarness(t)
	a := connectFakeNode(t, h, "mac-d", false)
	fa := fakeFleet(t, machineA, "fleet-a", "o/a", "/srv/a", 1, 2)
	worker := func(rss float64) []byte {
		return workersJSON(t,
			map[string]any{"worker_id": fa.FleetID + "/issue-1", "key": "issue-1", "issue": 1, "state": "working",
				"park": map[string]any{"state": "awake", "why": "busy", "eligible": false, "rss_mb": rss, "saved_mb": rss / 2}},
			map[string]any{"worker_id": fa.FleetID + "/issue-2", "key": "issue-2", "issue": 2, "state": "idle"})
	}
	fa.Workers = worker(410.5)
	beatRecorded(t, h, a, "mac-d", "alice", machineA, fa)
	first := lpAsk(context.Background(), h, "", "")
	if first.status != 200 || first.tag == "" || first.body["count"].(float64) != 2 {
		t.Fatalf("first read: %d ETag=%q %v", first.status, first.tag, first.body["count"])
	}
	// The second beat lands in another second (a row with no birth stamp says
	// when it was last heard, to the second) with another memory reading.
	time.Sleep(1100 * time.Millisecond)
	fa.Workers = worker(733.25)
	beatRecorded(t, h, a, "mac-d", "alice", machineA, fa)
	again := lpAsk(context.Background(), h, "", "")
	if again.tag != first.tag {
		t.Fatalf("a liveness-only heartbeat moved the validator: %q → %q", first.tag, again.tag)
	}
	if d0, d1 := boardDigestOf(first), boardDigestOf(again); d0 == "" || d0 != d1 {
		t.Fatalf("a liveness-only heartbeat moved the session list's digest: %q → %q", d0, d1)
	}
	if got := lpAsk(context.Background(), h, "", first.tag); got.status != 304 {
		t.Fatalf("the validator after a liveness-only heartbeat: %d, want 304", got.status)
	}
	// The reading itself still travels: an unconditional read is never stale.
	sess := again.body["sessions"].([]any)[0].(map[string]any)
	if rss := sess["worker"].(map[string]any)["park"].(map[string]any)["rss_mb"]; rss != 733.25 {
		t.Fatalf("an unconditional read carries rss_mb %v, want the newest 733.25", rss)
	}
	if a0, a1 := first.body["sessions"].([]any)[0].(map[string]any)["observed_at"], sess["observed_at"]; a0 == a1 {
		t.Fatalf("observed_at did not move between the two beats (%v): the test proves nothing", a0)
	}

	// Held through a busy node: a beat every 100 ms, the answer at the deadline.
	done := make(chan lpAnswer, 1)
	t0 := time.Now()
	go func() { done <- lpAsk(context.Background(), h, "?wait=2", first.tag) }()
	for i := 0; i < 12; i++ {
		time.Sleep(100 * time.Millisecond)
		fa.Workers = worker(500 + float64(i))
		a.beat("mac-d", "alice", machineA, fa)
	}
	select {
	case got := <-done:
		t.Fatalf("liveness-only heartbeats released a held request: %d after %v", got.status, got.at.Sub(t0))
	default:
	}
	select {
	case got := <-done:
		if d := got.at.Sub(t0); got.status != 304 || d < 1900*time.Millisecond || d > 3*time.Second {
			t.Fatalf("held request: %d after %v, want 304 at its 2 s deadline", got.status, d)
		}
	case <-time.After(4 * time.Second):
		t.Fatal("held request not answered at its deadline")
	}
}

// Every change a list draws releases a held request at once with a new
// validator: a state, the words a session asks with, its title, a session
// that appears, one that goes, and the machine's 维护中 word.
func TestFleetSessionsValidatorObservableChanges(t *testing.T) {
	old := fleetSessionsRecheck
	fleetSessionsRecheck = 100 * time.Millisecond
	t.Cleanup(func() { fleetSessionsRecheck = old })
	h := newFleetHarness(t)
	a := connectFakeNode(t, h, "mac-d", false)
	fa := fakeFleet(t, machineA, "fleet-a", "o/a", "/srv/a", 1, 2)
	w1 := map[string]any{"worker_id": fa.FleetID + "/issue-1", "key": "issue-1", "issue": 1, "state": "working"}
	w2 := map[string]any{"worker_id": fa.FleetID + "/issue-2", "key": "issue-2", "issue": 2, "state": "idle"}
	w3 := map[string]any{"worker_id": fa.FleetID + "/issue-3", "key": "issue-3", "issue": 3, "state": "working"}
	send := func(ws ...map[string]any) func() {
		return func() {
			fa.Workers, fa.Count = workersJSON(t, ws...), len(ws)
			a.beat("mac-d", "alice", machineA, fa)
		}
	}
	send(w1, w2)()
	waitFor(t, 3*time.Second, "fleet registered", func() bool {
		return getFleet(t, h, "/v1/fleet/fleet_sessions", 200)["count"].(float64) == 2
	})
	with := func(w map[string]any, kv ...any) map[string]any {
		out := map[string]any{}
		for k, v := range w {
			out[k] = v
		}
		for i := 0; i+1 < len(kv); i += 2 {
			out[kv[i].(string)] = kv[i+1]
		}
		return out
	}
	asking := with(w1, "state", "needs", "needs", "perm")
	cases := []struct {
		name   string
		change func()
	}{
		{"state", send(with(w1, "state", "needs"), w2)},
		{"needs word", send(asking, w2)},
		{"asking words", send(with(asking, "status_kind", "permission", "status_msg", "Bash: git push"), w2)},
		{"title", send(with(w1, "title", "fix the long poll"), w2)},
		{"new session", send(w1, w2, w3)},
		{"removed session", send(w1, w3)},
		{"maintenance", func() {
			if _, _, err := h.srv.enterMaintenance("mac-d", "disk swap", "tester", time.Now()); err != nil {
				t.Fatal(err)
			}
		}},
	}
	seen := map[string]string{}
	for _, c := range cases {
		tag := lpAsk(context.Background(), h, "", "").tag
		if at, dup := seen[tag]; dup {
			t.Fatalf("%s: the validator %q is the one before %q — that change did not move it", c.name, tag, at)
		}
		seen[tag] = c.name
		done := make(chan lpAnswer, 1)
		go func() { done <- lpAsk(context.Background(), h, "?wait=10", tag) }()
		time.Sleep(300 * time.Millisecond)
		select {
		case got := <-done:
			t.Fatalf("%s: held request answered %d before the change", c.name, got.status)
		default:
		}
		t0 := time.Now()
		c.change()
		select {
		case got := <-done:
			if got.status != 200 || got.tag == tag {
				t.Fatalf("%s: %d ETag=%q, want 200 with a new validator", c.name, got.status, got.tag)
			}
			if d := got.at.Sub(t0); d > time.Second {
				t.Fatalf("%s: answered %v after the change, want at once", c.name, d)
			}
		case <-time.After(3 * time.Second):
			t.Fatalf("%s: held request not released within 3 s of the change", c.name)
		}
	}
	// 维护中 is on the answer's machine line, where the list reads it.
	nodes := lpAsk(context.Background(), h, "", "").body["nodes"].([]any)
	if av := nodes[0].(map[string]any)["availability"]; av != "maintenance" {
		t.Fatalf("the machine's line reads %v, want maintenance", av)
	}
}

// A machine that goes silent is lost: no heartbeat says so, the held request
// finds out at its recheck and answers with the rows marked lost. While the
// machine beats, the same request stays held.
func TestFleetSessionsValidatorMachineLost(t *testing.T) {
	old := fleetSessionsRecheck
	fleetSessionsRecheck = 100 * time.Millisecond
	t.Cleanup(func() { fleetSessionsRecheck = old })
	h := newFleetHarness(t)
	a := connectBeatingNode(t, h, "mac-d", 200) // lost after 600 ms of silence
	fa := fakeFleet(t, machineA, "fleet-a", "o/a", "/srv/a", 1)
	stop := make(chan struct{})
	beating := make(chan struct{})
	var once sync.Once
	silence := func() { once.Do(func() { close(stop) }); <-beating }
	t.Cleanup(silence)
	go func() {
		defer close(beating)
		for {
			a.beat("mac-d", "alice", machineA, fa)
			select {
			case <-stop:
				return
			case <-time.After(50 * time.Millisecond):
			}
		}
	}()
	waitFor(t, 3*time.Second, "fleet registered", func() bool {
		return getFleet(t, h, "/v1/fleet/fleet_sessions", 200)["count"].(float64) == 1
	})
	tag := lpAsk(context.Background(), h, "", "").tag
	t0 := time.Now()
	if got := lpAsk(context.Background(), h, "?wait=1", tag); got.status != 304 || got.at.Sub(t0) < 900*time.Millisecond {
		t.Fatalf("a beating machine: %d after %v, want the 304 at the 1 s deadline", got.status, got.at.Sub(t0))
	}
	done := make(chan lpAnswer, 1)
	go func() { done <- lpAsk(context.Background(), h, "?wait=10", tag) }()
	time.Sleep(200 * time.Millisecond)
	silence()
	silent := time.Now()
	select {
	case got := <-done:
		if got.status != 200 || got.tag == tag {
			t.Fatalf("after the machine went silent: %d ETag=%q, want 200 with a new validator", got.status, got.tag)
		}
		if d := got.at.Sub(silent); d < 400*time.Millisecond || d > 2*time.Second {
			t.Fatalf("answered %v after the last beat, want when it reads lost (~0.6 s)", d)
		}
		if av := got.body["sessions"].([]any)[0].(map[string]any)["availability"]; av != "lost" {
			t.Fatalf("the row reads %v, want lost", av)
		}
		// Lost and unchanged: the validator stands (a lost machine's last-heard
		// time is covered, and it does not move).
		if again := lpAsk(context.Background(), h, "", got.tag); again.status != 304 {
			t.Fatalf("a lost machine's validator: %d, want 304", again.status)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("held request not released when the machine went lost")
	}
}

// A held request is one slot: the asker hanging up frees it, and past
// fleetSessionsMaxHeld the hub answers the 304 at once instead of holding —
// what an older hub does, so the asker falls back to its own cadence.
func TestFleetSessionsHeldSlots(t *testing.T) {
	h := newFleetHarness(t)
	a := connectFakeNode(t, h, "mac-d", false)
	fa := fakeFleet(t, machineA, "fleet-a", "o/a", "/srv/a", 1)
	beatRecorded(t, h, a, "mac-d", "alice", machineA, fa)
	tag := lpAsk(context.Background(), h, "", "").tag
	if n := h.srv.sessionsHeld.Load(); n != 0 {
		t.Fatalf("%d requests held before any asked", n)
	}

	ctx, hangUp := context.WithCancel(context.Background())
	gone := make(chan lpAnswer, 1)
	go func() { gone <- lpAsk(ctx, h, "?wait=20", tag) }()
	waitFor(t, 3*time.Second, "the request held", func() bool { return h.srv.sessionsHeld.Load() == 1 })
	hangUp()
	if got := <-gone; got.err == nil {
		t.Fatalf("a hung-up request was answered %d", got.status)
	}
	waitFor(t, 3*time.Second, "the slot freed on hang-up", func() bool { return h.srv.sessionsHeld.Load() == 0 })

	old := fleetSessionsMaxHeld
	fleetSessionsMaxHeld = 1
	t.Cleanup(func() { fleetSessionsMaxHeld = old })
	ctx1, release := context.WithCancel(context.Background())
	defer release()
	first := make(chan lpAnswer, 1)
	go func() { first <- lpAsk(ctx1, h, "?wait=20", tag) }()
	waitFor(t, 3*time.Second, "the first request held", func() bool { return h.srv.sessionsHeld.Load() == 1 })
	t0 := time.Now()
	if got := lpAsk(context.Background(), h, "?wait=20", tag); got.status != 304 || got.at.Sub(t0) > 500*time.Millisecond {
		t.Fatalf("past the cap: %d after %v, want an immediate 304", got.status, got.at.Sub(t0))
	}
	select {
	case got := <-first:
		t.Fatalf("the held request was answered %d when another was turned away", got.status)
	default:
	}
	if n := h.srv.sessionsHeld.Load(); n != 1 {
		t.Fatalf("%d held after one was turned away, want 1", n)
	}
	release()
	waitFor(t, 3*time.Second, "the slot freed", func() bool { return h.srv.sessionsHeld.Load() == 0 })
	// A deadline frees it too.
	if got := lpAsk(context.Background(), h, "?wait=1", tag); got.status != 304 {
		t.Fatalf("held to its deadline: %d, want 304", got.status)
	}
	if n := h.srv.sessionsHeld.Load(); n != 0 {
		t.Fatalf("%d held after a deadline, want 0", n)
	}
}

// A node that still holds a validator of the old form (<newest heartbeat
// ms>-<rows>-<lost>…) is answered once in full, then holds like any other.
func TestFleetSessionsOldValidator(t *testing.T) {
	h := newFleetHarness(t)
	a := connectFakeNode(t, h, "mac-d", false)
	fa := fakeFleet(t, machineA, "fleet-a", "o/a", "/srv/a", 1, 2)
	beatRecorded(t, h, a, "mac-d", "alice", machineA, fa)
	for _, oldTag := range []string{`"1795977277297-2-0"`, `"1795977277297-2-0-141953-be80501ed10c6-10-24-m1"`} {
		t0 := time.Now()
		got := lpAsk(context.Background(), h, "?wait=5", oldTag)
		if got.status != 200 || got.at.Sub(t0) > 500*time.Millisecond {
			t.Fatalf("old validator %s: %d after %v, want an immediate 200", oldTag, got.status, got.at.Sub(t0))
		}
		if regexp.MustCompile(`^"\d{13}-`).MatchString(got.tag) || !strings.HasPrefix(got.tag, `"`) || strings.ContainsAny(got.tag, " \t") {
			t.Fatalf("the new validator %q still leads with a heartbeat's milliseconds (or is not one quoted word)", got.tag)
		}
		t0 = time.Now()
		if held := lpAsk(context.Background(), h, "?wait=1", got.tag); held.status != 304 || held.at.Sub(t0) < 900*time.Millisecond {
			t.Fatalf("the validator it was handed: %d after %v, want held 1 s then 304", held.status, held.at.Sub(t0))
		}
	}
}

// The digest, field by field: what a list draws is in it, when a heard
// machine last reported and a session's memory reading are not.
func TestFleetSessionsDigest(t *testing.T) {
	at := time.Date(2026, 11, 29, 10, 0, 0, 0, time.UTC)
	id := "f/issue-1"
	one := 1
	base := func() ([]FleetSession, []FleetNode, []string) {
		return []FleetSession{{WorkerID: &id, MachineName: "mac-d", OSUser: "alice", FleetID: "f", FleetName: "fleet-a",
				Availability: "online", ObservedAt: at, AgeSec: 1.5, TokensToday: 10,
				Worker: map[string]any{"key": "issue-1", "state": "working", "title": "t",
					"park": map[string]any{"state": "awake", "why": "busy", "rss_mb": 400.0, "saved_mb": 10.0}}}},
			[]FleetNode{{MachineName: "mac-d", Availability: "online", Sessions: &one, ObservedAt: at, AgeSec: 1.5}},
			[]string{"mac-d"}
	}
	s0, n0, m0 := base()
	want := fleetSessionsDigest(s0, n0, m0)
	same := map[string]func(s []FleetSession, n []FleetNode){
		"a heard session's observed_at": func(s []FleetSession, n []FleetNode) { s[0].ObservedAt = at.Add(7 * time.Second) },
		"a session's age_sec":           func(s []FleetSession, n []FleetNode) { s[0].AgeSec = 99 },
		"a heard machine's observed_at": func(s []FleetSession, n []FleetNode) { n[0].ObservedAt = at.Add(7 * time.Second) },
		"a machine's age_sec":           func(s []FleetSession, n []FleetNode) { n[0].AgeSec = 99 },
		"park.rss_mb":                   func(s []FleetSession, n []FleetNode) { s[0].Worker["park"].(map[string]any)["rss_mb"] = 900.0 },
		"park.saved_mb":                 func(s []FleetSession, n []FleetNode) { s[0].Worker["park"].(map[string]any)["saved_mb"] = 1.0 },
	}
	for name, f := range same {
		s, n, m := base()
		f(s, n)
		if got := fleetSessionsDigest(s, n, m); got != want {
			t.Errorf("%s moved the digest", name)
		}
	}
	zero, other := 0, "f/issue-9"
	differ := map[string]func(s []FleetSession, n []FleetNode){
		"state":                 func(s []FleetSession, n []FleetNode) { s[0].Worker["state"] = "needs" },
		"needs":                 func(s []FleetSession, n []FleetNode) { s[0].Worker["needs"] = "ask" },
		"title":                 func(s []FleetSession, n []FleetNode) { s[0].Worker["title"] = "u" },
		"activity_at":           func(s []FleetSession, n []FleetNode) { s[0].Worker["activity_at"] = 1795977277.0 },
		"park.why":              func(s []FleetSession, n []FleetNode) { s[0].Worker["park"].(map[string]any)["why"] = "idle-delay" },
		"worker_id":             func(s []FleetSession, n []FleetNode) { s[0].WorkerID = &other },
		"machine":               func(s []FleetSession, n []FleetNode) { s[0].MachineName = "mac-c" },
		"login":                 func(s []FleetSession, n []FleetNode) { s[0].OSUser = "bob" },
		"fleet":                 func(s []FleetSession, n []FleetNode) { s[0].FleetName = "fleet-b" },
		"session availability":  func(s []FleetSession, n []FleetNode) { s[0].Availability = "maintenance" },
		"disabled":              func(s []FleetSession, n []FleetNode) { s[0].Disabled = "已停用（管理员限制）：x" },
		"tokens":                func(s []FleetSession, n []FleetNode) { s[0].TokensToday = 11 },
		"machine availability":  func(s []FleetSession, n []FleetNode) { n[0].Availability = "lost" },
		"machine session count": func(s []FleetSession, n []FleetNode) { n[0].Sessions = &zero },
		"machine count unknown": func(s []FleetSession, n []FleetNode) {
			n[0].Sessions, n[0].SessionsUnknown = nil, []string{"alice/fleet-a"}
		},
	}
	seen := map[string]string{want: "the base"}
	for name, f := range differ {
		s, n, m := base()
		f(s, n)
		got := fleetSessionsDigest(s, n, m)
		if got == want {
			t.Errorf("%s did not move the digest", name)
		}
		seen[got] = name
	}
	s, n, _ := base()
	if got := fleetSessionsDigest(s, n, []string{"mac-c", "mac-d"}); got == want {
		t.Error("the machine list did not move the digest")
	}
	if got := fleetSessionsDigest(append(s, s[0]), n, m0); got == want {
		t.Error("a second row did not move the digest")
	}
	// The digest must not have edited what it was handed.
	if rss := s0[0].Worker["park"].(map[string]any)["rss_mb"]; rss != 400.0 || s0[0].ObservedAt != at {
		t.Fatalf("fleetSessionsDigest changed its input: rss_mb=%v observed_at=%v", rss, s0[0].ObservedAt)
	}
	// a lost row whose last-heard time differs is a different answer
	sl, nl, ml := base()
	sl[0].Availability = "lost"
	l0 := fleetSessionsDigest(sl, nl, ml)
	sl[0].ObservedAt = at.Add(time.Hour)
	if fleetSessionsDigest(sl, nl, ml) == l0 {
		t.Error("a lost row's last-heard time is not in the digest")
	}
}

// The session list's digest takes a row's last-heard time in steps: two beats
// apart is the same digest, a birth stamp a second apart is not.
func TestBoardDigestBucketsAHeardTime(t *testing.T) {
	at := int64(1795977000) // on a boardHeardBucket boundary
	if at%boardHeardBucket != 0 {
		t.Fatalf("%d is not on a %d s boundary", at, boardHeardBucket)
	}
	digest := func(at int64, heard bool) string {
		return finishBoard([]BoardRow{{ID: "a", Group: "work", Tag: "working", At: at, atHeard: heard}}).Digest
	}
	if digest(at+5, true) != digest(at+65, true) {
		t.Error("a last-heard time moved the digest inside one step")
	}
	if digest(at+5, true) == digest(at+5+boardHeardBucket, true) {
		t.Error("a last-heard time a step later did not move the digest")
	}
	if digest(at+5, false) == digest(at+6, false) {
		t.Error("a birth stamp a second later did not move the digest")
	}
	if b := finishBoard([]BoardRow{{ID: "a", Group: "work", Tag: "working", At: at + 5, atHeard: true}}); b.Rows[0].At != at+5 {
		t.Errorf("the row's own At = %d, want the exact %d", b.Rows[0].At, at+5)
	}
}
