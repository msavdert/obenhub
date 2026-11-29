#!/usr/bin/env bash
# Scenario oom-kill: on one replica, a transient unit (obenhub-oomhog) with MemoryMax=64M, MemorySwapMax=0 and OOMScoreAdjust=1000 runs a Python process that writes 256 MiB, so the memory cgroup's OOM killer kills it within seconds ("Memory cgroup out of memory: Killed process ..." in the kernel log, shipped to VictoriaLogs). Host MemAvailable stays high, so HostMemoryAvailableLow must not fire; the kill stays inside the unit's cgroup, so PostgreSQL, Patroni, etcd and the Collector are not candidates (a cgroup OOM only considers the cgroup's own tasks). Expect HostOOMKill (packs/host/log-rules.yml, vmalert-logs) for that node and nothing else. The scenario records /proc/vmstat oom_kill before and after and the unit's Result (expected oom-kill), and checks the boot id (Patroni's hardware watchdog resets the VM if Patroni is frozen) and that PostgreSQL answers. RuntimeMaxSec=600 bounds a unit whose run died without reverting; inject first clears a leftover unit on every node. Revert stops and reset-fails the unit.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

UNIT=obenhub-oomhog
HOG_MIB=256
LIMIT=64M
EXPECT=()
VICTIM=""
EXTRA_JSON=null

# the awk program runs on the node (rn quotes it), not in this shell
# shellcheck disable=SC2016
oom_kills() { rn "$1" awk '$1 == "oom_kill" {print $2}' /proc/vmstat; }
boot_id() { rn "$1" cat /proc/sys/kernel/random/boot_id; }
unit_result() { rn "$1" systemctl show -p Result --value "$UNIT" 2>/dev/null; }
# a unit left by a run that died without its trap (SIGKILL, lost ssh)
clear_residue() { local n; for n in "${NODES[@]}"; do rn "$n" sh -c "systemctl stop $UNIT 2>/dev/null; systemctl reset-failed $UNIT 2>/dev/null; true"; done; }
# the kernel counted the kill
oom_counted() { local o; o=$(oom_kills "$VICTIM"); [[ $o =~ ^[0-9]+$ ]] && [ "$o" -gt "$OOM_BEFORE" ]; }

inject() {
  clear_residue
  VICTIM=$(first_replica)
  [ -n "$VICTIM" ] || return 1
  BOOT_BEFORE=$(boot_id "$VICTIM"); OOM_BEFORE=$(oom_kills "$VICTIM")
  [[ $OOM_BEFORE =~ ^[0-9]+$ ]] || return 1
  EXPECT=("HostOOMKill:$VICTIM")
  log "starting $UNIT on $VICTIM: $HOG_MIB MiB written under MemoryMax=$LIMIT (oom_kill $OOM_BEFORE)"
  # bytes([1]) * n is one allocation filled with a non-zero byte: every page is written
  rn "$VICTIM" systemd-run --quiet --unit="$UNIT" -p "MemoryMax=$LIMIT" -p MemorySwapMax=0 -p OOMScoreAdjust=1000 -p RuntimeMaxSec=600 \
    python3 -c 'import sys, time; b = bytes([1]) * (int(sys.argv[1]) << 20); time.sleep(600)' "$HOG_MIB" || return 1
  wait_until 60 "oom_kill counted" oom_counted || return 1
}
after_detect() {
  local oom_after boot_after result
  oom_after=$(oom_kills "$VICTIM"); boot_after=$(boot_id "$VICTIM"); result=$(unit_result "$VICTIM")
  [[ $oom_after =~ ^[0-9]+$ ]] || { FAILS+=("oom_kill on $VICTIM not readable after detection"); return 1; }
  EXTRA_JSON=$(jq -n -c --arg v "$VICTIM" --argjson o0 "$OOM_BEFORE" --arg o1 "$oom_after" --arg r "$result" \
    --argjson reboot "$([ "$BOOT_BEFORE" = "$boot_after" ] && echo false || echo true)" \
    '{victim: $v, oom_kill_before: $o0, oom_kill_after: ($o1|tonumber), unit_result: $r, rebooted: $reboot}')
  [ "$BOOT_BEFORE" = "$boot_after" ] || { FAILS+=("$VICTIM rebooted"); return 1; }
  [ "$result" = oom-kill ] || { FAILS+=("$UNIT result is '$result', not oom-kill"); return 1; }
  [ "$(psql_n "$VICTIM" -c 'SELECT 1')" = 1 ] || { FAILS+=("PostgreSQL on $VICTIM not answering"); return 1; }
  log "PostgreSQL on $VICTIM answers; oom_kill $OOM_BEFORE -> $oom_after; $UNIT result $result; no reboot"
}
revert() {
  [ -n "$VICTIM" ] || return 0
  rn "$VICTIM" sh -c "systemctl stop $UNIT 2>/dev/null; systemctl reset-failed $UNIT 2>/dev/null; true"
  wait_until 120 "cluster healthy" cluster_healthy
}
run_scenario oom-kill
