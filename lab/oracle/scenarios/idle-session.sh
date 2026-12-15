#!/usr/bin/env bash
# Scenario idle-session (ADR 0010 tier 3, group 8): in PDB19 of the CDB19 primary on ora-au-lab one real login of a lab user (LAB_IDLE8_OWNER, a password generated at run time that exists only in this shell and on the stdin of sqlplus, never in a file, a log or an argument) runs one statement and then sits idle: V$SESSION shows TYPE USER, STATUS INACTIVE, USERNAME LAB_IDLE8_OWNER, and LAST_CALL_ET counts up (19c Database Reference). A SYS session (bequeath, ALTER SESSION SET CONTAINER) would not do: SYS is Oracle-maintained and the query leaves it out on purpose (queries-slow.yaml), as it does the Data Guard sessions. The session is held through a named pipe: this shell holds the write end open, ssh and sqlplus read the other end, and closing the write end (or the death of this shell) makes sqlplus exit and the session end, so the session never outlives the run by more than the cap.
# Expectation, derived from packs/oracledb-dg/rules.yml and queries-slow.yaml: the slow receiver (sql_query/primary_slow, every 5 minutes, primary only) reports oracledb.session.idle.count 1 and oracledb.session.idle.oldest_age growing for container PDB19 of CDB19, and 0 and 0 for CDB$ROOT; nothing from the standby (the query is not read there: its transport and recovery sessions are idle for a day by design, obenhub-runs/t3g8/p2-standby.log). OracleSessionIdleLong (info) is true once the oldest idle time is over the lab limit of 60 s (inventory.yml; the production default is 86400 s) and fires after its 10 minute hold. The suite cannot hold a session for a day, so the lab limit is the stand-in: suite mode takes the series as its detection (inject() waits up to DETECT_WAIT seconds for a sample with count 1 and an age above the limit; a sample taken less than 60 s after the session went idle reads less and the next one is 5 minutes later, so the wait is up to about 10 minutes), asserts in after_detect that the series agrees with V$SESSION (the session's own LAST_CALL_ET is at least the sampled age and at most 330 s above it), that the rule is PENDING for PDB19 exactly once and not firing, that CDB$ROOT reads 0 and 0, that the standby has no series, and then reverts before the hold ends. The hold itself is pinned by the unit tests (packs/oracledb-dg/tests/idle-session.yml). IDLE8_FIRE=1 waits for the delivered alert instead (up to 10 minutes to the sample, then the 10 minute hold, DETECT_DEADLINE 1800 s) and for its resolution after the revert. In suite mode EXPECT is empty and ALLOW is empty: any alert is reported as unexpected. In the extra JSON detect_kind is series, or alert with IDLE8_FIRE=1.
# Pre-flight refusals (all before any change): the pair is not healthy and SYNCHRONIZED; PDB19 is not READ WRITE; the user exists in PDB19; a session of it exists; the net timer or service unit is loaded; an idle application session exists on the primary now (read from V$SESSION with the query's own predicate: not ours, and the series would be 2 not 1) or the series of either container has a sample above 0 in the last 10 minutes; the lab limit in vmalert is not 60; OracleSessionIdleLong is pending or firing; the receiver has no series for both containers.
# Revert: from the shared exit trap (also on Ctrl-C and when the inject failed half way), idempotent, three attempts per step, a failing step is a FAILS entry and the next step still runs: close the write end of the pipe and wait for the ssh client (at most 30 s), kill any session of the lab user (ALTER SYSTEM KILL SESSION IMMEDIATE) and DROP USER CASCADE (only if it exists), wait until no user and no session remain, stop the net timer (only when the drops succeeded), pair healthy, then wait until the pending state of the rule has ended, which needs the next 5 minute sample to read 0 (up to about 6 minutes). Net on the VM side: a transient timer obenhub-idle8-net on ora-au-lab runs NET_AFTER seconds after the start (as the oracle user, OS authentication) the same kill and drop in one pass and exits non-zero when it fails. If neither the revert nor the net can reach the database, DROP USER LAB_IDLE8_OWNER CASCADE has to be run by hand in PDB19; this path was not exercised.
# shellcheck disable=SC1091,SC2016,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# series_peak SELECTOR START END: highest value of the series in the window, or "none" (the same line as lib-long.sh, which this scenario does not source)
series_peak() { series_max "$1" "$2" "$3" | jq -r 'if . == null then "none" else .max end'; }

