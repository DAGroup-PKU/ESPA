"""Restore the versioned binary dependencies omitted from a lightweight ESPA engine."""
from concurrent.futures import ThreadPoolExecutor
import contextlib
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import zipfile

def hash_file(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()

@contextlib.contextmanager
def exclusive(path):
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("a+b") as stream:
        if os.name == "nt":
            import msvcrt
            if not stream.tell():
                stream.write(b"x")
                stream.flush()
            stream.seek(0)
            while True:
                try:
                    msvcrt.locking(stream.fileno(), msvcrt.LK_NBLCK, 1)
                    break
                except OSError as exc:
                    if exc.errno not in (11,13,36):raise
                    time.sleep(0.4)
        else:
            import fcntl
            fcntl.flock(stream.fileno(), fcntl.LOCK_EX)
        yield

def ranged_file(url, partial, digest):
    request = urllib.request.Request(url, headers={"Range":"bytes=0-0"})
    with urllib.request.urlopen(request,timeout=60) as first:
        match = re.fullmatch(r"bytes 0-0/(\d+)", first.headers.get("Content-Range",""))
        if first.status != 206 or not match:
            return False
        size = int(match[1])
    if size < 32*1024**2:
        return False
    width = 16*1024**2
    directory = partial.with_suffix(".ranges")
    directory.mkdir(exist_ok=True)

    def receive(start):
        end = min(start+width,size)-1
        segment = directory/str(start)
        for attempt in range(3):
            offset = segment.stat().st_size if segment.exists() else 0
            if offset == end-start+1:
                return segment
            if offset > end-start+1:
                segment.unlink()
                offset = 0
            position = start+offset
            req = urllib.request.Request(url, headers={"Range":f"bytes={position}-{end}"})
            try:
                with urllib.request.urlopen(req,timeout=90) as src:
                    if src.status != 206 or src.headers.get("Content-Range") != f"bytes {position}-{end}/{size}":
                        raise ValueError("Server did not return the requested wheel range")
                    with segment.open("ab") as out:
                        shutil.copyfileobj(src,out,1024**2)
                if segment.stat().st_size != end-start+1:
                    raise OSError("Incomplete wheel range")
                return segment
            except OSError:
                if attempt == 2:raise
                time.sleep(2**attempt)
    with ThreadPoolExecutor(max_workers=8) as pool:
        segments = list(pool.map(receive,range(0,size,width)))
    sha = hashlib.sha256()
    with partial.open("wb") as out:
        for segment in segments:
            with segment.open("rb") as stream:
                while block := stream.read(1024**2):
                    out.write(block)
                    sha.update(block)
    for segment in segments:segment.unlink()
    directory.rmdir()
    if sha.hexdigest() != digest:
        partial.unlink()
        raise ValueError("Wheel range checksum mismatch")
    return True


def fetch(wheel, cache):
    digest = wheel["sha256"]
    if not re.fullmatch("[a-f0-9]{64}", digest):raise ValueError("Invalid wheel digest")
    host = urllib.parse.urlsplit(wheel["url"])
    if host.scheme != "https" or host.hostname not in {"download.pytorch.org","download-r2.pytorch.org","files.pythonhosted.org"}:
        raise ValueError("Invalid wheel download host")
    cache.mkdir(parents=True, exist_ok=True)
    target = cache / (digest + ".whl")
    with exclusive(cache / (digest + ".lock")):
        if target.is_file() and hash_file(target) == digest:
            return target
        partial = target.with_suffix(".part")
        if wheel.get("download_bytes", 0) >= 32*1024**2:
            try:
                if ranged_file(wheel["url"], partial, digest):
                    os.replace(partial, target)
                    return target
            except (OSError, ValueError):
                pass
        for attempt in range(4):
            try:
                offset = partial.stat().st_size if partial.exists() else 0
                headers = {"Range":f"bytes={offset}-"} if offset else {}
                req = urllib.request.Request(wheel["url"],headers=headers)
                with urllib.request.urlopen(req,timeout=90) as src:
                    append = offset and src.status == 206
                    if append and not src.headers.get("Content-Range","").startswith(f"bytes {offset}-"):
                        raise OSError("Invalid partial wheel response")
                    with partial.open("ab" if append else "wb") as dst:
                        shutil.copyfileobj(src, dst, 1024*1024)
                if hash_file(partial) != digest:
                    partial.unlink()
                    raise ValueError("Wheel checksum mismatch: " + wheel["filename"])
                os.replace(partial, target)
                return target
            except (OSError, ValueError) as exc:
                if isinstance(exc, urllib.error.HTTPError) and exc.code == 416:
                    partial.unlink(missing_ok=True)
                if attempt == 3:raise
                time.sleep(2**attempt)

def restore(home):
    lock = home / "dependencies.json"
    if not lock.is_file():return
    raw = lock.read_bytes()
    stamp = hashlib.sha256(raw).hexdigest()
    receipts = home / ".dependencies"
    cache = os.environ.get("OPENESPA_WHEEL_CACHE")
    with exclusive(home / ".dependencies.lock"):
        if (receipts / stamp).is_file():return
        wheels = json.loads(raw)
        site = home / ("python/Lib/site-packages" if os.name == "nt" else "python/lib/python3.12/site-packages")
        receipts.mkdir(exist_ok=True)
        for i, wheel in enumerate(wheels,1):
            receipt = receipts / (stamp + "-" + wheel["sha256"])
            if receipt.is_file(): continue
            print(f"OpenESPA [{i}/{len(wheels)}] {wheel['filename']}",flush=True)
            # Keep interrupted downloads for the next launch, release temporary disk space after success.
            folder = Path(cache) if cache else receipts / "downloads"
            archive = fetch(wheel, folder)
            with zipfile.ZipFile(archive) as bundle:
                for member, executable in wheel["files"]:
                    parts = PurePosixPath(member)
                    if parts.is_absolute() or ".." in parts.parts or "\\" in member or ":" in member:
                        raise ValueError("Unexpected wheel path")
                    target = site.joinpath(*parts.parts)
                    target.parent.mkdir(parents=True,exist_ok=True)
                    with bundle.open(member) as src, tempfile.NamedTemporaryFile(dir=target.parent,delete=False) as dst:
                        tmp = Path(dst.name)
                        try:shutil.copyfileobj(src,dst,1024*1024)
                        except BaseException:
                            dst.close()
                            tmp.unlink(missing_ok=True)
                            raise
                    try:
                        tmp.chmod(0o755 if executable else 0o644)
                        os.replace(tmp,target)
                    finally:
                        tmp.unlink(missing_ok=True)
            receipt.touch()
            if not cache:archive.unlink(missing_ok=True)
        (receipts / stamp).touch()
