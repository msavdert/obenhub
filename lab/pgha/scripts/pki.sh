#!/usr/bin/env bash
# Lab CA and per-node certificates for the pgha VMs, openssl only.
# Output: lab/pgha/pki/ (gitignored). ca.key is created here and never copied
# to a VM; provision.sh ships ca.crt, node certs and node keys only.
# Idempotent: an existing file is kept, so rerunning changes nothing. To
# re-issue, delete the file (or the whole directory) and run again.
#
# Layout, per node <n>:
#   <n>/etcd.{crt,key}      etcd server and peer (EKU serverAuth+clientAuth: etcd
#                           uses the same cert to dial its peers, see etcd
#                           security docs, "Example 3: Multiple member cluster"
#                           which uses one cert for both roles)
#   <n>/postgres.{crt,key}  PostgreSQL server
#   <n>/patroni.{crt,key}   Patroni REST API (server; clientAuth too, members
#                           call each other's API)
#   patroni-etcd.{crt,key}  client cert Patroni presents to etcd (shared)
#   etcdctl.{crt,key}       client cert for etcdctl on the VMs (shared)
#   <n>/otelcol.{crt,key}   client cert the node Collector presents to the
#                           telemetry gateway (mutual TLS)
#   gateway/gateway.{crt,key}  server cert of the gateway, SAN IP GATEWAY_IP
#                           (nodes.sh); stays on this box, mounted into the
#                           gateway container
# The CA signs every certificate, so any of them passes the gateway's client
# check (client_ca_file is the whole CA). That is a lab simplification.
# Assumption: lifetimes (CA 10 years, leaf 2 years) are lab choices, not
# taken from a source.
set -euo pipefail

dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=/dev/null
. "$dir/lab-config.sh"
lab_config "$dir/nodes.sh"
pki="$dir/pki"
umask 077
mkdir -p "$pki"

# temp files of issue(), and the key/certificate being written when openssl
# fails; openssl errors go to the terminal
TMP_FILES=() PARTIAL=()
cleanup() { rm -f "${TMP_FILES[@]}" "${PARTIAL[@]}" "$pki/ca.srl"; }
trap cleanup EXIT

# a new CA is made only when neither file exists: half a CA means a damaged
# directory, and a new CA would not match the certificates already issued
if { [ -s "$pki/ca.key" ] && [ ! -s "$pki/ca.crt" ]; } || { [ ! -s "$pki/ca.key" ] && [ -s "$pki/ca.crt" ]; }; then
  echo "pki: only one of ca.key and ca.crt exists in $pki; restore both or remove the whole directory" >&2
  exit 1
fi
if [ ! -s "$pki/ca.key" ]; then
  PARTIAL+=("$pki/ca.key" "$pki/ca.crt")
  openssl ecparam -name prime256v1 -genkey -noout -out "$pki/ca.key"
  openssl req -x509 -new -key "$pki/ca.key" -sha256 -days 3650 \
    -subj "/CN=obenhub pgha lab CA" \
    -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
    -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -out "$pki/ca.crt"
  PARTIAL=()
  echo "pki: created CA"
fi

# shellcheck source=lab/pgha/scripts/pki-lib.sh
. "$dir/scripts/pki-lib.sh"

for entry in $NODES; do
  n="${entry%%=*}"
  ip="${entry#*=}"
  mkdir -p "$pki/$n"
  san="$(node_san "$n" "$ip")"
  issue "$pki/$n/etcd" "$n" "serverAuth,clientAuth" "$san"
  issue "$pki/$n/postgres" "$n" "serverAuth" "$san"
  issue "$pki/$n/patroni" "$n" "serverAuth,clientAuth" "$san"
  issue "$pki/$n/otelcol" "otelcol-$n" "clientAuth" ""
done
mkdir -p "$pki/gateway"
issue "$pki/gateway/gateway" "obenhub-pgha-gateway" "serverAuth" "DNS:obenhub-pgha-gateway,IP:$GATEWAY_IP"
issue "$pki/patroni-etcd" "patroni" "clientAuth" ""
issue "$pki/etcdctl" "etcdctl" "clientAuth" ""
rm -f "$pki/ca.srl"
echo "pki: $pki complete"
