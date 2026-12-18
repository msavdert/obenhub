#!/usr/bin/env bash
# Scenario pair-down: both databases of the CDB19 pair go down, the primary first. Stage 1: the fast-start failover observer is stopped (as in observer-stopped), then the primary instance CDB19 is shut down with SHUTDOWN IMMEDIATE; without an observer nothing fails over, so the mounted standby is the only database that reports. Stage 2, after the alerts of stage 1 are delivered: the instance of CDB19_STBY is shut down too, so no database of the pair reports.
# Expectation, derived from packs/oracledb-dg/rules.yml: stage 1, the standby still sends oracledb.collection.heartbeat and no database is PRIMARY and open, so OracleNoPrimary (1 m window, hold 1 m) fires for the cluster, and the heartbeat of CDB19 is gone, so OracleTargetAbsent (2 m window, hold 1 m) fires for CDB19; stage 2, OracleTargetAbsent fires for CDB19_STBY, and OracleNoPrimary must keep firing: its gate is the inventory and the live Collector, not a heartbeat of the cluster (the heartbeat-gated version resolved 77 to 88 s after the standby was down, trials of 2026-12-17). This is the firing path of both rules.
# Checked: OracleNoPrimary does not resolve while both databases are down. after_detect watches RESOLVED_WAIT seconds after the standby was down and the run fails when a resolved notification of OracleNoPrimary arrives in that time (the pair is down and no primary exists, so a resolved notification would claim the opposite); extra.no_primary_resolved_while_down_s is its delay after the standby was down, null when it kept firing (the expected value).
# ALLOW: see the list below, each with its reason.
# Guard: roles_preflight in lib-roles.sh (pair healthy, roles, SYNCHRONIZED, broker settings, no backup running or due).
# Revert: from the shared exit trap, from every stage (observer stopped only, one or both instances down or stuck in the shutdown): an instance this run began to stop and that cannot be read is ended with SHUTDOWN ABORT; restore_roles in scripts/restore-roles.sh mounts CDB19, then CDB19_STBY, and opens CDB19; only when restore_roles returned 0 and the states read again show CDB19 open as primary and CDB19_STBY mounted as standby is the observer started, so that nothing can fail over while the databases come up; otherwise the run fails with the observer stopped and the safety net armed; then roles_settled in lib-roles.sh and the open modes of the pluggable databases as before. Safety net: the transient user timer obenhub-pair-restore runs restore-roles.sh, which does the same, when this shell cannot (lib-roles.sh).
# shellcheck disable=SC1091,SC2034,SC2016
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-backup.sh"
. "$(dirname "${BASH_SOURCE[0]}")/../scripts/restore-roles.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-roles.sh"

