"""Read exact native CronList evidence; never infer live tasks from CronCreate."""
import datetime
import json
import os
import re
from pathlib import Path
import subprocess
import sys
import time
import fleet_iso

from fleet_loop_mark import claude_tool_results, parse, prune
from fleet_cron import plan, next_fire, refresh


def refuse_durable(detail=''):
    raise ValueError('native durable task has no proven successor execution owner; '
                     'switch refused, source and native tasks stay running' + detail)


def durable_journal(fid):
    """The live durable handover of this lifelong identity, or None."""
    import fleet_transfer_durable as durable
    try:
        r = durable.read(durable.journal_path(fid))
    except ValueError:
        return None   # no lifelong identity, so no journal of its own
    return r if r and r.get('state') not in durable.TERMINAL else None


def check_durable_store(fid='', source_pid=None, project=None):
    """Persistence is not execution. Check even without a process-local marker:
    another session may have created this project's task. Never mutate the table
    or infer that an overdue task has already fired. A durable task may only move
    on the single-owner road (fleet_transfer_durable.py): the exact source's
    confirmed native CronDelete, recorded in its journal (#4280). <project> is the
    session's own directory — HOME, or the home base (#5716); HOME by default."""
    home = Path(project or Path.home()).resolve()
    try:
        data = json.loads((home/'.claude/scheduled_tasks.json').read_text())
    except FileNotFoundError:
        data = {'tasks': []}
    entries = data.get('tasks', data.get('jobs')) if isinstance(data, dict) else data
    if not isinstance(entries, list):
        raise ValueError('unknown native durable task table; execution owner cannot be verified')
    import fleet_transfer_durable as durable
    start = durable.proc_start(source_pid) if source_pid else ''
    source = dict(pid=int(source_pid), start=start) if start else None
    blocking, others = [], []
    for record in entries:
        project = record.get('createdInProject') if isinstance(record, dict) else None
        if not isinstance(project, str) or not Path(project).is_absolute():
            raise ValueError('unknown native durable task project; execution owner cannot be verified')
        if Path(project).resolve() != home:
            continue
        # Only this session's task (or one whose creator cannot be told) holds
        # this session's switch; another process's — a live session's own, or
        # an orphan whose creator is gone — is not this switch's to move (#4758).
        kind = durable.creator(record, source)
        (blocking if kind in ('mine', 'unknown') else others).append(durable.explain(record, kind))
    if others:
        # Never deleted or taken over here: it is the person's reminder. A Claude
        # session in HOME delivers it (or offers to catch it up); its creator's
        # session, if live, owns it; the person may CronDelete it.
        print('note: native durable task(s) not this session\'s, left in the table untouched: '
              + '; '.join(others) + ' — a Claude session in HOME delivers it (or offers to catch it up); '
              'to drop it, CronDelete it from a Claude session in HOME (the person\'s call)',
              file=sys.stderr)
    if blocking:
        refuse_durable(': ' + '; '.join(blocking) + ' — let it fire, CronDelete it, or move it on the '
                       'single-owner road (the source\'s cron export, or --durable-takeover)')
    journal = durable_journal(fid)
    if journal and journal['state'] != 'withdrawn':
        raise ValueError('native durable handover is %s: the source has not confirmed its native '
                         'CronDelete; switch refused' % journal['state'])
    return journal


def process_start(pid):
    text = subprocess.check_output(['ps','-p',str(pid),'-o','lstart='], text=True,
                                   env=dict(os.environ, LC_ALL='C'), timeout=5).strip()
    return datetime.datetime.strptime(text, '%a %b %d %H:%M:%S %Y').timestamp()


def rows(response):
    if isinstance(response, str):
        try:
            response = json.loads(response)
        except ValueError:
            # Native CronList is a text preview on some versions. It confirms
            # membership/recurrence, not the full truncated prompt or durability.
            parsed = []
            for line in response.strip().splitlines():
                match = re.fullmatch(r'([\w-]+) — (.+?) \((recurring|one-shot)\)( \[session-only\])?: (.+)', line)
                if not match:
                    raise ValueError('unrecognized CronList text; need exact task evidence')
                ident, cadence, kind, session_only, preview = match.groups()
                row = dict(id=ident, recurring=kind=='recurring', prompt_preview=preview)
                if len(cadence.split()) == 5: row['cron'] = cadence
                if session_only: row['durable'] = False
                parsed.append(row)
            if not parsed:
                raise ValueError('empty CronList text is not proof of no tasks')
            return parsed
    if isinstance(response, dict):
        response = response.get('jobs', response.get('tasks'))
    if not isinstance(response, list) or any(not isinstance(j, dict) for j in response):
        raise ValueError('ambiguous CronList task list')
    return response


