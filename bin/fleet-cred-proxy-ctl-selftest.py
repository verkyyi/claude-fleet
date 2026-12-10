#!/usr/bin/env python3
# selftest-entry  (run-selftests.sh runs this file by its shebang; T525)
"""fleet-cred-proxy-ctl-selftest.py — the credential proxy's control socket
never stops answering.

2026-12-07, a managed Mac during a disk-full: the shared proxy kept forwarding
on its data port, but its ctl.sock refused every connection for an hour — every
new or resumed session failed with «the proxy did not say which route this
machine takes». ctl_serve() returned from its accept loop on ANY OSError (EMFILE
at the 256-descriptor limit every start logged), the listener stayed bound, and
nothing noticed until someone killed the proxy by hand. bin/fleet-cred-proxy.py
now: the accept loops back off and serve on (accept_or_wait / accept_trouble),
serve() raises the descriptor limit first (raise_nofile), and ctl_watch pings its
own ctl.sock — after FLEET_CRED_CTL_WATCH_FAILS misses in a row it exits
CTL_DEAD_RC for its supervisor to start it again, as after a crash.

  A  in-process: accept() raising EMFILE five times — the loop is still there,
     logged ONE accept_error (rate-limited), and the ping after it is answered
  B  in-process: the socket closed — the loop ends (SocketGone), no spin
  C  a REAL proxy, descriptor limit 160 (FLEET_CRED_NOFILE=160), watch off: idle
     connections to its data port exhaust it until ctl.sock stops answering;
     they close — the SAME pid answers again, no restart, accept_error logged
  D  the same with the watch on (1 s, 3 misses): held exhausted, the proxy logs
     ctl_dead and exits 70 (the supervisor's crash road); a proxy whose socket
     answers is never restarted (alive after 6 watch periods)
  E  ctl_watch starts a control thread that died (not drained) again
  F  serve() raises a soft limit of 256 (the incident's) and logs nofile_was
"""
import errno
import importlib.util
import json
import os
import resource
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time

BIN = os.path.dirname(os.path.abspath(__file__))
PROXY = os.path.join(BIN, "fleet-cred-proxy.py")
spec = importlib.util.spec_from_file_location("credproxy", PROXY)
cp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cp)

FAILS = []


def check(ok, what):
    print(("ok   " if ok else "FAIL ") + what)
    if not ok:
        FAILS.append(what)


class Sink:
    def __init__(self):
        self.rows = []

    def log(self, **kv):
        self.rows.append(kv)


def ping(path, timeout=2.0):
    return cp.ctl_ping(path, timeout) is None


WORK = tempfile.mkdtemp(prefix="cred-ctl.")


# --- A / B: the loop itself, in this process -----------------------------------
class Flaky:
    """A listening socket whose accept() raises EMFILE the first `n` times."""
    def __init__(self, sock, n):
        self.sock, self.n = sock, n

    def settimeout(self, t):
        self.sock.settimeout(t)

    def fileno(self):
        return self.sock.fileno()

    def accept(self):
        if self.n > 0:
            self.n -= 1
            raise OSError(errno.EMFILE, "Too many open files")
        return self.sock.accept()


sink = Sink()
cp.Proxy.sink = sink
pa = os.path.join(WORK, "a.sock")
la = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
la.bind(pa)
la.listen(16)
th = threading.Thread(target=cp.ctl_serve, args=(Flaky(la, 5), None), daemon=True)
th.start()
ok = ping(pa, 10)
check(ok and th.is_alive(), "A accept() raised EMFILE 5 times: the control loop serves on and answers the ping")
errs = [r for r in sink.rows if r.get("ev") == "accept_error"]
check(len(errs) == 1 and errs[0].get("count") == 1 and errs[0].get("errno") == errno.EMFILE,
      "A one accept_error logged for the burst (rate-limited): %r" % errs)
cp.DRAIN["on"] = False
la.close()
th.join(5)
check(not th.is_alive(), "B the listening socket closed: the loop ends (SocketGone), it does not spin")


# --- C / D / F: a real proxy -----------------------------------------------------
def start(tag, nofile=None, soft=None, watch="0", fails="3"):
    d = os.path.join(WORK, tag)
    os.makedirs(d)
    e = {k: v for k, v in os.environ.items() if not k.startswith(("FLEET_", "CCQUOTA_"))}
    e.update(FLEET_CONF_DIR=d, HOME=d, FLEET_CRED_PROXY="1", FLEET_CRED_PROXY_LOG=os.path.join(d, "proxy.log"),
             FLEET_CRED_ANTHROPIC_URL="http://127.0.0.1:9/a", FLEET_CRED_CODEX_URL="http://127.0.0.1:9/c",
             FLEET_CRED_CTL_WATCH_SECS=watch, FLEET_CRED_CTL_WATCH_FAILS=fails)
    if nofile:
        e["FLEET_CRED_NOFILE"] = str(nofile)

    def lim():
        if soft:
            h = resource.getrlimit(resource.RLIMIT_NOFILE)[1]
            resource.setrlimit(resource.RLIMIT_NOFILE, (soft, h))
    p = subprocess.Popen([sys.executable, "-I", PROXY, "serve", "--max-seconds", "120"], env=e,
                         stdout=subprocess.DEVNULL, stderr=open(os.path.join(d, "err"), "w"), preexec_fn=lim)
    sockp, portf = os.path.join(d, "cred-proxy", "ctl.sock"), os.path.join(d, "cred-proxy", "port")
    t0 = time.time()
    while time.time() - t0 < 30 and not (os.path.exists(portf) and os.path.getsize(portf) and ping(sockp)):
        if p.poll() is not None:
            break
        time.sleep(0.1)
    port = int(open(portf).read()) if os.path.exists(portf) and os.path.getsize(portf) else 0
    return p, d, sockp, port


