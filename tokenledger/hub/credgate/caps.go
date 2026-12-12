package credgate

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
)

// What a core understands beyond the wire every version speaks. The core
// names them on /version (to a caller key it knows); the hub asks before it
// lets a setting put a field into claims that an older core would refuse
// outright — its claims decoder refuses unknown fields, so the whole call
// fails, not just the new part (claude-fleet#5928).
const (
	// CapLeaseProviders: the core reads Claims.LeaseProviders on a lease.
	CapLeaseProviders = "lease_providers"
)

// CoreCaps is every capability this build's core has.
var CoreCaps = []string{CapLeaseProviders}

// Caps asks the core what it understands (GET /version with the hub's key).
// A core older than the list answers none; a core that cannot be asked is
// *Unavailable.
func (r *Remote) Caps(ctx context.Context) ([]string, error) {
	cctx, cancel := context.WithTimeout(ctx, r.cfg.Timeout)
	defer cancel()
	hr, err := http.NewRequestWithContext(cctx, http.MethodGet, r.cfg.URL+"/version", nil)
	if err != nil {
		return nil, &Unavailable{Why: "version: bad core URL"}
	}
	hr.Header.Set("Authorization", "Bearer "+r.cfg.Key)
	resp, err := r.cfg.Client.Do(hr)
	if err != nil {
		return nil, &Unavailable{Why: "version: " + transportWhy(err)}
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 64<<10))
	if err != nil || resp.StatusCode != http.StatusOK {
		return nil, &Unavailable{Why: fmt.Sprintf("version: the core answered %d", resp.StatusCode), Status: resp.StatusCode}
	}
	var ans struct {
		Caps []string `json:"caps"`
	}
	if err := json.Unmarshal(raw, &ans); err != nil {
		return nil, &Unavailable{Why: "version: the answer is not the core's", Status: resp.StatusCode}
	}
	return ans.Caps, nil
}

// HasCap is whether caps names c.
func HasCap(caps []string, c string) bool {
	for _, x := range caps {
		if x == c {
			return true
		}
	}
	return false
}
