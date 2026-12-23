# shellcheck shell=bash disable=SC2034
# Pins for the Helm install of the Collector (README.md in deploy/): sourced by
# the install commands there. Same chart and image as lab/k8s/versions.sh;
# scripts/check-deploy-pins.py (part of `mise run check`) fails when they
# differ, and Renovate reads the '# renovate:' comments (renovate.json).

# Collector Helm chart opentelemetry-collector, release tag
# opentelemetry-collector-<version> of open-telemetry/opentelemetry-helm-charts.
# renovate: datasource=github-releases depName=open-telemetry/opentelemetry-helm-charts extractVersion=^opentelemetry-collector-(?<version>.+)$
OTEL_CHART_VERSION=0.185.0
OTEL_CHART_REPO=https://open-telemetry.github.io/opentelemetry-helm-charts

# Collector contrib image, set explicitly in the values (whatever the chart's
# appVersion is).
# renovate: datasource=docker
OTELCOL_IMAGE=otel/opentelemetry-collector-contrib:0.167.0@sha256:f563e1c93442c64c14b6922c9ec92ef611b74af509987e17014e685d64f2b8d0
