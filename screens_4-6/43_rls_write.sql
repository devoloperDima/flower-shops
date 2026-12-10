\set ON_ERROR_STOP 0
\set ON_ERROR_ROLLBACK on
\set QUIET on
BEGIN;
\set QUIET off
\echo '--- менеджер manager.popova (магазины 1, 2): заказы магазина 5 и своего магазина 1'
SET SESSION AUTHORIZATION "manager.popova";
UPDATE orders SET wishes = wishes WHERE shop_id = 5;
UPDATE orders SET wishes = wishes WHERE shop_id = 1;
RESET SESSION AUTHORIZATION;
\echo '--- флорист florist.morozova (магазин 1): заявка на закупку для магазина 5 и для своего'
SET SESSION AUTHORIZATION "florist.morozova";
INSERT INTO purchase_request (shop_id, material_id, quantity) VALUES (5, 5, 10);
INSERT INTO purchase_request (shop_id, material_id, quantity) VALUES (1, 5, 10);
RESET SESSION AUTHORIZATION;
\echo '--- продавец seller.semenov (магазины 1, 2): заказ в магазине 5 и отмена заказа'
SET SESSION AUTHORIZATION "seller.semenov";
SELECT fn_create_order(5, '+79031000003', 'Васильев П. А.', 'pickup', now() + interval '2 days', '[{"product_id": 2, "qty": 1}]');
UPDATE orders SET status = 'cancelled' WHERE order_id = (SELECT min(order_id) FROM orders WHERE status = 'new' AND shop_id = 1);
RESET SESSION AUTHORIZATION;
\set QUIET on
ROLLBACK;
