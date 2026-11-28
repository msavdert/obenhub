#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Install test of docs/guides/monitor/managed.md (roadmap G1d): PostgreSQL run
# by a cloud provider, watched by a Collector that runs on this machine (the
# Collector cannot run on the database host of a managed service). The backend
# of deploy/compose and the Collector (a container of the gateway's image,
# packs collector and postgresql, no host pack) run here; the database is a
# free service of the provider, reached over the internet with TLS verified
# against the provider's CA. It then runs the assertions of lib.sh: the
# heartbeat, nothing but Watchdog firing, the dead-man cadence and the panels of
# the PostgreSQL dashboard, with the panels that cannot have data on that
# provider accepted empty for the measured reason. One JSON line per run goes
# to deploy/results/runs.jsonl ("test": "managed-test", with the provider and
# the server version). Needs docker, jq, curl, openssl, psql, python3 and op
# (1Password CLI) on this machine; takes about 20 minutes. Not part of
# `mise run check`.
#   mise run deploy:managed-test -- <supabase|aiven>
#
# Providers, credentials (op:// references, read with `op read` into the
# script's memory) and what the test changes there:
#   supabase  the project named MANAGED_TEST_SUPABASE_PROJECT (default
#             proj-obenhub), Management API token MANAGED_TEST_SUPABASE_TOKEN_REF
#             (default op://dotfiles/supabase-token-obenhub/token), password of
#             the role postgres MANAGED_TEST_SUPABASE_DBPW_REF (default
#             op://dotfiles/supabase-token-obenhub/db-password). Reached through
#             the Supavisor session pooler (port 5432 of the pooler host the API
#             reports): this machine has no IPv6, and the direct host of a free
#             project resolves to IPv6 only (assumption from the provider's
#             docs; not measured here). Creates the role otel_monitor with
#             monitoring-role.sql and sets its search_path (the guide's step).
#   aiven     the one PostgreSQL service on a free plan in project
#             MANAGED_TEST_AIVEN_PROJECT (default obenhub), API token
#             MANAGED_TEST_AIVEN_TOKEN_REF (default
#             op://dotfiles/aiven-token-obenhub/token). The API does not return
#             the real avnadmin password, so the test sets a fresh one through
#             the API (reset-credentials) and keeps it in memory only: anything
#             else that logs in as avnadmin stops working, which is why only a
#             free-plan service is accepted. Creates otel_monitor with
#             monitoring-role-limited.sql, and creates pg_stat_statements in
#             defaultdb when it is not there.
#
# Fail closed: before it changes anything the test refuses (exit 2, no evidence
# line) when a port of the backend or a container name is taken, when the
# provider's API does not show exactly the expected target in a running state,
# when Supabase's served CA does not match the pinned fingerprint, when Aiven's
# ip_filter admits the whole internet, or when the role otel_monitor already
# exists (never touched). The one exception is Aiven's password reset, which
# must come first because nothing else can log in; it changes nothing but that
# password. On exit it stops its containers, drops otel_monitor (and the
# extension when it created it) and takes the backend down; a teardown failure
# fails the run.
#
# Secrets: the API tokens and passwords live in shell variables of this process.
# curl gets headers and bodies on a file descriptor (printf is a shell builtin,
# so no value is in an argv), psql gets PGPASSWORD in its environment only, and
# the Collector container gets its password as `docker run -e NAME` with the
# value exported in this process (docker inspect shows it to whoever can use
# docker on this machine). The role's password reaches the server only as a
# SCRAM-SHA-256 verifier computed here, because the provider's statement log
# (Supabase: log_statement = ddl, measured) and pg_stat_statements would keep a
# plain ALTER ROLE ... PASSWORD. Error lines printed from the Collector's log
# have the monitoring password removed.
#
# Environment: MANAGED_TEST_PORT_BASE (default 61400; six ports from there on
# 127.0.0.1), MANAGED_TEST_EVIDENCE=0 to skip the runs.jsonl line,
# MANAGED_TEST_SETTLE=<seconds> to shorten the settle while debugging (no
# evidence line then).
# shellcheck disable=SC2329  # functions are called from the EXIT trap and settle_wait
set -euo pipefail

