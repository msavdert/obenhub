#!/usr/bin/env bash
# Scenario user-session-limit (roadmap section 6): in PDB19 of the CDB19 primary (as sysdba, OS authentication) a lab-only profile LAB_SESS_PROF (SESSIONS_PER_USER 3, FAILED_LOGIN_ATTEMPTS UNLIMITED) and an application user LAB_APP_SESS with CREATE SESSION are created. Three logins from the observer VM through the listener each run DBMS_SESSION.SLEEP and hold a session, so the account is at 3 of 3. The password is random per run, reaches sqlplus on stdin only and is never printed or written. After the alert, three more logins with the right password are refused (ORA-02391). The limit is enforced while RESOURCE_LIMIT is TRUE (checked before the run; the 19c default).
# Expectation, derived from packs/oracledb-dg/rules.yml, queries-primary.yaml and queries-slow.yaml: oracledb.user.session.count 3 and .limit 3 (15 s), OracleUserSessionsNearLimit (above 0.85, hold 10m) fires for CDB19; the refused logins are LOGON records of the unified audit trail with RETURN_CODE 2391 and then oracledb.user.logon.failed.count, class session_limit (the records were measured on CDB19 19.33, 2026-12-31, the series has not run; the run fails when either is missing, because the rule's exception for a pool that stands at its limit reads them).
# ALLOW: the lab's limits for a long active call (60 s) and an idle session (60 s) are below the hold, and the held sessions may count as either; whether DBMS_SESSION.SLEEP reads as an idle wait was not measured.
# Timing: hold 10 m, receiver 15 s, delivery: DETECT_DEADLINE 960 s; the refused logins are read by the slow receiver up to 5 minutes later.
# Revert: the sessions are killed and user and profile dropped from the shared exit trap (lib-account.sh), with the net timer obenhub-sess-net on the VM for a killed run; the held sqlplus processes end with their sessions, or with HOLD_CAP.
# shellcheck disable=SC1091,SC2016,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-account.sh"

EXPECT=("OracleUserSessionsNearLimit:$PRIMARY_SID")
ALLOW=("OracleLongActiveCall:$PRIMARY_SID" "OracleSessionIdleLong:$PRIMARY_SID")
DETECT_TIMEOUT=960
DETECT_DEADLINE=960
HOLD_AFTER_DETECT=0

PROF=LAB_SESS_PROF
USR=LAB_APP_SESS
NET=obenhub-sess-net
NET_AFTER=3000
LIMIT=3
HOLD_CAP=2700
ALERT=OracleUserSessionsNearLimit
CREATE_AT="" DROP_AT="" LOGIN_AT="" LAB_PW="" HOLD_PIDS=()
SESSIONS_HELD="" REFUSED_CODES="" TRAIL_REFUSED="" COUNT_PEAK=none LIMIT_PEAK=none REFUSED_PEAK=none

connect_line() { printf 'connect "%s"/"%s"@%s\n' "$USR" "$LAB_PW" "$PRIMARY_HOST.$DOMAIN:$LISTENER_PORT/pdb19"; }
observer_sqlplus() { timeout --foreground "$1" ssh "${SSH_OPTS[@]}" "$OBSERVER_HOST" "sudo -u oracle env ORACLE_HOME=$OBSERVER_ORACLE_HOME $OBSERVER_ORACLE_HOME/bin/sqlplus -s /nolog"; }

