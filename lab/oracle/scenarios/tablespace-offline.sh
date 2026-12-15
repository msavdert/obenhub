#!/usr/bin/env bash
# Scenario tablespace-offline (ADR 0010 tier 3, group 5): in PDB19 of the CDB19 primary on ora-au-lab the scenario creates the tablespace LAB_TS5 (one datafile of 5 MB, AUTOEXTEND OFF, in the directory of the PDB's own datafiles, nothing stored in it), reads the datafile series, takes it OFFLINE NORMAL and later READ ONLY, and drops it with its datafile. Expected from the receivers (packs/oracledb-dg/queries.yaml and queries-primary.yaml): oracledb.datafile.count of PDB19 rises by one on the primary and on the standby while the file exists (15 s, both roles; the new file gets the number 100, 101, ... measured in the manual trial of 2026-12-15, m1c.log); oracledb.tablespace.not_online.count of PDB19 is 1 with status OFFLINE after the offline and 1 with status READ ONLY after the read only step (15 s, primary only; the stock oracledb.tablespace.status has no series for such a tablespace, measured, m1a.log); oracledb.datafile.not_online.count of PDB19 on the primary is 1 while the tablespace is offline; the DB_FILES series equals the parameter and the count over DB_FILES stays under 0.9 (the highest file number reads 100 while the file exists, 0.5 of DB_FILES, so it stays under the 0.9 of OracleDatafilesNearLimit too). The standby's V$DATAFILE status of the file is read and recorded, not asserted (the manual trial saw RECOVER / UNKNOWN there, m1b-standby.log, and OFFLINE / DISABLED on the primary); the standby's tablespace status cannot be read (mounted).
# Expectation, derived from packs/oracledb-dg/rules.yml: OracleTablespaceOffline (warning, 10 minute hold) is pending for PDB19 once the offline series is read, exactly once, and not firing in suite mode; the hold itself is pinned by the unit tests (packs/oracledb-dg/tests/datafiles-tablespace-status.yml). The suite takes the series as the detection (inject() waits up to DETECT_WAIT seconds for the offline series and sets the detection time to the moment it was read back: seconds_to_detect is the time to the series, extra.detect_kind says "series"), then asserts the datafile series, the pending rule and the not-online count, then moves the tablespace to READ ONLY and asserts that the offline series and the pending state end and that the rule never fired, then reverts. TS5_FIRE=1 waits for the delivered alert instead (10 minute hold plus evaluation and delivery, DETECT_DEADLINE 1200 s), skips the read only step and waits for the alert to resolve after the drop. OracleDatafilesNearLimit cannot be reached in the lab (11 of 200 files, DB_FILES is static) and no lab limit is recorded for it: it is a unit test only, and this scenario asserts the series it reads. In suite mode EXPECT and ALLOW are empty: any alert is reported as unexpected.
# Pre-flight refusals (all before any change): the pair is not healthy and SYNCHRONIZED; STANDBY_FILE_MANAGEMENT is not AUTO on both databases (a datafile dropped on the primary would stop redo apply on the standby); PDB19 is not READ WRITE; the datafile directory is unreadable or missing, the file exists, or less than 1 GB is free, on either VM; the tablespace exists, or its file is known to either database; ANY tablespace of any container is not ONLINE (not ours, not touched); the net timer or service unit is loaded; a series oracledb.tablespace.not_online.count has a sample in the last 10 minutes; OracleTablespaceOffline or OracleDatafilesNearLimit is pending or firing; the primary-only receiver reports no oracledb.user.open or no datafile series for one of the two databases; the datafile count over DB_FILES is already above 0.5; TS5_FIRE is not 0 or 1.
# Revert: from the shared exit trap (also on Ctrl-C and when the inject failed half way), idempotent, three attempts: DROP TABLESPACE LAB_TS5 INCLUDING CONTENTS AND DATAFILES (only if it exists; it can be dropped while OFFLINE or READ ONLY), the datafile gone on the primary, a log switch, the datafile gone on the standby, the net timer stopped (only when the drop succeeded: otherwise it stays armed and the run says so), the pair healthy, then the pending state of the rule and the status series of LAB_TS5 ended. Net on the VM side: a transient timer obenhub-ts5-net on ora-au-lab runs NET_AFTER seconds after the start (as the oracle user, OS authentication) the same drop and exits non-zero when it fails. If neither the revert nor the net can reach the database, DROP TABLESPACE LAB_TS5 INCLUDING CONTENTS AND DATAFILES has to be run by hand in PDB19.
# shellcheck disable=SC1091,SC2016,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# series_peak SELECTOR START END: highest value of the series in the window, or "none" (the same line as lib-long.sh, which this scenario does not source)
series_peak() { series_max "$1" "$2" "$3" | jq -r 'if . == null then "none" else .max end'; }

