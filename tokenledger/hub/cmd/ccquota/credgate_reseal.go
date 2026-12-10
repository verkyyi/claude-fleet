package main

import (
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/api"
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

const credgateResealUsage = `ccquota credgate reseal-hub [--db PATH] [--back] [--dry-run] [--wait 30s]

  The hub's own sealed blobs (chat mirror, LivePage keys, trial conversations):
  vault key → CCQUOTA_FLEET_HUB_SEAL_KEY (at the switch to a remote core), or with
  --back the other way (before going back to embedded). Needs both keys here.
  Idempotent: a blob that already opens under the target key is left; one that
  opens under neither is left and counted.

  --db PATH   the hub's database (default $CCQUOTA_DB, else ~/.ccquota/ccquota.db;
              CCQUOTA_DB_URL puts it on Postgres, as for the hub)
  --dry-run   open and count, write nothing
  --wait D    how long to wait for KMS to unlock the vault key (30s)
`

func credgateReseal(args []string) error { return credgateResealTo(args, os.Stdout) }

func credgateResealTo(args []string, out io.Writer) error {
	fs := flag.NewFlagSet("credgate reseal-hub", flag.ContinueOnError)
	fs.Usage = func() { fmt.Fprint(fs.Output(), credgateResealUsage) }
	dbFlag := fs.String("db", "", "the hub's database")
	back := fs.Bool("back", false, "hub's own key → vault key (going back to embedded)")
	dry := fs.Bool("dry-run", false, "open and count, write nothing")
	wait := fs.Duration("wait", 30*time.Second, "how long to wait for KMS to unlock the vault key")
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
	// The three tables are made where the hub makes them (EnsureNodes): a
	// hub's database has them; one that never served is just empty.
	if err := st.EnsureNodes(); err != nil {
		return err
	}
	vault, err := fleetVaultFor(true, st, false)
	if err != nil {
		return err
	}
	if vault == nil {
		return errors.New("credgate reseal-hub: no vault key here (CCQUOTA_FLEET_CRED_KMS_KEY_ID, or CCQUOTA_FLEET_CRED_KEY[_FILE]) — the vault key is the other end of the move; give it to this one command")
	}
	for end := time.Now().Add(*wait); vault.Locked() != nil && time.Now().Before(end); {
		time.Sleep(100 * time.Millisecond)
	}
	if l := vault.Locked(); l != nil {
		return fmt.Errorf("credgate reseal-hub: the vault key is still locked after %s: %s", *wait, l.Reason)
	}
	if hubseal.SameAs(hs, vault) {
		return fmt.Errorf("credgate reseal-hub: %s IS the vault key — give the hub a key of its own (openssl rand -base64 32)", hubseal.EnvKey)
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
	for _, t := range rep {
		fmt.Fprintf(out, "%-18s rows %d · moved %d · already %d · changed meanwhile %d · opens under neither %d\n",
			t.Table, t.Rows, t.Moved, t.Already, t.Changed, t.Unopened)
	}
	if err != nil {
		return fmt.Errorf("credgate reseal-hub: %w", err)
	}
	for _, t := range rep {
		if t.Changed > 0 {
			return errors.New("credgate reseal-hub: some blobs were written again meanwhile — run it once more (with the hub stopped)")
		}
	}
	return nil
}
