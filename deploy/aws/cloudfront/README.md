# deploy/aws/cloudfront — CloudFront in front of the hub's box

The box's internet egress is the hub's API answers (`DataTransfer-Out-Bytes`
in us-west-2: ~20–38 GB a day in late November 2026, ~$2 a day, growing). Traffic from an
origin to CloudFront is free, and CloudFront's own egress has **1 TB and 10 M
requests a month free** (then $0.085/GB in the US). The same answers through
CloudFront cost about nothing until that passes 1 TB.

Nothing caches: every behaviour is `CachingDisabled` — CloudFront is a
proxy with free egress here, not a cache.

```
deploy/aws/cloudfront/
  hub-edge.sh   the certificate · the origin secret · both distributions · the DNS switch and its undo
```

## Where the bytes go (measured 2026-12-01)

- `GET /v1/fleet/fleet_sessions` for an admin is **~750 KB of JSON**, sent
  whole again on every change; on a busy hub a held poll (`wait=25`,
  `If-None-Match`) returns after 2–10 s, so one admin dashboard pulls
  ~150 KB/s — over 10 GB a day. gzip makes it 111 KB (**6.8× smaller**),
  and the hub does not compress API answers today (only the console and the
  site, `console_gzip.go`). Compressing JSON for clients that send
  `Accept-Encoding: gzip` (and teaching the Python clients to send it) cuts
  the same bill without CloudFront, and keeps it under CloudFront's free 1 TB
  as the hub grows. CloudFront does not compress here (`CachingDisabled`).
- A 7-minute capture of the box's outbound packets: ~55% to one home address
  (machines and dashboards of one person), ~30% the box's own pods coming
  back in through the Elastic IP (regional, $0.01/GB — not internet
  egress), ~10% the Aliyun GA, ~6% the Shenzhen ingress.

## Who reaches the box, and what moves

| Road | Name / address | Through CloudFront after the switch? |
|---|---|---|
| browsers, MCP clients, fleet nodes, the credential proxy outside the cluster (`/v1/proxy/`) | `tokenman.io`, `www.tokenman.io`, `core.tokenman.io` (Route 53: the default set of the geo records, and `core`'s plain A) | **yes** — these are the bytes |
| mainland China | `tokenman.io` / `www` geo record **CN** → the L7 Aliyun GA `tokenman-cn-ga-l7` (`8.212.16.83`, `8.212.17.130`), TLS ended in Hong Kong, HTTPS to the EIP («Mainland TLS» below); `core`'s CN record stays on the TCP GA (`8.212.8.11`), TCP + PROXY protocol to the EIP (`PROXY_PROTOCOL_IPS`) | no — both GAs dial the Elastic IP |
| the Shenzhen ingress (the mainland hub names — `hub.example.com`, `ccquota.example.com`, `*.preview.example.net` in [`api/edge.go`](../../../tokenledger/hub/api/edge.go)) | ACK Ingresses → Service `fleet-core-aws` (ExternalName **`edge-origin.tokenman.io`** = the GA addresses), Host/SNI `core.tokenman.io`; the GA's endpoint groups name the EIP by IP (PROXY protocol on); traefik keeps its `X-Forwarded-Host` because the PROXY header names the ingress' egress (`EDGE_TRUSTED_IPS`) | no — it never resolves `core.tokenman.io`; nothing to change |
| the ACK clusters' own pods (`ack-sz-cn`: the provisioner's template — its `hub`; its central route is a mainland edge name or `core`, see the overlay's README) | `https://core.tokenman.io` — `core` has no CN geo record | **yes** — mainland → CloudFront (no mainland edges; HK and nearby). Soak from there first (below) |
| `fleet connect` / the door (`fleet-door-aws`, servicelb on 22022) | `CCQUOTA_FLEET_NODE_ROUTES=entry=44.242.37.244:22022` — the IP, not a name | no — the DNS switch does not touch it |
| people's pods on the box | `https://core.tokenman.io` (the provisioner's template, `FLEET_HUB_URL`) | yes (today they leave by the EIP and come back in; after, by CloudFront) |
| SSM, the release train | the SSM agent dials out; nothing comes in | no |
| Let's Encrypt HTTP-01 (cert-manager) | `http://<name>/.well-known/acme-challenge/…` | yes — its own behaviour, plain http to the origin, no redirect |