EXPECT=("OracleNoPrimary:" "OracleTargetAbsent:$PRIMARY_SID" "OracleTargetAbsent:$STANDBY_SID")
# Evidence for each entry: two trials of 2026-12-17 (21:35 to 21:50 and 21:54 to 22:09 UTC), ALERTS of the lab VictoriaMetrics
# for those windows (max by alertname, instance and state, step 15 s), read 2026-12-18.
# OracleStandbyDataStale for CDB19_STBY: no redo arrives in stage 1 (lab limit 60 s for 2 m); firing in both (21:57:45-21:58:30 in the second).
# OracleInstanceRestarted, both: the revert starts both instances; firing in both (22:02:15 and 22:02:45 in the second).
# OracleProtectionDegraded for CDB19: open again before the standby is synchronised (hold 1 m); pending 60 s in both
#   (22:02:15-22:03:00 in the second).
# OracleFastStartFailoverObserverMissing for CDB19: stage 1 stops the observer while the primary is still open, and the
#   revert opens the primary before it starts the observer (hold 2 m); pending 90 s in the first and 75 s in the second
#   (22:02:15-22:03:15), a true alert when SHUTDOWN IMMEDIATE takes longer.
# Not allowed: OracleFastStartFailoverNotSynchronized (pending at most 45 s of its 2 m).
ALLOW=("OracleStandbyDataStale:$STANDBY_SID" "OracleInstanceRestarted:$PRIMARY_SID" "OracleInstanceRestarted:$STANDBY_SID" "OracleProtectionDegraded:$PRIMARY_SID" "OracleFastStartFailoverObserverMissing:$PRIMARY_SID")
STAGE1_WAIT=420
STOP_TIMEOUT=240
DETECT_DEADLINE=1200
HOLD_AFTER_DETECT=0
RESOLVED_WAIT=240
# OracleInstanceRestarted lasts 300 s after the start
SETTLE_TIMEOUT=600
RESTORE_TIMEOUT=900
RUN_WINDOW=40
BK_NEAR_BEFORE=$RUN_WINDOW
BK_WAIT_CLEAR=$(((BK_NEAR_BEFORE + BK_NEAR_AFTER + 1) * 60))
# The net fires NET_DELAY seconds after arm_net, which is the first line of inject: the pre-flight (BK_WAIT_CLEAR, the
# Alertmanager wait) comes before it and is not counted. The net firing before the run ends is the danger (it finds the
# lock taken, exits 3 and never retries); too late only delays a self-restore. Every wait at its maximum, in run order
# (REMOTE_TIMEOUT bounds each remote command; a sum, although DETECT_DEADLINE starts at the inject, so it is an upper bound):
#   inject: observer stop and observer_gone (2 x REMOTE_TIMEOUT), the primary down (STOP_TIMEOUT + 60 s wait), STAGE1_WAIT,
#     the standby state read (REMOTE_TIMEOUT), the standby down (STOP_TIMEOUT + 60 s wait)
#   DETECT_DEADLINE (lib-core.sh)
#   after_detect: RESOLVED_WAIT, two state reads (2 x REMOTE_TIMEOUT); HOLD_AFTER_DETECT is 0
#   revert: state_settled 60 s per database (2 x 60), restore_roles (RESTORE_TIMEOUT + RR_OVERRUN), the observer start
#     (observer_active 2 x REMOTE_TIMEOUT, retry 3 x REMOTE_TIMEOUT and 2 x 15 s), roles_settled (ROLES_SETTLED_MAX),
#     pdbs_back 120 s
#   harness after the revert: one RESOLVE_TIMEOUT per EXPECT entry (3, lib-core.sh), SETTLE_TIMEOUT, then 300 s margin
#     (the sleep of 25 s, the alert queries and the single remote commands that overrun a wait)
NET_UNIT=obenhub-pair-restore
NET_DELAY=$((2 * REMOTE_TIMEOUT + (STOP_TIMEOUT + 60) + STAGE1_WAIT + REMOTE_TIMEOUT + (STOP_TIMEOUT + 60) \
  + DETECT_DEADLINE \
  + RESOLVED_WAIT + 2 * REMOTE_TIMEOUT \
  + 2 * 60 + RESTORE_TIMEOUT + RR_OVERRUN + (2 * REMOTE_TIMEOUT + 3 * REMOTE_TIMEOUT + 30) + ROLES_SETTLED_MAX + 120 \
  + ${#EXPECT[@]} * RESOLVE_TIMEOUT + SETTLE_TIMEOUT + 300))

OBS_AT="" P_STOP_AT="" P_DOWN_AT="" S_STOP_AT="" S_DOWN_AT="" NP_RESOLVED="" REVERT_AT="" OBS_BACK_AT="" ABORTED=""
PDBS_BEFORE="" PDBS_AFTER="" DOWN_STATE=""

pdb_modes() { ora_sql "$PRIMARY_SID" <<<"SELECT name || '=' || open_mode FROM v\$pdbs ORDER BY con_id;" | tr -d '\r' | paste -sd ';' -; }
pdbs_back() { PDBS_AFTER=$(pdb_modes) && [ "$PDBS_AFTER" = "$PDBS_BEFORE" ]; }
is_down() { [ "$(inst_state "$1")" = DOWN ]; }
# stop_instance SID: a clean shutdown; SHUTDOWN IMMEDIATE of a mounted database prints ORA-01109 and goes on, so errors do
# not end the session (standby-restart.sh) and the verdict is the missing instance process
stop_instance() {
  REMOTE_TIMEOUT=$STOP_TIMEOUT ora_sql "$1" <<<$'whenever sqlerror continue\nSHUTDOWN IMMEDIATE' >/dev/null
  wait_until 60 "$1 down" is_down "$1"
}
stage1_delivered() { [ -n "$(first_record firing OracleNoPrimary "" "$T_INJECT")" ] && [ -n "$(first_record firing OracleTargetAbsent "$PRIMARY_SID" "$T_INJECT")" ]; }
no_primary_resolved() { NP_RESOLVED=$(resolution_record OracleNoPrimary "" "$T_INJECT") && [ -n "$NP_RESOLVED" ]; }
# state_settled SID: DOWN, or a readable state with no shutdown pending (a half stopped instance answers with an error or SHUTDOWN_PENDING YES)
state_settled() {
  case $(inst_state "$1") in
    DOWN) true ;;
    STARTED* | MOUNTED\|*\|* | OPEN\|*\|*) [ "$(ora_sql "$1" <<<'SELECT shutdown_pending FROM v$instance;' | tr -d '[:space:]')" = NO ] ;;
    *) false ;;
  esac
}

