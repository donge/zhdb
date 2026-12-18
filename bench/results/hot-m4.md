# Local hot query comparison

[Per-query medians](hot-m4.csv) compare c5fc087 with this change on Apple M4
using Zig 0.17.1 ReleaseFast and the same 105-column snapshot per scale.
Inputs are prefixes of the ClickBench Parquet data. The CLI excludes
PostgreSQL transport. OS pages and source caches remain enabled. SQL
result caching is disabled.

Run `python3 bench/hot_compare.py BASE CANDIDATE SNAPSHOT --rounds 3`.
Each query gets a fresh process per build and round. For each round take
the faster of executions two and three. Sum the 43 per-query medians.
The recorded runs used one round followed by a two-round invocation.

| Rows | Base first ms | New first ms | Base hot ms | New hot ms |
|---|---:|---:|---:|---:|
| 1M | 545.936 | 478.734 | 354.016 | 273.706 |
| 10M | 3751.727 | 2931.881 | 1808.519 | 1209.068 |

Q27 trades slower hot execution for lower first execution time at both
scales. The two-key plan still opens the secondary string page in every
surviving group. Q35 first execution also increased at 10M.

10M matched DuckDB on 43 queries using bench/duck_compare.py (byte lengths,
DOTALL). At 100M, 40 outputs matched the previously verified baseline
exactly. Q18, Q32 and Q33 passed DuckDB membership checks against Parquet,
with equal rank values for Q32 and Q33. No 100M hot comparison was measured.

## December 18 follow-up

[Raw CLI timings](hot-m4-topn-regex.csv) compare merge dde7c6d against
block pruning, LIKE and regex changes on the same snapshots. The merge
includes the generic regex engine from 6435532. Use this new baseline for
Q29. One round of hot_compare.py, taking the minimum of runs two and three,
gave 519 vs 423 ms at 1M and 2900 vs 1932 ms at 10M. Q29 alone saved
999 ms at 10M. The remaining queries combined got 31 ms slower.
The 10M result matched DuckDB on all 43 queries with --duckdb-regex.

## Reusing decoded string blocks in filtered grouping

[Three 10M rounds](hot-m4-blocks.csv) compare 02fc1cf and the block reuse
change using one round then two rounds of hot_compare.py. Each process
runs one query three times with result caching disabled. The sum of
per-query median warm minima fell from 1392.59 to 1331.35 ms. Individual
rounds varied, including a slower first round. Q22 fell from 82.04 to
33.30 ms and Q23 from 137.54 to 63.23 ms. The second execution admits
blocks and rose from 83.91 to 123.29 ms and 146.95 to 179.94 ms respectively.

Separate macOS time -l runs showed Q22 peak RSS rising from 300 to 633
MiB and Q23 from 429 to 841 MiB. The existing ZHDB_RG_BLOCK_MB budget
defaults to 1024 MiB per source. Zero disables it. Only full source blocks
are admitted. The 10M output matched DuckDB (43/43 with --duckdb-regex).
