#!/usr/bin/env bash
# Scenario index-invalid (managed lab, port of lab/slice1/scenarios/index-invalid.sh): in the service's default database, create a table with a duplicate value and run CREATE UNIQUE INDEX CONCURRENTLY on it; the build fails on the duplicate and leaves an invalid index (PostgreSQL 18 docs, sql-createindex, "Building Indexes Concurrently"); expect PostgresInvalidIndex for pg-1. Timing, derived from the rule and the 5 minute slow tier (not measured here): detection 5 to 10 minutes plus one evaluation, DETECT_TIMEOUT 900 s; revert drops the table and with it the index, the alert resolves within about 6 minutes, RESOLVE_TIMEOUT 900 s. inject() proves with pg_index that the index exists and is invalid.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("PostgresInvalidIndex:$INSTANCE")
DETECT_TIMEOUT=900
RESOLVE_TIMEOUT=900
TABLE=obenhub_idx_invalid
INDEX=obenhub_idx_invalid_uq
series() { vm_query "max(last_over_time($1{\"service.instance.id\"=\"$INSTANCE\",\"postgresql.database.name\"=\"$MANAGED_LAB_DB\"}[10m]))"; }
invalid_index() { psql_p -c "SELECT count(*) FROM pg_index WHERE indexrelid = to_regclass('$INDEX') AND NOT indisvalid"; }
inject() {
  psql_p -c "DROP TABLE IF EXISTS $TABLE" -c "CREATE TABLE $TABLE (id int)" -c "INSERT INTO $TABLE VALUES (1), (1)" >/dev/null || return 1
  # expected to fail on the duplicate: that is the fault
  psql_p -c "CREATE UNIQUE INDEX CONCURRENTLY $INDEX ON $TABLE (id)" >/dev/null 2>&1
  [ "$(invalid_index)" = 1 ] || { FAILS+=("CREATE UNIQUE INDEX CONCURRENTLY left no invalid index $INDEX"); return 1; }
}
after_detect() {
  local v
  v=$(series postgresql.index.invalid.count)
  awk -v v="${v:-0}" 'BEGIN { exit !(v >= 1) }' \
    || { FAILS+=("postgresql.index.invalid.count for database $MANAGED_LAB_DB on $INSTANCE is '${v:-none}', not at least 1"); return 1; }
  extra_set invalid_indexes "$v"
}
revert() {
  psql_p -c "DROP TABLE IF EXISTS $TABLE" >/dev/null
}
run_scenario index-invalid
