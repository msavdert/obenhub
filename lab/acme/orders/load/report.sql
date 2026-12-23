SELECT date_trunc('hour', created_at) AS hour, count(*) AS orders, sum(total) AS revenue
FROM orders
WHERE created_at >= now() - interval '1 day'
GROUP BY 1
ORDER BY 1;
