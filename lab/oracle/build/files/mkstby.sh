#!/bin/bash
# shellcheck disable=SC2086  # text ported from the owner's runbook: SIDs and fixed paths, no spaces
# Creates a physical standby on this host with RMAN DUPLICATE FROM ACTIVE
# DATABASE. Ported from mkstby.sh of the owner's runbook (step 9).
# Args: PRIM_UNIQ STBY_UNIQ. Environment: ORACLE_HOME. stdin line 1: SYS
# password (never echoed, never on a command line, never in a file).
# No set -u (see primprep.sh). Differences from the runbook: no oratab check
# (build.sh adds the line afterwards) and no flashback/open block at the end
# (the runbook says it fails right after DUPLICATE; build.sh enables flashback
# once the broker applies redo).
PRIM=$1; STBY=$2
IFS= read -r PW
[ -n "$ORACLE_HOME" ] || { echo "ORACLE_HOME not set"; exit 2; }
export ORACLE_SID=$STBY ORACLE_BASE=/u01/app/oracle TNS_ADMIN=/u01/app/oracle/network/admin
export PATH=$ORACLE_HOME/bin:$PATH
LOGD=/u01/stage/logs/dg; mkdir -p $LOGD
mkdir -p /u01/app/oracle/admin/$STBY/adump /u02/oradata/$PRIM /u02/fra/$PRIM /u02/fra/$STBY
[ -f $ORACLE_HOME/dbs/orapw$STBY ] || { echo "password file missing"; exit 1; }
echo "db_name=$PRIM" > $ORACLE_HOME/dbs/init$STBY.ora
sqlplus -s / as sysdba <<SQL > $LOGD/nomount_$STBY.log
startup nomount pfile='$ORACLE_HOME/dbs/init$STBY.ora'
SQL
grep -E 'ORA-' $LOGD/nomount_$STBY.log
date -u
{
printf 'connect target "sys/%s@%s"\n' "$PW" "$PRIM"
printf 'connect auxiliary "sys/%s@%s"\n' "$PW" "$STBY"
cat <<RMN
run {
  allocate channel p1 type disk;
  allocate channel p2 type disk;
  allocate auxiliary channel s1 type disk;
  allocate auxiliary channel s2 type disk;
  duplicate target database for standby from active database
    spfile
      set db_unique_name='$STBY'
      set audit_file_dest='/u01/app/oracle/admin/$STBY/adump'
      set local_listener='(ADDRESS=(PROTOCOL=TCP)(HOST=@STANDBY_FQDN@)(PORT=@PORT@))'
    nofilenamecheck;
}
exit
RMN
} | rman > $LOGD/duplicate_$STBY.log 2>&1
rc=$?
unset PW
# RMAN echoes a connect string as "connect target *" (seen in the live logs); this
# scrub is for a version that would not
sed -i -E 's#sys/[^@" ]+@#sys/*@#g' $LOGD/duplicate_$STBY.log
date -u
echo "duplicate rc=$rc"
# RMAN-05158 (file name conversion) is expected: same paths as the primary
grep -E 'RMAN-|ORA-' $LOGD/duplicate_$STBY.log | head -20
grep -E 'Finished Duplicate' $LOGD/duplicate_$STBY.log || rc=1
rm -f $ORACLE_HOME/dbs/init$STBY.ora
exit $rc
