package api

import (
	"encoding/json"
	"fmt"
	"log"
	"strings"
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
//     a good pass sees the core refuse none; while the passes still fail and
//     no refusal is counted, its detail says so (settling) instead of
//     keeping the last count and age.
//   - credgate_push_failing: the background push has not reached the core
//     for credPushFailingAfter (2 minutes; the pusher retries from 1 s up to
//     every 30 s, so a core restart or a deploy stays under it), or the
//     oldest change not yet carried has waited that long — the core not
//     answering (cause "unreachable") or the hub's own read / translation
//     failing ("hub"). Cleared once a pass is good and nothing has waited
//     longer than CredPushEvery, or once the only trouble left is the next.
//   - credgate_push_ingress: what stands in front of the core (an ingress, a
//     WAF: a 4xx with no core code) has answered for some keys for
//     credPushFailingAfter, so every pass fails though the core is reached
//     (#5909 review: it used to read as credgate_push_failing's «cannot reach
//     the core»). Cleared by a good pass, and once no pass has failed on the
//     ingress alone for credPushAlertHold (the core gone, the hub's own
//     side: the trouble then is credgate_push_failing's).
//
// Ingress refusals and core outages may alternate pass after pass (an
// ingress that times out some calls and refuses others): each alert then
// stays open across the other's passes — credgate_push_failing is cleared
// for the ingress only once no other failure came for credPushAlertHold,
// credgate_push_ingress likewise — so neither opens and closes (and pushes
// the admins) every 30 s (#5912 review).
//
// credgate_push_refused / _failing carry counts and durations only, never a
// document's key (the keys are in the pusher's WARNING lines); _ingress names
// its keys (at most credPushIngressKeys, each cut to credPushIngressKeyMax) —
// the person must find the rule that blocks them. An embedded hub
// (CredRemote nil) reads nothing and raises nothing.

// credPushFailingAfter: how long the core may go unreached, or a change
// uncarried, before credgate_push_failing.
const credPushFailingAfter = 2 * time.Minute

// An alert the other kind of failure would clear is held until its own kind
// has not failed for credPushAlertHoldPasses failed passes AND
// credPushAlertHold. By time alone it would not hold: after a failure the
// pusher backs off up to CredPushEvery and a pass takes up to its calls'
// timeouts, so strictly alternating passes of one kind come 65–70 s apart
// (#5912 second review); by passes alone, fast retries would close it in
// seconds. Strict alternation never reaches the pass count.
const (
	credPushAlertHoldPasses = 3
	credPushAlertHold       = 3*CredPushEvery + credPushTimeout
)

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
	// Settling: no refusal is counted now, but the passes still fail, so
	// none has confirmed the core refuses nothing — the alert stays open
	// (a refusal can drop out of the count between two failed passes)
	// without the last count and age.
	Settling bool `json:"settling,omitempty"`
}

// credPushFailingDetail is credgate_push_failing's detail.
type credPushFailingDetail struct {
	Cause      string    `json:"cause"` // unreachable | hub
	Failures   int       `json:"failures"`
	DownSecs   int       `json:"down_s"`
	BehindSecs int       `json:"behind_s"`
	LastGood   time.Time `json:"last_good,omitzero"`
}

// credPushIngressDetail is credgate_push_ingress's detail.
type credPushIngressDetail struct {
	Keys       []string `json:"keys"`
	More       int      `json:"more,omitempty"`
	OldestSecs int      `json:"oldest_s"`
}

