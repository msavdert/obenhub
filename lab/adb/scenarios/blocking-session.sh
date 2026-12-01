#!/usr/bin/env bash
# Scenario blocking-session (ADB lab, port of lab/oracle/scenarios/blocking-session.sh): one session waits for a row lock that another session holds. ADMIN creates the table ADMIN.OBENHUB_LAB_BLOCK with one row (refused when a table of that name exists: the run never touches what it did not create); a background SQLcl session of this machine (the holder) updates the row and sleeps (dbms_session.sleep), five seconds later a second one (the waiter) updates the same row and waits in enq: TX - row lock contention (wait class Application). Both set MODULE obenhub-lab so that the revert can find them. Nothing else is touched.
# Expectation, derived from packs/oracledb-dg/rules.yml and queries-primary.yaml: the sql_query receiver of OBENHUB_ACC (15 s) reports oracledb.lock.oldest_wait_age, the seconds the longest waiter has waited (0 when none), from V$SESSION (blocking session set, state WAITING, wait class Application). OracleBlockedSessions (warning) fires for the instance once three 15 s points in a row are above 120 s (the production limit of the pack, no lab override), so the wait is about 2.5 minutes old and Alertmanager's grouping adds to that; DETECT_DEADLINE is 480 s. Nothing else is expected: ALLOW stays empty. inject returns only after V$SESSION shows the waiter blocked in class Application; after the alert the scenario reads the wait again and requires it above 120 s.
# Guard: the shared pre-flight (the Collector container runs); the table must not exist (ORA-20001 from the creating block). Other sessions of the database that are blocked are not looked for: the instance is the owner's own Always Free database.
# Revert: from the shared exit trap, idempotent: the background SQLcl sessions are ended with bg_kill (TERM, then KILL, to their own sessions only), the database sessions with MODULE obenhub-lab are ended with ALTER SYSTEM KILL SESSION 'sid,serial#' IMMEDIATE and the result of each kill is logged (KILLED or KILLFAIL), then the table is dropped (retries while the killed sessions roll back). KILL SESSION as ADMIN: measured 2026-12-01 on adb26 (blocking-session run: both sessions KILLED, table dropped) and on adb19 (one sleeping probe session: statement succeeded, session gone from V$SESSION at once, its SQLcl client exited by itself); neither run is kept in results. The drop does not wait for the kill to succeed: it retries for a minute. If the drop fails the table stays and is named in the failure reason; run.sh tries again at teardown.
# shellcheck disable=SC1091,SC2016,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("OracleBlockedSessions:$INSTANCE")
ALLOW=()
DETECT_DEADLINE=480
HOLD_AFTER_DETECT=15
TBL=OBENHUB_LAB_BLOCK
HOLD_CAP=1200

