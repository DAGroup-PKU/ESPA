# SPDX-License-Identifier: MIT
"""Provision the native ESPA host and its independently pinned Apple Silicon engine."""
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import runpy
import shutil
import subprocess
import sys
import tarfile
import tempfile


ROOT = Path(__file__).resolve().parent
RELEASES = "https://github.com/DAGroup-PKU/ESPA/releases/download/"
SUPPORT = Path("Library/Application Support/DAPA")
COMPONENTS = runpy.run_path(str(ROOT / "mac_components.py"))


def validate(entry, *, mounted=False):
    engine = entry.get("engine", {})
    if not isinstance(engine, dict):
        raise ValueError("Missing macOS LUMI release lock")
    version = engine.get("version", "")
    if (entry.get("format") != "openespa-mac" or engine.get("format") != "lumi-mac-components"
            or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,63}", version)
            or not re.fullmatch("[0-9a-f]{64}", engine.get("component_sha256", ""))):
        raise ValueError("Invalid macOS LUMI release lock")
    assets = [(engine, "lumi-engine-macos-arm64.tar.gz")]
    if not mounted:
        assets.append((entry, f"OpenESPA-{version}-macos-arm64.dmg"))
    for asset, name in assets:
        digest = asset.get("sha256", "")
        if (not re.fullmatch("[0-9a-f]{64}", digest)
                or asset.get("parts") != [{"url": f"{RELEASES}{version}/{name}", "sha256": digest}]):
            raise ValueError(f"Invalid macOS release asset: {name}")
    return engine


def checksum(path):
    digest = hashlib.sha256()
    with path.open("rb") as source:
        while block := source.read(1 << 20):
            digest.update(block)
    return digest.hexdigest()


def fetch(asset, cache, download):
    url = asset["parts"][0]["url"]
    name = url.rsplit("/", 1)[1]
    target = cache / (asset["sha256"] + "-" + name)
    if not target.is_symlink() and target.is_file() and checksum(target) == asset["sha256"]:
        return target
    with tempfile.TemporaryDirectory(dir=cache) as tmp:
        partial = Path(tmp) / name
        offline = os.environ.get("ESPA_MAC_ASSET_DIR")
        if offline:
            shutil.copyfile(Path(offline) / name, partial)
        else:
            print(f"正在下载并校验 {name} …", flush=True)
            download(asset, partial)
        if checksum(partial) != asset["sha256"]:
            raise ValueError(f"Checksum mismatch for {name}")
        partial.replace(target)
    return target


@contextmanager
def mount(image, work):
    volume = work / "volume"
    volume.mkdir()
    subprocess.run(["/usr/bin/hdiutil", "attach", "-readonly", "-nobrowse", "-mountpoint",
                    volume, image], check=True)
    try:
        yield volume
    finally:
        subprocess.run(["/usr/bin/hdiutil", "detach", volume], check=True)


def signed(app):
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", app], check=True)


def current(home, app, engine):
    state = home / SUPPORT
    manager = state / "local-model-manager"
    try:
        if ((state / ".releases/pending.json").exists() or not app.is_dir() or app.is_symlink()
                or not (manager / "bin/manager.abi3.so").is_file()
                or (state / "ESPA-new/bin/VERSION").read_text().strip() != engine["version"]):
            return False
        if app.parent == Path("/Applications"):
            for name in ("app.dapa.local-model-manager", "org.dapa.espa-new"):
                job = f"gui/{os.getuid()}/{name}"
                if subprocess.run(["/bin/launchctl", "print", job], capture_output=True).returncode:
                    return False
        signed(app)
        COMPONENTS["verify_engine"](manager, engine["component_sha256"], installed=True)
        return True
    except (OSError, ValueError, subprocess.CalledProcessError):
        return False


def assemble(volume, stage, engine, archive):
    if json.loads((volume / ".bootstrap/engine.json").read_bytes()) != engine:
        raise ValueError("The macOS host requires a different LUMI engine")
    subprocess.run(["/usr/bin/ditto", volume / ".host", stage], check=True)
    payload = stage / ".payload"
    release = json.loads((payload / "release.json").read_bytes())
    pin = release["files"]["components/component.json"]["sha256"]
    if (pin != engine["component_sha256"] or release["version"] != engine["version"]
            or (payload / "VERSION").read_text().strip() != engine["version"]):
        raise ValueError("Incompatible ESPA and LUMI manifests")
    signed(payload / "ESPA.app")
    print("正在校验并安装 LUMI 运行组件…", flush=True)
    COMPONENTS["extract_engine"](archive, payload / "components", pin)


def install(entry, download, *, volume=None, isolated_home=None):
    if (sys.platform != "darwin" or platform.machine() != "arm64"
            or tuple(map(int, platform.mac_ver()[0].split(".")[:2])) < (26, 2)):
        raise ValueError("LUMI 需要 Apple 芯片和 macOS 26.2 或更高版本。")
    import fcntl
    engine = validate(entry, mounted=volume is not None)
    home = Path.home().resolve() if isolated_home is None else isolated_home.resolve()
    app = (Path("/Applications") if isolated_home is None else home / "Applications") / "ESPA.app"
    if engine["version"].startswith("preview-") and app.exists():
        import plistlib
        info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
        if info.get("ESPAPreview") is not True or os.path.lexists(app / "Contents/embedded.provisionprofile"):
            raise ValueError("预览版不会覆盖现有 ESPA，请使用未安装过 ESPA 的测试 Mac。")
    cache = home / "Library/Caches/OpenESPA/macos-arm64-metal"
    if isolated_home is not None:
        # The installer accepts only an empty test home on first use.
        cache = home.parent / (home.name + ".espa-cache")
    cache.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (cache / "download.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if current(home, app, engine):
            return app
        with tempfile.TemporaryDirectory(dir=cache) as tmp:
            work = Path(tmp)
            stage = work / "install"
            archive = fetch(engine, cache, download)
            if volume is None:
                image = fetch(entry, cache, download)
                with mount(image, work) as mounted:
                    assemble(mounted, stage, engine, archive)
            else:
                assemble(volume, stage, engine, archive)
            command = ["/bin/bash", stage / "安装 ESPA.command"]
            if isolated_home is not None:
                command.extend(["--isolated-home", home, "--no-start"])
            subprocess.run(command, check=True)
            if not current(home, app, engine):
                raise ValueError("ESPA 或 LUMI 安装后校验失败。")
    return app


if __name__ == "__main__":
    try:
        data = json.loads((ROOT / "engine.json").read_bytes())
        fetch_release = runpy.run_path(str(ROOT / "launch.py"))["download"]
        installed = install({"format": "openespa-mac", "engine": data}, fetch_release, volume=ROOT.parent)
        subprocess.run(["/usr/bin/open", installed], check=True)
    except (OSError, ValueError, RuntimeError, tarfile.TarError, subprocess.SubprocessError) as error:
        sys.exit(f"OpenESPA: {error}")
