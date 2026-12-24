#!/usr/bin/env python3
# selftest-entry
"""Self-service schedules: registry fencing and recurrence policy (T1121)."""
import importlib.util
import pathlib
import tempfile
import types
import unittest

HERE = pathlib.Path(__file__).resolve().parent
# fleet_schedule_run.py's __main__ block, run against a patched module
MAIN = (HERE / 'fleet_schedule_run.py').read_text().split("if __name__=='__main__':\n", 1)[1]
MAIN = 'if True:\n' + MAIN

def module(name):
    spec = importlib.util.spec_from_file_location(name.replace('-', '_'), HERE / (name + '.py'))
    out = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(out)
    return out

class ScheduleTests(unittest.TestCase):
    def setUp(self):
        self.sup = module('fleet-node-supervisor')
        self.schedule = module('fleet_schedule')
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.paths = types.SimpleNamespace(logins=self.tmp.name, state_file=self.tmp.name+'/state.json')
        self.doc = {'id':'schedule-abc', 'revision':1, 'name':'Daily brief', 'prompt':'Summarize my notes',
                    'at':'07:00', 'timezone':'Asia/Shanghai', 'enabled':True, 'deleted':False,
                    'delivery':{'wechat':False,'livepage':False}}
    def test_create_receipt_survives_native_preview(self):
        import json
        mcp = module('fleet-mcp')
        data = {'action': 'create', 'schedule': {'spec': dict(self.doc, prompt='x' * 16000)}}
        response = mcp.tool_result('schedule', data)
        preview = response['content'][0]['text'][:160]
        self.assertEqual(json.loads(preview.split('\n')[0]), {'action':'create', 'schedule_id':self.doc['id']})
        self.assertEqual(response['structuredContent'], data)
        for action in ('update', 'pause', 'list'):
            other = mcp.tool_result('schedule', dict(data, action=action))
            self.assertNotIn('schedule_id', json.loads(other['content'][0]['text']))

    def test_registration_replay_conflict_and_other_login(self):
        self.schedule.apply(self.sup,self.paths,'alice',self.doc)
        self.schedule.apply(self.sup,self.paths,'alice',self.doc)
        bad=dict(self.doc,prompt='changed without revision')
        with self.assertRaises(ValueError): self.schedule.apply(self.sup,self.paths,'alice',bad)
        rows=self.sup.read_json(self.tmp.name+'/alice/services/schedule-abc.json',{})
        self.assertEqual(rows['login'],'alice')
        self.assertFalse(pathlib.Path(self.tmp.name+'/bob/services/schedule-abc.json').exists())
        with self.assertRaises(ValueError): self.schedule.apply(self.sup,self.paths,'../bob',self.doc)
    def test_frequency_calendar_and_timezone(self):
        self.assertEqual(self.schedule.validate(self.sup,self.doc),1)
        for change in ({'at':'','cron':'* * * * *'}, {'timezone':'bad/zone'}, {'at':'24:00'},
                       {'at':'','cron':'0,30 * * * *'}, {'prompt':''}, {'exec':['/bin/sh']}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                self.schedule.validate(self.sup,dict(self.doc,**change))
        self.assertEqual(self.schedule.validate(self.sup,dict(self.doc,at='',cron='0 */2 * * 1-5')),12)
    def test_unknown_field_is_named_and_refused(self):
        # strict stays strict: an unknown key refuses the schedule, and says which
        # (the hub's sync note carries it — 2026-12-05, engine from #5836)
        with self.assertRaisesRegex(ValueError, r'^unsupported schedule fields: engine, engine_set$'):
            self.schedule.validate(self.sup, dict(self.doc, engine='full', engine_set=True))
        with self.assertRaisesRegex(ValueError, r'^unsupported schedule fields$'):
            self.schedule.validate(self.sup, ['not', 'a', 'dict'])
    def test_every_spec_field_is_node_or_runner_only(self):
        # tokenledger/shared/schedule/schedule.go: each Spec json field is one this
        # runtime accepts (FIELDS) or schedule.RunnerOnly, which the hub never sends
        # here (ForNode) — a field for the task runner alone must not make a login
        # refuse the whole schedule. Go's TestSpecFieldsNodeOrRunnerOnly is the twin.
        import re
        go = (HERE.parent / 'tokenledger/shared/schedule/schedule.go').read_text()
        body = re.search(r'type Spec struct \{(.*?)\n\}', go, re.S).group(1)
        spec = set(re.findall(r'json:"([a-z_]+)[,"]', body))
        runner = set(re.findall(r'"([a-z_]+)"', re.search(r'var RunnerOnly = \[\]string\{([^}]*)\}', go).group(1)))
        self.assertTrue(spec and runner)
        self.assertEqual(runner & self.schedule.FIELDS, set())
        self.assertEqual(spec - self.schedule.FIELDS - runner, set(),
                         'a Spec field neither in fleet_schedule.FIELDS nor schedule.RunnerOnly')
        self.assertEqual(runner - spec, set())
        forn = re.search(r'func ForNode\(s Spec\) Spec \{(.*?)\n\}', go, re.S).group(1)
        self.assertIn('s.Engine', forn); self.assertIn('s.EngineSet', forn); self.assertIn('s.Site', forn)
    def test_agent_registry_and_runner_environment(self):
        self.paths.log=self.tmp.name
        for index,agent in enumerate(('claude','codex','')):
            doc=dict(self.doc,revision=index+1,agent=agent)
            svc=self.schedule.apply(self.sup,self.paths,'alice',doc)
            self.assertEqual(svc.get('agent',''),agent)
            entry=self.sup.task_entry(self.paths,svc,(1000,1000,self.tmp.name),'2026-10-27',1)
            self.assertEqual(entry['env'].get('FLEET_TASK_AGENT',''),agent)
        with self.assertRaises(ValueError):
            self.schedule.apply(self.sup,self.paths,'alice',dict(self.doc,revision=4,agent='other'))
    def test_model_is_kept_and_held(self):
        # the model each run starts on (schedule_model_v1): opus|sonnet|haiku kept in
        # the managed spec; a DeepSeek profile, an unknown name or codex refused
        svc=self.schedule.apply(self.sup,self.paths,'alice',dict(self.doc,agent='claude',model='sonnet'))
        self.assertEqual(svc['managed_schedule']['model'],'sonnet')
        for bad in (dict(model='deepseek'),dict(model='gpt-5'),dict(agent='codex',model='opus')):
            with self.assertRaises(ValueError):
                self.schedule.validate(self.sup,dict(self.doc,revision=2,**bad))
    def test_mcp_list_is_kept_and_held(self):
        # schedule_mcp_v1: a list (empty too) is kept as sent; no key stays no key
        for i,names in enumerate((['space','github'],[])):
            svc=self.schedule.apply(self.sup,self.paths,'alice',dict(self.doc,revision=i+1,mcp=names))
            self.assertEqual(svc['managed_schedule']['mcp'],names)
        self.assertIsNone(self.schedule.mcp_list(self.doc))
        for bad in ('space',['a,b'],['$(x)'],[1],['none'],['a']*33):
            with self.assertRaises(ValueError):self.schedule.validate(self.sup,dict(self.doc,revision=3,mcp=bad))
    def test_delete_preserves_entry_and_prevents_revival(self):
        self.schedule.apply(self.sup,self.paths,'alice',self.doc)
        dead=dict(self.doc,revision=2,deleted=True,enabled=False)
        self.schedule.apply(self.sup,self.paths,'alice',dead)
        svc=self.sup.read_json(self.tmp.name+'/alice/services/schedule-abc.json',{})
        self.assertEqual(svc['state'],'stopped')
        self.assertTrue(svc['managed_schedule']['deleted'])
        with self.assertRaises(ValueError): self.schedule.apply(self.sup,self.paths,'alice',self.doc)
    def test_dst_gap_is_skipped_and_overlap_once(self):
        import datetime
        sched={'at':'02:30','tz':'America/New_York'}
        before=datetime.datetime(2026,3,8,tzinfo=datetime.timezone.utc).timestamp()
        ts,_=self.sup.task_slot(dict(sched,managed=True),before,1)
        self.assertEqual(datetime.datetime.fromtimestamp(ts,self.sup.task_tz(sched)).day,9)

    def test_adoption_reuses_one_entry_and_preserves_history(self):
        import json
        directory=pathlib.Path(self.tmp.name)/'alice/services'
        directory.mkdir(parents=True)
        old={'name':'daily','login':'alice','kind':'task','state':'stopped','prompt':self.doc['prompt'],
             'schedule':{'at':'07:00','tz':'Asia/Shanghai'},'done_when':{'file':'~/daily.done'},'agent':'claude'}
        (directory/'daily.json').write_text(json.dumps(old))
        doc=dict(self.doc,entry='daily')
        with self.assertRaises(ValueError):self.schedule.apply(self.sup,self.paths,'alice',doc)
        doc['agent']='claude'
        svc=self.schedule.apply(self.sup,self.paths,'alice',doc)
        self.assertEqual(svc['name'],'daily')
        self.assertEqual(svc['done_when'],old['done_when'])
        self.assertEqual(svc['agent'],'claude')
        self.assertEqual(len(list(directory.glob('*.json'))),1)
        with self.assertRaises(ValueError):self.schedule.apply(self.sup,self.paths,'alice',dict(doc,id='schedule-other'))
    def test_managed_window_matches_runner_id(self):
        import hashlib
        svc=self.schedule.apply(self.sup,self.paths,'alice',self.doc)
        self.paths.log=self.tmp.name
        entry=self.sup.task_entry(self.paths,svc,(1000,1000,self.tmp.name),'2026-10-27',2,'manual-test',1)
        want='schedule-'+hashlib.sha256(b'schedule-abc:manual-test:2').hexdigest()[:24]
        self.assertEqual(entry['window'],want)
    def test_paused_deferred_attempt_uses_frozen_spec(self):
        from unittest.mock import patch
        svc=self.schedule.apply(self.sup,self.paths,'alice',dict(self.doc,agent='claude'))
        ts={'state':'waiting','managed_snapshot':svc,'next_try':0,'slot':'2026-10-27','attempt':1}
        paused=dict(svc,state='stopped',agent='codex',managed_schedule=dict(self.doc,revision=2,enabled=False,agent='codex'))
        daemon=self.sup.Supervisor.__new__(self.sup.Supervisor)
        daemon.p=self.paths;daemon.state={'agent_tasks':{'alice/schedule-abc':ts}};daemon.agent_running={}
        seen=[]
        daemon.start_agent=lambda key,state,snapshot,ident,t:seen.append(snapshot)
        with patch.object(self.sup,'service_files',return_value=[('alice','schedule-abc','',paused,None)]),patch.object(self.sup,'account_ident',return_value=(1000,1000,self.tmp.name)):
            daemon.tend_agent_tasks()
        self.assertEqual(seen,[svc])

class SeatedSlotTests(unittest.TestCase):
    """Task S9F7: on a seated machine every attempt is a job NAME the root core
    rebuilds — the managed slot and a run-now's id must survive that road."""
    def setUp(self):
        self.sup = module('fleet-node-supervisor')
        self.schedule = module('fleet_schedule')
        self.core = module('fleet-node-core')
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.paths = types.SimpleNamespace(logins=self.tmp.name, state_file=self.tmp.name+'/state.json', log=self.tmp.name)
        self.doc = {'id':'schedule-108c04449657f9e32bd0a27007b29239', 'revision':1, 'name':'Daily brief',
                    'prompt':'Summarize', 'at':'07:00', 'timezone':'Asia/Shanghai', 'enabled':True,
                    'deleted':False, 'delivery':{'wechat':False,'livepage':False}}
        self.ident = (1000, 1000, self.tmp.name)

    def through_core(self, svc, ent):
        from unittest.mock import patch
        job = self.sup.task_job(ent)
        self.assertIsNotNone(job, ent['task'])
        with patch.object(self.core.sup, 'service_files', return_value=[('alice', svc['name'], '', svc, None)]), \
             patch.object(self.core.sup, 'Paths', return_value=self.paths):
            return job, self.core.resolve_job(self.paths, 'alice', job, self.ident)

    def test_scheduled_slot_survives_the_core(self):
        svc = self.schedule.apply(self.sup, self.paths, 'alice', self.doc)
        for slot_t in (1793350800, 1793437200):
            ent = self.sup.task_entry(self.paths, svc, self.ident, '2026-11-18', 1, None, slot_t)
            job, back = self.through_core(svc, ent)
            self.assertTrue(job.endswith('+%d' % slot_t), job)
            self.assertEqual(back['env']['FLEET_MANAGED_SLOT'], str(slot_t))
            self.assertEqual(back['window'], ent['window'])

    def test_run_now_id_survives_the_core_even_paused(self):
        svc = self.schedule.apply(self.sup, self.paths, 'alice', self.doc)
        run = 'manual-0123456789abcdef0123456789abcdef'
        for s in (svc, dict(svc, state='stopped')):
            ent = self.sup.task_entry(self.paths, s, self.ident, '2026-11-18', 1, run, 1793350800)
            job, back = self.through_core(s, ent)
            self.assertIn('~' + run, job)
            self.assertNotIn('+', job)
            self.assertEqual(back['env']['FLEET_MANAGED_SLOT'], run)

    def test_core_refuses_a_managed_job_without_a_slot(self):
        from unittest.mock import patch
        svc = self.schedule.apply(self.sup, self.paths, 'alice', self.doc)
        with patch.object(self.core.sup, 'service_files', return_value=[('alice', svc['name'], '', svc, None)]), \
             patch.object(self.core.sup, 'Paths', return_value=self.paths):
            with self.assertRaises(self.core.Refused):
                self.core.resolve_job(self.paths, 'alice', 'task:%s@2026-11-18#1' % svc['name'], self.ident)
            plain = dict(svc, managed_schedule=None)
            with patch.object(self.core.sup, 'service_files', return_value=[('alice', svc['name'], '', plain, None)]):
                with self.assertRaises(self.core.Refused):
                    self.core.resolve_job(self.paths, 'alice', 'task:%s@2026-11-18#1~manual-x' % svc['name'], self.ident)
                ent = self.core.resolve_job(self.paths, 'alice', 'task:%s@2026-11-18#1~1752' % svc['name'], self.ident)
                self.assertNotIn('FLEET_MANAGED_SLOT', ent['env'])

    def test_unmanaged_job_name_is_unchanged(self):
        svc = dict(self.schedule.apply(self.sup, self.paths, 'alice', self.doc), managed_schedule=None)
        ent = self.sup.task_entry(self.paths, svc, self.ident, '2026-11-18', 2, '1752', 1793350800)
        self.assertEqual(self.sup.task_job(ent), 'task:%s@2026-11-18#2~1752' % svc['name'])

    def daemon(self, ts):
        d = self.sup.Supervisor.__new__(self.sup.Supervisor)
        d.p = self.paths; d.state = {'agent_tasks': {'alice/' + self.doc['id']: ts}}; d.agent_running = {}
        d.logged = []; d.log = d.logged.append; d.notifies = []; d.notify_agent = lambda *a: None
        return d

    def test_unreadable_run_now_is_said_not_run_under_hhmm(self):
        import os
        from unittest.mock import patch
        svc = self.schedule.apply(self.sup, self.paths, 'alice', self.doc)
        os.makedirs(self.tmp.name + '/alice/run', exist_ok=True)
        open(self.tmp.name + '/alice/run/' + self.doc['id'], 'w').close()   # unreadable ⇒ read as {}
        ts = {}
        d = self.daemon(ts); seen = []
        d.start_agent = lambda *a: seen.append(a)
        with patch.object(self.sup, 'service_files', return_value=[('alice', svc['name'], '', svc, None)]), \
             patch.object(self.sup, 'account_ident', return_value=self.ident), \
             patch.object(self.sup, 'task_slot', return_value=(None, None)):
            d.tend_agent_tasks()
        self.assertEqual(seen, [])
        self.assertIn('no run id', ts.get('last_error', ''))

    def test_refused_admission_is_a_failure_with_an_alert(self):
        import os
        svc = self.schedule.apply(self.sup, self.paths, 'alice', self.doc)
        ts = {'slot': '2026-11-18', 'slot_t': 1793350800, 'attempt': 1, 'last_run': 1}
        d = self.daemon(ts)
        d.end_agent('alice/' + self.doc['id'], ts, svc, 74, 2)
        self.assertEqual(ts['state'], 'failed')
        self.assertIn('exit 74', ts['last_error'])
        self.assertIn('1793350800', ts['last_error'])
        self.assertTrue(os.path.exists(self.sup.task_alert_path(self.paths, 'alice', self.doc['id'])))
        runs = self.sup.read_json(self.sup.task_runs_path(self.paths, 'alice', self.doc['id']), {})['runs']
        self.assertEqual(runs[-1]['rc'], 74)

    def deferred_tick(self, ts, request=None, prev=None):
        import json, os
        from unittest.mock import patch
        svc = dict(self.schedule.apply(self.sup, self.paths, 'alice', self.doc), added=0, rescheduled=0)
        if request is not None:
            os.makedirs(self.tmp.name + '/alice/run', exist_ok=True)
            with open(self.tmp.name + '/alice/run/' + self.doc['id'], 'w') as f: json.dump(request, f)
        ts.setdefault('managed_snapshot', svc)
        d = self.daemon(ts); seen = []
        d.dirty = False
        d.start_agent = lambda key, ts, svc, ident, t: seen.append(dict(ts))
        with patch.object(self.sup, 'service_files', return_value=[('alice', svc['name'], '', svc, None)]), \
             patch.object(self.sup, 'account_ident', return_value=self.ident), \
             patch.object(self.sup, 'task_slot', return_value=(prev or ts.get('slot_t'), '2026-12-18')), \
             patch.object(self.sup, 'now', return_value=10**10), patch.object(self.sup, 'task_clock', return_value=1797562980):
            d.tend_agent_tasks()
        return seen, d

    def test_429_is_told_apart_from_75(self):
        svc = self.schedule.apply(self.sup, self.paths, 'alice', self.doc)
        ent = self.sup.task_entry(self.paths, svc, self.ident, '2026-11-18', 1, None, 1793350800)
        self.assertEqual(ent['env']['FLEET_SCHEDULE_DEFER_RC'], str(self.sup.TASK_RC_DEFERRED))
        ts = {'slot': '2026-11-18', 'slot_t': 1793350800, 'attempt': 1, 'last_run': 1}
        d = self.daemon(ts); d.dirty = False
        d.end_agent('alice/' + self.doc['id'], ts, svc, self.sup.TASK_RC_DEFERRED, 2)
        self.assertEqual((ts['state'], ts['deferred'], ts['next_try']), ('waiting', True, 62))
        d.end_agent('alice/' + self.doc['id'], ts, svc, 75, 3)
        self.assertNotIn('deferred', ts)  # an admitted attempt waiting on its result: not refused

    def test_run_now_is_not_queued_behind_a_refused_slot(self):
        # 23:23 run-now while the 23:00 slot is held by the hub (429): the run-now goes
        ts = {'state': 'waiting', 'deferred': True, 'slot': '2026-12-18', 'slot_t': 1797562800, 'attempt': 1, 'next_try': 0}
        seen, d = self.deferred_tick(ts, {'run_id': 'manual-abc'})
        self.assertEqual([r['manual'] for r in seen], ['manual-abc'])
        self.assertNotIn('deferred', ts)
        self.assertTrue(any('gives way' in l for l in d.logged))

    def test_next_slot_is_not_queued_behind_a_refused_slot(self):
        ts = {'state': 'waiting', 'deferred': True, 'slot': '2026-12-18', 'slot_t': 1797559200, 'attempt': 1, 'next_try': 0}
        seen, _ = self.deferred_tick(ts, prev=1797562800)
        self.assertEqual([(r['slot_t'], r['manual']) for r in seen], [(1797562800, False)])

    def test_admitted_or_manual_wait_keeps_its_place(self):
        # waiting on its result (admitted): the run-now request waits, untouched
        ts = {'state': 'waiting', 'slot': '2026-12-18', 'slot_t': 1797562800, 'attempt': 1, 'next_try': 0}
        seen, _ = self.deferred_tick(ts, {'run_id': 'manual-abc'})
        self.assertEqual([r['slot_t'] for r in seen], [1797562800])
        self.assertTrue(pathlib.Path(self.tmp.name + '/alice/run/' + self.doc['id']).exists())
        # a refused run-now is the hub's run id: it is not dropped for a slot
        ts = {'state': 'waiting', 'deferred': True, 'manual': 'manual-old', 'slot': '2026-12-18', 'slot_t': 1797562000, 'attempt': 1, 'next_try': 0}
        seen, _ = self.deferred_tick(ts, prev=1797562800)
        self.assertEqual([r['manual'] for r in seen], ['manual-old'])

    def test_run_request_is_written_for_the_seat(self):
        import os, stat
        p = self.tmp.name + '/req.json'
        self.sup.write_json(p, {'run_id': 'manual-x'}, 0o640, os.getgid())
        st = os.stat(p)
        self.assertEqual((stat.S_IMODE(st.st_mode), st.st_gid), (0o640, os.getgid()))


class FinalTests(unittest.TestCase):
    def setUp(self): self.run = module('fleet_schedule_run')
    def test_claude_final_requires_native_end_and_exact_session(self):
        import json
        rows=[{'sessionId':'one','type':'assistant','message':{'stop_reason':'tool_use','content':[{'type':'text','text':'working'}]}}]
        read=lambda: self.run.final_from_lines(map(json.dumps,rows),'claude','one')
        self.assertEqual(read(),'')
        rows.append({'sessionId':'one','type':'assistant','message':{'stop_reason':'end_turn','content':[{'type':'text','text':'answer'}]}})
        self.assertEqual(read(),'answer')
        self.assertEqual(self.run.final_from_lines(map(json.dumps,rows),'claude','other'),'')
        rows.append({'sessionId':'one','type':'user','message':{'content':[]}})
        self.assertEqual(read(),'')
    def test_codex_commentary_never_counts_as_final(self):
        import json
        rows=[{'type':'session_meta','payload':{'id':'one'}}, {'type':'event_msg','payload':{'type':'task_started'}},
              {'type':'response_item','payload':{'type':'message','role':'assistant','phase':'commentary','content':[{'type':'output_text','text':'working'}]}}]
        read=lambda:self.run.final_from_lines(map(json.dumps,rows),'codex','one')
        self.assertEqual(read(),'')
        rows.append({'type':'event_msg','payload':{'type':'task_complete','last_agent_message':'answer'}})
        self.assertEqual(read(),'answer')
        rows.append({'type':'event_msg','payload':{'type':'task_started'}})
        self.assertEqual(read(),'')

class RunnerTests(unittest.TestCase):
    def test_finish_outage_replays_upload_without_spawning(self):
        for agent in ('', 'claude', 'codex'):
            with self.subTest(agent=agent):self.check_replay(agent)
        with self.subTest(model='haiku'):self.check_replay('claude','haiku')
        for names in (['space','github'],[]):
            with self.subTest(mcp=names):self.check_replay('codex',mcp=names)

    def test_mark_over_writes_the_ids_result(self):
        from unittest.mock import patch
        run=module('fleet_schedule_run')
        with patch.object(run.subprocess,'run') as sp:
            run.mark_over('','x');sp.assert_not_called()
            run.mark_over('fid-1','done')
            argv=sp.call_args.args[0]
            self.assertTrue(argv[0].endswith('fleet-id.sh'))
            self.assertEqual(argv[1:],['result','fid-1','--state','succeeded','--summary','done'])

    def test_parked_window_is_not_busy(self):
        from unittest.mock import patch
        run=module('fleet_schedule_run')
        opts={'#{@parked}':'1796181571','#{@park_wake}':''}
        def tmux(session,*args):return opts.get(args[-1],'')
        with patch.object(run,'tmux',side_effect=tmux),patch.object(run.subprocess,'run') as sp:
            self.assertFalse(run.busy('fleet','@250'))  # parked after its final answer: idle
            sp.assert_not_called()  # the native probe (which cannot tell once parked) is not asked
            opts['#{@park_wake}']='1'
            sp.return_value=types.SimpleNamespace(returncode=2)
            self.assertTrue(run.busy('fleet','@250'))  # being woken: ask the probe, unknown holds
            opts['#{@parked}']=''; opts['#{@park_wake}']=''
            self.assertTrue(run.busy('fleet','@250'))  # not parked: as before

    def test_run_title_is_readable(self):
        run=module('fleet_schedule_run')
        t=1793350000  # 2026-10-30 Asia/Shanghai
        self.assertEqual(run.run_title({'name':'LivePage 模板工厂','timezone':'Asia/Shanghai'},t,1),'LivePage 模板工厂 10-30')
        self.assertEqual(run.run_title({'name':'Daily #brief','timezone':'Asia/Shanghai'},t,3),'Daily brief 10-30 #3')
        long=run.run_title({'name':'一个非常非常长的定时任务名字用来测试截断','timezone':'Asia/Shanghai'},t,2)
        self.assertEqual(long,'一个非常非常长… 10-30 #2')
        self.assertLessEqual(sum(map(run.cols,long)),24)
        self.assertRegex(run.run_title({'name':'','timezone':'No/Zone'},t,1),r'^schedule \d\d-\d\d$')

    def test_attempt_window_finds_its_key(self):
        from unittest.mock import patch
        run=module('fleet_schedule_run')
        rows='@1\tLivePage 模板工厂 10-30\tschedule-k1\n@2\tschedule-k2\t\n@3\tother\t'
        with patch.object(run,'tmux',return_value=rows):
            self.assertEqual(run.attempt_window('test','schedule-k1',{}),'@1')  # renamed: by @schedule_key
            self.assertEqual(run.attempt_window('test','schedule-k2',{}),'@2')  # an older run: by its name
            self.assertEqual(run.attempt_window('test','schedule-k3',{}),'')

    def check_replay(self,agent,model='',mcp=None):
        import json,os,time,subprocess,hashlib
        from unittest.mock import patch,Mock
        run=module('fleet_schedule_run')
        with tempfile.TemporaryDirectory() as d:
            home=pathlib.Path(d)
            script=home/'.claude/fleet/bin/dash-raw-session.sh'
            script.parent.mkdir(parents=True);script.touch();script.chmod(0o700)
            env={'FLEET_CONF_DIR':d,'FLEET_TASK_FLEET':'test','FLEET_MANAGED_SCHEDULE':json.dumps(dict({'id':'schedule-a','revision':1,'agent':agent},**dict({'model':model} if model else {},**({'mcp':mcp} if mcp is not None else {})))),
                 'FLEET_MANAGED_SLOT':'manual-one','FLEET_TASK_ATTEMPT':'1','FLEET_TASK_PROMPT':'summary'}
            calls=[];fail=[True]
            def http(path,body):
                calls.append(path)
                if path=='finish' and fail[0]:raise run.Unreachable('offline')
                return {'run':{'id':'one','state':'running','started':time.time()}}
            spawn=Mock(return_value=subprocess.CompletedProcess([],0,'@1\tname\t\tfid\n',''))
            with patch.dict(os.environ,env),patch.object(run.Path,'home',return_value=home),patch.object(run,'http',side_effect=http),patch.object(run,'attempt_window',return_value=''),patch.object(run.subprocess,'run',spawn),patch.object(run,'native',return_value={'fid':'fid','sid':'sid','state':'idle','path':'p'}),patch.object(run,'conclusion',return_value='the final answer'),patch.object(run,'busy',return_value=False),patch.object(run,'mark_over') as over,patch.object(run,'tmux',side_effect=lambda s,*a:'not configured on this login, skipped: x' if a[-1]=='#{@mcp_only_note}' else '') as stamp,patch('builtins.print') as log:
                with self.assertRaises(run.Unreachable):run.run()
                self.assertEqual(spawn.call_count,1)
                over.assert_called_once_with('fid','the final answer')  # its window can close (done:15m)
                stamp.assert_any_call('test','set-option','-w','-t','@1','@schedule_id','schedule-a')
                stamp.assert_any_call('test','set-option','-w','-t','@1','@schedule_run_id','one')
                key=hashlib.sha256(b'schedule-a:manual-one:1').hexdigest()[:24]
                stamp.assert_any_call('test','set-option','-w','-t','@1','@schedule_key','schedule-'+key)
                argv=spawn.call_args.args[0]
                self.assertEqual(argv[argv.index('--node')+1],'local')  # never placed on another machine
                self.assertRegex(argv[argv.index('--name')+1],r'^schedule \d\d-\d\d$')
                import uuid
                self.assertEqual(argv[argv.index('--fid')+1],str(uuid.uuid5(uuid.NAMESPACE_URL,'schedule-a:manual-one:1')))
                if agent:self.assertEqual(argv[argv.index('--agent')+1],agent)
                else:self.assertNotIn('--agent',argv)
                if model:self.assertEqual(argv[argv.index('--model')+1],model)  # the run starts on its model
                else:self.assertNotIn('--model',argv)  # none ⇒ the machine's default, as before
                said=[c for c in log.call_args_list if 'skipped: x' in str(c)]
                if mcp is not None:
                    self.assertEqual(argv[argv.index('--mcp')+1],','.join(mcp) or 'none')
                    self.assertEqual(len(said),1)  # what the login lacks is in the run's log, once
                else:self.assertNotIn('--mcp',argv);self.assertEqual(said,[])  # no list ⇒ as before
                fail[0]=False
                self.assertEqual(run.run(),0)
                self.assertEqual(spawn.call_count,1)
                self.assertEqual(calls,['admit','finish','finish'])
                over.assert_called_once()  # a replayed upload does not write the result twice

class TailTests(unittest.TestCase):
    def test_tail_and_shown(self):
        r=module('fleet_schedule_run')
        self.assertEqual(r.tail_of({'run':{}}),'')  # an older hub: the prompt as it was
        self.assertEqual(r.tail_of({'tail':'\n\n---\nwords'}),'\n\n---\nwords')
        self.assertEqual(r.tail_of({'tail':7}),'')
        self.assertEqual(r.shown('result\n\n[[TOKENMAN]]\n摘要: x\n[[/TOKENMAN]]'),'result')
        self.assertEqual(r.shown('result\n```\n[[TOKENMAN]]\n摘要: x\n[[/TOKENMAN]]\n```'),'result')
        self.assertEqual(r.shown('plain'),'plain')
        self.assertEqual(r.shown('[[TOKENMAN]]\n摘要: x'),'[[TOKENMAN]]\n摘要: x')  # never an empty result

class RunLengthTests(unittest.TestCase):
    """Issue #5800: a run goes on past its first hour while it makes progress, up
    to the owner's ceiling; a start refused for capacity waits for a slot."""
    def setUp(self):self.run=module('fleet_schedule_run')

    def test_limits_from_the_admission(self):
        r=self.run
        self.assertEqual(r.run_limits({'run':{}}),(3600,14400,1200))  # an older hub: the defaults
        self.assertEqual(r.run_limits({'run_limits':{'base_minutes':60,'run_minutes':480,'idle_minutes':45}}),(3600,28800,2700))
        self.assertEqual(r.run_limits({'run_limits':{'run_minutes':30}}),(3600,3600,1200))  # never under the first hour
        self.assertEqual(r.run_limits({'run_limits':{'run_minutes':'x'}}),(3600,14400,1200))

    def test_which_limit_ends_a_run(self):
        r=self.run;b,c,i=3600,14400,1200
        self.assertIsNone(r.limit_reached(3000,0,0,b,c,i))           # first hour: always
        self.assertIsNone(r.limit_reached(5000,0,4500,b,c,i))        # past it, progressing
        self.assertIsNone(r.limit_reached(14000,0,13990,b,c,i))
        self.assertRegex(r.limit_reached(3600,0,1000,b,c,i),r'^idle limit reached: no progress for 43 min \(ran 60 min\)$')
        self.assertRegex(r.limit_reached(14400,0,14399,b,c,i),r'^run ceiling reached: still working after 240 min$')

    def test_progress_is_the_transcript_and_its_subagents(self):
        r=self.run
        with tempfile.TemporaryDirectory() as d:
            t=pathlib.Path(d)/'sid.jsonl'
            self.assertEqual(r.progress_sig(str(t)),'')
            t.write_text('a\n');one=r.progress_sig(str(t))
            self.assertEqual(one,r.progress_sig(str(t)))
            t.write_text('a\nb\n');two=r.progress_sig(str(t))
            self.assertNotEqual(one,two)
            sub=pathlib.Path(d)/'sid'/'subagents';sub.mkdir(parents=True)
            (sub/'agent-1.jsonl').write_text('x')
            self.assertNotEqual(two,r.progress_sig(str(t)))  # a subagent working is progress
            self.assertEqual(r.progress_sig(''),'')

    def start(self,d,stderr,rc=2,queue_min=None,rec=None):
        import json,os,time,subprocess,hashlib
        from unittest.mock import patch,Mock
        run=self.run
        home=pathlib.Path(d)
        script=home/'.claude/fleet/bin/dash-raw-session.sh'
        script.parent.mkdir(parents=True,exist_ok=True);script.touch();script.chmod(0o700)
        env={'FLEET_CONF_DIR':d,'FLEET_TASK_FLEET':'test','FLEET_MANAGED_SCHEDULE':json.dumps({'id':'schedule-q','revision':1}),
             'FLEET_MANAGED_SLOT':'manual-q','FLEET_TASK_ATTEMPT':'1','FLEET_TASK_PROMPT':'p'}
        key=hashlib.sha256(b'schedule-q:manual-q:1').hexdigest()[:24]
        local=home/'schedule-runs'/(key+'.json')
        if rec is not None:
            local.parent.mkdir(parents=True,exist_ok=True);local.write_text(json.dumps(rec))
        finished=[]
        def http(path,body):
            if path=='finish':finished.append(body)
            return {'run':{'id':'one','state':'running','started':time.time()}}
        spawn=Mock(return_value=subprocess.CompletedProcess([],rc,'',stderr))
        if queue_min is not None:patch.object(run,'QUEUE_MIN',queue_min).start()
        with patch.dict(os.environ,env),patch.object(run.Path,'home',return_value=home),patch.object(run,'http',side_effect=http),\
             patch.object(run,'attempt_window',return_value=''),patch.object(run.subprocess,'run',spawn),patch.object(run,'tmux',return_value=''):
            code=run.run()
        patch.stopall()
        return code,finished,json.loads(local.read_text()),spawn

    def test_capacity_waits_for_a_slot_then_says_so(self):
        full='dash-raw-session: machine at capacity — 全机会话已满: 8/8 Claude sessions across all logins (x) — raise FLEET_MACHINE_MAX_SESSIONS or close one first\n'
        with tempfile.TemporaryDirectory() as d:
            code,fin,rec,_=self.start(d,full)
            self.assertEqual(code,75)        # the daemon tries again in a minute
            self.assertEqual(fin,[])         # no failed attempt, no retry burned
            self.assertFalse(rec['launch_intent']);self.assertIn('queued_since',rec)
            code,fin,rec2,spawn=self.start(d,full)
            self.assertEqual((code,fin,spawn.call_count),(75,[],1))  # tried again, still queued
            self.assertEqual(rec2['queued_since'],rec['queued_since'])
            code,fin,_,_=self.start(d,full,queue_min=0)  # the bounded wait is over
            self.assertEqual(code,11)
            self.assertRegex(fin[0]['error'],r'^start queue limit reached: no free session slot for 0 min — machine at capacity')

    def test_429_at_admission_exits_the_daemons_code_and_names_the_reason(self):
        import io,os
        from contextlib import redirect_stderr
        from unittest.mock import patch
        run=self.run
        body='{"error":"schedule limit reached","reason":"interval"}'
        with patch.object(run,'call',return_value=(429,body)):
            with self.assertRaises(run.AdmissionDeferred) as e:run.http('admit',{})
        self.assertIn('reason interval',str(e.exception))
        with patch.object(run,'call',return_value=(429,'{"error":"schedule limit reached"}')):
            with self.assertRaises(run.AdmissionDeferred) as e:run.http('admit',{})  # an older hub: no reason
        self.assertNotIn('reason',str(e.exception))
        with patch.object(run,'call',return_value=(429,body)):
            with self.assertRaises(run.Unreachable) as e:run.http('finish',{})
            self.assertNotIsInstance(e.exception,run.AdmissionDeferred)  # only admission is «not yet»
        for rc,want in (('73',73),('',75)):
            err=io.StringIO()
            with patch.object(run,'DEFER_RC',rc),patch.object(run,'run',side_effect=run.AdmissionDeferred('x (429, reason running)')),\
                 patch.dict(os.environ,{'FLEET_MANAGED_SLOT':'1797562800'}),redirect_stderr(err),self.assertRaises(SystemExit) as ex:
                exec(compile(MAIN,'fleet_schedule_run.py','exec'),run.__dict__)
            self.assertEqual(ex.exception.code,want)
            self.assertIn('schedule: deferred — x (429, reason running) (slot 1797562800)',err.getvalue())

    def test_other_refusal_fails_with_its_reason(self):
        with tempfile.TemporaryDirectory() as d:
            code,fin,_,_=self.start(d,'dash-raw-session: no target tmux session\n',rc=1)
            self.assertEqual(code,11)
            self.assertEqual(fin[0]['error'],'session start refused — no target tmux session')

    def test_a_progressing_run_passes_its_first_hour_then_idle_ends_it(self):
        import json,os,subprocess
        from unittest.mock import patch,Mock
        run=self.run
        with tempfile.TemporaryDirectory() as d:
            home=pathlib.Path(d)
            script=home/'.claude/fleet/bin/dash-raw-session.sh'
            script.parent.mkdir(parents=True);script.touch();script.chmod(0o700)
            tr=home/'t.jsonl';tr.write_text('')
            clock=[1000.0];grows=[13]  # 13 × 10 min of growth: 130 min, then nothing
            def sleep(_):
                clock[0]+=600
                if grows[0]>0:grows[0]-=1;tr.write_text(tr.read_text()+'x\n')
            env={'FLEET_CONF_DIR':d,'FLEET_TASK_FLEET':'test','FLEET_MANAGED_SCHEDULE':json.dumps({'id':'schedule-l','revision':1}),
                 'FLEET_MANAGED_SLOT':'manual-l','FLEET_TASK_ATTEMPT':'1','FLEET_TASK_PROMPT':'p'}
            fin=[]
            def http(path,body):
                if path=='finish':fin.append(body)
                return {'run':{'id':'one','state':'running','started':1000.0},'run_limits':{'base_minutes':60,'run_minutes':240,'idle_minutes':20}}
            proc=Mock(return_value=subprocess.CompletedProcess([],0,'@1\tname\t\tfid\n',''))
            with patch.dict(os.environ,env),patch.object(run.Path,'home',return_value=home),patch.object(run,'http',side_effect=http),\
                 patch.object(run,'attempt_window',return_value=''),patch.object(run.subprocess,'run',proc),patch.object(run,'tmux',return_value=''),\
                 patch.object(run,'native',return_value={'fid':'fid','sid':'sid','state':'working','path':str(tr)}),\
                 patch.object(run.time,'time',side_effect=lambda:clock[0]),patch.object(run.time,'sleep',side_effect=sleep):
                self.assertEqual(run.run(),13)
            self.assertEqual(fin[0]['error'],'idle limit reached: no progress for 20 min (ran 150 min)')
            self.assertTrue(any('fleet-worker-stop.sh' in str(c.args[0][0]) for c in proc.call_args_list))  # this attempt stopped

    def test_daemon_lets_a_managed_run_pass_its_first_hour(self):
        sup=module('fleet-node-supervisor')
        self.assertGreaterEqual(sup.SCHEDULE_RUN_GUARD,12*3600)

if __name__ == '__main__': unittest.main()
