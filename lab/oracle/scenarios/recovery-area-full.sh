#!/usr/bin/env bash
# Scenario recovery-area-full: the recovery area of the CDB19 primary on ora-au-lab is almost full of space that cannot be reclaimed, and the database still works. DB_RECOVERY_FILE_DEST_SIZE is lowered with ALTER SYSTEM ... SCOPE=MEMORY (never the SPFILE) so that (space used - space reclaimable) / limit of V$RECOVERY_FILE_DEST is about 0.98: above the 0.97 of OracleRecoveryAreaNearlyFull, below 1. The limit is then below the space used, so the database deletes reclaimable files and flashback logs when it needs room (19c Backup and Recovery User's Guide, "Responding to a Full Fast Recovery Area": flashback logs no guaranteed restore point needs are deleted to gain space), which moves the ratio: inject() reads it again and sets the limit again, at most MAX_RESETS times, until STABLE_READINGS readings READING_GAP s apart lie between BAND_LOW and BAND_HIGH, and fails otherwise. No limit below space used - reclaimable is ever set. No log switch is forced during the fault and no database object is created.
# Expectation, from packs/oracledb-backup/rules.yml: OracleRecoveryAreaNearlyFull (critical, above 0.97 for 3 minutes) and then OracleRecoveryAreaFull (warning, above 0.85 for 10 minutes), both for CDB19; they fire together on purpose. After the alerts the scenario asserts that the archiver is not stuck (destination 1 VALID, no unarchived online group), records the ratio of the receiver's series (that it was above 0.97 is what the delivered critical alert shows; a later dip does not fail the run) and whether the alert log and DBA_OUTSTANDING_ALERTS show Oracle's own warning (recorded, not asserted). While the fault is held a background watcher reads destination 1; when it is no longer VALID the watcher sets the original limit, again every WATCH_EVERY s until the database reads it, and the run fails at its end. The watcher does the same when this script is gone without a revert (SIGKILL). One that was killed is noticed at the revert, and the run fails.
# Guard: the shared pre-flight (pair healthy, receivers flowing), the guards of lib-recovery-area.sh (those of archiver-stuck: pair SYNCHRONIZED, fast-start failover condition Stuck Archiver NO and no Oracle error condition, destination 1 VALID, no unarchived online log, a numeric recovery area limit and usage, the Collector reporting the same limit and destination 1 of both databases VALID), the ratio below 0.85 before the change, the new limit at least 1 GiB and below the original, and, because what is free under the new limit is about 2 percent of it, no managed backup cron job within the run and no RMAN process on either VM (lib-backup.sh), and no guaranteed restore point on the primary (its flashback logs could not be deleted). The original limit and the usage are logged before anything is changed.
# Revert: as in archiver-stuck, from the shared exit trap (also on Ctrl-C and when the inject failed half way), idempotent: restore the limit (three attempts; nothing is read before it that could delay it), wait for ARCH if destination 1 is not VALID, one log switch with ARCHIVE LOG CURRENT, a late re-check, then end the watcher (left running for up to WATCH_CAP s when the limit is still not restored; it only ever sets the original value), the pair healthy without a gap. If this script and its watcher are both killed, the original value is in the log line, and the SPFILE still holds it. Flashback logs the database deleted do not come back: the flashback window of CDB19 can be shorter after a run.
# Not run yet: what the database deletes under this limit, how often the limit has to be set again and whether Oracle's own warning appears are not measured.
# shellcheck disable=SC1091,SC2016,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-recovery-area.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-backup.sh"

EXPECT=("OracleRecoveryAreaNearlyFull:$PRIMARY_SID" "OracleRecoveryAreaFull:$PRIMARY_SID")
# Seconds from the start of the injection, worst case: inject() about 570 (7 settings, each followed by up to 3 readings, about
# 27 s each with the remote calls: an assumption) plus the warning 710 (60 collection + 600 for + 15 evaluation interval + 30
# assumed query offset + 5 group_wait), together 1280; DETECT_DEADLINE leaves 170 s of margin. DETECT_TIMEOUT is per alert,
# from the start of its wait: the critical one needs 290 (60 + 180 + 15 + 30 + 5), the warning at most the 710.
# The warning is expected about 11 to 13 minutes after the limit is set.
DETECT_TIMEOUT=900
DETECT_DEADLINE=1450
HOLD_AFTER_DETECT=30

