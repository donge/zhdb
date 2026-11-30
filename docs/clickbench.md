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
| **zhdb** | **1128.5 ms** | 3.28 GB (`time -l`), 3.20 GB sampled | **776,836,151 B** |
| Umbra | 2880.9 ms | 3.70 GB (VmHWM) | 1,935,034,257 B (recorded) |
| DuckDB 2.0.1 file DB | 2083.9 ms | **2.82 GB** | 1,291,857,920 B |

- Runtime: zhdb is 2.55x faster than Umbra and 1.85x faster than DuckDB.
- Disk: zhdb is 60% smaller than Umbra and 40% smaller than DuckDB.
- Peak memory: zhdb is lower than Umbra, but ~0.46 GB higher than the DuckDB
  file database in this run (the TSV load keeps raw column buffers while the
  columnar encoding is finalized). This is reported as measured rather than
  using a sampler that would hide the peak.
- Snapshot size is byte-identical to the previous release: `776,836,151 B`.
