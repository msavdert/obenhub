#!/usr/bin/env bash
# Test of the parts of the Oracle scenarios that write to a VM or bring the pair
# back, without a VM or a database. The scripts that primary-corrupt-block.sh
# and redo-gap.sh run on the primary VM are run here on scratch files: what they
# change, what they refuse, and that the reverts restore the file. The reverts of
# pair-down.sh and redo-gap.sh run against a stub pair, from every stage. The
# inject, revert and guard of restore-validation-failed.sh run against a stub
# database, and the list of managed cron times of lib-backup.sh is read.
# Run by mise run lab:oracle:scenario-parts-test (part of mise run check).
# shellcheck disable=SC1090,SC2016,SC2034,SC2317,SC2329
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T=$(mktemp -d)
S=$(mktemp /tmp/obenhub-corrupt-block.XXXXXX)
trap 'rm -rf "${T:?}"; rm -f "${S:?}"' EXIT
# a copy of the tree with the tracked pair.example.sh; the scenarios without their last line, so that sourcing one runs nothing
mkdir -p "$T/lab/oracle" "$T/lab/pgha" "$T/d"
cp -R "$here/../../scenarios" "$T/lab/"
cp "$here/../../pgha/lab-config.sh" "$T/lab/pgha/"
cp -R "$here/../scenarios" "$here/../scripts" "$T/lab/oracle/"
cp "$here/../pair.example.sh" "$T/lab/oracle/pair.sh"
for s in primary-corrupt-block redo-gap pair-down planned-switchover restore-validation-failed; do sed -i 's/^run_scenario .*//' "$T/lab/oracle/scenarios/$s.sh"; done
fail=0
ok() { echo "[lab:oracle:scenario-parts-test] ok   $1"; }
expect() { # expect DESCRIPTION WANTED GOT
  if [ "$3" = "$2" ]; then ok "$1"; else echo "[lab:oracle:scenario-parts-test] FAIL $1: got '$3', wanted '$2'" >&2; fail=1; fi
}
# load NAME: one scenario in the current (sub)shell, logging to a file
load() { . "$T/lab/oracle/scenarios/$1.sh"; log() { echo "$*" >>"$T/log"; }; }
sums() { (cd "$T/d" && find . -type f -exec sha256sum {} + | sort -k2 && find . -printf '%p %y %s %n\n' | sort); }

# --- primary-corrupt-block: the three scripts on a scratch datafile of 1281 blocks next to another one ---
eval "$(load primary-corrupt-block; declare -p SAVE_BLOCK WRITE_BLOCK RESTORE_BLOCK | sed 's/^declare --/declare/')"
# S is a mktemp file under the exact prefix the shipped script requires, made above and removed by the trap
F=$T/d/obenhub_corrupt01.dbf N=$T/d/neighbour.dbf
head -c $((1281 * 8192)) /dev/urandom >"$F"; cp "$F" "$N"
printf 'x%.0s' {1..500} | dd of="$F" bs=1 seek=$((131 * 8192 + 4000)) conv=notrunc status=none
printf 'x%.0s' {1..500} | dd of="$F" bs=1 seek=$((1280 * 8192 + 4000)) conv=notrunc status=none
cp "$F" "$T/orig"; clean=$(sums)
sv() { sh -c "$SAVE_BLOCK" _ "$@" >/dev/null 2>"$T/err"; }
wr() { sh -c "$WRITE_BLOCK" _ "$@" >/dev/null 2>"$T/err"; }
re() { sh -c "$RESTORE_BLOCK" _ "$@" >/dev/null 2>"$T/err"; }
# the byte offsets (1-based) that differ from the original: lowest, highest, how many
span() { cmp -l "$T/orig" "$F" | awk 'NR == 1 { a = $1 } { z = $1; n++ } END { print a + 0, z + 0, n + 0 }'; }
for b in 131 1280; do # 1280 is the last block: the write must not extend the file
  : >"$S"
  # zeros where the 0xFF go, so that all 16 bytes count as changed
  for c in "$F" "$T/orig"; do head -c 16 /dev/zero | dd of="$c" bs=1 seek=$((b * 8192 + 100)) conv=notrunc status=none; done
  clean=$(sums)
  sv "$F" "$b" "$S"; expect "block $b: save accepted, the datafile unchanged" "0 $clean" "$? $(sums)"
  wr "$F" "$b" "$S"; expect "block $b: write accepted" 0 "$?"
  o=$((b * 8192 + 100)); expect "block $b: exactly the 16 bytes at offset 100 of the block changed" "$((o + 1)) $((o + 16)) 16" "$(span)"
  expect "block $b: size unchanged" $((1281 * 8192)) "$(stat -c %s "$F")"
  expect "block $b: the other datafile is unchanged" "$(grep neighbour <<<"$clean")" "$(sums | grep neighbour)"
  wr "$F" "$b" "$S"; expect "block $b: a second write is refused, the block is no longer the saved one" 3 "$?"
  re "$F" "$b" "$S"; expect "block $b: restore accepted" 0 "$?"
  expect "block $b: the file is the original again" "$clean" "$(sums)"
  re "$F" "$b" "$S"; expect "block $b: a second restore changes nothing" "0 $clean" "$? $(sums)"
