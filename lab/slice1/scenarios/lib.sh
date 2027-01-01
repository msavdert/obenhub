#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2034
# Slice 1 and stage 2 adapter for the shared fault scenario machinery in
# lab/scenarios/lib-core.sh: it binds the core to the slice 1 Compose lab
# (docker exec into the PostgreSQL, PgBouncer and Collector containers) and
# holds the helpers its scenarios use. Source it from a scenario; do not run
# it. A scenario defines EXPECT, inject() and revert() and calls run_scenario
# (see standby-stopped.sh for the smallest example). The core's header lists
# what an adapter provides.
#
# There is no Patroni or etcd here: the core's ptl/members/etcd helpers stay
# undefined and no slice 1 scenario calls them.
#
# Needs: docker, curl, jq, the lab running (mise run lab:up).

# a revert leaves the sessions of Acme's load alone: it runs beside a planned incident (lib-core.sh), never beside another run
NOT_ACME="datname <> 'orders_prod'"
# PgBouncer clients that may be left after a revert; Acme's load has about ten
CLIENTS_LEFT=5
[ -z "${PLANNED_RESULTS:-}" ] || CLIENTS_LEFT=20

# the directory of this file, not of the caller: the scripts in hard/ source it from one level below
SC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAB_DIR="$(cd "$SC_DIR/.." && pwd)"
RESULTS="$LAB_DIR/results/runs.jsonl"
PROJECT=obenhub-slice1
VL=${VL:-http://127.0.0.1:19428}
AM=${AM:-http://127.0.0.1:19093}
VM=${VM:-http://127.0.0.1:18428}
VMALERT=${VMALERT:-http://127.0.0.1:18880}
VMALERT_C=obenhub-slice1-vmalert
AM_C=obenhub-slice1-alertmanager
# the second vmalert: the LogsQL rules of the postgresql pack against VictoriaLogs
VMALERT_LOGS=${VMALERT_LOGS:-http://127.0.0.1:18881}
VMALERT_LOGS_C=obenhub-slice1-vmalert-logs
LOG_CONFIG_FILES=("$LAB_DIR/../../packs/postgresql/log-rules.yml")
PRIMARY=obenhub-slice1-pg-primary
STANDBY=obenhub-slice1-pg-standby
SUBSCRIBER=obenhub-slice1-pg-subscriber
PGBOUNCER=obenhub-slice1-pgbouncer
BACKUP_SVC=pgbackrest-backup
BACKUP_C=obenhub-slice1-pgbackrest-backup
PG_IMAGE=obenhub-slice1-postgres:19.0-pgbackrest-2.60.2
REPL_NET=obenhub-slice1_repl
LOGICAL_NET=obenhub-slice1_logical
SUBSCRIPTION=app_sub

# Same files, same order as the containers read them: rules/*.yml (sorted in
# the C locale, as the container sorts them), then the Collector pack, the
# PostgreSQL pack, the pgBackRest pack, then alertmanager.yml.
_lc_collate=${LC_COLLATE-}
LC_COLLATE=C
CONFIG_FILES=("$LAB_DIR"/vmalert/rules/*.yml "$LAB_DIR/../../packs/collector/rules.yml" "$LAB_DIR/../../packs/postgresql/rules.yml" "$LAB_DIR/../../packs/pgbackrest/rules.yml" "$LAB_DIR/../../packs/pgbouncer/rules.yml" "$LAB_DIR/../mon/alertmanager.yml")
LC_COLLATE=$_lc_collate
unset _lc_collate
VMALERT_LOADED_CAT='cat /etc/vmalert/rules/*.yml /etc/vmalert/collector/rules.yml /etc/vmalert/pack/rules.yml /etc/vmalert/pgbackrest/rules.yml /etc/vmalert/pgbouncer/rules.yml'
# the record carries crash_restarts; null until the check at the end ran
CRASH_RESTARTS=null

[ -r "$LAB_DIR/.env" ] && set -a && . "$LAB_DIR/.env" && set +a

# shellcheck source=lab/scenarios/lib-core.sh
. "$SC_DIR/../../scenarios/lib-core.sh"
# shellcheck source=lab/slice1/scenarios/lib-slow-tier.sh
. "$SC_DIR/lib-slow-tier.sh"

dc() { docker compose -p "$PROJECT" -f "$LAB_DIR/compose.yaml" "$@"; }

# psql as superuser over the container's local socket (trust, no password).
psql_p() { docker exec -i "$PRIMARY" psql -U postgres -X -v ON_ERROR_STOP=1 -At "$@"; }
# psql_p on the named container, SQL from stdin (ddl_canary_mark)
psql_stdin() { docker exec -i "obenhub-slice1-$1" psql -U postgres -X -v ON_ERROR_STOP=1 -At; }
psql_s() { docker exec -i "$STANDBY" psql -U postgres -X -v ON_ERROR_STOP=1 -At "$@"; }

# Stage 2: the same, in database app (publisher) and on the subscriber.
psql_pa() { docker exec -i "$PRIMARY" psql -U postgres -X -v ON_ERROR_STOP=1 -At -d app "$@"; }
psql_sa() { docker exec -i "$SUBSCRIBER" psql -U postgres -X -v ON_ERROR_STOP=1 -At -d app "$@"; }

QUIET_OPTIONS='-c pg_stat_statements.track=none -c log_min_duration_statement=-1 -c log_lock_waits=off -c log_min_error_statement=panic -c client_min_messages=warning'
# psql_p in database app, for statements that must leave no trace of the harness in pg_stat_statements or the server log
psql_quiet() {
  docker exec -i -e PGOPTIONS="$QUIET_OPTIONS -c log_statement=none" "$PRIMARY" psql -U postgres -X -v ON_ERROR_STOP=1 -At -d app "$@"
}
# psql_quiet for a fault that is DDL: the server's log_statement stays, so that the change is in the log as anyone's
psql_fault() {
  docker exec -i -e PGOPTIONS="$QUIET_OPTIONS" "$PRIMARY" psql -U postgres -X -v ON_ERROR_STOP=1 -At -d app "$@"
}
# forget_statements REGEX: drop the matching entries of pg_stat_statements (the extension is in database postgres)
forget_statements() {
  psql_quiet -d postgres -c "SELECT count(pg_stat_statements_reset(userid, dbid, queryid)) FROM pg_stat_statements WHERE query ~* '$1'" >/dev/null
}

# Stage 2: a SHOW command on the PgBouncer console as the stats user, output as
# unaligned rows with a header; the password goes in on stdin, not argv.
pgb_console() {
  printf '%s\n' "$OTEL_MONITOR_PASSWORD" | docker exec -i "$PGBOUNCER" sh -c '
    IFS= read -r PGPASSWORD; export PGPASSWORD
    psql -h 127.0.0.1 -p 6432 -U otel_monitor -X -v ON_ERROR_STOP=1 -A -d pgbouncer -c "$1"' sh "$1"
}

# Stage 2: app row of SHOW POOLS: field NAME (cl_active, cl_waiting, sv_active, maxwait).
# Prints 0 when the console answers without an app row (the pool is gone once
# idle), nothing when the console does not answer.
pool_field() {
  pgb_console "SHOW POOLS" | awk -F'|' -v f="$1" '
    NR == 1 { for (i = 1; i <= NF; i++) if ($i == f) c = i }
    NR > 1 && $1 == "app" { print $c; found = 1 }
    END { if (c && !found) print 0 }'
}

# severity_seen ALERTNAME INSTANCE SINCE SEVERITY -> succeeds when a delivered notification since SINCE
# for that alert held a firing alert with that severity. Tiered rules (same alertname, one tier per
# series) need this: EXPECT matches alertname and instance only, not severity. commonLabels.severity
# is no use here: the group's notifications at an escalation are, in the order seen (2026-11-08), one
# with only the resolved warning, then one with only the firing critical, then one with both, so a
# notification's common severity is not reliable. The match is therefore inside one alert object of
# the alerts field (a JSON string): a firing alert whose labels carry the severity.
severity_seen() {
  [ -n "$(vl "_time:>$3 status:=firing commonLabels.alertname:=$1 commonLabels.service_instance_id:=$2 alerts:~\"firing[^{}]*.[^{}]*severity.{1,6}$4\" | limit 1 | fields _time" | head -n1)" ]
}

streaming_count() { psql_p -c "SELECT count(*) FROM pg_stat_replication WHERE state = 'streaming' AND application_name <> '$SUBSCRIPTION'"; }
is_streaming() { [ "$(streaming_count)" = 1 ]; }
# the logical walsender of the subscription is streaming on the publisher
logical_streaming() {
  [ "$(psql_p -c "SELECT count(*) FROM pg_stat_replication WHERE application_name = '$SUBSCRIPTION' AND state = 'streaming'")" = 1 ]
}
# both tables hold the same rows on publisher and subscriber (md5 over every row, ordered by key)
app_digest='SELECT (SELECT md5(coalesce(string_agg(t::text, chr(10) ORDER BY id), chr(32))) FROM orders t) || (SELECT md5(coalesce(string_agg(t::text, chr(10) ORDER BY id), chr(32))) FROM customers t)'
app_in_sync() {
  local a b
  a=$(psql_pa -c "$app_digest") && b=$(psql_sa -c "$app_digest") && [ -n "$a" ] && [ "$a" = "$b" ]
}

# PostgresWalSpike and PostgresConnectionStorm compare with this hour a day and a week ago, so a load at that hour keeps
# them quiet: their scenarios wait until it has passed. Each defines threshold(), what its rule asks for.
# usual_hours FUNCTION EXPR: FUNCTION of EXPR over the two hours as the rule sees them, and as it will in 15 minutes,
# because an old load can enter them during the run; comma separated, for union(). Every term of that union() needs its
# own h label: with one empty argument it keeps a single series per label set, so an empty week window would drop the
# other hours (tried on slice1's store, 2026-12-29).
usual_hours() {
  local o hours=""
  for o in 23h30m 23h15m 167h30m 167h15m; do hours+="${hours:+, }label_set($1($2)[1h:1m] offset $o), \"h\", \"$o\")"; done
  printf '%s' "$hours"
}
# wait_usual_below MAX WHAT: wait up to 90 minutes (the load of one run is over within 75) until threshold() is below
# MAX; sets LIMIT to it. The wait is not detection time.
LIMIT=""
usual_below() { LIMIT=$(threshold) && [ -n "$LIMIT" ] && awk -v l="$LIMIT" -v m="$1" 'BEGIN { exit !(l < m) }'; }
wait_usual_below() {
  wait_until 5400 "$2 below $1" usual_below "$1" || { FAILS+=("$2 stays at ${LIMIT:-unknown}"); return 1; }
  T_INJECT=$(now_ts)
}

# pgBackRest (ADR 0007). The repository is the volume pgbackrest-repo; pgbackrest
# runs as postgres in the primary container (local mode, same as the
# pgbackrest-backup service). PGBR_WAL_DIR is the repository directory that
# holds the archived WAL of the first PostgreSQL cluster of the stanza (19-1).
REPO_VOL=${PROJECT}_pgbackrest-repo
PGBR_WAL_DIR=/var/lib/pgbackrest/archive/slice1/19-1
pgbr() { docker exec -u postgres "$PRIMARY" pgbackrest --stanza=slice1 "$@"; }
# a completed backup is in the repository
backup_exists() { pgbr info --output=json 2>/dev/null | jq -e '.[0].backup | length > 0' >/dev/null; }
# BACKUP_INTERVAL of the pgbackrest-backup service, read from compose.yaml so
# the two cannot drift (seconds)
BACKUP_INTERVAL=$(docker compose -p obenhub-slice1 -f "$LAB_DIR/compose.yaml" config --format json 2>/dev/null \
  | jq -r '.services["pgbackrest-backup"].environment.BACKUP_INTERVAL // empty')
[ -n "$BACKUP_INTERVAL" ] || { echo "BACKUP_INTERVAL of pgbackrest-backup not found in compose.yaml" >&2; exit 1; }
# the archiver has no backlog: no .ready file, or the last attempt succeeded (or never failed)
archiver_clear() {
  [ "$(psql_p -c "SELECT ((SELECT count(*) FROM pg_ls_archive_statusdir() WHERE name LIKE '%.ready') = 0 OR last_failed_time IS NULL OR last_archived_time >= last_failed_time)::int FROM pg_stat_archiver")" = 1 ]
}
# the WAL segment that ends at LSN is archived (pg_stat_archiver)
archived_past() {
  [ "$(psql_p -c "SELECT (last_archived_wal >= pg_walfile_name('$1'::pg_lsn - 1))::int FROM pg_stat_archiver")" = 1 ]
}
# Seconds since the last completed backup, empty when none or unreadable.
backup_age() {
  pgbr info --output=json 2>/dev/null | jq -r '[.[0].backup[].timestamp.stop] | if length == 0 then empty else (now - max | floor) end'
}
# An incremental backup now, after the archiver has no backlog (a backup waits
# for the WAL it needs to be archived). Fails when either step fails. pgBackRest
# locks are per container (/tmp/pgbackrest), so this is NOT blocked by a backup
# of the pgbackrest-backup service: the caller stops that service first
# (pause_backups), which is the guard against two concurrent backups.
take_backup() {
  wait_until 120 "archiver without backlog" archiver_clear || return 1
  pgbr --type=incr backup >&2
}
# Stop the periodic backups and take one, so that the backup age is 0 and the
# backup's own (start-fast) checkpoint has happened before the scenario
# measures anything. Fails when the backup fails. Pair it with resume_backups
# in revert(); revert() also runs after a failed inject().
pause_backups() {
  dc stop "$BACKUP_SVC" >/dev/null || return 1
  take_backup
}
# Start the periodic backups again. The service schedules from the repository
# and does not back up at once, so when the last backup is older than the
# interval (a paused run, a fault) one is taken first, which must succeed.
# The service is started even when that backup fails.
resume_backups() {
  local age rc=0
  age=$(backup_age)
  if [ -z "$age" ] || [ "$age" -gt "$BACKUP_INTERVAL" ]; then take_backup || rc=1; fi
  dc start "$BACKUP_SVC" >/dev/null || rc=1
  return "$rc"
}
# Backups and CHECKPOINT are requested checkpoints, and PostgresCheckpointsRequested
# fires above 3 in 5 minutes (packs/postgresql/rules.yml; a third run within
# five minutes of two others tripped it, 2026-11-13). A scenario that takes
# backups pauses the periodic ones with one backup taken first (pause_backups),
# then waits until the primary's own window (the rule's expression, from
# VictoriaMetrics) holds none: a checkpoint taken after the last scrape is not
# visible yet, so one unseen plus two of the run stays at the threshold.
checkpoint_headroom() {
  local n
  n=$(vm_query 'max(last_over_time({__name__="postgresql.bgwriter.checkpoint.count",type="requested","service.instance.id"="pg-primary"}[5m]) - first_over_time({__name__="postgresql.bgwriter.checkpoint.count",type="requested","service.instance.id"="pg-primary"}[5m]))')
  [ -n "$n" ] && [ "$n" -le 0 ]
}

# the pgbackrest-backup service is running
backup_service_running() { [ "$(docker inspect -f '{{.State.Running}}' "$BACKUP_C" 2>/dev/null)" = true ]; }

# running container images against the Compose file, checked by the precondition and
# recorded as running_images (lib-core.sh compose_running_images)
running_images() { compose_running_images; }

# component versions recorded under "images" in runs.jsonl
component_versions() {
  docker compose -p obenhub-slice1 -f "$LAB_DIR/compose.yaml" config --images 2>/dev/null | sort -u \
    | jq -R . | jq -s -c .
}

# the init script of pg-subscriber gives up after a deadline and the image then
# skips init on restart: a healthy subscriber may have no subscription at all
subscription_enabled() {
  [ "$(psql_sa -c "SELECT count(*) FROM pg_subscription WHERE subname = '$SUBSCRIPTION' AND subenabled")" = 1 ]
}

# Runs before anything else of the pre-flight: a killed run of data-corrupted leaves the backups stopped, so
# PgBackRestBackupStale fires and the wait for a clean Alertmanager would hide this message. Starting the backups
# first would make one read the damaged page.
no_damaged_table() {
  local damaged
  damaged=$(psql_quiet -d postgres -c "SELECT to_regclass('public.obenhub_koala') IS NOT NULL") || { PRE_ERR="cannot check for the table of data-corrupted on pg-primary"; return 1; }
  [ "$damaged" = f ] || { PRE_ERR="table public.obenhub_koala is left over from a killed run of data-corrupted and may hold a damaged page: drop it first (docker exec $PRIMARY psql -U postgres -c 'DROP TABLE public.obenhub_koala'), then start the backups (docker compose -p $PROJECT start $BACKUP_SVC)"; return 1; }
}
eval "$(declare -f precondition | sed '1s/^precondition/core_precondition/')"
# The prepared transaction of prepared-transaction-orphaned outlives a killed run, a restart and lab:up, and its alert
# would keep Alertmanager from being clean for every scenario after it: rolled back before that check.
ORPHAN_GID=slice1-orphan
rollback_orphan() {
  local n
  n=$(psql_quiet -d postgres -c "SELECT count(*) FROM pg_prepared_xacts WHERE gid = '$ORPHAN_GID'") || return 1
  [ "$n" = 0 ] || psql_quiet -d postgres -c "ROLLBACK PREPARED '$ORPHAN_GID'" >/dev/null
}
# A parameter set with ALTER SYSTEM by a killed run of settings-pending-restart or standby-settings-differ keeps its
# alert firing for the same reason. reset_setting CONTAINER NAME: out of postgresql.auto.conf, when it is there.
reset_setting() {
  local n
  local -a q=(docker exec -i -e PGOPTIONS="$QUIET_OPTIONS -c log_statement=none" "$1" psql -U postgres -X -v ON_ERROR_STOP=1 -At)
  n=$("${q[@]}" -c "SELECT count(*) FROM pg_file_settings WHERE name = '$2' AND sourcefile LIKE '%/postgresql.auto.conf'") || return 1
  [ "$n" = 0 ] || "${q[@]}" -c "ALTER SYSTEM RESET $2" -c "SELECT pg_reload_conf()" >/dev/null
}
# The control file of plpgsql on pg-standby, which extension-files-differ changes. The original is kept next to it; both
# files appear whole (written aside, then renamed), so a killed run leaves either nothing to do or the original to put
# back. restore_extension_control: put it back, when it is there.
extension_control() { printf '%s/extension/plpgsql.control' "$(docker exec "$STANDBY" pg_config --sharedir)"; }
older_extension_control() { # VERSION
  local f
  f=$(extension_control) || return 1
  docker exec -u root "$STANDBY" sh -c 'cp -p "$1" "$1.tmp" && mv "$1.tmp" "$1.orig" && sed "s/^default_version = .*/default_version = \x27$2\x27/" "$1.orig" >"$1.tmp" && chmod 644 "$1.tmp" && mv "$1.tmp" "$1"' sh "$f" "$1"
}
restore_extension_control() {
  local f
  f=$(extension_control) || return 1
  docker exec -u root "$STANDBY" sh -c 'if [ -f "$1.orig" ]; then mv -f "$1.orig" "$1"; fi' sh "$f"
}
precondition() {
  no_damaged_table || return 1
  # a server can still be starting here, as lab_precondition allows
  { wait_until 120 "shared_buffers not left in postgresql.auto.conf" reset_setting "$PRIMARY" shared_buffers \
    && wait_until 120 "work_mem not left in postgresql.auto.conf of pg-standby" reset_setting "$STANDBY" work_mem; } || { PRE_ERR="cannot reset shared_buffers on pg-primary or work_mem on pg-standby"; return 1; }
  rollback_orphan || { PRE_ERR="cannot roll back the prepared transaction $ORPHAN_GID on pg-primary"; return 1; }
  wait_until 120 "the extension files of pg-standby as they were" restore_extension_control || { PRE_ERR="cannot restore the control file of plpgsql on pg-standby"; return 1; }
  core_precondition
}
lab_precondition() {
  # quiet: the check must not leave this name in pg_stat_statements or the server log. A planned incident (lib-core.sh)
  # is there to happen beside Acme's load, and its record is no evidence
  [ -n "${PLANNED_RESULTS:-}" ] || [ "$(psql_quiet -d postgres -c "SELECT count(*) FROM pg_database WHERE datname = 'orders_prod'")" = 0 ] || { PRE_ERR="database orders_prod of lab/acme exists (or pg-primary does not answer): remove it with mise run lab:acme:down"; return 1; }
  wait_until 120 "subscription $SUBSCRIPTION enabled on pg-subscriber" subscription_enabled || { PRE_ERR="pg-subscriber is down or has no enabled subscription $SUBSCRIPTION (missing: its init gave up waiting for the primary, recover with mise run lab:down, then lab:up; disabled: a scenario revert failed, ALTER SUBSCRIPTION $SUBSCRIPTION ENABLE)"; return 1; }
  wait_until 120 "replication streaming" is_streaming || { PRE_ERR="replication not streaming"; return 1; }
  wait_until 120 "logical replication streaming" logical_streaming || { PRE_ERR="logical replication not streaming"; return 1; }
  wait_until 120 "app tables in sync" app_in_sync || { PRE_ERR="app tables differ between publisher and subscriber"; return 1; }
  backup_service_running || { PRE_ERR="the pgbackrest-backup service is not running (a killed scenario can leave it stopped: docker compose -p $PROJECT start $BACKUP_SVC)"; return 1; }
  wait_until 300 "a pgBackRest backup in the repository" backup_exists || { PRE_ERR="no completed pgBackRest backup (is the pgbackrest-backup service running?)"; return 1; }
}

# a scenario must not crash a PostgreSQL server: its postmaster logs this line
# when a child dies abnormally (an orphan killed by a revert, for example);
# the scenario that causes one sets CRASH_RESTARTS_EXPECTED
lab_final_checks() {
  local crash
  if crash=$(vl "_time:>$T_START _time:<=$T_END service.name:=postgresql _msg:=\"all server processes terminated; reinitializing\" | stats count() n" | jq -r '.n // 0'); then
    CRASH_RESTARTS=$crash
    if [ "$crash" != "${CRASH_RESTARTS_EXPECTED:-0}" ]; then FAILS+=("PostgreSQL crash restart logged $crash time(s) during the run, expected ${CRASH_RESTARTS_EXPECTED:-0}"); fi
  else
    FAILS+=("crash restart query against VictoriaLogs failed")
  fi
}
