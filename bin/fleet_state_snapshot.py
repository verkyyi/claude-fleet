#!/usr/bin/env python3
"""The per-login state service: a fleet's window table as a snapshot FILE.

SHADOW MODE (step 1): the service writes, a comparator checks, and NOTHING reads
the snapshot for a decision. docs/dev/STATE.md «The state service» is the spec.

It lives inside the resident spinner (bin/tmux-spinner.py) and rides the tmux
control transport that process already holds (fleet-render-watch.py Control) —
no daemon, no socket, no process of its own:

  * a second subscription on that transport (`refresh-client -B fleet-snap:@*:…`)
    names every field a reader will want; tmux checks it about once a second and
    pushes a window's line when any of them changed. A push, and every other
    notification (%window-add, %unlinked-window-close, %window-renamed,
    %session-renamed …), is only a SIGNAL: the table itself is always one
    `list-windows` over the same transport, so the snapshot holds exactly what a
    direct read prints, on every tmux the repo supports (3.2 … 3.7).
  * the table is written to $FLEET_CONF_DIR/state/<fleet>/snapshot — 0600,
    temp + rename in the same directory, at most one write per WRITE_GAP, and a
    heartbeat rewrite every HEARTBEAT seconds with nothing changed.
  * the service only READS tmux. A failure makes readers slower (they find the
    snapshot stale and read tmux themselves), never wrong.
  * ONE writer a fleet: a Fleet exists only while it holds state/<fleet>/writer.lock
    (flock, for the process's life). A second spinner of the same login — an
    orphan beside its successor — is refused before it touches a file, stands
    by, and takes over when the writer is gone.

The comparator is shadow mode's point: every COMPARE seconds one more read over
the transport (no process), every FULL seconds one `tmux list-windows` of its
own (one process, a second road), each compared with the table as it stood. A
difference is given SETTLE seconds — tmux pushes within one — and judged again:
still different and the snapshot never moved = a mismatch, logged by field NAME
only (no value, no window name), counted, and repaired by that read.

Readers (unused for decisions in this step): load() here, and
fleet_state_snapshot_load in bin/fleet-state-snapshot.sh (bash 3.2, builtins).
"""
import fcntl
import os
from pathlib import Path
import re
import signal
import subprocess
import time

SCHEMA = 1
MAGIC = 'fleet-state'
SUB = 'fleet-snap'
HEARTBEAT = 5       # a live snapshot is rewritten at least this often
STALE = 15          # a reader's bound: a heartbeat older than this is stale
HELD_RETRY = 5      # a fleet another process writes is asked for again this often
WRITE_GAP = .25     # at most one snapshot write per this many seconds
READ_GAP = .25      # at most one signal-driven read per this many seconds
SETTLE = 2.0        # tmux checks subscriptions once a second: a change in flight has landed by then
EXEC_SECS = 5       # the full read's own tmux is killed after this
LOG_MAX = 512 * 1024
SEP = '\x1f'        # between a row's fields in the file (never IFS whitespace: empty fields survive bash `read`)

# The union of what the five readers ask tmux for (docs/dev/STATE.md lists who
# reads what). Order is the file's column order: append only, and bump SCHEMA on
# any other change. SLOW fields are NOT in the subscription — tmux would have to
# ask the OS for each of them every second — so they are only as fresh as the
# last read (header `read`), never fresher than FULL seconds.
STRUCT = ('window_id', 'window_index', 'window_name', 'session_name', 'window_created', 'pane_id', 'pane_pid')
SLOW = ('pane_current_path',)
OPTIONS = (
    '@claude_state', '@claude_state_ts', '@claude_needs', '@claude_needs_detail', '@claude_wait', '@claude_mem_warn',
    '@human_wait', '@cc_agent', '@cc_launcher_pid', '@cc_session_id', '@codex_session_id', '@codex_identity',
    '@cc_model', '@model', '@effort', '@issue', '@raw', '@origin', '@origin_wid', '@worktree', '@wid', '@expand',
    '@pin', '@degenerate_ts', '@mem_killed', '@ctx_warn', '@ctx_pct', '@ctx_left', '@ctx_est', '@ctx_band', '@ctx_ts',
    '@reap_due', '@reap_seen', '@reap_state_ts', '@reap_policy', '@reap_key', '@reap_why', '@reap_skip',
    '@reap_origin', '@repo', '@norepo', '@repo_fold', '@loop', '@handoff_manifest', '@title_info', '@born',
    '@agent_cfg', '@agent_ver', '@agent_status', '@task', '@task_line', '@task_flow', '@task_execution', '@epic',
    '@backfill', '@name_manual', '@fleet_id', '@fleet_role', '@turn_activity_at', '@test_identity', '@solo_shell',
    '@session_source', '@session_origin', '@from_fid', '@mod_accept', '@parked', '@park_held', '@park_wrap_ver',
    '@park_since', '@park_saved_mb', '@park_why', '@park_start', '@park_refusal', '@escalated', '@model_migrating',
    '@migrated_banner')
