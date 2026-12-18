# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
from datetime import datetime, timedelta, timezone
import hashlib
from http.server import ThreadingHTTPServer
import json
from pathlib import Path
import subprocess
import tempfile
import threading
import unittest
from unittest.mock import Mock
from urllib.error import HTTPError
from urllib.request import Request, urlopen

from bridge import AppError, Bridge, handler
from tencent_meeting import MeetingError, TencentMeeting


class TencentMeetingTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        root = Path(directory.name)
        self.executable = root / "tmeet"
        self.executable.write_bytes(b"fixture for a verified binary")
        self.runner = Mock()
        self.connector = TencentMeeting(self.executable, root, hashlib.sha256(self.executable.read_bytes()).hexdigest(), self.runner)
        start = (datetime.now(timezone.utc) + timedelta(days=1)).replace(microsecond=0)
        self.args = {"request_id": "meeting-fixture-1", "subject": "课程小组讨论（DAPA 演示）",
                     "start": start.isoformat(), "end": (start + timedelta(minutes=30)).isoformat()}
        self.detail = {"meeting_id": "100123456789012345", "meeting_code": "123456780",
                       "subject": self.args["subject"], "start_time": self.args["start"], "end_time": self.args["end"],
                       "join_url": "https://meeting.tencent.com/dm/example-demo",
                       "recordings": ["must-not-be-returned"], "start_url": "must-not-be-returned"}

    @staticmethod
    def completed(data):
        return Mock(returncode=0, stdout=json.dumps({"data": {"meeting_info_list": [data]}}).encode())

    def setup_responses(self, detail):
        self.runner.side_effect = [Mock(returncode=0, stdout=b"Logged in\n  OpenId: sensitive_fixture"),
                                   self.completed({k: self.detail[k] for k in ("meeting_id", "meeting_code")}),
                                   self.completed(detail)]

    def test_verified_receipt_after_exact_readback(self):
        self.setup_responses(self.detail)
        receipt = self.connector.schedule(self.args)
        self.assertEqual(receipt["status"], "verified")
        self.assertEqual(receipt["meeting_code"], "123456780")
        self.assertEqual(receipt["join_url"], self.detail["join_url"])
        self.assertNotIn("sensitive_fixture", str(receipt))
        self.assertNotIn("must-not-be-returned", str(receipt))
        self.assertEqual(self.detail["meeting_id"], receipt["meeting_id"])
        command = self.runner.call_args_list[1].args[0]
        self.assertIn("--subject=" + self.args["subject"], command)
        self.assertIn("--waiting-room", command)
        self.assertFalse(any("invite" in arg for arg in command))
        self.assertEqual(self.runner.call_args_list[2].args[0][1:4], ["meeting", "get", "--meeting-id=" + self.detail["meeting_id"]])

    def test_independent_exact_readback_returns_only_meeting_metadata(self):
        self.runner.return_value = self.completed(self.detail)
        actual = self.connector.get({"meeting_id": self.detail["meeting_id"]})
        self.assertEqual(actual["status"], "found")
        self.assertEqual(actual["subject"], self.args["subject"])
        self.assertEqual(actual["join_url"], self.detail["join_url"])
        self.assertNotIn("must-not-be-returned", str(actual))
        self.assertEqual(self.runner.call_count, 1)
        for value in ["; run", "../private", 123]:
            with self.assertRaises(MeetingError): self.connector.get({"meeting_id": value})
        self.assertEqual(self.runner.call_count, 1)

    def test_auth_missing_issues_no_write(self):
        self.runner.return_value = Mock(returncode=0, stdout=b"Not logged in. Please authenticate.")
        self.assertEqual(self.connector.schedule(self.args)["status"], "authorization_required")
        self.runner.assert_called_once()

    def test_uncertain_response_is_never_retried(self):
        self.runner.side_effect = [Mock(returncode=0, stdout=b"Logged in\n"), subprocess.TimeoutExpired("tmeet", 8)]
        with self.assertRaises(MeetingError):
            self.connector.schedule(self.args)
        self.assertEqual(self.runner.call_count, 2)

    def test_provider_readback_must_match_time_and_first_receipt(self):
        for overrides in ({"end_time": self.args["start"]}, {"meeting_id": "11111"},
                          {"join_url": "https://malicious.example/dm/room"}, {"subject": "A different meeting"}):
            with self.subTest(overrides=overrides):
                self.setup_responses({**self.detail, **overrides})
                receipt = self.connector.schedule(self.args)
                self.assertEqual(receipt["status"], "created_unverified")
                self.assertEqual(receipt["meeting_code"], self.detail["meeting_code"])
                self.assertNotIn("join_url", receipt)

    def test_target_must_be_supported_future_appointment(self):
        for flags in ({"invitees": ["person"]}, {"request_id": "--bad"}, {"start": "2026-11-20T09:00"},
                      {"subject": "one\nmore"}, {"end": self.args["start"]}):
            with self.subTest(flags=flags), self.assertRaises(MeetingError):
                self.connector.schedule({**self.args, **flags})
        self.runner.assert_not_called()

    def test_mismatched_cli_integrity_runs_nothing(self):
        self.executable.write_bytes(b"changed")
        with self.assertRaises(MeetingError):
            self.connector.status()
        self.runner.assert_not_called()

    def test_authorization_uses_official_cli_and_reuses_pending_process(self):
        launch = Mock()
        launch.return_value.poll.return_value = None
        self.connector.launcher = launch
        self.runner.return_value = Mock(returncode=0, stdout=b"Not logged in")
        self.assertEqual(self.connector.begin_authorization(), {"status": "waiting"})
        self.assertEqual(self.connector.begin_authorization(), {"status": "waiting"})
        launch.assert_called_once()
        self.assertEqual(launch.call_args.args[0], [str(self.executable), "auth", "login"])
        self.assertEqual(launch.call_args.kwargs["env"]["TMEET_CLI_CONFIG_DIR"], str(self.executable.parent))
        self.assertEqual(launch.call_args.kwargs["stdout"], subprocess.DEVNULL)
        launch.return_value.poll.return_value = 0
        self.runner.return_value = Mock(returncode=0, stdout=b"Logged in\n")
        self.assertEqual(self.connector.begin_authorization(), {"status": "authorized"})
        launch.assert_called_once()

    def test_optional_meeting_connection_uses_existing_write_switch_and_receipts(self):
        provider = Mock()
        provider.schedule.return_value = {"status": "verified", "meeting_code": "123456780"}
        without = Bridge(self.executable.parent / "without", "test", True)
        self.assertNotIn("tencent_meeting_schedule", {item["name"] for item in without.tools()})
        readonly = Bridge(self.executable.parent / "readonly", "test", False, meeting=provider)
        self.assertIn("tencent_meeting_status", {item["name"] for item in readonly.tools()})
        self.assertNotIn("tencent_meeting_schedule", {item["name"] for item in readonly.tools()})
        with self.assertRaises(AppError):
            readonly.call("tencent_meeting_schedule", self.args)
        provider.schedule.assert_not_called()
        enabled = Bridge(self.executable.parent / "enabled", "test", True, meeting=provider)
        first = enabled.call("tencent_meeting_schedule", self.args)
        self.assertEqual(first, enabled.call("tencent_meeting_schedule", self.args))
        self.assertEqual(first, enabled.call("mac_action_receipt", {"request_id": self.args["request_id"]}))
        with self.assertRaises(AppError):
            enabled.call("tencent_meeting_schedule", {**self.args, "subject": "Changed"})
        provider.schedule.assert_called_once_with(self.args)

    def test_meeting_tools_cross_real_loopback_mcp_only_with_bearer(self):
        provider = Mock()
        provider.status.return_value = {"provider": "Tencent Meeting", "authorized": False}
        bridge = Bridge(self.executable.parent / "http", "dedicated-test-token", True, meeting=provider)
        httpd = ThreadingHTTPServer(("127.0.0.1", 0), handler(bridge))
        thread = threading.Thread(target=httpd.serve_forever, daemon=True)
        thread.start()
        self.addCleanup(httpd.server_close)
        self.addCleanup(httpd.shutdown)
        url = f"http://127.0.0.1:{httpd.server_port}/mcp"
        envelope = {"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                    "params": {"name": "tencent_meeting_status", "arguments": {}}}
        data = json.dumps(envelope).encode()
        with self.assertRaises(HTTPError) as blocked:
            urlopen(Request(url, data=data, headers={"Content-Type": "application/json"}), timeout=3)
        self.assertEqual(blocked.exception.code, 401)
        provider.status.assert_not_called()
        with urlopen(Request(url, data=data, headers={"Content-Type": "application/json",
                                                     "Authorization": "Bearer dedicated-test-token"}), timeout=3) as response:
            tool = json.load(response)["result"]
        self.assertFalse(tool["isError"])
        self.assertEqual(json.loads(tool["content"][0]["text"]), provider.status.return_value)
        provider.status.assert_called_once()



if __name__ == "__main__":
    unittest.main()
