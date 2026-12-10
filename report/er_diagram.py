"""Генерация ER-диаграммы из системного каталога PostgreSQL (graphviz)."""
import subprocess, sys
import psycopg2
DSN = sys.argv[1] if len(sys.argv) > 1 else "host=127.0.0.1 port=5432 dbname=flower_shop user=postgres"
conn = psycopg2.connect(DSN); cur = conn.cursor()
cur.execute("""SELECT c.relname, a.attname, format_type(a.atttypid, a.atttypmod), a.attnotnull,
       EXISTS (SELECT 1 FROM pg_constraint k WHERE k.conrelid=c.oid AND k.contype='p' AND a.attnum = ANY(k.conkey)),
       EXISTS (SELECT 1 FROM pg_constraint k WHERE k.conrelid=c.oid AND k.contype='f' AND a.attnum = ANY(k.conkey))
  FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace JOIN pg_attribute a ON a.attrelid=c.oid
 WHERE n.nspname='public' AND c.relkind='r' AND a.attnum>0 AND NOT a.attisdropped ORDER BY c.relname, a.attnum""")
tables = {}
for t, col, typ, nn, pk, fk in cur.fetchall():
    typ = typ.replace("character varying", "varchar").replace("timestamp with time zone", "timestamptz").replace("character", "char")
    tables.setdefault(t, []).append((col, typ, nn, pk, fk))
cur.execute("""SELECT c.relname, f.relname, k.conname FROM pg_constraint k JOIN pg_class c ON c.oid=k.conrelid
  JOIN pg_class f ON f.oid=k.confrelid WHERE k.contype='f' AND c.relnamespace='public'::regnamespace""")
fks = cur.fetchall()
groups = {"#e3f0e6": ["city","shop_format","shop","position","employee","employee_shop","app_user"],
          "#fbeedd": ["category","product","shop_product","product_material"],
          "#e6eef8": ["material_type","material","supplier","supplier_material","stock_batch","stock_movement","purchase_request"],
          "#f6e3ec": ["customer","orders","order_item","order_exclusion","order_status_log","feedback"]}
color = {t: c for c, ts in groups.items() for t in ts}
out = ['digraph ER { graph [rankdir=LR, splines=true, nodesep=0.35, ranksep=0.9, fontname="Helvetica", pad=0.3, dpi=170];',
       'node [shape=plaintext, fontname="Helvetica", fontsize=10]; edge [color="#555555", arrowhead=crow, arrowtail=tee, dir=both, penwidth=1.0];']
for t, cols in tables.items():
    rows = "".join(f'<tr><td align="left">{"🔑 " if pk else ""}{"<i>" if fk and not pk else ""}{"<b>" if pk else ""}{c}{"</b>" if pk else ""}{"</i>" if fk and not pk else ""}{" (FK)" if fk else ""}</td>'
                   f'<td align="left"><font color="#666666">{typ}{"" if nn else " ∅"}</font></td></tr>' for c, typ, nn, pk, fk in cols)
    out.append(f'{t} [label=<<table border="1" cellborder="0" cellspacing="0" cellpadding="3" bgcolor="white">'
               f'<tr><td colspan="2" bgcolor="{color.get(t,"#eeeeee")}"><b>{t}</b></td></tr>{rows}</table>>];')
seen = set()
for child, parent, name in fks:
    if (child, parent) in seen: continue
    seen.add((child, parent))
    out.append(f'{parent} -> {child};')
out.append("}")
open("report/er.dot", "w").write("\n".join(out))
subprocess.run(["dot", "-Tpng", "report/er.dot", "-o", "report/img/er_diagram.png"], check=True)
print(len(tables), "tables,", len(seen), "relations")
