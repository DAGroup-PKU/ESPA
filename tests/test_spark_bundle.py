"""Check the two Spark install paths without a GPU or a dependency download."""
from contextlib import contextmanager
import hashlib
import io
import json
from pathlib import Path
import runpy
import tarfile
import tempfile
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
LAUNCH = runpy.run_path(str(ROOT / "launch.py"))
KEY = "windows-arm64-cuda"


def tar_bytes(name, data):
    result = io.BytesIO()
    with tarfile.open(fileobj=result, mode="w:gz") as tar:
        entry = tarfile.TarInfo(name)
        entry.size = len(data)
        tar.addfile(entry, io.BytesIO(data))
    return result.getvalue()


@contextmanager
def workspace(root, entry):
    parent = root / "engine" / KEY
    parent.mkdir(parents=True)
    (parent.parent / "manifest.json").write_text(json.dumps({"schema": 1, "platforms": {KEY: entry}}))
    globals_ = LAUNCH["provision"].__globals__
    with patch.dict(globals_, ROOT=root, engine_file=lambda home: home / "bin/lumi-engine.exe"):
        yield parent, globals_


class SparkBundleTest(unittest.TestCase):
    def test_torch_download_falls_back_when_origin_does_not_serve_ranges(self):
        runtime = runpy.run_path(str(ROOT / 'spark_runtime.py'))
        content = b'wheel'
        item = dict(name='torch', filename='torch.whl', sha256=hashlib.sha256(content).hexdigest(),
                    url='https://pypi.nvidia.com/torch.whl')
        with tempfile.TemporaryDirectory() as temp:
            def download(command, **kwargs):
                Path(command[command.index('--output') + 1]).write_bytes(content)
            with patch.dict(runtime['_downloads'], ranged_file=lambda *args: False), patch('subprocess.run', side_effect=download) as curl:
                self.assertEqual(runtime['fetch'](Path(temp), item).read_bytes(), content)
                curl.assert_called_once()

    def test_sdk_download_stages_outside_the_long_sha512_directory(self):
        runtime = runpy.run_path(str(ROOT / 'spark_runtime.py'))
        contents = b'verified SDK'
        name = 'microsoft.windows.sdk.cpp.arm64.10.0.26100.9457.nupkg'
        item = dict(filename=name, algorithm='sha512', digest=hashlib.sha512(contents).hexdigest(),
                    url='https://api.nuget.org/' + name)
        with tempfile.TemporaryDirectory() as temp:
            cache = Path(temp)
            def download(command, **kwargs):
                output = Path(command[command.index('--output') + 1])
                self.assertEqual(output.parent.parent, cache)
                output.write_bytes(contents)
            with patch('subprocess.run', side_effect=download) as curl:
                self.assertEqual(runtime['fetch'](cache, item).read_bytes(), contents)
                self.assertEqual(runtime['fetch'](cache, item).read_bytes(), contents)
                curl.assert_called_once()

    def test_double_click_avoids_another_workspace_and_reuses_its_own(self):
        busy = {8770, 8011}
        def our_workspace(port, profile, identity):
            return (port, profile, identity) == (8782, "espa", "instance-8022")
        with patch.dict(LAUNCH["spark_ports"].__globals__, available_port=lambda p: p not in busy,
                        get_health=our_workspace):
            self.assertEqual(LAUNCH["spark_ports"](lambda p: f"instance-{p}"), (8781, 8021))
            busy.update((8782, 8022))
            self.assertEqual(LAUNCH["spark_ports"](lambda p: f"instance-{p}"), (8782, 8022))

    def test_standalone_uses_the_verified_local_engine(self):
        engine = tar_bytes("bin/lumi-engine.exe", b"test engine")
        digest = hashlib.sha256(engine).hexdigest()
        entry = dict(format="embedded-spark-engine", sha256=digest, parts=[])
        with tempfile.TemporaryDirectory() as temp, workspace(Path(temp), entry) as (parent, g):
            with patch.dict(g, download=lambda *_: self.fail("Unexpected network access")):
                (parent / "engine.tar.gz").write_bytes(engine + b"damage")
                with self.assertRaisesRegex(ValueError, "checksum mismatch"):
                    LAUNCH["provision"](KEY)
                self.assertFalse((parent / digest).exists())
                (parent / "engine.tar.gz").write_bytes(engine)
                self.assertEqual((LAUNCH["provision"](KEY) / "bin/lumi-engine.exe").read_bytes(), b"test engine")

    def test_checkout_extracts_the_same_engine_from_the_release(self):
        engine = tar_bytes("bin/lumi-engine.exe", b"test engine")
        package = tar_bytes("OpenESPA/engine/windows-arm64-cuda/engine.tar.gz", engine)
        entry = dict(format="openespa-spark-bundle", sha256=hashlib.sha256(package).hexdigest(),
                     engine_sha256=hashlib.sha256(engine).hexdigest())
        with tempfile.TemporaryDirectory() as temp, workspace(Path(temp), entry) as (_, g):
            with patch.dict(g, download=lambda _, target: target.write_bytes(package)):
                installed = LAUNCH["provision"](KEY)
            self.assertEqual(installed.name, entry["engine_sha256"])
            self.assertEqual((installed / "bin/lumi-engine.exe").read_bytes(), b"test engine")


if __name__ == "__main__":
    unittest.main()
