# ClickBench 10M / 43 queries (2026-11-30)

Environment: Apple M4 / 16 GB, macOS, same machine and time window.
Data: official ClickBench `hits` 10M rows projected to the 25 columns used by
the 43-query suite (`bench/hits_10m_25col.tsv`).
Queries: `bench/clickbench_43.sql`, best-of-3 per query, 3 repeats.

## Commands

```bash
# zhdb: load TSV, run 43 queries, peak RSS via /usr/bin/time -l
/usr/bin/time -l env ZHDB_LIBC_ALLOC=1 ZHDB_COL_LOAD=1 ZHDB_BENCH_DROP_ROWS=1 \
    MallocSpaceEfficient=1 MallocLargeCache=0 MallocNanoZone=0 \
    zhdb/zig-out/bin/zhdb bench --load=bench/hits_10m_25col.tsv \
    --repeat=3 bench/clickbench_43.sql

# zhdb snapshot / on-disk size
rm -f /tmp/hits10m.zdb
ZHDB_COL_LOAD=1 zhdb/zig-out/bin/zhdb copy bench/hits_10m_25col.tsv /tmp/hits10m.zdb

# DuckDB 2.0.1 file database
zhdb/tests/duckdb_43_10m.sh 3 /tmp/duck10m.db

# Umbra: same 43 queries over the PostgreSQL wire protocol
{ printf '%s\n' '\timing on' '\o /dev/null';
  for i in 1 2 3; do cat bench/clickbench_43.sql; done; } > /tmp/umbra43.sql
PGPASSWORD=postgres psql -h 127.0.0.1 -p 5433 -U postgres -d postgres \
    -q -f /tmp/umbra43.sql > /tmp/umbra43.out
```

## Results

| Engine | 43-query total | Peak memory | On-disk size |
|---|---:|---:|---:|
| **zhdb** | **1614.2–1662.5 ms** | **2.41–2.59 GB** | **776,836,151 B** |
| Umbra | 2880.9 ms | 3.70 GB (VmHWM) | 1,935,034,257 B (recorded) |
| DuckDB 2.0.1 file DB | 2083.9 ms | 2.82 GB | 1,291,857,920 B |

- Runtime: zhdb is 1.73–1.78x faster than Umbra and 1.25–1.29x faster than
  DuckDB.
- Disk: zhdb is 60% smaller than Umbra and 40% smaller than DuckDB.
- Peak memory: zhdb is 0.3–0.4 GB below the DuckDB file database and
  1.2–1.3 GB below Umbra. All three metrics are better than both engines in
  this window.
- Snapshot size is byte-identical to the previous release: `776,836,151 B`.

The 10M run keeps peak RSS low by (a) using 32-bit open-addressing dictionary
slots and freeing the temporary dictionary table before building per-column
value indexes, (b) skipping integer dictionary encodings above 5M rows, and
(c) releasing each query's scratch buffer instead of pooling 48-byte-per-row
buffers. Query results are unchanged (`tests/clickbench43_test.sh`: 43/43
checksums match).

