package api

import (
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"log"
	"net/http"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/release"
)

// The pod channel: people's pods follow stable slowly, and in waves (BREAK-IT
// pod-every-stable-at-once).
//
// Every person's pod runs a pod-update sidecar (bin/fleet-pod-update.py, baked
// into the node image) that asks /version?machine=<pod> every 60 s and switches
// to whatever `stable` says. On 2026-12-03 stable moved ~8 times; each time
// ~40 pods on one 4-vCPU node fetched, verified and switched within a minute —
// load 250–330, starved pods missed their 180 s health report and rolled back,
// ~30 GB of disk per release. The sidecar is not changed: the hub's answer is.
//
//   - Channel: a requester that is a person's pod (isUserPodName) is answered
//     the POD CHANNEL's release, not the global stable; everyone else is
//     answered exactly as before. The channel follows the global stable (what
//     every follower is handed — a release still with its canary is not) but
//     moves at most every fleet.pod_channel_every hours (default 6).
//     fleet.pod_channel = auto (default) | hold (stays) | <40-hex sha> (pinned
//     there at once; a release this hub has). The channel's sha, the one before
//     it and when it moved are one record in the settings table
//     (fleet.pod_channel_state), so both replicas answer alike.
//   - Waves: when the channel moves A → B a pod is answered B only once
//     ADMITTED, else what it runs (its current — A, or older if it lagged; a
//     pod the hub has no reading of is answered the global stable, as before).
//     Admission is decided on the alerts-leader replica's tick
//     (PodChannelTick, every 15 s) and written into the same record; /version
//     only reads it. First ONE canary — an idle pod, never one with work
//     running; of those the one whose own sidecar spread starts it soonest
//     (podSpreadShare) — and nobody else until the canary reads B and its node is heard
//     (or it has read B for podChannelCanarySettle). A pod already reading B
//     by another road (admitted asleep and woken on it, restarted onto it,
//     there before the picked canary) stands in for the canary the same way
//     (onTargetStandIn; BREAK-IT pod-channel-canary-other-road). A canary not on B within
//     podChannelSwitchWait stops the wave: the operator is told once, everyone
//     else stays where they are until the channel moves again. Then waves:
//     at most fleet.pod_switch_slots (default 2) pods per cluster node
//     switching at once — a pod holds its slot until it reads B, or for
//     podChannelSwitchWait (it stays admitted after). Idle pods before ones
//     with work running; a pod the hub cannot place on a node last. A pod
//     ASLEEP or WAKING is answered B at once without a slot (it starts anyway).
//   - Never mid-work (BREAK-IT pod-switched-mid-task): a pod whose activity
//     reads working — a session mid-turn or running a background job, a
//     person's input within fleet.pod_active_input_minutes (default 15; a key
//     into a pane or a message to a session — merely attached is not work,
//     BREAK-IT pod-held-by-idle-viewer; a census from before last_input reads
//     any viewer as work, as before), the inventory naming live work
//     (busyPods), or a heard pod with no census unless its inventory holds no
//     agent session (fillSessionless) — is not admitted,
//     as canary or in a wave, until it reads idle; it is "held" (held_since in
//     the view). Past fleet.pod_switch_wait_max hours (default 6, 0 = no cap)
//     since the channel moved it is admitted anyway, logged once. An admitted
//     pod that turns busy keeps its admission (the sidecar may be staging) and
//     keeps its node's slot past podChannelSwitchWait while it works (at most
//     the cap, counted from its admission).
//   - Never backwards: a pod already on a later release than the channel (a
//     newer image's seed, a pin to an older release) is answered what it runs
//     — the sidecar refuses an older release and would fetch it every minute.
//
// fleet.pod_channel_every = 0 with fleet.pod_channel = auto is the off switch:
// no record, no tick work, /version byte for byte as before
// (TestPodChannelOffAddsNothing). GET /v1/fleet/pod-channel is the operator's
// view.

