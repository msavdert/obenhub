#!/usr/bin/env bash
# Scenario slow-redo-and-reads: on the CDB19 primary (ora-au-lab only) the redo writers LGWR and LGnn are moved to a lab cgroup whose io.max caps WRITE operations on the device of /u02 (the redo logs and data files of CDB19 are there), and a second transient unit reads cold blocks of a lab table through a read cap, while three sessions commit one row at a time and two sessions read single blocks at random. A commit then waits for a throttled redo write (log file sync), a read waits for a throttled read (db file sequential read), and the scenario expects OracleCommitLatencyHigh and OracleSingleBlockReadSlow (ADR 0010 tier 2, groups 1 and 2). The standby, the observer and the other databases of the VM (CDB19B and CDB26 have their own processes and are never listed) are not touched.
# Why a cgroup and not a heavier load: the redo logs and data files are opened with O_DSYNC and no O_DIRECT (filesystemio_options none, read 2026-12-06 from /proc/<lgwr>/fdinfo), so LGWR writes are synchronous buffered writes, and io.max throttles them in the cgroup of the writing process (dd test 2026-12-06: 40 writes of 8 KB 0.5 s unthrottled, 2.0 s at wiops=20; on CDB26, which has no standby and no fast-start failover, 100 commits of 9 ms became 198 ms at wiops=10). The cgroup is a top-level directory of the cgroup v2 tree (not a systemd unit: stopping a unit kills every process in its cgroup, and LGWR must never be one of them); systemd keeps the io controller enabled for it as long as the transient unit with IOAccounting runs.
# Bound: wiops=$WIOPS (20) on the whole /u02 device for LGWR and the LGnn workers only. A redo write is at most log_buffer (7258112 bytes on CDB19, read 2026-12-06) cut into bios of at most max_sectors_kb of the device (1280 KB, read from /sys/block/dm-3/queue), that is at most 6 bios or 0.3 s at the cap, and LGWR does not issue the next write before the last one completed, so the queue is at most one write (two with a worker group) long: well under 1 s. Measured in the trial of 2026-12-06: 5263 write bios in 266 s for 3946 log file parallel write waits, about 1.3 bios per write. Reaching the 30 s fast-start failover threshold (read with dgmgrl on 2026-12-05) would take 600 queued bios, 100 full-buffer writes at once, which one LGWR cannot have outstanding. The pre-flight refuses a run while redo is being generated at more than 1 MB/s (V$SYSSTAT 'redo size' over 10 s) or an RMAN or Data Pump session exists, so the writes stay far below the full buffer. The unit's guard loop reads V$SYSTEM_EVENT every 5 s and releases the throttle when the average log file parallel write of the interval (completed writes only: a write still queued is not counted until it completes, and bios already queued drain at the cap) exceeds 1 s, or when the read does not answer in 20 s. DBWR, the archivers and the foreground processes of other sessions are not moved and are not throttled (a shared limit would queue LGWR behind DBWR checkpoint writes).
# Expectation (assumptions until a trial): the commit sessions wait about 100 to 300 ms per commit, so most log file sync waits fall in the 128 ms and slower buckets and OracleCommitLatencyHigh fires after the share passes half in the 5 minute window and the hold of 3 minutes; the reader unit (IOReadIOPSMax of the device, two sessions) pays 50 to 200 ms per cold single-block read, so the 5 minute average of db file sequential read passes 10 ms and OracleSingleBlockReadSlow fires. Both are gated on 300 waits in the window, which the loaders exceed. The pair must stay healthy and the transport lag small: asserted from lag_pair before, during and after.
# Guard: the shared pre-flight (pair healthy, SYNCHRONIZED, receivers flowing), STANDBY_FILE_MANAGEMENT AUTO on both, PDB19 READ WRITE, the three units, the cgroup, the lab user and the tablespace absent, the datafile absent on both hosts, the primary's LGWR and LGnn all in the cgroup of its PMON, the receiver reporting the bucket series and the alerts not firing, the last 5 minutes holding fewer than 300 log file sync waits (the idle database itself does about 280 single-block reads in 5 minutes, read 2026-12-06, so that event is not gated), no RMAN or Data Pump session, redo generation under 1 MB/s, the block device path that the read cap uses existing. The lab records obenhub.oracledb.commit_latency.limit 0.7 (inventory.yml; the throttled run reaches about 94 %), the single-block rule keeps its default.
# systemd writes the read cap on the physical disk behind the LVM volume (io.max shows 8:32, read 2026-12-06), not on 252:3; the cap is in force all the same (io.stat of the trial counted the reads on both).
# Revert: from the shared exit trap (also on Ctrl-C and when the inject failed half way), idempotent, three attempts, in this order: stop the loader units (their sessions end), stop the throttle unit (its trap moves LGWR and LGnn back to the cgroup of PMON and removes the lab cgroup), then the same release once more from here if the lab cgroup still exists (the unit also runs the release as ExecStopPost, which systemd runs after any stop, a SIGKILL of the guard included), check by /proc that every writer process is back in the PMON cgroup, drop the lab user and tablespace (datafile on both hosts), the pair healthy. If every step fails the throttle ends by itself THROTTLE_CAP seconds after its start (the unit's RuntimeMaxSec makes systemd stop it, and ExecStopPost releases).
# shellcheck disable=SC1091,SC2016,SC2034
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
. "$(dirname "${BASH_SOURCE[0]}")/lib-long.sh"

