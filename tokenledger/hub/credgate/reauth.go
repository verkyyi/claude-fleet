package credgate

import (
	"strings"
	"time"
)

// The login flows' core half (§2.16, P1 ③b): a source's «needs a new login»
// mark — set when the quota reader is refused in a row, lifted when a read
// proves it wrong — and the one-time state a browser login spends. Moved
// from hub/api (pool_reauth.go, admin_subs.go). The hub keeps the words: the
// log lines, the notices, the broadcast and the console's banner.

// MarkReauth marks (owner, provider, account) as needing a new login, unless
// it is gone, already marked, the vault is off, or its identity is no longer
// credentialID (the read that was refused was of another credential). An
// OAuth source's cached access is dropped with the mark — it is what was
// refused — so the next read refreshes instead. One audit row (action
// reauth, on endpointID) records why. marked false with a nil error = there
// was nothing to mark; an error = the mark could not be written.
func (e embedded) MarkReauth(owner, provider, account, credentialID, why, endpointID string, at time.Time) (bool, error) {
	c, err := e.d.Store.Credential(owner, provider, account)
	if err != nil || c == nil || c.ReauthRequired || !e.On() || e.CredentialID(*c) != credentialID {
		return false, nil
	}
	if err := e.d.Store.MarkReauthRequired(owner, provider, account, why, c.Kind != KindSetupToken && c.Kind != KindAPIKey, at); err != nil {
		return false, err
	}
	_ = e.d.Store.AddCredAudit(CredAudit{At: at, Action: CredReauth, PrincipalID: owner, Provider: provider,
		Account: account, EndpointID: endpointID, Detail: why})
	return true, nil
}

// LiftReauth lifts a mark a good read proved wrong: a setup token's or an API
// key's (the read used the stored secret itself), or one the quota reader
// set. A refresh token the provider refused stays marked until a new login
// is stored. One audit row (detail) records it; true when this call lifted it.
func (e embedded) LiftReauth(owner, provider, account, endpointID, detail string, at time.Time) bool {
	c, err := e.d.Store.Credential(owner, provider, account)
	if err != nil || c == nil || !c.ReauthRequired {
		return false
	}
	if c.Kind != KindSetupToken && c.Kind != KindAPIKey && !strings.HasPrefix(c.RefreshError, QuotaReauthPrefix) {
		return false
	}
	cleared, err := e.d.Store.ClearReauthRequired(owner, provider, account, at)
	if err != nil || !cleared {
		return false
	}
	_ = e.d.Store.AddCredAudit(CredAudit{At: at, Action: CredReauth, PrincipalID: owner, Provider: provider,
		Account: account, EndpointID: endpointID, Detail: detail})
	return true
}

// SpendLoginState spends a browser login's one-time state: true the first
// time it is spent before expires, false after.
func (e embedded) SpendLoginState(nonce string, expires, now time.Time) (bool, error) {
	return e.d.Store.SpendPoolLogin(nonce, expires, now)
}
