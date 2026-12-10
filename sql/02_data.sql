-- =====================================================================
-- ЭТАП 2. Тестовые данные
-- Скрипт не зависит от функций и триггеров (они появятся на этапе 5):
-- все производные значения (город места работы, срок свежести партии,
-- доступность позиций, автозаявки, журнал статусов) вычисляются здесь же.
-- Даты остатков и активных заказов задаются относительно текущей даты,
-- поэтому демонстрационные сценарии работают в любой день запуска.
-- Паролей в открытом виде скрипт не содержит — только bcrypt-хеши.
-- =====================================================================
\connect flower_shop
SET timezone TO 'Europe/Moscow';

-- ---------------------------------------------------------------------
-- Справочники
-- ---------------------------------------------------------------------
INSERT INTO city (name) VALUES ('Москва'), ('Санкт-Петербург');

INSERT INTO shop_format (name) VALUES
    ('Розничный салон'), ('Павильон'), ('Студия флористики'), ('Островок в ТЦ');

INSERT INTO position (name, db_group) VALUES
    ('Администратор', 'grp_admin'),
    ('Аналитик',      'grp_analyst'),
    ('Менеджер',      'grp_manager'),
    ('Флорист',       'grp_florist'),
    ('Продавец',      'grp_seller'),
    ('Курьер',        NULL);

INSERT INTO shop (name, format_id, city_id, address, postal_code, phone, email,
                  open_time, close_time, assembly_slots, latitude, longitude, opened_on) VALUES
    ('Флора на Тверской',          1, 1, 'ул. Тверская, д. 15',                  '125009', '+74951110001', 'tverskaya@flora.ru',  '09:00', '21:00', 3, 55.765000, 37.605000, '2019-03-01'),
    ('Флора на Арбате',            3, 1, 'ул. Арбат, д. 24',                     '119002', '+74951110002', 'arbat@flora.ru',      '10:00', '20:00', 1, 55.750500, 37.593000, '2020-06-15'),
    ('Флора Сокольники',           2, 1, 'ул. Русаковская, д. 2',                '107140', '+74951110003', 'sokolniki@flora.ru',  '08:00', '22:00', 2, 55.787000, 37.678000, '2021-04-10'),
    ('Флора в ТЦ «Европейский»',   4, 1, 'пл. Киевского Вокзала, д. 2',          '121059', '+74951110004', 'evropeisky@flora.ru', '10:00', '22:00', 2, 55.744800, 37.566000, '2022-09-01'),
    ('Флора на Невском',           1, 2, 'Невский пр., д. 48',                   '191025', '+78121110005', 'nevsky@flora.ru',     '09:00', '21:00', 2, 59.935000, 30.330000, '2021-02-20'),
    ('Флора Петроградская',        3, 2, 'Большой пр. П.С., д. 30',              '197198', '+78121110006', 'petrograd@flora.ru',  '10:00', '20:00', 1, 59.958000, 30.301000, '2023-05-05');

