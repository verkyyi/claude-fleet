package api

import (
	"encoding/json"
	"io"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// 企微客服「客户档案」第二版: GET /internal/kf/profile?openid=… — who a
// 「二四 活页」 openid is on Tokenman.

func kfGet(t *testing.T, h *ghHarness, token, openid string) (int, string) {
	t.Helper()
	req, _ := http.NewRequest(http.MethodGet, h.http.URL+KfProfilePath+"?openid="+openid, nil)
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := noFollow.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(resp.Body)
	return resp.StatusCode, string(b)
}

func TestKfProfileOffIs404(t *testing.T) {
	h := newGitHubHarnessWith(t, fullServer, "ivan")
	if st, _ := kfGet(t, h, "anything", "o-1"); st != http.StatusNotFound {
		t.Fatalf("no KF_PROFILE_TOKEN: %d, want 404", st)
	}
}

func TestKfProfileGate(t *testing.T) {
	h := newGitHubHarnessWith(t, fullServer, "ivan")
	h.srv.KfProfileToken = "kf-secret"
	for _, tok := range []string{"", "kf-secre", "kf-secretx", "nope"} {
		if st, _ := kfGet(t, h, tok, "o-1"); st != http.StatusUnauthorized {
			t.Fatalf("token %q: %d, want 401", tok, st)
		}
	}
	if st, _ := kfGet(t, h, "kf-secret", ""); st != http.StatusBadRequest {
		t.Fatalf("no openid: %d, want 400", st)
	}
	st, body := kfGet(t, h, "kf-secret", "o-nobody")
	if st != http.StatusOK || strings.TrimSpace(body) != `{"account":false}` {
		t.Fatalf("unknown openid: %d %s", st, body)
	}
}

func TestKfProfilePerson(t *testing.T) {
	h := newGitHubHarnessWith(t, fullServer, "ivan")
	h.srv.KfProfileToken = "kf-secret"
	st := h.srv.Store
	now := time.Now()
	pid := "p:00000000-0000-4000-8000-0000000000kf"
	if _, err := st.AdoptPrincipal(pid, "kfuser", "小明", now.Add(-48*time.Hour)); err != nil {
		t.Fatal(err)
	}
	if err := st.AddHubIdentity(store.HubIdentity{Kind: store.IdentityEmail, Subject: "xm@example.com", PrincipalID: pid, VerifiedAt: now}); err != nil {
		t.Fatal(err)
	}
	if err := st.SetHubReach(store.HubReach{Owner: pid, Channel: store.ReachWeChatMP, Addr: "o-xm", Followed: true, UpdatedAt: now}); err != nil {
		t.Fatal(err)
	}
	for i, id := range []string{"rq-a", "rq-b"} {
		if _, err := st.Requests().Create(store.AccessRequest{ID: id, Kind: store.IdentityEmail, Subject: "xm@example.com",
			Display: "小明", CreatedAt: now.Add(time.Duration(i-10) * time.Minute)}); err != nil {
			t.Fatal(err)
		}
		if i == 0 {
			if _, err := st.Requests().Decide(id, store.RequestApproved, "", time.Time{}, "gh:1", now); err != nil {
				t.Fatal(err)
			}
		}
	}

	// Not on the list, no plan: 未开通.
	code, body := kfGet(t, h, "kf-secret", "o-xm")
	var p kfProfile
	if code != http.StatusOK || json.Unmarshal([]byte(body), &p) != nil {
		t.Fatalf("profile: %d %s", code, body)
	}
	if !p.Account || p.OwnerName != "小明" || p.CreatedAt == nil || p.Plan == nil || p.Plan.Mode != "none" {
		t.Fatalf("profile = %s", body)
	}
	if p.Requests == nil || p.Requests.Pending != 1 || p.Requests.Approved != 1 {
		t.Fatalf("requests = %s", body)
	}
	if p.Sessions30d == nil || *p.Sessions30d != 0 {
		t.Fatalf("sessions_30d = %s", body)
	}
	for _, leak := range []string{"o-xm", "xm@example.com", "kfuser"} {
		if strings.Contains(body, leak) {
			t.Fatalf("answer leaks %q: %s", leak, body)
		}
	}

	// A trial person reads 试用.
	if err := st.StartTrial(pid, now); err != nil {
		t.Fatal(err)
	}
	_, body = kfGet(t, h, "kf-secret", "o-xm")
	if !strings.Contains(body, `"mode":"trial"`) {
		t.Fatalf("trial: %s", body)
	}

	// A paid plan wins, with its end.
	end := now.Add(30 * 24 * time.Hour).Truncate(time.Second)
	if err := st.AddTmGrants(pid, store.TmPaid{Grants: []store.TmGrant{{ID: "g1", Person: pid, Kind: store.TmGrantPlan,
		Tokens: 1000, Starts: now.Add(-time.Hour), Expires: end, Created: now}}}, now); err != nil {
		t.Fatal(err)
	}
	_, body = kfGet(t, h, "kf-secret", "o-xm")
	p = kfProfile{}
	_ = json.Unmarshal([]byte(body), &p)
	if p.Plan == nil || p.Plan.Mode != "paid" || p.Plan.ExpiresAt == nil || !p.Plan.ExpiresAt.Equal(end) {
		t.Fatalf("paid: %s", body)
	}
}

func TestKfProfileApplicantReach(t *testing.T) {
	h := newGitHubHarnessWith(t, fullServer, "ivan")
	h.srv.KfProfileToken = "kf-secret"
	st := h.srv.Store
	now := time.Now()
	// Someone who only applied: their reach row is the applicant's, no person.
	owner := store.ApplicantReachOwner(store.IdentityEmail, "new@example.com")
	if err := st.SetHubReach(store.HubReach{Owner: owner, Channel: store.ReachWeChatMP, Addr: "o-new", UpdatedAt: now}); err != nil {
		t.Fatal(err)
	}
	if _, body := kfGet(t, h, "kf-secret", "o-new"); strings.TrimSpace(body) != `{"account":false}` {
		t.Fatalf("applicant only: %s", body)
	}
	// Once that way lets a person in, the openid is theirs.
	pid := "p:00000000-0000-4000-8000-00000000new1"
	if _, err := st.AdoptPrincipal(pid, "newp", "新人", now); err != nil {
		t.Fatal(err)
	}
	if err := st.AddHubIdentity(store.HubIdentity{Kind: store.IdentityEmail, Subject: "new@example.com", PrincipalID: pid, VerifiedAt: now}); err != nil {
		t.Fatal(err)
	}
	if _, body := kfGet(t, h, "kf-secret", "o-new"); !strings.Contains(body, `"account":true`) || !strings.Contains(body, "新人") {
		t.Fatalf("applicant now a person: %s", body)
	}
}
