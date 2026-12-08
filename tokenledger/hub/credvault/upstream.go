package credvault

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
)

// A hub that borrows another hub's Codex pool accounts (claude-fleet#5846).
//
// A Codex refresh token rotates on use: two hubs holding the same one log each
// other out. So exactly one hub — the upstream — keeps the refresh token and
// refreshes; a downstream hub stores the account as {"upstream":"<account>"}
// (no token of its own) and its vault "refreshes" that row by leasing the
// short-lived access from the upstream's service door:
//
//	POST <CCQUOTA_FLEET_CRED_UPSTREAM_URL>/v1/svc/credentials
//	     Authorization: Bearer <a service token with creds:lease>
//	     {"accounts":["JoyGao"],"upstream_rejected":[…]}
//
// The access is cached in the downstream row like any refreshed one and
// handed to its nodes as a hub-managed lease (their refresh_token is the
// placeholder; nodes never refresh). The downstream asks again at least every
// UpstreamRecheck, so an upstream pause, withdrawal or refreshed token reaches
// it within minutes; a refusal a node reports is forwarded with the next ask.
// An upstream that cannot be reached leaves the cached access in use until it
// runs out — the same rule as a failed refresh.

// UpstreamCredentialsPath is the upstream's service route.
const UpstreamCredentialsPath = "/v1/svc/credentials"

// UpstreamRecheck is how long a borrowed access is served before the
// upstream is asked again.
const UpstreamRecheck = 15 * time.Minute

// ErrUpstreamWithdrawn: the upstream no longer lends this account (its
// allowlist, a deletion, a reauth) — the downstream drops its cached copy.
var ErrUpstreamWithdrawn = errors.New("the upstream hub no longer lends this account")

// Upstream is the downstream's client for one upstream hub.
type Upstream struct {
	URL       string // the upstream hub's base URL
	TokenFile string // the service token (fcs_…), read at every ask so a rotation needs no restart
	Client    *http.Client

	mu      sync.Mutex
	pending map[string][]UpstreamRejection // provider\0account → refusals to report
	paused  map[string]bool                // provider\0account → the upstream's paused word
}

// UpstreamRejection is one refused access, by fingerprint (never the token).
type UpstreamRejection struct {
	Provider    string `json:"provider"`
	Account     string `json:"account"`
	Fingerprint string `json:"fingerprint"`
	Error       string `json:"error,omitempty"`
}

// UpstreamLeaseRequest is the body of POST /v1/svc/credentials.
type UpstreamLeaseRequest struct {
	// Accounts narrows the answer to these pool accounts; empty = every one
	// the service may lease.
	Accounts         []string            `json:"accounts,omitempty"`
	UpstreamRejected []UpstreamRejection `json:"upstream_rejected,omitempty"`
}

// upstreamCred is the part of the upstream's answer read here — the same
// shape as a node's lease (api.NodeCredential).
type upstreamCred struct {
	Provider string  `json:"provider"`
	Account  string  `json:"account"`
	Paused   bool    `json:"paused"`
	Access   *Access `json:"access"`
	Error    string  `json:"error"`
}

func upstreamKey(provider, account string) string { return provider + "\x00" + account }

// Reject queues one refusal of a borrowed account's access for the upstream.
func (u *Upstream) Reject(provider, account, fingerprint, code string) {
	u.mu.Lock()
	defer u.mu.Unlock()
	if u.pending == nil {
		u.pending = map[string][]UpstreamRejection{}
	}
	k := upstreamKey(provider, account)
	for _, r := range u.pending[k] {
		if r.Fingerprint == fingerprint {
			return
		}
	}
	if len(u.pending[k]) < 8 {
		u.pending[k] = append(u.pending[k], UpstreamRejection{Provider: provider, Account: account, Fingerprint: fingerprint, Error: truncate(code, 64)})
	}
}

func (u *Upstream) hasPending(provider, account string) bool {
	u.mu.Lock()
	defer u.mu.Unlock()
	return len(u.pending[upstreamKey(provider, account)]) > 0
}

// Paused is the upstream's last word on whether account is paused.
func (u *Upstream) Paused(provider, account string) bool {
	u.mu.Lock()
	defer u.mu.Unlock()
	return u.paused[upstreamKey(provider, account)]
}

func (u *Upstream) token() (string, error) {
	b, err := os.ReadFile(u.TokenFile)
	if err != nil {
		return "", fmt.Errorf("upstream service token: %w", err)
	}
	t := strings.TrimSpace(string(b))
	if t == "" {
		return "", errors.New("upstream service token file is empty")
	}
	return t, nil
}

