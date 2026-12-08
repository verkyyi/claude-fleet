package credgate

import (
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"sync"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
)

// Remote sources (docs/dev/CRED-GATEWAY.md §6.1, P1 ③c): a core borrowing
// an account another core lends asks the lender's /v1/gw/leases/account as
// an ordinary caller — the lease scope, its own sources on the lender's
// caller record. The lender looks only at what that key may use.

// RemoteSources is a borrowing core's RemoteLeaser.
type RemoteSources struct {
	Client *http.Client

	mu  sync.Mutex
	rem map[string]*Remote
}

var _ credvault.RemoteLeaser = (*RemoteSources)(nil)

func (rs *RemoteSources) client(r credvault.RemoteSource) (*Remote, error) {
	k := r.URL + "\x00" + r.CallerID + "\x00" + KeySHA(r.Key) + "\x00" + r.SignKey
	rs.mu.Lock()
	defer rs.mu.Unlock()
	if c := rs.rem[k]; c != nil {
		return c, nil
	}
	seed, err := base64.StdEncoding.DecodeString(r.SignKey)
	if err != nil || len(seed) != ed25519.SeedSize {
		return nil, errors.New("remote source: bad claims key")
	}
	c, err := NewRemote(RemoteConfig{URL: r.URL, Key: r.Key, CallerID: r.CallerID, SignKey: ed25519.NewKeyFromSeed(seed),
		Audience: r.Audience, Client: rs.Client})
	if err != nil {
		return nil, err
	}
	if rs.rem == nil {
		rs.rem = map[string]*Remote{}
	}
	rs.rem[k] = c
	return c, nil
}

// LeaseRemote leases r's access from its lender.
func (rs *RemoteSources) LeaseRemote(ctx context.Context, provider string, r credvault.RemoteSource) (credvault.Access, error) {
	c, err := rs.client(r)
	if err != nil {
		return credvault.Access{}, err
	}
	var acc credvault.Access
	err = c.call(ctx, "Lease", &Claims{Sub: CallerSelf(r.CallerID)}, []any{r.Owner, provider, r.Account}, []any{&acc})
	var rf *Refusal
	switch {
	case err == nil:
		return acc, nil
	case errors.As(err, &rf) && rf.Code == SourceNotLent,
		errors.Is(err, ErrNoCredential), errors.Is(err, ErrReauthRequired):
		// the lender no longer lends it: what is cached stops with it
		return credvault.Access{}, fmt.Errorf("%w: %s", credvault.ErrUpstreamWithdrawn, strings.TrimSpace(err.Error()))
	}
	return credvault.Access{}, err
}
