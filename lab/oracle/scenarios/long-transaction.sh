#!/usr/bin/env bash
# Scenario long-transaction: in PDB19 of the CDB19 primary on ora-au-lab one session inserts a row into a lab table and then does nothing: no commit, no further call, so the session is INACTIVE (waiting for its client) while its transaction stays open. The session is a bequeath sysdba sqlplus (OS authentication, no password) fed by a pipe that stays open, run in a transient systemd unit (obenhub-long-transaction) so that the revert is systemctl stop (the session dies, PMON rolls the transaction back). The lab table LAB_LONGTX_OWNER.LAB_LONGTX and its owner (NO AUTHENTICATION, never logged in as) are created in PDB19 and dropped by the revert; nothing else is touched.
# Expectation, derived from packs/oracledb-dg/rules.yml and queries-primary.yaml: the sql_query/primary_account receiver (C##OBENHUB_DG as SYSDG, 15 s) reports oracledb.transaction.oldest_age for PDB19 (V$TRANSACTION read from the root, CON_ID 3), the age grows with the clock, and OracleLongTransaction fires for CDB19 as warning once the lowest of three 15 s points is above the lab limit (60 s, inventory.yml), about 105 s after the insert, and as critical above 180 s (about 225 s). EXPECT matches alertname and instance, not severity: the critical tier is waited for in after_detect and both delivery times are recorded. OracleLongActiveCall must NOT fire (the session is INACTIVE, so oracledb.call.oldest_active_age stays 0: asserted from the series and from the notifications); no other alert is expected.
# Guard: besides the shared pre-flight (pair healthy, receivers flowing) lib-long.sh requires PDB19 READ WRITE, the unit and the lab user absent, no transaction in PDB19 and no session with the lab module, the receiver reporting both new series for PDB19 at 0, and the lab limits 60 / 180 recorded.
# Revert: from the shared exit trap (also on Ctrl-C and when the inject failed half way), idempotent, three attempts: systemctl stop of the unit, then wait until PDB19 has no transaction and no lab session, DROP USER CASCADE (only if it exists), then the pair healthy. If the unit cannot be stopped the holder ends by itself HOLD_CAP seconds after its start (sqlplus then exits and commits its row to a table that is dropped anyway).
# shellcheck disable=SC1091,SC2016,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-long.sh"

EXPECT=("OracleLongTransaction:$PRIMARY_SID")
ALLOW=()
DETECT_DEADLINE=300
HOLD_AFTER_DETECT=30

PDB=PDB19
UNIT=obenhub-long-transaction
OWNER=LAB_LONGTX_OWNER
TAB=LAB_LONGTX
MODULE=lab-long-transaction
HOLD_CAP=900
LIM_WARN=60
LIM_CRIT=180

CON="" UNIT_TRIED="" START_AT="" TXN_AT="" STOP_AT="" LAG_BEFORE="" LAG_DURING="" LAG_AFTER=""
TXN_SECS=null SESSION_ROW="" TXN_ROW="" SEV_WARN_AT="" SEV_CRIT_AT="" WARN_SECS=null CRIT_SECS=null ACTIVE_ALERT=false
ROLLBACK_SECS=null CALL_PEAK=none

# the holder, run as oracle inside the unit (env: ORACLE_*, PDB OWNER TAB MODULE CAP); the pipe stays open for CAP seconds, sqlplus waits for it after the insert
read -r -d '' HOLDER <<'HOLDER_EOF'
{
  printf "alter session set container=%s;\n" "$PDB"
  printf "exec dbms_application_info.set_module('%s', null)\n" "$MODULE"
  printf "insert into %s.%s values (1, 'long open transaction');\n" "$OWNER" "$TAB"
  sleep "$CAP"
} | sqlplus -s -L '/ as sysdba'
HOLDER_EOF

