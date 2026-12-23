\set id random(1, 5000)
SELECT p.sku, p.name, p.unit_price, s.quantity, s.updated_at
FROM products p JOIN stock_levels s ON s.sku = p.sku
WHERE p.id = :id;
