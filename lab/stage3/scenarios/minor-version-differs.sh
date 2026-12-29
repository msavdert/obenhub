#!/usr/bin/env bash
# Scenario minor-version-differs: one replica left on the previous minor release. The node image is built from postgres:18.6-trixie under a tag of its own (the lab's Dockerfile with PG_BASE; built in the pre-flight, inside the run's lock, from the network the first time), and one replica is recreated with it on its own data volume; the leader is not touched and must not move. Expect PostgresStandbyVersionDiffers for that replica (10 minute hold). PostgresRestarted on it is allowed: the node starts twice. The pre-flight's check that every running image is the declared one is before the fault, and the revert recreates the node with the declared image; a run killed in between fails that check in the next pre-flight until docker compose up (mise run lab:stage3:up) puts the node back. A real binary is needed: server_version_num is compiled into the server. A standby older than its primary is the direction the documentation advises against (PostgreSQL 18 docs, warm-standby, "Planning"); that 18.6 replays 18.7's WAL here is an assumption until the scenario has run.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# The previous minor release. Moved by hand, all three, when PG_BASE of ../postgres/Dockerfile moves to a new minor
# release: nothing updates them, and the pre-flight refuses a version that is not below the declared one.
OLD_BASE=postgres:18.6-trixie@sha256:e3d24f6906d0760bf4da0dae872415391ededefad23fd471c47dc53b0ddf3c42
OLD_IMAGE=obenhub-stage3-node:5.0.0-pg18.6
OLD_VERSION=180006
DETECT_TIMEOUT=900
R="" L=""

eval "$(declare -f lab_precondition | sed '1s/^lab_precondition/stage3_precondition/')"
# the previous minor of the same major: below the release the Dockerfile declares, and able to read its data directory
older_than_declared() { # OLD_VERSION_NUM DOCKERFILE
  local declared
  declared=$(sed -n 's/^ARG PG_BASE=postgres:\([0-9][0-9]*\)\.\([0-9][0-9]*\).*/\1 \2/p' "$2" | awk '{ print $1 * 10000 + $2 }')
  [ -n "$declared" ] || { PRE_ERR="cannot read the release of PG_BASE in $2"; return 1; }
  [ "$1" -lt "$declared" ] && [ $(($1 / 10000)) -eq $((declared / 10000)) ] \
    || { PRE_ERR="OLD_VERSION $1 of this scenario is not an earlier minor release than $declared, the release PG_BASE declares: move OLD_BASE, OLD_IMAGE and OLD_VERSION"; return 1; }
}
lab_precondition() {
  older_than_declared "$OLD_VERSION" "$LAB_DIR/postgres/Dockerfile" || return 1
  stage3_precondition || return 1
  docker build -q --build-arg PG_BASE="$OLD_BASE" -t "$OLD_IMAGE" "$LAB_DIR/postgres" >/dev/null \
    || { PRE_ERR="cannot build $OLD_IMAGE"; return 1; }
  local release=$((OLD_VERSION / 10000)).$((OLD_VERSION % 10000))
  [[ $(docker run --rm --entrypoint postgres "$OLD_IMAGE" --version) == "postgres (PostgreSQL) $release "* ]] \
    || { PRE_ERR="$OLD_IMAGE does not hold PostgreSQL $release"; return 1; }
}

version_of() { psql_n "$1" -c "SELECT current_setting('server_version_num')"; }
runs_old() { [ "$(version_of "$R")" = "$OLD_VERSION" ] && cluster_healthy; }
# the declared image again: the server version of the leader, and three members streaming
runs_declared() { [ "$(version_of "$R")" = "$(version_of "$(leader_or "$R")")" ] && cluster_healthy; }

inject() {
  R=$(first_replica) && [ -n "$R" ] || return 1
  L=$(leader_name) && [ -n "$L" ] || return 1
  EXPECT=("PostgresStandbyVersionDiffers:$R")
  ALLOW=("PostgresRestarted:$R")
  printf 'services:\n  %s:\n    image: %s\n' "$R" "$OLD_IMAGE" \
    | docker compose -p "$PROJECT" -f "$LAB_DIR/compose.yaml" -f - up -d --no-deps --no-build "$R" >/dev/null || return 1
  wait_until 300 "$R streams on $OLD_VERSION" runs_old || return 1
  log "replica $R runs $OLD_IMAGE; the leader is $L"
}
after_detect() {
  [ "$(leader_name)" = "$L" ] || FAILS+=("the leader moved from $L to '$(leader_name)'")
  extra_set server_version_num "{\"$R\": $(version_of "$R"), \"$L\": $(version_of "$L")}"
}
revert() {
  [ -n "$R" ] || return 0
  dc up -d --no-deps --no-build "$R" >/dev/null || return 1
  wait_until 300 "$R streams on the declared image" runs_declared
}
run_scenario minor-version-differs
