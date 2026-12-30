#!/usr/bin/env bash
# Scenario file-descriptors: on one replica, the two lines that HostOutOfFileDescriptors (packs/host/log-rules.yml, vmalert-logs) reads are written by hand: the kernel's "VFS: file-max limit ... reached", to /dev/kmsg with the prefix "kernel: " (journald then gives the line syslog.identifier kernel, which the rule asks for; a line without the prefix gets none: seen with systemd 255 on Ubuntu 24.04, not yet on these VMs), and PostgreSQL's "out of file descriptors", a RAISE LOG with SQLSTATE 53000 in one session. No limit is lowered and nothing runs out of files, so this proves the signal and not an outage. The run asserts that the store has a line matching each half of the rule's filter (read from the rule, lib-logrule.sh). Expect HostOutOfFileDescriptors for that node, one alert for both lines, and nothing else; it ends 5 minutes after the last line. Nothing is left on the node: the revert only waits for a healthy cluster; the two lines stay in the kernel log, the server log and VictoriaLogs.
# shellcheck disable=SC1091,SC2034,SC2016
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-logrule.sh"

EXPECT=()
VICTIM=""
EXTRA_JSON=null
KERNEL_HALF=""
PG_HALF=""

# lines_stored FILTER: the store has a line of the victim from this run that matches
lines_stored() { local n; n=$(vl_count "service.instance.id:=$VICTIM _time:>$T_INJECT $1") && [ "$n" -gt 0 ]; }

inject() {
  local halves
  halves=$(log_rule_halves HostOutOfFileDescriptors) || { log "refusing: cannot read the rule's two filters"; return 1; }
  { read -r KERNEL_HALF && read -r PG_HALF; } <<<"$halves" || return 1
  VICTIM=$(first_replica)
  [ -n "$VICTIM" ] || return 1
  EXPECT=("HostOutOfFileDescriptors:$VICTIM")
  log "writing the kernel's line and PostgreSQL's line on $VICTIM"
  rn "$VICTIM" sh -c 'echo "<6>kernel: VFS: file-max limit 0 reached (written by the obenhub file-descriptors scenario)" >/dev/kmsg' || return 1
  psql_n "$VICTIM" -c "DO \$\$BEGIN RAISE LOG USING ERRCODE = '53000', MESSAGE = 'out of file descriptors: written by the obenhub file-descriptors scenario; release and retry'; END\$\$" || return 1
  wait_until 90 "the kernel's line of $VICTIM in VictoriaLogs" lines_stored "$KERNEL_HALF" || { FAILS+=("no line of $VICTIM matches the kernel half of the rule"); return 1; }
  wait_until 90 "PostgreSQL's line of $VICTIM in VictoriaLogs" lines_stored "$PG_HALF" || { FAILS+=("no line of $VICTIM matches the PostgreSQL half of the rule"); return 1; }
  EXTRA_JSON=$(jq -n -c --arg v "$VICTIM" '{victim: $v, kernel_half_stored: true, postgresql_half_stored: true}')
  log "both halves of the rule have their line"
}
after_detect() {
  [ "$(psql_n "$VICTIM" -c 'SELECT 1')" = 1 ] || { FAILS+=("PostgreSQL on $VICTIM not answering"); return 1; }
  log "PostgreSQL on $VICTIM answers"
}
revert() {
  [ -n "$VICTIM" ] || return 0
  wait_until 120 "cluster healthy" cluster_healthy
}
run_scenario file-descriptors
