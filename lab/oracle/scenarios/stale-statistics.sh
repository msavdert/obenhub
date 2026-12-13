#!/usr/bin/env bash
# Scenario stale-statistics (ADR 0010 tier 3, group 3): in PDB19 of the CDB19 primary on ora-au-lab a schema-only user (CREATE USER ... NO AUTHENTICATION, quota on USERS, never logged in as; SYS creates its objects through ALTER SESSION SET CURRENT_SCHEMA) owns three tables: ORD (5000 rows, statistics gathered, then 600 rows updated = 12 percent, above STALE_PERCENT 10), LCK (5000 rows, statistics gathered and locked with DBMS_STATS.LOCK_TABLE_STATS, then 2500 rows updated) and NOSTAT (100 rows, never gathered). Expected from the receiver (queries-slow.yaml, one read every 5 minutes): oracledb.table.stats_stale.count 2 (ORD and LCK), oracledb.table.stats_missing.count 1 (NOSTAT), oracledb.table.stats_locked_stale.count 1 (LCK), all for PDB19 and this owner. No parameter and no preference is changed (STALE_PERCENT is read, not set); nothing on the standby, CDB19B or CDB26: the standby is MOUNTED and cannot read the CDB_ views and the slow receiver reads the primary only, so each series and the alert exist once (checked: the standby has no series, the pending rule exists once).
# Expectation, derived from packs/oracledb-dg/rules.yml and queries-slow.yaml: OracleStaleStatistics (info) holds 26 hours, which no suite can wait for and no opt-in mode of this scenario waits for (the long hold is proven by the vmalert-tool unit tests in packs/oracledb-dg/tests). So the scenario expects no delivered alert (EXPECT is empty, ALLOW is empty: any alert is reported as unexpected) and takes the series as its detection: inject() waits up to DETECT_WAIT seconds until all three series have the expected values, and sets the detection time to the first moment they were read back (the run's seconds_to_detect is the time to the series, not to a notification: extra.detect_kind says "series"). after_detect then asserts the peaks (2, 1, 1), that OracleStaleStatistics is PENDING for the owner exactly once (vmalert's own ALERTS series), that the standby has no series of the group and that no other owner has one since the start. The suite grows by about 15 to 20 minutes (one 5 minute collection to see the series, one more to lose it after the drop: the last_over_time window of the rule is 10 minutes and the pending state ends with it).
# The automatic statistics job: DBA_AUTOTASK_CLIENT lists it ENABLED in PDB19 and it runs in the maintenance windows (about every 4 hours inside the 20 hour weekend windows, PST8PDT, p4.log of obenhub-runs/t3g3), so a job that starts during the run gathers ORD and NOSTAT and the signal is gone (LCK is locked, and the job skips it: inferred, see queries-slow.yaml). This scenario neither closes a window nor disables the client (the resource-manager-throttling scenario closes a window; that stops the automatic tasks until the next window and is not needed here): it refuses to start while a job of the client (ORA$AT_OS_OPT) is running, waiting up to 600 seconds for it to end, and it records the statistics operations on the owner's tables (DBA_OPTSTAT_OPERATIONS) right after the injection and again at detection: an operation that is not ours fails the run with that explanation instead of a bare "series missing". The window state and the time of the last job are in the extra JSON. A run lasts 15 to 20 minutes and a job starts about every 4 hours inside a window (job history in p2.log and p3.log, a few windows read), so a start inside a run is possible in roughly 15/240 to 20/240, 6 to 8 percent, of the runs that fall in a window and in none outside it: an estimate from that arithmetic, not measured.
# Pre-flight lockout of the series (before any change): the run is refused when the user exists in PDB19 (a database read, authoritative), when a series of the three metrics of this instance has a sample in the last 10 minutes (last_over_time over 10m: the user is dropped by the revert and the CDB_ query joins CDB_USERS, so a series is gone one window after the drop), when OracleStaleStatistics is pending or firing, when the timer or service unit of the net is loaded (a failed transient unit stays loaded until reset-failed), or when an automatic statistics job is still running after 600 seconds.
# Guard: the shared pre-flight (pair healthy, receivers flowing), PDB19 READ WRITE, the lab user absent, the pair SYNCHRONIZED.
# Revert: from the shared exit trap (also on Ctrl-C and when the inject failed half way), idempotent, three attempts per step, a failing step is a FAILS entry and the next step still runs: kill the sessions of the lab user (there should be none), DROP USER CASCADE (only if it exists; the tables, their statistics and the lock go with it), wait until the user and its sessions are gone, stop the net timer (only when the drop and the wait succeeded: otherwise it stays armed and the run says so), pair healthy, then wait (at most RESOLVE_TIMEOUT) until the pending state of the rule for the owner has ended, which is what the next scenario's pre-flight needs. Net on the VM side: a transient timer obenhub-stale-net on ora-au-lab runs NET_AFTER seconds after the start (as the oracle user, OS authentication) the same drop, but with a single pass over the sessions and no waiting for them, and exits non-zero when the drop fails. If neither the revert nor the net can reach the database the user has to be dropped by hand; this path was not exercised.
# shellcheck disable=SC1091,SC2016,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# series_peak SELECTOR START END: highest value of the series in the window, or "none" (the same line as lib-long.sh, which this scenario does not source)
series_peak() { series_max "$1" "$2" "$3" | jq -r 'if . == null then "none" else .max end'; }

