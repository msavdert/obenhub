#!/usr/bin/env bash
# Scenario standby-restart: the instance of the standby CDB19_STBY on ora-dg-stby is restarted (SHUTDOWN IMMEDIATE, then STARTUP MOUNT, as sysdba with operating-system authentication, in one SQL*Plus session; the way restore-roles.sh starts an instance). Only the standby is touched, never the primary: the primary stays open and keeps shipping redo, the observer sees the standby come back. With the standby down the pair is briefly unsynchronised; the restart is kept short so that the 1 to 3 minute holds of the Data Guard rules do not elapse.
# Expectation, derived from packs/oracledb-dg/rules.yml and queries.yaml: after STARTUP the first collection of the sql_query receiver (C##OBENHUB_DG as SYSDG on the mounted standby, 15 s) reports oracledb.instance.age below 300 for CDB19_STBY, and OracleInstanceRestarted (no hold) fires for it; it stays firing until the age passes 300 s, about 5.5 minutes after the start with the evaluation and delivery delay (about 4.5 minutes after the revert begins), so RESOLVE_TIMEOUT is 15 minutes (tail plus margin). This run is also the check that SYSDG can read V$INSTANCE on a mounted standby (the series would be absent otherwise).
# ALLOW: OracleProtectionDegraded for CDB19 (the primary's protection level falls below MAXIMUM AVAILABILITY while its only standby is down; delivered, firing and resolved once, in the first complete smoke run of 2026-12-03, with the standby down about 40 s). Not seen in that run, so not allowed: OracleStandbyApplyStopped, OracleFastStartFailoverNotSynchronized, OracleTargetAbsent, OracleStandbyLag.
# The restart is one SQL*Plus session with `whenever sqlerror continue`: SHUTDOWN IMMEDIATE on a mounted standby prints ORA-01109 (database not open) and goes on to dismount and stop, but the shared ora_sql wrapper sets `whenever sqlerror exit 1`, which ends the session at that error and left the instance half shut down in the first smoke run (alert log: ORA-1109 during ALTER DATABASE CLOSE NORMAL, pmon alive, no progress; recovered with SHUTDOWN ABORT and STARTUP MOUNT of the standby).
# Revert: if the instance is not MOUNTED (a failed or interrupted restart) STARTUP MOUNT, or ALTER DATABASE MOUNT from STARTED, three attempts, from the shared exit trap (idempotent; the instance is left alone when it is already up); then wait for redo apply to run under the broker (the broker restarts it on its own, an explicit APPLY-ON is issued only when it did not within 120 s) and for the pair to be healthy.
# shellcheck disable=SC1091,SC2016,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("OracleInstanceRestarted:$STANDBY_SID")
ALLOW=("OracleProtectionDegraded:$PRIMARY_SID")
DETECT_DEADLINE=420
RESOLVE_TIMEOUT=900
HOLD_AFTER_DETECT=0

STOP_AT="" UP_AT="" APPLY_BACK_AT="" APPLY_ON_CMD="no"
UPTIME_BEFORE="" STATE_AFTER=""

standby_status() { ora_sql "$STANDBY_SID" <<<'SELECT status FROM v$instance;' 2>/dev/null; }
standby_mounted() { [ "$(standby_status)" = MOUNTED ]; }
uptime_s() { ora_sql "$STANDBY_SID" <<<'SELECT ROUND((SYSDATE - startup_time) * 86400) FROM v$instance;' | tr -d '[:space:]'; }
# bring_up: STARTUP MOUNT on a stopped instance, ALTER DATABASE MOUNT on a started one, nothing on a mounted one
bring_up() {
  local st
  st=$(standby_status)
  case "$st" in
    MOUNTED | OPEN) return 0 ;;
    STARTED) ora_sql "$STANDBY_SID" <<<'ALTER DATABASE MOUNT;' >/dev/null ;;
    *) ora_sql "$STANDBY_SID" <<<'STARTUP MOUNT' >/dev/null ;;
  esac
  standby_mounted
}

