-- =====================================================================
-- ЭТАП 5. Автоматизация: функции, процедуры и триггеры
-- =====================================================================
\connect flower_shop
SET timezone TO 'Europe/Moscow';

-- =====================================================================
-- 3. Склад и автоматическая доступность позиций
-- =====================================================================

-- Текущий (не просроченный) остаток материала в магазине
CREATE FUNCTION fn_material_stock_internal(p_shop int, p_material int) RETURNS numeric
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
    SELECT coalesce(sum(qty_left), 0)
      FROM stock_batch
     WHERE shop_id = p_shop AND material_id = p_material AND qty_left > 0
       AND (expires_on IS NULL OR expires_on >= current_date);
$$;

-- Сколько единиц позиции можно собрать из текущих остатков
CREATE FUNCTION fn_max_producible_internal(p_shop int, p_product int) RETURNS int
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
    SELECT coalesce(min(floor(fn_material_stock_internal(p_shop, pm.material_id) / pm.quantity))::int, 999)
      FROM product_material pm
     WHERE pm.product_id = p_product;
$$;

-- Остатки чужих магазинов нельзя получать прямым вызовом функций.
CREATE FUNCTION fn_material_stock(p_shop int, p_material int) RETURNS numeric
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
    IF NOT fn_can_access_shop(p_shop) THEN
        RAISE EXCEPTION 'Нет доступа к магазину %', p_shop USING ERRCODE = '42501';
    END IF;
    RETURN fn_material_stock_internal(p_shop, p_material);
END $$;

CREATE FUNCTION fn_max_producible(p_shop int, p_product int) RETURNS int
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
    IF NOT fn_can_access_shop(p_shop) THEN
        RAISE EXCEPTION 'Нет доступа к магазину %', p_shop USING ERRCODE = '42501';
    END IF;
    RETURN fn_max_producible_internal(p_shop, p_product);
END $$;

-- Партия: срок годности по умолчанию и начальный остаток
CREATE FUNCTION trg_stock_batch_defaults() RETURNS trigger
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

CREATE TRIGGER stock_batch_defaults
    BEFORE INSERT ON stock_batch
    FOR EACH ROW EXECUTE FUNCTION trg_stock_batch_defaults();

-- После изменения склада: журнал прихода и
-- автоматическая заявка на закупку при падении остатка ниже минимума
CREATE FUNCTION trg_stock_batch_changed() RETURNS trigger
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

CREATE TRIGGER stock_batch_changed
    AFTER INSERT OR DELETE OR UPDATE OF qty_left, expires_on ON stock_batch
    FOR EACH ROW EXECUTE FUNCTION trg_stock_batch_changed();

-- После удаления заказа журнал сохраняется без ссылки; новые расходы без заказа запрещены.
CREATE FUNCTION trg_stock_movement_order() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
    IF NEW.kind IN ('consume', 'return') AND NEW.order_id IS NULL
       AND (TG_OP = 'INSERT' OR OLD.order_id IS NULL
            OR EXISTS (SELECT 1 FROM orders WHERE order_id = OLD.order_id)) THEN
        RAISE EXCEPTION 'Для списания или возврата необходимо указать заказ' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER stock_movement_order
    BEFORE INSERT OR UPDATE OF kind, order_id ON stock_movement
    FOR EACH ROW EXECUTE FUNCTION trg_stock_movement_order();

-- Списание материалов под позицию заказа по принципу FEFO
-- (первыми расходуются партии с ближайшим сроком свежести)
CREATE FUNCTION fn_consume_materials(p_order bigint, p_product int, p_qty int) RETURNS void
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

-- Возврат материалов на склад (отмена заказа, удаление/изменение позиции)
CREATE FUNCTION fn_return_materials(p_order bigint, p_product int DEFAULT NULL) RETURNS void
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

-- Списание просроченных партий доступных магазинов
-- (рекомендуется запуск по расписанию, например pg_cron:
--  SELECT cron.schedule('0 6 * * *', 'CALL sp_daily_maintenance()'); )
CREATE PROCEDURE sp_daily_maintenance()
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

-- Ручная корректировка остатка партии (инвентаризация) — менеджер
CREATE PROCEDURE sp_adjust_stock(p_batch int, p_new_qty numeric)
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

