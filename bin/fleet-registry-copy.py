#!/usr/bin/env python3
"""Copy one image between two registries by digest, layer by layer, resumable.

    fleet-registry-copy.py <src-repo>@sha256:<hex> <dst-repo>:<tag>
        [--deadline SECS] [--stall SECS] [--chunk-mib N] [--jobs N]
        [--auth-file PATH] [--plain-http HOST[,HOST…]]

Why not `docker buildx imagetools create` (release-images.yml's hub-acr until
this): it copies the whole image as one opaque operation with no per-layer
progress, and a try that is killed (`timeout 240`) throws away the layer it was
in the middle of — every retry began that layer from byte 0, so a big layer on a
slow trans-Pacific link never finished (prod-9d6c909: 3 × 240 s, exit 124).

Here each blob (config + layers of every platform manifest) is:
  * skipped when the destination already has it (HEAD);
  * read from the source with a Range from where the destination stands, and
    PATCHed in chunks of --chunk-mib (OCI distribution chunked upload) — after a
    stall (no byte for --stall seconds), a reset or a 5xx, the upload session's
    own Range says how far it got and the copy goes on from there (`resumed`);
    a session the registry dropped starts that blob over;
  * finished with PUT ?digest=, which the registry checks.
Then the platform manifests are PUT by digest and the index by tag, byte for
byte — so the copy has the SOURCE's digest, and that is verified at the end.

Every blob prints one line (size · seconds · MiB/s · skipped/copied/resumed N),
a slow one a progress line every 30 s, and a failure says which blob, how far it
got and whether the source read or the destination write stalled.

Credentials come from the docker config (`docker login` / the hub-acr action),
`auths` or a credential helper, and are never printed. Exit 0 copied and
verified · 1 failed · 2 usage · 3 the deadline passed.
"""
import argparse
import base64
import hashlib
import http.client
import json
import os
import re
import socket
import subprocess
import sys
import threading
import time
import urllib.parse

MANIFEST_TYPES = ",".join([
    "application/vnd.oci.image.index.v1+json",
    "application/vnd.docker.distribution.manifest.list.v2+json",
    "application/vnd.oci.image.manifest.v1+json",
    "application/vnd.docker.distribution.manifest.v2+json",
])
INDEX_TYPES = ("application/vnd.oci.image.index.v1+json",
               "application/vnd.docker.distribution.manifest.list.v2+json")
MIB = 1024 * 1024
PROGRESS_SECS = 30
# Slow uploads saw repeated disconnects about eleven minutes apart. Renew
# the transport between requests, keeping the registry's Location and Range.
PUSH_CONN_TTL = 8 * 60

_print_lock = threading.Lock()


def say(msg):
    with _print_lock:
        print(msg, flush=True)


class CopyError(Exception):
    pass


class Deadline(CopyError):
    pass


class Stall(Exception):
    """A transfer that moved no byte for --stall seconds; `side` = source | destination."""

    def __init__(self, side, detail):
        super().__init__(f"{side}: {detail}")
        self.side = side


def short(digest):
    return digest.split(":", 1)[-1][:12]


def mib(n):
    return f"{n / MIB:.1f}"


def size_str(n):
    return f"{n / MIB:8.1f} MiB" if n >= MIB else f"{n / 1024:8.1f} KiB"


def parse_ref(ref, want):
    """host/name@sha256:… (want='digest') or host/name:tag (want='tag')."""
    if want == "digest":
        m = re.fullmatch(r"([^/]+)/(.+)@(sha256:[0-9a-f]{64})", ref)
    else:
        m = re.fullmatch(r"([^/]+)/(.+?):([A-Za-z0-9_][A-Za-z0-9_.-]{0,127})", ref)
    if not m:
        raise ValueError(f"not a {want} reference: {ref}")
    return m.group(1), m.group(2), m.group(3)


def read_or_stall(stream, n, side, what):
    """stream.read(n), any transport failure a Stall of that side."""
    try:
        return stream.read(n) if n is not None else stream.read()
    except (socket.timeout, TimeoutError, OSError, http.client.HTTPException, ValueError) as e:
        raise Stall(side, f"{what}: {type(e).__name__}: {e}")


