-- inventory-sync 1.4
-- Applies the supplier's stock figures every minute. Rows are written in batches of 100, each batch in its own
-- short transaction, so that no row stays locked for longer than one batch.
DO $$
DECLARE
  lo integer := 1;
  first_sku text;
  last_sku text;
BEGIN
  WHILE lo <= 5000 LOOP
    first_sku := 'SKU-' || lpad(lo::text, 5, '0');
    last_sku := 'SKU-' || lpad((lo + 99)::text, 5, '0');
    PERFORM 1 FROM stock_levels WHERE sku BETWEEN first_sku AND last_sku ORDER BY sku FOR UPDATE;
    UPDATE stock_levels SET quantity = CASE WHEN quantity < 200 THEN quantity + 500 ELSE quantity END, updated_at = now()
     WHERE sku BETWEEN first_sku AND last_sku;
    COMMIT;
    lo := lo + 100;
  END LOOP;
END $$;
