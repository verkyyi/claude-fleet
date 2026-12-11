package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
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

const credgateMigrateUsage = `ccquota credgate migrate --hub DB --core DB [--dry-run | --yes] [--prune [--force]] [--source-live] [--replace-core-key]
ccquota credgate migrate --back --hub DB --core DB [--yes --hub-stopped [--hub-url URL [--hub-probe-unsure-ok]] [--hub-sessions-ok]]
                         [--prune [--force]]

  Moves the credential gateway core's rows: hub → core, or with --back core → hub.
  DB is a SQLite path, a postgres:// URL, or env:NAME (the URL read from $NAME, kept
  off the command line). Each run is idempotent: a row the target already holds — or
  holds newer — is not written; the same age with different content is a conflict.
  Every write compares the target's row as it was read: a row the target wrote
  meanwhile is left and counted ("changed meanwhile"), and the run fails.

  --dry-run          read both sides, print each table's rows / inserts / updates /
                     conflicts; write nothing
  --prune            also delete the target's sources and revocations the source no
                     longer has (deleted / lifted since the last run)
  --force            let a prune delete more than a fifth of a table (at least 1, at most
                     50 rows), or anything while the source holds no source at all
  --source-live      the source is still serving (the first pass): rows it wrote after
                     the read are reported by the check, not failed on
  --sample N         keyed rows per table re-read one by one after the copy (20)
  --audit-since DUR  only fleet_cred_audit rows newer than DUR ago (default: all)
  --timeout DUR      the whole run's deadline (1h); a run cut short has committed
                     whole batches only — run it again
  --yes              write although the target already holds sources (hub → core: a
                     second pass into a core database that holds some — the core itself
                     takes no traffic while it runs; --back: always needed to write)
  --replace-core-key the core's database seals no source yet but holds a data key of its
                     own (it started under KMS on an empty database): replace it with the
                     hub's — only once the core runs on the hub's vault key (the same KMS
                     key and its decrypt permission, or the same CCQUOTA_FLEET_CRED_KEY);
                     restart the core after

  hub → core refuses a target that holds a hub's own rows (machines, people): --hub and
  --core swapped. A core that already holds sources is written only with --yes.

  --back writes into the hub's database, so it is a dry run unless --yes, and --yes
  needs --hub-stopped (every hub replica on that database is down — nothing else may
  write it). --hub-url URL probes URL/healthz: a 200 is a hub serving (refused); a 404 or
  421 is no hub (an ingress with nothing behind it); anything else — a 5xx (a hub starting
  or overloaded answers that too), no answer at all (DNS, TLS, timeout) — cannot tell and
  is refused unless --hub-probe-unsure-ok. On Postgres the hub's database is also asked
  who else is connected (pg_stat_activity): any session that is not a move's own — and
  any session of another role this role may not read (run it as the hub's own role, or
  one with pg_read_all_stats) — is refused unless --hub-sessions-ok; SQLite cannot see
  another process.
  --source-live does not go with --back --yes. The hub's database must exist and is
  opened with no schema pass: a column the core has and it lacks is refused (run the
  same ccquota version).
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
	yes := fs.Bool("yes", false, "write: the hub's database (--back), or a core that already holds sources")
	hubStopped := fs.Bool("hub-stopped", false, "--back: every hub replica on that database is stopped")
	hubURL := fs.String("hub-url", "", "--back: refuse while this hub's /healthz answers 200")
	probeOK := fs.Bool("hub-probe-unsure-ok", false, "--back: go on when the /healthz probe cannot tell (5xx, no answer)")
	sessionsOK := fs.Bool("hub-sessions-ok", false, "--back: go on although other (or unreadable) sessions are on the hub's Postgres database")
	replaceKey := fs.Bool("replace-core-key", false, "hub → core: replace the core's own data key that seals nothing yet")
	prune := fs.Bool("prune", false, "delete the target's sources and revocations the source no longer has")
	force := fs.Bool("force", false, "let a prune delete more than its limit")
	live := fs.Bool("source-live", false, "the source is still serving: report rows written after the read")
	sample := fs.Int("sample", 20, "keyed rows per table re-read after the copy")
	auditSince := fs.Duration("audit-since", 0, "only audit rows newer than this (0 = all)")
	timeout := fs.Duration("timeout", time.Hour, "the whole run's deadline")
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
	if *sample < 1 {
		return errors.New("credgate migrate: --sample must be at least 1")
	}
	if *timeout <= 0 {
		return errors.New("credgate migrate: --timeout must be positive")
	}
	from, to, way := hubDB, coreDB, "hub → core"
	toRole := store.MoveTarget
	if *back {
		from, to, way = coreDB, hubDB, "core → hub"
		toRole = store.MoveTargetExisting
		if !*yes && !*dry {
			fmt.Fprintln(out, "credgate migrate --back: a dry run — add --yes --hub-stopped to write the hub's database")
			*dry = true
		}
		if *yes && !*dry {
			if !*hubStopped {
				return errors.New("credgate migrate --back --yes: the hub's database must have no writer — stop every hub replica on it, then add --hub-stopped")
			}
			if *live {
				return errors.New("credgate migrate --back --yes: --source-live is for the first pass while the hub serves, not for writing the hub's database")
			}
			if *hubURL != "" {
				if err := hubProbe(*hubURL, *probeOK, out); err != nil {
					return err
				}
			}
		}
	} else if *hubStopped || *hubURL != "" || *probeOK || *sessionsOK {
		return errors.New("credgate migrate: --hub-stopped / --hub-url / --hub-probe-unsure-ok / --hub-sessions-ok are for --back (hub → core writes the core's database)")
	}
	if *back && *replaceKey {
		return errors.New("credgate migrate: --replace-core-key is for hub → core (the core's own data key)")
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	ctx, cancel := context.WithTimeout(ctx, *timeout)
	defer cancel()
	src, err := store.OpenMoveEnd(from, store.MoveSource)
	if err != nil {
		return fmt.Errorf("credgate migrate: open the source: %w", err)
	}
	defer src.Close()
	dst, err := store.OpenMoveEnd(to, toRole)
	if err != nil {
		return fmt.Errorf("credgate migrate: open the target: %w", err)
	}
	defer dst.Close()
	si, err := src.MoveIdentity(ctx)
	if err != nil {
		return fmt.Errorf("credgate migrate: name the source database: %w", err)
	}
	di, err := dst.MoveIdentity(ctx)
	if err != nil {
		return fmt.Errorf("credgate migrate: name the target database: %w", err)
	}
	if si == di {
		return errors.New("credgate migrate: --hub and --core are the same database — the core has a database of its own")
	}
	if *back && *yes && !*dry {
		ses, err := dst.MoveOtherSessions(ctx)
		if err != nil {
			return fmt.Errorf("credgate migrate --back: ask the hub's database who is connected: %w", err)
		}
		var msg []string
		if len(ses.Others) > 0 {
			msg = append(msg, fmt.Sprintf("the hub's database has %d other session(s):\n  %s", len(ses.Others), strings.Join(ses.Others, "\n  ")))
		}
		if len(ses.Hidden) > 0 {
			msg = append(msg, fmt.Sprintf("%d session(s) of another role whose details this role may not read — whether a hub is among them "+
				"cannot be told (run this as the hub's own database role, or one with pg_read_all_stats):\n  %s",
				len(ses.Hidden), strings.Join(ses.Hidden, "\n  ")))
		}
		if len(msg) > 0 {
			if !*sessionsOK {
				return fmt.Errorf("credgate migrate --back: %s\nstop them (a hub replica, a job) — or, if each is known not to write, add --hub-sessions-ok",
					strings.Join(msg, "\n"))
			}
			fmt.Fprintf(out, "credgate migrate --back: %s\n(--hub-sessions-ok: going on)\n", strings.Join(msg, "\n"))
		}
	}
	if !*back && !*dry && !*yes {
		n, err := dst.MoveTargetSources(ctx)
		if err != nil {
			return fmt.Errorf("credgate migrate: count the core's sources: %w", err)
		}
		if n > 0 {
			return fmt.Errorf("credgate migrate: the core's database already holds %d source(s) — check --hub and --core, look at --dry-run, then add --yes", n)
		}
	}
	o := store.CredMoveOptions{DryRun: *dry, Prune: *prune, Force: *force, ReplaceKey: *replaceKey, SourceLive: *live, Sample: *sample, Out: out}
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
		return fmt.Errorf("credgate migrate: %w (whole batches already written stay; run it again)", err)
	}
	fmt.Fprintf(out, "credgate migrate: %d table(s) in %s\n", len(rep.Tables), time.Since(t0).Round(time.Millisecond))
	if !rep.OK() {
		return fmt.Errorf("credgate migrate: %s — see the report (conflict / changed meanwhile / prune refused / DIFFER)", strings.Join(rep.Failed, ", "))
	}
	return nil
}

// hubProbe asks url/healthz whether a hub still serves the database the
// move would write. A 200 is a hub: refused. A 404 or 421 is something in
// front of no hub (an ingress after the hub was scaled to 0): stopped.
// Anything else — a 5xx (a hub starting or overloaded answers that too),
// another status, no answer at all — cannot tell: refused unless unsureOK.
func hubProbe(url string, unsureOK bool, out io.Writer) error {
	c := &http.Client{Timeout: 3 * time.Second}
	resp, err := c.Get(strings.TrimRight(url, "/") + "/healthz")
	what := ""
	if err != nil {
		what = fmt.Sprintf("did not answer (%v)", err)
	} else {
		resp.Body.Close()
		switch resp.StatusCode {
		case http.StatusOK:
			return fmt.Errorf("credgate migrate --back: a hub answers at %s (%s) — stop it first", url, resp.Status)
		case http.StatusNotFound, http.StatusMisdirectedRequest:
			fmt.Fprintf(out, "credgate migrate --back: %s/healthz answered %s — no hub behind it, taken as stopped\n", url, resp.Status)
			return nil
		}
		what = "answered " + resp.Status
	}
	if unsureOK {
		fmt.Fprintf(out, "credgate migrate --back: %s/healthz %s — --hub-probe-unsure-ok: taken as stopped\n", url, what)
		return nil
	}
	return fmt.Errorf("credgate migrate --back: %s/healthz %s — that does not say the hub is stopped (a hub starting or overloaded answers a 5xx too); "+
		"use an in-cluster address and check no hub pod is left, or add --hub-probe-unsure-ok", url, what)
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
