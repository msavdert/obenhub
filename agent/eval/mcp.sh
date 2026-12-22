#!/usr/bin/env bash
# The three MCP servers every runner of the evaluation sees (ADR 0012, decision 6): VictoriaMetrics,
# VictoriaLogs and PostgreSQL, one instance each, Streamable HTTP, published on 127.0.0.1 only.
#
# usage: agent/eval/mcp.sh up|down|check|restart-postgres
#
# `up` needs the slice1 lab, the role obenhub_agent (agent/README.md) and its password file. The containers
# sit on a bridge network of their own (obenhub-eval-net, the only one the claude-code runner joins) and on the
# lab's network to reach the backends and pg-primary. The password reaches pgEdge through a libpq password file
# (mode 600, outside the repository), never through argv or the container's environment.
# `check` fails when a server does not list exactly the tools of mcp/allowlist.json or does not answer a call, or
# when a port is published on another address than 127.0.0.1. The servers' own switches disable the rest.
#
# Environment (defaults): RUNS_DIR (~/work/obenhub-runs/l2), DB_PASS_FILE (RUNS_DIR/agent-db.pass),
# MCP_LAB_NET (obenhub-slice1_mon).
#
# Images (licences read from each repository at the release tag on 2026-12-22):
#   mcp-victoriametrics v1.23.0  Apache-2.0      e8003cb922dccdc81b0aa6c1ad2fec10aa05215f
#   mcp-victorialogs v1.12.0     Apache-2.0      5fa859b5ee9f4055a0341d559232dd63e817624c
#   pgedge-postgres-mcp v1.2.0   PostgreSQL      afc2928e264815d3ae7c1910b945c5af3af8f818
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
RUNS_DIR=${RUNS_DIR:-$HOME/work/obenhub-runs/l2}
DB_PASS_FILE=${DB_PASS_FILE:-$RUNS_DIR/agent-db.pass}
LAB_NET=${MCP_LAB_NET:-obenhub-slice1_mon}
NET=obenhub-eval-net
PGPASS=$RUNS_DIR/mcp-pgpass
VM_IMAGE=ghcr.io/victoriametrics/mcp-victoriametrics:v1.23.0@sha256:b3a829204e7e3e900b8c10adff8d956598ecced54d13ceb5a109638c046348cc
VL_IMAGE=ghcr.io/victoriametrics/mcp-victorialogs:v1.12.0@sha256:ff1850217a3ce09f27a07497f1aea54306959f151c6020139368ec340d448fd8
PG_IMAGE=ghcr.io/pgedge/postgres-mcp:1.2.0@sha256:bde24cff2eb96117a704e48bf4a94f0ad58467d514e6ccb8ad28e5a4734e7f2c
# name:port, the only containers this script creates or removes
SERVERS=(obenhub-eval-mcp-metrics:18501 obenhub-eval-mcp-logs:18502 obenhub-eval-mcp-postgres:18503)
HARDEN=(--read-only --cap-drop ALL --security-opt no-new-privileges --memory 1g --pids-limit 200)

die() { echo "mcp.sh: $*" >&2; exit 1; }

down() {
  local s
  for s in "${SERVERS[@]}"; do
    docker rm -f "${s%:*}" >/dev/null 2>&1
  done
  docker network rm "$NET" >/dev/null 2>&1
  rm -f "${PGPASS:?}"
  for s in "${SERVERS[@]}"; do
    ! docker inspect "${s%:*}" >/dev/null 2>&1 || die "${s%:*} is still there"
  done
}

# wait_ready -> the tool check passes within 60 tries
wait_ready() {
  for _ in $(seq 1 60); do
    python3 -I "$HERE/mcp/check.py" >/dev/null 2>&1 && return 0
    sleep 1
  done
  return 1
}

# a fresh server process has fresh database sessions: nothing a run set in its session reaches the next one
restart_postgres() {
  docker restart obenhub-eval-mcp-postgres >/dev/null || die "cannot restart obenhub-eval-mcp-postgres"
  wait_ready || die "the servers did not answer within 60 tries after the restart"
}

