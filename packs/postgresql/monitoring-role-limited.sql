-- The monitoring role for a server where the caller cannot grant pg_monitor:
-- the administrator of a managed service that holds CREATEROLE but no ADMIN
-- option on pg_monitor (Aiven's avnadmin, measured 2026-11-28 by
-- deploy/test/managed-test.sh). Where pg_monitor can be granted, use
-- monitoring-role.sql instead. Run with psql as monitoring-role.sql is run,
-- with the psql variable mon_pw set (\getenv mon_pw OTEL_MONITOR_PASSWORD);
-- mon_pw may be a SCRAM-SHA-256 verifier instead of the password
-- (docs/guides/monitor/managed.md). Safe to run again.
--
-- pg_monitor is the sum of pg_read_all_settings, pg_read_all_stats,
-- pg_stat_scan_tables and EXECUTE on a few functions (PostgreSQL 18 docs,
-- predefined-roles). Each of these roles is granted here only when the caller
-- may grant it, so the script never fails on a missing ADMIN option; the last
-- statement prints what the role holds. The queries of queries.yaml guard what
-- they need, so a query whose privilege is missing returns no rows or fails on
-- its own, and the rest keep working (the guide's table per provider).

SELECT 'CREATE ROLE otel_monitor LOGIN'
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'otel_monitor') \gexec
SELECT format('ALTER ROLE otel_monitor WITH LOGIN PASSWORD %L', :'mon_pw') \gexec

SELECT format('GRANT %I TO otel_monitor', r)
FROM unnest(ARRAY['pg_monitor', 'pg_read_all_settings', 'pg_read_all_stats', 'pg_stat_scan_tables',
                  'pg_use_reserved_connections']) AS r
WHERE CASE WHEN EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r)
  THEN pg_has_role(current_user, r, 'MEMBER WITH ADMIN OPTION') ELSE false END \gexec

ALTER ROLE otel_monitor SET statement_timeout = '5s';

SELECT r AS predefined_role, pg_has_role('otel_monitor', r, 'USAGE') AS held
FROM unnest(ARRAY['pg_monitor', 'pg_read_all_settings', 'pg_read_all_stats', 'pg_stat_scan_tables',
                  'pg_use_reserved_connections']) AS r
WHERE EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r);

-- Sequence values: this script grants no read access to them. Where the caller
-- may not grant pg_read_all_data (Aiven's avnadmin, measured 2026-11-28),
-- option (b) of monitoring-role.sql is the one left (not run on Aiven):
-- packs/postgresql/monitoring-role-sequences.sql.
