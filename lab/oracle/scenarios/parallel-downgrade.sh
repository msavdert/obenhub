#!/usr/bin/env bash
# Scenario parallel-downgrade (ADR 0010 tier 2, group 9: parallel downgrades): in PDB19 of the CDB19 primary on ora-au-lab a schema-only user (NO AUTHENTICATION, never logged in as) owns a table of 1000 rows and a PARALLEL_ENABLE function NAP that sleeps. One bequeath sysdba sqlplus session (the blocker) runs, one statement after the other, `select /*+ parallel(t DOP) */ count(*) ... where NAP(0.01 + n * 0) = 0.01` with DOP = parallel_max_servers (80 in the lab, read, never changed): the 1000 rows are one granule, so one slave sleeps about 7 s (6.8 s in the manual trial, obenhub-runs/t2g9/m8-blocker.log) while all the servers are held (80 of 80 IN USE, m8-probe.log). Two more sessions (the probers) run `select /*+ parallel(t 8) */ count(*) ...` every PROBE_S seconds: while the blocker holds the servers they get none and run serial, which V$SYSSTAT counts as 'Parallel operations downgraded to serial'. Every call to the database is a PL/SQL block of CALL_S seconds (under the 60 s limit of OracleLongActiveCall); the blocker's constant argument would be evaluated once, hence the column term. The sessions run in one transient systemd unit (obenhub-par) with CPUQuota and RuntimeMaxSec so that the revert is systemctl stop. The PX servers are children of the instance, not of the unit: CPUQuota does not bound them, the statements sleep instead of computing (MemAvailable of the host fell by 361 MB, 8135 to 7774, and the servers' allocated PGA rose from 43 to 162 MB when one statement started 80 servers, obenhub-runs/t2g9/fixB1-mem.log) and the servers stay AVAILABLE (idle) after the revert until the instance ends them; the scenario records how many exist and that none is IN USE.
# Expectation, derived from packs/oracledb-dg/rules.yml: OracleParallelDowngradedToSerial (warning) fires for CDB19 when the increase over 5 minutes of oracledb.parallel_operations_downgraded_to_serial (V$SYSSTAT through V$CON_SYSSTAT, the receiver at 30 s, summed over the containers) is above 5 in every window for 10 minutes. The probers make about 30 statements a minute each; the share that finds the servers free between two blocker statements is small. Asserted from the series: the increase of PDB19 over 5 minutes at the alert is above 5 and the increase of the other containers is recorded (the root's counter also moves while PDB19 runs parallel statements, trial1.log). No redo allocation retries alert is expected: OracleRedoBufferAllocationRetries is not provoked (LOG_BUFFER needs a restart) and the scenario only records the counter before, at the alert and after.
# ALLOW: none expected (calls last CALL_S = 20 s, no transaction stays open, the load writes no redo to speak of). Any alert the load fires is reported as unexpected and decided after the run, not in advance.
# Pre-flight (all read-only, before anything is changed, with bounded waits): the pair healthy and SYNCHRONIZED; PDB19 READ WRITE; the unit and LAB_PAR_OWNER absent; no session with the lab module; no open transaction; parallel_degree_policy MANUAL and parallel_max_servers between PMAX_MIN and PMAX_MAX in PDB19 (the blocker asks for all of them); no PX server IN USE (waited for up to 2 minutes); MemAvailable of the primary's host at least MIN_MEM_MB; default tablespace with 2 MB free; the 1 minute load average of the host below 1 (waited for up to 5 minutes); the receiver reports the downgrade series for PDB19 (a Collector without the group 9 settings refuses the run); the effective obenhub.oracledb.parallel_serial_downgrade.limit is at most LIM_MAX.
# Revert: from the shared exit trap (also on Ctrl-C and when the inject failed half way), idempotent, three attempts per step: systemctl stop of the unit; if that fails it is reported (FAILS) and fallback_clear runs: for up to FALLBACK_S seconds the sessions of the scenario (module lab-par in PDB19) are killed and DROP USER CASCADE attempted until the user and the sessions are gone (a worker killed between its block and its exit starts a new session, and the drop makes the next call fail, whenever sqlerror ends the loop); then the sessions and the user are checked, no PX server IN USE, the pair healthy. Every failing step is a FAILS entry and the later steps still run. Limit: RuntimeMaxSec is a net on the VM side only; this path was not exercised, neither live nor with stubs.
# Worst case of the waits (pre-flight before any change; inject up to 180 s, detection DETECT_DEADLINE 1200 s, HOLD_AFTER_DETECT 30 s, after_detect up to 120 s): 1530 s after the start of the load, under HOLD_CAP 1700 and RUNTIME_MAX 1800.
# shellcheck disable=SC1091,SC2016,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-long.sh"

