#!/usr/bin/env python3
# selftest-entry
"""bin/fleet-registry-copy.py against two fake registries in this process.

The hub image's mainland copy (release-images.yml «hub image · ACR») used
`docker buildx imagetools create` under `timeout 240`: a big layer on a slow
link restarted from byte 0 on every try (prod-9d6c909, 3 × exit 124). The copy
is now layer by layer, chunked and resumable. Here:

A  an index of two platforms: an already-present blob is skipped, the rest is
   copied in chunks; the destination drops one PATCH's answer and the source
   stalls once mid-blob — both RESUME from the upload session's Range (never
   from 0); the copy's tag answers the SOURCE's digest; the source's redirect
   (ECR → S3) is followed without our Authorization; nothing secret is printed.
B  the destination forgets the upload session ⇒ that blob starts over and the
   copy still ends green; a registry that refuses chunked PATCH gets one PUT.
C  a source too slow for --deadline ⇒ exit 3, the message names the blob and
   how far it got.
D  a source blob that does not hash to its digest ⇒ refused by the
   destination, exit 1.
E  no login for a registry that asks for one ⇒ exit 1, said; a bad ref ⇒ 2.
G  a stall before the first chunk: the empty session's `0-0` (distribution's
   answer) resumes at 0, never at byte 1; a `0-0` over real bytes is realigned
   by the 416's Range.
H  an exception in a worker that is not a Stall stops the copy, no manifest.
I  resumes that each moved bytes do not count against the restart cap.
J  a HEAD answered 5xx is retried.
K  a destination losing large PATCHes before storing any bytes gets smaller
   chunks, with or without an upload session left to resume.
L  long uploads renew the connection between requests. A dropped PATCH reply
   followed by a failed status read keeps the destination's progress.
F  release-images.yml's hub-acr job copies with this script, not imagetools.
"""
import base64
import hashlib
import http.server
import io
import json
import os
import re
import sys
import tempfile
import threading
import time
import uuid
from contextlib import redirect_stderr, redirect_stdout
from unittest.mock import patch

BIN = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, BIN)
import importlib.util  # noqa: E402

spec = importlib.util.spec_from_file_location("frc", os.path.join(BIN, "fleet-registry-copy.py"))
frc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(frc)

fails = 0


def check(cond, what):
    global fails
    print(("PASS " if cond else "FAIL ") + what)
    if not cond:
        fails += 1


SRC_PW = "src-secret-pw-123"
DST_PW = "dst-secret-pw-456"
TOKEN = "tok-secret-789"


def sha(b):
    return "sha256:" + hashlib.sha256(b).hexdigest()


class Store:
    def __init__(self):
        self.blobs, self.manifests, self.tags, self.uploads = {}, {}, {}, {}
        self.faults = {}          # name → remaining count
        self.log = []
        self.slow = 0.0           # seconds per 64 KiB on blob GET
        self.corrupt = set()      # digests served wrong
        self.no_chunks = False    # refuse a chunked PATCH (a monolithic-only registry)

    def fault(self, name):
        n = self.faults.get(name, 0)
        if n > 0:
            self.faults[name] = n - 1
            return True
        return False