BAND_LOW=0.975
BAND_HIGH=0.992
STABLE_READINGS=3
READING_GAP=20
MAX_RESETS=6
WATCH_EVERY=15
WATCH_CAP=7200
# longest run assumed when looking for a backup cron job near the run (minutes): detection 1450 s, hold, and the waits of the revert
RUN_WINDOW=35
BK_NEAR_BEFORE=$RUN_WINDOW
# wait for the whole window to pass, as fsfo-failover.sh does
BK_WAIT_CLEAR=$(((BK_NEAR_BEFORE + BK_NEAR_AFTER + 1) * 60))

START_AT="" STABLE_AT="" RELEASE_AT="" WATCH_PID="" LEFT_VALID=false RESETS=0
TARGETS=() READINGS=() LOW_READINGS=()
FRA_STABLE="" FRA_DETECT="" FB_STABLE="" LAG_DURING=""
USAGE_BEFORE=null USAGE_DETECT=null USAGE_AFTER=null
SERIES_AT_ALERT=null RATIO_AT_ALERT=null OWN_LOG=null OWN_ALERTS_BEFORE=null OWN_ALERTS=null OWN_ALERTS_AFTER=null

# ratio_of "LIMIT USED RECLAIMABLE ...": (used - reclaimable) / limit; fails on anything else
ratio_of() { awk '{ if ($1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ && $1 > 0) { printf "%.4f\n", ($2 - $3) / $1; ok = 1 } } END { exit !ok }' <<<"$1"; }
in_band() { awk -v x="$1" -v a="$BAND_LOW" -v b="$BAND_HIGH" 'BEGIN{exit !(x >= a && x <= b)}'; }
# target_for USED RECLAIMABLE: the limit, a whole MiB, at which (used - reclaimable) / limit is at most 0.98 and just under it
target_for() { echo $(((($1 - $2) * 100 / 98 / MB + 1) * MB)); }
# lower_limit "LIMIT USED RECLAIMABLE ...": set the limit for that reading
lower_limit() {
  local u r
  read -r _ u r _ <<<"$1"
  TARGET=$(target_for "$u" "$r")
  { [ "$TARGET" -ge "$((u - r))" ] && [ "$TARGET" -ge "$MIN_TARGET" ] && [ "$TARGET" -lt "$ORIG_LIMIT" ]; } || { FAILS+=("the computed limit $TARGET ($u used - $r reclaimable) is below 1 GiB or not below the original $ORIG_LIMIT: not set"); return 1; }
  set_limit "$TARGET" || { FAILS+=("ALTER SYSTEM SET db_recovery_file_dest_size = $TARGET failed"); return 1; }
  TARGETS+=("$TARGET")
  log "DB_RECOVERY_FILE_DEST_SIZE set to $TARGET (SCOPE=MEMORY) for $u used, $r reclaimable; now $(limit_now)"
}

# note_low RATIO: a reading at or below the critical limit, with its time; it explains a late critical alert
note_low() { awk -v x="$1" 'BEGIN{exit !(x <= 0.97)}' && LOW_READINGS+=("{\"epoch\":$(date +%s),\"ratio\":$1}"); return 0; }

