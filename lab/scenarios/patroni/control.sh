#!/usr/bin/env bash
# Scenario control: no fault, the load client keeps running; pass = no alert but Watchdog, a synthetic alert delivered as firing and resolved (the Alertmanager sink is alive), PostgreSQL server log records of every instance in the window (the log path is alive), a db.server.top_query record of a marker statement from every instance and no ERROR/FATAL from otel_monitor in the server logs of any node, and a secret in DDL that does not reach the log store (ddl_canary_check; pgha only).
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=()
ALLOW=(ObenhubSinkProbe:)
SECONDS_LOAD=${CONTROL_SECONDS:-600}
inject() {
  sink_probe_start
  top_statements_mark "${NODES[@]}"
  # only where the servers log DDL and the adapter has psql_stdin (pgha; stage3 does not)
  if declare -F psql_stdin >/dev/null; then ddl_canary_mark "$(leader_name)"; fi
  log "no fault; load runs for ${SECONDS_LOAD}s"
  sleep "$SECONDS_LOAD"
}
revert() { :; }
extra_checks() {
  local out n
  sink_probe_check
  pg_log_records_check "${NODES[@]}"
  top_statements_check "${NODES[@]}"
  if declare -F psql_stdin >/dev/null; then ddl_canary_check; fi
  if ! out=$(vl "_time:>$T_START _time:<=$T_END service.name:=postgresql user:=otel_monitor error_severity:in(ERROR,FATAL,PANIC) | stats count() n"); then
    FAILS+=("ERROR/FATAL count: VictoriaLogs query failed")
    return 0
  fi
  n=$(printf '%s\n' "$out" | jq -r '.n') || n=""
  case "$n" in
    ''|*[!0-9]*) FAILS+=("ERROR/FATAL count: unparsable VictoriaLogs answer"); return 0 ;;
  esac
  log "monitoring-role ERROR/FATAL records in the window: $n"
  extra_set monitor_role_errors "$n"
  [ "$n" = 0 ] || FAILS+=("$n ERROR/FATAL records from otel_monitor in the server log")
}
run_scenario control
