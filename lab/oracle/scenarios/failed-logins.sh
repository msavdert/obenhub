#!/usr/bin/env bash
# Scenario failed-logins (ADR 0010 tier 3, group 7): in PDB19 of the CDB19 primary on ora-au-lab a lab-only profile (LAB_FL7_PROF, FAILED_LOGIN_ATTEMPTS UNLIMITED, so the account never locks and OracleApplicationAccountNotOpen stays quiet) and an application user (LAB_FL7_USER, a password generated at run time that is never used, never printed and never written: lib-account.sh) are created, then N logins with a wrong password go through the listener to the PDB service from the observer VM (one sqlplus, N connect lines, the wrong password is a fixed string, not a secret). Each one is an ORA-01017 and a LOGON record with RETURN_CODE 1017 in the unified audit trail, written by the ORA_LOGON_FAILURES policy that the lab already has enabled (ADR 0010 decision 4: nothing is enabled or changed; packs/oracledb-dg/queries-slow.yaml has the sources).
# Expectation, derived from packs/oracledb-dg/rules.yml and queries-slow.yaml: the slow receiver (sql_query/primary_slow, every 5 minutes, primary only) reports oracledb.logon.failed.count for container PDB19 of CDB19: class bad_credentials N (the window is the last 15 minutes, so the value is N in up to three consecutive samples), classes locked, expired and other 0, and CDB$ROOT has its own four series (its value is the lab's background: recorded in the extra JSON as root_bad_credentials_peak, never asserted). Nothing from the standby. OracleFailedLoginsHigh (warning) is true once the sum of the classes of PDB19 is above the lab limit of 40 (inventory.yml; the production default is 100) and fires after its 5 minute hold. Suite mode makes FL7_N=15 wrong-password logins, below the limit: it takes the series as its detection, asserts that the series reads exactly N for bad_credentials and 0 for the other classes, that the audit trail holds N rows of the user (RETURN_CODE 1017) and none of another code, that the account is still OPEN, that the alert is not pending or firing, and that the standby has no series; EXPECT and ALLOW are empty, so any alert is reported as unexpected. FL7_FIRE=1 makes 50 (above the limit), waits for the delivered alert (sample up to 5 minutes, hold 5 minutes: DETECT_DEADLINE 1500 s) and, after the revert, for its resolution: the failures leave the 15 minute window about 15 to 20 minutes after the logins (the audit records themselves are not purged and stay in the trail, so the trail grows by N rows a run). In the extra JSON detect_kind is series, or alert with FL7_FIRE=1.
# Pre-flight refusals (all before any change; the bounded wait for the window is the only wait): the pair is not healthy and SYNCHRONIZED; PDB19 is not READ WRITE; the lab user or profile exists (lib-account.sh); the net timer or service unit is loaded; the receiver has no heartbeat or does not carry the query (four series per container); the lab limit in vmalert is not 40; the observer VM has no sqlplus; and a leftover of an earlier run or of anything else in the window: any failed login in PDB19 in the last 20 minutes in the audit trail other than the project's own users (SYS and logins with no user name count too), a non-zero sample of the PDB19 series, or OracleFailedLoginsHigh pending or firing. The leftover check waits (checked every 30 s, at most WAIT_OUT seconds, 1500) for the window to clear and refuses when it does not.
# Revert: from the shared exit trap (also on Ctrl-C and when the inject failed half way), idempotent, three attempts per step, a failing step is a FAILS entry and the next step still runs: DROP USER CASCADE and DROP PROFILE (only what exists), wait until neither remains, stop the net timer (only when the drops succeeded), pair healthy, and with FL7_FIRE=1 wait until the alert has resolved (the window must empty: up to about 20 minutes). Net on the VM side: a transient timer obenhub-fl7-net on ora-au-lab runs NET_AFTER seconds after the start (as the oracle user, OS authentication) the same drop in one pass and exits non-zero when it fails. If neither the revert nor the net can reach the database, DROP USER LAB_FL7_USER CASCADE and DROP PROFILE LAB_FL7_PROF have to be run by hand in PDB19; this path (neither revert nor net reaching the database) was not exercised. A role change of the pair during a run is not handled: the revert and the net run on the host that was the primary at the start, where after a switchover the drop fails (mounted standby); the user and profile are then on the new primary (Data Guard replicated them) and have to be dropped there by hand.
# shellcheck disable=SC1091,SC2016,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-account.sh"
# series_peak SELECTOR START END: highest value of the series in the window, or "none" (the same line as lib-long.sh, which this scenario does not source)
series_peak() { series_max "$1" "$2" "$3" | jq -r 'if . == null then "none" else .max end'; }

