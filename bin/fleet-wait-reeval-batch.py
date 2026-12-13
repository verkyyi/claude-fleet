#!/usr/bin/env python3
"""fleet-wait-reeval-batch.py — the re-ask tick's probes for every asked window, in ONE process.

bin/fleet-wait-reeval.sh hands each idle window its pre-filter cannot prove quiet to
fleet_window_reeval (bin/fleet-lib.sh): fleet_window_wait's four probes, each a
fresh look — 45–55 processes a window (tmux reads, a python + ps for the agent's
pid, a python + awk per process-table question, a python for the job walk). With
FLEET_WAIT_REEVAL_BATCH=1 (or `report`) the tick starts THIS once per fleet and
asks it instead: one tmux read (every pane of the fleet, every option a probe
reads) and one process table answer the same four questions for every asked
window, by the functions the probes themselves end in:

  loop    fleet_loop_mark.status() — what `fleet_loop_mark.py window` prints
  bg      the adapter table's bg_probe; for `pid`: fleet_pending_tool's
          Processes.claude() (the walk fleet_pane_claude_pid runs, live), the quick
          check (a Bash-tool shell whose parent is that pid), then
          fleet_worker_life.child_busy — the function `fleet_worker_life.py busy`
          is; for `native`: child_busy directly — unless the window's launcher is
          provably gone (below), which is that function's error before any write
  tool    the reaper's line-for-line twin of fleet_window_tool_busy's awk
          (fleet-cleanup-idle.py Cleaner.tool_walk, imported — one copy)
  human   fleet_window_human's stamp arithmetic and its awk walk, ported line for
          line here (human_walk; bin/fleet-wait-reeval-batch-selftest.sh holds it
          to the function's own awk)

It only ASKS. The answer is one line a window — `same` (the window already says
what the probes would), `change` (+ the reasons: the tick then runs the unchanged
fleet_window_reeval with them, which re-reads the state and issues every write),
`reap` (a native agent reads busy: fleet_window_reeval, given the reasons, asks
its own reap proof — that reads a command's output — and decides), or `old` (the
tick asks the per-window probes as before). `old` is every case this process
cannot answer exactly: a row it cannot parse, a process table or module it cannot
read, a stamp bash would read as octal, any error no probe names.

An unreadable process snapshot is `old` too, after the probes' own settled read
(fleet_ps_settled in fleet-lib.sh: SETTLE_TRIES reads half a second apart — the
snapshot is unreadable for a moment of every refresh). What a window whose
snapshot stays unreadable keeps is fleet_window_wait's rule (the reasons it
shows), and only that function applies it.

A parked native (Codex) window need not be asked at all, and is not: with no
launcher the job look can only fail. child_busy(<window>, 0) starts with
Worker.inspect() → .fleet-transfer.py thread_source() → fleet-codex-session.py
identity(): no @cc_launcher_pid ⇒ saved_identity() is {} ⇒ ValueError; a launcher
pid that is not in the process table ⇒ os.kill(pid, 0) raises; whatever Worker()
itself raises first is an error too. Each is `fleet_worker_life.py busy` exit 2,
«not busy» to fleet_window_bg_busy, with no option written on the way. So
`@cc_agent` codex + (no launcher pid, or one the live table does not hold) is
answered «not busy» here with no process (native_gone; the selftest pins the four
functions' text and holds the answer to the real one).
fleet_window_bg_busy's acknowledged-park rule (@parked + @park_held, no wake or
start in flight, no agent under the pane ⇒ «not busy») belongs to its reap form
only. `bg` here asks without <reap>, and a native `bg` is handed to
fleet_window_reeval as `reap`, whose own reap call applies the rule — nothing to
mirror here.

Asked lazily, one window at a time, so child_busy's own @bg_stale stamp lands
where it did — right before that window's write, not before every window's:

  stdout   H|<pid>|<epoch>|<install dir name>|.      once
           V|<window>|<same|change|old>|<reasons or ->|<state now>|<reeval's line>|.
           ok                                        after the last window
  SIGUSR1  next window                SIGUSR2  this window again, off fresh reads

`once` prints every answer without waiting (the selftest's form). The reads are
taken again when older than a second (a slow native inventory, report mode's old
path between two answers), so no answer rests on a table older than that.
Exits when its parent goes, and after five minutes whatever happens.
"""
import contextlib
import io
import os
from pathlib import Path
import re
import select
import signal
import subprocess
import sys
import time

