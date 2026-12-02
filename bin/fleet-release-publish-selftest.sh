#!/bin/bash
# fleet-release-publish-selftest.sh — bin/fleet-release-publish.sh, the CI half of
# «stable is pushed to the hub» (issue #2772, EPIC #2770 C2). The hub half —
# hashing the archive into the commit's tree, the OIDC check, forward only — is
# Go's (tokenledger hub/api fleet_publish_test.go); this pins what is SENT.
#
# Pinned, against a fake hub on 127.0.0.1 that records each POST:
#   A. the first publish (the hub has no stable: 404): prev empty, the commits
#      part is `git cat-file --batch` of the sha alone, the tree part gunzips to
#      exactly `git archive --format=tar <sha>`, the run URL rides along;
#   B. the next one: prev = the hub's stable, the chain is every first-parent
#      commit from it to the sha, newest first;
#   C. the identity: FLEET_PUBLISH_TOKEN goes as a Bearer header and never on
#      curl's argv; in Actions the runtime's OIDC token (audience
#      ccquota-fleet-release) is fetched and sent instead; neither → exit 2;
#      temporary OIDC errors retry at most three times; 401/403, malformed JSON
#      and invalid tokens never publish or fall back; no response body is logged;
#   D. the hub's answer: 409 → exit 1 with its words, 200 → exit 0; the same sha
#      as the hub's stable sends an empty chain; --dry-run POSTs nothing;
#   E. --train <file> (issue #3142): the release train's ledger goes as the
#      `train` part, byte for byte; no --train sends no such part; a missing
#      file is refused before anything is sent.
#   F. the train signs (issue #3559): with FLEET_RELEASE_SIGN_KEY the train's
#      public key goes as `signer`; a 202 from a keyless hub is checked against
#      the checkout and answered with the two signatures (both verify under the
#      key, the SSHSIG with ssh-keygen); a manifest that is not the commit's
#      bytes is never signed; the key is never on curl's argv; a 428 says the
#      run has no key.
#   G. --ref (the Mac lane's, issues #4671, #4790) is an unknown option: exit 2,
#      nothing POSTed.
#   H. --stage / --commit (issue #3867): a stage is POSTed only to a hub whose /key
#      says the train signs and only with the key here (else exit 4, nothing sent),
#      carries no ledger and keeps the 202 in its dir; --commit signs that, one POST
#      with the ledger and no tree; a stage the hub no longer waits for (409), or
#      none in the dir, is the whole publish.
#   I. --dist <dir> (BREAK-IT release-ccquota-from-train): each ccquota-<os>-<arch>
#      there goes as one `dist` part (its filename the name), nothing else from
#      the dir; no --dist sends none; a dir with none is refused before anything
#      is sent; before signing, the manifest's ccquota-* must be exactly those
#      bytes and its ccquota_src the commit's node source — else not signed.
# Hermetic: a sandbox repo, a loopback hub. Exit 0 = pass.
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
PUB="$BIN/fleet-release-publish.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/publish-selftest.XXXXXX")" || exit 2
WORK="$(cd "$WORK" && pwd -P)"
HUBPID=""
trap '[ -z "$HUBPID" ] || { kill "$HUBPID"; wait "$HUBPID"; } 2>/dev/null; rm -rf "$WORK"' EXIT
N=0 BAD=0
ok() { N=$((N + 1)); }
bad() { N=$((N + 1)); BAD=$((BAD + 1)); printf 'FAIL: %s\n' "$1" >&2; }
has() { case "$2" in *"$3"*) ok ;; *) bad "$1 — wanted «$3» in:
$2" ;; esac; }
hasnt() { case "$2" in *"$3"*) bad "$1 — «$3» should not be in:
$2" ;; *) ok ;; esac; }
eq() { [ "$2" = "$3" ] && ok || bad "$1 — wanted «$2», got «$3»"; }
command -v python3 >/dev/null 2>&1 || { echo "fleet-release-publish-selftest: SKIP (no python3)"; exit 0; }

unset FLEET_PUBLISH_TOKEN ACTIONS_ID_TOKEN_REQUEST_URL ACTIONS_ID_TOKEN_REQUEST_TOKEN GITHUB_RUN_ID GITHUB_REPOSITORY GITHUB_SERVER_URL FLEET_HUB_URL CCQUOTA_HUB_URL
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t GIT_CONFIG_GLOBAL=/dev/null

