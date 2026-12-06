#!/usr/bin/env bash
# Install, upgrade or render the Collector releases of the homelab target
# (ADR 0011, decision 4): the Helm chart pinned in lab/k8s/versions.sh, the
# shared base values lab/k8s/otel/{agent,cluster}-values.yaml (not the
# lab-only *-lab-values.yaml) with the overlay
# targets/homelab/otel/{agent,cluster}-overlay.yaml on top.
#
#   collector.sh render [agent|cluster]   helm template to stdout; needs the
#                                         chart repository, no cluster
#   collector.sh dry-run                  preflight, then kubectl --dry-run=server
#                                         of both releases; changes nothing
#   collector.sh install                  preflight, inputs, helm upgrade --install
#
# Writes only into the namespace $TARGET_NS (config.sh): ConfigMaps
# obenhub-pack-postgresql and obenhub-pg-ca, Secret obenhub-gateway-client, two
# Helm releases (their release Secrets are in that namespace). The chart's
# ClusterRole and ClusterRoleBinding (k8s_attributes, k8s_observer, kubelet
# stats, k8s_cluster read pods, nodes and events cluster-wide) and their
# ClusterRoleBindings are the only cluster-scoped objects, named after the
# releases. Other namespaces are read
# only: the <Cluster>-ca Secret's ca.crt (never ca.key). Refuses to run when
# the namespace or the monitoring Secret is missing: both belong to the homelab
# repository (phase 17) and are never created here. No secret value is printed.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
repo_root="$(cd "$here/../.." && pwd)"
# shellcheck source=/dev/null
. "$here/config.sh"
# shellcheck source=/dev/null
. "$repo_root/lab/k8s/versions.sh"

mode="${1:-}"
only="${2:-}"
case "$mode" in
  render | dry-run | install) ;;
  *) echo "usage: collector.sh render [agent|cluster] | dry-run | install" >&2; exit 2 ;;
esac

# helm and kubectl come from mise.k8s.toml; re-run once under that environment
if { ! command -v helm >/dev/null || { [ "$mode" != render ] && ! command -v kubectl >/dev/null; }; } \
  && [ -z "${OBENHUB_MISE_REEXEC:-}" ] && command -v mise >/dev/null; then
  export OBENHUB_MISE_REEXEC=1
  cd "$repo_root"
  MISE_ENV=k8s exec mise exec -- "$here/scripts/collector.sh" "$@"
fi

# values are pasted into YAML with sed: refuse sed metacharacters
for v in OTEL_CHART_VERSION OTEL_CHART_REPO OTELCOL_IMAGE GATEWAY_IP GATEWAY_PORT TARGET_NS MONITOR_SECRET; do
  case "${!v:-}" in
    "" | *[\&\|\\]*) echo "$v is empty or contains & | or backslash" >&2; exit 1 ;;
  esac
done

# OTELCOL_IMAGE is repository:tag@digest
img_repo="${OTELCOL_IMAGE%%:*}"
img_rest="${OTELCOL_IMAGE#*:}"
img_tag="${img_rest%%@*}"
img_digest="${OTELCOL_IMAGE#*@}"
gateway_endpoint="https://${GATEWAY_IP}:${GATEWAY_PORT}"
pki="$here/pki"

tmp="$(mktemp -d)"
trap 'rm -rf "${tmp:?}"' EXIT
inputs_sha="${INPUTS_SHA256:-render}"

# fill <file> -> stdout with the placeholders replaced
fill() {
  sed -e "s|\${OTELCOL_IMAGE_REPOSITORY}|${img_repo}|g" \
    -e "s|\${OTELCOL_IMAGE_TAG}|${img_tag}|g" \
    -e "s|\${OTELCOL_IMAGE_DIGEST}|${img_digest}|g" \
    -e "s|\${GATEWAY_ENDPOINT}|${gateway_endpoint}|g" \
    -e "s|\${MONITOR_SECRET}|${MONITOR_SECRET}|g" \
    -e "s|\${INPUTS_SHA256}|${inputs_sha}|g" "$1"
}

# render <agent|cluster>: manifest on stdout
render() {
  local name="$1"
  fill "$repo_root/lab/k8s/otel/${name}-values.yaml" >"$tmp/${name}-lab.yaml"
  fill "$here/otel/${name}-overlay.yaml" >"$tmp/${name}-overlay.yaml"
  helm template "$name" opentelemetry-collector --repo "$OTEL_CHART_REPO" --version "$OTEL_CHART_VERSION" \
    -n "$TARGET_NS" -f "$tmp/${name}-lab.yaml" -f "$tmp/${name}-overlay.yaml"
}

if [ "$mode" = render ]; then
  case "$only" in
    "") render agent; echo '---'; render cluster ;;
    agent | cluster) render "$only" ;;
    *) echo "render: agent or cluster" >&2; exit 2 ;;
  esac
  exit 0
fi

k() { kubectl "$@"; }
kn() { kubectl -n "$TARGET_NS" "$@"; }

# Preflight: the namespace is the one ADR 0011 names, the cluster answers,
# and what the homelab repository owns exists.
if [ "$TARGET_NS" != obenhub ]; then
  echo "TARGET_NS must be obenhub (ADR 0011, decision 4), got: $TARGET_NS" >&2
  exit 1
fi
if ! k --request-timeout=15s get --raw /readyz >/dev/null 2>&1; then
  echo "the homelab cluster does not answer (kubeconfig ${KUBECONFIG}): check the kubeconfig and the network path to the nodes" >&2
  exit 1