INSERT INTO employee (last_name, first_name, middle_name, birth_date, hire_date, phone, email,
                      position_id, salary, city_id, about) VALUES
    ('Смирнов',   'Алексей', 'Игоревич',     '1985-04-12', '2019-02-01', '+79161000001', 'smirnov@flora.ru',   1, 150000, 1, 'Администратор информационной системы'),
    ('Кузнецова', 'Мария',   'Андреевна',    '1992-09-03', '2021-01-15', '+79161000002', 'kuznetsova@flora.ru',2, 120000, 1, 'Аналитик продаж'),
    ('Попова',    'Елена',   'Сергеевна',    '1988-11-21', '2019-03-01', '+79161000003', 'popova@flora.ru',    3, 110000, 1, 'Управляющая салонами на Тверской и Арбате'),
    ('Волков',    'Дмитрий', 'Олегович',     '1990-01-30', '2021-04-01', '+79161000004', 'volkov@flora.ru',    3, 105000, 1, 'Управляющий павильоном и островком в ТЦ'),
    ('Соколова',  'Анна',    'Викторовна',   '1987-07-07', '2021-02-01', '+79211000005', 'sokolova@flora.ru',  3, 100000, 2, 'Управляющая магазинами Санкт-Петербурга'),
    ('Морозова',  'Ольга',   'Петровна',     '1991-05-18', '2019-03-10', '+79161000006', 'morozova@flora.ru',  4,  85000, 1, 'Старший флорист, авторские композиции'),
    ('Новикова',  'Татьяна', 'Ивановна',     '1996-12-02', '2022-08-01', '+79161000007', 'novikova@flora.ru',  4,  70000, 1, 'Флорист'),
    ('Лебедева',  'Ирина',   'Павловна',     '1994-03-25', '2020-06-15', '+79161000008', 'lebedeva@flora.ru',  4,  80000, 1, 'Свадебная флористика'),
    ('Козлова',   'Светлана','Юрьевна',      '1989-10-10', '2021-04-10', '+79161000009', 'kozlova@flora.ru',   4,  78000, 1, 'Флорист'),
    ('Егорова',   'Наталья', 'Андреевна',    '2001-08-14', '2025-09-01', '+79161000010', 'egorova@flora.ru',   4,  60000, 1, 'Флорист-стажёр'),
    ('Павлова',   'Ксения',  'Олеговна',     '1993-02-28', '2021-02-20', '+79211000011', 'pavlova@flora.ru',   4,  75000, 2, 'Флорист'),
    ('Орлова',    'Дарья',   'Михайловна',   '1998-06-06', '2023-05-05', '+79211000012', 'orlova@flora.ru',    4,  68000, 2, 'Флорист'),
    ('Семёнов',   'Игорь',   'Валерьевич',   '1995-04-04', '2020-07-01', '+79161000013', 'semenov@flora.ru',   5,  60000, 1, 'Продавец-консультант'),
    ('Фёдорова',  'Юлия',    'Сергеевна',    '1999-01-19', '2021-05-01', '+79161000014', 'fedorova@flora.ru',  5,  55000, 1, 'Продавец-консультант'),
    ('Михайлова', 'Алина',   'Романовна',    '2002-09-09', '2022-09-01', '+79161000015', 'mikhailova@flora.ru',5,  52000, 1, 'Продавец-консультант'),
    ('Белов',     'Артём',   'Денисович',    '1997-11-11', '2021-03-01', '+79211000016', 'belov@flora.ru',     5,  54000, 2, 'Продавец-консультант'),
    ('Тарасов',   'Никита',  'Алексеевич',   '2000-02-02', '2022-01-10', '+79161000017', NULL,                 6,  50000, 1, 'Курьер (автомобиль)'),
    ('Николаев',  'Павел',   'Сергеевич',    '1998-08-08', '2021-06-01', '+79161000018', NULL,                 6,  50000, 1, 'Курьер (автомобиль)'),
    ('Захаров',   'Максим',  'Ильич',        '1999-12-12', '2021-03-15', '+79211000019', NULL,                 6,  48000, 2, 'Курьер (пеший)'),
    ('Григорьева','Вера',    'Николаевна',   '1986-04-30', '2021-04-12', '+79161000020', 'grigorieva@flora.ru',4,  82000, 1, 'Флорист, композиции в коробках');

-- Места работы (сотрудник может работать в нескольких магазинах своего города)
-- city_id берётся из карточки сотрудника; составные внешние ключи не дадут
-- привязать сотрудника к магазину другого города
INSERT INTO employee_shop (employee_id, shop_id, city_id, since)
SELECT v.employee_id, v.shop_id, e.city_id, v.since::date
  FROM (VALUES
    (1, 1, '2019-02-01'), (2, 1, '2021-01-15'),
    (3, 1, '2019-03-01'), (3, 2, '2020-06-15'),
    (4, 3, '2021-04-10'), (4, 4, '2022-09-01'),
    (5, 5, '2021-02-20'), (5, 6, '2023-05-05'),
    (6, 1, '2019-03-10'), (7, 1, '2022-08-01'),
    (8, 2, '2020-06-15'),
    (9, 3, '2021-04-10'), (9, 4, '2022-09-01'), (20, 3, '2021-04-12'),
    (10, 4, '2025-09-01'),
    (11, 5, '2021-02-20'), (11, 6, '2023-05-05'), (12, 5, '2023-05-05'),
    (13, 1, '2020-07-01'), (13, 2, '2020-07-01'),
    (14, 3, '2021-05-01'), (15, 4, '2022-09-01'),
    (16, 5, '2021-03-01'), (16, 6, '2023-05-05'),
    (17, 1, '2022-01-10'), (17, 2, '2022-01-10'),
    (18, 3, '2021-06-01'), (18, 4, '2022-09-01'),
    (19, 5, '2021-03-15'), (19, 6, '2023-05-05')
  ) v(employee_id, shop_id, since)
  JOIN employee e USING (employee_id);

-- ---------------------------------------------------------------------
-- Ассортимент, материалы, поставщики
-- ---------------------------------------------------------------------
INSERT INTO category (name, description) VALUES
    ('Монобукеты',            'Букеты из цветов одного вида'),
    ('Авторские композиции',  'Сборные букеты по авторскому замыслу флориста'),
    ('Свадебные',             'Букеты невесты, бутоньерки'),
    ('Комнатные растения',    'Горшечные растения в декоративной упаковке'),
    ('Композиции в коробке',  'Цветы во флористической пене в шляпной коробке');

INSERT INTO material_type (name, is_perishable) VALUES
    ('Цветы', true), ('Флористическая зелень', true), ('Упаковка', false),
    ('Ленты', false), ('Флористическая пена', false), ('Горшечные растения', true),
    ('Открытки', false);

