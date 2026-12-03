#!/usr/bin/env bash
# Scenario primary-restricted: logins of the CDB19 primary on ora-au-lab are restricted with ALTER SYSTEM ENABLE RESTRICTED SESSION (as sysdba, operating-system authentication). Nothing is closed or restarted: the instance stays OPEN READ WRITE, only sessions without the RESTRICTED SESSION privilege are refused at their next connect. Fast-start failover is enabled and a primary outage would make the observer fail over, so this is the fault that must not be done with SHUTDOWN or a mount.
# Expectation, derived from packs/oracledb-dg/rules.yml and queries.yaml: V$INSTANCE.LOGINS becomes RESTRICTED, the sql_query receiver (C##OBENHUB_DG as SYSDG, 15 s) reports oracledb.instance.restricted 1 for CDB19, and OraclePrimaryNotOpenReadWrite (hold 2m) fires for CDB19. The collection itself must keep working: C##OBENHUB_DG connects AS SYSDG, a SYSDBA-class administrative privilege that is not refused by RESTRICTED SESSION (Oracle Database 19c Administrator's Guide, restricted mode; the run checks it through the heartbeat, assumption). Nothing else is expected: ALLOW stays empty and any other alert is reported as unexpected. Not expected: OracleNoPrimary (the primary stays open).
# Guard: the shared pre-flight (pair healthy, CDB19 primary, receivers flowing) and, on top, V$INSTANCE.LOGINS is ALLOWED before and the receiver already reports oracledb.instance.restricted 0 for CDB19 (the Collector config of this change is deployed: mise run lab:oracle:collector).
# Revert: ALTER SYSTEM DISABLE RESTRICTED SESSION, three attempts, always run from the shared exit trap (idempotent, also after a half-failed inject); then wait until LOGINS is ALLOWED and the pair is healthy. The restriction is not persistent: a restart of the instance clears it.
# shellcheck disable=SC1091,SC2016,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("OraclePrimaryNotOpenReadWrite:$PRIMARY_SID")
ALLOW=()
DETECT_DEADLINE=300
HOLD_AFTER_DETECT=20

TRIED="" ENABLE_AT="" DISABLE_AT=""
LOGINS_BEFORE="" LOGINS_DURING="" LOGINS_AFTER="" MODE_DURING=""

logins() { ora_sql "$PRIMARY_SID" <<<'SELECT logins FROM v$instance;'; }
primary_state() { ora_sql "$PRIMARY_SID" <<<'SELECT d.open_mode || '"'|'"' || d.database_role || '"'|'"' || i.logins FROM v$database d, v$instance i;'; }
logins_allowed() { [ "$(logins)" = ALLOWED ]; }

eval "$(declare -f lab_precondition | sed '1s/^lab_precondition/base_pre/')"
lab_precondition() {
  base_pre || return 1
  [ "$(primary_state)" = 'READ WRITE|PRIMARY|ALLOWED' ] || { PRE_ERR="$PRIMARY_SID is not READ WRITE, PRIMARY and ALLOWED: $(primary_state)"; return 1; }
  LOGINS_BEFORE=$(logins)
  [ "$(vm_query "count(last_over_time(oracledb.instance.restricted{service.instance.id=\"$PRIMARY_SID\"}[1m]) == 0)")" = 1 ] || { PRE_ERR="VictoriaMetrics does not hold oracledb.instance.restricted 0 for $PRIMARY_SID (queries.yaml deployed? lab:oracle:collector)"; return 1; }
}

inject() {
  # set before the statement: a statement that failed half way (dropped ssh) is reverted too
  ENABLE_AT=$(date +%s)
  ora_sql "$PRIMARY_SID" <<<'ALTER SYSTEM ENABLE RESTRICTED SESSION;' >/dev/null || { FAILS+=("ENABLE RESTRICTED SESSION failed"); return 1; }
  LOGINS_DURING=$(logins)
  log "logins after the statement: $LOGINS_DURING"
  [ "$LOGINS_DURING" = RESTRICTED ] || { FAILS+=("V\$INSTANCE.LOGINS is $LOGINS_DURING after ENABLE RESTRICTED SESSION"); return 1; }
}
after_detect() {
  MODE_DURING=$(primary_state)
  log "after the alert: $MODE_DURING"
  [ "$MODE_DURING" = 'READ WRITE|PRIMARY|RESTRICTED' ] || FAILS+=("primary state after the alert: $MODE_DURING")
  return 0
}
# A function, so that every retry attempt gets the statement on its own
# stdin: a here-string on `retry` itself is read once, and a second attempt
# would send sqlplus an empty script that exits 0.
disable_restricted() { ora_sql "$PRIMARY_SID" <<<'ALTER SYSTEM DISABLE RESTRICTED SESSION;' >/dev/null; }
revert() {
  [ -n "$ENABLE_AT" ] || return 0
  retry disable_restricted || { FAILS+=("DISABLE RESTRICTED SESSION failed three times: $PRIMARY_SID may be left RESTRICTED"); return 1; }
  DISABLE_AT=$(date +%s)
  log "restriction lifted"
  wait_until 60 "logins ALLOWED on $PRIMARY_SID" logins_allowed || { FAILS+=("LOGINS not ALLOWED 60 s after DISABLE"); return 1; }
  LOGINS_AFTER=$(logins)
  wait_until 300 "pair healthy" healthy_pair || { FAILS+=("pair not healthy after the revert"); return 1; }
}

extra_checks() {
  local a=$ENABLE_AT b=$DISABLE_AT hb flag
  [ -n "$a" ] && [ -n "$b" ] || return 0
  hb=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 15) || hb=null
  flag=$(series_max "oracledb.instance.restricted{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b") || flag=null
  EXTRA_JSON=$(jq -n -c --argjson a "$a" --argjson b "$b" --argjson hb "${hb:-null}" --argjson flag "${flag:-null}" \
    --arg l0 "$LOGINS_BEFORE" --arg l1 "$LOGINS_DURING" --arg l2 "$LOGINS_AFTER" --arg m "$MODE_DURING" \
    '{enable_epoch: $a, disable_epoch: $b, restricted_s: ($b - $a), heartbeat_primary: $hb, logins_restricted_series: $flag,
      logins: {before: $l0, after_statement: $l1, after_revert: $l2}, primary_state_after_alert: $m}')
  log "extra: $EXTRA_JSON"
}
run_scenario primary-restricted
