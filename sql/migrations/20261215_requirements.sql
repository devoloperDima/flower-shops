-- Применяется после 20261215_workflows.sql. Данные не пересоздаются.
\set ON_ERROR_STOP on
\connect flower_shop
BEGIN;
DROP TRIGGER IF EXISTS employee_shop_city ON employee_shop;
DROP FUNCTION IF EXISTS trg_employee_shop_city();
DO $$
DECLARE r record;
BEGIN
    FOR r IN SELECT conname FROM pg_constraint WHERE conrelid='employee_shop'::regclass
              AND contype='f' AND array_length(conkey,1)>1
    LOOP EXECUTE format('ALTER TABLE employee_shop DROP CONSTRAINT %I',r.conname); END LOOP;
END $$;
ALTER TABLE employee_shop DROP COLUMN IF EXISTS city_id;
ALTER TABLE employee DROP CONSTRAINT IF EXISTS employee_employee_id_city_id_key;
ALTER TABLE shop DROP CONSTRAINT IF EXISTS shop_shop_id_city_id_key;
ALTER TABLE employee_shop ADD CONSTRAINT employee_shop_employee_id_fkey
    FOREIGN KEY(employee_id) REFERENCES employee ON DELETE CASCADE;
ALTER TABLE employee_shop ADD CONSTRAINT employee_shop_shop_id_fkey
    FOREIGN KEY(shop_id) REFERENCES shop ON DELETE CASCADE;
DROP TRIGGER IF EXISTS shop_product_availability ON shop_product;
DROP TRIGGER IF EXISTS product_material_changed ON product_material;
DROP FUNCTION IF EXISTS trg_shop_product_availability();
DROP FUNCTION IF EXISTS trg_product_material_changed();


CREATE OR REPLACE FUNCTION trg_workplace_lock() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
    PERFORM pg_advisory_xact_lock(1718382451, 0);
    RETURN NULL;
END $$;

CREATE OR REPLACE FUNCTION trg_workplace_city() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
    IF TG_TABLE_NAME = 'employee_shop' THEN
        IF EXISTS (SELECT 1 FROM employee e CROSS JOIN shop s
                    WHERE e.employee_id = NEW.employee_id AND s.shop_id = NEW.shop_id
                      AND e.city_id <> s.city_id) THEN
            RAISE EXCEPTION 'Сотрудник может работать только в магазинах своего города' USING ERRCODE = '23514';
        END IF;
    ELSIF TG_TABLE_NAME = 'employee' THEN
        IF EXISTS (SELECT 1 FROM employee_shop es JOIN shop s USING (shop_id)
                    WHERE es.employee_id = NEW.employee_id AND s.city_id <> NEW.city_id) THEN
            RAISE EXCEPTION 'Сначала измените места работы сотрудника' USING ERRCODE = '23514';
        END IF;
    ELSE
        IF EXISTS (SELECT 1 FROM employee_shop es JOIN employee e USING (employee_id)
                    WHERE es.shop_id = NEW.shop_id AND e.city_id <> NEW.city_id) THEN
            RAISE EXCEPTION 'Город магазина не совпадает с городом его сотрудников' USING ERRCODE = '23514';
        END IF;
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER workplace_lock BEFORE INSERT OR UPDATE OR DELETE ON employee_shop
    FOR EACH STATEMENT EXECUTE FUNCTION trg_workplace_lock();
CREATE TRIGGER workplace_lock BEFORE UPDATE OR DELETE ON employee
    FOR EACH STATEMENT EXECUTE FUNCTION trg_workplace_lock();
CREATE TRIGGER workplace_lock BEFORE UPDATE OR DELETE ON shop
    FOR EACH STATEMENT EXECUTE FUNCTION trg_workplace_lock();
CREATE TRIGGER workplace_city BEFORE INSERT OR UPDATE ON employee_shop
    FOR EACH ROW EXECUTE FUNCTION trg_workplace_city();
CREATE TRIGGER workplace_city BEFORE UPDATE OF city_id ON employee
    FOR EACH ROW EXECUTE FUNCTION trg_workplace_city();
CREATE TRIGGER workplace_city BEFORE UPDATE OF city_id ON shop
    FOR EACH ROW EXECUTE FUNCTION trg_workplace_city();
REVOKE ALL ON FUNCTION trg_workplace_lock(), trg_workplace_city() FROM PUBLIC;



CREATE OR REPLACE FUNCTION current_employee_id() RETURNS int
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

CREATE OR REPLACE FUNCTION fn_actor_group() RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
    SELECT CASE WHEN (SELECT rolsuper FROM pg_roles WHERE rolname = session_user) THEN 'grp_admin'
    ELSE (SELECT p.db_group FROM app_user u JOIN employee e USING (employee_id)
            JOIN position p USING (position_id)
           WHERE e.employee_id = current_employee_id() AND u.is_active AND e.is_active
             AND u.failed_attempts < 5) END;
$$;

CREATE OR REPLACE FUNCTION fn_can_access_shop(p_shop int) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
    SELECT coalesce(fn_actor_group() IN ('grp_admin', 'grp_analyst')
        OR (fn_actor_group() IS NOT NULL AND EXISTS (SELECT 1 FROM employee_shop
             WHERE employee_id = current_employee_id() AND shop_id = p_shop)), false);
$$;

CREATE OR REPLACE FUNCTION fn_has_group(p_group text) RETURNS boolean
LANGUAGE sql STABLE AS $$
    SELECT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = p_group)
           AND pg_has_role(current_user, p_group, 'USAGE');
$$;

CREATE OR REPLACE FUNCTION fn_my_shops() RETURNS int[]
LANGUAGE sql STABLE AS $$
    SELECT CASE
        WHEN fn_has_group('grp_admin') OR fn_has_group('grp_analyst')
            THEN (SELECT array_agg(shop_id) FROM shop)
        ELSE coalesce((SELECT array_agg(shop_id) FROM employee_shop
                        WHERE employee_id = current_employee_id()), '{}')
    END;
$$;

CREATE OR REPLACE FUNCTION fn_register(p_login text, p_password text, p_employee_id int, p_phone text)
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

CREATE OR REPLACE FUNCTION fn_session_valid(p_user int, p_employee int, p_group text) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
    SELECT EXISTS (
        SELECT 1 FROM app_user u JOIN employee e USING (employee_id) JOIN position p USING (position_id)
         WHERE u.user_id = p_user AND u.employee_id = p_employee AND p.db_group = p_group
           AND u.is_active AND u.failed_attempts < 5 AND e.is_active);
