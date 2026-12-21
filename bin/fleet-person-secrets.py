#!/usr/bin/env python3
"""fleet-person-secrets.py — a person's own secrets follow them to every login (fleet secrets).

The agent-config layers never carry a secret (a literal token is refused; "${VAR}" is
the rule) and the home base is secret-scanned, so each new login used to need gh auth,
its secrets.env and git identity typed again. The hub keeps them ONCE, sealed to the
person (/v1/fleet/person-secrets), and hands the values only to that person's own
logins on machines the operator trusts. This applies them here:

  github_token   gh auth login --with-token, then gh auth setup-git (git push over https)
  git_name/email git config --global user.name / user.email
  env:<NAME>     a line NAME='…' in a managed block of $FLEET_CONF_DIR/secrets.env
                 (0600; fleet.conf sources it, so MCP "${NAME}" references resolve).
                 Lines outside the block are this login's own and stay as they are.

A secret removed at the hub leaves the managed block on the next apply; gh and git are
never logged out or unset (they may be this login's own).

    tick            the base-sync daemon's call: at most once per FLEET_PERSON_SECRETS_SECS
                    (600); FLEET_PERSON_SECRETS=0 turns it off. Quiet unless it applied.
    apply [--force] fetch and apply now (--force: even when the version did not move)
    status          what this login applied last (version, names, when, the hub's word)
    list            the names the hub keeps for you — never a value
    set NAME [--from-gh]   store one secret; the value is read from stdin (hidden
                    when a terminal), never from the command line. --from-gh takes
                    this login's own `gh auth token` for github_token
    rm NAME...      remove secrets at the hub

Names: github_token, git_name, git_email, env:<NAME> (A-Z, 0-9, _).
Exit 0 unless asked something impossible; every failure is one line.
"""
import getpass
import json
import os
import shlex
import subprocess
import sys
import tempfile
import time
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

PATH = "/v1/fleet/person-secrets"
BEGIN = "# >>> fleet secrets (hub) — managed: change with `fleet secrets set|rm`, not here"
END = "# <<< fleet secrets (hub)"


class Skip(Exception):
    pass


def say(msg):
    print("fleet-person-secrets: %s" % msg)


def conf_dir():
    return Path(os.environ.get("FLEET_CONF_DIR") or Path.home() / ".config" / "claude-fleet")


def state_file():
    return conf_dir() / "person-secrets.state"


def read_state():
    try:
        return json.loads(state_file().read_text())
    except (OSError, ValueError):
        return {}


def write_state(st):
    d = conf_dir()
    d.mkdir(parents=True, exist_ok=True)
    tmp = state_file().with_suffix(".tmp")
    tmp.write_text(json.dumps(st, sort_keys=True))
    os.chmod(tmp, 0o600)
    os.replace(tmp, state_file())


# --- the hub ---------------------------------------------------------------------------

def fake_hub(method, query, body):
    """FLEET_PERSON_SECRETS_FAKE_HUB=<dir>: the selftests' hub — the endpoint's rules
    (names only without values=1, have → 304, base → 409) over one JSON file;
    <dir>/untrusted makes a values read 403."""
    d = Path(os.environ["FLEET_PERSON_SECRETS_FAKE_HUB"])
    f = d / "secrets.json"
    cur = json.loads(f.read_text()) if f.exists() else {"version": 0, "items": {}}
    if method == "GET":
        if "values=1" in query:
            if (d / "untrusted").exists():
                return 403, {"error": "this machine is not trusted"}
            if "have=%d" % cur["version"] in query.split("&"):
                return 304, {}
            return 200, cur
        return 200, {"version": cur["version"], "names": sorted(cur["items"])}
    if int(body.get("base", 0)) != int(cur["version"]):
        return 409, {"version": cur["version"]}
    for k in body.get("rm") or []:
        cur["items"].pop(k, None)
    cur["items"].update(body.get("set") or {})
    cur["version"] += 1
    f.write_text(json.dumps(cur))
    return 200, {"version": cur["version"]}


