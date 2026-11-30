#!/usr/bin/env bash
# Scenario autovacuum-off (managed lab, table part only; slice1 also sets autovacuum off with ALTER SYSTEM, which a managed service refuses: scenarios/not-applicable.<provider>.txt and the README say what was measured): create a table of the default database with the storage parameter autovacuum_enabled false; expect PostgresAutovacuumTableDisabled for pg-1. Timing, derived from the rule and the 5 minute slow tier (not measured here): the rule holds 15 minutes, so it fires 15 to 20 minutes after the injection plus one evaluation: DETECT_TIMEOUT 1500 s; after revert (table dropped) the next sample reads 0 within 5 minutes: RESOLVE_TIMEOUT 900 s.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("PostgresAutovacuumTableDisabled:$INSTANCE")
DETECT_TIMEOUT=1500
RESOLVE_TIMEOUT=900
TABLE=obenhub_av_disabled
inject() {
  psql_p -c "DROP TABLE IF EXISTS $TABLE" -c "CREATE TABLE $TABLE (id int) WITH (autovacuum_enabled = false)" \
    -c "INSERT INTO $TABLE SELECT generate_series(1, 10)" >/dev/null
}
after_detect() {
  local v
  v=$(vm_query "max(last_over_time(postgresql.autovacuum.disabled_table.count{\"service.instance.id\"=\"$INSTANCE\",\"postgresql.database.name\"=\"$MANAGED_LAB_DB\"}[10m]))")
  [ "${v:-0}" -ge 1 ] || FAILS+=("postgresql.autovacuum.disabled_table.count for database $MANAGED_LAB_DB is '${v:-none}', not at least 1")
}
revert() { psql_p -c "DROP TABLE IF EXISTS $TABLE" >/dev/null; }
run_scenario autovacuum-off