# watch_dest PARENT: read destination 1 every WATCH_EVERY s. On a status other than VALID, or when process PARENT is gone
# without having stopped it, set the original limit, again until the database reads it, for at most WATCH_CAP s. Status when
# it ends or is stopped with TERM: 0 VALID all along, 3 restored at the first attempt, 4 restored after failed ones, 5 the
# restore is not confirmed. Ctrl-C reaches the whole process group and must not end it: the revert does
watch_dest() {
  local s nap="" code=0 tries=1 end
  trap '' INT
  trap '[ -z "$nap" ] || kill "$nap" 2>/dev/null; exit "$code"' TERM
  while kill -0 "$1" 2>/dev/null; do
    sleep "$WATCH_EVERY" & nap=$!
    wait "$nap"
    s=$(dest1) || continue
    case $s in '' | 'VALID -') continue ;; esac
    code=5
    log "destination 1 of $PRIMARY_SID left VALID: '$s'; restoring the limit"
    break
  done
  [ "$code" = 5 ] || log "the scenario is gone and has not stopped its watcher; restoring the limit"
  code=5
  end=$(($(date +%s) + WATCH_CAP))
  until restore_limit; limit_restored; do
    [ "$(date +%s)" -lt "$end" ] || { log "the watcher gives up after $WATCH_CAP s: set DB_RECOVERY_FILE_DEST_SIZE of $PRIMARY_SID to $ORIG_LIMIT by hand"; return 5; }
    tries=$((tries + 1))
    log "the limit of $PRIMARY_SID is not restored; attempt $tries in $WATCH_EVERY s"
    sleep "$WATCH_EVERY" & nap=$!
    wait "$nap"
  done
  log "the watcher restored the limit of $PRIMARY_SID at attempt $tries"
  [ "$tries" = 1 ] && return 3
  return 4
}
start_watch() { watch_dest "$$" & WATCH_PID=$!; }
left_valid() {
  [ "$LEFT_VALID" = true ] || FAILS+=("destination 1 of $PRIMARY_SID left VALID $1")
  LEFT_VALID=true
}
stop_watch() {
  local st
  [ -n "$WATCH_PID" ] || return 0
  kill "$WATCH_PID" 2>/dev/null
  wait "$WATCH_PID"
  st=$?
  WATCH_PID=""
  case $st in
    0) ;;
    3) left_valid "during the hold; the watcher restored the limit at once (see the log lines)" ;;
    4) left_valid "during the hold; the watcher restored the limit only after failed attempts (see the log lines)" ;;
    5) left_valid "during the hold; the watcher had not confirmed its restore when it was stopped (see the log lines)" ;;
    *) FAILS+=("the watcher of destination 1 ended unexpectedly (status $st): destination 1 was not watched for part of the hold") ;;
  esac
}

# what Oracle itself says (recorded, not asserted): the lines of the alert log since the injection and the outstanding alerts
own_log() {
  rn "$PRIMARY_HOST" tail -n "+$((ALERT_LINES0 + 1))" "$ALERT_LOG" | awk '/ORA-19815|db_recovery_file_dest_size of/' \
    | jq -R -s -c 'split("\n") | map(select(length > 0)) | {lines: length, first: (.[0:3] | map(.[0:200]))}'
}
own_alerts() {
  ora_sql "$PRIMARY_SID" <<<"SELECT TO_CHAR(creation_time, 'YYYY-MM-DD HH24:MI:SS') || ' level ' || message_level || ' ' || object_type || ': ' || reason FROM dba_outstanding_alerts WHERE object_type = 'RECOVERY AREA' OR reason LIKE '%db_recovery_file_dest%';" \
    | jq -R -s -c 'split("\n") | map(select(length > 0))'
}
# usage_by_type: "TYPE percent_used percent_reclaimable" of V$RECOVERY_AREA_USAGE, the types in use
usage_by_type() {
  ora_sql "$PRIMARY_SID" <<<"SELECT REPLACE(file_type, ' ', '_') || ' ' || percent_space_used || ' ' || percent_space_reclaimable FROM v\$recovery_area_usage WHERE percent_space_used > 0;" \
    | jq -R -s -c 'split("\n") | map(select(length > 0))'
}
none_unarchived() { [ "$(unarchived)" = 0 ]; }
guaranteed_points() { ora_sql "$PRIMARY_SID" <<<"SELECT COUNT(*) FROM v\$restore_point WHERE guarantee_flashback_database = 'YES';" | tr -d '[:space:]'; }