up() {
  [ -s "$DB_PASS_FILE" ] || die "no $DB_PASS_FILE (create the read-only role first, agent/README.md)"
  docker network inspect "$LAB_NET" >/dev/null 2>&1 || die "no network $LAB_NET (is the lab up?)"
  down
  # from here on a failure or a signal leaves nothing behind
  trap '[ $? -eq 0 ] || { trap "" INT TERM HUP; down; }' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM HUP
  docker network create "$NET" >/dev/null || die "cannot create $NET"
  (umask 077; printf 'pg-primary:5432:app:obenhub_agent:%s\n' "$(cat "$DB_PASS_FILE")" >"$PGPASS") || die "cannot write $PGPASS"
  docker create --name obenhub-eval-mcp-metrics --network "$NET" -p 127.0.0.1:18501:8080 "${HARDEN[@]}" \
    -e MCP_SERVER_MODE=http -e MCP_LISTEN_ADDR=:8080 -e VM_INSTANCE_ENTRYPOINT=http://victoriametrics:8428 \
    -e VM_INSTANCE_TYPE=single -e MCP_DISABLE_RESOURCES=true \
    -e MCP_INSTRUCTIONS_OVERRIDE="Read-only queries on the VictoriaMetrics of this environment (MetricsQL)." \
    -e MCP_DISABLED_TOOLS=export,flags,metric_relabel_debug,downsampling_filters_debug,retention_filters_debug,test_rules,tenants,documentation,active_queries,top_queries,explain_query,prettify_query,metric_statistics,tsdb_status \
    "$VM_IMAGE" >/dev/null || die "cannot create the metrics server"
  docker create --name obenhub-eval-mcp-logs --network "$NET" -p 127.0.0.1:18502:8080 "${HARDEN[@]}" \
    -e MCP_SERVER_MODE=http -e MCP_LISTEN_ADDR=:8080 -e VL_INSTANCE_ENTRYPOINT=http://victorialogs:9428 \
    -e MCP_INSTRUCTIONS_OVERRIDE="Read-only queries on the VictoriaLogs of this environment (LogsQL)." \
    -e MCP_DISABLED_TOOLS=documentation,flags,stream_ids \
    "$VL_IMAGE" >/dev/null || die "cannot create the logs server"
  # the image's init script would put a password into argv; the binary is started directly, as the host user so
  # that it can read the mode 600 password file
  docker create --name obenhub-eval-mcp-postgres --network "$NET" -p 127.0.0.1:18503:8080 "${HARDEN[@]}" \
    --user "$(id -u):$(id -g)" --tmpfs /tmp --workdir /tmp -e HOME=/tmp -e PGPASSFILE=/etc/pgedge/pgpass \
    -v "$HERE/mcp/pgedge.yaml:/etc/pgedge/config.yaml:ro" -v "$PGPASS:/etc/pgedge/pgpass:ro" \
    --entrypoint /app/pgedge-postgres-mcp "$PG_IMAGE" \
    -config /etc/pgedge/config.yaml -http -addr :8080 -no-auth -user-file /tmp/users.json -token-file /tmp/tokens.json \
    >/dev/null || die "cannot create the postgres server"
  local s
  for s in "${SERVERS[@]}"; do
    docker network connect "$LAB_NET" "${s%:*}" || die "cannot connect ${s%:*} to $LAB_NET"
    docker start "${s%:*}" >/dev/null || die "cannot start ${s%:*}"
  done
  wait_ready || { check; die "the servers did not answer within 60 tries (docker logs obenhub-eval-mcp-*)"; }
  check
}

check() {
  local s published
  for s in "${SERVERS[@]}"; do
    published=$(docker port "${s%:*}" 2>/dev/null) || die "${s%:*} is not running"
    [ "$published" = "8080/tcp -> 127.0.0.1:${s#*:}" ] || die "${s%:*} publishes: $published"
  done
  python3 -I "$HERE/mcp/check.py" || die "the tool check failed"
}

case ${1:-} in
  up) up ;;
  down) down ;;
  check) check ;;
  restart-postgres) restart_postgres ;;
  *) die "usage: mcp.sh up|down|check|restart-postgres" ;;
esac
