#!/bin/bash
# shellcheck disable=SC2086,SC2034  # text ported from the owner's runbook: SIDs and fixed paths, no spaces
# VM 111 (standby site). Starts the listener from the 19c home and every database marked Y in /etc/oratab.
# Not dbstart: its plain "startup" opens a physical standby READ ONLY (Active Data Guard), and it does a
# "shutdown abort" + startup on an instance that is already running. Here:
#  - an instance whose pmon is already running is left alone;
#  - every database is started MOUNTED; only a database whose role is PRIMARY (e.g. after a failover) is opened.
# The broker (dg_broker_start=TRUE) starts redo apply on the mounted standbys.
# build: from the owner's runbook (step 12), unchanged except the home.
export ORACLE_BASE=/u01/app/oracle
export TNS_ADMIN=$ORACLE_BASE/network/admin
LSNR_HOME=@LSNR_HOME@
LOG=$ORACLE_BASE/diag/start_all.log
exec >>$LOG 2>&1
echo "== start_all $(date -u '+%F %T UTC')"
ORACLE_HOME=$LSNR_HOME $LSNR_HOME/bin/lsnrctl status >/dev/null 2>&1 || { ORACLE_HOME=$LSNR_HOME $LSNR_HOME/bin/lsnrctl start >/dev/null; echo "listener started"; }
grep -E '^[A-Za-z0-9_]+:[^:]+:Y' /etc/oratab | while IFS=: read -r SID OH FLAG; do
  if pgrep -f "^ora_pmon_${SID}\$" >/dev/null; then echo "$SID already running, left alone"; continue; fi
  export ORACLE_SID=$SID ORACLE_HOME=$OH
  ROLE=$($OH/bin/sqlplus -s / as sysdba <<SQL | tr -d '[:space:]'
whenever sqlerror exit failure
set heading off feedback off pages 0
startup mount
select database_role from v\$database;
SQL
)
  ROLE=${ROLE##*mounted.}; echo "$SID mounted, role=$ROLE"
  case $ROLE in
    *PRIMARY) $OH/bin/sqlplus -s / as sysdba <<< "alter database open;"; echo "$SID opened (primary)";;
    *STANDBY) echo "$SID left MOUNTED (standby, apply started by the broker)";;
    *) echo "$SID: unexpected output: $ROLE";;
  esac
done
exit 0
