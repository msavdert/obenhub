#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# One script that watches ONE Oracle Autonomous Database with the pinned Collector
# on this host and a Compose backend, runs the fault scenarios that apply to a
# managed Oracle plus the control run, keeps the evidence and cleans up.
#   lab/adb/run.sh <adb26|adb19> [scenario...]
#   mise run lab:adb:run -- <adb26|adb19> [scenario...]
# Without scenario names it runs lab/adb/scenarios/suite.txt minus
# scenarios/not-applicable.txt, `control` last, as one suite
# (lab/scenarios/run-suite.sh adb ...); with names it runs exactly those (a
# targeted run). Read lab/adb/README.md first: prerequisites, what the script
# changes in the database, the evidence file.
#
# Steps: (a) read-only preflight, fail closed (exit 2, nothing changed): tools, the
# lab's own suite lock free, a clean git tree outside lab/*/results/, ports and
# names free, the 1Password references read ONCE, the database reachable as ADMIN
# (an Always Free database that was idle for 7 days is stopped: start it in the OCI
# console first, this script never calls oci) and free of the scratch tables of
# the scenarios; (b) the users OBENHUB_MON and OBENHUB_ACC (sql/monitoring-user.sql);
# (c) the backend of deploy/compose as compose project obenhub-adb-lab on its own
# ports, with an inventory that expects this target; (d) the Collector container,
# the heartbeat wait and the settle wait; (e) the scenario suite; (f) teardown on
# every exit path: Collector, scratch tables, OBENHUB_MON unlocked, backend, temp
# directory. The two monitoring users stay in the database (README gives the DROP
# statements). A teardown failure fails the run.
#
# Lock: this lab takes its own lock file (obenhub-adb-lab-suite.lock in the directory
# guard.sh uses), not the host-wide one: it shares no container, database or port
# with the other labs (README, "Lock"). Two runs of this lab still exclude each other.
#
# Secrets: op:// references are read once into shell variables and reach SQLcl on
# its standard input (lab/adb/sqlcl.sh) and the Collector through an env file of
# mode 0600 in the temp directory; nothing is in argv, a tracked file, a log or the
# evidence. The scenario processes get the passwords in their environment only.
# `docker inspect` of the Collector shows its environment to whoever can use docker
# on this machine for the length of the run (the same exposure class as
# lab/managed/run.sh).
#
# Environment: ADB_LAB_PORT_BASE (default 61440; six ports on 127.0.0.1),
# ADB_LAB_{ADMIN,MON,ACC,HOST,PORT,SERVICE}_REF to replace an op:// reference,
# ADB_LAB_STOP_BEFORE_SCENARIOS=1: do (a) to (d), run the adapter's checks, then tear
# down (a dry path; it skips the clean-tree and lock checks because it runs no scenario).
# shellcheck disable=SC2329  # functions are called from the EXIT trap and settle_wait
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# the lab's own lock file, set before guard.sh is sourced (it keeps a given SUITE_LOCK_FILE) and exported to
# run-suite.sh and the scenarios
_uid=$(id -u)
if [ -d "/run/user/$_uid" ] && [ -w "/run/user/$_uid" ]; then SUITE_LOCK_FILE="/run/user/$_uid/obenhub-adb-lab-suite.lock"; else SUITE_LOCK_FILE=/tmp/obenhub-adb-lab-suite.lock; fi
export SUITE_LOCK_FILE
unset _uid

# shellcheck source=deploy/test/lib.sh
. "$here/../../deploy/test/lib.sh"
# shellcheck source=lab/scenarios/guard.sh
. "$here/../scenarios/guard.sh"

TEST_NAME=adb-lab
target="${1:-}"
case "$target" in
  adb26 | adb19) ;;
  *) echo "usage: run.sh <adb26|adb19> [scenario...]   (see the header for the environment)" >&2; exit 2 ;;
esac
shift
refuse() { echo "adb-lab: $*" >&2; exit 2; }

