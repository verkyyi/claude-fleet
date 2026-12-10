package api

import (
	"encoding/json"
	"fmt"
	"log"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// The push to a remote credential gateway core says what goes wrong on the
// hub's alert channel, not only on /healthz and in a log line (claude-fleet
// P2b, CRED-GATEWAY §5.8 checklist step 9). Two alerts, subject "core", raised
// and cleared by the alerts leader's NodeAlertTick (one replica — the
// pusher on every replica pushes the same documents from the same database,
// so the leader's own pusher sees every refusal and every outage):
//
//   - credgate_push_refused: some document the core refuses has been refused
//     for credPushRefusedAlertAfter(window) — min(60 s, window / 2), so with
//     the default 5-minute window it rings 4 minutes before the first call
//     answers 503 refused_stale and the live passes are held. Cleared once
//     the core refuses none.
//   - credgate_push_failing: the background push has not reached the core
//     for credPushFailingAfter (2 minutes; the pusher retries from 1 s up to
//     every 30 s, so a core restart or a deploy stays under it), or the
//     oldest change not yet carried has waited that long. Cleared once a pass
//     is good and nothing has waited longer than CredPushEvery.
//
// The details carry counts and durations only, never a document's key (the
// keys are in the pusher's WARNING lines). An embedded hub (CredRemote nil)
// reads nothing and raises nothing.

// credPushFailingAfter: how long the core may go unreached, or a change
// uncarried, before credgate_push_failing.
const credPushFailingAfter = 2 * time.Minute

// credPushRefusedAlertMax caps how long a refusal waits before
// credgate_push_refused.
const credPushRefusedAlertMax = time.Minute

// credPushRefusedAlertAfter: how long a document may stay refused before
// credgate_push_refused — min(credPushRefusedAlertMax, window/2), so the
// alert always comes at least half the window before fail closed.
func credPushRefusedAlertAfter(window time.Duration) time.Duration {
	return min(credPushRefusedAlertMax, window/2)
}

// credPushAlertSubject is both alerts' subject: there is one core.
const credPushAlertSubject = "core"

// credPushRefusedDetail is credgate_push_refused's detail.
type credPushRefusedDetail struct {
	Documents  int `json:"documents"`
	OldestSecs int `json:"oldest_s"`
	WindowSecs int `json:"window_s"`
}

// credPushFailingDetail is credgate_push_failing's detail.
type credPushFailingDetail struct {
	Failures   int       `json:"failures"`
	DownSecs   int       `json:"down_s"`
	BehindSecs int       `json:"behind_s"`
	LastGood   time.Time `json:"last_good,omitzero"`
}

// CredPushAlertTick raises and clears the two push alerts from the pusher's
// own bookkeeping (CredPushState). since is when this replica began leading
// the alerts: a pusher that never had a good pass counts its outage from
// there, not from the zero time.
func (s *Server) CredPushAlertTick(since, now time.Time) {
	if s.Store == nil || s.CredRemote == nil {
		return
	}
	st := s.CredPushState(now)

	window := s.credRefusedWindow()
	switch {
	case st.Refused == 0:
		s.credPushAlertClear(store.AlertCredgatePushRefused, now)
	case st.RefusedOldest >= credPushRefusedAlertAfter(window):
		s.credPushAlertRaise(store.AlertCredgatePushRefused, credPushRefusedDetail{
			Documents: st.Refused, OldestSecs: int(st.RefusedOldest / time.Second), WindowSecs: int(window / time.Second),
		}, now)
	}

	var down time.Duration
	if st.Failures > 0 {
		from := st.LastGood
		if from.Before(since) {
			from = since
		}
		down = now.Sub(from)
	}
	switch {
	case st.Failures == 0 && st.Behind < CredPushEvery:
		s.credPushAlertClear(store.AlertCredgatePushFailing, now)
	case down >= credPushFailingAfter || st.Behind >= credPushFailingAfter:
		d := credPushFailingDetail{Failures: st.Failures, DownSecs: int(down / time.Second), BehindSecs: int(st.Behind / time.Second)}
		if !st.LastGood.IsZero() {
			d.LastGood = st.LastGood.UTC()
		}
		s.credPushAlertRaise(store.AlertCredgatePushFailing, d, now)
	}
}

// credPushAlertRaise raises kind (once) or keeps its open row's detail
// current.
func (s *Server) credPushAlertRaise(kind string, detail any, now time.Time) {
	b, _ := json.Marshal(detail)
	raised, err := s.Store.RaiseFleetAlert(kind, credPushAlertSubject, string(b), now)
	switch {
	case err != nil:
		log.Printf("fleet alerts: raise %s: %v", kind, err)
	case raised:
		log.Printf("fleet alert: %s — %s", kind, b)
	default:
		_, _ = s.Store.UpdateFleetAlertDetail(kind, credPushAlertSubject, string(b))
	}
}

func (s *Server) credPushAlertClear(kind string, now time.Time) {
	if cleared, err := s.Store.ClearFleetAlert(kind, credPushAlertSubject, now); err == nil && cleared {
		log.Printf("fleet alert cleared: %s — %s", kind, credPushAlertSubject)
	}
}

// credPushAlertLine is the two alerts' line in the pushed message.
func credPushAlertLine(a store.FleetAlert) string {
	switch a.Kind {
	case store.AlertCredgatePushRefused:
		var d credPushRefusedDetail
		if json.Unmarshal([]byte(a.Detail), &d) != nil || d.Documents == 0 {
			return ""
		}
		left := max(d.WindowSecs-d.OldestSecs, 0)
		return fmt.Sprintf("凭据核心拒收 %d 份文档，最老的已 %d 秒；拒收满 %d 秒后依赖共用文档的签发 / 续期 / 预检 / 租约答 503 refused_stale（还剩约 %d 秒），键名在 hub 日志的 WARNING credgate push 行。"+
			" · the credential core refuses %d document(s), the oldest for %ds; past %ds the calls judged by a shared one answer 503 refused_stale (about %ds left) — the keys are in the hub's WARNING credgate push lines.",
			d.Documents, d.OldestSecs, d.WindowSecs, left, d.Documents, d.OldestSecs, d.WindowSecs, left)
	case store.AlertCredgatePushFailing:
		var d credPushFailingDetail
		if json.Unmarshal([]byte(a.Detail), &d) != nil {
			return ""
		}
		if d.Failures > 0 {
			return fmt.Sprintf("hub 已 %d 秒推不到凭据核心（连续 %d 趟失败）：核心按最后收下的文档判，服务运行停着。查核心的 /healthz 和 hub 日志。"+
				" · the hub has not reached the credential core for %ds (%d passes failed in a row): the core judges by what it last took and service runs are held. Check the core's /healthz and the hub's log.",
				d.DownSecs, d.Failures, d.DownSecs, d.Failures)
		}
		return fmt.Sprintf("有改动等了 %d 秒还没推到凭据核心。查 hub 日志。 · a change has waited %ds to reach the credential core. Check the hub's log.",
			d.BehindSecs, d.BehindSecs)
	}
	return ""
}
