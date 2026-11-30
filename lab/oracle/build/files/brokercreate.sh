#!/bin/bash
# shellcheck disable=SC2086  # text ported from the owner's runbook: SIDs and fixed paths, no spaces
# Creates the broker configuration "dgconfig" for one primary/standby pair, or
# continues a partial one (configuration made but database not added, properties
# not set, not enabled). Args: PRIM STBY. Run on the primary host as oracle.
# build: ported from brokercreate.sh of the owner's runbook (step 10), made
# resumable here; host names are filled in by build.sh and the home comes from
# /etc/oratab. No set -u (see primprep.sh).
PRIM=$1; STBY=$2
export ORACLE_SID=$PRIM ORACLE_BASE=/u01/app/oracle TNS_ADMIN=/u01/app/oracle/network/admin
ORACLE_HOME=$(awk -F: -v s="$PRIM" '$1==s {print $2}' /etc/oratab)
[ -n "$ORACLE_HOME" ] || { echo "$PRIM is not in /etc/oratab" >&2; exit 1; }
export ORACLE_HOME PATH=$ORACLE_HOME/bin:$PATH
mkdir -p /u01/stage/logs/dg
LOG=/u01/stage/logs/dg/broker_create_$PRIM.log
show() { dgmgrl -silent / "show configuration" 2>&1; }
# one command; dgmgrl exits 0 even when it failed, so an error line is the failure
dg() {
  local out
  out=$(dgmgrl -silent / "$1" 2>&1)
  { echo "DGMGRL> $1"; echo "$out"; } >> "$LOG"
  if grep -qE '^(Error: )?(ORA|DGM)-[0-9]+' <<<"$out"; then echo "failed: $1"; echo "$out"; return 1; fi
  echo "ok: $1"
}
cfg=$(show)
if grep -q 'ORA-16532' <<<"$cfg"; then
  dg "create configuration dgconfig as primary database is $PRIM connect identifier is $PRIM" || exit 1
  cfg=$(show)
fi
grep -q 'Configuration - ' <<<"$cfg" || { echo "no usable answer from dgmgrl:"; echo "$cfg"; exit 1; }
if ! grep -qiE "^[[:space:]]*${STBY}[[:space:]]+-" <<<"$cfg"; then
  dg "add database $STBY as connect identifier is $STBY maintained as physical" || exit 1
fi
dg "edit database $PRIM set property StaticConnectIdentifier='(DESCRIPTION=(ADDRESS=(PROTOCOL=TCP)(HOST=@PRIMARY_FQDN@)(PORT=@PORT@))(CONNECT_DATA=(SERVICE_NAME=${PRIM}_DGMGRL)(INSTANCE_NAME=$PRIM)(SERVER=DEDICATED)))'" || exit 1
dg "edit database $STBY set property StaticConnectIdentifier='(DESCRIPTION=(ADDRESS=(PROTOCOL=TCP)(HOST=@STANDBY_FQDN@)(PORT=@PORT@))(CONNECT_DATA=(SERVICE_NAME=${STBY}_DGMGRL)(INSTANCE_NAME=$STBY)(SERVER=DEDICATED)))'" || exit 1
dg "edit database $PRIM set property LogXptMode='SYNC'" || exit 1
dg "edit database $STBY set property LogXptMode='SYNC'" || exit 1
# the word after "Configuration Status:" (same line or the next; assumption, not replayed live)
st=$(show | awk '/^Configuration Status:/ { sub(/^Configuration Status:[[:space:]]*/, ""); if ($0 == "") getline; print $1; exit }')
if [ "$st" = DISABLED ]; then dg "enable configuration" || exit 1; fi
exit 0