BIN = Path(__file__).absolute().parent
SESSION_FMT = '#{?#{session_group},#{session_group},#{session_name}}'
JOB_MARK = '/shell-snapshots/snapshot-'      # fleet_window_bg_busy's quick check
FRESH = 1.0                                  # seconds a read may serve answers
SETTLE_TRIES = 5                             # fleet_ps_settled's reads of an unreadable snapshot
if os.environ.get('_FLEET_PS_SETTLE_TRIES', '').isdigit():
    SETTLE_TRIES = max(1, int(os.environ['_FLEET_PS_SETTLE_TRIES']))
LIFETIME = 300

# One row a pane: what every probe, and child_busy's Worker, reads of it.
COLS = ('window_id', 'pane_id', 'pane_active', 'pane_pid', SESSION_FMT[2:-1], '@sidebar', '@dash',
        '==:#{@hub},1', '@issue', '@raw', 'window_name', '@norepo', '@cc_agent', '@worktree',
        'pane_current_path', '@cc_sid', '@sleep_evidence', '@claude_state_ts', '@claude_state',
        '@claude_wait', '@human_wait', '@loop', '@handoff_manifest', '@cc_launcher_pid')
# Worker.opt() reads these one at a time; each is a column above.
OPTS = ('@norepo', '@cc_agent', '@worktree', 'pane_current_path', '@cc_sid', '@sleep_evidence',
        '@claude_state_ts')
META_FMT = '#{==:#{@hub},1}|#{@issue}|#{@raw}|#{window_name}'
PANES_FMT = '#{pane_id} #{@sidebar} #{@dash}'


class Ask(Exception):
    """This process cannot answer exactly: the per-window probes are asked."""


def beside(name):
    """bin/<name>.py beside this script and no other (fleet-cleanup-idle.py's rule)."""
    import importlib
    mod = importlib.import_module(name)
    if not os.path.samefile(mod.__file__, BIN / (name + '.py')):
        raise ImportError(name + ' is not the one beside this script')
    return mod


_REAPER = []


def reaper():
    """fleet-cleanup-idle.py as a module of this process: its Cleaner.tool_walk is
    fleet_window_tool_busy's awk, held to it by fleet-cleanup-idle-here-selftest.sh."""
    if not _REAPER:
        import importlib.util
        spec = importlib.util.spec_from_file_location('fleet_cleanup_idle_wb', str(BIN / 'fleet-cleanup-idle.py'))
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        _REAPER.append(mod)
    return _REAPER[0]


def words(text):
    """awk's default fields: runs of blanks, tabs and newlines."""
    return [w for w in re.split(r'[ \t\n]+', text) if w]


def job_quick(table, pid):
    """fleet_window_bg_busy's quick check over `fleet_ps ppid=,command=`:
         $1 == p && index($0, "/shell-snapshots/snapshot-") { f = 1 } END { exit !f }"""
    for line in table.rstrip('\n').split('\n'):
        f = words(line)
        if f and f[0] == str(pid) and JOB_MARK in line:
            return True
    return False


def human_walk(table, root):
    """fleet_window_human's awk over `fleet_ps pid=,ppid=,command=`, line for line:
    a `--remote-debugging-pipe` process that names playwright and is no `--type=`
    helper, at or under the pane pid <root> (64 hops bound a cycle)."""
    par, cmd = {}, {}
    for line in table.rstrip('\n').split('\n'):
        f = words(line)
        pid = f[0] if f else ''
        par[pid] = f[1] if len(f) > 1 else ''
        cmd[pid] = ' '.join(f[2:])

    def under(p):
        n = 0
        while p != root and p in par and n < 64:
            n += 1
            p = par[p]
        return p == root

    for p, c in cmd.items():
        if '--type=' in c or '--remote-debugging-pipe' not in c:
            continue
        if 'playwright' not in c:
            continue
        if under(p):
            return True
    return False


def shell_int(text):
    """A stamp as bash's $(( )) reads it — or Ask: a leading zero is octal there,
    and nineteen digits overflow."""
    if not text.isdigit() or len(text) > 18 or (len(text) > 1 and text[0] == '0') or not text.isascii():
        raise Ask('stamp')
    return int(text)


