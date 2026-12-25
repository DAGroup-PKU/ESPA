# SPDX-License-Identifier: MIT
"""Optional transport for signed v1 components. A layer never defines executable paths."""
import gzip
import hashlib
import io
import json
import os
from pathlib import Path
import re
import tarfile
import tempfile
import zlib

if __package__:
    from . import package_assets as assets
else:
    import package_assets as assets

check = assets.check
INDEX = "delivery-v1.json"
MAX_INDEX = 2 << 20
MAC_BUCKET = "DAGroup-PKU/LUMI-engines"


def codec():
    # Original v1 releases use CPython PAX tar + gzip level 3. Fail closed on
    # other encoders rather than silently fetching another full archive.
    return "tar-pax-gzip3-" + zlib.ZLIB_RUNTIME_VERSION


def _digest(value):
    return isinstance(value, str) and re.fullmatch("[0-9a-f]{64}", value)


def _files(stream, limit, cancel):
    # 8-byte big-endian length followed by file bytes. No paths, flags or commands.
    while size := stream.read(8):
        cancel()
        check(len(size) == 8, "invalid_length")
        count = int.from_bytes(size, "big")
        limit -= count + 8
        check(limit >= 0, "invalid_length")
        yield count
    check(limit == 0, "invalid_length")


class _Reader:
    """Allow cancellation inside tarfile.addfile, including large Metal libraries."""

    def __init__(self, store, cancel):
        self.store, self.cancel = store, cancel

    def read(self, size):
        self.cancel()
        return self.store.read(size)


