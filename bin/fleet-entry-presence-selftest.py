#!/usr/bin/env python3
# selftest-entry
"""fleet-entry-presence-selftest.py — a person at a plain ssh shell on their pod
is somebody there (BREAK-IT pod-sleep-under-ssh-shell).

A person's pod is put to sleep when its census sees nobody, and the census saw
tmux clients only: a login shell or `ssh <pod> <command>` was nobody. On a pod
(FLEET_USER_POD=1) bin/fleet-entry.sh now starts a keeper beside those two roads
that leaves $FLEET_CONF_DIR/shells/<start>-<pid> for bin/fleet_control.py
`pod_shells` (its half: bin/pod-census-input-selftest.py).

bin/fleet-entry.sh runs here directly, as sshd runs it (no sshd): under a pty
for a terminal arrival, on pipes for one without. Every arrival has its own
HOME, conf dir and its own link to the entry, so its keeper is told apart by
path. The keeper's period is FLEET_POD_SHELL_KEEP_SECS=1 unless a leg says.

  shell        LC_FLEET_ENTRY=shell, a terminal: one record (kind shell, tty 1, the
               session's pid, 0600 in a 0700 dir) · the shell is what it was — its
               pid the arrival's (the exec stayed an exec), `-sh`, a terminal, no
               child it did not start, the same first screen as off a pod · ^C ^Z ^\\
               at the prompt pass the keeper by · `exit 5` is exit 5 · the record
               and the keeper are gone after it
  output       nothing typed for 9 s, then a background job prints: `active` did
               not move while the prompt sat there, and moves with the output (the
               tty's mtime)
  input        9 s, then a line read with the echo off and nothing printed:
               `active` moves with the input (the tty's atime)
  command      `ssh pod 'cat; exit 7'` on pipes: kind command, tty 0, active = at
               (alive is active) · stdin reaches it, its stdout comes back, exit 7
  returns      the keeper holds none of the command's pipes: with a 30 s period
               `sleep 8; echo out` is back when it ends, not when the keeper looks
  command-tty  `ssh -t pod cmd`: kind command, tty 1, its exit status
  shell-notty  `ssh -T pod`: kind shell, tty 0
  killed       the shell is SIGKILLed: the record still goes (the keeper watches
               the pid; no trap is involved)
  view         a terminal, no command ⇒ the 看台: no record, no keeper
  view-command the 看台 arriving as a command (`attach --thin`): no record
  view-crash   the 看台 broke ⇒ the login shell: that shell has its record
  sftp         an sftp-server command: kind command
  not-a-pod    FLEET_USER_POD unset: no directory, no keeper — shell and command
  unwritable   `shells` cannot be made: the login is what it was (same screen,
               exit 5), and no keeper stays behind

Linux moves a tty's times in steps of 8 s, hence the 9 s waits; the two legs run
beside the others. python3 / ps absent → SKIP (exit 0). Exit 0 = pass."""
import concurrent.futures
import glob
import json
import os
import pty
import select
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time

BIN = os.path.dirname(os.path.abspath(__file__))
ENTRY = os.path.join(BIN, "fleet-entry.sh")
WORK = None
QUIET = 9   # past the 8 s step Linux moves a tty's atime / mtime in


class Miss(Exception):
    pass


def need(cond, what):
    if not cond:
        raise Miss(what)


def until(fn, secs, step=0.1):
    end = time.time() + secs
    while True:
        got = fn()
        if got or time.time() >= end:
            return got
        time.sleep(step)


def procs():
    out = subprocess.run(["ps", "-A", "-o", "pid=", "-o", "ppid=", "-o", "args="], stdout=subprocess.PIPE,
                         stderr=subprocess.DEVNULL, universal_newlines=True, timeout=20).stdout
    rows = []
    for line in out.splitlines():
        cols = line.split(None, 2)
        if len(cols) >= 2 and cols[0].isdigit() and cols[1].isdigit():
            rows.append((int(cols[0]), int(cols[1]), cols[2] if len(cols) > 2 else ""))
    return rows


