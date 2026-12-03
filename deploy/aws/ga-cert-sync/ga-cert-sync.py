#!/usr/bin/env python3
"""ga-cert-sync: keep the mainland L7 accelerator's certificate the one
cert-manager renews (deploy/aws/cloudfront/README.md «Mainland TLS»).

Runs as a CronJob beside the hub: the `ga-tls` secret (cert-manager, Let's
Encrypt) is mounted at $CERT_DIR; when its certificate is not yet in Alibaba
Cloud's certificate service it is uploaded under a name derived from its own
bytes, the GA listener ($GA_LISTENER_ID) is pointed at it, and uploads of ours
the listener no longer uses are deleted (the one before the current is kept,
so a rollback has a target). Nothing changes when nothing changed.

Standard library only (python:3.12-alpine): Alibaba Cloud's RPC signature v1.
The access key ($ALIYUN_AK_ID / $ALIYUN_AK_SECRET, a RAM user allowed only the
calls below) comes from a Secret; it is never printed.
"""
import base64
import datetime
import hashlib
import hmac
import json
import os
import sys
import urllib.parse
import urllib.request
import uuid

PREFIX = "tokenman-ga-"


def _pct(s):
    return urllib.parse.quote(str(s), safe="-_.~")


def call(endpoint, version, action, **params):
    q = {
        "Format": "JSON", "Version": version, "AccessKeyId": os.environ["ALIYUN_AK_ID"],
        "SignatureMethod": "HMAC-SHA1", "SignatureVersion": "1.0",
        "SignatureNonce": uuid.uuid4().hex,
        "Timestamp": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "Action": action,
    }
    q.update({k: v for k, v in params.items() if v is not None})
    canon = "&".join(f"{_pct(k)}={_pct(q[k])}" for k in sorted(q))
    sts = "POST&%2F&" + _pct(canon)
    key = (os.environ["ALIYUN_AK_SECRET"] + "&").encode()
    q["Signature"] = base64.b64encode(hmac.new(key, sts.encode(), hashlib.sha1).digest()).decode()
    body = urllib.parse.urlencode(q).encode()
    req = urllib.request.Request(f"https://{endpoint}/", data=body, method="POST",
                                 headers={"Content-Type": "application/x-www-form-urlencoded"})
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            return json.load(r)
    except urllib.error.HTTPError as e:
        raise SystemExit(f"{action}: HTTP {e.code} {e.read()[:300]!r}")


def cas(action, **p):
    return call("cas.aliyuncs.com", "2020-04-07", action, **p)  # oss-ok: Alibaba Cloud public API endpoint


def ga(action, **p):
    return call("ga.cn-hangzhou.aliyuncs.com", "2019-11-20", action, RegionId="cn-hangzhou", **p)  # oss-ok: Alibaba Cloud public API endpoint


def ours():
    """Our uploads: [(cert id, name)], newest first."""
    out, page = [], 1
    while True:
        r = cas("ListUserCertificateOrder", OrderType="UPLOAD", Keyword=PREFIX,
                CurrentPage=page, ShowSize=50)
        rows = r.get("CertificateOrderList") or []
        out += [(str(c["CertificateId"]), c.get("Name", "")) for c in rows
                if str(c.get("Name", "")).startswith(PREFIX)]
        if len(rows) < 50:
            break
        page += 1
    out.sort(key=lambda x: int(x[0]), reverse=True)
    return out


def main():
    d = os.environ.get("CERT_DIR", "/tls")
    cert = open(os.path.join(d, "tls.crt")).read()
    key = open(os.path.join(d, "tls.key")).read()
    name = PREFIX + hashlib.sha256(cert.encode()).hexdigest()[:16]
    mine = ours()
    have = dict((n, i) for i, n in mine)
    if name in have:
        cid = have[name]
    else:
        cid = str(cas("UploadUserCertificate", Name=name, Cert=cert, Key=key)["CertId"])
        print(f"uploaded {name} as {cid}")
    want = f"{cid}-cn-hangzhou"
    lid = os.environ.get("GA_LISTENER_ID", "").strip()
    if not lid:
        print(f"no GA_LISTENER_ID: certificate {want} is ready, no listener to point")
        return
    li = ga("DescribeListener", ListenerId=lid)
    now = [c.get("Id") for c in (li.get("Certificates") or [])]
    if now[:1] != [want]:
        ga("UpdateListener", ListenerId=lid, **{"Certificates.1.Id": want})
        print(f"listener {lid}: {now[:1]} -> {want}")
    else:
        print(f"listener {lid}: already {want}")
    # keep the current and the one before it; delete older uploads of ours
    keep = {cid} | {i for i, _ in mine[:2]}
    for i, n in mine:
        if i not in keep:
            try:
                cas("DeleteUserCertificate", CertId=i)
                print(f"deleted old upload {n} ({i})")
            except SystemExit as e:  # still referenced somewhere: leave it
                print(f"kept {n} ({i}): {e}")


if __name__ == "__main__":
    try:
        main()
    except KeyError as e:
        sys.exit(f"missing setting {e}")