PDB=PDB19
OWNER=LAB_STALE_OWNER
NET=obenhub-stale-net
ROWS=5000
ALERT=OracleStaleStatistics
EXPECT=()
ALLOW=()
HOLD_AFTER_DETECT=0
# the series is read every 5 minutes: the first sample is at most 5 minutes after the injection, plus the batching of the Collector
DETECT_WAIT=1200
NET_AFTER=3000
# the pending state ends with the series: the last sample is up to 5 minutes before the drop and last_over_time reads 10 minutes
RESOLVE_TIMEOUT=1500
JOB_WAIT=600

START_AT="" STOP_AT="" NET_TRIED="" USER_TRIED="" LAG_BEFORE="" LAG_DURING="" LAG_AFTER=""
ST0="" ST1="" ST2="" OPS0="" OPS1="" WINDOW_STATE="" LAST_JOB="" DETECT_AT=""
STALE_PEAK=none MISS_PEAK=none LOCKED_PEAK=none OTHERS=none STANDBY_SERIES=none PENDING_N=none GONE_AFTER=""

# the net, run as oracle by the timer unit (env: ORACLE_*, PDB, OWNER): drop the user if it still exists; exits non-zero when the drop fails
read -r -d '' NET_SCRIPT <<'NET_EOF'
export PATH="$ORACLE_HOME/bin:$PATH"
sqlplus -s -L '/ as sysdba' <<SQL
whenever sqlerror exit failure
alter session set container=$PDB;
BEGIN
  FOR x IN (SELECT sid, serial# FROM v\$session WHERE schemaname = '$OWNER') LOOP
    BEGIN EXECUTE IMMEDIATE 'ALTER SYSTEM KILL SESSION ''' || x.sid || ',' || x.serial# || ''' IMMEDIATE'; EXCEPTION WHEN OTHERS THEN NULL; END;
  END LOOP;
  FOR u IN (SELECT 1 FROM dba_users WHERE username = '$OWNER') LOOP EXECUTE IMMEDIATE 'DROP USER $OWNER CASCADE'; END LOOP;
END;
/
SQL
NET_EOF
oracle_home() { rn "$PRIMARY_HOST" awk -F: -v s="$PRIMARY_SID" '$1==s {print $2}' /etc/oratab; }

oneline() { tr '\n' ';' | sed 's/;$//'; }
owner_count() { in_pdb <<<"SELECT COUNT(*) FROM dba_users WHERE username = '$OWNER';" | tr -d '[:space:]'; }
session_count() { in_pdb <<<"SELECT COUNT(*) FROM v\$session WHERE schemaname = '$OWNER';" | tr -d '[:space:]'; }
# states, "<table> stale=<YES|NO|NULL> locked=<type|NULL> analyzed=<yes|no>" one per line, the table rows of the lab user
stat_rows() {
  in_pdb <<SQL | tr -d '\r' | sed 's/^ *//; s/ *$//' | grep -E '^(ORD|LCK|NOSTAT) '
SELECT table_name || ' stale=' || NVL(stale_stats, 'NULL') || ' locked=' || NVL(stattype_locked, 'NULL') || ' analyzed=' || CASE WHEN last_analyzed IS NULL THEN 'no' ELSE 'yes' END FROM dba_tab_statistics WHERE owner = '$OWNER' AND object_type = 'TABLE' ORDER BY table_name;
SQL
}
# gather operations of the statistics package on the owner's tables, ours included (the count is compared, not the content)
ops_count() { in_pdb <<<"SELECT COUNT(*) FROM dba_optstat_operations WHERE target LIKE '%\"$OWNER\"%' OR target = '$OWNER';" | tr -d '[:space:]'; }
# an automatic statistics job (ORA\$AT_OS_OPT_*) running in PDB19 right now
job_running() { [ "$(in_pdb <<<"SELECT COUNT(*) FROM dba_scheduler_running_jobs WHERE job_name LIKE 'ORA\$AT_OS_OPT%';" | tr -d '[:space:]')" = 0 ]; }
# "<open window or none>; last job <start>" read in PDB19, for the extra JSON
window_info() {
  in_pdb <<<"SELECT 'open window: ' || NVL(MAX(window_name), 'none') FROM dba_scheduler_windows WHERE active = 'TRUE';
SELECT 'last auto stats job: ' || TO_CHAR(MAX(job_start_time) AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS') || 'Z' FROM dba_autotask_job_history WHERE client_name = 'auto optimizer stats collection';" \
    | tr -d '\r' | sed 's/^ *//; s/ *$//' | grep -E '^(open window|last auto stats job):' | paste -sd ';' -
}
# load state of the timer and of the service, "<timer> <service>" ("not-found not-found" when neither is loaded); a transient unit that fired and failed stays loaded until reset-failed
net_state() { rn "$PRIMARY_HOST" systemctl show -p LoadState --value "$NET.timer" "$NET.service" | tr -s '\n' ' ' | sed 's/ *$//'; }
net_stop() {
  rn "$PRIMARY_HOST" systemctl stop "$NET.timer" "$NET.service" >/dev/null 2>&1
  rn "$PRIMARY_HOST" systemctl reset-failed "$NET.timer" "$NET.service" >/dev/null 2>&1
  [ "$(net_state)" = "not-found not-found" ]
}
gone() { [ "$(owner_count)" = 0 ] && [ "$(session_count)" = 0 ]; }

# drop_all: kill the sessions of the user (none expected), then drop it; one block, an error of one step does not stop the next
drop_all() {
  local out
  out=$(in_pdb <<SQL
DECLARE
  n NUMBER;
BEGIN
  SELECT COUNT(*) INTO n FROM dba_users WHERE username = '$OWNER';
  IF n = 0 THEN RETURN; END IF;
  FOR k IN 1 .. 15 LOOP
    FOR x IN (SELECT sid, serial# FROM v\$session WHERE schemaname = '$OWNER') LOOP
      BEGIN EXECUTE IMMEDIATE 'ALTER SYSTEM KILL SESSION ''' || x.sid || ',' || x.serial# || ''' IMMEDIATE'; EXCEPTION WHEN OTHERS THEN NULL; END;
    END LOOP;
    SELECT COUNT(*) INTO n FROM v\$session WHERE schemaname = '$OWNER';
    EXIT WHEN n = 0;
    DBMS_SESSION.SLEEP(1);
  END LOOP;
  EXECUTE IMMEDIATE 'DROP USER $OWNER CASCADE';
END;
/
SQL
  ) || { log "drop_all: $(grep -m1 -E 'ORA-|SP2-' <<<"$out")"; return 1; }
  ! grep -q -E 'ORA-|SP2-' <<<"$out" || { log "drop_all: $(grep -m1 -E 'ORA-|SP2-' <<<"$out")"; return 1; }
}

eval "$(declare -f lab_precondition | sed '1s/^lab_precondition/base_pre/')"
lab_precondition() {
  local s
  base_pre || return 1
  s=$(ora_sql "$PRIMARY_SID" <<<"SELECT open_mode FROM v\$containers WHERE name = '$PDB';" | tr -d '\r') || { PRE_ERR="cannot read $PDB of $PRIMARY_SID"; return 1; }
  [ "$s" = 'READ WRITE' ] || { PRE_ERR="$PDB on $PRIMARY_SID is '$s', not READ WRITE"; return 1; }
  s=$(owner_count) || { PRE_ERR="cannot read DBA_USERS of $PDB"; return 1; }
  [ "$s" = 0 ] || { PRE_ERR="the user $OWNER already exists in $PDB: not ours, not touched"; return 1; }
  s=$(net_state)
  [ "$s" = "not-found not-found" ] || { PRE_ERR="the unit $NET.timer or $NET.service already exists on $PRIMARY_HOST (load states '$s'; stop it and reset-failed first)"; return 1; }
  sync_ok || { PRE_ERR="the pair is not SYNCHRONIZED (protection level and fast-start failover status)"; return 1; }
  [ "$(vm_query "count(last_over_time(oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}[2m]))")" -ge 1 ] 2>/dev/null \
    || { PRE_ERR="the receiver reports no heartbeat for $PRIMARY_SID"; return 1; }
  [ "$(vm_query "(count(last_over_time({__name__=~\"oracledb.table.stats_(stale|missing|locked_stale).count\",service.instance.id=\"$PRIMARY_SID\"}[10m])) or vector(0))")" = 0 ] 2>/dev/null \
    || { PRE_ERR="a series oracledb.table.stats_*.count of $PRIMARY_SID has a sample in the last 10 minutes (a previous run, or a table of someone else with stale or missing statistics: not ours)"; return 1; }
  [ "$(vm_query "(count(ALERTS{alertname=\"$ALERT\",alertstate=~\"pending|firing\"}) or vector(0))")" = 0 ] 2>/dev/null \
    || { PRE_ERR="the alert $ALERT is already pending or firing"; return 1; }
  # a running automatic statistics job (an open maintenance window) ends within minutes: wait for it before refusing, never touch it
  wait_until "$JOB_WAIT" "no automatic statistics job running in $PDB" job_running || { PRE_ERR="an automatic statistics job (ORA\$AT_OS_OPT) is still running in $PDB after $JOB_WAIT s: it would gather the lab tables, not ours, not touched"; return 1; }
  WINDOW_STATE=$(window_info) || WINDOW_STATE=""
  LAG_BEFORE=$(lag_pair)
  log "$PDB open READ WRITE, no $OWNER, no series of the group in 10 minutes, no automatic statistics job running ($WINDOW_STATE); lag before (transport apply) $LAG_BEFORE"
}

inject() {
  local out t0 now a b c
  NET_TRIED=1
  START_AT=$(date +%s)
  # the net first: it covers a half-made state
  rn "$PRIMARY_HOST" systemd-run --unit="$NET" --collect --quiet --on-active="$NET_AFTER" --uid=oracle \
    --setenv=ORACLE_SID="$PRIMARY_SID" --setenv=ORACLE_HOME="$(oracle_home)" --setenv=PATH="/usr/bin:/bin" --setenv=PDB="$PDB" --setenv=OWNER="$OWNER" \
    bash -c "$NET_SCRIPT" || { FAILS+=("systemd-run of the net timer $NET failed"); return 1; }
  USER_TRIED=1
  # without the quota the INSERT fails with ORA-01950 (measured for the group 2 scenario); the tables are filled before the gather
  in_pdb >/dev/null <<SQL || { FAILS+=("creating $OWNER or its tables failed"); return 1; }
CREATE USER $OWNER NO AUTHENTICATION QUOTA 20M ON USERS;
ALTER SESSION SET CURRENT_SCHEMA = $OWNER;
CREATE TABLE ord (id NUMBER NOT NULL, v VARCHAR2(40));
INSERT INTO ord SELECT LEVEL, 'v' || LEVEL FROM dual CONNECT BY LEVEL <= $ROWS;
CREATE TABLE lck (id NUMBER NOT NULL, v VARCHAR2(40));
INSERT INTO lck SELECT LEVEL, 'v' || LEVEL FROM dual CONNECT BY LEVEL <= $ROWS;
CREATE TABLE nostat (id NUMBER);
INSERT INTO nostat SELECT LEVEL FROM dual CONNECT BY LEVEL <= 100;
COMMIT;
ALTER SESSION SET CURRENT_SCHEMA = SYS;
BEGIN
  DBMS_STATS.GATHER_TABLE_STATS('$OWNER', 'ORD');
  DBMS_STATS.GATHER_TABLE_STATS('$OWNER', 'LCK');
  DBMS_STATS.LOCK_TABLE_STATS('$OWNER', 'LCK');
END;
/
SQL
  ST0=$(stat_rows | oneline)
  log "created $OWNER with ORD and LCK ($ROWS rows, gathered, LCK locked) and NOSTAT (100 rows, never gathered): ${ST0:-no rows read}"
  # the changes: 600 of 5000 rows of ORD (12 percent, STALE_PERCENT is 10: more than 10 percent makes it stale, measured 501 of 5000 YES and 500 NO), 2500 of LCK
  out=$(in_pdb <<SQL
UPDATE $OWNER.ord SET v = 'x' WHERE id <= 600;
UPDATE $OWNER.lck SET v = 'y' WHERE id <= 2500;
COMMIT;
SQL
  ) || { FAILS+=("updating the rows of $OWNER failed"); return 1; }
  ! grep -q -E 'ORA-|SP2-' <<<"$out" || { FAILS+=("updating the rows of $OWNER: $(grep -m1 -E 'ORA-|SP2-' <<<"$out")"); return 1; }
  ST1=$(stat_rows | oneline)
  OPS0=$(ops_count)
  log "after the changes: $ST1; statistics operations on the owner's tables: ${OPS0:-unknown}"
  [ "$ST1" = "LCK stale=YES locked=ALL analyzed=yes;NOSTAT stale=NULL locked=NULL analyzed=no;ORD stale=YES locked=NULL analyzed=yes" ] \
    || { FAILS+=("states after the changes are not 'ORD stale, LCK stale and locked, NOSTAT without statistics': $ST1"); return 1; }
  # detection = the three series with the expected values (the receiver reads every 5 minutes)
  t0=$(date +%s)
  while :; do
    a=$(vm_query "max(last_over_time(oracledb.table.stats_stale.count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\",oracledb.user.name=\"$OWNER\"}[10m]))")
    b=$(vm_query "max(last_over_time(oracledb.table.stats_missing.count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\",oracledb.user.name=\"$OWNER\"}[10m]))")
    c=$(vm_query "max(last_over_time(oracledb.table.stats_locked_stale.count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\",oracledb.user.name=\"$OWNER\"}[10m]))")
    [ "$a" = 2 ] && [ "$b" = 1 ] && [ "$c" = 1 ] && break
    now=$(date +%s)
    if [ $((now - t0)) -ge "$DETECT_WAIT" ]; then
      OPS1=$(ops_count)
      FAILS+=("the series did not reach stale 2, missing 1, locked-and-stale 1 within ${DETECT_WAIT}s (read '$a' '$b' '$c'; statistics operations on the owner's tables $OPS0 -> $OPS1: more means a job gathered them, not the scenario)")
      return 1
    fi
    sleep 10
  done
  T_DETECT=$(now_ts)
  S_DETECT=$(secs "$T_INJECT" "$T_DETECT")
  DETECT_AT=$T_DETECT
  log "the three series are read back (stale $a, missing $b, locked and stale $c) ${S_DETECT}s after the injection"
  return 0
}

after_detect() {
  local rc=0 base=${START_AT:-0} v now i
  now=$(date +%s)
  ST2=$(stat_rows | oneline)
  OPS1=$(ops_count)
  [ "$OPS1" = "$OPS0" ] || { FAILS+=("statistics operations on the owner's tables went from $OPS0 to $OPS1: someone, probably the automatic job, gathered them during the run"); rc=1; }
  [ "$ST2" = "$ST1" ] || { FAILS+=("the states of the tables changed during the run: $ST1 -> $ST2"); rc=1; }
  STALE_PEAK=$(series_peak "oracledb.table.stats_stale.count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\",oracledb.user.name=\"$OWNER\"}" "$base" "$now") || STALE_PEAK=none
  MISS_PEAK=$(series_peak "oracledb.table.stats_missing.count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\",oracledb.user.name=\"$OWNER\"}" "$base" "$now") || MISS_PEAK=none
  LOCKED_PEAK=$(series_peak "oracledb.table.stats_locked_stale.count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\",oracledb.user.name=\"$OWNER\"}" "$base" "$now") || LOCKED_PEAK=none
  [ "$STALE_PEAK" = 2 ] || { FAILS+=("oracledb.table.stats_stale.count peaked at '$STALE_PEAK', not 2"); rc=1; }
  [ "$MISS_PEAK" = 1 ] || { FAILS+=("oracledb.table.stats_missing.count peaked at '$MISS_PEAK', not 1"); rc=1; }
  [ "$LOCKED_PEAK" = 1 ] || { FAILS+=("oracledb.table.stats_locked_stale.count peaked at '$LOCKED_PEAK', not 1"); rc=1; }
  # series of the group of any other owner since the start of this run (the pre-flight covered the 10 minutes before it)
  v=$(vm_query "count(last_over_time({__name__=~\"oracledb.table.stats_(stale|missing|locked_stale).count\",service.instance.id=\"$PRIMARY_SID\",oracledb.user.name!=\"$OWNER\"}[$((now - base + 60))s])) or vector(0)")
  OTHERS=${v:-none}
  [ "$OTHERS" = 0 ] || { FAILS+=("a series oracledb.table.stats_*.count has series of other owners since the start ($OTHERS): not ours, the lab expects none"); rc=1; }
  # the standby is MOUNTED and cannot read the CDB_ views; the receiver reads the primary only: nothing from it
  v=$(vm_query "count(last_over_time({__name__=~\"oracledb.table.stats_(stale|missing|locked_stale).count\",service.instance.id=\"$STANDBY_SID\"}[$((now - base + 60))s])) or vector(0)")
  STANDBY_SERIES=${v:-none}
  [ "$STANDBY_SERIES" = 0 ] || { FAILS+=("the standby $STANDBY_SID has series oracledb.table.stats_*.count ($STANDBY_SERIES)"); rc=1; }
  # the rule holds 26 hours: it must be PENDING for the owner (vmalert's own ALERTS series), once, never firing
  for i in 1 2 3 4 5 6 7 8; do
    v=$(vm_query "count(last_over_time(ALERTS{alertname=\"$ALERT\",alertstate=\"pending\",oracledb.user.name=\"$OWNER\"}[2m]))")
    [ "$v" = 1 ] && break
    sleep 15
  done
  PENDING_N=${v:-none}
  [ "$PENDING_N" = 1 ] || { FAILS+=("$ALERT is not pending exactly once for $OWNER ($PENDING_N)"); rc=1; }
  v=$(vm_query "count(ALERTS{alertname=\"$ALERT\",alertstate=\"firing\"}) or vector(0)")
  [ "$v" = 0 ] || { FAILS+=("$ALERT is firing after minutes of a 26 hour hold ($v)"); rc=1; }
  LAG_DURING=$(lag_pair)
  return "$rc"
}

pending_gone() { [ "$(vm_query "(count(ALERTS{alertname=\"$ALERT\",alertstate=~\"pending|firing\",oracledb.user.name=\"$OWNER\"}) or vector(0))")" = 0 ]; }
revert() {
  local rc=0 dropped=""
  [ -n "$NET_TRIED" ] || return 0
  STOP_AT=$(date +%s)
  if [ -n "$USER_TRIED" ]; then
    retry drop_all || { FAILS+=("dropping $OWNER in $PDB failed three times"); rc=1; }
    wait_until 60 "lab user and its sessions gone" gone || { FAILS+=("$OWNER or a session of it remains in $PDB 60 s after the drop"); rc=1; }
    [ "$rc" != 0 ] || dropped=1
  fi
  if [ "$rc" = 0 ]; then
    retry net_stop || { FAILS+=("stopping the net timer $NET failed three times (it drops the user itself $NET_AFTER s after the start)"); rc=1; }
  else
    FAILS+=("the net timer $NET is left armed: the drop did not succeed, it retries it $NET_AFTER s after the start")
  fi
  wait_until 300 "pair healthy" healthy_pair || { FAILS+=("pair not healthy after the stop"); rc=1; }
  LAG_AFTER=$(lag_pair)
  # the series ends one collection after the drop and the pending state one window (10 minutes) after the last sample
  # also when the detection timed out or the run was interrupted: a series read after the drop would leave the rule pending for the next scenario;
  # not after a failed drop: the series stays, the wait could only time out, and the failure is already recorded
  if [ -n "$dropped" ]; then
    if wait_until "$RESOLVE_TIMEOUT" "pending state of $ALERT for $OWNER ended" pending_gone; then
      GONE_AFTER=$(($(date +%s) - STOP_AT))
      # T_REVERT is set by run_scenario after after_detect: an interrupt in after_detect leaves it empty
      if [ -n "$T_DETECT" ] && [ -n "$T_REVERT" ]; then
        T_RESOLVE=$(now_ts)
        S_RESOLVE=$(secs "$T_REVERT" "$T_RESOLVE")
      fi
    else
      FAILS+=("$ALERT is still pending or firing for $OWNER ${RESOLVE_TIMEOUT}s after the drop")
      rc=1
    fi
  fi
  return "$rc"
}

extra_checks() {
  local a=${START_AT:-} b=${STOP_AT:-} sa sm sl hb hbs err
  [ -n "$a" ] && [ -n "$b" ] || return 0
  sa=$(series_stats "oracledb.table.stats_stale.count{service.instance.id=\"$PRIMARY_SID\",oracledb.user.name=\"$OWNER\"}" "$a" "$b" 300) || sa=null
  sm=$(series_stats "oracledb.table.stats_missing.count{service.instance.id=\"$PRIMARY_SID\",oracledb.user.name=\"$OWNER\"}" "$a" "$b" 300) || sm=null
  sl=$(series_stats "oracledb.table.stats_locked_stale.count{service.instance.id=\"$PRIMARY_SID\",oracledb.user.name=\"$OWNER\"}" "$a" "$b" 300) || sl=null
  hb=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 15) || hb=null
  hbs=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$STANDBY_SID\"}" "$a" "$b" 15) || hbs=null
  err=$(collector_errors "$START_AT" "$b") || err=null
  EXTRA_JSON=$(jq -n -c --argjson s0 "$START_AT" --argjson b "$b" --argjson sa "${sa:-null}" --argjson sm "${sm:-null}" --argjson sl "${sl:-null}" \
    --arg speak "$STALE_PEAK" --arg mpeak "$MISS_PEAK" --arg lpeak "$LOCKED_PEAK" --arg others "$OTHERS" --arg stby "$STANDBY_SERIES" --arg pend "$PENDING_N" \
    --argjson hb "${hb:-null}" --argjson hbs "${hbs:-null}" --argjson err "${err:-null}" --arg pdb "$PDB" --arg owner "$OWNER" --argjson rows "$ROWS" \
    --arg st0 "$ST0" --arg st1 "$ST1" --arg st2 "$ST2" --arg ops0 "$OPS0" --arg ops1 "$OPS1" --arg win "$WINDOW_STATE" --arg gone "$GONE_AFTER" --arg dat "$DETECT_AT" \
    --arg l0 "$LAG_BEFORE" --arg l1 "$LAG_DURING" --arg l2 "$LAG_AFTER" \
    '{pdb: $pdb, owner: $owner, rows: $rows, start_epoch: $s0, stop_epoch: $b, held_s: ($b - $s0), detect_kind: "series", detected_series_at: $dat,
      states: {after_gather_and_lock: $st0, after_changes: $st1, at_detection: $st2},
      statistics_operations_on_owner_tables: {after_changes: $ops0, at_detection: $ops1},
      maintenance: $win,
      oracledb_receiver: {stale_peak: $speak, missing_peak: $mpeak, locked_stale_peak: $lpeak, other_owner_series: $others, standby_series: $stby,
        rule_pending_series_count: $pend, pending_ended_s_after_drop: $gone, stale_series: $sa, missing_series: $sm, locked_stale_series: $sl},
      heartbeat_primary: $hb, heartbeat_standby: $hbs, collector_log: $err,
      lag_transport_apply_s: {before: $l0, during: $l1, after_stop: $l2}}')
  log "extra: $EXTRA_JSON"
}
run_scenario stale-statistics
