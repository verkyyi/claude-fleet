#!/usr/bin/env python3
"""The spinner's existing frame/maintenance loop, with one transport per fleet.

The shell entry only loads the install's config and execs this process. Deadlines
use the kernel monotonic clock (including time spent doing maintenance). No extra
scheduler/daemon, no per-frame files, and no subprocess for clocks or formatting.
"""
import fcntl
import importlib.util
import json
import math
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import time

BIN = Path(__file__).absolute().parent
_spec = importlib.util.spec_from_file_location('render_watch', BIN / 'fleet-render-watch.py')
watch = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(watch)
clock = watch.monotonic

# Fleet window scans follow fleet_lw's grouped-view rule: discard @view- rows,
# then deduplicate by window id. Targets are window IDs, never mutable positions.
FIELDS = ('window_id', 'session_name', 'window_name', '@claude_state',
          '@claude_needs', '@claude_state_ts', '@cc_agent', 'window_activity',
          '@sidebar_worker', 'pane_id', '@degenerate_ts')
WFMT = '\t'.join('#{' + name + '}' for name in FIELDS) + '\t.'
GLYPHS = '⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'
CYAN = '#3d6a85 #4a82a5 #5aa0c8 #6bb8e0 #7dcfff #a6e0ff #7dcfff #6bb8e0 #5aa0c8 #4a82a5'.split()
INDIGO = '#5a4a8a #6a5a9e #7d6bb5 #9078c8 #a78bde #bb9af7 #a78bde #9078c8 #7d6bb5 #6a5a9e'.split()
ANIMATED = {'working', 'looping'}
# What a held timer contract's sweep read of its window (fleet_park_wake.held):
# identity, conversation, park state, the state words and the gate's admission
# options. @agent_status last — its JSON is cut to the word (the relay re-stamps
# an unchanged report's time every 30 s). KEEP IN SYNC with what
# fleet_session_gate.py busy_of / can_talk / execution_reason read for those.
PARK_FACTS = ('@fleet_id', 'window_id', '@cc_agent', '@cc_session_id', '@codex_session_id', '@parked',
              '@park_relay', '@park_held', '@park_wake', '@park_start', '@claude_state', '@claude_state_ts',
              '@claude_needs', '@mod_accept', '@task_execution', '@agent_status')
PARK_FMT = '\t'.join('#{' + name + '}' for name in PARK_FACTS)
FID = re.compile(r'[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}')


def stamp(path):
    try:
        st = os.stat(path)
        return (st.st_mtime_ns, st.st_size, st.st_ino)
    except OSError:
        return None


def number(value, default=0):
    return int(value) if str(value).isascii() and str(value).isdigit() else default


def setting(key, default):
    return number(os.environ.get(key, ''), default)


def atomic(path, text):
    try:
        tmp = path.with_name(path.name + '.%s.tmp' % os.getpid())
        tmp.write_text(text)
        os.replace(tmp, path)
    except OSError:
        pass


def trace(name):
    if os.environ.get('SPIN_TRACE') == '1':
        print('spinner-check %.6f %s' % (clock(), name), file=sys.stderr, flush=True)


def windows(control):
    trace('windows')
    rows, seen = [], set()
    for line in control.command('list-windows', '-a', '-F', WFMT).splitlines():
        fields = line.split('\t')
        if len(fields) != len(FIELDS) + 1:
            continue  # malformed names/fields cannot become write targets
        row = dict(zip(FIELDS, fields))
        wid = row['window_id']
        if '@view-' in row['session_name'] or wid in seen:
            continue
        seen.add(wid)
        row['state'] = row['@claude_state']
        rows.append(row)
    return rows


def degenerate(screen, minimum=12):
    """Byte-equivalent to fleet-degenerate.awk; same phase and false-hit rails."""
    def periodic(s, p):
        return len(s) <= p or s[p:] == s[:-p]

    def period(s):
        for p in range(1, min(8, len(s)) + 1):
            if periodic(s, p):
                return p
        tag = re.match(rb'^</?[A-Za-z][^<>]*>', s)
        if tag and len(tag[0]) <= 32 and periodic(s, len(tag[0])):
            return len(tag[0])
        return 0

    run = best = p = 0
    prev = unit = best_unit = b''
    for row in screen.encode().split(b'\n'):
        s = re.sub(rb'[ \t\r]+', b'', row)
        if not s:
            continue
        if run and periodic(s, p) and periodic(prev[-p:] + s[:p], p):
            run += 1
        else:
            p, run, unit = period(s), 0, b''
            if p:
                unit = s[:p]
                run = int(bool(re.search(rb'[A-Za-z0-9]', unit)))
        prev = s
        if run > best:
            best, best_unit = run, unit
    return (best, best_unit.decode(errors='replace')) if best >= (minimum if minimum >= 2 else 12) else None