// Lease asks the upstream for one account's access.
func (u *Upstream) Lease(ctx context.Context, provider, account string) (Access, error) {
	tok, err := u.token()
	if err != nil {
		return Access{}, err
	}
	k := upstreamKey(provider, account)
	u.mu.Lock()
	sent := append([]UpstreamRejection(nil), u.pending[k]...)
	u.mu.Unlock()
	body, _ := json.Marshal(UpstreamLeaseRequest{Accounts: []string{account}, UpstreamRejected: sent})
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, strings.TrimRight(u.URL, "/")+UpstreamCredentialsPath, bytes.NewReader(body))
	if err != nil {
		return Access{}, err
	}
	req.Header.Set("Authorization", "Bearer "+tok)
	req.Header.Set("Content-Type", "application/json")
	c := u.Client
	if c == nil {
		c = &http.Client{Timeout: 30 * time.Second}
	}
	resp, err := c.Do(req)
	if err != nil {
		return Access{}, fmt.Errorf("upstream %s: %w", u.URL, err)
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode != http.StatusOK {
		// The body is the upstream's error word, never a token.
		return Access{}, fmt.Errorf("upstream %s answered %d: %s", u.URL, resp.StatusCode, truncate(strings.TrimSpace(string(raw)), 200))
	}
	var ans struct {
		Credentials []upstreamCred `json:"credentials"`
		Withdrawn   []upstreamCred `json:"withdrawn"`
	}
	if err := json.Unmarshal(raw, &ans); err != nil {
		return Access{}, fmt.Errorf("upstream %s answered unparseable JSON: %w", u.URL, err)
	}
	u.mu.Lock()
	// Delivered: what was sent is the upstream's now; anything queued since stays.
	rest := u.pending[k][:0:0]
	for _, r := range u.pending[k] {
		delivered := false
		for _, d := range sent {
			delivered = delivered || d.Fingerprint == r.Fingerprint
		}
		if !delivered {
			rest = append(rest, r)
		}
	}
	if len(rest) > 0 {
		u.pending[k] = rest
	} else {
		delete(u.pending, k)
	}
	u.mu.Unlock()
	for _, w := range ans.Withdrawn {
		if w.Provider == provider && w.Account == account {
			return Access{}, fmt.Errorf("%w: %s", ErrUpstreamWithdrawn, truncate(w.Error, 200))
		}
	}
	for _, cr := range ans.Credentials {
		if cr.Provider != provider || cr.Account != account {
			continue
		}
		u.mu.Lock()
		if u.paused == nil {
			u.paused = map[string]bool{}
		}
		u.paused[k] = cr.Paused
		u.mu.Unlock()
		if cr.Access == nil || cr.Access.AccessToken == "" {
			return Access{}, fmt.Errorf("upstream lease of %s failed: %s", account, truncate(cr.Error, 200))
		}
		if cr.Access.ExpiresAt == nil {
			return Access{}, fmt.Errorf("upstream lease of %s carries no expiry", account)
		}
		return *cr.Access, nil
	}
	return Access{}, fmt.Errorf("%w: %s is not among the accounts it lends this hub", ErrUpstreamWithdrawn, account)
}

// upstreamDue says whether a borrowed row must ask the upstream again before
// its cached access is served: past UpstreamRecheck, or a refusal waits.
func (v *Vault) upstreamDue(sl *Sealer, c *corestore.Credential) bool {
	if v.Remotes != nil && v.remoteDue(sl, c) {
		return true
	}
	if v.Upstream == nil || c.Provider != Codex {
		return false
	}
	var s Secret
	if sl.Open(c.SecretSealed, &s, c.PrincipalID, c.Provider, c.Account, "secret") != nil || s.Upstream == "" {
		return false
	}
	if v.Upstream.hasPending(c.Provider, s.Upstream) {
		return true
	}
	return c.RefreshedAt == nil || v.now().Sub(*c.RefreshedAt) >= UpstreamRecheck
}

// UpstreamPaused says whether c is a borrowed account the upstream paused —
// a node starts no new session on it (claude-fleet#1990's rule, upstream's word).
func (v *Vault) UpstreamPaused(c corestore.Credential) bool {
	if v == nil || v.Upstream == nil || c.Provider != Codex {
		return false
	}
	sl, err := v.sealer()
	if err != nil {
		return false
	}
	var s Secret
	if sl.Open(c.SecretSealed, &s, c.PrincipalID, c.Provider, c.Account, "secret") != nil || s.Upstream == "" {
		return false
	}
	return v.Upstream.Paused(c.Provider, s.Upstream)
}

// validUpstreamAccount is the shape of an upstream account name.
func validUpstreamAccount(s string) bool {
	if s == "" || len(s) > 64 || s[0] == '.' {
		return false
	}
	for _, c := range s {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '.' || c == '_' || c == '-') {
			return false
		}
	}
	return true
}
