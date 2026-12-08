package credgate

import (
	"context"
	"errors"
	"log"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Source selection — which account a session's request goes out on — moved
// from hub/api (fleet_credproxy.go, fleet_credproxy_limits.go,
// fleet_credproxy_affinity.go, fleet_credproxy_capacity.go,
// fleet_credential_quota.go's dedup / identified lease) in P1 ③a, as is.
//
// What it reads: the core's store (sources, bindings, capacity catalog, live
// pass loads), the vault (identities, leases), the policy source (own.paused.,
// a service's yield_pct), the 429 memory, and from the host only the
// allowance (Hub.SourcePolicy) and the Claude readings' view
// (Hub.LimitsSnapshot); Codex readings are its own (Readings.LatestQuota).

// OwnPausedPrefix is the policy key family of a member's own subscription
// they paused — "on", or no key (claude-fleet#4035).
const OwnPausedPrefix = "own.paused."

// OwnPausedKey is the key of one own subscription's pause.
func OwnPausedKey(principal, provider, account string) string {
	return OwnPausedPrefix + principal + "/" + provider + "/" + account
}

// OwnPaused says whether c is a member's own row its owner paused, from a map
// holding (at least) the own.paused. keys.
func OwnPaused(policies map[string]string, c Credential) bool {
	return c.PrincipalID != PoolPrincipal && strings.EqualFold(policies[OwnPausedKey(c.PrincipalID, c.Provider, c.Account)], "on")
}

// SvcStandingWorkerPrefix starts a service's standing pass's worker id
// (svc_pass.go).
const SvcStandingWorkerPrefix = "svc-standing/"

// SvcYieldKey is the policy key a service's yield threshold lives in.
func SvcYieldKey(principal string) string {
	return "fleet.svc." + strings.TrimPrefix(principal, "svc:") + ".yield_pct"
}

// SvcYieldPctDefault is the threshold when none is set.
const SvcYieldPctDefault = 80

// svcYieldPct reads a yield_pct body: 1..100, else the default.
func svcYieldPct(body string) float64 {
	if n, err := strconv.Atoi(strings.TrimSpace(body)); err == nil && n > 0 && n <= 100 {
		return float64(n)
	}
	return SvcYieldPctDefault
}

// ErrNoProviderAccount: the provider has no account at all in the person's
// reach — capacity, not authentication (claude_pool_unavailable). Storage and
// policy errors never qualify.
var ErrNoProviderAccount = errors.New("provider has no subscription accounts")

// LimitMemoDefault is how long a reported 429 keeps an account out of the
// pick when its answer named no reset; LimitMemoMax bounds a reported reset.
const (
	LimitMemoDefault = time.Hour
	LimitMemoMax     = 7 * 24 * time.Hour
)

// LimitMemo is the 429s the proxy reported, by (provider, owner, credential
// identity) — process memory embedded (§8 #5).
type LimitMemo struct {
	mu    sync.Mutex
	until map[string]time.Time
}

func limitKey(provider, owner, account string) string {
	return provider + "\x00" + owner + "\x00" + account
}

// Mark keeps an account out of the pick until until.
func (m *LimitMemo) Mark(provider, owner, account string, until time.Time) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.until == nil {
		m.until = map[string]time.Time{}
	}
	m.until[limitKey(provider, owner, account)] = until
}

// Limited says whether a 429 still holds the account out at now.
func (m *LimitMemo) Limited(provider, owner, account string, now time.Time) bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	k := limitKey(provider, owner, account)
	u, ok := m.until[k]
	if ok && !now.Before(u) {
		delete(m.until, k)
		return false
	}
	return ok
}

