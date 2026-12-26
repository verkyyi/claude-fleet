package credgate

import (
	"context"
	"errors"
	"log"
	"net/http"
	"sort"
	"strings"
	"time"
)

// Custody and a machine's lease (docs/dev/CRED-GATEWAY.md §2.9, §2.15), moved
// from hub/api's fleet_creds.go in P1 ③b: the sources' rows, the revocations,
// the audit, and the lease a trusted machine's proxy is handed.
//
// What stays the hub's: who the node is, its trust, whether the login only
// coordinates and whether it is credential-separated — the hub judges each and
// refuses before it asks; what it hands the core is the claims (Sub, Machine,
// Endpoint, OSUser, Trust, Separated). The core holds itself to them: a lease
// asked for an untrusted or unseparated login is refused here as well.

// ListSources is principal's rows ("" = every row), as the store keeps them.
func (e embedded) ListSources(principal string) ([]Credential, error) {
	return e.d.Store.Credentials(principal)
}

// Source is one row; ErrNoCredential when there is none.
func (e embedded) Source(owner, provider, account string) (*Credential, error) {
	return e.d.Store.Credential(owner, provider, account)
}

// BedrockSources is the Bedrock fallback's keys (metadata only).
func (e embedded) BedrockSources() ([]Credential, error) { return e.d.Store.BedrockCredentials() }

// DeleteSource removes one row; ErrNoCredential when there is none.
func (e embedded) DeleteSource(owner, provider, account string) error {
	return e.d.Store.DeleteCredential(owner, provider, account)
}

// SetSourceClass records what a row is (subscription · api); "" clears it.
func (e embedded) SetSourceClass(owner, provider, account, class string, now time.Time) error {
	return e.d.Store.SetCredentialSource(owner, provider, account, class, now)
}

// Revoked is the revocation that holds for principal on machine (either may
// be ""), or nil.
func (e embedded) Revoked(machine, principal string) (*CredRevocation, error) {
	return e.d.Store.RevokedFor(machine, principal)
}

// Revocations is every standing revocation.
func (e embedded) Revocations() ([]CredRevocation, error) { return e.d.Store.Revocations() }

// Revoke revokes a machine, a person, or a person on a machine.
func (e embedded) Revoke(machine, principal, reason string, now time.Time) error {
	return e.d.Store.Revoke(machine, principal, reason, now)
}

// Unrevoke lifts one; false when there was none.
func (e embedded) Unrevoke(machine, principal string) (bool, error) {
	return e.d.Store.Unrevoke(machine, principal)
}

// Audit writes one row of the core's audit (fleet_cred_audit).
func (e embedded) Audit(a CredAudit) error { return e.d.Store.AddCredAudit(a) }

// AuditLog is the audit, newest first.
func (e embedded) AuditLog(principal string, limit int) ([]CredAudit, error) {
	return e.d.Store.CredAuditLog(principal, limit)
}

// RevokedLine is a revocation as a lease refusal says it (fleet_creds.go's
// words, unchanged).
func RevokedLine(rev *CredRevocation) string {
	what := "this machine"
	switch {
	case rev.Hostname != "" && rev.PrincipalID != "":
		what = "this person on this machine"
	case rev.Hostname == "":
		what = "this person"
	}
	line := what + " was revoked at " + rev.RevokedAt.Format(time.RFC3339)
	if rev.Reason != "" {
		line += " (" + rev.Reason + ")"
	}
	return line
}

