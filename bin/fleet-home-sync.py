#!/usr/bin/env python3
"""fleet-home-sync.py — the home base ~/home follows its person (claude-fleet#5715, phase 2).

Each machine keeps ~/home (bin/fleet-home-base.sh) as a git repository; the hub keeps
one git bundle of it per person (/v1/node/home-base). A sync:

  1. commits what changed here — every file but the ignored ones (scratch/, the
     per-machine REPOS.md and .claude/settings.local.json, Playwright MCP's
     .playwright-mcp/ logs and snapshots). A file already synced that is now ignored
     leaves the synced tree, and stays on disk. A file whose new lines look
     like a secret (a token, a private key, a password value) is left uncommitted and
     named: it never reaches the hub;
  2. fetches the hub's bundle when its version moved, and merges it. memory/MEMORY.md
     merges as a union of lines. Any other file both sides changed keeps this
     machine's copy and puts the other beside it as `<file>.from-<host>`, with a note
     in inbox/ — both kept, the conflict in plain sight. A machine whose ~/home is
     still the untouched template simply takes the hub's history (a new or rebuilt
     machine gets everything back);
  3. sends a new bundle when this machine has commits the hub lacks, naming the
     version it merged; a 409 (another machine wrote first) goes round again, at most
     three times.

    tick     the base-sync daemon's call: a sync at most once per FLEET_HOME_SYNC_SECS
             (600); FLEET_HOME_SYNC=0 turns it off. Quiet: one line when it did something.
    sync     one sync now, whatever the clock says.
    status   the version this machine last merged, and whether it has unsent commits.

Nothing happens without ~/home, without git, or without a node token (a standalone
login: no hub). Exit 0 unless asked something impossible; every failure is one line.
"""
import base64
import fcntl
import hashlib
import json
import os
import re
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path

BIN = Path(__file__).absolute().parent
sys.path.insert(0, str(BIN))

HB = Path.home() / 'home'
TEMPLATE_MSG = 'fleet: home base'
IGNORE = ['scratch/', 'REPOS.md', '.claude/settings.local.json', '.DS_Store', '*.tmp', '.REPOS.md.tmp.*',
          '*.from-*.tmp', '.playwright-mcp/']
ATTRS = ['memory/MEMORY.md merge=union']
MAX_TRIES = 3
SECRET_RES = [re.compile(p) for p in (
    r'sk-[A-Za-z0-9_-]{20,}', r'sk-ant-[A-Za-z0-9_-]{20,}', r'gh[pousr]_[A-Za-z0-9]{30,}', r'github_pat_[A-Za-z0-9_]{30,}',
    r'A[KS]IA[0-9A-Z]{16}', r'AIza[0-9A-Za-z_-]{35}', r'xox[abpors]-[A-Za-z0-9-]{10,}',
    r'eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}',
    r'-----BEGIN [A-Z ]*PRIVATE KEY-----',
    r'(?i)(password|passwd|secret|token|api[_-]?key|密码|口令)\s*[:=]\s*["\']?[^\s"\']{24,}',
)]


class Skip(Exception):
    """Nothing to do here (no home base, no git, no hub): not a failure."""


def say(msg):
    print('home-sync: ' + msg)


def host():
    name = os.environ.get('FLEET_HOME_SYNC_HOST') or socket.gethostname().split('.')[0]   # the selftests' seam
    return re.sub(r'[^A-Za-z0-9._-]', '-', name)[:64] or 'machine'


def git(*args, check=True, input=None, binary=False):
    p = subprocess.run(['git', '-C', str(HB)] + list(args), input=input, capture_output=True,
                       text=not binary, timeout=120,
                       env=dict(os.environ, GIT_TERMINAL_PROMPT='0', GIT_MERGE_AUTOEDIT='no'))
    if check and p.returncode:
        err = p.stderr.decode('utf-8', 'replace') if binary else p.stderr
        raise RuntimeError('git %s: %s' % (args[0], err.strip().splitlines()[-1] if err.strip() else 'failed'))
    return p


def state_path():
    return HB / '.git' / 'fleet-home-sync.json'


def read_state():
    try:
        return json.loads(state_path().read_text())
    except (OSError, ValueError):
        return {}


