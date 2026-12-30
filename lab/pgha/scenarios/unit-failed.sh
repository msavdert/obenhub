#!/usr/bin/env bash
# Scenario unit-failed: on one replica, a transient unit of its own (obenhub-unitfault) runs `false` and systemd starts it again every 5 s, a crash loop that reads "activating" and counts restarts (HostUnitFailed, packs/host/rules.yml; the unit is in the list of the node's systemd receiver, lab/pgha/files/otelcol.yaml.tmpl, and has no series while it does not exist). The start limit of 200 in an hour ends a loop whose run died after about 17 minutes; CollectMode=inactive-or-failed then unloads it, so that the alert of a dead run ends by itself and the next scenario finds the lab quiet. Nothing of patroni or etcd is touched, and both are checked to be active afterwards. Detection takes a few minutes; the alert ends about 10 minutes after the last restart (10.6 on that VM), which is why RESOLVE_TIMEOUT and SETTLE_TIMEOUT are longer here. Expect HostUnitFailed for that node and nothing else. The unit and rule were tried on a scratch Debian 13 VM (2026-12-29); the scenario passed on pgha (2026-12-30 UTC, d4086b4).
# shellcheck disable=SC1091,SC2034,SC2016
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

UNIT=obenhub-unitfault
DETECT_TIMEOUT=900
SETTLE_TIMEOUT=900
RESOLVE_TIMEOUT=900
EXPECT=()
VICTIM=""
LEADER=""
EXTRA_JSON=null

restarts() { rn "$1" systemctl show -p NRestarts --value "$UNIT.service"; }
series() { vm_query "count(systemd.unit.state{service.instance.id=\"$VICTIM\", systemd.unit.name=\"$1\"})"; }
stored() { [ -n "$(series "$UNIT.service")" ]; }
stop_node() { rn "$1" sh -c "systemctl stop $UNIT.service 2>/dev/null; systemctl reset-failed $UNIT.service 2>/dev/null; ! systemctl is-active --quiet $UNIT.service"; }
clear_residue() { local n rc=0; for n in "${NODES[@]}"; do stop_node "$n" || rc=1; done; return $rc; }
looping() { local n; n=$(restarts "$VICTIM") && [[ $n =~ ^[0-9]+$ ]] && [ "$n" -ge 3 ]; }

inject() {
  clear_residue || { log "refusing: could not clear a leftover $UNIT unit"; return 1; }
  LEADER=$(leader_name)
  VICTIM=$(first_replica)
  [ -n "$LEADER" ] && [ -n "$VICTIM" ] || return 1
  [ -n "$(series patroni.service)" ] || { log "refusing: the store has no systemd.unit.state of patroni.service on $VICTIM (systemd receiver missing in its Collector?)"; return 1; }
  TL_BEFORE=$(timeline)
  EXPECT=("HostUnitFailed:$VICTIM")
  log "starting $UNIT on $VICTIM: a process that exits at once, restarted every 5 s"
  rn "$VICTIM" systemd-run --quiet --unit="$UNIT" -p CollectMode=inactive-or-failed -p Restart=on-failure -p RestartSec=5 \
    -p StartLimitIntervalSec=3600 -p StartLimitBurst=200 /bin/false || return 1
  wait_until 60 "$UNIT on $VICTIM restarted 3 times" looping || return 1
  wait_until 120 "the store has the state of $UNIT on $VICTIM" stored || return 1
}
after_detect() {
  local n leader tl u
  n=$(restarts "$VICTIM")
  leader=$(leader_name)
  tl=$(timeline)
  EXTRA_JSON=$(jq -n -c --arg v "$VICTIM" --arg l "$LEADER" --arg n "$n" '{victim: $v, leader: $l, restarts_at_detect: ($n|tonumber? // null)}')
  [ "$leader" = "$LEADER" ] && [ "$tl" = "$TL_BEFORE" ] || { FAILS+=("leader or timeline changed: $LEADER/$TL_BEFORE to $leader/$tl"); return 1; }
  for u in patroni etcd; do rn "$VICTIM" systemctl is-active --quiet "$u" || { FAILS+=("$u not active on $VICTIM"); return 1; }; done
  [ "$(psql_n "$VICTIM" -c 'SELECT 1')" = 1 ] || { FAILS+=("PostgreSQL on $VICTIM not answering"); return 1; }
  log "leader still $leader; $UNIT restarted $n times; patroni and etcd active"
}
revert() {
  [ -n "$VICTIM" ] || return 0
  wait_until 60 "$UNIT stopped on $VICTIM" stop_node "$VICTIM" || return 1
  wait_until 120 "cluster healthy" cluster_healthy
}
run_scenario unit-failed