class Arrival:
    """One connection as sshd hands it to the entry."""

    def __init__(self, name, pod=True, tty=True, cmd=None, asked=True, every="1", view=None):
        self.home = os.path.join(WORK, name)
        self.conf = os.path.join(self.home, "conf")
        self.entry = os.path.join(self.home, "bin", "fleet-entry.sh")
        os.makedirs(os.path.dirname(self.entry))
        os.symlink(ENTRY, self.entry)
        self.tty, self.buf, self.fd, self.proc, self.rc = tty, b"", None, None, None
        self.env = {"HOME": self.home, "PATH": os.environ.get("PATH", "/usr/bin:/bin"), "SHELL": "/bin/sh",
                    "FLEET_CONF_DIR": self.conf, "SSH_CONNECTION": "192.0.2.9 5 192.0.2.1 22022",
                    "FLEET_POD_SHELL_KEEP_SECS": every}
        if pod:
            self.env["FLEET_USER_POD"] = "1"
        if cmd is not None:
            self.env["SSH_ORIGINAL_COMMAND"] = cmd
        if asked and cmd is None and tty:
            self.env["LC_FLEET_ENTRY"] = "shell"
        if view is not None:   # the 看台's stand-in
            path = os.path.join(self.home, "view.sh")
            with open(path, "w") as f:
                f.write(view)
            self.env["FLEET_ENTRY_VIEW"] = path

    def start(self):
        self.t0 = time.time()
        if not self.tty:
            self.proc = subprocess.Popen(["bash", self.entry], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                         stderr=subprocess.PIPE, env=self.env, start_new_session=True)
            self.pid = self.proc.pid
            return self
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            try:
                env = dict(self.env, SSH_TTY=os.ttyname(0))
                with open(os.path.join(self.home, "tty"), "w") as f:
                    f.write(env["SSH_TTY"])
                os.execve(shutil.which("bash") or "/bin/bash", ["bash", self.entry], env)
            finally:
                os._exit(127)
        return self

    @property
    def slave(self):
        """The terminal's own name, as sshd's SSH_TTY says it."""
        try:
            with open(os.path.join(self.home, "tty")) as f:
                return f.read()
        except OSError:
            return ""

    # -- a terminal arrival
    def drain(self, secs):
        end = time.time() + secs
        while time.time() < end:
            if select.select([self.fd], [], [], 0.05)[0]:
                try:
                    data = os.read(self.fd, 65536)
                except OSError:
                    return False
                if not data:
                    return False
                self.buf += data
        return True

    def expect(self, word, secs=10):
        end = time.time() + secs
        while word.encode() not in self.buf and time.time() < end:
            if not self.drain(0.1):
                break
        need(word.encode() in self.buf, "never saw %r on the terminal: %r" % (word, self.buf[-300:]))

    def greeted(self, secs=10):
        """What the session printed by itself, once it has said something and
        gone quiet: the first screen, before anything is typed."""
        end = time.time() + secs
        while time.time() < end:
            had = len(self.buf)
            self.drain(0.7)
            if self.buf and len(self.buf) == had:
                break
        return self.buf

    def send(self, text):
        os.write(self.fd, text if isinstance(text, bytes) else text.encode())

    def mark(self, n):
        """Type a command and wait for what only its OUTPUT spells."""
        self.send("echo M-$((%d+1))\n" % n)
        self.expect("M-%d" % (n + 1))

    def wait(self, secs=10):
        """The session's exit status, the terminal drained all along (macOS holds
        an exit until its tty's output is read)."""
        end = time.time() + secs
        while time.time() < end:
            self.drain(0.05)
            pid, st = os.waitpid(self.pid, os.WNOHANG)
            if pid:
                self.rc = os.WEXITSTATUS(st) if os.WIFEXITED(st) else -os.WTERMSIG(st)
                return self.rc
        raise Miss("the session never ended: %r" % self.buf[-300:])

    # -- its record and its keeper
    def records(self):
        out = []
        for path in sorted(glob.glob(os.path.join(self.conf, "shells", "*"))):
            try:
                with open(path) as f:
                    out.append(json.loads(f.read()))
            except (OSError, ValueError):
                pass   # between the keeper's two renames
        return out

    def record(self, secs=6):
        got = until(self.records, secs)
        need(got, "no record in %s within %d s" % (os.path.join(self.conf, "shells"), secs))
        need(len(got) == 1, "one session, %d records: %r" % (len(got), got))
        return got[0]

    def files(self):
        try:
            return sorted(os.listdir(os.path.join(self.conf, "shells")))
        except OSError:
            return None

    def keepers(self):
        """This arrival's keepers: the entry's forks that are not the session and
        not a moment's `$(…)` of the session or of a keeper."""
        mine = [(pid, ppid) for pid, ppid, args in procs() if self.entry in args and pid != self.pid]
        pids = {pid for pid, _ in mine} | {self.pid}
        return [(pid, ppid) for pid, ppid in mine if ppid not in pids]

    def gone(self, secs=8):
        left = until(lambda: not self.files() and not self.keepers(), secs)
        need(left, "after the session: records %r, keepers %r" % (self.files(), self.keepers()))

    def close(self):
        for pid, _ in self.keepers():
            try:
                os.kill(pid, signal.SIGKILL)
            except OSError:
                pass
        if self.proc is not None:
            if self.proc.poll() is None:
                self.proc.kill()
            for pipe in (self.proc.stdin, self.proc.stdout, self.proc.stderr):
                try:
                    pipe.close()
                except (OSError, ValueError, AttributeError):
                    pass
            self.proc.wait()
        elif self.fd is not None:
            if self.rc is None:
                try:
                    os.kill(self.pid, signal.SIGKILL)
                    os.waitpid(self.pid, 0)
                except OSError:
                    pass
            try:
                os.close(self.fd)
            except OSError:
                pass