def live_list(transcript, pid, now):
    start = process_start(pid)
    latest = None
    changed = False
    for name, inp, response, use_ts, result_ts in claude_tool_results(
            Path(transcript).read_text().splitlines(), ('CronList','CronCreate','CronDelete','ScheduleWakeup'), strict=True):
        at = fleet_iso.parse(result_ts).timestamp() if result_ts else 0
        if at < start:
            continue  # A previous native process's timers are not this process's.
        if name == 'CronList':
            latest = (response, at)
            changed = False
        else:
            changed = True
    if latest is None or changed or not 0 <= now-latest[1] <= 300:
        raise ValueError('fresh CronList from this exact live source is required (no later scheduler mutation)')
    return rows(latest[0])


def has_native_activity(transcript, pid):
    start = process_start(pid)
    for _, _, _, use_ts, result_ts in claude_tool_results(
            Path(transcript).read_text().splitlines(), ('CronList','CronCreate','CronDelete','ScheduleWakeup'), strict=True):
        at = fleet_iso.parse(result_ts).timestamp() if result_ts else None
        if at is None or at >= start:
            return True
    return False


def validate(raw, transcript, pid, sid, fid, mark, now=None, staging=None):
    """`staging`: the export's native durable records (before the source's
    CronDelete); None at cutover, where the withdrawn journal stands in."""
    journal = None if staging is not None else check_durable_store(fid, pid)
    durable_jobs = ({r['id']: r for r in staging} if staging is not None
                    else {j['id']: j for j in (journal or {}).get('jobs', [])})
    now = time.time() if now is None else now
    proof = raw.get('native_source', {})
    if (proof.get('pid') != int(pid) or proof.get('session_id') != sid or proof.get('fleet_id') != fid
            or proof.get('confirmed') is not True):
        raise ValueError('cron plan must be confirmed by the exact source process/session/fleet identity')
    native = live_list(transcript, pid, now)
    schedule = plan(raw, now)
    by_id = {str(j.get('id')):j for j in native}
    listed = set(by_id) if staging is not None else set(by_id) | set(durable_jobs)
    if (len(by_id) != len(native) or listed != {j['id'] for j in schedule['jobs']}
            or (staging is None and set(by_id) & set(durable_jobs))):
        raise ValueError('cron plan does not match the current native task identities')
    moved = []
    for job in schedule['jobs']:
        evidence = proof.get('job_evidence', {}).get(job['id'], {})
        if job['id'] in durable_jobs:
            # The full native record (export) or the journal's staged copy
            # (cutover) is the evidence; the job must match it exactly.
            import fleet_transfer_durable as durable
            want = (durable.job_for(durable_jobs[job['id']]) if staging is not None
                    else {k: durable_jobs[job['id']][k] for k in durable.job_for(durable_jobs[job['id']])})
            if {k: job[k] for k in want} != want or evidence.get('durable', {}).get('value') is not True:
                raise ValueError('durable cron job differs from its native record: ' + job['id'])
            if job['next_run_at'] is None or job['next_run_at'] <= now + 60:
                raise ValueError('durable cron task is no longer pending beyond the cutover margin')
            moved.append(job)
            continue
        original = by_id[job['id']]
        if (type(original.get('recurring')) is not bool
                or original['recurring'] != job['recurring']):
            raise ValueError('cron recurrence differs from the live task')
        # A durable record alone cannot prove execution after the source exits.
        durable = original.get('durable', evidence.get('durable', {}).get('value'))
        if type(durable) is not bool or ('durable' not in original and not evidence.get('durable', {}).get('source')):
            raise ValueError('cron native durability must be proven before handover')
        # Missing native timezone/expiry requires the source's explicit evidence,
        # never an interval or the marker's grace-extended expiry as a guess.
        for key in ('prompt', 'cron', 'timezone', 'expires_at', 'stop_when'):
            if key in original:
                if original[key] != job[key]:
                    raise ValueError('cron ' + key + ' differs from native evidence')
            elif evidence.get(key, {}).get('value') != job[key] or not evidence.get(key, {}).get('source'):
                raise ValueError('source evidence is required for cron ' + key)
        preview = original.get('prompt_preview')
        if preview and not job['prompt'].startswith(preview.removesuffix('…').removesuffix('...')):
            raise ValueError('full cron prompt disagrees with the current preview')
        if durable:
            refuse_durable()
        moved.append(job)
        if job['next_run_at'] is None or (not job['recurring'] and job['expires_at'] is not None and job['expires_at'] <= now):
            raise ValueError('cron task is no longer active')
        if job['next_run_at'] != next_fire(job, now):
            raise ValueError('cron plan no longer names the next native calendar round')
        if job['next_run_at'] <= now + 60:
            raise ValueError('native cron is due within the cutover margin; let that round finish before switching')
    marker = prune(parse(mark), int(now))
    marked = {j for j, _ in marker['ids']} - set(durable_jobs)
    if marker['next'] or not {j['id'] for j in moved} - set(durable_jobs) <= marked <= set(by_id):
        raise ValueError('native scheduler mark is unknown, mixed, or disagrees with CronList')
    schedule.update(jobs=moved)
    refresh(schedule)
    if durable_jobs:
        schedule['durable_ids'] = sorted(durable_jobs)
    return schedule


