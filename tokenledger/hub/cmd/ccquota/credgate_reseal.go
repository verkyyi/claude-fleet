package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/api"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/hubseal"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// `ccquota credgate reseal-hub` — the hub's own sealed blobs (the chat
// mirror, LivePage keys, trials' kept conversations) from the vault key to
// the hub's own key, CCQUOTA_FLEET_HUB_SEAL_KEY, at the switch to a remote
// core; --back, the other way, before the hub goes back to embedded
// (CRED-GATEWAY.md §8 #8, §7 P2a). Run where the hub runs, on the hub's
// database, with both keys in the environment: the vault key as the hub
// reads it (CCQUOTA_FLEET_CRED_KMS_KEY_ID + the KMS identity, or
// CCQUOTA_FLEET_CRED_KEY[_FILE]) and the hub's own.

const credgateResealUsage = `ccquota credgate reseal-hub [--db PATH] [--back] [--dry-run | --hub-stopped [--hub-url URL] [--hub-unsure-ok]]
                          [--expect-target-fp FP] [--force] [--wait 30s]
ccquota credgate reseal-hub --fingerprint [--db PATH]

  The hub's own sealed blobs (chat mirror, LivePage keys, trial conversations):
  vault key → CCQUOTA_FLEET_HUB_SEAL_KEY (at the switch to a remote core), or with
  --back the other way (before going back to embedded). Needs both keys here.
  Idempotent: a blob that already opens under the target key is left; one that
  opens under neither is left and counted; an expired one is skipped.

  --db PATH      the hub's database (default $CCQUOTA_DB, else ~/.ccquota/ccquota.db;
                 CCQUOTA_DB_URL puts it on Postgres, as for the hub)
  --dry-run      open and count, write nothing
  --hub-stopped  required to write: every hub replica on that database is stopped (a
                 running embedded hub opens these blobs with the vault key, a running
                 remote one with its own — either reads the ones half-moved as broken)
  --hub-url URL  also refuse while URL/healthz answers 200 (a 404 / 421 is not a hub — an
                 ingress with nothing behind it; a 5xx or no answer at all cannot tell and
                 is refused unless --hub-unsure-ok); give an in-cluster address
  --expect-target-fp FP
                 refuse (exit 1, nothing written) unless the key the blobs move TO has
                 this fingerprint — the one --fingerprint prints where the hub will run
  --fingerprint  print the fingerprint of each key here (CCQUOTA_FLEET_HUB_SEAL_KEY, the
                 vault key — with KMS read off --db's wrapped data key) and exit; nothing
                 of a key is in it
  --force        go on when nothing moved and every row left opens under neither key
                 (a wrong key?)
  --wait D       how long to wait for KMS to unwrap the vault's data key (30s)

  Each run prints both keys' fingerprints. The database is opened with no schema pass.

  The vault key is read as the hub reads it, but nothing is installed or written: with
  KMS the database must already hold the wrapped data key, and no audit row is added.
  After a run that wrote, the tables are read again: nothing may be left to move.
`

func credgateReseal(args []string) error { return credgateResealTo(args, os.Stdout) }

