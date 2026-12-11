package api

import (
	"fmt"
	"time"
)

// credIngressLogEvery: a key an ingress keeps answering for is logged once
// when it appears, once when it passes the window (the WARNING), and then at
// most once a key this often — not once a pass per key (#5900's second
// review, the open low: with many such keys every 30 s pass wrote a line
// each, from the pusher and from every gated write's pass alike).
const credIngressLogEvery = 10 * time.Minute

type ingressLogged struct {
	at     time.Time
	warned bool
}

// credIngressLogDue says whether hk's line is due now and, when it is,
// records it. The caller holds p.mu.
func (p *credPushState) credIngressLogDue(hk string, warn bool, now time.Time) bool {
	if p.ingressLogged == nil {
		p.ingressLogged = map[string]ingressLogged{}
	}
	l, ok := p.ingressLogged[hk]
	if ok && (l.warned || !warn) && now.Sub(l.at) < credIngressLogEvery {
		return false
	}
	p.ingressLogged[hk] = ingressLogged{at: now, warned: warn}
	return true
}

// credWithIngress is refused with each key an ingress answered for added,
// worded as such ("<half> <key>" → why) — what a gated write weighs against
// the documents it changed (pushForWrite).
func credWithIngress(refused map[string]string, ingress map[string]int) map[string]string {
	out := make(map[string]string, len(refused)+len(ingress))
	for hk, why := range refused {
		out[hk] = why
	}
	for hk, st := range ingress {
		if _, ok := out[hk]; !ok {
			out[hk] = fmt.Sprintf("answered %d by what stands in front of the core (no core code)", st)
		}
	}
	return out
}
