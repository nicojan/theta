import copy
import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

import altstore_source as src  # noqa: E402

BASE = "https://nas.example.ts.net/theta"


def entry(version, build, filename, date="2026-12-06"):
    return src.version_entry(
        base_url=BASE, filename=filename, version=version, build_version=build,
        date=date, size=100, sha256="ab" * 32, min_os="16.3", description="d",
    )


class VersionEntryTest(unittest.TestCase):
    def test_fields_altstore_requires(self):
        e = entry("457.1.0", "1129899303", "Instagram_457.1.0_theta_4c453a1.ipa")
        self.assertEqual(e["version"], "457.1.0")
        self.assertEqual(e["buildVersion"], "1129899303")
        self.assertEqual(e["downloadURL"], BASE + "/ipa/Instagram_457.1.0_theta_4c453a1.ipa")
        self.assertEqual(e["size"], 100)
        self.assertEqual(e["minOSVersion"], "16.3")
        self.assertEqual(e["date"], "2026-12-06")

    def test_rejects_non_hex_sha(self):
        with self.assertRaises(ValueError):
            src.version_entry(base_url=BASE, filename="a.ipa", version="1", build_version="1",
                              date="2026-12-06", size=1, sha256="nope", min_os="16.3", description="")

    def test_rejects_path_in_filename(self):
        with self.assertRaises(ValueError):
            entry("1", "1", "../escape.ipa")


class AddVersionTest(unittest.TestCase):
    def setUp(self):
        self.empty = src.new_source(BASE)

    def test_new_source_is_valid_shape(self):
        s = self.empty
        self.assertEqual(s["sourceURL"], BASE + "/apps.json")
        app = s["apps"][0]
        for key in ("name", "bundleIdentifier", "developerName", "localizedDescription", "iconURL", "versions"):
            self.assertIn(key, app)
        self.assertEqual(app["bundleIdentifier"], "com.burbn.instagram")
        self.assertEqual(app["versions"], [])

    def test_newest_first_and_input_untouched(self):
        before = copy.deepcopy(self.empty)
        s1, pruned1 = src.add_version(self.empty, entry("454.1.0", "1", "a.ipa"), keep=3)
        s2, pruned2 = src.add_version(s1, entry("457.1.0", "2", "b.ipa"), keep=3)
        self.assertEqual(self.empty, before)
        self.assertEqual([v["version"] for v in s2["apps"][0]["versions"]], ["457.1.0", "454.1.0"])
        self.assertEqual(pruned1 + pruned2, [])

    def test_keep_prunes_oldest_and_reports_files(self):
        s = self.empty
        for i, name in enumerate(["a.ipa", "b.ipa", "c.ipa"]):
            s, _ = src.add_version(s, entry(f"45{i}.0", str(i), name), keep=2)
        self.assertEqual([v["downloadURL"].rsplit("/", 1)[1] for v in s["apps"][0]["versions"]], ["c.ipa", "b.ipa"])
        s, pruned = src.add_version(s, entry("460.0", "9", "d.ipa"), keep=2)
        self.assertEqual(pruned, ["b.ipa"])

    def test_republishing_same_file_replaces_entry(self):
        s, _ = src.add_version(self.empty, entry("457.1.0", "2", "b.ipa", date="2026-12-05"), keep=3)
        s, pruned = src.add_version(s, entry("457.1.0", "2", "b.ipa", date="2026-12-06"), keep=3)
        versions = s["apps"][0]["versions"]
        self.assertEqual(len(versions), 1)
        self.assertEqual(versions[0]["date"], "2026-12-06")
        self.assertEqual(pruned, [])

    def test_keep_must_be_positive(self):
        with self.assertRaises(ValueError):
            src.add_version(self.empty, entry("1", "1", "a.ipa"), keep=0)


class PermissionsTest(unittest.TestCase):
    INFO = {"NSCameraUsageDescription": "cam", "NSFaceIDUsageDescription": "face",
            "CFBundleIdentifier": "com.burbn.instagram", "NSAppTransportSecurity": {}}

    def test_privacy_is_every_usage_description(self):
        self.assertEqual(src.permissions_from(self.INFO, ["b", "a"]),
                         {"entitlements": ["a", "b"], "privacy": {"NSCameraUsageDescription": "cam",
                                                                   "NSFaceIDUsageDescription": "face"}})

    def test_with_permissions_sets_app_and_leaves_input(self):
        base = src.new_source(BASE)
        before = copy.deepcopy(base)
        perms = src.permissions_from(self.INFO, [])
        out = src.with_permissions(base, perms)
        self.assertEqual(base, before)
        self.assertEqual(out["apps"][0]["appPermissions"], perms)


if __name__ == "__main__":
    unittest.main()
