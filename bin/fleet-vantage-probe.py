#!/usr/bin/env python3
"""fleet-vantage-probe.py — the status page's «从各地访问» probe.

Runs on a small machine somewhere else (Shanghai, California), asks the public
entries once a minute the way a person there would, and reports to the hub
(POST /v1/health/vantage; tokenledger/hub/api/health_vantage.go):

  site         GET  https://tokenman.io/                (200)
  ready        GET  https://tokenman.io/readyz          (200, reads the database)
  signin       GET  /oauth/authorize as WorkBuddy opens it, followed to the sign-in page (200)
  mcp          POST https://tokenman.io/mcp  initialize + tools/list with the probe's key
  claudefleet  GET  $CLAUDEFLEET/readyz (only when CLAUDEFLEET is set: the mainland entry)

Each target is one curl (DNS / connect / TLS / first byte / total come from
curl itself). The report goes to REPORT_URL (default core.tokenman.io — a
different road from the one measured); a report that cannot go out stays in
the spool and is resent with its own minute (the hub takes ≤ 2 h back), so an
outage on this machine's road reads as failures, not silence.

Config: ~/.config/fleet-vantage/env (0600), KEY=VALUE lines:
  VANTAGE=cn                      the vantage id the hub knows (cn · us)
  VANTAGE_KEY=tm_…                a read-only agent key of the probe person
  # optional: BASE=https://tokenman.io  REPORT_URL=https://core.tokenman.io
  #           CLAUDEFLEET=https://<mainland entry>  OAUTH_CLIENT=tmc_…
  #           OAUTH_REDIRECT=https://open.workbuddy.cn/oauth/callback/connectivity

Usage: fleet-vantage-probe.py [--once | --every SECS] [--dry-run]
The key never reaches argv: curl reads the header from a 0600 file (-H @file).
Local log: ~/.local/state/fleet-vantage/probe.log (one line a minute, rotated at 2 MB).
"""
import json
import os
import subprocess
import sys
import tempfile
import time

HOME = os.path.expanduser("~")
CONF = os.environ.get("FLEET_VANTAGE_CONF", os.path.join(HOME, ".config/fleet-vantage/env"))
STATE = os.environ.get("FLEET_VANTAGE_STATE", os.path.join(HOME, ".local/state/fleet-vantage"))
SPOOL_MAX = 150  # minutes kept unsent (the hub takes 2 h back)
SLOW_S = 15      # a target slower than this is a failure (curl -m)
WF = "%{http_code} %{time_namelookup} %{time_connect} %{time_appconnect} %{time_starttransfer} %{time_total}"


def load_conf(path):
    conf = {}
    with open(path) as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            conf[k.strip()] = v.strip().strip('"').strip("'")
    return conf


def curl(args, header_file=None, body=None, dump_headers=None):
    """One curl; returns (code, timings ms dict). A transport failure is code 0."""
    # --compressed: ask for gzip as browsers and MCP clients (Node fetch) do
    cmd = ["curl", "-sS", "--compressed", "-o", os.devnull, "-m", str(SLOW_S), "-w", WF]
    if header_file:
        cmd += ["-H", "@" + header_file]
    if dump_headers:
        cmd += ["-D", dump_headers]
    if body is not None:
        cmd += ["--data-binary", "@-"]
    cmd += args
    try:
        kw = {"input": body.encode()} if body is not None else {"stdin": subprocess.DEVNULL}
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=SLOW_S + 5, **kw)
        parts = p.stdout.decode().split()
    except Exception:
        parts = []
    if len(parts) != 6:
        return 0, {}
    code = int(parts[0]) if parts[0].isdigit() else 0
    dns, conn, tls, ttfb, total = (int(float(x) * 1000) for x in parts[1:])
    return code, {"dns_ms": dns, "connect_ms": conn, "tls_ms": tls, "ttfb_ms": ttfb, "ms": total}


def probe_get(url, want=200, follow=False, html=False):
    args = []
    if follow:
        args += ["-L", "--max-redirs", "4"]
    if html:
        args += ["-H", "Accept: text/html"]
    code, t = curl(args + [url])
    return code == want, t


def probe_mcp(base, key_header):
    """initialize + notifications/initialized + tools/list; one result, total ms."""
    url = base.rstrip("/") + "/mcp"
    common = ["-X", "POST", "-H", "Content-Type: application/json", "-H", "Accept: application/json, text/event-stream", url]
    with tempfile.TemporaryDirectory() as d:
        hdrs = os.path.join(d, "h")
        init = {"jsonrpc": "2.0", "id": 1, "method": "initialize",
                "params": {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "fleet-vantage-probe", "version": "1"}}}
        code, t1 = curl(common, header_file=key_header, body=json.dumps(init), dump_headers=hdrs)
        if code != 200:
            return False, t1
        sid = ""
        try:
            for line in open(hdrs, errors="replace"):
                if line.lower().startswith("mcp-session-id:"):
                    sid = line.split(":", 1)[1].strip()
        except OSError:
            pass
        extra = ["-H", "Mcp-Session-Id: " + sid] if sid else []
        curl(extra + common, header_file=key_header, body=json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}))
        code, t2 = curl(extra + common, header_file=key_header, body=json.dumps({"jsonrpc": "2.0", "id": 2, "method": "tools/list"}))
        t = dict(t1)
        t["ms"] = t1.get("ms", 0) + t2.get("ms", 0)
        return code == 200, t


