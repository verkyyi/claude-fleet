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
  bare_agent(agent) True when a plain `agent` outside any session goes through
                    bin/pod-agent/<agent> (a hub pass, bin/fleet-codex-bare.sh):
                    FLEET_POD_BARE_AGENTS names it, or, none named, the region is
                    cn-codex and the agent is codex — the shim's bare_agent_here

Nothing set ⇒ no region ⇒ nothing refused ⇒ every caller as before.
"""
import os

REGIONS = ("cn", "cn-codex")
# a mainland pod whose Codex goes out through the central route starts no Claude
# at all, on any model (#5944); "cn" still starts Claude on a DeepSeek profile
REFUSED = {"cn-codex": ("claude",)}
WHY = {("cn-codex", "claude"):
       "this machine runs Codex only (FLEET_EXEC_REGION=cn-codex) — no Claude session starts here"}


def _setting(key, e):
    """<key> from the environment, else its first line in the devnet env file."""
    v = e.get(key) or ""
    if not v:
        f = e.get("FLEET_DEVNET_ENV") or "/etc/fleet-devnet.env"
        try:
            with open(f) as fh:
                for line in fh:
                    if line.startswith(key + "="):
                        v = line.split("=", 1)[1].rstrip("\n")
                        break
        except OSError:
            pass
    return v


def region(environ=None):
    r = _setting("FLEET_EXEC_REGION", os.environ if environ is None else environ)
    return r if r in REGIONS else ""


def bare_agent(agent, environ=None):
    e = os.environ if environ is None else environ
    named = _setting("FLEET_POD_BARE_AGENTS", e)
    if named:
        return agent in named.split(",")
    return agent == "codex" and region(e) == "cn-codex"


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
    if len(sys.argv) == 3 and sys.argv[1] == "bare":
        sys.exit(0 if bare_agent(sys.argv[2]) else 1)
    print(region())