INSERT INTO material (name, type_id, unit, color, shelf_life_days, min_stock) VALUES
    ('Роза красная (Эквадор)',     1, 'шт',   'красный',    10, 30),
    ('Роза белая',                 1, 'шт',   'белый',      10, 30),
    ('Роза кустовая розовая',      1, 'шт',   'розовый',     8, 20),
    ('Тюльпан жёлтый',             1, 'шт',   'жёлтый',      6, 25),
    ('Пион розовый',               1, 'шт',   'розовый',     5, 10),
    ('Хризантема одноголовая',     1, 'шт',   'белый',      14, 20),
    ('Эустома сиреневая',          1, 'шт',   'сиреневый',   9, 15),
    ('Гортензия голубая',          1, 'шт',   'голубой',     7,  4),
    ('Альстромерия',               1, 'шт',   'персиковый', 12, 15),
    ('Эвкалипт (ветка)',           2, 'шт',   'зелёный',    14, 10),
    ('Писташ (ветка)',             2, 'шт',   'зелёный',    12, 10),
    ('Рускус (ветка)',             2, 'шт',   'зелёный',    21, 10),
    ('Крафт-бумага',               3, 'лист', 'бежевый',  NULL, 20),
    ('Плёнка матовая',             3, 'лист', 'белый',    NULL, 20),
    ('Коробка шляпная',            3, 'шт',   'чёрный',   NULL,  5),
    ('Лента атласная',             4, 'м',    'пудровый', NULL, 30),
    ('Флористическая пена',        5, 'шт',   'зелёный',  NULL, 10),
    ('Орхидея фаленопсис (горшок)',6, 'шт',   'белый',      60,  3),
    ('Монстера (горшок)',          6, 'шт',   'зелёный',    90,  2),
    ('Открытка',                   7, 'шт',   NULL,       NULL, 20);

INSERT INTO supplier (name, inn, phone, email, address) VALUES
    ('ООО «Голландские цветы»', '7701234567',   '+74957770101', 'order@dutchflowers.ru', 'Москва, ул. Складочная, д. 1'),
    ('ООО «ЭкваРоза»',          '7712345678',   '+74957770202', 'sales@ecuarosa.ru',     'Москва, Рябиновая ул., д. 44'),
    ('ООО «ФлораПак»',          '7809876543',   '+78127770303', 'info@florapack.ru',     'Санкт-Петербург, ул. Салова, д. 27'),
    ('ИП Зеленин А. В.',        '780512345678', '+79217770404', 'zelenin@greenhouse.ru', 'Ленинградская обл., Всеволожск');

INSERT INTO supplier_material (supplier_id, material_id, price, lead_days) VALUES
    (2, 1, 95, 2), (2, 2, 95, 2), (2, 3, 70, 2),
    (1, 1, 110, 1), (1, 2, 105, 1), (1, 3, 75, 1), (1, 4, 45, 1), (1, 5, 260, 2),
    (1, 6, 80, 1), (1, 7, 120, 1), (1, 8, 390, 2), (1, 9, 60, 1),
    (4, 10, 70, 1), (4, 11, 55, 1), (4, 12, 40, 1), (4, 18, 1300, 3), (4, 19, 2200, 3),
    (3, 13, 25, 2), (3, 14, 30, 2), (3, 15, 450, 3), (3, 16, 20, 2), (3, 17, 90, 2), (3, 20, 35, 2);

INSERT INTO product (name, category_id, description, assembly_minutes) VALUES
    ('Красная классика',        1, '25 красных роз в крафт-бумаге',                  25),
    ('Белое облако',            1, '15 белых роз в матовой плёнке',                  20),
    ('Тюльпаны весны',          1, '21 жёлтый тюльпан',                              15),
    ('Нежность',                2, 'Пионы, кустовые розы, эустома и эвкалипт',       35),
    ('Прованс',                 2, 'Эустома, альстромерия и писташ',                 30),
    ('Шляпная коробка «Люкс»',  5, 'Розы и гортензия во флористической пене',        45),
    ('Букет невесты',           3, 'Белые розы и пионы с рускусом',                  60),
    ('Бутоньерка',              3, 'Кустовая роза с рускусом',                       10),
    ('Орхидея фаленопсис',      4, 'Орхидея в горшке в подарочной упаковке',          5),
    ('Монстера',                4, 'Монстера в горшке',                               5),
    ('Солнечные хризантемы',    1, '9 одноголовых хризантем',                        15),
    ('Голубая лагуна',          2, 'Гортензия, белые розы и эвкалипт',               40);

