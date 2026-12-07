#!/usr/bin/env bash
# Scenario cursor-contention (ADR 0010 tier 2, group 5): in PDB19 of the CDB19 primary on ora-au-lab two faults of the same family run side by side. (1) One statement is executed 120 times under 120 different values of the session parameter optimizer_index_cost_adj, so that it has 120 child cursors (OPTIMIZER_MISMATCH in V$SQL_SHARED_CURSOR); V$SQLAREA VERSION_COUNT of it is 120. (2) Three sessions execute in a loop one statement (a UNION ALL of 500 branches over one table) while a fourth session gathers statistics on that table with NO_INVALIDATE => FALSE once a second, which invalidates the cursors that depend on it. Observed, not explained: by hand in 40 s (obenhub-runs/t2g5/m4-exp.log) the executed statement had 5 loads and 5 invalidations and the event gained 65 waits and 37.0 s; in trial 3 (trial3.log) the executed statement had 1 load, 0 invalidations and 48 executions at the alert, while at the revert the recursive statistics statements of the lab module had 1878 and 579 invalidations; which cursor the waiters wait for is not established, and the executed statement was no longer in V$SQLAREA when the revert listed the lab rows (not examined). The calls are long on purpose (one PL/SQL loop per session, the executors and the invalidator each run as one call) and are bounded by HOLD_CAP and the unit's RuntimeMaxSec; OracleLongActiveCall is allowed for that reason. The sessions are bequeath sysdba sqlplus (OS authentication, no password), run in one transient systemd unit (obenhub-cursor) so that the revert is systemctl stop. The lab owner LAB_CUR_OWNER has no authentication (CREATE USER ... NO AUTHENTICATION, never logged in as); it and its table are created in PDB19 and dropped by the revert; nothing else is touched (no parameter at system level, no other container, not the standby, no flush of the shared pool: the revert purges the cursors of the two lab statements one by one with DBMS_SHARED_POOL.PURGE).
# Expectation, derived from packs/oracledb-dg/rules.yml and queries-slow.yaml: OracleCursorMutexContention (warning) fires for CDB19 when the rate of oracledb.wait_event.time{oracledb.wait.event="cursor: pin S wait on X"} (V$SYSTEM_EVENT, 15 s receiver) stays above 0.5 s per second for 5 minutes (about 0.9 s per second by hand, obenhub-runs/t2g5/m4-exp.log; 0.8 s per second in trial 3 and 1.2 in trial 2, arithmetic in the runbook section OracleCursorMutexContention); OracleHighCursorVersionCount (warning) fires for CDB19 / PDB19 when oracledb.sql.max_version_count (V$SQLAREA VERSION_COUNT, the 5 minute receiver) stays above 100 for 10 minutes. The scenario also reads V$SQL_SHARED_CURSOR itself (119 or more of the 120 children with OPTIMIZER_MISMATCH = Y) and V$SYSTEM_EVENT before, at the alert and at the revert.
# ALLOW, a consequence of the same load, not a separate fault: OracleLongActiveCall (the long calls above stay active past the 60 s lab limit; the first trial, 2026-12-07, delivered it and the scenario reported it as unexpected). Any other alert is reported as unexpected.
# Pre-flight (all read-only, before anything is changed): the pair healthy and SYNCHRONIZED, PDB19 READ WRITE, the unit and LAB_CUR_OWNER absent, no session with the lab module, no cursor of the lab in V$SQLAREA (the two marked statements, module lab-cursor, parsing schema LAB_CUR_OWNER), 2 MB free in the default tablespace, the receivers reporting oracledb.sql.max_version_count for PDB19 (a sample in the last 10 minutes) at no more than 20, oracledb.wait_event.time flowing, no OracleHighCursorVersionCount alert active. An older gauge does not block: the gauge of a run falls to 0 at the next 5 minute collection after the purge.
# Revert: from the shared exit trap (also on Ctrl-C and when the inject failed half way), idempotent, three attempts per step: systemctl stop of the unit; if that fails it is reported (FAILS) and the sessions of the scenario (module lab-cursor in PDB19) are killed with ALTER SYSTEM KILL SESSION ... IMMEDIATE instead; wait until no lab session remains; purge the lab cursors one by one (V$SQLAREA rows of the two marked statements, module lab-cursor or parsing schema LAB_CUR_OWNER; flag C of DBMS_SHARED_POOL.PURGE; the rows before and after the purge are logged and each failure is counted and reported); DROP USER CASCADE (only if it exists), attempted whatever happened before, and a failure of it does not skip the later steps; then the pair healthy. The check that nothing is left is exactly: no LAB_CUR_OWNER, no session of module lab-cursor and no V$SQLAREA row matching that predicate in PDB19. Every failing step is a FAILS entry. Limit: RuntimeMaxSec on the unit is a net on the VM side only: if neither the stop nor the kill works (ssh or the database unreachable) the sessions end by themselves HOLD_CAP seconds after their start and the unit at RUNTIME_MAX, and the cursors and the user have to be removed by hand; this path was not exercised. Residue the revert does not remove: the optimizer statistics history of the dropped table (one row set per gather, about one per second of load; the default retention purges it).
# shellcheck disable=SC1091,SC2016,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-long.sh"

