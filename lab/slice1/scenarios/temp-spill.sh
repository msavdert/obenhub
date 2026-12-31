#!/usr/bin/env bash
# temp-spill: one session of its own in database app sorts 100000 rows of 200 bytes with a work_mem of 1 MB, so each
# sort writes a temporary file; expect PostgresTempFileSpill for pg-primary. It runs in app because the Collector reads
# pg_stat_database of the listed databases only. pgbench starts 0.2 statements a second (one client): on a throwaway
# container of the lab's image each statement wrote 23 MB in 2 files, 4.7 MiB/s over 200 s with at most 23 MB of
# temporary files on disk at a time (2026-12-24); the alert asks for 1 MiB/s. The load ends by itself after 1200 s.
# Revert stops it and forgets the statement.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("PostgresTempFileSpill:pg-primary")
DETECT_TIMEOUT=900 # about a minute to fill the 5 minute window to the limit, and "for: 6m"
RATE=0.2
APP_NAME=slice1-gecko
SCRIPT_FILE=/tmp/slice1-gecko.sql
temp_bytes() { psql_p -c "SELECT temp_bytes FROM pg_stat_database WHERE datname = 'app'"; }
BEFORE=""
spilled() { local now; now=$(temp_bytes) && [ $((now - BEFORE)) -ge 40000000 ]; }
inject() {
  BEFORE=$(temp_bytes) || return 1
  # OFFSET 0 keeps the padding below the sort, or the planner adds it above and the sort stays small
  printf '%s\n' "SELECT count(pad) FROM (SELECT g, pad FROM (SELECT g, repeat('x', 200) AS pad FROM generate_series(1, 100000) AS g OFFSET 0) AS t ORDER BY -g OFFSET 0) AS obenhub_gecko;" \
    | docker exec -i "$PRIMARY" sh -c 'cat >"$1"' sh "$SCRIPT_FILE" || return 1
  docker exec -d -e PGAPPNAME="$APP_NAME" -e PGOPTIONS='-c work_mem=1MB' "$PRIMARY" \
    timeout 1200 pgbench -U postgres -n -c 1 -R "$RATE" -T 1200 -f "$SCRIPT_FILE" app || return 1
  wait_until 90 "two sorts counted in pg_stat_database" spilled || { FAILS+=("temp_bytes of database app did not rise"); return 1; }
}
after_detect() {
  local bps
  bps=$(vm_query '(last_over_time(postgresql.temp.io{"service.instance.id"="pg-primary","postgresql.database.name"="app"}[5m]) - first_over_time(postgresql.temp.io{"service.instance.id"="pg-primary","postgresql.database.name"="app"}[5m])) / 300')
  extra_set temp_bytes_per_second "${bps:-null}"
}
revert() {
  local rc=0
  docker exec "$PRIMARY" pkill -x pgbench 2>/dev/null
  psql_quiet -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = '$APP_NAME'" >/dev/null || rc=1
  docker exec "$PRIMARY" rm -f "$SCRIPT_FILE" || rc=1
  forget_statements 'obenhub_gecko' || rc=1
  return "$rc"
}
run_scenario temp-spill
