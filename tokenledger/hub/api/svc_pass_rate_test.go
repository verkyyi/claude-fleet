package api

import (
	"context"
	"net/http"
	"strings"
	"testing"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/credproxy"
)

// A service's standing pass carries its own limit to the central proxy
// (fleet.svc.<name>.pass_rate, default 30/s burst 120); a person's pass carries
// none — the proxy's own (default: no limit), as before. Both wirings: the
// setting is a policy key, pushed to a core on its own.
func TestSvcPassRateBothWirings(t *testing.T) {
	svcBothWirings(t, func(t *testing.T, w *svcWire) {
		h := w.h
		// a tight limit, set before the pass is first used (the proxy caches answers)
		a := svcStandingSetup(t, h, "tight", "pass:issue")
		putSetting(t, h, credgate.SvcPassRateKey("svc:tight"), "0.01/2", http.StatusOK)
		pa := svcPassMint(t, h, a, nil)["cred"].(string)
		for i := 0; i < 2; i++ {
			if st, body := w.call(t, credvault.Codex, pa); st != http.StatusOK {
				t.Fatalf("request %d within the service's burst → %d %s", i, st, body)
			}
		}
		st, body := w.call(t, credvault.Codex, pa)
		if st != http.StatusTooManyRequests || !strings.Contains(body, credproxy.PassRateLimited) {
			t.Fatalf("3rd request over fleet.svc.tight.pass_rate=0.01/2 → %d %s; want 429 %s", st, body, credproxy.PassRateLimited)
		}
		// the default (30/120) lets an ordinary run of requests through
		b := svcStandingSetup(t, h, "roomy", "pass:issue")
		pb := svcPassMint(t, h, b, nil)["cred"].(string)
		for i := 0; i < 5; i++ {
			if st, body := w.call(t, credvault.Codex, pb); st != http.StatusOK {
				t.Fatalf("default limit, request %d → %d %s", i, st, body)
			}
		}
	})
}

// The resolve answer itself: a standing pass carries 30/120 by default, its
// service's setting when set, nothing when "off"; a person's pass nothing.
func TestSvcPassRateAnswer(t *testing.T) {
	r := newCPRig(t)
	h := r.h
	res := &credproxy.HubResolver{URL: h.http.URL, Token: cpToken}
	ask := func(cred string) credproxy.Resolution {
		t.Helper()
		out, err := res.Resolve(context.Background(), cred, credvault.Codex)
		if err != nil || !out.Valid {
			t.Fatalf("resolve: %+v %v", out, err)
		}
		return out
	}
	a := svcStandingSetup(t, h, "svcrate", "pass:issue")
	pa := svcPassMint(t, h, a, nil)["cred"].(string)
	if out := ask(pa); out.PassRate != credgate.SvcPassRateDefault || out.PassBurst != credgate.SvcPassBurstDefault {
		t.Fatalf("default: %v/%d; want %d/%d", out.PassRate, out.PassBurst, credgate.SvcPassRateDefault, credgate.SvcPassBurstDefault)
	}
	key := credgate.SvcPassRateKey("svc:svcrate")
	putSetting(t, h, key, "5", http.StatusOK)
	if m, _ := h.srv.Store.FleetSettingsNow(); m[key] != "5/5" {
		t.Fatalf("stored %q; want the normalised 5/5", m[key])
	}
	if out := ask(pa); out.PassRate != 5 || out.PassBurst != 5 {
		t.Fatalf("set 5: %v/%d", out.PassRate, out.PassBurst)
	}
	putSetting(t, h, key, "OFF", http.StatusOK)
	if out := ask(pa); out.PassRate != 0 || out.PassBurst != 0 {
		t.Fatalf("off: %v/%d; want none of its own", out.PassRate, out.PassBurst)
	}
	for _, bad := range []string{"fast", "0", "-1/2", "3/0", "3/x", "0.001/2", "1e-9"} {
		putSetting(t, h, key, bad, http.StatusBadRequest)
	}
	// a person's pass carries nothing of its own
	cred, _ := r.issue(t, fidA)
	if out, err := res.Resolve(context.Background(), cred, credvault.Claude); err != nil || out.PassRate != 0 || out.PassBurst != 0 {
		t.Fatalf("a person's pass: %+v %v; want no limit of its own", out, err)
	}
}
