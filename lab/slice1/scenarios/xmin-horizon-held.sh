#!/usr/bin/env bash
# Scenario xmin-horizon-held: the primary's xmin horizon is held by its standby. hot_standby_feedback is switched on for the run on pg-standby (ALTER SYSTEM and reload there; the lab runs with the default, off), a repeatable-read transaction stays open in a long query on pg-standby, and the standby reports its oldest xmin to the primary, where the physical slot standby1 keeps it (PostgreSQL docs, hot_standby_feedback and pg_replication_slots.xmin; with a slot the walsender's own backend_xmin stays NULL, seen on PostgreSQL 19.0 on 2026-12-17). Then transaction ids are consumed on the primary until the slot's xmin is older than the lab's limit (obenhub.postgresql.xmin_horizon_age.limit, 10 million, read from VictoriaMetrics).
# Expect PostgresXminHorizonHeld for pg-primary (5 minutes over the limit) and PostgresSnapshotHeldTooLong for pg-standby, where the cause is. The primary has no old client snapshot, which is what the first alert is for: its highest snapshot age during the fault is recorded and must stay under the snapshot limit (the rule is silent above it). PostgresXminHorizonHeld stays silent for pg-standby, whose own horizon is as old, because the snapshot alert explains it there.
# Consuming transaction ids: a DO block that assigns an id and commits, in batches of BATCH with synchronous_commit off; each is one commit record of about 47 bytes and no table is written (measured on a throwaway PostgreSQL 19.0 pair, 2026-12-17: 1 million in 5.8 s, 45 MB of WAL). 10 million write about 450 MB, so between two batches the scenario waits until the archiver, the standby's replay and the logical slot have caught up, each under half of what its alert allows.
# Revert: end the session, reset the parameter and reload, wait until the slot holds no xmin and the primary's horizon is young again. It is idempotent, and inject starts with the same cleanup for a run that died without it.
# The parameter must not be set on the server's command line, which overrides ALTER SYSTEM: inject refuses then (a lab started before compose.yaml dropped `-c hot_standby_feedback=off` needs mise run lab:up).
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("PostgresXminHorizonHeld:pg-primary" "PostgresSnapshotHeldTooLong:pg-standby")
APPNAME=slice1-xmin-horizon
SLOT=standby1
BATCH=500000
BURN_TIMEOUT=300
TOUCHED="" BURN_JSON=null
EXTRA_JSON=null