EXPECT=("OracleCommitLatencyHigh:$PRIMARY_SID" "OracleSingleBlockReadSlow:$PRIMARY_SID")
ALLOW=()
DETECT_DEADLINE=1500
DETECT_TIMEOUT=1500
HOLD_AFTER_DETECT=0
# the rules look at 5 minutes: after the stop the window still holds slow waits for up to 5 minutes
RESOLVE_TIMEOUT=1200

PDB=PDB19
UNIT_T=obenhub-slow-redo
UNIT_C=obenhub-slow-commit-load
UNIT_R=obenhub-slow-read-load
UNIT=$UNIT_T
CG=/sys/fs/cgroup/obenhub-slow-redo
OWNER=LAB_WAITLAT_OWNER
TS=LAB_WAITLAT
TABC=LAB_COMMIT
TABR=LAB_READ
TAB=$TABC
MODULE=lab-slow-redo-and-reads
ROWS_R=40000
WIOPS=20
RIOPS=20
GUARD_US=1000000
THROTTLE_CAP=1800
HOLD_CAP=$THROTTLE_CAP
COMMIT_SESSIONS=3
READ_SESSIONS=2

DF_DIR="" DF="" DEV="" SFM_P="" SFM_S=""
TRIED="" START_AT="" LOAD_AT="" STOP_AT="" LAG_BEFORE="" LAG_DURING="" LAG_AFTER=""
CLASS_BEFORE="" BASE_COMMIT="" BASE_N="" IO_STAT="" CG_INFO="" PIDS_BACK=""
C_MS="" R_MS="" W_MS="" C_N="" R_N="" S32="" S128="" LOADED_S=""

# the throttle, run as root inside the unit (env: SID DEV WIOPS CAP GUARD_US): the guard loop releases by itself. It is handed over base64-encoded: systemd expands ${NAME} in the arguments of ExecStart (an unset name becomes empty), which broke the arithmetic of the first two trials
read -r -d '' THROTTLE <<'THROTTLE_EOF'
CG=/sys/fs/cgroup/obenhub-slow-redo
OH=$(awk -F: -v s="$SID" '$1==s {print $2}' /etc/oratab)
pm=$(pgrep -f "^ora_pmon_${SID}\$" | head -n1)
[ -n "$pm" ] || { echo "no PMON of $SID"; exit 1; }
home=$(awk -F: '{print $3}' "/proc/$pm/cgroup")
pids=$(pgrep -f "^ora_(lgwr|lg[0-9][0-9])_${SID}\$" | tr '\n' ' ')
[ -n "$pids" ] || { echo "no LGWR of $SID"; exit 1; }
release() {
  local p
  if [ -d "$CG" ]; then
    for p in $(cat "$CG/cgroup.procs" 2>/dev/null); do echo "$p" > "/sys/fs/cgroup$home/cgroup.procs" 2>/dev/null || echo "$p" > /sys/fs/cgroup/cgroup.procs 2>/dev/null; done
    rmdir "$CG" 2>/dev/null
  fi
}
trap 'release; echo "throttle released"; exit 0' TERM INT
mkdir "$CG" || exit 1
echo "$DEV wiops=$WIOPS" > "$CG/io.max" || { release; exit 1; }
for p in $pids; do echo "$p" > "$CG/cgroup.procs"; done
echo "throttle on: pids $(tr '\n' ' ' < "$CG/cgroup.procs") io.max $(cat "$CG/io.max") home $home"
rd() { timeout 20 runuser -u oracle -- env ORACLE_SID="$SID" ORACLE_HOME="$OH" "$OH/bin/sqlplus" -s -L '/ as sysdba' <<'SQL' | tr -d '[:space:]'
set pagesize 0 feedback off heading off
select total_waits || ',' || time_waited_micro from v$system_event where event = 'log file parallel write';
SQL
}
prev=""
for _ in 1 2 3; do
  prev=$(rd)
  case $prev in [0-9]*,[0-9]*) break ;; esac
  echo "first read of V\$SYSTEM_EVENT gave '$prev', again"
  sleep 2
