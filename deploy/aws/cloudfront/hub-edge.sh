#!/bin/bash
# hub-edge.sh — CloudFront in front of the hub's AWS box (deploy/aws/cloudfront/README.md).
#
# Why: the box's internet egress (~700–900 GB a month, $0.09/GB) is the hub's
# API answers. CloudFront → origin transfer is free and CloudFront's own egress
# has 1 TB / 10 M requests a month free, so the same answers through CloudFront
# cost ~nothing until the bill passes 1 TB.
#
#   hub-edge.sh cert              request (or show) the us-east-1 ACM certificate for
#                                 $EDGE_NAMES and UPSERT its DNS validation records
#   hub-edge.sh secret            create the origin secret in SSM ($EDGE_SECRET_PARAM)
#                                 if missing — never printed
#   hub-edge.sh create test       the TEST distribution: alias $TEST_NAME, origin
#                                 $LIVE_NAME with Host rewritten to it — the box sees
#                                 exactly today's requests; no box change
#   hub-edge.sh create prod       the CUTOVER distribution: aliases $PROD_ALIASES, origin
#                                 $ORIGIN_NAME, the viewer's Host forwarded (the box
#                                 answers it with its own certificate); no DNS changed
#   hub-edge.sh test-dns          $TEST_NAME → the test distribution (a new name only)
#   hub-edge.sh status            both distributions, the certificate, what DNS says
#   hub-edge.sh probe <url> [ip]  health · a held long poll · a websocket echo, against
#                                 <url> (optionally pinned to <ip> with --resolve)
#   hub-edge.sh cutover           UPSERT $PROD_ALIASES' default records → the prod
#                                 distribution (alias A); the CN geo record stays
#   hub-edge.sh rollback          put $PROD_ALIASES' default records back on $EIP
#   hub-edge.sh plan cutover|rollback   print the Route 53 change batch, send nothing
#
# Settings (environment): AWS_REGION (us-west-2) · ZONE_ID (tokenman.io's hosted
# zone, looked up by name when unset) · EIP (the box's Elastic IP) · LIVE_NAME
# (core.tokenman.io) · ORIGIN_NAME (origin.tokenman.io: an A record on $EIP that
# no client uses — the prod distribution's origin, so it never loops back through
# CloudFront) · TEST_NAME (cdn.tokenman.io) · PROD_ALIASES (tokenman.io
# www.tokenman.io core.tokenman.io) · EDGE_SECRET_PARAM (/fleet-core/cdn-edge-secret).
# Credentials are the caller's; nothing here touches the box.
set -euo pipefail

AWS=${FLEET_AWS:-aws}
AWS_REGION=${AWS_REGION:-us-west-2}
LIVE_NAME=${LIVE_NAME:-core.tokenman.io}
ORIGIN_NAME=${ORIGIN_NAME:-origin.tokenman.io}
TEST_NAME=${TEST_NAME:-cdn.tokenman.io}
PROD_ALIASES=${PROD_ALIASES:-tokenman.io www.tokenman.io core.tokenman.io}
EDGE_NAMES="$LIVE_NAME $TEST_NAME $PROD_ALIASES"
EIP=${EIP:-44.242.37.244}
EDGE_SECRET_PARAM=${EDGE_SECRET_PARAM:-/fleet-core/cdn-edge-secret}
# the header the prod distribution adds on every origin request; the hub takes
# CloudFront-Viewer-Address as the client only when it carries the secret
# (CCQUOTA_CDN_EDGE_SECRET, tokenledger/hub/api/edge.go)
EDGE_SECRET_HEADER=X-Tokenman-Edge
# AWS managed policies (the same ids in every account)
CACHING_DISABLED=4135ea2d-6df8-44a3-9df3-4b5a84be39ad
ALL_VIEWER_AND_CF_HEADERS=33f36d7e-f396-46d9-90e0-52428a34d9dc   # AllViewerAndCloudFrontHeaders-2022-06
ALL_VIEWER_EXCEPT_HOST=b689b0a8-53d0-40ab-baf2-68738e2966ac      # AllViewerExceptHostHeader
CF_ZONE=Z2FDTNDATAQYW2   # CloudFront's alias hosted zone
TAG_TEST=tokenman-hub-edge-test
TAG_PROD=tokenman-hub-edge

