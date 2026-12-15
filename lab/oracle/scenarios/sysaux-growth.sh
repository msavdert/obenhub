#!/usr/bin/env bash
# Scenario sysaux-growth (ADR 0010 tier 3, group 6): on the CDB19 primary on ora-au-lab a schema-only user LAB_SX6 (CREATE USER ... NO AUTHENTICATION QUOTA 200M ON SYSAUX, never logged in as; SYS creates its table through ALTER SESSION SET CURRENT_SCHEMA) gets a table of ROWS rows of about 1000 bytes in the tablespace SYSAUX of PDB19 (CREATE TABLE ... TABLESPACE SYSAUX), 75497472 bytes. No audit policy, no SYS-only object, no licensed feature, nothing that Oracle maintains. The point is what moves and what does not (thresholds were set before any run and were not changed: the trial of 2026-12-15 passed with them, obenhub-runs/t3g6/trial1.log):
#   - moves: oracledb.tablespace_size.usage{tablespace_name="SYSAUX",oracle.db.pdb="PDB19"} (stock receiver, 30 s) by at least GROW_MIN bytes, and with it the "not held by an occupant" line of the SYSAUX panel;
#   - does not move: the sum of oracledb.sysaux.occupant.usage for PDB19 (queries-slow.yaml, 5 minutes) by more than OCC_TOL bytes, because a user table in SYSAUX is no occupant of V$SYSAUX_OCCUPANTS (measured: occupant sum 551.3 MB before and after a 75497472 byte table, fe2-create.log; in the trial the series sum changed by 0 and the unclaimed part by 75497472 bytes, trial1-row.jsonl);
#   - exists: one occupant series per row of V$SYSAUX_OCCUPANTS in PDB19 (32 on 19c, compared with the count read in SQL), the audit trail series of PDB19, and no series of the group for the standby (the standby cannot read V$SYSAUX_OCCUPANTS while mounted: ORA-13525, q8-standby-sysdg.log);
#   - not asserted, recorded: the daily panel's own expression (delta over [1d:5m] of the usage series, narrowed to PDB19).
# That a table can be created in SYSAUX for a user with a quota there was measured by hand (fe2-create.log: user created with QUOTA 200M ON SYSAUX, table of 75497472 bytes in 80 extents) and in the trial; a refusal would be a FAILS entry of the inject and the revert still runs. No alert is expected and ALLOW is empty: SYSAUX of PDB19 is far from the limit of OracleTablespaceUsageHigh (autoextend limit 32 GiB, 2 percent used on 2026-12-15, q10.log) and the scenario adds about 0.2 percent; any alert is reported as unexpected. The rule of the group is the existing tablespace rule, so there is no rule test of this group.
# Pre-flight refusals (all before any change): the pair is not healthy and SYNCHRONIZED; PDB19 is not READ WRITE; the user LAB_SX6 exists; the net timer or service unit is loaded; a segment of a non-Oracle-maintained owner already sits in SYSAUX of PDB19 (not ours, it would blur the occupant comparison); the series of the group are missing (the Collector of this branch is not deployed); SYSAUX of PDB19 has less than SPACE_MARGIN_MB MB between its use and its autoextend limit, or the datafile directory has less than DF_MARGIN_GB GB free on either host (the growth extends the file on both, standby_file_management is read and must be AUTO). The margins are assumptions: the table is 72 MB (75497472 bytes), the margins are 2048 MB and 2 GB.
# Revert: from the shared exit trap, idempotent, three attempts per step, a failing step is a FAILS entry and the next step still runs: kill sessions of the user and DROP USER CASCADE (only if it exists; a dropped user's table did not enter the recycle bin, measured: 0 rows in DBA_RECYCLEBIN and 0 segments after the drop, fe3-drop.log, checked by the segment count), wait until no segment of the user remains in SYSAUX, stop the net timer (only when the drop succeeded), pair healthy, and wait until oracledb.tablespace_size.usage is back below the value before plus RELEASE_TOL (up to RELEASE_WAIT seconds, the usage series was back 40 s after the drop in the trial; other scenarios saw the view late, 150 to 460 s, tablespace_size comment in rules.yml). The datafile of SYSAUX does not shrink by itself; in the trial it did not grow either (807403520 bytes on both databases before, after the create and after the drop, free space inside it sufficed): recorded, not asserted.
# Net on the VM side: a transient timer obenhub-sx6-net on ora-au-lab runs NET_AFTER seconds after the start (as the oracle user, OS authentication) the same drop, exit code 1 when it failed and 4 when the switch to the PDB failed. If neither the revert nor the net can reach the database, DROP USER LAB_SX6 CASCADE in PDB19 has to be run by hand; this path was not exercised.
# shellcheck disable=SC1091,SC2016,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