$$;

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

CREATE OR REPLACE FUNCTION fn_material_stock_internal(p_shop int, p_material int) RETURNS numeric
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
    SELECT coalesce(sum(qty_left), 0)
      FROM stock_batch
     WHERE shop_id = p_shop AND material_id = p_material AND qty_left > 0
       AND (expires_on IS NULL OR expires_on >= current_date);
$$;

CREATE OR REPLACE FUNCTION fn_max_producible_internal(p_shop int, p_product int) RETURNS int
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
    SELECT coalesce(min(floor(fn_material_stock_internal(p_shop, pm.material_id) / pm.quantity))::int, 999)
      FROM product_material pm
     WHERE pm.product_id = p_product;
$$;

CREATE OR REPLACE FUNCTION fn_material_stock(p_shop int, p_material int) RETURNS numeric
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
    IF NOT fn_can_access_shop(p_shop) THEN
        RAISE EXCEPTION 'Нет доступа к магазину %', p_shop USING ERRCODE = '42501';
    END IF;
    RETURN fn_material_stock_internal(p_shop, p_material);
END $$;

CREATE OR REPLACE FUNCTION fn_max_producible(p_shop int, p_product int) RETURNS int
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
    IF NOT fn_can_access_shop(p_shop) THEN
        RAISE EXCEPTION 'Нет доступа к магазину %', p_shop USING ERRCODE = '42501';
    END IF;
    RETURN fn_max_producible_internal(p_shop, p_product);
END $$;

CREATE OR REPLACE FUNCTION trg_stock_batch_defaults() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_days smallint;
BEGIN
    IF NEW.expires_on IS NULL THEN
        SELECT shelf_life_days INTO v_days FROM material WHERE material_id = NEW.material_id;
        IF v_days IS NOT NULL THEN
            NEW.expires_on := NEW.received_at::date + v_days;
        END IF;
    END IF;
    NEW.qty_left := coalesce(NEW.qty_left, NEW.qty_received);
    RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION trg_stock_batch_changed() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
    r        record;
    v_stock  numeric;
    v_min    numeric;
    v_supp   int;
BEGIN
    IF TG_OP = 'DELETE' THEN
        r := OLD;
    ELSE
        r := NEW;
    END IF;

    IF TG_OP = 'INSERT' THEN
        INSERT INTO stock_movement (batch_id, kind, quantity, moved_at, employee_id)
        VALUES (NEW.batch_id, 'receipt', NEW.qty_received, NEW.received_at, current_employee_id());
    END IF;

    v_stock := fn_material_stock_internal(r.shop_id, r.material_id);
    SELECT min_stock INTO v_min FROM material WHERE material_id = r.material_id;

    IF v_stock < v_min AND NOT EXISTS (
            SELECT 1 FROM purchase_request
             WHERE shop_id = r.shop_id AND material_id = r.material_id
               AND status IN ('new', 'approved', 'ordered')) THEN
        SELECT supplier_id INTO v_supp FROM supplier_material
         WHERE material_id = r.material_id ORDER BY price LIMIT 1;
        INSERT INTO purchase_request (shop_id, material_id, quantity, supplier_id, is_auto, comment)
        VALUES (r.shop_id, r.material_id, greatest(v_min * 2 - v_stock, 1), v_supp, true,
                format('Создана автоматически: остаток %s ниже минимального %s', v_stock, v_min));
    END IF;
    RETURN NULL;
END $$;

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
        IF fn_material_stock_internal(v_shop, r.material_id) < r.need THEN
            RAISE EXCEPTION 'Недостаточно материала «%»: требуется %, в наличии %',
                  r.name, r.need, fn_material_stock_internal(v_shop, r.material_id)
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

CREATE OR REPLACE FUNCTION fn_return_materials(p_order bigint, p_product int DEFAULT NULL) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
    r record;
BEGIN
    FOR r IN SELECT batch_id, product_id,
                    sum(CASE kind WHEN 'consume' THEN quantity ELSE -quantity END) AS net
               FROM stock_movement
              WHERE order_id = p_order AND kind IN ('consume', 'return')
                AND (p_product IS NULL OR product_id = p_product)
              GROUP BY batch_id, product_id
             HAVING sum(CASE kind WHEN 'consume' THEN quantity ELSE -quantity END) > 0
    LOOP
        UPDATE stock_batch SET qty_left = qty_left + r.net WHERE batch_id = r.batch_id;
        INSERT INTO stock_movement (batch_id, kind, quantity, order_id, product_id, employee_id)
        VALUES (r.batch_id, 'return', r.net, p_order, r.product_id, current_employee_id());
    END LOOP;
END $$;

CREATE OR REPLACE PROCEDURE sp_daily_maintenance()
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
    b record;
BEGIN
    FOR b IN SELECT batch_id, qty_left FROM stock_batch
              WHERE qty_left > 0 AND expires_on < current_date
                AND fn_can_access_shop(shop_id) FOR UPDATE
    LOOP
        INSERT INTO stock_movement (batch_id, kind, quantity, employee_id)
        VALUES (b.batch_id, 'writeoff', b.qty_left, current_employee_id());
        UPDATE stock_batch SET qty_left = 0 WHERE batch_id = b.batch_id;
    END LOOP;
END $$;

CREATE OR REPLACE PROCEDURE sp_adjust_stock(p_batch int, p_new_qty numeric)
LANGUAGE plpgsql AS $$
DECLARE
    v_old numeric;
BEGIN
    SELECT qty_left INTO v_old FROM stock_batch WHERE batch_id = p_batch FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Партия % не найдена или недоступна', p_batch;
    END IF;
    IF p_new_qty = v_old THEN
        RETURN;
    END IF;
    UPDATE stock_batch SET qty_left = p_new_qty WHERE batch_id = p_batch;
    INSERT INTO stock_movement (batch_id, kind, quantity, employee_id)
    VALUES (p_batch, 'correction', abs(p_new_qty - v_old), current_employee_id());
END $$;

CREATE OR REPLACE PROCEDURE sp_receive_purchase(p_request int, p_qty numeric, p_unit_cost numeric,
                                     p_expires date DEFAULT NULL)
LANGUAGE plpgsql AS $$
DECLARE
    r purchase_request%ROWTYPE;
