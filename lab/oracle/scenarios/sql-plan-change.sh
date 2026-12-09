#!/usr/bin/env bash
# Scenario sql-plan-change (ADR 0010 tier 2, group 7): in PDB19 of the CDB19 primary on ora-au-lab a schema-only user (LAB_PLAN_OWNER, CREATE USER ... NO AUTHENTICATION, never logged in as) owns a 30000-row table with a skewed column (50 rows 'Y', 29950 rows 'N'), an index on it and a histogram. One SQL*Plus session runs one statement with a bind variable eight times, binds Y,Y,N,N,N,Y,N,N (adaptive cursor sharing, 19c SQL Tuning Guide "Adaptive Cursor Sharing"): V$SQL then holds one SQL_ID with three child cursors and two distinct PLAN_HASH_VALUE values (index range scan and full table scan; measured by hand three times on 2026-12-09 on a 50000-row table, obenhub-runs/t2g7/t7.sql; the scenario uses 30000 rows to fit the free space of USERS). A loop of short calls (one SQL*Plus session each, about 2 to 3 s of CPU) runs a deliberately expensive statement (a self join of the table) until the revert. Nothing is changed at system level; only PDB19 of CDB19 is touched (not CDB19B, CDB26, the standby, no parameter, no flush of the shared pool).
# Asserted (no alert is expected, EXPECT is empty: several plans are not a fault, and the top statements are a log stream, ADR 0009 decision 3 and the rule decision in docs/runbooks/oracledb-dg.md): (1) V$SQL shows the two plans for the marked statement; (2) oracledb.sql.multi_plan.count of PDB19 rises by one and oracledb.sql.max_plan_count reads at least 2 (queries-slow.yaml, 5 minute receiver), the other containers do not change; (3) the db.server.top_query record of the expensive statement reaches VictoriaLogs (receiver oracledb/primary_topquery of lab/oracle/files/otelcol-obs.yaml): oracledb.sql_id equals the SQL_ID of V$SQL, db.namespace is PDB19, executions, elapsed time and buffer gets of the delta are above 0, oracledb.plan_hash_value equals PLAN_HASH_VALUE of V$SQL, the record carries no oracledb.query_plan (the lab Collector drops it); its rank by elapsed time among the records of its collection is recorded, not asserted (the pack's own unindexed foreign key query took 12.5 to 37 s per execution on 2026-12-09 and outranked it in two trials; since its rewrite it took 0.06 to 0.32 s with no or one application owner in the lab and 1.07 s on its first execution, obenhub-runs/fkfix/m8-L-N.log and cmp-*.log); (4) after the revert the gauge falls back. The receiver reports a cursor only when the previous collection already saw it (scraper.go collectTopNMetricData at contrib v0.166.0: a cursor not in its cache is seeded, never reported), so the record comes from the second collection after the load starts: up to 2 x 6 minutes.
# ALLOW: none. The load is one process at 100 percent CPUQuota with a duty cycle of about one third; a call lasts 2 to 3 s, so OracleLongActiveCall (60 s) stays quiet. Any alert is reported as unexpected.
# Pre-flight (all read-only, before anything is changed): the pair healthy and SYNCHRONIZED, PDB19 READ WRITE, the unit and LAB_PLAN_OWNER absent, no session of the lab module, no cursor of the lab in V$SQLAREA (the two marked statements, module lab-plan, parsing schema LAB_PLAN_OWNER), 10 MB free in the default tablespace, the host load average (1 minute) below 1, waited for up to 5 minutes (a scenario or job before it), the top_query receiver working (a db.server.top_query record of CDB19 in VictoriaLogs in the last 15 minutes, waited for up to 6 minutes), the gauge oracledb.sql.multi_plan.count of PDB19 equal to what V$SQL gives now (an earlier run's gauge falls at the next 5 minute collection after the purge, waited for up to 7 minutes).
# Revert: from the shared exit trap (also on Ctrl-C and when the inject failed half way), idempotent, three attempts per step: systemctl stop of the unit; if that fails it is reported (FAILS) and fallback_clear runs: for up to 120 s the sessions of module lab-plan in PDB19 are killed and DROP USER CASCADE is attempted until the user, the sessions and the unit are gone (a failing stop was exercised with stubs only, as in sequence-contention); wait until no lab session remains; DROP USER CASCADE first (a background job such as SQL Analyze could re-parse a statement as the owner between a purge and a later drop); then purge the lab cursors one by one with DBMS_SHARED_POOL.PURGE flag C (rows before and after are logged, failures counted and reported) and wait until the user, the sessions and the lab rows are gone; then the pair healthy and, bounded and only logged, the host load average. Check that nothing is left: no LAB_PLAN_OWNER, no session of module lab-plan and no V$SQLAREA row matching the predicate. Limit: RuntimeMaxSec on the unit is a net on the VM side only; if neither stop nor kill works (ssh or the database unreachable) the loop ends by itself HOLD_CAP seconds after its start and the cursors and the user are removed by hand; not exercised. After the revert the scenario waits up to 7 minutes for the gauge to fall back to its before value (the figure "after" of the extra JSON).
# shellcheck disable=SC1091,SC2016,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-long.sh"

