#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Run the ESPA 2 Mac services in the foreground, without launchd or installed apps."""
import argparse
from contextlib import contextmanager, nullcontext
import fcntl
import hashlib
import http.client
import json
import os
from pathlib import Path
import plistlib
import pwd
import re
import secrets
import shutil
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import time
import uuid

APPLE = Path(__file__).resolve().parents[1] / "apps/espa-apple"
ROOT = Path(pwd.getpwuid(os.getuid()).pw_dir) / "Library/Application Support/ESPA2-Dev"
MANAGER, HOST, ENGINE = 39767, 39771, 39790
ADDRESS = "127.0.0.1"
PREFIX = "/__dapa/native/v1/"
CATALOG = PREFIX + "local-catalog"
INVENTORY = "/v1/lumi/catalog"


PROGRAM = "Chromium.app/Contents/MacOS/Chromium"
ENTRY = "playwright-core/index.mjs"


def inventory(folder):
    result = {}
    for component in ("Chromium.app", "playwright-core"):
        base = folder / component
        if not base.is_dir() or base.resolve() != base:
            raise ValueError("Missing private browser component")
        for item in sorted(base.rglob("*")):
            key = str(item.relative_to(folder))
            if item.is_symlink():
                target = os.readlink(item)
                if os.path.isabs(target) or not item.resolve(strict=True).is_relative_to(base):
                    raise ValueError("External link in browser runtime")
                result[key] = target
            elif item.is_file():
                if item.stat().st_nlink != 1:
                    raise ValueError("Shared browser file")
                with item.open("rb") as data:
                    result[key] = hashlib.file_digest(data, "sha256").hexdigest()
            elif not item.is_dir():
                raise ValueError("Unexpected browser file")
    return result


def browser_environment(root):
    folder = root / "BrowserRuntime"
    if not folder.exists():
        return {}
    manifest = folder / "components.json"
    if (folder.resolve() != folder or manifest.resolve() != manifest or
            not os.access(folder / PROGRAM, os.X_OK) or not (folder / ENTRY).is_file() or
            inventory(folder) != json.loads(manifest.read_text())):
        raise ValueError("Browser runtime failed verification")
    return {"DAPA_NATIVE_CHROMIUM_EXECUTABLE": str(folder / PROGRAM),
            "DAPA_NATIVE_PLAYWRIGHT_ENTRY": str(folder / ENTRY)}


def private(path, directory):
    info = path.lstat()
    if (info.st_uid != os.getuid() or info.st_mode & 0o077 or path.resolve(strict=True) != path
            or not (stat.S_ISDIR(info.st_mode) if directory else stat.S_ISREG(info.st_mode) and info.st_nlink == 1)):
        raise ValueError(f"Unsafe private path: {path}")


def seed(path, content):
    try:
        with path.open("x") as out:
            out.write(content)
    except FileExistsError:
        pass
    private(path, False)


def check_ports(ports):
    for port in ports:
        with socket.socket() as probe:
            probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            probe.bind((ADDRESS, port))
            probe.listen()


@contextmanager
def profile(root):
    old_mask = os.umask(0o077)
    try:
        if root.name != "ESPA2-Dev" or root.resolve() != root:
            raise ValueError("Unexpected ESPA2 data root")
        root.mkdir(exist_ok=True)
        private(root, True)
        lock = root / "runtime.lock"
        seed(lock, "")
        with lock.open("rb") as handle:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            for name in ("home", "home/models", "home/tmp", "home/Projects", "NativeHost", "local-model-manager", "Host", "Host/engine", "EngineMemory"):
                path = root / name
                path.mkdir(exist_ok=True)
                private(path, True)
            for folder, tag in (("NativeHost", "host"), ("local-model-manager", "manager")):
                token = root / folder / "token"
                seed(token, "espa2_" + tag + "_" + secrets.token_hex(32))
                if not re.fullmatch("espa2_" + tag + "_[0-9a-f]{64}", token.read_text()):
                    raise ValueError(f"Unexpected {tag} identity")
            seed(root / "NativeHost/roster.json", json.dumps({"workspaceId": str(uuid.uuid4()), "bots": []}))
            # Refuse aliases before a database or log can be opened for writing.
            for name in ("NativeHost", "Host", "local-model-manager", "EngineMemory", "home"):
                for file in (root / name).rglob("*"):
                    info = file.lstat()
                    if file.is_symlink() or (stat.S_ISREG(info.st_mode) and info.st_nlink != 1):
                        raise ValueError(f"External alias in state: {file}")
            home = root / "home"
            yield {
                "HOME": str(home), "TMPDIR": str(home / "tmp"), "CFFIXED_USER_HOME": str(home),
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8",
                "XDG_CONFIG_HOME": str(home / ".config"), "XDG_CACHE_HOME": str(home / ".cache"),
                "XDG_STATE_HOME": str(home / ".state"), "XDG_DATA_HOME": str(home / ".data"),
                "ESPA2_PROFILE": "mac-dev", "ESPA_DISABLE_WEIXIN": "1",
            }
    finally:
        os.umask(old_mask)


