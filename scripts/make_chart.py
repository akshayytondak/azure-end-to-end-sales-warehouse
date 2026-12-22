"""Draws monthly revenue as an SVG. Usage: make_chart.py monthly_sales.csv out.svg"""
import csv, sys
from collections import defaultdict

W, H, LEFT, RIGHT, TOP, BOTTOM = 860, 380, 58, 12, 78, 46
FONT = 'font-family="system-ui, -apple-system, Segoe UI, sans-serif"'

def main(source, target):
    months = defaultdict(float)
    with open(source, encoding="utf-8") as f:
        for r in csv.reader(f):
            if len(r) == 5:
                months[r[0]] += float(r[4])
    keys = sorted(months)
    step = 500_000
    top = (int(max(months.values()) // step) + 1) * step
    base = H - BOTTOM
    y = lambda v: base - v / top * (base - TOP)
    slot = (W - LEFT - RIGHT) / len(keys)
    bar = min(24, slot - 4)
    out = [f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {W} {H}" role="img" aria-label="Monthly revenue">',
           f'<rect width="{W}" height="{H}" fill="#ffffff"/>',
           f'<text x="16" y="30" {FONT} font-size="17" font-weight="600" fill="#191919">Monthly revenue, {keys[0]} to {keys[-1]}</text>',
           f'<text x="16" y="51" {FONT} font-size="13" fill="#666666">Millions, from rpt.monthly_sales. Highest and lowest months are labelled.</text>']
    for v in range(0, top + 1, step):
        color = "#c2c2c2" if v == 0 else "#e7e7e7"
        out.append(f'<line x1="{LEFT}" x2="{W - RIGHT}" y1="{y(v):.1f}" y2="{y(v):.1f}" stroke="{color}"/>')
        out.append(f'<text x="{LEFT - 8}" y="{y(v) + 4:.1f}" {FONT} font-size="12" fill="#666666" text-anchor="end">{v / 1e6:.1f}</text>')
    marked = {max(keys, key=months.get), min(keys, key=months.get)}
    for i, k in enumerate(keys):
        x, h = LEFT + i * slot + (slot - bar) / 2, months[k]
        t = y(h)
        out.append(f'<path d="M{x:.1f} {base}V{t + 4:.1f}q0 -4 4 -4h{bar - 8:.1f}q4 0 4 4V{base}z" fill="#257de0"><title>{k}: {h:,.0f}</title></path>')
        if k in marked:
            out.append(f'<text x="{x + bar / 2:.1f}" y="{t - 7:.1f}" {FONT} font-size="12" fill="#191919" text-anchor="middle">{h / 1e6:.2f}</text>')
        if k[5:] in ("01", "07"):
            out.append(f'<text x="{x + bar / 2:.1f}" y="{base + 20}" {FONT} font-size="12" fill="#666666" text-anchor="middle">{k}</text>')
    out.append("</svg>")
    with open(target, "w", encoding="utf-8") as f:
        f.write("\n".join(out) + "\n")

if __name__ == "__main__":
    main(*sys.argv[1:])
