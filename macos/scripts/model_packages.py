# SPDX-License-Identifier: MIT
"""One launcher, one switching queue. The host can request operations, never commands."""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import sys
import threading
import time
import urllib.parse
from concurrent.futures import ThreadPoolExecutor
from contextlib import suppress

if __package__:
    from . import package_assets as assets
    from . import package_layers
    from .package_service import Service, MODEL, identifier, installed, is_uuid
else:
    import package_assets as assets
    import package_layers
    from package_service import Service, MODEL, identifier, installed, is_uuid

check, Rejected = assets.check, assets.Rejected
TERMINAL = ("completed", "failed", "cancelled")
MAX_CATALOG = 8 << 20


def weight_layout(combo, parts, weights):
    """Match a supported runner and its single registration directory."""
    runner = combo["runnerId"]
    layout = (weights["weightsId"], weights["format"], weights["precision"])
    files = [Path(f["path"]) for f in weights["files"]]
    check({p["id"] for p in parts} >= {"lumi-core", "lumi-" + runner}, "package_incompatible")
    if weights.get("repo", "").startswith("local/"):
        # A local manifest is content-addressed, never a Hugging Face repository.
        raw = json.dumps(sorted(weights["files"], key=lambda f: f["path"]),
                         sort_keys=True, separators=(",", ":")).encode()
        digest = hashlib.sha256(raw).hexdigest()
        check(weights["repo"] == "local/" + runner and weights["revision"] == digest[:40]
              and weights["weightsId"] == runner + "-" + digest[:12]
              and files and all(f.parent in (Path("."), Path("inference")) for f in files)
              and all(f.parent == Path(".") for f in files if f.suffix in (".gguf", ".safetensors")),
              "package_incompatible")
        return Path(".")
    if runner == "qwen36-affine":
        check(layout == ("qwen36-mlx-affine-4bit", "SafeTensors", "MLX Affine 4-bit")
              and all(f.parent == Path(".") for f in files), "package_incompatible")
        return Path(".")
    check(runner == "qwen38-gsqrco" and layout == ("qwen38-gsq-rco-q2-0", "GGUF", "GSQ-RCO Q2_0")
          and len(files) == 2 and all(f.parent == Path("Q2_0") and f.suffix == ".gguf" for f in files),
          "package_incompatible")
    return Path("Q2_0")


def read(path, limit=MAX_CATALOG):
    check(assets.regular(path).st_size <= limit)
    return json.loads(path.read_bytes(), object_pairs_hook=assets.unique)


def validate(data, fields):
    check(isinstance(data, dict) and set(data) == set(fields.split()), "invalid_request", 400)


def validate_snapshot(module, node, env, snapshot, signature):
    # Both the host and launcher use the same exact-byte validator and bundled public key.
    js = """import {readFileSync} from 'node:fs';
    import {createPublicKey} from 'node:crypto';
    const [m, data, signature, key] = process.argv.slice(1);
    const {verifyPackageCatalog} = await import(m);
    const result = verifyPackageCatalog(readFileSync(data), readFileSync(signature), createPublicKey(readFileSync(key)));
    process.stdout.write(result.sha256);"""
    key = module.parent / "packages/catalog-public.pem"
    for path, size in ((snapshot, MAX_CATALOG), (signature, 64), (key, 4096)):
        check(path.resolve(strict=True) == path and path.is_file() and path.stat().st_size <= size)
    result = subprocess.run([node, "--input-type=module", "-e", js, module.as_uri(), snapshot, signature, key],
                            cwd=env["HOME"], env=env, capture_output=True, timeout=15)
    raw = snapshot.read_bytes()
    digest = hashlib.sha256(raw).hexdigest()
    check(result.returncode == 0 and result.stdout.decode() == digest, "catalog_signature")
    return digest, raw