PDB=PDB19
OWNER=LAB_SX6
NET=obenhub-sx6-net
ROWS=60000
ROW_BYTES=1000
# assumptions, bytes unless named: see the header
GROW_MIN=$((50 * 1048576))
OCC_TOL=$((20 * 1048576))
RELEASE_TOL=$((10 * 1048576))
SPACE_MARGIN_MB=2048
DF_MARGIN_GB=2
EXPECT=()
ALLOW=()
HOLD_AFTER_DETECT=0
# the usage view refreshed 150 to 460 s late for other scenarios; the occupant series comes every 5 minutes
DETECT_WAIT=900
OCC_WAIT=600
RELEASE_WAIT=900
NET_AFTER=3000

START_AT="" STOP_AT="" NET_TRIED="" USER_TRIED="" CREATE_AT="" DETECT_AT="" LAG_BEFORE="" LAG_DURING="" LAG_AFTER=""
SEG0="" SEG1="" SEG2="" OCCSQL0="" OCCSQL1="" USE0="" USE1="" USE2="" OCC0="" OCC1="" OCCN_SQL="" OCCN_VM="" AUD0="" AUD1=""
DF0="" DF1="" DF2="" GROW1d="" STANDBY_SERIES=none RELEASE_S="" UNACC_D="" OCC_D="" OBJ_BYTES=""