class Delivery:
    """The app seals the index and bundled Core layers. The catalog pins the final bytes."""

    @classmethod
    def load(cls, resources, catalog, digest):
        path = resources / INDEX
        if not os.path.lexists(path):
            return None
        check(assets.regular(path).st_size <= MAX_INDEX, "invalid_length")
        index = json.loads(path.read_bytes(), object_pairs_hook=assets.unique)
        if isinstance(index, dict) and "modelFolders" in index:
            return ArchiveDelivery(resources, catalog, digest, index)
        return cls(resources, catalog, digest, index)

    def __init__(self, resources, catalog, digest, index):
        self.resources = resources
        fields = {"version", "codec", "catalogSha256", "parts", "layers"}
        check(isinstance(index, dict) and set(index) in (fields, fields | {"hfRepo"}, fields | {"hfBucket"}))
        self.hf_bucket = index.get("hfBucket")
        if "hfBucket" in index:
            check(self.hf_bucket == MAC_BUCKET, "invalid_source")
        self.hf_repo = index.get("hfRepo")
        if "hfRepo" in index:
            segment = r"[A-Za-z0-9][A-Za-z0-9._-]{0,95}"
            check(isinstance(self.hf_repo, str) and re.fullmatch(segment + "/" + segment, self.hf_repo)
                  and ".." not in self.hf_repo and "--" not in self.hf_repo, "invalid_source")
        check(type(index["version"]) is int and index["version"] == 1)
        check(isinstance(index["codec"], str) and re.fullmatch(r"tar-pax-gzip3-[0-9][a-zA-Z0-9.\-]{0,48}",
                                                             index["codec"]))
        # An OS update must not strand already installed and verified generations.
        self.compatible = index["codec"] == codec()
        check(index["catalogSha256"] == digest, "catalog_changed")
        self.parts, self.layers = index["parts"], index["layers"]
        check(isinstance(self.parts, dict) and self.parts and isinstance(self.layers, dict))
        known = {c["sha256"]: c for c in catalog["components"]}
        referenced = set()
        self.builtin = set()
        for key, layer in self.layers.items():
            check(_digest(key) and isinstance(layer, dict) and set(layer) == {"bytes", "expandedBytes"})
            check(all(type(n) is int and n > 0 for n in layer.values()))
        for key, recipe in self.parts.items():
            check(key in known and isinstance(recipe, dict) and set(recipe) == {"mtime", "layers"})
            check(type(recipe["mtime"]) is int and 0 <= recipe["mtime"] < 2**32)
            refs = recipe["layers"]
            check(isinstance(refs, list) and 0 < len(refs) <= 256 and
                  all(_digest(k) and k in self.layers for k in refs) and len(refs) == len(set(refs)))
            limit = known[key]["expandedBytes"] + 2 * assets.MAX_MANIFEST
            check(sum(self.layers[k]["expandedBytes"] for k in refs) <= limit)
            check(sum(self.layers[k]["bytes"] for k in refs) <= limit)
            referenced.update(refs)
            if known[key]["id"] == "lumi-core":
                self.builtin.update(refs)
        check(referenced == self.layers.keys() and self.builtin)

    @property
    def has_huggingface(self):
        return bool(self.hf_bucket or self.hf_repo)

    def files(self):
        check(self.compatible)
        yield self.resources / INDEX
        for key in sorted(self.builtin):
            path = self.resources / "builtin" / (key + ".gz")
            check(assets.valid(path, self.item(key)), "digest_mismatch")
            yield path

    def item(self, key):
        return dict(self.layers[key], sha256=key)

    def estimates(self, catalog):
        # Cold install display only. The authoritative preview also accounts for
        # existing components, cached layers, weights and cross-core upgrades.
        components = {(c["id"], c["version"]): c for c in catalog["components"]}
        estimates = {}
        for combo in catalog["combinations"]:
            parts = [components[(p["id"], p["version"])] for p in combo["components"]]
            refs = [p for p in parts if p["sha256"] in self.parts]
            if not refs:
                continue
            keys = {k for p in refs for k in self.parts[p["sha256"]]["layers"]}
            size = sum(self.layers[k]["bytes"] for k in keys - self.builtin)
            size += sum(p["bytes"] for p in parts if p not in refs)
            scratch = max(p["bytes"] + sum(self.layers[k]["expandedBytes"]
                          for k in self.parts[p["sha256"]]["layers"]) for p in refs)
            estimates[combo["combinationId"]] = dict(packageBytes=size, scratchBytes=scratch,
                                                      bundledCore=any(p["id"] == "lumi-core" for p in refs))
            if self.has_huggingface and len(refs) == len(parts):
                estimates[combo["combinationId"]]["dualSource"] = True
        return estimates

    def path(self, key, cache):
        return (self.resources / "builtin" if key in self.builtin else cache) / (key + ".gz")

    def plan(self, parts, cache):
        """Deduplicate across the whole transaction, including any rebinding on core upgrade."""
        check(self.compatible)
        missing, present = [], {}
        scratch = 0
        seen = set()
        for part in parts:
            recipe = self.parts[part["sha256"]]
            scratch = max(scratch, part["bytes"] + sum(self.layers[k]["expandedBytes"] for k in recipe["layers"]))
            for key in recipe["layers"]:
                if key in seen:
                    continue
                seen.add(key)
                path = self.path(key, cache)
                if os.path.lexists(path):
                    before = assets.stamp(path)
                    check(before[2] == self.layers[key]["bytes"], "digest_mismatch")
                    present[key] = before
                else:
                    check(key not in self.builtin, "component_missing")
                    missing.append(key)
        return dict(missing=missing, present=present, scratch=scratch,
                    bytes=sum(self.layers[key]["bytes"] for key in missing))

    def layer_url(self, key, revision, mirror):
        check(key in self.layers and key not in self.builtin and type(revision) is int, "invalid_source")
        if mirror == "huggingface":
            if self.hf_bucket:
                return f"https://huggingface.co/buckets/{MAC_BUCKET}/resolve/macOS/layers-{revision}/{key}.gz"
            check(self.hf_repo, "invalid_source")
            return f"https://huggingface.co/{self.hf_repo}/resolve/layers-{revision}/{key}.gz"
        check(mirror == "github", "invalid_source")
        return f"https://github.com/DAGroup-PKU/ESPA/releases/download/layers-{revision}/{key}.gz"

    def prepare(self, plan, cache, download, revision, mirror="github"):
        for key, before in plan["present"].items():
            check(assets.stamp(self.path(key, cache)) == before, "source_changed")
        for key in plan["missing"]:
            # This namespace is independent of component tags. No URLs from the index.
            url = self.layer_url(key, revision, mirror)
            download(self.item(key), url, self.path(key, cache))

    def _collect(self, recipe, cache, store, cancel):
        offsets = {}
        for key in recipe["layers"]:
            path = self.path(key, cache)
            check(assets.valid(path, self.item(key), cancel), "digest_mismatch")
            with gzip.open(path, "rb") as stream:
                for size in _files(stream, self.layers[key]["expandedBytes"], cancel):
                    start = store.tell()
                    digest = hashlib.sha256()
                    while store.tell() - start < size:
                        cancel()
                        block = stream.read(min(size - (store.tell() - start), assets.CHUNK))
                        check(block, "invalid_length")
                        digest.update(block)
                        store.write(block)
                    sha = digest.hexdigest()
                    check(sha not in offsets, "digest_mismatch")
                    offsets[sha] = (start, size)
        return offsets

    def assemble(self, part, cache, target, cancel):
        """Reproduce the original signed tar.gz including its timestamp and header."""
        check(self.compatible)
        recipe = self.parts[part["sha256"]]
        with tempfile.TemporaryFile(dir=target.parent) as store:
            offsets = self._collect(recipe, cache, store, cancel)
            check(part["manifestSha256"] in offsets, "digest_mismatch")
            pos, size = offsets[part["manifestSha256"]]
            check(size <= assets.MAX_MANIFEST)
            store.seek(pos)
            raw = store.read(size)
            rows = assets.manifest(raw, part)
            check(set(offsets) == {part["manifestSha256"], *(r["sha256"] for r in rows.values())},
                  "digest_mismatch")
            with target.open("xb") as output, gzip.GzipFile(
                filename=part["asset"], mode="wb", fileobj=output, compresslevel=3, mtime=recipe["mtime"]
            ) as gz, tarfile.open(fileobj=gz, mode="w", format=tarfile.PAX_FORMAT) as bundle:
                header = tarfile.TarInfo("component.json")
                header.size = size
                bundle.addfile(header, io.BytesIO(raw))
                reader = _Reader(store, cancel)
                for name, row in rows.items():
                    cancel()
                    pos, size = offsets[row["sha256"]]
                    check(size == row["bytes"], "digest_mismatch")
                    store.seek(pos)
                    header = tarfile.TarInfo(name)
                    header.mode = 0o755 if row["executable"] else 0o644
                    header.size = size
                    bundle.addfile(header, reader)
        check(assets.valid(target, part, cancel), "digest_mismatch")

    def install(self, part, cache, dest, verify_code, cancel):
        assets.directory(dest.parent)
        with tempfile.TemporaryDirectory(dir=dest.parent) as temp:
            target = Path(temp) / part["asset"]
            self.assemble(part, cache, target, cancel)
            assets.unpack(target, dest, part, verify_code, cancel)