const (
	// PodChannelKey is auto | hold | <40-hex sha>.
	PodChannelKey = "fleet.pod_channel"
	// PodChannelEveryKey is the hours between two moves of the channel.
	PodChannelEveryKey = "fleet.pod_channel_every"
	// PodSwitchSlotsKey is how many pods of one cluster node switch at once.
	PodSwitchSlotsKey = "fleet.pod_switch_slots"
	// PodSwitchWaitMaxKey is the hours a pod with work running is held back
	// from a wave, counted from the channel's move (0 = no cap).
	PodSwitchWaitMaxKey = "fleet.pod_switch_wait_max"
	// PodActiveInputKey is the minutes a person's input (a key into a pane, a
	// message to a session) keeps their pod working for the channel.
	PodActiveInputKey = "fleet.pod_active_input_minutes"
	// podChannelStateKey is the record (not a setting a person sets).
	podChannelStateKey = "fleet.pod_channel_state"
	// PodChannelPath is the operator's view.
	PodChannelPath = "/v1/fleet/pod-channel"

	podChannelAuto = "auto"
	podChannelHold = "hold"

	waveCanary  = "canary"
	waveWaves   = "waves"
	waveDone    = "done"
	waveStopped = "stopped"
)

// Variables so tests can move them.
var (
	podChannelSwitchWait    = 15 * time.Minute // an admitted pod holds its slot at most this long
	podChannelCanarySettle  = 10 * time.Minute // a canary on B this long releases the waves even unheard
	podChannelNodeFresh     = 30 * time.Minute // a node reading older than this places nobody
	podChannelUnknownNode   = "?"
	podChannelDefaultEveryH = 6
	podSwitchDefaultWaitH   = 6
	podActiveInputDefaultM  = 15
)

// podChannelRec is the record: the channel and the wave onto it.
type podChannelRec struct {
	SHA     string    `json:"sha"`
	Prev    string    `json:"prev,omitempty"`
	MovedAt time.Time `json:"moved_at"`

	State    string               `json:"state"` // canary | waves | done | stopped
	Reason   string               `json:"reason,omitempty"`
	Canary   string               `json:"canary,omitempty"`
	CanaryAt time.Time            `json:"canary_at,omitempty"` // admitted
	CanaryOn time.Time            `json:"canary_on,omitempty"` // first read on SHA
	Alerted  bool                 `json:"alerted,omitempty"`
	Admitted map[string]time.Time `json:"admitted,omitempty"` // pod → when
	Direct   map[string]bool      `json:"direct,omitempty"`   // admitted asleep / waking: no slot
	Ahead    map[string]bool      `json:"ahead,omitempty"`    // on a later release than SHA
	On       map[string]string    `json:"on,omitempty"`       // pod → the runtime it last read
	Held     map[string]time.Time `json:"held,omitempty"`     // pod → since when held back working
}

func parsePodChannel(v string) (podChannelRec, bool) {
	var r podChannelRec
	if v == "" || json.Unmarshal([]byte(v), &r) != nil || !release.ValidSHA(r.SHA) {
		return podChannelRec{}, false
	}
	return r, true
}

// podChannelMode is fleet.pod_channel's stored form: auto, hold or a sha.
func podChannelMode(settings map[string]string) string {
	v := strings.ToLower(strings.TrimSpace(settings[PodChannelKey]))
	if v == podChannelHold || release.ValidSHA(v) {
		return v
	}
	return podChannelAuto
}

// podChannelEvery is fleet.pod_channel_every (0 = follow at once).
func podChannelEvery(settings map[string]string) time.Duration {
	h := podChannelDefaultEveryH
	if v := strings.TrimSpace(settings[PodChannelEveryKey]); v != "" {
		if n, err := strconv.Atoi(v); err == nil && n >= 0 && n <= 168 {
			h = n
		}
	}
	return time.Duration(h) * time.Hour
}

func podSwitchSlots(settings map[string]string) int {
	if n, err := strconv.Atoi(strings.TrimSpace(settings[PodSwitchSlotsKey])); err == nil && n >= 1 && n <= 20 {
		return n
	}
	return 2
}

// podSwitchWaitMax is fleet.pod_switch_wait_max (0 = no cap).
func podSwitchWaitMax(settings map[string]string) time.Duration {
	h := podSwitchDefaultWaitH
	if v := strings.TrimSpace(settings[PodSwitchWaitMaxKey]); v != "" {
		if n, err := strconv.Atoi(v); err == nil && n >= 0 && n <= 168 {
			h = n
		}
	}
	return time.Duration(h) * time.Hour
}

