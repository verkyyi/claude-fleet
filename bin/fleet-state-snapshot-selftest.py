#!/usr/bin/env python3
# selftest-entry
"""The state service in SHADOW MODE: a snapshot that equals a direct read, and nothing reads it.

Drives the real bin/tmux-spinner.py (with bin/fleet_state_snapshot.py inside it)
on an isolated tmux socket directory and a sandbox FLEET_CONF_DIR / HOME. No
model, no live login, no process shim.

  A. equal     — the snapshot equals a direct `tmux list-windows` after each kind
                 of change: a state option, an option unset, a window added,
                 closed, renamed (non-ASCII), the session renamed, values holding
                 a TAB / newline / unit separator / backslash, a burst of 200.
  B. readers   — the Python reader and the bash reader (builtins only) answer the
                 same rows; anything short of whole + live + fresh is «stale» with
                 its reason.
  C. atomic    — readers looping through thousands of writes never see a torn file.
  D. compare   — the comparator logs one line a comparison (names and counts
                 only), keeps its counters across a restart, bounds its log.
  E/F/G        — the three fault drills (writer killed, tmux server restarted,
                 events dropped) are fleet-state-snapshot-faults-selftest.py's.
  H. switches  — FLEET_STATE_SNAPSHOT=0 writes nothing; FLEET_STATE_COMPARE=0
                 compares nothing and the full read still repairs.
  I. lifetime  — no session = no snapshot = «missing» (stale, never an empty
                 fleet); a clean stop leaves «down».
  J. protect   — the service failing (its directory cannot be made) is one log
                 line; the spinner goes on rendering and stamping its heartbeat.
                 A pushed value holding protocol-looking lines never reaches the
                 transport's parser.
  K. shadow    — nothing in the tree reads the snapshot but the two readers of
                 step 2, each behind its switch (off by default); a fixture run with the
                 switch on and off leaves the same tmux options and the same files
                 apart from state/.
  L. internal  — the transport is still registered as an internal client: with
                 only the spinner attached nobody is «watching».
"""
import importlib.util
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest

sys.dont_write_bytecode = True
BIN = Path(__file__).resolve().parent
sys.path.insert(0, str(BIN))
import fleet_state_snapshot as snap  # noqa: E402

NONCE = 'feedc0de'
ODD = 'tab\there|nl\nthere|us\x1fx|back\\slash|café 名字|trail '


def module(name, file):
    spec = importlib.util.spec_from_file_location(name, BIN / file)
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    return m