drop_all() {
  local out
  out=$(in_pdb <<SQL
DECLARE
  n NUMBER;
BEGIN
  FOR i IN 1 .. 30 LOOP
    SELECT COUNT(*) INTO n FROM v\$session WHERE module = '$MODULE';
    EXIT WHEN n = 0;
    DBMS_SESSION.SLEEP(2);
  END LOOP;
  SELECT COUNT(*) INTO n FROM dba_users WHERE username = '$OWNER';
  IF n > 0 THEN EXECUTE IMMEDIATE 'DROP USER $OWNER CASCADE'; END IF;
END;
/
SQL
  ) || { log "drop_all: $(grep -m1 -E 'ORA-|SP2-' <<<"$out")"; return 1; }
}
gone() { [ "$(owner_count)" = 0 ] && [ "$(txn_count)" = 0 ] && [ "$(module_sessions)" = 0 ]; }

eval "$(declare -f lab_precondition | sed '1s/^lab_precondition/base_pre/')"
lab_precondition() {
  base_pre || return 1
  long_preflight || return 1
  log "PDB19 is CON_ID $CON, no transaction, receiver reports 0 for both series; limits $LIM_WARN / $LIM_CRIT"
}

inject() {
  UNIT_TRIED=1
  START_AT=$(date +%s)
  LAG_BEFORE=$(lag_pair)
  in_pdb >/dev/null <<SQL || { FAILS+=("creating $OWNER or $TAB failed"); return 1; }
CREATE USER $OWNER NO AUTHENTICATION QUOTA UNLIMITED ON USERS;
CREATE TABLE $OWNER.$TAB (id NUMBER, note VARCHAR2(40));
SQL
  log "created $OWNER.$TAB in $PDB"
  start_holder "$UNIT" "$HOLDER" || { FAILS+=("systemd-run of the holder unit failed"); return 1; }
  wait_until 120 "the holder's transaction in $PDB" txn_open || { FAILS+=("no transaction in $PDB within 120 s of the holder start"); return 1; }
  TXN_AT=$(date +%s)
  TXN_SECS=$((TXN_AT - START_AT))
  unit_alive || { FAILS+=("the holder unit is not active"); return 1; }
  SESSION_ROW=$(session_row)
  TXN_ROW=$(ora_sql "$PRIMARY_SID" <<<"SELECT status || '|' || TO_CHAR(start_date, 'YYYY-MM-DD\"T\"HH24:MI:SS') || '|' || used_ublk || '|' || used_urec FROM v\$transaction WHERE con_id = $CON;" | tr -d '\r' | sed 's/^ *//; s/ *$//')
  log "transaction open after ${TXN_SECS}s; transaction '$TXN_ROW'; session '$SESSION_ROW'"
  case $SESSION_ROW in INACTIVE\|*\|txn) ;; *) FAILS+=("the holder session is not INACTIVE with a transaction: '$SESSION_ROW'"); return 1 ;; esac
  return 0
}
txn_open() { [ "$(txn_count)" = 1 ]; }
after_detect() {
  local rc=0 base=${TXN_AT:-$START_AT}
  # the warning tier may be delivered first; the critical one follows within the window
  if wait_until 240 "OracleLongTransaction critical delivered" severity_seen OracleLongTransaction "$PRIMARY_SID" "$T_INJECT" critical; then :
  else FAILS+=("OracleLongTransaction was not delivered as critical"); rc=1; fi
  SEV_WARN_AT=$(first_firing_epoch OracleLongTransaction warning "$T_INJECT") || SEV_WARN_AT=""
  SEV_CRIT_AT=$(first_firing_epoch OracleLongTransaction critical "$T_INJECT") || SEV_CRIT_AT=""
  [ -z "$SEV_WARN_AT" ] || WARN_SECS=$((SEV_WARN_AT - base))
  [ -z "$SEV_CRIT_AT" ] || CRIT_SECS=$((SEV_CRIT_AT - base))
  log "delivered: warning ${WARN_SECS}s, critical ${CRIT_SECS}s after the transaction opened"
  if firing_seen OracleLongActiveCall "$T_INJECT"; then ACTIVE_ALERT=true; FAILS+=("OracleLongActiveCall was delivered: an idle session with an open transaction is not a long active call"); rc=1; fi
  CALL_PEAK=$(series_peak "oracledb.call.oldest_active_age{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}" "$base" "$(date +%s)") || CALL_PEAK=none
  [ "$CALL_PEAK" = 0 ] || { FAILS+=("oracledb.call.oldest_active_age of $PDB peaked at '$CALL_PEAK' while the session was idle, not 0"); rc=1; }
  LAG_DURING=$(lag_pair)
  return "$rc"
}
revert() {
  local rc=0
  [ -n "$UNIT_TRIED" ] || return 0
  STOP_AT=$(date +%s)
  retry stop_unit || { FAILS+=("systemctl stop $UNIT failed three times: the holder ends by itself $HOLD_CAP s after its start"); return 1; }
  log "holder unit stopped"
  wait_until 120 "no transaction and no lab session" no_txn_no_session || { FAILS+=("a transaction or the lab session of $PDB remains 120 s after the stop"); rc=1; }
  ROLLBACK_SECS=$(($(date +%s) - STOP_AT))
  retry drop_all || { FAILS+=("dropping $OWNER in $PDB failed three times"); return 1; }
  wait_until 60 "lab user, transaction and session gone" gone || { FAILS+=("$OWNER, a transaction or a lab session of $PDB remains 60 s after the drop"); rc=1; }
  wait_until 300 "pair healthy" healthy_pair || { FAILS+=("pair not healthy after the stop"); rc=1; }
  LAG_AFTER=$(lag_pair)
  return "$rc"
}
no_txn_no_session() { [ "$(txn_count)" = 0 ] && [ "$(module_sessions)" = 0 ]; }