// podChannelOn: a release store, and not the off switch (every 0, auto).
func (s *Server) podChannelOn(settings map[string]string) bool {
	if s.Releases == nil || s.Store == nil {
		return false
	}
	return !(podChannelEvery(settings) == 0 && podChannelMode(settings) == podChannelAuto)
}

func checkPodChannel(s *Server, v string) (string, string) {
	v = strings.ToLower(strings.TrimSpace(v))
	switch {
	case v == podChannelAuto || v == podChannelHold:
		return v, ""
	case release.ValidSHA(v):
		if s != nil && s.Releases != nil && !s.Releases.Has(v) {
			return "", fmt.Sprintf("%s: %s is not a release this hub has published", PodChannelKey, v[:12])
		}
		return v, ""
	}
	return "", PodChannelKey + " is auto, hold or a release's 40-hex sha, or \"\" for the default (auto)"
}

// podChannelFor is the release a person's pod is handed (ok false = the
// channel says nothing: answer as before). Only reads the record.
func (s *Server) podChannelFor(machine string, now time.Time) (string, bool) {
	if s.Store == nil || s.Releases == nil {
		return "", false
	}
	settings, err := s.Store.FleetSettings()
	if err != nil || !s.podChannelOn(settings) {
		return "", false
	}
	rec, ok := parsePodChannel(settings[podChannelStateKey])
	if !ok {
		return "", false
	}
	pod := podKey(machine)
	r := rec.On[pod]
	if !release.ValidSHA(r) {
		// no reading of it yet (a new pod): the global stable, as before —
		// never older than an image's seed
		return "", false
	}
	if _, ok := rec.Admitted[pod]; ok && !rec.Ahead[pod] {
		return rec.SHA, true
	}
	return r, true // on the channel, ahead of it, or waiting its turn: what it runs
}

// --- the tick (alerts leader) ----------------------------------------------

// podChannelPod is what the tick reads of one pod.
type podChannelPod struct {
	pod    string
	node   string // podChannelUnknownNode when not placed
	on     string // runtime, "" = unknown
	asleep bool
	quiet  bool
	online bool
	// working: work runs on it or a person looks at it — sessions working,
	// viewers, the inventory's live work, or a heard pod with no census
	// (one whose inventory holds no agent session reads a census of nothing)
	working bool
}

// podActWorking reads a heard pod's census as work (operator 2026-12-14): a
// session mid-turn, a person's input within
// inputWin (a key into a pane, a message to a session), or no census at all
// (unknown is work). A person merely ATTACHED is not work: a view left open
// for hours held a pod off every release. A census from before last_input
// keeps the old reading — any viewer, or viewers unknown, is work — so a pod
// still on an older release is never admitted under a person. A silent pod
// is not judged here.
func podActWorking(a podActivity, now time.Time, inputWin time.Duration) bool {
	if a.silent(now) {
		return false
	}
	if a.Working == nil || a.Idle == nil {
		return true
	}
	if a.LastInput == nil {
		return *a.Working > 0 || a.Viewers == nil || *a.Viewers > 0
	}
	// a session counted working only because somebody's client shows its
	// window is a person attached, not a turn; one counted only for a
	// background job beside an ended turn (a Codex background terminal left
	// running for hours) is not a turn either — the switch keeps the
	// container, tmux and every session's processes, so the job runs on
	// (BREAK-IT pod-held-by-background-job)
	if *a.Working-a.Watched-a.Background > 0 {
		return true
	}
	return !a.LastInput.IsZero() && inputWin > 0 && now.Sub(*a.LastInput) < inputWin
}

// podActiveInput is fleet.pod_active_input_minutes: how long a person's input
// keeps a pod working for the channel.
func (s *Server) podActiveInput() time.Duration {
	if n, err := strconv.Atoi(strings.TrimSpace(s.setting(PodActiveInputKey))); err == nil && n >= 0 && n <= 1440 {
		return time.Duration(n) * time.Minute
	}
	return time.Duration(podActiveInputDefaultM) * time.Minute
}

