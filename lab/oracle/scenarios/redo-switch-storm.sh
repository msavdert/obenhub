#!/usr/bin/env bash
# Scenario redo-switch-storm: one session of the CDB19 primary on ora-au-lab, run in a transient systemd unit (obenhub-redo-switch-storm, bequeath sysdba, no password), forces a redo log switch in a loop: ALTER SYSTEM SWITCH LOGFILE, pause 2 s, until STORM_CAP seconds have passed or one switch has taken longer than SWITCH_GUARD_CS centiseconds (one short sqlplus session per switch: a single long PL/SQL call would itself be a long active call) (20 s, two thirds of the FSFO threshold of 30 s read with dgmgrl on 2026-12-05). A switch returns when LGWR has opened the next group, so the loop cannot run ahead of the database: with three 200 MB groups and a checkpoint that does not finish between two switches, each call waits for the checkpoint ("Checkpoint not complete" in the alert log). No schema object, no change of group size or count, the archiver, the recovery area and the standby are not touched: the lab's other scenarios already force a switch every 20 to 24 s on this pair with fast-start failover on, and this one forces it about every 5 s.
# Expectation, derived from packs/oracledb-dg/rules.yml, log-rules.yml and queries-primary.yaml (all assumptions until a trial run): oracledb.redo_log.switch.rate (the last 30 minutes of V$LOG_HISTORY of the current incarnation, times 2) passes the lab limit of 120 an hour after about 6 minutes (61 switches at 5.8 s), and OracleRedoLogSwitchRateHigh fires 3 minutes later; the previous groups stay ACTIVE for most of every cycle but are archived (V$LOG read 2026-12-05 under the 24 s generator: both non-current groups ACTIVE and archived in 7 of 8 samples), so oracledb.redo_log.archived.count stays above 0 (trial 2026-12-05 23:53 UTC from a worktree: 39 samples during the storm, 38 at 2 and one at 1, never 0) and OracleRedoNoArchivedGroup (it needs every non-current group unarchived) is NOT expected and not allowed: it would be a finding; every waited switch writes "Checkpoint not complete" to the alert log, so OracleRedoCheckpointNotComplete fires once more than 40 entries are in 15 minutes (vmalert-logs evaluates every minute). OracleRedoArchivalRequired must NOT fire (the archiver is not touched): asserted from the notifications. The pair must stay healthy: lag before, during and after is recorded in extra.
# Trial 2026-12-05 15:38 UTC from a worktree (group 8 trial rows, not runs.jsonl): pass, the rate alert and OracleRedoCheckpointNotComplete delivered 580 s and 317 s after the start (that trial also fired the replaced OracleRedoNoInactiveGroup at 160 s) with the lab limit 120 and the 30 minute series; an earlier trial with the loop as one PL/SQL call fired OracleLongActiveCall and failed, hence one session per switch. Trial 2026-12-05 23:53 UTC (group 8b, after the rename): pass, 100 switches in 582 s, the rate alert at 576 s and the checkpoint alert at 358 s, nothing unexpected.
# Guard: the shared pre-flight (pair healthy, receivers flowing), the unit absent, V$LOG with three groups and one thread, the receiver reporting the three redo series and a rate below the lab limit, the lab limit recorded in the lab's vmalert.
# Revert: from the shared exit trap (also on Ctrl-C and when the inject failed half way), idempotent, three attempts: systemctl stop of the unit (the session ends; a switch that is under way finishes), then the pair healthy. If the unit cannot be stopped the loop ends by itself STORM_CAP seconds (25 minutes, longer than DETECT_DEADLINE) after its start and the unit by RuntimeMaxSec. The alerts resolve by themselves: the rate falls under the limit about 30 minutes after the stop (the 30 minute window), the log alert when its sliding 15 minute count is back to 40 or below (about 12.5 minutes in the 2026-12-05 trial), so RESOLVE_TIMEOUT is 45 minutes.
# shellcheck disable=SC1091,SC2016,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-long.sh"

EXPECT=("OracleRedoLogSwitchRateHigh:$PRIMARY_SID" "OracleRedoCheckpointNotComplete:$PRIMARY_SID")
ALLOW=()
DETECT_DEADLINE=1200
# lib-core.sh waits DETECT_TIMEOUT (default 600) per EXPECT entry from the start of that entry's own loop: the first entry (the rate alert) needs about 9 minutes, so match the deadline
DETECT_TIMEOUT=1200
HOLD_AFTER_DETECT=0
# the rate series is a 30 minute count: it falls under the lab limit about 30 minutes after the stop
RESOLVE_TIMEOUT=2700

