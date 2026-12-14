# zhdb ClickBench draft

This directory is a **draft**, not a submitted result. It follows the
ClickBench system layout: `benchmark.sh`, `install`, `load`, `start`,
`stop`, `check`, `query`, `data-size`, `create.sql`, `queries.sql`,
`schema.tsv`, and `template.json`.

## Loading headerless TSV

Run `./zhdb copy hits.tsv hits.zdb --schema=schema.tsv` to keep the input
for repeated runs. The benchmark's `./load` removes the input on success.
The schema file contains one `#schema:` line. Each row must have the
declared field count. Set `ZHDB_STREAM_JOBS` to 1–64 to limit concurrency
(default 16). Small files use fewer workers.

Workers encode numeric blocks as they parse. They share string dictionaries
and keep LZ4-compressed ID blocks until the shard offsets are known.
The writer emits ZDB11 chunks in shard order and row ranges in input order.
Run `bash bench/fused_copy_check.sh` from the repository root after building.

## Historical baseline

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

The previous full-table builder exceeded the 30 GiB target. The fused
path still keeps encoded blocks and dictionaries in RAM until output.
A full 100M run on c8g.4xlarge is needed to measure peak RSS, load time,
snapshot size and query performance. Each decoded dictionary must fit
32-bit byte offsets.

The official Rayforce result on the same machine is `load 130 s`,
`data 20.94 GB`, `hot 4.036 s`; the 1M zhdb query extrapolates to roughly
312 s hot. The remaining gaps are a streaming loader, native timestamp/date
storage, key indexes for `UserID`/`URLHash`/`RefererHash`, and parallel
scan/aggregation.

See `docs/clickbench-ec2.md` for the measurements and the fix.
