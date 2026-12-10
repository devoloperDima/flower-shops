-- Этап 6: копия базы flower_bench с большим объёмом данных для EXPLAIN «до/после».
-- Запускать из psql, подключившись к любой базе: \i 60_bench_setup.sql  (1–2 минуты)
-- Копия делается из flower_shop, поэтому другие подключения к ней (pgAdmin) будут закрыты.
\connect postgres
SELECT pg_terminate_backend(pid) FROM pg_stat_activity
 WHERE datname IN ('flower_shop', 'flower_bench') AND pid <> pg_backend_pid();
DROP DATABASE IF EXISTS flower_bench;
CREATE DATABASE flower_bench TEMPLATE flower_shop;
\connect flower_bench
SET session_replication_role = replica;   -- массовая загрузка без триггеров
INSERT INTO customer (full_name, phone)
SELECT 'Клиент ' || g, '+7900' || lpad(g::text, 7, '0') FROM generate_series(1, 100000) g;

INSERT INTO orders (shop_id, customer_id, kind, created_at, due_at, status, florist_id,
                    assembly_started_at, assembly_finished_at, completed_at)
SELECT s, c, 'pickup', d - interval '3 hours', d,
       CASE WHEN g % 50 = 0 THEN 'new' WHEN g % 15 = 0 THEN 'cancelled' ELSE 'completed' END::order_status,
       CASE s WHEN 1 THEN 6 WHEN 2 THEN 8 WHEN 3 THEN 9 WHEN 4 THEN 10 WHEN 5 THEN 11 ELSE 12 END,
       d - interval '90 min', d - interval '60 min',
       CASE WHEN g % 50 <> 0 AND g % 15 <> 0 THEN d + interval '10 min' END
  FROM (SELECT g, 1 + g % 6 AS s, 16 + g % 100000 AS c,
               now() - make_interval(days => g % 1500) + make_interval(hours => g % 9) AS d
          FROM generate_series(1, 500000) g) x;

INSERT INTO order_item (order_id, product_id, quantity, unit_price)
SELECT order_id, 1 + order_id % 12, 1, 3000 FROM orders WHERE order_id > 428
UNION ALL
SELECT order_id, 1 + (order_id + 5) % 12, 1, 2500 FROM orders WHERE order_id > 428 AND order_id % 2 = 0;

INSERT INTO stock_batch (shop_id, material_id, received_at, expires_on, qty_received, qty_left)
SELECT 1 + g % 6, 1 + g % 20, now() - make_interval(days => g % 1000),
       (now() - make_interval(days => g % 1000))::date + 10, 50, CASE WHEN g % 1000 < 15 THEN 50 ELSE 0 END
  FROM generate_series(1, 300000) g;
SET session_replication_role = origin;
ANALYZE;
VACUUM ANALYZE;   -- обновить статистику и индексы после массовой загрузки
SELECT count(*) AS "заказов в flower_bench" FROM orders;