def measure(conf, key_header):
    base = conf.get("BASE", "https://tokenman.io").rstrip("/")
    cf = conf.get("CLAUDEFLEET", "").rstrip("/")
    client = conf.get("OAUTH_CLIENT", "tmc_DinJYvDpuoQaJiri")
    redirect = conf.get("OAUTH_REDIRECT", "https://open.workbuddy.cn/oauth/callback/connectivity")
    from urllib.parse import quote
    authorize = (base + "/oauth/authorize?response_type=code&client_id=" + quote(client) + "&redirect_uri=" + quote(redirect, safe="")
                 + "&code_challenge=E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM&code_challenge_method=S256&state=status-probe")
    at = int(time.time()) // 60 * 60
    out = []
    for target, fn in (
        ("site", lambda: probe_get(base + "/")),
        ("ready", lambda: probe_get(base + "/readyz")),
        ("signin", lambda: probe_get(authorize, follow=True, html=True)),
        ("mcp", lambda: probe_mcp(base, key_header)),
        ("claudefleet", lambda: probe_get(cf + "/readyz")),
    ):
        if target == "claudefleet" and not cf:
            continue
        ok, t = fn()
        r = {"at": at, "target": target, "ok": bool(ok)}
        r.update({k: t.get(k, 0) for k in ("ms", "dns_ms", "connect_ms", "tls_ms", "ttfb_ms")})
        out.append(r)
    return out


def log_line(results):
    os.makedirs(STATE, exist_ok=True)
    path = os.path.join(STATE, "probe.log")
    try:
        if os.path.getsize(path) > 2 << 20:
            os.replace(path, path + ".1")
    except OSError:
        pass
    stamp = time.strftime("%Y-%m-%d %H:%M", time.localtime(results[0]["at"]))
    cells = " ".join("%s=%s/%d(dns%d tcp%d tls%d fb%d)" % (r["target"], "ok" if r["ok"] else "FAIL", r["ms"], r["dns_ms"], r["connect_ms"], r["tls_ms"], r["ttfb_ms"]) for r in results)
    with open(path, "a") as f:
        f.write(stamp + " " + cells + "\n")


def spool_path():
    return os.path.join(STATE, "spool.json")


def report(conf, key_header, results, dry):
    os.makedirs(STATE, exist_ok=True)
    try:
        spool = json.load(open(spool_path()))
    except (OSError, ValueError):
        spool = []
    spool = (spool + results)[-SPOOL_MAX * 5:]
    if dry:
        print(json.dumps({"vantage": conf["VANTAGE"], "results": results}, indent=1))
        return True
    url = conf.get("REPORT_URL", "https://core.tokenman.io").rstrip("/") + "/v1/health/vantage"
    body = json.dumps({"vantage": conf["VANTAGE"], "results": spool})
    code, _ = curl(["-X", "POST", "-H", "Content-Type: application/json", url], header_file=key_header, body=body)
    if code == 200:
        spool = []
    tmp = spool_path() + ".tmp"
    with open(tmp, "w") as f:
        json.dump(spool, f)
    os.replace(tmp, spool_path())
    return code == 200


def run_once(conf, dry):
    os.makedirs(STATE, exist_ok=True)
    fd, key_header = tempfile.mkstemp(dir=STATE, prefix=".hdr-")
    try:
        os.fchmod(fd, 0o600)
        os.write(fd, ("Authorization: Bearer " + conf["VANTAGE_KEY"] + "\n").encode())
        os.close(fd)
        results = measure(conf, key_header)
        log_line(results)
        return report(conf, key_header, results, dry)
    finally:
        try:
            os.unlink(key_header)
        except OSError:
            pass


def main(argv):
    every = 0
    dry = "--dry-run" in argv
    if "--every" in argv:
        every = int(argv[argv.index("--every") + 1])
    try:
        conf = load_conf(CONF)
    except OSError:
        sys.exit("fleet-vantage-probe: no config at %s" % CONF)
    if not conf.get("VANTAGE") or not conf.get("VANTAGE_KEY"):
        sys.exit("fleet-vantage-probe: VANTAGE and VANTAGE_KEY are required in %s" % CONF)
    if not every:
        sys.exit(0 if run_once(conf, dry) else 1)
    while True:
        start = time.time()
        try:
            run_once(conf, dry)
        except Exception as e:  # keep the loop: one bad minute is not a dead probe
            print("fleet-vantage-probe: %s" % e, file=sys.stderr)
        time.sleep(max(1, every - (time.time() - start)))


if __name__ == "__main__":
    main(sys.argv[1:])