INSERT INTO product_material (product_id, material_id, quantity) VALUES
    (1, 1, 25), (1, 13, 2), (1, 16, 1),
    (2, 2, 15), (2, 14, 2), (2, 16, 1),
    (3, 4, 21), (3, 13, 2), (3, 16, 1),
    (4, 5, 5), (4, 3, 3), (4, 7, 3), (4, 10, 3), (4, 14, 2), (4, 16, 1),
    (5, 7, 5), (5, 9, 5), (5, 11, 3), (5, 13, 2), (5, 16, 1),
    (6, 1, 15), (6, 3, 5), (6, 8, 1), (6, 17, 1), (6, 15, 1), (6, 16, 1),
    (7, 2, 11), (7, 5, 5), (7, 12, 3), (7, 16, 2),
    (8, 3, 1), (8, 12, 1), (8, 16, 0.5),
    (9, 18, 1), (9, 14, 1), (9, 16, 1),
    (10, 19, 1),
    (11, 6, 9), (11, 13, 1), (11, 16, 1),
    (12, 8, 3), (12, 2, 7), (12, 10, 5), (12, 14, 3), (12, 16, 1);

-- Ассортимент магазинов: у каждого свой набор позиций и своя наценка
INSERT INTO shop_product (shop_id, product_id, price)
SELECT s.shop_id, p.product_id, round(b.base * s.k / 10) * 10
  FROM (VALUES (1, 4500), (2, 3300), (3, 2900), (4, 5200), (5, 3900), (6, 7900),
               (7, 6500), (8, 900), (9, 3500), (10, 4900), (11, 1900), (12, 6200)) b(product_id, base)
  JOIN product p USING (product_id)
  CROSS JOIN (VALUES (1, 1.10), (2, 1.15), (3, 0.95), (4, 1.05), (5, 1.00), (6, 1.05)) s(shop_id, k)
 WHERE NOT (s.shop_id = 3 AND p.product_id IN (7, 8, 12))      -- павильон: без свадебных и авторских премиум
   AND NOT (s.shop_id = 4 AND p.product_id IN (7, 8))          -- островок в ТЦ: без свадебных
   AND NOT (s.shop_id = 2 AND p.product_id IN (3, 11));        -- студия: без простых монобукетов

-- Склад: партии с разной датой поступления (одним оператором, чтобы
-- триггеры пересчёта увидели все партии сразу)
-- срок свежести партии = дата поступления + срок годности материала
INSERT INTO stock_batch (shop_id, material_id, supplier_id, received_at, expires_on,
                         qty_received, qty_left, unit_cost)
