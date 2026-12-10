package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// `ccquota credgate migrate` — the core's rows between a hub's database and
// a core's (docs/dev/CRED-GATEWAY.md §7 P2a). Hub → core before the hub is switched to
// the remote core; --back, core → hub, before it is switched back.
//
// Exit 1 = a conflict, or the check after the copy found a difference; the
// per-table report is on stdout either way.

const credgateMigrateUsage = `ccquota credgate migrate --hub DB --core DB [--back] [--dry-run] [--prune] [--sample N] [--audit-since DUR]

  Moves the credential gateway core's rows: hub → core, or with --back core → hub.
  DB is a SQLite path, a postgres:// URL, or env:NAME (the URL read from $NAME, kept
  off the command line). Each run is idempotent: a row the target already holds — or
  holds newer — is not written; the same age with different content is a conflict.

  --dry-run          read both sides, print each table's rows / inserts / updates /
                     conflicts; write nothing
  --prune            also delete the target's sources and revocations the source no
                     longer has (deleted / lifted since the last run)
  --sample N         keyed rows per table re-read one by one after the copy (20)
  --audit-since DUR  only fleet_cred_audit rows newer than DUR ago (default: all)
`

func credgateMigrate(args []string) error {
	return credgateMigrateTo(args, os.Stdout)
}

func credgateMigrateTo(args []string, out io.Writer) error {
	fs := flag.NewFlagSet("credgate migrate", flag.ContinueOnError)
	fs.Usage = func() { fmt.Fprint(fs.Output(), credgateMigrateUsage) }
	hub := fs.String("hub", "", "the hub's database (path | postgres:// | env:NAME)")
	core := fs.String("core", "", "the core's database (path | postgres:// | env:NAME)")
	back := fs.Bool("back", false, "core → hub (going back to the embedded core)")
	dry := fs.Bool("dry-run", false, "say what would move; write nothing")
	prune := fs.Bool("prune", false, "delete the target's sources and revocations the source no longer has")
	sample := fs.Int("sample", 20, "keyed rows per table re-read after the copy")
	auditSince := fs.Duration("audit-since", 0, "only audit rows newer than this (0 = all)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if fs.NArg() > 0 {
		return fmt.Errorf("credgate migrate: unexpected %q", fs.Arg(0))
	}
	hubDB, err := moveEnd("--hub", *hub)
	if err != nil {
		return err
	}
	coreDB, err := moveEnd("--core", *core)
	if err != nil {
		return err
	}
	if hubDB == coreDB {
		return errors.New("credgate migrate: --hub and --core are the same database — the core has a database of its own")
	}
	from, to, way := hubDB, coreDB, "hub → core"
	if *back {
		from, to, way = coreDB, hubDB, "core → hub"
	}
	if *sample < 1 {
		return errors.New("credgate migrate: --sample must be at least 1")
	}
	src, err := store.OpenMoveEnd(from, true)
	if err != nil {
		return fmt.Errorf("credgate migrate: open the source: %w", err)
	}
	defer src.Close()
	dst, err := store.OpenMoveEnd(to, false)
	if err != nil {
		return fmt.Errorf("credgate migrate: open the target: %w", err)
	}
	defer dst.Close()
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	o := store.CredMoveOptions{DryRun: *dry, Prune: *prune, Sample: *sample, Out: out}
	if *auditSince > 0 {
		o.AuditSince = time.Now().Add(-*auditSince)
	}
	mode := "move"
	if *dry {
		mode = "dry run"
	}
	fmt.Fprintf(out, "credgate migrate (%s): %s · %s → %s\n", mode, way, moveEndName(from), moveEndName(to))
	t0 := time.Now()
	rep, err := store.CredMove(ctx, src, dst, o)
	if err != nil {
		return fmt.Errorf("credgate migrate: %w", err)
	}
	fmt.Fprintf(out, "credgate migrate: %d table(s) in %s\n", len(rep.Tables), time.Since(t0).Round(time.Millisecond))
	if !rep.OK() {
		return fmt.Errorf("credgate migrate: %s — see the report (conflict / DIFFER)", strings.Join(rep.Failed, ", "))
	}
	return nil
}

// moveEnd is a database the way a move names it: a path, a postgres://
// URL, or env:NAME.
func moveEnd(flagName, v string) (string, error) {
	v = strings.TrimSpace(v)
	if name, ok := strings.CutPrefix(v, "env:"); ok {
		v = strings.TrimSpace(os.Getenv(name))
		if v == "" {
			return "", fmt.Errorf("credgate migrate: %s env:%s — $%s is empty", flagName, name, name)
		}
	}
	if v == "" {
		return "", fmt.Errorf("credgate migrate: %s is required (a SQLite path, a postgres:// URL, or env:NAME)", flagName)
	}
	return v, nil
}

// moveEndName is a database for the report: a URL without its password.
func moveEndName(v string) string {
	if !strings.HasPrefix(v, "postgres://") && !strings.HasPrefix(v, "postgresql://") {
		return v
	}
	scheme, rest, _ := strings.Cut(v, "://")
	if at := strings.LastIndex(rest, "@"); at >= 0 {
		rest = rest[at+1:]
	}
	if q := strings.IndexByte(rest, '?'); q >= 0 {
		rest = rest[:q]
	}
	return scheme + "://…@" + rest
}
