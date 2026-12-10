-- Проверка: СУБД отклоняет операции, нарушающие целостность.
-- Каждая операция выполняется и откатывается; данные не меняются.
CREATE OR REPLACE FUNCTION pg_temp.check_anomalies()
RETURNS TABLE ("№" int, "операция" text, "ответ СУБД" text)
LANGUAGE plpgsql AS $$
DECLARE
    ops text[][] := ARRAY[
        ['Сотрудник из Москвы -> магазин в Санкт-Петербурге',
         'INSERT INTO employee_shop (employee_id, shop_id, city_id) VALUES (6, 5, 1)'],
        ['Пароль открытым текстом',
         'INSERT INTO app_user (employee_id, login, password_hash) VALUES (7, ''test'', ''qwerty123'')'],
        ['Неверный почтовый индекс',
         'UPDATE shop SET postal_code = ''12345'' WHERE shop_id = 1'],
        ['Удаление позиции, которая продаётся',
         'DELETE FROM product WHERE product_id = 1']];
BEGIN
    FOR i IN 1 .. array_length(ops, 1) LOOP
        "№" := i;
        "операция" := ops[i][1];
        BEGIN
            EXECUTE ops[i][2];
            "ответ СУБД" := 'ВЫПОЛНЕНО — ограничение не сработало!';
            RAISE EXCEPTION USING ERRCODE = 'P0099';      -- откат успешной операции
        EXCEPTION
            WHEN SQLSTATE 'P0099' THEN NULL;
            WHEN others THEN "ответ СУБД" := 'ОТКЛОНЕНО: ' || SQLERRM;
        END;
        RETURN NEXT;
    END LOOP;
END $$;

SELECT * FROM pg_temp.check_anomalies();
