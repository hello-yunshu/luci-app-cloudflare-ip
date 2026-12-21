import json
import re
import shutil
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import watch_openwrt_releases as watch


def bump_version(branch):
    major, minor, patch = (int(part) for part in branch.lstrip("v").split("."))
    return f"{major}.{minor}.{patch + 1}"


def latest_branch(rows, pkgtype):
    return max((row["branch"] for row in rows if row["pkgtype"] == pkgtype), key=watch.version_key)


class OpenWrtWatcherTests(unittest.TestCase):
    def setUp(self):
        self.main, self.mark = watch.load_registries()
        self.latest_ipk = latest_branch(self.main["targets"], "ipk")
        self.latest_apk = latest_branch(self.main["targets"], "apk")
        self.next_ipk_version = bump_version(self.latest_ipk)
        self.next_apk_version = bump_version(self.latest_apk)

    def test_plan_adds_test_target_and_replaces_mark_release(self):
        index = {"stable_version": self.next_apk_version,
                 "oldstable_version": self.latest_ipk.lstrip("v")}
        change = watch.plan(index, self.main, self.mark)
        self.assertEqual(change.versions, [self.next_apk_version])
        self.assertEqual(len(change.main_additions), 1)
        added = change.main_additions[0]
        self.assertEqual(added["branch"], f"v{self.next_apk_version}")
        template_row = next(row for row in self.main["targets"]
                            if row["branch"] == self.latest_apk and row["pkgtype"] == "apk")
        self.assertEqual(added["arch"], template_row["arch"])
        self.assertNotIn("sdk_swap", added)
        self.assertNotIn("sdk_branch", added)
        self.assertFalse(added["public"])
        self.assertEqual(change.mark_replacements,
                         {self.latest_apk: f"v{self.next_apk_version}"})
        self.assertFalse(change.manual)

    def test_plan_handles_both_series_updates(self):
        index = {"stable_version": self.next_apk_version,
                 "oldstable_version": self.next_ipk_version}
        change = watch.plan(index, self.main, self.mark)
        expected_versions = sorted([self.next_ipk_version, self.next_apk_version],
                                   key=lambda value: tuple(int(p) for p in value.split(".")))
        self.assertEqual(change.versions, expected_versions)
        self.assertEqual(len(change.main_additions), 2)
        self.assertEqual(change.mark_replacements, {
            self.latest_ipk: f"v{self.next_ipk_version}",
            self.latest_apk: f"v{self.next_apk_version}",
        })

    def test_plan_leaves_new_series_for_manual_review(self):
        index = {"stable_version": "26.04.0",
                 "oldstable_version": self.latest_apk.lstrip("v")}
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
                    re.sub(r"^PKG_RELEASE:=[0-9]+$", "PKG_RELEASE:=1",
                           makefile.read_text(), flags=re.M))
            index = {"stable_version": self.next_apk_version,
                     "oldstable_version": self.next_ipk_version}
            change = watch.plan(index, self.main, self.mark)
            watch.apply(root, self.main, self.mark, change)
            main = json.loads((root / "contracts/package-artifacts.json").read_text())
            mark = json.loads((root / "contracts/mark-targets.json").read_text())
            branches = {row["branch"] for row in main["targets"]}
            self.assertIn(f"v{self.next_apk_version}", branches)
            self.assertIn(f"v{self.next_ipk_version}", branches)
            self.assertIn(self.latest_apk, branches)
            self.assertEqual(len(mark["targets"]), 4)
            self.assertEqual({row["branch"] for row in mark["targets"]},
                             {f"v{self.next_ipk_version}", f"v{self.next_apk_version}"})
            self.assertIn("PKG_RELEASE:=2", (root / "package/luci-app-cloudflare-ip/Makefile").read_text())
            self.assertIn("PKG_RELEASE:=2", (root / "package/cloudflare-ip-mark/Makefile").read_text())
            self.assertIn(f"OpenWrt {self.next_ipk_version} IPK and {self.next_apk_version} APK",
                          (root / ".github/workflows/release.yml").read_text())


if __name__ == "__main__":
    unittest.main(verbosity=2)
