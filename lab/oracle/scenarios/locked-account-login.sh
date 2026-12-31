#!/usr/bin/env bash
# Scenario locked-account-login (roadmap section 6): the shape after a password change. In PDB19 of the CDB19 primary (as sysdba, OS authentication) a lab-only profile LAB_STORM_PROF (FAILED_LOGIN_ATTEMPTS 3, PASSWORD_LOCK_TIME 1) and an application user LAB_APP_STORM are created; then 20 logins with a wrong password go through the listener to the PDB service from the observer VM (one sqlplus, 20 connect lines; the password is a fixed wrong string, not a secret), as a client that still has the old password would. The first ones get ORA-01017 and lock the account (LOCKED(TIMED)), the rest get ORA-28000. 20 failures stay below the lab limit of OracleFailedLoginsHigh (40).
# Expectation, derived from packs/oracledb-dg/rules.yml and queries-slow.yaml: the unified audit trail holds one LOGON record with RETURN_CODE 28000 for each ORA-28000 answer (measured on CDB19 19.33, 2026-12-31; the run fails here when it does not), the slow receiver (every 5 minutes) reports oracledb.user.logon.failed.count, class locked, with that number for the observer's machine, and OracleLockedAccountLogins (above 10, hold 5m) and OracleApplicationAccountNotOpen (the timed lock, hold 5m) fire for CDB19. No other alert.
# Timing: a sample up to 5 minutes after the logins, the hold 5 minutes, delivery: DETECT_DEADLINE 960 s. After the revert the series ends with the next sample (the account is gone) and the alert resolves when the last sample is 10 minutes old: RESOLVE_TIMEOUT 1200 s.
# Revert: DROP USER and DROP PROFILE from the shared exit trap (lib-account.sh), with the net timer obenhub-storm-net on the VM for a killed run. The audit rows stay.
# shellcheck disable=SC1091,SC2016,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-account.sh"

EXPECT=("OracleLockedAccountLogins:$PRIMARY_SID" "OracleApplicationAccountNotOpen:$PRIMARY_SID")
ALLOW=()
DETECT_TIMEOUT=960
DETECT_DEADLINE=960
RESOLVE_TIMEOUT=1200
HOLD_AFTER_DETECT=0

PROF=LAB_STORM_PROF
USR=LAB_APP_STORM
NET=obenhub-storm-net
NET_AFTER=3600
N=20
ALERT=OracleLockedAccountLogins
CREATE_AT="" DROP_AT="" LOGIN_AT=""
ROW_AFTER_LOCK="" BAD=0 LOCKED=0 TRAIL_LOCKED="" SERIES_PEAK=none MACHINE=""

