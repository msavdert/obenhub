#!/usr/bin/env bash
# CA of the homelab target's gateway, the gateway's server certificate, the
# client certificate the in-cluster Collectors present and the one of the box's
# Collector (targets/box, the same stack). openssl only. Output:
# targets/homelab/pki/ (gitignored). Idempotent: an existing file is kept; to
# re-issue, delete the file or the whole directory. A rollback of the box loses
# the directory: run this again, then scripts/collector.sh to ship the new
# ca.crt, client certificate and key to the cluster (ADR 0011, decision 2).
# Same layout and lifetimes as lab/pgha/scripts/pki.sh (CA 10 years, leaf 2
# years: lab choices, not taken from a source). Kept as a short copy, not a
# call into that script: it takes its directory, node list and CA name from
# the pgha lab files (nodes.sh) and cannot be parameterised without changing
# what it generates for pgha.
set -euo pipefail

dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=/dev/null
. "$dir/config.sh"
pki="$dir/pki"
umask 077
mkdir -p "$pki/gateway" "$pki/collector"

TMP_FILES=() PARTIAL=()
cleanup() { rm -f "${TMP_FILES[@]}" "${PARTIAL[@]}" "$pki/ca.srl"; }
trap cleanup EXIT

if { [ -s "$pki/ca.key" ] && [ ! -s "$pki/ca.crt" ]; } || { [ ! -s "$pki/ca.key" ] && [ -s "$pki/ca.crt" ]; }; then
  echo "pki: only one of ca.key and ca.crt exists in $pki; restore both or remove the whole directory" >&2
  exit 1
fi
if [ ! -s "$pki/ca.key" ]; then
  PARTIAL+=("$pki/ca.key" "$pki/ca.crt")
  openssl ecparam -name prime256v1 -genkey -noout -out "$pki/ca.key"
  openssl req -x509 -new -key "$pki/ca.key" -sha256 -days 3650 \
    -subj "/CN=obenhub homelab target CA" \
    -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
    -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -out "$pki/ca.crt"
  PARTIAL=()
  echo "pki: created CA"
fi

# issue <path-prefix> <CN> <extendedKeyUsage> <SAN list or empty>
issue() {
  local prefix="$1" cn="$2" eku="$3" san="$4" ext csr
  if [ -s "$prefix.crt" ] && [ -s "$prefix.key" ]; then return 0; fi
  ext="$(mktemp)"
  csr="$(mktemp)"
  TMP_FILES+=("$ext" "$csr")
  rm -f "$prefix.key" "$prefix.crt"
  PARTIAL+=("$prefix.key" "$prefix.crt")
  {
    echo "basicConstraints=CA:FALSE"
    echo "keyUsage=critical,digitalSignature,keyEncipherment"
    echo "extendedKeyUsage=$eku"
    [ -z "$san" ] || echo "subjectAltName=$san"
  } >"$ext"
  openssl ecparam -name prime256v1 -genkey -noout -out "$prefix.key"
  openssl req -new -key "$prefix.key" -subj "/CN=$cn" -out "$csr"
  openssl x509 -req -in "$csr" -CA "$pki/ca.crt" -CAkey "$pki/ca.key" -CAcreateserial \
    -days 730 -sha256 -extfile "$ext" -out "$prefix.crt"
  rm -f "$ext" "$csr"
  PARTIAL=()
  echo "pki: issued $prefix.crt"
}

issue "$pki/gateway/gateway" "obenhub-homelab-gateway" "serverAuth" \
  "DNS:obenhub-homelab-gateway,IP:$GATEWAY_IP"
issue "$pki/collector/otelcol" "otelcol-homelab" "clientAuth" ""
# The box's own Collector (targets/box): a client certificate of its own. Its
# container runs as an unprivileged user, not the owner of these files, and
# mounts the three of them one by one; on the box pki/ (0700) still closes
# them to other users. Copies and modes change only when they differ: a new
# change time would make target:box:up recreate the container.
mkdir -p "$pki/box"
issue "$pki/box/client" "otelcol-box" "clientAuth" ""
cmp -s "$pki/ca.crt" "$pki/box/ca.crt" || cp "$pki/ca.crt" "$pki/box/ca.crt"
for f in "$pki/box/ca.crt" "$pki/box/client.crt" "$pki/box/client.key"; do
  [ "$(stat -c %a "$f")" = 644 ] || chmod 644 "$f"
done
rm -f "$pki/ca.srl"
echo "pki: $pki complete"
