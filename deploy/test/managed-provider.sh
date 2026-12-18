# shellcheck shell=bash
# shellcheck disable=SC2154,SC2034  # variables are shared with the sourcing script on purpose
# SPDX-License-Identifier: Apache-2.0
# What deploy/test/managed-test.sh (the install test of the managed guide, G1d)
# and lab/managed/run.sh (the managed scenario run, roadmap Stage 5) share about
# a free managed PostgreSQL: the provider's API, the target and its CA, the
# admin connection, the role otel_monitor, the Collector container on this
# machine and their teardown. Sourced after deploy/test/lib.sh, not run.
#
# The sourcing script defines
#   refuse MESSAGE        prints and exits 2 (a refusal changes nothing the script could not undo)
#   provider              supabase or aiven
#   mp_cadir              a directory the CA file pg-ca.crt is written to
#   project mon colc      compose project, its network (<project>_mon), the Collector container
#   OTELCOL_IMAGE         the gateway image of deploy/compose
# and, from lib.sh, repo tmp cdir fail log. Credentials are op:// references
# read once with `op read` into shell variables (header of managed-test.sh:
# nothing secret in argv, files or logs).
#
# Provider calls, read 2026-11-30:
#   Aiven    PUT /v1/project/{project}/service/{service_name} with {"powered": true|false}
#            powers a service on or off; the service state is one of POWEROFF,
#            REBALANCING, REBUILDING, RUNNING (https://api.aiven.io/doc/openapi.json,
#            ServiceUpdateRequestBody.powered and the state enum). The CLI doc
#            (https://aiven.io/docs/platform/concepts/service-power-cycle) says a
#            powered-off service keeps its configuration and is deleted after 180 days.
#   Supabase POST /v1/projects/{ref}/restore restores a paused project, no request
#            body in the reference (https://supabase.com/docs/reference/api/v1-restore-a-project);
#            the project status enum of the Management API (https://api.supabase.com/api/v1-json)
#            has INACTIVE (paused), RESTORING, COMING_UP and ACTIVE_HEALTHY. ASSUMPTION: a
#            paused free project shows INACTIVE and reaches ACTIVE_HEALTHY after the
#            restore; the restore call was not run (the project was active when this was written).

SUPABASE_CA_URL=https://supabase-downloads.s3-ap-southeast-1.amazonaws.com/prod/ssl/prod-ca-2021.crt
# Supabase's root CA, the file the dashboard offers as prod-ca-2021.crt; its
# SHA-256 fingerprint as read on 2026-11-28 from the download and from the
# chain the pooler serves (both the same). A different file is refused.
SUPABASE_CA_SHA256=80:70:25:AD:50:D4:ED:21:9D:2C:9C:7D:29:9C:00:4F:82:4E:B0:0C:F7:F6:5A:FE:F6:07:D0:7B:72:E6:CA:FA

a_role=false a_ext=false
mp_login_tries=6

# mp_api_get <url>: GET with the provider's token; the header travels on a file descriptor
mp_api_get() {
  case "$provider" in
    supabase) curl -fsS --max-time 30 -H @<(printf 'Authorization: Bearer %s\n' "$api_token") "$1" ;;
    aiven) curl -fsS --max-time 30 -H @<(printf 'Authorization: aivenv1 %s\n' "$api_token") "$1" ;;
  esac
}
# mp_api_send <method> <url> <json body>: PUT or POST a body, quietly
mp_api_send() {
  case "$provider" in
    supabase) printf '%s' "$3" | curl -fsS --max-time 60 -X "$1" -H @<(printf 'Authorization: Bearer %s\n' "$api_token") -H 'Content-Type: application/json' --data @- "$2" >/dev/null ;;
    aiven) printf '%s' "$3" | curl -fsS --max-time 60 -X "$1" -H @<(printf 'Authorization: aivenv1 %s\n' "$api_token") -H 'Content-Type: application/json' --data @- "$2" >/dev/null ;;
  esac
}

