# ClickBench 100M: zhdb vs DuckDB 2.1 / pgrust / Umbra

Same machine, same data, same 43 queries. This is the **25-column projection**
of the official ClickBench `hits` dataset (the columns the 43 queries actually
reference), not the 105-column table used for a formal ClickBench submission.
It is the fair way to compare the four engines while the full 105-column load
is being prepared.

## Machine and method

- Machine: AWS `c8g.4xlarge` (16 vCPU, 30 GiB), Amazon Linux 2023 aarch64.
- Data: `hits100m_25col.tsv`, 99,997,497 rows, 25 columns.
- Driver: each engine runs the 43 official queries three times in one psql
  session with `\timing on` and `\o /dev/null`. `cold` is the sum of the first
  pass; `hot` is the sum of the per-query minimum of passes 2 and 3.
- Peak RSS: server process `VmHWM` from `/proc/<pid>/status` (zhdb, pgrust,
  Umbra) or `/usr/bin/time -v` (DuckDB).
- Disk: the engine's own on-disk footprint after loading.

## Results

| Engine | Version | Cold 43 | Hot 43 | Peak RSS | On-disk |
|---|---|---:|---:|---:|---:|
| **zhdb** | `8be4df9` | 15,922 ms | **3,522 ms** | 25.4 GiB | **4.2 GB** |
| DuckDB | `2.1.0.dev2611161157` | **14,600 ms** | 8,800 ms | 17.0 GiB | 11 GB |
| pgrust | `0.4-beta 20911cc` | 23,598 ms | 15,833 ms | **9.0 GiB** | 5.5 GB |
| Umbra | `v0.2-2931-gdd2374de2` | 30,074 ms | 23,683 ms | 21.4 GiB | 17 GB |

- zhdb is **2.5× faster than DuckDB 2.1**, **4.5× faster than pgrust** and
  **6.7× faster than Umbra** on the hot pass.
- DuckDB wins the cold pass by 8% (14.6 s vs 15.9 s); its cold pass includes
  more per-query planning, while zhdb's first pass mostly pays snapshot page
  faults.
- zhdb has the smallest on-disk footprint (4.2 GB), followed by pgrust
  (5.5 GB), DuckDB (11 GB) and Umbra (17 GB).
- **Memory is zhdb's weak point:** opening the 25-column snapshot already
  costs 15.3 GiB RSS, and the full query sweep peaks at 25.4 GiB. DuckDB peaks
  at 17.0 GiB, pgrust at 9.0 GiB, Umbra at 21.4 GiB.

## What this means for the formal 105-column run

The formal ClickBench table has 80 more columns. zhdb materialises every
column when it opens a snapshot, so the 105-column baseline is expected to be
higher than 15.3 GiB. On a 30 GiB `c8g.4xlarge` the full 105-column sweep may
exceed the machine; the first candidate is to measure the real 105-column
baseline on a larger spot instance and, if it does not fit, either submit the
larger-machine result or reduce the in-memory column representation.

The 25-column numbers are an engine comparison only. They are not a
submittable ClickBench result.

## Commands

```bash
# zhdb
env ZHDB_SMP_ENGINE=1 ./zhdb serve --db=m100_new.zdb --port=5432 &
psql -h 127.0.0.1 -p 5432 -U postgres -d postgres -tA -f wire43x3.sql

# DuckDB 2.1 dev
python3.12 duck43.py queries43.sql duck21_100m.db

# pgrust
runuser -u pgr -- pgrust/bin/postgres -D pgdata -p 5433 &
pgrust/bin/psql -h 127.0.0.1 -p 5433 -U pgr -d postgres -tA -f wire43x3.sql

# Umbra
docker run -d --network host -v /data/umbra100db:/var/db umbra:latest \
    /docker-entrypoint.sh
PGPASSWORD=postgres psql -h 127.0.0.1 -p 5432 -U postgres -d postgres \
    -tA -f wire43x3.sql
```

The DuckDB result uses the 2.1 development build; 2.0.1 is the latest stable
release on PyPI today.
