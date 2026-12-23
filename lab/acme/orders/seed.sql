-- History for orders_prod: 30,000 customers, 5,000 products, 300,000 orders and about 1,000,000 order lines.
-- Set-based and deterministic (setseed per batch); timestamps are relative to today. Run once, by one psql
-- session outside a transaction; a rerun after an interruption continues with the missing batches.
-- Each batch is its own transaction, and the next one waits until the replicas and the WAL archiver have
-- caught up, so that the WAL held for a replication slot stays far below max_slot_wal_keep_size.
SET max_parallel_workers_per_gather = 0;
SET application_name = 'history_import';

INSERT INTO customers (id, name, email, city, created_at)
SELECT g, 'Customer ' || g, 'customer' || g || '@example.com',
       (ARRAY['Ankara', 'Berlin', 'Lisbon', 'Madrid', 'Oslo', 'Prague', 'Vienna', 'Zagreb'])[1 + g % 8],
       date_trunc('day', now()) - interval '2 years' + g * interval '30 minutes'
FROM generate_series(1, 30000) g
ON CONFLICT DO NOTHING;

INSERT INTO products (id, sku, name, category, unit_price)
SELECT g, 'SKU-' || lpad(g::text, 5, '0'), 'Product ' || g,
       (ARRAY['garden', 'kitchen', 'office', 'outdoor', 'tools'])[1 + g % 5],
       (200 + (g * 7919) % 9800) / 100.0
FROM generate_series(1, 5000) g
ON CONFLICT DO NOTHING;

INSERT INTO stock_levels (sku, quantity)
SELECT sku, 200 + (id * 37) % 600 FROM products
ON CONFLICT DO NOTHING;

CREATE PROCEDURE pg_temp.seed_batch(batch integer) LANGUAGE plpgsql AS $$
DECLARE
  size CONSTANT integer := 15000;
  total CONSTANT integer := 300000;
  lo CONSTANT integer := batch * size + 1;
  hi CONSTANT integer := (batch + 1) * size;
  today CONSTANT timestamptz := date_trunc('day', now());
BEGIN
  IF EXISTS (SELECT 1 FROM orders WHERE id = lo) THEN RETURN; END IF;
  PERFORM setseed(batch / 100.0);
  WITH o AS MATERIALIZED (
    SELECT g AS id, 1 + floor(random() * 30000)::integer AS customer_id,
           today - interval '180 days' * (1 - g::double precision / total) AS created_at,
           1 + floor(random() * 5.67)::integer AS line_count, floor(random() * 5000)::integer AS first_product
    FROM generate_series(lo, hi) g
  ), l AS MATERIALIZED (
    SELECT o.id AS order_id, n AS line_no, 1 + (o.first_product + n * 971) % 5000 AS product_id,
           1 + floor(random() * 3)::integer AS quantity
    FROM o CROSS JOIN LATERAL generate_series(1, o.line_count) n
  ), t AS (
    SELECT l.order_id, sum(l.quantity * p.unit_price) AS amount
    FROM l JOIN products p ON p.id = l.product_id GROUP BY l.order_id
  ), ins AS (
    INSERT INTO orders (id, customer_id, status, total, created_at)
    SELECT o.id, o.customer_id, CASE WHEN o.created_at < today - interval '2 days' THEN 'shipped' ELSE 'new' END,
           t.amount, o.created_at
    FROM o JOIN t ON t.order_id = o.id
  )
  INSERT INTO order_lines (order_id, line_no, product_id, quantity, unit_price)
  SELECT l.order_id, l.line_no, l.product_id, l.quantity, p.unit_price
  FROM l JOIN products p ON p.id = l.product_id;

  INSERT INTO shipments (order_id, carrier, shipped_at, delivered_at)
  SELECT id, (ARRAY['dhl', 'gls', 'ups'])[1 + id % 3], created_at + interval '1 day',
         CASE WHEN created_at < today - interval '3 days' THEN created_at + interval '3 days' END
  FROM orders
  WHERE id BETWEEN lo AND hi AND created_at < today - interval '2 days';
END $$;

CREATE PROCEDURE pg_temp.wait_for_copies() LANGUAGE plpgsql AS $$
DECLARE
  lag numeric;
  ready bigint;
  inactive bigint;
  started CONSTANT timestamptz := clock_timestamp();
BEGIN
  LOOP
    SELECT coalesce(max(pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn)), 0) INTO lag FROM pg_stat_replication;
    -- a disconnected replica is not in pg_stat_replication, but its slot goes on holding WAL
    SELECT count(*) INTO inactive FROM pg_replication_slots WHERE NOT active;
    SELECT count(*) INTO ready FROM pg_ls_archive_statusdir() WHERE name LIKE '%.ready';
    EXIT WHEN inactive = 0 AND lag < 16 * 1024 * 1024 AND ready <= 4;
    IF clock_timestamp() - started > interval '5 minutes' THEN
      RAISE EXCEPTION 'replicas or archiver did not catch up: % inactive slots, replay lag % bytes, % files to archive', inactive, lag, ready;
    END IF;
    PERFORM pg_sleep(0.5);
    PERFORM pg_stat_clear_snapshot();
  END LOOP;
END $$;

CALL pg_temp.wait_for_copies();
-- one top-level CALL per batch and per wait, so that no transaction spans two of them
SELECT format('CALL pg_temp.%s', step)
FROM generate_series(0, 19) b,
     LATERAL (VALUES (1, format('seed_batch(%s)', b)), (2, 'wait_for_copies()')) s (n, step)
ORDER BY b, s.n
\gexec

VACUUM (ANALYZE) customers, products, stock_levels, orders, order_lines, shipments;
CALL pg_temp.wait_for_copies();
BEGIN;
SELECT setval(pg_get_serial_sequence('orders', 'id'), (SELECT max(id) FROM orders));
INSERT INTO ops.history_import DEFAULT VALUES;
COMMIT;
