# shellcheck shell=bash disable=SC2034
# Pinned versions for the kind lab; the one source of truth, sourced by scripts/.
# Read 2026-11-10. Renovate reads the '# renovate:' comments (renovate.json).

# kind cluster name; the kubectl context is kind-${KIND_CLUSTER}.
KIND_CLUSTER=obenhub

# kind node image: kind v0.33.0 release notes
# https://github.com/kubernetes-sigs/kind/releases/tag/v0.33.0 (tag and digest
# verified there). It should move together with kind (mise.k8s.toml): Renovate may
# propose a newer node image, and renovate.json holds back minor and major
# bumps. A node image not listed in the kind release notes is untested with
# that kind (assumption: patch releases of the same minor work).
# renovate: datasource=docker
KIND_NODE_IMAGE=kindest/node:v1.36.4@sha256:099e049362a1526b2db71494e1947aae99bd16290d7c895f2b7ea312e3cbfaed

# CloudNativePG release manifest at its release tag. The release's
# cnpg-<version>-checksums.txt lists only the kubectl-cnpg archives, not the
# manifest, so CNPG_MANIFEST_SHA256 is the sha256 of the manifest downloaded
# from CNPG_MANIFEST_URL on 2026-12-11 (the same bytes as the release asset
# cnpg-1.31.0.yaml, compared with cmp). A new CNPG_VERSION needs a new
# sha256: up.sh fails until it is updated (`curl -fsSL "$CNPG_MANIFEST_URL" |
# sha256sum`, after reading the diff). The kubectl-cnpg plugin is pinned in
# mise.k8s.toml at the same version; scripts/check-tools.sh fails when they
# differ.
# renovate: datasource=github-releases depName=cloudnative-pg/cloudnative-pg extractVersion=^v(?<version>.+)$
CNPG_VERSION=1.31.0
CNPG_MANIFEST_URL="https://raw.githubusercontent.com/cloudnative-pg/cloudnative-pg/v${CNPG_VERSION}/releases/cnpg-${CNPG_VERSION}.yaml"
CNPG_MANIFEST_SHA256=8c21ba315125dc9b32f7c7e91dd25afd417b13865d5d4b1fd924b3387a404520

# PostgreSQL 19 operand: DefaultImageName at tags v1.30.3 and v1.31.0 of
# pkg/versions/versions.go in cloudnative-pg/cloudnative-pg is
# ghcr.io/cloudnative-pg/postgresql:19.0-system-trixie (read 2026-12-10 and
# 2026-12-11; the digest below re-read on 2026-12-11, unchanged);
# 19.0 is the newest 19 minor in the registry tag list of that day (the
# dated 19.0-<timestamp>-system-trixie tags are rebuilds of 19.0). The digest
# is the multi-arch index digest, read from the registry with `docker buildx
# imagetools inspect` on 2026-12-10. Moving from 18 to 19 is a manual stage
# decision: renovate.json disables major updates of this image.
# renovate: datasource=docker
PG_IMAGE=ghcr.io/cloudnative-pg/postgresql:19.0-system-trixie@sha256:d8fa1853a8fa8f124d1396b410ab1f94ba5d143dc631ce8b017e32122225e4b3

# Collector Helm chart opentelemetry-collector, release tag
# opentelemetry-collector-<version> of open-telemetry/opentelemetry-helm-charts
# (Chart.yaml version 0.183.2, appVersion 0.165.0, read 2026-11-30).
# renovate: datasource=github-releases depName=open-telemetry/opentelemetry-helm-charts extractVersion=^opentelemetry-collector-(?<version>.+)$
OTEL_CHART_VERSION=0.184.3
OTEL_CHART_REPO=https://open-telemetry.github.io/opentelemetry-helm-charts

# Collector contrib image: the version lab/pgha/versions.sh OTELCOL_VERSION and
# lab/pgha/mon/compose.yaml run (the chart's appVersion is older; the image is
# set explicitly). The digest is the multi-arch index digest, read from the
# registry with `docker buildx imagetools inspect` on 2026-11-30.
# renovate: datasource=docker
OTELCOL_IMAGE=otel/opentelemetry-collector-contrib:0.166.0@sha256:3e18fe04181de50bdd72e23ad4a4d6214b54351e63d496f1c58127cc4541ad7f
