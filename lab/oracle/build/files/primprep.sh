#!/bin/bash
# shellcheck disable=SC2086  # text ported from the owner's runbook: SIDs and fixed paths, no spaces
# Primary prerequisites for Data Guard, one SID (arg 1). Ported from the
# primprep.sh of the owner's runbook "Oracle Data Guard - 19c Lab with Broker
# FSFO and Observer" (step 7); the home comes from /etc/oratab instead of
# oraenv. No set -u: the runbook found scripts that source a profile exit
# silently under it.
SID=$1
[ -n "$SID" ] || { echo "usage: primprep.sh SID" >&2; exit 2; }
export ORACLE_SID=$SID ORACLE_BASE=/u01/app/oracle TNS_ADMIN=/u01/app/oracle/network/admin
ORACLE_HOME=$(awk -F: -v s="$SID" '$1==s {print $2}' /etc/oratab)
[ -n "$ORACLE_HOME" ] || { echo "$SID is not in /etc/oratab" >&2; exit 1; }
export ORACLE_HOME PATH=$ORACLE_HOME/bin:$PATH
sqlplus -s / as sysdba <<SQL
whenever sqlerror exit failure
set lines 200 pages 100 feed on serveroutput on
alter database force logging;
declare
  n number; sz number; c number;
begin
  select count(*), max(bytes) into n, sz from v\$log where thread#=1;
  select count(*) into c from v\$standby_log;
  for i in c+1 .. n+1 loop
    execute immediate 'alter database add standby logfile thread 1 ''/u02/oradata/$SID/srl0'||i||'.log'' size '||sz;
    dbms_output.put_line('added SRL '||i||' size '||sz);
  end loop;
end;
/
alter system set standby_file_management=AUTO scope=both;
alter system set dg_broker_start=TRUE scope=both;
alter database flashback on;
set feed off
col member for a50
select group#, thread#, bytes/1024/1024 mb, status from v\$standby_log;
select name, db_unique_name, log_mode, force_logging, flashback_on from v\$database;
SQL
rc=$?
# RMAN-08591 (invalid archived log deletion policy) is expected while no standby exists yet
rman target / <<RMN > /tmp/rman_cfg_$SID.log
configure archivelog deletion policy to applied on all standby;
RMN
grep -E 'RMAN-|ORA-' /tmp/rman_cfg_$SID.log
rm -f /tmp/rman_cfg_$SID.log
echo "primprep $SID rc=$rc"
exit $rc
