# shellcheck shell=bash
# Shared by provision.sh and cdb26-check.sh; sourced, never run. The caller has
# set $dir (lab/oracle), sourced lab/pgha/lab-config.sh and pair.sh, and set
# -euo pipefail. It provides:
#   mon_env           lab/oracle/.env (gen-env.sh adds missing keys, keeps values),
#                     MON_PW and DG_PW: the 30 characters Oracle allows
#                     (ORA-00972) of the 32 hex characters gen-env.sh writes
#   log, oh, sysdba   progress line, Oracle home of a SID, SQL as SYSDBA over ssh
#   mon_sql           the SQL that converges the profile and the users
# shellcheck disable=SC2029,SC2154  # remote command lines are built here on purpose; $dir is the caller's

mon_env() {
  "$dir/../scripts/gen-env.sh" "$dir/.env" ORA_MON_PASSWORD ORA_DG_PASSWORD
  set -a
  # shellcheck source=/dev/null
  . "$dir/.env"
  set +a
  MON_PW=${ORA_MON_PASSWORD:0:30}
  DG_PW=${ORA_DG_PASSWORD:0:30}
  local pw
  for pw in "$MON_PW" "$DG_PW"; do
    # hex only: the value is embedded in SQL and in a data source URL unquoted
    case "$pw" in *[!0-9a-f]*|"") echo "${0##*/}: passwords in .env must be hex (gen-env.sh)" >&2; return 1 ;; esac
    [ "${#pw}" -eq 30 ] || { echo "${0##*/}: passwords in .env must have at least 30 characters" >&2; return 1; }
  done
}

SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10)
log() { echo "[$1] $2"; }

# oh <host> <sid>: the Oracle home of a SID from /etc/oratab
oh() { ssh -n "${SSH_OPTS[@]}" "$1" "awk -F: -v s='$2' '\$1==s {print \$2}' /etc/oratab"; }

# sysdba <host> <sid> < sql: run SQL as SYSDBA through the local bequeath
sysdba() {
  local home; home="$(oh "$1" "$2")"
  [ -n "$home" ] || { echo "${0##*/}: $2 not in /etc/oratab on $1" >&2; return 1; }
  ssh "${SSH_OPTS[@]}" "$1" "sudo -u oracle env ORACLE_SID=$2 ORACLE_HOME=$home $home/bin/sqlplus -s -L / as sysdba"
}

# The views follow the oracledb receiver README at contrib v0.164.0: instance
# detection, metrics and per-PDB metrics (CONTAINER=ALL). ASM, the events
# and the PDB-connection views are left out: the lab has no ASM and connects
# to the root. The second block is every view the sql_query queries of
# packs/oracledb-dg and packs/oracledb-backup read, so that a login as
# $MON_USER alone (an install with no standby, deploy/oracle/monitoring-user.sql)
# runs them; the lab's collector reads them as $DG_USER AS SYSDG. The one
# event the lab runs, db.server.top_query, has its own list below (TOPQUERY_VIEWS).
MON_VIEWS="V_\$INSTANCE V_\$DATABASE V_\$DATAFILE V_\$SESSION V_\$SYSSTAT V_\$RESOURCE_LIMIT
V_\$OSSTAT V_\$SGAINFO V_\$CON_SYSSTAT V_\$CON_SYSMETRIC V_\$CONTAINERS
DBA_TABLESPACES DBA_DATA_FILES DBA_TABLESPACE_USAGE_METRICS
CDB_TABLESPACE_USAGE_METRICS CDB_TABLESPACES CDB_DATA_FILES
CDB_CONSTRAINTS CDB_CONS_COLUMNS CDB_INDEXES CDB_IND_COLUMNS CDB_IND_PARTITIONS
CDB_IND_SUBPARTITIONS CDB_INVALID_OBJECTS CDB_PROFILES CDB_RESUMABLE CDB_SCHEDULER_JOBS
CDB_SCHEDULER_JOB_RUN_DETAILS CDB_SCHEDULER_RUNNING_JOBS CDB_SEGMENTS
CDB_SEQUENCES CDB_TAB_STATISTICS CDB_USERS DBA_REGISTRY_SQLPATCH DBA_USERS
V_\$ARCHIVE_DEST_STATUS V_\$ARCHIVE_GAP V_\$BACKUP_DATAFILE V_\$CONTROLFILE
V_\$DATABASE_BLOCK_CORRUPTION V_\$DATAGUARD_PROCESS V_\$DATAGUARD_STATS
V_\$DIAG_INCIDENT V_\$EVENT_HISTOGRAM V_\$IR_FAILURE V_\$LOG V_\$LOG_HISTORY
V_\$PGASTAT V_\$RECOVERY_FILE_DEST V_\$RECOVER_FILE V_\$RESTORE_POINT
V_\$RMAN_BACKUP_JOB_DETAILS V_\$RMAN_STATUS V_\$RSRC_CONSUMER_GROUP V_\$RSRC_PLAN
V_\$RSRC_PLAN_HISTORY V_\$SESSTAT V_\$SGASTAT V_\$SGA_DYNAMIC_COMPONENTS
V_\$SGA_RESIZE_OPS V_\$SPPARAMETER V_\$SQL V_\$SQLAREA V_\$SQLSTATS V_\$STATNAME
V_\$SYSAUX_OCCUPANTS V_\$SYSTEM_EVENT V_\$SYSTEM_PARAMETER V_\$SYSTEM_WAIT_CLASS
V_\$SORT_USAGE V_\$THREAD V_\$TRANSACTION"

