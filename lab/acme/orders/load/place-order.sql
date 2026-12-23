\set customer random(1, 30000)
\set lines random(1, 5)
\set p1 random(1, 5000)
\set p2 random(1, 5000)
\set p3 random(1, 5000)
\set p4 random(1, 5000)
\set p5 random(1, 5000)
BEGIN;
-- stock rows are always locked in sku order, so that two writers cannot deadlock
SELECT s.sku FROM stock_levels s JOIN products p ON p.sku = s.sku
 WHERE p.id IN (SELECT u.id FROM unnest(ARRAY[:p1, :p2, :p3, :p4, :p5]) WITH ORDINALITY AS u(id, n) WHERE u.n <= :lines)
 ORDER BY s.sku FOR UPDATE OF s;
INSERT INTO orders (customer_id, status, total) VALUES (:customer, 'new', 0) RETURNING id AS order_id \gset
INSERT INTO order_lines (order_id, line_no, product_id, quantity, unit_price)
 SELECT :order_id, u.n, p.id, 1 + u.n % 2, p.unit_price
 FROM unnest(ARRAY[:p1, :p2, :p3, :p4, :p5]) WITH ORDINALITY AS u(id, n) JOIN products p ON p.id = u.id
 WHERE u.n <= :lines;
UPDATE stock_levels s SET quantity = greatest(s.quantity - l.quantity, 0), updated_at = now()
 FROM (SELECT p.sku, sum(ol.quantity) AS quantity FROM order_lines ol JOIN products p ON p.id = ol.product_id
       WHERE ol.order_id = :order_id GROUP BY p.sku) l
 WHERE s.sku = l.sku;
UPDATE orders SET total = (SELECT sum(quantity * unit_price) FROM order_lines WHERE order_id = :order_id) WHERE id = :order_id;
END;
