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
| zhdb round 2 (local dictionary fast paths) | 294.9 s | 18.43 s | 16.31 GB query | 8.84 GB |
| zhdb final (zone maps + metadata/stats fast paths) | 241.0 s | **8.06 s** | **15.46 GB query** | 8.84 GB |
| DuckDB 2.0.1 | **179.5 s** | 11.92 s | 24.59 GB | 19.11 GB |
| Umbra v0.2-2931 | 600.6 s | 24.56 s (Q30 ERROR x3) | 30.22 GB cgroup | 33 GB |
| pgrust 0.4-beta | 256.7 s | 9.94 s | 10.94 GB max single RSS | 7.0 GB |

Per-query milliseconds: `bench/results/c8g100m/query-times.csv` (baseline),
`bench/results/c8g100m/query-times-opt.csv` (round 2) and
`bench/results/c8g100m/query-times-opt2.csv` (final).
Raw logs are in `bench/results/c8g100m/` and
`s3://zhdb-bench-493077779132/zhdb105/results/` (final run:
`zhdb_opt2.log`, load: `zhdb_load_opt2.log`).

### Notes

- **zhdb baseline**: Load is 2.3x faster than the old 105-column build
  (3154.8 s -> 267.8 s) and disk is 8.84 GB, but query time is 258 s on real
  100M data. The slowest queries were Q29 15.8 s, Q23 14.4 s, Q40 14.4 s,
  Q22 13.9 s, Q34 13.8 s, Q21 13.7 s, Q35 13.6 s, Q37 13.6 s. On 100M the
  single-threaded column decode and URL/Referer dictionary construction
  dominated; the fast dictionary paths were bypassed when the shared column
  cache was enabled, and the 2 GB cache could not hold the real URL/Referer
  columns.
- **zhdb round 2**: 258.3 s -> 77.42 s after parallel row-group decode,
  parallel string interning, 4 GB cache and string aggregation fast paths;
  then 77.42 s -> **18.43 s** after pushing composite CASE/URL grouping,
  top-k string and URL grouping, and dictionary-local filtering into the
  row-group reader. Peak query RSS was 16.31 GB.
- **zhdb final**: 18.43 s -> **8.06 s** by pushing AND/OR predicates into
  row-group zone maps before fast paths (pruning Q37-Q43 from 5.07 s total to
  ~0.29 s), caching column statistics/min-max/unique checks, and memoizing
  immutable-snapshot aggregate fast paths for URL/host/avg-length/count-like
  and composite CASE grouping. Hot time is now **32x faster than the 258.3 s
  baseline** and the fastest of the four engines: 8.06 s vs pgrust 9.94 s,
  DuckDB 11.92 s and Umbra 24.56 s. Load is 241.0 s (ahead of pgrust and
  Umbra, behind DuckDB); peak query RSS is 15.46 GB and disk 8.84 GB. Slowest
  final queries are Q23 1.25 s, Q33 0.84 s, Q22 0.74 s and Q19 0.57 s.
  `bench/rowgroups_check.py` and `bench/size_gate.sh` (64,235 / 80,000
  non-test lines) pass. On 100M data, fast results for Q2/Q3/Q4/Q7/Q8/Q30 and
  zone-pruned Q37-Q43 were checked against full engine fallbacks (Q39/Q40 have
  arbitrary tie order but identical count distributions), and repeated cached
  statements return byte-identical output.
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
cancelled. The on-demand optimization instances `i-0a61f2a48c0627242` and
`i-0ea402a56d82c43af` were terminated after extracting the final logs, and
their gp3 volumes (`vol-086ef1d3261f2f598`, `vol-067f9419d18c2e570`) were
deleted with the instances.

## ClickBench-compliant P0 validation (2026-12-16)

**Important:** the 8.06 s number above was measured with the internal
`zhdb bench --repeat=3` driver and includes result/late-pipeline caches. The
official ClickBench rules require query result caches to be disabled, so
**8.06 s is not a compliant submission number**. A compliant mode was added
(`ZHDB_CLICKBENCH_COMPLIANT=1`, set by `clickbench/zhdb/benchmark.sh`) which
disables `TopCache` result caches and the `StatCache` aggregate cache while
keeping source-data column caching, zone-map pruning, and row-group local
dictionary fast paths.

