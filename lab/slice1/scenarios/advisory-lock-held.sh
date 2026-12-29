#!/usr/bin/env bash
# Scenario advisory-lock-held: what an application does that lost track of a session lock. One session in database app takes pg_advisory_lock and then stays idle, outside a transaction, with psql kept open; a session-level advisory lock is held until it is released or the session ends (PostgreSQL 19 docs, explicit-locking, "Advisory Locks"). A second session asks for the same key with pg_try_advisory_lock and gets false without waiting (functions-admin), which inject() requires and records, so no session waits and PostgresBlockedSessions stays silent. Expect PostgresAdvisoryLockHeld for pg-primary: the lab limit is 60 s and the rule takes the lowest value over 45 s, so detection takes about 2 minutes (derived, not measured); DETECT_TIMEOUT is 300 s. after_detect requires postgresql.advisory_lock.idle_hold_age of pg-primary above the limit. The revert ends only the holder, found by its application_name; the lock goes with the session.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("PostgresAdvisoryLockHeld:pg-primary")
DETECT_TIMEOUT=300
RESOLVE_TIMEOUT=300
HOLDER=slice1-advisory-lock-holder
# advisory keys are local to a database (PostgreSQL 19 docs, view-pg-locks); the number means nothing
KEY=4200001
holder_count() { # extra condition on a (pg_stat_activity)
  psql_p -c "SELECT count(*) FROM pg_locks l JOIN pg_stat_activity a USING (pid) WHERE l.locktype = 'advisory' AND l.granted AND a.application_name = '$HOLDER' $1"
}
holder_idle() { [ "$(holder_count "AND a.state = 'idle'")" = 1 ]; }
holder_gone() { [ "$(psql_p -c "SELECT count(*) FROM pg_stat_activity WHERE application_name = '$HOLDER'")" = 0 ]; }
inject() {
  local got
  docker exec -d -e PGAPPNAME="$HOLDER" "$PRIMARY" sh -c \
    "{ echo 'SELECT pg_advisory_lock($KEY);'; sleep 1208; } | psql -U postgres -X -q -o /dev/null -d app" || return 1
  wait_until 30 "the holder is idle with the advisory lock" holder_idle || return 1
  got=$(psql_pa -c "SELECT pg_try_advisory_lock($KEY)") || return 1
  [ "$got" = f ] || { FAILS+=("pg_try_advisory_lock of a second session returned '$got', not f"); return 1; }
  extra_set second_session_got_lock false
}
hold_age() { vm_query 'max(last_over_time(postgresql.advisory_lock.idle_hold_age{"service.instance.id"="pg-primary"}[1m]))'; }
after_detect() {
  local v
  v=$(hold_age)
  awk -v v="${v:-0}" 'BEGIN { exit !(v > 60) }' \
    || { FAILS+=("postgresql.advisory_lock.idle_hold_age on pg-primary is '${v:-none}', not above 60"); return 1; }
  extra_set idle_hold_age_seconds "$v"
}
revert() {
  psql_p -c "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE application_name = '$HOLDER'" >/dev/null
  docker exec "$PRIMARY" pkill -f 'sleep 1208' 2>/dev/null
  wait_until 30 "the holder of the advisory lock gone" holder_gone
}
run_scenario advisory-lock-held