## What CloudFront changes, and the answers

- **Time limits.** CloudFront waits for the first byte of an answer, and
  between bytes, for the distribution's origin response timeout: **120 s** on
  both distributions (`OriginReadTimeout`). 1–120 s needs no request — this
  account's quota L-AECE9FA7 «Response timeout per origin» is 120 s by
  default; only more than 120 s takes a quota increase. Keep-alive to the
  origin is 60 s.
  - `GET /v1/fleet/fleet_sessions?wait=…` holds up to 25 s (`fleetSessionsMaxWait`) — fits.
  - A remote start (`POST /v1/node/place`, `fleet_place.go`) waits up to 60 s
    for its outcome — fits.
  - The MCP tool `wait` (`timeout_s` default 60, accepted up to 300) answers on
    the MCP endpoint, which replies `application/json` (`JSONResponse: true`
    in `hub/mcp/mcp.go`), so no byte flows until it returns. One call is now
    held **at most 110 s** (`waitHoldMax`, `api/agent_sessions.go`): past that
    it answers `timed_out` with its cursor and the caller waits again — what
    an older caller asking 300 s already handles. `chatCall` is 60 s.
  - **Release publish** (`POST /v1/fleet/release/publish`, the train) may build
    for up to 8 min (`releaseBuildTime`) and answers only at the end: a build
    over 120 s through CloudFront is a 504 and, the connection dropped, the
    build is cancelled with it. Before the switch, check how long publishes
    take (`kubectl -n fleet-hub logs deploy/ccquota-hub | grep 'release/publish'`)
    — or have the train reach the box directly (`curl --resolve
    core.tokenman.io:443:44.242.37.244`, or a name that stays on the EIP).
  - Chat uploads (`chat_upload.go`) allow 3 min for a 20 MiB file through
    the relay; at the relay's 1 MiB/s that is ~20 s, well under 120.
  - **WebSockets** (the node link, terminal / SSH / chat relays, previews,
    attachments) pass through CloudFront, which forwards the upgrade. A link
    still goes through CloudFront's idle timeout: the node link pings, so it
    stays open. `hub-edge.sh probe` checks the upgrade through the relay canary.
  - **SSE** (`live.go`): it writes at once and on every change. Compression
    is off on every behaviour so nothing waits for a buffer.
- **The client's address.** Today the hub reads the right-most public
  `X-Forwarded-For` (`chatClientIP`) for the per-source budgets
  (`client_budget.go`), the access-request IP hash, the chat client's city,
  the entry report and the quiet-log source. Through CloudFront, traefik
  sees CloudFront's edge and overwrites `X-Forwarded-For` with it, so every
  client of one edge would share one rate-limit bucket. The fix is in this change
  (`api/edge.go`): the prod distribution adds `X-Tokenman-Edge: <secret>`
  and forwards `CloudFront-Viewer-Address` (origin request policy
  `AllViewerAndCloudFrontHeaders-2022-06`); with
  `CCQUOTA_CDN_EDGE_SECRET=<the same secret>` in the hub's `site.env`, a
  request carrying it is taken from that address. Without the secret, the
  header is dropped unread.
- **Headers, cookies, bodies.** Every header (Authorization, cookies,
  `Upgrade`), query string and method reaches the origin
  (`AllViewer…`); bodies up to CloudFront's limits (a POST body is not
  capped at a size that matters here).
- **The viewer's Host.** The prod distribution forwards it, so the hub
  still tells `tokenman.io` (the site, the portal) from `core` — and
  CloudFront dials `origin.tokenman.io` (an A record on the EIP that no
  client uses) with SNI = that Host, so traefik answers with the certificate
  it already has for it (`core-tls`, `extra-tls`). No certificate or Ingress
  changes on the box.
