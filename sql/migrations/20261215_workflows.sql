-- Применяется после 20261215_safety.sql; существующие записи сохраняются.
\set ON_ERROR_STOP on
\connect flower_shop
BEGIN;
CREATE OR REPLACE PROCEDURE sp_sync_employee_role(p_employee int)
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

CREATE OR REPLACE FUNCTION trg_employee_role_sync() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
    CALL sp_sync_employee_role(NEW.employee_id);
    RETURN NEW;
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
        EXECUTE format('COMMENT ON ROLE %I IS %L', p_login, format('flower_shop employee_id=%s', p_employee_id));
        CALL sp_sync_employee_role(p_employee_id);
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
        CALL sp_sync_employee_role(v_employee);
        IF p_new_password IS NOT NULL THEN
            EXECUTE format('ALTER ROLE %I PASSWORD %L', v_login, p_new_password);
        END IF;
    END IF;
END $$;

CREATE OR REPLACE FUNCTION fn_authenticate(p_login text, p_password text)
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

CREATE OR REPLACE PROCEDURE sp_change_own_password(p_old text, p_new text)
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

CREATE OR REPLACE FUNCTION trg_order_item_before() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
    v_status order_status;
    v_shop   int;
    v_price  numeric;
    v_sale   boolean;
BEGIN
    IF TG_OP = 'DELETE' THEN
        SELECT status INTO v_status FROM orders WHERE order_id = OLD.order_id;
        IF v_status IS NOT NULL AND v_status NOT IN ('new', 'accepted') THEN
            RAISE EXCEPTION 'Состав заказа % нельзя менять в статусе %', OLD.order_id, v_status;
        END IF;
        RETURN OLD;
    END IF;

    SELECT status, shop_id INTO v_status, v_shop FROM orders WHERE order_id = NEW.order_id;
    IF v_status NOT IN ('new', 'accepted') THEN
        RAISE EXCEPTION 'Состав заказа % нельзя менять в статусе %', NEW.order_id, v_status;
    END IF;

    SELECT price, is_on_sale INTO v_price, v_sale
      FROM shop_product WHERE shop_id = v_shop AND product_id = NEW.product_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Позиция % отсутствует в ассортименте магазина %', NEW.product_id, v_shop;
    END IF;
    IF NOT v_sale AND v_status NOT IN ('completed', 'cancelled') THEN
        RAISE EXCEPTION 'Позиция % снята с продажи в магазине %', NEW.product_id, v_shop;
    END IF;
    NEW.unit_price := coalesce(NEW.unit_price, v_price);
    RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION fn_check_assigned_staff(p_order bigint, p_shop int, p_due timestamptz,
                                        p_kind order_kind, p_florist int, p_courier int) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
    v_minutes int;
    v_ready timestamptz;
BEGIN
    IF p_florist IS NULL AND p_courier IS NULL THEN
        RETURN;
    END IF;
    PERFORM pg_advisory_xact_lock(1718382450, city_id) FROM shop WHERE shop_id = p_shop;
    IF p_florist IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM employee e JOIN position p USING(position_id) JOIN employee_shop es USING(employee_id)
         WHERE e.employee_id = p_florist AND es.shop_id = p_shop AND e.is_active AND p.name = 'Флорист') THEN
        RAISE EXCEPTION 'Сотрудник % не является активным флористом магазина %', p_florist, p_shop;
    END IF;
    IF p_courier IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM employee e JOIN position p USING(position_id) JOIN employee_shop es USING(employee_id)
         WHERE e.employee_id = p_courier AND es.shop_id = p_shop AND e.is_active AND p.name = 'Курьер') THEN
        RAISE EXCEPTION 'Сотрудник % не является активным курьером магазина %', p_courier, p_shop;
    END IF;
    SELECT coalesce(sum(pr.assembly_minutes * oi.quantity),0)::int INTO v_minutes
      FROM order_item oi JOIN product pr USING(product_id) WHERE oi.order_id = p_order;
    v_ready := p_due - CASE WHEN p_kind = 'delivery' THEN make_interval(mins => fn_delivery_minutes())
                           ELSE interval '0' END;
    IF p_florist IS NOT NULL AND EXISTS (
        SELECT 1 FROM fn_active_windows(NULL,p_order) w JOIN orders o USING(order_id)
         WHERE o.florist_id = p_florist AND w.assembly && tstzrange(v_ready-make_interval(mins=>v_minutes),v_ready)) THEN
        RAISE EXCEPTION 'Флорист % уже занят в это время', p_florist USING ERRCODE = 'FLW01';
    END IF;
    IF p_courier IS NOT NULL AND p_kind = 'delivery' AND EXISTS (
        SELECT 1 FROM fn_active_windows(NULL,p_order) w JOIN orders o USING(order_id)
         WHERE o.courier_id = p_courier AND w.delivery && tstzrange(v_ready,p_due)) THEN
        RAISE EXCEPTION 'Курьер % уже занят в это время', p_courier USING ERRCODE = 'FLW01';
    END IF;
END $$;

