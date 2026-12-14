-- =====================================================================
-- ЭТАП 3. Роли, группы ролей и привилегии
-- =====================================================================
\connect flower_shop

-- Пароли ролей PostgreSQL хранятся сервером только как SCRAM-SHA-256
SET password_encryption = 'scram-sha-256';

-- Функции, которые будут созданы дальше, по умолчанию никому не доступны:
-- право EXECUTE выдаётся явно
ALTER DEFAULT PRIVILEGES REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC;

-- ---------------------------------------------------------------------
-- 1. Группы ролей (NOLOGIN) и служебная роль графического интерфейса
-- ---------------------------------------------------------------------
DO $roles$
DECLARE
    g text;
BEGIN
    FOREACH g IN ARRAY ARRAY['grp_admin', 'grp_analyst', 'grp_manager', 'grp_florist', 'grp_seller']
    LOOP
        IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = g) THEN
            EXECUTE format('CREATE ROLE %I NOLOGIN', g);
        END IF;
    END LOOP;
    -- Приложение подключается под flower_app и после проверки пароля
    -- пользователя переключается в его группу командой SET ROLE.
    -- NOINHERIT: без SET ROLE flower_app сам не имеет прав групп.
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'flower_app') THEN
        -- пароль задан готовым SCRAM-SHA-256-верификатором: открытого пароля в скрипте нет
        CREATE ROLE flower_app LOGIN NOINHERIT CONNECTION LIMIT 50
            PASSWORD 'SCRAM-SHA-256$4096:sc0pOO0Egrncu4Duyj6JqA==$Rdz2W4zq+kKS21IKB2ovvcAXTEyWwj+HWYPndQtl0SY=:BV1kTuGv8D68ln5idnlQcweRUy2dUwgWwQ4n+AiCs7A=';
    END IF;
END $roles$;

COMMENT ON ROLE grp_admin   IS 'Администраторы ИС: полный доступ';
COMMENT ON ROLE grp_analyst IS 'Аналитики: чтение всех данных и отчёты';
COMMENT ON ROLE grp_manager IS 'Менеджеры: заказы и склад своего магазина';
COMMENT ON ROLE grp_florist IS 'Флористы: сборка заказов, просмотр запасов, заявки на закупку';
COMMENT ON ROLE grp_seller  IS 'Продавцы: ассортимент и оформление заказов своего магазина';

GRANT grp_admin, grp_analyst, grp_manager, grp_florist, grp_seller TO flower_app;

-- ---------------------------------------------------------------------
-- 2. Доступ к базе и схеме
-- ---------------------------------------------------------------------
REVOKE ALL ON DATABASE flower_shop FROM PUBLIC;
GRANT CONNECT ON DATABASE flower_shop
    TO grp_admin, grp_analyst, grp_manager, grp_florist, grp_seller, flower_app;

REVOKE CREATE ON SCHEMA public FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO grp_admin, grp_analyst, grp_manager, grp_florist, grp_seller, flower_app;

-- ---------------------------------------------------------------------
-- 3. Администраторы — полный доступ
-- ---------------------------------------------------------------------
GRANT ALL ON ALL TABLES    IN SCHEMA public TO grp_admin;
GRANT ALL ON ALL SEQUENCES IN SCHEMA public TO grp_admin;
-- объекты следующих этапов (функции, представления) администратор получит автоматически
ALTER DEFAULT PRIVILEGES GRANT ALL ON TABLES TO grp_admin;
ALTER DEFAULT PRIVILEGES GRANT ALL ON SEQUENCES TO grp_admin;
ALTER DEFAULT PRIVILEGES GRANT EXECUTE ON FUNCTIONS TO grp_admin;

-- ---------------------------------------------------------------------
-- 4. Аналитики — чтение всех таблиц (кроме учётных записей) и отчёты
-- ---------------------------------------------------------------------
GRANT SELECT ON ALL TABLES IN SCHEMA public TO grp_analyst;
REVOKE SELECT ON app_user FROM grp_analyst;                     -- хеши паролей аналитику не нужны
ALTER DEFAULT PRIVILEGES GRANT SELECT ON TABLES TO grp_analyst;   -- будущие представления-отчёты

-- ---------------------------------------------------------------------
-- 5. Сотрудники магазинов: общие справочники
-- ---------------------------------------------------------------------
GRANT SELECT ON city, shop_format, position, shop, category, product, material_type,
                material, product_material, employee_shop
    TO grp_manager, grp_florist, grp_seller;
-- зарплата и дата рождения сотрудникам магазинов недоступны (привилегии на столбцы);
-- строки (только свой магазин / только себя) ограничит RLS на этапе 4
GRANT SELECT (employee_id, last_name, first_name, middle_name, phone, email, position_id,
              hire_date, city_id, about, is_active)
    ON employee TO grp_manager, grp_florist, grp_seller;