# slot_holds_session: the slot's xmin is the one the held session reports
hold_xmin() { psql_s -c "SELECT backend_xmin FROM pg_stat_activity WHERE application_name = '$APPNAME'"; }
slot_xmin() { psql_p -c "SELECT xmin FROM pg_replication_slots WHERE slot_name = '$SLOT'"; }
slot_holds_session() { local h; h=$(hold_xmin) && [ -n "$h" ] && [ "$(slot_xmin)" = "$h" ]; }
slot_xmin_age() { psql_p -c "SELECT coalesce(age(xmin), 0) FROM pg_replication_slots WHERE slot_name = '$SLOT'"; }
slot_holds_nothing() { [ "$(psql_p -c "SELECT xmin IS NULL FROM pg_replication_slots WHERE slot_name = '$SLOT'")" = t ]; }
# who holds the primary's horizon, as ages in transactions: the parts of xmin_horizon_age in packs/postgresql/queries.yaml
holders() {
  psql_p -c "SELECT json_build_object(
    'physical_slot_xmin', (SELECT age(xmin) FROM pg_replication_slots WHERE slot_name = '$SLOT'),
    'logical_slot_catalog_xmin', (SELECT age(catalog_xmin) FROM pg_replication_slots WHERE slot_name = '$SUBSCRIPTION'),
    'walsender_backend_xmin', (SELECT max(age(backend_xmin)) FROM pg_stat_replication),
    'client_sessions', (SELECT coalesce(max(greatest(age(backend_xmin), age(backend_xid))), 0) FROM pg_stat_activity WHERE backend_type = 'client backend' AND pid <> pg_backend_pid()),
    'prepared_transactions', (SELECT coalesce(max(age(transaction)), 0) FROM pg_prepared_xacts))"
}
# oldest of all of them; young = under a tenth of the limit
horizon_age() { holders | jq -e '[.[] | select(. != null)] | max // 0'; }
horizon_young() { local a; a=$(horizon_age) && [ "$a" -lt $((LIMIT / 10)) ]; }
# the WAL of the last batch is archived, replayed and confirmed by the subscriber up to half of the labs' limits
# (archive_ready_files 8, replay_backlog 16 MiB, logical_slot_unconfirmed_wal 128 MiB)
wal_consumers_caught_up() {
  [ "$(psql_p -c "SELECT (SELECT count(*) FROM pg_ls_archive_statusdir() WHERE name LIKE '%.ready') <= 4
    AND (SELECT pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn) FROM pg_stat_replication WHERE application_name <> '$SUBSCRIPTION') < 8388608
    AND (SELECT pg_wal_lsn_diff(pg_current_wal_lsn(), confirmed_flush_lsn) FROM pg_replication_slots WHERE slot_name = '$SUBSCRIPTION') < 67108864")" = t ]
}
end_session() { psql_s -c "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE application_name = '$APPNAME'" >/dev/null; }
feedback_reset() { psql_s -c "ALTER SYSTEM RESET hot_standby_feedback" -c "SELECT pg_reload_conf()" >/dev/null; }
feedback_is() { [ "$(psql_s -c "SELECT setting FROM pg_settings WHERE name = 'hot_standby_feedback'")" = "$1" ]; }

# burn: batches until the slot's xmin is 5 % over the limit. Each batch takes BATCH ids, so a held xmin
# ages by at least that; when it ages by less than half of it after a batch, the hold is gone (the
# session ended or the feedback moved on) and burning on would only age the cluster: stop and fail.
burn() {
  local t0 n=0 lsn0 age prev=""
  t0=$(date +%s.%N)
  lsn0=$(psql_p -c "SELECT pg_current_wal_lsn()") || return 1
  while :; do
    age=$(slot_xmin_age) && [[ $age =~ ^[0-9]+$ ]] || return 1
    if [ -n "$prev" ] && [ "$age" -lt $((prev + BATCH / 2)) ]; then
      FAILS+=("xmin of slot $SLOT did not grow with batch $n ($prev to $age transactions): the hold is gone")
      return 1
    fi
    prev=$age
    [ "$age" -lt $((LIMIT + LIMIT / 20)) ] || break
    if awk -v a="$t0" -v b="$(date +%s.%N)" -v m="$BURN_TIMEOUT" 'BEGIN{exit !(b - a > m)}'; then log "only $age transactions after ${BURN_TIMEOUT}s"; return 1; fi
    psql_p -c "SET synchronous_commit = off" -c "DO \$\$ BEGIN FOR i IN 1..$BATCH LOOP PERFORM pg_current_xact_id(); COMMIT; END LOOP; END \$\$" >/dev/null || return 1
    n=$((n + 1))
    wait_until 120 "archiver, replay and logical slot caught up" wal_consumers_caught_up || return 1
  done
  BURN_JSON=$(jq -n -c --argjson n "$((n * BATCH))" --arg s "$(awk -v a="$t0" -v b="$(date +%s.%N)" 'BEGIN{printf "%.1f", b - a}')" \
    --argjson w "$(psql_p -c "SELECT pg_wal_lsn_diff(pg_current_wal_lsn(), '$lsn0')::bigint")" '{transactions: $n, seconds: ($s|tonumber), wal_bytes: $w}') || return 1
  log "consumed transaction ids: $BURN_JSON; xmin of slot $SLOT is $age transactions old"
}

