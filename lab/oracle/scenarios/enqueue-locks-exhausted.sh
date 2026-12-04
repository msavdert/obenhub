#!/usr/bin/env bash
# Scenario enqueue-locks-exhausted: one session of PDB19 on the CDB19 primary (ora-au-lab) takes enough DBMS_LOCK user locks (lock type UL, exclusive, ids from LOCK_BASE up, release_on_commit false) to bring ENQUEUE_LOCKS of V$RESOURCE_LIMIT to TARGET_RATIO (0.97) of its limit, holds them, and ends. It is one bequeath `sqlplus / as sysdba` (operating-system authentication, no password anywhere) in a transient systemd unit on ora-au-lab (UNIT, limits: MemoryMax, TasksMax, a low CPUWeight), so the revert is one `systemctl stop`: the server process dies and PMON frees the locks. No user, table, tablespace or parameter is created or changed, nothing is written to the database (a DBMS_LOCK user lock is a memory structure, no redo reaches the standby), and the ceiling itself (ORA-00053) is not approached.
# Why user locks and not tables: the first design of this scenario (ADR 0010 tier 1 group 5 spec) created thousands of empty tables and locked them. Measured on CDB19 on 2026-12-04, 500 empty deferred-segment tables locked in ROW SHARE MODE moved DML_LOCKS of V$RESOURCE_LIMIT from 0 to 500 and ENQUEUE_LOCKS from 51 to 52 (V$LOCK showed 500 TM locks): a table lock counts as a DML lock, not as an enqueue lock. 500 DBMS_LOCK.REQUEST locks moved ENQUEUE_LOCKS from 51 to 551 and ENQUEUE_RESOURCES from 38 to 538, in seconds. So one lock is one unit of both, and the pre-flight below requires ENQUEUE_RESOURCES to have room.
# Expectation, derived from packs/oracledb-dg/rules.yml: the oracledb receiver (C##OBENHUB_MON, a pooled session, 30 s) reports oracledb.enqueue_locks.usage and .limit; with the usage at 0.97 of the limit OracleResourceLimitSaturation fires for CDB19 as critical with the label resource=enqueue_locks. EXPECT matches alertname and instance, not severity or resource, so both tiers are covered by the one entry; the critical tier and the resource label are asserted in after_detect, and no notification for any other resource may appear in the window (the sessions, transactions and dml_locks branches are unit tested only: in this lab SESSIONS cannot be approached before PROCESSES, TRANSACTIONS and DML_LOCKS are UNLIMITED). The locks are taken within seconds, shorter than the 90 s window of the rule, so the warning tier is not expected to be delivered (a warning delivery is no failure, a missing critical one is). ALLOW stays empty because the warning shares the name. Nothing else is expected, and any other alert is reported as unexpected.
# Guard: besides the shared pre-flight (pair healthy, receivers flowing) the run refuses to start unless CDB19 is the PRIMARY (pre-flight), PDB19 is READ WRITE, ENQUEUE_LOCKS has a numeric limit between 1000 and 20000 with under 10% in use, ENQUEUE_RESOURCES is UNLIMITED or has room for the locks (assumption: a limit of 5 x the locks is room enough), V$LOCK holds no UL lock (so the ids are free and every UL lock seen is ours), MemAvailable on ora-au-lab is at least 1 GB (assumption: the holder is one server process; the shared pool that holds the lock structures is not measured), the unit does not exist and the receiver reports oracledb.enqueue_locks.limit for CDB19.
# Revert: from the shared exit trap (also on Ctrl-C and when the inject failed half way), idempotent: systemctl stop of the unit (three attempts), then wait until ENQUEUE_LOCKS is back within baseline + 10 and V$LOCK holds no UL lock, and the pair is healthy. If the unit cannot be stopped, the holder ends by itself HOLD_CAP seconds after its start.
# shellcheck disable=SC1091,SC2016,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("OracleResourceLimitSaturation:$PRIMARY_SID")
ALLOW=()
DETECT_DEADLINE=300
HOLD_AFTER_DETECT=45

