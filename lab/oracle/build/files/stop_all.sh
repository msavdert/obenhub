#!/bin/bash
export ORACLE_BASE=/u01/app/oracle
export TNS_ADMIN=$ORACLE_BASE/network/admin
LSNR_HOME=@LSNR_HOME@
$LSNR_HOME/bin/dbshut $LSNR_HOME
