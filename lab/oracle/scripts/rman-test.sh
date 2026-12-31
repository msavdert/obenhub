#!/usr/bin/env bash
# Stub tests for lab/oracle/files/rman-backup.sh and lab/oracle/scripts/rman.sh:
# sqlplus, rman, crontab and ssh are replaced by shell stubs in a temporary
# directory, so no VM and no database is touched. Run by mise run
# lab:oracle:rman-test (part of mise run check).
# shellcheck disable=SC2329  # has and hasnt are called through check
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
backup="$here/../files/rman-backup.sh"
T=$(mktemp -d)
trap 'rm -rf "${T:?}"' EXIT
# rman.sh runs from a copy of the tree with the tracked pair.example.sh as its
# pair.sh: the test needs the names the example holds, not this site's.
mkdir -p "$T/tree/lab/oracle/scripts" "$T/tree/lab/oracle/files" "$T/tree/lab/pgha"
cp "$here/rman.sh" "$T/tree/lab/oracle/scripts/"
cp "$backup" "$T/tree/lab/oracle/files/"
cp "$here/../pair.example.sh" "$T/tree/lab/oracle/pair.sh"
cp "$here/../../pgha/lab-config.sh" "$T/tree/lab/pgha/"
rmansh="$T/tree/lab/oracle/scripts/rman.sh"
fail=0
ok() { echo "[lab:oracle:rman-test] ok   $1"; }
bad() { echo "[lab:oracle:rman-test] FAIL $1" >&2; [ -s "${T:-}/out" ] && sed "s/^/    | /" "$T/out" >&2; fail=1; }
check() { # check <description> <command...>
  local d=$1; shift
  if "$@"; then ok "$d"; else bad "$d"; fi
}
has() { grep -q -- "$1" "$2"; }
hasnt() { ! grep -q -- "$1" "$2"; }
# lacks: the file exists and does not contain the pattern (hasnt also passes on a missing file)
lacks() { [ -e "$2" ] && ! grep -q -- "$1" "$2"; }

# --- stubs for rman-backup.sh -------------------------------------------------
mkdir -p "$T/home/bin" "$T/data" "$T/state" "$T/logs"
echo "T1:$T/home:N" >"$T/oratab"
cat >"$T/home/bin/sqlplus" <<'EOF'
#!/bin/bash
sql=$(cat)
echo "$sql" >>"$STUB/sql.log"
case $sql in
  *"alter "*) ;;
  *database_role*) cat "$STUB/state/role" ;;
  *dg_broker_start*) cat "$STUB/state/broker" ;;
  *block_change_tracking*) cat "$STUB/state/bct" ;;
  *"from v\$datafile"*) echo "$STUB/data/system01.dbf" ;;
  *"alter "*) ;;
  *record_keep_time*) cat "$STUB/state/keep" ;;
esac
exit 0
EOF
cat >"$T/home/bin/rman" <<'EOF'
#!/bin/bash
cmds=$(cat)
echo "$cmds" >>"$STUB/rman.log"
case $cmds in
  "show all;") cat "$STUB/state/show" ;;
  CONFIGURE*) if [ -e "$STUB/state/refuse" ]; then echo "RMAN-06004: stub refusal"; else echo "new RMAN configuration parameters are successfully stored"; fi ;;
