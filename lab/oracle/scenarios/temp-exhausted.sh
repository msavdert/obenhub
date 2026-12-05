#!/usr/bin/env bash
# Scenario temp-exhausted: a fixed-size temporary tablespace of the pluggable database PDB19 of the CDB19 primary on ora-au-lab runs out of space under a resumable statement. As sysdba with operating-system authentication inside PDB19 (ALTER SESSION SET CONTAINER) the scenario creates the temporary tablespace LAB_TEMP (one tempfile of 20 MB, AUTOEXTEND OFF, in the directory of the PDB's own datafiles) and the user LAB_TEMP_OWNER (NO AUTHENTICATION, never logged in as; its temporary tablespace is LAB_TEMP), and a scheduler job of that user (LAB_TEMP_SORT) whose block runs ALTER SESSION ENABLE RESUMABLE TIMEOUT 1500 and then a sort of several hundred MB (ROW_NUMBER over a random order, 3000000 rows of 100 bytes: 400000 rows of 200 bytes were sorted in memory in the first trial and never reached the tempfile). The sort spills to LAB_TEMP, hits ORA-01652 and the statement is SUSPENDED (it waits up to 1500 s, then fails (the timeout is longer than the 900 s detect window plus the hold and the checks, so it cannot end before the revert)). Nothing else is touched: the default temporary tablespace TEMP, every existing user and every parameter stay as they are.
# Why a job and not a session: the lab user has no password (no password on any command line, file, log or result), and a bequeath sysdba session would sort in the temporary tablespace of SYS (TEMP), not in LAB_TEMP; a scheduler job runs in the schema of its owner.
# Expectation, derived from packs/oracledb-dg/rules.yml and queries-primary.yaml: the receiver sql_query/primary_account (C##OBENHUB_DG as SYSDG, 15 s) reads CDB_RESUMABLE joined to V$SESSION (oracledb.resumable.suspended 1 for PDB19), so OracleResumableSuspended fires for CDB19 after its 1 minute hold; and the stock oracledb receiver (C##OBENHUB_MON, 30 s) reports oracledb.tablespace_size.usage and .limit for LAB_TEMP once DBA_TABLESPACE_USAGE_METRICS lists it (it did 155 s, 294 s and 460 s after the create in three trials of 2026-12-04, not at once: it looks refreshed every 10 minutes, so DETECT_DEADLINE is 900 s, while V$SORT_SEGMENT held 2432 of 2560 blocks within seconds: the 128 blocks of the file header seem never to be used (inference, not read in a document), so the ratio is 0.95), so OracleTablespaceUsageHigh fires for CDB19 with tablespace_name=LAB_TEMP; this is the measurement that replaces the 'TEMP usage is real allocation' assumption in the comment of that rule, and it is why the group has no temp alert of its own. The run records the delay of the first series of LAB_TEMP, and oracledb.temp_segment.usage (top 10 consumers, queries-primary.yaml) must show the lab session on LAB_TEMP. EXPECT matches alertname and instance, not severity, so both tiers are covered by the one entry; the label and the severity (critical or warning, recorded: 0.95 equals the critical threshold) are read in after_detect. Nothing else is expected, and any other alert is reported as unexpected.
# Guard: besides the shared pre-flight (pair healthy, receivers flowing) lib-space.sh requires CDB19 PRIMARY and SYNCHRONIZED, STANDBY_FILE_MANAGEMENT AUTO on both, PDB19 READ WRITE, neither the tablespace, the user, nor the tempfile on either VM or in either control file, no suspended resumable statement in PDB19, 1 GB free in the directory of the PDB on both VMs, and the receiver already reporting oracledb.resumable.suspended for PDB19 (mise run lab:oracle:collector).
# Revert: from the shared exit trap (also on Ctrl-C and when the inject failed half way), idempotent, three attempts: DBMS_SCHEDULER.DROP_JOB with FORCE (stops the running job, its session ends and the suspended statement with it), DROP USER CASCADE and DROP TABLESPACE INCLUDING CONTENTS AND DATAFILES inside PDB19, each only if it exists; then the tempfile must be gone on the primary and no suspended statement may be left in PDB19, and the pair healthy.
# shellcheck disable=SC1091,SC2016,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-space.sh"

