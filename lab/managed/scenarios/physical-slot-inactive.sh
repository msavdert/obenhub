#!/usr/bin/env bash
# Scenario physical-slot-inactive (managed lab, port of lab/slice1/scenarios/physical-slot-inactive.sh): create a physical replication slot that nothing consumes (WAL reserved at creation); expect PostgresPhysicalSlotInactive for pg-1. The deploy/compose backend carries the pack's production limit (no lab override): inactive over 900 s, held 1 minute, so DETECT_TIMEOUT is 1500 s (derived, not measured here). The slot retains almost nothing.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=("PostgresPhysicalSlotInactive:$INSTANCE")
DETECT_TIMEOUT=1500
# Where the scenario's slot is the only one of the service (Aiven on
# 2026-12-01), dropping it in revert makes the slot series vanish, and
# PostgresSeriesVanished fired for them until its 1 h lookback had passed. Since
# 2026-12-29 the rule is silent while postgresql.replication_slot.count is 0; the
# allowance and the wait stay until a run on this lab has shown that.
ALLOW=("PostgresSeriesVanished:$INSTANCE")
SETTLE_TIMEOUT=4200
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
# ALLOW is per alert name and instance, so it would also let through a vanished
# series that is not a slot series. vmalert writes its alerts to VictoriaMetrics
# as ALERTS series with the vanished metric's name in the metric label: none
# may exist for this scenario's window outside postgresql.replication_slot.*.
extra_checks() {
  local t0 w other slots delivered
  t0=$(epoch "$T_START"); w=$(($(date +%s) - ${t0%.*} + 60))
  if ! other=$(vm_query "count(last_over_time(ALERTS{alertname=\"PostgresSeriesVanished\",\"service.instance.id\"=\"$INSTANCE\",metric!~\"postgresql[.]replication_slot[.].+\"}[${w}s]))"); then
    FAILS+=("PostgresSeriesVanished scope: VictoriaMetrics query failed"); return 0
  fi
  # An empty answer above proves nothing when the query matches no ALERTS
  # series at all: when Alertmanager delivered the alert in this scenario, the
  # same query for the slot series must find some.
  if ! slots=$(vm_query "count(last_over_time(ALERTS{alertname=\"PostgresSeriesVanished\",\"service.instance.id\"=\"$INSTANCE\",metric=~\"postgresql[.]replication_slot[.].+\"}[${w}s]))"); then
    FAILS+=("PostgresSeriesVanished scope: VictoriaMetrics query failed"); return 0
  fi
  extra_set series_vanished_slot_series "${slots:-0}"
  if ! delivered=$(last_record firing PostgresSeriesVanished "$INSTANCE" "$T_START"); then
    FAILS+=("PostgresSeriesVanished scope: VictoriaLogs query failed"); return 0
  fi
  if [ -n "$delivered" ] && [ "${slots:-0}" = 0 ]; then
    FAILS+=("PostgresSeriesVanished was delivered at $delivered but no ALERTS series of a replication slot metric exists: the scope check cannot tell what vanished")
  fi
  [ -z "$other" ] || FAILS+=("PostgresSeriesVanished was pending or firing for $other series that are not replication slot series")
}
run_scenario physical-slot-inactive
