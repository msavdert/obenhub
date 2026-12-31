#!/usr/bin/env bash
# Scenario tm-lock-unindexed-fk (ADR 0010 tier 2, group 4): in PDB19 of the CDB19 primary on ora-au-lab a parent and a child table are joined by a foreign key with no index, one session modifies a child row and keeps its transaction open, and three sessions delete a parent row that has no child. Because the foreign key is not indexed, each delete needs a full table lock on the child (19c Database Concepts, "Locks and Unindexed Foreign Keys"), which the open DML on the child excludes: the three wait on enq: TM - contention (wait class Application). The sessions are bequeath sysdba sqlplus (OS authentication, no password), run in one transient systemd unit (obenhub-tm-lock) so that the revert is systemctl stop (the sessions die, PMON rolls the transaction back). The lab owner LAB_TM_OWNER has no authentication (CREATE USER ... NO AUTHENTICATION, never logged in as); it and its two tables are created in PDB19 and dropped by the revert; nothing else is touched (no parameter, no other container, not the standby).
# Expectation, derived from packs/oracledb-dg/rules.yml and queries-slow.yaml: OracleTMLockContention (warning) fires for CDB19 when the rate of oracledb.wait_event.time{oracledb.wait.event="enq: TM - contention"} (V$SYSTEM_EVENT, 15 s receiver) stays above 0.5 s per second for 5 minutes (a 5 minute increase, so the window fills in under a minute with three waiters, then the hold); the inventory oracledb.foreign_key.unindexed.count (the 5 minute receiver, queries-slow.yaml) reports 1 for PDB19 / LAB_TM_OWNER within one collection after the table exists: asserted from the series, and no other owner has a series. The scenario also reads V$SESSION itself: the three waiters wait on enq: TM - contention, requested mode 4 (share) on the child table (P1 and P2 of the wait), and reads V$SYSTEM_EVENT before, during and after to record whether a wait is counted while it goes on.
# ALLOW, consequences of the same load, not separate faults: OracleBlockedSessions (the waiters are Application class waits with a blocker, longer than 30 s), OracleLongTransaction (the holder's transaction stays open past the 60 s lab limit) and OracleLongActiveCall (the waiters' calls stay active past the 60 s lab limit). Any other alert is reported as unexpected.
# Pre-flight lockout of the inventory series: the run is refused when LAB_TM_OWNER exists in PDB19 (a database read in lib-long.sh, the authoritative check) or when the inventory series of LAB_TM_OWNER has a sample in the last 10 minutes (last_over_time over 10m); an older series does not block a run. After a run drops the user no new sample is written (the slow receiver reads every 5 minutes, so the last sample is at most 5 minutes older than the drop), and last_over_time reads raw samples, so the window clears at most 10 minutes after the last sample: a clean start is possible at the latest 10 minutes after the drop.
# Guard: the shared pre-flight (pair healthy, receivers flowing) and lib-long.sh (PDB19 READ WRITE, unit and lab user absent, no transaction in PDB19, no session with the lab module, the transaction and active-call series at 0, the lab limits 60 / 180 recorded), no session waiting on a lock now, CDB19 PRIMARY with the pair SYNCHRONIZED, 2 MB free in the default tablespace, the wait event series flowing.
# Revert: from the shared exit trap (also on Ctrl-C and when the inject failed half way), idempotent, three attempts per step: systemctl stop of the unit; if that fails it is reported (FAILS) and the sessions of the scenario (module lab-tm-lock in PDB19) are killed with ALTER SYSTEM KILL SESSION ... IMMEDIATE instead; wait until PDB19 has no transaction and no lab session; DROP USER CASCADE (only if it exists), attempted whatever happened before; then the pair healthy. Every failing step is a FAILS entry. Limit: RuntimeMaxSec on the unit is a net on the VM side only: if neither the stop nor the kill works (ssh or the database unreachable) the sessions end by themselves HOLD_CAP seconds after their start and the unit at RUNTIME_MAX, and the user has to be dropped by hand; this path was not exercised.
# It also requires a lock record (queries-locks.yaml, ADR 0009 decision 12) of a waiter on enq: TM - contention with the child table's object id.
# shellcheck disable=SC1091,SC2016,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-long.sh"

