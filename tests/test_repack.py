"""Test packaging with a synthetic, non-installable base ZIP."""
import tempfile
import unittest
import zipfile
from pathlib import Path
from tools.repack_release import repack


class RepackTests(unittest.TestCase):
    def test_full_payload_unchanged_and_persist_included(self):
        with tempfile.TemporaryDirectory() as tmp:
            source, output = (Path(tmp) / n for n in ("source.zip", "out.zip"))
            apk_path = "system/product/priv-app/HyperOSLauncher/HyperOSLauncher.apk"
            apk = b"fixture" * 1_500_000
            with zipfile.ZipFile(source, "w", compression=zipfile.ZIP_DEFLATED) as archive:
                archive.writestr("module.prop", "id=test\nlauncherVersionCode=801031383\nupdateJson=https://example.invalid\n")
                archive.writestr(apk_path, apk)
            repack("hos4", source, output)
            with zipfile.ZipFile(output) as archive:
                self.assertEqual(archive.read(apk_path), apk)
                self.assertIn("persist.sh", archive.namelist())
                self.assertEqual(archive.getinfo("persist.sh").external_attr >> 16, 0o755)
                prop = archive.read("module.prop").decode()
                self.assertIn("versionCode=801031386", prop)
                self.assertIn("launcherVersionCode=801031383", prop)
                self.assertNotIn("updateJson=", prop)

    def test_stripped_base_is_refused(self):
        with tempfile.TemporaryDirectory() as tmp:
            source, output = (Path(tmp) / n for n in ("source.zip", "out.zip"))
            with zipfile.ZipFile(source, "w") as archive:
                archive.writestr("module.prop", "launcherVersionCode=801031383\n")
                archive.writestr("system/product/priv-app/HyperOSLauncher/HyperOSLauncher.apk", b"stripped")
            with self.assertRaises(ValueError):
                repack("hos4", source, output)
