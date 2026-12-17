# Single-node ClickBench validation, 2026-12-17

Both systems ran Ubuntu 24.04 in cn-northwest-1b with a 500 GB gp2 root
volume. The machines ran sequentially. The source was built natively with
Zig 0.17.0. The ARM machine built before the driver, and the x86 machine
used install with local mirrors for the source archive, support library,
Zig and PyArrow 21.0.0. Public dependency downloads remain unverified.

The driver read a single 14,779,976,446-byte Athena Parquet file, loaded
99,997,497 rows and 105 columns, restarted for each cold query and used
psql for all 129 measurements. Both runs disabled result and aggregate
statistic caches and kept the default source column and block caches.
The concurrent phase used 10 connections for 600 seconds.

| Metric | c8g.4xlarge | c6i.4xlarge |
|---|---:|---:|
| Load (s) | 54.280 | 72.259 |
| Snapshot (bytes) | 8847304176 | 8847304176 |
| Median startup (s) | 0.839 | 0.852 |
| Cold sum excluding startup (s) | 82.014 | 89.034 |
| Cold sum including 43 startups (s) | 118.091 | 125.670 |
| Second run sum (s) | 96.394 | 141.016 |
| Third run sum (s) | 12.446 | 19.693 |
| Sum of faster hot times (s) | 12.413 | 19.668 |
| Concurrent QPS | 4.687 | 3.057 |
| Concurrent error ratio | 0 | 0 |
| Peak sampled combined RSS (GiB) | 21.87 | 22.43 |

RSS is the maximum of one-second sums across zhdb and Python processes
during the driver, including concurrency. Shared pages can count twice.
The column cache starts admitting columns on second use, which may
contribute to the large difference between the second and third runs.

The preceding c8g run explicitly dropped the page cache before load.
These runs used the driver's normal sync after download. Load time and
the previous 60-second concurrency measurement are not controlled A/B
comparisons. The previous cold sum including startup was 114.921 s.
The previous hot sum was 13.045 s.

## Output checks

A separate bench pass dumped the rows on each machine. Only Q18 differed
between architectures, with the same rows in another order. The query
uses LIMIT without ORDER BY. DuckDB 2.0.1 agreed on all 43 queries with
byte lengths, epoch conversions and DOTALL regex semantics, including
checks of tied rows. With DuckDB's default regex, Q29 differs on paths
containing newlines. See bench/duck_compare.py and clickbench/zhdb/README.md.
The timing files are internal measurements. The ClickBench randomized
group run with ClickHouse as reference has not been performed.
