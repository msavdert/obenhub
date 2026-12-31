#!/usr/bin/env bash
# Scenario pdb-closed (roadmap section 6): PDB19 of the CDB19 primary on ora-au-lab is closed with ALTER PLUGGABLE DATABASE PDB19 CLOSE IMMEDIATE (as sysdba, operating-system authentication) while the instance stays OPEN READ WRITE. The saved state is not touched (no SAVE STATE and no DISCARD STATE). Everything in PDB19 stops: its sessions are ended and no application account can connect.
# Expectation, derived from packs/oracledb-dg/rules.yml and queries.yaml: the sql_query receiver (C##OBENHUB_DG as SYSDG, 15 s) reports oracledb.pluggable_database.open 0 for PDB19 on CDB19, and OraclePluggableDatabaseNotOpen (hold 3m, behind up to 30 s of the old value) fires for CDB19. After the alert the same run takes the second state: the PDB is opened READ WRITE RESTRICTED, the series reads 0 with restricted YES, and the one alert stays active; OraclePrimaryNotOpenReadWrite must stay quiet (the instance is not restricted).
# What else depends on PDB19 and goes silent while it is closed, because its rows are gone from the views the queries read (from the queries, not from a run): OracleApplicationAccountNotOpen and OracleAccountExpiringSoon for its accounts, OracleTablespaceUsageHigh and OracleTablespaceOffline for its tablespaces, the alerts of its sessions (long transaction, long active call, idle session, failed logins, resumable suspended) and of its objects and jobs (invalid objects, unusable index, stale statistics, scheduler jobs, sequences, SYSAUX and audit trail size). None of them is active at the start (the pre-flight wants a clean Alertmanager), so ALLOW is empty and any other alert is reported as unexpected. Datafiles and restore points are read from V$ views of the root and stay.
# What the application sees is recorded, not assumed: a fresh login as C##OBENHUB_MON (a common user without an administrative privilege, standing in for an application) to the service of PDB19 through the listener, before the close, while closed, while restricted and after the revert; and a query of a dictionary view inside the closed PDB from a sysdba session. ORA-01109 was seen by hand on 26ai Free on 2026-11-02; what 19c answers is in extra.codes.
# Pre-flight refusals (all before any change): the pair is not healthy; PDB19 is not READ WRITE and unrestricted; its saved state on this instance is not OPEN (the revert and a restart of the instance rely on it); the application login to it fails; the net unit exists; the series of PDB19 does not read 1; the alert is pending or firing.
# Revert: from the shared exit trap (also on Ctrl-C and when the inject failed half way), idempotent, three attempts to open: close the PDB when it is restricted or in another open state, open it READ WRITE; then assert it is READ WRITE and not restricted, the saved state, the application accounts (CDB_USERS) and the services of PDB19 are as before, the application login works and the series reads 1. After the last of these checks the state is read once more and the PDB opened again if it is not READ WRITE and unrestricted.
# Net on the VM side: a transient timer obenhub-pdb-net on ora-au-lab runs the same open as the oracle user once, NET_AFTER seconds after it was armed, so a dead control machine does not leave PDB19 closed; it does not try again. The revert stops it only after that last good read, and only when the CLOSE IMMEDIATE of the inject returned 0 or was never sent: a CLOSE cut off by Ctrl-C or by REMOTE_TIMEOUT may still run in the database and close the PDB after the revert, so then the timer stays armed and the run fails.
# Every failure of the revert names the command to run by hand (MANUAL below). A role change of the pair during a run is not handled: the revert and the net run on the host that was the primary at the start, where after a switchover the open fails (mounted standby); PDB19 has then to be checked and opened by hand on the new primary.
# shellcheck disable=SC1091,SC2016,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

