#!/usr/bin/env bash
# Validate every tracked Collector config with `otelcol-contrib validate`, in
# the image tag the slice 1 lab runs. Needs docker. Dummy values only.
#
# Also (ADR 0005 decision 3): each pack's Collector fragment
# (packs/<pack>/otelcol.yaml) is validated merged with its base
# (packs/otelcol-base.yaml, or otelcol-base-k8s.yaml for the Kubernetes packs
# cnpg and k8s). For the other packs the real Collector is also started once
# with base and fragment (dummy values, nothing listens at the endpoints) and
# must log "Everything is ready" within 30 s: a receiver that cannot reach its
# target at scrape time is fine, one that cannot start is not. The Kubernetes
# fragments are only validated: the pod observer and the kubelet receiver need
# an in-cluster environment (the real Collector exits on a VM).
# scripts/check-otelcol-fragments.py (needs yq) compares every lab block of a
# pack component and every lab pipeline with the fragment; what may differ is
# listed in its docstring and its ALLOW table.
#
# A pack's optional add-on (packs/<pack>/otelcol-<name>.yaml) is validated and
# started merged after base and fragment; the host pack's systemd add-on is only
# validated, because the contrib image has no D-Bus system bus.
#
# The host install, deploy/collector/otelcol-tls.yaml merged after base, collector,
# host and postgresql fragments, is validated and started once as well.
#
# Not covered: lab/k8s/otel/*-values.yaml and deploy/helm/*-values.yaml (Helm values merged into the chart's
# own defaults; rendering needs the chart from the network, see
# lab/k8s/versions.sh OTEL_CHART_VERSION; the deploy values were rendered once
# with `helm template`, see deploy/README.md).
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

image=$(sed -n 's/^ *image: *\(otel\/opentelemetry-collector-contrib:[^ ]*\)$/\1/p' lab/slice1/compose.yaml)
[ "$(printf '%s\n' "$image" | grep -c .)" = 1 ] || { echo "lint-otelcol: expected exactly one Collector image in lab/slice1/compose.yaml" >&2; exit 1; }

tmp=$(mktemp -d)
trap 'docker rm -f "obenhub-lint-$$" >/dev/null 2>&1; rm -rf "$tmp"' EXIT

# lab/pgha/files/otelcol.yaml.tmpl is rendered by render() in
# lab/pgha/scripts/provision.sh with plain @NAME@ substitution.
sed -e 's/@NODE@/pgha-1/g' -e 's/@IP@/10.0.0.1/g' -e 's/@GATEWAY_IP@/10.0.0.2/g' \
  -e 's/@GATEWAY_PORT@/4317/g' -e 's/@OTELCOL_VERSION@/0.0.0/g' \
  lab/pgha/files/otelcol.yaml.tmpl >"$tmp/pgha-node.yaml"
if grep -q '@[A-Z_]*@' "$tmp/pgha-node.yaml"; then
  echo "lint-otelcol: unrendered placeholder in lab/pgha/files/otelcol.yaml.tmpl" >&2
  exit 1
fi

# The kubelet_stats and k8s_cluster receivers read the in-cluster service account
# CA and token when they are built, so validate gets dummies at that path (the
# host's CA bundle stands in for a CA).
mkdir "$tmp/serviceaccount"
cp /etc/ssl/certs/ca-certificates.crt "$tmp/serviceaccount/ca.crt"
echo dummy >"$tmp/serviceaccount/token"
# dummy values of the ${env:OBENHUB_...} variables of the fragments and the base
fragenv=()
while IFS= read -r kv; do fragenv+=(-e "$kv"); done < <(python3 -I scripts/check-otelcol-fragments.py --env)

