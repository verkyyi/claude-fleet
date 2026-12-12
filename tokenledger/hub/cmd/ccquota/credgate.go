package main

import (
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"syscall"
	"text/tabwriter"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/api"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/server"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/hubseal"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/leader"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// `ccquota credgate` — the credential gateway core as its own process
// (docs/dev/CRED-GATEWAY.md §5, P1 ③c):
//
//	ccquota credgate serve                 the core: /v1/gw/… and the proxy's four routes
//	ccquota credgate caller add|list|disable|enable|rotate|set
//	ccquota credgate key mint|list|revoke  a caller's keys (fgk_…, shown once)
//	ccquota credgate keygen                an Ed25519 claims key (seed + public half)
//	ccquota credgate migrate               the core's rows hub ⇄ core (credgate_migrate.go)
//	ccquota credgate reseal-hub [--back]   the hub's own blobs: vault key ⇄ its own key
//
// Nothing here runs unless someone starts it; the hub keeps its embedded core
// until CCQUOTA_FLEET_CREDGATE_URL names this one.

const credgateUsage = `ccquota credgate — the credential gateway core as its own process

  serve                          run the core (env: CCQUOTA_CREDGATE_LISTEN, _DB, _ID;
                                 the vault and pass keys as the hub reads them)
  caller add --id ID --scopes a,b [--subjects p:*,… | --full-range [--another-full-range]]
             [--sources …] [--tenants …] [--budgets 5h=N,7d=N | --no-budget] [--public-key B64]
             [--replace]          an existing id: the whole record replaced, changes listed
                                 (a pass:self caller: --budgets, or --no-budget)
  caller list | disable ID | enable ID [--another-full-range]
  caller rotate ID --public-key B64   a new claims key, nothing else changed
  caller set ID --<field> VALUE       one field (--name, --scopes, --subjects|--full-range, --sources,
                                 --tenants, --budgets), nothing else; each prints before → after
  key mint --caller ID [--expires 720h] [--no-budget]   print a new key once
                                 (a pass:self caller: a ceiling on record, or --no-budget)
  key list --caller ID | revoke PREFIX
  keygen [--out FILE]            a claims key: the seed to FILE (0600), the public half printed
  seal-probe                     ON THE HUB: a probe sealed with the hub's own key
                                 (CCQUOTA_FLEET_HUB_SEAL_KEY) — nothing secret, print it
  seal-check --probe P [--wait D] ON THE CORE: refuses (exit 1) when the vault key — or the
                                 pre-KMS key still set — opens P: the hub's key is the vault's;
                                 a vault still locked after D (30s) is exit 1 too, not compared
                                 (CRED-GATEWAY.md §7 ⑤b checklist)
  migrate --hub DB --core DB [--back] [--dry-run] [--prune]
                                 the core's rows hub → core (--back: core → hub), idempotent,
                                 checked after the copy (ccquota credgate migrate -h)
  svc-check [--db PATH] [--allow-none]
                                 ON A HUB ON THE CORE: every service in use asked through the
                                 hub's own routes — a standing pass issued, renewed, resolved
                                 by the core and revoked; the pool's Codex really lent; every
                                 standing pass on the core judged as the hub judges it. Exit 1
                                 on any FAIL, and when no service was asked unless --allow-none
                                 (CREDGATE-CUTOVER.md)
  reseal-hub [--db PATH] [--back] [--dry-run] [--wait D]
                                 ON THE HUB, in the switch's window: the hub's own blobs (chat
                                 copies, LivePage keys, trial conversations) vault key →
                                 CCQUOTA_FLEET_HUB_SEAL_KEY; --back the other way (§8 #8)
`

func runCredgate(args []string) error {
	if len(args) == 0 {
		fmt.Fprint(os.Stderr, credgateUsage)
		return errors.New("credgate: which command?")
	}
	switch args[0] {
	case "serve":
		return credgateServe(args[1:])
	case "caller":
		return credgateCaller(args[1:])
	case "key":
		return credgateKey(args[1:])
	case "keygen":
		return credgateKeygen(args[1:])
	case "seal-probe":
		return credgateSealProbe(args[1:], os.Getenv, os.Stdout)
	case "seal-check":
		return credgateSealCheck(args[1:])
	case "migrate":
		return credgateMigrate(args[1:])
	case "reseal-hub":
		return credgateReseal(args[1:])
	case "svc-check":
		return credgateSvcCheck(args[1:], os.Stdout)
	case "help", "-h", "--help":
		fmt.Fprint(os.Stdout, credgateUsage)
		return nil
	}
	fmt.Fprint(os.Stderr, credgateUsage)
	return fmt.Errorf("credgate: unknown command %q", args[0])
}

// credgateDB is the core's own database: CCQUOTA_CREDGATE_DB (a SQLite
// path), else ~/.ccquota/credgate.db; CCQUOTA_DB_URL in the core's own
// environment puts it on Postgres instead.
func credgateDB(flagValue string) string {
	if flagValue != "" {
		return flagValue
	}
	if v := os.Getenv("CCQUOTA_CREDGATE_DB"); v != "" {
		return v
	}
	home, _ := os.UserHomeDir()
	return home + "/.ccquota/credgate.db"
}

// credgateRefreshCheck refuses what a remote core does not do (§5.6): a
// refresh relayed through a node needs the hub's node links, so the refresh
// token would cross the hub in the clear.
func credgateRefreshCheck(where string) error {
	switch v := strings.ToLower(strings.TrimSpace(os.Getenv("CCQUOTA_FLEET_OAUTH_REFRESH_VIA"))); v {
	case "", "direct":
		return nil
	case "node":
		return fmt.Errorf("%s: CCQUOTA_FLEET_OAUTH_REFRESH_VIA=node is not supported with a remote credential gateway core "+
			"(the refresh token would cross the hub; docs/dev/CRED-GATEWAY.md §5.6) — use direct, or the embedded core", where)
	default:
		return fmt.Errorf("%s: CCQUOTA_FLEET_OAUTH_REFRESH_VIA=%s is not yet carried by a remote credential gateway core — use direct, or the embedded core", where, v)
	}
}

// credgateQuota reads the core's own quota reader (CRED-GATEWAY §5.6 末尾):
//
//	CCQUOTA_CREDGATE_QUOTA=direct           read every source straight from
//	                                        the upstreams (api.anthropic.com,
//	                                        chatgpt.com)
//	CCQUOTA_CREDGATE_QUOTA_INTERVAL=5m      between rounds (at least 1m)
//
// Unset or off reads nothing. relay is refused: a relay checks the quota pass
// with the hub, which a remote hub can no longer sign (P2 moves the relay's
// check onto the core) — refused at start rather than reading nothing.
func credgateQuota(getenv func(string) string) (bool, time.Duration, error) {
	switch v := strings.ToLower(strings.TrimSpace(getenv("CCQUOTA_CREDGATE_QUOTA"))); v {
	case "", "off":
		return false, 0, nil
	case "direct":
	case "relay":
		return false, 0, errors.New("CCQUOTA_CREDGATE_QUOTA=relay is not carried by a remote credential gateway core yet: " +
			"the relay checks a quota pass with the hub, which no longer signs one (docs/dev/CRED-GATEWAY.md §5.6) — use direct")
	default:
		return false, 0, fmt.Errorf("CCQUOTA_CREDGATE_QUOTA: %q is not direct or off", v)
	}
	every := credgate.QuotaReadEvery
	if raw := strings.TrimSpace(getenv("CCQUOTA_CREDGATE_QUOTA_INTERVAL")); raw != "" {
		d, err := time.ParseDuration(raw)
		if err != nil || d < credgate.QuotaReadMin {
			return false, 0, fmt.Errorf("CCQUOTA_CREDGATE_QUOTA_INTERVAL: %q is not a duration of at least %s", raw, credgate.QuotaReadMin)
		}
		every = d
	}
	return true, every, nil
}

// credgateElector is the core's replica elector: through its Postgres
// database, else (SQLite) a single core that leads everything.
func credgateElector() (*leader.Elector, error) {
	url := ""
	if store.UsesPostgres() {
		url = os.Getenv("CCQUOTA_DB_URL")
	}
	e, err := leader.New(url, "")
	if err != nil {
		return nil, err
	}
	if e.Elected() {
		log.Printf("credgate: core replica %s: a source's refresh is held across replicas; one replica reads the quota", e.Name())
	}
	return e, nil
}

func credgateServe(args []string) error {
	fs := flag.NewFlagSet("credgate serve", flag.ExitOnError)
	addr := fs.String("addr", envOr("CCQUOTA_CREDGATE_LISTEN", "127.0.0.1:8790"), "listen address (loopback by default)")
	dbPath := fs.String("db", "", "the core's database (default $CCQUOTA_CREDGATE_DB, else ~/.ccquota/credgate.db)")
	id := fs.String("id", envOr("CCQUOTA_CREDGATE_ID", "credgate"), "this core's id: the audience every claim names")
	tlsCert := fs.String("tls-cert", os.Getenv("CCQUOTA_CREDGATE_TLS_CERT"), "serve HTTPS with this PEM certificate")
	tlsKey := fs.String("tls-key", envOr("CCQUOTA_CREDGATE_TLS_KEY", ""), "the PEM key file for --tls-cert (a path)")
	behindTLS := fs.Bool("behind-tls", os.Getenv("CCQUOTA_CREDGATE_BEHIND_TLS") == "1",
		"acknowledge a non-loopback bind with TLS terminated in front of it")
	replayMax := fs.Int("replay-max", envInt("CCQUOTA_CREDGATE_REPLAY_MAX", server.DefaultReplayMax),
		"one caller's share of the replay table (live spent claims); a caller at it is refused alone")
	trusted := fs.String("trusted-proxy", os.Getenv("CCQUOTA_CREDGATE_TRUSTED_PROXIES"),
		"with --behind-tls: the CIDRs of the TLS proxies in front (comma list); a request from elsewhere, or whose --proxy-header is not https, is refused")
	proxyHeader := fs.String("proxy-header", envOr("CCQUOTA_CREDGATE_PROXY_HEADER", "X-Forwarded-Proto"),
		"the header a trusted proxy sets to the scheme the request reached it on")
	remoteAllow := fs.String("remote-allow", os.Getenv("CCQUOTA_CREDGATE_REMOTE_ALLOW"),
		"CIDRs a remote source may be dialled at although private, loopback or link-local (comma list; default none)")
	_ = fs.Parse(args)

	if err := credgateRefreshCheck("credgate serve"); err != nil {
		return err
	}
	quotaOn, quotaEvery, err := credgateQuota(os.Getenv)
	if err != nil {
		return err
	}
	plan, err := credgateListenPlan(*addr, *tlsCert, *tlsKey, *behindTLS, *trusted)
	if err != nil {
		return err
	}
	allow, err := server.ParseCIDRs(*remoteAllow)
	if err != nil {
		return fmt.Errorf("--remote-allow: %w", err)
	}
	st, err := store.Open(credgateDB(*dbPath))
	if err != nil {
		return err
	}
	defer st.Close()
	if err := st.EnsureNodes(); err != nil {
		return err
	}
	if w := credgateFullRangeWarning(st); w != "" {
		log.Print(w)
	}
	vault, err := fleetVaultFor(true, st, true)
	if err != nil {
		return err
	}
	// Several core replicas on one Postgres (§5.6 末尾, #5903 review): a
	// source's refresh is held across them (CrossLock, as the hub's replicas
	// hold it) and one replica reads the quota. SQLite is one core: the
	// elector leads everything and its lock is a no-op.
	elector, err := credgateElector()
	if err != nil {
		return err
	}
	defer elector.Close()
	credgate.WireReplicas(elector, vault, nil) // the vault's CrossLock; the reader below
	if vault != nil {
		// §6.1: sources another core lends — dialled only at public
		// addresses, checked at the dial (⑤b)
		vault.Remotes = &credgate.RemoteSources{Client: server.GuardedClient(allow)}
		// §2.16 (P2b): the browser sign-in's code exchange and the pasted
		// setup-token's probe, from the core's own network — the hub hands
		// the core the paste and never sees a verifier or a token answer
		vault.Exchange = credvault.DirectExchange(map[string]string{
			"claude": os.Getenv("CCQUOTA_FLEET_CLAUDE_TOKEN_URL"), "codex": os.Getenv("CCQUOTA_FLEET_CODEX_TOKEN_URL")})
		vault.ProbeSetup = credgate.ClaudeSetupProbe(nil, os.Getenv("CCQUOTA_CREDGATE_CLAUDE_PROBE_URL"))
	}
	cfg := server.Config{ID: *id, Store: st, Vault: vault, Version: Version, ReplayMax: *replayMax,
		TLSForwarded: plan.forwarded, TrustedProxies: plan.trusted, ProxyHeader: *proxyHeader}
	key, ok, err := api.LoadSessionCredKey(os.Getenv)
	if err != nil {
		return err
	}
	if ok {
		cfg.SessionKey = key
	} else {
		log.Printf("credgate: no CCQUOTA_FLEET_SESSION_CRED_KEY — session passes are off")
	}
	if prev, ok, err := api.LoadSessionCredKeyPrev(os.Getenv); err != nil {
		return err
	} else if ok {
		cfg.SessionKeyPrev = prev
	}
	if rk, ok, err := api.LoadRelaySignKey(os.Getenv); err != nil {
		return err
	} else if ok {
		cfg.SignKey = rk
	}
	if rp, ok, err := api.LoadRelaySignKeyPrev(os.Getenv); err != nil {
		return err
	} else if ok {
		cfg.SignPubPrev = rp
	}
	core := server.New(cfg)
	srv := &http.Server{Addr: *addr, Handler: core, ReadHeaderTimeout: 10 * time.Second,
		ReadTimeout: 30 * time.Second, WriteTimeout: 60 * time.Second}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	// the replay table and a pass's marks (credgate_seen, ⑤b): pruned here
	// and nowhere else — an embedded hub never reads or writes the table
	go credgatePruneLoop(ctx, core, time.Minute)
	if quotaOn {
		if vault == nil {
			log.Printf("credgate: CCQUOTA_CREDGATE_QUOTA=direct set, but the credential vault is off — no source to read")
		} else {
			log.Printf("credgate: this core reads every source's quota itself, straight from the upstreams, every %s (CCQUOTA_CREDGATE_QUOTA=direct); the hub files each reading from the core's events", quotaEvery)
			reader := core.QuotaReader(quotaEvery)
			credgate.WireReplicas(elector, vault, reader) // one replica reads, never one whose vault is locked
			go reader.Run(ctx)
		}
	} else if vault != nil {
		log.Printf("credgate: WARNING: this core reads no pool quota (CCQUOTA_CREDGATE_QUOTA unset) — with the remote wiring nobody reads it: set CCQUOTA_CREDGATE_QUOTA=direct here and CCQUOTA_FLEET_HUB_QUOTA=core on the hub (CRED-GATEWAY.md §5.6)")
	}
	go elector.Run(ctx)
	go func() {
		<-ctx.Done()
		sh, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		_ = srv.Shutdown(sh)
	}()
	ln, err := plan.listen()
	if err != nil {
		return err
	}
	log.Printf("credgate: core %s listening on %s (vault %v, tls forwarded %v)", *id, *addr, vault != nil, plan.forwarded)
	if *tlsCert != "" {
		err = srv.ServeTLS(ln, *tlsCert, *tlsKey)
	} else {
		err = srv.Serve(ln)
	}
	if errors.Is(err, http.ErrServerClosed) {
		return nil
	}
	return err
}

// listenPlan is where serve listens and what it asks of each request.
type listenPlan struct {
	network, address string
	forwarded        bool
	trusted          []*net.IPNet
}

// credgateListenPlan reads --addr and the TLS flags (⑤b 第 6 条): a unix
// socket (unix:/path) or a loopback address needs nothing more; any other
// address serves TLS itself (--tls-cert/--tls-key), or says --behind-tls AND
// names the proxies in front (--trusted-proxy), whose header must then say
// https on every request — --behind-tls alone is no longer taken on trust.
func credgateListenPlan(addr, tlsCert, tlsKey string, behindTLS bool, trusted string) (listenPlan, error) {
	if (tlsCert == "") != (tlsKey == "") {
		return listenPlan{}, errors.New("--tls-cert and --tls-key go together")
	}
	tp, err := server.ParseCIDRs(trusted)
	if err != nil {
		return listenPlan{}, fmt.Errorf("--trusted-proxy: %w", err)
	}
	p := listenPlan{network: "tcp", address: addr, trusted: tp}
	local := false
	if path, ok := strings.CutPrefix(addr, "unix:"); ok {
		if path == "" {
			return listenPlan{}, errors.New("--addr unix: needs a socket path")
		}
		p.network, p.address, local = "unix", path, true
	} else {
		host, _, err := net.SplitHostPort(addr)
		if err != nil {
			return listenPlan{}, fmt.Errorf("--addr %q: %w", addr, err)
		}
		local = isLoopback(host)
	}
	switch {
	case tlsCert != "":
	case behindTLS && len(tp) > 0:
		p.forwarded = true
	case local:
		// only this computer reaches it (a TLS proxy here, if any: with no
		// --trusted-proxy there is no header to check)
	case behindTLS:
		return listenPlan{}, fmt.Errorf("--behind-tls on %s, which is not this computer's own: name the TLS proxies in front with "+
			"--trusted-proxy <CIDR,…> (CCQUOTA_CREDGATE_TRUSTED_PROXIES) — every request must come from one and carry its "+
			"https header — or listen on loopback / a unix socket", addr)
	default:
		return listenPlan{}, fmt.Errorf("--addr %s is not loopback: the caller keys and claims are bearer material — serve with --tls-cert/--tls-key, "+
			"or put TLS in front and say --behind-tls with --trusted-proxy (CCQUOTA_CREDGATE_BEHIND_TLS=1, _TRUSTED_PROXIES)", addr)
	}
	return p, nil
}

// listen opens the plan's listener (a unix socket: a stale one removed,
// the new one 0660).
func (p listenPlan) listen() (net.Listener, error) {
	if p.network != "unix" {
		return net.Listen(p.network, p.address)
	}
	if fi, err := os.Lstat(p.address); err == nil && fi.Mode()&os.ModeSocket != 0 {
		_ = os.Remove(p.address)
	}
	ln, err := net.Listen("unix", p.address)
	if err != nil {
		return nil, err
	}
	if err := os.Chmod(p.address, 0o660); err != nil {
		ln.Close()
		return nil, err
	}
	return ln, nil
}

// envInt is an integer environment variable, def when unset or unreadable.
func envInt(key string, def int) int {
	if v, err := strconv.Atoi(strings.TrimSpace(os.Getenv(key))); err == nil {
		return v
	}
	return def
}

// credgatePruneLoop drops the rows of credgate_seen past their life, every
// interval, until ctx ends.
func credgatePruneLoop(ctx context.Context, core *server.Server, every time.Duration) {
	t := time.NewTicker(every)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			if _, err := core.Prune(time.Now()); err != nil {
				log.Printf("credgate: prune the replay table: %v", err)
			}
		}
	}
}