eval "$(declare -f lab_precondition | sed '1s/^lab_precondition/base_pre/')"
lab_precondition() {
  base_pre || return 1
  standby_mounted || { PRE_ERR="$STANDBY_SID is not MOUNTED: $(standby_status)"; return 1; }
  sync_ok || { PRE_ERR="the pair is not SYNCHRONIZED with fast-start failover (a standby restart would make it worse)"; return 1; }
  [ "$(vm_query "count(last_over_time(oracledb.instance.age{service.instance.id=\"$STANDBY_SID\"}[1m]) > 300)")" = 1 ] || { PRE_ERR="VictoriaMetrics holds no oracledb.instance.age above 300 for $STANDBY_SID (queries.yaml deployed? lab:oracle:collector; or the standby started less than 5 minutes ago)"; return 1; }
  UPTIME_BEFORE=$(uptime_s)
  log "standby uptime before: ${UPTIME_BEFORE}s"
}

inject() {
  STOP_AT=$(date +%s)
  # SHUTDOWN IMMEDIATE on a mounted database prints ORA-01109 before it goes on; the shared ora_sql exits on the first error, which in the first smoke run left the instance half shut down (alert log: ORA-1109 during ALTER DATABASE CLOSE NORMAL, pmon alive, no further progress), hence whenever sqlerror continue here
  ora_sql "$STANDBY_SID" <<<$'whenever sqlerror continue\nSHUTDOWN IMMEDIATE\nSTARTUP MOUNT' >/dev/null || { FAILS+=("SHUTDOWN IMMEDIATE and STARTUP MOUNT on $STANDBY_SID did not complete"); return 1; }
  UP_AT=$(date +%s)
  standby_mounted || { FAILS+=("$STANDBY_SID is not MOUNTED after the restart"); return 1; }
  log "standby restarted in $((UP_AT - STOP_AT))s, uptime now $(uptime_s)s"
}
revert() {
  [ -n "$STOP_AT" ] || return 0
  retry bring_up || { FAILS+=("$STANDBY_SID could not be brought to MOUNTED three times: it may be left down (lab/oracle/scripts/restore-roles.sh status)"); return 1; }
  [ -n "$UP_AT" ] || UP_AT=$(date +%s)
  if ! wait_until 120 "apply running under the broker" apply_running; then
    APPLY_ON_CMD=yes
    retry dg "$PRIMARY_SID" "edit database $STANDBY_SID set state='APPLY-ON'" || { FAILS+=("apply did not resume and APPLY-ON failed three times"); return 1; }
  fi
  wait_until 600 "apply running and pair healthy" healthy_pair || { FAILS+=("pair not healthy 600 s after the restart"); return 1; }
  APPLY_BACK_AT=$(date +%s)
  STATE_AFTER=$(dg "$PRIMARY_SID" 'show configuration' | grep -E -o 'SUCCESS|WARNING|ERROR' | head -n1)
}

extra_checks() {
  local a=${STOP_AT:-} b=${APPLY_BACK_AT:-} hb up
  [ -n "$a" ] && [ -n "$b" ] || return 0
  hb=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$STANDBY_SID\"}" "$a" "$b" 15) || hb=null
  up=$(series_max "oracledb.instance.age{service.instance.id=\"$STANDBY_SID\"}" "$a" "$(date +%s)") || up=null
  EXTRA_JSON=$(jq -n -c --argjson a "$a" --argjson u "${UP_AT:-null}" --argjson b "$b" --argjson hb "${hb:-null}" --argjson up "${up:-null}" \
    --arg ub "$UPTIME_BEFORE" --arg apply_on "$APPLY_ON_CMD" --arg st "$STATE_AFTER" \
    '{shutdown_epoch: $a, mounted_epoch: $u, apply_back_epoch: $b, restart_s: ($u - $a), apply_back_s: ($b - $u),
      uptime_before_s: ($ub | tonumber? // null), heartbeat_standby: $hb, uptime_series: $up,
      explicit_apply_on_needed: $apply_on, configuration_after: $st}')
  log "extra: $EXTRA_JSON"
}
run_scenario standby-restart
