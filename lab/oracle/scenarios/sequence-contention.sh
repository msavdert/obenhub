#!/usr/bin/env bash
# Scenario sequence-contention (ADR 0010 tier 2, group 6): in PDB19 of the CDB19 primary on ora-au-lab a schema-only user owns a NOCACHE sequence and a sequence with a cache of 5, and WORKERS bequeath sysdba sqlplus sessions call NEXTVAL of the NOCACHE sequence in short PL/SQL loops (each call to the database lasts CALL_S seconds, then the session ends and the next one starts; so no call is long, unlike the group 4 and 5 scenarios, and no transaction stays open: NEXTVAL on a NOCACHE sequence updates SEQ$ in its own recursive transaction). The sessions run in one transient systemd unit (obenhub-seq) with CPUQuota and RuntimeMaxSec so that the revert is systemctl stop. The lab owner LAB_SEQ_OWNER has no authentication (CREATE USER ... NO AUTHENTICATION, never logged in as); it and its two sequences are created in PDB19 and dropped by the revert; nothing else is touched (no parameter, no other container, not the standby).
# Expectation, derived from packs/oracledb-dg/rules.yml and queries-slow.yaml: OracleSequenceContention (warning) fires for CDB19 when the rate of oracledb.wait_event.time for row cache lock and enq: SQ - contention together (V$SYSTEM_EVENT, 15 s receiver) stays above 0.5 s per second for 5 minutes. In the manual trial (obenhub-runs/t2g6/trial1.log) only row cache lock appeared, about 1.9 s per second from three sessions, every waiter on cache id 13 (dc_sequences in V$ROWCACHE); enq: SQ - contention did not occur, so the scenario asserts the cache id of the waiters and not the SQ event. The inventory oracledb.sequence.nocache.count and oracledb.sequence.small_cache.count (the 5 minute receiver, queries-slow.yaml) for PDB19 rise by 1 each against the values read from DBA_SEQUENCES in the pre-flight, and neither of the two gauges changes for the other containers: asserted from the series. The scenario also reads V$SYSTEM_EVENT for both events and the cache ids of the waiting sessions before, at the alert and at the revert, V$SYSSTAT redo size and the log switches over the run, and the LAST_NUMBER of the NOCACHE sequence as a measure of the NEXTVAL calls (unverified: for a NOCACHE sequence LAST_NUMBER may be the next value to issue, one above the calls; no log counts the calls, so the offset of 1 is not checked and does not matter at about 300000 calls).
# ALLOW: none expected: the calls last 10 s (the longest LAST_CALL_ET read in the manual trial was 10 s, under the 60 s lab limit), no transaction stays open, the redo of the load (about 1.3 MB/s, one 200 MB log switch every 2.5 minutes in the trial, against a lab limit of 120 switches an hour) is below the switch alert, and CPUQuota leaves one of four CPUs. Any alert the load fires is reported as unexpected and decided after the run, not in advance.
# Pre-flight (all read-only, before anything is changed): the pair healthy and SYNCHRONIZED, PDB19 READ WRITE, the unit and LAB_SEQ_OWNER absent, no session with the lab module, 2 MB free in the default tablespace, the recovery area of the primary and of the standby at most FRA_MAX_PCT percent used with reclaimable space counted as free (the load writes about 200 MB of redo per 150 s and the standby archives it; OracleRecoveryAreaFull fires at 85 percent), the host load average (1 minute) below 1, waited for up to 5 minutes (another scenario or job would share the CPUs), CPU_COUNT of the instance at least WORKERS + 1, oracledb.wait_event.time flowing, and the inventory gauges of PDB19 equal to what DBA_SEQUENCES holds now (max_over_time over 10 minutes: a gauge of an earlier run that has not gone stale yet, or a Collector without queries-slow.yaml, refuses the run; the lockout is at most 10 minutes after the last sample, which is at most one slow interval after the drop).
# Revert: from the shared exit trap (also on Ctrl-C and when the inject failed half way), idempotent, three attempts per step: systemctl stop of the unit; if that fails it is reported (FAILS) and fallback_clear runs instead: a new pass starts until 120 s have passed (each pass's remote calls are bounded only by REMOTE_TIMEOUT, so the whole can run longer): the sessions of the scenario (module lab-seq in PDB19) are killed with ALTER SYSTEM KILL SESSION ... IMMEDIATE and DROP USER CASCADE is attempted, in a loop, until the user and the sessions are gone (a single kill pass is not enough: a worker killed between the end of its PL/SQL block and its exit gets sqlplus rc 0 and starts a new session; once the user is dropped NEXTVAL fails and each loop ends); wait until no lab session remains; DROP USER CASCADE (only if it exists), attempted whatever happened before, and a failure of it sets rc and does not skip the later steps; then the pair healthy. Every failing step is a FAILS entry. Limit: RuntimeMaxSec on the unit is a net on the VM side only: if neither the stop nor the kill works (ssh or the database unreachable) the sessions end by themselves HOLD_CAP seconds after their start and the unit at RUNTIME_MAX, and the user has to be dropped by hand; this path was not exercised. The fallback loop after a failing systemctl stop was exercised only with stubs (obenhub-runs/t2g6/stub-revert-r2.log), never live.
# It also requires an activity sample (queries-activity.yaml, ADR 0009 decision 13) of PDB19 sessions on row cache lock.
# shellcheck disable=SC1091,SC2016,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-long.sh"