// podSeq is a release's signed seq on this hub (0 = unknown).
func (s *Server) podSeq(sha string) int64 {
	if s.Releases == nil || !release.ValidSHA(sha) {
		return 0
	}
	if m := s.Releases.manifest(sha); m != nil {
		return m.Seq
	}
	if p := s.Releases.stable(); p.SHA == sha {
		return p.Seq
	}
	return 0
}

// podChannelPods is every live pod of every cluster, as the tick reads it.
func (s *Server) podChannelPods(now time.Time) ([]podChannelPod, bool) {
	var live []store.ClusterPod
	for _, cluster := range s.clusters() {
		ps, err := s.Store.ClusterPods(cluster)
		if err != nil {
			log.Printf("fleet: pod channel: %s: %v", cluster, err)
			return nil, false
		}
		for _, p := range ps {
			if p.State == store.PodLive {
				live = append(live, p)
			}
		}
	}
	if len(live) == 0 {
		return nil, true
	}
	rts := s.podRuntimes(now)
	acts := s.podActivities(now)
	s.fillSessionless(acts)
	busy := s.busyPods()
	inputWin := s.podActiveInput()
	nodes, err := s.Store.ClusterPodNodes()
	if err != nil {
		log.Printf("fleet: pod channel: nodes: %v", err)
		nodes = nil
	}
	out := make([]podChannelPod, 0, len(live))
	for _, p := range live {
		k := podKey(p.Pod)
		c := podChannelPod{pod: k, node: podChannelUnknownNode}
		if rt, ok := rts[k]; ok {
			c.on = rt.SHA
		}
		if n, ok := nodes[k]; ok && n.Node != "" && now.Sub(n.At) <= podChannelNodeFresh {
			c.node = n.Node
		}
		a := acts[k]
		c.quiet, c.online = a.quiet(now), !a.silent(now)
		c.working = busy[k] || podActWorking(a, now, inputWin)
		c.asleep = p.Sleep == store.PodAsleep || p.Sleep == store.PodWaking
		out = append(out, c)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].pod < out[j].pod })
	return out, true
}

// PodChannelTick moves the channel when it is due and admits the next pods.
// It returns the pods it admitted this pass.
func (s *Server) PodChannelTick(now time.Time) []string {
	if !s.Fleet || s.Store == nil || s.Releases == nil || s.taskProfile() {
		return nil
	}
	if !s.podChannelRunning.CompareAndSwap(false, true) {
		return nil
	}
	defer s.podChannelRunning.Store(false)
	settings, err := s.Store.FleetSettings()
	if err != nil {
		return nil
	}
	old := settings[podChannelStateKey]
	if !s.podChannelOn(settings) {
		if old != "" {
			s.podChannelWrite("", now)
			log.Printf("fleet: pod channel: off — pods follow stable at once again")
		}
		return nil
	}
	global := s.releaseGate(now).forMachine("").SHA
	rec, ok := parsePodChannel(old)
	mode, every := podChannelMode(settings), podChannelEvery(settings)
	switch {
	case !ok && release.ValidSHA(mode) && s.Releases.Has(mode):
		rec = s.podChannelMove(podChannelRec{}, mode, now, "pinned")
	case !ok:
		if !release.ValidSHA(global) {
			return nil
		}
		rec = s.podChannelMove(podChannelRec{}, global, now, "opened")
	case release.ValidSHA(mode):
		if mode != rec.SHA {
			if s.Releases.Has(mode) {
				rec = s.podChannelMove(rec, mode, now, "pinned")
			} else if rec.Reason != "pin "+mode[:12]+" unknown" {
				rec.Reason = "pin " + mode[:12] + " unknown"
				log.Printf("fleet: pod channel: pinned to %s, a release this hub does not have — staying on %s", short(mode), short(rec.SHA))
			}
		}
	case mode == podChannelHold:
	default:
		if release.ValidSHA(global) && global != rec.SHA && now.Sub(rec.MovedAt) >= every {
			rec = s.podChannelMove(rec, global, now, "stable")
		}
	}
	pods, ok := s.podChannelPods(now)
	if !ok {
		return nil
	}
	admitted := s.podWaveStep(&rec, pods, podSwitchSlots(settings), podSwitchWaitMax(settings), now)
	if b, err := json.Marshal(rec); err == nil && string(b) != old {
		s.podChannelWrite(string(b), now)
	}
	return admitted
}

