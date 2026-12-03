#!/usr/bin/env bash
# Scenario primary-no-force-logging: FORCE LOGGING of the CDB19 primary on ora-au-lab is switched off with ALTER DATABASE NO FORCE LOGGING (as sysdba, operating-system authentication). The statement runs with the database open (unverified: not re-read; the lab run confirms it): nothing is closed or restarted, the instance stays OPEN READ WRITE, so nothing that fast-start failover watches changes (reasoning, not an observation).
# Expectation, derived from packs/oracledb-dg/rules.yml and queries.yaml: V$DATABASE.FORCE_LOGGING becomes NO, the sql_query receiver (C##OBENHUB_DG as SYSDG, 15 s) reports oracledb.force_logging.enabled 0 for CDB19, and OraclePrimaryForceLoggingOff (hold 2m, warning) fires for CDB19. Nothing else is expected: ALLOW stays empty and any other alert is reported as unexpected. Not run here: OraclePrimaryArchivelogOff (NOARCHIVELOG needs the primary closed and mounted, which would close the primary, and fast-start failover treats that as a failure (reasoning, not run); unit test only).
# Guard: the shared pre-flight (pair healthy, CDB19 primary, receivers flowing) and, on top, V$DATABASE.FORCE_LOGGING is YES on the primary and the receiver already reports oracledb.force_logging.enabled 1 for CDB19 (the Collector config of this change is deployed: mise run lab:oracle:collector).
# Revert: ALTER DATABASE FORCE LOGGING, three attempts, always run from the shared exit trap; the revert first reads FORCE_LOGGING and runs the statement only when it is not YES (ORA-12920 on a redundant statement: unverified, from memory), so it is safe after a failed inject or a dropped ssh; then wait until FORCE_LOGGING is YES and the pair is healthy. A failed revert is recorded in FAILS and the primary stays unprotected until it is run by hand.
# shellcheck disable=SC1091,SC2016,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("OraclePrimaryForceLoggingOff:$PRIMARY_SID")
ALLOW=()
DETECT_DEADLINE=300
HOLD_AFTER_DETECT=20

OFF_AT="" ON_AT=""
FL_BEFORE="" FL_DURING="" FL_AFTER=""

force_logging() { ora_sql "$PRIMARY_SID" <<<'SELECT force_logging FROM v$database;'; }
force_logging_yes() { [ "$(force_logging)" = YES ]; }

eval "$(declare -f lab_precondition | sed '1s/^lab_precondition/base_pre/')"
lab_precondition() {
  base_pre || return 1
  FL_BEFORE=$(force_logging)
  [ "$FL_BEFORE" = YES ] || { PRE_ERR="FORCE_LOGGING of $PRIMARY_SID is not YES: $FL_BEFORE"; return 1; }
  [ "$(vm_query "count(last_over_time(oracledb.force_logging.enabled{service.instance.id=\"$PRIMARY_SID\"}[1m]) == 1)")" = 1 ] || { PRE_ERR="VictoriaMetrics does not hold oracledb.force_logging.enabled 1 for $PRIMARY_SID (queries.yaml deployed? lab:oracle:collector)"; return 1; }
}

inject() {
  # set before the statement: a statement that failed half way (dropped ssh) is reverted too
  OFF_AT=$(date +%s)
  ora_sql "$PRIMARY_SID" <<<'ALTER DATABASE NO FORCE LOGGING;' >/dev/null || { FAILS+=("NO FORCE LOGGING failed"); return 1; }
  FL_DURING=$(force_logging)
  log "force logging after the statement: $FL_DURING"
  [ "$FL_DURING" = NO ] || { FAILS+=("V\$DATABASE.FORCE_LOGGING is $FL_DURING after NO FORCE LOGGING"); return 1; }
}
# A function, so that every retry attempt gets the statement on its own
# stdin: a here-string on `retry` itself is read once, and a second attempt
# would send sqlplus an empty script that exits 0.
enable_force_logging() { force_logging_yes && return 0; ora_sql "$PRIMARY_SID" <<<'ALTER DATABASE FORCE LOGGING;' >/dev/null; }
revert() {
  [ -n "$OFF_AT" ] || return 0
  retry enable_force_logging || { FAILS+=("ALTER DATABASE FORCE LOGGING failed three times: $PRIMARY_SID may be left without force logging"); return 1; }
  ON_AT=$(date +%s)
  log "force logging restored"
  wait_until 60 "force logging YES on $PRIMARY_SID" force_logging_yes || { FAILS+=("FORCE_LOGGING not YES 60 s after the revert"); return 1; }
  FL_AFTER=$(force_logging)
  wait_until 300 "pair healthy" healthy_pair || { FAILS+=("pair not healthy after the revert"); return 1; }
}

extra_checks() {
  local a=$OFF_AT b=$ON_AT hb flag
  [ -n "$a" ] && [ -n "$b" ] || return 0
  hb=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 15) || hb=null
  flag=$(series_max "oracledb.force_logging.enabled{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b") || flag=null
  EXTRA_JSON=$(jq -n -c --argjson a "$a" --argjson b "$b" --argjson hb "${hb:-null}" --argjson flag "${flag:-null}" \
    --arg f0 "$FL_BEFORE" --arg f1 "$FL_DURING" --arg f2 "$FL_AFTER" \
    '{off_epoch: $a, on_epoch: $b, off_s: ($b - $a), heartbeat_primary: $hb, force_logging_series_max: $flag,
      force_logging: {before: $f0, after_statement: $f1, after_revert: $f2}}')
  log "extra: $EXTRA_JSON"
}
run_scenario primary-no-force-logging
