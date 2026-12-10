"""Package a public ESPA commit and its pinned binary engine for Windows ARM64."""
import argparse
import gzip
import hashlib
import io
import json
from pathlib import Path
import subprocess
import tarfile
import tempfile


def build(repository, revision, engine, output):
    paths = [
        "apps/espa", "espa.cmd", "launch.py", "scripts/spark-start.ps1",
        "spark_runtime.py", "engine_dependencies.py", "engine/manifest.json",
        "LICENSE", "NOTICE", "SOURCE_REVISION", "apps/espa-apple/LICENSE",
        "apps/espa-apple/server/espa/LICENSE-OpenCode.txt",
    ]
    shared_modules = ("chromium-browser", "html-markdown", "mail", "site-readers", "smtp", "web-tools")
    paths.extend(f"apps/espa-apple/server/espa/{name}.mjs" for name in shared_modules)
    # Archive the tree to omit Git's commit-ID header, including the commit that pins this bundle's digest.
    tree = subprocess.check_output(["git", "-C", repository, "rev-parse", "--verify", revision + "^{tree}"], text=True).strip()
    checkout = subprocess.check_output(
        ["git", "-C", repository, "archive", "--format=tar", tree, "--", *paths]
    )
    output.parent.mkdir(parents=True, exist_ok=True)
    with tarfile.open(fileobj=io.BytesIO(checkout)) as sources, engine.open("rb") as binary:
        pin = json.load(sources.extractfile("engine/manifest.json"))["platforms"]["windows-arm64-cuda"]
        digest = hashlib.file_digest(binary, "sha256").hexdigest()
        if digest != pin.get("engine_sha256", pin["sha256"]):
            raise ValueError("The engine does not match this revision's Windows ARM64 manifest")
        binary.seek(0)
        with tempfile.TemporaryDirectory(dir=output.parent) as temporary:
            candidate = Path(temporary) / output.name
            with candidate.open("wb") as raw, gzip.GzipFile(fileobj=raw, mode="wb", filename="", mtime=0) as gz, tarfile.open(fileobj=gz, mode="w|") as bundle:
                for member in sources:
                    if member.isdir() or member.name == "engine/manifest.json" or member.name.endswith(".test.mjs") or "/fixtures/" in member.name:
                        continue
                    if not member.isfile():
                        raise ValueError("Unexpected frontend archive entry: " + member.name)
                    bundle.addfile(member.replace(name="OpenESPA/" + member.name, mtime=0), sources.extractfile(member))
                embedded = {"schema": 1, "platforms": {"windows-arm64-cuda": {
                    "format": "embedded-spark-engine", "sha256": digest, "parts": [],
                }}}
                instructions = (
                    "ESPA for NVIDIA RTX Spark (Windows 11 ARM64)\r\n\r\n"
                    "Extract this entire folder to a writable local drive. Double-click espa.cmd.\r\n"
                    "Keep the console open. The first launch verifies the included LUMI engine, installs\r\n"
                    "dependencies from their publishers and opens ESPA in your browser.\r\n"
                    "Use the same command to start it again. Select your model in the workspace.\r\n\r\n"
                    "Requirements: a CUDA 13.4-compatible NVIDIA driver and internet for initial setup.\r\n"
                )
                for name, data in (("engine/manifest.json", json.dumps(embedded).encode()), ("START HERE.txt", instructions.encode())):
                    entry = tarfile.TarInfo("OpenESPA/" + name)
                    entry.size = len(data)
                    bundle.addfile(entry, io.BytesIO(data))
                entry = tarfile.TarInfo("OpenESPA/engine/windows-arm64-cuda/engine.tar.gz")
                entry.size = engine.stat().st_size
                bundle.addfile(entry, binary)
            candidate.replace(output)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repository", type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument("--revision", default="HEAD")
    parser.add_argument("--engine", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    build(args.repository, args.revision, args.engine, args.output)