// Verdict judges one source against p: its subscription ID ("" when
// unrestricted — no secret is opened then) and why it is denied ("" = allowed).
func (e embedded) Verdict(c Credential, p SourcePolicy) (uuid, why string) {
	if c.Provider == GitHub || !p.Restricted() {
		return "", ""
	}
	if why := p.Pools.Why(c); why != "" {
		if e.On() {
			uuid = e.CredentialID(c)
		}
		return uuid, why
	}
	if why := p.SourcesWhy(c); why != "" {
		if e.On() {
			uuid = e.CredentialID(c)
		}
		return uuid, why
	}
	if e.On() {
		uuid = e.CredentialID(c)
		return uuid, p.Check(c.Provider, uuid, e.AccountUUID(c))
	}
	return uuid, p.Check(c.Provider, uuid)
}

// FilterByPolicy keeps the rows p allows.
func (e embedded) FilterByPolicy(rows []Credential, p SourcePolicy) []Credential {
	if !p.Restricted() {
		return rows
	}
	out := rows[:0:0]
	for _, c := range rows {
		if _, why := e.Verdict(c, p); why == "" {
			out = append(out, c)
		}
	}
	return out
}

// Dedup runs after authorization/pausing: an allowed alias must not
// disappear just because another name for the same token was denied.
func (e embedded) Dedup(rows []Credential) []Credential {
	if !e.On() {
		return rows
	}
	seen := map[string]bool{}
	out := make([]Credential, 0, len(rows))
	for _, c := range rows {
		id := e.CredentialID(c)
		if id != "" && seen[id] {
			continue
		}
		seen[id] = true
		out = append(out, c)
	}
	return out
}

// Sources are the accounts a person's session on endpointID may be bound to
// for one provider: their own first, then the shared pool's, each by name —
// only those the machine's and the person's allowance leave
// (claude-fleet#3043). Every road to a binding chooses from here: resolve's
// first pick and its re-check of a retained binding, an explicit bind, the
// 429 rebind. A policy that cannot be read is an error, never "all".
func (e embedded) Sources(principal, endpointID, provider string) ([]Credential, error) {
	if principal == "" {
		return nil, errors.New("session subscription access requires a principal")
	}
	pol, err := e.d.Hub.SourcePolicy(endpointID, principal)
	if err != nil {
		return nil, err
	}
	paused, err := e.d.Policies.Policies(OwnPausedPrefix)
	if err != nil {
		return nil, err
	}
	var out []Credential
	for _, who := range []string{principal, PoolPrincipal} {
		rows, err := e.d.Store.Credentials(who)
		if err != nil {
			return nil, err
		}
		var mine []Credential
		for _, c := range rows {
			// paused by its owner (#4035); one that needs a new login is
			// never handed to a session (FKS6)
			if c.Provider == provider && !OwnPaused(paused, c) && !c.ReauthRequired {
				mine = append(mine, c)
			}
		}
		sort.SliceStable(mine, func(i, j int) bool {
			// one that refreshed cleanly before one that did not
			if (mine[i].RefreshError == "") != (mine[j].RefreshError == "") {
				return mine[i].RefreshError == ""
			}
			return mine[i].Account < mine[j].Account
		})
		out = append(out, mine...)
	}
	// the person's pools in order (task PNWW): own → organization → platform
	return e.Dedup(pol.Pools.Order(e.FilterByPolicy(out, pol))), nil
}

// NoSourceWhy is what refused each of provider's accounts
// (claude-fleet#3713): «: pool/icloud — not in machine box7's allowlist; …»,
// or "" when the vault holds none — so the error names the list to fix.
func (e embedded) NoSourceWhy(principal, endpointID, provider string) string {
	pol, err := e.d.Hub.SourcePolicy(endpointID, principal)
	if err != nil {
		return ""
	}
	var why []string
	for _, who := range []string{principal, PoolPrincipal} {
		rows, err := e.d.Store.Credentials(who)
		if err != nil {
			return ""
		}
		for _, c := range rows {
			if c.Provider != provider {
				continue
			}
			r := ""
			if c.ReauthRequired {
				r = "needs a new login (update its credential on the pool page)"
			} else {
				_, r = e.Verdict(c, pol)
			}
			if r != "" {
				owner := c.PrincipalID
				if owner == PoolPrincipal {
					owner = "pool"
				}
				why = append(why, owner+"/"+c.Account+" — "+r)
			}
		}
	}
	if len(why) == 0 {
		return ""
	}
	return ": " + strings.Join(why, "; ")
}

