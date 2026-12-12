package api

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
)

// credRouteOn / credRouteOff set the hub's switch for one test.
func credRouteOn(t *testing.T) { credRouteSet(t, true) }

func credRouteOff(t *testing.T) { credRouteSet(t, false) }

func credRouteSet(t *testing.T, on bool) {
	t.Helper()
	was := credRouteNodeReads
	credRouteNodeReads = on
	t.Cleanup(func() { credRouteNodeReads = was })
}

// Every machine runs a release whose proxy reads cred_route (M2): central is
// settable out of the box.
func TestCredRouteSettableByDefault(t *testing.T) {
	if !credRouteNodeReads {
		t.Fatal("credRouteNodeReads is off: fleet.cred_route.<machine>=central is refused")
	}
	h, _, _ := newVaultHarness(t)
	putSetting(t, h, CredRoutePrefix+"mac-c", CredRouteCentral, http.StatusOK)
}

// nodeSelfRaw is /v1/node/self's body for tok's node.
func nodeSelfRaw(t *testing.T, h *harness, tok string) []byte {
	t.Helper()
	req, _ := http.NewRequest(http.MethodGet, h.http.URL+"/v1/node/self", nil)
	req.Header.Set("Authorization", "Bearer "+tok)
	res, err := h.http.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	b, _ := io.ReadAll(res.Body)
	if res.StatusCode != http.StatusOK {
		t.Fatalf("/v1/node/self = %d %s", res.StatusCode, b)
	}
	return b
}

// No fleet.cred_route key: the lease, /v1/node/self and the settings answer
// say nothing of a route — byte for byte as before.
func TestCredRouteOffAddsNothing(t *testing.T) {
	h, tok, _ := newVaultHarness(t)
	putCred(t, h, credvault.Claude, "main", credvault.Secret{RefreshToken: "rt"})
	putCred(t, h, credvault.GitHub, "alice", credvault.Secret{Token: "ghp_x", User: "alice"})
	code, body := rawLease(t, h, tok)
	if code != http.StatusOK || bytes.Contains(body, []byte("route")) {
		t.Fatalf("lease: %d %s", code, body)
	}
	var got NodeCredentialsResponse
	_ = json.Unmarshal(body, &got)
	if len(got.Credentials) != 2 {
		t.Fatalf("lease = %+v", got)
	}
	if b := nodeSelfRaw(t, h, tok); bytes.Contains(b, []byte("cred_route")) {
		t.Fatalf("/v1/node/self names a route: %s", b)
	}
	if s, _ := h.srv.Store.FleetSettings(); func() bool {
		for k := range s {
			if strings.HasPrefix(k, CredRoutePrefix) {
				return true
			}
		}
		return false
	}() {
		t.Fatalf("a route key appeared: %v", s)
	}
}

