#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2034
# Adapter of the managed lab (lab/managed/) for the shared fault scenario
# machinery in lab/scenarios/lib-core.sh (its header lists what an adapter
# provides). Source it from a scenario; do not run it. A scenario defines
# EXPECT, inject() and revert() and calls run_scenario.
#
# The database is a provider's managed service reached over the internet, so
# psql_p / psql_pa run psql on this machine as the provider's admin role with
# sslmode=verify-full; there is no docker exec into a database. Everything the
# scenarios need comes from the environment of lab/managed/run.sh (provider,
# endpoint, CA file, backend URLs and containers, the admin password as
# PGPASSWORD); started on its own the adapter stops. Sessions that must stay
# open are background psql processes on this machine (bg_psql), killed by
# bg_kill in revert. No server log reaches the backend (the Collector cannot
# read a managed service's log), so there is no lab_final_checks and
# CRASH_RESTARTS is null.
#
# Every record carries provider, pg_version and endpoint_kind in "extra", so a
# scenario must add to it with extra_set, never assign EXTRA_JSON.
#
# Needs: psql, docker, curl, jq, a lab started by lab/managed/run.sh.

SC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAB_DIR="$(cd "$SC_DIR/.." && pwd)"
REPO_DIR="$(cd "$LAB_DIR/../.." && pwd)"
: "${MANAGED_LAB_PROVIDER:?run this through lab/managed/run.sh (it starts the service, the backend and the Collector)}"
PROVIDER=$MANAGED_LAB_PROVIDER
# not results/runs.jsonl: scripts/check-evidence.sh discovers labs by that name (README of the lab)
RESULTS="$LAB_DIR/results/$PROVIDER.jsonl"
: "${VL:?}" "${AM:?}" "${VM:?}" "${VMALERT:?}" "${VMALERT_C:?}" "${AM_C:?}"
: "${MANAGED_LAB_HOST:?}" "${MANAGED_LAB_PORT:?}" "${MANAGED_LAB_DB:?}" "${MANAGED_LAB_ADMIN_USER:?}" "${MANAGED_LAB_CA:?}" "${PGPASSWORD:?}"
PROJECT=${MANAGED_LAB_PROJECT:?}

# Same files, same order as the containers read them: inventory.yml, then
# packs/*/rules.yml (the container sorts the glob in the C locale), then
# alertmanager.yml (deploy/compose/compose.yaml).
_lc_collate=${LC_COLLATE-}
LC_COLLATE=C
CONFIG_FILES=("$REPO_DIR/deploy/compose/inventory.yml" "$REPO_DIR"/packs/*/rules.yml "$REPO_DIR/deploy/compose/alertmanager.yml")
LC_COLLATE=$_lc_collate
unset _lc_collate
VMALERT_LOADED_CAT='cat /etc/vmalert/inventory.yml /etc/obenhub/packs/*/rules.yml'
# the record carries crash_restarts: null (no server log to read)
CRASH_RESTARTS=null

# shellcheck source=lab/scenarios/lib-core.sh
. "$SC_DIR/../../scenarios/lib-core.sh"

extra_set provider "$(jq -n -c --arg p "$PROVIDER" '$p')"
extra_set pg_version_num "${MANAGED_LAB_PG_VERSION:-null}"
extra_set endpoint_kind "$(jq -n -c --arg k "${MANAGED_LAB_ENDPOINT_KIND:-unknown}" '$k')"

# the admin connection; the password is PGPASSWORD of the environment, never in argv
conninfo() { echo "host=$MANAGED_LAB_HOST port=$MANAGED_LAB_PORT dbname=${2:-$MANAGED_LAB_DB} user=${1:-$MANAGED_LAB_ADMIN_USER} sslmode=verify-full sslrootcert=$MANAGED_LAB_CA connect_timeout=20"; }
psql_p() { psql "$(conninfo)" -X -v ON_ERROR_STOP=1 -At "$@"; }
# the provider's default database is the only one: psql_pa is psql_p (slice1 names it for database app)
psql_pa() { psql_p "$@"; }
# the monitoring role's own login, as the Collector uses it
psql_mon() { PGPASSWORD="$MANAGED_LAB_MON_PASSWORD" psql "$(conninfo "$MANAGED_LAB_MON_USER")" -X -v ON_ERROR_STOP=1 -At "$@"; }

# the Collector's instance id and cluster in the managed setup (deploy/test/managed-provider.sh)
INSTANCE=pg-1

# bg_psql APPLICATION_NAME SECONDS SQL: a psql session of the admin role in the
# background in its own process group, which sets its application_name, feeds
# SQL, then stays open for at most SECONDS (the sleep ends it when the harness
# dies). bg_kill ends them all. The name is set with SET, not PGAPPNAME: the
# Supabase session pooler replaces the startup application_name with
# "Supavisor" (measured 2026-11-30), so only the SET reaches pg_stat_activity.
BG_PIDS=()
bg_psql() {
  # shellcheck disable=SC2016  # the script is for the inner bash
  setsid bash -c '{ printf "SET application_name = '"'"'%s'"'"';\n%s\n" "$4" "$3"; sleep "$2"; } | psql "$1" -X -q -o /dev/null' _ "$(conninfo)" "$2" "$3" "$1" >/dev/null 2>&1 &
  BG_PIDS+=("$!")
}
bg_kill() {
  local p
  for p in "${BG_PIDS[@]}"; do kill -- "-$p" 2>/dev/null; done
  BG_PIDS=()
  return 0
}
# terminate_app APPLICATION_NAME...: ends the server sessions of those application names
terminate_app() {
  local list
  list=$(printf "'%s'," "$@")
  psql_p -c "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE application_name IN (${list%,})" >/dev/null
}

# component versions recorded under "images": the backend's images and the server
component_versions() {
  { (cd "$MANAGED_LAB_COMPOSE_DIR" && docker compose -p "$PROJECT" config --images 2>/dev/null) | sort -u
    printf 'postgresql %s (%s, %s)\n' "$(psql_p -c 'SHOW server_version' 2>/dev/null || echo unknown)" "$PROVIDER" "${MANAGED_LAB_ENDPOINT_KIND:-}"
  } | jq -R . | jq -s -c .
}

collector_running() { [ -n "$(docker ps -q -f name="^$PROJECT-otelcol\$")" ]; }
# the admin logs in, the monitoring role logs in, the Collector container runs
lab_precondition() {
  wait_until 60 "admin login to the $PROVIDER service" psql_p -c 'SELECT 1' || { PRE_ERR="cannot log in to the $PROVIDER service as the admin role"; return 1; }
  [ "$(psql_mon -c 'SELECT current_user' 2>/dev/null)" = otel_monitor ] || { PRE_ERR="the monitoring role cannot log in as $MANAGED_LAB_MON_USER"; return 1; }
  collector_running || { PRE_ERR="the Collector container $PROJECT-otelcol is not running"; return 1; }
}
