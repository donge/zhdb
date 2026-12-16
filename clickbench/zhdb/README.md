# zhdb ClickBench draft

This directory is a **draft**, not a submitted result. It follows the
ClickBench system layout: `benchmark.sh`, `install`, `load`, `start`,
`stop`, `check`, `query`, `data-size`, `create.sql`, `queries.sql`,
`schema.tsv`, and `template.json`.

## Compressed row groups

The benchmark downloads `hits.parquet`. Run `./install` once or point
`ZHDB_PYTHON` at a Python environment with PyArrow (tested with 26.0.1).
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
timestamps as epoch seconds. Use `ZHDB_ROW_GROUPS=1` with the headerless
TSV command below for the same storage format.

The ZRG1 snapshot starts with a row count and column definitions. Each group
contains a row count, a directory of block lengths, widths, null flags and
integer bounds, then one Zstandard frame per column. Text dictionaries are
local to the block. The importer processes up to 131072 Parquet rows per
batch, with 8 compression workers by default (`ZHDB_STREAM_JOBS` sets 1–64).
It replaces the destination only after flushing the new snapshot.

`serve` and `bench` map the snapshot and index its block locations. A SELECT
decodes referenced columns into a statement-local table. Simple integer
comparisons can skip groups. For simple scans, workers evaluate integer equality
and literal substring LIKE predicates on row groups in parallel. They check
each local dictionary entry once and filter row IDs before materializing
projected columns. Exact COUNT(*) filters combine local counts. For
SELECT * with a limit up to 1024 and a single non-null integer order key,
workers merge local candidates and fetch only winning rows. Fetching a row
still decompresses its column frame. Unsupported expressions use the SQL
engine, which also rechecks filters on projected rows. A shared cache retains decoded
full-range text columns up to `ZHDB_RG_CACHE_MB` MiB of payload (default
1024, zero disables it). It admits columns that fit and does not evict them.
`COUNT(*)` with a case-sensitive `LIKE` predicate evaluates the pattern on
each group's local dictionary and counts matching codes without building the
global dictionary. Grouped queries over one string key (COUNT, MIN, and
COUNT(DISTINCT), filtered by LIKE or NOT LIKE) aggregate inside each row group
and merge only per-group results; `AVG(length(col))` reads lengths from the
local dictionary. When the group key has millions of local dictionary entries
the scan falls back to the regular decode-and-group path, which is cheaper than
merging that many keys.
Partial projections and numeric data are released after the statement.
Memory use still depends on projected columns, concurrency and dictionary size. Decoded dictionaries use 32-bit
offsets. ZRG1 serves read-only SELECTs on `hits` and does not support
writeback, WAL or the legacy snapshot inspection tools.

Run `"$ZHDB_PYTHON" bench/rowgroups_check.py` from the repository root to
test both inputs and verify that skipped blocks are never decoded.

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
