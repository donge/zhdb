# 10M x 105 local ClickBench comparison

This is the local debugging benchmark for the row-group architecture on a
deterministic synthetic ClickBench-shaped table.

## Data

`bench/gen105.py` generates the official 105-column `hits` schema with
ClickBench-like distributions (July 2013 dates, hot URL/Referer/Title pools
plus unique long tails, 15% non-empty SearchPhrase, high-cardinality UserID,
ClientIP and hashes, 10M rows):

```sh
python3 bench/gen105.py 10000000 /tmp/hits10m105v2.parquet
# 1.8 GB parquet, 10,000,000 rows, 105 columns
```

The Parquet row groups are 131072 rows; zhdb's ZRG importer keeps that size by
default (`ZHDB_RG_ROWS` overrides it).

## Results (best of 3 per query, 43 queries)

| Engine | Where | Load | 43-query hot | Peak RSS | Disk |
|---|---|---:|---:|---:|---:|
| **zhdb 5c44e6a** | host, 10 cores | **3.55 s** | **0.99 s** | **1.96 GB** | **1.83 GB** |
| **zhdb 5c44e6a** | Kiri VM, 2 vCPU / 8 GB | — | **1.50 s** (runs 1.53–2.08) | **2.98 GB** | 1.83 GB |
| DuckDB 2.0.1 | host, 10 cores, 8 threads | 7.23 s | 1.28 s | 3.76 GB | 2.13 GB |
| Umbra v0.2-2931 | Kiri VM, 2 vCPU / 8 GB | 51.7 s | 1.75 s (runs 1.77–1.81) | 4.83 GB | 2.5 GB |
| pgrust 0.4-beta | Kiri VM, 2 vCPU / 8 GB | 95.0 s | 233.9 s | 6.14 GB | 8.7 GB |

VM numbers for zhdb and Umbra are the per-query minimum across repeated
best-of-3 runs (zhdb 3 runs, Umbra 2 runs) on the same 2-vCPU VM.

Per-query milliseconds are in `bench/results/clickbench105-10m.csv`.
zhdb is faster on 18/43 queries than DuckDB, 25/43 than Umbra and 43/43 than
pgrust, and wins on the totals.

### Reading the table correctly

* zhdb and DuckDB ran on the same host (Apple M4, 10 cores, 16 GB, macOS),
  DuckDB with 8 threads, zhdb with its row-group parallel scan.
  - zhdb load: `zhdb copy /tmp/hits10m105v2.parquet /tmp/final105.zdb`
    (parquet -> ZRG1, 3.55 s, VmHWM 1.19 GB).
  - zhdb hot: `zhdb bench --db=/tmp/final105.zdb --repeat=3
    clickbench/zhdb/queries.sql` (0.99 s, VmHWM 1.96 GB).
  - DuckDB load: `CREATE TABLE hits AS SELECT * FROM
    read_parquet(...)` with `SET threads=8` (7.23 s), queries best-of-3.
* Umbra and pgrust could not run natively on macOS. They were measured in the
  existing Kiri Linux VM (2 vCPU, 8 GB) with the same 5.8 GB CSV generated from
  the same parquet (`COPY hits FROM ... (FORMAT csv)` for Umbra, client-side
  `\copy` for pgrust), 3 rounds of the 43 statements. Their absolute times are
  therefore not on identical hardware to the host numbers.
* zhdb was also cross-built for aarch64 Linux and run on the same 2-vCPU VM
  against the 10M/105 snapshot built from the same parquet. On that VM it is
  1.50 s hot and 2.98 GB peak, vs Umbra 1.75 s / 4.83 GB. Its load step could
  not be re-run inside the VM (the image has no PyArrow to import Parquet), so
  the load column for zhdb is the same-host host number (3.55 s). The VM disk
  hit ext4 `emergency_ro` once when the host disk filled; after restarting the
  Kiri daemon it remounted read-write and the final VM run completed.

## What changed for this target

* Row-group decode no longer builds int encodings for one-shot columns.
* A bounded (2 GiB default, `ZHDB_RG_CACHE_MB`) shared cache admits decoded
  columns on their second use, including int data and their encodings; repeated
  statements and later queries reuse them. Peak RSS stays below 2 GB.
* `SELECT * ... LIKE ... ORDER BY int LIMIT k` finds the top rows from local
  dictionaries in parallel, materializes only those rows, and caches the
  selected blocks (`ZHDB_RG_BLOCK_MB`, default 1 GiB).
* `COUNT(DISTINCT int)` uses a dense bitset when the block min/max span is
  small.
* Local-dictionary group aggregation paths (COUNT/MIN/COUNT(DISTINCT), and
  `AVG(length(...))` / `REGEXP_REPLACE` host grouping) answer cold queries
  without building the global string dictionary; with the column cache warm the
  regular engine path is used instead.

## Reproduce

```sh
# zhdb
python3 bench/gen105.py 10000000 /tmp/hits10m105v2.parquet
ZHDB_PYTHON=$(which python3) zig-out/bin/zhdb copy \
  /tmp/hits10m105v2.parquet /tmp/final105.zdb
zig-out/bin/zhdb bench --db=/tmp/final105.zdb --repeat=3 \
  clickbench/zhdb/queries.sql

# DuckDB (2.0.1)
../.venv-duckdb201/bin/python bench/duck105_10m.py \
  /tmp/hits10m105v2.parquet clickbench/zhdb/queries.sql 3 /tmp/duck105.db

# Umbra / pgrust: load the same data as CSV with the 105-column DDL from
# clickbench/zhdb/schema.tsv (see bench/hits105_create.sql) and run the 43
# statements best-of-3.
```