die() { echo "hub-edge: $*" >&2; exit 1; }
say() { echo "hub-edge: $*" >&2; }
fqdn() { case $1 in *.) echo "$1" ;; *) echo "$1." ;; esac; }

zone_id() {
  [ -n "${ZONE_ID:-}" ] && { echo "$ZONE_ID"; return; }
  local apex=${LIVE_NAME#*.}
  $AWS route53 list-hosted-zones-by-name --dns-name "$apex" \
    --query "HostedZones[?Name=='$(fqdn "$apex")'].Id | [0]" --output text | sed 's#/hostedzone/##'
}

cert_arn() {
  $AWS acm list-certificates --region us-east-1 --certificate-statuses PENDING_VALIDATION ISSUED \
    --query "CertificateSummaryList[?DomainName=='$LIVE_NAME'].CertificateArn | [0]" --output text
}

cmd_cert() {
  local arn names
  arn=$(cert_arn)
  if [ -z "$arn" ] || [ "$arn" = None ]; then
    # shellcheck disable=SC2086
    names=$(echo $EDGE_NAMES | tr ' ' '\n' | grep -vx "$LIVE_NAME" | sort -u | tr '\n' ' ')
    # shellcheck disable=SC2086
    arn=$($AWS acm request-certificate --region us-east-1 --domain-name "$LIVE_NAME" \
      --subject-alternative-names $names --validation-method DNS \
      --tags Key=project,Value=tokenman-core Key=purpose,Value=hub-cloudfront \
      --query CertificateArn --output text)
    say "requested $arn"; sleep 10
  fi
  # the validation records are new names (_<hash>.<name>): no live record changes
  $AWS acm describe-certificate --region us-east-1 --certificate-arn "$arn" \
    --query 'Certificate.DomainValidationOptions[].ResourceRecord' --output json |
    python3 -c '
import json, sys
ch = [{"Action": "UPSERT", "ResourceRecordSet": {"Name": r["Name"], "Type": "CNAME", "TTL": 300,
       "ResourceRecords": [{"Value": r["Value"]}]}} for r in json.load(sys.stdin) if r]
print(json.dumps({"Comment": "hub-edge: ACM validation", "Changes": ch}))' > "$tmp/validation.json"
  $AWS route53 change-resource-record-sets --hosted-zone-id "$(zone_id)" \
    --change-batch "file://$tmp/validation.json" --query ChangeInfo.Status --output text >/dev/null
  say "validation records in place; waiting for ISSUED"
  $AWS acm wait certificate-validated --region us-east-1 --certificate-arn "$arn"
  echo "$arn"
}

cmd_secret() {
  if $AWS ssm get-parameter --region "$AWS_REGION" --name "$EDGE_SECRET_PARAM" \
       --query Parameter.Name --output text >/dev/null 2>&1; then
    say "$EDGE_SECRET_PARAM exists"; return
  fi
  $AWS ssm put-parameter --region "$AWS_REGION" --name "$EDGE_SECRET_PARAM" --type SecureString \
    --value "$(openssl rand -hex 32)" --description "CloudFront → hub origin header ($EDGE_SECRET_HEADER)" >/dev/null
  say "$EDGE_SECRET_PARAM created"
}

dist_id() {  # $1 = the distribution's Comment tag
  $AWS cloudfront list-distributions \
    --query "DistributionList.Items[?Comment=='$1'].Id | [0]" --output text
}

# dist_config test|prod — the DistributionConfig JSON.
dist_config() {
  local kind=$1 arn secret=""
  arn=$(cert_arn); { [ -n "$arn" ] && [ "$arn" != None ]; } || die "no certificate: run \`hub-edge.sh cert\` first"
  if [ "$kind" = prod ]; then
    secret=$($AWS ssm get-parameter --region "$AWS_REGION" --name "$EDGE_SECRET_PARAM" \
      --with-decryption --query Parameter.Value --output text) || die "no $EDGE_SECRET_PARAM: run \`hub-edge.sh secret\`"
  fi
  KIND=$kind ARN=$arn SECRET=$secret SECRET_HEADER=$EDGE_SECRET_HEADER LIVE=$LIVE_NAME ORIGIN=$ORIGIN_NAME \
  TEST=$TEST_NAME ALIASES="$PROD_ALIASES" CD=$CACHING_DISABLED AVC=$ALL_VIEWER_AND_CF_HEADERS \
  AVX=$ALL_VIEWER_EXCEPT_HOST TAG_TEST=$TAG_TEST TAG_PROD=$TAG_PROD python3 -c '
import json, os, time
e = os.environ
prod = e["KIND"] == "prod"
methods = {"Quantity": 7, "Items": ["GET", "HEAD", "OPTIONS", "PUT", "POST", "PATCH", "DELETE"],
           "CachedMethods": {"Quantity": 2, "Items": ["GET", "HEAD"]}}
def origin(oid, proto):
    o = {"Id": oid, "DomainName": e["ORIGIN"] if prod else e["LIVE"], "OriginPath": "",
         "CustomOriginConfig": {"HTTPPort": 80, "HTTPSPort": 443, "OriginProtocolPolicy": proto,
             "OriginSslProtocols": {"Quantity": 1, "Items": ["TLSv1.2"]},
             # 120 s: the default quota (1-120 s, more needs an increase);
             # the hub holds a fleet_sessions long poll 25 s, a remote start
             # 60 s, an MCP wait 110 s (waitHoldMax)
             "OriginReadTimeout": 120, "OriginKeepaliveTimeout": 60},
         "CustomHeaders": {"Quantity": 0},
         "ConnectionAttempts": 3, "ConnectionTimeout": 10,
         "OriginShield": {"Enabled": False}}
    if prod:
        o["CustomHeaders"] = {"Quantity": 1, "Items": [{"HeaderName": e["SECRET_HEADER"], "HeaderValue": e["SECRET"]}]}
    return o
def behavior(target, viewer):
    return {"TargetOriginId": target, "ViewerProtocolPolicy": viewer, "AllowedMethods": methods,
            "Compress": False,  # SSE / long polls stream; the hub compresses what it compresses
            "CachePolicyId": e["CD"], "OriginRequestPolicyId": e["AVC"] if prod else e["AVX"],
            "SmoothStreaming": False, "FieldLevelEncryptionId": "",
            "LambdaFunctionAssociations": {"Quantity": 0}, "FunctionAssociations": {"Quantity": 0},
            "TrustedSigners": {"Enabled": False, "Quantity": 0}, "TrustedKeyGroups": {"Enabled": False, "Quantity": 0}}
aliases = e["ALIASES"].split() if prod else [e["TEST"]]
origins = [origin("hub", "https-only")]
cache_behaviors = {"Quantity": 0}
if prod:
    # cert-manager renews the box certificates by HTTP-01 on port 80: the
    # challenge path goes to the origin over http, everything else redirects
    origins.append(origin("hub-http", "http-only"))
    b = behavior("hub-http", "allow-all"); b["PathPattern"] = "/.well-known/acme-challenge/*"
    cache_behaviors = {"Quantity": 1, "Items": [b]}
cfg = {"CallerReference": "%s-%d" % (e["KIND"], time.time()),
       "Comment": e["TAG_PROD"] if prod else e["TAG_TEST"],
       "Enabled": True, "PriceClass": "PriceClass_200", "HttpVersion": "http2", "IsIPV6Enabled": False,
       "Aliases": {"Quantity": len(aliases), "Items": aliases},
       "Origins": {"Quantity": len(origins), "Items": origins},
       "DefaultCacheBehavior": behavior("hub", "redirect-to-https"),
       "CacheBehaviors": cache_behaviors,
       "ViewerCertificate": {"ACMCertificateArn": e["ARN"], "SSLSupportMethod": "sni-only",
                             "MinimumProtocolVersion": "TLSv1.2_2021"},
       "Restrictions": {"GeoRestriction": {"RestrictionType": "none", "Quantity": 0}},
       "DefaultRootObject": "", "WebACLId": "",
       "CustomErrorResponses": {"Quantity": 0},
       "Logging": {"Enabled": False, "IncludeCookies": False, "Bucket": "", "Prefix": ""}}
print(json.dumps(cfg))'
}

cmd_create() {
  local kind=${1:-} tag id
  case $kind in test) tag=$TAG_TEST ;; prod) tag=$TAG_PROD ;; *) die "create test|prod" ;; esac
  id=$(dist_id "$tag")
  if [ -n "$id" ] && [ "$id" != None ]; then say "$tag exists: $id (change it in the console or delete + create)"; echo "$id"; return; fi
  dist_config "$kind" > "$tmp/dist.json"
  id=$($AWS cloudfront create-distribution --distribution-config "file://$tmp/dist.json" \
    --query Distribution.Id --output text)
  say "created $tag: $id — deploying takes a few minutes (\`aws cloudfront wait distribution-deployed --id $id\`)"
  echo "$id"
}

