#!/bin/bash
# Starts the listener from the newest home and every database marked Y in /etc/oratab.
# Live text of ora-au-lab (dbstart) plus one guard, a guess of this build: dbstart
# restarts an instance that is already running (observed on the standby host in the
# runbook), so with any instance up only the listener is made sure of. That lets
# build.sh run "systemctl enable --now" while the databases are up.
export ORACLE_BASE=/u01/app/oracle
export TNS_ADMIN=$ORACLE_BASE/network/admin
LSNR_HOME=@LSNR_HOME@
if pgrep -f '^ora_pmon_' >/dev/null; then
  ORACLE_HOME=$LSNR_HOME $LSNR_HOME/bin/lsnrctl status >/dev/null 2>&1 || ORACLE_HOME=$LSNR_HOME $LSNR_HOME/bin/lsnrctl start >/dev/null
  exit 0
fi
$LSNR_HOME/bin/dbstart $LSNR_HOME
