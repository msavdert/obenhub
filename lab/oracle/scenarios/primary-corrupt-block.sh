#!/usr/bin/env bash
# Scenario primary-corrupt-block: ONE block of a lab-only tablespace of PDB19 on the CDB19 primary is corrupted on disk, then found by RMAN. First passed on 2026-12-04 (run 2026-12-04T02:40:18Z, no suite); reviewed, narrowed and moved into suite.txt on 2026-12-17 (what can be written is tested by lab/oracle/scripts/scenario-parts-test.sh on scratch files).
# Steps (SQL as sysdba and RMAN as oracle through ssh, like tablespace-full; the file is touched on the primary VM only, by the oracle user): create the tablespace OBENHUB_CORRUPT (one datafile of 10 MB, no autoextend, in the directory of the PDB's datafiles), the user OBENHUB_CORRUPT_OWNER and a table of 100 rows; CHECKPOINT; read the rowid block of the first row; ALTER TABLESPACE OFFLINE NORMAL (the file is closed, its buffers are gone from the cache and no redo needs to be applied to bring it back) and read the status back; copy that one block aside (SAVE_BLOCK) and, only once the copy holds the block, overwrite 16 bytes inside it with 0xFF (WRITE_BLOCK below; the 16 bytes start 100 bytes into the block, which is meant to leave the block header alone: the byte layout of an 8 KB block header stays unverified); ALTER TABLESPACE ONLINE; RMAN VALIDATE DATAFILE <file#> on the primary, which reads the file from disk and records the bad block in V$DATABASE_BLOCK_CORRUPTION. Nothing reads the table afterwards (a SELECT of the corrupt block raises ORA-01578 and is expected to add an ADR incident and a data failure: unverified, deliberately not done).
# What can be written: SAVE_BLOCK only writes a mktemp file under /tmp/obenhub-corrupt-block. and never the datafile; all three scripts refuse (exit 3, nothing written) unless the saved-block path is such a file, not the datafile itself (same path, or same device and inode), and the datafile path is a regular file named obenhub_corrupt01.dbf, no symlink, with one link, a size that is a whole number of 8192-byte blocks, the block number is 1 to 7 digits without a leading zero and at least 3 and the whole block lies inside the file; SAVE_BLOCK also requires the text of the table's rows in the block (so it is the table's block and not another one), WRITE_BLOCK a saved copy equal to the block. dd gets conv=notrunc,nocreat and a count, so it can neither create nor shorten a file, and the block bound keeps it from extending one. After the write the checksums of everything before and after the 16 bytes and the file size are compared with the ones before; a difference fails the run. The name itself is built from the directory of PDB19's system01.dbf and is unknown to both databases and absent on both VMs before the run (guard); V$DATAFILE must tie it to the tablespace OBENHUB_CORRUPT before the write.
# Expectation, derived from packs/oracledb-dg/rules.yml and queries.yaml: the sql_query receiver (C##OBENHUB_DG as SYSDG, 15 s) reports oracledb.block_corruption.count 1 for CDB19 and OracleBlockCorruption (hold 2m, critical) fires for CDB19. Allowed, not required: OracleDataFailureOpen (hold 5 m; RMAN VALIDATE opened 2 data failures in the runs of 2026-12-04 02:40 UTC and 2026-12-17, and in the second it was pending for about 300 s before the revert closed them; the run records the count of open failures). OracleDiagIncidentNew is no longer allowed: neither run raised an incident (V$DIAG_INCIDENT count unchanged; nothing reads the block). Any other alert is reported as unexpected. The standby's file is not written (no redo describes the write, so its copy of the datafile is intact), but the tablespace create and drop and the file go to it as redo and managed recovery, and the lab standby is MOUNTED, so no automatic block media recovery repairs the block (it needs an open standby with Active Data Guard, reasoning; the block stayed corrupt until the revert in the runs of 2026-12-04 and 2026-12-17; the run records OPEN_MODE of the standby).
# Guard: the shared pre-flight and, on top, the pair SYNCHRONIZED, STANDBY_FILE_MANAGEMENT AUTO on both databases, PDB19 READ WRITE, neither the tablespace, the user nor the datafile on either VM, no OPEN data failure and no row in V$DATABASE_BLOCK_CORRUPTION on the primary (so every failure or row at the end is ours), the receiver already reporting oracledb.block_corruption.count 0 for CDB19 (mise run lab:oracle:collector), db_block_size 8192 (the offsets are computed from it, read from the database), no managed backup cron job within the run window and no RMAN process on either VM (lib-backup.sh, as fsfo-failover.sh) and Alertmanager clean.
# Revert: from the shared exit trap, idempotent, three attempts. Only when the tablespace is verified OFFLINE (read from DBA_TABLESPACES after OFFLINE NORMAL) and SAVE_BLOCK succeeded is the saved block written back (RESTORE_BLOCK, same refusals) and the tablespace put ONLINE; otherwise nothing is restored and the tablespace is only dropped. The saved copy is a mktemp file of the oracle user on the primary VM, removed in the revert after a good drop. Then DROP USER ... CASCADE and DROP TABLESPACE ... INCLUDING CONTENTS AND DATAFILES (a drop that fails three times fails the run with the commands to run by hand, and the steps below still run), then RMAN VALIDATE CHECK LOGICAL DATABASE so that the controlfile row of the dropped file is cleared (it did in the runs of 2026-12-04 and 2026-12-17), then RMAN CHANGE FAILURE <ids> CLOSED NOPROMPT for the OPEN rows of V$IR_FAILURE whose description names our datafile (the two that VALIDATE opened named it on 2026-12-04; a failure of another file is never closed, it fails the run), and the pair is checked healthy. A row that stays in V$DATABASE_BLOCK_CORRUPTION, or a failure that stays OPEN, is recorded in FAILS with its text, for the first the warning that the critical alert stays firing and the RMAN command to run; nothing is edited in the controlfile by hand.
# shellcheck disable=SC1091,SC2016,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-backup.sh"