read -r -d '' NET_SCRIPT <<'NET_EOF'
export PATH="$ORACLE_HOME/bin:$PATH"
sqlplus -s -L '/ as sysdba' <<SQL
whenever sqlerror exit 4
alter session set container=$PDB;
whenever sqlerror exit 1
BEGIN
  FOR x IN (SELECT sid, serial# FROM v\$session WHERE schemaname = '$OWNER') LOOP
    BEGIN EXECUTE IMMEDIATE 'ALTER SYSTEM KILL SESSION ''' || x.sid || ',' || x.serial# || ''' IMMEDIATE'; EXCEPTION WHEN OTHERS THEN NULL; END;
  END LOOP;
  FOR u IN (SELECT 1 FROM dba_users WHERE username = '$OWNER') LOOP EXECUTE IMMEDIATE 'DROP USER $OWNER CASCADE'; END LOOP;
END;
/
exit 0
SQL
NET_EOF
oracle_home() { rn "$PRIMARY_HOST" awk -F: -v s="$PRIMARY_SID" '$1==s {print $2}' /etc/oratab; }

# num VALUE: succeeds only for a non-negative integer (sqlplus and curl output goes into bash arithmetic)
num() { [[ ${1:-} =~ ^[0-9]+$ ]]; }
owner_count() { in_pdb <<<"SELECT COUNT(*) FROM dba_users WHERE username = '$OWNER';" | tr -d '[:space:]'; }
session_count() { in_pdb <<<"SELECT COUNT(*) FROM v\$session WHERE schemaname = '$OWNER';" | tr -d '[:space:]'; }
owner_segments() { in_pdb <<<"SELECT COUNT(*) FROM dba_segments WHERE owner = '$OWNER';" | tr -d '[:space:]'; }
# bytes of every segment in SYSAUX of PDB19, the kilobytes V$SYSAUX_OCCUPANTS of PDB19 reports, and the number of its rows
sysaux_segment_bytes() { in_pdb <<<"SELECT NVL(SUM(bytes), 0) FROM dba_segments WHERE tablespace_name = 'SYSAUX';" | tr -d '[:space:]'; }
occupant_kb() { in_pdb <<<'SELECT NVL(SUM(space_usage_kbytes), 0) FROM v$sysaux_occupants;' | tr -d '[:space:]'; }
occupant_rows() { in_pdb <<<'SELECT COUNT(*) FROM v$sysaux_occupants;' | tr -d '[:space:]'; }
foreign_segments() { in_pdb <<<"SELECT COUNT(*) FROM dba_segments s JOIN dba_users u ON u.username = s.owner WHERE s.tablespace_name = 'SYSAUX' AND u.oracle_maintained = 'N';" | tr -d '[:space:]'; }
# datafile bytes of SYSAUX of PDB19 on a database (the standby is read by its control file)
sysaux_file_bytes() { ora_sql "$1" <<<"SELECT NVL(SUM(f.bytes), 0) FROM v\$datafile f JOIN v\$tablespace t ON t.ts# = f.ts# AND t.con_id = f.con_id JOIN v\$containers c ON c.con_id = f.con_id WHERE t.name = 'SYSAUX' AND c.name = '$PDB';" | tr -d '[:space:]'; }
# headroom in MB between the use of SYSAUX of PDB19 and its limit (DBA_TABLESPACE_USAGE_METRICS, blocks, times the block size)
sysaux_headroom_mb() { in_pdb <<<"SELECT ROUND((m.tablespace_size - m.used_space) * t.block_size / 1048576) FROM dba_tablespace_usage_metrics m JOIN dba_tablespaces t ON t.tablespace_name = m.tablespace_name WHERE m.tablespace_name = 'SYSAUX';" | tr -d '[:space:]'; }
df_dir() { ora_sql "$PRIMARY_SID" <<<"SELECT SUBSTR(d.name, 1, INSTR(d.name, '/', -1) - 1) FROM v\$datafile d JOIN v\$containers c ON c.con_id = d.con_id WHERE c.name = '$PDB' AND d.name LIKE '%/system01.dbf';" | tr -d '[:space:]'; }
df_free_gb() { rn "$1" df -BG --output=avail "$2" | tail -n1 | tr -d '[:space:]G'; }
sfm_of() { ora_sql "$1" <<<"SELECT value FROM v\$parameter WHERE name = 'standby_file_management';" | tr -d '[:space:]'; }

# VM readings of the series of the group for PDB19 of the primary
SEL_USE="oracledb.tablespace_size.usage{service.instance.id=\"$PRIMARY_SID\",tablespace_name=\"SYSAUX\",oracle.db.pdb=\"$PDB\"}"
SEL_OCC="oracledb.sysaux.occupant.usage{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}"
SEL_AUD="oracledb.audit_trail.size{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}"
use_now() { vm_query "max(last_over_time(${SEL_USE}[2m]))"; }
occ_sum() { vm_query "sum(last_over_time(${SEL_OCC}[10m]))"; }
occ_count() { vm_query "count(last_over_time(${SEL_OCC}[10m]))"; }
aud_now() { vm_query "max(last_over_time(${SEL_AUD}[10m]))"; }
# the newest sample time of the occupant series, epoch seconds
occ_ts() { vm_query "max(timestamp($SEL_OCC))"; }
# a number printed by VictoriaMetrics may carry an exponent or a fraction: truncate to an integer, or fail
vm_int() { local v; v=$(printf '%s' "${1:-}" | awk '/^[0-9.]+([eE][+][0-9]+)?$/ {printf "%.0f", $1}'); num "$v" && echo "$v"; }

net_state() { rn "$PRIMARY_HOST" systemctl show -p LoadState --value "$NET.timer" "$NET.service" | tr -s '\n' ' ' | sed 's/ *$//'; }
net_stop() {
  rn "$PRIMARY_HOST" systemctl stop "$NET.timer" "$NET.service" >/dev/null 2>&1
  rn "$PRIMARY_HOST" systemctl reset-failed "$NET.timer" "$NET.service" >/dev/null 2>&1
  [ "$(net_state)" = "not-found not-found" ]
}
gone() { [ "$(owner_count)" = 0 ] && [ "$(session_count)" = 0 ] && [ "$(owner_segments)" = 0 ]; }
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
  local s dir a h sfp sfs
  base_pre || return 1
  sync_ok || { PRE_ERR="the pair is not SYNCHRONIZED (protection level and fast-start failover status)"; return 1; }
  s=$(ora_sql "$PRIMARY_SID" <<<"SELECT open_mode FROM v\$containers WHERE name = '$PDB';" | tr -d '\r') || { PRE_ERR="cannot read $PDB of $PRIMARY_SID"; return 1; }
  [ "$s" = 'READ WRITE' ] || { PRE_ERR="$PDB on $PRIMARY_SID is '$s', not READ WRITE"; return 1; }
  s=$(owner_count); [ "$s" = 0 ] || { PRE_ERR="the user $OWNER exists in $PDB or cannot be read ('$s'): not ours, not touched"; return 1; }
  s=$(net_state)
  [ "$s" = "not-found not-found" ] || { PRE_ERR="the unit $NET.timer or $NET.service already exists on $PRIMARY_HOST (load states '$s'; stop it and reset-failed first)"; return 1; }
  s=$(foreign_segments); num "$s" || { PRE_ERR="cannot count the segments of application owners in SYSAUX of $PDB ('$s')"; return 1; }
  [ "$s" = 0 ] || { PRE_ERR="$s segment(s) of non-Oracle-maintained owners already sit in SYSAUX of $PDB: not ours"; return 1; }
  OCCN_SQL=$(occupant_rows); num "$OCCN_SQL" && [ "$OCCN_SQL" -gt 0 ] || { PRE_ERR="cannot read V\$SYSAUX_OCCUPANTS of $PDB ('$OCCN_SQL')"; return 1; }
  [ "$(vm_query "count(last_over_time(oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}[2m]))")" -ge 1 ] 2>/dev/null \
    || { PRE_ERR="the receiver reports no heartbeat for $PRIMARY_SID"; return 1; }
  USE0=$(vm_int "$(use_now)") || { PRE_ERR="no oracledb.tablespace_size.usage for SYSAUX of $PDB in the last 2 minutes"; return 1; }
  OCCN_VM=$(vm_int "$(occ_count)") || { PRE_ERR="no oracledb.sysaux.occupant.usage for $PDB (queries-slow.yaml of this branch deployed? lab:oracle:collector)"; return 1; }
  [ "$OCCN_VM" = "$OCCN_SQL" ] || { PRE_ERR="oracledb.sysaux.occupant.usage has $OCCN_VM series for $PDB, V\$SYSAUX_OCCUPANTS has $OCCN_SQL rows"; return 1; }
  OCC0=$(vm_int "$(occ_sum)") || { PRE_ERR="cannot read the sum of the occupant series of $PDB"; return 1; }
  AUD0=$(vm_int "$(aud_now)") || { PRE_ERR="no oracledb.audit_trail.size for $PDB in the last 10 minutes"; return 1; }
  [ "$(vm_query "(count(ALERTS{alertname=\"OracleTablespaceUsageHigh\",alertstate=~\"pending|firing\"}) or vector(0))")" = 0 ] 2>/dev/null \
    || { PRE_ERR="OracleTablespaceUsageHigh is already pending or firing"; return 1; }
  a=$(sysaux_headroom_mb); num "$a" || { PRE_ERR="cannot read the headroom of SYSAUX of $PDB ('$a')"; return 1; }
  [ "$a" -ge "$SPACE_MARGIN_MB" ] || { PRE_ERR="SYSAUX of $PDB has $a MB between its use and its limit, the margin is $SPACE_MARGIN_MB MB"; return 1; }
  sfp=$(sfm_of "$PRIMARY_SID"); sfs=$(sfm_of "$STANDBY_SID")
  { [ "$sfp" = AUTO ] && [ "$sfs" = AUTO ]; } || { PRE_ERR="STANDBY_FILE_MANAGEMENT is '$sfp' on $PRIMARY_SID and '$sfs' on $STANDBY_SID, not AUTO on both"; return 1; }
  dir=$(df_dir); [[ $dir =~ ^/[A-Za-z0-9_/.-]+$ ]] || { PRE_ERR="cannot read the datafile directory of $PDB ('$dir')"; return 1; }
  for h in "$PRIMARY_HOST" "$STANDBY_HOST"; do
    a=$(df_free_gb "$h" "$dir"); num "$a" && [ "$a" -ge "$DF_MARGIN_GB" ] || { PRE_ERR="less than $DF_MARGIN_GB GB free (or unreadable) in $dir on $h: '$a'"; return 1; }
  done
  SEG0=$(sysaux_segment_bytes); num "$SEG0" || { PRE_ERR="cannot sum the SYSAUX segments of $PDB ('$SEG0')"; return 1; }
  OCCSQL0=$(occupant_kb); num "$OCCSQL0" || { PRE_ERR="cannot sum V\$SYSAUX_OCCUPANTS of $PDB ('$OCCSQL0')"; return 1; }
  DF0="$(sysaux_file_bytes "$PRIMARY_SID") / $(sysaux_file_bytes "$STANDBY_SID")"
  LAG_BEFORE=$(lag_pair)
  log "$PDB SYSAUX: $((SEG0 / 1048576)) MB of segments, occupants $((OCCSQL0 / 1024)) MB, series use $((USE0 / 1048576)) MB, occupant series sum $((OCC0 / 1048576)) MB ($OCCN_VM series), audit trail $((AUD0 / 1048576)) MB; datafile bytes primary / standby $DF0; lag before $LAG_BEFORE"
}

inject() {
  local out t0 now u o oc
  OH=$(oracle_home) && [ -n "$OH" ] || { FAILS+=("cannot resolve ORACLE_HOME of $PRIMARY_SID from /etc/oratab on $PRIMARY_HOST: nothing created"); return 1; }
  NET_TRIED=1
  START_AT=$(date +%s)
  rn "$PRIMARY_HOST" systemd-run --unit="$NET" --collect --quiet --on-active="$NET_AFTER" --uid=oracle \
    --setenv=ORACLE_SID="$PRIMARY_SID" --setenv=ORACLE_HOME="$OH" --setenv=PATH="/usr/bin:/bin" --setenv=PDB="$PDB" --setenv=OWNER="$OWNER" \
    bash -c "$NET_SCRIPT" || { FAILS+=("systemd-run of the net timer $NET failed"); return 1; }
  USER_TRIED=1
  out=$(in_pdb <<SQL
CREATE USER $OWNER NO AUTHENTICATION QUOTA 200M ON SYSAUX;
ALTER SESSION SET CURRENT_SCHEMA = $OWNER;
CREATE TABLE t TABLESPACE SYSAUX PCTFREE 0 AS SELECT LEVEL AS id, RPAD('x', $ROW_BYTES, 'x') AS v FROM dual CONNECT BY LEVEL <= $ROWS;
SQL
  ) || { FAILS+=("creating $OWNER or its table in SYSAUX failed: $(grep -m1 -E 'ORA-|SP2-' <<<"$out")"); return 1; }
  ! grep -q -E 'ORA-|SP2-' <<<"$out" || { FAILS+=("creating $OWNER or its table in SYSAUX: $(grep -m1 -E 'ORA-|SP2-' <<<"$out")"); return 1; }
  CREATE_AT=$(date +%s)
  OBJ_BYTES=$(in_pdb <<<"SELECT NVL(SUM(bytes), 0) FROM dba_segments WHERE owner = '$OWNER' AND tablespace_name = 'SYSAUX';" | tr -d '[:space:]')
  num "$OBJ_BYTES" && [ "$OBJ_BYTES" -ge "$GROW_MIN" ] || { FAILS+=("the table of $OWNER holds '$OBJ_BYTES' bytes in SYSAUX, below GROW_MIN $GROW_MIN"); return 1; }
  SEG1=$(sysaux_segment_bytes)
  OCCSQL1=$(occupant_kb)
  DF1="$(sysaux_file_bytes "$PRIMARY_SID") / $(sysaux_file_bytes "$STANDBY_SID")"
  log "created $OWNER.T: $OBJ_BYTES bytes in SYSAUX; segments of SYSAUX $((SEG0 / 1048576)) MB -> ${SEG1:-none} bytes, occupants (SQL) $((OCCSQL0 / 1024)) MB -> ${OCCSQL1:-none} KB"
  # detection 1: the stock series moves by GROW_MIN
  t0=$(date +%s)
  while :; do
    u=$(vm_int "$(use_now)") || u=""
    [ -n "$u" ] && [ "$u" -ge $((USE0 + GROW_MIN)) ] && break
    now=$(date +%s)
    if [ $((now - t0)) -ge "$DETECT_WAIT" ]; then
      FAILS+=("oracledb.tablespace_size.usage of SYSAUX did not rise by $GROW_MIN bytes within ${DETECT_WAIT}s (before $USE0, read '${u:-none}')")
      return 1
    fi
    sleep 10
  done
  USE1=$u
  T_DETECT=$(now_ts)
  S_DETECT=$(secs "$T_INJECT" "$T_DETECT")
  DETECT_AT=$T_DETECT
  log "usage series of SYSAUX of $PDB: $USE0 -> $USE1 bytes ${S_DETECT}s after the injection"
  # detection 2: an occupant sample taken after the table exists (the series comes every 5 minutes)
  t0=$(date +%s)
  while :; do
    o=$(occ_ts); oc=$(printf '%s' "$o" | awk '/^[0-9.]+$/ {printf "%d", $1}')
    [ -n "$oc" ] && [ "$oc" -gt "$CREATE_AT" ] && break
    now=$(date +%s)
    if [ $((now - t0)) -ge "$OCC_WAIT" ]; then
      FAILS+=("no sample of oracledb.sysaux.occupant.usage for $PDB after the table was created within ${OCC_WAIT}s (newest '${o:-none}', created $CREATE_AT)")
      return 1
    fi
    sleep 10
  done
  OCC1=$(vm_int "$(occ_sum)") || OCC1=""
  AUD1=$(vm_int "$(aud_now)") || AUD1=""
  return 0
}

after_detect() {
  local rc=0 base=${START_AT:-0} now v n d
  now=$(date +%s)
  # the occupant sum does not follow the table
  if num "$OCC1"; then
    OCC_D=$((OCC1 - OCC0)); d=${OCC_D#-}
    [ "$d" -le "$OCC_TOL" ] || { FAILS+=("the occupant series sum of $PDB moved by $OCC_D bytes (tolerance $OCC_TOL): a user table in SYSAUX is counted by an occupant after all, or an occupant grew"); rc=1; }
    UNACC_D=$(( (USE1 - OCC1) - (USE0 - OCC0) ))
    [ "$UNACC_D" -ge $((GROW_MIN - OCC_TOL)) ] || { FAILS+=("the part of SYSAUX that no occupant claims rose by $UNACC_D bytes, expected at least $((GROW_MIN - OCC_TOL))"); rc=1; }
  else
    FAILS+=("the occupant series sum of $PDB cannot be read after the table was created ('$OCC1')"); rc=1
  fi
  # one occupant series per row of V$SYSAUX_OCCUPANTS, the audit trail series is there
  n=$(vm_int "$(occ_count)") || n=""
  [ "$n" = "$OCCN_SQL" ] || { FAILS+=("oracledb.sysaux.occupant.usage has '${n:-none}' series for $PDB, V\$SYSAUX_OCCUPANTS has $OCCN_SQL rows"); rc=1; }
  num "$AUD1" || { FAILS+=("oracledb.audit_trail.size of $PDB cannot be read ('${AUD1:-none}')"); rc=1; }
  # primary only: no series of the group for the standby
  v=$(vm_query "count(last_over_time({__name__=~\"oracledb.(sysaux.occupant.usage|audit_trail.size)\",service.instance.id=\"$STANDBY_SID\"}[$((now - base + 60))s])) or vector(0)")
  STANDBY_SERIES=${v:-none}
  [ "$STANDBY_SERIES" = 0 ] || { FAILS+=("the standby $STANDBY_SID has series of the occupant or audit trail metrics ($STANDBY_SERIES)"); rc=1; }
  # the daily panel's reading, recorded
  # the expression of panel 73 (packs/oracledb-dg/dashboards/oracle-dg.json), narrowed to this PDB by the selector
  GROW1d=$(vm_query "max(delta(label_replace(max by (obenhub.cluster.name, service.instance.id, oracle.db.pdb) (${SEL_USE}), \"oracledb.container.name\", \"\$1\", \"oracle.db.pdb\", \"(.*)\")[1d:5m]))")
  LAG_DURING=$(lag_pair)
  return "$rc"
}

# the use series back near the value before the run
use_released() { local u; u=$(vm_int "$(use_now)") && [ "$u" -le $((USE0 + RELEASE_TOL)) ]; }
revert() {
  local rc=0 t
  [ -n "$NET_TRIED" ] || return 0
  STOP_AT=$(date +%s)
  if [ -n "$USER_TRIED" ]; then
    retry drop_user || { FAILS+=("dropping $OWNER in $PDB failed three times"); rc=1; }
  fi
  wait_until 60 "lab user, its sessions and its segments gone" gone || { FAILS+=("$OWNER, a session or a segment of it remains 60 s after the drop"); rc=1; }
  if [ "$rc" = 0 ]; then
    retry net_stop || { FAILS+=("stopping the net timer $NET failed three times (it drops $OWNER itself $NET_AFTER s after the start)"); rc=1; }
  else
    FAILS+=("the net timer $NET is left armed: the drop did not succeed, it retries it $NET_AFTER s after the start")
  fi
  SEG2=$(sysaux_segment_bytes)
  DF2="$(sysaux_file_bytes "$PRIMARY_SID") / $(sysaux_file_bytes "$STANDBY_SID")"
  if num "$SEG2" && num "$SEG0"; then
    [ "$SEG2" -le $((SEG0 + RELEASE_TOL)) ] || { FAILS+=("SYSAUX segments of $PDB hold $SEG2 bytes after the drop, $SEG0 before: space not released"); rc=1; }
  else
    FAILS+=("cannot sum the SYSAUX segments of $PDB after the drop ('$SEG2')"); rc=1
  fi
  wait_until 300 "pair healthy" healthy_pair || { FAILS+=("pair not healthy after the drop"); rc=1; }
  LAG_AFTER=$(lag_pair)
  if [ "$rc" = 0 ]; then
    t=$(date +%s)
    if wait_until "$RELEASE_WAIT" "oracledb.tablespace_size.usage of SYSAUX back near $USE0" use_released; then
      RELEASE_S=$(($(date +%s) - t))
      USE2=$(vm_int "$(use_now)") || USE2=""
    else
      FAILS+=("oracledb.tablespace_size.usage of SYSAUX of $PDB is not back below $((USE0 + RELEASE_TOL)) ${RELEASE_WAIT}s after the drop"); rc=1
    fi
  fi
  return "$rc"
}

extra_checks() {
  local a=${START_AT:-} b=${STOP_AT:-} su so hb hbs err
  [ -n "$a" ] && [ -n "$b" ] || return 0
  su=$(series_stats "$SEL_USE" "$a" "$b" 30) || su=null
  so=$(series_stats "$SEL_OCC" "$a" "$b" 300) || so=null
  hb=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 15) || hb=null
  hbs=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$STANDBY_SID\"}" "$a" "$b" 15) || hbs=null
  err=$(collector_errors "$a" "$b") || err=null
  EXTRA_JSON=$(jq -n -c --argjson s0 "$a" --argjson b "$b" --argjson su "${su:-null}" --argjson so "${so:-null}" --argjson hb "${hb:-null}" --argjson hbs "${hbs:-null}" --argjson err "${err:-null}" \
    --arg pdb "$PDB" --arg owner "$OWNER" --argjson rows "$ROWS" --arg obj "$OBJ_BYTES" --arg seg0 "$SEG0" --arg seg1 "$SEG1" --arg seg2 "$SEG2" \
    --arg occsql0 "$OCCSQL0" --arg occsql1 "$OCCSQL1" --arg use0 "$USE0" --arg use1 "$USE1" --arg use2 "$USE2" --arg occ0 "$OCC0" --arg occ1 "$OCC1" \
    --arg occd "$OCC_D" --arg unacc "$UNACC_D" --arg occn "$OCCN_VM" --arg aud0 "$AUD0" --arg aud1 "$AUD1" --arg df0 "$DF0" --arg df1 "$DF1" --arg df2 "$DF2" \
    --arg g1d "$GROW1d" --arg stby "$STANDBY_SERIES" --arg rel "$RELEASE_S" --arg dat "$DETECT_AT" \
    --argjson gm "$GROW_MIN" --argjson ot "$OCC_TOL" --argjson rt "$RELEASE_TOL" \
    --arg l0 "$LAG_BEFORE" --arg l1 "$LAG_DURING" --arg l2 "$LAG_AFTER" \
    '{pdb: $pdb, owner: $owner, rows: $rows, table_bytes_in_sysaux: $obj, start_epoch: $s0, stop_epoch: $b, held_s: ($b - $s0), detected_usage_at: $dat,
      thresholds_bytes: {grow_min: $gm, occupant_tolerance: $ot, release_tolerance: $rt},
      sysaux_segment_bytes_sql: {before: $seg0, after_create: $seg1, after_drop: $seg2},
      occupant_kb_sql: {before: $occsql0, after_create: $occsql1},
      usage_series_bytes: {before: $use0, at_detection: $use1, after_drop: $use2, released_s_after_drop: $rel},
      occupant_series: {count: $occn, sum_before: $occ0, sum_after: $occ1, sum_change: $occd, unclaimed_change: $unacc},
      audit_trail_bytes: {before: $aud0, after_create: $aud1},
      datafile_bytes_primary_standby: {before: $df0, after_create: $df1, after_drop: $df2},
      delta_1d_usage_as_panel_reads_it: $g1d, standby_series: $stby,
      usage_samples: $su, occupant_samples: $so, heartbeat_primary: $hb, heartbeat_standby: $hbs, collector_log: $err,
      lag_transport_apply_s: {before: $l0, during: $l1, after_stop: $l2}}')
  log "extra: $EXTRA_JSON"
}
run_scenario sysaux-growth