dist_domain() { $AWS cloudfront get-distribution --id "$1" --query Distribution.DomainName --output text; }

# alias_batch <action-comment> <names> <target: cf-domain | eip>
alias_batch() {
  local target=$2 names=$3 zone=$1
  ZONEID=$zone TARGET=$target NAMES="$names" EIP=$EIP CFZ=$CF_ZONE python3 -c '
import json, os, subprocess
e = os.environ
ch = []
cur = json.loads(subprocess.check_output([os.environ.get("FLEET_AWS", "aws"), "route53", "list-resource-record-sets",
       "--hosted-zone-id", e["ZONEID"], "--output", "json"]))["ResourceRecordSets"]
for n in e["NAMES"].split():
    name = n.rstrip(".") + "."
    # the record clients resolve outside China: the geo default set when the
    # name has one (CN keeps its accelerator), else the plain record
    sets = [r for r in cur if r["Name"] == name and r["Type"] in ("A", "AAAA")]
    geo = [r for r in sets if r.get("GeoLocation", {}).get("CountryCode") == "*"]
    base = {"Name": name}
    if geo:
        base.update(SetIdentifier=geo[0]["SetIdentifier"], GeoLocation={"CountryCode": "*"})
    elif any(r.get("SetIdentifier") for r in sets):
        raise SystemExit("%s: routing policy other than geo-default; refusing" % name)
    if e["TARGET"] == "eip":
        # back: A on the Elastic IP, TTL 60
        ch.append({"Action": "UPSERT", "ResourceRecordSet": dict(base, Type="A", TTL=60,
                   ResourceRecords=[{"Value": e["EIP"]}])})
    else:
        # A only. No AAAA: a geo set answers a type the CN set lacks from the
        # default set, so a default AAAA would send mainland IPv6 clients to
        # CloudFront instead of the accelerator.
        ch.append({"Action": "UPSERT", "ResourceRecordSet": dict(base, Type="A",
                   AliasTarget={"HostedZoneId": e["CFZ"], "DNSName": e["TARGET"], "EvaluateTargetHealth": False})})
print(json.dumps({"Comment": "hub-edge", "Changes": ch}, indent=1))'
}