# storm: N wrong-password logins from the observer VM, one sqlplus; prints "<ORA-01017 answers> <ORA-28000 answers>", never the output
storm() {
  local out i
  out=$({ printf 'set feedback off\n'; for i in $(seq 1 "$N"); do printf 'connect "%s"/"%s"@%s\n' "$USR" "not_the_password_of_the_lab_user" "$PRIMARY_HOST.$DOMAIN:$LISTENER_PORT/pdb19"; done; } \
    | timeout --foreground "$REMOTE_TIMEOUT" ssh "${SSH_OPTS[@]}" "$OBSERVER_HOST" "sudo -u oracle env ORACLE_HOME=$OBSERVER_ORACLE_HOME $OBSERVER_ORACLE_HOME/bin/sqlplus -s /nolog" 2>&1)
  echo "$(grep -c 'ORA-01017' <<<"$out" || true) $(grep -c 'ORA-28000' <<<"$out" || true)"
}
# LOGON records of the lab user with RETURN_CODE 28000 since 120 s before the logins
trail_locked() {
  in_pdb <<<"SELECT COUNT(*) FROM unified_audit_trail WHERE action_name = 'LOGON' AND return_code = 28000 AND dbusername = '$USR' AND event_timestamp_utc >= TIMESTAMP '1970-01-01 00:00:00' + NUMTODSINTERVAL($LOGIN_AT - 120, 'SECOND');" | tr -d '[:space:]'
}
alert_active() { [ "$(vm_query "(count(ALERTS{alertname=\"$ALERT\",alertstate=~\"pending|firing\"}) or vector(0))")" != 0 ]; }

eval "$(declare -f lab_precondition | sed '1s/^lab_precondition/base_pre/')"
lab_precondition() {
  base_pre || return 1
  acct_prepare "$PROF" "$USR" || return 1
  [ "$(acct_net_state "$NET")" = "not-found not-found" ] || { PRE_ERR="the unit $NET is loaded on $PRIMARY_HOST: stop it first"; return 1; }
  # an earlier run's refused logins would be counted with this one's (the query counts 15 minutes)
  [ "$(in_pdb <<<"SELECT COUNT(*) FROM unified_audit_trail WHERE action_name = 'LOGON' AND return_code = 28000 AND dbusername = '$USR' AND event_timestamp_utc >= SYS_EXTRACT_UTC(SYSTIMESTAMP) - INTERVAL '20' MINUTE;" | tr -d '[:space:]')" = 0 ] || { PRE_ERR="the audit trail has ORA-28000 logins of $USR in the last 20 minutes: wait"; return 1; }
  if alert_active; then PRE_ERR="$ALERT is already pending or firing"; return 1; fi
  [ "$(vm_query "(count(ALERTS{alertname=\"OracleFailedLoginsHigh\",alertstate=~\"pending|firing\"}) or vector(0))")" = 0 ] || { PRE_ERR="OracleFailedLoginsHigh is already pending or firing"; return 1; }
  rn "$OBSERVER_HOST" test -x "$OBSERVER_ORACLE_HOME/bin/sqlplus" || { PRE_ERR="no sqlplus at $OBSERVER_ORACLE_HOME on $OBSERVER_HOST"; return 1; }
}

inject() {
  local counts
  CREATE_AT=$(date +%s)
  acct_net_arm "$NET" "$NET_AFTER" "$PROF" "$USR" || { FAILS+=("arming the net timer $NET failed: nothing created"); CREATE_AT=""; return 1; }
  acct_create "$PROF" 'FAILED_LOGIN_ATTEMPTS 3 PASSWORD_LOCK_TIME 1' "$USR" || { FAILS+=("creating profile $PROF and user $USR failed"); return 1; }
  LOGIN_AT=$(date +%s)
  counts=$(storm)
  BAD=${counts%% *} LOCKED=${counts##* }
  log "$N wrong-password logins: $BAD ORA-01017, $LOCKED ORA-28000"
  ROW_AFTER_LOCK=$(acct_row "$USR")
  log "account after the logins (status|expiry|seconds|lock): $ROW_AFTER_LOCK"
  case "$ROW_AFTER_LOCK" in 'LOCKED(TIMED)'*) ;; *) FAILS+=("account after the logins: $ROW_AFTER_LOCK, expected LOCKED(TIMED)"); return 1 ;; esac
  [ "$LOCKED" -gt 10 ] || { FAILS+=("$LOCKED ORA-28000 answers, more than 10 are needed for the alert"); return 1; }
  sleep 5
  TRAIL_LOCKED=$(trail_locked)
  log "audit trail: $TRAIL_LOCKED LOGON records with RETURN_CODE 28000"
  [ "$TRAIL_LOCKED" = "$LOCKED" ] || { FAILS+=("the unified audit trail holds '$TRAIL_LOCKED' records with RETURN_CODE 28000 for $LOCKED ORA-28000 answers: the query of oracledb.user.logon.failed.count rests on them"); return 1; }
}
after_detect() {
  local sel="oracledb.user.logon.failed.count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\",oracledb.user.name=\"$USR\",oracledb.logon.failure.class=\"locked\"}"
  SERIES_PEAK=$(series_max "$sel" "$CREATE_AT" "$(date +%s)" | jq -r 'if . == null then "none" else .max end') || SERIES_PEAK=none
  MACHINE=$(curl -fsS "$VM/api/v1/query" --data-urlencode "query=last_over_time(${sel}[10m])" | jq -r '[.data.result[].metric["oracledb.session.machine"]] | join(" ")') || MACHINE=""
  log "series peak $SERIES_PEAK, machine $MACHINE"
  [ "$SERIES_PEAK" = "$LOCKED" ] || { FAILS+=("oracledb.user.logon.failed.count peaked at '$SERIES_PEAK', expected $LOCKED"); return 1; }
}
revert() {
  [ -n "$CREATE_AT" ] || return 0
  acct_revert "$NET" "$PROF" "$USR" || return 1
  DROP_AT=$(date +%s)
}

extra_checks() {
  local a=$CREATE_AT b=$DROP_AT
  [ -n "$a" ] && [ -n "$b" ] || return 0
  EXTRA_JSON=$(jq -n -c --argjson a "$a" --argjson b "$b" --argjson n "$N" --arg bad "$BAD" --arg locked "$LOCKED" \
    --arg trail "$TRAIL_LOCKED" --arg peak "$SERIES_PEAK" --arg machine "$MACHINE" --arg r "$ROW_AFTER_LOCK" \
    '{create_epoch: $a, drop_epoch: $b, held_s: ($b - $a), logins_sent: $n, ora_01017: $bad, ora_28000: $locked,
      trail_rows_28000: $trail, locked_series_peak: $peak, machine: $machine,
      account_row_fields: "status|expiry_date|seconds_to_expiry|lock_date", account_after_logins: $r}')
  log "extra: $EXTRA_JSON"
}
run_scenario locked-account-login
