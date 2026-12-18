#!/usr/bin/env bash
# Scenario control (ADB lab, port of lab/managed/scenarios/control.sh): no fault, CONTROL_SECONDS (600) seconds of light load from one ADMIN session: a PL/SQL loop of small inserts with a commit and a one second sleep into ADMIN.OBENHUB_LAB_LOAD, which the scenario creates and drops (refused when a table of that name exists). Pass = no alert but Watchdog and a synthetic alert delivered as firing and resolved (the Alertmanager sink is alive). The log checks of the VM labs do not apply: no alert log reaches the backend of a managed service.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EXPECT=()
ALLOW=(ObenhubSinkProbe:)
SECONDS_LOAD=${CONTROL_SECONDS:-600}
TBL=OBENHUB_LAB_LOAD
TRIED=""
inject() {
  local rc
  sink_probe_start
  TRIED=1
  create_scratch "$TBL" 'id NUMBER GENERATED ALWAYS AS IDENTITY, created TIMESTAMP DEFAULT SYSTIMESTAMP, pad VARCHAR2(100)'
  rc=$?
  [ "$rc" != 2 ] || { TRIED=""; FAILS+=("ADMIN.$TBL already exists: the run never touches what it did not create"); return 1; }
  [ "$rc" = 0 ] || { FAILS+=("creating ADMIN.$TBL failed"); return 1; }
  extra_set load_seconds "$SECONDS_LOAD"
  log "load for ${SECONDS_LOAD}s"
  # in the background and waited for: bash runs a signal trap only when the foreground command returns
  bg_sql $((SECONDS_LOAD + 300)) <<SQL
exec dbms_application_info.set_module('obenhub-lab', 'load')
BEGIN
  FOR i IN 1..$SECONDS_LOAD LOOP
    INSERT INTO ADMIN.$TBL (pad) VALUES (RPAD('x', 100, 'x'));
    INSERT INTO ADMIN.$TBL (pad) VALUES (RPAD('y', 100, 'y'));
    COMMIT;
    dbms_session.sleep(1);
  END LOOP;
END;
/
SQL
  wait "${BG_PIDS[0]}"
}
revert() {
  bg_kill
  [ -z "$TRIED" ] || drop_scratch "$TBL" || { FAILS+=("dropping ADMIN.$TBL failed: the table is left in the database"); return 1; }
}
# backup_missing_state: what vmalert says about the silenced OracleBackupMissing of this target
# (run.sh) at the end of the run: "firing" once the Collector is 30 minutes old, "pending" before,
# "inactive" if the rule stopped matching. Recorded, not asserted: a targeted control run is shorter.
backup_missing_state() {
  curl -fsS "$VMALERT/api/v1/alerts" \
    | jq -c --arg i "${CLUSTER:-adb}" '[.data.alerts[] | select(.labels.alertname == "OracleBackupMissing" and ((.labels["obenhub.cluster.name"] // .labels.obenhub_cluster_name) == $i)) | .state] | if length == 0 then "inactive" else .[0] end'
}
extra_checks() {
  local state
  state=$(backup_missing_state) || state=
  extra_set backup_missing_state "${state:-null}"
  sink_probe_check
}
run_scenario control
