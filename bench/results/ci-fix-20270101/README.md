# CI fixes and bounded Q29 aggregation

The PostgreSQL 18.6 UUID regression fails on the published v0.1.0 binary after the year rolled to 2027. Its year offset had been converted to a fixed number of seconds. Integer calendar months now shift the UTC date with month-end clamping, and the UUID range is checked before converting to an integer.

The CI line-count command reports 63,174 Zig lines after removing unreachable partition and raw snapshot experiments in the CLI. The limit remains 65,000.

## 10M ClickBench

Local ReleaseFast tests used the existing 10M fine40 snapshot with result caching disabled. [Three full sweeps](10m-summary.csv) compared against bit54 and matched all 129 outputs in order. The aggregate timing was 286.677 → 284.405 ms. Other verification work ran during this sweep, so the timing is for context.

Q29 with its original MIN and HAVING returned the same 13 rows, with 34.802 → 33.078 ms. For the MAX variant, HAVING was scaled to COUNT(*) > 10000 to exercise the output boundary. The old generic execution and the new dictionary aggregation returned the same 25 rows in order. Timing was 3340.480 → 33.118 ms and process peak RSS was 5.97 → 0.67 GiB. MIN and MAX share the same grouping and merge logic. No 100M or Spot test was run.
