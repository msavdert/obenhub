#!/usr/bin/env bash
# Scenario account-lock-transition (roadmap section 6): in PDB19 of the CDB19 primary (as sysdba, OS authentication) a lab-only profile LAB_TRANS_PROF with FAILED_LOGIN_ATTEMPTS UNLIMITED and an application user LAB_APP_TRANS are created, the Collector is waited for until it has reported the account OPEN, and the account is then locked by an administrator (ALTER USER ... ACCOUNT LOCK). Nobody logs in as it. The status reads plain LOCKED (Oracle Database 19c Reference, DBA_USERS, ACCOUNT_STATUS).
# Expectation, derived from packs/oracledb-dg/rules.yml and queries-primary.yaml: the third arm of OracleApplicationAccountNotOpen (LOCKED now and OPEN within the last 24 hours, hold 5m) fires for CDB19; no other alert. The history of an earlier run does not matter: the account is created OPEN again. The name starts neither with OBENHUB_ nor with C##.
# Timing: hold 5 m, receiver 15 s, delivery up to about 3 minutes: DETECT_DEADLINE 600 s (the wait for the OPEN sample is in the clock).
# Revert: DROP USER and DROP PROFILE from the shared exit trap (lib-account.sh), with the net timer obenhub-trans-net on the VM for a killed run.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-account.sh"

EXPECT=("OracleApplicationAccountNotOpen:$PRIMARY_SID")
ALLOW=()
DETECT_TIMEOUT=600
DETECT_DEADLINE=600
HOLD_AFTER_DETECT=0

PROF=LAB_TRANS_PROF
USR=LAB_APP_TRANS
NET=obenhub-trans-net
NET_AFTER=2400
CREATE_AT="" DROP_AT=""
ROW_AFTER_CREATE="" ROW_AFTER_LOCK="" ROW_AFTER_ALERT=""

# open_seen: the Collector has a sample of the account with status OPEN, the history the rule needs
open_seen() { [ "$(vm_query "count(last_over_time(oracledb.application_user.open{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\",oracledb.user.name=\"$USR\",oracledb.user.status=\"OPEN\"}[1m]))")" = 1 ]; }

eval "$(declare -f lab_precondition | sed '1s/^lab_precondition/base_pre/')"
lab_precondition() {
  base_pre || return 1
  acct_prepare "$PROF" "$USR" || return 1
  [ "$(acct_net_state "$NET")" = "not-found not-found" ] || { PRE_ERR="the unit $NET is loaded on $PRIMARY_HOST: stop it first"; return 1; }
}

inject() {
  CREATE_AT=$(date +%s)
  # the net first: it covers a half-made state
  acct_net_arm "$NET" "$NET_AFTER" "$PROF" "$USR" || { FAILS+=("arming the net timer $NET failed: nothing created"); CREATE_AT=""; return 1; }
  acct_create "$PROF" 'FAILED_LOGIN_ATTEMPTS UNLIMITED' "$USR" || { FAILS+=("creating profile $PROF and user $USR failed"); return 1; }
  ROW_AFTER_CREATE=$(acct_row "$USR")
  log "account after the create (status|expiry|seconds|lock): $ROW_AFTER_CREATE"
  [ "${ROW_AFTER_CREATE%%|*}" = OPEN ] || { FAILS+=("account after CREATE USER: $ROW_AFTER_CREATE"); return 1; }
  wait_until 90 "an OPEN sample of $USR" open_seen || { FAILS+=("no sample of $USR with status OPEN within 90 s"); return 1; }
  acct_codes in_pdb <<SQL || { FAILS+=("ALTER USER $USR ACCOUNT LOCK failed"); return 1; }
ALTER USER $USR ACCOUNT LOCK;
SQL
  ROW_AFTER_LOCK=$(acct_row "$USR")
  log "account after the lock: $ROW_AFTER_LOCK"
  [ "${ROW_AFTER_LOCK%%|*}" = LOCKED ] || { FAILS+=("account after ACCOUNT LOCK: $ROW_AFTER_LOCK"); return 1; }
}
after_detect() {
  ROW_AFTER_ALERT=$(acct_row "$USR")
  log "account after the alert: $ROW_AFTER_ALERT"
}
revert() {
  [ -n "$CREATE_AT" ] || return 0
  acct_revert "$NET" "$PROF" "$USR" || return 1
  DROP_AT=$(date +%s)
}

extra_checks() {
  local a=$CREATE_AT b=$DROP_AT open
  [ -n "$a" ] && [ -n "$b" ] || return 0
  open=$(series_max "oracledb.application_user.open{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\",oracledb.user.name=\"$USR\"}" "$a" "$b") || open=null
  EXTRA_JSON=$(jq -n -c --argjson a "$a" --argjson b "$b" --argjson open "${open:-null}" \
    --arg r1 "$ROW_AFTER_CREATE" --arg r2 "$ROW_AFTER_LOCK" --arg r3 "$ROW_AFTER_ALERT" \
    '{create_epoch: $a, drop_epoch: $b, held_s: ($b - $a),
      application_user_open_series: $open,
      account_row_fields: "status|expiry_date|seconds_to_expiry|lock_date",
      account_after_create: $r1, account_after_lock: $r2, account_after_alert: $r3}')
  log "extra: $EXTRA_JSON"
}
run_scenario account-lock-transition
