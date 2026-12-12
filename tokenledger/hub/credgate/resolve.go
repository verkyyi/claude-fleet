package credgate

import (
	"context"
	"errors"
	"log"
	"net/http"
	"strconv"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/shared/credproxy"
)

// The central proxy's questions — resolve a pass to an access token, move a
// session off an account that answered 429 — and a session's account binding,
// moved from hub/api (fleet_credproxy.go, fleet_credproxy_limits.go) in P1
// ③a. The hub keeps the routes, the proxy's bearer, the input checks and the
// «core off / locked» answers; the decisions are here.

// CredProxyResolve is resolve's answer (unchanged on the wire).
type CredProxyResolve struct {
	CodexAffinityV1 bool       `json:"codex_affinity_v1,omitempty"`
	CredentialID    string     `json:"credential_id,omitempty"`
	Valid           bool       `json:"valid"`
	Reason          string     `json:"reason,omitempty"`
	Error           string     `json:"error,omitempty"`
	ID              string     `json:"id,omitempty"`
	Principal       string     `json:"principal,omitempty"`
	WorkerID        string     `json:"worker_id,omitempty"`
	Machine         string     `json:"machine,omitempty"`
	Exp             int64      `json:"exp,omitempty"`
	Provider        string     `json:"provider,omitempty"`
	Owner           string     `json:"owner,omitempty"`
	Account         string     `json:"account,omitempty"`
	BindRev         int64      `json:"bind_rev,omitempty"`
	AccessToken     string     `json:"access_token,omitempty"`
	AccountID       string     `json:"account_id,omitempty"`
	ExpiresAt       *time.Time `json:"expires_at,omitempty"`
	// SessionPub is the key fcp-h2 passes are signed with (claude-fleet#3698):
	// with it the proxy refuses a forged or expired pass without asking.
	// Empty when the hub mints fcp-h1 only.
	SessionPub string `json:"session_pub,omitempty"`
	// SessionPubPrev is the key a rotation retires (claude-fleet#4138).
	SessionPubPrev string `json:"session_pub_prev,omitempty"`
	// Retryable says a not-valid answer is a wait, not a no: the proxy
	// answers its client 503 with Retry-After whatever Error says. A newer
	// core's retryable verdict (credgate_stale today) so reaches an older
	// proxy as a retry, never as the 403 an unknown code gets — the proxy
	// need not run the core's own tag (claude-fleet#5921 review 2).
	Retryable bool `json:"retryable,omitempty"`
	// PassRate / PassBurst: this pass's own limit at the central proxy
	// (requests a second per replica, the bucket's size) — a service's
	// standing pass only (fleet.svc.<name>.pass_rate, svcproviders.go);
	// 0 for every other pass, which keeps the proxy's own.
	PassRate  float64 `json:"pass_rate,omitempty"`
	PassBurst int     `json:"pass_burst,omitempty"`
}

// CredProxyRebind is rebind's answer: the session's resolve after the move
// (or as it stands), and the account it moved from ("" = nothing moved).
type CredProxyRebind struct {
	CredProxyResolve
	RebindFrom string `json:"rebind_from,omitempty"`
}