def logrows(d):
    """The proxy log's rows, and the ones it put on stderr while out of descriptors."""
    rows = []
    for name in ("proxy.log", "err"):
        try:
            for x in open(os.path.join(d, name)):
                if x.startswith("{"):
                    try:
                        rows.append(json.loads(x))
                    except ValueError:
                        pass
        except OSError:
            pass
    return rows


def exhaust(port, sockp, cap=400):
    """Idle TCP connections to the data port (each a descriptor + a thread in the
    proxy) until its ctl.sock stops answering. -> the held sockets, exhausted?"""
    held = []
    for _ in range(cap):
        try:
            s = socket.create_connection(("127.0.0.1", port), timeout=2)
            held.append(s)
        except OSError:
            break
        if len(held) % 10 == 0 and not ping(sockp, 1.0):
            # one more look: a miss must hold, not be a slow moment
            if not ping(sockp, 1.0):
                return held, True
    return held, not ping(sockp, 1.0)


def release(held):
    for s in held:
        try:
            s.close()
        except OSError:
            pass


p, d, sockp, port = start("c", nofile=160, soft=160)
check(port and p.poll() is None and ping(sockp), "C a real proxy started with nofile 160 (port %s)" % port)
if port:
    pid0 = p.pid
    held, dead = exhaust(port, sockp)
    check(dead, "C %d idle data connections exhausted its descriptors: ctl.sock stopped answering" % len(held))
    release(held)
    t0 = time.time()
    back = False
    while time.time() - t0 < 20 and not back:
        back = ping(sockp, 2.0)
        if not back:
            time.sleep(0.2)
    check(back and p.poll() is None and p.pid == pid0,
          "C the connections closed: the SAME proxy answers ctl.sock again in %.1fs, no restart" % (time.time() - t0))
    check(any(r.get("ev") == "accept_error" and r.get("sock") == "ctl" for r in logrows(d)),
          "C the control loop's EMFILE is said (accept_error sock=ctl; on stderr while the log cannot open)")
p.kill()
p.wait()

p, d, sockp, port = start("d", nofile=160, soft=160, watch="1", fails="3")
check(port and p.poll() is None, "D a real proxy with the watch on (1 s, 3 misses)")
if port:
    held, dead = exhaust(port, sockp)
    try:
        rc = p.wait(30)
    except subprocess.TimeoutExpired:
        rc = None
    release(held)
    check(dead and rc == cp.CTL_DEAD_RC,
          "D held exhausted: the proxy exits %s (want %d, the supervisor's crash road)" % (rc, cp.CTL_DEAD_RC))
    rows = logrows(d)
    check(any(r.get("ev") == "ctl_dead" for r in rows) and any(r.get("ev") == "ctl_unanswered" for r in rows),
          "D it logged ctl_unanswered then ctl_dead before it went")
if p.poll() is None:
    p.kill()
    p.wait()

p, d, sockp, port = start("d2", watch="1", fails="3")
time.sleep(6)
check(p.poll() is None and ping(sockp) and not any(r.get("ev") in ("ctl_dead", "ctl_unanswered") for r in logrows(d)),
      "D a proxy whose ctl.sock answers is never restarted (alive after 6 watch periods, nothing logged)")
p.kill()
p.wait()

p, d, sockp, port = start("f", soft=256)
st = [r for r in logrows(d) if r.get("ev") == "start"]
check(st and st[0].get("nofile_was") == 256 and (st[0].get("nofile") or 0) > 256,
      "F serve() raised the soft limit from 256: start logs %r" % ({k: st[0].get(k) for k in ("nofile", "nofile_was")} if st else None))
p.kill()
p.wait()


# --- E: a dead control thread is started again -----------------------------------
sink.rows[:] = []
cp.DRAIN["on"] = False
pe = os.path.join(WORK, "e.sock")
le = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
le.bind(pe)
le.listen(16)
dead_th = threading.Thread(target=lambda: None)
dead_th.start()
dead_th.join()
cp.CTL["thread"] = dead_th
died = []
os.environ.update(FLEET_CRED_CTL_WATCH_SECS="0.2", FLEET_CRED_CTL_WATCH_FAILS="3")
w = threading.Thread(target=cp.ctl_watch, args=(pe, None, le, lambda: died.append(1)), daemon=True)
w.start()
time.sleep(1.5)
check(cp.CTL["thread"] is not dead_th and cp.CTL["thread"].is_alive() and ping(pe) and not died,
      "E a control thread that died (not drained) is started again by the watch; no exit")
check(any(r.get("ev") == "ctl_thread_restart" for r in sink.rows), "E ctl_thread_restart logged")
cp.DRAIN["on"] = True      # the watch and the loop end with a drain
w.join(3)
check(not w.is_alive(), "E drained: the watch stops (the successor watches)")
le.close()

shutil.rmtree(WORK, ignore_errors=True)
print("PASS" if not FAILS else "FAIL %d" % len(FAILS))
sys.exit(1 if FAILS else 0)
