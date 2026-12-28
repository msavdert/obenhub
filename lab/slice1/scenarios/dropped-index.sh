#!/usr/bin/env bash
# dropped-index: two steady read loads select order lines by product, the catalogue service in a database of its own
# (catalog_<time>, new in each run) and the shop's product page in database app, which has a statement_timeout of
# 20 ms. After a baseline the index on order_lines (product_id) is dropped in both, and every select reads the whole
# table. The catalogue gets slow: PostgresStatementLatencyRegression must fire. The selects of the product page are
# cancelled and roll back: PostgresRollbackRatioHigh must fire. Neither may fire, or be pending, before the drop.
# The new database keeps the slow minutes of an earlier run out of the median the first rule compares with; the second
# has its rollbacks in app because the Collector reads pg_stat_database of the listed databases only.
# A run at the same hour a day or a week earlier would make its rollbacks usual: the scenario waits until that is over.
# after_detect requires the DROP INDEX lines in VictoriaLogs.
# Revert stops the loads, drops the tables and the database and forgets the statements.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("PostgresStatementLatencyRegression:pg-primary" "PostgresRollbackRatioHigh:pg-primary")
DETECT_TIMEOUT=900 # a 5 minute window and "for: 6m"
ROWS=1000000     # in each database
PRODUCTS=25000
BATCH_ROWS=200000
SLOW_RATE=5      # selects a second of the catalogue: 1500 in 5 minutes, the rule asks for more than 1000
STRICT_RATE=4    # of the product page: 1200 transactions in 5 minutes, the rule asks for more than 1000
STRICT_MS=20     # its statement_timeout: 100 times the select with the index, half of it without (48 ms, 2026-12-24)
BASELINE=900     # seconds of load with the index, at least: more than the slow minutes until the alerts, or the
                 # median would follow the fault
TOPQ_EVERY=300   # top_query_collection interval of the Collector (otelcol/config.yaml)
TOPQ_LEAD=60     # the index is dropped this long before a read of the top statements
SLOW_FACTOR=10
MAX_USUAL=0.1    # usual share of rollbacks in app; the fault makes about 0.2 and the rule asks for 0.05 more than usual
CATALOG="catalog_$(date -u +%m%d%H%M%S)"
SCRIPT_FILE=/tmp/product_report.sql
CLIENT_PIDS=()
T_DROP="" BASE_MS="" SLOW_MS=""

