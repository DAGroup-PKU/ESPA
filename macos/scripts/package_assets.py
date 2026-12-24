# SPDX-License-Identifier: MIT
"""Public Mac installer. Paths and digests come exclusively from a verified snapshot."""
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import tarfile
import tempfile
import urllib.parse
import urllib.request

CHUNK = 2 << 20
MAX_MANIFEST = 16 << 20
PATH = r"[a-zA-Z0-9_+@-][a-zA-Z0-9._+@-]*(/[a-zA-Z0-9_+@-][a-zA-Z0-9._+@-]*)*"
MACH = {n.to_bytes(4, order) for n in (0xFEEDFACE, 0xFEEDFACF, 0xCAFEBABE, 0xCAFEBABF)
        for order in ("little", "big")}


class Rejected(RuntimeError):
    def __init__(self, code, status=409):
        super().__init__(code)
        self.code, self.status = code, status


def check(condition, code="package_incompatible", status=409):
    if not condition:
        raise Rejected(code, status)


def unique(pairs):
    obj = dict(pairs)
    check(len(obj) == len(pairs), "invalid_request", 400)
    return obj


def directory(path):
    check(path.resolve() == path, "unsafe_path")
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    info = path.lstat()
    check(stat.S_ISDIR(info.st_mode) and info.st_uid == os.getuid() and not info.st_mode & 0o077, "unsafe_path")
    return path


def regular(path):
    check(path.resolve() == path, "unsafe_path")
    info = path.lstat()
    check(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_uid == os.getuid(), "unsafe_path")
    return info


def stamp(path):
    info = regular(path)
    return info.st_dev, info.st_ino, info.st_size, info.st_ctime_ns, info.st_mode


