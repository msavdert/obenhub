#!/usr/bin/env bash
# Scenario long-active-call: in PDB19 of the CDB19 primary on ora-au-lab one session runs a single PL/SQL block that computes in a loop (on CPU, no DML, no sleep, so no transaction and no idle wait) for HOLD_CAP seconds, in a transient systemd unit (obenhub-long-active-call, CPUQuota 50 %, so one vCPU of the four is at most half used) as a bequeath sysdba sqlplus (OS authentication, no password). Its call is ACTIVE in V$SESSION and LAST_CALL_ET grows with the clock. The revert is systemctl stop. No lab object is created in the database.
# Alongside it, in a second unit (obenhub-long-active-call-rman), RMAN runs one `sql` command, the same CPU loop for RMAN_SECS (200) seconds, as the operating system user oracle: its session is PROGRAM rman@host, ACTIVE in the CDB root with a LAST_CALL_ET that grows past the 60 s lab limit and its 45 s window. The exclusion of RMAN sessions is shown by the series of the root container: oracledb.call.oldest_active_age of CDB$ROOT must stay 0 for the whole run, and OracleLongActiveCall must not fire for it (the ALERTS series carries oracledb.container.name). Why not BACKUP VALIDATE, the more natural RMAN call: measured 2026-12-05, V$RMAN_BACKUP_JOB_DETAILS lists a BACKUP VALIDATE of the database as a job of INPUT_TYPE DB FULL, and one that is stopped is FAILED, so it set OracleBackupFailed (critical, both kinds) on the lab until a completed job followed, and a completed one counted as a fresh database backup for OracleBackupStale. The pack leaves such a job out since 2026-12-31 (packs/oracledb-backup/queries.yaml); the scenario keeps the `sql` command, which is no backup job.
# Expectation, derived from packs/oracledb-dg/rules.yml and queries-primary.yaml: the sql_query/primary_account receiver (C##OBENHUB_DG as SYSDG, 15 s) reports oracledb.call.oldest_active_age for PDB19 (V$SESSION read from the root, CON_ID 3), the age grows with the clock, and OracleLongActiveCall fires for CDB19 as warning once the lowest of three 15 s points is above the lab limit (60 s, inventory.yml), about 105 s after the call started, and as critical above 180 s (about 225 s). EXPECT matches alertname and instance, not severity: the critical tier is waited for in after_detect and both delivery times are recorded. OracleLongTransaction must NOT fire (the block has no transaction: oracledb.transaction.oldest_age stays 0, asserted from the series and from the notifications); no other alert is expected.
# Guard: besides the shared pre-flight (pair healthy, receivers flowing) lib-long.sh requires PDB19 READ WRITE, the units absent, no transaction in PDB19 and no session with the lab module, the receiver reporting both new series for PDB19 at 0, and the lab limits 60 / 180 recorded.
# Revert: from the shared exit trap (also on Ctrl-C and when the inject failed half way), idempotent, three attempts: systemctl stop of both units, then wait until no session with the lab module and no RMAN session is left, and the pair healthy. If a unit cannot be stopped the loop ends by itself HOLD_CAP seconds after its start and RMAN ends with its command.
# shellcheck disable=SC1091,SC2016,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-long.sh"

EXPECT=("OracleLongActiveCall:$PRIMARY_SID")
ALLOW=()
DETECT_DEADLINE=360
HOLD_AFTER_DETECT=30

PDB=PDB19
UNIT=obenhub-long-active-call
RMAN_UNIT=obenhub-long-active-call-rman
OWNER=LAB_LONGCALL_NONE
TAB=none
MODULE=lab-long-active-call
HOLD_CAP=600
LIM_WARN=60
LIM_CRIT=180

CON="" UNIT_TRIED="" START_AT="" CALL_AT="" STOP_AT="" LAG_BEFORE="" LAG_DURING="" LAG_AFTER=""
CALL_SECS=null SESSION_ROW="" SEV_WARN_AT="" SEV_CRIT_AT="" WARN_SECS=null CRIT_SECS=null TXN_ALERT=false TXN_PEAK=none
ROOT_SAMPLES=0 RMAN_ROW="" RMAN_ET_MAX=0 ROOT_PEAK=none RMAN_ALERT_SERIES=null RMAN_OK=false SESS_GONE_SECS=null

# the holder: one call that computes for CAP seconds (SYSDATE arithmetic on the database clock, so a slow CPU does not lengthen it)
read -r -d '' HOLDER <<'HOLDER_EOF'
sqlplus -s -L '/ as sysdba' <<SQL
alter session set container=$PDB;
set serveroutput on
declare
  t0 date := sysdate;
  n number := 0;