SELECT v.shop_id, v.material_id, v.supplier_id, now() - make_interval(days => v.age_days),
       (now() - make_interval(days => v.age_days))::date + m.shelf_life_days,
       v.qty, v.qty, v.cost
  FROM (VALUES
    -- Тверская: всё в достатке, часть роз скоро истекает
    (1, 1, 2, 8, 120, 95), (1, 1, 1, 1, 100, 110), (1, 2, 2, 2, 100, 95), (1, 3, 2, 2, 60, 70),
    (1, 4, 1, 1, 80, 45), (1, 5, 1, 1, 40, 260), (1, 6, 1, 3, 50, 80), (1, 7, 1, 2, 40, 120),
    (1, 8, 1, 1, 12, 390), (1, 9, 1, 2, 40, 60), (1, 10, 4, 2, 40, 70), (1, 11, 4, 2, 30, 55),
    (1, 12, 4, 3, 40, 40), (1, 13, 3, 30, 100, 25), (1, 14, 3, 30, 100, 30), (1, 15, 3, 30, 15, 450),
    (1, 16, 3, 30, 200, 20), (1, 17, 3, 30, 30, 90), (1, 18, 4, 10, 8, 1300), (1, 19, 4, 10, 5, 2200),
    (1, 20, 3, 30, 100, 35),
    -- Арбат (студия): авторские и свадебные
    (2, 1, 2, 2, 80, 95), (2, 2, 2, 2, 90, 95), (2, 3, 2, 2, 60, 70), (2, 5, 1, 1, 50, 260),
    (2, 7, 1, 1, 40, 120), (2, 8, 1, 1, 10, 390), (2, 9, 1, 1, 30, 60), (2, 10, 4, 1, 30, 70),
    (2, 11, 4, 1, 20, 55), (2, 12, 4, 1, 40, 40), (2, 13, 3, 20, 60, 25), (2, 14, 3, 20, 80, 30),
    (2, 15, 3, 20, 10, 450), (2, 16, 3, 20, 150, 20), (2, 17, 3, 20, 20, 90), (2, 18, 4, 5, 4, 1300),
    (2, 19, 4, 5, 3, 2200), (2, 20, 3, 20, 50, 35),
    -- Сокольники (павильон): монобукеты; тюльпанов мало — сработает автозаявка
    (3, 1, 2, 3, 100, 95), (3, 2, 2, 3, 60, 95), (3, 3, 2, 3, 30, 70), (3, 4, 1, 4, 22, 45),
    (3, 5, 1, 2, 20, 260), (3, 6, 1, 2, 60, 80), (3, 7, 1, 2, 30, 120), (3, 8, 1, 2, 6, 390),
    (3, 9, 1, 2, 40, 60), (3, 10, 4, 2, 30, 70), (3, 11, 4, 2, 20, 55), (3, 13, 3, 30, 80, 25),
    (3, 14, 3, 30, 60, 30), (3, 15, 3, 30, 6, 450), (3, 16, 3, 30, 100, 20), (3, 17, 3, 30, 10, 90),
    (3, 18, 4, 10, 4, 1300), (3, 19, 4, 10, 2, 2200), (3, 20, 3, 30, 40, 35),
    -- ТЦ «Европейский»: гортензия просрочена -> «Шляпная коробка» и «Голубая лагуна» недоступны
    (4, 1, 2, 2, 80, 95), (4, 2, 2, 2, 60, 95), (4, 3, 2, 2, 30, 70), (4, 4, 1, 1, 50, 45),
    (4, 5, 1, 1, 20, 260), (4, 6, 1, 1, 40, 80), (4, 7, 1, 1, 30, 120), (4, 8, 1, 12, 6, 390),
    (4, 9, 1, 1, 30, 60), (4, 10, 4, 1, 30, 70), (4, 11, 4, 1, 20, 55), (4, 13, 3, 20, 60, 25),
    (4, 14, 3, 20, 60, 30), (4, 15, 3, 20, 6, 450), (4, 16, 3, 20, 100, 20), (4, 17, 3, 20, 10, 90),
    (4, 18, 4, 10, 3, 1300), (4, 19, 4, 10, 2, 2200), (4, 20, 3, 20, 40, 35),
    -- Невский: пионов нет -> «Нежность» и «Букет невесты» недоступны
    (5, 1, 2, 2, 100, 95), (5, 2, 2, 2, 80, 95), (5, 3, 2, 2, 40, 70), (5, 4, 1, 1, 60, 45),
    (5, 6, 1, 1, 50, 80), (5, 7, 1, 1, 30, 120), (5, 8, 1, 1, 8, 390), (5, 9, 1, 1, 30, 60),
    (5, 10, 4, 1, 30, 70), (5, 11, 4, 1, 20, 55), (5, 12, 4, 1, 20, 40), (5, 13, 3, 20, 60, 25),
    (5, 14, 3, 20, 60, 30), (5, 15, 3, 20, 8, 450), (5, 16, 3, 20, 120, 20), (5, 17, 3, 20, 12, 90),
    (5, 18, 4, 10, 4, 1300), (5, 19, 4, 10, 2, 2200), (5, 20, 3, 20, 40, 35),
    -- Петроградская
    (6, 1, 2, 2, 60, 95), (6, 2, 2, 2, 60, 95), (6, 3, 2, 2, 30, 70), (6, 4, 1, 1, 40, 45),
    (6, 6, 1, 1, 30, 80), (6, 7, 1, 1, 20, 120), (6, 8, 1, 1, 6, 390), (6, 9, 1, 1, 20, 60),
    (6, 10, 4, 1, 20, 70), (6, 11, 4, 1, 15, 55), (6, 12, 4, 1, 15, 40), (6, 13, 3, 20, 40, 25),
    (6, 14, 3, 20, 40, 30), (6, 15, 3, 20, 5, 450), (6, 16, 3, 20, 80, 20), (6, 17, 3, 20, 8, 90),
    (6, 18, 4, 10, 2, 1300), (6, 19, 4, 10, 1, 2200), (6, 20, 3, 20, 30, 35)
  ) v(shop_id, material_id, supplier_id, age_days, qty, cost)
  JOIN material m USING (material_id);

-- журнал прихода
INSERT INTO stock_movement (batch_id, kind, quantity, moved_at)
SELECT batch_id, 'receipt', qty_received, received_at FROM stock_batch;

-- доступность позиций: по каждому материалу техкарты непросроченного остатка хватает
UPDATE shop_product sp
   SET is_available = NOT EXISTS (
       SELECT 1 FROM product_material pm
        WHERE pm.product_id = sp.product_id
          AND pm.quantity > (SELECT coalesce(sum(b.qty_left), 0) FROM stock_batch b
                              WHERE b.shop_id = sp.shop_id AND b.material_id = pm.material_id
                                AND (b.expires_on IS NULL OR b.expires_on >= current_date)));

-- заявки на закупку по материалам, остаток которых ниже минимального
INSERT INTO purchase_request (shop_id, material_id, quantity, supplier_id, is_auto, comment)
SELECT s.shop_id, s.material_id, greatest(m.min_stock * 2 - s.stock, 1),
       (SELECT sm.supplier_id FROM supplier_material sm
         WHERE sm.material_id = s.material_id ORDER BY sm.price LIMIT 1),
       true, format('Создана автоматически: остаток %s ниже минимального %s', s.stock, m.min_stock)
  FROM (SELECT shop_id, material_id,
               coalesce(sum(qty_left) FILTER (WHERE expires_on IS NULL OR expires_on >= current_date), 0) AS stock
          FROM stock_batch GROUP BY shop_id, material_id) s
  JOIN material m USING (material_id)
 WHERE s.stock < m.min_stock
 ORDER BY s.shop_id, s.material_id;

