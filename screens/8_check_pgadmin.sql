-- Проверка привилегий: операции выполняются от имени разных ролей
-- (SET ROLE), каждая затем откатывается — данные не меняются.
CREATE OR REPLACE FUNCTION pg_temp.check_privileges()
RETURNS TABLE ("№" int, "роль" text, "операция" text, "результат" text)
LANGUAGE plpgsql AS $$
DECLARE
    tests text[][] := ARRAY[
        ['manager.popova',   'SELECT count(*) FROM orders'],
        ['manager.popova',   'SELECT last_name, phone FROM employee LIMIT 1'],
        ['manager.popova',   'SELECT salary FROM employee LIMIT 1'],
        ['manager.popova',   'SELECT * FROM app_user LIMIT 1'],
        ['manager.popova',   'UPDATE orders SET wishes = wishes WHERE order_id = 1'],
        ['florist.morozova', 'UPDATE orders SET status = status WHERE order_id = 1'],
        ['florist.morozova', 'UPDATE orders SET wishes = wishes WHERE order_id = 1'],
        ['florist.morozova', 'DELETE FROM orders WHERE order_id = 1'],
        ['seller.semenov',   'SELECT count(*) FROM stock_batch'],
        ['seller.semenov',   'DELETE FROM orders WHERE order_id = 1'],
        ['analyst',          'SELECT salary FROM employee LIMIT 1'],
        ['analyst',          'DELETE FROM orders WHERE order_id = 1'],
        ['analyst',          'INSERT INTO city (name) VALUES (''Казань'')']];
    n bigint;
BEGIN
    FOR i IN 1 .. array_length(tests, 1) LOOP
        "№" := i;
        "роль" := tests[i][1];
        "операция" := tests[i][2];
        BEGIN
            EXECUTE format('SET LOCAL ROLE %I', tests[i][1]);
            EXECUTE tests[i][2];
            GET DIAGNOSTICS n = ROW_COUNT;
            "результат" := 'разрешено (строк: ' || n || ')';
            RAISE EXCEPTION USING ERRCODE = 'P0099';          -- откат операции и SET ROLE
        EXCEPTION
            WHEN SQLSTATE 'P0099' THEN NULL;
            WHEN insufficient_privilege THEN "результат" := 'ЗАПРЕЩЕНО: ' || SQLERRM;
            WHEN others THEN "результат" := 'ошибка: ' || SQLERRM;
        END;
        RETURN NEXT;
    END LOOP;
END $$;

SELECT * FROM pg_temp.check_privileges();
