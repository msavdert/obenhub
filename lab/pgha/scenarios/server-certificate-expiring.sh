#!/usr/bin/env bash
# Scenario server-certificate-expiring: on one replica, install a server certificate signed by the lab CA with the same CN and subject alternative names and 5 days of validity, and reload PostgreSQL. Expect PostgresCertificateExpiring on that member (the warning tier: 5 days is under 14 and over 3). A verify-full connection still works (recorded as verify_full_connects). The original files are kept next to the new ones as <file>.obenhub-orig; revert moves them back and reloads, also after a half-finished inject, and inject first does the same on every node (a run that was killed). The new key is made on this box in a mode 700 temporary directory, goes to the node on ssh's stdin and is removed here; no key material is logged or recorded. Needs the lab CA in lab/pgha/pki (scripts/pki.sh) and the Collector's tls_check receiver (files/otelcol.yaml.tmpl, every 60 s).
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=lab/pgha/scripts/pki-lib.sh
. "$LAB_DIR/scripts/pki-lib.sh"

# ssl_cert_file and ssl_key_file of files/patroni.yml.tmpl
TLS_DIR=/etc/patroni/tls
ORIG=.obenhub-orig
DAYS=5
pki=$LAB_DIR/pki
TMP_FILES=() PARTIAL=()
EXPECT=()
VICTIM="" TMPD="" FP_BEFORE=""
EXTRA_JSON=null

# served_cert NODE: the certificate the server on NODE presents, PEM (public)
served_cert() { timeout 10 openssl s_client -starttls postgres -connect "$(node_ip "$1"):5432" </dev/null 2>/dev/null | openssl x509 2>/dev/null; }
fingerprint() { openssl x509 -noout -fingerprint -sha256 2>/dev/null; }
# served_is NODE FINGERPRINT
served_is() { [ -n "$2" ] && [ "$(served_cert "$1" | fingerprint)" = "$2" ]; }

# verify_full NODE: one connection as role app from this box that verifies the chain and the address
verify_full() {
  local pw
  pw=$(sed -n 's/^APP_PASSWORD=//p' "$ENV_FILE" | head -n1)
  [ -n "$pw" ] || return 2
  [ "$(PGPASSWORD=$pw timeout 10 psql "host=$(node_ip "$1") port=5432 dbname=app user=app sslmode=verify-full sslrootcert=$pki/ca.crt connect_timeout=5" -X -At -c 'SELECT 1' 2>/dev/null)" = 1 ]
}

# keep_originals NODE: copy certificate and key next to themselves, once (an existing copy is never
# overwritten; a copy is complete or absent). The sh runs on the node.
# shellcheck disable=SC2016
keep_originals() { rn "$1" sh -c 'cd "$1" || exit 1; for f in postgres.crt postgres.key; do [ -e "$f$2" ] && continue; cp -p "$f" "$f$2.tmp" && mv "$f$2.tmp" "$f$2" || exit 1; done' sh "$TLS_DIR" "$ORIG"; }
# drop_stale_copy NODE: the certificate in place is not this scenario's (more than DAYS + 1 days left) and a copy of a
# killed run is still there: the files were issued again since, so the copy must not come back.
# shellcheck disable=SC2016
drop_stale_copy() {
  rn "$1" cat "$TLS_DIR/postgres.crt" 2>/dev/null | openssl x509 -noout -checkend $(((DAYS + 1) * 86400)) >/dev/null 2>&1 || return 0
  rn "$1" sh -c 'cd "$1" || exit 1; [ -e "postgres.crt$2" ] || exit 0; rm -f "postgres.key${2:?}" "postgres.crt${2:?}"' sh "$TLS_DIR" "$ORIG"
}
# restore_node NODE: move the originals back where a copy exists, the certificate last (its copy says that the restore is
# not complete), then reload
# shellcheck disable=SC2016
restore_node() {
  rn "$1" sh -c 'cd "$1" || exit 1; r=0; for f in postgres.key postgres.crt; do rm -f "$f${2:?}.tmp"; if [ -e "$f$2" ]; then mv -f "$f$2" "$f" || r=1; fi; done; exit $r' sh "$TLS_DIR" "$ORIG" || return 1
  psql_n "$1" -c "SELECT pg_reload_conf()" >/dev/null
}
# install_file NODE NAME LOCAL_FILE: new content into the existing file, which keeps its owner and mode
# shellcheck disable=SC2016
install_file() { rn_in "$1" sh -c 'cat >"$1"' sh "$TLS_DIR/$2" <"$3"; }