// podChannelMove starts a new wave onto sha.
func (s *Server) podChannelMove(rec podChannelRec, sha string, now time.Time, why string) podChannelRec {
	prev := rec.SHA
	on := rec.On
	n := podChannelRec{SHA: sha, Prev: prev, MovedAt: now.UTC(), State: waveCanary, On: on}
	log.Printf("fleet: pod channel: %s → %s (%s); a canary first, then %s per node at a time",
		shortOr(prev), short(sha), why, PodSwitchSlotsKey)
	return n
}

func shortOr(sha string) string {
	if sha == "" {
		return "-"
	}
	return short(sha)
}

func (s *Server) podChannelWrite(v string, now time.Time) {
	if err := s.Store.SetFleetSetting(podChannelStateKey, v, now); err != nil {
		log.Printf("fleet: pod channel: write: %v", err)
	}
}

// podWaveStep is one pass of the wave: it refreshes what each pod runs and
// admits the next pods. It returns the pods admitted.
func (s *Server) podWaveStep(rec *podChannelRec, pods []podChannelPod, slots int, waitMax time.Duration, now time.Time) []string {
	target := rec.SHA
	seqs := map[string]int64{}
	seq := func(sha string) int64 {
		n, ok := seqs[sha]
		if !ok {
			n = s.podSeq(sha)
			seqs[sha] = n
		}
		return n
	}
	tseq := seq(target)
	on, ahead := map[string]string{}, map[string]bool{}
	if rec.Admitted == nil {
		rec.Admitted = map[string]time.Time{}
	}
	if rec.Direct == nil {
		rec.Direct = map[string]bool{}
	}
	byPod := map[string]podChannelPod{}
	for _, p := range pods {
		byPod[p.pod] = p
		if p.on != "" {
			on[p.pod] = p.on
			if p.on != target && tseq > 0 && seq(p.on) > tseq {
				ahead[p.pod] = true
			}
		}
	}
	// a pod gone from the cluster leaves the book
	for k := range rec.Admitted {
		if _, ok := byPod[k]; !ok {
			delete(rec.Admitted, k)
			delete(rec.Direct, k)
		}
	}
	rec.On, rec.Ahead = on, ahead
	if len(rec.Ahead) == 0 {
		rec.Ahead = nil
	}
	// held back while working, until the cap since the channel moved
	pastCap := waitMax > 0 && now.Sub(rec.MovedAt) >= waitMax
	held := func(p podChannelPod) bool { return p.working && !pastCap }
	var admitted []string
	admit := func(p podChannelPod, direct bool) {
		rec.Admitted[p.pod] = now.UTC()
		if direct {
			rec.Direct[p.pod] = true
		}
		if p.working && !direct {
			since := rec.MovedAt
			if t, ok := rec.Held[p.pod]; ok {
				since = t
			}
			log.Printf("fleet: pod channel %s: %s admitted though working — held since %s, past %s=%s",
				short(target), p.pod, since.UTC().Format(time.RFC3339), PodSwitchWaitMaxKey, waitMax)
		}
		delete(rec.Held, p.pod)
		admitted = append(admitted, p.pod)
	}
	// asleep or waking: answered the channel at once, no slot
	for _, p := range pods {
		if _, ok := rec.Admitted[p.pod]; !ok && p.asleep && p.on != "" && p.on != target && !ahead[p.pod] {
			admit(p, true)
		}
	}
	waiting := func() []podChannelPod {
		var w []podChannelPod
		for _, p := range pods {
			if _, ok := rec.Admitted[p.pod]; ok || p.on == "" || p.on == target || ahead[p.pod] || p.asleep {
				continue // a pod with no reading is handed the global stable: nothing to admit
			}
			w = append(w, p)
		}
		// idle first, then placed, then the soonest to start (the sidecar's own
		// spread), then by name
		sort.SliceStable(w, func(i, j int) bool {
			if w[i].quiet != w[j].quiet {
				return w[i].quiet
			}
			ki, kj := w[i].node == podChannelUnknownNode, w[j].node == podChannelUnknownNode
			if ki != kj {
				return !ki
			}
			if si, sj := podSpreadShare(w[i].pod), podSpreadShare(w[j].pod); si != sj {
				return si < sj
			}
			return w[i].pod < w[j].pod
		})
		return w
	}
	// who is held back now, and since when
	nowHeld := map[string]time.Time{}
	for _, p := range waiting() {
		if held(p) {
			at, ok := rec.Held[p.pod]
			if !ok {
				at = now.UTC()
			}
			nowHeld[p.pod] = at
		}
	}
	rec.Held = nowHeld
	if len(rec.Held) == 0 {
		rec.Held = nil
	}
	// admissible: waiting and not held
	ready := func() []podChannelPod {
		var r []podChannelPod
		for _, p := range waiting() {
			if !held(p) {
				r = append(r, p)
			}
		}
		return r
	}
	switch rec.State {
	case waveStopped:
		return admitted
	case waveCanary:
		// a pod already on the target by another road — admitted asleep or
		// waking and woken on it, restarted onto it — proves the release as a
		// canary would: it stands in for one (a canary picked before keeps its
		// admission and its slot). Without this the wave waited for an idle pod
		// to admit while the proof was already there (2026-12-13: switched=1,
		// «no idle pod for the canary yet»).
		if c, ok := byPod[rec.Canary]; !ok || c.on != target {
			if p, ok := onTargetStandIn(pods, target); ok {
				instead := ""
				if rec.Canary != "" {
					instead = " (instead of " + rec.Canary + ")"
				}
				log.Printf("fleet: pod channel %s: %s is on it already — it stands in for the canary%s",
					short(target), p.pod, instead)
				rec.Canary, rec.CanaryOn, rec.Reason = p.pod, now.UTC(), ""
				if at, ok := rec.Admitted[p.pod]; ok {
					rec.CanaryAt = at
				} else {
					rec.CanaryAt = now.UTC()
				}
			}
		}
		if rec.Canary != "" {
			c, ok := byPod[rec.Canary]
			switch {
			case !ok || (c.asleep && c.on != target):
				log.Printf("fleet: pod channel %s: canary %s is gone or asleep — another one", short(target), rec.Canary)
				rec.Canary, rec.CanaryAt, rec.CanaryOn = "", time.Time{}, time.Time{}
			case c.on == target:
				if rec.CanaryOn.IsZero() {
					rec.CanaryOn = now.UTC()
				}
				if c.online || now.Sub(rec.CanaryOn) >= podChannelCanarySettle {
					rec.State, rec.Reason = waveWaves, "canary "+rec.Canary+" on it"
					log.Printf("fleet: pod channel %s: canary %s is on it — waves of %d per node", short(target), rec.Canary, slots)
				}
			case now.Sub(rec.CanaryAt) >= podChannelSwitchWait:
				rec.State, rec.Reason = waveStopped, fmt.Sprintf("canary %s not on it after %s", rec.Canary, podChannelSwitchWait)
				log.Printf("fleet: pod channel %s: stopped — %s; every other pod stays where it is", short(target), rec.Reason)
				if !rec.Alerted {
					rec.Alerted = true
					s.notify(fmt.Sprintf("个人 pod 换版 %s 停了：金丝雀 %s %s 内没换上——其余 pod 留在原版本，下次频道移动再试（GET %s）",
						short(target), rec.Canary, podChannelSwitchWait, PodChannelPath))
				}
				return admitted
			}
		}
		if rec.Canary == "" && rec.State == waveCanary {
			w := waiting()
			if len(w) == 0 {
				rec.State, rec.Reason = waveDone, "nobody to switch"
				return admitted
			}
			c, ok := pickCanary(ready())
			if !ok && pastCap {
				// past the cap every pod works: the first heard one goes
				for _, p := range ready() {
					if p.online {
						c, ok = p, true
						break
					}
				}
			}
			if !ok {
				rec.Reason = "no idle pod for the canary yet"
				return admitted // never a busy pod first
			}
			rec.Canary, rec.CanaryAt, rec.Reason = c.pod, now.UTC(), ""
			admit(c, false)
			log.Printf("fleet: pod channel %s: canary %s (node %s)", short(target), c.pod, c.node)
			return admitted
		}
		if rec.State != waveWaves {
			return admitted
		}
	}
	// waves: slots per node
	busy := map[string]int{}
	for k, at := range rec.Admitted {
		p, ok := byPod[k]
		if !ok || rec.Direct[k] || p.on == target {
			continue
		}
		if now.Sub(at) >= podChannelSwitchWait {
			// past the wait a pod that turned busy before reaching the target
			// keeps its slot while it works (its sidecar may be staging; no
			// new pod piles onto the node), at most the cap since admission
			if !p.working || (waitMax > 0 && now.Sub(at) >= waitMax) {
				continue
			}
		}
		busy[p.node]++
	}
	if len(waiting()) == 0 {
		if rec.State != waveDone {
			rec.State, rec.Reason = waveDone, ""
			log.Printf("fleet: pod channel %s: every pod admitted", short(target))
		}
		return admitted
	}
	w := ready()
	if len(w) == 0 {
		return admitted // only held pods wait
	}
	placedLeft := false
	for _, p := range w {
		if p.node != podChannelUnknownNode {
			placedLeft = true
			break
		}
	}
	var step []string
	for _, p := range w {
		if p.node == podChannelUnknownNode && placedLeft {
			continue // the unplaced go last
		}
		if busy[p.node] >= slots {
			continue
		}
		busy[p.node]++
		admit(p, false)
		step = append(step, p.pod+"@"+p.node)
	}
	if len(step) > 0 {
		log.Printf("fleet: pod channel %s: admitted %s (%d waiting, %d held working)", short(target), strings.Join(step, " "), len(w)-len(step), len(rec.Held))
	}
	return admitted
}

