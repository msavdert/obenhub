#!/usr/bin/env bash
# Scenario filesystem-read-only: on one replica, an ext4 filesystem of 64 MiB in a file of its own, mounted rw at /mnt/obenhub-fault (lib-filesystem.sh: never / and nothing of PostgreSQL, so this proves the signal and not the outage), is switched to read-only (mount -o remount,ro) once the store has its rw sample. It is a switch on purpose, the rule's own condition. An ext4 error with errors=remount-ro would not do: on the kernel of these VMs (6.12.122) the mount stays rw (tried on pg-lab, 2026-12-29); filesystem-shutdown.sh covers that. Expect HostFilesystemReadOnly for that node and nothing else. Inject first clears a leftover on every node; revert unmounts, deletes and checks; the unit obenhub-fsloop does the same for a run that died.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-filesystem.sh"

EXPECT=()
VICTIM=""
EXTRA_JSON=null

inject() {
  local since
  fs_clear_all || { log "refusing: could not clear a leftover $FS_UNIT unit, $FS_IMG or $FS_MNT"; return 1; }
  VICTIM=$(first_replica)
  [ -n "$VICTIM" ] || return 1
  fs_room "$VICTIM" 64 || { log "refusing: no room in /var/tmp on $VICTIM"; return 1; }
  EXPECT=("HostFilesystemReadOnly:$VICTIM")
  since=$(date +%s)
  fs_guard "$VICTIM" || return 1
  fs_make "$VICTIM" 64 errors=remount-ro mkfs.ext4 -q -F || return 1
  wait_until 90 "a rw sample of $FS_MNT on $VICTIM" fs_reported "$VICTIM" rw "$since" || return 1
  log "switching $FS_MNT of $VICTIM to read-only"
  since=$(date +%s)
  rn "$VICTIM" mount -o remount,ro "$FS_MNT" || return 1
  fs_cannot_create "$VICTIM" "Read-only file system" || { FAILS+=("creating a file does not fail with 'Read-only file system'"); return 1; }
  wait_until 90 "a ro sample of $FS_MNT on $VICTIM" fs_reported "$VICTIM" ro "$since" || return 1
  EXTRA_JSON=$(jq -n -c --arg v "$VICTIM" --arg o "$(rn "$VICTIM" findmnt -no OPTIONS "$FS_MNT")" '{victim: $v, mount_options: $o}')
}
after_detect() {
  [ "$(psql_n "$VICTIM" -c 'SELECT 1')" = 1 ] || { FAILS+=("PostgreSQL on $VICTIM not answering"); return 1; }
  log "PostgreSQL on $VICTIM answers"
}
revert() { fs_revert; }
run_scenario filesystem-read-only
