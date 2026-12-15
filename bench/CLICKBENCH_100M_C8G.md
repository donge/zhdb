# 100M x 105 official ClickBench on c8g.4xlarge spot

Same-machine comparison of zhdb, DuckDB 2.0.1, Umbra v0.2-2931 and pgrust
0.4-beta on the official ClickBench 100M dataset (99,997,497 rows, 105
columns, 70 GB TSV from `s3://zhdb-bench-493077779132/clickbench/hits.tsv.gz`).

## Instance

- AWS China `cn-northwest-1b`, `c8g.4xlarge` **spot** (16 vCPU, 30 GiB, arm64),
  Amazon Linux 2023 kernel 6.12.
- Root volume 400 GB gp3. The first runs used the default 125 MB/s; the volume
  was then modified to 500 MB/s / 6000 IOPS and **all final numbers below were
  re-run at 500 MB/s**. The 125 MB/s logs are kept as `*_io125.log`.
- zhdb was built natively on the instance from commit `69f05b0` (AL2023
  libicu 67 + libzstd), Python 3.12 + PyArrow 21 for the CSV importer.

## Results

Best-of-3 per query, 43 official ClickBench queries. Load is wall time for the
same 70 GB TSV; peak is process RSS / container cgroup peak.

| Engine | Load | 43-query hot | Peak memory | Disk |
|---|---:|---:|---:|---:|
| zhdb (row-group build) | 267.8 s | 258.3 s | 17.73 GB query / 3.59 GB load | 8.84 GB |
| DuckDB 2.0.1 | **179.5 s** | 11.92 s | 24.59 GB | 19.11 GB |
| Umbra v0.2-2931 | 600.6 s | 24.56 s (Q30 ERROR x3) | 30.22 GB cgroup | 33 GB |
| pgrust 0.4-beta | 256.7 s | **9.94 s** | 10.94 GB max single RSS | 7.0 GB |

Per-query milliseconds: `bench/results/c8g100m/query-times.csv`.
Raw logs are in `bench/results/c8g100m/` and
`s3://zhdb-bench-493077779132/zhdb105/results/`.

### Notes

- **zhdb**: Load is 2.3x faster than the old 105-column build (3154.8 s -> 267.8 s)
  and disk is 8.84 GB, but query time is 258 s on real 100M data. The slowest
  queries are Q29 15.8 s, Q23 14.4 s, Q40 14.4 s, Q22 13.9 s, Q34 13.8 s,
  Q21 13.7 s, Q35 13.6 s, Q37 13.6 s. On 100M the single-threaded column decode
  and URL/Referer dictionary construction dominate; the fast dictionary paths
  are currently bypassed when the shared column cache is enabled, and the 2 GB
  cache cannot hold the real URL/Referer columns.
- **DuckDB**: load 179.5 s, hot 11.92 s, matches the prior official range
  (~13.5 s).
- **Umbra**: query 30 (the 90 `SUM(ResolutionWidth + k)` query) fails 3x with
  `numeric overflow` because the official ClickBench `create.sql` used here
  declares `resolutionwidth smallint`; 42/43 queries succeed. Memory peak is
  30.22 GB on a 30 GiB machine, so it is at the OOM edge and likely thrashing
  on the 33 GB database; this explains 24.56 s versus the earlier 2.23 s
  official figure.
- **pgrust**: used the official prebuilt `pgrust-0.4-beta` package with
  `USING pgrcolumnar` and `sorted_by = 'CounterID, EventDate, UserID,
  EventTime, WatchID'`; load 256.7 s, hot 9.94 s, 43/43 queries.

## Compare with the local 10M synthetic run

At 10M synthetic the new row-group build led all four (1.54 s hot, 22 s CSV
load). At 100M official real data it wins neither hot nor load: the 10x larger
high-cardinality URL/Referer/SearchPhrase columns expose single-thread decode
and the 2 GB cache limit. This run is the baseline for the next 100M
optimization round.

## Cleanup

The spot instance, its 400 GB volume, the temporary security group and key
pair were deleted after extracting the logs; spot request `sir-j97qk52m` was
cancelled.