// ValidAccountLabel is the shape a node can safely turn into a file name in
// its accounts directory: 1-64 of [A-Za-z0-9._-], not starting with '.'.
func ValidAccountLabel(s string) bool {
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

// PoolPausedPrefix makes pool.paused.<account>: a pool account an admin paused
// ("on", claude-fleet#1990).
const PoolPausedPrefix = "pool.paused."

// PausedPoolAccounts is every pool account an admin paused, sorted, from a map
// holding (at least) the pool.paused. keys.
func PausedPoolAccounts(policies map[string]string) []string {
	out := []string{}
	for k, v := range policies {
		if acct, ok := strings.CutPrefix(k, PoolPausedPrefix); ok && ValidAccountLabel(acct) && strings.EqualFold(v, "on") {
			out = append(out, acct)
		}
	}
	sort.Strings(out)
	return out
}

// NodeCredential is one leased credential in a machine's answer (the wire of
// POST /v1/node/credentials). Pool marks a shared-pool account (not the
// person's own); Kind says what was issued — a setup_token is handed down as
// is and runs out at ExpiresAt for good. A leased Claude credential always
// states ExpiresAt (a node files none without it): a setup token stored with
// no end states the lease's own (setupLeaseEnd).
type NodeCredential struct {
	Provider string `json:"provider"`
	Account  string `json:"account"`
	Kind     string `json:"kind,omitempty"`
	Pool     bool   `json:"pool,omitempty"`
	// Paused: an admin paused this pool account (pool.paused.<account>,
	// claude-fleet#1990). It is still leased, so a session already on it
	// finishes; a node starts no new session on it.
	Paused    bool       `json:"paused,omitempty"`
	ExpiresAt *time.Time `json:"expires_at,omitempty"`
	Access    *Access    `json:"access,omitempty"`
	Error     string     `json:"error,omitempty"`
	// State is CredStateReauth when nothing is leased because the account
	// needs a new login (claude-fleet#2007); "" otherwise.
	State string `json:"state,omitempty"`
}

// CredStateReauth is NodeCredential.State for an account the provider has
// refused (Credential.ReauthRequired): log in again and store it.
const CredStateReauth = "reauth_required"

// UpstreamRejected names one refused access token — by its fingerprint
// (AccessFingerprint), never the token — for one leased account.
type UpstreamRejected struct {
	Provider    string     `json:"provider"`
	Account     string     `json:"account"`
	Fingerprint string     `json:"fingerprint"`
	Error       string     `json:"error,omitempty"`
	At          *time.Time `json:"at,omitempty"`
}

// MachineLease is a machine's lease: what it is handed, and what it must drop.
type MachineLease struct {
	Credentials []NodeCredential
	Withdrawn   []NodeCredential
}

// Lease refusals the core answers itself (the hub refuses each first; these
// hold a remote core to the claims).
const (
	RefuseUntrusted    = "untrusted_node"
	RefuseNotSeparated = "not_separated"
)

// LeaseForMachine is the lease of one trusted, separated login (§2.9): the
// person's own rows and the pool, narrowed by the source policy, ordered,
// one per credential identity, withdrawn entirely when the machine's policy
// leaves the person out; then the refused tokens are dropped and every row is
// leased. Every decision is an audit row. cl names the person (Sub), the
// machine and login, and their trust; rejected are the access tokens the
// upstream refused since the last lease.
//
// Embedded this is fleet_creds.go's body after its gates, unchanged; the hub
// has already refused an untrusted, unseparated, revoked or compute-off login.
func (e embedded) LeaseForMachine(ctx context.Context, cl Claims, rejected []UpstreamRejected) (MachineLease, error) {
	principal, host, osUser, ep := cl.Sub, cl.Machine, cl.OSUser, cl.Endpoint
	deny := func(why, detail string) {
		if err := e.d.Store.AddCredAudit(CredAudit{Action: CredDeny, PrincipalID: principal,
			Hostname: host, OSUser: osUser, EndpointID: ep, Detail: why + ": " + detail}); err != nil {
			log.Printf("credentials: audit deny for %s@%s: %v", osUser, host, err)
		}
	}
	switch {
	case cl.Trust != Trusted:
		deny(RefuseUntrusted, "the lease's claims are not trusted")
		return MachineLease{}, refuse(http.StatusForbidden, RefuseUntrusted, "the lease's claims are not trusted")
	case !cl.Separated:
		deny(RefuseNotSeparated, "the lease's claims are not credential-separated")
		return MachineLease{}, refuse(http.StatusForbidden, RefuseNotSeparated, "the lease's claims are not credential-separated")
	}
	if rev, err := e.d.Store.RevokedFor(host, principal); err != nil {
		return MachineLease{}, err
	} else if rev != nil {
		deny(RefuseRevoked, RevokedLine(rev))
		return MachineLease{}, refuse(http.StatusForbidden, RefuseRevoked, RevokedLine(rev))
	}

	creds, err := e.d.Store.Credentials(principal)
	if err != nil {
		return MachineLease{}, err
	}
	pool, err := e.d.Store.Credentials(PoolPrincipal)
	if err != nil {
		return MachineLease{}, err
	}
	creds = append(creds, pool...)
	// A DeepSeek API key (task J7BN, P0) is central only: the cluster
	// credential proxy is handed it per request, a machine never holds it.
	creds = CentralOnlyOut(creds)
	// A central-route machine (Claims.LeaseProviders) is leased only those
	// providers: nothing else is leased, refreshed or audited as issued.
	creds = LeaseProvidersOnly(creds, cl.LeaseProviders)
	// Subscription allowlists (claude-fleet#3043): this machine's ∩ this
	// person's. A policy that cannot be read refuses the lease rather than
	// reading as no restriction.
	pol, err := e.d.Hub.SourcePolicy(ep, principal)
	if err != nil {
		return MachineLease{}, err
	}
	var out MachineLease
	if pol.Restricted() {
		kept := creds[:0:0]
		for _, c := range creds {
			uuid, why := e.Verdict(c, pol)
			if why == "" {
				kept = append(kept, c)
				continue
			}
			isPool := c.PrincipalID == PoolPrincipal
			out.Withdrawn = append(out.Withdrawn, NodeCredential{Provider: c.Provider, Account: c.Account, Kind: c.Kind, Pool: isPool, Error: why})
			detail := "policy: " + why
			if isPool {
				detail = "pool · " + detail
			}
			if uuid != "" {
				detail += " (account_uuid=" + uuid + ")"
			}
			if err := e.d.Store.AddCredAudit(CredAudit{Action: CredDeny, PrincipalID: principal, Provider: c.Provider,
				Account: c.Account, Hostname: host, OSUser: osUser, EndpointID: ep, Detail: detail}); err != nil {
				log.Printf("credentials: audit policy deny for %s@%s: %v", osUser, host, err)
			}
		}
		creds = kept
	}
	creds = pol.Pools.Order(creds) // own → organization → platform (task PNWW)
	// A node's local pool must not count or refresh token aliases twice.
	// Explicitly withdraw the redundant names so an older local copy is removed.
	seenIDs := map[string]bool{}
	unique := make([]Credential, 0, len(creds))
	for _, c := range creds {
		id := e.v.CredentialID(c)
		if id != "" && seenIDs[id] {
			out.Withdrawn = append(out.Withdrawn, NodeCredential{Provider: c.Provider, Account: c.Account, Kind: c.Kind, Pool: c.PrincipalID == PoolPrincipal, Error: "duplicate credential alias"})
			continue
		}
		seenIDs[id] = true
		unique = append(unique, c)
	}
	creds = unique
	// Machine allowlists (claude-fleet#3824): a person this machine is not
	// open to leases nothing here, and every copy the node holds is withdrawn
	// — the login itself stays as it is.
	mwhy, err := e.d.Hub.MachineDenied(ep, host, principal)
	if err != nil {
		return MachineLease{}, err
	}
	if mwhy != "" {
		for _, c := range creds {
			isPool := c.PrincipalID == PoolPrincipal
			out.Withdrawn = append(out.Withdrawn, NodeCredential{Provider: c.Provider, Account: c.Account, Kind: c.Kind, Pool: isPool, Error: MachineDisabledWord + "：" + mwhy})
		}
		if err := e.d.Store.AddCredAudit(CredAudit{Action: CredDeny, PrincipalID: principal,
			Hostname: host, OSUser: osUser, EndpointID: ep, Detail: "machine policy: " + mwhy}); err != nil {
			log.Printf("credentials: audit machine deny for %s@%s: %v", osUser, host, err)
		}
		creds = nil
	}
	// A read that fails pauses nothing, as the settings read it replaces.
	poolPaused, _ := e.d.Policies.Policies(PoolPausedPrefix)
	ownPaused, _ := e.d.Policies.Policies(OwnPausedPrefix)
	paused := map[string]bool{}
	for _, a := range PausedPoolAccounts(poolPaused) {
		paused[a] = true
	}
	// Refusals first, so the lease below already answers with what replaced
	// the refused token. Only a row this login may lease can be named.
	for _, rj := range rejected {
		for _, c := range creds {
			if c.Provider != rj.Provider || c.Account != rj.Account {
				continue
			}
			if _, err := e.v.RejectUpstream(c.PrincipalID, c.Provider, c.Account, rj.Fingerprint, rj.Error, osUser+"@"+host); err != nil {
				log.Printf("credentials: upstream rejection of %s/%s from %s@%s: %v", c.Provider, c.Account, osUser, host, err)
			}
		}
	}
	out.Credentials = []NodeCredential{}
	for _, c := range creds {
		isPool := c.PrincipalID == PoolPrincipal
		nc := NodeCredential{Provider: c.Provider, Account: c.Account, Kind: c.Kind, Pool: isPool,
			Paused: isPool && (paused[c.Account] || e.v.UpstreamPaused(c)) || OwnPaused(ownPaused, c)} // a member's own, paused by them (#4035); a borrowed one the upstream paused (#5846)
		// The row is sealed to ITS principal — "pool" for a pool row — while
		// the audit names the person who leased it.
		acc, err := e.v.Lease(ctx, c.PrincipalID, c.Provider, c.Account)
		audit := CredAudit{PrincipalID: principal, Provider: c.Provider, Account: c.Account,
			Hostname: host, OSUser: osUser, EndpointID: ep}
		if isPool {
			audit.Detail = "pool"
		}
		if err != nil {
			nc.Error = err.Error()
			if errors.Is(err, ErrReauthRequired) {
				nc.State = CredStateReauth
			}
			audit.Action, audit.Detail = CredDeny, "lease failed: "+err.Error()
			if isPool {
				audit.Detail = "pool · " + audit.Detail
			}
		} else {
			a := acc
			nc.Access, nc.ExpiresAt = &a, acc.ExpiresAt
			if nc.ExpiresAt == nil && c.Provider == Claude && c.Kind == KindSetupToken {
				nc.ExpiresAt = e.setupLeaseEnd()
			}
			audit.Action, audit.ExpiresAt = CredIssue, acc.ExpiresAt
		}
		if err := e.d.Store.AddCredAudit(audit); err != nil {
			log.Printf("credentials: audit %s for %s@%s: %v", audit.Action, osUser, host, err)
		}
		out.Credentials = append(out.Credentials, nc)
	}
	return out, nil
}

// setupLeaseEnd is the end a machine's lease states for a Claude setup token
// stored with no expires_at (an operator's put that states none; a token
// connected before ConnectedSetupToken). The hub does not know when such a
// token ends, and a node files a Claude credential only with an end (the
// agent's writeClaudeCred, the machine's pool sync) — a lease without one
// left the account off every direct-route machine. So the lease states the
// latest the token can end: one SetupTokenLife from this lease, moved on by
// every lease. It is a term of the lease, not a fact about the token:
//
//   - nothing a node reads calls a token the hub still leases expired or
//     expiring, and the node's next lease stays on its own clock (the end is
//     never inside the agent's renew lead). A machine's shared pool files a
//     token once, under the token's own key, so its file keeps the end of
//     the first lease that filed it — still on or after the token's real
//     end, which is all a reader of that file relies on;
//   - the row, the audit and the pool manifest keep saying what the hub
//     knows — no end — so no reminder starts from a guess;
//   - a token that dies sooner is refused upstream and marked
//     reauth_required like any setup token, and this lease then answers the
//     row with that state and no access: the vault never reads this end.
//
// Not derived from the row's times: created_at survives a replaced secret
// (PutCredential keeps it) and updated_at moves with every plan, source or
// reauth write, so neither is when THIS token was stored — an end computed
// from them could land before the real one.
func (e embedded) setupLeaseEnd() *time.Time {
	end := e.loginNow().Add(SetupTokenLife).UTC().Truncate(time.Second)
	return &end
}

// CentralOnlyOut drops the rows no machine may lease: DeepSeek API keys
// (task J7BN, P0) live only behind the cluster credential proxy.
func CentralOnlyOut(creds []Credential) []Credential {
	out := creds[:0:0]
	for _, c := range creds {
		if c.Provider != DeepSeek {
			out = append(out, c)
		}
	}
	return out
}

// LeaseProvidersOnly keeps the rows of the named providers; none named keeps
// every row (the lease as before).
func LeaseProvidersOnly(creds []Credential, providers []string) []Credential {
	if len(providers) == 0 {
		return creds
	}
	out := creds[:0:0]
	for _, c := range creds {
		for _, p := range providers {
			if c.Provider == p {
				out = append(out, c)
				break
			}
		}
	}
	return out
}
