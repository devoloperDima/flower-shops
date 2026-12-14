-- Применяется после 20261211_order_staff_access.sql к существующей базе.
\set ON_ERROR_STOP on
\connect flower_shop
BEGIN;
ALTER TABLE stock_movement DROP CONSTRAINT IF EXISTS stock_movement_check;

CREATE OR REPLACE FUNCTION fn_assert_managed_login(p_employee_id int, p_login text) RETURNS void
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

CREATE OR REPLACE PROCEDURE sp_admin_create_user(p_employee_id int, p_login text, p_password text,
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
        EXECUTE format('GRANT %I TO %I', v_group, lower(p_login));
        EXECUTE format('COMMENT ON ROLE %I IS %L', p_login, format('flower_shop employee_id=%s', p_employee_id));
    END IF;
END $$;

CREATE OR REPLACE PROCEDURE sp_admin_set_user_state(p_user_id int, p_active boolean,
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
        EXECUTE format('ALTER ROLE %I %s', v_login,
                       CASE WHEN p_active THEN 'LOGIN' ELSE 'NOLOGIN' END);
        IF p_new_password IS NOT NULL THEN
            EXECUTE format('ALTER ROLE %I PASSWORD %L', v_login, p_new_password);
        END IF;
    END IF;
END $$;

CREATE OR REPLACE FUNCTION fn_session_valid(p_user int, p_employee int, p_group text) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
    SELECT EXISTS (
        SELECT 1 FROM app_user u JOIN employee e USING (employee_id) JOIN position p USING (position_id)
         WHERE u.user_id = p_user AND u.employee_id = p_employee AND p.db_group = p_group
           AND u.is_active AND u.failed_attempts < 5 AND e.is_active);
$$;

CREATE OR REPLACE FUNCTION trg_stock_movement_order() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
    IF NEW.kind IN ('consume', 'return') AND NEW.order_id IS NULL
       AND (TG_OP = 'INSERT' OR OLD.order_id IS NULL
            OR EXISTS (SELECT 1 FROM orders WHERE order_id = OLD.order_id)) THEN
        RAISE EXCEPTION 'Для списания или возврата необходимо указать заказ' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION fn_consume_materials(p_order bigint, p_product int, p_qty int) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
    v_shop   int;
    r        record;
    b        record;
    v_need   numeric;
    v_take   numeric;
BEGIN
    SELECT shop_id INTO v_shop FROM orders WHERE order_id = p_order;

    FOR r IN SELECT pm.material_id, m.name, pm.quantity * p_qty AS need
               FROM product_material pm JOIN material m USING (material_id)
              WHERE pm.product_id = p_product
                AND NOT EXISTS (SELECT 1 FROM order_exclusion x
                                 WHERE x.order_id = p_order AND x.material_id = pm.material_id)
              ORDER BY pm.material_id
    LOOP
        IF fn_material_stock(v_shop, r.material_id) < r.need THEN
            RAISE EXCEPTION 'Недостаточно материала «%»: требуется %, в наличии %',
                  r.name, r.need, fn_material_stock(v_shop, r.material_id)
                  USING ERRCODE = 'FLW02';
        END IF;

        v_need := r.need;
        FOR b IN SELECT batch_id, qty_left FROM stock_batch
                  WHERE shop_id = v_shop AND material_id = r.material_id AND qty_left > 0
                    AND (expires_on IS NULL OR expires_on >= current_date)
                  ORDER BY expires_on NULLS LAST, batch_id
                  FOR UPDATE
        LOOP
            v_take := least(b.qty_left, v_need);
            UPDATE stock_batch SET qty_left = qty_left - v_take WHERE batch_id = b.batch_id;
            INSERT INTO stock_movement (batch_id, kind, quantity, order_id, product_id, employee_id)
            VALUES (b.batch_id, 'consume', v_take, p_order, p_product, current_employee_id());
            v_need := v_need - v_take;
            EXIT WHEN v_need <= 0;
        END LOOP;
        IF v_need > 0 THEN
            RAISE EXCEPTION 'Недостаточно материала «%» после резервирования: не хватает %', r.name, v_need
                USING ERRCODE = 'FLW02';
        END IF;
    END LOOP;
END $$;

CREATE OR REPLACE FUNCTION fn_create_order(p_shop int, p_customer_phone text, p_customer_name text,
                                p_kind order_kind, p_due timestamptz, p_items jsonb,
                                p_delivery_address text DEFAULT NULL,
                                p_color_palette text DEFAULT NULL,
                                p_card_text text DEFAULT NULL,
                                p_wishes text DEFAULT NULL,
                                p_exclude_materials int[] DEFAULT NULL) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE
    v_reason   text;
    v_alts     jsonb;
    v_customer int;
    v_order    bigint;
BEGIN
    IF p_items IS NULL OR jsonb_array_length(p_items) = 0 THEN
        RAISE EXCEPTION 'Заказ должен содержать хотя бы одну позицию';
    END IF;
    IF NOT (p_shop = ANY (fn_my_shops())) THEN
        RAISE EXCEPTION 'Нет доступа к магазину %', p_shop USING ERRCODE = '42501';
    END IF;
    -- Общие сотрудники работают только в одном городе; резервируем его мощность последовательно.
    PERFORM pg_advisory_xact_lock(1718382450, city_id) FROM shop WHERE shop_id = p_shop;
    IF NOT fn_items_available(p_shop, p_items, p_exclude_materials) THEN
        SELECT jsonb_agg(a) INTO v_alts
          FROM fn_suggest_alternatives(p_shop, p_due, p_items, p_kind, 3, p_exclude_materials) a WHERE a.alt_type = 'other_shop';
        RAISE EXCEPTION 'Часть позиций недоступна в магазине (не хватает цветов или материалов)'
              USING ERRCODE = 'FLW01', DETAIL = coalesce(v_alts, '[]')::text;
    END IF;

    v_reason := fn_check_capacity(p_shop, p_due, fn_items_minutes(p_items), p_kind);
    IF v_reason IS NOT NULL THEN
        SELECT jsonb_agg(a) INTO v_alts
          FROM fn_suggest_alternatives(p_shop, p_due, p_items, p_kind, 3, p_exclude_materials) a;
        RAISE EXCEPTION 'Магазин не успевает выполнить заказ к %: %',
              to_char(p_due, 'DD.MM.YYYY HH24:MI'), v_reason
              USING ERRCODE = 'FLW01', DETAIL = coalesce(v_alts, '[]')::text,
                    HINT = 'Выберите один из предложенных вариантов';
    END IF;

    INSERT INTO customer (full_name, phone) VALUES (p_customer_name, p_customer_phone)
    ON CONFLICT (phone) DO UPDATE SET full_name = coalesce(EXCLUDED.full_name, customer.full_name)
    RETURNING customer_id INTO v_customer;

    INSERT INTO orders (shop_id, customer_id, kind, due_at, delivery_address,
                        color_palette, card_text, wishes)
    VALUES (p_shop, v_customer, p_kind, p_due, p_delivery_address,
            p_color_palette, p_card_text, p_wishes)
    RETURNING order_id INTO v_order;

    -- Исключения должны быть видны триггеру списания уже при вставке позиций.
    INSERT INTO order_exclusion (order_id, material_id)
    SELECT v_order, unnest(p_exclude_materials)
    ON CONFLICT DO NOTHING;

    INSERT INTO order_item (order_id, product_id, quantity)
    SELECT v_order, (i->>'product_id')::int, (i->>'qty')::int
      FROM jsonb_array_elements(p_items) i;

    RETURN v_order;
END $$;

DROP TRIGGER IF EXISTS stock_movement_order ON stock_movement;
CREATE TRIGGER stock_movement_order
    BEFORE INSERT OR UPDATE OF kind, order_id ON stock_movement
    FOR EACH ROW EXECUTE FUNCTION trg_stock_movement_order();
GRANT EXECUTE ON FUNCTION fn_session_valid(int, int, text) TO flower_app;

-- Фиксируем существующие привязки ролей при обновлении от суперпользователя.
DO $$
DECLARE r record;
BEGIN
    FOR r IN SELECT u.employee_id, u.login FROM app_user u JOIN pg_roles p ON p.rolname = u.login
              WHERE NOT (p.rolsuper OR p.rolcreaterole OR p.rolcreatedb OR p.rolreplication OR p.rolbypassrls)
                AND u.login NOT IN ('postgres','flower_app') AND u.login !~ '^(pg_|grp_)'
    LOOP
        EXECUTE format('COMMENT ON ROLE %I IS %L', r.login, format('flower_shop employee_id=%s',r.employee_id));
    END LOOP;
END $$;
COMMIT;
