#!/usr/bin/env bash
# shellcheck disable=SC2016
# Used by filesystem-inodes.sh, filesystem-read-only.sh and filesystem-shutdown.sh (source after
# lib.sh). Each makes a filesystem of its own in the file FS_IMG, mounted at FS_MNT through a loop
# device, on one replica: never / and nothing of PostgreSQL, so these scenarios prove the signal
# and not the outage. revert unmounts, detaches and deletes it; a transient unit (FS_UNIT) does
# the same when a run died (RuntimeMaxSec, ExecStopPost), as the fill unit of filesystem-full.sh.
# The file is in /var/tmp, so after a reboot of the node it is left unmounted until the next
# inject clears it.

FS_IMG=/var/tmp/obenhub-fs.img
FS_MNT=/mnt/obenhub-fault
FS_UNIT=obenhub-fsloop
FS_MAX_SECONDS=1800

# fs_clear NODE: unmount, stop the unit, detach and delete; status 0 only when nothing is left.
# Mounted is read from mountinfo: mountpoint(1) says no for a shut down XFS, whose stat fails.
fs_clear() {
  rn "$1" sh -c 'mounted() { awk -v m="$1" "\$5 == m {f = 1} END {exit !f}" /proc/self/mountinfo; }
    if mounted "$1"; then umount "$1" || exit 1; fi
    systemctl stop "$3" 2>/dev/null; systemctl reset-failed "$3" 2>/dev/null
    for d in $(losetup -n -O NAME -j "$2" 2>/dev/null); do losetup -d "$d"; done
    rm -f "$2"; if [ -d "$1" ]; then rmdir "$1"; fi
    ! mounted "$1" && ! test -e "$2" && ! losetup -n -l -O BACK-FILE | grep -qF "$2"' sh "$FS_MNT" "$FS_IMG" "$FS_UNIT"
}
# fs_clear_all: a leftover of a run that died without its trap, on every node
fs_clear_all() { local n rc=0; for n in "${NODES[@]}"; do fs_clear "$n" || rc=1; done; return $rc; }
# fs_guard NODE: the unit that cleans up after FS_MAX_SECONDS, started before anything is mounted
fs_guard() {
  rn "$1" systemd-run --quiet --unit="$FS_UNIT" -p "RuntimeMaxSec=$FS_MAX_SECONDS" \
    -p "ExecStopPost=-/usr/bin/umount --lazy $FS_MNT" -p "ExecStopPost=-/usr/bin/rm -f $FS_IMG" sleep infinity
}
# fs_room NODE MIB: /var/tmp has room for the file and 1 GiB besides
fs_room() {
  local avail
  avail=$(rn "$1" df -B1 --output=avail /var/tmp | awk 'NR==2 {print $1}')
  [[ $avail =~ ^[0-9]+$ ]] && [ "$avail" -ge $((($2 + 1024) * 1024 * 1024)) ]
}
# fs_make NODE MIB MOUNT_OPTIONS MKFS...: allocate FS_IMG, make the filesystem (the image is the
# last argument of MKFS) and mount it at FS_MNT
fs_make() {
  local n=$1 mib=$2 opts=$3
  shift 3
  rn "$n" fallocate -l "${mib}M" "$FS_IMG" && rn "$n" "$@" "$FS_IMG" && rn "$n" mkdir -p "$FS_MNT" \
    && rn "$n" mount -o "loop,$opts" "$FS_IMG" "$FS_MNT"
}
# fs_reported NODE MODE SINCE_EPOCH: the store has a sample of the mount with that mode, newer than SINCE
fs_reported() {
  [ -n "$(vm_query "tlast_over_time(system.filesystem.usage{service.instance.id=\"$1\",mountpoint=\"$FS_MNT\",state=\"free\",mode=\"$2\"}[1m]) > $3")" ]
}
# fs_cannot_create NODE MESSAGE: creating a file fails with that message
fs_cannot_create() {
  local out
  out=$(rn "$1" sh -c 'LC_ALL=C touch "$1/obenhub-probe" 2>&1' sh "$FS_MNT") && return 1
  [[ $out == *"$2"* ]]
}
# fs_revert: the revert of the three scenarios
fs_revert() {
  [ -n "$VICTIM" ] || return 0
  wait_until 180 "test filesystem removed on $VICTIM" fs_clear "$VICTIM" || return 1
  wait_until 120 "cluster healthy" cluster_healthy
}