# pgbench runs in the primary container and connects to it over the network as the app role, one process per database
load_running() { [ "$(docker exec "$PRIMARY" pgrep -x -c pgbench)" = 2 ]; }
# start_load APPLICATION DATABASE CLIENTS RATE OPTIONS: autocommit, one select per transaction; the password is read
# from stdin, not argv; --continue-on-error (pgbench 19): a cancelled select does not end its client
start_load() {
  printf '%s\n' "$APP_PASSWORD" | docker exec -i "$PRIMARY" sh -c '
    IFS= read -r PGPASSWORD; export PGPASSWORD PGAPPNAME="$1" PGOPTIONS="$5"
    exec pgbench -n -M simple -h pg-primary -p 5432 -U app -c "$3" -j 1 -R "$4" -T 3600 --continue-on-error -f "$6" "$2"' \
    sh "$1" "$2" "$3" "$4" "$5" "$SCRIPT_FILE" >/dev/null 2>&1 &
  CLIENT_PIDS+=("$!")
}
# neither alert is pending or was delivered since the start of the scenario
quiet_so_far() {
  local e t n
  for e in "${EXPECT[@]}"; do
    t=$(first_record firing "${e%%:*}" "${e#*:}" "$T_INJECT") || return 1
    [ -z "$t" ] || { FAILS+=("${e%%:*} fired at $t, before the index was dropped"); return 1; }
    n=$(vm_query "count(last_over_time(ALERTS{alertname=\"${e%%:*}\", \"service.instance.id\"=\"${e#*:}\"}[1m]))") || return 1
    [ -z "$n" ] || { FAILS+=("${e%%:*} is pending before the index was dropped"); return 1; }
  done
}
# the share PostgresRollbackRatioHigh will take from the hours a day and a week ago, now and until 40 minutes from now
usual_share_low() {
  local o r c sel='"service.instance.id"="pg-primary","postgresql.database.name"="app"' q="vector(0)" u
  r="max(last_over_time({\"postgresql.rollbacks\",$sel}[5m]) - first_over_time({\"postgresql.rollbacks\",$sel}[5m]))"
  c="max(last_over_time({\"postgresql.commits\",$sel}[5m]) - first_over_time({\"postgresql.commits\",$sel}[5m]))"
  for o in 23h30m 23h10m 22h50m 167h30m 167h10m 166h50m; do
    q+=", quantile_over_time(0.9, ($r / (($r + $c) > 1000) or 0 * $r)[1h:1m] offset $o)"
  done
  u=$(vm_query "max(union($q))") && [ -n "$u" ] && awk -v u="$u" -v m="$MAX_USUAL" 'BEGIN { exit !(u < m) }'
}
# mean execution time in the catalogue's database over the window $1, in milliseconds, from the Collector's totals
mean_ms() {
  local sel="\"service.instance.id\"=\"pg-primary\",\"postgresql.database.name\"=\"$CATALOG\""
  vm_query "1000 * sum(delta({\"postgresql.statement.execution_time\",$sel}[$1])) / sum(delta({\"postgresql.statement.call\",$sel}[$1]))"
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
  local rc=0 db dbs
  docker exec "$PRIMARY" pkill -x pgbench 2>/dev/null
  [ "${#CLIENT_PIDS[@]}" -eq 0 ] || kill "${CLIENT_PIDS[@]}" 2>/dev/null
  docker exec "$PRIMARY" rm -f "$SCRIPT_FILE" || rc=1
  psql_quiet -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename = 'app' AND $NOT_ACME AND state <> 'idle' AND query LIKE '%FROM order_lines%'" >/dev/null || rc=1
  psql_quiet -c "SET lock_timeout = '30s'" -c "DROP TABLE IF EXISTS order_lines" >/dev/null || rc=1
  forget_statements 'order_lines' || rc=1
  dbs=$(psql_quiet -c "SELECT datname FROM pg_database WHERE datname ~ '^catalog_[0-9]{10}\$'") || rc=1
  for db in $dbs; do
    psql_quiet -c "DROP DATABASE IF EXISTS $db WITH (FORCE)" >/dev/null || rc=1
  done
  return "$rc"
}
# make_table DATABASE
make_table() {
  local i from
  psql_quiet -d "$1" -c "CREATE TABLE order_lines (id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, order_id bigint NOT NULL, product_id integer NOT NULL, quantity integer NOT NULL, unit_price numeric(10,2) NOT NULL, created_at timestamptz NOT NULL)" >/dev/null || return 1
  # in batches, so that no single transaction is large for the standby and the logical walsender
  for ((i = 0; i < ROWS / BATCH_ROWS; i++)); do
    from=$((i * BATCH_ROWS + 1))
    psql_quiet -d "$1" -c "INSERT INTO order_lines (order_id, product_id, quantity, unit_price, created_at) SELECT g / 3 + 1, 1 + floor(random() * $PRODUCTS)::int, 1 + floor(random() * 5)::int, round((5 + random() * 200)::numeric, 2), now() - ($ROWS - g) * interval '3 seconds' FROM generate_series($from, $((from + BATCH_ROWS - 1))) g" >/dev/null || return 1
  done
  psql_quiet -d "$1" -c "CREATE INDEX order_lines_product_id_idx ON order_lines (product_id)" -c "GRANT SELECT ON order_lines TO app" \
    -c "VACUUM ANALYZE order_lines" >/dev/null
}

