# Local 10M grouped queries

[Raw timings](queries.csv) compare 8c4d5ed (base) and feb4319 (candidate)
on macOS arm64 using the same 925,361,964 byte 10M-row ZRG4 snapshot.
Both used ZHDB_CLICKBENCH_COMPLIANT=1 and ZHDB_RESULT_CACHE=0. The OS
page cache was left intact. These are four focused queries.

Each pair alternated build order. The engine series used bench/hot_compare.py
for seven rounds. The PostgreSQL series used five rounds with a fresh server
per query and build, and the same libpq client from 8c4d5ed. Each round ran
the query three times. The table gives the median of the per-round minima
of runs two and three in milliseconds.

| SQL | Engine base | Engine candidate | PG base | PG candidate | PG wins |
|---|---:|---:|---:|---:|---:|
| Q14 | 59.399 | 37.855 | 65.889 | 44.181 | 5/5 |
| Q19 | 72.547 | 72.510 | 91.760 | 88.167 | 3/5 |
| Q31 | 28.035 | 30.485 | 40.718 | 37.222 | 3/5 |
| Q33 | 69.776 | 76.651 | 82.377 | 85.001 | 2/5 |

Only Q14 uses the new distinct ranking path. Q33 was slower in both
series. Experiments with deferred sums, additional partitions and
count-only updates were removed before this comparison. The candidate
passed bench/rowgroups_check.py and all 43 queries matched DuckDB on
this snapshot with --duckdb-regex, including verified ties.
