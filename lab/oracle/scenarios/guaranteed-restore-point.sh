#!/usr/bin/env bash
# Scenario guaranteed-restore-point (ADR 0010 tier 3, group 4): on the CDB19 primary on ora-au-lab a guaranteed restore point of the whole CDB (CREATE RESTORE POINT LAB_GRP_<time> GUARANTEE FLASHBACK DATABASE, created in the root, V$RESTORE_POINT CON_ID 0, container label CDB) and a schema-only user (CREATE USER ... NO AUTHENTICATION, quota on USERS, never logged in as; SYS creates its objects through ALTER SESSION SET CURRENT_SCHEMA) with a table of 400000 rows in PDB19 that is created BEFORE the restore point and then updated in one statement, so the flashback logs grow (a bounded 50 MB table: the trial of 2026-12-14 measured STORAGE_SIZE 200 MB at the creation and 400 MB after the updates, recovery area use +190 MB per 200 MB step, obenhub-runs/t3g4/m1b.log). Expected from the receiver (queries.yaml, read every 15 seconds): oracledb.restore_point.guaranteed.count 1, .oldest_age growing and .storage above 0 for container CDB on CDB19 and nothing else: the standby holds the replicated restore point LAB_GRP_<time>_PRIMARY, which is a normal one (GUARANTEE_FLASHBACK_DATABASE NO, Data Guard Concepts 10.7, measured m1b.log), so the standby has no series; the scenario reads it, changes nothing on it, on CDB19B or on CDB26, and no parameter. Flashback Database is not switched (FLASHBACK_ON is YES on both databases of the pair, read 2026-12-14).
# Expectation, derived from packs/oracledb-dg/rules.yml and the lab limit in lab/oracle/mon/vmalert/inventory.yml: OracleGuaranteedRestorePointOld (warning) is true once the oldest age is over the lab limit of 120 s (the production default is 86400 s) and fires after its 10 minute hold. The suite cannot hold a restore point for a day, so the lab limit is the stand-in: suite mode takes the series as its detection (inject() waits up to DETECT_WAIT seconds until the three series have the expected values and sets the detection time to the first moment they were read back: the run's seconds_to_detect is the time to the series, extra.detect_kind says "series"), asserts in after_detect that the age grows, that the rule is PENDING for the container exactly once (vmalert's own ALERTS series, as stale-statistics did) and not firing, that the standby has no series, and then reverts before the hold ends. The hold itself is pinned by the unit tests (packs/oracledb-dg/tests/guaranteed-restore-point.yml). GRP_FIRE=1 waits for the delivered alert instead (age 120 s + hold 600 s + evaluation and delivery, about 15 minutes, DETECT_DEADLINE 1500 s) and for its resolution after the revert. In suite mode EXPECT is empty and ALLOW is empty: any alert is reported as unexpected. The suite grows by about 5 minutes in suite mode (measured in the trials of 2026-12-14, logs trial1.log and trial2.log of obenhub-runs/t3g4: the series were read back 44.3 s and 52.5 s after the start, trial 2 ran 17:56:03 to 18:01:29, the pending state ended 308 s and 103 s after the drop), and by about 17 minutes with GRP_FIRE=1 (an estimate from 120 s + 600 s + delivery, not run). In the extra JSON detect_kind is series, or alert with GRP_FIRE=1 (run_scenario then sets the detection time to the delivered alert), and age_peak is the peak read before the pending wait of after_detect.
# Pre-flight refusals (all before any change): the pair is not healthy and SYNCHRONIZED; PDB19 is not READ WRITE; a restore point of any kind exists on the primary or the standby (a replicated one counts: its primary is not ours); the user exists in PDB19; the net timer or service unit is loaded (a failed transient unit stays loaded until reset-failed); a series of the three metrics of CDB19 or CDB19_STBY has a sample in the last 10 minutes; OracleGuaranteedRestorePointOld is pending or firing; the recovery area of the primary has less than FRA_MARGIN_MB MB free (limit minus used, reclaimable space not counted) or the standby's unreclaimable use is above 70 percent. The margin is 4096 MB: the run tied up 400 MB of the area for a 50 MB table updated three times (m1b.log), the primary had 7409 MB free by that count on 2026-12-14 (p1-primary.log) and 8409 MB with reclaimable space, so one run fits many times over. Repeated runs: each run left about 390 MB of flashback logs that stayed after the drop (trials 1 and 2: 12650 -> 13217 -> 13607 MB used, files 7 -> 8 -> 9), which Oracle should release only when they age out of the 24 hour retention target (inferred, not measured to the end); after trial 2 the primary had 6873 MB free by the pre-flight's count, so about the 7th run within a day refuses itself ((6873 - 4096) / 390 = 7.1), fail-closed, and the pre-flight message says what was read.
# Revert: from the shared exit trap (also on Ctrl-C and when the inject failed half way), idempotent, three attempts per step, a failing step is a FAILS entry and the next step still runs: DROP RESTORE POINT (only when it exists), kill the sessions of the lab user and DROP USER CASCADE (only if it exists), wait until no restore point of ours and no user remain, record the recovery area and the flashback log files after the drops (not asserted: with FLASHBACK_ON YES the logs stay until they age out of the retention target, trial 1 of 2026-12-14 left 8 files and the same use 5 minutes after the drop, while the manual trial dropped 4 files at once, m1d.log), stop the net timer (only when the drops succeeded: otherwise it stays armed and the run says so), pair healthy, then wait until the pending state of the rule has ended. Net on the VM side: a transient timer obenhub-grp-net on ora-au-lab runs NET_AFTER seconds after the start (as the oracle user, OS authentication) the same two drops, a single pass over the sessions and no waiting, and exits non-zero when a drop fails. If neither the revert nor the net can reach the database, DROP RESTORE POINT LAB_GRP_<time> and DROP USER LAB_GRP_OWNER CASCADE have to be run by hand; this path was not exercised.
# shellcheck disable=SC1091,SC2016,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# series_peak SELECTOR START END: highest value of the series in the window, or "none" (the same line as lib-long.sh, which this scenario does not source)
series_peak() { series_max "$1" "$2" "$3" | jq -r 'if . == null then "none" else .max end'; }