cmd_plan() {
  local what=${1:-} id
  case $what in
    cutover) id=$(dist_id "$TAG_PROD"); [ -n "$id" ] && [ "$id" != None ] || die "no prod distribution"
             alias_batch "$(zone_id)" "$(dist_domain "$id")" "$PROD_ALIASES" ;;
    rollback) alias_batch "$(zone_id)" eip "$PROD_ALIASES" ;;
    test-dns) id=$(dist_id "$TAG_TEST"); [ -n "$id" ] && [ "$id" != None ] || die "no test distribution"
              alias_batch "$(zone_id)" "$(dist_domain "$id")" "$TEST_NAME" ;;
    *) die "plan cutover|rollback|test-dns" ;;
  esac
}

apply_plan() {
  cmd_plan "$1" > "$tmp/batch.json"
  cat "$tmp/batch.json" >&2
  $AWS route53 change-resource-record-sets --hosted-zone-id "$(zone_id)" \
    --change-batch "file://$tmp/batch.json" --query ChangeInfo.Id --output text
}

cmd_status() {
  local t id
  echo "certificate: $(cert_arn)"
  for t in $TAG_TEST $TAG_PROD; do
    id=$(dist_id "$t")
    if [ -n "$id" ] && [ "$id" != None ]; then
      $AWS cloudfront get-distribution --id "$id" \
        --query "[Distribution.Id, Distribution.DomainName, Distribution.Status, join(' ', Distribution.DistributionConfig.Aliases.Items)]" \
        --output text | sed "s/^/$t: /"
    else echo "$t: none"; fi
  done
  for n in $PROD_ALIASES $TEST_NAME $ORIGIN_NAME; do echo "$n → $(dig +short "$n" | tr '\n' ' ')"; done
}

