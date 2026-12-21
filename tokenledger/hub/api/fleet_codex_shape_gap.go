package api

import (
	"encoding/json"
	"log"
	"slices"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// codex_shape_gap: the credential core sent a Codex request out on its
// conversation's account although the classifier could not read all of it
// (credgate AffinityBind). The session keeps working; this alert is how the
// classifier learns the new shape (shared/credproxy continuation.go and its
// Python twin) — before, each new shape was a session refused until someone
// reported it (#5358 #5359 #5450 #5621 #5993 #6036).
const (
	codexShapeGapQuiet     = 24 * time.Hour // cleared after a day without one
	codexShapeGapRewrite   = time.Minute    // the open row's detail at most this often
	codexShapeGapWorkers   = 5
	codexShapeGapSubjectMx = 240
)

type codexShapeGapDetail struct {
	Gaps      []string  `json:"gaps"`
	Decisions []string  `json:"decisions"`
	Count     int       `json:"count"`
	FirstAt   time.Time `json:"first_at"`
	LastAt    time.Time `json:"last_at"`
	Workers   []string  `json:"workers"`
}

// codexShapeGapSubject is the alert's subject: the gap paths, sorted.
func codexShapeGapSubject(g credgate.CodexShapeGap) string {
	gaps := slices.Clone(g.Gaps)
	if len(gaps) == 0 && g.Unrecorded > 0 {
		gaps = []string{"unrecorded_reference"}
	}
	slices.Sort(gaps)
	sub := strings.Join(gaps, ",")
	if len(sub) > codexShapeGapSubjectMx {
		sub = sub[:codexShapeGapSubjectMx]
	}
	return sub
}

func (s *Server) noteCodexShapeGap(worker, raw string, now time.Time) {
	if s.Store == nil {
		return
	}
	var g credgate.CodexShapeGap
	if json.Unmarshal([]byte(raw), &g) != nil {
		return
	}
	sub := codexShapeGapSubject(g)
	if sub == "" {
		return
	}
	d := codexShapeGapDetail{FirstAt: now.UTC()}
	if old, _, open, err := s.Store.OpenFleetAlert(store.AlertCodexShapeGap, sub); err == nil && open {
		_ = json.Unmarshal([]byte(old), &d)
		if now.Sub(d.LastAt) < codexShapeGapRewrite && slices.Contains(d.Workers, worker) {
			return
		}
	}
	d.Gaps = strings.Split(sub, ",")
	if !slices.Contains(d.Decisions, g.Decision) {
		d.Decisions = append(d.Decisions, g.Decision)
	}
	d.Count++
	d.LastAt = now.UTC()
	if !slices.Contains(d.Workers, worker) {
		d.Workers = append(d.Workers, worker)
		if len(d.Workers) > codexShapeGapWorkers {
			d.Workers = d.Workers[len(d.Workers)-codexShapeGapWorkers:]
		}
	}
	b, _ := json.Marshal(d)
	if d.Count == 1 {
		if raised, err := s.Store.RaiseFleetAlert(store.AlertCodexShapeGap, sub, string(b), now); err != nil {
			log.Printf("fleet alerts: raise codex_shape_gap: %v", err)
		} else if raised {
			log.Printf("fleet alert: codex_shape_gap %s — worker %s went out on its conversation's account (%s); teach the classifier this shape",
				sub, worker, g.Decision)
		}
		return
	}
	if _, err := s.Store.UpdateFleetAlertDetail(store.AlertCodexShapeGap, sub, string(b)); err != nil {
		log.Printf("fleet alerts: codex_shape_gap detail: %v", err)
	}
}

// CodexShapeGapTick clears a gap not seen for codexShapeGapQuiet.
func (s *Server) CodexShapeGapTick(now time.Time) {
	if s.Store == nil {
		return
	}
	open, err := s.Store.OpenFleetAlertSubjects(store.AlertCodexShapeGap, "")
	if err != nil {
		log.Printf("fleet alerts: codex_shape_gap open: %v", err)
		return
	}
	for _, sub := range open {
		raw, raised, ok, err := s.Store.OpenFleetAlert(store.AlertCodexShapeGap, sub)
		if err != nil || !ok {
			continue
		}
		var d codexShapeGapDetail
		last := raised
		if json.Unmarshal([]byte(raw), &d) == nil && d.LastAt.After(last) {
			last = d.LastAt
		}
		if now.Sub(last) < codexShapeGapQuiet {
			continue
		}
		if cleared, err := s.Store.ClearFleetAlert(store.AlertCodexShapeGap, sub, now); err == nil && cleared {
			log.Printf("fleet alert cleared: codex_shape_gap %s — none for %s", sub, codexShapeGapQuiet)
		}
	}
}