BEGIN
    SELECT * INTO r FROM purchase_request WHERE request_id = p_request FOR UPDATE;
    IF NOT FOUND OR r.status IN ('received', 'rejected') THEN
        RAISE EXCEPTION 'Заявка % не найдена или уже закрыта', p_request;
    END IF;
    INSERT INTO stock_batch (shop_id, material_id, supplier_id, qty_received, unit_cost, expires_on)
    VALUES (r.shop_id, r.material_id, r.supplier_id, p_qty, p_unit_cost, p_expires);
    UPDATE purchase_request
       SET status = 'received', processed_by = current_employee_id(), processed_at = now()
     WHERE request_id = p_request;
END $$;

CREATE OR REPLACE FUNCTION trg_purchase_request_defaults() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.requested_by IS NULL AND NOT NEW.is_auto THEN
        NEW.requested_by := current_employee_id();
    END IF;
    IF TG_OP = 'UPDATE' AND NEW.status IS DISTINCT FROM OLD.status THEN
        NEW.processed_by := coalesce(NEW.processed_by, current_employee_id());
        NEW.processed_at := now();
    END IF;
    RETURN NEW;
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
    IF NOT v_sale THEN
        IF TG_OP <> 'UPDATE' THEN
            RAISE EXCEPTION 'Позиция % снята с продажи в магазине %', NEW.product_id, v_shop;
        ELSIF NEW.product_id <> OLD.product_id THEN
            RAISE EXCEPTION 'Позиция % снята с продажи в магазине %', NEW.product_id, v_shop;
        END IF;
    END IF;
    NEW.unit_price := coalesce(NEW.unit_price, v_price);
    RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION trg_order_item_after() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
    v_status order_status;
BEGIN
    IF TG_OP IN ('UPDATE', 'DELETE') THEN
        PERFORM fn_return_materials(OLD.order_id, OLD.product_id);
    END IF;
    IF TG_OP IN ('INSERT', 'UPDATE') THEN
        SELECT status INTO v_status FROM orders WHERE order_id = NEW.order_id;
        -- исторические (завершённые/отменённые) заказы при импорте склад не трогают
        IF v_status NOT IN ('completed', 'cancelled') THEN
            PERFORM fn_consume_materials(NEW.order_id, NEW.product_id, NEW.quantity);
        END IF;
    END IF;
    RETURN NULL;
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

CREATE OR REPLACE FUNCTION trg_orders_status_log() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
    IF TG_OP = 'INSERT' OR NEW.status IS DISTINCT FROM OLD.status THEN
        INSERT INTO order_status_log (order_id, old_status, new_status, changed_by)
        VALUES (NEW.order_id, CASE WHEN TG_OP = 'UPDATE' THEN OLD.status END,
                NEW.status, current_employee_id());
    END IF;
    IF TG_OP = 'UPDATE' AND NEW.status = 'cancelled' AND OLD.status <> 'cancelled' THEN
        PERFORM fn_return_materials(NEW.order_id);
    END IF;
    RETURN NULL;
END $$;

CREATE OR REPLACE FUNCTION trg_orders_before_delete() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
    IF OLD.status NOT IN ('completed', 'cancelled') THEN
        PERFORM fn_return_materials(OLD.order_id);
    END IF;
    RETURN OLD;
END $$;

CREATE OR REPLACE FUNCTION trg_feedback_check() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
    IF (SELECT status FROM orders WHERE order_id = NEW.order_id) <> 'completed' THEN
        RAISE EXCEPTION 'Оценку можно поставить только выполненному заказу';
    END IF;
    RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION fn_delivery_minutes() RETURNS int
LANGUAGE sql IMMUTABLE AS $$ SELECT 60 $$;

CREATE OR REPLACE FUNCTION fn_items_minutes(p_items jsonb) RETURNS int
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
    SELECT coalesce(sum(p.assembly_minutes * (i->>'qty')::int), 0)::int
      FROM jsonb_array_elements(p_items) i
      JOIN product p ON p.product_id = (i->>'product_id')::int;
$$;

CREATE OR REPLACE FUNCTION fn_active_windows(p_shop int, p_exclude bigint DEFAULT NULL)
RETURNS TABLE (order_id bigint, kind order_kind, assembly tstzrange, delivery tstzrange)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
    SELECT o.order_id, o.kind,
           tstzrange(r.ready_at - make_interval(mins => m.minutes), r.ready_at),
           CASE WHEN o.kind = 'delivery' THEN tstzrange(r.ready_at, o.due_at) END
      FROM orders o
      CROSS JOIN LATERAL (SELECT coalesce(sum(p.assembly_minutes * oi.quantity), 0)::int AS minutes
                            FROM order_item oi JOIN product p USING (product_id)
                           WHERE oi.order_id = o.order_id) m
      CROSS JOIN LATERAL (SELECT o.due_at - CASE WHEN o.kind = 'delivery'
                                               THEN make_interval(mins => fn_delivery_minutes())
                                               ELSE interval '0' END AS ready_at) r
     WHERE (p_shop IS NULL OR o.shop_id = p_shop)
       AND o.status NOT IN ('completed', 'cancelled')
       AND (p_exclude IS NULL OR o.order_id <> p_exclude);
$$;

CREATE OR REPLACE FUNCTION fn_check_capacity(p_shop int, p_due timestamptz, p_minutes int,
                                  p_kind order_kind, p_exclude bigint DEFAULT NULL) RETURNS text
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
    s          shop%ROWTYPE;
    v_ready    timestamptz;
    v_start    timestamptz;
    v_florists int;
    v_couriers int;
    v_busy     int;