GRANT SELECT ON shop_product TO grp_manager, grp_florist, grp_seller;

-- Заказы (строки ограничены RLS своим магазином)
GRANT SELECT ON orders, order_item, order_exclusion, order_status_log, feedback
    TO grp_manager, grp_florist, grp_seller;

-- ---------------------------------------------------------------------
-- 6. Менеджеры: заказы, клиенты и склад своего магазина
-- ---------------------------------------------------------------------
GRANT INSERT, UPDATE, DELETE ON orders, order_item, order_exclusion, feedback TO grp_manager;
GRANT SELECT, INSERT, UPDATE ON customer TO grp_manager;
GRANT UPDATE (is_on_sale) ON shop_product TO grp_manager;
GRANT SELECT ON supplier, supplier_material TO grp_manager, grp_florist;
GRANT SELECT, INSERT, UPDATE ON stock_batch TO grp_manager;
GRANT SELECT, INSERT ON stock_movement TO grp_manager;
GRANT SELECT, INSERT, UPDATE, DELETE ON purchase_request TO grp_manager;
GRANT USAGE ON ALL SEQUENCES IN SCHEMA public TO grp_manager;

-- ---------------------------------------------------------------------
-- 7. Флористы: сборка заказов, просмотр запасов, заявки на закупку
-- ---------------------------------------------------------------------
GRANT UPDATE (status, florist_id) ON orders TO grp_florist;
GRANT SELECT ON stock_batch TO grp_florist;
GRANT SELECT, INSERT ON purchase_request TO grp_florist;
GRANT USAGE ON SEQUENCE purchase_request_request_id_seq TO grp_florist;

-- ---------------------------------------------------------------------
-- 8. Продавцы: ассортимент, оформление заказов и контроль статуса
-- ---------------------------------------------------------------------
GRANT INSERT ON orders, order_item, order_exclusion, feedback TO grp_seller;
GRANT UPDATE (rating, comment) ON feedback TO grp_seller;   -- уточнение оценки клиента
GRANT UPDATE (status, courier_id) ON orders TO grp_seller;
GRANT SELECT, INSERT, UPDATE ON customer TO grp_seller;
GRANT USAGE ON SEQUENCE orders_order_id_seq, customer_customer_id_seq TO grp_seller;

-- ---------------------------------------------------------------------
-- 9. Выдача доступа администратором: логин и пароль сотрудника
--    (пароль хешируется bcrypt; группа определяется должностью)
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_hash_password(p_password text) RETURNS text
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
    IF length(p_password) < 8 OR p_password !~ '[0-9]' OR p_password !~ '[A-Za-zА-Яа-я]' THEN
        RAISE EXCEPTION 'Пароль должен быть не короче 8 символов и содержать буквы и цифры';
    END IF;
    RETURN crypt(p_password, gen_salt('bf', 10));
END $$;

-- Служебные и чужие роли PostgreSQL нельзя изменять через учётные записи ИС.
CREATE FUNCTION fn_assert_managed_login(p_employee_id int, p_login text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
    r pg_roles%ROWTYPE;
BEGIN
    SELECT * INTO r FROM pg_roles WHERE rolname = p_login;
    IF p_login = 'postgres' OR p_login = 'flower_app' OR p_login ~ '^(pg_|grp_)'
       OR coalesce(r.rolsuper OR r.rolcreaterole OR r.rolcreatedb OR r.rolreplication OR r.rolbypassrls, false) THEN
        RAISE EXCEPTION 'Имя % зарезервировано для служебной роли', p_login USING ERRCODE = '42501';
    END IF;
    IF r.oid IS NOT NULL AND NOT EXISTS (
            SELECT 1 FROM app_user WHERE employee_id = p_employee_id AND login = p_login
              AND shobj_description(r.oid, 'pg_authid') = format('flower_shop employee_id=%s', p_employee_id)) THEN
        RAISE EXCEPTION 'Роль % не принадлежит этой учётной записи', p_login USING ERRCODE = '42501';
    END IF;
END $$;

-- Прямая роль получает только текущую группу должности сотрудника.
CREATE PROCEDURE sp_sync_employee_role(p_employee int)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
    r record;
    g text;
BEGIN
    SELECT u.login, u.is_active AND e.is_active AS active, p.db_group INTO r
      FROM app_user u JOIN employee e USING (employee_id) JOIN position p USING (position_id)
     WHERE u.employee_id = p_employee;
    IF NOT FOUND OR NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r.login) THEN
        RETURN;
    END IF;
    PERFORM fn_assert_managed_login(p_employee, r.login);
    FOR g IN SELECT parent.rolname FROM pg_auth_members m
              JOIN pg_roles parent ON parent.oid = m.roleid JOIN pg_roles child ON child.oid = m.member
             WHERE child.rolname = r.login
               AND parent.rolname IN ('grp_admin','grp_analyst','grp_manager','grp_florist','grp_seller')
    LOOP
        EXECUTE format('REVOKE %I FROM %I', g, r.login);
    END LOOP;
    IF r.db_group IS NOT NULL THEN
        EXECUTE format('GRANT %I TO %I', r.db_group, r.login);
    END IF;
    EXECUTE format('ALTER ROLE %I %s', r.login,
                   CASE WHEN r.active AND r.db_group IS NOT NULL THEN 'LOGIN' ELSE 'NOLOGIN' END);