class Reads:
    """One tmux read and one process table, for every window of the fleet."""

    def __init__(self, session):
        self.session = session
        self.read()

    def read(self):
        self.at = time.monotonic()
        self.windows, self.panes, self.ok = {}, {}, False
        self.procs = self.table = None
        self._table_read = self._procs_read = False
        nonce = os.urandom(8).hex()
        fmt = '\t'.join([nonce] + ['#{%s}' % c for c in COLS] + [nonce])
        try:
            raw = subprocess.run(['tmux', '-L', self.session, 'list-panes', '-s', '-t', self.session, '-F', fmt],
                                 capture_output=True, text=True, errors='replace', timeout=10, check=True,
                                 stdin=subprocess.DEVNULL).stdout
        except (OSError, subprocess.SubprocessError):
            return
        for line in raw.split('\n'):
            if not line:
                continue
            f = line.split('\t')
            if (len(f) != len(COLS) + 2 or f[0] != nonce or f[-1] != nonce
                    or not re.fullmatch(r'@[0-9]+', f[1]) or not re.fullmatch(r'%[0-9]+', f[2])):
                return                 # a value held a tab or a line break: nothing is answered here
            row = dict(zip(COLS, f[1:-1]))
            if row['pane_id'] in self.panes:
                return
            self.panes[row['pane_id']] = row
            self.windows.setdefault(row['window_id'], []).append(row)
        self.ok = True

    def live(self):
        """fleet_pane_claude_pid's table — one live `ps` a read of ours, for every
        agent walk (the function took one a window)."""
        if not self._procs_read:
            self._procs_read = True
            try:
                self.procs = beside('fleet_pending_tool').Processes.collect(live=True)
            except Exception:      # noqa: BLE001 — no table: the function's answer, not ours
                self.procs = None
        if self.procs is None:
            raise Ask('process table')
        return self.procs

    def fresh(self):
        if time.monotonic() - self.at > FRESH:
            self.read()

    def active(self, window):
        """The row `display-message -t <window>` reads: the window's active pane."""
        rows = self.windows.get(window) or []
        on = [r for r in rows if r['pane_active'] == '1']
        return on[0] if len(on) == 1 else None

    def ps(self):
        """fleet_ps pid=,ppid=,stat=,command= — the machine's shared snapshot, read
        once a read of ours; the two narrower tables the probes ask for are cut from it."""
        if not self._table_read:
            self._table_read = True
            # fleet_ps_settled's rule (fleet-lib.sh): the snapshot is unreadable for a
            # moment of every refresh — ask again, SETTLE_TRIES reads half a second apart
            for left in range(SETTLE_TRIES - 1, -1, -1):
                try:
                    self.table = beside('fleet_ps').rows('pid,ppid,stat,command')
                    break
                except Exception:      # noqa: BLE001 — unreadable: the function's answer, not ours
                    self.table = None
                    if left:
                        time.sleep(0.5)
        if self.table is None:
            raise Ask('process table')
        return self.table

    def ps_cut(self, keep):
        out = []
        for line in self.ps().rstrip('\n').split('\n'):
            f = line.split(' ', 3)
            if len(f) < 4:
                raise Ask('process row')
            out.append(' '.join(f[i] for i in keep))
        return '\n'.join(out) + '\n'

    def served(self, args):
        """A Worker's tmux READ, answered from this read — or None: run it."""
        if not self.ok:
            return None
        if len(args) == 5 and args[:3] == ('display-message', '-p', '-t'):
            target, fmt = args[3], args[4]
            row = self.panes.get(target) if target.startswith('%') else self.active(target)
            if row is None:
                return None
            if fmt == '#{window_id}|' + SESSION_FMT:
                return (row['window_id'] + '|' + row[SESSION_FMT[2:-1]]).strip()
            if fmt == META_FMT:
                return '|'.join(row[c] for c in ('==:#{@hub},1', '@issue', '@raw', 'window_name')).strip()
            if fmt[:2] == '#{' and fmt[-1:] == '}' and fmt[2:-1] in OPTS:
                return row[fmt[2:-1]].strip()
            return None
        if len(args) == 5 and args[0] == 'list-panes' and args[1] == '-t' and args[3:] == ('-F', PANES_FMT):
            rows = self.windows.get(args[2])
            if not rows:
                return None
            return '\n'.join('%s %s %s' % (r['pane_id'], r['@sidebar'], r['@dash']) for r in rows).strip()
        return None


