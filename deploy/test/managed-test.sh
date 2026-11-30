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
# `mise run check`. The provider code (API, CA, admin login, role, Collector
# container, their teardown) is in managed-provider.sh, which lab/managed/run.sh
# uses too.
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
# shellcheck source=deploy/test/managed-provider.sh
. "$(dirname "${BASH_SOURCE[0]}")/managed-provider.sh"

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

mp_cadir="$pre"
mp_find
mp_bans_refuse
if [ "$provider" = supabase ]; then
  # a paused free project is refused, never restored by the test
  mp_running || refuse "project $name is $mp_status, not ACTIVE_HEALTHY (a paused project is restored by you, not by the test)"
else
  mp_running || refuse "service $svc is $mp_status, not RUNNING"
fi
mp_target
mp_admin_check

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

teardown() {
  mp_teardown_provider
  unset api_token
  backend_down
  tmp_remove
}

# a. backend, the Collector reaches the gateway by its network alias
backend_up gateway
# backend_up records its failure and returns; stop before anything is created at the provider
# (the EXIT trap tears down and writes the failed evidence line)
[ ${#failures[@]} -eq 0 ] || exit 1

# b. the monitoring role; the password goes to the server as a SCRAM verifier
mp_role_create

# c. the Collector on this machine: a container on the backend's network
mp_collector_start

# What cannot have data on this provider, accepted empty with the measured
# cause (each was a FAIL of check-panels.sh in a debug run of this test, and the
# cause was read from the Collector's log or the server; see managed.md).
slots=$(admin_psql -Atc 'SELECT count(*) FROM pg_replication_slots')
EVIDENCE_EXTRA=$(jq -c --argjson n "$slots" '.target.replication_slots = $n' <<<"$EVIDENCE_EXTRA")
# The sequence query returns no row when the database has sequences and the monitoring role can read none of them
# (packs/postgresql/queries-slow.yaml: HAVING count(*) = 0 OR bool_or(readable)); the guide's sequence step, which
# this test does not apply, is what makes them readable. Measured on Supabase 2026-11-30: 2 sequences, 0 readable.
seq_total=$(admin_psql -Atc "SELECT count(*) FROM pg_class WHERE relkind = 'S'")
seq_readable=$(admin_psql -Atc "SELECT count(*) FILTER (WHERE has_sequence_privilege('otel_monitor', c.oid, 'SELECT,USAGE')) FROM pg_class c WHERE c.relkind = 'S'")
EVIDENCE_EXTRA=$(jq -c --argjson t "$seq_total" --argjson r "$seq_readable" '.target.sequences = {total: $t, readable_by_monitoring_role: $r}' <<<"$EVIDENCE_EXTRA")
if [ "$seq_total" -gt 0 ] && [ "$seq_readable" -eq 0 ]; then
  panel_legit["Sequences: highest share of the range used"]="the database has $seq_total sequences and otel_monitor can read none of them (the guide's sequence step is not applied by this test)"
fi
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