def make_handler(store, kind, port_box):
    class H(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *a):
            pass

        def send(self, code, body=b"", headers=None):
            self.send_response(code)
            for k, v in (headers or {}).items():
                self.send_header(k, v)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(body)

        def body(self):
            n = int(self.headers.get("Content-Length") or 0)
            return self.rfile.read(n) if n else b""

        def authed(self):
            a = self.headers.get("Authorization") or ""
            if kind == "src":
                ok = a == "Basic " + base64.b64encode(f"s:{SRC_PW}".encode()).decode()
                if not ok:
                    self.send(401, b"{}", {"WWW-Authenticate": 'Basic realm="src"'})
                return ok
            ok = a == "Bearer " + TOKEN
            if not ok:
                realm = f"http://127.0.0.1:{port_box[0]}/token"
                self.send(401, b"{}", {"WWW-Authenticate": f'Bearer realm="{realm}",service="fake"'})
            return ok

        def do_GET(self):
            p = self.path
            store.log.append(("GET", p, self.headers.get("Authorization")))
            if p.startswith("/token"):
                ok = self.headers.get("Authorization") == "Basic " + base64.b64encode(f"d:{DST_PW}".encode()).decode()
                ok = ok and "scope=repository%3Ad%2Fimg%3Apull%2Cpush" in p
                return self.send(200 if ok else 403, json.dumps({"token": TOKEN}).encode() if ok else b"{}")
            if p.startswith("/s3/"):
                if self.headers.get("Authorization"):
                    return self.send(400, b"both auth mechanisms")
                return self.serve_blob(p[4:])
            if not self.authed():
                return
            m = re.match(r"/v2/(.+)/manifests/(.+)$", p)
            if m:
                return self.serve_manifest(m.group(2))
            m = re.match(r"/v2/(.+)/blobs/(sha256:[0-9a-f]+)$", p)
            if m:
                return self.send(307, b"", {"Location": f"/s3/{m.group(2)}"})
            m = re.match(r"/v2/(.+)/blobs/uploads/([0-9a-f-]+)", p)
            if m:
                u = m.group(2)
                if u not in store.uploads or store.fault("status-gone"):
                    store.uploads.pop(u, None)
                    return self.send(404, b'{"errors":[{"code":"BLOB_UPLOAD_UNKNOWN"}]}')
                if store.fault("status-503"):
                    return self.send(503, b"status temporarily unavailable")
                n = len(store.uploads[u])
                if store.fault("status-lie-0"):
                    n = 0
                # distribution's own answer: an EMPTY session says `0-0` too
                h = {"Location": f"/v2/d/img/blobs/uploads/{u}", "Range": f"0-{n - 1}" if n else "0-0"}
                return self.send(204, b"", h)
            self.send(404)

        do_HEAD = None

        def serve_manifest(self, ref):
            d = store.tags.get(ref, ref)
            if d not in store.manifests:
                return self.send(404)
            body, mt = store.manifests[d]
            self.send(200, body, {"Content-Type": mt, "Docker-Content-Digest": d})

        def serve_blob(self, d):
            if d not in store.blobs:
                return self.send(404)
            data = store.blobs[d]
            if d in store.corrupt:
                data = b"X" + data[1:]
            start = 0
            rng = self.headers.get("Range")
            if rng:
                start = int(re.match(r"bytes=(\d+)-", rng).group(1))
            part = data[start:]
            self.send_response(206 if rng else 200)
            self.send_header("Content-Length", str(len(part)))
            self.end_headers()
            stall_at = -1
            if start == 0 and len(part) > 1024 * 1024:
                if store.fault("src-stall-first"):
                    stall_at = 0           # before the first byte: no chunk has reached the destination
                elif store.fault("src-stall"):
                    stall_at = len(part) // 2
            off = 0
            try:
                while off < len(part):
                    if stall_at >= 0 and off >= stall_at:
                        time.sleep(3)      # > the client's --stall: it gives up on this read
                        return
                    piece = part[off:off + 65536]
                    self.wfile.write(piece)
                    off += len(piece)
                    if store.slow:
                        time.sleep(store.slow)
            except (BrokenPipeError, ConnectionResetError):
                pass
            self.close_connection = True

        def do_POST(self):
            store.log.append(("POST", self.path, None))
            self.body()
            if not self.authed():
                return
            if re.match(r"/v2/d/img/blobs/uploads/$", self.path):
                u = str(uuid.uuid4())
                store.uploads[u] = bytearray()
                return self.send(202, b"", {"Location": f"/v2/d/img/blobs/uploads/{u}"})
            self.send(404)

        def do_PATCH(self):
            data = self.body()
            store.log.append(("PATCH", self.path, self.headers.get("Content-Range")))
            if not self.authed():
                return
            m = re.match(r"/v2/d/img/blobs/uploads/([0-9a-f-]+)", self.path)
            if not m or m.group(1) not in store.uploads:
                return self.send(404)
            buf = store.uploads[m.group(1)]
            if store.no_chunks:
                return self.send(416, b"")
            if len(data) > 512 * 1024 and store.fault("reject-large"):
                # A slow destination loses a large PATCH before accepting
                # any of it. Sometimes even the upload session is lost.
                if store.fault("forget-upload"):
                    del store.uploads[m.group(1)]
                return self.send(504, b"upload stalled")
            start = int(self.headers["Content-Range"].split("-")[0])
            if start != len(buf):
                return self.send(416, b"", {"Range": f"0-{len(buf) - 1}"})
            buf += data
            if len(buf) > 2 * 1024 * 1024 and store.fault("dst-drop"):
                # stored, but the answer never comes: the client must ask the session
                self.close_connection = True
                self.wfile.flush()
                self.connection.close()
                return
            self.send(202, b"", {"Location": self.path.split("?")[0], "Range": f"0-{len(buf) - 1}"})

        def do_PUT(self):
            data = self.body()
            store.log.append(("PUT", self.path, None))
            if not self.authed():
                return
            m = re.match(r"/v2/d/img/blobs/uploads/([0-9a-f-]+)\?digest=(.+)$", self.path)
            if m:
                u, d = m.group(1), m.group(2).replace("%3A", ":")
                buf = bytes(store.uploads.pop(u, b"")) + data
                if sha(buf) != d:
                    return self.send(400, b'{"errors":[{"code":"DIGEST_INVALID"}]}')
                store.blobs[d] = buf
                return self.send(201, b"", {"Docker-Content-Digest": d})
            m = re.match(r"/v2/d/img/manifests/(.+)$", self.path)
            if m:
                ref = m.group(1)
                d = sha(data)
                if ref.startswith("sha256:") and ref != d:
                    return self.send(400, b"digest mismatch")
                pj = json.loads(data)
                for b in [pj.get("config")] + list(pj.get("layers", [])):
                    if b and b["digest"] not in store.blobs:
                        return self.send(400, b'{"errors":[{"code":"BLOB_UNKNOWN"}]}')
                for c in pj.get("manifests", []):
                    if c["digest"] not in store.manifests:
                        return self.send(400, b'{"errors":[{"code":"MANIFEST_BLOB_UNKNOWN"}]}')
                store.manifests[d] = (data, self.headers.get("Content-Type"))
                if not ref.startswith("sha256:"):
                    store.tags[ref] = d
                return self.send(201, b"", {"Docker-Content-Digest": d})
            self.send(404)

    def head(self):
        p = self.path
        store.log.append(("HEAD", p, None))
        if not self.authed():
            return
        m = re.match(r"/v2/(.+)/blobs/(sha256:[0-9a-f]+)$", p)
        if m:
            d = m.group(2)
            if store.fault("head-5xx"):
                return self.send(503)
            return self.send(200 if d in store.blobs else 404)
        m = re.match(r"/v2/(.+)/manifests/(.+)$", p)
        if m:
            return self.serve_manifest(m.group(2))
        self.send(404)

    H.do_HEAD = head
    return H


