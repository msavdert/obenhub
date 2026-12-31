-- The monitoring user of the Oracle packs: the account the Collector's
-- oracledb and sql_query receivers log in with (C##OBENHUB_MON); on a Data
-- Guard pair with a mounted standby the sql_query receivers log in with a
-- second, SYSDG-only user (C##OBENHUB_DG), created when asked for.
-- The standalone form of lab/oracle/scripts/mon-lib.sh
-- (mon_sql), which provision.sh runs for the lab; scripts/check-oracle-user-sql.py
-- (mise run check) fails when the two grant lists differ.
--
-- Run it once per CDB, from the root container, as SYSDBA on an open primary
-- (a Data Guard standby gets both users by redo):
--   printf '%s\n\n' "$MON_PASSWORD" | sqlplus -s -L / as sysdba @monitoring-user.sql
-- or, for the SYSDG user too (a Data Guard pair):
--   printf '%s\n%s\n' "$MON_PASSWORD" "$DG_PASSWORD" | sqlplus -s -L / as sysdba @monitoring-user.sql
-- The two ACCEPT commands read the passwords from standard input (a pipe: on a
-- terminal they would be echoed), so they are in neither a command line nor a
-- file; the second line is empty when there is no SYSDG user (a missing line is
-- an OS error, as before). A password is 12 to 30 characters, letters and
-- digits only (the script checks; Oracle allows 30, ORA-00972).
-- The statements carry the passwords, as every CREATE USER does: an audit
-- policy or statement trace on this session records them.
-- Safe to run again: an existing user keeps its grants and gets the password
-- reset (the PostgreSQL role script does the same). Only a CDB is covered: the
-- accounts are common users (C## prefix, CONTAINER=ALL).
--
-- What it creates:
--   profile C##OBENHUB_MON  passwords never expire (an expired monitoring
--                           password is ORA-28001 at the next login, and the
--                           pooled sessions hide it until they restart)
--   C##OBENHUB_MON          CREATE SESSION and SELECT on single views, one GRANT
--                           each: the ones the oracledb receiver README lists
--                           (contrib v0.164.0, instance detection, metrics and
--                           per-PDB metrics) and every view the sql_query
--                           queries of packs/oracledb-dg and oracledb-backup
--                           read (named by their SYS name: V$X is a synonym of
--                           SYS.V_$X, V$TEMPSEG_USAGE of SYS.V_$SORT_USAGE), and
--                           AUDSYS.CDB_UNIFIED_AUDIT_TRAIL; CONTAINER_DATA=ALL so
--                           that a root connection reads every container; no
--                           role, no SELECT ANY, no SELECT_CATALOG_ROLE (ADR 0008
--                           decision 4). ASM, the events (query samples) and
--                           the PDB-connection views are left out: the packs
--                           use none of them. V$RESTORE_POINT cannot be opened
--                           by a grant (ORA-01031 with SELECT on it): its query
--                           needs SYSDG, docs/guides/monitor/oracle.md
--   C##OBENHUB_DG           only when the second password is not empty: SYSDG,
--                           no other grant; needed to read a mounted standby

whenever sqlerror exit failure
whenever oserror exit failure
set feedback off verify off echo off serveroutput on
-- standard input that ends before both passwords are read is an OS error (exit
-- status 1); the sentinel below is a second guard: the check rejects it
define mon_pw = '!'
define dg_pw = '!'
accept mon_pw char
accept dg_pw char

-- The only statement that carries the passwords as text, on one line, before
-- any DDL; q'~...~' takes every character but the pair ~' literally. Everything
-- after it uses the bind variables.
variable mon_pw varchar2(200)
variable dg_pw varchar2(200)
begin :mon_pw := q'~&mon_pw~'; :dg_pw := q'~&dg_pw~'; end;
/

-- validate before any change: NULL (an empty line) and the sentinel fail too
begin
  if :mon_pw is null or not regexp_like(:mon_pw, '^[A-Za-z0-9]{12,30}$')
     or (:dg_pw is not null and not regexp_like(:dg_pw, '^[A-Za-z0-9]{12,30}$')) then
    raise_application_error(-20002, 'two lines are read from standard input: the password of C##OBENHUB_MON and the one of C##OBENHUB_DG (empty line: no SYSDG user); a password is 12 to 30 letters and digits');
  end if;
end;
/

DECLARE
  n NUMBER;
  mon_pw CONSTANT VARCHAR2(30) := :mon_pw;
  dg_pw  CONSTANT VARCHAR2(30) := :dg_pw;
  PROCEDURE x(s VARCHAR2) IS BEGIN EXECUTE IMMEDIATE s; END;
  PROCEDURE ensure_user(u VARCHAR2, pw VARCHAR2) IS
  BEGIN
    SELECT COUNT(*) INTO n FROM dba_users WHERE username = u;
    IF n = 0 THEN
      x('CREATE USER "' || u || '" IDENTIFIED BY "' || pw || '" PROFILE "C##OBENHUB_MON" ACCOUNT UNLOCK CONTAINER=ALL');
      dbms_output.put_line('created user ' || u);
    ELSE
      x('ALTER USER "' || u || '" IDENTIFIED BY "' || pw || '" ACCOUNT UNLOCK CONTAINER=ALL');
      dbms_output.put_line('reset password of ' || u);
    END IF;
    x('ALTER USER "' || u || '" PROFILE "C##OBENHUB_MON" CONTAINER=ALL');
  END;
BEGIN
  IF SYS_CONTEXT('USERENV', 'CON_ID') <> '1' THEN
    raise_application_error(-20003, 'run this in the root container of a CDB (CON_ID 1)');
  END IF;
  SELECT COUNT(*) INTO n FROM v$database WHERE database_role = 'PRIMARY' AND open_mode = 'READ WRITE';
  IF n = 0 THEN
    raise_application_error(-20001, 'not an open primary: run it on the primary');
  END IF;
  SELECT COUNT(*) INTO n FROM dba_profiles WHERE profile = 'C##OBENHUB_MON';
  IF n = 0 THEN
    x('CREATE PROFILE "C##OBENHUB_MON" LIMIT PASSWORD_LIFE_TIME UNLIMITED CONTAINER=ALL');
    dbms_output.put_line('created profile C##OBENHUB_MON');
  END IF;
  x('ALTER PROFILE "C##OBENHUB_MON" LIMIT PASSWORD_LIFE_TIME UNLIMITED PASSWORD_GRACE_TIME UNLIMITED'
    || ' PASSWORD_REUSE_TIME UNLIMITED PASSWORD_REUSE_MAX UNLIMITED CONTAINER=ALL');
  ensure_user('C##OBENHUB_MON', mon_pw);
  IF dg_pw IS NOT NULL THEN
    ensure_user('C##OBENHUB_DG', dg_pw);
  END IF;
  x('GRANT CREATE SESSION TO "C##OBENHUB_MON" CONTAINER=ALL');
  -- grant list: GRANT SELECT ON SYS.<view>; scripts/check-oracle-user-sql.py reads these lines
  x('GRANT SELECT ON SYS.V_$INSTANCE TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$DATABASE TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$DATAFILE TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$SESSION TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$SYSSTAT TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$RESOURCE_LIMIT TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$OSSTAT TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$SGAINFO TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$CON_SYSSTAT TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$CON_SYSMETRIC TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$CONTAINERS TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.DBA_TABLESPACES TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.DBA_DATA_FILES TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.DBA_TABLESPACE_USAGE_METRICS TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.CDB_TABLESPACE_USAGE_METRICS TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.CDB_TABLESPACES TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.CDB_DATA_FILES TO "C##OBENHUB_MON" CONTAINER=ALL');
  -- the views the sql_query receivers of the oracledb-dg and oracledb-backup packs read (ADR 0008 addendum)
  x('GRANT SELECT ON SYS.CDB_CONSTRAINTS TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.CDB_CONS_COLUMNS TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.CDB_INDEXES TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.CDB_IND_COLUMNS TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.CDB_IND_PARTITIONS TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.CDB_IND_SUBPARTITIONS TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.CDB_INVALID_OBJECTS TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.CDB_PROFILES TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.CDB_RESUMABLE TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.CDB_SCHEDULER_JOBS TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.CDB_SCHEDULER_JOB_RUN_DETAILS TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.CDB_SCHEDULER_RUNNING_JOBS TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.CDB_SEGMENTS TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.CDB_SEQUENCES TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.CDB_TAB_STATISTICS TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.CDB_USERS TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.DBA_REGISTRY_SQLPATCH TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.DBA_USERS TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$ARCHIVE_DEST_STATUS TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$ARCHIVE_GAP TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$CONTROLFILE TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$DATABASE_BLOCK_CORRUPTION TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$BACKUP_DATAFILE TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$DATAGUARD_PROCESS TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$DATAGUARD_STATS TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$DIAG_INCIDENT TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$EVENT_HISTOGRAM TO "C##OBENHUB_MON" CONTAINER=ALL');
  -- V$IR_FAILURE (Data Recovery Advisor) is absent from 23ai/26ai (Free 23.26.4.0.0: no object, no synonym):
  -- the grant is skipped there; the pack query that reads it fails on such a database (packs/oracledb-dg/README.md)
  BEGIN
    x('GRANT SELECT ON SYS.V_$IR_FAILURE TO "C##OBENHUB_MON" CONTAINER=ALL');
  EXCEPTION WHEN OTHERS THEN
    IF SQLCODE <> -942 THEN RAISE; END IF;
    dbms_output.put_line('skipped SYS.V_$IR_FAILURE: the view does not exist in this release');
  END;
  x('GRANT SELECT ON SYS.V_$LOG TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$LOG_HISTORY TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$PGASTAT TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$RECOVERY_FILE_DEST TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$RECOVER_FILE TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$RESTORE_POINT TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$RMAN_BACKUP_JOB_DETAILS TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$RMAN_STATUS TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$RSRC_CONSUMER_GROUP TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$RSRC_PLAN TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$RSRC_PLAN_HISTORY TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$SESSTAT TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$SGASTAT TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$SGA_DYNAMIC_COMPONENTS TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$SGA_RESIZE_OPS TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$SPPARAMETER TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$SQL TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$SQLAREA TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$SQLSTATS TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$STATNAME TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$SYSAUX_OCCUPANTS TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$SYSTEM_EVENT TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$SYSTEM_PARAMETER TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$SYSTEM_WAIT_CLASS TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$SORT_USAGE TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$THREAD TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('GRANT SELECT ON SYS.V_$TRANSACTION TO "C##OBENHUB_MON" CONTAINER=ALL');
  -- the failed-logins query reads the unified audit trail; this one view (an AUDSYS object, not a SYS one), not the AUDIT_VIEWER role
  x('GRANT SELECT ON AUDSYS.CDB_UNIFIED_AUDIT_TRAIL TO "C##OBENHUB_MON" CONTAINER=ALL');
  x('ALTER USER "C##OBENHUB_MON" SET CONTAINER_DATA=ALL CONTAINER=CURRENT');
  IF dg_pw IS NOT NULL THEN
    SELECT COUNT(*) INTO n FROM v$pwfile_users WHERE username = 'C##OBENHUB_DG' AND sysdg = 'TRUE';
    IF n = 0 THEN
      x('GRANT SYSDG TO "C##OBENHUB_DG" CONTAINER=ALL');
      dbms_output.put_line('granted SYSDG to C##OBENHUB_DG');
    END IF;
  END IF;
END;
/
exit
