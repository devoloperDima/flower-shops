"""Оформляет вывод psql (out/*.txt) в PNG в виде окна терминала -> ../report/img/s46_*.png"""
import html
import pathlib
import re

from playwright.sync_api import sync_playwright

HERE = pathlib.Path(__file__).parent
IMG = HERE.parent / "report" / "img"
PAGE = """<!doctype html><html><head><meta charset="utf-8"><style>
body {{ margin: 0; padding: 16px; background: #fff; display: inline-block; }}
.win {{ border: 1px solid #c8c8c8; border-radius: 8px; overflow: hidden; display: inline-block;
        box-shadow: 0 2px 8px rgba(0,0,0,.12); }}
.bar {{ background: #ececec; border-bottom: 1px solid #d0d0d0; height: 26px; position: relative;
        font: 12px -apple-system, Helvetica, sans-serif; color: #444; text-align: center; line-height: 26px; }}
.dots {{ position: absolute; left: 10px; top: 8px; }}
.dots i {{ display: inline-block; width: 11px; height: 11px; border-radius: 50%; margin-right: 6px; }}
pre {{ margin: 0; padding: 10px 14px 12px; font: 12.5px/1.35 Menlo, Monaco, monospace; color: #1d1d1d;
       background: #fff; white-space: pre; }}
.p {{ font-weight: bold; }} .e {{ color: #b3261e; }} .h {{ color: #1f5fa8; font-weight: bold; }}
.k {{ color: #1d6b3a; font-weight: bold; }}
</style></head><body><div class="win" id="w"><div class="bar"><span class="dots">
<i style="background:#ff5f57"></i><i style="background:#febc2e"></i><i style="background:#28c840"></i></span>{title}</div><pre>{body}</pre></div></body></html>"""


def clean(t):
    t = t.replace("\r", "")
    t = re.sub(r"^(\^D)?[\x04\x08]*", "", t)          # служебные символы script(1)
    t = re.sub(r"[\x00-\x08\x0b-\x1f]", "", t)
    return t.rstrip("\n")


def color(line):
    e = html.escape(line)
    if line.startswith("==="):
        return f'<span class="h">{e}</span>'
    if re.match(r"^(psql:\S+ )?(ERROR|DETAIL|HINT):", line):
        return f'<span class="e">{e}</span>'
    if re.search(r"(Index Scan|Index Only Scan|Bitmap Index Scan|Seq Scan|Execution Time)", line):
        return f'<span class="k">{e}</span>'
    return e


def render(page, txt):
    name = txt.stem
    text = clean(txt.read_text(encoding="utf-8", errors="replace")).split("\n")
    text = [l for l in text if not l.startswith("===")]       # без заголовков «=== Этап … ===»
    if name.startswith("6"):                          # план EXPLAIN: показываем сам запрос с приглашением psql
        db = "flower_bench"
        rest = text
        i = next(k for k, l in enumerate(rest) if l.rstrip().endswith(";"))
        q = [f'<span class="p">{db}=# {html.escape(rest[0])}</span>'] + \
            [f'<span class="p">{db}-# {html.escape(l)}</span>' for l in rest[1:i + 1]]
        lines = q + [color(l) for l in rest[i + 1:]]
    else:
        db = "flower_shop"
        lines = [f'<span class="p">{db}=# \\i {name}.sql</span>'] + [color(l) for l in text]
    lines.append(f'<span class="p">{db}=# </span>')
    page.set_content(PAGE.format(title=f"psql — {db}", body="\n".join(lines)))
    out = IMG / f"s46_{name}.png"
    page.locator("#w").screenshot(path=str(out))
    return out


with sync_playwright() as pw:
    br = pw.chromium.launch(channel="chrome")
    pg = br.new_page(device_scale_factor=2, viewport={"width": 1800, "height": 1000})
    for f in sorted((HERE / "out").glob("[4-6]*.txt")):
        print(render(pg, f).name)
    br.close()
