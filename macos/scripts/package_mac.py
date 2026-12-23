#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Assemble the ESPA Mac base app without private LUMI manager or runner sources."""
import argparse
import hashlib
import json
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
APPLE = ROOT / "apps/espa-apple"
CLIENT = APPLE / "dist/ESPA2-Dev.app"
PRODUCT_NAME = "ESPA"
NAME = f"{PRODUCT_NAME}.app"
VERSION = "2.3.0"
BUILD = "32"
STEM = f"{PRODUCT_NAME}-{VERSION}-{BUILD}-macOS-arm64"
RUNTIME_DIRS = ("server/espa", "server/shared",
                "macos/agent", "macos/tools", "macos/lumi")
STATIC = ("LICENSE-OpenCode.txt", "croner-LICENSE", "LUMI-FTW-LICENSE.txt", "SKILL.md")
APPLE_NOTICES = ("LICENSE", "THIRD_PARTY.md", "client/LICENSE", "server/vendor/LICENSE",
                 "client/Resources/terminal-assets/LICENSE", "client/Resources/terminal-assets/NOTICE.md",
                 "client/ThirdParty/iCTRL/LICENSE", "client/ThirdParty/iCTRL/NOTICE.md",
                 "client/ThirdParty/PhoneAgent/LICENSE", "archive/web-workbench/source/LICENSE")
UPSTREAM_NOTICES = ("FLASH-ATTENTION-AUTHORS.txt", "FLASH-ATTENTION-BSD-3-Clause.txt",
                    "FLASH-LINEAR-ATTENTION-MIT.txt", "LLAMA-CPP-MIT.txt", "macos/DEPENDENCIES.txt")


def run(*args):
    subprocess.run(args, check=True)


def identity(requested):
    output = subprocess.check_output(["/usr/bin/security", "find-identity", "-v", "-p", "codesigning"], text=True)
    identities = re.findall(r'([A-F0-9]{40}) "(Apple Development|Developer ID Application):', output)
    matches = [(fingerprint, kind) for fingerprint, kind in identities
               if (requested == fingerprint if requested else kind == "Apple Development")]
    if len(matches) != 1:
        raise ValueError("Select one valid Apple signing identity with --identity SHA1")
    return matches[0]


def catalog_files(folder):
    if not folder.exists() and not folder.is_symlink():
        return ()
    files = [folder / name for name in ("model-catalog-v1.json", "model-catalog-v1.sig", "catalog-public.pem")]
    if folder.is_symlink() or any(p.is_symlink() or not p.is_file() for p in files):
        raise ValueError("Incomplete package catalog")
    if not re.fullmatch(rb"-----BEGIN PUBLIC KEY-----\r?\n[A-Za-z0-9+/=\r\n]+-----END PUBLIC KEY-----\s*",
                        files[2].read_bytes()) or files[1].stat().st_size != 64:
        raise ValueError("Invalid package catalog key or signature")
    if (folder / "delivery-v1.json").exists() or (folder / "delivery-v1.json").is_symlink():
        if __package__:
            from .package_layers import Delivery
        else:
            from package_layers import Delivery
        raw = files[0].read_bytes()
        delivery = Delivery.load(folder, json.loads(raw), hashlib.sha256(raw).hexdigest())
        files.extend(delivery.files())
    return files


def runtime_files():
    for name in ("espa2", "scripts/espa2_runtime.py", "scripts/model_packages.py",
                 "scripts/package_assets.py", "scripts/package_layers.py", "scripts/package_service.py", "LICENSE", "NOTICE"):
        yield ROOT / name
    for name in APPLE_NOTICES:
        yield APPLE / name
    for name in UPSTREAM_NOTICES:
        yield ROOT / "licenses" / name
    packages = APPLE / "macos/lumi/packages"
    yield from catalog_files(packages)
    for directory in RUNTIME_DIRS:
        for item in sorted((APPLE / directory).rglob("*")):
            if packages in item.parents or "fixtures" in item.parts or ".test." in item.name or item.name.startswith("test_"):
                continue
            if item.name == "install.py" or not item.is_file():
                continue
            if item.suffix in (".mjs", ".js", ".py", ".swift") or item.name in STATIC:
                yield item


