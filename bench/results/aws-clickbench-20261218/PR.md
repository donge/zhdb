# Add zhdb with a single-node c8g.4xlarge result

This adds [zhdb](https://github.com/donge/zhdb), a single-node analytical
SQL database written in Zig, in the Enthusiast category. The entry uses
the shared driver, a persistent compressed columnar snapshot and a
libpq client. Each timed process opens a new PostgreSQL connection
and emits the complete result. Query result caches are disabled.

The included ARM64 result was measured on Ubuntu 24.04 with a 500 GB
gp2 volume on 2026-12-18 UTC. Source archives, compiler, Python wheels
and the single official Athena Parquet file were staged before the run.
The system README documents the versions and reproduction steps.

- All 43 queries completed three runs with a cold restart per query.
- The concurrent test ran with the default 10 clients for 600 seconds.
- A separate output dump from the measured snapshot matched DuckDB for
  all 43 queries including verified ties.
- The result passed validate-results.py against ClickBench 5a2f4ca2.