EXPECT=("OracleSequenceContention:$PRIMARY_SID")
ALLOW=()
DETECT_DEADLINE=1200
HOLD_AFTER_DETECT=30

PDB=PDB19
UNIT=obenhub-seq
OWNER=LAB_SEQ_OWNER
TAB=LAB_SEQ_NOCACHE
SMALL=LAB_SEQ_CACHE5
MODULE=lab-seq
HOLD_CAP=1500
RUNTIME_MAX=1800
LIM_WARN=60
LIM_CRIT=180
WORKERS=3
CALL_S=10
CPU_QUOTA=300%
EV_SQ='enq: SQ - contention'
EV_RC='row cache lock'
FRA_MAX_PCT=70
SEQ_LIM_MAX=1.0
MIN_FREE_MB=2
FALLBACK_S=120
FALLBACK_SLEEP=3

CON="" UNIT_TRIED="" START_AT="" LOAD_AT="" STOP_AT="" DEF_TS="" LAG_BEFORE="" LAG_DURING="" LAG_AFTER=""
SE0="" SE1="" SE2="" N0="" S0="" NC_PEAK=none SM_PEAK=none OTHERS_BEFORE="" OTHERS_AFTER="" EVENT_COUNTER_MAX=none
REC_ACTIVITY=null
SS0="" SS2="" CALLS="" CACHE_IDS="" LOAD1="" FRA_LINE="" SEQ_LIM=""

# the sessions, run as oracle inside the unit (env: ORACLE_*, PDB OWNER TAB MODULE CAP, WORKERS CALL_S): WORKERS loops; each iteration is one sqlplus session that makes one PL/SQL call of CALL_S seconds; a failed session (the user dropped, so NEXTVAL fails and whenever sqlerror ends the loop) ends its loop; killing the sessions alone is not enough when systemctl stop fails, because a worker killed between its PL/SQL block and its exit starts a new session (see fallback_clear)
read -r -d '' HOLDER <<'HOLDER_EOF'
worker() {
  local end=$(( $(date +%s) + CAP )) n=0
  while [ "$(date +%s)" -lt "$end" ]; do
    sqlplus -s -L '/ as sysdba' <<SQL >/dev/null 2>&1 || { echo "worker $1 stopped: sqlplus failed after $n calls epoch=$(date +%s)"; break; }
whenever sqlerror exit failure
alter session set container=$PDB;
exec dbms_application_info.set_module('$MODULE', 'worker')
DECLARE x NUMBER; t_end TIMESTAMP := SYSTIMESTAMP + NUMTODSINTERVAL($CALL_S, 'SECOND');
BEGIN
  WHILE SYSTIMESTAMP < t_end LOOP x := $OWNER.$TAB.NEXTVAL; END LOOP;
END;
/
exit
SQL
    n=$((n + 1))
  done
  echo "worker $1 ended after $n calls epoch=$(date +%s)"
}
for i in $(seq 1 $WORKERS); do worker "$i" & echo "worker $i started epoch=$(date +%s)"; done
wait
HOLDER_EOF

