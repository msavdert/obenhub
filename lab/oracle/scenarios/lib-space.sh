# shellcheck shell=bash disable=SC2034,SC2016
# Shared by temp-exhausted.sh and undo-exhausted.sh (source after lib.sh): the
# pre-flight and the helpers for a lab-only fixed-size tablespace in PDB19 of
# the CDB19 primary (ADR 0010 tier 1, group 6). Nothing here carries a
# password: the lab user has no authentication and is never logged in as; the
# sessions are bequeath sysdba (OS authentication) or scheduler jobs of that
# user.
#
# Callers set PDB, TS, OWNER, DF (the datafile path, built by space_prepare in
# DF_DIR) before the pre-flight and call space_prepare from lab_precondition.

# in_pdb_n: in_pdb with the output reduced to a trimmed single line
pdb_val() { in_pdb | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//'; }
sfm_of() { ora_sql "$1" <<<"SELECT value FROM v\$parameter WHERE name = 'standby_file_management';" | tr -d '[:space:]'; }
# existence of the lab objects of this run, in PDB19 and on disk
ts_count() { in_pdb <<<"SELECT COUNT(*) FROM dba_tablespaces WHERE tablespace_name = '$TS';" | tr -d '[:space:]'; }
user_count() { in_pdb <<<"SELECT COUNT(*) FROM dba_users WHERE username = '$OWNER';" | tr -d '[:space:]'; }
df_dir_ok() { rn "$1" test -d "$DF_DIR"; }
df_absent() { rn "$1" test ! -e "$DF"; }
df_free_gb() { rn "$1" df -BG --output=avail "$DF_DIR" | tail -n1 | tr -d '[:space:]G'; }
# file known to the control file of SID (a datafile or a tempfile of that name)
file_known() { ora_sql "$1" <<<"SELECT (SELECT COUNT(*) FROM v\$datafile WHERE name = '$DF') + (SELECT COUNT(*) FROM v\$tempfile WHERE name = '$DF') FROM dual;" | tr -d '[:space:]'; }
# suspended resumable statements of PDB19 as the primary's own view counts them
suspended_in_pdb() { in_pdb <<<"SELECT COUNT(*) FROM dba_resumable WHERE status = 'SUSPENDED';" | tr -d '[:space:]'; }
# kill_module MODULE: kill every session of PDB19 whose MODULE is MODULE (the lab sessions set it with DBMS_APPLICATION_INFO)
kill_module() {
  in_pdb >/dev/null <<SQL
BEGIN
  FOR r IN (SELECT sid, serial# FROM v\$session WHERE module LIKE '$1') LOOP
    BEGIN
      EXECUTE IMMEDIATE 'ALTER SYSTEM KILL SESSION ''' || r.sid || ',' || r.serial# || ''' IMMEDIATE';
    EXCEPTION WHEN OTHERS THEN NULL;
    END;
  END LOOP;
END;
/
SQL
}
# alert_log_path: the text alert log of the primary instance
alert_log_path() { ora_sql "$PRIMARY_SID" <<<"SELECT value || '/alert_' || instance_name || '.log' FROM v\$diag_info, v\$instance WHERE name = 'Diag Trace';" | tr -d '[:space:]'; }
# alert_count PATTERN: lines of the alert log that match the extended regex
alert_count() { rn "$PRIMARY_HOST" grep -c -E "$1" "$ALERT_LOG" || true; }

# space_prepare FILE_NAME: shared pre-flight (call after the base one);
# sets PRE_ERR, DF_DIR, DF, ALERT_LOG, SFM_P, SFM_S, LAG_BEFORE
space_prepare() {
  local s a b
  sync_ok || { PRE_ERR="the pair is not SYNCHRONIZED (protection level and fast-start failover status)"; return 1; }
  SFM_P=$(sfm_of "$PRIMARY_SID") || { PRE_ERR="cannot read standby_file_management of $PRIMARY_SID"; return 1; }
  SFM_S=$(sfm_of "$STANDBY_SID") || { PRE_ERR="cannot read standby_file_management of $STANDBY_SID"; return 1; }
  { [ "$SFM_P" = AUTO ] && [ "$SFM_S" = AUTO ]; } || { PRE_ERR="STANDBY_FILE_MANAGEMENT is '$SFM_P' on $PRIMARY_SID and '$SFM_S' on $STANDBY_SID, not AUTO on both"; return 1; }
  s=$(ora_sql "$PRIMARY_SID" <<<"SELECT open_mode FROM v\$containers WHERE name = '$PDB';" | tr -d '\r') || { PRE_ERR="cannot read $PDB of $PRIMARY_SID"; return 1; }
  [ "$s" = 'READ WRITE' ] || { PRE_ERR="$PDB on $PRIMARY_SID is '$s', not READ WRITE"; return 1; }
  DF_DIR=$(ora_sql "$PRIMARY_SID" <<<"SELECT SUBSTR(d.name, 1, INSTR(d.name, '/', -1) - 1) FROM v\$datafile d JOIN v\$containers c ON c.con_id = d.con_id WHERE c.name = '$PDB' AND d.name LIKE '%/system01.dbf';" | tr -d '[:space:]')
  [[ $DF_DIR =~ ^/[A-Za-z0-9_/.-]+$ ]] || { PRE_ERR="cannot read the datafile directory of $PDB (system01.dbf)"; return 1; }
  DF="$DF_DIR/$1"
  for s in "$PRIMARY_HOST" "$STANDBY_HOST"; do
    df_dir_ok "$s" || { PRE_ERR="$DF_DIR does not exist on $s"; return 1; }
    df_absent "$s" || { PRE_ERR="$DF already exists on $s"; return 1; }
    a=$(df_free_gb "$s")
    [[ $a =~ ^[0-9]+$ ]] && [ "$a" -ge 1 ] || { PRE_ERR="less than 1 GB free (or unreadable) in $DF_DIR on $s: '$a'"; return 1; }
  done
  [ "$(ts_count)" = 0 ] || { PRE_ERR="tablespace $TS already exists in $PDB (not created by this run, not dropped)"; return 1; }
  [ "$(user_count)" = 0 ] || { PRE_ERR="user $OWNER already exists in $PDB (not created by this run, not dropped)"; return 1; }
  b=$(file_known "$PRIMARY_SID"); [ "$b" = 0 ] || { PRE_ERR="$DF is already known to $PRIMARY_SID ($b)"; return 1; }
  b=$(file_known "$STANDBY_SID"); [ "$b" = 0 ] || { PRE_ERR="$DF is already known to $STANDBY_SID ($b)"; return 1; }
  [ "$(suspended_in_pdb)" = 0 ] || { PRE_ERR="a resumable statement is already suspended in $PDB: not ours"; return 1; }
  [ "$(vm_query "count(last_over_time(oracledb.resumable.suspended{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}[2m]))")" -ge 1 ] 2>/dev/null || { PRE_ERR="the receiver reports no oracledb.resumable.suspended for $PDB of $PRIMARY_SID (queries-primary.yaml deployed? lab:oracle:collector)"; return 1; }
  ALERT_LOG=$(alert_log_path)
  if ! [[ $ALERT_LOG =~ ^/[A-Za-z0-9_/.-]+$ ]] || ! rn "$PRIMARY_HOST" test -r "$ALERT_LOG"; then
    PRE_ERR="cannot find the alert log of $PRIMARY_SID ('$ALERT_LOG')"; return 1
  fi
  LAG_BEFORE=$(lag_pair)
  log "$PDB datafile directory $DF_DIR; standby_file_management $SFM_P / $SFM_S; lag before (transport apply) $LAG_BEFORE"
}

# ts_alert_severity TABLESPACE SINCE: the severity ("critical" or "warning") of the first delivered firing
# OracleTablespaceUsageHigh notification since SINCE whose alert carries tablespace_name=TABLESPACE; empty when none.
# The alert is tied to the lab tablespace by its label, not by the alertname alone.
ts_alert_severity() {
  # severity from the labels of the alert for TABLESPACE itself, not from the whole notification text: the
  # warning tier's description says "critical at 95 %", and one notification can group several tablespaces
  vl "_time:>$2 status:=firing commonLabels.alertname:=OracleTablespaceUsageHigh commonLabels.service_instance_id:=$PRIMARY_SID alerts:~\"tablespace_name.{1,6}$1\" | sort by (_time) | limit 20 | fields alerts" 2>/dev/null \
    | jq -r --arg ts "$1" '.alerts | fromjson | .[] | select(.status == "firing" and .labels.tablespace_name == $ts) | .labels.severity // empty' 2>/dev/null \
    | grep -m1 -E '^(critical|warning)$'
}
ts_alert_seen() { [ -n "$(ts_alert_severity "$1" "$2")" ]; }