def hub_call(method, query="", body=None):
    if os.environ.get("FLEET_PERSON_SECRETS_FAKE_HUB"):
        return fake_hub(method, query, body)
    import fleet_node_http as nh
    if not nh.usable() or not nh.pair():
        raise Skip("no hub for this login (no node token)")
    try:
        code, text = nh.call(method, PATH + ("?" + query if query else ""),
                             json.dumps(body) if body is not None else None)
    except nh.Unreachable as e:
        raise RuntimeError("hub unreachable: %s" % e)
    try:
        data = json.loads(text) if text.strip() else {}
    except ValueError:
        data = {}
    if code == 404:
        raise Skip("this login is bound to no person" if "no person" in text else "this hub keeps no personal secrets yet")
    if code == 503:
        raise Skip(str(data.get("error") or "personal secrets are off on this hub"))
    return code, data


def hub_error(code, data):
    return "the hub refused (HTTP %s): %s" % (code, " ".join(str(data.get("error", "")).split())[:300])


# --- applying ---------------------------------------------------------------------------

def run(argv, stdin=None):
    return subprocess.run(argv, input=stdin, capture_output=True, text=True, timeout=60)


def gh_bin():
    return os.environ.get("FLEET_PERSON_SECRETS_GH") or "gh"


def git_bin():
    return os.environ.get("FLEET_PERSON_SECRETS_GIT") or "git"


def apply_github(token, notes):
    try:
        cur = run([gh_bin(), "auth", "token", "--hostname", "github.com"])
    except (OSError, subprocess.SubprocessError):
        notes.append("github_token: gh is not installed here")
        return
    if cur.returncode == 0 and cur.stdout.strip() == token:
        return
    r = run([gh_bin(), "auth", "login", "--hostname", "github.com", "--git-protocol", "https", "--with-token"], stdin=token + "\n")
    if r.returncode != 0:
        notes.append("github_token: gh auth login failed: %s" % " ".join((r.stderr or r.stdout).split())[:200])
        return
    run([gh_bin(), "auth", "setup-git", "--hostname", "github.com"])
    notes.append("gh: logged in")


def apply_git(key, value, notes):
    try:
        cur = run([git_bin(), "config", "--global", "--get", key])
        if cur.returncode == 0 and cur.stdout.strip() == value:
            return
        r = run([git_bin(), "config", "--global", key, value])
    except (OSError, subprocess.SubprocessError):
        notes.append("%s: git is not installed here" % key)
        return
    notes.append("%s: %s" % (key, "set" if r.returncode == 0 else "failed"))


def env_block(items):
    lines = []
    for k in sorted(items):
        if k.startswith("env:"):
            lines.append("%s=%s" % (k[4:], shlex.quote(items[k])))
    return lines


def apply_env(items, notes):
    f = conf_dir() / "secrets.env"
    try:
        old = f.read_text().splitlines()
    except OSError:
        old = []
    keep, inside = [], False
    for line in old:
        if line == BEGIN:
            inside = True
            continue
        if line == END:
            inside = False
            continue
        if not inside:
            keep.append(line)
    block = env_block(items)
    while keep and not keep[-1].strip():
        keep.pop()
    new = keep + ([""] if keep and block else []) + ([BEGIN] + block + [END] if block else [])
    text = "\n".join(new) + ("\n" if new else "")
    if old == text.splitlines() and f.exists():
        return
    if not new and not f.exists():
        return
    f.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=str(f.parent), prefix=".secrets.env.")
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w") as w:
            w.write(text)
        os.replace(tmp, f)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    notes.append("secrets.env: %d managed line(s)" % len(block))


def apply(force=False, quiet=False):
    st = read_state()
    have = "" if force or not st.get("version") else "&have=%d" % st["version"]
    code, data = hub_call("GET", "values=1" + have)
    now = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    if code == 304:
        st.update(checked=now, word="ok")
        write_state(st)
        return
    if code == 403:
        st.update(checked=now, word="refused: " + " ".join(str(data.get("error", "")).split())[:200])
        write_state(st)
        raise Skip(st["word"])
    if code != 200:
        raise RuntimeError(hub_error(code, data))
    items = data.get("items") or {}
    notes = []
    if items.get("github_token"):
        apply_github(items["github_token"], notes)
    for k, key in (("git_name", "user.name"), ("git_email", "user.email")):
        if items.get(k):
            apply_git(key, items[k], notes)
    apply_env(items, notes)
    write_state({"version": int(data.get("version", 0)), "names": sorted(items), "applied": now, "checked": now,
                 "word": "ok", "notes": notes})
    if notes or not quiet:
        say("applied version %s%s" % (data.get("version"), (": " + "; ".join(notes)) if notes else " (nothing to change)"))


