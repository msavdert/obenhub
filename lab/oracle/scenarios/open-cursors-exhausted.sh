#!/usr/bin/env bash
# Scenario open-cursors-exhausted (ADR 0010 tier 2, group 8: memory): in PDB19 of the CDB19 primary on ora-au-lab one bequeath sysdba sqlplus session opens DBMS_SQL cursors until its 'opened cursors current' is FRAC percent of open_cursors (read in the session from V$PARAMETER of the PDB; 300 in the lab) and then holds them: the block that opens them ends, the handles are lost and the cursors stay open (a cursor leak), and the session goes on with one `exec dbms_session.sleep(CALL_S)` call after the other, so every call is short (CALL_S 45 s, under the 60 s OracleLongActiveCall limit of the lab) and the cursors stay open for HOLD_CAP seconds. No object is created: no user, no table, no parameter, nothing in the root, nothing on the standby (nothing to drop; the revert ends the session). The session runs in one transient systemd unit (obenhub-cur) with CPUQuota and RuntimeMaxSec so that the revert is systemctl stop.
# Expectation, derived from packs/oracledb-dg/rules.yml and queries-primary.yaml: OracleOpenCursorsNearLimit (warning) fires for CDB19 when oracledb.session.cursor.open.max of PDB19 divided by oracledb.session.cursor.limit (V$SESSTAT 'opened cursors current' of the busiest user session over open_cursors in force, 15 s receiver) stays above 0.9 for 5 minutes. The load puts the session at FRAC (95) percent, so the ratio is about 0.95 to 0.96 in the lab; ORA-01000 is never provoked (the manual trial of 2026-12-09 raised it at 301 of 300, obenhub-runs/t2g8/m5-session.log, and that is not what the scenario asserts). Asserted from the series: the gauge of PDB19 at the alert is at least 0.9 of the limit and the gauges of the other containers stay under half of theirs.
# ALLOW: none expected. The calls last CALL_S = 45 s (LAST_CALL_ET of an ACTIVE session at most that, read at the alert and recorded), the session holds no transaction, uses no CPU (it sleeps) and about 3 MB of PGA (m3-sample1.log: 2.9 MB at 255 cursors), so OracleLongActiveCall, OracleLongTransaction and the PGA alerts stay quiet. Any alert the load fires is reported as unexpected and decided after the run, not in advance.
# Pre-flight (all read-only, before anything is changed, and none of it is a lab limit the run itself depends on without checking it): the pair healthy and SYNCHRONIZED; PDB19 READ WRITE; the unit absent; no session with the lab module; no open transaction; the receiver reports oracledb.session.cursor.open.max and oracledb.session.cursor.limit for PDB19 (a Collector without the group 8 queries refuses the run) and the limit series equals open_cursors read in PDB19; the gauge of PDB19 over the last 10 minutes and the busiest user session of PDB19 in the database are both under half of open_cursors (waited for up to 11 minutes, polling, because an earlier run's gauge stays up to 10 minutes; refused only after that); the effective obenhub.oracledb.open_cursors_ratio.limit is at most 0.9 (the load gives 0.95); open_cursors of PDB19 between 100 and 5000 (the loop opens that many cursors). The scenario puts no load on the host (an idle session), so unlike the group 5 and 6 scenarios it does not wait for a quiet host.
# Revert: from the shared exit trap (also on Ctrl-C and when the inject failed half way), idempotent, three attempts per step: systemctl stop of the unit; if that fails it is reported (FAILS) and fallback_clear runs instead: the sessions of the scenario (module lab-cursors in PDB19) are killed with ALTER SYSTEM KILL SESSION ... IMMEDIATE in a loop until none remains or FALLBACK_S seconds have passed (a killed sqlplus exits and the unit ends; the shell of the unit does not start a new session); wait until no lab session remains; then the gauge of PDB19 back under half of the limit; then the pair healthy. Every failing step is a FAILS entry and the later steps still run. Limit: RuntimeMaxSec on the unit is a net on the VM side only: if neither the stop nor the kill works (ssh or the database unreachable) the session ends by itself when its last sleep call returns, HOLD_CAP seconds after the start, and the unit at RUNTIME_MAX; this path was not exercised, and the fallback loop after a failing systemctl stop was exercised only with stubs (obenhub-runs/t2g8/stub-revert.log), never live.
# Worst case of the waits (inject up to 120 s, detection DETECT_DEADLINE 900 s, HOLD_AFTER_DETECT 30 s, after_detect up to 180 s): 1230 s after the start of the session, under HOLD_CAP 1500 and RUNTIME_MAX 1600.
# shellcheck disable=SC1091,SC2016,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-long.sh"