PROF=LAB_FL7_PROF
USR=LAB_FL7_USER
NET=obenhub-fl7-net
ALERT=OracleFailedLoginsHigh
LIM=40
# FL7_FIRE (0 or 1, validated in the pre-flight); 1: 50 wrong logins above the lab limit, wait for the delivered alert and its resolution
if [ "${FL7_FIRE:-0}" = 1 ]; then
  N=50
  EXPECT=("OracleFailedLoginsHigh:$PRIMARY_SID")
  DETECT_DEADLINE=1500
  DETECT_TIMEOUT=1500
else
  N=15
  EXPECT=()
fi
ALLOW=()
HOLD_AFTER_DETECT=0
# the receiver reads every 5 minutes: the first sample after the logins is up to 5 minutes later; the margin covers a slow collection
DETECT_WAIT=480
PENDING_WAIT=120
NET_AFTER=3000
WAIT_OUT=1500
# the alert resolves with the first sample after the failures left the 15 minute window (15 to 20 minutes after them) plus the evaluation
RESOLVE_TIMEOUT=1800
CLASS_RE='^(bad_credentials|locked|expired|other)$'

START_AT="" STOP_AT="" NET_TRIED="" USER_TRIED="" CON="" DETECT_AT="" GONE_AFTER="" LOGIN_AT="" TRAIL_LAG=""
LAG_BEFORE="" LAG_DURING="" LAG_AFTER="" CODES="" ROW_BEFORE="" ROW_AFTER="" TRAIL_ROWS="" TRAIL_OTHER=""
BAD_PEAK=none OTHER_PEAK=none ROOT_BAD_PEAK=none STANDBY_SERIES=none PENDING_N=none

# the net, run as oracle by the timer unit (env: ORACLE_*, PDB, USR, PROF): drop the lab user and profile if they exist; the exit code starts at 2 and is cleared only when the block ran to the end, so a failure or a compile error leaves it non-zero; 4 means the switch to the PDB failed. Run live as oracle on ora-au-lab with nonexistent names: exit 0, and with a nonexistent PDB exit 4 (obenhub-runs/t3g7/p2/net-dryrun.log); the timer itself never fired in a trial.
read -r -d '' NET_SCRIPT <<'NET_EOF'
export PATH="$ORACLE_HOME/bin:$PATH"
sqlplus -s -L '/ as sysdba' <<SQL
variable rc number
exec :rc := 2
whenever sqlerror exit 4
alter session set container=$PDB;
whenever sqlerror continue
DECLARE n NUMBER;
BEGIN
  SELECT COUNT(*) INTO n FROM dba_users WHERE username = '$USR';
  IF n > 0 THEN EXECUTE IMMEDIATE 'DROP USER $USR CASCADE'; END IF;
  SELECT COUNT(DISTINCT profile) INTO n FROM dba_profiles WHERE profile = '$PROF';
  IF n > 0 THEN EXECUTE IMMEDIATE 'DROP PROFILE $PROF'; END IF;
  :rc := 0;
EXCEPTION WHEN OTHERS THEN NULL;
END;
/
exit :rc
SQL
NET_EOF
oracle_home() { rn "$PRIMARY_HOST" awk -F: -v s="$PRIMARY_SID" '$1==s {print $2}' /etc/oratab; }

