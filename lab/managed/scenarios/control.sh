#!/usr/bin/env bash
# Scenario control (managed lab, port of lab/slice1/scenarios/control.sh): no fault, a bounded pgbench load from this machine (a container of the PostgreSQL image stage3 pins, scale 4 is about 60 MB of data, two clients, removed in revert, sized for a 500 MB free service); pass = no alert but Watchdog and a synthetic alert delivered as firing and resolved (the Alertmanager sink is alive). The two log checks of slice1's control (database log records in the window, no ERROR/FATAL from the monitoring role) do not apply: no server log reaches the backend of a managed service.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=()
ALLOW=(ObenhubSinkProbe:)
SECONDS_LOAD=${CONTROL_SECONDS:-600}
SCALE=4
BENCH_C=obenhub-managed-lab-pgbench
BENCH_CREATED=0   # set just before pgbench -i: revert drops the tables only when this run created them
BENCH_TABLES='pgbench_accounts, pgbench_branches, pgbench_history, pgbench_tellers'
# pgbench of the pinned image, as the admin role; the password is PGPASSWORD of this environment, passed by name
pgbench_run() {
  docker run --rm --name "$BENCH_C" --network "$MANAGED_LAB_NETWORK" --user "$(id -u):$(id -g)" -e PGPASSWORD -e PGSSLMODE=verify-full -e PGSSLROOTCERT=/ca.crt \
    -v "$MANAGED_LAB_CA:/ca.crt:ro" "$MANAGED_LAB_PGBENCH_IMAGE" pgbench -h "$MANAGED_LAB_HOST" -p "$MANAGED_LAB_PORT" -U "$MANAGED_LAB_ADMIN_USER" "$@" "$MANAGED_LAB_DB"
}
inject() {
  sink_probe_start
  [ "$(psql_p -c "SELECT count(*) FROM pg_class WHERE relname LIKE 'pgbench\_%'")" = 0 ] \
    || { FAILS+=("tables named pgbench_* exist in $MANAGED_LAB_DB: the run never touches what it did not create"); return 1; }
  BENCH_CREATED=1
  pgbench_run -i -s "$SCALE" -q >/dev/null 2>&1 || return 1
  extra_set pgbench_scale "$SCALE"
  extra_set pgbench_data_bytes "$(psql_p -c "SELECT sum(pg_total_relation_size(c.oid)) FROM pg_class c WHERE c.relname LIKE 'pgbench\_%' AND c.relkind = 'r'")"
  log "pgbench for ${SECONDS_LOAD}s"
  # in the background and waited for: bash runs a signal trap only when the foreground command returns, and the
  # container would keep the load running to its end before the revert (measured with a sleeping container, 2026-11-30)
  pgbench_run -c 2 -j 1 -T "$SECONDS_LOAD" -P 60 >&2 &
  wait $!
}
revert() {
  docker rm -f "$BENCH_C" >/dev/null 2>&1
  [ "$BENCH_CREATED" = 0 ] || psql_p -c "DROP TABLE IF EXISTS $BENCH_TABLES" >/dev/null
}
extra_checks() { sink_probe_check; }
run_scenario control