# pre-flight of this scenario on top of the adapter's
eval "$(declare -f lab_precondition | sed '1s/^lab_precondition/base_pre/')"
lab_precondition() {
  local h rc ratio points
  # first, so that every state read below is from the start of the run
  wait_cron_clear || { PRE_ERR=${PRE_ERR:-"a managed backup cron job fires within ${BK_NEAR_BEFORE} minutes before to ${BK_NEAR_AFTER} after now (VM clock) after ${BK_WAIT_CLEAR}s of waiting"}; return 1; }
  wait_until "$SETTLE_TIMEOUT" "only Watchdog active in Alertmanager" am_clean || { PRE_ERR="Alertmanager not clean after the backup window: $(am_active | tr '\n' ' ')"; return 1; }
  base_pre || return 1
  for h in "$PRIMARY_HOST" "$STANDBY_HOST"; do
    rman_running "$h"; rc=$?
    [ "$rc" = 1 ] || { PRE_ERR="an RMAN process (rman or rman-backup.sh) runs on $h (or the host cannot be read: status $rc)"; return 1; }
  done
  fra_pre_state || return 1
  points=$(guaranteed_points) || points=""
  [ "$points" = 0 ] || { PRE_ERR="guaranteed restore points on $PRIMARY_SID: '${points:-unreadable}', not 0 (their flashback logs cannot be deleted, so the lowered limit could stop the archiver)"; return 1; }
  ratio=$(ratio_of "$FRA_BEFORE") || { PRE_ERR="cannot compute the ratio of '$FRA_BEFORE'"; return 1; }
  awk -v x="$ratio" 'BEGIN{exit !(x < 0.85)}' || { PRE_ERR="(used - reclaimable) / limit of $PRIMARY_SID is already $ratio, not below 0.85"; return 1; }
  TARGET=$(target_for "$USED0" "$RECL0")
  { [ "$TARGET" -ge "$MIN_TARGET" ] && [ "$TARGET" -lt "$ORIG_LIMIT" ]; } || { PRE_ERR="the computed limit $TARGET ($USED0 used - $RECL0 reclaimable) is below 1 GiB or not below the limit $ORIG_LIMIT"; return 1; }
  fra_pre_series || return 1
  LAG_BEFORE=$(lag_pair)
  log "ORIGINAL DB_RECOVERY_FILE_DEST_SIZE $ORIG_LIMIT; recovery area (limit used reclaimable files) $FRA_BEFORE, ratio $ratio; flashback logs (files bytes) $FB_BEFORE, flashback $FBON_BEFORE; first limit to set about $TARGET; lag before (transport apply) $LAG_BEFORE"
}

inject() {
  local s snap ratio good=0
  TRIED=1
  ALERT_LINES0=$(rn "$PRIMARY_HOST" wc -l "$ALERT_LOG" | awk '{print $1}')
  [[ $ALERT_LINES0 =~ ^[0-9]+$ ]] || { FAILS+=("cannot count the lines of the alert log $ALERT_LOG"); return 1; }
  USAGE_BEFORE=$(usage_by_type) || USAGE_BEFORE=null
  OWN_ALERTS_BEFORE=$(own_alerts) || OWN_ALERTS_BEFORE=null
  snap=$(fra_snap)
  ratio_of "$snap" >/dev/null || { FAILS+=("cannot read the recovery area: '$snap'"); return 1; }
  START_AT=$(date +%s)
  # the fault starts here, not with the reads above: run_scenario counts the time to detect from T_INJECT
  T_INJECT=$(now_ts)
  lower_limit "$snap" || return 1
  while :; do
    s=$(dest1) || { FAILS+=("cannot read destination 1 while the limit is lowered"); return 1; }
    [ "$s" = 'VALID -' ] || { left_valid "while the limit was being set: '$s'"; return 1; }
    snap=$(fra_snap)
    ratio=$(ratio_of "$snap") || { FAILS+=("cannot read the recovery area: '$snap'"); return 1; }
    READINGS+=("$ratio")
    note_low "$ratio"
    log "recovery area (limit used reclaimable files) $snap, ratio $ratio"
    if in_band "$ratio"; then
      good=$((good + 1))
      [ "$good" -lt "$STABLE_READINGS" ] || break
    else
      [ "$RESETS" -lt "$MAX_RESETS" ] || { FAILS+=("(used - reclaimable) / limit did not stay between $BAND_LOW and $BAND_HIGH after $MAX_RESETS new settings, readings: ${READINGS[*]}"); return 1; }
      RESETS=$((RESETS + 1))
      good=0
      lower_limit "$snap" || return 1
    fi
    sleep "$READING_GAP"
  done
  STABLE_AT=$(date +%s)
  FRA_STABLE=$snap
  FB_STABLE=$(fb_snap)
  start_watch
}

