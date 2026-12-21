import json
import shutil
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import watch_openwrt_releases as watch


class OpenWrtWatcherTests(unittest.TestCase):
    def setUp(self):
        self.main, self.mark = watch.load_registries()

    def test_plan_adds_test_target_and_replaces_mark_release(self):
        index = {"stable_version": "25.12.7", "oldstable_version": "24.10.8"}
        change = watch.plan(index, self.main, self.mark)
        self.assertEqual(change.versions, ["25.12.7"])
        self.assertEqual(len(change.main_additions), 1)
        added = change.main_additions[0]
        self.assertEqual(added["branch"], "v25.12.7")
        self.assertEqual(added["sdk_branch"], "v25.12.6")
        self.assertTrue(added["sdk_swap"])
        self.assertFalse(added["public"])
        self.assertEqual(change.mark_replacements, {"v25.12.6": "v25.12.7"})
        self.assertFalse(change.manual)

    def test_plan_handles_both_series_updates(self):
        index = {"stable_version": "25.12.7", "oldstable_version": "24.10.9"}
        change = watch.plan(index, self.main, self.mark)
        self.assertEqual(change.versions, ["24.10.9", "25.12.7"])
        self.assertEqual(len(change.main_additions), 2)
        self.assertEqual(change.mark_replacements,
                         {"v24.10.8": "v24.10.9", "v25.12.6": "v25.12.7"})

    def test_plan_leaves_new_series_for_manual_review(self):
        index = {"stable_version": "26.04.0", "oldstable_version": "25.12.6"}
        change = watch.plan(index, self.main, self.mark)
        self.assertEqual(change.versions, [])
        self.assertEqual(change.manual, ["26.04.0"])

    def test_apply_updates_registries_release_and_bumps_package_release(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for rel in (
                "contracts/package-artifacts.json",
                "contracts/mark-targets.json",
                "package/luci-app-cloudflare-ip/Makefile",
                "package/cloudflare-ip-mark/Makefile",
                ".github/workflows/release.yml",
            ):
                dst = root / rel
                dst.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy(ROOT / rel, dst)
            for name in ("luci-app-cloudflare-ip", "cloudflare-ip-mark"):
                makefile = root / "package" / name / "Makefile"
                makefile.write_text(
                    __import__("re").sub(r"^PKG_RELEASE:=[0-9]+$", "PKG_RELEASE:=1",
                                          makefile.read_text(), flags=__import__("re").M))
            index = {"stable_version": "25.12.7", "oldstable_version": "24.10.9"}
            change = watch.plan(index, self.main, self.mark)
            watch.apply(root, self.main, self.mark, change)
            main = json.loads((root / "contracts/package-artifacts.json").read_text())
            mark = json.loads((root / "contracts/mark-targets.json").read_text())
            branches = {row["branch"] for row in main["targets"]}
            self.assertIn("v25.12.7", branches)
            self.assertIn("v24.10.9", branches)
            self.assertIn("v25.12.6", branches)  # historical migration artifact remains
            self.assertEqual(len(mark["targets"]), 4)
            self.assertEqual({row["branch"] for row in mark["targets"]},
                             {"v24.10.9", "v25.12.7"})
            self.assertIn("PKG_RELEASE:=2", (root / "package/luci-app-cloudflare-ip/Makefile").read_text())
            self.assertIn("PKG_RELEASE:=2", (root / "package/cloudflare-ip-mark/Makefile").read_text())
            self.assertIn("OpenWrt 24.10.9 IPK and 25.12.7 APK",
                          (root / ".github/workflows/release.yml").read_text())


if __name__ == "__main__":
    unittest.main(verbosity=2)