BEGIN
    SELECT * INTO s FROM shop WHERE shop_id = p_shop AND is_active;
    IF NOT FOUND THEN
        RETURN 'магазин не работает';
    END IF;

    v_ready := p_due - CASE WHEN p_kind = 'delivery'
                            THEN make_interval(mins => fn_delivery_minutes()) ELSE interval '0' END;
    v_start := v_ready - make_interval(mins => p_minutes);

    IF v_start < now() THEN
        RETURN 'не хватает времени на сборку';
    END IF;
    IF v_start::date <> v_ready::date OR v_start::time < s.open_time OR v_ready::time > s.close_time THEN
        RETURN format('сборка должна проходить в часы работы магазина (%s–%s)',
                      to_char(s.open_time, 'HH24:MI'), to_char(s.close_time, 'HH24:MI'));
    END IF;

    SELECT count(*) INTO v_florists
      FROM employee_shop es JOIN employee e USING (employee_id) JOIN position p USING (position_id)
     WHERE es.shop_id = p_shop AND e.is_active AND p.name = 'Флорист'
       AND NOT EXISTS (
           SELECT 1 FROM fn_active_windows(NULL, p_exclude) w JOIN orders o USING (order_id)
            WHERE o.shop_id <> p_shop AND w.assembly && tstzrange(v_start, v_ready)
              AND (o.florist_id = e.employee_id OR
                   (o.florist_id IS NULL AND EXISTS (
                       SELECT 1 FROM employee_shop other
                        WHERE other.employee_id = e.employee_id AND other.shop_id = o.shop_id))));
    v_florists := least(v_florists, s.assembly_slots);
    IF v_florists = 0 THEN
        RETURN 'в магазине нет флористов';
    END IF;

    -- Если в другом филиале исполнитель ещё не назначен, общий сотрудник
    -- резервируется консервативно: до назначения нельзя обещать его обоим магазинам.
    -- Максимальное число одновременных сборок внутри нового интервала
    WITH w AS (SELECT assembly FROM fn_active_windows(p_shop, p_exclude)
                WHERE assembly && tstzrange(v_start, v_ready)),
         pts AS (SELECT v_start AS t
                 UNION SELECT lower(assembly) FROM w WHERE lower(assembly) > v_start)
    SELECT coalesce(max((SELECT count(*) FROM w WHERE w.assembly @> pts.t)), 0)
      INTO v_busy FROM pts;
    IF v_busy >= v_florists THEN
        RETURN format('все %s слот(а) сборки заняты', v_florists);
    END IF;

    IF p_kind = 'delivery' THEN
        SELECT count(*) INTO v_couriers
          FROM employee_shop es JOIN employee e USING (employee_id) JOIN position p USING (position_id)
         WHERE es.shop_id = p_shop AND e.is_active AND p.name = 'Курьер'
           AND NOT EXISTS (
               SELECT 1 FROM fn_active_windows(NULL, p_exclude) w JOIN orders o USING (order_id)
                WHERE o.shop_id <> p_shop AND w.delivery && tstzrange(v_ready, p_due)
                  AND (o.courier_id = e.employee_id OR
                       (o.courier_id IS NULL AND EXISTS (
                           SELECT 1 FROM employee_shop other
                            WHERE other.employee_id = e.employee_id AND other.shop_id = o.shop_id))));
        IF v_couriers = 0 THEN
            RETURN 'в магазине нет курьеров';
        END IF;
        WITH w AS (SELECT delivery FROM fn_active_windows(p_shop, p_exclude)
                    WHERE delivery && tstzrange(v_ready, p_due)),
             pts AS (SELECT v_ready AS t
                     UNION SELECT lower(delivery) FROM w WHERE lower(delivery) > v_ready)
        SELECT coalesce(max((SELECT count(*) FROM w WHERE w.delivery @> pts.t)), 0)
          INTO v_busy FROM pts;
        IF v_busy >= v_couriers THEN
            RETURN 'все курьеры заняты';
        END IF;
    END IF;
    RETURN NULL;
END $$;

CREATE OR REPLACE FUNCTION fn_distance_km(lat1 numeric, lon1 numeric, lat2 numeric, lon2 numeric) RETURNS numeric
LANGUAGE sql IMMUTABLE AS $$
    SELECT round((2 * 6371 * asin(sqrt(
              power(sin(radians(lat2 - lat1) / 2), 2) +
              cos(radians(lat1)) * cos(radians(lat2)) * power(sin(radians(lon2 - lon1) / 2), 2)
           )))::numeric, 1);
$$;

CREATE OR REPLACE FUNCTION fn_items_available(p_shop int, p_items jsonb,
                                    p_exclude_materials int[] DEFAULT NULL) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
    WITH items AS (
        SELECT (i->>'product_id')::int AS product_id, (i->>'qty')::int AS qty
          FROM jsonb_array_elements(p_items) i
    )
    SELECT NOT EXISTS (
        SELECT 1 FROM items i
         WHERE i.product_id IS NULL OR i.qty IS NULL OR i.qty <= 0
            OR NOT EXISTS (SELECT 1 FROM shop_product sp JOIN product pr USING (product_id)
                            WHERE sp.shop_id = p_shop AND sp.product_id = i.product_id
                              AND sp.is_on_sale AND NOT pr.is_archived))
       AND NOT EXISTS (
        SELECT pm.material_id
          FROM items i JOIN product_material pm USING (product_id)
         WHERE NOT (pm.material_id = ANY (coalesce(p_exclude_materials, '{}'::int[])))
         GROUP BY pm.material_id
        HAVING sum(pm.quantity * i.qty) > fn_material_stock_internal(p_shop, pm.material_id));
$$;

CREATE OR REPLACE FUNCTION fn_suggest_alternatives(p_shop int, p_due timestamptz, p_items jsonb,
                                        p_kind order_kind, p_limit int DEFAULT 3,
                                        p_exclude_materials int[] DEFAULT NULL)
