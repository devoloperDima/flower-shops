\echo '--- сотрудник из Москвы -> магазин в Санкт-Петербурге'
INSERT INTO employee_shop (employee_id, shop_id, city_id) VALUES (6, 5, 1);
\echo '--- пароль открытым текстом'
INSERT INTO app_user (employee_id, login, password_hash) VALUES (7, 'test', 'qwerty123');
\echo '--- неверный почтовый индекс'
UPDATE shop SET postal_code = '12345' WHERE shop_id = 1;
\echo '--- удаление позиции, которая продаётся'
DELETE FROM product WHERE product_id = 1;
