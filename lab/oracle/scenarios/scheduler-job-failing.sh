#!/usr/bin/env bash
# Scenario scheduler-job-failing (ADR 0010 tier 3, group 1): in PDB19 of the CDB19 primary on ora-au-lab a schema-only user (CREATE USER ... NO AUTHENTICATION, CREATE JOB only: the jobs ran without CREATE SESSION in the trial, never logged in as) owns two DBMS_SCHEDULER jobs created by SYS: LAB_SCHED_FAIL (PL/SQL block that raises ORA-20001, every minute, max_failures 3, auto_drop FALSE, end_date 45 minutes ahead) and LAB_SCHED_LONG (one run, DBMS_SESSION.SLEEP of SLEEP_S seconds, max_run_duration 60 s). The failing job fails, is logged FAILED and goes BROKEN after its third failure (what 19c does is measured by the trial of the group, see the README of the lab for the figures; auto_drop FALSE is not needed for BROKEN: in the trial a job with the default auto_drop TRUE and max_failures 2 was still BROKEN 55 s after it broke, read once; auto_drop FALSE keeps the lab job for the whole run whatever the Scheduler does later); the sleeping job runs past its own maximum, which the Scheduler does not stop (it raises job_over_max_dur, 19c Administrator's Guide). No parameter is changed; nothing on the standby, CDB19B or CDB26; the jobs sleep and raise an error, they read and write nothing.
# Expectation, derived from packs/oracledb-dg/rules.yml and queries-slow.yaml: OracleSchedulerJobFailed, OracleSchedulerJobBroken and OracleSchedulerJobRunningLong (all warning) fire for CDB19. The slow receiver reads every 5 minutes and each alert holds 10 minutes, so each is delivered 10 to 17 minutes after the start (trials 2026-12-12: all three after 902.9 s; the Failed alert after 695 s and the other two after 995 s, because the first collection after the injection sees the failed runs but not yet the broken job or the long run); the three are waited for one after the other, so the scenario ends detection about 17 minutes after the start. The scenario asserts from the series that oracledb.scheduler.job.failed_runs and oracledb.scheduler.job.broken exist for PDB19 / LAB_SCHED_OWNER / LAB_SCHED_FAIL, that oracledb.scheduler.job.elapsed and oracledb.scheduler.job.max_run_duration (60) exist for LAB_SCHED_LONG, and that no other owner has a series of the group (the lab expects none).
# ALLOW: none. The sleeping job is one PL/SQL call, but the session of a Scheduler job slave shows USERNAME SYS and the wait class Idle (PL/SQL lock timer of DBMS_SESSION.SLEEP), which the OracleLongActiveCall query leaves out (trial 2026-12-12, V$SESSION read in the lab): the alert does not fire. Any alert beyond the three is reported as unexpected.
# Pre-flight lockout of the series (before any change): the run is refused when LAB_SCHED_OWNER exists in PDB19 (a database read, authoritative), when a series of oracledb.scheduler.job.* for any owner has a sample in the last hour (last_over_time over 1h: the failed runs of a previous run of this scenario stay in the job log for an hour after the user is dropped, so a rerun with the same names counts them again, trial 2 counted 6; or someone else's job in a bad state, which would make the three alerts fire without our fault), when one of the three alerts is pending or firing, or when the timer or service unit of the net is loaded (a failed transient unit stays loaded until reset-failed). The user is dropped by the revert, and the CDB_ queries join CDB_USERS, so after the drop no new sample is written; a clean start is possible about an hour after the previous run dropped its user (the last sample of the group).
# Guard: the shared pre-flight (pair healthy, receivers flowing), PDB19 READ WRITE and job_queue_processes above 0 in it, the lab user absent, the pair SYNCHRONIZED.
# Revert: from the shared exit trap (also on Ctrl-C and when the inject failed half way), idempotent, three attempts per step, a failing step is a FAILS entry and the next step still runs: STOP_JOB (force) and DROP_JOB (force) of both jobs, ALTER SYSTEM KILL SESSION of the sessions whose SCHEMANAME is the lab user (STOP_JOB leaves the session of the sleeping job, trial 2026-12-12; DROP USER fails with ORA-01940 while it exists), DROP USER CASCADE (only if it exists), wait until the user, its running jobs and its sessions are gone, stop the net timer (only when the drop and the wait succeeded: otherwise it stays armed and the run says so), pair healthy. Net on the VM side: a transient timer obenhub-sched-net on ora-au-lab runs NET_AFTER seconds after the start (as the oracle user, OS authentication) a shorter drop than the revert: STOP_JOB (force) of every job of the owner, a fixed 10 s sleep, one ALTER SYSTEM KILL SESSION pass over the owner's sessions, a fixed 3 s sleep, DROP USER CASCADE if the user exists (no DROP_JOB, no waiting for the sessions to go: a session that survives the pass makes the drop fail with ORA-01940); the failing job also ends by itself at its end_date and the sleeping job after SLEEP_S seconds. If neither the revert nor the net can reach the database the user has to be dropped by hand; this path was not exercised.
# shellcheck disable=SC1091,SC2016,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# series_peak SELECTOR START END: highest value of the series in the window, or "none" (the same line as lib-long.sh, which this scenario does not source)
series_peak() { series_max "$1" "$2" "$3" | jq -r 'if . == null then "none" else .max end'; }

