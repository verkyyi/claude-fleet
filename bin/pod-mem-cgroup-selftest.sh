#!/bin/bash
# pod-mem-cgroup-selftest.sh — a person's pod reads memory off its OWN cgroup
# (issue #5789): bin/fleet-lib.sh's _fleet_cgroup_mem_v under fleet_mem_probe /
# _fleet_mem_probe_v / fleet_mem_total_mb / _fleet_mem_total_mb_v, and what
# fleet_machine_admit then says.
#
# The case that was wrong: after a moved transcript was unpacked, the pod's
# fleet container sat at memory.current 2.4 GiB of a 3 GiB limit while its
# processes used ~373 MB — the rest page cache. fleet-ops' reading (metrics-
# server's working set) and /proc/meminfo (the k3s node's) both said the wrong
# thing, and the pod held new sessions with 「暂停开新：内存紧张」.
#
#   A  not a pod (FLEET_USER_POD unset): the cgroup is never read — byte for
#      byte as before, the machine reading wins.
#   B  the issue's numbers: used = current − (active_file + inactive_file) ⇒
#      level 1, 87 % free, total 3072 MB — in every reader, ahead of a stale
#      pessimistic machine reading (working set: 20 % free).
#   C  fleet_machine_admit admits there; with no page cache to reclaim at the
#      same memory.current it holds (内存紧张) — the cache is what is free.
#   D  memory.max = max, or no cgroup files: the machine reading as before.
#   E  in a pod the absolute FLEET_ADMIT_RESERVE_MB defaults to 0 (the % floor
#      holds); set explicitly it still applies.
#
# Every file is a fixture under a sandbox dir (FLEET_MEM_CGROUP_DIR); no real
# cgroup, no live fleet.
set -uo pipefail
unset FLEET_ADMIT FLEET_ADMIT_MEM_FREE_PCT FLEET_ADMIT_PRESSURE FLEET_ADMIT_LOAD_PER_CORE \
      FLEET_LOADGEN_LOAD_PER_CORE FLEET_MEM_PROBE_CMD FLEET_LOAD_PROBE_CMD FLEET_USER_POD \
      FLEET_ADMIT_RESERVE_MB FLEET_ADMIT_HYST_MB FLEET_ADMIT_SESSION_MB FLEET_ADMIT_SESSION_MB_MIN \
      FLEET_ADMIT_SESSION_GROWTH FLEET_ADMIT_SETTLE_SECS FLEET_MEM_TOTAL_MB FLEET_MEM_PS_CMD \
      FLEET_CPU_BUSY_PROBE_CMD FLEET_ADMIT_CPU_BUSY FLEET_MAX_CPU_BUSY FLEET_ADMIT_LOAD_HARD_PER_CORE \
      FLEET_MACHINE_TASKS FLEET_MEM_CGROUP_DIR FLEET_ADMIT_POD_CPU 2>/dev/null
BIN="$(cd "$(dirname "$0")" && pwd)"
. "$BIN/selftest-lib.sh"
st_sandbox "${TMPDIR:-/tmp}/pod-mem-cgroup.XXXXXX"
CHECKS=0

GI=1073741824
CG="$WORK/cg"; mkdir -p "$CG" "$WORK/conf/cluster"
cgroup() {  # <memory.max> <memory.current> [<active_file> <inactive_file>]
  printf '%s\n' "$1" > "$CG/memory.max"
  printf '%s\n' "$2" > "$CG/memory.current"
  printf 'anon 391118848\nfile %s\nactive_file %s\ninactive_file %s\nshmem 0\n' \
    "$(( ${3:-0} + ${4:-0} ))" "${3:-0}" "${4:-0}" > "$CG/memory.stat"
}
# fleet-ops' reading of the same pod: metrics-server's working set (20 % free)
printf '{\n"v": 1,\n"ts": %s,\n"mem_probe": "1 20 0 0",\n"mem_total_mb": "3072",\n"load_per_core": "0.10"\n}\n' \
  "$(date +%s)" > "$WORK/conf/cluster/machine.json"

