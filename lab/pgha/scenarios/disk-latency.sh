#!/usr/bin/env bash
# Scenario disk-latency: on one replica, a disk of its own that answers every command after 200 ms (lib-slowdisk.sh: scsi_debug in RAM, never the root disk or PostgreSQL's data, so this proves the signal and not an outage; the same file says what is checked before a write and how the disk is removed). Four streams of 4 KiB direct I/O give about 10 operations a second in each direction and 4 requests in flight (pg-lab, Debian 13, kernel 6.12.122, 2026-12-29: 200.1 ms both ways, queue 3.84). HostDiskLatencyHigh needs the 5 minute mean above 50 ms and then 15 minutes of "for", so detection takes about 17 minutes; a new device has no history, so the limit alone applies (the disk name is one without a series for 8 days). Of the three disk alerts it alone fires: HostDiskStalled needs less than one operation a second, HostDiskIOSaturation more than 10 in flight. Expect HostDiskLatencyHigh for that node, both directions, and nothing else; the leader must stay the same. RuntimeMaxSec=2700 bounds a run that died and must exceed the inject wait plus DETECT_TIMEOUT. The unit was tried on pg-lab (2026-12-29); the scenario passed on pgha (2026-12-30 UTC, 2ef0d3a).
# shellcheck disable=SC1091,SC2034,SC2016
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-slowdisk.sh"

DETECT_TIMEOUT=1800
EXPECT=()
EXTRA_JSON=null

# disk_figures SECONDS: mean read ms, mean write ms and requests in flight over the next SECONDS, whole numbers
disk_figures() {
  local a b
  a=$(disk_stat) || return 1
  sleep "$1"
  b=$(disk_stat) || return 1
  awk -v s="$1" -v a="$a" -v b="$b" 'BEGIN {
    split(a, x); split(b, y)
    if (y[1] <= x[1] || y[3] <= x[3]) exit 1
    printf "%d %d %d", (y[2] - x[2]) / (y[1] - x[1]), (y[4] - x[4]) / (y[3] - x[3]), (y[6] - x[6]) / (s * 1000) }'
}
# slow: both directions are at least twice the rule's 50 ms
slow() { local f r w q; f=$(disk_figures 10) || return 1; read -r r w q <<<"$f"; [ "$r" -ge 100 ] && [ "$w" -ge 100 ]; }

inject() {
  slowdisk_start 200000000 0 || return 1
  EXPECT=("HostDiskLatencyHigh:$VICTIM")
  wait_until 180 "slow disk $DEV under load on $VICTIM" slow || return 1
  log "$DEV on $VICTIM answers slowly in both directions"
}

# firing_directions: the directions HostDiskLatencyHigh fires for on the test disk, as vmalert wrote them
firing_directions() {
  curl -fsS "$VM/api/v1/query" --data-urlencode "query=last_over_time(ALERTS{alertname=\"HostDiskLatencyHigh\",alertstate=\"firing\",service.instance.id=\"$VICTIM\",device=\"$DEV\"}[2m])" |
    jq -r '[.data.result[].metric.direction] | sort | join(" ")'
}
both_firing() { [ "$(firing_directions)" = "read write" ]; }

after_detect() {
  local figures r w q directions
  figures=$(disk_figures 10) || figures="null null null"
  read -r r w q <<<"$figures"
  # the two alerts may start an evaluation apart
  wait_until 180 "both directions firing" both_firing
  directions=$(firing_directions) || directions=unknown
  EXTRA_JSON=$(jq -n -c --arg v "$VICTIM" --arg l "$LEADER" --arg d "$DEV" --argjson n "$DISKS" --argjson r "$r" --argjson w "$w" --argjson q "$q" --arg dirs "$directions" \
    '{victim: $v, leader: $l, device: $d, disks: $n, read_ms_at_detect: $r, write_ms_at_detect: $w, queue_depth_at_detect: $q, directions_firing: $dirs}')
  [ "$directions" = "read write" ] || { FAILS+=("HostDiskLatencyHigh not firing for both directions of $DEV: '$directions'"); return 1; }
  cluster_unharmed || return 1
  log "leader still $LEADER; $DEV read $r ms, write $w ms, $q in flight; firing for: $directions"
}
revert() { slowdisk_revert; }
run_scenario disk-latency
