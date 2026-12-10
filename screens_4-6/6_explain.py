"""Этап 6: планы EXPLAIN ANALYZE «до/после» индексов на копии БД с 500 тыс. заказов.
Сохраняет вывод в out/6*_*.txt и сводку времени в out/6_timings.json."""
import importlib.util, json, pathlib, re, sys
import psycopg2

DSN = sys.argv[1] if len(sys.argv) > 1 else "host=127.0.0.1 port=5432 user=postgres"
HERE = pathlib.Path(__file__).parent
spec = importlib.util.spec_from_file_location("bench", HERE.parent / "sql" / "07_benchmark.py")
bench = importlib.util.module_from_spec(spec); spec.loader.exec_module(bench)
OUT = HERE / "out"; OUT.mkdir(exist_ok=True)

SHOW = {   # запрос -> (имя файла, индекс, подпись)
    "Загрузка магазина: активные заказы на дату (fn_check_capacity)": ("61_capacity", "idx_orders_active_shop_due"),
    "История заказов клиента": ("62_customer", "idx_orders_customer"),
    "Поиск клиента по фрагменту ФИО": ("63_trgm", "idx_customer_name_trgm"),
}

admin = psycopg2.connect(DSN + " dbname=postgres"); admin.autocommit = True
with admin.cursor() as c:
    c.execute("DROP DATABASE IF EXISTS flower_bench")
    c.execute("CREATE DATABASE flower_bench TEMPLATE flower_shop")
conn = psycopg2.connect(DSN + " dbname=flower_bench"); conn.autocommit = True
cur = conn.cursor()
cur.execute(bench.FILL)
cur.execute("SELECT pg_get_indexdef(i.indexrelid) FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid "
            "WHERE c.relname = ANY(%s)", (bench.INDEXES,))
defs = [r[0] for r in cur.fetchall()]
cur.execute("SELECT count(*) FROM orders"); n_orders = cur.fetchone()[0]


def plan(sql):
    for _ in range(3):                       # прогрев кеша
        cur.execute("EXPLAIN ANALYZE " + sql); cur.fetchall()
    cur.execute("EXPLAIN (ANALYZE, BUFFERS) " + sql)
    lines = [r[0] for r in cur.fetchall()]
    best = min(float(re.search(r"Execution Time: ([\d.]+)", (cur.execute("EXPLAIN ANALYZE " + sql) or cur.fetchall())[-1][0]).group(1))
               for _ in range(4))
    return lines, best


res = {}
for name in bench.INDEXES:
    cur.execute(f"DROP INDEX {name}")
cur.execute("ANALYZE")
for title, sql in bench.QUERIES.items():
    lines, t = plan(sql)
    res[title] = {"before": t}
    if title in SHOW:
        f, idx = SHOW[title]
        (OUT / f"{f}_before.txt").write_text(
            f"=== Этап 6: «{title}» — БЕЗ индекса {idx} ({n_orders:,} заказов) ===\n".replace(",", " ")
            + "EXPLAIN (ANALYZE, BUFFERS)\n" + sql.strip() + ";\n" + "\n".join(lines) + "\n", encoding="utf-8")
for d in defs:
    cur.execute(d)
cur.execute("ANALYZE")
for title, sql in bench.QUERIES.items():
    lines, t = plan(sql)
    res[title]["after"] = t
    if title in SHOW:
        f, idx = SHOW[title]
        (OUT / f"{f}_after.txt").write_text(
            f"=== Этап 6: «{title}» — С индексом {idx} ===\n"
            + "EXPLAIN (ANALYZE, BUFFERS)\n" + sql.strip() + ";\n" + "\n".join(lines) + "\n", encoding="utf-8")
(OUT / "6_timings.json").write_text(json.dumps({"orders": n_orders, "results": res}, ensure_ascii=False, indent=1))
for t, r in res.items():
    print(f"{r['before']:9.3f} -> {r['after']:8.3f} ms  x{r['before'] / r['after']:.0f}  {t}")
conn.close()
with admin.cursor() as c:
    c.execute("DROP DATABASE flower_bench")