EXPECT=("OracleParallelDowngradedToSerial:$PRIMARY_SID")
ALLOW=()
DETECT_DEADLINE=1200
# the shared core stops waiting after DETECT_TIMEOUT (600 s by default) too: the alert needs its 10 minute hold after the first true evaluation (trial2, obenhub-runs/t2g9/fixB4-alerts-trial2.log: the ALERTS series of VictoriaMetrics shows pending from 10:33:30 and firing from 10:43:30, 16 s after the core had given up at 10:43:14)
DETECT_TIMEOUT=1200
HOLD_AFTER_DETECT=30

PDB=PDB19
UNIT=obenhub-par
OWNER=LAB_PAR_OWNER
TAB=LAB_PAR_T
FUNC=NAP
MODULE=lab-par
HOLD_CAP=1700
RUNTIME_MAX=1800
LIM_WARN=60
LIM_CRIT=180
CALL_S=20
PROBE_S=2
PROBERS=2
PROBE_DOP=8
CPU_QUOTA=100%
PMAX_MIN=16
PMAX_MAX=100
MIN_MEM_MB=3000
MIN_FREE_MB=2
LIM_MAX=20
FALLBACK_S=120
FALLBACK_SLEEP=3
STAT_SERIAL='Parallel operations downgraded to serial'
STAT_NOT='Parallel operations not downgraded'
STAT_RETRY='redo buffer allocation retries'

CON="" UNIT_TRIED="" START_AT="" LOAD_AT="" STOP_AT="" DEF_TS="" LAG_BEFORE="" LAG_DURING="" LAG_AFTER=""
PMAX="" PX_BEFORE="" PX_ALERT="" PX_AFTER="" PX_INUSE_ALERT="" LOAD1="" PAR_LIM="" MEM_MB=""
ST0="" ST1="" ST2="" RET0="" RET1="" RET2="" INC_PDB="" INC_OTHERS="" PEAK=none QUIET_INC=""

# the sessions, run as oracle inside the unit (env: ORACLE_*, PDB OWNER TAB FUNC MODULE CAP, PMAX CALL_S PROBE_S PROBERS PROBE_DOP): one blocker loop and PROBERS prober loops; each iteration is one sqlplus session that makes one PL/SQL call of CALL_S seconds; a failed session (the user dropped, so the statement fails and whenever sqlerror ends the loop) ends its loop
read -r -d '' HOLDER <<'HOLDER_EOF'
Q="$OWNER.$TAB t"
loop() {
  local role=$1 n=$2 end=$(( $(date +%s) + CAP )) i=0 body
  if [ "$role" = blocker ]; then
    body="EXECUTE IMMEDIATE 'select /*+ parallel(t $PMAX) */ count(*) from $Q where $OWNER.$FUNC(0.01 + t.n * 0) = 0.01' INTO x;"
  else
    body="EXECUTE IMMEDIATE 'select /*+ parallel(t $PROBE_DOP) */ count(*) from $Q' INTO x; dbms_session.sleep($PROBE_S);"
  fi
  while [ "$(date +%s)" -lt "$end" ]; do
    sqlplus -s -L '/ as sysdba' <<SQL >/dev/null 2>&1 || { echo "$role $n stopped: sqlplus failed after $i calls epoch=$(date +%s)"; break; }
whenever sqlerror exit failure
alter session set container=$PDB;
exec dbms_application_info.set_module('$MODULE', '$role')
DECLARE x NUMBER; t_end TIMESTAMP := SYSTIMESTAMP + NUMTODSINTERVAL($CALL_S, 'SECOND');
BEGIN
  WHILE SYSTIMESTAMP < t_end LOOP $body END LOOP;
END;
/
exit
SQL
    i=$((i + 1))
  done
  echo "$role $n ended after $i calls epoch=$(date +%s)"
}
loop blocker 1 &
echo "blocker started epoch=$(date +%s)"
for k in $(seq 1 $PROBERS); do loop prober "$k" & echo "prober $k started epoch=$(date +%s)"; done
wait
HOLDER_EOF