// credgateFullRangeWarning is the line `serve` says at start when the core's
// database holds more than one enabled caller of the full range (§5.8, ⑤a:
// only the hub should be one — what the full range states, the core takes as
// fact); "" otherwise.
func credgateFullRangeWarning(st *store.Store) string {
	cs, err := st.CredgateCallers()
	if err != nil {
		return "credgate: WARNING: the callers cannot be read to count the full range: " + err.Error()
	}
	ids := server.FullRangeCallers(cs)
	if len(ids) <= 1 {
		return ""
	}
	return fmt.Sprintf("credgate: WARNING: %d callers of the full range (%s) — only the hub should be one: each may state "+
		"any person's budget meters, bindings and pushed documents (docs/dev/CRED-GATEWAY.md §5.8); "+
		"`ccquota credgate caller disable <id>` the ones that are not the hub", len(ids), strings.Join(ids, ", "))
}

func openCredgateStore(dbPath string) (*store.Store, error) {
	p := credgateDB(dbPath)
	if !store.UsesPostgres() {
		if _, err := os.Stat(p); err != nil {
			return nil, fmt.Errorf("%s: %w (start `ccquota credgate serve` once, or pass --db)", p, err)
		}
	}
	return store.Open(p)
}

func credgateCaller(args []string) error {
	if len(args) == 0 {
		return errors.New("credgate caller add|list|disable|enable|rotate|set")
	}
	fs := flag.NewFlagSet("credgate caller", flag.ExitOnError)
	dbPath := fs.String("db", "", "the core's database")
	cid := fs.String("id", "", "caller id")
	name := fs.String("name", "", "a readable name")
	scopes := fs.String("scopes", "", "comma list: "+strings.Join(credgate.AllScopes, ","))
	subjects := fs.String("subjects", "", "subject patterns it may sign for (p:*, svc:<name>, …)")
	fullRange := fs.Bool("full-range", false, "it may sign for everyone ("+strings.Join(credgate.FullRangeSubjects, ",")+") — the hub; most routes answer only such a caller")
	sources := fs.String("sources", "", "its own sources (subscription IDs for a service, owner/provider/account for a borrowing core)")
	tenants := fs.String("tenants", "", "a service's tenants")
	budgets := fs.String("budgets", "", "its own ceiling: <span>=<tokens>,… (span 5h|24h|7d|30d) on svc:<id>, held beside a pushed svc:<id> budget — the stricter wins")
	fallback := fs.String("fallback", "", "refused: a caller has no Bedrock fallback of its own (CRED-GATEWAY.md §7 ⑤a)")
	pub := fs.String("public-key", "", "its Ed25519 claims key, base64 (ccquota credgate keygen)")
	another := fs.Bool("another-full-range", false, "with --full-range: add it although another caller of the full range exists (only the hub should be one)")
	noBudget := fs.Bool("no-budget", false, "a pass:self caller with no ceiling of its own (--budgets): say it, else refused")
	replace := fs.Bool("replace", false, "the id exists: replace its WHOLE record with this one (every field not given is cleared); the changed fields are listed")
	sub := args[0]
	rest := args[1:]
	if (sub == "disable" || sub == "enable" || sub == "rotate" || sub == "set") && len(rest) > 0 && !strings.HasPrefix(rest[0], "-") {
		*cid, rest = rest[0], rest[1:]
	}
	_ = fs.Parse(rest)
	st, err := openCredgateStore(*dbPath)
	if err != nil {
		return err
	}
	defer st.Close()
	now := time.Now()
	switch sub {
	case "add":
		if *cid == "" {
			return errors.New("--id is required")
		}
		if err := credgate.ValidCallerID(*cid); err != nil {
			return fmt.Errorf("--id: %w", err)
		}
		if *fallback != "" {
			return errors.New("--fallback: a caller has no Bedrock fallback of its own — the fallback is the hub's, " +
				"its switch and cap pushed as settings (docs/dev/CRED-GATEWAY.md §7 ⑤a)")
		}
		bud := splitList(*budgets)
		if _, err := credgate.ParseCallerBudgets(bud, "svc:"+*cid); err != nil {
			return fmt.Errorf("--budgets: %w", err)
		}
		sc := splitList(*scopes)
		for _, s := range sc {
			if !credgate.ValidScope(s) {
				return fmt.Errorf("scope %q: one of %s", s, strings.Join(credgate.AllScopes, ", "))
			}
		}
		if *pub != "" {
			if b, err := base64.StdEncoding.DecodeString(*pub); err != nil || len(b) != ed25519.PublicKeySize {
				return errors.New("--public-key: a base64 Ed25519 public key")
			}
		}
		subs := splitList(*subjects)
		if *fullRange {
			if len(subs) > 0 {
				return errors.New("--full-range or --subjects, not both")
			}
			subs = append([]string(nil), credgate.FullRangeSubjects...)
		}
		// the full range is judged on the subjects written, not the flag:
		// --subjects 'p:*,svc:*,m:*,org:*' (or more) is the full range too
		if server.IsFullRange(&corestore.Caller{Subjects: subs}) {
			if err := credgateOtherFullRange(st, *cid, *another); err != nil {
				return err
			}
		}
		c := corestore.Caller{ID: *cid, Name: *name, PublicKey: *pub, Scopes: sc, Subjects: subs,
			Sources: splitList(*sources), Tenants: splitList(*tenants), Budgets: bud, Enabled: true}
		if credgate.HasScope(&c, credgate.ScopePassSelf) && len(bud) == 0 && !*noBudget {
			// its keys mint passes no ceiling of the core holds: say it (⑤a
			// review — the key mint's check alone was lost on a re-add)
			return fmt.Errorf("caller %s mints its own passes (pass:self) and names no ceiling: give it --budgets "+
				"<span>=<tokens>,…, or say --no-budget", *cid)
		}
		old, err := st.CredgateCaller(*cid)
		switch {
		case errors.Is(err, corestore.ErrNoCaller):
		case err != nil:
			return err
		case !*replace:
			// a whole-record write: a re-add that leaves a flag out clears
			// that field (a pass:self ceiling with it) while the keys live on
			return fmt.Errorf("caller %s exists: `caller add` writes the whole record, so a field not given would be "+
				"cleared — give every field and --replace (the changed fields are listed), or change one field with `caller set` / "+
				"`caller rotate` / `caller enable` / "+
				"`caller disable`", *cid)
		default:
			c.CreatedAt = old.CreatedAt
			for _, d := range callerChanges(*old, c) {
				fmt.Fprintf(os.Stderr, "caller %s: %s\n", *cid, d)
			}
		}
		return st.PutCredgateCaller(c, now)
	case "list":
		cs, err := st.CredgateCallers()
		if err != nil {
			return err
		}
		tw := tabwriter.NewWriter(os.Stdout, 0, 2, 2, ' ', 0)
		fmt.Fprintln(tw, "ID\tENABLED\tSCOPES\tSUBJECTS\tKEY")
		for _, c := range cs {
			fmt.Fprintf(tw, "%s\t%v\t%s\t%s\t%v\n", c.ID, c.Enabled, strings.Join(c.Scopes, ","), strings.Join(c.Subjects, ","), c.PublicKey != "")
		}
		return tw.Flush()
	case "disable", "enable":
		c, err := st.CredgateCaller(*cid)
		if err != nil {
			return err
		}
		if sub == "enable" && !c.Enabled && server.IsFullRange(c) {
			if err := credgateOtherFullRange(st, c.ID, *another); err != nil {
				return err
			}
		}
		next := *c
		next.Enabled = sub == "enable"
		return credgatePutOne(st, *c, next, now)
	case "rotate":
		// a new claims public key, and nothing else (⑤b)
		c, err := st.CredgateCaller(*cid)
		if err != nil {
			return err
		}
		if b, err := base64.StdEncoding.DecodeString(*pub); err != nil || len(b) != ed25519.PublicKeySize {
			return errors.New("--public-key: a base64 Ed25519 public key (ccquota credgate keygen)")
		}
		next := *c
		next.PublicKey = *pub
		return credgatePutOne(st, *c, next, now)
	case "set":
		// one field, and only it (⑤b): what `add --replace` would rewrite whole
		c, err := st.CredgateCaller(*cid)
		if err != nil {
			return err
		}
		given := map[string]bool{}
		fs.Visit(func(f *flag.Flag) { given[f.Name] = true })
		var field []string
		for _, f := range []string{"name", "scopes", "subjects", "sources", "tenants", "budgets", "full-range"} {
			if given[f] {
				field = append(field, f)
			}
		}
		if len(field) != 1 || given["public-key"] || given["fallback"] || given["replace"] {
			return errors.New("credgate caller set ID: exactly one of --name, --scopes, --subjects (or --full-range), --sources, " +
				"--tenants, --budgets (the key: `caller rotate`, enabled: `caller enable|disable`)")
		}
		next := *c
		switch field[0] {
		case "name":
			next.Name = *name
		case "scopes":
			next.Scopes = splitList(*scopes)
			for _, sc := range next.Scopes {
				if !credgate.ValidScope(sc) {
					return fmt.Errorf("scope %q: one of %s", sc, strings.Join(credgate.AllScopes, ", "))
				}
			}
		case "subjects", "full-range":
			next.Subjects = splitList(*subjects)
			if *fullRange {
				next.Subjects = append([]string(nil), credgate.FullRangeSubjects...)
			}
			if server.IsFullRange(&next) && !server.IsFullRange(c) {
				if err := credgateOtherFullRange(st, c.ID, *another); err != nil {
					return err
				}
			}
		case "sources":
			next.Sources = splitList(*sources)
		case "tenants":
			next.Tenants = splitList(*tenants)
		case "budgets":
			next.Budgets = splitList(*budgets)
			if _, err := credgate.ParseCallerBudgets(next.Budgets, "svc:"+c.ID); err != nil {
				return fmt.Errorf("--budgets: %w", err)
			}
		}
		if credgate.HasScope(&next, credgate.ScopePassSelf) && len(next.Budgets) == 0 && !*noBudget {
			return fmt.Errorf("caller %s mints its own passes (pass:self) and would name no ceiling: give it --budgets, or say --no-budget", c.ID)
		}
		return credgatePutOne(st, *c, next, now)
	}
	return fmt.Errorf("credgate caller: unknown %q", sub)
}