RETURNS TABLE (option_no int, alt_type text, shop_id int, shop_name text, address text,
               suggested_due timestamptz, distance_km numeric, note text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
    v_min  int := fn_items_minutes(p_items);
    s      shop%ROWTYPE;
    v_t    timestamptz;
    v_next timestamptz := '-infinity';
    v_n    int := 0;
    v_k    int := 0;
    r      record;
BEGIN
    SELECT * INTO s FROM shop WHERE shop.shop_id = p_shop;

    -- 1. Другое время в этом же магазине (шаг 15 минут, горизонт 3 дня)
    IF fn_items_available(p_shop, p_items, p_exclude_materials) THEN
        FOR v_t IN SELECT g FROM generate_series(
                       date_trunc('hour', greatest(p_due, now())) + interval '15 min',
                       p_due + interval '3 days', interval '15 min') g
        LOOP
            IF v_t >= v_next AND fn_check_capacity(p_shop, v_t, v_min, p_kind) IS NULL THEN
                v_n := v_n + 1;
                v_k := v_k + 1;
                option_no := v_n; alt_type := 'other_time';
                shop_id := s.shop_id; shop_name := s.name; address := s.address;
                suggested_due := v_t; distance_km := 0;
                note := format('Флористы%s освободятся — заказ будет готов к %s',
                               CASE WHEN p_kind = 'delivery' THEN ' и курьеры' ELSE '' END,
                               to_char(v_t, 'DD.MM HH24:MI'));
                RETURN NEXT;
                EXIT WHEN v_k >= p_limit;
                -- следующий вариант — не раньше чем через час после найденного
                v_next := v_t + interval '1 hour';
            END IF;
        END LOOP;
    END IF;

    -- 2. Другие магазины поблизости к исходному времени
    v_k := 0;
    FOR r IN SELECT sh.*, fn_distance_km(s.latitude, s.longitude, sh.latitude, sh.longitude) AS dist
               FROM shop sh
              WHERE sh.city_id = s.city_id AND sh.shop_id <> p_shop AND sh.is_active
              ORDER BY dist NULLS LAST
    LOOP
        IF fn_items_available(r.shop_id, p_items, p_exclude_materials)
           AND fn_check_capacity(r.shop_id, p_due, v_min, p_kind) IS NULL THEN
            v_n := v_n + 1;
            v_k := v_k + 1;
            option_no := v_n; alt_type := 'other_shop';
            shop_id := r.shop_id; shop_name := r.name; address := r.address;
            suggested_due := p_due; distance_km := r.dist;
            note := format('Магазин в %s км успевает к %s', r.dist, to_char(p_due, 'DD.MM HH24:MI'));
            RETURN NEXT;
            EXIT WHEN v_k >= p_limit;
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
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
    v_reason   text;
    v_alts     jsonb;
    v_customer int;
    v_order    bigint;
BEGIN
    IF p_items IS NULL OR jsonb_array_length(p_items) = 0 THEN
        RAISE EXCEPTION 'Заказ должен содержать хотя бы одну позицию';
    END IF;
    IF NOT fn_can_access_shop(p_shop) OR fn_actor_group() NOT IN ('grp_admin', 'grp_manager', 'grp_seller') THEN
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
    ON CONFLICT (phone) DO UPDATE SET full_name = customer.full_name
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

CREATE OR REPLACE PROCEDURE sp_update_order(p_order bigint, p_due timestamptz, p_kind order_kind,
                                 p_items jsonb, p_delivery_address text DEFAULT NULL,
                                 p_color_palette text DEFAULT NULL, p_card_text text DEFAULT NULL,
                                 p_wishes text DEFAULT NULL, p_exclude_materials int[] DEFAULT NULL)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
    o orders%ROWTYPE;
    v_reason text;
    v_prices jsonb;
BEGIN
    SELECT * INTO o FROM orders WHERE order_id = p_order;
    IF NOT FOUND OR NOT fn_can_access_shop(o.shop_id)
       OR coalesce(fn_actor_group(), '') NOT IN ('grp_admin', 'grp_manager') THEN
        RAISE EXCEPTION 'Заказ не найден или недоступен' USING ERRCODE = '42501';
    END IF;
    PERFORM pg_advisory_xact_lock(1718382450, city_id) FROM shop WHERE shop_id = o.shop_id;
    SELECT * INTO o FROM orders WHERE order_id = p_order FOR UPDATE;
    IF o.status NOT IN ('new', 'accepted') THEN
        RAISE EXCEPTION 'Редактировать можно только новый или принятый заказ';
    END IF;
    IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) = 0 THEN
        RAISE EXCEPTION 'Заказ должен содержать хотя бы одну позицию';
    END IF;
    SELECT jsonb_object_agg(product_id::text, unit_price) INTO v_prices FROM order_item WHERE order_id = p_order;
    IF (SELECT count(DISTINCT i->>'product_id') FROM jsonb_array_elements(p_items) i) <> jsonb_array_length(p_items) THEN
        RAISE EXCEPTION 'Позиции заказа не должны повторяться';
    END IF;
    PERFORM fn_return_materials(p_order);
    DELETE FROM order_item WHERE order_id = p_order
        AND product_id NOT IN (SELECT (i->>'product_id')::int FROM jsonb_array_elements(p_items) i);
    DELETE FROM order_exclusion WHERE order_id = p_order;
    INSERT INTO order_exclusion (order_id, material_id)
    SELECT p_order, unnest(p_exclude_materials) ON CONFLICT DO NOTHING;
    UPDATE orders SET due_at = p_due, kind = p_kind,
           delivery_address = CASE WHEN p_kind = 'delivery' THEN nullif(trim(p_delivery_address), '') END,
           florist_id = NULL, courier_id = NULL,
           color_palette = p_color_palette, card_text = p_card_text, wishes = p_wishes
     WHERE order_id = p_order;
    IF EXISTS (SELECT 1 FROM jsonb_array_elements(p_items) i
                WHERE coalesce((i->>'qty')::int,0) <= 0
                   OR NOT EXISTS (SELECT 1 FROM shop_product sp JOIN product pr USING(product_id)
                                   WHERE sp.shop_id=o.shop_id AND sp.product_id=(i->>'product_id')::int
                                     AND ((sp.is_on_sale AND NOT pr.is_archived) OR v_prices ? (i->>'product_id'))))
       OR EXISTS (SELECT pm.material_id FROM jsonb_array_elements(p_items) i
                   JOIN product_material pm ON pm.product_id=(i->>'product_id')::int
                  WHERE NOT (pm.material_id=ANY(coalesce(p_exclude_materials,'{}'::int[])))
                  GROUP BY pm.material_id
                 HAVING sum(pm.quantity*(i->>'qty')::int)>fn_material_stock_internal(o.shop_id,pm.material_id)) THEN
        RAISE EXCEPTION 'Не хватает материалов для нового состава заказа' USING ERRCODE = 'FLW02';
    END IF;
    v_reason := fn_check_capacity(o.shop_id, p_due, fn_items_minutes(p_items), p_kind, p_order);
    IF v_reason IS NOT NULL THEN
        RAISE EXCEPTION 'Магазин не успевает: %', v_reason USING ERRCODE = 'FLW01';
    END IF;
    UPDATE order_item oi SET quantity=(i->>'qty')::smallint
      FROM jsonb_array_elements(p_items) i
     WHERE oi.order_id=p_order AND oi.product_id=(i->>'product_id')::int;
    INSERT INTO order_item (order_id, product_id, quantity)
    SELECT p_order, (i->>'product_id')::int, (i->>'qty')::int FROM jsonb_array_elements(p_items) i
     WHERE NOT (coalesce(v_prices,'{}'::jsonb) ? (i->>'product_id'));
    UPDATE orders SET florist_id=o.florist_id,
           courier_id=CASE WHEN p_kind='delivery' THEN o.courier_id END WHERE order_id=p_order;
END $$;

