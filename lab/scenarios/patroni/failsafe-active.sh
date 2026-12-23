#!/usr/bin/env bash
# Scenario failsafe-active: switch failsafe_mode on (patronictl edit-config), wait until every member has it and the failsafe topology, then stop two of three etcd members as quorum-lost does. With failsafe on the leader keeps the primary. Expect PatroniFailsafeActive for every node plus the etcd view of quorum-lost; PatroniNoWritablePrimary and PatroniFailoverHappened are neither expected nor allowed. After detection the same leader takes a write on an unchanged timeline and the replicas stay in recovery. The revert starts etcd and puts failsafe_mode back as it was (the key removed when it was absent).
#
# Why every node reports patroni_failsafe_mode_is_active 1, read from the source of Patroni 5.0.0 (the package in the stage3 node image) on 2026-12-23 and seen in the stage3 trials of that day: with the DCS unreachable the leader calls POST /failsafe on every member of the /failsafe key (patroni/ha.py _handle_dcs_error, check_failsafe_topology) and, when all accept, marks itself active; a replica that accepts the call records its time (patroni/api.py do_POST_failsafe, ha.py update_failsafe); either stays active for ttl seconds (Failsafe.is_active), and api.py reports that in /metrics. The /failsafe key is written by the leader with the lock renewal while failsafe_mode is on (dcs/__init__.py update_leader, write_failsafe); patroni_failsafe_member 1 says a member has read a key that names it.
#
# Time to detect counts from the start of inject(), which includes switching failsafe_mode on; extra.etcd_stopped_at is the start of the DCS loss.
#
# pgha, reasoned from the same source, NOT RUN there: the leader's watchdog (mode required, ttl 30, safety_margin 5, so a 25 s timeout) is fed by each successful failsafe check (ha.py _handle_dcs_error, watchdog.keepalive) instead of by the lock renewal, so no reset is expected. The first cycle without quorum has the least slack: loop_wait 10, then up to retry_timeout 10 for the DCS call to fail, then the POSTs (2 s timeout). That sum is below 25 s by a few seconds; whether it holds on the VMs is an assumption. A member that does not accept the call makes the leader demote itself.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("EtcdInsufficientMembers:" "EtcdNoLeader:${ETCD_MEMBERS[0]}" "EtcdMemberAbsent:${ETCD_MEMBERS[1]}" "EtcdMemberAbsent:${ETCD_MEMBERS[2]}")
for _n in "${NODES[@]}"; do EXPECT+=("PatroniFailsafeActive:$_n"); done
# EtcdHighLeaderChanges: the elections during quorum loss and recovery are real (see quorum-lost).
ALLOW=("EtcdHighLeaderChanges:")
STOPPED=0 CHANGED=0 PREV="" TL0="" TL_DURING="" L0="" STOPPED_AT=""

# failsafe_mode of the dynamic configuration: its value, or "absent"
dyn_failsafe() {
  local out v
  out=$(ptl show-config) && [ -n "$out" ] || return 1
  v=$(sed -n 's/^failsafe_mode:[[:space:]]*//p' <<<"$out")
  printf '%s\n' "${v:-absent}"
}
# every node's series METRIC has VALUE, as collected by the lab's backend
all_nodes_at() { [ "$(vm_query "count($1 == $2)")" = "${#NODES[@]}" ]; }
failsafe_ready() { all_nodes_at patroni_failsafe_mode_enabled 1 && all_nodes_at patroni_failsafe_member 1; }
# the timeline of the WAL the node writes now (patronictl needs the DCS)
wal_timeline() { psql_n "$1" -c "SELECT ('x' || left(pg_walfile_name(pg_current_wal_lsn()), 8))::bit(32)::int"; }
dcs_answers() { dyn_failsafe >/dev/null; }

inject() {
  L0=$(leader_name)
  TL0=$(timeline)
  [ -n "$L0" ] && [ -n "$TL0" ] || return 1
  PREV=$(dyn_failsafe) || return 1
  CHANGED=1
  ptl edit-config --force -s failsafe_mode=true >/dev/null || return 1
  wait_until 120 "failsafe_mode and the failsafe topology on every node" failsafe_ready || return 1
  STOPPED=1
  STOPPED_AT=$(now_ts)
  etcd_stop "${ETCD_MEMBERS[1]}" "${ETCD_MEMBERS[2]}"
}
after_detect() {
  local n want got
  for n in "${NODES[@]}"; do
    want=t
    [ "$n" != "$L0" ] || want=f
    got=$(psql_n "$n" -c 'SELECT pg_is_in_recovery()')
    [ "$got" = "$want" ] || { FAILS+=("pg_is_in_recovery() of $n is '${got}' without DCS quorum, expected $want (leader before: $L0)"); return 1; }
  done
  # one implicit transaction: a committed, WAL-logged write that leaves nothing behind
  psql_n "$L0" -c "SET statement_timeout = '10s'; CREATE TABLE public.obenhub_failsafe_probe (); DROP TABLE public.obenhub_failsafe_probe" >/dev/null \
    || { FAILS+=("the leader $L0 did not take a write in failsafe mode"); return 1; }
  TL_DURING=$(wal_timeline "$L0")
  [ "$TL_DURING" = "$TL0" ] || { FAILS+=("timeline of $L0 without DCS quorum is '${TL_DURING}', expected $TL0"); return 1; }
  log "$L0 is still the only writable node, on timeline $TL_DURING"
}
revert() {
  local arg rc=0
  if [ "$STOPPED" = 1 ]; then
    etcd_start "${ETCD_MEMBERS[1]}" "${ETCD_MEMBERS[2]}" || rc=1
    wait_until 120 "etcd healthy again" etcd_healthy || rc=1
  fi
  [ "$CHANGED" = 1 ] || return "$rc"
  # also after a failed start: one member back is enough for quorum, and failsafe_mode must not stay on
  arg=$PREV
  [ "$PREV" != absent ] || arg=null   # edit-config removes a key set to null
  wait_until 120 "the dynamic configuration readable" dcs_answers || return 1
  ptl edit-config --force -s "failsafe_mode=$arg" >/dev/null || return 1
  [ "$(dyn_failsafe)" = "$PREV" ] || { log "failsafe_mode was not restored to $PREV"; return 1; }
  wait_until 120 "failsafe_mode $PREV on every node" all_nodes_at patroni_failsafe_mode_enabled 0 || return 1
  wait_until 120 "failsafe state off on every node" all_nodes_at patroni_failsafe_mode_is_active 0 || return 1
  wait_until 300 "cluster healthy again" cluster_healthy || return 1
  return "$rc"
}
extra_checks() {
  local l1 tl1
  l1=$(leader_name)
  tl1=$(timeline)
  log "leader before: ${L0:-?}, after: ${l1:-?}; timeline before: ${TL0:-?}, after: ${tl1:-?}"
  EXTRA_JSON=$(jq -n -c --arg l0 "$L0" --arg l1 "$l1" --arg prev "$PREV" --arg at "$STOPPED_AT" \
    --argjson tl0 "${TL0:-0}" --argjson tld "${TL_DURING:-0}" --argjson tl1 "${tl1:-0}" \
    '{leader_before: $l0, leader_after: $l1, timeline_before: $tl0, timeline_without_quorum: $tld, timeline_after: $tl1, failsafe_mode_before: $prev, etcd_stopped_at: $at}')
  [ -n "$L0" ] && [ "$l1" = "$L0" ] && [ "$tl1" = "$TL0" ] || FAILS+=("expected no failover: leader ${L0:-?} then ${l1:-?}, timeline ${TL0:-?} then ${tl1:-?}")
}
run_scenario failsafe-active