END $$;

CREATE FUNCTION trg_employee_role_sync() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
    CALL sp_sync_employee_role(NEW.employee_id);
    RETURN NEW;
END $$;
CREATE TRIGGER employee_role_sync
    AFTER UPDATE OF position_id, is_active ON employee
    FOR EACH ROW WHEN (OLD.position_id IS DISTINCT FROM NEW.position_id OR OLD.is_active IS DISTINCT FROM NEW.is_active)
    EXECUTE FUNCTION trg_employee_role_sync();

-- Администратор: выдача логина и пароля. При p_db_role = true дополнительно
-- создаётся роль PostgreSQL (пароль хранится сервером в виде SCRAM-SHA-256)
-- и включается в группу, соответствующую должности.
CREATE PROCEDURE sp_admin_create_user(p_employee_id int, p_login text, p_password text,
                                      p_db_role boolean DEFAULT false)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
SET password_encryption = 'scram-sha-256' AS $$
DECLARE
    v_group text;
    v_old_login text;
BEGIN
    p_login := lower(p_login);
    SELECT login INTO v_old_login FROM app_user WHERE employee_id = p_employee_id FOR UPDATE;
    PERFORM fn_assert_managed_login(p_employee_id, p_login);
    IF v_old_login IS DISTINCT FROM p_login
       AND EXISTS (SELECT 1 FROM pg_roles WHERE rolname = v_old_login) THEN
        RAISE EXCEPTION 'Нельзя менять логин учётной записи с прямой ролью PostgreSQL';
    END IF;
    SELECT p.db_group INTO v_group
      FROM employee e JOIN position p USING (position_id) WHERE e.employee_id = p_employee_id;
    IF v_group IS NULL THEN
        RAISE EXCEPTION 'Должность сотрудника % не предполагает доступа к ИС', p_employee_id;
    END IF;

    INSERT INTO app_user (employee_id, login, password_hash, is_active)
    VALUES (p_employee_id, lower(p_login), fn_hash_password(p_password), true)
    ON CONFLICT (employee_id) DO UPDATE
        SET login = EXCLUDED.login, password_hash = EXCLUDED.password_hash,
            is_active = true, failed_attempts = 0;

    IF p_db_role THEN
        IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = lower(p_login)) THEN
            EXECUTE format('ALTER ROLE %I LOGIN PASSWORD %L', lower(p_login), p_password);
        ELSE
            EXECUTE format('CREATE ROLE %I LOGIN PASSWORD %L', lower(p_login), p_password);
        END IF;
        EXECUTE format('COMMENT ON ROLE %I IS %L', p_login, format('flower_shop employee_id=%s', p_employee_id));
        CALL sp_sync_employee_role(p_employee_id);
    END IF;
END $$;

-- Администратор: активация / блокировка учётной записи, сброс пароля
CREATE PROCEDURE sp_admin_set_user_state(p_user_id int, p_active boolean,
                                         p_new_password text DEFAULT NULL)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
SET password_encryption = 'scram-sha-256' AS $$
DECLARE
    v_login text;
    v_employee int;
BEGIN
    SELECT login, employee_id INTO v_login, v_employee FROM app_user WHERE user_id = p_user_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Пользователь % не найден', p_user_id;
    END IF;
    PERFORM fn_assert_managed_login(v_employee, v_login);
    UPDATE app_user
       SET is_active = p_active, failed_attempts = 0,
           password_hash = CASE WHEN p_new_password IS NULL THEN password_hash
                                ELSE fn_hash_password(p_new_password) END
     WHERE user_id = p_user_id
     RETURNING login INTO v_login;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Пользователь % не найден', p_user_id;
    END IF;

    -- Веб-учётная запись и одноимённая прямая роль блокируются согласованно.
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = v_login) THEN
        CALL sp_sync_employee_role(v_employee);
        IF p_new_password IS NOT NULL THEN
            EXECUTE format('ALTER ROLE %I PASSWORD %L', v_login, p_new_password);
        END IF;
    END IF;
