#!/usr/bin/env bash
# Scenario undo-exhausted: the undo tablespace of the pluggable database PDB19 of the CDB19 primary on ora-au-lab is a small fixed one, and two things happen to it: a query fails with ORA-01555 (snapshot too old) and a transaction runs out of undo space (ORA-30036). As sysdba with operating-system authentication inside PDB19 (ALTER SESSION SET CONTAINER) the scenario creates the undo tablespace LAB_UNDO (one datafile of 20 MB, AUTOEXTEND OFF, in the directory of the PDB's own datafiles), the user LAB_UNDO_OWNER (NO AUTHENTICATION, quota on USERS) with a table of 40000 rows of about 150 bytes, and switches PDB19 to LAB_UNDO with ALTER SYSTEM SET undo_tablespace = LAB_UNDO SCOPE = MEMORY inside the PDB (LOCAL_UNDO_ENABLED is TRUE; the switch needs no restart, touches neither the CDB root nor the spfile, which the run checks). Then: (A) a reader opens a cursor over the table, sleeps 20 s while a writer updates every row and commits in a loop for 40 s, and fetches: ORA-01555, with up to three attempts; (B0) one transaction of repeated updates without commit and without resumable mode fails with ORA-30036 and the run records whether that error reached the alert log (read live: it does not); (B) the same transaction in a resumable session (ALTER SESSION ENABLE RESUMABLE TIMEOUT 1500) is SUSPENDED with ORA-30036 and is held. Nothing else is touched: UNDOTBS1, undo_retention and every persistent parameter stay as they are.
# Expectation, derived from packs/oracledb-dg/log-rules.yml, rules.yml and queries-primary.yaml: (A) the Collector of the primary ships the alert log entries "PDB19(3):ORA-01555 caused by SQL statement below ..." and "Errors in file ...: ORA-01555: snapshot too old ..." (db.response.status_code ORA-01555) and OracleSnapshotTooOld fires for CDB19 within the 1 minute evaluation of vmalert-logs; it resolves 15 minutes after the last entry (RESOLVE_TIMEOUT 1200). (B) oracledb.resumable.suspended is 1 for PDB19 and OracleResumableSuspended fires after its 1 minute hold. LAB_UNDO is full (the stock receiver lists undo tablespaces: DBA_TABLESPACE_USAGE_METRICS had LAB_UNDO at 2560 of 2560 blocks in the trial of 2026-12-04) so OracleTablespaceUsageHigh fires for CDB19 for LAB_UNDO too (asserted by its tablespace_name label; the severity is recorded). ORA-30036 itself has NO alert: it does not reach the alert log when the statement is not resumable, and V$UNDOSTAT of PDB19 (NOSPACEERRCNT, SSOLDERRCNT) is not visible from the CDB root where the receivers connect (the run records the rows of V$UNDOSTAT with CON_ID 3 read from the root: expected 0); a PDB-level receiver connection is out of scope. The run asserts both facts, so a change in Oracle that makes either visible fails the run and the pack gets its OracleUndoSpaceExhausted. Nothing else is expected, and any other alert is reported as unexpected.
# Guard: besides the shared pre-flight lib-space.sh requires CDB19 PRIMARY and SYNCHRONIZED, STANDBY_FILE_MANAGEMENT AUTO on both, PDB19 READ WRITE, neither the tablespace, the user nor the datafile on either VM or in either control file, no suspended statement in PDB19, 1 GB free in the directory of the PDB, LOCAL_UNDO_ENABLED TRUE, undo_tablespace of PDB19 UNDOTBS1 with no PDB entry in the spfile, and the receiver already reporting oracledb.resumable.suspended for PDB19.
# Revert: from the shared exit trap (also on Ctrl-C and when the inject failed half way), idempotent, three attempts: kill the lab sessions of PDB19 (module lab-undo-*), switch PDB19 back to UNDOTBS1 (SCOPE=MEMORY, only when it is not UNDOTBS1), wait until every rollback segment of LAB_UNDO is OFFLINE (the transaction of the killed session rolls back first), DROP USER LAB_UNDO_OWNER CASCADE and DROP TABLESPACE LAB_UNDO INCLUDING CONTENTS AND DATAFILES, each only if it exists; then the datafile must be gone on the primary and, after redo apply, on the standby, and the pair healthy. If the revert fails, PDB19 may stay on LAB_UNDO: the failure reason says so.
# shellcheck disable=SC1091,SC2016,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-space.sh"

