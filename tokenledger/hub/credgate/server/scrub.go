package server

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"sync"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// Error text stays on the core (CRED-GATEWAY.md §7 ⑤b). A caller — the hub,
// the proxy, a service — reads a code and a fixed word; an error's own text,
// a provider's answer and the KMS's words go to this core's log only, on a
// line named by a reference the answer carries too.
//
// The texts come from three places, each wrapped once where the core gets
// them, so that no answer the core composes can carry one: its storage
// (scrubbedStore, every method generated — scrubstore_gen.go), a provider's
// token endpoint (scrubbedRefresher) and the vault's lock (lockWord). What
// crosses as an error goes through credgate.EncodeError with s.keep.

// storeDeps is the core's storage as its routes reach it.
type storeDeps interface {
	credgate.Store
	credgate.Readings
	credgate.LimitsReader
}

var _ storeDeps = (*store.Store)(nil)

// newRef is a log line's reference: 8 random hex characters.
func newRef() string {
	var b [4]byte
	_, _ = rand.Read(b[:])
	return hex.EncodeToString(b[:])
}

// errLine is err's own text as one line of the core's log (oneLine) — the
// one place an error's text is read, and it goes to the log only.
func errLine(err error) string { return oneLine(err.Error()) }

// keep logs err's own text under a new reference and answers it.
func (s *Server) keep(err error) string {
	ref := newRef()
	s.cfg.Logf("credgate: ref=%s %s", ref, errLine(err))
	return ref
}

// opaque is err with its own text kept here: a fixed sentinel as it is,
// anything else a credgate.Opaque under word (errors.Is / As still reach it).
func (s *Server) opaque(word, what string, err error) error {
	if err == nil || credgate.IsFixedSentinel(err) {
		return err
	}
	var o *credgate.Opaque
	if errors.As(err, &o) && err.Error() == o.Error() {
		return err // already kept
	}
	ref := newRef()
	s.cfg.Logf("credgate: ref=%s %s: %s", ref, what, errLine(err))
	return &credgate.Opaque{Word: word, Ref: ref, Err: err}
}

// scrubbedStore is the core's storage with every error's text kept on the
// core (scrubstore_gen.go holds a method per storeDeps method).
type scrubbedStore struct {
	in storeDeps
	s  *Server
}

func (w *scrubbedStore) err(method string, err error) error {
	return w.s.opaque(credgate.StorageWord, "storage "+method, err)
}

// scrubbedRefresher is a provider's token endpoint with its answers kept on
// the core: a refusal keeps its status and code (what the vault decides by),
// its body becomes a reference; any other error a credgate.Opaque.
type scrubbedRefresher struct {
	in credvault.Refresher
	s  *Server
}

func (r scrubbedRefresher) Refresh(ctx context.Context, provider string, sec credvault.Secret) (credvault.Access, credvault.Secret, error) {
	acc, next, err := r.in.Refresh(ctx, provider, sec)
	if err == nil {
		return acc, next, nil
	}
	var pr *credvault.ProviderRefusal
	if errors.As(err, &pr) {
		ref := r.s.keep(err)
		return acc, next, &credvault.ProviderRefusal{Status: pr.Status, Code: pr.Code, Body: "ref " + ref}
	}
	return acc, next, r.s.opaque(credgate.UpstreamWord, "upstream refresh", err)
}

// lockWords keeps one reference per lock reason, so a lock asked about on
// every request is logged once.
type lockWords struct {
	mu   sync.Mutex
	refs map[string]string
}

// lockWord is the lock's reason as every caller reads it (⑤b): LockedWord
// and a reference; the reason itself — the KMS's own words — logged once.
func (s *Server) lockWord(ls *credgate.LockState) *credgate.LockState {
	if ls == nil {
		return nil
	}
	s.locks.mu.Lock()
	ref, ok := s.locks.refs[ls.Reason]
	if !ok {
		if s.locks.refs == nil || len(s.locks.refs) > 64 {
			s.locks.refs = map[string]string{}
		}
		ref = newRef()
		s.locks.refs[ls.Reason] = ref
	}
	s.locks.mu.Unlock()
	if !ok {
		s.cfg.Logf("credgate: ref=%s the vault is locked: %s", ref, oneLine(ls.Reason))
	}
	return &credgate.LockState{Reason: LockedWord + " (ref " + ref + ")", Since: ls.Since}
}