FIELDS = STRUCT + SLOW + OPTIONS
FAST = tuple(name for name in FIELDS if name not in SLOW)
WID = FIELDS.index('window_id')
_SLOW_AT = frozenset(FIELDS.index(name) for name in SLOW)


def monotonic():
    return time.clock_gettime(time.CLOCK_MONOTONIC)


def seconds(key, default):
    value = os.environ.get(key, '')
    return int(value) if value.isascii() and value.isdigit() else default


def enabled():
    return os.environ.get('FLEET_STATE_SNAPSHOT', '1') != '0'


def state_dir(conf, fleet):
    return Path(conf) / 'state' / fleet


def row_format(nonce):
    """One window a row: <nonce>B f0 TAB<nonce> f1 … TAB<nonce>E. A value may hold
    a TAB or a newline; it cannot hold the nonce, so a row is whole or refused."""
    return nonce + 'B' + ('\t' + nonce).join('#{' + name + '}' for name in FIELDS) + '\t' + nonce + 'E'


def sub_format(nonce):
    return 'S' + nonce + '|' + '|'.join('#{' + name + '}' for name in FAST) + '|E' + nonce


def parse(text, nonce):
    """list-windows output → [tuple(fields)], or ValueError: a read is all or nothing."""
    head, sep, tail = nonce + 'B', '\t' + nonce, '\t' + nonce + 'E'
    rows, seen, current = [], set(), None
    for line in text.split('\n'):
        if current is None:
            if not line.startswith(head):
                if line == '':
                    continue
                raise ValueError('a line that is no row')
            current = line[len(head):]
        else:
            current += '\n' + line
        if current.endswith(tail):
            fields = tuple(current[:-len(tail)].split(sep))
            if len(fields) != len(FIELDS) or not re.fullmatch(r'@[0-9]+', fields[WID]) or fields[WID] in seen:
                raise ValueError('a row that is not one window')
            seen.add(fields[WID])
            rows.append(fields)
            current = None
    if current is not None or not rows:
        raise ValueError('an unfinished or empty read')  # a live session has a window
    return rows


def differences(table, direct):
    """[(window id, field index | None)] where the snapshot and a direct read
    disagree; None = the window is on one side only."""
    mine, theirs = {row[WID]: row for row in table}, {row[WID]: row for row in direct}
    cells = [(wid, None) for wid in sorted(set(mine) ^ set(theirs))]
    for wid in sorted(set(mine) & set(theirs)):
        cells += [(wid, at) for at in range(len(FIELDS)) if mine[wid][at] != theirs[wid][at]]
    return cells


def cell(rows, wid, at):
    for row in rows:
        if row[WID] == wid:
            return True if at is None else row[at]
    return None


def escape(value):
    return (value.replace('\\', '\\\\').replace('\n', '\\n').replace('\r', '\\r').replace(SEP, '\\_'))


def unescape(value):
    if '\\' not in value:
        return value
    return re.sub(r'\\(.)', lambda m: {'n': '\n', 'r': '\r', '_': SEP}.get(m.group(1), m.group(1)), value)


def release_id():
    name = os.path.basename(os.path.realpath(Path(__file__).absolute().parent.parent))
    return re.sub(r'[^A-Za-z0-9._-]', '_', name)[:64] or '-'


def atomic(path, text):
    """temp + rename in the same directory; 0600 from the first byte."""
    tmp = path.with_name('%s.%s.tmp' % (path.name, os.getpid()))
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        os.write(fd, text.encode('utf-8', 'replace'))
    finally:
        os.close(fd)
    os.replace(tmp, path)


