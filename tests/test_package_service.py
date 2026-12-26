"""Real HTTP & adversarial tests for macOS LUMI package service and switch recovery."""
import hashlib
import hmac
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import sys
import tempfile
import threading
import unittest
import uuid


REPO = Path(__file__).resolve().parents[1]
MAC_SCRIPTS = REPO / "macos/scripts"
if str(MAC_SCRIPTS) not in sys.path:
    sys.path.insert(0, str(MAC_SCRIPTS))

import model_packages  # noqa: E402
import package_assets as assets  # noqa: E402
import package_service  # noqa: E402


TOKEN = "espa2_manager_" + "a" * 64
INFERENCE_TOKEN = hmac.new(TOKEN.encode(), b"dapa-lumi-mac-chat-v1", hashlib.sha256).hexdigest()
CATALOG_SHA = "6974e66ef5cca69caca274583a4dd74b66212c549bc0889dae34701bcd716a52"
CORE_SHA = "95809c7b201cddcd0a019a0dce61d06f9b655149b2cb381ed5cbfc9254cc3705"
RUNNER_SHA = "7e2208c499f3a573845a6bd1572ae47b2044d4043dba7ac279d528a30e8b5ae2"
MODEL_ID = "dapa/source-q2_0-2b137ac90a"
COMBO_ID = "qwen38-gsqrco-1.1.1-core-1.1.0"


class FakeManager:
    """Real loopback HTTP server implementing LUMI prepare/serve protocol responses."""

    def __init__(self, routes):
        self.routes = routes
        self.calls = []
        outer = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *_):
                pass

            def _dispatch(self, method):
                length = int(self.headers.get("Content-Length") or 0)
                raw = self.rfile.read(length) if length else b""
                body = json.loads(raw) if raw else None
                outer.calls.append((method, self.path, body, self.headers.get("Authorization")))
                handler = outer.routes.get((method, self.path))
                if handler is None:
                    self._reply(404, {"error": "not_found"})
                    return
                status, payload = handler(body, self.headers) if callable(handler) else handler
                self._reply(status, payload)

            def _reply(self, status, payload):
                encoded = json.dumps(payload).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(encoded)))
                self.end_headers()
                self.wfile.write(encoded)

            def do_GET(self):
                self._dispatch("GET")

            def do_POST(self):
                self._dispatch("POST")

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self.server.server_address[1]
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=5)


def make_service(root, port):
    lmm = root / "local-model-manager"
    lmm.mkdir(mode=0o700, parents=True, exist_ok=True)
    (lmm / "token").write_text(TOKEN)
    return package_service.Service(root, {"HOME": str(root / "home")}, port)


def probe_success(body, generation):
    return 200, {
        "compatible": True,
        "generationId": generation,
        "catalogRevision": body["catalogRevision"],
        "catalogSha256": body["catalogSha256"],
        "combinationId": body["combinationId"],
        "modelId": body["modelId"],
        "weightsId": "qwen38-gsq-rco-q2-0",
        "runnerId": "qwen38-gsqrco",
        "components": [
            {"id": "lumi-core", "version": "1.1.0", "sha256": CORE_SHA},
            {"id": "lumi-qwen38-gsqrco", "version": "1.1.1", "sha256": RUNNER_SHA},
        ],
    }


