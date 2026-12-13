#!/usr/bin/env bash
# Scenario invalid-objects-unusable-index (ADR 0010 tier 3, group 2): in PDB19 of the CDB19 primary on ora-au-lab a schema-only user (CREATE USER ... NO AUTHENTICATION, quota on USERS, never logged in as; SYS creates its objects through ALTER SESSION SET CURRENT_SCHEMA) owns the table ITEMS (5000 rows) with a primary key index ITEMS_PK (unique) and a non-unique index ITEMS_CODE_IX, a procedure ITEMS_EXTRA_SUM and a view ITEMS_V that both read the column EXTRA. The injection drops that column (the procedure and the view turn INVALID at once and stay so: a call and a select each fail, and the status is read again after them, so the scenario records that nothing recompiles them) and runs ALTER TABLE ITEMS MOVE without UPDATE INDEXES (both indexes turn UNUSABLE); one INSERT is then tried to record that a unique index that is unusable stops DML (ORA-01502, measured in the group's manual trial, m2.log). No parameter is changed; nothing on the standby, CDB19B or CDB26: the standby is MOUNTED and cannot read the CDB_ views (ORA-01219, p1b-stby.log) and the slow receiver reads the primary only, so each alert exists once.
# Expectation, derived from packs/oracledb-dg/rules.yml and queries-slow.yaml: OracleUnusableIndex (warning, hold 10 minutes, one alert per index: ITEMS_PK and ITEMS_CODE_IX) fires for CDB19; the slow receiver reads every 5 minutes, so it is delivered 10 to 17 minutes after the start. OracleInvalidObjects (info, hold 1 hour) is a different length: by default the scenario does not wait for it (the suite would grow by about an hour), it asserts that the series oracledb.object.invalid.count exists for PROCEDURE and VIEW of the owner and that the rule has the owner PENDING, which the 10 minute last_over_time window and the hour hold make visible about 15 minutes after the start (after_detect, ALERTS series of vmalert); the firing of the info alert is covered by the unit tests (packs/oracledb-dg/tests) and by a run with INVALID_FIRE=1 (mise run lab:oracle:scenario invalid-objects-unusable-index with the variable set), which adds OracleInvalidObjects to EXPECT, waits for it (up to 80 minutes, 4800 s) and raises the net timer to match. The scenario also asserts oracledb.index.unusable.count (1 for each of the two indexes) and no series of the group for another owner since the start.
# ALLOW: none. Nothing here runs a long call or holds a lock; any alert beyond the expected ones is reported as unexpected.
# Pre-flight lockout of the series (before any change): the run is refused when the user exists in PDB19 (a database read, authoritative), when a series of oracledb.object.invalid.count or oracledb.index.unusable.count of this instance has a sample in the last 10 minutes (last_over_time over 10m: the user is dropped by the revert and the CDB_ queries join CDB_USERS, so a series is gone one window after the drop; after_detect looks for other owners from the start of this run only, so both sides use the span of the check they belong to), when OracleUnusableIndex or OracleInvalidObjects is pending or firing, or when the timer or service unit of the net is loaded (a failed transient unit stays loaded until reset-failed).
# Guard: the shared pre-flight (pair healthy, receivers flowing), PDB19 READ WRITE, the lab user absent, the pair SYNCHRONIZED.
# Revert: from the shared exit trap (also on Ctrl-C and when the inject failed half way), idempotent, three attempts per step, a failing step is a FAILS entry and the next step still runs: kill the sessions of the lab user (there should be none), DROP USER CASCADE (only if it exists; the dependants, table and indexes go with it), wait until the user and its sessions are gone, stop the net timer (only when the drop and the wait succeeded: otherwise it stays armed and the run says so), pair healthy. Net on the VM side: a transient timer obenhub-invalid-net on ora-au-lab runs NET_AFTER seconds after the start (as the oracle user, OS authentication) the same drop, but with a single pass over the sessions and no waiting for them, and exits non-zero when the drop fails. If neither the revert nor the net can reach the database the user has to be dropped by hand; this path was not exercised.
# shellcheck disable=SC1091,SC2016,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# series_peak SELECTOR START END: highest value of the series in the window, or "none" (the same line as lib-long.sh, which this scenario does not source)
series_peak() { series_max "$1" "$2" "$3" | jq -r 'if . == null then "none" else .max end'; }

