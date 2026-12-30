# Launcher persistence (experimental)

This fork adds an opt-in snapshot and restore service for **HyperOS 4, owner user 0**. It targets the CN launcher mounted at `/product/priv-app/HyperOSLauncher/HyperOSLauncher.apk`; it never copies or modifies stock POCO launcher data.

## Build

Use an **unmodified, complete** upstream HOS4 8.01.03.1383-r2 release ZIP, not the reduced archive or GitHub source ZIP:

```sh
python3 tools/repack_release.py --branch hos4 --source /path/to/POCOCNLauncher-HOS4_8.01.03.1383-r2.zip
```

Output: `releases/POCOCNLauncher-HOS4_8.01.03.1383-r2-persist1.zip`. The module ID is unchanged; launcher APK and other donor files are copied as-is using the upstream repacker's existing exclusions. No new proprietary binary is included in this branch. OTA updates and automatic publishing are intentionally disabled for development builds until a fork-owned release/feed is configured.

## Storage and lifecycle

| Location | Purpose |
| --- | --- |
| `/data/adb/poco_cn_launcher_persist/` | Root-only opt-in marker and operation locks; no user data |
| `/data/misc_ce/0/poco_cn_launcher_persist/` | Root-only credential-encrypted snapshots and metadata |
| `/data/misc_de/0/poco_cn_launcher_persist/` | Root-only device-encrypted matching snapshots |
| `/data/user/0/com.miui.home/` and `/data/user_de/0/com.miui.home/` | Normal live data; managed by Android |

The service waits for boot completion and owner unlock, then attempts a non-disruptive snapshot every five minutes. It copies only the selected directories: `databases`, `shared_prefs`, `files`, `no_backup`, `app_flutter` (when present), excluding caches, symlinks, pipes, sockets and special files. It compares source manifests before/after the copy and checks the copied SHA-256 manifests before publishing. Three distinct successful snapshots are retained; unchanged data is skipped. A live snapshot is *best-effort*, not an atomic database transaction. Manual backup stops the launcher first, and is recommended immediately before disabling/updating/uninstalling.

Identity consists of launcher version code, UID, Package Manager first-install timestamp and both app-root device/inode pairs. When an enabled module sees a changed registration with the same version, it attempts recovery after owner unlock. A version mismatch pauses automatic snapshots instead of restoring incompatible data. Normal reboots with intact data do not replace the current layout. A reset within the same registration is not reliably detectable; manual restore is available. A disabled/removed module cannot capture new data or run recovery, but its independent snapshots remain.

During restore, the script force-stops the launcher, saves a separate recovery copy, verifies the chosen snapshot, stages data inside the existing app directories, applies the current UID/GID, renames selected directories and runs restorecon. It verifies the resulting directory label against the app root and attempts rollback on handled errors; the recovery copy remains. CE and DE replacement are not atomic across power loss. Stage directories named `.poco-persist-*` may remain after interruption; inspect them and the recovery copy before retrying. Recovery copies are never pruned automatically. All snapshots remain on the same device and will be lost in a factory reset.

No live bind mounts or symbolic links are installed. Even a correct bind mount can expose persistent data to Android's package deletion/clear-data and has unverified mount-namespace, FBE and SELinux behavior on HyperOS 4. Treat a future live mount as a separate hardware-tested experiment, not a default.

## Use on an unlocked phone

In the KernelSU WebUI, select **Enable** to opt in and make the first snapshot. Use **Backup now** before disabling the module. After reboot on stock launcher, re-enable the module and reboot again. When CN launcher is registered and owner user is unlocked, the service can restore a detected new registration. If needed, use **Restore latest**.

CLI (root shell):

```sh
P=/data/adb/modules/poco_cn_launcher/persist.sh
sh "$P" status
sh "$P" enable
sh "$P" backup
sh "$P" restore
sh "$P" restore snap-<timestamp>-<pid> # select a specific listed generation; replace placeholders
sh "$P" disable
```

Manual restore replaces selected directories, not stock layout or system-managed widgets, app-widget IDs, external data, Android Keystore keys, package-manager metadata or other users' data. Widget rebinding may be required. If persistence reports a package/version/context mismatch, do not force restoration; investigate. Disabling persistence keeps the saved copies. Removing the module does not remove the private storage. If a lock is orphaned after a killed operation, reboot rather than deleting an active lock.

## Hardware validation checklist (not yet performed)

1. Back up the phone with a trusted method. Install the full repacked ZIP on a POCO F7 / Onyx with permanent KernelSU root, Hybrid-Mount and the compatible ROM. Reboot, unlock and verify CN launcher and Recents.
2. Create a distinctive folder, rearrange icons and modify a launcher preference. Enable persistence; confirm both encrypted stores exist, owned by root with mode 0700. Check `sh "$P" status` and `logcat -s POCOCNLauncher`.
3. Move another icon and wait at least five minutes after unlock. Confirm a changed snapshot was published. Reboot with the module enabled: the new layout should remain.
4. Use Backup now, disable module and reboot. Confirm stock POCO launcher works and independent snapshots survive. Re-enable and reboot. Check identity and actual home layout, folders and preferences. If no auto recovery occurs, use Restore latest and collect logs.
5. Test manual restore: change icon positions, restore the prior snapshot, verify permissions/labels and widgets. Check that the pre-restore recovery snapshot exists.
6. Test version mismatch, partially inaccessible storage, locked boot, interrupted backup, and interrupted restore on a spare/test device; the old snapshot should remain and automatic recovery should refuse mismatches. Test removal/reinstall only after a manual backup.

Host tests exercise mocked Android commands and real fixture file copies, not KernelSU, Android FBE, SELinux enforcement, HyperOS launcher behavior or real package scanning.
