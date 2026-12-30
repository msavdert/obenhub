#!/usr/bin/env bash
# Scenario network-errors: on one replica, an interface of its own that counts errors: an ipip tunnel enobfault0 (the name is chosen so that HostNetworkErrors' device filter takes it) whose outer address 192.0.2.1 (documentation range) has an unreachable route, pinged ten times a second. Every packet is one transmit error and none is sent (tried on a scratch Debian 13 VM, 2026-12-29: 200 pings, 200 errors, 0 packets; a veth pair with netem corrupt counted none). eth0 and the cluster's traffic are not touched, so this proves the signal and not an outage. All of it is one transient unit (obenhub-nicfault) whose ExecStopPost deletes the interface and the route, and unloads ipip if the run loaded it, also after RuntimeMaxSec=5400 of a run that died (it must exceed the inject wait plus DETECT_TIMEOUT). Inject refuses when the interface or a route to either address exists. HostNetworkErrors needs 1 hour of "for", so detection takes about 63 minutes; for that reason it is in long.txt and not in the suite. HostNetworkErrorsPersistent fires for the same fault earlier (about 35 minutes by the model, not yet run) and reads the last hour, so it ends only about an hour after the revert: RESOLVE_TIMEOUT allows for that. Expect both for that node, transmit, and nothing else. The unit was tried on a scratch Debian 13 VM (2026-12-29); the scenario passed on pgha (2026-12-30 UTC, d4086b4).
# shellcheck disable=SC1091,SC2034,SC2016
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

UNIT=obenhub-nicfault
DEV=enobfault0
OUTER=192.0.2.1
LOCAL=198.51.100.1
PEER=198.51.100.2
DETECT_TIMEOUT=4500
RESOLVE_TIMEOUT=4500
EXPECT=()
VICTIM=""
LEADER=""
EXTRA_JSON=null

stop_node() { rn "$1" sh -c "systemctl stop $UNIT 2>/dev/null; systemctl reset-failed $UNIT 2>/dev/null; ! systemctl is-active --quiet $UNIT && ! ip link show $DEV >/dev/null 2>&1"; }
clear_residue() { local n rc=0; for n in "${NODES[@]}"; do stop_node "$n" || rc=1; done; return $rc; }
# neither the interface nor a route of its own for the two addresses
unused() { rn "$1" sh -c "! ip link show $DEV >/dev/null 2>&1 && [ -z \"\$(ip route show $OUTER/32)\$(ip route show $PEER/32)\" ]"; }
errors_counted() {
  local v
  v=$(vm_query "sum(increase(system.network.errors{service.instance.id=\"$VICTIM\",device=\"$DEV\",direction=\"transmit\"}[1m]))") || return 1
  [ -n "$v" ] && awk -v v="$v" 'BEGIN{exit !(v > 100)}'
}

inject() {
  local unload=true
  clear_residue || { log "refusing: could not clear a leftover $UNIT unit or interface"; return 1; }
  LEADER=$(leader_name)
  VICTIM=$(first_replica)
  [ -n "$LEADER" ] && [ -n "$VICTIM" ] || return 1
  unused "$VICTIM" || { log "refusing: $DEV or a route to $OUTER or $PEER exists on $VICTIM"; return 1; }
  # a module that was loaded before the run stays
  if rn "$VICTIM" test -d /sys/module/ipip; then unload=false; fi
  TL_BEFORE=$(timeline)
  log "starting $UNIT on $VICTIM: $DEV counts a transmit error for each of ten pings a second"
  EXPECT=("HostNetworkErrorsPersistent:$VICTIM" "HostNetworkErrors:$VICTIM")
  rn "$VICTIM" systemd-run --quiet --collect --unit="$UNIT" -p RuntimeMaxSec=5400 \
    -p "ExecStopPost=/bin/sh -c 'ip link del $DEV; ip route del unreachable $OUTER/32; if $unload; then modprobe -r ipip; fi; true'" \
    bash -ec 'ip link add "$1" type ipip remote "$2"
      ip addr add "$3" peer "$4/32" dev "$1"
      ip link set "$1" up
      ip route add unreachable "$2/32"
      exec ping -q -n -i 0.1 "$4"' sh "$DEV" "$OUTER" "$LOCAL" "$PEER" || return 1
  wait_until 180 "the store has errors of $DEV on $VICTIM" errors_counted || return 1
}
after_detect() {
  local leader tl devices recurring
  leader=$(leader_name)
  tl=$(timeline)
  devices=$(curl -fsS "$VM/api/v1/query" --data-urlencode "query=last_over_time(ALERTS{alertname=\"HostNetworkErrors\",alertstate=\"firing\",service.instance.id=\"$VICTIM\"}[2m])" |
    jq -r '[.data.result[].metric | .device + ":" + .direction] | sort | join(" ")') || devices=unknown
  recurring=$(curl -fsS "$VM/api/v1/query" --data-urlencode "query=last_over_time(ALERTS{alertname=\"HostNetworkErrorsPersistent\",alertstate=\"firing\",service.instance.id=\"$VICTIM\"}[2m])" |
    jq -r '[.data.result[].metric | .device + ":" + .direction] | sort | join(" ")') || recurring=unknown
  EXTRA_JSON=$(jq -n -c --arg v "$VICTIM" --arg l "$LEADER" --arg d "$devices" --arg r "$recurring" '{victim: $v, leader: $l, firing: $d, persistent_firing: $r}')
  [ "$recurring" = "$DEV:transmit" ] || { FAILS+=("HostNetworkErrorsPersistent firing for '$recurring', not $DEV:transmit"); return 1; }
  [ "$devices" = "$DEV:transmit" ] || { FAILS+=("HostNetworkErrors firing for '$devices', not $DEV:transmit"); return 1; }
  [ "$leader" = "$LEADER" ] && [ "$tl" = "$TL_BEFORE" ] || { FAILS+=("leader or timeline changed: $LEADER/$TL_BEFORE to $leader/$tl"); return 1; }
  [ "$(psql_n "$VICTIM" -c 'SELECT 1')" = 1 ] || { FAILS+=("PostgreSQL on $VICTIM not answering"); return 1; }
  log "leader still $leader; firing: $devices"
}
revert() {
  [ -n "$VICTIM" ] || return 0
  wait_until 60 "$DEV removed on $VICTIM" stop_node "$VICTIM" || return 1
  unused "$VICTIM" || { log "$DEV or its routes left on $VICTIM"; return 1; }
  wait_until 120 "cluster healthy" cluster_healthy
}
run_scenario network-errors