EXPECT=()
ALLOW=()

PDB=PDB19
UNIT=obenhub-plan
OWNER=LAB_PLAN_OWNER
TAB=LAB_PLAN_T
MODULE=lab-plan
MARK_ACS=lab_plan_acs
MARK_TOP=lab_top_sql
# worst case from the start of the unit: PLANS_TIMEOUT 120 + 60 (heavy statement) + GAUGE_TIMEOUT 480 + TOPQ_TIMEOUT 1080 = 1740 s of waits, so the load must outlast them: HOLD_CAP 1800 (60 s for the read-back of the record), RUNTIME_MAX 1800 + 200 for the unit's own net
HOLD_CAP=1800
RUNTIME_MAX=2000
LIM_WARN=60
LIM_CRIT=180
CPU_QUOTA=100%
HEAVY_ROWS=250
HEAVY_GAP=6
MIN_FREE_MB=10
PLANS_TIMEOUT=120
GAUGE_TIMEOUT=480
TOPQ_TIMEOUT=1080
FALLBACK_S=120
FALLBACK_SLEEP=3

CON="" UNIT_TRIED="" START_AT="" LOAD_AT="" STOP_AT="" DEF_TS="" LAG_BEFORE="" LAG_DURING="" LAG_AFTER="" LOAD1="" LOAD0="" LOAD_AFTER=""
ACS_ROW="" ACS_ID="" HEAVY_ID="" HEAVY_PLAN="" M0="" MP0="" M_AT="" MP_AT="" M_PEAK=none MP_PEAK=none M_AFTER=none OTHERS_BEFORE="" OTHERS_AFTER=""
TOPQ_T="" TOPQ_AT="" TOPQ_REC="" TOPQ_RANK="" TOPQ_N="" TOPQ_TEXT="" RCV_COST="" PURGED=0 PURGE_FAILED=0 PURGE_BEFORE="" PURGE_AFTER=""
# the V$SQLAREA rows that belong to the lab: the two marked statements, whatever was parsed while a session of the scenario's module ran (recursive SQL of the statistics gather, the DDL), whatever was parsed as the lab owner; the same predicate counts, purges and decides "gone"
LAB_PRED="(sql_text LIKE 'select /* $MARK_ACS */%' OR sql_text LIKE 'select /* $MARK_TOP */%' OR module = '$MODULE' OR parsing_schema_name = '$OWNER')"

# the sessions, run as oracle inside the unit (env: ORACLE_*, PDB OWNER TAB MODULE CAP HEAVY_ROWS HEAVY_GAP MARK_ACS MARK_TOP): first one session runs the plan statement with eight binds, then the expensive statement is called in a loop (one session per call) until CAP seconds have passed; once the user is dropped the calls fail and, with whenever sqlerror, the loop ends
read -r -d '' HOLDER <<'HOLDER_EOF'
export PATH="$ORACLE_HOME/bin:$PATH"
plans() {
  sqlplus -s -L '/ as sysdba' <<SQL >/dev/null
whenever sqlerror exit failure
alter session set container=$PDB;
alter session set current_schema=$OWNER;
exec dbms_application_info.set_module('$MODULE', 'plans')
var b varchar2(1)
exec :b := 'Y'
select /* $MARK_ACS */ count(pad) from $OWNER.$TAB where flag = :b;
select /* $MARK_ACS */ count(pad) from $OWNER.$TAB where flag = :b;
exec :b := 'N'
select /* $MARK_ACS */ count(pad) from $OWNER.$TAB where flag = :b;
select /* $MARK_ACS */ count(pad) from $OWNER.$TAB where flag = :b;
select /* $MARK_ACS */ count(pad) from $OWNER.$TAB where flag = :b;
exec :b := 'Y'
select /* $MARK_ACS */ count(pad) from $OWNER.$TAB where flag = :b;
exec :b := 'N'
select /* $MARK_ACS */ count(pad) from $OWNER.$TAB where flag = :b;
select /* $MARK_ACS */ count(pad) from $OWNER.$TAB where flag = :b;
exit
SQL
  echo "plans ended rc=$? epoch=$(date +%s)"
}
heavy() {
  sqlplus -s -L '/ as sysdba' <<SQL >/dev/null
whenever sqlerror exit failure
alter session set container=$PDB;
alter session set current_schema=$OWNER;
exec dbms_application_info.set_module('$MODULE', 'heavy')
select /* $MARK_TOP */ count(*) from $OWNER.$TAB a, $OWNER.$TAB b where a.id <= $HEAVY_ROWS and mod(a.id + b.id, 7) = 0;
exit
SQL
}
plans
end=$((SECONDS + CAP)); n=0
while [ "$SECONDS" -lt "$end" ]; do
  heavy || { echo "heavy stopped after $n calls rc=$? epoch=$(date +%s)"; break; }
  n=$((n + 1)); sleep "$HEAVY_GAP"