def atomic(path, data, *, immutable=False):
    directory(path.parent)
    if not isinstance(data, bytes):
        data = json.dumps(data, sort_keys=True, separators=(",", ":")).encode()
    if os.path.lexists(path):
        regular(path)
        if immutable:
            check(path.read_bytes() == data, "catalog_changed")
            return
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as stream:
        tmp = Path(stream.name)
        stream.write(data)
        stream.flush()
        os.fsync(stream.fileno())
    try:
        if immutable:
            os.link(tmp, path)
        else:
            os.replace(tmp, path)
    finally:
        tmp.unlink(missing_ok=True)
    fd = os.open(path.parent, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def valid(path, item, cancel=lambda: None, *, progress=None):
    if not os.path.lexists(path):
        return False
    before = stamp(path)
    if before[2] != item["bytes"]:
        return False
    digest = hashlib.sha256()
    with path.open("rb") as file:
        while block := file.read(CHUNK):
            cancel()
            digest.update(block)
            if progress:
                progress(len(block))
    return digest.hexdigest() == item["sha256"] and before == stamp(path)


def checked_url(url):
    parsed = urllib.parse.urlsplit(url)
    host = parsed.hostname or ""
    check(parsed.scheme == "https" and parsed.port in (443, None) and parsed.username is None
          and parsed.password is None and not parsed.fragment
          and (host in {"github.com", "objects.githubusercontent.com", "release-assets.githubusercontent.com",
                        "huggingface.co", "cdn-lfs.huggingface.co", "cdn-lfs.hf.co", "us.aws.cdn.hf.co"}
               or host.endswith(".xethub.hf.co") or host.endswith(".cdn-lfs.hf.co")), "invalid_source")
    return url


class Redirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return super().redirect_request(req, fp, code, msg, headers, checked_url(newurl))


def fetch(url, offset, *, timeout=30):
    headers = {"Accept-Encoding": "identity"}
    if offset:
        headers["Range"] = f"bytes={offset}-"
    request = urllib.request.Request(checked_url(url), headers=headers)
    return urllib.request.build_opener(urllib.request.ProxyHandler({}), Redirect()).open(request, timeout=timeout)


def transfer(item, url, path, progress, cancel, opener=fetch):
    """Leave a bounded partial on interruption. Rehash from zero before promotion."""
    directory(path.parent)
    if valid(path, item, cancel):
        progress(item["bytes"])
        return
    check(not os.path.lexists(path), "source_changed")
    partial = path.with_name(path.name + ".part")
    size = item["bytes"]
    start = regular(partial).st_size if os.path.lexists(partial) else 0
    if start >= size:
        if valid(partial, item, cancel):
            partial.rename(path)
            progress(size)
            return
        partial.unlink()
        start = 0
    cancel()
    with opener(checked_url(url), start) as response:
        if response.status == 200:
            start = 0
        else:
            check(response.status == 206 and response.headers.get("Content-Range") ==
                  f"bytes {start}-{size - 1}/{size}", "invalid_range")
        length = response.headers.get("Content-Length")
        check(length is None or length == str(size - start), "invalid_length")
        progress(start)
        with partial.open("ab" if start else "wb") as output:
            count = start
            while block := response.read(CHUNK):
                cancel()
                count += len(block)
                check(count <= size, "invalid_length")
                output.write(block)
                progress(len(block))
            output.flush()
            os.fsync(output.fileno())
        check(count == size, "incomplete_download")
    if not valid(partial, item, cancel):
        partial.unlink()
        raise Rejected("digest_mismatch")
    partial.rename(path)


def manifest(raw, component):
    check(len(raw) <= MAX_MANIFEST and hashlib.sha256(raw).hexdigest() == component["manifestSha256"], "digest_mismatch")
    value = json.loads(raw, object_pairs_hook=unique)
    check(set(value) == {"id", "version", "packageAPI", "platform", "files"} and
          value["id"] == component["id"] and value["version"] == component["version"] and
          type(value["packageAPI"]) is int and value["packageAPI"] == 1 and value["platform"] == "macos-arm64")
    entries = {}
    names = {"component.json"}
    check(isinstance(value["files"], list) and value["files"])
    for row in value["files"]:
        check(set(row) == {"path", "bytes", "executable", "sha256"})
        name = row["path"]
        check(len(name) <= 512 and re.fullmatch(PATH, name) and name.lower() not in names and
              type(row["executable"]) is bool and type(row["bytes"]) is int and row["bytes"] >= 0 and
              re.fullmatch("[0-9a-f]{64}", row["sha256"]))
        names.add(name.lower())
        entries[name] = row
    check(sum(f["bytes"] for f in entries.values()) == component["expandedBytes"])
    entry = "bin/lumi-manager" if component["id"] == "lumi-core" else "lumi-mac/bin/lumi-engine"
    check(entries.get(entry, {}).get("executable"))
    return entries


def unpack(archive, destination, item, check_code, cancel):
    # Never ask tarfile to create filesystem entries. Only literal manifest names may be written.
    check(valid(archive, item, cancel), "digest_mismatch")
    directory(destination.parent)
    check(not os.path.lexists(destination))
    with tempfile.TemporaryDirectory(dir=destination.parent) as tmp:
        stage = Path(tmp) / "payload"
        stage.mkdir(mode=0o700)
        with tarfile.open(archive, "r|gz") as bundle:
            entries = None
            for part in bundle:
                cancel()
                check(part.type in (tarfile.REGTYPE, tarfile.AREGTYPE) and not part.linkname and
                      part.sparse is None and not part.mode & 0o7000 and part.size >= 0)
                if entries is None:
                    check(part.name == "component.json" and part.size <= MAX_MANIFEST and not part.mode & 0o111)
                    raw = bundle.extractfile(part).read()
                    entries = manifest(raw, item)
                    (stage / "component.json").write_bytes(raw)
                    continue
                row = entries.pop(part.name, None)
                check(row and row["bytes"] == part.size and row["executable"] == bool(part.mode & 0o111))
                target = stage / part.name
                target.parent.mkdir(parents=True, exist_ok=True)
                digest = hashlib.sha256()
                with bundle.extractfile(part) as source, target.open("xb") as output:
                    while data := source.read(CHUNK):
                        cancel()
                        digest.update(data)
                        output.write(data)
                check(digest.hexdigest() == row["sha256"], "digest_mismatch")
                target.chmod(0o500 if row["executable"] else 0o400)
            check(entries == {})
        inspect_component(stage, item, check_code, cancel)
        stage.rename(destination)


def inspect_component(path, component, check_code, cancel=lambda: None):
    check(path.resolve() == path and path.is_dir(), "component_missing")
    info = path / "component.json"
    check(regular(info).st_size <= MAX_MANIFEST)
    rows = manifest(info.read_bytes(), component)
    for f in path.rglob("*"):
        cancel()
        check(not f.is_symlink(), "unsafe_path")
        if f.is_dir() or f == info:
            continue
        row = rows.pop(f.relative_to(path).as_posix(), None)
        check(row and valid(f, row, cancel) and bool(f.stat().st_mode & 0o111) == row["executable"], "digest_mismatch")
        with f.open("rb") as stream:
            macho = stream.read(4) in MACH
        if macho or row["path"] in ("bin/lumi-manager", "lumi-mac/bin/lumi-engine"):
            check(check_code(f), "signature_invalid")
    check(not rows, "component_missing")


def code_verifier(app):
    """Trust only code signed by the same Apple team as the verified outer launcher."""
    verify = ["/usr/bin/codesign", "--verify", "--strict"]
    subprocess.run([*verify, "-R=anchor apple generic", app], capture_output=True, check=True)
    identity = subprocess.run(["/usr/bin/codesign", "-dv", "--verbose=4", app], capture_output=True,
                              text=True, check=True).stderr
    team = re.search(r"^TeamIdentifier=([A-Z0-9]{10})$", identity, re.M)
    check(team, "signature_invalid")
    requirement = '-R=anchor apple generic and certificate leaf[subject.OU] = "' + team[1] + '"'
    return lambda file: subprocess.run([*verify, requirement, file], capture_output=True, timeout=20).returncode == 0