inject() {
  local start at db
  [ -n "${APP_PASSWORD:-}" ] || { echo "passwords missing: run mise run lab:up" >&2; return 1; }
  wait_until 7200 "the usual share of rollbacks in app below $MAX_USUAL" usual_share_low || { FAILS+=("the usual share of rollbacks in app is not below $MAX_USUAL (an earlier run at this hour, or no answer from VictoriaMetrics)"); return 1; }
  T_INJECT=$(now_ts)   # the wait is not detection time
  remove_all || return 1
  psql_quiet -c "CREATE DATABASE $CATALOG" >/dev/null || return 1
  for db in "$CATALOG" app; do make_table "$db" || return 1; done
  printf '%s\n' "\\set product random(1, $PRODUCTS)" \
    "SELECT $COLUMNS_SQL FROM order_lines WHERE product_id = :product;" \
    | docker exec -i "$PRIMARY" sh -c 'cat >"$1"' sh "$SCRIPT_FILE" || return 1
  start_load catalog_api "$CATALOG" 4 "$SLOW_RATE" ""
  start_load product_page app 2 "$STRICT_RATE" "-c statement_timeout=$STRICT_MS"
  start=$(date +%s)
  wait_until 30 "both read loads running" load_running || return 1

  at=$(drop_time $((start + BASELINE))) || return 1
  log "read loads at $SLOW_RATE and $STRICT_RATE selects/s; baseline until $(date -u -d "@$at" +%H:%M:%S)"
  while [ "$(date +%s)" -lt "$at" ]; do
    sleep 10
    load_running || { FAILS+=("a read load stopped during the baseline"); return 1; }
  done
  BASE_MS=$(mean_ms 3m) || return 1
  [ -n "$BASE_MS" ] || { FAILS+=("no statement totals of database $CATALOG in VictoriaMetrics"); return 1; }
  quiet_so_far || return 1
  for db in "$CATALOG" app; do
    psql_fault -d "$db" -c "SET lock_timeout = '10s'" -c "DROP INDEX order_lines_product_id_idx" >/dev/null || return 1
  done
  T_DROP=$(now_ts)
  extra_set dropped_at "\"$T_DROP\"" # here, so that a run that fails below has it too
  log "symptom since $(date -u -d "$T_DROP" +%H:%M) (UTC); baseline mean execution time $BASE_MS ms"
  wait_until 600 "mean execution time $SLOW_FACTOR times the baseline" slowed || { FAILS+=("mean execution time $SLOW_MS ms, baseline $BASE_MS ms"); return 1; }
  log "mean execution time $SLOW_MS ms"
}
after_detect() {
  local plan cpu drops
  # the diagnosis event reads the drop from the DDL log (log_statement=ddl): one line per database
  drops=$(vl "_time:>$T_INJECT service.instance.id:=pg-primary error_severity:=LOG _msg:=\"statement: DROP INDEX order_lines_product_id_idx\" | stats count() n" | jq -r '.n // 0') || drops=""
  log "DDL lines of the drop in VictoriaLogs: ${drops:-unreadable}"
  [ -n "$drops" ] && [ "$drops" -ge 2 ] 2>/dev/null || FAILS+=("VictoriaLogs holds ${drops:-no} DROP INDEX lines, 2 expected")
  plan=$(psql_quiet -d "$CATALOG" -c "EXPLAIN SELECT $COLUMNS_SQL FROM order_lines WHERE product_id = 1") || plan=""
  grep -q 'Seq Scan on order_lines' <<<"$plan" || FAILS+=("the select does not read the table sequentially")
  load_running || FAILS+=("a read load is not running at detection")
  cpu=$(docker stats --no-stream --format '{{.CPUPerc}}' "$PRIMARY" | tr -d '%') || cpu=""
  log "CPU of the primary container: ${cpu}%"
  EXTRA_JSON=$(jq -n -c --arg d "$T_DROP" --arg b "$BASE_MS" --arg s "$SLOW_MS" --arg l "$(secs "$T_DROP" "$T_DETECT")" --arg n "$CATALOG" --arg c "$cpu" \
    'def n: if . == "" then null else tonumber end;
    {dropped_at: $d, seconds_from_drop_to_both_alerts: ($l|n), catalog_database: $n, mean_ms_baseline: ($b|n), mean_ms_after_drop: ($s|n), primary_cpu_percent: ($c|n)}')
}
revert() { remove_all; }
run_scenario dropped-index