EXPECT=("OracleSnapshotTooOld:$PRIMARY_SID" "OracleResumableSuspended:$PRIMARY_SID" "OracleTablespaceUsageHigh:$PRIMARY_SID")
# the lab limits of OracleLongTransaction and OracleLongActiveCall are 60 s and 180 s (inventory.yml, ADR 0010 group 7): the suspended transaction and the reader of the scenario stay open for minutes, so they may fire as a consequence (reasoning, this scenario was not run again after the two alerts were added: unverified)
ALLOW=("OracleLongTransaction:$PRIMARY_SID" "OracleLongActiveCall:$PRIMARY_SID")
DETECT_TIMEOUT=900
DETECT_DEADLINE=900
HOLD_AFTER_DETECT=30
RESOLVE_TIMEOUT=1200

PDB=PDB19
TS=LAB_UNDO
OWNER=LAB_UNDO_OWNER
TBL=T
ORIG_UNDO=UNDOTBS1
READER_SLEEP=20
WRITER_SECS=40
BIG_LOOPS=60
RESUMABLE_TIMEOUT=1500

TRIED="" CREATE_AT="" HELD_AT="" DROP_AT=""
DF_DIR="" DF="" ALERT_LOG="" SFM_P="" SFM_S="" LAG_BEFORE="" LAG_DURING="" LAG_AFTER=""
SWITCH_OK=false ROOT_UNDO_DURING="" SPFILE_ROWS=null
A_ATTEMPTS=0 A_CODE="" A_ROWS=null A_SECS=null A_ALERT_LINES=null A_ALERT_BEFORE=0 PDB_CON_ID="" ROOT_UNDOSTAT_ROOT=null SEV_NAME=""
B0_CODE="" B0_ALERT_BEFORE=null B0_ALERT_AFTER=null
B_STATUS="" B_ERR="" B_SECS=null
VIEW_USED="" ROOT_UNDOSTAT_PDB=null PDB_UNDOSTAT="" RECV_SERIES=null
STBY_FILE_DURING="" STBY_FILE_AFTER="" PRIM_FILE_AFTER="" UNDO_AFTER=""
TMPD=""

undo_now() { in_pdb <<<"SELECT value FROM v\$parameter WHERE name = 'undo_tablespace';" | tr -d '[:space:]'; }
undo_back() {
  [ "$(undo_now)" = "$ORIG_UNDO" ] && return 0
  in_pdb >/dev/null <<<"ALTER SYSTEM SET undo_tablespace = $ORIG_UNDO SCOPE = MEMORY;" && [ "$(undo_now)" = "$ORIG_UNDO" ]
}
segs_offline() { [ "$(in_pdb <<<"SELECT COUNT(*) FROM dba_rollback_segs WHERE tablespace_name = '$TS' AND status <> 'OFFLINE';" | tr -d '[:space:]')" = 0 ]; }
drop_all() {
  local out
  kill_module 'lab-undo-%' || true
  undo_back || return 1
  wait_until 180 "the rollback segments of $TS offline" segs_offline || return 1
  out=$(in_pdb <<SQL
DECLARE
  n NUMBER;
BEGIN
  SELECT COUNT(*) INTO n FROM dba_users WHERE username = '$OWNER';
  IF n > 0 THEN EXECUTE IMMEDIATE 'DROP USER $OWNER CASCADE'; END IF;
  SELECT COUNT(*) INTO n FROM dba_tablespaces WHERE tablespace_name = '$TS';
  IF n > 0 THEN EXECUTE IMMEDIATE 'DROP TABLESPACE $TS INCLUDING CONTENTS AND DATAFILES'; END IF;
END;
/
SQL
  ) || { log "drop_all: $(grep -m1 -E 'ORA-|SP2-' <<<"$out")"; return 1; }
}
gone() { [ "$(ts_count)" = 0 ] && [ "$(user_count)" = 0 ] && df_absent "$PRIMARY_HOST" && [ "$(suspended_in_pdb)" = 0 ] && [ "$(undo_now)" = "$ORIG_UNDO" ]; }
stby_known() { [ "$(file_known "$STANDBY_SID")" = 1 ]; }
stby_gone() { df_absent "$STANDBY_HOST" && [ "$(file_known "$STANDBY_SID")" = 0 ]; }
suspended_30036() { [ "$(in_pdb <<<"SELECT COUNT(*) FROM dba_resumable WHERE status = 'SUSPENDED' AND error_number = 30036;" | tr -d '[:space:]')" = 1 ]; }
# result_of FILE KEY: the value of "KEY code=<n>" or "KEY ..." line
result_line() { grep -m1 "^$2 " "$1" 2>/dev/null; }