# mp_find: reads the token and finds the one target; read-only. Sets api_token
# and, for supabase name ref region mp_status, for aiven aproj svc sj mp_status
# (the provider's own state word). Call again to refresh the state.
mp_find() {
  local projects services
  if [ "$provider" = supabase ]; then
    [ -n "${api_token:-}" ] || api_token="$(op read "${MANAGED_TEST_SUPABASE_TOKEN_REF:-op://dotfiles/supabase-token-obenhub/token}")" || refuse "op read of the Supabase token failed"
    name="${MANAGED_TEST_SUPABASE_PROJECT:-proj-obenhub}"
    projects=$(mp_api_get https://api.supabase.com/v1/projects) || refuse "GET /v1/projects failed"
    [ "$(jq --arg n "$name" '[.[] | select(.name == $n)] | length' <<<"$projects")" = 1 ] || refuse "not exactly one Supabase project named $name"
    ref=$(jq -r --arg n "$name" '.[] | select(.name == $n) | .ref' <<<"$projects")
    mp_status=$(jq -r --arg n "$name" '.[] | select(.name == $n) | .status' <<<"$projects")
    region=$(jq -r --arg n "$name" '.[] | select(.name == $n) | .region' <<<"$projects")
  else
    [ -n "${api_token:-}" ] || api_token="$(op read "${MANAGED_TEST_AIVEN_TOKEN_REF:-op://dotfiles/aiven-token-obenhub/token}")" || refuse "op read of the Aiven token failed"
    aproj="${MANAGED_TEST_AIVEN_PROJECT:-obenhub}"
    services=$(mp_api_get "https://api.aiven.io/v1/project/$aproj/service") || refuse "GET services of project $aproj failed"
    [ "$(jq '[.services[] | select(.service_type == "pg" and (.plan | startswith("free-")))] | length' <<<"$services")" = 1 ] \
      || refuse "project $aproj has not exactly one PostgreSQL service on a free plan"
    svc=$(jq -r '.services[] | select(.service_type == "pg" and (.plan | startswith("free-"))) | .service_name' <<<"$services")
    sj=$(mp_api_get "https://api.aiven.io/v1/project/$aproj/service/$svc") || refuse "GET service $svc failed"
    mp_status=$(jq -r .service.state <<<"$sj")
  fi
}
# mp_running: the target is in the running state (supabase ACTIVE_HEALTHY, aiven RUNNING)
mp_running() { { [ "$provider" = supabase ] && [ "$mp_status" = ACTIVE_HEALTHY ]; } || { [ "$provider" = aiven ] && [ "$mp_status" = RUNNING ]; }; }
# mp_startable: the state a start call applies to (supabase INACTIVE, aiven POWEROFF)
mp_startable() { { [ "$provider" = supabase ] && [ "$mp_status" = INACTIVE ]; } || { [ "$provider" = aiven ] && [ "$mp_status" = POWEROFF ]; }; }

# mp_state: non-fatal refresh of mp_status (and of sj for Aiven); returns 1 on any API error and never
# exits, so the wait loops and the teardown survive a transient failure (mp_find refuses instead)
mp_state() {
  local out st
  if [ "$provider" = supabase ]; then
    out=$(mp_api_get https://api.supabase.com/v1/projects 2>/dev/null) || return 1
    st=$(jq -r --arg n "$name" '[.[] | select(.name == $n)] | if length == 1 then .[0].status else empty end' <<<"$out" 2>/dev/null) || return 1
  else
    out=$(mp_api_get "https://api.aiven.io/v1/project/$aproj/service/$svc" 2>/dev/null) || return 1
    st=$(jq -r '.service.state // empty' <<<"$out" 2>/dev/null) || return 1
    [ -z "$st" ] || sj=$out
  fi
  [ -n "$st" ] || return 1
  mp_status=$st
}

# mp_start <seconds>: starts the target and waits, bounded, until it runs; a failed state read is retried
mp_start() {
  local end=$(( $(date +%s) + $1 ))
  if [ "$provider" = supabase ]; then
    mp_api_send POST "https://api.supabase.com/v1/projects/$ref/restore" '{}' || return 1
  else
    mp_api_send PUT "https://api.aiven.io/v1/project/$aproj/service/$svc" '{"powered":true}' || return 1
  fi
  until mp_state && mp_running; do
    [ "$(date +%s)" -lt "$end" ] || { echo "target still ${mp_status:-unknown} after $1 s" >&2; return 1; }
    sleep 15
  done
}
# mp_stop <seconds>: Aiven only. Until POWEROFF is read: read the state and, when it is not POWEROFF, send the
# power-off again (the API refuses it while the service is REBUILDING after a power-on); a refused PUT or a failed
# GET is not fatal before the deadline. The first power-off is sent before any read: straight after an interrupted
# power-on the API can still report POWEROFF. Never exits (called from teardown).
mp_stop() {
  local end=$(( $(date +%s) + $1 ))
  mp_api_send PUT "https://api.aiven.io/v1/project/$aproj/service/$svc" '{"powered":false}' 2>/dev/null || true
  sleep 5
  while :; do
    if mp_state && [ "$mp_status" = POWEROFF ]; then return 0; fi
    mp_api_send PUT "https://api.aiven.io/v1/project/$aproj/service/$svc" '{"powered":false}' 2>/dev/null || true
    [ "$(date +%s)" -lt "$end" ] || { echo "service still ${mp_status:-unknown} after $1 s" >&2; return 1; }
    sleep 15
  done
}

# mp_bans: the project's banned addresses as a JSON array (Supabase: POST
# /v1/projects/{ref}/network-bans/retrieve, body {}; aiven: []). Measured
# 2026-11-30: failed logins through the pooler (a dropped role's pooled
# connections, "invalid role OID") got the pooler's address banned by the
# project, after which the database refused the pooler ({:error, :econnrefused})
# while the API still said ACTIVE_HEALTHY. The IPv6 address came back inside banned_ipv4_addresses
# (measured 2026-11-30); a response without that array is an error here, not an empty list. ASSUMPTION: the banned address
# (us-east-2 IPv6, not this machine's) was the Supavisor pooler towards the database.
mp_bans() {
  if [ "$provider" = supabase ]; then
    printf '{}' | curl -fsS --max-time 30 -X POST -H @<(printf 'Authorization: Bearer %s\n' "$api_token") -H 'Content-Type: application/json' \
      --data @- "https://api.supabase.com/v1/projects/$ref/network-bans/retrieve" | jq -ce 'if (.banned_ipv4_addresses | type) == "array" then .banned_ipv4_addresses else error("no banned_ipv4_addresses array") end'
  else
    echo '[]'
  fi
}
mp_bans_hint() {
  echo "banned addresses: $1; remove them yourself: DELETE https://api.supabase.com/v1/projects/$ref/network-bans with body {\"ipv4_addresses\":[...]} (never removed automatically)"
}
# mp_bans_refuse: preflight, refuses (exit 2) while the list is not empty
mp_bans_refuse() {
  local b
  b=$(mp_bans) || refuse "cannot read the network ban list of the project"
  [ "$b" = '[]' ] || refuse "the project has banned addresses, the pooler may be refused: $(mp_bans_hint "$b")"
}

# mp_target: needs a running target. Sets pghost pgport pgdb admin_user mon_user
# cafile fp admin_pw role_sql target_desc. The one change: Aiven's avnadmin
# password is reset (the API does not return the real one, see managed-test.sh).
mp_target() {
  local pooler
  if [ "$provider" = supabase ]; then
    pooler=$(mp_api_get "https://api.supabase.com/v1/projects/$ref/config/database/pooler") || refuse "GET pooler config failed"
    pghost=$(jq -r '[.[] | select(.database_type == "PRIMARY")][0].db_host' <<<"$pooler")
    [[ "$pghost" == *.pooler.supabase.com ]] || refuse "pooler host '$pghost' is not *.pooler.supabase.com"
    # session mode is port 5432 of the pooler host; the API reports the transaction port (6543)
    pgport=5432 pgdb=postgres admin_user="postgres.$ref" mon_user="otel_monitor.$ref"
    curl -fsS --max-time 30 -o "$mp_cadir/pg-ca.crt" "$SUPABASE_CA_URL" || refuse "download of $SUPABASE_CA_URL failed"
    fp=$(openssl x509 -in "$mp_cadir/pg-ca.crt" -noout -fingerprint -sha256 | sed 's/^.*=//')
    [ "$fp" = "$SUPABASE_CA_SHA256" ] || refuse "Supabase CA fingerprint $fp is not the pinned $SUPABASE_CA_SHA256"
    admin_pw="$(op read "${MANAGED_TEST_SUPABASE_DBPW_REF:-op://dotfiles/supabase-token-obenhub/db-password}")" || refuse "op read of the Supabase database password failed"
    role_sql="$repo/packs/postgresql/monitoring-role.sql"
    target_desc=$(jq -nc --arg r "$region" --arg h "$pghost" '{plan: "free", region: $r, connection: "Supavisor session pooler", host: $h, port: 5432}')
  else
    jq -e '.service.user_config.ip_filter | length > 0 and all(.[]; . != "0.0.0.0/0" and . != "::/0")' <<<"$sj" >/dev/null \
      || refuse "ip_filter of $svc admits the whole internet; the test would create a login role there"
    pghost=$(jq -r '.service.service_uri_params.host' <<<"$sj")
    pgport=$(jq -r '.service.service_uri_params.port' <<<"$sj")
    pgdb=$(jq -r '.service.service_uri_params.dbname' <<<"$sj")
    admin_user=$(jq -r '.service.service_uri_params.user' <<<"$sj")
    [ "$admin_user" = avnadmin ] || refuse "service admin is '$admin_user', not avnadmin"
    mon_user=otel_monitor
    mp_api_get "https://api.aiven.io/v1/project/$aproj/kms/ca" | jq -r .certificate >"$mp_cadir/pg-ca.crt" || refuse "GET project CA failed"
    fp=$(openssl x509 -in "$mp_cadir/pg-ca.crt" -noout -fingerprint -sha256 | sed 's/^.*=//') || refuse "the project CA is not a certificate"
    role_sql="$repo/packs/postgresql/monitoring-role-limited.sql"
    target_desc=$(jq -c '{plan: .service.plan, region: .service.cloud_name, connection: "direct, the service URI", host: .service.service_uri_params.host, port: (.service.service_uri_params.port | tonumber), ip_filter_entries: (.service.user_config.ip_filter | length)}' <<<"$sj")
    # the only change before the database checks: a fresh avnadmin password (see managed-test.sh)
    admin_pw="$(openssl rand -hex 16)"
    printf '{"operation":"reset-credentials","new_password":"%s"}' "$admin_pw" |
      curl -fsS --max-time 60 -X PUT -H @<(printf 'Authorization: aivenv1 %s\n' "$api_token") -H 'Content-Type: application/json' \
        --data @- "https://api.aiven.io/v1/project/$aproj/service/$svc/user/avnadmin" >/dev/null || refuse "avnadmin password reset failed"
  fi
  cafile="$mp_cadir/pg-ca.crt"
}

conn() { echo "host=$pghost port=$pgport dbname=${3:-$pgdb} user=$1 sslmode=verify-full sslrootcert=$2 connect_timeout=20"; }
# admin_psql / mon_psql: the password in the environment of psql only
admin_psql() { PGPASSWORD="$admin_pw" psql "$(conn "$admin_user" "$cafile")" -X -v ON_ERROR_STOP=1 -q "$@"; }
mon_psql() { PGPASSWORD="$monpw" psql "$(conn "$mon_user" "$cafile")" -X -v ON_ERROR_STOP=1 -q "$@"; }

# mp_admin_check: admin login with verify-full (Aiven applies a reset password
# within seconds, a fresh service needs longer: mp_login_tries), server version,
# no leftover role otel_monitor, Supabase's pg_monitor grant option. Sets pgv pgnum.
mp_admin_check() {
  local ok=false _
  for _ in $(seq 1 "$mp_login_tries"); do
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
}

# mp_role_create: the monitoring role; the password goes to the server as a
# SCRAM verifier. Sets monpw and adds to EVIDENCE_EXTRA what the role holds.
mp_role_create() {
  local ok=false _ usage_before dbwide held pss pssr maxc scram_py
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
}

# mp_collector_start: the Collector on this machine, a container on the
# backend's network; sets tcol (its start, epoch seconds)
mp_collector_start() {
  local oc="$tmp/otelcol" overlay=() envs=() v
  install -d "$oc/packs" "$oc/tls"
  cp "$repo/packs/otelcol-base.yaml" "$oc/packs/"
  for v in collector postgresql; do cp -R "$repo/packs/$v" "$oc/packs/"; done
  cp "$repo/deploy/collector/otelcol-tls.yaml" "$oc/"
  cp "$cdir/tls/ca.crt" "$cdir/tls/client.crt" "$cdir/tls/client.key" "$tmp/pg-ca.crt" "$oc/tls/"
  if [ "$pgdb" != postgres ]; then
    # The pack's query list and the receiver's cluster-wide queries connect to
    # database postgres; Aiven has none (measured: 3D000 from both). The receiver
    # takes another database as connect_database (contrib v0.165.0,
    # receiver/postgresqlreceiver/config.go line 66).
    printf 'receivers:\n  postgresql/obenhub-postgresql:\n    connect_database: %s\n  sql_query/obenhub-postgresql:\n    database: %s\n' "$pgdb" "$pgdb" >"$oc/managed-overlay.yaml"
    overlay=(--config=/etc/otelcol-contrib/managed-overlay.yaml)
  fi
  # PG_QUERY_FILE: queries-pg15.yaml or queries-pg16.yaml when the provider runs that major (packs/postgresql/README.md)
  export OBENHUB_GATEWAY_ENDPOINT=https://gateway:4318 OBENHUB_STORAGE_DIR=/var/lib/otelcol-contrib/obenhub \
    OBENHUB_TLS_DIR=/etc/otelcol-contrib/tls OBENHUB_SERVICE_NAMESPACE=obenhub OBENHUB_COLLECTOR_INSTANCE_ID=otelcol-host-1 \
    OBENHUB_CLUSTER_NAME=main OBENHUB_PG_HOST="$pghost" OBENHUB_PG_PORT="$pgport" OBENHUB_PG_INSTANCE_ID=pg-1 \
    OBENHUB_PG_USER="$mon_user" OBENHUB_PG_DATABASES="[$pgdb]" OBENHUB_PG_SLOW_DATABASE="$pgdb" OBENHUB_PG_QUERY_FILE="${PG_QUERY_FILE:-queries.yaml}" \
    OBENHUB_PG_SSLMODE=verify-full OBENHUB_PG_TLS_INSECURE=false OBENHUB_PG_CA_FILE=/etc/otelcol-contrib/tls/pg-ca.crt \
    OBENHUB_PG_LOG_GLOB='/nonexistent/postgresql-*.json'
  export OBENHUB_PG_PASSWORD="$monpw"
  for v in OBENHUB_GATEWAY_ENDPOINT OBENHUB_STORAGE_DIR OBENHUB_TLS_DIR OBENHUB_SERVICE_NAMESPACE OBENHUB_COLLECTOR_INSTANCE_ID \
    OBENHUB_CLUSTER_NAME OBENHUB_PG_HOST OBENHUB_PG_PORT OBENHUB_PG_INSTANCE_ID OBENHUB_PG_USER OBENHUB_PG_PASSWORD \
    OBENHUB_PG_DATABASES OBENHUB_PG_SLOW_DATABASE OBENHUB_PG_QUERY_FILE OBENHUB_PG_SSLMODE OBENHUB_PG_TLS_INSECURE OBENHUB_PG_CA_FILE OBENHUB_PG_LOG_GLOB; do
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
}
collector_alive() { grep -q . < <(docker ps -q -f name="^$colc\$"); }
collector_diag() { docker logs --tail 30 "$colc" 2>&1 | sed "s/$monpw/<redacted>/g"; }

# mp_teardown_provider: the Collector, the extension and the role (each failure
# calls fail), then the secrets leave the process. The caller takes the backend
# down and removes $tmp afterwards.
mp_teardown_provider() {
  local _ b
  set +e
  # The Collector goes FIRST in every teardown path: its logins as a role that is about to be dropped
  # fail, and failed logins are what got the Supabase pooler banned (measured 2026-11-30, mp_bans).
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
    # Supavisor keeps pooled backend connections of the role; one that outlives the role makes a role
    # created again under the same name fail to log in for minutes with "invalid role OID" (measured
    # 2026-11-30: two runs in a row, the second one's login failed for the whole 30 s wait and longer).
    # So end the role's sessions, drop it, then end any session whose role no longer exists. Not fatal.
    admin_psql -c "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE usename = 'otel_monitor'" >/dev/null || log "teardown: could not end the sessions of otel_monitor"
    admin_psql -c 'DROP ROLE IF EXISTS otel_monitor' || fail "teardown: DROP ROLE otel_monitor"
    for _ in 1 2 3; do
      sleep 2
      admin_psql -c "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE backend_type = 'client backend' AND usesysid NOT IN (SELECT oid FROM pg_roles)" >/dev/null || break
    done
    [ "$(admin_psql -Atc "SELECT count(*) FROM pg_roles WHERE rolname = 'otel_monitor'")" = 0 ] || fail "teardown: otel_monitor still exists"
  fi
  if [ -n "${api_token:-}" ]; then
    b=$(mp_bans) || b='unreadable'
    [ "$b" = '[]' ] || fail "teardown: $(mp_bans_hint "$b")"
  fi
  unset admin_pw monpw OBENHUB_PG_PASSWORD
}
