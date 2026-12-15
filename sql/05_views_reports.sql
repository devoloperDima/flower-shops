-- =====================================================================
-- ЭТАП 5 (продолжение). Представления для работы и отчётности
-- Представления для сотрудников магазинов фильтруют строки через
-- fn_my_shops(), поэтому работают одинаково в PostgreSQL 14 и новее.
-- =====================================================================
\connect flower_shop
SET timezone TO 'Europe/Moscow';

-- ---------------------------------------------------------------------
-- Рабочие представления
-- ---------------------------------------------------------------------

-- Быстрый просмотр всех точек сети (количество сотрудников вычисляется)
CREATE VIEW v_shop_info AS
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

-- Полная карточка сотрудника (возраст и стаж вычисляются) — админ, аналитик
CREATE VIEW v_employee_info AS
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

-- Сотрудники без персональных данных — для всех ролей (только «свои» магазины)
CREATE VIEW v_employee_public AS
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

-- Ассортимент магазинов с признаком доступности
CREATE VIEW v_assortment AS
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

-- Остатки материалов по магазинам
CREATE VIEW v_stock AS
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

-- Партии, срок свежести которых истёк или истекает в ближайшие 3 дня
CREATE VIEW v_batches_expiring AS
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

-- Сумма заказа
CREATE VIEW v_order_total AS
SELECT oi.order_id, sum(oi.quantity * oi.unit_price) AS total,
       sum(oi.quantity) AS items_count
  FROM order_item oi JOIN orders o USING (order_id)
 WHERE o.shop_id = ANY (fn_my_shops())
 GROUP BY oi.order_id;

-- Сводка по заказам
CREATE VIEW v_order_summary AS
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

-- ---------------------------------------------------------------------
-- Отчёты для аналитиков
-- ---------------------------------------------------------------------

-- Общий доход сети (выполненные заказы)
CREATE VIEW v_report_network_revenue AS
SELECT count(*)                         AS orders_completed,
       coalesce(sum(t.total), 0)        AS revenue,
       round(avg(t.total), 2)           AS avg_check,
       coalesce(sum(t.total) FILTER (WHERE o.completed_at >= date_trunc('month', now())), 0)
                                        AS revenue_this_month
  FROM orders o JOIN v_order_total t USING (order_id)
 WHERE o.status = 'completed';

-- Доход каждого магазина
CREATE VIEW v_report_shop_revenue AS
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

-- Доход по месяцам
CREATE VIEW v_report_monthly_revenue AS
SELECT date_trunc('month', o.completed_at)::date AS month, s.name AS shop_name,
       count(*) AS orders_completed, sum(t.total) AS revenue
  FROM orders o
  JOIN shop s USING (shop_id)
  JOIN v_order_total t USING (order_id)
 WHERE o.status = 'completed'
 GROUP BY 1, 2;

-- Популярность букетов и композиций
CREATE VIEW v_report_product_popularity AS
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

-- Доход по магазинам за произвольный период
CREATE FUNCTION fn_report_revenue(p_from date, p_to date)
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

-- ---------------------------------------------------------------------
-- ★ Отчётность по производительности сотрудников
-- ---------------------------------------------------------------------
-- Метрики:
--   orders_total      — заказов в работе у сотрудника за период
--   completion_rate   — доля успешно выполненных (не отменённых) заказов
--   avg_assembly_min  — фактическое среднее время сборки (флористы)
--   speed_index       — норматив / факт (> 1 — быстрее норматива)
--   on_time_rate      — доля заказов, выполненных в срок
--   avg_rating        — средняя оценка клиентов (удовлетворённость)
--   score             — интегральный показатель 0..100
--   improve           — область для улучшения
CREATE FUNCTION fn_employee_performance(p_from date, p_to date)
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

-- Производительность за текущий месяц
CREATE VIEW v_employee_performance_month AS
SELECT * FROM fn_employee_performance(date_trunc('month', current_date)::date, current_date);

CREATE FUNCTION fn_report_network(p_from date, p_to date)
RETURNS TABLE (orders_completed bigint, revenue numeric, avg_check numeric, revenue_this_month numeric)
LANGUAGE sql STABLE AS $$
    SELECT count(*), coalesce(sum(t.total), 0), round(avg(t.total), 2),
           coalesce(sum(t.total) FILTER (WHERE o.completed_at >= date_trunc('month', now())), 0)
      FROM orders o JOIN v_order_total t USING (order_id)
     WHERE o.status = 'completed' AND o.completed_at >= p_from AND o.completed_at < p_to + 1;
$$;

CREATE FUNCTION fn_report_monthly(p_from date, p_to date)
RETURNS TABLE (month date, shop_name text, orders_completed bigint, revenue numeric)
LANGUAGE sql STABLE AS $$
    SELECT date_trunc('month', o.completed_at)::date, s.name::text, count(*), sum(t.total)
      FROM orders o JOIN shop s USING (shop_id) JOIN v_order_total t USING (order_id)
     WHERE o.status = 'completed' AND o.completed_at >= p_from AND o.completed_at < p_to + 1
     GROUP BY 1, 2 ORDER BY 1, 2;
$$;

CREATE FUNCTION fn_report_popularity(p_from date, p_to date)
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

-- ---------------------------------------------------------------------
-- Права на представления и отчёты (администратор и аналитик получают их
-- автоматически через ALTER DEFAULT PRIVILEGES этапа 3)
-- ---------------------------------------------------------------------
GRANT SELECT ON v_shop_info, v_employee_public, v_assortment, v_order_summary, v_order_total
    TO grp_manager, grp_florist, grp_seller;
GRANT SELECT ON v_stock, v_batches_expiring TO grp_manager, grp_florist;
GRANT EXECUTE ON FUNCTION fn_report_revenue(date, date), fn_employee_performance(date, date),
                          fn_distance_km(numeric, numeric, numeric, numeric),
                          fn_report_network(date, date), fn_report_monthly(date, date),
                          fn_report_popularity(date, date)
    TO grp_analyst;