def shape(rec, a, kind, tty, every=1):
    need(rec.get("v") == 1 and rec.get("kind") == kind and rec.get("tty") == tty and rec.get("every") == every,
         "the record is not a %s (tty %d, every %d): %r" % (kind, tty, every, rec))
    need(rec.get("pid") == a.pid, "the record names pid %r, the session is %d" % (rec.get("pid"), a.pid))
    need(all(type(rec.get(k)) is int for k in ("start", "at", "active")), "start · at · active are not seconds: %r" % rec)
    need(a.t0 - 2 <= rec["start"] <= rec["at"] <= time.time() + 1, "start / at are not this session's: %r" % rec)
    need(rec["active"] <= rec["at"], "active is after the write: %r" % rec)


def leg_shell():
    plain = Arrival("shell-plain", pod=False).start()
    a = Arrival("shell").start()
    try:
        need(a.greeted() == plain.greeted(),
             "the first screen differs from a login off a pod: %r / %r" % (a.buf, plain.buf))
        a.mark(1)
        rec = a.record()
        shape(rec, a, "shell", 1)
        need(rec["active"] >= a.t0 - 9, "active is older than the session: %r" % rec)
        d = os.path.join(a.conf, "shells")
        mode = stat.S_IMODE(os.stat(os.path.join(d, a.files()[0])).st_mode)
        need(mode == 0o600 and stat.S_IMODE(os.stat(d).st_mode) == 0o700, "the record is %o in a %o directory" % (
            mode, stat.S_IMODE(os.stat(d).st_mode)))
        need(a.files() == ["%d-%d" % (rec["start"], a.pid)], "the directory holds %r" % a.files())
        a.send("[ -t 0 ] && [ -t 1 ] && [ -t 2 ] && T=yes; echo PID=$$ NAME=$0 TTY=$(tty) T=$T END\n")
        a.expect(" END\r")
        said = a.buf.split(b"PID=")[-1].decode("utf-8", "replace")
        need(said.startswith("%d NAME=-sh TTY=" % a.pid), "the shell is not the arrival's own process, as `-sh`: %r" % said)
        need(" T=yes END" in said and "not a tty" not in said, "the shell lost its terminal: %r" % said)
        if a.slave:
            need("TTY=%s " % a.slave in said, "the shell's terminal is not the arrival's %s: %r" % (a.slave, said))
        kids = until(lambda: not [p for p, pp, _ in procs() if pp == a.pid], 3)
        need(kids, "the shell has a child it did not start: %r" % [r for r in procs() if r[1] == a.pid])
        need(len(a.keepers()) == 1, "one keeper beside the shell — got %r" % a.keepers())
        a.send(b"\x03"); a.drain(0.3)
        a.send(b"\x1a"); a.drain(0.3)
        a.send(b"\x1c"); a.drain(0.3)
        a.mark(5)
        at = a.record()["at"]
        need(until(lambda: a.record()["at"] > at, 5), "^C ^Z ^\\ at the prompt stopped the keeper")
        a.send("exit 5\n")
        need(a.wait() == 5, "`exit 5` came back as %r" % a.rc)
        a.gone()
        return "一条记录（shell · tty · 会话自己的 pid · 0600），shell 还是原来那个（pid、-sh、终端、没有多出来的子进程、首屏一字不差），^C ^Z ^\\ 不碰看守，exit 5 = 5，结束后记录和看守都没了"
    finally:
        a.close()
        plain.close()


