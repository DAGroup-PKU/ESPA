"""Start the local ESPA workspace using its pinned LUMI runtime."""
import argparse
import hashlib
import json
import os
from contextlib import contextmanager
from pathlib import Path
import platform
import re
import shutil
import signal
import socket
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.error
import urllib.request
import webbrowser

ROOT = Path(__file__).resolve().parent
PLATFORMS = {("Windows", "amd64"): "windows-x64-cuda", ("Linux", "x86_64"): "linux-x64-cuda",
             ("Windows", "arm64"): "windows-arm64-cuda", ("Darwin", "arm64"): "macos-arm64-metal"}
LOOPBACK = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def platform_key():
    key = (platform.system(), platform.machine().lower())
    if key not in PLATFORMS:
        raise ValueError(f"No supported LUMI runtime for {key}")
    return PLATFORMS[key]


def get_health(port, profile, launch_id=None):
    try:
        with LOOPBACK.open(f"http://127.0.0.1:{port}/api/monitor/health", timeout=1) as r:
            result = json.loads(r.read(32768))
        return result.get("status") == "ok" and result.get("role") == "lumi-monitor" and result.get("pa_profile") == profile and (launch_id is None or result.get("launch_id") == launch_id)
    except (ValueError, OSError):
        return False


def engine_file(home):
    return home / "bin" / ("lumi-engine.exe" if os.name == "nt" else "lumi-engine")


def manifest_platforms():
    manifest = json.loads((ROOT / "engine/manifest.json").read_text(encoding="utf-8"))
    if manifest.get("schema") != 1:
        raise ValueError("Unsupported LUMI release manifest")
    return manifest["platforms"]


def checked_manifest(key):
    entry = manifest_platforms().get(key)
    if not entry:
        raise ValueError(f"No published engine for {key} in this checkout. Check the OpenESPA release for this platform.")
    if not re.fullmatch("[0-9a-f]{64}", entry["sha256"]):
        raise ValueError("Invalid engine digest")
    return entry


def long_path(path):
    absolute = str(path.resolve())
    if os.name == "nt" and not absolute.startswith("\\\\?\\"):
        return Path("\\\\?\\UNC\\" + absolute[2:] if absolute.startswith("\\\\") else "\\\\?\\" + absolute)
    return Path(absolute)


def extract(archive, target, prefix="", shell_payload=False, expected_sha256=None):
    # Release bundles contain regular files and directories only, including on macOS.
    with archive.open("rb") as source:
        if expected_sha256 is not None:
            if hashlib.file_digest(source, "sha256").hexdigest() != expected_sha256:
                raise ValueError("Bundled engine checksum mismatch. Extract a fresh copy of the RTX Spark package.")
            source.seek(0)
        if shell_payload:
            for _ in range(128):
                if source.readline(1024) == b"__OPENESPA_PAYLOAD__\n":
                    break
            else:
                raise ValueError("Missing OpenESPA installer payload")
        with tarfile.open(fileobj=source, mode="r|gz") as tar:
            extract_members(tar, target, prefix)


def extract_members(tar, target, prefix):
    for item in tar:
        if not (item.isfile() or item.isdir()) or "\\" in item.name or ":" in item.name:
            raise ValueError(f"Unexpected engine member: {item.name}")
        if prefix:
            if not item.name.startswith(prefix) or item.name == prefix:
                continue
            item = item.replace(name=item.name[len(prefix):])
        tar.extract(item, target, filter="data")


def git_release_asset(tag, asset):
    credentials = subprocess.run(
        ["git", "-C", str(ROOT), "-c", "credential.interactive=false", "credential", "fill"],
        input="protocol=https\nhost=github.com\npath=DAGroup-PKU/ESPA.git\n\n",
        capture_output=True, text=True, timeout=30,
        env={**os.environ, "GIT_TERMINAL_PROMPT": "0", "GCM_INTERACTIVE": "never"},
    )
    password = next((line.partition("=")[2] for line in credentials.stdout.splitlines()
                     if line.startswith("password=")), None)
    if credentials.returncode or not password:
        raise ValueError("Sign in to GitHub with Git or gh to download this restricted release.")
    def request(endpoint, accept):
        url = "https://api.github.com/repos/DAGroup-PKU/ESPA/releases/" + endpoint
        req = urllib.request.Request(url, headers={"Accept": accept, "User-Agent": "ESPA-launcher"})
        req.add_unredirected_header("Authorization", "Bearer " + password)
        return urllib.request.urlopen(req, timeout=90)
    with request("tags/" + tag, "application/vnd.github+json") as metadata:
        entries = json.load(metadata)["assets"]
    entry = next((item for item in entries if item["name"] == asset), None)
    if entry is None:
        raise ValueError("The pinned engine asset is missing from the release.")
    return request("assets/" + str(int(entry["id"])), "application/octet-stream")


