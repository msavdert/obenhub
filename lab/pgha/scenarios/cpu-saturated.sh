#!/usr/bin/env bash
# Scenario cpu-saturated: on one replica, never the leader, a transient unit (obenhub-cpuhog) runs one busy loop per CPU with CPUWeight=idle (the cgroup is SCHED_IDLE-like, cpu.idle=1): the loops take every CPU time that nothing else wants and give way to everything else, so PostgreSQL, Patroni, etcd and the Collector keep their time and this proves the signal, not an outage. The unit's shell refuses to start the loops unless its own cgroup is idle. RuntimeMaxSec=2700 bounds a run that died; it must exceed the inject wait plus DETECT_TIMEOUT. HostCPUSaturated needs the 5 minute busy share above 95 % (some 5 minutes from a busy share of 0.2) and then 15 minutes of "for", so detection takes about 21 minutes; no lab record shortens it (a record moves the limit, not the hold). The rule is silent while the 4 hours around the last 2, yesterday or a week ago, had 10 full minutes or more and today's have no more, as after an earlier run of this scenario: inject picks a replica on which that does not hold, or holds for fewer than the minutes a run can lose before DETECT_TIMEOUT (8: 1800 s less the 1274 s measured), and refuses when there is none or when it cannot read the history. Expect HostCPUSaturated for that node and nothing else; the leader must stay the same. Revert stops the unit. The unit was tried on a scratch Debian 13 VM (2026-12-29); the scenario passed on pgha on 2026-12-30 at ca57310 (detected after 1287 s; 1274 s at f4a40b9).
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
# full_minutes NODE RANGE OFFSET: minutes of RANGE, OFFSET ago, in which the node's 5 minute busy share was
# above the rule's limit (the expression of HostCPUSaturated); 0 without history. Fails when the query fails or
# its answer is no success with a result array.
full_minutes() {
  local sel="service.instance.id=\"$1\"" body v
  body=$(curl -fsS "$VM/api/v1/query" --data-urlencode "query=count_over_time(((1 - sum(rate(system.cpu.time{$sel,state=~\"idle|wait\"}[5m])) / sum(rate(system.cpu.time{$sel}[5m]))) > on() (obenhub.host.cpu_busy_ratio.limit or on() vector(0.95)))[$2:1m] offset $3)") || return 1
  v=$(jq -r 'if .status == "success" and (.data.result | type) == "array" then .data.result[0].value[1] // "0" else empty end' <<<"$body") || return 1
  [[ $v =~ ^[0-9]+$ ]] || return 1
  echo "$v"
}
# news NODE: the rule's own condition, on the safe side over the 30 minutes a run may take. Today: the full
# minutes of the last 1 h 30 m, which stay inside the rule's 2 hours. Then: the 4 h 30 m that cover its 4 hour
# windows of yesterday and of a week ago during those 30 minutes. With 10 or more there, the alert is sent only
# once today has more: allowed when the run's own first 8 full minutes get it there.
# 0: news; 1: the rule would be silent, or too long; 2: the history could not be read
news() {
  local today off past
  today=$(full_minutes "$1" 90m 0s) || return 2
  for off in 22h30m 166h30m; do
    past=$(full_minutes "$1" 270m "$off") || return 2
    [ "$past" -lt 10 ] || [ $((today + 8)) -gt "$past" ] || return 1
  done
}

inject() {
  local n
  clear_residue || { log "refusing: could not clear a leftover $UNIT unit"; return 1; }
  LEADER=$(leader_name)
  [ -n "$LEADER" ] || return 1
  for n in "${NODES[@]}"; do
    [ "$n" != "$LEADER" ] || continue
    news "$n"
    case $? in
      0) VICTIM=$n; break ;;
      1) log "$n was full around this time yesterday or a week ago: the rule would be silent on it, or too long" ;;
      *) log "refusing: could not read the CPU history of $n from $VM"; return 1 ;;
    esac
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