@unittest.skipIf(os.name == "nt", "Mac package service requires POSIX file modes")
class PackageServiceContractTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()

    def _server(self, routes):
        srv = FakeManager(routes)
        self.addCleanup(srv.close)
        return srv

    def test_ssot_conflicts_match_schema_and_examples(self):
        schema = json.loads((REPO / "macos/contracts/espa-lumi/v1/schema.json").read_bytes())
        exchanges = json.loads((REPO / "macos/contracts/espa-lumi/v1/exchanges.example.json").read_bytes())
        schema_codes = set(schema["$defs"]["probeConflict"]["properties"]["code"]["enum"])
        example_codes = {c["body"]["code"] for c in exchanges["conflicts"]}
        self.assertIn("memory_headroom", schema_codes)
        self.assertEqual(package_service.CONFLICTS, schema_codes)
        self.assertEqual(example_codes, schema_codes)
        for case in exchanges["conflicts"]:
            self.assertEqual(case["status"], 409)
            self.assertIs(case["body"]["compatible"], False)

    def test_swift_frontend_handles_memory_headroom(self):
        section = (REPO / "macos/apps/espa-apple/macos/frontend/Views/Models/AcceleratedModelsSection.swift").read_text()
        self.assertIn('case "memory_headroom":', section)
        transport = (REPO / "macos/apps/espa-apple/macos/frontend/Transport/NativeHostConnection.swift").read_text()
        self.assertIn('case "memory_headroom":', transport)
        self.assertIn('case "model_download_memory_headroom":', transport)
        store = (REPO / "macos/apps/espa-apple/macos/frontend/Models/MacModelLibraryStore.swift").read_text()
        self.assertIn('"MEMORY_HEADROOM"', store)

    def test_probe_surfaces_memory_headroom_instead_of_runtime_unavailable(self):
        gen = str(uuid.uuid4())
        srv = self._server({
            ("POST", "/v1/lumi/packages/probe"): (409, {"compatible": False, "code": "memory_headroom"}),
        })
        svc = make_service(self.root, srv.port)
        binding = {
            "catalogRevision": 22,
            "catalogSha256": CATALOG_SHA,
            "combinationId": COMBO_ID,
            "modelId": MODEL_ID,
        }
        combo = {"runnerId": "qwen38-gsqrco", "weightsId": "qwen38-gsq-rco-q2-0"}
        parts = [{"id": "lumi-core", "version": "1.1.0", "sha256": CORE_SHA}]
        with self.assertRaises(assets.Rejected) as ctx:
            svc.probe(gen, binding, combo, parts)
        self.assertEqual(ctx.exception.code, "memory_headroom")

    def test_probe_rejects_spoofed_409_without_compatible_false(self):
        gen = str(uuid.uuid4())
        for bad_body in (
            {"compatible": True, "code": "memory_headroom"},
            {"code": "memory_headroom"},
            {"compatible": "false", "code": "memory_headroom"},
        ):
            with self.subTest(body=bad_body):
                srv = self._server({("POST", "/v1/lumi/packages/probe"): (409, bad_body)})
                svc = make_service(self.root, srv.port)
                with self.assertRaises(assets.Rejected) as ctx:
                    svc.probe(
                        gen,
                        {"catalogRevision": 22, "catalogSha256": CATALOG_SHA, "combinationId": COMBO_ID, "modelId": MODEL_ID},
                        {"runnerId": "qwen38-gsqrco", "weightsId": "qwen38-gsq-rco-q2-0"},
                        [],
                    )
                self.assertEqual(ctx.exception.code, "package_incompatible")

    def test_register_untyped_failure_does_not_misreport_weights_mismatch(self):
        jid = "ee8adfee77c492873e74d354"
        srv = self._server({
            ("POST", "/v1/lumi/sources/import"): (202, {"job": {"id": jid, "model": MODEL_ID, "status": "queued"}}),
            ("GET", f"/v1/lumi/jobs/{jid}"): (200, {"job": {
                "id": jid,
                "model": MODEL_ID,
                "status": "failed",
                "message": "无法完成模型准备，请检查本地运行时、网络和磁盘空间后重试。",
            }}),
        })
        svc = make_service(self.root, srv.port)
        with self.assertRaises(assets.Rejected) as ctx:
            svc.register("/tmp/weights", str(uuid.uuid4()), lambda: None)
        self.assertEqual(ctx.exception.code, "runtime_unavailable")

    def test_register_typed_failures_preserve_code_and_never_call_recover(self):
        jid = "11223344556677889900aabb"
        for code in ("source_invalid", "source_changed", "memory_limit", "memory_headroom", "weights_mismatch"):
            with self.subTest(code=code):
                called = []
                srv = self._server({
                    ("POST", "/v1/lumi/sources/import"): (202, {"job": {"id": jid, "model": MODEL_ID, "status": "queued"}}),
                    ("GET", f"/v1/lumi/jobs/{jid}"): (200, {"job": {"id": jid, "model": MODEL_ID, "status": "failed", "code": code}}),
                })
                svc = make_service(self.root, srv.port)
                with self.assertRaises(assets.Rejected) as ctx:
                    svc.register("/tmp/weights", str(uuid.uuid4()), lambda: None, recover=lambda m: called.append(m))
                self.assertEqual(ctx.exception.code, code)
                self.assertEqual(called, [])

    def test_register_unknown_non_none_code_and_cancelled_never_call_recover(self):
        jid = "aabbccddeeff001122334455"
        for final_job in (
            {"id": jid, "model": MODEL_ID, "status": "failed", "code": "registry_write"},
            {"id": jid, "model": MODEL_ID, "status": "cancelled"},
            {"id": jid, "model": "not-a-valid-model", "status": "failed"},
            {"id": jid, "status": "failed"},
        ):
            with self.subTest(final_job=final_job):
                called = []
                srv = self._server({
                    ("POST", "/v1/lumi/sources/import"): (202, {"job": {"id": jid, "model": MODEL_ID, "status": "queued"}}),
                    ("GET", f"/v1/lumi/jobs/{jid}"): (200, {"job": final_job}),
                })
                svc = make_service(self.root, srv.port)
                with self.assertRaises(assets.Rejected) as ctx:
                    svc.register("/tmp/weights", str(uuid.uuid4()), lambda: None, recover=lambda m: called.append(m))
                self.assertEqual(ctx.exception.code, "runtime_unavailable")
                self.assertEqual(called, [])

    def test_register_malformed_ready_model_is_rejected(self):
        jid = "deadbeefdeadbeefdeadbeef"
        for bad_model in (None, 123, "lumi-managed:" + MODEL_ID, "../bad"):
            with self.subTest(bad_model=bad_model):
                srv = self._server({
                    ("POST", "/v1/lumi/sources/import"): (202, {"job": {"id": jid, "model": bad_model, "status": "ready"}}),
                })
                svc = make_service(self.root, srv.port)
                with self.assertRaises(assets.Rejected) as ctx:
                    svc.register("/tmp/weights", str(uuid.uuid4()), lambda: None)
                self.assertEqual(ctx.exception.code, "package_incompatible")