EXPECT=("OracleCursorMutexContention:$PRIMARY_SID" "OracleHighCursorVersionCount:$PRIMARY_SID")
ALLOW=("OracleLongActiveCall:$PRIMARY_SID")
DETECT_DEADLINE=1800
DETECT_TIMEOUT=1800
RESOLVE_TIMEOUT=1200
SETTLE_TIMEOUT=1200
HOLD_AFTER_DETECT=30

PDB=PDB19
UNIT=obenhub-cursor
OWNER=LAB_CUR_OWNER
TAB=LAB_CUR_T
MODULE=lab-cursor
HOLD_CAP=2400
RUNTIME_MAX=2600
LIM_WARN=60
LIM_CRIT=180
EXECUTORS=3
VERSIONS=120
BRANCHES=500
EVENT='cursor: pin S wait on X'
MARK_V='lab_cursor_versions'
MARK_H='lab_cursor_hot'
MIN_FREE_MB=2
VERSION_LIMIT=100

CON="" UNIT_TRIED="" START_AT="" LOAD_AT="" STOP_AT="" DEF_TS="" LAG_BEFORE="" LAG_DURING="" LAG_AFTER=""
SE0="" SE1="" SE2="" VER_PEAK=none VER_OTHERS=none EVENT_COUNTER_MAX=none REASONS="" VERS_ROW="" HOT_ROW="" PURGED=0 PURGE_FAILED=0 PURGE_BEFORE="" PURGE_AFTER=""
# the V$SQLAREA rows that belong to the lab: the two marked statements, whatever was parsed while a session of the scenario's module ran (recursive SQL of DBMS_STATS, the PL/SQL blocks), whatever was parsed as the lab owner; the same predicate counts, purges and decides "gone"
LAB_PRED="(sql_text LIKE 'select /* $MARK_V */%' OR sql_text LIKE 'select /* $MARK_H */%' OR module = '$MODULE' OR parsing_schema_name = '$OWNER')"