-- ---------------------------------------------------------------------
-- Клиенты
-- ---------------------------------------------------------------------
INSERT INTO customer (full_name, phone, email) VALUES
    ('Андреев Сергей Николаевич',   '+79031000001', 'andreev@mail.ru'),
    ('Борисова Екатерина Олеговна', '+79031000002', 'borisova@yandex.ru'),
    ('Васильев Павел Андреевич',    '+79031000003', NULL),
    ('Голубева Марина Игоревна',    '+79031000004', 'golubeva@gmail.com'),
    ('Дмитриев Олег Викторович',    '+79031000005', NULL),
    ('Ершова Анастасия Павловна',   '+79031000006', 'ershova@mail.ru'),
    ('Жуков Роман Сергеевич',       '+79031000007', NULL),
    ('Зайцева Полина Дмитриевна',   '+79031000008', 'zaytseva@yandex.ru'),
    ('Ильин Константин Юрьевич',    '+79031000009', NULL),
    ('Калинина Вероника Алексеевна','+79031000010', 'kalinina@gmail.com'),
    ('Ларионов Денис Петрович',     '+79211000101', NULL),
    ('Макарова Ольга Сергеевна',    '+79211000102', 'makarova@mail.ru'),
    ('Никитин Артур Валерьевич',    '+79211000103', NULL),
    ('Осипова Дарья Романовна',     '+79211000104', 'osipova@yandex.ru'),
    ('Петров Иван Иванович',        '+79211000105', NULL);

-- ---------------------------------------------------------------------
-- История заказов за 75 дней (для отчётов). Генерация детерминирована.
-- ---------------------------------------------------------------------
SELECT setseed(0.2026);

-- профиль флориста: скорость (факт/норматив), вероятность опоздания, базовая оценка
CREATE TEMP TABLE florist_profile (employee_id int, speed numeric, late_p numeric, rating numeric);
INSERT INTO florist_profile VALUES
    (6, 0.85, 0.03, 4.8), (7, 1.05, 0.10, 4.4), (8, 0.95, 0.05, 4.7), (9, 1.00, 0.08, 4.5),
    (10, 1.45, 0.35, 3.6), (11, 0.95, 0.06, 4.6), (12, 1.10, 0.12, 4.3), (20, 0.90, 0.05, 4.7);

CREATE TEMP TABLE gen AS
SELECT n,
       shop_id,
       CASE WHEN shop_id >= 5 THEN 11 + floor(random() * 5)::int ELSE 1 + floor(random() * 10)::int END AS customer_id,
       CASE WHEN random() < 0.35 THEN 'delivery' ELSE 'pickup' END::order_kind AS kind,
       (current_date - (1 + floor(random() * 75))::int)
           + make_interval(hours => 11 + floor(random() * 8)::int, mins => 30 * floor(random() * 2)::int) AS due_at,
       random() < 0.07 AS cancelled
  FROM (SELECT n, (ARRAY[1,1,1,2,2,3,3,4,4,5,5,6])[1 + floor(random() * 12)::int] AS shop_id
          FROM generate_series(1, 420) n) x;

INSERT INTO orders (order_id, shop_id, customer_id, created_by, kind, created_at, due_at, status,
                    florist_id, courier_id, delivery_address, card_text)
SELECT g.n, g.shop_id, g.customer_id, sel.employee_id, g.kind,
       g.due_at - make_interval(hours => 2 + (g.n % 46)), g.due_at,
       CASE WHEN g.cancelled THEN 'cancelled' ELSE 'completed' END::order_status,
       fl.employee_id,
       CASE WHEN g.kind = 'delivery' THEN cr.employee_id END,
       CASE WHEN g.kind = 'delivery' THEN 'ул. Тестовая, д. ' || (g.n % 90 + 1) || ', кв. ' || (g.n % 150 + 1) END,
       CASE WHEN g.n % 4 = 0 THEN 'С любовью!' END
  FROM gen g
  CROSS JOIN LATERAL (SELECT es.employee_id FROM employee_shop es JOIN employee e USING (employee_id)
                       WHERE es.shop_id = g.shop_id AND e.position_id IN (3, 5)
                       ORDER BY random() + g.n * 0 LIMIT 1) sel
  CROSS JOIN LATERAL (SELECT es.employee_id FROM employee_shop es JOIN employee e USING (employee_id)
                       WHERE es.shop_id = g.shop_id AND e.position_id = 4
                       ORDER BY random() + g.n * 0 LIMIT 1) fl
  LEFT JOIN LATERAL (SELECT es.employee_id FROM employee_shop es JOIN employee e USING (employee_id)
                      WHERE es.shop_id = g.shop_id AND e.position_id = 6
                      ORDER BY random() + g.n * 0 LIMIT 1) cr ON true;

SELECT setval('orders_order_id_seq', (SELECT max(order_id) FROM orders));