ALTER TABLE customer ENABLE ROW LEVEL SECURITY;
CREATE POLICY admin_all ON customer TO grp_admin USING(true) WITH CHECK(true);
CREATE POLICY analyst_read ON customer FOR SELECT TO grp_analyst USING(true);

CREATE POLICY staff_read ON customer FOR SELECT TO grp_manager, grp_seller
    USING (EXISTS (SELECT 1 FROM orders o WHERE o.customer_id = customer.customer_id));

CREATE POLICY staff_insert ON customer FOR INSERT TO grp_manager, grp_seller WITH CHECK (true);

CREATE POLICY staff_update ON customer FOR UPDATE TO grp_manager, grp_seller
    USING (EXISTS (SELECT 1 FROM orders o WHERE o.customer_id = customer.customer_id))
    WITH CHECK (EXISTS (SELECT 1 FROM orders o WHERE o.customer_id = customer.customer_id));

CREATE OR REPLACE VIEW v_shop_info AS
SELECT s.shop_id, s.name, f.name AS format, c.name AS city, s.address, s.postal_code,
       s.phone, s.email,
       to_char(s.open_time, 'HH24:MI') || '–' || to_char(s.close_time, 'HH24:MI') AS work_hours,
       s.assembly_slots,
       (SELECT count(*) FROM employee_shop es JOIN employee e USING (employee_id)
         WHERE es.shop_id = s.shop_id AND e.is_active) AS employees_count,
       s.opened_on, s.is_active
  FROM shop s
  JOIN shop_format f USING (format_id)
  JOIN city c USING (city_id);

CREATE OR REPLACE VIEW v_employee_info AS
SELECT e.employee_id,
       concat_ws(' ', e.last_name, e.first_name, e.middle_name) AS full_name,
       p.name AS position, e.phone, e.email,
       date_part('year', age(e.birth_date))::int AS age,
       round((current_date - e.hire_date) / 365.25, 1) AS experience_years,
       e.salary, c.name AS city,
       (SELECT string_agg(s.name, ', ' ORDER BY s.name) FROM employee_shop es
          JOIN shop s USING (shop_id) WHERE es.employee_id = e.employee_id) AS shops,
       e.about, e.is_active
  FROM employee e
  JOIN position p USING (position_id)
  JOIN city c USING (city_id);

CREATE OR REPLACE VIEW v_employee_public AS
SELECT e.employee_id,
       e.last_name || ' ' || left(e.first_name, 1) || '.' ||
       coalesce(left(e.middle_name, 1) || '.', '') AS short_name,
       p.name AS position,
       array_agg(es.shop_id ORDER BY es.shop_id) AS shop_ids
  FROM employee e
  JOIN position p USING (position_id)
  JOIN employee_shop es USING (employee_id)
 WHERE e.is_active
 GROUP BY e.employee_id, p.name
HAVING array_agg(es.shop_id) && fn_my_shops();

CREATE OR REPLACE VIEW v_assortment AS
SELECT sp.shop_id, s.name AS shop_name, pr.product_id, pr.name AS product,
       c.category_id, c.name AS category, sp.price, pr.assembly_minutes,
       sp.is_on_sale, fn_max_producible(sp.shop_id, sp.product_id) > 0 AS is_available,
       fn_max_producible(sp.shop_id, sp.product_id) AS can_make,
       pr.description
  FROM shop_product sp
  JOIN shop s USING (shop_id)
  JOIN product pr USING (product_id)
  JOIN category c USING (category_id)
 WHERE NOT pr.is_archived
   AND sp.shop_id = ANY (fn_my_shops());

CREATE OR REPLACE VIEW v_stock AS
SELECT s.shop_id, s.name AS shop_name, m.material_id, m.name AS material,
       mt.name AS material_type, m.unit, m.min_stock,
       coalesce(sum(b.qty_left) FILTER (WHERE b.expires_on IS NULL OR b.expires_on >= current_date), 0)
           AS in_stock,
       coalesce(sum(b.qty_left) FILTER (WHERE b.expires_on < current_date), 0) AS expired_qty,
       min(b.expires_on) FILTER (WHERE b.qty_left > 0 AND b.expires_on >= current_date) AS nearest_expiry
  FROM shop s
  CROSS JOIN material m
  JOIN material_type mt USING (type_id)
  LEFT JOIN stock_batch b ON b.shop_id = s.shop_id AND b.material_id = m.material_id
 WHERE s.shop_id = ANY (fn_my_shops())
   AND (b.batch_id IS NOT NULL             -- материал есть/был на складе магазина
        OR EXISTS (SELECT 1 FROM shop_product sp JOIN product_material pm USING (product_id)
                    WHERE sp.shop_id = s.shop_id AND pm.material_id = m.material_id))
 GROUP BY s.shop_id, s.name, m.material_id, m.name, mt.name, m.unit, m.min_stock;

CREATE OR REPLACE VIEW v_batches_expiring AS
SELECT b.batch_id, b.shop_id, s.name AS shop_name, m.name AS material, b.qty_left, m.unit,
       b.received_at::date AS received_on, b.expires_on,
       b.expires_on - current_date AS days_left,
       sp.name AS supplier
  FROM stock_batch b
  JOIN shop s USING (shop_id)
  JOIN material m USING (material_id)
  LEFT JOIN supplier sp USING (supplier_id)
 WHERE b.qty_left > 0 AND b.expires_on <= current_date + 3
   AND b.shop_id = ANY (fn_my_shops());

CREATE OR REPLACE VIEW v_order_total AS
SELECT oi.order_id, sum(oi.quantity * oi.unit_price) AS total,
       sum(oi.quantity) AS items_count
  FROM order_item oi JOIN orders o USING (order_id)
 WHERE o.shop_id = ANY (fn_my_shops())
 GROUP BY oi.order_id;

CREATE OR REPLACE VIEW v_order_summary AS
SELECT o.order_id, o.shop_id, s.name AS shop_name, o.kind, o.status,
       o.created_at, o.due_at,
       c.full_name AS customer, c.phone AS customer_phone,
       coalesce(t.total, 0) AS total, coalesce(t.items_count, 0) AS items_count,
       (SELECT string_agg(p.name || ' × ' || oi.quantity, '; ' ORDER BY p.name)
          FROM order_item oi JOIN product p USING (product_id)
         WHERE oi.order_id = o.order_id) AS items,
       fl.last_name || ' ' || left(fl.first_name, 1) || '.' AS florist,
       cr.last_name || ' ' || left(cr.first_name, 1) || '.' AS courier,
       o.delivery_address, o.color_palette, o.card_text, o.wishes,
       (SELECT string_agg(m.name, ', ') FROM order_exclusion x JOIN material m USING (material_id)
         WHERE x.order_id = o.order_id) AS excluded,
       o.assembly_started_at, o.assembly_finished_at, o.completed_at,
       f.rating
  FROM orders o
  JOIN shop s USING (shop_id)
  JOIN customer c USING (customer_id)
  LEFT JOIN v_order_total t USING (order_id)
  LEFT JOIN employee fl ON fl.employee_id = o.florist_id
  LEFT JOIN employee cr ON cr.employee_id = o.courier_id
  LEFT JOIN feedback f USING (order_id)
 WHERE o.shop_id = ANY (fn_my_shops());

