#!/usr/bin/env python3
"""fleet-detach.py <cmd> [args…] — run <cmd> detached: a session of its own, SIGHUP ignored.

What `nohup` was for, minus nohup. macOS's nohup(1) first detaches from the
console through launchd and EXITS when it cannot ("nohup: can't detach from
console: No such process") — which is every time under a LaunchDaemon: the node
daemon's ticks (diskguard, the collector, reconcile) and every pane of a tmux
server that daemon (re)started. So `nohup x &` there never ran x: the cache
reclaim never ran on a managed machine (all of diskguard/cache-reclaim.log was
that line), nor the --now reap watcher (logs/reap-now.log).

This does the two things that matter and nothing that needs a console:
setsid(2) — out of the caller's process group and session, so a launchd job's
end (which kills its group) and a closed pane's SIGHUP cannot reach it — and
SIG_IGN on SIGHUP, then exec. A caller that is already a process-group leader
cannot setsid; then it forks once and the child does (the parent exits 0).

The caller still backgrounds it and owns the stdio:
    ( cd / && python3 "$BIN/fleet-detach.py" cmd args </dev/null >>log 2>&1 & )
Exit 2 with no command, 127 when <cmd> cannot be executed.
"""
import os
import signal
import sys


def main(argv):
    if len(argv) < 2:
        sys.stderr.write("usage: fleet-detach.py <cmd> [args…]\n")
        return 2
    try:
        os.setsid()
    except OSError:
        # a process-group leader (a job-control shell made us one): fork, the
        # child is not a leader and can start the session.
        if os.fork():
            os._exit(0)
        try:
            os.setsid()
        except OSError:
            pass
    signal.signal(signal.SIGHUP, signal.SIG_IGN)
    try:
        os.execvp(argv[1], argv[1:])
    except OSError as exc:
        sys.stderr.write("fleet-detach: %s: %s\n" % (argv[1], exc.strerror))
        return 127
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