project="obenhub-adb-lab"
mon="${project}_mon"
colc="$project-otelcol"
INSTANCE_ID="${target^^}"
CLUSTER=adb
OTELCOL_IMAGE="$(sed -n '/^  gateway:/,/^  victoriametrics:/s/^    image: *\(\S*\).*/\1/p' "$repo/deploy/compose/compose.yaml")"
[ -n "$OTELCOL_IMAGE" ] || refuse "gateway image not found in compose.yaml"
base="${ADB_LAB_PORT_BASE:-61440}"
p_grafana=$base p_vm=$((base + 1)) p_vl=$((base + 2)) p_vmalert=$((base + 3)) p_am=$((base + 4)) p_gw=$((base + 5))
dry=false
[ "${ADB_LAB_STOP_BEFORE_SCENARIOS:-0}" != 1 ] || dry=true
sdir="$here/scenarios"
sqlcl="$here/sqlcl.sh"

# ---- a. preflight, read-only
for c in docker jq curl openssl sql op ss git flock setsid; do command -v "$c" >/dev/null || refuse "$c is not installed (sql is SQLcl, see the README)"; done
# settle_wait of deploy/test/lib.sh would honour it, and the suite's rows would be written as normal evidence after
# a shortened settle
[ -z "${ADB_LAB_SETTLE:-}" ] || refuse "ADB_LAB_SETTLE is not supported here: a run with a shortened settle would be recorded as evidence"
if $dry; then
  echo "adb-lab: dry path, the clean-tree and lock checks are skipped (no scenario runs)"
else
  if lock_taken; then refuse "another run of this lab holds $SUITE_LOCK_FILE; nothing was changed"; fi
  d=$(dirty_paths) || refuse "cannot tell whether the git tree is clean"
  [ -z "$d" ] || { printf '%s\n' "$d" >&2; refuse "the tree has changes outside lab/*/results/ (the records carry git_sha); commit or stash them"; }
fi
na_file="$sdir/not-applicable.txt"
[ -f "$na_file" ] || refuse "$na_file is missing"
names=()
if [ $# -gt 0 ]; then
  for s in "$@"; do
    case "$s" in *[!a-z-]*|lib|"") refuse "bad scenario name: $s" ;; esac
    [ "$(printf '%s\n' "$@" | grep -cx -- "$s")" = 1 ] || refuse "scenario $s is given more than once"
    [ -x "$sdir/$s.sh" ] || refuse "no such scenario: $s"
    ! grep -q "^$s	" "$na_file" || refuse "scenario $s does not apply to a managed Oracle: $(grep "^$s	" "$na_file" | cut -f2)"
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
lib_check_ports "set ADB_LAB_PORT_BASE"
[ -z "$(docker ps -aq -f name="^$colc\$")" ] || refuse "a container $colc exists; remove it yourself first"
[ -z "$(docker ps -aq --filter "label=com.docker.compose.project=$project")" ] || refuse "the compose project $project has containers; take it down yourself first"
[ -z "$(docker network ls -q --filter "name=^$mon\$")" ] || refuse "the network $mon exists; remove it yourself first"
tmp="$(mktemp -d)"
# until the run's own trap is set a refusal removes the directory
trap 'rm -rf "${tmp:?}"' EXIT
cdir="$tmp/deploy/compose"
failures=()
t0=$(date +%s)
EVIDENCE_EXTRA='{}'
completed=false
suite_rc=0
db_touched=false

