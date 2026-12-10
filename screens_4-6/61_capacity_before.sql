\set QUIET on
BEGIN;
DROP INDEX idx_orders_active_shop_due;
DROP INDEX idx_orders_shop_due;
\set QUIET off
EXPLAIN (ANALYZE, BUFFERS)
SELECT order_id, due_at FROM orders
            WHERE shop_id = 2 AND status NOT IN ('completed','cancelled')
              AND due_at BETWEEN now() - interval '1 day' AND now() + interval '1 day';
\set QUIET on
ROLLBACK;   -- индекс не удаляется по-настоящему