start_load() {
  start_holder "$UNIT" "$HOLDER" --property=RuntimeMaxSec="$RUNTIME_MAX" --property=CPUQuota="$CPU_QUOTA" \
    --setenv=FUNC="$FUNC" --setenv=PMAX="$PMAX" --setenv=CALL_S="$CALL_S" --setenv=PROBE_S="$PROBE_S" --setenv=PROBERS="$PROBERS" --setenv=PROBE_DOP="$PROBE_DOP"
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
# fallback_clear: used when systemctl stop failed: kill the lab sessions and try DROP USER CASCADE in a loop until the user and the sessions are gone or FALLBACK_S seconds have passed (a session killed between its block and its exit starts a new one; after the drop its statement fails and ends its loop)
fallback_clear() {
  local end=$((SECONDS + FALLBACK_S))
  while [ "$SECONDS" -lt "$end" ]; do
    kill_lab_sessions >/dev/null 2>&1
    drop_user >/dev/null 2>&1
    gone && return 0
    sleep "$FALLBACK_SLEEP"
  done
  gone
}
no_lab_session() { [ "$(module_sessions)" = 0 ]; }
gone() { [ "$(owner_count)" = 0 ] && [ "$(module_sessions)" = 0 ]; }
# con_stat NAME: V$CON_SYSSTAT of PDB19 (the container the receiver labels oracle.db.pdb=PDB19)
con_stat() { ora_sql "$PRIMARY_SID" <<<"SELECT NVL(MAX(value), -1) FROM v\$con_sysstat WHERE con_id = $CON AND name = '$1';" | tr -d '[:space:]'; }
# stats_line: "<serial>|<not downgraded>" of PDB19
stats_line() { local a b; a=$(con_stat "$STAT_SERIAL") && b=$(con_stat "$STAT_NOT") && [[ $a =~ ^[0-9]+$ && $b =~ ^[0-9]+$ ]] && echo "$a|$b"; }
# retries: redo buffer allocation retries of the instance (V$SYSSTAT)
retries() { ora_sql "$PRIMARY_SID" <<<"SELECT value FROM v\$sysstat WHERE name = '$STAT_RETRY';" | tr -d '[:space:]'; }
# px_state: "<servers IN USE>|<servers>" of the instance (V$PX_PROCESS)
px_state() { ora_sql "$PRIMARY_SID" <<<"SELECT SUM(CASE WHEN status = 'IN USE' THEN 1 ELSE 0 END) || '|' || COUNT(*) FROM v\$px_process;" | tr -d '[:space:]'; }
px_idle() { PX_AFTER=$(px_state); [[ $PX_AFTER == 0\|* ]]; }
pdb_param() { in_pdb <<<"SELECT value FROM v\$parameter WHERE name = '$1';" | tr -d '[:space:]'; }
# num_ge, num_le A B: float comparison of plain numbers (false when either is not a number)
num_ge() { awk -v a="$1" -v b="$2" 'BEGIN{exit !(a != "" && b != "" && a + 0 >= b + 0)}' 2>/dev/null; }
num_le() { awk -v a="$1" -v b="$2" 'BEGIN{exit !(a != "" && b != "" && a + 0 <= b + 0)}' 2>/dev/null; }
# load_low: the 1 minute load average of the primary's host is below 1 (LOAD1 keeps the last reading)
load_low() { LOAD1=$(rn "$PRIMARY_HOST" cat /proc/loadavg | awk '{print $1}'); awk -v l="${LOAD1:-9}" 'BEGIN{exit !(l < 1)}'; }
# receiver series of PDB19: the increase over 5 minutes of the downgrades to serial, and the same for the other containers (summed, 0 when none)
inc_pdb() { vm_query "sum(increase(oracledb.parallel_operations_downgraded_to_serial{service.instance.id=\"$PRIMARY_SID\",oracle.db.pdb=\"$PDB\"}[5m]))"; }
inc_others() { vm_query "sum(increase(oracledb.parallel_operations_downgraded_to_serial{service.instance.id=\"$PRIMARY_SID\",oracle.db.pdb!=\"$PDB\"}[5m])) or vector(0)"; }
# quiet_series: no downgrade to serial of the instance in the last 10 minutes (the series must exist: a Collector restart of under 10 minutes ago is also refused, the series counts from 0)
quiet_series() { QUIET_INC=$(vm_query "sum(increase(oracledb.parallel_operations_downgraded_to_serial{service.instance.id=\"$PRIMARY_SID\"}[10m])) + (count(last_over_time(oracledb.parallel_operations_downgraded_to_serial{service.instance.id=\"$PRIMARY_SID\"}[2m])) < bool 3)"); [ "$QUIET_INC" = 0 ]; }
serial_rising() { local now; now=$(stats_line) || return 1; [ $(( ${now%%|*} - ${ST0%%|*} )) -ge 6 ]; }
inc_seen() { INC_PDB=$(inc_pdb); num_ge "$INC_PDB" 6; }

eval "$(declare -f lab_precondition | sed '1s/^lab_precondition/base_pre/')"
lab_precondition() {
  local v
  base_pre || return 1
  long_preflight || return 1
  sync_ok || { PRE_ERR="the pair is not SYNCHRONIZED (protection level and fast-start failover status)"; return 1; }
  v=$(pdb_param parallel_degree_policy)
  [ "$v" = MANUAL ] || { PRE_ERR="parallel_degree_policy of $PDB is '$v', not MANUAL: with AUTO, statements are queued instead of downgraded"; return 1; }
  PMAX=$(pdb_param parallel_max_servers)
  { [[ $PMAX =~ ^[0-9]+$ ]] && [ "$PMAX" -ge "$PMAX_MIN" ] && [ "$PMAX" -le "$PMAX_MAX" ]; } || { PRE_ERR="parallel_max_servers of $PDB is '$PMAX', the scenario needs $PMAX_MIN to $PMAX_MAX (the blocker asks for all of them)"; return 1; }
  DEF_TS=$(in_pdb <<<"SELECT property_value FROM database_properties WHERE property_name = 'DEFAULT_PERMANENT_TABLESPACE';" | tr -d '[:space:]')
  [[ $DEF_TS =~ ^[A-Z][A-Z0-9_]*$ ]] || { PRE_ERR="cannot read the default permanent tablespace of $PDB: '$DEF_TS'"; return 1; }
  v=$(in_pdb <<<"SELECT NVL(ROUND(SUM(bytes) / 1048576), 0) FROM dba_free_space WHERE tablespace_name = '$DEF_TS';" | tr -d '[:space:]')
  { [[ $v =~ ^[0-9]+$ ]] && [ "$v" -ge "$MIN_FREE_MB" ]; } || { PRE_ERR="less than $MIN_FREE_MB MB free (or unreadable) in $DEF_TS of $PDB: '$v'"; return 1; }
  MEM_MB=$(rn "$PRIMARY_HOST" awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo)
  { [[ $MEM_MB =~ ^[0-9]+$ ]] && [ "$MEM_MB" -ge "$MIN_MEM_MB" ]; } || { PRE_ERR="MemAvailable of $PRIMARY_HOST is '$MEM_MB' MB, not at least $MIN_MEM_MB (the blocker starts up to $PMAX PX servers)"; return 1; }
  wait_until 120 "no PX server IN USE" px_idle || { PRE_ERR="PX servers are IN USE ($PX_AFTER, in use|total): another parallel statement runs (not ours, not touched)"; return 1; }
  PX_BEFORE=$PX_AFTER
  # the scenario before it in the suite can leave the 1 minute average above 1 for a while: wait up to 5 minutes before refusing
  wait_until 300 "the 1 minute load average of $PRIMARY_HOST below 1" load_low || { PRE_ERR="the 1 minute load average of $PRIMARY_HOST is '${LOAD1:-unreadable}', not below 1 after 5 minutes: something else is running"; return 1; }
  [ "$(vm_query "count(last_over_time(oracledb.parallel_operations_downgraded_to_serial{service.instance.id=\"$PRIMARY_SID\",oracle.db.pdb=\"$PDB\"}[2m]))")" = 1 ] 2>/dev/null \
    || { PRE_ERR="the receiver reports no oracledb.parallel_operations_downgraded_to_serial for $PDB of $PRIMARY_SID (the group 9 settings of otelcol-obs.yaml deployed? mise run lab:oracle:collector)"; return 1; }
  # the effective alert limit (the lab's vmalert may record an override): the load gives dozens of downgrades per 5 minutes, so refuse a limit above LIM_MAX
  v=$(vm_query "max(last_over_time(obenhub.oracledb.parallel_serial_downgrade.limit[5m]))")
  if [ -n "$v" ]; then
    [[ $v =~ ^[0-9]+(\.[0-9]+)?$ ]] || { PRE_ERR="obenhub.oracledb.parallel_serial_downgrade.limit in the lab's vmalert is '$v', not a plain number"; return 1; }
    num_le "$v" "$LIM_MAX" || { PRE_ERR="obenhub.oracledb.parallel_serial_downgrade.limit is '$v' in the lab's vmalert, above $LIM_MAX: OracleParallelDowngradedToSerial would not fire with margin"; return 1; }
  fi
  PAR_LIM=${v:-default-5}
  # the series is a counter the receiver sums over the containers and the root moves with it: an earlier run, a manual test or a Collector restart (a series that appears counts from 0) keeps the 5 minute increase above the limit for up to 5 minutes, which would shorten the hold. Wait for it to fall (up to 11 minutes) before refusing.
  wait_until 660 "the 5 minute increase of downgrades to serial of $PRIMARY_SID at 0 for 10 minutes" quiet_series || { PRE_ERR="the receiver's downgrades to serial of $PRIMARY_SID rose by '$QUIET_INC' in the last 10 minutes and did not settle in 11 minutes: another parallel statement runs or an earlier run left it (not ours, not touched)"; return 1; }
  ST0=$(stats_line) || { PRE_ERR="cannot read $STAT_SERIAL from V\$CON_SYSSTAT for $PDB"; return 1; }
  RET0=$(retries)
  LAG_BEFORE=$(lag_pair)
  log "$PDB parallel_max_servers $PMAX, policy MANUAL, default tablespace $DEF_TS; PX servers in use|total before $PX_BEFORE; MemAvailable $MEM_MB MB; load $LOAD1; downgrade limit $PAR_LIM; $PDB serial|not downgraded before $ST0; redo buffer allocation retries (instance) $RET0; lag before (transport apply) $LAG_BEFORE"
}

inject() {
  UNIT_TRIED=1
  START_AT=$(date +%s)
  in_pdb >/dev/null <<SQL || { FAILS+=("creating $OWNER, its table or its function failed"); return 1; }
CREATE USER $OWNER NO AUTHENTICATION;
ALTER USER $OWNER QUOTA 10M ON $DEF_TS;
CREATE TABLE $OWNER.$TAB TABLESPACE $DEF_TS AS SELECT level n FROM dual CONNECT BY level <= 1000;
CREATE FUNCTION $OWNER.$FUNC(s NUMBER) RETURN NUMBER PARALLEL_ENABLE AS BEGIN dbms_session.sleep(s); RETURN s; END;
/
SQL
  log "created $OWNER with $TAB (1000 rows) and $FUNC in $PDB"
  start_load || { FAILS+=("systemd-run of the load unit failed"); return 1; }
  LOAD_AT=$(date +%s)
  wait_until 180 "at least 6 downgrades to serial in $PDB" serial_rising || { FAILS+=("fewer than 6 downgrades to serial in $PDB within 180 s of the start (before $ST0, now $(stats_line))"); return 1; }
  log "$PDB serial|not downgraded now: $(stats_line)"
}
after_detect() {
  local rc=0 base=${LOAD_AT:-$START_AT} v
  ST1=$(stats_line) || ST1=""
  RET1=$(retries)
  PX_ALERT=$(px_state)
  PX_INUSE_ALERT=${PX_ALERT%%|*}
  wait_until 120 "the receiver's increase of downgrades to serial in $PDB above 5" inc_seen || { FAILS+=("the receiver's 5 minute increase of downgrades to serial for $PDB was '$INC_PDB' at the alert, not above 5"); rc=1; }
  # recorded, not asserted: V$CON_SYSSTAT of the root also counts downgrades while a PDB19 statement runs in parallel (trial1: root 3 to 7278 against PDB19 5 to 548; m12: two blocker statements of PDB19 moved the root by 4 and PDB19 not at all), so the instance total the rule sums is larger than PDB19's
  INC_OTHERS=$(inc_others)
  PEAK=$(series_peak "oracledb.parallel_operations_downgraded_to_serial{service.instance.id=\"$PRIMARY_SID\",oracle.db.pdb=\"$PDB\"}" "$base" "$(date +%s)") || PEAK=none
  log "at the alert: $PDB serial|not downgraded $ST1; PX servers in use|total $PX_ALERT; receiver increase over 5 m for $PDB '${INC_PDB:-none}', other containers '${INC_OTHERS:-none}'; redo buffer allocation retries $RET1 (before $RET0)"
  LAG_DURING=$(lag_pair)
  return "$rc"
}
revert() {
  local rc=0
  [ -n "$UNIT_TRIED" ] || return 0
  STOP_AT=$(date +%s)
  ST2=$(stats_line) || ST2=""
  if retry stop_unit; then
    log "load unit stopped"
  else
    FAILS+=("systemctl stop $UNIT failed three times: killing the sessions of module $MODULE and dropping $OWNER instead (without that the sessions end by themselves $HOLD_CAP s after their start, the unit stops at $RUNTIME_MAX s)")
    rc=1
    fallback_clear || FAILS+=("the fallback (kill the sessions, drop $OWNER) did not clear $PDB within $FALLBACK_S s")
  fi
  wait_until 120 "no lab session" no_lab_session || { FAILS+=("a lab session of $PDB remains 120 s after the stop"); rc=1; }
  retry drop_user || { FAILS+=("dropping $OWNER in $PDB failed three times"); rc=1; }
  wait_until 60 "lab user and sessions gone" gone || { FAILS+=("$OWNER or a lab session of $PDB remains 60 s after the drop"); rc=1; }
  wait_until 120 "no PX server IN USE" px_idle || { FAILS+=("PX servers are still IN USE 120 s after the stop (in use|total $PX_AFTER)"); rc=1; }
  RET2=$(retries)
  wait_until 300 "pair healthy" healthy_pair || { FAILS+=("pair not healthy after the stop"); rc=1; }
  LAG_AFTER=$(lag_pair)
  return "$rc"
}

extra_checks() {
  local a=${LOAD_AT:-} b=${STOP_AT:-} sr hb hbs err
  [ -n "$a" ] && [ -n "$b" ] || return 0
  sr=$(series_stats "oracledb.parallel_operations_downgraded_to_serial{service.instance.id=\"$PRIMARY_SID\",oracle.db.pdb=\"$PDB\"}" "$a" "$b" 30) || sr=null
  hb=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 15) || hb=null
  hbs=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$STANDBY_SID\"}" "$a" "$b" 15) || hbs=null
  err=$(collector_errors "$START_AT" "$b") || err=null
  EXTRA_JSON=$(jq -n -c --argjson s0 "$START_AT" --argjson a "$a" --argjson b "$b" --argjson sr "${sr:-null}" --arg peak "$PEAK" \
    --argjson hb "${hb:-null}" --argjson hbs "${hbs:-null}" --argjson err "${err:-null}" --arg pdb "$PDB" --arg owner "$OWNER" --arg pmax "$PMAX" --arg lim "$PAR_LIM" \
    --arg st0 "$ST0" --arg st1 "$ST1" --arg st2 "$ST2" --arg r0 "$RET0" --arg r1 "$RET1" --arg r2 "$RET2" --arg px0 "$PX_BEFORE" --arg px1 "$PX_ALERT" --arg px2 "$PX_AFTER" \
    --arg ip "$INC_PDB" --arg io "$INC_OTHERS" --arg load1 "$LOAD1" --arg mem "$MEM_MB" --arg l0 "$LAG_BEFORE" --arg l1 "$LAG_DURING" --arg l2 "$LAG_AFTER" \
    '{pdb: $pdb, owner: $owner, parallel_max_servers: $pmax, start_epoch: $s0, load_epoch: $a, stop_epoch: $b, load_s: ($b - $a), load_average_1m_before: $load1, mem_available_mb_before: $mem, downgrade_limit: $lim,
      v_con_sysstat_serial_and_not_downgraded: {before: $st0, at_alert: $st1, at_revert: $st2},
      redo_buffer_allocation_retries_instance: {before: $r0, at_alert: $r1, after_revert: $r2},
      px_servers_in_use_and_total: {before: $px0, at_alert: $px1, after_revert: $px2},
      oracledb_receiver: {increase_5m_pdb_at_alert: $ip, increase_5m_other_containers_at_alert: $io, counter_max_over_run: $peak, series: $sr},
      heartbeat_primary: $hb, heartbeat_standby: $hbs, collector_log: $err,
      lag_transport_apply_s: {before: $l0, during: $l1, after_stop: $l2}}')
  log "extra: $EXTRA_JSON"
}
run_scenario parallel-downgrade
