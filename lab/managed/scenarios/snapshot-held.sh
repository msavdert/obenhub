#!/usr/bin/env bash
# Scenario snapshot-held (managed lab, port of lab/slice1/scenarios/snapshot-held.sh): leave a repeatable-read transaction open (a background psql of this machine that sleeps in it); expect PostgresSnapshotHeldTooLong for pg-1. The deploy/compose backend carries the pack's production limit (no lab override): a snapshot older than 1800 s for 30 s, so the session lives 2400 s and DETECT_TIMEOUT is 2700 s (derived, not measured here); this is the longest scenario of the lab. The Supabase postgres role has statement_timeout 2 min (measured 2026-11-30), so the session sleeps in 24 statements of 100 s inside the one transaction, not in one pg_sleep: it is never idle in the transaction for more than the instant between two statements, so PostgresIdleInTransaction stays quiet.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("PostgresSnapshotHeldTooLong:$INSTANCE")
DETECT_TIMEOUT=2700
RESOLVE_TIMEOUT=900
APPNAME=managed-snapshot-held
session_up() { [ "$(psql_p -c "SELECT count(*) FROM pg_stat_activity WHERE application_name = '$APPNAME' AND backend_xmin IS NOT NULL")" = 1 ]; }
inject() {
  bg_psql "$APPNAME" 2500 "BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT 1 FROM pg_class LIMIT 1;
$(yes 'SELECT pg_sleep(100);' | head -n 24)" || return 1
  wait_until 30 "the snapshot session is up" session_up
}
revert() {
  terminate_app "$APPNAME"
  bg_kill
}
run_scenario snapshot-held
