#!/usr/bin/env bash
# Scenario lock-blocked (managed lab, port of lab/slice1/scenarios/lock-blocked.sh): one background session takes ACCESS EXCLUSIVE on a scratch table of the default database and stays idle in its transaction; a second session waits for the table. Expect PostgresBlockedSessions for pg-1 (production limit: a wait over 120 s, held 30 s). Slice1 also expects PostgresIdleInTransaction and PostgresSnapshotHeldTooLong, which fire at 300 s and 1800 s with the production limits of this backend; the run reverts as soon as PostgresBlockedSessions is delivered (derived: about 3 to 4 minutes, so the blocker has been idle for less than 300 s; not measured here), so neither is expected. If the run is slower and the idle alert fires anyway, the run fails on it as an unexpected alert and says so. The waiter sets statement_timeout 0 first: the Supabase postgres role has 2 min (measured 2026-11-30), which would cancel the wait before the alert's 120 s limit plus its hold. The wait-event series with wait event type Lock must be above 0 during the block (after_detect, recorded as lock_wait_sessions).
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("PostgresBlockedSessions:$INSTANCE")
BLOCKER=managed-lock-blocker
WAITER=managed-lock-waiter
lock_count() { # granted|waiting
  local g=true; [ "$1" = waiting ] && g=false
  psql_p -c "SELECT count(*) FROM pg_locks WHERE locktype = 'relation' AND relation = 'obenhub_lock_scratch'::regclass AND granted = $g"
}
blocker_holds() { [ "$(lock_count granted)" -ge 1 ]; }
waiter_waits() { [ "$(lock_count waiting)" = 1 ]; }
scratch_dropped() { psql_p -c "SET lock_timeout = '3s'; DROP TABLE IF EXISTS obenhub_lock_scratch" >/dev/null; }
inject() {
  psql_p -c "DROP TABLE IF EXISTS obenhub_lock_scratch; CREATE TABLE obenhub_lock_scratch AS SELECT 1 AS id" >/dev/null || return 1
  bg_psql "$BLOCKER" 1204 'BEGIN; LOCK TABLE obenhub_lock_scratch IN ACCESS EXCLUSIVE MODE;' || return 1
  wait_until 30 "the blocker holds the lock" blocker_holds || return 1
  bg_psql "$WAITER" 1200 'SET statement_timeout = 0; SELECT count(*) FROM obenhub_lock_scratch;' || return 1
  wait_until 30 "one session waits for the scratch table" waiter_waits
}
lock_wait_series_seen() {
  local v; v=$(vm_query "sum(last_over_time({__name__=\"postgresql.client_session.count\", \"service.instance.id\"=\"$INSTANCE\", \"postgresql.wait_event.type\"=\"Lock\"}[1m]))")
  [ -n "$v" ] && awk -v v="$v" 'BEGIN { exit !(v > 0) }'
}
after_detect() {
  wait_until 90 "sessions with wait event type Lock in postgresql.client_session.count" lock_wait_series_seen \
    || { FAILS+=("postgresql.client_session.count shows no session with wait event type Lock during the block"); return 1; }
  extra_set lock_wait_sessions "$(vm_query "sum(last_over_time({__name__=\"postgresql.client_session.count\", \"service.instance.id\"=\"$INSTANCE\", \"postgresql.wait_event.type\"=\"Lock\"}[1m]))")"
}
revert() {
  terminate_app "$BLOCKER" "$WAITER"
  bg_kill
  wait_until 30 "scratch table dropped" scratch_dropped
}
run_scenario lock-blocked