// inventoryEmpty: neither the person nor the pool holds any account of the
// provider. Capacity and authentication failures must remain
// distinguishable; a read error never qualifies.
func (e embedded) inventoryEmpty(principal, provider string) bool {
	for _, who := range []string{principal, PoolPrincipal} {
		rows, err := e.d.Store.Credentials(who)
		if err != nil {
			return false
		}
		for _, c := range rows {
			if c.Provider == provider {
				return false
			}
		}
	}
	return true
}

// Bind is the session's binding for provider, picked (and kept) on first
// use. Codex can be reconsidered before a new request (quota policy,
// minimum hold, revision CAS); in-flight requests keep their own lease. A
// binding whose account is no longer the person's to use — the row was
// deleted, or it is another person's — is picked again.
func (e embedded) Bind(workerID, principal, endpointID, provider string, now time.Time, requestBoundary ...bool) (SessionBind, error) {
	choices, err := e.Sources(principal, endpointID, provider)
	if err != nil {
		return SessionBind{}, err
	}
	allowed := func(owner, account string) bool {
		for _, c := range choices {
			if c.PrincipalID == owner && c.Account == account {
				return true
			}
		}
		return false
	}
	b, err := e.d.Store.SessionBindFor(workerID, provider)
	if err == nil && allowed(b.Owner, b.Account) && IsSvcPrincipal(principal) && strings.HasPrefix(workerID, SvcStandingWorkerPrefix) &&
		len(requestBoundary) > 0 && requestBoundary[0] && !credIn(e.SvcYield(principal, choices, now), b.Owner, b.Account) {
		// A standing service pass never ends (svc_pass.go): each new request is
		// its "first bind" for the yield rule, or it would keep for good the
		// account it was first bound to once that account is tight. Re-picked
		// below, counted as a rebind; all tight ⇒ it waits.
		allowed = func(string, string) bool { return false }
	}
	if err == nil && allowed(b.Owner, b.Account) {
		if provider == Codex && !IsSvcPrincipal(principal) {
			candidate, _ := e.CodexSelect(choices, b, now, len(requestBoundary) > 0 && requestBoundary[0])
			if candidate.PrincipalID != b.Owner || candidate.Account != b.Account {
				actual, err := e.d.Store.CompareSessionBind(SessionBind{WorkerID: workerID, Provider: provider, Owner: candidate.PrincipalID, Account: candidate.Account, SetBy: "credproxy:quota"}, b.Rev, now)
				if err == nil {
					log.Printf("credproxy selection committed: worker_id=%s expected_rev=%d actual_rev=%d owner=%s account=%s", workerID, b.Rev, actual.Rev, actual.Owner, actual.Account)
				}
				return actual, err
			}
		}
		return b, nil
	}
	if err != nil && !errors.Is(err, ErrNoSessionBind) {
		return b, err
	}
	if len(choices) == 0 {
		why := errors.New("no " + provider + " account in the vault for " + principal + " (nor a shared-pool one) that this machine's and this person's subscription allowlists permit" + e.NoSourceWhy(principal, endpointID, provider))
		if e.inventoryEmpty(principal, provider) {
			return b, errors.Join(ErrNoProviderAccount, why)
		}
		return b, why
	}
	if IsSvcPrincipal(principal) {
		// a service yields a tight pool to people (claude-fleet#4006)
		if choices = e.SvcYield(principal, choices, now); len(choices) == 0 {
			return b, errors.New("the pool is tight: " + principal + " yields every account near its limit to people")
		}
	}
	if provider == Codex {
		b.WorkerID = workerID
		candidate, _ := e.CodexSelect(choices, b, now, false)
		// b may refer to an account removed from the authorized choices.
		choices = []Credential{candidate}
	} else {
		choices = e.ByHeadroom(choices, now)
	}
	pick := SessionBind{WorkerID: workerID, Provider: provider, Owner: choices[0].PrincipalID,
		Account: choices[0].Account, SetBy: "auto"}
	if err == nil { // the bound account went away: re-pick, counted as a rebind
		return e.d.Store.SetSessionBind(pick, now)
	}
	return e.d.Store.PickSessionBind(pick, now)
}

