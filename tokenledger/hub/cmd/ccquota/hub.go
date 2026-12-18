package main

import (
	"context"
	"crypto/ed25519"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/api"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/dns"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/hubseal"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/leader"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/mcp"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/web"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/model"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/pricing"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/release"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/sshca"
)

// envOr lets an environment variable override a compiled-in default while an
// unset variable still leaves the default in place -- unlike os.Getenv alone,
// which turns "not configured" into "configured as empty".
func envOr(key, def string) string {
	if v, ok := os.LookupEnv(key); ok {
		return v
	}
	return def
}

// fleetVault builds the credential vault (claude-fleet#1415) when the fleet
// module is on AND a key is configured. The key lives in its own k8s Secret,
// never in the database the blobs are in. A key that is set but unreadable is
// fatal: starting without it would silently stop every lease.
//
// CCQUOTA_FLEET_CRED_KMS_KEY_ID moves the key into Aliyun KMS
// (claude-fleet#1417): the vault starts LOCKED and opens only when KMS unwraps
// its data key; while KMS is unreachable it stays locked — no lease, no
// store, a critical finding — and never falls back to a plain key.
func fleetVault(fleetOn bool, st *store.Store) (*credvault.Vault, error) {
	return fleetVaultFor(fleetOn, st, false)
}

// credgateRemoteSet says this hub runs with the core on its own
// (CCQUOTA_FLEET_CREDGATE_URL, the variable credgateRemote reads) — read
// before the remote client is built, for the start-up lines only.
func credgateRemoteSet() bool {
	return strings.TrimSpace(os.Getenv("CCQUOTA_FLEET_CREDGATE_URL")) != ""
}

// fleetVaultFor is fleetVault for the hub (core false: its lines as ever) or
// for `ccquota credgate serve` (core true: what the core does with it — it
// has no /v1/node/credentials of its own). A remote hub with no vault key
// says where the vault is instead of «off» (P1 acceptance).
func fleetVaultFor(fleetOn bool, st *store.Store, core bool) (*credvault.Vault, error) {
	if !fleetOn {
		return nil, nil
	}
	key, ok, err := credvault.LoadKey(os.Getenv)
	if err != nil {
		return nil, err
	}
	kmsKey := os.Getenv("CCQUOTA_FLEET_CRED_KMS_KEY_ID")
	if !ok && kmsKey == "" {
		switch {
		case core:
			log.Printf("credgate: credential vault off (set CCQUOTA_FLEET_CRED_KMS_KEY_ID, or CCQUOTA_FLEET_CRED_KEY_FILE / CCQUOTA_FLEET_CRED_KEY, to turn it on)")
		case credgateRemoteSet():
			log.Printf("fleet: the credential vault is the credential gateway core's (CCQUOTA_FLEET_CREDGATE_URL) — this hub holds no vault key")
		default:
			log.Printf("fleet: credential vault off (set CCQUOTA_FLEET_CRED_KMS_KEY_ID, or CCQUOTA_FLEET_CRED_KEY_FILE / CCQUOTA_FLEET_CRED_KEY, to turn it on)")
		}
		return nil, nil
	}
	minTTL := credvault.DefaultMinTTL
	if v := os.Getenv("CCQUOTA_FLEET_CRED_MIN_TTL"); v != "" {
		d, err := time.ParseDuration(v)
		if err != nil || d <= 0 {
			return nil, fmt.Errorf("CCQUOTA_FLEET_CRED_MIN_TTL: %q is not a positive duration", v)
		}
		minTTL = d
	}
	vault := &credvault.Vault{Store: st, MinTTL: minTTL, Refresher: &credvault.HTTPRefresher{
		ClaudeTokenURL: os.Getenv("CCQUOTA_FLEET_CLAUDE_TOKEN_URL"),
		CodexTokenURL:  os.Getenv("CCQUOTA_FLEET_CODEX_TOKEN_URL"),
	}}
	// Borrowed Codex accounts (claude-fleet#5846): this hub leases them from
	// an upstream hub's /v1/svc/credentials and never refreshes them itself.
	if u := strings.TrimSpace(os.Getenv("CCQUOTA_FLEET_CRED_UPSTREAM_URL")); u != "" {
		tf := os.Getenv("CCQUOTA_FLEET_CRED_UPSTREAM_TOKEN_FILE")
		if tf == "" {
			return nil, fmt.Errorf("CCQUOTA_FLEET_CRED_UPSTREAM_URL needs CCQUOTA_FLEET_CRED_UPSTREAM_TOKEN_FILE (a service token with creds:lease)")
		}
		vault.Upstream = &credvault.Upstream{URL: u, TokenFile: tf}
		log.Printf("fleet: borrowed Codex accounts lease from upstream %s", u)
	}
	if kmsKey == "" {
		sealer, err := credvault.NewSealer(key)
		if err != nil {
			return nil, err
		}
		vault.Sealer = sealer
		if core {
			log.Printf("credgate: credential vault on — the sources are held and refreshed here; nodes lease them through the hub")
		} else {
			log.Printf("fleet: credential vault on — nodes lease at /v1/node/credentials, audit at /credentials")
		}
		return vault, nil
	}

	env, err := kmsEnvelope(kmsKey, st)
	if err != nil {
		return nil, err
	}
	if ok {
		env.Legacy = key
	}
	vault.SetLocked("unwrapping the data key from KMS", time.Now())
	log.Printf("fleet: credential vault on, key in KMS %s — locked until KMS unwraps it", kmsKey)
	go credvault.KeepUnlocked(context.Background(), vault, env, 15*time.Second, 5*time.Minute,
		func(locked bool, detail string) {
			a := store.CredAudit{Action: store.CredUnlock, Detail: "ok: " + detail}
			if locked {
				a.Detail = "LOCKED: " + detail
				log.Printf("credvault: ALERT vault LOCKED — no credential is issued until KMS answers: %s", detail)
			} else {
				log.Printf("credvault: vault unlocked — %s", detail)
			}
			if err := st.AddCredAudit(a); err != nil {
				log.Printf("credvault: audit unlock: %v", err)
			}
		})
	return vault, nil
}

// fleetRefreshVia wires how the vault refreshes a token (claude-fleet#1490).
// CCQUOTA_FLEET_OAUTH_REFRESH_VIA=node hands the one POST to an admin node
// whose network the provider accepts — the hub in Shenzhen cannot refresh a
// Codex token itself (auth.openai.com answers 403
// unsupported_country_region_territory) and must not keep trying from there.
// =relay (claude-fleet#1976) posts a Codex refresh to the Singapore relay's
// /openai-auth/ route (CCQUOTA_FLEET_CRED_RELAY_URL) with the hub's own pass,
// so no machine's memory ever holds the refresh token and no machine needs to
// be online; a relay that cannot be asked — and a Claude refresh — falls back
// to the node path. Unset or "direct" keeps the hub posting from its own
// network, exactly as before; anything else refuses to start rather than guess.
func fleetRefreshVia(srv *api.Server, vault *credvault.Vault) error {
	// A member's own sign-in (claude-fleet#4035) exchanges its code the way
	// refreshes go: direct from here, else through an admin node (the relay
	// route below is a Codex refresh's only).
	if vault != nil {
		srv.OAuthExchange = api.DirectOAuthExchange(map[string]string{
			"claude": os.Getenv("CCQUOTA_FLEET_CLAUDE_TOKEN_URL"), "codex": os.Getenv("CCQUOTA_FLEET_CODEX_TOKEN_URL")})
	}
	switch v := strings.ToLower(strings.TrimSpace(os.Getenv("CCQUOTA_FLEET_OAUTH_REFRESH_VIA"))); v {
	case "":
		return nil
	case "direct":
		if vault != nil {
			log.Printf("fleet: credential refreshes are posted from the hub's own network (CCQUOTA_FLEET_OAUTH_REFRESH_VIA=direct); no node or relay is needed")
		}
		return nil
	case "node", "relay":
		if vault == nil {
			log.Printf("fleet: CCQUOTA_FLEET_OAUTH_REFRESH_VIA=%s set, but the credential vault is off — nothing to relay", v)
			return nil
		}
		node := &credvault.ProxyRefresher{Via: srv.NodeOAuthRefresh}
		srv.OAuthExchange = srv.NodeOAuthExchangeFunc()
		if v == "node" {
			vault.Refresher = node
			log.Printf("fleet: credential refreshes are relayed through an online admin node (CCQUOTA_FLEET_OAUTH_REFRESH_VIA=node); none online = refresh_unavailable")
			return nil
		}
		url := strings.TrimSpace(os.Getenv("CCQUOTA_FLEET_CRED_RELAY_URL"))
		if url == "" {
			return errors.New("CCQUOTA_FLEET_OAUTH_REFRESH_VIA=relay needs CCQUOTA_FLEET_CRED_RELAY_URL (the Singapore relay, docs/CRED-RELAY.md)")
		}
		if len(srv.SessionCredKey) == 0 {
			return errors.New("CCQUOTA_FLEET_OAUTH_REFRESH_VIA=relay needs CCQUOTA_FLEET_SESSION_CRED_KEY — the hub signs its relay pass with it")
		}
		vault.Refresher = &credvault.RelayRefresher{URL: url, Pass: srv.HubRelayPass, Fallback: node}
		log.Printf("fleet: OpenAI credential refreshes go through the relay %s (CCQUOTA_FLEET_OAUTH_REFRESH_VIA=relay); relay down = an admin node, Claude = an admin node", url)
		return nil
	default:
		return fmt.Errorf("CCQUOTA_FLEET_OAUTH_REFRESH_VIA: %q is not relay, node or direct", v)
	}
}

// fleetHubQuota wires the hub reading every pool subscription's quota itself
// through the Singapore relay (claude-fleet#2169), or straight from the
// upstreams where the hub's own network may reach them:
//
//	CCQUOTA_FLEET_HUB_QUOTA=relay           on; needs CCQUOTA_FLEET_CRED_RELAY_URL
//	                                        and CCQUOTA_FLEET_SESSION_CRED_KEY
//	CCQUOTA_FLEET_HUB_QUOTA=direct          on, no relay: api.anthropic.com and
//	                                        chatgpt.com from the hub itself; needs
//	                                        neither, signs and accepts no pass
//	CCQUOTA_FLEET_HUB_QUOTA_INTERVAL=5m     between reads (at least 1m)
//
// Unset or "off" leaves srv.HubQuota nil: nothing is read, no quota pass is
// signed or accepted, and every reading on the page is a node's — exactly as
// before. Anything else refuses to start rather than guess.
//
// With a remote core (CCQUOTA_FLEET_CREDGATE_URL) only "core" or off: the
// core reads, the hub files the readings it reports.
func fleetHubQuota(srv *api.Server, vault *credvault.Vault) error {
	v := strings.ToLower(strings.TrimSpace(os.Getenv("CCQUOTA_FLEET_HUB_QUOTA")))
	if srv.CredRemote != nil {
		// A remote core (CRED-GATEWAY §5.6 末尾): the hub holds no credential
		// to read with — the core reads (CCQUOTA_CREDGATE_QUOTA=direct on
		// it) and this hub files each reading from the core's events.
		switch v {
		case "", "off":
			return nil
		case "core":
			every, err := hubQuotaInterval()
			if err != nil {
				return err
			}
			srv.HubQuota = &api.HubQuota{AtCore: true, Interval: every}
			log.Printf("fleet: the credential gateway core reads every pool subscription's quota (CCQUOTA_FLEET_HUB_QUOTA=core); this hub files its readings every %s round, from the core's events", every)
			return nil
		case "relay", "direct":
			return fmt.Errorf("CCQUOTA_FLEET_HUB_QUOTA=%s: with CCQUOTA_FLEET_CREDGATE_URL this hub holds no credential to read with — "+
				"set CCQUOTA_CREDGATE_QUOTA=direct on the core and CCQUOTA_FLEET_HUB_QUOTA=core here (docs/dev/CRED-GATEWAY.md §5.6)", v)
		default:
			return fmt.Errorf("CCQUOTA_FLEET_HUB_QUOTA: %q is not core or off (a remote credential gateway core)", v)
		}
	}
	switch v {
	case "", "off":
		return nil
	case "core":
		return errors.New("CCQUOTA_FLEET_HUB_QUOTA=core needs a remote credential gateway core (CCQUOTA_FLEET_CREDGATE_URL); this hub holds the vault — use direct or relay")
	case "relay", "direct":
		if vault == nil {
			log.Printf("fleet: CCQUOTA_FLEET_HUB_QUOTA=%s set, but the credential vault is off — no credential to read", v)
			return nil
		}
		url := ""
		if v == "relay" {
			url = strings.TrimSpace(os.Getenv("CCQUOTA_FLEET_CRED_RELAY_URL"))
			if url == "" {
				return errors.New("CCQUOTA_FLEET_HUB_QUOTA=relay needs CCQUOTA_FLEET_CRED_RELAY_URL (the Singapore relay, docs/CRED-RELAY.md)")
			}
			if len(srv.SessionCredKey) == 0 {
				return errors.New("CCQUOTA_FLEET_HUB_QUOTA=relay needs CCQUOTA_FLEET_SESSION_CRED_KEY — the hub signs its quota pass with it")
			}
		}
		every, err := hubQuotaInterval()
		if err != nil {
			return err
		}
		if v == "direct" {
			srv.HubQuota = &api.HubQuota{Direct: true, Interval: every}
			log.Printf("fleet: the hub reads every pool subscription's quota itself, straight from the upstreams, every %s (CCQUOTA_FLEET_HUB_QUOTA=direct)", every)
			return nil
		}
		srv.HubQuota = &api.HubQuota{RelayURL: url, Interval: every}
		log.Printf("fleet: the hub reads every pool subscription's quota itself through the relay %s every %s (CCQUOTA_FLEET_HUB_QUOTA=relay)", url, every)
		return nil
	default:
		return fmt.Errorf("CCQUOTA_FLEET_HUB_QUOTA: %q is not relay, direct or off", v)
	}
}