@unittest.skipIf(os.name == "nt", "Mac package service requires POSIX file modes")
class SwitchRecoveryEndToEndTests(unittest.TestCase):
    """Drives real model_packages.Packages.switch() over loopback HTTP."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        (self.root / "ModelPackages").mkdir(mode=0o700)
        (self.root / "NativeHost").mkdir(mode=0o700)
        (self.root / "home/models/qwen38/Q2_0").mkdir(mode=0o700, parents=True)
        self.workspace_id = str(uuid.uuid4())
        (self.root / "NativeHost/roster.json").write_text(json.dumps({"workspaceId": self.workspace_id, "bots": []}))
        self.shard = self.root / "home/models/qwen38/Q2_0/shard1.gguf"
        self.shard.write_bytes(b"fake-gguf-bytes")

    def _build_packages(self, routes):
        srv = FakeManager(routes)
        self.addCleanup(srv.close)
        pkg = object.__new__(model_packages.Packages)
        pkg.base = self.root / "ModelPackages"
        pkg.models = self.root / "home/models"
        pkg.pointer = pkg.base / "active.json"
        pkg.state = pkg.base / "jobs.json"
        pkg.workspace = self.workspace_id
        pkg.service = make_service(self.root, srv.port)
        pkg.legacy = None
        pkg.active = None
        pkg.history = {"jobs": {}, "requests": {}}
        pkg.stop_event = threading.Event()
        pkg.idle = threading.Event()
        pkg.idle.set()
        pkg.lock = threading.RLock()
        pkg.switching = False
        pkg.notify = lambda: pkg.idle.set() if pkg.switching else None
        pkg.closing = False

        class DummyProc:
            def poll(self):
                return None

        def fake_launch(record, mode, parts):
            pkg.service.proc = DummyProc()
            pkg._launched.append((mode, record["generationId"]))
            return {"mode": mode}

        pkg._launched = []
        pkg.verify_parts = lambda parts, cancel=None: None
        pkg.launch = fake_launch
        pkg.service.stop = lambda: setattr(pkg.service, "proc", None)
        pkg.service.idle = lambda: True

        combo = {
            "combinationId": COMBO_ID,
            "runnerId": "qwen38-gsqrco",
            "weightsId": "qwen38-gsq-rco-q2-0",
            "variantId": "qwen38-flash-next-q2",
        }
        parts = [
            {"id": "lumi-core", "version": "1.1.0", "sha256": CORE_SHA},
            {"id": "lumi-qwen38-gsqrco", "version": "1.1.1", "sha256": RUNNER_SHA},
        ]
        weights = {"weightsId": "qwen38-gsq-rco-q2-0", "format": "GGUF", "precision": "GSQ-RCO Q2_0"}
        pkg.lookup = lambda binding: (combo, parts, weights)
        return pkg, srv

    def _plan(self, *, preserved=None):
        return {
            "ref": {
                "catalogRevision": 22,
                "catalogSha256": CATALOG_SHA,
                "combinationId": COMBO_ID,
            },
            "core": {"id": "lumi-core", "version": "1.1.0", "sha256": CORE_SHA},
            "preserved": preserved or [],
            "scope": "full",
            "source": {"kind": "local", "path": str(self.shard.parent.parent)},
            "folder": str(self.shard.parent),
            "verifiedFiles": [(self.shard, assets.stamp(self.shard))],
        }

    def _job(self):
        return {"jobId": str(uuid.uuid4()), "workspaceId": self.workspace_id, "status": "queued"}

    def test_switch_recovers_registered_model_and_commits_when_probe_succeeds(self):
        jid = "3e9153b0a1a2503016911aa6"
        probed = []
        pkg, srv = self._build_packages({
            ("POST", "/v1/lumi/sources/import"): (202, {"job": {"id": jid, "model": MODEL_ID, "status": "queued"}}),
            ("GET", f"/v1/lumi/jobs/{jid}"): (200, {"job": {
                "id": jid,
                "model": MODEL_ID,
                "status": "failed",
                "message": "无法完成模型准备，请检查本地运行时、网络和磁盘空间后重试。",
            }}),
            ("POST", "/v1/lumi/packages/probe"): lambda body, _: (
                probed.append(body["modelId"]) or probe_success(body, pkg._launched[-1][1])
            ),
            ("GET", "/lumi/v1/models"): lambda _, __: (200, {"data": [{
                "id": MODEL_ID,
                "owned_by": "LUMI",
                "weight_format": "GGUF",
                "availability": "prepared",
                "generationId": pkg._launched[-1][1],
                "combinationId": COMBO_ID,
                "runnerId": "qwen38-gsqrco",
            }]}),
        })
        job = self._job()
        pkg.switch(job, self._plan())
        self.assertIsNotNone(pkg.active)
        self.assertEqual(probed, [MODEL_ID])
        self.assertEqual([m for m, _ in pkg._launched], ["prepare", "serve"])
        self.assertTrue(pkg.pointer.exists())

    def test_switch_recovery_surfaces_memory_headroom_when_still_low_ram(self):
        jid = "3e9153b0a1a2503016911aa6"
        pkg, _ = self._build_packages({
            ("POST", "/v1/lumi/sources/import"): (202, {"job": {"id": jid, "model": MODEL_ID, "status": "queued"}}),
            ("GET", f"/v1/lumi/jobs/{jid}"): (200, {"job": {"id": jid, "model": MODEL_ID, "status": "failed"}}),
            ("POST", "/v1/lumi/packages/probe"): (409, {"compatible": False, "code": "memory_headroom"}),
        })
        with self.assertRaises(assets.Rejected) as ctx:
            pkg.switch(self._job(), self._plan())
        self.assertEqual(ctx.exception.code, "memory_headroom")
        self.assertIsNone(pkg.active)
        self.assertFalse(pkg.pointer.exists())

    def test_switch_recovery_blocks_unregistered_or_mismatched_source_as_runtime_unavailable(self):
        jid = "3e9153b0a1a2503016911aa6"
        for probe_code in ("source_changed", "weights_mismatch", "package_incompatible", "model_busy"):
            with self.subTest(probe_code=probe_code):
                pkg, _ = self._build_packages({
                    ("POST", "/v1/lumi/sources/import"): (202, {"job": {"id": jid, "model": MODEL_ID, "status": "queued"}}),
                    ("GET", f"/v1/lumi/jobs/{jid}"): (200, {"job": {"id": jid, "model": MODEL_ID, "status": "failed"}}),
                    ("POST", "/v1/lumi/packages/probe"): (409, {"compatible": False, "code": probe_code}),
                })
                with self.assertRaises(assets.Rejected) as ctx:
                    pkg.switch(self._job(), self._plan())
                self.assertEqual(ctx.exception.code, "runtime_unavailable")
                self.assertIsNone(pkg.active)

    def test_switch_recovery_propagates_unauthorized_on_probe(self):
        jid = "3e9153b0a1a2503016911aa6"
        pkg, _ = self._build_packages({
            ("POST", "/v1/lumi/sources/import"): (202, {"job": {"id": jid, "model": MODEL_ID, "status": "queued"}}),
            ("GET", f"/v1/lumi/jobs/{jid}"): (200, {"job": {"id": jid, "model": MODEL_ID, "status": "failed"}}),
            ("POST", "/v1/lumi/packages/probe"): (401, {"error": "unauthorized"}),
        })
        with self.assertRaises(assets.Rejected) as ctx:
            pkg.switch(self._job(), self._plan())
        self.assertEqual(ctx.exception.code, "unauthorized")

    def test_switch_recovery_catches_toctou_file_change_during_import(self):
        jid = "3e9153b0a1a2503016911aa6"
        shard = self.shard

        def tamper_on_poll(_body, _headers):
            shard.write_bytes(b"tampered-bytes!!")
            return 200, {"job": {"id": jid, "model": MODEL_ID, "status": "failed"}}

        probed = []
        pkg, _ = self._build_packages({
            ("POST", "/v1/lumi/sources/import"): (202, {"job": {"id": jid, "model": MODEL_ID, "status": "queued"}}),
            ("GET", f"/v1/lumi/jobs/{jid}"): tamper_on_poll,
            ("POST", "/v1/lumi/packages/probe"): lambda body, _: (
                probed.append(body["modelId"]) or probe_success(body, pkg._launched[-1][1])
            ),
        })
        with self.assertRaises(assets.Rejected) as ctx:
            pkg.switch(self._job(), self._plan())
        self.assertEqual(ctx.exception.code, "source_changed")
        self.assertEqual(probed, [])
        self.assertIsNone(pkg.active)

    def test_switch_recovery_still_probes_preserved_bindings(self):
        jid = "3e9153b0a1a2503016911aa6"
        other_model = "dapa/source-existing-01"
        probed = []
        pkg, _ = self._build_packages({
            ("POST", "/v1/lumi/sources/import"): (202, {"job": {"id": jid, "model": MODEL_ID, "status": "queued"}}),
            ("GET", f"/v1/lumi/jobs/{jid}"): (200, {"job": {"id": jid, "model": MODEL_ID, "status": "failed"}}),
            ("POST", "/v1/lumi/packages/probe"): lambda body, _: (
                probed.append(body["modelId"]) or probe_success(body, pkg._launched[-1][1])
            ),
            ("GET", "/lumi/v1/models"): lambda _, __: (200, {"data": [
                {
                    "id": mid,
                    "owned_by": "LUMI",
                    "weight_format": "GGUF",
                    "availability": "prepared",
                    "generationId": pkg._launched[-1][1],
                    "combinationId": COMBO_ID,
                    "runnerId": "qwen38-gsqrco",
                }
                for mid in (other_model, MODEL_ID)
            ]}),
        })
        preserved = [{
            "catalogRevision": 22,
            "catalogSha256": CATALOG_SHA,
            "combinationId": COMBO_ID,
            "modelId": other_model,
        }]
        pkg.switch(self._job(), self._plan(preserved=preserved))
        self.assertEqual(probed, [MODEL_ID, other_model])
        self.assertIsNotNone(pkg.active)


if __name__ == "__main__":
    unittest.main()
