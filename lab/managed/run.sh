#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Stage 5 (free part) of docs/roadmap.md: one script that runs the scenarios
# that apply to a managed PostgreSQL service, plus the control run, against the
# provider's free plan, keeps the evidence and cleans up.
#   lab/managed/run.sh <supabase|aiven> [scenario...]
#   mise run lab:managed:run -- <supabase|aiven> [scenario...]
# Without scenario names it runs lab/managed/scenarios/suite.txt minus
# scenarios/not-applicable.<provider>.txt, `control` last, as one suite
# (lab/scenarios/run-suite.sh managed ...); with names it runs exactly those
# (a targeted run). Read lab/managed/README.md first: prerequisites, what the
# script changes at the provider, the evidence file.
#
# Steps: (a) read-only preflight, fail closed (exit 2, nothing changed): tools,
# clean git tree outside lab/*/results/, the host-wide suite lock free, ports and
# names free, the provider's API shows exactly the expected target; (b) start the
# service when it is stopped (Aiven POWEROFF: power on; Supabase INACTIVE:
# restore), remembering that this run did it; (c) the backend of deploy/compose
# as compose project obenhub-managed-lab on its own ports; (d) the role
# otel_monitor and the Collector container (deploy/test/managed-provider.sh,
# the code deploy/test/managed-test.sh uses too); the settle wait; (e) the
# scenario suite; (f) teardown on every exit path: Collector, role (and the
# extension when created), backend, and Aiven powered off again when this run
# powered it on (Supabase stays active: a free project can only be paused by
# its owner, see the README). A teardown failure fails the run.
#
# Secrets: exactly the rules of deploy/test/managed-test.sh (op:// references
# read once into shell variables, nothing in argv, files, logs or evidence).
# The scenario processes get the admin password as PGPASSWORD and the
# monitoring password as MANAGED_LAB_MON_PASSWORD in their environment only.
# The pgbench container of `control` gets the admin password as `docker run -e PGPASSWORD`, so `docker inspect`
# shows it to whoever can use docker on this machine for the length of the load (the same exposure class as the
# Collector's password, a different secret: for Supabase the long-lived database password).
#
# Environment: MANAGED_LAB_PORT_BASE (default 61420; six ports on 127.0.0.1),
# the MANAGED_TEST_* references and project names of managed-test.sh,
# MANAGED_LAB_STOP_BEFORE_SCENARIOS=1: do (a) to (d), print the scenario list
# and the not-applicable list, then tear down (a dry path to test the setup;
# it skips the clean-tree and suite-lock checks because it runs no scenario).
# shellcheck disable=SC2329  # functions are called from the EXIT trap and settle_wait
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=deploy/test/lib.sh
. "$here/../../deploy/test/lib.sh"
# shellcheck source=deploy/test/managed-provider.sh
. "$here/../../deploy/test/managed-provider.sh"
# shellcheck source=lab/scenarios/guard.sh
. "$here/../scenarios/guard.sh"

TEST_NAME=managed-lab
provider="${1:-}"
case "$provider" in
  supabase | aiven) ;;
  *) echo "usage: run.sh <supabase|aiven> [scenario...]   (see the header for the environment)" >&2; exit 2 ;;
esac
shift
refuse() { echo "managed-lab: $*" >&2; exit 2; }

project="obenhub-managed-lab"
mon="${project}_mon"
colc="$project-otelcol"
OTELCOL_IMAGE="$(sed -n '/^  gateway:/,/^  victoriametrics:/s/^    image: *\(\S*\).*/\1/p' "$repo/deploy/compose/compose.yaml")"
[ -n "$OTELCOL_IMAGE" ] || refuse "gateway image not found in compose.yaml"
# pgbench for control comes from the PostgreSQL image stage3 pins (a digest-pinned reference of this repository)
PGBENCH_IMAGE="$(sed -n 's/^ *image: *\(postgres:[^ ]*@sha256:[0-9a-f]*\).*/\1/p' "$repo/lab/stage3/compose.yaml" | head -n1)"
[ -n "$PGBENCH_IMAGE" ] || refuse "no digest-pinned postgres image in lab/stage3/compose.yaml"
base="${MANAGED_LAB_PORT_BASE:-61420}"
p_grafana=$base p_vm=$((base + 1)) p_vl=$((base + 2)) p_vmalert=$((base + 3)) p_am=$((base + 4)) p_gw=$((base + 5))
dry=false
[ "${MANAGED_LAB_STOP_BEFORE_SCENARIOS:-0}" != 1 ] || dry=true
sdir="$here/scenarios"

