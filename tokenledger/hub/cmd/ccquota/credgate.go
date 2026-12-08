package main

import (
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"errors"
	"flag"
	"fmt"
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
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// `ccquota credgate` — the credential gateway core as its own process
// (docs/dev/CRED-GATEWAY.md §5, P1 ③c):
//
//	ccquota credgate serve                 the core: /v1/gw/… and the proxy's four routes
//	ccquota credgate caller add|list|disable|enable
//	ccquota credgate key mint|list|revoke  a caller's keys (fgk_…, shown once)
//	ccquota credgate keygen                an Ed25519 claims key (seed + public half)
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
  key mint --caller ID [--expires 720h] [--no-budget]   print a new key once
                                 (a pass:self caller: a ceiling on record, or --no-budget)
  key list --caller ID | revoke PREFIX
  keygen [--out FILE]            a claims key: the seed to FILE (0600), the public half printed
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
	_ = fs.Parse(args)

	if err := credgateRefreshCheck("credgate serve"); err != nil {
		return err
	}
	host, _, err := net.SplitHostPort(*addr)
	if err != nil {
		return fmt.Errorf("--addr %q: %w", *addr, err)
	}
	if !isLoopback(host) && *tlsCert == "" && !*behindTLS {
		return fmt.Errorf("--addr %s is not loopback: the caller keys and claims are bearer material — serve with --tls-cert/--tls-key, "+
			"or put TLS in front and say --behind-tls (CCQUOTA_CREDGATE_BEHIND_TLS=1)", *addr)
	}
	if (*tlsCert == "") != (*tlsKey == "") {
		return errors.New("--tls-cert and --tls-key go together")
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
	vault, err := fleetVault(true, st)
	if err != nil {
		return err
	}
	if vault != nil {
		vault.Remotes = &credgate.RemoteSources{} // §6.1: sources another core lends
	}
	cfg := server.Config{ID: *id, Store: st, Vault: vault, Version: Version, ReplayMax: *replayMax}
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
	go func() {
		<-ctx.Done()
		sh, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		_ = srv.Shutdown(sh)
	}()
	log.Printf("credgate: core %s listening on %s (vault %v)", *id, *addr, vault != nil)
	if *tlsCert != "" {
		err = srv.ListenAndServeTLS(*tlsCert, *tlsKey)
	} else {
		err = srv.ListenAndServe()
	}
	if errors.Is(err, http.ErrServerClosed) {
		return nil
	}
	return err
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
		return errors.New("credgate caller add|list|disable|enable")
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
	if (sub == "disable" || sub == "enable") && len(rest) > 0 && !strings.HasPrefix(rest[0], "-") {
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
				"cleared — give every field and --replace (the changed fields are listed), or use `caller enable` / "+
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
		c.Enabled = sub == "enable"
		return st.PutCredgateCaller(*c, now)
	}
	return fmt.Errorf("credgate caller: unknown %q", sub)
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
		out = append(out, "public key: changed")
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
