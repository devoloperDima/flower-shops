-- Демонстрационные сценарии тестовых данных:
-- недоступные позиции (с причиной) и заявки на закупку
SELECT "сценарий", "магазин", "объект", "подробности" FROM (
    SELECT 1 AS k, 'Недоступная позиция' AS "сценарий", s.name AS "магазин", p.name AS "объект",
           'не хватает: ' || string_agg(m.name || ' (нужно ' || pm.quantity::int || ', есть '
                                        || st.qty::int || ')', '; ') AS "подробности"
      FROM shop_product sp
      JOIN shop s USING (shop_id)
      JOIN product p USING (product_id)
      JOIN product_material pm USING (product_id)
      JOIN material m USING (material_id)
      CROSS JOIN LATERAL (SELECT coalesce(sum(b.qty_left), 0) AS qty FROM stock_batch b
                           WHERE b.shop_id = sp.shop_id AND b.material_id = pm.material_id
                             AND (b.expires_on IS NULL OR b.expires_on >= current_date)) st
     WHERE NOT sp.is_available AND st.qty < pm.quantity
     GROUP BY s.name, p.name
    UNION ALL
    SELECT 2, 'Заявка на закупку', s.name, m.name,
           pr.quantity::int || ' ' || m.unit || ' — ' ||
           CASE WHEN pr.is_auto THEN 'создана автоматически (остаток ниже минимума)'
                ELSE 'от флориста: ' || coalesce(pr.comment, '') END
      FROM purchase_request pr
      JOIN shop s USING (shop_id)
      JOIN material m USING (material_id)
) t
ORDER BY k, "магазин", "объект";
