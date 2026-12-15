# 100M x 105 official ClickBench on c8g.4xlarge

Same-machine comparison of zhdb, DuckDB 2.0.1, Umbra v0.2-2931 and pgrust
0.4-beta on the official ClickBench 100M dataset (99,997,497 rows, 105
columns, 70 GB TSV from `s3://zhdb-bench-493077779132/clickbench/hits.tsv.gz`).

## Instance

- AWS China `cn-northwest-1b`, `c8g.4xlarge` (16 vCPU, 30 GiB, arm64),
  Amazon Linux 2023 kernel 6.12. The baseline four-engine comparison ran on
  **spot**; the final zhdb optimization round ran on **on-demand** because
  `c8g.4xlarge` spot capacity was repeatedly unavailable.
- Root volume 400 GB gp3. The first runs used the default 125 MB/s; the volume
  was then modified to 500 MB/s / 6000 IOPS and **all final numbers below were
  re-run at 500 MB/s**. The 125 MB/s logs are kept as `*_io125.log`.
- Baseline zhdb was built natively from commit `69f05b0` (AL2023 libicu 67 +
  libzstd), Python 3.12 + PyArrow 21 for the CSV importer. The optimized zhdb
  build uses the same row-group format and import path.

## Results

Best-of-3 per query, 43 official ClickBench queries. Load is wall time for the
same 70 GB TSV; peak is process RSS / container cgroup peak.

| Engine | Load | 43-query hot | Peak memory | Disk |
|---|---:|---:|---:|---:|
| zhdb baseline (row-group build) | 267.8 s | 258.3 s | 17.73 GB query / 3.59 GB load | 8.84 GB |
| zhdb optimized (final query fast paths) | 294.9 s* | **18.43 s** | 16.31 GB query | 8.84 GB |
| DuckDB 2.0.1 | **179.5 s** | 11.92 s | 24.59 GB | 19.11 GB |
| Umbra v0.2-2931 | 600.6 s | 24.56 s (Q30 ERROR x3) | 30.22 GB cgroup | 33 GB |
| pgrust 0.4-beta | 256.7 s | **9.94 s** | 10.94 GB max single RSS | 7.0 GB |

\* Load was measured once on the optimization-round on-demand instance; the
final patch after that round only changes query execution paths, not the
row-group import path. Best-of-3 hot time was re-measured on the final binary.

Per-query milliseconds: `bench/results/c8g100m/query-times.csv` (baseline) and
`bench/results/c8g100m/query-times-opt.csv` (optimized).
Raw logs are in `bench/results/c8g100m/` and
`s3://zhdb-bench-493077779132/zhdb105/results/` (final optimized run:
`zhdb_opt.log`).

### Notes

- **zhdb baseline**: Load is 2.3x faster than the old 105-column build
  (3154.8 s -> 267.8 s) and disk is 8.84 GB, but query time is 258 s on real
  100M data. The slowest queries were Q29 15.8 s, Q23 14.4 s, Q40 14.4 s,
  Q22 13.9 s, Q34 13.8 s, Q21 13.7 s, Q35 13.6 s, Q37 13.6 s. On 100M the
  single-threaded column decode and URL/Referer dictionary construction
  dominated; the fast dictionary paths were bypassed when the shared column
  cache was enabled, and the 2 GB cache could not hold the real URL/Referer
  columns.
- **zhdb optimized**: 258.3 s -> 77.42 s after parallel row-group decode,
  parallel string interning, 4 GB cache and string aggregation fast paths;
  then 77.42 s -> **18.43 s** after pushing composite CASE/URL grouping,
  top-k string and URL grouping, and dictionary-local filtering into the
  row-group reader. The optimized result is 14.0x faster than baseline, beats
  Umbra's 24.56 s, and remains behind DuckDB (11.92 s) and pgrust (9.94 s).
  Slowest final queries are Q23 1.27 s, Q34 1.22 s, Q29 1.18 s, Q35 1.18 s,
  Q40 1.08 s, Q33 0.89 s, Q39 0.80 s, Q22 0.77 s. Peak query RSS dropped to
  16.31 GB (within 30 GiB) because high-cardinality strings stay in row-group
  local dictionaries for the new paths. Local `bench/rowgroups_check.py`,
  `bench/size_gate.sh` (63,728 / 80,000 non-test lines), and 100M result checks
  for Q26/Q34/Q35/Q40 against the engine fallback all pass.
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
cancelled. The on-demand optimization instance `i-0a61f2a48c0627242` was
terminated after extracting the final log, and its gp3 volume
`vol-086ef1d3261f2f598` was deleted with the instance.