-- Приёмка поставки по заявке — менеджер
CREATE PROCEDURE sp_receive_purchase(p_request int, p_qty numeric, p_unit_cost numeric,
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

-- Автор заявки на закупку подставляется автоматически
CREATE FUNCTION trg_purchase_request_defaults() RETURNS trigger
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

CREATE TRIGGER purchase_request_defaults
    BEFORE INSERT OR UPDATE ON purchase_request
    FOR EACH ROW EXECUTE FUNCTION trg_purchase_request_defaults();

-- =====================================================================
-- 4. Заказы
-- =====================================================================

-- Позиция заказа: цена из ассортимента магазина, проверка продажи
CREATE FUNCTION trg_order_item_before() RETURNS trigger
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

CREATE TRIGGER order_item_before
    BEFORE INSERT OR UPDATE OR DELETE ON order_item
    FOR EACH ROW EXECUTE FUNCTION trg_order_item_before();

-- Позиция заказа: резервирование (списание) материалов / возврат
CREATE FUNCTION trg_order_item_after() RETURNS trigger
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

CREATE TRIGGER order_item_after
    AFTER INSERT OR DELETE OR UPDATE OF quantity, product_id ON order_item
    FOR EACH ROW EXECUTE FUNCTION trg_order_item_after();

-- Проверяем конкретных исполнителей во всех филиалах, включая ручное назначение.
CREATE FUNCTION fn_check_assigned_staff(p_order bigint, p_shop int, p_due timestamptz,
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

CREATE FUNCTION trg_orders_staff_check() RETURNS trigger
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
CREATE TRIGGER orders_staff_check
    BEFORE INSERT OR UPDATE OF florist_id, courier_id, shop_id, due_at, kind ON orders
    FOR EACH ROW EXECUTE FUNCTION trg_orders_staff_check();

CREATE FUNCTION trg_order_item_staff_check() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE o orders%ROWTYPE;
BEGIN
    SELECT * INTO o FROM orders WHERE order_id = NEW.order_id;
    IF o.status NOT IN ('completed','cancelled') THEN
        PERFORM fn_check_assigned_staff(o.order_id,o.shop_id,o.due_at,o.kind,o.florist_id,o.courier_id);
    END IF;
    RETURN NULL;
END $$;
CREATE TRIGGER order_item_staff_check
    AFTER INSERT OR UPDATE OF quantity, product_id ON order_item
    FOR EACH ROW EXECUTE FUNCTION trg_order_item_staff_check();

-- Жизненный цикл заказа: допустимые переходы, права ролей, отметки времени.
-- Функция выполняется с правами вызывающего, чтобы видеть его группу.
CREATE FUNCTION trg_orders_status() RETURNS trigger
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

CREATE TRIGGER orders_status
    BEFORE UPDATE ON orders
    FOR EACH ROW EXECUTE FUNCTION trg_orders_status();

-- Журнал смены статусов; при отмене заказа материалы возвращаются на склад
CREATE FUNCTION trg_orders_status_log() RETURNS trigger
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

CREATE TRIGGER orders_status_log
    AFTER INSERT OR UPDATE OF status ON orders
    FOR EACH ROW EXECUTE FUNCTION trg_orders_status_log();

-- Удаление активного заказа возвращает материалы на склад
CREATE FUNCTION trg_orders_before_delete() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
    IF OLD.status NOT IN ('completed', 'cancelled') THEN
        PERFORM fn_return_materials(OLD.order_id);
    END IF;
    RETURN OLD;
END $$;

CREATE TRIGGER orders_before_delete
    BEFORE DELETE ON orders
    FOR EACH ROW EXECUTE FUNCTION trg_orders_before_delete();

-- Отзыв можно оставить только по выполненному заказу
CREATE FUNCTION trg_feedback_check() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
    IF (SELECT status FROM orders WHERE order_id = NEW.order_id) <> 'completed' THEN
        RAISE EXCEPTION 'Оценку можно поставить только выполненному заказу';
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER feedback_check
    BEFORE INSERT OR UPDATE ON feedback
    FOR EACH ROW EXECUTE FUNCTION trg_feedback_check();

-- =====================================================================
-- 5. Загрузка магазина и подбор альтернатив (★)
-- =====================================================================
-- Модель мощности:
--  * сборка заказа занимает sum(assembly_minutes × quantity) минут и должна
--    закончиться к моменту готовности: для самовывоза — к due_at,
--    для доставки — за 60 минут до due_at (время в пути);
--  * одновременно собирается не больше заказов, чем min(рабочих мест, флористов магазина);
--  * доставка занимает курьера на интервал [готовность, due_at];
--    одновременно доставляется не больше заказов, чем курьеров магазина.

CREATE FUNCTION fn_delivery_minutes() RETURNS int
LANGUAGE sql IMMUTABLE AS $$ SELECT 60 $$;

-- Длительность сборки набора позиций [{"product_id":1,"qty":2}, ...]
CREATE FUNCTION fn_items_minutes(p_items jsonb) RETURNS int
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
    SELECT coalesce(sum(p.assembly_minutes * (i->>'qty')::int), 0)::int
      FROM jsonb_array_elements(p_items) i
      JOIN product p ON p.product_id = (i->>'product_id')::int;
$$;

-- Плановые интервалы сборки и доставки активных заказов
CREATE FUNCTION fn_active_windows(p_shop int, p_exclude bigint DEFAULT NULL)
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

-- Проверка возможности принять заказ. NULL — можно, иначе текст причины.
CREATE FUNCTION fn_check_capacity(p_shop int, p_due timestamptz, p_minutes int,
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

-- Расстояние между магазинами, км (формула гаверсинусов)
CREATE FUNCTION fn_distance_km(lat1 numeric, lon1 numeric, lat2 numeric, lon2 numeric) RETURNS numeric
LANGUAGE sql IMMUTABLE AS $$
    SELECT round((2 * 6371 * asin(sqrt(
              power(sin(radians(lat2 - lat1) / 2), 2) +
              cos(radians(lat1)) * cos(radians(lat2)) * power(sin(radians(lon2 - lon1) / 2), 2)
           )))::numeric, 1);
$$;

-- Все ли позиции набора есть в продаже и в наличии в магазине
CREATE FUNCTION fn_items_available(p_shop int, p_items jsonb,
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

-- Подбор альтернатив, если магазин не успевает выполнить заказ к сроку:
--  1) ближайшее время в этом же магазине, когда освободятся флористы/курьеры;
--  2) ближайшие магазины того же города, способные выполнить заказ к сроку.
CREATE FUNCTION fn_suggest_alternatives(p_shop int, p_due timestamptz, p_items jsonb,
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

-- Оформление заказа: проверка наличия и мощности, клиент, позиции, пожелания.
-- При нехватке мощности — исключение FLW01, в DETAIL — альтернативы в JSON.
CREATE FUNCTION fn_create_order(p_shop int, p_customer_phone text, p_customer_name text,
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

-- ---------------------------------------------------------------------
-- Права на функции и процедуры
-- ---------------------------------------------------------------------
CREATE PROCEDURE sp_update_order(p_order bigint, p_due timestamptz, p_kind order_kind,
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