def with_retries(fn, what, deadline_at, tries=4, backoff=2.0):
    """fn() again after a Stall (no answer, reset, 5xx), up to `tries` times."""
    for attempt in range(1, tries + 1):
        try:
            return fn()
        except Stall as e:
            if attempt == tries or time.time() > deadline_at:
                raise
            say(f"  ! {what}: {e} (try {attempt} of {tries})")
            time.sleep(backoff * attempt)


# ---------------------------------------------------------------- credentials

def docker_creds(host, auth_file):
    """(user, secret) for host from the docker config, or None. Never printed."""
    try:
        with open(auth_file) as f:
            cfg = json.load(f)
    except (OSError, ValueError):
        return None
    for key in (host, "https://" + host, "http://" + host, "https://" + host + "/v1/"):
        a = (cfg.get("auths") or {}).get(key)
        if not a:
            continue
        if a.get("auth"):
            user, _, pw = base64.b64decode(a["auth"]).decode().partition(":")
            return user, pw
        if a.get("username"):
            return a["username"], a.get("password", "")
        if a.get("identitytoken"):
            return "<token>", a["identitytoken"]
    helper = (cfg.get("credHelpers") or {}).get(host) or cfg.get("credsStore")
    if helper:
        try:
            out = subprocess.run(["docker-credential-" + helper, "get"], input=host,
                                 capture_output=True, text=True, timeout=30)
            if out.returncode == 0:
                j = json.loads(out.stdout)
                return j.get("Username", ""), j.get("Secret", "")
        except (OSError, ValueError, subprocess.SubprocessError):
            pass
    return None


# ---------------------------------------------------------------- HTTP

class Response:
    def __init__(self, status, headers, body):
        self.status, self.headers, self.body = status, headers, body

    def header(self, name):
        return self.headers.get(name.lower())