// credgatePutOne writes a caller changed by one command and prints each
// changed field before → after (callerChanges).
func credgatePutOne(st *store.Store, old, next corestore.Caller, now time.Time) error {
	if err := st.PutCredgateCaller(next, now); err != nil {
		return err
	}
	for _, d := range callerChanges(old, next) {
		fmt.Fprintf(os.Stdout, "caller %s: %s\n", next.ID, d)
	}
	return nil
}

// credgateOtherFullRange refuses a caller of the full range while another
// enabled one exists, unless --another-full-range was said: only the hub
// should be one — what it states about any person the core takes as fact.
func credgateOtherFullRange(st *store.Store, id string, another bool) error {
	cs, err := st.CredgateCallers()
	if err != nil {
		return err
	}
	var others []string
	for _, o := range server.FullRangeCallers(cs) {
		if o != id {
			others = append(others, o)
		}
	}
	if len(others) == 0 || another {
		return nil
	}
	return fmt.Errorf("a caller of the full range exists already (%s): only the hub should be one — "+
		"what it states about any person the core takes as fact (docs/dev/CRED-GATEWAY.md §5.8); "+
		"say --another-full-range to make %s a second one anyway", strings.Join(others, ", "), id)
}

// callerChanges lists what a --replace changes, field by field (a public
// key only as «changed»).
func callerChanges(old, c corestore.Caller) []string {
	var out []string
	list := func(name string, a, b []string) {
		if strings.Join(a, ",") != strings.Join(b, ",") {
			out = append(out, fmt.Sprintf("%s: %q → %q", name, strings.Join(a, ","), strings.Join(b, ",")))
		}
	}
	if old.Name != c.Name {
		out = append(out, fmt.Sprintf("name: %q → %q", old.Name, c.Name))
	}
	if old.PublicKey != c.PublicKey {
		out = append(out, fmt.Sprintf("public key: %s → %s", keyPrint(old.PublicKey), keyPrint(c.PublicKey)))
	}
	list("scopes", old.Scopes, c.Scopes)
	list("subjects", old.Subjects, c.Subjects)
	list("sources", old.Sources, c.Sources)
	list("tenants", old.Tenants, c.Tenants)
	list("budgets", old.Budgets, c.Budgets)
	if old.Enabled != c.Enabled {
		out = append(out, fmt.Sprintf("enabled: %v → %v", old.Enabled, c.Enabled))
	}
	if len(out) == 0 {
		out = append(out, "nothing changed")
	}
	return out
}