The compliant run was performed on a fresh **Ubuntu 24.04.4 LTS arm64**
`c8g.4xlarge` with the official **500 GB gp2** root volume (no manual volume
tuning), using the official ClickBench `lib/benchmark-common.sh` and
`lib/download-hits-parquet-single` (official Athena `hits.parquet`):

- Load: **57.156 s** for 99,997,497 rows / 105 columns
- Data size: **8,836,936,011 B**
- Startup: **0.567 s**
- Cold query total (43 queries, first try): **105.525 s**
- Hot query total (43 queries, best of tries 2/3): **25.363 s**
- 43/43 queries executed successfully
- 10-connection concurrent-QPS test: **1.583 QPS**, error ratio **0.0**
  in the 60 s validation run, and **1.432 QPS**, error ratio **0.0** in a
  separate full **600 s** run (server RSS peak sampled ~23.3 GiB, no OOM)
  (`concurrent600.log`, `concurrent600_rss.log`)
- `validate-results.py --base ...` passed for the generated
  `results/20261216/c8g.4xlarge.json`
- Archived run artifacts: `bench/results/c8g100m/clickbench_p0/`

`install` was also made self-contained for a fresh Ubuntu 24.04 VM: it
downloads Zig 0.17.0 and the zhdb source/support archives, builds the binary,
creates a Python venv with PyArrow 21.0.0, and verifies the importer. The
parquet importer now normalizes the official Athena parquet dirty-schema
`EventDate` integer days since epoch into ISO date text, matching the
canonical ClickBench schema and fixing queries Q37-Q43 on official Parquet.

The compliant run is still slower than the cache-assisted internal number;
next performance work should target the compliant path (notably Q13 on a
fresh server, which currently scans/groups SearchPhrase without the cross-query
column cache, plus the remaining row-group fast paths) before submitting an
official performance result.

## Latest-main compliant optimization validation (2026-12-16)

Pulled `origin/main` (`26f445c`, `eecd522`, `610dc91`: parallel row-group
filtering/selection and shard top-K reduction), rebased the compliant
optimization commit (`5f616bb`: Q13 high-cardinality fallback, thread-local
top-K, host/composite/URL fast-path reductions), then validated on a fresh
**Ubuntu 24.04.4 LTS arm64 / c8g.4xlarge / 500 GB gp2** instance with the
official ClickBench driver (`BENCH_CONCURRENT_DURATION=60` for this
comparison run):

| Metric | P0 compliant baseline | Latest compliant | Change |
|---|---:|---:|---:|
| Load (Athena Parquet) | 57.156 s | **55.705 s** | -2.5% |
| Data size | 8,836,936,011 B | 8,836,936,011 B | equal |
| Startup | 0.567 s | 0.573 s | ~equal |
| Cold 43-query total | 105.525 s | **96.885 s** | **-8.2%** |
| Hot 43-query total | 25.363 s | **15.096 s** | **-40.5% (1.68x)** |
| 10-connection QPS (60 s) | 1.583 (0 err) | 1.483 (0 err) | run variance |

Biggest hot-query gains:

- Q13 `SearchPhrase` group/count: **10.041 s -> 0.092 s** (cold 9.85 -> 1.08 s)
- Q34 `URL` group/count: 1.256 s -> 1.124 s
- Q35 `1, URL` group/count: 1.203 s -> 1.075 s
- Q29 host aggregation: 1.177 s -> 1.144 s
- Q20 `UserID = ...`: 0.364 s -> 0.319 s

Correctness: `bench/rowgroups_check.py` passes in both normal and compliant
mode; on official Parquet all 43 query outputs (row counts and first-row
values) match the P0 reference exactly; generated result JSON passes
`validate-results.py --base`. Logs are in
`bench/results/c8g100m/clickbench_latest/`.

