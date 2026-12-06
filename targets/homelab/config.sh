# shellcheck shell=bash disable=SC2034
# Addresses and names of the homelab target, sourced by scripts/*.sh. Every
# value can be overridden from the environment. Facts read live 2026-12-06
# (ADR 0011); the box address is the one the homelab nodes route to (assumption
# until a pod has reached it, see README.md).

# The box: the only LAN-facing port, the gateway Collector's OTLP/HTTP with
# mutual TLS.
GATEWAY_IP="${GATEWAY_IP:-10.0.0.11}"
GATEWAY_PORT="${GATEWAY_PORT:-64318}"

# The homelab cluster (kubeconfig stays in the homelab checkout, never copied).
KUBECONFIG="${KUBECONFIG:-/home/agent/work/homelab/kubeconfig}"
export KUBECONFIG

# Owned by the homelab repository (phase 17): namespace and the basic-auth
# Secret (keys username, password) of the monitoring role.
TARGET_NS="${TARGET_NS:-obenhub}"
MONITOR_SECRET="${MONITOR_SECRET:-obenhub-monitor}"

# CloudNativePG Clusters watched: namespace/name=obenhub.cluster.name. The CA
# Secret of a Cluster is <name>-ca in its namespace (only ca.crt is read). Not
# overridable: otel/*-overlay.yaml, mon/vmalert/inventory.yml and the
# pod filters name exactly these two, so a shorter list would silently mismatch.
CNPG_CLUSTERS="database/postgres=homelab-postgres keycloak/keycloak-db=homelab-keycloak-db"

# Host ports on 127.0.0.1 (the gateway is the only one on the LAN address).
# 64xxx: no lab uses it (slice1 1xxxx, stage3 2xxxx, pgha 3xxxx, k8s 4xxxx,
# oracle 5xxxx, adb from 61440).
VM_PORT="${VM_PORT:-64428}"
VL_PORT="${VL_PORT:-64429}"
VMALERT_PORT="${VMALERT_PORT:-64880}"
VMALERT_LOGS_PORT="${VMALERT_LOGS_PORT:-64881}"
ALERTMANAGER_PORT="${ALERTMANAGER_PORT:-64093}"
GRAFANA_PORT="${GRAFANA_PORT:-64300}"
