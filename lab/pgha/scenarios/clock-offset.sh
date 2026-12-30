#!/usr/bin/env bash
# Scenario clock-offset: on one replica, the node's chronyd is stopped and a second chronyd answers on its command port (127.0.0.1:323, where the Collector asks) with a clock it believes to be 0.5 s wrong: its only time source is a few lines of Python on the same node that answer NTP with the node's own time plus 0.5 s. No clock is changed: the second chronyd runs with -x (no control of the system clock), as the user _chrony, with no capability but the one to bind port 323, so this proves the signal and not an outage. Both are one transient unit (obenhub-clockfault) whose ExecStopPost starts chrony again, also after RuntimeMaxSec=1800 of a run that died (it must exceed the inject wait plus DETECT_TIMEOUT). Revert stops the unit and fails when chrony does not come back synchronised within 0.1 s of its time servers: a clock moved by the run would show there. HostClockOffset needs a correction above 100 ms for 10 minutes, so detection takes about 11 minutes; expect it for that node and nothing else (HostClockUnsynchronised needs 30 minutes). The node's Collector needs the chrony receiver (lab/pgha/files/otelcol.yaml.tmpl). The unit was tried on a scratch Debian 13 VM (2026-12-29); the scenario passed on pgha (2026-12-30 UTC, d4086b4).
# shellcheck disable=SC1091,SC2034,SC2016
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

UNIT=obenhub-clockfault
CONF=/etc/chrony/obenhub-clockfault.conf
STUB=/run/obenhub-ntpstub.py
FAKE_OFFSET=0.5
DETECT_TIMEOUT=1200
EXPECT=()
VICTIM=""
LEADER=""
EXTRA_JSON=null

# answers NTP on 127.0.0.1:PORT with this host's time shifted by OFFSET seconds; reads the clock, never sets it
STUB_PY='import socket, struct, sys, time
def stamp(t):
    t += 2208988800
    return struct.pack("!II", int(t), int((t % 1) * 2**32))
port, offset = int(sys.argv[1]), float(sys.argv[2])
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(("127.0.0.1", port))
while True:
    data, peer = s.recvfrom(1024)
    if len(data) < 48:
        continue
    now = time.time() + offset
    head = struct.pack("!BBbbII4s", (data[0] & 0x38) | 4, 1, data[2], -20, 0, 16, b"TEST")
    s.sendto(head + stamp(now - 1) + data[40:48] + stamp(now) + stamp(time.time() + offset), peer)'
CHRONY_CONF='server 127.0.0.1 port 11123 minpoll 0 maxpoll 0
port 0
cmdport 323
bindcmdaddress 127.0.0.1
bindcmdaddress /
pidfile /run/chrony/obenhub-clockfault.pid'

# seconds chronyd says the system clock is away from its sources (absolute), and its leap status
tracking() { rn "$1" timeout 5 chronyc -n tracking | awk -F' *: *' '$1 == "System time" {split($2, a, " "); s = a[1]} $1 == "Leap status" {l = $2} END {if (s == "" || l == "") exit 1; print s, l}'; }
near() { local t s l; t=$(tracking "$1") || return 1; read -r s l <<<"$t"; [ "$l" = Normal ] && awk -v s="$s" 'BEGIN{exit !(s < 0.1)}'; }
fake_off() { local t s l; t=$(tracking "$VICTIM") || return 1; read -r s l <<<"$t"; [ "$l" = Normal ] && awk -v s="$s" 'BEGIN{exit !(s > 0.4 && s < 0.6)}'; }
stored() { vm_query "max(abs(ntp.time.correction{service.instance.id=\"$VICTIM\"}))"; }
stored_off() { local v; v=$(stored) || return 1; [ -n "$v" ] && awk -v v="$v" 'BEGIN{exit !(v > 0.4)}'; }

stop_node() { rn "$1" sh -c "systemctl stop $UNIT 2>/dev/null; systemctl reset-failed $UNIT 2>/dev/null; rm -f $CONF $STUB; ! systemctl is-active --quiet $UNIT"; }
clear_residue() { local n rc=0; for n in "${NODES[@]}"; do stop_node "$n" || rc=1; done; return $rc; }