PDB=PDB19
TS=LAB_TS5
NET=obenhub-ts5-net
ALERT=OracleTablespaceOffline
ALERT2=OracleDatafilesNearLimit
HOLD_AFTER_DETECT=0
# TS5_FIRE (0 or 1, validated in the pre-flight); 1: also wait for the delivered alert (10 minute hold) and its resolution
if [ "${TS5_FIRE:-0}" = 1 ]; then
  EXPECT=("OracleTablespaceOffline:$PRIMARY_SID")
  DETECT_DEADLINE=1200
  DETECT_TIMEOUT=1200
else
  EXPECT=()
fi
ALLOW=()
# the count is read every 15 seconds: the first offline sample is at most 15 seconds after the statement, plus the batching of the Collector
DETECT_WAIT=240
PENDING_WAIT=240
RO_WAIT=240
NET_AFTER=3000
# the pending state ends with the series: one minute of window after the last sample
RESOLVE_TIMEOUT=600

TRIED="" NET_TRIED="" START_AT="" STOP_AT="" DETECT_AT="" DF_DIR="" DF="" SFM_P="" SFM_S=""
LAG_BEFORE="" LAG_DURING="" LAG_AFTER=""
CNT0="" CNT1="" CNT2="" CNT3="" STBY_ST1="" STBY_ST2="" PRIM_ST1="" PRIM_ST2=""
NOTONL_PEAK=none STBY_NOTONL=none RO_SEEN=none PENDING_N=none PENDING_RO=none DBF_SQL="" DBF_VM="" RATIO_VM=none
GONE_AFTER="" PRIM_FILE_AFTER="" STBY_FILE_AFTER="" STBY_TS_AFTER="" FIRED_IN_RO=none

# the net, run as oracle by the timer unit (env: ORACLE_*, PDB, TS): drop the tablespace if it exists; a failure exits non-zero (4: the switch to the PDB failed)
read -r -d '' NET_SCRIPT <<'NET_EOF'
export PATH="$ORACLE_HOME/bin:$PATH"
sqlplus -s -L '/ as sysdba' <<SQL
whenever sqlerror exit 4
alter session set container=$PDB;
whenever sqlerror exit failure
DECLARE
  n NUMBER;
BEGIN
  SELECT COUNT(*) INTO n FROM dba_tablespaces WHERE tablespace_name = '$TS';
  IF n > 0 THEN EXECUTE IMMEDIATE 'DROP TABLESPACE $TS INCLUDING CONTENTS AND DATAFILES'; END IF;
END;
/
exit
SQL
NET_EOF
oracle_home() { rn "$PRIMARY_HOST" awk -F: -v s="$PRIMARY_SID" '$1==s {print $2}' /etc/oratab; }