class Fixture(unittest.TestCase):
    """One sandbox fleet on its own socket directory; spinners started on demand."""
    FLEET = 'snapfix'

    def setUp(self):
        if not shutil.which('tmux'):
            self.skipTest('tmux not installed')
        self.root = Path(tempfile.mkdtemp(prefix='fss.', dir='/tmp')).resolve()
        self.conf = self.root / 'conf'
        (self.conf / 'fleets' / self.FLEET).mkdir(parents=True)
        (self.conf / 'fleets' / self.FLEET / 'conf').write_text('')
        for d in ('home', 'tmp'):
            (self.root / d).mkdir()
        self.env = dict(os.environ, FLEET_CONF_DIR=str(self.conf), HOME=str(self.root / 'home'),
                        TMUX_TMPDIR=str(self.root), TMPDIR=str(self.root / 'tmp'), FLEET_ALLOW_TMUX_DESTROY='1',
                        FLEET_SKIP_GLOBAL_CONF='1')
        for key in list(self.env):
            if key in ('TMUX', 'TMUX_PANE', 'CCQUOTA_FLEET', 'FLEET_SESSION') or key.startswith('FLEET_STATE_'):
                self.env.pop(key)
        self.procs = []
        self.addCleanup(self.cleanup)
        self.server()

    def cleanup(self):
        for proc in self.procs:
            if proc.poll() is None:
                proc.kill()
            proc.wait()
        self.tm('kill-server', check=False)
        shutil.rmtree(self.root, ignore_errors=True)

    def server(self):
        self.tm('-f', '/dev/null', 'new-session', '-d', '-s', self.FLEET, '-n', 'home', '-x', '90', '-y', '24', 'sleep 600')
        self.tm('new-window', '-d', '-t', self.FLEET + ':', '-n', 'w1', 'sleep 600')
        self.tm('set-option', '-w', '-t', self.FLEET + ':w1', '@claude_state', 'done')

    def tm(self, *args, check=True, stdin=None):
        return subprocess.run(['tmux', '-L', self.FLEET, *args], env=self.env, capture_output=True, text=True,
                              timeout=15, check=check, input=stdin).stdout

    def spinner(self, **env):
        proc = subprocess.Popen([sys.executable, str(BIN / 'tmux-spinner.py')], env=dict(self.env, **env),
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.procs.append(proc)
        return proc

    def direct(self, session=None):
        out = self.tm('list-windows', '-t', '=' + (session or self.FLEET), '-F', snap.row_format(NONCE))
        return [dict(zip(snap.FIELDS, row)) for row in snap.parse(out[:-1], NONCE)]

    def load(self, **kw):
        return snap.load(self.conf, self.FLEET, **kw)

    def wait(self, what, check, seconds=8):
        end = time.time() + seconds
        while True:
            answer = check()
            if answer or time.time() >= end:
                self.assertTrue(answer, what)
                return answer
            time.sleep(.05)

    def equal(self, what, session=None, seconds=8):
        def same():
            rows, _ = self.load()
            return rows is not None and rows == self.direct(session)
        self.wait('%s: the snapshot never equalled a direct read (%s)' % (what, self.load()[1]), same, seconds)

    def state(self, name):
        return self.conf / 'state' / self.FLEET / name

    def book(self):
        try:
            return dict(line.split(' ', 1) for line in self.state('counters').read_text().splitlines())
        except OSError:
            return {}

    def bash_load(self, script='', now=None):
        """fleet_state_snapshot_load in a real bash; rows come back NUL-framed."""
        code = ('. "$1/fleet-state-snapshot.sh"; if fleet_state_snapshot_load "$2" "$3"; then printf "ok %s\\n" "${#FLEET_SNAP_ROWS[@]}"; '
                'for r in "${FLEET_SNAP_ROWS[@]}"; do fleet_state_snapshot_row "$r"; printf "%s\\036" "${#FLEET_SNAP_ROW[@]}"; '
                'for v in "${FLEET_SNAP_ROW[@]}"; do printf "%s\\036" "$v"; done; printf "\\035"; done; '
                'else printf "stale %s\\n" "$FLEET_SNAP_STALE"; fi; ' + script)
        return subprocess.run(['bash', '-c', code, 'bash', str(BIN), self.FLEET, str(int(time.time()) if now is None else now)],
                              env=self.env, capture_output=True, text=True, timeout=30).stdout


class Table(Fixture):
    def test_equal_and_readers(self):
        self.spinner()
        self.equal('A: at the start')
        w1 = self.FLEET + ':w1'
        self.assertEqual(oct(self.state('snapshot').stat().st_mode & 0o777), '0o600', 'A: the snapshot is 0600')
        self.assertEqual(oct(self.state('snapshot').parent.stat().st_mode & 0o777), '0o700', 'A: its directory is 0700')
        self.tm('set-option', '-w', '-t', w1, '@claude_state', 'working')
        self.equal('A: a state option changed')
        self.tm('set-option', '-w', '-t', w1, '@task_line', 'a line no other subscription carries')
        self.equal('A: an option only this subscription names')
        self.tm('set-option', '-w', '-u', '-t', w1, '@task_line')
        self.equal('A: an option unset')
        self.tm('new-window', '-d', '-t', self.FLEET + ':', '-n', 'w2', 'sleep 600')
        self.equal('A: a window added')
        self.tm('rename-window', '-t', self.FLEET + ':w2', 'café 名字')
        self.equal('A: a window renamed (non-ASCII)')
        self.tm('kill-window', '-t', self.FLEET + ':café 名字')
        self.equal('A: a window closed')
        self.assertEqual(len(self.load()[0]), 2, 'A: the closed window is gone from the snapshot')
        self.tm('source-file', '-', stdin="set-option -w -t %s @title_info '%s'\n" % (w1, ODD.replace("'", '')))
        self.equal('A: a value holding a TAB, a newline, a unit separator and a backslash')
        mine = {row['window_name']: row for row in self.load()[0]}['w1']['@title_info']
        self.assertIn('\n', mine, 'A: the newline came through the file')
        self.assertIn('\t', mine, 'A: the TAB came through the file')
        # B. the bash reader answers the same rows as the Python one, value for value
        rows = self.load()[0]
        out = self.bash_load()
        self.assertTrue(out.startswith('ok %d\n' % len(rows)), 'B: the bash reader loads it: ' + out[:80])
        got = [chunk.split('\x1e')[:-1] for chunk in out.split('\n', 1)[1].split('\x1d')[:-1]]
        self.assertEqual([int(g[0]) for g in got], [len(snap.FIELDS)] * len(rows), 'B: every column, the empty ones too')
        self.assertEqual([g[1:] for g in got], [[row[name] for name in snap.FIELDS] for row in rows],
                         'B: bash and Python read the same values')
        col = subprocess.run(['bash', '-c', '. "$1/fleet-state-snapshot.sh"; fleet_state_snapshot_load "$2" "$3" && '
                              'fleet_state_snapshot_col @claude_state && echo "$FLEET_SNAP_COL"', 'bash', str(BIN),
                              self.FLEET, str(int(time.time()))], env=self.env, capture_output=True, text=True).stdout.strip()
        self.assertEqual(col, str(snap.FIELDS.index('@claude_state')), 'B: a column is found by name')
        # a burst of 200: one final value, and far fewer writes than changes
        seq = int(self.book() and re.search(r'^seq (\d+)$', self.state('snapshot').read_text(), re.M).group(1))
        self.tm('source-file', '-', stdin=''.join("set-option -w -t %s @ctx_pct %d\n" % (w1, n) for n in range(200)))
        self.equal('A: a burst of 200 changes')
        after = int(re.search(r'^seq (\d+)$', self.state('snapshot').read_text(), re.M).group(1))
        self.assertLessEqual(after - seq, 4, 'A: 200 changes were not 200 writes')
        self.assertEqual({row['window_name']: row for row in self.load()[0]}['w1']['@ctx_pct'], '199')
        # the session renamed: the transport follows its session, the name column moves
        self.tm('rename-session', '-t', self.FLEET, 'renamed-fleet')
        self.equal('A: the session renamed', session='renamed-fleet')
        self.tm('rename-session', '-t', 'renamed-fleet', self.FLEET)
        self.equal('A: the session renamed back')
        # L. the transport is an internal client: nobody is watching
        watch = module('render_watch', 'fleet-render-watch.py')
        sock = self.tm('display-message', '-p', '#{socket_path}').strip()
        self.assertTrue(watch.internal_clients(sock), 'L: the transport registered its .render-<pid> marker')
        self.assertFalse(watch.attached([sock]), 'L: only the spinner attached — nobody is watching')

    def test_stale_reasons(self):
        self.assertEqual(self.load(), (None, 'missing'), 'I: no service ever wrote one')
        self.assertEqual(self.bash_load().strip(), 'stale missing', 'I: the bash reader says missing, never an empty fleet')
        proc = self.spinner()
        self.equal('I: live')
        text = self.state('snapshot').read_text()
        beat = int(re.search(r'^heartbeat (\d+)$', text, re.M).group(1))
        self.assertEqual(self.load(now=beat + snap.STALE + 1)[1], 'old', 'B: a heartbeat past the bound is stale')
        self.assertEqual(self.bash_load(now=beat + snap.STALE + 1).strip(), 'stale old')
        self.assertEqual(self.bash_load(now='').split('\n')[0] in ('stale clock', 'ok 2'), True,
                         'B: no clock given — bash 3.2 says so rather than start a process')
        proc.send_signal(signal.SIGSTOP)   # hold the writer still while its file is edited
        try:
            keep = self.state('snapshot').read_text()
            for reason, broken in (('torn', keep[:len(keep) // 2]), ('torn', keep.rsplit('end ', 1)[0]),
                                   ('schema', keep.replace('fleet-state 1', 'fleet-state 99')),
                                   ('fleet', keep.replace('fleet ' + self.FLEET, 'fleet other')),
                                   ('writer', re.sub(r'(?m)^writer \d+$', 'writer 999999', keep)),
                                   ('torn', re.sub(r'(?m)^windows \d+$', 'windows 7', keep))):
                self.state('snapshot').write_text(broken)
                now = int(re.search(r'^heartbeat (\d+)$', keep, re.M).group(1))
                self.assertEqual(self.load(now=now)[1], reason, 'B: python says %s' % reason)
                self.assertEqual(self.bash_load(now=now).strip(), 'stale ' + reason, 'B: bash says %s' % reason)
        finally:
            proc.send_signal(signal.SIGCONT)
        self.equal('I: live again')
        proc.terminate()
        proc.wait(timeout=10)
        self.assertEqual(self.load()[1], 'down', 'I: a clean stop leaves «down»')
        self.assertEqual(self.bash_load().strip(), 'stale down')
        self.assertIn('reason exit', self.state('snapshot').read_text())


class Lifetime(Fixture):
    def server(self):
        pass  # a configured fleet with no tmux server: a login with no session

    def test_no_session_is_missing(self):
        self.spinner()
        time.sleep(3)
        self.assertFalse((self.conf / 'state' / self.FLEET / 'snapshot').exists(), 'I: no session, no snapshot')
        self.assertEqual(self.load(), (None, 'missing'))
        self.assertEqual(self.bash_load().strip(), 'stale missing')


class Atomic(unittest.TestCase):
    def test_never_torn(self):
        root = Path(tempfile.mkdtemp(prefix='fssa.', dir='/tmp'))
        self.addCleanup(shutil.rmtree, root, True)
        fleet = snap.Fleet(root, 'atom', 0)
        stop, seen, bad = threading.Event(), [0], []

        def reader():
            while not stop.is_set():
                rows, why = snap.load(root, 'atom', now=1000)
                seen[0] += 1
                if rows is None or len(rows) != len(fleet_rows) or any(len(r) != len(snap.FIELDS) for r in rows):
                    bad.append(why)
        fleet_rows = [tuple('@%d' % n if name == 'window_id' else '%s-%d' % (name, n) for name in snap.FIELDS)
                      for n in range(40)]
        fleet.adopt(fleet_rows, 1000)
        fleet.write(1000, 0)
        env = dict(os.environ, FLEET_CONF_DIR=str(root))
        bash = subprocess.Popen(['bash', '-c', '. "$1/fleet-state-snapshot.sh"; n=0; bad=0; while [ $n -lt 400 ]; do n=$((n+1)); '
                                 'if fleet_state_snapshot_load atom 1000; then [ "${#FLEET_SNAP_ROWS[@]}" = 40 ] || bad=$((bad+1)); '
                                 'else bad=$((bad+1)); fi; done; echo "$bad $FLEET_SNAP_STALE"', 'bash', str(BIN)],
                                env=env, stdout=subprocess.PIPE, text=True)
        thread = threading.Thread(target=reader)
        thread.start()
        writes = 0
        while bash.poll() is None or writes < 3000:
            # every write is a different table of a different size
            fleet.adopt([row[:9] + ('x' * (writes % 700),) + row[10:] for row in fleet_rows], 1000)
            fleet.write(1000, 0)
            writes += 1
        stop.set()
        thread.join()
        out = bash.communicate(timeout=60)[0].strip()
        self.assertEqual(bad, [], 'C: the Python reader saw a torn snapshot (%d reads)' % seen[0])
        self.assertEqual(out.split(' ')[0], '0', 'C: the bash reader saw a torn snapshot: ' + out)
        self.assertGreater(min(seen[0], writes), 1000, 'C: thousands of reads through thousands of writes')
        self.assertEqual(list(fleet.dir.glob('*.tmp')), [], 'C: no temp file is left')
        print('ok C: %d writes, %d Python reads, 400 bash reads — none torn' % (writes, seen[0]))


class Compare(Fixture):
    def test_log_counters_restart(self):
        proc = self.spinner(FLEET_STATE_COMPARE_SECS='1', FLEET_STATE_FULL_SECS='3')
        self.equal('D: live')
        self.tm('set-option', '-w', '-t', self.FLEET + ':w1', '@task_line', 'a private sentence')
        # a unit separator in a value: tmux 3.4 / 3.5a print it as the four bytes \037 in
        # list-windows — over the transport AND from the full read's own tmux, so the
        # two roads and the snapshot agree and this is never a mismatch
        self.tm('source-file', '-', stdin="set-option -w -t %s:w1 @title_info 'us\x1fsep\ttab\\back'\n" % self.FLEET)
        self.equal('D: a value with a unit separator')
        self.wait('D: comparisons of both kinds', lambda: int(self.book().get('comparisons', 0)) >= 5
                  and 'kind=exec result=ok' in self.state('compare.log').read_text(), 20)
        log = self.state('compare.log').read_text()
        for line in log.splitlines():
            self.assertRegex(line, r'^\S+ kind=(control|exec) result=(ok|settled|mismatch|readfail) windows=\d+ '
                                   r'fields=[-@a-z_,]+ slow=\d+ seq=\d+ age=[-\d]+$', 'D: a comparison line is names and counts')
        for private in ('private sentence', 'w1', 'home', str(self.root)):
            self.assertNotIn(private, log, 'D: no value, window name or path in the log')
        book = self.book()
        self.assertEqual((book['mismatches'], book['starts'], book['connects']), ('0', '1', '1'))
        self.assertNotEqual(book['last_full'], '0', 'D: the full read is counted')
        self.assertEqual(oct(self.state('compare.log').stat().st_mode & 0o777), '0o600')
        proc.kill()
        proc.wait()
        before = int(book['comparisons'])
        self.spinner(FLEET_STATE_COMPARE_SECS='1', FLEET_STATE_FULL_SECS='3')
        self.wait('D: the counters go on after a restart', lambda: self.book().get('starts') == '2'
                  and int(self.book()['comparisons']) > before, 15)
        self.assertEqual(self.book()['mismatches'], '0', 'D: a restart is not a mismatch')

    def test_log_is_bounded_and_rollover_counted(self):
        fleet = snap.Fleet(self.conf, 'unit', 0)
        fleet.adopt([('@0',) * len(snap.FIELDS)], 1000)
        old = snap.LOG_MAX
        snap.LOG_MAX = 2000
        try:
            for _ in range(200):
                fleet.record('control', 'ok', (), 0, 1000)
        finally:
            snap.LOG_MAX = old
        self.assertLess((fleet.dir / 'compare.log').stat().st_size, 2200, 'D: the log is bounded')
        self.assertLess((fleet.dir / 'compare.log.1').stat().st_size, 2200, 'D: one earlier file, no more')
        self.assertEqual(fleet.book['comparisons'], 200)
        real = snap.release_id
        snap.release_id = lambda: 'another-release'
        self.assertRaises(snap.Held, snap.Fleet, self.conf, 'unit', 0)   # one writer: the first still holds the directory
        fleet.release()                                                  # that process is gone; the next one starts
        try:
            again = snap.Fleet(self.conf, 'unit', 0)
        finally:
            snap.release_id = real
        self.assertEqual((again.book['rollovers'], again.book['starts'], again.book['comparisons']), (1, 2, 200),
                         'D: a new release is one rollover; the book is kept')


class Switches(Fixture):
    def test_snapshot_off(self):
        self.spinner(FLEET_STATE_SNAPSHOT='0')
        self.wait('H: the spinner is up', lambda: (self.conf / 'logs/spinner.heartbeat').exists(), 10)
        time.sleep(2.5)
        self.assertFalse((self.conf / 'state').exists(), 'H: FLEET_STATE_SNAPSHOT=0 writes nothing')
        subs = self.tm('list-clients', '-F', '#{client_flags}')
        self.assertIn('control-mode', subs, 'H: the spinner still holds its transport')

    def test_compare_off(self):
        self.spinner(FLEET_STATE_COMPARE='0', FLEET_STATE_COMPARE_SECS='1', FLEET_STATE_FULL_SECS='4')
        self.equal('H: live with the comparator off')
        time.sleep(1.5)
        client = [line for line in self.tm('list-clients', '-F', '#{client_name}\t#{client_flags}').splitlines()
                  if 'control-mode' in line][0].split('\t')[0]
        self.tm('refresh-client', '-t', client, '-B', snap.SUB)
        self.tm('set-option', '-w', '-t', self.FLEET + ':w1', '@task_line', 'unseen')
        self.equal('H: the full read still repairs with the comparator off', seconds=10)
        self.assertFalse(self.state('compare.log').exists(), 'H: FLEET_STATE_COMPARE=0 compares nothing')
        self.assertEqual(self.book().get('comparisons'), '0')


class Protect(Fixture):
    def test_service_failure_is_not_the_spinners(self):
        (self.conf / 'state').write_text('not a directory')   # the service cannot make its directory
        self.tm('set-option', '-w', '-t', self.FLEET + ':w1', '@claude_state', 'needs')
        proc = self.spinner(SPIN_HB_SECS='1')
        self.wait('J: the spinner renders', lambda: self.tm('show-options', '-wqv', '-t', self.FLEET + ':w1', '@spin').strip() == '!', 10)
        log = self.conf / 'logs/state-service.log'
        self.wait('J: the failure is logged', log.exists, 5)
        first = (self.conf / 'logs/spinner.heartbeat').read_text()
        self.tm('set-option', '-w', '-t', self.FLEET + ':w1', '@claude_state', 'done')
        self.wait('J: the spinner goes on rendering', lambda: self.tm('show-options', '-wqv', '-t', self.FLEET + ':w1', '@spin').strip() == '✓', 10)
        self.wait('J: and stamping its heartbeat', lambda: (self.conf / 'logs/spinner.heartbeat').read_text() != first, 5)
        self.assertIsNone(proc.poll(), 'J: the spinner is alive')
        self.assertEqual(len(log.read_text().splitlines()), 1, 'J: logged once')
        self.assertEqual((self.conf / 'state').read_text(), 'not a directory')

    def test_pushed_value_never_reaches_the_parser(self):
        watch = module('render_watch', 'fleet-render-watch.py')
        read, write = os.pipe()
        control = object.__new__(watch.Control)
        control.buffer, control.block, control.block_id = b'', None, None
        control.replies, control.changed, control.clients_until = watch.collections.deque(), False, 9e18
        control.snap, control.snap_dirty, control.snap_open, control.snap_broken = ('%subscription-changed fleet-snap ', 'Eabc'), False, 0, False

        class Proc:
            stdout = os.fdopen(read, 'rb', buffering=0)
        control.proc = Proc()
        control.selector = watch.selectors.DefaultSelector()
        control.selector.register(control.proc.stdout, watch.selectors.EVENT_READ)
        os.write(write, b'%subscription-changed fleet-snap $0 @1 1 - : Sabc|x|line one\n%exit\n%begin 1 2 1\n%window-close @1\ntail|Eabc\n')
        control.pump(1)
        self.assertEqual((control.snap_dirty, control.changed, control.block, len(control.replies), control.snap_open),
                         (True, False, None, 0, 0), 'J: a pushed value\'s lines are the service\'s signal and nothing else')
        os.write(write, b'%subscription-changed fleet-snap $0 @1 1 - : Sabc|x|Eabc\n%window-add @2\n%begin 5 6 1\nreply\n%end 5 6 1\n')
        control.pump(1)
        self.assertEqual((control.changed, list(control.replies)), (True, [(True, 'reply', True)]),
                         'J: the protocol after a push is read as before')
        os.close(write)
        control.proc.stdout.close()
        control.selector.close()

    def test_parse_refuses_what_is_not_a_whole_read(self):
        row = NONCE + 'B' + ('\t' + NONCE).join(['@1'] + ['v'] * (len(snap.FIELDS) - 1)) + '\t' + NONCE + 'E'
        self.assertEqual(len(snap.parse(row, NONCE)), 1)
        multi = row.replace('\t' + NONCE + 'v', '\t' + NONCE + 'a\nb\tc', 1)
        self.assertEqual(snap.parse(multi, NONCE)[0][1], 'a\nb\tc', 'a value with a newline and a TAB is one value')
        for bad in ('', row + '\nstray', row[:-1], row + '\n' + row, row.replace('@1', 'x1', 1),
                    row.replace('\t' + NONCE + 'v', '', 1)):
            with self.assertRaises(ValueError):
                snap.parse(bad, NONCE)
        for value in (ODD, '', '\\n', '\\', 'a\\_b', '\x1f\x1f'):
            self.assertEqual(snap.unescape(snap.escape(value)), value)
            self.assertNotIn('\n', snap.escape(value))
            self.assertNotIn(snap.SEP, snap.escape(value))


AUDITED = r"""
import os, runpy, sys, time
# Every process this interpreter starts, as Python itself reports it (audit
# events): nothing is intercepted or re-run, so nothing here can recurse. A hard
# cap all the same — past 200 the process ends.
log = os.open(sys.argv[2], os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
count = [0]
def hook(event, args):
    if event in ('subprocess.Popen', 'os.fork', 'os.forkpty', 'os.posix_spawn', 'os.system', 'os.exec', 'os.spawn'):
        count[0] += 1
        if count[0] > 200:
            os._exit(97)
        argv = args[1] if event == 'subprocess.Popen' and len(args) > 1 else ''
        os.write(log, ('%.3f %s %s\n' % (time.time(), event, ' '.join(map(str, argv))[:120].replace('\n', ' '))).encode())
sys.addaudithook(hook)
sys.argv = [sys.argv[1]]
sys.path[0] = os.path.dirname(sys.argv[0])   # as `python3 <script>` would have it
runpy.run_path(sys.argv[0], run_name='__main__')
"""


class Cost(Fixture):
    def test_processes_the_service_starts(self):
        """M. exact, whatever else the host is doing: the spinner process reports
        every process it starts; the service's share is 0 a state change, 0 a
        comparison over the transport, 1 a full read."""
        runner, log = self.root / 'audited.py', self.root / 'spawned.log'
        runner.write_text(AUDITED)
        proc = subprocess.Popen([sys.executable, str(runner), str(BIN / 'tmux-spinner.py'), str(log)],
                                env=dict(self.env, FLEET_STATE_COMPARE_SECS='1', FLEET_STATE_FULL_SECS='7'),
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.procs.append(proc)
        self.equal('M: live')

        def spawned(since=0):
            return [line for line in log.read_text().splitlines() if float(line.split(' ', 1)[0]) >= since]
        self.wait('M: startup is over', lambda: len(spawned()) >= 2, 5)
        startup = spawned()
        self.assertEqual(len(startup), 2, 'M: startup is the transport and the lease read, as before: %s' % startup)
        mark = time.time()
        w1 = self.FLEET + ':w1'
        for burst in range(3):
            self.tm('source-file', '-', stdin=''.join("set-option -w -t %s @ctx_ts %d-%d\n" % (w1, burst, n) for n in range(200)))
            self.equal('M: burst %d' % burst)
        compared = int(self.book().get('comparisons', 0))
        self.wait('M: comparisons over the transport', lambda: int(self.book().get('comparisons', 0)) >= compared + 2
                  and 'kind=exec' not in self.state('compare.log').read_text(), 4)
        self.assertEqual(spawned(mark), [], 'M: 600 state changes and the comparisons over the transport started no process')
        self.wait('M: the full read', lambda: 'kind=exec result=ok' in self.state('compare.log').read_text(), 12)
        full = spawned(mark)
        self.assertEqual(len(full), 1, 'M: the full read is ONE process: %s' % full)
        self.assertIn('list-windows', full[0])
        self.assertIsNone(proc.poll(), 'M: the cap was not hit')
        print('ok M: 600 state changes 0 processes, %s comparisons over the transport 0, the full read 1 (tmux list-windows)'
              % (int(self.book()['comparisons']) - 1))


class Shadow(Fixture):
    # the writer, its transport, its host, the reader library and the release list
    ALLOWED = ('fleet_state_snapshot.py', 'fleet-state-snapshot.sh', 'tmux-spinner.py', 'fleet-render-watch.py',
               'fleet-install-apply.sh')
    # step 2: the readers that MAY take the table from the snapshot, each behind
    # its own switch, off by default (fleet-state-snapshot-readers-selftest.sh).
    # A third reader is added here in the PR that moves it — with its switch.
    READERS = {'tmux-dashboard-rows.sh': 'FLEET_STATE_READ_PANEL', 'fleet-control-read.sh': 'FLEET_STATE_READ_WORKERS'}

    def test_nothing_reads_the_snapshot(self):
        """No script but the writer, its tests and the switched readers names the snapshot."""
        root = BIN.parent
        found = []
        for directory in ('bin', 'hooks', 'shell', 'extras', 'commands', 'skills', 'conf', 'mod', 'plugins', 'launchd', 'systemd'):
            for path in (root / directory).rglob('*'):
                if not path.is_file() or path.name in self.ALLOWED or 'selftest' in path.name or path.stat().st_size > 4 << 20:
                    continue
                if directory == 'bin' and path.name in self.READERS:
                    continue
                # lists of names (settings, test costs) are not readers
                if path.suffix in ('.list', '.txt') or {'node_modules', 'dist', '__pycache__'} & set(path.parts):
                    continue
                try:
                    text = path.read_text(errors='replace')
                except OSError:
                    continue
                if re.search(r'fleet_state_snapshot|fleet-state-snapshot|FLEET_SNAP_|state/[^ ]*/snapshot', text):
                    found.append(str(path.relative_to(root)))
        self.assertEqual(found, [], 'K: nothing but the switched readers may read the snapshot')
        for name, switch in self.READERS.items():
            text = (BIN / name).read_text()
            # the library is sourced in ONE place, inside the test of the reader's
            # own switch (default 0): off, not a line of it runs and no file is opened
            sourced = [m.start() for m in re.finditer(r'^\s*\. "\$BIN/fleet-state-snapshot\.sh"', text, re.M)]
            self.assertEqual(len(sourced), 1, 'K: %s sources the reader library once' % name)
            guard = text.rfind('\n', 0, text.rfind('if [ ', 0, sourced[0])) + 1
            self.assertRegex(text[guard:sourced[0]], r'"\$\{%s:-0\}" = 1 \]' % switch,
                             'K: %s reads the snapshot only behind %s=1' % (name, switch))
        spinner = (BIN / 'tmux-spinner.py').read_text()
        self.assertNotIn('snapshot.load', spinner)
        self.assertNotRegex(spinner, r'self\.state\.(?!tick\(self\)|dropped\(name\)|close\(\))', 'K: the spinner only drives the service')

    def picture(self, switch):
        """What a fixture run leaves behind: every tmux option, every file."""
        for name, state, needs in (('a', 'working', ''), ('b', 'needs', 'ask'), ('c', 'done', ''), ('d', 'looping', '')):
            self.tm('new-window', '-d', '-t', self.FLEET + ':', '-n', name, 'sleep 600')
            self.tm('set-option', '-w', '-t', self.FLEET + ':' + name, '@claude_state', state)
            self.tm('set-option', '-w', '-t', self.FLEET + ':' + name, '@claude_needs', needs)
        proc = self.spinner(FLEET_STATE_SNAPSHOT=switch, SPIN_HB_SECS='1', FLEET_STATE_COMPARE_SECS='1', FLEET_STATE_FULL_SECS='3')
        self.wait('K: rendered', lambda: self.tm('show-options', '-wqv', '-t', self.FLEET + ':c', '@spin').strip() == '✓', 10)
        time.sleep(4)
        self.tm('set-option', '-w', '-t', self.FLEET + ':a', '@claude_state', 'done')
        self.tm('kill-window', '-t', self.FLEET + ':d')
        self.wait('K: rendered again', lambda: self.tm('show-options', '-wqv', '-t', self.FLEET + ':a', '@spin').strip() == '✓', 10)
        time.sleep(1.5)
        options = [self.tm('show-options', '-g'), self.tm('show-options', '-gw'), self.tm('show-options', '-s'),
                   self.tm('show-options', '-t', self.FLEET), self.tm('show-hooks', '-g')]
        for wid in self.tm('list-windows', '-t', self.FLEET, '-F', '#{window_id}').split():
            options.append(self.tm('display-message', '-p', '-t', wid, '#{window_name} #{window_index}') + self.tm('show-options', '-w', '-t', wid))
        proc.terminate()
        proc.wait(timeout=10)
        files = {}
        for path in sorted(self.conf.rglob('*')):
            rel = str(path.relative_to(self.conf))
            if path.is_file() and not rel.startswith('state/'):
                files[rel] = re.sub(r'\d+\.\d+|\d{5,}', 'T', path.read_text(errors='replace'))
        files.update((str(p.relative_to(self.root)), '') for p in sorted((self.root / 'tmp').rglob('*')) if p.is_file())
        state = sorted(p.name for p in (self.conf / 'state').rglob('*') if p.is_file()) if (self.conf / 'state').exists() else []
        self.tm('kill-server', check=False)
        shutil.rmtree(self.conf / 'state', ignore_errors=True)
        shutil.rmtree(self.conf / 'logs', ignore_errors=True)
        shutil.rmtree(self.conf / 'global', ignore_errors=True)
        return options, files, state

    def test_switch_on_and_off_leave_the_same_fleet(self):
        on = self.picture('1')
        time.sleep(.5)
        self.server()
        off = self.picture('0')
        self.assertEqual(on[2], ['compare.log', 'counters', 'snapshot', 'writer.lock'],
                         'K: on, the service wrote its three files beside its lock')
        self.assertEqual(off[2], [], 'K: off, none')
        self.assertEqual(on[0], off[0], 'K: every tmux option is the same with the switch on and off')
        self.assertEqual(on[1], off[1], 'K: every file outside state/ is the same with the switch on and off')
        print('ok K: %d option dumps and %d files identical with FLEET_STATE_SNAPSHOT on and off' % (len(on[0]), len(on[1])))


def driver(fleet, conf, fifo_in, fifo_out):
    """fleet-state-snapshot-procs-selftest.sh's helper: one resident process that
    makes changes and waits for the service, so the shell measuring the kernel's
    pid counter starts nothing itself. `change <n>` = n option changes through ONE
    tmux (source-file); `compare <kind>` = wait for the next comparison of that kind."""
    serial = 0
    log = Path(conf) / 'state' / fleet / 'compare.log'
    with open(fifo_in) as requests, open(fifo_out, 'w') as answers:
        for line in requests:
            words = line.split()
            end = time.time() + 40
            if words[0] == 'change':
                serial += 1
                last = 'v%d-%d' % (serial, int(words[1]) - 1)
                text = ''.join("set-option -w -t %s:%d @ctx_ts v%d-%d\n" % (fleet, n % 2, serial, n) for n in range(int(words[1]) - 1))
                text += "set-option -w -t %s:1 @ctx_ts %s\n" % (fleet, last)
                subprocess.run(['tmux', '-L', fleet, 'source-file', '-'], input=text, text=True, timeout=30, check=True)
                while time.time() < end:
                    rows, _ = snap.load(conf, fleet)
                    if rows and any(row['@ctx_ts'] == last for row in rows):
                        break
                    time.sleep(.02)
            elif words[0] == 'compare':
                want = 'kind=%s result=ok' % words[1]
                seen = log.read_text().count(want) if log.exists() else 0
                while time.time() < end and (log.read_text().count(want) if log.exists() else 0) <= seen:
                    time.sleep(.02)
            elif words[0] == 'idle':
                time.sleep(float(words[1]))
            answers.write('done\n' if time.time() < end else 'timeout\n')
            answers.flush()


if __name__ == '__main__':
    if len(sys.argv) > 1 and sys.argv[1] == '--driver':
        driver(*sys.argv[2:6])
        sys.exit(0)
    unittest.main(verbosity=2)
