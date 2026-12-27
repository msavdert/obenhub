#!/usr/bin/env bash
# Scenario filesystem-growing: on one replica a transient unit (obenhub-fsgrow) lets one file, /var/tmp/obenhub-fill, grow by 60 MiB every 5 s (12 MiB/s), as WAL kept by a forgotten slot or a runaway log does. Expect HostFilesystemFillingUp for that node and nothing else: the file stops growing at MIN_SHARE (20 %) available, above the 10 % of HostFilesystemSpaceLow. The rule reads 30 and 5 minutes and waits 10, so detection takes about 17 minutes (computed) and the file needs about 12 GiB by then; inject refuses when less than NEED is available above MIN_SHARE. The unit removes the file when it ends (ExecStopPost) and ends by itself after RuntimeMaxSec. Revert stops the unit, removes the file and waits for a healthy cluster. FILL is the path of filesystem-filling.sh and filesystem-full.sh; each clears it on every node at inject start.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

FILL=/var/tmp/obenhub-fill
UNIT=obenhub-fsgrow
STEP=$((60 * 1024 * 1024))
MIN_SHARE=0.20
NEED=$((15 * 1024 * 1024 * 1024))
DETECT_TIMEOUT=1800
EXPECT=()
VICTIM="" CAP=""
# the program runs on the node, not in this shell
# shellcheck disable=SC2016
GROW_LOOP='f=$1; step=$2; cap=$3; size=0
while [ $((size + step)) -le "$cap" ]; do
  fallocate -o "$size" -l "$step" "$f" || exit 1
  size=$((size + step)); sleep 5
done
sleep infinity'
grow_remove() { rn "$1" sh -c "systemctl stop $UNIT obenhub-fsfull 2>/dev/null; systemctl reset-failed $UNIT 2>/dev/null; rm -f $FILL; ! systemctl is-active --quiet $UNIT && ! test -e $FILL"; }
avail_used() { rn "$1" df -B1 --output=avail,used / | awk 'NR==2 {print $1, $2}'; }
inject() {
  local n avail used
  for n in "${NODES[@]}"; do grow_remove "$n" || { log "refusing: cannot clear a leftover $UNIT unit or $FILL on $n"; return 1; }; done
  VICTIM=$(first_replica)
  [ -n "$VICTIM" ] || return 1
  read -r avail used < <(avail_used "$VICTIM")
  [[ ${avail:-} =~ ^[0-9]+$ && ${used:-} =~ ^[0-9]+$ ]] || return 1
  CAP=$(awk -v a="$avail" -v u="$used" -v s="$MIN_SHARE" 'BEGIN{printf "%d", a - s*(a+u)}')
  [ "$CAP" -ge "$NEED" ] || { log "refusing: $VICTIM can give $CAP bytes, need $NEED"; return 1; }
  EXPECT=("HostFilesystemFillingUp:$VICTIM")
  log "$FILL on $VICTIM grows by $STEP bytes every 5 s, to at most $CAP ($avail available)"
  # without --expand-environment=no systemd replaces the $ names of the program itself
  rn "$VICTIM" systemd-run --quiet --expand-environment=no --unit="$UNIT" -p RuntimeMaxSec=3600 -p "ExecStopPost=/usr/bin/rm -f $FILL" \
    bash -c "$GROW_LOOP" grow "$FILL" "$STEP" "$CAP"
}
after_detect() {
  local avail used size
  size=$(rn "$VICTIM" stat -c %s "$FILL") || { FAILS+=("$FILL on $VICTIM is gone before the revert"); return 1; }
  read -r avail used < <(avail_used "$VICTIM")
  EXTRA_JSON=$(jq -n -c --arg v "$VICTIM" --argjson s "$size" --argjson c "$CAP" --argjson a "$avail" --argjson u "$used" \
    '{victim: $v, fill_bytes: $s, cap_bytes: $c, available_share: (($a / ($a + $u) * 1000 | round) / 1000)}')
  log "file at $size bytes when the alert came"
}
revert() {
  [ -n "$VICTIM" ] || return 0
  grow_remove "$VICTIM" || return 1
  wait_until 120 "cluster healthy" cluster_healthy
}
run_scenario filesystem-growing