// fleet.cred_route.<machine>=central: the machine keeps its trust, its lease
// is the person's GitHub row alone (the Claude / Codex copies drop out of the
// answer, so the node prunes them), nothing but GitHub is audited as issued,
// /v1/node/self says cred_route=central; "" puts the lease back.
func TestCredRouteCentralLeasesGitHubOnly(t *testing.T) {
	h, tok, _ := newVaultHarness(t)
	putCred(t, h, credvault.Claude, "main", credvault.Secret{RefreshToken: "rt"})
	putCred(t, h, credvault.Codex, "main", credvault.Secret{RefreshToken: "rt-c", AccountID: "acct-1"})
	putCred(t, h, credvault.GitHub, "alice", credvault.Secret{Token: "ghp_x", User: "alice"})
	if code, got, _ := lease(t, h, tok); code != http.StatusOK || len(got.Credentials) != 3 {
		t.Fatalf("before: %d %+v", code, got)
	}

	credRouteOn(t)
	putSetting(t, h, CredRoutePrefix+"mac-c", "bogus", http.StatusBadRequest)
	putSetting(t, h, CredRoutePrefix+"Mac-C", "Central", http.StatusOK)
	if s, _ := h.srv.Store.FleetSettings(); s[CredRoutePrefix+"mac-c"] != CredRouteCentral {
		t.Fatalf("the key is stored lower-case: %v", s)
	}
	auditBefore, err := h.srv.Store.CredAuditLog(pAlice, 1000)
	if err != nil {
		t.Fatal(err)
	}
	code, got, refusal := lease(t, h, tok)
	if code != http.StatusOK || len(got.Credentials) != 1 || got.Credentials[0].Provider != credvault.GitHub ||
		got.Credentials[0].Access == nil {
		t.Fatalf("central: %d %+v %v", code, got, refusal)
	}
	rows, err := h.srv.Store.CredAuditLog(pAlice, 1000)
	if err != nil {
		t.Fatal(err)
	}
	gh := 0
	for _, a := range rows[:len(rows)-len(auditBefore)] { // newest first
		if a.Action == store.CredIssue && a.Provider != credvault.GitHub {
			t.Fatalf("a central-route lease issued %s/%s", a.Provider, a.Account)
		}
		if a.Action == store.CredIssue && a.Provider == credvault.GitHub {
			gh++
		}
	}
	if gh != 1 {
		t.Fatalf("the central-route lease's audit: %d github issue rows, want 1", gh)
	}
	var self NodeView
	if err := json.Unmarshal(nodeSelfRaw(t, h, tok), &self); err != nil {
		t.Fatal(err)
	}
	if self.CredRoute != CredRouteCentral || self.Trust != TrustTrusted {
		t.Fatalf("/v1/node/self: route=%q trust=%q", self.CredRoute, self.Trust)
	}

	putSetting(t, h, CredRoutePrefix+"mac-c", "", http.StatusOK)
	if code, got, _ := lease(t, h, tok); code != http.StatusOK || len(got.Credentials) != 3 {
		t.Fatalf("after the key went: %d %+v", code, got)
	}
	if b := nodeSelfRaw(t, h, tok); bytes.Contains(b, []byte("cred_route")) {
		t.Fatalf("/v1/node/self still names a route: %s", b)
	}
}

// The route matches like trust's names (sameName: the first label, either
// side) — a key written with the full host name matches the short one and the
// other way round — on the enrolled machine or the reported host, either one
// enough.
func TestCredRouteOf(t *testing.T) {
	s := map[string]string{CredRoutePrefix + "mac-c": CredRouteCentral, CredRoutePrefix + "mac-d": "junk",
		CredRoutePrefix + "mac-e.example.net": CredRouteCentral}
	for _, tc := range []struct {
		names []string
		want  string
	}{
		{[]string{"mac-c"}, CredRouteCentral},
		{[]string{"mac-c.local"}, CredRouteCentral},
		{[]string{"MAC-C"}, CredRouteCentral},
		{[]string{"other", "mac-c"}, CredRouteCentral},
		{[]string{"mac-e"}, CredRouteCentral},             // the key names the full name, the node the short one
		{[]string{"mac-e.local"}, CredRouteCentral},       // another domain, the same machine
		{[]string{"mac-e.example.net"}, CredRouteCentral}, // the whole name
		{[]string{"mac-d"}, ""},
		{[]string{"mac-cc"}, ""},
		{[]string{"mac"}, ""},
		{[]string{""}, ""},
	} {
		if got := credRouteOf(s, tc.names...); got != tc.want {
			t.Errorf("credRouteOf(%v) = %q, want %q", tc.names, got, tc.want)
		}
	}
}