def tick():
    if os.environ.get("FLEET_PERSON_SECRETS", "1") == "0":
        return
    every = int(os.environ.get("FLEET_PERSON_SECRETS_SECS", "600") or 600)
    st = read_state()
    try:
        last = time.mktime(time.strptime(st.get("checked", ""), "%Y-%m-%dT%H:%M:%SZ")) - time.timezone
    except ValueError:
        last = 0
    if time.time() - last < every:
        return
    apply(quiet=True)


def status():
    st = read_state()
    print(json.dumps({"version": st.get("version", 0), "names": st.get("names", []), "applied": st.get("applied"),
                      "checked": st.get("checked"), "word": st.get("word", "never checked")}))


# --- the person's own commands ----------------------------------------------------------

def valid_name(n):
    import re
    return n in ("github_token", "git_name", "git_email") or re.match(r"^env:[A-Z_][A-Z0-9_]{0,63}$", n) is not None


def list_names():
    code, data = hub_call("GET")
    if code != 200:
        raise RuntimeError(hub_error(code, data))
    names = data.get("names") or []
    print("version %s · %d secret(s)%s" % (data.get("version", 0), len(names), (": " + ", ".join(names)) if names else ""))


def write(change):
    for attempt in range(2):
        code, data = hub_call("GET")
        if code != 200:
            raise RuntimeError(hub_error(code, data))
        body = dict(change, base=int(data.get("version", 0)))
        code, out = hub_call("PUT", "", body)
        if code == 200:
            say("stored (version %s); your logins apply it within %ss (now here: fleet secrets apply)"
                % (out.get("version"), os.environ.get("FLEET_PERSON_SECRETS_SECS", "600")))
            return
        if code != 409 or attempt:
            raise RuntimeError(hub_error(code, out))


def set_one(args):
    if not args or not valid_name(args[0]):
        raise ValueError("fleet secrets set <github_token|git_name|git_email|env:NAME> [--from-gh]  (value on stdin)")
    name = args[0]
    if "--from-gh" in args[1:]:
        if name != "github_token":
            raise ValueError("--from-gh only fills github_token")
        r = run([gh_bin(), "auth", "token", "--hostname", "github.com"])
        value = r.stdout.strip() if r.returncode == 0 else ""
        if not value:
            raise ValueError("this login's gh is not logged in")
    elif len(args) > 1:
        raise ValueError("the value is read from stdin, never the command line (it would land in shell history)")
    elif sys.stdin.isatty():
        value = getpass.getpass("%s: " % name).strip()
    else:
        value = sys.stdin.readline().strip()
    if not value:
        raise ValueError("empty value")
    write({"set": {name: value}})


def rm(args):
    if not args or not all(valid_name(a) for a in args):
        raise ValueError("fleet secrets rm NAME...")
    write({"rm": list(args)})


def main():
    argv = sys.argv[1:] or ["status"]
    action, rest = argv[0], argv[1:]
    try:
        if action == "tick":
            tick()
        elif action == "apply":
            apply(force="--force" in rest)
        elif action == "status":
            status()
        elif action == "list":
            list_names()
        elif action == "set":
            set_one(rest)
        elif action == "rm":
            rm(rest)
        elif action in ("-h", "--help", "help"):
            print(__doc__)
        else:
            print("usage: fleet secrets tick | apply [--force] | status | list | set NAME [--from-gh] | rm NAME...", file=sys.stderr)
            return 2
    except Skip as e:
        if action != "tick":
            say("skip: %s" % e)
    except ValueError as e:
        say(str(e))
        return 2
    except (RuntimeError, OSError, subprocess.SubprocessError) as e:
        say("FAIL %s" % e)
        return 1 if action not in ("tick",) else 0
    return 0


if __name__ == "__main__":
    sys.exit(main())
