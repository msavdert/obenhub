#!/usr/bin/env bash
# Scenario account-locked: in PDB19 of the CDB19 primary (as sysdba, OS authentication, ALTER SESSION SET CONTAINER) a lab-only profile LAB_LOCK_PROF with FAILED_LOGIN_ATTEMPTS 2 and PASSWORD_LOCK_TIME 1 (day, stated explicitly so that the lock is timed and does not depend on the DEFAULT profile) and an application user LAB_APP_LOCKED that uses it are created. Then up to 4 logins with a wrong password go to the PDB service pdb19 from ora-dg-obs (sqlplus, the connect line on stdin; the password is a fixed wrong string, not a secret). Per the Oracle Database 19c Reference (DBA_USERS, ACCOUNT_STATUS) consecutive failed logins over FAILED_LOGIN_ATTEMPTS lock the account, LOCKED(TIMED) while PASSWORD_LOCK_TIME has not elapsed; seen in the trial run of 2026-12-04 (CDB19 19.33): two attempts, ORA-01017 each, then LOCKED(TIMED) with LOCK_DATE set. Every run still records the ACCOUNT_STATUS seen, the ORA codes of the attempts and LOCK_DATE. The right password of the user is random per run, never used, never printed or written (lib-account.sh). The name starts neither with OBENHUB_ nor with C##.
# Expectation, derived from packs/oracledb-dg/rules.yml and queries-primary.yaml: the sql_query/primary_account receiver (C##OBENHUB_DG as SYSDG, 15 s) reports oracledb.application_user.open 0 with oracledb.user.status LOCKED(TIMED) for LAB_APP_LOCKED in PDB19, and OracleApplicationAccountNotOpen (warning, hold 5m) fires for CDB19. If the status seen is plain LOCKED the rule does not match it by design and the run fails with not detected; the recorded status then tells why. Nothing else is expected: ALLOW stays empty and any other alert is reported as unexpected. The failed logins do not touch the monitoring accounts.
# Timing: hold 5 m, receiver 15 s, vmalert and Alertmanager up to about 3 minutes (hold + 180 s as in the other scenarios), the logins before the clock of the alert about a minute: DETECT_DEADLINE is 540 s.
# Guard: the shared pre-flight and, on top, PDB19 READ WRITE, neither the user nor the profile in PDB19, the receiver already reporting oracledb.application_user.open for PDB19, no other account inside the 7 day window and no application account that is not open (so every alert is ours).
# Revert: DROP USER ... CASCADE and DROP PROFILE (lib-account.sh, only when they exist), three attempts, always run from the shared exit trap; then both are checked gone. A locked user needs no unlock, it is dropped.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-account.sh"

EXPECT=("OracleApplicationAccountNotOpen:$PRIMARY_SID")
ALLOW=()
DETECT_TIMEOUT=540
DETECT_DEADLINE=540
HOLD_AFTER_DETECT=20

PROF=LAB_LOCK_PROF
USR=LAB_APP_LOCKED
CREATE_AT="" DROP_AT=""
ROW_AFTER_CREATE="" ROW_AFTER_LOCK="" ROW_AFTER_ALERT=""
CODES=""

# bad_login: one login as the user with a wrong password through the PDB service, from the observer VM;
# prints the first ORA or TNS code of the answer, never the output
bad_login() {
  local out
  out=$(printf 'whenever sqlerror exit failure\nconnect "%s"/"%s"@%s\n' "$USR" "not_the_password_of_the_lab_user" "$PRIMARY_HOST.$DOMAIN:$LISTENER_PORT/pdb19" \
    | timeout --foreground "$REMOTE_TIMEOUT" ssh "${SSH_OPTS[@]}" "$OBSERVER_HOST" "sudo -u oracle env ORACLE_HOME=$OBSERVER_ORACLE_HOME $OBSERVER_ORACLE_HOME/bin/sqlplus -s -L /nolog" 2>&1)
  out=$(grep -E -o 'ORA-[0-9]+|TNS-[0-9]+' <<<"$out" | head -n1)
  echo "${out:-none}"
}
is_locked() { case $(acct_row "$USR") in LOCKED*) return 0 ;; *) return 1 ;; esac; }

eval "$(declare -f lab_precondition | sed '1s/^lab_precondition/base_pre/')"
lab_precondition() {
  base_pre || return 1
  acct_prepare "$PROF" "$USR" || return 1
}

inject() {
  local i c
  # set before the statements: a half-created pair (dropped ssh) is dropped too
  CREATE_AT=$(date +%s)
  acct_create "$PROF" 'FAILED_LOGIN_ATTEMPTS 2 PASSWORD_LOCK_TIME 1' "$USR" || { FAILS+=("creating profile $PROF and user $USR failed"); return 1; }
  ROW_AFTER_CREATE=$(acct_row "$USR")
  log "account after the create (status|expiry|seconds|lock): $ROW_AFTER_CREATE"
  [ "${ROW_AFTER_CREATE%%|*}" = OPEN ] || { FAILS+=("account after CREATE USER: $ROW_AFTER_CREATE"); return 1; }
  for i in 1 2 3 4; do
    c=$(bad_login)
    CODES="${CODES:+$CODES }$c"
    log "wrong-password login $i: $c"
    is_locked && break
  done
  ROW_AFTER_LOCK=$(acct_row "$USR")
  log "account after the failed logins: $ROW_AFTER_LOCK"
  is_locked || { FAILS+=("account not locked after the failed logins: $ROW_AFTER_LOCK (codes: $CODES)"); return 1; }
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
  local a=$CREATE_AT b=$DROP_AT open
  [ -n "$a" ] && [ -n "$b" ] || return 0
  open=$(series_max "oracledb.application_user.open{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\",oracledb.user.name=\"$USR\"}" "$a" "$b") || open=null
  EXTRA_JSON=$(jq -n -c --argjson a "$a" --argjson b "$b" --argjson open "${open:-null}" \
    --arg r1 "$ROW_AFTER_CREATE" --arg r2 "$ROW_AFTER_LOCK" --arg r3 "$ROW_AFTER_ALERT" --arg codes "$CODES" \
    '{create_epoch: $a, drop_epoch: $b, held_s: ($b - $a),
      application_user_open_series: $open,
      account_row_fields: "status|expiry_date|seconds_to_expiry|lock_date",
      account_after_create: $r1, account_after_failed_logins: $r2, account_after_alert: $r3,
      failed_login_codes: ($codes | split(" "))}')
  log "extra: $EXTRA_JSON"
}
run_scenario account-locked