def export(jobs_file, session, pane):
    """Source-only preparation; never stops a native job or switches a pane."""
    if pane != os.environ.get('TMUX_PANE') or not os.environ.get('TMUX'):
        raise ValueError('export the cron plan from the owning source session')
    controller = Path(__file__).with_name('fleet-transfer.sh')
    source = json.loads(subprocess.check_output(
        ['bash',str(controller),'--session',session,'--window',pane,'--to','codex','--inspect'],
        text=True, timeout=30))
    if source['agent'] != 'claude':
        raise ValueError('native cron export requires the Claude source')
    def opt(key):
        return subprocess.check_output(['tmux','-L',session,'show-options','-wqv','-t',pane,'@'+key],
                                       text=True, timeout=5).strip()
    fid, mark = opt('fleet_id'), opt('loop')
    raw = json.loads(Path(jobs_file).read_text())
    proof = raw.setdefault('native_source', {})
    # The caller must supply confirmed=True and explicit per-job evidence;
    # source identity is read here, never supplied by an unrelated transcript.
    proof.update(pid=source['pid'], session_id=source['session_id'], fleet_id=fid)
    import fleet_transfer_durable as durable
    version = durable.transcript_version(source['transcript'])
    # Only the source's own durable records stage; another process's (live, or
    # an orphan whose creator is gone) stay in the table untouched (#4758).
    # the source's own project: HOME, or the home base (#5716)
    project = durable.norepo_project(source['transcript'])
    staging = (durable.inspect(project, source['pid'], version)['records'] if durable.tasks(
        durable.read(durable.native_paths(project)[0])) else None) or None
    if staging is not None:
        if durable_journal(fid) and durable_journal(fid)['state'] != 'staged':
            raise ValueError('an unresolved durable handover exists for this session; resolve it first')
    schedule = validate(raw, source['transcript'], source['pid'], source['session_id'], fid, mark,
                        staging=staging)
    root = Path(os.environ.get('FLEET_CONF_DIR', str(Path.home()/'.config/claude-fleet'))) / 'transfer-plans'
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    if not fid or any(c not in 'abcdefABCDEF0123456789-' for c in fid):
        raise ValueError('source lacks a valid lifelong identity')
    path = root / (fid + '.json')
    temp = path.with_suffix('.tmp')
    with temp.open('w') as f:
        os.chmod(temp, 0o600)
        json.dump(raw, f, ensure_ascii=False, indent=2)
    temp.replace(path)
    if staging is not None:
        jobs = [j for j in schedule['jobs'] if j['id'] in schedule.get('durable_ids', [])]
        journal = durable.stage(fid, project, source['pid'], source['session_id'], version, jobs,
                               source['transcript'])
        print('staged durable handover (inert until the switch activates it): ' + str(journal))
    print(path)