def request(port, route, token, expected=200, method="GET"):
    conn = http.client.HTTPConnection(ADDRESS, port, timeout=6)
    try:
        conn.request(method, route, headers={"Authorization": "Bearer " + token})
        response = conn.getresponse()
        if response.status != expected:
            raise RuntimeError(f"{port} {route} returned {response.status}, expected {expected}")
        return json.loads(response.read())
    finally:
        conn.close()


def ready(child, port, route, token, timeout):
    deadline = time.monotonic() + timeout
    while child.poll() is None and time.monotonic() < deadline:
        try:
            return request(port, route, token)
        except ConnectionRefusedError:
            time.sleep(0.1)
    raise RuntimeError(f"Service on {port} failed to start")


@contextmanager
def child(args, env, *, pass_fds=()):
    proc = subprocess.Popen(args, cwd=env["HOME"], env=env, start_new_session=True, pass_fds=pass_fds)
    try:
        yield proc
    finally:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=8)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
        # The engine and MCP children inherit this dedicated process group.
        try:
            os.killpg(proc.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass


def node_runtime(env):
    # Only try the standalone CLI from the app bundle, never an installed ESPA runtime.
    for candidate in (shutil.which("node"), "/Applications/ChatGPT.app/Contents/Resources/node"):
        if not candidate or not os.access(candidate, os.X_OK):
            continue
        probe = subprocess.run([candidate, "--version"], env=env, cwd=env["HOME"],
                               capture_output=True, text=True, timeout=5)
        version = re.fullmatch(r"v([0-9]+)\.[0-9]+\.[0-9]+", probe.stdout.strip())
        if probe.returncode == 0 and version and int(version[1]) >= 24:
            return candidate
    raise RuntimeError("Node.js 24 or newer is required")


def check_mac(bundle, catalog):
    info = bundle / "Contents/Info.plist"
    if info.resolve(strict=True) != info:
        raise ValueError("Expected the private ESPA2-Dev app bundle")
    metadata = plistlib.loads(info.read_bytes())
    if (metadata.get("CFBundleIdentifier") != "app.espa2.dev" or metadata.get("CFBundleURLTypes")
            or metadata.get("CFBundleExecutable") != "mobileLLM"):
        raise ValueError("Refusing to open an app with a different registration")
    models = catalog.get("models")
    if catalog.get("modelCatalogError") or not isinstance(models, list):
        raise ValueError("Cannot verify the local model catalog")
    if not models and (catalog.get("agentReady") is True and (catalog.get("modelDownloads") is True or
                       catalog.get("modelPackageAPI") == 1 and catalog.get("modelSetupRequired") is True)
                       or catalog.get("agentReady") is False and catalog.get("modelSetupRequired") is True):
        return
    if catalog.get("agentReady") is not True or not any(
        model.get("location") == "local" and model.get("engine") == "LUMI"
        and model.get("device") == "mac" and model.get("id", "").startswith("lumi-managed:")
        for model in models if isinstance(model, dict)
    ):
        raise ValueError("No prepared local Mac model. Check the isolated manager and source registry.")


class ClientStartupError(RuntimeError):
    pass


def wait_for_client(opener, services, token, workspace, launch, timeout=120):
    # LaunchServices can return success even when macOS rejected the sandbox before main().
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if any(service.poll() is not None for service in services):
            raise RuntimeError("A service stopped during client startup")
        try:
            receipt = request(HOST, PREFIX + "client-ready", token)
        except (ConnectionError, TimeoutError, http.client.IncompleteRead):
            receipt = {}
        if receipt.get("ready") is True:
            if receipt.get("workspaceId") != workspace or receipt.get("launchId") != launch:
                raise ClientStartupError("Unexpected client launch or workspace")
            return
        if opener.poll() is not None:
            raise ClientStartupError("Client exited before connecting. Check macOS container access for ESPA 2.")
        time.sleep(0.25)
    raise ClientStartupError("Client did not connect within the startup deadline")


def run(root, *, checking=False, agent=False, gui=False, package_factory=None):
    check_ports((MANAGER, HOST, ENGINE))
    with profile(root) as env:
        node = node_runtime(env)
        manager = APPLE / "server/local-model-manager/manager.py"
        binary = root / "Host/engine/espa-agent"
        runtime = APPLE.parents[1]
        packaged = runtime.parts[-3:] == ("Contents", "Resources", "Runtime")
        has_catalog = (APPLE / "macos/lumi/packages/model-catalog-v1.json").is_file()
        managed = has_catalog and (gui or agent) and (packaged or package_factory is not None)
        if not managed and os.path.lexists(root / "ModelPackages/active.json"):
            raise ValueError("An active LUMI installation requires a compatible manager")
        setup = (not managed and not os.path.lexists(manager)) or (gui and not os.path.lexists(binary))
        if setup:
            if agent and not gui:
                raise ValueError("Full agent startup requires a provisioned model service")
            agent = False
            env["ESPA2_MODEL_SETUP"] = "1"
        if agent:
            private(binary, False)
            if not os.access(binary, os.X_OK):
                raise ValueError("Private agent binary is not executable")
            env["ESPA2_AGENT"] = "1"
            env.update(browser_environment(root))
        auth = (root / "NativeHost/token").read_text()
        model = (root / "local-model-manager/token").read_text()
        server = APPLE / "server/espa/server.mjs"
        if managed:
            if package_factory is None:
                # ./espa2 uses isolated Python (-I), which omits the script directory.
                sys.path.insert(0, str(Path(__file__).resolve().parent))
                from model_packages import Packages, assets
                verifier = assets.code_verifier(runtime.parents[2])
                service = Packages(root, APPLE, node, env, MANAGER, verifier)
            else:
                service = package_factory(root, APPLE, node, env, MANAGER)
        else:
            service = nullcontext() if setup else child([sys.executable, "-EBs", str(manager)], env)
        with service as owner:
            models = None if managed else owner
            if models:
                ready(models, MANAGER, INVENTORY, model, 15)
            launch = str(uuid.uuid4())
            host_env = {**env, "ESPA2_NATIVE_LAUNCH_ID": launch} if gui else env.copy()
            fds = ()
            if managed:
                fds = (owner.peer.fileno(),)
                host_env["ESPA2_PACKAGE_FD"] = str(fds[0])
            with child([node, str(server)], host_env, pass_fds=fds) as host:
                if managed:
                    owner.peer.close()
                catalog = ready(host, HOST, CATALOG, auth, 75 if agent else 15)
                workspace = json.loads((root / "NativeHost/roster.json").read_text())
                if (catalog.get("modelCatalogError") or (managed and catalog.get("modelPackageAPI") != 1)
                        or (not managed and (catalog.get("modelSetupRequired") is True) != setup)):
                    raise RuntimeError("Host could not authenticate the model catalog")
                if catalog.get("workspaceId") != workspace["workspaceId"] or catalog.get("agentReady") != agent:
                    raise RuntimeError("Unexpected host identity or mode")
                request(HOST, CATALOG, model, 401)
                if models or managed and owner.service.proc:
                    request(MANAGER, INVENTORY, auth, 401)
                if gui and catalog.get("nativeLaunchId") != launch:
                    raise ClientStartupError("Host did not confirm this launch")
                if not agent:
                    request(HOST, PREFIX + "local-chat", auth, 503, "POST")
                if checking:
                    print("ESPA2 isolated catalog, identity, token rejection and agent-off checks passed.")
                    return
                print(f"ESPA2 Mac host {HOST}, manager {MANAGER if models or managed else 'absent'}, agent {'on' if agent else 'off'}. Ctrl-C to stop.", flush=True)
                window = nullcontext()
                if gui:
                    runtime = APPLE.parents[1]
                    if runtime.parts[-3:] == ("Contents", "Resources", "Runtime"):
                        bundle = runtime.parents[1] / "Helpers/ESPA2-Dev.app"
                    else:
                        bundle = APPLE / "dist/ESPA2-Dev.app"
                    check_mac(bundle, catalog)
                    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict",
                                    "--test-requirement", '=anchor apple generic and identifier "app.espa2.dev"',
                                    str(bundle)], check=True)
                    # LaunchServices must use the app's sandbox, not the server's private HOME.
                    window = child(["/usr/bin/open", "-W", str(bundle)],
                                   {"HOME": str(Path.home()), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"})
                with window as opener:
                    services = (models, host) if models else (host,)
                    if opener:
                        wait_for_client(opener, services, auth, workspace["workspaceId"], launch)
                        print("ESPA2 native client connected.", flush=True)
                    while all(service.poll() is None for service in services):
                        if opener and opener.poll() is not None:
                            if opener.returncode:
                                raise RuntimeError("Cannot open ESPA2-Dev")
                            return
                        time.sleep(0.4)
                    raise RuntimeError("A service stopped unexpectedly")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("check", "init", "start", "mac"))
    parser.add_argument("--agent", action="store_true", help="Use a separate private engine, with start only")
    args = parser.parse_args()
    if args.action != "start" and args.agent:
        parser.error("--agent is available only with start")
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    try:
        if args.action == "check":
            with tempfile.TemporaryDirectory(prefix="espa2-check-") as temp:
                run(Path(temp).resolve() / "ESPA2-Dev", checking=True)
        else:
            run(ROOT, checking=args.action == "init", agent=args.agent or args.action == "mac", gui=args.action == "mac")
    except KeyboardInterrupt:
        return
    except ClientStartupError as exc:
        print(f"ESPA2: {exc}", file=sys.stderr)
        raise SystemExit(78) from None
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as exc:
        raise SystemExit(f"ESPA2: {exc}") from None


if __name__ == "__main__":
    main()
