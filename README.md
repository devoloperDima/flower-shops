# Сеть цветочных магазинов

Практические работы № 2–6 по дисциплине «Программные средства манипулирования данными», РТУ МИРЭА.

Мигаль Максим Андреевич, Черниговцев Дмитрий Сергеевич. Группа БСБО-53-24.

База данных PostgreSQL и веб-приложение Flask для учёта магазинов, сотрудников, ассортимента, складских остатков и заказов. Реализованы роли пользователей, политики RLS, обработка заказов, списание материалов по партиям, отчёты и экспорт в Excel.

## Файлы

| Путь | Содержание |
|---|---|
| [sql/01_schema.sql](sql/01_schema.sql) | Структура базы: 24 таблицы, ключи и ограничения |
| [sql/02_data.sql](sql/02_data.sql) | Тестовые данные |
| [sql/03_roles.sql](sql/03_roles.sql) | Роли и привилегии |
| [sql/04_security.sql](sql/04_security.sql) | Политики RLS и аутентификация |
| [sql/05_automation.sql](sql/05_automation.sql) | Функции, процедуры и триггеры |
| [sql/05_views_reports.sql](sql/05_views_reports.sql) | Представления и отчёты |
| [sql/06_indexes.sql](sql/06_indexes.sql) | Индексы |
| [sql/07_benchmark.py](sql/07_benchmark.py) | Замеры производительности |
| [app/](app/) | Код Flask и HTML-шаблоны |
| [screens/](screens/), [screens_4-6/](screens_4-6/) | SQL-сценарии проверок |
| [screens_4-6/out/](screens_4-6/out/) | Сохранённые результаты проверок |
| [tests/](tests/) | Регрессионные тесты |
| [report/img/](report/img/) | ER-диаграмма и скриншоты |

## Запуск

Требования: PostgreSQL с расширениями `pgcrypto` и `pg_trgm`, клиент `psql`, Python 3.10+ и `pip`. Развёртывание проверено на PostgreSQL 18. Команды приведены для macOS/Linux.

### База данных

Скрипт `run_all.sh` выполняется от пользователя `postgres` и создаёт базу `flower_shop` и роли PostgreSQL. **Существующая база `flower_shop` удаляется.** Для запуска нужен отдельный учебный экземпляр сервера.

```bash
git clone https://github.com/devoloperDima/flower-shops.git
cd flower-shops
sh sql/run_all.sh -h localhost -p 5432
```

Порт `5432` заменяется на порт установленного сервера. Для выполнения только этапов 1–3:

```bash
sh sql/run_all.sh 3 -h localhost -p 5432
```

Для работы веб-приложения нужны все шесть этапов.

### Веб-приложение

```bash
python3 -m venv .venv
source .venv/bin/activate
python -m pip install -r app/requirements.txt
export FLOWER_DSN='host=127.0.0.1 port=5432 dbname=flower_shop user=flower_app password=FlowerApp#2026'
export FLOWER_SECRET="$(python -c 'import secrets; print(secrets.token_hex(32))')"
python app/app.py
```

Адрес приложения: <http://127.0.0.1:5000>. Порт базы в `FLOWER_DSN` должен совпадать с портом сервера PostgreSQL. HTTP-порт задаётся переменной `PORT`, по умолчанию — `5000`.

### Обновление предыдущей версии

Миграция заменяет функции без удаления таблиц и данных. Применяется один раз к версии до исправлений от 11.12.2026:

```bash
psql -X -v ON_ERROR_STOP=1 -h localhost -p 5432 -U postgres -f sql/migrations/20261211_order_staff_access.sql
```

При установке с нуля миграция не требуется.

## Тестовые учётные записи

| Логин | Пароль | Роль |
|---|---|---|
| `admin` | `Admin2026` | Администратор |
| `analyst` | `Analyst2026` | Аналитик |
| `manager.popova`, `manager.volkov`, `manager.sokolova` | `Flower2026` | Менеджер |
| `florist.morozova`, `florist.lebedeva` | `Flower2026` | Флорист |
| `seller.semenov`, `seller.belov` | `Flower2026` | Продавец |
| `seller.mikhailova` | `Alina2026` | Продавец, ожидает активации |

Пароли предназначены для локальной учебной базы. Служебная роль подключения Flask — `flower_app`, пароль — `FlowerApp#2026`.

## Проверки

Тесты запускаются на отдельной развёрнутой базе с правами суперпользователя. Изменения каждого теста откатываются; во время выполнения таблицы могут блокироваться.

```bash
FLOWER_TEST_DSN='host=127.0.0.1 port=5432 dbname=flower_shop user=postgres' python -m unittest discover -s tests -v
```

Для замеров производительности используется копия `flower_bench` с дополнительными 500 тысячами заказов. Перед запуском должны быть закрыты подключения к `flower_shop`. Скрипт удаляет существующую `flower_bench`, а после успешного завершения удаляет созданную копию.

```bash
cd sql
python 07_benchmark.py 'host=127.0.0.1 port=5432 user=postgres'
```

Результаты сохраняются в [sql/benchmark.json](sql/benchmark.json). Время выполнения зависит от оборудования, версии PostgreSQL и состояния кеша.

Часть SQL-сценариев в `screens/` и `screens_4-6/` намеренно вызывает ошибки ограничений или доступа. `screens/capture.sh` настроен на macOS, PostgreSQL 18 и порт 5434.

## Особенности реализации

- `employee_shop.city_id` — денормализация для проверки совпадения города сотрудника и магазина двумя составными внешними ключами. Эта таблица нарушает 2НФ и 3НФ.
- При расчёте мощности учитывается занятость сотрудников в других филиалах. Если исполнитель ещё не назначен, общие сотрудники резервируются консервативно. Время переезда между магазинами не учитывается.
- Блокировка прямой роли через `NOLOGIN` запрещает новые подключения, но не завершает открытые сеансы.