def stage_delivery(packages, source):
    """Add only transport data. The staged app supplies the catalog and trust root."""
    if __package__:
        from .package_layers import Delivery
    else:
        from package_layers import Delivery
    if len(catalog_files(packages)) != 3:
        raise ValueError("Expected a signed catalog without a delivery index")
    raw = (packages / "model-catalog-v1.json").read_bytes()
    transport = Delivery.load(source, json.loads(raw), hashlib.sha256(raw).hexdigest())
    if transport is None:
        raise ValueError("No delivery index")
    for src in transport.files():
        dst = packages / src.relative_to(source)
        dst.parent.mkdir(parents=True, exist_ok=True)
        if dst.parent.is_symlink():
            raise ValueError("Unexpected delivery alias")
        with src.open("rb") as inp, dst.open("xb") as out:
            shutil.copyfileobj(inp, out)
    catalog_files(packages)  # Verify the copies, including all required Core layers.


def copy_runtime(destination, *, delivery=None):
    for item in runtime_files():
        if item.resolve(strict=True) != item or not item.is_relative_to(ROOT) or item.stat().st_nlink != 1:
            raise ValueError("Unexpected source alias in runtime")
        path = destination / item.relative_to(ROOT)
        path.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(item, path)
    # Verify the staged bytes with the same parser the host uses, before signing the app.
    module = destination / APPLE.relative_to(ROOT) / "macos/lumi/package-catalog.mjs"
    if delivery is not None:
        stage_delivery(module.parent / "packages", delivery)
    if (module.parent / "packages").is_dir():
        run("node", "--input-type=module", "-e",
            "const m = await import(process.argv[1]); m.bundledPackageOptions();", module.resolve().as_uri())


def verify(path):
    run("/usr/bin/codesign", "--verify", "--deep", "--strict", path)


def signer(signing):
    fingerprint, kind = signing
    timestamp = "--timestamp" if kind == "Developer ID Application" else "--timestamp=none"

    def sign(path, *extra):
        run("/usr/bin/codesign", "--force", "--sign", fingerprint, timestamp, "--options", "runtime", *extra, path)
        verify(path)

    return sign


def sign_client(client, signing, *, expected="app.espa2.build"):
    verify(client)
    sign = signer(signing)
    info = client / "Contents/Info.plist"
    data = plistlib.loads(info.read_bytes())
    if (data["CFBundleIdentifier"] != expected or data["CFBundleExecutable"] != "mobileLLM"
            or data.get("CFBundleURLTypes")):
        raise ValueError("Wrong client")
    data.update(CFBundleIdentifier="app.espa2.dev", CFBundleShortVersionString=VERSION,
                CFBundleVersion=BUILD, CFBundleName=PRODUCT_NAME, CFBundleDisplayName=PRODUCT_NAME,
                ESPASessionSMTP=True)
    ent = plistlib.loads(subprocess.check_output(
        ["/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", client], stderr=subprocess.DEVNULL))
    ent.pop("com.apple.security.get-task-allow", None)
    if ent.get("com.apple.security.app-sandbox") is not True:
        raise ValueError("Missing sandbox")
    exceptions = {k: v for k, v in ent.items() if "temporary-exception" in k}
    prefix = "com.apple.security.temporary-exception.files.home-relative-path."
    if exceptions != {prefix + "read-only": ["/Library/Application Support/ESPA2-Dev/NativeHost/token"],
                      prefix + "read-write": ["/Library/Application Support/ESPA2-Dev/EngineMemory/"]}:
        raise ValueError("Unexpected filesystem exceptions")
    info.write_bytes(plistlib.dumps(data))
    with tempfile.TemporaryDirectory() as temp:
        rights = Path(temp) / "client.plist"
        rights.write_bytes(plistlib.dumps(ent))
        for dep in (client / "Contents/Frameworks").iterdir():
            sign(dep)
        sign(client, "--entitlements", rights)


