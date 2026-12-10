SELECT orders_completed AS "выполнено заказов", revenue AS "доход сети", avg_check AS "средний чек" FROM v_report_network_revenue;
SELECT shop_name AS "магазин", city AS "город", orders_completed AS "заказов", revenue AS "доход", avg_check AS "ср. чек", share_pct AS "доля, %" FROM v_report_shop_revenue ORDER BY revenue DESC;
SELECT popularity_rank AS "место", product AS "позиция", category AS "категория", units_sold AS "продано", revenue AS "выручка" FROM v_report_product_popularity ORDER BY popularity_rank, product LIMIT 6;
