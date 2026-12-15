-- =====================================================================
-- ЭТАП 4. Политики безопасности: контекст пользователя, вход, RLS
-- =====================================================================
\connect flower_shop
SET timezone TO 'Europe/Moscow';

-- =====================================================================
-- 1. Контекст текущего пользователя
-- =====================================================================

-- Сотрудник, от имени которого выполняется сеанс.
-- * прямое подключение к БД: логин роли PostgreSQL = app_user.login;
-- * подключение через графический интерфейс (служебная роль flower_app):
--   приложение после проверки пароля записывает id в параметр app.employee_id.
CREATE FUNCTION current_employee_id() RETURNS int
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
    v_id int;
BEGIN
    IF session_user = 'flower_app' THEN
        RETURN nullif(current_setting('app.employee_id', true), '')::int;
    END IF;
    SELECT employee_id INTO v_id FROM app_user
     WHERE login = session_user::text AND is_active;
    RETURN v_id;
END $$;

-- Проверки внутри SECURITY DEFINER опираются на сотрудника сеанса, а не владельца функции.
CREATE FUNCTION fn_actor_group() RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
    SELECT CASE WHEN (SELECT rolsuper FROM pg_roles WHERE rolname = session_user) THEN 'grp_admin'
    ELSE (SELECT p.db_group FROM app_user u JOIN employee e USING (employee_id)
            JOIN position p USING (position_id)
           WHERE e.employee_id = current_employee_id() AND u.is_active AND e.is_active
             AND u.failed_attempts < 5) END;
$$;

CREATE FUNCTION fn_can_access_shop(p_shop int) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
    SELECT coalesce(fn_actor_group() IN ('grp_admin', 'grp_analyst')
        OR (fn_actor_group() IS NOT NULL AND EXISTS (SELECT 1 FROM employee_shop
             WHERE employee_id = current_employee_id() AND shop_id = p_shop)), false);
$$;

-- Состоит ли текущая роль в группе (с учётом SET ROLE)
CREATE FUNCTION fn_has_group(p_group text) RETURNS boolean
LANGUAGE sql STABLE AS $$
    SELECT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = p_group)
           AND pg_has_role(current_user, p_group, 'USAGE');
$$;

-- Магазины, данные которых доступны текущему пользователю
CREATE FUNCTION fn_my_shops() RETURNS int[]
LANGUAGE sql STABLE AS $$
    SELECT CASE
        WHEN fn_has_group('grp_admin') OR fn_has_group('grp_analyst')
            THEN (SELECT array_agg(shop_id) FROM shop)
        ELSE coalesce((SELECT array_agg(shop_id) FROM employee_shop
                        WHERE employee_id = current_employee_id()), '{}')
    END;
$$;

-- =====================================================================
-- 2. Регистрация, вход и смена пароля (bcrypt через pgcrypto)
-- =====================================================================

-- Самостоятельная регистрация сотрудника: проверяется табельный номер и телефон;
-- учётная запись создаётся неактивной и активируется администратором
CREATE FUNCTION fn_register(p_login text, p_password text, p_employee_id int, p_phone text)
RETURNS int
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
    v_id int;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM employee e JOIN position p USING (position_id)
                    WHERE e.employee_id = p_employee_id AND e.phone = p_phone
                      AND e.is_active AND p.db_group IS NOT NULL) THEN
        RAISE EXCEPTION 'Сотрудник с таким табельным номером и телефоном не найден или не имеет доступа к ИС';
    END IF;
    IF EXISTS (SELECT 1 FROM app_user WHERE employee_id = p_employee_id) THEN
        RAISE EXCEPTION 'Для этого сотрудника учётная запись уже существует';
    END IF;
    INSERT INTO app_user (employee_id, login, password_hash, is_active)
    VALUES (p_employee_id, lower(p_login), fn_hash_password(p_password), false)
    RETURNING user_id INTO v_id;
    RETURN v_id;