PDB=PDB19
OWNER=LAB_INV_OWNER
NET=obenhub-invalid-net
ROWS=5000
ALERTS_RE='Oracle(UnusableIndex|InvalidObjects)'
# INVALID_FIRE=1: also wait for the info alert (hold 1 hour) and keep the net timer longer
if [ "${INVALID_FIRE:-0}" = 1 ]; then
  EXPECT=("OracleUnusableIndex:$PRIMARY_SID" "OracleInvalidObjects:$PRIMARY_SID")
  DETECT_DEADLINE=4800
  DETECT_TIMEOUT=4800
  NET_AFTER=7800
else
  EXPECT=("OracleUnusableIndex:$PRIMARY_SID")
  DETECT_DEADLINE=1500
  DETECT_TIMEOUT=1500
  NET_AFTER=3000
fi
ALLOW=()
HOLD_AFTER_DETECT=0
# the alerts resolve when the series go stale: the last sample is up to 5 minutes before the drop and last_over_time reads 10 minutes
RESOLVE_TIMEOUT=1500

START_AT="" STOP_AT="" NET_TRIED="" USER_TRIED="" LAG_BEFORE="" LAG_DURING="" LAG_AFTER=""
ST0="" ST1="" ST2="" ST3="" ERR_CALL="" ERR_VIEW="" ERR_INSERT="" ERR_ERRORS=""
INV_PEAK=none UNU_PEAK=none OTHERS=none PENDING_SEEN=none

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

