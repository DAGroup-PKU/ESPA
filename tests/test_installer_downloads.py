"""Exercise the release counter without network access."""
import unittest

from scripts.installer_downloads import update


def asset(key, name, n, state="uploaded"):
    return {"id": key, "state": state, "name": name, "download_count": n}


def release(*assets, draft=False):
    return {"draft": draft, "assets": list(assets)}


class InstallerDownloadsTest(unittest.TestCase):
    def test_existing_ids_and_repeated_pages(self):
        mac = asset(895558221, "OpenESPA-preview-0.4.10.3-macos-arm64-offline.dmg", 16)
        pages = [[release(mac)], [release(mac), release()]]
        ledger = update(pages)
        self.assertEqual(ledger["total"], 65 + 3)
        self.assertEqual(update(pages, ledger), ledger)

    def test_new_versions_and_exclusions(self):
        names = [
            "OpenESPA-0.5.1-macos-arm64-offline.dmg",
            "OpenESPA-0.5.1-windows-x64.exe",
            "OpenESPA-0.5.1-r2-linux-x64.run",
            "LUMI-0.5.1-rtx-spark-windows-arm64.tar.gz",
        ]
        excluded = [
            "OpenESPA-0.5.1-macos-arm64.dmg",
            "OpenESPA-0.5.1-linux-x64-cuda.tar.gz.part001",
            "OpenESPA-0.5.1-windows-x64-cuda-setup.exe",
            "lumi-engine-macos-arm64.tar.gz",
            "SHA256SUMS",
        ]
        good = [asset(i, name, i) for i, name in enumerate(names, 1)]
        bad = [asset(i, name, 50) for i, name in enumerate(excluded, 11)]
        result = update([[release(*bad), release(asset(21, names[0], 50), draft=True)],
                         [release(*good, asset(22, names[0], 50, "starter"))]])
        self.assertEqual(result["total"], 65 + 1 + 2 + 3 + 4)
        self.assertEqual(len(result["assets"]), 8)

    def test_native_mac_builds_extend_the_existing_ledger_once(self):
        legacy = asset(895558221, "OpenESPA-preview-0.4.10.3-macos-arm64-offline.dmg", 52)
        previous = update([[release(legacy)]])
        preview = release(asset(1, "ESPA-2.3.0-31-macOS-preview-arm64.dmg", 4),
                          asset(2, "ESPA-2.3.0-31-macOS-preview-arm64.zip", 3))
        stable = release(asset(3, "ESPA-2.3.0-32-macOS-arm64.dmg", 3),
                         asset(4, "ESPA-2.3.0-32-macOS-arm64.zip", 3),
                         asset(5, "ESPA-2.3.0-32-Mac-source.zip", 100),
                         asset(6, "ESPA-2.3.0-32-macOS-arm64-symbols.zip", 100),
                         asset(7, "lumi-qwen38-gsqrco-0.1.16-macos-arm64.tar.gz", 100))
        pages = [[stable], [preview, stable]]
        ledger = update(pages, previous)
        self.assertEqual(ledger["total"], previous["total"] + 13)
        self.assertEqual(set(ledger["assets"]) - set(previous["assets"]), {"1", "2", "3", "4"})
        self.assertEqual(update(pages, ledger), ledger)

    def test_rename_stale_read_deletion_and_same_name_replacement(self):
        name = "OpenESPA-0.6.0-windows-x64.exe"
        ledger = update([[release(asset(1, name, 9))]])
        ledger = update([[release(asset(1, "renamed.exe", 11))]], ledger)
        self.assertEqual(update([[release(asset(1, name, 4))]], ledger), ledger)
        self.assertEqual(update([[]], ledger), ledger)
        replaced = update([[release(asset(2, name, 3))]], ledger)
        self.assertEqual(replaced["total"], 65 + 11 + 3)

    def test_reject_corrupt_history(self):
        ledger = update([[]])
        ledger["total"] += 1
        with self.assertRaises(ValueError):
            update([[]], ledger)
