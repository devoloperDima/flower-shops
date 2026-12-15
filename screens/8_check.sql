\set ON_ERROR_STOP 0
\echo '--- менеджер manager.popova'
SET SESSION AUTHORIZATION "manager.popova";
SELECT current_user, count(*) AS "заказов видно" FROM orders;
SELECT salary FROM employee LIMIT 1;
SELECT * FROM app_user LIMIT 1;
RESET SESSION AUTHORIZATION;
\echo '--- флорист florist.morozova'
SET SESSION AUTHORIZATION "florist.morozova";
UPDATE orders SET wishes = 'x' WHERE order_id = 1;
DELETE FROM orders WHERE order_id = 1;
RESET SESSION AUTHORIZATION;
\echo '--- аналитик analyst'
SET SESSION AUTHORIZATION analyst;
SELECT count(*) AS "сотрудников видно" FROM employee;
DELETE FROM orders WHERE order_id = 1;
RESET SESSION AUTHORIZATION;