esac
exit 0
EOF
chmod +x "$T/home/bin/sqlplus" "$T/home/bin/rman"
export STUB="$T"
converged='CONFIGURE RETENTION POLICY TO RECOVERY WINDOW OF 7 DAYS;
CONFIGURE CONTROLFILE AUTOBACKUP ON; # default
CONFIGURE DEVICE TYPE DISK BACKUP TYPE TO COMPRESSED BACKUPSET PARALLELISM 1;
CONFIGURE ARCHIVELOG DELETION POLICY TO APPLIED ON ALL STANDBY BACKED UP 1 TIMES TO DISK;'
fresh='CONFIGURE RETENTION POLICY TO REDUNDANCY 1; # default
CONFIGURE CONTROLFILE AUTOBACKUP ON; # default
CONFIGURE DEVICE TYPE DISK PARALLELISM 1 BACKUP TYPE TO BACKUPSET; # default
CONFIGURE ARCHIVELOG DELETION POLICY TO APPLIED ON ALL STANDBY;'
reset() { # reset <role> <broker> <bct> <keep> <show>
  rm -rf "$T/logs" "$T/sql.log" "$T/rman.log" "$T/state/refuse"; mkdir -p "$T/logs"
  printf '%s\n' "$1" >"$T/state/role"; printf '%s\n' "$2" >"$T/state/broker"
  printf '%s\n' "$3" >"$T/state/bct"; printf '%s\n' "$4" >"$T/state/keep"
  printf '%s\n' "$5" >"$T/state/show"
}
run() { ORATAB="$T/oratab" RMAN_LOG_DIR="$T/logs" "$backup" T1 "$@"; }

reset 'PHYSICAL STANDBY' true DISABLED 7 "$fresh"
rc=0; run arch >"$T/out" 2>&1 || rc=$?
check "standby backup run exits 0" test "$rc" = 0
check "standby backup run logs one skipped line" has 'skipped: role is PHYSICAL STANDBY' "$T/logs/T1-skipped.log"
check "standby backup run starts no backup" lacks 'backup\|delete' "$T/rman.log"
check "standby backup run keeps a standby deletion policy" has 'unchanged: CONFIGURE ARCHIVELOG DELETION POLICY TO APPLIED ON ALL STANDBY;' "$T/logs/T1-configure.log"

reset 'PHYSICAL STANDBY' true DISABLED 7 "$converged"
rc=0; run arch >"$T/out" 2>&1 || rc=$?
check "standby after a role change exits 0" test "$rc" = 0
check "standby after a role change gets the standby deletion policy" has 'change: .*BACKED UP 1 TIMES TO DISK; -> CONFIGURE ARCHIVELOG DELETION POLICY TO APPLIED ON ALL STANDBY;' "$T/logs/T1-configure.log"
check "standby after a role change touches nothing else" lacks 'RETENTION\|block change\|keep_time' "$T/logs/T1-configure.log"
check "standby after a role change starts no backup" lacks 'backup\|delete' "$T/rman.log"
check "standby after a role change still logs the skip" has 'skipped: role is PHYSICAL STANDBY' "$T/logs/T1-skipped.log"

reset 'PHYSICAL STANDBY' false DISABLED 7 "$converged"
run arch >"$T/out" 2>&1
check "a standby without broker gets no setting" test ! -e "$T/rman.log"

reset 'PHYSICAL STANDBY' 'ORA-01034: ORACLE not available' DISABLED 7 "$converged"
run arch >"$T/out" 2>&1
check "a standby with an unreadable dg_broker_start gets no setting" test ! -e "$T/rman.log"

reset 'SNAPSHOT STANDBY' true DISABLED 7 "$converged"
rc=0; run arch >"$T/out" 2>&1 || rc=$?
check "a snapshot standby only skips" test "$rc" = 0 -a ! -e "$T/rman.log"

reset 'PHYSICAL STANDBY' true DISABLED 7 "$converged"
touch "$T/state/refuse"
rc=0; run arch >"$T/out" 2>&1 || rc=$?
check "a refused standby CONFIGURE fails the run" test "$rc" = 1
check "a refused standby CONFIGURE is logged" has 'failed' "$T/logs/T1-configure.log"
check "a refused standby CONFIGURE logs no skip" test ! -e "$T/logs/T1-skipped.log"

reset 'PHYSICAL STANDBY' true DISABLED 7 "$converged"
(exec 9>"$T/logs/.T1.lock"; flock -n 9; sleep 3) &
sleep 1
rc=0; run arch >"$T/out" 2>&1 || rc=$?
wait
check "a held lock on a standby skips with one line" has 'skipped: another run holds the lock' "$T/logs/T1-skipped.log"
check "a held lock on a standby converges nothing" test ! -e "$T/rman.log"

