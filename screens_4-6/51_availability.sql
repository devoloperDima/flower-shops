\set QUIET on
BEGIN;
\set QUIET off
\echo '--- до поставки: гортензия просрочена, позиции недоступны; есть автозаявка'
SELECT product AS "позиция", is_available AS "доступна", can_make AS "можно собрать" FROM v_assortment WHERE shop_id = 4 AND product_id IN (6, 12);
SELECT request_id AS "заявка", m.name AS "материал", quantity AS "кол-во", status AS "статус", is_auto AS "авто" FROM purchase_request JOIN material m USING (material_id) WHERE shop_id = 4;
\echo '--- менеджер принимает поставку по заявке: CALL sp_receive_purchase(...)'
\set QUIET on
SELECT request_id AS rid FROM purchase_request WHERE shop_id = 4 AND material_id = 8 \gset
\set QUIET off
CALL sp_receive_purchase(:rid, 10, 390);
\echo '--- после поставки: представление учитывает новую партию'
SELECT product AS "позиция", is_available AS "доступна", can_make AS "можно собрать" FROM v_assortment WHERE shop_id = 4 AND product_id IN (6, 12);
SELECT request_id AS "заявка", status AS "статус", processed_at IS NOT NULL AS "обработана" FROM purchase_request WHERE request_id = :rid;
\set QUIET on
ROLLBACK;