// Resolve answers the central proxy for one pass (§2.3). Verdicts are an
// answer with Valid false (a bad pass, over budget, no account, Claude pool
// empty, continuation unavailable); a Refusal is a 400 (a record or route the
// proxy should not have sent), 500 (a write that failed) or 503 vault_locked.
// The request is the proxy's as the hub checked it (cred, provider, and a
// rejection only for Codex).
func (e embedded) Resolve(ctx context.Context, req credproxy.ResolveRequest, now time.Time) (CredProxyResolve, error) {
	v, c := e.VerifyPass(req.Cred, "", req.Provider, false, now)
	out := CredProxyResolve{CodexAffinityV1: req.Provider == Codex && (req.Codex != nil || req.CodexRecord != nil), Valid: v.Valid, Reason: v.Reason, ID: v.ID, Principal: v.Principal,
		WorkerID: v.WorkerID, Machine: v.Machine, Exp: v.Exp, Provider: req.Provider, SessionPub: e.PassPub(),
		SessionPubPrev: e.PassPubPrev()}
	if !v.Valid {
		return out, nil
	}
	out.PassRate, out.PassBurst = e.svcPassLimit(c.Principal, c.WorkerID)
	// Over the person's / organization's / service's budget
	// (claude-fleet#1977, task PNWW, claude-fleet#4006): refused like a
	// pass, with its own code — the proxy answers it without retrying.
	if over, code, msg := e.d.Hub.BudgetVerdict(c); over {
		out.Valid, out.Error, out.Reason = false, code, msg
		return out, nil
	}
	endpoint := e.PassEndpoint(c.ID, now)
	if req.CodexRecord != nil {
		record := req.CodexRecord
		if req.Provider != Codex || req.Codex != nil || req.Rejected != nil ||
			record.CredentialID == "" || record.AccountKey == credproxy.CodexReference("account", "") || !credproxy.ValidCodexReferences([]string{record.AccountKey}) || !credproxy.ValidCodexReferences(record.References) {
			log.Printf("credproxy affinity: invalid record worker_id=%s owner=%s account=%s credential_id=%t account_key=%t refs=%d",
				c.WorkerID, record.Owner, record.Account, record.CredentialID != "", record.AccountKey != credproxy.CodexReference("account", ""), len(record.References))
			return out, refuse(http.StatusBadRequest, "invalid_argument", "invalid continuation record")
		}
		ch, err := e.AffinityChoice(c.Principal, endpoint, CodexAffinity{Owner: record.Owner, CredentialID: record.CredentialID}, now, false)
		if err != nil {
			// said out loud: a refused record is a 502 at the client
			log.Printf("credproxy affinity: record refused worker_id=%s owner=%s account=%s reason=%v", c.WorkerID, record.Owner, record.Account, err)
			out.Valid, out.Error, out.Reason = false, credproxy.CodexContinuationUnavailable, "source_account_not_authorized: "+err.Error()
		} else if err := e.d.Store.RecordCodexAffinity(c.WorkerID, record.References, CodexAffinity{
			Owner: ch.PrincipalID, Account: ch.Account, CredentialID: record.CredentialID, AccountKey: record.AccountKey,
		}, now); err != nil {
			return out, refuse(http.StatusInternalServerError, "", "could not record continuation source")
		}
		return out, nil
	}
	var b SessionBind
	var expectedSource CodexAffinity
	var err error
	if req.Codex != nil {
		if req.Provider != Codex || req.Rejected != nil {
			return out, refuse(http.StatusBadRequest, "invalid_argument", "invalid continuation route")
		}
		b, expectedSource, err = e.AffinityBind(c.WorkerID, c.Principal, endpoint, *req.Codex, now)
	} else {
		// The old boolean proves only a new HTTP request, never independence
		// from account-bound provider state. Older callers retain sticky state.
		// A service's standing Claude pass is the exception: it never ends, so
		// each resolve (≤ the proxy's cache life) is a boundary for the yield
		// rule — else it keeps a tight account for good (BREAK-IT
		// svc-standing-claude-sticks). Codex has its own boundary (affinity).
		b, err = e.Bind(c.WorkerID, c.Principal, endpoint, req.Provider, now,
			req.Provider == Claude && StandingSvcPass(c.Principal, c.WorkerID))
	}
	if err != nil {
		out.Valid, out.Error, out.Reason = false, "no_credential", err.Error()
		if req.Codex != nil {
			out.Error = credproxy.CodexContinuationUnavailable
		}
		if req.Provider == Claude && errors.Is(err, ErrNoProviderAccount) {
			out.Error = credproxy.ClaudePoolUnavailable
		}
		return out, nil
	}
	out.Owner, out.Account, out.BindRev = b.Owner, b.Account, b.Rev
	if req.Rejected != nil {
		// The failed request can be a continuation on an older binding. Check
		// current authorization for its source, not equality with today's sticky.
		choices, choiceErr := e.Sources(c.Principal, endpoint, req.Provider)
		if choiceErr != nil {
			return out, refuse(http.StatusInternalServerError, "", "could not check rejection source")
		}
		for _, ch := range choices {
			if ch.PrincipalID == req.Rejected.Owner && ch.Account == req.Rejected.Account {
				if _, err := e.RejectUpstream(ch.PrincipalID, req.Provider, ch.Account, req.Rejected.Fingerprint, req.Rejected.Code, "central-proxy"); err != nil {
					return out, refuse(http.StatusInternalServerError, "", "could not record upstream credential rejection")
				}
				break
			}
		}
	}

	acc, identity, err := e.LeaseIdentified(ctx, b.Owner, req.Provider, b.Account)
	if err != nil {
		if errors.Is(err, ErrLocked) {
			return out, refuse(http.StatusServiceUnavailable, RefuseVaultLocked, err.Error())
		}
		out.Valid, out.Error, out.Reason = false, "no_credential", "account "+b.Account+": "+err.Error()
		return out, nil
	}
	if req.Codex != nil && acc.AccountID == "" {
		out.Valid, out.Error, out.Reason = false, credproxy.CodexContinuationUnavailable, "source_account_id_missing"
		return out, nil
	}
	if expectedSource.CredentialID != "" && (expectedSource.CredentialID != identity || expectedSource.AccountKey != credproxy.CodexReference("account", acc.AccountID)) {
		out.Valid, out.Error, out.Reason = false, credproxy.CodexContinuationUnavailable, "source_credential_replaced"
		return out, nil
	}
	out.AccessToken, out.AccountID, out.ExpiresAt = acc.AccessToken, acc.AccountID, acc.ExpiresAt
	out.CredentialID = identity
	// a request is about to go out on the pool: pool_usage_silent's half
	// (claude-fleet#3233)
	e.d.Hub.NotePoolResolve(c.Principal, now)
	return out, nil
}