def tty_times(a):
    st = os.stat(a.slave)
    return int(st.st_atime), int(st.st_mtime)


def leg_output():
    a = Arrival("output").start()
    try:
        a.mark(1)
        a.send("(sleep %d; echo OUT-$((1+1))) &\n" % QUIET)
        typed = time.time()
        a.drain(2.5)
        before = a.record()
        times0 = tty_times(a) if a.slave else None
        a.drain(QUIET - 4)
        idle = a.record()
        need(idle["at"] > before["at"], "the keeper stopped writing: %r" % idle)
        need(idle["active"] == before["active"],
             "nothing typed, nothing printed, and active moved: %r → %r" % (before, idle))
        a.expect("OUT-2", QUIET + 6)
        out = time.time()
        need(until(lambda: a.record()["active"] >= int(out) - 1, 5),
             "a job printed at %d and active stayed %r (typed at %d)" % (out, a.record(), typed))
        said = ""
        if times0:
            times1 = tty_times(a)
            need(times1[1] > times0[1], "the tty's mtime did not move with the output: %r → %r" % (times0, times1))
            said = "（tty：mtime +%d 秒，atime +%d 秒）" % (times1[1] - times0[1], times1[0] - times0[0])
        a.send("exit 0\n")
        a.wait()
        return "提示符空着时 active 不动，后台任务一打印就动" + said
    finally:
        a.close()


def leg_input():
    a = Arrival("input").start()
    try:
        a.mark(1)
        a.send("stty -echo; cat > /dev/null; stty echo\n")
        a.drain(2.5)
        before = a.record()
        times0 = tty_times(a) if a.slave else None
        a.drain(QUIET)
        need(a.record()["active"] == before["active"], "nothing typed and active moved: %r → %r" % (before, a.record()))
        typed = time.time()
        a.send("typed with no echo\n")
        need(until(lambda: a.record()["active"] >= int(typed) - 1, 5),
             "a line was typed at %d and active stayed %r" % (typed, a.record()))
        said = ""
        if times0:
            times1 = tty_times(a)
            need(times1[0] > times0[0], "the tty's atime did not move with the input: %r → %r" % (times0, times1))
            said = "（tty：atime +%d 秒，mtime +%d 秒）" % (times1[0] - times0[0], times1[1] - times0[1])
        a.send(b"\x04")
        a.drain(0.5)
        a.send("exit 0\n")
        a.wait()
        return "不回显、不输出地读进一行，active 跟着动" + said
    finally:
        a.close()


def leg_command():
    a = Arrival("command", tty=False, cmd="cat; exit 7").start()
    try:
        rec = a.record()
        shape(rec, a, "command", 0)
        need(rec["active"] == rec["at"], "no terminal: active is the write's own time — %r" % rec)
        later = until(lambda: [r for r in a.records() if r["at"] > rec["at"]], 5)
        need(later and later[0]["active"] == later[0]["at"], "still running, and active did not follow: %r" % later)
        out, err = a.proc.communicate(b"hello\n", timeout=10)
        need(out == b"hello\n" and err == b"" and a.proc.returncode == 7,
             "stdin → stdout → exit 7 came back as %r / %r / %r" % (out, err, a.proc.returncode))
        a.gone()
        return "kind command · tty 0 · 活着就算在用，stdin 进、stdout 出、退出码 7，结束后记录和看守都没了"
    finally:
        a.close()