# the sessions, run as oracle inside the unit (env: ORACLE_*, PDB OWNER TAB MODULE CAP EXECUTORS VERSIONS BRANCHES MARK_V MARK_H): first one session makes the versions and ends, then the executors and the invalidator run until CAP seconds have passed
read -r -d '' HOLDER <<'HOLDER_EOF'
export PATH="$ORACLE_HOME/bin:$PATH"
GEN="sqlt := 'select /* $MARK_H */ count(*) from ('; FOR i IN 1..$BRANCHES LOOP sqlt := sqlt || 'select id from $OWNER.$TAB where id=' || i || CASE WHEN i < $BRANCHES THEN ' union all ' ELSE ')' END; END LOOP;"
versions() {
  sqlplus -s -L '/ as sysdba' <<SQL
whenever sqlerror exit failure
alter session set container=$PDB;
exec dbms_application_info.set_module('$MODULE', 'versions')
DECLARE x NUMBER;
BEGIN
  FOR i IN 1 .. $VERSIONS LOOP
    EXECUTE IMMEDIATE 'alter session set optimizer_index_cost_adj=' || i;
    EXECUTE IMMEDIATE 'select /* $MARK_V */ count(*) from $OWNER.$TAB where id = 1' INTO x;
  END LOOP;
END;
/
exit
SQL
  echo "versions ended rc=$? epoch=$(date +%s)"
}
executor() {
  sqlplus -s -L '/ as sysdba' <<SQL
whenever sqlerror exit failure
set serveroutput on
alter session set container=$PDB;
exec dbms_application_info.set_module('$MODULE', 'executor')
DECLARE x NUMBER; n NUMBER := 0; sqlt CLOB; t_end TIMESTAMP := SYSTIMESTAMP + NUMTODSINTERVAL($CAP, 'SECOND');
BEGIN
  $GEN
  WHILE SYSTIMESTAMP < t_end LOOP
    EXECUTE IMMEDIATE sqlt INTO x; n := n + 1;
  END LOOP;
  dbms_output.put_line('executor executions ' || n);
END;
/
exit
SQL
  echo "executor $1 ended rc=$? epoch=$(date +%s)"
}
invalidator() {
  sqlplus -s -L '/ as sysdba' <<SQL
whenever sqlerror exit failure
set serveroutput on
alter session set container=$PDB;
exec dbms_application_info.set_module('$MODULE', 'invalidator')
DECLARE n NUMBER := 0; t_end TIMESTAMP := SYSTIMESTAMP + NUMTODSINTERVAL($CAP, 'SECOND');
BEGIN
  DBMS_SESSION.SLEEP(3);
  WHILE SYSTIMESTAMP < t_end LOOP
    DBMS_STATS.GATHER_TABLE_STATS('$OWNER', '$TAB', no_invalidate => FALSE); n := n + 1;
    DBMS_SESSION.SLEEP(1);
  END LOOP;
  dbms_output.put_line('invalidations ' || n);
END;
/
exit
SQL
  echo "invalidator ended rc=$? epoch=$(date +%s)"
}
versions
for i in $(seq 1 $EXECUTORS); do executor "$i" & echo "executor $i started epoch=$(date +%s)"; done
invalidator &
echo "invalidator started epoch=$(date +%s)"
wait
HOLDER_EOF