inject() {
  local src
  LIMIT=$(vm_query 'obenhub.postgresql.xmin_horizon_age.limit')
  SNAP_LIMIT=$(vm_query 'obenhub.postgresql.snapshot_age.limit')
  [[ $LIMIT =~ ^[0-9]+$ && $SNAP_LIMIT =~ ^[0-9]+$ ]] || { log "refusing: the lab's limits are not in VictoriaMetrics (xmin '$LIMIT', snapshot '$SNAP_LIMIT')"; return 1; }
  src=$(psql_s -c "SELECT source FROM pg_settings WHERE name = 'hot_standby_feedback'") || return 1
  [ "$src" != "command line" ] || { log "refusing: hot_standby_feedback is set on pg-standby's command line, which overrides ALTER SYSTEM (recreate the lab's containers: mise run lab:up)"; return 1; }
  TOUCHED=1
  # left by a run that died without its trap
  end_session && feedback_reset || return 1
  wait_until 60 "slot $SLOT holds no xmin and the primary's horizon is young" eval 'slot_holds_nothing && horizon_young' || { log "refusing: something holds the primary's horizon already: $(holders)"; return 1; }
  psql_s -c "ALTER SYSTEM SET hot_standby_feedback = on" -c "SELECT pg_reload_conf()" >/dev/null || return 1
  wait_until 30 "hot_standby_feedback on" feedback_is on || return 1
  # SELECT 1 takes the snapshot of the whole transaction and locks no relation, so no replayed lock conflicts with it
  docker exec -d -e PGAPPNAME="$APPNAME" "$STANDBY" timeout 2400 psql -U postgres -X \
    -c "BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT 1; SELECT pg_sleep(2400);" || return 1
  wait_until 60 "the standby's snapshot holds the xmin of slot $SLOT" slot_holds_session || return 1
  HOLD_T=$(date +%s)
  log "slot $SLOT holds xmin $(slot_xmin) for the session on pg-standby"
  burn
}
after_detect() {
  local h hx snap
  h=$(holders) && hx=$(hold_xmin) || return 1
  snap=$(vm_query "max(max_over_time(postgresql.snapshot.oldest_age{service.instance.id=\"pg-primary\"}[$(($(date +%s) - HOLD_T))s]))")
  EXTRA_JSON=$(jq -n -c --argjson l "$LIMIT" --argjson sl "$SNAP_LIMIT" --argjson b "$BURN_JSON" --argjson h "$h" --arg hx "$hx" --arg sx "$(slot_xmin)" --arg snap "$snap" \
    '{limit_transactions: $l, snapshot_limit_seconds: $sl, consumed: $b, holder_ages_at_detect: $h, standby_session_xmin: $hx, slot_xmin: $sx,
      primary_highest_snapshot_age_seconds: ($snap|if . == "" then null else tonumber end)}') || return 1
  log "extra: $EXTRA_JSON"
  [ -n "$hx" ] && slot_holds_session || FAILS+=("the xmin of slot $SLOT is not the standby session's")
  jq -e '.limit_transactions as $l | .holder_ages_at_detect | .physical_slot_xmin > $l and ([.logical_slot_catalog_xmin, .walsender_backend_xmin, .client_sessions, .prepared_transactions] | map(. // 0) | max) < $l' <<<"$EXTRA_JSON" >/dev/null \
    || FAILS+=("slot $SLOT is not the only holder over the limit: $h")
  jq -e '.primary_highest_snapshot_age_seconds != null and .primary_highest_snapshot_age_seconds < .snapshot_limit_seconds' <<<"$EXTRA_JSON" >/dev/null \
    || FAILS+=("highest snapshot age on pg-primary is '$snap' s, expected under $SNAP_LIMIT")
}
revert() {
  local rc=0
  [ -n "$TOUCHED" ] || return 0
  end_session || rc=1
  feedback_reset || rc=1
  wait_until 60 "hot_standby_feedback off" feedback_is off || rc=1
  wait_until 180 "slot $SLOT holds no xmin" slot_holds_nothing || rc=1
  wait_until 180 "the primary's horizon is young" horizon_young || rc=1
  return "$rc"
}
run_scenario xmin-horizon-held