done
refuse() { # refuse DESCRIPTION REASON save|write|restore FILE BLOCK SAVED: exit 3, nothing changed, and REASON (when set) in the message
  local d=$1 why=$2 f=$3 rc before msg; shift 3; before=$(sums)
  case $f in save) sv "$@" ;; write) wr "$@" ;; restore) re "$@" ;; esac; rc=$?
  msg=$(sed 's/^refused: //; s#/[^ ]*/##g' "$T/err" | head -n1)
  case $msg in *"$why"*) ;; *) msg="refused for another reason than '$why': $msg"; rc="$rc-wrong-reason" ;; esac
  expect "refused: $d ($msg)" "3 $before" "$rc $(sums)"
}
for f in save write restore; do
  dd if="$F" of="$S" bs=8192 skip=131 count=1 status=none
  refuse "$f, another file name" "not the lab datafile" "$f" "$N" 131 "$S"
  refuse "$f, block 0" "no number" "$f" "$F" 0 "$S"
  refuse "$f, block 2" "too close" "$f" "$F" 2 "$S"
  refuse "$f, a leading zero (0131 would be octal 89 to the shell)" "no number" "$f" "$F" 0131 "$S"
  refuse "$f, first block past the end" "outside the file" "$f" "$F" 1281 "$S"
  refuse "$f, a block number that overflows" "no number" "$f" "$F" 2251799813685248 "$S"
  refuse "$f, a negative block" "no number" "$f" "$F" -1 "$S"
  refuse "$f, an empty block" "no number" "$f" "$F" "" "$S"
  refuse "$f, a block with text" "no number" "$f" "$F" "131;x" "$S"
  refuse "$f, a missing datafile is not created" "not a regular file" "$f" "$T/d/none/obenhub_corrupt01.dbf" 131 "$S"
  refuse "$f, no file for the saved block" "no file for the saved block" "$f" "$F" 131 /tmp/obenhub-corrupt-block.nothere
  # the saved block must be a file of the exact mktemp form and never the datafile: nothing may be written, the datafile keeps its checksum and size
  refuse "$f, the saved block is the datafile itself" "saved block is not a" "$f" "$F" 131 "$F"
  echo x >"$T/saved-elsewhere"; refuse "$f, the saved block is outside /tmp/obenhub-corrupt-block.*" "saved block is not a" "$f" "$F" 131 "$T/saved-elsewhere"
  refuse "$f, the saved block is /tmp/obenhub-corrupt-block. with a suffix that is no mktemp name" "saved block is not a" "$f" "$F" 131 "$S.x/../y"
  refuse "$f, the saved block is a prefix without a suffix" "saved block is not a" "$f" "$F" 131 /tmp/obenhub-corrupt-block.
  # the target has a whole number of blocks and one link: only the symlink test refuses it
  mkdir "$T/d/l"; ln -s "$N" "$T/d/l/obenhub_corrupt01.dbf"; refuse "$f, a symlink to a datafile of whole blocks" "not a regular file" "$f" "$T/d/l/obenhub_corrupt01.dbf" 131 "$S"
  rm "$T/d/l/obenhub_corrupt01.dbf"; ln "$N" "$T/d/l/obenhub_corrupt01.dbf"; refuse "$f, a second link to another file" "more than one link" "$f" "$T/d/l/obenhub_corrupt01.dbf" 131 "$S"
  rm "$T/d/l/obenhub_corrupt01.dbf"; head -c 1000000 "$N" >"$T/d/l/obenhub_corrupt01.dbf"; refuse "$f, a size that is no whole number of blocks" "no whole number" "$f" "$T/d/l/obenhub_corrupt01.dbf" 3 "$S"
  rm -r "$T/d/l"
done
cp "$T/orig" "$T/orig.keep"
refuse "save, a block without the rows of the table" "does not hold the rows" save "$F" 132 "$S"
dd if="$F" of="$S" bs=8192 skip=132 count=1 status=none; refuse "write, a saved copy of another block" "not the saved one" write "$F" 131 "$S"
: >"$S"; refuse "write, nothing saved" "is not 8192 bytes" write "$F" 131 "$S"
: >"$S"; refuse "restore, nothing saved" "is not 8192 bytes" restore "$F" 131 "$S"
head -c 8191 /dev/zero >"$S"; refuse "restore, a short saved block" "is not 8192 bytes" restore "$F" 131 "$S"
# every dd that writes into the datafile gets nocreat: run each such line alone against a name that does not exist
G=$T/d/gone.dbf; head -c 8192 /dev/zero >"$S"
while IFS= read -r line; do
  sh -c "f=$G s=$S b=3 bs=8192 off=24676; $line" 2>/dev/null
  expect "a dd that writes into the datafile does not create it: ${line:0:40}" no "$([ -e "$G" ] && echo yes || echo no)"
  rm -f "$G"
done < <(printf '%s\n%s\n' "$WRITE_BLOCK" "$RESTORE_BLOCK" | grep 'dd .*of="\$f"')
expect "both dd lines that write into the datafile were found" 2 "$(printf '%s\n%s\n' "$WRITE_BLOCK" "$RESTORE_BLOCK" | grep -c 'dd .*of="\$f"')"
# the check after the write: a dd that lands 8 bytes too far is caught (exit 4)
cp "$T/orig.keep" "$F"; sv "$F" 131 "$S"
expect "the write has one seek to move" 1 "$(grep -c 'seek="\$off"' <<<"$WRITE_BLOCK")"
sh -c "${WRITE_BLOCK/seek=\"\$off\"/seek=\"\$((off + 8))\"}" _ "$F" 131 "$S" >/dev/null 2>"$T/err"; expect "a write outside the 16 bytes is caught by the checksum after it" 4 "$?"
cp "$T/orig.keep" "$F"