class ArchiveDelivery:
    """One signed component archive per variant. Only Core is bundled with ESPA."""
    compatible = True
    has_huggingface = True
    hf_bucket = MAC_BUCKET

    def __init__(self, resources, catalog, digest, index):
        check(set(index) == {"version", "catalogSha256", "hfBucket", "modelFolders"})
        check(type(index["version"]) is int and index["version"] == 1)
        check(_digest(digest) and digest == index["catalogSha256"], "catalog_changed")
        check(index["hfBucket"] == MAC_BUCKET, "invalid_source")
        self.resources = resources
        self.folders = index["modelFolders"]
        check(isinstance(self.folders, dict) and self.folders, "invalid_source")
        self.parts = {}
        self.builtin = set()
        identities = set()
        for row in catalog["components"]:
            name, version, key = row["id"], row["version"], row["sha256"]
            check(re.fullmatch(r"lumi-[a-z0-9][a-z0-9-]{0,87}", name)
                  and re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9._-]{0,95}", row["tag"])
                  and re.fullmatch(r"[0-9]+[.][0-9]+[.][0-9]+", version)
                  and row["asset"] == f"{name}-{version}-macos-arm64.tar.gz", "invalid_source")
            check(_digest(key) and key not in self.parts and name not in identities)
            identities.add(name)
            self.parts[key] = row
            if name == "lumi-core":
                self.builtin.add(key)
        check(len(self.builtin) == 1 and set(self.folders) == identities - {"lumi-core"}, "invalid_source")
        for folder in self.folders.values():
            check(isinstance(folder, str) and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,95}", folder)
                  and ".." not in folder and not folder.endswith("."), "invalid_source")

    def successor(self, catalog, digest):
        """Keep the sealed mirrors, component identities and Core for this App generation."""
        candidate = ArchiveDelivery(self.resources, catalog, digest, dict(
            version=1, catalogSha256=digest, hfBucket=self.hf_bucket, modelFolders=self.folders))
        check(self.builtin == candidate.builtin, "core_conflict")
        return candidate

    def path(self, key, cache):
        if key in self.builtin:
            return self.resources / "builtin" / self.parts[key]["asset"]
        return cache / (key + ".tar.gz")

    def files(self):
        yield self.resources / INDEX
        for key in self.builtin:
            core = self.path(key, None)
            check(assets.valid(core, self.parts[key]), "digest_mismatch")
            yield core

    @staticmethod
    def mirrored(row):
        # Revision 22 predates the Q2 mirror. Keep the original signed tag and
        # only enable its verified archive, not other GitHub-only releases.
        if not row["tag"].startswith("lumi-github-"):
            return True
        return (row["id"] == "lumi-qwen38-gsqrco" and row["version"] == "1.1.1"
                and row["tag"] == "lumi-github-qwen38-gsqrco-macos-1.1.1"
                and row["asset"] == "lumi-qwen38-gsqrco-1.1.1-macos-arm64.tar.gz"
                and row["sha256"] == "7e2208c499f3a573845a6bd1572ae47b2044d4043dba7ac279d528a30e8b5ae2")

    def estimates(self, catalog):
        sizes = {(r["id"], r["version"]): r["bytes"] for r in self.parts.values()}
        mirrored = {r["id"]: self.mirrored(r) for r in self.parts.values()}
        return {c["combinationId"]: dict(
            packageBytes=sum(sizes[p["id"], p["version"]] for p in c["components"] if p["id"] != "lumi-core"),
            scratchBytes=0, bundledCore=True,
            dualSource=all(mirrored[p["id"]] for p in c["components"] if p["id"] != "lumi-core"))
            for c in catalog["combinations"]}

    def plan(self, parts, cache):
        present, missing = {}, []
        for key in dict.fromkeys(p["sha256"] for p in parts):
            path = self.path(key, cache)
            if os.path.lexists(path):
                present[key] = assets.stamp(path)
                check(present[key][2] == self.parts[key]["bytes"], "digest_mismatch")
            else:
                check(key not in self.builtin, "component_missing")
                missing.append(key)
        return dict(present=present, missing=missing, scratch=0,
                    bytes=sum(self.parts[k]["bytes"] for k in missing))

    def archive_url(self, key, mirror):
        check(key in self.parts and key not in self.builtin, "invalid_source")
        row = self.parts[key]
        asset = row["asset"]
        if mirror == "huggingface":
            check(self.mirrored(row), "invalid_source")
            folder = self.folders[row["id"]]
            return f"https://huggingface.co/buckets/{MAC_BUCKET}/resolve/macOS/{folder}/{asset}"
        check(mirror == "github", "invalid_source")
        return f"https://github.com/DAGroup-PKU/ESPA/releases/download/{row['tag']}/{asset}"

    def prepare(self, plan, cache, download, revision, mirror="github"):
        for key, stamp in plan["present"].items():
            check(assets.stamp(self.path(key, cache)) == stamp, "source_changed")
        for key in plan["missing"]:
            download(self.parts[key], self.archive_url(key, mirror), self.path(key, cache))

    def install(self, part, cache, dest, verify_code, cancel):
        check(self.parts.get(part["sha256"]) == part, "catalog_changed")
        assets.unpack(self.path(part["sha256"], cache), dest, part, verify_code, cancel)