EXPECT=("OracleOpenCursorsNearLimit:$PRIMARY_SID")
ALLOW=()
DETECT_DEADLINE=900
HOLD_AFTER_DETECT=30

PDB=PDB19
UNIT=obenhub-cur
# no object is created: OWNER and TAB only satisfy lib-long.sh (long_preflight refuses when OWNER exists in the PDB, start_holder passes both on)
OWNER=LAB_CURSORS_NONE
TAB=NONE
MODULE=lab-cursors
HOLD_CAP=1500
RUNTIME_MAX=1600
LIM_WARN=60
LIM_CRIT=180
FRAC=95
CALL_S=45
CPU_QUOTA=50%
RATIO_LIM_MAX=0.9
QUIET_FRAC=0.5
FALLBACK_S=120
FALLBACK_SLEEP=3

CON="" UNIT_TRIED="" START_AT="" LOAD_AT="" STOP_AT="" LAG_BEFORE="" LAG_DURING="" LAG_AFTER=""
LIM="" RATIO_LIM="" DB_MAX0="" G10="" G0="" G_ALERT="" G_AFTER="" DB_MAX1="" DB_MAX2="" SYS0="" SYS1="" SYS2="" PGA0="" PGA1="" OVER0="" OVER1=""
SESS1="" SESS_PGA1="" OTHERS_ALERT="" PEAK=none

# the session, run as oracle inside the unit (env: ORACLE_*, PDB MODULE CAP, CALL_S FRAC): open FRAC percent of open_cursors with DBMS_SQL (opened and parsed, the handles are lost when the block ends, the cursors are not closed), then CAP / CALL_S calls of dbms_session.sleep(CALL_S) one after the other. Each call is a statement of its own so that no call lasts longer than CALL_S.
read -r -d '' HOLDER <<'HOLDER_EOF'
{
  cat <<SQL
whenever sqlerror exit failure
alter session set container=$PDB;
exec dbms_application_info.set_module('$MODULE', 'holder')
DECLARE
  TYPE t IS TABLE OF PLS_INTEGER INDEX BY PLS_INTEGER;
  c t;
  lim NUMBER;
  cur NUMBER;
  want NUMBER;
BEGIN
  SELECT TO_NUMBER(value) INTO lim FROM v\$parameter WHERE name = 'open_cursors';
  SELECT m.value INTO cur FROM v\$mystat m JOIN v\$statname s ON s.statistic# = m.statistic# WHERE s.name = 'opened cursors current';
  want := TRUNC(lim * $FRAC / 100) - cur;
  FOR i IN 1..want LOOP
    c(i) := dbms_sql.open_cursor;
    dbms_sql.parse(c(i), 'select 1 from dual', dbms_sql.native);
  END LOOP;
END;
/
SQL
  for _ in $(seq 1 $((CAP / CALL_S))); do echo "exec dbms_session.sleep($CALL_S)"; done
  echo exit
} | sqlplus -s -L '/ as sysdba' >/dev/null 2>&1
echo "holder ended rc=$? epoch=$(date +%s)"
HOLDER_EOF

