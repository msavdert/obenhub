#!/usr/bin/env bash
# Prove the shared Alertmanager grouping (lab/mon/alertmanager.yml) with a
# throwaway container: groups are per instance, a cluster-level alert forms one
# group per alertname, and nothing is inhibited (the config has no inhibit
# rules; suppression lives in the rule expressions). Also the routing of the
# deploy install (deploy/compose/alertmanager.yml) with `amtool config routes
# test`: Watchdog to deadman, critical, warning, anything else to default, and
# the route and repeat_interval of an alert that describes a state
# (obenhub_alert_kind="state") against one that does not, in both files.
# Needs docker, the prom/alertmanager image and yq; no network after the pull.
set -euo pipefail

dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../lab/mon" && pwd)"
name="obenhub-slice1-amtest-$$"
# Same image as the lab, read from the shared base so the pin lives in one place.
image="$(sed -n 's/^ *image: *\(prom\/alertmanager:[^ ]*\).*/\1/p' "$dir/compose.base.yaml" | head -n1)"
[ -n "$image" ] || { echo "alertmanager image not found in lab/mon/compose.base.yaml" >&2; exit 1; }
trap 'docker rm -f "$name" >/dev/null 2>&1 || true' EXIT

docker run -d --name "$name" -p 127.0.0.1::9093 \
  -v "$dir/alertmanager.yml:/c.yml:ro" \
  "$image" --config.file=/c.yml --storage.path=/tmp >/dev/null
port="$(docker port "$name" 9093/tcp | head -n1 | sed 's/.*://')"
base="http://127.0.0.1:$port"

for _ in $(seq 1 30); do
  curl -fs "$base/-/ready" >/dev/null 2>&1 && break
  sleep 1
done

post() {
  curl -fs -X POST "$base/api/v2/alerts" -H 'Content-Type: application/json' -d "$1" >/dev/null
}
alert() { # name [instance [cluster]]
  if [ -n "${3:-}" ]; then
    printf '{"labels":{"alertname":"%s","service_instance_id":"%s","obenhub_cluster_name":"%s"}}' "$1" "$2" "$3"
  elif [ -n "${2:-}" ]; then
    printf '{"labels":{"alertname":"%s","service_instance_id":"%s"}}' "$1" "$2"
  else
    printf '{"labels":{"alertname":"%s"}}' "$1"
  fi
}

fail=0
check() { # description, python expression over `d` (list of groups) / `a` (alerts)
  local what="$1" expr="$2" json="$3"
  if python3 -I -c "
import json, sys
d = json.load(sys.stdin)
sys.exit(0 if ($expr) else 1)" <<<"$json"; then
    echo "ok   $what"
  else
    echo "FAIL $what"
    fail=1
  fi
}

# 1. grouping per instance
post "[$(alert PostgresReplayBacklog pg-primary),$(alert PostgresReplayBacklog pg-standby)]"
sleep 2
groups="$(curl -fs "$base/api/v2/alerts/groups")"
check "PostgresReplayBacklog forms one group per instance" \
  "sorted(g['labels'].get('service_instance_id') for g in d if g['labels']['alertname']=='PostgresReplayBacklog') == ['pg-primary','pg-standby']" "$groups"

# 1b. the same instance name in two clusters forms two groups
post "[$(alert PostgresXminHorizonHeld pg-1 cluster-a),$(alert PostgresXminHorizonHeld pg-1 cluster-b)]"
sleep 2
groups="$(curl -fs "$base/api/v2/alerts/groups")"
check "one instance name in two clusters forms two groups" \
  "sorted(g['labels'].get('obenhub_cluster_name') for g in d if g['labels']['alertname']=='PostgresXminHorizonHeld') == ['cluster-a','cluster-b']" "$groups"

# 2. a cluster-level alert has its own group, and nothing is inhibited
post "[$(alert CollectorAbsent),$(alert PostgresTargetAbsent pg-standby),$(alert PostgresSeriesVanished pg-standby)]"
sleep 2
groups="$(curl -fs "$base/api/v2/alerts/groups")"
check "CollectorAbsent without an instance forms one group" \
  "[g['labels'] for g in d if g['labels']['alertname']=='CollectorAbsent'] == [{'alertname':'CollectorAbsent'}]" "$groups"
alerts="$(curl -fs "$base/api/v2/alerts")"
check "no alert is inhibited" \
  "all(not x['status']['inhibitedBy'] for x in d)" "$alerts"

# 3. routes (amtool of the same image). `amtool config routes test --tree` says
# which route an alert takes; it does not print repeat_interval, so that is
# read from the file: the value the route sets, or inherits from its parent
# (Alertmanager v0.35.1, docs/configuration.md).
deploy_am="$(cd "$dir/../../deploy/compose" && pwd)/alertmanager.yml"
# repeat_of FILE PATH -> repeat_interval in force on the route with that path of
# matchers, as `--tree` prints them, joined; empty path = the root
repeat_of() {
  yq -o=json '.route' "$1" | python3 -I -c '
import json, sys
def walk(route, path, repeat):
    if route.get("matchers"):
        path += "{%s}" % ",".join(route["matchers"])
    repeat = route.get("repeat_interval", repeat)
    if path == sys.argv[1]:
        print(repeat)
        sys.exit(0)
    for child in route.get("routes", []):
        walk(child, path, repeat)
walk(json.load(sys.stdin), "", "")
' "$2"
}
route() { # file, expected receiver, expected repeat_interval, labels...
  local file="$1" want="$2" every="$3" out got path repeat
  shift 3
  out="$(docker run --rm --entrypoint amtool -v "$file:/c.yml:ro" "$image" \
    config routes test --config.file=/c.yml --tree "$@" 2>&1)" || true
  got="$(printf '%s\n' "$out" | sed '/^$/d' | tail -n1)"
  path="$(printf '%s\n' "$out" | { grep -o '{[^}]*}' || true; } | tr -d '\n')"
  repeat="$(repeat_of "$file" "$path")"
  if [ "$got" = "$want" ] && [ "$repeat" = "$every" ]; then
    echo "ok   ${file#"${dir%/lab/mon}"/} route $* -> $want every $every"
  else
    echo "FAIL ${file#"${dir%/lab/mon}"/} route $* -> $want every $every (got: $got every $repeat)"
    fail=1
  fi
}
route "$deploy_am" deadman 45s alertname=Watchdog severity=none
route "$deploy_am" critical 1h alertname=CollectorAbsent severity=critical
route "$deploy_am" warning 1h alertname=PostgresReplayBacklog severity=warning
route "$deploy_am" warning 24h alertname=PostgresPendingRestart severity=warning obenhub_alert_kind=state
route "$deploy_am" default 24h alertname=PostgresMajorVersionEndOfLife severity=info obenhub_alert_kind=state
route "$deploy_am" default 1h alertname=Other severity=info
route "$deploy_am" default 1h alertname=Other
# the labs repeat everything alike
route "$dir/alertmanager.yml" victorialogs 1h alertname=PostgresReplayBacklog severity=warning
route "$dir/alertmanager.yml" victorialogs 1h alertname=PostgresPendingRestart severity=warning obenhub_alert_kind=state
for file in "$deploy_am" "$dir/alertmanager.yml"; do
  if docker run --rm --entrypoint amtool -v "$file:/c.yml:ro" "$image" check-config /c.yml >/dev/null; then
    echo "ok   ${file#"${dir%/lab/mon}"/} passes amtool check-config"
  else
    echo "FAIL ${file#"${dir%/lab/mon}"/} check-config"
    fail=1
  fi
done

exit "$fail"
