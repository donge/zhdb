# Row-group cache admission and ZRG2 on Apple Silicon

The baseline is ba6a579. Both release binaries ran locally with query result
and aggregate-statistic caches disabled. These are CLI measurements with
warm OS pages and no forced eviction. They exclude PostgreSQL transport.

## First 10 million rows of the Athena Parquet file

Each SQL statement ran three times in its own process. The order of the
old and new binaries alternated by query and round. The CSV contains
per-query medians from three rounds in milliseconds. Summing those medians
gives the following results.

| Execution | Baseline (ms) | New (ms) |
|---|---:|---:|
| First | 4255.0 | 4091.3 |
| Second | 6154.4 | 4857.4 |
| Third | 1922.8 | 1898.8 |

The second run includes admission to the source column cache. Integer
dictionaries are now considered for direct grouping keys and DISTINCT
aggregate arguments. Dictionary construction writes IDs during insertion.
The snapshot grew by eight bytes for the directory length.

## Full 99,997,497 rows

Local import with four workers took 75.98 s and wrote 8,841,624,413 bytes.
The ZRG1 control was reconstructed from the same compressed payloads
by interleaving the headers. Using the new reader, 30 alternating starts
per file after one warm-up gave median process wall times of 8.74 ms
for ZRG1 and 3.79 ms for ZRG2 with SELECT 1. This does not measure
cold EC2 server startup.

In separate correctness runs the new binary matched DuckDB on 43/43
queries at both scales. The 100M sweep used a 512 MiB column cache.
The checker used byte lengths and DOTALL as documented in
clickbench/zhdb/README.md. The timing probes used the default cache size.

The following repeat probes used two processes per binary and query,
alternating order. Second is the median of the two second executions.
Hot is the median over executions 3 through 5 of both processes.
All values are milliseconds. The small sample is noisy, especially Q10.

| Query | Input old/new | Second old | Second new | Hot old | Hot new |
|---|---|---:|---:|---:|---:|
| Q5 | ZRG1/ZRG2 | 3173 | 2428 | 94 | 121 |
| Q9 | ZRG1/ZRG2 | 5864 | 4292 | 679 | 820 |
| Q10 | ZRG1/ZRG2 | 4960 | 3939 | 736 | 821 |
| Q5 | ZRG1/ZRG1 | 3036 | 2377 | 91 | 91 |
| Q9 | ZRG1/ZRG1 | 4195 | 3930 | 572 | 734 |
| Q10 | ZRG1/ZRG1 | 5525 | 5738 | 967 | 920 |

Q9 remains slower after admission even with identical input. The new
cache heuristic trades some repeated-query performance for lower
admission costs. No cloud ranking was inferred from these measurements.

## Follow-up on grouped COUNT DISTINCT

The grouped-distinct-m4.csv comparison uses 8cb1e06 as the baseline.
Both binaries read the same ZRG2 snapshots. Each fresh process repeated
one statement five times. Order alternated over three paired rounds on
10M and six on 100M. The first three 100M rounds tested Q9 first, the
last three tested Q10 first. All repeated rows matched the baseline.
The new binary passed the separate 43-query DuckDB check on 100M
with the same comparison settings as above.

| 100M metric | Q9 old | Q9 new | Q10 old | Q10 new |
|---|---:|---:|---:|---:|
| Median first (ms) | 766 | 556 | 1126 | 983 |
| Median second (ms) | 3123 | 3023 | 3443 | 3482 |
| Median of min(second, third) (ms) | 534 | 486 | 773 | 686 |
| Median process peak RSS (MiB) | 2905 | 2906 | 3069 | 3235 |

This machine has 10 logical CPUs. The previous bit mask used only four
partitions at this worker count. Results on power-of-two worker counts
may differ. Q10 still has a high second-run cost and higher median RSS.
