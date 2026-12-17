# SPDX-License-Identifier: MIT
"""Read a pinned binary Mac LUMI component without executing its contents."""
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import tarfile
import tempfile
import unicodedata


MANIFEST = "component.json"
LAUNCHER = "lumi-mac/bin/lumi-engine"
RUNTIME = "lumi-mac/engine/runtime.json"
INTERFACES = ("bin/espa_runners.abi3.so", "bin/espa_sources.abi3.so")
DIRECTORIES = ("bin", "lumi-mac", "qwen-strata", "qwen-mlx")
PYTHON = ("lumi-mac/python/lib/python3.12/", "qwen-strata/python/lib/python3.12/")
SOURCE = (".py", ".pyi", ".pyw", ".pyx", ".pxd", ".pxi", ".pyf", ".whl", ".pyz", ".egg",
          ".zip", ".ipynb", ".pyo", ".metal", ".air", ".msl")
NATIVE_SOURCE = (".h", ".hpp", ".m", ".mm", ".c", ".cc", ".cpp", ".swift")
MAX_MANIFEST = 16 << 20


def _require(ok, reason):
    if not ok:
        raise ValueError(reason)


def _digest(source, destination=None):
    sha = hashlib.sha256()
    while block := source.read(1 << 20):
        sha.update(block)
        if destination is not None:
            destination.write(block)
    return sha.hexdigest()


def _unique(pairs):
    result = dict(pairs)
    _require(len(result) == len(pairs), "Duplicate component manifest key")
    return result


def _link(name, link, dirs, files):
    _require(isinstance(link, str) and link and not link.startswith("/") and not any(
        c in link for c in ("\\", ":", "\x00")), f"Invalid component link: {name}")
    parts = name.split("/")[:-1]
    for step in link.split("/"):
        # Never traverse a second link, even if a later ".." cancels it lexically.
        _require("/".join(parts) in dirs, f"Unknown link parent: {name}")
        if step == "..":
            _require(parts, f"External component link: {name}")
            parts.pop()
        else:
            _require(step not in ("", "."), f"Invalid component link: {name}")
            parts.append(step)
    dest = "/".join(parts)
    _require(parts and (dest in dirs or "mode" in files.get(dest, {})), f"Unknown link target: {name}")


def _manifest(raw, digest):
    _require(hashlib.sha256(raw).hexdigest() == digest, "Wrong component manifest digest")
    data = json.loads(raw, object_pairs_hook=_unique)
    _require(isinstance(data, dict) and data.get("binary") is True and data.get("platform") == "darwin"
             and data.get("arch") == "arm64" and all(type(data.get(k)) is int and data[k] == 1
             for k in ("api", "worker_api")), "Expected arm64 Mac binary components with API 1")
    files = data.get("files")
    _require(isinstance(files, dict) and files, "Missing component file inventory")
    dirs = {""}
    paths = set()
    for name, record in files.items():
        parts = name.split("/")
        _require(parts[0] in DIRECTORIES and len(parts) > 1
                 and all(p not in ("", ".", "..") for p in parts)
                 and not any(c in name for c in ("\\", ":", "\x00")), f"Invalid component path: {name}")
        lower = unicodedata.normalize("NFD", name).casefold()
        _require(lower not in paths and not lower.endswith(SOURCE)
                 and (not lower.endswith(NATIVE_SOURCE) or name.startswith(("lumi-mac/python/", "qwen-strata/python/")))
                 and (not lower.endswith(".pyc") or name.startswith(PYTHON)), f"Unexpected component: {name}")
        paths.add(lower)
        dirs.update("/".join(parts[:i]) for i in range(1, len(parts)))
        _require(isinstance(record, dict) and (set(record) == {"link"} or
                 (set(record) == {"mode", "sha256"} and type(record["mode"]) is int
                  and record["mode"] in (0o644, 0o755) and isinstance(record["sha256"], str)
                  and re.fullmatch("[a-f0-9]{64}", record["sha256"]))), f"Bad file metadata: {name}")
    _require(not paths.intersection(unicodedata.normalize("NFD", p).casefold() for p in dirs),
             "A component file is also a parent directory")
    for name, record in files.items():
        if "link" in record:
            _link(name, record["link"], dirs, files)
    _require(files.get("bin/lumi-engine") == {"link": "../" + LAUNCHER}
             and files.get(LAUNCHER, {}).get("mode") == 0o755
             and all("mode" in files.get(k, {}) for k in (*INTERFACES, RUNTIME))
             and files[RUNTIME]["sha256"] == data.get("engine_sha256"), "Incomplete Mac engine")
    return data


