# zhdb

[zhdb](https://github.com/donge/zhdb) is a single-node SQL database
written in Zig. This entry uses its persistent columnar storage and
PostgreSQL wire protocol. The category is Enthusiast.

## Reproduce

On a fresh Ubuntu 24.04 ARM64 or x86-64 VM with sudo access, run
`./benchmark.sh` from the zhdb directory of a ClickBench checkout.
The shared driver installs the system, downloads the Athena Parquet file,
loads it, measures startup, runs each query three times with a cold
restart before the first run, and measures concurrent throughput.

The installer builds [zhdb at 12808ec](https://github.com/donge/zhdb/tree/12808ec2346e0cecf2274b2ef447ee82086aa945)
and [zhdb-support at e8a6dfc](https://github.com/donge/zhdb-support/tree/e8a6dfcc9ddfc75668c6b5d623ab46a27d3ef47e)
with Zig 0.17.0 ReleaseFast. PyArrow 21.0.0 is used only during import.
The 2026-12-18 run used locally staged copies of these source archives,
compiler and Python wheels. The data download was resumed from a complete
14,779,976,446-byte copy of the official file. The driver and default
concurrency settings were unchanged.

## Storage and execution

The importer uses the Parquet schema, converts EventDate from epoch days
to ISO date text and writes all 105 columns to hits.zdb. The SQL schema
documents the table. The TSV schema is used only by the optional TSV
import path. Load includes automatic dictionary encoding, Zstandard
compression and sync. Queries read the durable snapshot without Parquet.

Each query launches pgquery, a libpq client that opens a fresh local
connection, sends the SQL, receives the result and prints every row.
Bash 5 measures wall time from process launch through exit. The readiness
probe uses the same client. The server caches decoded source columns and
blocks within a shared 5 GiB budget. Query result caching is disabled.
The engine computes aggregates during execution.

For independent checks, retain a separate copy of hits.parquet before
loading. The loader removes its input on success. From a checkout of
the pinned zhdb source, run the following with DuckDB 2.0.1 installed
and the zhdb executable, snapshot, Parquet file and queries.sql in the
working directory.

```sh
ZHDB_CLICKBENCH_COMPLIANT=1 ZHDB_DUMP_ALL=1 ./zhdb bench --db=hits.zdb queries.sql 2>rows.log
python3 /path/to/zhdb/bench/duck_compare.py hits.parquet rows.log --duckdb-regex
```