U=$(id -u)
PSSTUB="printf '101 1 $U 204800 01:00 claude\\n102 1 $U 163840 01:00 claude\\n'"
# lib <VAR=val …> -- <shell words> → stdout of the words, run against the lib
lib() {
  local a=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do a+=("$1"); shift; done; shift
  rm -rf "$WORK/t"; mkdir -p "$WORK/t"
  env ${a[@]+"${a[@]}"} FLEET_CONF_DIR="$WORK/conf" FLEET_MACHINE_TASKS=off FLEET_MEM_CGROUP_DIR="$CG" \
    FLEET_MEM_PS_CMD="$PSSTUB" FLEET_LOAD_PROBE_CMD='echo 0.10' FLEET_CPU_BUSY_PROBE_CMD='echo 0.05' \
    TMPDIR="$WORK/t" bash -c 'source "$1/fleet-lib.sh"; shift; eval "$*"' _ "$BIN" "$@"
}
readers='printf "%s|%s|" "$(fleet_mem_probe)" "$(fleet_mem_total_mb)"; _fleet_mem_probe_v; _fleet_mem_total_mb_v; printf "%s|%s" "$_fleet_mp" "$_fleet_mt"'
admit='out=$(fleet_machine_admit); printf "%s|%s" "$?" "$out"'

# the issue's pod: 3 GiB limit, 2.4 GiB charged, ~2.03 GiB of it file cache
cgroup $((3 * GI)) 2576980377 1100000000 1080000000

# ===== A: not a pod =============================================================
r=$(lib -- "$readers")
[ "$r" = "1 20 0 0|3072|1 20 0 0|3072" ] || st_fail "A not a pod: the machine reading, never the cgroup (got '$r')"
st_count

# ===== B: the pod reads its own cgroup ===========================================
r=$(lib FLEET_USER_POD=1 -- "$readers")
[ "$r" = "1 87 0 0|3072|1 87 0 0|3072" ] || st_fail "B the issue's pod reads 87 % free of 3072 MB in every reader (got '$r')"
st_count

# ===== C: admission ===============================================================
r=$(lib FLEET_USER_POD=1 -- "$admit")
[ "$r" = "0|" ] || st_fail "C the issue's pod (page cache, processes ~380 MB) must admit (got '$r')"
cgroup $((3 * GI)) 2576980377 0 0   # the same charge, all of it held by processes
r=$(lib FLEET_USER_POD=1 -- "$readers")
[ "$r" = "1 20 0 0|3072|1 20 0 0|3072" ] || st_fail "C no cache: 20 % free (got '$r')"
cgroup $((3 * GI)) $(( 3 * GI - 50000000 )) 0 0
r=$(lib FLEET_USER_POD=1 -- "$admit")
case "$r" in 1\|*内存紧张*critical*1%\ free*) ;; *) st_fail "C a pod at its limit with nothing to reclaim holds (got '$r')" ;; esac
st_count

# ===== D: no limit / no cgroup ======================================================
cgroup max 2576980377 1100000000 1080000000
r=$(lib FLEET_USER_POD=1 -- "$readers")
[ "$r" = "1 20 0 0|3072|1 20 0 0|3072" ] || st_fail "D memory.max=max: the machine reading (got '$r')"
rm -f "$CG"/memory.*
r=$(lib FLEET_USER_POD=1 -- "$readers")
[ "$r" = "1 20 0 0|3072|1 20 0 0|3072" ] || st_fail "D no cgroup files: the machine reading (got '$r')"
st_count

# ===== E: the reserve in a pod =========================================================
# 3072 MB pod, 1300 MB free: under the machine's 2048 MB reserve, over the 15 % floor
cgroup $((3 * GI)) $(( 3 * GI - 1300 * 1048576 )) 0 0
r=$(lib FLEET_USER_POD=1 FLEET_ADMIT_ROOM=hold FLEET_ADMIT_SESSION_MB=400 -- "$admit")
[ "$r" = "0|" ] || st_fail "E a pod keeps no 2 GB reserve by default (got '$r')"
r=$(lib FLEET_USER_POD=1 FLEET_ADMIT_ROOM=hold FLEET_ADMIT_SESSION_MB=400 FLEET_ADMIT_RESERVE_MB=2048 -- "$admit")
case "$r" in 1\|*2048\ MB\ kept\ back*) ;; *) st_fail "E an explicit FLEET_ADMIT_RESERVE_MB still applies in a pod (got '$r')" ;; esac
st_count

printf 'pod-mem-cgroup selftest: OK (%d checks)\n' "$CHECKS"
