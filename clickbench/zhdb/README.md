# zhdb ClickBench draft

This directory is a **draft**, not a submitted result. It follows the
ClickBench system layout: `benchmark.sh`, `install`, `load`, `start`,
`stop`, `check`, `query`, `data-size`, `create.sql`, `queries.sql`,
`schema.tsv`, and `template.json`.

## What works

On the official `c8g.4xlarge` (16 vCPU, 30 GiB), the 105-column loader and
all 43 official queries run end-to-end on a 1,000,000-row slice:

```
load: 10.22 s, 638,728 KiB peak RSS
snapshot: 126,737,640 B
43/43 queries, 3119.6 ms total over psql
```

The EC2 run also found and fixed a Linux/arm64 crash: Q9's radix-sort worker
put a 1 MiB histogram on a 1 MiB thread stack. Commit `4bdf943` uses a 13-bit
digit (64 KiB histogram).

## Why it is not submitted

The full 100M load does not fit the official 30 GiB machine. The columnar
builder holds the whole table while loading; the 1M slice already peaks at
638 MiB, so 100M extrapolates to about 64 GiB. The current `load` script
would be OOM-killed on `c8g.4xlarge`.

The official Rayforce result on the same machine is `load 130 s`,
`data 20.94 GB`, `hot 4.036 s`; the 1M zhdb query extrapolates to roughly
312 s hot. The remaining gaps are a streaming loader, native timestamp/date
storage, key indexes for `UserID`/`URLHash`/`RefererHash`, and parallel
scan/aggregation.

See `docs/clickbench-ec2.md` for the measurements and the fix.
