# ClickBench 105-column gap and improvement plan

This note explains how zhdb closed the gap to DuckDB 2.1, pgrust and Umbra
on the full 100M x 105-column ClickBench table, and what remains.

## Root causes in zhdb

1. **Full materialisation at open.** Opening a snapshot expands every column
   into in-memory arrays. The 25-column 100M snapshot already costs 15.3 GiB
   baseline and peaks at 25.4 GiB; the 105-column table extrapolates to about
   45 GiB before query scratch. A 30 GiB `c8g.4xlarge` cannot open it.
2. **32-bit string offsets.** `StrData.offsets`, the v9 string-dictionary
   lengths and the loader's dictionary offsets were `u32`. Single columns such
   as `OriginalURL` and `Params` exceed 4 GiB at 100M rows, so the v9 snapshot
   is rejected with `BadSnapshot`.
3. **Expensive load/save paths.** The v9 save sorts 100M strings and runs
   zstd-22/deflate-6; the loader builds per-column int/string dictionaries.
   A 105-column load reached 85.6 GiB RSS even after encodings were skipped.
4. **No memory budget or spill.** Group/distinct/sort operators allocate
   without a budget; DuckDB/pgrust/Umbra use a buffer manager or a query
   memory budget and can spill.

## Why the others fit

| Engine | Storage / strings | Memory strategy |
|---|---|---|
| DuckDB 2.1 | compressed columnar file, 64-bit offsets, compressed dictionaries | vectorised lazy decode, buffer manager, spill |
| pgrust 0.4 | PostgreSQL heap + compressed `pgrcolumnar` parts | zone maps, dictionary pruning, unified memory budget |
| Umbra 0.2 | native 8 KiB columnar pages, `AnyBlob` | buffer manager, morsel-driven pages |
| zhdb (current) | expanded in-memory columns + v9/v11 snapshot | full materialisation, no budget |

The 25-column same-machine comparison (c8g.4xlarge, best of 3):

| Engine | Load | Hot 43 | Peak RSS | Disk |
|---|---:|---:|---:|---:|
| **zhdb** | **96.4 s** | **3,522 ms** | 25.4 GiB | 4.2 GB |
| DuckDB 2.1 | 109.6 s | 8,800 ms | 17.0 GiB | 11 GB |
| pgrust 0.4 | 1,344.7 s | 15,833 ms | 9.0 GiB | 5.5 GB |
| Umbra 0.2 | n/r (100M load OOM at 30 GiB) | 23,683 ms | 21.4 GiB | 17 GB |

zhdb wins the 100M load and hot pass; its 25.4 GiB peak stays under the 30
GiB machine limit. Cold is 15.9 s vs DuckDB 14.6 s.

## Plan

### P0 - make the 105-column table readable

- Move `StrData.offsets`, `DictLoad.offs`, `Finished.offsets`,
  `DictChunk.soffs`, `streamDictZstd` and the v11 reader to `u64`.
- Use the fused v11 writer (`ZHDB_FUSED_LOAD=1`) for wide/large tables:
  chunked dictionaries, `raw_len` u64, no global string sort.
- Keep v9 25-column snapshots readable (widen u32 offsets on read).
- Acceptance: 100M x 105 loads in <10 min, snapshot <15 GB, server opens it,
  and the 43 cold/hot queries complete on a 256 GiB machine.

### P1 - fit the official 30 GiB `c8g.4xlarge`

- Decode columns lazily: keep compressed blocks and materialise only the
  columns referenced by the query (the 43 queries use 25 of the 105).
  **Implemented as `ZHDB_PROJECT=Col1,Col2,...`**: `loadSnapshot` builds a
  keep mask from the snapshot header and calls `loadBytesKeep`. Measured on
  the 25-column 100M snapshot: keeping 5 columns drops the server baseline
  from 12.9 GiB to **2.84 GiB** (peak 5.63 GiB). Keeping the 25 ClickBench
  columns of the 105-column snapshot should therefore land around 13-25 GiB,
  inside c8g's 30 GiB. The remaining c8g blocker is the loader, not query
  memory.
- Keep string dictionaries chunked end-to-end (v11 chunk boundaries) instead
  of concatenating them into one >4 GiB dictionary.
- Add a query memory budget and spill for grouped distinct/aggregation/sort.
  Target peak <8 GiB per query.

### P2 - close the remaining performance gap

- Parallel scan/aggregation across cores (DuckDB/Umbra already do).
- Default fast save (level-1/zstd-3 or parallel fused) for wide tables.
- Zone-map/min-max pruning for `CounterID`, `EventDate`, `URLHash`.
- Snapshot format versioning tests; keep the 25-column hot result at 3.5 s.

## Current status

- u64 offsets implemented; local aarch64 build passes; Linux arm64 unit tests
  pass.
- Column projection `ZHDB_PROJECT` implemented and measured (2.84 GiB for 5 of
  25 columns vs 12.9 GiB for all 25).
- The 100M x 105 v11 mode2 snapshot loads on c8g with a 25/105 projection:
  `COUNT=99,997,497`, baseline **27.1 GiB**. The 43-query sweep OOMs on the
  30 GiB machine because the raw `ZHDB_SAVE_NOSORT` snapshot turns
  low-cardinality string columns into per-row dictionaries. The compact
  25-column 100M snapshot projects to **12.9 GiB**, which is the target
  representation for the 105-column snapshot.
- **100M x 105 now completes on c8g.4xlarge (30 GiB)**: `streamcopy` loads
  500k-row parts, assembles the v11 snapshot one column at a time, and serving
  projects the 25 query columns. Load 3140.070 s, data 25,361,164,587 B, load
  peak 29,977 MB (under 30 GiB), serve baseline ~16.4 GiB. 42/43 queries are
  valid; query 24 (`SELECT *`) is null because the late-materialization URL
  dictionary scan exceeds the query budget. Result:
  `clickbench/zhdb/results/20261214/c8g.4xlarge.json`.
- The 100M x 105 official v11 mode2 run completed on `r6g.8xlarge`:
  load 1460.4 s, data 34,874,415,855 B, cold 52.9 s, hot 27.0 s, 43/43,
  1.187 concurrent QPS; result JSON in
  `clickbench/zhdb/results/20261213/r6g.8xlarge.json`.
- 25-column 4-way comparison, S3 staging, harness and PR #55 are done.
