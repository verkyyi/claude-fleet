package control

// ParkMetrics is one login's complete census, summed once per heard login at
// the hub. A nil census is an older/unreadable node, never zero savings.
type ParkMetrics struct {
	SessionsWorking *int           `json:"sessions_working"`
	SessionsIdle    *int           `json:"sessions_idle"`
	SessionsParked  int            `json:"sessions_parked"`
	IdleRSSMB       *float64       `json:"idle_rss_mb"`
	ParkedSavedMB   *float64       `json:"parked_saved_mb"`
	IdleReasons     map[string]int `json:"idle_reasons"`
	// Resident idle includes viewers and background jobs. This strict subset is
	// the batch acceptance metric: turn over, low CPU, no viewer or background job.
	IdleEligible      *int     `json:"idle_eligible"`
	IdleEligibleRSSMB *float64 `json:"idle_eligible_rss_mb"`
	// Viewers is how many PERSON tmux clients (bin/fleet_clients.py's rule)
	// are attached to the login's fleet server (claude-fleet#5794) — read only
	// in a person's pod (FLEET_USER_POD=1); nil everywhere else and from an
	// older node: unknown, and a pod whose viewers are unknown never sleeps.
	Viewers *int `json:"viewers,omitempty"`
	// LastInput is when a PERSON last gave this login's fleet input, unix
	// seconds: the newest tmux client_activity of a person's client (tmux moves
	// it on a key or a mouse event from that client, never on output or a
	// redraw) or a person's message handed to a session (@park_input_at). Read
	// only where Viewers is; 0 = known, no input yet; nil = unknown or an older
	// node — the hub then reads Viewers as before.
	LastInput *float64 `json:"last_input,omitempty"`
}

func (p *ParkMetrics) Add(other *ParkMetrics) {
	if p.SessionsWorking != nil && other.SessionsWorking != nil {
		*p.SessionsWorking += *other.SessionsWorking
	} else {
		p.SessionsWorking = nil
	}
	if p.SessionsIdle != nil && other.SessionsIdle != nil {
		*p.SessionsIdle += *other.SessionsIdle
	} else {
		p.SessionsIdle = nil
	}
	p.SessionsParked += other.SessionsParked
	if p.ParkedSavedMB != nil && other.ParkedSavedMB != nil {
		*p.ParkedSavedMB += *other.ParkedSavedMB
	} else {
		p.ParkedSavedMB = nil
	}
	if p.IdleRSSMB != nil && other.IdleRSSMB != nil {
		*p.IdleRSSMB += *other.IdleRSSMB
	} else {
		p.IdleRSSMB = nil
	}
	if p.IdleEligibleRSSMB != nil && other.IdleEligibleRSSMB != nil {
		*p.IdleEligibleRSSMB += *other.IdleEligibleRSSMB
	} else {
		p.IdleEligibleRSSMB = nil
	}
	if p.IdleEligible != nil && other.IdleEligible != nil {
		*p.IdleEligible += *other.IdleEligible
	} else {
		p.IdleEligible = nil
	}
	if p.Viewers != nil && other.Viewers != nil {
		*p.Viewers += *other.Viewers
	} else {
		p.Viewers = nil
	}
	if p.LastInput != nil && other.LastInput != nil {
		if *other.LastInput > *p.LastInput {
			*p.LastInput = *other.LastInput
		}
	} else {
		p.LastInput = nil
	}
	if p.IdleReasons == nil {
		p.IdleReasons = map[string]int{}
	}
	for why, count := range other.IdleReasons {
		p.IdleReasons[why] += count
	}
}

func EmptyParkMetrics() *ParkMetrics {
	rss, saved, eligibleRSS, eligible, idle, working, viewers, input := 0.0, 0.0, 0.0, 0, 0, 0, 0, 0.0
	// Viewers starts at 0 so a sum over fleets that each said is theirs; one
	// fleet that did not say (any machine but a person's pod) makes it nil.
	// LastInput likewise: the newest over fleets that each said, else nil.
	return &ParkMetrics{SessionsWorking: &working, SessionsIdle: &idle, IdleRSSMB: &rss, ParkedSavedMB: &saved, IdleEligible: &eligible, IdleEligibleRSSMB: &eligibleRSS, IdleReasons: map[string]int{}, Viewers: &viewers, LastInput: &input}
}
