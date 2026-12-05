# shellcheck shell=bash disable=SC2034,SC2016
# Used by private-memory-exhausted.sh (source after lib.sh; a shared pool
# scenario was tried and dropped, see the OracleSharedPoolExhausted rule): a PDB-level memory parameter of PDB19 is changed with
# SCOPE=MEMORY, one session of PDB19 is pushed against it until the error
# appears, and the parameter is put back (ADR 0010 tier 1, group 9). Nothing
# here touches a parameter of the root (CON_ID 1) or the instance, and nothing
# is written to a command line, file or log: the sessions are bequeath sysdba
# (OS authentication) or, for the lab user of private-memory-exhausted.sh, a
# random password sent on the stdin of sqlplus.
#
# Callers set PDB, PARAM (pga_aggregate_limit) before the
# pre-flight.

# pdb_param_row: "<value>|<isdefault>" of PARAM for PDB19, read from the root
# (V$SYSTEM_PARAMETER lists one row per container, CON_ID 3 for PDB19: lab read
# 2026-12-05, sga_target 0 / FALSE for con_id 3)
pdb_param_row() {
  local r
  r=$(ora_sql "$PRIMARY_SID" <<<"SELECT p.value || '|' || p.isdefault FROM v\$system_parameter p JOIN v\$containers c ON c.con_id = p.con_id WHERE c.name = '$PDB' AND p.name = '$PARAM';" | tr -d '\r' | sed 's/^ *//; s/ *$//') || return 1
  # a parameter that PDB19 does not set has no row of its own (pga_aggregate_limit, read 2026-12-05)
  echo "${r:-unset|TRUE}"
}
# root_param_row: the same for the root (CON_ID 0 is the instance row), to prove it did not move
root_param_row() {
  ora_sql "$PRIMARY_SID" <<<"SELECT value FROM v\$system_parameter WHERE con_id = 0 AND name = '$PARAM';" | tr -d '\r' | sed 's/^ *//; s/ *$//'
}
# set_pdb_param VALUE: ALTER SYSTEM SET ... SCOPE=MEMORY inside PDB19; "RESET" puts the parameter back to unset
set_pdb_param() {
  local v=$1 out
  if [ "$v" = RESET ]; then
    out=$(in_pdb <<<"ALTER SYSTEM RESET $PARAM SCOPE=MEMORY;")
  else
    out=$(in_pdb <<<"ALTER SYSTEM SET $PARAM=$v SCOPE=MEMORY;")
  fi || { log "set $PARAM=$v in $PDB: $(grep -m1 -E 'ORA-|SP2-' <<<"$out")"; return 1; }
}
# restore_param: put PARAM back as the pre-flight read it (PARAM_ORIG = "<value>|<isdefault>"); an
# unset parameter is RESET, a set one is SET to its value
restore_param() {
  local val=${PARAM_ORIG%%|*} dflt=${PARAM_ORIG##*|}
  if [ "$dflt" = TRUE ]; then set_pdb_param RESET; else set_pdb_param "$val"; fi
}
param_back() { [ "$(pdb_param_row)" = "$PARAM_ORIG" ]; }
# alert_log_hits CODE SINCE_ISO: entries of VictoriaLogs with the ORA- code in the text, since SINCE_ISO
alert_log_hits() {
  vl "_time:>$2 service.name:=oracledb service.instance.id:=$PRIMARY_SID _msg:~\"ORA-0?$1([^0-9]|\$)\" | stats count() n" | jq -r '.n // 0'
}
# memory_preflight: PDB19 open read write, the parameter's PDB row readable, the root untouched, no other
# memory error in the last 20 minutes (the alert would be already firing), the pair healthy
memory_preflight() {
  local s
  s=$(ora_sql "$PRIMARY_SID" <<<"SELECT open_mode FROM v\$containers WHERE name = '$PDB';" | tr -d '\r') || { PRE_ERR="cannot read $PDB of $PRIMARY_SID"; return 1; }
  [ "$s" = 'READ WRITE' ] || { PRE_ERR="$PDB on $PRIMARY_SID is '$s', not READ WRITE"; return 1; }
  PARAM_ORIG=$(pdb_param_row)
  [ -n "$PARAM_ORIG" ] || { PRE_ERR="cannot read $PARAM of $PDB from V\$SYSTEM_PARAMETER"; return 1; }
  ROOT_ORIG=$(root_param_row)
  [ -n "$ROOT_ORIG" ] || { PRE_ERR="cannot read $PARAM of the instance"; return 1; }
  [ "$(alert_log_hits '(4030|4031|4036)' "$(date -u -d '-20 minutes' +%Y-%m-%dT%H:%M:%SZ)")" = 0 ] || { PRE_ERR="a memory error (ORA-04030, 04031 or 04036) is in the alert log of the last 20 minutes: the alert would not start from quiet"; return 1; }
}
