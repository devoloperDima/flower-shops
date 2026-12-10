\set QUIET on
BEGIN;
DROP INDEX idx_orders_customer;
\set QUIET off
EXPLAIN (ANALYZE, BUFFERS)
SELECT * FROM orders WHERE customer_id = 54321 ORDER BY due_at DESC;
\set QUIET on
ROLLBACK;   -- индекс не удаляется по-настоящему
