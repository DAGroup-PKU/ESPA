# SPDX-License-Identifier: MIT
"""Authenticated loopback client and the launcher's sole LUMI process owner."""
import hashlib
import hmac
import http.client
import json
import os
import re
import signal
import socket
import subprocess
import time
import uuid

if __package__:
    from .package_assets import Rejected, check, unique, regular
else:
    from package_assets import Rejected, check, unique, regular

MODEL = r"dapa/[a-z0-9][a-z0-9._-]{0,63}"
CONFLICTS = {"catalog_changed", "component_missing", "package_incompatible", "source_changed",
             "weights_mismatch", "memory_limit", "memory_headroom", "model_busy"}
REGISTER_ERRORS = {"source_invalid", "source_changed", "memory_limit", "memory_headroom", "weights_mismatch"}


def identifier():
    return str(uuid.uuid4())


def is_uuid(text):
    return isinstance(text, str) and bool(re.fullmatch(r"[0-9a-f]{8}-(?:[0-9a-f]{4}-)4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}", text))


def installed(component):
    return {key: component[key] for key in ("id", "version", "sha256")}


def components(rows):
    check(isinstance(rows, list) and all(isinstance(c, dict) and installed(c) == c for c in rows))
    result = {(c["id"], c["version"]): c["sha256"] for c in rows}
    check(len(result) == len(rows))
    return result