EXPECT=("OracleBlockCorruption:$PRIMARY_SID")
ALLOW=("OracleDataFailureOpen:$PRIMARY_SID")
DETECT_DEADLINE=420
HOLD_AFTER_DETECT=30
# longest run assumed when looking for a backup cron job near the run (minutes;
# assumption, the first run records the real duration): a managed backup that
# starts mid-run would read the datafile too and could change the corruption
# view or collide with the RMAN commands here
# worst case: detect 420 s + hold + revert waits 60+180+300 s + VALIDATE (up to 900 s) = about 25 min
RUN_WINDOW=30
BK_NEAR_BEFORE=$RUN_WINDOW
# wait for the whole window to pass, as fsfo-failover.sh does
BK_WAIT_CLEAR=$(((BK_NEAR_BEFORE + BK_NEAR_AFTER + 1) * 60))

PDB=PDB19
TS=OBENHUB_CORRUPT
OWNER=OBENHUB_CORRUPT_OWNER
TBL=CORRUPT_T
# the saved block is a mktemp file on the primary VM (created in inject, not at a fixed path)
SAVED=""

TRIED="" CREATE_AT="" CORRUPT_AT="" REVERT_AT=""
DF_DIR="" DF=""
BS="" BLK="" FNO="" SAVED_OK=""
SFM_P="" SFM_S=""
CORR_ROWS=null IR_BEFORE=null IR_DURING=null INC_BEFORE=null INC_DURING=null CORR_AFTER=null IR_AFTER=null STBY_OPEN=""