// --- the operator's view ---------------------------------------------------

// PodChannelView is PodChannelPath's answer.
type PodChannelView struct {
	On      bool             `json:"on"`
	Channel PodChannelInfo   `json:"channel"`
	Wave    PodWaveInfo      `json:"wave"`
	Pods    []PodChannelLine `json:"pods"`
}

type PodChannelInfo struct {
	SHA        string     `json:"sha"`
	Previous   string     `json:"previous,omitempty"`
	MovedAt    *time.Time `json:"moved_at,omitempty"`
	NextMoveAt *time.Time `json:"next_move_at,omitempty"`
	Mode       string     `json:"mode"`
	EveryHours int        `json:"every_hours"`
	Stable     string     `json:"stable,omitempty"`
}

type PodWaveInfo struct {
	Target      string `json:"target,omitempty"`
	State       string `json:"state,omitempty"`
	Reason      string `json:"reason,omitempty"`
	Canary      string `json:"canary,omitempty"`
	CanaryState string `json:"canary_state,omitempty"` // switching · on-target · failed
	Slots       int    `json:"slots"`
	Admitted    int    `json:"admitted"`
	Switched    int    `json:"switched"`
	Waiting     int    `json:"waiting"`
	Held        int    `json:"held"` // of the waiting, held back while working
}