EXPECT=("OracleResumableSuspended:$PRIMARY_SID" "OracleTablespaceUsageHigh:$PRIMARY_SID")
# the lab limits of OracleLongTransaction and OracleLongActiveCall are 60 s and 180 s (inventory.yml, ADR 0010 group 7): the suspended statement waits for up to 1500 s, so OracleLongActiveCall may fire as a consequence; OracleLongTransaction is not allowed because the job only sorts (a SELECT) and opens no transaction (reasoning, this scenario was not run again after the two alerts were added: unverified)
ALLOW=("OracleLongActiveCall:$PRIMARY_SID")
DETECT_TIMEOUT=900
DETECT_DEADLINE=900
HOLD_AFTER_DETECT=30

PDB=PDB19
TS=LAB_TEMP
OWNER=LAB_TEMP_OWNER
JOB=LAB_TEMP_SORT
MODULE=lab-temp-sort
RESUMABLE_TIMEOUT=1500

TRIED="" CREATE_AT="" SUSPENDED_AT="" DROP_AT=""
DF_DIR="" DF="" ALERT_LOG="" SFM_P="" SFM_S="" LAG_BEFORE="" LAG_DURING="" LAG_AFTER=""
SUSP_SECS=null SUSP_ERR="" SUSP_STATUS="" TEMP_BLOCKS=null SORT_USED=null SORT_TOTAL=null TS_BYTES=null
VIEW_ROW="" VIEW_DELAY=null TOPN_ROWS=null
ALERT_SUSP_LINES=null ALERT_BEFORE=null ROOT_SUSP=null SEV_NAME=""
TMP_FILE_AFTER=""

drop_all() {
  local out
  out=$(in_pdb <<SQL
DECLARE
  n NUMBER;
BEGIN
  SELECT COUNT(*) INTO n FROM dba_scheduler_jobs WHERE owner = '$OWNER' AND job_name = '$JOB';
  IF n > 0 THEN DBMS_SCHEDULER.DROP_JOB('$OWNER.$JOB', force => TRUE); END IF;
  -- the session of the job ends with the drop; wait until nothing holds temporary segments of the tablespace
  FOR i IN 1 .. 30 LOOP
    SELECT COUNT(*) INTO n FROM v\$tempseg_usage WHERE tablespace = '$TS';
    EXIT WHEN n = 0;
    DBMS_SESSION.SLEEP(2);
  END LOOP;
  -- the job's session logs in as SYS with SCHEMANAME $OWNER (measured 2026-12-04), so it is found by schema or module, not by USERNAME; it can outlive DROP_JOB by seconds (ORA-01940 on DROP USER)
  FOR i IN 1 .. 30 LOOP
    SELECT COUNT(*) INTO n FROM v\$session WHERE schemaname = '$OWNER' OR module = '$MODULE';
    EXIT WHEN n = 0;
    DBMS_SESSION.SLEEP(2);
  END LOOP;
  SELECT COUNT(*) INTO n FROM dba_users WHERE username = '$OWNER';
  IF n > 0 THEN EXECUTE IMMEDIATE 'DROP USER $OWNER CASCADE'; END IF;
  SELECT COUNT(*) INTO n FROM dba_tablespaces WHERE tablespace_name = '$TS';
  IF n > 0 THEN EXECUTE IMMEDIATE 'DROP TABLESPACE $TS INCLUDING CONTENTS AND DATAFILES'; END IF;
END;
/
SQL
  ) || { log "drop_all: $(grep -m1 -E 'ORA-|SP2-' <<<"$out")"; return 1; }
}
gone() { [ "$(ts_count)" = 0 ] && [ "$(user_count)" = 0 ] && df_absent "$PRIMARY_HOST" && [ "$(suspended_in_pdb)" = 0 ]; }
suspended_now() { [ "$(in_pdb <<<"SELECT COUNT(*) FROM dba_resumable WHERE status = 'SUSPENDED' AND error_number = 1652;" | tr -d '[:space:]')" = 1 ]; }

