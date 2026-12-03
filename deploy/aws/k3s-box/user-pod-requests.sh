#!/usr/bin/env bash
# user-pod-requests.sh — what people's pods ask of the k3s node(s), how many fit,
# and the ordered commands that move every pod to a new idle request without
# any pod losing its place (claude-fleet#5793). READ-ONLY: it runs `get` / `top`
# / `version` and PRINTS the write commands; a person (or the orchestrating
# session) reads them and runs them. deploy/aws/k3s-box/README.md «A full node».
#
#   user-pod-requests.sh [plan]   the node(s), every user pod, the fit, the commands
#   user-pod-requests.sh fit      the node(s) and the fit only
#
# Settings (environment):
#   NEW_CPU / NEW_MEMORY       the fleet container's new request   (50m / 512Mi:
#                              render.py USER_POD_REQUESTS)
#   SSHD_CPU / SSHD_MEMORY     the sshd container's                (10m / 32Mi:
#                              render.py POD_SSHD_REQUESTS)
#   HEADROOM_CPU / HEADROOM_MEMORY  kept free for a hub release's surge pod and
#                              a control pod's restart (700m / 1Gi — README «Cost»)
#   NS                         fleet-workers
#
# Why this order (a Recreate roll gives its slot up; a Pending pod may take it —
# u-uhrd2v5y5s on 2026-12-03):
#   1. the template first: every pod made from now on asks the new request;
#   2. the PENDING pods' Deployments: they hold no place, so recreating them
#      loses nothing — and they will wait at the small size, never start big;
#   3. the RUNNING pods shrink IN PLACE (the pod's resize subresource,
#      Kubernetes ≥ 1.33): no restart, no session touched, room appears at once
#      and the waiting pods start; each Deployment catches up at its next roll
#      (roll-user-pod carries the template's requests, at an idle moment — the
#      hub never rolls a busy pod, nor any pod while its cluster is full).
set -euo pipefail

NS=${NS:-fleet-workers}
NEW_CPU=${NEW_CPU:-50m}
NEW_MEMORY=${NEW_MEMORY:-512Mi}
SSHD_CPU=${SSHD_CPU:-10m}
SSHD_MEMORY=${SSHD_MEMORY:-32Mi}
HEADROOM_CPU=${HEADROOM_CPU:-700m}
HEADROOM_MEMORY=${HEADROOM_MEMORY:-1Gi}

k() { if command -v k3s >/dev/null 2>&1; then k3s kubectl "$@"; else kubectl "$@"; fi; }

mode=${1:-plan}
case $mode in plan|fit) ;; *) echo "usage: user-pod-requests.sh [plan|fit]" >&2; exit 2 ;; esac

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
k version -o json > "$tmp/version.json" 2>/dev/null || echo '{}' > "$tmp/version.json"
k get nodes -o json > "$tmp/nodes.json"
k get pods -A -o json > "$tmp/pods.json"
k top pod -n "$NS" --containers --no-headers > "$tmp/top.txt" 2>/dev/null || : > "$tmp/top.txt"

python3 - "$tmp" "$mode" "$NS" "$NEW_CPU" "$NEW_MEMORY" "$SSHD_CPU" "$SSHD_MEMORY" "$HEADROOM_CPU" "$HEADROOM_MEMORY" <<'PY'
import json, re, sys

d, mode, ns, ncpu, nmem, scpu, smem, hcpu, hmem = sys.argv[1:]


def cpu(q):
    q = str(q or '0')
    if q.endswith('n'):
        return int(q[:-1]) / 1e6
    if q.endswith('u'):
        return int(q[:-1]) / 1e3
    if q.endswith('m'):
        return float(q[:-1])
    return float(q) * 1000


UNIT = {'Ki': 1 / 1024, 'Mi': 1, 'Gi': 1024, 'Ti': 1024 * 1024, 'K': 1e3 / 2**20, 'M': 1e6 / 2**20, 'G': 1e9 / 2**20}


def mem(q):
    q = str(q or '0')
    for u, f in UNIT.items():
        if q.endswith(u):
            return float(q[:-len(u)]) * f
    return float(q) / 2**20


