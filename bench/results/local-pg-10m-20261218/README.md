# Local 10M PostgreSQL client comparison

Both clients used the same zhdb server binary (595d41e), the same 10M
row, 105-column ZRG4 snapshot (925,361,964 bytes), and the same 43 SQL
statements on macOS arm64. ZHDB_CLICKBENCH_COMPLIANT=1 and
ZHDB_RESULT_CACHE=0. These are client measurements on a local sample.
The operating system page cache was left intact.

For each client and SQL, start a fresh server, check readiness with
pgquery and run the query three times. Alternate client order by SQL
and round. Both Bash 5 wrappers read SQL from stdin and use EPOCHREALTIME
immediately before launching the process and immediately after it exits.
This includes local TCP connection setup and all result output. The baseline
uses psql 19 with -X -v ON_ERROR_STOP=1 -tAc and default transport negotiation.
The candidate uses libpq 19 with SSL and GSS encryption disabled on loopback.
Each process connects once and exits. Neither uses a connection pool.

[Raw timings](queries.csv) are in ms. For each SQL and client take the
minimum of runs two and three within each round, then the median across
three rounds. Sum these 43 medians. The relative factor is the geometric
mean of (pgquery_ms + 10) / (psql_ms + 10) across the same 43 pairs.

The total fell from 1858.122 to 1557.106 ms (16.2%). The relative factor
was 0.8392. Of 43 medians, 41 improved. Q10 rose from 61.900 to 66.397 ms
and Q14 from 73.220 to 75.520 ms. All three rounds returned matching row
multisets for each pair of third executions. Invalid SQL returned nonzero.
These comparisons do not establish AWS 100M timings.
