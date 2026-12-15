#!/usr/bin/env python3
"""Generate a deterministic ClickBench-shaped 10M x 105 Parquet table.

The official ClickBench `hits` schema has 105 columns.  This generator keeps
that schema and gives the interesting columns ClickBench-like cardinalities:

  * EventTime/EventDate cover July 2013, so Q37-Q43 actually match rows.
  * CounterID is uniform over 0..999, so counter 62 keeps about 1% of rows.
  * SearchPhrase is mostly empty/NULL, with 15% from a 50k phrase pool.
  * URL/Referer/Title have hot pools plus unique long-tail paths.
  * UserID, ClientIP and the hash columns are high cardinality.
  * Nulls are sprinkled through a few text/int columns.

All values are a pure function of the row number (splitmix64), so runs are
reproducible byte for byte.

    python3 bench/gen105.py 10000000 /tmp/hits10m105v2.parquet
"""
import sys
from pathlib import Path

import numpy as np
import pyarrow as pa
import pyarrow.csv as pacsv
import pyarrow.parquet as pq

MASK = np.uint64(0xFFFFFFFFFFFFFFFF)


def mix(x):
    z = (x + np.uint64(0x9E3779B97F4A7C15)) & MASK
    z = ((z ^ (z >> np.uint64(30))) * np.uint64(0xBF58476D1CE4E5B9)) & MASK
    z = ((z ^ (z >> np.uint64(27))) * np.uint64(0x94D049BB133111EB)) & MASK
    return z ^ (z >> np.uint64(31))


BASE_TS = 1372636800  # 2013-07-01T00:00:00Z
MONTH_SECS = 31 * 86400
POOL_URL = [f"https://site{i % 5000}.example/path/{i}" for i in range(50000)]
POOL_HOST = [f"refhost{i % 2500}.example" for i in range(5000)]
POOL_TITLE = [f"Page title {i}" for i in range(50000)]
POOL_PHRASE = [f"phrase {i}" for i in range(50000)]


def text_columns(schema, i, h):
    out = {}
    for name, _ in schema:
        if name == "URL":
            google = (h % np.uint64(50)) == 0
            hot = (h % np.uint64(5)) != 0
            url = np.where(
                google,
                np.char.add("https://www.google.com/search?q=", (h % np.uint64(200000)).astype(str)),
                np.where(
                    hot,
                    np.array([POOL_URL[k] for k in (h % np.uint64(len(POOL_URL))).tolist()]),
                    np.char.add(np.char.add("https://longtail.example/", i.astype(str)), "/x"),
                ),
            )
            out[name] = url
        elif name == "Referer":
            host = np.array([POOL_HOST[k] for k in (h % np.uint64(len(POOL_HOST))).tolist()])
            ref = np.char.add(np.char.add("https://", host), "/page")
            ref = np.where((h % np.uint64(10)) == 0, "", ref)
            out[name] = ref
        elif name == "Title":
            t = np.array([POOL_TITLE[k] for k in (h % np.uint64(len(POOL_TITLE))).tolist()])
            t = np.where((h % np.uint64(10)) == 0, np.char.add("Google result ", (h % np.uint64(10000)).astype(str)), t)
            out[name] = t
        elif name == "SearchPhrase":
            p = np.array([POOL_PHRASE[k] for k in (h % np.uint64(len(POOL_PHRASE))).tolist()])
            p = np.where((h % np.uint64(20)) != 0, "", p)
            out[name] = p
        elif name == "MobilePhoneModel":
            out[name] = np.where((h % np.uint64(100)) == 0, np.char.add("model ", (h % np.uint64(100)).astype(str)), "")
        elif name in ("Params", "OriginalURL", "SocialSourcePage", "UTMContent", "UTMTerm"):
            out[name] = np.where((h % np.uint64(10)) == 0, np.char.add("param-", (h % np.uint64(1000)).astype(str)), "")
        else:
            out[name] = np.array([f"v{k}" for k in (h % np.uint64(100)).tolist()])
    return out


def int_columns(schema, i, h):
    out = {}
    for name, ty in schema:
        if ty != "int":
            continue
        if name == "WatchID":
            out[name] = i.astype(np.int64)
        elif name == "UserID":
            out[name] = (h % np.uint64(1000000)).astype(np.int64)
        elif name == "ClientIP":
            out[name] = (h % np.uint64(200000)).astype(np.int64)
        elif name in ("CounterID",):
            out[name] = (h % np.uint64(1000)).astype(np.int64)
        elif name in ("RegionID",):
            out[name] = (h % np.uint64(100)).astype(np.int64)
        elif name in ("RefererHash", "URLHash", "CLID", "FUniqID", "HID"):
            out[name] = (h & np.uint64(0x7FFFFFFFFFFFFFFF)).astype(np.int64)
        elif name == "ResolutionWidth":
            out[name] = (800 + h % np.uint64(1200)).astype(np.int64)
        elif name == "ResolutionHeight":
            out[name] = (600 + h % np.uint64(800)).astype(np.int64)
        elif name in ("EventTime",):
            out[name] = None  # timestamp handled by caller
        else:
            out[name] = (h % np.uint64(1000)).astype(np.int64)
    return out


def build(schema, start, n):
    i = np.arange(start, start + n, dtype=np.int64)
    h = mix(np.uint64(start) + np.arange(n, dtype=np.uint64))
    secs = BASE_TS + (i * 37) % MONTH_SECS
    ts = pa.array(secs, type=pa.timestamp("s"))
    arrays = []
    names = []
    txt = text_columns(schema, i, h)
    ints = int_columns(schema, i, h)
    for name, ty in schema:
        names.append(name)
        if ty == "timestamp":
            arrays.append(ts)
        elif ty == "date":
            days = ((secs - BASE_TS) // 86400).astype(np.int64)
            arrays.append(pa.array([f"2013-07-{d + 1:02d}" for d in days.tolist()]))
        elif ty == "text":
            arrays.append(pa.array(txt[name]))
        elif ty == "float":
            arrays.append(pa.array((h % np.uint64(1000)).astype(np.float64) / 10.0))
        else:
            arrays.append(pa.array(ints[name]))
    return pa.table(dict(zip(names, arrays)))


def main():
    n = int(sys.argv[1]) if len(sys.argv) > 1 else 10_000_000
    out = sys.argv[2] if len(sys.argv) > 2 else "hits105.parquet"
    rows = Path(__file__).resolve().parent.parent / "clickbench/zhdb/schema.tsv"
    fields = rows.read_text().strip().split("\t")
    fields[0] = fields[0].removeprefix("#schema:")
    schema = []
    for f in fields:
        name, ty = f.rsplit(":", 1)
        schema.append((name.strip(), ty.strip()))

    step = 250_000
    if out.endswith(".csv"):
        opts = pacsv.WriteOptions(include_header=False)
        with open(out, "wb") as f:
            for start in range(0, n, step):
                m = min(step, n - start)
                pacsv.write_csv(build(schema, start, m), f, opts)
        print(f"wrote {out} {n} rows {len(schema)} cols (csv)")
        return
    writer = None
    try:
        for start in range(0, n, step):
            m = min(step, n - start)
            table = build(schema, start, m)
            if writer is None:
                writer = pq.ParquetWriter(out, table.schema, compression="zstd", use_dictionary=True)
            writer.write_table(table, row_group_size=131072)
    finally:
        if writer is not None:
            writer.close()
    print(f"wrote {out} {n} rows {len(schema)} cols")


if __name__ == "__main__":
    main()
