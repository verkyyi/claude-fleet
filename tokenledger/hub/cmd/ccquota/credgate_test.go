package main

import (
	"crypto/ed25519"
	"encoding/base64"
	"io"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// TestCredgateRemoteOffByDefault: no CCQUOTA_FLEET_CREDGATE_URL, no remote
// core — the embedded one, as before.
func TestCredgateRemoteOffByDefault(t *testing.T) {
	t.Setenv("CCQUOTA_FLEET_CREDGATE_URL", "")
	t.Setenv("CCQUOTA_FLEET_OAUTH_REFRESH_VIA", "node") // embedded: still allowed
	rem, err := credgateRemote()
	if rem != nil || err != nil {
		t.Fatalf("unset URL: %v %v", rem, err)
	}
}

// TestCredgateRefreshViaNodeRefused (§5.6, BREAK-IT
// credgate-refresh-via-node-remote): remote + node refuses to start, on the
// hub and on the core.
func TestCredgateRefreshViaNodeRefused(t *testing.T) {
	dir := t.TempDir()
	_, priv, _ := ed25519.GenerateKey(nil)
	seedFile := filepath.Join(dir, "seed")
	os.WriteFile(seedFile, []byte(base64.StdEncoding.EncodeToString(priv.Seed())), 0o600)
	t.Setenv("CCQUOTA_FLEET_CREDGATE_URL", "http://127.0.0.1:1")
	t.Setenv("CCQUOTA_FLEET_CREDGATE_KEY", "fgk_abcdefgh_"+strings.Repeat("A", 43))
	t.Setenv("CCQUOTA_FLEET_CREDGATE_SIGN_KEY_FILE", seedFile)
	t.Setenv("CCQUOTA_FLEET_OAUTH_REFRESH_VIA", "node")
	if _, err := credgateRemote(); err == nil || !strings.Contains(err.Error(), "§5.6") {
		t.Fatalf("hub, remote + node: %v", err)
	}
	if err := credgateServe([]string{"--db", filepath.Join(dir, "core.db")}); err == nil || !strings.Contains(err.Error(), "§5.6") {
		t.Fatalf("core + node: %v", err)
	}
	t.Setenv("CCQUOTA_FLEET_OAUTH_REFRESH_VIA", "direct")
	rem, err := credgateRemote()
	if err != nil || rem == nil {
		t.Fatalf("remote + direct: %v %v", rem, err)
	}
}

// TestCredgateServeLoopbackOnly: a bind past loopback needs TLS.
func TestCredgateServeLoopbackOnly(t *testing.T) {
	t.Setenv("CCQUOTA_FLEET_OAUTH_REFRESH_VIA", "")
	err := credgateServe([]string{"--addr", "0.0.0.0:0", "--db", filepath.Join(t.TempDir(), "core.db")})
	if err == nil || !strings.Contains(err.Error(), "not loopback") {
		t.Fatalf("a public bind without TLS: %v", err)
	}
}

// TestCredgateCallerFullRange: `caller add --full-range` writes the range
// every route but the narrow list needs (credgate.FullRangeSubjects), and
// refuses to be mixed with --subjects.
func TestCredgateCallerFullRange(t *testing.T) {
	db := filepath.Join(t.TempDir(), "core.db")
	if st, err := store.Open(db); err != nil {
		t.Fatal(err)
	} else if err := st.EnsureNodes(); err != nil {
		t.Fatal(err)
	} else {
		st.Close()
	}
	if err := credgateCaller([]string{"add", "--db", db, "--id", "hub", "--full-range", "--scopes", "pass:mint,lease"}); err != nil {
		t.Fatal(err)
	}
	if err := credgateCaller([]string{"add", "--db", db, "--id", "x", "--full-range", "--subjects", "p:*"}); err == nil {
		t.Fatal("--full-range with --subjects was taken")
	}
	st, err := openCredgateStore(db)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	c, err := st.CredgateCaller("hub")
	if err != nil || c == nil {
		t.Fatal(err)
	}
	if strings.Join(c.Subjects, ",") != strings.Join(credgate.FullRangeSubjects, ",") {
		t.Fatalf("subjects %v; want %v", c.Subjects, credgate.FullRangeSubjects)
	}
}

// TestCredgateSecondFullRange (§5.8, ⑤a): only the hub should be of the full
// range — `caller add --full-range` refuses a second one without
// --another-full-range (re-adding the same id is not a second), and `serve`'s
// start line warns while two are enabled; a disabled one does not count.
func TestCredgateSecondFullRange(t *testing.T) {
	db := filepath.Join(t.TempDir(), "core.db")
	if st, err := store.Open(db); err != nil {
		t.Fatal(err)
	} else if err := st.EnsureNodes(); err != nil {
		t.Fatal(err)
	} else {
		st.Close()
	}
	add := func(args ...string) error {
		return credgateCaller(append([]string{"add", "--db", db, "--scopes", "pass:mint"}, args...))
	}
	if err := add("--id", "hub", "--full-range"); err != nil {
		t.Fatal(err)
	}
	if err := add("--id", "hub", "--full-range", "--replace"); err != nil {
		t.Fatalf("the same caller again: %v", err)
	}
	if err := add("--id", "narrow", "--subjects", "p:gh:1"); err != nil {
		t.Fatalf("a narrow caller beside the hub: %v", err)
	}
	warn := func() string {
		st, err := openCredgateStore(db)
		if err != nil {
			t.Fatal(err)
		}
		defer st.Close()
		return credgateFullRangeWarning(st)
	}
	if w := warn(); w != "" {
		t.Fatalf("one full-range caller warned: %s", w)
	}
	err := add("--id", "hub2", "--full-range")
	if err == nil || !strings.Contains(err.Error(), "--another-full-range") || !strings.Contains(err.Error(), "hub") {
		t.Fatalf("a second full-range caller: %v", err)
	}
	if err := add("--id", "hub2", "--full-range", "--another-full-range"); err != nil {
		t.Fatalf("a second one, said out loud: %v", err)
	}
	if w := warn(); !strings.Contains(w, "WARNING") || !strings.Contains(w, "hub, hub2") && !strings.Contains(w, "hub2, hub") {
		t.Fatalf("two full-range callers: %q", w)
	}
	if err := credgateCaller([]string{"disable", "hub2", "--db", db}); err != nil {
		t.Fatal(err)
	}
	if w := warn(); w != "" {
		t.Fatalf("a disabled second one still warns: %s", w)
	}
}

// TestCredgateKeyNeedsBudget (⑤a): a pass:self caller's key is minted only
// with a ceiling on its record or --no-budget; --budgets is checked at
// `caller add`; --fallback is refused (a caller has no fallback of its own).
func TestCredgateKeyNeedsBudget(t *testing.T) {
	db := filepath.Join(t.TempDir(), "core.db")
	if st, err := store.Open(db); err != nil {
		t.Fatal(err)
	} else if err := st.EnsureNodes(); err != nil {
		t.Fatal(err)
	} else {
		st.Close()
	}
	add := func(args ...string) error { return credgateCaller(append([]string{"add", "--db", db}, args...)) }
	mint := func(args ...string) error { return credgateKey(append([]string{"mint", "--db", db}, args...)) }
	if err := add("--id", "svc1", "--scopes", "pass:self"); err == nil || !strings.Contains(err.Error(), "--no-budget") {
		t.Fatalf("a pass:self caller with no ceiling added: %v", err)
	}
	if err := add("--id", "svc1", "--scopes", "pass:self", "--no-budget"); err != nil {
		t.Fatal(err)
	}
	if err := mint("--caller", "svc1"); err == nil || !strings.Contains(err.Error(), "--no-budget") {
		t.Fatalf("a pass:self key with no ceiling: %v", err)
	}
	if err := mint("--caller", "svc1", "--no-budget"); err != nil {
		t.Fatalf("said --no-budget: %v", err)
	}
	for _, bad := range []string{"9y=1", "5h=0", "5h=-1", "5h", "5h=1,5h=2", "7d=abc"} {
		if err := add("--id", "svc2", "--scopes", "pass:self", "--budgets", bad); err == nil {
			t.Errorf("--budgets %s was taken", bad)
		}
	}
	if err := add("--id", "svc2", "--scopes", "pass:self", "--budgets", "5h=1000,7d=20000"); err != nil {
		t.Fatal(err)
	}
	if err := mint("--caller", "svc2"); err != nil {
		t.Fatalf("a pass:self key with a ceiling: %v", err)
	}
	st, err := openCredgateStore(db)
	if err != nil {
		t.Fatal(err)
	}
	c, err := st.CredgateCaller("svc2")
	st.Close()
	if err != nil || strings.Join(c.Budgets, ",") != "5h=1000,7d=20000" {
		t.Fatalf("the record: %+v %v", c, err)
	}
	if err := add("--id", "lend", "--scopes", "lease"); err != nil {
		t.Fatal(err)
	}
	if err := mint("--caller", "lend"); err != nil {
		t.Fatalf("a caller that mints no pass needs no ceiling: %v", err)
	}
	if err := add("--id", "svc3", "--scopes", "pass:self", "--fallback", `{"on":true}`); err == nil || !strings.Contains(err.Error(), "fallback") {
		t.Fatalf("--fallback: %v", err)
	}
}

// TestCredgateCallerReAdd (⑤a review, item 1): `caller add` on an existing id
// refuses unless --replace, and a --replace lists what it changes; a re-add
// cannot wipe a pass:self ceiling unnoticed — no --budgets is refused unless
// --no-budget is said, and making a keyed caller pass:self asks the same.
func TestCredgateCallerReAdd(t *testing.T) {
	db := filepath.Join(t.TempDir(), "core.db")
	if st, err := store.Open(db); err != nil {
		t.Fatal(err)
	} else if err := st.EnsureNodes(); err != nil {
		t.Fatal(err)
	} else {
		st.Close()
	}
	add := func(args ...string) error { return credgateCaller(append([]string{"add", "--db", db}, args...)) }
	read := func(id string) *corestore.Caller {
		st, err := openCredgateStore(db)
		if err != nil {
			t.Fatal(err)
		}
		defer st.Close()
		c, err := st.CredgateCaller(id)
		if err != nil {
			t.Fatal(err)
		}
		return c
	}
	if err := add("--id", "svc", "--scopes", "pass:self", "--tenants", "t1", "--budgets", "7d=1000"); err != nil {
		t.Fatal(err)
	}
	// only the tenants meant to change: refused, the ceiling kept
	err := add("--id", "svc", "--scopes", "pass:self", "--tenants", "t1,t2", "--budgets", "7d=1000")
	if err == nil || !strings.Contains(err.Error(), "--replace") {
		t.Fatalf("a re-add without --replace: %v", err)
	}
	if err := add("--id", "svc", "--scopes", "pass:self", "--tenants", "t1,t2", "--replace"); err == nil || !strings.Contains(err.Error(), "--no-budget") {
		t.Fatalf("a --replace dropping the ceiling: %v", err)
	}
	if c := read("svc"); strings.Join(c.Budgets, ",") != "7d=1000" || strings.Join(c.Tenants, ",") != "t1" {
		t.Fatalf("a refused re-add wrote: %+v", c)
	}
	// --replace, every field given: written, the changes listed
	got := captureStderr(t, func() {
		if err := add("--id", "svc", "--scopes", "pass:self", "--tenants", "t1,t2", "--budgets", "7d=1000", "--replace"); err != nil {
			t.Fatal(err)
		}
	})
	if !strings.Contains(got, `tenants: "t1" → "t1,t2"`) || strings.Contains(got, "budgets") {
		t.Fatalf("the changes listed: %q", got)
	}
	if c := read("svc"); strings.Join(c.Tenants, ",") != "t1,t2" || strings.Join(c.Budgets, ",") != "7d=1000" {
		t.Fatalf("the replaced record: %+v", c)
	}
	// a disabled caller is not re-enabled by a bare re-add
	if err := credgateCaller([]string{"disable", "svc", "--db", db}); err != nil {
		t.Fatal(err)
	}
	if err := add("--id", "svc", "--scopes", "pass:self", "--tenants", "t1,t2", "--budgets", "7d=1000"); err == nil {
		t.Fatal("a re-add re-enabled a disabled caller")
	}
	if c := read("svc"); c.Enabled {
		t.Fatal("the caller came back enabled")
	}
	// a keyed lease caller made pass:self: the ceiling is asked
	if err := add("--id", "lend", "--scopes", "lease"); err != nil {
		t.Fatal(err)
	}
	if err := credgateKey([]string{"mint", "--db", db, "--caller", "lend"}); err != nil {
		t.Fatal(err)
	}
	if err := add("--id", "lend", "--scopes", "lease,pass:self", "--replace"); err == nil || !strings.Contains(err.Error(), "--no-budget") {
		t.Fatalf("a keyed caller made pass:self with no ceiling: %v", err)
	}
	if err := add("--id", "lend", "--scopes", "lease,pass:self", "--replace", "--no-budget"); err != nil {
		t.Fatalf("said --no-budget: %v", err)
	}
}

// captureStderr is what f writes to os.Stderr.
func captureStderr(t *testing.T, f func()) string {
	t.Helper()
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	old := os.Stderr
	os.Stderr = w
	done := make(chan string)
	go func() { b, _ := io.ReadAll(r); done <- string(b) }()
	defer func() { os.Stderr = old }()
	f()
	w.Close()
	os.Stderr = old
	return <-done
}

// TestCredgateFullRangeBySubjects (⑤a review, item 2): the second-full-range
// check reads the subjects written — --subjects naming the four (or more) is
// the full range without --full-range — and `caller enable` of a disabled
// full-range caller asks the same.
func TestCredgateFullRangeBySubjects(t *testing.T) {
	db := filepath.Join(t.TempDir(), "core.db")
	if st, err := store.Open(db); err != nil {
		t.Fatal(err)
	} else if err := st.EnsureNodes(); err != nil {
		t.Fatal(err)
	} else {
		st.Close()
	}
	add := func(args ...string) error {
		return credgateCaller(append([]string{"add", "--db", db, "--scopes", "pass:mint"}, args...))
	}
	if err := add("--id", "hub", "--full-range"); err != nil {
		t.Fatal(err)
	}
	for _, subs := range []string{"p:*,svc:*,m:*,org:*", "org:*,m:*,svc:*,p:*,p:gh:1"} {
		if err := add("--id", "spelled", "--subjects", subs); err == nil || !strings.Contains(err.Error(), "--another-full-range") {
			t.Errorf("--subjects %s beside the hub: %v", subs, err)
		}
	}
	if err := add("--id", "three", "--subjects", "p:*,svc:*,m:*"); err != nil {
		t.Fatalf("three of the four is not the full range: %v", err)
	}
	if err := add("--id", "spelled", "--subjects", "p:*,svc:*,m:*,org:*", "--another-full-range"); err != nil {
		t.Fatal(err)
	}
	if err := credgateCaller([]string{"disable", "spelled", "--db", db}); err != nil {
		t.Fatal(err)
	}
	if err := credgateCaller([]string{"enable", "spelled", "--db", db}); err == nil || !strings.Contains(err.Error(), "--another-full-range") {
		t.Fatalf("enabling a second full-range caller: %v", err)
	}
	if err := credgateCaller([]string{"enable", "spelled", "--db", db, "--another-full-range"}); err != nil {
		t.Fatalf("enabling it, said out loud: %v", err)
	}
	// the hub itself, disabled and enabled again, is no second one
	if err := credgateCaller([]string{"disable", "spelled", "--db", db}); err != nil {
		t.Fatal(err)
	}
	if err := credgateCaller([]string{"disable", "hub", "--db", db}); err != nil {
		t.Fatal(err)
	}
	if err := credgateCaller([]string{"enable", "hub", "--db", db}); err != nil {
		t.Fatalf("the only full-range caller enabled again: %v", err)
	}
}

// TestCredgateCallerIDCharset (⑤a review, item 3): `caller add` refuses an
// id with '/', '*', white space or a control character.
func TestCredgateCallerIDCharset(t *testing.T) {
	db := filepath.Join(t.TempDir(), "core.db")
	if st, err := store.Open(db); err != nil {
		t.Fatal(err)
	} else if err := st.EnsureNodes(); err != nil {
		t.Fatal(err)
	} else {
		st.Close()
	}
	for _, id := range []string{"a/b", "svc*", "a b", "a\tb", "a\x01b"} {
		if err := credgateCaller([]string{"add", "--db", db, "--id", id, "--scopes", "lease"}); err == nil || !strings.Contains(err.Error(), "--id") {
			t.Errorf("caller add --id %q: %v", id, err)
		}
	}
	if err := credgateCaller([]string{"add", "--db", db, "--id", "lend-1.core_a", "--scopes", "lease"}); err != nil {
		t.Fatalf("an ordinary id: %v", err)
	}
}

// TestCredgateListenPlan (⑤b 第 6 条): loopback or a unix socket needs
// nothing; another address serves TLS itself, or says --behind-tls AND names
// the proxies in front, whose header every request must then carry —
// --behind-tls alone is refused.
func TestCredgateListenPlan(t *testing.T) {
	for _, c := range []struct {
		addr, cert, key string
		behind          bool
		trusted         string
		ok, forwarded   bool
		network         string
	}{
		{"127.0.0.1:8790", "", "", false, "", true, false, "tcp"},
		{"[::1]:8790", "", "", false, "", true, false, "tcp"},
		{"unix:/tmp/credgate.sock", "", "", false, "", true, false, "unix"},
		{"127.0.0.1:8790", "", "", true, "", true, false, "tcp"},
		{"127.0.0.1:8790", "", "", true, "127.0.0.1/32", true, true, "tcp"},
		{"0.0.0.0:8790", "", "", false, "", false, false, ""},
		{"0.0.0.0:8790", "", "", true, "", false, false, ""},
		{"0.0.0.0:8790", "", "", true, "10.0.0.0/8", true, true, "tcp"},
		{"0.0.0.0:8790", "c.pem", "k.pem", false, "", true, false, "tcp"},
		{"0.0.0.0:8790", "c.pem", "", false, "", false, false, ""},
		{"0.0.0.0:8790", "", "", true, "not-a-cidr", false, false, ""},
		{"unix:", "", "", false, "", false, false, ""},
	} {
		p, err := credgateListenPlan(c.addr, c.cert, c.key, c.behind, c.trusted)
		if (err == nil) != c.ok || (err == nil && (p.forwarded != c.forwarded || p.network != c.network)) {
			t.Errorf("%+v: %+v %v", c, p, err)
		}
	}
	t.Setenv("CCQUOTA_FLEET_OAUTH_REFRESH_VIA", "")
	err := credgateServe([]string{"--addr", "0.0.0.0:0", "--behind-tls", "--db", filepath.Join(t.TempDir(), "core.db")})
	if err == nil || !strings.Contains(err.Error(), "--trusted-proxy") {
		t.Fatalf("--behind-tls on a public bind with no proxies named: %v", err)
	}
}

// TestCredgateCallerOneField (⑤b 第 6 条): rotate changes the public key,
// enable / disable the switch, set one named field — each nothing else, and
// each prints the field before → after.
func TestCredgateCallerOneField(t *testing.T) {
	db := filepath.Join(t.TempDir(), "core.db")
	if st, err := store.Open(db); err != nil {
		t.Fatal(err)
	} else if err := st.EnsureNodes(); err != nil {
		t.Fatal(err)
	} else {
		st.Close()
	}
	read := func() corestore.Caller {
		st, err := openCredgateStore(db)
		if err != nil {
			t.Fatal(err)
		}
		defer st.Close()
		c, err := st.CredgateCaller("svc")
		if err != nil {
			t.Fatal(err)
		}
		c.UpdatedAt = c.CreatedAt
		return *c
	}
	pub1, _, _ := ed25519.GenerateKey(nil)
	pub2, _, _ := ed25519.GenerateKey(nil)
	k1, k2 := base64.StdEncoding.EncodeToString(pub1), base64.StdEncoding.EncodeToString(pub2)
	if err := credgateCaller([]string{"add", "--db", db, "--id", "svc", "--scopes", "pass:self,lease", "--subjects", "svc:svc",
		"--tenants", "t1", "--budgets", "7d=1000", "--public-key", k1}); err != nil {
		t.Fatal(err)
	}
	run := func(args ...string) (string, error) {
		var err error
		out := captureStdout(t, func() { err = credgateCaller(append(args[:1:1], append([]string{"svc", "--db", db}, args[1:]...)...)) })
		return out, err
	}
	for _, c := range []struct {
		args   []string
		change func(*corestore.Caller)
		print  string
	}{
		{[]string{"rotate", "--public-key", k2}, func(c *corestore.Caller) { c.PublicKey = k2 }, "public key: " + k1[:12] + "… → " + k2[:12] + "…"},
		{[]string{"disable"}, func(c *corestore.Caller) { c.Enabled = false }, "enabled: true → false"},
		{[]string{"enable"}, func(c *corestore.Caller) { c.Enabled = true }, "enabled: false → true"},
		{[]string{"set", "--tenants", "t1,t2"}, func(c *corestore.Caller) { c.Tenants = []string{"t1", "t2"} }, `tenants: "t1" → "t1,t2"`},
		{[]string{"set", "--budgets", "7d=2000"}, func(c *corestore.Caller) { c.Budgets = []string{"7d=2000"} }, `budgets: "7d=1000" → "7d=2000"`},
		{[]string{"set", "--name", "search"}, func(c *corestore.Caller) { c.Name = "search" }, `name: "" → "search"`},
	} {
		want := read()
		c.change(&want)
		out, err := run(c.args...)
		if err != nil {
			t.Fatalf("%v: %v", c.args, err)
		}
		got := read()
		if !reflect.DeepEqual(got, want) {
			t.Errorf("%v changed more than its field:\n  got  %+v\n  want %+v", c.args, got, want)
		}
		if !strings.Contains(out, "caller svc: "+c.print) {
			t.Errorf("%v printed %q; want %q", c.args, out, c.print)
		}
	}
	before := read()
	for _, bad := range [][]string{
		{"set", "--tenants", "a", "--sources", "b"}, // two fields
		{"set"},                     // none
		{"set", "--public-key", k1}, // the key is rotate's
		{"set", "--budgets", ""},    // a pass:self caller's ceiling dropped
		{"set", "--scopes", "nope"},
		{"rotate", "--public-key", "not-base64"},
	} {
		if _, err := run(bad...); err == nil {
			t.Errorf("%v: accepted", bad)
		}
	}
	if after := read(); !reflect.DeepEqual(after, before) {
		t.Fatalf("a refused change wrote:\n  before %+v\n  after  %+v", before, after)
	}
}
