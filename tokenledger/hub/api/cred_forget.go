package api

import (
	"context"
	"log"
	"sync"
	"sync/atomic"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
)

// A remote hub's ForgetPass (L11 of #5896's second review, docs/dev/
// CRED-GATEWAY.md §5.8). The writes that revoke or narrow what a pass may do
// — a person's or a machine's revocation, an organization's budget, the
// policies, a run's end — ask the core to drop the verdicts it cached from
// before (its verify cache, credgate.PassCacheTTL). They used to wait for
// the core's answer: every attempt of the call, about 30 s against a hung
// core, and nothing could cut it short.
//
// Now the call runs on its own clock (credForgetCallTimeout; the process
// stopping cancels it) and the write waits for it at most credForgetWait —
// a core that answers is done within it, as before; one that does not costs
// the write that and no more. That changes round 5's F7 promise («a revoking
// write answers once the core forgot»): on a core slower than credForgetWait
// a revoked pass may still be used until the ForgetPass lands — at most the
// core's cache's life (credgate.PassCacheTTL, 30 s), which is also master's
// worst case. The emergency stop alone still waits for the core
// (credForgetSure, bounded by credForgetCallTimeout).
//
// Before the call it is recorded — this replica's memory and the shared
// table (credgate_forget) — and the record cleared once the core took it, so
// a process killed in between leaves it behind for the next one. A record
// is asked again every credForgetRetryEvery on the replica that made it,
// and after each pass that reached the core on any replica (a good one or
// one with keys an ingress answered). This is best effort beyond the replica
// that made it: another replica's pass comes every CredPushEvery (30 s),
// about the record's whole life. A forget of every pass covers the single
// ones asked before it. Past credForgetKeep after the write the record
// goes: the core's cache holds nothing older than that.

// credForgetWait is how long a write waits for the core's ForgetPass.
const credForgetWait = time.Second

// credForgetCallTimeout bounds one ForgetPass call, all its attempts (a
// variable for the tests).
var credForgetCallTimeout = credPushTimeout

// credForgetRetryEvery is how often a ForgetPass the core missed is asked
// again while one is pending on this replica (a variable for the tests).
var credForgetRetryEvery = 2 * time.Second

// credForgetKeep is how long a missed ForgetPass is worth asking again: the
// core's verify cache keeps a verdict no longer.
const credForgetKeep = credgate.PassCacheTTL

// credForgetState is this replica's ForgetPass calls the core missed.
type credForgetState struct {
	mu      sync.Mutex
	pending map[string]time.Time // pass id ("" = every pass) → the latest write that asked
	looping bool                 // credForgetLoop is running
	retry   sync.Mutex           // one retry at a time (the loop's, a pass's)
}

// credForget is ForgetPass on a remote hub: waits at most credForgetWait.
func (s *Server) credForget(id string) { s.credForgetWithin(id, credForgetWait) }

// credForgetSure is credForget for the emergency stop: it waits for the
// core's answer, all of the call (credForgetCallTimeout) — the stop says it
// stopped only once the core forgot, when the core answers at all. Embedded
// it is the core's own ForgetPass, as before.
// It answers whether the core confirmed (embedded: always).
func (s *Server) credForgetSure(id string) bool {
	if s.CredRemote == nil {
		s.cred().ForgetPass(id)
		return true
	}
	return s.credForgetWithin(id, credForgetCallTimeout+time.Second)
}

// credForgetWithin records the ForgetPass, calls the core on the call's own
// clock, and waits for it at most wait; the record is cleared once the core
// took it. It answers whether the core took it within wait.
func (s *Server) credForgetWithin(id string, wait time.Duration) bool {
	at := time.Now()
	recorded := s.credForgetRecord(id, at)
	done := make(chan struct{})
	var took atomic.Bool
	go func() {
		defer close(done)
		if err := s.credForgetCall(id); err != nil {
			s.credForgetFailed(id, at, err)
			return
		}
		took.Store(true)
		if recorded {
			if err := s.Store.CredForgetClear(id, at); err != nil {
				log.Printf("credgate: clear the ForgetPass of %s: %v", forgetWord(id), err)
			}
		}
	}()
	t := time.NewTimer(wait)
	defer t.Stop()
	select {
	case <-done:
	case <-t.C:
	}
	return took.Load()
}

// credForgetRecord writes the ForgetPass down before it is sent (false: it
// could not be — this replica's memory still asks again on a failure).
func (s *Server) credForgetRecord(id string, at time.Time) bool {
	if err := s.CredRemoteInit(); err != nil {
		log.Printf("credgate: record the ForgetPass of %s: %v", forgetWord(id), err)
		return false
	}
	if err := s.Store.CredForgetMark(id, at); err != nil {
		log.Printf("credgate: record the ForgetPass of %s: %v", forgetWord(id), err)
		return false
	}
	return true
}