PDB=PDB19
OWNER=LAB_IDLE8_OWNER
NET=obenhub-idle8-net
ALERT=OracleSessionIdleLong
LIM=60
HOLD_CAP=2400
HOLD_AFTER_DETECT=0
# IDLE8_FIRE (0 or 1, validated in the pre-flight); 1: also wait for the delivered alert (limit 60 s, sample up to 10 minutes, hold 10 minutes) and its resolution
if [ "${IDLE8_FIRE:-0}" = 1 ]; then
  EXPECT=("OracleSessionIdleLong:$PRIMARY_SID")
  DETECT_DEADLINE=1800
  DETECT_TIMEOUT=1800
else
  EXPECT=()
fi
ALLOW=()
# the receiver reads every 5 minutes: the first sample is up to 5 minutes after the login and may read less than the limit, the next is 5 minutes later
DETECT_WAIT=780
PENDING_WAIT=300
NET_AFTER=3000
# the pending state ends with the first sample that reads 0 after the revert (up to 5 minutes) plus the evaluation
RESOLVE_TIMEOUT=900

START_AT="" STOP_AT="" NET_TRIED="" USER_TRIED="" LAB_PW="" HOLD_PID="" FIFO_DIR="" HOLD_LOG="" CON=""
SESS1="" SESS2="" AGE1="" AGE2="" DETECT_AT="" GONE_AFTER="" ZERO_AFTER="" LAG_BEFORE="" LAG_DURING="" LAG_AFTER=""
COUNT_PEAK=none AGE_PEAK=none ROOT_COUNT_PEAK=none ROOT_AGE_PEAK=none STANDBY_SERIES=none PENDING_N=none