REPO="$WORK/repo"
git init -q -b master "$REPO"
commit() { echo "$1" >> "$REPO/f"; mkdir -p "$REPO/bin"; printf '#!/bin/sh\necho %s\n' "$1" > "$REPO/bin/x"; chmod +x "$REPO/bin/x"
  git -C "$REPO" add -A; git -C "$REPO" commit -qm "$1"; git -C "$REPO" rev-parse HEAD; }
A=$(commit one); B=$(commit two); C=$(commit three)

# the fake hub: GET …/stable → $WORK/stable (404 when absent); GET /oidc → a token
# for the audience asked; POST …/publish → each part saved under $WORK/post/<n>/,
# the Authorization header beside them; answers $WORK/code (default 200).
cat > "$WORK/hub.py" <<'PY'
import email.parser, email.policy, http.server, json, os, sys, time, urllib.parse
W = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def answer(self, code, body):
        b = body.encode()
        self.send_response(code); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_GET(self):
        u = urllib.parse.urlparse(self.path)
        if u.path == "/v1/fleet/release/stable":
            p = os.path.join(W, "stable")
            if os.path.exists(p):
                return self.answer(200, '{\n  "schema": 1,\n  "sha": "%s",\n  "files": [{"sha256": "%s"}]\n}\n' % (open(p).read().strip(), "f" * 64))
            return self.answer(404, "404 page not found\n")
        if u.path == "/v1/fleet/release/key":
            who = open(os.path.join(W, "signer")).read().strip() if os.path.exists(os.path.join(W, "signer")) else "hub"
            self.send_response(200); self.send_header("X-Ccquota-Release-Signer", who)
            self.send_header("Content-Length", "0"); self.end_headers(); return
        if u.path == "/oidc":
            q = urllib.parse.parse_qs(u.query)
            if self.headers.get("Authorization") != "bearer RUNTIME-REQ":
                return self.answer(403, "no")
            counter = os.path.join(W, 'oidc-requests')
            count = int(open(counter).read()) + 1 if os.path.exists(counter) else 1
            open(counter, 'w').write(str(count))
            mode = open(os.path.join(W, 'oidc-mode')).read().strip() if os.path.exists(os.path.join(W, 'oidc-mode')) else ''
            if mode == 'transport-once' and count == 1:
                self.close_connection = True
                return
            if mode in ('401', '403', '503') or mode in ('429-once', '503-once') and count == 1:
                return self.answer(int(mode.split('-')[0]), 'RUNTIME-REQ OIDC.DO.NOT.LEAK')
            if mode == 'redirect':
                self.send_response(302); self.send_header('Location', '/oidc?redirected=1')
                self.send_header('Content-Length', '0'); self.end_headers(); return
            if mode == 'drip':
                # Continually making progress defeats a per-read socket timeout.
                self.send_response(200); self.send_header('Content-Length', '65536'); self.end_headers()
                try:
                    for _ in range(65536):
                        self.wfile.write(b' '); self.wfile.flush(); time.sleep(.1)
                except (BrokenPipeError, ConnectionResetError):
                    pass
                return
            if mode == 'malformed':
                return self.answer(200, '{broken RUNTIME-REQ OIDC.DO.NOT.LEAK')
            if mode == 'missing':
                return self.answer(200, '{"message":"RUNTIME-REQ OIDC.DO.NOT.LEAK"}')
            if mode == 'newline':
                return self.answer(200, json.dumps({'value': 'OIDC.unsafe\nHEADER.TOKEN'}))
            if mode == 'pretty':
                return self.answer(200, '{"value"\n :\n "OIDC.pretty.TOKEN"}')
            return self.answer(200, '{"count":1,"value":"OIDC.%s.TOKEN"}' % q.get("audience", [""])[0])
        self.answer(404, "")
    def do_POST(self):
        n = len(os.listdir(os.path.join(W, "post")))
        d = os.path.join(W, "post", str(n)); os.makedirs(d)
        open(os.path.join(d, "auth"), "w").write(self.headers.get("Authorization", ""))
        body = self.rfile.read(int(self.headers["Content-Length"]))
        msg = email.parser.BytesParser(policy=email.policy.default).parsebytes(
            b"Content-Type: " + self.headers["Content-Type"].encode() + b"\r\n\r\n" + body)
        for part in msg.iter_parts():
            name = part.get_param("name", header="content-disposition")
            if name == "dist":   # one part per binary: kept under its filename
                name = "dist-" + os.path.basename(part.get_filename() or "?")
            open(os.path.join(d, name), "wb").write(part.get_payload(decode=True) or b"")
        if os.path.exists(os.path.join(d, "sig")) and os.path.exists(os.path.join(W, "sig409")):
            os.remove(os.path.join(W, "sig409"))
            return self.answer(409, '{"error":"the staged build expired"}')
        code = int(open(os.path.join(W, "code")).read()) if os.path.exists(os.path.join(W, "code")) else 200
        if os.path.exists(os.path.join(d, "signer")) and os.path.exists(os.path.join(W, "unsigned")):
            import base64
            return self.answer(202, '{"status":"unsigned","manifest":"%s"}' % base64.b64encode(open(os.path.join(W, "unsigned"), "rb").read()).decode())
        self.answer(code, '{"status":"published"}' if code == 200 else '{"error":"this hub\'s stable is %s"}' % ("9" * 40))
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
open(os.path.join(W, "port"), "w").write(str(s.server_address[1]))
s.serve_forever()
PY
mkdir -p "$WORK/post"
python3 -W ignore "$WORK/hub.py" "$WORK" & HUBPID=$!
for _ in $(seq 1 50); do [ -s "$WORK/port" ] && break; sleep 0.1; done
HUB="http://127.0.0.1:$(cat "$WORK/port")"
# the hub numbers the posts 0, 1, 2 …
posts() { local n=0 d; for d in "$WORK"/post/*/; do [ -d "$d" ] && n=$((n + 1)); done; echo "$n"; }
part() { cat "$WORK/post/$(($(posts) - 1))/$1" 2>/dev/null; }

# a curl shim that keeps every argv, so a credential on it is caught
mkdir -p "$WORK/shim"
REALCURL=$(command -v curl)
cat > "$WORK/shim/curl" <<SH
#!/bin/sh
printf '%s\n' "\$*" >> "$WORK/argv"
exec "$REALCURL" "\$@"
SH
chmod +x "$WORK/shim/curl"
run() { OUT=$(PATH="$WORK/shim:$PATH" "$@" 2>&1); RC=$?; }

# --- A. first publish -----------------------------------------------------------
run env FLEET_PUBLISH_TOKEN=s3cret-publish GITHUB_RUN_ID=77 GITHUB_REPOSITORY=o/r "$PUB" "$A" --hub "$HUB" --dir "$REPO"
eq "A: exit 0" 0 "$RC"; has "A: says published" "$OUT" "published:"
eq "A: one POST" 1 "$(posts)"
eq "A: sha" "$A" "$(part sha)"; eq "A: prev empty" "" "$(part prev)"
has "A: run URL" "$(part run)" "/o/r/actions/runs/77"
eq "A: commits = cat-file of the sha" "$(printf '%s\n' "$A" | git -C "$REPO" cat-file --batch | cksum)" "$(part commits | cksum)"
eq "A: tree = git archive" "$(git -C "$REPO" archive --format=tar "$A" | cksum)" "$(part tree | gunzip | cksum)"

# --- B. the next one, two commits on --------------------------------------------
echo "$A" > "$WORK/stable"
run env FLEET_PUBLISH_TOKEN=s3cret-publish "$PUB" "$C" --hub "$HUB" --dir "$REPO"
eq "B: exit 0" 0 "$RC"; eq "B: prev = the hub's stable" "$A" "$(part prev)"
eq "B: the chain, newest first" "$C $B" "$(part commits | awk '/ commit [0-9]+$/ { printf "%s%s", s, $1; s=" " }')"
eq "B: tree = git archive of C" "$(git -C "$REPO" archive --format=tar "$C" | cksum)" "$(part tree | gunzip | cksum)"

# --- C. identity -------------------------------------------------------------------
eq "C: the bearer sent" "Bearer s3cret-publish" "$(part auth)"
hasnt "C: the token never on curl's argv" "$(cat "$WORK/argv")" "s3cret-publish"
: > "$WORK/argv"
run env ACTIONS_ID_TOKEN_REQUEST_URL="$HUB/oidc?api-version=2.0" ACTIONS_ID_TOKEN_REQUEST_TOKEN=RUNTIME-REQ "$PUB" "$C" --hub "$HUB" --dir "$REPO"
eq "C: OIDC publish exit 0" 0 "$RC"
eq "C: the run's OIDC token, our audience" "Bearer OIDC.ccquota-fleet-release.TOKEN" "$(part auth)"
hasnt "C: the runtime's request token never on argv" "$(cat "$WORK/argv")" "RUNTIME-REQ"
hasnt "C: the OIDC token never on argv" "$(cat "$WORK/argv")" "OIDC."
before=$(posts)
run "$PUB" "$C" --hub "$HUB" --dir "$REPO"
eq "C: no identity → exit 2" 2 "$RC"; has "C: says so" "$OUT" "no identity"; eq "C: nothing POSTed" "$before" "$(posts)"

# --- C2. runtime errors are not permission evidence; bounded authenticated retry
for mode in 503-once 429-once transport-once pretty 401 403 503 malformed missing newline redirect; do
  printf '%s\n' "$mode" > "$WORK/oidc-mode"
  rm -f "$WORK/oidc-requests"
  before=$(posts)
  run env ACTIONS_ID_TOKEN_REQUEST_URL="$HUB/oidc?api-version=2.0" ACTIONS_ID_TOKEN_REQUEST_TOKEN=RUNTIME-REQ \
    FLEET_PUBLISH_TOKEN=DO-NOT-FALLBACK "$PUB" "$C" --hub "$HUB" --dir "$REPO"
  case "$mode" in
    503-once|429-once|transport-once|pretty)
      eq "C2 $mode: publishes" 0 "$RC"
      eq "C2 $mode: exactly one publish" "$((before + 1))" "$(posts)"
      if [ "$mode" = pretty ]; then expected=1; else expected=2; fi
      eq "C2 $mode: bounded request count" "$expected" "$(cat "$WORK/oidc-requests")"
      ;;
    *)
      eq "C2 $mode: refuses" 2 "$RC"
      eq "C2 $mode: no fallback or publish" "$before" "$(posts)"
      if [ "$mode" = 503 ]; then expected=3; else expected=1; fi
      eq "C2 $mode: exact retry bound" "$expected" "$(cat "$WORK/oidc-requests")"
      case "$mode" in 401|403|503) has "C2 $mode: diagnostic HTTP code" "$OUT" "HTTP $mode" ;; esac
      ;;
  esac
  hasnt "C2 $mode: runtime token hidden" "$OUT" RUNTIME-REQ
  hasnt "C2 $mode: response body hidden" "$OUT" OIDC.DO.NOT.LEAK
  hasnt "C2 $mode: fallback hidden" "$OUT" DO-NOT-FALLBACK
done
rm -f "$WORK/oidc-mode" "$WORK/oidc-requests"
hasnt 'C2: runtime credential never on argv' "$(cat "$WORK/argv")" RUNTIME-REQ
hasnt 'C2: identity never on argv' "$(cat "$WORK/argv")" OIDC.
before=$(posts)
run env ACTIONS_ID_TOKEN_REQUEST_URL=INVALID-RUNTIME-URL-SECRET ACTIONS_ID_TOKEN_REQUEST_TOKEN=RUNTIME-REQ \
  "$PUB" "$C" --hub "$HUB" --dir "$REPO"
eq 'C2 bad runtime URL: refuses' 2 "$RC"
eq 'C2 bad runtime URL: no publish' "$before" "$(posts)"
hasnt 'C2 bad runtime URL: URL is not diagnostic output' "$OUT" INVALID-RUNTIME-URL-SECRET
printf 'drip\n' > "$WORK/oidc-mode"; rm -f "$WORK/oidc-requests"
before=$(posts); started=$SECONDS
run env ACTIONS_ID_TOKEN_REQUEST_URL="$HUB/oidc" ACTIONS_ID_TOKEN_REQUEST_TOKEN=RUNTIME-REQ \
  "$PUB" "$C" --hub "$HUB" --dir "$REPO"
elapsed=$((SECONDS - started))
eq 'C2 drip: total-budget refusal' 2 "$RC"
eq 'C2 drip: never publishes' "$before" "$(posts)"
eq 'C2 drip: no fresh request after budget' 1 "$(cat "$WORK/oidc-requests")"
has 'C2 drip: clear total-budget diagnostic' "$OUT" '30s total budget'
if [ "$elapsed" -ge 28 ] && [ "$elapsed" -le 40 ]; then ok; else bad "C2 drip: bounded 30s budget took ${elapsed}s"; fi
rm -f "$WORK/oidc-mode" "$WORK/oidc-requests"

# --- D. answers ------------------------------------------------------------------------
echo 409 > "$WORK/code"
run env FLEET_PUBLISH_TOKEN=x "$PUB" "$C" --hub "$HUB" --dir "$REPO"
eq "D: 409 → exit 1" 1 "$RC"; has "D: the hub's words" "$OUT" "answered 409"
rm -f "$WORK/code"; echo "$C" > "$WORK/stable"
run env FLEET_PUBLISH_TOKEN=x "$PUB" "$C" --hub "$HUB" --dir "$REPO"
eq "D: already stable → exit 0" 0 "$RC"; eq "D: an empty chain" "" "$(part commits)"; eq "D: prev = sha" "$C" "$(part prev)"
before=$(posts)
run env FLEET_PUBLISH_TOKEN=x "$PUB" "$C" --hub "$HUB" --dir "$REPO" --dry-run
eq "D: dry-run exit 0" 0 "$RC"; eq "D: dry-run POSTs nothing" "$before" "$(posts)"

# --- E. the train's ledger -----------------------------------------------------------------
rm -f "$WORK/stable"
run env FLEET_PUBLISH_TOKEN=x "$PUB" "$C" --hub "$HUB" --dir "$REPO"
eq "E: no --train, no train part" "" "$(part train)"
printf '{"run_id":"77","merges":[]}' > "$WORK/train.json"
run env FLEET_PUBLISH_TOKEN=x "$PUB" "$C" --hub "$HUB" --dir "$REPO" --train "$WORK/train.json"
eq "E: exit 0" 0 "$RC"; eq "E: the ledger rides as part train" '{"run_id":"77","merges":[]}' "$(part train)"
before=$(posts)
run env FLEET_PUBLISH_TOKEN=x "$PUB" "$C" --hub "$HUB" --dir "$REPO" --train "$WORK/nope.json"
eq "E: a missing ledger → exit 2" 2 "$RC"; eq "E: nothing POSTed" "$before" "$(posts)"

# --- F. the train signs -------------------------------------------------------------------
SIGN="$BIN/fleet-release-sign.py"
python3 "$SIGN" keygen "$WORK/train.key" > /dev/null
KEY=$(cat "$WORK/train.key"); KID=$(python3 "$SIGN" pub "$WORK/train.key" | python3 -c 'import base64,hashlib,sys; print(hashlib.sha256(base64.b64decode(sys.stdin.read().split()[1])).hexdigest()[:16])')
# what a keyless hub builds for C over A: the commit's files, byte for byte
mkman() { git -C "$REPO" ls-tree -r --name-only "$C" | python3 -c '
import hashlib, json, subprocess, sys
repo, sha, key, edit = sys.argv[1:5]
files = []
for p in sys.stdin.read().split():
    b = subprocess.run(["git", "-C", repo, "show", "%s:%s" % (sha, p)], stdout=subprocess.PIPE, check=True).stdout
    if edit == "1" and p == "f":
        b += b"evil\n"
    files.append({"path": p, "sha256": hashlib.sha256(b).hexdigest(), "size": len(b),
                  "mode": 0o755 if p.startswith("bin/") or b.startswith(b"#!") else 0o644})
sys.stdout.write(json.dumps({"schema": 1, "repo": "o/r", "sha": sha, "key": key, "prev": sys.argv[5], "seq": 2,
                             "files": files, "artifacts": [], "tree": {}}, indent=2) + "\n")
' "$REPO" "$C" "$KID" "$1" "$A" > "$WORK/unsigned"; }
mkman 0; echo "$A" > "$WORK/stable"; : > "$WORK/argv"
before=$(posts)
run env FLEET_PUBLISH_TOKEN=x FLEET_RELEASE_SIGN_KEY="$KEY" "$PUB" "$C" --hub "$HUB" --dir "$REPO"
eq "F: exit 0" 0 "$RC"; has "F: says the train signed" "$OUT" "signed by the train"
eq "F: two POSTs" "$((before + 2))" "$(posts)"
eq "F: the signer is the key's public half" "$(python3 "$SIGN" pub "$WORK/train.key")" "$(cat "$WORK/post/$before/signer")"
eq "F: the second carries the sha" "$C" "$(part sha)"
python3 "$BIN/fleet-release-verify.py" <(python3 "$SIGN" pub "$WORK/train.key") "$WORK/unsigned" "$(part sig)" > /dev/null 2>&1
eq "F: the Ed25519 signature verifies" 0 "$?"
python3 -c 'import base64,sys; b=base64.b64encode(base64.b64decode(sys.argv[1])).decode(); print("-----BEGIN SSH SIGNATURE-----"); [print(b[i:i+70]) for i in range(0,len(b),70)]; print("-----END SSH SIGNATURE-----")' "$(part sshsig)" > "$WORK/m.sshsig"
python3 -c 'import base64,sys; r=base64.b64decode(open(sys.argv[1]).read().split()[1]); s=lambda b: len(b).to_bytes(4,"big")+b; print("t namespaces=\"claude-fleet-release\" ssh-ed25519 "+base64.b64encode(s(b"ssh-ed25519")+s(r)).decode())' <(python3 "$SIGN" pub "$WORK/train.key") > "$WORK/allowed"
ssh-keygen -Y verify -f "$WORK/allowed" -I t -n claude-fleet-release -s "$WORK/m.sshsig" < "$WORK/unsigned" > /dev/null 2>&1
eq "F: the SSHSIG verifies with ssh-keygen" 0 "$?"
hasnt "F: the key never on curl's argv" "$(cat "$WORK/argv")" "$KEY"
mkman 1; before=$(posts)
run env FLEET_PUBLISH_TOKEN=x FLEET_RELEASE_SIGN_KEY="$KEY" "$PUB" "$C" --hub "$HUB" --dir "$REPO"
eq "F: a manifest not the commit's → exit 1" 1 "$RC"; has "F: says why" "$OUT" "f: not the commit's bytes"
eq "F: nothing signed, one POST" "$((before + 1))" "$(posts)"
rm -f "$WORK/unsigned"; echo 428 > "$WORK/code"
run env FLEET_PUBLISH_TOKEN=x "$PUB" "$C" --hub "$HUB" --dir "$REPO"
eq "F: 428 → exit 1" 1 "$RC"; has "F: says the run has no key" "$OUT" "no FLEET_RELEASE_SIGN_KEY"
rm -f "$WORK/code"

# --- G. one release line (issue #4671) ------------------------------------------------------
before=$(posts)
run env FLEET_PUBLISH_TOKEN=x FLEET_RELEASE_SIGN_KEY="$KEY" "$PUB" "$B" --hub "$HUB" --dir "$REPO" --ref stable-macos
eq "G: --ref is an unknown option" 2 "$RC"; eq "G: no POST" "$before" "$(posts)"

# --- H. the stage, then the commit (issue #3867) --------------------------------------------
mkman 0; echo "$A" > "$WORK/stable"; ST="$WORK/stage"
before=$(posts)
run env FLEET_PUBLISH_TOKEN=x "$PUB" "$C" --hub "$HUB" --dir "$REPO" --stage "$ST"
eq "H: no key → exit 4" 4 "$RC"; has "H: says nothing staged" "$OUT" "nothing staged"
run env FLEET_PUBLISH_TOKEN=x FLEET_RELEASE_SIGN_KEY="$KEY" "$PUB" "$C" --hub "$HUB" --dir "$REPO" --stage "$ST"
eq "H: a hub that signs itself → exit 4" 4 "$RC"; has "H: says it signs its own" "$OUT" "signs its own releases"
eq "H: nothing POSTed to either" "$before" "$(posts)"
run env FLEET_PUBLISH_TOKEN=x FLEET_RELEASE_SIGN_KEY="$KEY" "$PUB" "$C" --hub "$HUB" --dir "$REPO" --stage "$ST" --train "$WORK/train.json"
eq "H: --stage --train → exit 2" 2 "$RC"
echo train > "$WORK/signer"
run env FLEET_PUBLISH_TOKEN=x FLEET_RELEASE_SIGN_KEY="$KEY" "$PUB" "$C" --hub "$HUB" --dir "$REPO" --stage "$ST"
eq "H: staged → exit 0" 0 "$RC"; has "H: says staged" "$OUT" "staged: ${C:0:7}"
eq "H: one POST" "$((before + 1))" "$(posts)"
eq "H: the stage carries the signer" "$(python3 "$SIGN" pub "$WORK/train.key")" "$(part signer)"
eq "H: … and no ledger" "" "$(part train)"
eq "H: the stage keeps sha + prev" "$C $A" "$(cat "$ST/sha") $(cat "$ST/prev")"
has "H: … and the 202" "$(cat "$ST/answer.json")" '"unsigned"'
before=$(posts)
printf '503-once\n' > "$WORK/oidc-mode"; rm -f "$WORK/oidc-requests"
run env ACTIONS_ID_TOKEN_REQUEST_URL="$HUB/oidc" ACTIONS_ID_TOKEN_REQUEST_TOKEN=RUNTIME-REQ FLEET_RELEASE_SIGN_KEY="$KEY" \
  "$PUB" "$C" --hub "$HUB" --dir "$REPO" --commit "$ST" --train "$WORK/train.json"
eq "H: commit → exit 0" 0 "$RC"; has "H: says staged, signed" "$OUT" "staged, signed by the train"
eq "H: staged commit retries temporary OIDC GET once" 2 "$(cat "$WORK/oidc-requests")"
rm -f "$WORK/oidc-mode" "$WORK/oidc-requests"
eq "H: one POST" "$((before + 1))" "$(posts)"
eq "H: no tree" "" "$(part tree)"
eq "H: the ledger rides the signature" '{"run_id":"77","merges":[]}' "$(part train)"
python3 "$BIN/fleet-release-verify.py" <(python3 "$SIGN" pub "$WORK/train.key") "$WORK/unsigned" "$(part sig)" > /dev/null 2>&1
eq "H: the signature verifies" 0 "$?"
touch "$WORK/sig409"; before=$(posts)
run env FLEET_PUBLISH_TOKEN=x FLEET_RELEASE_SIGN_KEY="$KEY" "$PUB" "$C" --hub "$HUB" --dir "$REPO" --commit "$ST" --train "$WORK/train.json"
eq "H: a stage gone → exit 0" 0 "$RC"; has "H: says publishing whole" "$OUT" "the stage is gone"
eq "H: … sig, whole, sig: three POSTs" "$((before + 3))" "$(posts)"
eq "H: the whole publish sent the tree" "$(git -C "$REPO" archive --format=tar "$C" | cksum)" "$(gunzip < "$WORK/post/$((before + 1))/tree" | cksum)"
before=$(posts)
run env FLEET_PUBLISH_TOKEN=x FLEET_RELEASE_SIGN_KEY="$KEY" "$PUB" "$C" --hub "$HUB" --dir "$REPO" --commit "$WORK/no-stage"
eq "H: no stage → exit 0" 0 "$RC"; has "H: says no stage" "$OUT" "no stage of ${C:0:7}"
eq "H: the whole publish: two POSTs" "$((before + 2))" "$(posts)"
rm -f "$WORK/signer" "$WORK/unsigned"

# --- I. the train's own ccquota (--dist) --------------------------------------------------
mkdir -p "$REPO/tokenledger/agent"; printf 'package agent\n' > "$REPO/tokenledger/agent/a.go"
git -C "$REPO" add -A; git -C "$REPO" commit -qm node; D=$(git -C "$REPO" rev-parse HEAD)
SRC=$(python3 "$BIN/fleet-src-digest.py" "$REPO" "$D")
DIST="$WORK/dist"; mkdir -p "$DIST" "$WORK/nodist"
for n in ccquota-darwin-arm64 ccquota-linux-amd64; do printf 'ELF %s src %s\n' "$n" "$SRC" > "$DIST/$n"; done
printf 'x\n' > "$DIST/SHA256SUMS"; printf '%s\n' "$SRC" > "$DIST/src"
echo "$C" > "$WORK/stable"; before=$(posts)
run env FLEET_PUBLISH_TOKEN=x "$PUB" "$D" --hub "$HUB" --dir "$REPO" --dist "$DIST"
eq "I: exit 0" 0 "$RC"; has "I: says the train's ccquota rides" "$OUT" "the train's ccquota: 2 binaries"
eq "I: one POST" "$((before + 1))" "$(posts)"
eq "I: darwin-arm64 byte for byte" "$(cksum < "$DIST/ccquota-darwin-arm64")" "$(part dist-ccquota-darwin-arm64 | cksum)"
eq "I: linux-amd64 byte for byte" "$(cksum < "$DIST/ccquota-linux-amd64")" "$(part dist-ccquota-linux-amd64 | cksum)"
distparts() { local f; for f in "$WORK/post/$(($(posts) - 1))"/dist-*; do [ -e "$f" ] && printf '%s\n' "${f##*/}"; done; }
eq "I: nothing else from the dir" "dist-ccquota-darwin-arm64 dist-ccquota-linux-amd64" "$(distparts | sort | tr '\n' ' ' | sed 's/ $//')"
run env FLEET_PUBLISH_TOKEN=x "$PUB" "$D" --hub "$HUB" --dir "$REPO"
eq "I: no --dist sends no dist part" "" "$(distparts)"
before=$(posts)
run env FLEET_PUBLISH_TOKEN=x "$PUB" "$D" --hub "$HUB" --dir "$REPO" --dist "$WORK/nodist"
eq "I: a dir with no ccquota → exit 2" 2 "$RC"; eq "I: … nothing POSTed" "$before" "$(posts)"
# the keyless hub's 202 for D: the manifest's ccquota-* (and ccquota_src) checked against the build
mkmanD() {   # <ccquota_src> <extra artifact name or -> <tamper 0|1>
  git -C "$REPO" ls-tree -r --name-only "$D" | python3 -c '
import hashlib, json, os, subprocess, sys
repo, sha, key, prev, src, extra, tamper, dist = sys.argv[1:9]
files = []
for p in sys.stdin.read().split():
    b = subprocess.run(["git", "-C", repo, "show", "%s:%s" % (sha, p)], stdout=subprocess.PIPE, check=True).stdout
    files.append({"path": p, "sha256": hashlib.sha256(b).hexdigest(), "size": len(b),
                  "mode": 0o755 if p.startswith("bin/") or b.startswith(b"#!") else 0o644})
arts = []
for n in ("ccquota-darwin-arm64", "ccquota-linux-amd64"):
    b = open(os.path.join(dist, n), "rb").read()
    if tamper == "1" and n.endswith("amd64"):
        b += b"image"
    arts.append({"name": n, "sha256": hashlib.sha256(b).hexdigest(), "size": len(b)})
if extra != "-":
    arts.append({"name": extra, "sha256": "0" * 64, "size": 1})
arts.append({"name": "claude-code-2.1.0-darwin-arm64", "sha256": "1" * 64, "size": 2})
sys.stdout.write(json.dumps({"schema": 1, "repo": "o/r", "sha": sha, "key": key, "prev": prev, "seq": 3, "ccquota_src": src,
                             "files": files, "artifacts": arts, "tree": {}}, indent=2) + "\n")
' "$REPO" "$D" "$KID" "$C" "$1" "$2" "$3" "$DIST" > "$WORK/unsigned"; }
echo train > "$WORK/signer"
mkmanD "$SRC" - 0
run env FLEET_PUBLISH_TOKEN=x FLEET_RELEASE_SIGN_KEY="$KEY" "$PUB" "$D" --hub "$HUB" --dir "$REPO" --dist "$DIST"
eq "I: the train's build in the manifest → signed (exit 0)" 0 "$RC"; has "I: says so" "$OUT" "signed by the train"
mkmanD "$SRC" - 1
run env FLEET_PUBLISH_TOKEN=x FLEET_RELEASE_SIGN_KEY="$KEY" "$PUB" "$D" --hub "$HUB" --dir "$REPO" --dist "$DIST"
eq "I: another ccquota in the manifest → exit 1" 1 "$RC"; has "I: names it" "$OUT" "ccquota-linux-amd64: not the train's build"
mkmanD "$SRC" ccquota-linux-arm64 0
run env FLEET_PUBLISH_TOKEN=x FLEET_RELEASE_SIGN_KEY="$KEY" "$PUB" "$D" --hub "$HUB" --dir "$REPO" --dist "$DIST"
eq "I: an image binary mixed in → exit 1" 1 "$RC"; has "I: names it" "$OUT" "ccquota-linux-arm64: in the release, not the train's build"
mkmanD "$(printf '%064d' 0)" - 0
run env FLEET_PUBLISH_TOKEN=x FLEET_RELEASE_SIGN_KEY="$KEY" "$PUB" "$D" --hub "$HUB" --dir "$REPO" --dist "$DIST"
eq "I: ccquota_src not the commit's → exit 1" 1 "$RC"; has "I: says so" "$OUT" "the commit's node source is ${SRC:0:12}"
rm -f "$WORK/signer" "$WORK/unsigned"

printf 'fleet-release-publish-selftest: %d checks, %d failed\n' "$N" "$BAD"
[ "$BAD" -eq 0 ]