TRIED="" START_AT="" RELEASE_AT="" WAIT1=null WAIT2=null BLOCK_ROW="" BLOCK_ROW2=""
# waiter_now: "<sid> <blocker sid> <class> <event> <seconds waited>" of the lab's waiter, empty when it does not wait
waiter_now() {
  sql_admin <<'SQL' | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//'
SELECT sid || ' ' || blocking_session || ' ' || REPLACE(wait_class, ' ', '_') || ' ' || REPLACE(event, ' ', '_') || ' ' || TO_CHAR(ROUND(wait_time_micro / 1000000, 1), 'FM9999990.0')
FROM v$session
WHERE module = 'obenhub-lab' AND action = 'waiter' AND blocking_session IS NOT NULL AND state = 'WAITING' AND ROWNUM = 1;
SQL
}
holder_locked() { [ "$(sql_admin_1 "SELECT COUNT(*) FROM v\$lock l JOIN v\$session s ON s.sid = l.sid WHERE s.module = 'obenhub-lab' AND s.action = 'holder' AND l.type = 'TX';")" = 1 ]; }
blocked_seen() { local r; r=$(waiter_now) && [ -n "$r" ] && BLOCK_ROW=$r; }
inject() {
  local rc
  TRIED=1
  create_scratch "$TBL" 'id NUMBER PRIMARY KEY, v NUMBER'
  rc=$?
  [ "$rc" != 2 ] || { TRIED=""; FAILS+=("ADMIN.$TBL already exists: not created by this run, not touched"); return 1; }
  [ "$rc" = 0 ] || { FAILS+=("creating ADMIN.$TBL failed"); return 1; }
  sql_admin <<SQL >/dev/null || { FAILS+=("inserting the row of ADMIN.$TBL failed"); return 1; }
INSERT INTO ADMIN.$TBL VALUES (1, 0);
COMMIT;
SQL
  log "created ADMIN.$TBL (one row)"
  START_AT=$(date +%s)
  bg_sql $((HOLD_CAP + 120)) <<SQL
exec dbms_application_info.set_module('obenhub-lab', 'holder')
UPDATE ADMIN.$TBL SET v = v + 1 WHERE id = 1;
exec dbms_session.sleep($HOLD_CAP)
SQL
  # the waiter starts after the holder's update: its transaction lock is in V$LOCK
  wait_until 180 "the holder's row lock" holder_locked || { FAILS+=("the holder session holds no transaction lock 180 s after its start"); return 1; }
  bg_sql $((HOLD_CAP + 120)) <<SQL
exec dbms_application_info.set_module('obenhub-lab', 'waiter')
UPDATE ADMIN.$TBL SET v = v + 1 WHERE id = 1;
ROLLBACK;
SQL
  if ! wait_until 150 "the waiter blocked in V\$SESSION" blocked_seen; then
    FAILS+=("no session of this lab waits for a lock (class Application, with a blocker) 150 s after the waiter started")
    return 1
  fi
  local waiter blocker class event w
  read -r waiter blocker class event w <<<"$BLOCK_ROW"
  [[ $w =~ ^[0-9.]+$ ]] || { FAILS+=("the first reading of the wait is not a number: '$w'"); return 1; }
  WAIT1=$w
  log "blocked: waiter sid $waiter, blocker sid $blocker, class $class, event $event, waited ${w}s"
  [ "$class" = Application ] || { FAILS+=("the blocked session waits in class '$class', not Application"); return 1; }
  return 0
}
after_detect() {
  local waiter blocker class event w
  BLOCK_ROW2=$(waiter_now)
  read -r waiter blocker class event w <<<"$BLOCK_ROW2"
  [[ $w =~ ^[0-9.]+$ ]] && WAIT2=$w || WAIT2=null
  log "after the alert: waiter sid ${waiter:-none}, waited ${w:-none}s"
  [ -n "$BLOCK_ROW2" ] || { FAILS+=("no session is waiting for a lock after the alert was delivered"); return 1; }
  awk -v a="$w" -v b="$WAIT1" 'BEGIN{exit !(a > 120 && a > b)}' || { FAILS+=("the wait read after the alert ($w s) is not above 120 s and longer than the first reading ($WAIT1 s)"); return 1; }
}
revert() {
  [ -n "$TRIED" ] || return 0
  RELEASE_AT=$(date +%s)
  bg_kill
  drop_scratch "$TBL" || { FAILS+=("dropping ADMIN.$TBL failed: the table is left in the database"); return 1; }
  log "sessions ended, ADMIN.$TBL dropped"
}
extra_checks() {
  [ -n "$START_AT" ] && [ -n "$RELEASE_AT" ] || return 0
  extra_set held_s "$((RELEASE_AT - START_AT))"
  extra_set waited_first_s "$WAIT1"
  extra_set waited_after_alert_s "$WAIT2"
  extra_set blocked_session "$(jq -n -c --arg a "$BLOCK_ROW" --arg b "$BLOCK_ROW2" '{first_reading: $a, after_alert: $b}')"
}
run_scenario blocking-session
