"""Update the installer ledger from the pages returned by gh api --paginate --slurp."""
import json
from pathlib import Path
import re
import sys


# First observed counts on 2026-12-18, including the offline Mac preview.
# These are per-asset floors in case a file is removed before the first run.
BASELINE = {
    "895558221": ("OpenESPA-preview-0.4.10.3-macos-arm64-offline.dmg", 13),
    "858544670": ("OpenESPA-0.4.10-r2-windows-x64.exe", 15),
    "858556298": ("OpenESPA-0.4.10-r2-linux-x64.run", 25),
    "859103376": ("LUMI-0.4.10-r2-rtx-spark-windows-arm64.tar.gz", 12),
}

VERSION = r"(?:preview-)?v?[0-9][0-9A-Za-z.+_-]*"
INSTALLER = re.compile(
    rf"(?:Open)?ESPA-{VERSION}-(?:macos-arm64-offline\.dmg|windows-x64\.exe|linux-x64\.run)"
    # Require the native Mac platform suffix so the source ZIP stays excluded.
    r"|ESPA-[0-9]+\.[0-9]+\.[0-9]+-[0-9]+-macos-(?:preview-)?arm64\.(?:dmg|zip)"
    rf"|(?:LUMI|(?:Open)?ESPA)-{VERSION}-rtx-spark-windows-arm64\.tar\.gz",
    re.IGNORECASE,
)


def count(value):
    if type(value) is not int or value < 0:
        raise ValueError("Expected a non-negative download count")
    return value


def total(assets):
    return sum(count(item["downloads"]) for item in assets.values())


def update(pages, previous=None):
    if previous is None:
        assets = {key: {"name": name, "downloads": n} for key, (name, n) in BASELINE.items()}
    else:
        assets = previous["assets"].copy()
        if not BASELINE.keys() <= assets.keys() or total(assets) != previous["total"]:
            raise ValueError("Inconsistent installer history")

    for page in pages:
        for release in page:
            if release["draft"]:
                continue
            for asset in release["assets"]:
                if asset["state"] != "uploaded":
                    continue
                key = str(asset["id"])
                name = asset["name"]
                old = assets.get(key)
                if old is None and not INSTALLER.fullmatch(name):
                    continue
                # A rename keeps the ID. A replacement, even with the same name,
                # gets a new ID. Never erase an absent file's last known count.
                n = count(asset["download_count"])
                if old is None or n > old["downloads"]:
                    assets[key] = {"name": name, "downloads": n}

    return {"total": total(assets), "assets": assets}


def main(path):
    previous = json.loads(path.read_text(encoding="utf-8")) if path.exists() else None
    record = update(json.load(sys.stdin), previous)
    print(f"Downloads: {record['total']} across {len(record['assets'])} assets")
    path.write_text(json.dumps(record, indent=2, sort_keys=True) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main(Path(sys.argv[1]))
