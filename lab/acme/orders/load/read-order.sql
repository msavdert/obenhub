\set id random(1, 300000)
SELECT o.id, o.status, o.total, o.created_at, l.line_no, p.name, l.quantity, l.unit_price, s.carrier, s.delivered_at
FROM orders o
JOIN order_lines l ON l.order_id = o.id
JOIN products p ON p.id = l.product_id
LEFT JOIN shipments s ON s.order_id = o.id
WHERE o.id = :id
ORDER BY l.line_no;