# file_absent: a dangling symlink under the datafile name is not "absent"
fa_of() ( load primary-corrupt-block; rn() { shift; "$@"; }; DF=$1; if file_absent host; then echo absent; else echo present; fi )
ln -s "$T/d/nowhere" "$T/d/dangling.dbf"
expect "file_absent: no file is absent, a file or a dangling symlink is present" "absent present present" "$(fa_of "$T/d/none.dbf") $(fa_of "$F") $(fa_of "$T/d/dangling.dbf")"
rm "$T/d/dangling.dbf"

# the inject and the revert of primary-corrupt-block against stub SQL and RMAN, the scripts run on the scratch file
corrupt_run() ( # SETTINGS; prints: exit of revert, SAVED_OK, the calls, FAILS
  load primary-corrupt-block
  : >"$T/calls"
  in_pdb() {
    local q; q=$(cat)
    case $q in
      *DBMS_ROWID*) echo "${BLK_STUB:-131} 113" ;;
      *"SELECT status FROM dba_tablespaces"*) echo OFFLINE ;;
      *"v\$datafile d JOIN"*) echo 1 ;;
      *"COUNT(*) FROM dba_tablespaces"*) echo 1 ;;
      *"COUNT(*) FROM dba_users"*) echo 0 ;;
      *"ALTER TABLESPACE"*) echo "tbs ${q#*OBENHUB_CORRUPT }" >>"$T/calls" ;;
      *DECLARE*) [ -z "${DROP_FAILS:-}" ] || return 1; echo drop >>"$T/calls" ;;
    esac
  }
  as_oracle() { case $1 in sh) echo "script" >>"$T/calls" ;; esac; "$@"; }
  rn() { shift; case $1 in rm) echo "rm saved" >>"$T/calls" ;; esac; }
  rman_cmd() { echo "rman $1" >>"$T/calls"; }
  corrupt_blocks() { if grep -q 'CHECK LOGICAL' "$T/calls"; then echo 0; else echo 1; fi; }
  open_failures() { echo 0; }; incidents() { echo 0; }; failure_texts() { :; }; our_failures() { echo 15021,15024; }
  log_switch() { :; }; stby_gone() { :; }; gone() { :; }; healthy_pair() { :; }; sleep() { :; }
  wait_until() { shift 2; "$@"; }
  DF=$F BS=8192 FAILS=()
  eval "$1"
  i=-; [ -n "${NO_INJECT:-}" ] || { inject >/dev/null 2>&1; i=$?; }
  revert; echo "$i $? saved_ok=${SAVED_OK:-no} $(tr '\n' ' ' <"$T/calls")${FAILS[*]:+FAILS: ${FAILS[*]}}"
  [ -z "$SAVED" ] || command rm -f "$SAVED"
)
cp "$T/orig.keep" "$F"; clean=$(sums)
got=$(corrupt_run '')
expect "corrupt-block inject and revert on the scratch file: the file is the original again" "$clean" "$(sums)"
expect "corrupt-block inject and revert: save, write, restore, drop, VALIDATE, our failures closed" \
  "0 0 saved_ok=1 tbs OFFLINE NORMAL; script script tbs ONLINE; rman VALIDATE DATAFILE 113; tbs OFFLINE NORMAL; script tbs ONLINE; drop rm saved rman VALIDATE CHECK LOGICAL DATABASE; rman CHANGE FAILURE 15021,15024 CLOSED NOPROMPT; " "$got"
ln "$F" "$T/d/second-link"
got=$(corrupt_run '')
expect "corrupt-block: a refused save leaves SAVED_OK unset and the revert writes nothing back" \
  "1 0 saved_ok=no tbs OFFLINE NORMAL; script drop rm saved rman VALIDATE CHECK LOGICAL DATABASE; rman CHANGE FAILURE 15021,15024 CLOSED NOPROMPT; " "${got%%FAILS:*}"
expect "corrupt-block: the only failure is the refused save" yes "$(case $got in *'FAILS: saving block 131 failed, nothing written: refused:'*'more than one link') echo yes ;; *) echo "no: $got" ;; esac)"
rm "$T/d/second-link"
got=$(corrupt_run 'NO_INJECT=1 TRIED=1 DROP_FAILS=1')
expect "corrupt-block: a failed drop still runs VALIDATE and closes our failures, and fails the run" \
  "- 1 saved_ok=no rman VALIDATE CHECK LOGICAL DATABASE; rman CHANGE FAILURE 15021,15024 CLOSED NOPROMPT; " "${got%%FAILS:*}"
expect "corrupt-block: the failed drop names the alert and the RMAN command" yes \
  "$(case $got in *OracleBlockCorruption*'VALIDATE CHECK LOGICAL DATABASE;'*) echo yes ;; *) echo "no: $got" ;; esac)"