// keyPrint is a claims public key as a change lists it: its first 12
// characters (a public key; "-" for none).
func keyPrint(pub string) string {
	if pub == "" {
		return "-"
	}
	if len(pub) > 12 {
		return pub[:12] + "…"
	}
	return pub
}

func credgateKey(args []string) error {
	if len(args) == 0 {
		return errors.New("credgate key mint|list|revoke")
	}
	fs := flag.NewFlagSet("credgate key", flag.ExitOnError)
	dbPath := fs.String("db", "", "the core's database")
	cid := fs.String("caller", "", "caller id")
	expires := fs.Duration("expires", 0, "the key's life (0 = until revoked)")
	noBudget := fs.Bool("no-budget", false, "mint a pass:self caller's key with no ceiling of its own on record (say it; else refused)")
	sub := args[0]
	rest := args[1:]
	prefix := ""
	if sub == "revoke" && len(rest) > 0 && !strings.HasPrefix(rest[0], "-") {
		prefix, rest = rest[0], rest[1:]
	}
	_ = fs.Parse(rest)
	st, err := openCredgateStore(*dbPath)
	if err != nil {
		return err
	}
	defer st.Close()
	now := time.Now()
	switch sub {
	case "mint":
		if *cid == "" {
			return errors.New("--caller is required")
		}
		if err := credgateKeyBudgetCheck(st, *cid, *noBudget); err != nil {
			return err
		}
		var exp *time.Time
		if *expires > 0 {
			t := now.Add(*expires)
			exp = &t
		}
		key, k, err := credgate.MintCallerKey(st, *cid, exp, now)
		if err != nil {
			return err
		}
		fmt.Fprintf(os.Stderr, "key %s for %s — shown once, keep it in a secret store:\n", k.Prefix, *cid)
		fmt.Println(key)
		return nil
	case "list":
		ks, err := st.CredgateCallerKeys(*cid)
		if err != nil {
			return err
		}
		tw := tabwriter.NewWriter(os.Stdout, 0, 2, 2, ' ', 0)
		fmt.Fprintln(tw, "PREFIX\tCREATED\tEXPIRES\tREVOKED\tLIVE")
		for _, k := range ks {
			e, r := "-", "-"
			if k.ExpiresAt != nil {
				e = k.ExpiresAt.UTC().Format(time.RFC3339)
			}
			if k.RevokedAt != nil {
				r = k.RevokedAt.UTC().Format(time.RFC3339)
			}
			fmt.Fprintf(tw, "%s\t%s\t%s\t%s\t%v\n", k.Prefix, k.CreatedAt.UTC().Format(time.RFC3339), e, r, k.Live(now))
		}
		return tw.Flush()
	case "revoke":
		if prefix == "" {
			return errors.New("credgate key revoke PREFIX")
		}
		ok, err := st.RevokeCredgateCallerKey(prefix, now)
		if err != nil {
			return err
		}
		if !ok {
			return fmt.Errorf("no live key %s", prefix)
		}
		fmt.Fprintf(os.Stderr, "key %s revoked — every core replica refuses it within %s\n", prefix, credgate.CallerKeyTTL)
		return nil
	}
	return fmt.Errorf("credgate key: unknown %q", sub)
}

