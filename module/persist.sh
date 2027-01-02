#!/system/bin/sh
# Optional owner-user persistence; never mount over Android-managed app data.
# Onyx HOS4 layout and preferences reside in device-encrypted storage.
set -o pipefail
umask 077
PKG=com.miui.home
MODDIR=${0%/*}
STATE=/data/adb/poco_cn_launcher_persist
DE_BASE=/data/misc_de/0/poco_cn_launcher_persist
DE=$DE_BASE/de-v2
APP=/data/user_de/0/$PKG
DIRS="databases shared_prefs files/maml"
ENABLED=$STATE/enabled-de-v2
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
de_ready() {
  [ "$(getprop ro.crypto.type)" = file ] &&
  [ -d /data/misc_de/0 ]
}
prepare() {
  de_ready || { fail "Device-encrypted user 0 storage unavailable."; return 1; }
  private_dir "$DE_BASE" && private_dir "$DE" || { fail "Cannot create private DE storage."; return 1; }
}
package_info() {
  active || return 1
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
  [ -d "$APP" ] && [ ! -L "$APP" ] && [ "$(stat -c %u "$APP")" = "$uid" ] || {
    fail "Unexpected DE app data directory or owner: $APP"; return 1;
  }
  de_inode=$(stat -c %d:%i "$APP") || return 1
  ID="$ID|$de_inode"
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
    [ "$d" != files/maml ] || [ ! -L files ] || exit 1
    [ -e "$d" ] || [ -L "$d" ] || continue
    safe_tree "$d" || exit 1
    find "$d" -type d -print | sort || exit 1
    find "$d" -type f -exec sha256sum {} + | sort || exit 1
  done
)
copy_selected() {
  for d in $DIRS; do
    if [ "$d" = files/maml ]; then
      [ ! -L "$1/files" ] && [ ! -L "$2/files" ] || return 1
    fi
    [ -e "$1/$d" ] || [ -L "$1/$d" ] || continue
    mkdir -p "$(dirname "$2/$d")" || return 1
    safe_tree "$1/$d" && cp -RPp "$1/$d" "$2/$d" && safe_tree "$2/$d" || return 1
  done
}
has_layout() {
  for db in "$1"/databases/launcher*.db; do
    [ -f "$db" ] && [ ! -L "$db" ] && [ -s "$db" ] && return 0
  done
  return 1
}
same_manifest() { cmp -s "$1" "$2"; }
valid_slot() {
  case "$1" in snap-*|recovery-*) ;; *) return 1;; esac
  case "$1" in *[!a-zA-Z0-9-]*) return 1;; esac
  [ -d "$DE/$1/data" ] && [ -f "$DE/$1/identity" ] && [ -f "$DE/$1/manifest" ]
}
latest() { SLOT=$(cat "$DE/latest" 2>/dev/null); case "$SLOT" in snap-*) valid_slot "$SLOT";; *) return 1;; esac; }
atomic_line() { printf '%s\n' "$2" > "$1.tmp" && mv -f "$1.tmp" "$1"; }
cleanup() {
  if [ -n "$WORK" ]; then rm -rf "$DE/$WORK"; fi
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
  if [ "$(getprop sys.boot_completed)" = 1 ] && [ "$(cmd role get-role-holders --user 0 android.app.role.HOME 2>/dev/null)" = "$PKG" ]; then RESTART=1; fi
  am force-stop --user 0 "$PKG" >/dev/null 2>&1 || return 1
  sleep 1
  ps -A -o NAME >/dev/null 2>&1 || return 1
  if running; then
    [ "${1:-}" = allow-live ] && return 1
    fail "Launcher restarted; no live data changed."
    return 1
  fi
}
manual_snapshot() {
  if stop_home allow-live; then
    snapshot manual
  else
    report "Launcher remained active; trying a consistency-checked live snapshot."
    snapshot manual
  fi
}
# Publish only after verified copies exist; the previous pointer survives failure.
snapshot() {
  kind=$1
  stamp=$(date +%s)-$$
  WORK=tmp-$stamp
  mkdir "$DE/$WORK" "$DE/$WORK/data" || return 1
  if [ "$kind" != recovery ] && ! has_layout "$APP"; then
    fail "No nonempty launcher layout database; old backup retained."; return 1
  fi
  manifest "$APP" > "$DE/$WORK/before" &&
  copy_selected "$APP" "$DE/$WORK/data" &&
  manifest "$APP" > "$DE/$WORK/after" &&
  manifest "$DE/$WORK/data" > "$DE/$WORK/manifest" &&
  same_manifest "$DE/$WORK/before" "$DE/$WORK/after" &&
  same_manifest "$DE/$WORK/before" "$DE/$WORK/manifest" || {
    fail "Selected data changed while copying or could not be read; retry later."; return 1;
  }
  starting_id=$ID
  package_info && [ "$ID" = "$starting_id" ] || { fail "Package registration changed; snapshot discarded."; return 1; }
  if [ "$kind" = auto ] && latest && [ "$(cat "$DE/$SLOT/identity")" = "$ID" ] &&
     same_manifest "$DE/$WORK/manifest" "$DE/$SLOT/manifest"; then
    report "Backup already current."; return 0
  fi
  rm -f "$DE/$WORK/before" "$DE/$WORK/after"
  printf '%s\n' "$ID" > "$DE/$WORK/identity" || return 1
  new="$kind-$stamp"
  [ "$kind" = recovery ] || new="snap-$stamp"
  sync
  mv "$DE/$WORK" "$DE/$new" || return 1
  WORK=
  sync
  if [ "$kind" != recovery ]; then
    atomic_line "$DE/active_identity" "$ID" && atomic_line "$DE/latest" "$new" || return 1
    sync
    count=0
    for old in $(ls -1 "$DE" | grep '^snap-[0-9][0-9]*-[0-9][0-9]*$' | sort -t- -k2,2nr -k3,3nr); do
      valid_slot "$old" || continue
      count=$((count+1))
      [ "$count" -le 3 ] || [ "$old" = "$new" ] || rm -rf "$DE/$old"
    done
  fi
  report "Saved $new."
}
label_matches() {
  expected=$(ls -Zd "$APP" | awk '{for(i=1;i<=NF;i++) if ($i ~ /^u:object_r:/) {print $i; exit}}')
  actual=$(ls -Zd "$1" | awk '{for(i=1;i<=NF;i++) if ($i ~ /^u:object_r:/) {print $i; exit}}')
  [ -n "$expected" ] && [ "$actual" = "$expected" ]
}
restore_slot() {
  source_slot=$1
  valid_slot "$source_slot" && has_layout "$DE/$source_slot/data" || { fail "No valid layout snapshot."; return 1; }
  saved_id=$(cat "$DE/$source_slot/identity")
  [ "${saved_id%%|*}" = "$ver" ] || { fail "Launcher version mismatch; restore refused."; return 1; }
  stop_home || return 1
  snapshot recovery || { fail "Cannot create pre-restore recovery copy."; return 1; }
  WORK=verify-$(date +%s)-$$
  mkdir "$DE/$WORK" || return 1
  manifest "$DE/$source_slot/data" > "$DE/$WORK/manifest" &&
  same_manifest "$DE/$WORK/manifest" "$DE/$source_slot/manifest" || { fail "Backup failed integrity check."; return 1; }
  stage=.poco-persist-$$
  mkdir "$APP/$stage" "$APP/$stage/new" "$APP/$stage/old" "$APP/$stage/old/files" "$APP/$stage/failed" "$APP/$stage/failed/files" || return 1
  copy_selected "$DE/$source_slot/data" "$APP/$stage/new" || return 1
  owner=$(stat -c %u:%g "$APP") || return 1
  chown -R "$owner" "$APP/$stage/new" || return 1
  [ ! -L "$APP/files" ] || return 1
  if [ -d "$APP/$stage/new/files/maml" ] && [ ! -d "$APP/files" ]; then
    mkdir -m 0771 "$APP/files" && chown "$owner" "$APP/files" &&
      restorecon -RF "$APP/files" && label_matches "$APP/files" || return 1
  fi
  changed=""
  ok=1
  # Never replace the parent files/ directory: debug_log and other unknown files stay live.
  for d in $DIRS; do
    if running; then ok=0; break; fi
    [ -e "$APP/$stage/new/$d" ] || [ -e "$APP/$d" ] || continue
    if [ -e "$APP/$d" ]; then
      mv "$APP/$d" "$APP/$stage/old/$d" || { ok=0; break; }
    fi
    changed="$d $changed"
    if [ -e "$APP/$stage/new/$d" ]; then
      mv "$APP/$stage/new/$d" "$APP/$d" && restorecon -RF "$APP/$d" &&
        label_matches "$APP/$d" || { ok=0; break; }
    fi
  done
  original_id=$ID
  if [ "$ok" = 1 ] && ! running && package_info && [ "$ID" = "$original_id" ] &&
     atomic_line "$DE/active_identity" "$ID"; then
    sync
    rm -rf "$APP/$stage"
    report "Restored $source_slot. Widgets may need rebinding."; return 0
  fi
  if ! stop_home; then
    RESTART=0
    fail "Cannot stop launcher for rollback. Staging and recovery snapshot retained."
    return 1
  fi
  rollback_ok=1
  for d in $changed; do
    if [ -e "$APP/$d" ]; then mv "$APP/$d" "$APP/$stage/failed/$d" || { rollback_ok=0; continue; }; fi
    if [ -e "$APP/$stage/old/$d" ]; then mv "$APP/$stage/old/$d" "$APP/$d" && restorecon -RF "$APP/$d" || rollback_ok=0; fi
  done
  if [ "$rollback_ok" != 1 ]; then
    RESTART=0
    fail "Restore and rollback failed. Staging and recovery snapshot retained."
  else
    fail "Restore interrupted; rollback attempted. Recovery snapshot and staging retained."
  fi
}
auto() {
  [ -f "$ENABLED" ] || return 0
  if [ -e "$DE/latest" ] && ! latest; then fail "Invalid latest snapshot pointer; automatic operations paused."; return 1; fi
  if latest; then
    old=$(cat "$DE/$SLOT/identity")
    accepted=$(cat "$DE/active_identity" 2>/dev/null)
    if [ "$accepted" != "$ID" ] || ! has_layout "$APP"; then
      [ "${old%%|*}" = "$ver" ] || { fail "Version changed. Automatic backup paused; use Backup now to accept the new version."; return 1; }
      restore_slot "$SLOT" || return 1
      return 0
    fi
  else
    # Enable creates a verified first backup. Never seed silently at boot if the pointer is gone.
    fail "No DE snapshot pointer; use Backup now."; return 1
  fi
  [ "$OP" != boot-recover ] || return 0
  snapshot auto
}
status() {
  if ! active; then echo "POCOCNLauncher module is not active."; return 0; fi
  if [ -f "$ENABLED" ]; then echo "Automatic snapshots: enabled"; else echo "Automatic snapshots: disabled"; fi
  if de_ready && latest; then
    echo "Latest: $SLOT"
    echo "Launcher identity: $(cat "$DE/$SLOT/identity")"
    echo "Stored snapshots:"
    ls -1 "$DE" | grep -E '^(snap|recovery)-[0-9]+-[0-9]+$' | sort -r || :
  else
    echo "No current DE-v2 snapshot. Legacy paired snapshots, if any, are left untouched."
  fi
}
[ "$(id -u)" = 0 ] || { echo "Root required."; exit 1; }
OP=${1:-status}
case "$OP" in
  status) status; exit 0;;
  worker)
    while active; do
      if [ -f "$ENABLED" ] && de_ready && [ "$(getprop sys.boot_completed)" = 1 ]; then
        /system/bin/sh "$0" auto
        sleep 300
      else
        sleep 30
      fi
    done
    exit 0;;
  enable|disable|backup|restore|auto|boot-recover) ;;
  *) echo "Usage: persist.sh {status|enable|disable|backup|restore [snapshot]|auto}"; exit 2;;
esac
private_dir "$STATE" && lock || exit 1
case "$1" in
  disable) rm -f "$ENABLED"; report "Automatic snapshots disabled; saved data retained."; exit 0;;
  auto|boot-recover) [ -f "$ENABLED" ] || exit 0;;
esac
prepare && package_info || exit 1
case "$1" in
  enable)
    if [ -e "$DE/latest" ] && ! latest; then fail "Invalid latest snapshot pointer; inspect backups first."; exit 1; fi
    if latest; then
      [ "$(cat "$DE/active_identity" 2>/dev/null)" = "$ID" ] || { fail "Existing snapshot belongs to a different registration. Restore or back up manually first."; exit 1; }
    else
      manual_snapshot || exit 1
    fi
    touch "$ENABLED" && report "Automatic snapshots enabled.";;
  backup) manual_snapshot;;
  restore)
    if [ -n "${2:-}" ]; then slot=$2; else latest || exit 1; slot=$SLOT; fi
    restore_slot "$slot";;
  auto|boot-recover) auto;;
esac