PDB=PDB19
OWNER=LAB_GRP_OWNER
GRP=LAB_GRP_$(date -u +%m%d%H%M%S)
CONT=CDB
NET=obenhub-grp-net
ROWS=400000
ALERT=OracleGuaranteedRestorePointOld
FRA_MARGIN_MB=4096
STBY_USED_MAX=70
HOLD_AFTER_DETECT=0
# GRP_FIRE (0 or 1, validated in the pre-flight); 1: also wait for the delivered alert (limit 120 s + hold 10 minutes) and its resolution
if [ "${GRP_FIRE:-0}" = 1 ]; then
  EXPECT=("OracleGuaranteedRestorePointOld:$PRIMARY_SID")
  DETECT_DEADLINE=1500
  DETECT_TIMEOUT=1500
else
  EXPECT=()
fi
ALLOW=()
# the series is read every 15 seconds: the first sample is at most 15 seconds after the creation, plus the batching of the Collector
DETECT_WAIT=300
PENDING_WAIT=300
NET_AFTER=3000
# the pending state ends with the series: one minute of window after the last sample
RESOLVE_TIMEOUT=600

START_AT="" STOP_AT="" NET_TRIED="" USER_TRIED="" GRP_TRIED="" LAG_BEFORE="" LAG_DURING="" LAG_AFTER="" DETECT_AT=""
FRA0="" FRA1="" FRA2="" RP1="" RP2="" STBY1="" STBY2="" GONE_AFTER="" RELEASE_S="" FB0="" FBP="" AGE1="" AGE2=""
COUNT_PEAK=none AGE_PEAK=none STORAGE_PEAK=none OTHERS=none STANDBY_SERIES=none PENDING_N=none

# the net, run as oracle by the timer unit (env: ORACLE_*, PDB, OWNER, GRP): drop the restore point and the user if they still exist; the two drops are independent: the exit code starts at 3 and each block clears its bit only when it ran to the end (1 restore point, 2 user), so a block that failed or did not even compile leaves its bit set and a failed first drop does not skip the second; 4 means the switch to the PDB failed (the restore point bit is then lost, the user drop skipped). The rendered script ran once against ora-au-lab on 2026-12-14 with names that do not exist (exit 0; net-dryrun.log); the timer itself never fired in a trial
read -r -d '' NET_SCRIPT <<'NET_EOF'
export PATH="$ORACLE_HOME/bin:$PATH"
sqlplus -s -L '/ as sysdba' <<SQL
whenever sqlerror continue
variable rc number
exec :rc := 3
BEGIN
  FOR r IN (SELECT 1 FROM v\$restore_point WHERE name = '$GRP') LOOP EXECUTE IMMEDIATE 'DROP RESTORE POINT $GRP'; END LOOP;
  :rc := :rc - 1;
