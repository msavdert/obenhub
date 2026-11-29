#!/usr/bin/env bash
# Scenario index-invalid: in database app on the primary, create a table with a duplicate value and run CREATE UNIQUE INDEX CONCURRENTLY on it; the build fails on the duplicate and leaves an invalid index (PostgreSQL 18 docs, sql-createindex, "Building Indexes Concurrently": "the CREATE INDEX command will fail but leave behind an invalid index"); expect PostgresInvalidIndex for pg-primary. Timing, derived from the rule and the 5 minute slow tier (not yet measured): the first sample with the invalid index arrives within 5 minutes of the injection and the rule holds 5 minutes, so detection takes 5 to 10 minutes plus one evaluation (1 minute): DETECT_TIMEOUT is 900 s. Resolution: revert drops the table and with it the index; the next sample reads 0 within 5 minutes and last_over_time over 10 minutes returns it, so the alert resolves within about 6 minutes: RESOLVE_TIMEOUT 900 s. inject() proves with pg_index that the index exists and is invalid; after_detect checks the per-database value for app and that the standby, in recovery, reports no invalid-index series (it replays the table and index, so the catalog shows the same invalid index there). The table is created and dropped on the primary only (the publication names customers and orders, so logical replication is not touched).
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("PostgresInvalidIndex:pg-primary")
DETECT_TIMEOUT=900
RESOLVE_TIMEOUT=900
TABLE=obenhub_idx_invalid
INDEX=obenhub_idx_invalid_uq
series() { vm_query "max(last_over_time($1{\"service.instance.id\"=\"pg-primary\",\"postgresql.database.name\"=\"app\"}[10m]))"; }
invalid_index() { psql_pa -c "SELECT count(*) FROM pg_index WHERE indexrelid = to_regclass('$INDEX') AND NOT indisvalid"; }
inject() {
  psql_pa -c "DROP TABLE IF EXISTS $TABLE" -c "CREATE TABLE $TABLE (id int)" -c "INSERT INTO $TABLE VALUES (1), (1)" >/dev/null || return 1
  # expected to fail on the duplicate: that is the fault
  psql_pa -c "CREATE UNIQUE INDEX CONCURRENTLY $INDEX ON $TABLE (id)" >/dev/null 2>&1
  [ "$(invalid_index)" = 1 ] || { FAILS+=("CREATE UNIQUE INDEX CONCURRENTLY left no invalid index $INDEX"); return 1; }
}
after_detect() {
  local v
  v=$(series postgresql.index.invalid.count)
  awk -v v="${v:-0}" 'BEGIN { exit !(v >= 1) }' \
    || { FAILS+=("postgresql.index.invalid.count for database app on pg-primary is '${v:-none}', not at least 1"); return 1; }
  extra_set invalid_indexes "$v"
  [ -z "$(vm_query 'count(last_over_time(postgresql.index.invalid.count{"service.instance.id"="pg-standby"}[10m]))')" ] \
    || FAILS+=("the standby reports postgresql.index.invalid.count although it is in recovery")
}
revert() {
  psql_pa -c "DROP TABLE IF EXISTS $TABLE" >/dev/null
}
run_scenario index-invalid