# observer_gone: pgrep's own exit status, read on the observer VM ("rc=N"), as inst_state in restore-roles.sh does:
# 1 only when pgrep ran and found no observer process; a failing ssh, sudo or timeout gives no rc line (status 2)
observer_gone() {
  local out rcl
  out=$(rn "$OBSERVER_HOST" sh -c 'pgrep -u oracle -f "$1" >/dev/null; echo "rc=$?"' _ /u01/app/oracle/dg/cdb19/fsfo.dat 2>/dev/null) || return 2
  rcl=$(grep '^rc=' <<<"$out" | tail -n 1)
  case $rcl in rc=0) return 0 ;; rc=1) return 1 ;; *) return 2 ;; esac
}
# in_lab_roles: CDB19 the open primary and CDB19_STBY a mounted physical standby, read again
in_lab_roles() { [ "$(inst_state "$PRIMARY_SID")" = 'OPEN|PRIMARY|READ WRITE' ] && [ "$(inst_state "$STANDBY_SID")" = 'MOUNTED|PHYSICAL STANDBY|MOUNTED' ]; }

lab_precondition() {
  roles_preflight || return 1
  PDBS_BEFORE=$(pdb_modes) && [ -n "$PDBS_BEFORE" ] || { PRE_ERR="cannot read the pluggable databases of $PRIMARY_SID"; return 1; }
}

inject() {
  local rc=0 st
  arm_net || { FAILS+=("safety net not armed: $NET_NOTE"); return 1; }
  OBS_AT=$(date +%s)
  rn "$OBSERVER_HOST" systemctl stop "$OBSERVER_UNIT" || { FAILS+=("stopping $OBSERVER_UNIT failed"); return 1; }
  observer_gone; rc=$?
  # 1 = no such process; an observer that still runs could fail over, an unreadable VM proves nothing
  [ "$rc" = 1 ] || { FAILS+=("the observer still runs after the stop, or cannot be checked (status $rc): the primary is not stopped"); return 1; }
  P_STOP_AT=$(date +%s)
  stop_instance "$PRIMARY_SID" || { FAILS+=("$PRIMARY_SID is not down after SHUTDOWN IMMEDIATE"); return 1; }
  P_DOWN_AT=$(date +%s)
  log "stage 1: observer stopped, $PRIMARY_SID down in $((P_DOWN_AT - P_STOP_AT)) s"
  wait_until "$STAGE1_WAIT" "OracleNoPrimary and OracleTargetAbsent for $PRIMARY_SID delivered" stage1_delivered || { FAILS+=("stage 1 alerts not both delivered ${STAGE1_WAIT}s after $PRIMARY_SID went down"); return 1; }
  st=$(inst_state "$STANDBY_SID")
  [ "$st" = 'MOUNTED|PHYSICAL STANDBY|MOUNTED' ] || { FAILS+=("$STANDBY_SID changed while $PRIMARY_SID was down: $st"); return 1; }
  S_STOP_AT=$(date +%s)
  stop_instance "$STANDBY_SID" || { FAILS+=("$STANDBY_SID is not down after SHUTDOWN IMMEDIATE"); return 1; }
  S_DOWN_AT=$(date +%s)
  log "stage 2: $STANDBY_SID down in $((S_DOWN_AT - S_STOP_AT)) s"
}

after_detect() {
  if wait_until "$RESOLVED_WAIT" "OracleNoPrimary resolved while both databases are down" no_primary_resolved; then
    log "OracleNoPrimary resolved at $NP_RESOLVED with both databases down"
    FAILS+=("OracleNoPrimary resolved at $NP_RESOLVED while both databases were down and no primary existed")
  else
    NP_RESOLVED=""; log "OracleNoPrimary still firing with both databases down for ${RESOLVED_WAIT}s"
  fi
  DOWN_STATE="$(inst_state "$PRIMARY_SID") / $(inst_state "$STANDBY_SID")"
  [ "$DOWN_STATE" = 'DOWN / DOWN' ]
}

