#!/usr/bin/env bash
# Scenario account-expiring: in PDB19 of the CDB19 primary (as sysdba, OS authentication, ALTER SESSION SET CONTAINER) a lab-only profile LAB_EXPIRING_PROF with PASSWORD_LIFE_TIME 3 (days) and an application user LAB_APP_EXPIRING that uses it are created. The password of a new user expires PASSWORD_LIFE_TIME days after it was set (Oracle Database 19c Reference, DBA_USERS EXPIRY_DATE "Date of expiration of the account"; that CREATE USER sets it is assumed from the profile semantics and checked by this run: the EXPIRY_DATE seen is recorded). The user has no privilege and nobody logs in as it. The name starts neither with OBENHUB_ nor with C##, so it is an application account to queries-primary.yaml.
# Expectation, derived from packs/oracledb-dg/rules.yml and queries-primary.yaml: the sql_query/primary_account receiver (C##OBENHUB_DG as SYSDG, 15 s) reads CDB_USERS and reports oracledb.user.expiry_remaining about 259200 for LAB_APP_EXPIRING in PDB19, under the 604800 s limit, so OracleAccountExpiringSoon (warning, hold 10m) fires for CDB19. The account stays OPEN, so OracleApplicationAccountNotOpen must not fire: ALLOW stays empty and any other alert is reported as unexpected.
# Timing (DETECT_TIMEOUT and DETECT_DEADLINE both, the harness caps at the smaller; the default timeout is 600 s, less than the hold): the hold is 10 m, the receiver 15 s, vmalert and Alertmanager add up to about 3 minutes in the other scenarios (hold + 180 s, as password-expired: 1m hold, 240 s), so DETECT_DEADLINE is 780 s.
# Guard: the shared pre-flight and, on top, PDB19 READ WRITE, neither the user nor the profile in PDB19, the receiver already reporting oracledb.application_user.open for PDB19 (mise run lab:oracle:collector), no other account inside the 7 day window and no application account that is not open (so every alert is ours).
# Revert: DROP USER ... CASCADE and DROP PROFILE (lib-account.sh, both only when they exist), three attempts, always run from the shared exit trap (also on Ctrl-C and when the injection failed half way); then both are checked gone.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-account.sh"

EXPECT=("OracleAccountExpiringSoon:$PRIMARY_SID")
ALLOW=()
DETECT_TIMEOUT=780
DETECT_DEADLINE=780
HOLD_AFTER_DETECT=20

PROF=LAB_EXPIRING_PROF
USR=LAB_APP_EXPIRING
CREATE_AT="" DROP_AT=""
ROW_AFTER_CREATE="" ROW_AFTER_ALERT=""

eval "$(declare -f lab_precondition | sed '1s/^lab_precondition/base_pre/')"
lab_precondition() {
  base_pre || return 1
  acct_prepare "$PROF" "$USR" || return 1
}

inject() {
  # set before the statements: a half-created pair (dropped ssh) is dropped too
  CREATE_AT=$(date +%s)
  acct_create "$PROF" 'PASSWORD_LIFE_TIME 3' "$USR" || { FAILS+=("creating profile $PROF and user $USR failed"); return 1; }
  ROW_AFTER_CREATE=$(acct_row "$USR")
  log "account after the create (status|expiry|seconds|lock): $ROW_AFTER_CREATE"
  case $ROW_AFTER_CREATE in
    OPEN\|*\|2[0-9][0-9][0-9][0-9][0-9]\|) ;;
    *) FAILS+=("account after CREATE USER: $ROW_AFTER_CREATE (expected OPEN with about 259200 s to the expiry)"); return 1 ;;
  esac
}
after_detect() {
  ROW_AFTER_ALERT=$(acct_row "$USR")
  log "account after the alert: $ROW_AFTER_ALERT"
}
drop_pair() { acct_drop "$PROF" "$USR"; }
revert() {
  [ -n "$CREATE_AT" ] || return 0
  retry drop_pair || { FAILS+=("dropping $USR and $PROF failed three times: they may be left in $PDB (DROP USER $USR CASCADE; DROP PROFILE $PROF;)"); return 1; }
  DROP_AT=$(date +%s)
  acct_gone "$PROF" "$USR" || { FAILS+=("$USR or $PROF still exists in $PDB after the drop"); return 1; }
  log "user and profile dropped"
}

extra_checks() {
  local a=$CREATE_AT b=$DROP_AT rem open
  [ -n "$a" ] && [ -n "$b" ] || return 0
  rem=$(series_max "oracledb.user.expiry_remaining{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\",oracledb.user.name=\"$USR\"}" "$a" "$b") || rem=null
  open=$(series_max "oracledb.application_user.open{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\",oracledb.user.name=\"$USR\"}" "$a" "$b") || open=null
  EXTRA_JSON=$(jq -n -c --argjson a "$a" --argjson b "$b" --argjson rem "${rem:-null}" --argjson open "${open:-null}" \
    --arg r1 "$ROW_AFTER_CREATE" --arg r2 "$ROW_AFTER_ALERT" \
    '{create_epoch: $a, drop_epoch: $b, held_s: ($b - $a),
      expiry_remaining_series: $rem, application_user_open_series: $open,
      account_row_fields: "status|expiry_date|seconds_to_expiry|lock_date",
      account_after_create: $r1, account_after_alert: $r2}')
  log "extra: $EXTRA_JSON"
}
run_scenario account-expiring
