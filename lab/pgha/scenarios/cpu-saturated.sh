#!/usr/bin/env bash
# Scenario cpu-saturated: on one replica, never the leader, a transient unit (obenhub-cpuhog) runs one busy loop per CPU with CPUWeight=idle (the cgroup is SCHED_IDLE-like, cpu.idle=1): the loops take every CPU time that nothing else wants and give way to everything else, so PostgreSQL, Patroni, etcd and the Collector keep their time and this proves the signal, not an outage. The unit's shell refuses to start the loops unless its own cgroup is idle. RuntimeMaxSec=2700 bounds a run that died; it must exceed the inject wait plus DETECT_TIMEOUT. HostCPUSaturated needs the 5 minute busy share above 95 % (some 5 minutes from a busy share of 0.2) and then 15 minutes of "for", so detection takes about 21 minutes; no lab record shortens it (a record moves the limit, not the hold). The rule is silent when the replica was as full at this time yesterday or a week ago, as after an earlier run of this scenario: inject picks a replica whose own history had no 5 minute share above 95 % in those two windows and refuses when there is none. Expect HostCPUSaturated for that node and nothing else; the leader must stay the same. Revert stops the unit. The unit was tried on a scratch Debian 13 VM (2026-12-29); the scenario passed on pgha on 2026-12-29 at f4a40b9 (detected after 1274 s).
# shellcheck disable=SC1091,SC2034,SC2016
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

UNIT=obenhub-cpuhog
DETECT_TIMEOUT=1800
EXPECT=()
VICTIM=""
LEADER=""
EXTRA_JSON=null

unload_node() { rn "$1" sh -c "systemctl stop $UNIT 2>/dev/null; systemctl reset-failed $UNIT 2>/dev/null; ! systemctl is-active --quiet $UNIT"; }
clear_residue() { local n rc=0; for n in "${NODES[@]}"; do unload_node "$n" || rc=1; done; return $rc; }

# cpu_share NODE SECONDS: percent of the CPU time that was neither idle nor waiting for I/O, and percent stolen,
# over the next SECONDS (/proc/stat, fields user to steal)
cpu_share() {
  rn "$1" sh -c 'a=$(head -n1 /proc/stat); sleep "$1"; b=$(head -n1 /proc/stat)
    printf "%s\n%s\n" "$a" "$b" | awk "NR == 1 {for (i = 2; i <= 9; i++) x[i] = \$i; next} {for (i = 2; i <= 9; i++) t += \$i - x[i]; printf \"%d %d\", 100 * (t - (\$5 - x[5]) - (\$6 - x[6])) / t, 100 * (\$9 - x[9]) / t}"' sh "$2"
}
cpu_full() { local s; s=$(cpu_share "$VICTIM" 10) || return 1; [[ ${s% *} =~ ^[0-9]+$ ]] && [ "${s% *}" -ge 97 ]; }
# had_full NODE OFFSET: highest 5 minute busy share of the node in the two hours that the rule compares with
# (from an hour before this time OFFSET ago to an hour after, and the 40 minutes a run takes); empty = no history
had_full() {
  local sel="service.instance.id=\"$1\""
  vm_query "max_over_time((1 - sum(rate(system.cpu.time{$sel,state=~\"idle|wait\"}[5m])) / sum(rate(system.cpu.time{$sel}[5m])))[3h:1m] offset $2)"
}
# news NODE: neither window had a share above 95 %
news() {
  local off v
  for off in 22h 166h; do
    v=$(had_full "$1" "$off") || return 1
    [ -z "$v" ] || awk -v v="$v" 'BEGIN{exit !(v <= 0.95)}' || return 1
  done
}

inject() {
  local n
  clear_residue || { log "refusing: could not clear a leftover $UNIT unit"; return 1; }
  LEADER=$(leader_name)
  [ -n "$LEADER" ] || return 1
  for n in "${NODES[@]}"; do
    [ "$n" != "$LEADER" ] || continue
    if news "$n"; then VICTIM=$n; break; fi
    log "$n was full around this time yesterday or a week ago: the rule would be silent on it"
  done
  [ -n "$VICTIM" ] || { log "refusing: no replica on which HostCPUSaturated would be news at this time of day"; return 1; }
  TL_BEFORE=$(timeline)
  SHARE_BEFORE=$(cpu_share "$VICTIM" 10)
  [[ $SHARE_BEFORE =~ ^[0-9]+\ [0-9]+$ ]] || return 1
  log "starting $UNIT on $VICTIM, leader $LEADER (busy and steal before, percent: $SHARE_BEFORE)"
  EXPECT=("HostCPUSaturated:$VICTIM")
  rn "$VICTIM" systemd-run --quiet --unit="$UNIT" -p RuntimeMaxSec=2700 -p CPUWeight=idle \
    bash -c 'cg=/sys/fs/cgroup$(sed -n "s/^0:://p" /proc/self/cgroup)
      [ "$(cat "$cg/cpu.idle")" = 1 ] || { echo "cgroup is not idle: not starting" >&2; exit 1; }
      for i in $(seq "$(nproc)"); do (while :; do :; done) & done
      wait' || return 1
  wait_until 120 "every CPU busy on $VICTIM" cpu_full || return 1
}
after_detect() {
  local share leader tl lag
  share=$(cpu_share "$VICTIM" 10)
  leader=$(leader_name)
  tl=$(timeline)
  lag=$(psql_n "$LEADER" -d postgres -c "SELECT coalesce(max(pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn)), 0)::bigint FROM pg_stat_replication")
  [[ $lag =~ ^[0-9]+$ ]] || lag=null
  [[ $share =~ ^[0-9]+\ [0-9]+$ ]] || share="null null"
  EXTRA_JSON=$(jq -n -c --arg v "$VICTIM" --arg l "$LEADER" --argjson b "${share% *}" --argjson s "${share#* }" --argjson lag "$lag" \
    '{victim: $v, leader: $l, busy_percent_at_detect: $b, steal_percent_at_detect: $s, max_replay_lag_bytes_at_detect: $lag}')
  [ "$leader" = "$LEADER" ] && [ "$tl" = "$TL_BEFORE" ] || { FAILS+=("leader or timeline changed: $LEADER/$TL_BEFORE to $leader/$tl"); return 1; }
  [ "$(psql_n "$VICTIM" -c 'SELECT 1')" = 1 ] || { FAILS+=("PostgreSQL on $VICTIM not answering"); return 1; }
  log "leader still $leader; PostgreSQL on $VICTIM answers; busy and steal percent $share; replay lag $lag bytes"
}
revert() {
  [ -n "$VICTIM" ] || return 0
  wait_until 180 "CPU load stopped on $VICTIM" unload_node "$VICTIM" || return 1
  wait_until 120 "cluster healthy" cluster_healthy
}
run_scenario cpu-saturated
