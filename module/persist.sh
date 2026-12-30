#!/system/bin/sh
# Optional owner-user persistence; never mount over Android-managed app data.
# Data stays in the matching Android CE/DE encryption class.
set -o pipefail
umask 077
PKG=com.miui.home
MODDIR=${0%/*}
STATE=/data/adb/poco_cn_launcher_persist
CE=/data/misc_ce/0/poco_cn_launcher_persist
DE=/data/misc_de/0/poco_cn_launcher_persist
APP_CE=/data/user/0/$PKG
APP_DE=/data/user_de/0/$PKG
DIRS="databases shared_prefs files no_backup app_flutter"
TAG=POCOCNLauncher
RESTART=0
WORK=
LOCK=
report() { printf '%s\n' "$*"; log -t "$TAG" "Persistence: $*" 2>/dev/null || :; }
fail() { report "$*"; return 1; }
active() { [ ! -e "$MODDIR/disable" ] && [ ! -e "$MODDIR/remove" ] && [ -f "$MODDIR/module.prop" ]; }
private_dir() {
  [ ! -L "$1" ] || return 1
  mkdir -p "$1" || return 1
  [ "$(stat -c %u "$1")" = 0 ] && chmod 0700 "$1"
}
unlocked() {
  [ "$(getprop ro.crypto.type)" = file ] &&
  [ "$(am get-started-user-state 0 2>/dev/null)" = RUNNING_UNLOCKED ] &&
  [ -d /data/misc_ce/0 ] && [ -d /data/misc_de/0 ]
}
prepare() {
  unlocked || { fail "User 0 must be unlocked on a file-encrypted device."; return 1; }
  private_dir "$CE" && private_dir "$DE" || { fail "Cannot create private encrypted storage."; return 1; }
}
package_info() {
  active && grep -q '^version=HOS4_' "$MODDIR/module.prop" || return 1
  pm path --user 0 "$PKG" 2>/dev/null | grep -Eq '^package:(/system)?/product/priv-app/HyperOSLauncher/HyperOSLauncher\.apk$' || {
    fail "Expected mounted CN launcher not registered."; return 1;
  }
  uid=$(pm list packages -U --user 0 "$PKG" | sed -n 's/^package:com\.miui\.home uid:\([0-9][0-9]*\)$/\1/p')
  info=$(dumpsys package "$PKG" 2>/dev/null) || return 1
  ver=$(printf '%s\n' "$info" | sed -n 's/^[[:space:]]*versionCode=\([0-9][0-9]*\).*/\1/p' | head -n1)
  installed=$(printf '%s\n' "$info" | sed -n 's/^[[:space:]]*firstInstallTime=//p' | head -n1)
  case "$uid" in ''|*[!0-9]*) return 1;; esac
  case "$ver" in ''|*[!0-9]*) return 1;; esac
  [ -n "$installed" ] || { fail "Cannot determine installation identity."; return 1; }
  ID="$ver|$uid|$installed"
  for app in "$APP_CE" "$APP_DE"; do
    [ -d "$app" ] && [ ! -L "$app" ] && [ "$(stat -c %u "$app")" = "$uid" ] || {
      fail "Unexpected app data directory or owner: $app"; return 1;
    }
  done
  ce_inode=$(stat -c %d:%i "$APP_CE") && de_inode=$(stat -c %d:%i "$APP_DE") || return 1
  ID="$ID|$ce_inode|$de_inode"
}
# Do not follow app-provided symlinks or copy sockets, devices or pipes.
safe_tree() {
  [ -d "$1" ] && [ ! -L "$1" ] || return 1
  bad=$(find "$1" ! -type d ! -type f -print -quit) || return 1
  [ -z "$bad" ]
}
# Includes directory entries, empty directories and file contents; WAL/SHM files
# are included with their databases. This is a best-effort stability check, not
# a transactional SQLite snapshot when the app is running.
manifest() (
  cd "$1" || exit 1
  for d in $DIRS; do
    [ -e "$d" ] || [ -L "$d" ] || continue
    safe_tree "$d" || exit 1
    find "$d" -type d -print | sort || exit 1
    find "$d" -type f -exec sha256sum {} + | sort || exit 1
  done
)
copy_selected() {
  for d in $DIRS; do
    [ -e "$1/$d" ] || [ -L "$1/$d" ] || continue
    safe_tree "$1/$d" && cp -RPp "$1/$d" "$2/$d" && safe_tree "$2/$d" || return 1
  done
}
pair_manifest() {
  manifest "$1" > "$3/ce.manifest" && manifest "$2" > "$3/de.manifest"
}
same_pair() { cmp -s "$1/ce.manifest" "$2/ce.manifest" && cmp -s "$1/de.manifest" "$2/de.manifest"; }
valid_slot() {
  case "$1" in snap-*|recovery-*) ;; *) return 1;; esac
  case "$1" in *[!a-zA-Z0-9-]*) return 1;; esac
  [ -d "$CE/$1/data" ] && [ -d "$DE/$1/data" ] && [ -f "$CE/$1/identity" ]
}
latest() { SLOT=$(cat "$CE/latest" 2>/dev/null); case "$SLOT" in snap-*) valid_slot "$SLOT";; *) return 1;; esac; }
atomic_line() { printf '%s\n' "$2" > "$1.tmp" && mv -f "$1.tmp" "$1"; }
cleanup() {
  if [ -n "$WORK" ]; then rm -rf "$CE/$WORK" "$DE/$WORK"; fi
  [ -z "$LOCK" ] || rmdir "$LOCK" 2>/dev/null || :
  if [ "$RESTART" = 1 ]; then
    am start --user 0 -a android.intent.action.MAIN -c android.intent.category.HOME -p "$PKG" >/dev/null 2>&1 || :
  fi
}
lock() {
  boot=$(cat /proc/sys/kernel/random/boot_id) || return 1
  case "$boot" in ''|*[!a-fA-F0-9-]*) return 1;; esac
  lockdir="$STATE/lock-$boot"
  mkdir "$lockdir" 2>/dev/null || { fail "Persistence operation already running (or interrupted this boot)."; return 1; }
  LOCK=$lockdir
  trap cleanup EXIT
  trap 'exit 1' HUP INT TERM
}
running() {
  processes=$(ps -A -o NAME 2>/dev/null) || return 0
  printf '%s\n' "$processes" | grep -Eq '^com\.miui\.home(:[^[:space:]]+)?$'
}
stop_home() {
  # Avoid forcibly starting an inactive/secondary HOME after the operation.
  if [ "$(cmd role get-role-holders --user 0 android.app.role.HOME 2>/dev/null)" = "$PKG" ]; then RESTART=1; fi
  am force-stop --user 0 "$PKG" >/dev/null 2>&1 || return 1
  sleep 1
  ps -A -o NAME >/dev/null 2>&1 || return 1
  if running; then fail "Launcher restarted; no live data changed."; return 1; fi
}
# Publish only after verified CE and DE copies exist. An interruption before
# publishing leaves the last pointer untouched. No app data is deleted here.
snapshot() {
  kind=$1
  stamp=$(date +%s)-$$
  WORK=tmp-$stamp
  mkdir "$CE/$WORK" "$DE/$WORK" || return 1
  mkdir "$CE/$WORK/data" "$DE/$WORK/data" "$CE/$WORK/before" "$CE/$WORK/after" || return 1
  pair_manifest "$APP_CE" "$APP_DE" "$CE/$WORK/before" || return 1
  if [ "$kind" != recovery ] && ! grep -qE '^[a-fA-F0-9]{64} ' "$CE/$WORK/before/"*.manifest; then
    fail "No files found in selected data directories; old backup retained."; return 1
  fi
  copy_selected "$APP_CE" "$CE/$WORK/data" && copy_selected "$APP_DE" "$DE/$WORK/data" || return 1
  pair_manifest "$APP_CE" "$APP_DE" "$CE/$WORK/after" &&
  pair_manifest "$CE/$WORK/data" "$DE/$WORK/data" "$CE/$WORK" &&
  same_pair "$CE/$WORK/before" "$CE/$WORK/after" &&
  same_pair "$CE/$WORK/before" "$CE/$WORK" || { fail "Data changed while copying; retry later."; return 1; }
  starting_id=$ID
  package_info && [ "$ID" = "$starting_id" ] || { fail "Package registration changed; snapshot discarded."; return 1; }
  if [ "$kind" = auto ] && latest && [ "$(cat "$CE/$SLOT/identity")" = "$ID" ] && same_pair "$CE/$WORK" "$CE/$SLOT"; then
    report "Backup already current."; return 0
  fi
  rm -rf "$CE/$WORK/before" "$CE/$WORK/after"
  printf '%s\n' "$ID" > "$CE/$WORK/identity" || return 1
  new="$kind-$stamp"
  [ "$kind" = recovery ] || new="snap-$stamp"
  sync
  mv "$DE/$WORK" "$DE/$new" && mv "$CE/$WORK" "$CE/$new" || return 1
  WORK=
  sync
  if [ "$kind" != recovery ]; then
    atomic_line "$CE/active_identity" "$ID" || return 1
    atomic_line "$CE/latest" "$new" || return 1
    sync
    # Retain three generations; recovery copies are never auto-pruned.
    count=0
    for old in $(ls -1 "$CE" | grep '^snap-[0-9][0-9]*-[0-9][0-9]*$' | sort -t- -k2,2nr -k3,3nr); do
      valid_slot "$old" || continue
      count=$((count+1))
      [ "$count" -le 3 ] || [ "$old" = "$new" ] || rm -rf "$CE/$old" "$DE/$old"
    done
  fi
  report "Saved $new."
}
# Restore via staged copies inside Android's original CE/DE app directories.
# The pre-restore copy is independent; rollback uses original renamed dirs.
restore_slot() {
  source_slot=$1
  valid_slot "$source_slot" || { fail "No valid snapshot."; return 1; }
  saved_id=$(cat "$CE/$source_slot/identity")
  [ "${saved_id%%|*}" = "$ver" ] || { fail "Launcher version mismatch; restore refused."; return 1; }
  stop_home || return 1
  snapshot recovery || { fail "Cannot create pre-restore recovery copy."; return 1; }
  WORK=verify-$(date +%s)-$$
  mkdir "$CE/$WORK" || return 1
  pair_manifest "$CE/$source_slot/data" "$DE/$source_slot/data" "$CE/$WORK" &&
  same_pair "$CE/$WORK" "$CE/$source_slot" || { fail "Backup failed integrity check."; return 1; }
  stage=.poco-persist-$$
  for domain in ce de; do
    if [ "$domain" = ce ]; then app=$APP_CE; src=$CE; else app=$APP_DE; src=$DE; fi
    mkdir "$app/$stage" "$app/$stage/new" "$app/$stage/old" || return 1
    copy_selected "$src/$source_slot/data" "$app/$stage/new" || return 1
    owner=$(stat -c %u:%g "$app") || return 1
    chown -R "$owner" "$app/$stage/new" || return 1
  done
  # Mark each successful move. On a failure, reverse completed moves.
  changed=""
  ok=1
  for domain in ce de; do
    if [ "$domain" = ce ]; then app=$APP_CE; else app=$APP_DE; fi
    for d in $DIRS; do
      if running; then ok=0; break; fi
      [ -e "$app/$stage/new/$d" ] || [ -e "$app/$d" ] || continue
      if [ -e "$app/$d" ]; then
        mv "$app/$d" "$app/$stage/old/$d" || { ok=0; break; }
      fi
      changed="$domain/$d $changed"
      if [ -e "$app/$stage/new/$d" ]; then
        mv "$app/$stage/new/$d" "$app/$d" && restorecon -RF "$app/$d" || { ok=0; break; }
        expected=$(ls -Zd "$app" | awk '{for(i=1;i<=NF;i++) if ($i ~ /^u:object_r:/) {print $i; exit}}')
        actual=$(ls -Zd "$app/$d" | awk '{for(i=1;i<=NF;i++) if ($i ~ /^u:object_r:/) {print $i; exit}}')
        [ -n "$expected" ] && [ "$actual" = "$expected" ] || { ok=0; break; }
      fi
    done
    [ "$ok" = 1 ] || break
  done
  original_id=$ID
  if [ "$ok" = 1 ] && ! running && package_info && [ "$ID" = "$original_id" ] && atomic_line "$CE/active_identity" "$ID"; then
    sync
    rm -rf "$APP_CE/$stage" "$APP_DE/$stage"
    report "Restored $source_slot. Widgets may need rebinding."; return 0
  fi
  if ! stop_home; then
    RESTART=0
    fail "Cannot stop launcher for rollback. Staging and recovery snapshot retained."
    return 1
  fi
  rollback_ok=1
  for item in $changed; do
    d=${item#*/}; domain=${item%%/*}
    if [ "$domain" = ce ]; then app=$APP_CE; else app=$APP_DE; fi
    if [ -e "$app/$d" ]; then mv "$app/$d" "$app/$stage/failed-$d" || { rollback_ok=0; continue; }; fi
    if [ -e "$app/$stage/old/$d" ]; then mv "$app/$stage/old/$d" "$app/$d" && restorecon -RF "$app/$d" || rollback_ok=0; fi
  done
  if [ "$rollback_ok" != 1 ]; then
    RESTART=0
    fail "Restore and rollback failed. Staging and recovery snapshot retained."
  else
    fail "Restore interrupted; rollback attempted. Recovery snapshot and staging directories retained."
  fi
}
auto() {
  [ -f "$STATE/enabled" ] || return 0
  if [ -e "$CE/latest" ] && ! latest; then fail "Invalid latest snapshot pointer; automatic operations paused."; return 1; fi
  if latest; then
    old=$(cat "$CE/$SLOT/identity")
    accepted=$(cat "$CE/active_identity" 2>/dev/null)
    if [ "$accepted" != "$ID" ]; then
      [ "${old%%|*}" = "$ver" ] || { fail "Version changed. Automatic backup paused; use Backup now to accept the new version."; return 1; }
      restore_slot "$SLOT" || return 1
      return 0
    fi
  fi
  if latest; then
    # Detect an empty selection without treating it as a new backup.
    # Refuse to overwrite snapshots if the database directory disappeared.
    for domain in ce de; do
      if [ "$domain" = ce ]; then app=$APP_CE; src=$CE; else app=$APP_DE; src=$DE; fi
      if [ -d "$src/$SLOT/data/databases" ] && [ ! -d "$app/databases" ]; then
        fail "Database directory disappeared. Automatic backup paused; restore manually."
        return 1
      fi
    done
  fi
  snapshot auto
}
status() {
  if ! grep -q '^version=HOS4_' "$MODDIR/module.prop" 2>/dev/null; then echo "Persistence is only supported on HyperOS 4."; return 0; fi
  if [ -f "$STATE/enabled" ]; then echo "Automatic snapshots: enabled"; else echo "Automatic snapshots: disabled"; fi
  if unlocked && latest; then
    echo "Latest: $SLOT"
    echo "Launcher identity: $(cat "$CE/$SLOT/identity")"
    echo "Stored snapshots:"
    ls -1 "$CE" | grep -E '^(snap|recovery)-[0-9]+-[0-9]+$' | sort -r || :
  else
    echo "No accessible snapshot (unlock the phone first)."
  fi
}
[ "$(id -u)" = 0 ] || { echo "Root required."; exit 1; }
case "${1:-status}" in
  status) status; exit 0;;
  worker)
    while active; do
      if [ -f "$STATE/enabled" ] && unlocked && [ "$(getprop sys.boot_completed)" = 1 ]; then
        /system/bin/sh "$0" auto
        sleep 300
      else
        sleep 30
      fi
    done
    exit 0;;
  enable|disable|backup|restore|auto) ;;
  *) echo "Usage: persist.sh {status|enable|disable|backup|restore [snapshot]|auto}"; exit 2;;
esac
private_dir "$STATE" && lock || exit 1
case "$1" in
  disable) rm -f "$STATE/enabled"; report "Automatic snapshots disabled; saved data retained."; exit 0;;
  auto) [ -f "$STATE/enabled" ] || exit 0;;
esac
prepare && package_info || exit 1
case "$1" in
  enable)
    if [ -e "$CE/latest" ] && ! latest; then fail "Invalid latest snapshot pointer; inspect backups first."; exit 1; fi
    if latest; then
      [ "$(cat "$CE/active_identity" 2>/dev/null)" = "$ID" ] || { fail "Existing snapshot belongs to a different registration. Restore or back up manually first."; exit 1; }
    else
      stop_home && snapshot manual || exit 1
    fi
    touch "$STATE/enabled" && report "Automatic snapshots enabled.";;
  backup) stop_home && snapshot manual;;
  restore)
    if [ -n "${2:-}" ]; then slot=$2; else latest || exit 1; slot=$SLOT; fi
    restore_slot "$slot";;
  auto) auto;;
esac
