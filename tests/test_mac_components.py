"""Local tests for the public Mac component installer."""
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import plistlib
import runpy
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import Mock, patch


PUBLIC = Path(__file__).resolve().parents[1]
SCRIPT = PUBLIC / "engines/mac/mac_components.py"
spec = importlib.util.spec_from_file_location("mac_components", SCRIPT)
mac = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mac)


def sha(data):
    return hashlib.sha256(data).hexdigest()


@unittest.skipIf(os.name == "nt", "Mac components require POSIX file modes and symlinks")
class MacComponents(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.archive = self.root / "engine.tar.gz"
        self.dest = self.root / "installed"
        self.files = {name: {"mode": 0o644, "sha256": sha(b"payload")} for name in
                      (*mac.INTERFACES, mac.RUNTIME, "qwen-strata/python/lib/python3.12/os.pyc")}
        self.files[mac.LAUNCHER] = {"mode": 0o755, "sha256": sha(b"payload")}
        self.files["bin/lumi-engine"] = {"link": "../" + mac.LAUNCHER}
        self.files["lumi-mac/qwen-strata/python"] = {"link": "../../qwen-strata/python"}
        self.manifest = dict(binary=True, api=1, worker_api=1, arch="arm64", platform="darwin",
                             files=self.files, engine_sha256=sha(b"payload"))

    def pack(self, *, order=None, hardlink=False, mode=None, body=b"payload"):
        raw = json.dumps(self.manifest).encode()
        with tarfile.open(self.archive, "w:gz") as tar:
            for name in order or [mac.MANIFEST, *self.files]:
                item = tarfile.TarInfo(name)
                record = self.files.get(name, {})
                if "link" in record:
                    item.type = tarfile.LNKTYPE if hardlink else tarfile.SYMTYPE
                    item.linkname = record["link"]
                    tar.addfile(item)
                else:
                    data = raw if name == mac.MANIFEST else body
                    item.size = len(data)
                    item.mode = record.get("mode", 0o644)
                    if name == mac.LAUNCHER and mode is not None:
                        item.mode = mode
                    tar.addfile(item, io.BytesIO(data))
        return sha(raw)

    def rejected(self, digest):
        with self.assertRaises(ValueError):
            mac.extract_engine(self.archive, self.dest, digest)
        self.assertEqual(list(self.root.iterdir()), [self.archive])

    def test_verify_fresh_and_installed(self):
        digest = self.pack()
        self.assertEqual(mac.extract_engine(self.archive, self.dest, digest), self.manifest)
        self.assertEqual(mac.verify_engine(self.dest, digest), self.manifest)
        self.assertTrue((self.dest / "bin/lumi-engine").samefile(self.dest / mac.LAUNCHER))
        self.assertTrue((self.dest / "lumi-mac/qwen-strata/python").is_dir())
        (self.dest / "bin/manager.py").touch()
        (self.dest / "models").mkdir()
        (self.dest / "models/registry.json").touch()
        (self.dest / "token").touch()
        (self.dest / "lumi-mac/assets").mkdir()
        (self.dest / "lumi-mac/assets/tokenizer.json").touch()
        (self.dest / "lumi-mac/views").mkdir()
        (self.dest / "lumi-mac/views/state").touch()
        (self.dest / mac.INTERFACES[0]).chmod(0o600)
        with self.assertRaises(ValueError):
            mac.verify_engine(self.dest, digest)
        self.assertEqual(mac.verify_engine(self.dest, digest, installed=True), self.manifest)
        with self.assertRaises(FileExistsError):
            mac.extract_engine(self.archive, self.dest, digest)
        (self.dest / mac.LAUNCHER).chmod(0o644)
        with self.assertRaises(ValueError):
            mac.verify_engine(self.dest, digest, installed=True)
        (self.dest / mac.LAUNCHER).chmod(0o755)
        (self.dest / mac.INTERFACES[1]).write_bytes(b"modified")
        with self.assertRaises(ValueError):
            mac.verify_engine(self.dest, digest, installed=True)

    def test_missing_or_changed_installed_link(self):
        digest = self.pack()
        mac.extract_engine(self.archive, self.dest, digest)
        link = self.dest / "bin/lumi-engine"
        link.unlink()
        with self.assertRaises(ValueError):
            mac.verify_engine(self.dest, digest, installed=True)
        link.symlink_to(self.dest / mac.LAUNCHER)
        with self.assertRaises(ValueError):
            mac.verify_engine(self.dest, digest, installed=True)

    def test_pinned_manifest_and_binary_contract(self):
        self.pack()
        self.rejected("0" * 64)
        for key, value in (("api", True), ("worker_api", 2), ("platform", "linux"),
                           ("arch", "x86_64"), ("binary", False), ("engine_sha256", "0" * 64)):
            with self.subTest(key=key):
                original = self.manifest[key]
                self.manifest[key] = value
                self.rejected(self.pack())
                self.manifest[key] = original

    def test_invalid_members_are_atomic(self):
        self.rejected(self.pack(hardlink=True))
        self.rejected(self.pack(mode=0o4755))
        self.rejected(self.pack(body=b"wrong"))
        self.rejected(self.pack(order=[mac.LAUNCHER, mac.MANIFEST]))
        self.rejected(self.pack(order=[mac.MANIFEST, *self.files, mac.LAUNCHER]))
        self.rejected(self.pack(order=[mac.MANIFEST, *self.files, "extra"]))
        self.rejected(self.pack(order=[mac.MANIFEST, mac.LAUNCHER]))

    def test_bad_paths_and_private_bytecode(self):
        for name in ("../bad", "/bin/other", "bin/../bad", "bin//other", "bin/alt\\path", "bin/other.py",
                     "qwen-strata/metal/moe.metal", "lumi-mac/engine/gdn.MSL", "qwen-strata/metal/kernel.h",
                     "lumi-mac/engine/private.pyc", "lumi-mac/python/lib/python3.12/a.py", "bin/lumi-engine/a",
                     "bin/LUMI-ENGINE"):
            with self.subTest(name=name):
                self.files[name] = self.files[mac.RUNTIME]
                self.rejected(self.pack())
                del self.files[name]

    def test_links_must_resolve_within_inventory(self):
        for value in ("/outside", "../../outside", "../missing", "lumi-engine", "lumi-engine/../other"):
            with self.subTest(value=value):
                self.files["bin/alias"] = {"link": value}
                self.rejected(self.pack())


class MacFirstLaunch(unittest.TestCase):
    def setUp(self):
        self.runtime = runpy.run_path(str(SCRIPT.with_name("mac_runtime.py")))
        self.launch = runpy.run_path(str(PUBLIC / "launch.py"))
        self.entry = self.asset("OpenESPA-v1-macos-arm64.dmg", "openespa-mac")
        self.engine = self.asset("lumi-engine-macos-arm64.tar.gz", "lumi-mac-components")
        self.engine.update(version="v1", component_sha256="b" * 64)
        self.entry["engine"] = self.engine
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    def asset(self, name, kind):
        digest = sha(b"asset")
        url = self.runtime["RELEASES"] + "v1/" + name
        return dict(format=kind, sha256=digest, parts=[dict(sha256=digest, url=url)])

    def test_dispatch_from_isolated_launcher(self):
        install = Mock(return_value=self.root / "ESPA.app")
        main = self.launch["mac_app"]
        with patch.dict(main.__globals__, checked_manifest=lambda key: self.entry), \
                patch.object(runpy, "run_path", return_value={"install": install}) as loader:
            self.assertEqual(main(), install.return_value)
        loader.assert_called_once_with(str(SCRIPT.with_name("mac_runtime.py")))
        install.assert_called_once_with(self.entry, self.launch["download"])

    def test_matched_host_and_engine(self):
        validate = self.runtime["validate"]
        self.assertEqual(validate(self.entry), self.engine)
        self.assertEqual(validate(dict(format="openespa-mac", engine=self.engine), mounted=True), self.engine)
        for asset in (self.engine, self.entry):
            with patch.dict(asset["parts"][0], url="https://example.org/file"):
                with self.assertRaises(ValueError):
                    validate(self.entry)
            with patch.dict(asset, sha256="0" * 64):
                with self.assertRaises(ValueError):
                    validate(self.entry)
        with patch.dict(self.engine, version="v2"):
            with self.assertRaises(ValueError):
                validate(self.entry)
        with patch.dict(self.engine, component_sha256=""):
            with self.assertRaises(ValueError):
                validate(self.entry)

    def test_damaged_download_and_cache(self):
        fetch = self.runtime["fetch"]
        download = self.launch["download"]
        with patch.dict(os.environ, ESPA_MAC_ASSET_DIR=""), \
                patch.dict(download.__globals__, release_stream=lambda url: io.BytesIO(b"corrupt")):
            with self.assertRaises(ValueError):
                fetch(self.engine, self.root, download)
            self.assertEqual(list(self.root.iterdir()), [])
        with patch.dict(os.environ, ESPA_MAC_ASSET_DIR=""):
            valid = Mock(side_effect=lambda entry, path: path.write_bytes(b"asset"))
            cached = fetch(self.engine, self.root, valid)
            self.assertEqual(fetch(self.engine, self.root, valid), cached)
            valid.assert_called_once()
            cached.write_bytes(b"corrupt")
            self.assertEqual(fetch(self.engine, self.root, valid).read_bytes(), b"asset")
            self.assertEqual(valid.call_count, 2)

    def preview(self):
        self.engine["version"] = "preview-v1"
        for item in (self.engine, self.entry):
            part = item["parts"][0]
            part["url"] = part["url"].replace("v1", "preview-v1")

    def test_preview_uses_espa_release_and_launcher_download(self):
        self.preview()
        validate = self.runtime["validate"]
        self.assertEqual(validate(self.entry), self.engine)
        self.assertEqual(validate(dict(format="openespa-mac", engine=self.engine), mounted=True), self.engine)
        download = self.launch["download"]
        for item in (self.engine, self.entry):
            part = item["parts"][0]
            self.assertTrue(part["url"].startswith("https://github.com/DAGroup-PKU/ESPA/releases/download/preview-v1/"))
            for invalid in (part["url"].replace("/ESPA/", "/ESPA-mirror/"), part["url"].replace("preview-v1/", "v1/")):
                with patch.dict(part, url=invalid), self.assertRaises(ValueError):
                    validate(self.entry)
            stream = Mock(return_value=io.BytesIO(b"asset"))
            with patch.dict(os.environ, ESPA_MAC_ASSET_DIR=""), patch.dict(download.__globals__, release_stream=stream):
                cached = self.runtime["fetch"](item, self.root, download)
                self.assertEqual(cached.read_bytes(), b"asset")
                self.assertEqual(self.runtime["fetch"](item, self.root, download), cached)
                stream.assert_called_once_with(part["url"])

    @unittest.skipIf(os.name == "nt", "Mac installation needs fcntl")
    def test_preview_refuses_existing_app_before_download(self):
        self.preview()
        home = self.root / "home"
        contents = home / "Applications/ESPA.app/Contents"
        contents.mkdir(parents=True)
        (contents / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": "app.dapa.personal"}))
        with patch.object(sys, "platform", "darwin"), patch("platform.machine", return_value="arm64"), \
                patch("platform.mac_ver", return_value=("26.2", (), "arm64")), \
                self.assertRaisesRegex(ValueError, "预览版"):
            self.runtime["install"](self.entry, self.fail, isolated_home=home)

    def test_offline_assets_must_match_the_same_lock(self):
        name = self.engine["parts"][0]["url"].rsplit("/", 1)[1]
        cache = self.root / "cache"
        cache.mkdir()
        with patch.dict(os.environ, ESPA_MAC_ASSET_DIR=str(self.root)):
            (self.root / name).write_bytes(b"bad")
            with self.assertRaises(ValueError):
                self.runtime["fetch"](self.engine, cache, self.fail)
            self.assertEqual(list(cache.iterdir()), [])
            (self.root / name).write_bytes(b"asset")
            self.assertEqual(self.runtime["fetch"](self.engine, cache, self.fail).read_bytes(), b"asset")

    def test_mismatched_volume_never_runs_installer(self):
        folder = self.root / ".bootstrap"
        folder.mkdir()
        (folder / "engine.json").write_text("{}")
        with self.assertRaisesRegex(ValueError, "different LUMI"):
            self.runtime["assemble"](self.root, self.root / "stage", self.engine, self.root / "archive")
        self.assertFalse((self.root / "stage").exists())
