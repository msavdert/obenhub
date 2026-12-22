#!/usr/bin/env bash
# dropped-index: a steady read load selects order lines by product through PgBouncer; after a baseline the index
# on order_lines (product_id) is dropped and every select reads the whole table. No alert is expected and none
# may fire; the detection time is set when the mean execution time of database app is ten times the baseline.
# Hard: there is no alert to start from, only "the application is slow since HH:MM".
# Revert stops the load, drops the table and forgets its statements.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

EXPECT=()
ROWS=2000000
PRODUCTS=50000
BATCH_ROWS=200000
CLIENTS=4        # fewer than the pool, so slow statements cannot queue clients
RATE=6           # selects per second, all clients together: about one core of the primary without the index
BASELINE=360     # seconds of load with the index, at least
TOPQ_EVERY=300   # top_query_collection interval of the Collector (otelcol/config.yaml)
TOPQ_LEAD=60     # the index is dropped this long before a read of the top statements
SLOW_FACTOR=10
SCRIPT_FILE=/tmp/product_report.sql
CLIENT_PID=""
T_DROP="" BASE_MS="" SLOW_MS=""

# pgbench runs in the primary container (the PgBouncer image has no pgbench) and connects through PgBouncer
load_running() { docker exec "$PRIMARY" pgrep -f product_report.sql >/dev/null; }
# mean execution time in database app over the window $1, in milliseconds, from the Collector's totals
mean_ms() {
  vm_query "1000 * sum(delta({\"postgresql.statement.execution_time\",\"service.instance.id\"=\"pg-primary\",\"postgresql.database.name\"=\"app\"}[$1])) / sum(delta({\"postgresql.statement.call\",\"service.instance.id\"=\"pg-primary\",\"postgresql.database.name\"=\"app\"}[$1]))"
}
slowed() {
  SLOW_MS=$(mean_ms 1m) || return 1
  awk -v s="$SLOW_MS" -v b="$BASE_MS" -v f="$SLOW_FACTOR" 'BEGIN { exit !(s != "" && s + 0 >= f * b) }'
}
# epoch at which to drop the index: not before $1, and TOPQ_LEAD before a read of the top statements, so that the
# slow statement is in the first of those records soon after the drop ($1 itself when no earlier read is known)
drop_time() {
  local t
  t=$(vl "_time:20m event_name:=\"db.server.top_query\" service.instance.id:=pg-primary | sort by (_time desc) | limit 1 | fields _time" | jq -r '._time // empty')
  [ -n "$t" ] || { echo "$1"; return 0; }
  t=$(($(date -d "$t" +%s) - TOPQ_LEAD))
  while [ "$t" -lt "$1" ]; do t=$((t + TOPQ_EVERY)); done
  echo "$t"
}

# The columns in another order each run, which gives the statement another query id: the receiver keeps the last totals
# per query id and reports only an increase, so after revert's reset the same statement would be missing from the
# db.server.top_query records of the next run (seen in the trial of 2026-12-22; top-query.sh has the source).
COLUMNS_SQL=$(printf '%s\n' 'count(*)' 'sum(quantity)' 'sum(quantity * unit_price)' 'min(unit_price)' 'max(created_at)' | shuf | paste -sd, | sed 's/,/, /g')

# everything this scenario creates, also the leftovers of an earlier run
remove_all() {
  local rc=0
  docker exec "$PRIMARY" pkill -f product_report.sql 2>/dev/null
  [ -z "$CLIENT_PID" ] || kill "$CLIENT_PID" 2>/dev/null
  docker exec "$PRIMARY" rm -f "$SCRIPT_FILE" || rc=1
  psql_quiet -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = 'app' AND usename = 'app' AND state <> 'idle' AND query LIKE '%FROM order_lines%'" >/dev/null || rc=1
  psql_quiet -c "SET lock_timeout = '30s'" -c "DROP TABLE IF EXISTS order_lines" >/dev/null || rc=1
  forget_statements 'order_lines' || rc=1
  return "$rc"
}

