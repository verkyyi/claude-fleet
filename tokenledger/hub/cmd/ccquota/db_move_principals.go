package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// `ccquota db move-principals` — named people, and the machines that are
// theirs, from one hub's database into another's (store.HubMove;
// docs/dev/CREDGATE-CUTOVER.md «把机器从一个 hub 搬到另一个 hub»). A dry run
// unless --yes; exit 1 on a refusal (nothing written) or a check that still
// finds something to do.

const dbMovePrincipalsUsage = `ccquota db move-principals --from DB --to DB --principal P [--principal P …]
                           [--usage-since TIME] [--online-within DUR] [--map-endpoint SRC=DST …]
                           [--schedule-limits JSON|env:NAME] [--task-floor N] [--renumber-open] [--yes]

  Brings what the source hub holds for the named people — task records, IDs, schedules
  (with their runs and manual starts), usage from --usage-since on — into the target hub,
  sets fleet.auto_assign.<person>=off there, removes the target's
  fleet.node_maintenance.<machine> for their machines, and lists every other setting that
  differs. Credentials are not moved (both hubs read one core; credgate migrate's rows).

  DB is a SQLite path, a postgres:// URL, or env:NAME (the URL read from $NAME). The source
  is opened read-only. Run it AFTER the machines joined the target: every live binding is
  mapped by (machine, login) onto the target's endpoint there, online and not retired; one
  that cannot be is a refusal, nothing written.

  A target task record that holds a number the source gave one of these people's records is
  another record: it is renumbered above both hubs' highest and listed; one still open
  (version 1, no outcome) is refused unless --renumber-open. The task counter is raised past
  the source's highest (and --task-floor).

  --principal P        an owner moved: gh:<id>, p:<uuid>, or "operator" (repeat, or a,b)
  --usage-since TIME   move usage_events / usage_hourly from this hour on
                       (2006-01-02 or RFC 3339; none = no usage)
  --online-within DUR  a target endpoint counts as online when it reported this recently
                       (15m; 0 = any endpoint not retired)
  --map-endpoint S=D   bind source endpoint S's rows to target endpoint D (repeat)
  --schedule-limits V  the target's CCQUOTA_FLEET_SCHEDULE_LIMITS (JSON, or env:NAME);
                       none = the defaults. Over a limit is a refusal.
  --task-floor N       raise the target's task counter to at least N
  --renumber-open      renumber an open target record too (see above)
  --yes                write (one transaction); without it, a dry run
  --timeout DUR        the whole run's deadline (30m)
`

func dbMovePrincipals(ctx context.Context, args []string, out io.Writer) error {
	fs := flag.NewFlagSet("db move-principals", flag.ContinueOnError)
	fs.Usage = func() { fmt.Fprint(fs.Output(), dbMovePrincipalsUsage) }
	from := fs.String("from", "", "the source hub's database")
	to := fs.String("to", "", "the target hub's database")
	var principals, maps multiFlag
	fs.Var(&principals, "principal", "an owner moved (repeat)")
	fs.Var(&maps, "map-endpoint", "SRC=DST (repeat)")
	since := fs.String("usage-since", "", "move usage from this hour on")
	online := fs.Duration("online-within", 15*time.Minute, "a target endpoint is online when it reported this recently")
	limits := fs.String("schedule-limits", "", "the target's schedule limits (JSON or env:NAME)")
	floor := fs.Int64("task-floor", 0, "raise the task counter to at least this")
	renumberOpen := fs.Bool("renumber-open", false, "renumber an open target record too")
	yes := fs.Bool("yes", false, "write")
	timeout := fs.Duration("timeout", 30*time.Minute, "the whole run's deadline")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if fs.NArg() > 0 {
		return fmt.Errorf("db move-principals: unexpected %q", fs.Arg(0))
	}
	f, err := moveEnd("--from", *from)
	if err != nil {
		return err
	}
	t, err := moveEnd("--to", *to)
	if err != nil {
		return err
	}
	o := store.HubMoveOptions{OnlineWithin: *online, TaskFloor: *floor, RenumberOpen: *renumberOpen, DryRun: !*yes, Out: out,
		EndpointMap: map[string]string{}}
	seen := map[string]bool{}
	for _, p := range principals {
		for _, x := range strings.Split(p, ",") {
			if x = strings.TrimSpace(x); x != "" && !seen[x] {
				seen[x] = true
				o.Principals = append(o.Principals, x)
			}
		}
	}
	if len(o.Principals) == 0 {
		return errors.New("db move-principals: --principal is required (gh:<id>, p:<uuid> or operator)")
	}
	for _, m := range maps {
		s, d, ok := strings.Cut(m, "=")
		if s, d = strings.TrimSpace(s), strings.TrimSpace(d); !ok || s == "" || d == "" {
			return fmt.Errorf("db move-principals: --map-endpoint %q is SRC=DST", m)
		}
		o.EndpointMap[s] = d
	}
	if *since != "" {
		for _, layout := range []string{time.RFC3339, "2006-01-02"} {
			if ts, err := time.Parse(layout, *since); err == nil {
				o.UsageSince = ts
				break
			}
		}
		if o.UsageSince.IsZero() {
			return fmt.Errorf("db move-principals: --usage-since %q is a date (2006-01-02) or RFC 3339", *since)
		}
	}
	if *limits != "" {
		raw := *limits
		if name, ok := strings.CutPrefix(raw, "env:"); ok {
			raw = os.Getenv(name)
			if strings.TrimSpace(raw) == "" {
				return fmt.Errorf("db move-principals: --schedule-limits env:%s — $%s is empty", name, name)
			}
		}
		if o.ScheduleLimits, err = store.ParseScheduleOverrides(raw); err != nil {
			return fmt.Errorf("db move-principals: --schedule-limits: %w", err)
		}
	}
	if *timeout <= 0 {
		return errors.New("db move-principals: --timeout must be positive")
	}
	ctx, cancel := context.WithTimeout(ctx, *timeout)
	defer cancel()
	src, err := store.OpenMoveEnd(f, store.MoveSource)
	if err != nil {
		return fmt.Errorf("db move-principals: open the source: %w", err)
	}
	defer src.Close()
	dst, err := store.OpenMoveEnd(t, store.MoveTargetExisting)
	if err != nil {
		return fmt.Errorf("db move-principals: open the target: %w", err)
	}
	defer dst.Close()
	si, err := src.MoveIdentity(ctx)
	if err != nil {
		return err
	}
	di, err := dst.MoveIdentity(ctx)
	if err != nil {
		return err
	}
	if si == di {
		return errors.New("db move-principals: --from and --to are the same database")
	}
	mode := "move"
	if o.DryRun {
		mode = "dry run — add --yes to write"
	}
	fmt.Fprintf(out, "db move-principals (%s): %s → %s · %s\n", mode, moveEndName(f), moveEndName(t), strings.Join(o.Principals, ", "))
	rep, err := store.HubMove(ctx, src, dst, o)
	if err != nil {
		return fmt.Errorf("db move-principals: %w", err)
	}
	if !rep.OK() {
		return fmt.Errorf("db move-principals: refused (%d) — nothing written", len(rep.Refusals))
	}
	if rep.Checked && rep.Residual > 0 {
		return fmt.Errorf("db move-principals: the check after the move still finds %d write(s)", rep.Residual)
	}
	return nil
}

type multiFlag []string

func (m *multiFlag) String() string     { return strings.Join(*m, ",") }
func (m *multiFlag) Set(v string) error { *m = append(*m, v); return nil }