// hubQuotaInterval is CCQUOTA_FLEET_HUB_QUOTA_INTERVAL (default 5m, at least
// 1m). With the core reading it should be the core's own interval: the pages
// call a reading older than two rounds stale.
func hubQuotaInterval() (time.Duration, error) {
	every := api.DefaultHubQuotaInterval
	if raw := strings.TrimSpace(os.Getenv("CCQUOTA_FLEET_HUB_QUOTA_INTERVAL")); raw != "" {
		d, err := time.ParseDuration(raw)
		if err != nil || d < api.MinHubQuotaInterval {
			return 0, fmt.Errorf("CCQUOTA_FLEET_HUB_QUOTA_INTERVAL: %q is not a duration of at least %s", raw, api.MinHubQuotaInterval)
		}
		every = d
	}
	return every, nil
}

// kmsEnvelope builds the KMS client from CCQUOTA_FLEET_CRED_KMS_ENDPOINT (or
// _REGION) and the hub's Aliyun identity (credvault.CredsFromEnv). An identity
// that is missing does not stop the hub: every unlock fails with that reason,
// which is the locked vault + critical finding the operator needs to see.
func kmsEnvelope(keyID string, st *store.Store) (*credvault.Envelope, error) {
	endpoint := os.Getenv("CCQUOTA_FLEET_CRED_KMS_ENDPOINT")
	if endpoint == "" {
		region := os.Getenv("CCQUOTA_FLEET_CRED_KMS_REGION")
		if region == "" {
			return nil, errors.New("CCQUOTA_FLEET_CRED_KMS_KEY_ID needs CCQUOTA_FLEET_CRED_KMS_REGION (the key's region id) or CCQUOTA_FLEET_CRED_KMS_ENDPOINT")
		}
		endpoint = credvault.KMSRegionEndpoint(region)
	} else if !strings.Contains(endpoint, "://") {
		endpoint = "https://" + endpoint
	}
	creds, source, err := credvault.CredsFromEnv(os.Getenv, nil)
	if err != nil {
		cerr := err
		creds = func(context.Context) (credvault.AliyunCreds, error) { return credvault.AliyunCreds{}, cerr }
		source = "none"
	}
	if source == "static-key" {
		log.Printf("fleet: KMS identity is a static AccessKey — whoever holds that Secret can unwrap the vault too; use RRSA or an instance role")
	}
	log.Printf("fleet: KMS %s, identity %s", endpoint, source)
	return &credvault.Envelope{KMS: &credvault.AliyunKMS{Endpoint: endpoint, Creds: creds}, KeyID: keyID, Store: st}, nil
}

// fleetEnabled reports CCQUOTA_FLEET=1, the one switch for the whole fleet
// module (claude-fleet#1408). Anything else — unset, empty, 0 — is off, and off
// is today's hub and agent exactly.
func fleetEnabled() bool {
	return os.Getenv("CCQUOTA_FLEET") == "1"
}

// scheduleLimitsFromEnv reads CCQUOTA_FLEET_SCHEDULE_LIMITS (task PVG9):
// {"<principal>":{"tasks":N,"daily_slots":N,"daily_starts":N,"concurrent":N}}. Unset is no
// overrides. A value that does not parse, or names a number out of range, is
// logged and dropped as a whole — the hub still starts, on the defaults.
func scheduleLimitsFromEnv(getenv func(string) string) store.ScheduleOverrides {
	o, err := store.ParseScheduleOverrides(getenv("CCQUOTA_FLEET_SCHEDULE_LIMITS"))
	if err != nil {
		log.Printf("CCQUOTA_FLEET_SCHEDULE_LIMITS ignored, every owner keeps the default schedule limits: %v", err)
		return nil
	}
	if len(o) > 0 {
		log.Printf("schedule limits: %d owner override(s) from CCQUOTA_FLEET_SCHEDULE_LIMITS", len(o))
	}
	return o
}

// loadFleetCerts wires the SSH certificate authority (claude-fleet#1412).
// CCQUOTA_FLEET_SSH_CA_KEY names the CA private key file — mounted from its
// own k8s Secret, never stored in the database. Unset: no certificates. Set
// but unreadable: the hub refuses to start rather than run half-configured.
func loadFleetCerts(srv *api.Server) error {
	routes, err := api.ParseFleetRoutes(os.Getenv("CCQUOTA_FLEET_ROUTES"))
	if err != nil {
		return err
	}
	srv.FleetRoutes = routes
	srv.FleetPublicURL = os.Getenv("CCQUOTA_FLEET_PUBLIC_URL")
	if v := strings.TrimSpace(os.Getenv("CCQUOTA_MCP_PUBLIC_URL")); v != "" {
		o, err := api.PublicHostOrigin(v)
		if err != nil || !strings.HasPrefix(o, "https://") {
			return fmt.Errorf("CCQUOTA_MCP_PUBLIC_URL: want an https origin, got %q", v)
		}
		srv.MCPPublicURL = o
	}
	if err := srv.ConfigurePortal(os.Getenv("CCQUOTA_PORTAL"), os.Getenv("CCQUOTA_PORTAL_ALIASES"), os.Getenv("CCQUOTA_WECHAT_PUBLIC_URL")); err != nil {
		return err
	}
	// A host's own browser-facing address (task PNWW, api/edge.go).
	if srv.PublicHosts, err = api.ParseHostMap(os.Getenv("CCQUOTA_PUBLIC_HOSTS"), api.PublicHostOrigin); err != nil {
		return fmt.Errorf("CCQUOTA_PUBLIC_HOSTS: %w", err)
	}
	srv.PreviewDomain = os.Getenv("CCQUOTA_PREVIEW_BASE_DOMAIN")
	srv.PreviewHubAliases = strings.FieldsFunc(os.Getenv("CCQUOTA_PREVIEW_HUB_ALIASES"), func(r rune) bool { return r == ',' || r == ' ' })
	if err := srv.ValidatePreviewConfig(); err != nil {
		return err
	}
	srv.FleetDistDir = os.Getenv("CCQUOTA_FLEET_DIST_DIR")
	srv.FleetJoinScriptURL = os.Getenv("CCQUOTA_FLEET_JOIN_SCRIPT_URL")
	// The client follows stable through this hub (claude-fleet#1805). Where it
	// comes from, first that answers (claude-fleet#4847): pushed to the release
	// store by the train (claude-fleet#2772) · an upstream hub's signed
	// releases (CCQUOTA_FLEET_UPSTREAM_HUB) · GitHub, ONLY when
	// CCQUOTA_FLEET_STABLE_REPO names a repo · else the image's packed client.
	// Unset (or "off") never asks GitHub.
	repo := os.Getenv("CCQUOTA_FLEET_STABLE_REPO")
	github := repo != "" && repo != "off"
	srv.Stable = &api.StableSource{Offline: !github, Upstream: strings.TrimRight(strings.TrimSpace(os.Getenv("CCQUOTA_FLEET_UPSTREAM_HUB")), "/")}
	if github {
		srv.Stable.Repo = repo
	}
	// 我的用量's task titles and batches (claude-fleet#3227): GitHub's REST
	// API, cached; off with the stable lookup. The token is optional.
	if repo != "off" {
		srv.IssueMeta = &api.GitHubIssueMeta{Token: os.Getenv("CCQUOTA_GITHUB_ISSUES_TOKEN")}
	}
	if err := loadFleetReleases(srv); err != nil {
		return err
	}
	if err := loadFleetAccountKey(srv); err != nil {
		return err
	}
	issueMetaViaApp(srv)
	if up := srv.Stable.Upstream; up != "" {
		switch {
		case srv.Releases == nil:
			return errors.New("CCQUOTA_FLEET_UPSTREAM_HUB needs a release store to keep what it takes: set CCQUOTA_FLEET_RELEASE_DIR and CCQUOTA_FLEET_RELEASE_ROOT (the upstream's " + up + "/v1/fleet/release/key)")
		case !srv.Releases.TrainSigned():
			return errors.New("CCQUOTA_FLEET_UPSTREAM_HUB serves the upstream's signatures, never its own: unset CCQUOTA_FLEET_RELEASE_KEY (keep CCQUOTA_FLEET_RELEASE_ROOT)")
		case !strings.HasPrefix(up, "https://") && !strings.HasPrefix(up, "http://"):
			return fmt.Errorf("CCQUOTA_FLEET_UPSTREAM_HUB %q is not a URL", up)
		}
		log.Printf("fleet: stable follows the upstream hub %s (its signed releases, checked against CCQUOTA_FLEET_RELEASE_ROOT)", up)
	}
	switch {
	case srv.Stable.Offline && srv.Stable.Upstream == "" && srv.Releases == nil:
		srv.Stable = nil
	case !srv.Stable.Offline || srv.Stable.Upstream != "":
		srv.Stable.Commit() // the first lookup (none once a publish landed), in the background
	}
	path := os.Getenv("CCQUOTA_FLEET_SSH_CA_KEY")
	if path == "" {
		log.Printf("fleet: no CCQUOTA_FLEET_SSH_CA_KEY — connection certificates are off")
		return nil
	}
	ca, err := sshca.Load(path)
	if err != nil {
		return fmt.Errorf("CCQUOTA_FLEET_SSH_CA_KEY: %w", err)
	}
	srv.SSHCA = ca
	log.Printf("fleet: SSH user CA %s — 12h certificates at /connect and `fleet login`", ca.Fingerprint())
	return loadFleetHostCA(srv)
}

// loadFleetHostCA arms host certificates (claude-fleet T743):
// CCQUOTA_FLEET_SSH_HOST_CA_KEY names the HOST CA's private key — generated on
// its own (never derived from, nor computable from, the user CA), mounted from
// its own Secret (ccquota-ssh-host-ca, optional). Unset, or the file not there
// (the Secret not made yet): no host certificates, as before. Unreadable, or
// the user CA's own key: the hub refuses to start.
func loadFleetHostCA(srv *api.Server) error {
	path := os.Getenv("CCQUOTA_FLEET_SSH_HOST_CA_KEY")
	if path == "" {
		return nil
	}
	if _, err := os.Stat(path); errors.Is(err, os.ErrNotExist) {
		log.Printf("fleet: CCQUOTA_FLEET_SSH_HOST_CA_KEY %s is not there (its Secret not made yet) — host certificates are off", path)
		return nil
	}
	hca, err := sshca.Load(path)
	if err != nil {
		return fmt.Errorf("CCQUOTA_FLEET_SSH_HOST_CA_KEY: %w", err)
	}
	if srv.SSHCA != nil && hca.PublicKey() == srv.SSHCA.PublicKey() {
		return errors.New("CCQUOTA_FLEET_SSH_HOST_CA_KEY is the user CA's own key: generate the host CA on its own (deploy/k8s/RUNBOOK.md)")
	}
	srv.SSHHostCA = hca
	log.Printf("fleet: SSH host CA %s — 30-day host certificates for home machines' entry keys", hca.Fingerprint())
	return nil
}

// loadFleetAccountKey arms the admin seat's account tickets (claude-fleet
// #3557, EPIC #3500 C15): CCQUOTA_FLEET_ACCOUNT_KEY names the ed25519 key file
// (its own Secret — never the release key) the hub signs every account op to
// an admin seat with. No key: no ticket, no seat is sent anything — account
// ops go to an admin login's agent as before. A key that cannot be read: the
// hub refuses to start.
func loadFleetAccountKey(srv *api.Server) error {
	path := os.Getenv("CCQUOTA_FLEET_ACCOUNT_KEY")
	if path == "" {
		return nil
	}
	b, err := os.ReadFile(path)
	if err != nil {
		if m := checkUnmounted(path); m != "" && errors.Is(err, os.ErrNotExist) {
			log.Printf("fleet: check: CCQUOTA_FLEET_ACCOUNT_KEY %s is on %s, which only the new render mounts — not checked; the real start reads it", path, m)
			return nil
		}
		return fmt.Errorf("CCQUOTA_FLEET_ACCOUNT_KEY: %w", err)
	}
	key, err := release.LoadPrivateKey(b)
	if err != nil {
		return fmt.Errorf("CCQUOTA_FLEET_ACCOUNT_KEY: %w", err)
	}
	srv.SetAccountKey(key)
	log.Printf("fleet: account-op tickets on — admin seats get account ops (key %s)", release.KeyID(key.Public().(ed25519.PublicKey)))
	return nil
}