EXPECT=("OracleTMLockContention:$PRIMARY_SID")
ALLOW=("OracleBlockedSessions:$PRIMARY_SID" "OracleLongTransaction:$PRIMARY_SID" "OracleLongActiveCall:$PRIMARY_SID")
DETECT_DEADLINE=900
HOLD_AFTER_DETECT=30

PDB=PDB19
UNIT=obenhub-tm-lock
OWNER=LAB_TM_OWNER
PARENT=LAB_TM_PARENT
TAB=LAB_TM_CHILD
MODULE=lab-tm-lock
HOLD_CAP=1500
RUNTIME_MAX=1800
LIM_WARN=60
LIM_CRIT=180
WAITERS=3
EVENT='enq: TM - contention'
MIN_FREE_MB=2

CON="" UNIT_TRIED="" START_AT="" TXN_AT="" STOP_AT="" DEF_TS="" LAG_BEFORE="" LAG_DURING="" LAG_AFTER=""
BLOCKED_ROWS="" SE0="" SE1="" SE2="" INV_PEAK=none INV_OTHERS=none INV_AT=null CHILD_OID="" EVENT_PEAK=none
REC_TM=null

# the sessions, run as oracle inside the unit (env: ORACLE_*, PDB OWNER TAB MODULE CAP): the holder changes one child row and keeps the pipe open; each waiter deletes a parent row that has no child
read -r -d '' HOLDER <<'HOLDER_EOF'
holder() {
  {
    printf "alter session set container=%s;\n" "$PDB"
    printf "exec dbms_application_info.set_module('%s', 'holder')\n" "$MODULE"
    printf "update %s.%s set note = 'held' where id = 1;\n" "$OWNER" "$TAB"
    sleep "$CAP"
  } | sqlplus -s -L '/ as sysdba'
  echo "holder ended rc=$? epoch=$(date +%s)"
}
waiter() {
  printf 'whenever sqlerror exit failure\nalter session set container=%s;\nexec dbms_application_info.set_module(%s, %s)\ndelete from %s.LAB_TM_PARENT where id = %s;\nrollback;\nexit\n' "$PDB" "'$MODULE'" "'waiter'" "$OWNER" "$1" | sqlplus -s -L '/ as sysdba' 2>&1
  echo "waiter $1 ended rc=$? epoch=$(date +%s)"
}
holder & echo "holder started epoch=$(date +%s)"
sleep 8
for i in 1 2 3; do waiter $((i + 4)) & echo "waiter $i started epoch=$(date +%s)"; sleep 1; done
wait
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
# kill_lab_sessions: kill the sessions of the scenario's module in PDB19 (the rollback of the holder ends its transaction)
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
gone() { [ "$(owner_count)" = 0 ] && [ "$(txn_count)" = 0 ] && [ "$(module_sessions)" = 0 ]; }
no_txn_no_session() { [ "$(txn_count)" = 0 ] && [ "$(module_sessions)" = 0 ]; }
txn_open() { [ "$(txn_count)" = 1 ]; }
# waiters_seen: the WAITERS sessions of the lab wait on the event, "<event>|<P1 mode>|<P2 object>|<blocker set>|<seconds>" one per line in BLOCKED_ROWS
waiters_seen() {
  local r
  r=$(ora_sql "$PRIMARY_SID" <<SQL | tr -d '\r' | sed 's/^ *//; s/ *$//' | grep .
SELECT event || '|' || BITAND(p1, 65535) || '|' || p2 || '|' || CASE WHEN blocking_session IS NULL THEN 'noblocker' ELSE 'blocked' END || '|' || ROUND(wait_time_micro / 1000000)
FROM v\$session WHERE module = '$MODULE' AND action = 'waiter' AND state = 'WAITING' ORDER BY sid;
SQL
  ) || return 1
  BLOCKED_ROWS=$r
  [ "$(grep -c "^$EVENT|" <<<"$r")" = "$WAITERS" ]
}
# sys_event: "<waits> <micro>" of the event in V$SYSTEM_EVENT, "0 0" when it has no row yet
sys_event() {
  local r
  r=$(ora_sql "$PRIMARY_SID" <<<"SELECT NVL(MAX(total_waits), 0) || ' ' || NVL(MAX(time_waited_micro), 0) FROM v\$system_event WHERE event = '$EVENT';" | tr -d '\r' | sed 's/^ *//; s/ *$//')
  [[ $r =~ ^[0-9]+\ [0-9]+$ ]] && echo "$r"
}
blocked_now_count() { ora_sql "$PRIMARY_SID" <<<"SELECT COUNT(*) FROM v\$session WHERE blocking_session IS NOT NULL AND state = 'WAITING' AND wait_class = 'Application';" | tr -d '[:space:]'; }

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
  s=$(blocked_now_count) || { PRE_ERR="cannot read V\$SESSION of $PRIMARY_SID"; return 1; }
  [ "$s" = 0 ] || { PRE_ERR="$s session(s) of $PRIMARY_SID are already waiting on a lock: not ours"; return 1; }
  [ "$(vm_query "count(last_over_time(oracledb.wait_event.time{service.instance.id=\"$PRIMARY_SID\"}[2m]))")" -ge 1 ] 2>/dev/null \
    || { PRE_ERR="the receiver reports no oracledb.wait_event.time for $PRIMARY_SID (queries-primary.yaml deployed? mise run lab:oracle:collector)"; return 1; }
  [ "$(vm_query "(count(last_over_time(oracledb.foreign_key.unindexed.count{service.instance.id=\"$PRIMARY_SID\",oracledb.user.name=\"$OWNER\"}[10m])) or vector(0))")" = 0 ] 2>/dev/null \
    || { PRE_ERR="a series oracledb.foreign_key.unindexed.count for $OWNER has a sample in the last 10 minutes (the gauge of the last run has not gone stale yet)"; return 1; }
  SE0=$(sys_event) || { PRE_ERR="cannot read $EVENT from V\$SYSTEM_EVENT"; return 1; }
  LAG_BEFORE=$(lag_pair)
  log "$PDB default tablespace $DEF_TS; $EVENT in V\$SYSTEM_EVENT before: $SE0 (waits micro); lag before (transport apply) $LAG_BEFORE"
}

inject() {
  UNIT_TRIED=1
  START_AT=$(date +%s)
  in_pdb >/dev/null <<SQL || { FAILS+=("creating $OWNER or its tables failed"); return 1; }
CREATE USER $OWNER NO AUTHENTICATION QUOTA 2M ON $DEF_TS;
CREATE TABLE $OWNER.$PARENT (id NUMBER PRIMARY KEY, note VARCHAR2(20));
CREATE TABLE $OWNER.$TAB (id NUMBER PRIMARY KEY, parent_id NUMBER NOT NULL, note VARCHAR2(20), CONSTRAINT lab_tm_child_fk FOREIGN KEY (parent_id) REFERENCES $OWNER.$PARENT (id));
INSERT INTO $OWNER.$PARENT SELECT level, 'p' FROM dual CONNECT BY level <= 10;
INSERT INTO $OWNER.$TAB SELECT level, 1, 'c' FROM dual CONNECT BY level <= 3;
COMMIT;
SQL
  CHILD_OID=$(in_pdb <<<"SELECT object_id FROM dba_objects WHERE owner = '$OWNER' AND object_name = '$TAB';" | tr -d '[:space:]')
  log "created $OWNER.$PARENT (10 rows) and $OWNER.$TAB (3 rows, foreign key without index; object id ${CHILD_OID:-?}) in $PDB"
  [[ ${CHILD_OID:-} =~ ^[0-9]+$ ]] || { FAILS+=("cannot read the object id of $OWNER.$TAB"); return 1; }
  start_holder "$UNIT" "$HOLDER" --property=RuntimeMaxSec="$RUNTIME_MAX" || { FAILS+=("systemd-run of the holder unit failed"); return 1; }
  wait_until 120 "the holder's transaction in $PDB" txn_open || { FAILS+=("no transaction in $PDB within 120 s of the holder start"); return 1; }
  TXN_AT=$(date +%s)
  wait_until 120 "the $WAITERS waiters on $EVENT" waiters_seen || { FAILS+=("the $WAITERS waiters do not wait on '$EVENT' within 120 s; rows: $(tr '\n' ' ' <<<"${BLOCKED_ROWS:-none}")"); return 1; }
  log "waiters: $(tr '\n' ' ' <<<"$BLOCKED_ROWS")"
  local rc=0 row
  while read -r row; do
    case $row in "$EVENT|4|$CHILD_OID|blocked|"*) ;; *) FAILS+=("a waiter does not wait for mode 4 on the child table (object $CHILD_OID) with a blocker: '$row'"); rc=1 ;; esac
  done <<<"$BLOCKED_ROWS"
  return "$rc"
}
tm_records() { vl_count "_time:>$T_INJECT service.instance.id:=$PRIMARY_SID db.namespace:=$PDB oracledb.lock.role:=waiter oracledb.event:=\"$EVENT\" oracledb.lock.object_id:=$CHILD_OID"; }
tm_records_seen() { [ "$(tm_records)" -ge 1 ]; }
after_detect() {
  local rc=0 base=${TXN_AT:-$START_AT} v i
  SE1=$(sys_event) || SE1=""
  log "$EVENT in V\$SYSTEM_EVENT at the alert: ${SE1:-unreadable}"
  # the slow receiver (5 minutes) must have reported the foreign key by now
  wait_until 360 "oracledb.foreign_key.unindexed.count for $OWNER" inventory_seen || { FAILS+=("no oracledb.foreign_key.unindexed.count series for $OWNER within 360 s after the alert"); rc=1; }
  INV_PEAK=$(series_peak "oracledb.foreign_key.unindexed.count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\",oracledb.user.name=\"$OWNER\"}" "$base" "$(date +%s)") || INV_PEAK=none
  [ "$INV_PEAK" = 1 ] || { FAILS+=("oracledb.foreign_key.unindexed.count of $OWNER in $PDB peaked at '$INV_PEAK', not 1"); rc=1; }
  v=$(vm_query "count(last_over_time(oracledb.foreign_key.unindexed.count{service.instance.id=\"$PRIMARY_SID\",oracledb.user.name!=\"$OWNER\"}[1h])) or vector(0)")
  INV_OTHERS=${v:-none}
  [ "$INV_OTHERS" = 0 ] || { FAILS+=("oracledb.foreign_key.unindexed.count has series of other owners in the last hour ($INV_OTHERS): not ours, the lab expects none"); rc=1; }
  EVENT_PEAK=$(series_peak "oracledb.wait_event.time{service.instance.id=\"$PRIMARY_SID\",oracledb.wait.event=\"$EVENT\"}" "$base" "$(date +%s)") || EVENT_PEAK=none
  i=$(blocked_now_count) && log "sessions waiting on a lock with a blocker now: $i"
  # the lock records (queries-locks.yaml, ADR 0009 decision 12) name the child table as the object of the TM waits
  wait_until 90 "a waiter record on the child table in VictoriaLogs" tm_records_seen \
    || { FAILS+=("VictoriaLogs has no waiter record on enq: TM - contention with object $CHILD_OID of $PDB"); rc=1; }
  REC_TM=$(tm_records) || REC_TM=null
  LAG_DURING=$(lag_pair)
  return "$rc"
}
inventory_seen() { [ "$(vm_query "count(last_over_time(oracledb.foreign_key.unindexed.count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\",oracledb.user.name=\"$OWNER\"}[10m]))")" = 1 ]; }
revert() {
  local rc=0
  [ -n "$UNIT_TRIED" ] || return 0
  STOP_AT=$(date +%s)
  SE2=$(sys_event) || SE2=""
  if retry stop_unit; then
    log "holder unit stopped"
  else
    FAILS+=("systemctl stop $UNIT failed three times: killing the sessions of module $MODULE instead (without that they end by themselves $HOLD_CAP s after their start, the unit stops at $RUNTIME_MAX s)")
    rc=1
    retry kill_lab_sessions || FAILS+=("killing the sessions of module $MODULE in $PDB failed three times")
  fi
  wait_until 120 "no transaction and no lab session" no_txn_no_session || { FAILS+=("a transaction or a lab session of $PDB remains 120 s after the stop"); rc=1; }
  retry drop_all || { FAILS+=("dropping $OWNER in $PDB failed three times"); return 1; }
  wait_until 60 "lab user, transaction and session gone" gone || { FAILS+=("$OWNER, a transaction or a lab session of $PDB remains 60 s after the drop"); rc=1; }
  wait_until 300 "pair healthy" healthy_pair || { FAILS+=("pair not healthy after the stop"); rc=1; }
  LAG_AFTER=$(lag_pair)
  return "$rc"
}

extra_checks() {
  local a=${TXN_AT:-} b=${STOP_AT:-} ev hb hbs err
  [ -n "$a" ] && [ -n "$b" ] || return 0
  ev=$(series_stats "oracledb.wait_event.time{service.instance.id=\"$PRIMARY_SID\",oracledb.wait.event=\"$EVENT\"}" "$a" "$b" 15) || ev=null
  hb=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 15) || hb=null
  hbs=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$STANDBY_SID\"}" "$a" "$b" 15) || hbs=null
  err=$(collector_errors "$START_AT" "$b") || err=null
  EXTRA_JSON=$(jq -n -c --argjson s0 "$START_AT" --argjson a "$a" --argjson b "$b" --argjson ev "${ev:-null}" --arg evpeak "$EVENT_PEAK" \
    --arg invpeak "$INV_PEAK" --arg invothers "$INV_OTHERS" --argjson hb "${hb:-null}" --argjson hbs "${hbs:-null}" --argjson err "${err:-null}" \
    --arg pdb "$PDB" --arg owner "$OWNER" --arg waiters "$BLOCKED_ROWS" --arg se0 "$SE0" --arg se1 "$SE1" --arg se2 "$SE2" --arg oid "$CHILD_OID" --argjson rw "${REC_TM:-null}" \
    --arg l0 "$LAG_BEFORE" --arg l1 "$LAG_DURING" --arg l2 "$LAG_AFTER" \
    '{pdb: $pdb, owner: $owner, start_epoch: $s0, txn_epoch: $a, stop_epoch: $b, held_s: ($b - $a), child_object_id: $oid, waiter_lock_records: $rw,
      waiters_event_mode_object_blocker_seconds: ($waiters | split("\n")),
      v_system_event_waits_micro: {before: $se0, at_alert: $se1, at_revert: $se2},
      oracledb_receiver: {wait_event_time_peak: $evpeak, wait_event_series: $ev, foreign_key_unindexed_count_peak: $invpeak, other_owner_series: $invothers},
      heartbeat_primary: $hb, heartbeat_standby: $hbs, collector_log: $err,
      lag_transport_apply_s: {before: $l0, during: $l1, after_stop: $l2}}')
  log "extra: $EXTRA_JSON"
}
run_scenario tm-lock-unindexed-fk
