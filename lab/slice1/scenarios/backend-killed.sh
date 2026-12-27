#!/usr/bin/env bash
# Scenario backend-killed: kill -9 of one idle client backend on pg-primary, what the kernel's OOM killer or a crash in an extension does. The postmaster survives, ends every other session, recovers from the WAL and starts its processes again within seconds, so nothing is absent and pg_postmaster_start_time() does not move. Expect PostgresRestarted for pg-primary. The scenario checks that the postmaster kept its start time and the checkpointer did not, and that the server logged exactly one crash restart. The alert resolves 5 minutes after the restart. The server's cumulative statistics are lost with the crash.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

APPNAME=obenhub-backend-killed
CRASH_RESTARTS_EXPECTED=1
EXPECT=("PostgresRestarted:pg-primary")
START_SQL="SELECT pg_postmaster_start_time() || '|' || backend_start FROM pg_stat_activity WHERE backend_type = 'checkpointer'"
BEFORE="" AFTER="" T_KILL="" RECOVERY_S=""
victim_pid() { psql_quiet -c "SELECT pid FROM pg_stat_activity WHERE application_name = '$APPNAME'"; }
victim_up() { [[ $(victim_pid) =~ ^[0-9]+$ ]]; }
restarted() { AFTER=$(psql_quiet -c "$START_SQL" 2>/dev/null) && [ -n "$AFTER" ] && [ "$AFTER" != "$BEFORE" ]; }
inject() {
  local pid
  BEFORE=$(psql_quiet -c "$START_SQL") && [ -n "$BEFORE" ] || return 1
  docker exec -d -e PGAPPNAME="$APPNAME" "$PRIMARY" psql -U postgres -X -q -c "SELECT pg_sleep(120)" || return 1
  wait_until 15 "the session to kill" victim_up || return 1
  pid=$(victim_pid)
  [[ $pid =~ ^[0-9]+$ ]] || return 1
  T_KILL=$(date +%s)
  log "kill -9 of backend $pid on pg-primary"
  docker exec "$PRIMARY" kill -9 "$pid" || return 1
  wait_until 90 "pg-primary recovered with new processes" restarted || return 1
  RECOVERY_S=$(($(date +%s) - T_KILL))
  log "recovered within ${RECOVERY_S} s"
}
after_detect() {
  EXTRA_JSON=$(jq -n -c --arg b "$BEFORE" --arg a "$AFTER" --argjson s "$RECOVERY_S" \
    '{postmaster_start: {before: ($b | split("|")[0]), after: ($a | split("|")[0])}, checkpointer_start: {before: ($b | split("|")[1]), after: ($a | split("|")[1])}, seconds_to_recover: $s}')
  [ "${BEFORE%%|*}" = "${AFTER%%|*}" ] || { FAILS+=("the postmaster was restarted too: ${BEFORE%%|*} -> ${AFTER%%|*}"); return 1; }
}
revert() {
  psql_quiet -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = '$APPNAME'" >/dev/null || return 1
  wait_until 180 "standby streaming again" is_streaming || return 1
  wait_until 180 "logical replication streaming again" logical_streaming
}
run_scenario backend-killed
