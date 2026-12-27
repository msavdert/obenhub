-- The change table of orders_prod and its first row. Applied by acme.sh after schema.sql, safe to apply twice;
-- incident-forget drops the table and applies this again.
CREATE TABLE IF NOT EXISTS ops.change_log (
  id         bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  applied_at timestamptz NOT NULL DEFAULT now(),
  component  text NOT NULL,
  version    text NOT NULL,
  summary    text NOT NULL,
  author     text NOT NULL,
  link       text NOT NULL
);
CREATE INDEX IF NOT EXISTS change_log_applied_at_idx ON ops.change_log (applied_at);
GRANT SELECT ON ops.change_log TO otel_monitor;

INSERT INTO ops.change_log (applied_at, component, version, summary, author, link)
SELECT now() - interval '41 days', 'inventory-sync', '1.4',
       'Stock sync runs every minute and commits in small batches.',
       'deniz.aydin (warehouse team)', 'changes/inventory-sync-1.4.sql'
WHERE NOT EXISTS (SELECT 1 FROM ops.change_log);
