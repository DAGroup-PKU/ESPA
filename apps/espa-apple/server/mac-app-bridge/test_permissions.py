"""Offline permission protocol/lifecycle tests: never query or prompt macOS."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import unittest
from unittest.mock import Mock
import permissions


class PermissionTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.state = Path(self.temp.name)/'private'
        self.calls = []
        self.now = 1000
        self.spawn = Mock()
        def call(app, ask=False):
            self.calls.append((app,ask))
            return {'id':app,'status':'allowed' if ask else 'not_determined','osStatus':0 if ask else -1744}
        self.controller = permissions.PermissionController(self.state,call,self.spawn,lambda:self.now)

    def tearDown(self): self.temp.cleanup()

    def test_status_is_readonly_never_asks_or_creates_state(self):
        result = self.controller.status()
        self.assertEqual(permissions.APPS,tuple(row['id'] for row in result['apps']))
        self.assertEqual(set((app,False) for app in permissions.APPS),set(self.calls))
        self.assertFalse(self.state.exists()); self.spawn.assert_not_called()

    def test_preflight_runs_in_parallel_with_no_asking(self):
        barrier = threading.Barrier(3)
        def call(app,ask=False):
            self.assertFalse(ask); barrier.wait(timeout=2)
            return {'id':app,'status':'denied'}
        self.controller.call = call
        self.assertTrue(all(row['status']=='denied' for row in self.controller.status()['apps']))

    def test_helper_is_fixed_allowlisted_and_bounded_without_shell(self):
        calls=[]
        def run(args,**kwargs):
            calls.append((args,kwargs))
            return subprocess.CompletedProcess(args,0,json.dumps({'id':'calendar','status':'not_determined','osStatus':-1744}).encode(),b'')
        self.assertEqual('not_determined',permissions.helper_call('calendar',runner=run)['status'])
        self.assertEqual([str(permissions.HELPER),'--permission-status','calendar'],calls[0][0])
        self.assertEqual(5,calls[0][1]['timeout']); self.assertNotIn('shell',calls[0][1])
        permissions.helper_call('calendar',ask=True,runner=run)
        self.assertEqual('--request-permission',calls[1][0][1]); self.assertEqual(125,calls[1][1]['timeout'])
        for app in ['Calendar','com.apple.iCal','system_events','mail;command']:
            with self.assertRaises(ValueError): permissions.helper_call(app,runner=run)
        self.assertEqual(2,len(calls))

    def test_native_failure_and_timeout_never_echo_raw_output_or_claim_allowed(self):
        cases=[subprocess.CompletedProcess([],1,b'private input',b'private stderr'),subprocess.CompletedProcess([],0,b'private input',b''),subprocess.CompletedProcess([],0,b'{"id":"mail","status":"allowed"}',b'')]
        for response in cases:
            result=permissions.helper_call('calendar',runner=lambda *_args,**_kw:response)
            self.assertEqual('error',result['status']); self.assertNotIn('private',json.dumps(result))
        def timeout(*_args,**_kw): raise subprocess.TimeoutExpired('fixture',125,output=b'private input')
        result=permissions.helper_call('mail',ask=True,runner=timeout)
        self.assertEqual('error',result['status']); self.assertNotIn('private',json.dumps(result))

    @unittest.skipUnless(os.name=='posix','POSIX flock job lifecycle')
    def test_explicit_request_returns_pending_before_any_permission_api(self):
        result=self.controller.request('calendar')
        self.assertEqual('pending',result['apps'][0]['status']); self.assertEqual([],self.calls)
        self.spawn.assert_called_once()
        args,kwargs=self.spawn.call_args
        self.assertEqual(['-B',str(Path(permissions.__file__).resolve()),'_work','--id',result['requestId']],args[0][1:])
        self.assertTrue(kwargs['start_new_session']); self.assertEqual('1',kwargs['env']['PYTHONDONTWRITEBYTECODE'])
        self.assertEqual(subprocess.DEVNULL,kwargs['stdout']); self.assertEqual(subprocess.DEVNULL,kwargs['stderr'])
        self.assertEqual(0o700,self.state.stat().st_mode & 0o777)
        self.assertEqual(0o600,(self.state/'request.json').stat().st_mode & 0o777)

    @unittest.skipUnless(os.name=='posix','POSIX flock job lifecycle')
    def test_duplicate_and_other_app_requests_do_not_start_more_prompts(self):
        first=self.controller.request('calendar')
        self.assertNotIn('busy',first)
        self.assertRegex(first['requestId'],r'^[a-f0-9]{32}$')
        for app in ['calendar','reminders','mail']:
            response=self.controller.request(app)
            self.assertEqual(first['requestId'],response['requestId'])
            self.assertIs(response['busy'],True)
            self.assertEqual([{'id':'calendar','status':'pending','message':'已有系统授权请求等待处理，请先在 Mac 上完成。'}],response['apps'])
        self.spawn.assert_called_once(); self.assertEqual([],self.calls)
        status=self.controller.status()
        self.assertEqual('pending',status['apps'][0]['status'])
        self.assertNotIn(('calendar',False),self.calls)
        self.assertFalse(any(ask for _,ask in self.calls))

    @unittest.skipUnless(os.name=='posix','POSIX flock job lifecycle')
    def test_worker_asks_once_for_recorded_target_and_not_on_stale_or_mismatched_id(self):
        request=self.controller.request('reminders')
        self.controller.work('0'*32); self.assertEqual([],self.calls)
        self.controller.work(request['requestId']); self.assertEqual([('reminders',True)],self.calls)
        self.controller.work(request['requestId']); self.assertEqual([('reminders',True)],self.calls)
        job=self.controller.job(); self.assertEqual('finished',job['state']); self.assertEqual('allowed',job['result']['status'])
        with self.assertRaises(ValueError): self.controller.work('../request')

    @unittest.skipUnless(os.name=='posix','POSIX flock job lifecycle')
    def test_stale_pending_is_error_without_reprompting_or_writing_on_status(self):
        request=self.controller.request('mail'); self.now+=136
        path=self.state/'request.json'; before=path.read_bytes()
        status=self.controller.status(); self.assertEqual('error',status['apps'][2]['status'])
        self.assertEqual(before,path.read_bytes()); self.spawn.assert_called_once()
        self.controller.work(request['requestId']); self.assertFalse(any(ask for _,ask in self.calls))

    @unittest.skipUnless(os.name=='posix','POSIX flock job lifecycle')
    def test_spawn_failure_is_terminal_and_does_not_fake_permission(self):
        self.spawn.side_effect=OSError('private process detail')
        result=self.controller.request('calendar')
        self.assertEqual('error',result['apps'][0]['status']); self.assertNotIn('private',json.dumps(result))
        self.assertEqual('finished',self.controller.job()['state'])

    @unittest.skipUnless(os.name=='posix','POSIX symlink protection')
    def test_symlink_state_and_job_are_not_followed(self):
        outside=Path(self.temp.name)/'outside';outside.mkdir();self.state.symlink_to(outside,target_is_directory=True)
        with self.assertRaises(ValueError):self.controller.request('calendar')
        self.assertEqual([],list(outside.iterdir()))
        self.state.unlink();self.state.mkdir()
        (self.state/'request.json').symlink_to(outside/'private.json')
        with self.assertRaises(ValueError):self.controller.request('calendar')
        self.assertFalse((outside/'private.json').exists())


if __name__=='__main__':unittest.main()