# hold_one: one login that sleeps in the database; only the ORA codes of its output reach this log. printf is a shell builtin, so the
# password is in no argument list
hold_one() {
  { connect_line; printf 'exec dbms_session.sleep(%s)\n' "$HOLD_CAP"; } | observer_sqlplus "$HOLD_CAP" 2>&1 | grep -oE 'ORA-[0-9]{5}' >&2 &
  HOLD_PIDS+=("$!")
}
# held_count: sessions of the lab user
held_count() { in_pdb <<<"SELECT COUNT(*) FROM v\$session WHERE username = '$USR';" | tr -d '[:space:]'; }
all_held() { [ "$(held_count)" = "$LIMIT" ]; }
trail_refused() {
  in_pdb <<<"SELECT COUNT(*) FROM unified_audit_trail WHERE action_name = 'LOGON' AND return_code = 2391 AND dbusername = '$USR' AND event_timestamp_utc >= TIMESTAMP '1970-01-01 00:00:00' + NUMTODSINTERVAL($LOGIN_AT - 120, 'SECOND');" | tr -d '[:space:]'
}
series() { echo "oracledb.user.$1{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\",oracledb.user.name=\"$USR\"}"; }
refused_series() { [ "$(vm_query "max(last_over_time(oracledb.user.logon.failed.count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\",oracledb.user.name=\"$USR\",oracledb.logon.failure.class=\"session_limit\"}[10m]))")" != "" ]; }
peak() { series_max "$1" "$CREATE_AT" "$(date +%s)" | jq -r 'if . == null then "none" else .max end'; }

eval "$(declare -f lab_precondition | sed '1s/^lab_precondition/base_pre/')"
lab_precondition() {
  base_pre || return 1
  acct_prepare "$PROF" "$USR" || return 1
  [ "$(acct_net_state "$NET")" = "not-found not-found" ] || { PRE_ERR="the unit $NET is loaded on $PRIMARY_HOST: stop it first"; return 1; }
  [ "$(in_pdb <<<"SELECT value FROM v\$parameter WHERE name = 'resource_limit';" | tr -d '[:space:]')" = TRUE ] || { PRE_ERR="RESOURCE_LIMIT is not TRUE in $PDB: the session limit is not enforced"; return 1; }
  [ "$(vm_query "(count(ALERTS{alertname=\"$ALERT\",alertstate=~\"pending|firing\"}) or vector(0))")" = 0 ] || { PRE_ERR="$ALERT is already pending or firing"; return 1; }
  rn "$OBSERVER_HOST" test -x "$OBSERVER_ORACLE_HOME/bin/sqlplus" || { PRE_ERR="no sqlplus at $OBSERVER_ORACLE_HOME on $OBSERVER_HOST"; return 1; }
}

inject() {
  local i
  CREATE_AT=$(date +%s)
  acct_net_arm "$NET" "$NET_AFTER" "$PROF" "$USR" || { FAILS+=("arming the net timer $NET failed: nothing created"); CREATE_AT=""; return 1; }
  LAB_PW="Aa1$(openssl rand -hex 12)"
  # the password is in the statement: only the ORA codes of the answer are printed
  acct_codes in_pdb <<SQL || { FAILS+=("creating profile $PROF and user $USR failed"); return 1; }
whenever sqlerror exit failure
CREATE PROFILE $PROF LIMIT SESSIONS_PER_USER $LIMIT FAILED_LOGIN_ATTEMPTS UNLIMITED;
CREATE USER $USR IDENTIFIED BY "$LAB_PW" PROFILE $PROF;
GRANT CREATE SESSION TO $USR;
SQL
  LOGIN_AT=$(date +%s)
  for i in $(seq 1 "$LIMIT"); do hold_one; done
  wait_until 60 "$LIMIT sessions of $USR" all_held || { FAILS+=("$(held_count) sessions of $USR after 60 s, expected $LIMIT"); return 1; }
  SESSIONS_HELD=$(held_count)
  log "$SESSIONS_HELD sessions of $USR are held"
}
after_detect() {
  local i out
  COUNT_PEAK=$(peak "$(series session.count)") || COUNT_PEAK=none
  LIMIT_PEAK=$(peak "$(series session.limit)") || LIMIT_PEAK=none
  [ "$COUNT_PEAK" = "$LIMIT" ] && [ "$LIMIT_PEAK" = "$LIMIT" ] || { FAILS+=("series peaks: count '$COUNT_PEAK', limit '$LIMIT_PEAK', expected $LIMIT and $LIMIT"); return 1; }
  out=$({ for i in 1 2 3; do connect_line; done; } | observer_sqlplus "$REMOTE_TIMEOUT" 2>&1)
  REFUSED_CODES=$(grep -oE 'ORA-[0-9]{5}' <<<"$out" | tr '\n' ' ')
  log "three more logins: ${REFUSED_CODES:-no ORA code}"
  [ "$(grep -c 'ORA-02391' <<<"$out")" = 3 ] || { FAILS+=("the three logins over the limit answered '$REFUSED_CODES', expected ORA-02391 each"); return 1; }
  sleep 5
  TRAIL_REFUSED=$(trail_refused)
  log "audit trail: $TRAIL_REFUSED LOGON records with RETURN_CODE 2391"
  [ "$TRAIL_REFUSED" = 3 ] || { FAILS+=("the unified audit trail holds '$TRAIL_REFUSED' records with RETURN_CODE 2391 for 3 refused logins: the class session_limit and the rule's exception for refused logins rest on them"); return 1; }
  wait_until 420 "a session_limit sample of $USR" refused_series || { FAILS+=("no oracledb.user.logon.failed.count of class session_limit for $USR within 420 s"); return 1; }
  REFUSED_PEAK=$(peak "oracledb.user.logon.failed.count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\",oracledb.user.name=\"$USR\",oracledb.logon.failure.class=\"session_limit\"}") || REFUSED_PEAK=none
}
holders_gone() {
  local p
  for p in ${HOLD_PIDS[@]+"${HOLD_PIDS[@]}"}; do kill -0 "$p" 2>/dev/null && return 1; done
  return 0
}
revert() {
  [ -n "$CREATE_AT" ] || return 0
  acct_revert "$NET" "$PROF" "$USR" || return 1
  DROP_AT=$(date +%s)
  # their sessions are gone, so the clients end by themselves; a client that stays is ended by its timeout
  wait_until 60 "the held clients ended" holders_gone || log "a held sqlplus client is still running; its timeout ends it after $HOLD_CAP s"
}

extra_checks() {
  local a=$CREATE_AT b=$DROP_AT
  [ -n "$a" ] && [ -n "$b" ] || return 0
  EXTRA_JSON=$(jq -n -c --argjson a "$a" --argjson b "$b" --argjson lim "$LIMIT" --arg held "$SESSIONS_HELD" \
    --arg codes "$REFUSED_CODES" --arg trail "$TRAIL_REFUSED" --arg cp "$COUNT_PEAK" --arg lp "$LIMIT_PEAK" --arg rp "$REFUSED_PEAK" \
    '{create_epoch: $a, drop_epoch: $b, held_s: ($b - $a), sessions_per_user: $lim, sessions_held: $held,
      refused_login_codes: ($codes | split(" ") | map(select(. != ""))), trail_rows_2391: $trail,
      session_count_peak: $cp, session_limit_peak: $lp, session_limit_refusal_series_peak: $rp}')
  log "extra: $EXTRA_JSON"
}
run_scenario user-session-limit
