-- One index range per hour: grouped by date_trunc, the planner cannot tell how few groups there are, sorts every order
-- of the day and spills (the history has 70 orders an hour, the load adds over 30,000).
SELECT h.hour, o.orders, o.revenue
FROM generate_series(date_trunc('hour', now() - interval '1 day'), now(), interval '1 hour') AS h (hour)
CROSS JOIN LATERAL (
  SELECT count(*) AS orders, sum(total) AS revenue FROM orders
  WHERE created_at >= greatest(h.hour, now() - interval '1 day') AND created_at < h.hour + interval '1 hour'
) AS o
WHERE o.orders > 0
ORDER BY 1;