type PodChannelLine struct {
	Pod   string `json:"pod"`
	Node  string `json:"node"`
	On    string `json:"on,omitempty"` // sha12
	State string `json:"state"`        // on-target · admitted · waiting · asleep · ahead
	// Held is "working" for a waiting pod held back while work runs on it
	Held      string     `json:"held,omitempty"`
	HeldSince *time.Time `json:"held_since,omitempty"`
}

func sha12(s string) string {
	if len(s) > 12 {
		return s[:12]
	}
	return s
}

func (s *Server) podChannelView(now time.Time) (PodChannelView, error) {
	settings, err := s.Store.FleetSettings()
	if err != nil {
		return PodChannelView{}, err
	}
	v := PodChannelView{On: s.podChannelOn(settings), Pods: []PodChannelLine{}}
	v.Channel.Mode = podChannelMode(settings)
	v.Channel.EveryHours = int(podChannelEvery(settings) / time.Hour)
	v.Wave.Slots = podSwitchSlots(settings)
	if s.Releases != nil {
		v.Channel.Stable = s.releaseGate(now).forMachine("").SHA
	}
	rec, ok := parsePodChannel(settings[podChannelStateKey])
	if !ok {
		return v, nil
	}
	v.Channel.SHA, v.Channel.Previous = rec.SHA, rec.Prev
	moved := rec.MovedAt
	v.Channel.MovedAt = &moved
	if v.Channel.Mode == podChannelAuto {
		next := rec.MovedAt.Add(podChannelEvery(settings))
		v.Channel.NextMoveAt = &next
	}
	v.Wave.Target, v.Wave.State, v.Wave.Reason, v.Wave.Canary = rec.SHA, rec.State, rec.Reason, rec.Canary
	if rec.Canary != "" {
		switch {
		case rec.On[rec.Canary] == rec.SHA:
			v.Wave.CanaryState = "on-target"
		case rec.State == waveStopped:
			v.Wave.CanaryState = "failed"
		default:
			v.Wave.CanaryState = "switching"
		}
	}
	waitMax := podSwitchWaitMax(settings)
	pastCap := waitMax > 0 && now.Sub(rec.MovedAt) >= waitMax
	pods, _ := s.podChannelPods(now)
	for _, p := range pods {
		l := PodChannelLine{Pod: p.pod, Node: p.node, On: sha12(p.on)}
		_, adm := rec.Admitted[p.pod]
		switch {
		case p.on != "" && p.on == rec.SHA:
			l.State = "on-target"
			v.Wave.Switched++
		case rec.Ahead[p.pod]:
			l.State = "ahead"
		case p.asleep:
			l.State = "asleep"
		case adm:
			l.State = "admitted"
		default:
			l.State = "waiting"
			v.Wave.Waiting++
			if p.working && !pastCap && p.on != "" {
				l.Held = "working"
				if at, ok := rec.Held[p.pod]; ok {
					since := at
					l.HeldSince = &since
				}
				v.Wave.Held++
			}
		}
		if adm {
			v.Wave.Admitted++
		}
		v.Pods = append(v.Pods, l)
	}
	return v, nil
}

