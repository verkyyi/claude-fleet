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
                           --machines M[,M…] [--allow-partial-machine]
                           [--usage-since TIME] [--online-within DUR] [--map-endpoint SRC=DST …]
                           [--schedule-limits JSON|env:NAME] [--task-floor N] [--renumber-open]
                           [--lock-timeout DUR] [--yes]

  Brings what the source hub holds for the named people — task records, IDs, schedules
  (with their runs and manual starts), usage from --usage-since on — into the target hub,
  sets fleet.auto_assign.<person>=off there, removes the target's
  fleet.node_maintenance.<machine> for the machines named, and lists every other setting
  that differs. A row both hubs hold is the one changed last: a run again never takes the
  target back (what the target keeps is listed). Credentials are not moved (both hubs read one core; credgate migrate's rows).

  DB is a SQLite path, a postgres:// URL, or env:NAME (the URL read from $NAME). The source
  is opened read-only. Run it AFTER the machines joined the target: every live binding is
  mapped by (machine, login) onto the target's endpoint there, online and not retired; one
  that cannot be is a refusal, nothing written.

  A target task record that holds a number the source gave one of these people's records is
  another record: it is renumbered above both hubs' highest and listed (its execution
  records and previews follow); one still open (no outcome, not finished) is refused
  unless --renumber-open. The task counter is raised past the source's highest (and
  --task-floor).

  Live records (open task, open ID, schedule) of a person NOT named that are bound to a
  machine moved are listed and refused: name their people, or settle them on the source.

  The plan is made with nothing held; then the target's tables are locked one by one in a
  fixed order (waiting at most --lock-timeout for all of them together), what the plan read is read again — changed: nothing written, run again —
  and the writes go in one transaction, held for seconds (the output says how long).

  --principal P        a person moved: a hub user on the source (repeat, or a,b); a shared
                       owner ("operator") is refused
  --machines M         the machines that move with them (repeat, or a,b): only their
                       maintenance flags are cleared, only their endpoints mapped, and every
                       person with a login on them must be named
  --allow-partial-machine  move a machine that also carries a person not named
  --usage-since TIME   move usage_events / usage_hourly from this hour on
                       (2006-01-02 or RFC 3339; none = no usage)
  --online-within DUR  a target endpoint counts as online when it reported this recently
                       (15m; 0 = any endpoint not retired)
  --map-endpoint S=D   bind source endpoint S's rows to target endpoint D (repeat)
  --schedule-limits V  the target's CCQUOTA_FLEET_SCHEDULE_LIMITS (JSON, or env:NAME);
                       none = the defaults. Over a limit is a refusal.
  --task-floor N       raise the target's task counter to at least N
  --renumber-open      renumber an open target record too (see above)
  --lock-timeout DUR   the longest wait for ALL the target's table locks together (10s):
                       not had in time = the hub is busy, nothing written, run again later
  --yes                write (one transaction); without it, a dry run
  --timeout DUR        the whole run's deadline (30m)
`

func dbMovePrincipals(ctx context.Context, args []string, out io.Writer) error {
	fs := flag.NewFlagSet("db move-principals", flag.ContinueOnError)
	fs.Usage = func() { fmt.Fprint(fs.Output(), dbMovePrincipalsUsage) }
	from := fs.String("from", "", "the source hub's database")
	to := fs.String("to", "", "the target hub's database")
	var principals, maps, machines multiFlag
	fs.Var(&principals, "principal", "a person moved (repeat)")
	fs.Var(&machines, "machines", "the machines moved (repeat, or a,b)")
	partial := fs.Bool("allow-partial-machine", false, "move a machine that carries a person not named")
	lockTimeout := fs.Duration("lock-timeout", 10*time.Second, "the longest wait for all the target's table locks together")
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
		EndpointMap: map[string]string{}, AllowPartialMachine: *partial, LockTimeout: *lockTimeout}
	for _, m := range machines {
		for _, x := range strings.Split(m, ",") {
			if x = strings.TrimSpace(x); x != "" {
				o.Machines = append(o.Machines, x)
			}
		}
	}
	if len(o.Machines) == 0 {
		return errors.New("db move-principals: --machines is required (the machines that move with these people)")
	}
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
		return errors.New("db move-principals: --principal is required (a person: a hub user on the source)")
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
		return fmt.Errorf("db move-principals: the move IS COMMITTED (the data is written), but the check after it still finds %d write(s) — do not run it backwards; read the \"still:\" lines and the dry run again", rep.Residual)
	}
	return nil
}

type multiFlag []string

func (m *multiFlag) String() string     { return strings.Join(*m, ",") }
func (m *multiFlag) Set(v string) error { *m = append(*m, v); return nil }