def daemon_evidence():
    """Absence-only fast path, not another daemon policy/threshold registry.

    The watch reads scheduling stamps from this install AND progress/pid evidence
    from global/. If the entire state tree is empty it can do nothing. Any file
    (even another checkout's), or an unreadable directory, delegates to the ONE
    watcher. Recheck every 30s so a new stamp immediately ends this fast path.
    """
    base = Path(os.environ.get('TMPDIR', '/tmp/claude-fleet-%s' % os.getuid())) / '.claude-dash'
    try:
        if not base.exists():
            return False
        return any(p.is_file() for p in base.glob('**/*'))
    except OSError:
        return True


def daemon_state_dir(root):
    """fleet_daemon_state_dir's path, including POSIX cksum, without an exec."""
    base = Path(os.environ.get('TMPDIR', '/tmp/claude-fleet-%s' % os.getuid())) / '.claude-dash'
    physical = os.path.realpath(root)
    live = os.path.realpath(os.environ.get('FLEET_LIVE_ROOT', str(Path.home() / '.claude/fleet')))
    if physical == live:
        return base / 'global'
    data = os.fsencode(physical)
    length, crc = len(data), 0
    suffix = bytearray()
    while length:
        suffix.append(length & 255)
        length >>= 8
    for byte in data + suffix:
        crc ^= byte << 24
        for _ in range(8):
            crc = ((crc << 1) ^ (0x04c11db7 if crc & 0x80000000 else 0)) & 0xffffffff
    return base / ('dev-%s%s' % (crc ^ 0xffffffff, len(data)))


class Owner:
    """One resident spinner a login, where a node daemon runs it (FLEET_NODE_ACCOUNT).

    A daemon's book of what it started dies with it — the root core restarts at
    every release that brings new core code, a daemon can be killed — and the
    spinner it ran lives on in its own session, nobody's child: the next start
    put a second one beside it (a second control client, a second timer sweep).
    Finding the old one by its command line is the daemon's road, and it broke
    silently when this entry became a Python (#4455). This is the spinner's own:

    logs/spinner.owner is held with flock for the process's life. A start that
    finds it held leaves a claim (logs/spinner.claim, its pid) and waits
    CLAIM_SECS. The holder gives way — a clean exit, markers and snapshot closed
    — only when it is an ORPHAN: the parent that started it is gone, so no
    daemon tends it. A healthy holder, still its daemon's child, never yields;
    the newcomer leaves instead (rc 75), having ended nothing.

    An orphan nobody has claimed from keeps serving: the timers and wakes are
    worth more than the tidiness, and its daemon may be down for a while.
    With no node daemon (launchd / systemd run one unit a login) none of this
    is on: nothing is locked and nothing ends by itself, as before.
    """
    CLAIM_SECS = 10

    def __init__(self, logs):
        self.on = bool(os.environ.get('FLEET_NODE_ACCOUNT'))
        self.parent = os.getppid()
        self.lock = logs / 'spinner.owner'
        self.claim = logs / 'spinner.claim'
        self.fd = None

    def claimant(self):
        try:
            return int(self.claim.read_text().strip() or 0)
        except (OSError, ValueError):
            return 0

    def take(self):
        """True: this process is the login's spinner. False: another one is, and
        it did not give way (it is not an orphan)."""
        if not self.on:
            return True
        deadline, claimed, fd = clock() + self.CLAIM_SECS, False, None
        try:
            fd = os.open(self.lock, os.O_RDWR | os.O_CREAT, 0o600)
            while True:
                try:
                    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    break
                except BlockingIOError:
                    if clock() >= deadline:
                        os.close(fd)
                        return False
                    if not claimed:
                        atomic(self.claim, '%s\n' % os.getpid())
                        claimed = True
                    time.sleep(.1)
            os.ftruncate(fd, 0)
            os.pwrite(fd, b'%d\n' % os.getpid(), 0)
            self.fd = fd
            return True
        except OSError as exc:
            # a lock that cannot be had at all (the file, a filesystem with no
            # flock) must not keep the login without a spinner: run, unlocked
            print('tmux-spinner: %s cannot be locked (%s) — running without it' % (self.lock, exc),
                  file=sys.stderr, flush=True)
            self.on = False
            if fd is not None:
                os.close(fd)
            return True
        finally:
            if claimed and self.claimant() == os.getpid():
                self.claim.unlink(missing_ok=True)

    def holder(self):
        try:
            return self.lock.read_text().strip() or '?'
        except OSError:
            return '?'

    def superseded(self):
        """This process is an orphan and a live start is waiting for its place.
        One getppid() a pass; the claim is looked at only once orphaned."""
        if not self.on or os.getppid() == self.parent:
            return False
        pid = self.claimant()
        if pid <= 0 or pid == os.getpid():
            return False
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return False
        except OSError:
            pass
        return True