# the references, read once (1Password service account: 1000 requests a day)
t="$target"
admin_pw=$(op read "${ADB_LAB_ADMIN_REF:-op://dotfiles/obenhub-$t-admin/password}") || refuse "cannot read the ADMIN password from 1Password"
monpw=$(op read "${ADB_LAB_MON_REF:-op://dotfiles/obenhub-$t-monitor/password}") || refuse "cannot read the OBENHUB_MON password from 1Password"
accpw=$(op read "${ADB_LAB_ACC_REF:-op://dotfiles/obenhub-$t-account/password}") || refuse "cannot read the OBENHUB_ACC password from 1Password"
dbhost=$(op read "${ADB_LAB_HOST_REF:-op://dotfiles/obenhub-$t-monitor/host}") || refuse "cannot read the host from 1Password"
dbport=$(op read "${ADB_LAB_PORT_REF:-op://dotfiles/obenhub-$t-monitor/port}") || refuse "cannot read the port from 1Password"
dbsvc=$(op read "${ADB_LAB_SERVICE_REF:-op://dotfiles/obenhub-$t-monitor/service}") || refuse "cannot read the service name from 1Password"
for v in admin_pw monpw accpw dbhost dbport dbsvc; do [ -n "${!v}" ] || refuse "an empty value came from 1Password ($v)"; done
case "$dbport" in *[!0-9]*) refuse "the port from 1Password is not a number" ;; esac
# characters that would break the SQLcl connect line or the DSN URL (values are never printed)
admin_pw_ok='^[A-Za-z0-9_#$-]+$'
[[ $admin_pw =~ $admin_pw_ok ]] || refuse "the ADMIN password has a character outside [A-Za-z0-9_#\$-] (README, prerequisites)"
[[ $monpw =~ ^[A-Za-z0-9]{12,30}$ && $accpw =~ ^[A-Za-z0-9]{12,30}$ ]] || refuse "the OBENHUB_MON or OBENHUB_ACC password is not 12 to 30 letters and digits"
[[ $dbhost =~ ^[A-Za-z0-9.-]+$ && $dbsvc =~ ^[A-Za-z0-9_.-]+$ ]] || refuse "the host or the service name from 1Password has a character outside [A-Za-z0-9._-]"
export ADB_LAB_ADMIN_PW="$admin_pw" ADB_LAB_MON_PW="$monpw" ADB_LAB_ACC_PW="$accpw" ADB_LAB_HOST="$dbhost" ADB_LAB_PORT="$dbport" ADB_LAB_SERVICE="$dbsvc"

# what a log line may show: never a password or the service name
# (fixed-string awk, the needles in that process's environment only: never in a command line)
dbpfx=${dbsvc%%_*}
redact() { N1="$admin_pw" N2="$monpw" N3="$accpw" N4="$dbsvc" N5="$dbpfx" N6="${dbpfx^^}" N7="${dbpfx,,}" awk -f "$here/redact.awk"; }

log "ADMIN login and state of the database"
# shellcheck disable=SC2016  # $ in the SQL is Oracle's
read -r -d '' state_sql <<'SQL' || true
SELECT 'version ' || version_full FROM v$instance;
SELECT 'sessions_limit ' || value FROM v$parameter WHERE name = 'sessions';
SELECT 'sessions_now ' || COUNT(*) FROM v$session;
SELECT 'scratch ' || COUNT(*) FROM all_tables WHERE owner = 'ADMIN' AND table_name LIKE 'OBENHUB\_LAB\_%' ESCAPE '\';
SQL
if ! state=$(printf '%s\n' "$state_sql" | "$sqlcl" ADMIN 2>&1); then
  printf '%s\n' "$state" | redact >&2
  refuse "cannot log in to $target as ADMIN (an Always Free database is stopped after 7 idle days: start it in the OCI console; a wrong password or an access control list that does not admit this host also end here)"
fi
db_version=$(awk '$1 == "version" {print $2}' <<<"$state")
sessions_limit=$(awk '$1 == "sessions_limit" {print $2}' <<<"$state")
sessions_now=$(awk '$1 == "sessions_now" {print $2}' <<<"$state")
scratch=$(awk '$1 == "scratch" {print $2}' <<<"$state")
[[ $db_version =~ ^[0-9.]+$ ]] && [[ $sessions_limit =~ ^[0-9]+$ ]] || refuse "unexpected answer of the database to the state query"
[ "$scratch" = 0 ] || refuse "tables ADMIN.OBENHUB_LAB_% exist in $target: the run never touches what it did not create; drop them yourself"
[ "$sessions_now" -le 15 ] || refuse "$sessions_now of $sessions_limit sessions are in use on $target; the Collector needs a few"
log "$target: Oracle $db_version, $sessions_now of $sessions_limit sessions in use"