EXPECT=("OracleSchedulerJobFailed:$PRIMARY_SID" "OracleSchedulerJobBroken:$PRIMARY_SID" "OracleSchedulerJobRunningLong:$PRIMARY_SID")
ALLOW=()
DETECT_DEADLINE=1500
# the shared core stops waiting for one alert after DETECT_TIMEOUT (600 s by default): the first alert needs its sample (up to 300 s) and the 10 minute hold
DETECT_TIMEOUT=1500
HOLD_AFTER_DETECT=0
# the alerts resolve when the series go stale: the last sample is up to 5 minutes before the drop and last_over_time reads 10 minutes
RESOLVE_TIMEOUT=1500

PDB=PDB19
OWNER=LAB_SCHED_OWNER
J_FAIL=LAB_SCHED_FAIL
J_LONG=LAB_SCHED_LONG
NET=obenhub-sched-net
MAX_FAILURES=3
MAX_RUN_S=60
SLEEP_S=2400
END_MIN=45
NET_AFTER=3000
ALERTS_RE='OracleSchedulerJob(Failed|Broken|RunningLong)'

START_AT="" STOP_AT="" NET_TRIED="" JOBS_TRIED="" LAG_BEFORE="" LAG_DURING="" LAG_AFTER=""
JOBS0="" JOBS1="" JOBS2="" RUNS1="" FAILED_PEAK=none BROKEN_PEAK=none ELAPSED_PEAK=none MAXRUN_PEAK=none OTHERS=none LOGROWS1=""