inject() {
  clear_residue || { log "refusing: could not clear a leftover $UNIT unit"; return 1; }
  LEADER=$(leader_name)
  VICTIM=$(first_replica)
  [ -n "$LEADER" ] && [ -n "$VICTIM" ] || return 1
  rn "$VICTIM" systemctl is-active --quiet chrony || { log "refusing: chrony is not active on $VICTIM"; return 1; }
  near "$VICTIM" || { log "refusing: chronyd on $VICTIM is not synchronised within 0.1 s"; return 1; }
  [ -n "$(stored)" ] || { log "refusing: the store has no ntp.time.correction of $VICTIM (chrony receiver missing in its Collector?)"; return 1; }
  TL_BEFORE=$(timeline)
  log "stopping chrony on $VICTIM and starting a chronyd that believes the clock $FAKE_OFFSET s wrong, without control of the clock"
  EXPECT=("HostClockOffset:$VICTIM")
  printf '%s\n' "$STUB_PY" | rn_in "$VICTIM" tee "$STUB" >/dev/null || return 1
  printf '%s\n' "$CHRONY_CONF" | rn_in "$VICTIM" tee "$CONF" >/dev/null || return 1
  rn "$VICTIM" systemd-run --quiet --collect --unit="$UNIT" -p RuntimeMaxSec=1800 \
    -p "ExecStopPost=/bin/sh -c 'rm -f $CONF $STUB; systemctl start chrony'" \
    bash -ec 'systemctl stop chrony
      install -d -m 0750 -o _chrony -g _chrony /run/chrony
      setpriv --reuid=nobody --regid=nogroup --clear-groups --inh-caps=-all --bounding-set=-all python3 -I "$1" 11123 "$2" &
      exec setpriv --reuid=_chrony --regid=_chrony --clear-groups --inh-caps=-all,+net_bind_service --ambient-caps=+net_bind_service --bounding-set=-all,+net_bind_service /usr/sbin/chronyd -U -x -d -f "$3"' \
    sh "$STUB" "$FAKE_OFFSET" "$CONF" || return 1
  wait_until 60 "the second chronyd on $VICTIM says the clock is $FAKE_OFFSET s off" fake_off || return 1
  grep -q 'Disabled control of system clock' < <(rn "$VICTIM" journalctl -u "$UNIT" --no-pager) ||
    { log "the second chronyd did not say that it leaves the clock alone"; return 1; }
  wait_until 120 "the store has the offset of $VICTIM" stored_off || return 1
}
after_detect() {
  local offset leader tl
  offset=$(stored)
  leader=$(leader_name)
  tl=$(timeline)
  EXTRA_JSON=$(jq -n -c --arg v "$VICTIM" --arg l "$LEADER" --argjson o "${offset:-null}" '{victim: $v, leader: $l, stored_correction_s_at_detect: $o}')
  [ "$leader" = "$LEADER" ] && [ "$tl" = "$TL_BEFORE" ] || { FAILS+=("leader or timeline changed: $LEADER/$TL_BEFORE to $leader/$tl"); return 1; }
  [ "$(psql_n "$VICTIM" -c 'SELECT 1')" = 1 ] || { FAILS+=("PostgreSQL on $VICTIM not answering"); return 1; }
  log "leader still $leader; stored correction $offset s"
}
revert() {
  [ -n "$VICTIM" ] || return 0
  wait_until 60 "second chronyd stopped on $VICTIM" stop_node "$VICTIM" || return 1
  wait_until 180 "chrony on $VICTIM synchronised within 0.1 s again" near "$VICTIM" || return 1
  rn "$VICTIM" systemctl is-active --quiet chrony || return 1
  log "chrony on $VICTIM: $(tracking "$VICTIM")"
  wait_until 120 "cluster healthy" cluster_healthy
}
run_scenario clock-offset
