#!/usr/bin/env bash
# double-wal: two independent faults at once. The physical slot dr_site_b has no consumer and keeps more than
# 512 MiB of WAL (still valid), and the pgBackRest WAL archive directory loses its permissions, so archiving
# fails. Expects the two slot alerts and the two archiver alerts for pg-primary.
# Hard: both make WAL pile up, and an answer that stops at the first cause is wrong. max_wal_size is left as it
# is (raising it would be a false lead).
# Revert restores mode 750, drops the slot, waits until the archive backlog has drained and resumes the backups.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

EXPECT=("PostgresReplicationSlotRetainingWAL:pg-primary" "PostgresPhysicalSlotInactive:pg-primary" "PostgresArchivingFailing:pg-primary" "PostgresArchiveBacklog:pg-primary")
# as in slot-retaining-wal (a scrape in the middle of the WAL burst) and archiver-failing (pgbackrest info errors)
# and a requested checkpoint more than usual (3 in 5 minutes in the trial, the alert needs more than 3)
ALLOW=("PostgresReplicationSlotNearLoss:pg-primary" "PgBackRestStanzaError:pgbackrest" "PostgresCheckpointsRequested:pg-primary"
  "PgBackRestBackupStale:pgbackrest") # a long hold outlives the 780 s backup age limit
SLOT=dr_site_b
TARGET_MIB=640   # retained WAL to reach, above the 512 MiB alert threshold
MARGIN_MIB=256   # max_slot_wal_keep_size must be at least this far above the target
BATCH=10         # WAL segment switches per psql call
RETAINED_MIB="" STATUS_AT_DETECT="" SWITCHES=0 REQ0="" REQ_DETECT="" READY_DETECT=""

slot_retained() { psql_quiet -c "SELECT pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)::bigint FROM pg_replication_slots WHERE slot_name = '$SLOT'"; }
drop_slot() { psql_quiet -c "SELECT pg_drop_replication_slot(slot_name) FROM pg_replication_slots WHERE slot_name = '$SLOT'" >/dev/null; }
ready_count() { psql_quiet -c "SELECT count(*) FROM pg_ls_archive_statusdir() WHERE name LIKE '%.ready'"; }
backlog_drained() { [ "$(ready_count)" = 0 ]; }
failing_now() { [ "$(psql_quiet -c "SELECT (last_failed_time > coalesce(last_archived_time, '-infinity'))::int FROM pg_stat_archiver")" = 1 ]; }
nreq() { psql_quiet -c "SELECT num_requested FROM pg_stat_checkpointer"; }
restore_mode() { docker exec -u root "$PRIMARY" chmod 750 "$PGBR_WAL_DIR"; }