def serve(store, kind):
    box = [0]
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), make_handler(store, kind, box))
    srv.daemon_threads = True
    box[0] = srv.server_address[1]
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv, f"127.0.0.1:{box[0]}"


def build_image(store):
    """An index of two platforms sharing a base layer; returns its digest."""
    rnd = lambda n, seed: hashlib.sha256(seed).digest() * (n // 32) + hashlib.sha256(seed).digest()[: n % 32]
    base = rnd(300_000, b"base")
    big = os.urandom(5 * 1024 * 1024 + 123)
    small = rnd(40_000, b"small")
    children = []
    for arch, layers in (("amd64", [base, big]), ("arm64", [base, small])):
        cfg = json.dumps({"architecture": arch, "os": "linux"}).encode()
        store.blobs[sha(cfg)] = cfg
        ls = []
        for l in layers:
            store.blobs[sha(l)] = l
            ls.append({"mediaType": "application/vnd.oci.image.layer.v1.tar+gzip", "digest": sha(l), "size": len(l)})
        man = json.dumps({"schemaVersion": 2, "mediaType": "application/vnd.oci.image.manifest.v1+json",
                          "config": {"mediaType": "application/vnd.oci.image.config.v1+json", "digest": sha(cfg), "size": len(cfg)},
                          "layers": ls}).encode()
        store.manifests[sha(man)] = (man, "application/vnd.oci.image.manifest.v1+json")
        children.append({"mediaType": "application/vnd.oci.image.manifest.v1+json", "digest": sha(man),
                         "size": len(man), "platform": {"architecture": arch, "os": "linux"}})
    idx = json.dumps({"schemaVersion": 2, "mediaType": "application/vnd.oci.image.index.v1+json",
                      "manifests": children}).encode()
    store.manifests[sha(idx)] = (idx, "application/vnd.oci.image.index.v1+json")
    return sha(idx), sha(base), sha(big)


def auth_file(d, src_host, dst_host, with_dst=True):
    auths = {src_host: {"auth": base64.b64encode(f"s:{SRC_PW}".encode()).decode()}}
    if with_dst:
        auths["https://" + dst_host] = {"auth": base64.b64encode(f"d:{DST_PW}".encode()).decode()}
    p = os.path.join(d, f"config-{int(with_dst)}.json")
    with open(p, "w") as f:
        json.dump({"auths": auths}, f)
    return p


def run(args):
    out, err = io.StringIO(), io.StringIO()
    with redirect_stdout(out), redirect_stderr(err):
        rc = frc.main(args)
    return rc, out.getvalue(), err.getvalue()


def fresh():
    s, d = Store(), Store()
    ssrv, sh = serve(s, "src")
    dsrv, dh = serve(d, "dst")
    digest, base, big = build_image(s)
    return s, d, sh, dh, digest, base, big, (ssrv, dsrv)


with tempfile.TemporaryDirectory() as tmp:
    # L: no wall-clock wait or connection to a live registry.
    with patch.object(frc.time, "monotonic", return_value=10) as clock:
        regs = [frc.Registry("local", "img", push, tmp, set(), 2) for push in (True, False)]
        dst, src = regs
        key = ("https", "local")
        upload, read = dst._conn(*key), src._conn(*key)
        clock.return_value += 30
        check(dst._conn(*key) is upload, "L: short transfers reuse the destination connection")
        clock.return_value += 480
        with patch.object(upload, "close", wraps=upload.close) as closed:
            check(dst._conn(*key) is not upload and closed.call_count == 1,
                  "L: the destination connection is retired between requests")
        check(src._conn(*key) is read, "L: the read connection is unchanged")
        for registry in regs:
            registry._drop(*key)

    s, d, sh, dh, digest, base, big, srvs = fresh()
    d.faults.update({"dst-drop": 1, "status-503": 2})
    af = auth_file(tmp, sh, dh)
    # Force a fresh connection on every request, including after the 503s.
    with patch.object(frc.BlobCopy, "BACKOFF", 0.01), patch.object(frc, "PUSH_CONN_TTL", 0):
        rc, out, err = run([f"{sh}/s/img@{digest}", f"{dh}/d/img:t", "--auth-file", af,
                            "--plain-http", f"{sh},{dh}", "--chunk-mib", "1", "--jobs", "1"])
    attempts = [path for m, path, _ in d.log if m == "GET" and "/blobs/uploads/" in path]
    check(len(attempts) == 3 and len(set(attempts)) == 1,
          "L: transient errors retry the same status request")
    check(sum(m == "POST" for m, _, _ in d.log) == len(s.blobs) and "resuming at" in out,
          "L: a failed progress read does not restart a live upload")
    check(rc == 0 and d.tags.get("t") == digest and d.blobs.get(big) == s.blobs[big],
          "L: the resumed image and its largest blob match the originals")

    s, d, sh, dh, digest, base, big, srvs = fresh()
    d.faults.update({"dst-drop": 1, "status-503": 10})
    af = auth_file(tmp, sh, dh)
    with patch.object(frc.BlobCopy, "BACKOFF", 0.01):
        rc, out, err = run([f"{sh}/s/img@{digest}", f"{dh}/d/img:t", "--auth-file", af,
                            "--plain-http", f"{sh},{dh}", "--chunk-mib", "1", "--jobs", "1"])
    check(d.faults["status-503"] == 7 and "status is still unknown" in out
          and rc == 0 and d.tags.get("t") == digest,
          "L: three unavailable reads use the bounded fallback with the original digest")

    # A
    s, d, sh, dh, digest, base, big, srvs = fresh()
    d.blobs[base] = s.blobs[base]                # already there ⇒ skipped
    s.faults["src-stall"] = 1
    d.faults["dst-drop"] = 1
    af = auth_file(tmp, sh, dh)
    rc, out, err = run([f"{sh}/s/img@{digest}", f"{dh}/d/img:prod-abc1234", "--auth-file", af,
                        "--plain-http", f"{sh},{dh}", "--chunk-mib", "1", "--stall", "1", "--jobs", "2"])
    print(out, err, sep="\n")
    check(rc == 0, "A: the copy ends 0")
    check(d.tags.get("prod-abc1234") == digest, "A: the tag answers the SOURCE's digest (byte-for-byte index)")
    check(all(dd in d.blobs and d.blobs[dd] == s.blobs[dd] for dd in s.blobs), "A: every blob is at the destination, intact")
    check(f"blob {frc.short(base)}" in out and "skipped" in out, "A: the blob already there is skipped")
    patches = [cr for m, p, cr in d.log if m == "PATCH"]
    restarts_from_zero = sum(1 for cr in patches if cr.startswith("0-")) - 4  # 4 uploads (2 cfg, big, small) start at 0
    check("resum" in out and restarts_from_zero <= 0, f"A: a drop and a stall RESUME, never restart from 0 (extra 0-starts {restarts_from_zero})")
    check(any("source" in line and "resuming" in line for line in out.splitlines()), "A: the source's stall is named as the source's")
    check(not any(p.startswith("/s3/") and a for m, p, a in s.log), "A: the redirect is followed without Authorization")
    check(all(x not in out + err for x in (SRC_PW, DST_PW, TOKEN)), "A: no password or token printed")
    check(re.search(r"done: .* in [0-9.]+s", out) is not None, "A: the end line gives the time")

    # B
    s, d, sh, dh, digest, base, big, srvs = fresh()
    d.faults["dst-drop"] = 1
    d.faults["status-gone"] = 1
    af = auth_file(tmp, sh, dh)
    rc, out, err = run([f"{sh}/s/img@{digest}", f"{dh}/d/img:t", "--auth-file", af,
                        "--plain-http", f"{sh},{dh}", "--chunk-mib", "1", "--stall", "1", "--jobs", "1"])
    check(rc == 0 and d.tags.get("t") == digest, "B: a forgotten upload session starts that blob over, copy green")
    check("the upload session is gone, starting this blob over" in out
          and sum(m == "GET" and "/blobs/uploads/" in p for m, p, _ in d.log) == 1,
          "B: a confirmed missing upload needs no status retry")

    # C
    s, d, sh, dh, digest, base, big, srvs = fresh()
    s.slow = 0.05
    af = auth_file(tmp, sh, dh)
    rc, out, err = run([f"{sh}/s/img@{digest}", f"{dh}/d/img:t", "--auth-file", af,
                        "--plain-http", f"{sh},{dh}", "--chunk-mib", "1", "--stall", "5", "--deadline", "2", "--jobs", "1"])
    check(rc == 3, f"C: a deadline passed ⇒ exit 3 (got {rc})")
    check(frc.short(big) in err and "MiB" in err, "C: the message names the blob and how far it got")

    # D
    s, d, sh, dh, digest, base, big, srvs = fresh()
    s.corrupt.add(big)
    af = auth_file(tmp, sh, dh)
    rc, out, err = run([f"{sh}/s/img@{digest}", f"{dh}/d/img:t", "--auth-file", af,
                        "--plain-http", f"{sh},{dh}", "--chunk-mib", "2", "--stall", "5"])
    check(rc == 1 and "another digest" in err, "D: a blob that does not hash to its digest is refused, exit 1")
    check("t" not in d.tags, "D: no tag written")

    # B2
    s, d, sh, dh, digest, base, big, srvs = fresh()
    d.no_chunks = True
    af = auth_file(tmp, sh, dh)
    rc, out, err = run([f"{sh}/s/img@{digest}", f"{dh}/d/img:t", "--auth-file", af,
                        "--plain-http", f"{sh},{dh}", "--chunk-mib", "1", "--stall", "5"])
    check(rc == 0 and d.tags.get("t") == digest and "one PUT" in out,
          "B2: a registry that refuses chunks gets each blob in one PUT, copy green")

    # G (review #5926-1): an empty session's `0-0` is read as 0, never «byte 1 next»
    s, d, sh, dh, digest, base, big, srvs = fresh()
    s.faults["src-stall-first"] = 1
    af = auth_file(tmp, sh, dh)
    rc, out, err = run([f"{sh}/s/img@{digest}", f"{dh}/d/img:t", "--auth-file", af,
                        "--plain-http", f"{sh},{dh}", "--chunk-mib", "1", "--stall", "1", "--jobs", "1"])
    check(rc == 0 and d.tags.get("t") == digest, f"G: a stall before the first chunk (session `0-0`) resumes at 0, copy green ({err.strip()[-160:]})")
    check("resuming at 0.0 MiB" in out and not any(m == "PATCH" and cr and cr.startswith("1-") for m, _, cr in d.log),
          "G: no PATCH ever starts at byte 1")
    # a session that holds bytes but says `0-0`: the PATCH from 0 gets 416 + the true Range ⇒ realigned
    s, d, sh, dh, digest, base, big, srvs = fresh()
    d.faults["dst-drop"] = 1
    d.faults["status-lie-0"] = 1
    af = auth_file(tmp, sh, dh)
    rc, out, err = run([f"{sh}/s/img@{digest}", f"{dh}/d/img:t", "--auth-file", af,
                        "--plain-http", f"{sh},{dh}", "--chunk-mib", "1", "--stall", "1", "--jobs", "1"])
    check(rc == 0 and d.tags.get("t") == digest and "realigning at" in out,
          f"G: an ambiguous `0-0` over real bytes realigns on the 416's Range, copy green ({err.strip()[-160:]})")

    # H (review #5926-1): a worker's unexpected exception stops the copy — no manifest, no tag
    s, d, sh, dh, digest, base, big, srvs = fresh()
    af = auth_file(tmp, sh, dh)
    real_run = frc.BlobCopy.run

    def boom(self):
        if self.digest == big:
            raise OSError("synthetic socket failure outside a Stall")
        return real_run(self)
    frc.BlobCopy.run = boom
    try:
        rc, out, err = run([f"{sh}/s/img@{digest}", f"{dh}/d/img:t", "--auth-file", af,
                            "--plain-http", f"{sh},{dh}", "--chunk-mib", "1", "--stall", "5"])
    finally:
        frc.BlobCopy.run = real_run
    check(rc == 1 and "OSError" in err and frc.short(big) in err, f"H: a worker's OSError is red, naming the blob ({err.strip()})")
    check("t" not in d.tags and not any(m == "PUT" and "/manifests/" in p for m, p, _ in d.log),
          "H: no manifest written after a dead worker")

    # I (review #5926-1): resumes that MOVE are not counted against the restart cap
    s, d, sh, dh, digest, base, big, srvs = fresh()
    d.faults["dst-drop"] = 12        # > max_restarts (8), each after progress
    frc.BlobCopy.BACKOFF = 0.05
    af = auth_file(tmp, sh, dh)
    try:
        rc, out, err = run([f"{sh}/s/img@{digest}", f"{dh}/d/img:t", "--auth-file", af,
                            "--plain-http", f"{sh},{dh}", "--chunk-mib", "0.25", "--stall", "1", "--jobs", "1"])
    finally:
        frc.BlobCopy.BACKOFF = 2.0
    check(rc == 0 and d.tags.get("t") == digest and re.search(r"resumed 1[2-9]×", out) is not None,
          f"I: 12 resumes that each moved still end green ({err.strip()[-160:]})")

    # K: the link only moves small PATCHes. Recover with and without a
    # surviving upload session and verify the original multi-platform index.
    s, d, sh, dh, digest, base, big, srvs = fresh()
    d.faults.update({"reject-large": 20, "forget-upload": 1})
    af = auth_file(tmp, sh, dh)
    saved_backoff = frc.BlobCopy.BACKOFF
    frc.BlobCopy.BACKOFF = 0.01
    try:
        rc, out, err = run([f"{sh}/s/img@{digest}", f"{dh}/d/img:t", "--auth-file", af,
                            "--plain-http", f"{sh},{dh}", "--chunk-mib", "2", "--stall", "2", "--jobs", "1"])
    finally:
        frc.BlobCopy.BACKOFF = saved_backoff
    check(rc == 0 and d.tags.get("t") == digest and d.blobs.get(big) == s.blobs[big],
          f"K: smaller PATCHes recover a stalled upload without changing its digest ({err.strip()[-120:]})")
    check(any(m == "PATCH" and cr == "0-524287" for m, _, cr in d.log),
          "K: retry reaches a 512 KiB first chunk")

    # J (review #5926-1): a HEAD answered 5xx at the start is asked again
    s, d, sh, dh, digest, base, big, srvs = fresh()
    d.faults["head-5xx"] = 2
    af = auth_file(tmp, sh, dh)
    frc_with_retries_backoff = frc.with_retries.__defaults__
    frc.with_retries.__defaults__ = (4, 0.05)
    try:
        rc, out, err = run([f"{sh}/s/img@{digest}", f"{dh}/d/img:t", "--auth-file", af,
                            "--plain-http", f"{sh},{dh}", "--chunk-mib", "1", "--stall", "5"])
    finally:
        frc.with_retries.__defaults__ = frc_with_retries_backoff
    check(rc == 0 and d.tags.get("t") == digest and "(try 1 of 4)" in out, f"J: a 503 on HEAD blob is retried, copy green ({err.strip()[-160:]})")

    # E
    s, d, sh, dh, digest, base, big, srvs = fresh()
    af = auth_file(tmp, sh, dh, with_dst=False)
    rc, out, err = run([f"{sh}/s/img@{digest}", f"{dh}/d/img:t", "--auth-file", af, "--plain-http", f"{sh},{dh}"])
    check(rc == 1 and "token endpoint" in err, f"E: no login for the destination ⇒ exit 1, said ({err.strip()})")
    rc, out, err = run(["nohost-img:latest", f"{dh}/d/img:t"])
    check(rc == 2, "E: a bad ref ⇒ 2")

# F
wf = open(os.path.join(BIN, "..", ".github", "workflows", "release-images.yml")).read()
job = wf.split("  hub-acr:", 1)[1].split("\n  task-runner-codex:", 1)[0]
check("fleet-registry-copy.py" in job, "F: hub-acr copies with bin/fleet-registry-copy.py")
check("imagetools create --tag" not in job, "F: no imagetools create left in hub-acr")

print(f"{'OK' if not fails else 'FAILED'} fleet-registry-copy-selftest ({fails} fail)")
sys.exit(1 if fails else 0)
