"""Host-only lifecycle tests with mocked Android commands; no real device writes."""
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class PersistenceTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.data = self.root / "data"
        self.mod = self.root / "module"
        self.mod.mkdir()
        (self.mod / "module.prop").write_text("version=HOS4_test\n")
        self.script = self.mod / "persist.sh"
        self.script.write_text((ROOT / "module/persist.sh").read_text().replace("/data/", f"{self.data}/"))
        self.ce = self.data / "user/0/com.miui.home"
        self.de = self.data / "user_de/0/com.miui.home"
        self.store = self.data / "misc_ce/0/poco_cn_launcher_persist"
        self.de_store = self.data / "misc_de/0/poco_cn_launcher_persist"
        self.state = self.data / "adb/poco_cn_launcher_persist"
        for d in [self.ce / "databases", self.de / "shared_prefs", self.store.parent, self.de_store.parent]:
            d.mkdir(parents=True, exist_ok=True)
        self.layout = self.ce / "databases/layout.db"
        self.layout.write_text("layout A")
        self.pref = self.de / "shared_prefs/settings.xml"
        self.pref.write_text("prefs A")
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.env = dict(os.environ, PATH=f"{self.bin}:{os.environ['PATH']}", MOCK_ROOT=str(self.root), VERSION="801031383", INSTALLED="2026-12-30 12:00:00")
        mocks = {
            "id": 'echo 0',
            "stat": 'case "$2" in %u) echo 0;; %u:%g) echo "0:0";; *) /usr/bin/stat "$@";; esac',
            "chown": 'exit 0',
            "getprop": 'case "$1" in ro.crypto.type) echo file;; sys.boot_completed) echo 1;; esac',
            "am": 'case "$1" in get-started-user-state) echo "${USER_STATE:-RUNNING_UNLOCKED}";; esac',
            "pm": 'case "$1" in path) echo package:/product/priv-app/HyperOSLauncher/HyperOSLauncher.apk;; list) echo "package:com.miui.home uid:0";; esac',
            "dumpsys": 'printf "versionCode=%s\\nfirstInstallTime=%s\\n" "$VERSION" "$INSTALLED"',
            "cmd": 'echo com.miui.home',
            "ps": 'echo NAME',
            "restorecon": 'if [ -f "$MOCK_ROOT/fail-label" ]; then rm "$MOCK_ROOT/fail-label"; exit 1; fi',
            "ls": 'if [ "$1" = -Zd ]; then echo "u:object_r:app_data_file:s0:c1,c2 $2"; else /bin/ls "$@"; fi',
            "log": 'exit 0',
            "sleep": 'exit 0',
            "sync": 'exit 0',
        }
        for name, body in mocks.items():
            f = self.bin / name
            f.write_text("#!/bin/sh\n" + body + "\n")
            f.chmod(0o755)

    def run_script(self, *args, ok=True, **overrides):
        result = subprocess.run(["bash", str(self.script), *args], env={**self.env, **overrides}, capture_output=True, text=True)
        self.assertEqual(result.returncode == 0, ok, result.stdout + result.stderr)
        return result.stdout

    def latest(self):
        return (self.store / "latest").read_text().strip()

    def test_enable_backup_restore_and_disable(self):
        self.run_script("enable")
        first = self.latest()
        self.run_script("auto")
        self.assertEqual(self.latest(), first)
        self.layout.write_text("layout B")
        self.pref.write_text("prefs B")
        self.run_script("backup")
        second = self.latest()
        self.assertNotEqual(first, second)
        self.run_script("restore", first)
        self.assertEqual(self.layout.read_text(), "layout A")
        self.assertEqual(self.pref.read_text(), "prefs A")
        self.assertTrue(list(self.store.glob("recovery-*")))
        self.run_script("disable")
        self.assertFalse((self.state / "enabled").exists())
        self.assertTrue((self.store / second).exists())

    def test_reinstall_same_version(self):
        self.run_script("enable")
        self.layout.write_text("default layout")
        self.pref.write_text("default prefs")
        self.run_script("auto", INSTALLED="2026-12-30 15:00:00")
        self.assertEqual(self.layout.read_text(), "layout A")
        self.assertEqual(self.pref.read_text(), "prefs A")

    def test_version_mismatch_and_locked_user(self):
        self.run_script("enable")
        first = self.latest()
        self.layout.write_text("new version layout")
        self.run_script("auto", ok=False, VERSION="801031400")
        self.run_script("restore", ok=False, VERSION="801031400")
        self.run_script("backup", ok=False, USER_STATE="RUNNING_LOCKED")
        self.assertEqual(self.latest(), first)
        self.assertEqual(self.layout.read_text(), "new version layout")

    def test_symlink_rejected_and_disabled_module(self):
        self.run_script("enable")
        first = self.latest()
        (self.ce / "databases/unsafe").symlink_to("/etc/passwd")
        self.run_script("backup", ok=False)
        self.assertEqual(self.latest(), first)
        (self.mod / "disable").touch()
        self.run_script("backup", ok=False)

    def test_integrity_failure_and_rollback(self):
        self.run_script("enable")
        first = self.latest()
        self.layout.write_text("current layout")
        self.pref.write_text("current prefs")
        (self.root / "fail-label").touch()
        self.run_script("restore", ok=False)
        self.assertEqual(self.layout.read_text(), "current layout")
        self.assertEqual(self.pref.read_text(), "current prefs")
        (self.store / first / "data/databases/layout.db").write_text("corrupt")
        self.run_script("restore", ok=False)
        self.assertEqual(self.layout.read_text(), "current layout")


if __name__ == "__main__":
    unittest.main()
