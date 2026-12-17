"""Compare a ZHDB_DUMP_ALL=1 bench log with DuckDB on the original Parquet."""
import datetime
import math
import re
import sys
from pathlib import Path

import duckdb

parquet, log = sys.argv[1:3]
strict = sys.argv[3:] == ["--duckdb-regex"]
if sys.argv[3:] and not strict:
    raise SystemExit("expected PARQUET LOG [--duckdb-regex]")
db = duckdb.connect()
db.execute("SET threads=4")
db.execute("SET memory_limit='8GB'")
source = db.read_parquet(parquet)
source.create_view("raw_hits")
# The Athena file uses epoch days and seconds, unlike native Parquet dates.
casts = []
for name, kind in zip(source.columns, source.types):
    if str(kind) in ("UINT16", "INTEGER", "BIGINT", "UINTEGER", "USMALLINT"):
        if name.lower() == "eventdate":
            casts.append("DATE '1970-01-01' + EventDate::INTEGER AS EventDate")
        if name.lower() == "eventtime":
            casts.append("epoch_ms(EventTime::BIGINT * 1000) AS EventTime")
replace = " REPLACE (" + ", ".join(casts) + ")" if casts else ""
db.execute("CREATE VIEW hits AS SELECT *" + replace + " FROM raw_hits")
queries = (Path(__file__).resolve().parents[1] / "clickbench/zhdb/queries.sql").read_text().splitlines()


def same(x, y):
    if isinstance(y, datetime.datetime):
        if x == str(y):
            return True
        y = int(y.replace(tzinfo=datetime.timezone.utc).timestamp())
    if isinstance(y, float):
        return math.isclose(float(x), y, rel_tol=1e-9, abs_tol=1e-10)
    return x == (r"\N" if y is None else str(y))


def ties(number, query, rows, expected):
    # Check the complete row multiset against the unlimited result AND
    # require the same sequence of ORDER BY keys across the LIMIT boundary.
    keys = {8: 1, 9: 1, 10: 2, 11: 1, 12: 2, 13: 1, 14: 1, 15: 2, 16: 1, 17: 2, 19: 3, 22: 2, 23: 3,
            24: 4, 28: 1, 29: 1, 31: 2, 32: 2, 33: 2, 34: 1, 35: 2, 36: 4, 37: 1, 38: 1, 39: 1, 40: 5, 41: 2, 42: 2}
    if number not in keys and number not in (18, 25):
        return False
    if len(rows) != len(expected):
        return False
    if number in keys:
        k = keys[number]
        if any(not same(row[k], ref[k]) for row, ref in zip(rows, expected)):
            return False
    base = re.split(r" ORDER BY | LIMIT ", query.rstrip(";"), maxsplit=1)[0]
    if number == 25:
        # Recover the unprojected key for each rank before checking membership.
        expanded = query.replace("SELECT SearchPhrase", "SELECT SearchPhrase, EventTime")
        times = db.execute(expanded).fetchall()
        rows = [row + [str(int(t.replace(tzinfo=datetime.timezone.utc).timestamp()))]
                for row, (_, t) in zip(rows, times, strict=True)]
        base = expanded.split(" ORDER BY ")[0]
    db.execute(f"create or replace temp table actual as select * from ({base}) limit 0")
    types = [col[1] for col in db.execute("describe actual").fetchall()]
    def convert(x, kind):
        if x == r"\N":
            return None
        if kind.startswith("TIMESTAMP"):
            return datetime.datetime.fromtimestamp(int(x), datetime.timezone.utc).replace(tzinfo=None)
        return x
    values = [[convert(x, kind) for x, kind in zip(row, types, strict=True)] for row in rows]
    db.executemany("insert into actual values (" + ",".join("?" for _ in types) + ")", values)
    # Restrict high-cardinality grouping to requested group keys. Keep the
    # original unfiltered TopN above for the independent rank check.
    if number in (16, 17, 18, 19, 32, 33, 34):
        key = query.split()[1].rstrip(",")
        prefix, group = base.split(" GROUP BY ")
        conjunction = " AND " if " WHERE " in prefix else " WHERE "
        base = f"{prefix}{conjunction}{key} IN (SELECT {key} FROM actual) GROUP BY {group}"
    if number == 25:
        base += " AND SearchPhrase IN (SELECT SearchPhrase FROM actual)"
    if number == 24:
        base += " AND WatchID IN (SELECT WatchID FROM actual)"
    return not db.execute(f"select * from actual except all ({base}) limit 1").fetchall()


rows = []
checked = failures = 0
for line in Path(log).read_bytes().decode().split("\n"):
    if line.startswith("   -> "):
        rows.append(line[6:].split("\t"))
    m = re.match(r"q(\d+)\s+[\d.]+ ms\s+(\d+) rows", line)
    if not m:
        continue
    assert int(m[1]) == checked + 1 and len(rows) == int(m[2]), line
    # ClickBench uses STRLEN on DuckDB for byte lengths. zhdb's regexp
    # wildcard spans newlines. DuckDB requires explicit DOTALL for this.
    query = queries[checked].replace("length(", "strlen(")
    if not strict:
        query = query.replace("'^https?", "'(?s)^https?")
    checked += 1
    expected = db.execute(query).fetchall()
    if len(rows) != len(expected) or any(
        len(row) != len(ref) or any(not same(x, y) for x, y in zip(row, ref))
        for row, ref in zip(rows, expected)
    ) and not ties(checked, query, rows, expected):
        failures += 1
        print(f"Q{checked} needs review ({len(rows)} vs {len(expected)} rows)")
    rows = []
assert checked == len(queries) == 43 and not rows
print("DuckDB byte lengths, regex", "default" if strict else "DOTALL")
print(f"{checked - failures}/{checked} matched including verified ties")
sys.exit(bool(failures))
