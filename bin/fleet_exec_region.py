"""fleet_exec_region.py — which agent this machine never starts, for Python.

The shell's one reader is fleet-lib.sh's fleet_exec_region /
fleet_agent_refused_here; this is the same rule for the Python that cannot
source it — the pod's updater sidecar (which then fetches no binary of an agent
the pod never starts) and the machine doctor (which then does not call that
missing binary broken). KEEP IN SYNC: fleet-exec-region-selftest.sh holds the
two to one answer.

  region            FLEET_EXEC_REGION, else its line in /etc/fleet-devnet.env
                    (FLEET_DEVNET_ENV); only cn / cn-codex count, anything else
                    is no region
  refused(agent)    None, or the one sentence the Claude launcher refuses with
  refused_tools()   the release.json components this machine never runs

Nothing set ⇒ no region ⇒ nothing refused ⇒ every caller as before.
"""
import os

REGIONS = ("cn", "cn-codex")
# a mainland pod whose Codex goes out through the central route starts no Claude
# at all, on any model (#5944); "cn" still starts Claude on a DeepSeek profile
REFUSED = {"cn-codex": ("claude",)}
WHY = {("cn-codex", "claude"):
       "this machine runs Codex only (FLEET_EXEC_REGION=cn-codex) — no Claude session starts here"}


def region(environ=None):
    e = os.environ if environ is None else environ
    r = e.get("FLEET_EXEC_REGION") or ""
    if not r:
        f = e.get("FLEET_DEVNET_ENV") or "/etc/fleet-devnet.env"
        try:
            with open(f) as fh:
                for line in fh:
                    if line.startswith("FLEET_EXEC_REGION="):
                        r = line.split("=", 1)[1].rstrip("\n")
                        break
        except OSError:
            pass
    return r if r in REGIONS else ""


def refused(agent, environ=None):
    return WHY.get((region(environ), agent))


def refused_tools(environ=None):
    return tuple(REFUSED.get(region(environ), ()))


if __name__ == "__main__":
    import sys
    if len(sys.argv) == 3 and sys.argv[1] == "refused":
        w = refused(sys.argv[2])
        if w:
            print(w)
            sys.exit(0)
        sys.exit(1)
    print(region())
