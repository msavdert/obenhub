#!/usr/bin/env bash
# Start the box target's Collector (mise run target:box:up), from the checkout
# that runs the obenhub-homelab stack. README.md, "Installation".
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
cd "$root"
# shellcheck source=/dev/null
. targets/homelab/config.sh
export GATEWAY_IP GATEWAY_PORT

# The running gateway trusts the CA of its own checkout. Where there is none,
# pki.sh would make a new one, and the gateway would refuse the certificate.
if [ ! -s targets/homelab/pki/ca.crt ]; then
  echo "target:box:up: $root/targets/homelab/pki/ca.crt is missing. Run this from the main checkout, the one that" \
    "runs obenhub-homelab; if that one has no CA (after a rollback), run mise run target:homelab:mon:up there first." >&2
  exit 1
fi
targets/homelab/scripts/pki.sh

# What /hostfs is in the container: nothing but the two mount points, on the
# root filesystem, so that statfs there gives the root filesystem's numbers.
install -d -m 755 targets/box/hostfs targets/box/hostfs/proc targets/box/hostfs/boot
if [ "$(stat -c %d targets/box/hostfs)" != "$(stat -c %d /)" ]; then
  echo "target:box:up: $root/targets/box/hostfs is not on the root filesystem, whose series it would replace" >&2
  exit 1
fi

started="$(date +%s)"
lab/scripts/compose-up.sh obenhub-box targets/box/compose.yaml
# not a sample that a Collector replaced by this start still sent
running="$(date -d "$(docker inspect -f '{{.State.StartedAt}}' obenhub-box-collector)" +%s)"
[ "$running" -le "$started" ] || started="$running"

# The first export worked when the store holds a sample of the host that is
# newer than this start.
query="tlast_over_time(system.uptime{service.namespace=\"obenhub-target\",service.instance.id=\"agent-vm\"}[2m]) > $started"
for _ in $(seq "${EXPORT_TRIES:-30}"); do
  answer="$(curl -fsS --max-time 5 "http://127.0.0.1:${VM_PORT}/api/v1/query" --data-urlencode "query=$query" 2>/dev/null || true)"
  if [[ "$answer" == *'"value"'* ]]; then
    echo "target:box:up: the first export arrived in the store"
    echo "target:box:up: the host rules are loaded by mise run target:homelab:mon:up, run it now (README.md)"
    exit 0
  fi
  sleep 2
done
echo "target:box:up: no sample of the box in the store; the Collector was started. Export errors in its log:" >&2
docker compose -p obenhub-box -f targets/box/compose.yaml logs --since "$started" 2>&1 |
  grep -E 'Exporting failed|failed to upload|tls:' | tail -5 >&2 || true
exit 1