inject() {
  local n ip fp_new mask rc
  for n in "${NODES[@]}"; do { drop_stale_copy "$n" && restore_node "$n"; } || { log "refusing: cannot put the original certificate files back on $n"; return 1; }; done
  VICTIM=$(first_replica)
  [ -n "$VICTIM" ] || return 1
  [ -s "$pki/ca.crt" ] && [ -s "$pki/ca.key" ] || { log "refusing: no lab CA in $pki"; return 1; }
  ip=$(node_ip "$VICTIM")
  EXPECT=("PostgresCertificateExpiring:$VICTIM")
  FP_BEFORE=$(served_cert "$VICTIM" | fingerprint)
  [ -n "$FP_BEFORE" ] || { log "refusing: cannot read the certificate $VICTIM serves"; return 1; }
  verify_full "$VICTIM" || { log "refusing: a verify-full connection to $VICTIM fails before the change"; return 1; }
  TMPD=$(mktemp -d) || return 1
  mask=$(umask)
  umask 077
  issue "$TMPD/postgres" "$VICTIM" serverAuth "$(node_san "$VICTIM" "$ip")" "$DAYS" >/dev/null
  rc=$?
  umask "$mask"
  rm -f "${TMP_FILES[@]}" "${pki:?}/ca.srl"
  [ "$rc" = 0 ] || { log "refusing: could not issue the short-lived certificate"; return 1; }
  fp_new=$(fingerprint <"$TMPD/postgres.crt")
  [ -n "$fp_new" ] || return 1
  keep_originals "$VICTIM" || return 1
  install_file "$VICTIM" postgres.crt "$TMPD/postgres.crt" || return 1
  install_file "$VICTIM" postgres.key "$TMPD/postgres.key" || return 1
  # the key is on the member now; this box needs it no longer
  rm -rf "${TMPD:?}"
  TMPD=""
  psql_n "$VICTIM" -c "SELECT pg_reload_conf()" >/dev/null || return 1
  wait_until 60 "$VICTIM serves the $DAYS day certificate" served_is "$VICTIM" "$fp_new" || return 1
  if verify_full "$VICTIM"; then
    extra_set verify_full_connects true
  else
    extra_set verify_full_connects false
    FAILS+=("a verify-full connection to $VICTIM fails with the $DAYS day certificate")
  fi
  extra_set victim "\"$VICTIM\""
  log "$VICTIM serves a certificate with $DAYS days left; verify-full connects"
}
after_detect() {
  local left
  left=$(vm_query "last_over_time(tlscheck.time_left{service.instance.id=\"$VICTIM\"}[5m])")
  [[ $left =~ ^-?[0-9]+$ ]] || left=null
  extra_set time_left_seconds_at_detect "$left"
  log "tlscheck.time_left of $VICTIM: $left s"
}
revert() {
  local rc=0
  if [ -n "$TMPD" ]; then rm -rf "${TMPD:?}"; TMPD=""; fi
  [ -n "$VICTIM" ] || return 0
  wait_until 180 "original certificate files back on $VICTIM" restore_node "$VICTIM" || rc=1
  if [ -n "$FP_BEFORE" ]; then
    wait_until 60 "$VICTIM serves the original certificate" served_is "$VICTIM" "$FP_BEFORE" || rc=1
  fi
  return "$rc"
}
run_scenario server-certificate-expiring