# bad_logins: N wrong-password logins through the PDB service from the observer VM, one sqlplus (no -L: a failed connect does not end the run);
# prints the number of ORA-01017 answers, never the output
bad_logins() {
  local out i
  out=$({ printf 'set feedback off\n'; for i in $(seq 1 "$N"); do printf 'connect "%s"/"%s"@%s\n' "$USR" "not_the_password_of_the_lab_user" "$PRIMARY_HOST.$DOMAIN:$LISTENER_PORT/pdb19"; done; } \
    | timeout --foreground "$REMOTE_TIMEOUT" ssh "${SSH_OPTS[@]}" "$OBSERVER_HOST" "sudo -u oracle env ORACLE_HOME=$OBSERVER_ORACLE_HOME $OBSERVER_ORACLE_HOME/bin/sqlplus -s /nolog" 2>&1)
  grep -c 'ORA-01017' <<<"$out" || true
}
# failed LOGON records of the PDB in the last M minutes, from the trail itself (the predicate of the query: UTC, only the project's own users left out, so SYS and unnamed logins count)
trail_recent() {
  ora_sql "$PRIMARY_SID" <<<"SELECT COUNT(*) FROM cdb_unified_audit_trail WHERE con_id = $CON AND action_name = 'LOGON' AND return_code <> 0 AND event_timestamp_utc >= SYS_EXTRACT_UTC(SYSTIMESTAMP) - INTERVAL '$1' MINUTE AND NVL(dbusername, ' ') NOT LIKE 'C##OBENHUB\_%' ESCAPE '\' AND NVL(dbusername, ' ') NOT LIKE 'OBENHUB\_%' ESCAPE '\';" | tr -d '[:space:]'
}
# "<rows with 1017>|<rows with another code>" of the lab user in the trail since 120 s before the first login (the user name is a lab name, not a label; the name is the same in every run, so earlier runs' rows must stay out: the pre-flight guarantees none in the last 20 minutes, the first trial 2 counted 65 with a 2 hour window, trial2.log)
trail_user() {
  ora_sql "$PRIMARY_SID" <<<"SELECT SUM(CASE WHEN return_code = 1017 THEN 1 ELSE 0 END) || '|' || SUM(CASE WHEN return_code NOT IN (0, 1017) THEN 1 ELSE 0 END) FROM cdb_unified_audit_trail WHERE con_id = $CON AND action_name = 'LOGON' AND dbusername = '$USR' AND event_timestamp_utc >= TIMESTAMP '1970-01-01 00:00:00' + NUMTODSINTERVAL($LOGIN_AT - 120, 'SECOND');" | tr -d '[:space:]'
}
# the newest sample (within 10 minutes) of a class of a container, or empty; class "all" is the sum over the classes
fl_series() {
  if [ "$2" = all ]; then
    vm_query "sum(last_over_time(oracledb.logon.failed.count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$1\"}[10m]))"
  else
    vm_query "max(last_over_time(oracledb.logon.failed.count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$1\",oracledb.logon.failure.class=\"$2\"}[10m]))"
  fi
}
alert_active() { [ "$(vm_query "(count(ALERTS{alertname=\"$ALERT\",alertstate=~\"pending|firing\",oracledb.container.name=\"$PDB\"}) or vector(0))")" != 0 ]; }

# net state, "<timer> <service>" load states; a transient unit that fired and failed stays loaded until reset-failed
net_state() { rn "$PRIMARY_HOST" systemctl show -p LoadState --value "$NET.timer" "$NET.service" | tr -s '\n' ' ' | sed 's/ *$//'; }
net_stop() {
  rn "$PRIMARY_HOST" systemctl stop "$NET.timer" "$NET.service" >/dev/null 2>&1
  rn "$PRIMARY_HOST" systemctl reset-failed "$NET.timer" "$NET.service" >/dev/null 2>&1
  [ "$(net_state)" = "not-found not-found" ]
}
drop_pair() { acct_drop "$PROF" "$USR"; }

# window_clear: nothing of anyone's in the 20 minute window of the trail for the PDB, the PDB series reads 0, the rule is quiet; sets WIN_WHY
window_clear() {
  local a b
  a=$(trail_recent 20) || { WIN_WHY="cannot read CDB_UNIFIED_AUDIT_TRAIL"; return 1; }
  [[ $a =~ ^[0-9]+$ ]] || { WIN_WHY="the trail count is not a number: '$a'"; return 1; }
  [ "$a" = 0 ] || { WIN_WHY="$a failed login(s) in $PDB (the project's own users left out; SYS and unnamed ones count) in the last 20 minutes in the audit trail"; return 1; }
  b=$(fl_series "$PDB" all)
  [ "$b" = 0 ] 2>/dev/null || { WIN_WHY="oracledb.logon.failed.count of $PDB sums to '$b' in the last 10 minutes, expected 0"; return 1; }
  if alert_active; then WIN_WHY="$ALERT is pending or firing"; return 1; fi
  return 0
}

eval "$(declare -f lab_precondition | sed '1s/^lab_precondition/base_pre/')"
lab_precondition() {
  local s n c i t0
  base_pre || return 1
  case "${FL7_FIRE:-0}" in 0 | 1) ;; *) PRE_ERR="FL7_FIRE must be 0 or 1, not '${FL7_FIRE}'"; return 1 ;; esac
  acct_prepare "$PROF" "$USR" || return 1
  CON=$(ora_sql "$PRIMARY_SID" <<<"SELECT con_id FROM v\$containers WHERE name = '$PDB';" | tr -d '[:space:]')
  [[ $CON =~ ^[0-9]+$ ]] || { PRE_ERR="cannot read the CON_ID of $PDB"; return 1; }
  s=$(net_state)
  [ "$s" = "not-found not-found" ] || { PRE_ERR="the unit $NET.timer or $NET.service already exists on $PRIMARY_HOST (load states '$s'; stop it and reset-failed first)"; return 1; }
  rn "$OBSERVER_HOST" test -x "$OBSERVER_ORACLE_HOME/bin/sqlplus" || { PRE_ERR="no sqlplus at $OBSERVER_ORACLE_HOME/bin on $OBSERVER_HOST"; return 1; }
  sync_ok || { PRE_ERR="the pair is not SYNCHRONIZED (protection level and fast-start failover status)"; return 1; }
  [ "$(vm_query "count(last_over_time(oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}[2m]))")" -ge 1 ] 2>/dev/null \
    || { PRE_ERR="the receiver reports no heartbeat for $PRIMARY_SID"; return 1; }
  for c in "$PDB" 'CDB$ROOT'; do
    n=$(vm_query "count(last_over_time(oracledb.logon.failed.count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$c\"}[10m]))")
    [ "$n" = 4 ] 2>/dev/null || { PRE_ERR="oracledb.logon.failed.count of $c of $PRIMARY_SID has '$n' series in the last 10 minutes, expected 4 (one per class; none: the slow receiver does not carry the query, mise run lab:oracle:collector)"; return 1; }
  done
  [ "$(vm_query 'obenhub.oracledb.failed_logins.limit')" = "$LIM" ] 2>/dev/null \
    || { PRE_ERR="obenhub.oracledb.failed_logins.limit is not $LIM in the lab's vmalert (inventory.yml not loaded: docker compose up --force-recreate vmalert)"; return 1; }
  # leftovers: wait for the window to clear (bounded), then refuse
  t0=$(date +%s)
  WIN_WHY=""
  until window_clear; do
    if [ $(($(date +%s) - t0)) -ge "$WAIT_OUT" ]; then PRE_ERR="the window did not clear in ${WAIT_OUT}s: $WIN_WHY (an earlier run, or someone else's failed logins; the records stay in the trail, the window empties 20 minutes after the last)"; return 1; fi
    log "waiting for the failed-login window to clear: $WIN_WHY"
    sleep 30
  done
  LAG_BEFORE=$(lag_pair)
  log "$PDB (con_id $CON) open READ WRITE, no $USR or $PROF, no failed login in the window, series 0, limit $LIM, N $N; lag before (transport apply) $LAG_BEFORE"
}

inject() {
  local oh t0 now a b r
  oh=$(oracle_home) && [ -n "$oh" ] || { FAILS+=("cannot resolve ORACLE_HOME of $PRIMARY_SID from /etc/oratab on $PRIMARY_HOST: nothing created"); return 1; }
  NET_TRIED=1
  START_AT=$(date +%s)
  # the net first: it covers a half-made state
  rn "$PRIMARY_HOST" systemd-run --unit="$NET" --collect --quiet --on-active="$NET_AFTER" --uid=oracle \
    --setenv=ORACLE_SID="$PRIMARY_SID" --setenv=ORACLE_HOME="$oh" --setenv=PATH="/usr/bin:/bin" --setenv=PDB="$PDB" --setenv=USR="$USR" --setenv=PROF="$PROF" \
    bash -c "$NET_SCRIPT" || { FAILS+=("systemd-run of the net timer $NET failed"); return 1; }
  USER_TRIED=1
  acct_create "$PROF" 'FAILED_LOGIN_ATTEMPTS UNLIMITED' "$USR" || { FAILS+=("creating profile $PROF and user $USR failed"); return 1; }
  ROW_BEFORE=$(acct_row "$USR")
  log "account after the create (status|expiry|seconds|lock): $ROW_BEFORE"
  [ "${ROW_BEFORE%%|*}" = OPEN ] || { FAILS+=("account after CREATE USER: $ROW_BEFORE"); return 1; }
  LOGIN_AT=$(date +%s)
  r=$(bad_logins)
  CODES=$r
  log "$N wrong-password logins sent, $r answered ORA-01017"
  [[ $r =~ ^[0-9]+$ ]] && [ "$r" = "$N" ] || { FAILS+=("$r of $N logins answered ORA-01017"); return 1; }
  # the records reach the trail: measured here, no wait is assumed (a failed login is a committed insert, Security Guide: queued-write mode is deprecated)
  t0=$(date +%s)
  while :; do
    r=$(trail_user)
    [ "${r%%|*}" = "$N" ] && break
    now=$(date +%s)
    if [ $((now - t0)) -ge 60 ]; then FAILS+=("the trail holds '$r' (1017 rows|other rows) of $USR 60 s after $N failed logins"); return 1; fi
    sleep 2
  done
  TRAIL_LAG=$(($(date +%s) - LOGIN_AT))
  TRAIL_ROWS=${r%%|*}
  TRAIL_OTHER=${r##*|}
  ROW_AFTER=$(acct_row "$USR")
  log "the trail holds $TRAIL_ROWS rows of $USR ${TRAIL_LAG}s after the first login (other codes: $TRAIL_OTHER); account: $ROW_AFTER"
  # detection = a sample with bad_credentials >= N for the PDB (the receiver reads every 5 minutes; the pre-flight made sure the series read 0 before)
  t0=$(date +%s)
  while :; do
    a=$(fl_series "$PDB" bad_credentials)
    [ -n "$a" ] && [ "$a" -ge "$N" ] 2>/dev/null && break
    now=$(date +%s)
    if [ $((now - t0)) -ge "$DETECT_WAIT" ]; then FAILS+=("no sample with bad_credentials >= $N for $PDB within ${DETECT_WAIT}s (read '$a')"); return 1; fi
    sleep 10
  done
  DETECT_AT=$(now_ts)
  # suite mode: the series is the detection (T_DETECT, S_DETECT). FL7_FIRE=1: the delivered alert is, and lib-core sets T_DETECT from it; setting it here would make
  # lib-core wait for a resolution of an alert that never fired and record a false detection when the alert is not delivered
  if [ "${FL7_FIRE:-0}" != 1 ]; then
    T_DETECT=$DETECT_AT
    S_DETECT=$(secs "$T_INJECT" "$T_DETECT")
  fi
  b=$a
  log "the series is read back (bad_credentials $b) $(secs "$T_INJECT" "$DETECT_AT")s after the injection"
  return 0
}

after_detect() {
  local rc=0 base=${START_AT:-0} v now i cls
  now=$(date +%s)
  # the account did not lock: FAILED_LOGIN_ATTEMPTS UNLIMITED
  [ "${ROW_AFTER%%|*}" = OPEN ] || { FAILS+=("account after the failed logins: '$ROW_AFTER', expected OPEN (the profile has FAILED_LOGIN_ATTEMPTS UNLIMITED)"); rc=1; }
  [ "$TRAIL_OTHER" = 0 ] || { FAILS+=("the trail holds $TRAIL_OTHER rows of $USR with a return code other than 1017"); rc=1; }
  BAD_PEAK=$(series_peak "oracledb.logon.failed.count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\",oracledb.logon.failure.class=\"bad_credentials\"}" "$base" "$now") || BAD_PEAK=none
  [ "$BAD_PEAK" = "$N" ] || { FAILS+=("oracledb.logon.failed.count bad_credentials of $PDB peaked at '$BAD_PEAK', expected exactly $N"); rc=1; }
  OTHER_PEAK=0
  for cls in locked expired other; do
    v=$(series_peak "oracledb.logon.failed.count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\",oracledb.logon.failure.class=\"$cls\"}" "$base" "$now") || v=none
    [ "$v" = 0 ] || { FAILS+=("oracledb.logon.failed.count $cls of $PDB peaked at '$v', expected 0"); rc=1; OTHER_PEAK=$v; }
  done
  # the root has its own four series; its value is the lab's background (about 12 failures an hour, a few more during fsfo-failover) and is recorded, never asserted:
  # the logins went to the PDB service, but a root count that happens to reach N (or any value) says nothing about this run
  ROOT_BAD_PEAK=$(series_peak "oracledb.logon.failed.count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"CDB\$ROOT\",oracledb.logon.failure.class=\"bad_credentials\"}" "$base" "$now") || ROOT_BAD_PEAK=none
  # the standby is not read: no series of the group from it
  v=$(vm_query "count(last_over_time(oracledb.logon.failed.count{service.instance.id=\"$STANDBY_SID\"}[$((now - base + 60))s])) or vector(0)")
  STANDBY_SERIES=${v:-none}
  [ "$STANDBY_SERIES" = 0 ] || { FAILS+=("the standby $STANDBY_SID has series oracledb.logon.failed.count ($STANDBY_SERIES): the query is read on the primary only"); rc=1; }
  if [ "${FL7_FIRE:-0}" != 1 ]; then
    # suite mode: N is below the lab limit, so the rule must not be pending or firing
    for i in $(seq 1 $((PENDING_WAIT / 10))); do sleep 10; done
    PENDING_N=$(vm_query "count(ALERTS{alertname=\"$ALERT\",alertstate=~\"pending|firing\",oracledb.container.name=\"$PDB\"}) or vector(0)")
    [ "$PENDING_N" = 0 ] || { FAILS+=("$ALERT is pending or firing with $N failures against the limit $LIM ($PENDING_N)"); rc=1; }
  else
    # the delivered alert is matched by name and instance, not by container: prove that the one for the PDB fires, not one for the root
    wait_until 60 "$ALERT firing for $PDB" alert_firing || { FAILS+=("$ALERT was delivered but is not firing for $PDB"); rc=1; }
    PENDING_N=$(vm_query "count(ALERTS{alertname=\"$ALERT\",alertstate=\"firing\",oracledb.container.name=\"$PDB\"}) or vector(0)")
  fi
  LAG_DURING=$(lag_pair)
  return "$rc"
}

alert_firing() { [ "$(vm_query "count(ALERTS{alertname=\"$ALERT\",alertstate=\"firing\",oracledb.container.name=\"$PDB\"})")" = 1 ]; }
alert_gone() { [ "$(vm_query "(count(ALERTS{alertname=\"$ALERT\",alertstate=~\"pending|firing\",oracledb.container.name=\"$PDB\"}) or vector(0))")" = 0 ]; }
revert() {
  local rc=0
  [ -n "$NET_TRIED" ] || return 0
  STOP_AT=$(date +%s)
  if [ -n "$USER_TRIED" ]; then
    retry drop_pair || { FAILS+=("dropping $USR and $PROF failed three times: they may be left in $PDB (DROP USER $USR CASCADE; DROP PROFILE $PROF;)"); rc=1; }
  fi
  wait_until 60 "lab user and profile gone" acct_gone "$PROF" "$USR" || { FAILS+=("$USR or $PROF still exists in $PDB after the drop"); rc=1; }
  if [ "$rc" = 0 ]; then
    retry net_stop || { FAILS+=("stopping the net timer $NET failed three times (it drops the user itself $NET_AFTER s after the start)"); rc=1; }
  else
    FAILS+=("the net timer $NET is left armed: a drop did not succeed, it retries it $NET_AFTER s after the start")
  fi
  wait_until 300 "pair healthy" healthy_pair || { FAILS+=("pair not healthy after the drop"); rc=1; }
  LAG_AFTER=$(lag_pair)
  # the audit records stay: the alert resolves when the failures leave the 15 minute window (suite mode never crossed the limit)
  if [ "${FL7_FIRE:-0}" = 1 ] && [ "$rc" = 0 ]; then
    if wait_until "$RESOLVE_TIMEOUT" "$ALERT resolved" alert_gone; then
      GONE_AFTER=$(($(date +%s) - STOP_AT))
    else
      FAILS+=("$ALERT is still pending or firing ${RESOLVE_TIMEOUT}s after the revert")
      rc=1
    fi
  fi
  return "$rc"
}

extra_checks() {
  local a=${START_AT:-} b=${STOP_AT:-} sb hb hbs err
  [ -n "$a" ] && [ -n "$b" ] || return 0
  sb=$(series_stats "oracledb.logon.failed.count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\",oracledb.logon.failure.class=\"bad_credentials\"}" "$a" "$b" 300) || sb=null
  hb=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 15) || hb=null
  hbs=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$STANDBY_SID\"}" "$a" "$b" 15) || hbs=null
  err=$(collector_errors "$START_AT" "$b") || err=null
  EXTRA_JSON=$(jq -n -c --argjson s0 "$START_AT" --argjson b "$b" --argjson sb "${sb:-null}" \
    --arg bpeak "$BAD_PEAK" --arg opeak "$OTHER_PEAK" --arg rbpeak "$ROOT_BAD_PEAK" --arg stby "$STANDBY_SERIES" --arg pend "$PENDING_N" \
    --argjson hb "${hb:-null}" --argjson hbs "${hbs:-null}" --argjson err "${err:-null}" --arg pdb "$PDB" --arg usr "$USR" --argjson lim "$LIM" --argjson n "$N" \
    --arg trows "$TRAIL_ROWS" --arg tother "$TRAIL_OTHER" --arg tlag "$TRAIL_LAG" --arg r0 "$ROW_BEFORE" --arg r1 "$ROW_AFTER" --arg gone "$GONE_AFTER" --arg dat "$DETECT_AT" \
    --argjson fire "${FL7_FIRE:-0}" --arg kind "$([ "${FL7_FIRE:-0}" = 1 ] && echo alert || echo series)" \
    --arg l0 "$LAG_BEFORE" --arg l1 "$LAG_DURING" --arg l2 "$LAG_AFTER" \
    '{pdb: $pdb, user: $usr, limit: $lim, logins_sent: $n, start_epoch: $s0, stop_epoch: $b, held_s: ($b - $s0), detect_kind: $kind, detected_series_at: $dat, fl7_fire: $fire,
      trail: {rows_1017: $trows, rows_other: $tother, s_from_first_login_to_all_rows: $tlag},
      account_row_fields: "status|expiry_date|seconds_to_expiry|lock_date", account_before: $r0, account_after: $r1,
      oracledb_receiver: {bad_credentials_peak: $bpeak, other_classes_peak: $opeak, root_bad_credentials_peak: $rbpeak, standby_series: $stby,
        rule_active_count: $pend, alert_gone_s_after_stop: $gone, bad_credentials_series: $sb},
      heartbeat_primary: $hb, heartbeat_standby: $hbs, collector_log: $err,
      lag_transport_apply_s: {before: $l0, during: $l1, after_stop: $l2}}')
  log "extra: $EXTRA_JSON"
}
run_scenario failed-logins
