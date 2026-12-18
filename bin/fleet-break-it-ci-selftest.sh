#!/bin/bash
# fleet-break-it-ci-selftest.sh — the docs/dev/BREAK-IT.md rows of the machine's test
# runner (issue #3144, EPIC #3139 C5 · 共同约定 6). Each drill builds the sandbox
# machine of bin/fleet-ci-runner-selftest.py (`drill <name>`: a fake GitHub API on
# 127.0.0.1, a fake runner archive, a fake test login) and runs bin/fleet-ci-runner.py
# for real. Runner and timing helpers are bin/fleet-break-it-cred-selftest.sh's
# (BREAK_CRED_LIB=1); bin/fleet-break-it-selftest.sh's lockstep lint reads the drill
# names here too.
#
#   ci-runner-hogs      the machine is busy (fleet-loadgen.sh 2 120): no runner is
#                       minted, the doctor's check says paused
#   ci-runner-pr-code   a pull_request job aimed at the fleet-ci label reaches the
#                       runner: none of its steps runs
#   train-own-runners-gone   both Macs paused / offline, the hub away or no token:
#                       the train's board picks macos-latest, 2 shards (#3145)
#   train-own-mac-one-shard  one of our Macs free (or fewer than the full suite
#                       needs at 35 minutes a shard): the pick is GitHub's Macs,
#                       never the whole suite in one shard on ours (#4672)
#   train-own-runner-silent  our runner said idle but never took the shard: the
#                       train's watcher reds + cancels it at the deadline (#3145)
#   train-ack-down      FLEET_TRAIN_RUNNER=fleet-ack but no fleet-ack runner online,
#                       no token or no answer: the Linux half runs on ubuntu-24.04,
#                       saying 深圳不可用; the variable empty asks nothing (#3864)
#   selftest-part-id-mismatch  a test that runs 1/N of itself by default declares
#                       no `# selftest-parts: N`: the runner refuses (exit 2) instead
#                       of running one slice as the whole test (T525)
#   nightly-refused-by-runner  the nightly's shards sent to the train's pool, whose
#                       job gate refused every one: it runs on ubuntu-24.04, and a
#                       shard that never ran is said 拒收, not a red test (T517)
#   train-mirror-herd   a 14-wide train's shards all fetch the cluster git mirror at
#                       once: blobless, one bounded fetch then GitHub, never 12 × 60 s
#   train-ack-reclaimed a spot node reclaimed mid-shard: the lost shard is not red,
#                       fail-fast waits for its rescue; a test's red still cancels (#3864)
#   train-shard-timeout  stable far behind, a near-full selection: the train sizes
#                       its shards by the forecast and reruns a shard cut short
#                       with no test red once — never one with a FAIL line (#3241)
#   train-shards-over-slots  the train in the Shenzhen pool cut more shards than it
#                       has free slots (or fewer than it needs): the plan sizes by the
#                       pool's slots, ≤ 44, a test over 75 s alone (#3865)
#   train-red-holds-lane    one Linux shard red while macOS runs on: the train's
#                       fail-fast cancels the run at once (#3143)
#   train-superseded-red    a failed publish / move run on the commit: the next train
#                       moves stable anyway, no hand --ignore-check, the old auto roads
#                       gone; stable moved past TRAIN_SHA mid-run: the train's release
#                       ends green saying superseded, not red on the 409 (#3143)
#   train-red-stalls        a train red only on a flake: master's head sat unreleased
#                       until the next merge; now `next` re-sends it (≤ 2 a sha), a
#                       real red waits with a notice, release-hold blocks the move (#4913)
#   release-bad-spreads     a version whose doctor FAILs (or that 5xxs the hub) reached
#                       every machine and stayed: now the canary (fleet.release_canary)
#                       gets it first and a refusal holds the rest; release-watch.yml
#                       rolls the WHOLE version back within 15 minutes, with a notice (#4915)
#   train-hub-backwards     the hub was deployed by hand past TRAIN_SHA: the train's
#                       hub plan skips the deploy (superseded), never rolls it back (#3319);
#                       HUB_DEPLOY_PAUSED set while a train waited in the lane: the gate
#                       reads an open hub-deploy-paused issue live, unreadable ⇒ red (#4621);
#                       a machine's target older than what it runs: refused (#4671)
#   train-prebuild-wrong-sha  the hub image built beside the tests is pushed over
#                       before the deploy (another sha's build, a hand push): the
#                       deploy phase refuses it — digest and revision (#3867)
#   train-aws-ssm-fails  FLEET_HUB_TARGET=aws-k3s and the box's release breaks: the
#                       SSM command fails / never ends / finds two boxes or none, or
#                       bootstrap.sh apply fails on the box — fleet-hub-aws-deploy.sh
#                       goes red with the box's output, the box is put back (PNWW)
#   train-node-image-stale  the node image is reused when its key is stable's (#4818):
#                       a change to the updater, the node source, the recipe or the
#                       pins changes the key; the rest of the release does not
#   train-registry-unreachable  the registry across the Pacific does not answer: a
#                       look that got no answer is not "the tag is new" (no blind
#                       rebuild + push), a copy that hangs is a failed try that is
#                       retried, and no answer at all is red — never a skip
#   train-image-holds-lane  the node image chain / the hub ACR copy held the train's
#                       one lane (or its hub + release): release-images.yml, its own lane
#   train-hub-slow      the node image's hub serves 50 KB/s (or is down): every download
#                       is bounded, says its rate, falls back to the next hub, and all
#                       of them slow is red within the bound — never the 45-minute hang
#   train-stage-node-changed  the release staged on the hub a deploy replaces: only
#                       when the node source is TRAIN_SHA's (node=same, #4818)
#   node-only-change-skips-hub  a train that changed only the node's Go (agent/) rebuilt
#                       and redeployed the hub for its dist: now the train builds the
#                       ccquota itself and hub plan compares the hub's OWN source
#                       (--hub digest) when the hub takes uploads; the doctor's
#                       hub-image row reads such a hub SAMESRC, not behind
#   train-all-proven-skips  every test proven on its PR: no Linux shard is started,
#                       and only a plan of 0 tests reads that skip as green (#4818)
#   train-call-permissions  a caller job grants less than a job of the workflow it
#                       calls asks (even one its `if:` skips): GitHub refuses the
#                       whole train at parse time (startup_failure, #3908);
#                       fleet-workflow-perms.py reds it — release-train.yml,
#                       hub-deploy.yml, selftests-shards.yml and every caller
#   oss-internal-name-committed  a PR adds a line holding a private address: the
#                       oss-scan gate (the REAL rule table) reds it; `# oss-ok:` greens
#                       it; .github/workflows/oss-scan.yml runs it on every PR (#3572)
#   go-install-replace  tokenledger/agent/go.mod replaces its shared module with ../shared
#                       (#4811), and `go install …/cmd/ccquota@<v>` refuses any module
#                       with a replace: a bin/ script still spelling it reds
#                       tokenledger-modules-selftest.sh (run in a sandbox repo, for real)
#   node-command-hub-only  the node's own build (agent/cmd/ccquota, #4812) lacks a
#                       command bin/ runs, or CI stops testing agent/: the modules
#                       selftest reds both (sandbox repo, for real)
#   hub-test-names-node  the hub is its own module (hub/, #4814) and names no node
#                       package, not even in a test: a hub test that imports agent/
#                       reds the modules selftest; moved to e2e/ it is green
#   module-split-digest  the release's ccquota-* come from the node's module (agent/,
#                       #4813) while the source digest still hashes all of tokenledger/:
#                       a hub-only change would hold stable (or a hub-only digest stop
#                       the hub redeploy) — the Dockerfile, fleet-src-digest.py (node ·
#                       --image) and the stable gate
#   release-ccquota-from-train  a release's ccquota-* could only be the hub image's
#                       dist, so a node-only change waited for a hub redeploy; now the
#                       train uploads its own build and the hub checks each binary's
#                       stamp against the commit's node source (422 ccquota:), never
#                       mixing in the image's (go test, hub/api)
#   module-skip-wrong   the PR gate's Go map forgets a block (shared ⇒ hub only): a
#                       shared change skips the node's and the 联调 tests and 「CI 结论」
#                       reads green — bin/ci-plan-selftest.sh B reds on the broken plan
#                       and is green on ours (#4815)
#   go-shard-drops-test the Go tests' cost-dealt shards (#4817) lose a test (the
#                       heaviest one goes to no shard): bin/go-test-shard-selftest.sh
#                       A reds on the broken dealer and is green on ours
#   go-shard-parts-short the plan counts N dealt parts (api-K, store-K) off the cost
#                       table but hands tokenledger.yml one fewer: part N's tests run
#                       nowhere — bin/ci-plan-selftest.sh G reds on the broken plan
#                       and is green on ours
#   ci-ack-pr-fork      the PR gate's heavy checks on fleet-ack (#4821): the job gate
#                       takes a pull request only from THIS repo's branch, of a
#                       workflow in CI_GATE_PR_WORKFLOWS — a fork's, a bot's, another
#                       workflow's or one with no event file never runs a step
#   pr-ack-down         FLEET_PR_RUNNER=fleet-ack but the cluster's last word is old,
#                       missing or «down», or the PR is a fork's: its checks run on
#                       ubuntu-24.04, never queued for a day on fleet-ack (#4821)
#   pr-ack-stacked-base a stacked PR (base another branch) sent to fleet-ack, whose
#                       job gate takes only a PR into master: every heavy job refused
#                       before a step; pr-pick now reads --base, not master ⇒ GitHub
#   pr-ack-status-starved the cluster's last word left by a 10-minute schedule that
#                       GitHub fired twice a day: every PR read it stale and ran on
#                       GitHub with FLEET_PR_RUNNER set; now each CI request and each
#                       train's pick leave it too, in the format pr-pick reads
#   pr-ack-blobless-checkout a blobless GitHub checkout on fleet-ack: `git checkout`
#                       fetches the files from GitHub again, unretried, and dies on
#                       «promisor remote»; the filter now applies on GitHub's runners only
#   pr-ack-github-fetch half of all GitHub fetches from Shenzhen fail: a PR job on a
#                       runner of ours takes master AND the commit under test (the
#                       PR's merge commit, which the mirror sweeps every ~15 s) from
#                       the cluster mirror, asked again every 5 s for up to 5 min;
#                       only then GitHub, retried with backoff
#   pr-ack-status-readonly-cache the CI-request probe ran on workflow_run, whose
#                       cache token is read-only: its word was never saved; now it
#                       dispatches the probe on master
#   ack-scaled-to-zero  fleet-ack scaled to 0 (minRunners 0, idle): 0 registered
#                       runners read as «down» and every PR / train ran on GitHub;
#                       now the scale set's listener online ⇒ fleet-ack, the set or
#                       its listener gone ⇒ GitHub, and the why is wrapped once
# shellcheck disable=SC2034  # CAP / SECS / WHY / WHAT are read by the sourced runner
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=fleet-break-it-cred-selftest.sh
BREAK_CRED_LIB=1 . "$BIN/fleet-break-it-cred-selftest.sh"
trap cleanup EXIT
PY="$BIN/fleet-ci-runner-selftest.py"

drill_ci_runner_hogs() {
  CAP=150
  local t0 out rc
  t0=$(now)
  out=$(bash "$BIN/fleet-loadgen.sh" 2 120 -- python3 -W ignore "$PY" drill hogs 90 2>&1); rc=$?
  if [ "$rc" = 3 ] && ! printf '%s' "$out" | grep -q '^FAIL'; then
    # the load generator refused: the box is already above 1 load/core — that is the load
    out=$(python3 -W ignore "$PY" drill hogs-already 2>&1); rc=$?
    WHAT="（机器本已忙，负载器拒绝加压，用现成负载）"
  fi
  SECS=$(since "$t0")
  [ "$rc" = 0 ] || { WHY="${out##*FAIL }"; return 1; }
  WHAT="机器忙（fleet-loadgen.sh 2 120）：测试机不铸下一趟，体检说 $(printf '%s' "$out" | sed -n 's/^SAID //p')${WHAT:-}"
}

drill_ci_runner_pr_code() {
  CAP=60
  local t0 out
  t0=$(now)
  out=$(python3 -W ignore "$PY" drill pr-code 2>&1) || { WHY="${out##*FAIL }"; return 1; }
  SECS=$(since "$t0")
  WHAT="一个 pull_request 任务落到 fleet-ci 标签的测试机上：任务开始钩子拒绝，任务的步骤一步都没跑"
}

# The release train's pick (issue #3145, EPIC #3139 C6): our Macs when the hub says
# one is there, GitHub's otherwise — the train runs either way.
drill_train_own_runners_gone() {
  CAP=30
  local t0 d out wf
  [ -x "$BIN/fleet-train-macos.sh" ] || { WHY="no bin/fleet-train-macos.sh"; return 1; }
  wf="$BIN/../.github/workflows/mac-follow.yml"
  grep -q 'fleet-train-macos.sh pick' "$wf" && grep -q 'runs_on: ${{ needs.board.outputs.macos_runs_on }}' "$wf" \
    || { WHY="mac-follow.yml does not take the macOS runner from board's pick"; return 1; }
  d=$(mktemp -d "${TMPDIR:-/tmp}/train-pick.XXXXXX"); t0=$(now)
  printf '%s' '{"runners":[{"machine":"mac-c","online":true,"runner":{"state":"idle"}},{"machine":"mac-d","online":true,"runner":{"state":"busy"}}]}' > "$d/up.json"
  printf '%s' '{"runners":[{"machine":"mac-c","online":true,"runner":{"state":"paused","why":"load"}},{"machine":"mac-d","online":false,"runner":{"state":"idle"}}]}' > "$d/down.json"
  pick() { GITHUB_OUTPUT="$d/out" bash "$BIN/fleet-train-macos.sh" pick "$@" 2>/dev/null; }
  out=$(pick --runners-file "$d/up.json")
  case "$out" in *'macos_runs_on=["self-hosted","macOS","fleet-ci"]'*'macos_shards=[1, 2]'*) ;;
    *) WHY="two runners up, the pick was not fleet-ci × 2: $out"; rm -rf "$d"; return 1 ;; esac
  for c in down nohub notoken; do
    case "$c" in
      down)    out=$(pick --runners-file "$d/down.json") ;;
      nohub)   out=$(FLEET_HUB_CI_TOKEN=x pick --hub http://127.0.0.1:1) ;;
      notoken) out=$(FLEET_HUB_CI_TOKEN='' pick --hub http://127.0.0.1:1) ;;
    esac
    case "$out" in *'macos_runs_on=["macos-latest"]'*'macos_shards=[1, 2]'*'macos_where=github'*) ;;
      *) WHY="($c) the train did not fall back to macos-latest × 2: $out"; rm -rf "$d"; return 1 ;; esac
  done
  grep -q '^macos_runs_on=' "$d/out" || { WHY="the pick wrote nothing to GITHUB_OUTPUT"; rm -rf "$d"; return 1; }
  SECS=$(since "$t0"); rm -rf "$d"
  WHAT="两台测试机 paused / 离线、入口不通、没令牌：列车选 macos-latest 2 片照发；两台在：fleet-ci 2 片"
}

# One of our Macs free used to be one shard of the WHOLE suite on it: run
# 39094216976 cut at 3606 s, exit 124 — mac-a runs ×6.6 the fleet-ci table
# (issue #4672). The pick wants --need runners (default 2) or it goes to GitHub's.
drill_train_own_mac_one_shard() {
  CAP=30
  local t0 d out wf
  wf="$BIN/../.github/workflows/mac-follow.yml"
  grep -q 'fleet-train-macos.sh pick --need' "$wf" && grep -q -- '--scale "$FLEET_CI_SCALE"' "$wf" \
    || { WHY="mac-follow.yml does not size our Macs' need off the forecast"; return 1; }
  d=$(mktemp -d "${TMPDIR:-/tmp}/train-one.XXXXXX"); t0=$(now)
  printf '%s' '{"runners":[{"machine":"mac-a","online":true,"runner":{"state":"idle"}},{"machine":"mac-b","online":true,"runner":{"state":"paused"}}]}' > "$d/one.json"
  printf '%s' '{"runners":[{"machine":"mac-c","online":true,"runner":{"state":"idle"}},{"machine":"mac-d","online":true,"runner":{"state":"busy"}}]}' > "$d/two.json"
  pick() { bash "$BIN/fleet-train-macos.sh" pick "$@" 2>/dev/null; }
  out=$(pick --runners-file "$d/one.json")
  case "$out" in *'macos_runs_on=["macos-latest"]'*'macos_shards=[1, 2]'*'macos_where=github'*'1 of ours'*) ;;
    *) WHY="one Mac of ours free, the pick was not GitHub's: $out"; rm -rf "$d"; return 1 ;; esac
  out=$(pick --runners-file "$d/two.json" --need 8)
  case "$out" in *'macos_where=github'*'need 8'*) ;;
    *) WHY="two Macs of ours but the suite needs 8, the pick was not GitHub's: $out"; rm -rf "$d"; return 1 ;; esac
  out=$(pick --runners-file "$d/two.json" --need 2)
  case "$out" in *'macos_runs_on=["self-hosted","macOS","fleet-ci"]'*'macos_shards=[1, 2]'*) ;;
    *) WHY="two Macs of ours, need 2: not fleet-ci × 2: $out"; rm -rf "$d"; return 1 ;; esac
  out=$(pick --runners-file "$d/one.json" --need 1)
  case "$out" in *'macos_shards=[1]'*'macos_where=fleet-ci'*) ;;
    *) WHY="a small selection (need 1) on one Mac of ours was not fleet-ci × 1: $out"; rm -rf "$d"; return 1 ;; esac
  SECS=$(since "$t0"); rm -rf "$d"
  WHAT="自家 Mac 只有 1 台空闲（或少于全量按每片 35 分钟要的台数）：选 GitHub 的 Mac，不再把整套塞进自家 1 片跑到 exit 124；够数才用自家"
}

drill_train_own_runner_silent() {
  CAP=30
  local t0 d out rc
  d=$(mktemp -d "${TMPDIR:-/tmp}/train-watch.XXXXXX"); t0=$(now)
  # a fake gh: the jobs list from $d/jobs.json, `run cancel` recorded
  cat > "$d/gh" <<'G'
#!/bin/bash
case "$1" in
  api) cat "$FAKE_DIR/jobs.json" ;;
  run) [ "$2" = cancel ] && echo "$3" >> "$FAKE_DIR/cancelled" ;;
esac
G
  chmod +x "$d/gh"
  printf '%s' '{"jobs":[{"name":"macOS / shard 1","status":"queued","created_at":"2026-10-11T01:00:00Z"},{"name":"macOS / shard 2","status":"queued","created_at":"2026-10-11T01:00:00Z"},{"name":"Linux / shard 1","status":"completed","created_at":"2026-10-11T01:00:00Z","started_at":"2026-10-11T01:00:05Z"}]}' > "$d/jobs.json"
  out=$(FAKE_DIR=$d FLEET_TRAIN_GH="$d/gh" GITHUB_STEP_SUMMARY="$d/sum" \
    bash "$BIN/fleet-train-macos.sh" watch --repo o/r --run 77 --where fleet-ci --deadline 2 --every 1 2>&1); rc=$?
  [ "$rc" = 1 ] || { WHY="a shard left queued on fleet-ci past the deadline: watch exit $rc, want 1: $out"; rm -rf "$d"; return 1; }
  grep -q '自家测试机没接' "$d/sum" 2>/dev/null || { WHY="the summary does not say 自家测试机没接: $(cat "$d/sum" 2>/dev/null)"; rm -rf "$d"; return 1; }
  [ "$(cat "$d/cancelled" 2>/dev/null)" = 77 ] || { WHY="the run was not cancelled"; rm -rf "$d"; return 1; }
  # on GitHub's machines the same queue is only reported
  rm -f "$d/cancelled" "$d/sum"
  out=$(FAKE_DIR=$d FLEET_TRAIN_GH="$d/gh" GITHUB_STEP_SUMMARY="$d/sum" \
    bash "$BIN/fleet-train-macos.sh" watch --repo o/r --run 77 --where github --deadline 1 --every 1 2>&1); rc=$?
  [ "$rc" = 0 ] && [ ! -f "$d/cancelled" ] || { WHY="GitHub's queue was judged (exit $rc, cancel $(cat "$d/cancelled" 2>/dev/null))"; rm -rf "$d"; return 1; }
  # started: each shard's runner and queue time on the summary
  rm -f "$d/sum"
  printf '%s' '{"jobs":[{"name":"macOS / shard 1","status":"in_progress","created_at":"2026-10-11T01:00:00Z","started_at":"2026-10-11T01:01:30Z","runner_name":"fleet-ci-mac-c-1"},{"name":"macOS / shard 2","status":"completed","conclusion":"success","created_at":"2026-10-11T01:00:00Z","started_at":"2026-10-11T01:00:20Z","runner_name":"fleet-ci-mac-d-1"}]}' > "$d/jobs.json"
  out=$(FAKE_DIR=$d FLEET_TRAIN_GH="$d/gh" GITHUB_STEP_SUMMARY="$d/sum" \
    bash "$BIN/fleet-train-macos.sh" watch --repo o/r --run 77 --where fleet-ci --deadline 5 --every 1 2>&1); rc=$?
  [ "$rc" = 0 ] && grep -q 'fleet-ci-mac-c-1 | 1m30s' "$d/sum" && grep -q 'fleet-ci-mac-d-1 | 0m20s' "$d/sum" \
    || { WHY="started shards: exit $rc, summary $(cat "$d/sum" 2>/dev/null)"; rm -rf "$d"; return 1; }
  SECS=$(since "$t0"); rm -rf "$d"
  WHAT="自家测试机报 idle 却不接：到点这趟红、摘要写「自家测试机没接」、整趟取消；接了就记每片的机器和排队时间"
}

# The release train's Linux half in the Shenzhen cluster (issue #3864, EPIC #3863
# C1): fleet-ack when asked and up, ubuntu-24.04 otherwise — the train runs either way.
drill_train_ack_down() {
  CAP=30
  local t0 d out wf
  [ -x "$BIN/fleet-train-runner.sh" ] || { WHY="no bin/fleet-train-runner.sh"; return 1; }
  wf="$BIN/../.github/workflows/release-train.yml"
  grep -q "runs_on: \${{ needs.linux-pick.outputs.linux_runs_on || 'ubuntu-24.04' }}" "$wf" \
    || { WHY="release-train.yml's Linux half does not fall back to ubuntu-24.04 without a pick"; return 1; }
  sed -n '/^  linux-pick:/,/^  linux:/p' "$wf" | grep -q "vars.FLEET_TRAIN_RUNNER != ''" \
    || { WHY="linux-pick runs with FLEET_TRAIN_RUNNER empty"; return 1; }
  # a job after `train` reads train's verdict, never the implicit success(): train
  # runs under always() beside jobs skipped on most trains (run 38375663311 went
  # green and its hub plan / release were skipped)
  out=$(awk 'function judge() { if (cond != "" && nd ~ /[[ ,]train[],]/ && cond !~ /always\(\)|cancelled\(\)/) print job; cond = "" }
             /^  [a-z-]+:$/ { judge(); job = $1; nd = "" } /^    needs:/ { nd = $0 }
             /^    if:/ { cond = $0; inif = 1; next } inif && /^      / { cond = cond $0; next } { inif = 0 }
             END { judge() }' "$wf")
  [ -z "$out" ] || { WHY="jobs after train with an implicit success(): $out"; return 1; }
  d=$(mktemp -d "${TMPDIR:-/tmp}/train-ack.XXXXXX"); t0=$(now)
  printf '%s' '{"runners":[{"name":"fleet-ack-cpvr9-runner-lflzh","status":"online","busy":true,"labels":[]},{"name":"mac","status":"online","labels":[{"name":"fleet-ci"}]}]}' > "$d/up.json"
  printf '%s' '{"runners":[{"name":"fleet-ack-cpvr9-runner-lflzh","status":"offline","labels":[]},{"name":"fleet-acker-1","status":"online","labels":[{"name":"other"}]},{"name":"mac","status":"online","labels":[{"name":"fleet-ci"}]}]}' > "$d/down.json"
  printf '%s' '{"total_count":0,"runners":[]}' > "$d/zero.json"
  pick() { GITHUB_OUTPUT="$d/out" FLEET_TRAIN_GIT_MIRROR=git://mirror/claude-fleet.git bash "$BIN/fleet-train-runner.sh" pick "$@" 2>/dev/null; }
  out=$(FLEET_TRAIN_RUNNER='' pick --runners-file "$d/up.json")
  case "$out" in *'linux_runs_on=ubuntu-24.04'*'linux_where=github'*'linux_mirror='|*'linux_mirror='$'\n'*) ;;
    *) WHY="the variable empty, the pick was not ubuntu-24.04: $out"; rm -rf "$d"; return 1 ;; esac
  out=$(FLEET_TRAIN_RUNNER=fleet-ack pick --runners-file "$d/up.json")
  case "$out" in *'linux_runs_on=["fleet-ack"]'*'linux_where=fleet-ack'*'linux_mirror=git://mirror/claude-fleet.git'*) ;;
    *) WHY="a fleet-ack runner online, the pick was not fleet-ack + the mirror: $out"; rm -rf "$d"; return 1 ;; esac
  for c in down zero notoken; do
    case "$c" in
      down)    out=$(FLEET_TRAIN_RUNNER=fleet-ack pick --runners-file "$d/down.json") ;;
      zero)    out=$(FLEET_TRAIN_RUNNER=fleet-ack pick --runners-file "$d/zero.json") ;;
      notoken) out=$(FLEET_TRAIN_RUNNER=fleet-ack FLEET_TRAIN_RUNNER_TOKEN='' pick --repo o/r) ;;
    esac
    case "$out" in *'linux_runs_on=ubuntu-24.04'*'linux_where=github'*'深圳不可用，退回 GitHub'*) ;;
      *) WHY="($c) the train did not fall back to ubuntu-24.04 saying 深圳不可用: $out"; rm -rf "$d"; return 1 ;; esac
    case "$out" in *'linux_mirror=git'*) WHY="($c) a GitHub runner was handed the cluster mirror"; rm -rf "$d"; return 1 ;; esac
  done
  grep -q '^linux_runs_on=' "$d/out" || { WHY="the pick wrote nothing to GITHUB_OUTPUT"; rm -rf "$d"; return 1; }
  SECS=$(since "$t0"); rm -rf "$d"
  WHAT="fleet-ack 缩到 0 / 离线 / 没令牌：Linux 退回 ubuntu-24.04、摘要写深圳不可用；有在线的才排 fleet-ack + 集群镜像；变量空什么都不问"
}

