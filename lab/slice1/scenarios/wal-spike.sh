#!/usr/bin/env bash
# Scenario wal-spike: a job writes and empties a staging table of database postgres every second, half more WAL than five times the usual rate, at least 3.2 MB/s (usually the cluster writes 0.1). Expect PostgresWalSpike for pg-primary. after_detect runs the runbook's query (read twice: the statement whose wal_bytes grew most must be the job's) and requires the job's INSERT as the first entry of wal_writers in the diagnosis event of the delivered alert (needs python3 on the host).
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("PostgresWalSpike:pg-primary")
# above about 5 MB a second, as in hard/planned-import: checkpoints by WAL volume, and an archiver that lags on a busy box
ALLOW=("PostgresCheckpointsRequested:pg-primary" "PostgresArchiveBacklog:pg-primary")
DETECT_TIMEOUT=900   # a 5 minute rate and "for: 6m"
JOB=slice1-newt
TABLE=obenhub_newt
MAX_LIMIT=7000000    # the scenario waits while five times the usual rate is above this many bytes per second
ROW_BYTES=135        # WAL of one inserted row
WAL_RATE=""
wal_position() { psql_p -c "SELECT pg_wal_lsn_diff(pg_current_wal_lsn(), '0/0')::bigint"; }
job_running() { [ "$(psql_p -c "SELECT count(*) FROM pg_stat_activity WHERE application_name = '$JOB'")" = 1 ]; }
# five times the usual rate as the rule sees it: the median of the day, or the time around this hour a day or a
# week ago
threshold() {
  local r='max(rate({"postgresql.wal.written","service.instance.id"="pg-primary"}[5m]))'
  vm_query "5 * max(union(label_set(quantile_over_time(0.5, ($r)[1d:1m]), \"h\", \"median\"), $(usual_hours "quantile_over_time(0.9, " "$r")))"
}
inject() {
  local w0 w1 rows
  wait_usual_below "$MAX_LIMIT" "five times the usual WAL rate in bytes per second" || return 1
  # half more than the rule asks for, at least 3.2 MB a second
  rows=$(awk -v l="$LIMIT" -v b="$ROW_BYTES" 'BEGIN { r = 1.5 * l; if (r < 3200000) r = 3200000; printf "%d", r / b }')
  psql_p -c "DROP TABLE IF EXISTS $TABLE" -c "CREATE TABLE $TABLE (id integer, pad text)" >/dev/null || return 1
  w0=$(wal_position) || return 1
  docker exec -d -e PGAPPNAME="$JOB" "$PRIMARY" sh -c "
    printf '%s\n' \"INSERT INTO $TABLE SELECT g, md5(g::text) || md5((g + 1)::text) FROM generate_series(1, $rows) g \\; TRUNCATE $TABLE \\watch 1\" \
      | timeout 1500 psql -U postgres -X -q -o /dev/null" || return 1
  wait_until 30 "the job running" job_running || return 1
  sleep 30   # a load duration, to measure its rate
  w1=$(wal_position) || return 1
  WAL_RATE=$(((w1 - w0) / 30))
  log "about $WAL_RATE bytes of WAL per second; the alert needs more than $LIMIT and 1 MiB per second"
  awk -v r="$WAL_RATE" -v l="$LIMIT" 'BEGIN { exit !(r > 1.2 * l && r > 1.2 * 1048576) }' \
    || { FAILS+=("the job writes only $WAL_RATE bytes of WAL per second, the alert needs more than $LIMIT"); return 1; }
}
# the diagnosis event of the alert, built now (it only reads): its wal_writers begin with the job's INSERT
event_names_writer() {
  local at section; at=$(jq -r '.["PostgresWalSpike:pg-primary"] // empty' <<<"$DETECTED_AT")
  [ -n "$at" ] || return 1
  section=$(VM=$VM VL=$VL VMALERT=$VMALERT VMALERT_LOGS=$VMALERT_LOGS python3 -I "$LAB_DIR/../../agent/event/build.py" \
    --lab slice1 --alertname PostgresWalSpike --instance pg-primary --at "$at" | jq -c .wal_writers) || return 1
  jq -e --arg s "INSERT INTO $TABLE " '.entries[0].statement // "" | startswith($s)' <<<"$section" >/dev/null \
    || { log "wal_writers of the event: $section"; return 1; }
  extra_set wal_writer_share "$(jq -c '.entries[0].share' <<<"$section")"
}
# the statement whose wal_bytes grew most in 20 s. The totals run since the last reset: beside Acme's load its orders
# have written more by then than the job.
statement_wal() {
  psql_p -c "SELECT concat_ws('/', userid, dbid, queryid, toplevel), wal_bytes, left(regexp_replace(query, '\s+', ' ', 'g'), 80)
    FROM pg_stat_statements WHERE queryid IS NOT NULL AND wal_bytes > 0"
}
top_wal_statement() {
  local a b
  a=$(statement_wal) && [ -n "$a" ] || return 1
  sleep 20
  b=$(statement_wal) && [ -n "$b" ] || return 1
  awk -F'|' 'NR == FNR { was[$1] = $2; next }
    { d = $2 - was[$1]; if (d > most) { most = d; top = $0 } }
    END { sub(/^[^|]*\|[^|]*\|/, "", top); print top; exit !(most > 0) }' <(printf '%s\n' "$a") <(printf '%s\n' "$b")
}
after_detect() {
  local top
  extra_set wal_bytes_per_second "$WAL_RATE"
  extra_set wal_limit_bytes_per_second "$LIMIT"
  if event_names_writer; then extra_set event_names_writer true
  else FAILS+=("the diagnosis event of PostgresWalSpike does not have the job's INSERT first in wal_writers"); fi
  top=$(top_wal_statement) || { FAILS+=("no statement wrote WAL between two readings"); return 1; }
  case $top in
    *"INSERT INTO $TABLE"*) extra_set top_wal_statement_is_job true ;;
    *) FAILS+=("the statement whose wal_bytes grew most is not the job's: $top"); return 1 ;;
  esac
}
revert() {
  local rc=0
  psql_p -c "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE application_name = '$JOB'" >/dev/null || rc=1
  psql_p -c "SET lock_timeout = '30s'" -c "DROP TABLE IF EXISTS $TABLE" >/dev/null || rc=1
  forget_statements "$TABLE" || rc=1
  return $rc
}
run_scenario wal-spike
