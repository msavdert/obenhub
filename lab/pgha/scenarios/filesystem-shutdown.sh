#!/usr/bin/env bash
# Scenario filesystem-shutdown: on one replica, two filesystems in a file of their own, one after the other at /mnt/obenhub-fault (lib-filesystem.sh: never / and nothing of PostgreSQL, so this proves the signal and not the outage), are stopped by the kernel: an XFS of 300 MiB (the smallest mkfs.xfs makes) by xfs_io -x -c shutdown, then an ext4 of 64 MiB with errors=remount-ro by /sys/fs/ext4/<loop>/trigger_fs_error, which fails that filesystem only. In both the mount stays rw and statfs answers, so only the kernel's line shows it; the run asserts that the store has a line matching each half of the rule's filter (read from the rule, lib-logrule.sh), that a file can no longer be created, and records the mount options after the ext4 abort. Expect HostFilesystemShutdown (packs/host/log-rules.yml, vmalert-logs) for that node and nothing else; it ends 5 minutes after the last line. Needs xfsprogs (provision.sh, phase scenarios). Inject first clears a leftover on every node; revert unmounts, deletes and checks; the unit obenhub-fsloop does the same for a run that died.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-filesystem.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-logrule.sh"

EXPECT=()
VICTIM=""
EXTRA_JSON=null
XFS_HALF=""
EXT4_HALF=""

# line_stored FILTER: the store has a line of the victim from this run that matches one half of the rule
line_stored() { local n; n=$(vl_count "service.instance.id:=$VICTIM _time:>$T_INJECT $1") && [ "$n" -gt 0 ]; }

inject() {
  local dev opts halves
  halves=$(log_rule_halves HostFilesystemShutdown) || { log "refusing: cannot read the rule's two filters"; return 1; }
  { read -r XFS_HALF && read -r EXT4_HALF; } <<<"$halves" || return 1
  [[ $XFS_HALF == *'"XFS"'* && $EXT4_HALF == *'"EXT4-fs"'* ]] || { log "refusing: the rule's halves are not XFS then EXT4"; return 1; }
  fs_clear_all || { log "refusing: could not clear a leftover $FS_UNIT unit, $FS_IMG or $FS_MNT"; return 1; }
  VICTIM=$(first_replica)
  [ -n "$VICTIM" ] || return 1
  rn "$VICTIM" sh -c 'command -v mkfs.xfs && command -v xfs_io' >/dev/null || { log "refusing: xfsprogs is missing on $VICTIM (mise run lab:pgha:provision)"; return 1; }
  fs_room "$VICTIM" 300 || { log "refusing: no room in /var/tmp on $VICTIM"; return 1; }
  EXPECT=("HostFilesystemShutdown:$VICTIM")
  fs_guard "$VICTIM" || return 1

  fs_make "$VICTIM" 300 defaults mkfs.xfs -q -f || return 1
  log "shutting down the XFS at $FS_MNT of $VICTIM"
  # xfs_io shuts down whatever filesystem holds the path, / too when nothing is mounted there: checked in the same shell
  # shellcheck disable=SC2016
  rn "$VICTIM" sh -c 'set -- "$1" $(findmnt -no FSTYPE,SOURCE --mountpoint "$1")
    case "$#:$2:$3" in 3:xfs:/dev/loop*) xfs_io -x -c shutdown "$1" ;; *) echo "not our XFS: ${2:-nothing} ${3:-mounted}" >&2; exit 1 ;; esac' \
    sh "$FS_MNT" || return 1
  fs_cannot_create "$VICTIM" "Input/output error" || { FAILS+=("creating a file on the shut down XFS does not fail with an input/output error"); return 1; }
  wait_until 90 "the XFS line of $VICTIM in VictoriaLogs" line_stored "$XFS_HALF" || { FAILS+=("the kernel's XFS shutdown line did not reach VictoriaLogs"); return 1; }
  rn "$VICTIM" umount "$FS_MNT" && rn "$VICTIM" rm -f "$FS_IMG" || return 1

  fs_make "$VICTIM" 64 errors=remount-ro mkfs.ext4 -q -F || return 1
  dev=$(rn "$VICTIM" findmnt -no SOURCE "$FS_MNT") && [[ $dev =~ ^/dev/loop[0-9]+$ ]] || { log "refusing: $FS_MNT is on '${dev:-}', not a loop device"; return 1; }
  rn "$VICTIM" test -e "/sys/fs/ext4/${dev#/dev/}/trigger_fs_error" || { FAILS+=("no trigger_fs_error for $dev on $VICTIM"); return 1; }
  log "triggering an error on the ext4 at $FS_MNT of $VICTIM ($dev)"
  # shellcheck disable=SC2016
  rn "$VICTIM" sh -c 'echo obenhub-lab >"/sys/fs/ext4/$1/trigger_fs_error"' sh "${dev#/dev/}" || return 1
  fs_cannot_create "$VICTIM" "Input/output error" || { FAILS+=("creating a file on the aborted ext4 does not fail with an input/output error"); return 1; }
  wait_until 90 "the ext4 line of $VICTIM in VictoriaLogs" line_stored "$EXT4_HALF" || { FAILS+=("the kernel's ext4 line did not reach VictoriaLogs"); return 1; }
  opts=$(rn "$VICTIM" findmnt -no OPTIONS "$FS_MNT") || return 1
  EXTRA_JSON=$(jq -n -c --arg v "$VICTIM" --arg d "$dev" --arg o "$opts" '{victim: $v, ext4_device: $d, ext4_mount_options_after_abort: $o}')
  log "both lines stored; ext4 mount options after the abort: $opts"
}
after_detect() {
  [ "$(psql_n "$VICTIM" -c 'SELECT 1')" = 1 ] || { FAILS+=("PostgreSQL on $VICTIM not answering"); return 1; }
  log "PostgreSQL on $VICTIM answers"
}
revert() { fs_revert; }
run_scenario filesystem-shutdown