begin
  dbms_application_info.set_module('$MODULE', null);
  while (sysdate - t0) * 86400 < $CAP loop
    n := n + sqrt(n + 1);
  end loop;
  dbms_output.put_line('LOOP_DONE n=' || n);
end;
/
exit
SQL
HOLDER_EOF
# the RMAN run: one sql command, no backup job (see the header); the loop is the holder's, on the database clock
RMAN_SECS=200
read -r -d '' RMAN_RUN <<'RMAN_EOF'
cd /tmp && rman target / <<R
sql "begin declare t0 date := sysdate; n number := 0; begin while (sysdate - t0) * 86400 < $RMAN_SECS loop n := n + sqrt(n + 1); end loop; end; end;";
R
RMAN_EOF
rman_unit_state() { rn "$PRIMARY_HOST" systemctl show -p ActiveState --value "$RMAN_UNIT"; }
rman_unit_down() { case $(rman_unit_state) in inactive | failed) true ;; *) false ;; esac; }
stop_units() { rn "$PRIMARY_HOST" systemctl stop "$UNIT" "$RMAN_UNIT" >/dev/null 2>&1; unit_down && rman_unit_down; }
# RMAN sessions of the database: "<count>|<max last_call_et of the ACTIVE ones>"
rman_sessions() { ora_sql "$PRIMARY_SID" <<<"SELECT COUNT(*) || '|' || NVL(MAX(CASE WHEN status = 'ACTIVE' THEN last_call_et END), 0) FROM v\$session WHERE LOWER(program) LIKE 'rman@%';" | tr -d '[:space:]'; }
active_rman_et() { local r; r=$(rman_sessions); echo "${r#*|}"; }
no_rman() { [ "${1:-$(rman_sessions)}" = "0|0" ]; }
call_running() { [ "$(session_row | cut -d'|' -f1)" = ACTIVE ]; }
no_lab_session() { [ "$(module_sessions)" = 0 ] && no_rman; }

eval "$(declare -f lab_precondition | sed '1s/^lab_precondition/base_pre/')"
lab_precondition() {
  local s
  base_pre || return 1
  long_preflight || return 1
  s=$(rn "$PRIMARY_HOST" systemctl show -p LoadState --value "$RMAN_UNIT")
  [ "$s" = not-found ] || { PRE_ERR="the unit $RMAN_UNIT already exists on $PRIMARY_HOST (load state '$s'; stop it first)"; return 1; }
  no_rman || { PRE_ERR="an RMAN session already exists on $PRIMARY_SID: not ours, the exclusion check needs a quiet start"; return 1; }
  log "PDB19 is CON_ID $CON, no transaction, receiver reports 0 for both series; limits $LIM_WARN / $LIM_CRIT"
}