// With the switch off (a release without M2 brought back), central is refused
// — the machine would lose its subscription copies while its sessions still
// go direct — and nothing is stored; "" is always accepted.
func TestCredRouteRefusedUntilNodesRead(t *testing.T) {
	credRouteOff(t)
	h, tok, _ := newVaultHarness(t)
	out := putSetting(t, h, CredRoutePrefix+"mac-c", CredRouteCentral, http.StatusConflict)
	if !strings.Contains(strings.ToLower(routeJSON(out)), "m2") {
		t.Fatalf("the refusal does not say why: %v", out)
	}
	if s, _ := h.srv.Store.FleetSettings(); s[CredRoutePrefix+"mac-c"] != "" {
		t.Fatalf("a refused route was stored: %v", s)
	}
	putSetting(t, h, CredRoutePrefix+"mac-c", "", http.StatusOK)
	if b := nodeSelfRaw(t, h, tok); bytes.Contains(b, []byte("cred_route")) {
		t.Fatalf("/v1/node/self names a route: %s", b)
	}
}

func routeJSON(v any) string { b, _ := json.Marshal(v); return string(b) }

// The route is the WHOLE machine: every login on mac-c (alice and bob) is
// leased GitHub only; carol on mac-d, on the same hub, keeps every row — her
// lease, her /v1/node/self byte for byte what they were.
func TestCredRouteWholeMachineOthersUntouched(t *testing.T) {
	h, alice, bob := policyRig(t)
	putCred(t, h, credvault.GitHub, "alice", credvault.Secret{Token: "ghp_x", User: "alice"})
	p, err := h.srv.Store.AdoptPrincipal(pCarol, "carol", "Carol", time.Now())
	if err != nil {
		t.Fatal(err)
	}
	if err := h.srv.Store.AdoptAccount(p, "mac-d", time.Now()); err != nil {
		t.Fatal(err)
	}
	carol := enrollAs(t, h, "carol-mac-d", "mac-d", "carol")
	if err := h.srv.Store.SetFleetSetting(NodeTrustPrefix+"mac-d", TrustTrusted, time.Now()); err != nil {
		t.Fatal(err)
	}
	carolBefore, _, _ := leased(t, h, carol)
	carolSelf := nodeSelfRaw(t, h, carol)
	if len(carolBefore) == 0 {
		t.Fatal("carol leases nothing before the route: the fixture is wrong")
	}

	credRouteOn(t)
	putSetting(t, h, CredRoutePrefix+"mac-c", CredRouteCentral, http.StatusOK)
	if got, wd, _ := leased(t, h, alice); !eq(got, "github/alice") || len(wd) != 0 {
		t.Fatalf("alice on mac-c: %v withdrawn %v", got, wd)
	}
	if got, wd, _ := leased(t, h, bob); len(got) != 0 || len(wd) != 0 {
		t.Fatalf("bob on mac-c (no GitHub of his own): %v withdrawn %v", got, wd)
	}
	for _, tk := range []string{alice, bob} {
		var self NodeView
		_ = json.Unmarshal(nodeSelfRaw(t, h, tk), &self)
		if self.CredRoute != CredRouteCentral {
			t.Fatalf("a mac-c login's /v1/node/self: %+v", self)
		}
	}
	if got, _, _ := leased(t, h, carol); !eq(got, carolBefore...) {
		t.Fatalf("carol on mac-d: %v, before %v", got, carolBefore)
	}
	if b := nodeSelfRaw(t, h, carol); !bytes.Equal(dropTimes(b), dropTimes(carolSelf)) {
		t.Fatalf("carol's /v1/node/self moved:\n%s\n%s", carolSelf, b)
	}
}

// dropTimes drops the clock-driven fields of a /v1/node/self answer.
func dropTimes(b []byte) []byte {
	var m map[string]any
	if json.Unmarshal(b, &m) != nil {
		return b
	}
	delete(m, "age_sec")
	delete(m, "last_heartbeat")
	out, _ := json.Marshal(m) // keys sorted
	return out
}

