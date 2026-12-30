#!/usr/bin/env bash
# shellcheck disable=SC2016
# Used by disk-latency.sh and disk-stalled.sh (source after lib.sh). Each gives one replica a disk of
# its own that is slow: the kernel module scsi_debug makes a real sdX in RAM (64 MiB, inquiry strings
# obenhub / slow-disk), so the root disk and PostgreSQL's data are never written. A transient unit
# (SD_UNIT) loads the module and runs two streams of 4 KiB direct reads and two of 4 KiB direct writes
# on the raw device, 4 requests in flight. Where the delay is set on a running disk (disk-stalled), the
# streams first run SD_HISTORY seconds without it, so that the disk has a healthy past in the store.
# What the check before a write covers: the unit's shell asks before every dd (100 requests) that
# /dev/<name> is a block device with the vendor and model of the test disk, and dd has conv=nocreat,
# so a node that is gone does not become a file in /dev. It does not cover a name that another disk
# takes between that question and the open: it would take someone else removing the module at that
# instant, since a disk held open keeps the module loaded.
# The end: the test disks are set offline first, so that the writers and udev get errors instead of
# slow answers (without that udevd read a disk of 20 s an operation for minutes), then the module is
# unloaded, and only one that was loaded with these strings. ExecStopPost does the same for a run
# that died (RuntimeMaxSec).

SD_UNIT=obenhub-slowdisk
SD_MAX_DISKS=8
SD_MAX_SECONDS=2700
SD_HISTORY=180
VICTIM=""
LEADER=""
DEV=""

# the module is ours when it was loaded with the inquiry strings of these scenarios
SD_OURS='[ "$(cat /sys/module/scsi_debug/parameters/inq_vendor 2>/dev/null)" = obenhub ] && [ "$(cat /sys/module/scsi_debug/parameters/inq_product 2>/dev/null)" = slow-disk ]'
# every disk with the vendor and model of the test disk goes offline
SD_OFFLINE='for s in /sys/block/sd*; do [ "$(tr -d " " <"$s/device/vendor")" = obenhub ] && [ "$(tr -d " " <"$s/device/model")" = slow-disk ] && echo offline >"$s/device/state"; done 2>/dev/null'
# unload, retried: requests in flight finish first, and udev holds a disk that was written for some
# seconds. A module that is not ours is left alone, and the status is then not 0.
SD_UNLOAD="[ -d /sys/module/scsi_debug ] || exit 0; $SD_OURS || exit 1; $SD_OFFLINE; for i in \$(seq 180); do modprobe -r scsi_debug 2>/dev/null && exit 0; [ -d /sys/module/scsi_debug ] || exit 0; sleep 1; done; exit 1"

# the unit's shell: $1 the device, $2 the number of disks, $3 the delay of an answer in nanoseconds,
# $4 a delay in seconds to set once the disk is there (0: none), $5 for how long the streams run before
# that (only with $4; $3 is then the delay of a healthy disk, small enough that the disk is found
# quickly, and it keeps the streams from taking the CPUs of the node). The streams of the history end
# by themselves before the delay is written, because scsi_debug refuses the write (EBUSY) while
# commands are queued (delay_store, drivers/scsi/scsi_debug.c at Linux v6.12.122). The delay must stay
# under the SCSI timeout, or the kernel would reset the device.
SD_LOAD='modprobe scsi_debug dev_size_mb=64 add_host="$2" ndelay="$3" inq_vendor=obenhub inq_product=slow-disk || exit 1
  udevadm settle
  dev=$1
  ours() { [ -b "/dev/$dev" ] && [ "$(tr -d " " <"/sys/block/$dev/device/vendor")" = obenhub ] && [ "$(tr -d " " <"/sys/block/$dev/device/model")" = slow-disk ]; }
  ours || { echo "/dev/$dev is not the test disk: not writing" >&2; exit 1; }
  if [ "$4" -gt 0 ]; then
    timeout=$(cat "/sys/block/$dev/device/timeout") || exit 1
    [ "$timeout" -ge $(($4 + 5)) ] || { echo "the SCSI timeout of $dev is $timeout s, too near a delay of $4 s" >&2; exit 1; }
    hz=$(sed -n "s/^CONFIG_HZ=//p" "/boot/config-$(uname -r)")
    [ "$hz" -gt 0 ] || exit 1
    end=$((SECONDS + $5))
    pids=""
    for i in 0 1; do
      (while ours && [ "$SECONDS" -lt "$end" ]; do dd if=/dev/zero of="/dev/$dev" bs=4k count=100 seek=$((i * 1000)) oflag=direct conv=notrunc,nocreat status=none || exit 1; done) &
      pids="$pids $!"
      (while ours && [ "$SECONDS" -lt "$end" ]; do dd if="/dev/$dev" of=/dev/null bs=4k count=100 skip=$((i * 1000)) iflag=direct status=none || exit 1; done) &
      pids="$pids $!"
    done
    for p in $pids; do wait "$p" || { echo "a stream of the history failed" >&2; exit 1; }; done
    ours || { echo "/dev/$dev is no longer the test disk: not setting the delay" >&2; exit 1; }
    for i in $(seq 30); do echo $(($4 * hz)) >/sys/bus/pseudo/drivers/scsi_debug/delay && break; sleep 1; done
    [ "$(cat /sys/bus/pseudo/drivers/scsi_debug/delay)" = $(($4 * hz)) ] || { echo "the delay could not be set" >&2; exit 1; }
  fi
  for i in 0 1; do
    (while ours; do dd if=/dev/zero of="/dev/$dev" bs=4k count=100 seek=$((i * 1000)) oflag=direct conv=notrunc,nocreat status=none || break; done; exit 1) &
    (while ours; do dd if="/dev/$dev" of=/dev/null bs=4k count=100 skip=$((i * 1000)) iflag=direct status=none || break; done; exit 1) &
  done
  wait -n; exit 1'