END $$;

-- Проверка логина и пароля. После 5 неудачных попыток вход блокируется.
CREATE FUNCTION fn_authenticate(p_login text, p_password text)
RETURNS TABLE (user_id int, employee_id int, full_name text, position_name text,
               db_group text, shop_ids int[])
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
    u app_user%ROWTYPE;
BEGIN
    IF p_login IS NULL OR p_password IS NULL OR p_password = '' THEN
        RAISE EXCEPTION 'Неверный логин или пароль' USING ERRCODE = '28P01';
    END IF;
    SELECT * INTO u FROM app_user WHERE login = lower(p_login);
    IF NOT FOUND THEN
        PERFORM crypt(p_password, gen_salt('bf', 10));   -- выравнивание времени ответа
        RAISE EXCEPTION 'Неверный логин или пароль' USING ERRCODE = '28P01';
    END IF;
    IF u.failed_attempts >= 5 THEN
        RAISE EXCEPTION 'Учётная запись заблокирована, обратитесь к администратору' USING ERRCODE = '28000';
    END IF;
    IF u.password_hash <> crypt(p_password, u.password_hash) THEN
        UPDATE app_user SET failed_attempts = failed_attempts + 1 WHERE app_user.user_id = u.user_id;
        RETURN;   -- пустой результат = неверный пароль (счётчик при этом сохраняется)
    END IF;
    IF NOT u.is_active THEN
        RAISE EXCEPTION 'Учётная запись ещё не активирована администратором' USING ERRCODE = '28000';
    END IF;
    UPDATE app_user SET failed_attempts = 0, last_login_at = now() WHERE app_user.user_id = u.user_id;

    RETURN QUERY
    SELECT u.user_id, e.employee_id,
           concat_ws(' ', e.last_name, e.first_name, e.middle_name)::text,
           p.name::text, p.db_group::text,
           coalesce((SELECT array_agg(es.shop_id ORDER BY es.shop_id) FROM employee_shop es
                      WHERE es.employee_id = e.employee_id), '{}')
      FROM employee e JOIN position p USING (position_id)
     WHERE e.employee_id = u.employee_id;
END $$;

-- Проверка сохранённой веб-сессии при каждом запросе, без повторного ввода пароля.
CREATE FUNCTION fn_session_valid(p_user int, p_employee int, p_group text) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
    SELECT EXISTS (
        SELECT 1 FROM app_user u JOIN employee e USING (employee_id) JOIN position p USING (position_id)
         WHERE u.user_id = p_user AND u.employee_id = p_employee AND p.db_group = p_group
           AND u.is_active AND u.failed_attempts < 5 AND e.is_active);
$$;
GRANT EXECUTE ON FUNCTION fn_session_valid(int, int, text) TO flower_app;

-- Пользователь: смена собственного пароля
CREATE PROCEDURE sp_change_own_password(p_old text, p_new text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
SET password_encryption = 'scram-sha-256' AS $$
DECLARE
    v_login text;
    v_employee int;
BEGIN
    UPDATE app_user SET password_hash = fn_hash_password(p_new)
     WHERE employee_id = current_employee_id()
       AND password_hash = crypt(p_old, password_hash)
     RETURNING login, employee_id INTO v_login, v_employee;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Текущий пароль указан неверно';
    END IF;
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = v_login) THEN
        PERFORM fn_assert_managed_login(v_employee, v_login);
        EXECUTE format('ALTER ROLE %I PASSWORD %L', v_login, p_new);
    END IF;
END $$;

-- Служебной роли интерфейса доступны только регистрация и вход
GRANT EXECUTE ON FUNCTION fn_authenticate(text, text), fn_register(text, text, int, text) TO flower_app;
GRANT EXECUTE ON FUNCTION current_employee_id(), fn_has_group(text), fn_my_shops()
    TO grp_admin, grp_analyst, grp_manager, grp_florist, grp_seller;