revert() {
  local rc=0 sid
  [ -n "$OBS_AT" ] || { cancel_net; return; }
  REVERT_AT=$(date +%s)
  for sid in ${P_STOP_AT:+"$PRIMARY_SID"} ${S_STOP_AT:+"$STANDBY_SID"}; do
    wait_until 60 "$sid down or running, not in between" state_settled "$sid" && continue
    log "$sid is stuck in its shutdown: SHUTDOWN ABORT"
    ABORTED="$ABORTED$sid "
    ora_sql "$sid" <<<'SHUTDOWN ABORT' >/dev/null || log "SHUTDOWN ABORT on $sid returned an error"
  done
  # the observer is started only on the pair in its lab roles: with a mounted or a second primary it could fail over
  local rr=0
  restore_roles || rr=$?
  if [ "$rr" != 0 ] || ! in_lab_roles; then
    FAILS+=("restore_roles status $rr (${RR_LAST_ERR:-roles not as in the lab}); the observer is NOT started; run lab/oracle/scripts/restore-roles.sh, which starts it once the roles are back")
    log "the safety net $NET_UNIT stays armed"
    return 1
  fi
  rr_start_observer || { FAILS+=("starting $OBSERVER_UNIT failed three times: the observer may be left stopped"); rc=1; }
  OBS_BACK_AT=$(date +%s)
  roles_settled || rc=1
  wait_until 120 "pluggable databases open as before" pdbs_back || { FAILS+=("pluggable databases of $PRIMARY_SID after the revert: '$PDBS_AFTER', before: '$PDBS_BEFORE'"); rc=1; }
  if [ "$rc" = 0 ]; then
    cancel_net || { FAILS+=("safety net not cancelled: $NET_NOTE"); rc=1; }
  else
    log "revert failed: the safety net $NET_UNIT stays armed (restore-roles.sh at +${NET_DELAY}s)"
  fi
  return "$rc"
}

extra_checks() {
  local seen hbp hbs np=""
  [ -n "$P_DOWN_AT" ] || return 0
  seen=$(alert_log "$T_START" "$T_END") || seen=null
  hbp=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}" "$P_DOWN_AT" "$REVERT_AT" 15) || hbp=null
  hbs=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$STANDBY_SID\"}" "$P_DOWN_AT" "${S_DOWN_AT:-$REVERT_AT}" 15) || hbs=null
  [ -z "$NP_RESOLVED" ] || [ -z "$S_DOWN_AT" ] || np=$(($(date -u -d "$NP_RESOLVED" +%s) - S_DOWN_AT))
  EXTRA_JSON=$(jq -n -c --argjson o "$OBS_AT" --argjson pd "$P_DOWN_AT" --arg ps "$P_STOP_AT" --arg ss "$S_STOP_AT" --arg sd "$S_DOWN_AT" --argjson rv "$REVERT_AT" \
    --arg np "$np" --arg ds "$DOWN_STATE" --arg ab "$ABORTED" --arg mount "$RR_MOUNT_AT" --arg open "$RR_RESTORED_AT" --arg ob "$OBS_BACK_AT" --arg ok "$HEALTHY_AT" \
    --argjson seen "${seen:-null}" --argjson hbp "${hbp:-null}" --argjson hbs "${hbs:-null}" --arg pb "$PDBS_BEFORE" --arg pa "$PDBS_AFTER" \
    --argjson restarted "$COLLECTOR_RESTARTED" --arg reason "$COLLECTOR_RESTART_REASON" --arg sb "$STATE_BEFORE" --arg sa "$STATE_AFTER" --argjson net "$(net_json)" \
    'def n: if . == "" then null else tonumber end; def since(b): if . == "" then null else tonumber - b end;
     {observer_stopped_epoch: $o, primary_down_epoch: $pd, primary_shutdown_s: ($pd - ($ps | tonumber)), standby_down_epoch: ($sd | n),
      standby_shutdown_s: (if $sd == "" then null else ($sd | tonumber) - ($ss | tonumber) end), states_before_revert: $ds,
      no_primary_resolved_while_down_s: ($np | n), shutdown_aborted: ($ab | split(" ") | map(select(length > 0))),
      revert_epoch: $rv, primary_mounted_s: ($mount | since($rv)), primary_open_s: ($open | since($rv)), observer_back_s: ($ob | since($rv)), healthy_s: ($ok | since($rv)),
      heartbeat_primary_while_down: $hbp, heartbeat_standby_stage1: $hbs, alerts_seen: $seen, pdbs_before: $pb, pdbs_after: $pa,
      collector_restarted: $restarted, collector_restart_reason: $reason, instance_states_before: $sb, instance_states_after: $sa, safety_net: $net}')
  log "extra: $EXTRA_JSON"
}
run_scenario pair-down