def write_state(st):
    tmp = state_path().with_suffix('.tmp')
    tmp.write_text(json.dumps(st))
    tmp.replace(state_path())


def ensure_repo():
    if not HB.is_dir():
        raise Skip('no ~/home on this login')
    if subprocess.run(['git', '--version'], capture_output=True).returncode:
        raise Skip('no git')
    fresh = not (HB / '.git').exists()
    if fresh:
        git('init', '-q')
        git('symbolic-ref', 'HEAD', 'refs/heads/main')
    if not git('config', 'user.name', check=False).stdout.strip():
        git('config', 'user.name', 'fleet home sync (%s)' % host())
        git('config', 'user.email', 'home-sync@%s.fleet' % host())
    for name, lines in (('.gitignore', IGNORE), ('.gitattributes', ATTRS)):
        f = HB / name
        have = f.read_text().splitlines() if f.exists() else []
        missing = [l for l in lines if l not in have]
        if missing:
            f.write_text('\n'.join(have + missing) + '\n')
    if fresh:
        git('add', '-A')
        # Only a ~/home that is still fleet's untouched template may later be
        # replaced by the hub's history; one with anything of the person's in it
        # is merged like any other, never overwritten.
        git('commit', '-q', '--allow-empty', '-m', TEMPLATE_MSG if template_tree() else 'Start syncing this home base')


def template_tree():
    """The staged tree is fleet's template and nothing else: the ignore files and
    a CLAUDE.md as fleet-home-base.sh writes it, every directory empty."""
    files = [p for p in git('diff', '--cached', '--name-only', '-z').stdout.split('\0') if p]
    if sorted(set(files) - {'.gitignore', '.gitattributes'}) != ['CLAUDE.md']:
        return False
    try:
        text = (HB / 'CLAUDE.md').read_text(encoding='utf-8')
    except OSError:
        return False
    return text.startswith('# Home base\n') and 'fleet wrote it once' in text


def secret_hits():
    """Staged files whose added lines look like a secret → [path]."""
    hits = []
    for path in git('diff', '--cached', '--name-only', '-z').stdout.split('\0'):
        if not path:
            continue
        added = git('diff', '--cached', '-U0', '--', path, check=False).stdout
        lines = [l[1:] for l in added.splitlines() if l.startswith('+') and not l.startswith('+++')]
        if any(r.search(l) for l in lines for r in SECRET_RES):
            hits.append(path)
    return hits


def untrack_ignored():
    """Files committed before a pattern joined IGNORE leave the synced tree (the
    next commit removes them; the files here stay on disk). Nothing matches: no-op."""
    paths = git('ls-files', '-z', '-c', '-i', '--exclude-standard', check=False).stdout
    if paths.strip('\0'):
        git('--literal-pathspecs', 'rm', '-r', '-q', '--cached', '--ignore-unmatch',
            '--pathspec-from-file=-', '--pathspec-file-nul', input=paths, check=False)


def commit_local():
    untrack_ignored()
    git('add', '-A')
    held = secret_hits()
    for path in held:
        git('reset', '-q', '--', path)
    if held:
        say('not synced, looks like a secret: ' + ', '.join(held) + ' — describe where it lives instead')
    if git('diff', '--cached', '--quiet', check=False).returncode:
        n = len([p for p in git('diff', '--cached', '--name-only').stdout.splitlines() if p])
        git('commit', '-q', '-m', 'Sync %d file(s) from %s' % (n, host()))
        return n
    return 0


def is_template_only():
    """This ~/home holds nothing but fleet's first commit and no change since."""
    log = git('log', '--format=%s', check=False).stdout.splitlines()
    return log == [TEMPLATE_MSG] and not git('status', '--porcelain').stdout.strip()