inject() {
  UNIT_TRIED=1
  START_AT=$(date +%s)
  LAG_BEFORE=$(lag_pair)
  start_holder "$UNIT" "$HOLDER" --property=CPUQuota=50% || { FAILS+=("systemd-run of the holder unit failed"); return 1; }
  rn "$PRIMARY_HOST" systemd-run --unit="$RMAN_UNIT" --collect --quiet --uid=oracle \
    --property=MemoryMax=1G --property=TasksMax=100 --property=CPUWeight=20 \
    --setenv=ORACLE_SID="$PRIMARY_SID" --setenv=ORACLE_HOME="$(oracle_home)" --setenv=PATH="/usr/bin:/bin" --setenv=RMAN_SECS="$RMAN_SECS" --property=CPUQuota=50% \
    bash -c 'export PATH="$ORACLE_HOME/bin:$PATH"; '"$RMAN_RUN" || { FAILS+=("systemd-run of the RMAN unit failed"); return 1; }
  wait_until 120 "the holder's call ACTIVE in $PDB" call_running || { FAILS+=("no ACTIVE session with module $MODULE within 120 s of the holder start"); return 1; }
  CALL_AT=$(date +%s)
  CALL_SECS=$((CALL_AT - START_AT))
  unit_alive || { FAILS+=("the holder unit is not active"); return 1; }
  SESSION_ROW=$(session_row)
  log "call running after ${CALL_SECS}s; session '$SESSION_ROW'"
  case $SESSION_ROW in ACTIVE\|*\|no-txn) ;; *) FAILS+=("the holder session is not ACTIVE without a transaction: '$SESSION_ROW'"); return 1 ;; esac
  [ "$(txn_count)" = 0 ] || { FAILS+=("a transaction is open in $PDB: the call must have none"); return 1; }
  # sample the RMAN channel until it has been ACTIVE for 100 s (past the 60 s limit and the 45 s window, so a missing exclusion would have shown) or RMAN ends
  while [ "$RMAN_ET_MAX" -lt 100 ] && ! rman_unit_down && [ $(($(date +%s) - CALL_AT)) -lt 240 ]; do
    sample_rman
    sleep 5
  done
  log "RMAN channel sampled up to ${RMAN_ET_MAX}s of LAST_CALL_ET"
  return 0
}
# the RMAN channel is sampled while the holder's alert is awaited: its highest LAST_CALL_ET, from V$SESSION
sample_rman() { local e; e=$(active_rman_et); [[ $e =~ ^[0-9]+$ ]] && [ "$e" -gt "$RMAN_ET_MAX" ] && RMAN_ET_MAX=$e; true; }
after_detect() {
  local rc=0 base=${CALL_AT:-$START_AT} now
  # the warning tier may be delivered first; the critical one follows within the window
  while ! severity_seen OracleLongActiveCall "$PRIMARY_SID" "$T_INJECT" critical; do
    sample_rman
    [ $(($(date +%s) - base)) -lt 400 ] || break
    sleep 5
  done
  severity_seen OracleLongActiveCall "$PRIMARY_SID" "$T_INJECT" critical || { FAILS+=("OracleLongActiveCall was not delivered as critical"); rc=1; }
  SEV_WARN_AT=$(first_firing_epoch OracleLongActiveCall warning "$T_INJECT") || SEV_WARN_AT=""
  SEV_CRIT_AT=$(first_firing_epoch OracleLongActiveCall critical "$T_INJECT") || SEV_CRIT_AT=""
  [ -z "$SEV_WARN_AT" ] || WARN_SECS=$((SEV_WARN_AT - base))
  [ -z "$SEV_CRIT_AT" ] || CRIT_SECS=$((SEV_CRIT_AT - base))
  log "delivered: warning ${WARN_SECS}s, critical ${CRIT_SECS}s after the call started"
  now=$(date +%s)
  # RMAN exclusion: the channel session has been ACTIVE for longer than the warning limit and its window, yet the root container never rose above 0
  ROOT_PEAK=$(series_peak "oracledb.call.oldest_active_age{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"CDB\$ROOT\"}" "$base" "$now") || ROOT_PEAK=none
  RMAN_ALERT_SERIES=$(curl -fsS "$VM/api/v1/query" --data-urlencode "query=count(count_over_time(ALERTS{alertname=\"OracleLongActiveCall\",oracledb.container.name=\"CDB\$ROOT\"}[$((now - base + 60))s]))" | jq -r '.data.result[0].value[1] // "0"') || RMAN_ALERT_SERIES=null
  RMAN_ROW=$(ora_sql "$PRIMARY_SID" <<<"SELECT MAX(module) || '|' || MAX(last_call_et) || '|' || MAX(con_id) FROM v\$session WHERE LOWER(program) LIKE 'rman@%' AND status = 'ACTIVE';" | tr -d '\r' | sed 's/^ *//; s/ *$//')
  log "RMAN: highest ACTIVE LAST_CALL_ET sampled ${RMAN_ET_MAX}s, now '$RMAN_ROW'; root container series peak '$ROOT_PEAK'; ALERTS series for the root '$RMAN_ALERT_SERIES'"
  # the check is not vacuous only when the root series existed while RMAN ran: samples of it in the window, from the export API
  ROOT_SAMPLES=$(series_stats "oracledb.call.oldest_active_age{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"CDB\$ROOT\"}" "$base" "$now" 15 | jq -r '.samples // 0') || ROOT_SAMPLES=0
  if [ "$ROOT_PEAK" = 0 ] && [ "${ROOT_SAMPLES:-0}" -gt 0 ] && [ "${RMAN_ALERT_SERIES:-x}" = 0 ] && [ "$RMAN_ET_MAX" -ge 75 ]; then RMAN_OK=true
  else FAILS+=("RMAN exclusion not shown: root series peak '$ROOT_PEAK' (want 0) with $ROOT_SAMPLES samples (want more than 0), ALERTS series '$RMAN_ALERT_SERIES' (want 0), RMAN channel peaked at ${RMAN_ET_MAX}s (want 75 or more: it must outlast the limit)"); rc=1; fi
  TXN_PEAK=$(series_peak "oracledb.transaction.oldest_age{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}" "$base" "$now") || TXN_PEAK=none
  [ "$TXN_PEAK" = 0 ] || { FAILS+=("oracledb.transaction.oldest_age of $PDB peaked at '$TXN_PEAK' during a call with no transaction, not 0"); rc=1; }
  if firing_seen OracleLongTransaction "$T_INJECT"; then TXN_ALERT=true; FAILS+=("OracleLongTransaction was delivered: a call without a transaction is not a long transaction"); rc=1; fi
  LAG_DURING=$(lag_pair)
  return "$rc"
}
revert() {
  local rc=0
  [ -n "$UNIT_TRIED" ] || return 0
  STOP_AT=$(date +%s)
  retry stop_units || { FAILS+=("systemctl stop of $UNIT / $RMAN_UNIT failed three times: the loop ends by itself $HOLD_CAP s after its start"); return 1; }
  log "units stopped"
  wait_until 120 "the lab session and RMAN gone" no_lab_session || { FAILS+=("the lab session or an RMAN session remains 120 s after the stop"); rc=1; }
  SESS_GONE_SECS=$(($(date +%s) - STOP_AT))
  wait_until 300 "pair healthy" healthy_pair || { FAILS+=("pair not healthy after the stop"); rc=1; }
  LAG_AFTER=$(lag_pair)
  return "$rc"
}