CREATE OR REPLACE FUNCTION trg_orders_staff_check() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
    IF NEW.created_by IS NULL AND TG_OP = 'INSERT' THEN
        NEW.created_by := current_employee_id();
    END IF;
    IF NEW.status NOT IN ('completed','cancelled') THEN
        PERFORM fn_check_assigned_staff(NEW.order_id,NEW.shop_id,NEW.due_at,NEW.kind,NEW.florist_id,NEW.courier_id);
    END IF;
    RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION trg_order_item_staff_check() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE o orders%ROWTYPE;
BEGIN
    SELECT * INTO o FROM orders WHERE order_id = NEW.order_id;
    IF o.status NOT IN ('completed','cancelled') THEN
        PERFORM fn_check_assigned_staff(o.order_id,o.shop_id,o.due_at,o.kind,o.florist_id,o.courier_id);
    END IF;
    RETURN NULL;
END $$;

CREATE OR REPLACE FUNCTION trg_orders_status() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_full boolean := fn_has_group('grp_admin') OR fn_has_group('grp_manager');
    v_me   int     := current_employee_id();
BEGIN
    IF NEW.shop_id <> OLD.shop_id THEN
        RAISE EXCEPTION 'Перенос заказа в другой магазин запрещён — оформите новый заказ';
    END IF;
    IF NEW.status = OLD.status THEN
        RETURN NEW;
    END IF;

    IF NOT (
        (OLD.status = 'new'        AND NEW.status IN ('accepted', 'cancelled')) OR
        (OLD.status = 'accepted'   AND NEW.status IN ('assembling', 'cancelled')) OR
        (OLD.status = 'assembling' AND NEW.status IN ('ready', 'cancelled')) OR
        (OLD.status = 'ready'      AND NEW.status = 'delivering' AND NEW.kind = 'delivery') OR
        (OLD.status = 'ready'      AND NEW.status = 'completed'  AND NEW.kind = 'pickup') OR
        (OLD.status = 'ready'      AND NEW.status = 'cancelled') OR
        (OLD.status = 'delivering' AND NEW.status IN ('completed', 'cancelled'))
    ) THEN
        RAISE EXCEPTION 'Недопустимый переход статуса заказа %: % → %',
              OLD.order_id, OLD.status, NEW.status;
    END IF;

    IF NOT v_full THEN
        IF fn_has_group('grp_florist') AND NEW.status NOT IN ('assembling', 'ready') THEN
            RAISE EXCEPTION 'Флорист может только начинать и завершать сборку';
        ELSIF fn_has_group('grp_seller') AND NEW.status NOT IN ('accepted', 'delivering', 'completed') THEN
            RAISE EXCEPTION 'Продавец не может перевести заказ в статус %', NEW.status;
        END IF;
    END IF;

    CASE NEW.status
        WHEN 'assembling' THEN
            IF NEW.florist_id IS NULL AND fn_has_group('grp_florist') THEN
                NEW.florist_id := v_me;
            END IF;
            IF NEW.florist_id IS NULL THEN
                RAISE EXCEPTION 'Перед началом сборки назначьте флориста';
            END IF;
            NEW.assembly_started_at := now();
        WHEN 'ready' THEN
            NEW.assembly_finished_at := now();
        WHEN 'delivering' THEN
            IF NEW.courier_id IS NULL THEN
                RAISE EXCEPTION 'Перед доставкой назначьте курьера';
            END IF;
        WHEN 'completed' THEN
            NEW.completed_at := now();
        ELSE
            NULL;
    END CASE;
    IF NEW.status = 'assembling' THEN
        PERFORM fn_check_assigned_staff(NEW.order_id,NEW.shop_id,NEW.due_at,NEW.kind,NEW.florist_id,NEW.courier_id);
    END IF;
    RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS employee_role_sync ON employee;
CREATE TRIGGER employee_role_sync AFTER UPDATE OF position_id,is_active ON employee
    FOR EACH ROW WHEN (OLD.position_id IS DISTINCT FROM NEW.position_id OR OLD.is_active IS DISTINCT FROM NEW.is_active)
    EXECUTE FUNCTION trg_employee_role_sync();
DROP TRIGGER IF EXISTS orders_staff_check ON orders;
CREATE TRIGGER orders_staff_check BEFORE INSERT OR UPDATE OF florist_id,courier_id,shop_id,due_at,kind ON orders
    FOR EACH ROW EXECUTE FUNCTION trg_orders_staff_check();
DROP TRIGGER IF EXISTS order_item_staff_check ON order_item;
CREATE TRIGGER order_item_staff_check AFTER INSERT OR UPDATE OF quantity,product_id ON order_item
    FOR EACH ROW EXECUTE FUNCTION trg_order_item_staff_check();
GRANT EXECUTE ON FUNCTION fn_check_assigned_staff(bigint,int,timestamptz,order_kind,int,int)
    TO grp_manager,grp_florist,grp_seller;
DO $$
DECLARE r record;
BEGIN
    FOR r IN SELECT employee_id FROM app_user LOOP
        CALL sp_sync_employee_role(r.employee_id);
    END LOOP;
END $$;
COMMIT;
