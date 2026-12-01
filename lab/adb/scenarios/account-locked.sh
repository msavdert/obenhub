#!/usr/bin/env bash
# Scenario account-locked (ADB lab, port of lab/oracle/scenarios/password-expired.sh): the oracledb receiver's account OBENHUB_MON is locked (ALTER USER OBENHUB_MON ACCOUNT LOCK as ADMIN through SQLcl); expect OracleMonitoringAccountNotOpen for the target. The VM lab expires the password; here the account is locked because the revert (ACCOUNT UNLOCK) needs no password and no value from 1Password, while a restore after PASSWORD EXPIRE needs the password set again. The state the rule reads is the same: ACCOUNT_STATUS in DBA_USERS is not OPEN.
# Expectation, derived from packs/oracledb-dg/rules.yml and queries-primary.yaml: the sql_query receiver of the other account (OBENHUB_ACC, 15 s) reads DBA_USERS for the usernames LIKE 'OBENHUB\_%' and records oracledb.user.open 0 with oracledb.user.status LOCKED for OBENHUB_MON; OracleMonitoringAccountNotOpen (for: 1m) fires for the instance (the series carries the resource attribute service.instance.id, here the upper-cased target name). Nothing else is expected: ALLOW stays empty. The pooled sessions of the oracledb receiver survive a lock (a lock stops new logins only), so its metrics keep flowing; that is the reason the rule reads the account state through another account.
# Guard: none beyond the pre-flight (the Collector container runs); the injection verifies ACCOUNT_STATUS is LOCKED, the revert that it is OPEN again.
# Revert: ALTER USER OBENHUB_MON ACCOUNT UNLOCK, three attempts, always run from the shared exit trap (idempotent), then ACCOUNT_STATUS OPEN is checked. If it fails, run the statement as ADMIN yourself; run.sh also unlocks at teardown.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("OracleMonitoringAccountNotOpen:$INSTANCE")
ALLOW=()
DETECT_DEADLINE=300
HOLD_AFTER_DETECT=30

LOCKED_AT="" UNLOCKED_AT=""
unlock() {
  [ "$(printf 'ALTER USER OBENHUB_MON ACCOUNT UNLOCK;\nSELECT account_status FROM dba_users WHERE username = '"'"'OBENHUB_MON'"'"';\n' | sql_admin | tail -n 1)" = OPEN ]
}
inject() {
  local s
  s=$(printf 'ALTER USER OBENHUB_MON ACCOUNT LOCK;\nSELECT account_status FROM dba_users WHERE username = '"'"'OBENHUB_MON'"'"';\n' | sql_admin | tail -n 1)
  LOCKED_AT=$(date +%s)
  log "OBENHUB_MON account status after the lock: ${s:-unreadable}"
  [ "$s" = LOCKED ] || { FAILS+=("ACCOUNT_STATUS of OBENHUB_MON is '${s:-unreadable}' after ACCOUNT LOCK, not LOCKED"); return 1; }
}
revert() {
  local i ok=1
  for i in 1 2 3; do
    if unlock; then ok=0; break; fi
    sleep 5
  done
  UNLOCKED_AT=$(date +%s)
  [ "$ok" = 0 ] || { FAILS+=("OBENHUB_MON is not OPEN after three unlock attempts: run ALTER USER OBENHUB_MON ACCOUNT UNLOCK as ADMIN"); return 1; }
  log "OBENHUB_MON unlocked, status OPEN"
}
extra_checks() {
  [ -n "$LOCKED_AT" ] && [ -n "$UNLOCKED_AT" ] || return 0
  extra_set locked_epoch "$LOCKED_AT"
  extra_set unlocked_epoch "$UNLOCKED_AT"
}
run_scenario account-locked
