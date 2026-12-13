#!/usr/bin/env python3
"""fleet-view-peer-link.py — the peer-window rig's ONE link (bin/fleet-view-peer-rig.sh
pr_link): what ssh multiplexing over one TCP stream does to a channel's screen.

    fleet-view-peer-link.py <rig dir> <cmd…>

Runs <cmd> on a pty of its own (it is a `-tt` channel: the far end's tmux client
needs a terminal), passes the caller's keys straight in, and sends <cmd>'s output
back across a link EVERY channel of the rig shares: FIFO, `<bytes/s>` from
<rig dir>/link.bps, each channel holding up to `<window>` bytes queued on it (an ssh
channel's window). A chunk leaves at the link's next free moment after every byte
queued before it — so a quiet channel's echo waits behind a busy channel's backlog,
the head-of-line blocking the live link showed (2.7–5.4 s an echo at ~190 ms RTT).
The link's clock is <rig dir>/link.clock, under an flock. No network: a test seam.
"""
import collections
import fcntl
import os
import pty
import signal
import struct
import sys
import termios
import threading
import time
import tty


def main(argv):
    if len(argv) < 2:
        sys.stderr.write("usage: fleet-view-peer-link.py <rig dir> <cmd…>\n")
        return 2
    rig, cmd = argv[0], argv[1:]
    try:
        f = open(os.path.join(rig, "link.bps")).read().split()
        bps, win = float(f[0]), int(f[1]) if len(f) > 1 else 65536
    except (OSError, ValueError, IndexError):
        os.execvp(cmd[0], cmd)
    clock = os.path.join(rig, "link.clock")

    pid, fd = pty.fork()
    if pid == 0:
        os.execvp(cmd[0], cmd)

    def winsz(*_):
        try:
            fcntl.ioctl(fd, termios.TIOCSWINSZ, fcntl.ioctl(0, termios.TIOCGWINSZ, struct.pack("HHHH", 0, 0, 0, 0)))
            os.kill(pid, signal.SIGWINCH)
        except OSError:
            pass
    winsz()
    signal.signal(signal.SIGWINCH, winsz)
    saved = None
    if os.isatty(0):
        saved = termios.tcgetattr(0)
        tty.setraw(0)

    def slot(n):
        """When n bytes queued now leave the link: after everything queued before."""
        with open(clock, "a+") as c:
            fcntl.flock(c, fcntl.LOCK_EX)
            c.seek(0)
            try:
                free = float(c.read() or 0)
            except ValueError:
                free = 0.0
            end = max(time.time(), free) + n / bps
            c.seek(0)
            c.truncate()
            c.write(repr(end))
        return end

    q = collections.deque()
    cv = threading.Condition()
    st = {"held": 0, "eof": False}

    def reader():
        while True:
            with cv:
                while st["held"] >= win:
                    cv.wait()
            try:
                data = os.read(fd, 4096)
            except OSError:
                data = b""
            with cv:
                if not data:
                    st["eof"] = True
                    cv.notify_all()
                    return
                q.append((slot(len(data)), data))
                st["held"] += len(data)
                cv.notify_all()

    def keys():
        while True:
            try:
                data = os.read(0, 4096)
            except OSError:
                return
            if not data:
                return
            try:
                os.write(fd, data)
            except OSError:
                return

    threading.Thread(target=reader, daemon=True).start()
    threading.Thread(target=keys, daemon=True).start()
    try:
        while True:
            with cv:
                while not q and not st["eof"]:
                    cv.wait()
                if not q:
                    break
                end, data = q[0]
            time.sleep(max(0.0, end - time.time()))
            try:
                out = data
                while out:
                    out = out[os.write(1, out):]
            except OSError:
                break
            with cv:
                q.popleft()
                st["held"] -= len(data)
                cv.notify_all()
    finally:
        if saved is not None:
            termios.tcsetattr(0, termios.TCSADRAIN, saved)
    try:
        _, status = os.waitpid(pid, 0)
    except ChildProcessError:
        return 0
    return os.WEXITSTATUS(status) if os.WIFEXITED(status) else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