func credIn(cs []Credential, owner, account string) bool {
	for _, c := range cs {
		if c.PrincipalID == owner && c.Account == account {
			return true
		}
	}
	return false
}

// SvcYield is choices less every account a service should leave to people:
// at its limit, or with a latest reading at or past the yield threshold.
func (e embedded) SvcYield(principal string, choices []Credential, now time.Time) []Credential {
	body, _, _ := e.d.Policies.Policy(SvcYieldKey(principal))
	pct := svcYieldPct(body)
	var out []Credential
	for _, c := range choices {
		if e.AtLimit(c, now) != "" || e.Peak(c, now) >= pct {
			continue
		}
		out = append(out, c)
	}
	return out
}

// AtLimit says why one account is known to be at its limit, or "".
func (e embedded) AtLimit(c Credential, now time.Time) string {
	if !e.On() {
		return ""
	}
	if c.Provider == Codex {
		q := e.CodexQuotaFor(c, now)
		if q.State == "limited" {
			return q.Reason
		}
		return ""
	}
	if e.d.Limits.Limited(c.Provider, c.PrincipalID, e.CredentialID(c), now) {
		return "429"
	}
	snap := e.d.Hub.LimitsSnapshot(c)
	if snap == nil {
		return ""
	}
	full := func(pct float64, reset *time.Time) bool {
		return pct >= 100 && (reset == nil || reset.After(now))
	}
	switch {
	case full(snap.SevenDay.Utilization, snap.SevenDay.ResetsAt):
		return "7d"
	case full(snap.FiveHour.Utilization, snap.FiveHour.ResetsAt):
		return "5h"
	}
	return ""
}

// Peak is the fuller of one account's two windows on its latest reading, in
// percent — a window already reset reads 0; no reading is 0.
func (e embedded) Peak(c Credential, now time.Time) float64 {
	snap := e.d.Hub.LimitsSnapshot(c)
	if snap == nil {
		return 0
	}
	peak := 0.0
	for _, w := range []struct {
		pct   float64
		reset *time.Time
	}{{snap.FiveHour.Utilization, snap.FiveHour.ResetsAt}, {snap.SevenDay.Utilization, snap.SevenDay.ResetsAt}} {
		if (w.reset == nil || w.reset.After(now)) && w.pct > peak {
			peak = w.pct
		}
	}
	return peak
}

// ByHeadroom is choices with every account known to be at its limit moved
// after the rest, each part in its own order; all full ⇒ choices unchanged.
func (e embedded) ByHeadroom(choices []Credential, now time.Time) []Credential {
	var open, full []Credential
	for _, c := range choices {
		if e.AtLimit(c, now) != "" {
			full = append(full, c)
		} else {
			open = append(open, c)
		}
	}
	return append(open, full...)
}

// LeaseIdentified is a lease and the identity of the credential it came
// from. A lease can race an operator replacing a label: the new identity is
// never attached to the old token; the caller resolves again instead.
func (e embedded) LeaseIdentified(ctx context.Context, owner, provider, account string) (Access, string, error) {
	before, err := e.d.Store.Credential(owner, provider, account)
	if err != nil {
		return Access{}, "", err
	}
	if before == nil {
		return Access{}, "", ErrNoCredential
	}
	id := e.CredentialID(*before)
	acc, err := e.Lease(ctx, owner, provider, account)
	if err != nil {
		return acc, "", err
	}
	after, err := e.d.Store.Credential(owner, provider, account)
	if err != nil {
		return Access{}, "", err
	}
	if after == nil || id != e.CredentialID(*after) {
		return Access{}, "", errors.New("credential changed while leasing; retry")
	}
	return acc, id, nil
}