UNIT=obenhub-redo-switch-storm
# longer than DETECT_DEADLINE plus a margin, so the unit is still alive when after_detect looks; the run stops it after the last detection
STORM_CAP=1500
PAUSE_S=2
# 20 s: on a loaded box (load 30 read on 2026-12-05) a switch with its sqlplus start can take several seconds, 10 s ended a run for nothing; still two thirds of the 30 s FSFO threshold
SWITCH_GUARD_CS=2000
LIM_RATE=120

UNIT_TRIED="" START_AT="" STOP_AT="" LAG_BEFORE="" LAG_DURING="" LAG_AFTER=""
ARCHIVAL_ALERT=false INFO_BEFORE_STOP=""
# start_holder (lib-long.sh) hands these to the unit; the storm has no PDB, owner or table
PDB="" OWNER="" TAB="" MODULE="" HOLD_CAP=$STORM_CAP

# the storm, run as oracle inside the unit (env: ORACLE_*, CAP = HOLD_CAP, PAUSE, GUARD in centiseconds): one short sqlplus session per switch, so that no session is inside one long call (a single PL/SQL loop was ACTIVE for the whole storm and fired OracleLongActiveCall in the first trial run, 2026-12-05); each iteration prints "switches N worst_cs M" to the journal
read -r -d '' STORM <<'STORM_EOF'
end=$((SECONDS + CAP)); n=0; worst=0
while [ "$SECONDS" -lt "$end" ]; do
  a=$(date +%s%N)
  echo 'alter system switch logfile;' | sqlplus -s -L '/ as sysdba' >/dev/null
  d=$(( ($(date +%s%N) - a) / 10000000 ))
  n=$((n + 1)); [ "$d" -le "$worst" ] || worst=$d
  echo "switches $n worst_cs $worst"
  [ "$d" -le "$GUARD" ] || { echo "GUARD stop: a switch took $d cs"; exit 0; }
  sleep "$PAUSE"
done
STORM_EOF

vlog_rows() { ora_sql "$PRIMARY_SID" <<<"SELECT group#, sequence#, status, archived FROM v\$log ORDER BY group#;" | tr -s ' \n' ' '; }
rate_now() { vm_query "max(last_over_time(oracledb.redo_log.switch.rate{service.instance.id=\"$PRIMARY_SID\"}[2m]))"; }
storm_info() { unit_log | grep -E 'switches [0-9]+ worst_cs' | tail -n 1 | sed 's/^[^ ]* //'; }