class Registry:
    """One repository on one registry, with its auth; a connection per thread."""

    def __init__(self, host, name, push, auth_file, plain_http, stall):
        self.host, self.name, self.push = host, name, push
        self.scheme = "http" if host in plain_http else "https"
        self.plain_http = plain_http
        self.creds = docker_creds(host, auth_file)
        self.stall = stall
        self.auth = None          # the Authorization header value
        self.auth_lock = threading.Lock()
        self.local = threading.local()

    # connections ------------------------------------------------------------
    def _conn(self, scheme, netloc):
        pool = self.local.__dict__.setdefault("pool", {})
        now = time.monotonic()
        c, opened = pool.get((scheme, netloc), (None, 0))
        if c is not None and self.push and now - opened >= PUSH_CONN_TTL:
            self._drop(scheme, netloc)
            c = None
        if c is None:
            cls = http.client.HTTPConnection if scheme == "http" else http.client.HTTPSConnection
            c = cls(netloc, timeout=self.stall)
            pool[(scheme, netloc)] = (c, now)
        return c

    def _drop(self, scheme, netloc):
        c, _ = self.local.__dict__.get("pool", {}).pop((scheme, netloc), (None, 0))
        if c is not None:
            c.close()

    def raw(self, method, url, headers=None, body=None, read_body=True):
        """One request on a kept connection. url may be absolute. A Stall on no answer."""
        u = urllib.parse.urlsplit(url)
        scheme, netloc = u.scheme or self.scheme, u.netloc or self.host
        path = (u.path or "/") + ("?" + u.query if u.query else "")
        # a streamed body gets a connection of its own (closed with the stream),
        # so a stream abandoned half-read never poisons the kept one
        if read_body:
            c = self._conn(scheme, netloc)
        else:
            cls = http.client.HTTPConnection if scheme == "http" else http.client.HTTPSConnection
            c = cls(netloc, timeout=self.stall)
        try:
            c.request(method, path, body=body, headers=headers or {})
            r = c.getresponse()
            hdrs = {k.lower(): v for k, v in r.getheaders()}
            if read_body:
                data = r.read()
                return Response(r.status, hdrs, data), None
            return Response(r.status, hdrs, b""), r
        except (socket.timeout, TimeoutError) as e:
            self._drop(scheme, netloc) if read_body else c.close()
            raise Stall("destination" if self.push else "source", f"{method} {netloc}: no answer in {self.stall}s ({e})")
        except (OSError, http.client.HTTPException) as e:
            self._drop(scheme, netloc) if read_body else c.close()
            raise Stall("destination" if self.push else "source", f"{method} {netloc}: {type(e).__name__}: {e}")

    # auth -------------------------------------------------------------------
    def _authorize(self, challenge):
        scheme, _, params = (challenge or "").partition(" ")
        if scheme.lower() == "basic":
            if not self.creds:
                raise CopyError(f"{self.host}: asks for a login and the docker config has none for it")
            self.auth = "Basic " + base64.b64encode(f"{self.creds[0]}:{self.creds[1]}".encode()).decode()
            return
        if scheme.lower() != "bearer":
            raise CopyError(f"{self.host}: unknown auth challenge {scheme!r}")
        p = dict(re.findall(r'(\w+)="([^"]*)"', params))
        realm = p.get("realm")
        if not realm:
            raise CopyError(f"{self.host}: bearer challenge without a realm")
        q = {"scope": f"repository:{self.name}:{'pull,push' if self.push else 'pull'}"}
        if p.get("service"):
            q["service"] = p["service"]
        h = {}
        if self.creds:
            h["Authorization"] = "Basic " + base64.b64encode(f"{self.creds[0]}:{self.creds[1]}".encode()).decode()
        sep = "&" if "?" in realm else "?"
        r, _ = self.raw("GET", realm + sep + urllib.parse.urlencode(q), h)
        if r.status != 200:
            raise CopyError(f"{self.host}: token endpoint answered HTTP {r.status}")
        j = json.loads(r.body or b"{}")
        tok = j.get("token") or j.get("access_token")
        if not tok:
            raise CopyError(f"{self.host}: token endpoint gave no token")
        self.auth = "Bearer " + tok

    def request(self, method, path_or_url, headers=None, body=None, read_body=True):
        """A registry API call with auth (re-authorized once on a 401)."""
        url = path_or_url if "://" in path_or_url else f"{self.scheme}://{self.host}{path_or_url}"
        for attempt in (1, 2):
            h = dict(headers or {})
            if self.auth:
                h["Authorization"] = self.auth
            r, stream = self.raw(method, url, h, body, read_body)
            if r.status == 401 and attempt == 1:
                if stream is not None:
                    read_or_stall(stream, None, "destination" if self.push else "source", f"{method} 401 body")
                    stream.close()
                with self.auth_lock:
                    self._authorize(r.header("www-authenticate"))
                continue
            return r, stream
        return r, stream

    # API --------------------------------------------------------------------
    def manifest(self, ref):
        r, _ = self.request("GET", f"/v2/{self.name}/manifests/{ref}", {"Accept": MANIFEST_TYPES})
        if r.status >= 500 or r.status == 429:
            raise Stall("destination" if self.push else "source", f"manifest {ref}: HTTP {r.status}")
        if r.status != 200:
            raise CopyError(f"{self.host}/{self.name}: manifest {ref}: HTTP {r.status} {r.body[:200]!r}")
        return r.body, (r.header("content-type") or "").split(";")[0].strip()

    def manifest_digest(self, ref):
        r, _ = self.request("HEAD", f"/v2/{self.name}/manifests/{ref}", {"Accept": MANIFEST_TYPES}, read_body=True)
        if r.status >= 500 or r.status == 429:
            raise Stall("destination" if self.push else "source", f"HEAD manifest {ref}: HTTP {r.status}")
        return r.header("docker-content-digest") if r.status == 200 else None

    def has_blob(self, digest):
        r, _ = self.request("HEAD", f"/v2/{self.name}/blobs/{digest}")
        if r.status in (200, 404):
            return r.status == 200
        raise Stall("destination", f"HEAD blob {short(digest)}: HTTP {r.status}")

    def open_blob(self, digest, offset):
        """A response streaming the blob from offset; the redirect (S3 for ECR) is
        followed WITHOUT our Authorization header."""
        h = {"Range": f"bytes={offset}-"} if offset else {}
        r, stream = self.request("GET", f"/v2/{self.name}/blobs/{digest}", h, read_body=False)
        hops = 0
        while r.status in (301, 302, 303, 307, 308):
            read_or_stall(stream, None, "source", f"GET blob {short(digest)}: redirect body")
            stream.close()
            loc = urllib.parse.urljoin(f"{self.scheme}://{self.host}/", r.header("location") or "")
            hops += 1
            if hops > 5:
                raise CopyError(f"blob {short(digest)}: too many redirects")
            r, stream = self.raw("GET", loc, h, read_body=False)
        if r.status not in (200, 206):
            body = read_or_stall(stream, 300, "source", f"GET blob {short(digest)}: error body") if stream else b""
            raise Stall("source", f"GET blob {short(digest)} from {offset}: HTTP {r.status} {body[:200]!r}")
        if offset and r.status == 200:
            # the source ignored the Range: skip what the destination already has
            left = offset
            while left:
                got = read_or_stall(stream, min(left, MIB), "source", f"blob {short(digest)}: skipping to {offset}")
                if not got:
                    raise Stall("source", f"blob {short(digest)}: ended while skipping to {offset}")
                left -= len(got)
        return stream