END $$;

GRANT EXECUTE ON FUNCTION fn_hash_password(text) TO grp_admin;
GRANT EXECUTE ON PROCEDURE sp_admin_create_user(int, text, text, boolean),
                           sp_admin_set_user_state(int, boolean, text) TO grp_admin;

-- ---------------------------------------------------------------------
-- 10. Пользовательские роли PostgreSQL для сотрудников с учётными записями.
--     Пароли заданы готовыми SCRAM-SHA-256-верификаторами (открытых паролей нет).
--     Каждая роль включается в группу по должности и наследует её права.
-- ---------------------------------------------------------------------
DO $users$
DECLARE
    r record;
BEGIN
    FOR r IN SELECT * FROM (VALUES
        ('admin', 'grp_admin',
         'SCRAM-SHA-256$4096:Z9WnGLpyNya2UQ6ELyb2AA==$LGj1wdy/xGJgkGsI4zk18dObFFVlsCZplzJfAugStEU=:DLnJKeS535uBbFbeR7SHcphqPspcmNX3j7aQB5TCkr4='),
        ('analyst', 'grp_analyst',
         'SCRAM-SHA-256$4096:qRjyQI2PjavhzMU4MEdVGQ==$1gug9rhPtTaIFWjBb+d/si84xSel5+r/0wd7rvHG0dw=:N7TooF3Ohob/VSkI3ncUnNgoOXFHhtsK1t9Uh/mOkqI='),
        ('florist.lebedeva', 'grp_florist',
         'SCRAM-SHA-256$4096:DwlBo9XMx4B5+FImh4BsfA==$wau9LwRJklgADSd1SIcBB6s4AzUWvJGAwsiPTw4z28k=:Fpb7BrMDBKUQW02KqTbMSQy8YFduBJp6HZbE0JluXJg='),
        ('florist.morozova', 'grp_florist',
         'SCRAM-SHA-256$4096:uSaFIPu/Q5l5n9HLLlI52Q==$ZML9g4xrALHdEb52+04l0SWT6OfHUqaRV8jOiL4vaG0=:wXfdMGn7jW4q0iXqkkfEGKRTd2dtkXtVxGoM0kqHSv8='),
        ('manager.popova', 'grp_manager',
         'SCRAM-SHA-256$4096:h5c1FvUCWz7cs/ByHh+CUQ==$7FOPrUf7pADfjWp14FXcChX4hlP9iWGESKTbocc65Kc=:Uzum5OpCzVxgqi9cMNimS1vvHHvIjGn1ObrwAxkTQw0='),
        ('manager.sokolova', 'grp_manager',
         'SCRAM-SHA-256$4096:49UWDliklPcKQD1fBrk2gQ==$rZdvb2mbmsT4X0Gbb/shmKAGysUdwKkkXc8rgvukw58=:rv//M8nWRqgBCuRL6vPUCTwH40rfo6xQKhUqcLVsB4c='),
        ('manager.volkov', 'grp_manager',
         'SCRAM-SHA-256$4096:ouDzeyq5grCXVNluObncwA==$3MWC4oWgI64E0g6erApqn3qUf3UR1QkqIF7eoNheSpY=:KnDvuMsGG6Vta58ZNjFozSEfJGrvO+5JWliu2O3bvSI='),
        ('seller.belov', 'grp_seller',
         'SCRAM-SHA-256$4096:+tqwhKgFawHfTyiH5+S+MA==$QO3zi7dGRQAR7AJCHuYkPYrfZQKLVq8XDZ8lB5JNf3s=:AYPfGQ8NlvSllzdQNWSn50i/Mogp7fhdR4plth0et3w='),
        ('seller.semenov', 'grp_seller',
         'SCRAM-SHA-256$4096:irKIaIba+ECMvXjQeuCjxQ==$+Y8fyzUevrp3N1RorRv0884X9WaOuetBdwVMHeMJqgk=:rASytuxT1oOiQpuyZfNFZrjvDokxX9ND4mBZOxiXkfM=')
    ) v(login, grp, verifier)
    LOOP
        IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r.login) THEN
            EXECUTE format('CREATE ROLE %I LOGIN PASSWORD %L', r.login, r.verifier);
        ELSE
            EXECUTE format('ALTER ROLE %I LOGIN PASSWORD %L', r.login, r.verifier);
        END IF;
        EXECUTE format('GRANT %I TO %I', r.grp, r.login);
        EXECUTE format('COMMENT ON ROLE %I IS %L', r.login,
                       (SELECT format('flower_shop employee_id=%s', employee_id) FROM app_user WHERE login = r.login));
    END LOOP;
END $users$;
