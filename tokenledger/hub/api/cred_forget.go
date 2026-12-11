package api

import (
	"context"
	"log"
	"sync"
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
// the write that and no more. A call the core did not take is recorded —
// this replica's memory and the shared table every replica reads
// (credgate_forget), as a refusal's clock is — and asked again: every
// credForgetRetryEvery on this replica, and on each replica's pass (another
// replica's, or one from before a restart). A forget of every pass covers
// the single ones asked before it. Past credForgetKeep after the write the
// record goes: the core's cache holds nothing older than that.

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
func (s *Server) credForget(id string) {
	at := time.Now()
	done := make(chan struct{})
	go func() {
		defer close(done)
		if err := s.credForgetCall(id); err != nil {
			s.credForgetFailed(id, at, err)
		}
	}()
	t := time.NewTimer(credForgetWait)
	defer t.Stop()
	select {
	case <-done:
	case <-t.C:
	}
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
	if err := s.Store.CredForgetMark(id, at); err != nil {
		log.Printf("credgate: record the missed ForgetPass of %s: %v (this replica still asks again)", forgetWord(id), err)
	}
	if start {
		go s.credForgetLoop()
	}
}

// credForgetLoop asks again every credForgetRetryEvery while anything is
// pending on this replica.
func (s *Server) credForgetLoop() {
	for {
		time.Sleep(credForgetRetryEvery)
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
	// one read on every pass; a write only when there is something to drop
	if rows, err := s.Store.CredForgetDue(time.Time{}); err != nil {
		log.Printf("credgate: read the missed ForgetPass calls: %v", err)
	} else {
		old := false
		for id, at := range rows {
			if at.Before(cut) {
				old = true
				continue
			}
			if at.After(due[id]) {
				due[id] = at
			}
		}
		if old {
			if err := s.Store.CredForgetPrune(cut); err != nil {
				log.Printf("credgate: prune the missed ForgetPass calls: %v", err)
			}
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
		if err := s.Store.CredForgetClear(id, sent); err != nil {
			log.Printf("credgate: clear the missed ForgetPass of %s: %v", forgetWord(id), err)
		}
		log.Printf("credgate: the core took the ForgetPass of %s it had missed", forgetWord(id))
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	return len(f.pending) > 0
}