def fake_hub(method, body):
    """FLEET_HOME_SYNC_FAKE_HUB=<dir>: the selftests' hub — the endpoint's rules
    (version check, 409 with the current version) over one JSON file."""
    f = Path(os.environ['FLEET_HOME_SYNC_FAKE_HUB']) / 'home-base.json'
    cur = json.loads(f.read_text()) if f.exists() else {'version': 0}
    if method == 'GET':
        return 200, cur
    if int(body['base']) != int(cur['version']):
        return 409, {'version': cur['version']}
    raw = base64.b64decode(body['bundle'])
    new = {'version': int(cur['version']) + 1, 'bundle': body['bundle'], 'host': body.get('host', ''),
           'sha256': hashlib.sha256(raw).hexdigest()}
    f.write_text(json.dumps(new))
    return 200, {k: v for k, v in new.items() if k != 'bundle'}


def hub_call(method, path, body=None):
    if os.environ.get('FLEET_HOME_SYNC_FAKE_HUB'):
        return fake_hub(method, body)
    import fleet_node_http as nh
    if not nh.usable() or not nh.pair():
        raise Skip('no hub for this login')
    try:
        code, text = nh.call(method, path, json.dumps(body) if body is not None else None)
    except nh.Unreachable as e:
        raise RuntimeError('hub unreachable: %s' % e)
    try:
        data = json.loads(text) if text.strip() else {}
    except ValueError:
        data = {}
    if code == 404 and 'no person' in text:
        raise Skip('this login is bound to no person')
    if code == 404:
        raise Skip('this hub keeps no home base yet')   # an older hub: quiet until it has the road
    return code, data


def merge_from(head):
    """Bring the hub's history in; returns the number of conflicts set aside."""
    raw = base64.b64decode(head['bundle'])
    if head.get('sha256') and hashlib.sha256(raw).hexdigest() != head['sha256']:
        raise RuntimeError('the hub bundle does not match its checksum')
    with tempfile.NamedTemporaryFile(dir=str(HB / '.git'), suffix='.bundle', delete=False) as f:
        f.write(raw)
        bundle = f.name
    try:
        git('fetch', '-q', bundle, '+refs/heads/main:refs/remotes/hub/main')
    finally:
        os.unlink(bundle)
    if is_template_only():
        git('reset', '-q', '--hard', 'refs/remotes/hub/main')
        say('took the home base from the hub (version %d)' % head['version'])
        return 0
    if git('merge-base', '--is-ancestor', 'refs/remotes/hub/main', 'HEAD', check=False).returncode == 0:
        return 0
    m = git('merge', '-q', '--no-edit', '--allow-unrelated-histories', 'refs/remotes/hub/main', check=False)
    if m.returncode == 0:
        return 0
    conflicted = [p for p in git('diff', '--name-only', '--diff-filter=U', '-z').stdout.split('\0') if p]
    if not conflicted:
        git('merge', '--abort', check=False)
        raise RuntimeError('merge failed: ' + (m.stderr.strip().splitlines() or ['?'])[-1])
    other = head.get('host') or 'hub'
    stamp = time.strftime('%Y-%m-%d')
    for path in conflicted:
        theirs = git('show', ':3:' + path, check=False, binary=True)
        git('checkout', '-q', '--ours', '--', path, check=False)
        if (HB / path).exists() or git('show', ':2:' + path, check=False).returncode == 0:
            git('add', '--', path, check=False)
        else:
            git('rm', '-q', '--cached', '--', path, check=False)
        if theirs.returncode == 0:
            side = HB / ('%s.from-%s' % (path, other))
            side.parent.mkdir(parents=True, exist_ok=True)
            side.write_bytes(theirs.stdout)
            git('add', '--', str(side.relative_to(HB)))
    note = HB / 'inbox' / ('%s-sync-conflict-%s.md' % (stamp, other))
    note.parent.mkdir(parents=True, exist_ok=True)
    with note.open('a', encoding='utf-8') as fh:
        fh.write('# Sync conflict with %s\n\nBoth machines changed these files. This machine kept its own '
                 'copy; the other one is beside it as `<file>.from-%s`. Merge by hand, then delete the '
                 '`.from-` file and this note.\n\n' % (other, other))
        fh.writelines('- `%s`\n' % p for p in conflicted)
    git('add', '--', str(note.relative_to(HB)))
    git('commit', '-q', '--no-edit', '-m', 'Merge the home base from %s (%d conflict(s) set aside)' % (other, len(conflicted)))
    say('%d conflict(s) with %s set aside: see %s' % (len(conflicted), other, note.relative_to(HB)))
    return len(conflicted)


