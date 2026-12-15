-- =====================================================================
-- Практическая работа 2-6. ИС «Сеть цветочных магазинов»
-- ЭТАП 1. Структура базы данных (PostgreSQL 14+)
-- Запуск: psql -U postgres -f 01_schema.sql (или ./run_all.sh)
-- =====================================================================

DROP DATABASE IF EXISTS flower_shop;
CREATE DATABASE flower_shop ENCODING 'UTF8' TEMPLATE template0;
\connect flower_shop

ALTER DATABASE flower_shop SET timezone TO 'Europe/Moscow';
SET timezone TO 'Europe/Moscow';

CREATE EXTENSION IF NOT EXISTS pgcrypto;   -- хеширование паролей (bcrypt)
CREATE EXTENSION IF NOT EXISTS pg_trgm;    -- быстрый поиск по подстроке

-- ---------------------------------------------------------------------
-- Перечислимые типы
-- ---------------------------------------------------------------------
CREATE TYPE order_status   AS ENUM ('new', 'accepted', 'assembling', 'ready',
                                    'delivering', 'completed', 'cancelled');
CREATE TYPE order_kind     AS ENUM ('pickup', 'delivery');
CREATE TYPE request_status AS ENUM ('new', 'approved', 'ordered', 'received', 'rejected');
CREATE TYPE movement_kind  AS ENUM ('receipt', 'consume', 'return', 'writeoff', 'correction');

-- ---------------------------------------------------------------------
-- Справочники
-- ---------------------------------------------------------------------
CREATE TABLE city (
    city_id   serial       PRIMARY KEY,
    name      varchar(100) NOT NULL UNIQUE
);

CREATE TABLE shop_format (
    format_id smallserial  PRIMARY KEY,
    name      varchar(60)  NOT NULL UNIQUE      -- салон, павильон, студия флористики...
);

-- Должность определяет группу доступа сотрудника в системе
CREATE TABLE position (
    position_id smallserial PRIMARY KEY,
    name        varchar(60) NOT NULL UNIQUE,
    db_group    varchar(30)
        CHECK (db_group IN ('grp_admin', 'grp_analyst', 'grp_manager',
                            'grp_florist', 'grp_seller'))  -- NULL = нет доступа в ИС (курьер)
);

-- ---------------------------------------------------------------------
-- Магазины
-- ---------------------------------------------------------------------
CREATE TABLE shop (
    shop_id        serial        PRIMARY KEY,
    name           varchar(120)  NOT NULL,
    format_id      smallint      NOT NULL REFERENCES shop_format,
    city_id        int           NOT NULL REFERENCES city,
    address        varchar(255)  NOT NULL,
    postal_code    char(6)       NOT NULL CHECK (postal_code ~ '^[0-9]{6}$'),
    phone          varchar(12)   NOT NULL CHECK (phone ~ '^\+7[0-9]{10}$'),
    email          varchar(120)  CHECK (email ~* '^[^@\s]+@[^@\s]+\.[a-z]{2,}$'),
    open_time      time          NOT NULL DEFAULT '09:00',
    close_time     time          NOT NULL DEFAULT '21:00',
    assembly_slots smallint      NOT NULL DEFAULT 2 CHECK (assembly_slots > 0), -- рабочих мест флористов
    latitude       numeric(9,6)  CHECK (latitude  BETWEEN -90  AND 90),
    longitude      numeric(9,6)  CHECK (longitude BETWEEN -180 AND 180),
    opened_on      date          NOT NULL DEFAULT current_date,
    is_active      boolean       NOT NULL DEFAULT true,
    CHECK (close_time > open_time),
    UNIQUE (city_id, address)
);
COMMENT ON TABLE shop IS 'Магазины сети. Количество сотрудников не хранится, а вычисляется (v_shop_info) — нет аномалий обновления';