// central with a subscription allowlist on the same machine: the allowlist
// narrows what is left, which is the GitHub row only — no subscription is
// issued, withdrawn as a policy denial or audited for the lease; clearing the
// route gives the allowlist's own answer back.
func TestCredRouteCentralWithSourcePolicy(t *testing.T) {
	h, alice, _ := policyRig(t)
	putCred(t, h, credvault.GitHub, "alice", credvault.Secret{Token: "ghp_x", User: "alice"})
	setPolicy(t, h, "node", "mac-c", []string{uuidGmail, uuidCodex, uuidOwn})
	before, wdBefore, _ := leased(t, h, alice)
	if !eq(before, "claude/gmail", "claude/own", "codex/default", "github/alice") || !eq(wdBefore, "claude/icloud", "claude/legacy") {
		t.Fatalf("policy alone: %v withdrawn %v", before, wdBefore)
	}
	credRouteOn(t)
	putSetting(t, h, CredRoutePrefix+"mac-c", CredRouteCentral, http.StatusOK)
	rows0, _ := h.srv.Store.CredAuditLog(pAlice, 1000)
	got, wd, _ := leased(t, h, alice)
	if !eq(got, "github/alice") || len(wd) != 0 {
		t.Fatalf("central + policy: %v withdrawn %v", got, wd)
	}
	rows, _ := h.srv.Store.CredAuditLog(pAlice, 1000)
	for _, a := range rows[:len(rows)-len(rows0)] {
		if a.Provider != credvault.GitHub {
			t.Fatalf("a central lease audited %s %s/%s", a.Action, a.Provider, a.Account)
		}
	}
	putSetting(t, h, CredRoutePrefix+"mac-c", "", http.StatusOK)
	if got, wd, _ := leased(t, h, alice); !eq(got, before...) || !eq(wd, wdBefore...) {
		t.Fatalf("route cleared: %v withdrawn %v", got, wd)
	}
}

// A route write wakes every node that leases on TypeCreds (as a machine
// policy does): the subscription copies leave at once, not at the next
// lease up to six hours later; clearing it wakes them again;
// writing the same value again sends nothing.
func TestCredRouteWriteWakesNodes(t *testing.T) {
	h, tok, _ := newVaultHarness(t)
	a := teamNode(t, h, tok, control.CapRead, control.CapCreds)
	beat(t, a, control.Proto, control.Heartbeat{Hostname: "mac-c", OSUser: "alice", Credsep: control.CredsepSeparated})
	credRouteOn(t)
	putSetting(t, h, CredRoutePrefix+"mac-c", CredRouteCentral, http.StatusOK)
	nextCreds(t, a, "cred route", "after central")
	putSetting(t, h, CredRoutePrefix+"mac-c", "", http.StatusOK)
	nextCreds(t, a, "cred route", "after clearing")
	putSetting(t, h, CredRoutePrefix+"mac-c", "", http.StatusOK)
	silent(t, a, "the same value again") // last: a silent read ends the connection
}

// With the core on its own, central is set only when the core says it reads
// lease_providers (/version caps): an older core would refuse the claims —
// the whole lease, the GitHub row too — so the write is refused (409) and
// nothing is stored; a core that cannot be asked is a 503. A core that has
// it takes the write, and the narrowed lease through it answers.
func TestCredRouteRemoteCoreCaps(t *testing.T) {
	credRouteOn(t)
	t.Run("older core", func(t *testing.T) {
		h, _, ref := newVaultHarness(t)
		remoteVaultCoreVia(t, h, ref, func(core http.Handler) http.Handler {
			return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.URL.Path == "/version" { // a core from before CoreCaps: no caps
					w.Header().Set("Content-Type", "application/json")
					_, _ = io.WriteString(w, `{"version":"old","id":"credgate-test"}`)
					return
				}
				core.ServeHTTP(w, r)
			})
		})
		out := putSetting(t, h, CredRoutePrefix+"mac-c", CredRouteCentral, http.StatusConflict)
		if !strings.Contains(routeJSON(out), credgate.CapLeaseProviders) {
			t.Fatalf("the refusal does not name the field: %v", out)
		}
		if s, _ := h.srv.Store.FleetSettings(); s[CredRoutePrefix+"mac-c"] != "" {
			t.Fatalf("stored: %v", s)
		}
		putSetting(t, h, CredRoutePrefix+"mac-c", "", http.StatusOK) // clearing never asks
	})
	t.Run("core down", func(t *testing.T) {
		h, _, ref := newVaultHarness(t)
		_, _, srv := remoteVaultCore(t, h, ref)
		srv.Close()
		putSetting(t, h, CredRoutePrefix+"mac-c", CredRouteCentral, http.StatusServiceUnavailable)
		if s, _ := h.srv.Store.FleetSettings(); s[CredRoutePrefix+"mac-c"] != "" {
			t.Fatalf("stored: %v", s)
		}
	})
	t.Run("current core", func(t *testing.T) {
		h, tok, ref := newVaultHarness(t)
		remoteVaultCore(t, h, ref)
		putSetting(t, h, CredRoutePrefix+"mac-c", CredRouteCentral, http.StatusOK)
		if code, body := rawLease(t, h, tok); code != http.StatusOK {
			t.Fatalf("the narrowed lease through the core: %d %s", code, body)
		}
	})
}

