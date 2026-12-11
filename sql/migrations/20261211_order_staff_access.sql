-- Обновление существующей flower_shop без удаления таблиц и данных.
-- Выполняется суперпользователем: psql -U postgres -f sql/migrations/20261211_order_staff_access.sql
\set ON_ERROR_STOP on
\connect flower_shop
BEGIN;
DROP FUNCTION fn_items_available(int, jsonb);
DROP FUNCTION fn_suggest_alternatives(int, timestamptz, jsonb, order_kind, int);

CREATE OR REPLACE PROCEDURE sp_admin_set_user_state(p_user_id int, p_active boolean,
                                         p_new_password text DEFAULT NULL)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
SET password_encryption = 'scram-sha-256' AS $$
DECLARE
    v_login text;
BEGIN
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
    END LOOP;
END $$;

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
            OR NOT EXISTS (SELECT 1 FROM shop_product sp
                            WHERE sp.shop_id = p_shop AND sp.product_id = i.product_id
                              AND sp.is_on_sale))
       AND NOT EXISTS (
        SELECT pm.material_id
          FROM items i JOIN product_material pm USING (product_id)
         WHERE NOT (pm.material_id = ANY (coalesce(p_exclude_materials, '{}'::int[])))
         GROUP BY pm.material_id
        HAVING sum(pm.quantity * i.qty) > fn_material_stock(p_shop, pm.material_id));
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

GRANT EXECUTE ON FUNCTION fn_items_available(int,jsonb,int[]),
    fn_suggest_alternatives(int,timestamptz,jsonb,order_kind,int,int[])
    TO grp_admin, grp_manager, grp_seller;
COMMIT;