extra_checks() {
  local a=${TXN_AT:-} b=${STOP_AT:-} tx hb hbs err txmax callmax=$CALL_PEAK
  [ -n "$a" ] && [ -n "$b" ] || return 0
  tx=$(series_stats "oracledb.transaction.oldest_age{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}" "$a" "$b" 15) || tx=null
  txmax=$(series_peak "oracledb.transaction.oldest_age{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}" "$a" "$b") || txmax=none
  hb=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 15) || hb=null
  hbs=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$STANDBY_SID\"}" "$a" "$b" 15) || hbs=null
  err=$(collector_errors "$START_AT" "$b") || err=null
  EXTRA_JSON=$(jq -n -c --argjson s0 "$START_AT" --argjson a "$a" --argjson b "$b" --argjson tx "${tx:-null}" --arg txmax "$txmax" --arg callmax "$callmax" \
    --argjson hb "${hb:-null}" --argjson hbs "${hbs:-null}" --argjson err "${err:-null}" --argjson tsecs "${TXN_SECS:-null}" --argjson wsecs "${WARN_SECS:-null}" \
    --argjson csecs "${CRIT_SECS:-null}" --argjson rsecs "${ROLLBACK_SECS:-null}" --argjson activealert "$ACTIVE_ALERT" \
    --arg pdb "$PDB" --arg con "$CON" --arg srow "$SESSION_ROW" --arg trow "$TXN_ROW" --arg l0 "$LAG_BEFORE" --arg l1 "$LAG_DURING" --arg l2 "$LAG_AFTER" \
    '{pdb: $pdb, con_id: $con, start_epoch: $s0, txn_epoch: $a, stop_epoch: $b, held_s: ($b - $a), seconds_to_open_txn: $tsecs,
      limits_lab_s: {warning: 60, critical: 180},
      delivered_seconds_after_txn_opened: {warning: $wsecs, critical: $csecs},
      transaction: {v_transaction_row_status_start_ublk_urec: $trow, session_row_status_et_state_class_event_txn: $srow},
      oracledb_receiver: {transaction_oldest_age_series: $tx, transaction_oldest_age_peak: $txmax, call_oldest_active_age_peak: $callmax},
      long_active_call_delivered: $activealert, seconds_to_rollback_after_stop: $rsecs,
      heartbeat_primary: $hb, heartbeat_standby: $hbs, collector_log: $err,
      lag_transport_apply_s: {before: $l0, during: $l1, after_stop: $l2}}')
  log "extra: $EXTRA_JSON"
}
run_scenario long-transaction