eval "$(declare -f lab_precondition | sed '1s/^lab_precondition/base_pre/')"
lab_precondition() {
  base_pre || return 1
  space_prepare lab_temp01.dbf || return 1
}

inject() {
  local out t0
  TRIED=1
  CREATE_AT=$(date +%s)
  in_pdb >/dev/null <<SQL || { FAILS+=("creating $TS, $OWNER or the job failed"); return 1; }
CREATE TEMPORARY TABLESPACE $TS TEMPFILE '$DF' SIZE 20M AUTOEXTEND OFF;
CREATE USER $OWNER NO AUTHENTICATION TEMPORARY TABLESPACE $TS;
GRANT CREATE SESSION, RESUMABLE, CREATE JOB TO $OWNER;
BEGIN
  DBMS_SCHEDULER.CREATE_JOB(job_name => '$OWNER.$JOB', job_type => 'PLSQL_BLOCK', enabled => FALSE, auto_drop => FALSE,
    job_action => q'[DECLARE n NUMBER; BEGIN
      EXECUTE IMMEDIATE 'ALTER SESSION ENABLE RESUMABLE TIMEOUT $RESUMABLE_TIMEOUT NAME ''lab temp sort''';
      DBMS_APPLICATION_INFO.SET_MODULE('$MODULE', NULL);
      SELECT MAX(rn + LENGTH(pad)) INTO n FROM (SELECT ROW_NUMBER() OVER (ORDER BY DBMS_RANDOM.VALUE) rn, RPAD('x', 100, 'x') pad FROM dual CONNECT BY LEVEL <= 3000000);
    END;]');
END;
/
SQL
  log "created $TS (20 MB, no autoextend), $OWNER and the job in $PDB"
  ALERT_BEFORE=$(alert_count "resumable session 'lab temp sort' was suspended")
  [[ $ALERT_BEFORE =~ ^[0-9]+$ ]] || { FAILS+=("could not read the alert log before the inject ('$ALERT_BEFORE')"); return 1; }
  t0=$(date +%s)
  in_pdb >/dev/null <<<"EXEC DBMS_SCHEDULER.ENABLE('$OWNER.$JOB');" || { FAILS+=("enabling the job failed"); return 1; }
  wait_until 180 "the sort statement suspended with ORA-01652" suspended_now || { FAILS+=("no statement of $PDB was suspended with ORA-01652 within 180 s"); return 1; }
  SUSPENDED_AT=$(date +%s)
  SUSP_SECS=$((SUSPENDED_AT - t0))
  out=$(in_pdb <<<"SELECT status || '|' || error_number || '|' || REPLACE(error_msg, '|', '/') FROM dba_resumable WHERE status = 'SUSPENDED';" | head -n1 | tr -d '\r')
  SUSP_STATUS=${out%%|*}
  SUSP_ERR=${out#*|}
  log "suspended after ${SUSP_SECS}s: $SUSP_ERR"
  out=$(in_pdb <<<"SELECT NVL(SUM(blocks), 0) FROM v\$tempseg_usage WHERE tablespace = '$TS';" | tr -d '[:space:]')
  [[ $out =~ ^[0-9]+$ ]] && TEMP_BLOCKS=$out
  out=$(in_pdb <<<"SELECT used_blocks || ' ' || total_blocks FROM v\$sort_segment WHERE tablespace_name = '$TS';" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//')
  read -r SORT_USED SORT_TOTAL <<<"$out"
  [[ $SORT_USED =~ ^[0-9]+$ ]] || { SORT_USED=null SORT_TOTAL=null; }
  [[ $SORT_TOTAL =~ ^[0-9]+$ ]] || SORT_TOTAL=null
  return 0
}
after_detect() {
  local rc=0 o first
  # the alert of the lab tablespace (its label), warning or critical: the ratio is 2432/2560 = 0.95, exactly the critical threshold (assumption: float equality decides the tier), so the severity is recorded, not asserted
  if wait_until 120 "OracleTablespaceUsageHigh for $TS delivered" ts_alert_seen "$TS" "$T_INJECT"; then SEV_NAME=$(ts_alert_severity "$TS" "$T_INJECT")
  else FAILS+=("no OracleTablespaceUsageHigh notification carries tablespace_name=$TS"); rc=1; fi
  VIEW_ROW=$(in_pdb <<<"SELECT used_space || ' of ' || tablespace_size FROM dba_tablespace_usage_metrics WHERE tablespace_name = '$TS';" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//')
  log "DBA_TABLESPACE_USAGE_METRICS $TS: '$VIEW_ROW'"
  [ -n "$VIEW_ROW" ] || { FAILS+=("DBA_TABLESPACE_USAGE_METRICS has no row for $TS after the alert fired"); rc=1; }
  # when the stock receiver first reported the tablespace, seconds after the create
  first=$(curl -fsS "$VM/api/v1/export" --data-urlencode "match[]=oracledb.tablespace_size.usage{service.instance.id=\"$PRIMARY_SID\",tablespace_name=\"$TS\"}" --data-urlencode "start=$CREATE_AT" \
    | jq -s -r '[.[].timestamps[0]] | min // empty')
  [[ $first =~ ^[0-9]+$ ]] && VIEW_DELAY=$((first / 1000 - CREATE_AT))
  log "first oracledb.tablespace_size.usage series of $TS ${VIEW_DELAY}s after the create"
  ROOT_SUSP=$(vm_query "max(last_over_time(oracledb.resumable.suspended{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"CDB\$ROOT\"}[2m]))")
  : "${ROOT_SUSP:=null}"
  [ "$ROOT_SUSP" = 0 ] || { FAILS+=("oracledb.resumable.suspended of CDB\$ROOT is '$ROOT_SUSP', not 0 (the row of the PDB session is counted in the root)"); rc=1; }
  ALERT_SUSP_LINES=$(($(alert_count "resumable session 'lab temp sort' was suspended") - ALERT_BEFORE))
  [ "$ALERT_SUSP_LINES" -ge 1 ] 2>/dev/null || { FAILS+=("the alert log gained no suspension line for the lab session during this run"); rc=1; }
  # the top 10 consumers (oracledb.temp_segment.usage) name the lab session on LAB_TEMP
  TOPN_ROWS=$(vm_query "count(last_over_time(oracledb.temp_segment.usage{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\",oracledb.tablespace.name=\"$TS\",oracledb.user.name=\"SYS\"}[2m]))")
  : "${TOPN_ROWS:=null}"
  [ "${TOPN_ROWS:-0}" -ge 1 ] 2>/dev/null || { FAILS+=("oracledb.temp_segment.usage has no series for $TS and user SYS (the scheduler job session shows SYS in V\$SESSION, measured 2026-12-04, schema $OWNER)"); rc=1; }
  o=$(in_pdb <<<"SELECT COUNT(*) FROM v\$tempseg_usage WHERE tablespace = '$TS';" | tr -d '[:space:]')
  [ "${o:-0}" -ge 1 ] 2>/dev/null || { FAILS+=("V\$TEMPSEG_USAGE has no row for $TS during the suspension"); rc=1; }
  LAG_DURING=$(lag_pair)
  return "$rc"
}
revert() {
  local rc=0
  [ -n "$TRIED" ] || return 0
  DROP_AT=$(date +%s)
  retry drop_all || { FAILS+=("dropping the job, $OWNER and $TS in $PDB failed three times: $DF (20 MB) may be left on $PRIMARY_HOST"); return 1; }
  wait_until 60 "$TS, $OWNER, the tempfile gone and nothing suspended" gone || { FAILS+=("$TS, $OWNER, $DF or a suspended statement still present 60 s after the drop"); rc=1; }
  # a create cut short by Ctrl-C may still be running in the remote sqlplus: look again after a pause, drop again if objects appeared
  sleep 10
  if ! gone; then
    log "objects appeared after the first drop (an interrupted create finished late): dropping again"
    retry drop_all || { FAILS+=("the second drop failed three times: $DF (20 MB) may be left on $PRIMARY_HOST"); return 1; }
    wait_until 60 "everything gone (second drop)" gone || { FAILS+=("lab objects or a suspended statement remain 60 s after the second drop"); rc=1; }
  fi
  TMP_FILE_AFTER=$(df_absent "$PRIMARY_HOST" && echo absent || echo present)
  log "dropped; tempfile on the primary: $TMP_FILE_AFTER"
  wait_until 300 "pair healthy" healthy_pair || { FAILS+=("pair not healthy after the drop"); rc=1; }
  LAG_AFTER=$(lag_pair)
  return "$rc"
}

extra_checks() {
  local a=${SUSPENDED_AT:-} b=${DROP_AT:-} susp tu tl tseg hb hbs err
  [ -n "$a" ] && [ -n "$b" ] || return 0
  susp=$(series_stats "oracledb.resumable.suspended{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}" "$a" "$b" 15) || susp=null
  tu=$(series_max "oracledb.tablespace_size.usage{service.instance.id=\"$PRIMARY_SID\",tablespace_name=\"$TS\",oracle.db.pdb=\"$PDB\"}" "$CREATE_AT" "$b") || tu=null
  tl=$(series_max "oracledb.tablespace_size.limit{service.instance.id=\"$PRIMARY_SID\",tablespace_name=\"$TS\",oracle.db.pdb=\"$PDB\"}" "$CREATE_AT" "$b") || tl=null
  tseg=$(series_max "oracledb.temp_segment.usage{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\",oracledb.tablespace.name=\"$TS\"}" "$CREATE_AT" "$b") || tseg=null
  hb=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 15) || hb=null
  hbs=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$STANDBY_SID\"}" "$a" "$b" 15) || hbs=null
  err=$(collector_errors "$CREATE_AT" "$b") || err=null
  EXTRA_JSON=$(jq -n -c --argjson c "$CREATE_AT" --argjson a "$a" --argjson b "$b" --argjson susp "${susp:-null}" --argjson tu "${tu:-null}" --argjson tl "${tl:-null}" --argjson tseg "${tseg:-null}" \
    --argjson hb "${hb:-null}" --argjson hbs "${hbs:-null}" --argjson err "${err:-null}" --argjson ssecs "${SUSP_SECS:-null}" \
    --argjson tblocks "${TEMP_BLOCKS:-null}" --argjson sused "${SORT_USED:-null}" --argjson stotal "${SORT_TOTAL:-null}" --argjson delay "${VIEW_DELAY:-null}" \
    --argjson alines "${ALERT_SUSP_LINES:-null}" --arg sevname "$SEV_NAME" --argjson topn "${TOPN_ROWS:-null}" \
    --arg pdb "$PDB" --arg ts "$TS" --arg status "$SUSP_STATUS" --arg err_msg "$SUSP_ERR" --arg vrow "$VIEW_ROW" --arg root "${ROOT_SUSP:-}" \
    --arg l0 "$LAG_BEFORE" --arg l1 "$LAG_DURING" --arg l2 "$LAG_AFTER" --arg tf "$TMP_FILE_AFTER" \
    '{pdb: $pdb, tablespace: $ts, tempfile_mb: 20, autoextend: false, create_epoch: $c, suspended_epoch: $a, drop_epoch: $b, suspended_s: ($b - $a),
      suspension: {status: $status, error: $err_msg, seconds_from_enable: $ssecs, alert_log_suspend_lines: $alines},
      temp_use: {tempseg_usage_blocks: $tblocks, sort_segment_used_blocks: $sused, sort_segment_total_blocks: $stotal},
      stock_metrics_view: {row_after_alert: $vrow, first_series_seconds_after_create: $delay, usage_values: $tu, limit_values: $tl},
      oracledb_receiver: {resumable_suspended_pdb: $susp, root_resumable_suspended_during: $root},
      temp_segment_usage: {series_during: $topn, values: $tseg},
      heartbeat_primary: $hb, heartbeat_standby: $hbs, collector_log: $err,
      tempfile_after_drop_primary: $tf, tablespace_usage_alert_severity: $sevname,
      lag_transport_apply_s: {before: $l0, during: $l1, after_drop: $l2}}')
  log "extra: $EXTRA_JSON"
}
run_scenario temp-exhausted