eval "$(declare -f lab_precondition | sed '1s/^lab_precondition/base_pre/')"
lab_precondition() {
  local s
  base_pre || return 1
  space_prepare lab_undo01.dbf || return 1
  s=$(ora_sql "$PRIMARY_SID" <<<"SELECT property_value FROM database_properties WHERE property_name = 'LOCAL_UNDO_ENABLED';" | tr -d '[:space:]')
  [ "$s" = TRUE ] || { PRE_ERR="LOCAL_UNDO_ENABLED is '$s', not TRUE: a PDB cannot have its own undo tablespace"; return 1; }
  s=$(undo_now) || { PRE_ERR="cannot read undo_tablespace of $PDB"; return 1; }
  [ "$s" = "$ORIG_UNDO" ] || { PRE_ERR="undo_tablespace of $PDB is '$s', not $ORIG_UNDO"; return 1; }
  PDB_CON_ID=$(ora_sql "$PRIMARY_SID" <<<"SELECT con_id FROM v\$pdbs WHERE name = '$PDB';" | tr -d '[:space:]')
  [[ $PDB_CON_ID =~ ^[0-9]+$ ]] || { PRE_ERR="cannot read the CON_ID of $PDB"; return 1; }
  s=$(in_pdb <<<"SELECT COUNT(*) FROM v\$spparameter WHERE name = 'undo_tablespace' AND value IS NOT NULL AND con_id = $PDB_CON_ID;" | tr -d '[:space:]')
  [ "$s" = 0 ] || { PRE_ERR="the spfile already holds an undo_tablespace entry for $PDB ($s): the revert would not restore it"; return 1; }
  TMPD=$(mktemp -d) || { PRE_ERR="cannot create a temporary directory"; return 1; }
}

