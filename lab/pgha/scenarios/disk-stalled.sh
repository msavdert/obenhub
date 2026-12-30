#!/usr/bin/env bash
# Scenario disk-stalled: on one replica, a disk of its own that takes 20 s for every command (lib-slowdisk.sh: scsi_debug in RAM, never the root disk or PostgreSQL's data, so this proves the signal and not an outage: nothing of PostgreSQL waits for this disk). The disk is made with 1 ms an answer and the four streams run on it for 3 minutes (SD_HISTORY), so that the store has a healthy past of the disk and the recorded detection is not that of a disk new to it; then the delay is set, after reading that the SCSI timeout (30 s on pg-lab, from sysfs) is at least 5 s above it. Four streams of 4 KiB direct I/O then stay in flight: the disk is busy all the time and about 0.2 operations a second end (pg-lab, Debian 13, kernel 6.12.122, 2026-12-29: 15 s of busy time in every 15 s, 4 operations in 20 s). HostDiskStalled needs, over 2 minutes, the busy share above 0.9 or a request pending at every sample, and then 2 minutes of "for". The fewer-than-two-operations clause reads a 2 minute rate, so the healthy time has to leave that window first: detection takes about 4 to 5 minutes from the delay (calculated, not yet run with the history). The time to detect counts from the delay, not from the start of inject(), which includes the history. Of the three disk alerts it alone fires: HostDiskLatencyHigh needs one operation a second in a direction, and this disk ends about 0.2, HostDiskIOSaturation more than 10 in flight. Expect HostDiskStalled for that node and nothing else; the leader must stay the same. RuntimeMaxSec=2700 bounds a run that died and must exceed the history, the inject waits (at most 480 s together) plus DETECT_TIMEOUT. The unit was tried on pg-lab (2026-12-29); the scenario passed on pgha without the history (2026-12-30 UTC, 2ef0d3a and a175137); the history is not yet run.
# shellcheck disable=SC1091,SC2034,SC2016
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-slowdisk.sh"

DELAY_S=20
# the delay of an answer while the history is built (1 ms, a choice)
HEALTHY_NDELAY=1000000
PICK=first
DETECT_TIMEOUT=900
EXPECT=()
EXTRA_JSON=null

# disk_activity SECONDS: operations ended and percent of the time busy over the next SECONDS, whole numbers
disk_activity() {
  local a b
  a=$(disk_stat) || return 1
  sleep "$1"
  b=$(disk_stat) || return 1
  awk -v s="$1" -v a="$a" -v b="$b" 'BEGIN {
    split(a, x); split(b, y)
    printf "%d %d", y[1] - x[1] + y[3] - x[3], (y[5] - x[5]) / (s * 10) }'
}
# stalled: over 40 s the disk is busy at least 95 % of the time and ends fewer than 20 operations (0.5 a second)
stalled() { local f n busy; f=$(disk_activity 40) || return 1; read -r n busy <<<"$f"; [ "$n" -lt 20 ] && [ "$busy" -ge 95 ]; }

# delayed: the unit has set the delay (the module reads a negative number while only ndelay is set)
delayed() { local d; d=$(rn "$VICTIM" cat /sys/bus/pseudo/drivers/scsi_debug/delay) && [[ $d =~ ^[0-9]+$ ]] && [ "$d" -gt 0 ]; }

inject() {
  slowdisk_start "$HEALTHY_NDELAY" "$DELAY_S" || return 1
  EXPECT=("HostDiskStalled:$VICTIM")
  wait_until "$((SD_HISTORY + 60))" "delay set on $DEV of $VICTIM" delayed || return 1
  # the fault starts here, not at the start of inject(): run_scenario counts the time to detect from T_INJECT
  T_INJECT=$(now_ts)
  wait_until 240 "disk $DEV busy and ending almost nothing on $VICTIM" stalled || return 1
  log "$DEV on $VICTIM is busy all the time and ends almost nothing"
}
after_detect() {
  local activity n busy
  activity=$(disk_activity 40) || activity="null null"
  read -r n busy <<<"$activity"
  EXTRA_JSON=$(jq -n -c --arg v "$VICTIM" --arg l "$LEADER" --arg d "$DEV" --argjson disks "$DISKS" --argjson delay "$DELAY_S" --argjson n "$n" --argjson busy "$busy" \
    '{victim: $v, leader: $l, device: $d, disks: $disks, delay_seconds: $delay, operations_in_40s_at_detect: $n, busy_percent_at_detect: $busy}')
  cluster_unharmed || return 1
  log "leader still $LEADER; $DEV ended $n operations in 40 s, busy $busy %"
}
revert() { slowdisk_revert; }
run_scenario disk-stalled