# start_load: lib-long's start_holder passes PDB OWNER TAB MODULE CAP; this scenario needs a few more
start_load() {
  start_holder "$UNIT" "$HOLDER" --property=RuntimeMaxSec="$RUNTIME_MAX" \
    --setenv=EXECUTORS="$EXECUTORS" --setenv=VERSIONS="$VERSIONS" --setenv=BRANCHES="$BRANCHES" --setenv=MARK_V="$MARK_V" --setenv=MARK_H="$MARK_H"
}
lab_statements() { ora_sql "$PRIMARY_SID" <<<"SELECT COUNT(*) FROM v\$sqlarea WHERE con_id = $CON AND $LAB_PRED;" | tr -d '[:space:]'; }
# lab_rows_log WHEN: log the lab rows of V$SQLAREA (sql_id, module, parsing schema, version_count, loads, invalidations, executions, first 50 characters of the text)
lab_rows_log() {
  local out
  out=$(ora_sql "$PRIMARY_SID" <<SQL | tr -d '\r' | sed 's/^ *//; s/ *$//' | grep .
SELECT sql_id || ' module=' || NVL(module, '-') || ' schema=' || parsing_schema_name || ' versions=' || version_count || ' loads=' || loads || ' invalidations=' || invalidations || ' executions=' || executions || ' text=' || REPLACE(SUBSTR(sql_text, 1, 50), CHR(10), ' ')
FROM v\$sqlarea WHERE con_id = $CON AND $LAB_PRED ORDER BY sql_id;
SQL
  ) || out=""
  log "lab rows of V\$SQLAREA $1: $(grep -c . <<<"$out") row(s)"
  [ -z "$out" ] || while IFS= read -r l; do log "  $l"; done <<<"$out"
}
# hot_row: "<loads>|<invalidations>|<executions>|<version_count>" of the statement of the executors, in HOT_ROW
hot_row() {
  HOT_ROW=$(ora_sql "$PRIMARY_SID" <<<"SELECT loads || '|' || invalidations || '|' || executions || '|' || version_count FROM v\$sqlarea WHERE con_id = $CON AND sql_text LIKE 'select /* $MARK_H */%';" | tr -d '\r' | sed 's/^ *//; s/ *$//' | grep . | head -n1)
}
purge_all() {
  local out
  out=$(in_pdb <<SQL
DECLARE
  failed NUMBER := 0;
  n NUMBER := 0;
BEGIN
  FOR s IN (SELECT address, hash_value FROM v\$sqlarea WHERE con_id = $CON AND $LAB_PRED) LOOP
    BEGIN
      SYS.DBMS_SHARED_POOL.PURGE(RAWTOHEX(s.address) || ',' || s.hash_value, 'C');
      n := n + 1;
    EXCEPTION WHEN OTHERS THEN failed := failed + 1;
    END;
  END LOOP;
  DBMS_OUTPUT.PUT_LINE('PURGE ' || n || ' ' || failed);
END;
/
SQL
  ) || { log "purge_all: $(grep -m1 -E 'ORA-|SP2-' <<<"$out")"; PURGE_FAILED="the call itself failed"; return 1; }
  PURGED=$(awk '/^PURGE /{print $2}' <<<"$out" | tail -n1)
  PURGE_FAILED=$(awk '/^PURGE /{print $3}' <<<"$out" | tail -n1)
  [ "${PURGE_FAILED:-1}" = 0 ]
}
drop_user() {
  local out
  out=$(in_pdb <<SQL
DECLARE
  n NUMBER;
BEGIN
  SELECT COUNT(*) INTO n FROM dba_users WHERE username = '$OWNER';
  IF n > 0 THEN EXECUTE IMMEDIATE 'DROP USER $OWNER CASCADE'; END IF;
END;
/
SQL
  ) || { log "drop_user: $(grep -m1 -E 'ORA-|SP2-' <<<"$out")"; return 1; }
}
# kill_lab_sessions: kill the sessions of the scenario's module in PDB19
kill_lab_sessions() {
  local out
  out=$(in_pdb <<SQL
BEGIN
  FOR s IN (SELECT sid, serial# FROM v\$session WHERE module = '$MODULE') LOOP
    BEGIN
      EXECUTE IMMEDIATE 'ALTER SYSTEM KILL SESSION ''' || s.sid || ',' || s.serial# || ''' IMMEDIATE';
    EXCEPTION WHEN OTHERS THEN NULL;
    END;
  END LOOP;
END;
/
SQL
  ) || { log "kill_lab_sessions: $(grep -m1 -E 'ORA-|SP2-' <<<"$out")"; return 1; }
}
no_lab_session() { [ "$(module_sessions)" = 0 ]; }
gone() { [ "$(owner_count)" = 0 ] && [ "$(module_sessions)" = 0 ] && [ "$(lab_statements)" = 0 ]; }
# versions_seen: the statement of the versions has VERSIONS child cursors in V$SQLAREA, "<version_count>|<loaded>" in VERS_ROW
versions_seen() {
  VERS_ROW=$(ora_sql "$PRIMARY_SID" <<<"SELECT version_count || '|' || loaded_versions FROM v\$sqlarea WHERE con_id = $CON AND sql_text LIKE 'select /* $MARK_V */%';" | tr -d '\r' | sed 's/^ *//; s/ *$//' | head -n1)
  [ "${VERS_ROW%%|*}" = "$VERSIONS" ]
}
# sys_event: "<waits> <micro>" of the event in V$SYSTEM_EVENT, "0 0" when it has no row yet
sys_event() {
  local r
  r=$(ora_sql "$PRIMARY_SID" <<<"SELECT NVL(MAX(total_waits), 0) || ' ' || NVL(MAX(time_waited_micro), 0) FROM v\$system_event WHERE event = '$EVENT';" | tr -d '\r' | sed 's/^ *//; s/ *$//')
  [[ $r =~ ^[0-9]+\ [0-9]+$ ]] && echo "$r"
}
# waited_enough: the event has gained at least 5 s of wait since the pre-flight reading
waited_enough() {
  local now
  now=$(sys_event) || return 1
  [ $(( ${now#* } - ${SE0#* } )) -ge 5000000 ]
}

eval "$(declare -f lab_precondition | sed '1s/^lab_precondition/base_pre/')"
lab_precondition() {
  local s v
  base_pre || return 1
  long_preflight || return 1
  sync_ok || { PRE_ERR="the pair is not SYNCHRONIZED (protection level and fast-start failover status)"; return 1; }
  DEF_TS=$(in_pdb <<<"SELECT property_value FROM database_properties WHERE property_name = 'DEFAULT_PERMANENT_TABLESPACE';" | tr -d '[:space:]')
  [[ $DEF_TS =~ ^[A-Z][A-Z0-9_]*$ ]] || { PRE_ERR="cannot read the default permanent tablespace of $PDB: '$DEF_TS'"; return 1; }
  v=$(in_pdb <<<"SELECT NVL(ROUND(SUM(bytes) / 1048576), 0) FROM dba_free_space WHERE tablespace_name = '$DEF_TS';" | tr -d '[:space:]')
  { [[ $v =~ ^[0-9]+$ ]] && [ "$v" -ge "$MIN_FREE_MB" ]; } || { PRE_ERR="less than $MIN_FREE_MB MB free (or unreadable) in $DEF_TS of $PDB: '$v'"; return 1; }
  s=$(lab_statements)
  [ "$s" = 0 ] || { PRE_ERR="'$s' cursor(s) of the lab statements ($MARK_V, $MARK_H) are already in V\$SQLAREA: not ours (or unreadable); a leftover of an earlier run clears when the shared pool ages it out or by hand with DBMS_SHARED_POOL.PURGE on the rows the same predicate lists (lab README)"; return 1; }
  [ "$(vm_query "count(last_over_time(oracledb.wait_event.time{service.instance.id=\"$PRIMARY_SID\"}[2m]))")" -ge 1 ] 2>/dev/null \
    || { PRE_ERR="the receiver reports no oracledb.wait_event.time for $PRIMARY_SID (queries-primary.yaml deployed? mise run lab:oracle:collector)"; return 1; }
  [ "$(vm_query "count(last_over_time(oracledb.sql.max_version_count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}[10m]))")" = 1 ] 2>/dev/null \
    || { PRE_ERR="the receiver reports no oracledb.sql.max_version_count for $PDB of $PRIMARY_SID in the last 10 minutes (queries-slow.yaml deployed? mise run lab:oracle:collector)"; return 1; }
  v=$(vm_query "max(max_over_time(oracledb.sql.max_version_count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}[10m]))")
  { [[ $v =~ ^[0-9]+$ ]] && [ "$v" -le 20 ]; } || { PRE_ERR="oracledb.sql.max_version_count of $PDB was '$v' in the last 10 minutes, not at most 20: statements of others or of an earlier run still in the shared pool"; return 1; }
  [ "$(vm_query "count(ALERTS{alertname=\"OracleHighCursorVersionCount\",alertstate=\"firing\",service.instance.id=\"$PRIMARY_SID\"}) or vector(0)")" = 0 ] 2>/dev/null \
    || { PRE_ERR="OracleHighCursorVersionCount is already firing for $PRIMARY_SID"; return 1; }
  SE0=$(sys_event) || { PRE_ERR="cannot read $EVENT from V\$SYSTEM_EVENT"; return 1; }
  LAG_BEFORE=$(lag_pair)
  log "$PDB default tablespace $DEF_TS; $EVENT in V\$SYSTEM_EVENT before: $SE0 (waits micro); lag before (transport apply) $LAG_BEFORE"
}

inject() {
  UNIT_TRIED=1
  START_AT=$(date +%s)
  in_pdb >/dev/null <<SQL || { FAILS+=("creating $OWNER or its table failed"); return 1; }
CREATE USER $OWNER NO AUTHENTICATION QUOTA 2M ON $DEF_TS;
CREATE TABLE $OWNER.$TAB (id NUMBER PRIMARY KEY, note VARCHAR2(20));
INSERT INTO $OWNER.$TAB SELECT level, 'x' FROM dual CONNECT BY level <= 10;
COMMIT;
SQL
  log "created $OWNER.$TAB (10 rows) in $PDB"
  start_load || { FAILS+=("systemd-run of the load unit failed"); return 1; }
  LOAD_AT=$(date +%s)
  wait_until 120 "$VERSIONS child cursors of the versions statement" versions_seen || { FAILS+=("the versions statement has '${VERS_ROW:-none}' (version_count|loaded), not $VERSIONS, 120 s after the start"); return 1; }
  log "versions statement: $VERS_ROW (version_count|loaded_versions)"
  wait_until 180 "at least 5 s of $EVENT in V\$SYSTEM_EVENT" waited_enough || { FAILS+=("the executors gained less than 5 s of $EVENT within 180 s of the start (before $SE0, now $(sys_event))"); return 1; }
  log "$EVENT in V\$SYSTEM_EVENT: $(sys_event) (waits micro)"
}
after_detect() {
  local rc=0 base=${LOAD_AT:-$START_AT} v
  SE1=$(sys_event) || SE1=""
  log "$EVENT in V\$SYSTEM_EVENT at the alerts: ${SE1:-unreadable}"
  REASONS=$(ora_sql "$PRIMARY_SID" <<SQL | tr -d '\r' | sed 's/^ *//; s/ *$//' | grep . | head -n1
SELECT COUNT(*) || '|' || NVL(SUM(CASE WHEN optimizer_mismatch = 'Y' THEN 1 ELSE 0 END), 0) || '|' || NVL(SUM(CASE WHEN bind_mismatch = 'Y' THEN 1 ELSE 0 END), 0)
FROM v\$sql_shared_cursor WHERE con_id = $CON AND sql_id = (SELECT sql_id FROM v\$sqlarea WHERE con_id = $CON AND sql_text LIKE 'select /* $MARK_V */%');
SQL
  ) || REASONS=""
  hot_row
  log "hot statement (loads|invalidations|executions|version_count): ${HOT_ROW:-unreadable}"
  log "V\$SQL_SHARED_CURSOR of the versions statement (children|optimizer_mismatch|bind_mismatch): ${REASONS:-unreadable}"
  case $REASONS in "$VERSIONS|"*) v=${REASONS#*|}; v=${v%%|*}; [ "$v" -ge $((VERSIONS - 1)) ] || { FAILS+=("only $v of $VERSIONS children have OPTIMIZER_MISMATCH = Y"); rc=1; } ;; *) FAILS+=("V\$SQL_SHARED_CURSOR does not show $VERSIONS children for the versions statement: '$REASONS'"); rc=1 ;; esac
  VER_PEAK=$(series_peak "oracledb.sql.max_version_count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}" "$base" "$(date +%s)") || VER_PEAK=none
  [ "$VER_PEAK" = "$VERSIONS" ] || { FAILS+=("oracledb.sql.max_version_count of $PDB peaked at '$VER_PEAK', not $VERSIONS"); rc=1; }
  v=$(vm_query "max(max_over_time(oracledb.sql.max_version_count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name!=\"$PDB\"}[1h])) or vector(0)")
  VER_OTHERS=${v:-none}
  [[ $VER_OTHERS =~ ^[0-9]+$ ]] && [ "$VER_OTHERS" -le 20 ] || { FAILS+=("another container reports up to '$VER_OTHERS' versions in the last hour: not ours, the lab expects at most 20"); rc=1; }
  EVENT_COUNTER_MAX=$(series_peak "oracledb.wait_event.time{service.instance.id=\"$PRIMARY_SID\",oracledb.wait.event=\"$EVENT\"}" "$base" "$(date +%s)") || EVENT_COUNTER_MAX=none
  LAG_DURING=$(lag_pair)
  return "$rc"
}
revert() {
  local rc=0
  [ -n "$UNIT_TRIED" ] || return 0
  STOP_AT=$(date +%s)
  SE2=$(sys_event) || SE2=""
  if retry stop_unit; then
    log "load unit stopped"
  else
    FAILS+=("systemctl stop $UNIT failed three times: killing the sessions of module $MODULE instead (without that they end by themselves $HOLD_CAP s after their start, the unit stops at $RUNTIME_MAX s)")
    rc=1
    retry kill_lab_sessions || FAILS+=("killing the sessions of module $MODULE in $PDB failed three times")
  fi
  wait_until 120 "no lab session" no_lab_session || { FAILS+=("a lab session of $PDB remains 120 s after the stop"); rc=1; }
  PURGE_BEFORE=$(lab_statements)
  lab_rows_log "before the purge"
  retry purge_all || { FAILS+=("purging the lab cursors failed three times (last attempt, failed purges or the call: $PURGE_FAILED)"); rc=1; }
  PURGE_AFTER=$(lab_statements)
  log "lab rows of V\$SQLAREA: ${PURGE_BEFORE:-unreadable} before the purge, $PURGED purged, ${PURGE_AFTER:-unreadable} after"
  retry drop_user || { FAILS+=("dropping $OWNER in $PDB failed three times"); rc=1; }
  wait_until 60 "lab user, sessions and cursors gone" gone || { FAILS+=("$OWNER, a lab session or a lab row of V\$SQLAREA of $PDB remains 60 s after the drop"); rc=1; lab_rows_log "left after the drop"; }
  wait_until 300 "pair healthy" healthy_pair || { FAILS+=("pair not healthy after the stop"); rc=1; }
  LAG_AFTER=$(lag_pair)
  return "$rc"
}

extra_checks() {
  local a=${LOAD_AT:-} b=${STOP_AT:-} ev vc hb hbs err
  [ -n "$a" ] && [ -n "$b" ] || return 0
  ev=$(series_stats "oracledb.wait_event.time{service.instance.id=\"$PRIMARY_SID\",oracledb.wait.event=\"$EVENT\"}" "$a" "$b" 15) || ev=null
  vc=$(series_stats "oracledb.sql.max_version_count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}" "$a" "$b" 300) || vc=null
  hb=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 15) || hb=null
  hbs=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$STANDBY_SID\"}" "$a" "$b" 15) || hbs=null
  err=$(collector_errors "$START_AT" "$b") || err=null
  EXTRA_JSON=$(jq -n -c --argjson s0 "$START_AT" --argjson a "$a" --argjson b "$b" --argjson ev "${ev:-null}" --argjson vc "${vc:-null}" --arg evcmax "$EVENT_COUNTER_MAX" \
    --arg verpeak "$VER_PEAK" --arg verothers "$VER_OTHERS" --argjson hb "${hb:-null}" --argjson hbs "${hbs:-null}" --argjson err "${err:-null}" \
    --arg pdb "$PDB" --arg owner "$OWNER" --arg vers "$VERS_ROW" --arg reasons "$REASONS" --arg se0 "$SE0" --arg se1 "$SE1" --arg se2 "$SE2" \
    --arg purged "$PURGED" --arg purgefailed "$PURGE_FAILED" --arg pbefore "$PURGE_BEFORE" --arg pafter "$PURGE_AFTER" --arg hot "$HOT_ROW" --arg l0 "$LAG_BEFORE" --arg l1 "$LAG_DURING" --arg l2 "$LAG_AFTER" \
    '{pdb: $pdb, owner: $owner, start_epoch: $s0, load_epoch: $a, stop_epoch: $b, load_s: ($b - $a),
      versions_statement_version_count_loaded: $vers, shared_cursor_children_optimizer_bind_mismatch: $reasons,
      v_system_event_waits_micro: {before: $se0, at_alert: $se1, at_revert: $se2},
      oracledb_receiver: {wait_event_time_counter_max: $evcmax, wait_event_series: $ev, version_count_max_peak: $verpeak, version_count_series: $vc, other_container_max_1h: $verothers},
      hot_statement_loads_invalidations_executions_versions: $hot,
      purge: {lab_rows_before: $pbefore, purged: $purged, failed: $purgefailed, lab_rows_after: $pafter},
      heartbeat_primary: $hb, heartbeat_standby: $hbs, collector_log: $err,
      lag_transport_apply_s: {before: $l0, during: $l1, after_stop: $l2}}')
  log "extra: $EXTRA_JSON"
}
run_scenario cursor-contention
