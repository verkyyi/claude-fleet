#!/usr/bin/env python3
"""fleet_clients.py — which tmux clients are a PERSON's (the Python half).

A fleet server may carry a client nobody sits behind: the resident control-mode
client `Control` in bin/fleet-render-watch.py (`tmux -C … attach-session -f
no-output,ignore-size`, held per fleet by tmux-spinner.py). Read as "a client is
attached ⇒ a person is watching", it suppresses whatever waits for nobody to be
there and holds whatever waits for somebody to leave.

THE RULE (one, bin/fleet-render-watch.py's own — `internal_clients`, loaded
from that file, never copied):

  a client is INTERNAL when it is in control mode AND a `<socket>.render-<pid>`
  marker names its (client_pid, client_created) on THIS socket (st_dev, st_ino);
  every other client is a PERSON's — a terminal, and an UNMARKED control-mode
  client too (an iTerm2 `tmux -CC` user is a person). Anything that cannot be
  read (no marker, a torn one, a row of another shape) is a person: unknown
  must never hide somebody.

The shell half is `fleet_person_clients` in bin/fleet-lib.sh; the two are held
to one answer by bin/person-clients-selftest.sh (same server, same markers).
Each costs the ONE `list-clients` its caller already made: the four fields the
rule needs ride in front of the caller's own format.

    out = tm('list-clients', '-F', fleet_clients.fmt('#{client_activity} #{window_id}'))
    for row in fleet_clients.persons(out):      # the caller's rows, people only
        ...

A row without the prefix (a selftest's canned `list-clients` line) passes
through as it is.
"""
import importlib.util
import os
import subprocess

SEP = '\t'     # TAB, not a C0 byte: an older tmux prints \\037 as four characters
PREFIX = SEP.join(('#{client_pid}', '#{client_created}', '#{client_flags}', '#{socket_path}', ''))

_rule = None


def fmt(inner=''):
    """The caller's `list-clients -F` format with the rule's four fields in front."""
    return PREFIX + inner


def _internal(path):
    """bin/fleet-render-watch.py's `internal_clients(path)`; nothing when that file
    cannot be loaded (then every client is a person's)."""
    global _rule
    if _rule is None:
        try:
            src = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'fleet-render-watch.py')
            spec = importlib.util.spec_from_file_location('fleet_render_watch_rule', src)
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
            _rule = mod.internal_clients
        except Exception:  # noqa: BLE001  an install without the file: nobody is internal
            _rule = lambda _path: set()  # noqa: E731
    return _rule(path)


def persons(out):
    """The caller's rows of `list-clients -F fmt(<inner>)` output, people only."""
    rows, known = [], {}
    for line in out.splitlines():
        parts = line.split(SEP, 4)
        if len(parts) == 4 and parts[0].isdigit() and parts[1].isdigit():
            parts.append('')                  # an empty format whose last SEP a caller's .strip() ate
        if len(parts) < 5 or not (parts[0].isdigit() and parts[1].isdigit()):
            if line:
                rows.append(line)             # not ours to judge: a person
            continue
        pid, created, flags, path, inner = parts
        if 'control-mode' in flags.split(','):
            if path not in known:
                known[path] = _internal(path)
            if (pid, created) in known[path]:
                continue
        rows.append(inner)
    return rows


def person_clients(tmux, inner='', target=None, timeout=10):
    """One tmux call: the people's rows of `<tmux…> list-clients [-t target] -F inner`;
    None when tmux could not be asked (the caller decides what unknown means)."""
    argv = list(tmux) + ['list-clients'] + (['-t', target] if target else []) + ['-F', fmt(inner)]
    try:
        r = subprocess.run(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                           stderr=subprocess.DEVNULL, universal_newlines=True, timeout=timeout)
    except (OSError, subprocess.SubprocessError):
        return None
    return persons(r.stdout) if r.returncode == 0 else None


if __name__ == '__main__':
    import sys
    # fleet_clients.py <format> <tmux words…>: the people's rows, one a line
    # (rc 0 somebody · 1 nobody · 2 tmux could not be asked) — the selftest's seam.
    got = person_clients(sys.argv[2:] or ['tmux'], sys.argv[1] if len(sys.argv) > 1 else '')
    if got is None:
        sys.exit(2)
    for one in got:
        print(one)
    sys.exit(0 if got else 1)
