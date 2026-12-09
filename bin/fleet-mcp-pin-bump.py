#!/usr/bin/env python3
"""fleet-mcp-pin-bump.py — the managed node image's default MCP servers' pins
(extras/managed-node/Dockerfile: `ARG MCP_NPM="<pkg>@<ver> …"` and
`ARG MCP_FETCH_VERSION=<ver>`, the uv tool mcp-server-fetch), moved to each
package's latest release by .github/workflows/mcp-pin.yml once a week.

  current --dockerfile F               print `<pkg> <ver>` per pin
  latest  --dockerfile F               print `<pkg> <pin> <latest>` per pin (network)
  rewrite --dockerfile F --set P=V …   move the named pins, F edited in place
  bump    --dockerfile F               latest + rewrite: every pin to its latest

rewrite and bump print `change=<pkg> <old> <new>` per pin moved, then
`changed=<n>` and, when n > 0, `title=<the PR title>`. A pin is never moved
backwards (a registry `latest` below the pin is left alone, said as
`held=<pkg> <pin> <latest>`), and a version that is not plain dotted
digits/letters is refused. The two ARG lines must each be there exactly once
(exit 2 otherwise) — every other byte of F stays as it was.

The pins are left out of the pod image key (conf/pod-image-inputs.list's
`-extras/managed-node/Dockerfile …` line): a bump alone builds no node image and
rolls no pod; the new pins reach pods with the next image a real input change
builds. Exit 0 · 2 usage / Dockerfile not as expected · 3 a registry unreadable.
"""
import argparse
import json
import re
import subprocess
import sys
import urllib.request

FETCH_PKG = "mcp-server-fetch"
NPM_RE = re.compile(r'^ARG MCP_NPM="([^"\n]*)"[ \t]*$', re.M)
FETCH_RE = re.compile(r"^ARG MCP_FETCH_VERSION=(\S+)[ \t]*$", re.M)
VER_RE = re.compile(r"^[0-9]+(\.[0-9A-Za-z]+)*$")
PKG_RE = re.compile(r"^(@[a-z0-9][a-z0-9._-]*/)?[a-z0-9][a-z0-9._-]*$")


class Bad(Exception):
    pass


def one(rx, text, what):
    m = rx.findall(text)
    if len(m) != 1:
        raise Bad("%s: expected exactly one line, found %d" % (what, len(m)))
    return m[0]


def split_spec(spec):
    name, sep, ver = spec.rpartition("@")
    if not sep or not name or not PKG_RE.match(name) or not VER_RE.match(ver):
        raise Bad("MCP_NPM: %r is not <pkg>@<version>" % spec)
    return name, ver


def pins(text):
    """[(pkg, version, 'npm'|'pypi')] in the Dockerfile's order."""
    out = [split_spec(s) + ("npm",) for s in one(NPM_RE, text, "ARG MCP_NPM").split()]
    fv = one(FETCH_RE, text, "ARG MCP_FETCH_VERSION")
    if not VER_RE.match(fv):
        raise Bad("MCP_FETCH_VERSION: %r is not a version" % fv)
    return out + [(FETCH_PKG, fv, "pypi")]


def vkey(v):
    return [int(p) if p.isdigit() else -1 for p in v.split(".")]


def newer(new, old):
    """True when new is above old (dotted numbers; a letter part counts as below)."""
    return vkey(new) > vkey(old)


def rewrite(text, moves):
    """text with each pkg in moves (pkg -> version) moved; [(pkg, old, new)]."""
    have = {p: (v, k) for p, v, k in pins(text)}
    for p, v in moves.items():
        if p not in have:
            raise Bad("%s is not pinned" % p)
        if not VER_RE.match(v):
            raise Bad("%s: %r is not a version" % (p, v))
    changes = [(p, have[p][0], moves[p]) for p, _, _ in pins(text) if p in moves and moves[p] != have[p][0]]
    if not changes:
        return text, []
    npm = " ".join("%s@%s" % (p, moves.get(p, v)) for p, v, k in pins(text) if k == "npm")
    text = NPM_RE.sub(lambda m: 'ARG MCP_NPM="%s"' % npm, text, count=1)
    if FETCH_PKG in moves:
        text = FETCH_RE.sub(lambda m: "ARG MCP_FETCH_VERSION=%s" % moves[FETCH_PKG], text, count=1)
    return text, changes


def npm_latest(pkg):
    r = subprocess.run(["npm", "view", pkg, "version"], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                       universal_newlines=True, timeout=120)
    if r.returncode != 0:
        raise OSError("npm view %s version: %s" % (pkg, r.stderr.strip()[:200]))
    return r.stdout.strip()


def pypi_latest(pkg):
    with urllib.request.urlopen("https://pypi.org/pypi/%s/json" % pkg, timeout=60) as f:
        return json.load(f)["info"]["version"]


def latest(kind, pkg):
    return (npm_latest if kind == "npm" else pypi_latest)(pkg)


def title(changes):
    return "node image: bump MCP pins — " + ", ".join("%s %s → %s" % c for c in changes)


def report(changes, out):
    for c in changes:
        print("change=%s %s %s" % c, file=out)
    print("changed=%d" % len(changes), file=out)
    if changes:
        print("title=" + title(changes), file=out)


def main(argv=None, out=sys.stdout):
    ap = argparse.ArgumentParser(prog="fleet-mcp-pin-bump.py")
    ap.add_argument("cmd", choices=["current", "latest", "rewrite", "bump"])
    ap.add_argument("--dockerfile", required=True)
    ap.add_argument("--set", action="append", default=[], metavar="PKG=VER")
    a = ap.parse_args(argv)
    try:
        with open(a.dockerfile) as f:
            text = f.read()
        cur = pins(text)
        if a.cmd == "current":
            for p, v, _ in cur:
                print("%s %s" % (p, v), file=out)
            return 0
        if a.cmd == "rewrite":
            moves = {}
            for s in a.set:
                p, sep, v = s.rpartition("=")
                if not sep or not p:
                    raise Bad("--set %r is not PKG=VER" % s)
                moves[p] = v
            if not moves:
                raise Bad("rewrite needs --set")
        else:
            moves = {}
            for p, v, k in cur:
                try:
                    lv = latest(k, p)
                except (OSError, ValueError, KeyError, subprocess.SubprocessError) as e:
                    print("fleet-mcp-pin-bump: %s: cannot read the latest version: %s" % (p, e), file=sys.stderr)
                    return 3
                if not VER_RE.match(lv or ""):
                    raise Bad("%s: the registry's latest %r is not a version" % (p, lv))
                if a.cmd == "latest":
                    print("%s %s %s" % (p, v, lv), file=out)
                elif newer(lv, v):
                    moves[p] = lv
                elif lv != v:
                    print("held=%s %s %s" % (p, v, lv), file=out)
            if a.cmd == "latest":
                return 0
        new, changes = rewrite(text, moves)
        if changes:
            with open(a.dockerfile, "w") as f:
                f.write(new)
        report(changes, out)
        return 0
    except Bad as e:
        print("fleet-mcp-pin-bump: %s" % e, file=sys.stderr)
        return 2
    except OSError as e:
        print("fleet-mcp-pin-bump: %s" % e, file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
