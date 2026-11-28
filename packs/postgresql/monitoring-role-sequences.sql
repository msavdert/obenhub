-- Option (b) for the sequence query (monitoring-role.sql, end of file): read
-- access to the sequences of the current database and nothing else, for an
-- operator who does not grant pg_read_all_data, or cannot (Aiven's avnadmin,
-- measured 2026-11-28). Run with psql, after monitoring-role.sql or
-- monitoring-role-limited.sql, connected to the database the slow tier reads:
--   psql -d <database> -v ON_ERROR_STOP=1 -f packs/postgresql/monitoring-role-sequences.sql
-- SELECT, not USAGE: SELECT allows currval and reading the sequence, USAGE
-- also nextval (PostgreSQL 18 docs, ddl-priv). Safe to run again.
--
-- What it does and what it costs to keep:
-- 1. ALTER DEFAULT PRIVILEGES ... GRANT SELECT ON SEQUENCES: sequences that
--    the calling role creates later, in this database, in any schema, are
--    granted too. Default privileges apply per creating role and per database
--    (docs, sql-alterdefaultprivileges), so a sequence that another role
--    creates is not covered: run the script again as that role (SET ROLE, or
--    log in as it), and in every other database the slow tier reads.
-- 2. GRANT SELECT on each existing sequence of the database the calling role
--    may grant on: one it owns (or whose owner's privileges it has) or holds
--    SELECT WITH GRANT OPTION on, in a schema it may use. The others are left
--    out, not attempted: a GRANT on a sequence the caller has no privilege on
--    fails with an ERROR (checked on 18.7, 2026-11-28; GRANT ON ALL
--    SEQUENCES IN SCHEMA does the same), which would stop the script.
-- A sequence the grants miss shows up in postgresql.sequence.unreadable.count.

ALTER DEFAULT PRIVILEGES GRANT SELECT ON SEQUENCES TO otel_monitor;

DO $$
DECLARE
  s regclass;
BEGIN
  FOR s IN
    SELECT c.oid::regclass
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE c.relkind = 'S'
      AND n.nspname NOT IN ('pg_catalog', 'information_schema')
      AND n.nspname !~ '^pg_(toast|temp_|toast_temp_)'
      AND has_schema_privilege(n.oid, 'USAGE')
      AND (pg_has_role(c.relowner, 'USAGE') OR has_sequence_privilege(c.oid, 'SELECT WITH GRANT OPTION'))
    ORDER BY 1
  LOOP
    EXECUTE format('GRANT SELECT ON SEQUENCE %s TO otel_monitor', s);
  END LOOP;
END
$$;
