#!/usr/bin/env python3
"""fleet-pool-origin.py — whose session is this command line reopening?

A person at a managed login's shell types `codex fork <id> …` (or `resume`, or
`exec fork|resume`) for one of that login's own fleet sessions. bin/fleet-pool-run.sh
mints the command a pass under a new sid; an agent whose adapter row says
`resume_worker` 1 (Codex) then resends state its provider issued, and the
credential proxy (and, on the central route, the hub) sends that only to the
subscription that issued it — which it knows per WORKER. A pass under a worker
of its own knows nothing: 409 «Codex continuation source unknown». This says
which worker the pass must be minted as a new opening of.

    python3 -I fleet-pool-origin.py <agent> [the agent's arguments, as typed…]
        → stdout, one line: <fleet uuid>/<fleet id> TAB resume|fork TAB open|-
            <fleet uuid>/<fleet id>  the origin session's worker_id (fleet-mcp.py
                                     worker_id): this login's fleet and the ID that
                                     owns the conversation (fleet_id.owner_of)
            resume|fork              which of the two the person typed
            open                     the ID is not closed and the conversation is
                                     its newest segment — its fleet window may
                                     still write to it (`-` otherwise)
          exit 0
        exit 1, silent — anything else: an agent that needs none, no conversation
        id on the command line (a prompt, a name, --last, the picker), an id no ID
        of this login owns, no ledger, no fleet or more than one, any error, or the
        lookup taking over BOUND_S seconds. The caller then mints as it always did.

Reads only: the agent adapter table, $FLEET_CONF_DIR/ids (the ID ledger) and
$FLEET_CONF_DIR/fleets/<name>/identity. Prints nothing else, ever.
"""
import os
import re
import signal
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
BOUND_S = 2
UUID = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
# Options that take their value as the NEXT word (Codex CLI 0.178: the top level,
# resume, fork, exec, exec resume, exec fork). `--opt=value` and `-mVALUE` are one
# word; an option not listed is read as a switch. A miss here only ever means «no
# id found» or an id that was really a prompt — the mint as before, or a new
# conversation filed under a session of the person's own.
VALUED = frozenset("""-c --config --enable --disable --remote --remote-auth-token-env --env -i --image
    -m --model --local-provider -p --profile -s --sandbox -C --cd --add-dir -a --ask-for-approval
    --thread-source --color --output-schema -o --output-last-message --cyber-access-program""".split())
OUTER = ("exec", "e")   # a subcommand with a resume / fork of its own


def reopened(argv, resume, fork):
    """`[options] [exec] [options] resume|fork [options] <id> …` (the fork word
    replaces the resume word) → (id, "resume"|"fork"), or None."""
    how, outer, found, raw = "", False, "", False
    words = iter(argv)
    for a in words:
        if a == "--" and not raw:
            raw = True            # every later word is an argument, never an option
            continue
        if not raw and a.startswith("-") and a != "-":
            if how and a == "--last":
                return None       # the newest conversation: a word after it is the prompt
            if a in VALUED:
                next(words, None)
            continue
        if found:
            continue              # the prompt; options may still follow it
        if how:
            if not UUID.fullmatch(a.lower()):
                return None       # a session name, or a prompt for the picker
            found = a.lower()
        elif a in (resume, fork):
            how = "fork" if a == fork else "resume"
        elif a in OUTER and not outer:
            outer = True
        else:
            return None           # a prompt, another subcommand
    return (found, how) if found else None


def fleet_uuid(conf):
    """This login's fleet → its frozen UUID (fleets/<name>/identity line 1, written
    by fleet-lib.sh fleet_uuid at the fleet's first use — the half of every
    worker_id its sessions carry), or "": no configured fleet, or more than one.
    The ledger does not say which fleet a session ran in and a login has ONE
    fleet (EPIC #977), so two are never guessed between. A name with a `.` is a
    backup (fleet_each_conf); a flat <name>.conf is the old layout's."""
    base, found = os.path.join(conf, "fleets"), set()
    for name in os.listdir(base):
        if "." in name:
            continue
        flat = name not in ("fleet", "shell", "hub-defaults") and os.path.isfile(os.path.join(conf, name + ".conf"))
        if not (flat or os.path.isfile(os.path.join(base, name, "conf"))):
            continue
        try:
            with open(os.path.join(base, name, "identity"), encoding="utf-8") as fh:
                first = fh.readline().strip().lower()
        except OSError:
            continue
        if UUID.fullmatch(first):
            found.add(first)
    return found.pop() if len(found) == 1 else ""


def main(args):
    if not args:
        return 1
    sys.path.insert(0, HERE)   # -I leaves the script's directory out
    import fleet_agent_adapter
    row = fleet_agent_adapter.ADAPTERS.get(args[0])
    if not row or row["resume_worker"] != "1" or row["fork_replaces"] != "1":
        return 1               # needs none — or spells its resume as a flag, which nothing here reads yet
    got = reopened(args[1:], row["resume_flag"], row["fork_flag"])
    if not got:
        return 1
    native, how = got
    import fleet_id
    own = fleet_id.owner_of(native)
    if not own or not fleet_id.is_fid(own[0]):
        return 1
    fleet = fleet_uuid(fleet_id.conf_dir())
    if not fleet:
        return 1
    rec = own[3]
    live = rec["closed"] is None and bool(rec["segments"]) and rec["segments"][-1]["native"] == native
    sys.stdout.write("%s/%s\t%s\t%s\n" % (fleet, own[0], how, "open" if live else "-"))
    return 0


if __name__ == "__main__":
    signal.signal(signal.SIGALRM, lambda *_: os._exit(1))
    signal.alarm(BOUND_S)
    try:
        code = main(sys.argv[1:])
    except Exception:   # a ledger half written, a home that is gone: the mint as before
        code = 1
    sys.exit(code)
