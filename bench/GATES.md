# Regression gates

Two gates keep the engine honest while features are added.

## 1. Code size (hard cap: 50,000 non-test lines)

    ./bench/size_gate.sh          # LIMIT=50000 by default

Counts every `.zig`/`.c` line under `src/` except blank lines, comment-only
lines and whole `test "..." { ... }` blocks. Exits non-zero above the cap, so
new features must remove/merge existing code (or the cap must be renegotiated
explicitly) instead of letting the engine grow unboundedly.

Current: **60,084 lines → 10,084 over**. The first task is to pay this down
(dead code, duplicated pg_catalog text, one-off experiment leftovers) before
adding new subsystems.

## 2. Performance

    ./bench/perf_gate.sh --db=/path/to/hits.zdb [--repeat=3]
    ./bench/perf_gate.sh --db=... --update      # seed/replace baseline

Metrics (each compared to `bench/perf_baseline.json`):

| metric | what it locks |
|---|---|
| `resave_ms` | snapshot write path (load/disk proxy) |
| `size_bytes` | snapshot size (disk metric) |
| `hot_ms` | sum of per-query minima over `clickbench_43.sql` |
| `peak_rss_mb` | max RSS during the 43-query run (`/usr/bin/time -v`) |

Default allowed regressions: 10% time, 5% size, 10% RSS. Any metric over its
threshold fails the gate (exit 1), so a change that trades hot for memory is
visible immediately instead of being discovered three experiments later.

Seed the baseline once on the measurement host (Linux, where `memfd_create`
and `/proc` exist):

    ./bench/perf_gate.sh --db=/data/m100_new.zdb --repeat=3 --update

For a fast local loop, use a 1M-row fixture (`head -n 1000001 hits.tsv`) and a
snapshot produced from it; the numbers differ from 100M but the gate only cares
about relative regressions.