// credgateKeyBudgetCheck refuses a pass:self caller's key while its record
// names no ceiling (--budgets) and the minter did not say --no-budget (⑤a):
// such a service is held only by a budget the hub may or may not push.
func credgateKeyBudgetCheck(st *store.Store, callerID string, noBudget bool) error {
	c, err := st.CredgateCaller(callerID)
	if err != nil {
		return fmt.Errorf("caller %s: %w", callerID, err)
	}
	if !credgate.HasScope(c, credgate.ScopePassSelf) || len(c.Budgets) > 0 || noBudget {
		return nil
	}
	return fmt.Errorf("caller %s mints its own passes (pass:self) and its record names no ceiling: give it one "+
		"(`ccquota credgate caller add --id %s … --budgets 7d=<tokens>`), or say --no-budget to mint a key with none", callerID, callerID)
}

func credgateKeygen(args []string) error {
	fs := flag.NewFlagSet("credgate keygen", flag.ExitOnError)
	out := fs.String("out", "", "write the seed (base64) here, mode 0600")
	_ = fs.Parse(args)
	pub, priv, err := ed25519.GenerateKey(nil)
	if err != nil {
		return err
	}
	seed := base64.StdEncoding.EncodeToString(priv.Seed())
	if *out == "" {
		return errors.New("--out FILE is required: the seed is never printed")
	}
	if err := os.WriteFile(*out, []byte(seed+"\n"), 0o600); err != nil {
		return err
	}
	fmt.Println(base64.StdEncoding.EncodeToString(pub))
	return nil
}