inject() {
  local t0 out i pr pw
  TRIED=1
  CREATE_AT=$(date +%s)
  in_pdb >/dev/null <<SQL || { FAILS+=("creating $TS, $OWNER or $OWNER.$TBL failed"); return 1; }
CREATE UNDO TABLESPACE $TS DATAFILE '$DF' SIZE 20M AUTOEXTEND OFF;
CREATE USER $OWNER NO AUTHENTICATION QUOTA UNLIMITED ON USERS;
CREATE TABLE $OWNER.$TBL (id NUMBER, pad VARCHAR2(200)) TABLESPACE USERS PCTFREE 50;
INSERT INTO $OWNER.$TBL SELECT level, RPAD('x', 150, 'x') FROM dual CONNECT BY LEVEL <= 40000;
COMMIT;
ALTER SYSTEM SET undo_tablespace = $TS SCOPE = MEMORY;
SQL
  [ "$(undo_now)" = "$TS" ] || { FAILS+=("undo_tablespace of $PDB is not $TS after the switch"); return 1; }
  ROOT_UNDO_DURING=$(ora_sql "$PRIMARY_SID" <<<"SELECT value FROM v\$parameter WHERE name = 'undo_tablespace';" | tr -d '[:space:]')
  SPFILE_ROWS=$(in_pdb <<<"SELECT COUNT(*) FROM v\$spparameter WHERE name = 'undo_tablespace' AND value IS NOT NULL AND con_id = $PDB_CON_ID;" | tr -d '[:space:]')
  if [ "$ROOT_UNDO_DURING" = UNDOTBS1 ] && [ "$SPFILE_ROWS" = 0 ]; then SWITCH_OK=true
  else FAILS+=("the switch leaked: root undo_tablespace '$ROOT_UNDO_DURING', spfile rows for $PDB '$SPFILE_ROWS'"); return 1; fi
  log "created $TS (20 MB, no autoextend), $OWNER.$TBL; $PDB now on $TS (root $ROOT_UNDO_DURING, spfile rows $SPFILE_ROWS)"

  # (A) ORA-01555, up to three attempts
  A_ALERT_BEFORE=$(alert_count 'ORA-01555 caused by SQL statement below')
  [[ $A_ALERT_BEFORE =~ ^[0-9]+$ ]] || { FAILS+=("could not read the alert log before the inject ('$A_ALERT_BEFORE')"); return 1; }
  for i in 1 2 3; do
    A_ATTEMPTS=$i
    t0=$(date +%s)
    in_pdb >"$TMPD/reader" 2>&1 <<SQL &
DECLARE
  CURSOR c IS SELECT id, pad FROM $OWNER.$TBL;
  r c%ROWTYPE;
  n NUMBER := 0;
  code NUMBER := 0;
BEGIN
  DBMS_APPLICATION_INFO.SET_MODULE('lab-undo-reader', NULL);
  OPEN c;
  DBMS_SESSION.SLEEP($READER_SLEEP);
  BEGIN
    LOOP FETCH c INTO r; EXIT WHEN c%NOTFOUND; n := n + 1; END LOOP;
  EXCEPTION WHEN OTHERS THEN code := SQLCODE;
  END;
  DBMS_OUTPUT.PUT_LINE('READER_RESULT code=' || code || ' rows=' || n);
END;
/
SQL
    pr=$!
    sleep 3
    in_pdb >"$TMPD/writer" 2>&1 <<SQL &
DECLARE
  t0 NUMBER := DBMS_UTILITY.GET_TIME;
  i NUMBER := 0;
BEGIN
  DBMS_APPLICATION_INFO.SET_MODULE('lab-undo-writer', NULL);
  WHILE (DBMS_UTILITY.GET_TIME - t0) < $WRITER_SECS * 100 LOOP
    i := i + 1;
    UPDATE $OWNER.$TBL SET pad = RPAD(TO_CHAR(i), 150, 'y');
    COMMIT;
  END LOOP;
  DBMS_OUTPUT.PUT_LINE('WRITER_RESULT loops=' || i);
END;
/
SQL
    pw=$!
    wait "$pr" "$pw"
    A_SECS=$(($(date +%s) - t0))
    out=$(result_line "$TMPD/reader" READER_RESULT)
    A_CODE=$(sed -n 's/.* code=\(-\?[0-9]*\).*/\1/p' <<<"$out")
    A_ROWS=$(sed -n 's/.* rows=\([0-9]*\).*/\1/p' <<<"$out")
    : "${A_ROWS:=null}"
    log "attempt $i: reader $out ($(result_line "$TMPD/writer" WRITER_RESULT)) in ${A_SECS}s"
    [ "$A_CODE" = -1555 ] && break
  done
  [ "$A_CODE" = -1555 ] || { FAILS+=("no ORA-01555 after $A_ATTEMPTS attempts (last reader code '$A_CODE')"); return 1; }
  A_ALERT_LINES=$(($(alert_count 'ORA-01555 caused by SQL statement below') - A_ALERT_BEFORE))
  [ "$A_ALERT_LINES" -ge 1 ] 2>/dev/null || { FAILS+=("the alert log gained no ORA-01555 caused-by line during this run"); return 1; }

  # (B0) ORA-30036 without resumable mode: the error and the alert log
  B0_ALERT_BEFORE=$(alert_count 'ORA-30036')
  out=$(in_pdb <<SQL
BEGIN
  DBMS_APPLICATION_INFO.SET_MODULE('lab-undo-big0', NULL);
  FOR i IN 1 .. $BIG_LOOPS LOOP UPDATE $OWNER.$TBL SET pad = RPAD(TO_CHAR(i), 190, 'z'); END LOOP;
  DBMS_OUTPUT.PUT_LINE('BIG_RESULT code=none');
EXCEPTION WHEN OTHERS THEN
  DBMS_OUTPUT.PUT_LINE('BIG_RESULT code=' || SQLCODE);
  ROLLBACK;
END;
/
SQL
  ) || { FAILS+=("the non-resumable transaction block failed"); return 1; }
  B0_CODE=$(sed -n 's/^BIG_RESULT code=\(-\?[0-9a-z]*\).*/\1/p' <<<"$out" | head -n1)
  B0_ALERT_AFTER=$(alert_count 'ORA-30036')
  log "non-resumable transaction: code $B0_CODE; ORA-30036 lines in the alert log $B0_ALERT_BEFORE -> $B0_ALERT_AFTER"
  [ "$B0_CODE" = -30036 ] || { FAILS+=("the non-resumable transaction ended with '$B0_CODE', not ORA-30036"); return 1; }

  # (B) the same in a resumable session, held
  t0=$(date +%s)
  in_pdb >"$TMPD/big" 2>&1 <<SQL &
BEGIN
  DBMS_APPLICATION_INFO.SET_MODULE('lab-undo-big', NULL);
  EXECUTE IMMEDIATE 'ALTER SESSION ENABLE RESUMABLE TIMEOUT $RESUMABLE_TIMEOUT NAME ''lab undo big''';
  FOR i IN 1 .. $BIG_LOOPS LOOP UPDATE $OWNER.$TBL SET pad = RPAD(TO_CHAR(i), 190, 'z'); END LOOP;
END;
/
SQL
  wait_until 180 "the transaction suspended with ORA-30036" suspended_30036 || { FAILS+=("no statement of $PDB was suspended with ORA-30036 within 180 s"); return 1; }
  HELD_AT=$(date +%s)
  B_SECS=$((HELD_AT - t0))
  out=$(in_pdb <<<"SELECT status || '|' || error_number || '|' || REPLACE(error_msg, '|', '/') FROM dba_resumable WHERE status = 'SUSPENDED';" | head -n1 | tr -d '\r')
  B_STATUS=${out%%|*}
  B_ERR=${out#*|}
  log "suspended after ${B_SECS}s: $B_ERR"
  return 0
}
after_detect() {
  local rc=0 o
  if wait_until 120 "OracleTablespaceUsageHigh for $TS delivered" ts_alert_seen "$TS" "$T_INJECT"; then SEV_NAME=$(ts_alert_severity "$TS" "$T_INJECT")
  else FAILS+=("no OracleTablespaceUsageHigh notification carries tablespace_name=$TS"); rc=1; fi
  VIEW_USED=$(in_pdb <<<"SELECT used_space || ' of ' || tablespace_size FROM dba_tablespace_usage_metrics WHERE tablespace_name = '$TS';" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//')
  log "DBA_TABLESPACE_USAGE_METRICS $TS: $VIEW_USED"
  # the create reached the standby by redo apply
  if wait_until 60 "the datafile known to $STANDBY_SID" stby_known; then STBY_FILE_DURING=1
  else STBY_FILE_DURING=0; FAILS+=("$DF is not known to $STANDBY_SID 60 s after the alerts: the create did not reach the standby"); rc=1; fi
  PDB_UNDOSTAT=$(in_pdb <<<"SELECT SUM(ssolderrcnt) || ' ' || SUM(nospaceerrcnt) FROM v\$undostat;" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//')
  ROOT_UNDOSTAT_PDB=$(ora_sql "$PRIMARY_SID" <<<"SELECT COUNT(*) FROM v\$undostat WHERE con_id = $PDB_CON_ID;" | tr -d '[:space:]')
  [[ $ROOT_UNDOSTAT_PDB =~ ^[0-9]+$ ]] || ROOT_UNDOSTAT_PDB=null
  # positive control: the same read from the root does list the root's own rows, so the 0 above is not a failed or empty read
  ROOT_UNDOSTAT_ROOT=$(ora_sql "$PRIMARY_SID" <<<"SELECT COUNT(*) FROM v\$undostat WHERE con_id = 1;" | tr -d '[:space:]')
  [ "${ROOT_UNDOSTAT_ROOT:-0}" -ge 1 ] 2>/dev/null || { FAILS+=("V\$UNDOSTAT read from the root lists no row of the root itself: the negative check on $PDB proves nothing"); rc=1; }
  [[ $ROOT_UNDOSTAT_ROOT =~ ^[0-9]+$ ]] || ROOT_UNDOSTAT_ROOT=null
  log "V\$UNDOSTAT of $PDB (SSOLDERRCNT NOSPACEERRCNT sums): $PDB_UNDOSTAT; rows with CON_ID $PDB_CON_ID read from the root: $ROOT_UNDOSTAT_PDB"
  [ "$ROOT_UNDOSTAT_PDB" = 0 ] || { FAILS+=("V\$UNDOSTAT read from the root lists $ROOT_UNDOSTAT_PDB rows of $PDB: the undo errors of a PDB are visible to the receivers, OracleUndoSpaceExhausted can be built"); rc=1; }
  [ "${B0_ALERT_AFTER:-x}" = "${B0_ALERT_BEFORE:-y}" ] || { FAILS+=("ORA-30036 lines in the alert log went from $B0_ALERT_BEFORE to $B0_ALERT_AFTER during the non-resumable failure: the error reaches the alert log, OracleUndoSpaceExhausted can be built"); rc=1; }
  RECV_SERIES=$(vm_query "count(last_over_time(oracledb.tablespace_size.usage{service.instance.id=\"$PRIMARY_SID\",tablespace_name=\"$TS\",oracle.db.pdb=\"$PDB\"}[2m]))")
  : "${RECV_SERIES:=null}"
  LAG_DURING=$(lag_pair)
  return "$rc"
}
revert() {
  local rc=0
  [ -n "$TRIED" ] || return 0
  DROP_AT=$(date +%s)
  retry drop_all || { FAILS+=("the revert failed three times: PDB19 may still be on $TS (undo_tablespace now '$(undo_now)'), $OWNER and $TS ($DF, 20 MB) may be left"); return 1; }
  wait_until 60 "$TS, $OWNER, the datafile gone, PDB19 on $ORIG_UNDO" gone || { FAILS+=("$TS, $OWNER, $DF or the undo switch remain 60 s after the drop"); rc=1; }
  sleep 10
  if ! gone; then
    log "objects appeared after the first drop: dropping again"
    retry drop_all || { FAILS+=("the second drop failed three times"); return 1; }
    wait_until 60 "everything gone (second drop)" gone || { FAILS+=("lab objects remain 60 s after the second drop"); rc=1; }
  fi
  UNDO_AFTER=$(undo_now)
  PRIM_FILE_AFTER=$(df_absent "$PRIMARY_HOST" && echo absent || echo present)
  log "dropped; datafile on the primary: $PRIM_FILE_AFTER; undo_tablespace of $PDB: $UNDO_AFTER"
  log_switch || true
  wait_until 180 "the datafile gone on the standby" stby_gone || { FAILS+=("$DF still present or known on $STANDBY_SID 180 s after the drop (redo apply stopped on the missing file operation?)"); rc=1; }
  STBY_FILE_AFTER=$(stby_gone && echo absent || echo present)
  wait_until 300 "pair healthy" healthy_pair || { FAILS+=("pair not healthy after the drop"); rc=1; }
  LAG_AFTER=$(lag_pair)
  [ -z "$TMPD" ] || rm -rf "${TMPD:?}"
  return "$rc"
}

extra_checks() {
  local a=${HELD_AT:-} b=${DROP_AT:-} susp tl hb hbs err
  [ -n "$a" ] && [ -n "$b" ] || return 0
  susp=$(series_stats "oracledb.resumable.suspended{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}" "$a" "$b" 15) || susp=null
  tl=$(series_max "oracledb.tablespace_size.usage{service.instance.id=\"$PRIMARY_SID\",tablespace_name=\"$TS\",oracle.db.pdb=\"$PDB\"}" "$CREATE_AT" "$b") || tl=null
  hb=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 15) || hb=null
  hbs=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$STANDBY_SID\"}" "$a" "$b" 15) || hbs=null
  err=$(collector_errors "$CREATE_AT" "$b") || err=null
  EXTRA_JSON=$(jq -n -c --argjson c "$CREATE_AT" --argjson a "$a" --argjson b "$b" --argjson susp "${susp:-null}" --argjson tl "${tl:-null}" \
    --argjson hb "${hb:-null}" --argjson hbs "${hbs:-null}" --argjson err "${err:-null}" --argjson switch "$SWITCH_OK" --argjson spf "${SPFILE_ROWS:-null}" \
    --argjson att "$A_ATTEMPTS" --argjson arows "${A_ROWS:-null}" --argjson asecs "${A_SECS:-null}" --argjson alines "${A_ALERT_LINES:-null}" \
    --argjson b0b "${B0_ALERT_BEFORE:-null}" --argjson b0a "${B0_ALERT_AFTER:-null}" --argjson bsecs "${B_SECS:-null}" \
    --argjson rup "${ROOT_UNDOSTAT_PDB:-null}" --argjson recv "${RECV_SERIES:-null}" --argjson rur "${ROOT_UNDOSTAT_ROOT:-null}" --arg sevname "$SEV_NAME" \
    --arg pdb "$PDB" --arg ts "$TS" --arg rootundo "$ROOT_UNDO_DURING" --arg acode "$A_CODE" --arg b0code "$B0_CODE" --arg bstatus "$B_STATUS" --arg berr "$B_ERR" \
    --arg viewused "$VIEW_USED" --arg pdbus "$PDB_UNDOSTAT" --arg sd "$STBY_FILE_DURING" --arg sa "$STBY_FILE_AFTER" --arg pa "$PRIM_FILE_AFTER" --arg ua "$UNDO_AFTER" \
    --arg l0 "$LAG_BEFORE" --arg l1 "$LAG_DURING" --arg l2 "$LAG_AFTER" \
    '{pdb: $pdb, undo_tablespace: $ts, datafile_mb: 20, autoextend: false, create_epoch: $c, held_epoch: $a, drop_epoch: $b, held_s: ($b - $a),
      switch: {memory_only_root_unchanged: $switch, root_undo_tablespace_during: $rootundo, spfile_rows_for_pdb: $spf, undo_tablespace_after_revert: $ua},
      snapshot_too_old: {attempts: $att, reader_code: $acode, rows_read_before_error: $arows, seconds: $asecs, alert_log_caused_by_lines: $alines},
      undo_space: {non_resumable_code: $b0code, alert_log_ora_30036_lines_before: $b0b, alert_log_ora_30036_lines_after: $b0a,
                   resumable_status: $bstatus, resumable_error: $berr, seconds_to_suspend: $bsecs},
      visibility: {pdb_v_undostat_ssolderrcnt_nospaceerrcnt: $pdbus, root_v_undostat_rows_of_pdb: $rup, root_v_undostat_rows_of_root_control: $rur},
      stock_metrics_view_undo: $viewused, oracledb_receiver: {resumable_suspended_pdb: $susp, tablespace_usage_values: $tl, series_during: $recv},
      heartbeat_primary: $hb, heartbeat_standby: $hbs, collector_log: $err,
      standby_datafile_known: {during: $sd}, datafile_after_drop: {primary: $pa, standby: $sa}, tablespace_usage_alert_severity: $sevname,
      lag_transport_apply_s: {before: $l0, during: $l1, after_drop: $l2}}')
  log "extra: $EXTRA_JSON"
}
run_scenario undo-exhausted