# shellcheck source=deploy/test/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TEST_NAME=managed-test
provider="${1:-}"
case "$provider" in
  supabase | aiven) ;;
  *) echo "usage: managed-test.sh <supabase|aiven>   (see the header for the environment)" >&2; exit 2 ;;
esac
[ $# -eq 1 ] || { echo "usage: managed-test.sh <supabase|aiven>" >&2; exit 2; }

project="obenhub-managed-test"
mon="${project}_mon"
colc="$project-otelcol"
OTELCOL_IMAGE="$(sed -n '/^  gateway:/,/^  victoriametrics:/s/^    image: *\(\S*\).*/\1/p' "$repo/deploy/compose/compose.yaml")"
[ -n "$OTELCOL_IMAGE" ] || { echo "managed-test: gateway image not found in compose.yaml" >&2; exit 2; }
# Supabase's root CA, the file the dashboard offers as prod-ca-2021.crt; its
# SHA-256 fingerprint as read on 2026-11-28 from the download below and from the
# chain the pooler serves (both the same). A different file is refused.
SUPABASE_CA_URL=https://supabase-downloads.s3-ap-southeast-1.amazonaws.com/prod/ssl/prod-ca-2021.crt
SUPABASE_CA_SHA256=80:70:25:AD:50:D4:ED:21:9D:2C:9C:7D:29:9C:00:4F:82:4E:B0:0C:F7:F6:5A:FE:F6:07:D0:7B:72:E6:CA:FA

base="${MANAGED_TEST_PORT_BASE:-61400}"
p_grafana=$base p_vm=$((base + 1)) p_vl=$((base + 2)) p_vmalert=$((base + 3)) p_am=$((base + 4)) p_gw=$((base + 5))
refuse() { echo "managed-test: $*" >&2; exit 2; }

# ---- preflight, read-only (a refusal writes no evidence line)
for c in docker jq curl openssl psql python3 op ss; do command -v "$c" >/dev/null || refuse "$c is not installed"; done
lib_check_ports "set MANAGED_TEST_PORT_BASE"
[ -z "$(docker ps -aq -f name="^$colc\$")" ] || refuse "a container $colc exists; remove it yourself first"
[ -z "$(docker ps -aq --filter "label=com.docker.compose.project=$project")" ] || refuse "the compose project $project has containers; take it down yourself first"
pre="$(mktemp -d)"
# the preflight's directory goes on any exit, a signal included (lib_init replaces these traps)
trap 'rm -rf "${pre:?}"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# api_get <url>: GET with the provider's token; the header travels on a file descriptor
api_get() {
  case "$provider" in
    supabase) curl -fsS --max-time 30 -H @<(printf 'Authorization: Bearer %s\n' "$api_token") "$1" ;;
    aiven) curl -fsS --max-time 30 -H @<(printf 'Authorization: aivenv1 %s\n' "$api_token") "$1" ;;
  esac
}

