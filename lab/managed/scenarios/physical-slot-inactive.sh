#!/usr/bin/env bash
# Scenario physical-slot-inactive (managed lab, port of lab/slice1/scenarios/physical-slot-inactive.sh): create a physical replication slot that nothing consumes (WAL reserved at creation); expect PostgresPhysicalSlotInactive for pg-1. The deploy/compose backend carries the pack's production limit (no lab override): inactive over 900 s, held 1 minute, so DETECT_TIMEOUT is 1500 s (derived, not measured here). The slot retains almost nothing.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("PostgresPhysicalSlotInactive:$INSTANCE")
DETECT_TIMEOUT=1500
SLOT=obenhub_spare
inject() {
  local since
  psql_p -c "SELECT pg_drop_replication_slot(slot_name) FROM pg_replication_slots WHERE slot_name = '$SLOT'" >/dev/null || return 1
  psql_p -c "SELECT slot_name FROM pg_create_physical_replication_slot('$SLOT', true)" >/dev/null || return 1
  since=$(psql_p -c "SELECT coalesce(inactive_since::text, 'NULL') FROM pg_replication_slots WHERE slot_name = '$SLOT'") || return 1
  log "inactive_since right after creation: $since"
  extra_set inactive_since_at_creation "$(jq -n -c --arg s "$since" '$s')"
}
revert() { psql_p -c "SELECT pg_drop_replication_slot(slot_name) FROM pg_replication_slots WHERE slot_name = '$SLOT'" >/dev/null; }
run_scenario physical-slot-inactive