- **Certificates.** Viewers get the ACM certificate in us-east-1 (`core`,
  `tokenman.io`, `www`, `cdn`). cert-manager keeps renewing the box's own
  through `/.well-known/acme-challenge/*`, which the prod distribution sends
  to the origin over port 80.

## Tested (2026-12-01, before any switch)

Through the test distribution (`https://cdn.tokenman.io`) and the prod
distribution pinned with `--resolve core.tokenman.io:443:<CloudFront IP>`
(also `tokenman.io`): `/readyz` 200, `/version` 200 (`Via: … CloudFront`),
the relay canary's WebSocket upgrade `101`, an authenticated
`fleet_sessions` (750 KB) 200, held long polls with `If-None-Match` (200
after 2–10 s, the body intact), `/v1/live/stream` (SSE) 100 s open with the
same 54 events as direct, and an **MCP `wait` with `timeout_s=75`: 504 at
60.3 s through CloudFront, 200 at 75.3 s direct** — with the distributions
then at a 60 s origin timeout. They are at 120 s since 2026-12-02.

## The two distributions

| | test (`tokenman-hub-edge-test`) | prod (`tokenman-hub-edge`) |
|---|---|---|
| alias | `cdn.tokenman.io` (DNS: an alias to it — a new name) | `tokenman.io` `www.tokenman.io` `core.tokenman.io` (DNS **unchanged** until `cutover`) |
| origin | `core.tokenman.io`, **Host rewritten** to it (`AllViewerExceptHostHeader`) — the box sees what it sees today | `origin.tokenman.io`, the viewer's Host forwarded (`AllViewerAndCloudFrontHeaders-2022-06`) + `X-Tokenman-Edge` |
| for | pointing a client at it (`FLEET_HUB_URL=https://cdn.tokenman.io`) | the switch; rehearsed with `curl --resolve core.tokenman.io:443:<CloudFront IP>` |