done
case $prev in [0-9]*,[0-9]*) ;; *) echo "GUARD: no first reading of V\$SYSTEM_EVENT: releasing"; release; exit 0 ;; esac
end=$((SECONDS + CAP))
while [ "$SECONDS" -lt "$end" ]; do
  sleep 5
  cur=$(rd)
  case $cur in
    [0-9]*,[0-9]*) ;;
    *) echo "GUARD: V\$SYSTEM_EVENT did not answer: releasing"; release; exit 0 ;;
  esac
  dw=$(( ${cur%,*} - ${prev%,*} )); dt=$(( ${cur#*,} - ${prev#*,} ))
  if [ "$dw" -gt 0 ] && [ $((dt / dw)) -gt "$GUARD_US" ]; then echo "GUARD: log file parallel write averaged $((dt / dw)) us over $dw writes: releasing"; release; exit 0; fi
  echo "guard ok: $dw writes, $([ "$dw" -gt 0 ] && echo $((dt / dw)) || echo 0) us average"
  prev=$cur
done
release
echo "throttle ended by its cap"
THROTTLE_EOF

# the same release as a script for the revert (idempotent: nothing to do when the cgroup is gone)
read -r -d '' RELEASE <<'RELEASE_EOF'
CG=/sys/fs/cgroup/obenhub-slow-redo
[ -d "$CG" ] || exit 0
pm=$(pgrep -f "^ora_pmon_${SID}\$" | head -n1)
home=/
rc=0
if [ -n "$pm" ]; then home=$(awk -F: '{print $3}' "/proc/$pm/cgroup"); else echo "no PMON of $SID: the instance is gone, the writers go to the root cgroup"; rc=1; fi
for p in $(cat "$CG/cgroup.procs" 2>/dev/null); do echo "$p" > "/sys/fs/cgroup$home/cgroup.procs" 2>/dev/null || echo "$p" > /sys/fs/cgroup/cgroup.procs 2>/dev/null; done
rmdir "$CG" || rc=1
exit $rc
RELEASE_EOF

# the loaders, run as oracle inside their units (env: ORACLE_*, PDB OWNER TABC TABR MODULE CAP ROWS_R SESSIONS)
read -r -d '' COMMITTER <<'COMMITTER_EOF'
export PATH="$ORACLE_HOME/bin:$PATH"
blk="begin for i in 1 .. 5 loop insert into $OWNER.$TABC values (i, 'x'); commit write immediate wait; end loop; end;"
one() {
  {
    printf "alter session set container=%s;\nexec dbms_application_info.set_module('%s', null)\n" "$PDB" "$MODULE"
    timeout "$CAP" bash -c 'while :; do printf "%s\n/\n" "$0"; done' "$blk"
  } | sqlplus -s -L '/ as sysdba' >/dev/null
}
for _ in $(seq 1 "$SESSIONS"); do one & done
wait
COMMITTER_EOF
read -r -d '' READER <<'READER_EOF'
export PATH="$ORACLE_HOME/bin:$PATH"
blk="declare n number; begin for i in 1 .. 10 loop select length(pad) into n from $OWNER.$TABR where id = trunc(dbms_random.value(1, $ROWS_R + 1)); end loop; end;"
one() {
  {
    printf "alter session set container=%s;\nexec dbms_application_info.set_module('%s', null)\n" "$PDB" "$MODULE"
    timeout "$CAP" bash -c 'while :; do printf "%s\n/\n" "$0"; done' "$blk"
  } | sqlplus -s -L '/ as sysdba' >/dev/null
}
for _ in $(seq 1 "$SESSIONS"); do one & done
wait
READER_EOF

ts_count() { in_pdb <<<"SELECT COUNT(*) FROM dba_tablespaces WHERE tablespace_name = '$TS';" | tr -d '[:space:]'; }
user_count() { in_pdb <<<"SELECT COUNT(*) FROM dba_users WHERE username = '$OWNER';" | tr -d '[:space:]'; }
df_known() { ora_sql "$1" <<<"SELECT COUNT(*) FROM v\$datafile WHERE name = '$DF';" | tr -d '[:space:]'; }
file_absent() { rn "$1" test ! -e "$DF"; }
free_gb() { rn "$1" df -BG --output=avail "$DF_DIR" | tail -n1 | tr -d '[:space:]G'; }
dir_ok() { rn "$1" test -d "$DF_DIR"; }
param() { ora_sql "$1" <<<"SELECT value FROM v\$parameter WHERE name = 'standby_file_management';" | tr -d '[:space:]'; }
unit_gone() { [ "$(rn "$PRIMARY_HOST" systemctl show -p LoadState --value "$1")" = not-found ]; }
unit_active() { [ "$(rn "$PRIMARY_HOST" systemctl show -p ActiveState --value "$1")" = active ]; }
cg_exists() { rn "$PRIMARY_HOST" test -d "$CG"; }
# the processes that must be in the PMON cgroup: LGWR and LGnn
writer_cgroups() {
  rn "$PRIMARY_HOST" bash -c 'for p in $(pgrep -f "^ora_(pmon|lgwr|lg[0-9][0-9])_'"$PRIMARY_SID"'\$"); do printf "%s %s\n" "$(tr "\0" " " < /proc/$p/cmdline)" "$(awk -F: "{print \$3}" /proc/$p/cgroup)"; done'
}
writers_home() { [ "$(writer_cgroups | awk '{print $2}' | sort -u | wc -l | tr -d '[:space:]')" = 1 ]; }
device_of_u02() { rn "$PRIMARY_HOST" bash -c 'lsblk -no MAJ:MIN "$(findmnt -no SOURCE /u02)" | head -n1 | tr -d "[:space:]"'; }
# mean wait in ms and wait count of an event over the last N seconds, from the receiver's counters
mean_ms() { vm_query "1000 * sum(increase(oracledb.wait_event.time{service.instance.id=\"$PRIMARY_SID\",oracledb.wait.event=\"$1\"}[$2s])) / sum(increase(oracledb.wait_event.waits{service.instance.id=\"$PRIMARY_SID\",oracledb.wait.event=\"$1\"}[$2s]))"; }
waits_n() { vm_query "sum(increase(oracledb.wait_event.waits{service.instance.id=\"$PRIMARY_SID\",oracledb.wait.event=\"$1\"}[$2s]))"; }
slow_share() { vm_query "1 - sum(increase(oracledb.wait_event.bucket.waits{service.instance.id=\"$PRIMARY_SID\",oracledb.wait.event=\"log file sync\",oracledb.wait.shorter_than=\"$1\"}[$2s])) / sum(increase(oracledb.wait_event.bucket.waits{service.instance.id=\"$PRIMARY_SID\",oracledb.wait.event=\"log file sync\",oracledb.wait.shorter_than=\"+Inf\"}[$2s]))"; }

drop_all() {
  local out
  out=$(in_pdb <<SQL
DECLARE
  n NUMBER;
BEGIN
  FOR i IN 1 .. 30 LOOP
    SELECT COUNT(*) INTO n FROM v\$session WHERE module = '$MODULE';
    EXIT WHEN n = 0;
    DBMS_SESSION.SLEEP(2);
  END LOOP;
  SELECT COUNT(*) INTO n FROM dba_users WHERE username = '$OWNER';
  IF n > 0 THEN EXECUTE IMMEDIATE 'DROP USER $OWNER CASCADE'; END IF;
  SELECT COUNT(*) INTO n FROM dba_tablespaces WHERE tablespace_name = '$TS';
  IF n > 0 THEN EXECUTE IMMEDIATE 'DROP TABLESPACE $TS INCLUDING CONTENTS AND DATAFILES'; END IF;
END;
/
SQL
  ) || { log "drop_all: $(grep -m1 -E 'ORA-|SP2-' <<<"$out")"; return 1; }
}
gone() { [ "$(ts_count)" = 0 ] && [ "$(user_count)" = 0 ] && file_absent "$PRIMARY_HOST"; }
stby_gone() { file_absent "$STANDBY_HOST" && [ "$(df_known "$STANDBY_SID")" = 0 ]; }
stop_all_units() { local u; for u in "$UNIT_C" "$UNIT_R" "$UNIT_T"; do rn "$PRIMARY_HOST" systemctl stop "$u" >/dev/null 2>&1; done; for u in "$UNIT_C" "$UNIT_R" "$UNIT_T"; do case $(rn "$PRIMARY_HOST" systemctl show -p ActiveState --value "$u") in inactive | failed) ;; *) return 1 ;; esac; done; }
release_cg() { rn "$PRIMARY_HOST" env SID="$PRIMARY_SID" bash -c "$RELEASE"; ! cg_exists; }

eval "$(declare -f lab_precondition | sed '1s/^lab_precondition/base_pre/')"
lab_precondition() {
  local s a b
  base_pre || return 1
  sync_ok || { PRE_ERR="the pair is not SYNCHRONIZED (protection level and fast-start failover status)"; return 1; }
  SFM_P=$(param "$PRIMARY_SID"); SFM_S=$(param "$STANDBY_SID")
  { [ "$SFM_P" = AUTO ] && [ "$SFM_S" = AUTO ]; } || { PRE_ERR="STANDBY_FILE_MANAGEMENT is '$SFM_P' on $PRIMARY_SID and '$SFM_S' on $STANDBY_SID, not AUTO on both"; return 1; }
  s=$(ora_sql "$PRIMARY_SID" <<<"SELECT open_mode FROM v\$containers WHERE name = '$PDB';" | tr -d '\r')
  [ "$s" = 'READ WRITE' ] || { PRE_ERR="$PDB on $PRIMARY_SID is '$s', not READ WRITE"; return 1; }
  DF_DIR=$(ora_sql "$PRIMARY_SID" <<<"SELECT SUBSTR(d.name, 1, INSTR(d.name, '/', -1) - 1) FROM v\$datafile d JOIN v\$containers c ON c.con_id = d.con_id WHERE c.name = '$PDB' AND d.name LIKE '%/system01.dbf';" | tr -d '[:space:]')
  [[ $DF_DIR =~ ^/u02/[A-Za-z0-9_/.-]+$ ]] || { PRE_ERR="the datafile directory of $PDB is '$DF_DIR', not under /u02 (the throttle is written for the /u02 device)"; return 1; }
  DF="$DF_DIR/lab_waitlat01.dbf"
  for s in "$PRIMARY_HOST" "$STANDBY_HOST"; do
    dir_ok "$s" || { PRE_ERR="$DF_DIR does not exist on $s"; return 1; }
    file_absent "$s" || { PRE_ERR="$DF already exists on $s"; return 1; }
    a=$(free_gb "$s")
    [[ $a =~ ^[0-9]+$ ]] && [ "$a" -ge 2 ] || { PRE_ERR="less than 2 GB free (or unreadable) in $DF_DIR on $s: '$a'"; return 1; }
  done
  [ "$(ts_count)" = 0 ] || { PRE_ERR="tablespace $TS already exists in $PDB (not ours, not dropped)"; return 1; }
  [ "$(user_count)" = 0 ] || { PRE_ERR="user $OWNER already exists in $PDB (not ours, not dropped)"; return 1; }
  [ "$(df_known "$PRIMARY_SID")" = 0 ] || { PRE_ERR="$DF is already known to $PRIMARY_SID"; return 1; }
  for s in "$UNIT_T" "$UNIT_C" "$UNIT_R"; do
    unit_gone "$s" || { PRE_ERR="the unit $s exists on $PRIMARY_HOST (stop it first)"; return 1; }
  done
  ! cg_exists || { PRE_ERR="$CG exists on $PRIMARY_HOST (a throttle that was not released: not ours to guess, release it by hand)"; return 1; }
  [ "$(writer_cgroups | grep -c .)" -ge 2 ] || { PRE_ERR="cannot list PMON and LGWR of $PRIMARY_SID on $PRIMARY_HOST"; return 1; }
  writers_home || { PRE_ERR="PMON, LGWR and LGnn of $PRIMARY_SID are not all in one cgroup: $(writer_cgroups | tr '\n' ';')"; return 1; }
  DEV=$(device_of_u02)
  [[ $DEV =~ ^[0-9]+:[0-9]+$ ]] || { PRE_ERR="cannot read MAJ:MIN of the /u02 device: '$DEV'"; return 1; }
  rn "$PRIMARY_HOST" test -b "/dev/block/$DEV" || { PRE_ERR="/dev/block/$DEV is not a block device on $PRIMARY_HOST: the read cap of the reader unit uses that path"; return 1; }
  s=$(ora_sql "$PRIMARY_SID" <<<"SELECT COUNT(*) FROM v\$session WHERE type = 'USER' AND (LOWER(program) LIKE 'rman%' OR LOWER(module) LIKE 'data pump%' OR LOWER(program) LIKE '%(dm%' OR LOWER(program) LIKE 'ude%' OR LOWER(program) LIKE 'udi%');" | tr -d '[:space:]')
  [ "$s" = 0 ] || { PRE_ERR="'$s' RMAN or Data Pump sessions on $PRIMARY_SID: redo-heavy work is running, the throttle would queue behind it"; return 1; }
  a=$(ora_sql "$PRIMARY_SID" <<<"SELECT value FROM v\$sysstat WHERE name = 'redo size';" | tr -d '[:space:]')
  sleep 10
  b=$(ora_sql "$PRIMARY_SID" <<<"SELECT value FROM v\$sysstat WHERE name = 'redo size';" | tr -d '[:space:]')
  [[ $a =~ ^[0-9]+$ && $b =~ ^[0-9]+$ ]] || { PRE_ERR="cannot read V\$SYSSTAT redo size: '$a' '$b'"; return 1; }
  [ $(((b - a) / 10)) -lt 1048576 ] || { PRE_ERR="redo is generated at $(((b - a) / 10)) bytes/s (limit 1048576): another load runs, not ours"; return 1; }
  [ "$(vm_query "count(last_over_time(oracledb.wait_event.bucket.waits{service.instance.id=\"$PRIMARY_SID\"}[2m]))")" = 28 ] 2>/dev/null \
    || { PRE_ERR="the receiver reports no 28 oracledb.wait_event.bucket.waits series for $PRIMARY_SID (mise run lab:oracle:collector)"; return 1; }
  for s in OracleCommitLatencyHigh OracleSingleBlockReadSlow; do
    [ -z "$(vm_query "ALERTS{alertname=\"$s\",alertstate=\"firing\"}")" ] || { PRE_ERR="$s is firing before the run"; return 1; }
  done
  CLASS_BEFORE=$(ora_sql "$PRIMARY_SID" <<<"SELECT COUNT(*) FROM v\$session WHERE module = '$MODULE';" | tr -d '[:space:]')
  [ "$CLASS_BEFORE" = 0 ] || { PRE_ERR="a session with MODULE $MODULE exists"; return 1; }
  # the rules look at the last 5 minutes and need 300 waits: a window that still holds an earlier run's waits (or a backup's commits) is not a baseline and could fire at once
  BASE_N=$(waits_n "log file sync" 300); BASE_COMMIT=$(mean_ms "log file sync" 300)
  awk -v n="${BASE_N:-0}" 'BEGIN{exit !(n + 0 < 300)}' || { PRE_ERR="$BASE_N log file sync waits in the last 5 minutes (the gate of the rule is 300): an earlier load is still in the window, wait 5 minutes"; return 1; }
  log "pair SYNCHRONIZED; $DF; /u02 is device $DEV; writers and PMON in $(writer_cgroups | awk '{print $2}' | sort -u); last 5 minutes: ${BASE_N:-0} log file sync waits (mean ${BASE_COMMIT:-none} ms)"
}

inject() {
  local out
  TRIED=1
  START_AT=$(date +%s)
  LAG_BEFORE=$(lag_pair)
  in_pdb >/dev/null <<SQL || { FAILS+=("creating $TS, $OWNER or the lab tables failed"); return 1; }
CREATE TABLESPACE $TS DATAFILE '$DF' SIZE 256M AUTOEXTEND OFF EXTENT MANAGEMENT LOCAL UNIFORM SIZE 1M;
CREATE USER $OWNER NO AUTHENTICATION QUOTA UNLIMITED ON $TS;
CREATE TABLE $OWNER.$TABC (id NUMBER, p VARCHAR2(10)) TABLESPACE $TS;
CREATE TABLE $OWNER.$TABR (id NUMBER PRIMARY KEY, pad VARCHAR2(3000)) TABLESPACE $TS PCTFREE 0;
INSERT /*+ APPEND */ INTO $OWNER.$TABR SELECT level, RPAD('x', 3000, 'x') FROM dual CONNECT BY level <= $ROWS_R;
COMMIT;
EXEC DBMS_STATS.LOCK_TABLE_STATS('$OWNER', '$TABR');
ALTER SYSTEM CHECKPOINT;
SQL
  log "created $TS (256 MB) with $ROWS_R rows of 3000 bytes in $OWNER.$TABR in $PDB"
  # the reads must reach the disk, so no full scan may pass through the buffer cache before the load. The scenario no longer calls DBMS_STATS.GATHER_TABLE_STATS: suite oracle-20261208T183928Z-cd8ad7c failed because that call read the table through the buffer cache (rerun 2026-12-09 01:13 UTC: the gather 40109 disk reads, then 20176 of the 20224 table blocks in V$BH and 165486 lookups with no physical read); earlier runs passed with the same call, presumably because its full scan was direct-path then (inferred, not measured). The direct-path load gathers statistics online (trial 2026-12-09 01:24: DBA_TAB_STATISTICS num_rows 40000, last_analyzed at the load), and they are locked so the automatic statistics job, whose maintenance window may be open, does not gather them again (that it skips locked statistics is an assumption, not re-read in the documentation). The load itself leaves few table blocks in the buffer cache (176 of about 20000 in that trial, presumably the space management blocks of the 1 MB extents: inferred): checked below, before the load starts, against 5 percent. The readers then warm the cache themselves as they go; the rule needs only the 5 minute average.
  CACHED=$(in_pdb <<<"SELECT COUNT(*) FROM v\$bh b JOIN dba_objects o ON o.data_object_id = b.objd WHERE o.owner = '$OWNER' AND o.object_name = '$TABR' AND b.status <> 'free';" | tr -d '[:space:]')
  log "table blocks of $OWNER.$TABR in the buffer cache before the load: ${CACHED:-unread}"
  [[ ${CACHED:-} =~ ^[0-9]+$ ]] && [ "$CACHED" -le $((ROWS_R / 40)) ] || { FAILS+=("table blocks of $OWNER.$TABR in the buffer cache before the load: '${CACHED:-}', not a number (the query failed) or above $((ROWS_R / 40)), about 5 percent of the 20000 table blocks: the reads would not reach the disk"); return 1; }
  # and drop the operating system's cached pages of the lab datafile only (filesystemio_options none: buffered I/O)
  rn "$PRIMARY_HOST" dd if="$DF" iflag=nocache count=0 of=/dev/null status=none || { FAILS+=("dropping the page cache of $DF failed"); return 1; }
  rn "$PRIMARY_HOST" systemd-run --unit="$UNIT_T" --collect --quiet --property=IOAccounting=yes --property=RuntimeMaxSec=$((THROTTLE_CAP + 120)) \
    --property="ExecStopPost=/bin/bash -c 'printf %s $(printf '%s\n' "$RELEASE" | base64 -w0) | base64 -d | env SID=$PRIMARY_SID bash'" \
    --setenv=SID="$PRIMARY_SID" --setenv=DEV="$DEV" --setenv=WIOPS="$WIOPS" --setenv=CAP="$THROTTLE_CAP" --setenv=GUARD_US="$GUARD_US" \
    --setenv=SCRIPT_B64="$(printf '%s\n' "$THROTTLE" | base64 -w0)" bash -c 'printf %s "$SCRIPT_B64" | base64 -d | bash' \
    || { FAILS+=("systemd-run of the throttle unit failed"); return 1; }
  wait_until 60 "the lab cgroup holds the writers" cg_has_writers || { FAILS+=("the lab cgroup holds no writer process 60 s after the start: $(rn "$PRIMARY_HOST" journalctl -u "$UNIT_T" --since "@$START_AT" -o cat --no-pager | tail -n 3 | tr '\n' ' ')"); return 1; }
  CG_INFO=$(rn "$PRIMARY_HOST" bash -c "cat $CG/cgroup.procs | tr '\n' ' '; cat $CG/io.max" | tr '\n' ' ')
  log "throttle on: $CG_INFO"
  LOAD_AT=$(date +%s)
  start_holder "$UNIT_C" "$COMMITTER" --setenv=TABC="$TABC" --setenv=SESSIONS="$COMMIT_SESSIONS" --property=TasksMax=100 \
    || { FAILS+=("systemd-run of the commit loader failed"); return 1; }
  start_holder "$UNIT_R" "$READER" --setenv=TABR="$TABR" --setenv=ROWS_R="$ROWS_R" --setenv=SESSIONS="$READ_SESSIONS" --property=TasksMax=100 \
    --property="IOReadIOPSMax=/dev/block/$DEV $RIOPS" \
    || { FAILS+=("systemd-run of the read loader failed"); return 1; }
  rn "$PRIMARY_HOST" bash -c "grep -q 'riops=$RIOPS' /sys/fs/cgroup/system.slice/$UNIT_R.service/io.max" \
    || { FAILS+=("the read loader's cgroup has no riops=$RIOPS in io.max: the read cap is not in force"); return 1; }
  wait_until 60 "the loaders' sessions" sessions_up || { FAILS+=("fewer than $((COMMIT_SESSIONS + READ_SESSIONS)) lab sessions 60 s after the loaders started"); return 1; }
  log "loaders up: $COMMIT_SESSIONS committing and $READ_SESSIONS reading sessions; read cap $RIOPS iops"
}
cg_has_writers() { [ "$(rn "$PRIMARY_HOST" bash -c "grep -c . $CG/cgroup.procs 2>/dev/null")" -ge 1 ] 2>/dev/null; }
sessions_up() { [ "$(ora_sql "$PRIMARY_SID" <<<"SELECT COUNT(*) FROM v\$session WHERE module = '$MODULE';" | tr -d '[:space:]')" -ge $((COMMIT_SESSIONS + READ_SESSIONS)) ]; }

after_detect() {
  local rc=0 d
  LAG_DURING=$(lag_pair)
  unit_active "$UNIT_T" || { FAILS+=("the throttle unit is no longer active: its guard released the throttle: $(rn "$PRIMARY_HOST" journalctl -u "$UNIT_T" --since "@$START_AT" -o cat --no-pager | tail -n 3 | tr '\n' ' ')"); rc=1; }
  IO_STAT=$(rn "$PRIMARY_HOST" bash -c "cat $CG/io.stat 2>/dev/null | tr '\n' ';'")
  # the figures of the loaded period, read while the load still runs (the counters' increase over the time since the loaders started)
  d=$(($(date +%s) - LOAD_AT))
  C_MS=$(mean_ms "log file sync" "$d") || C_MS=""
  R_MS=$(mean_ms "db file sequential read" "$d") || R_MS=""
  W_MS=$(mean_ms "log file parallel write" "$d") || W_MS=""
  C_N=$(waits_n "log file sync" "$d") || C_N=""
  R_N=$(waits_n "db file sequential read" "$d") || R_N=""
  S32=$(slow_share 32 "$d") || S32=""
  S128=$(slow_share 128 "$d") || S128=""
  LOADED_S=$d
  log "loaded for ${d}s: log file sync ${C_MS:-none} ms over ${C_N:-none} waits (share at least 32 ms ${S32:-none}, at least 128 ms ${S128:-none}), log file parallel write ${W_MS:-none} ms, single-block read ${R_MS:-none} ms over ${R_N:-none} waits"
  return "$rc"
}
revert() {
  local rc=0
  [ -n "$TRIED" ] || return 0
  STOP_AT=$(date +%s)
  retry stop_all_units || { FAILS+=("stopping the loader or throttle unit failed three times: the loaders end $THROTTLE_CAP s after their start"); rc=1; }
  retry release_cg || { FAILS+=("releasing $CG failed three times"); rc=1; }
  if writers_home; then PIDS_BACK=yes; else PIDS_BACK=no; FAILS+=("LGWR or LGnn is not in the cgroup of PMON after the release: $(writer_cgroups | tr '\n' ';')"); rc=1; fi
  log "throttle released; writers back in the PMON cgroup: $PIDS_BACK"
  retry drop_all || { FAILS+=("dropping $OWNER and $TS in $PDB failed three times: $DF (256 MB) may be left on $PRIMARY_HOST and $STANDBY_HOST"); return 1; }
  wait_until 60 "$TS, $OWNER and the datafile gone on the primary" gone || { FAILS+=("$TS, $OWNER or $DF still present on the primary 60 s after the drop"); rc=1; }
  log_switch || true
  wait_until 180 "the datafile gone on the standby" stby_gone || { FAILS+=("$DF still present or known on $STANDBY_SID 180 s after the drop"); rc=1; }
  wait_until 300 "pair healthy" healthy_pair || { FAILS+=("pair not healthy after the revert"); rc=1; }
  LAG_AFTER=$(lag_pair)
  return "$rc"
}

extra_checks() {
  local a=${LOAD_AT:-} b=${STOP_AT:-} hb hbs err gl
  [ -n "$a" ] && [ -n "$b" ] || return 0
  gl=$(rn "$PRIMARY_HOST" journalctl -u "$UNIT_T" --since "@$START_AT" -o cat --no-pager | grep -c '^GUARD' || true)
  hb=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$PRIMARY_SID\"}" "$a" "$b" 15) || hb=null
  hbs=$(series_stats "oracledb.collection.heartbeat{service.instance.id=\"$STANDBY_SID\"}" "$a" "$b" 15) || hbs=null
  err=$(collector_errors "$START_AT" "$b") || err=null
  EXTRA_JSON=$(jq -n -c --argjson s0 "$START_AT" --argjson a "$a" --argjson b "$b" --arg cms "${C_MS:-none}" --arg rms "${R_MS:-none}" --arg wms "${W_MS:-none}" --arg cn "${C_N:-none}" --arg rn_ "${R_N:-none}" \
    --arg s32 "${S32:-none}" --arg s128 "${S128:-none}" --arg bc "${BASE_COMMIT:-none}" --arg bn "${BASE_N:-none}" --arg cg "$CG_INFO" --arg io "$IO_STAT" --arg back "$PIDS_BACK" \
    --argjson wiops "$WIOPS" --argjson riops "$RIOPS" --argjson guard "${gl:-0}" --argjson hb "${hb:-null}" --argjson hbs "${hbs:-null}" --argjson err "${err:-null}" --argjson ls "${LOADED_S:-null}" \
    --arg l0 "$LAG_BEFORE" --arg l1 "$LAG_DURING" --arg l2 "$LAG_AFTER" --arg tc "${CACHED:-none}" \
    '{pdb: "PDB19", start_epoch: $s0, load_epoch: $a, stop_epoch: $b, loaded_s: ($b - $a),
      throttle: {write_iops_cap_u02: $wiops, read_iops_cap_reader_unit: $riops, cgroup_and_io_max: $cg, io_stat_before_stop: $io, writers_back_in_pmon_cgroup: $back, guard_releases: $guard},
      before_5min: {log_file_sync_waits: $bn, log_file_sync_mean_ms: $bc}, table_blocks_cached_before_load: $tc,
      loaded_period: {seconds: $ls, log_file_sync_mean_ms: $cms, log_file_sync_waits: $cn, share_log_file_sync_at_least_32ms: $s32, share_at_least_128ms: $s128, log_file_parallel_write_mean_ms: $wms, db_file_sequential_read_mean_ms: $rms, db_file_sequential_read_waits: $rn_},
      heartbeat_primary: $hb, heartbeat_standby: $hbs, collector_log: $err,
      lag_transport_apply_s: {before: $l0, during: $l1, after_stop: $l2}}')
  log "extra: $EXTRA_JSON"
}
run_scenario slow-redo-and-reads