# ---- from here on the run changes things; the EXIT trap undoes them
teardown() {
  set +e
  docker rm -f "$colc" >/dev/null 2>&1
  if $db_touched; then
    out=$("$sqlcl" ADMIN 2>&1 <<'SQL'
whenever sqlerror continue
set serveroutput on
BEGIN
  FOR s IN (SELECT sid, serial# FROM v$session WHERE module = 'obenhub-lab') LOOP
    BEGIN
      EXECUTE IMMEDIATE 'ALTER SYSTEM KILL SESSION ''' || s.sid || ',' || s.serial# || ''' IMMEDIATE';
      dbms_output.put_line('KILLED ' || s.sid || ',' || s.serial#);
    EXCEPTION WHEN OTHERS THEN dbms_output.put_line('KILLFAIL ' || s.sid || ',' || s.serial# || ': ' || SQLERRM);
    END;
  END LOOP;
  FOR t IN (SELECT table_name FROM all_tables WHERE owner = 'ADMIN' AND table_name LIKE 'OBENHUB\_LAB\_%' ESCAPE '\') LOOP
    FOR i IN 1..6 LOOP
      BEGIN
        EXECUTE IMMEDIATE 'DROP TABLE ADMIN."' || t.table_name || '" PURGE';
        EXIT;
      EXCEPTION WHEN OTHERS THEN dbms_session.sleep(5);
      END;
    END LOOP;
  END LOOP;
END;
/
ALTER USER OBENHUB_MON ACCOUNT UNLOCK;
SELECT 'left ' || COUNT(*) FROM all_tables WHERE owner = 'ADMIN' AND table_name LIKE 'OBENHUB\_LAB\_%' ESCAPE '\';
SELECT 'status ' || account_status FROM dba_users WHERE username = 'OBENHUB_MON';
SQL
    )
    log "teardown KILL SESSION: $(grep -E '^KILL' <<<"$out" | tr '\n' ';')"
    [ "$(awk '$1 == "left" {print $2}' <<<"$out")" = 0 ] || fail "teardown: scratch tables ADMIN.OBENHUB_LAB_% are left in $target"
    [ "$(awk '$1 == "status" {print $2}' <<<"$out")" = OPEN ] || fail "teardown: OBENHUB_MON is not OPEN in $target"
  fi
  backend_down
  unset admin_pw monpw accpw ADB_LAB_ADMIN_PW ADB_LAB_MON_PW ADB_LAB_ACC_PW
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
    echo "adb-lab: FAIL (exit $rc) in $(( $(date +%s) - t0 )) s: $(IFS=';'; echo "${failures[*]:-}")" >&2
    [ "$rc" -ne 0 ] || rc=1
    exit "$rc"
  fi
  if [ "$suite_rc" -ne 0 ]; then
    echo "adb-lab: SUITE FAILED (exit status $suite_rc) after $(( $(date +%s) - t0 )) s; setup and teardown were clean" >&2
  else
    echo "adb-lab: suite passed, run finished in $(( $(date +%s) - t0 )) s"
  fi
  exit "$suite_rc"
}
trap on_exit EXIT
# The suite runs in its own session (setsid) in the background, so a signal to this script is handled at once: it
# is forwarded as TERM to the suite's process group, and the teardown waits until the group is empty (the scenario's
# revert drops the tables the teardown would look for), at most SIG_WAIT seconds. INT is forwarded as TERM too:
# a background job ignores INT.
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

# b. the monitoring users: the passwords come on standard input as DEFINE lines before the script
db_touched=true
log "users: sql/monitoring-user.sql"
if ! uout=$({ printf "define mon_pw = '%s'\ndefine acc_pw = '%s'\n" "$monpw" "$accpw"; cat "$here/sql/monitoring-user.sql"; } | "$sqlcl" ADMIN 2>&1); then
  printf '%s\n' "$uout" | redact >&2
  fail "sql/monitoring-user.sql"
  exit 1
fi
printf '%s\n' "$uout" | redact
for u in OBENHUB_MON OBENHUB_ACC; do
  [ "$(echo 'SELECT USER FROM dual;' | "$sqlcl" "$u" 2>/dev/null | head -n1)" = "$u" ] || { fail "login of $u after the script"; exit 1; }
done
log "users: both log in"

# c. backend of deploy/compose, with an inventory that expects this target (the example expects pg-1)
backend_prepare() {
cat >"$cdir/inventory.yml" <<YAML
groups:
  - name: inventory
    interval: 15s
    rules:
      - record: obenhub.expected_collector
        expr: |
          union(
            label_set(vector(1), "service.namespace", "obenhub", "service.instance.id", "otelcol-gateway"),
            label_set(vector(1), "service.namespace", "obenhub", "service.instance.id", "otelcol-host-1", "obenhub.upstream", "otelcol-gateway")
          )

      - record: obenhub.expected_target
        expr: label_set(vector(1), "service.namespace", "obenhub", "service.name", "oracledb", "obenhub.cluster.name", "$CLUSTER", "service.instance.id", "$INSTANCE_ID", "obenhub.collector", "otelcol-host-1")
YAML
}
backend_up gateway
[ ${#failures[@]} -eq 0 ] || exit 1

# d. the Collector: files as /etc/otelcol-contrib, secrets in an env file of mode 0600
oc="$tmp/otelcol"
install -d "$oc/packs" "$oc/tls" "$oc/lab-adb"
cp "$repo/packs/otelcol-base.yaml" "$oc/packs/"
for p in collector oracledb-dg; do cp -R "$repo/packs/$p" "$oc/packs/"; done
cp "$repo/deploy/collector/otelcol-tls.yaml" "$oc/"
cp "$here/otelcol/adb.yaml" "$here/otelcol/queries.yaml" "$oc/lab-adb/"
cp "$cdir/tls/ca.crt" "$cdir/tls/client.crt" "$cdir/tls/client.key" "$oc/tls/"
( umask 077
  printf 'ADB_LAB_MON_DSN=oracle://OBENHUB_MON:%s@%s:%s/%s?ssl=true\n' "$monpw" "$dbhost" "$dbport" "$dbsvc"
  printf 'ADB_LAB_ACC_DSN=oracle://OBENHUB_ACC:%s@%s:%s/%s?ssl=true\n' "$accpw" "$dbhost" "$dbport" "$dbsvc"
  printf 'ADB_LAB_HOST=%s\nADB_LAB_PORT=%s\nADB_LAB_INSTANCE_ID=%s\n' "$dbhost" "$dbport" "$INSTANCE_ID"
  printf 'OBENHUB_CLUSTER_NAME=%s\nOBENHUB_GATEWAY_ENDPOINT=https://gateway:4318\nOBENHUB_STORAGE_DIR=/var/lib/otelcol-contrib/obenhub\n' "$CLUSTER"
  printf 'OBENHUB_TLS_DIR=/etc/otelcol-contrib/tls\nOBENHUB_SERVICE_NAMESPACE=obenhub\nOBENHUB_COLLECTOR_INSTANCE_ID=otelcol-host-1\n'
) >"$tmp/collector.env"
log "Collector: start $OTELCOL_IMAGE against $target"
docker run -d --name "$colc" --network "$mon" --user "$(id -u):$(id -g)" --env-file "$tmp/collector.env" \
  --tmpfs /var/lib/otelcol-contrib:mode=1777 -v "$oc:/etc/otelcol-contrib:ro" "$OTELCOL_IMAGE" \
  --config=/etc/otelcol-contrib/packs/otelcol-base.yaml \
  --config=/etc/otelcol-contrib/packs/collector/otelcol.yaml \
  --config=/etc/otelcol-contrib/lab-adb/adb.yaml \
  --config=/etc/otelcol-contrib/otelcol-tls.yaml >/dev/null || { fail "docker run of the Collector"; exit 1; }
tcol=$(date +%s)
collector_alive() { grep -q . < <(docker ps -q -f name="^$colc\$"); }
collector_diag() { docker logs --tail 30 "$colc" 2>&1 | redact; }

cname() { docker inspect -f '{{.Name}}' "$(docker ps -q --filter "label=com.docker.compose.project=$project" --filter "label=com.docker.compose.service=$1")" | sed 's#^/##'; }
VMALERT_C="$(cname vmalert)"
AM_C="$(cname alertmanager)"
export ADB_LAB_TARGET="$target" ADB_LAB_PROJECT="$project" ADB_LAB_COMPOSE_DIR="$cdir" ADB_LAB_INSTANCE_ID="$INSTANCE_ID" \
  ADB_LAB_DB_VERSION="$db_version" ADB_LAB_SESSIONS_LIMIT="$sessions_limit" \
  VL="http://127.0.0.1:$p_vl" AM="http://127.0.0.1:$p_am" VM="http://127.0.0.1:$p_vm" VMALERT="http://127.0.0.1:$p_vmalert" \
  VMALERT_C AM_C
[ -n "$VMALERT_C" ] && [ -n "$AM_C" ] || { fail "container names of vmalert and alertmanager not found"; exit 1; }

# the Collector reports: its heartbeat series is in the backend
hbq="count(last_over_time({__name__=\"oracledb.collection.heartbeat\",\"service.instance.id\"=\"$INSTANCE_ID\",\"obenhub.cluster.name\"=\"$CLUSTER\"}[2m]))"
hb_seen() { [ "$(curl -fsS --max-time 20 "$VM/api/v1/query" --data-urlencode "query=$hbq" | jq -r '.data.result[0].value[1] // "0"')" = 1 ]; }
heartbeat_wait() {
  local end=$(( $(date +%s) + 240 ))
  until hb_seen 2>/dev/null; do
    collector_alive || { fail "the Collector exited"; collector_diag >&2 || true; return 1; }
    [ "$(date +%s)" -lt "$end" ] || { fail "no heartbeat of $INSTANCE_ID within 240 s of the Collector start"; collector_diag >&2 || true; return 1; }
    sleep 10
  done
  log "heartbeat of $INSTANCE_ID reached the backend"
}
heartbeat_wait || exit 1

# OracleBackupMissing (packs/oracledb-backup) is silenced for this target. It fires 30 minutes
# after the Collector starts and it is true: the database is primary, V$RMAN_BACKUP_JOB_DETAILS
# is not readable on an Autonomous Database (ORA-00942) and an Always Free one has no backups,
# so no backup series can exist (README, "Backups"). The silence is this backend's only one;
# the control scenario records the alert's state in vmalert next to it.
silence_backup_missing() {
  local now end
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ) end=$(date -u -d '+1 day' +%Y-%m-%dT%H:%M:%SZ)
  jq -n -c --arg i "$CLUSTER" --arg s "$now" --arg e "$end" \
    '{matchers: [{name: "alertname", value: "OracleBackupMissing", isRegex: false}, {name: "obenhub_cluster_name", value: $i, isRegex: false}],
      startsAt: $s, endsAt: $e, createdBy: "lab/adb/run.sh",
      comment: "no backup can be read from an Autonomous Database: no RMAN views, no backups on Always Free (lab/adb/README.md)"}' \
    | curl -fsS -X POST -H 'Content-Type: application/json' --data @- "http://127.0.0.1:$p_am/api/v2/silences" | jq -e -r '.silenceID' >/dev/null
}
silence_backup_missing || { fail "the Alertmanager silence for OracleBackupMissing could not be created"; exit 1; }
log "Alertmanager: OracleBackupMissing of cluster $CLUSTER silenced (no backup is readable on this target)"

# the connection budget: what this setup holds on the database (README: well under the sessions parameter)
held=$(echo "SELECT COUNT(*) FROM v\$session WHERE username IN ('OBENHUB_MON', 'OBENHUB_ACC');" | "$sqlcl" ADMIN 2>/dev/null | head -n1)
log "connections: ${held:-unknown} sessions of OBENHUB_MON and OBENHUB_ACC (the Collector) of $sessions_limit"
if [[ $held =~ ^[0-9]+$ ]] && [ "$held" -gt 10 ]; then fail "the Collector holds $held sessions of $sessions_limit"; exit 1; fi

echo "scenarios to run (${#names[@]}): ${names[*]}"
echo "not applicable on a managed Oracle (scenarios/not-applicable.txt):"
sed 's/^/  /' "$na_file"

if $dry; then
  # the adapter against the running setup, without run_scenario (which needs the suite lock)
  # shellcheck source=lab/adb/scenarios/lib.sh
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

# the start-up alerts must be over before the suite's unexpected-alert window opens
settle_packs="collector oracledb-dg"
settle_wait collector_alive collector_diag
[ ${#failures[@]} -eq 0 ] || exit 1

# e. the suite (run-suite.sh takes the lab's lock and refuses a dirty tree itself)
setsid "$repo/lab/scenarios/run-suite.sh" adb "${names[@]}" &
child=$!
wait "$child" || suite_rc=$?
grp_end=$(( $(date +%s) + SIG_WAIT ))
while kill -0 -- "-$child" 2>/dev/null; do
  [ "$(date +%s)" -lt "$grp_end" ] || { fail "the suite's processes were still running $SIG_WAIT s after run-suite.sh ended"; break; }
  sleep 1
done
child=""
completed=true
exit 0
