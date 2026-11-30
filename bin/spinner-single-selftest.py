#!/usr/bin/env python3
# selftest-part-of: tmux-spinner.sh tmux-spinner.py fleet-render-watch.py fleet_state_snapshot.py
# selftest-entry  (run-selftests.sh runs this file by its shebang; T525)
"""One resident spinner a login, one writer a fleet's snapshot, no marker of a dead client.

A node daemon's book of what it started dies with it (the root core restarts at
every release that brings new core code; a daemon can be killed): the spinner it
ran lives on as an orphan, and the next start put a second one beside it — a
second control client, a second park-timer sweep, a second writer of
state/<fleet>/snapshot. BREAK-IT spinner-orphan-beside-new, state-second-writer,
render-marker-stale.

The real spinner (bin/tmux-spinner.sh → bin/tmux-spinner.py) on a tmux socket
directory, HOME and FLEET_CONF_DIR of this test's own; the lease seam is
offline. Every process signalled here is one this test started.

  A  managed: a spinner whose parent died keeps serving until the next one is
     started, then gives way by itself — one control client, one marker, the
     new process the snapshot's writer
  B  managed: a start beside a HEALTHY spinner (its parent alive) does not end
     it — the newcomer exits 75, the holder goes on, no claim is left behind
  C  unmanaged: two spinners run side by side as they always could — and only
     one writes the snapshot; when it stops the other takes over
  D  a marker of a client process that is gone is removed by the next transport
     on that socket; a live one's stays
  E  in one process: a second Fleet for the same state directory is refused
     before it touches a file
"""
import importlib.util
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time

BIN = Path(__file__).absolute().parent
LABEL = 'spsingle'
LAUNCH = ('import os, subprocess, sys, time\n'
          'p = subprocess.Popen(sys.argv[2:], stdout=subprocess.DEVNULL, stderr=open(sys.argv[1], "ab"),\n'
          '                     start_new_session=True)\n'
          'print(p.pid, flush=True)\n'
          'time.sleep(600)\n')


def until(fn, seconds=10, what='condition'):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        value = fn()
        if value:
            return value
        time.sleep(.05)
    raise AssertionError('%s: not within %ss' % (what, seconds))


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except OSError:
        return True