CREATE OR REPLACE VIEW v_report_network_revenue AS
SELECT count(*)                         AS orders_completed,
       coalesce(sum(t.total), 0)        AS revenue,
       round(avg(t.total), 2)           AS avg_check,
       coalesce(sum(t.total) FILTER (WHERE o.completed_at >= date_trunc('month', now())), 0)
                                        AS revenue_this_month
  FROM orders o JOIN v_order_total t USING (order_id)
 WHERE o.status = 'completed';

CREATE OR REPLACE VIEW v_report_shop_revenue AS
SELECT s.shop_id, s.name AS shop_name, c.name AS city,
       count(o.order_id)                           AS orders_completed,
       coalesce(sum(t.total), 0)                   AS revenue,
       round(avg(t.total), 2)                      AS avg_check,
       round(100.0 * coalesce(sum(t.total), 0) / nullif(sum(sum(t.total)) OVER (), 0), 1)
                                                   AS share_pct
  FROM shop s
  JOIN city c USING (city_id)
  LEFT JOIN orders o ON o.shop_id = s.shop_id AND o.status = 'completed'
  LEFT JOIN v_order_total t USING (order_id)
 GROUP BY s.shop_id, s.name, c.name;

CREATE OR REPLACE VIEW v_report_monthly_revenue AS
SELECT date_trunc('month', o.completed_at)::date AS month, s.name AS shop_name,
       count(*) AS orders_completed, sum(t.total) AS revenue
  FROM orders o
  JOIN shop s USING (shop_id)
  JOIN v_order_total t USING (order_id)
 WHERE o.status = 'completed'
 GROUP BY 1, 2;

CREATE OR REPLACE VIEW v_report_product_popularity AS
SELECT p.product_id, p.name AS product, c.name AS category,
       count(DISTINCT oi.order_id)            AS orders_count,
       coalesce(sum(oi.quantity), 0)          AS units_sold,
       coalesce(sum(oi.quantity * oi.unit_price), 0) AS revenue,
       dense_rank() OVER (ORDER BY coalesce(sum(oi.quantity), 0) DESC) AS popularity_rank
  FROM product p
  JOIN category c USING (category_id)
  LEFT JOIN order_item oi ON oi.product_id = p.product_id
       AND EXISTS (SELECT 1 FROM orders o WHERE o.order_id = oi.order_id AND o.status = 'completed')
 GROUP BY p.product_id, p.name, c.name;

CREATE OR REPLACE FUNCTION fn_report_revenue(p_from date, p_to date)
RETURNS TABLE (shop_id int, shop_name text, orders_completed bigint, revenue numeric, avg_check numeric)
LANGUAGE sql STABLE AS $$
    SELECT s.shop_id, s.name::text, count(o.order_id), coalesce(sum(t.total), 0), round(avg(t.total), 2)
      FROM shop s
      LEFT JOIN orders o ON o.shop_id = s.shop_id AND o.status = 'completed'
                        AND o.completed_at >= p_from AND o.completed_at < p_to + 1
      LEFT JOIN v_order_total t ON t.order_id = o.order_id
     GROUP BY s.shop_id, s.name
     ORDER BY 4 DESC;
$$;

CREATE OR REPLACE FUNCTION fn_employee_performance(p_from date, p_to date)
RETURNS TABLE (employee_id int, full_name text, position_name text, orders_total bigint,
               orders_completed bigint, completion_rate numeric, avg_assembly_min numeric,
               avg_norm_min numeric, speed_index numeric, on_time_rate numeric,
               avg_rating numeric, ratings_count bigint, revenue numeric,
               score numeric, rank_in_position bigint, improve text)
LANGUAGE sql STABLE AS $$
WITH o AS (
    SELECT o.*, t.total,
           (SELECT sum(p.assembly_minutes * oi.quantity) FROM order_item oi
              JOIN product p USING (product_id) WHERE oi.order_id = o.order_id) AS norm_min,
           o.due_at - CASE WHEN o.kind = 'delivery'
                           THEN make_interval(mins => fn_delivery_minutes()) ELSE interval '0' END AS ready_at,
           f.rating
      FROM orders o
      LEFT JOIN v_order_total t USING (order_id)
      LEFT JOIN feedback f USING (order_id)
     WHERE o.due_at >= p_from AND o.due_at < p_to + 1
), roles AS (   -- связь «сотрудник — заказ» по его роли в заказе
    SELECT florist_id AS employee_id, o.*, 'florist' AS part FROM o WHERE florist_id IS NOT NULL
    UNION ALL
    SELECT courier_id, o.*, 'courier' FROM o WHERE courier_id IS NOT NULL
    UNION ALL
    SELECT created_by, o.*, 'seller' FROM o WHERE created_by IS NOT NULL
), m AS (
    SELECT r.employee_id,
           count(*) AS orders_total,
           count(*) FILTER (WHERE r.status = 'completed') AS orders_completed,
           round(avg(extract(epoch FROM r.assembly_finished_at - r.assembly_started_at) / 60)
                 FILTER (WHERE r.part = 'florist' AND r.assembly_finished_at IS NOT NULL), 1) AS avg_assembly_min,
           round(avg(r.norm_min) FILTER (WHERE r.part = 'florist' AND r.assembly_finished_at IS NOT NULL), 1)
               AS avg_norm_min,
           round(avg(CASE r.part
                     WHEN 'florist' THEN (r.assembly_finished_at <= r.ready_at)::int
                     ELSE (r.completed_at <= r.due_at)::int END)
                 FILTER (WHERE r.status = 'completed'), 3) AS on_time_rate,
           round(avg(r.rating), 2) AS avg_rating,
           count(r.rating) AS ratings_count,
           coalesce(sum(r.total) FILTER (WHERE r.status = 'completed'), 0) AS revenue
      FROM roles r
     GROUP BY r.employee_id
), s AS (
    SELECT e.employee_id,
           concat_ws(' ', e.last_name, e.first_name, e.middle_name)::text AS full_name,
           p.name::text AS position_name, m.orders_total, m.orders_completed,
           round(m.orders_completed::numeric / nullif(m.orders_total, 0), 3) AS completion_rate,
           m.avg_assembly_min, m.avg_norm_min,
           round(m.avg_norm_min / nullif(m.avg_assembly_min, 0), 2) AS speed_index,
           m.on_time_rate, m.avg_rating, m.ratings_count, m.revenue
      FROM m
      JOIN employee e USING (employee_id)
      JOIN position p USING (position_id)
)
SELECT s.*, x.score,
       rank() OVER (PARTITION BY s.position_name ORDER BY x.score DESC NULLS LAST),
       CASE
           WHEN coalesce(s.on_time_rate, 1) < 0.8           THEN 'Соблюдение сроков'
           WHEN coalesce(s.avg_rating, 5) < 4               THEN 'Качество и сервис (оценки клиентов)'
           WHEN coalesce(s.speed_index, 1) < 0.9            THEN 'Скорость сборки'
           WHEN coalesce(s.completion_rate, 1) < 0.85       THEN 'Доля выполненных заказов'
           ELSE '—'
       END
  FROM s
  CROSS JOIN LATERAL (SELECT round(100 * CASE
        WHEN s.position_name = 'Флорист' THEN
             0.35 * coalesce(s.on_time_rate, 0) + 0.30 * coalesce(s.avg_rating, 0) / 5
           + 0.20 * least(coalesce(s.speed_index, 0), 1.5) / 1.5 + 0.15 * coalesce(s.completion_rate, 0)
        ELSE 0.40 * coalesce(s.on_time_rate, 0) + 0.40 * coalesce(s.avg_rating, 0) / 5
           + 0.20 * coalesce(s.completion_rate, 0)
       END, 1) AS score) x
 ORDER BY s.position_name, x.score DESC;