expect "the scratch file is the original after the stub runs" "$clean" "$(sums)"

# --- redo-gap: the candidate's name, the rename and its revert ---
names=$(load redo-gap
  t() { if name_ok "$@"; then echo yes; else echo no; fi; }
  A=/u02/fra/CDB19/archivelog/2026_12_17
  t "$A/o1_mf_1_155_ol84dl9b_.arc" 155 /u02/fra; t "$A/o1_mf_1_155_ol84dl9b_.arc" 15 /u02/fra; t "$A/o1_mf_1_1155_ol84dl9b_.arc" 155 /u02/fra
  t /u02/oradata/CDB19/redo01.log 155 /u02/fra; t /u01/CDB19/archivelog/x/o1_mf_1_155_a_.arc 155 /u02/fra; t "" 155 /u02/fra
  t "$A/o1_mf_1_155_a b_.arc" 155 /u02/fra; t "/u02/fra/CDB19/archivelog/../x/o1_mf_1_155_a_.arc" 155 /u02/fra; t "$A/o1_mf_1_155_ol84dl9b_.arc" "" /u02/fra)
expect "only an archived log of that sequence in the recovery area is taken" "yes no no no no no no no no" "$(tr '\n' ' ' <<<"$names" | sed 's/ $//')"
eval "$(load redo-gap; declare -p HIDE SHOW | sed 's/^declare --/declare/')"
L=$T/d/o1_mf_1_155_a_.arc H=$L.obenhub-gap
echo log >"$L"; was=$(stat -c '%i %s' "$L"); clean=$(sums)
hide() { sh -c "$HIDE" _ "$L" "$H" 2>/dev/null; }
show() { sh -c "$SHOW" _ "$L" "$H" 2>/dev/null; }
expect "rename back with nothing renamed: the log, unchanged" "$was" "$(show)"
expect "rename prints the same inode and size" "$was" "$(hide)"
expect "only the new name is left" "yes" "$([ ! -e "$L" ] && [ -f "$H" ] && echo yes)"
hide; expect "a second rename is refused" 3 "$?"
expect "rename back prints the same inode and size" "$was" "$(show)"
expect "as before" "$clean" "$(sums)"
hide >/dev/null; echo other >"$L"; both=$(sums); show; expect "both names present: refused" 4 "$?"; expect "both names present: nothing touched" "$both" "$(sums)"
rm "$L"
# the net timer's script, with the environment systemd-run gives it and a dgmgrl that only prints its arguments
NET_SCRIPT=$(load redo-gap; printf '%s' "$NET_SCRIPT"); mkdir -p "$T/home/bin"
printf '#!/bin/sh\necho "dgmgrl $*"\n' >"$T/home/bin/dgmgrl"; chmod +x "$T/home/bin/dgmgrl"
net=$(env -i PATH=/usr/bin:/bin ORACLE_SID=CDB19 ORACLE_HOME="$T/home" SHOW="$SHOW" LOGF="$L" HIDDEN="$H" bash -c "$NET_SCRIPT" | tail -n 1)
expect "the net puts the log back" "yes" "$([ -f "$L" ] && [ ! -e "$H" ] && echo yes)"
expect "the net switches transport on" "dgmgrl -silent / edit database CDB19 set state='TRANSPORT-ON'" "$net"
rm "$L"; show; expect "neither name present: reported" 5 "$?"
ln -s "$N" "$L"; hide; expect "a symlink is not renamed" 3 "$?"; rm "$L"

# the revert of redo-gap from each stage of the inject: the calls that change something, in order
gap_revert() ( # SETTINGS
  load redo-gap
  rn() { case "$*" in *runuser*'mv -n -T'*) echo show >>"$T/calls"; echo "7 9" ;; *"systemctl stop"*) echo net-stop >>"$T/calls" ;; *LoadState*) printf 'not-found\nnot-found\n' ;; esac; }
  dg() { case "$2" in *"set state='"*) s=${2#*state=\'}; echo "${s%\'}" >>"$T/calls" ;; esac; }
  wait_until() { shift 2; "$@"; }
  restored() { return 0; }; checkpoint_redo() { :; }; arch_known() { echo 1; }; gap_closed() { return 0; }
  OFF_AT="" HIDDEN="" LOGF=/x FSTAT="7 9"
  eval "$1"; : >"$T/calls"; revert; echo "$? $(tr '\n' ' ' <"$T/calls")${FAILS[*]:+FAILS}"
)
expect "redo-gap revert, nothing injected" "0 " "$(gap_revert '')"
expect "redo-gap revert, only TRANSPORT-OFF" "0 TRANSPORT-ON " "$(gap_revert 'OFF_AT=1')"
expect "redo-gap revert, renamed, transport still off" "0 show TRANSPORT-ON net-stop " "$(gap_revert 'OFF_AT=1 HIDDEN=/x.h NET_TRIED=1')"
expect "redo-gap revert, gap open" "0 show TRANSPORT-ON net-stop " "$(gap_revert 'OFF_AT=1 HIDDEN=/x.h NET_TRIED=1 GAP_AT=2')"
expect "redo-gap revert, another file came back: transport on, net left armed, run fails" "1 show TRANSPORT-ON FAILS" "$(gap_revert 'OFF_AT=1 HIDDEN=/x.h NET_TRIED=1 FSTAT="8 9"')"

