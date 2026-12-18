# zhdb ClickBench draft

This directory is a **draft**, not a submitted result. It follows the
ClickBench system layout: `benchmark.sh`, `install`, `load`, `start`,
`stop`, `check`, `query`, `data-size`, `create.sql`, `queries.sql`,
`schema.tsv`, and `template.json`.

## Compressed row groups

The benchmark downloads `hits.parquet`. Run `./install` once or point
`ZHDB_PYTHON` at a Python environment with PyArrow (driver pins 21.0.0, local checks also use 26.0.1).
The importer is embedded in the binary. Only the import step needs Python.

```sh
export ZHDB_PYTHON="$PWD/.venv/bin/python"
./zhdb copy hits.parquet hits.zdb
./zhdb bench --db=hits.zdb queries.sql
./zhdb serve --db=hits.zdb --port=5432
```

Parquet defines its own schema. The importer accepts flat integer values
representable by signed 64-bit integers, booleans, floats, dates, whole-second
timestamps, strings and binary fields. It stores dates as ISO text and
timestamps as epoch seconds. Set `ZHDB_PARQUET_DATE_COLUMNS` to a comma-separated
list of integer columns to convert as epoch-day dates. Use `ZHDB_ROW_GROUPS=1` with the headerless
TSV command below for the same storage format.

New snapshots use ZRG2. The reader accepts both ZRG1 and ZRG2.
Older binaries require ZRG1. Keep the original snapshot for rollback.
ZRG2 stores the row-group headers together after the payloads, followed
by their combined size as a little-endian u64. Opening a file reads the
schema and directory without seeking through each compressed row group.

The directory records column widths, null masks, block lengths and
integer bounds. Text dictionaries are local to each row group. The importer
uses 131072 rows per Parquet batch and 8 compression workers by default.
Set `ZHDB_RG_ROWS` and `ZHDB_STREAM_JOBS` to adjust them. It flushes the new
snapshot before atomically replacing the destination.

Text dictionaries of at least 256 KiB use separate Zstandard frames for
offsets, text and row codes. A skippable frame indexes 1 MiB text pages.
This keeps the original uncompressed layout for full scans. Length-only
scans skip the text. For sparse selections of up to 4096 rows, workers can
decode only the text pages covering the requested dictionary IDs. Older
snapshots without an index still work through the full-block reader.

`serve` and `bench` map the snapshot. Zone maps prune groups before filtering.
Simple scans compact matching row IDs before projecting columns. Integer
Top-K scans gather the winning rows after local candidates have been merged.
The SQL engine handles unsupported expressions and rechecks projected filters.

String counts and host aggregation partition keys across 64 shards.
Each batch holds one group per worker. Only one worker updates a shard
during each merge. Keys are compared byte for byte after hash checks.
Grouped counts retain at most twice `LIMIT + OFFSET` candidates during
the final reduction. Both versions are read-only and use 32-bit dictionary offsets.

### Measuring execution

On Ubuntu 24.04, `install` builds a small libpq client. Each invocation
opens a new loopback connection, runs the SQL and prints all rows.
Bash 5 measures elapsed time from before process launch through exit,
including connection setup and output. The readiness check uses the same
client. Set `PGPORT` to test the client against another local port.

Row-group result and aggregate-statistic caches are off by default.
The driver sets `ZHDB_CLICKBENCH_COMPLIANT=1`, overriding even an
explicit `ZHDB_RESULT_CACHE=1`. Set `ZHDB_TABLE` to change the snapshot's
SQL table name (default `hits`). The source column and block caches
default to 4096 and 1024 MiB respectively. To disable both and inspect
the row-group operators, run

```sh
ZHDB_CLICKBENCH_COMPLIANT=1 ZHDB_RG_CACHE_MB=0 ZHDB_RG_BLOCK_MB=0 \
  ZHDB_PROF=1 ./zhdb bench --db=hits.zdb queries.sql
```

`wall_us` measures elapsed time in the named operator. `worker_us` sums
elapsed intervals across workers, so it can exceed wall time. The stage
counters cover instrumented work only. For example, `decode` includes
decompression, `filter` includes row selection, `hash` includes local
aggregation and partitioning, `merge` includes shard reduction, and
`gather` covers projected-column preparation. A zero can mean the path
has no separate timer for that stage. Use a separate run without
`ZHDB_PROF` to compare query outputs or measure elapsed time.

Run `"$ZHDB_PYTHON" bench/rowgroups_check.py` from the repository root to
test both inputs, multi-batch aggregation and skipped pages.

## Loading headerless TSV

Run `./zhdb copy hits.tsv hits.zdb --schema=schema.tsv` to keep the input
for repeated runs. The benchmark's `./load` removes the input on success.
The schema file contains one `#schema:` line. Each row must have the
declared field count. Set `ZHDB_STREAM_JOBS` to 1–64 to limit concurrency
(default 16). Small files use fewer workers.

Workers encode numeric blocks as they parse. They share string dictionaries
and keep LZ4-compressed ID blocks until the shard offsets are known.
The writer emits ZDB11 chunks in shard order and row ranges in input order.
Run `bash bench/fused_copy_check.sh` from the repository root after building.

## Historical baseline

On the official `c8g.4xlarge` (16 vCPU, 30 GiB), the 105-column loader and
all 43 official queries run end-to-end on a 1,000,000-row slice:

```
load: 10.22 s, 638,728 KiB peak RSS
snapshot: 126,737,640 B
43/43 queries, 3119.6 ms total over psql
```

The EC2 run also found and fixed a Linux/arm64 crash: Q9's radix-sort worker
put a 1 MiB histogram on a 1 MiB thread stack. Commit `4bdf943` uses a 13-bit
digit (64 KiB histogram).

## Why it is not submitted

The previous full-table builder exceeded the 30 GiB target. The legacy fused
path still keeps encoded blocks and dictionaries in RAM until output.
A full 100M run on c8g.4xlarge is needed to measure peak RSS, load time,
snapshot size and query performance. Each decoded dictionary must fit
32-bit byte offsets.

The official Rayforce result on the same machine is `load 130 s`,
`data 20.94 GB`, `hot 4.036 s`; the 1M zhdb query extrapolates to roughly
312 s hot. The remaining gaps are a streaming loader, native timestamp/date
storage, key indexes for `UserID`/`URLHash`/`RefererHash`, and parallel
scan/aggregation.

See `docs/clickbench-ec2.md` for the measurements and the fix.

### Independent validation

Run from the repository root with DuckDB installed. Keep the original
Parquet file separately because the driver removes its copy after load.

```sh
ZHDB_DUMP_ALL=1 zig-out/bin/zhdb bench --db=hits.zdb clickbench/zhdb/queries.sql 2>rows.log
python3 bench/duck_compare.py hits.parquet rows.log --duckdb-regex
```

The checker compares ordered values, with tolerance for float output.
For supported ties it verifies the sequence of sort keys and checks row
multiplicities against the unlimited result. It expects the current 43
queries and tab-separated output with no embedded tabs or line breaks.
Use `ZHDB_SOURCE_REF` to select a commit available in the upstream repository.

For Athena Parquet, the checker converts epoch days and seconds to dates
and timestamps. Q28 and Q29 use DuckDB STRLEN for byte lengths as in
[the DuckDB entry](https://github.com/ClickHouse/ClickBench/blob/main/duckdb/queries.sql).
The compiled regex engine and DuckDB both exclude newlines from the
wildcard by default. Use `--duckdb-regex` for current builds. Omit the flag
to compare historical runs that used DOTALL for Q29.
