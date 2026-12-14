# ClickBench 10M / 43 queries (2026-12-03)

> Historical 10M report. The 100M development projection is now verified at
> load 96.4 s / 4.41 GB / hot ≈3.5 s on `c8g.4xlarge`; see
> [`clickbench-ec2.md`](clickbench-ec2.md) and `clickbench/zhdb/`.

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

# RayforceDB 3.5.0 (official ClickBench Rayfall queries in tests/)
git clone --depth 1 --branch v3.5.0 \
    https://github.com/RayforceDB/rayforce /tmp/rayforce-src
make -C /tmp/rayforce-src release -j8
RAYFORCE_BIN=/tmp/rayforce-src/rayforce \
    zhdb/tests/rayforce_43_10m.sh 8 3

# single-core and default-width variants used in the table
RAYFORCE_BIN=/tmp/rayforce-src/rayforce \
    zhdb/tests/rayforce_43_10m.sh 1 3
RAYFORCE_BIN=/tmp/rayforce-src/rayforce \
    zhdb/tests/rayforce_43_10m.sh 10 3
```

The Rayforce script converts the shared TSV to a 25-column CSV
(`EventDate` as `DATE`, `EventTime` as `TIMESTAMP`), builds a compressed
splayed table once, then runs the official 43 Rayfall translations through
Rayforce's IPC server. The one-time CSV conversion is outside the load
number; the splayed load itself took 29.0 s and peaked at 4.50 GB. That load
is outside the query server's peak RSS below, matching the server-side Umbra
measurement.

## Results

| Engine | Cores | 43-query total | Peak RSS | On-disk size |
|---|---:|---:|---:|---:|
| **zhdb** | **1** | **1680.9 ms** | **2.58 GB** | **776,836,151 B** |
| RayforceDB 3.5.0 | 1 | 2685-2752 ms | 2.99 GB | 1,530,225,451 B |
| RayforceDB 3.5.0 | 8 | 569-629 ms | 3.03-3.07 GB | 1,530,225,451 B |
| RayforceDB 3.5.0 | 10 | 509-534 ms | 3.07-3.11 GB | 1,530,225,451 B |
| DuckDB 2.0.1 file DB | 8 | 2239.0 ms | 2.67 GB | 1,290,547,200 B |
| Umbra | server default | 2963.3 ms | 3.71 GB (VmHWM) | 1,935,034,257 B |

- **Against the required baselines:** zhdb is **1.76x faster than Umbra** and
  **1.33x faster than DuckDB**. It writes **60% less disk than Umbra** and
  **40% less than DuckDB**. zhdb's observed peak RSS was 2.23-2.58 GB across
  three runs; even the 2.58 GB run is below DuckDB's 2.67 GB and well below
  Umbra's 3.71 GB. All three metrics beat both baselines in this window.
  The 10M snapshot remains byte-identical: `776,836,151 B`.
- **Against RayforceDB on equal resources:** with one core each, zhdb is
  **1.60x-1.64x faster** (1680.9 ms vs 2685-2752 ms), uses **0.41 GB less
  memory**, and **49% less disk**.
- **RayforceDB's advantage is parallel width:** with 8 or 10 cores it runs the
  43 queries in 569-629 ms / 509-534 ms, i.e. **2.67x-3.30x faster than
  single-threaded zhdb**, at the cost of 3.03-3.11 GB peak RSS and a 1.53 GB
  table. It only passes zhdb when given 8-10 cores; on one core zhdb wins
  time, memory, and disk.
- Q42 returns 0 rows on this 10M projection for every engine: the filter has
  9,536 groups, fewer than the query's `OFFSET 10000`. Q1-Q7 were checked
  value-for-value against zhdb (e.g. 10,000,000 rows, 202,134 non-zero
  `AdvEngineID`, 835,093 distinct `SearchPhrase`).

The 10M run keeps zhdb's peak RSS low by (a) using 32-bit open-addressing
dictionary slots and freeing the temporary dictionary table before building
per-column value indexes, (b) skipping integer dictionary encodings above 5M
rows, and (c) releasing each query's scratch buffer instead of pooling
48-byte-per-row buffers. Query results are unchanged
(`tests/clickbench43_test.sh`: 43/43 checksums match).
