package credvault

import (
	"context"
	"errors"
	"fmt"
	"log"
	"time"
)

// ErrRotatedUnsaved: a refresh token was refreshed (the provider rotated it)
// but the rotated secret could not be stored after every retry — the pasted
// token is spent and the new one is gone; the account must be signed in
// again. Logged once, never with the token.
var ErrRotatedUnsaved = errors.New("the refresh token was rotated but the new one could not be saved; sign the account in again")

// PutRefreshed's clock: each cross-replica lock waits putLockWait, the
// refresh refreshCallMax; the rotated secret is stored in putRetries tries,
// putRetryWait the first wait between them (doubling).
var (
	// all of it inside the hub's 30 s for a long route (credgate.Remote's
	// LongTimeout): two lock waits + the refresh + the retries < 27 s, so a
	// put the core finished is never answered to the hub as timed out
	putLockWait    = 3 * time.Second
	refreshCallMax = 20 * time.Second
	putRetries     = 3
	putRetryWait   = 250 * time.Millisecond
)

// PutRefreshed is Put for a pasted refresh token that must be proven first
// (credgate's PutChecked, §5.8 P2b review): the refresh runs under the same
// locks a lease's refresh takes — the token's identity and the row, across
// replicas when CrossLock is set — so no lease of this vault refreshes the
// same token alongside it (two refreshes of one refresh token read as reuse
// and the provider revokes the family):
//
//   - a token this principal already stores (under any label) is not
//     refreshed again: the vault's leases already prove and rotate it; it is
//     stored as Put stores it (rotated false). One a stored row began from
//     and has rotated since (a lease's refresh, perhaps while this put waited
//     for the lock) is spent: neither refreshed nor stored (rotated false);
//   - otherwise it is refreshed once and the rotated secret stored, retried
//     putRetries times off the caller's cancel (the pasted token is spent the
//     moment the provider answers) — ErrRotatedUnsaved when every try failed;
//   - a refresh that fails stores nothing and returns the Refresher's error.
//
// fill completes the rotated secret before it is stored (a Codex account id
// from its id_token); it may be nil.
func (v *Vault) PutRefreshed(ctx context.Context, principal, provider, account string, s Secret, fill func(*Secret)) (rotated bool, err error) {
	if err := s.Validate(provider); err != nil {
		return false, err
	}
	if s.RefreshToken == "" || s.SetupToken != "" || s.Remote != nil || s.Upstream != "" {
		return false, v.Put(principal, provider, account, s)
	}
	if v.Refresher == nil {
		return false, fmt.Errorf("%w: no refresher", ErrRefreshFailed)
	}
	sl, err := v.sealer()
	if err != nil {
		return false, err
	}
	identity := credentialID(principal, provider, s)
	il := v.lock(principal, provider, "\x00identity:"+identity)
	il.Lock()
	defer il.Unlock()
	rl := v.lock(principal, provider, account)
	rl.Lock()
	defer rl.Unlock()
	if v.CrossLock != nil {
		ictx, icancel := context.WithTimeout(ctx, putLockWait)
		iunlock, ierr := v.CrossLock(ictx, "credential-identity/"+principal+"/"+provider+"/"+identity)
		icancel()
		if ierr != nil {
			return false, ierr
		}
		defer iunlock()
		lctx, cancel := context.WithTimeout(ctx, putLockWait)
		unlock, err := v.CrossLock(lctx, principal+"/"+provider+"/"+account)
		cancel()
		if err != nil {
			return false, fmt.Errorf("credential lock across replicas: %w", err)
		}
		defer unlock()
	}
	current, spent, err := v.holdsRefreshToken(sl, principal, provider, s.RefreshToken, identity)
	if err != nil {
		return false, err
	}
	switch {
	case current:
		return false, v.putLocked(sl, principal, provider, account, s)
	case spent:
		// the token a stored row began from, rotated since (its lease
		// refreshed it, perhaps while this put waited for the lock): spent —
		// refreshing it again reads as reuse, storing it stores a dead one.
		// The row holds its successor; nothing to do.
		log.Printf("credvault: %s/%s/%s: the pasted refresh token is one a stored credential already rotated — kept the stored one", principal, provider, account)
		return false, nil
	}
	// the hub giving up must not cut a refresh the provider may already have
	// answered (rotating the token): the refresh has its own clock
	rctx, rcancel := context.WithTimeout(context.WithoutCancel(ctx), refreshCallMax)
	_, next, _, err := v.refresh(rctx, provider, s)
	rcancel()
	if err != nil {
		return false, err
	}
	if next.RefreshToken == "" {
		next.RefreshToken = s.RefreshToken
	}
	if fill != nil {
		fill(&next)
	}
	wait := putRetryWait
	for try := 1; ; try++ {
		if err = v.putLocked(sl, principal, provider, account, next); err == nil {
			return true, nil
		}
		if try >= putRetries {
			break
		}
		time.Sleep(wait) // not ctx: the pasted token is spent already
		wait *= 2
	}
	log.Printf("credvault: %s/%s/%s: the refreshed token could not be saved after %d tries: %v — the account must be signed in again",
		principal, provider, account, putRetries, err)
	return true, fmt.Errorf("%w: %v", ErrRotatedUnsaved, err)
}

// holdsRefreshToken: some row of principal's for provider stores token
// (current), or began from it and has rotated it since (spent: the row's
// identity, which a refresh keeps, is the token's).
func (v *Vault) holdsRefreshToken(sl *Sealer, principal, provider, token, identity string) (current, spent bool, err error) {
	rows, err := v.Store.Credentials(principal)
	if err != nil {
		return false, false, err
	}
	for _, c := range rows {
		if c.Provider != provider {
			continue
		}
		var old Secret
		if err := sl.Open(c.SecretSealed, &old, principal, provider, c.Account, "secret"); err != nil {
			continue // a row this key cannot open is not this token
		}
		if old.RefreshToken == token {
			return true, false, nil
		}
		if identity != "" && old.MeterID == identity {
			spent = true
		}
	}
	return false, spent, nil
}