def leg_returns():
    a = Arrival("returns", tty=False, cmd="sleep 8; echo out; exit 3", every="30").start()
    try:
        shape(a.record(), a, "command", 0, every=30)
        out, err = a.proc.communicate(timeout=20)
        took = time.time() - a.t0
        need(out == b"out\n" and err == b"" and a.proc.returncode == 3, "came back as %r / %r / %r" % (out, err, a.proc.returncode))
        need(took < 12, "the command ended at 8 s and its pipes closed at %.1f s: the keeper holds them" % took)
        return "看守不占命令的管道：30 秒一拍时 8 秒的命令 %.1f 秒就回来" % took
    finally:
        a.close()


def leg_command_tty():
    a = Arrival("command-tty", cmd="sleep 4; exit 7").start()
    try:
        shape(a.record(), a, "command", 1)
        need(a.wait() == 7, "exit 7 came back as %r" % a.rc)
        a.gone()
        return "带终端的命令：kind command · tty 1，退出码 7"
    finally:
        a.close()


def leg_shell_notty():
    a = Arrival("shell-notty", tty=False).start()
    try:
        a.proc.stdin.write(b"sleep 4; exit 4\n")
        a.proc.stdin.flush()
        shape(a.record(), a, "shell", 0)
        need(a.proc.wait(timeout=10) == 4, "exit 4 came back as %r" % a.proc.returncode)
        a.gone()
        return "没有终端的登录 shell：kind shell · tty 0，退出码 4"
    finally:
        a.close()


def leg_killed():
    a = Arrival("killed").start()
    try:
        a.mark(1)
        a.record()
        os.kill(a.pid, signal.SIGKILL)
        need(a.wait() == -signal.SIGKILL, "the shell was not killed: %r" % a.rc)
        a.gone()
        return "shell 被 SIGKILL：记录照样收走（看守盯的是 pid）"
    finally:
        a.close()


def leg_view():
    a = Arrival("view", asked=False, view="sleep 4\nexit 0\n").start()
    try:
        a.drain(2.5)
        need(a.files() is None and not a.keepers(), "the 看台 left %r, keepers %r" % (a.files(), a.keepers()))
        need(a.wait() == 0, "the 看台 road ended %r" % a.rc)
        need(a.files() is None, "the 看台 left %r" % a.files())
        return "看台这条路不留记录、不起看守（它是 tmux 客户端，已经算过）"
    finally:
        a.close()


def leg_view_command():
    a = Arrival("view-command", tty=False, cmd="bash .claude/fleet/bin/fleet-remote-view.sh attach --thin --view v")
    rbin = os.path.join(a.home, ".claude", "fleet", "bin")
    os.makedirs(rbin)
    with open(os.path.join(rbin, "fleet-remote-view.sh"), "w") as f:
        f.write("sleep 4\necho ATTACHED\n")
    a.env["SSH_ORIGINAL_COMMAND"] = "cd %s && %s" % (a.home, a.env["SSH_ORIGINAL_COMMAND"])
    a.start()
    try:
        time.sleep(2.5)
        need(a.files() is None and not a.keepers(), "the 看台 as a command left %r, keepers %r" % (a.files(), a.keepers()))
        out, _ = a.proc.communicate(timeout=10)
        need(out == b"ATTACHED\n" and a.files() is None, "it ran as %r and left %r" % (out, a.files()))
        return "以命令到达的看台（attach --thin）也不留记录"
    finally:
        a.close()


def leg_view_crash():
    a = Arrival("view-crash", asked=False, view="exit 7\n").start()
    try:
        a.mark(1)
        shape(a.record(), a, "shell", 1)
        a.send("exit 0\n")
        a.wait()
        a.gone()
        return "看台坏了落到登录 shell：这个 shell 有记录"
    finally:
        a.close()


def leg_sftp():
    a = Arrival("sftp", tty=False)
    server = os.path.join(a.home, "libexec", "sftp-server")
    os.makedirs(os.path.dirname(server))
    with open(server, "w") as f:
        f.write("#!/bin/sh\nsleep 4\n")
    os.chmod(server, 0o755)
    a.env["SSH_ORIGINAL_COMMAND"] = server
    a.start()
    try:
        shape(a.record(), a, "command", 0)
        need(a.proc.wait(timeout=10) == 0, "the sftp stand-in ended %r" % a.proc.returncode)
        a.gone()
        return "sftp-server 这条命令：kind command"
    finally:
        a.close()