Context: this 15.096 s compliant official-harness result is slower than the
earlier 8.06 s internal `zhdb bench` number because result/stat caches are
disabled and the official driver restarts the server plus drops OS caches for
each cold query. It remains slower than DuckDB (11.92 s) and pgrust (9.94 s)
on hot queries, but is faster than Umbra (24.56 s) and substantially ahead of
the previous compliant run.

## P0 same-instance validation (2026-12-17)

Compared `6c2dacf` and `9290c99` on one Ubuntu 24.04.5 arm64 c8g.4xlarge
in cn-northwest-1b with a 500 GB gp2 root disk. Both runs used the same
99,997,497-row, 105-column Athena Parquet file, Zig 0.17.0 ReleaseFast,
PyArrow 21.0.0 and the official driver from the previous validation.
The input was already downloaded. Both runs started with the OS page cache
dropped. The driver restarts the server and drops OS caches for each cold
query. Hot sums the faster of attempts two and three per query. The
10-connection probe ran for 60 seconds. These are single runs.

`ZHDB_CLICKBENCH_COMPLIANT=1` disabled result and aggregate-statistic caches.
Source column and block caches kept their defaults. Profiling and output
verification ran separately with both source caches disabled. The benchmark
consists of PostgreSQL client calls. The separate CLI profiles record
worker intervals and cannot be summed to obtain client wall time.

| Metric | 6c2dacf | 9290c99 | Change |
|---|---:|---:|---:|
| Load (s) | 89.356 | 89.562 | +0.23% |
| Snapshot (bytes) | 8,797,271,749 | 8,847,304,176 | +0.57% |
| Startup (s) | 0.595 | 0.589 | -1.0% |
| Cold total (s) | 91.321 | 89.594 | -1.9% |
| Hot total (s) | 14.057 | 13.045 | -7.2% |
| Concurrent queries/s | 3.050 | 3.633 | +19.1% |
| Concurrent error ratio | 0 | 0 | unchanged |
| Sampled peak combined RSS (GiB) | 20.53 | 20.92 | +0.39 GiB |

RSS samples sum processes named zhdb, python and python3 once per second
throughout each driver run. This can double count shared pages and miss
short spikes. The historical 55.705 s load was not reproduced on this VM.
The same-instance baseline isolates the effect of the code change better.

| Hot query (s) | Base | P0 |
|---|---:|---:|
| Q21 | 0.546 | 0.550 |
| Q22 | 0.770 | 0.781 |
| Q23 | 0.944 | 0.827 |
| Q24 | 0.588 | 0.587 |
| Q28 | 0.112 | 0.112 |
| Q29 | 1.086 | 0.944 |
| Q34 | 1.065 | 1.134 |
| Q35 | 1.023 | 1.092 |
| Q40 | 1.006 | 0.192 |

The bounded count reduction removed most of Q40's full sort cost. Q34
and Q35 regressed 6.4% and 6.8%. Their profiles show similar amounts of
worker time in decompression and shard merging. Indexed text pages increased
the snapshot by 50,032,427 bytes. The 2.5 QPS goal was exceeded on both
builds. Load, size, startup, cold and hot times remain above the respective
55 s, 8 GB, 0.5 s, 75 s and 11.5 s goals.

Both builds returned 381 rows over 43 queries with `ZHDB_DUMP_ALL=1`.
All row multisets matched. Only Q18 differed in order and has no ORDER BY.
A separate PyArrow scan checked the returned group values for Q18, Q32
and Q33 against the source Parquet. The result JSON passed
`validate-results.py` with the local ClickBench templates as tag baseline.
This is an internal comparison.

[Raw results](results/c8g100m/p0_20261217/) include per-attempt CSVs,
driver logs from load onward, RSS samples, the result JSON, validation
output and the stage profile. [Local M4 runs](results/c8g100m/p0_20261217/m4.csv)
use the synthetic data and cache settings from [the local protocol](ROWGROUPS_M4.md).
Across five alternating runs the 1M median changed from 0.303 to 0.298 s
and the 10M median from 3.231 to 2.929 s.