def assemble(folder, source, signing, *, delivery=None):
    sign = signer(signing)
    verify(source)
    app = folder / NAME
    contents = app / "Contents"
    resources = contents / "Resources"
    executable = contents / "MacOS/ESPA2Launcher"
    client = contents / "Helpers" / NAME
    executable.parent.mkdir(parents=True)
    resources.mkdir()
    run("/usr/bin/ditto", "--noextattr", source, client)
    sign_client(client, signing, expected="app.espa2.dev")
    helper = contents / "Helpers/ESPA2-WeChat.app"
    binary = helper / "Contents/MacOS/espa-wechat"
    binary.parent.mkdir(parents=True)
    meta = dict(CFBundleIdentifier="app.espa2.wechat", CFBundleName="ESPA 2 WeChat",
                CFBundleExecutable=binary.name, CFBundlePackageType="APPL", LSUIElement=True,
                CFBundleVersion=BUILD, CFBundleShortVersionString=VERSION, LSMinimumSystemVersion="14.0",
                NSScreenCaptureUsageDescription="核对你已确认的微信收件人和发送状态。")
    (helper / "Contents/Info.plist").write_bytes(plistlib.dumps(meta))
    run("/usr/bin/xcrun", "swiftc", "-parse-as-library", "-O", "-target", "arm64-apple-macos14.0",
        APPLE / "macos/tools/wechat-helper.swift", "-o", binary)
    sign(helper)
    copy_runtime(resources / "Runtime", delivery=delivery)
    shutil.copyfile(client / "Contents/Resources/AppIcon.icns", resources / "AppIcon.icns")
    meta = dict(CFBundleIdentifier="app.espa2.launcher", CFBundleName=PRODUCT_NAME,
                CFBundleDisplayName=PRODUCT_NAME, CFBundleIconFile="AppIcon",
                CFBundleExecutable=executable.name, CFBundlePackageType="APPL", LSUIElement=True,
                CFBundleShortVersionString=VERSION, CFBundleVersion=BUILD, LSMinimumSystemVersion="14.0")
    (contents / "Info.plist").write_bytes(plistlib.dumps(meta))
    run("/usr/bin/xcrun", "swiftc", "-O", "-target", "arm64-apple-macos14.0",
        ROOT / "scripts/ESPA2Launcher.swift", "-o", executable)
    sign(app)
    return app


def package(output, signing, *, delivery=None):
    if output.exists():
        raise FileExistsError("Use a fresh output directory")
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent) as work:
        release = Path(work) / "release"
        release.mkdir()
        app = assemble(release, CLIENT, signing, delivery=delivery)
        disk = release / (STEM + ".dmg")
        archive = release / (STEM + ".zip")
        run("/usr/bin/ditto", "-c", "-k", "--keepParent", app, archive)
        run("/usr/bin/hdiutil", "create", "-quiet", "-fs", "HFS+", "-volname", PRODUCT_NAME,
            "-srcfolder", app, "-format", "UDZO", disk)
        run("/usr/bin/codesign", "--sign", signing[0],
            "--timestamp=none" if signing[1] == "Apple Development" else "--timestamp", disk)
        verify(disk)
        run("/usr/bin/hdiutil", "verify", "-quiet", disk)
        run("/usr/bin/ditto", "-x", "-k", archive, Path(work) / "unpacked")
        verify(Path(work) / "unpacked" / NAME)
        (release / "SHA256SUMS").write_text("".join(
            f"{hashlib.sha256(p.read_bytes()).hexdigest()}  {p.name}\n" for p in (disk, archive)))
        release.rename(output)
    print("Verified", signing[1], output)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--identity", help="Apple signing identity SHA1")
    parser.add_argument("--delivery", type=Path, help="Optional compiled layers' packages/ directory")
    parser.add_argument("--output", type=Path, default=ROOT / "build/releases" / STEM)
    args = parser.parse_args()
    package(args.output, identity(args.identity), delivery=args.delivery.resolve(strict=True) if args.delivery else None)