param() { ora_sql "$1" <<<"SELECT value FROM v\$parameter WHERE name = '$2';" | tr -d '[:space:]'; }
ts_count() { in_pdb <<<"SELECT COUNT(*) FROM dba_tablespaces WHERE tablespace_name = '$TS';" | tr -d '[:space:]'; }
# tablespaces of every container that are not ONLINE, temporary ones included
not_online_ts() { ora_sql "$PRIMARY_SID" <<<"SELECT COUNT(*) FROM cdb_tablespaces WHERE status <> 'ONLINE';" | tr -d '[:space:]'; }
df_known() { ora_sql "$1" <<<"SELECT COUNT(*) FROM v\$datafile WHERE name = '$DF';" | tr -d '[:space:]'; }
# "<files total> <files in PDB> <db_files> <highest number>" of a database (V$DATAFILE, as the query reads it)
df_counts() { ora_sql "$1" <<<"SELECT (SELECT COUNT(*) FROM v\$datafile) || ' ' || (SELECT COUNT(*) FROM v\$datafile d JOIN v\$containers c ON c.con_id = d.con_id WHERE c.name = '$PDB') || ' ' || (SELECT value FROM v\$system_parameter WHERE name = 'db_files' AND con_id = 0) || ' ' || (SELECT MAX(file#) FROM v\$datafile) FROM dual;" | tr -d '\r' | sed 's/^ *//; s/ *$//'; }
# the status of the scenario's datafile in V\$DATAFILE of a database, or "none"
df_status() { local r; r=$(ora_sql "$1" <<<"SELECT status || '/' || enabled FROM v\$datafile WHERE name = '$DF';" | tr -d '\r' | sed 's/^ *//; s/ *$//' | { grep . || true; }) || return 1; echo "${r:-none}"; }
ts_status() { in_pdb <<<"SELECT status FROM dba_tablespaces WHERE tablespace_name = '$TS';" | tr -d '[:space:]'; }
file_absent() { rn "$1" test ! -e "$DF"; }
free_gb() { rn "$1" df -BG --output=avail "$DF_DIR" | tail -n1 | tr -d '[:space:]G'; }
dir_ok() { rn "$1" test -d "$DF_DIR"; }
net_state() { rn "$PRIMARY_HOST" systemctl show -p LoadState --value "$NET.timer" "$NET.service" | tr -s '\n' ' ' | sed 's/ *$//'; }
net_stop() {
  rn "$PRIMARY_HOST" systemctl stop "$NET.timer" "$NET.service" >/dev/null 2>&1
  rn "$PRIMARY_HOST" systemctl reset-failed "$NET.timer" "$NET.service" >/dev/null 2>&1
  [ "$(net_state)" = "not-found not-found" ]
}
# the count series of tablespaces of the PDB with a status (OFFLINE, READ ONLY), the maximum of the last minute, or empty
st_series() { vm_query "max(last_over_time(oracledb.tablespace.not_online.count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\",oracledb.tablespace.status=\"$1\"}[1m]))"; }
# datafile count series of the PDB on a database
cnt_series() { vm_query "max(last_over_time(oracledb.datafile.count{service.instance.id=\"$1\",oracledb.container.name=\"$PDB\"}[1m]))"; }
notonl_series() { vm_query "max(last_over_time(oracledb.datafile.not_online.count{service.instance.id=\"$1\",oracledb.container.name=\"$PDB\"}[1m]))"; }

drop_ts() {
  local out
  out=$(in_pdb <<SQL
DECLARE
  n NUMBER;
BEGIN
  SELECT COUNT(*) INTO n FROM dba_tablespaces WHERE tablespace_name = '$TS';
  IF n > 0 THEN EXECUTE IMMEDIATE 'DROP TABLESPACE $TS INCLUDING CONTENTS AND DATAFILES'; END IF;
END;
/
SQL
  ) || { log "drop_ts: $(grep -m1 -E 'ORA-|SP2-' <<<"$out")"; return 1; }
  ! grep -q -E 'ORA-|SP2-' <<<"$out" || { log "drop_ts: $(grep -m1 -E 'ORA-|SP2-' <<<"$out")"; return 1; }
}
gone() { [ "$(ts_count)" = 0 ] && file_absent "$PRIMARY_HOST"; }
stby_known() { [ "$(df_known "$STANDBY_SID")" = 1 ]; }
stby_gone() { file_absent "$STANDBY_HOST" && [ "$(df_known "$STANDBY_SID")" = 0 ]; }

