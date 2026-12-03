#!/usr/bin/env bash
# fleet-vantage-probe-selftest.sh — bin/fleet-vantage-probe.py against a stub
# curl: five targets a minute, the key only ever in a 0600 header file (never
# argv), a report the hub refused stays spooled and goes out with the next one.
set -euo pipefail
BIN=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/stub" "$T/conf"
cat >"$T/stub/curl" <<'EOF'
#!/usr/bin/env bash
# argv log (the key must never be here), then a canned answer
printf '%s\n' "$*" >>"$STUB_LOG"
url="" dump="" hdr=""
while [ $# -gt 0 ]; do
  case $1 in
    -D) dump=$2; shift 2 ;;
    -H) case $2 in @*) hdr=${2#@} ;; esac; shift 2 ;;
    -o|-m|-w|--max-redirs|-X|--data-binary) shift 2 ;;
    http*) url=$1; shift ;;
    *) shift ;;
  esac
done
cat >/dev/null || true
if [ -n "$hdr" ]; then
  perm=$(python3 -c 'import os,sys;print(oct(os.stat(sys.argv[1]).st_mode & 0o777)[2:])' "$hdr")
  [ "$perm" = 600 ] || { echo "header file $perm" >>"$STUB_LOG"; }
  grep -q '^Authorization: Bearer tm_secret_key$' "$hdr" || echo "bad header" >>"$STUB_LOG"
fi
[ -n "$dump" ] && printf 'HTTP/1.1 200 OK\r\nMcp-Session-Id: s1\r\n\r\n' >"$dump"
case $url in
  */v1/health/vantage) code=${STUB_REPORT:-200} ;;
  *claudefleet*) code=503 ;;
  *) code=200 ;;
esac
printf '%s 0.010 0.040 0.120 0.300 0.320' "$code"
EOF
chmod +x "$T/stub/curl"
printf 'VANTAGE=cn\nVANTAGE_KEY=tm_secret_key\nCLAUDEFLEET=https://claudefleet.example\n' >"$T/conf/env"
chmod 600 "$T/conf/env"
export PATH="$T/stub:$PATH" STUB_LOG="$T/curl.log" FLEET_VANTAGE_CONF="$T/conf/env" FLEET_VANTAGE_STATE="$T/state"
fail() { echo "FAIL $*"; exit 1; }

# A: a dry run measures five targets; claudefleet's 503 is a failure; mcp adds two calls
out=$(python3 "$BIN/fleet-vantage-probe.py" --once --dry-run)
n=$(printf '%s' "$out" | python3 -c 'import json,sys;d=json.load(sys.stdin);print(len(d["results"]))')
[ "$n" = 5 ] || fail "A targets $n"
printf '%s' "$out" | python3 -c '
import json,sys;d={r["target"]:r for r in json.load(sys.stdin)["results"]}
assert d["site"]["ok"] and d["mcp"]["ok"] and d["signin"]["ok"] and not d["claudefleet"]["ok"], d
assert d["mcp"]["ms"]==640 and d["site"]["dns_ms"]==10 and d["site"]["tls_ms"]==120, d' || fail "A results"
grep -q tm_secret_key "$T/curl.log" && fail "A key in argv"
grep -q 'header file\|bad header' "$T/curl.log" && fail "A header file"
grep -q 'Mcp-Session-Id: s1' "$T/curl.log" || fail "A session id not carried"
[ -s "$T/state/probe.log" ] || fail "A local log"
echo "PASS A dry run: five targets, key off argv"

# B: a refused report stays spooled; the next minute sends both
STUB_REPORT=503 python3 "$BIN/fleet-vantage-probe.py" --once && fail "B refused report exits 0"
n=$(python3 -c 'import json,sys;print(len(json.load(open(sys.argv[1]))))' "$T/state/spool.json")
[ "$n" = 5 ] || fail "B spool $n"
: >"$T/curl.log"
python3 "$BIN/fleet-vantage-probe.py" --once || fail "B second report"
n=$(python3 -c 'import json,sys;print(len(json.load(open(sys.argv[1]))))' "$T/state/spool.json")
[ "$n" = 0 ] || fail "B spool after send $n"
echo "PASS B spool and resend"
for f in "$T"/state/.hdr-*; do [ -e "$f" ] && fail "header file left behind"; done
echo "PASS fleet-vantage-probe"