GRANT EXECUTE ON PROCEDURE sp_change_own_password(text, text)
    TO grp_admin, grp_analyst, grp_manager, grp_florist, grp_seller;

-- ---------------------------------------------------------------------
-- 3. Политики безопасности на уровне строк (RLS)
-- ---------------------------------------------------------------------
ALTER TABLE shop_product      ENABLE ROW LEVEL SECURITY;
ALTER TABLE stock_batch       ENABLE ROW LEVEL SECURITY;
ALTER TABLE stock_movement    ENABLE ROW LEVEL SECURITY;
ALTER TABLE purchase_request  ENABLE ROW LEVEL SECURITY;
ALTER TABLE orders            ENABLE ROW LEVEL SECURITY;
ALTER TABLE order_item        ENABLE ROW LEVEL SECURITY;
ALTER TABLE order_exclusion   ENABLE ROW LEVEL SECURITY;
ALTER TABLE order_status_log  ENABLE ROW LEVEL SECURITY;
ALTER TABLE feedback          ENABLE ROW LEVEL SECURITY;
ALTER TABLE employee          ENABLE ROW LEVEL SECURITY;
ALTER TABLE app_user          ENABLE ROW LEVEL SECURITY;
ALTER TABLE customer          ENABLE ROW LEVEL SECURITY;

-- Администратор видит и меняет всё, аналитик — читает всё
DO $$
DECLARE
    t text;
BEGIN
    FOREACH t IN ARRAY ARRAY['shop_product', 'stock_batch', 'stock_movement', 'purchase_request',
                             'orders', 'order_item', 'order_exclusion', 'order_status_log',
                             'feedback', 'employee', 'app_user', 'customer']
    LOOP
        EXECUTE format('CREATE POLICY admin_all ON %I TO grp_admin USING (true) WITH CHECK (true)', t);
        IF t <> 'app_user' THEN
            EXECUTE format('CREATE POLICY analyst_read ON %I FOR SELECT TO grp_analyst USING (true)', t);
        END IF;
    END LOOP;
END $$;

CREATE POLICY staff_read ON customer FOR SELECT TO grp_manager, grp_seller
    USING (EXISTS (SELECT 1 FROM orders o WHERE o.customer_id = customer.customer_id));
CREATE POLICY staff_insert ON customer FOR INSERT TO grp_manager, grp_seller WITH CHECK (true);
CREATE POLICY staff_update ON customer FOR UPDATE TO grp_manager, grp_seller
    USING (EXISTS (SELECT 1 FROM orders o WHERE o.customer_id = customer.customer_id))
    WITH CHECK (EXISTS (SELECT 1 FROM orders o WHERE o.customer_id = customer.customer_id));

-- Ассортимент: только свои магазины
CREATE POLICY staff_read ON shop_product FOR SELECT
    TO grp_manager, grp_florist, grp_seller
    USING (shop_id = ANY (fn_my_shops()));
CREATE POLICY manager_update ON shop_product FOR UPDATE TO grp_manager
    USING (shop_id = ANY (fn_my_shops())) WITH CHECK (shop_id = ANY (fn_my_shops()));

-- Склад: менеджер — свой магазин полностью, флорист — чтение
CREATE POLICY staff_read ON stock_batch FOR SELECT TO grp_manager, grp_florist
    USING (shop_id = ANY (fn_my_shops()));
CREATE POLICY manager_insert ON stock_batch FOR INSERT TO grp_manager
    WITH CHECK (shop_id = ANY (fn_my_shops()));
CREATE POLICY manager_update ON stock_batch FOR UPDATE TO grp_manager
    USING (shop_id = ANY (fn_my_shops())) WITH CHECK (shop_id = ANY (fn_my_shops()));

-- Движения склада видны, если видна партия (подзапрос сам проходит через RLS stock_batch)
CREATE POLICY staff_read ON stock_movement FOR SELECT TO grp_manager
    USING (EXISTS (SELECT 1 FROM stock_batch b WHERE b.batch_id = stock_movement.batch_id));