eval "$(declare -f lab_precondition | sed '1s/^lab_precondition/base_pre/')"
lab_precondition() {
  local s a n
  base_pre || return 1
  case "${TS5_FIRE:-0}" in 0 | 1) ;; *) PRE_ERR="TS5_FIRE must be 0 or 1, not '${TS5_FIRE}'"; return 1 ;; esac
  sync_ok || { PRE_ERR="the pair is not SYNCHRONIZED (protection level and fast-start failover status)"; return 1; }
  SFM_P=$(param "$PRIMARY_SID" standby_file_management) || { PRE_ERR="cannot read standby_file_management of $PRIMARY_SID"; return 1; }
  SFM_S=$(param "$STANDBY_SID" standby_file_management) || { PRE_ERR="cannot read standby_file_management of $STANDBY_SID"; return 1; }
  { [ "$SFM_P" = AUTO ] && [ "$SFM_S" = AUTO ]; } || { PRE_ERR="STANDBY_FILE_MANAGEMENT is '$SFM_P' on $PRIMARY_SID and '$SFM_S' on $STANDBY_SID, not AUTO on both: a datafile dropped on the primary would stop redo apply on the standby"; return 1; }
  s=$(ora_sql "$PRIMARY_SID" <<<"SELECT open_mode FROM v\$containers WHERE name = '$PDB';" | tr -d '\r') || { PRE_ERR="cannot read $PDB of $PRIMARY_SID"; return 1; }
  [ "$s" = 'READ WRITE' ] || { PRE_ERR="$PDB on $PRIMARY_SID is '$s', not READ WRITE"; return 1; }
  DF_DIR=$(ora_sql "$PRIMARY_SID" <<<"SELECT SUBSTR(d.name, 1, INSTR(d.name, '/', -1) - 1) FROM v\$datafile d JOIN v\$containers c ON c.con_id = d.con_id WHERE c.name = '$PDB' AND d.name LIKE '%/system01.dbf';" | tr -d '[:space:]')
  [[ $DF_DIR =~ ^/[A-Za-z0-9_/.-]+$ ]] || { PRE_ERR="cannot read the datafile directory of $PDB (system01.dbf)"; return 1; }
  DF="$DF_DIR/lab_ts5_01.dbf"
  for s in "$PRIMARY_HOST" "$STANDBY_HOST"; do
    dir_ok "$s" || { PRE_ERR="$DF_DIR does not exist on $s"; return 1; }
    file_absent "$s" || { PRE_ERR="$DF already exists on $s"; return 1; }
    a=$(free_gb "$s")
    [[ $a =~ ^[0-9]+$ ]] && [ "$a" -ge 1 ] || { PRE_ERR="less than 1 GB free (or unreadable) in $DF_DIR on $s: '$a'"; return 1; }
  done
  n=$(ts_count) && [ "$n" = 0 ] || { PRE_ERR="tablespace $TS already exists in $PDB, or cannot be read ('$n'): not created by this run, not dropped"; return 1; }
  for s in "$PRIMARY_SID" "$STANDBY_SID"; do
    n=$(df_known "$s") && [ "$n" = 0 ] || { PRE_ERR="$DF is already known to $s, or cannot be read ('$n')"; return 1; }
  done
  n=$(not_online_ts) && [[ $n =~ ^[0-9]+$ ]] && [ "$n" = 0 ] || { PRE_ERR="a tablespace of $PRIMARY_SID is not ONLINE, or CDB_TABLESPACES cannot be read ('$n'): not ours, not touched"; return 1; }
  s=$(net_state)
  [ "$s" = "not-found not-found" ] || { PRE_ERR="the unit $NET.timer or $NET.service already exists on $PRIMARY_HOST (load states '$s'; stop it and reset-failed first)"; return 1; }
  [ "$(vm_query "(count(last_over_time(oracledb.tablespace.not_online.count{service.instance.id=\"$PRIMARY_SID\"}[10m])) or vector(0))")" = 0 ] 2>/dev/null \
    || { PRE_ERR="a series oracledb.tablespace.not_online.count has a sample in the last 10 minutes (a previous run, or a tablespace of someone else)"; return 1; }
  [ "$(vm_query "count(last_over_time(oracledb.user.open{service.instance.id=\"$PRIMARY_SID\"}[2m]))")" -ge 1 ] 2>/dev/null \
    || { PRE_ERR="the primary-only receiver (queries-primary.yaml) reports no oracledb.user.open for $PRIMARY_SID (deployed? lab:oracle:collector)"; return 1; }
  for s in "$PRIMARY_SID" "$STANDBY_SID"; do
    [ "$(vm_query "count(last_over_time(oracledb.datafile.count{service.instance.id=\"$s\"}[2m]))")" -ge 1 ] 2>/dev/null \
      || { PRE_ERR="no oracledb.datafile.count series for $s (queries.yaml deployed? lab:oracle:collector)"; return 1; }
  done
  for s in "$ALERT" "$ALERT2"; do
    [ "$(vm_query "(count(ALERTS{alertname=\"$s\",alertstate=~\"pending|firing\"}) or vector(0))")" = 0 ] 2>/dev/null \
      || { PRE_ERR="the alert $s is already pending or firing"; return 1; }
  done
  CNT0=$(df_counts "$PRIMARY_SID") || { PRE_ERR="cannot read V\$DATAFILE of $PRIMARY_SID"; return 1; }
  read -r a n s _ <<<"$CNT0"
  { [[ $a =~ ^[0-9]+$ ]] && [[ $s =~ ^[0-9]+$ ]] && [ "$s" -gt 0 ] && [ $((a * 2)) -le "$s" ]; } || { PRE_ERR="datafiles against db_files unreadable or already above 0.5 ('$CNT0' = total, in $PDB, db_files, highest)"; return 1; }
  LAG_BEFORE=$(lag_pair)
  log "$PDB open READ WRITE, every tablespace ONLINE, no $TS; datafiles on the primary (total, in $PDB, db_files, highest number) $CNT0; datafile directory $DF_DIR; lag before (transport apply) $LAG_BEFORE"
}

inject() {
  local t0 now a b c
  OH=$(oracle_home) && [ -n "$OH" ] || { FAILS+=("cannot resolve ORACLE_HOME of $PRIMARY_SID from /etc/oratab on $PRIMARY_HOST: nothing created"); return 1; }
  NET_TRIED=1
  START_AT=$(date +%s)
  # the net first: it covers a half-made state
  rn "$PRIMARY_HOST" systemd-run --unit="$NET" --collect --quiet --on-active="$NET_AFTER" --uid=oracle \
    --setenv=ORACLE_SID="$PRIMARY_SID" --setenv=ORACLE_HOME="$OH" --setenv=PATH="/usr/bin:/bin" --setenv=PDB="$PDB" --setenv=TS="$TS" \
    bash -c "$NET_SCRIPT" || { FAILS+=("systemd-run of the net timer $NET failed"); return 1; }
  TRIED=1
  in_pdb >/dev/null <<SQL || { FAILS+=("creating $TS failed"); return 1; }
CREATE TABLESPACE $TS DATAFILE '$DF' SIZE 5M AUTOEXTEND OFF;
SQL
  log "created $TS (5 MB, no autoextend, $DF)"
  # the datafile series: one more file in the PDB on both databases, the DB_FILES series equal to the parameter
  t0=$(date +%s)
  while :; do
    a=$(cnt_series "$PRIMARY_SID"); b=$(cnt_series "$STANDBY_SID")
    CNT1=$(df_counts "$PRIMARY_SID") || CNT1=""
    read -r _ n _ <<<"$CNT0"; read -r _ m _ <<<"$CNT1"
    if [[ $n =~ ^[0-9]+$ && $m =~ ^[0-9]+$ && $a =~ ^[0-9]+$ && $b =~ ^[0-9]+$ ]] && [ "$a" = "$m" ] && [ "$b" = "$m" ] && [ "$m" = $((n + 1)) ]; then break; fi
    now=$(date +%s)
    if [ $((now - t0)) -ge "$DETECT_WAIT" ]; then
      FAILS+=("after the create the datafile series did not read $((${n:-0} + 1)) files in $PDB on both databases within ${DETECT_WAIT}s (primary '$a', standby '$b', SQL '${m:-}')")
      return 1
    fi
    sleep 5
  done
  STBY_ST1=$(df_status "$STANDBY_SID") || STBY_ST1=""
  PRIM_ST1=$(df_status "$PRIMARY_SID") || PRIM_ST1=""
  log "the datafile series show one more file in $PDB on both databases ($m), V\$DATAFILE status primary $PRIM_ST1, standby $STBY_ST1"
  DBF_SQL=$(read -r _ _ d _ <<<"$CNT1"; echo "$d")
  DBF_VM=$(vm_query "max(last_over_time(oracledb.datafile.limit{service.instance.id=\"$PRIMARY_SID\"}[1m]))")
  { [[ $DBF_VM =~ ^[0-9]+$ && $DBF_SQL =~ ^[0-9]+$ ]] && [ "$DBF_VM" = "$DBF_SQL" ]; } || { FAILS+=("the DB_FILES series reads '$DBF_VM', the parameter '$DBF_SQL' (both must be numbers and equal)"); return 1; }
  # the fault: the tablespace goes offline (the run counts the time to detect from the start of inject, the create and the datafile checks included)
  in_pdb >/dev/null <<<"ALTER TABLESPACE $TS OFFLINE NORMAL;" || { FAILS+=("ALTER TABLESPACE $TS OFFLINE NORMAL failed"); return 1; }
  [ "$(ts_status)" = OFFLINE ] || { FAILS+=("DBA_TABLESPACES does not show $TS as OFFLINE after the statement"); return 1; }
  t0=$(date +%s)
  while :; do
    a=$(st_series OFFLINE)
    [ "$a" = 1 ] && break
    now=$(date +%s)
    if [ $((now - t0)) -ge "$DETECT_WAIT" ]; then
      FAILS+=("oracledb.tablespace.not_online.count with status OFFLINE for $PDB did not read 1 within ${DETECT_WAIT}s of the statement (read '$a')")
      return 1
    fi
    sleep 5
  done
  T_DETECT=$(now_ts)
  S_DETECT=$(secs "$T_INJECT" "$T_DETECT")
  DETECT_AT=$T_DETECT
  log "the offline series of $TS is read back ${S_DETECT}s after the start of the injection (the net timer, the create, the datafile checks and the OFFLINE statement are inside this figure)"
  return 0
}

after_detect() {
  local rc=0 base=${START_AT:-0} v i
  CNT2=$(df_counts "$PRIMARY_SID") || CNT2=""
  # the datafile of the offline tablespace: V$DATAFILE status, the not-online series, the standby's own view (recorded, not asserted)
  PRIM_ST2=$(df_status "$PRIMARY_SID") || PRIM_ST2=""
  STBY_ST2=$(df_status "$STANDBY_SID") || STBY_ST2=""
  for i in 1 2 3 4 5 6 7 8; do
    NOTONL_PEAK=$(notonl_series "$PRIMARY_SID"); [ "$NOTONL_PEAK" = 1 ] && break
    sleep 15
  done
  [ "$NOTONL_PEAK" = 1 ] || { FAILS+=("oracledb.datafile.not_online.count of $PDB on $PRIMARY_SID reads '${NOTONL_PEAK:-none}', not 1, 120 s after the offline statement (V\$DATAFILE status $PRIM_ST2)"); rc=1; }
  STBY_NOTONL=$(notonl_series "$STANDBY_SID"); STBY_NOTONL=${STBY_NOTONL:-none}
  log "datafile of $TS after the offline: primary $PRIM_ST2, standby $STBY_ST2; not-online series primary $NOTONL_PEAK, standby $STBY_NOTONL"
  # count over DB_FILES from the series (the rule's measure is the larger of the count and the highest file number over DB_FILES: with the lab file the highest number reads 100 and more, so the rule's ratio is about 0.5 here, below its 0.9)
  RATIO_VM=$(vm_query "max(sum by (service.instance.id) (last_over_time(oracledb.datafile.count{service.instance.id=\"$PRIMARY_SID\"}[1m])) / on(service.instance.id) max by (service.instance.id) (last_over_time(oracledb.datafile.limit{service.instance.id=\"$PRIMARY_SID\"}[1m])))")
  { [ -n "$RATIO_VM" ] && awk -v r="$RATIO_VM" 'BEGIN{exit !(r > 0 && r < 0.9)}'; } || { FAILS+=("the datafile ratio read from the series is '${RATIO_VM:-none}', not between 0 and 0.9"); rc=1; }
  # the rule: PENDING for the tablespace, exactly once, never firing before the hold (suite mode)
  for i in $(seq 1 $((PENDING_WAIT / 10))); do
    v=$(vm_query "count(last_over_time(ALERTS{alertname=\"$ALERT\",alertstate=~\"pending|firing\",oracledb.container.name=\"$PDB\"}[1m]))")
    [ "$v" = 1 ] && break
    sleep 10
  done
  PENDING_N=${v:-none}
  [ "$PENDING_N" = 1 ] || { FAILS+=("$ALERT is not pending or firing exactly once for $TS ($PENDING_N)"); rc=1; }
  if [ "${TS5_FIRE:-0}" != 1 ]; then
    v=$(vm_query "count(ALERTS{alertname=\"$ALERT\",alertstate=\"firing\"}) or vector(0)")
    [ "$v" = 0 ] || { FAILS+=("$ALERT is firing minutes into a 10 minute hold ($v)"); rc=1; }
    # READ ONLY is reported and not alerted: online, then read only; the offline series and the pending state end
    in_pdb >/dev/null <<<"ALTER TABLESPACE $TS ONLINE;" || { FAILS+=("ALTER TABLESPACE $TS ONLINE failed"); return 1; }
    in_pdb >/dev/null <<<"ALTER TABLESPACE $TS READ ONLY;" || { FAILS+=("ALTER TABLESPACE $TS READ ONLY failed"); return 1; }
    for i in $(seq 1 $((RO_WAIT / 10))); do
      RO_SEEN=$(st_series "READ ONLY")
      [ "$RO_SEEN" = 1 ] && break
      sleep 10
    done
    RO_SEEN=${RO_SEEN:-none}
    [ "$RO_SEEN" = 1 ] || { FAILS+=("oracledb.tablespace.not_online.count with status READ ONLY for $PDB reads '$RO_SEEN', not 1, ${RO_WAIT}s after READ ONLY"); rc=1; }
    wait_until 240 "the OFFLINE series of $PDB ended" offline_gone || { FAILS+=("the OFFLINE count of $PDB is still read 240 s after the tablespace left OFFLINE"); rc=1; }
    wait_until 240 "pending state of $ALERT for $TS ended while read only" pending_gone || { FAILS+=("$ALERT is still pending or firing for $TS 240 s after the tablespace left OFFLINE"); rc=1; }
    FIRED_IN_RO=$(vm_query "count(last_over_time(ALERTS{alertname=\"$ALERT\",alertstate=\"firing\"}[$(( $(date +%s) - base + 60 ))s])) or vector(0)")
    [ "$FIRED_IN_RO" = 0 ] || { FAILS+=("$ALERT fired during the run ($FIRED_IN_RO)"); rc=1; }
    PENDING_RO=$(vm_query "count(ALERTS{alertname=\"$ALERT\",alertstate=~\"pending|firing\",oracledb.container.name=\"$PDB\"}) or vector(0)")
    [ "$PENDING_RO" = 0 ] || { FAILS+=("$ALERT is pending for $TS while it is READ ONLY ($PENDING_RO)"); rc=1; }
  fi
  v=$(vm_query "(count(ALERTS{alertname=\"$ALERT2\",alertstate=~\"pending|firing\"}) or vector(0))")
  [ "$v" = 0 ] || { FAILS+=("$ALERT2 is pending or firing ($v) with 12 of 200 files"); rc=1; }
  LAG_DURING=$(lag_pair)
  return "$rc"
}

pending_gone() { [ "$(vm_query "(count(ALERTS{alertname=\"$ALERT\",alertstate=~\"pending|firing\",oracledb.container.name=\"$PDB\"}) or vector(0))")" = 0 ]; }
status_gone() { [ "$(vm_query "(count(last_over_time(oracledb.tablespace.not_online.count{service.instance.id=\"$PRIMARY_SID\"}[1m])) or vector(0))")" = 0 ]; }
offline_gone() { [ "$(vm_query "(count(last_over_time(oracledb.tablespace.not_online.count{service.instance.id=\"$PRIMARY_SID\",oracledb.tablespace.status=\"OFFLINE\"}[1m])) or vector(0))")" = 0 ]; }
revert() {
  local rc=0 dropped=""
  [ -n "$NET_TRIED" ] || return 0
  STOP_AT=$(date +%s)
  if [ -n "$TRIED" ]; then
    retry drop_ts || { FAILS+=("dropping $TS in $PDB failed three times: $DF (5 MB) may be left on $PRIMARY_HOST and $STANDBY_HOST"); rc=1; }
    wait_until 60 "$TS and its datafile gone on the primary" gone || { FAILS+=("$TS or $DF still present on the primary 60 s after the drop"); rc=1; }
    # a create cut short by Ctrl-C may still be running in the remote sqlplus: look again after a pause
    sleep 10
    if ! gone; then
      log "objects appeared after the first drop (an interrupted create finished late): dropping again"
      retry drop_ts || { FAILS+=("the second drop of $TS in $PDB failed three times"); rc=1; }
      wait_until 60 "$TS and its datafile gone on the primary (second drop)" gone || { FAILS+=("$TS or $DF still present on the primary 60 s after the second drop"); rc=1; }
    fi
    PRIM_FILE_AFTER=$(file_absent "$PRIMARY_HOST" && echo absent || echo present)
    log "dropped; datafile on the primary: $PRIM_FILE_AFTER"
    # the drop reaches the standby by redo: switch a log so that it is shipped now
    log_switch || true
    wait_until 180 "the datafile gone on the standby" stby_gone || { FAILS+=("$DF still present or known on $STANDBY_SID 180 s after the drop (redo apply stopped on the missing file operation?)"); rc=1; }
    STBY_FILE_AFTER=$(stby_gone && echo absent || echo present)
    CNT2=${CNT2:-}
  fi
  [ "$rc" != 0 ] || dropped=1
  if [ "$rc" = 0 ]; then
    retry net_stop || { FAILS+=("stopping the net timer $NET failed three times (it drops $TS itself $NET_AFTER s after the start)"); rc=1; }
  else
    FAILS+=("the net timer $NET is left armed: a drop did not succeed, it retries it $NET_AFTER s after the start")
  fi
  wait_until 300 "pair healthy" healthy_pair || { FAILS+=("pair not healthy after the drop"); rc=1; }
  LAG_AFTER=$(lag_pair)
  CNT3=$(df_counts "$PRIMARY_SID") || CNT3=""
  # the status series ends one collection after the drop and the pending state one minute after the last sample;
  # not after a failed drop: the series stays, the wait could only time out, and the failure is already recorded
  if [ -n "$dropped" ]; then
    if wait_until "$RESOLVE_TIMEOUT" "pending state of $ALERT for $TS ended" pending_gone && wait_until "$RESOLVE_TIMEOUT" "status series of $TS ended" status_gone; then
      GONE_AFTER=$(($(date +%s) - STOP_AT))
    else
      FAILS+=("$ALERT is still pending or firing for $TS, or its status series still read, ${RESOLVE_TIMEOUT}s after the drop")
      rc=1
    fi
  fi
  return "$rc"
}

extra_checks() {
  local a=${START_AT:-} b=${STOP_AT:-} ss sc sn hb hbs err
  [ -n "$a" ] && [ -n "$b" ] || return 0
  ss=$(series_stats "oracledb.tablespace.not_online.count{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 15) || ss=null
  sc=$(series_stats "oracledb.datafile.count{service.instance.id=~\"$PRIMARY_SID|$STANDBY_SID\",oracledb.container.name=\"$PDB\"}" "$a" "$b" 15) || sc=null
  sn=$(series_stats "oracledb.datafile.not_online.count{service.instance.id=~\"$PRIMARY_SID|$STANDBY_SID\",oracledb.container.name=\"$PDB\"}" "$a" "$b" 15) || sn=null
  hb=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 15) || hb=null
  hbs=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$STANDBY_SID\"}" "$a" "$b" 15) || hbs=null
  err=$(collector_errors "$START_AT" "$b") || err=null
  EXTRA_JSON=$(jq -n -c --argjson s0 "$START_AT" --argjson b "$b" --argjson ss "${ss:-null}" --argjson sc "${sc:-null}" --argjson sn "${sn:-null}" \
    --argjson hb "${hb:-null}" --argjson hbs "${hbs:-null}" --argjson err "${err:-null}" --arg pdb "$PDB" --arg ts "$TS" --arg df "$DF" \
    --arg c0 "${CNT0:-}" --arg c1 "${CNT1:-}" --arg c2 "${CNT2:-}" --arg c3 "${CNT3:-}" --arg p1 "${PRIM_ST1:-}" --arg p2 "${PRIM_ST2:-}" --arg s1 "${STBY_ST1:-}" --arg s2 "${STBY_ST2:-}" \
    --arg notonl "$NOTONL_PEAK" --arg snot "$STBY_NOTONL" --arg ro "$RO_SEEN" --arg pend "$PENDING_N" --arg pendro "$PENDING_RO" --arg fired "$FIRED_IN_RO" \
    --arg dbfs "$DBF_SQL" --arg dbfv "$DBF_VM" --arg ratio "$RATIO_VM" --arg gone "$GONE_AFTER" --arg dat "$DETECT_AT" --argjson fire "${TS5_FIRE:-0}" --arg kind "$([ "${TS5_FIRE:-0}" = 1 ] && echo alert || echo series)" \
    --arg pf "$PRIM_FILE_AFTER" --arg sf "$STBY_FILE_AFTER" --arg l0 "$LAG_BEFORE" --arg l1 "$LAG_DURING" --arg l2 "$LAG_AFTER" \
    '{pdb: $pdb, tablespace: $ts, datafile: $df, start_epoch: $s0, stop_epoch: $b, held_s: ($b - $s0), detect_kind: $kind, detected_series_at: $dat, ts5_fire: $fire,
      datafiles_primary_total_pdb_dbfiles_highest: {before: $c0, after_create: $c1, while_offline: $c2, after_drop: $c3},
      v_datafile_status_enabled: {primary_online: $p1, primary_offline: $p2, standby_online: $s1, standby_offline: $s2},
      oracledb_receiver: {not_online_primary_peak: $notonl, not_online_standby_series: $snot, read_only_seen: $ro, db_files_parameter: $dbfs, db_files_series: $dbfv,
        ratio_series: $ratio, rule_pending_series_count: $pend, rule_pending_while_read_only: $pendro, rule_firing_count_in_run: $fired, pending_and_series_ended_s_after_drop: $gone,
        status_series: $ss, datafile_count_series: $sc, not_online_series: $sn},
      datafile_after_drop: {primary: $pf, standby: $sf},
      heartbeat_primary: $hb, heartbeat_standby: $hbs, collector_log: $err,
      lag_transport_apply_s: {before: $l0, during: $l1, after_stop: $l2}}')
  log "extra: $EXTRA_JSON"
}
run_scenario tablespace-offline