EXCEPTION WHEN OTHERS THEN NULL;
END;
/
whenever sqlerror exit 4
alter session set container=$PDB;
whenever sqlerror continue
BEGIN
  FOR x IN (SELECT sid, serial# FROM v\$session WHERE schemaname = '$OWNER') LOOP
    BEGIN EXECUTE IMMEDIATE 'ALTER SYSTEM KILL SESSION ''' || x.sid || ',' || x.serial# || ''' IMMEDIATE'; EXCEPTION WHEN OTHERS THEN NULL; END;
  END LOOP;
  FOR u IN (SELECT 1 FROM dba_users WHERE username = '$OWNER') LOOP EXECUTE IMMEDIATE 'DROP USER $OWNER CASCADE'; END LOOP;
  :rc := :rc - 2;
EXCEPTION WHEN OTHERS THEN NULL;
END;
/
exit :rc
SQL
NET_EOF
oracle_home() { rn "$PRIMARY_HOST" awk -F: -v s="$PRIMARY_SID" '$1==s {print $2}' /etc/oratab; }

owner_count() { in_pdb <<<"SELECT COUNT(*) FROM dba_users WHERE username = '$OWNER';" | tr -d '[:space:]'; }
session_count() { in_pdb <<<"SELECT COUNT(*) FROM v\$session WHERE schemaname = '$OWNER';" | tr -d '[:space:]'; }
# restore points of the primary (root view: every container) and of the standby
rp_total() { ora_sql "$PRIMARY_SID" <<<'SELECT COUNT(*) FROM v$restore_point;' | tr -d '[:space:]'; }
rp_ours() { ora_sql "$PRIMARY_SID" <<<"SELECT COUNT(*) FROM v\$restore_point WHERE name = '$GRP';" | tr -d '[:space:]'; }
rp_standby_total() { ora_sql "$STANDBY_SID" <<<'SELECT COUNT(*) FROM v$restore_point;' | tr -d '[:space:]'; }
# "<count> guaranteed, storage <MB> MB, oldest age <s> s" of the primary's guaranteed restore points
rp_state() {
  ora_sql "$PRIMARY_SID" <<<"SELECT COUNT(*) || ' guaranteed, storage ' || ROUND(NVL(SUM(storage_size), 0) / 1048576) || ' MB, oldest age ' || NVL(MAX(ROUND((CAST(SYSTIMESTAMP AS DATE) - CAST(time AS DATE)) * 86400)), 0) || ' s' FROM v\$restore_point WHERE guarantee_flashback_database = 'YES';" | tr -d '\r' | sed 's/^ *//; s/ *$//'
}
# the standby's view of the restore point: "<name>:<guarantee>:<storage MB>:<replicated>" one per row, or "none"
stby_rp() {
  local r; r=$(ora_sql "$STANDBY_SID" <<<"SELECT name || ':' || guarantee_flashback_database || ':' || ROUND(storage_size / 1048576) || ':' || replicated FROM v\$restore_point ORDER BY time;" | tr -d '\r' | sed 's/^ *//; s/ *$//' | { grep . || true; } | paste -sd ';' -) || return 1; echo "${r:-none}"
}
# "<limit MB> <used MB> <reclaimable MB>" of the recovery area of a database
fra_mb() { ora_sql "$1" <<<'SELECT ROUND(space_limit / 1048576) || '"' '"' || ROUND(space_used / 1048576) || '"' '"' || ROUND(space_reclaimable / 1048576) FROM v$recovery_file_dest;' | tr -d '\r' | sed 's/^ *//; s/ *$//'; }
# fra_ok SID: FRA_RAW = "<limit> <used> <reclaimable>" in MB, true only when all three are non-negative integers and the limit is above 0 (an ORA- error, an empty recovery area or a null column would otherwise stop the pre-flight arithmetic)
fra_ok() { FRA_RAW=$(fra_mb "$1") || return 1; [[ $FRA_RAW =~ ^[0-9]+\ [0-9]+\ [0-9]+$ ]] && [ "${FRA_RAW%% *}" -gt 0 ]; }
fb_files() { ora_sql "$PRIMARY_SID" <<<'SELECT COUNT(*) FROM v$flashback_database_logfile;' | tr -d '[:space:]'; }
# "<files> files, <fra limit/used/reclaimable MB>" of the primary, for the extra JSON
fra_state() { echo "$(fb_files) flashback log files, recovery area MB limit/used/reclaimable $(fra_mb "$PRIMARY_SID" | tr ' ' '/')"; }

# net state, "<timer> <service>" load states; a transient unit that fired and failed stays loaded until reset-failed
net_state() { rn "$PRIMARY_HOST" systemctl show -p LoadState --value "$NET.timer" "$NET.service" | tr -s '\n' ' ' | sed 's/ *$//'; }
net_stop() {
  rn "$PRIMARY_HOST" systemctl stop "$NET.timer" "$NET.service" >/dev/null 2>&1
  rn "$PRIMARY_HOST" systemctl reset-failed "$NET.timer" "$NET.service" >/dev/null 2>&1
  [ "$(net_state)" = "not-found not-found" ]
}
gone() { [ "$(owner_count)" = 0 ] && [ "$(session_count)" = 0 ] && [ "$(rp_ours)" = 0 ]; }

# drop_rp: DROP RESTORE POINT when it exists (root)
drop_rp() {
  local out
  out=$(ora_sql "$PRIMARY_SID" <<SQL
BEGIN
  FOR r IN (SELECT 1 FROM v\$restore_point WHERE name = '$GRP') LOOP EXECUTE IMMEDIATE 'DROP RESTORE POINT $GRP'; END LOOP;
END;
/
SQL
  ) || { log "drop_rp: $(grep -m1 -E 'ORA-|SP2-' <<<"$out")"; return 1; }
  ! grep -q -E 'ORA-|SP2-' <<<"$out" || { log "drop_rp: $(grep -m1 -E 'ORA-|SP2-' <<<"$out")"; return 1; }
}
# drop_user: kill the sessions of the user (none expected), then drop it; one block
drop_user() {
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
  ) || { log "drop_user: $(grep -m1 -E 'ORA-|SP2-' <<<"$out")"; return 1; }
  ! grep -q -E 'ORA-|SP2-' <<<"$out" || { log "drop_user: $(grep -m1 -E 'ORA-|SP2-' <<<"$out")"; return 1; }
}

