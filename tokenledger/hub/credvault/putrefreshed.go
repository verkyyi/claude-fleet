package credvault

import (
	"context"
	"errors"
	"fmt"
	"log"
	"sync"
	"time"
)

// ErrRotatedUnsaved: a refresh token was refreshed (the provider rotated it)
// but the rotated secret could not be stored after every retry — the pasted
// token is spent and the new one is gone; the account must be signed in
// again. Logged once, never with the token.
var ErrRotatedUnsaved = errors.New("the refresh token was rotated but the new one could not be saved; sign the account in again")

// ErrTokenSpent: the pasted refresh token is one a stored row of the same
// principal began from and has rotated since (a lease refreshed it) — it is
// dead at the provider. Neither refreshed nor stored; the row keeps its
// successor. The caller refuses the put (credgate: 409 token_spent).
var ErrTokenSpent = errors.New("this refresh token was already rotated by a stored credential; nothing was saved")

// ErrPutNotStarted wraps every failure before the refresh — a lock not had
// in time, the store not read, a stored row this key cannot open: the pasted
// token was not used and nothing changed, so the put may simply be retried
// (credgate: 503 store_failed, never 502 "could not be checked").
var ErrPutNotStarted = errors.New("the put did not start; the token was not used")

// PutRefreshed's clock: every lock it takes — the two in-process mutexes and
// the two cross-replica ones — shares ONE putLockWait from the call's start,
// the refresh refreshCallMax; the rotated secret is stored in putRetries
// tries, putRetryWait the first wait between them (doubling).
var (
	// all of it inside the hub's 30 s for a long route (credgate.Remote's
	// LongTimeout): the locks (3 s) + the refresh (20 s) + the retries'
	// waits (0.75 s) + four store calls < 27 s, so a put the core finished is
	// never answered to the hub as timed out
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
//     for the lock) is spent: neither refreshed nor stored, ErrTokenSpent;
//   - a failure before the refresh (a lock not had within putLockWait, the
//     store not read, a stored row of the principal this key cannot open —
//     the same rule putLocked keeps, checked BEFORE the token is used) is
//     ErrPutNotStarted: nothing used, nothing changed;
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
	deadline := time.Now().Add(putLockWait)
	il := v.lock(principal, provider, "\x00identity:"+identity)
	if !lockBy(ctx, il, deadline) {
		return false, fmt.Errorf("%w: the credential is busy (another refresh or put holds it)", ErrPutNotStarted)
	}
	defer il.Unlock()
	rl := v.lock(principal, provider, account)
	if !lockBy(ctx, rl, deadline) {
		return false, fmt.Errorf("%w: the credential is busy (another refresh or put holds it)", ErrPutNotStarted)
	}
	defer rl.Unlock()
	if v.CrossLock != nil {
		ictx, icancel := context.WithDeadline(ctx, deadline)
		iunlock, ierr := v.CrossLock(ictx, "credential-identity/"+principal+"/"+provider+"/"+identity)
		icancel()
		if ierr != nil {
			return false, fmt.Errorf("%w: credential identity lock across replicas: %v", ErrPutNotStarted, ierr)
		}
		defer iunlock()
		lctx, cancel := context.WithDeadline(ctx, deadline)
		unlock, err := v.CrossLock(lctx, principal+"/"+provider+"/"+account)
		cancel()
		if err != nil {
			return false, fmt.Errorf("%w: credential lock across replicas: %v", ErrPutNotStarted, err)
		}
		defer unlock()
	}
	current, spent, err := v.holdsRefreshToken(sl, principal, provider, s.RefreshToken, identity)
	if err != nil {
		return false, fmt.Errorf("%w: %v", ErrPutNotStarted, err)
	}
	switch {
	case current:
		return false, v.putLocked(sl, principal, provider, account, s)
	case spent:
		// the token a stored row began from, rotated since (its lease
		// refreshed it, perhaps while this put waited for the lock): spent —
		// refreshing it again reads as reuse, storing it stores a dead one.
		// The row holds its successor; the put is refused, not answered as
		// stored.
		log.Printf("credvault: %s/%s/%s: the pasted refresh token is one a stored credential already rotated — refused, kept the stored one", principal, provider, account)
		return false, ErrTokenSpent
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
		// the row keeps the pasted token's identity (a lease's refresh keeps
		// its row's): pasted again later, it reads as spent, not new
		if err = v.putLockedAs(sl, principal, provider, account, next, identity); err == nil {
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
// identity, which a refresh keeps, is the token's). A row it cannot open is
// an error, as it is to putLocked's own scan — found here, before the
// refresh, so the pasted token is never spent on a put that cannot store.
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
			return false, false, fmt.Errorf("a stored %s credential (%s) cannot be opened with this key: %w", provider, c.Account, err)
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

// lockBy takes m by deadline (or until ctx ends): false = not had, m not
// held. The in-process locks a lease holds through its own refresh are
// waited for within the put's lock budget, never without end.
func lockBy(ctx context.Context, m *sync.Mutex, deadline time.Time) bool {
	for wait := time.Millisecond; ; {
		if m.TryLock() {
			return true
		}
		if !time.Now().Add(wait).Before(deadline) || ctx.Err() != nil {
			return false
		}
		time.Sleep(wait)
		if wait < 20*time.Millisecond {
			wait *= 2
		}
	}
}