-- ---------------------------------------------------------------------
-- Сотрудники
-- ---------------------------------------------------------------------
CREATE TABLE employee (
    employee_id  serial        PRIMARY KEY,
    last_name    varchar(60)   NOT NULL,
    first_name   varchar(60)   NOT NULL,
    middle_name  varchar(60),
    birth_date   date          NOT NULL,
    hire_date    date          NOT NULL DEFAULT current_date,
    phone        varchar(12)   NOT NULL UNIQUE CHECK (phone ~ '^\+7[0-9]{10}$'),
    email        varchar(120)  UNIQUE CHECK (email ~* '^[^@\s]+@[^@\s]+\.[a-z]{2,}$'),
    position_id  smallint      NOT NULL REFERENCES position,
    salary       numeric(10,2) NOT NULL CHECK (salary > 0),
    city_id      int           NOT NULL REFERENCES city,   -- город, в пределах которого работает сотрудник
    about        text,
    is_active    boolean       NOT NULL DEFAULT true,
    CHECK (birth_date BETWEEN DATE '1940-01-01' AND hire_date - INTERVAL '16 years')
);
COMMENT ON TABLE employee IS 'Возраст и стаж вычисляются из birth_date и hire_date (v_employee_info)';

-- Сотрудник может работать в нескольких магазинах, но только одного города.
-- Город хранится только у сотрудника и магазина; связи проверяют триггеры.
CREATE TABLE employee_shop (
    employee_id int  NOT NULL REFERENCES employee ON DELETE CASCADE,
    shop_id     int  NOT NULL REFERENCES shop ON DELETE CASCADE,
    since       date NOT NULL DEFAULT current_date,
    PRIMARY KEY (employee_id, shop_id)
);

CREATE FUNCTION trg_workplace_lock() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
    PERFORM pg_advisory_xact_lock(1718382451, 0);
    RETURN NULL;
END $$;

CREATE FUNCTION trg_workplace_city() RETURNS trigger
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

-- Учётные записи пользователей ИС (пароль хранится только в виде bcrypt-хеша)
CREATE TABLE app_user (
    user_id         serial       PRIMARY KEY,
    employee_id     int          NOT NULL UNIQUE REFERENCES employee ON DELETE CASCADE,
    login           varchar(50)  NOT NULL UNIQUE CHECK (login ~ '^[a-z0-9_.]{3,50}$'),
    password_hash   text         NOT NULL CHECK (password_hash LIKE '$2%'),
    is_active       boolean      NOT NULL DEFAULT false,   -- активирует администратор
    failed_attempts smallint     NOT NULL DEFAULT 0,
    created_at      timestamptz  NOT NULL DEFAULT now(),
    last_login_at   timestamptz
);

-- ---------------------------------------------------------------------
-- Ассортимент
-- ---------------------------------------------------------------------
CREATE TABLE category (
    category_id smallserial  PRIMARY KEY,
    name        varchar(80)  NOT NULL UNIQUE,
    description text
);

-- Позиция каталога (букет / композиция)
CREATE TABLE product (
    product_id       serial       PRIMARY KEY,
    name             varchar(120) NOT NULL UNIQUE,
    category_id      smallint     NOT NULL REFERENCES category,
    description      text,
    assembly_minutes smallint     NOT NULL CHECK (assembly_minutes BETWEEN 1 AND 480),
    is_archived      boolean      NOT NULL DEFAULT false
);

-- Ассортимент конкретного магазина: у каждого магазина свой набор и своя цена
CREATE TABLE shop_product (
    shop_id      int           NOT NULL REFERENCES shop ON DELETE CASCADE,
    product_id   int           NOT NULL REFERENCES product,
    price        numeric(10,2) NOT NULL CHECK (price > 0),
    is_on_sale   boolean       NOT NULL DEFAULT true,   -- решение магазина (вручную)
    PRIMARY KEY (shop_id, product_id)
);

