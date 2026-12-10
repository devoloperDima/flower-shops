\set ON_ERROR_STOP 0
\set ON_ERROR_ROLLBACK on
\set QUIET on
BEGIN;
\set QUIET off
\echo '--- остаток тюльпанов в магазине 1 до заказа'
SELECT fn_material_stock(1, 4) AS "до заказа";
\echo '--- продавец оформляет заказ «Тюльпаны весны» (21 тюльпан)'
SET SESSION AUTHORIZATION "seller.semenov";
SELECT fn_create_order(1, '+79031000003', 'Васильев Павел Андреевич', 'pickup', date_trunc('day', now()) + interval '2 days 18 hours', '[{"product_id": 3, "qty": 1}]') AS oid \gset
\echo 'создан заказ №' :oid
SELECT fn_material_stock(1, 4) AS "после заказа";
UPDATE orders SET status = 'accepted' WHERE order_id = :oid;
RESET SESSION AUTHORIZATION;
\echo '--- флорист: недопустимый переход сразу в «выполнен», затем сборка'
SET SESSION AUTHORIZATION "florist.morozova";
UPDATE orders SET status = 'completed' WHERE order_id = :oid;
UPDATE orders SET status = 'assembling' WHERE order_id = :oid;
UPDATE orders SET status = 'ready' WHERE order_id = :oid;
RESET SESSION AUTHORIZATION;
\echo '--- менеджер отменяет заказ: материалы возвращаются на склад'
SET SESSION AUTHORIZATION "manager.popova";
UPDATE orders SET status = 'cancelled' WHERE order_id = :oid;
RESET SESSION AUTHORIZATION;
SELECT fn_material_stock(1, 4) AS "после отмены";
SELECT old_status AS "было", new_status AS "стало", changed_by AS "сотрудник", db_user AS "роль БД" FROM order_status_log WHERE order_id = :oid ORDER BY log_id;
SELECT kind AS "движение", sum(quantity) AS "кол-во" FROM stock_movement WHERE order_id = :oid GROUP BY kind;
\set QUIET on
ROLLBACK;
