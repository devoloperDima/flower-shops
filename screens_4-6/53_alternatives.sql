\set ON_ERROR_STOP 0
\echo '--- «Прованс» на завтра 13:30 в студии «Флора на Арбате» (1 флорист, 1 место сборки)'
SELECT fn_check_capacity(2, date_trunc('day', now()) + interval '1 day 13:30', 30, 'pickup') AS "причина отказа";
SELECT option_no AS "№", CASE alt_type WHEN 'other_time' THEN 'другое время' ELSE 'другой магазин' END AS "вариант",
       shop_name AS "магазин", to_char(suggested_due, 'DD.MM HH24:MI') AS "время", distance_km AS "км", note AS "пояснение"
  FROM fn_suggest_alternatives(2, date_trunc('day', now()) + interval '1 day 13:30', '[{"product_id": 5, "qty": 1}]', 'pickup');
\echo '--- попытка оформить заказ: исключение FLW01, варианты передаются в DETAIL (JSON)'
\set VERBOSITY terse
SELECT fn_create_order(2, '+79031000009', 'Ильин К. Ю.', 'pickup', date_trunc('day', now()) + interval '1 day 13:30', '[{"product_id": 5, "qty": 1}]');
