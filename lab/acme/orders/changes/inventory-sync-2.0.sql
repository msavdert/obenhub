-- inventory-sync 2.0
-- Changed from 1.4: all stock rows are written in one transaction, which is committed only after the supplier
-- has confirmed the figures, so that the shop never shows a half-applied update.
-- This file holds the statements up to the call to the supplier; COMMIT follows the supplier's answer.
BEGIN;
SELECT count(*) FROM (SELECT sku FROM stock_levels ORDER BY sku FOR UPDATE) AS locked;
UPDATE stock_levels SET quantity = CASE WHEN quantity < 200 THEN quantity + 500 ELSE quantity END, updated_at = now();