PDB=PDB19
NET=obenhub-pdb-net
ALERT=OraclePluggableDatabaseNotOpen
MANUAL="By hand, on the current primary, as sysdba in CDB\$ROOT: ALTER PLUGGABLE DATABASE $PDB CLOSE IMMEDIATE; (only when V\$PDBS shows it open but restricted or not READ WRITE), then ALTER PLUGGABLE DATABASE $PDB OPEN READ WRITE;"
EXPECT=("OraclePluggableDatabaseNotOpen:$PRIMARY_SID")
ALLOW=()
# up to 15 s to the first sample, 30 s of the old value, 3 m hold, evaluation and delivery
DETECT_DEADLINE=480
HOLD_AFTER_DETECT=0
SERIES_WAIT=120
# longer than the time from the close to the revert: detection 480 s, then the restricted step (a wait of SERIES_WAIT, 60 s and the probes)
NET_AFTER=1200

TRIED="" NET_TRIED="" CLOSE_DONE="" CLOSE_AT="" OPEN_AT=""
STATE_BEFORE="" STATE_CLOSED="" STATE_RESTRICTED="" STATE_AFTER=""
SAVED_BEFORE="" SAVED_CLOSED="" SAVED_AFTER=""
USERS_BEFORE="" USERS_AFTER="" SERVICES_BEFORE="" SERVICES_AFTER=""
LOGIN_BEFORE="" LOGIN_CLOSED="" LOGIN_RESTRICTED="" LOGIN_AFTER="" SQL_CLOSED=""
SILENT_CLOSED=null ALERT_RESTRICTED=""

# the net, run as oracle by the timer unit (env: ORACLE_*, PDB): the same open as open_pdb; a failure exits non-zero
read -r -d '' NET_SCRIPT <<'NET_EOF'
export PATH="$ORACLE_HOME/bin:$PATH"
sqlplus -s -L '/ as sysdba' <<SQL
whenever sqlerror exit failure
DECLARE
  m VARCHAR2(10);
  r VARCHAR2(3);
BEGIN
  SELECT open_mode, NVL(restricted, 'NO') INTO m, r FROM v\$pdbs WHERE name = '$PDB';
  IF m <> 'MOUNTED' AND NOT (m = 'READ WRITE' AND r = 'NO') THEN
    EXECUTE IMMEDIATE 'ALTER PLUGGABLE DATABASE $PDB CLOSE IMMEDIATE';
    m := 'MOUNTED';
  END IF;
  IF m = 'MOUNTED' THEN
    EXECUTE IMMEDIATE 'ALTER PLUGGABLE DATABASE $PDB OPEN READ WRITE';
  END IF;
END;
/
exit
SQL
NET_EOF
oracle_home() { rn "$PRIMARY_HOST" awk -F: -v s="$PRIMARY_SID" '$1==s {print $2}' /etc/oratab; }
net_state() { rn "$PRIMARY_HOST" systemctl show -p LoadState --value "$NET.timer" "$NET.service" | tr -s '\n' ' ' | sed 's/ *$//'; }
net_stop() {
  rn "$PRIMARY_HOST" systemctl stop "$NET.timer" "$NET.service" >/dev/null 2>&1
  rn "$PRIMARY_HOST" systemctl reset-failed "$NET.timer" "$NET.service" >/dev/null 2>&1
  [ "$(net_state)" = "not-found not-found" ]
}

