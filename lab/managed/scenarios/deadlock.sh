#!/usr/bin/env bash
# Scenario deadlock (managed lab, port of lab/slice1/scenarios/deadlock.sh): two sessions of this machine update two rows of a scratch table of the default database in opposite order; PostgreSQL aborts one after deadlock_timeout. Expect PostgresDeadlocks for pg-1 (the Collector reads postgresql.deadlocks for the database it is configured with). The alert covers a 5 minute window, so it resolves about 5 minutes after the deadlock.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("PostgresDeadlocks:$INSTANCE")
deadlocks() { psql_p -c "SELECT deadlocks FROM pg_stat_database WHERE datname = current_database()"; }
deadlock_counted() { [ "$(deadlocks)" -gt "$before" ]; }
inject() {
  local after p1 p2
  psql_p -c "DROP TABLE IF EXISTS obenhub_deadlock_scratch; CREATE TABLE obenhub_deadlock_scratch AS SELECT g AS id, 0 AS v FROM generate_series(1, 2) g" >/dev/null || return 1
  before=$(deadlocks) || return 1
  psql "$(conninfo)" -X -q -c "BEGIN; UPDATE obenhub_deadlock_scratch SET v = 1 WHERE id = 1; SELECT pg_sleep(2); UPDATE obenhub_deadlock_scratch SET v = 1 WHERE id = 2; COMMIT" >/dev/null 2>&1 &
  p1=$!
  psql "$(conninfo)" -X -q -c "BEGIN; UPDATE obenhub_deadlock_scratch SET v = 2 WHERE id = 2; SELECT pg_sleep(2); UPDATE obenhub_deadlock_scratch SET v = 2 WHERE id = 1; COMMIT" >/dev/null 2>&1 &
  p2=$!
  wait "$p1" "$p2"
  # the counter is flushed by the backends asynchronously: poll for it
  wait_until 30 "pg_stat_database.deadlocks rises" deadlock_counted
  after=$(deadlocks) || return 1
  log "pg_stat_database.deadlocks for $MANAGED_LAB_DB: $before -> $after"
  [ "$after" -gt "$before" ]
}
revert() { psql_p -c "DROP TABLE IF EXISTS obenhub_deadlock_scratch" >/dev/null; }
run_scenario deadlock
