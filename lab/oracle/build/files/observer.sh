#!/bin/bash
# shellcheck disable=SC2086,SC2015,SC2034  # text ported from the owner's runbook: SIDs and fixed paths, no spaces
# FSFO observer control for one broker configuration. Usage: observer.sh start|stop|status <cdb19|cdb19b>
# Credentials come from the wallet in /u01/app/oracle/dg/wallet (sqlnet.ora WALLET_OVERRIDE), no password here.
# build: from the owner's runbook (step 11), unchanged except the home (@HOME19@ is filled in by build.sh).
ACTION=$1; CFG=$2
export ORACLE_BASE=/u01/app/oracle
export ORACLE_HOME=@HOME19@
export TNS_ADMIN=$ORACLE_BASE/network/admin
export PATH=$ORACLE_HOME/bin:/usr/bin:/bin
case $CFG in
  cdb19)  IDS="@PRIMARY_SID@ @STANDBY_SID@" ;;
  cdb19b) IDS="@PRIMARY2_SID@ @STANDBY2_SID@" ;;
  *) echo "unknown configuration $CFG"; exit 2 ;;
esac
DIR=$ORACLE_BASE/dg/$CFG
FSFO=$DIR/fsfo.dat
LOG=$DIR/observer.log
running() { pgrep -u oracle -f "$FSFO" >/dev/null; }
case $ACTION in
start)
  if running; then echo "observer for $CFG already running"; exit 0; fi
  # members may still be starting after a host boot: try both connect identifiers for up to ~10 minutes
  for try in $(seq 1 20); do
    for id in $IDS; do
      if dgmgrl -silent /@$id "show configuration" >/dev/null 2>&1; then
        dgmgrl -silent /@$id "start observer in background file is '$FSFO' logfile is '$LOG' connect identifier is $id"
        sleep 10
        if running; then echo "observer for $CFG started via $id"; exit 0; fi
      fi
    done
    sleep 30
  done
  echo "observer for $CFG could not be started"; exit 1 ;;
stop)
  for id in $IDS; do
    dgmgrl -silent /@$id "stop observer" && break
  done
  sleep 5
  running && pkill -u oracle -f "$FSFO"
  exit 0 ;;
status)
  running && { echo "observer for $CFG running"; pgrep -a -u oracle -f "$FSFO"; exit 0; } || { echo "observer for $CFG not running"; exit 3; } ;;
esac