-- Позиции: 1–2 разные позиции из ассортимента магазина
-- цена фиксируется из ассортимента магазина
INSERT INTO order_item (order_id, product_id, quantity, unit_price)
SELECT o.order_id, p.product_id, CASE WHEN random() < 0.1 THEN 2 ELSE 1 END, p.price
  FROM orders o
  CROSS JOIN LATERAL (SELECT sp.product_id, sp.price FROM shop_product sp
                       WHERE sp.shop_id = o.shop_id
                       ORDER BY random() + o.order_id * 0
                       LIMIT CASE WHEN o.order_id % 5 < 2 THEN 2 ELSE 1 END) p;

-- Время сборки и выдачи в соответствии с профилем флориста
UPDATE orders o
   SET assembly_started_at  = t.finish - make_interval(mins => round(t.norm * fp.speed * (0.85 + random() * 0.3))::int),
       assembly_finished_at = t.finish,
       completed_at = CASE WHEN o.status = 'completed'
                           THEN o.due_at + make_interval(mins => (-30 + floor(random() * 34))::int) END
  FROM (SELECT o2.order_id, sum(p.assembly_minutes * oi.quantity) AS norm,
               o2.due_at - CASE WHEN o2.kind = 'delivery' THEN interval '60 min' ELSE interval '0' END
                         - make_interval(mins => (5 + floor(random() * 40))::int) AS finish
          FROM orders o2 JOIN order_item oi USING (order_id) JOIN product p USING (product_id)
         GROUP BY o2.order_id) t,
       florist_profile fp
 WHERE o.order_id = t.order_id AND fp.employee_id = o.florist_id AND o.status = 'completed';

-- Опоздания: часть заказов собрана позже срока (вероятность зависит от флориста)
UPDATE orders o
   SET assembly_finished_at = o.assembly_finished_at + make_interval(mins => 50 + floor(random() * 40)::int),
       assembly_started_at  = o.assembly_started_at  + make_interval(mins => 50),
       completed_at = CASE WHEN o.status = 'completed'
                           THEN o.completed_at + make_interval(mins => 60 + floor(random() * 30)::int) END
  FROM florist_profile fp
 WHERE fp.employee_id = o.florist_id AND o.status = 'completed'
   AND random() + o.order_id * 0 < fp.late_p;   -- «+ order_id*0» не даёт планировщику вычислить random() один раз на флориста

-- Оценки клиентов (около 65 % выполненных заказов)
INSERT INTO feedback (order_id, rating, comment, created_at)
SELECT o.order_id,
       greatest(1, least(5, round(fp.rating + (random() - 0.5) * 1.6
                          - CASE WHEN o.completed_at > o.due_at + interval '30 min' THEN 1 ELSE 0 END)))::smallint,
       NULL, o.completed_at + interval '3 hours'
  FROM orders o JOIN florist_profile fp ON fp.employee_id = o.florist_id
 WHERE o.status = 'completed' AND random() < 0.65;

UPDATE feedback SET comment = CASE
         WHEN rating = 5 THEN 'Очень красивый букет, спасибо!'
         WHEN rating = 4 THEN 'Хорошо, но немного задержали'
         WHEN rating <= 3 THEN 'Ожидали другую цветовую гамму'
       END
 WHERE order_id % 3 = 0;

-- ---------------------------------------------------------------------
-- Активные заказы (на завтра).
-- Студия на Арбате: 1 флорист, 1 рабочее место — плотная загрузка,
-- на которой на этапе 5 демонстрируется подбор альтернатив.
-- ---------------------------------------------------------------------
CREATE TEMP TABLE active_order (n int, shop_id int, phone text, created_by int, kind order_kind,
                                due interval, status order_status, address text, palette text,
                                card text, wishes text, items jsonb, excl int[], order_id bigint);
INSERT INTO active_order VALUES
    (1, 2, '+79031000004', 13, 'pickup',   '12 hours', 'accepted', NULL, 'белый и пудровый', NULL,
        'Свадьба в 13:00, букет и дублёр для броска', '[{"product_id": 7, "qty": 2}]', '{3}'),
    (2, 2, '+79031000006', 13, 'pickup',   '14 hours', 'new', NULL, 'розовая гамма', 'С днём рождения!',
        NULL, '[{"product_id": 4, "qty": 2}]', NULL),
    (3, 2, '+79031000008', 3,  'delivery', '17 hours', 'new', 'ул. Пречистенка, д. 10, кв. 5', NULL,
        'Поздравляю!', NULL, '[{"product_id": 6, "qty": 2}]', NULL),
    (4, 1, '+79031000001', 13, 'delivery', '11 hours', 'accepted', 'ул. Тверская, д. 28, кв. 12', 'красная',
        'Любимой маме', 'Позвонить за 30 минут', '[{"product_id": 1, "qty": 1}, {"product_id": 9, "qty": 1}]', NULL),
    (5, 1, '+79031000002', 13, 'pickup',   '15 hours', 'new', NULL, 'голубая', NULL,
        'Без эвкалипта, аллергия', '[{"product_id": 12, "qty": 1}]', '{10}'),
    (6, 3, '+79031000005', 14, 'pickup',   '10 hours', 'new', NULL, NULL, NULL, NULL,
        '[{"product_id": 11, "qty": 1}]', NULL),
    (7, 5, '+79211000102', 16, 'delivery', '13 hours', 'accepted', 'Литейный пр., д. 5, кв. 7', NULL,
        'С юбилеем!', NULL, '[{"product_id": 2, "qty": 1}]', NULL);