func credgateResealTo(args []string, out io.Writer) error {
	fs := flag.NewFlagSet("credgate reseal-hub", flag.ContinueOnError)
	fs.Usage = func() { fmt.Fprint(fs.Output(), credgateResealUsage) }
	dbFlag := fs.String("db", "", "the hub's database")
	back := fs.Bool("back", false, "hub's own key → vault key (going back to embedded)")
	dry := fs.Bool("dry-run", false, "open and count, write nothing")
	stopped := fs.Bool("hub-stopped", false, "every hub replica on the database is stopped")
	hubURL := fs.String("hub-url", "", "refuse while this hub's /healthz answers 200")
	unsureOK := fs.Bool("hub-unsure-ok", false, "go on when the /healthz probe cannot tell (a 5xx or another status, or no answer)")
	expectFP := fs.String("expect-target-fp", "", "the target key's fingerprint; refuse on another")
	fpOnly := fs.Bool("fingerprint", false, "print each key's fingerprint and exit")
	force := fs.Bool("force", false, "go on when every row of a table opens under neither key")
	wait := fs.Duration("wait", 30*time.Second, "how long to wait for KMS")
	if err := fs.Parse(args); err != nil {
		return err
	}
	hs, ok, err := hubseal.Load(os.Getenv)
	if err != nil {
		return err
	}
	if *fpOnly {
		return resealFingerprints(out, hs, ok, *dbFlag, *wait)
	}
	if !ok {
		return fmt.Errorf("credgate reseal-hub: %s is not set — the hub's own key is one end of the move", hubseal.EnvKey)
	}
	path, err := resolveExistingDB(*dbFlag)
	if err != nil {
		return err
	}
	st, err := store.OpenExisting(path)
	if err != nil {
		return err
	}
	defer st.Close()
	vault, err := resealVault(st, *wait)
	if err != nil {
		return err
	}
	if hubseal.SameAs(hs, vault) {
		return fmt.Errorf("credgate reseal-hub: %s IS the vault key — give the hub a key of its own (openssl rand -base64 32)", hubseal.EnvKey)
	}
	if !*dry {
		if !*stopped {
			return errors.New("credgate reseal-hub: stop every hub replica on this database first, then add --hub-stopped (or --dry-run)")
		}
		if *hubURL != "" {
			if err := resealHubProbe(*hubURL, *unsureOK, out); err != nil {
				return err
			}
		}
	}
	var from, to hubseal.Sealer = vault, hs
	way := "vault key → " + hubseal.EnvKey
	targetFP := hubseal.Fingerprint(hs)
	if *back {
		from, to, way = hs, vault, hubseal.EnvKey+" → vault key"
		targetFP = vault.Fingerprint()
	}
	fmt.Fprintf(out, "credgate reseal-hub: keys — vault key fp %s · %s fp %s\n", vault.Fingerprint(), hubseal.EnvKey, hubseal.Fingerprint(hs))
	if *expectFP != "" && !strings.EqualFold(strings.TrimSpace(*expectFP), targetFP) {
		return fmt.Errorf("credgate reseal-hub: the target key's fingerprint is %s, not %s — the blobs would move to a key the hub will not have; nothing written",
			targetFP, strings.TrimSpace(*expectFP))
	}
	mode := "move"
	if *dry {
		mode = "dry run"
	}
	fmt.Fprintf(out, "credgate reseal-hub (%s): %s\n", mode, way)
	rep, err := api.ResealHub(st, from, to, *dry)
	printReseal(out, rep)
	if err != nil {
		return fmt.Errorf("credgate reseal-hub: %w — the rows counted above are done; run it again", err)
	}
	var wrong []string
	for _, t := range rep {
		if t.WrongKey() {
			wrong = append(wrong, t.Table)
		}
	}
	if len(wrong) > 0 && !*force {
		return fmt.Errorf("credgate reseal-hub: in %s nothing moved and every row left opens under neither key — is this the hub's database, and are these its keys? "+
			"(--force to go on, if those rows are known to open under neither)", strings.Join(wrong, ", "))
	}
	for _, t := range rep {
		if t.Changed > 0 {
			return errors.New("credgate reseal-hub: some blobs were written again meanwhile — is the hub really stopped? run it once more")
		}
	}
	if *dry {
		return nil
	}
	again, err := api.ResealHub(st, from, to, true)
	if err != nil {
		return fmt.Errorf("credgate reseal-hub: the read after: %w", err)
	}
	for _, t := range again {
		if t.Moved > 0 {
			printReseal(out, again)
			return errors.New("credgate reseal-hub: the read after the move still finds blobs to move — something wrote them meanwhile; is the hub really stopped?")
		}
	}
	fmt.Fprintln(out, "credgate reseal-hub: read again — nothing left to move")
	return nil
}

func printReseal(out io.Writer, rep []api.HubResealTable) {
	for _, t := range rep {
		fmt.Fprintf(out, "%-18s rows %d · moved %d · already %d · changed meanwhile %d · opens under neither %d\n",
			t.Table, t.Rows, t.Moved, t.Already, t.Changed, t.Unopened)
	}
}

