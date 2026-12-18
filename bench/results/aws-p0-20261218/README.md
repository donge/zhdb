# zhdb single-node A/B on 2026-12-18

The [86 measurements](queries.csv) compare the pre-P0 commit d8a73b3 and
35a94d0. Both ran on the same temporary c8g.4xlarge in cn-northwest-1b
with 16 vCPUs, 32 GiB RAM, no swap and a 500 GB gp2 root volume. The
host used Ubuntu 24.04 arm64, Zig 0.17.0 ReleaseFast, support e8a6dfc,
and PyArrow 21.0.0. Neither build used query results or aggregate
statistics from previous executions. Source column and block budgets
were the defaults (4096 and 1024 MiB).

| Metric | d8a73b3 | 35a94d0 |
|---|---:|---:|
| Load including sync (s) | 90.16 | 89.92 |
| Load maximum RSS (KiB) | 2930884 | 3033632 |
| Snapshot (bytes) | 8847304184 | 8848654104 |
| Median start to readiness (s) | 0.174 | 0.176 |
| First execution sum without startup (s) | 81.6921 | 78.7007 |
| First execution sum with startup (s) | 88.6405 | 85.9736 |
| Second execution sum (s) | 70.2865 | 69.9869 |
| Third execution sum (s) | 9.7813 | 9.6163 |
| Sum of per-query warm minima (s) | 9.7510 | 9.6014 |
| Largest single-server VmHWM (GiB) | 7.890 | 7.385 |

## Procedure

Each revision was built natively and loaded the same 14,779,976,446-byte
Athena Parquet input (99,997,497 rows and 105 columns) using its own
clickbench/zhdb/load. The baseline loaded first. Both loads and every
server start were preceded by sync and a Linux page-cache drop. This
differs from the load procedure in the December 17 P1 run.

For each of the 43 statements in queries.sql, the baseline ran first on
odd queries and the candidate first on even ones. Each build started a
fresh server and polled check until ready. Three invocations of the
repository query script each opened a local psql connection. Times include
client startup and result transfer. VmHWM came from the server's proc
status after the third execution. Load RSS came from GNU time. One paired
round, no concurrent workload. This is a local comparison on EC2, not a
leaderboard submission or evidence of a statistically stable 1.53% gain.

## Findings

The candidate had a lower warm minimum on 30/43 queries. Q33 peak RSS
fell from 7.89 to 5.93 GiB and Q19 became the peak. Q40 improved by
29.6 ms, Q33 by 26.8 ms and Q9 by 24.8 ms. Q16 regressed by 18.1 ms.
Q29, Q23 and Q22 still accounted for 31.1% of the candidate warm total.
The second execution remained over seven times as expensive as the third.

## Correctness

After timing, both binaries ran a separate complete CLI scan with
ZHDB_DUMP_ALL=1. Both sets of results matched 43/43 against DuckDB 2.0.1
on the original Parquet using bench/duck_compare.py --duckdb-regex,
including byte lengths and verified ties. The timed psql invocations also
completed successfully. Their output was not used for the DuckDB check.