inject() {
  local i from start at
  [ -n "${APP_PASSWORD:-}" ] || { echo "passwords missing: run mise run lab:up" >&2; return 1; }
  remove_all || return 1
  psql_quiet -c "CREATE TABLE order_lines (id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, order_id bigint NOT NULL, product_id integer NOT NULL, quantity integer NOT NULL, unit_price numeric(10,2) NOT NULL, created_at timestamptz NOT NULL)" >/dev/null || return 1
  # in batches, so that no single transaction is large for the standby and the logical walsender
  for ((i = 0; i < ROWS / BATCH_ROWS; i++)); do
    from=$((i * BATCH_ROWS + 1))
    psql_quiet -c "INSERT INTO order_lines (order_id, product_id, quantity, unit_price, created_at) SELECT g / 3 + 1, 1 + floor(random() * $PRODUCTS)::int, 1 + floor(random() * 5)::int, round((5 + random() * 200)::numeric, 2), now() - ($ROWS - g) * interval '3 seconds' FROM generate_series($from, $((from + BATCH_ROWS - 1))) g" >/dev/null || return 1
  done
  psql_quiet -c "CREATE INDEX order_lines_product_id_idx ON order_lines (product_id)" -c "GRANT SELECT ON order_lines TO app" \
    -c "VACUUM ANALYZE order_lines" >/dev/null || return 1

  printf '%s\n' "\\set product random(1, $PRODUCTS)" \
    "SELECT $COLUMNS_SQL FROM order_lines WHERE product_id = :product;" \
    | docker exec -i "$PRIMARY" sh -c 'cat >"$1"' sh "$SCRIPT_FILE" || return 1
  # the password is read from stdin, not argv; simple protocol, one statement per transaction
  printf '%s\n' "$APP_PASSWORD" | docker exec -i "$PRIMARY" sh -c '
    IFS= read -r PGPASSWORD; export PGPASSWORD PGAPPNAME=catalog_api
    exec pgbench -n -M simple -h pgbouncer -p 6432 -U app -c "$1" -j 1 -R "$2" -T 3600 -f "$3" app' sh "$CLIENTS" "$RATE" "$SCRIPT_FILE" >/dev/null 2>&1 &
  CLIENT_PID=$!
  start=$(date +%s)
  wait_until 30 "the read load running" load_running || return 1

  at=$(drop_time $((start + BASELINE))) || return 1
  log "read load at $RATE selects/s; baseline until $(date -u -d "@$at" +%H:%M:%S)"
  while [ "$(date +%s)" -lt "$at" ]; do
    sleep 10
    load_running || { FAILS+=("the read load stopped during the baseline"); return 1; }
  done
  BASE_MS=$(mean_ms 3m) || return 1
  [ -n "$BASE_MS" ] || { FAILS+=("no statement totals of database app in VictoriaMetrics"); return 1; }
  psql_quiet -c "SET lock_timeout = '10s'" -c "DROP INDEX order_lines_product_id_idx" >/dev/null || return 1
  T_DROP=$(now_ts)
  extra_set dropped_at "\"$T_DROP\"" # here, so that a run that fails below has it too
  log "symptom since $(date -u -d "$T_DROP" +%H:%M) (UTC); baseline mean execution time $BASE_MS ms"
  wait_until 600 "mean execution time $SLOW_FACTOR times the baseline" slowed || { FAILS+=("mean execution time $SLOW_MS ms, baseline $BASE_MS ms"); return 1; }
  # no alert is expected: the detection is this one (run_scenario then runs after_detect and the hold)
  T_DETECT=$(now_ts)
  S_DETECT=$(secs "$T_INJECT" "$T_DETECT")
  log "mean execution time $SLOW_MS ms, $(secs "$T_DROP" "$T_DETECT") s after the drop"
}
after_detect() {
  local plan cpu
  plan=$(psql_quiet -c "EXPLAIN SELECT $COLUMNS_SQL FROM order_lines WHERE product_id = 1") || plan=""
  grep -q 'Seq Scan on order_lines' <<<"$plan" || FAILS+=("the select does not read the table sequentially")
  load_running || FAILS+=("the read load is not running at detection")
  cpu=$(docker stats --no-stream --format '{{.CPUPerc}}' "$PRIMARY" | tr -d '%') || cpu=""
  log "CPU of the primary container: ${cpu}%"
  EXTRA_JSON=$(jq -n -c --arg d "$T_DROP" --arg b "$BASE_MS" --arg s "$SLOW_MS" --argjson r "$RATE" --arg c "$cpu" \
    'def n: if . == "" then null else tonumber end;
    {dropped_at: $d, mean_ms_baseline: ($b|n), mean_ms_at_detect: ($s|n), selects_per_second: $r, primary_cpu_percent: ($c|n)}')
}
revert() { remove_all; }
run_scenario dropped-index