// credgateRemote builds the hub's remote core from CCQUOTA_FLEET_CREDGATE_URL
// (unset: nil — the embedded core, as before).
func credgateRemote() (*credgate.Remote, error) {
	url := strings.TrimSpace(os.Getenv("CCQUOTA_FLEET_CREDGATE_URL"))
	if url == "" {
		return nil, nil
	}
	if err := credgateRefreshCheck("CCQUOTA_FLEET_CREDGATE_URL"); err != nil {
		return nil, err
	}
	key, err := envOrFile("CCQUOTA_FLEET_CREDGATE_KEY")
	if err != nil {
		return nil, err
	}
	seedB64, err := envOrFile("CCQUOTA_FLEET_CREDGATE_SIGN_KEY")
	if err != nil {
		return nil, err
	}
	seed, err := base64.StdEncoding.DecodeString(seedB64)
	if err != nil || len(seed) != ed25519.SeedSize {
		return nil, errors.New("CCQUOTA_FLEET_CREDGATE_SIGN_KEY[_FILE]: a base64 Ed25519 seed (ccquota credgate keygen)")
	}
	rem, err := credgate.NewRemote(credgate.RemoteConfig{URL: url, Key: key,
		CallerID: envOr("CCQUOTA_FLEET_CREDGATE_CALLER", "hub"), SignKey: ed25519.NewKeyFromSeed(seed),
		Audience: envOr("CCQUOTA_FLEET_CREDGATE_ID", "credgate")})
	if err != nil {
		return nil, fmt.Errorf("CCQUOTA_FLEET_CREDGATE_URL: %w", err)
	}
	log.Printf("fleet: the credential gateway core runs on its own at %s — the hub holds no credential", url)
	return rem, nil
}

