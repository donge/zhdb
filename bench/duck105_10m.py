#!/usr/bin/env python3
import os, resource, sys, time, json
import duckdb

parquet = sys.argv[1] if len(sys.argv) > 1 else '/tmp/hits10m105.parquet'
sql_file = sys.argv[2] if len(sys.argv) > 2 else 'clickbench/zhdb/queries.sql'
repeat = int(sys.argv[3]) if len(sys.argv) > 3 else 3
db_path = sys.argv[4] if len(sys.argv) > 4 else '/tmp/duck105.db'

if os.path.exists(db_path):
    os.remove(db_path)
con = duckdb.connect(db_path)
con.execute('SET threads=8')
con.execute("SET TimeZone='UTC'")
# Keep the comparison honest about process memory: no artificial cap.
t0 = time.perf_counter()
con.execute(f"CREATE TABLE hits AS SELECT * FROM read_parquet('{parquet}')")
load = time.perf_counter() - t0
print(f'# load {load:.3f} s', flush=True)
print(f'# rows {con.execute("SELECT count(*) FROM hits").fetchone()[0]}', flush=True)
queries = [l.strip() for l in open(sql_file) if l.strip() and not l.startswith('--')]
total = 0.0
errs = 0
results = []
for i, q in enumerate(queries, 1):
    best = float('inf')
    rows = 0
    err = ''
    for _ in range(repeat):
        t = time.perf_counter()
        try:
            rows = len(con.execute(q).fetchall())
        except Exception as e:
            err = str(e).splitlines()[0][:200]
            rows = 0
        dt = (time.perf_counter() - t) * 1000.0
        if dt < best:
            best = dt
    if err:
        errs += 1
        total += 0.0
        print(f'q{i}\tERROR\t{err}', flush=True)
    else:
        total += best
        print(f'q{i}\t{best:.3f} ms\t{rows} rows', flush=True)
        results.append((i, best, rows))
rss = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
print(f'# total {total:.1f} ms errors={errs}', flush=True)
print(f'# peak {rss} B', flush=True)
print(f'# disk {os.path.getsize(db_path)} B', flush=True)
con.close()