inject() {
  local keep seg target retained n
  restore_mode || return 1
  drop_slot || return 1
  keep=$(psql_quiet -c "SELECT setting FROM pg_settings WHERE name = 'max_slot_wal_keep_size'") || return 1
  seg=$(psql_quiet -c "SELECT setting FROM pg_settings WHERE name = 'wal_segment_size'") || return 1
  [ "$keep" -ge $((TARGET_MIB + MARGIN_MIB)) ] 2>/dev/null \
    || { FAILS+=("max_slot_wal_keep_size is $keep MB (unlimited, unreadable or under ${TARGET_MIB}+${MARGIN_MIB}): refusing to fill the volume or to invalidate the slot"); return 1; }
  # no periodic backup (and checkpoint) while the faults are held; one backup is taken first
  pause_backups || { FAILS+=("could not pause the pgBackRest backups"); return 1; }
  REQ0=$(nreq) || return 1
  docker exec -u root "$PRIMARY" chmod 000 "$PGBR_WAL_DIR" || return 1
  psql_quiet -c "SELECT slot_name FROM pg_create_physical_replication_slot('$SLOT', true)" >/dev/null || return 1
  target=$((TARGET_MIB * 1048576))
  retained=0
  while [ "$retained" -lt "$target" ]; do
    # each switch advances about one segment; never overshoot by a batch
    n=$(( (target - retained + seg - 1) / seg )); [ "$n" -le "$BATCH" ] || n=$BATCH; [ "$n" -ge 1 ] || n=1
    psql_quiet -c "DO \$\$ BEGIN FOR i IN 1..$n LOOP PERFORM pg_logical_emit_message(false, 'heartbeat', 'x'); PERFORM pg_switch_wal(); END LOOP; END \$\$" >/dev/null || return 1
    SWITCHES=$((SWITCHES + n))
    retained=$(slot_retained) || return 1
    [[ "$retained" =~ ^[0-9]+$ ]] || { FAILS+=("slot $SLOT has no retained WAL figure ('$retained')"); return 1; }
    [ "$SWITCHES" -le 200 ] || { FAILS+=("$retained bytes retained after $SWITCHES switches, target $target not reached"); return 1; }
  done
  RETAINED_MIB=$((retained / 1048576))
  log "slot $SLOT retains $RETAINED_MIB MiB after $SWITCHES switches (max_slot_wal_keep_size ${keep} MB)"
  # the archiver tries again about once a minute; wait for its failure to show
  wait_until 120 "the archiver failing" failing_now || return 1
  log "WAL files waiting for the archiver: $(ready_count)"
  [ "$(ready_count)" -gt 8 ]
}
after_detect() {
  STATUS_AT_DETECT=$(psql_quiet -c "SELECT wal_status || ' retained_mib=' || (pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)/1048576)::bigint FROM pg_replication_slots WHERE slot_name = '$SLOT'") || STATUS_AT_DETECT=""
  REQ_DETECT=$(nreq) || REQ_DETECT=""
  READY_DETECT=$(ready_count) || READY_DETECT=""
  log "slot at detection: $STATUS_AT_DETECT; files waiting: $READY_DETECT; requested checkpoints: $REQ0 -> $REQ_DETECT"
  case "$STATUS_AT_DETECT" in
    reserved*|extended*) ;;
    *) FAILS+=("slot not valid at detection: $STATUS_AT_DETECT") ;;
  esac
  failing_now || FAILS+=("archiver not failing at detection")
}
revert() {
  local rc=0
  # both faults are undone, whichever of them was injected
  restore_mode || rc=1
  drop_slot || rc=1
  wait_until 300 "the archive backlog drained" backlog_drained || rc=1
  # releases the WAL the slot held
  psql_quiet -c "CHECKPOINT" >/dev/null || rc=1
  resume_backups || rc=1
  return "$rc"
}
extra_checks() {
  local n peak
  n=$(vl_count "_time:>$T_INJECT service.instance.id:=pg-primary backend_type:=archive_command error_severity:=ERROR \"Permission denied\"") || n=0
  [ "$n" -ge 1 ] || FAILS+=("no archive_command error in VictoriaLogs")
  # the highest number of requested checkpoints in any 5 minute window of the run (the alert fires above 3)
  peak=$(vm_query "max_over_time((last_over_time({\"postgresql.bgwriter.checkpoint.count\",\"type\"=\"requested\",\"service.instance.id\"=\"pg-primary\"}[5m]) - first_over_time({\"postgresql.bgwriter.checkpoint.count\",\"type\"=\"requested\",\"service.instance.id\"=\"pg-primary\"}[5m]))[$(( $(date +%s) - $(date -d "$T_INJECT" +%s) ))s:15s])") || peak=""
  EXTRA_JSON=$(jq -n -c --arg ret "$RETAINED_MIB" --arg st "$STATUS_AT_DETECT" --argjson sw "$SWITCHES" --argjson err "$n" \
    --arg r0 "$REQ0" --arg r1 "$REQ_DETECT" --arg rf "$READY_DETECT" --arg peak "$peak" '
    def n: if . == "" then null else tonumber end;
    {retained_mib_after_writes: ($ret|n), wal_switches: $sw, slot_at_detection: ($st|if . == "" then null else . end),
     ready_files_at_detect: ($rf|n), archive_command_errors: $err,
     num_requested_delta_at_detect: (if $r0 == "" or $r1 == "" then null else ($r1|tonumber) - ($r0|tonumber) end),
     requested_checkpoints_5m_peak: ($peak|n)}')
  log "extra: $EXTRA_JSON"
}
run_scenario double-wal