class Spinner:
    def __init__(self):
        self.conf = Path(os.environ.get('FLEET_CONF_DIR', str(Path.home() / '.config/claude-fleet')))
        self.logs = self.conf / 'logs'   # the login's, never the install (#4668)
        self.logs.mkdir(parents=True, exist_ok=True)
        self.interval = float(os.environ.get('SPIN_INTERVAL', '.12'))
        if not math.isfinite(self.interval) or self.interval <= 0:
            raise ValueError('SPIN_INTERVAL must be positive')
        self.stuck_age = setting('STUCK_SECS', 120)
        self.needs_secs = setting('FLEET_NEEDS_RECONCILE_SECS', 20)
        self.degen_secs = setting('FLEET_DEGENERATE_SECS', 15)
        self.periods = dict(stuck_check=setting('STUCK_CHECK_SECS', 10),
                            needs_check=self.needs_secs, degen_check=self.degen_secs,
                            hb_stamp=max(self.interval, setting('SPIN_HB_SECS', 20)), daemon_watch=30,
                            park_timers=5)
        if sys.platform == 'darwin' and os.environ.get('FLEET_TMUX_BACKGROUND') == '1':
            # a Background-started server's @launchd_desktop (fleet-launchd-tmux.py):
            # only on macOS with the login's switch on — otherwise not even an entry
            self.periods['desktop_check'] = 30
        now = clock()
        self.deadlines = {key: now + value for key, value in self.periods.items() if value}
        if not self.stuck_age:
            self.deadlines.pop('stuck_check', None)
        self.controls = {}
        self.retry = {}
        self.next_discovery = 0
        self.tables = {}
        self.rendered = {}
        self.counts = {}
        self.frame = 0
        self.next_frame = now
        self.next_read = now
        self.observer = watch.Observer()
        self.children = []
        self.timer_child = None
        self.orphan_key = None
        self.orphan_until = 0
        self.sweep_at = 0
        self.stuck_strikes = set()
        self.screens = {}
        self.idle_t0 = None
        self.wake = daemon_state_dir(BIN.parent) / 'wake'
        self.tmux_count = 0
        self.hb_time = None
        self.hb_count = 0
        self.desktop = {}
        # The state service (shadow mode): rides this loop and these transports.
        # It may fail in any way and this process goes on as if it were not here.
        self.owner = Owner(self.logs)
        self.state = None
        try:
            import fleet_state_snapshot
            if fleet_state_snapshot.enabled():
                self.state = fleet_state_snapshot.Service(self.conf)
        except Exception as exc:  # noqa: BLE001
            self.state = None
            self.log('state-service.log', 'state service not loaded: %s: %s' % (type(exc).__name__, str(exc)[:200]))
        self.hb_stamp()

    def park_timers(self):
        # C3 rides the resident spinner's clock. No per-session timer process;
        # a slow gate owns this pass until it exits, never overlapping sweeps.
        if self.timer_child is not None and self.timer_child.poll() is None:
            return
        due = {}
        for path in (self.conf / 'wake').glob('*.json'):
            try:
                r = json.loads(path.read_text())
                next_at = r.get('next')
                if r.get('ledger'):
                    source = json.loads(Path(r['ledger']).read_text())
                    next_at = source['schedule'].get('next_run_at') if source.get('status') in ('active', 'waiting-quota') else 0
                if next_at and next_at <= time.time():
                    due[path.stem] = r.get('ledger')
            except (OSError, ValueError, TypeError, AttributeError, KeyError):
                continue
        if not due or self.park_orphans(list(due), due):
            return
        self.sweep_at = time.time()
        self.timer_child = subprocess.Popen([sys.executable, str(BIN / 'fleet_park_wake.py'), 'tick'],
                                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.children.append(self.timer_child)

    def fleet_names(self):
        names = {p.parent.name for p in (self.conf / 'fleets').glob('*/conf') if p.is_file()}
        return names | {p.stem for p in self.conf.glob('*.conf') if p.stem not in ('fleet', 'shell', 'hub-defaults')}

    def park_orphans(self, due, ledgers=None):
        """True when the tick these due contracts ask for was already run and
        nothing it reads has changed — so it is not run again.

        A contract whose window is gone stays due for good (restore owns the
        missing window; a session that never comes back leaves `next` in the
        past). fleet_park_wake.tick stops at that missing window after ONE
        read: the task-stop fence in control/state.sqlite3 (a durable stop
        revokes the schedules). It reads nothing else, so its outcome is a
        function of (which contracts are due, the fence database). Every
        configured fleet is asked for its windows' identities over the
        transport this spinner already holds (no process); only when ALL due
        contracts are windowless on ALL of them, and that pair is the one the
        last sweep ran for, is the sweep skipped — and then for at most
        FLEET_PARK_ORPHAN_SECS (300; 0 = never skip), the safety net for a
        reader this proof does not know. A fleet this spinner holds no
        transport to, or a failed read: the sweep runs as before, every 5 s.

        A due contract WITH a window is skipped on the same terms, by the same
        word, when the sweep answered `held` for it (fleet_park_wake.held: the
        window runs another conversation, the gate refuses it, its delivery was
        returned, it waits behind a running turn …) — a pass that moved nothing
        and wrote nothing. What such a pass read is re-read here, each pass,
        with no process: the contract and its ledger, the session's gate
        directory entry by entry, the fence, and the window's own options over
        the transport (PARK_FACTS). Any of them different from what they were
        BEFORE that sweep started, the sweep's `until` reached, or the word not
        written by the sweep this spinner started last: the sweep runs on this
        pass — the 5 s clock, as before. Unchanged, it is skipped for at most
        FLEET_PARK_HELD_SECS (60; 0 = a contract with a window is swept every
        pass, as before), the net for an input this list does not know.
        """
        every = setting('FLEET_PARK_ORPHAN_SECS', 300)
        if not every:
            return False
        live = self.park_windows()
        hold = setting('FLEET_PARK_HELD_SECS', 60)
        windowed = sorted(fid for fid in due if fid in live) if live is not None else []
        if live is None or (windowed and not hold):
            self.orphan_key = None
            return False
        sig = []
        for name in ('state.sqlite3', 'state.sqlite3-wal'):
            try:
                st = (self.conf / 'control' / name).stat()
                sig.append((st.st_mtime_ns, st.st_size, st.st_ino))
            except OSError:
                sig.append(None)
        facts = tuple((fid, live[fid], self.park_files(fid, (ledgers or {}).get(fid))) for fid in windowed)
        key = (tuple(sorted(due)), tuple(sig), facts)
        now = clock()
        if key == self.orphan_key and now < self.orphan_until:
            # ...and that sweep itself said so for every one of them (a stop it
            # could not finish revoking is retried on the old 5 s clock)
            try:
                word = self.conf / 'wake' / '.orphans'
                if word.stat().st_mtime < self.sweep_at:
                    return False  # an earlier sweep's word: this one never finished
                word = json.loads(word.read_text())
                said, held = set(word['fids']), word.get('held') or {}
                wall = time.time()
                return all(fid in said if fid not in live else
                           fid in held and not 0 < held[fid].get('until', 0) <= wall for fid in due)
            except (OSError, ValueError, TypeError, KeyError, AttributeError):
                pass
            return False
        self.orphan_key, self.orphan_until = key, now + (min(every, hold) if windowed else every)
        return False

    def park_files(self, fid, ledger):
        """The files a held sweep read for one contract, as they are now."""
        gate = Path(os.environ.get('FLEET_GATE_DIR') or self.conf / 'session-gate') / fid
        try:
            # a record is rewritten by rename (a new inode): entry by entry, never
            # the directory's own mtime — wake_poke touches it, a coarse clock hides a write
            entries = tuple(sorted((e.name, e.inode(), e.stat(follow_symlinks=False).st_size,
                                    e.stat(follow_symlinks=False).st_mtime_ns)
                                   for e in os.scandir(gate) if e.name != '.lock'))
        except OSError:
            entries = None
        return (stamp(self.conf / 'wake' / (fid + '.json')), stamp(ledger) if ledger else None, entries)

    def park_windows(self):
        """{@fleet_id: what its window(s) say now} for every window of this
        login's fleets, or None when that cannot be said for sure (a fleet with
        no transport, a failed read)."""
        if self.fleet_names() - self.controls.keys():
            return None
        found = {}
        for name, c in list(self.controls.items()):
            try:
                text = c.command('list-windows', '-a', '-F', PARK_FMT)
            except (OSError, ValueError):
                self.drop(name)  # as the main loop does: discovery reconnects
                return None
            fid = None
            for line in text.split('\n'):
                fields = line.split('\t', len(PARK_FACTS) - 1)
                if FID.fullmatch(fields[0]):
                    fid = fields[0]
                    try:
                        status = json.loads(fields[-1]) if len(fields) == len(PARK_FACTS) else None
                        if isinstance(status, dict):
                            fields[-1] = '%s/%s' % (status.get('state'), status.get('kind'))
                    except ValueError:
                        pass
                elif fid is None or (not fields[0] and len(fields) == len(PARK_FACTS)):
                    fid = None  # a window with no identity holds no contract
                    continue
                # any other line continues the last window's last value
                found.setdefault(fid, set()).add((name, tuple(fields)))
        return {fid: tuple(sorted(rows)) for fid, rows in found.items()}

    def live_fids(self):
        """Every @fleet_id a window of this login's fleets carries, or None when
        that cannot be said for sure (a fleet with no transport, a failed read)."""
        live = self.park_windows()
        return None if live is None else set(live)

    def idle_delay(self, now):
        after = setting('FLEET_DAEMON_IDLE_AFTER', 300)
        if not after:
            return 2
        if self.idle_t0 is None:
            self.idle_t0 = now
        try:
            wake = int(self.wake.read_text().strip())
            if wake > 0 and wake >= self.idle_t0:
                self.idle_t0 = now
        except (OSError, ValueError):
            pass
        return 60 if now - self.idle_t0 >= after else 2

    def discover(self):
        now = clock()
        if now < self.next_discovery:
            return
        self.next_discovery = now + 2
        names = self.fleet_names()
        for name in set(self.controls) - names:
            self.drop(name)
        for name in sorted(names - self.controls.keys()):
            if now < self.retry.get(name, 0):
                continue
            self.tmux_count += 1
            try:
                self.controls[name] = watch.Control(name)
                self.next_read = 0
            except (OSError, ValueError):
                self.retry[name] = now + 6

    def drop(self, name):
        control = self.controls.pop(name, None)
        if control:
            control.close()
        if self.state:
            self.state.dropped(name)  # its snapshot says «down», never a table of a server now gone
        self.tables.pop(name, None)
        self.desktop.pop(name, None)
        self.rendered = {key: value for key, value in self.rendered.items() if key[0] != name}
        self.counts = {key: value for key, value in self.counts.items() if key[0] != name}
        self.retry[name] = clock() + .25
        self.next_discovery = 0

    def hb_stamp(self):
        trace('hb_stamp')
        now = int(time.time())
        rate = ''
        if self.hb_time is not None and now > self.hb_time:
            rate = ' tmux_calls_per_s=%.1f' % ((self.tmux_count - self.hb_count) / (now - self.hb_time))
        atomic(self.logs / 'spinner.heartbeat', str(now) + rate + '\n')
        self.hb_time, self.hb_count = now, self.tmux_count

    def launch(self, args, env=None):
        self.children.append(subprocess.Popen(args, env=env, stdout=subprocess.DEVNULL,
                                             stderr=subprocess.DEVNULL, start_new_session=True))

    def log(self, name, message):
        path = self.logs / name
        try:
            lines = path.read_text().splitlines() if path.exists() else []
            lines.append(time.strftime('%H:%M:%S') + '  ' + message)
            atomic(path, '\n'.join(lines[-300:]) + '\n')
        except OSError:
            pass

    def nudge(self):
        # Reuse the single state-invalidation implementation on a CHANGE only.
        self.launch(['sh', '-c', '. "$1/fleet-idle-activity.sh"; fleet_idle_activity; '
                     '[ "${CCQUOTA_FLEET:-0}" != 1 ] || : > "$FLEET_CONF_DIR/global/hub-nudge"',
                     'spinner', str(BIN)], dict(os.environ, FLEET_CONF_DIR=str(self.conf)))

    def primary_fresh(self, c, wid):
        maximum = setting('FLEET_STATE_PRIMARY_SECS', 120)
        value = c.command('display-message', '-p', '-t', wid, '#{@agent_status_ts}|#{@agent_status}')
        ts, status = value.split('|', 1)
        return maximum > 0 and ts.isdigit() and '"state":"exited"' not in status and time.time() - int(ts) < maximum

    def write_state(self, c, wid, state):
        c.commands([['set-window-option', '-t', wid, key, value] for key, value in (
            ('@claude_state', state), ('@claude_state_src', 'classifier'),
            ('@claude_needs', ''), ('@claude_state_ts', str(int(time.time()))))])
        self.nudge()
        self.next_read = 0

    def stuck_check(self):
        new, screens = set(), {}
        now = int(time.time())
        for name, c in list(self.controls.items()):
            try:
                if not any(r['@claude_state'] == 'working' for r in self.tables.get(name, [])):
                    continue
                for row in windows(c):
                    if row['@claude_state'] != 'working':
                        continue
                    wid, worker = row['window_id'], row['@sidebar_worker']
                    act = row['window_activity']
                    if worker:
                        screen = c.command('capture-pane', '-p', '-t', worker)
                        key = (name, wid, worker)
                        old = self.screens.get(key)
                        act = old[1] if old and old[0] == screen else now
                        screens[key] = (screen, act)
                    if not str(act).isdigit() or now - int(act) < self.stuck_age:
                        continue
                    key = (name, wid)
                    if key not in self.stuck_strikes:
                        new.add(key)
                        continue
                    if self.primary_fresh(c, wid):
                        continue
                    self.write_state(c, wid, 'done')
                    self.log('stuck.log', '%s:%s working -> done (idle %ss; stop-hook missed)' % (name, wid, now-int(act)))
            except (OSError, ValueError):
                continue
        self.stuck_strikes, self.screens = new, screens

    def read_strikes(self, name, ttl):
        try:
            data = json.loads((self.logs / name).read_text())
            # Keep the existing strike file's age/reset contract. The JSON
            # companion adds identity; a legacy strike alone cannot authorize a
            # write, but deleting/aging it still resets the one-shot and daemon.
            epoch, armed = (self.logs / name.replace('-identities', '-strikes')).read_text().split(' ', 1)
            if 0 <= time.time() - int(epoch) <= ttl and ttl > 0:
                return {key: value for key, value in data['rows'].items()
                        if ('|' + key + (':' + value['verdict'] if isinstance(value, dict) else '') + '|') in armed}
        except (OSError, ValueError, KeyError, TypeError):
            pass
        return {}

    def needs_check(self):
        from fleet_pending_tool import observe, parse_panes, PANE_FORMAT
        ttl = setting('FLEET_NEEDS_STRIKE_TTL', self.needs_secs * 3)
        previous = self.read_strikes('.needs-identities', ttl)
        new = {}
        left, candidates, starved, touched = 8, 0, 0, 0
        now = time.time()
        for name, c in list(self.controls.items()):
            try:
                rows = [r for r in windows(c) if r['state'] == 'needs'
                        and r['@claude_needs'] != 'restore' and r['@cc_agent'] in ('', 'claude')
                        and now - number(r['@claude_state_ts']) >= self.needs_secs]
                starved += max(0, len(rows) - left)
                rows = rows[:left]
                left -= len(rows)
                candidates += len(rows)
                if not rows:
                    continue
                # Resolve sidebar worker or active pane from fresh tmux rows.
                targets = {r['@sidebar_worker'] or r['pane_id']: r for r in rows}
                # Previously observed and new candidates share one ps per group;
                # every second check supplies its exact earlier identity.
                groups = ({p: r for p, r in targets.items() if name+':'+r['window_id'] in previous},
                          {p: r for p, r in targets.items() if name+':'+r['window_id'] not in previous})
                for group in groups:
                    if not group:
                        continue
                    expected = {p: previous[name+':'+r['window_id']]['identity'] for p, r in group.items()
                                if name+':'+r['window_id'] in previous}
                    def reader():
                        return [r for r in parse_panes(c.command('list-panes', '-a', '-F', PANE_FORMAT)) if r['pane'] in group]
                    observations = observe(reader, expected=expected or None)
                    for result in observations:
                        row = group.get(result['pane'])
                        if not row or result['code'] not in (0, 1) or time.time() >= result['expires_at']:
                            continue  # unknown/expired/native missing never clears a red
                        sub = row['@claude_needs']
                        verdict, want = '', ''
                        if result['code'] == 1:
                            if sub in ('ask', 'perm') or (sub != 'blocked' and now-number(row['@claude_state_ts']) >= setting('FLEET_NEEDS_PLAIN_SECS', 900)):
                                verdict = 'idle'
                        elif sub in ('ask', 'perm'):
                            want = 'ask' if result['tool'] == 'AskUserQuestion' else 'perm'
                            if want != sub:
                                verdict = 'sub-' + want
                        if not verdict:
                            continue
                        key = name + ':' + row['window_id']
                        record = dict(identity=result['identity'], verdict=verdict, stamp=row)
                        if previous.get(key) != record:
                            new[key] = record
                            continue
                        # A later prompt/blocker/primary word outranks this scan.
                        current = {r['window_id']: r for r in windows(c)}.get(row['window_id'])
                        if current != row or self.primary_fresh(c, row['window_id']) or time.time() >= result['expires_at']:
                            continue
                        if verdict == 'idle':
                            self.write_state(c, row['window_id'], 'done')
                        else:
                            c.commands([['set-window-option', '-t', row['window_id'], '@claude_state_src', 'classifier'],
                                        ['set-window-option', '-t', row['window_id'], '@claude_needs', want]])
                            self.nudge()
                            self.next_read = 0
                        touched += 1
                        self.log('needs.log', '%s needs/%s -> %s' % (key, sub or '-', verdict))
            except (OSError, ValueError, subprocess.SubprocessError):
                continue  # failed transport/oracle retains every candidate
        atomic(self.logs / '.needs-identities', json.dumps(dict(at=time.time(), rows=new)))
        armed = '|' + ''.join(key + ':' + row['verdict'] + '|' for key, row in new.items())
        atomic(self.logs / '.needs-strikes', '%s %s\n' % (int(time.time()), armed))
        if os.environ.get('FLEET_NEEDS_TRACE') == '1':
            self.log('needs.log', '(reconcile) pass  cand=%s acted=%s starved=%s armed=%s' % (candidates, touched, starved, armed))

    def degen_check(self):
        previous = self.read_strikes('.degenerate-identities', self.degen_secs * 3 + 5)
        new = {}
        for name, c in list(self.controls.items()):
            try:
                for row in windows(c):
                    if row['@claude_state'] != 'working' or time.time() - number(row['@degenerate_ts']) < setting('FLEET_DEGENERATE_COOLDOWN_SECS', 300):
                        continue
                    pane = row['@sidebar_worker'] or row['pane_id']
                    hit = degenerate(c.command('capture-pane', '-p', '-t', pane), setting('FLEET_DEGENERATE_LINES', 12))
                    if not hit:
                        continue
                    key = name + ':' + row['window_id']
                    # Socket inode and pane keep a restarted server out of an old strike.
                    st = os.stat(c.path)
                    identity = [st.st_dev, st.st_ino, pane]
                    if previous.get(key) == identity:
                        self.launch(['bash', str(BIN / 'fleet-degenerate.sh'), '-L', name, '--win', row['window_id'],
                                     '--pane', pane, '--rows', str(hit[0]), '--sample', hit[1]])
                    else:
                        new[key] = identity
            except (OSError, ValueError):
                continue
        atomic(self.logs / '.degenerate-identities', json.dumps(dict(at=time.time(), rows=new)))
        atomic(self.logs / '.degenerate-strikes', '%s |%s\n' % (int(time.time()), ''.join(k+'|' for k in new)))

    def desktop_check(self):
        """Does this login have a desktop (gui/<uid>) now: one launchctl a tick,
        written to a server only when its value changed (fleet gui-run's
        availability, shown by the node bar, the 看台's tag and the doctor)."""
        try:
            value = '1' if subprocess.run(['launchctl', 'print', 'gui/%d' % os.getuid()], stdin=subprocess.DEVNULL,
                                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                          timeout=5).returncode == 0 else '0'
        except (OSError, subprocess.SubprocessError):
            return
        for name, c in list(self.controls.items()):
            if self.desktop.get(name) == value:
                continue
            try:
                c.command('set-option', '-g', '@launchd_desktop', value)
                self.desktop[name] = value
            except (OSError, ValueError):
                pass

    def daemon_watch(self):
        if (BIN / 'fleet-daemon-watch.sh').is_file() and daemon_evidence():
            self.launch(['bash', str(BIN / 'fleet-daemon-watch.sh')])

    def render(self, watched):
        counts = {}
        for name, c in list(self.controls.items()):
            commands, pending = [], {}
            for row in self.tables.get(name, []):
                wid, session, st, sub = row['window_id'], row['session_name'], row['state'], row['@claude_needs']
                counts.setdefault((name, session), 0)
                if st == 'needs' and row['window_name'] not in ('dash', 'backlog'):
                    counts[name, session] += 1
                frame = self.frame if watched else 0
                glyph, sfg, nfg, style = '  ', '#565f89', '#565f89', 'fg=#565f89'
                if st in ANIMATED:
                    glyph = GLYPHS[frame] + ' '
                    sfg = INDIGO[frame] if st == 'looping' else CYAN[frame]
                    nfg = '#9d7cd8' if st == 'looping' else '#a9b1d6'
                elif st == 'done':
                    glyph, sfg, nfg = '✓ ', '#9ece6a', '#9ece6a'
                elif st == 'needs':
                    glyph = {'ask': '? ', 'perm': '⊘ ', 'blocked': '⊠ '}.get(sub, '! ')
                    sfg = nfg = '#7aa2f7'
                    style = 'fg=#7aa2f7,bold'
                value = (glyph, sfg, nfg, style)
                key = (name, wid)
                if self.rendered.get(key) != value:
                    commands.extend(['set-window-option', '-t', wid, option, v] for option, v in zip(
                        ('@spin', '@sfg', '@nfg', 'window-status-style'), value))
                pending[key] = value
            try:
                c.commands(commands)
                self.rendered.update(pending)
            except (OSError, ValueError):
                self.drop(name)
        total = sum(counts.values())
        for (name, session), count in counts.items():
            values = (count, total - count)
            if self.counts.get((name, session)) == values or name not in self.controls:
                continue
            try:
                self.controls[name].commands([['set-option', '-t', session, '@attn_needs', str(count)],
                                             ['set-option', '-t', session, '@attn_other_windows', str(total-count)]])
                self.counts[name, session] = values
            except (OSError, ValueError):
                self.drop(name)

    def run(self, once=None):
        self.discover()
        if once:
            if not self.controls:
                return 1
            if once == '--needs-check':
                self.needs_secs = self.needs_secs or 20
                self.needs_check()
            elif once == '--degenerate-check':
                self.degen_secs = self.degen_secs or 15
                self.degen_check()
            else:
                raise ValueError('unknown spinner argument: ' + once)
            for child in self.children:
                child.wait(timeout=10)
            return 0
        while True:
            if self.owner.superseded():
                print('tmux-spinner: orphaned (the daemon that started this process is gone) and pid %s is '
                      'starting in its place — leaving' % self.owner.claimant(), file=sys.stderr, flush=True)
                return 0
            self.discover()
            if not self.controls:
                self.hb_stamp()
                self.observer.close()
                time.sleep(self.idle_delay(time.time()))
                self.next_discovery = 0
                continue
            self.idle_t0 = None
            now = clock()
            read_due = now >= self.next_read
            # Maintenance keeps its original deadlines and fresh table reads,
            # including stuck_check's candidate prefilter. Unwatched rendering
            # itself needs only notifications/dirty markers and the fallback.
            maintenance_due = any(now >= due for check, due in self.deadlines.items()
                                  if check in ('stuck_check', 'needs_check', 'degen_check'))
            for name, c in list(self.controls.items()):
                try:
                    c.pump()
                    marker = Path(c.path + '.dirty')
                    dirty = marker.exists()
                    if dirty:
                        marker.unlink(missing_ok=True)  # before fresh read
                    if c.changed or dirty or read_due or maintenance_due:
                        # Preserve notifications arriving with the read's
                        # response: they may describe a newer state than it.
                        c.changed = False
                        self.tables[name] = windows(c)
                except (OSError, ValueError):
                    self.drop(name)
            watched = os.environ.get('FLEET_SPINNER_WATCH') == '0' or self.observer.watched(list(self.controls.values()))
            now = clock()
            if read_due or (watched and self.next_read > now + .75):
                self.next_read = now + (.75 if watched else watch.FALLBACK)
            for check, due in list(self.deadlines.items()):
                now = clock()
                if now >= due:
                    if check != 'hb_stamp':
                        trace(check)
                    getattr(self, check)()
                    period = self.periods[check]
                    self.deadlines[check] = due + (math.floor((clock()-due)/period) + 1) * period
            now = clock()
            if watched and now >= self.next_frame:
                self.frame = (self.frame + 1) % len(GLYPHS)
                self.next_frame = now + self.interval
            self.render(watched)
            if self.state:
                self.state.tick(self)  # never raises; at most one transport command a fleet
            self.children = [p for p in self.children if p.poll() is None]
            animating = watched and any(r['state'] in ANIMATED for rows in self.tables.values() for r in rows)
            deadline = min(self.deadlines.values())
            if animating:
                deadline = min(deadline, self.next_frame)
            if os.environ.get('SPIN_TRACE') == '1':
                print('spinner-wait %.6f %.6f' % (clock(), deadline), file=sys.stderr, flush=True)
            try:
                self.observer.wait(list(self.controls.values()), deadline)
            except (OSError, ValueError):
                pass  # next read drops the dead connection; discovery reconnects

    def close(self):
        self.observer.close()
        if self.state:
            self.state.close()
        for c in self.controls.values():
            c.close()
        for child in self.children:
            watch.stop(child)


def main():
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    signal.signal(signal.SIGINT, lambda *_: sys.exit(0))
    spinner = Spinner()
    once = sys.argv[1] if len(sys.argv) > 1 else None
    try:
        if not once and not spinner.owner.take():
            print('tmux-spinner: another spinner of this login (pid %s) is running and is not an orphan — '
                  'not starting a second one' % spinner.owner.holder(), file=sys.stderr, flush=True)
            return 75
        return spinner.run(once)
    finally:
        spinner.close()


if __name__ == '__main__':
    sys.exit(main())