eval "$(declare -f lab_precondition | sed '1s/^lab_precondition/base_pre/')"
lab_precondition() {
  local s lim used recl n
  base_pre || return 1
  case "${GRP_FIRE:-0}" in 0 | 1) ;; *) PRE_ERR="GRP_FIRE must be 0 or 1, not '${GRP_FIRE}'"; return 1 ;; esac
  s=$(ora_sql "$PRIMARY_SID" <<<"SELECT open_mode FROM v\$containers WHERE name = '$PDB';" | tr -d '\r') || { PRE_ERR="cannot read $PDB of $PRIMARY_SID"; return 1; }
  [ "$s" = 'READ WRITE' ] || { PRE_ERR="$PDB on $PRIMARY_SID is '$s', not READ WRITE"; return 1; }
  n=$(rp_total) || { PRE_ERR="cannot read V\$RESTORE_POINT of $PRIMARY_SID"; return 1; }
  [ "$n" = 0 ] || { PRE_ERR="$n restore point(s) exist on $PRIMARY_SID: not ours, not touched"; return 1; }
  n=$(rp_standby_total) || { PRE_ERR="cannot read V\$RESTORE_POINT of $STANDBY_SID"; return 1; }
  [ "$n" = 0 ] || { PRE_ERR="$n restore point(s) exist on $STANDBY_SID (a replicated one means one exists on the primary): not ours, not touched"; return 1; }
  s=$(owner_count) || { PRE_ERR="cannot read DBA_USERS of $PDB"; return 1; }
  [ "$s" = 0 ] || { PRE_ERR="the user $OWNER already exists in $PDB: not ours, not touched"; return 1; }
  s=$(net_state)
  [ "$s" = "not-found not-found" ] || { PRE_ERR="the unit $NET.timer or $NET.service already exists on $PRIMARY_HOST (load states '$s'; stop it and reset-failed first)"; return 1; }
  sync_ok || { PRE_ERR="the pair is not SYNCHRONIZED (protection level and fast-start failover status)"; return 1; }
  [ "$(vm_query "count(last_over_time(oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}[2m]))")" -ge 1 ] 2>/dev/null \
    || { PRE_ERR="the receiver reports no heartbeat for $PRIMARY_SID"; return 1; }
  [ "$(vm_query "(count(last_over_time({__name__=~\"oracledb.restore_point.guaranteed.(count|oldest_age|storage)\",service.instance.id=~\"$PRIMARY_SID|$STANDBY_SID\"}[10m])) or vector(0))")" = 0 ] 2>/dev/null \
    || { PRE_ERR="a series oracledb.restore_point.guaranteed.* has a sample in the last 10 minutes (a previous run, or a guaranteed restore point of someone else: not ours)"; return 1; }
  [ "$(vm_query "(count(ALERTS{alertname=\"$ALERT\",alertstate=~\"pending|firing\"}) or vector(0))")" = 0 ] 2>/dev/null \
    || { PRE_ERR="the alert $ALERT is already pending or firing"; return 1; }
  fra_ok "$PRIMARY_SID" || { PRE_ERR="cannot read V\$RECOVERY_FILE_DEST of $PRIMARY_SID (three non-negative integers and a limit above 0 expected, got '$FRA_RAW')"; return 1; }
  read -r lim used recl <<<"$FRA_RAW"
  [ $((lim - used)) -ge "$FRA_MARGIN_MB" ] || { PRE_ERR="the recovery area of $PRIMARY_SID has $((lim - used)) MB free (limit $lim, used $used, reclaimable $recl) and the margin is $FRA_MARGIN_MB MB"; return 1; }
  fra_ok "$STANDBY_SID" || { PRE_ERR="cannot read V\$RECOVERY_FILE_DEST of $STANDBY_SID (three non-negative integers and a limit above 0 expected, got '$FRA_RAW')"; return 1; }
  read -r lim used recl <<<"$FRA_RAW"
  [ $(((used - recl) * 100 / lim)) -lt "$STBY_USED_MAX" ] || { PRE_ERR="the recovery area of $STANDBY_SID is $(((used - recl) * 100 / lim)) percent used without reclaimable space (limit $lim, used $used, reclaimable $recl), the limit is $STBY_USED_MAX percent"; return 1; }
  FB0=$(fb_files)
  FRA0=$(fra_state)
  LAG_BEFORE=$(lag_pair)
  log "$PDB open READ WRITE, no restore point on either database, no $OWNER, no series of the group in 10 minutes; $FRA0; lag before (transport apply) $LAG_BEFORE"
}

inject() {
  local out t0 now a b c
  OH=$(oracle_home) && [ -n "$OH" ] || { FAILS+=("cannot resolve ORACLE_HOME of $PRIMARY_SID from /etc/oratab on $PRIMARY_HOST: nothing created"); return 1; }
  NET_TRIED=1
  START_AT=$(date +%s)
  # the net first: it covers a half-made state
  rn "$PRIMARY_HOST" systemd-run --unit="$NET" --collect --quiet --on-active="$NET_AFTER" --uid=oracle \
    --setenv=ORACLE_SID="$PRIMARY_SID" --setenv=ORACLE_HOME="$OH" --setenv=PATH="/usr/bin:/bin" --setenv=PDB="$PDB" --setenv=OWNER="$OWNER" --setenv=GRP="$GRP" \
    bash -c "$NET_SCRIPT" || { FAILS+=("systemd-run of the net timer $NET failed"); return 1; }
  USER_TRIED=1
  # the table exists before the restore point: its blocks are then changed after it (the flashback logs hold the old images)
  in_pdb >/dev/null <<SQL || { FAILS+=("creating $OWNER or its table failed"); return 1; }
CREATE USER $OWNER NO AUTHENTICATION QUOTA 400M ON USERS;
ALTER SESSION SET CURRENT_SCHEMA = $OWNER;
CREATE TABLE t AS SELECT LEVEL AS id, RPAD('x', 100, 'x') AS v FROM dual CONNECT BY LEVEL <= $ROWS;
SQL
  GRP_TRIED=1
  out=$(ora_sql "$PRIMARY_SID" <<<"CREATE RESTORE POINT $GRP GUARANTEE FLASHBACK DATABASE;") || { FAILS+=("CREATE RESTORE POINT $GRP failed: $(grep -m1 -E 'ORA-|SP2-' <<<"$out")"); return 1; }
  ! grep -q -E 'ORA-|SP2-' <<<"$out" || { FAILS+=("CREATE RESTORE POINT $GRP failed: $(grep -m1 -E 'ORA-|SP2-' <<<"$out")"); return 1; }
  RP1=$(rp_state)
  log "created the restore point $GRP and $OWNER.T ($ROWS rows): $RP1"
  # the changes: every row of the table, one statement; the blocks are logged once after the restore point
  out=$(in_pdb <<SQL
UPDATE $OWNER.t SET v = RPAD('y', 100, 'y');
COMMIT;
SQL
  ) || { FAILS+=("updating the rows of $OWNER.T failed"); return 1; }
  ! grep -q -E 'ORA-|SP2-' <<<"$out" || { FAILS+=("updating the rows of $OWNER.T: $(grep -m1 -E 'ORA-|SP2-' <<<"$out")"); return 1; }
  RP2=$(rp_state)
  FRA1=$(fra_state)
  log "after the update: $RP2; $FRA1"
  # detection = the three series with the expected values (the receiver reads every 15 seconds)
  t0=$(date +%s)
  while :; do
    a=$(vm_query "max(last_over_time(oracledb.restore_point.guaranteed.count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$CONT\"}[1m]))")
    b=$(vm_query "max(last_over_time(oracledb.restore_point.guaranteed.oldest_age{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$CONT\"}[1m]))")
    c=$(vm_query "max(last_over_time(oracledb.restore_point.guaranteed.storage{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$CONT\"}[1m]))")
    [ "$a" = 1 ] && [ -n "$b" ] && [ "${c:-0}" -gt 0 ] 2>/dev/null && break
    now=$(date +%s)
    if [ $((now - t0)) -ge "$DETECT_WAIT" ]; then
      FAILS+=("the series did not reach count 1, an age and a storage above 0 within ${DETECT_WAIT}s (read '$a' '$b' '$c')")
      return 1
    fi
    sleep 5
  done
  AGE1=$b
  T_DETECT=$(now_ts)
  S_DETECT=$(secs "$T_INJECT" "$T_DETECT")
  DETECT_AT=$T_DETECT
  log "the three series are read back (count $a, age ${b}s, storage $c bytes) ${S_DETECT}s after the injection"
  return 0
}

after_detect() {
  local rc=0 base=${START_AT:-0} v now i
  # the age grows: a second reading at least 30 s after the first
  sleep 30
  AGE2=$(vm_query "max(last_over_time(oracledb.restore_point.guaranteed.oldest_age{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$CONT\"}[1m]))")
  { [ -n "$AGE2" ] && [ -n "$AGE1" ] && awk -v a="$AGE1" -v b="$AGE2" 'BEGIN{exit !(b >= a + 25)}'; } \
    || { FAILS+=("the age of the oldest guaranteed restore point did not grow: $AGE1 s then ${AGE2:-none} s 30 s later"); rc=1; }
  now=$(date +%s)
  COUNT_PEAK=$(series_peak "oracledb.restore_point.guaranteed.count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$CONT\"}" "$base" "$now") || COUNT_PEAK=none
  AGE_PEAK=$(series_peak "oracledb.restore_point.guaranteed.oldest_age{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$CONT\"}" "$base" "$now") || AGE_PEAK=none
  STORAGE_PEAK=$(series_peak "oracledb.restore_point.guaranteed.storage{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$CONT\"}" "$base" "$now") || STORAGE_PEAK=none
  [ "$COUNT_PEAK" = 1 ] || { FAILS+=("oracledb.restore_point.guaranteed.count peaked at '$COUNT_PEAK', not 1"); rc=1; }
  { [ "$STORAGE_PEAK" != none ] && [ "$STORAGE_PEAK" -gt 0 ]; } 2>/dev/null || { FAILS+=("oracledb.restore_point.guaranteed.storage peaked at '$STORAGE_PEAK', not above 0"); rc=1; }
  # series of the group for any other container of the primary since the start (the pre-flight covered the 10 minutes before it)
  v=$(vm_query "count(last_over_time({__name__=~\"oracledb.restore_point.guaranteed.(count|oldest_age|storage)\",service.instance.id=\"$PRIMARY_SID\",oracledb.container.name!=\"$CONT\"}[$((now - base + 60))s])) or vector(0)")
  OTHERS=${v:-none}
  [ "$OTHERS" = 0 ] || { FAILS+=("a series oracledb.restore_point.guaranteed.* of $PRIMARY_SID has another container than $CONT since the start ($OTHERS)"); rc=1; }
  # the standby holds the replicated restore point, a normal one: no series of the group from it
  STBY1=$(stby_rp)
  v=$(vm_query "count(last_over_time({__name__=~\"oracledb.restore_point.guaranteed.(count|oldest_age|storage)\",service.instance.id=\"$STANDBY_SID\"}[$((now - base + 60))s])) or vector(0)")
  STANDBY_SERIES=${v:-none}
  [ "$STANDBY_SERIES" = 0 ] || { FAILS+=("the standby $STANDBY_SID has series oracledb.restore_point.guaranteed.* ($STANDBY_SERIES): its restore point is a replicated normal one"); rc=1; }
  case "$STBY1" in "${GRP}_PRIMARY:NO:0:YES") ;; *) FAILS+=("the standby shows '$STBY1', expected ${GRP}_PRIMARY:NO:0:YES (a replicated normal restore point)"); rc=1 ;; esac
  # the rule: PENDING for the container once the age is over the lab limit (120 s), exactly once, never firing before the hold (suite mode)
  for i in $(seq 1 $((PENDING_WAIT / 10))); do
    v=$(vm_query "count(last_over_time(ALERTS{alertname=\"$ALERT\",alertstate=~\"pending|firing\",oracledb.container.name=\"$CONT\"}[1m]))")
    [ "$v" = 1 ] && break
    sleep 10
  done
  PENDING_N=${v:-none}
  [ "$PENDING_N" = 1 ] || { FAILS+=("$ALERT is not pending or firing exactly once for container $CONT ($PENDING_N)"); rc=1; }
  if [ "${GRP_FIRE:-0}" != 1 ]; then
    v=$(vm_query "count(ALERTS{alertname=\"$ALERT\",alertstate=\"firing\"}) or vector(0)")
    [ "$v" = 0 ] || { FAILS+=("$ALERT is firing minutes into a 10 minute hold ($v)"); rc=1; }
  fi
  FBP=$(fb_files)
  FRA2=$(fra_state)
  LAG_DURING=$(lag_pair)
  return "$rc"
}

pending_gone() { [ "$(vm_query "(count(ALERTS{alertname=\"$ALERT\",alertstate=~\"pending|firing\",oracledb.container.name=\"$CONT\"}) or vector(0))")" = 0 ]; }
revert() {
  local rc=0 dropped="" t_drop
  [ -n "$NET_TRIED" ] || return 0
  STOP_AT=$(date +%s)
  if [ -n "$GRP_TRIED" ]; then
    retry drop_rp || { FAILS+=("dropping the restore point $GRP failed three times"); rc=1; }
    t_drop=$(date +%s)
  fi
  if [ -n "$USER_TRIED" ]; then
    retry drop_user || { FAILS+=("dropping $OWNER in $PDB failed three times"); rc=1; }
  fi
  wait_until 60 "lab user, its sessions and the restore point gone" gone || { FAILS+=("$OWNER, a session of it or the restore point $GRP remains 60 s after the drops"); rc=1; }
  [ "$rc" != 0 ] || dropped=1
  if [ "$rc" = 0 ]; then
    retry net_stop || { FAILS+=("stopping the net timer $NET failed three times (it drops the restore point and the user itself $NET_AFTER s after the start)"); rc=1; }
  else
    FAILS+=("the net timer $NET is left armed: a drop did not succeed, it retries it $NET_AFTER s after the start")
  fi
  wait_until 300 "pair healthy" healthy_pair || { FAILS+=("pair not healthy after the drops"); rc=1; }
  LAG_AFTER=$(lag_pair)
  FRA2=${FRA2:-}
  STBY2=$(stby_rp) || STBY2=""
  # the series ends one collection after the drop and the pending state one minute after the last sample;
  # not after a failed drop: the series stays, the wait could only time out, and the failure is already recorded
  if [ -n "$dropped" ]; then
    if wait_until "$RESOLVE_TIMEOUT" "pending state of $ALERT for $CONT ended" pending_gone; then
      GONE_AFTER=$(($(date +%s) - STOP_AT))
    else
      FAILS+=("$ALERT is still pending or firing for $CONT ${RESOLVE_TIMEOUT}s after the drop")
      rc=1
    fi
    FRA2="${FRA2:+$FRA2; }after the drops: $(fra_state)"
  fi
  return "$rc"
}

extra_checks() {
  local a=${START_AT:-} b=${STOP_AT:-} sc sa ss hb hbs err
  [ -n "$a" ] && [ -n "$b" ] || return 0
  sc=$(series_stats "oracledb.restore_point.guaranteed.count{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 15) || sc=null
  sa=$(series_stats "oracledb.restore_point.guaranteed.oldest_age{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 15) || sa=null
  ss=$(series_stats "oracledb.restore_point.guaranteed.storage{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 15) || ss=null
  hb=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 15) || hb=null
  hbs=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$STANDBY_SID\"}" "$a" "$b" 15) || hbs=null
  err=$(collector_errors "$START_AT" "$b") || err=null
  EXTRA_JSON=$(jq -n -c --argjson s0 "$START_AT" --argjson b "$b" --argjson sc "${sc:-null}" --argjson sa "${sa:-null}" --argjson ss "${ss:-null}" \
    --arg cpeak "$COUNT_PEAK" --arg apeak "$AGE_PEAK" --arg speak "$STORAGE_PEAK" --arg others "$OTHERS" --arg stby "$STANDBY_SERIES" --arg pend "$PENDING_N" \
    --argjson hb "${hb:-null}" --argjson hbs "${hbs:-null}" --argjson err "${err:-null}" --arg pdb "$PDB" --arg owner "$OWNER" --arg grp "$GRP" --argjson rows "$ROWS" \
    --arg rp1 "$RP1" --arg rp2 "$RP2" --arg fra0 "$FRA0" --arg fra1 "$FRA1" --arg fra2 "$FRA2" --arg stby1 "$STBY1" --arg stby2 "$STBY2" \
    --arg age1 "$AGE1" --arg age2 "$AGE2" --arg gone "$GONE_AFTER" --arg dat "$DETECT_AT" --argjson fire "${GRP_FIRE:-0}" --arg kind "$([ "${GRP_FIRE:-0}" = 1 ] && echo alert || echo series)" \
    --arg l0 "$LAG_BEFORE" --arg l1 "$LAG_DURING" --arg l2 "$LAG_AFTER" \
    '{pdb: $pdb, owner: $owner, restore_point: $grp, rows: $rows, start_epoch: $s0, stop_epoch: $b, held_s: ($b - $s0), detect_kind: $kind, detected_series_at: $dat, grp_fire: $fire,
      restore_point_primary: {after_create: $rp1, after_update: $rp2},
      restore_point_standby: {at_detection: $stby1, after_drops: $stby2},
      recovery_area_primary: {before: $fra0, after_update: $fra1, at_detection_and_after_drops: $fra2},
      age_s: {first_read: $age1, thirty_s_later: $age2},
      oracledb_receiver: {count_peak: $cpeak, age_peak: $apeak, storage_peak: $speak, other_container_series: $others, standby_series: $stby,
        rule_pending_series_count: $pend, pending_ended_s_after_drop: $gone, count_series: $sc, age_series: $sa, storage_series: $ss},
      heartbeat_primary: $hb, heartbeat_standby: $hbs, collector_log: $err,
      lag_transport_apply_s: {before: $l0, during: $l1, after_stop: $l2}}')
  log "extra: $EXTRA_JSON"
}
run_scenario guaranteed-restore-point