# ---- a. preflight, read-only
for c in docker jq curl openssl psql python3 op ss git flock setsid; do command -v "$c" >/dev/null || refuse "$c is not installed"; done
# settle_wait of deploy/test/lib.sh would honour it, and the suite's rows would be written as normal evidence after
# a shortened settle (the dry path ends before the settle)
[ -z "${MANAGED_LAB_SETTLE:-}" ] || refuse "MANAGED_LAB_SETTLE is not supported here: a run with a shortened settle would be recorded as evidence"
if $dry; then
  echo "managed-lab: dry path, the clean-tree and suite-lock checks are skipped (no scenario runs)"
else
  # the lock first: while another suite holds it nothing here may start anything
  if lock_taken; then refuse "another lab run holds $SUITE_LOCK_FILE; nothing was changed"; fi
  d=$(dirty_paths) || refuse "cannot tell whether the git tree is clean"
  [ -z "$d" ] || { printf '%s\n' "$d" >&2; refuse "the tree has changes outside lab/*/results/ (the records carry git_sha); commit or stash them"; }
fi
# the scenarios: the suite minus the provider's not-applicable list, or the names given
na_file="$sdir/not-applicable.$provider.txt"
[ -f "$na_file" ] || refuse "$na_file is missing"
names=()
if [ $# -gt 0 ]; then
  for s in "$@"; do
    case "$s" in *[!a-z-]*|lib|"") refuse "bad scenario name: $s" ;; esac
    [ "$(printf '%s\n' "$@" | grep -cx -- "$s")" = 1 ] || refuse "scenario $s is given more than once"
    [ -x "$sdir/$s.sh" ] || refuse "no such scenario: $s"
    ! grep -q "^$s	" "$na_file" || refuse "scenario $s does not apply to $provider: $(grep "^$s	" "$na_file" | cut -f2)"
    names+=("$s")
  done
else
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    grep -q "^$s	" "$na_file" || names+=("$s")
  done <"$sdir/suite.txt"
  last="${names[*]}"
  [ "${last##* }" = control ] || refuse "control is not the last scenario of the run"
fi
lib_check_ports "set MANAGED_LAB_PORT_BASE"
[ -z "$(docker ps -aq -f name="^$colc\$")" ] || refuse "a container $colc exists; remove it yourself first"
[ -z "$(docker ps -aq --filter "label=com.docker.compose.project=$project")" ] || refuse "the compose project $project has containers; take it down yourself first"
[ -z "$(docker network ls -q --filter "name=^$mon\$")" ] || refuse "the network $mon exists; remove it yourself first"
tmp="$(mktemp -d)"
# until the run's own trap is set a refusal removes the directory
trap 'rm -rf "${tmp:?}"' EXIT
cdir="$tmp/deploy/compose"
failures=()
t0=$(date +%s)
mp_cadir="$tmp"
EVIDENCE_EXTRA='{}'
started=false
completed=false
suite_rc=0
mp_find
mp_bans_refuse
mp_running || mp_startable || refuse "target is $mp_status: neither running nor stopped; wait for it or fix it yourself"