class Batch:
    def __init__(self, session, tool_wait='1', human_wait='1', human_secs='1800'):
        self.session = session
        self.tool_wait, self.human_wait = tool_wait, human_wait
        self.human_secs = int(human_secs) if human_secs.isdigit() and human_secs.isascii() else 1800
        self.reads = Reads(session)
        self._life = None

    def life(self):
        """fleet_worker_life, its Worker's tmux reads served from our one read (the
        writes — @bg_stale — and everything else it runs are its own, unchanged)."""
        if self._life is None:
            mod = beside('fleet_worker_life')
            asked, batch = mod.Worker.tm, self

            def tm(worker, *args):
                got = batch.reads.served(tuple(str(a) for a in args)) if worker.session == batch.session else None
                return asked(worker, *args) if got is None else got
            mod.Worker.tm = tm
            self._life = mod
        return self._life

    def child_busy(self, window, pid):
        """`fleet_worker_life.py busy --session <s> [--pid <pid>] <window>`: its
        function, and its `except Exception` — exit 2, «not busy» to the caller."""
        life = self.life()
        said = io.StringIO()
        try:
            with contextlib.redirect_stdout(said), contextlib.redirect_stderr(said):
                return bool(life.child_busy(self.session, window, pid))
        except Exception:      # noqa: BLE001
            return False

    def probe(self, agent):
        table = beside('fleet_agent_adapter').ADAPTERS
        return table[agent if agent in table else 'claude']['bg_probe']

    def loop(self, row):
        """fleet_window_loop: nothing set ⇒ none, else fleet_loop_mark's status()."""
        if not (row['@loop'] + row['@handoff_manifest']):
            return False
        return beside('fleet_loop_mark').status(row['@loop'], row['@handoff_manifest'])[0] == 'active'

    def native_gone(self, row):
        """No launcher under this native window: child_busy can only raise (see the
        header) — True. False = not provable here, ask the function."""
        owner = row['@cc_launcher_pid']
        if row['@cc_agent'] != 'codex':
            return False
        if owner == '':
            return True
        if not (owner.isascii() and owner.isdigit()) or len(owner) > 9:
            return False
        return int(owner) not in self.reads.live().rows

    def bg(self, window, row):
        """fleet_window_bg_busy <session> <window> 1 — True · False."""
        if self.probe(row['@cc_agent']) == 'native':
            return not self.native_gone(row) and self.child_busy(window, 0)
        pending = beside('fleet_pending_tool')
        if not row['pane_pid']:
            return False
        procs = self.reads.live()
        try:
            pid = procs.claude(row['pane_pid'])
        except pending.ERRORS:
            return False               # the walk printed nothing: no agent, not busy
        if not pid:
            return False
        if not job_quick(self.reads.ps_cut((1, 3)), pid):
            return False
        return self.child_busy(window, pid)

    def tool(self, row):
        """fleet_window_tool_busy."""
        if self.tool_wait == '0':
            return False
        if not re.fullmatch(r'[0-9]+', row['pane_pid']):
            return False
        return reaper().Cleaner.tool_walk(self.reads.ps(), row['pane_pid'])

    def human(self, row, now):
        """fleet_window_human: `report` · `browser` · ''."""
        if self.human_wait == '0':
            return ''
        hw, st, ts, pp = row['@human_wait'], row['@claude_state'], row['@claude_state_ts'], row['pane_pid']
        if '|' in hw + ts:
            raise Ask('stamp')
        if hw == 'off':
            return ''
        if hw and re.fullmatch(r'[0-9]+', hw):
            return 'report' if now - shell_int(hw) < self.human_secs else ''
        if st not in ('done', 'looping'):
            ts = ''
        ts = shell_int(ts) if ts and re.fullmatch(r'[0-9]+', ts) else now
        if not now - ts < self.human_secs:
            return ''
        if not re.fullmatch(r'[0-9]+', pp):
            return ''
        return 'browser' if human_walk(self.reads.ps_cut((0, 1, 3)), pp) else ''

    def answer(self, window):
        """(kind, reasons, state now, fleet_window_reeval's line)."""
        try:
            return self._answer(window)
        except Ask:
            return 'old', '', '', ''
        except Exception:      # noqa: BLE001 — an error no probe names: theirs to answer
            return 'old', '', '', ''

    def _answer(self, window):
        self.reads.fresh()
        if not self.reads.ok:
            raise Ask('tmux')
        row = self.reads.active(window)
        if row is None:
            raise Ask('window')
        st, cw = row['@claude_state'], row['@claude_wait']
        if any(c in st + cw for c in '|\r'):
            raise Ask('state')
        now_s = st + (' (%s)' % cw if cw else '')
        if not (st == 'done' or (st == 'looping' and cw)):
            return 'same', '', now_s, ''           # fleet_window_reeval leaves it
        why = []
        if self.loop(row):
            why.append('loop')
        if self.bg(window, row):
            why.append('bg')
        if self.tool(row):
            why.append('tool')
        if self.human(row, int(time.time())):
            why.append('human')
        nw = ','.join(why)
        if 'bg' in why and self.probe(row['@cc_agent']) == 'native':
            return 'reap', nw, now_s, ''           # fleet_window_reeval's reap proof decides
        ns = 'looping' if nw else 'done'
        if ns == st and nw == cw:
            return 'same', nw, now_s, ''
        return 'change', nw, now_s, '%s -> %s%s' % (now_s, ns, ' (%s)' % nw if nw else '')