eval "$(declare -f lab_precondition | sed '1s/^lab_precondition/base_pre/')"
lab_precondition() {
  local s n
  base_pre || return 1
  s=$(unit_load)
  [ -n "$s" ] || { PRE_ERR="cannot read the state of the unit $UNIT on $PRIMARY_HOST (ssh or systemctl failed)"; return 1; }
  [ "$s" = not-found ] || { PRE_ERR="the unit $UNIT already exists on $PRIMARY_HOST (load state $s; stop it first)"; return 1; }
  n=$(ora_sql "$PRIMARY_SID" <<<"SELECT COUNT(*) || ' ' || COUNT(DISTINCT thread#) FROM v\$log;" | tr -d '\r' | sed 's/^ *//; s/ *$//')
  [ "$n" = "3 1" ] || { PRE_ERR="V\$LOG of $PRIMARY_SID has '$n' (groups threads), the scenario is written for 3 groups of one thread and does not change them"; return 1; }
  for s in oracledb.redo_log.switch.rate oracledb.redo_log.group.count oracledb.redo_log.archived.count; do
    [ "$(vm_query "count(last_over_time($s{service.instance.id=\"$PRIMARY_SID\"}[2m]))")" = 1 ] 2>/dev/null || { PRE_ERR="the receiver reports no single $s series for $PRIMARY_SID (mise run lab:oracle:collector)"; return 1; }
  done
  n=$(rate_now)
  awk -v r="${n:-x}" -v l="$LIM_RATE" 'BEGIN{exit !(r ~ /^[0-9.]+$/ && r + 0 < l)}' || { PRE_ERR="oracledb.redo_log.switch.rate of $PRIMARY_SID is '$n', not below the lab limit $LIM_RATE: switches are still being forced (not ours, not touched)"; return 1; }
  [ "$(vm_query "obenhub.oracledb.log_switch_rate.limit")" = "$LIM_RATE" ] 2>/dev/null \
    || { PRE_ERR="obenhub.oracledb.log_switch_rate.limit is not $LIM_RATE in the lab's vmalert (inventory.yml not loaded: docker compose up --force-recreate vmalert)"; return 1; }
  log "V\$LOG: $(vlog_rows); switch rate $n an hour; limit $LIM_RATE"
}

inject() {
  UNIT_TRIED=1
  START_AT=$(date +%s)
  LAG_BEFORE=$(lag_pair)
  start_holder "$UNIT" "$STORM" --setenv=PAUSE="$PAUSE_S" --setenv=GUARD="$SWITCH_GUARD_CS" --property=RuntimeMaxSec=$((STORM_CAP + 120)) \
    || { FAILS+=("systemd-run of the storm unit failed"); return 1; }
  wait_until 60 "the storm unit" unit_alive || { FAILS+=("the storm unit is not active 60 s after the start"); return 1; }
  log "storm started: one switch about every $((PAUSE_S + 3)) s for at most ${STORM_CAP}s"
}

after_detect() {
  local rc=0
  LAG_DURING=$(lag_pair)
  INFO_BEFORE_STOP=$(storm_info)
  if firing_seen OracleRedoArchivalRequired "$T_INJECT"; then ARCHIVAL_ALERT=true; FAILS+=("OracleRedoArchivalRequired was delivered: the archiver is not touched, this is not what the scenario forces"); rc=1; fi
  unit_alive || { FAILS+=("the storm unit is no longer active: its guard stopped it (one switch took more than $((SWITCH_GUARD_CS / 100)) s) or it ended: $(unit_log | tail -n 3 | tr '\n' ' ')"); rc=1; }
  return "$rc"
}
revert() {
  local rc=0
  [ -n "$UNIT_TRIED" ] || return 0
  STOP_AT=$(date +%s)
  INFO_BEFORE_STOP=${INFO_BEFORE_STOP:-$(storm_info)}
  retry stop_unit || { FAILS+=("systemctl stop $UNIT failed three times: the loop ends by itself $STORM_CAP s after its start"); return 1; }
  log "storm unit stopped"
  wait_until 300 "pair healthy" healthy_pair || { FAILS+=("pair not healthy after the stop"); rc=1; }
  LAG_AFTER=$(lag_pair)
  return "$rc"
}

extra_checks() {
  local a=${START_AT:-} b=${STOP_AT:-} rate peak hb hbs err groups ckpt
  [ -n "$a" ] && [ -n "$b" ] || return 0
  rate=$(series_stats "oracledb.redo_log.switch.rate{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 15) || rate=null
  peak=$(series_peak "oracledb.redo_log.switch.rate{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b") || peak=none
  groups=$(series_max "oracledb.redo_log.archived.count{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" | jq -r 'if . == null then "none" else .min end') || groups=none
  ckpt=$(vl "_time:>$(date -u -d "@$a" +%Y-%m-%dT%H:%M:%SZ) service.name:=oracledb service.instance.id:=$PRIMARY_SID \"Checkpoint not complete\" | stats count() n" | jq -r '.n // 0') || ckpt=null
  hb=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 15) || hb=null
  hbs=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$STANDBY_SID\"}" "$a" "$b" 15) || hbs=null
  err=$(collector_errors "$START_AT" "$b") || err=null
  EXTRA_JSON=$(jq -n -c --argjson s0 "$START_AT" --argjson b "$b" --argjson rate "${rate:-null}" --arg peak "$peak" --arg archived_min "$groups" --argjson ckpt "${ckpt:-null}" \
    --argjson hb "${hb:-null}" --argjson hbs "${hbs:-null}" --argjson err "${err:-null}" --argjson archival "$ARCHIVAL_ALERT" \
    --arg info "$INFO_BEFORE_STOP" --arg l0 "$LAG_BEFORE" --arg l1 "$LAG_DURING" --arg l2 "$LAG_AFTER" \
    '{start_epoch: $s0, stop_epoch: $b, storm_s: ($b - $s0), limits_lab_per_hour: 120,
      storm_switches_worst_cs: $info,
      oracledb_receiver: {switch_rate_series: $rate, switch_rate_peak: $peak, archived_count_min: $archived_min},
      checkpoint_not_complete_entries_in_victorialogs: $ckpt, archival_required_delivered: $archival,
      heartbeat_primary: $hb, heartbeat_standby: $hbs, collector_log: $err,
      lag_transport_apply_s: {before: $l0, during: $l1, after_stop: $l2}}')
  log "extra: $EXTRA_JSON"
}
run_scenario redo-switch-storm
