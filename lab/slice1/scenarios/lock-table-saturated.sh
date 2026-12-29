#!/usr/bin/env bash
# Scenario lock-table-saturated: one session on the primary takes 11000 session-level advisory locks (pg_advisory_lock over generate_series, each a distinct object in the shared lock table, never a fast-path lock; PostgreSQL 18 docs, explicit-locking, "Advisory Locks": advisory locks and regular locks are stored in the same shared memory pool sized by max_locks_per_transaction and max_connections) against the lab's capacity of 13056 (max_locks_per_transaction 128 * (max_connections 100 + max_prepared_transactions 2)), 84 %; expect PostgresLockTableSaturation for pg-primary (default limit 0.8, held 2 minutes). Advisory locks instead of many tables: no catalog churn and nothing to drop, the locks go with the session; session level instead of transaction level so that the session is idle, not idle in transaction, and holds no snapshot (the lab's PostgresIdleInTransaction and PostgresSnapshotHeldTooLong limits are 60 s and 120 s). No ALTER SYSTEM and no restart. Timing, derived from the rule: the 15 s collection sees the locks within 15 s, the rule holds them 2 minutes: detection takes about 2 minutes 15 seconds plus one evaluation (15 s): DETECT_TIMEOUT is 300 s. Resolution: revert terminates the session, the next 15 s sample reads a small count and the alert resolves within about 30 s: RESOLVE_TIMEOUT 300 s. inject() proves with pg_locks that the session holds the locks and that the share is above 0.8 and below 0.95 (lock-blocked and the checks of other scenarios need free entries); after_detect checks the series. The standby has its own lock table and is not touched.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("PostgresLockTableSaturation:pg-primary")
# the holder is idle with its advisory locks for longer than the lab's advisory_lock_idle_age limit of 60 s
ALLOW=("PostgresAdvisoryLockHeld:pg-primary")
DETECT_TIMEOUT=300
RESOLVE_TIMEOUT=300
HOLDER=slice1-lock-table-holder
LOCKS=11000
advisory_count() { psql_p -c "SELECT count(*) FROM pg_locks pl JOIN pg_stat_activity a USING (pid) WHERE pl.locktype = 'advisory' AND a.application_name = '$HOLDER'"; }
holder_holds() { [ "$(advisory_count)" = "$LOCKS" ]; }
share() { vm_query 'max(last_over_time(postgresql.lock_table.entry.count{"service.instance.id"="pg-primary"}[1m]) / last_over_time(postgresql.lock_table.entry.limit{"service.instance.id"="pg-primary"}[1m]))'; }
inject() {
  local cap
  docker exec -d -e PGAPPNAME="$HOLDER" "$PRIMARY" sh -c \
    "{ echo 'SELECT count(pg_advisory_lock(g)) FROM generate_series(1, $LOCKS) g;'; sleep 1207; } | psql -U postgres -X -q -o /dev/null" || return 1
  wait_until 60 "the holder holds $LOCKS advisory locks" holder_holds || return 1
  cap=$(psql_p -c "SELECT current_setting('max_locks_per_transaction')::int * (current_setting('max_connections')::int + current_setting('max_prepared_transactions')::int)") || return 1
  awk -v l="$LOCKS" -v c="$cap" 'BEGIN { exit !(l / c > 0.8 && l / c < 0.95) }' \
    || { FAILS+=("$LOCKS advisory locks are not between 80 % and 95 % of the lock table capacity $cap (the lab's max_locks_per_transaction or max_connections changed)"); return 1; }
  extra_set lock_table_capacity "$cap"
}
after_detect() {
  local v
  v=$(share)
  awk -v v="${v:-0}" 'BEGIN { exit !(v >= 0.8 && v < 0.95) }' \
    || { FAILS+=("postgresql.lock_table.entry.count over .limit on pg-primary is '${v:-none}', not between 0.8 and 0.95"); return 1; }
  extra_set lock_table_share "$v"
}
revert() {
  psql_p -c "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE application_name = '$HOLDER'" >/dev/null
  docker exec "$PRIMARY" pkill -f 'sleep 1207' 2>/dev/null
  return 0
}
run_scenario lock-table-saturated