def pod_req(p):
    """A pod's scheduling request: max(each init container, sum of containers)."""
    sp = p['spec']
    s_c = sum(cpu(((c.get('resources') or {}).get('requests') or {}).get('cpu')) for c in sp.get('containers', []))
    s_m = sum(mem(((c.get('resources') or {}).get('requests') or {}).get('memory')) for c in sp.get('containers', []))
    for c in sp.get('initContainers') or []:
        r = (c.get('resources') or {}).get('requests') or {}
        if c.get('restartPolicy') == 'Always':  # a native sidecar adds
            s_c += cpu(r.get('cpu'))
            s_m += mem(r.get('memory'))
        else:
            s_c, s_m = max(s_c, cpu(r.get('cpu'))), max(s_m, mem(r.get('memory')))
    return s_c, s_m


ver = json.load(open(d + '/version.json')).get('serverVersion') or {}
minor = int(re.sub(r'\D.*', '', ver.get('minor', '0') or '0') or 0)
nodes = json.load(open(d + '/nodes.json'))['items']
pods = [p for p in json.load(open(d + '/pods.json'))['items'] if p['status'].get('phase') in ('Pending', 'Running')]
top = {}
for line in open(d + '/top.txt'):
    f = line.split()
    if len(f) >= 4:
        top[(f[0], f[1])] = (cpu(f[2]), mem(f[3]))

user = [p for p in pods if p['metadata']['namespace'] == ns and (p['metadata'].get('labels') or {}).get('fleet/role') == 'user']
other = [p for p in pods if p not in user and p['spec'].get('nodeName')]

print('== nodes  (Kubernetes %s.%s — in-place resize %s)' % (ver.get('major', '?'), ver.get('minor', '?'),
      'available' if minor >= 33 else 'NOT available (< 1.33): see «no in-place resize» below'))
alloc_c = alloc_m = 0
for n in nodes:
    a = n['status']['allocatable']
    ready = any(c['type'] == 'Ready' and c['status'] == 'True' for c in n['status'].get('conditions', []))
    sched = not n['spec'].get('unschedulable')
    used = [pod_req(p) for p in pods if p['spec'].get('nodeName') == n['metadata']['name']]
    rc, rm = sum(u[0] for u in used), sum(u[1] for u in used)
    print('  %-28s %s  cpu %5.0fm/%5.0fm (%3.0f%%)  memory %6.0fMi/%6.0fMi (%3.0f%%)' % (
        n['metadata']['name'], ('Ready' if ready else 'NotReady') + ('' if sched else ',cordoned'),
        rc, cpu(a['cpu']), 100 * rc / cpu(a['cpu']), rm, mem(a['memory']), 100 * rm / mem(a['memory'])))
    if ready and sched:
        alloc_c += cpu(a['cpu'])
        alloc_m += mem(a['memory'])

