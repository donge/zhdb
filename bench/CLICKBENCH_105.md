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

## Results: all four engines in the same VM

Same Kiri Linux VM (2 vCPU, 8 GB), same 6.3 GB CSV generated from
`bench/gen105.py`, one engine at a time. Query numbers are the per-query
minimum across repeated best-of-3 runs (zhdb 3 runs, Umbra 2 runs, DuckDB and
pgrust one 3-round run). Peak is the container cgroup peak across load+queries.

| Engine | Load (same CSV) | 43-query hot | Peak memory | Disk |
|---|---:|---:|---:|---:|
| **zhdb 5c44e6a+** | **22.25 s** | **1.54 s** | **3.41 GB** | **1.82 GB** |
| DuckDB 2.0.1 | 29.32 s | 3.23 s | 3.84 GB | 2.06 GB |
| Umbra v0.2-2931 | 51.7 s | 1.75 s | 4.83 GB | 2.5 GB |
| pgrust 0.4-beta | 95.0 s | 233.9 s | 6.14 GB | 8.7 GB |

zhdb leads load, compute, memory and disk in the same-VM comparison.
Per-query milliseconds are in `bench/results/clickbench105-10m.csv`
(`zhdb_vm_ms`, `duckdb_vm_ms`, `umbra_vm_ms`, `pgrust_vm_ms`).

### Host reference (same physical machine, 10 cores)

Host comparison for the two engines that run natively on macOS:

| Engine | Load | 43-query hot | Peak RSS | Disk |
|---|---:|---:|---:|---:|
| **zhdb** | **3.55 s** (Parquet) | **0.99 s** | **1.96 GB** | **1.83 GB** |
| DuckDB 2.0.1 | 7.23 s (Parquet) | 1.28 s | 3.76 GB | 2.13 GB |

### Method details

* **zhdb**: CSV is parsed by PyArrow in 8 MB blocks and grouped into
  131072-row ZRG1 row groups (`ZHDB_RG_CSV_BLOCK`, now default 8 MB;
  `ZHDB_RG_ROWS` default 131072), compressed with zstd in two workers.
  Load 22.25 s, zdb 1.82 GB; query 1.54 s; cgroup peak 3.41 GB.
* **DuckDB 2.0.1**: same CSV via `CREATE TABLE AS SELECT * FROM
  read_csv(...)`, `SET threads=8`; load 29.32 s, hot 3.23 s, cgroup peak
  3.84 GB (process ru_maxrss 3.14 GB), DB 2.06 GB.
* **Umbra v0.2-2931**: `COPY hits FROM '/data/hits10m105.csv' (FORMAT csv)`,
  51.7 s, hot 1.75 s, peak 4.83 GB, DB 2.5 GB.
* **pgrust 0.4-beta**: client-side `\copy hits FROM ... (FORMAT csv)`,
  95.0 s, hot 233.9 s, peak 6.14 GB, DB 8.7 GB.
* All engines use the same logical 10M x 105 data. zhdb and DuckDB used the
  Parquet/CSV forms of the same deterministic generator for the host and VM
  runs respectively; Umbra and pgrust only accept CSV.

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
* CSV import accepts comma-separated quoted CSV, uses 8 MB read blocks, groups
  them into 131072-row ZGR1 groups, and parallelises column encoding.

## Reproduce

```sh
# data (Parquet for the host run, CSV for the same-VM run)
python3 bench/gen105.py 10000000 /tmp/hits10m105.parquet
python3 bench/gen105.py 10000000 /tmp/hits10m105.csv

# zhdb host
ZHDB_PYTHON=$(which python3) zig-out/bin/zhdb copy \
  /tmp/hits10m105.parquet /tmp/final105.zdb
zig-out/bin/zhdb bench --db=/tmp/final105.zdb --repeat=3 \
  clickbench/zhdb/queries.sql

# zhdb in the VM from CSV (PyArrow available in the Python used by ZHDB_PYTHON)
ZHDB_ROW_GROUPS=1 ZHDB_STREAM_JOBS=2 ZHDB_PYTHON=python3 \
  zhdb copy /data/hits10m105.csv /data/zfinal.zdb --schema=bench/schema105.tsv
zhdb bench --db=/data/zfinal.zdb --repeat=3 clickbench/zhdb/queries.sql

# DuckDB host / VM
../.venv-duckdb201/bin/python bench/duck105_10m.py \
  /tmp/hits10m105.parquet clickbench/zhdb/queries.sql 3 /tmp/duck105.db
python3 bench/duck105_csv.py /data/hits10m105.csv bench/schema105.tsv \
  clickbench/zhdb/queries.sql 3 /tmp/duck105.db

# Umbra / pgrust: load the same CSV with the DDL in bench/hits105_create.sql
# and run the 43 statements best-of-3.
```
