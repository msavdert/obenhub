#!/usr/bin/env bash
# Create targets/homelab/mon/.env for the backend Compose project: the Grafana
# admin password (random, kept once set) and the values Compose needs from
# config.sh (rewritten on every run, not secrets). Written by the shared
# lab/scripts/gen-env.sh.
set -euo pipefail

dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=/dev/null
. "$dir/config.sh"
exec "$dir/../../lab/scripts/gen-env.sh" "$dir/mon/.env" GRAFANA_ADMIN_PASSWORD -- \
  "GATEWAY_UID=$(id -u)" "GATEWAY_GID=$(id -g)" "GATEWAY_IP=$GATEWAY_IP" "GATEWAY_PORT=$GATEWAY_PORT" \
  "VM_PORT=$VM_PORT" "VL_PORT=$VL_PORT" "VMALERT_PORT=$VMALERT_PORT" \
  "VMALERT_LOGS_PORT=$VMALERT_LOGS_PORT" "ALERTMANAGER_PORT=$ALERTMANAGER_PORT" "GRAFANA_PORT=$GRAFANA_PORT"