// handlePodChannel serves PodChannelPath (the operator's).
func (s *Server) handlePodChannel(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		httpError(w, http.StatusMethodNotAllowed, "GET")
		return
	}
	if s.Store == nil {
		http.NotFound(w, r)
		return
	}
	v, err := s.podChannelView(time.Now())
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, v)
}

// podSpreadDefault is the sidecar's FLEET_POD_UPDATE_SPREAD default: each pod
// waits its own share of it after first seeing a new target.
const podSpreadDefault = 900

// podSpreadShare is the sidecar's spread_delay for pod (bin/fleet-pod-update.py:
// sha256 of its hostname, the first 4 bytes big-endian, mod the spread) — the
// seconds an admitted pod waits before it starts.
func podSpreadShare(pod string) int {
	h := sha256.Sum256([]byte(pod))
	return int(binary.BigEndian.Uint32(h[:4]) % podSpreadDefault)
}

// onTargetStandIn is a pod that already reads target, to stand in for the
// canary: heard ones first (a heard one releases the waves at once, another
// after podChannelCanarySettle), then by name.
func onTargetStandIn(pods []podChannelPod, target string) (podChannelPod, bool) {
	var best podChannelPod
	found := false
	for _, p := range pods {
		if p.on != target {
			continue
		}
		if !found || (p.online && !best.online) || (p.online == best.online && p.pod < best.pod) {
			best, found = p, true
		}
	}
	return best, found
}

// pickCanary is the canary among the waiting pods: heard and not working
// (never one with work running), one nobody is even attached to (quiet)
// first, on a known node first, then the one whose own spread makes it start
// soonest — the canary's clock is podChannelSwitchWait.
func pickCanary(w []podChannelPod) (podChannelPod, bool) {
	var best podChannelPod
	found := false
	for _, p := range w {
		if p.working || !p.online {
			continue
		}
		if !found {
			best, found = p, true
			continue
		}
		if best.quiet != p.quiet {
			if p.quiet {
				best = p
			}
			continue
		}
		bu, pu := best.node == podChannelUnknownNode, p.node == podChannelUnknownNode
		if bu != pu {
			if bu {
				best = p
			}
			continue
		}
		if podSpreadShare(p.pod) < podSpreadShare(best.pod) {
			best = p
		}
	}
	return best, found
}
