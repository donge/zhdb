# zhdb on c8g.4xlarge, 2026-12-18 UTC

[Submission JSON](../../../clickbench/zhdb/results/20261218/c8g.4xlarge.json)
uses the unmodified [ClickBench driver](https://github.com/ClickHouse/ClickBench/blob/5a2f4ca2b6d3e4332ee03feba7986432274d4e3b/lib/benchmark-common.sh)
and zhdb source 12808ec. The database is built from the public source
archive. See the [system entry](../../../clickbench/zhdb/README.md)
for dependencies and staging details. The server ran on Ubuntu 24.04
ARM64 in cn-northwest-1 with 16 vCPUs, 32 GiB and one 500 GB gp2 volume.
Only ARM64 was revalidated for this commit.

The [driver log](driver.log) and [raw timings](result.csv) agree for all
129 executions. A separate full result dump from the same AWS snapshot
was checked locally against the 100M Athena Parquet using DuckDB 2.0.1
and bench/duck_compare.py --duckdb-regex. All 43 matched including
verified ties. The original on-host comparison could not locate the SQL
file. The [successful check](duckdb.log) used the repository layout.

| Metric | Value |
|---|---:|
| Import including sync | 59.906 s |
| Rows, columns | 99,997,497 × 105 |
| Snapshot | 8,980,856,421 bytes |
| Startup median | 0.064 s |
| First executions | 80.851293 s |
| First executions plus 43 startups | 83.603293 s |
| Second executions | 32.206409 s |
| Third executions | 7.463872 s |
| Sum of per-query warm minima | 7.419199 s |
| Concurrent QPS, 10 connections over 600 s | 5.325 |
| Reported concurrent error ratio | 0.000 |

A one-second sampler saw up to 25.46 GiB summed RSS across zhdb,
pgquery and python during concurrency. This measure can double-count
shared pages and miss short spikes. The driver reports the error ratio
rounded to three decimal places.

## Bottlenecks

The [earlier run](../aws-hot-20261218/queries.csv) used a different client
and a custom harness. Against its 595d41e series, warm minima fell from
8.2649 s by 10.2%, with 38 of 43 lower. Q14 fell from 661.6 to 316.1 ms.
The earlier run dropped the OS page cache before import, so the change
from 94.09 s to 59.906 s does not isolate an importer improvement.

| Warm ms | zhdb | [pgrust](https://github.com/ClickHouse/ClickBench/blob/5a2f4ca2b6d3e4332ee03feba7986432274d4e3b/pgrust/results/20261212/c8g.4xlarge.json) | [Umbra](https://github.com/ClickHouse/ClickBench/blob/5a2f4ca2b6d3e4332ee03feba7986432274d4e3b/umbra/results/20261212/c8g.4xlarge.json) |
|---|---:|---:|---:|
| Q33 | 720.7 | 76 | 146 |
| Q29 | 720.0 | 126 | 243 |
| Q23 | 599.7 | 7 | 38 |
| Q22 | 596.0 | 4 | 32 |
| Q19 | 565.3 | 248 | 208 |

These five consume 43.2% of warm time. Prioritize profiling dictionary
filtering versus text decoding for Q22 and Q23. For Q29, measure regex
work on repeated values across row groups. For Q33 and Q19, separate
partition scatter from hash probes and accumulator traffic.

Second executions cost 24.743 s more than third executions. Q32, Q31,
Q19 and Q10 account for 7.425 s of that gap. The source cache starts
admitting columns on the second access. Measure decode, dictionary
construction and cache copies separately before changing that policy.
Compare QPS with bounded query parallelism under the same 10-client load.
These are profiling hypotheses. No result cache was enabled.