start_load() {
  start_holder "$UNIT" "$HOLDER" --property=RuntimeMaxSec="$RUNTIME_MAX" --property=CPUQuota="$CPU_QUOTA" \
    --setenv=CALL_S="$CALL_S" --setenv=FRAC="$FRAC"
}
# kill_lab_sessions: kill the sessions of the scenario's module in PDB19
kill_lab_sessions() {
  local out
  out=$(in_pdb <<SQL
BEGIN
  FOR s IN (SELECT sid, serial# FROM v\$session WHERE module = '$MODULE') LOOP
    BEGIN
      EXECUTE IMMEDIATE 'ALTER SYSTEM KILL SESSION ''' || s.sid || ',' || s.serial# || ''' IMMEDIATE';
    EXCEPTION WHEN OTHERS THEN NULL;
    END;
  END LOOP;
END;
/
SQL
  ) || { log "kill_lab_sessions: $(grep -m1 -E 'ORA-|SP2-' <<<"$out")"; return 1; }
}
# fallback_clear: used when systemctl stop failed: kill the lab sessions in a loop until none remains or FALLBACK_S seconds have passed. Failures inside the loop are expected and not reported; the caller reports a loop that did not finish.
fallback_clear() {
  local end=$((SECONDS + FALLBACK_S))
  while [ "$SECONDS" -lt "$end" ]; do
    kill_lab_sessions >/dev/null 2>&1
    no_lab_session && return 0
    sleep "$FALLBACK_SLEEP"
  done
  no_lab_session
}
no_lab_session() { [ "$(module_sessions)" = 0 ]; }
# db_max: the most 'opened cursors current' of any user session of PDB19, read from the root as the receiver reads it (V$SESSION CON_ID is the container of the session)
db_max() {
  ora_sql "$PRIMARY_SID" <<<"SELECT NVL(MAX(t.value), 0) FROM v\$sesstat t JOIN v\$statname n ON n.statistic# = t.statistic# AND n.name = 'opened cursors current' JOIN v\$session s ON s.sid = t.sid AND s.type = 'USER' WHERE s.con_id = $CON;" | tr -d '[:space:]'
}
# pdb_open_cursors: open_cursors in force in PDB19 (V$PARAMETER of a PDB session)
pdb_open_cursors() { in_pdb <<<"SELECT value FROM v\$parameter WHERE name = 'open_cursors';" | tr -d '[:space:]'; }
# sysstat NAME / pgastat NAME: instance-wide values for the record
sysstat() { ora_sql "$PRIMARY_SID" <<<"SELECT value FROM v\$sysstat WHERE name = '$1';" | tr -d '[:space:]'; }
pgastat() { ora_sql "$PRIMARY_SID" <<<"SELECT value FROM v\$pgastat WHERE name = '$1';" | tr -d '[:space:]'; }
# session_info: "<status> <last_call_et> <session pga memory>" of the lab session
session_info() {
  ora_sql "$PRIMARY_SID" <<<"SELECT s.status || ' ' || s.last_call_et || ' ' || NVL((SELECT t.value FROM v\$sesstat t JOIN v\$statname n ON n.statistic# = t.statistic# WHERE t.sid = s.sid AND n.name = 'session pga memory'), -1) FROM v\$session s WHERE s.module = '$MODULE' AND ROWNUM = 1;" | tr -d '\r' | sed 's/^ *//; s/ *$//'
}
# gauges of the receiver for PDB19 (open cursors of the busiest session, open_cursors in force), over the last minute
g_max() { vm_query "max(last_over_time(oracledb.session.cursor.open.max{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}[1m]))"; }
g_lim() { vm_query "max(last_over_time(oracledb.session.cursor.limit{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}[1m]))"; }
# g_max10: the highest value over the last 10 minutes (what is left of an earlier run)
g_max10() { vm_query "max(max_over_time(oracledb.session.cursor.open.max{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}[10m]))"; }
# others_max: the highest ratio of the other containers over the last minute (empty when none reports)
others_ratio() { vm_query "max(last_over_time(oracledb.session.cursor.open.max{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name!=\"$PDB\"}[1m]) / on (oracledb.container.name) last_over_time(oracledb.session.cursor.limit{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name!=\"$PDB\"}[1m]))"; }
# num_ge, num_le, num_lt A B: float comparison of plain numbers (false when either is not a number)
num_ge() { awk -v a="$1" -v b="$2" 'BEGIN{exit !(a != "" && b != "" && a + 0 >= b + 0)}' 2>/dev/null; }
num_le() { awk -v a="$1" -v b="$2" 'BEGIN{exit !(a != "" && b != "" && a + 0 <= b + 0)}' 2>/dev/null; }
num_lt() { awk -v a="$1" -v b="$2" 'BEGIN{exit !(a != "" && b != "" && a + 0 < b + 0)}' 2>/dev/null; }
# holder_ready: the lab session holds at least 93 percent of the limit (it was asked for FRAC = 95)
holder_ready() { DB_MAX1=$(db_max); num_ge "$DB_MAX1" "$((LIM * 93 / 100))"; }
# gauge_high: the receiver's gauge of PDB19 is at least 0.9 of the limit
gauge_high() { G_ALERT=$(g_max); num_ge "$G_ALERT" "$(awk -v l="$LIM" 'BEGIN{print l * 0.9}')"; }
# gauge_quiet: the receiver's gauge of PDB19 is under QUIET_FRAC of the limit
gauge_quiet() { G_AFTER=$(g_max); num_lt "$G_AFTER" "$(awk -v l="$LIM" -v f="$QUIET_FRAC" 'BEGIN{print l * f}')"; }

# quiet_before: the gauge over the last 10 minutes (G10) and the busiest user session in the database (DB_MAX0) are both under QUIET_FRAC of the limit
quiet_before() {
  local q
  G10=$(g_max10)
  DB_MAX0=$(db_max)
  q=$(awk -v l="$LIM" -v f="$QUIET_FRAC" 'BEGIN{print l * f}')
  num_lt "$G10" "$q" && num_lt "$DB_MAX0" "$q"
}

eval "$(declare -f lab_precondition | sed '1s/^lab_precondition/base_pre/')"
lab_precondition() {
  local v
  base_pre || return 1
  long_preflight || return 1
  sync_ok || { PRE_ERR="the pair is not SYNCHRONIZED (protection level and fast-start failover status)"; return 1; }
  LIM=$(pdb_open_cursors)
  { [[ $LIM =~ ^[0-9]+$ ]] && [ "$LIM" -ge 100 ] && [ "$LIM" -le 5000 ]; } || { PRE_ERR="open_cursors of $PDB is '$LIM', the scenario needs 100 to 5000"; return 1; }
  v=$(g_lim)
  [ "$v" = "$LIM" ] || { PRE_ERR="oracledb.session.cursor.limit of $PDB is '$v' in the receiver's series, open_cursors in $PDB is $LIM (queries-primary.yaml of group 8 not deployed: mise run lab:oracle:collector)"; return 1; }
  # the gauge keeps a value for up to 10 minutes after a session ends (max_over_time[10m]), so the scenario before this one in the suite can still be in it: wait up to 11 minutes for both readings to fall, then refuse
  wait_until 660 "the gauge of $PDB and its busiest user session under $QUIET_FRAC of open_cursors ($LIM)" quiet_before || {
    if ! num_lt "$G10" "$(awk -v l="$LIM" -v f="$QUIET_FRAC" 'BEGIN{print l * f}')"; then
      PRE_ERR="the gauge oracledb.session.cursor.open.max of $PDB was '$G10' in the last 10 minutes, not under $QUIET_FRAC of $LIM after 11 minutes: a session of an earlier run or another session (not ours, not touched)"
    else
      PRE_ERR="a user session of $PDB holds '$DB_MAX0' open cursors, not under $QUIET_FRAC of $LIM after 11 minutes (not ours, not touched)"
    fi
    return 1
  }
  v=$(vm_query "max(last_over_time(obenhub.oracledb.open_cursors_ratio.limit[5m]))")
  if [ -n "$v" ]; then
    [[ $v =~ ^[0-9]+(\.[0-9]+)?$ ]] || { PRE_ERR="obenhub.oracledb.open_cursors_ratio.limit in the lab's vmalert is '$v', not a plain number"; return 1; }
    num_le "$v" "$RATIO_LIM_MAX" || { PRE_ERR="obenhub.oracledb.open_cursors_ratio.limit is '$v' in the lab's vmalert, above $RATIO_LIM_MAX: the load gives 0.95 and OracleOpenCursorsNearLimit would not fire"; return 1; }
  fi
  RATIO_LIM=${v:-default-0.9}
  G0=$(g_max)
  SYS0=$(sysstat 'opened cursors current')
  PGA0=$(pgastat 'total PGA allocated')
  OVER0=$(pgastat 'over allocation count')
  LAG_BEFORE=$(lag_pair)
  log "$PDB open_cursors $LIM (receiver limit series equal); busiest user session before: $DB_MAX0 (database), gauge $G0; instance 'opened cursors current' $SYS0; PGA allocated $PGA0, over allocation count $OVER0; ratio limit $RATIO_LIM; lag before (transport apply) $LAG_BEFORE"
}

inject() {
  UNIT_TRIED=1
  START_AT=$(date +%s)
  start_load || { FAILS+=("systemd-run of the holder unit failed"); return 1; }
  LOAD_AT=$(date +%s)
  wait_until 120 "the holder session at 93 percent of open_cursors ($LIM) in $PDB" holder_ready || { FAILS+=("the holder session did not reach 93 percent of open_cursors within 120 s of the start (busiest user session: '$DB_MAX1' of $LIM)"); return 1; }
  log "the busiest user session of $PDB holds $DB_MAX1 of $LIM open cursors"
}
after_detect() {
  local rc=0 base=${LOAD_AT:-$START_AT}
  SESS1=$(session_info)
  DB_MAX1=$(db_max)
  SYS1=$(sysstat 'opened cursors current')
  PGA1=$(pgastat 'total PGA allocated')
  OVER1=$(pgastat 'over allocation count')
  wait_until 60 "the receiver's gauge of $PDB at 0.9 of open_cursors" gauge_high || { FAILS+=("the gauge oracledb.session.cursor.open.max of $PDB was '$G_ALERT' at the alert, not at least 0.9 of $LIM"); rc=1; }
  OTHERS_ALERT=$(others_ratio)
  if [ -n "$OTHERS_ALERT" ]; then
    num_lt "$OTHERS_ALERT" "$QUIET_FRAC" || { FAILS+=("another container reports $OTHERS_ALERT of its open_cursors at the alert, not under $QUIET_FRAC"); rc=1; }
  fi
  PEAK=$(series_peak "oracledb.session.cursor.open.max{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}" "$base" "$(date +%s)") || PEAK=none
  log "at the alert: session '${SESS1:-unreadable}' (status last_call_et session_pga_bytes), database maximum $DB_MAX1, gauge ${G_ALERT:-none} of $LIM, other containers' highest ratio '${OTHERS_ALERT:-none}', instance cursors $SYS1, PGA $PGA1 (over allocation $OVER1)"
  LAG_DURING=$(lag_pair)
  return "$rc"
}
revert() {
  local rc=0
  [ -n "$UNIT_TRIED" ] || return 0
  STOP_AT=$(date +%s)
  DB_MAX2=$(db_max)
  SYS2=$(sysstat 'opened cursors current')
  if retry stop_unit; then
    log "holder unit stopped"
  else
    FAILS+=("systemctl stop $UNIT failed three times: killing the sessions of module $MODULE instead (without that the session ends by itself $HOLD_CAP s after its start, the unit stops at $RUNTIME_MAX s)")
    rc=1
    fallback_clear || FAILS+=("the fallback (kill the sessions of module $MODULE) did not clear $PDB within $FALLBACK_S s")
  fi
  wait_until 120 "no lab session" no_lab_session || { FAILS+=("a lab session of $PDB remains 120 s after the stop"); rc=1; }
  wait_until 120 "the gauge of $PDB under $QUIET_FRAC of open_cursors" gauge_quiet || { FAILS+=("the gauge oracledb.session.cursor.open.max of $PDB is '$G_AFTER' 120 s after the stop, not under $QUIET_FRAC of $LIM"); rc=1; }
  wait_until 300 "pair healthy" healthy_pair || { FAILS+=("pair not healthy after the stop"); rc=1; }
  LAG_AFTER=$(lag_pair)
  return "$rc"
}

extra_checks() {
  local a=${LOAD_AT:-} b=${STOP_AT:-} gs hb hbs err
  [ -n "$a" ] && [ -n "$b" ] || return 0
  gs=$(series_stats "oracledb.session.cursor.open.max{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}" "$a" "$b" 15) || gs=null
  hb=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 15) || hb=null
  hbs=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$STANDBY_SID\"}" "$a" "$b" 15) || hbs=null
  err=$(collector_errors "$START_AT" "$b") || err=null
  EXTRA_JSON=$(jq -n -c --argjson s0 "$START_AT" --argjson a "$a" --argjson b "$b" --argjson gs "${gs:-null}" --arg peak "$PEAK" \
    --argjson hb "${hb:-null}" --argjson hbs "${hbs:-null}" --argjson err "${err:-null}" --arg pdb "$PDB" --arg lim "$LIM" --arg frac "$FRAC" --arg rl "$RATIO_LIM" \
    --arg d0 "$DB_MAX0" --arg d1 "$DB_MAX1" --arg d2 "$DB_MAX2" --arg g0 "$G0" --arg g1 "$G_ALERT" --arg g2 "$G_AFTER" --arg o1 "$OTHERS_ALERT" \
    --arg y0 "$SYS0" --arg y1 "$SYS1" --arg y2 "$SYS2" --arg p0 "$PGA0" --arg p1 "$PGA1" --arg ov0 "$OVER0" --arg ov1 "$OVER1" --arg sess "$SESS1" \
    --arg l0 "$LAG_BEFORE" --arg l1 "$LAG_DURING" --arg l2 "$LAG_AFTER" \
    '{pdb: $pdb, open_cursors: $lim, requested_percent: $frac, ratio_limit: $rl, start_epoch: $s0, load_epoch: $a, stop_epoch: $b, load_s: ($b - $a),
      busiest_user_session_cursors_in_database: {before: $d0, at_alert: $d1, at_revert: $d2},
      receiver_gauge_session_cursor_open_max: {before: $g0, at_alert: $g1, after_stop: $g2, peak_over_run: $peak, series: $gs},
      other_containers_highest_ratio_at_alert: $o1,
      instance_opened_cursors_current: {before: $y0, at_alert: $y1, at_revert: $y2},
      lab_session_status_last_call_et_pga_bytes_at_alert: $sess,
      pga_allocated_bytes: {before: $p0, at_alert: $p1}, pga_over_allocation_count: {before: $ov0, at_alert: $ov1},
      heartbeat_primary: $hb, heartbeat_standby: $hbs, collector_log: $err,
      lag_transport_apply_s: {before: $l0, during: $l1, after_stop: $l2}}')
  log "extra: $EXTRA_JSON"
}
run_scenario open-cursors-exhausted
