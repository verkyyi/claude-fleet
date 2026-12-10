package server

import (
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
)

// QuotaReader is this core's reader of every source's quota (CRED-GATEWAY
// §5.6 末尾, CCQUOTA_CREDGATE_QUOTA=direct): it reads through the core a
// request would, with the pushed pauses, and files its events in this core's
// table for the hub. Its storage errors keep their text here (⑤b), as a
// route's do.
func (s *Server) QuotaReader(every time.Duration) *credgate.QuotaReader {
	return &credgate.QuotaReader{
		Core:     func() credgate.Core { return s.Core(nil) },
		Policies: credgate.TablePolicies(s.deps),
		Events:   s.deps,
		Interval: every,
		Now:      s.cfg.Now,
		Logf:     s.cfg.Logf,
	}
}
