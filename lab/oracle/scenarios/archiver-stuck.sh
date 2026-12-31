#!/usr/bin/env bash
# Scenario archiver-stuck: the archiver of the CDB19 primary on ora-au-lab cannot write to the local archive destination because the recovery area limit is lowered below what the area holds. The scenario reads DB_RECOVERY_FILE_DEST_SIZE and the space used in the recovery area (V$RECOVERY_FILE_DEST), the bytes of flashback logs (V$FLASHBACK_DATABASE_LOGFILE), and sets DB_RECOVERY_FILE_DEST_SIZE with ALTER SYSTEM ... SCOPE=MEMORY (never the SPFILE, so an instance restart returns the original value) to TARGET = 90% of (space used - reclaimable space - bytes of flashback logs), all three read before the change (V$RECOVERY_FILE_DEST SPACE_USED and SPACE_RECLAIMABLE, V$FLASHBACK_DATABASE_LOGFILE BYTES). Oracle deletes reclaimable files (archived logs that are applied and backed up, flashback logs past retention) when it needs room (unverified: from memory, not read in the documentation; the trials saw nothing deleted with TARGET below that bound), so TARGET must be below what cannot be reclaimed: the pre-flight asserts TARGET < space used - reclaimable space, and at least 1 GiB. Flashback logs are subtracted as well because Oracle may delete them under space pressure even inside the retention target (assumption, not read in the documentation by this scenario); the reclaimable flashback logs are then subtracted twice, which only lowers TARGET. Whether anything was deleted is recorded as the space used, the reclaimable space and the flashback log count and bytes before, during and after. Then one session in the transient systemd unit UNIT on ora-au-lab runs ALTER SYSTEM SWITCH LOGFILE a few times (no redo is needed: an empty log switch archives a few MB, and no table, user or other object is created, which differs from the blocking-session shape on purpose). The first switch makes ARCH try to archive the log that was current and fail with ORA-19809/ORA-19804 (V$ARCHIVE_DEST for destination 1 goes to ERROR, ORA-00257 for non-SYSDBA logins); after all three online groups are unarchived the next switch waits (the kept record shows the third switch waiting in `switch logfile command`); sessions that commit are expected to hang (not tested), sessions that only read do not (a SYSDBA SELECT, dgmgrl and the Collector heartbeat were recorded working).
# Expectation, derived from packs/oracledb-dg/rules.yml and queries.yaml: the sql_query receiver on the primary (C##OBENHUB_DG as SYSDG, 15 s) reports oracledb.archive_dest.valid for every non-INACTIVE destination of V$ARCHIVE_DEST_STATUS that is not TYPE UNKNOWN, the local destination 1 included (it was left out before this scenario); when the archiver cannot write, destination 1 reads ERROR (ORA-19809) and its series is 0 with the status label ERROR. OracleRedoDestinationInvalid fires for CDB19 once that value has been 0 for 1 minute (rule hold), so the alert is about 2 minutes old when delivered, after Alertmanager's grouping; the run reads the delivered notification and requires destination 1 in it (the remote destination 2 would fire the same alert name). The recovery area side is the same fault: oracledb.recovery_area.* (packs/oracledb-backup/queries.yaml, 60 s) shows (usage - reclaimable) / limit above 1, and OracleRecoveryAreaFull would fire after its 10 minute hold; the run ends long before that, so the alert is on the allow list (a known consequence of this fault, not waited for) and the record says whether it was delivered. OracleRecoveryAreaNearlyFull holds 3 minutes, which a long run reaches, and is on the list too. Any other alert is reported as unexpected. Before the alert is waited for, the scenario reads V$ARCHIVE_DEST for the effect (status ERROR with an ORA code, unarchived online groups) and the alert log (ORA-19809 or ORA-19804 or ORA-00257 since the injection); after the alert it checks the receiver's series for destination 1 and the recovery area limit series (the 60 s receiver must show the lowered limit). OracleRedoArchivalRequired (ADR 0010 group 8, packs/oracledb-dg/log-rules.yml) is also expected: once all three online groups wait for the archiver LGWR writes "Cannot allocate log, archival required" to the alert log (10 such entries in the 2026-12-01 run); the log alert stays active until 15 minutes after the last entry, so RESOLVE_TIMEOUT is 20 minutes and SETTLE_TIMEOUT 18.
# Guard: besides the shared pre-flight (pair healthy, receivers flowing) the run refuses to start unless CDB19 is the PRIMARY (pre-flight), the broker reports the pair SYNCHRONIZED, the health condition Stuck Archiver of fast-start failover is NO and no Oracle error condition is configured (a stuck archiver would otherwise be a failover trigger; the scenario never touches the condition), destination 1 is VALID with no unarchived online log, the recovery area is configured with a numeric limit and usage, the limit and TARGET are sane (TARGET above 1 GiB and below the limit), the unit does not exist, and the Collector already reports the limit series of CDB19 with the value the database reads and oracledb.archive_dest.valid of destination 1 as VALID (1) for both databases (the query of packs/oracledb-dg is deployed: lab:oracle:collector). The original value and the usage are logged before anything is changed. After the revert the pair is checked healthy and the lag at three points is recorded.
# Revert: from the shared exit trap (also on Ctrl-C and when the inject failed half way), idempotent, three attempts each: stop the unit, then ALTER SYSTEM SET DB_RECOVERY_FILE_DEST_SIZE back to the saved original (SCOPE=MEMORY) and wait until the parameter reads it, then wait for ARCH to resume by itself (destination 1 VALID and every non-current online group archived); when it has not after ARCH_WAIT seconds ALTER SYSTEM ARCHIVE LOG ALL is run and the run records that it was needed; then one log switch with ARCHIVE LOG CURRENT, a late re-check after a pause for a step that finished late, and the pair healthy (lag, no gap). If the restore fails the limit stays at TARGET and the failure reason names the saved original; nothing is ever deleted by hand from the recovery area. If this script is killed (SIGKILL) the original value is in its log line, and the SPFILE still holds it.
# shellcheck disable=SC1091,SC2016,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-recovery-area.sh"