def _regular(entry):
    _require(entry and entry.type in (tarfile.REGTYPE, tarfile.AREGTYPE) and entry.sparse is None
             and entry.size >= 0, "Expected a regular component file")


def _unpack(tar, root, digest):
    entries = iter(tar)
    first = next(entries, None)
    _regular(first)
    _require(first.name == MANIFEST and first.mode == 0o644 and first.size <= MAX_MANIFEST,
             "Expected component.json first")
    raw = tar.extractfile(first).read()
    data = _manifest(raw, digest)
    manifest = root / MANIFEST
    manifest.write_bytes(raw)
    manifest.chmod(0o644)
    pending = data["files"].copy()
    links = []
    size = 0
    for item in entries:
        name = item.name
        record = pending.pop(name, None)
        _require(record is not None, f"Duplicate or unlisted member: {name}")
        path = root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        if "link" in record:
            _require(item.issym() and item.size == 0 and record["link"] == item.linkname,
                     f"Incorrect component link: {name}")
            links.append((path, item.linkname))
            continue
        _regular(item)
        size += item.size
        _require(item.mode == record["mode"] and size <= 8 << 30 and (name != LAUNCHER or item.size),
                 f"Unexpected component size or permissions: {name}")
        with tar.extractfile(item) as src, path.open("xb") as dst:
            _require(_digest(src, dst) == record["sha256"], f"Wrong file digest: {name}")
        path.chmod(record["mode"])
    _require(not pending, "Incomplete component archive")
    for path, link in links:
        path.symlink_to(link)
    _require(os.access(root / LAUNCHER, os.X_OK), "Missing engine executable")
    return data


def extract_engine(archive: Path, target: Path, component_sha256: str):
    """Unpack a checksum-verified release into a fresh sibling of the final directory."""
    if os.path.lexists(target):
        raise FileExistsError(target)
    target.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=target.parent) as temp:
        stage = Path(temp) / "components"
        stage.mkdir()
        with tarfile.open(archive, "r|gz", bufsize=1 << 20) as tar:
            data = _unpack(tar, stage, component_sha256)
        if os.path.lexists(target):
            raise FileExistsError(target)
        stage.rename(target)
    return data


def _file(path, mode, installed):
    info = path.lstat()
    actual = stat.S_IMODE(info.st_mode)
    _require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and
             (actual == mode or (installed and actual == (mode & 0o700))),
             f"Wrong component type or permissions: {path.name}")
    return info


def verify_engine(root: Path, component_sha256: str, *, installed=False):
    """Verify every pinned file, allowing manager-owned state only in an installed tree."""
    _require(root.is_dir() and not root.is_symlink(), "Missing Mac engine directory")
    manifest = root / MANIFEST
    _require(_file(manifest, 0o644, installed).st_size <= MAX_MANIFEST, "Oversized component manifest")
    data = _manifest(manifest.read_bytes(), component_sha256)
    pending = data["files"].copy()

    def visit(parent, prefix):
        with os.scandir(parent) as entries:
            for entry in entries:
                name = prefix + entry.name
                if name == MANIFEST:
                    continue
                record = pending.pop(name, None)
                if record is None:
                    # Installed model views and downloads can contain terabytes of unrelated weights.
                    if installed and (name in ("lumi-mac/views", "lumi-mac/assets") or prefix == "bin/"
                                      or (not prefix and name not in DIRECTORIES)):
                        continue
                    _require(entry.is_dir(follow_symlinks=False), f"Unexpected component file: {name}")
                    visit(entry.path, name + "/")
                elif "link" in record:
                    _require(entry.is_symlink() and os.readlink(entry.path) == record["link"],
                             f"Wrong component link: {name}")
                else:
                    path = Path(entry.path)
                    _file(path, record["mode"], installed)
                    with path.open("rb") as src:
                        _require(_digest(src) == record["sha256"], f"Wrong component digest: {name}")

    visit(root, "")
    _require(not pending and (root / LAUNCHER).stat().st_size and os.access(root / LAUNCHER, os.X_OK),
             "Missing Mac engine files")
    return data
