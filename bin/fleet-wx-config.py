#!/usr/bin/env python3
"""Change three non-secret WeChat settings on the hub box, never export site.env.

Invoked only by fleet-hub-aws-deploy.sh's wx-notify mode. The same host keeps a
0600 backup. All process output is captured; only allowlisted receipts leave it.
"""
import argparse
import base64
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import tempfile

KEYS = ("CCQUOTA_WX_TPL_NEWREQ", "CCQUOTA_WX_TPL_NEWREQ_FIELDS", "CCQUOTA_WX_SUB_REVIEW")


def error_stage(error):
    return str(error) if isinstance(error, RuntimeError) else "local operation failed"


def file_values(path):
    values = dict(line.split(b"=", 1) for line in path.read_bytes().splitlines() if b"=" in line)
    return [values.get(k.encode(), b"").decode() for k in KEYS]


def validate(values, admin):
    for value in (values[0], values[2]):
        if not re.fullmatch(r"[A-Za-z0-9_-]{20,100}", value):
            raise ValueError("template IDs must be registered WeChat IDs")
    fields = values[1].split(",")
    if not 2 <= len(fields) <= 5 or any(not re.fullmatch(r"[a-z_]+[0-9]+=(platform|person|time|count)", f) for f in fields):
        raise ValueError("invalid new-request field mapping")
    if len({f.split("=")[0] for f in fields}) != len(fields):
        raise ValueError("duplicate template field")
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9-]{0,38}", admin):
        raise ValueError("name one administrator GitHub login")


def replace_keys(original, values):
    # Keep unrelated lines byte for byte, including comments and credentials.
    chosen = dict(zip(KEYS, values))
    out, seen = [], set()
    for line in original.splitlines(keepends=True):
        key = line.split(b"=", 1)[0].decode("ascii", errors="replace")
        if key not in chosen:
            out.append(line)
        elif key not in seen:
            out.append((key + "=" + chosen[key] + "\n").encode())
            seen.add(key)
    if out and not out[-1].endswith(b"\n"):
        out.append(b"\n")
    out += [(key + "=" + chosen[key] + "\n").encode() for key in KEYS if key not in seen]
    return b"".join(out)


def atomic_write(path, content, owner):
    fd, tmp = tempfile.mkstemp(prefix=".wx-notify-", dir=path.parent)
    try:
        os.fchmod(fd, 0o600)
        os.fchown(fd, owner.st_uid, owner.st_gid)
        with os.fdopen(fd, "wb") as f:
            f.write(content)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