class Service:
    proc = None

    def __init__(self, root, env, port):
        self.port = port
        self.env = {**env, "ESPA2_AGENT": "1", "ESPA_MANAGER_PORT": str(port)}
        token = root / "local-model-manager/token"
        regular(token)
        self.token = token.read_text().strip()
        self.inference = hmac.new(self.token.encode(), b"dapa-lumi-mac-chat-v1", hashlib.sha256).hexdigest()

    def call(self, path, body=None, expected=200, timeout=10):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=timeout)
        token = self.inference if path == "/lumi/v1/models" else self.token
        try:
            conn.request("GET" if body is None else "POST", path, None if body is None else json.dumps(body),
                         {"Authorization": "Bearer " + token, "Content-Type": "application/json"})
            response = conn.getresponse()
            if response.status in (401, 403):
                raise Rejected("unauthorized", response.status)
            data = response.read(2097153)
            check(len(data) <= 2097152)
            value = json.loads(data, object_pairs_hook=unique)
            check(isinstance(value, dict))
            if response.status == 409 and value.get("code") in CONFLICTS:
                if path.endswith("/probe"):
                    check(value.get("compatible") is False)
                raise Rejected(value["code"])
            check(response.status == expected, "runtime_unavailable", 503)
            return value
        finally:
            conn.close()

    def catalog(self, generation, parts):
        value = self.call("/v1/lumi/catalog")
        check(all(type(value.get(k)) is int and value[k] == 1 for k in ("packageAPI", "sourceAPI", "runtimeAPI")))
        check(value.get("generationId") == generation)
        actual = components(value["components"])
        check(all(actual.get(k) == v for k, v in components(parts).items()), "component_missing")
        return value

    def launch(self, cmd, ready):
        check(self.proc is None, "model_busy")
        with socket.socket() as probe:
            probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            probe.bind(("127.0.0.1", self.port))
        self.proc = subprocess.Popen(cmd, cwd=self.env["HOME"], env=self.env, start_new_session=True,
                                     stdin=subprocess.DEVNULL)
        deadline = time.monotonic() + 120
        while time.monotonic() < deadline and self.proc.poll() is None:
            try:
                value = ready()
                check(self.proc.poll() is None, "runtime_unavailable")
                return value
            except ConnectionRefusedError:
                time.sleep(.12)
        raise Rejected("runtime_unavailable", 503)

    def start(self, executable, mode, generation, parts):
        return self.launch([executable, "--mode", mode, "--generation", generation],
                           lambda: self.catalog(generation, parts))

    def stop(self):
        proc = self.proc
        if proc is not None:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(20)
                except subprocess.TimeoutExpired:
                    os.killpg(proc.pid, signal.SIGKILL)
                    proc.wait()
            self.proc = None

    def idle(self):
        if self.proc is None:
            return True
        check(self.proc.poll() is None, "runtime_unavailable")
        info = self.call("/v1/lumi/catalog")
        runtime = info.get("runtime") or {}
        return not info.get("currentJob") and runtime.get("phase") == "idle" and runtime.get("waiting") == 0

    def register(self, source, request, cancel, progress=None, *, recover=None):
        payload = {"path": str(source), "requestId": request}
        response = self.call("/v1/lumi/sources/import", payload, 202)
        job = response["job"]
        check(isinstance(job, dict))
        key = job["id"]
        check(isinstance(key, str) and re.fullmatch("[a-f0-9]{24}", key))
        deadline = time.monotonic() + 3600
        while True:
            cancel()
            check(isinstance(job, dict) and job.get("id") == key)
            done, total = job.get("completed"), job.get("total")
            if progress and type(done) is int and type(total) is int and 0 <= done <= total < 2**53 and total:
                progress(done, total)
            status = job.get("status")
            if status == "ready":
                model = job.get("model")
                check(isinstance(model, str) and re.fullmatch(MODEL, model))
                return model
            if status == "failed":
                code = job.get("code")
                if code in REGISTER_ERRORS:
                    raise Rejected(code)
                candidate = job.get("model")
                if code is None and recover and isinstance(candidate, str) and re.fullmatch(MODEL, candidate):
                    return recover(candidate)
                raise Rejected("runtime_unavailable", 503)
            check(status in ("queued", "importing", "downloading", "verifying"), "runtime_unavailable", 503)
            check(time.monotonic() < deadline, "runtime_unavailable")
            time.sleep(.3)
            job = self.call("/v1/lumi/jobs/" + key)["job"]

    def probe(self, generation, request, combo, parts):
        reply = self.call("/v1/lumi/packages/probe", request)
        expected = dict(request, generationId=generation, runnerId=combo["runnerId"], weightsId=combo["weightsId"])
        check(reply.get("compatible") is True and all(type(reply.get(k)) is type(v) and reply[k] == v
                                                       for k, v in expected.items()))
        check(components(reply["components"]) == components(parts))

    def inventory(self, reply=None):
        rows = (self.call("/lumi/v1/models") if reply is None else reply)["data"]
        result = {r["id"]: r for r in rows}
        check(len(result) == len(rows))
        return result

    def verify_serving(self, generation, bindings, lookup, previous):
        reply = self.call("/lumi/v1/models")
        rows = self.inventory(reply)
        for binding in bindings:
            combo, _, weights = lookup(binding)
            key = binding["modelId"]
            # A smaller budget after restart must leave the model center accessible.
            # A new activation always requires a successfully probed, usable binding.
            if previous is None and key not in rows and reply.get("modelIssues", {}).get(key) in (
                    "memory_limit", "memory_headroom"):
                info = reply.get("modelMemory", {}).get(key, {})
                check(type(info.get("memoryAPI")) is int and info["memoryAPI"] == 1
                      and info.get("generationId") == generation and info.get("runner") == combo["runnerId"]
                      and info.get("combinationId") == combo["combinationId"] and info.get("state") == "insufficient")
                continue
            row = rows.get(key, {})
            check(row.get("generationId") == generation and row.get("combinationId") == combo["combinationId"]
                  and row.get("runnerId") == combo["runnerId"] and row.get("owned_by") == "LUMI"
                  and row.get("weight_format") == weights["format"] and row.get("availability") in ("prepared", "loaded"))
        for key, row in (previous or {}).items():
            if "generationId" not in row and row.get("availability") in ("prepared", "loaded"):
                check(rows.get(key, {}).get("availability") in ("prepared", "loaded"), "legacy_model_unavailable")