# ---------------------------------------------------------------- blob copy

class Realign(Exception):
    """The destination's 416 said where the upload really stands."""

    def __init__(self, nxt, detail):
        super().__init__(detail)
        self.nxt = nxt


def parse_range(rng):
    """The next offset a `Range: 0-<n>` names, or None. `0-0` is AMBIGUOUS — the
    reference registry (distribution) answers it for an EMPTY session as well as
    for one byte received — so it is read as 0: a PATCH from 0 to a session that
    really holds a byte is answered 416 with the true Range (Realign)."""
    m = re.fullmatch(r"(?:bytes=)?0-(\d+)", (rng or "").strip())
    if not m:
        return None
    n = int(m.group(1))
    return 0 if n == 0 else n + 1


class BlobCopy:
    BACKOFF = 2.0     # seconds × the stalls in a row (tests shorten it)

    def __init__(self, src, dst, digest, size, chunk, deadline_at, max_restarts=8):
        self.src, self.dst, self.digest, self.size = src, dst, digest, size
        self.chunk, self.deadline_at, self.max_restarts = chunk, deadline_at, max_restarts
        self.done = 0
        self.resumes = 0
        self.last_stall = None
        self.mono = False         # the destination takes no chunk: one PUT per try

    def _check_deadline(self):
        if time.time() > self.deadline_at:
            raise Deadline(f"blob {short(self.digest)} ({mib(self.size)} MiB): the deadline passed at "
                           f"{mib(self.done)} MiB" + (f" — last stall: {self.last_stall}" if self.last_stall else ""))

    def _location(self, r):
        loc = r.header("location")
        if not loc:
            raise CopyError(f"upload of {short(self.digest)}: no Location in HTTP {r.status}")
        return urllib.parse.urljoin(f"{self.dst.scheme}://{self.dst.host}/", loc)

    def _start(self):
        r, _ = self.dst.request("POST", f"/v2/{self.dst.name}/blobs/uploads/", {"Content-Length": "0"}, b"")
        if r.status != 202:
            raise Stall("destination", f"start upload of {short(self.digest)}: HTTP {r.status} {r.body[:200]!r}")
        return self._location(r)

    def _status(self, loc):
        """How far the destination got: (location, next offset), or None if the session is gone."""
        self._check_deadline()
        r, _ = self.dst.request("GET", loc)
        if r.status in (404, 400):
            return None
        if r.status not in (204, 202, 200):
            raise Stall("destination", f"upload status of {short(self.digest)}: HTTP {r.status}")
        nxt = parse_range(r.header("range")) or 0
        return (self._location(r) if r.header("location") else loc), nxt

    def _monolithic(self, loc, head, stream, t0):
        if not self.mono:
            say(f"  ! {short(self.digest)}: the destination refused a chunked PATCH — one PUT (no resume)")
            self.mono = True
        buf = bytearray(head)
        while len(buf) < self.size:
            got = read_or_stall(stream, min(self.size - len(buf), MIB), "source",
                                f"read at {mib(len(buf))} MiB")
            if not got:
                raise Stall("source", f"stream ended at {mib(len(buf))} of {mib(self.size)} MiB")
            buf += got
        stream.close()
        sep = "&" if "?" in loc else "?"
        r, _ = self.dst.request("PUT", f"{loc}{sep}digest={urllib.parse.quote(self.digest)}", {
            "Content-Type": "application/octet-stream", "Content-Length": str(len(buf))}, bytes(buf))
        if r.status not in (201, 204):
            if r.status == 400 and b"DIGEST_INVALID" in r.body:
                raise CopyError(f"blob {short(self.digest)}: the destination computed another digest — refused")
            raise Stall("destination", f"monolithic PUT of {short(self.digest)}: HTTP {r.status} {r.body[:200]!r}")
        self.done = self.size
        return time.time() - t0

    def run(self):
        t0 = time.time()
        last_progress = t0
        restarts = 0              # stalls in a row with no byte gained (a resume that moved resets it)
        mark = -1                 # self.done at the last stall
        loc = None
        stream = None
        while True:
            self._check_deadline()
            patch_size = 0
            try:
                if loc is None:
                    loc = self._start()
                    self.done = 0
                if stream is None and self.done < self.size:
                    stream = self.src.open_blob(self.digest, self.done)
                if self.mono:
                    return self._monolithic(loc, b"", stream, t0)
                while self.done < self.size:
                    self._check_deadline()
                    want = min(self.chunk, self.size - self.done)
                    buf = bytearray()
                    while len(buf) < want:
                        try:
                            got = stream.read(min(want - len(buf), MIB))
                        except (socket.timeout, TimeoutError, OSError, http.client.HTTPException) as e:
                            raise Stall("source", f"read at {mib(self.done + len(buf))} MiB: {type(e).__name__}: {e}")
                        if not got:
                            raise Stall("source", f"stream ended at {mib(self.done + len(buf))} of {mib(self.size)} MiB")
                        buf += got
                    end = self.done + len(buf) - 1
                    patch_size = len(buf)
                    r, _ = self.dst.request("PATCH", loc, {
                        "Content-Type": "application/octet-stream",
                        "Content-Length": str(len(buf)),
                        "Content-Range": f"{self.done}-{end}",
                    }, bytes(buf))
                    if r.status in (400, 411, 415, 416) and self.done == 0 and not self.resumes:
                        # a registry that takes no chunk: the whole blob in one PUT
                        return self._monolithic(loc, buf, stream, t0)
                    if r.status == 416:
                        nxt = parse_range(r.header("range"))
                        raise Realign(nxt, f"PATCH {self.done}-{end}: HTTP 416, the session says "
                                           f"{r.header('range') or 'nothing'}")
                    if r.status != 202:
                        raise Stall("destination", f"PATCH {self.done}-{end}: HTTP {r.status} {r.body[:200]!r}")
                    patch_size = 0
                    loc = self._location(r)
                    self.done = end + 1
                    now = time.time()
                    if now - last_progress >= PROGRESS_SECS:
                        last_progress = now
                        say(f"  … {short(self.digest)} {mib(self.done)}/{mib(self.size)} MiB "
                            f"{self.done / MIB / max(now - t0, 0.001):.2f} MiB/s")
                sep = "&" if "?" in loc else "?"
                r, _ = self.dst.request("PUT", f"{loc}{sep}digest={urllib.parse.quote(self.digest)}",
                                        {"Content-Length": "0"}, b"")
                if r.status not in (201, 204):
                    if r.status == 400 and b"DIGEST_INVALID" in r.body:
                        raise CopyError(f"blob {short(self.digest)}: the destination computed another digest — refused")
                    raise Stall("destination", f"finish upload of {short(self.digest)}: HTTP {r.status} {r.body[:200]!r}")
                if stream is not None:
                    stream.close()
                return time.time() - t0
            except Realign as e:
                if stream is not None:
                    try:
                        stream.close()
                    except Exception:
                        pass
                    stream = None
                restarts += 1
                if e.nxt is None or e.nxt == self.done or restarts > self.max_restarts:
                    say(f"  ! {short(self.digest)}: {e} — cannot realign, starting this blob over")
                    loc = None
                    self.done = 0
                else:
                    say(f"  ! {short(self.digest)}: {e} — realigning at {mib(e.nxt)} MiB")
                    self.done = e.nxt
                if restarts > 2 * self.max_restarts:
                    raise CopyError(f"blob {short(self.digest)}: the destination's Range never agreed with ours ({e})")
                continue
            except Stall as e:
                self.last_stall = str(e)
                if stream is not None:
                    try:
                        stream.close()
                    except Exception:
                        pass
                    stream = None
                if self.done > mark:
                    mark = self.done      # a stall after progress: a fresh count
                    restarts = 1
                else:
                    restarts += 1
                if restarts > self.max_restarts:
                    raise CopyError(f"blob {short(self.digest)} ({mib(self.size)} MiB): gave up at {mib(self.done)} MiB "
                                    f"after {self.resumes} resumes — the {e.side} side stalled last: {e}")
                st = None
                reason = "no upload session was opened"
                if loc is not None:
                    try:
                        # Retry only the read. The failed PATCH might already
                        # have advanced the upload, even if its reply was lost.
                        st = with_retries(lambda: self._status(loc), f"upload status {short(self.digest)}",
                                          self.deadline_at, tries=3, backoff=self.BACKOFF)
                        reason = "the upload session is gone"
                    except Stall:
                        reason = "the upload status is still unknown"
                # Replaying the same large PATCH can exhaust every attempt
                # at offset zero on a slow link. Shrink only this blob and
                # only when the destination did not acknowledge any bytes.
                # A lost response after progress keeps the normal chunk size.
                if (patch_size > 256 * 1024 and not self.mono and e.side == "destination"
                        and (st is None or st[1] <= self.done)):
                    self.chunk = max(256 * 1024, patch_size // 2)
                    say(f"  ! {short(self.digest)}: retrying with {self.chunk / MIB:.2f} MiB PATCHes")
                if self.mono:
                    say(f"  ! {short(self.digest)}: {e} — one PUT again, from 0 (no resume without chunks)")
                    loc = None
                    self.done = 0
                elif st is None:
                    say(f"  ! {short(self.digest)}: {e} — {reason}, starting this blob over")
                    loc = None
                    self.done = 0
                else:
                    loc, nxt = st
                    say(f"  ! {short(self.digest)}: {e} — resuming at {mib(nxt)} MiB (had {mib(self.done)})")
                    self.done = nxt
                    self.resumes += 1
                time.sleep(min(self.BACKOFF * restarts, 10))


# ---------------------------------------------------------------- the image

def collect(src, digest, deadline_at=float("inf")):
    """[(digest, bytes, media type)] of every manifest (children first, the top
    last) and {blob digest: size}; each manifest checked against its digest."""
    body, mtype = with_retries(lambda: src.manifest(digest), f"manifest {short(digest)}", deadline_at)
    if "sha256:" + hashlib.sha256(body).hexdigest() != digest:
        raise CopyError(f"source manifest {short(digest)} does not hash to its digest")
    manifests, blobs = [], {}
    m = json.loads(body)
    mtype = mtype or m.get("mediaType", "")
    if mtype in INDEX_TYPES or "manifests" in m:
        for child in m.get("manifests", []):
            cbody, ctype = with_retries(lambda: src.manifest(child["digest"]), f"manifest {short(child['digest'])}", deadline_at)
            if "sha256:" + hashlib.sha256(cbody).hexdigest() != child["digest"]:
                raise CopyError(f"source manifest {short(child['digest'])} does not hash to its digest")
            cm = json.loads(cbody)
            for b in [cm.get("config")] + list(cm.get("layers", [])):
                if b:
                    blobs[b["digest"]] = int(b["size"])
            manifests.append((child["digest"], cbody, ctype or child.get("mediaType") or cm.get("mediaType")))
    else:
        for b in [m.get("config")] + list(m.get("layers", [])):
            if b:
                blobs[b["digest"]] = int(b["size"])
    manifests.append((digest, body, mtype))
    return manifests, blobs


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("src")
    ap.add_argument("dst")
    ap.add_argument("--deadline", type=float, default=1500, help="seconds for the whole copy (default 1500)")
    ap.add_argument("--stall", type=float, default=60, help="seconds with no byte before a resume (default 60)")
    ap.add_argument("--chunk-mib", type=float, default=8)
    ap.add_argument("--jobs", type=int, default=3)
    ap.add_argument("--auth-file", default=os.path.join(os.environ.get("DOCKER_CONFIG") or os.path.expanduser("~/.docker"), "config.json"))
    ap.add_argument("--plain-http", default="", help="hosts spoken to over http (tests)")
    a = ap.parse_args(argv)
    try:
        sh, sn, sdigest = parse_ref(a.src, "digest")
        dh, dn, dtag = parse_ref(a.dst, "tag")
    except ValueError as e:
        print(f"fleet-registry-copy: {e}", file=sys.stderr)
        return 2
    plain = set(h for h in a.plain_http.split(",") if h)
    start = time.time()
    deadline_at = start + a.deadline
    src = Registry(sh, sn, False, a.auth_file, plain, a.stall)
    dst = Registry(dh, dn, True, a.auth_file, plain, a.stall)
    chunk = max(int(a.chunk_mib * MIB), 64 * 1024)
    try:
        manifests, blobs = collect(src, sdigest, deadline_at)
        total = sum(blobs.values())
        say(f"copy {short(sdigest)}: {len(manifests)} manifest(s), {len(blobs)} blob(s), {mib(total)} MiB "
            f"→ {dh}/{dn}:{dtag}")
        todo = []
        for d, size in sorted(blobs.items(), key=lambda kv: -kv[1]):
            if with_retries(lambda: dst.has_blob(d), f"HEAD blob {short(d)}", deadline_at):
                say(f"blob {short(d)} {size_str(size)}  skipped (already there)")
            else:
                todo.append((d, size))
        moved = sum(s for _, s in todo)
        say(f"to copy: {len(todo)} blob(s), {mib(moved)} MiB")

        errors = []
        lock = threading.Lock()
        queue = list(todo)

        def worker():
            while True:
                with lock:
                    if not queue or errors:
                        return
                    d, size = queue.pop(0)
                bc = BlobCopy(src, dst, d, size, chunk, deadline_at)
                try:
                    secs = bc.run()
                    say(f"blob {short(d)} {size_str(size)}  {secs:6.1f}s  {size / MIB / max(secs, 0.001):6.2f} MiB/s  "
                        + (f"copied, resumed {bc.resumes}×" if bc.resumes else "copied"))
                except CopyError as e:
                    with lock:
                        errors.append(e)
                except Exception as e:   # anything else stops the copy too — never a silent dead thread
                    with lock:
                        errors.append(CopyError(f"blob {short(d)} ({mib(size)} MiB): {type(e).__name__}: {e}"))

        threads = [threading.Thread(target=worker, daemon=True) for _ in range(max(1, min(a.jobs, len(todo) or 1)))]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        if errors:
            raise errors[0]

        for d, body, mtype in manifests:
            ref = dtag if d == sdigest else d
            for attempt in range(1, 6):
                if time.time() > deadline_at:
                    raise Deadline(f"manifest {short(d)}: the deadline passed before it was written")
                try:
                    r, _ = dst.request("PUT", f"/v2/{dn}/manifests/{ref}",
                                       {"Content-Type": mtype, "Content-Length": str(len(body))}, body)
                    if r.status in (200, 201):
                        break
                    if r.status < 500 and r.status != 429:
                        raise CopyError(f"PUT manifest {ref}: HTTP {r.status} {r.body[:300]!r}")
                    say(f"  ! PUT manifest {ref}: HTTP {r.status} (try {attempt})")
                except Stall as e:
                    say(f"  ! PUT manifest {ref}: {e} (try {attempt})")
                time.sleep(2 * attempt)
            else:
                raise CopyError(f"PUT manifest {ref}: no success in 5 tries")

        got = with_retries(lambda: dst.manifest_digest(dtag), f"HEAD manifest {dtag}", deadline_at)
        if got != sdigest:
            raise CopyError(f"{dh}/{dn}:{dtag} answers {got or 'nothing'}, not {sdigest}")
        secs = time.time() - start
        say(f"done: {dh}/{dn}:{dtag} = {sdigest} · {mib(moved)} MiB moved of {mib(total)} in {secs:.1f}s")
        return 0
    except Deadline as e:
        print(f"fleet-registry-copy: {e}", file=sys.stderr)
        return 3
    except (CopyError, Stall) as e:
        print(f"fleet-registry-copy: {e}", file=sys.stderr)
        return 1
    except Exception as e:   # a bad answer (JSON, a header) — red and said, never a traceback alone
        print(f"fleet-registry-copy: {type(e).__name__}: {e}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