EXPECT=("OracleRedoDestinationInvalid:$PRIMARY_SID" "OracleRedoArchivalRequired:$PRIMARY_SID" "OracleRedoNoArchivedGroup:$PRIMARY_SID")
# the recovery area alert needs 10 minutes of the same fault; the run is over long before
# OracleLongActiveCall: the log switcher session of this scenario stays ACTIVE about 150 s (stuck_epoch to release_epoch of the suite row) in a non-Idle wait, above the 60 s / 180 s lab limits (ADR 0010 group 7); reasoning from that row, not run again: unverified
# OracleRedoNoArchivedGroup (ADR 0010 group 8b): once the non-current groups are unarchived oracledb.redo_log.archived.count is 0; expected here; trial 2026-12-05: fired 169 s after the injection, stable, resolved 80 s after the revert
# OracleRedoArchivalRequired is a LogsQL rule over the last 15 minutes: it stays active until 15 minutes after the last entry, which the scenario writes while the archiver is stuck, so the settle after the revert has to outlast that window (default 300 s would leave the alert active in the next scenario's pre-flight); 18 minutes = 15 plus the 1 minute rule interval plus margin
SETTLE_TIMEOUT=1080
# the resolve wait comes first and needs the 15 minute window too
RESOLVE_TIMEOUT=1200
# OracleRecoveryAreaNearlyFull (the same ratio above 0.97, 3 minutes): (usage - reclaimable) / limit is above 1 during the
# fault (ratio_at_alert 1.28 to 1.77 in the records of runs.jsonl) and the limit stayed lowered 142 to 239 s (limit_lowered_s,
# median 181 s, 47 records up to 2026-12-25). The receiver collects every 60 s, so the rule sees the fault for 2 to 4
# collections, and a 3 minute hold needs a fourth at 60 s (vmalert-tool: three do not fire, four do). Allowed, not expected:
# a long run can deliver it, a short one cannot.
ALLOW=("OracleRecoveryAreaFull:$PRIMARY_SID" "OracleRecoveryAreaNearlyFull:$PRIMARY_SID" "OracleLongActiveCall:$PRIMARY_SID")
DETECT_TIMEOUT=420
DETECT_DEADLINE=420
HOLD_AFTER_DETECT=30

UNIT=obenhub-archiver-stuck
SWITCHES=6
UNIT_CAP=1500