PDB=PDB19
UNIT=obenhub-enqueue-locks-exhausted
HOLD_CAP=900
LOCK_BASE=900000000
TARGET_PCT=97
MIN_AVAIL_KB=1048576

UNIT_TRIED="" START_AT="" LOCKED_AT="" STOP_AT="" MEM_BEFORE_KB=""
LIMIT="" BASE_USE="" WANT="" LOCKS_HELD=null LOCK_SECS=null
USE_AFTER_LOCK="" RES_BEFORE="" RES_AFTER_LOCK="" USE_AFTER_STOP="" RELEASE_SECS=null
OTHER_RESOURCES=null SEV_CRIT=false RES_OK=false

# the holder, run as oracle inside the unit (env: ORACLE_*, WANT BASE CAP PDB); its stdout goes to the journal of the unit
read -r -d '' HOLDER <<'HOLDER_EOF'
sqlplus -s -L '/ as sysdba' <<SQL
set serveroutput on feedback off
alter session set container=$PDB;
declare
  r number := 0;
  n number := 0;
begin
  for i in 1 .. $WANT loop
    r := dbms_lock.request(id => $BASE + i, lockmode => dbms_lock.x_mode, timeout => 0, release_on_commit => false);
    exit when r <> 0;
    n := n + 1;
  end loop;
  dbms_output.put_line('LOCKS_DONE n=' || n || ' code=' || r);
end;
/
exec dbms_session.sleep($CAP)
exit
SQL
HOLDER_EOF

