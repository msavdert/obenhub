#!/usr/bin/env bash
# Scenario idle-in-transaction (managed lab, port of lab/slice1/scenarios/idle-in-transaction.sh): leave a read committed transaction idle (BEGIN; SELECT 1; then nothing) in a background psql of this machine; expect PostgresIdleInTransaction for pg-1. The deploy/compose backend carries the pack's production limits (no lab override): the warning tier fires above 300 s idle, the critical above 1800 s. This scenario waits for the warning only (EXPECT matches alertname and instance, so the first firing record ends the wait) and reverts then: the session is idle for about 6 to 7 minutes (derived, not measured here), so DETECT_TIMEOUT is 900 s. The critical tier is not exercised.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("PostgresIdleInTransaction:$INSTANCE")
DETECT_TIMEOUT=900
APPNAME=managed-idle-in-transaction
idle_session() { [ "$(psql_p -c "SELECT count(*) FROM pg_stat_activity WHERE application_name = '$APPNAME' AND state = 'idle in transaction' AND backend_xmin IS NULL AND backend_xid IS NULL")" = 1 ]; }
inject() {
  bg_psql "$APPNAME" 1203 'BEGIN; SELECT 1;' || return 1
  wait_until 30 "the session is idle in transaction" idle_session
}
revert() {
  terminate_app "$APPNAME"
  bg_kill
}
run_scenario idle-in-transaction