@contextmanager
def release_stream(url):
    try:
        response = urllib.request.urlopen(url, timeout=90)
    except urllib.error.HTTPError as error:
        error.close()
        if error.code not in {401, 403, 404}:
            raise
        tag, asset = url.rsplit("/", 2)[-2:]
        if not all(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", value) for value in (tag, asset)):
            raise ValueError("Invalid private release asset name")
        if not shutil.which("gh"):
            if not shutil.which("git"):
                raise ValueError("Sign in with Git or gh to download this restricted release.") from error
            with git_release_asset(tag, asset) as stream:
                yield stream
            return
        with subprocess.Popen(["gh", "release", "download", tag, "--repo", "DAGroup-PKU/ESPA",
                               "--pattern", asset, "--output", "-"], stdout=subprocess.PIPE) as proc:
            with proc.stdout as stream:
                yield stream
            if proc.wait() != 0:
                raise ValueError("Private release download failed. Check access with gh auth status.")
    else:
        with response:
            yield response


def download(entry, archive):
    digest = hashlib.sha256()
    with archive.open("wb") as out:
        for part in entry["parts"]:
            url = part["url"]
            if not url.startswith("https://github.com/DAGroup-PKU/ESPA/releases/download/"):
                raise ValueError("Engine asset has an unexpected origin")
            part_hash = hashlib.sha256()
            with release_stream(url) as stream:
                while chunk := stream.read(1024 * 1024):
                    part_hash.update(chunk)
                    digest.update(chunk)
                    out.write(chunk)
            if part_hash.hexdigest() != part["sha256"]:
                raise ValueError("Engine download checksum mismatch")
    if digest.hexdigest() != entry["sha256"]:
        raise ValueError("Incomplete or damaged engine archive")


def mac_app():
    key = "macos-arm64-metal"
    entry = checked_manifest(key)
    if entry.get("format") == "openespa-mac":
        import runpy
        return runpy.run_path(str(ROOT / "engines/mac/mac_runtime.py"))["install"](entry, download)
    installer = entry.get("format") == "installer-dmg"
    if not installer and entry.get("format") != "dmg":
        raise ValueError("Expected a pinned native macOS disk image")
    parent = ROOT / "engine" / key
    parent.mkdir(parents=True, exist_ok=True)
    destination = parent / entry["sha256"] / "OpenESPA.app"
    installed = Path(os.environ.get("ESPA_APPLICATIONS_DIR", "/Applications")) / "ESPA.app"
    receipt = destination.parent / "installer-complete"
    if installer and receipt.is_file() and installed.is_dir():
        return installed
    if not installer and destination.is_dir():
        return destination
    with tempfile.TemporaryDirectory(dir=parent) as tmp:
        work = Path(tmp)
        disk = work / "OpenESPA.dmg"
        download(entry, disk)
        mount = work / "volume"
        mount.mkdir()
        subprocess.run(["hdiutil", "attach", "-readonly", "-nobrowse", "-mountpoint", mount, disk], check=True)
        stage = work / "install"
        try:
            if installer:
                subprocess.run(["codesign", "--verify", "--deep", "--strict", mount / ".payload/ESPA.app"], check=True)
                subprocess.run(["/bin/bash", mount / "安装 ESPA.command"], check=True)
                subprocess.run(["codesign", "--verify", "--deep", "--strict", installed], check=True)
                receipt.parent.mkdir(exist_ok=True)
                receipt.touch()
                return installed
            app = mount / "OpenESPA.app"
            subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
            stage.mkdir()
            subprocess.run(["ditto", app, stage / app.name], check=True)
        finally:
            subprocess.run(["hdiutil", "detach", mount], check=True)
        try:
            stage.rename(destination.parent)
        except OSError:
            if not destination.is_dir():
                raise
    return destination


def extract_spark_bundle(archive, staging, payload, expected_sha256):
    inner = staging / "native-engine.tar.gz"
    with tarfile.open(archive, mode="r|gz") as bundle:
        for item in bundle:
            if item.name == "OpenESPA/engine/windows-arm64-cuda/engine.tar.gz" and item.isfile():
                with bundle.extractfile(item) as src, inner.open("wb") as dst:
                    shutil.copyfileobj(src, dst)
                break
        else:
            raise ValueError("The RTX Spark package is missing its native engine.")
    extract(inner, payload, expected_sha256=expected_sha256)


def provision(key):
    parent = ROOT / "engine" / key
    if not manifest_platforms().get(key) and engine_file(parent).is_file():
        return parent
    entry = checked_manifest(key)
    parent = long_path(parent)
    parent.mkdir(parents=True, exist_ok=True)
    engine_digest = entry.get("engine_sha256", entry["sha256"])
    if not re.fullmatch("[0-9a-f]{64}", engine_digest):
        raise ValueError("Invalid engine digest")
    home = parent / engine_digest
    if engine_file(home).is_file():
        return home
    with tempfile.TemporaryDirectory(dir=parent) as temp:
        staging = Path(temp)
        kind = entry.get("format")
        payload = staging / "payload"
        if kind == "embedded-spark-engine" and key == "windows-arm64-cuda":
            extract(parent / "engine.tar.gz", payload, expected_sha256=engine_digest)
        elif kind == "openespa-spark-bundle" and key == "windows-arm64-cuda":
            archive = staging / "spark-package.tar.gz"
            download(entry, archive)
            extract_spark_bundle(archive, staging, payload, engine_digest)
        elif kind == "openespa-inno" and os.name == "nt":
            # Inno accepts normal Win32 paths; the checkout itself can use extended-length paths.
            with tempfile.TemporaryDirectory(prefix="espa-") as setup_dir:
                install = Path(setup_dir) / "install"
                archive = Path(setup_dir) / "setup.exe"
                download(entry, archive)
                subprocess.run([str(archive), "/ESPA_MODE=extract", "/CURRENTUSER", "/VERYSILENT",
                                "/SUPPRESSMSGBOXES", "/NORESTART", "/NOICONS", "/DIR="+str(install)], check=True)
                shutil.move(long_path(install / "engine" / key), payload)
        else:
            archive = staging / "engine.tar.gz"
            download(entry, archive)
            prefix = f"OpenESPA/engine/{key}/" if kind in {"openespa-portable", "openespa-run"} else ""
            extract(archive, payload, prefix, shell_payload=kind == "openespa-run")
        if not engine_file(payload).is_file():
            raise ValueError("Engine entry point is missing")
        try:
            payload.rename(home)
        except OSError:
            if not engine_file(home).is_file():
                raise
    return home


def await_service(child, port, profile):
    for _ in range(240):
        if child.poll() is not None:
            raise RuntimeError(f"{profile} exited with status {child.returncode}")
        if get_health(port, profile):
            return
        time.sleep(0.5)
    raise RuntimeError(f"{profile} startup timed out on port {port}")


def available_port(port):
    with socket.socket() as probe:
        try:
            probe.bind(("127.0.0.1", port))
        except OSError:
            return False
    return True


def spark_ports(launch_id):
    # Reuse this installation even if another application has since released a lower port.
    pairs = [(8770, 8011), *zip(range(8781, 8791), range(8021, 8031))]
    free = None
    for web, companion in pairs:
        if not available_port(web):
            if get_health(web, "espa", launch_id(companion)):
                return web, companion
        elif free is None and available_port(companion):
            free = (web, companion)
    if free is None:
        raise ValueError("No free default ESPA ports. Specify --port and --companion-port.")
    return free


def run(args):
    if sys.platform == "darwin":
        if args.existing_companion:
            raise ValueError("Select a managed endpoint in the native macOS app")
        return subprocess.call(["open", "-W", mac_app()])
    default_port = args.port is None
    default_companion = args.companion_port is None
    if default_companion:
        args.companion_port = 8011
    args.port = 8770 if default_port else args.port
    if not 0 < args.port < 65536 or not 0 < args.companion_port < 65536 or args.port == args.companion_port:
        raise ValueError("Choose distinct valid local ports")
    env = os.environ.copy()
    env.pop("LUMI_API_PORT", None)
    if not env.get("LUMI_ESPA_DATA"):
        data = Path(env.get("LOCALAPPDATA") or env.get("XDG_DATA_HOME") or Path.home() / ".local/share")
        env["LUMI_ESPA_DATA"] = str(data / "OpenESPA/workspace")
    revision = (ROOT / "SOURCE_REVISION").read_text().strip()
    key = platform_key()
    pinned = manifest_platforms().get(key)
    attach = args.existing_companion
    mode = "existing" if attach else ((pinned or {}).get("sha256") or "bundled")
    def launch_id(companion):
        identity = f"{ROOT}|{revision}|{env['LUMI_ESPA_DATA']}|{companion}|{mode}"
        return "openespa-" + hashlib.sha256(identity.encode()).hexdigest()

    spark_defaults = key == "windows-arm64-cuda" and default_port and default_companion and not attach
    if spark_defaults:
        args.port, args.companion_port = spark_ports(launch_id)
    env.update(LUMI_PA_LAUNCH_ID=launch_id(args.companion_port), LUMI_ESPA_PORT=str(args.port),
               LUMI_ESPA_COMPANION_PORT=str(args.companion_port))
    if default_port and not spark_defaults and get_health(args.port, "espa") and not get_health(args.port, "espa", env["LUMI_PA_LAUNCH_ID"]):
        args.port = 8781
        env["LUMI_ESPA_PORT"] = str(args.port)
    if get_health(args.port, "espa", env["LUMI_PA_LAUNCH_ID"]):
        url = f"http://127.0.0.1:{args.port}"
        print(url, flush=True)
        if not args.no_browser:
            webbrowser.open(url)
        return 0
    if get_health(args.port, "espa"):
        raise ValueError(f"An ESPA workspace already uses port {args.port}")
    children = []
    try:
        if attach:
            print(f"OpenESPA is using the existing Companion on 127.0.0.1:{args.companion_port}.", flush=True)
            if not get_health(args.companion_port, "companion"):
                raise ValueError("The requested local Companion is unavailable")
            bundled = ROOT / "runtime/bin" / ("node.exe" if os.name == "nt" else "node")
            node = env.get("LUMI_ESPA_NODE") or (bundled if bundled.is_file() else shutil.which("node"))
            playwright = ROOT / "runtime/playwright/index.mjs"
            if playwright.is_file():
                env.setdefault("DAPA_NATIVE_PLAYWRIGHT_ENTRY", str(playwright))
        else:
            home = provision(key)
            if key == "windows-arm64-cuda":
                import runpy
                spark_env, spark_node = runpy.run_path(str(ROOT / "spark_runtime.py"))["restore"](home, filesystem_path=long_path)
                spark_env.update({k: env[k] for k in ("LUMI_PA_LAUNCH_ID", "LUMI_ESPA_PORT", "LUMI_ESPA_COMPANION_PORT", "LUMI_ESPA_DATA")})
                env = spark_env
            if (home / "dependencies.json").is_file():
                import runpy
                runpy.run_path(str(ROOT / "engine_dependencies.py"))["restore"](long_path(home))
            if get_health(args.companion_port, "companion"):
                raise ValueError("Companion port is occupied. Use --existing-companion to attach explicitly.")
            children.append(subprocess.Popen([engine_file(home), "companion", "--port", str(args.companion_port)], cwd=home, env=env if key == "windows-arm64-cuda" else None))
            await_service(children[-1], args.companion_port, "companion")
            if key == "windows-arm64-cuda":
                node = spark_node
            else:
                node = home / "bin" / ("node.exe" if os.name == "nt" else "node")
                env["LUMI_PA_PYTHON"] = str(home / ("python/python.exe" if os.name == "nt" else "python/bin/python3"))
            entry = home / "playwright/index.mjs"
            if entry.is_file():
                env["DAPA_NATIVE_PLAYWRIGHT_ENTRY"] = str(entry)
        if not node or int(subprocess.check_output([node, "-p", "process.versions.node.split('.')[0]"], text=True)) < 24:
            raise ValueError("ESPA requires Node.js 24 or newer")
        env.setdefault("LUMI_PA_PYTHON", sys.executable)
        if os.name == "nt" and "DAPA_NATIVE_CHROMIUM_EXECUTABLE" not in env:
            for variable in ("ProgramFiles(x86)", "ProgramFiles", "LOCALAPPDATA"):
                edge = Path(os.environ.get(variable, ".")) / "Microsoft/Edge/Application/msedge.exe"
                if edge.is_file():
                    env["DAPA_NATIVE_CHROMIUM_EXECUTABLE"] = str(edge)
                    break
        children.append(subprocess.Popen([node, ROOT / "apps/espa/linux.mjs"], cwd=ROOT, env=env))
        await_service(children[-1], args.port, "espa")
        url = f"http://127.0.0.1:{args.port}"
        print(url, flush=True)
        if not args.no_browser:
            webbrowser.open(url)
        while all(p.poll() is None for p in children):
            time.sleep(0.4)
        return next(p.returncode for p in children if p.returncode is not None)
    finally:
        for child in reversed(children):
            if child.poll() is None:
                child.terminate()
                try:
                    child.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--require-bundled-engine", action="store_true", help="require the pinned release engine")
    mode.add_argument("--existing-companion", action="store_true", help="use an already running local model manager")
    parser.add_argument("--no-browser", action="store_true")
    parser.add_argument("--port", type=int)
    parser.add_argument("--companion-port", type=int)
    parser.add_argument("--espa", action="store_true", help=argparse.SUPPRESS)
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    try:
        sys.exit(run(parser.parse_args()))
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as exc:
        sys.exit(f"OpenESPA: {exc}")