$$;

CREATE OR REPLACE VIEW v_employee_performance_month AS
SELECT * FROM fn_employee_performance(date_trunc('month', current_date)::date, current_date);

CREATE OR REPLACE FUNCTION fn_report_network(p_from date, p_to date)
RETURNS TABLE (orders_completed bigint, revenue numeric, avg_check numeric, revenue_this_month numeric)
LANGUAGE sql STABLE AS $$
    SELECT count(*), coalesce(sum(t.total), 0), round(avg(t.total), 2),
           coalesce(sum(t.total) FILTER (WHERE o.completed_at >= date_trunc('month', now())), 0)
      FROM orders o JOIN v_order_total t USING (order_id)
     WHERE o.status = 'completed' AND o.completed_at >= p_from AND o.completed_at < p_to + 1;
$$;

CREATE OR REPLACE FUNCTION fn_report_monthly(p_from date, p_to date)
RETURNS TABLE (month date, shop_name text, orders_completed bigint, revenue numeric)
LANGUAGE sql STABLE AS $$
    SELECT date_trunc('month', o.completed_at)::date, s.name::text, count(*), sum(t.total)
      FROM orders o JOIN shop s USING (shop_id) JOIN v_order_total t USING (order_id)
     WHERE o.status = 'completed' AND o.completed_at >= p_from AND o.completed_at < p_to + 1
     GROUP BY 1, 2 ORDER BY 1, 2;
$$;

CREATE OR REPLACE FUNCTION fn_report_popularity(p_from date, p_to date)
RETURNS TABLE (product_id int, product text, category text, orders_count bigint,
               units_sold numeric, revenue numeric, popularity_rank bigint)
LANGUAGE sql STABLE AS $$
    SELECT p.product_id, p.name::text, c.name::text, count(DISTINCT oi.order_id),
           coalesce(sum(oi.quantity), 0), coalesce(sum(oi.quantity * oi.unit_price), 0),
           dense_rank() OVER (ORDER BY coalesce(sum(oi.quantity), 0) DESC)
      FROM product p JOIN category c USING (category_id)
      LEFT JOIN order_item oi ON oi.product_id = p.product_id AND EXISTS (
          SELECT 1 FROM orders o WHERE o.order_id = oi.order_id AND o.status = 'completed'
           AND o.completed_at >= p_from AND o.completed_at < p_to + 1)
     GROUP BY p.product_id, p.name, c.name ORDER BY 7, 2;
$$;

ALTER TABLE shop_product DROP COLUMN IF EXISTS is_available;
DROP FUNCTION IF EXISTS fn_refresh_availability(int,int,int);

GRANT EXECUTE ON PROCEDURE sp_update_order(bigint, timestamptz, order_kind, jsonb, text, text, text, text, int[])
    TO grp_manager;

GRANT EXECUTE ON FUNCTION fn_material_stock(int, int), fn_max_producible(int, int), fn_delivery_minutes()
    TO grp_admin, grp_analyst, grp_manager, grp_florist, grp_seller;

GRANT EXECUTE ON FUNCTION fn_create_order(int, text, text, order_kind, timestamptz, jsonb, text, text, text, text, int[]),
                          fn_suggest_alternatives(int, timestamptz, jsonb, order_kind, int, int[]),
                          fn_check_capacity(int, timestamptz, int, order_kind, bigint),
                          fn_items_minutes(jsonb), fn_items_available(int, jsonb, int[])
    TO grp_manager, grp_seller;

GRANT EXECUTE ON PROCEDURE sp_adjust_stock(int, numeric), sp_receive_purchase(int, numeric, numeric, date),
                           sp_daily_maintenance()
    TO grp_manager;

GRANT EXECUTE ON FUNCTION fn_check_assigned_staff(bigint,int,timestamptz,order_kind,int,int)
    TO grp_manager, grp_florist, grp_seller;

GRANT SELECT ON v_shop_info, v_employee_public, v_assortment, v_order_summary, v_order_total
    TO grp_manager, grp_florist, grp_seller;

GRANT SELECT ON v_stock, v_batches_expiring TO grp_manager, grp_florist;

GRANT EXECUTE ON FUNCTION fn_report_revenue(date, date), fn_employee_performance(date, date),
                          fn_distance_km(numeric, numeric, numeric, numeric),
                          fn_report_network(date, date), fn_report_monthly(date, date),
                          fn_report_popularity(date, date)
    TO grp_analyst;

COMMIT;