failed=0
validate() { # <label> <config file> [<second config file, merged>]
  local mount=() extra=()
  if [ -n "${3:-}" ]; then mount=(-v "$3:/c2.yaml:ro"); extra=(--config=/c2.yaml); fi
  if [ -n "${4:-}" ]; then mount+=(-v "$4:/c3.yaml:ro"); extra+=(--config=/c3.yaml); fi
  if docker run --rm --user "$(id -u):$(id -g)" \
    "${fragenv[@]}" \
    -e OBENHUB_NODE=dummy -e OBENHUB_DB_UNIQUE_NAME=DUMMY -e OBENHUB_ALERT_LOG=/var/log/dummy.log \
    -e OTEL_MONITOR_PASSWORD=dummy -e ORA_MON_PASSWORD=dummy -e ORA_DG_PASSWORD=dummy \
    -e OBENHUB_GATEWAY_ENDPOINT=https://10.0.0.2:4318 \
    -e ADB_LAB_MON_DSN='oracle://U:dummy@db.example:1521/svc?ssl=true' -e ADB_LAB_ACC_DSN='oracle://U:dummy@db.example:1521/svc?ssl=true' \
    -e ADB_LAB_HOST=db.example -e ADB_LAB_PORT=1521 -e ADB_LAB_INSTANCE_ID=DUMMY \
    -v "$PWD/lab/adb/otelcol:/etc/otelcol-contrib/lab-adb:ro" \
    -v "$2:/c.yaml:ro" \
    -v "$PWD/packs:/etc/otelcol/packs:ro" \
    -v "$PWD/packs:/etc/otelcol-contrib/packs:ro" \
    -v "$tmp/serviceaccount:/var/run/secrets/kubernetes.io/serviceaccount:ro" \
    "${mount[@]}" "$image" validate --config=/c.yaml "${extra[@]}" >"$tmp/out" 2>&1; then
    echo "ok   $1"
  else
    echo "FAIL $1" >&2
    cat "$tmp/out" >&2
    failed=1
  fi
}

# Every tracked Collector config (a top-level `service:` section).
while IFS= read -r f; do
  case "$f" in
    # per-VM overlays of the Oracle lab, loaded with otelcol-host.yaml
    lab/oracle/files/otelcol-db.yaml|lab/oracle/files/otelcol-obs.yaml)
      validate "$f (+ otelcol-host.yaml)" "$PWD/$f" "$PWD/lab/oracle/files/otelcol-host.yaml" ;;
    # the ADB lab's fragment: merged as lab/adb/run.sh starts it, base, collector pack, this file (the
    # mutual-TLS overlay run.sh adds last needs certificate files and is left out)
    lab/adb/otelcol/adb.yaml)
      validate "$f (+ base, collector pack)" "$PWD/packs/otelcol-base.yaml" "$PWD/packs/collector/otelcol.yaml" "$PWD/$f" ;;
    *) if grep -q '^service:' "$f"; then validate "$f" "$PWD/$f"; fi ;;
  esac
done < <(git ls-files 'lab/*otelcol*.yaml' 'lab/*/otelcol/*.yaml')
validate "lab/pgha/files/otelcol.yaml.tmpl (rendered)" "$tmp/pgha-node.yaml"
smoke() { # <label> <base file> <fragment file> [<add-on>]: start the Collector, wait for "Everything is ready"
  local name="obenhub-lint-$$" i=0 up=0 mount=() extra=()
  if [ -n "${4:-}" ]; then mount=(-v "$4:/c3.yaml:ro"); extra=(--config=/c3.yaml); fi
  if ! docker run -d --name "$name" --user "$(id -u):$(id -g)" --tmpfs /tmp:rw,mode=1777 \
    "${fragenv[@]}" \
    -v "$2:/c.yaml:ro" -v "$3:/c2.yaml:ro" \
    -v "$PWD/packs:/etc/otelcol-contrib/packs:ro" \
    "${mount[@]}" "$image" --config=/c.yaml --config=/c2.yaml "${extra[@]}" >"$tmp/out" 2>&1; then
    echo "FAIL $1" >&2; cat "$tmp/out" >&2; failed=1; return
  fi
  while [ "$i" -lt 30 ]; do
    if grep -q 'Everything is ready' < <(docker logs "$name" 2>&1); then up=1; break; fi
    [ "$(docker inspect -f '{{.State.Running}}' "$name")" = true ] || break
    sleep 1; i=$((i + 1))
  done
  if [ "$up" = 1 ]; then
    echo "ok   $1 (started)"
  else
    echo "FAIL $1 did not reach 'Everything is ready'" >&2
    docker logs "$name" 2>&1 | tail -15 >&2
    failed=1
  fi
  docker rm -f "$name" >/dev/null 2>&1 || true
}