UPDATE active_order SET order_id = (SELECT max(order_id) FROM orders) + n;
SELECT setval('orders_order_id_seq', (SELECT max(order_id) FROM active_order));

INSERT INTO orders (order_id, shop_id, customer_id, created_by, kind, created_at, due_at, status,
                    delivery_address, color_palette, card_text, wishes)
SELECT a.order_id, a.shop_id, c.customer_id, a.created_by, a.kind, now() - interval '2 hours',
       date_trunc('day', now()) + interval '1 day' + a.due, a.status,
       a.address, a.palette, a.card, a.wishes
  FROM active_order a JOIN customer c ON c.phone = a.phone;

INSERT INTO order_item (order_id, product_id, quantity, unit_price)
SELECT a.order_id, (i->>'product_id')::int, (i->>'qty')::int, sp.price
  FROM active_order a
  CROSS JOIN jsonb_array_elements(a.items) i
  JOIN shop_product sp ON sp.shop_id = a.shop_id AND sp.product_id = (i->>'product_id')::int;

INSERT INTO order_exclusion (order_id, material_id)
SELECT order_id, unnest(excl) FROM active_order WHERE excl IS NOT NULL;

-- Журнал статусов: создание заказа и его текущий статус
INSERT INTO order_status_log (order_id, old_status, new_status, changed_at, changed_by, db_user)
SELECT order_id, NULL::order_status, 'new'::order_status, created_at, created_by, 'import' FROM orders
UNION ALL
SELECT order_id, 'new'::order_status, status, coalesce(completed_at, created_at + interval '10 min'), created_by, 'import'
  FROM orders WHERE status <> 'new'
 ORDER BY 1, 4;

-- Заявки на закупку от флористов
INSERT INTO purchase_request (shop_id, material_id, quantity, supplier_id, requested_by, comment) VALUES
    (2, 5, 30, 1, 8,  'Пионы под свадебные заказы на выходные'),
    (5, 5, 25, 1, 11, 'Пионов нет — клиенты спрашивают «Нежность»');

-- ---------------------------------------------------------------------
-- Учётные записи пользователей ИС.
-- Пароли хранятся ТОЛЬКО в виде bcrypt-хешей (pgcrypto: crypt(пароль, gen_salt('bf', 10))).
-- Хеши вычислены заранее, поэтому открытых паролей в скрипте нет.
-- seller.mikhailova — самостоятельная регистрация, ждёт активации администратором.
-- ---------------------------------------------------------------------
INSERT INTO app_user (employee_id, login, password_hash, is_active) VALUES
    ( 1, 'admin',             '$2a$10$zFTFjnSHMrTMwSXQX26zjusYgln3OilOh8Hc8U8I3OnNWnfiep2xa', true),
    ( 2, 'analyst',           '$2a$10$YVVrA48QT3XhAikRjTzxpe99Rq2cv3mc1XyPPSo5wPtYtNP0/ozuK', true),
    ( 3, 'manager.popova',    '$2a$10$WBHNGsLZKncR6srAyZ6pOunETcM5RCzW7WAHxrV0YfWiYFKoQv1KO', true),
    ( 4, 'manager.volkov',    '$2a$10$Qdby.Fs/8Lp0oMOrj7U1BeSoLwiZ7Tt4GktPR1EbyvllDqPBr3WSu', true),
    ( 5, 'manager.sokolova',  '$2a$10$a9tOqzxnKZySjz2DQ3ZWXOMlhLuSaPZNCrYNJrBkRWSsVkX88Qr6y', true),
    ( 6, 'florist.morozova',  '$2a$10$NOh5vN08CC80wwSDDfF26uoTM3KTXPDRmYWQgzYrLxxvpCm0sXDz2', true),
    ( 8, 'florist.lebedeva',  '$2a$10$HxQqkOG6InG.DCMGqlwz7u3nuyupLqdkSQPrZOEJy41Izy4EKQMiC', true),
    (13, 'seller.semenov',    '$2a$10$Q2ZkS6.3Hqz5IrZ7SjA8tOLQlGQaIagZ6Ws4pD.bzQ7xQwbVIT8TO', true),
    (16, 'seller.belov',      '$2a$10$kuCZ3l0PavJYKnY6n0mtVODq8BgxBNc1.ePXd551GmuSfiTBiacXC', true),
    (15, 'seller.mikhailova', '$2a$10$EnabebVHySh/JfbSOg6MD.yicAtcgWcsMyyeJrzId/SPIj3XJlg56', false);
