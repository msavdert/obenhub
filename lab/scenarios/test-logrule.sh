#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2016
# log_rule_halves (lab/pgha/scenarios/lib-logrule.sh) against the two rules of packs/host/log-rules.yml
# that scenarios read, and against copies whose structure was changed, which it must refuse; no docker,
# no lab. Run it with `mise run lab:logrule-test`.
set -u
src="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAB_DIR=$src/../pgha
. "$LAB_DIR/scenarios/lib-logrule.sh"
RULES=$HOST_LOG_RULES
work=$(mktemp -d)
trap 'rm -rf "${work:?}"' EXIT
fail=0

# halves ALERT MARKER MARKER: two lines, the marker of each half in its own line only
halves() {
  local out a b
  out=$(log_rule_halves "$1") && [ "$(wc -l <<<"$out")" = 2 ] && { read -r a && read -r b; } <<<"$out" \
    && [[ $a == *"$2"* && $a != *"$3"* && $b == *"$3"* && $b != *"$2"* ]] \
    && { echo "ok   $1: two halves"; return 0; }
  echo "FAIL $1: ${out:-no halves}"
  fail=1
}
# kernel_halves ALERT NUMBER: so many halves keep the filter that lets only the kernel's own lines match
kernel_halves() {
  local n
  n=$(log_rule_halves "$1" | grep -cF 'journald._TRANSPORT:=kernel syslog.identifier:=kernel')
  if [ "$n" = "$2" ]; then echo "ok   $1: $2 with the kernel filter"; else echo "FAIL $1: $n halves with the kernel filter, wanted $2"; fail=1; fi
}
halves HostFilesystemShutdown '"XFS"' '"EXT4-fs"'
halves HostOutOfFileDescriptors '"VFS: file-max limit"' 'service.name:=postgresql'
kernel_halves HostFilesystemShutdown 2
kernel_halves HostOutOfFileDescriptors 1

# refused NAME ALERT SED_EXPRESSION: the changed copy of the rules must be refused
refused() {
  sed "/- alert: $2\$/,/expr:/ $3" "$RULES" >"$work/rules.yml"
  if cmp -s "$RULES" "$work/rules.yml"; then echo "FAIL $1: the change did not apply"; fail=1
  elif HOST_LOG_RULES=$work/rules.yml log_rule_halves "$2" >/dev/null 2>&1; then echo "FAIL $1: accepted"; fail=1
  else echo "ok   $1: refused"; fi
}
for a in HostFilesystemShutdown HostOutOfFileDescriptors; do
  refused "$a, halves joined by and" "$a" 's/) or (\("EXT4-fs"\|service\.name\)/) and (\1/'
  refused "$a, a third half" "$a" 's/)) | /) or ("third")) | /'
  refused "$a, a filter behind the group" "$a" 's/)) | /)) "more" | /'
  refused "$a, another window" "$a" 's/_time:5m /_time:10m /'
  refused "$a, a block scalar" "$a" "s/expr: '/expr: |\\n          /"
done
exit $fail
