# 100M PostgreSQL warm query comparison

[Paired measurements](queries.csv) on one c8g.4xlarge in cn-northwest-1b,
16 vCPUs, 32 GiB, 500 GB gp2, Ubuntu 24.04 ARM64, Zig 0.17.0 ReleaseFast,
PyArrow 21.0.0. Both builds imported the same 14,779,976,446 byte Parquet
file with 99,997,497 rows and 105 columns. Load includes sync.

For each query and build, drop the Linux page cache, start a fresh server,
wait for readiness, execute the same SQL three times via the PostgreSQL
client and stop the server. Alternate build order by query number.
ZHDB_CLICKBENCH_COMPLIANT=1 and ZHDB_RESULT_CACHE=0. Warm time is
the sum of min(second, third) per query. One pair per SQL limits the
precision of small differences. These are internal measurements.

| Metric | 35a94d0 | 595d41e |
|---|---:|---:|
| Load seconds | 90.19 | 94.09 |
| Load RSS KiB | 2853384 | 7732224 |
| Snapshot bytes | 8848654104 | 8980856421 |
| Cold seconds with startup | 88.2122 | 85.5857 |
| Cold seconds without startup | 81.5941 | 78.7117 |
| Second seconds | 68.7204 | 32.5187 |
| Third seconds | 9.5514 | 8.2819 |
| Warm seconds | 9.5126 | 8.2649 |
| Maximum server VmHWM GiB | 7.384 | 7.386 |

19 of 43 warm minima improved. Q21–23 and Q29 accounted for 1.282 s
of savings by reusing decoded blocks within the combined 5 GiB budget.
For Q29, server peak rose from 2.71 to 5.86 GiB. Q14, Q19 and Q33
together took 1.952 s versus 1.924 s previously. Reusing partition
hashes has no demonstrated net warm benefit here. These paired builds
change multiple paths, so this comparison cannot isolate their effects.

ZRG4 adds optional compressed dense integer IDs. Older binaries require
a fresh import with ZHDB_RG_INT_MB=0. The new reader also accepts ZRG1–3.
The default 1536 MiB limit covers retained integer candidate arrays only.
Arrow dictionary construction and compression need additional memory.

Both 100M query dumps matched DuckDB 43/43 including verified ties
using bench/duck_compare.py with --duckdb-regex.