# the inject of redo-gap up to the rename, then the revert: a failure before the rename leaves nothing to rename back
gap_inject() ( # SETTINGS
  load redo-gap
  : >"$T/calls"
  alert_mark() { echo 0; }; transport() { echo "$1" >>"$T/calls"; }; current_seq() { echo 100; }; log_switch() { :; }; checkpoint() { :; }
  seq_online() { echo 0; }; arch_name() { echo /u02/fra/CDB19/archivelog/2026_12_17/o1_mf_1_101_abc_.arc; }; name_in_use() { echo 0; }; stby_has() { echo 0; }
  net_start() { [ -z "${NET_FAILS:-}" ] || return 1; echo "net $1" >>"$T/calls"; }
  rn() {
    [ "$2" != stat ] || { [ -z "${STAT_FAILS:-}" ] || return 1; echo "7 9"; return; }
    case "$*" in
      *'if [ -e "$2" ]'*) echo show >>"$T/calls"; echo "7 9" ;;
      *'mv -n -T'*) echo hide >>"$T/calls"; echo "7 9" ;;
      *"systemctl stop"*) echo net-stop >>"$T/calls" ;;
      *LoadState*) printf 'not-found\nnot-found\n' ;;
    esac
  }
  wait_until() { shift 2; "$@"; }; gap_covers() { :; }; gap_rows() { echo 101-101; }; dest_state() { :; }
  restored() { :; }; checkpoint_redo() { :; }; arch_known() { echo 1; }; gap_closed() { :; }
  FRA=/u02/fra FAILS=()
  eval "$1"; inject >/dev/null 2>&1; i=$?
  revert >/dev/null 2>&1; echo "$i $? $(tr '\n' ' ' <"$T/calls")${FAILS[*]:+FAILS: ${FAILS[*]}}"
)
expect "redo-gap inject, inode and size unreadable: no net, nothing to rename back" "1 0 OFF ON FAILS: cannot read inode and size of /u02/fra/CDB19/archivelog/2026_12_17/o1_mf_1_101_abc_.arc: nothing renamed" "$(gap_inject 'STAT_FAILS=1')"
expect "redo-gap inject, the net not armed: nothing renamed, the revert stops the net" "1 0 OFF ON net-stop FAILS: systemd-run of the net timer obenhub-redo-gap-net failed: nothing renamed" "$(gap_inject 'NET_FAILS=1')"
expect "redo-gap inject and revert: net armed for the new name, rename, rename back" "0 0 OFF net /u02/fra/CDB19/archivelog/2026_12_17/o1_mf_1_101_abc_.arc.obenhub-gap hide ON show ON net-stop " "$(gap_inject '')"

# rman_running reads pgrep's own status on the VM: only "rc=1" is "not running"
rr_of() ( load redo-gap; RN=$1; rn() { eval "$RN"; }; rman_running somehost; echo $? )
expect "rman_running: rc=1 is not running, rc=0 running, rc=2 or no answer unreadable" "1 0 2 2" "$(rr_of 'echo rc=1') $(rr_of 'echo rc=0') $(rr_of 'echo rc=2') $(rr_of 'return 1')"

# O6: the process check on the VM side runs here for real, with a process named exactly rman (a copy of sleep) and without
# one; pgrep sees only children of this script, because rman-test.sh (or another checkout's tests) runs rman-backup.sh in parallel
mkdir -p "$T/bin"; cp "$(command -v sleep)" "$T/bin/rman"
printf '#!/bin/sh\nexec %s -P %s "$@"\n' "$(command -v pgrep)" "$$" >"$T/bin/pgrep"; chmod +x "$T/bin/pgrep"
rr_real() ( load redo-gap; rn() { shift; PATH="$T/bin:$PATH" "$@"; }; rman_running somehost; echo $? )
expect "rman_running: no process named rman or rman-backup.sh is not running" 1 "$(rr_real)"
"$T/bin/rman" 60 & rpid=$!
sleep 0.3
expect "rman_running: a process named exactly rman is running" 0 "$(rr_real)"
kill "$rpid"; wait "$rpid" 2>/dev/null

# the corrupt-block pre-flight refuses while rman_running says an RMAN process runs on either VM (the other steps stubbed)
cb_pre() ( # RMAN_PRIMARY_STATUS RMAN_STANDBY_STATUS
  load primary-corrupt-block
  wait_cron_clear() { :; }; wait_until() { :; }; base_pre() { :; }; sync_ok() { :; }
  rman_running() { if [ "$1" = "$PRIMARY_HOST" ]; then return "$RP"; else return "$RS"; fi; }
  param() { echo STOP; }
  RP=$1 RS=$2; PRE_ERR=""; lab_precondition; echo "$? ${PRE_ERR/ on * (or/ on HOST (or}"
)
expect "corrupt-block pre-flight, RMAN runs on the primary VM: refused" "1 an RMAN process (rman or rman-backup.sh) runs on HOST (or the host cannot be read: status 0)" "$(cb_pre 0 1)"
expect "corrupt-block pre-flight, RMAN runs on the standby VM: refused" "1 an RMAN process (rman or rman-backup.sh) runs on HOST (or the host cannot be read: status 0)" "$(cb_pre 1 0)"
expect "corrupt-block pre-flight, a VM that cannot be read: refused" "1 an RMAN process (rman or rman-backup.sh) runs on HOST (or the host cannot be read: status 2)" "$(cb_pre 1 2)"
expect "corrupt-block pre-flight, no RMAN anywhere: goes on to the next check (STANDBY_FILE_MANAGEMENT)" "1 STANDBY_FILE_MANAGEMENT is 'STOP' / 'STOP', not AUTO on both" "$(cb_pre 1 1)"