// resealVault opens the vault's key as the hub reads it, without anything a
// hub's start would also do: no data key installed or re-wrapped, no audit
// row, no refresher. With KMS the database must hold the wrapped data key.
func resealVault(st *store.Store, wait time.Duration) (*credvault.Vault, error) {
	key, ok, err := credvault.LoadKey(os.Getenv)
	if err != nil {
		return nil, err
	}
	kmsKey := os.Getenv("CCQUOTA_FLEET_CRED_KMS_KEY_ID")
	switch {
	case kmsKey != "":
		if _, err := st.VaultKey(); err != nil {
			if errors.Is(err, store.ErrNoVaultKey) {
				return nil, errors.New("credgate reseal-hub: CCQUOTA_FLEET_CRED_KMS_KEY_ID is set but this database holds no wrapped data key — " +
					"is it the hub's database (going back: run `credgate migrate --back` first, it carries fleet_cred_key)?")
			}
			return nil, err
		}
		env, err := kmsEnvelope(kmsKey, st)
		if err != nil {
			return nil, err
		}
		env.KeyID, env.Legacy = "", nil // open what is there: never install, never re-wrap
		ctx, cancel := context.WithTimeout(context.Background(), wait)
		defer cancel()
		s, _, err := env.Open(ctx)
		if err != nil {
			return nil, fmt.Errorf("credgate reseal-hub: unwrap the vault's data key: %w", err)
		}
		return &credvault.Vault{Store: st, Sealer: s}, nil
	case ok:
		s, err := credvault.NewSealer(key)
		if err != nil {
			return nil, err
		}
		return &credvault.Vault{Store: st, Sealer: s}, nil
	}
	return nil, errors.New("credgate reseal-hub: no vault key here (CCQUOTA_FLEET_CRED_KMS_KEY_ID with CCQUOTA_FLEET_CRED_KMS_REGION or _ENDPOINT, " +
		"or CCQUOTA_FLEET_CRED_KEY[_FILE]) — the vault key is the other end of the move; give it to this one command")
}

// resealHubProbe asks url/healthz whether a hub still serves: a 200 is a
// hub (refused); a 404 or 421 is something in front of no hub (an ingress
// after the hub was scaled to 0); anything else — a 5xx (a hub starting or
// overloaded answers that too), no answer at all — cannot tell: refused
// unless unsureOK.
func resealHubProbe(url string, unsureOK bool, out io.Writer) error {
	c := &http.Client{Timeout: 3 * time.Second}
	resp, err := c.Get(strings.TrimRight(url, "/") + "/healthz")
	what := ""
	if err != nil {
		what = fmt.Sprintf("did not answer (%v)", err)
	} else {
		resp.Body.Close()
		switch resp.StatusCode {
		case http.StatusOK:
			return fmt.Errorf("credgate reseal-hub: a hub answers at %s (%s) — stop it first", url, resp.Status)
		case http.StatusNotFound, http.StatusMisdirectedRequest:
			fmt.Fprintf(out, "credgate reseal-hub: %s/healthz answered %s — no hub behind it, taken as stopped\n", url, resp.Status)
			return nil
		}
		what = "answered " + resp.Status
	}
	if unsureOK {
		fmt.Fprintf(out, "credgate reseal-hub: %s/healthz %s — --hub-unsure-ok: taken as stopped\n", url, what)
		return nil
	}
	return fmt.Errorf("credgate reseal-hub: %s/healthz %s — that does not say the hub is stopped (a hub starting or overloaded answers a 5xx too); "+
		"use an in-cluster address and check no hub pod is left, or add --hub-unsure-ok", url, what)
}

// resealFingerprints prints each key's fingerprint found here — to compare
// the place reseal-hub runs with the place the hub will run.
func resealFingerprints(out io.Writer, hs hubseal.Sealer, hsOK bool, dbFlag string, wait time.Duration) error {
	n := 0
	if hsOK {
		fmt.Fprintf(out, "%s fp %s\n", hubseal.EnvKey, hubseal.Fingerprint(hs))
		n++
	}
	if os.Getenv("CCQUOTA_FLEET_CRED_KMS_KEY_ID") != "" {
		path, err := resolveExistingDB(dbFlag)
		if err != nil {
			return err
		}
		st, err := store.OpenExisting(path)
		if err != nil {
			return err
		}
		defer st.Close()
		v, err := resealVault(st, wait)
		if err != nil {
			return err
		}
		fmt.Fprintf(out, "vault key (KMS data key) fp %s\n", v.Fingerprint())
		n++
	} else if key, ok, err := credvault.LoadKey(os.Getenv); err != nil {
		return err
	} else if ok {
		sl, err := credvault.NewSealer(key)
		if err != nil {
			return err
		}
		fmt.Fprintf(out, "vault key fp %s\n", sl.Fingerprint())
		n++
	}
	if n == 0 {
		return fmt.Errorf("credgate reseal-hub --fingerprint: no key here (%s, CCQUOTA_FLEET_CRED_KMS_KEY_ID or CCQUOTA_FLEET_CRED_KEY[_FILE])", hubseal.EnvKey)
	}
	return nil
}