# unload_node NODE: offline, stop the unit, unload; status 0 only when neither unit nor module is left
unload_node() {
  rn "$1" sh -c "$SD_OURS || exit 0; $SD_OFFLINE; exit 0" &&
    rn "$1" sh -c "systemctl stop $SD_UNIT 2>/dev/null; systemctl reset-failed $SD_UNIT 2>/dev/null; ! systemctl is-active --quiet $SD_UNIT" &&
    rn "$1" sh -c "$SD_UNLOAD"
}
clear_residue() { local n rc=0; for n in "${NODES[@]}"; do unload_node "$n" || rc=1; done; return $rc; }

# pick_disk NODE: sets DEV and DISKS. scsi_debug takes the free sd letters in order, so the k-th free
# letter is the k-th disk it makes; the first without a series in the last 8 days is the one to load,
# so that an earlier run is not what is usual for it. With PICK=first the first free letter will do:
# HostDiskStalled compares with no history, and the other names stay fresh for disk-latency.
PICK=fresh
pick_disk() {
  local used letter seen
  used=$(rn "$1" ls /sys/block) || return 1
  DISKS=0
  DEV=""
  for letter in b c d e f g h i j k l m n o p q r s t u v w x y z; do
    ! grep -qx "sd$letter" <<<"$used" || continue
    DISKS=$((DISKS + 1))
    [ "$DISKS" -le "$SD_MAX_DISKS" ] || return 1
    [ "$PICK" != first ] || { DEV=sd$letter; return 0; }
    seen=$(vm_query "count_over_time(system.disk.operations{service.instance.id=\"$1\",device=\"sd$letter\",direction=\"write\"}[8d])") || return 1
    [ -n "$seen" ] || { DEV=sd$letter; return 0; }
  done
  return 1
}

# systemd_word TEXT: TEXT as the inside of a single-quoted word of an Exec line (% and \ are doubled; it has no quote)
systemd_word() { local s=${1//\\/\\\\}; printf '%s' "${s//%/%%}"; }

# slowdisk_start NDELAY SECONDS: take a replica, pick a disk name and start the unit with that delay
# (SD_LOAD's $3 and $4)
slowdisk_start() {
  clear_residue || { log "refusing: could not clear a leftover $SD_UNIT unit or scsi_debug module (one not loaded by these scenarios is left alone)"; return 1; }
  VICTIM=$(first_replica)
  LEADER=$(leader_name)
  [ -n "$VICTIM" ] && [ -n "$LEADER" ] || return 1
  rn "$VICTIM" sh -c 'modprobe -n scsi_debug' >/dev/null 2>&1 || { log "refusing: no scsi_debug module for the kernel of $VICTIM"; return 1; }
  pick_disk "$VICTIM" || { log "refusing: no sd name on $VICTIM without history, or the store does not answer"; return 1; }
  TL_BEFORE=$(timeline)
  log "starting $SD_UNIT on $VICTIM, leader $LEADER: $DISKS scsi_debug disk(s), load on $DEV"
  # ":" keeps systemd from expanding $ in the command
  rn "$VICTIM" systemd-run --quiet --expand-environment=no --unit="$SD_UNIT" -p "RuntimeMaxSec=$SD_MAX_SECONDS" -p TimeoutStopSec=300 \
    -p "ExecStopPost=:/bin/sh -c '$(systemd_word "$SD_UNLOAD")'" bash -c "$SD_LOAD" sh "$DEV" "$DISKS" "$1" "$2" "$SD_HISTORY"
}

# disk_stat: reads, read ms, writes, write ms, busy ms and weighted ms of the test disk (fields 1, 4,
# 5, 8, 10 and 11 of its stat)
disk_stat() { rn "$VICTIM" awk '{print $1, $4, $5, $8, $10, $11}' "/sys/block/$DEV/stat"; }

# cluster_unharmed: the leader and the timeline are those of the start and the victim answers
cluster_unharmed() {
  local leader tl
  leader=$(leader_name)
  tl=$(timeline)
  [ "$leader" = "$LEADER" ] && [ "$tl" = "$TL_BEFORE" ] || { FAILS+=("leader or timeline changed: $LEADER/$TL_BEFORE to $leader/$tl"); return 1; }
  [ "$(psql_n "$VICTIM" -c 'SELECT 1')" = 1 ] || { FAILS+=("PostgreSQL on $VICTIM not answering"); return 1; }
}

slowdisk_revert() {
  [ -n "$VICTIM" ] || return 0
  wait_until 300 "test disk removed on $VICTIM" unload_node "$VICTIM" || return 1
  wait_until 120 "cluster healthy" cluster_healthy
}
