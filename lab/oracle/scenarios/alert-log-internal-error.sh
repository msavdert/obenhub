#!/usr/bin/env bash
# Scenario alert-log-internal-error: one synthetic line is written to the text alert log of the primary CDB19 with sys.dbms_system.ksdwrt(2, ...) (destination 2 = the alert log), as SYSDBA. DBMS_SYSTEM is an undocumented package: it is not in the PL/SQL Packages and Types Reference, Oracle may change or remove it, and its use here rests on the package and its KSDWRT procedure being present and VALID on the lab's 19.33 (checked in DBA_OBJECTS and DBA_PROCEDURES on 2026-11-28). No internal error happens: the line says it is synthetic and names this script, and the database, its incidents and its trace files are not touched. The Collector on ora-au-lab ships the entry (lab/oracle/files/otelcol-db.yaml), whose first ORA- code becomes db.response.status_code ORA-00600.
# Expectation, from packs/oracledb-dg/log-rules.yml: OracleInternalError fires for CDB19 (any ORA-00600 or ORA-07445 entry in the last 15 minutes; vmalert-logs evaluates it every minute against VictoriaLogs), and no other alert. after_detect checks that VictoriaLogs holds the synthetic entry.
# Revert: nothing to undo (the line stays in the alert log, marked as synthetic). The alert resolves by itself once the entry is older than 15 minutes, so RESOLVE_TIMEOUT is 20 minutes.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("OracleInternalError:$PRIMARY_SID")
ALLOW=()
RESOLVE_TIMEOUT=1200
MARK="synthetic obenhub test, not an internal error (lab/oracle/scenarios/alert-log-internal-error.sh)"

entry_shipped() { [ "$(vl "_time:>$T_INJECT service.name:=oracledb service.instance.id:=$PRIMARY_SID db.response.status_code:=ORA-00600 \"synthetic obenhub test\" | stats count() n" | jq -r '.n // 0')" -ge 1 ] 2>/dev/null; }
inject() {
  local n
  n=$(ora_sql "$PRIMARY_SID" <<<"SELECT COUNT(*) FROM dba_procedures WHERE owner = 'SYS' AND object_name = 'DBMS_SYSTEM' AND procedure_name = 'KSDWRT';") || { FAILS+=("cannot query $PRIMARY_SID for DBMS_SYSTEM.KSDWRT"); return 1; }
  [ "$n" -ge 1 ] 2>/dev/null || { FAILS+=("sys.dbms_system.ksdwrt does not exist on $PRIMARY_SID"); return 1; }
  ora_sql "$PRIMARY_SID" <<<"EXEC sys.dbms_system.ksdwrt(2, 'ORA-00600: $MARK');" >/dev/null || { FAILS+=("ksdwrt failed on $PRIMARY_SID"); return 1; }
  log "synthetic ORA-00600 line written to the alert log of $PRIMARY_SID"
}
after_detect() {
  entry_shipped || { FAILS+=("VictoriaLogs holds no synthetic ORA-00600 entry of $PRIMARY_SID since the injection"); return 1; }
  EXTRA_JSON='{"synthetic_entry_shipped": true}'
}
revert() { :; }
run_scenario alert-log-internal-error
