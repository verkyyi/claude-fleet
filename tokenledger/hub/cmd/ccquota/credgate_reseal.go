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

const credgateResealUsage = `ccquota credgate reseal-hub [--db PATH] [--back] [--dry-run | --hub-stopped [--hub-url URL]] [--force] [--wait 30s]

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
  --hub-url URL  also refuse while URL/healthz answers
  --force        go on when a table's every row opens under neither key (a wrong key?)
  --wait D       how long to wait for KMS to unwrap the vault's data key (30s)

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
	hubURL := fs.String("hub-url", "", "refuse while this hub's /healthz answers")
	force := fs.Bool("force", false, "go on when every row of a table opens under neither key")
	wait := fs.Duration("wait", 30*time.Second, "how long to wait for KMS")
	if err := fs.Parse(args); err != nil {
		return err
	}
	hs, ok, err := hubseal.Load(os.Getenv)
	if err != nil {
		return err
	}
	if !ok {
		return fmt.Errorf("credgate reseal-hub: %s is not set — the hub's own key is one end of the move", hubseal.EnvKey)
	}
	path, err := resolveExistingDB(*dbFlag)
	if err != nil {
		return err
	}
	st, err := store.Open(path)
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
			if err := resealHubAnswers(*hubURL); err != nil {
				return err
			}
		}
	}
	var from, to hubseal.Sealer = vault, hs
	way := "vault key → " + hubseal.EnvKey
	if *back {
		from, to, way = hs, vault, hubseal.EnvKey+" → vault key"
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
		return fmt.Errorf("credgate reseal-hub: no row of %s opens under either key — is this the hub's database, and are these its keys? (--force to go on)",
			strings.Join(wrong, ", "))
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

// resealHubAnswers refuses while a hub answers at url.
func resealHubAnswers(url string) error {
	c := &http.Client{Timeout: 3 * time.Second}
	resp, err := c.Get(strings.TrimRight(url, "/") + "/healthz")
	if err != nil {
		return nil
	}
	resp.Body.Close()
	return fmt.Errorf("credgate reseal-hub: a hub answers at %s (%s) — stop it first", url, resp.Status)
}