def main():
    tmux = shutil.which('tmux')
    if not tmux:
        print('selftest: tmux not installed — SKIP', file=sys.stderr)
        return 0
    started = []      # every pid this test started, for the teardown
    with tempfile.TemporaryDirectory(prefix='spsingle.', dir='/tmp') as tmp:
        root = Path(tmp).resolve()
        for name in ('bin', 'home', 'tmp', 'sock'):
            (root / name).mkdir()
        for source in BIN.iterdir():
            if source.is_file() and source.name not in ('fleet-client-where.sh', 'fleet-daemon-watch.sh'):
                (root / 'bin' / source.name).symlink_to(source)
        (root / 'bin/fleet-client-where.sh').write_text('#!/bin/sh\nprintf \'{"state":"none"}\\n\'\n')
        base = {k: v for k, v in os.environ.items()
                if not k.startswith(('FLEET_', 'SPIN_', 'STUCK_', 'CCQUOTA_')) and k not in ('TMUX', 'TMUX_PANE')}
        base.update(HOME=str(root / 'home'), TMUX_TMPDIR=str(root / 'sock'), TMPDIR=str(root / 'tmp'),
                    PYTHONDONTWRITEBYTECODE='1', FLEET_ALLOW_TMUX_DESTROY='1')

        def tm(*args):
            return subprocess.run([tmux, '-L', LABEL, *args], env=base, text=True, capture_output=True, timeout=10).stdout

        def conf(name):
            path = root / name
            (path / 'fleets' / LABEL).mkdir(parents=True, exist_ok=True)
            (path / 'fleets' / LABEL / 'conf').touch()
            return path

        def env_for(cdir, managed):
            env = dict(base, FLEET_CONF_DIR=str(cdir))
            if managed:
                env['FLEET_NODE_ACCOUNT'] = 'alice'
            return env

        def spin(cdir, managed, orphanable=False):
            """→ (spinner pid, its launcher or None, its Popen or None)."""
            argv = ['/bin/sh', str(root / 'bin/tmux-spinner.sh')]
            err = str(root / ('spin-%s.err' % len(started)))
            if orphanable:
                launcher = subprocess.Popen([sys.executable, '-c', LAUNCH, err, *argv], env=env_for(cdir, managed),
                                            stdout=subprocess.PIPE, text=True)
                started.append(launcher.pid)
                pid = int(launcher.stdout.readline())
                started.append(pid)
                return pid, launcher, None
            proc = subprocess.Popen(argv, env=env_for(cdir, managed), stdout=subprocess.DEVNULL, stderr=open(err, 'ab'))
            started.append(proc.pid)
            return proc.pid, None, proc

        def clients():
            return [line.split()[0] for line in tm('list-clients', '-F', '#{client_pid} #{client_flags}').splitlines()
                    if 'control-mode' in line]

        def markers():
            return sorted(p.name for p in (root / 'sock').glob('*/' + LABEL + '.render-*'))

        def writer(cdir):
            try:
                head = (cdir / 'state' / LABEL / 'snapshot').read_text(errors='replace').split('\nrows\n', 1)[0]
            except OSError:
                return None
            fields = dict(line.partition(' ')[::2] for line in head.splitlines())
            return int(fields['writer']) if fields.get('status') == 'live' and fields.get('writer', '').isdigit() else None

        def stop(pid, proc=None):
            if alive(pid):
                os.kill(pid, signal.SIGTERM)
            if proc is not None:
                proc.wait(timeout=10)
            else:
                until(lambda: not alive(pid), 10, 'pid %s gone after TERM' % pid)

        sys.path.insert(0, str(BIN))
        spec = importlib.util.spec_from_file_location('snap_single', BIN / 'fleet_state_snapshot.py')
        snap = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(snap)

        def reader(cdir):
            """What a reader makes of the snapshot (its staleness rule: whole, live,
            fresh, the `writer` pid alive): 'live' or the reason it reads tmux itself."""
            rows, why = snap.load(cdir, LABEL)
            return 'live' if rows else why

        try:
            tm('-f', '/dev/null', 'new-session', '-d', '-s', LABEL, '-n', 'work', 'sleep 600')
            tm('set-window-option', '-t', '@0', '@claude_state', 'working')
            assert tm('list-windows', '-F', '#{window_id}').strip() == '@0', 'no tmux server of our own'

            def legs_ab():
                # ---- A: an orphan gives way to the next start --------------------------
                ca = conf('conf-a')
                one, launcher, _ = spin(ca, managed=True, orphanable=True)
                until(lambda: writer(ca) == one, 15, 'A: the first spinner is the snapshot writer')
                assert len(clients()) == 1, 'A: one control client to begin with: %s' % clients()
                launcher.kill()
                launcher.wait()
                time.sleep(1.5)
                assert alive(one), 'A: an orphan with no successor must keep serving (park timers, wakes)'
                assert reader(ca) == 'live' and writer(ca) == one, 'A: the orphan still serving, a reader is told so: %s' % reader(ca)
                two, _, two_proc = spin(ca, managed=True)
                until(lambda: not alive(one), 10, 'A: the orphaned spinner gave way to the new one')
                until(lambda: writer(ca) == two, 15, 'A: the new spinner is the snapshot writer')
                assert reader(ca) == 'live', 'A: after the handover the writer line names a live process: %s' % reader(ca)
                until(lambda: len(clients()) == 1, 5, 'A: one control client again')
                assert len(markers()) == 1, 'A: one marker — the live transport\'s: %s' % markers()
                assert two_proc.poll() is None, 'A: the new spinner is running'
                print('ok   A: managed — an orphaned spinner serves until the next start, then gives way: one client, one marker, one writer')

                # ---- B: a healthy one is never ended by a newcomer -----------------------
                three, _, three_proc = spin(ca, managed=True)
                rc = three_proc.wait(timeout=25)
                assert rc == 75, 'B: a start beside a healthy spinner exits 75, got %s' % rc
                assert two_proc.poll() is None, 'B: the newcomer ended a healthy spinner its parent still owns'
                assert writer(ca) == two and len(clients()) == 1, 'B: the holder goes on: writer %s clients %s' % (writer(ca), clients())
                assert reader(ca) == 'live', 'B: the newcomer that left wrote nothing over the holder\'s snapshot: %s' % reader(ca)
                assert not (ca / 'logs' / 'spinner.claim').exists(), 'B: a claim nobody stands behind was left'
                said = (root / ('spin-%s.err' % (len(started) - 1))).read_text()
                assert 'another spinner' in said, 'B: the newcomer did not say why it left: %s' % said
                stop(two, two_proc)
                until(lambda: not clients(), 5, 'B: the transport went with its spinner')
                assert not markers(), 'B: a clean stop leaves no marker: %s' % markers()
                print('ok   B: managed — a start beside a healthy spinner leaves (rc 75) and ends nothing')


            def leg_d():
                # ---- D: a dead client's marker -------------------------------------------
                sock = next((root / 'sock').glob('*/' + LABEL))
                gone = subprocess.Popen(['true'])
                gone.wait()
                dead, mine = Path('%s.render-%s' % (sock, gone.pid)), Path('%s.render-%s' % (sock, os.getpid()))
                for marker in (dead, mine):
                    marker.write_text(json.dumps(dict(pid=str(gone.pid), created='1', socket=[0, 0])))
                cd = conf('conf-d')
                pid, _, proc = spin(cd, managed=False)
                try:
                    until(lambda: writer(cd) == pid, 15, 'D: the spinner attached')
                    assert not dead.exists(), 'D: the marker of a client process that is gone is still there'
                    assert mine.exists(), 'D: a live process\'s marker was removed'
                finally:
                    mine.unlink(missing_ok=True)
                    dead.unlink(missing_ok=True)
                stop(pid, proc)
                until(lambda: not clients(), 5, 'D: the transport went with its spinner')
                print('ok   D: a marker whose client process is gone is removed by the next transport; a live one\'s stays')

            def leg_c():
                # ---- C: unmanaged — two spinners, one writer -------------------------------
                cc = conf('conf-c')
                first, _, first_proc = spin(cc, managed=False)
                until(lambda: writer(cc) == first, 15, 'C: the first spinner writes the snapshot')
                starts = (cc / 'state' / LABEL / 'counters').read_text()
                second, _, second_proc = spin(cc, managed=False)
                until(lambda: len(clients()) == 2, 10, 'C: unmanaged, both spinners attach as they always did')
                seen = set()
                end = time.monotonic() + 7      # more than one heartbeat (5 s) of each
                while time.monotonic() < end:
                    seen.add(writer(cc))
                    time.sleep(.05)
                assert seen == {first}, 'C: two writers of one snapshot: %s (first %s, second %s)' % (seen, first, second)
                assert first_proc.poll() is None and second_proc.poll() is None, 'C: unmanaged, neither ends the other'
                now = (cc / 'state' / LABEL / 'counters').read_text()
                assert [l for l in now.splitlines() if l.startswith('starts ')] == \
                       [l for l in starts.splitlines() if l.startswith('starts ')], 'C: the second process wrote the counters'
                log = (cc / 'logs' / 'state-service.log').read_text()
                assert 'another process writes' in log, 'C: the second service did not say it stands by: %s' % log
                assert reader(cc) == 'live', 'C: with a second spinner standing by, the writer line is the live writer\'s: %s' % reader(cc)
                # the writer killed outright: its snapshot still says live — a reader is
                # told at once by the pid, never served the dead process's table
                first_proc.kill()
                first_proc.wait()
                said = reader(cc)
                assert said in ('writer', 'live'), 'C: the writer killed: %s' % said
                assert said == 'writer' or writer(cc) == second, 'C: a live snapshot naming the killed writer'
                until(lambda: writer(cc) == second, 15, 'C: the writer gone, the other took over')
                assert reader(cc) == 'live', 'C: the stand-by is the writer now and says so truthfully: %s' % reader(cc)
                book = dict(l.partition(' ')[::2] for l in (cc / 'state' / LABEL / 'counters').read_text().splitlines())
                was = dict(l.partition(' ')[::2] for l in starts.splitlines())
                assert int(book['starts']) == int(was['starts']) + 1, 'C: the takeover is one start in the same book'
                assert book['last_mismatch'] == was['last_mismatch'], 'C: the takeover kept what the comparator had found'
                stop(second, second_proc)
                assert reader(cc) == 'down', 'C: the last writer stopped: the snapshot says down, %s' % reader(cc)
                print('ok   C: unmanaged — two spinners side by side, ONE writer of the snapshot; the other takes over when it stops')

            def leg_e():
                # ---- E: in one process ------------------------------------------------------
                ce = conf('conf-e')
                holder = snap.Fleet(ce, LABEL, 0)
                book = (ce / 'state' / LABEL / 'counters').read_text()
                (ce / 'state' / LABEL / 'snapshot.123.tmp').write_text('half a write of the holder')
                try:
                    snap.Fleet(ce, LABEL, 0)
                except snap.Held:
                    pass
                else:
                    raise AssertionError('E: a second Fleet for the same directory was not refused')
                assert (ce / 'state' / LABEL / 'counters').read_text() == book, 'E: the refused one wrote the counters'
                assert (ce / 'state' / LABEL / 'snapshot.123.tmp').exists(), 'E: the refused one removed the writer\'s temp file'
                holder.release()
                again = snap.Fleet(ce, LABEL, 0)
                assert again.book['starts'] == 2, 'E: released, the next one is the writer'
                again.release()
                print('ok   E: a second writer for one state directory is refused before it touches a file')

            failed = []
            for leg in (legs_ab, leg_c, leg_d, leg_e):
                try:
                    leg()
                except Exception as exc:  # noqa: BLE001 — every leg is run and said
                    failed.append(leg.__name__)
                    print('FAIL: spinner-single-selftest.py: %s: %s: %s' % (leg.__name__, type(exc).__name__, exc),
                          file=sys.stderr, flush=True)
                    # the next leg starts from a server with no spinner of an earlier one on it
                    for pid in reversed(started):
                        if alive(pid):
                            try:
                                os.kill(pid, signal.SIGKILL)
                            except OSError:
                                pass
                    until(lambda: not clients(), 10, 'an earlier leg\'s transports gone')
                    for marker in (root / 'sock').glob('*/' + LABEL + '.render-*'):
                        marker.unlink(missing_ok=True)
            if failed:
                return 1
        finally:
            for pid in reversed(started):
                if alive(pid):
                    try:
                        os.kill(pid, signal.SIGKILL)
                    except OSError:
                        pass
            subprocess.run([tmux, '-L', LABEL, 'kill-server'], env=base, capture_output=True, timeout=10)
    print('PASS spinner-single-selftest: A B C D E')
    return 0


if __name__ == '__main__':
    sys.exit(main())