# the net, run as oracle by the timer unit (env: ORACLE_*, PDB, OWNER): kill the sessions of the lab user and drop it if it still exists; the exit code starts at 2 and is cleared only when the block ran to the end, so a failure or a compile error leaves it non-zero; 4 means the switch to the PDB failed. The script ran live as oracle on ora-au-lab with a nonexistent owner (exit 0) and a nonexistent PDB (exit 4), obenhub-runs/t3g8/net-dryrun.log; the timer itself never fired in a trial.
read -r -d '' NET_SCRIPT <<'NET_EOF'
export PATH="$ORACLE_HOME/bin:$PATH"
sqlplus -s -L '/ as sysdba' <<SQL
variable rc number
exec :rc := 2
whenever sqlerror exit 4
alter session set container=$PDB;
whenever sqlerror continue
BEGIN
  FOR x IN (SELECT sid, serial# FROM v\$session WHERE username = '$OWNER') LOOP
    BEGIN EXECUTE IMMEDIATE 'ALTER SYSTEM KILL SESSION ''' || x.sid || ',' || x.serial# || ''' IMMEDIATE'; EXCEPTION WHEN OTHERS THEN NULL; END;
  END LOOP;
  FOR u IN (SELECT 1 FROM dba_users WHERE username = '$OWNER') LOOP EXECUTE IMMEDIATE 'DROP USER $OWNER CASCADE'; END LOOP;
  :rc := 0;
EXCEPTION WHEN OTHERS THEN NULL;
END;
/
exit :rc
SQL
NET_EOF
oracle_home() { rn "$PRIMARY_HOST" awk -F: -v s="$PRIMARY_SID" '$1==s {print $2}' /etc/oratab; }

owner_count() { in_pdb <<<"SELECT COUNT(*) FROM dba_users WHERE username = '$OWNER';" | tr -d '[:space:]'; }
# sessions of the lab user, read from the root (every container)
session_count() { ora_sql "$PRIMARY_SID" <<<"SELECT COUNT(*) FROM v\$session WHERE username = '$OWNER';" | tr -d '[:space:]'; }
# "<con_id>|<type>|<status>|<username>|<last_call_et>" of the lab session, or "none"
session_row() {
  local r
  r=$(ora_sql "$PRIMARY_SID" <<<"SELECT con_id || '|' || type || '|' || status || '|' || username || '|' || last_call_et FROM v\$session WHERE username = '$OWNER' AND ROWNUM = 1;" | tr -d '\r' | sed 's/^ *//; s/ *$//' | { grep . || true; })
  echo "${r:-none}"
}
# idle application sessions of the primary now, with the predicate of the query in queries-slow.yaml (the program and module exclusions are left out: a count above 0 only makes the run refuse)
idle_now() {
  ora_sql "$PRIMARY_SID" <<<"SELECT COUNT(*) FROM v\$session s JOIN cdb_users u ON u.con_id = s.con_id AND u.username = s.username AND u.oracle_maintained = 'N' WHERE s.type = 'USER' AND s.status IN ('INACTIVE', 'SNIPED') AND s.username NOT LIKE 'C##OBENHUB\_%' ESCAPE '\' AND s.username NOT LIKE 'OBENHUB\_%' ESCAPE '\';" | tr -d '[:space:]'
}
# the newest sample (within 10 minutes) of a series of the group for a container, or empty
idle_series() { vm_query "max(last_over_time(oracledb.session.idle.$1{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$2\"}[10m]))"; }

# net state, "<timer> <service>" load states; a transient unit that fired and failed stays loaded until reset-failed
net_state() { rn "$PRIMARY_HOST" systemctl show -p LoadState --value "$NET.timer" "$NET.service" | tr -s '\n' ' ' | sed 's/ *$//'; }
net_stop() {
  rn "$PRIMARY_HOST" systemctl stop "$NET.timer" "$NET.service" >/dev/null 2>&1
  rn "$PRIMARY_HOST" systemctl reset-failed "$NET.timer" "$NET.service" >/dev/null 2>&1
  [ "$(net_state)" = "not-found not-found" ]
}
gone() { [ "$(owner_count)" = 0 ] && [ "$(session_count)" = 0 ]; }

# end_holder: close the write end of the pipe (sqlplus reads EOF, exits, the session ends), wait up to 30 s for the ssh client, remove the pipe directory
end_holder() {
  local i
  exec 7>&-
  if [ -n "$HOLD_PID" ]; then
    for i in $(seq 1 30); do kill -0 "$HOLD_PID" 2>/dev/null || break; sleep 1; done
    if kill -0 "$HOLD_PID" 2>/dev/null; then kill "$HOLD_PID" 2>/dev/null; sleep 1; fi
    wait "$HOLD_PID" 2>/dev/null
    HOLD_PID=""
  fi
  if [ -n "$FIFO_DIR" ]; then rm -rf "${FIFO_DIR:?}"; FIFO_DIR=""; fi
  return 0
}
# drop_owner: kill the sessions of the lab user, then drop it; one block, bounded
drop_owner() {
  local out
  out=$(in_pdb <<SQL
DECLARE
  n NUMBER;
BEGIN
  SELECT COUNT(*) INTO n FROM dba_users WHERE username = '$OWNER';
  IF n = 0 THEN RETURN; END IF;
  FOR k IN 1 .. 15 LOOP
    FOR x IN (SELECT sid, serial# FROM v\$session WHERE username = '$OWNER') LOOP
      BEGIN EXECUTE IMMEDIATE 'ALTER SYSTEM KILL SESSION ''' || x.sid || ',' || x.serial# || ''' IMMEDIATE'; EXCEPTION WHEN OTHERS THEN NULL; END;
    END LOOP;
    SELECT COUNT(*) INTO n FROM v\$session WHERE username = '$OWNER';
    EXIT WHEN n = 0;
    DBMS_SESSION.SLEEP(1);
  END LOOP;
  EXECUTE IMMEDIATE 'DROP USER $OWNER CASCADE';
END;
/
SQL
  ) || { log "drop_owner: $(grep -m1 -E 'ORA-|SP2-' <<<"$out")"; return 1; }
  ! grep -q -E 'ORA-|SP2-' <<<"$out" || { log "drop_owner: $(grep -m1 -E 'ORA-|SP2-' <<<"$out")"; return 1; }
}

eval "$(declare -f lab_precondition | sed '1s/^lab_precondition/base_pre/')"
lab_precondition() {
  local s n c
  base_pre || return 1
  case "${IDLE8_FIRE:-0}" in 0 | 1) ;; *) PRE_ERR="IDLE8_FIRE must be 0 or 1, not '${IDLE8_FIRE}'"; return 1 ;; esac
  s=$(ora_sql "$PRIMARY_SID" <<<"SELECT open_mode FROM v\$containers WHERE name = '$PDB';" | tr -d '\r') || { PRE_ERR="cannot read $PDB of $PRIMARY_SID"; return 1; }
  [ "$s" = 'READ WRITE' ] || { PRE_ERR="$PDB on $PRIMARY_SID is '$s', not READ WRITE"; return 1; }
  CON=$(ora_sql "$PRIMARY_SID" <<<"SELECT con_id FROM v\$containers WHERE name = '$PDB';" | tr -d '[:space:]')
  [[ $CON =~ ^[0-9]+$ ]] || { PRE_ERR="cannot read the CON_ID of $PDB"; return 1; }
  s=$(owner_count) || { PRE_ERR="cannot read DBA_USERS of $PDB"; return 1; }
  [[ $s =~ ^[0-9]+$ ]] || { PRE_ERR="the count of $OWNER in DBA_USERS of $PDB is not a number: '$s'"; return 1; }
  [ "$s" = 0 ] || { PRE_ERR="the user $OWNER already exists in $PDB: not ours, not touched"; return 1; }
  s=$(session_count) || { PRE_ERR="cannot read V\$SESSION of $PRIMARY_SID"; return 1; }
  [[ $s =~ ^[0-9]+$ ]] || { PRE_ERR="the session count of $OWNER in V\$SESSION of $PRIMARY_SID is not a number: '$s'"; return 1; }
  [ "$s" = 0 ] || { PRE_ERR="$s session(s) of $OWNER exist: not ours, not touched"; return 1; }
  s=$(net_state)
  [ "$s" = "not-found not-found" ] || { PRE_ERR="the unit $NET.timer or $NET.service already exists on $PRIMARY_HOST (load states '$s'; stop it and reset-failed first)"; return 1; }
  n=$(idle_now) || { PRE_ERR="cannot read V\$SESSION and CDB_USERS of $PRIMARY_SID"; return 1; }
  [[ $n =~ ^[0-9]+$ ]] || { PRE_ERR="idle session count of $PRIMARY_SID is not a number: '$n'"; return 1; }
  [ "$n" = 0 ] || { PRE_ERR="$n idle application session(s) exist on $PRIMARY_SID now: not ours, not touched (the run reads count 1)"; return 1; }
  sync_ok || { PRE_ERR="the pair is not SYNCHRONIZED (protection level and fast-start failover status)"; return 1; }
  [ "$(vm_query "count(last_over_time(oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}[2m]))")" -ge 1 ] 2>/dev/null \
    || { PRE_ERR="the receiver reports no heartbeat for $PRIMARY_SID"; return 1; }
  for c in "$PDB" 'CDB$ROOT'; do
    for s in count oldest_age; do
      n=$(idle_series "$s" "$c")
      [ "$n" = 0 ] 2>/dev/null || { PRE_ERR="oracledb.session.idle.$s of $c of $PRIMARY_SID is '$n' in the last 10 minutes, expected 0 (no series: the slow receiver does not carry the query, mise run lab:oracle:collector; above 0: a previous run or a session of someone else)"; return 1; }
    done
  done
  [ "$(vm_query 'obenhub.oracledb.session_idle.limit')" = "$LIM" ] 2>/dev/null \
    || { PRE_ERR="obenhub.oracledb.session_idle.limit is not $LIM in the lab's vmalert (inventory.yml not loaded: docker compose up --force-recreate vmalert)"; return 1; }
  [ "$(vm_query "(count(ALERTS{alertname=\"$ALERT\",alertstate=~\"pending|firing\"}) or vector(0))")" = 0 ] 2>/dev/null \
    || { PRE_ERR="the alert $ALERT is already pending or firing"; return 1; }
  LAG_BEFORE=$(lag_pair)
  log "$PDB (con_id $CON) open READ WRITE, no $OWNER, no idle application session, series 0 for both containers, limit $LIM s; lag before (transport apply) $LAG_BEFORE"
}

inject() {
  local oh t0 now a b
  oh=$(oracle_home) && [ -n "$oh" ] || { FAILS+=("cannot resolve ORACLE_HOME of $PRIMARY_SID from /etc/oratab on $PRIMARY_HOST: nothing created"); return 1; }
  NET_TRIED=1
  START_AT=$(date +%s)
  # the net first: it covers a half-made state
  rn "$PRIMARY_HOST" systemd-run --unit="$NET" --collect --quiet --on-active="$NET_AFTER" --uid=oracle \
    --setenv=ORACLE_SID="$PRIMARY_SID" --setenv=ORACLE_HOME="$oh" --setenv=PATH="/usr/bin:/bin" --setenv=PDB="$PDB" --setenv=OWNER="$OWNER" \
    bash -c "$NET_SCRIPT" || { FAILS+=("systemd-run of the net timer $NET failed"); return 1; }
  USER_TRIED=1
  LAB_PW="Aa1$(openssl rand -hex 12)"
  in_pdb >/dev/null <<SQL || { FAILS+=("creating $OWNER failed"); return 1; }
CREATE USER $OWNER IDENTIFIED BY "$LAB_PW" PROFILE DEFAULT;
GRANT CREATE SESSION TO $OWNER;
SQL
  # the pipe: this shell holds the write end (fd 7); ssh and sqlplus read the other end in the background, capped by timeout
  FIFO_DIR=$(mktemp -d) || { FAILS+=("mktemp -d failed"); return 1; }
  mkfifo "$FIFO_DIR/in" || { FAILS+=("mkfifo failed"); return 1; }
  HOLD_LOG="$FIFO_DIR/out"
  ( timeout --foreground "$HOLD_CAP" ssh "${SSH_OPTS[@]}" "$PRIMARY_HOST" "sudo -u oracle env ORACLE_HOME=$oh $oh/bin/sqlplus -s -L /nolog" <"$FIFO_DIR/in" >"$HOLD_LOG" 2>&1 ) &
  HOLD_PID=$!
  exec 7>"$FIFO_DIR/in"
  # a reader that has already exited (ssh refused, sqlplus not found) must be a handled failure, not a SIGPIPE that ends this shell
  # without a word: the reader is looked at first, and the signal is trapped for the write only (a trap is reset in children; the
  # revert, run from the EXIT trap, must not inherit it). The password is only ever in this printf (a shell builtin: no argument
  # list) and in the pipe
  kill -0 "$HOLD_PID" 2>/dev/null || { FAILS+=("the ssh client of the holder is gone before the login was sent ($(grep -m1 -E 'ORA-|SP2-|TNS-|ssh:|sudo:' "$HOLD_LOG" 2>/dev/null))"); return 1; }
  trap 'FAILS+=("the holder pipe broke while the login was written (SIGPIPE)"); exit 141' PIPE
  printf 'whenever sqlerror exit failure\nset feedback off pagesize 0\nconnect "%s"/"%s"@%s\nselect %s from dual;\n' "$OWNER" "$LAB_PW" "$PRIMARY_HOST.$DOMAIN:$LISTENER_PORT/pdb19" "'idle8-connected'" >&7 \
    || { trap - PIPE; FAILS+=("writing the login to the holder pipe failed"); return 1; }
  trap - PIPE
  t0=$(date +%s)
  while [ "$(session_count)" != 1 ]; do
    now=$(date +%s)
    if [ $((now - t0)) -ge 60 ]; then FAILS+=("no session of $OWNER within 60 s of the login ($(grep -m1 -E 'ORA-|SP2-|TNS-' "$HOLD_LOG" 2>/dev/null))"); return 1; fi
    sleep 2
  done
  SESS1=$(session_row)
  log "the login of $OWNER is idle: $SESS1"
  # detection = a sample with count 1 and an age above the lab limit (the receiver reads every 5 minutes)
  t0=$(date +%s)
  while :; do
    a=$(idle_series count "$PDB")
    b=$(idle_series oldest_age "$PDB")
    [ "$a" = 1 ] && [ -n "$b" ] && [ "$b" -gt "$LIM" ] 2>/dev/null && break
    now=$(date +%s)
    if [ $((now - t0)) -ge "$DETECT_WAIT" ]; then
      FAILS+=("no sample with count 1 and an age above ${LIM}s within ${DETECT_WAIT}s (read '$a' '$b')")
      return 1
    fi
    sleep 10
  done
  AGE1=$b
  T_DETECT=$(now_ts)
  S_DETECT=$(secs "$T_INJECT" "$T_DETECT")
  DETECT_AT=$T_DETECT
  SESS2=$(session_row)
  log "the series is read back (count $a, age ${b}s) ${S_DETECT}s after the injection; V\$SESSION now: $SESS2"
  return 0
}

after_detect() {
  local rc=0 base=${START_AT:-0} v now i et
  now=$(date +%s)
  # the series agrees with the session: its own LAST_CALL_ET is at least the sampled age and at most one sample interval and a margin above it
  case "$SESS2" in "$CON|USER|INACTIVE|$OWNER|"*) ;; *) FAILS+=("V\$SESSION shows '$SESS2', expected $CON|USER|INACTIVE|$OWNER|<seconds>"); rc=1 ;; esac
  et=${SESS2##*|}
  { [[ $et =~ ^[0-9]+$ ]] && [ "$et" -ge "$AGE1" ] && [ "$et" -le $((AGE1 + 330)) ]; } \
    || { FAILS+=("the sampled age ${AGE1}s and the session's LAST_CALL_ET '${et}' s do not agree (expected the session's value between the sample and the sample plus 330 s)"); rc=1; }
  AGE2=$et
  COUNT_PEAK=$(series_peak "oracledb.session.idle.count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}" "$base" "$now") || COUNT_PEAK=none
  AGE_PEAK=$(series_peak "oracledb.session.idle.oldest_age{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}" "$base" "$now") || AGE_PEAK=none
  [ "$COUNT_PEAK" = 1 ] || { FAILS+=("oracledb.session.idle.count of $PDB peaked at '$COUNT_PEAK', not 1"); rc=1; }
  # the root has a series and it reads 0
  ROOT_COUNT_PEAK=$(series_peak "oracledb.session.idle.count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"CDB\$ROOT\"}" "$base" "$now") || ROOT_COUNT_PEAK=none
  ROOT_AGE_PEAK=$(series_peak "oracledb.session.idle.oldest_age{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"CDB\$ROOT\"}" "$base" "$now") || ROOT_AGE_PEAK=none
  { [ "$ROOT_COUNT_PEAK" = 0 ] && [ "$ROOT_AGE_PEAK" = 0 ]; } || { FAILS+=("CDB\$ROOT of $PRIMARY_SID reads count '$ROOT_COUNT_PEAK' and age '$ROOT_AGE_PEAK' since the start, expected 0 and 0 (a series that is absent or above 0 is not ours)"); rc=1; }
  # the standby is not read: no series of the group from it
  v=$(vm_query "count(last_over_time({__name__=~\"oracledb.session.idle.(count|oldest_age)\",service.instance.id=\"$STANDBY_SID\"}[$((now - base + 60))s])) or vector(0)")
  STANDBY_SERIES=${v:-none}
  [ "$STANDBY_SERIES" = 0 ] || { FAILS+=("the standby $STANDBY_SID has series oracledb.session.idle.* ($STANDBY_SERIES): the query is read on the primary only"); rc=1; }
  # the rule: PENDING for the container once the age is over the lab limit, exactly once, never firing before the hold (suite mode)
  for i in $(seq 1 $((PENDING_WAIT / 10))); do
    v=$(vm_query "count(last_over_time(ALERTS{alertname=\"$ALERT\",alertstate=~\"pending|firing\",oracledb.container.name=\"$PDB\"}[1m]))")
    [ "$v" = 1 ] && break
    sleep 10
  done
  PENDING_N=${v:-none}
  [ "$PENDING_N" = 1 ] || { FAILS+=("$ALERT is not pending or firing exactly once for container $PDB ($PENDING_N)"); rc=1; }
  if [ "${IDLE8_FIRE:-0}" != 1 ]; then
    v=$(vm_query "count(ALERTS{alertname=\"$ALERT\",alertstate=\"firing\"}) or vector(0)")
    [ "$v" = 0 ] || { FAILS+=("$ALERT is firing minutes into a 10 minute hold ($v)"); rc=1; }
  fi
  LAG_DURING=$(lag_pair)
  return "$rc"
}

pending_gone() { [ "$(vm_query "(count(ALERTS{alertname=\"$ALERT\",alertstate=~\"pending|firing\",oracledb.container.name=\"$PDB\"}) or vector(0))")" = 0 ]; }
# the first sample after the revert that reads 0 for the container
series_zero() { [ "$(vm_query "min(last_over_time(oracledb.session.idle.count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}[1m]))")" = 0 ]; }
revert() {
  local rc=0 dropped=""
  [ -n "$NET_TRIED" ] || return 0
  STOP_AT=$(date +%s)
  end_holder
  if [ -n "$USER_TRIED" ]; then
    retry drop_owner || { FAILS+=("dropping $OWNER in $PDB failed three times"); rc=1; }
  fi
  wait_until 60 "lab user and its sessions gone" gone || { FAILS+=("$OWNER or a session of it remains 60 s after the drop"); rc=1; }
  [ "$rc" != 0 ] || dropped=1
  if [ "$rc" = 0 ]; then
    retry net_stop || { FAILS+=("stopping the net timer $NET failed three times (it drops the user itself $NET_AFTER s after the start)"); rc=1; }
  else
    FAILS+=("the net timer $NET is left armed: a drop did not succeed, it retries it $NET_AFTER s after the start")
  fi
  wait_until 300 "pair healthy" healthy_pair || { FAILS+=("pair not healthy after the drop"); rc=1; }
  LAG_AFTER=$(lag_pair)
  # the series reads 0 at the next sample (up to 5 minutes), the pending state ends one evaluation later; not after a failed drop: the series stays, the wait could only time out
  if [ -n "$dropped" ]; then
    if wait_until "$RESOLVE_TIMEOUT" "series of $PDB back to 0" series_zero; then
      ZERO_AFTER=$(($(date +%s) - STOP_AT))
    else
      FAILS+=("oracledb.session.idle.count of $PDB does not read 0 ${RESOLVE_TIMEOUT}s after the drop")
      rc=1
    fi
    if wait_until 180 "pending state of $ALERT for $PDB ended" pending_gone; then
      GONE_AFTER=$(($(date +%s) - STOP_AT))
    else
      FAILS+=("$ALERT is still pending or firing for $PDB after the series read 0")
      rc=1
    fi
  fi
  return "$rc"
}

extra_checks() {
  local a=${START_AT:-} b=${STOP_AT:-} sc sa hb hbs err
  [ -n "$a" ] && [ -n "$b" ] || return 0
  sc=$(series_stats "oracledb.session.idle.count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}" "$a" "$b" 300) || sc=null
  sa=$(series_stats "oracledb.session.idle.oldest_age{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}" "$a" "$b" 300) || sa=null
  hb=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 15) || hb=null
  hbs=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$STANDBY_SID\"}" "$a" "$b" 15) || hbs=null
  err=$(collector_errors "$START_AT" "$b") || err=null
  EXTRA_JSON=$(jq -n -c --argjson s0 "$START_AT" --argjson b "$b" --argjson sc "${sc:-null}" --argjson sa "${sa:-null}" \
    --arg cpeak "$COUNT_PEAK" --arg apeak "$AGE_PEAK" --arg rc "$ROOT_COUNT_PEAK" --arg ra "$ROOT_AGE_PEAK" --arg stby "$STANDBY_SERIES" --arg pend "$PENDING_N" \
    --argjson hb "${hb:-null}" --argjson hbs "${hbs:-null}" --argjson err "${err:-null}" --arg pdb "$PDB" --arg owner "$OWNER" --argjson lim "$LIM" \
    --arg s1 "$SESS1" --arg s2 "$SESS2" --arg age1 "$AGE1" --arg age2 "$AGE2" --arg zero "$ZERO_AFTER" --arg gone "$GONE_AFTER" --arg dat "$DETECT_AT" \
    --argjson fire "${IDLE8_FIRE:-0}" --arg kind "$([ "${IDLE8_FIRE:-0}" = 1 ] && echo alert || echo series)" \
    --arg l0 "$LAG_BEFORE" --arg l1 "$LAG_DURING" --arg l2 "$LAG_AFTER" \
    '{pdb: $pdb, owner: $owner, limit_s: $lim, start_epoch: $s0, stop_epoch: $b, held_s: ($b - $s0), detect_kind: $kind, detected_series_at: $dat, idle8_fire: $fire,
      session: {after_login: $s1, at_detection: $s2},
      idle_s: {sampled_at_detection: $age1, session_last_call_et_at_detection: $age2},
      oracledb_receiver: {count_peak: $cpeak, age_peak: $apeak, root_count_peak: $rc, root_age_peak: $ra, standby_series: $stby,
        rule_pending_series_count: $pend, series_zero_s_after_stop: $zero, pending_ended_s_after_stop: $gone, count_series: $sc, age_series: $sa},
      heartbeat_primary: $hb, heartbeat_standby: $hbs, collector_log: $err,
      lag_transport_apply_s: {before: $l0, during: $l1, after_stop: $l2}}')
  log "extra: $EXTRA_JSON"
}
run_scenario idle-session