if [ "$provider" = supabase ]; then
  api_token="$(op read "${MANAGED_TEST_SUPABASE_TOKEN_REF:-op://dotfiles/supabase-token-obenhub/token}")" || refuse "op read of the Supabase token failed"
  name="${MANAGED_TEST_SUPABASE_PROJECT:-proj-obenhub}"
  projects=$(api_get https://api.supabase.com/v1/projects) || refuse "GET /v1/projects failed"
  [ "$(jq --arg n "$name" '[.[] | select(.name == $n)] | length' <<<"$projects")" = 1 ] || refuse "not exactly one Supabase project named $name"
  ref=$(jq -r --arg n "$name" '.[] | select(.name == $n) | .ref' <<<"$projects")
  status=$(jq -r --arg n "$name" '.[] | select(.name == $n) | .status' <<<"$projects")
  region=$(jq -r --arg n "$name" '.[] | select(.name == $n) | .region' <<<"$projects")
  # a paused free project is refused, never restored by the test
  [ "$status" = ACTIVE_HEALTHY ] || refuse "project $name is $status, not ACTIVE_HEALTHY (a paused project is restored by you, not by the test)"
  pooler=$(api_get "https://api.supabase.com/v1/projects/$ref/config/database/pooler") || refuse "GET pooler config failed"
  pghost=$(jq -r '[.[] | select(.database_type == "PRIMARY")][0].db_host' <<<"$pooler")
  [[ "$pghost" == *.pooler.supabase.com ]] || refuse "pooler host '$pghost' is not *.pooler.supabase.com"
  # session mode is port 5432 of the pooler host; the API reports the transaction port (6543)
  pgport=5432 pgdb=postgres admin_user="postgres.$ref" mon_user="otel_monitor.$ref"
  curl -fsS --max-time 30 -o "$pre/pg-ca.crt" "$SUPABASE_CA_URL" || refuse "download of $SUPABASE_CA_URL failed"
  fp=$(openssl x509 -in "$pre/pg-ca.crt" -noout -fingerprint -sha256 | sed 's/^.*=//')
  [ "$fp" = "$SUPABASE_CA_SHA256" ] || refuse "Supabase CA fingerprint $fp is not the pinned $SUPABASE_CA_SHA256"
  admin_pw="$(op read "${MANAGED_TEST_SUPABASE_DBPW_REF:-op://dotfiles/supabase-token-obenhub/db-password}")" || refuse "op read of the Supabase database password failed"
  role_sql="$repo/packs/postgresql/monitoring-role.sql"
  target_desc=$(jq -nc --arg r "$region" --arg h "$pghost" '{plan: "free", region: $r, connection: "Supavisor session pooler", host: $h, port: 5432}')
else
  api_token="$(op read "${MANAGED_TEST_AIVEN_TOKEN_REF:-op://dotfiles/aiven-token-obenhub/token}")" || refuse "op read of the Aiven token failed"
  aproj="${MANAGED_TEST_AIVEN_PROJECT:-obenhub}"
  services=$(api_get "https://api.aiven.io/v1/project/$aproj/service") || refuse "GET services of project $aproj failed"
  [ "$(jq '[.services[] | select(.service_type == "pg" and (.plan | startswith("free-")))] | length' <<<"$services")" = 1 ] \
    || refuse "project $aproj has not exactly one PostgreSQL service on a free plan"
  svc=$(jq -r '.services[] | select(.service_type == "pg" and (.plan | startswith("free-"))) | .service_name' <<<"$services")
  sj=$(api_get "https://api.aiven.io/v1/project/$aproj/service/$svc") || refuse "GET service $svc failed"
  [ "$(jq -r .service.state <<<"$sj")" = RUNNING ] || refuse "service $svc is $(jq -r .service.state <<<"$sj"), not RUNNING"
  jq -e '.service.user_config.ip_filter | length > 0 and all(.[]; . != "0.0.0.0/0" and . != "::/0")' <<<"$sj" >/dev/null \
    || refuse "ip_filter of $svc admits the whole internet; the test would create a login role there"
  pghost=$(jq -r '.service.service_uri_params.host' <<<"$sj")
  pgport=$(jq -r '.service.service_uri_params.port' <<<"$sj")
  pgdb=$(jq -r '.service.service_uri_params.dbname' <<<"$sj")
  admin_user=$(jq -r '.service.service_uri_params.user' <<<"$sj")
  [ "$admin_user" = avnadmin ] || refuse "service admin is '$admin_user', not avnadmin"
  mon_user=otel_monitor
  api_get "https://api.aiven.io/v1/project/$aproj/kms/ca" | jq -r .certificate >"$pre/pg-ca.crt" || refuse "GET project CA failed"
  fp=$(openssl x509 -in "$pre/pg-ca.crt" -noout -fingerprint -sha256 | sed 's/^.*=//') || refuse "the project CA is not a certificate"
  role_sql="$repo/packs/postgresql/monitoring-role-limited.sql"
  target_desc=$(jq -c '{plan: .service.plan, region: .service.cloud_name, connection: "direct, the service URI", host: .service.service_uri_params.host, port: (.service.service_uri_params.port | tonumber), ip_filter_entries: (.service.user_config.ip_filter | length)}' <<<"$sj")
  # the only change before the database checks: a fresh avnadmin password (see the header)
  admin_pw="$(openssl rand -hex 16)"
  printf '{"operation":"reset-credentials","new_password":"%s"}' "$admin_pw" |
    curl -fsS --max-time 60 -X PUT -H @<(printf 'Authorization: aivenv1 %s\n' "$api_token") -H 'Content-Type: application/json' \
      --data @- "https://api.aiven.io/v1/project/$aproj/service/$svc/user/avnadmin" >/dev/null || refuse "avnadmin password reset failed"
fi
unset api_token

conn() { echo "host=$pghost port=$pgport dbname=$pgdb user=$1 sslmode=verify-full sslrootcert=$2 connect_timeout=20"; }
# admin_psql / mon_psql: the password in the environment of psql only
admin_psql() { PGPASSWORD="$admin_pw" psql "$(conn "$admin_user" "$cafile")" -X -v ON_ERROR_STOP=1 -q "$@"; }
mon_psql() { PGPASSWORD="$monpw" psql "$(conn "$mon_user" "$cafile")" -X -v ON_ERROR_STOP=1 -q "$@"; }

cafile="$pre/pg-ca.crt"
ok=false
for _ in 1 2 3 4 5 6; do   # Aiven applies a reset password within seconds
  if admin_psql -Atc 'SELECT 1' >/dev/null 2>&1; then ok=true; break; fi
  sleep 5
done
$ok || { admin_psql -Atc 'SELECT 1' >&2 || true; refuse "cannot log in as $admin_user with sslmode=verify-full"; }
pgv=$(admin_psql -Atc 'SELECT version()')
pgnum=$(admin_psql -Atc 'SHOW server_version_num')
[ "$(admin_psql -Atc "SELECT count(*) FROM pg_roles WHERE rolname = 'otel_monitor'")" = 0 ] \
  || refuse "the role otel_monitor exists on the target; it is never touched (drop it yourself when it is a leftover of this test)"
if [ "$provider" = supabase ]; then
  [ "$(admin_psql -Atc "SELECT pg_has_role(current_user, 'pg_monitor', 'MEMBER WITH ADMIN OPTION')")" = t ] \
    || refuse "$admin_user cannot grant pg_monitor; monitoring-role.sql would fail"
fi

# ---- from here on the test changes things; the EXIT trap of lib.sh undoes them
trap - EXIT
lib_init
mv "$pre/pg-ca.crt" "$tmp/pg-ca.crt"
rm -rf "${pre:?}"
cafile="$tmp/pg-ca.crt"
EVIDENCE_IMAGES="$OTELCOL_IMAGE"
EVIDENCE_EXTRA=$(jq -nc --arg p "$provider" --arg v "$pgv" --argjson n "$pgnum" --argjson t "$target_desc" --arg fp "$fp" \
  '{provider: $p, pg_version: $v, pg_version_num: $n, target: ($t + {tls: "sslmode verify-full", ca_sha256: $fp})}')
settle_packs="collector postgresql"
panel_runs=("$repo/packs/postgresql/dashboards/postgresql.json|pg-1|main")
declare -A panel_legit=()

a_role=false a_ext=false
teardown() {
  set +e
  docker rm -f "$colc" >/dev/null 2>&1
  if $a_ext; then
    admin_psql -c 'DROP EXTENSION IF EXISTS pg_stat_statements' || fail "teardown: DROP EXTENSION pg_stat_statements"
  fi
  if $a_role; then
    # the preflight found no such role, so one that exists is ours; the
    # privilege on schema extensions (Supabase) would block DROP ROLE
    if [ "$provider" = supabase ] && [ "$(admin_psql -Atc "SELECT count(*) FROM pg_roles WHERE rolname = 'otel_monitor'")" = 1 ]; then
      admin_psql -c 'REVOKE USAGE ON SCHEMA extensions FROM otel_monitor' || fail "teardown: REVOKE USAGE ON SCHEMA extensions"
    fi
    admin_psql -c 'DROP ROLE IF EXISTS otel_monitor' || fail "teardown: DROP ROLE otel_monitor"
    [ "$(admin_psql -Atc "SELECT count(*) FROM pg_roles WHERE rolname = 'otel_monitor'")" = 0 ] || fail "teardown: otel_monitor still exists"
  fi
  unset admin_pw monpw OBENHUB_PG_PASSWORD
  backend_down
  tmp_remove
}
collector_alive() { docker ps -q -f name="^$colc\$" | grep -q .; }
collector_diag() { docker logs --tail 30 "$colc" 2>&1 | sed "s/$monpw/<redacted>/g"; }

# a. backend, the Collector reaches the gateway by its network alias
backend_up gateway
# backend_up records its failure and returns; stop before anything is created at the provider
# (the EXIT trap tears down and writes the failed evidence line)
[ ${#failures[@]} -eq 0 ] || exit 1

# b. the monitoring role; the password goes to the server as a SCRAM verifier
monpw="$(openssl rand -hex 12)"
# shellcheck disable=SC2016  # Python source, nothing to expand
scram_py='import base64, hashlib, hmac, os, sys
pw = sys.stdin.readline().rstrip("\n").encode()
salt, it = os.urandom(16), 4096
sp = hashlib.pbkdf2_hmac("sha256", pw, salt, it)
ck = hmac.new(sp, b"Client Key", hashlib.sha256).digest()
sk = hmac.new(sp, b"Server Key", hashlib.sha256).digest()
b = lambda x: base64.b64encode(x).decode()
print(f"SCRAM-SHA-256${it}:{b(salt)}${b(hashlib.sha256(ck).digest())}:{b(sk)}")'
OTEL_MONITOR_PASSWORD="$(printf '%s\n' "$monpw" | python3 -I -c "$scram_py")"
export OTEL_MONITOR_PASSWORD
a_role=true
log "role: ${role_sql#"$repo"/} as $admin_user"
admin_psql -c '\getenv mon_pw OTEL_MONITOR_PASSWORD' -f "$role_sql" | sed 's/^/  /' || fail "${role_sql##*/}"
unset OTEL_MONITOR_PASSWORD
if [ "$provider" = supabase ]; then
  # pg_stat_statements lives in schema extensions. postgres has the schema on
  # its search_path by a role setting and USAGE on it; a new role has neither
  # (measured: a debug run without these two statements got 42P01 "relation
  # pg_stat_statements does not exist" from the statement query, and an
  # interrupted run with the search_path but no USAGE got the same). Recorded: whether
  # otel_monitor had USAGE before, and how many database-wide search_path
  # settings exist (none means only the role setting adds the schema).
  usage_before=$(admin_psql -Atc "SELECT has_schema_privilege('otel_monitor', 'extensions', 'USAGE')")
  dbwide=$(admin_psql -Atc "SELECT count(*) FROM pg_db_role_setting WHERE setrole = 0 AND array_to_string(setconfig, ',') LIKE '%search_path=%'")
  admin_psql -c 'GRANT USAGE ON SCHEMA extensions TO otel_monitor' || fail "GRANT USAGE ON SCHEMA extensions"
  # shellcheck disable=SC2016  # $user is PostgreSQL's
  admin_psql -c 'ALTER ROLE otel_monitor SET search_path = "$user", public, extensions' || fail "ALTER ROLE otel_monitor SET search_path"
  EVIDENCE_EXTRA=$(jq -c --argjson n "$dbwide" --arg u "$usage_before" \
    '.target.database_wide_search_path_settings = $n | .target.extensions_schema_usage_before_grant = ($u == "t")' <<<"$EVIDENCE_EXTRA")
else
  if [ "$(admin_psql -Atc "SELECT count(*) FROM pg_extension WHERE extname = 'pg_stat_statements'")" = 0 ]; then
    a_ext=true
    admin_psql -c 'CREATE EXTENSION pg_stat_statements' || fail "CREATE EXTENSION pg_stat_statements"
  fi
fi
# the login the Collector will use, and what the role holds
ok=false
for _ in 1 2 3 4 5 6; do
  if [ "$(mon_psql -Atc 'SELECT current_user' 2>/dev/null)" = otel_monitor ]; then ok=true; break; fi
  sleep 5
done
$ok || { mon_psql -Atc 'SELECT 1' >&2 || true; fail "otel_monitor cannot log in as $mon_user"; }
held=$(mon_psql -Atc "SELECT coalesce(json_object_agg(r, pg_has_role(current_user, r, 'USAGE')), '{}') FROM unnest(ARRAY['pg_monitor', 'pg_read_all_settings', 'pg_read_all_stats', 'pg_stat_scan_tables', 'pg_use_reserved_connections']) r WHERE EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r)")
pss=$(mon_psql -Atc "SELECT coalesce((SELECT extversion FROM pg_extension WHERE extname = 'pg_stat_statements'), 'none')")
# a created but not preloaded extension errors on read; the message is the evidence
if pssr=$(mon_psql -Atc 'SELECT count(*) FROM pg_stat_statements' 2>&1); then
  pss="$pss, rows visible to otel_monitor: $pssr"
else
  # psql prints ERROR:, then DETAIL/LINE/caret lines: keep the ERROR line, or all lines joined
  pss="$pss, read as otel_monitor failed: $(grep -m1 '^ERROR' <<<"$pssr" || tr '\n' ' ' <<<"$pssr")"
fi
maxc=$(mon_psql -Atc "SELECT current_setting('max_connections') || '/' || current_setting('superuser_reserved_connections') || '/' || coalesce(current_setting('reserved_connections', true), '-')")
log "otel_monitor holds $held; pg_stat_statements $pss; max/superuser_reserved/reserved connections $maxc"
EVIDENCE_EXTRA=$(jq -c --argjson h "$held" --arg s "$pss" --arg m "$maxc" --arg r "${role_sql#"$repo"/}" \
  '.target.role = {script: $r, password: "SCRAM verifier", predefined_roles_held: $h} | .target.pg_stat_statements = $s | .target.max_superuser_reserved_reserved_connections = $m' <<<"$EVIDENCE_EXTRA")

# c. the Collector on this machine: a container on the backend's network
oc="$tmp/otelcol"
install -d "$oc/packs" "$oc/tls"
cp "$repo/packs/otelcol-base.yaml" "$oc/packs/"
for p in collector postgresql; do cp -r "$repo/packs/$p" "$oc/packs/"; done
cp "$repo/deploy/collector/otelcol-tls.yaml" "$oc/"
cp "$cdir/tls/ca.crt" "$cdir/tls/client.crt" "$cdir/tls/client.key" "$tmp/pg-ca.crt" "$oc/tls/"
overlay=()
if [ "$pgdb" != postgres ]; then
  # The pack's query list and the receiver's cluster-wide queries connect to
  # database postgres; Aiven has none (measured: 3D000 from both). The receiver
  # takes another database as connect_database (contrib v0.165.0,
  # receiver/postgresqlreceiver/config.go line 66).
  printf 'receivers:\n  postgresql/obenhub-postgresql:\n    connect_database: %s\n  sql_query/obenhub-postgresql:\n    database: %s\n' "$pgdb" "$pgdb" >"$oc/managed-overlay.yaml"
  overlay=(--config=/etc/otelcol-contrib/managed-overlay.yaml)
fi
export OBENHUB_GATEWAY_ENDPOINT=https://gateway:4318 OBENHUB_STORAGE_DIR=/var/lib/otelcol-contrib/obenhub \
  OBENHUB_TLS_DIR=/etc/otelcol-contrib/tls OBENHUB_SERVICE_NAMESPACE=obenhub OBENHUB_COLLECTOR_INSTANCE_ID=otelcol-host-1 \
  OBENHUB_CLUSTER_NAME=main OBENHUB_PG_HOST="$pghost" OBENHUB_PG_PORT="$pgport" OBENHUB_PG_INSTANCE_ID=pg-1 \
  OBENHUB_PG_USER="$mon_user" OBENHUB_PG_DATABASES="[$pgdb]" OBENHUB_PG_SLOW_DATABASE="$pgdb" \
  OBENHUB_PG_SSLMODE=verify-full OBENHUB_PG_TLS_INSECURE=false OBENHUB_PG_CA_FILE=/etc/otelcol-contrib/tls/pg-ca.crt \
  OBENHUB_PG_LOG_GLOB='/nonexistent/postgresql-*.json'
export OBENHUB_PG_PASSWORD="$monpw"
envs=()
for v in OBENHUB_GATEWAY_ENDPOINT OBENHUB_STORAGE_DIR OBENHUB_TLS_DIR OBENHUB_SERVICE_NAMESPACE OBENHUB_COLLECTOR_INSTANCE_ID \
  OBENHUB_CLUSTER_NAME OBENHUB_PG_HOST OBENHUB_PG_PORT OBENHUB_PG_INSTANCE_ID OBENHUB_PG_USER OBENHUB_PG_PASSWORD \
  OBENHUB_PG_DATABASES OBENHUB_PG_SLOW_DATABASE OBENHUB_PG_SSLMODE OBENHUB_PG_TLS_INSECURE OBENHUB_PG_CA_FILE OBENHUB_PG_LOG_GLOB; do
  envs+=(-e "$v")
done
log "Collector: start $OTELCOL_IMAGE against $pghost:$pgport"
docker run -d --name "$colc" --network "$mon" --user "$(id -u):$(id -g)" "${envs[@]}" \
  --tmpfs /var/lib/otelcol-contrib:mode=1777 -v "$oc:/etc/otelcol-contrib:ro" "$OTELCOL_IMAGE" \
  --config=/etc/otelcol-contrib/packs/otelcol-base.yaml \
  --config=/etc/otelcol-contrib/packs/collector/otelcol.yaml \
  --config=/etc/otelcol-contrib/packs/postgresql/otelcol.yaml \
  --config=/etc/otelcol-contrib/otelcol-tls.yaml "${overlay[@]}" >/dev/null
unset OBENHUB_PG_PASSWORD
tcol=$(date +%s)

# What cannot have data on this provider, accepted empty with the measured
# cause (each was a FAIL of check-panels.sh in a debug run of this test, and the
# cause was read from the Collector's log or the server; see managed.md).
slots=$(admin_psql -Atc 'SELECT count(*) FROM pg_replication_slots')
EVIDENCE_EXTRA=$(jq -c --argjson n "$slots" '.target.replication_slots = $n' <<<"$EVIDENCE_EXTRA")
if [ "$provider" = aiven ]; then
  panel_legit["WAL archiving: files waiting, failing, failures"]="the archiver query calls pg_ls_archive_statusdir(), which only pg_monitor may run; avnadmin cannot grant pg_monitor"
fi

# d. settle, the Collector's errors, then the assertions
settle_wait collector_alive collector_diag
docker logs "$colc" >"$tmp/collector.log" 2>&1 || true
sed -i "s/$monpw/<redacted>/g" "$tmp/collector.log"
nerr=$(grep -ci 'error' "$tmp/collector.log" || true)
echo "Collector log lines with \"error\": ${nerr:-0}; distinct messages:"
errs=$(grep -oE '"error": "([^"\\]|\\.)*"' "$tmp/collector.log" | cut -c1-240 | sort | uniq -c | sort -rn | head -10 || true)
echo "${errs:-  none}"
EVIDENCE_EXTRA=$(jq -c --argjson n "${nerr:-0}" --arg e "$errs" '.target.collector_log_error_lines = $n | .target.collector_errors = ($e | split("\n") | map(sub("^ +"; "")) | map(select(. != "")))' <<<"$EVIDENCE_EXTRA")

assert_backend

# which metrics of the pack's query lists arrived (the guide's table is built from this)
want=$(grep -ho 'metric_name: [a-z0-9_.]*' "$repo/packs/postgresql/queries.yaml" "$repo/packs/postgresql/queries-slow.yaml" | sed 's/metric_name: //' | sort -u)
got=$(curl -fsS --max-time 30 "$vm/api/v1/label/__name__/values" --data-urlencode 'match[]={"service.instance.id"="pg-1"}' --data-urlencode "start=$tcol" | jq -r '.data[]' | sort -u)
missing=$(comm -23 <(echo "$want") <(echo "$got") | tr '\n' ' ')
nrecv=$(grep -c '^postgresql\.' <<<"$got" || true)
log "metric names of pg-1 received: $nrecv; of the query lists not received: [${missing% }]"
EVIDENCE_EXTRA=$(jq -c --argjson n "$nrecv" --arg m "${missing% }" '.target.metric_names_received = $n | .target.query_metrics_not_received = ($m | split(" ") | map(select(. != "")))' <<<"$EVIDENCE_EXTRA")

assert_panels

completed=true
exit 0