// RebindRequest is the proxy's report of a quota 429 on account for a pass's
// session (§2.7).
type RebindRequest struct {
	Cred         string `json:"cred"`
	Provider     string `json:"provider"`
	Account      string `json:"account"`
	Owner        string `json:"owner"`
	ResetAt      int64  `json:"reset_at"`
	CredentialID string `json:"credential_id"`
}

// Rebind remembers the 429 (until the reset the answer carried, else
// LimitMemoDefault) and moves the session's binding — only while it still
// names the account that answered (compare and swap: concurrent 429s on one
// session move it once) — to the first choice not at its limit; none ⇒
// nothing moves and RebindFrom stays "". Refusal: 503 vault_locked.
func (e embedded) Rebind(ctx context.Context, req RebindRequest, now time.Time) (CredProxyRebind, error) {
	v, c := e.VerifyPass(req.Cred, "", req.Provider, false, now)
	out := CredProxyRebind{CredProxyResolve: CredProxyResolve{Valid: v.Valid, Reason: v.Reason, ID: v.ID,
		Principal: v.Principal, WorkerID: v.WorkerID, Machine: v.Machine, Exp: v.Exp, Provider: req.Provider}}
	if !v.Valid {
		return out, nil
	}
	out.PassRate, out.PassBurst = e.svcPassLimit(c.Principal, c.WorkerID)
	owner := req.Owner
	if owner == "" {
		owner = c.Principal
	}
	until := now.Add(LimitMemoDefault)
	if req.ResetAt > 0 {
		if t := time.Unix(req.ResetAt, 0); t.After(now) && t.Before(now.Add(LimitMemoMax)) {
			until = t
		}
	}
	if row, err := e.d.Store.Credential(owner, req.Provider, req.Account); err == nil && row != nil {
		id := e.CredentialID(*row)
		if req.CredentialID != "" && req.CredentialID == id {
			e.d.Limits.Mark(req.Provider, owner, id, until)
		}
	}

	epID := e.PassEndpoint(c.ID, now)
	b, err := e.Bind(c.WorkerID, c.Principal, epID, req.Provider, now)
	current, _ := e.d.Store.Credential(owner, req.Provider, req.Account)
	same := current != nil && (req.CredentialID == "" || req.CredentialID == e.CredentialID(*current))
	if err == nil && same && b.Owner == owner && b.Account == req.Account && (req.Provider != Codex || CodexAutoBinding(b)) {
		var choices []Credential
		if choices, err = e.Sources(c.Principal, epID, req.Provider); err == nil {
			if req.Provider == Codex {
				cat, cerr := e.d.Store.PlanCapacities()
				if cerr != nil || cat.Catalog.Mode != "active" {
					cat.Catalog = PlanCapacityCatalog{Mode: "off"}
				}
				inputs := e.CodexInputs(choices, b, now, cat.Catalog)
				ranked := make([]Credential, 0, len(choices))
				for _, i := range CodexOrder(choices, inputs) {
					ranked = append(ranked, choices[i])
				}
				choices = ranked
			}
			for _, ch := range choices {
				if (ch.PrincipalID == b.Owner && ch.Account == b.Account) || e.AtLimit(ch, now) != "" {
					continue
				}
				nb, serr := e.d.Store.CompareSessionBind(SessionBind{WorkerID: c.WorkerID, Provider: req.Provider,
					Owner: ch.PrincipalID, Account: ch.Account, SetBy: "credproxy:429"}, b.Rev, now)
				if serr != nil {
					err = serr
					break
				}
				if nb.Rev != b.Rev+1 || nb.Owner != ch.PrincipalID || nb.Account != ch.Account {
					b = nb // another request or an explicit binding won
					break
				}
				out.RebindFrom = optional("pool · ", b.Owner == PoolPrincipal) + b.Account
				log.Printf("credproxy rebind: worker_id=%s provider=%s rebind_from=%s to=%s rev=%d",
					c.WorkerID, req.Provider, out.RebindFrom, ch.Account, nb.Rev)
				e.d.Hub.AuditWorker("credproxy", c.WorkerID, "", "session_bind", "",
					"quota 429 on "+out.RebindFrom+": bound "+req.Provider+" to "+
						optional("pool · ", ch.PrincipalID == PoolPrincipal)+ch.Account+
						" (rev "+strconv.FormatInt(nb.Rev, 10)+")", now)
				b = nb
				break
			}
		}
	}
	if err != nil {
		out.Valid, out.Error, out.Reason = false, "no_credential", err.Error()
		return out, nil
	}
	out.Owner, out.Account, out.BindRev = b.Owner, b.Account, b.Rev
	acc, identity, err := e.LeaseIdentified(ctx, b.Owner, req.Provider, b.Account)
	if err != nil {
		if errors.Is(err, ErrLocked) {
			return out, refuse(http.StatusServiceUnavailable, RefuseVaultLocked, err.Error())
		}
		out.Valid, out.Error, out.Reason = false, "no_credential", "account "+b.Account+": "+err.Error()
		return out, nil
	}
	out.AccessToken, out.AccountID, out.ExpiresAt = acc.AccessToken, acc.AccountID, acc.ExpiresAt
	out.CredentialID = identity
	return out, nil
}

