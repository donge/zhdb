# ClickBench EC2 verification (c8g.4xlarge spot)

This is the official-machine check for a potential ClickBench submission. It
is a verification report, not a submitted result.

## Machine and build

- Instance: `i-0b1076a590bea43e4`, **c8g.4xlarge spot** (16 vCPU, 30 GiB,
  500 GB gp3), cn-north-1b. This is one of ClickBench's official
  `c8g.4xlarge` machines.
- OS: Amazon Linux 2023, kernel 6.12, aarch64.
- Compiler: Zig 0.17.0 (aarch64-linux), `zig build --release=fast`.
- Commit: `4bdf943`.

## Official 1M / 105-column end-to-end run

The first 1,000,000 rows of `hits.tsv.gz` were used to validate the
105-column path and the official 43 queries end-to-end on the EC2 machine.
The full 78 GB TSV download was started, but the 100M load was not attempted:
the measured 1M load peak already extrapolates to ~64 GiB on a 30 GiB
machine (see below), so it would be OOM-killed.

```
rows: 1,000,000
columns: 105 (ClickBench create.sql order)
snapshot: 126,737,640 B
load: 10.22 s, 638,728 KiB peak RSS
server: zhdb serve --db=hits1m.zdb --port=5432
queries: 43/43, 3119.6 ms total (psql \timing, one run)
```

Slowest queries on 1M:

| Query | Time | Query |
|---|---:|---|
| Q19 | 1682.3 ms | `SELECT UserID ... WHERE UserID = ...` |
| Q43 | 1077.5 ms | `DATE_TRUNC('minute', EventTime) ...` |
| Q40 | 98.6 ms | CASE/group by |
| Q29 | 70.9 ms | REGEXP_REPLACE |
| Q33 | 29.2 ms | REGEXP_REPLACE/group by |

The draft submission harness in `clickbench/zhdb/` was also smoke-tested
on this snapshot: `./start`, `./check`, `./data-size` and `./query` work.
The first `COUNT(*)` after a cold start takes 2.416 s (server open + lazy
column warm-up); the next two take 4.2-4.6 ms.

## Crash found and fixed on EC2

Before `4bdf943`, Q9 (`COUNT(DISTINCT UserID) GROUP BY RegionID`)
segfaulted on this 16-vCPU Linux/arm64 machine. The gdb backtrace:

```
#0 columnar.sortedGroupedDistinct.B.run at src/columnar.zig:855
#1 Thread.callFn
#2 Thread.PosixThreadImpl.spawn...entryFn
```

The worker threads are spawned with a 1 MiB stack. `radixSortInto(17, ...)`
declared a `[1 << 17]usize` histogram, exactly 1 MiB, on that stack. The
histogram alone exhausted the stack on Linux; macOS survived because its
thread stacks are larger. `4bdf943` uses a 13-bit digit (64 KiB histogram,
one extra pass). Q9 and all 43 queries now pass on EC2.

## Comparison with RayforceDB's official c8g.4xlarge result

RayforceDB's `results/20261106/c8g.4xlarge.json`:

```
load_time: 130 s
data_size: 20,944,030,989 B
cold 43-query total: 32.358 s
hot 43-query total:  4.036 s
```

Linear extrapolation of the 1M zhdb run to 100M:

| Metric | zhdb (extrapolated) | Rayforce (official) |
|---|---:|---:|
| Load time | ~1022 s | 130 s |
| Peak load RSS | ~63.9 GB | n/a |
| Data size | ~12.67 GB | 20.94 GB |
| Hot 43-query total | ~312 s | 4.036 s |

The loader peak makes the full 100M load impossible on the 30 GiB official
machine: the 1M load already peaks at 638 MiB because the columnar builder
holds the whole table in memory. The data size is the one metric where zhdb
would win.

## Verdict

The current engine is **not ready** for a competitive ClickBench 100M
submission on c8g.4xlarge:

1. The 105-column loader needs a streaming/chunked builder to fit 30 GiB;
   the current builder extrapolates to ~64 GiB.
2. Q19's unindexed point lookup and Q43's text-timestamp parsing dominate the
   query time; at 100M they extrapolate to hundreds of seconds versus
   Rayforce's 4 seconds.
3. The engine is single-threaded; the official machine has 16 vCPUs.

A real submission needs, in order: a block-streaming loader, native
timestamp/date storage, key indexes for UserID/URLHash/RefererHash, and
parallel scans/aggregation. The EC2 run and the radix-stack fix are the
foundation; they are not a #1 result yet.