def load(conf, fleet, now=None, max_age=STALE):
    """(rows, None) or (None, reason). rows: one {field: value} a window.

    The READER's rule, the same as fleet_state_snapshot_load's: anything short
    of a whole, live, fresh snapshot of this fleet is «stale» with its reason —
    missing (no service ever wrote one: a login with no session), down (the
    service said its transport is gone), old (heartbeat past the bound), torn,
    schema, fleet, writer (its process is gone). Stale means «read tmux
    yourself», never «this fleet has no windows».
    """
    try:
        lines = (state_dir(conf, fleet) / 'snapshot').read_text(encoding='utf-8', errors='replace').split('\n')
    except FileNotFoundError:
        return None, 'missing'
    except OSError:
        return None, 'unreadable'
    head, at = {}, 0
    for at, line in enumerate(lines):
        if line == 'rows':
            break
        key, _, value = line.partition(' ')
        head[key] = value
    else:
        return None, 'torn'
    if head.get(MAGIC) != str(SCHEMA):
        return None, 'schema'
    if head.get('fleet') != fleet:
        return None, 'fleet'
    names = head.get('fields', '').split(' ')
    body = lines[at + 1:]
    if len(body) < 2 or body[-1] != '' or body[-2] != 'end ' + head.get('seq', '?'):
        return None, 'torn'
    if head.get('status') != 'live':
        return None, 'down'
    try:
        beat, count, writer = int(head['heartbeat']), int(head['windows']), int(head['writer'])
    except (KeyError, ValueError):
        return None, 'torn'
    now = time.time() if now is None else now
    if not -5 <= now - beat <= max_age:
        return None, 'old'
    try:
        os.kill(writer, 0)
    except ProcessLookupError:
        return None, 'writer'
    except OSError:
        pass
    rows = []
    for line in body[:-2]:
        values = line.split(SEP)
        if len(values) != len(names):
            return None, 'torn'
        rows.append(dict(zip(names, map(unescape, values))))
    if len(rows) != count or not rows:
        return None, 'torn'
    return rows, None


class Held(Exception):
    """Another process is this fleet's writer (it holds state/<fleet>/writer.lock)."""


class Transport(Exception):
    """The control transport failed under a command of ours (a file error is not this)."""


def ask(control, *args):
    try:
        return control.command(*args)
    except OSError as exc:  # closed, or its 2 s reply clock ran out
        raise Transport(str(exc)) from exc