# The views the db.server.top_query event needs on top of MON_VIEWS (receiver README at
# contrib v0.166.0, "db.server.top_query" and "CDB-root connections": V$SQL, V$SQL_PLAN_STATISTICS_ALL,
# CDB_PROCEDURES; V$SESSION and V$CONTAINERS are in MON_VIEWS). C##OBENHUB_MON has none of
# them: ORA-00942 on each, run as that user on CDB19 on 2026-12-09 (obenhub-runs/t2g7/m9.log).
# Not part of MON_VIEWS and not in deploy/oracle/monitoring-user.sql: the event is off in the
# pack, and V$SQL holds the text of every statement of every session, so only the lab, which
# turns the event on in lab/oracle/files/otelcol-obs.yaml, grants it (scripts/check-oracle-user-sql.py
# compares MON_VIEWS and the x() statements only). Plain GRANT statements, idempotent.
TOPQUERY_VIEWS="V_\$SQL V_\$SQL_PLAN_STATISTICS_ALL CDB_PROCEDURES"

# topquery_sql: the SQL that grants TOPQUERY_VIEWS to $MON_USER in every container (run as
# SYSDBA in the root of an open primary; reaches the standby by redo). Needs mon_env first.
topquery_sql() {
  local v
  printf 'whenever sqlerror exit failure\nset feedback off verify off define off\n'
  for v in $TOPQUERY_VIEWS; do
    printf 'GRANT SELECT ON SYS.%s TO "%s" CONTAINER=ALL;\n' "$v" "$MON_USER"
  done
  printf 'exit\n'
}

# mon_sql <sid> <host> <with_dg 0|1> <reset 0|1>: the PL/SQL block that
# converges profile $MON_PROFILE and user $MON_USER (CREATE SESSION, SELECT on
# MON_VIEWS, CONTAINER_DATA=ALL) on an open primary; with_dg=1 adds $DG_USER
# and its SYSDG grant (the CDB19 pair). Needs mon_env first.
mon_sql() {
  local sid=$1 host=$2 with_dg=$3 reset=$4 v grants="" dg_ensure="" dg_sysdg=""
  for v in $MON_VIEWS; do
    grants="$grants  x('GRANT SELECT ON SYS.$v TO \"$MON_USER\" CONTAINER=ALL');
"
  done
  if [ "$with_dg" = 1 ]; then
    dg_ensure="
  ensure_user('$DG_USER', '$DG_PW');"
    dg_sysdg="
  SELECT COUNT(*) INTO n FROM v\$pwfile_users WHERE username = '$DG_USER' AND sysdg = 'TRUE';
  IF n = 0 THEN
    x('GRANT SYSDG TO \"$DG_USER\" CONTAINER=ALL');
    dbms_output.put_line('granted SYSDG to $DG_USER');
  END IF;"
  fi
  cat <<SQL
whenever sqlerror exit failure
set feedback off verify off define off serveroutput on
DECLARE
  n NUMBER;
  PROCEDURE x(s VARCHAR2) IS BEGIN EXECUTE IMMEDIATE s; END;
  PROCEDURE ensure_user(u VARCHAR2, pw VARCHAR2) IS
  BEGIN
    SELECT COUNT(*) INTO n FROM dba_users WHERE username = u;
    IF n = 0 THEN
      x('CREATE USER "' || u || '" IDENTIFIED BY "' || pw || '" PROFILE "$MON_PROFILE" ACCOUNT UNLOCK CONTAINER=ALL');
      dbms_output.put_line('created user ' || u);
    ELSIF $reset = 1 THEN
      x('ALTER USER "' || u || '" IDENTIFIED BY "' || pw || '" ACCOUNT UNLOCK CONTAINER=ALL');
      dbms_output.put_line('reset password of ' || u);
    END IF;
    x('ALTER USER "' || u || '" PROFILE "$MON_PROFILE" CONTAINER=ALL');
  END;
BEGIN
  -- pair.sh names the primary; after a switchover it must be edited first
  SELECT COUNT(*) INTO n FROM v\$database WHERE database_role = 'PRIMARY' AND open_mode = 'READ WRITE';
  IF n = 0 THEN
    raise_application_error(-20001, '$sid on $host is not an open primary; check pair.sh');
  END IF;
  SELECT COUNT(*) INTO n FROM dba_profiles WHERE profile = '$MON_PROFILE';
  IF n = 0 THEN
    x('CREATE PROFILE "$MON_PROFILE" LIMIT PASSWORD_LIFE_TIME UNLIMITED CONTAINER=ALL');
    dbms_output.put_line('created profile $MON_PROFILE');
  END IF;
  x('ALTER PROFILE "$MON_PROFILE" LIMIT PASSWORD_LIFE_TIME UNLIMITED PASSWORD_GRACE_TIME UNLIMITED'
    || ' PASSWORD_REUSE_TIME UNLIMITED PASSWORD_REUSE_MAX UNLIMITED CONTAINER=ALL');
  ensure_user('$MON_USER', '$MON_PW');$dg_ensure
  x('GRANT CREATE SESSION TO "$MON_USER" CONTAINER=ALL');
$grants  x('GRANT SELECT ON AUDSYS.CDB_UNIFIED_AUDIT_TRAIL TO "$MON_USER" CONTAINER=ALL');
  x('ALTER USER "$MON_USER" SET CONTAINER_DATA=ALL CONTAINER=CURRENT');$dg_sysdg
END;
/
exit
SQL
}