# startable FRAGMENT: the path of what the contrib image can start. It has no journalctl, so the
# journald receivers cannot start in it: the host fragment goes without its logs pipeline
# (hostmetrics and the processors stay).
yq 'del(.service.pipelines."logs/obenhub-host")' packs/host/otelcol.yaml >"$tmp/host-without-logs.yaml"
startable() {
  if [ "$1" = packs/host/otelcol.yaml ]; then
    echo "note $1: started without logs/obenhub-host (no journalctl in the image)" >&2
    echo "$tmp/host-without-logs.yaml"
  else
    echo "$PWD/$1"
  fi
}

while read -r f base kind; do
  validate "$f (+ $base)" "$PWD/$base" "$PWD/$f"
  if [ "$kind" = vm ]; then
    frag=$(startable "$f")
    smoke "$f (+ $base)" "$PWD/$base" "$frag"
  else
    echo "note $f: Kubernetes fragment, validated only (no startup test outside a cluster)"
  fi
done < <(python3 -I scripts/check-otelcol-fragments.py --fragments)
while read -r f base frag; do
  validate "$f (+ $base, $frag)" "$PWD/$base" "$PWD/$frag" "$PWD/$f"
  if [ "$f" = packs/host/otelcol-systemd.yaml ]; then
    echo "note $f: validated only (no D-Bus system bus in the image, the receiver cannot start)"
    continue
  fi
  smoke "$f (+ $base, $frag)" "$PWD/$base" "$(startable "$frag")" "$PWD/$f"
done < <(python3 -I scripts/check-otelcol-fragments.py --addons)
# The box target (targets/box/compose.yaml): the config files in the order the
# compose file gives them, validated (an empty directory stands for /hostfs).
mkdir "$tmp/hostfs" "$tmp/boxtls"
box_files=("$PWD/packs/otelcol-base.yaml" "$PWD/packs/collector/otelcol.yaml" "$PWD/packs/host/otelcol.yaml"
  "$PWD/targets/box/otelcol.yaml" "$PWD/deploy/collector/otelcol-tls.yaml")
box_mounts=() box_args=()
for i in "${!box_files[@]}"; do
  box_mounts+=(-v "${box_files[$i]}:/c$i.yaml:ro")
  box_args+=(--config="/c$i.yaml")
done
if docker run --rm --user "$(id -u):$(id -g)" "${fragenv[@]}" -e OBENHUB_TLS_DIR=/tls \
  -v "$tmp/boxtls:/tls:ro" -v "$tmp/hostfs:/hostfs:ro" -v "$PWD/packs:/etc/otelcol-contrib/packs:ro" \
  "${box_mounts[@]}" "$image" validate "${box_args[@]}" >"$tmp/out" 2>&1; then
  echo "ok   targets/box (base, collector, host, box, otelcol-tls.yaml)"
else
  echo "FAIL targets/box (base, collector, host, box, otelcol-tls.yaml)" >&2; cat "$tmp/out" >&2; failed=1
fi

# The host install (deploy/collector, README in deploy/): the config files in the
# order the README gives them, base, collector, host, postgresql and the
# mutual-TLS overlay last, validated and started once (the host fragment
# without its logs pipeline, as above). Dummy certificates stand in for the
# ones deploy/compose/tls.sh makes: the TLS settings read the files at start.
mkdir "$tmp/tls"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 -subj /CN=dummy \
  -keyout "$tmp/tls/client.key" -out "$tmp/tls/client.crt" 2>/dev/null