-- ---------------------------------------------------------------------
-- Цветы и материалы, поставщики, склад
-- ---------------------------------------------------------------------
CREATE TABLE material_type (
    type_id       smallserial PRIMARY KEY,
    name          varchar(60) NOT NULL UNIQUE,  -- цветы, зелень, упаковка, ленты, пена
    is_perishable boolean     NOT NULL
);

CREATE TABLE material (
    material_id     serial        PRIMARY KEY,
    name            varchar(120)  NOT NULL UNIQUE,
    type_id         smallint      NOT NULL REFERENCES material_type,
    unit            varchar(5)    NOT NULL CHECK (unit IN ('шт', 'м', 'уп', 'лист')),
    color           varchar(30),
    shelf_life_days smallint      CHECK (shelf_life_days > 0),   -- NULL — не портится
    min_stock       numeric(10,2) NOT NULL DEFAULT 0 CHECK (min_stock >= 0)
);

CREATE TABLE supplier (
    supplier_id serial       PRIMARY KEY,
    name        varchar(150) NOT NULL,
    inn         varchar(12)  NOT NULL UNIQUE CHECK (inn ~ '^([0-9]{10}|[0-9]{12})$'),
    phone       varchar(12)  NOT NULL CHECK (phone ~ '^\+7[0-9]{10}$'),
    email       varchar(120),
    address     varchar(255),
    is_active   boolean      NOT NULL DEFAULT true
);

-- Какие материалы поставляет поставщик и на каких условиях
CREATE TABLE supplier_material (
    supplier_id int           NOT NULL REFERENCES supplier ON DELETE CASCADE,
    material_id int           NOT NULL REFERENCES material,
    price       numeric(10,2) NOT NULL CHECK (price > 0),
    lead_days   smallint      NOT NULL DEFAULT 1 CHECK (lead_days >= 0),
    PRIMARY KEY (supplier_id, material_id)
);

-- Состав (техкарта) позиции
CREATE TABLE product_material (
    product_id  int          NOT NULL REFERENCES product ON DELETE CASCADE,
    material_id int          NOT NULL REFERENCES material,
    quantity    numeric(8,2) NOT NULL CHECK (quantity > 0),
    PRIMARY KEY (product_id, material_id)
);

-- Партия материала на складе магазина (у каждой партии свой срок свежести)
CREATE TABLE stock_batch (
    batch_id     serial        PRIMARY KEY,
    shop_id      int           NOT NULL REFERENCES shop,
    material_id  int           NOT NULL REFERENCES material,
    supplier_id  int           REFERENCES supplier,
    received_at  timestamptz   NOT NULL DEFAULT now(),
    expires_on   date,                                   -- заполняется триггером по shelf_life_days
    qty_received numeric(10,2) NOT NULL CHECK (qty_received > 0),
    qty_left     numeric(10,2) NOT NULL CHECK (qty_left >= 0),
    unit_cost    numeric(10,2) CHECK (unit_cost >= 0),
    CHECK (qty_left <= qty_received),
    CHECK (expires_on IS NULL OR expires_on >= received_at::date)
);

-- ---------------------------------------------------------------------
-- Клиенты и заказы
-- ---------------------------------------------------------------------
CREATE TABLE customer (
    customer_id serial       PRIMARY KEY,
    full_name   varchar(150) NOT NULL,
    phone       varchar(12)  NOT NULL UNIQUE CHECK (phone ~ '^\+7[0-9]{10}$'),
    email       varchar(120),
    created_at  timestamptz  NOT NULL DEFAULT now()
);

