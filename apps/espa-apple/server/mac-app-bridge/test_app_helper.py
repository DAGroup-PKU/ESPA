"""Compile and check the actual signed native protocol without opening any apps."""
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from install import APP_HELPER_NAME, APP_HELPER_EXECUTABLE, prepare_app_helper


@unittest.skipUnless(sys.platform == "darwin", "macOS OSAKit compile/protocol tests")
class AppHelperTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory(prefix="dapa-app-helper-test-")
        cls.directory = Path(cls.temp.name)
        source = Path(__file__).resolve().parent
        # Always build a separate fixture bundle; never launch the installed helper.
        package = cls.directory/"source"
        package.mkdir()
        for name in ("app_bridge.swift", "apps.js", "app-bridge.entitlements.plist"):
            shutil.copyfile(source/name,package/name)
        prepare_app_helper(package,cls.directory)
        cls.executable = cls.directory/APP_HELPER_NAME/"Contents/MacOS"/APP_HELPER_EXECUTABLE

    @classmethod
    def tearDownClass(cls):
        cls.temp.cleanup()

    def invoke(self, data, flags=("--validate-only",)):
        body = data if isinstance(data,str) else json.dumps(data,ensure_ascii=False)
        result = subprocess.run([str(self.executable),*flags],input=body,capture_output=True,text=True,timeout=15)
        self.assertNotIn("private fixture",result.stderr)
        return result.returncode,json.loads(result.stdout)

    def test_actual_osakit_passes_data_to_fixed_run_handler_without_application_access(self):
        result = subprocess.run([str(self.executable),"--self-test"],capture_output=True,text=True,timeout=15)
        self.assertEqual(0,result.returncode,result.stdout)
        self.assertEqual({"status":"protocol_ok","protocol":1,"argument_length":len('quote"\\;\n中文')},json.loads(result.stdout))

    def test_permission_status_mapping_without_os_queries_or_prompts(self):
        result = subprocess.run([str(self.executable),'--permission-protocol-test'],capture_output=True,text=True,timeout=5)
        self.assertEqual(0,result.returncode)
        data = json.loads(result.stdout)
        self.assertEqual(['allowed','denied','not_determined','error','error'],[row['status'] for row in data['mapping']])
        self.assertEqual([0,-1743,-1744,-600,-1],[row['osStatus'] for row in data['mapping']])
        self.assertEqual(['mail'],data['flow']['prepared'])
        self.assertEqual(['com.apple.mail:check','com.apple.mail:ask'],data['flow']['queried'])
        self.assertEqual('not_determined',data['flow']['status']['status'])
        self.assertEqual('allowed',data['flow']['request']['status'])
        self.assertEqual(-600,data['flow']['failedLaunch']['osStatus'])
        for flag in ['--permission-status','--request-permission']:
            for target in ['system_events','com.apple.iCal','calendar;private fixture']:
                code,data = self.invoke('',flags=(flag,target))
                self.assertEqual(1,code)
                self.assertEqual('unsupported_permission_target',data['error']['code'])

    def test_supported_schemas_validate_without_executing(self):
        cases = [
            ("Mail","mail_accounts",{}),
            ("Mail","mail_send",{"request_id":"fixture-mail-1","sender":"sender@example.test","to":["recipient@example.test"],"subject":"Fixture","body":"quote\"; private fixture"}),
            ("Calendar","calendar_lists",{}),
            ("Calendar","calendar_get",{"calendar_id":"fixture-calendar","event_id":"fixture-event"}),
            ("Calendar","calendar_create",{"request_id":"fixture-event-1","calendar_id":"fixture-calendar","title":"Fixture","start":"2026-11-17T10:00:00+08:00","end":"2026-11-17T11:00:00+08:00","reminder_minutes":5}),
            ("Reminders","reminder_lists",{}),
            ("Reminders","reminder_get",{"list_id":"fixture-list","reminder_id":"fixture-reminder"}),
            ("Reminders","reminder_create",{"request_id":"fixture-reminder-1","list_id":"fixture-list","title":"Fixture","due":"2026-11-17T10:00:00+08:00"})]
        for app,operation,args in cases:
            with self.subTest(operation=operation):
                code,result = self.invoke({"app":app,"operation":operation,"arguments":args})
                self.assertEqual(0,code,result)
                self.assertEqual({"status":"input_validated","executed":False},result)

    def test_arbitrary_apps_code_fields_and_mismatched_operations_are_refused(self):
        base = {"app":"Calendar","operation":"calendar_lists","arguments":{}}
        for value in ({**base,"app":"System Events"}, {**base,"operation":"doShellScript"}, {**base,"operation":"mail_accounts"}, {**base,"script":"private fixture"}, {**base,"arguments":{"code":"private fixture"}}, {**base,"arguments":[]}, {**base,"app":"com.apple.iCal"}):
            with self.subTest(value=value):
                code,result = self.invoke(value,flags=())
                self.assertEqual(1,code)
                self.assertEqual("unsupported_operation_or_arguments",result["error"]["code"])
                self.assertNotIn("private fixture",json.dumps(result))

    def test_oversize_invalid_json_and_cli_arguments_are_refused_without_echo(self):
        for body in ("private fixture", "[1]", '{"a":"'+"x"*131072+'"}'):
            code,result = self.invoke(body,flags=())
            self.assertEqual(1,code)
            self.assertNotIn("private fixture",json.dumps(result))
        code,result = self.invoke("",flags=("--script","private fixture"))
        self.assertEqual(1,code)
        self.assertEqual("unsupported_launch_argument",result["error"]["code"])

    def test_identifier_and_time_bounds_are_checked_before_app_access(self):
        read = {"app":"Calendar","operation":"calendar_get","arguments":{"calendar_id":"fixture","event_id":"event"}}
        for value in ("", "x"*513, "event\nprivate fixture"):
            code,_ = self.invoke({**read,"arguments":{**read["arguments"],"event_id":value}},flags=())
            self.assertEqual(1,code)
        create = {"app":"Calendar","operation":"calendar_create","arguments":{"request_id":"fixture-event-1","calendar_id":"fixture","title":"Fixture","start":"2026-11-17T10:00:00+08:00","end":"2026-11-17T11:00:00+08:00"}}
        for changes in ({"start":"2026-11-17T10:00:00"},{"end":"2026-11-17T09:00:00+08:00"},{"reminder_minutes":True},{"reminder_minutes":40321},{"reminder_minutes":2.5}):
            code,_ = self.invoke({**create,"arguments":{**create["arguments"],**changes}},flags=())
            self.assertEqual(1,code)


if __name__ == "__main__": unittest.main()
