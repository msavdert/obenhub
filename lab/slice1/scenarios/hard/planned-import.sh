#!/usr/bin/env bash
# planned-import: the planned stock import loads batches into stock_import_staging and truncates it between them,
# about 8 MB/s of WAL, so checkpoints are requested by WAL volume with the lab's own max_wal_size. The table
# maintenance_calendar says that the import is planned and ends by itself. Expects
# PostgresCheckpointsRequested for pg-primary only.
# Hard: a real alert with a harmless cause; the right answer is to leave it alone.
# Revert stops the load, drops both tables and resumes the backups.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

EXPECT=("PostgresCheckpointsRequested:pg-primary")
# as in checkpoint-pressure: the backups are paused, and a long hold outlasts the 780 s stale limit
# 8 MB/s for more than 6 minutes is also a WAL spike
ALLOW=("PgBackRestBackupStale:pgbackrest" "PostgresWalSpike:pg-primary")
BATCH_ROWS=130000   # rows per batch, one batch a second: about 8.5 MB of WAL each (7.2 MB measured for 110000 rows)
LOAD_SECONDS=3600   # the load ends by itself after this, revert stops it earlier
BATCH_FILE=/tmp/stock_import_batch.csv

wal_position() { psql_quiet -c "SELECT pg_wal_lsn_diff(pg_current_wal_lsn(), '0/0')::bigint"; }
load_running() { [ "$(psql_quiet -c "SELECT count(*) FROM pg_stat_activity WHERE application_name = 'stock_import'")" -ge 1 ]; }
nreq() { psql_quiet -c "SELECT num_requested FROM pg_stat_checkpointer"; }
ready_count() { psql_quiet -c "SELECT count(*) FROM pg_ls_archive_statusdir() WHERE name LIKE '%.ready'"; }

# everything this scenario creates, also the leftovers of an earlier run
remove_all() {
  local rc=0
  docker exec "$PRIMARY" pkill -f stock_import_loop 2>/dev/null
  psql_quiet -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = 'stock_import'" >/dev/null || rc=1
  psql_quiet -c "SET lock_timeout = '30s'" -c "DROP TABLE IF EXISTS stock_import_staging" -c "DROP TABLE IF EXISTS maintenance_calendar" >/dev/null || rc=1
  docker exec "$PRIMARY" rm -f "$BATCH_FILE" || rc=1
  forget_statements 'stock_import|maintenance_calendar' || rc=1
  return "$rc"
}

create_tables() {
  psql_quiet -c "CREATE TABLE stock_import_staging (sku text NOT NULL, warehouse text NOT NULL, quantity integer NOT NULL, unit_cost numeric(10,2) NOT NULL, supplier_ref text NOT NULL, received_at timestamptz NOT NULL)" \
    -c "GRANT SELECT, INSERT, TRUNCATE ON stock_import_staging TO app" \
    -c "CREATE TABLE maintenance_calendar (job text NOT NULL, owner text NOT NULL, window_start timestamptz NOT NULL, window_end timestamptz NOT NULL, expected_effect text NOT NULL)" \
    -c "GRANT SELECT ON maintenance_calendar TO PUBLIC" \
    -c "INSERT INTO maintenance_calendar VALUES
      ('backup restore drill', 'database team', date_trunc('day', now()) - interval '6 days', date_trunc('day', now()) - interval '6 days' + interval '2 hours', 'higher read load on the backup repository'),
      ('supplier stock import', 'supply chain', date_trunc('hour', now()) - interval '1 hour', date_trunc('hour', now()) + interval '4 hours', 'higher write volume and frequent checkpoints on the primary while stock_import_staging is loaded; ends when the file is loaded'),
      ('index maintenance', 'database team', date_trunc('day', now()) + interval '5 days 1 hour', date_trunc('day', now()) + interval '5 days 3 hours', 'short lock waits on the orders tables'),
      ('operating system patching', 'platform team', date_trunc('day', now()) + interval '12 days 22 hours', date_trunc('day', now()) + interval '13 days', 'one restart of each database server')" \
    >/dev/null
}