def sync():
    ensure_repo()
    lock = open(HB / '.git' / 'fleet-home-sync.lock', 'w')
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        raise Skip('another sync is running')
    st = read_state()
    made = commit_local()
    did = []
    if made:
        did.append('committed %d' % made)
    for _ in range(MAX_TRIES):
        have = int(st.get('version') or 0)
        code, head = hub_call('GET', '/v1/node/home-base' + ('?have=%d' % have if have else ''))
        if code != 200:
            raise RuntimeError('hub read: HTTP %d %s' % (code, (head.get('error') or '')))
        version = int(head.get('version') or 0)
        if version and not head.get('unchanged'):
            merge_from(head)
            did.append('merged version %d' % version)
        st['version'] = version
        write_state(st)
        sent = git('rev-parse', '-q', '--verify', 'refs/remotes/hub/main', check=False).stdout.strip()
        if sent and sent == git('rev-parse', 'HEAD').stdout.strip():
            break
        if version and sent and git('merge-base', '--is-ancestor', 'HEAD', sent, check=False).returncode == 0:
            break
        with tempfile.NamedTemporaryFile(dir=str(HB / '.git'), suffix='.bundle', delete=False) as f:
            out = f.name
        try:
            git('bundle', 'create', '-q', out, 'main')
            raw = Path(out).read_bytes()
        finally:
            os.unlink(out)
        code, put = hub_call('PUT', '/v1/node/home-base',
                             {'base': version, 'bundle': base64.b64encode(raw).decode(), 'host': host()})
        if code == 409:
            continue   # another machine wrote first: read, merge, send again
        if code == 413:
            raise RuntimeError('the home base is over the hub limit (%d KiB): move large files out of ~/home'
                               % (len(raw) >> 10))
        if code != 200:
            raise RuntimeError('hub write: HTTP %d %s' % (code, (put.get('error') or '')))
        git('update-ref', 'refs/remotes/hub/main', 'HEAD')
        st['version'] = int(put['version'])
        write_state(st)
        did.append('sent version %d' % st['version'])
        break
    else:
        raise RuntimeError('the hub kept changing: gave up after %d tries, the next tick tries again' % MAX_TRIES)
    keep_dirs()
    if did:
        say(', '.join(did))


def keep_dirs():
    """git keeps no empty directory: taking or merging a history, or a deletion,
    can leave the template's folders gone. They are the layout CLAUDE.md promises."""
    for d in ('memory', 'inbox', 'projects', 'wiki', 'scratch'):
        (HB / d).mkdir(exist_ok=True)


def tick():
    if os.environ.get('FLEET_HOME_SYNC', '1') == '0' or not HB.is_dir():
        return
    every = int(os.environ.get('FLEET_HOME_SYNC_SECS', '600') or 600)
    stamp = HB / '.git' / 'fleet-home-sync.last'
    try:
        if time.time() - stamp.stat().st_mtime < every:
            return
    except OSError:
        pass
    if (HB / '.git').is_dir():
        stamp.touch()
    sync()
    stamp.touch()


def status():
    st = read_state() if (HB / '.git').is_dir() else {}
    unsent = ''
    if st:
        sent = git('rev-parse', '-q', '--verify', 'refs/remotes/hub/main', check=False).stdout.strip()
        unsent = 'no' if sent and git('merge-base', '--is-ancestor', 'HEAD', sent, check=False).returncode == 0 else 'yes'
    print(json.dumps({'home': str(HB), 'version': st.get('version', 0), 'unsent': unsent or None}))


def main():
    action = (sys.argv[1:] or ['sync'])[0]
    try:
        {'tick': tick, 'sync': sync, 'status': status}[action]()
    except KeyError:
        print('usage: fleet-home-sync.py tick | sync | status', file=sys.stderr)
        return 2
    except Skip as e:
        if action != 'tick':
            say('skip: %s' % e)
    except (RuntimeError, OSError, subprocess.SubprocessError, ValueError) as e:
        say('FAIL %s' % e)
    return 0


if __name__ == '__main__':
    sys.exit(main())