Both: `CachingDisabled`, all methods, redirect to https, origin https only
(TLS 1.2), origin timeout 120 s, keep-alive 60 s, PriceClass_200, IPv4 only (a
geo record's default AAAA would also answer mainland IPv6 clients).

```sh
deploy/aws/cloudfront/hub-edge.sh cert            # ACM (us-east-1) + its validation CNAMEs
deploy/aws/cloudfront/hub-edge.sh secret          # SSM /fleet-core/cdn-edge-secret (SecureString)
deploy/aws/cloudfront/hub-edge.sh create test
deploy/aws/cloudfront/hub-edge.sh create prod
deploy/aws/cloudfront/hub-edge.sh test-dns        # cdn.tokenman.io → the test distribution
deploy/aws/cloudfront/hub-edge.sh probe https://cdn.tokenman.io
deploy/aws/cloudfront/hub-edge.sh probe https://core.tokenman.io "$(dig +short d….cloudfront.net | head -1)"
```

## Before the switch

1. **Mainland callers of `core.tokenman.io`.** The Shenzhen ingress is not one
   (it dials `edge-origin.tokenman.io`, the GA, which names the EIP by IP —
   checked 2026-12-02: `aliyun ga ListEndpointGroups` → `44.242.37.244`, `Ip`).
   But anything in mainland that uses `core.tokenman.io` directly (the
   `ack-sz-cn` credproxy and template) moves to CloudFront with the switch.
   Try one of them against `cdn.tokenman.io` first, or give `core` a CN geo
   record on the GA (as `tokenman.io` / `www` have) in the same change.
2. **The hub reads the viewer.** Release a hub with this change, put
   `CCQUOTA_CDN_EDGE_SECRET=$(aws ssm get-parameter --name /fleet-core/cdn-edge-secret --with-decryption …)`
   in `/etc/fleet-core/secrets/site.env`, `bootstrap.sh apply`, roll the hub.
   It reads nothing until CloudFront sends the header.
3. **Long holds.** A hub with `waitHoldMax` (MCP `wait` ≤ 110 s) under the
   120 s origin timeout; the release train's publish measured or kept off
   CloudFront (above).
4. **TTL.** Lower `core.tokenman.io` to 60 s a day ahead (it is 300 s; the
   geo records are already 60 s), so the switch and its undo take a minute.
5. **A soak on the test name.** One fleet node (`FLEET_HUB_URL=https://cdn.tokenman.io`)
   and the console in a browser for a day: the node link stays up through
   CloudFront, spawns, the terminal, MCP.

## The release train's road: `origin.tokenman.io`

The train (release-train.yml, release-images.yml, hub-deploy's health check)
reads `FLEET_HUB_URL_AWS`, set to `https://origin.tokenman.io`: an A record on
the EIP that no CDN fronts, served by the hub through its own Ingress
(`ORIGIN_HOSTS=origin.tokenman.io` in `/etc/fleet-core/deploy.env`, read by
`bootstrap.sh`; certificate `origin-tls`, HTTP-01 straight to the box). The
publish POST (up to 8 min) never meets CloudFront's 120 s. The hub must know
the name, or its preview gate answers **421 `unknown preview host`** to
everything there (`preview.go`: with previews on, a host that is neither the
hub's public URL, a `CCQUOTA_PUBLIC_HOSTS` key nor a preview alias is taken for
a preview). So the box's `site.env` lists it exactly as `core`:
`CCQUOTA_PUBLIC_HOSTS=… origin.tokenman.io=https://tokenman.io` and
`CCQUOTA_SITE_HOSTS=… origin.tokenman.io=sandbox` (then `bootstrap.sh apply`
and roll the hub). `CCQUOTA_PREVIEW_HUB_ALIASES` cannot take it: an alias
must be on the hub's own registrable domain. Answers there are then the same
as on `core`; publish is authorized by the run's GitHub OIDC token, not the
host.
After the switch, set `HUB_URLS_AWS="https://origin.tokenman.io https://core.tokenman.io"`
so the post-release health check also reads the hub through CloudFront.

## The switch

```sh
deploy/aws/cloudfront/hub-edge.sh plan cutover    # read it: 3 UPSERTs, the CN records untouched
deploy/aws/cloudfront/hub-edge.sh cutover
```

Watch: the hub's `/readyz` through each name; `GET /v1/fleet/fleet_alerts`;
the hub log (`GET … 5xx`, `held=`); the node roster (every machine
re-dials within ~1 min as resolvers expire); CloudWatch `NetworkOut` of the
box falls and the distribution's `BytesDownloaded` rises.

**Undo**: `hub-edge.sh rollback` — the three records back on the Elastic IP
(TTL 60 s). The distributions stay; nothing on the box changed.

## Locking the origin (after a week on CloudFront)

80/443 stay open to the world today, which leaves a way around CloudFront (and
its free egress). Once every client is through CloudFront, allow 80/443 only from:

- the managed prefix list `com.amazonaws.global.cloudfront.origin-facing`
  (it counts as ~55 rules: give it **its own security group** — the box's has
  4 rules today and an SG holds 60);
- the Aliyun GA sources (`PROXY_PROTOCOL_IPS` in `deploy.env`) and the
  Shenzhen ingress' egress (`EDGE_TRUSTED_IPS`);
- leave 22022 (the door) as it is; SSM needs no inbound rule.

Anyone else then times out instead of reaching traefik. With the origin locked, the
secret header still matters: it is what proves a `CloudFront-Viewer-Address` came
from **our** distribution, not someone else's distribution aimed at this origin.

**The release train is the catch.** It talks to the hub on `origin.tokenman.io`
(`FLEET_HUB_URL_AWS`; an Ingress of its own, `ORIGIN_HOSTS` in `deploy.env`,
certificate `origin-tls`) because its publish holds up to 8 min — past
CloudFront's 120 s — and it runs on GitHub-hosted runners, whose addresses are
thousands of changing ranges (`api.github.com/meta` `actions`): no security
group can list them. The release-images build in the ACK cluster dials the
same name from Shenzhen. So the lock-down needs, first, another road for those:

- **SSM port forwarding** from the runner: the train's OIDC role already runs
  `AWS-RunShellScript` on the box; add `ssm:StartSession` on the box with the
  document `AWS-StartPortForwardingSession` (portNumber 443), install the
  session-manager plugin in the job, and point the train at
  `https://origin.tokenman.io` with `curl --resolve origin.tokenman.io:<local port>:127.0.0.1`
  (or `FLEET_HUB_URL_AWS=https://origin.tokenman.io:<local port>` and an
  `/etc/hosts` line on the runner). Inbound stays closed; the ACK build would
  need the same, or to fetch the release through CloudFront (a GET that streams,
  no long hold);
- or **don't lock 443** — the egress saving does not depend on it: clients
  follow DNS to CloudFront either way, and the secret header is what keeps a
  forged viewer address out. Lock port 80 only to CloudFront + the GA if
  anything.

## Mainland TLS (2026-12-03)

A mainland viewer used to cross the Pacific for its TLS handshake: the TCP GA
(`tokenman-cn-ga`) passes bytes through, so every new connection paid the
handshake to us-west (~0.3–0.7 s from Shanghai). `tokenman.io` and `www` now
resolve, for CN, to a second accelerator, **`tokenman-cn-ga-l7`**
(`ga-bp1lk10wjkql1sr9syza2`, acceleration area cn-hongkong — no ICP filing),
whose HTTPS listener ends TLS in Hong Kong and dials the EIP over HTTPS.
Measured from Shanghai before the switch (`--resolve`): TLS 0.13 s vs 0.4–0.7 s,
a WebSocket upgrade 0.5 s vs 1.1–2.1 s, MCP `initialize` 0.64 s vs 2.3 s;
a warm connection is the same ~0.21 s either way (the Pacific).

- **What stays on the TCP GA:** `core.tokenman.io` (node control links, the ACK
  pods) and `edge-origin.tokenman.io` (the Shenzhen ingress, PROXY protocol and
  `X-Forwarded-Host` — an HTTPS listener can send neither).
- **Listener:** HTTPS 443, HTTP/2 to viewers, HTTP/1.1 to the EIP, idle timeout
  60 s (GA's maximum — every WebSocket / SSE the hub serves pings at ≤ 20 s),
  request timeout 180 s (an MCP `wait` holds ≤ 110 s; a 90 s hold was checked).
  `X-Real-IP`, `GA-ID`, `GA-X-Forward-Proto` on.
- **The viewer's address:** GA cannot add a secret header here (its forwarding
  rules answer `SystemBusy` on this instance), but it OVERWRITES `GA-ID` with its
  own id and `X-Real-IP` with the viewer, and passes a viewer's
  `X-Forwarded-Host` through (all checked against a header echo). So traefik
  trusts the L7 GA's egress (its endpoint group's `EndpointGroupIpList`, in
  `EDGE_TRUSTED_IPS`), and the hub (`CCQUOTA_GA_EDGE_IDS`,
  [`api/edge.go`](../../../tokenledger/hub/api/edge.go)) takes a request whose
  `GA-ID` is listed from `X-Real-IP` and drops its `X-Forwarded-Host`.
- **The certificate:** cert-manager's own `ga-tls` (`GA_CERT_HOSTS`), copied to
  Alibaba Cloud's certificate service by the CronJob `ga-cert-sync`
  ([`../ga-cert-sync/ga-cert-sync.py`](../ga-cert-sync/ga-cert-sync.py), every 6 h)
  and set on `GA_LISTENER_ID` — no certificate is ever placed by hand. Its access
  key is RAM user `tokenman-ga-certsync` (upload / list / delete certificates,
  describe / update GA listeners only), kept in SSM `/fleet-core/aliyun-ga-certsync`
  and the Secret `fleet-hub/aliyun-ga-certsync`. A sync that stops shows as the
  China vantage's TLS failing on the status page well before the 30-day margin.
- **Rollback:** point the CN geo records of `tokenman.io` and `www` back at
  `8.212.8.11` / `8.212.12.97` (TTL 60 s); nothing else depends on the L7 GA.
