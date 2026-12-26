#!/usr/bin/env bash
# Scenario recovery-conflict: eight sessions on the standby read a scratch table of database app in a REPEATABLE READ transaction, seven then sit idle in it and one runs on; the primary deletes the rows and vacuums. Replay waits max_standby_streaming_delay (30 s), then ends the seven sessions (FATAL) and cancels the eighth (ERROR), all with SQLSTATE 40001. Expect PostgresRecoveryConflicts for pg-standby and nothing else: after_detect requires more than 5 of the FATAL lines in VictoriaLogs, the count at which PostgresFatalErrors would fire if it did not leave the code out.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("PostgresRecoveryConflicts:pg-standby")
READER=slice1-conflict-reader
TABLE=obenhub_conflict_scratch
psql_sb() { psql_s -d app "$@"; }
table_on_standby() { [ "$(psql_sb -c "SELECT count(*) FROM $TABLE" 2>/dev/null)" = 1000 ]; }
# every reader holds its snapshot; idle ones have finished their SELECT
readers_ready() {
  [ "$(psql_s -c "SELECT count(*) FROM pg_stat_activity WHERE application_name = '$READER' AND backend_xmin IS NOT NULL AND (state = 'idle in transaction' OR query LIKE '%pg_sleep%')")" = 8 ]
}
conflicts() { psql_s -c "SELECT confl_snapshot FROM pg_stat_database_conflicts WHERE datname = 'app'"; }
conflicts_counted() { [ "$(conflicts)" -ge $((before + 8)) ]; }
fatal_lines() {
  vl_count "_time:>$T_INJECT service.name:=postgresql service.instance.id:=pg-standby error_severity:=FATAL state_code:=40001"
}
fatal_lines_seen() { [ "$(fatal_lines)" -gt 5 ]; }
inject() {
  local before
  before=$(conflicts) || return 1
  psql_pa -c "DROP TABLE IF EXISTS $TABLE; CREATE TABLE $TABLE AS SELECT g AS id FROM generate_series(1, 1000) g" >/dev/null || return 1
  wait_until 30 "the scratch table is on the standby" table_on_standby || return 1
  docker exec -d -e PGAPPNAME="$READER" "$STANDBY" sh -c "
    for i in 1 2 3 4 5 6 7; do
      { echo 'BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT count(*) FROM $TABLE;'; sleep 304; } | psql -U postgres -d app -X -q -o /dev/null &
    done
    psql -U postgres -d app -X -q -o /dev/null -c 'BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT count(*) FROM $TABLE; SELECT pg_sleep(304)' &
    wait" || return 1
  wait_until 30 "eight sessions of the standby hold a snapshot" readers_ready || return 1
  psql_pa -c "DELETE FROM $TABLE" -c "VACUUM $TABLE" >/dev/null || return 1
  wait_until 90 "replay ended all eight sessions' transactions" conflicts_counted
}
after_detect() {
  wait_until 60 "more than 5 FATAL lines with SQLSTATE 40001 in VictoriaLogs" fatal_lines_seen \
    || { FAILS+=("VictoriaLogs has $(fatal_lines) FATAL lines with SQLSTATE 40001 of pg-standby, want more than 5"); return 1; }
  extra_set fatal_40001_records "$(fatal_lines)"
}
revert() {
  local rc=0
  psql_s -c "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE application_name = '$READER'" >/dev/null || rc=1
  docker exec "$STANDBY" pkill -f 'sleep 304' 2>/dev/null
  psql_pa -c "DROP TABLE IF EXISTS $TABLE" >/dev/null || rc=1
  return $rc
}
run_scenario recovery-conflict
