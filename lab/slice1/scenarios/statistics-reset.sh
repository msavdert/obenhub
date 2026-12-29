#!/usr/bin/env bash
# Scenario statistics-reset: somebody runs pg_stat_reset() in a database while the server runs on, which also clears the counters autovacuum decides by (PostgreSQL 19 docs, monitoring-stats, "Statistics Functions"). The database is a scratch one of the scenario, not app: a reset there would take the dead and changed rows autovacuum has counted in app, which the slow tier reads and other scenarios build on, and would leave a young stats_reset behind after the revert. Expect PostgresStatisticsReset for pg-primary: the query runs every 15 s and the rule has no hold time, so detection should take under a minute (derived, not measured); DETECT_TIMEOUT is 180 s. after_detect requires postgresql.database.stats_reset_age of the scratch database below 300 s and no young one for app. The revert drops the database, and its series with it.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("PostgresStatisticsReset:pg-primary")
DETECT_TIMEOUT=180
RESOLVE_TIMEOUT=300
DB=statistics_reset_scratch
# DROP DATABASE asks for one checkpoint, which stays below PostgresCheckpointsRequested; FORCE ends a session left over
drop_scratch() { psql_quiet -d postgres -c "DROP DATABASE IF EXISTS $DB WITH (FORCE)" >/dev/null; }
reset_age() { # DATABASE
  vm_query "max(last_over_time(postgresql.database.stats_reset_age{\"service.instance.id\"=\"pg-primary\",\"postgresql.database.name\"=\"$1\"}[1m]))"
}
inject() {
  drop_scratch || { FAILS+=("cannot drop database $DB left over from an earlier run"); return 1; }
  psql_quiet -d postgres -c "CREATE DATABASE $DB" >/dev/null || { FAILS+=("cannot create database $DB"); return 1; }
  psql_quiet -d "$DB" -c "SELECT pg_stat_reset()" >/dev/null || { FAILS+=("pg_stat_reset() in $DB failed"); return 1; }
}
after_detect() {
  local v app
  v=$(reset_age "$DB")
  awk -v v="${v:-}" 'BEGIN { exit !(v != "" && v + 0 < 300) }' \
    || { FAILS+=("postgresql.database.stats_reset_age of $DB on pg-primary is '${v:-none}', not below 300"); return 1; }
  app=$(reset_age app)
  awk -v v="${app:-}" 'BEGIN { exit !(v == "" || v + 0 >= 300) }' \
    || { FAILS+=("the statistics of database app were reset $app s ago, which this scenario must not do"); return 1; }
  extra_set stats_reset_age_seconds "$v"
}
revert() { drop_scratch; }
run_scenario statistics-reset