cp "$tmp/tls/client.crt" "$tmp/tls/ca.crt"
# deploy/compose/otelcol-gateway.yaml reads ca.crt, gateway.crt and gateway.key at /etc/otelcol/tls
cp "$tmp/tls/client.crt" "$tmp/tls/gateway.crt"
cp "$tmp/tls/client.key" "$tmp/tls/gateway.key"
if docker run --rm --user "$(id -u):$(id -g)" -e OBENHUB_NAMESPACE=dummy \
  -v "$tmp/tls:/etc/otelcol/tls:ro" -v "$PWD/deploy/compose/otelcol-gateway.yaml:/c.yaml:ro" \
  "$image" validate --config=/c.yaml >"$tmp/out" 2>&1; then
  echo "ok   deploy/compose/otelcol-gateway.yaml"
else
  echo "FAIL deploy/compose/otelcol-gateway.yaml" >&2; cat "$tmp/out" >&2; failed=1
fi
deploy_files=("$PWD/packs/otelcol-base.yaml" "$PWD/packs/collector/otelcol.yaml" "$tmp/host-without-logs.yaml"
  "$PWD/packs/postgresql/otelcol.yaml" "$PWD/deploy/collector/otelcol-tls.yaml")
deploy_mounts=() deploy_args=()
for i in "${!deploy_files[@]}"; do
  deploy_mounts+=(-v "${deploy_files[$i]}:/c$i.yaml:ro")
  deploy_args+=(--config="/c$i.yaml")
done
deploy_env=(-e OBENHUB_TLS_DIR=/tls -e OBENHUB_GATEWAY_ENDPOINT=https://127.0.0.1:4318)
deploy_label="deploy/collector (base, collector, host, postgresql, otelcol-tls.yaml)"
if docker run --rm --user "$(id -u):$(id -g)" "${fragenv[@]}" "${deploy_env[@]}" \
  -v "$tmp/tls:/tls:ro" -v "$PWD/packs:/etc/otelcol-contrib/packs:ro" "${deploy_mounts[@]}" \
  "$image" validate "${deploy_args[@]}" >"$tmp/out" 2>&1; then
  echo "ok   $deploy_label"
else
  echo "FAIL $deploy_label" >&2; cat "$tmp/out" >&2; failed=1
fi
name="obenhub-lint-$$"
if docker run -d --name "$name" --user "$(id -u):$(id -g)" --tmpfs /tmp:rw,mode=1777 \
  "${fragenv[@]}" "${deploy_env[@]}" -v "$tmp/tls:/tls:ro" -v "$PWD/packs:/etc/otelcol-contrib/packs:ro" \
  "${deploy_mounts[@]}" "$image" "${deploy_args[@]}" >"$tmp/out" 2>&1; then
  i=0 up=0
  while [ "$i" -lt 30 ]; do
    if grep -q 'Everything is ready' < <(docker logs "$name" 2>&1); then up=1; break; fi
    [ "$(docker inspect -f '{{.State.Running}}' "$name")" = true ] || break
    sleep 1; i=$((i + 1))
  done
  if [ "$up" = 1 ]; then
    echo "ok   $deploy_label (started)"
  else
    echo "FAIL $deploy_label did not reach 'Everything is ready'" >&2
    docker logs "$name" 2>&1 | tail -15 >&2
    failed=1
  fi
  docker rm -f "$name" >/dev/null 2>&1 || true
else
  echo "FAIL $deploy_label" >&2; cat "$tmp/out" >&2; failed=1
fi
python3 -I scripts/check-otelcol-fragments.py \
  --lab "lab/pgha/files/otelcol.yaml.tmpl (rendered)=$tmp/pgha-node.yaml" || failed=1
exit "$failed"