# ---- from here on the run changes things; the EXIT trap undoes them
teardown() {
  set +e
  mp_teardown_provider
  backend_down
  if $started && [ "$provider" = aiven ]; then
    log "Aiven: power off again (this run powered it on)"
    mp_stop 900 || fail "teardown: Aiven service $svc is not POWEROFF again"
  fi
  unset api_token PGPASSWORD MANAGED_LAB_MON_PASSWORD
  tmp_remove
}
on_exit() {
  local rc=$?
  trap - EXIT
  # INT, TERM and HUP are ignored from here on: a second signal must not cut the teardown short (as lib-core.sh does for revert)
  trap '' INT TERM HUP
  set +e
  teardown
  if [ ${#failures[@]} -gt 0 ] || [ "$rc" -ne 0 ] || ! $completed; then
    echo "managed-lab: FAIL (exit $rc) in $(( $(date +%s) - t0 )) s: $(IFS=';'; echo "${failures[*]:-}")" >&2
    [ "$rc" -ne 0 ] || rc=1
    exit "$rc"
  fi
  echo "managed-lab: done in $(( $(date +%s) - t0 )) s, suite exit status $suite_rc"
  exit "$suite_rc"
}
trap on_exit EXIT
# The suite runs in its own session (setsid) in the background, so a signal to this script is handled at once: it
# is forwarded as TERM to the suite's process group. run-suite.sh has no TERM trap and ends at once, while the
# scenario's lib-core.sh reverts the fault on TERM; the teardown must not start before that revert is over (it
# drops the role and removes the CA the revert connects with), so this waits until the group is empty, at most
# SIG_WAIT seconds. INT is forwarded as TERM too: a background job ignores INT.
child=""
SIG_WAIT=900
on_sig() {
  local end
  trap '' INT TERM HUP
  if [ -n "$child" ]; then
    kill -TERM -- "-$child" 2>/dev/null || true
    end=$(( $(date +%s) + SIG_WAIT ))
    while kill -0 -- "-$child" 2>/dev/null; do
      [ "$(date +%s)" -lt "$end" ] || { fail "the suite's processes were still running $SIG_WAIT s after the signal; teardown starts anyway"; break; }
      sleep 1
    done
  fi
  exit "$1"
}
trap 'on_sig 130' INT
trap 'on_sig 143' TERM
trap 'on_sig 129' HUP

# b. start the service when it is stopped
if mp_startable; then
  started=true
  mp_login_tries=36   # a fresh service takes a while to accept logins (assumption)
  log "$provider: $mp_status, starting it"
  mp_start 1200 || { fail "start of the $provider service"; exit 1; }
  log "$provider: running"
fi
mp_target
mp_admin_check
export PGPASSWORD="$admin_pw"
[ ${#failures[@]} -eq 0 ] || exit 1

# c. backend of deploy/compose; ports and names were checked above
backend_up gateway
[ ${#failures[@]} -eq 0 ] || exit 1

# d. the role and the Collector
mp_role_create
[ ${#failures[@]} -eq 0 ] || exit 1
mp_collector_start

endpoint=direct
if [ "$provider" = supabase ]; then endpoint="pooler-session"; fi
cname() { docker inspect -f '{{.Name}}' "$(docker ps -q --filter "label=com.docker.compose.project=$project" --filter "label=com.docker.compose.service=$1")" | sed 's#^/##'; }
VMALERT_C="$(cname vmalert)"
AM_C="$(cname alertmanager)"
export MANAGED_LAB_PROVIDER="$provider" MANAGED_LAB_HOST="$pghost" MANAGED_LAB_PORT="$pgport" MANAGED_LAB_DB="$pgdb" \
  MANAGED_LAB_ADMIN_USER="$admin_user" MANAGED_LAB_MON_USER="$mon_user" MANAGED_LAB_CA="$tmp/pg-ca.crt" \
  MANAGED_LAB_PG_VERSION="$pgnum" MANAGED_LAB_ENDPOINT_KIND="$endpoint" MANAGED_LAB_PROJECT="$project" MANAGED_LAB_COMPOSE_DIR="$cdir" \
  MANAGED_LAB_NETWORK="$mon" MANAGED_LAB_PGBENCH_IMAGE="$PGBENCH_IMAGE" MANAGED_LAB_MON_PASSWORD="$monpw" \
  VL="http://127.0.0.1:$p_vl" AM="http://127.0.0.1:$p_am" VM="http://127.0.0.1:$p_vm" VMALERT="http://127.0.0.1:$p_vmalert" \
  VMALERT_C AM_C
[ -n "$VMALERT_C" ] && [ -n "$AM_C" ] || { fail "container names of vmalert and alertmanager not found"; exit 1; }

# the Collector reports: its heartbeat series is in the backend
hbq="count(last_over_time({__name__=\"postgresql.collection.heartbeat\",\"service.instance.id\"=\"pg-1\",\"obenhub.cluster.name\"=\"main\"}[2m]))"
hb_seen() { [ "$(curl -fsS --max-time 20 "$VM/api/v1/query" --data-urlencode "query=$hbq" | jq -r '.data.result[0].value[1] // "0"')" = 1 ]; }
heartbeat_wait() {
  local end=$(( $(date +%s) + 240 ))
  until hb_seen 2>/dev/null; do
    collector_alive || { fail "the Collector exited"; collector_diag >&2 || true; return 1; }
    [ "$(date +%s)" -lt "$end" ] || { fail "no heartbeat of pg-1 within 240 s of the Collector start"; collector_diag >&2 || true; return 1; }
    sleep 10
  done
  log "heartbeat of pg-1 reached the backend"
}
heartbeat_wait || exit 1

# the connection budget: what this setup holds on the service (README: at most half of max_connections)
log "connections: $(admin_psql -Atc "SELECT count(*) FILTER (WHERE backend_type = 'client backend') || ' client backends of max_connections ' || current_setting('max_connections') || ', ' || count(*) FILTER (WHERE usename = 'otel_monitor') || ' of them otel_monitor (the Collector)' FROM pg_stat_activity")"

echo "scenarios to run (${#names[@]}): ${names[*]}"
echo "not applicable on $provider (scenarios/not-applicable.$provider.txt):"
sed 's/^/  /' "$na_file"

if $dry; then
  # the adapter against the running setup, without run_scenario (which needs the suite lock): the rule and
  # Alertmanager files the containers loaded must hash as the repository's, the logins and the Collector must pass
  # the adapter's precondition, and component_versions must give JSON
  # shellcheck source=lab/managed/scenarios/lib.sh
  ( set +e; . "$sdir/lib.sh"
    reload_config || { echo "adapter: reload_config failed: ${PRE_ERR:-}" >&2; exit 1; }
    echo "adapter: alerting config hash $CONFIG_HASH matches the repository"
    lab_precondition || { echo "adapter: lab_precondition failed: ${PRE_ERR:-}" >&2; exit 1; }
    echo "adapter: lab_precondition ok; results file $RESULTS; images $(component_versions)"
    echo "adapter: record extra $EXTRA_JSON" ) || fail "the adapter checks of the dry path"
  [ ${#failures[@]} -eq 0 ] || exit 1
  log "dry path: stopping before the scenarios"
  completed=true
  exit 0
fi

# the start-up alerts (CollectorAbsent of a Collector that has not reported yet, slow-tier ones) must be over before
# the suite's unexpected-alert window opens: the settle of managed-test.sh
settle_packs="collector postgresql"
settle_wait collector_alive collector_diag
[ ${#failures[@]} -eq 0 ] || exit 1

# e. the suite (run-suite.sh takes the host-wide lock and refuses a dirty tree itself)
setsid "$repo/lab/scenarios/run-suite.sh" managed "${names[@]}" &
child=$!
wait "$child" || suite_rc=$?
# run-suite.sh can end without its scenario (killed alone): the teardown waits for the rest of its group as on_sig does
grp_end=$(( $(date +%s) + SIG_WAIT ))
while kill -0 -- "-$child" 2>/dev/null; do
  [ "$(date +%s)" -lt "$grp_end" ] || { fail "the suite's processes were still running $SIG_WAIT s after run-suite.sh ended"; break; }
  sleep 1
done
child=""
completed=true
exit 0
