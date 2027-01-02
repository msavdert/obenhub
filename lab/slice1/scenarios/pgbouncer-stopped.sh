#!/usr/bin/env bash
# Scenario pgbouncer-stopped: stop the PgBouncer container; expect PgbouncerTargetAbsent for pgbouncer only (the pool alert must stay quiet and no PostgreSQL target may be reported absent).
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

HOLD_AFTER_DETECT=60   # seconds; no other alert may follow
EXPECT=("PgbouncerTargetAbsent:pgbouncer")
inject() { dc stop pgbouncer >/dev/null; }
revert() { dc start pgbouncer >/dev/null && wait_until 120 "pgbouncer answering again" pgb_console "SHOW VERSION"; }
# the reason must be readable where the alert's reader looks: PgBouncer's own shutdown line in VictoriaLogs
# (packs/pgbouncer/otelcol-log.yaml)
extra_checks() {
  local n
  n=$(vl_count "_time:>$T_INJECT service.name:=pgbouncer service.instance.id:=pgbouncer error_severity:=LOG \"got SIGTERM, shutting down\"") || n=0
  extra_set pgbouncer_shutdown_lines "$n"
  [ "$n" -ge 1 ] || FAILS+=("no PgBouncer shutdown line in VictoriaLogs")
}
run_scenario pgbouncer-stopped