after_detect() {
  local rc=0 s l u r
  s=$(dest1) || s=unreadable
  [ "$s" = 'VALID -' ] || { left_valid "after the alerts: '$s'"; rc=1; }
  wait_until 60 "no unarchived online group" none_unarchived || { FAILS+=("an online group of $PRIMARY_SID waits for archiving after the alerts: $(unarchived)"); rc=1; }
  # the series the rules read
  l=$(vm_ra limit "$PRIMARY_SID"); u=$(vm_ra usage "$PRIMARY_SID"); r=$(vm_ra reclaimable "$PRIMARY_SID")
  SERIES_AT_ALERT=$(jq -n -c --arg l "${l:-}" --arg u "${u:-}" --arg r "${r:-}" '{limit: ($l | tonumber? // null), usage: ($u | tonumber? // null), reclaimable: ($r | tonumber? // null)}')
  RATIO_AT_ALERT=$(ratio_of "${l:-x} ${u:-x} ${r:-x}") || RATIO_AT_ALERT=null
  log "recovery area series at the alerts: $SERIES_AT_ALERT, (usage - reclaimable) / limit = $RATIO_AT_ALERT"
  [ "$l" = "$TARGET" ] || { FAILS+=("the receiver reports limit '${l:-none}' after the alerts, not $TARGET"); rc=1; }
  # the delivered critical alert is what shows the series above 0.97 for its hold: a later dip is recorded, not a failure
  if [ "$RATIO_AT_ALERT" = null ]; then FAILS+=("cannot compute (usage - reclaimable) / limit of the series after the alerts: $SERIES_AT_ALERT"); rc=1
  else note_low "$RATIO_AT_ALERT"; fi
  FRA_DETECT=$(fra_snap)
  USAGE_DETECT=$(usage_by_type) || USAGE_DETECT=null
  OWN_LOG=$(own_log) || OWN_LOG=null
  OWN_ALERTS=$(own_alerts) || OWN_ALERTS=null
  log "Oracle's own warning (recorded, not asserted): alert log $OWN_LOG; DBA_OUTSTANDING_ALERTS $OWN_ALERTS"
  LAG_DURING=$(lag_pair)
  return "$rc"
}

revert() {
  local rc=0 s fd
  [ -n "$TRIED" ] || return 0
  RELEASE_AT=$(date +%s)
  # destination 1 is read beside the restore, not before it: a hung read does not delay the restore
  exec {fd}< <(dest1)
  fra_restore || rc=1
  resume_archiver || rc=1
  fra_switch_after || rc=1
  # a setting cut short by Ctrl-C may still be running remotely: look again after a pause
  sleep 10
  if ! limit_restored; then
    log "limit not as expected after the first pass (an interrupted step finished late, or a step failed): restoring again"
    fra_restore_again || rc=1
    resume_archiver || rc=1
  fi
  # the watcher only ever sets the original limit, so it cannot undo the restore. With the limit still not back it is
  # left running: it restores once this script is gone
  if limit_restored; then stop_watch
  elif [ -n "$WATCH_PID" ]; then log "the limit of $PRIMARY_SID is not restored: the watcher (PID $WATCH_PID) is left running"; fi
  s=$(cat <&"$fd")
  exec {fd}<&-
  case $s in '' | 'VALID -') ;; *) left_valid "at the release: '$s'" ;; esac
  fra_record_after || rc=1
  USAGE_AFTER=$(usage_by_type) || USAGE_AFTER=null
  OWN_ALERTS_AFTER=$(own_alerts) || OWN_ALERTS_AFTER=null
  log "restored: limit $(limit_now), recovery area $FRA_AFTER, flashback logs $FB_AFTER, flashback $FBON_AFTER"
  fra_pair_after || rc=1
  return "$rc"
}

