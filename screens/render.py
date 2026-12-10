"""Оформляет вывод psql из out/*.txt в PNG в виде окна терминала (report/img/scr_*.png)."""
import html
import pathlib
import re
import sys

from playwright.sync_api import sync_playwright

HERE = pathlib.Path(__file__).parent
OUT = HERE / "out"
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
.p {{ color: #1d1d1d; font-weight: bold; }}
.e {{ color: #b3261e; }}
.h {{ color: #1f5fa8; font-weight: bold; }}
</style></head><body><div class="win" id="w"><div class="bar"><span class="dots">
<i style="background:#ff5f57"></i><i style="background:#febc2e"></i><i style="background:#28c840"></i></span>
postgres — psql — flower_shop — 5434</div><pre>{body}</pre></div></body></html>"""


def clean(text):
    text = text.replace("\r", "")
    text = re.sub(r"^(\^D)?[\x04\x08]*", "", text)    # служебные символы script(1)
    text = re.sub(r"[\x00-\x08\x0b-\x1f]", "", text)
    return text.rstrip() + "\n"


def colorize(line):
    esc = html.escape(line)
    if line.startswith("==="):
        return f'<span class="h">{esc}</span>'
    if re.match(r"^(psql:\S+ )?(ERROR|DETAIL|HINT):", line):
        return f'<span class="e">{esc}</span>'
    return esc


def main(files):
    IMG.mkdir(parents=True, exist_ok=True)
    with sync_playwright() as pw:
        br = pw.chromium.launch(channel="chrome")
        page = br.new_page(device_scale_factor=2, viewport={"width": 1600, "height": 1000})
        for txt in files:
            name = txt.stem                                   # например 3_anomalies
            text = clean(txt.read_text(encoding="utf-8", errors="replace"))
            text = re.sub(r"=== СКРИНШОТ \d+\. ", "=== ", text)
            lines = [f'<span class="p">flower_shop=# \\i {name}.sql</span>']
            lines += [colorize(l) for l in text.split("\n")]
            lines.append('<span class="p">flower_shop=# </span>')
            page.set_content(PAGE.format(body="\n".join(lines)))
            out = IMG / f"scr_{name}.png"
            page.locator("#w").screenshot(path=str(out))
            print(out.name)
        br.close()


if __name__ == "__main__":
    src = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else OUT
    main(sorted(src.glob("[1-9]_*.txt")))