CREATE POLICY manager_insert ON stock_movement FOR INSERT TO grp_manager
    WITH CHECK (EXISTS (SELECT 1 FROM stock_batch b WHERE b.batch_id = stock_movement.batch_id));

-- Заявки на закупку
CREATE POLICY staff_read ON purchase_request FOR SELECT TO grp_manager, grp_florist
    USING (shop_id = ANY (fn_my_shops()));
CREATE POLICY staff_insert ON purchase_request FOR INSERT TO grp_manager, grp_florist
    WITH CHECK (shop_id = ANY (fn_my_shops()));
CREATE POLICY manager_update ON purchase_request FOR UPDATE TO grp_manager
    USING (shop_id = ANY (fn_my_shops())) WITH CHECK (shop_id = ANY (fn_my_shops()));
CREATE POLICY manager_delete ON purchase_request FOR DELETE TO grp_manager
    USING (shop_id = ANY (fn_my_shops()));

-- Заказы
CREATE POLICY staff_read ON orders FOR SELECT TO grp_manager, grp_florist, grp_seller
    USING (shop_id = ANY (fn_my_shops()));
CREATE POLICY staff_insert ON orders FOR INSERT TO grp_manager, grp_seller
    WITH CHECK (shop_id = ANY (fn_my_shops()));
CREATE POLICY staff_update ON orders FOR UPDATE TO grp_manager, grp_florist, grp_seller
    USING (shop_id = ANY (fn_my_shops())) WITH CHECK (shop_id = ANY (fn_my_shops()));
CREATE POLICY manager_delete ON orders FOR DELETE TO grp_manager
    USING (shop_id = ANY (fn_my_shops()));

-- Дочерние таблицы заказа: доступ есть, если виден сам заказ
DO $$
DECLARE
    t text;
BEGIN
    FOREACH t IN ARRAY ARRAY['order_item', 'order_exclusion', 'order_status_log', 'feedback']
    LOOP
        EXECUTE format($p$CREATE POLICY staff_read ON %1$I FOR SELECT
                         TO grp_manager, grp_florist, grp_seller
                         USING (EXISTS (SELECT 1 FROM orders o WHERE o.order_id = %1$I.order_id))$p$, t);
        IF t <> 'order_status_log' THEN
            EXECUTE format($p$CREATE POLICY staff_insert ON %1$I FOR INSERT
                             TO grp_manager, grp_seller
                             WITH CHECK (EXISTS (SELECT 1 FROM orders o WHERE o.order_id = %1$I.order_id))$p$, t);
            EXECUTE format($p$CREATE POLICY manager_modify ON %1$I FOR UPDATE TO grp_manager
                             USING (EXISTS (SELECT 1 FROM orders o WHERE o.order_id = %1$I.order_id))$p$, t);
            EXECUTE format($p$CREATE POLICY manager_delete ON %1$I FOR DELETE TO grp_manager
                             USING (EXISTS (SELECT 1 FROM orders o WHERE o.order_id = %1$I.order_id))$p$, t);
        END IF;
    END LOOP;
END $$;

-- Сотрудники: менеджер видит коллег своих магазинов, остальные — только себя
CREATE POLICY manager_read ON employee FOR SELECT TO grp_manager
    USING (EXISTS (SELECT 1 FROM employee_shop es
                    WHERE es.employee_id = employee.employee_id
                      AND es.shop_id = ANY (fn_my_shops())));
CREATE POLICY self_read ON employee FOR SELECT TO grp_florist, grp_seller
    USING (employee_id = current_employee_id());

-- Продавец может уточнить оценку клиента по заказу своего магазина
CREATE POLICY seller_update ON feedback FOR UPDATE TO grp_seller
    USING (EXISTS (SELECT 1 FROM orders o WHERE o.order_id = feedback.order_id));
