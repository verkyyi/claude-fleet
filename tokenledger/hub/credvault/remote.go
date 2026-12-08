package credvault

import (
	"crypto/ed25519"
	"encoding/base64"
	"errors"
	"net"
	"net/url"
	"strings"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
)

// A remote source (docs/dev/CRED-GATEWAY.md §6.1): an account another core
// lends this one, leased from it like a borrowed upstream account — asked
// again at least every UpstreamRecheck, its cached access dropped the moment
// the lender withdraws it. Only a vault with Remotes set accepts one.

func (s Secret) validateRemote(provider string) error {
	r := s.Remote
	switch {
	case provider != Claude && provider != Codex:
		return errors.New("a remote source is for provider claude or codex")
	case s.RefreshToken != "" || s.SetupToken != "" || s.APIKey != "" || s.Token != "" || s.Upstream != "" ||
		s.AWSAccessKeyID != "" || s.AWSSecretAccessKey != "":
		return errors.New("a remote source holds no token of its own: the lending core refreshes it")
	case r.Owner == "" || r.Account == "" || r.CallerID == "":
		return errors.New("a remote source needs the lender's owner, account and the caller id it gave this core")
	case !strings.HasPrefix(r.Key, "fgk_"):
		return errors.New("a remote source needs the caller key (fgk_…) the lender gave this core")
	}
	if err := CoreURLOK(r.URL); err != nil {
		return errors.New("a remote source needs the lending core's URL: " + err.Error())
	}
	if seed, err := base64.StdEncoding.DecodeString(r.SignKey); err != nil || len(seed) != ed25519.SeedSize {
		return errors.New("a remote source needs the claims key (base64 Ed25519 seed) the lender knows")
	}
	return nil
}

// CoreURLOK says whether a credential gateway core may be reached at raw: https,
// or plain http only to this computer (127.0.0.0/8, ::1, localhost). A caller
// key and signed claims ride every request; over plain http off the loopback
// anyone on the path holds them (③c security review, item 4).
func CoreURLOK(raw string) error {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || u.Host == "" {
		return errors.New("not a URL")
	}
	switch u.Scheme {
	case "https":
		return nil
	case "http":
		h := u.Hostname()
		if h == "localhost" {
			return nil
		}
		if ip := net.ParseIP(h); ip != nil && ip.IsLoopback() {
			return nil
		}
		return errors.New("plain http reaches only this computer; another host needs https")
	}
	return errors.New("the scheme is https (or http to this computer)")
}

// remoteDue: a remote source is asked again every UpstreamRecheck.
func (v *Vault) remoteDue(sl *Sealer, c *corestore.Credential) bool {
	var s Secret
	if sl.Open(c.SecretSealed, &s, c.PrincipalID, c.Provider, c.Account, "secret") != nil || s.Remote == nil {
		return false
	}
	return c.RefreshedAt == nil || v.now().Sub(*c.RefreshedAt) >= UpstreamRecheck
}