def leg_not_a_pod():
    a = Arrival("plain-shell", pod=False).start()
    b = Arrival("plain-command", pod=False, tty=False, cmd="sleep 4; exit 7").start()
    try:
        a.mark(1)
        a.drain(2.5)
        for x in (a, b):
            need(x.files() is None and not x.keepers(), "off a pod: records %r, keepers %r" % (x.files(), x.keepers()))
        a.send("exit 5\n")
        need(a.wait() == 5 and b.proc.wait(timeout=10) == 7, "exit statuses %r / %r" % (a.rc, b.proc.returncode))
        need(not os.path.exists(os.path.join(a.conf, "shells")) and not os.path.exists(os.path.join(b.conf, "shells")),
             "off a pod a `shells` directory was made")
        return "不是 pod（没有 FLEET_USER_POD=1）：shell 和命令都不建目录、不起看守"
    finally:
        a.close()
        b.close()


def leg_unwritable():
    plain = Arrival("unwritable-plain", pod=False).start()
    a = Arrival("unwritable")
    os.makedirs(a.conf)
    with open(os.path.join(a.conf, "shells"), "w") as f:
        f.write("in the way\n")
    a.start()
    try:
        need(a.greeted() == plain.greeted(), "the first screen differs: %r / %r" % (a.buf, plain.buf))
        a.mark(1)
        need(until(lambda: not a.keepers(), 5), "a keeper with nowhere to write stayed: %r" % a.keepers())
        a.send("exit 5\n")
        need(a.wait() == 5, "`exit 5` came back as %r" % a.rc)
        with open(os.path.join(a.conf, "shells")) as f:
            need(f.read() == "in the way\n", "the file in the way was touched")
        return "`shells` 建不出来：登录照旧（首屏一字不差、exit 5 = 5），看守自己退出"
    finally:
        a.close()
        plain.close()


LEGS = [("shell", leg_shell), ("output", leg_output), ("input", leg_input), ("command", leg_command),
        ("returns", leg_returns), ("command-tty", leg_command_tty), ("shell-notty", leg_shell_notty),
        ("killed", leg_killed), ("view", leg_view), ("view-command", leg_view_command),
        ("view-crash", leg_view_crash), ("sftp", leg_sftp), ("not-a-pod", leg_not_a_pod),
        ("unwritable", leg_unwritable)]


def run(leg):
    name, fn = leg
    try:
        return name, True, fn()
    except Miss as e:
        return name, False, str(e)
    except Exception as e:   # a leg that crashed is a leg that failed, with its reason
        return name, False, "%s: %s" % (type(e).__name__, e)


def main():
    global WORK
    for tool in ("bash", "ps"):
        if not shutil.which(tool):
            print("selftest: %s absent — SKIP" % tool, file=sys.stderr)
            return 0
    only = sys.argv[1:]
    legs = [l for l in LEGS if not only or l[0] in only]
    WORK = os.path.realpath(tempfile.mkdtemp(prefix="fep-st."))
    bad = 0
    try:
        # the legs wait on the clock (the 8 s tty step, the keeper's period): side by side
        with concurrent.futures.ThreadPoolExecutor(max_workers=len(legs)) as pool:
            for name, ok, said in pool.map(run, legs):
                bad += 0 if ok else 1
                print("%s %-13s %s" % ("ok  " if ok else "FAIL", name, said))
    finally:
        for pid, _, args in procs():
            if WORK in args and pid != os.getpid():
                try:
                    os.kill(pid, signal.SIGKILL)
                except OSError:
                    pass
        shutil.rmtree(WORK, ignore_errors=True)
    if bad:
        print("fleet-entry-presence selftest: %d of %d FAILED" % (bad, len(legs)), file=sys.stderr)
        return 1
    print("PASS fleet-entry-presence-selftest.py: %d legs" % len(legs))
    return 0


if __name__ == "__main__":
    sys.exit(main())