start_load() {
  start_holder "$UNIT" "$HOLDER" --property=RuntimeMaxSec="$RUNTIME_MAX" --property=CPUQuota="$CPU_QUOTA" \
    --setenv=WORKERS="$WORKERS" --setenv=CALL_S="$CALL_S"
}
drop_user() {
  local out
  out=$(in_pdb <<SQL
DECLARE
  n NUMBER;
BEGIN
  SELECT COUNT(*) INTO n FROM dba_users WHERE username = '$OWNER';
  IF n > 0 THEN EXECUTE IMMEDIATE 'DROP USER $OWNER CASCADE'; END IF;
END;
/
SQL
  ) || { log "drop_user: $(grep -m1 -E 'ORA-|SP2-' <<<"$out")"; return 1; }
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
# fallback_clear: used when systemctl stop failed. A worker killed between the end of its PL/SQL block and its exit gets sqlplus rc 0 and starts a new session, so one kill pass is not enough: kill the lab sessions and try DROP USER CASCADE in a loop until the user and the sessions are gone (after the drop NEXTVAL fails, whenever sqlerror ends each loop) or FALLBACK_S seconds have passed. Individual failures inside the loop are expected and not reported; the caller reports a loop that did not finish.
fallback_clear() {
  local end=$((SECONDS + FALLBACK_S))
  while [ "$SECONDS" -lt "$end" ]; do
    kill_lab_sessions >/dev/null 2>&1
    drop_user >/dev/null 2>&1
    gone && return 0
    sleep "$FALLBACK_SLEEP"
  done
  gone
}
no_lab_session() { [ "$(module_sessions)" = 0 ]; }
gone() { [ "$(owner_count)" = 0 ] && [ "$(module_sessions)" = 0 ]; }
# seq_counts: "<nocache>|<small cache>" of the non-Oracle-maintained sequences of PDB19, read from DBA_SEQUENCES in PDB19 with the filter of the inventory query
seq_counts() {
  in_pdb <<<"SELECT NVL(SUM(CASE WHEN s.cache_size = 0 THEN 1 ELSE 0 END), 0) || '|' || NVL(SUM(CASE WHEN s.cache_size > 0 AND s.cache_size < 20 THEN 1 ELSE 0 END), 0) FROM dba_sequences s JOIN dba_users u ON u.username = s.sequence_owner AND u.oracle_maintained = 'N';" | tr -d '[:space:]'
}
# sys_event EVENT: "<waits> <micro>" of the event in V$SYSTEM_EVENT, "0 0" when it has no row yet
sys_event() {
  local r
  r=$(ora_sql "$PRIMARY_SID" <<<"SELECT NVL(MAX(total_waits), 0) || ' ' || NVL(MAX(time_waited_micro), 0) FROM v\$system_event WHERE event = '$1';" | tr -d '\r' | sed 's/^ *//; s/ *$//')
  [[ $r =~ ^[0-9]+\ [0-9]+$ ]] && echo "$r"
}
# both_events: "<sq waits> <sq micro>|<rc waits> <rc micro>"
both_events() { local a b; a=$(sys_event "$EV_SQ") && b=$(sys_event "$EV_RC") && echo "$a|$b"; }
micro_sum() { local a=${1%%|*} b=${1##*|}; echo $(( ${a#* } + ${b#* } )); }
# waited_enough: the two events together gained at least 5 s since the pre-flight reading
waited_enough() {
  local now
  now=$(both_events) || return 1
  [ $(( $(micro_sum "$now") - $(micro_sum "$SE0") )) -ge 5000000 ]
}
# sysstat NAME: value of the statistic in V$SYSSTAT
sysstat() { ora_sql "$PRIMARY_SID" <<<"SELECT value FROM v\$sysstat WHERE name = '$1';" | tr -d '[:space:]'; }
# redo_state: "<redo size>|<sequence number of the current log>" (the difference of the second between two readings is the number of log switches)
redo_state() { ora_sql "$PRIMARY_SID" <<<"SELECT (SELECT value FROM v\$sysstat WHERE name = 'redo size') || '|' || (SELECT MAX(sequence#) FROM v\$log WHERE status = 'CURRENT') FROM dual;" | tr -d '[:space:]'; }
# load_low: the 1 minute load average of the primary's host is below 1 (LOAD1 keeps the last reading)
load_low() { LOAD1=$(rn "$PRIMARY_HOST" cat /proc/loadavg | awk '{print $1}'); awk -v l="${LOAD1:-9}" 'BEGIN{exit !(l < 1)}'; }
# fra_pct SID: percent of the recovery area in use after counting reclaimable space as free (the expression of OracleRecoveryAreaFull)
fra_pct() { ora_sql "$1" <<<"SELECT ROUND(100 * (space_used - space_reclaimable) / space_limit) FROM v\$recovery_file_dest;" | tr -d '[:space:]'; }
# cache_ids: "<cache#> <parameter> <sessions>" of the sessions waiting on row cache lock now (STATE = 'WAITING': P1 and the event of a session that is not waiting describe its previous wait, 19c Database Reference, V$SESSION), one per line
cache_ids() {
  ora_sql "$PRIMARY_SID" <<<"SELECT s.p1 || ' ' || NVL((SELECT MAX(r.parameter) FROM v\$rowcache r WHERE r.cache# = s.p1), '?') || ' ' || COUNT(*) FROM v\$session s WHERE s.state = 'WAITING' AND s.event = '$EV_RC' AND s.module = '$MODULE' GROUP BY s.p1;" | tr -d '\r' | sed 's/^ *//; s/ *$//' | grep .
}
# waiters_on_sequences: a sample of the row cache lock waiters of the lab shows cache id 13 named dc_sequences in V$ROWCACHE (the sample is in CACHE_IDS)
waiters_on_sequences() { CACHE_IDS=$(cache_ids | tr '\n' ';') || return 1; [[ $CACHE_IDS == *"13 dc_sequences "* ]]; }
# gauge METRIC: the inventory series of PDB19 over the last 10 minutes, max (empty when none)
gauge() { vm_query "max(max_over_time($1{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}[10m]))"; }
gauge_now() { vm_query "max(last_over_time($1{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}[10m]))"; }
inventory_seen() { [ "$(gauge_now oracledb.sequence.nocache.count)" = $((N0 + 1)) ] && [ "$(gauge_now oracledb.sequence.small_cache.count)" = $((S0 + 1)) ]; }
# others_gauges: "<nocache sum>|<small cache sum>" of the containers other than PDB19 (-1 when a metric has no series there)
others_gauges() {
  local m out=""
  for m in oracledb.sequence.nocache.count oracledb.sequence.small_cache.count; do
    out+="$(vm_query "sum(max_over_time($m{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name!=\"$PDB\"}[10m])) or vector(-1)")|"
  done
  echo "${out%|}"
}

eval "$(declare -f lab_precondition | sed '1s/^lab_precondition/base_pre/')"
lab_precondition() {
  local s v
  base_pre || return 1
  long_preflight || return 1
  sync_ok || { PRE_ERR="the pair is not SYNCHRONIZED (protection level and fast-start failover status)"; return 1; }
  DEF_TS=$(in_pdb <<<"SELECT property_value FROM database_properties WHERE property_name = 'DEFAULT_PERMANENT_TABLESPACE';" | tr -d '[:space:]')
  [[ $DEF_TS =~ ^[A-Z][A-Z0-9_]*$ ]] || { PRE_ERR="cannot read the default permanent tablespace of $PDB: '$DEF_TS'"; return 1; }
  v=$(in_pdb <<<"SELECT NVL(ROUND(SUM(bytes) / 1048576), 0) FROM dba_free_space WHERE tablespace_name = '$DEF_TS';" | tr -d '[:space:]')
  { [[ $v =~ ^[0-9]+$ ]] && [ "$v" -ge "$MIN_FREE_MB" ]; } || { PRE_ERR="less than $MIN_FREE_MB MB free (or unreadable) in $DEF_TS of $PDB: '$v'"; return 1; }
  FRA_LINE=""
  for s in "$PRIMARY_SID" "$STANDBY_SID"; do
    v=$(fra_pct "$s")
    FRA_LINE+="$s ${v:-unreadable} percent; "
    { [[ $v =~ ^[0-9]+$ ]] && [ "$v" -le "$FRA_MAX_PCT" ]; } || { PRE_ERR="the recovery area of $s is '$v' percent used (reclaimable counted as free), not at most $FRA_MAX_PCT: the load writes redo (about 1.3 MB/s in the manual trial, 200 MB logs) and the standby archives it; OracleRecoveryAreaFull fires at 85"; return 1; }
  done
  # the effective alert limit (inventory.yml may override the default 0.5 through the series recorded by the lab's vmalert): the load gives about 1.9 s/s (manual trial), so a limit above SEQ_LIM_MAX would not fire
  v=$(vm_query "max(last_over_time(obenhub.oracledb.sequence_wait.limit[5m]))")
  if [ -n "$v" ]; then
    [[ $v =~ ^[0-9]+(\.[0-9]+)?$ ]] || { PRE_ERR="obenhub.oracledb.sequence_wait.limit in the lab's vmalert is '$v', not a plain number"; return 1; }
    awk -v l="$v" -v m="$SEQ_LIM_MAX" 'BEGIN{exit !(l + 0 <= m + 0)}' 2>/dev/null || { PRE_ERR="obenhub.oracledb.sequence_wait.limit is '$v' in the lab's vmalert, above $SEQ_LIM_MAX: the load gives about 1.9 s/s and OracleSequenceContention would not fire with margin"; return 1; }
  fi
  SEQ_LIM=${v:-default-0.5}
  v=$(ora_sql "$PRIMARY_SID" <<<"SELECT value FROM v\$parameter WHERE name = 'cpu_count';" | tr -d '[:space:]')
  { [[ $v =~ ^[0-9]+$ ]] && [ "$v" -ge $((WORKERS + 1)) ]; } || { PRE_ERR="cpu_count of $PRIMARY_SID is '$v', the scenario needs at least $((WORKERS + 1))"; return 1; }
  # the scenario before it in the suite (cursor-contention) can leave the 1 minute average above 1 for a while after its revert (1.11 at the start of this pre-flight in suite oracle-20261209T040415Z-b0e6972), so wait up to 5 minutes for it to fall before refusing
  wait_until 300 "the 1 minute load average of $PRIMARY_HOST below 1" load_low || { PRE_ERR="the 1 minute load average of $PRIMARY_HOST is '${LOAD1:-unreadable}', not below 1 after 5 minutes: something else is running"; return 1; }
  [ "$(vm_query "count(last_over_time(oracledb.wait_event.time{service.instance.id=\"$PRIMARY_SID\"}[2m]))")" -ge 1 ] 2>/dev/null \
    || { PRE_ERR="the receiver reports no oracledb.wait_event.time for $PRIMARY_SID (queries-primary.yaml deployed? mise run lab:oracle:collector)"; return 1; }
  v=$(seq_counts)
  [[ $v =~ ^[0-9]+\|[0-9]+$ ]] || { PRE_ERR="cannot read the sequences of $PDB from DBA_SEQUENCES: '$v'"; return 1; }
  N0=${v%%|*}; S0=${v##*|}
  [ "$(gauge oracledb.sequence.nocache.count)" = "$N0" ] && [ "$(gauge oracledb.sequence.small_cache.count)" = "$S0" ] 2>/dev/null \
    || { PRE_ERR="the inventory gauges of $PDB (last 10 minutes: nocache '$(gauge oracledb.sequence.nocache.count)', small cache '$(gauge oracledb.sequence.small_cache.count)') differ from DBA_SEQUENCES ($N0 / $S0): the gauge of an earlier run has not gone stale, or queries-slow.yaml is not deployed (mise run lab:oracle:collector)"; return 1; }
  OTHERS_BEFORE=$(others_gauges)
  SE0=$(both_events) || { PRE_ERR="cannot read $EV_SQ and $EV_RC from V\$SYSTEM_EVENT"; return 1; }
  SS0=$(redo_state) || SS0=""
  LAG_BEFORE=$(lag_pair)
  log "$PDB default tablespace $DEF_TS; sequences before nocache $N0 small $S0; V\$SYSTEM_EVENT before (sq|rc, waits micro): $SE0; load $LOAD1; recovery area used (reclaimable counted as free): ${FRA_LINE}sequence_wait limit $SEQ_LIM; redo state $SS0; lag before (transport apply) $LAG_BEFORE"
}

inject() {
  UNIT_TRIED=1
  START_AT=$(date +%s)
  in_pdb >/dev/null <<SQL || { FAILS+=("creating $OWNER or its sequences failed"); return 1; }
CREATE USER $OWNER NO AUTHENTICATION;
CREATE SEQUENCE $OWNER.$TAB NOCACHE;
CREATE SEQUENCE $OWNER.$SMALL CACHE 5;
SQL
  log "created $OWNER with $TAB (NOCACHE) and $SMALL (CACHE 5) in $PDB"
  start_load || { FAILS+=("systemd-run of the load unit failed"); return 1; }
  LOAD_AT=$(date +%s)
  wait_until 180 "at least 5 s of $EV_SQ and $EV_RC together in V\$SYSTEM_EVENT" waited_enough || { FAILS+=("the workers gained less than 5 s of $EV_SQ and $EV_RC within 180 s of the start (before $SE0, now $(both_events))"); return 1; }
  log "V\$SYSTEM_EVENT now (sq|rc): $(both_events)"
}
# activity samples (queries-activity.yaml, ADR 0009 decision 13) that show the load: a group of PDB19 sessions on row cache lock
activity_records() { vl_count "_time:>$T_INJECT service.instance.id:=$PRIMARY_SID db.namespace:=$PDB oracledb.activity.session.count:* oracledb.event:=\"$EV_RC\""; }
activity_records_seen() { [ "$(activity_records)" -ge 1 ]; }
after_detect() {
  local rc=0 base=${LOAD_AT:-$START_AT} v
  SE1=$(both_events) || SE1=""
  log "V\$SYSTEM_EVENT at the alert (sq|rc, waits micro): ${SE1:-unreadable}"
  wait_until 60 "a session waiting on $EV_RC with cache id 13 (dc_sequences)" waiters_on_sequences || { FAILS+=("no session was seen waiting on $EV_RC for cache id 13 (dc_sequences) within 60 s of the alert; last read: '${CACHE_IDS:-none}'"); rc=1; }
  log "row cache lock waiters by cache id (cache# parameter sessions): ${CACHE_IDS:-none}"
  wait_until 360 "the inventory gauges of $PDB at $((N0 + 1)) / $((S0 + 1))" inventory_seen || { FAILS+=("the inventory of $PDB did not reach nocache $((N0 + 1)) and small cache $((S0 + 1)) within 360 s after the alert (now $(gauge_now oracledb.sequence.nocache.count) / $(gauge_now oracledb.sequence.small_cache.count))"); rc=1; }
  NC_PEAK=$(series_peak "oracledb.sequence.nocache.count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}" "$base" "$(date +%s)") || NC_PEAK=none
  SM_PEAK=$(series_peak "oracledb.sequence.small_cache.count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}" "$base" "$(date +%s)") || SM_PEAK=none
  OTHERS_AFTER=$(others_gauges)
  [ "$OTHERS_AFTER" = "$OTHERS_BEFORE" ] || { FAILS+=("the nocache or small cache gauges of the other containers changed: sums (nocache|small cache) $OTHERS_BEFORE before, $OTHERS_AFTER now"); rc=1; }
  EVENT_COUNTER_MAX=$(series_peak "oracledb.wait_event.time{service.instance.id=\"$PRIMARY_SID\",oracledb.wait.event=~\"$EV_SQ|$EV_RC\"}" "$base" "$(date +%s)") || EVENT_COUNTER_MAX=none
  wait_until 60 "an activity sample of $EV_RC in VictoriaLogs" activity_records_seen \
    || { FAILS+=("VictoriaLogs has no activity sample of $PDB sessions on $EV_RC"); rc=1; }
  REC_ACTIVITY=$(activity_records) || REC_ACTIVITY=null
  LAG_DURING=$(lag_pair)
  return "$rc"
}
revert() {
  local rc=0
  [ -n "$UNIT_TRIED" ] || return 0
  STOP_AT=$(date +%s)
  SE2=$(both_events) || SE2=""
  SS2=$(redo_state) || SS2=""
  CALLS=$(in_pdb <<<"SELECT last_number FROM dba_sequences WHERE sequence_owner = '$OWNER' AND sequence_name = '$TAB';" 2>/dev/null | tr -d '[:space:]') || CALLS=""
  if retry stop_unit; then
    log "load unit stopped"
  else
    FAILS+=("systemctl stop $UNIT failed three times: killing the sessions of module $MODULE instead (without that they end by themselves $HOLD_CAP s after their start, the unit stops at $RUNTIME_MAX s)")
    rc=1
    fallback_clear || FAILS+=("the fallback (kill the sessions, drop $OWNER) did not clear $PDB within $FALLBACK_S s")
  fi
  wait_until 120 "no lab session" no_lab_session || { FAILS+=("a lab session of $PDB remains 120 s after the stop"); rc=1; }
  retry drop_user || { FAILS+=("dropping $OWNER in $PDB failed three times"); rc=1; }
  wait_until 60 "lab user and sessions gone" gone || { FAILS+=("$OWNER or a lab session of $PDB remains 60 s after the drop"); rc=1; }
  wait_until 300 "pair healthy" healthy_pair || { FAILS+=("pair not healthy after the stop"); rc=1; }
  LAG_AFTER=$(lag_pair)
  return "$rc"
}

extra_checks() {
  local a=${LOAD_AT:-} b=${STOP_AT:-} ev nc hb hbs err
  [ -n "$a" ] && [ -n "$b" ] || return 0
  ev=$(series_stats "oracledb.wait_event.time{service.instance.id=\"$PRIMARY_SID\",oracledb.wait.event=~\"$EV_SQ|$EV_RC\"}" "$a" "$b" 15) || ev=null
  nc=$(series_stats "oracledb.sequence.nocache.count{service.instance.id=\"$PRIMARY_SID\",oracledb.container.name=\"$PDB\"}" "$a" "$b" 300) || nc=null
  hb=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 15) || hb=null
  hbs=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$STANDBY_SID\"}" "$a" "$b" 15) || hbs=null
  err=$(collector_errors "$START_AT" "$b") || err=null
  EXTRA_JSON=$(jq -n -c --argjson s0 "$START_AT" --argjson a "$a" --argjson b "$b" --argjson ev "${ev:-null}" --argjson nc "${nc:-null}" --arg evcmax "$EVENT_COUNTER_MAX" \
    --arg ncpeak "$NC_PEAK" --arg smpeak "$SM_PEAK" --arg o0 "$OTHERS_BEFORE" --arg o1 "$OTHERS_AFTER" --argjson hb "${hb:-null}" --argjson hbs "${hbs:-null}" --argjson err "${err:-null}" \
    --arg pdb "$PDB" --arg owner "$OWNER" --arg se0 "$SE0" --arg se1 "$SE1" --arg se2 "$SE2" --arg ss0 "$SS0" --arg ss2 "$SS2" --arg calls "$CALLS" --arg cids "$CACHE_IDS" --arg load1 "$LOAD1" --argjson act "${REC_ACTIVITY:-null}" \
    --arg n0 "$N0" --arg s00 "$S0" --arg l0 "$LAG_BEFORE" --arg l1 "$LAG_DURING" --arg l2 "$LAG_AFTER" \
    '{pdb: $pdb, owner: $owner, start_epoch: $s0, load_epoch: $a, stop_epoch: $b, load_s: ($b - $a), load_average_1m_before: $load1,
      v_system_event_sq_rc_waits_micro: {before: $se0, at_alert: $se1, at_revert: $se2},
      row_cache_lock_waiters_cache_id_parameter_sessions_at_alert: $cids,
      activity_samples_row_cache_lock: $act,
      nextval_calls_last_number: $calls, redo_size_and_current_log_sequence: {before: $ss0, at_revert: $ss2},
      sequences_before_nocache: $n0, sequences_before_small: $s00,
      oracledb_receiver: {wait_event_time_counter_max: $evcmax, wait_event_series: $ev, nocache_peak: $ncpeak, small_cache_peak: $smpeak, nocache_series: $nc, other_containers_nocache_sum_before: $o0, after: $o1},
      heartbeat_primary: $hb, heartbeat_standby: $hbs, collector_log: $err,
      lag_transport_apply_s: {before: $l0, during: $l1, after_stop: $l2}}')
  log "extra: $EXTRA_JSON"
}
run_scenario sequence-contention