// loadFleetReleases wires the node release store (claude-fleet#2335).
// CCQUOTA_FLEET_RELEASE_KEY names the ed25519 signing key file (its own k8s
// Secret, never the database); CCQUOTA_FLEET_RELEASE_DIR the volume releases
// are kept on (the cluster's OSS bucket, mounted); CCQUOTA_FLEET_RELEASE_ARTIFACTS
// the pinned Claude Code / Codex installers; CCQUOTA_FLEET_RELEASE_PLATFORMS the
// <os>-<arch> list a release must carry release.json's pins for (default
// darwin-arm64 — a build missing one is refused, claude-fleet#2631);
// CCQUOTA_FLEET_RELEASE_NPM the registries a missing Claude Code is fetched
// from (default npm, then npmmirror); CCQUOTA_FLEET_RELEASE_PREV_KEY the key
// the signing key replaced (it vouches for the new one);
// CCQUOTA_FLEET_RELEASE_KEEP how many releases the store keeps (default
// api.ReleaseKeep = 3; unset, not a number or < 1 = the default).
//
// The signing key's home is the release train, not here (claude-fleet#3559):
// CCQUOTA_FLEET_RELEASE_ROOT is the offline root's PUBLIC key (`ed25519
// <base64>`, or a file holding it) — with it and no CCQUOTA_FLEET_RELEASE_KEY
// the hub keeps releases the train signs (fleet_release_sign.go); with both,
// it still signs itself but hands machines the root (the migration's step A).
// CCQUOTA_FLEET_RELEASE_REVOKED names the root's revocation list to hand out at
// once (/v1/fleet/release/revoked). Neither key: no releases. A key that cannot
// be read, or one without a dir: the hub refuses to start.
// releaseKeep reads CCQUOTA_FLEET_RELEASE_KEEP: a whole number ≥ 1, else
// api.ReleaseKeep (an unreadable value is said once, never fatal).
func releaseKeep(v string) int {
	v = strings.TrimSpace(v)
	if v == "" {
		return api.ReleaseKeep
	}
	n, err := strconv.Atoi(v)
	if err != nil || n < 1 {
		log.Printf("fleet: CCQUOTA_FLEET_RELEASE_KEEP=%q is not a whole number ≥ 1 — keeping %d releases", v, api.ReleaseKeep)
		return api.ReleaseKeep
	}
	return n
}

func loadFleetReleases(srv *api.Server) error {
	path := os.Getenv("CCQUOTA_FLEET_RELEASE_KEY")
	rootSpec := strings.TrimSpace(os.Getenv("CCQUOTA_FLEET_RELEASE_ROOT"))
	if path == "" && rootSpec == "" {
		log.Printf("fleet: no CCQUOTA_FLEET_RELEASE_KEY / _ROOT — node releases are off")
		return nil
	}
	var key ed25519.PrivateKey
	if path != "" {
		b, err := os.ReadFile(path)
		if err != nil {
			if m := checkUnmounted(path); m != "" && errors.Is(err, os.ErrNotExist) {
				log.Printf("fleet: check: CCQUOTA_FLEET_RELEASE_KEY %s is on %s, which only the new render mounts — not checked; the real start reads it", path, m)
				return nil
			}
			return fmt.Errorf("CCQUOTA_FLEET_RELEASE_KEY: %w", err)
		}
		if key, err = release.LoadPrivateKey(b); err != nil {
			return fmt.Errorf("CCQUOTA_FLEET_RELEASE_KEY: %w", err)
		}
	}
	var root ed25519.PublicKey
	if rootSpec != "" {
		rb := []byte(rootSpec)
		if !strings.HasPrefix(rootSpec, "ed25519 ") {
			var err error
			if rb, err = os.ReadFile(rootSpec); err != nil {
				return fmt.Errorf("CCQUOTA_FLEET_RELEASE_ROOT: %w", err)
			}
		}
		var err error
		if root, err = release.ParsePublicKey(rb); err != nil {
			return fmt.Errorf("CCQUOTA_FLEET_RELEASE_ROOT: %w", err)
		}
	}
	dir := os.Getenv("CCQUOTA_FLEET_RELEASE_DIR")
	if dir == "" {
		return errors.New("CCQUOTA_FLEET_RELEASE_KEY / _ROOT is set but CCQUOTA_FLEET_RELEASE_DIR is not")
	}
	repo := srv.Stable.Repo
	if repo == "" {
		repo = "verkyyi/claude-fleet"
	}
	srv.Releases = &api.ReleaseStore{Dir: dir, Key: key, Root: root, RevokedFile: os.Getenv("CCQUOTA_FLEET_RELEASE_REVOKED"), Repo: repo, Source: srv.Stable,
		DistDir: srv.FleetDistDir, DistSrc: SrcDigest, ArtifactsDir: os.Getenv("CCQUOTA_FLEET_RELEASE_ARTIFACTS"),
		Platforms:     strings.Fields(os.Getenv("CCQUOTA_FLEET_RELEASE_PLATFORMS")),
		NPMRegistries: strings.Fields(os.Getenv("CCQUOTA_FLEET_RELEASE_NPM")),
		Keep:          releaseKeep(os.Getenv("CCQUOTA_FLEET_RELEASE_KEEP"))}
	// CCQUOTA_FLEET_RELEASE_PREV_KEY: the key this one replaced, kept for the
	// overlap — it vouches for the new one at key-endorsement, and every
	// client that pinned it takes the new key by itself (claude-fleet#3162)
	if pp := os.Getenv("CCQUOTA_FLEET_RELEASE_PREV_KEY"); pp != "" {
		pb, err := os.ReadFile(pp)
		if err != nil {
			return fmt.Errorf("CCQUOTA_FLEET_RELEASE_PREV_KEY: %w", err)
		}
		if srv.Releases.PrevKey, err = release.LoadPrivateKey(pb); err != nil {
			return fmt.Errorf("CCQUOTA_FLEET_RELEASE_PREV_KEY: %w", err)
		}
	}
	srv.Stable.OnStable = srv.Releases.OnStable
	// each new stable told to every node at once (claude-fleet#3146)
	srv.Releases.OnPromote = srv.BroadcastRelease
	// never prune a release the canary's hold or a live machine / pod still
	// needs (hub-release-store-fills-disk)
	srv.Releases.InUse = func() []string { return srv.ReleasesInUse(time.Now()) }
	srv.Stable.Local = srv.Releases
	// who may push a stable (claude-fleet#2772): the release workflows' GitHub
	// OIDC token, or a publish-only bearer (its own k8s Secret) as the fallback
	srv.Releases.Publish = &api.PublishAuth{
		Audience:  os.Getenv("CCQUOTA_FLEET_PUBLISH_AUDIENCE"),
		JWKSURL:   os.Getenv("CCQUOTA_FLEET_PUBLISH_JWKS_URL"),
		Token:     strings.TrimSpace(os.Getenv("CCQUOTA_FLEET_PUBLISH_TOKEN")),
		CacheFile: filepath.Join(dir, ".publish-jwks.json"),
	}
	if key == nil {
		log.Printf("fleet: node releases in %s, signed by the release train under the root %s — no signing key here", dir, release.KeyID(root))
	} else {
		log.Printf("fleet: node releases in %s, signed by %s", dir, release.KeyID(key.Public().(ed25519.PublicKey)))
	}
	return nil
}

// issueMetaViaApp: the hub's GitHub reads (issue states, 我的用量's titles)
// carry the GitHub App's installation token (claude-fleet#4881) — anonymous
// ones share the cluster's address and run out of GitHub's 60 an hour, which
// left every legacy task "issue state unknown". The App's Secret is mounted at
// CCQUOTA_FLEET_FEEDBACK_GH_DIR (the feedback desk's name, kept for the
// deployment). CCQUOTA_GITHUB_ISSUES_TOKEN, when set, stays the fallback; no
// App ⇒ byte for byte as before.
func issueMetaViaApp(srv *api.Server) {
	im, ok := srv.IssueMeta.(*api.GitHubIssueMeta)
	if !ok || im == nil {
		return
	}
	app, err := api.LoadGitHubApp(os.Getenv("CCQUOTA_FLEET_FEEDBACK_GH_DIR"))
	switch {
	case err != nil:
		log.Printf("fleet: GitHub App off — %v", err)
		return
	case app == nil:
		return
	}
	im.TokenSource = app.Token
	log.Printf("fleet: GitHub issue reads carry the App's installation token (GitHub App %s)", app.AppID)
}

func orNone(s string) string {
	if s == "" {
		return "(none)"
	}
	return s
}

// checkUnmounted: the mount path, among CCQUOTA_CHECK_UNMOUNTED, that holds
// path — "" when none does. hub-deploy's pre-switch check runs the new env with
// the live pod's volumes and names there the mounts only the new render has
// (claude-fleet#2366); nothing else sets it.
func checkUnmounted(path string) string {
	for _, m := range strings.Fields(os.Getenv("CCQUOTA_CHECK_UNMOUNTED")) {
		m = filepath.Clean(m)
		if m != "/" && (path == m || strings.HasPrefix(filepath.Clean(path), m+"/")) {
			return m
		}
	}
	return ""
}

// envOrFile reads a secret from NAME_FILE (a Secret mount) or NAME.
func envOrFile(name string) (string, error) {
	v := strings.TrimSpace(os.Getenv(name))
	if path := os.Getenv(name + "_FILE"); path != "" {
		b, err := os.ReadFile(path)
		if err != nil {
			return "", fmt.Errorf("%s_FILE: %w", name, err)
		}
		v = strings.TrimSpace(string(b))
	}
	return v, nil
}

// replicaConfig reads CCQUOTA_REPLICA (this replica's name — the pod name),
// CCQUOTA_REPLICA_URL (where the other replicas reach this one, in-cluster) and
// CCQUOTA_REPLICA_TOKEN[_FILE] (their shared token, from a k8s Secret). None
// set: a single hub. Some but not all: refused (claude-fleet#2124).
func replicaConfig(srv *api.Server) error {
	tok, err := envOrFile("CCQUOTA_REPLICA_TOKEN")
	if err != nil {
		return err
	}
	r, err := api.ParseReplica(os.Getenv, tok)
	if err != nil {
		return err
	}
	srv.Replica = r
	return nil
}

// loadSessionCreds wires session passes for untrusted machines
// (claude-fleet#1969): CCQUOTA_FLEET_SESSION_CRED_KEY[_FILE] is the signing
// key (its own k8s Secret, never the database);
// CCQUOTA_FLEET_SESSION_CRED_VERIFY_TOKEN[_FILE] admits the cluster
// credential proxy and the relay to /verify;
// CCQUOTA_FLEET_CREDPROXY_TOKEN[_FILE] admits `ccquota credproxy` to
// resolve (claude-fleet#1973). No key: the routes answer 503
// and nothing else changes. A key that is set but unreadable is fatal.
func loadSessionCreds(srv *api.Server) error {
	key, ok, err := api.LoadSessionCredKey(os.Getenv)
	if err != nil {
		return err
	}
	if !ok {
		if credgateRemoteSet() {
			log.Printf("fleet: session passes are the credential gateway core's (CCQUOTA_FLEET_CREDGATE_URL) — this hub holds no pass key")
		} else {
			log.Printf("fleet: no CCQUOTA_FLEET_SESSION_CRED_KEY — session passes are off")
		}
		return nil
	}
	srv.SessionCredKey = key
	// A rotation's overlap (claude-fleet#4138): the retiring key still
	// verifies and renews; unset = one key, as before.
	prev, ok, err := api.LoadSessionCredKeyPrev(os.Getenv)
	if err != nil {
		return err
	}
	if ok {
		srv.SessionCredKeyPrev = prev
		log.Printf("fleet: session pass key rotating — the previous key still verifies")
	}
	vt := strings.TrimSpace(os.Getenv("CCQUOTA_FLEET_SESSION_CRED_VERIFY_TOKEN"))
	if path := os.Getenv("CCQUOTA_FLEET_SESSION_CRED_VERIFY_TOKEN_FILE"); path != "" {
		b, err := os.ReadFile(path)
		if err != nil {
			return fmt.Errorf("CCQUOTA_FLEET_SESSION_CRED_VERIFY_TOKEN_FILE: %w", err)
		}
		vt = strings.TrimSpace(string(b))
	}
	srv.SessionCredVerifyToken = vt
	pt, err := envOrFile("CCQUOTA_FLEET_CREDPROXY_TOKEN")
	if err != nil {
		return err
	}
	srv.CredProxyToken = pt
	if pt != "" {
		log.Printf("fleet: cluster credential proxy admitted — %s", api.CredProxyResolvePath)
	}
	log.Printf("fleet: session passes on — /v1/fleet/session-cred (verify: %s)",
		map[bool]string{true: "verifier token + operator", false: "operator only"}[vt != ""])
	return nil
}

