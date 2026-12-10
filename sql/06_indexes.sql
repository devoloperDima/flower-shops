-- =====================================================================
-- ЭТАП 6. Индексы для оптимизации типовых запросов
-- (обоснование и замеры EXPLAIN ANALYZE — в отчёте, раздел 7)
-- =====================================================================
\connect flower_shop

-- Внешние ключи, по которым выполняются соединения (PostgreSQL не создаёт их автоматически)
CREATE INDEX idx_shop_city              ON shop (city_id);
CREATE INDEX idx_employee_position      ON employee (position_id);
CREATE INDEX idx_employee_shop_shop     ON employee_shop (shop_id);
CREATE INDEX idx_product_category       ON product (category_id);
CREATE INDEX idx_shop_product_product   ON shop_product (product_id);
CREATE INDEX idx_product_material_mat   ON product_material (material_id);
CREATE INDEX idx_order_item_product     ON order_item (product_id);
CREATE INDEX idx_orders_customer        ON orders (customer_id);
CREATE INDEX idx_orders_florist         ON orders (florist_id) WHERE florist_id IS NOT NULL;
CREATE INDEX idx_orders_courier         ON orders (courier_id) WHERE courier_id IS NOT NULL;
CREATE INDEX idx_orders_created_by      ON orders (created_by);
CREATE INDEX idx_order_status_log_order ON order_status_log (order_id);
CREATE INDEX idx_stock_movement_batch   ON stock_movement (batch_id);

-- Загрузка магазина: активные заказы магазина в окрестности времени выдачи
-- (fn_check_capacity / fn_suggest_alternatives вызываются сотни раз на один подбор)
CREATE INDEX idx_orders_active_shop_due ON orders (shop_id, due_at)
    WHERE status NOT IN ('completed', 'cancelled');

-- Список заказов магазина, отсортированный по времени
CREATE INDEX idx_orders_shop_due        ON orders (shop_id, due_at DESC);

-- Отчёты по выручке: только выполненные заказы, по дате выполнения
CREATE INDEX idx_orders_completed_at    ON orders (completed_at) INCLUDE (shop_id)
    WHERE status = 'completed';

-- Текущий остаток материала: только непустые партии (FEFO-сортировка по сроку)
CREATE INDEX idx_stock_batch_live       ON stock_batch (shop_id, material_id, expires_on)
    INCLUDE (qty_left) WHERE qty_left > 0;

-- Возврат материалов по заказу
CREATE INDEX idx_stock_movement_order   ON stock_movement (order_id, product_id)
    WHERE order_id IS NOT NULL;

-- Открытые заявки на закупку (проверка дублей при автозаявке)
CREATE INDEX idx_purchase_request_open  ON purchase_request (shop_id, material_id)
    WHERE status IN ('new', 'approved', 'ordered');

-- Фильтр ассортимента по подстроке названия (ILIKE '%роз%')
CREATE INDEX idx_product_name_trgm      ON product USING gin (name gin_trgm_ops);

-- Поиск клиента по фрагменту телефона / ФИО
CREATE INDEX idx_customer_name_trgm     ON customer USING gin (full_name gin_trgm_ops);

ANALYZE;