done
echo "heavy loop ended after $n calls epoch=$(date +%s)"
HOLDER_EOF

start_load() {
  start_holder "$UNIT" "$HOLDER" --property=RuntimeMaxSec="$RUNTIME_MAX" --property=CPUQuota="$CPU_QUOTA" \
    --setenv=HEAVY_ROWS="$HEAVY_ROWS" --setenv=HEAVY_GAP="$HEAVY_GAP" --setenv=MARK_ACS="$MARK_ACS" --setenv=MARK_TOP="$MARK_TOP"
}
lab_statements() { ora_sql "$PRIMARY_SID" <<<"SELECT COUNT(*) FROM v\$sqlarea WHERE con_id = $CON AND $LAB_PRED;" | tr -d '[:space:]'; }
# lab_rows_log WHEN: log the lab rows of V$SQLAREA (sql_id, module, parsing schema, versions, executions, first 50 characters of the text)
lab_rows_log() {
  local out
  out=$(ora_sql "$PRIMARY_SID" <<SQL | tr -d '\r' | sed 's/^ *//; s/ *$//' | grep .
SELECT sql_id || ' module=' || NVL(module, '-') || ' schema=' || parsing_schema_name || ' versions=' || version_count || ' executions=' || executions || ' text=' || REPLACE(SUBSTR(sql_text, 1, 50), CHR(10), ' ')
FROM v\$sqlarea WHERE con_id = $CON AND $LAB_PRED ORDER BY sql_id;
SQL
  ) || out=""
  log "lab rows of V\$SQLAREA $1: $(grep -c . <<<"$out") row(s)"
  [ -z "$out" ] || while IFS= read -r l; do log "  $l"; done <<<"$out"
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
# fallback_clear: used when systemctl stop failed. A call killed between its end and the loop's next start begins a new session, so one kill pass is not enough: kill the lab sessions and try DROP USER CASCADE in a loop until the user, the sessions and the unit are gone (after the drop the calls fail and end the loop) or FALLBACK_S seconds have passed. The cursors are not part of the exit condition: they are purged by the revert after this returns, and `gone` checks them then. Failures inside the loop are expected and not reported; the caller reports a loop that did not finish.
fallback_clear() {
  local end=$((SECONDS + FALLBACK_S))
  while [ "$SECONDS" -lt "$end" ]; do
    kill_lab_sessions >/dev/null 2>&1
    drop_user >/dev/null 2>&1
    cleared && return 0
    sleep "$FALLBACK_SLEEP"
  done
  cleared
}
cleared() { [ "$(owner_count)" = 0 ] && [ "$(module_sessions)" = 0 ] && unit_down; }
no_lab_session() { [ "$(module_sessions)" = 0 ]; }
gone() { [ "$(owner_count)" = 0 ] && [ "$(module_sessions)" = 0 ] && [ "$(lab_statements)" = 0 ]; }
# plan_row MARK: "<distinct plans>|<children>|<bind aware children>|<sql_id>|<plan hashes, comma separated>" of the statement with the marker in PDB19, empty when it has no child
plan_row() {
  ora_sql "$PRIMARY_SID" <<SQL | tr -d '\r' | sed 's/^ *//; s/ *$//' | grep . | head -n1
SELECT COUNT(DISTINCT plan_hash_value) || '|' || COUNT(*) || '|' || SUM(CASE WHEN is_bind_aware = 'Y' THEN 1 ELSE 0 END) || '|' || MAX(sql_id) || '|' || LISTAGG(DISTINCT plan_hash_value, ',') WITHIN GROUP (ORDER BY plan_hash_value)
FROM v\$sql WHERE con_id = $CON AND sql_text LIKE 'select /* $1 */%' HAVING COUNT(*) > 0;
SQL
}
# plans_seen: the marked statement has exactly two distinct plans (ACS_ROW)
plans_seen() { ACS_ROW=$(plan_row "$MARK_ACS"); [ "${ACS_ROW%%|*}" = 2 ]; }
# heavy_seen: the expensive statement is in V$SQL; HEAVY_ID and HEAVY_PLAN from it
heavy_seen() {
  local r
  r=$(plan_row "$MARK_TOP") && [ -n "$r" ] || return 1
  HEAVY_ID=$(cut -d'|' -f4 <<<"$r"); HEAVY_PLAN=$(cut -d'|' -f5 <<<"$r")
  [[ $HEAVY_PLAN =~ ^[0-9]+$ ]]
}
# sql_gauge METRIC: what the metric's query gives now for PDB19, from V$SQL (the SQL of queries-slow.yaml in the root, as SYSDBA)
sql_gauge() {
  local col=$1
  ora_sql "$PRIMARY_SID" <<SQL | tr -d '[:space:]'
SELECT NVL($col, 0) FROM (
  SELECT SUM(CASE WHEN x.plans > 1 THEN 1 ELSE 0 END) AS multi_plan, MAX(x.plans) AS max_plans
  FROM (SELECT q.sql_id, COUNT(DISTINCT q.plan_hash_value) AS plans FROM v\$sql q
        JOIN cdb_users u ON u.con_id = q.con_id AND u.username = q.parsing_schema_name AND u.oracle_maintained = 'N'
        WHERE q.con_id = $CON AND q.plan_hash_value <> 0 GROUP BY q.sql_id) x);
SQL
}
# gauge METRIC: the series of PDB19, last value in the last 10 minutes (empty when none)
gauge_now() { vm_query "max(last_over_time($1{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}[10m]))"; }
# others_gauges: "<multi sum>|<max of max plans>" of the containers other than PDB19 (-1 when no series)
others_gauges() {
  echo "$(vm_query "sum(last_over_time(oracledb.sql.multi_plan.count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name!=\"$PDB\"}[10m])) or vector(-1)")|$(vm_query "max(last_over_time(oracledb.sql.max_plan_count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name!=\"$PDB\"}[10m])) or vector(-1)")"
}
gauge_equals_sql() {
  M0=$(sql_gauge multi_plan) && MP0=$(sql_gauge max_plans) || return 1
  [ "$(gauge_now oracledb.sql.multi_plan.count)" = "$M0" ] && [ "$(gauge_now oracledb.sql.max_plan_count)" = "$MP0" ]
}
gauges_risen() {
  M_AT=$(gauge_now oracledb.sql.multi_plan.count); MP_AT=$(gauge_now oracledb.sql.max_plan_count)
  [[ $M_AT =~ ^[0-9]+$ && $MP_AT =~ ^[0-9]+$ ]] && [ "$M_AT" -ge $((M0 + 1)) ] && [ "$MP_AT" -ge 2 ]
}
gauges_fallen() { M_AFTER=$(gauge_now oracledb.sql.multi_plan.count); [ "$M_AFTER" = "$M0" ] && [ "$(gauge_now oracledb.sql.max_plan_count)" = "$MP0" ]; }
# the top_query records of the expensive statement in PDB19 since the start
topq_filter() { printf '_time:>%s event_name:="db.server.top_query" service.instance.id:=%s db.namespace:=%s oracledb.sql_id:=%s' "$T_INJECT" "$PRIMARY_SID" "$PDB" "$HEAVY_ID"; }
topq_seen() { TOPQ_T=$(vl "$(topq_filter) | sort by (_time) | limit 1 | fields _time" | jq -r '._time // empty' | head -n1); [ -n "$TOPQ_T" ]; }
# receiver_cost: elapsed (ms), CPU (ms) and buffer gets per execution of the receiver's two statements in V$SQL (text starts with its marker comment; root cursor only, as V$SQL shows it)
receiver_cost() {
  ora_sql "$PRIMARY_SID" <<'SQL' | tr -d '\r' | sed 's/^ *//; s/ *$//' | grep . | paste -sd';' -
SELECT CASE WHEN sql_text LIKE '%SQL_FULLTEXT%' THEN 'top' ELSE 'plan' END || ' c' || child_number || ' exec ' || executions || ' elapsed_ms ' || ROUND(elapsed_time / GREATEST(executions, 1) / 1000) || ' cpu_ms ' || ROUND(cpu_time / GREATEST(executions, 1) / 1000) || ' buffer_gets ' || ROUND(buffer_gets / GREATEST(executions, 1))
FROM v$sql WHERE con_id = 1 AND sql_text LIKE '/* otel-collector */%' AND (sql_text LIKE '%SQL_FULLTEXT%' OR sql_text LIKE '%V$SQL_PLAN_STATISTICS_ALL%') AND executions > 0 ORDER BY 1;
SQL
}
# load_low: the 1 minute load average of the primary's host is below 1 (LOAD1 keeps the last reading)
load_low() { LOAD1=$(rn "$PRIMARY_HOST" cat /proc/loadavg | awk '{print $1}'); awk -v l="${LOAD1:-9}" 'BEGIN{exit !(l < 1)}'; }
gauge_reported() { [ "$(vm_query "count(last_over_time(oracledb.sql.multi_plan.count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}[10m]))")" = 1 ]; }
topq_flowing() { [ "$(vl_count "_time:15m event_name:=\"db.server.top_query\" service.instance.id:=$PRIMARY_SID")" -ge 1 ] 2>/dev/null; }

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
  [ "$s" = 0 ] || { PRE_ERR="'$s' cursor(s) of the lab statements ($MARK_ACS, $MARK_TOP, module $MODULE) are already in V\$SQLAREA: not ours (or unreadable); a leftover of an earlier run clears when the shared pool ages it out or by hand with DBMS_SHARED_POOL.PURGE on the rows the same predicate lists (lab README)"; return 1; }
  wait_until 300 "the 1 minute load average of $PRIMARY_HOST below 1" load_low || { PRE_ERR="the 1 minute load average of $PRIMARY_HOST is '${LOAD1:-unreadable}', not below 1 after 5 minutes: something else is running"; return 1; }
  LOAD0=$LOAD1
  wait_until 360 "a db.server.top_query record of $PRIMARY_SID in VictoriaLogs in the last 15 minutes" topq_flowing || { PRE_ERR="no db.server.top_query record of $PRIMARY_SID in VictoriaLogs in the last 15 minutes (receiver oracledb/primary_topquery of otelcol-obs.yaml deployed? C##OBENHUB_MON granted V\$SQL, V\$SQL_PLAN_STATISTICS_ALL and CDB_PROCEDURES: mise run lab:oracle:collector and lab/oracle/scripts/provision.sh)"; return 1; }
  wait_until 420 "oracledb.sql.multi_plan.count of $PDB reported" gauge_reported \
    || { PRE_ERR="the receiver reports no oracledb.sql.multi_plan.count for $PDB of $PRIMARY_SID in the last 10 minutes (queries-slow.yaml deployed? mise run lab:oracle:collector)"; return 1; }
  wait_until 420 "oracledb.sql.multi_plan.count and max_plan_count of $PDB equal to V\$SQL now" gauge_equals_sql || { PRE_ERR="the gauges of $PDB (multi_plan '$(gauge_now oracledb.sql.multi_plan.count)', max_plan_count '$(gauge_now oracledb.sql.max_plan_count)') differ from V\$SQL ('${M0:-unreadable}' / '${MP0:-unreadable}') 7 minutes on: the gauge of an earlier run has not fallen, or the statements of others change plans"; return 1; }
  OTHERS_BEFORE=$(others_gauges)
  LAG_BEFORE=$(lag_pair)
  log "$PDB default tablespace $DEF_TS; multi_plan $M0, max_plan_count $MP0 (V\$SQL and the gauge agree); other containers (sum|max) $OTHERS_BEFORE; load $LOAD0; lag before (transport apply) $LAG_BEFORE"
}

inject() {
  local v
  UNIT_TRIED=1
  START_AT=$(date +%s)
  in_pdb >/dev/null <<SQL || { FAILS+=("creating $OWNER, its table or its statistics failed"); return 1; }
exec dbms_application_info.set_module('$MODULE', 'setup')
CREATE USER $OWNER NO AUTHENTICATION QUOTA 40M ON $DEF_TS;
CREATE TABLE $OWNER.$TAB TABLESPACE $DEF_TS AS SELECT level id, CASE WHEN level <= 50 THEN 'Y' ELSE 'N' END flag, RPAD('x', 100, 'x') pad FROM dual CONNECT BY level <= 30000;
CREATE INDEX $OWNER.${TAB}_FLAG ON $OWNER.$TAB (flag);
exec DBMS_STATS.GATHER_TABLE_STATS('$OWNER', '$TAB', method_opt => 'FOR COLUMNS flag SIZE 254');
SQL
  v=$(in_pdb <<<"SELECT COUNT(*) FROM dba_histograms WHERE owner = '$OWNER' AND table_name = '$TAB' AND column_name = 'FLAG';" | tr -d '[:space:]')
  [ "$v" = 2 ] || { FAILS+=("the histogram on $OWNER.$TAB.FLAG has '$v' buckets, not 2"); return 1; }
  log "created $OWNER.$TAB (30000 rows, 50 of them 'Y', index and histogram on FLAG) in $PDB"
  start_load || { FAILS+=("systemd-run of the load unit failed"); return 1; }
  LOAD_AT=$(date +%s)
  wait_until "$PLANS_TIMEOUT" "two plans for the statement $MARK_ACS in V\$SQL" plans_seen || { FAILS+=("V\$SQL shows '${ACS_ROW:-no row}' (plans|children|bind aware|sql_id|hashes) for $MARK_ACS, not two plans, ${PLANS_TIMEOUT}s after the start"); return 1; }
  log "plan statement: $ACS_ROW (distinct plans|children|bind aware children|sql_id|plan hashes)"
  wait_until 60 "the statement $MARK_TOP in V\$SQL" heavy_seen || { FAILS+=("the statement $MARK_TOP is not in V\$SQL 60 s after the plans"); return 1; }
  log "expensive statement: sql_id $HEAVY_ID, plan hash $HEAVY_PLAN"
  wait_until "$GAUGE_TIMEOUT" "oracledb.sql.multi_plan.count of $PDB at least $((M0 + 1)) and max_plan_count at least 2" gauges_risen \
    || { FAILS+=("oracledb.sql.multi_plan.count of $PDB is '${M_AT:-none}' (before $M0) and max_plan_count '${MP_AT:-none}' (before $MP0) ${GAUGE_TIMEOUT}s after the plans: expected at least $((M0 + 1)) and 2"); return 1; }
  OTHERS_AFTER=$(others_gauges)
  LAG_DURING=$(lag_pair)
  [ "$OTHERS_AFTER" = "$OTHERS_BEFORE" ] || FAILS+=("the several-plans gauges of the other containers changed: (sum|max) $OTHERS_BEFORE before, $OTHERS_AFTER now")
  M_PEAK=$(series_peak "oracledb.sql.multi_plan.count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}" "$LOAD_AT" "$(date +%s)") || M_PEAK=none
  MP_PEAK=$(series_peak "oracledb.sql.max_plan_count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}" "$LOAD_AT" "$(date +%s)") || MP_PEAK=none
  log "gauges of $PDB: multi_plan $M0 -> $M_AT, max_plan_count $MP0 -> $MP_AT; other containers $OTHERS_BEFORE -> $OTHERS_AFTER"
  wait_until "$TOPQ_TIMEOUT" "a db.server.top_query record of $HEAVY_ID in $PDB in VictoriaLogs" topq_seen || { FAILS+=("no db.server.top_query record of $HEAVY_ID in $PDB within ${TOPQ_TIMEOUT}s (up to two receiver collections)"); return 1; }
  TOPQ_AT=$(date +%s)
  topq_check
}
# topq_check: the fields of the record and its rank in the collection (same second)
topq_check() {
  local batch rec s q
  s=${TOPQ_T%Z}; s=${s%%.*}Z   # whole-second and fractional _time both give YYYY-MM-DDTHH:MM:SSZ
  rec=$(vl "$(topq_filter) _time:$s | sort by (_time) | limit 1" | head -n1)
  [ -n "$rec" ] || { FAILS+=("the top_query record at $TOPQ_T could not be read back"); return 1; }
  TOPQ_REC=$(jq -c '{sql_id: .["oracledb.sql_id"], namespace: .["db.namespace"], executions: .["oracledb.executions"], elapsed_s: .["oracledb.elapsed_time"], cpu_s: .["oracledb.cpu_time"], buffer_gets: .["oracledb.buffer_gets"], plan_hash_value: .["oracledb.plan_hash_value"], child_number: .["oracledb.child_number"], first_load: .["oracledb.plan.first_load"], last_load: .["oracledb.plan.last_load"], has_plan: (has("oracledb.query_plan"))}' <<<"$rec")
  TOPQ_TEXT=$(jq -r '.["db.query.text"] // ""' <<<"$rec" | cut -c1-160)
  log "top_query record at $TOPQ_T: $TOPQ_REC"
  log "obfuscated text: $TOPQ_TEXT"
  jq -e --arg id "$HEAVY_ID" --arg ph "$HEAVY_PLAN" '(.sql_id == $id) and (.namespace == "'"$PDB"'") and ((.executions | tonumber) > 0) and ((.elapsed_s | tonumber) > 0) and ((.buffer_gets | tonumber) > 0) and (.plan_hash_value == $ph) and (.has_plan | not)' <<<"$TOPQ_REC" >/dev/null \
    || FAILS+=("the top_query record does not match V\$SQL (sql_id $HEAVY_ID, plan hash $HEAVY_PLAN, executions, elapsed time and buffer gets above 0, namespace $PDB, no plan attribute): $TOPQ_REC")
  batch=$(vl "_time:$s event_name:=\"db.server.top_query\" service.instance.id:=$PRIMARY_SID | fields oracledb.sql_id, db.namespace, oracledb.elapsed_time") || batch=""
  TOPQ_N=$(jq -s 'length' <<<"$batch")
  TOPQ_RANK=$(jq -s --arg id "$HEAVY_ID" 'sort_by(-(.["oracledb.elapsed_time"] | tonumber)) | map(.["oracledb.sql_id"]) | index($id) // -1 | . + 1' <<<"$batch")
  q=$(jq -s -c 'sort_by(-(.["oracledb.elapsed_time"] | tonumber)) | .[0:3] | map({id: .["oracledb.sql_id"], ns: .["db.namespace"], s: .["oracledb.elapsed_time"]})' <<<"$batch")
  log "records in that collection: $TOPQ_N; rank of $HEAVY_ID by elapsed time: $TOPQ_RANK; first three: $q"
  # The rank is recorded, not asserted: the pack's old foreign-key query (one execution of 12 to 37 s per collection on CDB19) was often first in the trials of 2026-12-09; the rewritten query took 0.06 to 0.32 s in the lab and 1.07 s on its first execution (obenhub-runs/fkfix).
  [ "$TOPQ_RANK" -ge 1 ] || FAILS+=("the expensive statement $HEAVY_ID is not among the $TOPQ_N records of its collection (first three: $q)")
  extra_set top_query_first_three "$q"
  RCV_COST=$(receiver_cost) || RCV_COST=""
  log "receiver statements in V\$SQL (per execution): ${RCV_COST:-unreadable}"
}
revert() {
  local rc=0
  [ -n "$UNIT_TRIED" ] || return 0
  STOP_AT=$(date +%s)
  if retry stop_unit; then
    log "load unit stopped"
  else
    FAILS+=("systemctl stop $UNIT failed three times: killing the sessions of module $MODULE and dropping $OWNER instead (without that the loop ends by itself $HOLD_CAP s after its start, the unit stops at $RUNTIME_MAX s)")
    rc=1
    fallback_clear || FAILS+=("the fallback (kill the sessions, drop $OWNER) did not clear $PDB within $FALLBACK_S s")
  fi
  wait_until 120 "no lab session" no_lab_session || { FAILS+=("a lab session of $PDB remains 120 s after the stop"); rc=1; }
  retry drop_user || { FAILS+=("dropping $OWNER in $PDB failed three times"); rc=1; }
  PURGE_BEFORE=$(lab_statements)
  lab_rows_log "before the purge"
  retry purge_all || { FAILS+=("purging the lab cursors failed three times (last attempt, failed purges or the call: $PURGE_FAILED)"); rc=1; }
  PURGE_AFTER=$(lab_statements)
  log "lab rows of V\$SQLAREA: ${PURGE_BEFORE:-unreadable} before the purge, $PURGED purged, ${PURGE_AFTER:-unreadable} after"
  wait_until 60 "lab user, sessions and cursors gone" gone || { FAILS+=("$OWNER, a lab session or a lab row of V\$SQLAREA of $PDB remains 60 s after the drop"); rc=1; lab_rows_log "left after the drop"; }
  wait_until 300 "pair healthy" healthy_pair || { FAILS+=("pair not healthy after the stop"); rc=1; }
  LAG_AFTER=$(lag_pair)
  wait_until 120 "the 1 minute load average of $PRIMARY_HOST below 1" load_low || log "load average of $PRIMARY_HOST after the revert: ${LOAD1:-unreadable} (not waited for further)"
  LOAD_AFTER=$LOAD1
  return "$rc"
}

extra_checks() {
  local a=${LOAD_AT:-} b=${STOP_AT:-} mp hb hbs err
  [ -n "$a" ] && [ -n "$b" ] || return 0
  # the figure "after": the gauge falls back at the next 5 minute collection after the purge
  wait_until "$GAUGE_TIMEOUT" "oracledb.sql.multi_plan.count and max_plan_count of $PDB back at $M0 / $MP0" gauges_fallen || FAILS+=("the gauges of $PDB did not fall back to $M0 / $MP0 within ${GAUGE_TIMEOUT}s after the revert (multi_plan now '${M_AFTER:-none}')")
  mp=$(series_stats "oracledb.sql.multi_plan.count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}" "$a" "$(date +%s)" 300) || mp=null
  hb=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 15) || hb=null
  hbs=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$STANDBY_SID\"}" "$a" "$b" 15) || hbs=null
  err=$(collector_errors "$START_AT" "$b") || err=null
  EXTRA_JSON=$(jq -c --arg pdb "$PDB" --arg owner "$OWNER" --argjson s0 "$START_AT" --argjson a "$a" --argjson b "$b" --argjson topq_at "${TOPQ_AT:-null}" \
    --arg acs "$ACS_ROW" --arg heavy_id "$HEAVY_ID" --arg heavy_plan "$HEAVY_PLAN" --arg m0 "$M0" --arg mp0 "$MP0" --arg mat "$M_AT" --arg mpat "$MP_AT" --arg mpeak "$M_PEAK" --arg mppeak "$MP_PEAK" --arg mafter "$M_AFTER" \
    --arg o0 "$OTHERS_BEFORE" --arg o1 "$OTHERS_AFTER" --argjson mp "${mp:-null}" --arg topq_rec "$TOPQ_REC" --arg topq_rank "$TOPQ_RANK" --arg topq_n "$TOPQ_N" --arg topq_text "$TOPQ_TEXT" --arg rcv "$RCV_COST" \
    --arg pb "$PURGE_BEFORE" --arg pp "$PURGED" --arg pf "$PURGE_FAILED" --arg pa "$PURGE_AFTER" --arg load0 "$LOAD0" --arg load2 "$LOAD_AFTER" --arg l0 "$LAG_BEFORE" --arg l1 "$LAG_DURING" --arg l2 "$LAG_AFTER" \
    --argjson hb "${hb:-null}" --argjson hbs "${hbs:-null}" --argjson err "${err:-null}" '
    (. // {}) + {pdb: $pdb, owner: $owner, start_epoch: $s0, load_epoch: $a, stop_epoch: $b, load_s: ($b - $a),
      plan_statement_distinct_plans_children_bind_aware_sql_id_hashes: $acs, expensive_statement_sql_id: $heavy_id, expensive_statement_plan_hash: $heavy_plan,
      gauges: {multi_plan: {before: $m0, at_detection: $mat, peak: $mpeak, after: $mafter, series: $mp}, max_plan_count: {before: $mp0, at_detection: $mpat, peak: $mppeak}, other_containers_sum_and_max: {before: $o0, at_detection: $o1}},
      top_query: {record: $topq_rec, seconds_after_load_start: (if $topq_at == null then null else ($topq_at - $a) end), rank_by_elapsed_in_collection: $topq_rank, records_in_collection: $topq_n, obfuscated_text: $topq_text},
      receiver_statements_per_execution: $rcv,
      purge: {lab_rows_before: $pb, purged: $pp, failed: $pf, lab_rows_after: $pa},
      load_average_1m: {before: $load0, after_revert: $load2},
      heartbeat_primary: $hb, heartbeat_standby: $hbs, collector_log: $err,
      lag_transport_apply_s: {before: $l0, during: $l1, after_stop: $l2}}' <<<"${EXTRA_JSON:-null}")
  log "extra: $EXTRA_JSON"
}
run_scenario sql-plan-change
