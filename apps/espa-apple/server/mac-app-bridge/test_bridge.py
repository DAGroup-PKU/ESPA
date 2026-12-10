import concurrent.futures
import http.client
import json
from pathlib import Path
import tempfile
import threading
import unittest
from unittest.mock import patch
import subprocess
from http.server import ThreadingHTTPServer
from bridge import APP_TIMEOUT_SECONDS, AppError, Bridge, execute_app, handler, load_token


class BridgeTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.calls = []
        def runner(app,operation,args):
            self.calls.append((app,operation,args))
            if operation == "calendar_lists": return [{"id":"calendar-123", "name":"Fixture", "writable":True}]
            return {"status":"submitted" if app == "Mail" else "created","id":"example-id"}
        self.bridge = Bridge(Path(self.temp.name),"test-token",True,runner)
        self.email = {"request_id":"test-action-01","sender":"sender@example.com","to":["recipient@example.com"],"subject":"Hello","body":"Test"}
    def tearDown(self): self.temp.cleanup()

    def test_idempotent_write_and_receipt(self):
        first = self.bridge.call("mac_mail_send",self.email)
        self.assertEqual(first,self.bridge.call("mac_mail_send",dict(self.email)))
        self.assertEqual(first,self.bridge.call("mac_action_receipt",{"request_id":self.email["request_id"]}))
        self.assertEqual(1,len(self.calls))
        self.assertEqual("submitted",first["status"])

    def test_key_cannot_be_reused_for_another_payload(self):
        self.bridge.call("mac_mail_send",self.email)
        with self.assertRaises(AppError): self.bridge.call("mac_mail_send",{**self.email,"subject":"Different"})

    def test_parallel_retries_execute_once(self):
        with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
            list(pool.map(lambda _:self.bridge.call("mac_mail_send",self.email),range(20)))
        self.assertEqual(1,len(self.calls))

    def test_uncertain_result_never_replayed(self):
        def fail(*_):
            self.calls.append("attempt")
            raise RuntimeError("PRIVATE APP DATA")
        self.bridge.runner = fail
        first = self.bridge.call("mac_mail_send",self.email)
        self.assertEqual("uncertain",first["status"])
        self.assertNotIn("PRIVATE",json.dumps(first))
        self.assertEqual(first,self.bridge.call("mac_mail_send",self.email))
        self.assertEqual(1,len(self.calls))

    def test_receipt_survives_restart(self):
        self.bridge.call("mac_mail_send",self.email)
        second = Bridge(Path(self.temp.name),"test-token",True,lambda *_:self.fail("replayed"))
        self.assertEqual("submitted",second.call("mac_mail_send",self.email)["status"])

    def test_read_only_mode_has_no_write_tools(self):
        self.bridge.allow_writes = False
        self.assertNotIn("mac_mail_send",[tool["name"] for tool in self.bridge.tools()])
        with self.assertRaises(AppError): self.bridge.call("mac_mail_send",self.email)
        self.assertEqual([],self.calls)

    def test_timezone_and_end_time_required(self):
        args = {"request_id":"calendar-01","calendar_id":"calendar-123","title":"Meeting","start":"2026-11-20T09:00:00+08:00","end":"2026-11-20T10:00:00+08:00","reminder_minutes":15}
        self.assertEqual("created",self.bridge.call("mac_calendar_create",args)["status"])
        for patch in ({"start":"2026-11-20T09:00:00"},{"end":args["start"]},{"reminder_minutes":True},{"reminder_minutes":-1}):
            with self.assertRaises(AppError): self.bridge.call("mac_calendar_create",{**args,**patch,"request_id":"another-key"})

    def test_calendar_preflight_blocks_guessed_ids_without_writing(self):
        args = {"request_id":"calendar-guard-1","calendar_id":"personal","title":"Meeting","start":"2026-11-20T09:00:00+08:00","end":"2026-11-20T10:00:00+08:00"}
        result = self.bridge.call("mac_calendar_create", args)
        self.assertEqual("refused", result["status"])
        self.assertEqual(["calendar_lists"], [call[1] for call in self.calls])
        self.assertEqual(result, self.bridge.call("mac_calendar_create", args))
        self.assertEqual(1, len(self.calls))

    def test_calendar_preflight_permission_failure_never_attempts_creation(self):
        def runner(app, operation, args):
            self.calls.append(operation)
            raise AppError("permission denied")
        self.bridge.runner = runner
        args = {"request_id":"calendar-guard-2","calendar_id":"calendar-123","title":"Meeting","start":"2026-11-20T09:00:00+08:00","end":"2026-11-20T10:00:00+08:00"}
        self.assertEqual("refused", self.bridge.call("mac_calendar_create", args)["status"])
        self.assertEqual(["calendar_lists"], self.calls)

    def test_rejects_email_headers_and_oversized_content(self):
        for patch in ({"subject":"Hi\nBcc: x@example.com"},{"to":["display name <x@example.com>"]},{"to":"x@example.com"},{"body":"x"*32001},{"script":"arbitrary code"}):
            with self.assertRaises(AppError): self.bridge.call("mac_mail_send",{**self.email,**patch})
        self.assertEqual([],self.calls)

    def test_scriptlike_text_passed_as_data(self):
        text = '"; Application("Terminal").doScript("bad"); //'
        self.bridge.call("mac_mail_send",{**self.email,"body":text})
        self.assertEqual(text,self.calls[0][2]["body"])

    def test_reminder_validation(self):
        args = {"request_id":"reminder-01","list_id":"list-123","title":"Task","due":"2026-11-20T09:00:00+08:00"}
        self.assertEqual("created",self.bridge.call("mac_reminder_create",args)["status"])
        with self.assertRaises(AppError): self.bridge.call("mac_reminder_create",{**args,"due":"tomorrow"})

    def test_token_stays_stable_and_private(self):
        state = Path(self.temp.name)/"private"
        first = load_token(state)
        self.assertGreaterEqual(len(first),40)
        self.assertEqual(first,load_token(state))

    def test_status_reports_real_preflight_without_claiming_app_readiness(self):
        states = {"calendar":"allowed","reminders":"not_determined","mail":"denied"}
        for enabled in (False, True):
            self.bridge.allow_writes = enabled
            with patch('bridge.PermissionController.status',return_value={'ok':True,'apps':[{'id':key,'status':value} for key,value in states.items()]}):
                result = self.bridge.call("mac_apps_status",{})
            self.assertEqual("bridge_reachable",result["status"])
            self.assertEqual(enabled,result["writeOperationsEnabled"])
            self.assertEqual(states,result["automationAuthorization"])
            self.assertEqual("not_verified",result["appReadiness"])
            self.assertEqual(list(states.values()),[app["automationAuthorization"] for app in result["apps"]])
            self.assertNotIn("checked_on_first_use",json.dumps(result))
        self.assertEqual([],self.calls)

    def test_read_timeout_precedes_mcp_timeout_and_preserves_unknown_authorization(self):
        with patch("bridge.subprocess.run",side_effect=subprocess.TimeoutExpired("fixture",APP_TIMEOUT_SECONDS)) as run:
            with self.assertRaisesRegex(AppError,"NOT verified"):
                execute_app("Calendar","calendar_lists",{})
            self.assertEqual(APP_TIMEOUT_SECONDS,run.call_args.kwargs["timeout"])
            self.assertNotIn("shell",run.call_args.kwargs)
        with patch("bridge.subprocess.run",return_value=subprocess.CompletedProcess("fixture",1,json.dumps({"error":{"code":"automation_denied"}}),"private account")):
            with self.assertRaises(AppError) as error:
                execute_app("Reminders","reminder_lists",{})
            self.assertIn("Automation",str(error.exception))
            self.assertNotIn("private account",str(error.exception))

    def test_native_helper_receives_data_on_stdin_without_arbitrary_command_or_script(self):
        payload = {"calendar_id":"synthetic-calendar","event_id":"synthetic-event"}
        with patch("bridge.subprocess.run",return_value=subprocess.CompletedProcess("fixture",0,'{"status":"not_found"}',"")) as run:
            self.assertEqual("not_found",execute_app("Calendar","calendar_get",payload)["status"])
        command = run.call_args.args[0]
        self.assertEqual(1,len(command))
        self.assertTrue(command[0].replace("\\","/").endswith("DAPA App Bridge.app/Contents/MacOS/DAPAAppBridge"))
        self.assertEqual({"app":"Calendar","operation":"calendar_get","arguments":payload},json.loads(run.call_args.kwargs["input"]))
        self.assertNotIn("synthetic-event",repr(command))
        self.assertNotIn("shell",run.call_args.kwargs)

    def test_missing_helper_and_untrusted_errors_never_fall_back_or_expose_content(self):
        with patch("bridge.subprocess.run",side_effect=FileNotFoundError("private path")) as run:
            with self.assertRaisesRegex(AppError,"helper is unavailable"):
                execute_app("Calendar","calendar_lists",{})
            self.assertEqual(1,run.call_count)
        with patch("bridge.subprocess.run",return_value=subprocess.CompletedProcess("fixture",1,'{"error":{"code":"private user message"}}',"private sender")):
            with self.assertRaises(AppError) as failure: execute_app("Calendar","calendar_lists",{})
            self.assertNotIn("private",str(failure.exception))

    def test_http_auth_origin_discovery_and_rpc(self):
        server = ThreadingHTTPServer(("127.0.0.1",0),handler(self.bridge))
        thread = threading.Thread(target=server.serve_forever,daemon=True)
        thread.start()
        def request(body,headers=None):
            connection = http.client.HTTPConnection("127.0.0.1",server.server_port,timeout=5)
            connection.request("POST","/mcp",json.dumps(body),headers or {})
            response = connection.getresponse()
            status, data = response.status,response.read()
            connection.close()
            return status,json.loads(data) if data else None
        try:
            auth = {"Authorization":"Bearer test-token","Content-Type":"application/json"}
            rpc = {"jsonrpc":"2.0","id":1,"method":"tools/list"}
            self.assertEqual(401,request(rpc)[0])
            self.assertEqual(401,request(rpc,{**auth,"Origin":"http://evil.example"})[0])
            status,body = request(rpc,auth)
            self.assertEqual(200,status)
            names = {tool["name"] for tool in body["result"]["tools"]}
            self.assertEqual(15,len(names))
            self.assertIn("mac_mail_recent", names)
            status,body = request({**rpc,"method":"tools/call","params":{"name":"mac_mail_send","arguments":self.email}},auth)
            self.assertFalse(body["result"]["isError"])
            self.assertEqual(1,len(self.calls))
            status,_ = request({"jsonrpc":"2.0","method":"notifications/initialized"},auth)
            self.assertEqual(202,status)
        finally:
            server.shutdown()
            server.server_close()
            thread.join()

    def test_readback_runs_again_instead_of_using_receipts_and_needs_no_write_permission(self):
        self.bridge.allow_writes = False
        reads = {"mac_calendar_get": {"calendar_id":"calendar-123","event_id":"event-456"}, "mac_reminder_get": {"list_id":"list-123","reminder_id":"reminder-456"}}
        for name,args in reads.items():
            tool = next(t for t in self.bridge.tools() if t["name"] == name)
            self.assertTrue(tool["annotations"]["readOnlyHint"])
            self.bridge.call(name,args)
            self.bridge.call(name,args)
        self.assertEqual(4,len(self.calls))
        self.assertEqual(["calendar_get","calendar_get","reminder_get","reminder_get"],[call[1] for call in self.calls])

    def test_readback_rejects_missing_ids_search_queries_and_control_characters(self):
        valid = {"calendar_id":"calendar-123","event_id":"event-456"}
        for args in ({"calendar_id":"calendar-123"}, {**valid,"query":"all events"}, {**valid,"event_id":""}, {**valid,"event_id":"x"*513}, {**valid,"event_id":"id\ncode"}, {**valid,"request_id":"unused-read"}):
            with self.assertRaises(AppError): self.bridge.call("mac_calendar_get",args)
        self.assertEqual([],self.calls)


if __name__ == "__main__": unittest.main()
