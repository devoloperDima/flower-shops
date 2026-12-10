"""Замер влияния индексов (раздел «Оптимизация» отчёта).

Создаёт копию БД flower_bench, наполняет её большим объёмом синтетических
данных, выполняет типовые запросы с EXPLAIN ANALYZE без индексов из
06_indexes.sql и с ними. Результат печатается и сохраняется в benchmark.json.

Запуск: python3 07_benchmark.py "host=127.0.0.1 port=5432 user=postgres"
"""
import json
import re
import sys

import psycopg2

DSN = sys.argv[1] if len(sys.argv) > 1 else "host=127.0.0.1 port=5432 user=postgres"

FILL = """
SET session_replication_role = replica;   -- массовая загрузка без триггеров
INSERT INTO customer (full_name, phone)
SELECT 'Клиент ' || g, '+7900' || lpad(g::text, 7, '0') FROM generate_series(1, 100000) g;

INSERT INTO orders (shop_id, customer_id, kind, created_at, due_at, status, florist_id,
                    assembly_started_at, assembly_finished_at, completed_at)
SELECT s, c, 'pickup', d - interval '3 hours', d,
       CASE WHEN g % 50 = 0 THEN 'new' WHEN g % 15 = 0 THEN 'cancelled' ELSE 'completed' END::order_status,
       CASE s WHEN 1 THEN 6 WHEN 2 THEN 8 WHEN 3 THEN 9 WHEN 4 THEN 10 WHEN 5 THEN 11 ELSE 12 END,
       d - interval '90 min', d - interval '60 min',
       CASE WHEN g % 50 <> 0 AND g % 15 <> 0 THEN d + interval '10 min' END
  FROM (SELECT g, 1 + g % 6 AS s, 16 + g % 100000 AS c,
               now() - make_interval(days => g % 1500) + make_interval(hours => g % 9) AS d
          FROM generate_series(1, 500000) g) x;

INSERT INTO order_item (order_id, product_id, quantity, unit_price)
SELECT order_id, 1 + order_id % 12, 1, 3000 FROM orders WHERE order_id > 428
UNION ALL
SELECT order_id, 1 + (order_id + 5) % 12, 1, 2500 FROM orders WHERE order_id > 428 AND order_id % 2 = 0;

INSERT INTO stock_batch (shop_id, material_id, received_at, expires_on, qty_received, qty_left)
SELECT 1 + g % 6, 1 + g % 20, now() - make_interval(days => g % 1000),
       (now() - make_interval(days => g % 1000))::date + 10, 50, CASE WHEN g % 1000 < 15 THEN 50 ELSE 0 END
  FROM generate_series(1, 300000) g;
SET session_replication_role = origin;
ANALYZE;
"""

INDEXES = [
    "idx_orders_customer", "idx_orders_florist", "idx_orders_active_shop_due", "idx_orders_shop_due",
    "idx_orders_completed_at", "idx_stock_batch_live", "idx_order_item_product", "idx_customer_name_trgm",
]

QUERIES = {
    "Загрузка магазина: активные заказы на дату (fn_check_capacity)":
        """SELECT order_id, due_at FROM orders
            WHERE shop_id = 2 AND status NOT IN ('completed','cancelled')
              AND due_at BETWEEN now() - interval '1 day' AND now() + interval '1 day'""",
    "Выручка магазинов за месяц (отчёт аналитика)":
        """SELECT o.shop_id, sum(oi.quantity * oi.unit_price)
             FROM orders o JOIN order_item oi USING (order_id)
            WHERE o.status = 'completed' AND o.completed_at >= now() - interval '30 days'
            GROUP BY o.shop_id""",
    "История заказов клиента":
        "SELECT * FROM orders WHERE customer_id = 54321 ORDER BY due_at DESC",
    "Остаток материала в магазине (fn_material_stock)":
        """SELECT coalesce(sum(qty_left), 0) FROM stock_batch
            WHERE shop_id = 3 AND material_id = 9 AND qty_left > 0
              AND (expires_on IS NULL OR expires_on >= current_date)""",
    "Последние 50 заказов магазина (список в интерфейсе)":
        "SELECT * FROM orders WHERE shop_id = 4 ORDER BY due_at DESC LIMIT 50",
    "Поиск клиента по фрагменту ФИО":
        "SELECT * FROM customer WHERE full_name ILIKE '%нт 7777%'",
}


def explain(cur, sql):
    cur.execute("EXPLAIN (ANALYZE, BUFFERS) " + sql)
    lines = [r[0] for r in cur.fetchall()]
    best = None
    for _ in range(4):   # берём лучшее из нескольких прогонов (прогретый кеш)
        cur.execute("EXPLAIN (ANALYZE) " + sql)
        t = float(re.search(r"Execution Time: ([\d.]+)", cur.fetchall()[-1][0]).group(1))
        best = t if best is None else min(best, t)
    plan = lines[0].strip()
    return best, plan


def main():
    admin = psycopg2.connect(DSN + " dbname=postgres")
    admin.autocommit = True
    with admin.cursor() as c:
        c.execute("DROP DATABASE IF EXISTS flower_bench")
        c.execute("CREATE DATABASE flower_bench TEMPLATE flower_shop")
    conn = psycopg2.connect(DSN + " dbname=flower_bench")
    conn.autocommit = True
    cur = conn.cursor()
    cur.execute(FILL)
    cur.execute("SELECT pg_get_indexdef(i.indexrelid) FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid "
                "WHERE c.relname = ANY(%s)", (INDEXES,))
    defs = [r[0] for r in cur.fetchall()]
    cur.execute("SELECT count(*) FROM orders"); n_orders = cur.fetchone()[0]

    res = {}
    for name in INDEXES:
        cur.execute(f"DROP INDEX {name}")
    cur.execute("ANALYZE")
    for title, sql in QUERIES.items():
        res[title] = {"before": explain(cur, sql)}
    for d in defs:
        cur.execute(d)
    cur.execute("ANALYZE")
    for title, sql in QUERIES.items():
        res[title]["after"] = explain(cur, sql)

    out = {"orders": n_orders, "results": res}
    for t, r in res.items():
        b, a = r["before"][0], r["after"][0]
        print(f"{t}\n  без индекса: {b:9.2f} мс  {r['before'][1]}\n  с индексом: {a:9.2f} мс  {r['after'][1]}"
              f"\n  ускорение ×{b / a:.0f}")
    json.dump(out, open("benchmark.json", "w"), ensure_ascii=False, indent=1)
    conn.close()
    with admin.cursor() as c:
        c.execute("DROP DATABASE flower_bench")


if __name__ == "__main__":
    main()