UNIT_TRIED="" START_AT="" STUCK_AT="" RELEASE_AT="" ARCH_OK_AT=""
ORA_HOME="" BASE=""
FRA_STUCK="" FRA_DETECT="" FB_STUCK=""
STUCK_ROW="" STUCK_ROW2="" STUCK_EVENT=""
SERIES_AT_ALERT=null RATIO_AT_ALERT=null
DEST1_SERIES="" DEST1_VIEW="" ALERT_DEST="" AREA_FULL=""
PROBE_SELECT="" PROBE_MON="" PROBE_DG="" PROBE_SWITCH=""
LAG_DURING=""

# the switch loop, run as oracle inside the unit (env: ORACLE_*, N); its output goes to the journal of the unit. The
# switch that cannot get a free group waits, which is the stuck LGWR; the unit is stopped by the revert
read -r -d '' SWITCHER <<'SWITCH_EOF'
for i in $(seq 1 "$N"); do
  printf 'whenever sqlerror continue\nalter system switch logfile;\nexit\n' | sqlplus -s -L '/ as sysdba' 2>&1
  echo "switch $i returned epoch=$(date +%s)"
  sleep 2
done
echo "switch loop ended epoch=$(date +%s)"
SWITCH_EOF

unit_state() { rn "$PRIMARY_HOST" systemctl show -p ActiveState --value "$UNIT"; }
unit_load() { rn "$PRIMARY_HOST" systemctl show -p LoadState --value "$UNIT"; }
unit_down() { case $(unit_state) in inactive | failed) true ;; *) false ;; esac; }
stop_unit() { rn "$PRIMARY_HOST" systemctl stop "$UNIT" >/dev/null 2>&1; unit_down; }
unit_log() { rn "$PRIMARY_HOST" journalctl -u "$UNIT" --since "@$START_AT" -o cat --no-pager 2>/dev/null; }

# switch_event: the wait event of a user session in a log file switch wait or in the switch logfile command (the event the first trial of 2026-11-15 saw on the third switch), spaces as underscores
switch_event() {
  ora_sql "$PRIMARY_SID" <<<"SELECT NVL(MAX(REPLACE(event, ' ', '_')), '-') FROM v\$session WHERE type = 'USER' AND (event LIKE 'log file switch%' OR event = 'switch logfile command');" | tr -d '[:space:]'
}
# stuck_now: "<dest1 status> <error> <unarchived groups> <switch wait event>"
stuck_now() { local d u e; d=$(dest1) && u=$(unarchived) && e=$(switch_event) && printf '%s %s %s\n' "$d" "$u" "$e"; }
# what resume_archiver (lib-recovery-area.sh) says when the archiver does not resume
arch_state() { stuck_now; }
# stuck_seen: destination 1 is not VALID, its error is an ORA code, and at least one online group is unarchived
stuck_seen() {
  local r; r=$(stuck_now) || return 1
  grep -q -E '^ERROR ORA-' <<<"$r" || return 1
  [ "$(awk '{print $3}' <<<"$r")" -ge 1 ] 2>/dev/null || return 1
  STUCK_ROW=$r
}
# bounded probes: what still works while the archiver is stuck (recorded, not asserted)
probe() { ( REMOTE_TIMEOUT=45; "$@" ) 2>/dev/null; }
probe_select() { probe ora_sql "$PRIMARY_SID" <<<"SELECT 'select-ok' FROM dual;" | tr -d '[:space:]'; }
probe_dg() { probe dg "$PRIMARY_SID" 'show configuration' | grep -E -o '^(SUCCESS|WARNING|ERROR)' | head -n1; }