reset 'PHYSICAL STANDBY' true DISABLED 7 "$fresh"

rc=0; run configure >"$T/out" 2>&1 || rc=$?
check "standby configure exits 0" test "$rc" = 0
check "standby configure keeps the deletion policy (already set)" has 'unchanged: CONFIGURE ARCHIVELOG DELETION POLICY TO APPLIED ON ALL STANDBY;' "$T/out"
check "standby configure does not touch retention or BCT" hasnt 'RETENTION\|block change' "$T/out"
check "standby configure sets record keep time 21" has 'control_file_record_keep_time 7 -> 21' "$T/out"
check "standby configure runs no backup" hasnt 'backup' "$T/rman.log"

reset PRIMARY true DISABLED 21 "$fresh"
rc=0; run level1 >"$T/out" 2>&1 || rc=$?
check "primary of a broker configuration exits 0" test "$rc" = 0
for s in 'RECOVERY WINDOW OF 7 DAYS' 'COMPRESSED BACKUPSET;' 'BACKED UP 1 TIMES TO DISK;'; do
  check "primary converges: $s" has "change: .* -> CONFIGURE .*$s" "$T/logs/T1-configure.log"
done
check "primary enables BCT beside datafile 1" has "ENABLED in $T/data/bct.chg" "$T/logs/T1-configure.log"
check "primary does not touch record keep time before a backup" hasnt 'keep_time' "$T/logs/T1-configure.log"
check "settings come before the backup" test "$(grep -n 'CONFIGURE' "$T/rman.log" | tail -1 | cut -d: -f1)" -lt "$(grep -n 'backup incremental level 1' "$T/rman.log" | cut -d: -f1)"
reset PRIMARY true ENABLED 21 "$converged"
run level1 >"$T/out" 2>&1
check "second run changes nothing" hasnt 'change:' "$T/logs/T1-configure.log"
check "second run still backs up" has 'backup incremental level 1' "$T/rman.log"

reset PRIMARY false DISABLED 7 "$fresh"
run arch >"$T/out" 2>&1
check "a database without broker (CDB26) gets no setting" hasnt 'CONFIGURE' "$T/rman.log"
check "a database without broker still backs up" has 'backup archivelog all' "$T/rman.log"

reset 'ORA-01034: ORACLE not available' true DISABLED 7 "$fresh"
rc=0; run arch >"$T/out" 2>&1 || rc=$?
check "an unreadable role fails" test "$rc" = 1

reset PRIMARY true ENABLED 21 "$converged"
(exec 9>"$T/logs/.T1.lock"; flock -n 9; sleep 3) &
sleep 1
rc=0; run arch >"$T/out" 2>&1 || rc=$?
wait
check "a held lock skips with one line" has 'skipped: another run holds the lock' "$T/logs/T1-skipped.log"
check "a held lock starts no rman" test ! -e "$T/rman.log"

reset PRIMARY true ENABLED 21 "$converged"
rc=0; run validate >"$T/out" 2>&1 || rc=$?
check "validate on a primary exits 0" test "$rc" = 0
check "validate reads the database backups" has '^restore database validate;$' "$T/rman.log"
check "validate reads the archived log backups of the last day" has "^restore archivelog from time 'sysdate-1' validate;\$" "$T/rman.log"
check "validate reads the database first" test "$(grep -n 'restore database' "$T/rman.log" | cut -d: -f1)" -lt "$(grep -n 'restore archivelog' "$T/rman.log" | cut -d: -f1)"
check "validate backs up, deletes and crosschecks nothing" lacks 'backup\|delete\|crosscheck' "$T/rman.log"

reset 'PHYSICAL STANDBY' true DISABLED 7 "$converged"
rc=0; run validate >"$T/out" 2>&1 || rc=$?
check "validate on a standby exits 0" test "$rc" = 0
check "validate on a standby logs one skipped line" has 'validate skipped: role is PHYSICAL STANDBY' "$T/logs/T1-skipped.log"
check "validate on a standby restores nothing" lacks 'restore' "$T/rman.log"