def line(window, got):
    kind, nw, now_s, said = got
    return 'V|%s|%s|%s|%s|%s|.\n' % (window, kind, nw or '-', now_s, said)


def main(argv):
    import argparse
    p = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    p.add_argument('mode', choices=('serve', 'once'))
    p.add_argument('--session', required=True)
    p.add_argument('--tool-wait', default='1')
    p.add_argument('--human-wait', default='1')
    p.add_argument('--human-secs', default='1800')
    cut = argv.index('--') if '--' in argv else len(argv)
    a = p.parse_args(argv[:cut])
    a.windows = argv[cut + 1:]
    if not re.fullmatch(r'[A-Za-z0-9_.-]+', a.session) or os.environ.get('TMUX'):
        return 2
    # The answers leave on a descriptor of our own: nothing a function here runs
    # or prints can land between two of them.
    out = os.fdopen(os.dup(1), 'w')
    null = os.open(os.devnull, os.O_WRONLY)
    os.dup2(null, 1)
    os.close(null)
    sys.stdout = open(os.devnull, 'w')
    parent = os.getppid()
    woke_r, woke_w = os.pipe()
    if a.mode == 'serve':
        os.set_blocking(woke_w, False)
        signal.signal(signal.SIGUSR1, lambda *_: None)
        signal.signal(signal.SIGUSR2, lambda *_: None)
        signal.set_wakeup_fd(woke_w)
    end = time.monotonic() + LIFETIME

    def wait():
        """The next signal's number; None = the parent went, or our time is up."""
        while time.monotonic() < end:
            if os.getppid() != parent:
                return None
            ready, _, _ = select.select([woke_r], [], [], 1.0)
            if ready:
                got = os.read(woke_r, 1)
                if got and got[0] in (signal.SIGUSR1, signal.SIGUSR2):
                    return got[0]
        return None

    release = os.path.basename(os.path.realpath(str(BIN.parent)))
    release = release if re.fullmatch(r'[A-Za-z0-9._-]{1,80}', release) else 'unknown'
    out.write('H|%d|%d|%s|.\n' % (os.getpid(), int(time.time()), release))
    out.flush()
    batch = Batch(a.session, a.tool_wait, a.human_wait, a.human_secs)
    for window in a.windows:
        if not re.fullmatch(r'@[0-9]+', window):
            return 2
        out.write(line(window, batch.answer(window)))
        out.flush()
        while a.mode == 'serve':
            got = wait()
            if got is None:
                return 1
            if got == signal.SIGUSR1:
                break
            batch.reads.read()
            out.write(line(window, batch.answer(window)))
            out.flush()
    out.write('ok\n')
    out.flush()
    return 0


if __name__ == '__main__':
    try:
        sys.exit(main(sys.argv[1:]))
    except BrokenPipeError:
        sys.exit(1)