series_first_positive() {
  curl -fsS "$VM/api/v1/export" --data-urlencode "match[]=$1" --data-urlencode "start=$2" --data-urlencode "end=$3" \
    | jq -s -c '[.[] | [.timestamps, .values] | transpose[] | select(.[1] > 0) | {epoch: (.[0] / 1000 | floor), value: .[1]}] | sort_by(.epoch) | .[0] // null'
}
# alert_starts_at: startsAt of the first firing notification of the expected alert, from VictoriaLogs
alert_starts_at() {
  vl "_time:>$T_INJECT status:=firing commonLabels.alertname:=OracleRedoDestinationInvalid commonLabels.service_instance_id:=$PRIMARY_SID | sort by (_time) | limit 1 | fields alerts" \
    | jq -r '.alerts | fromjson | .[0].startsAt' | head -n1
}
# alert_dest_id: the oracledb.archive_dest.id label (Alertmanager notifications carry it as oracledb_archive_dest_id) inside the first delivered firing notification of the expected alert
alert_dest_id() {
  vl "_time:>$T_INJECT status:=firing commonLabels.alertname:=OracleRedoDestinationInvalid commonLabels.service_instance_id:=$PRIMARY_SID | sort by (_time) | limit 1 | fields alerts" \
    | jq -r '.alerts | fromjson | [.[].labels.oracledb_archive_dest_id] | unique | join(",")' | head -n1
}
# dest1_view: V$ARCHIVE_DEST_STATUS (the view the receiver reads) for destination 1, "type status"
dest1_view() { ora_sql "$PRIMARY_SID" <<<'SELECT type || CHR(32) || status FROM v$archive_dest_status WHERE dest_id = 1;' | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//'; }
# area_full_delivered: first delivery of OracleRecoveryAreaFull for the primary since the injection, empty when none
area_full_delivered() { first_record firing OracleRecoveryAreaFull "$PRIMARY_SID" "$T_INJECT"; }
# pre-flight of this scenario on top of the adapter's
eval "$(declare -f lab_precondition | sed '1s/^lab_precondition/base_pre/')"
lab_precondition() {
  local s
  base_pre || return 1
  fra_pre_state || return 1
  BASE=$((USED0 - RECL0 - FB0))
  TARGET=$((BASE * 9 / 10 / MB * MB))
  { [ "$TARGET" -ge "$MIN_TARGET" ] && [ "$TARGET" -lt "$((USED0 - RECL0))" ] && [ "$TARGET" -lt "$ORIG_LIMIT" ]; } || { PRE_ERR="the computed limit $TARGET (90% of $BASE = $USED0 used - $RECL0 reclaimable - $FB0 flashback log bytes) is below 1 GiB, or not below the non-reclaimable usage $((USED0 - RECL0)) or the limit $ORIG_LIMIT"; return 1; }
  s=$(unit_load)
  [ -n "$s" ] || { PRE_ERR="cannot read the state of the unit $UNIT on $PRIMARY_HOST (ssh or systemctl failed)"; return 1; }
  [ "$s" = not-found ] || { PRE_ERR="the unit $UNIT already exists on $PRIMARY_HOST (load state $s; stop it first)"; return 1; }
  ORA_HOME=$(rn "$PRIMARY_HOST" awk -F: -v s="$PRIMARY_SID" '$1==s {print $2}' /etc/oratab)
  [[ $ORA_HOME =~ ^/[A-Za-z0-9_/.-]+$ ]] || { PRE_ERR="cannot read ORACLE_HOME of $PRIMARY_SID from /etc/oratab"; return 1; }
  fra_pre_series || return 1
  LAG_BEFORE=$(lag_pair)
  log "ORIGINAL DB_RECOVERY_FILE_DEST_SIZE $ORIG_LIMIT; recovery area (limit used reclaimable files) $FRA_BEFORE; flashback logs (files bytes) $FB_BEFORE, flashback $FBON_BEFORE; target $TARGET; ORACLE_HOME $ORA_HOME; lag before (transport apply) $LAG_BEFORE"
}

inject() {
  TRIED=1
  ALERT_LINES0=$(rn "$PRIMARY_HOST" wc -l "$ALERT_LOG" | awk '{print $1}')
  [[ $ALERT_LINES0 =~ ^[0-9]+$ ]] || { FAILS+=("cannot count the lines of the alert log $ALERT_LOG"); return 1; }
  set_limit "$TARGET" || { FAILS+=("ALTER SYSTEM SET db_recovery_file_dest_size = $TARGET failed"); return 1; }
  log "DB_RECOVERY_FILE_DEST_SIZE set to $TARGET (SCOPE=MEMORY); now $(limit_now)"
  UNIT_TRIED=1
  START_AT=$(date +%s)
  rn "$PRIMARY_HOST" systemd-run --unit="$UNIT" --collect --quiet --uid=oracle \
    --property=MemoryMax=1G --property=TasksMax=100 --property=CPUWeight=20 --property=RuntimeMaxSec="$UNIT_CAP" \
    --setenv=ORACLE_SID="$PRIMARY_SID" --setenv=ORACLE_HOME="$ORA_HOME" --setenv=PATH="$ORA_HOME/bin:/usr/bin:/bin" --setenv=N="$SWITCHES" \
    bash -c "$SWITCHER" || { FAILS+=("systemd-run of the switch unit failed"); return 1; }
  if ! wait_until 240 "the archiver stuck (destination 1 in ERROR, unarchived online groups)" stuck_seen; then
    FAILS+=("the archiver did not get stuck within 240 s: destination 1 '$(dest1)', unarchived $(unarchived); unit journal: $(unit_log | tail -n 6 | tr '\n' '|')")
    return 1
  fi
  STUCK_AT=$(date +%s)
  STUCK_EVENT=$(switch_event)
  FRA_STUCK=$(fra_snap); FB_STUCK=$(fb_snap)
  log "stuck: destination 1 / error / unarchived groups / switch wait: $STUCK_ROW; recovery area $FRA_STUCK; flashback logs $FB_STUCK"
  return 0
}
after_detect() {
  local rc=0 s u l r
  STUCK_ROW2=$(stuck_now) || STUCK_ROW2=""
  log "after the alert: $STUCK_ROW2"
  grep -q -E '^ERROR ORA-' <<<"$STUCK_ROW2" || { FAILS+=("after the alert destination 1 is not in ERROR: '$STUCK_ROW2'"); rc=1; }
  FRA_DETECT=$(fra_snap)
  ALERT_CODES=$(alert_codes) || ALERT_CODES=null
  jq -e 'has("ORA-19809") or has("ORA-19804") or has("ORA-00257")' >/dev/null <<<"${ALERT_CODES:-null}" || { FAILS+=("the alert log shows no ORA-19809, ORA-19804 or ORA-00257 since the injection: $ALERT_CODES"); rc=1; }
  # the series the rule reads (an instant query ignores the newest 30 s by default, see blocking-session.sh)
  l=$(vm_ra limit "$PRIMARY_SID"); u=$(vm_ra usage "$PRIMARY_SID"); r=$(vm_ra reclaimable "$PRIMARY_SID")
  SERIES_AT_ALERT=$(jq -n -c --arg l "${l:-}" --arg u "${u:-}" --arg r "${r:-}" '{limit: ($l | tonumber? // null), usage: ($u | tonumber? // null), reclaimable: ($r | tonumber? // null)}')
  if [ -n "$l" ] && [ -n "$u" ] && [ -n "$r" ]; then
    RATIO_AT_ALERT=$(awk -v l="$l" -v u="$u" -v r="$r" 'BEGIN{ if (l > 0) printf "%.3f", (u - r) / l; else print "null" }')
  else
    RATIO_AT_ALERT=null
  fi
  log "recovery area series at the alert: $SERIES_AT_ALERT, (usage - reclaimable) / limit = $RATIO_AT_ALERT"
  [ "$l" = "$TARGET" ] || { FAILS+=("the receiver reports limit '${l:-none}' after the alert, not $TARGET"); rc=1; }
  awk -v x="$RATIO_AT_ALERT" 'BEGIN{exit !(x != "null" && x > 0.85)}' || { FAILS+=("(usage - reclaimable) / limit is '$RATIO_AT_ALERT' after the alert, not above 0.85"); rc=1; }
  ALERT_DEST=$(alert_dest_id) || ALERT_DEST=""
  DEST1_VIEW=$(dest1_view) || DEST1_VIEW=""
  DEST1_SERIES=$(dest1_series "$PRIMARY_SID") || DEST1_SERIES=""
  log "delivered alert names destination id '${ALERT_DEST:-none}'; V\$ARCHIVE_DEST_STATUS destination 1: '$DEST1_VIEW'; receiver series (status=value): '$DEST1_SERIES'"
  [ "$ALERT_DEST" = 1 ] || { FAILS+=("the delivered OracleRedoDestinationInvalid names destination '${ALERT_DEST:-none}', not the local destination 1"); rc=1; }
  grep -q '^LOCAL ERROR$' <<<"$DEST1_VIEW" || { FAILS+=("V\$ARCHIVE_DEST_STATUS destination 1 reads '$DEST1_VIEW', not LOCAL ERROR"); rc=1; }
  grep -q 'ERROR=0' <<<"$DEST1_SERIES" || { FAILS+=("the receiver has no ERROR=0 series for destination 1 of $PRIMARY_SID: '$DEST1_SERIES'"); rc=1; }
  # what works while the archiver is stuck (recorded, not asserted)
  PROBE_SELECT=$(probe_select); PROBE_DG=$(probe_dg)
  pw_ok && PROBE_MON=$(probe mon_login full) || PROBE_MON=""
  PROBE_SWITCH=$(unit_log | grep -c 'returned epoch=' || true)
  log "probes while stuck: sysdba select '${PROBE_SELECT:-none}', dgmgrl show configuration '${PROBE_DG:-none}', fresh $MON_USER login '${PROBE_MON:-not run}', switches returned $PROBE_SWITCH of $SWITCHES"
  LAG_DURING=$(lag_pair)
  return "$rc"
}
revert() {
  local rc=0
  [ -n "$TRIED" ] || return 0
  RELEASE_AT=$(date +%s)
  # the switch unit first (it may hold a session that waits for archiving), then the limit; a failed step is recorded and the rest still runs
  retry stop_unit || { FAILS+=("systemctl stop $UNIT failed three times: the unit ends by itself $UNIT_CAP s after its start"); rc=1; }
  fra_restore || rc=1
  resume_archiver || rc=1
  ARCH_OK_AT=$(date +%s)
  log "archiver step done ${ARCH_OK_AT} (restore at ${RESTORED_AT:-none}): $(stuck_now)"
  fra_switch_after || rc=1
  # a restore or a unit start cut short by Ctrl-C may still be running remotely: look again after a pause
  sleep 10
  if ! { limit_restored && unit_down; }; then
    log "limit or unit not as expected after the first pass (an interrupted step finished late, or a step failed): restoring and stopping again"
    retry stop_unit || { FAILS+=("the second stop of $UNIT failed three times"); rc=1; }
    fra_restore_again || rc=1
    resume_archiver || rc=1
  fi
  fra_record_after || rc=1
  log "restored: limit $(limit_now), recovery area $FRA_AFTER, flashback logs $FB_AFTER, flashback $FBON_AFTER, unit $(unit_state)"
  fra_pair_after || rc=1
  return "$rc"
}

extra_checks() {
  local a=$START_AT b=$RELEASE_AT lim use rec hold hb hbs err starts starts_s=null delivered_s=null base after
  [ -n "$a" ] && [ -n "$b" ] || return 0
  # the series the rule reads, over the fault, before it and after the restore
  lim=$(series_max "oracledb.recovery_area.limit{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b") || lim=null
  use=$(series_max "oracledb.recovery_area.usage{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b") || use=null
  rec=$(series_max "oracledb.recovery_area.reclaimable{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b") || rec=null
  base=$(series_max "oracledb.recovery_area.limit{service.instance.id=\"$PRIMARY_SID\"}" "$((a - 120))" "$a") || base=null
  after=$(series_max "oracledb.recovery_area.limit{service.instance.id=\"$PRIMARY_SID\"}" "$((${RESTORED_AT:-$b} + 45))" "$(date +%s)") || after=null
  hold=$(series_stats "oracledb.recovery_area.usage{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 60) || hold=null
  starts=$(alert_starts_at) || starts=""
  AREA_FULL=$(area_full_delivered) || AREA_FULL=""
  if [ -n "$starts" ] && [ "$starts" != null ]; then
    starts_s=$(date -u -d "$starts" +%s) || starts_s=null
    [ -z "$T_DETECT" ] || delivered_s=$(awk -v a="$(epoch "$starts")" -v b="$(epoch "$T_DETECT")" 'BEGIN{printf "%.1f", b - a}')
  fi
  hb=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 15) || hb=null
  hbs=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$STANDBY_SID\"}" "$a" "$b" 15) || hbs=null
  err=$(collector_errors "$a" "$b") || err=null
  EXTRA_JSON=$(jq -n -c --argjson a "$a" --argjson k "${STUCK_AT:-null}" --argjson b "$b" --argjson rs "${RESTORED_AT:-null}" --argjson ar "${ARCH_OK_AT:-null}" \
    --argjson orig "$ORIG_LIMIT" --argjson target "$TARGET" --argjson tbase "$BASE" --argjson nonrecl "$((USED0 - RECL0))" --argjson manual "$MANUAL_ARCH" \
    --argjson lim "${lim:-null}" --argjson use "${use:-null}" --argjson rec "${rec:-null}" --argjson base "${base:-null}" --argjson after "${after:-null}" --argjson hold "${hold:-null}" \
    --argjson sa "${SERIES_AT_ALERT:-null}" --argjson ratio "${RATIO_AT_ALERT:-null}" --argjson codes "${ALERT_CODES:-null}" --argjson codes_after "${ALERT_CODES_AFTER:-null}" \
    --argjson starts_s "$starts_s" --argjson delivered_s "$delivered_s" --argjson hb "${hb:-null}" --argjson hbs "${hbs:-null}" --argjson err "${err:-null}" \
    --arg fra0 "$FRA_BEFORE" --arg fra1 "$FRA_STUCK" --arg fra2 "$FRA_DETECT" --arg fra3 "$FRA_AFTER" --arg fb0 "$FB_BEFORE" --arg fb1 "$FB_STUCK" --arg fb2 "$FB_AFTER" \
    --arg fbon0 "$FBON_BEFORE" --arg fbon1 "$FBON_AFTER" --arg st1 "$STUCK_ROW" --arg st2 "$STUCK_ROW2" --arg ev "$STUCK_EVENT" \
    --arg psel "$PROBE_SELECT" --arg pmon "$PROBE_MON" --arg pdg "$PROBE_DG" --arg psw "$PROBE_SWITCH" --arg swa "$SWITCH_AFTER" --arg gap "$GAP_AFTER" \
    --arg dd "$ALERT_DEST" --arg dv "$DEST1_VIEW" --arg ds "$DEST1_SERIES" --arg af "$AREA_FULL" --arg l0 "$LAG_BEFORE" --arg l1 "$LAG_DURING" --arg l2 "$LAG_AFTER" \
    '{original_limit_bytes: $orig, target_limit_bytes: $target, target_base_bytes: $tbase, non_reclaimable_bytes: $nonrecl, start_epoch: $a, stuck_epoch: $k, release_epoch: $b, restored_epoch: $rs, arch_resumed_epoch: $ar,
      limit_lowered_s: ($b - $a), arch_needed_archive_log_all: $manual,
      recovery_area_limit_used_reclaimable_files: {before: $fra0, stuck: $fra1, at_alert: $fra2, after_restore: $fra3},
      flashback_logs_files_bytes: {before: $fb0, stuck: $fb1, after_restore: $fb2}, flashback_on: {before: $fbon0, after: $fbon1},
      archive_dest1_unarchived_switch_event: {first_reading: $st1, after_alert: $st2, switch_wait_event: $ev},
      alert_log_codes: {at_alert: $codes, after_restore: $codes_after},
      probes_while_stuck: {sysdba_select: $psel, dgmgrl_show_configuration: $pdg, mon_login: $pmon, switches_returned: $psw},
      log_switch_after_restore: $swa, standby_gap_logs_after: $gap,
      oracle_recovery_area: {limit_hold: $lim, usage_hold: $use, reclaimable_hold: $rec, usage_series_hold: $hold, limit_before_start_120s: $base, limit_after_restore: $after, at_alert: $sa, ratio_at_alert: $ratio},
      redo_destination_alert: {destination_id_in_notification: $dd, archive_dest_status_view_dest1: $dv, receiver_series_dest1_status_value: $ds},
      recovery_area_full_delivered: (if $af == "" then false else true end),
      alert: {starts_at_epoch: $starts_s, starts_to_delivered_s: $delivered_s, stuck_to_starts_s: (if $starts_s != null and $k != null then $starts_s - $k else null end)},
      heartbeat_primary: $hb, heartbeat_standby: $hbs, collector_log: $err,
      lag_transport_apply_s: {before: $l0, during: $l1, after_restore: $l2}}')
  log "extra: $EXTRA_JSON"
}
run_scenario archiver-stuck
