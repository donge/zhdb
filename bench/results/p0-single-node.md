# Single-node P0 comparison

The baseline is d8a73b3. Both local Apple M4 ReleaseFast binaries loaded
the same 105-column Athena Parquet file or an initial prefix. Each build
read its own snapshot. These CLI measurements omit PostgreSQL transport,
use the OS page cache and disable SQL result caching. They are not AWS
ClickBench submissions.

## Changes and compatibility

* ZRG3 extends the ZRG2 directory with optional column dictionaries.
  Each record stores a column number (u16), raw size and compressed size
  (u32 each). Its Zstd frame follows the ordinary blocks in directory order.
  The frame contains a u32 dictionary size, u32 offsets, dictionary bytes,
  u32 group starts and u32 local-to-global IDs. Integer fields are little
  endian. Open reads the directory. A full scan decodes the selected frame.
  ZRG1 and ZRG2 remain readable. Older binaries cannot open ZRG3.
* The importer retains at most 512 MiB of candidate dictionary values by
  default and at most 128 MiB per column. These limits exclude temporary
  Arrow allocations. The extra frames and directory records together are
  capped at 2% of the original payload. The importer skips nullable,
  oversized or low-reuse columns. Set ZHDB_RG_DICT_MB=0 during copy for
  ZRG2 output. Existing snapshots need a new copy to gain persistent IDs.
* Unfiltered string expansion and COUNT with LIKE can use global IDs.
  LIKE evaluates the pattern once per dictionary value for each query.
  Other strings use local dictionaries and the existing block budget.
  Sparse predicates and composite grouping share the selected-row page
  reader. Fully decoded source blocks can be reused. No predicate matches,
  aggregate counts or final rows are persisted by these changes.
* Grouped DISTINCT and radix aggregation share worker dispatch. For
  eligible descending COUNT queries each partition retains only LIMIT
  plus OFFSET groups before the global merge, up to 512. The selected
  rows carry SUM and AVG state. HAVING, WITH TIES and MIN/MAX bypass
  this compaction.

## Reproduction

Run each copy with ZHDB_PARQUET_DATE_COLUMNS=EventDate and ZHDB_PYTHON
pointing to a Python environment with PyArrow. Measure with macOS
/usr/bin/time -l. Run from the repository root with the baseline and
candidate executables and their respective snapshots.

```sh
python3 bench/hot_compare.py BASE NEW BASE_DB --candidate-snapshot NEW_DB
ZHDB_TABLE=hits ZHDB_CLICKBENCH_COMPLIANT=1 ZHDB_DUMP_ALL=1 ZHDB_RG_CACHE_MB=512 \
  NEW bench --db=NEW_DB clickbench/zhdb/queries.sql 2>rows.log
python3 bench/duck_compare.py INPUT.parquet rows.log --duckdb-regex
```

The timing run uses the default source cache sizes. Each query starts a
fresh process and runs three times. Build order alternates. The warm total
sums the faster of executions two and three for each query. One paired
round per scale is sensitive to memory pressure and process scheduling.

## Initial paired results

[Raw measurements](p0-single-node.csv) precede the final adjustment to
stream oversized columns in COUNT with LIKE. All 43 queries matched
DuckDB at each scale, including verified ties. The 100M comparison used
two DuckDB threads and a 3 GB memory limit.

| Rows | Base warm ms | New warm ms | Base load s | New load s | Base bytes | New bytes |
|---|---:|---:|---:|---:|---:|---:|
| 1M | 253.112 | 235.826 | 2.10 | 0.94 | 72,212,171 | 72,212,788 |
| 10M | 1127.098 | 1062.360 | 7.28 | 6.63 | 916,261,588 | 916,684,331 |
| 99,997,497 | 20407.640 | 24075.724 | 76.21 | 80.81 | 8,841,624,413 | 8,842,955,323 |

The 100M load peaked at 1,592,147,968 vs 1,683,963,904 bytes RSS.
Global dictionaries covered 23 columns. URL, Title, Referer and
SearchPhrase retained local dictionaries. The default 100M warm sum rose
18%. System swap usage exceeded 10 GB during the run. Q22 and Q23
moved in opposite directions by over 3 s each, despite unchanged grouped
LIKE logic. This run cannot establish a 100M speedup.

## Follow-up on the final build

[Follow-up runs](p0-followup.csv) are separate from the initial comparison.
The final change reuses streaming scratch storage for LIKE counts when the
whole decoded column exceeds the block budget. Q21 still returned 15,911
on 100M. The default-budget stream and focus repeats were highly variable
and did not establish an improvement for Q21. The limited run set column
and block budgets to 1024 and 256 MiB respectively. It stopped after nine
pairs under memory pressure (Q5 took up to 42.7 s). No partial run was
used to replace measurements in the full comparison.

The final build passed the row-group tests with default and disabled
block caching, and a fresh 43/43 DuckDB comparison at 1M and 10M. The
complete 100M timing and DuckDB checks precede the last LIKE buffer change.
A clean, dedicated 32 GiB host is needed to assess the target configuration.