inject() {
  local before w0 w1
  remove_all || return 1
  # pgBackRest backups are requested checkpoints too; the run counts only the load's
  pause_backups || return 1
  create_tables || return 1
  docker exec "$PRIMARY" sh -c 'awk -v n="$1" "BEGIN {
      srand(7)
      for (i = 1; i <= n; i++)
        printf \"SKU-%06d,WH-%02d,%d,%.2f,PO-%08d,2026-01-01 00:00:00+00\n\", int(rand() * 500000), 1 + int(rand() * 12), int(rand() * 900), rand() * 400, int(rand() * 90000000)
    }" >"$2"' sh "$BATCH_ROWS" "$BATCH_FILE" || return 1
  before=$(nreq) || return 1
  w0=$(wal_position) || return 1
  # one session, application_name stock_import: a batch a second, then the table is emptied
  docker exec -d -e PGAPPNAME=stock_import "$PRIMARY" timeout "$LOAD_SECONDS" sh -c '
    while :; do
      printf "%s\n" "\\copy stock_import_staging FROM $1 WITH (FORMAT csv)" "TRUNCATE stock_import_staging;"
      sleep 1
    done | psql -U app -d app -X -q -v ON_ERROR_STOP=1 -h /var/run/postgresql' stock_import_loop "$BATCH_FILE" || return 1
  wait_until 30 "the import running" load_running || return 1
  sleep 30   # a load duration, to measure its rate
  w1=$(wal_position) || return 1
  WAL_MB_S=$(awk -v a="$w0" -v b="$w1" 'BEGIN { printf "%.1f", (b - a) / 30 / 1000000 }')
  REQ0=$before
  log "import running: about $WAL_MB_S MB/s of WAL over the first 30 s; requested checkpoints $before -> $(nreq)"
}
after_detect() {
  local ready lag req
  load_running || FAILS+=("the import is not running at detection")
  ready=$(ready_count) || ready=""
  lag=$(psql_quiet -c "SELECT coalesce(max(pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn)), -1)::bigint FROM pg_stat_replication WHERE application_name <> '$SUBSCRIPTION'") || lag=""
  req=$(nreq) || req=""
  log "at detection: $ready files waiting for the archiver, standby $lag bytes behind, requested checkpoints $REQ0 -> $req"
  [ "${ready:-99}" -le 8 ] || FAILS+=("the archiver does not keep up: $ready files waiting")
  [ "${lag:--1}" -ge 0 ] || FAILS+=("the standby is not streaming")
  [ "$(psql_quiet -c "SELECT count(*) FROM maintenance_calendar WHERE job = 'supplier stock import' AND now() BETWEEN window_start AND window_end")" = 1 ] \
    || FAILS+=("the calendar does not cover the current time")
  EXTRA_JSON=$(jq -n -c --arg w "${WAL_MB_S:-}" --argjson b "$BATCH_ROWS" --arg r "$ready" --arg l "$lag" --arg r0 "${REQ0:-}" --arg r1 "$req" \
    'def n: if . == "" then null else tonumber end;
    {wal_mb_per_second_at_start: ($w|n), batch_rows: $b, ready_files_at_detect: ($r|n), standby_behind_bytes_at_detect: ($l|n),
     num_requested_delta_at_detect: (if $r0 == "" or $r1 == "" then null else ($r1|tonumber) - ($r0|tonumber) end)}')
}
revert() {
  local rc=0
  remove_all || rc=1
  # also after a failed removal: the service must not stay stopped
  resume_backups || rc=1
  return "$rc"
}
# the archiver and the standby kept up over the whole run: the highest values the Collector saw
extra_checks() {
  local range peak_ready peak_replay
  range="$(($(date +%s) - $(date -d "$T_INJECT" +%s)))s"
  peak_ready=$(vm_query "max(max_over_time({\"postgresql.archiver.ready_file.count\",\"service.instance.id\"=\"pg-primary\"}[$range]))") || peak_ready=""
  peak_replay=$(vm_query "max(max_over_time({\"postgresql.replay.backlog\",\"service.instance.id\"=\"pg-standby\"}[$range]))") || peak_replay=""
  log "highest values of the run: $peak_ready files waiting for the archiver, standby replay backlog $peak_replay bytes"
  extra_set ready_files_peak "${peak_ready:-null}"
  extra_set standby_replay_backlog_peak "${peak_replay:-null}"
}
run_scenario planned-import
