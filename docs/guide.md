# zhdb · Developer guide

## Build and test

```bash
# Release build and unit tests
zig build --release=fast
zig build test

# Internal pg_regress-style suites (SQL semantics + columnar analytics)
./test/run.sh

# Official PostgreSQL 18.6 regression (100 files)
./test/pg18/run.sh

# One official test
./test/pg18/run.sh select_having
```

Protocol probes run against a live server:

```bash
./zig-out/bin/zhdb serve --port=5432 --scram-sha-256 --password=postgres &
python3 tests/pg_protocol_probe.py 5432 postgres
python3 tests/pg_extended_probe.py 5432
```

Additional checks: `tests/index_scan_test.sh`, `tests/join_plan_test.sh`,
`tests/jit_test.sh`, `tests/storage_test.sh`, `tests/tls_test.sh`,
`tests/clickbench43_test.sh`, `tests/pg_catalog_test.py`.

## Continuous integration

GitHub Actions runs on every push to `main` and every pull request:

| Workflow | What it does |
|---|---|
| [`ci.yml`](../.github/workflows/ci.yml) | line budget, release build + unit tests, 18 internal suites, 100 official PostgreSQL tests, protocol probes |
| [`release.yml`](../.github/workflows/release.yml) | on a `v*` tag, builds Linux x86_64/aarch64 and macOS arm64 tarballs and publishes a GitHub Release |

The official PostgreSQL schedule runs with `PG18_JOBS=4`, and the whole CI run
takes about 4–5 minutes on GitHub-hosted runners. Each job has a fixed timeout
and the Zig build cache is restored between runs.

## Architecture

| File | Responsibility |
|---|---|
| `lib/sql/sql.zig` | lexer and recursive-descent parser (SELECT/DDL/DML, joins, subqueries, set operations) |
| `src/engine.zig` | catalog, type/value semantics, expression evaluation, row execution, transactions |
| `lib/columnar/columnar.zig` | columnar encoding, predicates, group hash, sort, DISTINCT, Top-K, materialized keys |
| `deps/zhdb-support/src/jit.zig` | ARM64 copy-and-patch JIT for grouped aggregation |
| `lib/columnar/storage.zig` | snapshot blocks, min/max pruning, streaming aggregation, sparse indexes |
| `src/pg.zig` | PostgreSQL v3 protocol: auth, TLS, simple/extended query, prepared statements, COPY IN |
| `deps/zhdb-support/src/wal.zig` | statement WAL and replay for crash recovery |
| `deps/zhdb-support/src/lockmgr.zig` | table locks and deadlock detection |
| `deps/zhdb-support` | reusable Zig libraries: btree, LZ4, regex VM, TLS 1.3, allocator, geometry, JSON, datetime, CSV, text, decimal |

The build exports two Zig modules. Use `dependency.module("zhdb-sql")` for
the parser and AST. Use `dependency.module("zhdb-columnar")` for columnar
execution and its `.storage` namespace for snapshots. The latter depends on
the former and links zstd. Neither imports the application or SQL execution
engine. Both use the same Value type from zhdb-support.

Run `zig build test-sql`, `zig build test-columnar` or `zig build test-engine`
individually, or `zig build test` for all three. CI limits Zig sources to
50,000 lines in `src/` and 65,000 in `src/` and `lib/` combined.

### Storage model

- Columnar contiguous arrays with dictionary-encoded strings and adaptive
  integer widths (i8/i16/i32/i64), bit-packed per block.
- Block-level min/max statistics (zone maps) prune predicates before scanning;
  sorted dictionary ranks let string range comparisons run as integer comparisons.
- Self-describing snapshot blocks with LZ4/deflate compression, plus statement
  WAL replay and optional write-back for crash recovery.
- Parallel row-group filtering and dictionary-local aggregation fast paths enable
  efficient processing of high-cardinality columns on 100M-row datasets.

## SQL coverage

Supported today includes:

- **Queries:** projection, `WHERE`, `GROUP BY` expressions, `HAVING`,
  multi-key `ORDER BY`, `LIMIT`/`OFFSET`, `DISTINCT`, `DISTINCT ON`,
  `INNER`/`LEFT`/`RIGHT`/`FULL`/`CROSS JOIN`, multi-table joins, `IN`/`EXISTS`
  (including correlated forms), FROM-subqueries, CTEs, set operations,
  window functions (`row_number`, `lag`), `CASE`, `COALESCE`, `NULLIF`, `CAST`.
- **Aggregates:** `count`, `sum`, `avg`, `min`, `max`, `count(distinct)`.
- **Strings and regex:** `LIKE`, `ILIKE`, `SIMILAR TO`, POSIX regex `~`/`~*`,
  `regexp_replace`, normalization helpers.
- **DDL/DML:** `CREATE`/`DROP TABLE`, `CREATE INDEX`, `CREATE VIEW`,
  multi-row `INSERT`, `INSERT … SELECT`, `UPDATE`, `DELETE`, `TRUNCATE`,
  `ANALYZE`, `VACUUM`, `EXPLAIN`, `SHOW`, `RETURNING`.
- **Transactions:** `BEGIN`/`COMMIT`/`ROLLBACK`, savepoints, rollback that is
  invisible to other sessions.
- **Time:** `date_trunc`, `extract`, `to_timestamp`, `CURRENT_DATE` /
  `CURRENT_TIMESTAMP` (with or without parentheses).

Not every PostgreSQL feature is implemented. Constraints are partial,
`WITH RECURSIVE` is unsupported, binary result format is rejected explicitly
rather than silently mis-encoded, and `SIMILAR TO` does not yet expand `{m,n}`
repetition. The authoritative gap list is
[`docs/pg-compatibility-gap-and-todo.md`](../docs/pg-compatibility-gap-and-todo.md)
and [`test/known_unsupported.md`](../test/known_unsupported.md).

## Query planning

`EXPLAIN (COSTS ON)` is produced by a statistics-based cost model rather than a
fixed template:

- selectivity from row counts and column statistics (NDV, min/max, MCV,
  histograms after `ANALYZE`);
- sequential scan vs. index scan vs. bitmap heap scan for single tables;
- nested loop vs. hash join for two-table equality joins;
- execution follows the chosen plan: indexed equality predicates use a lazily
  built hash index, and joins use the selected algorithm.

`EXPLAIN (COSTS OFF)` output remains stable so official regression expected
files continue to match byte-for-byte.

## License

AGPL-3.0. See [`LICENSE`](../LICENSE) and [`NOTICE`](../NOTICE).