extra_checks() {
  local a=$START_AT b=$RELEASE_AT lim use rec hb hbs err
  [ -n "$a" ] && [ -n "$b" ] || return 0
  lim=$(series_max "oracledb.recovery_area.limit{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b") || lim=null
  use=$(series_max "oracledb.recovery_area.usage{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b") || use=null
  rec=$(series_max "oracledb.recovery_area.reclaimable{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b") || rec=null
  hb=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 15) || hb=null
  hbs=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$STANDBY_SID\"}" "$a" "$b" 15) || hbs=null
  err=$(collector_errors "$a" "$b") || err=null
  EXTRA_JSON=$(jq -n -c --argjson a "$a" --argjson k "${STABLE_AT:-null}" --argjson b "$b" --argjson rs "${RESTORED_AT:-null}" \
    --argjson orig "$ORIG_LIMIT" --argjson targets "$(printf '%s\n' "${TARGETS[@]}" | jq -s -c .)" --argjson readings "$(printf '%s\n' "${READINGS[@]}" | jq -s -c .)" --argjson resets "$RESETS" \
    --argjson low "$(printf '%s\n' "${LOW_READINGS[@]}" | jq -s -c .)" \
    --argjson lim "${lim:-null}" --argjson use "${use:-null}" --argjson rec "${rec:-null}" --argjson sa "${SERIES_AT_ALERT:-null}" --argjson ratio "${RATIO_AT_ALERT:-null}" \
    --argjson ub "${USAGE_BEFORE:-null}" --argjson ud "${USAGE_DETECT:-null}" --argjson ua "${USAGE_AFTER:-null}" \
    --argjson olog "${OWN_LOG:-null}" --argjson ob "${OWN_ALERTS_BEFORE:-null}" --argjson od "${OWN_ALERTS:-null}" --argjson oa "${OWN_ALERTS_AFTER:-null}" \
    --argjson codes "${ALERT_CODES_AFTER:-null}" --argjson left "$LEFT_VALID" --argjson manual "$MANUAL_ARCH" \
    --argjson hb "${hb:-null}" --argjson hbs "${hbs:-null}" --argjson err "${err:-null}" \
    --arg fra0 "$FRA_BEFORE" --arg fra1 "$FRA_STABLE" --arg fra2 "$FRA_DETECT" --arg fra3 "$FRA_AFTER" --arg fb0 "$FB_BEFORE" --arg fb1 "$FB_STABLE" --arg fb2 "$FB_AFTER" \
    --arg fbon0 "$FBON_BEFORE" --arg fbon1 "$FBON_AFTER" --arg swa "$SWITCH_AFTER" --arg gap "$GAP_AFTER" --arg l0 "$LAG_BEFORE" --arg l1 "$LAG_DURING" --arg l2 "$LAG_AFTER" \
    '{original_limit_bytes: $orig, limits_set_bytes: $targets, new_settings: $resets, ratio_readings: $readings, readings_at_or_below_0_97: $low, start_epoch: $a, stable_epoch: $k, release_epoch: $b, restored_epoch: $rs, limit_lowered_s: ($b - $a),
      recovery_area_limit_used_reclaimable_files: {before: $fra0, stable: $fra1, at_alert: $fra2, after_restore: $fra3},
      usage_by_type_used_reclaimable_percent: {before: $ub, at_alert: $ud, after_restore: $ua},
      flashback_logs_files_bytes: {before: $fb0, stable: $fb1, after_restore: $fb2}, flashback_on: {before: $fbon0, after: $fbon1},
      oracle_recovery_area: {limit_hold: $lim, usage_hold: $use, reclaimable_hold: $rec, at_alert: $sa, ratio_at_alert: $ratio},
      oracle_own_warning: {alert_log_at_alert: $olog, outstanding_alerts: {before: $ob, at_alert: $od, after_restore: $oa}, alert_log_codes_after_restore: $codes},
      dest1_left_valid: $left, arch_needed_archive_log_all: $manual, log_switch_after_restore: $swa, standby_gap_logs_after: $gap,
      heartbeat_primary: $hb, heartbeat_standby: $hbs, collector_log: $err,
      lag_transport_apply_s: {before: $l0, during: $l1, after_restore: $l2}}')
  log "extra: $EXTRA_JSON"
}
run_scenario recovery-area-full