reset PRIMARY true ENABLED 21 "$converged"
(exec 9>"$T/logs/.T1.lock"; flock -n 9; sleep 3) &
sleep 1
rc=0; run validate >"$T/out" 2>&1 || rc=$?
wait
check "a held lock skips the validation with one line" has 'validate skipped: another run holds the lock' "$T/logs/T1-skipped.log"
check "a held lock starts no validation" test ! -e "$T/rman.log"

reset PRIMARY true ENABLED 21 "$converged"
run level0 >"$T/out" 2>&1
check "a level 0 still ends with delete obsolete and the crosscheck" test "$(grep -c '^delete noprompt obsolete;$\|^crosscheck archivelog all;$\|^delete noprompt expired archivelog all;$' "$T/rman.log")" = 3
check "a level 0 validates nothing" lacks 'validate' "$T/rman.log"

reset 'PHYSICAL STANDBY' true DISABLED 7 "$fresh"
seq 1 300 | sed 's/^/x /' >"$T/logs/T1-skipped.log"
run arch >"$T/out" 2>&1
check "skipped log is cut to its last 200 lines (plus the new one)" test "$(wc -l <"$T/logs/T1-skipped.log")" = 201
touch -d '40 days ago' "$T/logs/old.log"
run arch >"$T/out" 2>&1
check "logs older than 30 days go before the role check" test ! -e "$T/logs/old.log"

# --- stubs for rman.sh --------------------------------------------------------
mkdir -p "$T/bin" "$T/vm"
cat >"$T/bin/crontab" <<'EOF'
#!/bin/bash
f=$STUB/vm/crontab
case $1 in
  -l) if [ -e "$STUB/vm/crontab-fail" ]; then echo "crontab: cannot open /var/spool/cron: I/O error" >&2; exit 1; fi
      if [ -e "$f" ]; then cat "$f"; else echo "no crontab for oracle" >&2; exit 1; fi ;;
  -) cat >"$f" ;;
esac
EOF
chmod +x "$T/bin/crontab"
cat >"$T/bin/ssh" <<'EOF'
#!/bin/bash
cmd=${*: -1}
cmd=${cmd#sudo -u oracle }
case $cmd in
  *" configure"*) echo "$cmd" >>"$STUB/vm/configure.log"; exit 0 ;;
  *oratab*) [ ! -e "$STUB/vm/ssh-fail" ] || exit 255 ;;
esac
PATH="$STUB/bin:$PATH" eval "$cmd"
EOF
printf '#!/bin/bash\n[ "$*" = "-p /home/oracle/scripts" ] || exec /bin/mkdir "$@"\n' >"$T/bin/mkdir"
chmod +x "$T/bin/ssh" "$T/bin/mkdir"
export SSH_BIN="$T/bin/ssh" SCRIPT_DEST="$T/vm/rman-backup.sh" ORATAB="$T/vm/oratab"
printf 'CDB19:/h:Y\nCDB26:/h26:N\n' >"$ORATAB"
dest=$SCRIPT_DEST
# the CDB26 lines as made by hand (untagged, with their comment) among lines of somebody else
other='MAILTO=""
  5 3 * * *   /usr/local/bin/something   # two spaces kept   '
cdb26="# obenhub: CDB26 RMAN, recovery window 7 days
30 1 * * 0 $dest CDB26 level0
30 1 * * 1-6 $dest CDB26 level1
15 */4 * * * $dest CDB26 arch"
# a tag that begins with a managed SID: the line of another database
longer="0 4 * * * $dest CDB260 arch # obenhub: CDB260"
other="$other
$longer"
printf '%s\n%s\n' "$other" "$cdb26" >"$T/vm/crontab"
cp "$T/vm/crontab" "$T/vm/crontab.orig"
# the wanted CDB26 lines
printf '%s\n' "30 1 * * 0 $dest CDB26 level0 # obenhub: CDB26" "30 1 * * 1-6 $dest CDB26 level1 # obenhub: CDB26" \
  "15 */4 * * * $dest CDB26 arch # obenhub: CDB26" >"$T/vm/want26"
