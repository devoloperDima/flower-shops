\set QUIET on
BEGIN;
DROP INDEX idx_customer_name_trgm;
\set QUIET off
EXPLAIN (ANALYZE, BUFFERS)
SELECT * FROM customer WHERE full_name ILIKE '%нт 7777%';
\set QUIET on
ROLLBACK;   -- индекс не удаляется по-настоящему