mem_avail_kb() { rn "$PRIMARY_HOST" awk '/^MemAvailable:/ {print $2}' /proc/meminfo; }
unit_state() { rn "$PRIMARY_HOST" systemctl show -p ActiveState --value "$UNIT"; }
unit_load() { rn "$PRIMARY_HOST" systemctl show -p LoadState --value "$UNIT"; }
unit_down() { case $(unit_state) in inactive | failed) true ;; *) false ;; esac; }
stop_unit() { rn "$PRIMARY_HOST" systemctl stop "$UNIT" >/dev/null 2>&1; unit_down; }
# the journal of the unit since this run started, with epoch prefixes
unit_log() { rn "$PRIMARY_HOST" journalctl -u "$UNIT" --since "@$START_AT" -o short-unix --no-pager 2>/dev/null; }
# the holder's stdout is a pipe to the journal and sqlplus does not flush it before it exits, so the end of the locking is read from V$LOCK
# locks_done also returns 0 once systemd reports the holder unit inactive or
# failed, so a holder that died at start ends the wait at once; inject then
# fails on unit_alive / the count. An empty reply (ssh error) or activating
# keeps waiting.
locks_done() { local n; case "$(unit_state)" in inactive|failed) return 0 ;; esac; n=$(ul_count); [[ $n =~ ^[0-9]+$ ]] && [ "$n" -ge "$WANT" ]; }
unit_alive() { [ "$(unit_state)" = active ]; }
# res_state RESOURCE: "<current> <limit text>" of one row of V$RESOURCE_LIMIT, the limit trimmed (UNLIMITED stays text)
res_state() { ora_sql "$PRIMARY_SID" <<<"SELECT current_utilization || ' ' || TRIM(limit_value) FROM v\$resource_limit WHERE resource_name = '$1';" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//'; }
enq_use() { local s; s=$(res_state enqueue_locks) && [[ ${s%% *} =~ ^[0-9]+$ ]] && echo "${s%% *}"; }
enq_back() { local u; u=$(enq_use) && [ "$u" -le $((BASE_USE + 10)) ]; }
ul_count() { ora_sql "$PRIMARY_SID" <<<"SELECT COUNT(*) FROM v\$lock WHERE type = 'UL';" | tr -d '[:space:]'; }
ul_gone() { [ "$(ul_count)" = 0 ]; }
# resource_seen RESOURCE SINCE [SEVERITY]: a delivered firing notification since SINCE for the alert with that resource label (and, when given, severity)
resource_seen() {
  local q="_time:>$2 status:=firing commonLabels.alertname:=OracleResourceLimitSaturation commonLabels.service_instance_id:=$PRIMARY_SID commonLabels.resource:=$1"
  [ -z "${3:-}" ] || q="$q alerts:~\"severity.{1,6}$3\""
  [ -n "$(vl "$q | limit 1 | fields _time" | head -n1)" ]
}
# other_resources_seen SINCE: the resource labels of every firing notification since SINCE, as a JSON array
other_resources_seen() {
  vl "_time:>$1 status:=firing commonLabels.alertname:=OracleResourceLimitSaturation commonLabels.service_instance_id:=$PRIMARY_SID | fields commonLabels.resource" \
    | jq -s -c '[.[]["commonLabels.resource"] // "none"] | unique'
}

# pre-flight of this scenario on top of the adapter's
eval "$(declare -f lab_precondition | sed '1s/^lab_precondition/base_pre/')"
lab_precondition() {
  local s l r
  base_pre || return 1
  s=$(ora_sql "$PRIMARY_SID" <<<"SELECT open_mode FROM v\$containers WHERE name = '$PDB';" | tr -d '\r') || { PRE_ERR="cannot read $PDB of $PRIMARY_SID"; return 1; }
  [ "$s" = 'READ WRITE' ] || { PRE_ERR="$PDB on $PRIMARY_SID is '$s', not READ WRITE"; return 1; }
  s=$(unit_load)
  [ -n "$s" ] || { PRE_ERR="cannot read the state of the unit $UNIT on $PRIMARY_HOST (ssh or systemctl failed)"; return 1; }
  [ "$s" = not-found ] || { PRE_ERR="the unit $UNIT already exists on $PRIMARY_HOST (load state $s; stop it first)"; return 1; }
  MEM_BEFORE_KB=$(mem_avail_kb)
  [[ $MEM_BEFORE_KB =~ ^[0-9]+$ ]] || { PRE_ERR="cannot read MemAvailable on $PRIMARY_HOST"; return 1; }
  [ "$MEM_BEFORE_KB" -ge "$MIN_AVAIL_KB" ] || { PRE_ERR="MemAvailable on $PRIMARY_HOST is $((MEM_BEFORE_KB / 1024)) MB, below $((MIN_AVAIL_KB / 1024)) MB"; return 1; }
  s=$(res_state enqueue_locks) || { PRE_ERR="cannot read V\$RESOURCE_LIMIT of $PRIMARY_SID"; return 1; }
  BASE_USE=${s%% *} LIMIT=${s##* }
  [[ $BASE_USE =~ ^[0-9]+$ && $LIMIT =~ ^[0-9]+$ ]] || { PRE_ERR="unexpected enqueue_locks state: $s (an UNLIMITED limit cannot be approached)"; return 1; }
  { [ "$LIMIT" -ge 1000 ] && [ "$LIMIT" -le 20000 ] && [ "$((BASE_USE * 10))" -lt "$LIMIT" ]; } || { PRE_ERR="ENQUEUE_LOCKS is $LIMIT with $BASE_USE in use: outside the range this scenario is sized for (limit 1000 to 20000, under 10% in use)"; return 1; }
  WANT=$(((LIMIT * TARGET_PCT + 99) / 100 - BASE_USE))
  s=$(res_state enqueue_resources) || { PRE_ERR="cannot read ENQUEUE_RESOURCES of $PRIMARY_SID"; return 1; }
  RES_BEFORE=$s
  r=${s%% *} l=${s##* }
  [[ $r =~ ^[0-9]+$ ]] || { PRE_ERR="unexpected enqueue_resources state: $s"; return 1; }
  if [ "$l" != UNLIMITED ]; then
    { [[ $l =~ ^[0-9]+$ ]] && [ "$l" -ge $((5 * WANT)) ]; } || { PRE_ERR="ENQUEUE_RESOURCES is '$l': less than 5 x the $WANT locks the scenario takes"; return 1; }
  fi
  [ "$(ul_count)" = 0 ] || { PRE_ERR="V\$LOCK already holds UL locks on $PRIMARY_SID: not ours, not touched"; return 1; }
  [ "$(vm_query "count(last_over_time(oracledb.enqueue_locks.limit{service.instance.id=\"$PRIMARY_SID\"}[2m]))")" -ge 1 ] 2>/dev/null || { PRE_ERR="the oracledb receiver reports no oracledb.enqueue_locks.limit for $PRIMARY_SID"; return 1; }
  log "enqueue_locks $BASE_USE of $LIMIT, taking $WANT locks (to $TARGET_PCT%); enqueue_resources '$RES_BEFORE'; MemAvailable $((MEM_BEFORE_KB / 1024)) MB"
}

inject() {
  UNIT_TRIED=1
  START_AT=$(date +%s)
  rn "$PRIMARY_HOST" systemd-run --unit="$UNIT" --collect --quiet --uid=oracle \
    --property=MemoryMax=1G --property=TasksMax=50 --property=CPUWeight=20 \
    --setenv=ORACLE_SID="$PRIMARY_SID" --setenv=ORACLE_HOME="$(rn "$PRIMARY_HOST" awk -F: -v s="$PRIMARY_SID" '$1==s {print $2}' /etc/oratab)" \
    --setenv=PATH="/usr/bin:/bin" --setenv=PDB="$PDB" --setenv=WANT="$WANT" --setenv=BASE="$LOCK_BASE" --setenv=CAP="$HOLD_CAP" \
    bash -c 'export PATH="$ORACLE_HOME/bin:$PATH"; '"$HOLDER" || { FAILS+=("systemd-run of the holder unit failed"); return 1; }
  wait_until 600 "the holder to take its locks" locks_done || { FAILS+=("the holder did not hold $WANT UL locks within 600 s"); return 1; }
  LOCKED_AT=$(date +%s)
  LOCK_SECS=$((LOCKED_AT - START_AT))
  LOCKS_HELD=$(ul_count)
  log "locks held: $LOCKS_HELD of $WANT after ${LOCK_SECS}s"
  unit_alive || { FAILS+=("the holder unit is not active (held $LOCKS_HELD of $WANT locks)"); return 1; }
  [ "$LOCKS_HELD" = "$WANT" ] || { FAILS+=("V\$LOCK holds $LOCKS_HELD UL locks, not the $WANT requested"); return 1; }
  USE_AFTER_LOCK=$(enq_use) || USE_AFTER_LOCK=""
  RES_AFTER_LOCK=$(res_state enqueue_resources) || RES_AFTER_LOCK=""
  log "enqueue_locks after the locks: $USE_AFTER_LOCK of $LIMIT"
  awk -v u="${USE_AFTER_LOCK:-0}" -v l="$LIMIT" 'BEGIN{exit !(u / l >= 0.95)}' || { FAILS+=("enqueue_locks is '$USE_AFTER_LOCK' of $LIMIT after the locks: below 0.95, the critical tier cannot fire"); return 1; }
  return 0
}
after_detect() {
  local rc=0
  # the warning tier may be delivered first; the critical one follows within the window
  if wait_until 120 "OracleResourceLimitSaturation critical delivered" severity_seen OracleResourceLimitSaturation "$PRIMARY_SID" "$T_INJECT" critical; then SEV_CRIT=true
  else FAILS+=("OracleResourceLimitSaturation was not delivered as critical"); rc=1; fi
  if resource_seen enqueue_locks "$T_INJECT"; then RES_OK=true
  else FAILS+=("no notification of OracleResourceLimitSaturation carries resource=enqueue_locks"); rc=1; fi
  OTHER_RESOURCES=$(other_resources_seen "$T_INJECT") || OTHER_RESOURCES=null
  case $OTHER_RESOURCES in
    '["enqueue_locks"]' | null) ;;
    *) FAILS+=("notifications carry resource labels other than enqueue_locks: $OTHER_RESOURCES"); rc=1 ;;
  esac
  return "$rc"
}
revert() {
  local rc=0
  [ -n "$UNIT_TRIED" ] || return 0
  [ -n "$STOP_AT" ] || STOP_AT=$(date +%s)
  retry stop_unit || { FAILS+=("systemctl stop $UNIT failed three times: the holder ends by itself $HOLD_CAP s after its start"); return 1; }
  log "holder unit stopped"
  wait_until 120 "enqueue_locks back within $((BASE_USE + 10))" enq_back || { FAILS+=("enqueue_locks not back within baseline + 10 (baseline $BASE_USE) 120 s after the stop"); rc=1; }
  RELEASE_SECS=$(($(date +%s) - STOP_AT))
  USE_AFTER_STOP=$(enq_use) || USE_AFTER_STOP=unreadable
  wait_until 60 "no UL lock left" ul_gone || { FAILS+=("UL locks remain in V\$LOCK 60 s after the stop"); rc=1; }
  wait_until 300 "pair healthy" healthy_pair || { FAILS+=("pair not healthy after the stop"); rc=1; }
  return "$rc"
}

extra_checks() {
  local a=${LOCKED_AT:-} b=$STOP_AT use lim res peak hb hbs err
  [ -n "$a" ] && [ -n "$b" ] || return 0
  use=$(series_stats "oracledb.enqueue_locks.usage{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 30) || use=null
  lim=$(series_stats "oracledb.enqueue_locks.limit{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 30) || lim=null
  res=$(series_max "oracledb.enqueue_resources.usage{service.instance.id=\"$PRIMARY_SID\"}" "$START_AT" "$b") || res=null
  peak=$(series_max "oracledb.enqueue_locks.usage{service.instance.id=\"$PRIMARY_SID\"}" "$START_AT" "$b") || peak=null
  hb=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 15) || hb=null
  hbs=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$STANDBY_SID\"}" "$a" "$b" 15) || hbs=null
  err=$(collector_errors "$START_AT" "$b") || err=null
  EXTRA_JSON=$(jq -n -c --argjson s0 "$START_AT" --argjson a "$a" --argjson b "$b" --argjson use "${use:-null}" --argjson lim "${lim:-null}" \
    --argjson res "${res:-null}" --argjson peak "${peak:-null}" --argjson hb "${hb:-null}" --argjson hbs "${hbs:-null}" --argjson err "${err:-null}" \
    --argjson limit "${LIMIT:-null}" --argjson base "${BASE_USE:-null}" --argjson want "${WANT:-null}" --argjson held "${LOCKS_HELD:-null}" \
    --argjson lsecs "${LOCK_SECS:-null}" --argjson rsecs "${RELEASE_SECS:-null}" --argjson others "${OTHER_RESOURCES:-null}" \
    --argjson crit "$SEV_CRIT" --argjson resok "$RES_OK" --argjson mem "${MEM_BEFORE_KB:-null}" \
    --arg after_lock "$USE_AFTER_LOCK" --arg after_stop "$USE_AFTER_STOP" --arg r0 "$RES_BEFORE" --arg r1 "$RES_AFTER_LOCK" --arg pdb "$PDB" \
    '{pdb: $pdb, start_epoch: $s0, locked_epoch: $a, stop_epoch: $b, held_s: ($b - $a),
      enqueue_locks: {limit: $limit, baseline: $base, locks_requested: $want, locks_held: $held, usage_after_locks: $after_lock, usage_after_stop: $after_stop,
                      usage_values_start_to_stop: $peak, seconds_to_take_locks: $lsecs, seconds_to_release: $rsecs},
      enqueue_resources: {before: $r0, after_locks: $r1, usage_values_start_to_stop: $res},
      oracledb_receiver: {enqueue_locks_usage: $use, enqueue_locks_limit: $lim},
      heartbeat_primary: $hb, heartbeat_standby: $hbs, collector_log: $err,
      resource_labels_delivered: $others, resource_enqueue_locks_delivered: $resok, critical_delivered: $crit,
      mem_available_kb_before: $mem}')
  log "extra: $EXTRA_JSON"
}
run_scenario enqueue-locks-exhausted