lines26() { grep -w 'CDB26' "$T/vm/crontab" || true; }
others() { grep -vw 'CDB19\|CDB26' "$T/vm/crontab" || true; }

touch "$T/vm/crontab-fail"
rc=0; "$rmansh" ora-au-lab >"$T/out" 2>&1 || rc=$?
check "crontab -l failing aborts rman.sh" test "$rc" != 0
check "crontab -l failing leaves the crontab alone" cmp -s "$T/vm/crontab" "$T/vm/crontab.orig"
rm "$T/vm/crontab-fail"

"$rmansh" ora-au-lab >"$T/out" 2>&1 || { cat "$T/out" >&2; exit 1; }
check "first run adds four tagged lines" test "$(grep -c " # obenhub: CDB19\$" "$T/vm/crontab")" = 4
check "the validation runs Wednesday 02:45" has "^45 2 \* \* 3 $dest CDB19 validate # obenhub: CDB19\$" "$T/vm/crontab"
check "CDB26: the hand-made lines and comment are replaced by three tagged lines" cmp -s <(lines26) "$T/vm/want26"
check "lines of others are byte-identical" cmp -s <(others) <(printf '%s\n' "$other")
check "first run calls configure" has 'CDB19.*configure' "$T/vm/configure.log"
check "first run never calls configure for CDB26" lacks 'CDB26' "$T/vm/configure.log"
check "the tag of a longer SID survives" grep -Fxq -- "$longer" "$T/vm/crontab"
# no two managed jobs of the two databases start in the same minute, whatever the hour
check "CDB26 and CDB19 jobs share no minute" test -z "$(comm -12 <(awk '/CDB19 /{print $1}' "$T/vm/crontab" | sort -u) <(awk '/CDB26 /{print $1}' "$T/vm/crontab" | sort -u))"
cp "$T/vm/crontab" "$T/vm/crontab.first"
"$rmansh" ora-au-lab >"$T/out" 2>&1 || { cat "$T/out" >&2; exit 1; }
check "second run: both crontabs unchanged" test "$(grep -c 'crontab unchanged' "$T/out")" = 2
check "second run: not one byte changed" cmp -s "$T/vm/crontab" "$T/vm/crontab.first"
check "second run: script unchanged" has 'unchanged' "$T/out"

# a hand-edited managed line and a legacy untagged line are replaced, not duplicated
sed -i "s#^45 1 \* \* 0 .*#0 3 * * 0 $dest CDB19 level0 \# obenhub: CDB19#" "$T/vm/crontab"
printf '%s\n' "45 1 * * 1-6 $dest CDB19 level1" "# unmanaged note" >>"$T/vm/crontab"
"$rmansh" ora-au-lab >"$T/out" 2>&1 || { cat "$T/out" >&2; exit 1; }
check "hand-edited line: four tagged lines, no duplicate" test "$(grep -c "CDB19 " "$T/vm/crontab")" = 4
check "hand-edited line: back to the wanted schedule" has "^45 1 \* \* 0 $dest CDB19 level0 # obenhub: CDB19\$" "$T/vm/crontab"
check "unmanaged line kept" has '^# unmanaged note$' "$T/vm/crontab"
check "CDB26 lines as before" cmp -s <(lines26) "$T/vm/want26"

rm -f "$T/vm/crontab"
"$rmansh" ora-dg-stby >"$T/out" 2>&1 || { cat "$T/out" >&2; exit 1; }
check "no crontab at all counts as empty" test "$(grep -c " # obenhub: CDB19_STBY\$" "$T/vm/crontab")" = 4
check "the standby host gets nothing of CDB26" lacks CDB26 "$T/vm/crontab"

