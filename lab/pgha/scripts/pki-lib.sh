#!/usr/bin/env bash
# Issuing a leaf certificate with the lab CA of pki.sh, openssl only. Sourced by
# pki.sh and by the scenario server-certificate-expiring; do not run it.
# The caller sets pki (the directory that holds ca.crt and ca.key) and the
# arrays TMP_FILES and PARTIAL, removes their files on exit, and runs with
# umask 077.

# node_san NAME IP: the subject alternative names of a node's certificates
node_san() { printf 'DNS:%s,DNS:localhost,IP:%s,IP:127.0.0.1' "$1" "$2"; }

# issue <path-prefix> <CN> <extendedKeyUsage> <SAN list or empty> [days]
# An existing pair is kept. Returns non-zero when a step fails, also without
# set -e; the half-written pair is then in PARTIAL.
issue() {
  local prefix="$1" cn="$2" eku="$3" san="$4" days="${5:-730}" ext csr
  if [ -s "$prefix.crt" ] && [ -s "$prefix.key" ]; then return 0; fi
  ext="$(mktemp)" || return 1
  csr="$(mktemp)" || return 1
  TMP_FILES+=("$ext" "$csr")
  # a failed run leaves no half pair: the next run issues both again
  rm -f "$prefix.key" "$prefix.crt"
  PARTIAL+=("$prefix.key" "$prefix.crt")
  {
    echo "basicConstraints=CA:FALSE"
    echo "keyUsage=critical,digitalSignature,keyEncipherment"
    echo "extendedKeyUsage=$eku"
    [ -z "$san" ] || echo "subjectAltName=$san"
  } >"$ext" || return 1
  openssl ecparam -name prime256v1 -genkey -noout -out "$prefix.key" || return 1
  openssl req -new -key "$prefix.key" -subj "/CN=$cn" -out "$csr" || return 1
  openssl x509 -req -in "$csr" -CA "${pki:?}/ca.crt" -CAkey "$pki/ca.key" -CAcreateserial \
    -days "$days" -sha256 -extfile "$ext" -out "$prefix.crt" || return 1
  rm -f "$ext" "$csr"
  PARTIAL=()
  echo "pki: issued $prefix.crt"
}