func runHub(args []string) error {
	fs := flag.NewFlagSet("hub", flag.ExitOnError)
	addr := fs.String("addr", "127.0.0.1:8787",
		"listen address(es), comma-separated. Binding a tailnet address alone\n"+
			"means localhost does not work from the machine itself, which is\n"+
			"where you usually are: `127.0.0.1:8787,100.x.y.z:8787` gives both")
	dbPath := fs.String("db", "", "path to the SQLite database (default: $CCQUOTA_DB, else ~/.ccquota/ccquota.db)")
	token := secretEnvFlag(fs, "token", "CCQUOTA_VIEWER_TOKEN", "viewer `token` for the dashboard, API and MCP")
	noAuth := fs.Bool("no-auth", false, "serve without a viewer token (loopback binds only)")
	tailscaleBin := fs.String("tailscale-bin", "", "path to the tailscale CLI, for --https-addr (default: search PATH and the usual places)")
	httpsAddr := fs.String("https-addr", "",
		"also serve HTTPS here (e.g. :443) with a certificate from tailscale cert\n"+
			"for this node's MagicDNS name, renewed by the hub. Only tailnet peers\n"+
			"and loopback are accepted, whatever the socket can hear -- macOS lets\n"+
			"an unprivileged process take :443 only on the wildcard address.\n"+
			"The URL becomes https://<node>.<tailnet>.ts.net")
	tlsHost := fs.String("tls-host", "", "the name to get a certificate for (default: detected from tailscale status)")
	insecurePublic := fs.Bool("insecure-public", false, "acknowledge binding to a public address without TLS in front")
	tlsCert := fs.String("tls-cert", "",
		"serve every --addr listener over HTTPS with this PEM certificate\n"+
			"(chain first) instead of plain HTTP; needs --tls-key. For a\n"+
			"certificate you issue yourself -- a private CA in a test\n"+
			"namespace, say (claude-fleet#4630). Read once at start: restart to\n"+
			"rotate it. --https-addr (tailscale) is separate and unaffected")
	tlsKey := fs.String("tls-key", "", "the PEM private key for --tls-cert")
	pricingFile := fs.String("pricing", "", "path to a pricing override file")
	pollInterval := fs.Int("limits-poll-interval", 120, "seconds between agents' limit polls")
	retentionDays := fs.Int("retention-days", 90, "days of raw events to keep (0 disables pruning)")
	rebuild := fs.Bool("rebuild-rollup", false,
		"rebuild the hourly rollup from raw events at startup, then continue.\n"+
			"Open already does this automatically after a schema change; pass this\n"+
			"to force it after fixing corrupted rows by hand, for instance.\n"+
			"Refuses (see the error) rather than rebuild over hours usage_events\n"+
			"can no longer reconstruct -- retention pruning has already deleted\n"+
			"their only other record. Pass --rebuild-rollup-force too to proceed\n"+
			"anyway and accept losing them")
	reprice := fs.Bool("reprice", false,
		"recompute every stored event's cost from the pricing table as it\n"+
			"stands now, then refold the rollup -- then continue serving.\n"+
			"Pricing happens at ingest, so a rate added today otherwise reaches\n"+
			"only the events that arrive after it: the month you could not price\n"+
			"last month stays unpriced forever, and --rebuild-rollup does not\n"+
			"help (it refolds the same stale figures). Use this after correcting\n"+
			"--pricing")
	repriceSince := fs.String("reprice-since", "",
		"with --reprice, only touch events at or after this RFC3339 instant\n"+
			"(for example 2026-09-01T00:00:00Z). Default: every event")
	rebuildForce := fs.Bool("rebuild-rollup-force", false,
		"with --rebuild-rollup, proceed even when the rollup holds hours\n"+
			"usage_events can no longer reconstruct, accepting that those older\n"+
			"rows are left exactly as they are (not deleted, not rebuilt).\n"+
			"Read the refusal error before reaching for this: it says how many\n"+
			"hours are at stake")
	migrateOnly := fs.Bool("migrate-only", false,
		"open the database, run its pending migrations, print what they did,\n"+
			"and exit -- no port is bound. hub-deploy runs the new image this\n"+
			"way on a copy of the live database before it switches images, so a\n"+
			"migration that cannot pass stops the release instead of the hub\n"+
			"(claude-fleet#2050). Refuses a --db that does not exist")
	check := fs.Bool("check", false,
		"start up as far as serving and stop there: run the database's pending\n"+
			"migrations, read every setting and secret the hub refuses to start\n"+
			"without (GitHub sign-in pairs, the CA and credential keys, --pricing,\n"+
			"...), then exit 0 = this image may be switched to -- no port is\n"+
			"bound. hub-deploy runs the new image this way, with the live pod's\n"+
			"environment, on a copy of the live database before it switches\n"+
			"images (claude-fleet#2052). Refuses a --db that does not exist")
	wxProbeAdmin := fs.String("probe-wx-newreq", "", "send one labelled new-request template test to this administrator login, then exit")
	wxProbeReview := fs.String("probe-wx-review", "", "send one labelled review-result template test to this administrator login, then exit")
	wxProbeDry := fs.Bool("probe-wx-dry-run", false, "with a WeChat probe: check configuration and recipient without sending")
	simulateMigrationFailure := fs.Bool("simulate-migration-failure", false,
		"with --migrate-only or --check, fail as a migration that cannot pass\n"+
			"would: the drill that proves hub-deploy's rehearsal stops a release")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if *wxProbeAdmin != "" && *wxProbeReview != "" {
		return errors.New("choose one WeChat probe")
	}
	if *wxProbeDry && *wxProbeAdmin == "" && *wxProbeReview == "" {
		return errors.New("--probe-wx-dry-run requires --probe-wx-newreq or --probe-wx-review")
	}
	if (*wxProbeAdmin != "" || *wxProbeReview != "") && (*check || *migrateOnly || *reprice || *simulateMigrationFailure) {
		return errors.New("WeChat probes cannot be combined with check, migration or repricing modes")
	}

	// Parse before anything opens a database or binds a port: an operator who
	// mistyped the instant should get the complaint immediately, not after a
	// restart has already taken the hub down.
	var repriceFrom time.Time
	if *repriceSince != "" {
		if !*reprice {
			return errors.New("--reprice-since without --reprice: nothing would be repriced")
		}
		t, err := time.Parse(time.RFC3339, *repriceSince)
		if err != nil {
			return fmt.Errorf("--reprice-since: %w (want an RFC3339 instant such as 2026-09-01T00:00:00Z)", err)
		}
		repriceFrom = t
	}

	dbFile, err := resolveDB(*dbPath)
	if err != nil {
		return err
	}
	if *simulateMigrationFailure && !*migrateOnly && !*check {
		return errors.New("--simulate-migration-failure without --migrate-only or --check: it only drills the rehearsal")
	}
	if *migrateOnly && *check {
		return errors.New("--migrate-only and --check: --check already runs the migrations")
	}
	if *migrateOnly {
		return migrateOnlyRun(dbFile, os.Stdout, *simulateMigrationFailure)
	}
	if *check {
		// The migrations first, on their own (same refusal of a missing file,
		// same report); then the ordinary start below, which stops short of
		// the listeners.
		if err := migrateOnlyRun(dbFile, os.Stdout, *simulateMigrationFailure); err != nil {
			return fmt.Errorf("--check: %w", err)
		}
	}
	// The hub is the one command allowed to bring a database into being, so
	// say when it does. A hub silently starting on an empty database looks
	// exactly like a hub that has lost everything.
	if store.UsesPostgres() {
		// --db names no file then: the database is the server CCQUOTA_DB_URL
		// points at (claude-fleet#2120), and Open creates its tables.
		log.Printf("database: Postgres (%s); --db %s is not used", "CCQUOTA_DB_URL", dbFile)
	} else if _, statErr := os.Stat(dbFile); errors.Is(statErr, os.ErrNotExist) {
		if err := os.MkdirAll(filepath.Dir(dbFile), 0o700); err != nil {
			return fmt.Errorf("create %s: %w", filepath.Dir(dbFile), err)
		}
		log.Printf("no database at %s yet; creating an empty one", dbFile)
	}

	addrs := splitList(*addr)
	if len(addrs) == 0 {
		return errors.New("--addr is empty")
	}
	// Before any database is opened: a missing or mismatched pair is a
	// typo, and should not cost a migration first.
	staticTLS, err := loadStaticTLS(*tlsCert, *tlsKey)
	if err != nil {
		return err
	}
	for _, a := range addrs {
		if err := checkExposure(a, *token, *noAuth, *insecurePublic); err != nil {
			return err
		}
	}

	st, err := store.Open(dbFile)
	if err != nil {
		return err
	}
	defer st.Close()
	if *wxProbeAdmin != "" || *wxProbeReview != "" {
		srv := &api.Server{Store: st, WxGW: wxGatewayFromEnv(os.Getenv), FleetPublicURL: os.Getenv("CCQUOTA_FLEET_PUBLIC_URL")}
		if err := srv.ConfigurePortal(os.Getenv("CCQUOTA_PORTAL"), os.Getenv("CCQUOTA_PORTAL_ALIASES"), os.Getenv("CCQUOTA_WECHAT_PUBLIC_URL")); err != nil {
			return err
		}
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		var result api.WxNotifyProbe
		if *wxProbeReview != "" {
			result, err = srv.ProbeWxReview(ctx, *wxProbeReview, *wxProbeDry)
		} else {
			result, err = srv.ProbeWxNewRequest(ctx, *wxProbeAdmin, *wxProbeDry)
		}
		if err != nil {
			return err
		}
		return json.NewEncoder(os.Stdout).Encode(result)
	}
	// Which replica runs each background loop (claude-fleet#2123). SQLite is
	// one hub: it leads everything and nothing below changes.
	elector, err := hubElector()
	if err != nil {
		return err
	}
	defer elector.Close()
	if st.BackfilledRollup > 0 {
		log.Printf("rollup: built %d hourly rows from usage_events", st.BackfilledRollup)
	}
	fleetOn := fleetEnabled()
	if fleetOn {
		if err := st.EnsureNodes(); err != nil {
			return err
		}
		log.Printf("fleet module on (CCQUOTA_FLEET=1): nodes connect at %s, roster at /nodes, fleet reads at /v1/fleet/", control.Path)
	}
	vault, err := fleetVault(fleetOn, st)
	if err != nil {
		return err
	}
	if vault != nil && elector.Elected() {
		vault.CrossLock, vault.Replica = elector.Lock, elector.Name()
	}
	if *rebuild {
		n, err := st.RebuildRollup(*rebuildForce)
		if err != nil {
			return fmt.Errorf("--rebuild-rollup: %w", err)
		}
		log.Printf("rollup: rebuilt %d hourly rows from usage_events", n)
	}

	table := pricing.Default()
	if *pricingFile != "" {
		if err := table.LoadOverrides(*pricingFile); err != nil {
			return err
		}
		// Subscription prices ride in the same file but land in the database,
		// not in the rate table: they are real money and the rate table is
		// notional, and the two must never meet. Recording them on every start
		// keeps the file the source of truth for a hub that manages prices
		// that way, while `ccquota plan --set` stays available for a hub that
		// does not.
		plans, err := pricing.LoadPlanPrices(*pricingFile)
		if err != nil {
			return err
		}
		if err := recordFilePlanPrices(st, plans, *pricingFile); err != nil {
			return err
		}
	}

	// After the table is loaded, and after any --pricing overrides are merged
	// into it: repricing against the built-in table alone would undo every
	// operator correction, which is the opposite of the point.
	if *reprice {
		scope := "every event"
		if !repriceFrom.IsZero() {
			scope = "events at or after " + repriceFrom.Format(time.RFC3339)
		}
		log.Printf("reprice: applying the current rate table to %s", scope)
		res, err := st.Reprice(table, repriceFrom)
		if err != nil {
			return fmt.Errorf("--reprice: %w", err)
		}
		log.Printf("reprice: scanned %d event(s), changed %d (%d newly priced, %d back to unpriced), "+
			"net %+.6f USD, largest single change %.6f USD, refolded %d hourly row(s)",
			res.Scanned, res.Changed, res.NewlyPriced, res.Unpriced, res.NetUSD, res.MaxAbsUSD, res.RollupRows)
	}

	// Resolve the HTTPS name HERE rather than in the TLS block below, so the
	// Server is complete before Handler() is called and nothing writes to it
	// again once requests are being served. /access reports these addresses,
	// and a field filled in after the first listener is up is a data race, not
	// a late initialisation.
	//
	// It also fails earlier: a missing tailscale binary now stops the hub
	// before it binds anything, with the same message it always gave.
	var tlsBin, tlsName, httpsURL string
	if *httpsAddr != "" {
		var err error
		if tlsBin, err = api.FindTailscaleBin(*tailscaleBin); err != nil {
			return fmt.Errorf("--https-addr: %w", err)
		}
		if tlsName = *tlsHost; tlsName == "" {
			if tlsName, err = detectMagicDNSName(tlsBin); err != nil {
				return fmt.Errorf("--https-addr: %w", err)
			}
		}
		httpsURL = "https://" + tlsName + "/"
	}

	gh, err := githubAuthFromEnv(os.Getenv)
	if err != nil {
		return err
	}
	wx, mailIn, err := otherWaysFromEnv(os.Getenv)
	if err != nil {
		return err
	}
	// CCQUOTA_READONLY=1 (claude-fleet#2122): hold the database still while
	// `ccquota db migrate` copies it. Last of the startup writes above.
	readOnly := os.Getenv("CCQUOTA_READONLY") == "1"
	if readOnly {
		if err := st.SetReadOnly(); err != nil {
			return err
		}
		log.Printf("read-only (CCQUOTA_READONLY=1): writes answer 503 + Retry-After, reads as usual")
	}
	// CCQUOTA_PROFILE=task (Tokenman P3, api/hub_profile.go): a task hub only —
	// no person pods, web chat, attach, ssh relay or door. Unset: the full hub.
	profile, err := api.ProfileFromEnv(os.Getenv)
	if err != nil {
		return err
	}
	if profile != "" {
		log.Printf("profile %s (CCQUOTA_PROFILE): person pods, web chat, attach, ssh relay and door are off here", profile)
	}

	// A host's own site edition (task PNWW, api/edge.go); any listed host
	// turns the site on.
	siteHosts, err := api.ParseHostMap(os.Getenv("CCQUOTA_SITE_HOSTS"), api.SiteHostEdition)
	if err != nil {
		return fmt.Errorf("CCQUOTA_SITE_HOSTS: %w", err)
	}
	forwardedHosts, err := api.ParseForwardedHosts(os.Getenv("CCQUOTA_FORWARDED_HOSTS"))
	if err != nil {
		return fmt.Errorf("CCQUOTA_FORWARDED_HOSTS: %w", err)
	}
	// Whose X-Forwarded-* the hub reads (task MPCX, api/edge.go): unset, every
	// peer's, as before.
	trustedProxies, err := api.ParseTrustedProxies(os.Getenv("CCQUOTA_TRUSTED_PROXIES"))
	if err != nil {
		return fmt.Errorf("CCQUOTA_TRUSTED_PROXIES: %w", err)
	}
	trustedProxiesLogOnly, err := api.ParseTrustedProxiesMode(os.Getenv("CCQUOTA_TRUSTED_PROXIES_MODE"))
	if err != nil {
		return fmt.Errorf("CCQUOTA_TRUSTED_PROXIES_MODE: %w", err)
	}
	// A front door's own addresses (caller_net.go): never taken as a caller.
	frontDoorIPs, err := api.ParseTrustedProxies(os.Getenv("CCQUOTA_FRONT_DOOR_IPS"))
	if err != nil {
		return fmt.Errorf("CCQUOTA_FRONT_DOOR_IPS: %w", err)
	}
	// The client hosts the OAuth consent knows (oauth.go): unset, the default list.
	oauthClientHosts, err := api.ParseOAuthClientHosts(os.Getenv("CCQUOTA_OAUTH_CLIENT_HOSTS"))
	if err != nil {
		return fmt.Errorf("CCQUOTA_OAUTH_CLIENT_HOSTS: %w", err)
	}
	if len(trustedProxies) > 0 {
		mode := "enforced: X-Forwarded-* from any other peer is removed"
		if trustedProxiesLogOnly {
			mode = "log only: every peer's X-Forwarded-* is read, the others counted"
		}
		log.Printf("trusted proxies (CCQUOTA_TRUSTED_PROXIES): %v — %s", trustedProxies, mode)
	}

	if bad := placeholderAdmins(splitList(os.Getenv("CCQUOTA_ADMINS"))); len(bad) > 0 {
		return fmt.Errorf("CCQUOTA_ADMINS: %s is the docs' placeholder — put an address you can receive mail at: the first admin signs in with the code sent there", strings.Join(bad, ", "))
	}
	srv := &api.Server{
		Store:  st,
		GitHub: gh,
		// CCQUOTA_ADMINS (claude-fleet#3603): admins by principal or address.
		Admins: splitList(os.Getenv("CCQUOTA_ADMINS")),
		// The ways in that need no GitHub (claude-fleet#3604).
		WeChat:              wx,
		Email:               mailIn,
		ReviewLogin:         reviewLoginFromEnv(os.Getenv),
		WxPay:               wxPayFromEnv(os.Getenv),
		WxGW:                wxGatewayFromEnv(os.Getenv),
		LivePage:            livePagePartnerFromEnv(os.Getenv),
		RuntimeSigner:       runtimeSignerFromEnv(os.Getenv),
		RuntimeApps:         runtimeAppsFromEnv(os.Getenv),
		KfProfileToken:      strings.TrimSpace(os.Getenv("KF_PROFILE_TOKEN")),
		SessionSecret:       os.Getenv("CCQUOTA_SESSION_SECRET"),
		Pricing:             table,
		ViewerToken:         *token,
		LimitsPollIntervalS: *pollInterval,
		Version:             Version,
		UI:                  web.Assets(),
		LiveStore:           api.NewLive(),
		Fleet:               fleetOn,
		ReadOnly:            readOnly,
		Profile:             profile,
		// The public site at "/" (claude-fleet#3583): only our own hub turns
		// it on; a self-hoster's "/" is the console.
		Site:        siteOn(os.Getenv("CCQUOTA_SITE")) || len(siteHosts) > 0,
		SiteEdition: siteEdition(os.Getenv("CCQUOTA_SITE")),
		SiteHosts:   siteHosts,
		// The hosts a trusted edge forwards (task PNWW, api/edge.go).
		ForwardedHosts: forwardedHosts,
		// The peers whose X-Forwarded-* it reads (task MPCX, api/edge.go).
		TrustedProxies:        trustedProxies,
		TrustedProxiesLogOnly: trustedProxiesLogOnly,
		FrontDoorIPs:          frontDoorIPs,
		OAuthClientHosts:      oauthClientHosts,
		SiteFS:                web.Site(),
		DocsFS:                web.Docs(),
		ConsoleFS:             web.Console(),
		ThemeFS:               web.Theme(),
		FleetAdmins:           splitList(os.Getenv("CCQUOTA_FLEET_ADMIN_USERS")),
		// The CDN's origin secret (api/edge.go, deploy/aws/cloudfront).
		CDNEdgeSecret: os.Getenv("CCQUOTA_CDN_EDGE_SECRET"),
		// The mainland L7 accelerator (api/edge.go, deploy/aws/cloudfront «Mainland TLS»).
		GAEdgeIDs: splitList(os.Getenv("CCQUOTA_GA_EDGE_IDS")),
		// A person's grant on their own logins (claude-fleet#1410).
		FleetPersonScopes:     fleetPersonScopes(),
		FleetPersonConfigKeys: splitList(os.Getenv("CCQUOTA_FLEET_PERSON_CONFIG_KEYS")),
		Vault:                 vault,
		// Where we are about to bind, so /access can print a URL instead of
		// "some port". The HTTPS half is filled in below, once the certificate
		// has told us the name it is actually for.
		Listeners: api.ListenerFacts{HTTP: addrs, HTTPS: *httpsAddr, HTTPSURL: httpsURL},
	}
	if fleetOn {
		if err := loadFleetCerts(srv); err != nil {
			return err
		}
		if err := sshRelayConfig(srv); err != nil {
			return err
		}
		// The relay a managed machine's sessions go out through
		// (claude-fleet#4010): handed down in /v1/node/desired, unset = none.
		srv.CredRelayURL = strings.TrimRight(strings.TrimSpace(os.Getenv("CCQUOTA_FLEET_CRED_RELAY_URL")), "/")
		// Named owners' schedule limits (task PVG9); a bad value is logged
		// and ignored — everyone keeps the defaults.
		srv.ScheduleLimits = scheduleLimitsFromEnv(os.Getenv)
		if err := loadSessionCreds(srv); err != nil {
			return err
		}
		// The revocation list the relay and the doors keep (claude-fleet#3560):
		// its token admits the relay's sidecar; unset = the list is off.
		rt, err := envOrFile("CCQUOTA_FLEET_REVOCATIONS_TOKEN")
		if err != nil {
			return err
		}
		srv.RevocationsToken = rt
		if rt != "" {
			log.Printf("fleet: revocation list on (%s, %s)", api.RelayRevocationsPath, api.NodeRevocationsPath)
		}
		// frl2 relay passes (claude-fleet#3561): four hours, signed, verified by
		// the relay itself; unset = frl1 as before.
		rk, ok, err := api.LoadRelaySignKey(os.Getenv)
		if err != nil {
			return err
		}
		if ok {
			srv.RelaySignKey = rk
			log.Printf("fleet: relay passes are frl2 (%s each)", api.RelayPassTTL)
		}
		// A rotation's overlap (claude-fleet#4138): what the retiring seed
		// signed still verifies; its public half rides relay_pub_prev.
		rp, ok, err := api.LoadRelaySignKeyPrev(os.Getenv)
		if err != nil {
			return err
		}
		if ok {
			srv.RelaySignPubPrev = rp
			log.Printf("fleet: relay sign key rotating — the previous key still verifies")
		}
		// The core on its own (P1 ③c): unset — the embedded core, as before.
		rem, err := credgateRemote()
		if err != nil {
			return err
		}
		srv.CredRemote = rem
		if rem != nil {
			// how long a shared document the core refuses may stay refused
			// before the calls judged by it fail closed (§5.8 M1)
			if v := strings.TrimSpace(os.Getenv("CCQUOTA_FLEET_CREDGATE_REFUSED_WINDOW")); v != "" {
				d, err := time.ParseDuration(v)
				if err != nil || d <= 0 || d > api.CredRefusedWindowMax {
					return fmt.Errorf("CCQUOTA_FLEET_CREDGATE_REFUSED_WINDOW: a duration such as 5m, at most %s, not %q", api.CredRefusedWindowMax, v)
				}
				srv.CredRefusedWindow = d
			}
			// the pushed documents' version table, made here at the start
			// rather than by a first pass two replicas may race to
			if err := srv.CredRemoteInit(); err != nil {
				return fmt.Errorf("credgate: the pushed documents' version table: %w", err)
			}
			// The hub's own sealing (CRED-GATEWAY.md §7 ④): with the core on
			// its own the hub keeps no vault key. Unset — the chat mirror,
			// LivePage keys and trial conversations are off.
			hs, ok, err := hubseal.Load(os.Getenv)
			if err != nil {
				return err
			}
			if ok && hubseal.SameAs(hs, vault) {
				// ⑤b: the hub's own key is not the vault's (asked only when
				// this hub holds a vault key at all)
				return fmt.Errorf("%s is the credential vault's key: give the hub a key of its own (openssl rand -base64 32)", hubseal.EnvKey)
			}
			if ok {
				srv.HubSeal = hs
				log.Printf("fleet: the hub seals its own data under %s", hubseal.EnvKey)
			} else {
				log.Printf("fleet: %s unset — the chat mirror, LivePage keys and trial conversations are off", hubseal.EnvKey)
			}
		}
		// After the session pass key: the relay path signs its pass with it.
		if err := fleetRefreshVia(srv, vault); err != nil {
			return err
		}
		// The hub reads the pool's quota itself (claude-fleet#2169).
		if err := fleetHubQuota(srv, vault); err != nil {
			return err
		}
		// One of several replicas behind one address (claude-fleet#2124):
		// a node call for a link another replica holds is handed to it.
		// Unset: a single hub, nothing forwarded and no table written.
		if err := replicaConfig(srv); err != nil {
			return err
		}
	}
	// The GitHub sign-in's token exchange through the relay
	// (claude-fleet#3392). After the session pass key: it signs the pass.
	if err := githubOAuthVia(srv, os.Getenv); err != nil {
		return err
	}
	srv.MCP = mcp.Handler(srv)
	// The settings an admin changes on the web (claude-fleet#1986): an old
	// value still read is copied into the database once at a real start
	// (none since fleet.spot left, claude-fleet#4797). --public-badges,
	// CCQUOTA_FLEET_AUTO_ASSIGN and CCQUOTA_FLEET_PRINCIPAL_LOGINS are no
	// longer read (claude-fleet#2087): hub.public_badges, fleet.auto_assign and
	// user.<id>.machine_login are the only source.
	if *check {
		// Everything that can refuse a start has run; what is left (the
		// listeners, the background loops) is not configuration.
		fmt.Fprintf(os.Stdout, "check: ok — %s migrated and every startup setting read; this image may be switched to\n", dbFile)
		return nil
	}
	if err := srv.StartReplica(); err != nil {
		return err
	}
	if err := srv.MigrateLegacySettings(time.Now()); err != nil {
		log.Printf("WARN hub settings: copying the old variables: %v", err)
	}
	if err := srv.DropLegacyMachineLogins(time.Now()); err != nil {
		// An old identity's machine-login map with no reader left
		// (claude-fleet#2108).
		log.Printf("WARN hub settings: dropping old machine-login maps: %v", err)
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	srv.Elector = elector
	go elector.Run(ctx)
	// A replica's fleet_replicas row (claude-fleet#2190); a single hub: no-op.
	go srv.RunReplica(ctx)
	// The notice desk (claude-fleet#4053): a request's result to its person,
	// new requests to the admins — WeChat, else a mail. Every replica runs
	// it; a notice is claimed with a lease, so it goes out once.
	go srv.RunNotify(ctx)
	// A remote credential gateway core's events and pushed settings (P1 ③c);
	// embedded: both return at once.
	go srv.RunCredgateEvents(ctx)
	go srv.RunCredPush(ctx)
	go srv.RunScheduleInstalls(ctx)
	go srv.RunTrialQueue(ctx) // 试用二维码 line (claude-fleet MRGB)
	if srv.Releases != nil {
		// the canary first, the rest once it passes (claude-fleet#4915): a
		// tick that does nothing while fleet.release_canary is unset
		go srv.RunReleaseGate(ctx)
	}
	if srv.Fleet {
		// Node-lost / lease-conflict alerts (claude-fleet#1630).
		srv.NodeLostAfter = api.NodeLostAfterFromEnv()
		srv.PodLostAfter = api.PodLostAfterFromEnv()
		srv.BoxDiskPath = api.BoxDiskPathFromEnv() // box_disk_* (BREAK-IT box-disk-near-eviction)
		srv.UsageSilentAfter = api.UsageSilentAfterFromEnv()
		srv.PoolUsageSilentAfter = api.PoolUsageSilentAfterFromEnv()
		// svc_degraded's notifier (claude-fleet#4007): empty ⇒ log + record only.
		srv.NotifyCmd = api.NotifyCmdFromEnv()
		go srv.RunHealth(ctx)
		go srv.RunNodeAlerts(ctx)
		// Off (srv.HubQuota nil): returns at once.
		go srv.RunHubQuota(ctx)
		// Address records (claude-fleet#3073): no CCQUOTA_DNS_* ⇒ off,
		// no call at all.
		if c, ok := dns.FromEnv(); ok {
			srv.EntryDNS = api.NewEntryDNS(dns.NewDNSPod(c), c.Subdomain)
			srv.EntryDNS.Zone = c.Subdomain + "." + c.Domain
			log.Printf("fleet: address records under %s.%s are the hub's (DNSPod)", c.Subdomain, c.Domain)
			if c.Contact == "" {
				log.Printf("fleet: 未配置 CCQUOTA_DNS_CONTACT — DNSPod is told no contact")
			}
		}
		go srv.RunEntryDNS(ctx)
		// A service run's throwaway environment (claude-fleet#4005): one Job
		// per attempt in the cluster whose ops link this is. Unset: no runner.
		// Or (claude-fleet#4086) on the service logins fleet.svc.logins names —
		// Claude Code runs only where its region allows. One runner per hub.
		switch c, node := strings.TrimSpace(os.Getenv("CCQUOTA_FLEET_SVC_CLUSTER")), strings.TrimSpace(os.Getenv("CCQUOTA_FLEET_SVC_RUNNER")); {
		case node == "node" && c != "":
			return errors.New("CCQUOTA_FLEET_SVC_RUNNER=node and CCQUOTA_FLEET_SVC_CLUSTER: one runner per hub — unset one")
		case node == "node":
			srv.SvcRunner = api.NewNodeSvcRunner(srv)
			log.Printf("fleet: service runs start on the service logins %s names", api.SvcLoginsKey)
		case node != "":
			return fmt.Errorf("CCQUOTA_FLEET_SVC_RUNNER=%q: only node", node)
		case c != "":
			srv.SvcRunner = api.NewClusterSvcRunner(srv, c)
			log.Printf("fleet: service runs start as Jobs in cluster %s", c)
		}
		// Service runs (claude-fleet#4004): the queue's sweep and the
		// callbacks; no runner ⇒ runs queue and expire.
		go srv.RunSvcRuns(ctx)
		// The shared task runner's sweep (docs/dev/TASK-RUNNER.md); idle
		// while fleet.task_runner is off.
		go srv.RunTaskRunner(ctx)
		// /install answers 503 until it can sign someone in (claude-fleet#4009):
		// said once here too, so the log names the missing half.
		if why := srv.InstallOffReason(); why != "" {
			log.Printf("fleet: /install is off: %s", why)
		}
	}
	// A deployment's own names (claude-fleet#3577): unset ⇒ the neutral default,
	// said once.
	for _, line := range api.UnconfiguredNotes(os.Getenv) {
		log.Printf("fleet: %s", line)
	}
	// Pin each CCQUOTA_GITHUB_ADMINS name to its GitHub ID (claude-fleet#1984).
	// In the background: GitHub being slow must not hold the hub's start.
	go srv.ResolveGitHubAdmins(ctx)

	if *retentionDays > 0 {
		go pruneLoop(ctx, st, elector, *retentionDays)
	}

	handler := srv.Handler()
	servers := make([]*http.Server, 0, len(addrs)+1)
	errCh := make(chan error, len(addrs)+1) // +1: the optional TLS listener

	for _, a := range addrs {
		// Listen before serving, so a bad address fails here with a clear
		// message rather than in a goroutine nobody is reading.
		ln, err := net.Listen("tcp", a)
		if err != nil {
			return fmt.Errorf("listen on %s: %w", a, err)
		}
		hs := &http.Server{Handler: handler, ReadHeaderTimeout: 10 * time.Second}
		servers = append(servers, hs)

		scheme := "http"
		if staticTLS != nil {
			scheme = "https"
			hs.TLSConfig = staticTLS
		}
		log.Printf("ccquota hub listening on %s (%s, db %s)", a, scheme, dbFile)
		if *token != "" {
			// The token itself is deliberately NOT logged: hub.log is readable
			// by anyone on the machine and gets pasted into bug reports.
			log.Printf("  dashboard: %s://%s/?token=<viewer token>", scheme, a)
		}
		if staticTLS != nil {
			go func() { errCh <- hs.ServeTLS(ln, "", "") }()
		} else {
			go func() { errCh <- hs.Serve(ln) }()
		}
	}

	if *httpsAddr != "" {
		// tlsBin and tlsName were resolved above, before the Server was built.
		tc := newTailscaleCert(tlsBin, tlsName, filepath.Join(filepath.Dir(dbFile), "tls"))
		if err := tc.refresh(); err != nil {
			return fmt.Errorf("--https-addr: obtain certificate: %w", err)
		}
		go tc.renewLoop(ctx, 12*time.Hour)

		rawLn, err := net.Listen("tcp", *httpsAddr)
		if err != nil {
			return fmt.Errorf("listen on %s: %w", *httpsAddr, err)
		}
		// Tailnet peers and loopback only, whatever the socket can hear.
		ln := net.Listener(tailnetOnly{rawLn})
		hs := &http.Server{
			Handler:           handler,
			ReadHeaderTimeout: 10 * time.Second,
			TLSConfig:         &tls.Config{GetCertificate: tc.get, MinVersion: tls.VersionTLS12},
		}
		servers = append(servers, hs)
		log.Printf("ccquota hub listening on %s (https, tailnet peers only) -> %s", *httpsAddr, httpsURL)
		go func() { errCh <- hs.ServeTLS(ln, "", "") }()
	}

	grace, err := shutdownGrace(os.Getenv)
	if err != nil {
		return err
	}
	stopped := make(chan struct{})
	go func() {
		defer close(stopped)
		<-ctx.Done()
		// Readiness first. Keep the listener serving peer hops while links wait
		// for their slots, then shut down HTTP with the remaining grace.
		srv.Drain()
		shutdownCtx, cancel := context.WithTimeout(context.Background(), grace)
		defer cancel()
		if srv.Replica != nil {
			if n := srv.DrainLinks(shutdownCtx); n > 0 {
				log.Printf("ccquota hub: drained %d node link(s)", n)
			}
		}
		for _, hs := range servers {
			_ = hs.Shutdown(shutdownCtx)
		}
	}()

	// Any listener dying unexpectedly takes the hub down: a half-bound hub
	// that answers on one address and not another is worse than a dead one,
	// because the missing half looks like a network problem.
	for range servers {
		if err := <-errCh; err != nil && !errors.Is(err, http.ErrServerClosed) {
			return err
		}
	}
	// Serve returns ErrServerClosed the moment Shutdown starts, not when it
	// is done: returning here would exit under the requests the grace is for
	// (task PNWW). A replica waits for the shutdown to finish; a single hub
	// (Recreate: its successor waits on its exit) returns at once, as before.
	if ctx.Err() != nil && srv.Replica != nil {
		<-stopped
	}
	return nil
}

// shutdownGrace is how long a stopping hub lets the requests it already took
// finish (CCQUOTA_SHUTDOWN_GRACE, a Go duration; default 10s, at most 5m).
// A rolling release sets it to 70s (deploy/k8s/base, claude-fleet#2125): the
// pod's preStop has already taken it out of the Service, so every second here
// is a request finishing, not a request refused. Long streams (the live view,
// SSE) hold it to the end and are then cut — their clients reconnect to the
// other replica. So is a long wait: `ccquota place` waits on a remote start
// up to a minute per machine, past any grace worth a rollout, and its cut
// read `EOF` on the asking node (claude-fleet#4933) — the node retries it
// with the same idempotency key (agent/cli/hubretry.go), and the other
// replica replays the operation and waits on it again.
func shutdownGrace(getenv func(string) string) (time.Duration, error) {
	v := strings.TrimSpace(getenv("CCQUOTA_SHUTDOWN_GRACE"))
	if v == "" {
		return 10 * time.Second, nil
	}
	d, err := time.ParseDuration(v)
	if err != nil || d <= 0 || d > 5*time.Minute {
		return 0, fmt.Errorf("CCQUOTA_SHUTDOWN_GRACE=%q: want a duration in (0, 5m], e.g. 25s", v)
	}
	return d, nil
}

// splitList parses a comma-separated flag value, ignoring blanks.
// fleetPersonScopes reads CCQUOTA_FLEET_PERSON_SCOPES: unset keeps the
// default grant (nil), set — even to nothing — is the whole list. A scope
// this build does not know is dropped and said so, never silently widened.
func fleetPersonScopes() []string {
	v, ok := os.LookupEnv("CCQUOTA_FLEET_PERSON_SCOPES")
	if !ok {
		return nil
	}
	out := []string{}
	for _, sc := range splitList(v) {
		known := false
		for _, k := range api.FleetScopes {
			known = known || k == sc
		}
		if !known {
			log.Printf("CCQUOTA_FLEET_PERSON_SCOPES: unknown scope %q ignored", sc)
			continue
		}
		out = append(out, sc)
	}
	return out
}

// githubAuthFromEnv wires the GitHub sign-in (claude-fleet#1984) from its
// three settings: CCQUOTA_GITHUB_CLIENT_ID and CCQUOTA_GITHUB_CLIENT_SECRET
// (the k8s Secret only — never a flag, which `ps` shows) and
// CCQUOTA_GITHUB_ADMINS (comma-separated usernames). Neither client value:
// off, nil. One without the other refuses to start — half a sign-in is a
// door the operator thinks is there.
func githubAuthFromEnv(getenv func(string) string) (*api.GitHubAuth, error) {
	id, secret := strings.TrimSpace(getenv("CCQUOTA_GITHUB_CLIENT_ID")), getenv("CCQUOTA_GITHUB_CLIENT_SECRET")
	admins := splitList(getenv("CCQUOTA_GITHUB_ADMINS"))
	if id == "" && secret == "" {
		if len(admins) > 0 {
			log.Printf("WARN github sign-in: CCQUOTA_GITHUB_ADMINS is set but the client is not — GitHub sign-in is off")
		}
		return nil, nil
	}
	if id == "" || secret == "" {
		return nil, errors.New("GitHub sign-in is half configured: " +
			"CCQUOTA_GITHUB_CLIENT_ID and CCQUOTA_GITHUB_CLIENT_SECRET are both required")
	}
	log.Printf("github sign-in: on, %d admin name(s) from CCQUOTA_GITHUB_ADMINS", len(admins))
	// CCQUOTA_GITHUB_API_BASE: GitHub's REST API (`fleet users add` looks a
	// username up there), for a hub on 127.0.0.1 that must not reach
	// api.github.com — the newcomer e2e (claude-fleet#2096). The authorize and
	// token endpoints never move, so no sign-in can be completed against it.
	return &api.GitHubAuth{ClientID: id, ClientSecret: secret, Admins: admins,
		APIBase: strings.TrimSpace(getenv("CCQUOTA_GITHUB_API_BASE"))}, nil
}

// otherWaysFromEnv wires the two ways in that need no GitHub
// (claude-fleet#3604, EPIC #3570 C11): WeChat — the open platform's website
// app (CCQUOTA_WECHAT_WEB_APPID / _SECRET) and the service account
// (CCQUOTA_WECHAT_MP_APPID / _SECRET), either or both — and a mail
// (CCQUOTA_SMTP_URL, CCQUOTA_SMTP_FROM). An unset way is not offered; a half
// set WeChat pair stops the start, naming the setting, never its value; a
// mail setting that cannot be used is logged and left off.
func otherWaysFromEnv(getenv func(string) string) (*api.WeChatAuth, *api.EmailAuth, error) {
	var wx *api.WeChatAuth
	pair := func(id, secret string) (string, string, error) {
		a, b := strings.TrimSpace(getenv(id)), strings.TrimSpace(getenv(secret))
		if (a == "") != (b == "") {
			return "", "", fmt.Errorf("WeChat sign-in is half configured: %s and %s are both required", id, secret)
		}
		return a, b, nil
	}
	webID, webSecret, err := pair("CCQUOTA_WECHAT_WEB_APPID", "CCQUOTA_WECHAT_WEB_SECRET")
	if err != nil {
		return nil, nil, err
	}
	mpID, mpSecret, err := pair("CCQUOTA_WECHAT_MP_APPID", "CCQUOTA_WECHAT_MP_SECRET")
	if err != nil {
		return nil, nil, err
	}
	if webID != "" || mpID != "" {
		// CCQUOTA_WECHAT_AUTHORIZE_BASE / _API_BASE: WeChat's two endpoints,
		// for a stand-in on 127.0.0.1 — the no-GitHub e2e (claude-fleet#3605).
		// Unset is the real open.weixin.qq.com / api.weixin.qq.com.
		wx = &api.WeChatAuth{WebAppID: webID, WebSecret: webSecret, MPAppID: mpID, MPSecret: mpSecret,
			AuthorizeBase: strings.TrimSpace(getenv("CCQUOTA_WECHAT_AUTHORIZE_BASE")),
			APIBase:       strings.TrimSpace(getenv("CCQUOTA_WECHAT_API_BASE"))}
		log.Printf("wechat sign-in: on (scan on a computer: %v, inside WeChat: %v)", webID != "", mpID != "")
	}
	mailIn, err := api.NewEmailAuth(getenv("CCQUOTA_SMTP_URL"), getenv("CCQUOTA_SMTP_FROM"))
	if err != nil {
		// Not a refusal to start: the other ways in still work.
		log.Printf("WARN mail sign-in: off — %v", err)
		mailIn = nil
	}
	if mailIn != nil {
		log.Printf("mail sign-in: on, sent through %s as %s", mailIn.SMTPHost(), mailIn.From)
	}
	return wx, mailIn, nil
}

// wxGatewayFromEnv wires the company service account's road
// (claude-fleet#4054, EPIC #4048 共同约定 3): CCQUOTA_WX_INTERNAL_URL (workbench's
// in-cluster /internal/wx) and CCQUOTA_WX_INTERNAL_TOKEN (its gate, from Secret
// ccquota). Both set ⇒ /signin puts the service account's code up front; either
// missing ⇒ off, the page what it was — half set is logged by name, never the
// value, and is not a refusal to start (the other ways still work).
// CCQUOTA_WECHAT_API_BASE points the two WeChat calls at a stand-in, as it
// does for the website app.
func wxGatewayFromEnv(getenv func(string) string) *api.WxGateway {
	u, tok := strings.TrimSpace(getenv("CCQUOTA_WX_INTERNAL_URL")), strings.TrimSpace(getenv("CCQUOTA_WX_INTERNAL_TOKEN"))
	if u == "" && tok == "" {
		return nil
	}
	if u == "" || tok == "" {
		log.Printf("WARN wechat follow sign-in: off — CCQUOTA_WX_INTERNAL_URL and CCQUOTA_WX_INTERNAL_TOKEN are both required")
		return nil
	}
	log.Printf("wechat follow sign-in: on, through %s", u)
	g := &api.WxGateway{URL: u, Token: tok, AppID: strings.TrimSpace(getenv("CCQUOTA_WX_APPID")),
		APIBase: strings.TrimSpace(getenv("CCQUOTA_WECHAT_API_BASE"))}
	// Inside WeChat, no scan (claude-fleet#4055): workbench's web-authorisation
	// relay, signed with the same gate token. Unset ⇒ WeChat's browser gets the
	// code page, as before.
	if relay := strings.TrimSpace(getenv("CCQUOTA_WX_RELAY_URL")); relay != "" {
		g.RelayURL = relay
		g.RelayTarget = strings.TrimSpace(getenv("CCQUOTA_WX_RELAY_TARGET"))
		g.ComponentAppID = strings.TrimSpace(getenv("CCQUOTA_WX_COMPONENT_APPID"))
		g.AuthorizeBase = strings.TrimSpace(getenv("CCQUOTA_WECHAT_AUTHORIZE_BASE"))
		log.Printf("wechat in-app sign-in: on, through %s", relay)
	}
	// The notices' template messages (claude-fleet#4053): unset ⇒ a notice
	// falls back to a customer-service message, then a mail.
	g.TplReview = strings.TrimSpace(getenv("CCQUOTA_WX_TPL_REVIEW"))
	g.TplNewReq = strings.TrimSpace(getenv("CCQUOTA_WX_TPL_NEWREQ"))
	g.NewReqFields = strings.TrimSpace(getenv("CCQUOTA_WX_TPL_NEWREQ_FIELDS"))
	g.SubReview = strings.TrimSpace(getenv("CCQUOTA_WX_SUB_REVIEW"))
	if g.TplReview == "" || g.TplNewReq == "" {
		log.Printf("wechat notices: CCQUOTA_WX_TPL_REVIEW / CCQUOTA_WX_TPL_NEWREQ not both set — that kind goes as a customer-service message or a mail")
	}
	// An admin's service notice (claude-fleet#4063): unset ⇒ the same fallback.
	g.TplNotice = strings.TrimSpace(getenv("CCQUOTA_WX_TPL_NOTICE"))
	g.TplNoticeFields = strings.TrimSpace(getenv("CCQUOTA_WX_TPL_NOTICE_FIELDS"))
	// The service account's message book (企微客服「客户档案」第二版): every
	// message sent is reported to workbench's POST /internal/oa/log, with the
	// same gate token. Unset ⇒ nothing reported.
	if u := strings.TrimSpace(getenv("CCQUOTA_WX_OA_LOG_URL")); u != "" {
		g.OALogURL = u
		log.Printf("wechat message book: on, reporting to %s", u)
	}
	return g
}

// Independent of the hub's session, worker and release signing keys.
func runtimeSignerFromEnv(getenv func(string) string) ed25519.PrivateKey {
	path := strings.TrimSpace(getenv("CCQUOTA_RUNTIME_SIGN_KEY_FILE"))
	if path == "" {
		return nil
	}
	data, err := os.ReadFile(path)
	if err == nil {
		k, err := x509.ParsePKCS8PrivateKey(data)
		if key, ok := k.(ed25519.PrivateKey); err == nil && ok {
			return key
		}
	}
	log.Printf("runtime: signed LivePage setup unavailable (expected a mounted Ed25519 PKCS#8 key)")
	return nil
}

// Registered OAuth applications for remote MCP providers. Only a complete
// pair enables each provider. Neither value is printed or served to a user.
func runtimeAppsFromEnv(getenv func(string) string) map[string]api.RuntimeApp {
	out := make(map[string]api.RuntimeApp)
	for _, provider := range []string{"google", "slack"} {
		key := "CCQUOTA_RUNTIME_" + strings.ToUpper(provider) + "_CLIENT_"
		id, secret := strings.TrimSpace(getenv(key+"ID")), strings.TrimSpace(getenv(key+"SECRET"))
		if secret == "" {
			if f := strings.TrimSpace(getenv(key + "SECRET_FILE")); f != "" {
				if raw, err := os.ReadFile(f); err == nil {
					secret = strings.TrimSpace(string(raw))
				}
			}
		}
		if id != "" && secret != "" {
			out[provider] = api.RuntimeApp{ID: id, Secret: secret}
		} else if id != "" || secret != "" {
			log.Printf("WARN runtime OAuth %s disabled: incomplete application configuration", provider)
		}
	}
	return out
}

// livePagePartnerFromEnv wires 活页's partner door (task XA4R, HBXZ): 活页's
// base URL and its partner-provision-token (CCQUOTA_LIVEPAGE_PARTNER_KEY, else
// read from the file _KEY_FILE names — a mounted Secret; a high-value secret).
// The URL is 活页's in-cluster Service: its /internal/partner/* is not served
// on the public address. Either missing ⇒ nil: a
// trial's card says 「这台机器还没连活页」, as before.
func livePagePartnerFromEnv(getenv func(string) string) *api.LivePagePartner {
	u := strings.TrimSpace(getenv("CCQUOTA_LIVEPAGE_PARTNER_URL"))
	key := strings.TrimSpace(getenv("CCQUOTA_LIVEPAGE_PARTNER_KEY"))
	if key == "" {
		if f := strings.TrimSpace(getenv("CCQUOTA_LIVEPAGE_PARTNER_KEY_FILE")); f != "" {
			if b, err := os.ReadFile(f); err == nil {
				key = strings.TrimSpace(string(b))
			}
		}
	}
	if u == "" && key == "" {
		return nil
	}
	if u == "" || key == "" {
		log.Printf("WARN 活页 partner: off — CCQUOTA_LIVEPAGE_PARTNER_URL and a key (_KEY / _KEY_FILE) are both required")
		return nil
	}
	log.Printf("活页 partner: on, through %s", u)
	return &api.LivePagePartner{URL: u, Key: key}
}

// githubOAuthVia wires where the GitHub sign-in trades its code for a token
// (claude-fleet#3392). github.com is unreliable from the hub's cluster in
// Shenzhen (api.github.com is fine), so CCQUOTA_GITHUB_OAUTH_VIA=relay posts
// that one exchange to the Singapore relay's /github-oauth/ route
// (CCQUOTA_FLEET_CRED_RELAY_URL) with the hub's own pass, falling back to
// github.com directly when the relay cannot be asked. Unset or "direct" keeps
// the hub posting itself, exactly as before; with sign-in off it is ignored;
// anything else, or relay without the relay URL or the session pass key,
// refuses to start rather than guess.
func githubOAuthVia(srv *api.Server, getenv func(string) string) error {
	v := strings.ToLower(strings.TrimSpace(getenv("CCQUOTA_GITHUB_OAUTH_VIA")))
	switch v {
	case "", "direct":
		return nil
	case "relay":
	default:
		return fmt.Errorf("CCQUOTA_GITHUB_OAUTH_VIA: %q is not relay or direct", v)
	}
	if srv.GitHub == nil {
		log.Printf("github sign-in: CCQUOTA_GITHUB_OAUTH_VIA=relay set, but GitHub sign-in is off — nothing to relay")
		return nil
	}
	url := strings.TrimSpace(getenv("CCQUOTA_FLEET_CRED_RELAY_URL"))
	if url == "" {
		return errors.New("CCQUOTA_GITHUB_OAUTH_VIA=relay needs CCQUOTA_FLEET_CRED_RELAY_URL (the Singapore relay, docs/CRED-RELAY.md)")
	}
	if len(srv.SessionCredKey) == 0 {
		return errors.New("CCQUOTA_GITHUB_OAUTH_VIA=relay needs CCQUOTA_FLEET=1 and CCQUOTA_FLEET_SESSION_CRED_KEY — the hub signs its relay pass with it")
	}
	srv.GitHub.RelayURL = url
	srv.GitHub.RelayPass = srv.HubRelayPass
	log.Printf("github sign-in: the token exchange goes through the relay %s (CCQUOTA_GITHUB_OAUTH_VIA=relay); relay down = github.com directly", url)
	return nil
}

// placeholderAdmins: the CCQUOTA_ADMINS entries still on a documentation
// domain (example.com / .org / .net, RFC 2606) — copied from the install page,
// they can never receive the sign-in code (claude-fleet#4070).
func placeholderAdmins(admins []string) []string {
	var bad []string
	for _, a := range admins {
		at := strings.LastIndex(a, "@")
		if at < 0 {
			continue
		}
		d := strings.ToLower(strings.TrimSuffix(a[at+1:], "."))
		for _, ex := range []string{"example.com", "example.org", "example.net"} {
			if d == ex || strings.HasSuffix(d, "."+ex) {
				bad = append(bad, a)
				break
			}
		}
	}
	return bad
}

func splitList(s string) []string {
	var out []string
	for _, p := range strings.Split(s, ",") {
		if p = strings.TrimSpace(p); p != "" {
			out = append(out, p)
		}
	}
	return out
}

// loadStaticTLS reads --tls-cert/--tls-key (claude-fleet#4630): neither ⇒ nil
// (plain HTTP, as before); one without the other, or a pair that does not
// load, is an error before anything binds.
func loadStaticTLS(certFile, keyFile string) (*tls.Config, error) {
	if certFile == "" && keyFile == "" {
		return nil, nil
	}
	if certFile == "" || keyFile == "" {
		return nil, errors.New("--tls-cert and --tls-key go together: pass both or neither")
	}
	pair, err := tls.LoadX509KeyPair(certFile, keyFile)
	if err != nil {
		return nil, fmt.Errorf("--tls-cert/--tls-key: %w", err)
	}
	return &tls.Config{Certificates: []tls.Certificate{pair}, MinVersion: tls.VersionTLS12}, nil
}

// checkExposure refuses the combination that quietly puts an unauthenticated
// dashboard on the internet.
//
// The hub holds several people's usage patterns and working-directory names.
// Making the operator say --insecure-public out loud is cheap; discovering the
// mistake from a search engine is not.
func checkExposure(addr, token string, noAuth, insecurePublic bool) error {
	if token == "" && !noAuth {
		return errors.New("no viewer token: pass --token, set CCQUOTA_VIEWER_TOKEN, " +
			"or pass --no-auth if this really should be open")
	}
	if token != "" {
		return nil
	}
	host, _, err := net.SplitHostPort(addr)
	if err != nil {
		return fmt.Errorf("parse --addr: %w", err)
	}
	if isLoopback(host) || insecurePublic {
		return nil
	}
	return fmt.Errorf("refusing to serve %s without a viewer token; "+
		"bind to loopback, pass --token, or acknowledge with --insecure-public", addr)
}

// isLoopback: host is a loopback name or address. An empty host (--addr
// :8787) listens on every interface, so it is not.
func isLoopback(host string) bool {
	if host == "localhost" {
		return true
	}
	ip := net.ParseIP(strings.Trim(host, "[]"))
	return ip != nil && ip.IsLoopback()
}

// hubElector is this hub's leader.Elector: elected through CCQUOTA_DB_URL's
// Postgres, a single hub on SQLite. With replicas every log line carries
// replica=<name>, so two hubs' logs read apart.
func hubElector() (*leader.Elector, error) {
	url := ""
	if store.UsesPostgres() {
		url = os.Getenv("CCQUOTA_DB_URL")
	}
	e, err := leader.New(url, "")
	if err != nil {
		return nil, err
	}
	if e.Elected() {
		log.SetPrefix("replica=" + e.Name() + " ")
		log.Printf("hub replica %s: background loops run on whichever replica holds their lock", e.Name())
	}
	return e, nil
}

// pruneLoop trims raw events past the retention window once a day, and the
// limit snapshots and account usage observations on the same cut
// (claude-fleet#1818) — each group's latest row stays. Rollups are kept: they
// are small and are the long-term record.
func pruneLoop(ctx context.Context, st *store.Store, e *leader.Elector, days int) {
	t := time.NewTicker(24 * time.Hour)
	defer t.Stop()
	for {
		// One replica prunes (claude-fleet#2123).
		if e.Leader(ctx, "prune") {
			cut := time.Now().AddDate(0, 0, -days)
			n, err := st.PruneEvents(cut)
			if err != nil {
				log.Printf("prune: %v", err)
			} else if n > 0 {
				log.Printf("pruned %d events older than %d days", n, days)
			}
			ls, obs, err := st.PruneObservations(cut)
			if err != nil {
				log.Printf("prune: %v", err)
			} else if ls+obs > 0 {
				log.Printf("pruned %d limit snapshots, %d account usage observations older than %d days", ls, obs, days)
			}
		}
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
	}
}

func runEnroll(args []string) error {
	fs := flag.NewFlagSet("enroll", flag.ExitOnError)
	dbPath := fs.String("db", "", "the hub's database (default: $CCQUOTA_DB, else ~/.ccquota/ccquota.db)")
	label := fs.String("name", "", "a human name for this endpoint, e.g. web-01")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if *label == "" {
		return errors.New("--name is required")
	}
	// Refuses to create one: a token minted into a fresh database is printed
	// exactly like a real one and fails only later, on another machine.
	dbFile, err := resolveExistingDB(*dbPath)
	if err != nil {
		return err
	}
	st, err := store.Open(dbFile)
	if err != nil {
		return err
	}
	defer st.Close()

	tok, err := api.MintToken()
	if err != nil {
		return err
	}
	id := fmt.Sprintf("ep_%d", time.Now().UnixNano())
	if err := st.Enroll(id, *label, api.HashToken(tok)); err != nil {
		return err
	}

	fmt.Printf(`Enrolled %q as %s (in %s).

Run this on that endpoint (the token is shown once and is not recoverable):

  export CCQUOTA_HUB_URL=https://your-hub.example.com
  export CCQUOTA_TOKEN=%s
  ccquota agent

`, *label, id, dbFile, tok)
	return nil
}

// bindHosts is the list of hosts in a comma-separated --addr. The tailnet
// identity gate treats these as "self" and never trusts them: the hub's own
// tailnet address resolves to the machine's owner.
func bindHosts(addr string) []string {
	var hosts []string
	for _, a := range strings.Split(addr, ",") {
		host, _, err := net.SplitHostPort(strings.TrimSpace(a))
		if err != nil {
			continue
		}
		hosts = append(hosts, host)
	}
	return hosts
}

// sshRelayConfig reads the relay's knobs (claude-fleet#1413):
//
//	CCQUOTA_FLEET_SSH_CA_PUB      the SSH CA public key(s) whose user
//	                              certificates admit a person (a file of
//	                              authorized_keys lines); unset: sessions and
//	                              the viewer token only
//	CCQUOTA_FLEET_SSH_RELAY_MAX       concurrent relays per person (default 8)
//	CCQUOTA_FLEET_SSH_RELAY_RATE_BPS  bytes/second per person, both ways (default
//	                              4 MiB/s; -1 unlimited)
func sshRelayConfig(srv *api.Server) error {
	if path := os.Getenv("CCQUOTA_FLEET_SSH_CA_PUB"); path != "" {
		b, err := os.ReadFile(path)
		if err != nil {
			return fmt.Errorf("CCQUOTA_FLEET_SSH_CA_PUB: %w", err)
		}
		if srv.SSHRelayCA, err = api.ParseSSHRelayCA(b); err != nil {
			return fmt.Errorf("CCQUOTA_FLEET_SSH_CA_PUB: %w", err)
		}
	}
	srv.ChatGeoDB = os.Getenv("CCQUOTA_FLEET_CHAT_GEO_DB")
	frames, err := api.ParseChatFrameOrigins(os.Getenv("CCQUOTA_FLEET_CHAT_FRAME_ORIGINS"))
	if err != nil {
		return fmt.Errorf("CCQUOTA_FLEET_CHAT_FRAME_ORIGINS: %w", err)
	}
	srv.ChatFrameOrigins = frames
	srv.ChatRelayKeepSecs = 90 // a chat relay is kept for the next request (task V9DJ B)
	for _, kv := range []struct {
		name string
		set  func(int64)
	}{
		{"CCQUOTA_FLEET_SSH_RELAY_MAX", func(n int64) { srv.SSHRelayMaxPerUser = int(n) }},
		{"CCQUOTA_FLEET_SSH_RELAY_RATE_BPS", func(n int64) { srv.SSHRelayRateBPS = n }},
		{"CCQUOTA_FLEET_CHAT_RELAY_MAX", func(n int64) { srv.ChatRelayMaxPerLogin = int(n) }},
		{"CCQUOTA_FLEET_CHAT_RELAY_RATE_BPS", func(n int64) { srv.ChatRelayRateBPS = n }},
		{"CCQUOTA_FLEET_CHAT_PER_PERSON", func(n int64) { srv.ChatMaxPerPerson = int(n) }},
		{"CCQUOTA_FLEET_TERM_PER_PERSON", func(n int64) { srv.TermMaxPerPerson = int(n) }},
		{"CCQUOTA_FLEET_TERM_RELAY_MAX", func(n int64) { srv.TermRelayMaxPerLogin = int(n) }},
		{"CCQUOTA_FLEET_TERM_RELAY_RATE_BPS", func(n int64) { srv.TermRelayRateBPS = n }},
		{"CCQUOTA_FLEET_CHAT_PER_MINUTE", func(n int64) { srv.ChatPerMinute = int(n) }},
		{"CCQUOTA_FLEET_CHAT_RELAY_KEEP_SECS", func(n int64) { srv.ChatRelayKeepSecs = int(n) }},
		{"CCQUOTA_FLEET_LINK_SAMPLE_SECS", func(n int64) { srv.LinkSampleSecs = int(n) }},
		{"CCQUOTA_FLEET_CHAT_LINK_WAIT_SECS", func(n int64) { srv.ChatLinkWaitSecs = int(n) }},
	} {
		v := os.Getenv(kv.name)
		if v == "" {
			continue
		}
		n, err := strconv.ParseInt(v, 10, 64)
		if err != nil {
			return fmt.Errorf("%s: %w", kv.name, err)
		}
		kv.set(n)
	}
	log.Printf("fleet relay at %s (%d CA key(s) for certificates)", control.SSHRelayPath, len(srv.SSHRelayCA))
	return nil
}

// migrateOnlyRun is `ccquota hub --migrate-only`: Open runs every pending
// numbered migration in its own transaction, so a failing one returns here
// with the database as it was. A missing file is refused rather than created —
// a rehearsal on an empty database proves nothing.
// simulate is the drill: a migration that fails, after the real ones ran, the
// way a broken one would — the caller exits non-zero and the copy is thrown
// away.
func migrateOnlyRun(dbFile string, out io.Writer, simulate bool) error {
	if _, err := os.Stat(dbFile); err != nil && !store.UsesPostgres() {
		return fmt.Errorf("--migrate-only: %w", err)
	}
	st, err := store.Open(dbFile)
	if err != nil {
		return fmt.Errorf("--migrate-only %s: %w", dbFile, err)
	}
	defer st.Close()
	ms, err := st.Migrations()
	if err != nil {
		return err
	}
	for _, m := range ms {
		fmt.Fprintf(out, "migration %d %s applied %s %s\n", m.ID, m.Name, m.AppliedAt, m.Detail)
	}
	if simulate {
		return errors.New("--migrate-only: simulated migration failure (--simulate-migration-failure)")
	}
	fmt.Fprintf(out, "migrate-only: %s ok (%d migrations recorded)\n", dbFile, len(ms))
	return nil
}

// siteOn reads CCQUOTA_SITE (claude-fleet#3583): on / 1 / true turn the
// public site on at "/", and so does an edition's name (sandbox, task PNWW);
// anything else — unset included — is off.
func siteOn(v string) bool {
	switch strings.ToLower(strings.TrimSpace(v)) {
	case "on", "1", "true", "yes", api.SiteEditionSandbox:
		return true
	}
	return false
}

// siteEdition is the front page CCQUOTA_SITE names: "sandbox" the Claude Code
// sandbox runtime's (task PNWW), anything else the default ("").
func siteEdition(v string) string {
	if strings.ToLower(strings.TrimSpace(v)) == api.SiteEditionSandbox {
		return api.SiteEditionSandbox
	}
	return ""
}

// recordFilePlanPrices records the --pricing file's subscription prices, as
// every start does. A file price a newer recorded price has superseded (set
// since with `ccquota plan --set` or the console) is skipped with a log line:
// the database keeps its newer price, and the hub starts. Refusing there took
// production down — every new pod exited 1 on the first price someone
// recorded after the file's date (claude-fleet T829). Any other error still
// stops the start.
func recordFilePlanPrices(st *store.Store, plans []model.SubscriptionPlan, file string) error {
	recorded := 0
	for _, pl := range plans {
		if err := st.SetPlanPrice(pl); err != nil {
			if errors.Is(err, store.ErrPriceBehind) {
				log.Printf("pricing: %s/%s from %s not recorded — %v; the newer recorded price stands (update the file to match)",
					pl.Source, pl.Plan, file, err)
				continue
			}
			return fmt.Errorf("--pricing: record %s/%s: %w", pl.Source, pl.Plan, err)
		}
		recorded++
	}
	if recorded > 0 {
		log.Printf("pricing: recorded %d subscription plan price(s) from %s", recorded, file)
	}
	return nil
}

// wxPayFromEnv wires Tokenman's 收银 (CCQUOTA_WXPAY_*): MODE on | probe |
// off (unset); probe sells only to CCQUOTA_WXPAY_PROBE_PEOPLE, at 1 fen. A
// mode with a missing or bad credential logs why and stays off.
func wxPayFromEnv(getenv func(string) string) *api.WxPay {
	p, err := api.NewWxPay(api.WxPayConfig{Mode: getenv("CCQUOTA_WXPAY_MODE"), MchID: getenv("CCQUOTA_WXPAY_MCHID"),
		AppID: getenv("CCQUOTA_WXPAY_APPID"), SerialNo: getenv("CCQUOTA_WXPAY_SERIAL_NO"), KeyPEM: getenv("CCQUOTA_WXPAY_KEY_PEM"),
		APIv3Key: getenv("CCQUOTA_WXPAY_APIV3_KEY"), PlatformKeyPEM: getenv("CCQUOTA_WXPAY_PLATFORM_KEY_PEM"),
		PlatformKeyID: getenv("CCQUOTA_WXPAY_PLATFORM_KEY_ID"), NotifyURL: getenv("CCQUOTA_WXPAY_NOTIFY_URL"),
		ProbePeople: getenv("CCQUOTA_WXPAY_PROBE_PEOPLE")})
	if err != nil {
		log.Printf("tokenman pay: off: %v", err)
		return nil
	}
	if p != nil {
		log.Printf("tokenman pay: on (merchant %s, probe=%v)", p.MchID, p.Probe)
	}
	return p
}

// reviewLoginFromEnv wires the platform reviewers' account
// (CCQUOTA_REVIEW_LOGIN_EMAIL + CCQUOTA_REVIEW_LOGIN_PASSWORD_HASH, bcrypt);
// either unset ⇒ nil, no way in.
func reviewLoginFromEnv(getenv func(string) string) *api.ReviewLogin {
	x := api.NewReviewLogin(getenv("CCQUOTA_REVIEW_LOGIN_EMAIL"), getenv("CCQUOTA_REVIEW_LOGIN_PASSWORD_HASH"))
	if x != nil {
		log.Printf("review sign-in: on, for %s", x.Email)
	}
	return x
}