extra_checks() {
  local a=${CALL_AT:-} b=${STOP_AT:-} call root hb hbs err
  [ -n "$a" ] && [ -n "$b" ] || return 0
  call=$(series_stats "oracledb.call.oldest_active_age{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}" "$a" "$b" 15) || call=null
  root=$(series_stats "oracledb.call.oldest_active_age{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"CDB\$ROOT\"}" "$a" "$b" 15) || root=null
  hb=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 15) || hb=null
  hbs=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$STANDBY_SID\"}" "$a" "$b" 15) || hbs=null
  err=$(collector_errors "$START_AT" "$b") || err=null
  EXTRA_JSON=$(jq -n -c --argjson s0 "$START_AT" --argjson a "$a" --argjson b "$b" --argjson call "${call:-null}" --argjson root "${root:-null}" \
    --argjson hb "${hb:-null}" --argjson hbs "${hbs:-null}" --argjson err "${err:-null}" --argjson csecs "${CALL_SECS:-null}" --argjson wsecs "${WARN_SECS:-null}" \
    --argjson critsecs "${CRIT_SECS:-null}" --argjson gone "${SESS_GONE_SECS:-null}" --argjson txnalert "$TXN_ALERT" --argjson rmanok "$RMAN_OK" --argjson rmanet "${RMAN_ET_MAX:-0}" \
    --arg pdb "$PDB" --arg con "$CON" --arg srow "$SESSION_ROW" --arg rrow "$RMAN_ROW" --argjson rsamples "${ROOT_SAMPLES:-0}" --arg rpeak "$ROOT_PEAK" --arg rseries "${RMAN_ALERT_SERIES:-null}" --arg tpeak "$TXN_PEAK" \
    --arg l0 "$LAG_BEFORE" --arg l1 "$LAG_DURING" --arg l2 "$LAG_AFTER" \
    '{pdb: $pdb, con_id: $con, start_epoch: $s0, call_epoch: $a, stop_epoch: $b, held_s: ($b - $a), seconds_to_active_call: $csecs,
      limits_lab_s: {warning: 60, critical: 180},
      delivered_seconds_after_call_started: {warning: $wsecs, critical: $critsecs},
      session_row_status_et_state_class_event_txn: $srow,
      oracledb_receiver: {call_oldest_active_age_pdb: $call, call_oldest_active_age_root: $root, transaction_oldest_age_pdb_peak: $tpeak},
      rman_exclusion: {shown: $rmanok, channel_et_max_sampled_s: $rmanet, last_active_row_module_et_con: $rrow, root_series_peak: $rpeak, root_series_samples: $rsamples, alerts_series_for_root: $rseries},
      long_transaction_delivered: $txnalert, seconds_until_sessions_gone_after_stop: $gone,
      heartbeat_primary: $hb, heartbeat_standby: $hbs, collector_log: $err,
      lag_transport_apply_s: {before: $l0, during: $l1, after_stop: $l2}}')
  log "extra: $EXTRA_JSON"
}
run_scenario long-active-call
