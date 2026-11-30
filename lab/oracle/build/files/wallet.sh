#!/bin/bash
# shellcheck disable=SC2015,SC2034,SC2043  # text ported from the owner's runbook: SIDs and fixed paths, no spaces
# Observer wallet with SYS credentials for the four connect identifiers.
# stdin line 1: password (DB SYS and wallet). Environment: ORACLE_HOME.
# Ported from wallet.sh of the owner's runbook (step 11); the aliases come
# from build.sh and the final mkstore -listCredential is left out (it asks for
# the wallet password and fails on a closed stdin; build.sh logs in through the
# wallet instead). No set -u (see primprep.sh).
IFS= read -r PW
[ -n "$ORACLE_HOME" ] || { echo "ORACLE_HOME not set"; exit 2; }
export ORACLE_BASE=/u01/app/oracle TNS_ADMIN=/u01/app/oracle/network/admin PATH=$ORACLE_HOME/bin:$PATH
W=/u01/app/oracle/dg/wallet
mkdir -p $W /u01/app/oracle/dg/cdb19 /u01/app/oracle/dg/cdb19b $TNS_ADMIN
chmod 700 /u01/app/oracle/dg $W
if [ ! -f $W/cwallet.sso ]; then
  printf '%s\n%s\n' "$PW" "$PW" | mkstore -wrl $W -create > /tmp/mk.out 2>&1; echo "create rc=$?"; grep -iE 'error|PKI-' /tmp/mk.out
fi
for a in @ALIASES@; do
  printf '%s\n%s\n%s\n' "$PW" "$PW" "$PW" | mkstore -wrl $W -createCredential $a sys > /tmp/mk.out 2>&1; echo "cred $a rc=$?"; grep -iE 'error|PKI-|exist' /tmp/mk.out
done
unset PW
rm -f /tmp/mk.out
chmod 600 $W/*
ls -la $W
F=$TNS_ADMIN/sqlnet.ora
grep -q WALLET_LOCATION $F 2>/dev/null || cat >> $F <<E
WALLET_LOCATION = (SOURCE = (METHOD = FILE) (METHOD_DATA = (DIRECTORY = $W)))
SQLNET.WALLET_OVERRIDE = TRUE
E
cat $F
