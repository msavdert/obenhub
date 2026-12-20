-- A database service that runs only while the database is the PRIMARY of a
-- Data Guard pair, so a Collector can follow the primary through a failover or
-- switchover with no configuration edit and no restart (ADR 0008, amendment of
-- 2026-12-20). Only for a Data Guard pair; a single database needs nothing of it.
-- For single-instance databases without Grid Infrastructure: with RAC or Oracle
-- Restart the service is a clusterware resource, created with
-- `srvctl add service ... -role PRIMARY` (from the Oracle documentation, not
-- tried in the lab), not with this script.
--
-- What it does, as SYS in CDB$ROOT of the primary:
--   - creates the service OBENHUB_PRIMARY (DBMS_SERVICE) when it is missing;
--   - AFTER STARTUP ON DATABASE trigger SYS.OBENHUB_PRIMARY_SVC_STARTUP: starts
--     the service and registers it with the listener when the database opens as
--     PRIMARY;
--   - AFTER DB_ROLE_CHANGE ON DATABASE trigger SYS.OBENHUB_PRIMARY_SVC_ROLE:
--     starts the service when the database becomes PRIMARY (failover or
--     switchover), stops it when it becomes anything else;
--   - starts the service now.
-- A mounted standby does not run the service, so the listener of the standby
-- does not know it and a client that lists both hosts reaches the primary only.
-- Run it once, on the primary: the service definition and the triggers are
-- stored in the data dictionary and reach the standby by redo.
--
-- Run it:
--   sqlplus -s -L / as sysdba @deploy/oracle/primary-service.sql
-- Safe to run again (the triggers are replaced, the service is created and
-- started only when needed). It stops with an error on a database that is not a
-- primary or when not connected to CDB$ROOT.
--
-- The Collector connects to the service and lists the standby's host as the
-- second address, so the same data source works after a role change; with the
-- go-ora driver of the sql_query receiver:
--   oracle://USER:PASSWORD@PRIMARYHOST:1521/OBENHUB_PRIMARY?server=STANDBYHOST:1521[&DBA%20PRIVILEGE=SYSDG]
-- (see lab/oracle/files/otelcol-obs.yaml). The oracledb receiver reads role and
-- open mode once at start and builds its identity from the data source, so it
-- is not helped by it.
-- Identity: the pack fragments set service.instance.id and server.address
-- statically, so a pack receiver connected to the service labels the new
-- primary's data with the old database after a failover. The lab Collector
-- takes the identity from the data (the rows carry oracledb.database.unique_name)
-- in its pipeline metrics/primary_role: transform/primary_role_in,
-- groupbyattrs/primary_role and transform/primary_role_out in
-- lab/oracle/files/otelcol-obs.yaml. Do the same, or do not use the service.
-- The recovery area of the oracledb-backup pack belongs to a database, not to a
-- role: read it from each host directly, not through the service.
--
-- To remove it, point the Collectors back at a host first (a receiver that
-- still names the service fails with ORA-12514 once it is gone), then as SYS
-- in CDB$ROOT of the primary:
--   BEGIN DBMS_SERVICE.STOP_SERVICE('OBENHUB_PRIMARY'); EXCEPTION WHEN OTHERS THEN NULL; END;
--   /
--   DROP TRIGGER sys.obenhub_primary_svc_startup;
--   DROP TRIGGER sys.obenhub_primary_svc_role;
--   BEGIN DBMS_SERVICE.DELETE_SERVICE('OBENHUB_PRIMARY'); END;
--   /
WHENEVER SQLERROR EXIT FAILURE
SET FEEDBACK OFF VERIFY OFF DEFINE OFF SERVEROUTPUT ON

DECLARE
  r VARCHAR2(30);
  c VARCHAR2(128);
  n NUMBER;
BEGIN
  SELECT database_role INTO r FROM v$database;
  IF r <> 'PRIMARY' THEN
    RAISE_APPLICATION_ERROR(-20001, 'run this on the primary: the database role is ' || r);
  END IF;
  c := SYS_CONTEXT('USERENV', 'CON_NAME');
  IF c <> 'CDB$ROOT' THEN
    RAISE_APPLICATION_ERROR(-20002, 'run this in CDB$ROOT: connected to ' || c);
  END IF;
  SELECT COUNT(*) INTO n FROM dba_services WHERE name = 'OBENHUB_PRIMARY';
  IF n = 0 THEN
    DBMS_SERVICE.CREATE_SERVICE(service_name => 'OBENHUB_PRIMARY', network_name => 'OBENHUB_PRIMARY');
    DBMS_OUTPUT.PUT_LINE('created service OBENHUB_PRIMARY');
  ELSE
    DBMS_OUTPUT.PUT_LINE('service OBENHUB_PRIMARY exists');
  END IF;
END;
/

-- The triggers swallow every error (WHEN OTHERS THEN NULL) on purpose: a trigger on
-- STARTUP or DB_ROLE_CHANGE must never block an instance from opening. The check
-- after them is what tells an installer that a trigger did not compile.
CREATE OR REPLACE TRIGGER sys.obenhub_primary_svc_startup
AFTER STARTUP ON DATABASE
DECLARE
  r VARCHAR2(30);
BEGIN
  SELECT database_role INTO r FROM v$database;
  IF r = 'PRIMARY' THEN
    BEGIN DBMS_SERVICE.START_SERVICE('OBENHUB_PRIMARY'); EXCEPTION WHEN OTHERS THEN NULL; END;
    BEGIN EXECUTE IMMEDIATE 'ALTER SYSTEM REGISTER'; EXCEPTION WHEN OTHERS THEN NULL; END;
  END IF;
END;
/

CREATE OR REPLACE TRIGGER sys.obenhub_primary_svc_role
AFTER DB_ROLE_CHANGE ON DATABASE
DECLARE
  r VARCHAR2(30);
BEGIN
  SELECT database_role INTO r FROM v$database;
  IF r = 'PRIMARY' THEN
    BEGIN DBMS_SERVICE.START_SERVICE('OBENHUB_PRIMARY'); EXCEPTION WHEN OTHERS THEN NULL; END;
  ELSE
    BEGIN DBMS_SERVICE.STOP_SERVICE('OBENHUB_PRIMARY'); EXCEPTION WHEN OTHERS THEN NULL; END;
  END IF;
  BEGIN EXECUTE IMMEDIATE 'ALTER SYSTEM REGISTER'; EXCEPTION WHEN OTHERS THEN NULL; END;
END;
/

-- both triggers must be VALID, or the script fails
DECLARE
  n NUMBER;
BEGIN
  SELECT COUNT(*) INTO n FROM dba_objects
   WHERE owner = 'SYS' AND object_type = 'TRIGGER' AND status = 'VALID'
     AND object_name IN ('OBENHUB_PRIMARY_SVC_STARTUP', 'OBENHUB_PRIMARY_SVC_ROLE');
  IF n <> 2 THEN
    RAISE_APPLICATION_ERROR(-20003, 'a trigger OBENHUB_PRIMARY_SVC_* is missing or not VALID: see DBA_ERRORS');
  END IF;
END;
/

-- start it now on the current primary; ORA-44305 (already running) is not an error here
BEGIN
  BEGIN DBMS_SERVICE.START_SERVICE('OBENHUB_PRIMARY'); EXCEPTION WHEN OTHERS THEN
    IF SQLCODE <> -44305 THEN RAISE; END IF;
  END;
END;
/
ALTER SYSTEM REGISTER;
EXIT
