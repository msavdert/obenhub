-- A stock count: a person corrects the figures of every product in psql.
BEGIN;
SELECT sku FROM stock_levels ORDER BY sku FOR UPDATE;
UPDATE stock_levels SET quantity = greatest(quantity - 2, 0), updated_at = now();