CREATE TABLE orders (
    order_id             bigserial    PRIMARY KEY,
    shop_id              int          NOT NULL REFERENCES shop,
    customer_id          int          NOT NULL REFERENCES customer,
    created_by           int          REFERENCES employee,      -- продавец / менеджер
    kind                 order_kind   NOT NULL DEFAULT 'pickup',
    created_at           timestamptz  NOT NULL DEFAULT now(),
    due_at               timestamptz  NOT NULL,                  -- время выдачи / доставки
    status               order_status NOT NULL DEFAULT 'new',
    florist_id           int          REFERENCES employee,
    courier_id           int          REFERENCES employee,
    delivery_address     varchar(255),
    color_palette        varchar(100),                           -- пожелание по цветовой гамме
    card_text            varchar(500),                           -- текст открытки
    wishes               text,                                   -- прочие пожелания
    assembly_started_at  timestamptz,
    assembly_finished_at timestamptz,
    completed_at         timestamptz,
    CHECK (kind = 'pickup' OR delivery_address IS NOT NULL),
    CHECK (kind = 'delivery' OR courier_id IS NULL),
    CHECK (due_at >= created_at),
    CHECK (assembly_finished_at IS NULL OR assembly_finished_at >= assembly_started_at)
);

CREATE TABLE order_item (
    order_id   bigint        NOT NULL REFERENCES orders ON DELETE CASCADE,
    product_id int           NOT NULL REFERENCES product,
    quantity   smallint      NOT NULL CHECK (quantity > 0),
    unit_price numeric(10,2) NOT NULL CHECK (unit_price > 0),   -- цена на момент заказа
    PRIMARY KEY (order_id, product_id)
);

-- Пожелание «исключить определённые цветы»
CREATE TABLE order_exclusion (
    order_id    bigint NOT NULL REFERENCES orders ON DELETE CASCADE,
    material_id int    NOT NULL REFERENCES material,
    PRIMARY KEY (order_id, material_id)
);

CREATE TABLE order_status_log (
    log_id     bigserial    PRIMARY KEY,
    order_id   bigint       NOT NULL REFERENCES orders ON DELETE CASCADE,
    old_status order_status,
    new_status order_status NOT NULL,
    changed_at timestamptz  NOT NULL DEFAULT now(),
    changed_by int          REFERENCES employee,
    db_user    name         NOT NULL DEFAULT session_user
);

-- Оценка клиента (удовлетворённость) — для отчётов по сотрудникам
CREATE TABLE feedback (
    order_id   bigint      PRIMARY KEY REFERENCES orders ON DELETE CASCADE,
    rating     smallint    NOT NULL CHECK (rating BETWEEN 1 AND 5),
    comment    text,
    created_at timestamptz NOT NULL DEFAULT now()
);

-- Движение материалов (приход, расход на заказ, возврат, списание)
CREATE TABLE stock_movement (
    movement_id bigserial     PRIMARY KEY,
    batch_id    int           NOT NULL REFERENCES stock_batch ON DELETE CASCADE,
    kind        movement_kind NOT NULL,
    quantity    numeric(10,2) NOT NULL CHECK (quantity > 0),
    order_id    bigint        REFERENCES orders ON DELETE SET NULL,
    product_id  int           REFERENCES product,
    moved_at    timestamptz   NOT NULL DEFAULT now(),
    employee_id int           REFERENCES employee
    -- Наличие заказа для новых списаний проверяет триггер stock_movement_order.
    -- ON DELETE SET NULL сохраняет движения после удаления заказа.
);

-- Заявки на закупку (флорист / менеджер / автоматически при нехватке)
CREATE TABLE purchase_request (
    request_id   serial         PRIMARY KEY,
    shop_id      int            NOT NULL REFERENCES shop,
    material_id  int            NOT NULL REFERENCES material,
    quantity     numeric(10,2)  NOT NULL CHECK (quantity > 0),
    supplier_id  int            REFERENCES supplier,
    status       request_status NOT NULL DEFAULT 'new',
    requested_by int            REFERENCES employee,
    is_auto      boolean        NOT NULL DEFAULT false,     -- создана системой при нехватке
    created_at   timestamptz    NOT NULL DEFAULT now(),
    processed_by int            REFERENCES employee,
    processed_at timestamptz,
    comment      text
);