# pdb_try: SQL from stdin in PDB19 as sysdba like in_pdb, but errors do not stop the script (the injection provokes them on purpose); the container is echoed first so the caller can check the session
pdb_try() {
  { printf 'ALTER SESSION SET CONTAINER = %s;\nset serveroutput on\nSELECT '"'"'container='"'"' || sys_context('"'"'USERENV'"'"', '"'"'CON_NAME'"'"') FROM dual;\n' "$PDB"; cat; } \
    | ora_sh "$PRIMARY_SID" 'sqlplus -S -L / as sysdba <<EOF
set pagesize 0 feedback off heading off verify off trimspool on linesize 400
whenever sqlerror continue
$(cat)
EOF'
}
# states, "<type> <name> <status>" one per line: the objects and indexes of the lab user that matter
obj_rows() {
  in_pdb <<SQL | tr -d '\r' | sed 's/^ *//; s/ *$//' | grep -E '^(PROCEDURE|VIEW|INDEX) '
SELECT object_type || ' ' || object_name || ' ' || status FROM dba_objects WHERE owner = '$OWNER' AND object_type IN ('PROCEDURE', 'VIEW') UNION ALL SELECT 'INDEX ' || index_name || ' ' || status FROM dba_indexes WHERE owner = '$OWNER' ORDER BY 1;
SQL
}
oneline() { tr '\n' ';' | sed 's/;$//'; }
owner_count() { in_pdb <<<"SELECT COUNT(*) FROM dba_users WHERE username = '$OWNER';" | tr -d '[:space:]'; }
session_count() { in_pdb <<<"SELECT COUNT(*) FROM v\$session WHERE schemaname = '$OWNER';" | tr -d '[:space:]'; }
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
  [ "$(vm_query "(count(last_over_time({__name__=~\"oracledb.(object.invalid|index.unusable).count\",service.instance.id=\"$PRIMARY_SID\"}[10m])) or vector(0))")" = 0 ] 2>/dev/null \
    || { PRE_ERR="a series oracledb.object.invalid.count or oracledb.index.unusable.count of $PRIMARY_SID has a sample in the last 10 minutes (a previous run, or an invalid object or unusable index of someone else: not ours)"; return 1; }
  [ "$(vm_query "(count(ALERTS{alertname=~\"$ALERTS_RE\",alertstate=~\"pending|firing\"}) or vector(0))")" = 0 ] 2>/dev/null \
    || { PRE_ERR="one of the alerts $ALERTS_RE is already pending or firing"; return 1; }
  LAG_BEFORE=$(lag_pair)
  log "$PDB open READ WRITE, no $OWNER, no series of the group in 10 minutes; lag before (transport apply) $LAG_BEFORE"
}

inject() {
  local out
  NET_TRIED=1
  START_AT=$(date +%s)
  # the net first: it covers a half-made state
  rn "$PRIMARY_HOST" systemd-run --unit="$NET" --collect --quiet --on-active="$NET_AFTER" --uid=oracle \
    --setenv=ORACLE_SID="$PRIMARY_SID" --setenv=ORACLE_HOME="$(oracle_home)" --setenv=PATH="/usr/bin:/bin" --setenv=PDB="$PDB" --setenv=OWNER="$OWNER" \
    bash -c "$NET_SCRIPT" || { FAILS+=("systemd-run of the net timer $NET failed"); return 1; }
  USER_TRIED=1
  # without the quota the table is created (the segment is deferred) and the INSERT fails with ORA-01950 (m5.log)
  in_pdb >/dev/null <<SQL || { FAILS+=("creating $OWNER or its objects failed"); return 1; }
CREATE USER $OWNER NO AUTHENTICATION QUOTA 20M ON USERS;
ALTER SESSION SET CURRENT_SCHEMA = $OWNER;
CREATE TABLE items (id NUMBER NOT NULL, code VARCHAR2(20) NOT NULL, note VARCHAR2(40), extra NUMBER);
ALTER TABLE items ADD CONSTRAINT items_pk PRIMARY KEY (id);
CREATE INDEX items_code_ix ON items (code);
INSERT INTO items SELECT LEVEL, 'C' || LEVEL, 'n' || LEVEL, LEVEL FROM dual CONNECT BY LEVEL <= $ROWS;
COMMIT;
CREATE OR REPLACE PROCEDURE items_extra_sum AUTHID CURRENT_USER AS n NUMBER; BEGIN SELECT SUM(extra) INTO n FROM items; END;
/
CREATE OR REPLACE VIEW items_v AS SELECT id, code, extra FROM items;
ALTER SESSION SET CURRENT_SCHEMA = SYS;
SQL
  ST0=$(obj_rows | oneline)
  log "created $OWNER with ITEMS ($ROWS rows), ITEMS_PK, ITEMS_CODE_IX, ITEMS_EXTRA_SUM and ITEMS_V: ${ST0:-no rows read}"
  # the dependants lose their column: invalid at once; then one call and one select (each fails: Oracle tries to recompile and cannot) and the statuses again
  out=$(pdb_try <<SQL
ALTER TABLE $OWNER.items DROP COLUMN extra;
SELECT 'status1 ' || object_type || ' ' || object_name || ' ' || status FROM dba_objects WHERE owner = '$OWNER' AND object_type IN ('PROCEDURE', 'VIEW') ORDER BY 1;
EXEC $OWNER.items_extra_sum
SELECT COUNT(*) FROM $OWNER.items_v;
SELECT 'status2 ' || object_type || ' ' || object_name || ' ' || status FROM dba_objects WHERE owner = '$OWNER' AND object_type IN ('PROCEDURE', 'VIEW') ORDER BY 1;
SELECT 'errors ' || name || ' ' || REPLACE(text, CHR(10), ' ') FROM dba_errors WHERE owner = '$OWNER' ORDER BY name, sequence;
ALTER TABLE $OWNER.items MOVE;
SELECT 'indexes ' || index_name || ' ' || status FROM dba_indexes WHERE owner = '$OWNER' ORDER BY 1;
INSERT INTO $OWNER.items (id, code, note) VALUES (999999, 'NEW', 'x');
ROLLBACK;
SQL
  )
  grep -q "^container=$PDB" <<<"$out" || { FAILS+=("the injection session was not in $PDB: $(head -c 200 <<<"$out" | tr '\n' ' ')"); return 1; }
  ERR_CALL=$(grep -m1 -E 'PLS-00905|ORA-04063|ORA-06550' <<<"$out" | tr -d '\r' | cut -c1-120)
  ERR_VIEW=$(grep -m1 'ORA-04063' <<<"$out" | tr -d '\r' | cut -c1-120)
  ERR_INSERT=$(grep -m1 'ORA-01502' <<<"$out" | tr -d '\r' | cut -c1-160)
  ERR_ERRORS=$(grep -E '^errors ' <<<"$out" | tr -d '\r' | cut -c1-120 | oneline)
  ST1=$(grep -E '^status1 ' <<<"$out" | tr -d '\r' | sed 's/^status1 //' | oneline)
  ST2=$(grep -E '^status2 ' <<<"$out" | tr -d '\r' | sed 's/^status2 //' | oneline)
  ST3=$(obj_rows | oneline)
  log "after the injection: $ST3; call: ${ERR_CALL:-no error}; insert: ${ERR_INSERT:-no error}"
  [ "$ST3" = "INDEX ITEMS_CODE_IX UNUSABLE;INDEX ITEMS_PK UNUSABLE;PROCEDURE ITEMS_EXTRA_SUM INVALID;VIEW ITEMS_V INVALID" ] \
    || { FAILS+=("states after the injection are not two UNUSABLE indexes, an INVALID procedure and an INVALID view: $ST3"); return 1; }
  [ "$ST2" = "PROCEDURE ITEMS_EXTRA_SUM INVALID;VIEW ITEMS_V INVALID" ] || FAILS+=("the procedure or the view was recompiled by the call or the select: $ST2")
  [ -n "$ERR_INSERT" ] || FAILS+=("the INSERT into the table with the unusable unique index did not fail with ORA-01502")
  return 0
}

series_seen() { [ "$(vm_query "count(last_over_time($1{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\",oracledb.user.name=\"$OWNER\",$2=\"$3\"}[10m]))")" = 1 ]; }
after_detect() {
  local rc=0 base=${START_AT:-0} v now
  now=$(date +%s)
  series_seen oracledb.index.unusable.count oracledb.index.name ITEMS_PK || { FAILS+=("no oracledb.index.unusable.count series for $OWNER.ITEMS_PK"); rc=1; }
  series_seen oracledb.index.unusable.count oracledb.index.name ITEMS_CODE_IX || { FAILS+=("no oracledb.index.unusable.count series for $OWNER.ITEMS_CODE_IX"); rc=1; }
  series_seen oracledb.object.invalid.count oracledb.object.type PROCEDURE || { FAILS+=("no oracledb.object.invalid.count series for $OWNER PROCEDURE"); rc=1; }
  series_seen oracledb.object.invalid.count oracledb.object.type VIEW || { FAILS+=("no oracledb.object.invalid.count series for $OWNER VIEW"); rc=1; }
  UNU_PEAK=$(series_peak "oracledb.index.unusable.count{service.instance.id=\"$PRIMARY_SID\",oracledb.user.name=\"$OWNER\"}" "$base" "$now") || UNU_PEAK=none
  INV_PEAK=$(series_peak "oracledb.object.invalid.count{service.instance.id=\"$PRIMARY_SID\",oracledb.user.name=\"$OWNER\"}" "$base" "$now") || INV_PEAK=none
  [ "$UNU_PEAK" = 1 ] || { FAILS+=("oracledb.index.unusable.count peaked at '$UNU_PEAK', not 1"); rc=1; }
  [ "$INV_PEAK" = 1 ] || { FAILS+=("oracledb.object.invalid.count peaked at '$INV_PEAK', not 1"); rc=1; }
  # series of the group of any other owner since the start of this run (the pre-flight covered the 10 minutes before it)
  v=$(vm_query "count(last_over_time({__name__=~\"oracledb.(object.invalid|index.unusable).count\",service.instance.id=\"$PRIMARY_SID\",oracledb.user.name!=\"$OWNER\"}[$((now - base + 60))s])) or vector(0)")
  OTHERS=${v:-none}
  [ "$OTHERS" = 0 ] || { FAILS+=("oracledb.object.invalid.count or oracledb.index.unusable.count has series of other owners since the start ($OTHERS): not ours, the lab expects none"); rc=1; }
  # the info alert holds one hour: without INVALID_FIRE it must be pending for the owner (vmalert's own ALERTS series), firing is for the unit tests and the long run
  v=$(vm_query "count(last_over_time(ALERTS{alertname=\"OracleInvalidObjects\",alertstate=~\"pending|firing\",oracledb.user.name=\"$OWNER\"}[10m]))")
  PENDING_SEEN=${v:-none}
  [ "$PENDING_SEEN" -ge 1 ] 2>/dev/null || { FAILS+=("OracleInvalidObjects is not pending or firing for $OWNER ($PENDING_SEEN)"); rc=1; }
  LAG_DURING=$(lag_pair)
  return "$rc"
}

revert() {
  local rc=0
  [ -n "$NET_TRIED" ] || return 0
  STOP_AT=$(date +%s)
  if [ -n "$USER_TRIED" ]; then
    retry drop_all || { FAILS+=("dropping $OWNER in $PDB failed three times"); rc=1; }
    wait_until 60 "lab user and its sessions gone" gone || { FAILS+=("$OWNER or a session of it remains in $PDB 60 s after the drop"); rc=1; }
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
  local a=${START_AT:-} b=${STOP_AT:-} iv ix hb hbs err
  [ -n "$a" ] && [ -n "$b" ] || return 0
  iv=$(series_stats "oracledb.object.invalid.count{service.instance.id=\"$PRIMARY_SID\",oracledb.user.name=\"$OWNER\"}" "$a" "$b" 300) || iv=null
  ix=$(series_stats "oracledb.index.unusable.count{service.instance.id=\"$PRIMARY_SID\",oracledb.user.name=\"$OWNER\"}" "$a" "$b" 300) || ix=null
  hb=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 15) || hb=null
  hbs=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$STANDBY_SID\"}" "$a" "$b" 15) || hbs=null
  err=$(collector_errors "$START_AT" "$b") || err=null
  EXTRA_JSON=$(jq -n -c --argjson s0 "$START_AT" --argjson b "$b" --argjson iv "${iv:-null}" --argjson ix "${ix:-null}" \
    --arg ipeak "$INV_PEAK" --arg upeak "$UNU_PEAK" --arg others "$OTHERS" --arg pend "$PENDING_SEEN" \
    --argjson hb "${hb:-null}" --argjson hbs "${hbs:-null}" --argjson err "${err:-null}" --arg pdb "$PDB" --arg owner "$OWNER" --argjson rows "$ROWS" \
    --arg st0 "$ST0" --arg st1 "$ST1" --arg st2 "$ST2" --arg st3 "$ST3" --arg ecall "$ERR_CALL" --arg eview "$ERR_VIEW" --arg einsert "$ERR_INSERT" --arg eerrors "$ERR_ERRORS" \
    --argjson fire "${INVALID_FIRE:-0}" --arg l0 "$LAG_BEFORE" --arg l1 "$LAG_DURING" --arg l2 "$LAG_AFTER" \
    '{pdb: $pdb, owner: $owner, rows: $rows, start_epoch: $s0, stop_epoch: $b, held_s: ($b - $s0), invalid_fire_waited: ($fire == 1),
      states: {after_create: $st0, after_drop_column: $st1, after_call_and_select: $st2, after_move: $st3},
      oracle_errors: {call: $ecall, view: $eview, insert_unique_unusable: $einsert, dba_errors: $eerrors},
      oracledb_receiver: {invalid_peak: $ipeak, unusable_peak: $upeak, other_owner_series: $others, invalid_objects_alert_pending_series: $pend,
        invalid_series: $iv, unusable_series: $ix},
      heartbeat_primary: $hb, heartbeat_standby: $hbs, collector_log: $err,
      lag_transport_apply_s: {before: $l0, during: $l1, after_stop: $l2}}')
  log "extra: $EXTRA_JSON"
}
run_scenario invalid-objects-unusable-index