// The seal probe's words — the same as hubseal.SameAs's, so the two checks
// are one check, asked from either side.
const sealProbePrincipal, sealProbePurpose, sealProbeData = "hubseal-probe", "hubseal-same-key", "probe"

// credgateSealProbe prints a probe sealed with the hub's own key (⑤b review):
// run on the hub, carried to the core by hand, checked there by seal-check.
// The probe is ciphertext of a fixed word — nothing of the key.
func credgateSealProbe(args []string, getenv func(string) string, out *os.File) error {
	fs := flag.NewFlagSet("credgate seal-probe", flag.ExitOnError)
	_ = fs.Parse(args)
	hs, ok, err := hubseal.Load(getenv)
	if err != nil {
		return err
	}
	if !ok {
		return fmt.Errorf("credgate seal-probe: %s is not set here — run it where the hub runs", hubseal.EnvKey)
	}
	blob, err := hs.SealPerson(sealProbeData, sealProbePrincipal, sealProbePurpose)
	if err != nil {
		return err
	}
	fmt.Fprintln(out, base64.RawURLEncoding.EncodeToString(blob))
	return nil
}

// sealSame is whether the vault v — or the pre-KMS key legacy, when still
// set — opens the probe: the hub's key is one of them. A vault still locked
// after wait (KMS unwraps its key in the background) is an error, never
// "different": nothing was compared.
func sealSame(v *credvault.Vault, legacy []byte, probe string, wait time.Duration) (bool, error) {
	blob, err := base64.RawURLEncoding.DecodeString(strings.TrimSpace(probe))
	if err != nil || len(blob) == 0 {
		return false, errors.New("credgate seal-check: --probe is not a probe seal-probe printed")
	}
	for end := time.Now().Add(wait); v.Locked() != nil && time.Now().Before(end); {
		time.Sleep(100 * time.Millisecond)
	}
	if l := v.Locked(); l != nil {
		return false, fmt.Errorf("credgate seal-check: not compared (没比成) — the vault is still locked after %s: %s", wait, l.Reason)
	}
	vaults := []*credvault.Vault{v}
	if legacy != nil {
		ls, err := credvault.NewSealer(legacy)
		if err != nil {
			return false, err
		}
		vaults = append(vaults, &credvault.Vault{Sealer: ls})
	}
	for _, x := range vaults {
		var got string
		err := x.OpenPerson(blob, &got, sealProbePrincipal, sealProbePurpose)
		if errors.Is(err, credvault.ErrLocked) {
			return false, fmt.Errorf("credgate seal-check: not compared (没比成) — %v", err)
		}
		if err == nil && got == sealProbeData {
			return true, nil
		}
	}
	return false, nil
}

