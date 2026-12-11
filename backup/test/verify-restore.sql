\echo '== restored database verification =='
SELECT 'tables' AS check, count(*)::text AS value
FROM information_schema.tables
WHERE table_schema NOT IN ('pg_catalog', 'information_schema')
UNION ALL
SELECT 'foreign_keys', count(*)::text
FROM information_schema.table_constraints
WHERE constraint_type = 'FOREIGN KEY'
  AND table_schema NOT IN ('pg_catalog', 'information_schema')
UNION ALL
SELECT 'prisma_migrations', count(*)::text FROM "_prisma_migrations"
UNION ALL
SELECT 'customers', count(*)::text FROM customers
UNION ALL
SELECT 'orders', count(*)::text FROM orders
UNION ALL
SELECT 'bills', count(*)::text FROM bills
UNION ALL
SELECT 'invoices', count(*)::text FROM invoices
UNION ALL
SELECT 'app_settings', count(*)::text FROM app_settings
UNION ALL
SELECT 'customer_totals_view', count(*)::text FROM customer_totals;

\echo '== sequence state =='
SELECT last_value, is_called FROM invoices_id_seq;

\echo '== unicode and jsonb =='
SELECT count(*) AS unicode_customers FROM customers WHERE name LIKE '%ग्राहक%';
SELECT key, value FROM app_settings ORDER BY key;

\echo '== latest migrations =='
SELECT migration_name, finished_at
FROM "_prisma_migrations"
ORDER BY started_at DESC
LIMIT 7;
