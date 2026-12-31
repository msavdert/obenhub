#!/usr/bin/env bash
# Scenario lock-blocked: one session takes ACCESS EXCLUSIVE on a scratch table in database postgres and stays idle in its transaction; a second session waits for the table. Expect PostgresBlockedSessions for pg-primary, and two more alerts that any realistic blocker brings with it. PostgresIdleInTransaction for pg-primary: the blocker is by nature a session idle in a transaction (warning after 60 s idle). PostgresSnapshotHeldTooLong for pg-primary: a plain SELECT gets its snapshot before parse analysis, which is where the table lock is requested, so the waiter holds backend_xmin while it waits and snapshot.oldest_age rises past 120 s (observed in VictoriaMetrics during the development runs of 2026-11-08; the run record of a rerun will show it). run_scenario waits for every EXPECT entry before it reverts, so the run is deterministic, not a race against the thresholds. The wait-event series with wait event type Lock must be above 0 during the block (after_detect, recorded as lock_wait_sessions). after_detect also requires the lock records of the blocker and the waiter and an activity sample of the waiter in VictoriaLogs (its long statement ends in FOR UPDATE, which the record must name, and the blocker's record says that it came over the local socket and when) and a diagnosis event that names both.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("PostgresBlockedSessions:pg-primary" "PostgresIdleInTransaction:pg-primary" "PostgresSnapshotHeldTooLong:pg-primary")
BLOCKER=slice1-otter-a
WAITER=slice1-otter-b
# longer than the 200 characters a lock record keeps, so its row lock is only in postgresql.lock.clause
LONG_SELECT="SELECT id, '$(printf 'x%.0s' $(seq 200))' AS padding FROM obenhub_otter FOR UPDATE"
# polls instead of fixed sleeps: wait_until (lib-core.sh) retries every 5 s up to a deadline
lock_count() { # granted|waiting
  local g=true; [ "$1" = waiting ] && g=false
  psql_p -c "SELECT count(*) FROM pg_locks WHERE locktype = 'relation' AND relation = 'obenhub_otter'::regclass AND granted = $g"
}
blocker_holds() { [ "$(lock_count granted)" -ge 1 ]; }
# exactly one waiter on the scratch table: a session of the lab (or autovacuum) waiting on another table does not count
waiter_waits() { [ "$(lock_count waiting)" = 1 ]; }
scratch_dropped() { psql_p -c "SET lock_timeout = '3s'; DROP TABLE IF EXISTS obenhub_otter" >/dev/null; }
inject() {
  psql_p -c "DROP TABLE IF EXISTS obenhub_otter; CREATE TABLE obenhub_otter AS SELECT 1 AS id" >/dev/null || return 1
  docker exec -d -e PGAPPNAME="$BLOCKER" "$PRIMARY" sh -c \
    "{ echo 'BEGIN; LOCK TABLE obenhub_otter IN ACCESS EXCLUSIVE MODE;'; sleep 1204; } | psql -U postgres -X -q -o /dev/null" || return 1
  wait_until 30 "the blocker holds the lock" blocker_holds || return 1
  docker exec -d -e PGAPPNAME="$WAITER" "$PRIMARY" timeout 1200 psql -U postgres -X -q -o /dev/null \
    -c "$LONG_SELECT" || return 1
  wait_until 30 "one session waits for the scratch table" waiter_waits
}
# the wait-event metric shows the lock wait: sessions with wait event type Lock on the primary
lock_wait_series_seen() {
  local v; v=$(vm_query 'sum(last_over_time({__name__="postgresql.client_session.count", "service.instance.id"="pg-primary", "postgresql.wait_event.type"="Lock"}[1m]))')
  [ -n "$v" ] && awk -v v="$v" 'BEGIN { exit !(v > 0) }'
}
# lock records (queries-locks.yaml) of pg-primary since the injection: ROLE APPLICATION
lock_records() {
  vl_count "_time:>$T_INJECT service.instance.id:=pg-primary postgresql.lock.role:=$1 postgresql.application_name:=$2"
}
lock_records_seen() {
  # the blocker is a psql in the container: port -1, the local socket, and the start of its session
  [ "$(lock_records blocker "$BLOCKER network.peer.port:=\"-1\" postgresql.backend.connection.start:*")" -ge 1 ] && [ "$(lock_records waiter "$WAITER postgresql.lock.clause:=\"FOR UPDATE\"")" -ge 1 ]
}
# activity samples (queries-activity.yaml) of the waiter: active, waiting for a lock. No query id: the lock is taken before it is computed.
activity_records() {
  vl_count "_time:>$T_INJECT service.instance.id:=pg-primary postgresql.activity.session.count:=1 postgresql.state:=active postgresql.wait_event.type:=Lock postgresql.wait_event.name:=relation db.namespace:=postgres"
}
activity_records_seen() { [ "$(activity_records)" -ge 1 ]; }
# the diagnosis event of PostgresBlockedSessions, built now, names the blocker and the row lock of the waiter
event_names_blocker() {
  local at; at=$(jq -r '.["PostgresBlockedSessions:pg-primary"] // empty' <<<"$DETECTED_AT")
  [ -n "$at" ] || return 1
  VM=$VM VL=$VL VMALERT=$VMALERT VMALERT_LOGS=$VMALERT_LOGS python3 -I "$LAB_DIR/../../agent/event/build.py" \
    --lab slice1 --alertname PostgresBlockedSessions --instance pg-primary --at "$at" \
    | jq -e --arg a "$BLOCKER" --arg w "$WAITER" '.blocking_sessions.sessions | any(.[]; .role == "blocker" and .application == $a)
        and any(.[]; .role == "waiter" and .application == $w and .lock_clause == "FOR UPDATE")' >/dev/null
}
after_detect() {
  wait_until 90 "lock records of the blocker and the waiter in VictoriaLogs" lock_records_seen \
    || { FAILS+=("VictoriaLogs has no blocker record of $BLOCKER with its socket and session start, or no waiter record of $WAITER with the clause FOR UPDATE, for pg-primary"); return 1; }
  extra_set lock_blocker_records "$(lock_records blocker "$BLOCKER")"
  extra_set lock_waiter_records "$(lock_records waiter "$WAITER")"
  wait_until 60 "an activity sample of the waiter in VictoriaLogs" activity_records_seen \
    || { FAILS+=("VictoriaLogs has no activity sample of one active session that waits for a relation lock"); return 1; }
  extra_set activity_lock_records "$(activity_records)"
  event_names_blocker || { FAILS+=("the diagnosis event of PostgresBlockedSessions does not name $BLOCKER as blocker, or not FOR UPDATE for $WAITER"); return 1; }
  extra_set event_names_blocker true
  wait_until 90 "sessions with wait event type Lock in postgresql.client_session.count" lock_wait_series_seen \
    || { FAILS+=("postgresql.client_session.count shows no session with wait event type Lock during the block"); return 1; }
  extra_set lock_wait_sessions "$(vm_query 'sum(last_over_time({__name__="postgresql.client_session.count", "service.instance.id"="pg-primary", "postgresql.wait_event.type"="Lock"}[1m]))')"
}
revert() {
  psql_p -c "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE application_name IN ('$BLOCKER', '$WAITER')" >/dev/null
  docker exec "$PRIMARY" pkill -f 'sleep 1204' 2>/dev/null
  wait_until 30 "scratch table dropped" scratch_dropped
}
run_scenario lock-blocked