// #5928 review: the core is asked at every central lease, not only at the
// setting's write. A core moved back to a version older than lease_providers
// (or a hub switched to an older remote core) while a machine is central:
// the claims go without the field — which that core would refuse, failing
// the whole lease — and the hub narrows the answer itself, so the machine
// still gets its GitHub row and nothing else. A current core is sent the
// field.
func TestCredRouteCoreMovedBackStillLeasesGitHub(t *testing.T) {
	for _, tc := range []struct {
		name  string
		older bool
	}{{"older core", true}, {"current core", false}} {
		t.Run(tc.name, func(t *testing.T) {
			h, tok, ref := newVaultHarness(t)
			var sawField, refused int
			var mu sync.Mutex
			remoteVaultCoreVia(t, h, ref, func(core http.Handler) http.Handler {
				return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					if c := r.Header.Get(credgate.ClaimsHeader); strings.HasPrefix(c, credgate.ClaimsPrefix) {
						if i := strings.LastIndexByte(c, '.'); i > len(credgate.ClaimsPrefix) {
							raw, _ := base64.RawURLEncoding.DecodeString(c[len(credgate.ClaimsPrefix):i])
							if bytes.Contains(raw, []byte(`"lease_providers"`)) {
								mu.Lock()
								sawField++
								mu.Unlock()
								if tc.older { // what an older core's strict decoder does
									mu.Lock()
									refused++
									mu.Unlock()
									w.Header().Set("Content-Type", "application/json")
									w.WriteHeader(http.StatusUnauthorized)
									_, _ = io.WriteString(w, `{"code":"claims_malformed"}`)
									return
								}
							}
						}
					}
					if tc.older && r.URL.Path == "/version" {
						w.Header().Set("Content-Type", "application/json")
						_, _ = io.WriteString(w, `{"version":"old","id":"credgate-test"}`)
						return
					}
					core.ServeHTTP(w, r)
				})
			})
			putCred(t, h, credvault.Claude, "main", credvault.Secret{RefreshToken: "rt"})
			putCred(t, h, credvault.GitHub, "alice", credvault.Secret{Token: "ghp_x", User: "alice"})
			// set as if the core had read it at the write and moved back since
			if err := h.srv.Store.SetFleetSetting(CredRoutePrefix+"mac-c", CredRouteCentral, time.Now()); err != nil {
				t.Fatal(err)
			}
			code, got, refusal := lease(t, h, tok)
			if code != http.StatusOK || len(got.Credentials) != 1 || got.Credentials[0].Provider != credvault.GitHub {
				t.Fatalf("central lease: %d %+v %v", code, got.Credentials, refusal)
			}
			mu.Lock()
			defer mu.Unlock()
			if tc.older && (sawField != 0 || refused != 0) {
				t.Fatalf("an older core was sent lease_providers %d time(s)", sawField)
			}
			if !tc.older && sawField == 0 {
				t.Fatal("a current core was not sent lease_providers")
			}
		})
	}
}