// livePasses is a session's live passes, the issuing node's only when
// endpointID is set; 404 when there are none.
func (e embedded) livePasses(workerID, endpointID string, now time.Time) ([]SessionCred, error) {
	live, err := e.d.Store.SessionCredsForWorker(workerID, now)
	if err != nil {
		return nil, err
	}
	if endpointID != "" {
		var mine []SessionCred
		for _, c := range live {
			if c.EndpointID == endpointID {
				mine = append(mine, c)
			}
		}
		live = mine
	}
	if len(live) == 0 {
		return nil, refuse(http.StatusNotFound, "not_found", "no live session pass for "+workerID+optional(" on this node", endpointID != ""))
	}
	return live, nil
}

// GetBind is a session's bindings and its person (§2.6), for the operator
// (endpointID "") or the node holding a live pass for it.
// Refusal: 404 not_found.
func (e embedded) GetBind(workerID, endpointID string, now time.Time) (string, []SessionBind, error) {
	live, err := e.livePasses(workerID, endpointID, now)
	if err != nil {
		return "", nil, err
	}
	binds, err := e.d.Store.SessionBinds(workerID)
	if err != nil {
		return "", nil, err
	}
	return live[0].PrincipalID, binds, nil
}

// SetBind binds a session's provider to account (owner "" = any owner that
// has it), chosen among the session's Sources — never outside them — by the
// operator (endpointID "") or the node holding a live pass; actor is who, for
// the audit. Refusals: 404 not_found · 400 invalid_argument.
func (e embedded) SetBind(workerID, endpointID, provider, account, owner, actor string, now time.Time) (SessionBind, error) {
	live, err := e.livePasses(workerID, endpointID, now)
	if err != nil {
		return SessionBind{}, err
	}
	if !hasString(PassProviders, provider) || account == "" {
		return SessionBind{}, refuse(http.StatusBadRequest, "invalid_argument", "provider (claude|codex|deepseek) and account are required")
	}
	principal := live[0].PrincipalID
	choices, err := e.Sources(principal, live[0].EndpointID, provider)
	if err != nil {
		return SessionBind{}, err
	}
	var pick *Credential
	for i, c := range choices {
		if c.Account == account && (owner == "" || owner == c.PrincipalID) {
			pick = &choices[i]
			break
		}
	}
	if pick == nil {
		return SessionBind{}, refuse(http.StatusNotFound, "not_found", "no "+provider+" account "+account+
			" that "+principal+" may use on this machine (their own, or the shared pool's, within the subscription allowlists)")
	}
	b, err := e.d.Store.SetSessionBind(SessionBind{WorkerID: workerID, Provider: provider,
		Owner: pick.PrincipalID, Account: pick.Account, SetBy: actor}, now)
	if err != nil {
		return SessionBind{}, err
	}
	e.d.Hub.AuditWorker(actor, workerID, live[0].WorkerKey, "session_bind", live[0].FleetID,
		"bound "+provider+" to "+optional("pool · ", pick.PrincipalID == PoolPrincipal)+pick.Account+
			" (rev "+strconv.FormatInt(b.Rev, 10)+")", now)
	return b, nil
}
