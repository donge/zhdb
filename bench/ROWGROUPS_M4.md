# Local row-group comparison

[Raw runs](results/rowgroups-m4.csv) compare base `5bd458b` and the unified
row-group executor on Apple M4, macOS, Zig 0.17.1 ReleaseFast. Each binary
loaded the same synthetic 105-column Parquet data into its own snapshot.
The 1M and 10M inputs use 5 and 50 variants of a 200k-row seed. The data
has much more repetition than the official AWS dataset.

Each row records one fresh CLI process running the 43 queries in
`clickbench/zhdb/queries.sql` once. The first build alternates by round.
Wall time and maximum process RSS come from wait4. The OS page cache stayed
enabled. The following settings disable result, statistic, column and block caches.

```sh
export ZHDB_CLICKBENCH_COMPLIANT=1 ZHDB_RG_CACHE_MB=0 ZHDB_RG_BLOCK_MB=0
zig-out/bin/zhdb copy hits.parquet hits.zdb
zig-out/bin/zhdb bench --db=hits.zdb clickbench/zhdb/queries.sql
```

| Median of five runs | Base | New |
|---|---:|---:|
| 1M wall time | 0.379 s | 0.344 s |
| 10M wall time | 4.313 s | 3.828 s |
| 10M maximum RSS | 819 MiB | 794 MiB |
| 10M Q28 | 38.98 ms | 12.38 ms |
| 10M snapshot | 307,173,590 B | 307,092,113 B |

The new 10M runs ranged from 3.491 to 6.037 s. Q34 and Q35 both slowed
in the full suite. A separate six-round subset gave mixed results.
Q23 and Q40 returned zero rows on this seed. The row-group regression
test covers nonempty results separately. Q14, Q15, Q17, Q18 and Q19
showed differences in tied or unordered rows across runs.

A short PostgreSQL simple-protocol check with one pass per connection
gave 129.57 vs 193.72 queries/s for 10 connections on 1M and 4.765 vs
4.213 seconds for one connection on 10M. Repeat with the official driver
on 100M before drawing conclusions about sustained throughput.

Use `ZHDB_PROF=1` to log the selected operator and elapsed microseconds.
For fallback queries the reported time covers only fast-path selection.