class Rollout:
    def __init__(self, repo, conf, values, admin):
        self.repo, self.conf = Path(repo), Path(conf)
        self.site = self.conf.parent / "secrets/site.env"
        self.values, self.admin = values, admin
        self.k = ["k3s", "kubectl", "-n", "fleet-hub"]
        # the hub's env Secret: with the credential gateway's remote wiring on
        # (CREDGATE_REMOTE=1 in deploy.env, claude-fleet#5921) bootstrap writes the
        # hub's env as ccquota-site-env-remote and the hub reads that one
        self.secret = "ccquota-site-env"

    def resolve_site(self):
        # bootstrap sources this root-owned file and allows SECRETS_DIR to
        # differ from its default. Read the same setting, never assume the
        # deploy.env parent is the directory whose secrets bootstrap applies.
        script = ('set -e; . "$1"; printf "%s\\n" "${SECRETS_DIR:-/etc/fleet-core/secrets}"; '
                  'case ${CREDGATE_REMOTE:-0} in 1) echo remote ;; *) echo embedded ;; esac')
        raw = self.run(["bash", "-c", script, "wx-config", str(self.conf)],
                       "resolve bootstrap secrets directory", timeout=30)
        directory, _, wiring = raw.removesuffix("\n").rpartition("\n")
        if wiring not in ("remote", "embedded") or "\n" in directory or "\r" in directory or not Path(directory).is_absolute():
            raise RuntimeError("bootstrap secrets directory is not one absolute path")
        self.site = Path(directory) / "site.env"
        self.secret = "ccquota-site-env-remote" if wiring == "remote" else "ccquota-site-env"

    def run(self, argv, stage, timeout=900, env=None):
        print("wx-notify: " + stage, flush=True)
        try:
            p = subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                 text=True, start_new_session=True, env=env)
            try:
                stdout, stderr = p.communicate(timeout=timeout)
            except BaseException:
                # Kill the entire bootstrap/kubectl process group before undoing
                # its work, so a timed-out child cannot race the rollback.
                try:
                    os.killpg(p.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                p.communicate()
                raise
        except (OSError, subprocess.TimeoutExpired):
            raise RuntimeError(stage + " could not complete") from None
        if p.returncode:
            code = re.search(r"errcode [0-9]+", stderr)
            hint = " (" + code[0] + ")" if code else ""
            for safe in ("administrator has no followed service-account identity", "named administrator not found", "flag provided but not defined"):
                if safe in stderr:
                    hint = " (" + safe + ")"
            raise RuntimeError(stage + " failed" + hint)
        return stdout

    def pods(self):
        data = json.loads(self.run(self.k + ["get", "pods", "-l", "app=ccquota-hub", "-o", "json"], "list hub pods"))
        return [p["metadata"]["name"] for p in data["items"] if not p["metadata"].get("deletionTimestamp") and p["status"].get("phase") == "Running"]

    def probe(self, pod, dry, overrides=False):
        args = self.k + ["exec", pod, "-c", "ccquota", "--"]
        if overrides:
            args += ["env"] + [key + "=" + value for key, value in zip(KEYS, self.values)]
        args += ["ccquota", "hub", "--probe-wx-newreq", self.admin]
        if dry:
            args += ["--probe-wx-dry-run"]
        raw = self.run(args, "WeChat preflight" if dry else "WeChat real send", 90)
        receipt = json.loads(raw)
        if receipt.get("template_id") != self.values[0] or receipt.get("subscription_id") != self.values[2] or receipt.get("sent") != (not dry) or receipt.get("errcode") != 0:
            raise RuntimeError("WeChat probe returned an unexpected receipt")
        return {k: receipt[k] for k in ("template_id", "subscription_id", "sent", "errcode")}

    def verify_review(self):
        # No configuration writes, restarts, subscription calls or SDK ticket.
        validate(self.values, self.admin)
        pods = self.pods()
        if not pods:
            raise RuntimeError("no running hub pods")
        raw = self.run(self.k + ["exec", pods[0], "-c", "ccquota", "--",
                       "ccquota", "hub", "--probe-wx-review", self.admin],
                       "WeChat review fallback real send", 90)
        receipt = json.loads(raw)
        if not re.fullmatch(r"[A-Za-z0-9_-]{20,100}", receipt.get("template_id", "")) or receipt.get("sent") is not True or receipt.get("errcode") != 0:
            raise RuntimeError("review fallback probe returned an unexpected receipt")
        print(json.dumps({k: receipt[k] for k in ("template_id", "sent", "errcode")}), flush=True)

    def apply(self):
        old = self.pods()
        env = os.environ.copy()
        env["FLEET_CORE_CONF"] = str(self.conf)
        # bootstrap reads secrets locally; its output never becomes an artifact.
        self.run(["bash", str(self.repo / "deploy/aws/k3s-box/bootstrap.sh"), "apply"],
                 "bootstrap apply", timeout=600, env=env)
        # envFrom Secret changes do not restart a Deployment on their own.
        self.run(self.k + ["rollout", "restart", "deployment/ccquota-hub"], "restart hub")
        self.run(self.k + ["rollout", "status", "deployment/ccquota-hub", "--timeout=10m"], "wait for hub")
        if old:
            self.run(self.k + ["wait", "--for=delete"] + ["pod/" + p for p in old] + ["--timeout=180s"], "wait for old hub pods", 200)

    def live_values(self):
        pods = self.pods()
        if not pods:
            raise RuntimeError("no running hub pods")
        # Print only the three named, non-secret values inside each container.
        script = "printf '%s\\n' " + " ".join('"${' + k + '-}"' for k in KEYS)
        return {pod: self.run(self.k + ["exec", pod, "-c", "ccquota", "--", "sh", "-c", script], "read live template settings").splitlines() for pod in pods}

    def verify_env(self, expected):
        live = self.live_values()
        for got in live.values():
            if got != list(expected):
                raise RuntimeError("live template settings differ from the requested values")
        return list(live)

    def inspect(self):
        # Comparisons only: not even a misplaced secret in one of these keys
        # can escape through diagnostics. No config write or message send.
        validate(self.values, self.admin)
        self.resolve_site()
        current = file_values(self.site)
        backups = sorted(self.site.parent.glob("wx-notify-backup-*/site.env"), key=lambda p: p.stat().st_mtime)
        prior = file_values(backups[-1]) if backups else None
        live = self.live_values()
        deployment = json.loads(self.run(self.k + ["get", "deployment", "ccquota-hub", "-o", "json"], "read template setting sources"))
        container = next(c for c in deployment["spec"]["template"]["spec"]["containers"] if c["name"] == "ccquota")
        explicit = {e["name"]: e for e in container.get("env", []) if e["name"] in KEYS}
        path = "".join('{.data.' + key + '}{"\\n"}' for key in KEYS)
        encoded = self.run(self.k + ["get", "secret", self.secret, "-o", "jsonpath=" + path], "compare three Secret keys").splitlines()
        secret_values = [base64.b64decode(value, validate=True).decode() for value in encoded]
        def matches(values):
            return {key: {"present": i < len(values) and bool(values[i]),
                          "matches_site": i < len(values) and values[i] == current[i],
                          "matches_requested": i < len(values) and values[i] == self.values[i],
                          "matches_latest_backup": prior is not None and i < len(values) and values[i] == prior[i]}
                    for i, key in enumerate(KEYS)}
        print(json.dumps({"inspection": True, "site_env_path": str(self.site), "secret_name": self.secret, "backup_count": len(backups),
            "site_matches_requested": current == list(self.values),
            "site_matches_latest_backup": current == prior,
            "site_keys": matches(current),
            "secret_keys": matches(secret_values),
            "explicit_env_keys": list(explicit),
            "env_sources": container.get("envFrom", []),
            "pods": [{"name": pod, "matches_site": values == current,
                      "matches_requested": values == list(self.values),
                      "matches_latest_backup": values == prior, "value_count": len(values),
                      "keys": matches(values)} for pod, values in live.items()]}), flush=True)

    def execute(self):
        validate(self.values, self.admin)
        self.resolve_site()
        if self.site.is_symlink() or not self.site.is_file():
            raise RuntimeError("site.env must be an existing regular file")
        pods = self.pods()
        if not pods:
            raise RuntimeError("no running hub pods")
        self.probe(pods[0], dry=True, overrides=True)
        before = list(self.live_values().values())
        if not before or len(before[0]) != len(KEYS) or any(values != before[0] for values in before):
            raise RuntimeError("running pods disagree before rollout; inspect configuration sources first")
        # site.env is one source; absent keys can inherit a ConfigMap or an
        # explicit Deployment env entry. Rollback must restore effective values.
        original_live = before[0]
        original, owner = self.site.read_bytes(), self.site.stat()
        backup_dir = Path(tempfile.mkdtemp(prefix="wx-notify-backup-", dir=self.site.parent))
        backup = backup_dir / "site.env"
        atomic_write(backup, original, owner)
        try:
            atomic_write(self.site, replace_keys(original, self.values), owner)
            self.apply()
            pods = self.verify_env(self.values)
            result = self.probe(pods[0], dry=False)
        except Exception as failure:
            print("wx-notify: transaction failed: " + error_stage(failure), flush=True)
            try:
                atomic_write(self.site, original, owner)
                self.apply()
                self.verify_env(original_live)
                print("wx-notify: failed; original site.env restored and running pods verified", flush=True)
            except Exception as rollback_failure:
                print("wx-notify: rollback failed: " + error_stage(rollback_failure), flush=True)
                raise RuntimeError("ROLLBACK FAILED; inspect the hub and retained backup on the box") from None
            raise
        # The backup stays on this root-only host for deliberate rollback.
        print("wx-notify: applied on all running hub pods; backup retained on the box", flush=True)
        print(json.dumps(result), flush=True)


def main():
    def interrupted(signum, frame):
        # Give an interrupted transaction a chance to restore the old config.
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        signal.signal(signal.SIGINT, signal.SIG_IGN)
        raise RuntimeError("wx-notify: interrupted")

    signal.signal(signal.SIGTERM, interrupted)
    signal.signal(signal.SIGINT, interrupted)
    p = argparse.ArgumentParser(description=__doc__)
    for key in ("repo", "conf", "newreq", "fields", "review-sub", "admin"):
        p.add_argument("--" + key, required=True)
    mode = p.add_mutually_exclusive_group()
    mode.add_argument("--verify-review", action="store_true", help="send one labelled review fallback test; never change configuration")
    mode.add_argument("--inspect", action="store_true", help="compare only the three keys and latest backup; never write or send")
    a = p.parse_args()
    try:
        rollout = Rollout(a.repo, a.conf, (a.newreq, a.fields, a.review_sub), a.admin)
        if a.verify_review:
            rollout.verify_review()
        elif a.inspect:
            rollout.inspect()
        else:
            rollout.execute()
    except (ValueError, OSError, RuntimeError, subprocess.TimeoutExpired):
        # Exception details can contain subprocess output or JSON; never echo it.
        import sys
        error = sys.exc_info()[1]
        print(str(error) if isinstance(error, RuntimeError) else "wx-notify: invalid input or local operation failed", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