param() { ora_sql "$1" <<<"SELECT value FROM v\$parameter WHERE name = '$2';" | tr -d '[:space:]'; }
ts_count() { in_pdb <<<"SELECT COUNT(*) FROM dba_tablespaces WHERE tablespace_name = '$TS';" | tr -d '[:space:]'; }
user_count() { in_pdb <<<"SELECT COUNT(*) FROM dba_users WHERE username = '$OWNER';" | tr -d '[:space:]'; }
df_known() { ora_sql "$1" <<<"SELECT COUNT(*) FROM v\$datafile WHERE name = '$DF';" | tr -d '[:space:]'; }
# absent: no file and no symlink under the name (test -e follows a symlink, so a dangling one would pass as absent)
file_absent() { rn "$1" test ! -e "$DF" -a ! -L "$DF"; }
corrupt_blocks() { ora_sql "$PRIMARY_SID" <<<'SELECT NVL(SUM(blocks), 0) FROM v$database_block_corruption;' | tr -d '[:space:]'; }
open_failures() { ora_sql "$PRIMARY_SID" <<<"SELECT COUNT(*) FROM v\$ir_failure WHERE status = 'OPEN';" | tr -d '[:space:]'; }
# our own OPEN failures: ids whose description names the lab datafile, comma separated
our_failures() { ora_sql "$PRIMARY_SID" <<<"SELECT failure_id FROM v\$ir_failure WHERE status = 'OPEN' AND INSTR(description, '$DF') > 0 ORDER BY failure_id;" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//; s/ /,/g'; }
failure_texts() { ora_sql "$PRIMARY_SID" <<<"SELECT failure_id || ' ' || SUBSTR(description, 1, 200) FROM v\$ir_failure WHERE status = 'OPEN';" | tr -s '\n' ';'; }
incidents() { ora_sql "$PRIMARY_SID" <<<'SELECT COUNT(*) FROM v$diag_incident;' | tr -d '[:space:]'; }
# rman_cmd 'command;': one RMAN command on the primary as oracle, OS authentication
rman_cmd() { ora_sh "$PRIMARY_SID" "rman target / <<'EOF'
$1
EOF"; }
# the block of the first row and the file numbers, read once the table exists
locate_block() {
  local out
  out=$(in_pdb <<<"SELECT DBMS_ROWID.ROWID_BLOCK_NUMBER(r) || ' ' || (SELECT file# FROM v\$datafile WHERE name = '$DF') FROM (SELECT MIN(rowid) r FROM $OWNER.$TBL);" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//')
  read -r BLK FNO <<<"$out"
  [[ $BLK =~ ^[0-9]+$ && $FNO =~ ^[0-9]+$ ]]
}
# the status of the tablespace, and whether V$DATAFILE ties file FNO and the path to it
ts_status() { in_pdb <<<"SELECT status FROM dba_tablespaces WHERE tablespace_name = '$TS';" | tr -d '[:space:]'; }
df_is_ours() { [ "$(in_pdb <<<"SELECT COUNT(*) FROM v\$datafile d JOIN v\$tablespace t ON t.ts# = d.ts# AND t.con_id = d.con_id WHERE d.file# = $FNO AND d.name = '$DF' AND t.name = '$TS';" | tr -d '[:space:]')" = 1 ]; }
# the scripts that touch a file, run as oracle on the primary VM: FILE BLOCK SAVED. Exit 3: refused, nothing written.
# SAVE_BLOCK copies the block into SAVED (only SAVED is written), WRITE_BLOCK changes 16 bytes of it in FILE once SAVED
# holds that block, RESTORE_BLOCK writes SAVED back.
BLOCK_CHECKS='
f=$1 b=$2 s=$3 bs=8192
no() { echo "refused: $1" >&2; exit 3; }
[ "${f##*/}" = obenhub_corrupt01.dbf ] || no "not the lab datafile: $f"
case $b in "" | *[!0-9]* | 0* | ????????*) no "block is no number of 1 to 7 digits: $b" ;; esac
[ "$b" -ge 3 ] || no "block $b is too close to the file header"
[ ! -L "$f" ] && [ -f "$f" ] || no "$f is not a regular file"
[ "$(stat -c %h -- "$f")" = 1 ] || no "$f has more than one link"
size=$(stat -c %s -- "$f")
[ $((size % bs)) = 0 ] || no "the size $size is no whole number of blocks"
[ $(((b + 1) * bs)) -le "$size" ] || no "block $b lies outside the file ($size bytes)"
case $s in /tmp/obenhub-corrupt-block.*) ;; *) no "the saved block is not a /tmp/obenhub-corrupt-block.* file: $s" ;; esac
case ${s#/tmp/obenhub-corrupt-block.} in "" | *[!A-Za-z0-9]*) no "the saved block is not a /tmp/obenhub-corrupt-block.* file: $s" ;; esac
[ ! -L "$s" ] && [ -f "$s" ] || no "no file for the saved block: $s"
[ "$s" != "$f" ] && [ "$(stat -c %d:%i -- "$s")" != "$(stat -c %d:%i -- "$f")" ] || no "the saved block is the datafile itself: $s"
'
SAVE_BLOCK="$BLOCK_CHECKS"'
dd if="$f" of="$s" bs="$bs" skip="$b" count=1 status=none || no "saving the block failed"
[ "$(stat -c %s -- "$s")" = "$bs" ] || no "the saved block is not $bs bytes"
grep -q "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" "$s" || no "block $b does not hold the rows of the lab table"
echo saved
'
WRITE_BLOCK="$BLOCK_CHECKS"'
off=$((b * bs + 100))
around() { head -c "$off" -- "$f" | sha256sum; tail -c "+$((off + 17))" -- "$f" | sha256sum; stat -c %s -- "$f"; }
[ "$(stat -c %s -- "$s")" = "$bs" ] || no "the saved block is not $bs bytes"
dd if="$f" bs="$bs" skip="$b" count=1 status=none | cmp -s - "$s" || no "block $b is not the saved one"
before=$(around)
printf "\\377\\377\\377\\377\\377\\377\\377\\377\\377\\377\\377\\377\\377\\377\\377\\377" | dd of="$f" bs=1 count=16 seek="$off" conv=notrunc,nocreat status=none || exit 1
[ "$(around)" = "$before" ] || { echo "bytes outside the 16 changed" >&2; exit 4; }
echo "16 bytes at $off"
'
RESTORE_BLOCK="$BLOCK_CHECKS"'
[ "$(stat -c %s -- "$s")" = "$bs" ] || no "the saved block is not $bs bytes"
dd if="$s" of="$f" bs="$bs" seek="$b" count=1 conv=notrunc,nocreat status=none || exit 1
[ "$(stat -c %s -- "$f")" = "$size" ] || { echo "the file size changed" >&2; exit 4; }
dd if="$f" bs="$bs" skip="$b" count=1 status=none | cmp -s - "$s" || { echo "the block is not the saved one" >&2; exit 4; }
'
as_oracle() { rn "$PRIMARY_HOST" runuser -u oracle -- "$@"; }
tbs() { in_pdb >/dev/null <<<"ALTER TABLESPACE $TS $1;"; }
drop_all() {
  in_pdb >/dev/null <<SQL
DECLARE
  n NUMBER;
BEGIN
  SELECT COUNT(*) INTO n FROM dba_users WHERE username = '$OWNER';
  IF n > 0 THEN EXECUTE IMMEDIATE 'DROP USER $OWNER CASCADE'; END IF;
  SELECT COUNT(*) INTO n FROM dba_tablespaces WHERE tablespace_name = '$TS';
  IF n > 0 THEN EXECUTE IMMEDIATE 'DROP TABLESPACE $TS INCLUDING CONTENTS AND DATAFILES'; END IF;
END;
/
SQL
}
gone() { [ "$(ts_count)" = 0 ] && [ "$(user_count)" = 0 ] && file_absent "$PRIMARY_HOST"; }
stby_gone() { file_absent "$STANDBY_HOST" && [ "$(df_known "$STANDBY_SID")" = 0 ]; }

eval "$(declare -f lab_precondition | sed '1s/^lab_precondition/base_pre/')"
lab_precondition() {
  local s a
  # first, so that every state read below is from the start of the run
  wait_cron_clear || { PRE_ERR=${PRE_ERR:-"a managed backup cron job fires within ${BK_NEAR_BEFORE} minutes before to ${BK_NEAR_AFTER} after now (VM clock) after ${BK_WAIT_CLEAR}s of waiting"}; return 1; }
  wait_until "$SETTLE_TIMEOUT" "only Watchdog active in Alertmanager" am_clean || { PRE_ERR="Alertmanager not clean after the backup window: $(am_active | tr '\n' ' ')"; return 1; }
  base_pre || return 1
  sync_ok || { PRE_ERR="the pair is not SYNCHRONIZED"; return 1; }
  # a running RMAN job may read the block or the file while it is changed (rman_running, lib-backup.sh)
  for s in "$PRIMARY_HOST" "$STANDBY_HOST"; do
    rman_running "$s"; a=$?
    [ "$a" = 1 ] || { PRE_ERR="an RMAN process (rman or rman-backup.sh) runs on $s (or the host cannot be read: status $a)"; return 1; }
  done
  SFM_P=$(param "$PRIMARY_SID" standby_file_management); SFM_S=$(param "$STANDBY_SID" standby_file_management)
  { [ "$SFM_P" = AUTO ] && [ "$SFM_S" = AUTO ]; } || { PRE_ERR="STANDBY_FILE_MANAGEMENT is '$SFM_P' / '$SFM_S', not AUTO on both"; return 1; }
  BS=$(param "$PRIMARY_SID" db_block_size)
  [ "$BS" = 8192 ] || { PRE_ERR="db_block_size is '$BS', not 8192"; return 1; }
  s=$(ora_sql "$PRIMARY_SID" <<<"SELECT open_mode FROM v\$containers WHERE name = '$PDB';" | tr -d '\r')
  [ "$s" = 'READ WRITE' ] || { PRE_ERR="$PDB on $PRIMARY_SID is '$s', not READ WRITE"; return 1; }
  DF_DIR=$(ora_sql "$PRIMARY_SID" <<<"SELECT SUBSTR(d.name, 1, INSTR(d.name, '/', -1) - 1) FROM v\$datafile d JOIN v\$containers c ON c.con_id = d.con_id WHERE c.name = '$PDB' AND d.name LIKE '%/system01.dbf';" | tr -d '[:space:]')
  [[ $DF_DIR =~ ^/[A-Za-z0-9_/.-]+$ ]] || { PRE_ERR="cannot read the datafile directory of $PDB"; return 1; }
  DF="$DF_DIR/obenhub_corrupt01.dbf"
  for s in "$PRIMARY_HOST" "$STANDBY_HOST"; do
    file_absent "$s" || { PRE_ERR="$DF already exists on $s"; return 1; }
    rn "$s" test -d "$DF_DIR" || { PRE_ERR="$DF_DIR does not exist on $s"; return 1; }
  done
  [ "$(ts_count)" = 0 ] && [ "$(user_count)" = 0 ] || { PRE_ERR="tablespace $TS or user $OWNER already exists in $PDB"; return 1; }
  [ "$(df_known "$PRIMARY_SID")" = 0 ] && [ "$(df_known "$STANDBY_SID")" = 0 ] || { PRE_ERR="$DF is already known to a database"; return 1; }
  [ "$(corrupt_blocks)" = 0 ] || { PRE_ERR="V\$DATABASE_BLOCK_CORRUPTION on $PRIMARY_SID is not empty"; return 1; }
  IR_BEFORE=$(open_failures); [ "$IR_BEFORE" = 0 ] || { PRE_ERR="V\$IR_FAILURE on $PRIMARY_SID holds $IR_BEFORE OPEN rows: close them first"; return 1; }
  INC_BEFORE=$(incidents)
  [ "$(vm_query "count(last_over_time(oracledb.block_corruption.count{service.instance.id=\"$PRIMARY_SID\"}[1m]) == 0)")" = 1 ] || { PRE_ERR="VictoriaMetrics does not hold oracledb.block_corruption.count 0 for $PRIMARY_SID (queries.yaml deployed? lab:oracle:collector)"; return 1; }
  STBY_OPEN=$(ora_sql "$STANDBY_SID" <<<'SELECT open_mode FROM v$database;' | tr -d '\r')
  log "datafile $DF; standby open mode '$STBY_OPEN'; open failures $IR_BEFORE, incidents $INC_BEFORE"
}

inject() {
  local out
  TRIED=1; CREATE_AT=$(date +%s)
  in_pdb >/dev/null <<SQL || { FAILS+=("creating $TS, $OWNER or $TBL failed"); return 1; }
CREATE TABLESPACE $TS DATAFILE '$DF' SIZE 10M AUTOEXTEND OFF;
CREATE USER $OWNER NO AUTHENTICATION QUOTA UNLIMITED ON $TS;
CREATE TABLE $OWNER.$TBL (id NUMBER, pad VARCHAR2(500)) TABLESPACE $TS;
INSERT INTO $OWNER.$TBL SELECT level, RPAD('x', 500, 'x') FROM dual CONNECT BY level <= 100;
COMMIT;
ALTER SYSTEM CHECKPOINT;
SQL
  locate_block || { FAILS+=("cannot read the block and file number of $OWNER.$TBL: '$BLK' '$FNO'"); return 1; }
  [ "$BLK" -ge 3 ] || { FAILS+=("block $BLK of the first row is too close to the file header"); return 1; }
  df_is_ours || { FAILS+=("V\$DATAFILE does not tie file $FNO, $DF and $TS together: nothing was corrupted"); return 1; }
  log "block $BLK of file $FNO (byte offset $((BLK * BS))) of $DF"
  SAVED=$(as_oracle mktemp /tmp/obenhub-corrupt-block.XXXXXX | tr -d '\r') && [[ $SAVED =~ ^/tmp/obenhub-corrupt-block\.[A-Za-z0-9]+$ ]] || { SAVED=""; FAILS+=("mktemp on $PRIMARY_HOST failed"); return 1; }
  tbs 'OFFLINE NORMAL' || { FAILS+=("ALTER TABLESPACE $TS OFFLINE NORMAL failed"); return 1; }
  [ "$(ts_status)" = OFFLINE ] || { FAILS+=("$TS is not OFFLINE after OFFLINE NORMAL: nothing was corrupted"); return 1; }
  CORRUPT_AT=$(date +%s)
  out=$(as_oracle sh -c "$SAVE_BLOCK" _ "$DF" "$BLK" "$SAVED" 2>&1) && [ "$out" = saved ] || { FAILS+=("saving block $BLK failed, nothing written: $out"); return 1; }
  # only a block that was saved is ever written back (RESTORE_BLOCK refuses a short copy as well)
  SAVED_OK=1
  out=$(as_oracle sh -c "$WRITE_BLOCK" _ "$DF" "$BLK" "$SAVED" 2>&1) || { FAILS+=("writing into block $BLK failed: $out"); return 1; }
  log "written: $out; every other byte and the size of the file are unchanged"
  tbs ONLINE || { FAILS+=("ALTER TABLESPACE $TS ONLINE failed after the write"); return 1; }
  # RMAN exits 5 on a corrupt file ("validate found one or more corrupt blocks", run of 2026-12-04 02:40 UTC);
  # the verdict is the V$DATABASE_BLOCK_CORRUPTION row below, the exit code is only logged
  local vout vrc=0
  vout=$(rman_cmd "VALIDATE DATAFILE $FNO;" 2>&1) || vrc=$?
  log "RMAN VALIDATE DATAFILE $FNO exit $vrc; error and corruption lines: $(grep -E 'RMAN-[0-9]|ORA-[0-9]|FAILED|corrupt' <<<"$vout" | head -8 | tr -s '[:space:]' ' ')"
  CORR_ROWS=$(corrupt_blocks)
  log "V\$DATABASE_BLOCK_CORRUPTION blocks after VALIDATE: $CORR_ROWS"
  [ "$CORR_ROWS" -ge 1 ] 2>/dev/null || { FAILS+=("VALIDATE did not record the corrupt block (blocks: '$CORR_ROWS')"); return 1; }
  IR_DURING=$(open_failures); INC_DURING=$(incidents)
  log "open data failures: $(failure_texts)"
}

revert() {
  local rc=0
  [ -n "$TRIED" ] || return 0
  REVERT_AT=$(date +%s)
  if [ "$(ts_count)" = 1 ] && [ -n "$SAVED_OK" ]; then
    # offline normal again, so that the file is closed while the saved block goes back;
    # the block is written only when the tablespace is verified OFFLINE, a write under an open file is not safe
    tbs 'OFFLINE NORMAL' || log "OFFLINE NORMAL before the restore failed (already offline?)"
    if [ "$(ts_status)" = OFFLINE ]; then
      as_oracle sh -c "$RESTORE_BLOCK" _ "$DF" "$BLK" "$SAVED" || { FAILS+=("writing the saved block back failed"); rc=1; }
      tbs ONLINE || { FAILS+=("ALTER TABLESPACE $TS ONLINE failed in the revert"); rc=1; }
    else
      log "tablespace $TS is not verified OFFLINE: the saved block is not written back, the tablespace is only dropped"
    fi
  fi
  # a failed drop does not end the revert: the VALIDATE, the failures of our file and the checks below still run
  local dropped=""
  if retry drop_all; then
    dropped=1
  else
    FAILS+=("dropping $OWNER and $TS failed three times: OracleBlockCorruption may stay firing. In $PDB as sysdba: DROP USER $OWNER CASCADE; DROP TABLESPACE $TS INCLUDING CONTENTS AND DATAFILES; then as oracle on $PRIMARY_HOST: rman target / and VALIDATE CHECK LOGICAL DATABASE; (the saved block ${SAVED:-(none)} is kept on $PRIMARY_HOST)"); rc=1
  fi
  if [ -n "$dropped" ]; then
    wait_until 60 "$TS, $OWNER and the datafile gone on the primary" gone || { FAILS+=("$TS, $OWNER or $DF still present on the primary 60 s after the drop"); rc=1; }
    [ -z "$SAVED" ] || rn "$PRIMARY_HOST" rm -f "$SAVED"
    log_switch || true
    wait_until 180 "the datafile gone on the standby" stby_gone || { FAILS+=("$DF still present or known on $STANDBY_SID 180 s after the drop"); rc=1; }
  fi
  # the controlfile row outlives the dropped tablespace until RMAN reads the database again;
  # VALIDATE clears the V$DATABASE_BLOCK_CORRUPTION row (run of 2026-12-04 02:40 UTC)
  # (the first run shows whether it does and how long it takes)
  # a whole-database VALIDATE reads every datafile: the default 180 s REMOTE_TIMEOUT is too short
  # (the level backup took 326 s, lib-backup.sh), so it gets 900 s like run_arch_backup
  ( REMOTE_TIMEOUT=900; rman_cmd 'VALIDATE CHECK LOGICAL DATABASE;' >/dev/null ) || { FAILS+=("RMAN VALIDATE CHECK LOGICAL DATABASE in the revert failed: as oracle on $PRIMARY_HOST run rman target / then VALIDATE CHECK LOGICAL DATABASE;"); rc=1; }
  local of; of=$(our_failures)
  # only a list of numbers closes failures: an error text from a failed query must not reach RMAN
  if [[ $of =~ ^[0-9]+(,[0-9]+)*$ ]]; then
    log "data failures of $DF left open after the drop: closing $of"
    rman_cmd "CHANGE FAILURE $of CLOSED NOPROMPT;" >/dev/null || log "RMAN CHANGE FAILURE $of CLOSED returned an error; the verdict is V\$IR_FAILURE below"
  fi
  CORR_AFTER=$(corrupt_blocks); IR_AFTER=$(open_failures)
  [ "$CORR_AFTER" = 0 ] || { FAILS+=("V\$DATABASE_BLOCK_CORRUPTION on $PRIMARY_SID still holds '$CORR_AFTER' blocks after the revert: the critical alert OracleBlockCorruption STAYS FIRING. Run as oracle on $PRIMARY_HOST: rman target / then VALIDATE CHECK LOGICAL DATABASE; and check SELECT * FROM v\$database_block_corruption; (no hand edit of the controlfile)"); rc=1; }
  [ "$IR_AFTER" = 0 ] || { FAILS+=("V\$IR_FAILURE still holds $IR_AFTER OPEN rows after the revert: $(failure_texts)"); rc=1; }
  wait_until 300 "pair healthy" healthy_pair || { FAILS+=("pair not healthy after the revert"); rc=1; }
  return "$rc"
}

extra_checks() {
  local a=$CORRUPT_AT b=$REVERT_AT hb
  [ -n "$a" ] && [ -n "$b" ] || return 0
  hb=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 15) || hb=null
  # every --argjson value must be a number or null: an ora_sql error text would break jq
  local v
  for v in CORR_ROWS IR_BEFORE IR_DURING IR_AFTER INC_BEFORE INC_DURING CORR_AFTER; do
    [[ ${!v} =~ ^[0-9]+$ ]] || printf -v "$v" null
  done
  [[ $hb == null || $hb =~ ^[\{\[] ]] || hb=null
  EXTRA_JSON=$(jq -n -c --argjson a "$a" --argjson b "$b" --argjson hb "${hb:-null}" \
    --argjson blocks "${CORR_ROWS:-null}" --argjson ir0 "${IR_BEFORE:-null}" --argjson ir1 "${IR_DURING:-null}" --argjson ir2 "${IR_AFTER:-null}" \
    --argjson i0 "${INC_BEFORE:-null}" --argjson i1 "${INC_DURING:-null}" --argjson c2 "${CORR_AFTER:-null}" \
    --arg pdb "$PDB" --arg ts "$TS" --arg so "$STBY_OPEN" --arg blk "$BLK" --arg fno "$FNO" \
    '{pdb: $pdb, tablespace: $ts, file_no: $fno, block: $blk, corrupt_epoch: $a, revert_epoch: $b, corrupt_s: ($b - $a), heartbeat_primary: $hb,
      corrupt_blocks: {after_validate: $blocks, after_revert: $c2},
      open_failures: {before: $ir0, during: $ir1, after_revert: $ir2}, incidents: {before: $i0, during: $i1}, standby_open_mode: $so}')
  log "extra: $EXTRA_JSON"
}
run_scenario primary-corrupt-block
