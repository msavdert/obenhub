#!/bin/bash
# shellcheck disable=SC2016  # the single-quoted wrapper reads its parameters from the environment
# Starts DBCA detached (setsid nohup) so a dropped ssh session cannot kill it: a
# killed DBCA leaves an unusable database (runbook, Download and Create Oracle
# Home, step 7). The caller (build.sh) polls $ST and never wraps this in a timeout.
# Args: SID PDB TOTAL_MEMORY_MB ORACLE_HOME FRA_SIZE_MB. stdin line 1: the admin
# password, handed to DBCA's stdin six times (SYS, SYSTEM and PDB admin, each
# with its confirmation; the password options are left out of the command line).
# The password is a plain shell variable of this script, never exported: it is
# in no environment (/proc/PID/environ) and in no command line. The six lines go
# through a pipe from the printf builtin into the detached DBCA wrapper.
SID=$1 PDB=$2 MEM=$3 OH=$4 FRA=$5
IFS= read -r PW
LOGD=/u01/stage/logs; mkdir -p $LOGD
export SID PDB MEM FRA ORACLE_HOME=$OH ORACLE_BASE=/u01/app/oracle TNS_ADMIN=/u01/app/oracle/network/admin
export LOG=$LOGD/dbca_$SID.log ST=$LOGD/dbca_$SID.rc
rm -f "$ST"
printf '%s\n%s\n%s\n%s\n%s\n%s\n' "$PW" "$PW" "$PW" "$PW" "$PW" "$PW" | setsid nohup bash -c '
"$ORACLE_HOME/bin/dbca" -silent -createDatabase \
    -templateName General_Purpose.dbc \
    -gdbName "$SID" -sid "$SID" \
    -createAsContainerDatabase true -numberOfPDBs 1 -pdbName "$PDB" \
    -databaseType MULTIPURPOSE \
    -characterSet AL32UTF8 -nationalCharacterSet AL16UTF16 \
    -memoryMgmtType AUTO_SGA -totalMemory "$MEM" \
    -storageType FS -datafileDestination /u02/oradata \
    -enableArchive true -recoveryAreaDestination /u02/fra -recoveryAreaSize "$FRA" \
    -emConfiguration NONE
echo $? > "$ST"
' >>"$LOG" 2>&1 &
unset PW
echo "dbca $SID started"