# the net, run as oracle by the timer unit (env: ORACLE_*, PDB, OWNER): stop the jobs, wait a little, drop the user if it still exists
read -r -d '' NET_SCRIPT <<'NET_EOF'
export PATH="$ORACLE_HOME/bin:$PATH"
sqlplus -s -L '/ as sysdba' <<SQL
whenever sqlerror exit failure
alter session set container=$PDB;
BEGIN
  FOR j IN (SELECT job_name FROM dba_scheduler_jobs WHERE owner = '$OWNER') LOOP
    BEGIN DBMS_SCHEDULER.STOP_JOB('$OWNER.' || j.job_name, TRUE); EXCEPTION WHEN OTHERS THEN NULL; END;
  END LOOP;
  DBMS_SESSION.SLEEP(10);
  FOR x IN (SELECT sid, serial# FROM v\$session WHERE schemaname = '$OWNER') LOOP
    BEGIN EXECUTE IMMEDIATE 'ALTER SYSTEM KILL SESSION ''' || x.sid || ',' || x.serial# || ''' IMMEDIATE'; EXCEPTION WHEN OTHERS THEN NULL; END;
  END LOOP;
  DBMS_SESSION.SLEEP(3);
  FOR u IN (SELECT 1 FROM dba_users WHERE username = '$OWNER') LOOP EXECUTE IMMEDIATE 'DROP USER $OWNER CASCADE'; END LOOP;
END;
/
SQL
NET_EOF
oracle_home() { rn "$PRIMARY_HOST" awk -F: -v s="$PRIMARY_SID" '$1==s {print $2}' /etc/oratab; }

# state of the two jobs, "<job>|<state>|<enabled>|<failure_count>|<run_count>" one per line (empty when the user is gone)
job_rows() {
  in_pdb <<SQL | tr -d '\r' | sed 's/^ *//; s/ *$//' | grep -E '^LAB_SCHED_'
SELECT job_name || '|' || state || '|' || enabled || '|' || NVL(failure_count, 0) || '|' || NVL(run_count, 0) FROM dba_scheduler_jobs WHERE owner = '$OWNER' ORDER BY job_name;
SQL
}
# run details of the failing job: "<n failed>|<n succeeded>|<newest error number>"
log_rows() {
  in_pdb <<SQL | tr -d '\r' | sed 's/^ *//; s/ *$//' | grep -E '^[0-9]+\|'
SELECT COUNT(CASE WHEN status = 'FAILED' THEN 1 END) || '|' || COUNT(CASE WHEN status = 'SUCCEEDED' THEN 1 END) || '|' || NVL(MAX(error#) KEEP (DENSE_RANK LAST ORDER BY log_id), 0) FROM dba_scheduler_job_run_details WHERE owner = '$OWNER' AND job_name = '$J_FAIL';
SQL
}
owner_count() { in_pdb <<<"SELECT COUNT(*) FROM dba_users WHERE username = '$OWNER';" | tr -d '[:space:]'; }
running_count() { in_pdb <<<"SELECT COUNT(*) FROM dba_scheduler_running_jobs WHERE owner = '$OWNER';" | tr -d '[:space:]'; }
session_count() { in_pdb <<<"SELECT COUNT(*) FROM v\$session WHERE schemaname = '$OWNER';" | tr -d '[:space:]'; }
# load state of the timer and of the service, "<timer> <service>" ("not-found not-found" when neither is loaded); a transient unit that fired and failed stays loaded until reset-failed
net_state() { rn "$PRIMARY_HOST" systemctl show -p LoadState --value "$NET.timer" "$NET.service" | tr -s '\n' ' ' | sed 's/ *$//'; }
net_stop() {
  rn "$PRIMARY_HOST" systemctl stop "$NET.timer" "$NET.service" >/dev/null 2>&1
  rn "$PRIMARY_HOST" systemctl reset-failed "$NET.timer" "$NET.service" >/dev/null 2>&1
  [ "$(net_state)" = "not-found not-found" ]
}
gone() { [ "$(owner_count)" = 0 ] && [ "$(running_count)" = 0 ] && [ "$(session_count)" = 0 ]; }

# drop_all: stop and drop the jobs (force), then the user; one block, an error of one step does not stop the next
drop_all() {
  local out
  out=$(in_pdb <<SQL
DECLARE
  n NUMBER;
BEGIN
  SELECT COUNT(*) INTO n FROM dba_users WHERE username = '$OWNER';
  IF n = 0 THEN RETURN; END IF;
  FOR j IN (SELECT job_name FROM dba_scheduler_jobs WHERE owner = '$OWNER') LOOP
    BEGIN DBMS_SCHEDULER.STOP_JOB('$OWNER.' || j.job_name, TRUE); EXCEPTION WHEN OTHERS THEN NULL; END;
    BEGIN DBMS_SCHEDULER.DROP_JOB('$OWNER.' || j.job_name, TRUE); EXCEPTION WHEN OTHERS THEN NULL; END;
  END LOOP;
  FOR i IN 1 .. 30 LOOP
    SELECT COUNT(*) INTO n FROM dba_scheduler_running_jobs WHERE owner = '$OWNER';
    EXIT WHEN n = 0;
    DBMS_SESSION.SLEEP(2);
  END LOOP;
  -- STOP_JOB (force) of a sleeping job ends the run in the Scheduler's books but the session of the job slave stays (trial 2026-12-12): DROP USER would fail with ORA-01940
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
  s=$(in_pdb <<<"SELECT value FROM v\$parameter WHERE name = 'job_queue_processes';" | tr -d '[:space:]')
  { [[ $s =~ ^[0-9]+$ ]] && [ "$s" -gt 0 ]; } || { PRE_ERR="job_queue_processes of $PDB is '$s': the Scheduler would not run the jobs"; return 1; }
  s=$(owner_count) || { PRE_ERR="cannot read DBA_USERS of $PDB"; return 1; }
  [ "$s" = 0 ] || { PRE_ERR="the user $OWNER already exists in $PDB: not ours, not touched"; return 1; }
  s=$(net_state)
  [ "$s" = "not-found not-found" ] || { PRE_ERR="the unit $NET.timer or $NET.service already exists on $PRIMARY_HOST (load states '$s'; stop it and reset-failed first)"; return 1; }
  sync_ok || { PRE_ERR="the pair is not SYNCHRONIZED (protection level and fast-start failover status)"; return 1; }
  [ "$(vm_query "count(last_over_time(oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}[2m]))")" -ge 1 ] 2>/dev/null \
    || { PRE_ERR="the receiver reports no heartbeat for $PRIMARY_SID"; return 1; }
  [ "$(vm_query "(count(last_over_time({__name__=~\"oracledb.scheduler.job.*\",service.instance.id=\"$PRIMARY_SID\"}[1h])) or vector(0))")" = 0 ] 2>/dev/null \
    || { PRE_ERR="a series oracledb.scheduler.job.* of $PRIMARY_SID has a sample in the last hour (the failed runs of a previous run of this scenario stay in the job log for an hour after the user is dropped and come back as soon as the user is created again, or a job of someone else is in a bad state: not ours)"; return 1; }
  [ "$(vm_query "(count(ALERTS{alertname=~\"$ALERTS_RE\",alertstate=~\"pending|firing\"}) or vector(0))")" = 0 ] 2>/dev/null \
    || { PRE_ERR="one of the alerts $ALERTS_RE is already pending or firing"; return 1; }
  LAG_BEFORE=$(lag_pair)
  log "$PDB job_queue_processes $(in_pdb <<<"SELECT value FROM v\$parameter WHERE name = 'job_queue_processes';" | tr -d '[:space:]'); lag before (transport apply) $LAG_BEFORE"
}

inject() {
  NET_TRIED=1
  START_AT=$(date +%s)
  # the net first: it covers a half-made state
  rn "$PRIMARY_HOST" systemd-run --unit="$NET" --collect --quiet --on-active="$NET_AFTER" --uid=oracle \
    --setenv=ORACLE_SID="$PRIMARY_SID" --setenv=ORACLE_HOME="$(oracle_home)" --setenv=PATH="/usr/bin:/bin" --setenv=PDB="$PDB" --setenv=OWNER="$OWNER" \
    bash -c "$NET_SCRIPT" || { FAILS+=("systemd-run of the net timer $NET failed"); return 1; }
  JOBS_TRIED=1
  in_pdb >/dev/null <<SQL || { FAILS+=("creating $OWNER or its jobs failed"); return 1; }
CREATE USER $OWNER NO AUTHENTICATION;
GRANT CREATE JOB TO $OWNER;
BEGIN
  DBMS_SCHEDULER.CREATE_JOB(job_name => '$OWNER.$J_FAIL', job_type => 'PLSQL_BLOCK',
    job_action => 'BEGIN RAISE_APPLICATION_ERROR(-20001, ''obenhub lab: the job fails on purpose''); END;',
    start_date => SYSTIMESTAMP, repeat_interval => 'FREQ=MINUTELY;INTERVAL=1', end_date => SYSTIMESTAMP + INTERVAL '$END_MIN' MINUTE,
    auto_drop => FALSE, enabled => FALSE, comments => 'obenhub lab scenario scheduler-job-failing');
  DBMS_SCHEDULER.SET_ATTRIBUTE('$OWNER.$J_FAIL', 'max_failures', $MAX_FAILURES);
  DBMS_SCHEDULER.CREATE_JOB(job_name => '$OWNER.$J_LONG', job_type => 'PLSQL_BLOCK',
    job_action => 'BEGIN DBMS_SESSION.SLEEP($SLEEP_S); END;',
    start_date => SYSTIMESTAMP, auto_drop => FALSE, enabled => FALSE, comments => 'obenhub lab scenario scheduler-job-failing');
  DBMS_SCHEDULER.SET_ATTRIBUTE('$OWNER.$J_LONG', 'max_run_duration', INTERVAL '$MAX_RUN_S' SECOND);
  DBMS_SCHEDULER.ENABLE('$OWNER.$J_FAIL');
  DBMS_SCHEDULER.ENABLE('$OWNER.$J_LONG');
END;
/
SQL
  JOBS0=$(job_rows | tr '\n' ' ')
  log "created $OWNER with $J_FAIL (every minute, max_failures $MAX_FAILURES) and $J_LONG (sleeps $SLEEP_S s, max_run_duration $MAX_RUN_S s) in $PDB: ${JOBS0:-no rows read}"
  wait_until 360 "$J_FAIL BROKEN and $J_LONG running" jobs_in_state || { FAILS+=("the jobs did not reach BROKEN and RUNNING within 360 s: $(job_rows | tr '\n' ' ')"); return 1; }
  log "jobs now: $(job_rows | tr '\n' ' ')"
}
jobs_in_state() { local r; r=$(job_rows) || return 1; grep -q "^$J_FAIL|BROKEN|" <<<"$r" && grep -q "^$J_LONG|RUNNING|" <<<"$r"; }

series_seen() { [ "$(vm_query "count(last_over_time($1{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\",oracledb.user.name=\"$OWNER\",oracledb.scheduler.job.name=\"$2\"}[10m]))")" = 1 ]; }
after_detect() {
  local rc=0 base=${START_AT:-0} v now
  JOBS1=$(job_rows | tr '\n' ' ')
  RUNS1=$(log_rows)
  now=$(date +%s)
  series_seen oracledb.scheduler.job.failed_runs "$J_FAIL" || { FAILS+=("no oracledb.scheduler.job.failed_runs series for $OWNER.$J_FAIL"); rc=1; }
  series_seen oracledb.scheduler.job.broken "$J_FAIL" || { FAILS+=("no oracledb.scheduler.job.broken series for $OWNER.$J_FAIL"); rc=1; }
  series_seen oracledb.scheduler.job.elapsed "$J_LONG" || { FAILS+=("no oracledb.scheduler.job.elapsed series for $OWNER.$J_LONG"); rc=1; }
  series_seen oracledb.scheduler.job.max_run_duration "$J_LONG" || { FAILS+=("no oracledb.scheduler.job.max_run_duration series for $OWNER.$J_LONG"); rc=1; }
  FAILED_PEAK=$(series_peak "oracledb.scheduler.job.failed_runs{service.instance.id=\"$PRIMARY_SID\",oracledb.user.name=\"$OWNER\"}" "$base" "$now") || FAILED_PEAK=none
  BROKEN_PEAK=$(series_peak "oracledb.scheduler.job.broken{service.instance.id=\"$PRIMARY_SID\",oracledb.user.name=\"$OWNER\"}" "$base" "$now") || BROKEN_PEAK=none
  ELAPSED_PEAK=$(series_peak "oracledb.scheduler.job.elapsed{service.instance.id=\"$PRIMARY_SID\",oracledb.user.name=\"$OWNER\"}" "$base" "$now") || ELAPSED_PEAK=none
  MAXRUN_PEAK=$(series_peak "oracledb.scheduler.job.max_run_duration{service.instance.id=\"$PRIMARY_SID\",oracledb.user.name=\"$OWNER\"}" "$base" "$now") || MAXRUN_PEAK=none
  [ "$MAXRUN_PEAK" = "$MAX_RUN_S" ] || { FAILS+=("oracledb.scheduler.job.max_run_duration peaked at '$MAXRUN_PEAK', not $MAX_RUN_S"); rc=1; }
  v=$(vm_query "count(last_over_time({__name__=~\"oracledb.scheduler.job.*\",service.instance.id=\"$PRIMARY_SID\",oracledb.user.name!=\"$OWNER\"}[1h])) or vector(0)")
  OTHERS=${v:-none}
  [ "$OTHERS" = 0 ] || { FAILS+=("oracledb.scheduler.job.* has series of other owners in the last hour ($OTHERS): not ours, the lab expects none"); rc=1; }
  LAG_DURING=$(lag_pair)
  return "$rc"
}

revert() {
  local rc=0
  [ -n "$NET_TRIED" ] || return 0
  STOP_AT=$(date +%s)
  if [ -n "$JOBS_TRIED" ]; then
    JOBS2=$(job_rows | tr '\n' ' ')
    retry drop_all || { FAILS+=("stopping the jobs and dropping $OWNER in $PDB failed three times"); rc=1; }
    wait_until 60 "lab user and its running jobs gone" gone || { FAILS+=("$OWNER or a running job of it remains in $PDB 60 s after the drop"); rc=1; }
  fi
  if [ "$rc" = 0 ]; then
    retry net_stop || { FAILS+=("stopping the net timer $NET failed three times (it drops the user itself $NET_AFTER s after the start)"); rc=1; }
  else
    FAILS+=("the net timer $NET is left armed: the drop did not succeed, it retries it $NET_AFTER s after the start")
  fi
  wait_until 300 "pair healthy" healthy_pair || { FAILS+=("pair not healthy after the stop"); rc=1; }
  LAG_AFTER=$(lag_pair)
  return "$rc"
}

extra_checks() {
  local a=${START_AT:-} b=${STOP_AT:-} fr bk el hb hbs err
  [ -n "$a" ] && [ -n "$b" ] || return 0
  fr=$(series_stats "oracledb.scheduler.job.failed_runs{service.instance.id=\"$PRIMARY_SID\",oracledb.user.name=\"$OWNER\"}" "$a" "$b" 300) || fr=null
  bk=$(series_stats "oracledb.scheduler.job.broken{service.instance.id=\"$PRIMARY_SID\",oracledb.user.name=\"$OWNER\"}" "$a" "$b" 300) || bk=null
  el=$(series_stats "oracledb.scheduler.job.elapsed{service.instance.id=\"$PRIMARY_SID\",oracledb.user.name=\"$OWNER\"}" "$a" "$b" 300) || el=null
  hb=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 15) || hb=null
  hbs=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$STANDBY_SID\"}" "$a" "$b" 15) || hbs=null
  err=$(collector_errors "$START_AT" "$b") || err=null
  EXTRA_JSON=$(jq -n -c --argjson s0 "$START_AT" --argjson b "$b" --argjson fr "${fr:-null}" --argjson bk "${bk:-null}" --argjson el "${el:-null}" \
    --arg fpeak "$FAILED_PEAK" --arg bpeak "$BROKEN_PEAK" --arg epeak "$ELAPSED_PEAK" --arg mpeak "$MAXRUN_PEAK" --arg others "$OTHERS" \
    --argjson hb "${hb:-null}" --argjson hbs "${hbs:-null}" --argjson err "${err:-null}" --arg pdb "$PDB" --arg owner "$OWNER" \
    --arg j0 "$JOBS0" --arg j1 "$JOBS1" --arg j2 "$JOBS2" --arg runs "$RUNS1" --arg l0 "$LAG_BEFORE" --arg l1 "$LAG_DURING" --arg l2 "$LAG_AFTER" \
    '{pdb: $pdb, owner: $owner, start_epoch: $s0, stop_epoch: $b, held_s: ($b - $s0),
      jobs_job_state_enabled_failures_runs: {after_create: $j0, at_alerts: $j1, at_revert: $j2},
      failing_job_log_failed_succeeded_newest_error: $runs,
      oracledb_receiver: {failed_runs_peak: $fpeak, broken_peak: $bpeak, elapsed_peak: $epeak, max_run_duration_peak: $mpeak, other_owner_series: $others,
        failed_runs_series: $fr, broken_series: $bk, elapsed_series: $el},
      heartbeat_primary: $hb, heartbeat_standby: $hbs, collector_log: $err,
      lag_transport_apply_s: {before: $l0, during: $l1, after_stop: $l2}}')
  log "extra: $EXTRA_JSON"
}
run_scenario scheduler-job-failing