# a site whose host has no CDB26, or that names none: its lines are not touched
cp "$T/vm/crontab.orig" "$T/vm/crontab"; rm -f "$T/vm/configure.log"
printf 'CDB19:/h:Y\nCDB260:/x:N\n#CDB26:/h26:N\n' >"$ORATAB"
rc=0; "$rmansh" ora-au-lab >"$T/out" 2>&1 || rc=$?
check "no CDB26 in oratab: no failure" test "$rc" = 0
check "no CDB26 in oratab: says so" has 'CDB26\] not in .*: skipped' "$T/out"
check "no CDB26 in oratab: its lines stay" cmp -s <(lines26) <(printf '%s\n' "$cdb26")
printf 'CDB19:/h:Y\nCDB26:/h26:N\n' >"$ORATAB"
cp "$T/vm/crontab.orig" "$T/vm/crontab"
touch "$T/vm/ssh-fail"
rc=0; "$rmansh" ora-au-lab >"$T/out" 2>&1 || rc=$?
check "an unreadable oratab fails and is not a skip" test "$rc" != 0
check "an unreadable oratab: the CDB26 lines stay" cmp -s <(lines26) <(printf '%s\n' "$cdb26")
# both hosts: what fails for CDB26 comes after the pair
cp "$T/vm/crontab.orig" "$T/vm/crontab"; rm -f "$T/vm/configure.log"
rc=0; "$rmansh" >"$T/out" 2>&1 || rc=$?
check "a failure at CDB26: non-zero exit" test "$rc" != 0
check "a failure at CDB26: the primary is converged" test "$(grep -c " # obenhub: CDB19\$" "$T/vm/crontab")" = 4
check "a failure at CDB26: the standby is converged" test "$(grep -c " # obenhub: CDB19_STBY\$" "$T/vm/crontab")" = 4
check "a failure at CDB26: the standby is configured" has 'CDB19_STBY.*configure' "$T/vm/configure.log"
rm "$T/vm/ssh-fail"
cp "$T/vm/crontab.orig" "$T/vm/crontab"; rm -f "$T/vm/configure.log"
printf 'CDB26_SID=\n' >>"$T/tree/lab/oracle/pair.sh"
"$rmansh" ora-au-lab >"$T/out" 2>&1 || { cat "$T/out" >&2; exit 1; }
check "CDB26_SID empty: its lines stay" cmp -s <(lines26) <(printf '%s\n' "$cdb26")
# a pair.sh from before the variable
sed -i '/^CDB26_SID=/d' "$T/tree/lab/oracle/pair.sh"
"$rmansh" ora-au-lab >"$T/out" 2>&1 || { cat "$T/out" >&2; exit 1; }
check "pair.sh without CDB26_SID: CDB26 is managed" cmp -s <(lines26) "$T/vm/want26"
check "pair.sh without CDB26_SID: CDB26 is not configured" lacks 'CDB26' "$T/vm/configure.log"
# a CDB26_SID that is one of the pair's would rewrite that schedule: refused before anything is written
for clash in CDB19 CDB19_STBY; do
  cp "$T/vm/crontab.orig" "$T/vm/crontab"; rm -f "$T/vm/configure.log" "$SCRIPT_DEST"
  printf 'CDB26_SID=%s\n' "$clash" >>"$T/tree/lab/oracle/pair.sh"
  rc=0; "$rmansh" >"$T/out" 2>&1 || rc=$?
  check "CDB26_SID=$clash: non-zero exit" test "$rc" != 0
  check "CDB26_SID=$clash: says why" has 'must not be PRIMARY_SID or STANDBY_SID' "$T/out"
  check "CDB26_SID=$clash: the crontab is as before" cmp -s "$T/vm/crontab" "$T/vm/crontab.orig"
  check "CDB26_SID=$clash: no script installed, nothing configured" test ! -e "$SCRIPT_DEST" -a ! -e "$T/vm/configure.log"
  sed -i '/^CDB26_SID=/d' "$T/tree/lab/oracle/pair.sh"
done

exit "$fail"