drill_train_ack_reclaimed() {
  CAP=30
  local t0 d out rc wf
  wf="$BIN/../.github/workflows/release-train.yml"
  # the job's own lines only, read to the end: a `grep -q` leaving a 35 KB sed
  # mid-write is SIGPIPE, red under pipefail on a Mac's small pipe (#4152)
  awk '/^  linux-rescue:/{f=1;next} f&&/^  [A-Za-z0-9_-]+:/{f=0} f' "$wf" \
    | grep -F 'of: ${{ needs.linux-rescue-plan.outputs.total }}' >/dev/null \
    || { WHY="release-train.yml has no Linux rescue keeping K/N"; return 1; }
  grep -q -- '--lost-ok "$LOST_OK"' "$wf" || { WHY="fail-fast is not told a lost Linux runner is no red"; return 1; }
  grep -q -- '--ignore-check "Linux / shard $k"' "$wf" || { WHY="the move does not pass over a rescued shard"; return 1; }
  d=$(mktemp -d "${TMPDIR:-/tmp}/train-reclaim.XXXXXX"); t0=$(now)
  # a fake gh: jobs from $d/jobs.tsv, annotations by job id, `run cancel` recorded
  cat > "$d/gh" <<'G'
#!/bin/bash
case "$*" in
  *check-runs/12/annotations*) echo 'The self-hosted runner: fleet-ack-8x2kq-runner-p4 lost communication with the server. Verify the machine is running and has a healthy network connection.' ;;
  *check-runs/*/annotations*)  echo 'Process completed with exit code 1.' ;;
  run\ cancel*) echo "$3" >> "$FAKE_DIR/cancelled" ;;
  *'[.id,'*jobs*|*jobs*'[.id,'*) awk -F'\t' 'NF >= 4 { print $4 "\t" $2 "\t" $3 }' "$FAKE_DIR/jobs.tsv" ;;   # lost's columns
  *jobs*) cat "$FAKE_DIR/jobs.tsv" ;;
esac
G
  chmod +x "$d/gh"
  ff() { FAKE_DIR=$d FLEET_TRAIN_GH="$d/gh" GITHUB_STEP_SUMMARY="$d/sum" \
           bash "$BIN/fleet-train-failfast.sh" --repo o/r --run 77 --every 1 --deadline "$1" --lost-ok Linux 2>&1; }
  # shard 2's node was reclaimed: not red — the rescue is awaited, nothing cancelled
  printf 'completed\tsuccess\tboard\t1\ncompleted\tsuccess\tprecheck\t2\ncompleted\tsuccess\tLinux / shard 1\t11\ncompleted\tfailure\tLinux / shard 2\t12\ncompleted\tsuccess\tmacOS / shard 1\t21\n' > "$d/jobs.tsv"
  out=$(ff 2); rc=$?
  [ "$rc" = 0 ] && [ ! -f "$d/cancelled" ] && case "$out" in *'no verdict'*) true ;; *) false ;; esac \
    || { WHY="a shard whose runner went away was judged (exit $rc, cancel $(cat "$d/cancelled" 2>/dev/null)): $out"; rm -rf "$d"; return 1; }
  # its rescue green: the train is green
  printf 'completed\tsuccess\tLinux rescue / shard 2\t31\n' >> "$d/jobs.tsv"
  out=$(ff 30); rc=$?
  [ "$rc" = 0 ] && [ ! -f "$d/cancelled" ] && case "$out" in *'finished green'*) true ;; *) false ;; esac \
    || { WHY="lost + rescued green: exit $rc, cancel $(cat "$d/cancelled" 2>/dev/null): $out"; rm -rf "$d"; return 1; }
  # `lost` names exactly the lost shard, and covers
  out=$(FAKE_DIR=$d FLEET_TRAIN_GH="$d/gh" bash "$BIN/fleet-train-runner.sh" lost --repo o/r --run 77 2>/dev/null)
  case "$out" in *'lost=[2]'*'red=[]'*'total=2'*'covers=true'*) ;;
    *) WHY="lost did not name shard 2 of 2 as covered: $out"; rm -rf "$d"; return 1 ;; esac
  # a test's red on another shard: cancelled as ever, and the rescue does not cover it
  printf 'completed\tsuccess\tboard\t1\ncompleted\tfailure\tLinux / shard 2\t12\ncompleted\tfailure\tLinux / shard 3\t13\nin_progress\t\tmacOS / shard 1\t21\n' > "$d/jobs.tsv"
  out=$(ff 30); rc=$?
  [ "$rc" = 1 ] && [ "$(cat "$d/cancelled" 2>/dev/null)" = 77 ] && grep -q '红灯即停：Linux / shard 3' "$d/sum" \
    || { WHY="a test red beside a lost runner: exit $rc, cancel $(cat "$d/cancelled" 2>/dev/null): $out"; rm -rf "$d"; return 1; }
  out=$(FAKE_DIR=$d FLEET_TRAIN_GH="$d/gh" bash "$BIN/fleet-train-runner.sh" lost --repo o/r --run 77 2>/dev/null)
  case "$out" in *'lost=[2]'*'red=[3]'*'covers=false'*) ;;
    *) WHY="a test red was counted as a lost runner: $out"; rm -rf "$d"; return 1 ;; esac
  # without --lost-ok (the variable empty) a lost runner is red as before
  rm -f "$d/cancelled"
  printf 'completed\tsuccess\tboard\t1\ncompleted\tfailure\tLinux / shard 2\t12\n' > "$d/jobs.tsv"
  out=$(FAKE_DIR=$d FLEET_TRAIN_GH="$d/gh" GITHUB_STEP_SUMMARY="$d/sum" \
    bash "$BIN/fleet-train-failfast.sh" --repo o/r --run 77 --every 1 --deadline 5 2>&1); rc=$?
  [ "$rc" = 1 ] || { WHY="without --lost-ok a lost shard was not red: exit $rc: $out"; rm -rf "$d"; return 1; }
  SECS=$(since "$t0"); rm -rf "$d"
  WHAT="抢占回收一台：丢 runner 的那片不算红、等它在 ubuntu-24.04 上按原 K/N 补跑，补跑绿列车照发；旁边有真红照旧取消；变量空一切照旧"
}

# The release train's forecast and its cut-short rerun (issue #3241, EPIC #3139 C9).
drill_train_shard_timeout() {
  CAP=60
  local t0 d out rc wf sh
  [ -x "$BIN/fleet-train-plan.sh" ] && [ -x "$BIN/fleet-shard-run.sh" ] \
    || { WHY="no bin/fleet-train-plan.sh / bin/fleet-shard-run.sh"; return 1; }
  wf="$BIN/../.github/workflows/release-train.yml"; sh="$BIN/../.github/workflows/selftests-shards.yml"
  grep -q 'fleet-train-plan.sh --base' "$wf" && grep -q 'shards: ${{ needs.plan.outputs.linux_shards }}' "$wf" \
    && grep -q 'budget_secs: ${{ needs.plan.outputs.linux_budget_secs }}' "$wf" \
    || { WHY="release-train.yml's Linux half does not take its width / budget from the plan"; return 1; }
  grep -q 'fleet-shard-run.sh --budget "$SHARD_BUDGET_SECS"' "$sh" && grep -q "inputs.step_minutes != ''" "$sh" \
    || { WHY="selftests-shards.yml does not run a budgeted shard under fleet-shard-run.sh"; return 1; }
  # a full-suite dispatch onto our own runners (a JSON list) gets the planner's floor
  # (18 / 28 = two 480 s attempts + 2 minutes), not ubuntu's 8: on fleet-ack 16 of 18
  # shards were cut off at 8 with the pool growing from 0
  local st="$BIN/../.github/workflows/selftests.yml"
  grep -qF "step_minutes: \${{ inputs.step_minutes || (github.event_name == 'workflow_dispatch' && startsWith(inputs.runs_on, '[') && '18') || '' }}" "$st" \
    && grep -qF "job_minutes: \${{ inputs.job_minutes || (github.event_name == 'workflow_dispatch' && startsWith(inputs.runs_on, '[') && '28') || '' }}" "$st" \
    && [ "$(awk '/^  workflow_dispatch:/{f=1;next} f && /^  [a-z]/{f=0} f && /^      (step|job)_minutes:$/' "$st" | wc -l)" -eq 2 ] \
    || { WHY="selftests.yml: a dispatch onto our own runners does not get the 18 / 28 floor (or cannot name its bounds)"; return 1; }
  d=$(mktemp -d "${TMPDIR:-/tmp}/train-shard.XXXXXX"); t0=$(now)
  # 1) the real runner prices a selection
  out=$(cd "$BIN/.." && FLEET_HEAVY=0 bash bin/run-selftests.sh --plan --shard 1/3 portability conf-surface 2>/dev/null | tail -1)
  case "$out" in 'plan tests=2 total='*' shards=3 heaviest='*) ;;
    *) WHY="run-selftests.sh --plan did not price two tests: $out"; rm -rf "$d"; return 1 ;; esac
  # 2) a near-full selection (the ubuntu table's 4600 s): wider than 12, a bound past 8 minutes
  cat > "$d/rs" <<'R'
#!/bin/bash
n=1; while [ $# -gt 0 ]; do [ "$1" = --shard ] && n=${2#1/}; shift; done
echo "select: * ← full suite"; echo "plan tests=470 total=4600 shards=$n heaviest=$(( 4600 / n + 120 ))"
R
  chmod +x "$d/rs"
  out=$(FLEET_TRAIN_PLAN_CMD="$d/rs" GITHUB_OUTPUT="$d/out" bash "$BIN/fleet-train-plan.sh" --base x --prefix linux 2>&1)
  case "$out" in *'linux_shards=[1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13]'*'linux_budget_secs=710'*'linux_step_minutes=26'*) ;;
    *) WHY="a 4600 s selection was not planned as 13 shards × 710 s (step 26): $out"; rm -rf "$d"; return 1 ;; esac
  grep -q '^linux_job_minutes=36$' "$d/out" || { WHY="the plan wrote no job bound to GITHUB_OUTPUT"; rm -rf "$d"; return 1; }
  # a small selection keeps the PR's floor; a forecast that cannot be made falls back
  printf '#!/bin/bash\necho "plan tests=6 total=30 shards=1 heaviest=10"\n' > "$d/rs"
  out=$(FLEET_TRAIN_PLAN_CMD="$d/rs" bash "$BIN/fleet-train-plan.sh" --base x --prefix p 2>&1)
  case "$out" in *'p_shards=[1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12]'*'p_budget_secs=480'*) ;;
    *) WHY="a small selection did not keep 12 × 480 s: $out"; rm -rf "$d"; return 1 ;; esac
  printf '#!/bin/bash\nexit 3\n' > "$d/rs"
  out=$(FLEET_TRAIN_PLAN_CMD="$d/rs" bash "$BIN/fleet-train-plan.sh" --base x --prefix p 2>&1); rc=$?
  [ "$rc" = 0 ] && case "$out" in *'p_budget_secs=480'*) true ;; *) false ;; esac \
    || { WHY="an unpriceable selection stopped the train (exit $rc): $out"; rm -rf "$d"; return 1; }
  # 3) cut short, no test red ⇒ the same shard once more, green
  cat > "$d/shard" <<'S'
#!/bin/bash
echo "run-selftests: shard 9/12 — predicted ~300s"; echo "=== zsh-local-selftest.sh ==="; echo "PASS  zsh-local-selftest.sh"
echo "=== multirepo-e2e-selftest.sh ==="
[ -f "$FAKE_DIR/once" ] || { touch "$FAKE_DIR/once"; sleep 30; }
echo "PASS  multirepo-e2e-selftest.sh"
S
  chmod +x "$d/shard"
  out=$(cd "$d" && FAKE_DIR=$d GITHUB_STEP_SUMMARY="$d/sum" bash "$BIN/fleet-shard-run.sh" --budget 1 --log s.log -- ./shard 2>&1); rc=$?
  [ "$rc" = 0 ] && [ -f "$d/s.log.cut-1" ] && grep -q 'rerunning the same shard once' "$d/sum" \
    && grep -q 'attempt 2 — predicted ~300s' "$d/sum" \
    || { WHY="a shard cut short with no test red: exit $rc, not rerun green: $out"; rm -rf "$d"; return 1; }
  # …and with --resume-opt (issue #4914) the rerun is told what already passed: only
  # a test whose own block ended in PASS (a drill's inner PASS line is not one)
  cat > "$d/run-selftests.sh" <<'S'
#!/bin/bash
printf '%s\n' "$*" >> "$FAKE_DIR/argv"
echo "run-selftests: shard 9/12 — predicted ~300s"
echo "=== zsh-local-selftest.sh ==="; echo "PASS  zsh-local-selftest.sh 1s"
echo "=== fleet-break-it-ci-selftest.sh ==="; echo "PASS  inner-drill 1s"
[ -f "$FAKE_DIR/twice" ] || { touch "$FAKE_DIR/twice"; sleep 30; }
echo "PASS  fleet-break-it-ci-selftest.sh 1s"
S
  chmod +x "$d/run-selftests.sh"
  out=$(cd "$d" && FAKE_DIR=$d GITHUB_STEP_SUMMARY="$d/sum2" bash "$BIN/fleet-shard-run.sh" --budget 1 --resume-opt --passed --log r.log -- ./run-selftests.sh --shard 9/12 2>&1); rc=$?
  [ "$rc" = 0 ] && [ "$(sed -n 2p "$d/argv")" = "--passed $(cd "$d" && pwd)/r.log.passed --shard 9/12" ] \
    && [ "$(cat "$d/r.log.passed")" = zsh-local-selftest.sh ] \
    && grep -q 'rerunning the rest of the shard once (1 test(s) already passed' "$d/sum2" \
    || { WHY="a cut shard's rerun was not handed what already passed: exit $rc, argv $(tr '\n' '|' < "$d/argv"), passed $(tr '\n' '|' < "$d/r.log.passed" 2>/dev/null): $out"; rm -rf "$d"; return 1; }
  # a FAIL line before the cut never reruns
  printf '#!/bin/bash\necho "FAIL  a-selftest.sh"; touch "$FAKE_DIR/ran.$$"; sleep 30\n' > "$d/shard"
  out=$(cd "$d" && FAKE_DIR=$d bash "$BIN/fleet-shard-run.sh" --budget 1 --log f.log -- ./shard 2>&1); rc=$?
  [ "$rc" = 124 ] && [ "$(ls "$d"/ran.* | wc -l | tr -d ' ')" = 1 ] \
    || { WHY="a cut shard with a FAIL line: exit $rc, ran $(ls "$d"/ran.* 2>/dev/null | wc -l) time(s): $out"; rm -rf "$d"; return 1; }
  # cut short on both attempts ⇒ red, and nothing of it left running
  printf '#!/bin/bash\nsleep 31\n' > "$d/shard"
  out=$(cd "$d" && bash "$BIN/fleet-shard-run.sh" --budget 1 --log h.log -- ./shard 2>&1); rc=$?
  [ "$rc" = 124 ] && printf '%s' "$out" | grep -q 'on every attempt (2)' \
    || { WHY="a shard cut short twice: exit $rc: $out"; rm -rf "$d"; return 1; }
  ! pgrep -f 'sleep 31' >/dev/null || { WHY="the cut shard's process group was left running"; rm -rf "$d"; return 1; }
  SECS=$(since "$t0"); rm -rf "$d"
  WHAT="stable 落后、近全量 4600 s：列车排 13 片、每次上限 710 s；截断且无红 ⇒ 同一片重跑一次变绿（只跑还没过的测试），有 FAIL 行不重跑，两次截断才红"
}

# The Shenzhen pool's width (issue #3865, EPIC #3863 C2): the train in the pool sizes
# its Linux half by the free runner slots — ceil(total / 75 s), ≤ the slots, ≤ 44 —
# not the PR's 12..20: a shard past the slots only queues for a second round, and 12
# shards on 14 slots leave the slowest at 6 minutes.
drill_train_shards_over_slots() {
  CAP=60
  local t0 d out wf sh n c
  [ -x "$BIN/fleet-train-plan.sh" ] && [ -x "$BIN/fleet-train-runner.sh" ] \
    || { WHY="no bin/fleet-train-plan.sh / bin/fleet-train-runner.sh"; return 1; }
  wf="$BIN/../.github/workflows/release-train.yml"; sh="$BIN/../.github/workflows/selftests-shards.yml"
  sed -n '/^  plan:/,/^  linux-pick:/p' "$wf" | grep -q 'needs: \[board, linux-pick\]' \
    && grep -q 'fleet-train-plan.sh --base "$STABLE" --prefix linux ${SLOTS:+--slots "$SLOTS"}' "$wf" \
    && [ "$(grep -c 'solo_secs: ${{ needs.plan.outputs.linux_solo_secs }}' "$wf")" = 2 ] \
    || { WHY="release-train.yml does not size the Linux half by the pick's slots (plan ← linux-pick, --slots, solo on linux + rescue)"; return 1; }
  grep -q 'set -- --solo "$SHARD_SOLO_SECS"' "$sh" \
    || { WHY="selftests-shards.yml does not pass --solo"; return 1; }
  d=$(mktemp -d "${TMPDIR:-/tmp}/train-slots.XXXXXX"); t0=$(now)
  # 1) the pick counts the slots: 14 a node, nodes = ceil(online / 14) ≥ 1, ≤ 44
  for c in 1:14 15:28 100:44; do
    n=${c%%:*}
    python3 -c 'import json,sys; n=int(sys.argv[1]); print(json.dumps({"runners":[{"name":"a%d"%i,"status":"online","busy":i>1,"labels":[{"name":"fleet-ack"}]} for i in range(n)]}))' "$n" > "$d/r.json"
    out=$(FLEET_TRAIN_RUNNER=fleet-ack bash "$BIN/fleet-train-runner.sh" pick --runners-file "$d/r.json" 2>/dev/null)
    case "$out" in *"linux_slots=${c#*:}"*) ;;
      *) WHY="$n online fleet-ack runners were not ${c#*:} slots: $out"; rm -rf "$d"; return 1 ;; esac
  done
  out=$(FLEET_TRAIN_RUNNER='' bash "$BIN/fleet-train-runner.sh" pick 2>/dev/null)
  case "$out" in *'linux_slots='|*'linux_slots='$'\n'*) ;;
    *) WHY="GitHub's runners were given slots: $out"; rm -rf "$d"; return 1 ;; esac
  # 2) the plan: N = clamp(ceil(total / 75), 1, slots ≤ 44); past 75 + 180 s a slot the pool's 44
  cat > "$d/rs" <<'R'
#!/bin/bash
n=1 solo=''; while [ $# -gt 0 ]; do case $1 in --shard) n=${2#1/} ;; --solo) solo=$2 ;; esac; shift; done
[ -n "$solo" ] || [ -z "$WANT_SOLO" ] || exit 9
echo "plan tests=$T total=$TOT shards=$n heaviest=$(( TOT / n ))"
R
  chmod +x "$d/rs"
  plan() { T=$1 TOT=$2 WANT_SOLO=${4:+1} FLEET_TRAIN_PLAN_CMD="$d/rs" bash "$BIN/fleet-train-plan.sh" --base x --prefix linux ${4:+--slots "$4"} 2>&1; }
  for c in '10 120 2 14' '60 900 12 14' '175 2100 14 14' '175 2100 28 42' '496 5830 28 28' '496 5830 44 14' '496 5830 44 60' '0 0 1 14'; do
    set -- $c
    out=$(plan "$1" "$2" x "$4")
    n=$(printf '%s\n' "$out" | sed -n 's/^linux_shards=\[\(.*\)\]$/\1/p' | tr ',' '\n' | grep -c .)
    [ "$n" = "$3" ] && printf '%s\n' "$out" | grep -q '^linux_solo_secs=75$' \
      && printf '%s\n' "$out" | grep -q "^linux_slots=$(( $4 > 44 ? 44 : $4 ))$" \
      || { WHY="$2 s on $4 slots was not $3 shards with --solo 75 (got $n): $(printf '%s' "$out" | tr '\n' ' ')"; rm -rf "$d"; return 1; }
  done
  out=$(plan 10 120 x 14)
  printf '%s\n' "$out" | grep -q '^linux_budget_secs=150$' && printf '%s\n' "$out" | grep -q '^linux_step_minutes=7$' \
    || { WHY="a small train in the pool did not get 150 s an attempt: $(printf '%s' "$out" | tr '\n' ' ')"; rm -rf "$d"; return 1; }
  # 3) GitHub's runners: no --slots, the PR's width and every line as before
  out=$(plan 10 120 x '')
  [ "$out" = "$(printf 'linux_shards=[1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12]\nlinux_tests=10\nlinux_predicted=120\nlinux_heaviest=10\nlinux_budget_secs=480\nlinux_step_minutes=18\nlinux_job_minutes=28')" ] \
    || { WHY="without --slots the plan changed: $(printf '%s' "$out" | tr '\n' ' ')"; rm -rf "$d"; return 1; }
  # 4) a forecast that cannot be made in the pool: every slot, the PR's 8 minutes
  printf '#!/bin/bash\nexit 3\n' > "$d/rs"
  out=$(FLEET_TRAIN_PLAN_CMD="$d/rs" bash "$BIN/fleet-train-plan.sh" --base x --prefix p --slots 28 2>&1)
  printf '%s\n' "$out" | grep -q '^p_budget_secs=480$' && [ "$(printf '%s\n' "$out" | sed -n 's/^p_shards=//p' | tr -cd , | wc -c | tr -d ' ')" = 27 ] \
    || { WHY="an unpriceable train in the pool was not 28 × 480 s: $(printf '%s' "$out" | tr '\n' ' ')"; rm -rf "$d"; return 1; }
  SECS=$(since "$t0"); rm -rf "$d"
  WHAT="深圳池里：片数 = ⌈合计÷75⌉、不超空机位（14/台、≤44），一机位压过 255 s 才开满 44 让池子扩；单测超 75 s 独占一片、每次上限 150 s；GitHub 上一字不变"
}

# A near-full selection on GitHub's 2 Macs is slow, not hung (issue #3412): runs
# 38155516543 / 38159508733 ran 505 tests on 2 macOS shards, ~90 minutes each, and
# were cancelled as "hung" while every test was still finishing. GitHub's Macs now
# take the plan's width (2..4, ≤ 40 minutes a shard), and a test that does hang is a
# TIMEOUT line by name that the train records as red.
drill_train_macos_slow_not_hung() {
  CAP=30
  local t0 d out wf sh
  wf="$BIN/../.github/workflows/mac-follow.yml"; sh="$BIN/../.github/workflows/selftests-shards.yml"
  grep -q -- '--prefix macos --min "$n" --max 4 --target 2400' "$wf" \
    && grep -q 'shards: ${{ needs.plan.outputs.macos_shards || needs.board.outputs.macos_shards }}' "$wf" \
    || { WHY="mac-follow.yml's GitHub Macs do not take their width from the plan"; return 1; }
  grep -q "grep -E '^(FAIL|TIMEOUT|QUARANTINE|FLAKY) ' selftests.log > train-result.txt" "$sh" \
    || { WHY="selftests-shards.yml does not record a TIMEOUT line for the train"; return 1; }
  d=$(mktemp -d "${TMPDIR:-/tmp}/train-macos.XXXXXX"); t0=$(now)
  cat > "$d/rs" <<'R'
#!/bin/bash
n=1; while [ $# -gt 0 ]; do [ "$1" = --shard ] && n=${2#1/}; shift; done
echo "select: * ← full suite"; echo "plan tests=505 total=${TOTAL:-4900} shards=$n heaviest=$(( ${TOTAL:-4900} / n + 120 ))"
R
  chmod +x "$d/rs"
  # the full suite (the ubuntu table's 4900 s, ×2.3): 4 shards, not 2
  out=$(FLEET_TRAIN_PLAN_CMD="$d/rs" bash "$BIN/fleet-train-plan.sh" --base x --prefix macos --min 2 --max 4 --target 2400 --scale 2.3 --floor 3000 2>&1)
  case "$out" in *'macos_shards=[1, 2, 3, 4]'*'macos_budget_secs=4641'*) ;;
    *) WHY="a full-suite selection on GitHub's Macs was not planned 4 wide: $out"; rm -rf "$d"; return 1 ;; esac
  # a small selection keeps board's 2
  out=$(TOTAL=300 FLEET_TRAIN_PLAN_CMD="$d/rs" bash "$BIN/fleet-train-plan.sh" --base x --prefix macos --min 2 --max 4 --target 2400 --scale 2.3 --floor 3000 2>&1)
  case "$out" in *'macos_shards=[1, 2]'*'macos_budget_secs=3000'*) ;;
    *) WHY="a small selection did not keep 2 × 3000 s: $out"; rm -rf "$d"; return 1 ;; esac
  # a hung test is a TIMEOUT line by name; the train's record counts it red
  printf 'PASS  a-selftest.sh  1s\nTIMEOUT hung-selftest.sh  600.0s (limit 600s)\n' > "$d/selftests.log"
  (cd "$d" && grep -E '^(FAIL|TIMEOUT|QUARANTINE|FLAKY) ' selftests.log > train-result.txt)
  mkdir -p "$d/res/train-result-macOS-1" && mv "$d/train-result.txt" "$d/res/train-result-macOS-1/"
  grep -q '^TIMEOUT hung-selftest.sh' "$d/res/train-result-macOS-1/train-result.txt" \
    && grep -q 'awk .$1 == "FAIL" || $1 == "TIMEOUT"' "$BIN/fleet-train-quarantine.sh" \
    || { WHY="a TIMEOUT line does not reach the train's record"; rm -rf "$d"; return 1; }
  SECS=$(since "$t0"); rm -rf "$d"
  WHAT="近全量 505 个测试在 GitHub 的 Mac 上：排 4 片（每片 ≤ 40 分钟），不是 2 片 × 90 分钟；小选择照旧 2 片；单条挂住的测试是带名字的 TIMEOUT 行，列车记成红"
}

# The release train gives its lane back the moment it cannot ship (issue #3143):
# run 38126091475 went red on a Linux shard and held the lane while macOS ran on.
drill_train_red_holds_lane() {
  CAP=30
  local t0 d out rc wf
  wf="$BIN/../.github/workflows/release-train.yml"
  grep -q 'bin/fleet-train-failfast.sh' "$wf" || { WHY="release-train.yml runs no fleet-train-failfast.sh"; return 1; }
  # after the cancel, C10's 隔离 still records the red shard (it runs if: always());
  # a quarantine drill (deliberately red) is never cut short
  sed -n '/^  record:/,/^  [a-z-]*:$/p' "$wf" | grep -q "if: always()" \
    || { WHY="the quarantine record job does not run after a cancel (if: always())"; return 1; }
  sed -n '/^  fail-fast:/,/^  gate:/p' "$wf" | grep -q "drill != 'true'" \
    || { WHY="fail-fast would cancel a quarantine drill"; return 1; }
  d=$(mktemp -d "${TMPDIR:-/tmp}/train-failfast.XXXXXX"); t0=$(now)
  cat > "$d/gh" <<'G'
#!/bin/bash
case "$1" in
  api) cat "$FAKE_DIR/jobs.tsv" ;;
  run) [ "$2" = cancel ] && echo "$3" >> "$FAKE_DIR/cancelled" ;;
esac
G
  chmod +x "$d/gh"
  ff() { FAKE_DIR=$d FLEET_TRAIN_GH="$d/gh" GITHUB_STEP_SUMMARY="$d/sum" \
           bash "$BIN/fleet-train-failfast.sh" --repo o/r --run 77 --every 1 --deadline "$1" 2>&1; }
  # a shard C9 cut short is rerunning in its step (job in progress): not judged
  printf 'completed\tsuccess\tboard\ncompleted\tsuccess\tprecheck\nin_progress\t\tLinux / shard 9\ncompleted\tsuccess\tmacOS / shard 1\n' > "$d/jobs.tsv"
  out=$(ff 2); rc=$?
  [ "$rc" = 0 ] && [ ! -f "$d/cancelled" ] || { WHY="a shard still rerunning was judged: exit $rc: $out"; rm -rf "$d"; return 1; }
  # Linux shard 3 red, the macOS shards still running: cancel now
  printf 'completed\tsuccess\tboard\ncompleted\tsuccess\tprecheck\ncompleted\tfailure\tLinux / shard 3\nin_progress\t\tLinux / shard 4\nin_progress\t\tmacOS / shard 1\nqueued\t\tmacOS / shard 2\n' > "$d/jobs.tsv"
  out=$(ff 30); rc=$?
  [ "$rc" = 1 ] || { WHY="a red Linux shard: failfast exit $rc, want 1: $out"; rm -rf "$d"; return 1; }
  [ "$(cat "$d/cancelled" 2>/dev/null)" = 77 ] || { WHY="the red train was not cancelled"; rm -rf "$d"; return 1; }
  grep -q '红灯即停：Linux / shard 3' "$d/sum" 2>/dev/null || { WHY="the summary does not name the red shard: $(cat "$d/sum" 2>/dev/null)"; rm -rf "$d"; return 1; }
  # all green: nothing cancelled; shards not listed yet (a called workflow not started): not green yet
  rm -f "$d/cancelled" "$d/sum"
  printf 'completed\tsuccess\tboard\ncompleted\tsuccess\tprecheck\n' > "$d/jobs.tsv"
  out=$(ff 2); rc=$?
  [ "$rc" = 0 ] && case "$out" in *'no verdict'*) true ;; *) false ;; esac \
    || { WHY="board + precheck green before any shard was listed was judged: exit $rc: $out"; rm -rf "$d"; return 1; }
  printf 'completed\tsuccess\tboard\ncompleted\tsuccess\tprecheck\ncompleted\tsuccess\tLinux / shard 1\ncompleted\tsuccess\tmacOS / shard 1\ncompleted\tcancelled\tmacOS 排队\n' > "$d/jobs.tsv"
  out=$(ff 30); rc=$?
  [ "$rc" = 0 ] && [ ! -f "$d/cancelled" ] || { WHY="an all-green train: exit $rc, cancel $(cat "$d/cancelled" 2>/dev/null): $out"; rm -rf "$d"; return 1; }
  SECS=$(since "$t0"); rm -rf "$d"
  WHAT="一片 Linux 红、macOS 还在跑：列车的「红灯即停」当场取消整趟，车道让给下一趟；全绿什么都不动"
}

# A release that is not red read as one (issue #3143). Two ways, one rig repo of
# three commits:
# · derived: a red derived run (a failed publish, a failed move, an old auto road) on
#   the commit blocked the next train's move — the move's CI gate passes over the
#   release workflows' own runs, and the old roads that left them are retired;
# · superseded: a late train is not a red one — run 38139898013 went red on the
#   hub's 409 because stable had been moved past its TRAIN_SHA by hand mid-run.
drill_train_superseded_red() {
  CAP=60
  local t0 d out rc wf wfs c1 c2 c3 s
  wf="$BIN/../.github/workflows/release-train.yml" wfs="$BIN/../.github/workflows"
  grep -q 'fleet-train-superseded.sh "$TRAIN_SHA"' "$wf" || { WHY="release-train.yml never asks fleet-train-superseded.sh"; return 1; }
  [ "$(grep -c 'fleet-train-superseded.sh' "$wf")" -ge 3 ] || { WHY="release-train.yml asks before publishing but not again on a 409 / a refused move"; return 1; }
  [ ! -e "$wfs/stable-auto.yml" ] || { WHY="stable-auto.yml still moves stable on its own"; return 1; }
  awk '/^on:/{o=1; next} o && /^[^ ]/{o=0} o' "$wfs/hub-deploy.yml" | grep -q '^[[:space:]]*push:' \
    && { WHY="hub-deploy.yml is still triggered by push"; return 1; }
  awk '/^on:/{o=1; next} o && /^[^ ]/{o=0} o' "$wfs/stable-publish.yml" | grep -v '^[[:space:]]*#' | grep -Eq '^  (push|workflow_run|schedule):' \
    && { WHY="stable-publish.yml is triggered by more than a dispatch"; return 1; }
  d=$(mktemp -d "${TMPDIR:-/tmp}/train-sup.XXXXXX"); mkdir -p "$d/shim" "$d/conf"
  ( export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
    export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
    git init -q --bare -b master "$d/origin.git" && git clone -q "$d/origin.git" "$d/seed" 2>/dev/null || exit 1
    for i in 1 2 3; do echo "$i" >> "$d/seed/f"; git -C "$d/seed" add -A && git -C "$d/seed" commit -qm "c$i" || exit 1
      git -C "$d/seed" rev-parse HEAD > "$d/c$i"; done
    git -C "$d/seed" push -q origin HEAD:master || exit 1
    git --git-dir="$d/origin.git" update-ref refs/tags/stable "$(cat "$d/c1")" && git clone -q "$d/origin.git" "$d/co" 2>/dev/null
  ) || { WHY="could not build the rig repo"; rm -rf "$d"; return 1; }
  c1=$(cat "$d/c1"); c2=$(cat "$d/c2"); c3=$(cat "$d/c3"); t0=$(now)
  # derived: on the commits a failed publish (suite 802) and a failed move (803) beside
  # the green tests (801); the train run 77's own jobs are all green.
  cat > "$d/shim/gh" <<SH
#!/bin/sh
case "\$*" in
  *'actions/runs?head_sha='*) printf '801 .github/workflows/selftests.yml\n802 .github/workflows/stable-publish.yml\n803 .github/workflows/stable-auto.yml\n' ;;
  *actions/runs/77/jobs*) printf 'completed success board\ncompleted success Linux / shard 1\ncompleted success macOS / shard 1\ncompleted success 红灯即停\nin_progress null release\n' ;;
  *check-runs*) printf '801 completed success shard 1\n802 completed failure publish stable\n803 completed failure move stable\n' ;;
  *actions/workflows/*) printf '%s\tcompleted\tsuccess\tschedule\t9\tselftests (macOS)\n' "$c3" ;;
esac
SH
  chmod +x "$d/shim/gh"
  mv1() { env -u FLEET_HUB_URL -u CCQUOTA_HUB_URL PATH="$d/shim:$PATH" FLEET_CONF_DIR="$d/conf" XDG_CONFIG_HOME="$d/conf" \
            sh "$BIN/fleet-stable.sh" move "$@" --dir "$d/co" --repo o/r 2>&1; }
  # the train's own move: its run's jobs, never the commit's red derived runs
  out=$(mv1 "$c2" --train 77 --ignore-check release) || { WHY="the train's move refused past derived reds: $(printf '%s' "$out" | tail -3 | tr '\n' '|')"; rm -rf "$d"; return 1; }
  [ "$(git --git-dir="$d/origin.git" rev-parse refs/tags/stable)" = "$c2" ] || { WHY="stable did not move to the train's commit"; rm -rf "$d"; return 1; }
  # a move by hand on the next commit: the failed publish + move are passed over and named
  out=$(mv1 "$c3") || { WHY="a move by hand refused on a failed publish / move run: $(printf '%s' "$out" | tail -3 | tr '\n' '|')"; rm -rf "$d"; return 1; }
  case "$out" in *'passed over (a release workflow'*'publish stable'*) ;; *) WHY="the passed-over publish is not named: $out"; rm -rf "$d"; return 1 ;; esac
  [ "$(git --git-dir="$d/origin.git" rev-parse refs/tags/stable)" = "$c3" ] || { WHY="stable did not move past the derived reds"; rm -rf "$d"; return 1; }
  # superseded: stable behind the train — not superseded, the train ships
  sup() { env -u FLEET_HUB_URL GITHUB_OUTPUT="$d/out" GITHUB_STEP_SUMMARY="$d/sum" bash "$BIN/fleet-train-superseded.sh" "$@" --dir "$d/co" 2>&1; }
  git --git-dir="$d/origin.git" update-ref refs/tags/stable "$c1"
  out=$(sup "$c2"); rc=$?
  [ "$rc" = 1 ] && grep -q '^superseded=false$' "$d/out" || { WHY="stable behind TRAIN_SHA was called superseded: $rc $out"; rm -rf "$d"; return 1; }
  # moved by hand past it (the 409 case), or exactly onto it: superseded, green
  for s in "$c3" "$c2"; do
    git --git-dir="$d/origin.git" update-ref refs/tags/stable "$s"; : > "$d/out"
    out=$(sup "$c2"); rc=$?
    [ "$rc" = 0 ] && grep -q '^superseded=true$' "$d/out" && case "$out" in "superseded: stable is at ${s:0:7}, already ahead"*) true ;; *) false ;; esac \
      || { WHY="stable at ${s:0:7} (≥ TRAIN_SHA) was not superseded: $rc $out"; rm -rf "$d"; return 1; }
  done
  grep -q 'superseded: stable is at' "$d/sum" || { WHY="the summary does not say superseded"; rm -rf "$d"; return 1; }
  # the hub's stable ahead while the tag lags (a publish landed, the tag push did not)
  git --git-dir="$d/origin.git" update-ref refs/tags/stable "$c1"
  mkdir -p "$d/hub/v1/fleet/release"; printf '{"sha": "%s"}\n' "$c3" > "$d/hub/v1/fleet/release/stable"
  out=$(sup "$c2" --hub "file://$d/hub"); rc=$?
  [ "$rc" = 0 ] && case "$out" in *"the hub's stable"*) true ;; *) false ;; esac || { WHY="the hub's stable ahead was not superseded: $rc $out"; rm -rf "$d"; return 1; }
  SECS=$(since "$t0"); rm -rf "$d"
  WHAT="提交上留着失败的发布和挪动：列车照常挪 stable、手挪不再要逐个 --ignore-check，旧的自动三条路已退；stable 被手动挪过了 TRAIN_SHA（或入口 stable 已在前面）：release 写 superseded、以成功收场；stable 落后则照常发"
}

# A red train stalled the lane until the next merge (issue #4913): 2026-10-19
# stable sat 5 commits behind master after one real red (39220924047) and one
# flake (39225563317). The train's `next` job (bin/fleet-train-next.py) judges the
# run: red only on a flake ⇒ ONE re-send of master's head through the same lane
# (≤ 2 a sha, counted off the 「补发」 run names); a real red ⇒ no re-send, a
# notice; an open release-hold ⇒ no move, no re-send until it closes.
drill_train_red_stalls() {
  CAP=30
  local t0 d py wf bk sha stb v a i
  py="$BIN/fleet-train-next.py"; wf="$BIN/../.github/workflows/release-train.yml"; bk="$BIN/../.github/workflows/release-train-next.yml"
  [ -f "$py" ] || { WHY="no bin/fleet-train-next.py: a red train re-sends nothing"; return 1; }
  grep -q 'fleet-train-next.py judge' "$wf" && grep -q 'gh workflow run release-train.yml' "$wf" \
    || { WHY="release-train.yml has no next job re-sending a flaky train"; return 1; }
  grep -q "cron: '3-59/10" "$bk" 2>/dev/null || { WHY="no 10-minute backstop (release-train-next.yml)"; return 1; }
  grep -q 'labels=release-hold' "$wf" || { WHY="release-train.yml never reads release-hold"; return 1; }
  d=$(mktemp -d "${TMPDIR:-/tmp}/train-stall.XXXXXX"); t0=$(now)
  sha=$(printf 'a%.0s' $(seq 40)); stb=$(printf 'c%.0s' $(seq 40))
  printf '{"name":"Linux / shard 3","conclusion":"failure"}\n{"name":"train","conclusion":"failure"}\n{"name":"release","conclusion":"skipped"}\n' > "$d/jobs"
  mkdir -p "$d/res/train-result-Linux-3"; printf 'FAIL  wobbly-selftest.sh  (exit 1)\n' > "$d/res/train-result-Linux-3/train-result.txt"
  printf '4101\t列车上 wobbly-selftest.sh 时好时坏：红了一次，重跑才过\n' > "$d/flaky"
  : > "$d/none"
  dec() { python3 "$py" decide --verdict "$d/v.json" --head "$sha" --stable "$stb" --active 0 "$@" | sed -n 's/^action=//p'; }
  # the flake: judged flaky, re-sent twice, then left
  python3 "$py" judge --sha "$sha" --jobs "$d/jobs" --results "$d/res" --flaky-issues "$d/flaky" > "$d/v.json"
  v=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["verdict"])' "$d/v.json")
  [ "$v" = flaky ] || { WHY="a red on a test with an open flaky issue was judged $v"; rm -rf "$d"; return 1; }
  for i in 0 1; do
    a=$(dec --retries "$i"); [ "$a" = dispatch ] || { WHY="a flaky train (re-sent ${i}×) was not re-sent: $a"; rm -rf "$d"; return 1; }
  done
  a=$(dec --retries 2); [ "$a" = wait ] || { WHY="a third re-send of one sha: $a"; rm -rf "$d"; return 1; }
  a=$(dec --retries 0 --holds 9); [ "$a" = wait ] || { WHY="re-sent past an open release-hold: $a"; rm -rf "$d"; return 1; }
  # the real red: no re-send, a notice that says so
  python3 "$py" judge --sha "$sha" --jobs "$d/jobs" --results "$d/res" --flaky-issues "$d/none" > "$d/v.json"
  a=$(dec --retries 0); [ "$a" = wait ] || { WHY="a real red was re-sent: $a"; rm -rf "$d"; return 1; }
  case "$(python3 "$py" notice --verdict "$d/v.json" --action wait)" in *'wobbly-selftest.sh · 真红，等修复'*) ;;
    *) WHY="the real red's notice does not name the test: $(python3 "$py" notice --verdict "$d/v.json" --action wait)"; rm -rf "$d"; return 1 ;; esac
  SECS=$(since "$t0"); rm -rf "$d"
  WHAT="一趟只因不稳而红的车：next 判 flaky、对 master 头补发（同一个 sha 最多 2 次）；真红不补发、通知写明测试；release-hold 开着就不补发、不挪 stable；每 10 分钟兜底一次"
}

# Nothing goes back, nothing goes out paused (one drill, three roads):
# · the hub deploy only moves forward (issue #3319): run 38139898013 (5e11587) rolled
#   the hub back from a hand-deployed prod-15d87a1, and #3297 fell off it.
#   fleet-train-hub.sh reads the hub's /version `commit` first: TRAIN_SHA ⇒ skip · a
#   descendant or not an ancestor ⇒ skip, "hub superseded" · an ancestor ⇒ deploy as
#   before · unreadable / unknown ⇒ red, no blind deploy;
# · the pause switch holds a train ALREADY queued (issue #4621): run 39036174481 was
#   queued 13:20:46, HUB_DEPLOY_PAUSED=1 set 13:22:33, and its gate read the variable
#   empty (GitHub fixes `vars` at queue time) and deployed. fleet-hub-pause.sh check
#   also reads an open hub-deploy-paused issue when the gate runs; that read failing
#   is red;
# · a machine only moves forward (#4671): the day the Mac lane went in a Mac was taken
#   back to an older release missing a key fix. The updater refuses a target whose
#   manifest seq is lower (`refused`, one history row, the check reds);
#   FLEET_NODE_UPDATE_BACKWARD=1 is the operator's way back.
drill_train_hub_backwards() {
  CAP=60
  local t0 d out rc wf c1 c2 c3 c4 c5 s1 tr sb u tk V1 V2
  wf="$BIN/../.github/workflows/release-train.yml"
  grep -q 'bin/fleet-train-hub.sh "$SHA"' "$wf" || { WHY="release-train.yml's hub plan does not run fleet-train-hub.sh"; return 1; }
  wf="$BIN/../.github/workflows/hub-deploy.yml"  # the pause gate
  awk '/^  gate:/{g=1} g&&/^  [a-z]/&&!/^  gate:/{g=0} g' "$wf" > "${TMPDIR:-/tmp}/hubgate.$$"
  grep -q 'bin/fleet-hub-pause.sh check --repo "$GITHUB_REPOSITORY" --sha "$INPUT_SHA" --var "$PAUSED"' "${TMPDIR:-/tmp}/hubgate.$$" \
    && grep -q 'issues: read' "${TMPDIR:-/tmp}/hubgate.$$" \
    || { WHY="hub-deploy.yml's gate does not run fleet-hub-pause.sh check with issues: read"; rm -f "${TMPDIR:-/tmp}/hubgate.$$"; return 1; }
  rm -f "${TMPDIR:-/tmp}/hubgate.$$"
  d=$(mktemp -d "${TMPDIR:-/tmp}/train-hubb.XXXXXX")
  ( export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
    export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
    git init -q --bare -b master "$d/origin.git" && git clone -q "$d/origin.git" "$d/seed" 2>/dev/null || exit 1
    mkdir -p "$d/seed/tokenledger/hub/x" "$d/seed/deploy/k8s"
    printf 'module x\n' > "$d/seed/tokenledger/hub/go.mod"; printf 'a: 1\n' > "$d/seed/deploy/k8s/k.yaml"
    for i in 1 2 3; do printf 'package x\n\nconst Y = %s\n' "$i" > "$d/seed/tokenledger/hub/x/x.go"
      git -C "$d/seed" add -A && git -C "$d/seed" commit -qm "c$i" || exit 1
      git -C "$d/seed" rev-parse HEAD > "$d/c$i"
      [ "$i" != 1 ] || { git -C "$d/seed" branch side
        git -C "$d/seed" checkout -q side && printf 'package x\n\nconst Y = 9\n' > "$d/seed/tokenledger/hub/x/x.go" \
          && git -C "$d/seed" commit -qam side && git -C "$d/seed" rev-parse HEAD > "$d/s1" && git -C "$d/seed" push -q origin side \
          && git -C "$d/seed" checkout -q master || exit 1; }
    done
    # c4 changes only the console (packed into the image), c5 only the retired chat page
    mkdir -p "$d/seed/extras/web-console/dist" "$d/seed/extras/web-chat/ui"
    printf 'console\n' > "$d/seed/extras/web-console/dist/index.html"
    git -C "$d/seed" add -A && git -C "$d/seed" commit -qm c4 && git -C "$d/seed" rev-parse HEAD > "$d/c4" || exit 1
    printf 'chat\n' > "$d/seed/extras/web-chat/ui/index.html"
    git -C "$d/seed" add -A && git -C "$d/seed" commit -qm c5 && git -C "$d/seed" rev-parse HEAD > "$d/c5" || exit 1
    git -C "$d/seed" push -q origin HEAD:master && git clone -q "$d/origin.git" "$d/co" 2>/dev/null
  ) || { WHY="could not build the rig repo"; rm -rf "$d"; return 1; }
  c1=$(cat "$d/c1"); c2=$(cat "$d/c2"); c3=$(cat "$d/c3"); c4=$(cat "$d/c4"); c5=$(cat "$d/c5"); s1=$(cat "$d/s1"); mkdir -p "$d/hub"; t0=$(now)
  live() { printf '{"commit":"%.7s","version":"prod-%.7s"}\n' "$1" "$1" > "$d/hub/version"; }
  tr=$c2
  plan() { out=$(env -u RELEASE_TRAIN_HUB GITHUB_OUTPUT="$d/out" bash "$BIN/fleet-train-hub.sh" "$tr" --dir "$d/co" --hub "file://$d/hub" --timeout 5 2>&1); rc=$?; : > "$d/out"; }
  dep() { printf '%s\n' "$out" | sed -n 's/^deploy=//p' | head -1; }
  # the hub already runs TRAIN_SHA: skip
  live "$c2"; plan
  [ "$rc" = 0 ] && [ "$(dep)" = false ] || { WHY="a hub already on TRAIN_SHA was not skipped: $rc $(printf '%s' "$out" | tr '\n' '|')"; rm -rf "$d"; return 1; }
  # deployed by hand past it, or onto a fork: never rolled back, the step stays green
  for s in "$c3" "$s1"; do
    live "$s"; plan
    [ "$rc" = 0 ] && [ "$(dep)" = false ] && printf '%s' "$out" | grep -q "hub superseded: live is ${s:0:7}" \
      || { WHY="a hub on ${s:0:7} (not behind TRAIN_SHA) would be redeployed backwards: $rc $(printf '%s' "$out" | tr '\n' '|')"; rm -rf "$d"; return 1; }
  done
  # behind TRAIN_SHA (its ancestor, Go changed since): deployed as before
  live "$c1"; plan
  [ "$rc" = 0 ] && [ "$(dep)" = true ] || { WHY="a hub behind TRAIN_SHA was not deployed: $rc $(printf '%s' "$out" | tr '\n' '|')"; rm -rf "$d"; return 1; }
  # only the console changed since the hub's commit (issue #4105): deployed
  tr=$c4; live "$c3"; plan
  [ "$rc" = 0 ] && [ "$(dep)" = true ] || { WHY="a console-only change was not deployed: $rc $(printf '%s' "$out" | tr '\n' '|')"; rm -rf "$d"; return 1; }
  # only extras/web-chat/ui (no longer in the image): skipped
  tr=$c5; live "$c4"; plan
  [ "$rc" = 0 ] && [ "$(dep)" = false ] || { WHY="a web-chat/ui-only change still redeployed the hub: $rc $(printf '%s' "$out" | tr '\n' '|')"; rm -rf "$d"; return 1; }
  tr=$c2
  # /version unreadable, or a commit nobody here knows: red, no blind deploy
  rm -f "$d/hub/version"; plan
  [ "$rc" != 0 ] && [ "$(dep)" != true ] || { WHY="an unreadable /version still decided ($rc): $(printf '%s' "$out" | tr '\n' '|')"; rm -rf "$d"; return 1; }
  printf '{"commit":"abcdef1","version":"prod-abcdef1"}\n' > "$d/hub/version"; plan
  [ "$rc" != 0 ] && [ "$(dep)" != true ] || { WHY="a hub commit the checkout cannot place still decided ($rc): $(printf '%s' "$out" | tr '\n' '|')"; rm -rf "$d"; return 1; }
  # the pause switch holds a train ALREADY queued (#4621)
  # a fake gh: the open issues labelled hub-deploy-paused are $d/issues, $d/down = the API is down
  printf '#!/bin/bash\n[ ! -e "%s/down" ] || exit 1\ncat "%s/issues" 2>/dev/null\n' "$d" "$d" > "$d/gh"; chmod +x "$d/gh"
  chk() { out=$(GH="$d/gh" FLEET_HUB_PAUSE_RETRY_SECS=0 GITHUB_OUTPUT='' bash "$BIN/fleet-hub-pause.sh" check --repo o/r "$@" 2>&1); rc=$?; }
  # the variable reached the run (set before it was queued): paused
  chk --sha abc1234 --var 1
  [ "$rc" = 0 ] && printf '%s' "$out" | grep -q '^paused=true$' || { WHY="HUB_DEPLOY_PAUSED=1 did not pause: $rc $out"; rm -rf "$d"; return 1; }
  # the train already queued (variable empty in its snapshot), a pause issue open: paused
  printf '#4700 入口自动部署已暂停\n' > "$d/issues"; chk --sha abc1234 --var ''
  [ "$rc" = 0 ] && printf '%s' "$out" | grep -q '^paused=true$' && printf '%s' "$out" | grep -q '#4700' \
    || { WHY="a queued train with a hub-deploy-paused issue open was not paused: $rc $out"; rm -rf "$d"; return 1; }
  # a person's dispatch (no train sha) is never paused
  chk --var 1
  [ "$rc" = 0 ] && printf '%s' "$out" | grep -q '^paused=false$' || { WHY="a person's dispatch was paused: $rc $out"; rm -rf "$d"; return 1; }
  # nothing open, variable empty: deploys
  : > "$d/issues"; chk --sha abc1234 --var ''
  [ "$rc" = 0 ] && printf '%s' "$out" | grep -q '^paused=false$' || { WHY="no pause still paused: $rc $out"; rm -rf "$d"; return 1; }
  # the switch unreadable: red, never a blind deploy
  : > "$d/down"; chk --sha abc1234 --var ''
  [ "$rc" = 1 ] && ! printf '%s' "$out" | grep -q '^paused=true$' || { WHY="an unreadable pause switch did not go red: $rc $out"; rm -rf "$d"; return 1; }
  # a machine only moves forward (#4671): it runs V2 (seq 5), the target is V1 (seq 4)
  sb="$d/back"; mkdir -p "$sb/root" "$sb/rel" "$sb/db" "$sb/Users/alice" "$sb/LaunchDaemons" "$sb/bin"
  cp "$BIN/fleet_ps.py" "$BIN/fleet_tick_lock.py" "$BIN/fleet-node-update.py" "$BIN/fleet-node-supervisor.py" "$sb/bin/"
  u="$sb/bin/fleet-node-update.py"; tk="$BIN/fleet-node-update-selftest.py"
  python3 "$tk" --fake-ccquota "$sb/ccquota" || { WHY="no fake ccquota"; rm -rf "$d"; return 1; }
  V1=$(printf '%040d' 0 | tr 0 1); V2=$(printf '%040d' 0 | tr 0 2)
  python3 "$tk" --make-release "$sb/rel" "$V1" '{"seq":4}' \
    && python3 "$tk" --make-release "$sb/rel" "$V2" '{"seq":5}' || { WHY="fixtures not built"; rm -rf "$d"; return 1; }
  printf '{"children":[],"tasks":[]}\n' > "$sb/table.json"
  printf '{"alice":{"uid":%s,"gid":%s,"home":"%s"}}\n' "$(id -u)" "$(id -g)" "$sb/Users/alice" > "$sb/passwd.json"
  printf '{"alice":{"managed":true}}\n' > "$sb/db/accounts.json"
  printf 'CCQUOTA_HUB_URL=https://hub.invalid\n' > "$sb/db/machine.env"; printf 'ed25519 AAAA\n' > "$sb/db/release.pub"
  upd() { env FLEET_NODE_STATE="$sb/db" FLEET_NODE_LOG="$sb/log" FLEET_NODE_RUNTIME="$sb/root/current" \
      FLEET_NODE_DAEMON_DIR="$sb/LaunchDaemons" FLEET_NODE_TABLE="$sb/table.json" FLEET_NODE_PASSWD="$sb/passwd.json" \
      FLEET_NODE_TEST=1 FLEET_NODE_LAUNCHCTL='' FLEET_NODE_CCQUOTA="$sb/ccquota" FAKE_REL="$sb/rel" \
      FLEET_NODE_UPDATE_PLATFORM=darwin-arm64 FLEET_NODE_UPDATE_SETTLE=0 FLEET_NODE_UPDATE_LIB=/nonexistent "$@"; }
  daemon() { python3 -c 'import json,os,sys,time; json.dump({"supervisor":{"pid":os.getppid(),"heartbeat":time.time(),"runtime":sys.argv[2]}},open(sys.argv[1],"w"))' "$sb/db/state.json" "$(basename "$(readlink "$sb/root/current")")"; }
  cur() { basename "$(readlink "$sb/root/current")"; }
  upd FLEET_NODE_UPDATE_TARGET="$V2" python3 "$u" tick >/dev/null && daemon && upd FLEET_NODE_UPDATE_TARGET="$V2" python3 "$u" tick >/dev/null
  [ "$(cur)" = "$V2" ] || { WHY="V2 never landed"; rm -rf "$d"; return 1; }
  out=$(upd FLEET_NODE_UPDATE_TARGET="$V1" python3 "$u" tick 2>&1)
  [ "$(cur)" = "$V2" ] || { WHY="the machine went back to the older V1: $(printf '%s' "$out" | tail -2 | tr '\n' '|')"; rm -rf "$d"; return 1; }
  case "$out" in *refused*'only moves forward'*) ;; *) WHY="the older target was not refused as such: $(printf '%s' "$out" | tail -2 | tr '\n' '|')"; rm -rf "$d"; return 1 ;; esac
  upd FLEET_NODE_UPDATE_TARGET="$V1" python3 "$u" tick >/dev/null 2>&1
  [ "$(python3 -c 'import json,sys; print(sum(1 for h in json.load(open(sys.argv[1]))["history"] if h["result"] == "refused"))' "$sb/db/update.json")" = 1 ] \
    || { WHY="a refused target was booked more than once"; rm -rf "$d"; return 1; }
  upd python3 "$u" status --check >/dev/null 2>&1 && { WHY="status --check is green while the machine refuses its target"; rm -rf "$d"; return 1; }
  upd FLEET_NODE_UPDATE_TARGET="$V1" FLEET_NODE_UPDATE_BACKWARD=1 python3 "$u" tick >/dev/null 2>&1
  [ "$(cur)" = "$V1" ] || { WHY="FLEET_NODE_UPDATE_BACKWARD=1 did not take the operator back"; rm -rf "$d"; return 1; }
  SECS=$(since "$t0"); rm -rf "$d"
  WHAT="入口已在 TRAIN_SHA 跳过；入口被手动部署到它之后或分叉的提交：不部署、写 hub superseded；入口落后、只改控制台照常部署，只改 web-chat/ui 不部署；读不到 /version 或认不出提交：红；暂停开关在列车排队后才设也拦得住（读开着的 hub-deploy-paused 单），读不到 ⇒ 红；机器目标比正在跑的旧（seq 4 < 5）：拒切、记一次 refused、status --check 报错，FLEET_NODE_UPDATE_BACKWARD=1 才退"
}

# The repo is public (EPIC #3569): a PR that adds an internal address used to merge
# like any other line. bin/oss-scan.sh --gate (issue #3572) reds it, read off the
# REAL conf/oss-scan.rules + conf/oss-scan.allow, on every PR (oss-scan.yml, no paths).
# The hub image built BESIDE the tests (issue #3867, EPIC #3863 C4): the deploy
# phase deploys only the digest its build phase reported, of TRAIN_SHA's revision.
drill_train_prebuild_wrong_sha() {
  CAP=30
  local t0 d out rc wf hd sha other good bad
  wf="$BIN/../.github/workflows/release-train.yml" hd="$BIN/../.github/workflows/hub-deploy.yml"
  sed -n '/^  hub:/,/^  hub-build:/p' "$wf" | grep -q 'digest: ${{ needs.hub-build.outputs.digest }}' \
    && sed -n '/^  hub:/,/^  hub-build:/p' "$wf" | grep -q 'phase: deploy' \
    && sed -n '/^  hub-build:/,/^  release-stage:/p' "$wf" | grep -q 'phase: build' \
    || { WHY="release-train.yml does not build the hub in one phase and deploy that digest in the other"; return 1; }
  [ "$(awk '/fleet-train-prebuild.sh verify/{print NR; exit}' "$hd")" -lt "$(awk '/- name: Apply$/{print NR; exit}' "$hd")" ] 2>/dev/null \
    || { WHY="hub-deploy.yml's deploy does not verify the prebuilt image before Apply"; return 1; }
  d=$(mktemp -d "${TMPDIR:-/tmp}/train-prebuild.XXXXXX"); t0=$(now)
  sha=$(printf 'a%.0s' $(seq 40)) other=$(printf 'b%.0s' $(seq 40))
  good="sha256:$(printf '1%.0s' $(seq 64))" bad="sha256:$(printf '2%.0s' $(seq 64))"
  # a fake `docker buildx imagetools`: the tag's digest + revision from $d/{digest,rev}
  cat > "$d/it" <<'IT'
#!/bin/bash
[ -s "$FAKE/digest" ] || exit 1
case "$*" in
  *'.Manifest'*) printf '{"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"%s"}\n' "$(cat "$FAKE/digest")" ;;
  *'.Image'*)    printf '{"architecture":"amd64","config":{"Labels":{"org.opencontainers.image.revision":"%s"}}}\n' "$(cat "$FAKE/rev")" ;;
esac
IT
  chmod +x "$d/it"
  pb() { out=$(FAKE=$d FLEET_IMAGETOOLS="$d/it" GITHUB_OUTPUT='' bash "$BIN/fleet-train-prebuild.sh" "$@" 2>&1); rc=$?; }
  echo "$good" > "$d/digest"; echo "$sha" > "$d/rev"
  pb verify r/hub prod-aaaaaaa "$sha" "$good"
  [ "$rc" = 0 ] || { WHY="the image this run built was refused ($rc): $out"; rm -rf "$d"; return 1; }
  echo "$bad" > "$d/digest"; echo "$other" > "$d/rev"
  pb verify r/hub prod-aaaaaaa "$sha" "$good"
  [ "$rc" = 1 ] && case "$out" in *'overtook'*) true ;; *) false ;; esac \
    || { WHY="another sha's build pushed over the tag was not refused ($rc): $out"; rm -rf "$d"; return 1; }
  echo "$good" > "$d/digest"
  pb verify r/hub prod-aaaaaaa "$sha" "$good"
  [ "$rc" = 1 ] && case "$out" in *"not the train's $sha"*) true ;; *) false ;; esac \
    || { WHY="an image of another revision was not refused ($rc): $out"; rm -rf "$d"; return 1; }
  : > "$d/digest"
  pb verify r/hub prod-aaaaaaa "$sha" "$good"
  [ "$rc" = 1 ] || { WHY="a tag that is gone was not refused ($rc): $out"; rm -rf "$d"; return 1; }
  # the next train on the same sha reuses its image — never another revision's
  echo "$good" > "$d/digest"; echo "$sha" > "$d/rev"
  pb look r/hub prod-aaaaaaa "$sha"
  case "$out" in *'reuse=true'*"digest=$good"*) ;; *) WHY="the same sha's image was not reused: $out"; rm -rf "$d"; return 1 ;; esac
  echo "$other" > "$d/rev"
  pb look r/hub prod-aaaaaaa "$sha"
  case "$out" in *'reuse=false'*) ;; *) WHY="another revision's image was reused: $out"; rm -rf "$d"; return 1 ;; esac
  SECS=$(since "$t0"); rm -rf "$d"
  WHAT="测试期间预构建的入口镜像被别的提交 / 手动推送盖掉：部署段核对 digest 与 revision 不符即停、什么都不动；同一 sha 的镜像下趟直接复用，别的 revision 不复用"
}

# The hub on the AWS k3s box (task PNWW): hub-deploy.yml's deploy-aws sends the
# release through SSM (bin/fleet-hub-aws-deploy.sh). A box command that fails,
# never ends, or reaches two boxes / none must be red with the box's own words,
# and a failed `bootstrap.sh apply` must leave the box on the release it had.
drill_train_aws_ssm_fails() {
  CAP=60
  local t0 d out rc hd wf A B C sh
  hd="$BIN/../.github/workflows/hub-deploy.yml" wf="$BIN/../.github/workflows/release-train.yml"
  sh="$BIN/fleet-hub-aws-deploy.sh"
  # the workflows: one target at a time; aws-k3s verifies the digest before the box
  grep -q "vars.FLEET_HUB_TARGET != 'aws-k3s'" "$hd" && grep -q "vars.FLEET_HUB_TARGET == 'aws-k3s'" "$hd" \
    || { WHY="hub-deploy.yml does not switch deploy / deploy-aws on FLEET_HUB_TARGET"; return 1; }
  sed -n '/^  deploy-aws:/,$p' "$hd" > "${TMPDIR:-/tmp}/aws-job.$$"
  [ "$(awk '/fleet-train-prebuild.sh verify/{print NR; exit}' "${TMPDIR:-/tmp}/aws-job.$$")" -lt \
    "$(awk '/fleet-hub-aws-deploy.sh deploy/{print NR; exit}' "${TMPDIR:-/tmp}/aws-job.$$")" ] 2>/dev/null \
    && grep -q 'bin/fleet-train-hub.sh "$TRAIN_SHA"' "${TMPDIR:-/tmp}/aws-job.$$" \
    && grep -q 'fleet-hub-aws-deploy.sh rollback' "${TMPDIR:-/tmp}/aws-job.$$" \
    || { WHY="deploy-aws does not verify the digest + the hub's commit before the box, or never rolls back"; rm -f "${TMPDIR:-/tmp}/aws-job.$$"; return 1; }
  rm -f "${TMPDIR:-/tmp}/aws-job.$$"
  grep -q "FLEET_HUB_URL: \${{ vars.FLEET_HUB_TARGET == 'aws-k3s' && (vars.FLEET_HUB_URL_AWS" "$wf" \
    || { WHY="release-train.yml's FLEET_HUB_URL does not follow FLEET_HUB_TARGET"; return 1; }
  d=$(mktemp -d "${TMPDIR:-/tmp}/train-aws.XXXXXX"); t0=$(now)
  # a fake `aws`: the instances from $FAKE/ids, the invocation's status from $FAKE/status
  cat > "$d/aws" <<'AWS'
#!/bin/bash
echo "$*" >> "$FAKE/calls"
case "$*" in
  *'ec2 describe-instances'*) cat "$FAKE/ids" ;;
  *'ssm send-command'*) echo 0f0e0d0c-0b0a-4908-8706-050403020100 ;;
  *'ssm get-command-invocation'*)
    printf '{"Status":"%s","ResponseCode":%s,"StandardOutputContent":"[hub-deploy@box] apply: the box said this\\n","StandardErrorContent":""}\n' \
      "$(cat "$FAKE/status")" "$(cat "$FAKE/code")" ;;
  *'ssm cancel-command'*) touch "$FAKE/cancelled" ;;
esac
AWS
  chmod +x "$d/aws"
  run() { out=$(FAKE=$d FLEET_AWS="$d/aws" FLEET_SSM_POLL=0 FLEET_SSM_TIMEOUT="${TMO:-30}" AWS_BOX_INSTANCE_ID='' \
    bash "$sh" deploy "$(printf 'a%.0s' $(seq 40))" r.example/hub:prod-aaaaaaa@sha256:"$(printf '1%.0s' $(seq 64))" 2>&1); rc=$?; }
  : > "$d/calls"; printf 'i-0123456789abcdef0 i-0fedcba9876543210\n' > "$d/ids"; echo Success > "$d/status"; echo 0 > "$d/code"
  run
  [ "$rc" = 1 ] && case "$out" in *'refusing to guess'*) true ;; *) false ;; esac && ! grep -q send-command "$d/calls" \
    || { WHY="two boxes tagged alike were not refused before any command ($rc): $out"; rm -rf "$d"; return 1; }
  : > "$d/ids"; run
  [ "$rc" = 1 ] && ! grep -q send-command "$d/calls" || { WHY="no box at all was not red ($rc): $out"; rm -rf "$d"; return 1; }
  echo i-0123456789abcdef0 > "$d/ids"; echo Failed > "$d/status"; echo 1 > "$d/code"; run
  [ "$rc" = 1 ] && case "$out" in *'the box said this'*'ended Failed (exit 1)'*) true ;; *) false ;; esac \
    || { WHY="a failed box command was not red with the box's output ($rc): $out"; rm -rf "$d"; return 1; }
  echo InProgress > "$d/status"; echo -1 > "$d/code"; TMO=1 run
  [ "$rc" = 1 ] && [ -e "$d/cancelled" ] || { WHY="a box command that never ended was not cancelled and red ($rc): $out"; rm -rf "$d"; return 1; }
  echo Success > "$d/status"; echo 0 > "$d/code"; run
  [ "$rc" = 0 ] || { WHY="a successful box command was red ($rc): $out"; rm -rf "$d"; return 1; }
  # the box's own script on a sandbox checkout: B deploys; C's apply fails ⇒ back on B
  ( export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
    git init -q "$d/origin" && mkdir -p "$d/origin/deploy/aws/k3s-box"
    # the stand-in bootstrap: `hold` exits 75 while frozen (the cutover window's freeze),
    # an apply exits 75 when the freeze began after that look (frozen-late)
    printf '#!/bin/bash\nh=$(dirname "$0")\nif [ "$1" = hold ]; then [ -f "$h/frozen" ] && exit 75; exit 0; fi\n[ -f "$h/frozen-late" ] && exit 75\n. "$FAKE_CONF"; echo "$HUB_IMAGE" >> "$FAKE_LOG"; exit "$(cat "$h/rc")"\n' > "$d/origin/deploy/aws/k3s-box/bootstrap.sh"
    echo 0 > "$d/origin/deploy/aws/k3s-box/rc"; git -C "$d/origin" add -A && git -C "$d/origin" commit -qm A
    git clone -q "$d/origin" "$d/box"
    echo 0 > "$d/origin/deploy/aws/k3s-box/rc"; echo b > "$d/origin/b"; git -C "$d/origin" add -A && git -C "$d/origin" commit -qm B
    echo 1 > "$d/origin/deploy/aws/k3s-box/rc"; git -C "$d/origin" add -A && git -C "$d/origin" commit -qm C ) >/dev/null 2>&1
  A=$(git -C "$d/box" rev-parse HEAD) B=$(git -C "$d/origin" rev-parse HEAD~1) C=$(git -C "$d/origin" rev-parse HEAD)
  printf 'ACME_EMAIL=x\nHUB_IMAGE=r/hub:a\nHUB_HOST=h\n' > "$d/deploy.env"
  box() { out=$(AWS_BOX_REPO_DIR="$d/box" AWS_BOX_CONF="$d/deploy.env" bash "$sh" script "$@" \
    | GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null FAKE_CONF="$d/deploy.env" FAKE_LOG="$d/log" bash 2>&1); rc=$?; }
  box deploy "$B" r/hub:b
  [ "$rc" = 0 ] && [ "$(git -C "$d/box" rev-parse HEAD)" = "$B" ] && grep -qx 'HUB_IMAGE=r/hub:b' "$d/deploy.env" \
    && grep -qx 'HUB_HOST=h' "$d/deploy.env" || { WHY="a good release did not land on the sandbox box ($rc): $out"; rm -rf "$d"; return 1; }
  box deploy "$C" r/hub:c
  [ "$rc" = 1 ] && [ "$(git -C "$d/box" rev-parse HEAD)" = "$B" ] && grep -qx 'HUB_IMAGE=r/hub:b' "$d/deploy.env" \
    && [ "$(tail -2 "$d/log" | tr '\n' ' ')" = 'r/hub:c r/hub:b ' ] \
    || { WHY="a failed apply did not put the box back on B ($rc, log $(tr '\n' ' ' < "$d/log")): $out"; rm -rf "$d"; return 1; }
  # a release that went through but failed its health check: `rollback` puts B back
  box deploy "$A" r/hub:a2
  [ "$rc" = 0 ] && [ "$(git -C "$d/box" rev-parse HEAD)" = "$A" ] || { WHY="deploying A ($rc): $out"; rm -rf "$d"; return 1; }
  box rollback
  [ "$rc" = 0 ] && [ "$(git -C "$d/box" rev-parse HEAD)" = "$B" ] && grep -qx 'HUB_IMAGE=r/hub:b' "$d/deploy.env" \
    || { WHY="rollback did not put the box back on B ($rc): $out"; rm -rf "$d"; return 1; }
  # the people's pods' template (task APVZ): node-image writes MANAGED_NODE_IMAGE only; a failed apply puts it back
  local N1 N2; N1="r/node@sha256:$(printf '1%.0s' $(seq 64))" N2="r/node@sha256:$(printf '2%.0s' $(seq 64))"
  box node-image "$N1"
  [ "$rc" = 0 ] && grep -qx "MANAGED_NODE_IMAGE=$N1" "$d/deploy.env" && grep -qx 'HUB_IMAGE=r/hub:b' "$d/deploy.env" \
    && [ "$(git -C "$d/box" rev-parse HEAD)" = "$B" ] || { WHY="node-image did not set only the template image ($rc): $out"; rm -rf "$d"; return 1; }
  echo 1 > "$d/box/deploy/aws/k3s-box/rc"; box node-image "$N2"
  [ "$rc" = 1 ] && grep -qx "MANAGED_NODE_IMAGE=$N1" "$d/deploy.env" \
    || { WHY="a failed apply did not put the template image back ($rc): $out"; rm -rf "$d"; return 1; }
  out=$(bash "$sh" script node-image r/node:latest 2>&1); rc=$?
  [ "$rc" = 2 ] || { WHY="a template image not pinned by digest was not refused ($rc): $out"; rm -rf "$d"; return 1; }
  # the credential gateway cutover window's freeze (#5921 review 2): said as frozen, nothing
  # touched, never «ROLLBACK FAILED» — whether it holds before the release or begins during it
  echo 0 > "$d/box/deploy/aws/k3s-box/rc"; cp "$d/deploy.env" "$d/env.before"; : > "$d/log"
  local m
  for m in frozen frozen-late; do
    touch "$d/box/deploy/aws/k3s-box/$m"
    for args in "deploy $A r/hub:f" "node-image $N2" "rollback"; do
      # shellcheck disable=SC2086  # the mode's words
      box $args
      [ "$rc" = 3 ] && case "$out" in *'frozen, nothing deployed'*) true ;; *) false ;; esac \
        && ! grep -q 'ROLLBACK FAILED' <<<"$out" && cmp -s "$d/deploy.env" "$d/env.before" \
        && [ "$(git -C "$d/box" rev-parse HEAD)" = "$B" ] && [ ! -s "$d/log" ] \
        || { WHY="$m: ${args%% *} under the freeze ($rc, log $(tr '\n' ' ' < "$d/log")): $out"; rm -rf "$d"; return 1; }
    done
    rm -f "$d/box/deploy/aws/k3s-box/$m"
  done
  SECS=$(since "$t0"); rm -rf "$d"
  WHAT="入口在 AWS k3s 盒子上（FLEET_HUB_TARGET=aws-k3s）：SSM 命令失败 / 超时（取消）/ 按标签找到两台或零台盒子：红、带盒子自己的输出，零台两台不发命令；盒子上 bootstrap.sh apply 失败：deploy.env 与检出放回上一版再 apply、红；健康检查红：rollback 放回；node-image 只改人的 pod 模板镜像（必须按 digest），apply 失败放回原镜像；凭据网关切换窗口冻结时（事先就冻、或 apply 时才冻）deploy / node-image / rollback 都说「冻结中，未部署」、退出 3、deploy.env 与检出原样、不 apply、不说 ROLLBACK FAILED"
}

drill_train_call_permissions() {
  CAP=30
  local t0 d out rc wfd
  wfd="$BIN/../.github/workflows"; t0=$(now)
  out=$(python3 "$BIN/fleet-workflow-perms.py" 2>&1); rc=$?
  [ "$rc" = 0 ] || { WHY="the repo's own workflows ask more than their callers grant ($rc): $out"; return 1; }
  d=$(mktemp -d "${TMPDIR:-/tmp}/train-perms.XXXXXX"); mkdir -p "$d/.github/workflows"
  cp "$wfd/release-train.yml" "$wfd/hub-deploy.yml" "$wfd/hub-deploy-check.yml" "$wfd/selftests-shards.yml" "$d/.github/workflows/"
  # #3893's grant: hub-build without issues: write (hub-deploy's deploy asks it)
  awk '/^  hub-build:/{b=1} /^  release-stage:/{b=0} !(b && /^      issues: write/)' \
    "$wfd/release-train.yml" > "$d/.github/workflows/release-train.yml"
  out=$(python3 "$BIN/fleet-workflow-perms.py" --root "$d" 2>&1); rc=$?
  [ "$rc" = 1 ] && printf '%s\n' "$out" | grep -q 'job hub-build → hub-deploy.yml job deploy: asks issues: write, granted none' \
    || { WHY="#3893's short grant was not red ($rc): $out"; rm -rf "$d"; return 1; }
  # a whole-workflow grant (no job permissions) counts too; the token's default is not judged
  printf 'permissions:\n  contents: read\njobs:\n  t:\n    uses: ./.github/workflows/hub-deploy.yml\n' > "$d/.github/workflows/c.yml"
  out=$(python3 "$BIN/fleet-workflow-perms.py" --root "$d" "$d/.github/workflows/c.yml" 2>&1); rc=$?
  [ "$rc" = 1 ] && printf '%s' "$out" | grep -q 'asks id-token: write, granted none' \
    || { WHY="a top-level grant too short was not red ($rc): $out"; rm -rf "$d"; return 1; }
  printf 'jobs:\n  t:\n    uses: ./.github/workflows/hub-deploy.yml\n' > "$d/.github/workflows/c.yml"
  python3 "$BIN/fleet-workflow-perms.py" --root "$d" "$d/.github/workflows/c.yml" >/dev/null 2>&1 \
    || { WHY="a caller with the token's default grant was judged"; rm -rf "$d"; return 1; }
  SECS=$(since "$t0"); rm -rf "$d"
  WHAT="调用方 job 少给被调工作流某个 job 要的权限（#3893 的 hub-build 缺 issues: write）：fleet-workflow-perms.py 报出调用行与缺的那一项、exit 1；仓库自己的工作流全部通过"
}

drill_oss_internal_name_committed() {
  CAP=60
  local t0 d out rc wf ip
  wf="$BIN/../.github/workflows/oss-scan.yml"
  grep -q 'bin/oss-scan.sh --gate "origin/${{ github.base_ref }}"' "$wf" 2>/dev/null \
    && ! grep -q '^ *paths:' "$wf" \
    || { WHY="oss-scan.yml does not run the gate on every PR"; return 1; }
  d=$(mktemp -d "${TMPDIR:-/tmp}/oss-gate.XXXXXX"); t0=$(now)
  ip="10.$((20)).30.40"   # spelled so this file never holds one
  ( export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
    export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
    git init -q "$d/r" && git -C "$d/r" symbolic-ref HEAD refs/heads/master
    printf 'PORT = 80\n' > "$d/r/net.py"; git -C "$d/r" add -A && git -C "$d/r" commit -qm base
    git -C "$d/r" checkout -qb pr
    printf 'PORT = 80\nHOST = "%s"\n' "$ip" > "$d/r/net.py"; git -C "$d/r" commit -qam 'add a host'
  ) || { WHY="could not build the rig repo"; rm -rf "$d"; return 1; }
  bash "$BIN/oss-scan.sh" --root "$d/r" --baseline > "$d/base"
  gate() { out=$(bash "$BIN/oss-scan.sh" --root "$d/r" --baseline-file "$d/base" --gate master 2>&1); rc=$?; }
  gate
  [ "$rc" = 1 ] && printf '%s\n' "$out" | grep -q '^net.py:2 private-ipv4 — ' \
    || { WHY="a PR adding a private address was not red ($rc): $(printf '%s' "$out" | tr '\n' '|')"; rm -rf "$d"; return 1; }
  printf 'PORT = 80\nHOST = "%s"  # oss-ok: 演练用的假地址\n' "$ip" > "$d/r/net.py"
  ( GIT_CONFIG_GLOBAL=/dev/null git -C "$d/r" -c user.name=t -c user.email=t@t commit -qam exempt )
  gate
  [ "$rc" = 0 ] && printf '%s' "$out" | grep -q '豁免 1 处' \
    || { WHY="the same line with # oss-ok: was not green ($rc): $(printf '%s' "$out" | tr '\n' '|')"; rm -rf "$d"; return 1; }
  SECS=$(since "$t0"); rm -rf "$d"
  WHAT="PR 新增一行私网地址：门禁红，报 文件:行 规则；同一行写上 # oss-ok: <理由> 转绿并计入豁免；oss-scan.yml 每个 PR 都跑、不设路径过滤"
}

# A sandbox repo in the real layout's shape for tokenledger-modules-selftest.sh
# (#4811, #4812): the root, shared/ (every PKGS package) and agent/ (one node
# command), the workflow step that tests agent/ — green as laid out.
# _hub_main <file> <case …> -- <nodeCommands …>: the hub build's main.go
_hub_main() {
  local f=$1 c; shift
  { printf 'package main\n\nfunc main() {\n\tswitch "" {\n'
    while [ $# -gt 0 ] && [ "$1" != -- ]; do printf '\tcase "%s":\n' "$1"; shift; done
    printf '\t}\n}\n\nvar nodeCommands = map[string]bool{\n'
    [ "${1:-}" = -- ] && shift
    for c in "$@"; do printf '\t"%s": true,\n' "$c"; done
    printf '}\n'; } > "$f"
}

_modules_sandbox() {
  local d=$1 p M=github.com/verkyyi/claude-fleet/tokenledger
  mkdir -p "$d/bin" "$d/tokenledger/shared" "$d/tokenledger/agent/cli" "$d/tokenledger/agent/cmd/ccquota" "$d/tokenledger/hub/cmd/ccquota" "$d/tokenledger/e2e"
  cp "$BIN/tokenledger-modules-selftest.sh" "$BIN/tokenledger-split-shared.sh" "$BIN/tokenledger-split-agent.sh" "$BIN/tokenledger-split-hub.sh" "$d/bin/"
  # the hub's module (#4814): shared only
  printf 'module %s/hub\n\ngo 1.25.0\n\nrequire %s/shared v0.0.0\n\nreplace %s/shared => ../shared\n' "$M" "$M" "$M" > "$d/tokenledger/hub/go.mod"
  printf 'go 1.25.0\n\nuse (\n\t./agent\n\t./e2e\n\t./hub\n\t./shared\n)\n' > "$d/tokenledger/go.work"
  printf 'module %s/e2e\n\ngo 1.25.0\n\nreplace %s/agent => ../agent\n\nreplace %s/hub => ../hub\n\nreplace %s/shared => ../shared\n' "$M" "$M" "$M" "$M" > "$d/tokenledger/e2e/go.mod"
  printf 'module %s/shared\n\ngo 1.25.0\n' "$M" > "$d/tokenledger/shared/go.mod"
  # the node's module (#4812): agent/ naming shared/ only, one command
  printf 'module %s/agent\n\ngo 1.25.0\n\nrequire %s/shared v0.0.0\n\nreplace %s/shared => ../shared\n' "$M" "$M" "$M" > "$d/tokenledger/agent/go.mod"
  printf 'package agent\n' > "$d/tokenledger/agent/x.go"
  printf 'package cli\n\nfunc Run(name string) bool {\n\tswitch name {\n\tcase "version":\n\t\treturn true\n\t}\n\treturn false\n}\n' > "$d/tokenledger/agent/cli/run.go"
  printf '# names\nversion\n' > "$d/tokenledger/agent/cmd/ccquota/commands.txt"
  _hub_main "$d/tokenledger/hub/cmd/ccquota/main.go" hub version
  for p in $(sed -n 's/^PKGS="\(.*\)"$/\1/p' "$BIN/tokenledger-split-shared.sh"); do
    mkdir -p "$d/tokenledger/shared/$p"; printf 'package %s\n' "$p" > "$d/tokenledger/shared/$p/x.go"
  done
  mkdir -p "$d/.github/workflows"
  printf 'jobs:\n  test:\n    strategy:\n      matrix:\n        part: [rest, api-1, shared, agent, e2e]\n    steps:\n      - run: cd "$MOD" && go test ./...\n' > "$d/.github/workflows/tokenledger.yml"
}

# ---- go-install-replace (#4811): the developer road built ccquota with `go install
# …/cmd/ccquota@latest`; a replace in the node's go.mod (agent/) makes Go refuse that. The
# modules selftest is copied into a sandbox repo with the real layout's shape and run:
# a planted `go install …@latest` is red, the checkout build the node-join uses is green.
drill_go_install_replace() {
  CAP=60
  local t0 d out rc p M=github.com/verkyyi/claude-fleet/tokenledger
  grep -qE "^replace $M/shared => \.\./shared$" "$BIN/../tokenledger/agent/go.mod" 2>/dev/null \
    || { WHY="tokenledger/agent/go.mod has no replace for shared (the premise of this row)"; return 1; }
  grep -nE "go[[:space:]]+install[[:space:]]+[^ ]*$M/[^ ]*@" "$BIN/fleet-node-join.sh" | grep -vE '^[0-9]+:[[:space:]]*#' \
    && { WHY="fleet-node-join.sh still runs go install …@<v>"; return 1; }
  d=$(mktemp -d "${TMPDIR:-/tmp}/goinst.XXXXXX"); t0=$(now)
  _modules_sandbox "$d"
  printf '#!/bin/sh\n(cd tokenledger/agent && GOWORK=off go build -o x ./hub/cmd/ccquota)\n' > "$d/bin/fleet-x.sh"
  out=$(bash "$d/bin/tokenledger-modules-selftest.sh" --modules 2>&1); rc=$?
  [ "$rc" = 0 ] || { WHY="the sandbox's checkout build was not green ($rc): $(printf '%s' "$out" | grep FAIL | head -2 | tr '\n' '|')"; rm -rf "$d"; return 1; }
  printf '#!/bin/sh\nGOBIN=x go install %s/cmd/ccquota@latest\n' "$M" > "$d/bin/fleet-x.sh"
  out=$(bash "$d/bin/tokenledger-modules-selftest.sh" --modules 2>&1); rc=$?
  [ "$rc" = 1 ] && printf '%s' "$out" | grep -q 'fleet-x.sh:2:.*go install' \
    || { WHY="a planted go install …@latest was not red ($rc): $(printf '%s' "$out" | tail -2 | tr '\n' '|')"; rm -rf "$d"; return 1; }
  SECS=$(since "$t0"); rm -rf "$d"
  WHAT="tokenledger/agent/go.mod 带 replace：bin/ 里一行 go install …/cmd/ccquota@latest 让模块自测红（点名文件:行）；节点开发路改成克隆后 go build，自测绿"
}

# ---- node-command-hub-only (#4812): the node gets its own build (agent/cmd/ccquota,
# no hub code), so a subcommand bin/ runs that lives only in the hub's build is a
# command the machine's binary answers «unknown command». Two ways in: a bin/
# script names a hub-only command; tokenledger.yml loses the agent module's test
# step (root `go list ./...` stops at agent/, the node's tests stop running). The
# modules selftest is run in a sandbox repo for both, red then green.
drill_node_command_hub_only() {
  CAP=60
  local t0 d out rc M=github.com/verkyyi/claude-fleet/tokenledger
  grep -qx 'agent' "$BIN/../tokenledger/agent/cmd/ccquota/commands.txt" 2>/dev/null \
    || { WHY="tokenledger/agent/cmd/ccquota/commands.txt is gone (the premise of this row)"; return 1; }
  d=$(mktemp -d "${TMPDIR:-/tmp}/nodecmd.XXXXXX"); t0=$(now)
  _modules_sandbox "$d"
  out=$(bash "$d/bin/tokenledger-modules-selftest.sh" --modules 2>&1); rc=$?
  [ "$rc" = 0 ] || { WHY="the sandbox was not green as laid out ($rc): $(printf '%s' "$out" | grep FAIL | head -2 | tr '\n' '|')"; rm -rf "$d"; return 1; }
  # a hub-only command, named by a bin/ script
  _hub_main "$d/tokenledger/hub/cmd/ccquota/main.go" hub svc version
  # (spelt through %s so this file itself names no hub command)
  printf '#!/bin/sh\nccquota %s list\n' svc > "$d/bin/fleet-y.sh"
  out=$(bash "$d/bin/tokenledger-modules-selftest.sh" --modules 2>&1); rc=$?
  [ "$rc" = 1 ] && printf '%s' "$out" | grep -q "hub-only ccquota command.*svc" \
    || { WHY="bin/ naming the hub-only svc command was not red ($rc): $(printf '%s' "$out" | tail -2 | tr '\n' '|')"; rm -rf "$d"; return 1; }
  # moved to the node (agent/cli.Run + commands.txt): green again
  _hub_main "$d/tokenledger/hub/cmd/ccquota/main.go" hub version -- svc
  printf 'package cli\n\nfunc Run(name string) bool {\n\tswitch name {\n\tcase "svc":\n\tcase "version":\n\t\treturn true\n\t}\n\treturn false\n}\n' > "$d/tokenledger/agent/cli/run.go"
  printf 'svc\nversion\n' > "$d/tokenledger/agent/cmd/ccquota/commands.txt"
  out=$(bash "$d/bin/tokenledger-modules-selftest.sh" --modules 2>&1); rc=$?
  [ "$rc" = 0 ] || { WHY="the command moved to agent/cli was still red ($rc): $(printf '%s' "$out" | grep FAIL | head -2 | tr '\n' '|')"; rm -rf "$d"; return 1; }
  # the workflow loses the agent module's test step
  printf 'jobs:\n  test:\n    strategy:\n      matrix:\n        part: [rest, api-1, shared, e2e]\n    steps:\n      - run: cd "$MOD" && go test ./...\n' > "$d/.github/workflows/tokenledger.yml"
  out=$(bash "$d/bin/tokenledger-modules-selftest.sh" --modules 2>&1); rc=$?
  [ "$rc" = 1 ] && printf '%s' "$out" | grep -q 'has no part agent' \
    || { WHY="a workflow without the agent module's tests was not red ($rc): $(printf '%s' "$out" | tail -2 | tr '\n' '|')"; rm -rf "$d"; return 1; }
  SECS=$(since "$t0"); rm -rf "$d"
  WHAT="节点单独成块（agent/cmd/ccquota）：bin/ 调一个只在 hub 那份里的 ccquota 子命令 ⇒ 模块自测红并点名；搬进 agent/cli 与 commands.txt 转绿；tokenledger.yml 丢了 agent 模块的 go test ⇒ 红"
}

# ---- hub-test-names-node (#4814): the hub is its own module (tokenledger/hub) and
# names no node package — not even in a test — so a change to the hub alone never
# compiles or runs the node, and the联调 tests (a real node against a real hub)
# are their own block, tokenledger/e2e, reaching the hub through hub/apitest. A
# test that starts a node written into hub/api (the way all of them lived there
# before) is the way back: the modules selftest reds it, named; in e2e/ it is green.
drill_hub_test_names_node() {
  CAP=60
  local t0 d out rc M=github.com/verkyyi/claude-fleet/tokenledger
  [ -f "$BIN/../tokenledger/hub/apitest/apitest.go" ] && [ -f "$BIN/../tokenledger/e2e/go.mod" ] \
    || { WHY="tokenledger/hub/apitest or tokenledger/e2e is gone (the premise of this row)"; return 1; }
  grep -qE "$M/agent" "$BIN/../tokenledger/hub/go.mod" \
    && { WHY="tokenledger/hub/go.mod names the node"; return 1; }
  d=$(mktemp -d "${TMPDIR:-/tmp}/hubnode.XXXXXX"); t0=$(now)
  _modules_sandbox "$d"
  out=$(bash "$d/bin/tokenledger-modules-selftest.sh" --modules 2>&1); rc=$?
  [ "$rc" = 0 ] || { WHY="the sandbox was not green as laid out ($rc): $(printf '%s' "$out" | grep FAIL | head -2 | tr '\n' '|')"; rm -rf "$d"; return 1; }
  # a hub test that starts a node
  mkdir -p "$d/tokenledger/hub/api"
  printf 'package api\n\nimport (\n\t"testing"\n\n\t"%s/agent"\n)\n\nfunc TestNode(t *testing.T) { _ = agent.New }\n' "$M" > "$d/tokenledger/hub/api/node_test.go"
  out=$(bash "$d/bin/tokenledger-modules-selftest.sh" --modules 2>&1); rc=$?
  [ "$rc" = 1 ] && printf '%s' "$out" | grep -q 'hub/ imports outside hub/ and shared/' \
    && printf '%s' "$out" | grep -q 'hub/api/node_test.go' \
    || { WHY="a hub test importing the node was not red, named ($rc): $(printf '%s' "$out" | tail -2 | tr '\n' '|')"; rm -rf "$d"; return 1; }
  # where it belongs: e2e/
  sed 's/^package api$/package e2e/' "$d/tokenledger/hub/api/node_test.go" > "$d/tokenledger/e2e/node_test.go"
  rm -f "$d/tokenledger/hub/api/node_test.go"
  out=$(bash "$d/bin/tokenledger-modules-selftest.sh" --modules 2>&1); rc=$?
  [ "$rc" = 0 ] || { WHY="the test moved to e2e/ was still red ($rc): $(printf '%s' "$out" | grep FAIL | head -2 | tr '\n' '|')"; rm -rf "$d"; return 1; }
  SECS=$(since "$t0"); rm -rf "$d"
  WHAT="hub 单独成块（tokenledger/hub）：hub 里一个测试 import 节点 ⇒ 模块自测红并点名文件；搬进 tokenledger/e2e（经 hub/apitest 进 hub）转绿"
}

# ---- module-split-digest (#4813): the ccquota a release carries is built from the
# node's own module (agent/cmd/ccquota) and stamped with the digest of the NODE's
# source (shared/ + agent/), which the hub's 422, the manifest's ccquota_src and
# fleet-stable.sh's ccquota gate all compare; the whole tokenledger/ (the hub
# image) is a second digest — what the train's hub-deploy decision reads, never
# what the gate holds a ccquota to.
# Before: the dist came from the combined cmd/ccquota and one digest meant both —
# hashing only the node would stop the hub redeploy on a hub-only change, hashing
# everything holds stable on it. A git rig; the stable gate against a file:// hub.
drill_module_split_digest() {
  CAP=30
  local t0 d out rc c1 c2 c3 c4 n1 n2 n3 n4 i1 i2 pins t f
  for t in tokenledger/hub/api/fleet_publish_test.go:TestReleaseSourceIsTheNodes \
           tokenledger/shared/release/srcdigest_test.go:TestImageSourceDigest; do
    f="$ROOT/${t%%:*}"
    grep -q "${t#*:}(" "$f" 2>/dev/null || { WHY="${t#*:} is not in ${t%%:*}"; return 1; }
  done
  # the Dockerfile builds the dist from the agent module
  out=$(awk '/^RUN /{blk=""} {blk=blk $0 "\n"} /\/out\/dist\/ccquota-/{hit=1} !/\\$/{ if (hit) print blk; hit=0; blk="" }' "$ROOT/tokenledger/Dockerfile")
  case "$out" in *'cd agent'*'./cmd/ccquota'*) ;; *) WHY="tokenledger/Dockerfile builds /out/dist/ccquota-* from the combined cmd/ccquota, not the agent module"; return 1 ;; esac
  d=$(mktemp -d "${TMPDIR:-/tmp}/modsplit.XXXXXX"); mkdir -p "$d/shim" "$d/seed" "$d/conf" "$d/hub/v1/fleet/release"
  printf '#!/bin/sh\nprintf "completed success ci\\n"\n' > "$d/shim/gh"; chmod +x "$d/shim/gh"
  ( export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
    export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
    git init -q --bare -b master "$d/origin.git" && git clone -q "$d/origin.git" "$d/seed" 2>/dev/null || exit 1
    s=$d/seed/tokenledger; mkdir -p "$d/seed/bin" "$s/cmd/ccquota" "$s/internal/api" "$s/agent/cmd/ccquota" "$s/shared/release"
    printf '#!/usr/bin/env python3\n' > "$d/seed/bin/fleet-node-update.py"; cp "$ROOT/release.json" "$d/seed/release.json"
    printf 'module x\n' > "$s/go.mod"; printf 'package main\n' > "$s/cmd/ccquota/main.go"; printf 'package api\n' > "$s/internal/api/a.go"
    printf 'module x/agent\n' > "$s/agent/go.mod"; printf 'package main\n' > "$s/agent/cmd/ccquota/main.go"
    printf 'module x/shared\n' > "$s/shared/go.mod"; printf 'package release\n' > "$s/shared/release/r.go"
    c() { git -C "$d/seed" add -A && git -C "$d/seed" commit -qm "$1" && git -C "$d/seed" push -q origin HEAD:master && git -C "$d/seed" rev-parse HEAD > "$d/$2"; }
    c base c1 || exit 1
    printf 'package api\n\nconst HubOnly = 1\n' > "$s/internal/api/a.go"; c hub-only c2 || exit 1
    printf 'package main\n\nconst Node = 1\n' > "$s/agent/cmd/ccquota/main.go"; c node c3 || exit 1
    printf 'package release\n\nconst Shared = 1\n' > "$s/shared/release/r.go"; c shared c4 || exit 1
    git --git-dir="$d/origin.git" update-ref refs/tags/stable "$(cat "$d/c1")" && git clone -q "$d/origin.git" "$d/co" 2>/dev/null
  ) || { WHY="could not build the rig repo"; rm -rf "$d"; return 1; }
  c1=$(cat "$d/c1"); c2=$(cat "$d/c2"); c3=$(cat "$d/c3"); c4=$(cat "$d/c4")
  t0=$(now)
  sd() { python3 "$BIN/fleet-src-digest.py" "$@" 2>/dev/null; }
  n1=$(sd "$d/co" "$c1"); n2=$(sd "$d/co" "$c2"); n3=$(sd "$d/co" "$c3"); n4=$(sd "$d/co" "$c4")
  i1=$(sd --image "$d/co" "$c1"); i2=$(sd --image "$d/co" "$c2")
  [ -n "$n1" ] && [ "$n1" = "$n2" ] || { WHY="a hub-only change (internal/api) moved the node's digest ($n1 → $n2): stable would wait for a hub image the machines never needed"; rm -rf "$d"; return 1; }
  [ -n "$i1" ] && [ -n "$i2" ] && [ "$i1" != "$i2" ] || { WHY="fleet-src-digest.py --image did not see the hub-only change ($i1 / $i2): the train would skip the hub redeploy"; rm -rf "$d"; return 1; }
  [ "$n3" != "$n2" ] && [ "$n4" != "$n3" ] || { WHY="a change to agent/ or shared/ left the node's digest alone"; rm -rf "$d"; return 1; }
  [ "$i1" != "$n1" ] || { WHY="the node digest and the image digest are one value"; rm -rf "$d"; return 1; }
  pins=$(python3 "$BIN/fleet-node-update.py" pinned-artifacts - darwin-arm64 < "$ROOT/release.json" | tr -s ' \n' ' ')
  hub_src() { printf '{"artifacts":[%s],"platforms":["darwin-arm64"],"ccquota_src":"%s"}\n' \
    "$(for n in $pins; do printf '"%s",' "$n"; done | sed 's/,$//')" "$1" > "$d/hub/v1/fleet/release/artifacts"; }
  mv_to() { PATH="$d/shim:$PATH" FLEET_CONF_DIR="$d/conf" XDG_CONFIG_HOME="$d/conf" CCQUOTA_HUB_URL='' FLEET_HUB_URL="file://$d/hub" \
              sh "$BIN/fleet-stable.sh" move "$1" --dir "$d/co" --repo o/r 2>&1; }
  # a hub stamped with the whole tree's digest (the algorithm before the split) is refused
  hub_src "$i2"
  out=$(mv_to "$c2"); rc=$?
  [ "$rc" = 3 ] && case "$out" in *'REFUSED — ccquota:'*) true ;; *) false ;; esac \
    || { WHY="the gate took a hub stamped with the whole-tree digest of the target (exit $rc): $(printf '%s' "$out" | tail -2 | tr '\n' '|')"; rm -rf "$d"; return 1; }
  # the hub's node build is c2's: the node change (c3) is refused, named
  hub_src "$n2"
  out=$(mv_to "$c3"); rc=$?
  [ "$rc" = 3 ] && case "$out" in *'REFUSED — ccquota:'*) true ;; *) false ;; esac \
    || { WHY="moving onto a node change the hub's ccquota lacks exited $rc, want 3 ccquota: $(printf '%s' "$out" | tail -2 | tr '\n' '|')"; rm -rf "$d"; return 1; }
  # redeployed from c4: the node's digest is c4's, the move goes through
  hub_src "$n4"
  out=$(mv_to "$c4") || { WHY="the move once the hub ran the target's node source failed: $(printf '%s' "$out" | tail -2 | tr '\n' '|')"; rm -rf "$d"; return 1; }
  SECS=$(since "$t0")
  [ "$(git --git-dir="$d/origin.git" rev-parse refs/tags/stable)" = "$c4" ] || { WHY="stable is not at the target after the green move"; rm -rf "$d"; return 1; }
  rm -rf "$d"
  WHAT="发布的 ccquota 从 agent 模块编、盖节点源（shared+agent）的摘要：只改 hub 节点摘要不动、--image 照样变（列车照常重部署 hub）；盖整树摘要的入口拒；节点改了而入口没跟上 ⇒ stable 拒挪 ccquota:，跟上后放行"
}

# ---- release-ccquota-from-train: the ccquota-<os>-<arch> a release carries came only
# from the hub image's dist, so a change to the node's Go alone held stable for a hub
# rebuild + redeploy (3.5–7 minutes of the train's critical path) that no machine
# needed. Now the train builds them from TRAIN_SHA (bin/fleet-node-dist.sh) and uploads
# them with the publish (`dist` parts); the hub takes them only when every binary is
# stamped with that commit's node source (422 `ccquota:` naming the file otherwise),
# builds the release from that set alone, and /v1/node/dist follows the stable release.
# No upload ⇒ the image's dist and the old 422 (compat-1v). The Go half is the proof.
drill_release_ccquota_from_train() {
  CAP=240
  local t0 f out rc t tests="TestPublishTakesTheTrainsCCQuota TestReleaseTrainSignedTakesTheTrainsCCQuota TestNodeDistFollowsStable"
  f="$ROOT/tokenledger/hub/api/fleet_publish.go"
  grep -q 'case "dist":' "$f" || { WHY="the publish takes no dist part: a release's ccquota can only be the hub image's"; return 1; }
  grep -q 'distUploadCheck' "$f" || { WHY="the publish does not hold an uploaded ccquota to the commit's node source"; return 1; }
  for t in $tests; do
    grep -rq "^func $t(" "$ROOT/tokenledger/hub/api/" || { WHY="the Go test $t is not in tokenledger/hub/api"; return 1; }
  done
  t0=$(now)
  if [ "${BREAK_GO:-1}" != 0 ] && command -v go >/dev/null 2>&1; then
    out=$(cd "$ROOT/tokenledger/hub" && GOFLAGS='' timeout 200 go test -count=1 -run "^($(printf '%s' "$tests" | tr ' ' '|'))\$" ./api/ 2>&1); rc=$?
    case "$rc:$out" in
      0:*'no tests to run'*) WHY="go test ran none of $tests"; return 1 ;;
      0:*) WHAT="列车上传自己编的 ccquota：入口逐个核对二进制里盖的节点源摘要（错的 422 ccquota: 点名文件），只用上传的那一套建发布版、清单 ccquota_src 照签；训练签名版同样；/v1/node/dist 跟 stable 发布版；不上传仍是镜像 dist + 旧 422（go test）" ;;
      *GOPROXY=off*|*'module lookup disabled'*|*'cannot find module'*|*'missing go.sum entry'*|*'requires go >= '*|*'toolchain not available'*)
         WHAT='入口的 Go 测试在这台没有模块缓存 / 工具链——Go 门跑它们；测试按名核对在' ;;
      *) WHY="the Go half is red: $(printf '%s' "$out" | grep -v '^ok' | head -6 | tr '\n' ' ')"; return 1 ;;
    esac
  else
    WHAT='没有 go：测试按名核对在，Go 门跑它们'
  fi
  SECS=$(since "$t0")
}

# ---- module-skip-wrong (#4815, EPIC #4810 C5): the PR gate runs a Go block only
# when bin/ci-plan.sh's map says the change reaches it, and a skipped check reads
# green in `CI 结论`. A map that forgets a block (here: shared ⇒ hub, no agent, no
# e2e) skips exactly the tests the change can break, and nothing says so. The plan's
# own selftest pins every rule in a sandbox repo: handed the broken copy it reds,
# naming the rule; on ours it is green. The nightly full run is the second net.
drill_module_skip_wrong() {
  CAP=60
  local t0 d out rc
  [ -f "$BIN/ci-plan-selftest.sh" ] || { WHY="no bin/ci-plan-selftest.sh — nothing pins the PR gate's Go map"; return 1; }
  grep -q "shared) for k in shared agent hub e2e" "$BIN/ci-plan.sh" \
    || { WHY="bin/ci-plan.sh's shared rule is not 'all four blocks'"; return 1; }
  d=$(mktemp -d "${TMPDIR:-/tmp}/modskip.XXXXXX"); t0=$(now)
  sed 's/shared) for k in shared agent hub e2e; do/shared) for k in shared hub; do/' "$BIN/ci-plan.sh" > "$d/ci-plan.sh"
  out=$(CI_PLAN_UNDER_TEST="$d/ci-plan.sh" CI_PLAN_LEG=B bash "$BIN/ci-plan-selftest.sh" 2>&1); rc=$?
  [ "$rc" != 0 ] && printf '%s' "$out" | grep -q '^FAIL B shared ⇒ all four' \
    || { WHY="a plan whose shared rule forgot agent + e2e passed the plan selftest (rc $rc)"; rm -rf "$d"; return 1; }
  out=$(CI_PLAN_LEG=B bash "$BIN/ci-plan-selftest.sh" 2>&1) \
    || { WHY="the real plan reds its own selftest: $(printf '%s' "$out" | grep '^FAIL' | head -2 | tr '\n' '|')"; rm -rf "$d"; return 1; }
  SECS=$(since "$t0"); rm -rf "$d"
  WHAT="Go 映射漏一块（shared ⇒ 只剩 hub）：计划自测 B 当场红、点名「shared ⇒ all four」；真计划绿——漏选不会悄悄变成「CI 结论」的绿"
}

# ---- go-shard-drops-test (#4817, EPIC #4810 C7): every api-K part deals the same
# `go test -list` by the cost table and keeps its own share, so the N shares must be
# the whole package. A dealer that drops one test (here: the first, heaviest one goes
# nowhere) leaves it unrun on every PR, and 「CI 结论」 reads green.
drill_go_shard_drops_test() {
  CAP=60
  local t0 d out rc
  [ -f "$BIN/go-test-shard-selftest.sh" ] || { WHY="no bin/go-test-shard-selftest.sh — nothing pins the Go shards' union"; return 1; }
  grep -q 'if (best == k) print \$2' "$BIN/go-test-shard.sh" \
    || { WHY="bin/go-test-shard.sh no longer deals with 'if (best == k) print \$2'"; return 1; }
  d=$(mktemp -d "${TMPDIR:-/tmp}/goshard.XXXXXX"); t0=$(now)
  sed 's/if (best == k) print \$2/if (best == k \&\& NR > 1) print $2/' "$BIN/go-test-shard.sh" > "$d/go-test-shard.sh"
  out=$(GO_SHARD_UNDER_TEST="$d/go-test-shard.sh" bash "$BIN/go-test-shard-selftest.sh" 2>&1); rc=$?
  [ "$rc" != 0 ] && printf '%s' "$out" | grep -q '^FAIL A .*the union is the list' \
    || { WHY="a dealer that drops the heaviest test passed the shard selftest (rc $rc)"; rm -rf "$d"; return 1; }
  out=$(bash "$BIN/go-test-shard-selftest.sh" 2>&1) \
    || { WHY="the real dealer reds its own selftest: $(printf '%s' "$out" | grep '^FAIL' | head -2 | tr '\n' '|')"; rm -rf "$d"; return 1; }
  SECS=$(since "$t0"); rm -rf "$d"
  WHAT="分片发牌丢了最重的测试：分片自测 A 当场红、点名「the union is the list」；真发牌绿——没有哪个测试会悄悄没人跑"
}

# ---- go-shard-parts-short (#4817): ci-plan.sh counts each dealt package's parts off
# the cost table (seconds ÷ 150, 1..12) and lists api-1..N / store-1..M for
# tokenledger.yml; each part deals over the count it is handed. A list one short
# (here: `-lt` for `-le`) leaves the last part's deal unrun on every PR, green.
drill_go_shard_parts_short() {
  CAP=90
  local t0 d out rc
  [ -f "$BIN/ci-plan-selftest.sh" ] || { WHY="no bin/ci-plan-selftest.sh — nothing pins the dealt parts"; return 1; }
  grep -q 'while \[ "\$i" -le "\$2" \]; do out="\$out \\"\$1-\$i' "$BIN/ci-plan.sh" \
    || { WHY="bin/ci-plan.sh's dealt_parts no longer lists 1..n with -le"; return 1; }
  d=$(mktemp -d "${TMPDIR:-/tmp}/goparts.XXXXXX"); t0=$(now)
  sed 's/while \[ "\$i" -le "\$2" \]; do out=/while [ "$i" -lt "$2" ]; do out=/' "$BIN/ci-plan.sh" > "$d/ci-plan.sh"
  out=$(CI_PLAN_UNDER_TEST="$d/ci-plan.sh" CI_PLAN_LEG=G bash "$BIN/ci-plan-selftest.sh" 2>&1); rc=$?
  [ "$rc" != 0 ] && printf '%s' "$out" | grep -q '^FAIL G -race: api-1..N' \
    || { WHY="a plan that lists one dealt part short passed the plan selftest (rc $rc)"; rm -rf "$d"; return 1; }
  out=$(CI_PLAN_LEG=G bash "$BIN/ci-plan-selftest.sh" 2>&1) \
    || { WHY="the real plan reds its own selftest: $(printf '%s' "$out" | grep '^FAIL' | head -2 | tr '\n' '|')"; rm -rf "$d"; return 1; }
  SECS=$(since "$t0"); rm -rf "$d"
  WHAT="计划数出 N 片却只交出 N-1 片：计划自测 G 当场红、点名「api-1..N」；真计划绿——最后一片的测试不会悄悄没人跑"
}

# ---- the train's critical path (issue #4818, EPIC #4810 R1) -----------------------
# A rig repo with the paths the node image key and the node digest read.
train_rig() {   # train_rig <dir>: $1/co, commits named in $1/<name>
  ( export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
    export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
    git init -q -b master "$1/co" || exit 1
    cd "$1/co" || exit 1
    mkdir -p extras/managed-node bin conf/release-keys tokenledger/agent tokenledger/hub tokenledger/shared
    printf 'FROM x\n' > extras/managed-node/Dockerfile; printf 'k\n' > conf/release-keys/root.pub
    printf '{}\n' > release.json; printf 'u\n' > bin/fleet-node-update.py; printf 'o\n' > bin/fleet-other.sh
    printf 'package a\n' > tokenledger/agent/a.go; printf 'package h\n' > tokenledger/hub/h.go
    printf 'package s\n' > tokenledger/shared/s.go
    c() { git add -A && git commit -qm "$1" && git rev-parse HEAD > "../$1"; }
    c base || exit 1
    printf 'o2\n' > bin/fleet-other.sh; c other || exit 1                      # the rest of the release
    printf 'package h // 2\n' > tokenledger/hub/h.go; c hubonly || exit 1     # the hub's own source
    printf 't\n' > bin/fleet-node-update-selftest.sh; c selftest || exit 1    # a selftest
    printf 'u2\n' > bin/fleet-node-update.py; c updater || exit 1             # a root-run program
    printf 'package a // 2\n' > tokenledger/agent/a.go; c agent || exit 1     # the node source
    printf 'FROM y\n' > extras/managed-node/Dockerfile; c recipe || exit 1    # the recipe
    printf '{"claude":"2"}\n' > release.json; c pins || exit 1                # the pins
  )
}

# ---- train-registry-unreachable: the train's steps that talk to the mainland
# registry from GitHub's runners. The drill runs the two steps' OWN text (cut out
# of the workflows) against a fake `docker`: a look that got no answer, a refusal
# or another ref's `not found` builds nothing and is red; only the registry's own
# `ERROR: <ref>: not found` builds; a push that keeps failing is red after 3; a
# copy that hangs is cut at its timeout and tried again; one that never arrives
# is red. No network, no registry.
drill_train_registry_unreachable() {
  CAP=40
  local t0 d root rc tag mode
  root="$BIN/.."; d=$(mktemp -d "${TMPDIR:-/tmp}/trreg.XXXXXX"); t0=$(now)
  mkdir -p "$d/bin"
  step() {   # <workflow> <step name prefix> — the step's `run: |` text
    python3 - "$root/.github/workflows/$1" "$2" <<'PYEOF'
import sys
lines = open(sys.argv[1], encoding='utf-8').read().split('\n')
i = next(n for n, l in enumerate(lines) if l.strip().startswith('- name: ' + sys.argv[2]))
i = next(n for n in range(i, len(lines)) if lines[n].strip() == 'run: |')
pad = len(lines[i]) - len(lines[i].lstrip()) + 2
out = []
for l in lines[i + 1:]:
    if l.strip() and len(l) - len(l.lstrip()) < pad:
        break
    out.append(l[pad:])
print('\n'.join(out))
PYEOF
  }
  # both in release-images.yml since BREAK-IT train-image-holds-lane
  step release-images.yml 'the tools image, pushed when its tag is new' > "$d/tools.sh" && [ -s "$d/tools.sh" ] \
    && step release-images.yml 'Mirror the tag into ACR' > "$d/mirror.sh" && [ -s "$d/mirror.sh" ] \
    || { WHY="could not cut the two steps out of the workflows"; rm -rf "$d"; return 1; }
  grep -q 'timeout -k 5 60 docker buildx imagetools inspect "\$REPO:\$tag" 2>&1 >/dev/null' "$d/tools.sh" \
    && grep -q 'timeout -k 10 360 docker buildx build ' "$d/tools.sh" \
    && grep -q 'timeout -k 15 3060 python3 bin/fleet-registry-copy.py ' "$d/mirror.sh" \
    && grep -q -- '--deadline 3000 --stall 60 --chunk-mib 0[.]5 --jobs 3 ' "$d/mirror.sh" \
    || { WHY="registry call, stall bound, chunk size or mirror deadline differs from the tested transfer budget"; rm -rf "$d"; return 1; }
  # Isolated copy: leave time for setup and an independent digest read after the watchdog.
  awk '/^    name: hub image · ACR$/ { acr=1; next }
       acr && /^    timeout-minutes:/ { seen=($2==60); exit }
       acr && /^  [a-zA-Z0-9_-]+:/ { exit }
       END { exit !seen }' "$root/.github/workflows/release-images.yml" \
    || { WHY="the ACR job must fit the 51-minute watchdog and independent digest check"; rm -rf "$d"; return 1; }
  # the copy itself (layer by layer, resumable) is bin/fleet-registry-copy-selftest.py's;
  # here the step around it: its exits read right, its result held to ECR's digest
  sed -i.bak -e 's/timeout -k 15 3060 /timeout -k 1 2 /' -e 's#python3 bin/fleet-registry-copy.py#"$FAKE/bin/copy"#' "$d/mirror.sh"
  cat > "$d/bin/copy" <<'SH'
#!/bin/bash
echo "copy $*" >> "$FAKE/calls"
case "$(cat "$FAKE/push")" in
  hang) exec /bin/sleep 30 ;;
  deadline) echo "fleet-registry-copy: blob aaaaaaaaaaaa (120.0 MiB): the deadline passed at 40.0 MiB" >&2; exit 3 ;;
  fail) echo "fleet-registry-copy: blob aaaaaaaaaaaa (120.0 MiB): gave up at 40.0 MiB after 8 resumes — the destination side stalled last" >&2; exit 1 ;;
esac
echo "done: registry.invalid/ns/img:prod-abc1234 = sha256:x · 120.0 MiB moved of 130.0 in 42.0s"
SH
  cat > "$d/bin/docker" <<'SH'
#!/bin/bash
echo "$*" >> "$FAKE/calls"
case "$*" in
  *'imagetools inspect'*'--format'*) echo "{\"digest\":\"$FAKE_DIGEST\"}"; exit 0 ;;
  *'imagetools inspect'*'--raw'*) echo '{}'; exit 0 ;;
  *'imagetools inspect'*)
    case "$(cat "$FAKE/mode")" in
      there) exit 0 ;;
      absent) echo "ERROR: $REPO:$FAKE_TAG: not found" >&2; exit 1 ;;
      net) echo 'ERROR: failed to do request: Head "https://registry.invalid/v2/x/manifests/t": dial tcp: i/o timeout' >&2; exit 1 ;;
      denied) echo 'ERROR: pull access denied, repository does not exist or may require authorization: server message: insufficient_scope: authorization failed' >&2; exit 1 ;;
      other) echo 'ERROR: registry.invalid/other:tag: not found' >&2; exit 1 ;;
      flaky) [ "$(grep -c . "$FAKE/calls")" -ge 3 ] && exit 0; echo 'ERROR: failed to do request: EOF' >&2; exit 1 ;;
    esac ;;
  *'buildx build'*) [ "$(cat "$FAKE/push")" != fail ] || exit 1; exit 0 ;;
  *'imagetools create'*)
    case "$(cat "$FAKE/push")" in
      fail) exit 1 ;;
      hang) [ "$(grep -c 'imagetools create' "$FAKE/calls")" -ge 2 ] && exit 0; exec /bin/sleep 30 ;;
    esac; exit 0 ;;
esac
SH
  printf '#!/bin/bash\nexit 0\n' > "$d/bin/sleep"
  # macOS has no coreutils `timeout` (the steps run on ubuntu-24.04 only): the drill's own
  # (coreutils' own exit on a cut: 124)
  command -v timeout >/dev/null 2>&1 || printf '%s\n' '#!/bin/bash' '[ "$1" != -k ] || shift 2' 'exec perl -e '"'"'$t=shift; $p=fork; if(!$p){exec @ARGV or exit 127} $SIG{ALRM}=sub{kill "TERM",$p; waitpid $p,0; exit 124}; alarm $t; waitpid $p,0; exit($?>>8)'"'"' "$@"' > "$d/bin/timeout"
  chmod +x "$d/bin/"*
  tag=$(bash "$root/extras/managed-node/tools-tag.sh") || { WHY="tools-tag.sh named no tag"; rm -rf "$d"; return 1; }
  tools() {   # <look> [push] — the tools step; sets rc
    echo "$1" > "$d/mode"; echo "${2:-ok}" > "$d/push"; : > "$d/calls"; : > "$d/out"
    (cd "$root" && FAKE="$d" FAKE_TAG="$tag" FAKE_DIGEST=sha256:feed REPO=registry.invalid/ns/node PATH="$d/bin:$PATH" \
      GITHUB_OUTPUT="$d/out" GITHUB_STEP_SUMMARY="$d/sum" bash -e "$d/tools.sh" > "$d/log" 2>&1); rc=$?
  }
  n() { grep -c -- "$1" "$d/calls"; }
  for mode in net denied other; do
    tools "$mode"
    [ "$rc" -ne 0 ] && [ "$(n 'buildx build')" = 0 ] && [ "$(n 'imagetools inspect')" = 3 ] && grep -q '::error::node tools: the registry could not be reached' "$d/log" \
      || { WHY="a look that was not answered ($mode) was read as «the tag is new»: exit $rc, $(n 'buildx build') builds, $(n 'imagetools inspect') looks"; rm -rf "$d"; return 1; }
  done
  tools there
  [ "$rc" = 0 ] && [ "$(n 'buildx build')" = 0 ] && grep -q "^tag=$tag\$" "$d/out" && grep -q '^digest=sha256:feed$' "$d/out" \
    || { WHY="a tag that is there: exit $rc, $(n 'buildx build') builds"; rm -rf "$d"; return 1; }
  tools flaky
  [ "$rc" = 0 ] && [ "$(n 'buildx build')" = 0 ] || { WHY="a look answered on its third try: exit $rc, $(n 'buildx build') builds"; rm -rf "$d"; return 1; }
  tools absent
  [ "$rc" = 0 ] && [ "$(n 'buildx build')" = 1 ] && grep -q '^digest=sha256:feed$' "$d/out" \
    || { WHY="the registry's own not-found did not build once: exit $rc, $(n 'buildx build') builds"; rm -rf "$d"; return 1; }
  tools absent fail
  [ "$rc" -ne 0 ] && [ "$(n 'buildx build')" = 3 ] && [ ! -s "$d/out" ] \
    || { WHY="a push that never lands: exit $rc after $(n 'buildx build') tries (want red after 3, no digest out)"; rm -rf "$d"; return 1; }
  mirror() {   # <copy: ok|hang|deadline|fail> — the mirror step; sets rc
    echo "$1" > "$d/push"; : > "$d/calls"
    (FAKE="$d" FAKE_DIGEST="${2:-sha256:$A64}" PATH="$d/bin:$PATH" GITHUB_STEP_SUMMARY="$d/sum" RUNNER_TEMP="$d" ACR_REPO=registry.invalid/ns/img \
      PUSH_REPO=ecr.invalid/img TAG=prod-abc1234 DIGEST="sha256:$A64" bash -e "$d/mirror.sh" > "$d/log" 2>&1); rc=$?
  }
  local A64=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  mirror hang
  [ "$rc" -ne 0 ] && [ "$(n 'copy ')" = 1 ] && grep -q '::error::HUB_MIRROR_ACR: .* did not finish in 50 min (exit 124)' "$d/log" \
    || { WHY="a copy that hangs was not cut and said: exit $rc, $(n 'copy ') runs: $(tail -n 2 "$d/log" | tr '\n' ' ')"; rm -rf "$d"; return 1; }
  mirror deadline
  [ "$rc" -ne 0 ] && grep -q '::error::HUB_MIRROR_ACR: .* did not finish in 50 min (exit 3)' "$d/log" \
    || { WHY="a copy past its deadline is not red as such: exit $rc"; rm -rf "$d"; return 1; }
  mirror fail
  [ "$rc" -ne 0 ] && grep -q '::error::HUB_MIRROR_ACR: copy .* failed (exit 1): .*destination side stalled' "$d/log" \
    || { WHY="a copy that never arrives is not red with the copier's reason: exit $rc: $(tail -n 2 "$d/log" | tr '\n' ' ')"; rm -rf "$d"; return 1; }
  mirror ok "sha256:${A64//a/b}"
  [ "$rc" -ne 0 ] && grep -q "::error::HUB_MIRROR_ACR: .* answers 'sha256:b" "$d/log" \
    || { WHY="a copy holding another digest passed (exit $rc)"; rm -rf "$d"; return 1; }
  mirror ok
  [ "$rc" = 0 ] && grep -q '120.0 MiB moved of 130.0 in 42.0s' "$d/sum" \
    || { WHY="a good copy is not green with its time on the summary: exit $rc: $(tail -n 2 "$d/log" | tr '\n' ' ')"; rm -rf "$d"; return 1; }
  SECS=$(since "$t0"); rm -rf "$d"
  WHAT="仓库不应答：查询没得到回答（超时 / 拒绝 / 别的 ref 的 not found）不当成「tag 是新的」，不构建不推送、报红说仓库够不着；只有仓库自己的 not found 才构建；推送 3 次不成报红；复制按层续传（bin/fleet-registry-copy.py），卡住 / 过 50 分钟 / 放弃都报红并说哪一层、哪一侧；digest 不一致照旧红"
}

# The node image is reused when its key is stable's (#4818): a key that misses
# what runs on a fresh pod before its first update ships a stale boot as "the
# image of TRAIN_SHA". Only the release's other files may leave the key alone.
drill_train_node_image_stale() {
  CAP=30
  local t0 d k wf prev c
  wf="$BIN/../.github/workflows/release-images.yml"   # out of the train's lane (train-image-holds-lane)
  sed -n '/^  node-tools:/,/^  node-image:/p' "$wf" | grep -q 'bash bin/fleet-node-image-key.sh . "$TRAIN_SHA"' \
    && sed -n '/^  node-tools:/,/^  node-image:/p' "$wf" | grep -q 'bash bin/fleet-node-image-key.sh . "$STABLE_SHA"' \
    && sed -n '/^  node-tools:/,/^  node-image:/p' "$wf" | grep -q 'imagetools inspect "$REPO:$STABLE_SHA"' \
    || { WHY="node tools does not hold TRAIN_SHA's image key to stable's before reusing stable's image"; return 1; }
  sed -n '/^  node-image:/,$p' "$wf" | grep -A2 'name: build and push (train-build.sh)' | grep -q "if: needs.node-tools.outputs.reuse == ''" \
    || { WHY="node image builds even when stable's image is reused (or never builds)"; return 1; }
  d=$(mktemp -d "${TMPDIR:-/tmp}/nikey.XXXXXX"); t0=$(now)
  train_rig "$d" || { WHY="could not build the rig repo"; rm -rf "$d"; return 1; }
  key() { bash "$BIN/fleet-node-image-key.sh" "$d/co" "$(cat "$d/$1")"; }
  prev=$(key base) || { WHY="no key for the rig's first commit"; rm -rf "$d"; return 1; }
  # a person's pod is image-owned (no updater): ANY change to the release changes the key (task APVZ)
  [ "$(key base)" = "$prev" ] || { WHY="the same commit got two keys — a re-run train would not reuse"; rm -rf "$d"; return 1; }
  for c in other hubonly selftest updater agent recipe pins; do
    k=$(key "$c"); [ -n "$k" ] && [ "$k" != "$prev" ] || { WHY="a change to the $c left the image key alone — stable's stale image would be reused"; rm -rf "$d"; return 1; }
    prev=$k
  done
  bash "$BIN/fleet-node-image-key.sh" "$d/co" nope >/dev/null 2>&1 && { WHY="an unreadable commit got a key"; rm -rf "$d"; return 1; }
  SECS=$(since "$t0"); rm -rf "$d"
  WHAT="节点镜像键：人的 pod 不自更新（镜像即运行时），发布里任何改动（别的文件、hub 源、自测、更新器、节点源、配方、钉住的工具）⇒ 键变、发布后重新构建；同一提交重跑 ⇒ 键不变、复用；读不到提交 ⇒ 没有键、不复用"
}

# The node image's downloads (BREAK-IT train-hub-slow): two trains sat out the
# 45-minute job timeout on a hub serving 50 KB/s — no bound, no progress line,
# one hub only — and held the train lane. Fake hubs on 127.0.0.1 that trickle
# bytes: a hub alone too slow must be given up within the bound with an error
# naming it and its rate; a slow hub (all of it) and a hub slow only for the
# release are passed over for the next one, which builds.
drill_train_hub_slow() {
  CAP=60
  local t0 d wf node rc out p ok hub_pids='' m f slow slowrel fast
  wf="$BIN/../.github/workflows/release-images.yml"   # out of the train's lane (train-image-holds-lane)
  node=$(sed -n '/^  node-image:/,/^  [a-z][a-z-]*:$/p' "$wf")
  printf '%s\n' "$node" | grep -q '^    timeout-minutes: 20$' \
    || { WHY="node image's timeout-minutes is not 20: one hang holds the next release's image that long"; return 1; }
  printf '%s\n' "$node" | grep -qF 'train-build.sh "$HUB_INTERNAL_URL $FLEET_HUB_URL $HUB_URLS"' \
    && printf '%s\n' "$node" | grep -qF "HUB_INTERNAL_URL: \${{ vars.FLEET_HUB_TARGET != 'aws-k3s' && vars.HUB_INTERNAL_URL || '' }}" \
    || { WHY="node image does not hand train-build.sh the in-cluster hub, the train's hub and every public name, in that order"; return 1; }
  d=$(mktemp -d "${TMPDIR:-/tmp}/hubslow.XXXXXX"); t0=$(now)
  # the scripts under test, in a rig with a pinned root of the drill's own
  mkdir -p "$d/rig/extras" "$d/rig/conf/release-keys" "$d/rig/bin" "$d/fakebin"
  cp -R "$BIN/../extras/managed-node" "$d/rig/extras/managed-node" && cp "$BIN/fleet-release-verify.py" "$d/rig/bin/" \
    || { WHY="could not build the rig"; rm -rf "$d"; return 1; }
  # the release's ccquota-linux-amd64: a fake whose `release fetch` takes /big from its hub
  cat > "$d/ccquota" <<'CCQ'
#!/bin/bash
[ "$1" = version ] && { echo "ccquota fake"; exit 0; }
[ "$1 $2" = "release fetch" ] || exit 2
case " $* " in *" -h "*) echo '  -progress FILE'; exit 0 ;; esac
hub=''; prev=''; for a in "$@"; do [ "$prev" = --hub ] && hub=$a; prev=$a; done
dest=${@: -1}; mkdir -p "$dest.dl"
echo "  big: from $hub" >&2
curl -fsS -o "$dest.dl/big.part" "$hub/big" & c=$!
trap 'kill $c 2>/dev/null; exit 143' TERM
wait $c || exit 1
mkdir -p "$dest/.release/artifacts"
cat > "$dest/release.json" <<'J'
{"components": {"ccquota": {"artifact": "ccquota-{os}-{arch}"},
 "claude": {"version": "2", "artifact": "claude-{version}-{os}-{arch}"},
 "codex": {"version": "9", "artifact": "codex-{version}-{os}-{arch}",
           "helpers": {"codex-code-mode-host": "codex-code-mode-host-{version}-{os}-{arch}"}},
 "tmux": {"version": "3", "artifact": "tmux-{version}-{os}-{arch}"}}}
J
for n in ccquota-linux-amd64 claude-2-linux-amd64 codex-9-linux-amd64 codex-code-mode-host-9-linux-amd64 tmux-3-linux-amd64; do
  echo x > "$dest/.release/artifacts/$n"
done
echo "release fake: 5 artifacts"
CCQ
  head -c 200000 /dev/zero >> "$d/ccquota"   # ~200 KB: a slow hub takes ~100 s at its 2 KB/s
  head -c 400000 /dev/zero > "$d/big"
  cat > "$d/fakebin/buildctl" <<'BCTL'
#!/bin/bash
m=''; p=''; for a in "$@"; do [ "$p" = --metadata-file ] && m=$a; p=$a; done
[ -z "$m" ] || printf '{"containerimage.digest": "sha256:%s"}' "$(printf 'b%.0s' $(seq 64))" > "$m"
BCTL
  # docker buildx (TRAIN_BUILD_WITH=buildx — the AWS node image on GitHub's runner): argv logged
  cat > "$d/fakebin/docker" <<'DKR'
#!/bin/bash
printf '%s\n' "$*" >> "$FAKE_DOCKER_LOG"
m=''; p=''; for a in "$@"; do [ "$p" = --metadata-file ] && m=$a; p=$a; done
[ -z "$m" ] || printf '{"containerimage.digest": "sha256:%s"}' "$(printf 'c%.0s' $(seq 64))" > "$m"
DKR
  chmod +x "$d/fakebin/buildctl" "$d/fakebin/docker"
  # sign the release with the drill's own root
  SHA_T=$(printf 'c%.0s' $(seq 40))
  python3 -I - "$BIN/fleet-release-verify.py" "$d" "$SHA_T" <<'PY' || { WHY="could not sign the drill's release"; rm -rf "$d"; return 1; }
import base64, hashlib, importlib.util, json, sys
spec = importlib.util.spec_from_file_location("rv", sys.argv[1]); rv = importlib.util.module_from_spec(spec); spec.loader.exec_module(rv)
d, sha = sys.argv[2], sys.argv[3]
seed = hashlib.sha256(b"train-hub-slow").digest()
open(d + "/rig/conf/release-keys/root.pub", "w").write(rv.key_line(rv.pub_of(seed)) + "\n")
cq = open(d + "/ccquota", "rb").read()
m = json.dumps({"schema": 1, "sha": sha, "seq": 7, "artifacts": [
    {"name": "ccquota-linux-amd64", "sha256": hashlib.sha256(cq).hexdigest(), "size": len(cq)}]}).encode()
open(d + "/manifest.json", "wb").write(m)
open(d + "/manifest.sig", "w").write(base64.b64encode(rv.sign(seed, m)).decode())
PY
  # the fake hub: <mode> slow = every byte at 2 KB/s · slowrel = only the release (/big) · fast
  cat > "$d/hub.py" <<'PY'
import http.server, os, signal, sys, time
d, mode = sys.argv[1], sys.argv[2]
signal.alarm(170)   # never outlives the drill
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        open(os.path.join(d, mode + ".log"), "a").write(self.path + "\n")
        hdr = {}
        if self.path.endswith("/artifacts/ccquota-linux-amd64"): body = open(os.path.join(d, "ccquota"), "rb").read()
        elif self.path == "/big": body = open(os.path.join(d, "big"), "rb").read()
        elif self.path.startswith("/v1/fleet/release/"):
            body = open(os.path.join(d, "manifest.json"), "rb").read()
            hdr["X-Ccquota-Release-Signature"] = open(os.path.join(d, "manifest.sig")).read()
        else: self.send_response(404); self.end_headers(); return
        self.send_response(200); self.send_header("Content-Length", str(len(body)))
        for k, v in hdr.items(): self.send_header(k, v)
        self.end_headers()
        slow = mode == "slow" or (mode == "slowrel" and self.path == "/big")
        try:
            if not slow: self.wfile.write(body); return
            for i in range(0, len(body), 1024):
                self.wfile.write(body[i:i + 1024]); self.wfile.flush(); time.sleep(0.5)
        except (BrokenPipeError, ConnectionResetError): pass
http.server.ThreadingHTTPServer.daemon_threads = True
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
open(os.path.join(d, mode + ".port"), "w").write(str(s.server_address[1]))
s.serve_forever()
PY
  for m in slow slowrel fast; do python3 -I "$d/hub.py" "$d" "$m" & hub_pids="$hub_pids $!"; done
  for _ in $(seq 50); do [ -s "$d/slow.port" ] && [ -s "$d/slowrel.port" ] && [ -s "$d/fast.port" ] && break; sleep 0.1; done
  slow="http://127.0.0.1:$(cat "$d/slow.port")" slowrel="http://127.0.0.1:$(cat "$d/slowrel.port")" fast="http://127.0.0.1:$(cat "$d/fast.port")"
  # tb <secs> <hubs>: train-build.sh in the rig, killed at <secs> (an unbounded one would hang)
  tb() {
    ( exec env -u GITHUB_OUTPUT PATH="$d/fakebin:$PATH" GITHUB_ACTIONS=true BUILDKIT_HOST=tcp://127.0.0.1:1 \
        FLEET_TRAIN_FETCH_SECS=60 FLEET_TRAIN_FETCH_CONNECT=3 FLEET_TRAIN_FETCH_FLOOR=20000 FLEET_TRAIN_FETCH_FLOOR_SECS=2 \
        FLEET_IMAGE_FETCH_TICK=1 bash "$d/rig/extras/managed-node/train-build.sh" "$2" "$SHA_T" r.example/node r.example/node@sha256:t \
        > "$d/out" 2>&1 ) & p=$!
    ok=0; for _ in $(seq $(($1 * 10))); do kill -0 "$p" 2>/dev/null || { ok=1; break; }; sleep 0.1; done
    [ "$ok" = 1 ] || kill "$p" 2>/dev/null
    wait "$p"; rc=$?; out=$(cat "$d/out")
  }
  stop() { pkill -f "$d/rig/" 2>/dev/null; for p in $hub_pids; do kill "$p" 2>/dev/null; done; rm -rf "$d"; }
  # 1. the slow hub alone: given up within the bound, red naming it and its rate
  tb 25 "$slow"
  [ "$ok" = 1 ] || { WHY="train-build.sh did not give up on a 2 KB/s hub within 25s (no bound): $(printf '%s' "$out" | tail -n 3 | tr '\n' '|')"; stop; return 1; }
  [ "$rc" = 1 ] && printf '%s\n' "$out" | grep '^::error::' | grep -F "$slow" | grep -Eq '[0-9] [KM]B/s' \
    || { WHY="a hub too slow was not red with an ::error:: naming it and its rate ($rc): $(printf '%s' "$out" | tr '\n' '|')"; stop; return 1; }
  # 2. slow · slow for the release · fast: passed over, built from the third
  rm -f "$d"/*.log
  tb 40 "$slow $slowrel $fast"
  [ "$ok" = 1 ] && [ "$rc" = 0 ] && printf '%s\n' "$out" | grep -q '^image=r.example/node:' \
    || { WHY="train-build.sh did not fall back past the slow hubs and build ($rc, done=$ok): $(printf '%s' "$out" | tail -n 8 | tr '\n' '|')"; stop; return 1; }
  printf '%s\n' "$out" | grep -qF "ccquota-linux-amd64 from $slowrel: " \
    && printf '%s\n' "$out" | grep -qF "prepare-image.sh: $slowrel: too slow" \
    && printf '%s\n' "$out" | grep -qF "release $SHA_T from $fast in" \
    || { WHY="the fallback did not say which hub carried what, at what rate: $(printf '%s' "$out" | tr '\n' '|')"; stop; return 1; }
  ! grep -qx /big "$d/slow.log" 2>/dev/null && grep -qx /big "$d/slowrel.log" && grep -qx /big "$d/fast.log" \
    || { WHY="a hub dropped for ccquota was asked for the release again, or the release hubs were not asked in order"; stop; return 1; }
  # 3. the AWS node image on GitHub's runner (train-image-holds-lane): buildx, no buildkitd
  ( exec env -u GITHUB_OUTPUT -u BUILDKIT_HOST PATH="$d/fakebin:$PATH" GITHUB_ACTIONS=true TRAIN_BUILD_WITH=buildx \
      FAKE_DOCKER_LOG="$d/docker.log" FLEET_TRAIN_FETCH_SECS=60 FLEET_TRAIN_FETCH_CONNECT=3 FLEET_IMAGE_FETCH_TICK=1 \
      bash "$d/rig/extras/managed-node/train-build.sh" "$fast" "$SHA_T" ecr.example/node tools > "$d/out" 2>&1 ); rc=$?
  out=$(cat "$d/out")
  [ "$rc" = 0 ] && printf '%s\n' "$out" | grep -q "^digest=sha256:c" \
    && grep -q "^buildx build .*--platform linux/amd64.*--build-arg TOOLS=tools.*--tag ecr.example/node:$SHA_T --push.*--cache-to type=registry,ref=ecr.example/node:buildcache,mode=max,image-manifest=true" "$d/docker.log" \
    || { WHY="train-build.sh with TRAIN_BUILD_WITH=buildx did not build and push through docker buildx ($rc): $(printf '%s' "$out" | tail -n 4 | tr '\n' '|') $(cat "$d/docker.log" 2>/dev/null)"; stop; return 1; }
  SECS=$(since "$t0"); stop
  WHAT="节点镜像取发布包：每次下载有连接超时、速度下限（低于下限持续一段时间即放弃）和总时限，每个制品打出来自哪个入口、多大、多久、多快；只有一个慢入口 ⇒ 时限内放弃、::error:: 写明入口与速率；慢入口、只有发布包慢的入口依次跳过，换下一个入口照样构建（作业时限 20 分钟，不再占住列车 45 分钟）"
}

# The release staged on the running hub while a new one is built (#4818): right
# only when that hub's ccquota is already TRAIN_SHA's — the node source unchanged.
# Staged across a node change, the release would carry the old ccquota and the
# move's ccquota gate would red the train.
drill_train_stage_node_changed() {
  CAP=30
  local t0 d out wf nd
  wf="$BIN/../.github/workflows/release-train.yml"
  sed -n '/^  release-stage:/,/^  release:/p' "$wf" | grep -q "needs.hub-plan.outputs.deploy == 'false' || needs.hub-plan.outputs.node == 'same'" \
    || { WHY="发布包 is not gated on the hub's node source being TRAIN_SHA's"; return 1; }
  sed -n '/^  hub:/,/^  hub-build:/p' "$wf" | grep -q 'needs: \[.*release-stage' \
    || { WHY="the hub deploy does not wait for a stage made on the hub it replaces"; return 1; }
  d=$(mktemp -d "${TMPDIR:-/tmp}/stnode.XXXXXX"); t0=$(now); mkdir -p "$d/hub"
  train_rig "$d" || { WHY="could not build the rig repo"; rm -rf "$d"; return 1; }
  node() { printf '{"commit":"%s"}\n' "$(cat "$d/$1")" > "$d/hub/version"
    out=$(env -u RELEASE_TRAIN_HUB GITHUB_OUTPUT='' bash "$BIN/fleet-train-hub.sh" "$(cat "$d/$2")" --dir "$d/co" --hub "file://$d/hub" --timeout 5 2>&1)
    nd=$(printf '%s\n' "$out" | sed -n 's/^node=//p' | head -1); }
  # a hub-only change: the hub redeploys, its ccquota is TRAIN_SHA's ⇒ same
  node other hubonly
  [ "$nd" = same ] && printf '%s' "$out" | grep -q '^deploy=true$' \
    || { WHY="a hub-only change did not read node=same with a deploy: $(printf '%s' "$out" | tr '\n' '|')"; rm -rf "$d"; return 1; }
  # the node source changed ⇒ changed, never staged on the old hub
  node updater agent
  [ "$nd" = changed ] \
    || { WHY="a node source change did not read node=changed: $(printf '%s' "$out" | tr '\n' '|')"; rm -rf "$d"; return 1; }
  SECS=$(since "$t0"); rm -rf "$d"
  WHAT="入口要重部署但只改了 hub 自己的源：node=same、发布包照样在测试旁暂存，release 只签名；节点源变了：node=changed、不在旧入口上暂存（否则带着旧 ccquota 被挪动门打红）；部署等暂存做完"
}

# ---- node-only-change-skips-hub: a train that changed only tokenledger/agent rebuilt
# and redeployed the hub (3.5–7 minutes on the critical path) for the dist its image
# carried. Now the train builds the ccquota (node dist) and uploads it with the
# publish; hub plan, told the train brings one (--node-dist) by a hub that takes it
# (dist_upload), compares the hub's own source (fleet-src-digest.py --hub) — agent/
# alone skips the hub, hub/ or shared/ still deploy it first. An older hub, or no
# --node-dist: the image's digest, as before. The doctor's hub-image row judges a hub
# left behind that way by the same rule (fleet-train-hub.sh --same): SAMESRC, not BEHIND.
drill_node_only_change_skips_hub() {
  CAP=60
  local t0 d wf out rc dep dist j
  wf="$BIN/../.github/workflows/release-train.yml"
  j=$(sed -n '/^  node-dist:/,/^  [a-z][a-z-]*:$/p' "$wf")
  printf '%s' "$j" | grep -q 'bin/fleet-node-dist.sh "$TRAIN_SHA"' \
    || { WHY="release-train.yml has no node-dist job building TRAIN_SHA's ccquota"; return 1; }
  sed -n '/^  hub-plan:/,/^  hub:/p' "$wf" | grep -q 'fleet-train-hub.sh "$SHA" .*--node-dist' \
    || { WHY="hub plan does not tell fleet-train-hub.sh that the train brings its own ccquota (--node-dist)"; return 1; }
  sed -n '/^  release-stage:/,/^  release:/p' "$wf" | grep -q "needs.hub-plan.outputs.dist == 'upload'" \
    || { WHY="发布包 does not stage over a node change when the train uploads its ccquota"; return 1; }
  sed -n '/^  release:/,/^  ledger:/p' "$wf" | grep -q 'fleet-release-publish.sh "$TRAIN_SHA" .*--dist' \
    && sed -n '/^  release:/,/^  ledger:/p' "$wf" | grep -q 'fleet-stable.sh move "$TRAIN_SHA" .*--dist' \
    || { WHY="release does not publish (or move) with the train's own ccquota (--dist)"; return 1; }
  d=$(mktemp -d "${TMPDIR:-/tmp}/nodeskip.XXXXXX"); t0=$(now); mkdir -p "$d/hub/v1/fleet/release"
  train_rig "$d" || { WHY="could not build the rig repo"; rm -rf "$d"; return 1; }
  ( cd "$d/co" && export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
    printf 'package s // 2\n' > tokenledger/shared/s.go && git add -A && git commit -qm shared && git rev-parse HEAD > ../shared ) \
    || { WHY="could not commit the shared change"; rm -rf "$d"; return 1; }
  upload() { printf '{"artifacts":["ccquota-darwin-arm64"],"ccquota_src":"x","dist_upload":%s}\n' "$1" > "$d/hub/v1/fleet/release/artifacts"; }
  plan() {   # <live> <train> [--node-dist]
    printf '{"commit":"%s"}\n' "$(cat "$d/$1")" > "$d/hub/version"
    out=$(env -u RELEASE_TRAIN_HUB GITHUB_OUTPUT='' bash "$BIN/fleet-train-hub.sh" "$(cat "$d/$2")" --dir "$d/co" --hub "file://$d/hub" --timeout 5 ${3:+"$3"} 2>&1); rc=$?
    dep=$(printf '%s\n' "$out" | sed -n 's/^deploy=//p' | head -1); dist=$(printf '%s\n' "$out" | sed -n 's/^dist=//p' | head -1); }
  fail() { WHY="$1: $rc $(printf '%s' "$out" | tr '\n' '|')"; rm -rf "$d"; return 1; }
  # the hub takes the train's ccquota and the train brings one: agent/ alone skips the hub
  upload true; plan updater agent --node-dist
  [ "$rc" = 0 ] && [ "$dep" = false ] && [ "$dist" = upload ] || { fail "a node-only change still redeployed the hub"; return 1; }
  # the hub's own source, or shared/ (the hub builds it too): deployed first, as before
  plan other hubonly --node-dist
  [ "$rc" = 0 ] && [ "$dep" = true ] || { fail "a hub change was not deployed"; return 1; }
  plan agent shared --node-dist
  [ "$rc" = 0 ] && [ "$dep" = true ] || { fail "a shared/ change was not deployed"; return 1; }
  # no --node-dist (the train brings none): the image's dist is the release's — deployed
  plan updater agent
  [ "$rc" = 0 ] && [ "$dep" = true ] && [ "$dist" = image ] || { fail "a node change with no train build skipped the hub"; return 1; }
  # an older hub (no dist_upload): it would 422 the upload's set away — deployed
  upload false; plan updater agent --node-dist
  [ "$rc" = 0 ] && [ "$dep" = true ] && [ "$dist" = image ] || { fail "a hub that takes no upload was skipped"; return 1; }
  # one rule for "the hub is stable's source": --same, and the doctor's row reads it
  upload true
  bash "$BIN/fleet-train-hub.sh" --same "$(cat "$d/updater")" "$(cat "$d/agent")" --dir "$d/co" --digest hub >/dev/null 2>&1 \
    || { WHY="--same: a hub behind only by agent/ is not stable's hub source"; rm -rf "$d"; return 1; }
  ! bash "$BIN/fleet-train-hub.sh" --same "$(cat "$d/other")" "$(cat "$d/hubonly")" --dir "$d/co" --digest hub >/dev/null 2>&1 \
    || { WHY="--same: a hub behind a hub/ change read as the same source"; rm -rf "$d"; return 1; }
  git -C "$d/co" tag -f stable "$(cat "$d/agent")" >/dev/null 2>&1
  printf '{"commit":"%.7s","version":"prod-%.7s"}\n' "$(cat "$d/updater")" "$(cat "$d/updater")" > "$d/hub/version"
  printf '{"sha":"%s","ccquota_src":"y"}\n' "$(cat "$d/agent")" > "$d/hub/v1/fleet/release/stable"
  out=$(sh "$BIN/fleet-hub-image.sh" --dir "$d/co" --remote "$d/co" --hub "file://$d/hub" 2>&1)
  printf '%s\n' "$out" | grep -q '^verdict: *SAMESRC$' && printf '%s\n' "$out" | grep -q '^source: *TRAIN$' \
    || { WHY="fleet-hub-image.sh: a hub left behind by a node-only release is not SAMESRC / TRAIN: $(printf '%s' "$out" | tr '\n' '|')"; rm -rf "$d"; return 1; }
  grep -q 'SAMESRC)' "$BIN/fleet-doctor.sh" || { WHY="fleet-doctor.sh's hub-image row does not know SAMESRC (it would read as unknown)"; rm -rf "$d"; return 1; }
  git -C "$d/co" tag -f stable "$(cat "$d/hubonly")" >/dev/null 2>&1
  printf '{"commit":"%.7s","version":"prod-%.7s"}\n' "$(cat "$d/other")" "$(cat "$d/other")" > "$d/hub/version"
  out=$(sh "$BIN/fleet-hub-image.sh" --dir "$d/co" --remote "$d/co" --hub "file://$d/hub" 2>&1)
  printf '%s\n' "$out" | grep -q '^verdict: *BEHIND$' \
    || { WHY="fleet-hub-image.sh: a hub behind a hub/ change no longer reads BEHIND: $(printf '%s' "$out" | tr '\n' '|')"; rm -rf "$d"; return 1; }
  rm -rf "$d"
  # gate 8 of the move: the target's OWN release decides once it is published —
  # its ccquota_src and (with --dist) its every ccquota-* = the train's build
  local c1 c2 n2 pins
  d=$(mktemp -d "${TMPDIR:-/tmp}/nodeskip8.XXXXXX"); mkdir -p "$d/shim" "$d/seed" "$d/conf" "$d/hub/v1/fleet/release" "$d/dist"
  printf '#!/bin/sh\nprintf "completed success ci\\n"\n' > "$d/shim/gh"; chmod +x "$d/shim/gh"
  ( export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
    export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
    git init -q --bare -b master "$d/origin.git" && git clone -q "$d/origin.git" "$d/seed" 2>/dev/null || exit 1
    s=$d/seed/tokenledger; mkdir -p "$d/seed/bin" "$s/agent/cmd/ccquota" "$s/shared/release"
    printf '#!/usr/bin/env python3\n' > "$d/seed/bin/fleet-node-update.py"; cp "$ROOT/release.json" "$d/seed/release.json"
    printf 'module x/agent\n' > "$s/agent/go.mod"; printf 'package main\n' > "$s/agent/cmd/ccquota/main.go"
    printf 'module x/shared\n' > "$s/shared/go.mod"
    git -C "$d/seed" add -A && git -C "$d/seed" commit -qm base && git -C "$d/seed" rev-parse HEAD > "$d/c1" || exit 1
    printf 'package main\n\nconst Node = 2\n' > "$s/agent/cmd/ccquota/main.go"
    git -C "$d/seed" commit -qam node && git -C "$d/seed" rev-parse HEAD > "$d/c2" && git -C "$d/seed" push -q origin HEAD:master || exit 1
    git --git-dir="$d/origin.git" update-ref refs/tags/stable "$(cat "$d/c1")" && git clone -q "$d/origin.git" "$d/co" 2>/dev/null
  ) || { WHY="could not build the move rig"; rm -rf "$d"; return 1; }
  c1=$(cat "$d/c1"); c2=$(cat "$d/c2"); n2=$(python3 "$BIN/fleet-src-digest.py" "$d/co" "$c2")
  pins=$(python3 "$BIN/fleet-node-update.py" pinned-artifacts - darwin-arm64 < "$ROOT/release.json" | tr -s ' \n' ' ')
  # the hub's image is c1's (its /artifacts names c1's node source) and it takes uploads
  printf '{"artifacts":[%s],"platforms":["darwin-arm64"],"ccquota_src":"%s","dist_upload":true}\n' \
    "$(for n in $pins; do printf '"%s",' "$n"; done | sed 's/,$//')" "$(python3 "$BIN/fleet-src-digest.py" "$d/co" "$c1")" > "$d/hub/v1/fleet/release/artifacts"
  printf 'ELF src %s\n' "$n2" > "$d/dist/ccquota-darwin-arm64"
  rel() {   # <ccquota_src> <a file: the release's ccquota bytes>
    python3 -c 'import hashlib,json,sys; b=open(sys.argv[3],"rb").read()
print(json.dumps({"sha": sys.argv[1], "ccquota_src": sys.argv[2], "artifacts": [{"name": "ccquota-darwin-arm64", "sha256": hashlib.sha256(b).hexdigest(), "size": len(b)}]}))' \
      "$c2" "$1" "$2" > "$d/hub/v1/fleet/release/$c2"; }
  mv8() { out=$(PATH="$d/shim:$PATH" FLEET_CONF_DIR="$d/conf" XDG_CONFIG_HOME="$d/conf" CCQUOTA_HUB_URL='' FLEET_HUB_URL="file://$d/hub" \
              sh "$BIN/fleet-stable.sh" move "$c2" --dir "$d/co" --repo o/r --dry-run "$@" 2>&1); rc=$?; }
  # the release of c2 signed with c1's source: refused
  rel "$(python3 "$BIN/fleet-src-digest.py" "$d/co" "$c1")" "$d/dist/ccquota-darwin-arm64"; mv8 --dist "$d/dist"
  [ "$rc" = 3 ] && printf '%s' "$out" | grep -q 'REFUSED — ccquota:' || { fail "gate 8 took a release signed with another node source"; return 1; }
  # c2's source but not the train's bytes (the image's, say): refused with --dist
  printf 'an image binary\n' > "$d/image.bin"; rel "$n2" "$d/image.bin"; mv8 --dist "$d/dist"
  [ "$rc" = 3 ] && printf '%s' "$out" | grep -q "not the train's build" || { fail "gate 8 took a release whose ccquota is not the train's build"; return 1; }
  # the train's build: passes, though the hub image is c1's
  rel "$n2" "$d/dist/ccquota-darwin-arm64"; mv8 --dist "$d/dist"
  [ "$rc" = 0 ] && printf '%s' "$out" | grep -q "carries the train's own build" || { fail "gate 8 refused the train's own build over an older hub image"; return 1; }
  # not published yet (a hand move publishes after it): the hub takes uploads ⇒ said, passes
  rm -f "$d/hub/v1/fleet/release/$c2"; mv8
  [ "$rc" = 0 ] && printf '%s' "$out" | grep -q "takes the train's own build (dist_upload)" || { fail "gate 8 on an unpublished target over an upload-taking hub"; return 1; }
  SECS=$(since "$t0"); rm -rf "$d"
  WHAT="列车自己编 ccquota（node dist）并随发布上传；入口收上传且列车带了（--node-dist）⇒ hub plan 比入口源（--hub）：只改 agent/ 不部署入口，改 hub/ 或 shared/ 照旧先部署；旧入口或没带 ⇒ 比镜像源照旧部署；入口落在只差节点改动的旧提交上，hub-image 行报 SAMESRC（--same 一条判法）、source TRAIN"
}

# No runner for a shard that would run nothing (#4818): skipping the Linux half is
# right only when the plan priced the selection at 0 tests after the PRs' proof — a
# plan that could not price ('?') or any drill still runs it, and the verdict reads
# a skip as green only with 0 tests, so a skipped half can never ship untested work.
drill_train_all_proven_skips() {
  CAP=30
  local t0 wf j
  wf="$BIN/../.github/workflows/release-train.yml"; t0=$(now)
  j=$(sed -n '/^  linux:/,/^  linux-rescue-plan:/p' "$wf")
  printf '%s' "$j" | grep -q "needs.plan.outputs.linux_tests != '0' || needs.board.outputs.drill == 'true' || needs.board.outputs.flaky_drill != ''" \
    || { WHY="the Linux half is not skipped only on linux_tests 0 (or skipped on a drill)"; return 1; }
  sed -n '/^  plan:/,/^  linux-pick:/p' "$wf" | grep -q 'linux_tests: ${{ steps.plan.outputs.linux_tests }}' \
    || { WHY="plan does not hand linux_tests on"; return 1; }
  sed -n '/^  train:/,/^  hub-plan:/p' "$wf" | grep -q 'elif \[ "$LINUX" = skipped \] && \[ "$TESTS" = 0 \]; then' \
    || { WHY="the verdict reads a skipped Linux half as green without checking it priced 0 tests"; return 1; }
  sed -n '/^  fail-fast:/,/^  gate:/p' "$wf" | grep -q "\[ \"\$LINUX_TESTS\" != 0 \] || set -- --deadline \"\$d\" --need 'precheck'" \
    || { WHY="红灯即停 would wait its whole deadline for Linux shards that are never started"; return 1; }
  # the plan's own word for "nothing left": every selected test proven ⇒ tests=0
  grep -q 'echo "plan tests=0 total=0 shards=$shard_n heaviest=0"' "$BIN/run-selftests.sh" \
    || { WHY="run-selftests.sh --plan no longer says tests=0 when every test is proven"; return 1; }
  SECS=$(since "$t0")
  WHAT="选中的测试全部已由 PR 证明（plan tests=0）：Linux 分片不起 runner，train 只在 0 个测试时把跳过算绿，红灯即停不等分片；估不出价（?）或演练照常跑"
}

# ---- release-bad-spreads (#4915, EPIC #4810 S3): each machine switched and rolled
# back only itself (`.prev`) — the hub and every other machine stayed on a version
# whose doctor FAILs; nothing took a whole version back, and nobody was told. Now
# the hub hands a new stable to fleet.release_canary first (the rest are handed the
# old one until it commits, or 2 minutes; a canary rollback blocks the sha) and the
# train's `next` starts release-watch.yml, whose watcher rolls the whole version
# back (one revert commit = a new seq: 「只向前」 holds) and says so. The drill runs
# the watcher against a fake hub on 127.0.0.1 and the rollback in sandbox repos.
drill_release_bad_spreads() {
  CAP=90
  local t0 out wf rw
  wf="$BIN/../.github/workflows/release-train.yml"; rw="$BIN/../.github/workflows/release-watch.yml"
  [ -f "$BIN/fleet-release-watch.py" ] || { WHY="no bin/fleet-release-watch.py: nothing watches a release"; return 1; }
  grep -q 'gh workflow run release-watch.yml' "$wf" || { WHY="the train never starts release-watch.yml after a move"; return 1; }
  grep -q 'fleet-release-watch.py watch' "$rw" 2>/dev/null || { WHY="no release-watch.yml running the watcher"; return 1; }
  grep -q 'followerStable' "$BIN/../tokenledger/hub/api/version.go" \
    && grep -q 'forMachine(nc.hostname())' "$BIN/../tokenledger/hub/api/fleet_release_push.go" \
    || { WHY="the hub hands every follower the new stable at once (no canary gate on /version and the push)"; return 1; }
  grep -q '"?machine="' "$BIN/fleet-node-update.py" || { WHY="the updater never says which machine asks — the canary cannot be told apart"; return 1; }
  t0=$(now)
  out=$(bash "$BIN/fleet-release-watch-selftest.sh" 2>&1) || { WHY="the watcher: $(printf '%s' "$out" | grep '^FAIL' | head -2 | tr '\n' '|')"; return 1; }
  out=$(bash "$BIN/fleet-release-rollback-selftest.sh" 2>&1) || { WHY="the whole-version rollback: $(printf '%s' "$out" | grep '^FAIL' | head -2 | tr '\n' '|')"; return 1; }
  SECS=$(since "$t0")
  WHAT="坏版本：金丝雀先拿、拒了其余不换（入口 fleet.release_canary）；发布后入口 5xx / 机器回滚 / 金丝雀拦住 / healthz 连挂 ⇒ release-watch 一次整版回退（--since 上一版，一个新提交）+ 入口回镜像 + 列车补发 + 通知；已回退不重复，回退失败通知请手动"
}

# ---- ci-ack-pr-fork (#4821, EPIC #4810 C18): the PR gate's heavy checks moved onto
# fleet-ack, a set that took no pull request at all (#3144). GitHub hands a job to
# whatever runner carries its label — a fork's PR can name `fleet-ack` too — so the
# job gate is still the rule: with CI_GATE_PR_WORKFLOWS set it admits a
# pull_request whose event says the head is THIS repo (not a fork), its base
# master, its workflow one listed, its author no bot; anything else, or no event
# file to read, refuses. Unset (our Macs, an older scale set) ⇒ no PR, as before.
drill_ci_ack_pr_fork() {
  CAP=30
  local t0 d rc out k
  d=$(mktemp -d "${TMPDIR:-/tmp}/ack-pr.XXXXXX"); t0=$(now)
  ev() { printf '{"pull_request":{"head":{"repo":{"full_name":"%s","fork":%s}},"base":{"ref":"%s"},"user":{"login":"%s"}}}' "$1" "$2" "$3" "$4" > "$d/$5.json"; }
  ev o/r false master alice own;  ev evil/r true master evil fork
  ev o/r true master alice flagged; ev o/r false release alice base
  ev o/r false master 'dependabot[bot]' bot
  gate() {  # <event file|-> [VAR=value …]
    local f=$1; shift
    env -i PATH=/usr/bin:/bin CI_GATE_REPO=o/r CI_GATE_WORKFLOWS='release-train.yml' \
      CI_GATE_PR_WORKFLOWS='ci.yml' GITHUB_REPOSITORY=o/r GITHUB_EVENT_NAME=pull_request \
      GITHUB_REF=refs/pull/7/merge GITHUB_HEAD_REF=issue-7 GITHUB_BASE_REF=master GITHUB_ACTOR=alice \
      GITHUB_WORKFLOW_REF=o/r/.github/workflows/ci.yml@refs/pull/7/merge \
      ${f:+GITHUB_EVENT_PATH=$d/$f.json} "$@" /bin/bash "$BIN/fleet-ci-job-gate.sh" 2>&1
  }
  out=$(gate own); rc=$?
  [ "$rc" = 0 ] || { WHY="this repo's own PR of ci.yml was refused: $out"; rm -rf "$d"; return 1; }
  for k in fork flagged base bot; do
    out=$(gate "$k"); rc=$?
    [ "$rc" = 1 ] || { WHY="($k) a PR the gate must refuse ran (exit $rc): $out"; rm -rf "$d"; return 1; }
  done
  for k in 'GITHUB_WORKFLOW_REF=o/r/.github/workflows/selftests.yml@refs/pull/7/merge' \
           'GITHUB_REF=refs/heads/issue-7' 'GITHUB_EVENT_NAME=pull_request_target' \
           'GITHUB_EVENT_PATH=/nonexistent' 'CI_GATE_PR_WORKFLOWS=' 'GITHUB_REPOSITORY=evil/r' \
           'GITHUB_ACTOR=dependabot[bot]'; do
    out=$(gate own "$k"); rc=$?
    [ "$rc" = 1 ] || { WHY="($k) a PR the gate must refuse ran (exit $rc): $out"; rm -rf "$d"; return 1; }
  done
  out=$(gate ''); rc=$?
  [ "$rc" = 1 ] || { WHY="a PR with no event file ran: $out"; rm -rf "$d"; return 1; }
  # the train's master push still runs with the PR list set
  out=$(env -i PATH=/usr/bin:/bin CI_GATE_REPO=o/r CI_GATE_WORKFLOWS='release-train.yml' CI_GATE_PR_WORKFLOWS='ci.yml' \
        GITHUB_REPOSITORY=o/r GITHUB_EVENT_NAME=push GITHUB_REF=refs/heads/master \
        GITHUB_WORKFLOW_REF=o/r/.github/workflows/release-train.yml@refs/heads/master /bin/bash "$BIN/fleet-ci-job-gate.sh" 2>&1) \
    || { WHY="the train's push was refused once the PR list is set: $out"; rm -rf "$d"; return 1; }
  grep -q 'CI_GATE_PR_WORKFLOWS' "$BIN/../deploy/k8s/runners/fleet-ack.example.yaml" \
    || { WHY="the scale set's shape never names CI_GATE_PR_WORKFLOWS"; rm -rf "$d"; return 1; }
  SECS=$(since "$t0"); rm -rf "$d"
  WHAT="fleet-ack 收 PR 后：只收本仓库分支、base master、CI_GATE_PR_WORKFLOWS 里的 workflow、非机器人的 PR；fork / 机器人 / 别的 workflow / 没有事件文件一步不跑；不设名单照旧一个 PR 都不收"
}

# ---- pr-ack-down (#4821): the PR gate cannot read the runner list (the runner app's
# key is master-only, environment fleet-ack-probe), and a job labelled fleet-ack
# while the set is gone waits a day. So fleet-ack-status.yml (schedule, master) asks
# the list every 10 minutes and leaves its answer in the Actions cache; the gate's
# plan (fleet-train-runner.sh pr-pick) sends a PR's heavy checks to fleet-ack only on
# a fresh «up» for THIS repo's own branch — old, missing, down or a fork ⇒ ubuntu-24.04.
drill_pr_ack_down() {
  CAP=30
  local t0 d out c ci wf st
  ci="$BIN/../.github/workflows/ci.yml"; wf="$BIN/../.github/workflows/tokenledger.yml"
  st="$BIN/../.github/workflows/fleet-ack-status.yml"
  grep -q 'fleet-train-runner.sh pr-pick' "$ci" || { WHY="ci.yml's plan never picks the PR's runner"; return 1; }
  grep -q 'head.repo.fork' "$ci" || { WHY="ci.yml's pick is not told the PR is a fork's"; return 1; }
  grep -q 'fleet-ack-status-' "$ci" && grep -q 'fleet-ack-status-' "$st" 2>/dev/null \
    || { WHY="no fleet-ack-status.yml leaving the cluster's last word where ci.yml reads it"; return 1; }
  grep -q "runs-on: \${{ startsWith(inputs.runs_on, '\[') && fromJSON(inputs.runs_on) || 'ubuntu-24.04' }}" "$wf" \
    || { WHY="tokenledger.yml's jobs do not fall back to ubuntu-24.04 without a pick"; return 1; }
  d=$(mktemp -d "${TMPDIR:-/tmp}/pr-ack.XXXXXX"); t0=$(now)
  printf 'ts=%s\nlinux_where=fleet-ack\nlinux_why=fleet-ack: 2 online (0 busy)\n' "$(date +%s)" > "$d/up"
  printf 'ts=%s\nlinux_where=fleet-ack\nlinux_why=fleet-ack: 2 online (0 busy)\n' "$(( $(date +%s) - 7200 ))" > "$d/old"
  printf 'ts=%s\nlinux_where=github\nlinux_why=no fleet-ack runner online (0 registered)\n' "$(date +%s)" > "$d/down"
  pick() { GITHUB_OUTPUT="$d/out" GITHUB_REPOSITORY=o/r bash "$BIN/fleet-train-runner.sh" pr-pick "$@" 2>/dev/null; }
  out=$(FLEET_PR_RUNNER='' pick --status "$d/up" --head-repo o/r --fork false)
  case "$out" in *'pr_runs_on=ubuntu-24.04'*'pr_where=github'*) ;;
    *) WHY="the variable empty, the pick was not ubuntu-24.04: $out"; rm -rf "$d"; return 1 ;; esac
  out=$(FLEET_PR_RUNNER=fleet-ack pick --status "$d/up" --head-repo o/r --fork false)
  case "$out" in *'pr_runs_on=["fleet-ack"]'*'pr_where=fleet-ack'*) ;;
    *) WHY="a fresh «up», this repo's branch: the pick was not fleet-ack: $out"; rm -rf "$d"; return 1 ;; esac
  for c in old down missing fork flagged bot actor; do
    case "$c" in
      bot)     out=$(FLEET_PR_RUNNER=fleet-ack pick --status "$d/up" --head-repo o/r --fork false --author 'dependabot[bot]' --actor someone) ;;
      actor)   out=$(FLEET_PR_RUNNER=fleet-ack pick --status "$d/up" --head-repo o/r --fork false --author someone --actor 'github-actions[bot]') ;;
      old)     out=$(FLEET_PR_RUNNER=fleet-ack pick --status "$d/old" --head-repo o/r --fork false) ;;
      down)    out=$(FLEET_PR_RUNNER=fleet-ack pick --status "$d/down" --head-repo o/r --fork false) ;;
      missing) out=$(FLEET_PR_RUNNER=fleet-ack pick --status "$d/none" --head-repo o/r --fork false) ;;
      fork)    out=$(FLEET_PR_RUNNER=fleet-ack pick --status "$d/up" --head-repo evil/r --fork true) ;;
      flagged) out=$(FLEET_PR_RUNNER=fleet-ack pick --status "$d/up" --head-repo o/r --fork true) ;;
    esac
    case "$out" in *'pr_runs_on=ubuntu-24.04'*'pr_where=github'*) ;;
      *) WHY="($c) the PR's checks were not sent to ubuntu-24.04: $out"; rm -rf "$d"; return 1 ;; esac
  done
  grep -q '^pr_runs_on=' "$d/out" || { WHY="the pick wrote nothing to GITHUB_OUTPUT"; rm -rf "$d"; return 1; }
  SECS=$(since "$t0"); rm -rf "$d"
  grep -q -- '--author "$PR_AUTHOR" --actor "$GITHUB_ACTOR"' "$ci" || { WHY="ci.yml's pick is not told the PR's author and actor"; return 1; }
  WHAT="PR 的重检查：集群最近一句是「在」且不超过 30 分钟、本仓库分支、非机器人 ⇒ fleet-ack；过期 / 没有 / 不在 / fork / 机器人 ⇒ ubuntu-24.04；变量空什么都不读"
}

# ---- pr-ack-status-starved: FLEET_PR_RUNNER=fleet-ack was set, yet every PR ran on
# GitHub's runners — «集群的最近状态已过 35459s > 1800s». fleet-ack-status.yml's
# `*/10` schedule is best-effort on GitHub and fired about twice a day (30 runs in
# 15 days), so the word was always stale. Now the probe also runs on every CI
# request (workflow_run, this repo's own branches) and each release train's pick
# leaves the same word in the cache, in exactly the format pr-pick reads.
drill_pr_ack_status_starved() {
  CAP=30
  local t0 d out st rt ci
  st="$BIN/../.github/workflows/fleet-ack-status.yml"; rt="$BIN/../.github/workflows/release-train.yml"
  ci="$BIN/../.github/workflows/ci.yml"
  grep -q '^name: CI$' "$ci" || { WHY="ci.yml is no longer named CI — fleet-ack-status.yml's workflow_run names it"; return 1; }
  awk '/^on:/{o=1; next} o && /^[^ #]/{o=0} o' "$st" | tr -d ' ' | tr '\n' ' ' \
    | grep -q 'workflow_run: workflows:\[CI\] types:\[requested\]' \
    || { WHY="fleet-ack-status.yml asks only on its schedule (no workflow_run of CI, requested)"; return 1; }
  grep -q 'github.event.workflow_run.head_repository.full_name == github.repository' "$st" \
    || { WHY="fleet-ack-status.yml asks for a fork's PR too"; return 1; }
  sed -n '/^  linux-pick:/,/^  [a-z][a-z-]*:$/p' "$rt" | grep -q 'key: fleet-ack-status-' \
    || { WHY="the release train's pick leaves the PR gate no word (no fleet-ack-status- cache)"; return 1; }
  grep -q 'fleet-train-runner.sh pick 2> pick.err | tee pick.out' "$rt" \
    || { WHY="the train's pick output is not kept for the PR gate's word"; return 1; }
  d=$(mktemp -d "${TMPDIR:-/tmp}/pr-ack-starved.XXXXXX"); t0=$(now)
  printf '{"runners":[{"name":"fleet-ack-abc-runner-1","status":"online","busy":false,"labels":[]}]}' > "$d/runners.json"
  # the word as the train leaves it: ts + pick's own stdout
  { echo "ts=$(date +%s)"; FLEET_TRAIN_RUNNER=fleet-ack GITHUB_OUTPUT='' bash "$BIN/fleet-train-runner.sh" pick --runners-file "$d/runners.json" 2>/dev/null; } > "$d/word"
  out=$(GITHUB_OUTPUT='' GITHUB_REPOSITORY=o/r FLEET_PR_RUNNER=fleet-ack bash "$BIN/fleet-train-runner.sh" pr-pick \
          --status "$d/word" --head-repo o/r --fork false --base master 2>/dev/null)
  case "$out" in *'pr_runs_on=["fleet-ack"]'*) ;;
    *) WHY="a fresh word in the train's format was not read as «up»: $out"; rm -rf "$d"; return 1 ;; esac
  SECS=$(since "$t0"); rm -rf "$d"
  WHAT="集群最近一句不再只靠 GitHub 尽力而为的定时（一天约两次）：每次 PR 门请求（本仓库分支）和每趟列车的 pick 都留一份，格式 pr-pick 读得懂"
}

# ---- pr-ack-blobless-checkout: #5950 made the shards' GitHub checkout blobless
# (`filter: blob:none`) and fixed the cluster's word, so this repo's PRs reached
# fleet-ack for the first time in weeks. A blobless clone fetches the work tree's
# files a SECOND time, inside `git checkout`, and actions/checkout retries only
# the fetch: 26 of 35 shards there died on «could not fetch <blob> from promisor
# remote» (GitHub unreachable from Shenzhen for a moment). The lint: in a job whose
# runs-on is not a literal GitHub-hosted label (an expression, a label of ours) and
# in every composite action, a checkout `filter:` is only ever
# `${{ runner.environment == 'github-hosted' && '<f>' || '' }}`, and a `--filter=`
# in a run step fetches only the in-cluster mirror ("$MIRROR"). Files it reads:
# selftests-shards.yml tokenledger.yml hub-deploy.yml ci-runner-image.yml ci.yml.
# The drill shows the mechanism on file:// too, and that the lint reds the old line.
ack_blobless_lint() {   # <workflows dir> <actions dir> — prints one line per offence
  python3 - "$1" "$2" <<'PYEOF'
import os, re, sys
wf_dir, act_dir = sys.argv[1], sys.argv[2]
HOSTED = re.compile(r"^['\"]?(ubuntu|macos|windows)-[A-Za-z0-9.\-]+['\"]?$")
GATED = re.compile(r"^\$\{\{\s*runner\.environment\s*==\s*'github-hosted'\s*&&\s*'[^']+'\s*\|\|\s*''\s*\}\}$")
def val(l):
    v = l.split(':', 1)[1].strip()
    return re.sub(r"\s+#.*$", "", v) if not v.startswith('${{') else v
def scan(path, lines, where):
    for n, l in lines:
        s = l.strip()
        if s.startswith('#'):
            continue
        if re.match(r"^filter\s*:", s) and not GATED.match(val(s)):
            print("%s:%d %s: checkout `%s` on a runner that may be ours" % (path, n, where, s))
        elif re.search(r"--filter[= ]", s) and '"$MIRROR"' not in s:
            print("%s:%d %s: `%s` fetches GitHub partially on a runner that may be ours" % (path, n, where, s[:120]))
for f in sorted(os.listdir(wf_dir)):
    if not f.endswith(('.yml', '.yaml')):
        continue
    p = os.path.join(wf_dir, f)
    lines = open(p, encoding='utf-8').read().split('\n')
    try:
        j = next(i for i, l in enumerate(lines) if l.rstrip() == 'jobs:')
    except StopIteration:
        continue
    jobs, cur = {}, None
    for i in range(j + 1, len(lines)):
        l = lines[i]
        if l and not l.startswith(' ') and not l.startswith('#'):
            break
        m = re.match(r"^  ([A-Za-z0-9_\-]+):\s*$", l)
        if m:
            cur = m.group(1); jobs[cur] = []
        elif cur:
            jobs[cur].append((i + 1, l))
    for job, body in jobs.items():
        ro = [val(l.strip()) for _, l in body if re.match(r"^    runs-on\s*:", l)]
        if not ro:
            continue   # a call of a reusable workflow: its own jobs are scanned in its file
        if HOSTED.match(ro[0]):
            continue
        scan(f, body, "job %s (runs-on %s)" % (job, ro[0][:60]))
if os.path.isdir(act_dir):
    for a in sorted(os.listdir(act_dir)):
        for name in ('action.yml', 'action.yaml'):
            p = os.path.join(act_dir, a, name)
            if os.path.exists(p):
                body = list(enumerate(open(p, encoding='utf-8').read().split('\n'), 1))
                scan("actions/%s/%s" % (a, name), body, "composite action (any runner)")
PYEOF
}

drill_pr_ack_blobless_checkout() {
  CAP=30
  local t0 d out realgit sha1
  t0=$(now); d=$(mktemp -d "${TMPDIR:-/tmp}/ackblob.XXXXXX")
  # 1) the tree as it is: no offence
  out=$(ack_blobless_lint "$BIN/../.github/workflows" "$BIN/../.github/actions")
  [ -z "$out" ] || { WHY="a partial clone on a runner that may be fleet-ack: $out"; rm -rf "$d"; return 1; }
  grep -q "filter: \${{ runner.environment == 'github-hosted' && 'blob:none' || '' }}" "$BIN/../.github/workflows/selftests-shards.yml" \
    || { WHY="the shards' GitHub checkout is no longer blobless on GitHub's runners (#5950's win lost)"; rm -rf "$d"; return 1; }
  # 2) the lint reds #5950's line, the wrong-order expression, and a GitHub --filter;
  #    a literal GitHub-hosted job (ci.yml's plan) stays blobless with no word
  mkdir -p "$d/wf" "$d/act"
  printf '%s\n' 'on: push' 'jobs:' '  shard:' "    runs-on: \${{ inputs.runs_on }}" '    steps:' \
    '      - uses: actions/checkout@v4' '        with:' '          filter: blob:none' > "$d/wf/a.yml"
  printf '%s\n' 'on: push' 'jobs:' '  shard:' '    runs-on: fleet-ack' '    steps:' \
    '      - uses: actions/checkout@v4' '        with:' "          filter: \${{ runner.environment == 'github-hosted' && '' || 'blob:none' }}" > "$d/wf/b.yml"
  printf '%s\n' 'on: push' 'jobs:' '  t:' "    runs-on: [\"fleet-ack\"]" '    steps:' \
    '      - run: git fetch --filter=blob:none origin master' \
    '      - run: timeout 9 git fetch -q --filter=blob:none "$MIRROR" master' > "$d/wf/c.yml"
  printf '%s\n' 'on: push' 'jobs:' '  plan:' '    runs-on: ubuntu-24.04' '    steps:' \
    '      - uses: actions/checkout@v4' '        with:' '          filter: blob:none' > "$d/wf/d.yml"
  out=$(ack_blobless_lint "$d/wf" "$d/act")
  [ "$(printf '%s\n' "$out" | grep -c .)" = 3 ] && printf '%s' "$out" | grep -q '^a.yml:8 ' \
    && printf '%s' "$out" | grep -q '^b.yml:8 ' && printf '%s' "$out" | grep -q '^c.yml:6 ' \
    || { WHY="the lint did not red exactly #5950's line, the wrong order and a GitHub --filter (mirror and ubuntu exempt): $out"; rm -rf "$d"; return 1; }
  # 3) why: a blobless clone needs its remote again in `git checkout`; a full one does not
  realgit=$(command -v git)
  ( export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
    export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
    git init -q -b master "$d/src" && cd "$d/src" || exit 1
    echo one > f && git add f && git commit -qm one && git rev-parse HEAD > "$d/sha1"
    echo two > f && git commit -qam two || exit 1
    git clone -q --bare "$d/src" "$d/gh.git" && git -C "$d/gh.git" config uploadpack.allowFilter true || exit 1
    git clone -q --no-checkout --filter=blob:none "file://$d/gh.git" "$d/blobless" || exit 1
    git clone -q --no-checkout "file://$d/gh.git" "$d/full" || exit 1
    mv "$d/gh.git" "$d/gh-away.git"   # GitHub unreachable for a moment
  ) >/dev/null 2>&1 || { WHY="could not build the drill's repos"; rm -rf "$d"; return 1; }
  sha1=$(cat "$d/sha1")
  if GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null "$realgit" -C "$d/blobless" checkout -q --detach "$sha1" >/dev/null 2>&1; then
    WHY="a blobless clone checked out with its remote gone — the drill no longer shows the failure"; rm -rf "$d"; return 1
  fi
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null "$realgit" -C "$d/full" checkout -q --detach "$sha1" >/dev/null 2>&1 \
    || { WHY="a full clone could not check out with the remote gone"; rm -rf "$d"; return 1; }
  SECS=$(since "$t0"); rm -rf "$d"
  WHAT="可能落在自家 runner（fleet-ack）上的 job 与组合 action 里不做 GitHub 的 partial clone：签出的 filter 只在 runner.environment == github-hosted 时生效，run 里的 --filter 只拉集群镜像；blobless 克隆在 git checkout 时还要回远端取文件，远端一断就 promisor 红，全量克隆不会"
}

# ---- pr-ack-github-fetch: about half of all GitHub fetches from the Shenzhen
# cluster fail, retried or not (2026-12-13: tokenledger 42/80 jobs red on a plain
# shallow checkout, selftest shards 26/35). On a runner of ours a PR job now takes
# master and its history from the in-cluster mirror (blobless, the mirror is the
# promisor), and the commit under test too: the mirror sweeps every open PR's
# refs/pull/*/merge, and github.sha is that merge commit, asked for by its id every
# 5 s for up to 5 min (MIRROR_POLLS / MIRROR_WAIT_SECS); only a mirror that stays
# late sends the job to GitHub for that one commit, retried with backoff. A mirror
# that fails or a GitHub that never answers leaves the workspace empty for the full
# GitHub checkout. The drill holds every copy of the step in lockstep (the 5-min
# wait included), then runs its OWN
# text on file:// repos: healthy (the mirror has it), the mirror late by two
# polls, the mirror never + GitHub flaky twice, both gone, the mirror gone, and a
# commit already on the mirror's master.
ack_co_steps() {   # <workflow file> — every copy of the step's run text, NUL-separated
  python3 - "$BIN/../.github/workflows/$1" <<'PYEOF'
import sys
lines = open(sys.argv[1], encoding='utf-8').read().split('\n')
for i, l in enumerate(lines):
    if not l.strip().startswith('- name: PR checkout on a runner of ours'):
        continue
    r = next(n for n in range(i, len(lines)) if lines[n].strip() == 'run: |')
    pad = len(lines[r]) - len(lines[r].lstrip()) + 2
    out = []
    for x in lines[r + 1:]:
        if x.strip() and len(x) - len(x.lstrip()) < pad:
            break
        out.append(x[pad:])
    head = '\n'.join(lines[i:r])
    nxt = '\n'.join(lines[r + len(out) + 1:r + len(out) + 4])
    ok = ("runner.environment != 'github-hosted'" in head and 'id: ackco' in head
          and "MIRROR_WAIT_SECS: '300'" in head and "MIRROR_POLLS: '60'" in head
          and 'continue-on-error: true' in head and 'uses: actions/checkout@' in nxt
          and "steps.ackco.outputs.ok != 'true'" in nxt)
    sys.stdout.write(('OK' if ok else 'BAD') + '\n' + '\n'.join(out).rstrip('\n') + '\n\0')
PYEOF
}

drill_pr_ack_github_fetch() {
  CAP=60
  local t0 d f n rc realgit merge master older first=''
  d=$(mktemp -d "${TMPDIR:-/tmp}/ackfetch.XXXXXX"); t0=$(now)
  n=0
  for f in selftests-shards.yml tokenledger.yml; do
    ack_co_steps "$f" > "$d/$f.steps" || { WHY="could not read $f"; rm -rf "$d"; return 1; }
    while IFS= read -r -d '' s; do
      n=$((n + 1))
      case "$s" in OK*) ;; *) WHY="$f copy $n: not gated on a runner of ours, not waiting 5 min for the mirror (MIRROR_WAIT_SECS 300, MIRROR_POLLS 60), or the next step is not the GitHub checkout gated on steps.ackco.outputs.ok"; rm -rf "$d"; return 1 ;; esac
      s=${s#OK$'\n'}
      if [ -z "$first" ]; then first=$s; printf '%s\n' "$s" > "$d/step.sh"
      elif [ "$s" != "$first" ]; then WHY="$f copy $n differs from the first copy of the step — keep them in lockstep"; rm -rf "$d"; return 1; fi
    done < "$d/$f.steps"
  done
  [ "$n" = 4 ] || { WHY="want 4 copies (shards + tokenledger lint, test, cross-compile), found $n"; rm -rf "$d"; return 1; }
  realgit=$(command -v git)
  ( export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
    export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
    git init -q -b master "$d/src" && cd "$d/src" || exit 1
    for i in 1 2 3; do printf 'v%s\n' "$i" > x; head -c 2000 /dev/urandom | od -An > "blob$i"; git add -A && git commit -qm "c$i" || exit 1; done
    git rev-parse HEAD~1 > "$d/older"
    git checkout -q -b pr && echo pr > p && git add p && git commit -qm pr || exit 1
    git checkout -q master && echo 4 > blob4 && git add blob4 && git commit -qm c4 || exit 1
    git rev-parse HEAD > "$d/master"
    git checkout -q --detach master && git merge -q --no-edit pr && git rev-parse HEAD > "$d/merge" || exit 1
    git update-ref refs/pull/1/merge HEAD && git checkout -q master && git branch -qD pr || exit 1
    git clone -q --mirror "$d/src" "$d/gh/o/r" || exit 1
    # the mirror before its next sweep: master one commit behind GitHub, no PR yet
    git init -q --bare "$d/mirror0.git" && git -C "$d/mirror0.git" fetch -q "$d/src" "$(git rev-parse "$(cat "$d/master")~1"):refs/heads/master" \
      && git -C "$d/mirror0.git" config uploadpack.allowFilter true && git -C "$d/mirror0.git" config uploadpack.allowAnySHA1InWant true
  ) >/dev/null 2>&1 || { WHY="could not build the drill's repos"; rm -rf "$d"; return 1; }
  merge=$(cat "$d/merge") master=$(cat "$d/master") older=$(cat "$d/older")
  mkdir -p "$d/bin"
  # git: a fetch from GitHub (origin) is logged and fails while $d/ghfail holds a
  # count > 0 (or always with $d/ghdown); every fetch's arguments are logged
  cat > "$d/bin/git" <<SH
#!/bin/bash
case " \$* " in *' fetch '*)
  case " \$* " in *' origin '*)
    echo "gh \$*" >> "$d/calls"
    [ ! -e "$d/ghdown" ] || exit 128
    if [ -s "$d/ghfail" ]; then k=\$(cat "$d/ghfail"); if [ "\$k" -gt 0 ]; then echo \$((k - 1)) > "$d/ghfail"; exit 128; fi; fi ;;
  *) echo "mirror \$*" >> "$d/calls" ;;
  esac ;;
esac
exec "$realgit" "\$@"
SH
  # sleep: logged, no wait; while $d/sweep holds a count, the mirror's PR sweep
  # brings the merge commit in when that many sleeps have passed
  cat > "$d/bin/sleep" <<SH
#!/bin/bash
echo "\$*" >> "$d/slept"
if [ -s "$d/sweep" ]; then k=\$(( \$(cat "$d/sweep") - 1 )); echo \$k > "$d/sweep"
  [ "\$k" -gt 0 ] || { : > "$d/sweep"; GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null "$realgit" -C "$d/mirror.git" fetch -q "$d/src" "+refs/pull/1/merge:refs/pull/1/merge"; }
fi
SH
  command -v timeout >/dev/null 2>&1 || printf '%s\n' '#!/bin/bash' '[ "$1" != -k ] || shift 2' 'exec perl -e '"'"'alarm shift; exec @ARGV or exit 127'"'"' "$@"' > "$d/bin/timeout"
  chmod +x "$d/bin/"*
  mirror() {   # [pr] — a fresh mirror, before its sweep; with «pr» after it (the merge ref in)
    rm -rf "$d/mirror.git"; cp -R "$d/mirror0.git" "$d/mirror.git"
    [ "${1:-}" != pr ] || GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null git -C "$d/mirror.git" fetch -q "$d/src" "+refs/pull/1/merge:refs/pull/1/merge"
  }
  co() {   # <sha> [mirror url] — one job's step in a fresh workspace; sets rc
    rm -rf "$d/ws"; mkdir "$d/ws"; : > "$d/calls"; : > "$d/out"; : > "$d/slept"
    (cd "$d/ws" && env GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null PATH="$d/bin:$PATH" \
      MIRROR="${2:-file://$d/mirror.git}" SHA="$1" MIRROR_FETCH_SECS=30 GH_FETCH_SECS=30 GH_TRIES=5 \
      MIRROR_POLLS=3 MIRROR_WAIT_SECS=600 \
      GITHUB_OUTPUT="$d/out" GITHUB_SERVER_URL="file://$d/gh" GITHUB_REPOSITORY=o/r bash "$d/step.sh" > "$d/log" 2>&1); rc=$?
  }
  ghn() { grep -c '^gh ' "$d/calls"; }
  # a) healthy: the mirror's sweep has the PR's merge commit — checked out, GitHub never asked
  mirror pr; co "$merge"
  [ "$rc" = 0 ] && grep -q '^ok=true$' "$d/out" && [ "$(git -C "$d/ws" rev-parse HEAD)" = "$merge" ] && [ "$(cat "$d/ws/p")" = pr ] \
    || { WHY="healthy: exit $rc, $(tail -n 2 "$d/log" | tr '\n' ' ')"; rm -rf "$d"; return 1; }
  [ "$(ghn)" = 0 ] && grep '^mirror ' "$d/calls" | grep -q "+$merge:" && ! grep '^mirror ' "$d/calls" | grep -v -q -- '--filter=blob:none' \
    && [ ! -s "$d/slept" ] \
    || { WHY="healthy: GitHub was asked, the mirror not for the commit or not blobless, or it waited: $(tr '\n' ' ' < "$d/calls")"; rm -rf "$d"; return 1; }
  [ "$(GIT_CONFIG_GLOBAL=/dev/null git -C "$d/ws" rev-parse origin/master)" = "$(git -C "$d/src" rev-parse "$master~1")" ] \
    || { WHY="healthy: origin/master is not the mirror's master"; rm -rf "$d"; return 1; }
  # the old files come from the mirror (the promisor), not GitHub
  mv "$d/gh" "$d/gh-away"
  [ "$(GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null git -C "$d/ws" show "$older:x")" = v2 ] \
    || { WHY="healthy: an old file could not be read with GitHub gone — the promisor is not the mirror"; rm -rf "$d"; return 1; }
  mv "$d/gh-away" "$d/gh"
  # b) the mirror is late: its sweep lands after two 5 s waits — still the mirror, no GitHub
  mirror; echo 2 > "$d/sweep"; co "$merge"; : > "$d/sweep"
  [ "$rc" = 0 ] && grep -q '^ok=true$' "$d/out" && [ "$(ghn)" = 0 ] && [ "$(tr '\n' ' ' < "$d/slept")" = '5 5 ' ] \
    && [ "$(git -C "$d/ws" rev-parse HEAD)" = "$merge" ] \
    || { WHY="mirror late: exit $rc, $(ghn) GitHub fetches (want 0), slept [$(tr '\n' ' ' < "$d/slept")] (want 5 5): $(tail -n 1 "$d/log")"; rm -rf "$d"; return 1; }
  # c) the mirror never gets it (MIRROR_POLLS asks), GitHub fails twice, then answers
  mirror; echo 2 > "$d/ghfail"; co "$merge"; rm -f "$d/ghfail"
  [ "$rc" = 0 ] && grep -q '^ok=true$' "$d/out" && [ "$(ghn)" = 3 ] && [ "$(tr '\n' ' ' < "$d/slept")" = '5 5 5 10 ' ] \
    && [ "$(grep '^mirror ' "$d/calls" | grep -c "+$merge:")" = 3 ] && grep -q 'still had no' "$d/log" \
    || { WHY="mirror never, GitHub flaky twice: exit $rc, $(ghn) GitHub fetches (want 3), slept [$(tr '\n' ' ' < "$d/slept")] (want 5 5 5 10): $(tail -n 1 "$d/log")"; rm -rf "$d"; return 1; }
  # d) neither the mirror nor GitHub: GH_TRIES fetches, then the workspace emptied for actions/checkout
  mirror; : > "$d/ghdown"; co "$merge"; rm -f "$d/ghdown"
  [ "$rc" != 0 ] && [ "$(ghn)" = 5 ] && ! grep -q ok=true "$d/out" && [ -z "$(ls -A "$d/ws")" ] && grep -q 'the full checkout from GitHub instead' "$d/log" \
    || { WHY="GitHub gone: exit $rc after $(ghn) GitHub fetches (want 5), workspace [$(ls -A "$d/ws" | tr '\n' ' ')]"; rm -rf "$d"; return 1; }
  # e) the mirror is not there: no GitHub fetch at all, straight to actions/checkout
  co "$merge" "file://$d/no-such-mirror.git"
  [ "$rc" != 0 ] && [ "$(ghn)" = 0 ] && [ -z "$(ls -A "$d/ws")" ] && grep -q 'the cluster mirror' "$d/log" \
    || { WHY="mirror gone: exit $rc, $(ghn) GitHub fetches, workspace [$(ls -A "$d/ws" | tr '\n' ' ')]"; rm -rf "$d"; return 1; }
  # f) the commit is already on the mirror's master: nothing more is asked
  mirror; co "$(git -C "$d/src" rev-parse "$master~1")"
  [ "$rc" = 0 ] && [ "$(ghn)" = 0 ] && ! grep -q 'under-test' "$d/calls" \
    || { WHY="a commit on the mirror: exit $rc, $(ghn) GitHub fetches (want 0), or the commit asked for again: $(tr '\n' ' ' < "$d/calls")"; rm -rf "$d"; return 1; }
  SECS=$(since "$t0"); rm -rf "$d"
  WHAT="自家 runner 上的 PR 签出：master、历史和被测提交（PR 的 merge 提交，镜像每 ~15 秒扫一次 refs/pull/*/merge）都从集群镜像拉（blobless，旧文件也找镜像），镜像晚了每 5 秒再问、有上限；还没有才去 GitHub 拉那一个提交、失败按 5/10/20… 秒退避重试；镜像不在或 GitHub 一直不通 ⇒ 清空工作区、照旧整份 GitHub 签出；四份步骤逐字一致"
}

# ---- pr-ack-status-readonly-cache: #5950 made fleet-ack-status.yml probe on every
# CI request (workflow_run), but GitHub hands a workflow_run run a READ-ONLY cache
# token: every save there failed with «Unable to reserve cache … another job may be
# creating this cache», and the word aged 13:51 → 4112 s → 6820 s with only the
# twice-a-day schedule saving. The lint: in a workflow a low-trust trigger
# (workflow_run, pull_request_target, issue_comment) can start, a job that saves a
# cache must exclude that trigger in its `if:`. fleet-ack-status.yml's CI-request
# job only dispatches the probe on master; the drill runs its step text with a fake gh.
ro_cache_lint() {   # <workflows dir> — one line per offence
  python3 - "$1" <<'PYEOF'
import os, re, sys
LOW = ('workflow_run', 'pull_request_target', 'issue_comment')
d = sys.argv[1]
for f in sorted(os.listdir(d)):
    if not f.endswith(('.yml', '.yaml')):
        continue
    lines = open(os.path.join(d, f), encoding='utf-8').read().split('\n')
    try:
        o = next(i for i, l in enumerate(lines) if l.rstrip() == 'on:')
        j = next(i for i, l in enumerate(lines) if l.rstrip() == 'jobs:')
    except StopIteration:
        continue
    low = [e for e in LOW if any(re.match(r'^  %s:' % e, l) for l in lines[o:j])]
    if not low:
        continue
    jobs, cur = {}, None
    for l in lines[j + 1:]:
        if l and not l.startswith(' ') and not l.startswith('#'):
            break
        m = re.match(r'^  ([A-Za-z0-9_\-]+):\s*$', l)
        if m:
            cur = m.group(1); jobs[cur] = []
        elif cur:
            jobs[cur].append(l)
    for job, body in jobs.items():
        saves = any(re.search(r'uses:\s*actions/cache(/save)?@', l) for l in body)
        if not saves:
            continue
        cond, on = [], False
        for l in body:
            if re.match(r'^    if\s*:', l):
                on = True; cond.append(l.split(':', 1)[1]); continue
            if on:
                if re.match(r'^    [A-Za-z_\-]+\s*:', l) or not l.startswith('      '):
                    break
                cond.append(l)
        c = ' '.join(cond)
        for e in low:
            if not re.search(r"github\.event_name\s*!=\s*'%s'" % e, c):
                print("%s job %s: saves a cache but runs on %s (a read-only cache token there)" % (f, job, e))
PYEOF
}

drill_pr_ack_status_readonly_cache() {
  CAP=30
  local t0 d out rc st
  st="$BIN/../.github/workflows/fleet-ack-status.yml"; t0=$(now)
  out=$(ro_cache_lint "$BIN/../.github/workflows")
  [ -z "$out" ] || { WHY="$out"; return 1; }
  d=$(mktemp -d "${TMPDIR:-/tmp}/ackro.XXXXXX"); mkdir -p "$d/wf"
  # the lint reds #5950's shape: one job, workflow_run among its events, saving
  printf '%s\n' 'on:' '  workflow_run:' '    workflows: [CI]' 'jobs:' '  status:' \
    "    if: vars.X != '' && (github.event_name != 'workflow_run' || true)" '    runs-on: ubuntu-24.04' '    steps:' \
    '      - uses: actions/cache/save@v4' > "$d/wf/ok.yml"
  printf '%s\n' 'on:' '  schedule:' "    - cron: '*/10 * * * *'" '  workflow_run:' '    workflows: [CI]' 'jobs:' '  status:' \
    "    if: vars.X != ''" '    runs-on: ubuntu-24.04' '    steps:' '      - uses: actions/cache/save@v4' > "$d/wf/bad.yml"
  out=$(ro_cache_lint "$d/wf")
  [ "$(printf '%s\n' "$out" | grep -c .)" = 1 ] && printf '%s' "$out" | grep -q '^bad.yml job status' \
    || { WHY="the lint did not red exactly the job that saves on workflow_run: $out"; rm -rf "$d"; return 1; }
  awk '/^  ask:/{o=1} o && /^  status:/{exit} o' "$st" | grep -q 'actions: write' \
    || { WHY="fleet-ack-status.yml's CI-request job cannot dispatch (no actions: write)"; rm -rf "$d"; return 1; }
  wf_step fleet-ack-status.yml "stale? then ask on master" > "$d/ask.sh" && grep -q 'gh workflow run fleet-ack-status.yml' "$d/ask.sh" \
    || { WHY="fleet-ack-status.yml's CI-request job does not dispatch the probe"; rm -rf "$d"; return 1; }
  wf_step fleet-ack-status.yml "still fresh?" > "$d/age.sh" || { WHY="no «still fresh?» step"; rm -rf "$d"; return 1; }
  mkdir -p "$d/bin"; printf '#!/bin/bash\necho "$*" >> "%s/gh.calls"\n' "$d" > "$d/bin/gh"; chmod +x "$d/bin/gh"
  ask() {   # <age secs or none>
    rm -f "$d/fleet-ack-status.txt" "$d/gh.calls"
    [ "$1" = none ] || printf 'ts=%s\nlinux_where=fleet-ack\n' "$(( $(date +%s) - $1 ))" > "$d/fleet-ack-status.txt"
    (cd "$d" && PATH="$d/bin:$PATH" DEFAULT_BRANCH=master bash ask.sh >/dev/null 2>&1); rc=$?
  }
  ask 60
  [ "$rc" = 0 ] && [ ! -e "$d/gh.calls" ] || { WHY="a 60 s old word: the probe was dispatched anyway"; rm -rf "$d"; return 1; }
  for a in 4112 none; do
    ask "$a"
    [ "$rc" = 0 ] && [ "$(cat "$d/gh.calls" 2>/dev/null)" = 'workflow run fleet-ack-status.yml --ref master -f why=ci-request' ] \
      || { WHY="a stale word ($a): want one dispatch on master, got [$(cat "$d/gh.calls" 2>/dev/null)]"; rm -rf "$d"; return 1; }
  done
  # the dispatched probe keeps a word < 5 min old (a burst asks once); by hand always asks
  age() {   # <event> <why> <age> — prints fresh=true or nothing
    printf 'ts=%s\n' "$(( $(date +%s) - $3 ))" > "$d/fleet-ack-status.txt"; : > "$d/o"
    (cd "$d" && GITHUB_EVENT_NAME="$1" WHY="$2" GITHUB_OUTPUT="$d/o" bash age.sh >/dev/null 2>&1); cat "$d/o"
  }
  [ "$(age workflow_dispatch ci-request 60)" = fresh=true ] && [ -z "$(age workflow_dispatch '' 60)" ] \
    && [ -z "$(age workflow_dispatch ci-request 4112)" ] && [ "$(age schedule '' 60)" = fresh=true ] \
    || { WHY="the probe's freshness: a ci-request dispatch / a hand dispatch / a stale word / the schedule answered wrong"; rm -rf "$d"; return 1; }
  SECS=$(since "$t0"); rm -rf "$d"
  WHAT="workflow_run 拿到的缓存令牌只读：每次 PR 门请求的探测都存不进去，集群最近一句只靠一天两次的定时；现在请求只看旧没旧、旧了就在 master 上派发探测（workflow_dispatch 可写缓存）；lint：低信任触发能起的 job 里存缓存必须在 if 里排除它"
}

# ---- ack-scaled-to-zero: the set has minRunners 0, so while idle GitHub lists no
# fleet-ack runner at all — and pick read «no fleet-ack runner online (0 registered)»
# as down: every PR (and train) ran on GitHub with the set healthy (run 49155905990).
# Now 0 registered asks the scale set's own record (the Actions service's
# runnerscalesets): its listener online and polling ⇒ fleet-ack; the set gone,
# disabled, its listener offline / silent, or unreadable ⇒ GitHub. pr-pick wraps
# pick's «深圳不可用» once, not twice.
drill_ack_scaled_to_zero() {
  CAP=30
  local t0 d out c now
  d=$(mktemp -d "${TMPDIR:-/tmp}/ack-zero.XXXXXX"); t0=$(now)
  now=$(date -u +%Y-%m-%dT%H:%M:%S)
  printf '%s' '{"total_count":0,"runners":[]}' > "$d/zero.json"
  ss() {   # <file> <status> <enabled> <lastConnectedOn> [name]
    printf '{"count":1,"value":[{"id":1,"name":"%s","enabled":%s,"status":"%s","lastConnectedOn":"%s.81Z","statistics":{"totalRegisteredRunners":0}}]}' \
      "${5:-fleet-ack}" "$3" "$2" "$4" > "$d/$1.json"
  }
  ss healthy online true "$now"
  ss offline offline true "$now"
  ss disabled online false "$now"
  ss silent online true "2026-01-01T00:00:00"
  ss other online true "$now" fleet-acker
  printf '%s' '{"count":0,"value":[]}' > "$d/gone.json"
  printf '%s' 'not json' > "$d/garbage.json"
  pick() { GITHUB_OUTPUT="$d/out" FLEET_TRAIN_RUNNER=fleet-ack FLEET_TRAIN_RUNNER_TOKEN='' \
             bash "$BIN/fleet-train-runner.sh" pick --runners-file "$d/zero.json" "$@" 2>/dev/null; }
  out=$(pick --scaleset-file "$d/healthy.json")
  case "$out" in *'linux_runs_on=["fleet-ack"]'*'linux_where=fleet-ack'*'scale set listener up'*'linux_slots=14'*) ;;
    *) WHY="scaled to 0, its listener online: the pick was not fleet-ack: $out"; rm -rf "$d"; return 1 ;; esac
  for c in gone offline disabled silent other garbage nofile; do
    if [ "$c" = nofile ]; then out=$(pick); else out=$(pick --scaleset-file "$d/$c.json"); fi
    case "$out" in *'linux_runs_on=ubuntu-24.04'*'linux_where=github'*'深圳不可用，退回 GitHub'*) ;;
      *) WHY="($c) the set or its listener not there, the pick was not GitHub: $out"; rm -rf "$d"; return 1 ;; esac
  done
  # the PR gate reads the word the probe saved: scaled to 0 + listener up ⇒ fleet-ack
  { echo "ts=$(date +%s)"; pick --scaleset-file "$d/healthy.json"; } > "$d/st-up"
  { echo "ts=$(date +%s)"; pick --scaleset-file "$d/gone.json"; } > "$d/st-down"
  prp() { GITHUB_REPOSITORY=o/r FLEET_PR_RUNNER=fleet-ack bash "$BIN/fleet-train-runner.sh" pr-pick --head-repo o/r --fork false "$@" 2>/dev/null; }
  out=$(prp --status "$d/st-up")
  case "$out" in *'pr_runs_on=["fleet-ack"]'*'pr_where=fleet-ack'*) ;;
    *) WHY="the probe said scaled to 0 and up, the PR was not sent to fleet-ack: $out"; rm -rf "$d"; return 1 ;; esac
  out=$(prp --status "$d/st-down")
  case "$out" in *'pr_runs_on=ubuntu-24.04'*'pr_why=深圳不可用，退回 GitHub（no fleet-ack runner online'*) ;;
    *) WHY="the probe said the set is gone, the PR was not sent to GitHub with pick's why: $out"; rm -rf "$d"; return 1 ;; esac
  [ "$(printf '%s' "$out" | grep -o '深圳不可用' | wc -l | tr -d ' ')" = 1 ] \
    || { WHY="pr_why wraps 深圳不可用 twice: $out"; rm -rf "$d"; return 1; }
  SECS=$(since "$t0"); rm -rf "$d"
  WHAT="fleet-ack 缩到 0（0 个注册 runner）：伸缩组的 listener 在线且在轮询 ⇒ 照样排 fleet-ack；组没了 / 停用 / listener 离线或不出声 / 读不到 ⇒ GitHub；pr_why 只包一层「深圳不可用」"
}

# A stacked PR (its base another branch, not master) sent to fleet-ack: the runners'
# job gate takes only a PR into master, so every heavy job was refused before a step
# (runs 46639468761 … 46639906314: 5 stacked PRs, ~20 red jobs each). pr-pick reads
# the PR's base; anything but master runs on ubuntu-24.04.
drill_pr_ack_stacked_base() {
  CAP=30
  local t0 d out ci
  ci="$BIN/../.github/workflows/ci.yml"
  grep -q -- '--base "$BASE_REF"' "$ci" && grep -q 'BASE_REF: ${{ github.event.pull_request.base.ref }}' "$ci" \
    || { WHY="ci.yml's pick is not told the PR's base"; return 1; }
  grep -q 'pull request base' "$BIN/fleet-ci-job-gate.sh" 2>/dev/null \
    || { WHY="the job gate no longer refuses a non-master base — this row's premise changed"; return 1; }
  d=$(mktemp -d "${TMPDIR:-/tmp}/pr-ack-base.XXXXXX"); t0=$(now)
  printf 'ts=%s\nlinux_where=fleet-ack\nlinux_why=fleet-ack: 2 online (0 busy)\n' "$(date +%s)" > "$d/up"
  pick() { GITHUB_OUTPUT="$d/out" GITHUB_REPOSITORY=o/r FLEET_PR_RUNNER=fleet-ack bash "$BIN/fleet-train-runner.sh" pr-pick --status "$d/up" --head-repo o/r --fork false "$@" 2>/dev/null; }
  out=$(pick --base pod-sidecar-1-updater)
  case "$out" in *'pr_runs_on=ubuntu-24.04'*'pr_where=github'*'pr_why='*pod-sidecar-1-updater*) ;;
    *) WHY="a stacked PR (base pod-sidecar-1-updater) was sent to fleet-ack: $out"; rm -rf "$d"; return 1 ;; esac
  out=$(pick --base '')
  case "$out" in *'pr_runs_on=ubuntu-24.04'*) ;;
    *) WHY="an unknown base was sent to fleet-ack: $out"; rm -rf "$d"; return 1 ;; esac
  out=$(pick --base master)
  case "$out" in *'pr_runs_on=["fleet-ack"]'*) ;;
    *) WHY="a PR into master, up and fresh, was not sent to fleet-ack: $out"; rm -rf "$d"; return 1 ;; esac
  SECS=$(since "$t0"); rm -rf "$d"
  WHAT="叠在分支上的 PR（base 不是 master）：pr-pick 退回 ubuntu-24.04、写明为什么；进 master 的照旧上 fleet-ack——任务门不再整批拒收"
}

# The nightly full run sent to a runner that refuses it (T517, EPIC T516 C1): its
# shards went to the train's fleet-ack pool, whose job gate takes only the merged
# train — 2026-10-14..19 every shard was refused before a step and the run read as
# six red nights of tests. Now it runs on ubuntu-24.04, and a shard that never ran
# is said (拒收 / 没跑) by bin/fleet-nightly-report.py, never read as a red test.
drill_nightly_refused_by_runner() {
  CAP=30
  local t0 d out rc wf
  wf="$BIN/../.github/workflows/selftests-nightly.yml"
  grep -Eq 'fleet-train-runner\.sh (pick|lost)|vars\.FLEET_TRAIN_RUNNER' "$wf" \
    && { WHY="selftests-nightly.yml still sends its shards to the train's pool"; return 1; }
  awk '/^  linux:/{o=1; next} o && /^  [a-z]/{o=0} o' "$wf" | grep -q '^      runs_on: ubuntu-24.04$' \
    || { WHY="selftests-nightly.yml's Linux shards do not run on ubuntu-24.04"; return 1; }
  grep -q 'fleet-nightly-report.py summary' "$wf" && grep -q 'name: selftests-baseline' "$wf" \
    || { WHY="selftests-nightly.yml does not read its shards through fleet-nightly-report.py / keep selftests-baseline"; return 1; }
  d=$(mktemp -d "${TMPDIR:-/tmp}/nightly-refused.XXXXXX"); t0=$(now)
  # the pool's gate still refuses the nightly — the reason it must not go there
  out=$(env -i PATH="$PATH" CI_GATE_REPO=o/r CI_GATE_WORKFLOWS='release-train.yml selftests-shards.yml' \
        GITHUB_REPOSITORY=o/r GITHUB_EVENT_NAME=schedule GITHUB_REF=refs/heads/master \
        GITHUB_WORKFLOW_REF=o/r/.github/workflows/selftests-nightly.yml@refs/heads/master \
        bash "$BIN/fleet-ci-job-gate.sh" 2>&1); rc=$?
  [ "$rc" = 1 ] && case "$out" in *'refused:'*) true ;; *) false ;; esac \
    || { WHY="the job gate took the nightly (exit $rc): $out"; rm -rf "$d"; return 1; }
  # every shard refused: no artifact; the job log carries the gate's line
  mkdir -p "$d/shim" "$d/none" "$d/ran/train-result-Linux-1" "$d/ran/train-result-Linux-2"
  printf '#!/bin/sh\necho "2026-10-19T00:13:01Z %s"\n' "$out" > "$d/shim/gh"; chmod +x "$d/shim/gh"
  printf 'board\tsuccess\t\t\t1\nLinux / shard 1\tfailure\t2026-10-19T00:13:00Z\t2026-10-19T00:13:05Z\t11\nLinux / shard 2\tfailure\t2026-10-19T00:13:00Z\t2026-10-19T00:13:06Z\t12\n' > "$d/jobs.tsv"
  rep() { FLEET_NR_GH="$d/shim/gh" python3 "$BIN/fleet-nightly-report.py" summary --jobs "$d/jobs.tsv" \
            --planned '[1, 2]' --started 2026-10-19T00:12:48Z --repo o/r --results "$@" 2>&1; }
  out=$(rep "$d/none"); rc=$?
  [ "$rc" = 1 ] || { WHY="every shard refused, the report exit $rc: $out"; rm -rf "$d"; return 1; }
  case "$out" in *'2 片一步没跑（不是测试红）'*'拒收'*'refused:'*) ;;
    *) WHY="the summary does not say the shards were refused: $out"; rm -rf "$d"; return 1 ;; esac
  case "$out" in *'红测试 0 个'*) ;; *) WHY="a refusal was counted as red tests: $out"; rm -rf "$d"; return 1 ;; esac
  # both shards ran, one with a red test: that red is the test's, nothing refused
  printf 'FAIL  foo-selftest.sh      3.0s (exit 1)\n' > "$d/ran/train-result-Linux-1/train-result.txt"
  : > "$d/ran/train-result-Linux-2/train-result.txt"
  printf 'FAIL  foo-selftest.sh      3.0s (exit 1)\nPASS  bar-selftest.sh     12.5s\n' > "$d/ran/train-result-Linux-1/train-times.txt"
  printf 'PASS  fleet-break-it-x-selftest.sh    40.0s\n' > "$d/ran/train-result-Linux-2/train-times.txt"
  out=$(rep "$d/ran"); rc=$?
  [ "$rc" = 0 ] && case "$out" in *'红测试 1 个：foo-selftest.sh'*) true ;; *) false ;; esac \
    && case "$out" in *'拒收'*|*'没跑'*) false ;; *) true ;; esac \
    || { WHY="shards that ran with a red test: exit $rc: $out"; rm -rf "$d"; return 1; }
  # the night's numbers: tests and seconds off the shards' times
  out=$(python3 "$BIN/fleet-nightly-report.py" baseline --results "$d/ran" --bin "$BIN" --run 7 --sha abc \
        | python3 -c 'import json,sys; b=json.load(sys.stdin); print(b["tests"], b["seconds_total"], b["seconds_breakit"], b["files"] > 0, b["lines"] > 0)')
  [ "$out" = '3 55.5 40.0 True True' ] || { WHY="the baseline: $out (want 3 55.5 40.0 True True)"; rm -rf "$d"; return 1; }
  SECS=$(since "$t0"); rm -rf "$d"
  WHAT="夜跑不再排去只收列车的 fleet-ack；分片被拒收时夜跑红、摘要写「拒收，不是测试红」；跑了的红照名字列出；当晚的数存成 selftests-baseline"
}

# ---- selftest-part-id-mismatch (T525, EPIC T516 C3): parts are declared in the
# test's own header, not a file per part. A test that slices itself by default
# (`${SELFTEST_PART:-1/3}`) but declares nothing would run as ONE id — its other
# slices never, the gate green. The drill builds a sandbox bin with the runner and
# such a test: refused; declared, it lists its ids and each part gets its K/N.
drill_selftest_part_id_mismatch() {
  CAP=30
  local t0 d out rc
  d=$(mktemp -d "${TMPDIR:-/tmp}/part-ids.XXXXXX"); t0=$(now)
  cp "$BIN/run-selftests.sh" "$d/"
  printf '#!/bin/bash\npart=${SELFTEST_PART:-1/3}\necho "$part" >> "%s/ran"\n' "$d" > "$d/foo-selftest.sh"
  rs() { (cd "$d" && env -u SELFTEST_PART FLEET_SELFTEST_NO_SHADOW=1 FLEET_HEAVY=0 FLEET_SELFTEST_SLOWEST=0 sh ./run-selftests.sh "$@" 2>&1); }
  out=$(rs --ids); rc=$?
  [ "$rc" = 2 ] && case "$out" in *'foo-selftest.sh slices itself 1/3'*) true ;; *) false ;; esac \
    || { WHY="an undeclared self-slicing test was not refused (exit $rc): $out"; rm -rf "$d"; return 1; }
  out=$(rs foo); rc=$?
  [ "$rc" = 2 ] && [ ! -e "$d/ran" ] || { WHY="the runner ran an undeclared self-slicing test (exit $rc)"; rm -rf "$d"; return 1; }
  sed -i.bak '1a\
# selftest-parts: 3
' "$d/foo-selftest.sh" && rm -f "$d/foo-selftest.sh.bak"
  out=$(rs --ids)
  [ "$out" = "$(printf 'foo-selftest.sh#1\nfoo-selftest.sh#2\nfoo-selftest.sh#3')" ] \
    || { WHY="declared 3 parts, the ids: $out"; rm -rf "$d"; return 1; }
  out=$(rs foo); rc=$?
  [ "$rc" = 0 ] && [ "$(sort "$d/ran" | tr '\n' ' ')" = '1/3 2/3 3/3 ' ] \
    || { WHY="every part once with its K/N: exit $rc, ran [$(tr '\n' ' ' < "$d/ran" 2>/dev/null)]"; rm -rf "$d"; return 1; }
  SECS=$(since "$t0"); rm -rf "$d"
  WHAT="片在测试头部声明：默认只跑 1/N 却没声明的测试，运行器拒绝（exit 2），不再把一片当整个测试跑绿；声明了就每片一个编号、各拿自己的 K/N"
}

# A workflow step's `run: |` text: wf_step <workflow file> <step name prefix>
wf_step() {
  python3 - "$BIN/../.github/workflows/$1" "$2" <<'PYEOF'
import sys
lines = open(sys.argv[1], encoding='utf-8').read().split('\n')
i = next(n for n, l in enumerate(lines) if l.strip().startswith('- name: ' + sys.argv[2]))
i = next(n for n in range(i, len(lines)) if lines[n].strip() == 'run: |')
pad = len(lines[i]) - len(lines[i].lstrip()) + 2
out = []
for l in lines[i + 1:]:
    if l.strip() and len(l) - len(l.lstrip()) < pad:
        break
    out.append(l[pad:])
print('\n'.join(out))
PYEOF
}

# ---- train-mirror-herd: a wide train's shards all fetch from the one cluster git
# mirror at once (2026-12-01: 117 shard fetches, every one 780 s = 12 × a fetch
# killed at 60 s, then GitHub anyway). The drill runs the shard step's OWN text
# against a real bare repo on file://: the fetch is blobless (every commit and
# tree, the old files on demand) and still exact for --changed <base>; a fetch that
# hangs is given up ONCE, at its bound, never retried; a mirror only late (it
# answers, without TRAIN_SHA yet) is asked again until it has it.
drill_train_mirror_herd() {
  CAP=60
  local t0 d rc realgit sha base n
  d=$(mktemp -d "${TMPDIR:-/tmp}/mherd.XXXXXX"); t0=$(now)
  wf_step selftests-shards.yml "Fetch the commit from the cluster's git mirror" > "$d/step.sh" && [ -s "$d/step.sh" ] \
    || { WHY="could not cut the mirror step out of selftests-shards.yml"; rm -rf "$d"; return 1; }
  grep -q -- '--filter=blob:none' "$d/step.sh" \
    || { WHY="the shards fetch the mirror's whole history, blobs and all (~100 MB a shard)"; rm -rf "$d"; return 1; }
  realgit=$(command -v git)
  ( export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
    export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
    git init -q -b master "$d/src" && cd "$d/src" || exit 1
    mkdir bin
    for i in 1 2 3 4 5; do
      printf 'v%s\n' "$i" > bin/x.sh; head -c 2000 /dev/urandom | od -An > "blob$i"
      git add -A && git commit -qm "c$i" || exit 1
      [ "$i" != 2 ] || git rev-parse HEAD > "$d/base"
      [ "$i" != 4 ] || git rev-parse HEAD > "$d/older"
    done
    git rev-parse HEAD > "$d/sha"
    git clone -q --bare "$d/src" "$d/mirror.git" && git -C "$d/mirror.git" config uploadpack.allowFilter true \
      && git -C "$d/mirror.git" config uploadpack.allowAnySHA1InWant true
  ) || { WHY="could not build the drill's mirror"; rm -rf "$d"; return 1; }
  sha=$(cat "$d/sha"); base=$(cat "$d/base")
  mkdir -p "$d/bin"
  # git: every call logged; `fetch` hangs while $d/hang exists; after the first fetch
  # of a late mirror, its master moves to TRAIN_SHA (the mirror caught up)
  cat > "$d/bin/git" <<SH
#!/bin/bash
case " \$* " in *' fetch '*)
  echo fetch >> "$d/calls"
  [ ! -e "$d/hang" ] || exec /bin/sleep 30
  "$realgit" "\$@"; rc=\$?
  if [ -e "$d/late" ]; then rm -f "$d/late"; "$realgit" -C "$d/mirror.git" update-ref refs/heads/master "$sha"; fi
  exit \$rc ;;
esac
exec "$realgit" "\$@"
SH
  printf '#!/bin/bash\nexit 0\n' > "$d/bin/sleep"
  command -v timeout >/dev/null 2>&1 || printf '%s\n' '#!/bin/bash' '[ "$1" != -k ] || shift 2' 'exec perl -e '"'"'alarm shift; exec @ARGV or exit 127'"'"' "$@"' > "$d/bin/timeout"
  chmod +x "$d/bin/"*
  shard() {   # <fetch secs> <late secs> — one shard's step in a fresh workspace; sets rc
    rm -rf "$d/ws"; mkdir "$d/ws"; : > "$d/calls"; : > "$d/out"
    (cd "$d/ws" && env GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null PATH="$d/bin:$PATH" \
      MIRROR="file://$d/mirror.git" SHA="$sha" MIRROR_FETCH_SECS="$1" MIRROR_LATE_SECS="$2" GITHUB_OUTPUT="$d/out" \
      GITHUB_SERVER_URL=https://github.invalid GITHUB_REPOSITORY=o/r bash "$d/step.sh" > "$d/log" 2>&1); rc=$?
  }
  # healthy: blobless, TRAIN_SHA checked out, the base's merge-base and its old files at hand
  shard 90 60
  [ "$rc" = 0 ] && grep -q '^ok=true$' "$d/out" && [ "$(git -C "$d/ws" rev-parse HEAD)" = "$sha" ] \
    || { WHY="a healthy mirror: exit $rc, $(tail -n 2 "$d/log" | tr '\n' ' ')"; rm -rf "$d"; return 1; }
  n=$(git -C "$d/ws" rev-list --objects --missing=print --all 2>/dev/null | grep -c '^?')
  [ "$n" -gt 0 ] || { WHY="the shard holds every old blob — the fetch was not blobless"; rm -rf "$d"; return 1; }
  [ "$(git -C "$d/ws" merge-base "$base" HEAD)" = "$base" ] \
    && [ "$(git -C "$d/ws" diff --no-renames --name-only "$base" HEAD | grep -c .)" = 4 ] \
    && [ "$(git -C "$d/ws" show "$base:bin/x.sh")" = v2 ] \
    || { WHY="a blobless shard cannot answer --changed <base> exactly (merge-base, diff, git show)"; rm -rf "$d"; return 1; }
  # a mirror that hangs (the herd): ONE fetch, given up at its bound, the workspace left empty
  : > "$d/hang"; shard 2 60; rm -f "$d/hang"
  [ "$rc" != 0 ] && [ "$(grep -c fetch "$d/calls")" = 1 ] && ! grep -q ok=true "$d/out" \
    && [ -z "$(ls -A "$d/ws")" ] && grep -q 'checking out from GitHub' "$d/log" \
    || { WHY="a hung fetch: exit $rc after $(grep -c fetch "$d/calls") fetches (want 1, then GitHub), workspace [$(ls -A "$d/ws" | tr '\n' ' ')]"; rm -rf "$d"; return 1; }
  # a late mirror: it answers without TRAIN_SHA, then has it — asked again, no GitHub
  git -C "$d/mirror.git" update-ref refs/heads/master "$(cat "$d/older")"; : > "$d/late"
  shard 90 60
  [ "$rc" = 0 ] && [ "$(grep -c fetch "$d/calls")" = 2 ] && grep -q '^ok=true$' "$d/out" \
    || { WHY="a late mirror: exit $rc, $(grep -c fetch "$d/calls") fetches: $(tail -n 2 "$d/log" | tr '\n' ' ')"; rm -rf "$d"; return 1; }
  # a mirror that never gets it: GitHub once MIRROR_LATE_SECS is up
  git -C "$d/mirror.git" update-ref refs/heads/master "$(cat "$d/older")"
  shard 90 0
  [ "$rc" != 0 ] && grep -q "no ${sha:0:7} on its master" "$d/log" \
    || { WHY="a mirror without TRAIN_SHA: exit $rc, $(tail -n 1 "$d/log")"; rm -rf "$d"; return 1; }
  SECS=$(since "$t0"); rm -rf "$d"
  WHAT="集群 git 镜像被整趟分片同时拉：每片只拉提交与树（blobless，--changed 照样精确，旧文件按需取），拉取卡住或失败只试一次、到时限立刻改走 GitHub，不再 12 次 × 60 s；镜像只是晚了几秒才再问，问到就用"
}

# ---- train-image-holds-lane: the node image chain ran inside release-train.yml
# after `release` (stable already moved) and held the ONE train lane ~12 minutes;
# the hub image's ACR copy was a step of `hub build` that held / failed `hub` and
# `release`. Both now live in release-images.yml, dispatched by `next`. The drill
# holds the wiring, runs fleet-train-superseded.sh --past (the forward check) on a
# rig repo, and — where flock exists — two box changes at once on a sandbox box:
# the second waits for the first.
drill_train_image_holds_lane() {
  CAP=60
  local t0 d wfd tr ri hd n names rc out A B C
  wfd="$BIN/../.github/workflows"; tr="$wfd/release-train.yml"; ri="$wfd/release-images.yml"; hd="$wfd/hub-deploy.yml"
  [ -f "$ri" ] || { WHY="no release-images.yml — the images still ride the train's lane"; return 1; }
  ! grep -Eq '^  node-(tools|image|image-ecr|image-aws):' "$tr" \
    || { WHY="release-train.yml still runs the node image chain inside the release-train lane"; return 1; }
  ! grep -q 'Mirror the tag into ACR' "$hd" \
    || { WHY="hub-deploy.yml's build still mirrors into ACR — hub and release wait for it"; return 1; }
  grep -q "cancel-in-progress: \${{ inputs.what == 'node' }}" "$ri" && ! grep -q '^  group: release-train' "$ri" \
    || { WHY="release-images.yml's node runs are not their own latest-wins lane"; return 1; }
  sed -n '/^  next:/,$p' "$tr" | grep -q 'gh workflow run release-images.yml .*-f what=node' \
    && sed -n '/^  next:/,$p' "$tr" | grep -q 'gh workflow run release-images.yml .*-f what=hub-acr' \
    && sed -n '/^  next:/,$p' "$tr" | grep -q "needs.release.outputs.moved == 'true' || needs.hub.outputs.deployed == 'success'" \
    || { WHY="the train's next job does not dispatch release-images.yml (node on a move, hub-acr on a deploy)"; return 1; }
  # the AWS half is built next to its consumer: GitHub's runner, buildx, ECR — it
  # never needs the Shenzhen half (fleet-ack, ACR), which may lag or stay red
  local ecr tpl
  ecr=$(sed -n '/^  node-image-ecr:/,/^  node-image-aws:/p' "$ri" | grep -v '^ *#'); tpl=$(sed -n '/^  node-image-aws:/,/^  hub-acr:/p' "$ri")
  printf '%s\n' "$ecr" | grep -q '^    needs: \[still\]$' && printf '%s\n' "$ecr" | grep -q '^    runs-on: ubuntu-24.04$' \
    && printf '%s\n' "$ecr" | grep -q 'TRAIN_BUILD_WITH: buildx' && ! printf '%s\n' "$ecr" | grep -qE 'fleet-ack|hub-acr|FLEET_TRAIN_GIT_MIRROR|NODE_IMAGE_REPO }}' \
    && printf '%s\n' "$tpl" | grep -q '^    needs: \[node-image-ecr\]$' \
    || { WHY="the AWS node image still hangs on the Shenzhen half (fleet-ack / ACR / the cluster mirror) or is not built on GitHub's runner"; return 1; }
  # its jobs land on master's head — maybe the next train's TRAIN_SHA: never a gate of the move
  names=$(sed -n 's/^    name: //p' "$ri")
  while IFS= read -r n; do
    [ -n "$n" ] || continue
    grep -qF -- "--ignore-check '$n'" "$tr" || { WHY="release-images.yml's job «${n}» is not --ignore-check'ed by the move: a red one would hold the next train"; return 1; }
  done <<EOF
$names
EOF
  # the template only moves forward: --past and its checks before the box
  [ "$(grep -c 'fleet-train-superseded.sh "$SHA" --past' "$ri")" = 2 ] \
    && sed -n '/^  node-image-aws:/,$p' "$ri" | grep -B3 'fleet-hub-aws-deploy.sh node-image' | grep -q "steps.still.outputs.go == 'true'" \
    || { WHY="release-images.yml does not ask --past before building and again before the template"; return 1; }
  d=$(mktemp -d "${TMPDIR:-/tmp}/imglane.XXXXXX"); t0=$(now)
  ( export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
    export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
    git init -q -b master "$d/o" && cd "$d/o" || exit 1
    for c in A B C; do echo "$c" > f; git add f && git commit -qm "$c" && git rev-parse HEAD > "$d/$c"; done
    git clone -q "$d/o" "$d/co"
  ) || { WHY="could not build the rig repo"; rm -rf "$d"; return 1; }
  A=$(cat "$d/A") B=$(cat "$d/B") C=$(cat "$d/C")
  sup() {   # <stable> <sha> [--past] — sets rc
    git -C "$d/o" tag -f stable "$1" >/dev/null 2>&1
    out=$(cd "$d" && env -u FLEET_HUB_URL -u GITHUB_OUTPUT -u GITHUB_STEP_SUMMARY GIT_CONFIG_GLOBAL=/dev/null \
      bash "$BIN/fleet-train-superseded.sh" "$2" --dir "$d/co" ${3:+"$3"} 2>&1); rc=$?
  }
  sup "$B" "$B" --past; [ "$rc" = 1 ] || { WHY="--past: stable AT the release counted as past it ($rc): $out"; rm -rf "$d"; return 1; }
  sup "$B" "$B";        [ "$rc" = 0 ] || { WHY="without --past stable at the release is no longer superseded ($rc): $out"; rm -rf "$d"; return 1; }
  sup "$C" "$B" --past; [ "$rc" = 0 ] || { WHY="--past: a newer stable did not supersede an older release's image ($rc): $out"; rm -rf "$d"; return 1; }
  sup "$A" "$B" --past; [ "$rc" = 1 ] || { WHY="--past: an older stable superseded the release ($rc): $out"; rm -rf "$d"; return 1; }
  WHAT="节点镜像链与入口镜像大陆副本移出 release-train 车道（release-images.yml，next 派发；节点镜像最新者胜、只前进；副本几分钟后到、红了单独报）；--past：stable 在本版之后才算被超过"
  if command -v flock >/dev/null 2>&1; then
    # the box: the train's hub deploy and the template move at once — one after the other
    mkdir -p "$d/box/.git" "$d/box/deploy/aws/k3s-box"
    ( export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
      rm -rf "$d/box"; git init -q "$d/box" && mkdir -p "$d/box/deploy/aws/k3s-box"
      printf '#!/bin/bash\n[ "$1" = hold ] && exit 0\necho "start $(date +%%s.%%N)" >> "$FAKE_LOG"; sleep 1; echo "end $(date +%%s.%%N)" >> "$FAKE_LOG"\n' > "$d/box/deploy/aws/k3s-box/bootstrap.sh"
      git -C "$d/box" add -A && git -C "$d/box" commit -qm A ) >/dev/null 2>&1
    printf 'HUB_IMAGE=r/hub:a\n' > "$d/deploy.env"; : > "$d/log"
    box() { AWS_BOX_REPO_DIR="$d/box" AWS_BOX_CONF="$d/deploy.env" bash "$BIN/fleet-hub-aws-deploy.sh" script "$@" \
      | GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null FAKE_LOG="$d/log" bash > /dev/null 2>&1; }
    box deploy "$(git -C "$d/box" rev-parse HEAD)" r/hub:b & local p1=$!
    box node-image "r/node@sha256:$(printf '1%.0s' $(seq 64))" & local p2=$!
    wait "$p1"; wait "$p2"
    python3 - "$d/log" <<'PY' || { WHY="two box changes ran bootstrap.sh apply at once: $(tr '\n' ' ' < "$d/log")"; rm -rf "$d"; return 1; }
import sys
ev = [l.split() for l in open(sys.argv[1]) if l.strip()]
assert [e[0] for e in ev] == ["start", "end", "start", "end"], ev
PY
    grep -qx 'HUB_IMAGE=r/hub:b' "$d/deploy.env" && grep -q '^MANAGED_NODE_IMAGE=r/node@' "$d/deploy.env" \
      || { WHY="one of two box changes at once was lost: $(tr '\n' ' ' < "$d/deploy.env")"; rm -rf "$d"; return 1; }
    WHAT="${WHAT}；盒子上入口部署与模板同时到：后一个等前一个 apply 完，deploy.env 两项都在"
  fi
  SECS=$(since "$t0"); rm -rf "$d"
}

cred_run_drills "$0"