// credgateSealCheck refuses when the core's vault key opens the hub's probe.
func credgateSealCheck(args []string) error {
	fs := flag.NewFlagSet("credgate seal-check", flag.ExitOnError)
	dbPath := fs.String("db", "", "the core's database (the vault key's wrapped copy, with KMS)")
	probe := fs.String("probe", "", "what `ccquota credgate seal-probe` printed on the hub")
	wait := fs.Duration("wait", 30*time.Second, "how long to wait for KMS to unlock the vault")
	_ = fs.Parse(args)
	if *probe == "" {
		return errors.New("credgate seal-check: --probe (run `ccquota credgate seal-probe` on the hub)")
	}
	st, err := store.Open(credgateDB(*dbPath))
	if err != nil {
		return err
	}
	defer st.Close()
	v, err := fleetVaultFor(true, st, true)
	if err != nil {
		return err
	}
	if v == nil {
		return errors.New("credgate seal-check: no vault key here — run it where the core runs")
	}
	// the pre-KMS key, if still set beside KMS: the hub's key may be that one
	legacy, _, err := credvault.LoadKey(os.Getenv)
	if err != nil {
		return err
	}
	same, err := sealSame(v, legacy, *probe, *wait)
	if err != nil {
		return err
	}
	if same {
		return fmt.Errorf("credgate seal-check: the hub's %s IS the vault's key — give the hub a key of its own (openssl rand -base64 32)", hubseal.EnvKey)
	}
	fmt.Println("credgate seal-check: the hub's key is not the vault's")
	return nil
}

// credgateSvcCheck runs api.CredgateSvcCheck in the hub's own environment
// (its database, CCQUOTA_FLEET_CREDGATE_*): one line per service and what was
// asked, exit 1 when any failed. Nothing secret is printed.
func credgateSvcCheck(args []string, out io.Writer) error {
	fs := flag.NewFlagSet("credgate svc-check", flag.ExitOnError)
	dbPath := fs.String("db", "", "the hub's database (default: $CCQUOTA_DB, else ~/.ccquota/ccquota.db; CCQUOTA_DB_URL: Postgres)")
	allowNone := fs.Bool("allow-none", false, "pass when no service is in use (a hub with no service traffic); without it, asking none FAILs")
	_ = fs.Parse(args)
	rem, err := credgateRemote()
	if err != nil {
		return err
	}
	if rem == nil {
		return errors.New("svc-check: CCQUOTA_FLEET_CREDGATE_URL is not set — run it where the hub runs on the core")
	}
	dbFile, err := resolveExistingDB(*dbPath)
	if err != nil {
		return err
	}
	st, err := store.Open(dbFile)
	if err != nil {
		return err
	}
	defer st.Close()
	if err := st.EnsureSvc(); err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()
	// a replica of the hub on the core: its writes (the routes' audit, a
	// check pass's documents) move the pushed version as the hub's do
	st.SetCredDocsRemote()
	srv := &api.Server{Store: st, CredRemote: rem}
	if err := srv.CredRemoteInit(); err != nil {
		return fmt.Errorf("svc-check: %w", err)
	}
	lines, err := srv.CredgateSvcCheck(ctx, time.Now(), api.SvcCheckOptions{AllowNone: *allowNone})
	failed, skipped := 0, 0
	for _, l := range lines {
		fmt.Fprintln(out, l.String())
		if l.Failed() {
			failed++
		}
		if l.Skip {
			skipped++
		}
	}
	if err != nil {
		return fmt.Errorf("svc-check: %w", err)
	}
	if failed > 0 {
		return fmt.Errorf("svc-check: %d of %d failed", failed, len(lines))
	}
	fmt.Fprintf(out, "svc-check: %d ok, %d skipped\n", len(lines)-skipped, skipped)
	return nil
}
