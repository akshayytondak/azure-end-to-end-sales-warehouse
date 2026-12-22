"""Works out what the warehouse should hold, straight from the source files, and compares every sale.

This is written separately from the SQL on purpose. If both agree, the SQL is very likely right.
Usage: compare.py warehouse.txt file1.csv file2.csv ...   (files in the order they were loaded)
"""
import csv, datetime, sys
from collections import defaultdict
from decimal import Decimal, InvalidOperation

FIRST, LAST = "1900-01-01", "9999-12-31"

def money(text):
    return Decimal(text).quantize(Decimal("0.0001"))

def is_good(r):
    try:
        datetime.date.fromisoformat(r[2])
        return int(r[1]) > 0 and int(r[6]) > 0 and money(r[7]) >= 0 and money(r[8]) >= 0 and all(r[:6])
    except (ValueError, InvalidOperation):
        return False

def read(paths):
    sales = {}
    for path in paths:
        with open(path, encoding="utf-8", newline="") as f:
            for r in csv.reader(f):
                if r and is_good(r):
                    sales.setdefault((r[0], int(r[1])), r)
    return list(sales.values())

def price_versions(sales):
    """item -> list of [valid_from, valid_to, price]. A new version starts on the day a price changes."""
    days = defaultdict(dict)
    for r in sales:
        days[r[5]][r[2]] = money(r[7])
    result = {}
    for item, prices in days.items():
        versions = []
        for day in sorted(prices):
            if not versions:
                versions.append([FIRST, LAST, prices[day]])
            elif prices[day] != versions[-1][2]:
                versions[-1][1] = day
                versions.append([day, LAST, prices[day]])
        result[item] = versions
    return result

def expected(sales):
    versions = price_versions(sales)
    names = {}
    for r in sorted(sales, key=lambda r: (r[2], r[0])):
        names[r[4].strip().lower()] = r[3]
    rows = set()
    for r in sales:
        start, end, price = next(v for v in versions[r[5]] if v[0] <= r[2] < v[1])
        rows.add((r[0], int(r[1]), r[2], names[r[4].strip().lower()], r[5], start, end, price,
                  int(r[6]), money(r[7]), money(r[8])))
    return rows, versions

def main(warehouse, *paths):
    want, versions = expected(read(paths))
    got = []
    with open(warehouse, encoding="utf-8") as f:
        for line in f:
            if line.strip():
                c = line.rstrip("\r\n").split("|")
                got.append((c[0], int(c[1]), c[2], c[3], c[4], c[5], c[6], money(c[7]), int(c[8]), money(c[9]), money(c[10])))
    same = len(got) == len(want) and set(got) == want
    revenue = sum(r[8] * r[9] for r in got)
    changed = sum(len(v) > 1 for v in versions.values())
    print(f"  {len(got)} sales in the warehouse, {len(want)} expected, revenue {revenue:,.2f}")
    print(f"  {len(versions)} products, {changed} with a price change: {'every row matches' if same else 'WRONG'}")
    if not same:
        print("  only in warehouse:", sorted(set(got) - want)[:2], "\n  only in source:", sorted(want - set(got))[:2])
    return 0 if same else 1

if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:]))
