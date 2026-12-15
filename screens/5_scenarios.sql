SELECT s.shop_id AS id, s.name AS "магазин", c.name AS "город", s.address AS "адрес",
       (SELECT count(*) FROM employee_shop es WHERE es.shop_id = s.shop_id) AS "сотрудников"
  FROM shop s JOIN city c USING (city_id) ORDER BY 1;
SELECT s.name AS "магазин", p.name AS "недоступная позиция"
  FROM shop_product sp JOIN shop s USING (shop_id) JOIN product p USING (product_id)
 WHERE EXISTS (SELECT 1 FROM product_material pm WHERE pm.product_id = sp.product_id
                AND pm.quantity > (SELECT coalesce(sum(b.qty_left),0) FROM stock_batch b
                                    WHERE b.shop_id=sp.shop_id AND b.material_id=pm.material_id
                                      AND (b.expires_on IS NULL OR b.expires_on>=current_date))) ORDER BY 1, 2;
SELECT request_id AS "№", shop_id AS "магазин", m.name AS "материал", quantity AS "кол-во",
       CASE WHEN is_auto THEN 'автоматически' ELSE 'флорист' END AS "источник"
  FROM purchase_request JOIN material m USING (material_id) ORDER BY 1;
