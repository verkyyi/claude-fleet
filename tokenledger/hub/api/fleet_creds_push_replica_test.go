package api

import (
	"context"
	"encoding/json"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"

	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
)

// A credential push with two hub replicas: each holds only its own links, so a
// push made on one is handed to the other (fleet_creds_push.go).

// credsPushBound is how soon a machine linked to either replica hears a push.
const credsPushBound = 2 * time.Second

// credsWithin wants c's next message to be TypeCreds (why) within the bound.
func credsWithin(t *testing.T, c *websocket.Conn, why, what string) {
	t.Helper()
	start := time.Now()
	ctx, cancel := context.WithTimeout(context.Background(), credsPushBound)
	defer cancel()
	var m control.Message
	if err := wsjson.Read(ctx, c, &m); err != nil {
		t.Fatalf("%s: no push within %s: %v", what, credsPushBound, err)
	}
	var cr control.Creds
	_ = json.Unmarshal(m.Payload, &cr)
	if m.Type != control.TypeCreds || cr.Why != why {
		t.Fatalf("%s: got %s %s, want creds (%s)", what, m.Type, m.Payload, why)
	}
	t.Logf("%s: heard in %s", what, time.Since(start).Round(time.Millisecond))
}

// A fleet.cred_route.<machine> write on hub-a reaches the machine linked to
// hub-b (the bug: it waited for a reconnect), and one on hub-b reaches the
// machine on hub-a; each machine hears each push exactly once.
func TestCredsPushTwoReplicas(t *testing.T) {
	single, tok, _ := newVaultHarness(t)
	other := single.enroll(t, "bob-host-b")
	ha, hb := asReplicas(t, single)
	credRouteOn(t)

	onA := teamNode(t, ha, tok, control.CapRead, control.CapCreds)
	onB := teamNode(t, hb, other, control.CapRead, control.CapCreds)
	beat(t, onA, control.Proto, control.Heartbeat{Hostname: "mac-c", OSUser: "alice", Credsep: control.CredsepSeparated})
	beat(t, onB, control.Proto, control.Heartbeat{Hostname: "host-b", OSUser: "bob", Credsep: control.CredsepSeparated})
	links := func(h *harness) (n int) {
		h.srv.nodes.each(func(string, *nodeConn) { n++ })
		return n
	}
	if links(ha) != 1 || links(hb) != 1 {
		t.Fatalf("links: hub-a %d, hub-b %d; want one each", links(ha), links(hb))
	}

	// The operator's write lands on hub-a; host-b is linked to hub-b.
	putSetting(t, ha, CredRoutePrefix+"host-b", CredRouteCentral, http.StatusOK)
	credsWithin(t, onB, "cred route", "host-b on hub-b, write on hub-a")
	credsWithin(t, onA, "cred route", "mac-c on hub-a, write on hub-a")

	// And the other way round.
	putSetting(t, hb, CredRoutePrefix+"mac-c", CredRouteCentral, http.StatusOK)
	credsWithin(t, onA, "cred route", "mac-c on hub-a, write on hub-b")
	credsWithin(t, onB, "cred route", "host-b on hub-b, write on hub-b")

	// Any other push goes the same road (a pool pause, hub_settings.go).
	if code, out := hb.srv.putHubSetting("op", PoolPausedPrefix+"icloud", "on", time.Now()); code != http.StatusOK {
		t.Fatalf("pause: %d %s", code, out)
	}
	credsWithin(t, onA, "pool pause", "mac-c on hub-a, pause on hub-b")
	credsWithin(t, onB, "pool pause", "host-b on hub-b, pause on hub-b")

	// Handed on once, never back: no echo, no second copy.
	silent(t, onA, "one push each on hub-a")
	silent(t, onB, "one push each on hub-b")
	if got := ha.srv.credsFanned.Load() + hb.srv.credsFanned.Load(); got != 3 {
		t.Fatalf("%d pushes handed on; want 3 (one per write)", got)
	}
}

// The hand-off route answers only a replica of this hub.
func TestCredsFanoutNeedsReplicaToken(t *testing.T) {
	single, _, _ := newVaultHarness(t)
	_, hb := asReplicas(t, single)
	req, _ := http.NewRequest(http.MethodPost, hb.http.URL+CredsFanoutPath, strings.NewReader(`{"why":"x"}`))
	req.Header.Set("Authorization", "Bearer "+viewerToken)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("without the replica token: HTTP %d, want 401", resp.StatusCode)
	}
}

// A single hub: the push is what it was — its own links only, nothing handed
// on, no hand-off route mounted.
func TestCredsPushSingleHub(t *testing.T) {
	h, tok, _ := newVaultHarness(t)
	a := teamNode(t, h, tok, control.CapRead, control.CapCreds)
	beat(t, a, control.Proto, control.Heartbeat{Hostname: "mac-c", OSUser: "alice", Credsep: control.CredsepSeparated})
	h.srv.BroadcastCreds("cred route")
	nextCreds(t, a, "cred route", "single hub")
	if n := h.srv.credsFanned.Load(); n != 0 {
		t.Fatalf("a single hub handed %d pushes on", n)
	}
	req, _ := http.NewRequest(http.MethodPost, h.http.URL+CredsFanoutPath, strings.NewReader(`{"why":"x"}`))
	req.Header.Set(replicaTokenHeader, replicaTestToken)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode == http.StatusOK {
		t.Fatal("a single hub mounts the replicas' hand-off route")
	}
	silent(t, a, "nothing more")
}