// The ingress alert names at most credPushIngressKeys keys, each cut to
// credPushIngressKeyMax bytes.
const (
	credPushIngressKeys   = 8
	credPushIngressKeyMax = 120
)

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
	case st.Refused == 0 && st.Failures == 0:
		// cleared only after a good pass that saw nothing refused: between
		// two failed passes (an ingress refusing other keys, at the slowest
		// retry) a refusal can drop out of the count for a moment and come
		// back (#5909 review) — the alert stays open across that gap
		s.credPushAlertClear(store.AlertCredgatePushRefused, now)
	case st.Refused == 0:
		// passes failing, none refused now: an open row stops saying the
		// last count and age (#5909 last review, low); nothing is raised
		b, _ := json.Marshal(credPushRefusedDetail{WindowSecs: int(window / time.Second), Settling: true})
		_, _ = s.Store.UpdateFleetAlertDetail(store.AlertCredgatePushRefused, credPushAlertSubject, string(b))
	default:
		d := credPushRefusedDetail{Documents: st.Refused, OldestSecs: int(st.RefusedOldest / time.Second), WindowSecs: int(window / time.Second)}
		if st.RefusedOldest >= credPushRefusedAlertAfter(window) {
			s.credPushAlertRaise(store.AlertCredgatePushRefused, d, now)
			break
		}
		// refused again after settling, not yet past the threshold: an
		// open row says the real count and age (#5912 review); none raised
		b, _ := json.Marshal(d)
		_, _ = s.Store.UpdateFleetAlertDetail(store.AlertCredgatePushRefused, credPushAlertSubject, string(b))
	}

	ingressOnly := st.Failures > 0 && len(st.Ingress) > 0 && !st.Down
	switch {
	case st.Failures == 0, !ingressOnly && holdOver(st.IngressAt, st.SinceIngress, now):
		// a good pass, or no pass failed on the ingress alone for
		// credPushAlertHold (the core gone after the ingress let the keys
		// through, the hub's own side): credgate_push_failing says that one
		// (#5909 last review; held across alternating failures, #5912)
		s.credPushAlertClear(store.AlertCredgatePushIngress, now)
	case ingressOnly && st.IngressOldest >= credPushFailingAfter:
		d := credPushIngressDetail{OldestSecs: int(st.IngressOldest / time.Second)}
		for i, k := range st.Ingress {
			if i == credPushIngressKeys {
				d.More = len(st.Ingress) - i
				break
			}
			if len(k) > credPushIngressKeyMax {
				k = k[:credPushIngressKeyMax] + "…"
			}
			d.Keys = append(d.Keys, k)
		}
		s.credPushAlertRaise(store.AlertCredgatePushIngress, d, now)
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
	case st.Failures == 0 && st.Behind < CredPushEvery, ingressOnly && holdOver(st.OtherFailAt, st.SinceOther, now):
		// the ingress alone: credgate_push_ingress says it, not «the core
		// cannot be reached» — once no other failure came for
		// credPushAlertHold (alternating, the alert stays open: #5912)
		s.credPushAlertClear(store.AlertCredgatePushFailing, now)
	case ingressOnly:
		// an ingress pass between other failures: neither raise nor clear
	case down >= credPushFailingAfter || st.Behind >= credPushFailingAfter:
		cause := "hub"
		if st.Down {
			cause = "unreachable"
		}
		d := credPushFailingDetail{Cause: cause, Failures: st.Failures, DownSecs: int(down / time.Second), BehindSecs: int(st.Behind / time.Second)}
		if !st.LastGood.IsZero() {
			d.LastGood = st.LastGood.UTC()
		}
		s.credPushAlertRaise(store.AlertCredgatePushFailing, d, now)
	}
}

// holdOver: no failed pass of a kind came since the last good pass, or its
// last (at) is credPushAlertHold old with n failed passes of the other kind
// since — what that kind keeps open may close.
func holdOver(at time.Time, n int, now time.Time) bool {
	return at.IsZero() || n >= credPushAlertHoldPasses && now.Sub(at) >= credPushAlertHold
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
		if json.Unmarshal([]byte(a.Detail), &d) != nil {
			return ""
		}
		if d.Settling {
			return "凭据核心眼下没拒收文档，但推送还在失败（见 credgate_push_ingress / credgate_push_failing），等一趟成功的推送确认后这条才关。" +
				" · the credential core refuses no document now, but the pushes still fail (see credgate_push_ingress / credgate_push_failing); this clears once a good pass confirms it."
		}
		if d.Documents == 0 {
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
		if d.Failures > 0 && d.Cause == "hub" {
			return fmt.Sprintf("hub 已 %d 秒推不出文档（连续 %d 趟失败，原因在 hub 自己：读库或翻译），核心按最后收下的文档判。查 hub 日志的 credgate push 行。"+
				" · the hub has not pushed for %ds (%d passes failed in a row, on the hub's side: its database read or translation); the core judges by what it last took. Check the hub's credgate push log lines.",
				d.DownSecs, d.Failures, d.DownSecs, d.Failures)
		}
		if d.Failures > 0 {
			return fmt.Sprintf("hub 已 %d 秒推不到凭据核心（连续 %d 趟失败）：核心按最后收下的文档判，服务运行停着。查核心的 /healthz 和 hub 日志。"+
				" · the hub has not reached the credential core for %ds (%d passes failed in a row): the core judges by what it last took and service runs are held. Check the core's /healthz and the hub's log.",
				d.DownSecs, d.Failures, d.DownSecs, d.Failures)
		}
		return fmt.Sprintf("有改动等了 %d 秒还没推到凭据核心。查 hub 日志。 · a change has waited %ds to reach the credential core. Check the hub's log.",
			d.BehindSecs, d.BehindSecs)
	case store.AlertCredgatePushIngress:
		var d credPushIngressDetail
		if json.Unmarshal([]byte(a.Detail), &d) != nil || len(d.Keys) == 0 {
			return ""
		}
		keys := strings.Join(d.Keys, "、")
		if d.More > 0 {
			keys += fmt.Sprintf(" 等 %d 个", len(d.Keys)+d.More)
		}
		return fmt.Sprintf("核心前面的入口（或 WAF）拒了键 %s 已 %d 秒（不是核心拒的，核心看不到它们），每一趟推送都因此算失败；查入口的规则，详情见 hub 日志的 WARNING credgate push 行。"+
			" · what stands in front of the credential core (an ingress or a WAF) has refused %s for %ds — not the core, which never sees them; every push fails on them. Check the ingress's rules; the hub's WARNING credgate push lines have the details.",
			keys, d.OldestSecs, strings.Join(d.Keys, ", "), d.OldestSecs)
	}
	return ""
}