trim() { tr -d '\r' | sed 's/^ *//; s/ *$//' | { grep . || true; }; }
# "<open mode>|<restricted>" of the PDB
pdb_state() { ora_sql "$PRIMARY_SID" <<<"SELECT open_mode || '|' || NVL(restricted, 'NO') FROM v\$pdbs WHERE name = '$PDB';" | trim; }
# the saved state of the PDB for this instance, "none" when there is no row
saved_state() { ora_sql "$PRIMARY_SID" <<<"SELECT NVL(MAX(s.state || '/' || s.restricted), 'none') FROM dba_pdb_saved_states s JOIN v\$instance i ON i.instance_name = s.instance_name WHERE s.con_name = '$PDB';" | trim; }
# application accounts of the PDB with their status, one line; empty when the PDB is closed
app_users() { ora_sql "$PRIMARY_SID" <<<"SELECT u.username || '=' || u.account_status FROM cdb_users u JOIN v\$containers c ON c.con_id = u.con_id WHERE c.name = '$PDB' AND u.oracle_maintained = 'N' ORDER BY u.username;" | trim | paste -sd ';' -; }
services() { ora_sql "$PRIMARY_SID" <<<"SELECT s.name FROM v\$active_services s JOIN v\$containers c ON c.con_id = s.con_id WHERE c.name = '$PDB' ORDER BY s.name;" | trim | paste -sd ';' -; }
# app_login: mon_login (lib.sh) to the default service of the PDB, which carries its name; "ok" or the first ORA or TNS code
app_login() { PRIMARY_SID=${PDB,,} mon_login full; }
app_login_ok() { [ "$(app_login)" = ok ]; }
# the error code of a query of a dictionary view in the closed PDB, or "none"
closed_query_code() {
  local out
  out=$(in_pdb <<<'SELECT COUNT(*) FROM dba_users;') && { echo none; return 0; }
  grep -m1 -E -o 'ORA-[0-9]+' <<<"$out" || echo failed
}
# the newest value of the PDB's series on the primary under a label matcher (the series of an earlier state lingers in the window)
series_is() { # MATCHER VALUE
  [ "$(vm_query "max(last_over_time(oracledb.pluggable_database.open{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\",$1}[30s]))")" = "$2" ]
}
alert_firing() { [ "$(vm_query "(count(ALERTS{alertname=\"$1\",alertstate=\"firing\",service.instance.id=\"$PRIMARY_SID\"}) or vector(0))")" = "$2" ]; }

open_pdb() {
  ora_sql "$PRIMARY_SID" >/dev/null <<SQL
DECLARE
  m VARCHAR2(10);
  r VARCHAR2(3);
BEGIN
  SELECT open_mode, NVL(restricted, 'NO') INTO m, r FROM v\$pdbs WHERE name = '$PDB';
  IF m <> 'MOUNTED' AND NOT (m = 'READ WRITE' AND r = 'NO') THEN
    EXECUTE IMMEDIATE 'ALTER PLUGGABLE DATABASE $PDB CLOSE IMMEDIATE';
    m := 'MOUNTED';
  END IF;
  IF m = 'MOUNTED' THEN
    EXECUTE IMMEDIATE 'ALTER PLUGGABLE DATABASE $PDB OPEN READ WRITE';
  END IF;
END;
/
SQL
}

eval "$(declare -f lab_precondition | sed '1s/^lab_precondition/base_pre/')"
lab_precondition() {
  local s
  base_pre || return 1
  pw_ok || { PRE_ERR="ORA_MON_PASSWORD in lab/oracle/.env is missing or not the lab's form (needed for the application login probe)"; return 1; }
  STATE_BEFORE=$(pdb_state) || { PRE_ERR="cannot read V\$PDBS of $PRIMARY_SID"; return 1; }
  [ "$STATE_BEFORE" = 'READ WRITE|NO' ] || { PRE_ERR="$PDB on $PRIMARY_SID is '$STATE_BEFORE' (open mode|restricted), not READ WRITE|NO: not ours, not touched"; return 1; }
  SAVED_BEFORE=$(saved_state) || { PRE_ERR="cannot read DBA_PDB_SAVED_STATES of $PRIMARY_SID"; return 1; }
  [[ $SAVED_BEFORE == OPEN/* ]] || { PRE_ERR="the saved state of $PDB on this instance is '$SAVED_BEFORE', not OPEN: a restart would leave it mounted"; return 1; }
  USERS_BEFORE=$(app_users) && [ -n "$USERS_BEFORE" ] || { PRE_ERR="cannot read the application accounts of $PDB"; return 1; }
  SERVICES_BEFORE=$(services) && [ -n "$SERVICES_BEFORE" ] || { PRE_ERR="cannot read the services of $PDB"; return 1; }
  LOGIN_BEFORE=$(app_login)
  [ "$LOGIN_BEFORE" = ok ] || { PRE_ERR="the application login to the service of $PDB does not work before the run: $LOGIN_BEFORE"; return 1; }
  s=$(net_state)
  [ "$s" = "not-found not-found" ] || { PRE_ERR="the unit $NET.timer or $NET.service already exists on $PRIMARY_HOST (load states '$s'; stop it and reset-failed first)"; return 1; }
  series_is 'oracledb.pluggable_database.open_mode="READ WRITE"' 1 || { PRE_ERR="VictoriaMetrics does not hold oracledb.pluggable_database.open 1 for $PDB of $PRIMARY_SID (queries.yaml deployed? lab:oracle:collector)"; return 1; }
  [ "$(vm_query "(count(ALERTS{alertname=\"$ALERT\",alertstate=~\"pending|firing\"}) or vector(0))")" = 0 ] 2>/dev/null \
    || { PRE_ERR="the alert $ALERT is already pending or firing"; return 1; }
  log "$PDB is READ WRITE, saved state $SAVED_BEFORE, services $SERVICES_BEFORE, accounts $USERS_BEFORE, application login ok"
}

inject() {
  local OH
  OH=$(oracle_home) && [ -n "$OH" ] || { FAILS+=("cannot resolve ORACLE_HOME of $PRIMARY_SID from /etc/oratab on $PRIMARY_HOST: nothing changed"); return 1; }
  NET_TRIED=1
  # the net first: it covers a half-made state
  rn "$PRIMARY_HOST" systemd-run --unit="$NET" --collect --quiet --on-active="$NET_AFTER" --uid=oracle \
    --setenv=ORACLE_SID="$PRIMARY_SID" --setenv=ORACLE_HOME="$OH" --setenv=PATH="/usr/bin:/bin" --setenv=PDB="$PDB" \
    bash -c "$NET_SCRIPT" || { FAILS+=("systemd-run of the net timer $NET failed"); return 1; }
  TRIED=1
  CLOSE_AT=$(date +%s)
  ora_sql "$PRIMARY_SID" <<<"ALTER PLUGGABLE DATABASE $PDB CLOSE IMMEDIATE;" >/dev/null || { FAILS+=("ALTER PLUGGABLE DATABASE $PDB CLOSE IMMEDIATE failed"); return 1; }
  CLOSE_DONE=1
  STATE_CLOSED=$(pdb_state) || STATE_CLOSED=unreadable
  [ "${STATE_CLOSED%%|*}" = MOUNTED ] || { FAILS+=("$PDB is '$STATE_CLOSED' after the close, expected MOUNTED"); return 1; }
  log "$PDB closed: $STATE_CLOSED"
}

after_detect() {
  local rc=0 users tbs
  SAVED_CLOSED=$(saved_state) || SAVED_CLOSED=unreadable
  [ "$SAVED_CLOSED" = "$SAVED_BEFORE" ] || { FAILS+=("the saved state changed with the close: $SAVED_BEFORE, then $SAVED_CLOSED"); rc=1; }
  LOGIN_CLOSED=$(app_login)
  [ "$LOGIN_CLOSED" != ok ] || { FAILS+=("the application login works while $PDB is closed"); rc=1; }
  SQL_CLOSED=$(closed_query_code)
  users=$(vm_query "(count(last_over_time(oracledb.application_user.open{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}[1m])) or vector(0))")
  tbs=$(vm_query "(count(last_over_time(oracledb.tablespace_size.usage{service.instance.id=\"$PRIMARY_SID\",oracle.db.pdb=\"$PDB\"}[1m])) or vector(0))")
  SILENT_CLOSED=$(jq -n -c --arg u "$users" --arg t "$tbs" '{application_user_series: $u, tablespace_usage_series: $t}')
  log "closed: application login $LOGIN_CLOSED, query in the PDB $SQL_CLOSED, series of the PDB $SILENT_CLOSED"

  ora_sql "$PRIMARY_SID" <<<"ALTER PLUGGABLE DATABASE $PDB OPEN READ WRITE RESTRICTED;" >/dev/null || { FAILS+=("ALTER PLUGGABLE DATABASE $PDB OPEN READ WRITE RESTRICTED failed"); return 1; }
  STATE_RESTRICTED=$(pdb_state) || STATE_RESTRICTED=unreadable
  [ "$STATE_RESTRICTED" = 'READ WRITE|YES' ] || { FAILS+=("$PDB is '$STATE_RESTRICTED' after OPEN RESTRICTED"); return 1; }
  LOGIN_RESTRICTED=$(app_login)
  [ "$LOGIN_RESTRICTED" != ok ] || { FAILS+=("the application login works while $PDB is restricted"); rc=1; }
  wait_until "$SERIES_WAIT" "series of $PDB reads 0 with restricted YES" series_is 'oracledb.pluggable_database.restricted="YES"' 0 \
    || { FAILS+=("no series 0 with restricted YES for $PDB within ${SERIES_WAIT}s"); return 1; }
  # past the 30 s window of the closed series and two evaluations: the alert rests on the restricted series alone
  sleep 60
  ALERT_RESTRICTED=no
  if alert_firing "$ALERT" 1; then ALERT_RESTRICTED=yes; else FAILS+=("$ALERT is not firing exactly once while $PDB is restricted"); rc=1; fi
  [ "$(vm_query "(count(ALERTS{alertname=\"OraclePrimaryNotOpenReadWrite\",alertstate=~\"pending|firing\"}) or vector(0))")" = 0 ] 2>/dev/null \
    || { FAILS+=("OraclePrimaryNotOpenReadWrite is active while only $PDB is restricted"); rc=1; }
  log "restricted: application login $LOGIN_RESTRICTED, alert firing $ALERT_RESTRICTED"
  return "$rc"
}

# every failure of the revert names the command to run by hand, and says when the roles changed
revert_failed() {
  local role note=""
  role=$(ora_sql "$PRIMARY_SID" <<<'SELECT database_role FROM v$database;' | trim) || role=""
  case "$role" in
    PRIMARY) ;;
    "") note=" The role of $PRIMARY_SID cannot be read: find the current primary first." ;;
    *) note=" $PRIMARY_SID is no longer the primary (database_role '$role'): the revert and the net timer do not follow a role change." ;;
  esac
  FAILS+=("$1.$note $MANUAL")
}

# open the PDB (three attempts) and read it back into STATE_AFTER; the read decides
# opened: open and read together, so a CLOSE that lands between the two is answered by the next attempt
opened() {
  open_pdb || log "open_pdb failed"
  STATE_AFTER=$(pdb_state) || STATE_AFTER=unreadable
  [ "$STATE_AFTER" = 'READ WRITE|NO' ]
}
reopen() { retry opened; }

revert() {
  local rc=0
  [ -n "$NET_TRIED" ] || return 0
  if [ -z "$TRIED" ]; then
    retry net_stop || { revert_failed "stopping the net timer $NET failed three times"; return 1; }
    return 0
  fi
  OPEN_AT=$(date +%s)
  reopen || { revert_failed "$PDB is '$STATE_AFTER', not READ WRITE|NO, after the attempts to open it (the net timer $NET is left armed)"; return 1; }
  log "$PDB open again: $STATE_AFTER"
  SAVED_AFTER=$(saved_state) || SAVED_AFTER=unreadable
  [ "$SAVED_AFTER" = "$SAVED_BEFORE" ] || { revert_failed "the saved state of $PDB is '$SAVED_AFTER' after the revert, it was '$SAVED_BEFORE'"; rc=1; }
  USERS_AFTER=$(app_users) || USERS_AFTER=unreadable
  [ "$USERS_AFTER" = "$USERS_BEFORE" ] || { revert_failed "application accounts of $PDB after the revert: '$USERS_AFTER', before: '$USERS_BEFORE'"; rc=1; }
  # services register a moment after the open
  wait_until 120 "application login to $PDB" app_login_ok || { revert_failed "the application login to $PDB does not work after the revert"; rc=1; }
  LOGIN_AFTER=$(app_login)
  SERVICES_AFTER=$(services) || SERVICES_AFTER=unreadable
  [ "$SERVICES_AFTER" = "$SERVICES_BEFORE" ] || { revert_failed "services of $PDB after the revert: '$SERVICES_AFTER', before: '$SERVICES_BEFORE'"; rc=1; }
  wait_until "$SERIES_WAIT" "series of $PDB reads 1" series_is 'oracledb.pluggable_database.open_mode="READ WRITE",oracledb.pluggable_database.restricted="NO"' 1 \
    || { revert_failed "the series of $PDB did not return to 1 within ${SERIES_WAIT}s"; rc=1; }
  wait_until 300 "pair healthy" healthy_pair || { revert_failed "pair not healthy after the revert"; rc=1; }
  # the last read, after every other check: a statement still in flight can have closed the PDB again
  STATE_AFTER=$(pdb_state) || STATE_AFTER=unreadable
  if [ "$STATE_AFTER" != 'READ WRITE|NO' ]; then
    revert_failed "$PDB was '$STATE_AFTER' after the checks of the revert, though it had been opened"
    rc=1
    reopen || { revert_failed "$PDB is '$STATE_AFTER', not READ WRITE|NO, after the attempts to open it again (the net timer $NET is left armed)"; return 1; }
  fi
  if [ -z "$CLOSE_DONE" ]; then
    revert_failed "the CLOSE IMMEDIATE of $PDB did not return 0: it may still be running and close the PDB after this revert. The net timer $NET is left armed; it runs once, $NET_AFTER s after it was armed, so read V\$PDBS after that"
    return 1
  fi
  retry net_stop || { revert_failed "stopping the net timer $NET failed three times"; rc=1; }
  return "$rc"
}

extra_checks() {
  local a=$CLOSE_AT b=$OPEN_AT hb err
  [ -n "$a" ] && [ -n "$b" ] || return 0
  hb=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 15) || hb=null
  err=$(collector_errors "$a" "$b") || err=null
  EXTRA_JSON=$(jq -n -c --argjson a "$a" --argjson b "$b" --argjson hb "${hb:-null}" --argjson err "${err:-null}" --argjson silent "${SILENT_CLOSED:-null}" \
    --arg s0 "$STATE_BEFORE" --arg s1 "$STATE_CLOSED" --arg s2 "$STATE_RESTRICTED" --arg s3 "$STATE_AFTER" \
    --arg v0 "$SAVED_BEFORE" --arg v1 "$SAVED_CLOSED" --arg v2 "$SAVED_AFTER" \
    --arg l0 "$LOGIN_BEFORE" --arg l1 "$LOGIN_CLOSED" --arg l2 "$LOGIN_RESTRICTED" --arg l3 "$LOGIN_AFTER" --arg q "$SQL_CLOSED" \
    --arg u0 "$USERS_BEFORE" --arg u1 "$USERS_AFTER" --arg w0 "$SERVICES_BEFORE" --arg w1 "$SERVICES_AFTER" --arg ar "$ALERT_RESTRICTED" \
    '{close_epoch: $a, open_epoch: $b, not_open_s: ($b - $a),
      pdb_state: {before: $s0, closed: $s1, restricted: $s2, after: $s3},
      saved_state: {before: $v0, closed: $v1, after: $v2},
      codes: {application_login: {before: $l0, closed: $l1, restricted: $l2, after: $l3}, sysdba_query_in_closed_pdb: $q},
      application_accounts: {before: $u0, after: $u1}, services: {before: $w0, after: $w1},
      series_while_closed: $silent, alert_firing_while_restricted: $ar,
      heartbeat_primary: $hb, collector_log: $err}')
  log "extra: $EXTRA_JSON"
}
run_scenario pdb-closed
