#!/usr/bin/env bash
# Scenario lock-blocked: on the leader one session takes ACCESS EXCLUSIVE on a scratch table in database postgres and sleeps in its transaction; a second session waits for the table. Expect PostgresBlockedSessions and PostgresSnapshotHeldTooLong for the leader (both sessions hold a snapshot). after_detect requires the lock records of both, the waiter's naming the blocker's process id and the row lock of its long statement (FOR UPDATE). slice1 has its own version, which also checks the wait events, an activity sample and the diagnosis event.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

L=""
CLIENTS=()
BLOCKER=obenhub-lock-blocker
WAITER=obenhub-lock-waiter
TABLE=obenhub_lock_scratch
# longer than the 200 characters a lock record keeps, so its row lock is only in postgresql.lock.clause
LONG_SELECT="SELECT id, '$(printf 'x%.0s' $(seq 200))' AS padding FROM $TABLE FOR UPDATE"
lock_count() { # true|false: granted
  psql_n "$L" -c "SELECT count(*) FROM pg_locks WHERE locktype = 'relation' AND relation = '$TABLE'::regclass AND granted = $1"
}
blocker_holds() { [ "$(lock_count true)" -ge 1 ]; }
waiter_waits() { [ "$(lock_count false)" = 1 ]; }
# ends the two sessions, then drops the table; retried, for a session that connected late
scratch_dropped() {
  psql_n "$L" -c "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE application_name IN ('$BLOCKER', '$WAITER')" \
    -c "SET lock_timeout = '3s'" -c "DROP TABLE IF EXISTS $TABLE" >/dev/null
}
inject() {
  L=$(leader_name) && [ -n "$L" ] || return 1
  EXPECT=("PostgresBlockedSessions:$L" "PostgresSnapshotHeldTooLong:$L")
  scratch_dropped || return 1
  psql_n "$L" -c "CREATE TABLE $TABLE AS SELECT 1 AS id" >/dev/null || return 1
  psql_n "$L" -c "SET application_name = '$BLOCKER'" -c "BEGIN" -c "LOCK TABLE $TABLE IN ACCESS EXCLUSIVE MODE" \
    -c "SELECT pg_sleep(1200)" >/dev/null 2>&1 &
  CLIENTS+=("$!")
  wait_until 30 "the blocker holds the lock" blocker_holds || return 1
  psql_n "$L" -c "SET application_name = '$WAITER'" -c "SET statement_timeout = '1200s'" -c "$LONG_SELECT" >/dev/null 2>&1 &
  CLIENTS+=("$!")
  wait_until 30 "one session waits for the scratch table" waiter_waits
}
pid_of() { psql_n "$L" -c "SELECT pid FROM pg_stat_activity WHERE application_name = '$1'"; }
records() { vl_count "_time:>$T_INJECT service.instance.id:=\"$L\" postgresql.application_name:=\"$1\" $2"; }
chain_seen() {
  [ "$(records "$BLOCKER" "postgresql.lock.role:=blocker postgresql.pid:=\"$BPID\"")" -ge 1 ] \
    && [ "$(records "$WAITER" "postgresql.lock.role:=waiter postgresql.blocking.pids:=\"{$BPID}\" postgresql.lock.clause:=\"FOR UPDATE\"")" -ge 1 ]
}
after_detect() {
  BPID=$(pid_of "$BLOCKER") && [ -n "$BPID" ] || { FAILS+=("the blocker's session is gone"); return 1; }
  wait_until 90 "lock records of the blocker and of the waiter that names it" chain_seen \
    || { FAILS+=("VictoriaLogs has no blocker record of $BLOCKER, or no waiter record that names its pid $BPID and the clause FOR UPDATE, for $L"); return 1; }
  extra_set lock_blocker_records "$(records "$BLOCKER" postgresql.lock.role:=blocker)"
  extra_set lock_waiter_records "$(records "$WAITER" postgresql.lock.role:=waiter)"
}
revert() {
  [ -n "$L" ] || return 0
  local c
  # the clients on this side first, so that none can still connect
  for c in ${CLIENTS[@]+"${CLIENTS[@]}"}; do
    pkill -P "$c" 2>/dev/null
    kill "$c" 2>/dev/null
    wait "$c" 2>/dev/null
  done
  wait_until 30 "scratch table dropped" scratch_dropped
}
run_scenario lock-blocked