# O2: the real net_start puts its argument into the timer's environment, not the global HIDDEN
ns_args() ( load redo-gap
  rn() { shift; case $1 in awk) echo /oh ;; systemd-run) echo "$*" >"$T/sd" ;; esac; }
  HIDDEN=GLOBAL-NAME; net_start ARGUMENT-NAME; cat "$T/sd" )
expect "redo-gap net_start: the timer gets the hidden name passed as argument" "1 0" "$(sd=$(ns_args); echo "$(grep -c -e '--setenv=HIDDEN=ARGUMENT-NAME ' <<<"$sd ") $(grep -c GLOBAL-NAME <<<"$sd")")"

# --- pair-down: the inject refuses to stop the primary unless the observer is proven gone ---
pd_inject() ( # PGREP: what the observer VM answers to the process check
  load pair-down
  : >"$T/calls"
  arm_net() { :; }; stop_instance() { echo "stop $1" >>"$T/calls"; return 1; }
  rn() { case "$*" in *"systemctl stop"*) echo observer-stop >>"$T/calls" ;; *pgrep*) eval "$PGREP" ;; esac; }
  PGREP=$1 FAILS=(); inject >/dev/null 2>&1; echo "$? $(tr '\n' ' ' <"$T/calls")"
)
expect "pair-down inject, the observer VM does not answer (sudo or ssh failed): the primary is not stopped" "1 observer-stop " "$(pd_inject 'return 1')"
expect "pair-down inject, ssh succeeds but prints no rc line: not proven gone, the primary is not stopped" "1 observer-stop " "$(pd_inject 'echo hello')"
expect "pair-down inject, the check itself failed (rc=2): not proven gone, the primary is not stopped" "1 observer-stop " "$(pd_inject 'echo rc=2')"
expect "pair-down inject, the observer still runs: the primary is not stopped" "1 observer-stop " "$(pd_inject 'echo rc=0')"
expect "pair-down inject, no observer process: the primary is stopped" "1 observer-stop stop CDB19 " "$(pd_inject 'echo rc=1')"

# --- pair-down: the revert against a stub pair ---
# P and S are files with the state inst_state prints; STUCK is a half stopped instance that only SHUTDOWN ABORT ends
pair_revert() ( # P S SETTINGS
  load pair-down
  echo "$1" >"$T/CDB19"; echo "$2" >"$T/CDB19_STBY"; : >"$T/calls"; rm -f "$T/obs"
  role() { if [ "$1" = CDB19 ]; then echo PRIMARY; else echo 'PHYSICAL STANDBY'; fi; }
  inst_state() { local s; s=$(cat "$T/$1"); [ "$s" != STUCK ] || return 1; echo "$s"; }
  ora_sql() {
    local q; q=$(cat)
    case $q in
      *shutdown_pending*) echo NO; return ;;
      *pdbs*) echo "PDB19=READ WRITE"; return ;;
      'SHUTDOWN ABORT') echo DOWN >"$T/$1" ;;
      'startup mount') [ "$(cat "$T/$1")" = DOWN ] || return 1; echo "MOUNTED|$(role "$1")|MOUNTED" >"$T/$1" ;;
      'alter database open;') [ -z "${NEED_OBS:-}" ] || [ -e "$T/obs" ] || { echo open-refused >>"$T/calls"; return 1; }; echo 'OPEN|PRIMARY|READ WRITE' >"$T/$1" ;;
    esac
    echo "$1:$q" >>"$T/calls"
  }
  rn() { case "$*" in *"systemctl restart"*) echo observer >>"$T/calls"; : >"$T/obs" ;; esac; }
  observer_active() { [ -e "$T/obs" ]; }
  fsfo_enabled() { return 0; }; roles_settled() { echo settled >>"$T/calls"; }; sleep() { :; }
  wait_until() { shift 2; "$@"; }
  # a deadline that passes after a few rounds
  CLOCK=0; date() { if [ "$*" = +%s ]; then CLOCK=$(($(cat "$T/clock") + 100)); echo "$CLOCK" | tee "$T/clock"; else command date "$@"; fi; }
  echo 1000 >"$T/clock"
  PDBS_BEFORE="PDB19=READ WRITE" OBS_AT="" P_STOP_AT="" S_STOP_AT=""
  eval "$3"; revert; echo "$? $(tr '\n' ' ' <"$T/calls")${FAILS[*]:+FAILS}"
)
UP='OPEN|PRIMARY|READ WRITE' SB='MOUNTED|PHYSICAL STANDBY|MOUNTED'
expect "pair-down revert, nothing injected" "0 " "$(pair_revert "$UP" "$SB" '')"
expect "pair-down revert, observer stopped only" "0 observer settled " "$(pair_revert "$UP" "$SB" 'OBS_AT=1')"
expect "pair-down revert, stage 1: mount and open, the observer last" "0 CDB19:startup mount CDB19:alter database open; observer settled " "$(pair_revert DOWN "$SB" 'OBS_AT=1 P_STOP_AT=1')"
expect "pair-down revert, stage 2: both mounted before the primary opens, the observer last" "0 CDB19:startup mount CDB19_STBY:startup mount CDB19:alter database open; observer settled " "$(pair_revert DOWN DOWN 'OBS_AT=1 P_STOP_AT=1 S_STOP_AT=1')"
expect "pair-down revert, primary stuck in its shutdown" "0 CDB19:SHUTDOWN ABORT CDB19:startup mount CDB19:alter database open; observer settled " "$(pair_revert STUCK "$SB" 'OBS_AT=1 P_STOP_AT=1')"
expect "pair-down revert, standby stuck in its shutdown" "0 CDB19_STBY:SHUTDOWN ABORT CDB19:startup mount CDB19_STBY:startup mount CDB19:alter database open; observer settled " "$(pair_revert DOWN STUCK 'OBS_AT=1 P_STOP_AT=1 S_STOP_AT=1')"
got=$(pair_revert DOWN "$SB" 'OBS_AT=1 P_STOP_AT=1 NEED_OBS=1')
expect "pair-down revert, a primary that stays mounted: the observer is not started, the run fails" "1 CDB19:startup mount FAILS" "${got//open-refused /}"
expect "pair-down revert, two open primaries (restore_roles status 2): the observer is not started, the run fails" "1 FAILS" "$(pair_revert "$UP" "$UP" 'OBS_AT=1')"