class Packages:
    def __init__(self, root, apple, node, env, port, verifier, *, opener=assets.fetch, legacy=None,
                 local_weights_only=False, offline_mirror=False):
        self.base = assets.directory(root / "ModelPackages")
        self.models = root / "home/models"
        self.pointer = self.base / "active.json"
        self.state = self.base / "jobs.json"
        self.workspace = read(root / "NativeHost/roster.json")["workspaceId"]
        self.service = Service(root, env, port)
        self.legacy = legacy
        self.local_weights_only = local_weights_only
        self.offline_mirror = offline_mirror
        self.verify_code, self.opener = verifier, opener
        self.plans, self.snapshots = {}, {}
        self.worker = None
        self.stop_event, self.idle = threading.Event(), threading.Event()
        self.idle.set()
        self.lock = threading.RLock()
        self.switching = False
        self.notify = lambda: None
        self.closing = False
        self.verified = {}
        self.module = apple / "macos/lumi/package-catalog.mjs"
        self.node, self.env = node, env
        self.load_snapshots()
        self.delivery = package_layers.Delivery.load(self.module.parent / "packages", self.catalog, self.digest)
        self.layer_cache = self.base / "layers"
        self.active = read(self.pointer) if self.pointer.exists() else None
        if self.active:
            validate(self.active, "current previous")
            check(is_uuid(self.active["current"]) and (self.active["previous"] is None or
                  is_uuid(self.active["previous"]) and self.active["current"] != self.active["previous"]))
        else:
            check(not os.path.lexists(self.pointer) and not (self.base / "activated").exists(), "repair_required")
        self.history = read(self.state, 32 << 20) if self.state.exists() else {"jobs": {}, "requests": {}}
        for job in self.history["jobs"].values():
            if job["status"] not in TERMINAL:
                if self.active and self.active["current"] == job.get("candidate"):
                    job.update(status="completed")
                else:
                    job.update(status="failed", code="interrupted")
        self.save()

    def load_snapshots(self):
        folder = assets.directory(self.base / "catalogs")
        resource = self.module.parent / "packages/model-catalog-v1.json"
        identities, revisions = {}, {}
        for path in [*sorted(folder.glob("*.json")), resource]:
            signature = path.with_suffix(".sig")
            digest, raw = validate_snapshot(self.module, self.node, self.env, path, signature)
            value = json.loads(raw, object_pairs_hook=assets.unique)
            if path != resource:
                check(path.stem == digest, "catalog_changed")
            check(revisions.setdefault(value["revision"], digest) == digest, "catalog_changed")
            for table, id_field in (("components", "id"), ("weights", "weightsId"), ("combinations", "combinationId")):
                for row in value[table]:
                    key = (table, row[id_field], row.get("version"))
                    check(identities.setdefault(key, row) == row, "catalog_changed")
            self.snapshots[digest] = value
            if path == resource:
                check(value["revision"] == max(revisions), "catalog_changed")
                assets.atomic(folder / (digest + ".sig"), signature.read_bytes(), immutable=True)
                assets.atomic(folder / (digest + ".json"), raw, immutable=True)
                self.digest, self.catalog = digest, value

    def lookup(self, binding):
        value = self.snapshots.get(binding["catalogSha256"])
        check(value and value["revision"] == binding["catalogRevision"], "catalog_changed")
        combo = next((r for r in value["combinations"] if r["combinationId"] == binding["combinationId"]), None)
        check(combo, "catalog_changed")
        refs = {(r["id"], r["version"]) for r in combo["components"]}
        parts = [r for r in value["components"] if (r["id"], r["version"]) in refs]
        weight = next(w for w in value["weights"] if w["weightsId"] == combo["weightsId"])
        return combo, parts, weight

    def component_path(self, part):
        return self.base / "components" / part["id"] / part["version"]

    def installed_components(self):
        """Inventory only. Activation still inspects every file and code signature."""
        result = []
        for part in self.catalog["components"]:
            path = self.component_path(part) / "component.json"
            try:
                size = assets.regular(path).st_size
                if size <= assets.MAX_MANIFEST and assets.valid(path, dict(bytes=size, sha256=part["manifestSha256"])):
                    result.append(part["id"] + "@" + part["version"])
            except (OSError, Rejected, RuntimeError):
                continue
        return sorted(result)

    def generation(self, key):
        check(is_uuid(key))
        record = read(self.base / "generations" / (key + ".json"))
        validate(record, "generationId core bindings")
        check(record["generationId"] == key and record["bindings"])
        seen = set()
        for binding in record["bindings"]:
            validate(binding, "catalogRevision catalogSha256 combinationId modelId")
            model = binding["modelId"]
            check(re.fullmatch(MODEL, model) and model not in seen)
            seen.add(model)
            _, parts, _ = self.lookup(binding)
            check(record["core"] == installed(next(p for p in parts if p["id"] == "lumi-core")))
        return record

    def verify_parts(self, parts, cancel=lambda: None):
        for part in parts:
            path = self.component_path(part)
            assets.inspect_component(path, part, self.verify_code, cancel)

    def parts_for(self, bindings):
        return list({(p["id"], p["version"]): p for b in bindings for p in self.lookup(b)[1]}.values())

    def launch(self, record, mode, parts):
        core = record["core"]
        check(any(installed(p) == core and p["id"] == "lumi-core" for p in parts))
        program = self.component_path(core) / "bin/lumi-manager"
        return self.service.start(program, mode, record["generationId"], [installed(p) for p in parts])

    def restore(self):
        if self.active:
            current = self.generation(self.active["current"])
            parts = self.parts_for(current["bindings"])
            self.verify_parts(parts)
            self.launch(current, "serve", parts)
            self.service.verify_serving(current["generationId"], current["bindings"], self.lookup, {})
        elif self.legacy:
            self.service.launch([sys.executable, "-EBs", str(self.legacy)], lambda: self.service.call("/v1/lumi/catalog"))

    def save(self):
        assets.atomic(self.state, self.history)

    def check_cancel(self):
        if self.stop_event.is_set():
            raise Rejected("cancelled")

    def phase(self, job, status, **extra):
        with self.lock:
            if status not in TERMINAL:
                self.check_cancel()
            job.update(status=status, **extra)
            self.save()

    def snapshot(self):
        bindings = {}
        if self.active:
            for ref in self.generation(self.active["current"])["bindings"]:
                combo, _, weights = self.lookup(ref)
                bindings[ref["modelId"]] = dict(generationId=self.active["current"], combinationId=ref["combinationId"],
                                                runnerId=combo["runnerId"], weight_format=weights["format"])
        return dict(active=self.active, switching=self.switching, manager=self.service.proc is not None and
                    self.service.proc.poll() is None, digest=self.digest, bindings=bindings,
                    delivery=self.delivery.estimates(self.catalog) if self.delivery else {},
                    localWeightsOnly=self.local_weights_only, offlineMirror=self.offline_mirror)

    def active_summary(self):
        """Describe the committed record only. Keep UI fields out of the disk pointer."""
        active = self.active
        if not active:
            return None
        current = self.generation(active["current"])
        models = {}
        for ref in current["bindings"]:
            models.setdefault(ref["combinationId"], []).append(ref["modelId"])
        summary = dict(active, coreVersion=current["core"]["version"],
                       combinationIds=sorted(models), modelIdsByCombination=models)
        if active["previous"]:
            try:
                prior = self.generation(active["previous"])
            except (OSError, Rejected, KeyError, TypeError, ValueError):
                # An unreadable fallback must not hide an otherwise healthy installation.
                summary["previous"] = None
            else:
                summary["previousCoreVersion"] = prior["core"]["version"]
                summary["previousCombinationIds"] = sorted({b["combinationId"] for b in prior["bindings"]})
        return summary

    def local_source(self, path):
        check(isinstance(path, str) and 0 < len(path) <= 4096 and not any(ord(c) < 32 for c in path),
              "invalid_request", 400)
        file = Path(path)
        check(file.is_absolute() and file.is_relative_to(self.models) and file != self.models and
              file.resolve() == file and file.exists(), "source_outside_roots", 403)
        return file if file.is_dir() else file.parent

    def plan(self, request):
        validate(request, "combinationId scope source" + (" mirror" if "mirror" in request else ""))
        mirror = request.get("mirror", "github")
        check(mirror in ("github", "huggingface"), "invalid_source", 400)
        scope, source = request["scope"], request["source"]
        check(scope in ("components", "weights", "full") and isinstance(source, dict), "invalid_request", 400)
        kind = source.get("kind")
        check((scope == "components" and kind == "none") or (scope in ("full", "weights") and kind == "download")
              or (scope == "full" and kind in ("local", "registered")), "invalid_request", 400)
        validate(source, {"local": "kind path", "registered": "kind modelId"}.get(kind, "kind"))
        if kind == "registered":
            check(re.fullmatch(MODEL, source["modelId"]), "invalid_request", 400)
        ref = dict(catalogRevision=self.catalog["revision"], catalogSha256=self.digest,
                   combinationId=request["combinationId"])
        combo, parts, weights = self.lookup(ref)
        if "mirror" in request:
            check(scope != "weights" and self.delivery and self.delivery.has_huggingface and
                  all(p["sha256"] in self.delivery.parts for p in parts), "invalid_source")
        relative = weight_layout(combo, parts, weights)
        local_only = self.local_weights_only or weights["repo"].startswith("local/")
        check(not (local_only and scope == "weights"), "local_weights_required")
        core = installed(next(p for p in parts if p["id"] == "lumi-core"))
        prior = self.generation(self.active["current"]) if self.active else None
        preserved = []
        if scope == "full" and prior:
            for old in prior["bindings"]:
                if prior["core"] == core:
                    preserved.append(old)
                    continue
                old_combo, _, _ = self.lookup(old)
                # A core upgrade may only rebind the same weights, variant and runner.
                # Require an unambiguous, explicitly listed compatible combination.
                candidates = [item for item in self.catalog["combinations"]
                              if all(item[k] == old_combo[k] for k in ("variantId", "runnerId", "weightsId"))
                              and {"id": "lumi-core", "version": core["version"]} in item["components"]]
                check(len(candidates) == 1, "core_conflict")
                updated = dict(ref, combinationId=candidates[0]["combinationId"], modelId=old["modelId"])
                for required in self.lookup(updated)[1]:
                    if required not in parts:
                        parts.append(required)
                preserved.append(updated)
        result = dict(ref=ref, scope=scope, source=source, active=self.active, workspaceId=self.workspace,
                      core=core, preserved=preserved, missing=[], reused=[], downloadBytes=0, requiredBytes=0, stamps={})
        if "mirror" in request:
            result["mirror"] = mirror
        def account(path, item, key, expanded=0):
            if os.path.lexists(path) and self.verified.get(str(path)) == (item["sha256"], assets.stamp(path)):
                result["reused"].append(key)
            else:
                result["missing"].append(key)
                result["downloadBytes"] += item["bytes"]
                result["requiredBytes"] += item["bytes"]
            result["requiredBytes"] += expanded
        if scope != "weights":
            layered = []
            result["archiveDownloads"] = []
            result["archiveStamps"] = {}
            for part in parts:
                key = part["id"] + "@" + part["version"]
                if self.component_path(part).exists():
                    result["reused"].append(key)
                elif os.path.lexists(self.archive(part)):
                    # A previous v1 installation may already have this exact archive.
                    # Pin its identity for the plan. unpack() still verifies every byte.
                    stamp = assets.stamp(self.archive(part))
                    check(stamp[2] == part["bytes"], "digest_mismatch")
                    result["archiveStamps"][part["sha256"]] = stamp
                    result["reused"].append(key)
                    result["requiredBytes"] += part["expandedBytes"]
                elif self.delivery and part["sha256"] in self.delivery.parts:
                    layered.append(part)
                    result["requiredBytes"] += part["expandedBytes"]
                else:
                    result["archiveDownloads"].append(part["sha256"])
                    account(self.archive(part), part, key, part["expandedBytes"])
            check(mirror != "huggingface" or not result["archiveDownloads"], "invalid_source")
            if layered:
                transport = self.delivery.plan(layered, self.layer_cache)
                result["layerPlan"] = transport
                result["layerParts"] = [p["sha256"] for p in layered]
                result["missing"].extend("layer-" + h for h in transport["missing"])
                result["reused"].extend("layer-" + h for h in transport["present"])
                result["downloadBytes"] += transport["bytes"]
                result["requiredBytes"] += transport["bytes"] + transport["scratch"]
        if kind in ("local", "download"):
            root = self.local_source(source["path"]) if kind == "local" else self.weight_dir(weights)
            if local_only and kind == "download" and not root.exists():
                matches = [r for r in self.inventory() if r.get("weightsId") == weights["weightsId"]
                           and r["status"] == "present"]
                check(len(matches) <= 1, "ambiguous_local_weights")
                if matches:
                    root = self.local_source(str(self.models / matches[0]["id"]))
                    # Pin this exact folder. A disappeared source can never turn into a download.
                    result["source"] = dict(kind="local", path=str(root))
            check(not local_only or root.is_dir(), "local_weights_required")
            folder = root / relative
            if kind == "local" and not folder.exists():
                folder = root  # The user may have selected the shard directory itself.
            for f in weights["files"]:
                path = folder / Path(f["path"]).relative_to(relative)
                if kind == "local" or root.exists():
                    check(path.exists() and assets.regular(path).st_size == f["bytes"], "weights_mismatch")
                    result["stamps"][f["path"]] = assets.stamp(path)
                    result["reused"].append(f["path"])
                else:
                    account(self.weight_stage(weights) / f["path"], f, f["path"])
            result["folder"] = str(folder)
            result["relative"] = str(relative)
        if kind == "registered":
            result["reused"].append(source["modelId"])
        check(shutil.disk_usage(self.base).free >= result["requiredBytes"], "disk")
        return result

    def archive(self, part):
        return self.base / "downloads" / (part["sha256"] + ".tar.gz")

    def weight_dir(self, weight):
        return self.models / weight["weightsId"]

    def weight_stage(self, weight):
        return self.base / "weights" / weight["weightsId"]

    def inventory(self):
        """Local UI hint only. No file content, paths or readiness grants leave the launcher."""
        weights = {w["weightsId"]: w for w in self.catalog["weights"]}
        def matches(folder, files, weight):
            required = weight["files"]
            if any(files.get(f["path"]) != f["bytes"] for f in required
                   if f["path"].endswith((".safetensors", ".gguf"))):
                return False
            try:
                return all(assets.regular(folder / f["path"]).st_size == f["bytes"] for f in required)
            except (OSError, Rejected, RuntimeError):
                return False
        rows = []
        if self.models.resolve() != self.models:
            return rows
        # Scan only managed folders. Never walk the user's home or follow aliases.
        with os.scandir(self.models) as folders:
            for entry in folders:
                if len(rows) >= 256:
                    break
                if not re.fullmatch(r"[\w][\w .+-]{0,126}", entry.name) or not entry.is_dir(follow_symlinks=False):
                    continue
                folder = self.models / entry.name
                weight = weights.get(entry.name)
                try:
                    files = {}
                    for leaf in (folder, folder / "Q2_0"):
                        if leaf.is_symlink() or not leaf.is_dir():
                            continue
                        with os.scandir(leaf) as members:
                            for f in members:
                                if f.name.lower().endswith((".safetensors", ".gguf", ".q4")) and f.is_file(follow_symlinks=False):
                                    files[str(Path(f.path).relative_to(folder))] = f.stat(follow_symlinks=False).st_size
                    if not files:
                        continue
                    candidates = [weight] if weight else weights.values()
                    found = [w for w in candidates if matches(folder, files, w)]
                    ready = len(found) == 1
                except (OSError, Rejected, RuntimeError):
                    if not weight or not files:
                        continue
                    ready = False
                rows.append(dict(id=entry.name, bytes=sum(files.values()), fileCount=len(files),
                                 weightsId=found[0]["weightsId"] if ready else None,
                                 formats=sorted({Path(p).suffix[1:] for p in files}),
                                 status="present" if ready else "incomplete" if weight else "unmatched"))
        return sorted(rows, key=lambda row: row["id"])

    def materialize(self, job, plan):
        _, _, weights = self.lookup(plan["ref"])
        parts = self.parts_for([*plan["preserved"], plan["ref"]])
        kind = plan["source"]["kind"]
        self.phase(job, "downloading")
        def progress(delta):
            job["completedBytes"] = min(job["totalBytes"], job["completedBytes"] + delta)
        def download(item, url, path):
            assets.transfer(item, url, path, progress, self.check_cancel, self.opener)
            self.verified[str(path)] = (item["sha256"], assets.stamp(path))
        if plan["scope"] != "weights":
            if "layerPlan" in plan:
                self.delivery.prepare(plan["layerPlan"], self.layer_cache, download, self.catalog["revision"],
                                      plan.get("mirror", "github"))
            for part in parts:
                if part["sha256"] in plan["archiveDownloads"]:
                    download(part, "https://github.com/DAGroup-PKU/ESPA/releases/download/" +
                             part["tag"] + "/" + part["asset"], self.archive(part))
        if kind == "download" and not self.weight_dir(weights).exists():
            check(not self.local_weights_only and not weights["repo"].startswith("local/"), "local_weights_required")
            # A confirmed reuse plan must never silently become a weight download.
            check(not plan["stamps"], "source_changed")
            assets.directory(self.weight_stage(weights))
            for file in weights["files"]:
                url = "https://huggingface.co/" + weights["repo"] + "/resolve/" + weights["revision"] + "/"
                download(file, url + urllib.parse.quote(file["path"]), self.weight_stage(weights) / file["path"])
            self.check_cancel()
            check(not self.weight_dir(weights).exists(), "source_changed")
            self.weight_stage(weights).rename(self.weight_dir(weights))
        has_files = kind in ("download", "local")
        self.phase(job, "verifying", checkedBytes=0,
                   checkTotalBytes=sum(f["bytes"] for f in weights["files"]) if has_files else 0)
        if has_files:
            folder = Path(plan["folder"])
            def checked(delta):
                # Track local I/O separately. None of these bytes are a download.
                with self.lock:
                    job["checkedBytes"] += delta
            def verify(f):
                path = folder / Path(f["path"]).relative_to(plan["relative"])
                before = assets.stamp(path)
                check(not plan["stamps"] or plan["stamps"][f["path"]] == before, "source_changed")
                check(assets.valid(path, f, self.check_cancel, progress=checked), "weights_mismatch")
                return path, before
            # Large sharded models can be hundreds of GB. Bound concurrent reads,
            # and recheck earlier shards once the whole set has been verified.
            with ThreadPoolExecutor(max_workers=4) as pool:
                pending = [pool.submit(verify, f) for f in weights["files"]]
                try:
                    plan["verifiedFiles"] = [future.result() for future in pending]
                finally:
                    for future in pending:
                        future.cancel()
        if plan["scope"] != "weights":
            for part in parts:
                dest = self.component_path(part)
                if dest.exists():
                    self.verify_parts([part], self.check_cancel)
                elif part["sha256"] in plan.get("layerParts", ()):
                    self.delivery.install(part, self.layer_cache, dest, self.verify_code, self.check_cancel)
                else:
                    stamp = plan["archiveStamps"].get(part["sha256"])
                    check(part["sha256"] in plan["archiveDownloads"] or
                          (stamp and os.path.lexists(self.archive(part)) and assets.stamp(self.archive(part)) == stamp),
                          "source_changed")
                    assets.unpack(self.archive(part), dest, part, self.verify_code, self.check_cancel)

    def switch(self, job, plan, rollback=None):
        prior = self.generation(self.active["current"]) if self.active else None
        candidate = identifier()
        if rollback:
            parts = self.parts_for(rollback["bindings"])
            self.verify_parts(parts, self.check_cancel)
            record = dict(rollback, generationId=candidate)
        else:
            bindings = plan["preserved"].copy()
            record = dict(generationId=candidate, core=plan["core"], bindings=bindings)
            parts = self.parts_for([*bindings, plan["ref"]])
        self.phase(job, "waitingForIdle", candidate=candidate)
        self.idle.clear()
        self.switching = True
        self.notify()
        stopped = False
        try:
            deadline = time.monotonic() + 3600
            while not self.idle.wait(.25) or not self.service.idle():
                self.check_cancel()
                check(time.monotonic() < deadline, "model_busy")
            old = self.service.inventory() if self.service.proc else {}
            self.phase(job, "preparing")
            self.service.stop()
            stopped = True
            self.verify_parts(parts, self.check_cancel)
            self.launch(record, "prepare", parts)
            if not rollback:
                source = plan["source"]
                for path, stamp in plan.get("verifiedFiles", ()):
                    check(assets.stamp(path) == stamp, "source_changed")
                def registering(done, total):
                    with self.lock:
                        job.update(registeredBytes=done, registerTotalBytes=total)
                model = source.get("modelId") or self.service.register(
                    plan["folder"], job["jobId"], self.check_cancel, progress=registering)
                bindings = [b for b in record["bindings"] if b["modelId"] != model]
                bindings.append(dict(plan["ref"], modelId=model))
                record["bindings"] = bindings
            self.phase(job, "probing", modelId=record["bindings"][-1]["modelId"])
            for binding in record["bindings"]:
                self.check_cancel()
                combo, selected, _ = self.lookup(binding)
                self.service.probe(candidate, binding, combo, [installed(c) for c in selected])
            self.phase(job, "committing")
            assets.atomic(self.base / "generations" / (candidate + ".json"), record, immutable=True)
            self.service.stop()
            self.launch(record, "serve", self.parts_for(record["bindings"]))
            self.service.verify_serving(candidate, record["bindings"], self.lookup, old)
            check(self.service.proc.poll() is None, "runtime_unavailable")
            check(read(self.base.parent / "NativeHost/roster.json")["workspaceId"] == self.workspace, "workspace_changed")
            check((read(self.pointer) if self.pointer.exists() else None) == self.active, "catalog_changed")
            pointer = dict(current=candidate, previous=prior["generationId"] if prior else None)
            assets.atomic(self.pointer, pointer)
            self.active = pointer
            stopped = False
            assets.atomic(self.base / "activated", b"1")
        except Exception:
            if stopped:
                self.service.stop()
                try:
                    self.restore()
                except Exception:
                    self.service.stop()
                    raise Rejected("restore_failed") from None
            raise
        finally:
            self.switching = False
            self.notify()

    def perform(self, job, plan, rollback):
        try:
            if not rollback:
                self.materialize(job, plan)
            if rollback or plan["scope"] == "full":
                self.switch(job, plan, rollback)
            self.phase(job, "completed", completedBytes=job["totalBytes"])
        except Exception as exc:
            code = exc.code if isinstance(exc, Rejected) else "runtime_unavailable"
            self.phase(job, "cancelled" if code == "cancelled" else "failed", code=code)
        finally:
            self.notify()

    def handle(self, message):
        with self.lock:
            data = dict(message)
            check(data.pop("workspaceId", None) == self.workspace and
                  read(self.base.parent / "NativeHost/roster.json")["workspaceId"] == self.workspace, "workspace_changed")
            action = data.pop("action", None)
            jobs = self.history["jobs"]
            requests = self.history["requests"]
            def get(job_id):
                check(is_uuid(job_id) and job_id in jobs and jobs[job_id]["workspaceId"] == self.workspace, "job_missing", 404)
                return jobs[job_id]
            if action == "packageCatalog":
                validate(data, "")
                recent = max((j for j in jobs.values() if j["workspaceId"] == self.workspace),
                             key=lambda j: j["created"], default=None)
                return dict(active=self.active_summary(), job=recent.copy() if recent else None,
                            localWeights=self.inventory(), installedComponents=self.installed_components())
            if action == "packagePreview":
                plan = self.plan(data)
                key = identifier()
                self.plans[key] = (time.monotonic(), plan)
                if len(self.plans) > 128:
                    self.plans.pop(next(iter(self.plans)))
                return dict(planId=key, weightsReused=bool(plan["stamps"]) or plan["source"]["kind"] == "registered",
                            components=sorted(p["id"] + "@" + p["version"]
                                              for p in self.parts_for([*plan["preserved"], plan["ref"]])),
                            **{f: plan[f] for f in ("missing", "reused", "requiredBytes", "downloadBytes")})
            if action == "packageJob":
                validate(data, "jobId")
                return dict(job=get(data["jobId"]).copy(), active=self.active_summary())
            rid = data.pop("requestId", None)
            check(is_uuid(rid), "invalid_request", 400)
            if rid in requests:
                prev = requests[rid]
                check(message == prev["input"], "request_conflict")
                return dict(job=get(prev["jobId"]).copy(), active=self.active_summary())
            if action == "packageCancel":
                validate(data, "jobId")
                job = get(data["jobId"])
                check(job["status"] not in (*TERMINAL, "committing"), "already_committing")
                self.stop_event.set()
                requests[rid] = dict(input=message, jobId=job["jobId"])
                self.save()
                return dict(job=job.copy())
            check(not self.closing and not (self.worker and self.worker.is_alive()), "model_busy")
            rollback, plan = None, None
            if action == "packageRollback":
                validate(data, "generationId")
                check(self.active and self.active["previous"] == data["generationId"] and is_uuid(data["generationId"]),
                      "catalog_changed")
                rollback = self.generation(data["generationId"])
            elif action == "packageConfirm":
                validate(data, "planId")
                key = data["planId"]
                check(is_uuid(key) and key in self.plans, "plan_expired")
                date, plan = self.plans.pop(key)
                check(time.monotonic() - date < 300 and self.active == plan["active"], "plan_expired")
                check(self.plan(dict(combinationId=plan["ref"]["combinationId"], scope=plan["scope"],
                                     source=plan["source"], **({"mirror": plan["mirror"]} if "mirror" in plan else {})))
                      == plan, "plan_expired")
            else:
                raise Rejected("invalid_request", 400)
            job_id = identifier()
            job = dict(jobId=job_id, workspaceId=self.workspace, created=time.time(), status="queued",
                       scope=plan["scope"] if plan else "rollback", completedBytes=0,
                       totalBytes=plan["downloadBytes"] if plan else 0)
            requests[rid] = dict(input=message, jobId=job_id)
            jobs[job_id] = job
            self.save()
            self.stop_event.clear()
            self.worker = threading.Thread(target=self.perform, args=(job, plan, rollback), daemon=True)
            self.worker.start()
            return dict(job=job.copy())

    def __enter__(self):
        try:
            self.restore()
        except Exception:
            self.service.stop()
            raise
        self.channel, self.peer = socket.socketpair()
        self.writer = threading.Lock()
        self.notify = lambda: self.send({"state": self.snapshot()})
        self.reader = threading.Thread(target=self.listen, daemon=True)
        self.reader.start()
        self.notify()
        return self

    def send(self, value):
        with self.writer:
            try:
                self.channel.sendall(json.dumps(value, separators=(",", ":")).encode() + b"\n")
            except OSError:
                self.stop_event.set()

    def listen(self):
        with self.channel.makefile("rb") as stream:
            while not self.closing:
                line = stream.readline(32769)
                if not line or len(line) > 32768:
                    self.stop_event.set()
                    return
                entry = json.loads(line, object_pairs_hook=assets.unique)
                if entry.get("idle") is True:
                    self.idle.set()
                    continue
                try:
                    result = self.handle(entry["body"])
                    self.send(dict(id=entry["id"], value=result, state=self.snapshot()))
                except Rejected as exc:
                    self.send(dict(id=entry["id"], error=exc.code, status=exc.status))
                except (ValueError, TypeError, KeyError, OSError):
                    self.send(dict(id=entry["id"], error="invalid_request", status=400))

    def __exit__(self, *_):
        self.closing = True
        self.stop_event.set()
        self.idle.set()
        self.peer.close()
        with suppress(OSError):
            self.channel.shutdown(socket.SHUT_RDWR)
        self.channel.close()
        self.reader.join(10)
        if self.worker:
            self.worker.join()
        self.service.stop()
