package credproxy

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"log"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// Main is `ccquota credproxy` — the cluster credential proxy
// (claude-fleet#1973, EPIC #1967 C6). Same image as the hub, its own
// Deployment (deploy/k8s/credproxy): stateless, so any number of replicas.
// Both builds run it — the hub image's (the Deployment's command) and the
// node's (agent/cli) — so it lives here, beside the proxy (claude-fleet#4814).
//
// Settings come from flags or the environment (flags win):
//
//	--listen     CCQUOTA_CREDPROXY_LISTEN     default 127.0.0.1:8788
//	--hub        CCQUOTA_CREDPROXY_HUB_URL    the hub (in the cluster: its Service)
//	(token)      CCQUOTA_FLEET_CREDPROXY_TOKEN[_FILE] — never a flag (argv is public)
//	(core)       CCQUOTA_CREDPROXY_CLAIMS_KEY[_FILE] + CCQUOTA_CREDPROXY_CALLER [+ _CORE_ID]:
//	             only when --hub is the credential gateway core — each callback signed
//	--relay      CCQUOTA_CREDPROXY_RELAY_URL  the Singapore relay (C7)
//	--direct     CCQUOTA_CREDPROXY_DIRECT=1   no relay: straight to the providers
//	--anthropic  CCQUOTA_CREDPROXY_ANTHROPIC_URL (with --direct)
//	--codex      CCQUOTA_CREDPROXY_CODEX_URL     (with --direct)
//	--deepseek   CCQUOTA_CREDPROXY_DEEPSEEK_URL  DeepSeek's Anthropic API (always direct, never the relay;
//	             default https://api.deepseek.com/anthropic)
//	--cache      CCQUOTA_CREDPROXY_CACHE      one hub answer's life (≤ 30s)
//	--stale      CCQUOTA_CREDPROXY_STALE      how long to ride out a hub that cannot answer
//	--session-pub CCQUOTA_CREDPROXY_SESSION_PUB fcp-h2's key (base64; default: the hub's answer)
//	--bedrock    CCQUOTA_CREDPROXY_BEDROCK_URL the Bedrock fallback's endpoint (default: the key's
//	             region, bedrock-runtime.<region>.amazonaws.com; whether it is used is the hub's
//	             fleet.fallback.bedrock, off by default — task PNWW)
//	--anthropic-allow CCQUOTA_CREDPROXY_ANTHROPIC_ALLOW enforce: refuse a request off
//	             AnthropicAllowSpec; anything else (default): let it through, logged
//	--pass-rate  CCQUOTA_CREDPROXY_PASS_RATE  requests a second per session pass, per replica,
//	             counted by the resolved pass id (Bearer and X-Api-Key alike); over it ⇒ 429
//	             pass_rate_limited + Retry-After. 0 (default) = no limit (claude-fleet#5927)
//	--pass-burst CCQUOTA_CREDPROXY_PASS_BURST that bucket's size (default: the rate)
func Main(version string, args []string) error {
	fs := flag.NewFlagSet("credproxy", flag.ExitOnError)
	env := func(k, d string) string {
		if v := strings.TrimSpace(os.Getenv(k)); v != "" {
			return v
		}
		return d
	}
	envDur := func(k string, d time.Duration) time.Duration {
		if v := os.Getenv(k); v != "" {
			if x, err := time.ParseDuration(v); err == nil {
				return x
			}
		}
		return d
	}
	listen := fs.String("listen", env("CCQUOTA_CREDPROXY_LISTEN", "127.0.0.1:8788"), "address to serve on")
	hub := fs.String("hub", env("CCQUOTA_CREDPROXY_HUB_URL", ""), "the hub's URL")
	relay := fs.String("relay", env("CCQUOTA_CREDPROXY_RELAY_URL", ""), "the Singapore relay's URL")
	direct := fs.Bool("direct", env("CCQUOTA_CREDPROXY_DIRECT", "") == "1", "send straight to the providers, not through the relay")
	anth := fs.String("anthropic", env("CCQUOTA_CREDPROXY_ANTHROPIC_URL", ""), "Anthropic's API (with --direct)")
	codex := fs.String("codex", env("CCQUOTA_CREDPROXY_CODEX_URL", ""), "Codex's API (with --direct)")
	deepseek := fs.String("deepseek", env("CCQUOTA_CREDPROXY_DEEPSEEK_URL", ""), "DeepSeek's Anthropic API (always direct)")
	cache := fs.Duration("cache", envDur("CCQUOTA_CREDPROXY_CACHE", MaxCacheTTL), "how long one hub answer is used (≤ 30s)")
	stale := fs.Duration("stale", envDur("CCQUOTA_CREDPROXY_STALE", 15*time.Minute), "how long an answer outlives --cache while the hub cannot answer")
	spub := fs.String("session-pub", env("CCQUOTA_CREDPROXY_SESSION_PUB", ""), "the key fcp-h2 passes are verified with (base64; default: learned from the hub)")
	bedrock := fs.String("bedrock", env("CCQUOTA_CREDPROXY_BEDROCK_URL", ""), "the Bedrock fallback's endpoint (default: by the key's region)")
	anthAllow := fs.String("anthropic-allow", env("CCQUOTA_CREDPROXY_ANTHROPIC_ALLOW", ""), "enforce: refuse Anthropic requests off the allow-list (default: log only)")
	passRate := fs.Float64("pass-rate", envFloat("CCQUOTA_CREDPROXY_PASS_RATE"), "requests a second per session pass, per replica (0 = no limit)")
	passBurst := fs.Int("pass-burst", int(envFloat("CCQUOTA_CREDPROXY_PASS_BURST")), "the per-pass bucket's size (default: the rate)")
	_ = fs.Parse(args)
	if *passRate < 0 || *passBurst < 0 {
		return errors.New("credproxy: --pass-rate / --pass-burst cannot be negative")
	}
	pub, err := ParseSessionPub(*spub)
	if err != nil {
		return fmt.Errorf("credproxy: --session-pub: %w", err)
	}

	tok, err := envOrFile("CCQUOTA_FLEET_CREDPROXY_TOKEN")
	if err != nil {
		return err
	}
	signer, err := coreSignerFromEnv(os.Getenv)
	if err != nil {
		return err
	}
	if *hub == "" || tok == "" {
		return errors.New("credproxy: needs the hub (--hub / CCQUOTA_CREDPROXY_HUB_URL) and CCQUOTA_FLEET_CREDPROXY_TOKEN[_FILE]")
	}
	if *cache > MaxCacheTTL {
		return fmt.Errorf("credproxy: --cache %s is longer than %s", *cache, MaxCacheTTL)
	}
	p, err := New(Config{
		Resolver:     &HubResolver{URL: *hub, Token: tok, Signer: signer},
		RelayURL:     *relay,
		Direct:       *direct,
		AnthropicURL: *anth,
		CodexURL:     *codex,
		DeepSeekURL:  *deepseek,
		CacheTTL:     *cache,
		StaleFor:     *stale,
		Audit:        func(l string) { fmt.Fprintln(os.Stdout, l) },
		SessionPub:   pub,
		BedrockURL:   *bedrock,
		// log only unless enforce: a request off the list is marked would_refuse
		AnthropicAllow: *anthAllow,
		PassRate:       *passRate,
		PassBurst:      *passBurst,
	})
	if err != nil {
		return err
	}
	road := "relay " + *relay
	if *direct {
		road = "DIRECT (no relay)"
	}
	// No ReadTimeout / WriteTimeout: a stream lasts as long as it lasts, and
	// net/http cancels a request when the read deadline passes (serve bounds
	// each body read itself, bodyReadTimeout).
	srv := &http.Server{Addr: *listen, Handler: p.Handler(), ReadHeaderTimeout: 30 * time.Second,
		IdleTimeout: 2 * time.Minute, MaxHeaderBytes: 256 << 10}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	errc := make(chan error, 1)
	go func() { errc <- srv.ListenAndServe() }()
	limit := "no per-pass limit"
	if *passRate > 0 {
		limit = fmt.Sprintf("per pass %g/s burst %d", *passRate, *passBurst)
	}
	log.Printf("credproxy %s: serving %s · hub %s · %s · cache %s · stale %s · %s", version, *listen, *hub, road, *cache, *stale, limit)
	select {
	case err := <-errc:
		return err
	case <-ctx.Done():
	}
	// A rollout: stop taking new requests, let the streams in flight finish
	// (the Deployment's grace period is longer than this).
	sctx, cancel := context.WithTimeout(context.Background(), 110*time.Second)
	defer cancel()
	return srv.Shutdown(sctx)
}