// credForgetCall is one ForgetPass call on its own clock.
func (s *Server) credForgetCall(id string) error {
	ctx, cancel := context.WithTimeout(s.credPushed.baseCtx(), credForgetCallTimeout)
	defer cancel()
	return s.CredRemote.Call(ctx, "ForgetPass", nil, []any{id}, nil)
}

func forgetWord(id string) string {
	if id == "" {
		return "every pass"
	}
	return "pass " + id
}

// credForgetFailed records a ForgetPass the core did not take, and starts
// asking again.
func (s *Server) credForgetFailed(id string, at time.Time, err error) {
	log.Printf("WARNING credgate: the core did not take the ForgetPass of %s: %v — asked again for %s", forgetWord(id), err, credForgetKeep)
	f := &s.credForgets
	f.mu.Lock()
	if f.pending == nil {
		f.pending = map[string]time.Time{}
	}
	if at.After(f.pending[id]) {
		f.pending[id] = at
	}
	start := !f.looping
	f.looping = true
	f.mu.Unlock()
	if start {
		go s.credForgetLoop()
	}
}

// credForgetLoop asks again every credForgetRetryEvery while anything is
// pending on this replica.
func (s *Server) credForgetLoop() {
	for {
		select {
		case <-time.After(credForgetRetryEvery):
		case <-s.credPushed.baseCtx().Done(): // the process stopping
			s.credForgets.mu.Lock()
			s.credForgets.looping = false
			s.credForgets.mu.Unlock()
			return
		}
		if s.credForgetRetry() {
			continue
		}
		f := &s.credForgets
		f.mu.Lock()
		if len(f.pending) == 0 {
			f.looping = false
			f.mu.Unlock()
			return
		}
		f.mu.Unlock()
	}
}

// credForgetRetry asks the core again for every ForgetPass missed within
// credForgetKeep — this replica's and the shared record's — and clears what
// it takes. It answers whether any is still pending.
func (s *Server) credForgetRetry() bool {
	f := &s.credForgets
	if !f.retry.TryLock() {
		return true // another retry is running
	}
	defer f.retry.Unlock()
	now := time.Now()
	cut := now.Add(-credForgetKeep)
	due := map[string]time.Time{}
	f.mu.Lock()
	for id, at := range f.pending {
		if at.Before(cut) {
			delete(f.pending, id)
			continue
		}
		due[id] = at
	}
	f.mu.Unlock()
	// one read on every pass; a write only when there is something to drop.
	// rows: the records as they are in the table — cleared by their own
	// (id, at), never by this host's clock against another's
	rows, err := s.Store.CredForgetDue(time.Time{})
	if err != nil {
		log.Printf("credgate: read the missed ForgetPass calls: %v", err)
		rows = nil
	}
	// past credForgetKeep a record is not sent again; it is deleted only
	// past twice that, by this host's clock against the time another host
	// wrote — a clock up to credForgetKeep fast never deletes another
	// replica's record while that replica would still send it (#5916 review
	// L-1)
	gone := now.Add(-2 * credForgetKeep)
	old := false
	for id, at := range rows {
		if at.Before(cut) {
			old = old || at.Before(gone)
			continue
		}
		if at.After(due[id]) {
			due[id] = at
		}
	}
	if old {
		if err := s.Store.CredForgetPrune(gone); err != nil {
			log.Printf("credgate: prune the missed ForgetPass calls: %v", err)
		}
	}
	if len(due) == 0 {
		return false
	}
	ids := make([]string, 0, len(due))
	if _, all := due[""]; all {
		ids = append(ids, "") // every pass: the single ones asked before go with it
	} else {
		for id := range due {
			ids = append(ids, id)
		}
	}
	for _, id := range ids {
		sent := time.Now()
		if err := s.credForgetCall(id); err != nil {
			log.Printf("credgate: the core still does not take the ForgetPass of %s: %v", forgetWord(id), err)
			return true
		}
		f.mu.Lock()
		for pid, at := range f.pending {
			if (id == "" || pid == id) && !at.After(sent) {
				delete(f.pending, pid)
			}
		}
		f.mu.Unlock()
		for pid, at := range rows {
			if id == "" || pid == id {
				if err := s.Store.CredForgetClear(pid, at); err != nil {
					log.Printf("credgate: clear the missed ForgetPass of %s: %v", forgetWord(pid), err)
				}
			}
		}
		log.Printf("credgate: the core took the ForgetPass of %s it had missed", forgetWord(id))
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	return len(f.pending) > 0
}
