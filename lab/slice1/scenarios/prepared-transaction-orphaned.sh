#!/usr/bin/env bash
# Scenario prepared-transaction-orphaned: a client prepares a transaction on the primary (PREPARE TRANSACTION, the first half of a two-phase commit) and goes away without COMMIT PREPARED; expect PostgresSnapshotHeldTooLong for pg-primary. The transaction belongs to no session: it is in pg_prepared_xacts and not in pg_stat_activity, so ending sessions does not help, and it survives a restart (PostgreSQL 19 docs, PREPARE TRANSACTION). after_detect proves that it is the only thing over the limit. The lab runs with max_prepared_transactions 2 for this scenario (compose.yaml; the default 0 refuses PREPARE TRANSACTION). Revert: ROLLBACK PREPARED from the same database (rollback_orphan in lib.sh; the pre-flight of every scenario runs it too, for a run that died).
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("PostgresSnapshotHeldTooLong:pg-primary")
GID=$ORPHAN_GID
orphans() { psql_p -c "SELECT count(*) FROM pg_prepared_xacts WHERE gid = '$GID'"; }
inject() {
  LIMIT=$(vm_query 'obenhub.postgresql.snapshot_age.limit')
  [[ $LIMIT =~ ^[0-9]+$ ]] || { log "refusing: the lab's snapshot limit is not in VictoriaMetrics ('$LIMIT')"; return 1; }
  # pg_current_xact_id() gives the transaction an xid, as a write does, and no table is touched
  psql_p -c "BEGIN" -c "SELECT pg_current_xact_id()" -c "PREPARE TRANSACTION '$GID'" >/dev/null || return 1
  [ "$(orphans)" = 1 ]
}
after_detect() {
  local j
  j=$(psql_p -c "SELECT json_build_object(
    'prepared_age_seconds', (SELECT extract(epoch FROM clock_timestamp() - prepared)::int FROM pg_prepared_xacts WHERE gid = '$GID'),
    'other_prepared', (SELECT count(*) FROM pg_prepared_xacts WHERE gid <> '$GID'),
    'oldest_client_transaction_seconds', (SELECT coalesce(max(extract(epoch FROM clock_timestamp() - xact_start)), 0)::int FROM pg_stat_activity
      WHERE backend_type = 'client backend' AND pid <> pg_backend_pid() AND (backend_xmin IS NOT NULL OR backend_xid IS NOT NULL)))") || return 1
  EXTRA_JSON=$(jq -c --argjson l "$LIMIT" '. + {limit_seconds: $l}' <<<"$j") || return 1
  log "extra: $EXTRA_JSON"
  jq -e '.prepared_age_seconds > .limit_seconds and .other_prepared == 0 and .oldest_client_transaction_seconds < .limit_seconds' <<<"$EXTRA_JSON" >/dev/null \
    || FAILS+=("the orphan is not the only transaction over the limit: $EXTRA_JSON")
}
revert() { rollback_orphan; }
run_scenario prepared-transaction-orphaned