# the safety net is cancelled only on a good revert: a stub that logs the cancel
NETSTUB='cancel_net() { echo cancel-net >>"$T/calls"; }'
expect "pair-down revert, restore_roles 0 and the roles in the lab's: observer started, net cancelled (control)" "0 observer settled cancel-net " "$(pair_revert "$UP" "$SB" "OBS_AT=1; $NETSTUB; restore_roles() { return 0; }")"
expect "pair-down revert, restore_roles 0 but the roles are not the lab's: observer not started, run fails, net stays armed" "1 FAILS" "$(pair_revert "$UP" "$SB" "OBS_AT=1; $NETSTUB; restore_roles() { return 0; }; in_lab_roles() { return 1; }")"
expect "pair-down revert, restore_roles 1 although the states look like the lab's: observer not started, run fails, net stays armed" "1 FAILS" "$(pair_revert "$UP" "$SB" "OBS_AT=1; $NETSTUB; restore_roles() { return 1; }")"

# --- planned-switchover: the time without an open primary ---
gap_of() ( load planned-switchover; open_gap "$1" "$2" )
printf '%s\n' '100.0 100.4 PRIMARY|READ WRITE' '101.0 101.4 PRIMARY|READ WRITE' '102.0 102.4 PHYSICAL STANDBY|MOUNTED' '113.0 113.1 unreadable' >"$T/old"
printf '%s\n' '100.0 100.4 PHYSICAL STANDBY|MOUNTED' '110.0 110.4 PRIMARY|MOUNTED' '111.0 111.5 PRIMARY|READ WRITE' '112.0 112.5 PRIMARY|READ WRITE' >"$T/new"
expect "shortest from first closed to last not open, longest from last open to first open" "[7.6,10.5]" "$(gap_of "$T/old" "$T/new" | jq -c .no_open_primary_s)"
expect "an unreadable sample after the window is counted, the bounds stay" '[7.6,10.5] [1,0] 0' "$(gap_of "$T/old" "$T/new" | jq -r '"\(.no_open_primary_s|tojson) \(.unreadable|tojson) \(.unreadable_in_window)"')"
printf '%s\n' '100.0 100.4 PHYSICAL STANDBY|MOUNTED' '106.0 106.4 PHYSICAL STANDBY|MOUNTED' '109.0 109.4 unreadable' '111.0 111.5 PRIMARY|READ WRITE' >"$T/new3"
expect "an unreadable sample inside the window is skipped (not taken as not open) and flagged" '[3.6,10.5] [1,1] 1' "$(gap_of "$T/old" "$T/new3" | jq -r '"\(.no_open_primary_s|tojson) \(.unreadable|tojson) \(.unreadable_in_window)"')"
head -n 2 "$T/new" >"$T/new2"; expect "never seen open: null" null "$(gap_of "$T/old" "$T/new2")"
head -n 2 "$T/old" >"$T/old2"; expect "never seen closed: null" null "$(gap_of "$T/old2" "$T/new")"