// coreSignerFromEnv is the proxy's claims signer when it is pointed at the
// credential gateway core itself (docs/dev/CRED-GATEWAY.md §5.4, ⑤a):
// CCQUOTA_CREDPROXY_CLAIMS_KEY[_FILE] (the seed `ccquota credgate keygen`
// writes), CCQUOTA_CREDPROXY_CALLER (its caller id on the core) and
// CCQUOTA_CREDPROXY_CORE_ID (the core's id, default "credgate"). None of them
// set — the hub, every proxy today — nil: nothing is signed. Some but not the
// key and the caller: refused, never half-signed.
func coreSignerFromEnv(getenv func(string) string) (*CoreSigner, error) {
	keyText, err := envOrFileWith(getenv, "CCQUOTA_CREDPROXY_CLAIMS_KEY")
	if err != nil {
		return nil, err
	}
	caller := strings.TrimSpace(getenv("CCQUOTA_CREDPROXY_CALLER"))
	aud := strings.TrimSpace(getenv("CCQUOTA_CREDPROXY_CORE_ID"))
	if keyText == "" && caller == "" && aud == "" {
		return nil, nil
	}
	if keyText == "" || caller == "" {
		return nil, errors.New("credproxy: pointed at the credential gateway core, the proxy needs both CCQUOTA_CREDPROXY_CLAIMS_KEY[_FILE] and CCQUOTA_CREDPROXY_CALLER")
	}
	key, err := ParseCoreClaimsKey(keyText)
	if err != nil {
		return nil, fmt.Errorf("credproxy: CCQUOTA_CREDPROXY_CLAIMS_KEY: %w", err)
	}
	if aud == "" {
		aud = "credgate"
	}
	return &CoreSigner{Caller: caller, Audience: aud, Key: key}, nil
}

// envOrFile reads a secret from $name, or the file $name_FILE names (which wins).
// envFloat reads a number from the environment (unset or not a number ⇒ 0).
func envFloat(k string) float64 {
	x, err := strconv.ParseFloat(strings.TrimSpace(os.Getenv(k)), 64)
	if err != nil {
		return 0
	}
	return x
}

func envOrFile(name string) (string, error) { return envOrFileWith(os.Getenv, name) }

func envOrFileWith(getenv func(string) string, name string) (string, error) {
	v := strings.TrimSpace(getenv(name))
	if path := getenv(name + "_FILE"); path != "" {
		b, err := os.ReadFile(path)
		if err != nil {
			return "", fmt.Errorf("%s_FILE: %w", name, err)
		}
		v = strings.TrimSpace(string(b))
	}
	return v, nil
}
