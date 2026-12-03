package api

import (
	"crypto/hmac"
	"errors"
	"net/http"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// The 企微客服 toolbar's 「客户档案」 (second version): who a 「二四 活页」
// openid is on Tokenman. kf-context asks GET /internal/kf/profile?openid=…
// with Authorization: Bearer KF_PROFILE_TOKEN; the hub finds the person
// through hub_reach and answers what its tables can say. Never an openid, a
// phone number or an address in the answer.
//
// KF_PROFILE_TOKEN unset ⇒ the route answers 404, as if it did not exist.

// KfProfilePath is the customer panel's read.
const KfProfilePath = "/internal/kf/profile"

type kfPlan struct {
	Name      string     `json:"name"`
	Mode      string     `json:"mode"` // paid · expired · trial · member · none
	ExpiresAt *time.Time `json:"expires_at,omitempty"`
}

type kfRequests struct {
	Pending  int `json:"pending"`
	Approved int `json:"approved"`
}

type kfProfile struct {
	Account      bool        `json:"account"`
	OwnerName    string      `json:"owner_name,omitempty"`
	CreatedAt    *time.Time  `json:"created_at,omitempty"`
	Plan         *kfPlan     `json:"plan,omitempty"`
	LastActiveAt *time.Time  `json:"last_active_at,omitempty"`
	Sessions30d  *int        `json:"sessions_30d,omitempty"`
	Requests     *kfRequests `json:"requests,omitempty"`
}

// kfAuthorized: the Bearer token is KF_PROFILE_TOKEN, compared in constant time.
func (s *Server) kfAuthorized(r *http.Request) bool {
	want := strings.TrimSpace(s.KfProfileToken)
	got, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
	return ok && want != "" && hmac.Equal([]byte(strings.TrimSpace(got)), []byte(want))
}

func (s *Server) handleKfProfile(w http.ResponseWriter, r *http.Request) {
	if strings.TrimSpace(s.KfProfileToken) == "" || s.Store == nil {
		http.NotFound(w, r)
		return
	}
	if r.Method != http.MethodGet {
		httpError(w, 405, "GET only")
		return
	}
	if !s.kfAuthorized(r) {
		httpError(w, 401, "unauthorized")
		return
	}
	openid := strings.TrimSpace(r.URL.Query().Get("openid"))
	if openid == "" || len(openid) > 128 {
		httpError(w, 400, "openid required")
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	p, err := s.kfProfile(openid, time.Now())
	if err != nil {
		httpError(w, 503, "try again")
		return
	}
	writeJSON(w, http.StatusOK, p)
}

// kfPerson is the principal the service account's openid belongs to: the
// most recently refreshed hub_reach row that names a person (an applicant's
// row through the way it applied with), else the openid as a sign-in way.
func (s *Server) kfPerson(openid string) (*store.Principal, error) {
	rows, err := s.Store.HubReachOwnersByAddr(store.ReachWeChatMP, openid)
	if err != nil {
		return nil, err
	}
	var cands []string
	for _, x := range rows {
		if rest, ok := strings.CutPrefix(x.Owner, "applicant:"); ok {
			kind, subject, _ := strings.Cut(rest, ":")
			pid, err := s.Store.IdentityPrincipal(kind, subject)
			if err != nil {
				return nil, err
			}
			if pid != "" {
				cands = append(cands, pid)
			}
			continue
		}
		cands = append(cands, x.Owner)
	}
	if pid, err := s.Store.IdentityPrincipal(store.IdentityWeChatMP, openid); err != nil {
		return nil, err
	} else if pid != "" {
		cands = append(cands, pid)
	}
	for _, pid := range cands {
		p, err := s.Store.Principal(pid)
		if errors.Is(err, store.ErrNoPrincipal) {
			continue
		}
		if err != nil {
			return nil, err
		}
		return p, nil
	}
	return nil, nil
}

func (s *Server) kfProfile(openid string, now time.Time) (kfProfile, error) {
	p, err := s.kfPerson(openid)
	if err != nil || p == nil {
		return kfProfile{Account: false}, err
	}
	out := kfProfile{Account: true, OwnerName: strings.TrimSpace(p.DisplayName)}
	if !p.CreatedAt.IsZero() {
		c := p.CreatedAt
		out.CreatedAt = &c
	}
	var last time.Time
	seen := func(t time.Time) {
		if t.After(last) {
			last = t
		}
	}
	if p.LastLoginAt != nil {
		seen(*p.LastLoginAt)
	}

	// The plan: a paid one first, else what the person is on the hub.
	tm, err := s.tmPlanState(p.ID, now)
	if err != nil {
		return out, err
	}
	trial, err := s.Store.Trial(p.ID)
	if err != nil {
		return out, err
	}
	if trial != nil {
		seen(trial.LastSeen)
		seen(trial.InputAt)
	}
	switch {
	case tm.Customer && tm.PlanUntil != nil:
		mode := "paid"
		if !tm.PlanUntil.After(now) {
			mode = "expired"
		}
		out.Plan = &kfPlan{Name: "Tokenman 基础套餐", Mode: mode, ExpiresAt: tm.PlanUntil}
	default:
		role, err := s.personRole(p.ID)
		if err != nil {
			return out, err
		}
		switch role {
		case roleAdmin:
			out.Plan = &kfPlan{Name: "管理员", Mode: "member"}
		case roleUser:
			out.Plan = &kfPlan{Name: "成员", Mode: "member"}
		case roleTrial:
			out.Plan = &kfPlan{Name: "试用", Mode: "trial"}
		case "":
			if trial != nil && trial.State != store.TrialConverted {
				out.Plan = &kfPlan{Name: "试用", Mode: "trial"}
				break
			}
			fallthrough
		default:
			out.Plan = &kfPlan{Name: "未开通", Mode: "none"}
		}
	}

	// Sessions: the person's task records of the last 30 days.
	if tasks, err := s.Store.FleetTasksFor(p.ID, 500); err == nil {
		n, since := 0, now.Add(-30*24*time.Hour)
		for _, t := range tasks {
			seen(t.CreatedAt)
			if t.CreatedAt.After(since) {
				n++
			}
		}
		out.Sessions30d = &n
	}

	// Requests: every one filed with any of the person's ways in.
	ids, err := s.Store.HubIdentities(p.ID)
	if err != nil {
		return out, err
	}
	reqs := &kfRequests{}
	done := map[string]bool{}
	for _, id := range ids {
		list, err := s.Store.Requests().ByIdentity(id.Kind, id.Subject)
		if err != nil {
			return out, err
		}
		for _, q := range list {
			if done[q.ID] {
				continue
			}
			done[q.ID] = true
			switch q.State {
			case store.RequestPending:
				reqs.Pending++
			case store.RequestApproved:
				reqs.Approved++
			}
		}
	}
	out.Requests = reqs
	if !last.IsZero() {
		out.LastActiveAt = &last
	}
	return out, nil
}