class Fleet:
    """One fleet's table, its file and its comparison book."""
    def __init__(self, conf, name, now):
        self.name = name
        self.dir = state_dir(conf, name)
        self.dir.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.dir.mkdir(mode=0o700, exist_ok=True)
        # ONE writer a fleet: everything below — the temp files, the counters, the
        # snapshot — is written only by the process holding this lock, for as
        # long as it lives (the kernel lets go when it dies, however it dies).
        # A second spinner of the same login (an orphan beside its successor, two
        # started by hand) gets Held before it touches a file.
        self.lock = os.open(self.dir / 'writer.lock', os.O_RDWR | os.O_CREAT, 0o600)
        try:
            fcntl.flock(self.lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError as exc:
            os.close(self.lock)
            self.lock = None
            raise Held(str(exc)) from exc
        for old in self.dir.glob('*.tmp'):   # a write cut short by a kill
            old.unlink(missing_ok=True)
        self.nonce = os.urandom(4).hex()
        self.table = None
        self.body = None
        self.seq = 0
        try:  # the sequence never runs backwards across a restart
            for line in (self.dir / 'snapshot').read_text(errors='replace').split('\n', 12)[:12]:
                if line.startswith('seq ') and line[4:].isdigit():
                    self.seq = int(line[4:])
        except OSError:
            pass
        self.changed_at = self.read_at = self.full_at = 0
        self.last_write = 0
        self.write_due = False
        self.next_read = 0
        self.next_compare = now + seconds('FLEET_STATE_COMPARE_SECS', 60)
        self.next_full = now + seconds('FLEET_STATE_FULL_SECS', 300)
        self.settle = None
        self.child = None
        self.failures = 0
        self.backoff = 0
        self.resubscribe = False
        self.down = None
        self.book = dict(comparisons=0, ok=0, settled=0, mismatches=0, slow_diffs=0, read_failures=0, starts=0,
                         connects=0, rollovers=0, first_compare=0, last_compare=0, last_mismatch=0, last_full=0,
                         tick_max_ms=0, release='-', hours=','.join(['0'] * 24))
        try:
            for line in (self.dir / 'counters').read_text().splitlines():
                key, _, value = line.partition(' ')
                if key in self.book:
                    self.book[key] = value if key in ('release', 'hours') else int(value)
        except (OSError, ValueError):
            pass
        self.book['starts'] += 1   # one per service process: a restart of the spinner
        release = release_id()
        if self.book['release'] not in ('-', release):
            self.book['rollovers'] += 1
        self.book['release'] = release
        self.save_book()

    def save_book(self):
        if self.lock is None:
            return   # not (or no longer) this fleet's writer
        atomic(self.dir / 'counters', 'schema %s\n' % SCHEMA + ''.join('%s %s\n' % kv for kv in sorted(self.book.items())))

    def record(self, kind, result, fields, slow, wall):
        """One comparison: a line (names and counts only) and the counters."""
        if self.lock is None:
            return
        book = self.book
        if result in ('ok', 'settled', 'mismatch'):
            book['comparisons'] += 1
            book[dict(ok='ok', settled='settled', mismatch='mismatches')[result]] += 1
            book['first_compare'] = book['first_compare'] or int(wall)
            book['last_compare'] = int(wall)
            hours = book['hours'].split(',')
            if len(hours) == 24:
                hour = time.localtime(wall).tm_hour
                hours[hour] = str(int(hours[hour]) + 1) if hours[hour].isdigit() else '1'
                book['hours'] = ','.join(hours)
            if result == 'mismatch':
                book['last_mismatch'] = int(wall)
        else:
            book['read_failures'] += 1
        book['slow_diffs'] += slow
        if kind == 'exec' and result != 'readfail':
            book['last_full'] = int(wall)
        self.save_book()
        log = self.dir / 'compare.log'
        try:
            if log.stat().st_size > LOG_MAX:
                os.replace(log, log.with_name('compare.log.1'))
        except OSError:
            pass
        fd = os.open(log, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
        try:
            os.write(fd, ('%s kind=%s result=%s windows=%s fields=%s slow=%s seq=%s age=%s\n' % (
                time.strftime('%Y-%m-%dT%H:%M:%S%z', time.localtime(wall)), kind, result,
                len(self.table or ()), ','.join(fields) or '-', slow, self.seq,
                int(wall - self.changed_at) if self.changed_at else '-')).encode())
        finally:
            os.close(fd)

    def adopt(self, rows, wall):
        if rows != self.table:
            self.table, self.body = rows, None
            self.seq += 1
            self.changed_at = wall
            self.write_due = True
        self.read_at = wall
        self.down = None

    def write(self, wall, now, reason=None):
        """The snapshot, or (reason) its tombstone: never a table for a server
        this service can no longer see."""
        if self.lock is None:
            return
        head = ['%s %s' % (MAGIC, SCHEMA), 'fleet ' + self.name, 'status ' + ('down' if reason else 'live'),
                'reason ' + (reason or '-'), 'writer %s' % os.getpid(), 'release ' + self.book['release'],
                'seq %s' % self.seq, 'heartbeat %s' % int(wall), 'changed %s' % int(self.changed_at),
                'read %s' % int(self.read_at), 'full %s' % int(self.full_at),
                'fresh fast=heartbeat slow=read', 'slow ' + ' '.join(SLOW),
                'windows %s' % (0 if reason else len(self.table)), 'fields ' + ' '.join(FIELDS), 'rows']
        if reason:
            body = ''
        else:
            if self.body is None:
                self.body = ''.join(SEP.join(map(escape, row)) + '\n' for row in self.table)
            body = self.body
        atomic(self.dir / 'snapshot', '\n'.join(head) + '\n' + body + 'end %s\n' % self.seq)
        self.last_write, self.write_due = now, False

    def mark_down(self, reason):
        if self.down != reason:
            self.down = reason
            self.table = self.settle = None
            try:
                self.write(time.time(), monotonic(), reason)
            except OSError:
                pass

    def release(self):
        """Stop being the writer (the last thing this object does)."""
        lock, self.lock = self.lock, None
        if lock is not None:
            try:
                os.close(lock)
            except OSError:
                pass

    def stop_child(self):
        child, self.child = self.child, None
        if child:
            proc = child['proc']
            if proc.poll() is None:
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except (ProcessLookupError, PermissionError):
                    pass
            proc.wait()
            proc.stdout.close()


class Service:
    """Held by the spinner; tick() once a loop. Nothing here may raise into it."""
    def __init__(self, conf):
        self.conf = Path(conf)
        self.fleets = {}
        self.held = {}   # fleet → when to ask for its writer lock again
        self.dead = not enabled()
        self.compare = os.environ.get('FLEET_STATE_COMPARE', '1') != '0'

    def fail(self, exc):
        """An unexpected error ends the SERVICE, never the spinner: every snapshot
        is marked down (readers fall back), one line is logged, nothing retries."""
        self.dead = True
        for st in self.fleets.values():
            try:
                st.stop_child()
                st.mark_down('error')
            except Exception:  # noqa: BLE001 — the spinner outranks this file
                pass
            st.release()
        try:
            logs = self.conf / 'logs'
            logs.mkdir(parents=True, exist_ok=True)
            with open(logs / 'state-service.log', 'a') as handle:
                handle.write('%s  state service off until the spinner restarts: %s: %s\n' % (
                    time.strftime('%Y-%m-%dT%H:%M:%S'), type(exc).__name__, str(exc)[:200]))
        except Exception:  # noqa: BLE001
            pass

    def tick(self, spinner):
        if self.dead:
            return
        try:
            for name, control in list(spinner.controls.items()):
                began = monotonic()
                st = self.fleets.get(name)
                if st is None:
                    if began < self.held.get(name, 0):
                        continue
                    try:
                        st = self.fleets[name] = Fleet(self.conf, name, began)
                    except Held as held:
                        # another process writes this fleet's snapshot: this one
                        # subscribes to nothing, reads nothing and writes nothing
                        # for it, and asks again later (that writer may go)
                        if name not in self.held:
                            self.note('another process writes state/%s — this one stands by (%s)' % (name, held))
                        self.held[name] = began + HELD_RETRY
                        continue
                    self.held.pop(name, None)
                self.step(spinner, st, control, began)
                took = int((monotonic() - began) * 1000)
                if took > st.book['tick_max_ms']:
                    st.book['tick_max_ms'] = took  # saved with the next comparison
        except Exception as exc:  # noqa: BLE001
            self.fail(exc)

    def note(self, message):
        try:
            logs = self.conf / 'logs'
            logs.mkdir(parents=True, exist_ok=True)
            with open(logs / 'state-service.log', 'a') as handle:
                handle.write('%s  %s\n' % (time.strftime('%Y-%m-%dT%H:%M:%S'), message))
        except Exception:  # noqa: BLE001
            pass

    def dropped(self, name):
        """The spinner let this fleet's transport go (server gone, a failed read)."""
        if self.dead:
            return
        try:
            st = self.fleets.get(name)   # kept: its book and sequence go on with the next transport
            if st:
                st.stop_child()
                st.mark_down('transport')
        except Exception as exc:  # noqa: BLE001
            self.fail(exc)

    def close(self):
        try:
            for st in self.fleets.values():
                st.stop_child()
                if not self.dead:
                    st.mark_down('exit')
        except Exception:  # noqa: BLE001
            pass
        for st in self.fleets.values():
            st.release()

    def read(self, control, st):
        # no -t: the transport's own session — the fleet's, whatever it is called now
        return parse(ask(control, 'list-windows', '-F', row_format(st.nonce)), st.nonce)

    def step(self, spinner, st, control, now):
        """At most ONE command on the transport a loop — each bounded by the
        transport's own 2 s reply clock, as every spinner read is."""
        wall = time.time()
        if now < st.backoff:
            return
        try:
            self.poll_child(st, control, now, wall)
            if control.snap is None or st.resubscribe:
                # a new transport (or a mismatch: events were lost) — (re)subscribe;
                # the read comes on the next loop
                control.snap = ('%subscription-changed ' + SUB + ' ', 'E' + st.nonce)
                control.snap_dirty = True
                ask(control, 'refresh-client', '-B', '%s:@*:%s' % (SUB, sub_format(st.nonce)))
                if not st.resubscribe:
                    st.book['connects'] += 1
                    st.save_book()
                    st.table = None
                st.resubscribe = False
                return
            if control.snap_broken:
                # a pushed value that never ended: take the subscription off and
                # stay down for this transport — readers read tmux themselves
                control.snap_broken = False
                st.backoff = float('inf')
                st.mark_down('error')
                ask(control, 'refresh-client', '-B', SUB)
                return
            if st.table is None or (control.snap_dirty and now >= st.next_read):
                control.snap_dirty = False  # before the read: a notification arriving with its reply is newer
                st.next_read = now + READ_GAP
                st.adopt(self.read(control, st), wall)
            elif st.settle and now >= st.settle['at']:
                self.judge(st, self.read(control, st), wall)
            elif st.settle or st.child:
                pass  # one comparison at a time
            elif now >= st.next_full:
                st.next_full = now + seconds('FLEET_STATE_FULL_SECS', 300)
                if self.compare:
                    self.start_child(st, control, now)
                else:
                    st.adopt(self.read(control, st), wall)
                    st.full_at = wall
                    st.write_due = True
            elif self.compare and now >= st.next_compare:
                st.next_compare = now + seconds('FLEET_STATE_COMPARE_SECS', 60)
                self.compare_with(st, control, 'control', self.read(control, st), now, wall)
            st.failures = 0
        except Transport:
            # a timed-out or closed transport is out of step with its replies:
            # the spinner's own answer to that is to reconnect
            self.failed(st, 'transport')
            spinner.drop(st.name)
            return
        except ValueError:
            self.failed(st, 'read')
            return
        if st.table is not None and ((st.write_due and now - st.last_write >= WRITE_GAP)
                                     or now - st.last_write >= HEARTBEAT):
            st.write(wall, now)

    def failed(self, st, reason):
        st.failures += 1
        st.backoff = monotonic() + min(300, 5 * 2 ** min(st.failures, 6))
        st.book['read_failures'] += 1
        st.mark_down(reason)

    def compare_with(self, st, control, kind, direct, now, wall):
        cells = differences(st.table, direct)
        fast = [c for c in cells if c[1] not in _SLOW_AT]
        slow = len(cells) - len(fast)
        if fast:
            st.settle = dict(at=now + SETTLE, kind=kind, cells=fast, then=st.table, slow=slow)
            return
        st.record(kind, 'ok', (), slow, wall)
        if kind == 'control':
            st.adopt(direct, wall)   # a slow field moved: this read is the fresh one
        elif slow:
            control.snap_dirty = True  # the second road's read is older than now: read again over the transport

    def judge(self, st, direct, wall):
        """SETTLE seconds after a difference: a cell the snapshot moved on its
        own (its signal came), or that tmux now reads as the snapshot does (it
        flapped back), was a change in flight. Anything else was MISSED."""
        settle, st.settle = st.settle, None
        missed = set()
        for wid, at in settle['cells']:
            then, mine, theirs = cell(settle['then'], wid, at), cell(st.table, wid, at), cell(direct, wid, at)
            if mine == then and theirs != mine:
                missed.add('window' if at is None else FIELDS[at])
        st.record(settle['kind'], 'mismatch' if missed else 'settled', sorted(missed), settle['slow'], wall)
        st.adopt(direct, wall)       # the repair
        if missed:
            st.resubscribe = True    # the watch missed something: set it again

    def start_child(self, st, control, now):
        try:
            proc = subprocess.Popen(['tmux', '-S', control.path, 'list-windows', '-t', '=' + st.name, '-F',
                                     row_format(st.nonce)], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                    stderr=subprocess.DEVNULL, start_new_session=True)
        except OSError:
            st.record('exec', 'readfail', (), 0, time.time())
            return
        os.set_blocking(proc.stdout.fileno(), False)
        st.child = dict(proc=proc, out=b'', until=now + EXEC_SECS)

    def poll_child(self, st, control, now, wall):
        child = st.child
        if not child:
            return
        done = False
        try:
            while True:
                chunk = os.read(child['proc'].stdout.fileno(), 1 << 16)
                if not chunk:
                    done = True
                    break
                child['out'] += chunk
                if len(child['out']) > 1 << 24:
                    break
        except BlockingIOError:
            pass
        if not done and now < child['until'] and len(child['out']) <= 1 << 24:
            return
        proc = child['proc']
        st.stop_child()
        try:
            if not done or proc.returncode != 0 or st.table is None:
                raise ValueError('the full read did not finish')
            text = child['out'].decode('utf-8', 'replace')
            direct = parse(text[:-1] if text.endswith('\n') else text, st.nonce)
        except ValueError:
            st.record('exec', 'readfail', (), 0, wall)
            return
        st.full_at = wall
        st.write_due = True
        self.compare_with(st, control, 'exec', direct, now, wall)