fi
if ! k get namespace "$TARGET_NS" >/dev/null 2>&1; then
  echo "namespace $TARGET_NS does not exist: it belongs to the homelab repository (phase 17); not creating it" >&2
  exit 1
fi
for key in username password; do
  if [ "$(kn get secret "$MONITOR_SECRET" -o go-template="{{if index .data \"$key\"}}ok{{end}}" 2>/dev/null || true)" != ok ]; then
    echo "secret $MONITOR_SECRET with key $key is missing in namespace $TARGET_NS (homelab phase 17); not creating it" >&2
    exit 1
  fi
done
for f in ca.crt gateway/gateway.crt collector/otelcol.crt collector/otelcol.key; do
  [ -s "$pki/$f" ] || { echo "$pki/$f is missing: run mise run target:homelab:pki" >&2; exit 1; }
done

# The expected instances (mon/vmalert/inventory.yml) must be the live ones.
inv="$here/mon/vmalert/inventory.yml"
bad=0
for entry in $CNPG_CLUSTERS; do
  ns_name="${entry%%=*}"
  ns="${ns_name%%/*}"
  cname="${ns_name#*/}"
  obs="${entry#*=}"
  live="$(k -n "$ns" get pods -l "cnpg.io/cluster=${cname},cnpg.io/podRole=instance" \
    -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | sort)"
  want="$(sed -n "s/.*\"obenhub.cluster.name\", \"${obs}\", \"service.instance.id\", \"\([^\"]*\)\".*/\1/p" "$inv" | sort)"
  if [ -z "$live" ] || [ "$live" != "$want" ]; then
    echo "instances of ${ns}/${cname} differ from $inv: live [$(echo "$live" | tr '\n' ' ')] inventory [$(echo "$want" | tr '\n' ' ')]" >&2
    bad=1
  fi
done
[ "$bad" = 0 ] || { echo "update the inventory (and the vmalert rules' expectation) before installing" >&2; exit 1; }

# Inputs: the PostgreSQL pack, the clusters' public CAs (one bundle: sql_query
# verifies the chain with sslrootcert, which accepts several certificates) and
# the gateway client material. Only ca.crt of a cluster CA is read.
ca_bundle="$tmp/pg-ca.crt"
: >"$ca_bundle"
for entry in $CNPG_CLUSTERS; do
  ns_name="${entry%%=*}"
  ns="${ns_name%%/*}"
  cname="${ns_name#*/}"
  k -n "$ns" get secret "${cname}-ca" -o jsonpath='{.data.ca\.crt}' | base64 -d >>"$ca_bundle"
  echo >>"$ca_bundle"
done
grep -q 'BEGIN CERTIFICATE' "$ca_bundle" || { echo "no CA certificate read from ${CNPG_CLUSTERS}" >&2; exit 1; }

inputs_sha="$({ cat "$repo_root/packs/postgresql/queries.yaml" "$repo_root/packs/postgresql/queries-slow.yaml" \
  "$ca_bundle" "$pki/ca.crt" "$pki/collector/otelcol.crt" "$pki/collector/otelcol.key"
  kn get secret "$MONITOR_SECRET" -o jsonpath='{.data.username}{.data.password}'; } | sha256sum | cut -d' ' -f1)"

# ClusterRole names are per release; helm refuses to take over objects of
# another release, so a name clash fails loudly instead of being overwritten.
apply_inputs() {
  local mode_flag="$1"
  kn create configmap obenhub-pack-postgresql \
    --from-file=queries.yaml="$repo_root/packs/postgresql/queries.yaml" \
    --from-file=queries-slow.yaml="$repo_root/packs/postgresql/queries-slow.yaml" --dry-run=client -o yaml |
    kn apply "$mode_flag" -f - >/dev/null
  kn create configmap obenhub-pg-ca --from-file=ca.crt="$ca_bundle" --dry-run=client -o yaml |
    kn apply "$mode_flag" -f - >/dev/null
  kn create secret generic obenhub-gateway-client --type=kubernetes.io/tls \
    --from-file=ca.crt="$pki/ca.crt" --from-file=tls.crt="$pki/collector/otelcol.crt" \
    --from-file=tls.key="$pki/collector/otelcol.key" --dry-run=client -o yaml |
    kn apply "$mode_flag" -f - >/dev/null
}

if [ "$mode" = dry-run ]; then
  apply_inputs --dry-run=server
  for name in agent cluster; do
    render "$name" | kn apply --dry-run=server -f - >/dev/null
    echo "dry-run ok: $name"
  done
  exit 0
fi

apply_inputs --server-side
for name in agent cluster; do
  render "$name" >"$tmp/${name}.rendered.yaml"
  if [ "$(sed '/^$/d' "$tmp/${name}.rendered.yaml" | sha256sum)" = \
    "$(helm get manifest "$name" -n "$TARGET_NS" 2>/dev/null | sed '/^$/d' | sha256sum)" ]; then
    echo "release ${name}: unchanged"
    continue
  fi
  fill "$repo_root/lab/k8s/otel/${name}-values.yaml" >"$tmp/${name}-lab.yaml"
  fill "$here/otel/${name}-overlay.yaml" >"$tmp/${name}-overlay.yaml"
  helm upgrade --install "$name" opentelemetry-collector --repo "$OTEL_CHART_REPO" --version "$OTEL_CHART_VERSION" \
    -n "$TARGET_NS" -f "$tmp/${name}-lab.yaml" -f "$tmp/${name}-overlay.yaml" --history-max 3 --wait --timeout 5m
done
kn rollout status daemonset/otelcol-agent-agent --timeout=300s
kn rollout status deployment/otelcol-cluster --timeout=300s
echo "collectors ready"
