#!/usr/bin/env bash
# Scenario swap-activity: on the observer VM (no database there), a transient unit (obenhub-swaphog) holds 384 MiB in a memory cgroup of MemoryMax=192M that may swap up to 1 GiB (MemorySwapMax), and reads it again and again, 4 MiB every half second, so pages keep coming back from swap (at most 8 MiB a second, eight times the limit of HostSwapActivity). The pages hold random bytes: a zero page is not written to swap and a compressible one stays in zswap, and neither counts as a swap-in (mm/page_io.c at Linux v6.12). The limit is the cgroup's, so the host's memory is not at stake and HostMemoryAvailableLow stays quiet; the unit's shell refuses to start the hog unless its own cgroup has both limits. OOMScoreAdjust=1000 and RuntimeMaxSec=1800 bound it; a unit that stops gives its swap back. Inject refuses without cgroup v2, python3, 2 GiB of free swap and 1 GiB of available memory, and first clears a leftover. Detection needs the 5 minute rate above 1 MiB a second and then 10 minutes of "for": about 12 minutes. Expect HostSwapActivity for the observer and nothing else. The hog's unit was tried on a scratch Debian 13 VM with a swap file (2026-12-29); the scenario passed on the oracle lab on 2026-12-29 at f4a40b9 (detected after 684 s).
# shellcheck disable=SC1091,SC2034,SC2016
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

UNIT=obenhub-swaphog
MEM_MAX=$((192 * 1024 * 1024))
SWAP_MAX=$((1024 * 1024 * 1024))
DETECT_TIMEOUT=1200
EXPECT=("HostSwapActivity:$OBSERVER_HOST")
EXTRA_JSON=null

HOG='
import os, time
page = os.urandom(4096)
size, step = 384 * 2**20, 4 * 2**20
buf = bytearray(size)
for at in range(0, size, 4096):
    buf[at:at + 4096] = page
while True:
    for start in range(0, size, step):
        sum(buf[start:start + step:4096])
        time.sleep(0.5)
'

unload() { rn "$OBSERVER_HOST" sh -c "systemctl stop $UNIT 2>/dev/null; systemctl reset-failed $UNIT 2>/dev/null; ! systemctl is-active --quiet $UNIT"; }
# pages read back from swap since boot
pswpin() { rn "$OBSERVER_HOST" awk '$1 == "pswpin" {print $2}' /proc/vmstat; }
# swapping: at least 2 MiB of pages of 4 KiB came back in 10 s; an empty answer is not swapping
swapping() {
  local a b
  a=$(pswpin) && sleep 10 && b=$(pswpin) || return 1
  [[ $a =~ ^[0-9]+$ && $b =~ ^[0-9]+$ ]] && [ $((b - a)) -ge 512 ]
}

inject() {
  local free avail
  unload || { log "refusing: could not clear a leftover $UNIT unit"; return 1; }
  rn "$OBSERVER_HOST" test -f /sys/fs/cgroup/cgroup.controllers || { log "refusing: no cgroup v2 on $OBSERVER_HOST"; return 1; }
  rn "$OBSERVER_HOST" sh -c 'command -v python3 >/dev/null' || { log "refusing: no python3 on $OBSERVER_HOST"; return 1; }
  free=$(rn "$OBSERVER_HOST" awk '$1 == "SwapFree:" {print $2}' /proc/meminfo)
  avail=$(rn "$OBSERVER_HOST" awk '$1 == "MemAvailable:" {print $2}' /proc/meminfo)
  [[ $free =~ ^[0-9]+$ && $avail =~ ^[0-9]+$ ]] && [ "$free" -ge $((2 * SWAP_MAX / 1024)) ] && [ "$avail" -ge $((1024 * 1024)) ] \
    || { log "refusing: $OBSERVER_HOST has SwapFree '$free' KiB and MemAvailable '$avail' KiB"; return 1; }
  log "starting $UNIT on $OBSERVER_HOST: 384 MiB in a cgroup of $MEM_MAX bytes, swap allowed $SWAP_MAX bytes"
  rn "$OBSERVER_HOST" systemd-run --quiet --unit="$UNIT" -p "MemoryMax=$MEM_MAX" -p "MemorySwapMax=$SWAP_MAX" \
    -p OOMScoreAdjust=1000 -p RuntimeMaxSec=1800 \
    sh -c 'cg=/sys/fs/cgroup$(sed -n "s/^0:://p" /proc/self/cgroup)
      [ "$(cat "$cg/memory.max")" = "$2" ] && [ "$(cat "$cg/memory.swap.max")" = "$3" ] || { echo "cgroup limits not set: not starting" >&2; exit 1; }
      exec python3 -c "$1"' sh "$HOG" "$MEM_MAX" "$SWAP_MAX" || return 1
  wait_until 120 "pages read back from swap on $OBSERVER_HOST" swapping || return 1
}
after_detect() {
  local used
  rn "$OBSERVER_HOST" systemctl is-active --quiet "$UNIT" || { FAILS+=("$UNIT is not running any more"); return 1; }
  # from the cgroup: systemd 252 and 253 have no MemorySwapCurrent property (src/core/dbus-unit.c), the record had null
  used=$(rn "$OBSERVER_HOST" sh -c 'cat "/sys/fs/cgroup$(systemctl show -p ControlGroup --value "$1")/memory.swap.current"' sh "$UNIT")
  [[ $used =~ ^[0-9]+$ ]] || used=null
  EXTRA_JSON=$(jq -n -c --arg h "$OBSERVER_HOST" --argjson s "$used" '{victim: $h, unit_swap_bytes_at_detect: $s}')
  observer_active || { FAILS+=("the observer is not running any more"); return 1; }
}
revert() {
  wait_until 180 "$UNIT stopped on $OBSERVER_HOST" unload || return 1
  wait_until 300 "pair healthy" healthy_pair
}
run_scenario swap-activity