# probe <url> [ip]: what a fleet client leans on, through whatever <url> reaches
cmd_probe() {
  local url=${1:?probe <url> [ip]} ip=${2:-} host res=()
  host=$(echo "$url" | sed -E 's#^https?://([^/:]+).*#\1#')
  [ -n "$ip" ] && res=(--resolve "$host:443:$ip")
  echo "== /readyz";  curl -sS ${res[@]+"${res[@]}"} -o /dev/null -w '%{http_code} %{time_total}s via %{remote_ip}\n' "$url/readyz"
  echo "== /version"; curl -sS ${res[@]+"${res[@]}"} -D - -o /dev/null "$url/version" | grep -iE '^(HTTP|x-cache|via|server)' || true
  echo "== held 25 s (fleet_sessions?wait=25, no token: the gate answers at once — a 401 is the expected reach)"
  curl -sS ${res[@]+"${res[@]}"} -o /dev/null -w '%{http_code} %{time_total}s\n' "$url/v1/fleet/fleet_sessions?wait=25"
  echo "== websocket echo ($host/v1/node/peer-relay-canary)"
  python3 - "$url" "$ip" <<'PY'
import base64, os, socket, ssl, sys, urllib.parse
url, ip = sys.argv[1], sys.argv[2]
u = urllib.parse.urlsplit(url)
raw = socket.create_connection((ip or u.hostname, 443), timeout=15)
s = ssl.create_default_context().wrap_socket(raw, server_hostname=u.hostname)
key = base64.b64encode(os.urandom(16)).decode()
s.sendall(("GET /v1/node/peer-relay-canary HTTP/1.1\r\nHost: %s\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
           "Sec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\n\r\n" % (u.hostname, key)).encode())
head = b""
while b"\r\n\r\n" not in head:
    head += s.recv(4096)
print(head.split(b"\r\n")[0].decode())
PY
}

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
case ${1:-} in
  cert) cmd_cert ;;
  secret) cmd_secret ;;
  create) shift; cmd_create "$@" ;;
  test-dns) apply_plan test-dns ;;
  status) cmd_status ;;
  probe) shift; cmd_probe "$@" ;;
  plan) shift; cmd_plan "$@" ;;
  cutover) apply_plan cutover ;;
  rollback) apply_plan rollback ;;
  *) sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