# --- restore-validation-failed against a stub database ---
# The stub: $T/val holds the newest finished restore validation as "status|start epoch|seconds run"; a managed run
# writes a row only when RUN says so.
rv() ( # STUBS CALL: the scenario with stub SQL and RMAN; prints the status, the number of managed runs and the failures
  load restore-validation-failed
  : >"$T/runs"
  val_row() { echo "$1|$(($(date +%s) - $2))|7"; }
  last_validation() {
    local v s e; [ -s "$T/val" ] || return 0
    IFS='|' read -r v s e <"$T/val"; echo "$v|$(($(date +%s) - s))|$e"
  }
  put() { echo "$1|$(($(date +%s) - ${2:-0}))|7" >"$T/val"; }
  wait_until() { shift 2; "$@"; }; sleep() { :; }
  run_validate() { echo run >>"$T/runs"; RUN; }
  RUN() { put COMPLETED; }
  put FAILED 10
  eval "$1"
  FAILS=()
  eval "$2" >/dev/null 2>&1; echo "$? $(wc -l <"$T/runs")${FAILS[*]:+ FAILS}"
)
expect "restore-validation revert without an inject runs nothing" "0 0" "$(rv '' revert)"
expect "restore-validation revert: one managed validation that completes" "0 1" "$(rv 'TRIED=1' revert)"
expect "restore-validation revert: COMPLETED WITH WARNINGS counts" "0 1" "$(rv 'TRIED=1; RUN() { put "COMPLETED WITH WARNINGS"; }' revert)"
expect "restore-validation revert: a run that found the lock held is run again" "0 2" "$(rv 'TRIED=1; RUN() { [ "$(wc -l <"$T/runs")" -lt 2 ] || put COMPLETED; }' revert)"
expect "restore-validation revert: three runs that leave no row fail the run" "1 3 FAILS" "$(rv 'TRIED=1; RUN() { :; }' revert)"
expect "restore-validation revert: an earlier success does not stand for the revert's run" "1 3 FAILS" "$(rv 'TRIED=1; put COMPLETED 500; RUN() { :; }' revert)"
expect "restore-validation revert: a validation that ran and failed is not run again" "1 1 FAILS" "$(rv 'TRIED=1; RUN() { put FAILED; }' revert)"
rvp() ( # STUBS: the pre-flight with the shared one stubbed; prints the status and the refusal
  load restore-validation-failed
  base_pre() { :; }; wait_cron_clear() { :; }; bk_script_present() { :; }; cron_clear() { :; }
  rn() { [ -z "${NO_KIND:-}" ]; }
  ora_sql() { cat >/dev/null; echo "${RESET:-yes}"; }
  last_validation() { echo "${NEWEST-COMPLETED|100|7}"; }
  val_series() { echo "${SERIES-0}"; }
  eval "$1"; PRE_ERR=""; lab_precondition; echo "$? $PRE_ERR"
)
rvp_is() { local d=$1 want=$2 got; got=$(rvp "$3"); case $got in "$want"*) ok "$d" ;; *) expect "$d" "$want" "$got" ;; esac; }
rvp_is "restore-validation pre-flight: a completed validation and a 0 series pass" "0 " ''
rvp_is "restore-validation pre-flight: a managed script without the kind is refused" "1 /home/oracle/scripts/rman-backup.sh" 'NO_KIND=1'
rvp_is "restore-validation pre-flight: no validation on record is refused" "1 the newest restore validation of CDB19 is 'none on record'" 'NEWEST='
rvp_is "restore-validation pre-flight: a failed newest validation is refused" "1 the newest restore validation of CDB19 is 'FAILED|" 'NEWEST="FAILED|10|1"'
rvp_is "restore-validation pre-flight: an old RESETLOGS is refused" "1 the RESETLOGS of CDB19 is not within" 'RESET=no'
rvp_is "restore-validation pre-flight: no series from the receiver is refused" "1 the receiver does not report" 'SERIES='
rvi() ( # RMAN_OUTPUT CODES_IN_LOG: inject against a stub; prints the status and whether it failed the run
  load restore-validation-failed
  OUT=$1 CODES=$2
  ora_sh() { echo "$OUT"; }
  rn() { tr ' ' '\n' <<<"$CODES"; }
  last_validation() { echo "${NEWEST-FAILED|1|1}"; }
  wait_until() { shift 2; "$@"; }
  FAILS=(); eval "${3:-}"; inject >/dev/null 2>&1; echo "$?${FAILS[*]:+ FAILS}"
)
expect "restore-validation inject: rc 1, RMAN-20207 and a FAILED row" "0" "$(rvi 'rman rc=1' 'RMAN-00571 RMAN-20207')"
expect "restore-validation inject: an RMAN run that returned 0 fails the run" "1 FAILS" "$(rvi 'rman rc=0' 'RMAN-20207')"
expect "restore-validation inject: a held lock (no status) fails the run" "1 FAILS" "$(rvi 'lock held' '')"
expect "restore-validation inject: another error than RMAN-20207 fails the run" "1 FAILS" "$(rvi 'rman rc=1' 'RMAN-06023')"
expect "restore-validation inject: no FAILED row fails the run" "1 FAILS" "$(rvi 'rman rc=1' 'RMAN-20207' 'NEWEST="COMPLETED|500|7"')"

# --- the managed cron times the scenarios keep clear of: the restore validation at 02:45 is one of them ---
near() ( load restore-validation-failed; BK_NEAR_BEFORE=8 BK_NEAR_AFTER=15; cron_near "$1"; echo $? )
expect "cron_near: 02:37 to 03:00 is near the validation, 02:36 and 03:01 are not" "1 0 0 1" "$(near 156) $(near 157) $(near 180) $(near 181)"
due() ( load restore-validation-failed; lib="lib-roles"; . "$T/lab/oracle/scenarios/$lib.sh"; host_minute_of_day() { echo 150; }; next_backup_due )
expect "next_backup_due at 02:30 names the validation" 15 "$(due)"
exit "$fail"