oc = sum(pod_req(p)[0] for p in other)
om = sum(pod_req(p)[1] for p in other)
per_c = cpu(ncpu) + cpu(scpu)
per_m = mem(nmem) + mem(smem)
room_c = alloc_c - oc - cpu(hcpu)
room_m = alloc_m - om - mem(hmem)
fit_c, fit_m = int(room_c // per_c), int(room_m // per_m)
pending = [p for p in user if p['status'].get('phase') == 'Pending']
running = [p for p in user if p['status'].get('phase') == 'Running']
print('\n== fit at the new request (fleet %s/%s + sshd %s/%s = %.0fm / %.0fMi a pod)' % (ncpu, nmem, scpu, smem, per_c, per_m))
print('  the rest of the cluster asks %.0fm / %.0fMi; kept free %s / %s' % (oc, om, hcpu, hmem))
print('  pods that fit: %d by cpu, %d by memory  =>  %d   (standing now: %d running + %d pending = %d)' % (
      fit_c, fit_m, min(fit_c, fit_m), len(running), len(pending), len(user)))
if user:
    uc = [top[(p['metadata']['name'], 'fleet')] for p in running if (p['metadata']['name'], 'fleet') in top]
    if uc:
        print('  measured fleet containers: cpu %.0f–%.0fm (mean %.0fm), memory %.0f–%.0fMi (mean %.0fMi), %d pods' % (
              min(u[0] for u in uc), max(u[0] for u in uc), sum(u[0] for u in uc) / len(uc),
              min(u[1] for u in uc), max(u[1] for u in uc), sum(u[1] for u in uc) / len(uc), len(uc)))
short = len(user) - min(fit_c, fit_m)
print('  %s' % ('a second node is needed now: %d pod(s) over' % short if short > 0 else
               'room for %d more before a second node is needed' % -short))
if mode == 'fit':
    sys.exit(0)

print('\n== user pods')
for p in sorted(user, key=lambda p: (p['status'].get('phase'), p['metadata']['name'])):
    name = p['metadata']['name']
    reqs = {c['name']: ((c.get('resources') or {}).get('requests') or {}) for c in p['spec']['containers']}
    u = top.get((name, 'fleet'))
    print('  %-34s %-8s fleet %s/%s sshd %s/%s%s' % (
        name, p['status'].get('phase'), reqs.get('fleet', {}).get('cpu'), reqs.get('fleet', {}).get('memory'),
        reqs.get('sshd', {}).get('cpu'), reqs.get('sshd', {}).get('memory'),
        '  use %.0fm/%.0fMi' % u if u else ''))

dep_patch = json.dumps({'spec': {'template': {'spec': {'containers': [
    {'name': 'fleet', 'resources': {'requests': {'cpu': ncpu, 'memory': nmem}}},
    {'name': 'sshd', 'resources': {'requests': {'cpu': scpu, 'memory': smem}}}]}}}}, separators=(',', ':'))
pod_patch = json.dumps({'spec': {'containers': [
    {'name': 'fleet', 'resources': {'requests': {'cpu': ncpu, 'memory': nmem}}},
    {'name': 'sshd', 'resources': {'requests': {'cpu': scpu, 'memory': smem}}}]}}, separators=(',', ':'))


def owner(p):
    return (p['metadata'].get('labels') or {}).get('fleet/pod') or ''


def asks(p):
    r = {c['name']: ((c.get('resources') or {}).get('requests') or {}) for c in p['spec']['containers']}
    return (r.get('fleet', {}).get('cpu'), r.get('fleet', {}).get('memory'),
            r.get('sshd', {}).get('cpu'), r.get('sshd', {}).get('memory'))


want = (ncpu, nmem, scpu, smem)
K = 'k3s kubectl -n %s' % ns
print('\n== the commands, in this order (nothing above was changed)')
print('# 1. the template: new pods ask the new request')
print("sudo sed -i 's/^USER_POD_REQUESTS=.*/USER_POD_REQUESTS=cpu=%s,memory=%s/' /etc/fleet-core/deploy.env"
      "  # add the line if it is not there" % (ncpu, nmem))
print('sudo bash -c \'. /etc/fleet-core/deploy.env; "${REPO_DIR:-/opt/claude-fleet}/deploy/aws/k3s-box/bootstrap.sh" template\''
      '   # a checkout before #5793 has no `template`: use `apply`')
print("%s get configmap fleet-provisioner -o jsonpath='{.data.template\\.json}' | python3 -c "
      "'import json,sys; print(json.load(sys.stdin)[\"user_pod\"][\"requests\"])'" % K)
print('\n# 2. the waiting pods (they hold no place: recreated small, they wait small)')
todo = sorted(set(owner(p) for p in pending if owner(p) and asks(p) != want))
if todo:
    print("DP='%s'" % dep_patch)
for o in todo:
    print('%s patch deploy %s --type strategic -p "$DP"' % (K, o))
if not todo:
    print('#   none')
print('\n# 3. the running pods shrink in place — no restart (RESTARTS must not move)')
todo = [p for p in running if asks(p) != want]
if minor < 33:
    print('#   NOT on this cluster (< 1.33). «no in-place resize»: README «A full node».')
else:
    if todo:
        print("PP='%s'" % pod_patch)
    for p in sorted(todo, key=lambda p: p['metadata']['name']):
        print('%s patch pod %s --subresource resize -p "$PP"' % (K, p['metadata']['name']))
    if not todo:
        print('#   none')
print('\n# 4. read back: every user pod Running, none Pending, restarts unchanged')
print("%s get pods -l fleet/role=user -o custom-columns=POD:.metadata.name,PHASE:.status.phase,"
      "RESTARTS:.status.containerStatuses[0].restartCount,CPU:.spec.containers[0].resources.requests.cpu,"
      "MEM:.spec.containers[0].resources.requests.memory" % K)
print('sudo bash -c \'. /etc/fleet-core/deploy.env; "${REPO_DIR:-/opt/claude-fleet}/deploy/aws/k3s-box/user-pod-requests.sh" fit\'')
PY
