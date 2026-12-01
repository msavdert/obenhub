-- The monitoring users of lab/adb on an Oracle Autonomous Database: OBENHUB_MON
-- (the oracledb receiver) and OBENHUB_ACC (the sql_query receiver: heartbeat,
-- account state, lock wait). Run by lab/adb/run.sh as ADMIN through SQLcl.
-- Source: the grant list is what the oracledb receiver's scrapers read
-- (receiver/oracledbreceiver/scraper.go and README at opentelemetry-collector-contrib
-- v0.166.0), reduced to the views a scrape of the default metrics needs without
-- an error, as found in the architect's probe on ADB 26ai (23.26.4.1.0) and 19c on 2026-12-01 (README of
-- this lab, "Measured"). OBENHUB_ACC reads what packs/oracledb-dg/queries-primary.yaml
-- and the heartbeat read: DBA_USERS, V$DATABASE, V$SESSION.
-- What differs from deploy/oracle/monitoring-user.sql, and why:
--  - local users in the one database (no C## prefix, no CONTAINER clause): ADMIN
--    of an Autonomous Database is a PDB-local administrator, not SYSDBA in a CDB root;
--  - no SYSDG account: Data Guard is the provider's, a managed database admits no
--    SYSDG login; the account that reads DBA_USERS and V$SESSION is a plain user;
--  - no SET CONTAINER_DATA (one container), and the grant list is the one that probe found sufficient:
--    ADMIN can GRANT SELECT on single SYS views but has no SELECT_CATALOG_ROLE
--    (ADR 0008 decision 4 stays: single-view grants, no role, no SELECT ANY).
-- Passwords: run.sh puts `define mon_pw = '...'` and `define acc_pw = '...'` lines
-- before this script on SQLcl's standard input, so they are in neither a command
-- line nor a file (deploy/oracle/monitoring-user.sql reads them with ACCEPT from a
-- pipe; here the script itself arrives on standard input, so the values come as
-- DEFINE lines; assumption: ACCEPT would read the script's next line instead).
-- Safe to run again: an existing user keeps its grants and gets the password reset. The script
-- grants but never revokes, so "exactly these grants" holds for users it created. An existing
-- profile named OBENHUB_MON is altered (all password limits unlimited), whoever created it.
whenever sqlerror exit failure
set feedback off verify off echo off serveroutput on define on

variable mon_pw varchar2(200)
variable acc_pw varchar2(200)
begin :mon_pw := q'~&mon_pw~'; :acc_pw := q'~&acc_pw~'; end;
/

begin
  if :mon_pw is null or :acc_pw is null
     or not regexp_like(:mon_pw, '^[A-Za-z0-9]{12,30}$')
     or not regexp_like(:acc_pw, '^[A-Za-z0-9]{12,30}$') then
    raise_application_error(-20002, 'two passwords of 12 to 30 letters and digits are expected');
  end if;
end;
/

DECLARE
  n NUMBER;
  mon_pw CONSTANT VARCHAR2(30) := :mon_pw;
  acc_pw CONSTANT VARCHAR2(30) := :acc_pw;
  PROCEDURE x(s VARCHAR2) IS BEGIN EXECUTE IMMEDIATE s; END;
  PROCEDURE ensure_user(u VARCHAR2, pw VARCHAR2) IS
  BEGIN
    SELECT COUNT(*) INTO n FROM dba_users WHERE username = u;
    IF n = 0 THEN
      x('CREATE USER "' || u || '" IDENTIFIED BY "' || pw || '" PROFILE "OBENHUB_MON" ACCOUNT UNLOCK');
      dbms_output.put_line('created user ' || u);
    ELSE
      x('ALTER USER "' || u || '" IDENTIFIED BY "' || pw || '" ACCOUNT UNLOCK');
      dbms_output.put_line('reset password of ' || u);
    END IF;
    x('ALTER USER "' || u || '" PROFILE "OBENHUB_MON"');
  END;
BEGIN
  SELECT COUNT(*) INTO n FROM dba_profiles WHERE profile = 'OBENHUB_MON';
  IF n = 0 THEN
    x('CREATE PROFILE "OBENHUB_MON" LIMIT PASSWORD_LIFE_TIME UNLIMITED');
    dbms_output.put_line('created profile OBENHUB_MON');
  END IF;
  -- reuse limits unlimited as in deploy/oracle/monitoring-user.sql: the reset of an existing user to the
  -- same password otherwise fails with ORA-28007 (first run on adb26, 2026-12-01)
  x('ALTER PROFILE "OBENHUB_MON" LIMIT PASSWORD_LIFE_TIME UNLIMITED PASSWORD_GRACE_TIME UNLIMITED'
    || ' PASSWORD_REUSE_TIME UNLIMITED PASSWORD_REUSE_MAX UNLIMITED');
  ensure_user('OBENHUB_MON', mon_pw);
  ensure_user('OBENHUB_ACC', acc_pw);
  x('GRANT CREATE SESSION TO "OBENHUB_MON"');
  x('GRANT SELECT ON SYS.V_$INSTANCE TO "OBENHUB_MON"');
  x('GRANT SELECT ON SYS.V_$DATABASE TO "OBENHUB_MON"');
  x('GRANT SELECT ON SYS.V_$DATAFILE TO "OBENHUB_MON"');
  x('GRANT SELECT ON SYS.V_$SESSION TO "OBENHUB_MON"');
  x('GRANT SELECT ON SYS.V_$SYSSTAT TO "OBENHUB_MON"');
  x('GRANT SELECT ON SYS.V_$RESOURCE_LIMIT TO "OBENHUB_MON"');
  x('GRANT SELECT ON SYS.V_$OSSTAT TO "OBENHUB_MON"');
  x('GRANT SELECT ON SYS.V_$SGAINFO TO "OBENHUB_MON"');
  x('GRANT SELECT ON SYS.V_$CON_SYSSTAT TO "OBENHUB_MON"');
  x('GRANT SELECT ON SYS.V_$CON_SYSMETRIC TO "OBENHUB_MON"');
  x('GRANT SELECT ON SYS.V_$CONTAINERS TO "OBENHUB_MON"');
  x('GRANT SELECT ON SYS.V_$PARAMETER TO "OBENHUB_MON"');
  x('GRANT SELECT ON SYS.V_$PDBS TO "OBENHUB_MON"');
  x('GRANT SELECT ON SYS.V_$SYSMETRIC TO "OBENHUB_MON"');
  x('GRANT SELECT ON SYS.V_$PROCESS TO "OBENHUB_MON"');
  x('GRANT SELECT ON SYS.V_$TRANSACTION TO "OBENHUB_MON"');
  x('GRANT SELECT ON SYS.V_$LOCK TO "OBENHUB_MON"');
  x('GRANT SELECT ON SYS.V_$ROWCACHE TO "OBENHUB_MON"');
  x('GRANT SELECT ON SYS.DBA_TABLESPACES TO "OBENHUB_MON"');
  x('GRANT SELECT ON SYS.DBA_DATA_FILES TO "OBENHUB_MON"');
  x('GRANT SELECT ON SYS.DBA_TABLESPACE_USAGE_METRICS TO "OBENHUB_MON"');
  x('GRANT SELECT ON SYS.CDB_TABLESPACE_USAGE_METRICS TO "OBENHUB_MON"');
  x('GRANT SELECT ON SYS.CDB_TABLESPACES TO "OBENHUB_MON"');
  x('GRANT SELECT ON SYS.CDB_DATA_FILES TO "OBENHUB_MON"');
  x('GRANT SELECT ON SYS.DBA_USERS TO "OBENHUB_MON"');
  x('GRANT SELECT ON SYS.DBA_RECYCLEBIN TO "OBENHUB_MON"');
  x('GRANT SELECT ON SYS.DBA_FREE_SPACE TO "OBENHUB_MON"');
  x('GRANT SELECT ON SYS.CDB_PROCEDURES TO "OBENHUB_MON"');
  x('GRANT SELECT ON SYS.CDB_OBJECTS TO "OBENHUB_MON"');
  x('GRANT CREATE SESSION TO "OBENHUB_ACC"');
  x('GRANT SELECT ON SYS.DBA_USERS TO "OBENHUB_ACC"');
  x('GRANT SELECT ON SYS.V_$DATABASE TO "OBENHUB_ACC"');
  x('GRANT SELECT ON SYS.V_$SESSION TO "OBENHUB_ACC"');
END;
/
exit
