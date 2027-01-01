"""Run with a Python environment containing PyArrow after zig build."""
import heapq
import os
import struct
import subprocess
import sys
from pathlib import Path
from tempfile import TemporaryDirectory

import pyarrow as pa
import pyarrow.parquet as pq

queries = (Path(__file__).resolve().parents[1] / 'clickbench/zhdb/queries.sql').read_text().splitlines()
bin_path = Path(os.getenv('ZHDB_BIN', 'zig-out/bin/zhdb')).resolve()
os.environ.update(ZHDB_PYTHON=sys.executable, ZHDB_DUMP_ALL='1', ZHDB_TABLE='hits')


def run(*args, fail=False):
    p = subprocess.run([bin_path, *args], capture_output=True, text=True)
    assert bool(p.returncode) == fail, p.stderr
    return [line[6:] for line in p.stderr.splitlines() if line.startswith('   -> ')]


with TemporaryDirectory() as tmp:
    os.chdir(tmp)
    # Exercise all signed widths, validity masks, vector tails and renamed tables.
    import random
    rng = random.Random(617)
    values = [None, 0, -1, 1] + [rng.randrange(-8, 9) for _ in range(103)]
    columns = {f"v{i}": values + [1 << i] for i in (5, 10, 22, 44)}
    columns.update(id=range(108), label=[None, "", "abc"] * 36)
    pq.write_table(pa.table(columns), 'events.parquet', row_group_size=37)
    run('copy', 'events.parquet', 'events.db')
    previous = os.environ.get("ZHDB_TABLE")
    os.environ["ZHDB_TABLE"] = "events"
    try:
        checks = []
        expected = []
        for i in (5, 10, 22, 44):
            for v in (0, 1, 7, 9, 1 << i):
                checks.append(f"SELECT count(*) FROM events WHERE v{i} = {v};")
                expected.append(str(columns[f"v{i}"].count(v)))
        checks.append("SELECT id FROM events WHERE label <> '' ORDER BY id DESC LIMIT 3;")
        expected.extend(["107", "104", "101"])
        checks.append("SELECT * FROM events ORDER BY id DESC LIMIT 1;")
        expected.append("\t".join(str(column[-1]) for column in columns.values()))
        Path("q").write_text("\n".join(checks))
        assert run("bench", "--db=events.db", "q") == expected
    finally:
        if previous is None:
            del os.environ["ZHDB_TABLE"]
        else:
            os.environ["ZHDB_TABLE"] = previous
    # A scan consumes supported conjuncts only. Keep dependencies in
    # residual OR/NOT expressions, aggregates, HAVING and ORDER BY.
    pq.write_table(pa.table(dict(
        tenant=[1, 1, 1, 1, 2, 1, None, 1],
        level=[-1, 6, 6, None, 6, 2, 6, 6],
        label=['a', 'b', 'c', 'd', 'e', 'f', 'g', None],
        price=[10, 20, 30, 40, 50, 60, 70, 80],
        region=[2, 2, 1, 1, 1, 2, 2, 1])), 'scan.parquet')
    run('copy', 'scan.parquet', 'scan.db')
    Path('q').write_text("""
SELECT region, sum(price) AS revenue FROM hits
WHERE tenant = 1 AND level IN (-1,6,6) AND label >= 'a' AND label < 'z'
GROUP BY region HAVING sum(price) > 15 ORDER BY region;
SELECT price FROM hits WHERE tenant = 1 AND (level = 2 OR label IS NULL)
AND price >= 20 AND (price + region) > 60 ORDER BY price;
SELECT label FROM hits WHERE tenant = 1 AND NOT (level = 6 OR level IS NULL) ORDER BY price;
SELECT count(*) FROM hits WHERE tenant = 1 AND level IN (6,NULL);
SELECT count(*) FROM hits WHERE tenant = 1 AND level >= 100;
SELECT price FROM hits WHERE tenant = 1 AND label > '' ORDER BY price DESC LIMIT 2;
SELECT count(*) FROM hits WHERE tenant = 1 AND level IN (-1,6,6);
SELECT region, count(*) FROM hits WHERE tenant = 1 AND region = 2 GROUP BY region;
""")
    assert run('bench', '--db=scan.db', 'q') == [
        '1\t30', '2\t30', '60', '80', 'a', 'f', '3', '0', '60', '40', '4', '2\t3']
    # Each partition owner must see all non-null distinct values, even
    # when page dictionaries rotate or the same key spans several batches.
    size = 262_151
    keys = ['hot' if i % 5 else f'k{i % 17}' for i in range(size)]
    vals = [None if i % 13 == 0 or keys[i] == 'k3' else i % 401 - 200 for i in range(size)]
    pq.write_table(pa.table(dict(k=keys, v=vals, f=[i % 19 for i in range(size)])), 'skewed.parquet')
    old_rows = os.environ.get('ZHDB_RG_ROWS')
    os.environ['ZHDB_RG_ROWS'] = '4096'
    try:
        run('copy', 'skewed.parquet', 'skewed.db')
    finally:
        if old_rows is None:
            del os.environ['ZHDB_RG_ROWS']
        else:
            os.environ['ZHDB_RG_ROWS'] = old_rows
    for threshold in (1, 19):
        groups = {}
        for i, (key, val) in enumerate(zip(keys, vals)):
            if i % 19 < threshold:
                groups.setdefault(key, []).append(val)
        expected = sorted(f'{key}\t{len(v)}\t{len(set(v) - {None})}' for key, v in groups.items())
        Path('q').write_text(f'SELECT k, count(*) AS n, count(DISTINCT v) FROM hits WHERE f < {threshold} GROUP BY k ORDER BY n DESC LIMIT 32;')
        assert sorted(run('bench', '--db=skewed.db', 'q')) == expected
    # Rank by final cardinality across batches, independently of row count.
    # Duplicate strings, NULL values and a group with no distinct values.
    ranks = [i % 47 for i in range(262151)]
    names = [f'g{k}' if i % 113 else None for i, k in enumerate(ranks)]
    values = [i // 47 % k - 23 if k and i % 11 else None for i, k in enumerate(ranks)]
    flags = [i % 13 for i in range(len(names))]
    drift = [flag if i < 131072 else 0 for i, flag in enumerate(flags)]
    pq.write_table(pa.table(dict(k=names, v=values, f=flags, drift=drift)), 'string_rank.parquet')
    run('copy', 'string_rank.parquet', 'string_rank.db')
    for field, data_flags, threshold in [('f', flags, 1), ('f', flags, 13), ('drift', drift, 1)]:
        expected = {}
        for i, (key, v) in enumerate(zip(names, values)):
            if key is not None and data_flags[i] < threshold:
                expected.setdefault(key, []).append(v)
        stats = {k: (len(v), len(set(v) - {None})) for k, v in expected.items()}
        ranked = sorted((u for _, u in stats.values()), reverse=True)
        for offset in (0, 41):
            sql = f"SELECT k, count(*) AS n, count(DISTINCT v) AS u FROM hits WHERE k <> '' AND {field} < {threshold} GROUP BY k ORDER BY u DESC LIMIT 7 OFFSET {offset};"
            Path('q').write_text((sql + '\n') * 3)
            rows = run('bench', '--db=string_rank.db', 'q')
            page = ranked[offset:offset+7]
            assert len(rows) == len(page) * 3
            for i in range(0, len(rows), len(page)):
                seen = set()
                for row, rank in zip(rows[i:i+len(page)], page):
                    key, n, u = row.split('\t')
                    assert key not in seen and stats[key] == (int(n), int(u)) and int(u) == rank
                    seen.add(key)
    # Only the last row group supplies a non-null value for one key.
    # COUNT(*) must include the earlier rows even when state is allocated late.
    keys = ['late', 'empty'] * 131073
    pq.write_table(pa.table(dict(k=keys, f=[1] * len(keys),
                                 v=[None] * 262144 + [7, None])), 'late.parquet')
    run('copy', 'late.parquet', 'late.db')
    sql = 'SELECT k, count(*) AS n, count(DISTINCT v) FROM hits WHERE f=1 GROUP BY k ORDER BY n DESC LIMIT 2;'
    Path('q').write_text((sql + '\n') * 3)
    assert sorted(run('bench', '--db=late.db', 'q')) == sorted(['late\t131073\t1', 'empty\t131073\t0'] * 3)
    # A key-only predicate keeps 10% of rows. Both cache budgets must
    # deduplicate wide values across batches and skip nulls.
    keys = ['kept' if i % 10 == 0 else '' for i in range(len(ranks))]
    wide = [None if i % 17 == 0 else (i % 100070) << 32 for i in range(len(keys))]
    pq.write_table(pa.table(dict(k=keys, v=wide)), 'wide_keys.parquet')
    run('copy', 'wide_keys.parquet', 'wide_keys.db')
    sql = "SELECT k, count(DISTINCT v) AS u FROM hits WHERE k <> '' GROUP BY k ORDER BY u DESC LIMIT 1;"
    Path('q').write_text((sql + '\n') * 3)
    assert run('bench', '--db=wide_keys.db', 'q') == [f'kept\t{len(set(wide[::10]) - {None})}'] * 3
    # Repeated keys in a sparse batch must merge across rows and groups.
    # Signed byte histograms with dominant nonzero values and vector tails.
    from collections import Counter
    for hot in (-128, 127):
        keys = [hot if i % 37 else i % 256 - 128 for i in range(140013)]
        keys[0] = hot
        keys[-1] = -1
        pq.write_table(pa.table(dict(k=pa.array(keys, type=pa.int8()))), 'skew.parquet')
        run('copy', 'skew.parquet', 'skew.db')
        Path('q').write_text(('SELECT k,count(*) AS n FROM hits GROUP BY k ORDER BY n DESC;\n'
                              f'SELECT count(*) FROM hits WHERE k <> {hot};\n') * 3)
        result = run('bench', '--db=skew.db', 'q')
        freq = Counter(keys)
        expected = [f'{k}\t{v}' for k, v in freq.items()] + [str(len(keys) - freq[hot])]
        assert sorted(result) == sorted(expected * 3)
    # The small signed domain switches from sets to bitmaps mid-query.
    n = 262151
    keys = [f'{i % 32768:05d}' + 'k' * 55 if i % 32768 else '' for i in range(n)]
    labels = ['match' if i % 32768 < 9 else 'other' for i in range(n)]
    vals = [None if i % 7 == 0 else (i % 199) - 99 for i in range(n)]
    pq.write_table(pa.table(dict(k=keys, tag=labels, v=vals)), 'thin.parquet')
    run('copy', 'thin.parquet', 'thin.db')
    sql = """SELECT k, min(tag), count(*) AS n, count(DISTINCT v) FROM hits
WHERE k <> '' AND tag LIKE '%match%' GROUP BY k ORDER BY n DESC LIMIT 10;"""
    Path('q').write_text((sql + '\n') * 3)
    groups = {}
    for k, tag, v in zip(keys, labels, vals):
        if k and tag == 'match':
            groups.setdefault(k, []).append(v)
    expected = sorted(f'{k}\tmatch\t{len(v)}\t{len(set(v) - {None})}' for k, v in groups.items())
    assert sorted(run('bench', '--db=thin.db', 'q')) == sorted(expected * 3)
    # Count-ranked groups with late SUMs. Exercise both sides of the local
    # cutoff, including groups outside the final OFFSET/LIMIT window.
    ids = [i for j in range(1024) for i in range(j, 1024)]
    pq.write_table(pa.table(dict(a=ids, b=[i % 11 for i in ids], c=[i % 13 for i in ids],
                                 v=[j % 23 - 11 for j in range(len(ids))])), 'ranked.parquet')
    run('copy', 'ranked.parquet', 'ranked.db')
    sums = [0] * 1024
    for j, i in enumerate(ids):
        sums[i] += j % 23 - 11
    for limit, offset in [(5, 3), (250, 0)]:
        sql = f'SELECT a,b,count(*) AS n,sum(v),sum(a) FROM hits GROUP BY a,b ORDER BY n DESC LIMIT {limit} OFFSET {offset};'
        Path('q').write_text((sql + '\n') * 3)
        expected = [f'{i}\t{i%11}\t{i+1}\t{sums[i]}\t{i*(i+1)}'
                    for i in range(1023-offset, 1023-offset-limit, -1)]
        assert run('bench', '--db=ranked.db', 'q') == expected * 3
    # Three keys force full comparisons. Replaying duplicates must not
    # overwrite the next batch of interleaved row IDs and fingerprints.
    previous = os.environ.get('ZHDB_AGG_SHARDS')
    try:
        sql = ('SELECT a,b,c,count(*) AS n,sum(v) FROM hits GROUP BY a,b,c '
               'ORDER BY n DESC LIMIT 27 OFFSET 3;')
        Path('q').write_text((sql + '\n') * 3)
        expected = [f'{i}\t{i%11}\t{i%13}\t{i+1}\t{sums[i]}' for i in range(1020, 993, -1)]
        for shards in ('16', '32', '128'):
            os.environ['ZHDB_AGG_SHARDS'] = shards
            assert run('bench', '--db=ranked.db', 'q') == expected * 3
    finally:
        if previous is None:
            os.environ.pop('ZHDB_AGG_SHARDS', None)
        else:
            os.environ['ZHDB_AGG_SHARDS'] = previous
    # Runs share their first two keys. Split lengths around the four-bit
    # repeat limit, and revisit winners after unrelated rows.
    lengths = [14, 15, 16, 17, 31, 32, 33, 255, 65537]
    runs = [i for i, length in enumerate(lengths) for _ in range(length)]
    ids = runs + list(range(10, 300013)) + runs[::-1]
    pq.write_table(pa.table(dict(a=[i//512 for i in ids], b=[i//32 for i in ids],
                                 c=ids, d=[-i for i in ids])), 'runs.parquet')
    run('copy', 'runs.parquet', 'runs.db')
    try:
        for keys in ('a,c', 'a,b,c', 'a,b,c,d'):
            for clause in ('', 'WHERE c < 270000'):
                sql = (f'SELECT {keys},count(*) AS n FROM hits {clause} GROUP BY {keys} '
                       'ORDER BY n DESC LIMIT 9;')
                Path('q').write_text((sql + '\n') * 2)
                expected = []
                for i in reversed(range(9)):
                    key = dict(a=0, b=0, c=i, d=-i)
                    fields = [key[k] for k in keys.split(',')]
                    expected.append('\t'.join(map(str, fields + [2 * lengths[i]])))
                for shards in ('16', '32', '256'):
                    os.environ['ZHDB_AGG_SHARDS'] = shards
                    assert run('bench', '--db=runs.db', 'q') == expected * 2
    finally:
        if previous is None:
            os.environ.pop('ZHDB_AGG_SHARDS', None)
        else:
            os.environ['ZHDB_AGG_SHARDS'] = previous
    # Most groups here have a single row and need no replay.
    # Repeat winners at both ends and use signed payloads across batches.
    repeated = [i for i in range(9) for _ in range(i + 2)]
    ids = repeated + list(range(300003)) + repeated[::-1]
    values = [j % 31 - 15 for j in range(len(ids))]
    pq.write_table(pa.table(dict(x=ids, y=[i % 19 for i in ids], z=values)), 'rare.parquet')
    run('copy', 'rare.parquet', 'rare.db')
    Path('q').write_text('SELECT x,y,count(*) AS n,sum(z) FROM hits GROUP BY x,y '
                         'ORDER BY n DESC LIMIT 5 OFFSET 2;')
    totals = [0] * 9
    for i, v in zip(ids, values):
        if i < 9:
            totals[i] += v
    assert run('bench', '--db=rare.db', 'q') == [
        f'{i}\t{i}\t{2*i+5}\t{totals[i]}' for i in range(6, 1, -1)]
    # Verify first-row initialization with negative values, lexicographic
    # extrema and groups split across repeated batches.
    tags = [f'v{v + 15}' for v in values]
    pq.write_table(pa.table(dict(x=ids, y=[i % 19 for i in ids], z=values, tag=tags)), 'extrema.parquet')
    run('copy', 'extrema.parquet', 'extrema.db')
    sql = ('SELECT x,y,count(*) AS n,min(z),max(z),min(tag),max(tag),sum(z) '
           'FROM hits GROUP BY x,y ORDER BY n DESC LIMIT 9;')
    Path('q').write_text((sql + '\n') * 2)
    expected = []
    for i in reversed(range(9)):
        rows = [j for j, k in enumerate(ids) if k == i]
        nums = [values[j] for j in rows]
        labels = [tags[j] for j in rows]
        expected.append(f'{i}\t{i}\t{len(rows)}\t{min(nums)}\t{max(nums)}\t{min(labels)}\t{max(labels)}\t{sum(nums)}')
    assert run('bench', '--db=extrema.db', 'q') == expected * 2
    # An unordered LIMIT still includes groups beyond a uniform prefix
    # when fewer than LIMIT distinct keys have been seen.
    size = 1 << 20
    pq.write_table(pa.table(dict(a=[1] * size + [2, 3, 4], b=[2] * (size + 3),
                                 v=[1] * (size + 3))), 'prefix.parquet')
    run('copy', 'prefix.parquet', 'prefix.db')
    Path('q').write_text('SELECT a,b,count(*),sum(v) FROM hits GROUP BY a,b LIMIT 10;\n' * 3)
    expected = [f'1\t2\t{size}\t{size}', '2\t2\t1\t1', '3\t2\t1\t1', '4\t2\t1\t1']
    assert sorted(run('bench', '--db=prefix.db', 'q')) == sorted(expected * 3)
    # Candidate keys can share the low bits, or the entire first field.
    keys = [(-1, 0), (65535, 1), (-1, 1), (65535, 0), (0, -1)]
    count = 40003
    pq.write_table(pa.table(dict(a=[x for x, y in keys] * count,
                                 b=[y for x, y in keys] * count)), 'pairs.parquet')
    run('copy', 'pairs.parquet', 'pairs.db')
    for clause in ('', 'WHERE b >= 0'):
        query = f'SELECT a,b,count(*),sum(b) FROM hits {clause} GROUP BY a,b LIMIT 3;'
        Path('q').write_text((query + '\n') * 3)
        result = run('bench', '--db=pairs.db', 'q')
        assert len(result) == 9
        for start in range(0, 9, 3):
            groups = set()
            for row in result[start:start+3]:
                x, y, n, total = map(int, row.split('\t'))
                assert (x, y) in keys and (not clause or y >= 0)
                assert n == count and total == y * count
                groups.add((x, y))
            assert len(groups) == 3
    # Raw i64 keys collide in the prefix bitmap. Repeat the first pair
    # in the scalar tail, and swap keys to drive the dictionary-ID scan.
    nums = [(i - 35000) << 16 for i in range(70003)]
    tags = [f'g{i % 31}' for i in range(len(nums))]
    pq.write_table(pa.table(dict(a=nums + nums[:1], b=tags + tags[:1])), 'tail.parquet')
    run('copy', 'tail.parquet', 'tail.db')
    for keys_sql in ('a,b', 'b,a'):
        Path('q').write_text(f'SELECT a,b,count(*) FROM hits GROUP BY {keys_sql} LIMIT 9;')
        result = run('bench', '--db=tail.db', 'q')
        assert len(set(result)) == len(result) == 9
        for row in result:
            num, tag, count = row.split('\t')
            idx = (int(num) >> 16) + 35000
            assert int(num) == nums[idx] and tag == tags[idx] and int(count) == 1 + (idx == 0)
    # Repeated values span workers and both keys, with or without cached IDs.
    n = 131077
    pairs = [(i % 7, i % 3, ((i * 37) % 997 - 498) * 2**34) for i in range(n)]
    pq.write_table(pa.table(dict(zip(('a', 'b', 'v'), zip(*pairs)))),
                   'distinct.parquet', row_group_size=32768)
    run('copy', 'distinct.parquet', 'distinct.db')
    sql = 'SELECT a, b, COUNT(DISTINCT v), COUNT(*) FROM hits GROUP BY a, b ORDER BY a, b;'
    Path('q').write_text((sql + '\n') * 3)
    expected = []
    for a in range(7):
        for b in range(3):
            values = [v for x, y, v in pairs if x == a and y == b]
            expected.append(f'{a}\t{b}\t{len(set(values))}\t{len(values)}')
    assert run('bench', '--db=distinct.db', 'q') == expected * 3
    Path('q').write_text("SELECT a, COUNT(DISTINCT v) AS c FROM hits GROUP BY a ORDER BY c DESC FETCH FIRST 1 ROW WITH TIES;")
    assert sorted(run('bench', '--db=distinct.db', 'q')) == [f'{a}\t997' for a in range(7)]
    # Reuse the dictionary with a different selection and group layout.
    sql = 'SELECT b, count(DISTINCT v), sum(a) FROM hits WHERE a < 5 GROUP BY b ORDER BY b;'
    Path('q').write_text((sql + '\n') * 4)
    expected = []
    for b in range(3):
        group = [(x, v) for x, y, v in pairs if x < 5 and y == b]
        expected.append(f'{b}\t{len({v for _, v in group})}\t{sum(x for x, _ in group)}')
    assert run('bench', '--db=distinct.db', 'q') == expected * 4
    # Scalar DISTINCT must discard nulls even in sparse integer partitions.
    # Wide values force the unencoded path when caches are disabled.
    wide = [None, -(1 << 62), 0, 1 << 62, 0] * 30001
    pq.write_table(pa.table(dict(
        wide=wide, narrow=[None, -2, 0, 3, 0] * 30001,
        label=[None, '', 'red', 'blue', 'red'] * 30001,
        empty=pa.nulls(len(wide), type=pa.int64()))), 'scalar.parquet')
    run('copy', 'scalar.parquet', 'scalar.db')
    fields = ['wide', 'narrow', 'label', 'empty']
    Path('q').write_text(''.join(f'SELECT COUNT(DISTINCT {col}) FROM hits;\n' for col in fields) * 2)
    assert run('bench', '--db=scalar.db', 'q') == ['3', '3', '3', '0'] * 2
    # A two-key product too large for private bitmaps. Repeated dictionary
    # IDs share their high bits across partitions and their low bits within.
    n = 262147
    keys = [(i % 17, i % 13, ((i % 16381) - 8190) << 34) for i in range(n // 2)] * 2 + [(0, 0, 0)]
    pq.write_table(pa.table(dict(zip(('a', 'b', 'v'), zip(*keys)))),
                   'quotient.parquet', row_group_size=32768)
    run('copy', 'quotient.parquet', 'quotient.db')
    groups = {}
    for x, y, v in keys:
        groups.setdefault((x, y), set()).add(v)
    sql = 'SELECT a,b,count(DISTINCT v) FROM hits GROUP BY a,b ORDER BY a,b;'
    Path('q').write_text((sql + '\n') * 3)
    expected = [f'{a}\t{b}\t{len(groups[a,b])}' for a,b in sorted(groups)]
    assert run('bench', '--db=quotient.db', 'q') == expected * 3
    # More hash partitions than workers. A popular value and unique
    # outliers share a partition, with a partial final input chunk.
    fanout_rows = range(1_700_003)
    pq.write_table(pa.table(dict(
        g=pa.array((i % 5 for i in fanout_rows), pa.int8()),
        v=pa.array((i + (1 << 42) if i % 7 == 0 else -1 for i in fanout_rows), pa.int64()))),
        'fanout.parquet')
    run('copy', 'fanout.parquet', 'fanout.db')
    sql = 'SELECT g, count(DISTINCT v), count(*), sum(g) FROM hits GROUP BY g ORDER BY g;'
    Path('q').write_text((sql + '\n') * 3)
    expected = []
    for g in range(5):
        count = len(fanout_rows[g::5])
        distinct = 1 + sum(i % 7 == 0 for i in fanout_rows[g::5])
        expected.append(f'{g}\t{distinct}\t{count}\t{g*count}')
    assert run('bench', '--db=fanout.db', 'q') == expected * 3
    # Exercise raw pair hashing across the entire i64 domain, and bitmaps
    # with a negative base, a partial last word and no integer dictionary.
    extremes = [-(1 << 63), (1 << 63) - 1, 0, -1, 1]
    pq.write_table(pa.table(dict(g=[i % 7 for i in range(n)],
                                 v=[extremes[i % 5] for i in range(n)],
                                 w=[i % 129 - 64 for i in range(n)])),
                   'domains.parquet', row_group_size=32768)
    run('copy', 'domains.parquet', 'domains.db')
    previous = os.environ.get('ZHDB_NO_INTENC')
    os.environ['ZHDB_NO_INTENC'] = '1'
    try:
        for col, cardinality in [('v', 5), ('w', 129)]:
            sql = f'SELECT g, count(DISTINCT {col}) FROM hits GROUP BY g ORDER BY g;'
            Path('q').write_text((sql + '\n') * 3)
            assert run('bench', '--db=domains.db', 'q') == [f'{g}\t{cardinality}' for g in range(7)] * 3
    finally:
        if previous is None:
            del os.environ['ZHDB_NO_INTENC']
        else:
            os.environ['ZHDB_NO_INTENC'] = previous
    n = 131075
    table = pa.table(dict(id=range(n), label=['x'] * (n-3) + ['end', None, 'end'],
                          cost=pa.array([1] * (n-1) + [50000], pa.int32()),
                          price=[0.5] * n))
    pq.write_table(table, 'data.parquet', row_group_size=50001)
    run('copy', 'data.parquet', 'db')
    Path('data.parquet').unlink()
    Path('q').write_text("""
SELECT count(*), sum(cost), count(label), sum(price) FROM hits;
SELECT id, label FROM hits WHERE id = 131073;
SELECT * FROM hits WHERE label LIKE '%end%' ORDER BY id DESC LIMIT 1;
SELECT count(*) FROM hits WHERE id > 200000;
""")
    assert run('bench', '--db=db', 'q') == [
        '131075\t181074\t131074\t65537.5', '131073\t\\N',
        '131074\tend\t50000\t0.5', '0']
    Path('q').write_text("""
SELECT count(*) FROM hits WHERE label LIKE '%end%';
SELECT count(*) FROM hits WHERE cost = 1 AND label LIKE '%end%';
SELECT count(*) FROM hits WHERE label LIKE '%missing%';
SELECT * FROM hits WHERE label LIKE '%x%' ORDER BY id DESC LIMIT 2;
SELECT * FROM hits ORDER BY id DESC LIMIT 4;
SELECT * FROM hits LIMIT 1;
""")
    assert run('bench', '--db=db', 'q') == [
        '2', '1', '0', '131071\tx\t1\t0.5', '131070\tx\t1\t0.5',
        '131074\tend\t50000\t0.5', '131073\t\\N\t1\t0.5',
        '131072\tend\t1\t0.5', '131071\tx\t1\t0.5', '0\tx\t1\t0.5']
    # Parallel dictionary comparisons, partial final vector and NULLs.
    size = 210019
    labels = ['', 'abc', 'x', '', 'abc', None, '']
    pq.write_table(pa.table(dict(pos=range(size), bucket=[i % 5 for i in range(size)],
                                 word=[labels[i % 7] for i in range(size)])), 'words.parquet')
    run('copy', 'words.parquet', 'words.db')
    for op, text in [('=', ''), ('<>', ''), ('=', 'abc'), ('=', 'absent')]:
        sql = (f"SELECT bucket, count(*), sum(pos) FROM hits WHERE word {op} '{text}' "
               "GROUP BY bucket ORDER BY bucket;")
        expected = []
        for b in range(5):
            rows = [i for i in range(b, size, 5) if labels[i % 7] is not None
                    and ((labels[i % 7] == text) == (op == '='))]
            if rows:
                expected.append(f'{b}\t{len(rows)}\t{sum(rows)}')
        Path('q').write_text((sql + '\n') * 3)
        assert run('bench', '--db=words.db', 'q') == expected * 3
    # Dense unmasked codes at all dictionary widths. Put the empty string
    # above the signed boundary and repeat it in the partial vector.
    for cardinality in (150, 33000, 66000):
        words = [str(i) for i in range(cardinality)] + [''] * 12 + ['a', '', 'b']
        pq.write_table(pa.table(dict(pos=range(len(words)), word=words)), 'dense.parquet')
        run('copy', 'dense.parquet', 'dense.db')
        for op in ('=', '<>'):
            expected = [str(i) for i, word in enumerate(words) if (word == '') == (op == '=')]
            Path('q').write_text(f"SELECT count(*) FROM hits WHERE word {op} '';\n"
                                 f"SELECT pos FROM hits WHERE word {op} '' ORDER BY pos DESC LIMIT 8;")
            assert run('bench', '--db=dense.db', 'q') == [str(len(expected)), *expected[-8:][::-1]]
        # A common empty code can fill whole vectors. Keep nulls, mixed
        # vectors and a short tail in the same page as those runs.
        words = [''] * 64 + [None, '', 'hit'] + words + [''] * 33 + ['last', 'hit']
        pq.write_table(pa.table(dict(pos=range(len(words)), word=words)), 'runs.parquet')
        run('copy', 'runs.parquet', 'runs.db')
        expected = [i for i, word in enumerate(words) if word]
        Path('q').write_text("SELECT pos FROM hits WHERE word <> '' ORDER BY pos DESC LIMIT 12;\n"
                             "SELECT word, count(*) AS c FROM hits WHERE word <> '' GROUP BY word ORDER BY c DESC LIMIT 1;")
        assert run('bench', '--db=runs.db', 'q') == [*map(str, expected[-12:][::-1]), 'hit\t2']
        # Sparse literal matches straddle offset blocks, but a match made
        # by joining the suffix and prefix of two entries must be rejected.
        sparse = [f'k{i}' for i in range(cardinality)]
        for i in (15, 16, 31, 64, cardinality - 1):
            sparse[i] += 'abcd'
        sparse += ['ending-ab', 'cd-start', None, '', sparse[15], sparse[-1]]
        pq.write_table(pa.table(dict(word=sparse)), 'offsets.parquet')
        run('copy', 'offsets.parquet', 'offsets.db')
        literals = ('abcd', 'bc', 'absent', 'k1', 'cd-start')
        Path('q').write_text(''.join(
            f"SELECT count(*) FROM hits WHERE word LIKE '%{lit}%';\n" for lit in literals) * 2)
        assert run('bench', '--db=offsets.db', 'q') == [
            str(sum(lit in (word or '') for word in sparse)) for lit in literals] * 2
    # Wide and narrow projections must share ordering and validity handling.
    # Mix exact pushdown, residual LIKE and nullable float payloads.
    n = 270003
    ids = list(range(n))
    labels = ['hit' if i % 101 == 0 else 'skip' for i in ids]
    costs = [None if i % 3 == 0 else i + 0.25 for i in ids]
    pq.write_table(pa.table(dict(id=ids, label=labels, amount=costs)), 'wide.parquet')
    run('copy', 'wide.parquet', 'wide.db')
    sql = []
    expected = []
    for pattern in ('%hit%', 'h_t', '%absent%'):
        sql.append(f"SELECT * FROM hits WHERE label LIKE '{pattern}' ORDER BY id DESC LIMIT 7;")
        if pattern == '%absent%':
            continue
        for i in range((n-1)//101*101, (n-1)//101*101-707, -101):
            amount = str(costs[i]) if costs[i] is not None else r'\N'
            expected.append(f'{i}\thit\t{amount}')
    Path('q').write_text('\n'.join(sql * 3))
    assert run('bench', '--db=wide.db', 'q') == expected * 3
    # Less than K qualifying rows per group. The bound must combine
    # partial groups and work in both directions at the maximum supported K.
    requested = [7, 20, 131075, 131080, 262150, 269999]
    sql = []
    expected = []
    for direction in ('ASC', 'DESC'):
        for limit in (3, 1024):
            sql.append(f"SELECT id FROM hits WHERE id IN (7,20,131075,131080,262150,269999) ORDER BY id {direction} LIMIT {limit};")
            expected.extend(str(x) for x in sorted(requested, reverse=direction == 'DESC')[:limit])
    Path('q').write_text('\n'.join(sql))
    assert run('bench', '--db=wide.db', 'q') == expected
    # Damage the first column of group 1. Projection and group pruning
    # should still work, while reading that block must fail.
    Path('q').write_text("SELECT count(*) FROM hits WHERE label LIKE '%end%';")
    assert run('bench', '--db=db', 'q') == ['2']
    data = bytearray(Path('db').read_bytes())
    pos = 14
    for _ in table.schema:
        pos += 3 + struct.unpack_from('<H', data, pos + 1)[0]
    assert data[:4] == b'ZRG2'
    Path('bad').write_bytes(data[:-8] + b'\xff' * 8)
    run('bench', '--db=bad', 'q', fail=True)
    data[pos] ^= 255
    Path('bad').write_bytes(data)
    Path('q').write_text('SELECT count(*) FROM hits; SELECT sum(cost) FROM hits; SELECT id FROM hits WHERE id = 131074;')
    assert run('bench', '--db=bad', 'q') == ['131075', '181074', '131074']
    # No matching rows in the damaged group. Neither the order key nor the
    # result projection should touch the damaged ID page.
    Path('q').write_text("SELECT * FROM hits WHERE label LIKE '%end%' ORDER BY id LIMIT 1;")
    assert run('bench', '--db=bad', 'q') == ['131072\tend\t1\t0.5']
    Path('q').write_text('SELECT sum(id) FROM hits;')
    run('bench', '--db=bad', 'q', fail=True)
    # Derived dictionary IDs are not row numbers. The second host first
    # occurs far beyond the two-entry domain dictionary.
    pq.write_table(pa.table({'Referer': ['https://a.test/x'] * 8192 +
                             ['https://b.test/y'] * 4096}), 'hosts.parquet')
    run('copy', 'hosts.parquet', 'hosts')
    Path('q').write_text(r"""SELECT REGEXP_REPLACE(Referer, '^https?://(?:www\.)?([^/]+)/.*$', '\1') AS k, AVG(length(Referer)) AS l, COUNT(*) AS c, MIN(Referer) FROM hits WHERE Referer <> '' GROUP BY k ORDER BY k LIMIT 25;""")
    rows = run('bench', '--db=hosts', 'q')
    assert sorted((r.split('\t')[0], r.split('\t')[2]) for r in rows) == [
        ('a.test', '8192'), ('b.test', '4096')], rows
    # Grouped LIKE counts and MIN run on each group's local dictionary.
    pq.write_table(pa.table({'phrase': ['a', 'b', 'a', '', 'a', None, 'b'],
                             'url': ['https://google.com/2', 'https://x/1',
                                     'https://google.com/1', 'https://google.com/9',
                                     'https://b/0', None, 'https://google.com/0']}),
                   'grp.parquet', row_group_size=2)
    run('copy', 'grp.parquet', 'grp')
    Path('q').write_text("""SELECT phrase, MIN(url), COUNT(*) AS c FROM hits WHERE url LIKE '%google%' AND phrase <> '' GROUP BY phrase ORDER BY c DESC LIMIT 10;""")
    assert sorted(run('bench', '--db=grp', 'q')) == [
        'a\thttps://google.com/1\t2', 'b\thttps://google.com/0\t1']
    Path('q').write_text(r"""SELECT REGEXP_REPLACE(Referer, '^https?://(?:www\.)?([^/]+)/.*$', '\1') AS k, AVG(length(Referer)) AS l, COUNT(*) AS c, MIN(Referer) FROM hits WHERE Referer <> '' GROUP BY k HAVING COUNT(*) > 0 ORDER BY l DESC LIMIT 25;""")
    rows = run('bench', '--db=hosts', 'q')
    assert sorted((r.split('\t')[0], r.split('\t')[2]) for r in rows) == [
        ('a.test', '8192'), ('b.test', '4096')], rows
    # A full selection can derive row IDs, including the partial vector at
    # the end. A second predicate must consume the compacted IDs instead.
    keys = [''] * 32 + ['tail', None, 'last']
    pq.write_table(pa.table(dict(k=keys, v=['x'] * 34 + [''])), 'tail.parquet')
    run('copy', 'tail.parquet', 'tail.db')
    for cond, expected in [("k <> '' AND v <> ''", ['tail\tx\t1']),
                           ("k = ''", ['\tx\t32'])]:
        Path('q').write_text(f"SELECT k, MIN(v), COUNT(*) AS c FROM hits WHERE {cond} "
                             "GROUP BY k ORDER BY c DESC LIMIT 5;")
        assert run('bench', '--db=tail.db', 'q') == expected
    # Reuse the page, never the selection. Alternate dense, empty, sparse
    # and negated masks over the same codes before late projection.
    pats = ['%', '%absent%', '%x%', '%', '%absent%']
    Path('q').write_text('\n'.join(
        f"SELECT k, v FROM hits WHERE v LIKE '{pat}' AND k <> '' ORDER BY k DESC LIMIT 2;"
        for pat in pats))
    assert run('bench', '--db=tail.db', 'q') == ['tail\tx', 'last\t', 'tail\tx', 'tail\tx', 'last\t']
    Path('q').write_text("SELECT k, MIN(v), COUNT(*) AS c FROM hits "
                         "WHERE k <> '' AND v NOT LIKE '%x%' GROUP BY k ORDER BY c DESC LIMIT 2;")
    assert run('bench', '--db=tail.db', 'q') == ['last\t\t1']
    # Sparse groups can release page buffers before the partition merge.
    # Repeated keys span batches, with minima from different input rows.
    n = 131073
    idx = range(n)
    key = [f'g{i % 3}' if i % 997 == 0 else '' for i in idx]
    src = [f'match-{n-i:06}' if k else 'skip' for i, k in enumerate(key)]
    dst = [None if i % 2 else f'v{i:06}' for i in idx]
    pq.write_table(pa.table(dict(k=key, src=src, dst=dst)), 'sparse-min.parquet', row_group_size=2048)
    run('copy', 'sparse-min.parquet', 'sparse-min.db')
    sql = ("SELECT k, MIN(src), MIN(dst), COUNT(*) AS c FROM hits "
           "WHERE k <> '' AND src LIKE '%match%' GROUP BY k ORDER BY c DESC LIMIT 5;\n")
    Path('q').write_text(sql * 3)
    expected = []
    for k in ('g0', 'g1', 'g2'):
        ids = [i for i in idx if key[i] == k]
        expected.append(f'{k}\t{min(src[i] for i in ids)}\t{min(dst[i] for i in ids if dst[i])}\t{len(ids)}')
    assert sorted(run('bench', '--db=sparse-min.db', 'q')) == sorted(expected * 3)
    pq.write_table(pa.table({'tag': ['a', 'a', 'b', 'c', 'c', 'c']}),
                   'tags.parquet', row_group_size=2)
    run('copy', 'tags.parquet', 'tags')
    Path('q').write_text('SELECT tag, COUNT(*) AS c FROM hits GROUP BY tag ORDER BY c DESC LIMIT 2;')
    assert sorted(run('bench', '--db=tags', 'q')) == ['a\t2', 'c\t3']
    pq.write_table(pa.table({'CounterID': pa.array([1, 1, 2, 2, 2, 3, 3], pa.int32()),
                             'URL': ['aaa', 'bb', 'a', 'bbbb', 'cc', '', 'zzz']}),
                   'avglen.parquet', row_group_size=3)
    run('copy', 'avglen.parquet', 'avglen')
    Path('q').write_text("SELECT CounterID, AVG(length(URL)) AS l, COUNT(*) AS c FROM hits WHERE URL <> '' GROUP BY CounterID HAVING COUNT(*) > 1 ORDER BY l DESC LIMIT 25;")
    assert run('bench', '--db=avglen', 'q') == ['1\t2.5\t2', '2\t2.3333333333333335\t3']
    # Cross the importer batch boundary. The last batch has sparse keys,
    # the first has a negative dense range, and the URL winner spans both.
    pq.write_table(pa.table({
        'CounterID': pa.array([-2, 0] * 65536 + [-2, 9000, 9000], pa.int32()),
        'URL': ['aaa', 'b'] * 65536 + ['aaa', 'cc', 'cc'],
    }), 'groups.parquet')
    run('copy', 'groups.parquet', 'groups')
    assert run('bench', '--db=groups', 'q') == [
        '-2\t3.0\t65537', '9000\t2.0\t2', '0\t1.0\t65536']
    # Warm an integer page, then probe absent, colliding, negative and repeated keys.
    big = 1 << 48
    values = [None, -big, 0, big, big] * 26000
    pq.write_table(pa.table({'v': pa.array(values, pa.int64())}), 'wide.parquet')
    run('copy', 'wide.parquet', 'wide.db')
    probes = [big, 123, 514229, -big, 0, big, 123]
    Path('wide.sql').write_text(''.join(f"SELECT v FROM hits WHERE v = {v} LIMIT 2;\n" for v in probes))
    assert run('bench', '--db=wide.db', 'wide.sql') == [str(v) for v in probes if v in values for _ in range(2)]
    # Lengths and codes are readable without decoding the text frame.
    urls = ['x' * 1200000, 'aa', '', None]
    pq.write_table(pa.table({'CounterID': [7] * 4, 'URL': urls}), 'split.parquet')
    run('copy', 'split.parquet', 'split')
    data = bytearray(Path('split').read_bytes())
    payload = 14 + 3 + len('CounterID') + 3 + len('URL')
    # This fixture has one group. Restore its old interleaved layout.
    assert struct.unpack_from('<Q', data, -8)[0] == 56
    legacy = b'ZRG1' + data[4:payload] + data[-64:-8] + data[payload:-64]
    Path('legacy').write_bytes(legacy)
    assert run('bench', '--db=legacy', 'q') == ['7\t600001.0\t2']
    pos = -60
    first_size = struct.unpack_from('<I', data, pos + 6)[0]
    prefix = struct.unpack_from('<I', data, pos + 26 + 10)[0]
    assert prefix > 0
    directory = payload + first_size + prefix
    magic, size = struct.unpack_from('<II', data, directory)
    assert magic == 0x184D2A50 and size == 5 * 4
    data[directory + 8 + size] ^= 255
    Path('damaged').write_bytes(data)
    assert run('bench', '--db=damaged', 'q') == ['7\t600001.0\t2']
    Path('q').write_text("SELECT COUNT(*) FROM hits WHERE URL LIKE 'a_';")
    assert run('bench', '--db=split', 'q') == ['1']
    run('bench', '--db=damaged', 'q', fail=True)
    # A sparse projection reads the code and only the final text page.
    Path('q').write_text("SELECT URL FROM hits WHERE CounterID = 9;")
    pq.write_table(pa.table({'CounterID': [7, 9, 7, 7], 'URL': urls}), 'split.parquet')
    run('copy', 'split.parquet', 'split')
    data = bytearray(Path('split').read_bytes())
    first_size = struct.unpack_from('<I', data, pos + 6)[0]
    data[payload + first_size + prefix + 8 + size] ^= 255
    Path('damaged').write_bytes(data)
    assert run('bench', '--db=damaged', 'q') == ['aa']
    Path('q').write_text("SELECT URL FROM hits WHERE CounterID = 7 LIMIT 1;")
    run('bench', '--db=damaged', 'q', fail=True)
    pq.write_table(pa.table(dict(k=['a'] * 6, title=['yes', 'yes', 'no', 'yes', 'yes', 'yes'],
                                 url=['ab', 'ax', 'ad', 'ad', 'ac', 'aa'],
                                 x=[1, 1, 1, None, 1, 1], y=[2, 2, 2, 2, None, 2],
                                 uid=[8, 7, 6, 5, 4, 8])), 'mixed.parquet')
    run('copy', 'mixed.parquet', 'mixed')
    Path('q').write_text("""
SELECT k, MIN(url), COUNT(*) AS c, COUNT(DISTINCT uid) FROM hits
WHERE x = 1 AND y = 2 AND title LIKE '%yes%' AND url NOT LIKE '%x%'
GROUP BY k ORDER BY c DESC LIMIT 10;
""")
    assert run('bench', '--db=mixed', 'q') == ['a\taa\t2\t1']
    Path('q').write_text("""
SELECT URL, COUNT(*) AS c FROM hits GROUP BY URL ORDER BY c DESC LIMIT 2;
SELECT 1, URL, COUNT(*) AS c FROM hits GROUP BY 1, URL ORDER BY c DESC LIMIT 2;
""")
    assert run('bench', '--db=groups', 'q') == [
        'aaa\t65537', 'b\t65536', '1\taaa\t65537', '1\tb\t65536']
    # Reuse the dictionary translation across K values and resolve ties at the cutoff.
    keys = [f'k{i:02}' for i in reversed(range(33))]
    pq.write_table(pa.table(dict(tag=keys * 8192 + ['k32', 'k16'])), 'cutoff.parquet')
    run('copy', 'cutoff.parquet', 'cutoff.db')
    limits = [1, 2, 3, 16, 33, 40]
    Path('q').write_text(''.join(
        f"SELECT tag, COUNT(*) AS c FROM hits GROUP BY tag ORDER BY c DESC LIMIT {k};\n" for k in limits))
    ranked = ['k16\t8193', 'k32\t8193'] + [f'{key}\t8192' for key in sorted(keys) if key not in ('k16', 'k32')]
    assert run('bench', '--db=cutoff.db', 'q') == [line for k in limits for line in ranked[:k]]
    # Exercise both CASE branches, repeated users, and excluded rows.
    pq.write_table(pa.table(dict(
        SearchPhrase=['word'] * 6, Title=['Google b', 'Google a', 'Google c',
                                        'Google d', 'Other', 'Google x'],
        URL=['b', 'b', 'a', 'a', 'a', 'x.google.org'], UserID=[1, 1, 2, 3, 4, 5],
        CounterID=[62, 62, 62, 62, 62, None], IsRefresh=[0, 0, 0, 0, 1, 0],
        EventDate=['2013-07-01'] * 3 + ['2013-08-01', '2013-07-31', '2013-07-01'],
        TraficSourceID=[3] * 6, SearchEngineID=[0, 0, 1, 1, 1, 1],
        AdvEngineID=[0] * 6, Referer=['r'] * 6)), 'hits.parquet')
    run('copy', 'hits.parquet', 'hits.db')
    Path('q').write_text(queries[22] + '\n' + queries[39].replace(' OFFSET 1000', ''))
    assert run('bench', '--db=hits.db', 'q') == [
        'word\ta\tGoogle a\t4\t3', '3\t0\t0\tr\tb\t2', '3\t1\t0\t\ta\t1']
    # Split runs across 16-bit weights, partitions and worker boundaries.
    import numpy as np
    pos = np.arange(2_400_000, dtype=np.int64)
    code = pos % 300007
    code[:65535] = -1
    code[65535:131071] = -2
    code[131071:196608] = -3
    code[196608:796608] = -4
    code[-100:] = 500000
    pq.write_table(pa.table(dict(k=code, flag=pos % 2, v=pos % 400009)), 'runs.parquet')
    run('copy', 'runs.parquet', 'runs.db')
    Path('q').write_text(
        "SELECT k, count(*) AS c FROM hits GROUP BY k ORDER BY c DESC LIMIT 4;\n"
        "SELECT k, count(*) AS c FROM hits WHERE flag = 1 GROUP BY k ORDER BY c DESC LIMIT 2;\n")
    assert run('bench', '--db=runs.db', 'q') == [
        '-4\t600000', '-3\t65537', '-2\t65536', '-1\t65535', '-4\t300000', '-3\t32769']
    # The same hot group receives distinct pairs from multiple partitions.
    Path('q').write_text((
        "SELECT k, count(DISTINCT v) AS c FROM hits GROUP BY k ORDER BY c DESC LIMIT 2;\n"
        "SELECT k, count(DISTINCT v) AS c FROM hits WHERE flag = 1 GROUP BY k ORDER BY c DESC LIMIT 2;\n"
    ) * 3)
    assert run('bench', '--db=runs.db', 'q') == [
        '-4\t400009', '-3\t65537', '-4\t300000', '-3\t32769'] * 3
    # Removing the hot groups leaves a high-cardinality, balanced selection.
    Path('q').write_text("SELECT k, count(DISTINCT v) AS c FROM hits WHERE k >= 0 "
                         "GROUP BY k ORDER BY c DESC LIMIT 1;\n" * 3)
    assert run('bench', '--db=runs.db', 'q') == ['500000\t100'] * 3
    # Split identical composite keys across workers. Vary predicates after
    # cache admission to ensure the bitmap and counts are computed afresh.
    old_rows = os.environ.get('ZHDB_RG_ROWS')
    os.environ['ZHDB_RG_ROWS'] = '1024'
    try:
        batch = pq.read_table('hits.parquet')
        pq.write_table(pa.concat_tables([batch] * 2048), 'many.parquet')
        run('copy', 'many.parquet', 'many.db')
    finally:
        if old_rows is None:
            del os.environ['ZHDB_RG_ROWS']
        else:
            os.environ['ZHDB_RG_ROWS'] = old_rows
    composite = queries[39].replace(' OFFSET 1000', '')
    Path('q').write_text('\n'.join([composite, composite, composite.replace('IsRefresh = 0', 'IsRefresh = 1')]))
    assert run('bench', '--db=many.db', 'q') == [
        '3\t0\t0\tr\tb\t4096', '3\t1\t0\t\ta\t2048'] * 2 + ['3\t1\t0\t\ta\t2048']
    # Three keys straddle the capacity sample and recur in later row groups.
    ids = list(range(8192)) + [4095, 4096, 4097, 4096, 4097, 4097] * 50000
    pq.write_table(pa.table(dict(a=ids, b=[i % 2 for i in ids], c=[0] * len(ids),
                                 s=['yes'] * len(ids), t=['dst'] * len(ids))), 'boundary.parquet')
    run('copy', 'boundary.parquet', 'boundary.db')
    sql = """SELECT a,b,c,CASE WHEN b=0 THEN s ELSE 'no' END AS src,t AS dest,COUNT(*) AS n
             FROM hits WHERE a>=0 GROUP BY a,b,c,src,dest ORDER BY n DESC LIMIT 3;"""
    Path('q').write_text((sql + '\n') * 3)
    assert run('bench', '--db=boundary.db', 'q') == [
        '4097\t1\t0\tno\tdst\t150001', '4096\t0\t0\tyes\tdst\t100001', '4095\t1\t0\tno\tdst\t50001'] * 3
    # Read admitted source pages with a different predicate on the third scan.
    Path('q').write_text('\n'.join([queries[22], queries[22], queries[22].replace('%Google%', '%Other%')]))
    assert run('bench', '--db=hits.db', 'q') == [
        'word\ta\tGoogle a\t4\t3', 'word\ta\tGoogle a\t4\t3', 'word\ta\tOther\t1\t1']
    # Local IDs rotate each group, but dictionary values are shared.
    size = 262144
    keys = [f"city{i % 97}" for i in range(size)]
    pq.write_table(pa.table(dict(city=keys, x=[(i*65537) % 100003 for i in range(size)])), 'global.parquet')
    old = os.environ.get('ZHDB_RG_ROWS')
    os.environ['ZHDB_RG_ROWS'] = '16384'
    run('copy', 'global.parquet', 'global.db')
    pq.write_table(pa.table(dict(uid=[(i % 997) * 10**10 for i in range(size)],
                                 noise=[rng.getrandbits(60) for _ in range(size)])), 'ids.parquet')
    run('copy', 'ids.parquet', 'ids.db')
    assert Path('ids.db').read_bytes()[:4] == b'ZRG4'
    Path('q').write_text('SELECT COUNT(DISTINCT uid) FROM hits;\n' * 3)
    assert run('bench', '--db=ids.db', 'q') == ['997'] * 3
    if old is None:
        del os.environ['ZHDB_RG_ROWS']
    else:
        os.environ['ZHDB_RG_ROWS'] = old
    data = Path('global.db').read_bytes()
    assert data[:4] == b'ZRG3'
    Path('q').write_text("SELECT COUNT(*) FROM hits WHERE city LIKE '%7%';\n"
                         "SELECT COUNT(*) FROM hits WHERE city LIKE 'city9%';\n"
                         "SELECT COUNT(DISTINCT city) FROM hits;")
    assert run('bench', '--db=global.db', 'q') == [
        str(sum('7' in k for k in keys)), str(sum(k.startswith('city9') for k in keys)), '97']
    Path('broken').write_bytes(data[:-12] + b'\xff'*4 + data[-8:])
    run('bench', '--db=broken', 'q', fail=True)
    # A match can cross a dictionary boundary just before a real match.
    texts = ['x' * 15 + 'a', 'aaab', '', 'ab', 'cd', 'xxabcd', 'x' * 32 + 'aaa', None, 'aaab']
    for pos in (30, 31, 32, 33, 62, 63, 64, 65):
        texts.extend(['x' * pos + 'abca', 'x' * pos + 'axca', 'abca' + 'x' * pos])
    # Bias the sample toward a common final byte. A prefix and middle
    # match alone must not accept the string, including across entries.
    texts += ['x' * 4200, 'q加rx', 'q加ry', 'q加', 'rx', 'x' * 17 + 'q加rx']
    pq.write_table(pa.table(dict(word=texts)), 'edges.parquet')
    run('copy', 'edges.parquet', 'edges.db')
    for needle in ('aaa', 'abcd', 'bc', 'zz', 'aa', 'xx', 'a', 'abca', 'q加rx', 'q加rz', 'x' * 16, 'x' * 32, 'x' * 63):
        Path('q').write_text(f"SELECT count(*) FROM hits WHERE word LIKE '%{needle}%';")
        count = sum(needle in t for t in texts if t is not None)
        assert run('bench', '--db=edges.db', 'q') == [str(count)]
    # A literal can straddle an 8 KiB scan boundary but never two entries.
    long = '0123456789abcdefghijklmnopqrstuvw'
    texts = ['w' * 65533 + 'crossing' + 'v' * 65524 + 'tailhit', 'x' * 8191 + long, 'abcde', 'fghij', 'y' * 17000 + '雪月星',
             'z' * 8192 + 'abcde', None, '', 'abcde']
    pq.write_table(pa.table(dict(word=texts)), 'grams.parquet')
    run('copy', 'grams.parquet', 'grams.db')
    needles = [long, 'abcdefghij', 'abcde', '雪月星', 'zabcde', long[:19] + '!', '01234', long, 'crossing', 'tailhit']
    Path('q').write_text(''.join(
        f"SELECT count(*) FROM hits WHERE word LIKE '%{needle}%';\n" for needle in needles))
    assert run('bench', '--db=grams.db', 'q') == [
        str(sum(needle in t for t in texts if t is not None)) for needle in needles]
    # Timestamp values share a formatting buffer. Keep keys stable across midnight.
    pq.write_table(pa.table(dict(stamp=[86400, 86399, 0, 60, 59, 86459, 86460, 60])), 'dates.parquet')
    run('copy', 'dates.parquet', 'dates.db')
    sql = ("SELECT date_trunc('minute', stamp) AS m, count(*) AS c FROM hits "
           "GROUP BY date_trunc('minute', stamp) ORDER BY ")
    Path('q').write_text(sql + "m DESC LIMIT 3 OFFSET 1;\n" +
                         sql + "date_trunc('minute', stamp) LIMIT 3 OFFSET 1;")
    asc = ['1970-01-01 00:01:00\t2', '1970-01-01 23:59:00\t1', '1970-01-02 00:00:00\t2']
    assert run('bench', '--db=dates.db', 'q') == asc[::-1] + asc
    # Exercise both widths across worker boundaries and pre-epoch values.
    stamps = [-86401, -1, 0, 60, 86399, 86460] * 50001
    pq.write_table(pa.table(dict(stamp=stamps)), 'calendar.parquet')
    run('copy', 'calendar.parquet', 'calendar.db')
    for unit, expected in [('minute', [(0, 1), (1, 2), (59, 3)]),
                           ('year', [(1969, 2), (1970, 4)]),
                           ('day', [(1, 3), (2, 1), (30, 1), (31, 1)])]:
        expr = f'extract({unit} from stamp)'
        Path('q').write_text(f'SELECT {expr} AS m, count(*) FROM hits GROUP BY {expr} ORDER BY m;')
        assert run('bench', '--db=calendar.db', 'q') == [f'{k}\t{count * 50001}' for k, count in expected]
    # Verify SUM follows the right group after local COUNT TopK compaction.
    nums = [k for k in range(1, 601) for _ in range(k)]
    pq.write_table(pa.table(dict(x=nums, y=[k+1 for k in nums], v=range(len(nums)))), 'compact.parquet')
    run('copy', 'compact.parquet', 'compact.db')
    Path('q').write_text('SELECT x, y, count(*) AS c, sum(y) FROM hits GROUP BY x, y ORDER BY c DESC LIMIT 3 OFFSET 2;')
    assert run('bench', '--db=compact.db', 'q') == [
        f'{k}\t{k+1}\t{k}\t{k*(k+1)}' for k in (598,597,596)]
    # Filtered positions differ from row IDs. Each repeat has a distinct payload.
    Path('q').write_text('SELECT x, y, count(*) AS c, sum(v) FROM hits WHERE v > 12345 '
                         'GROUP BY x, y ORDER BY c DESC LIMIT 3 OFFSET 2;')
    assert run('bench', '--db=compact.db', 'q') == [
        f'{k}\t{k+1}\t{k}\t{sum(range(k*(k-1)//2, k*(k+1)//2))}' for k in (598, 597, 596)]
    # A deep offset bypasses local pruning. Both order forms must agree.
    for expr in ('freq', 'count(*)'):
        Path('q').write_text('SELECT x, y, count(*) AS freq FROM hits GROUP BY x, y '
                             f'ORDER BY {expr} DESC LIMIT 3 OFFSET 514;')
        assert run('bench', '--db=compact.db', 'q') == [
            f'{k}\t{k+1}\t{k}' for k in (86, 85, 84)]
    # The distinct counts per group are 1..600, irrespective of partitioning.
    pq.write_table(pa.table(dict(x=nums, v=range(len(nums)))), 'rank.parquet')
    run('copy', 'rank.parquet', 'rank.db')
    sql = 'SELECT x, COUNT(DISTINCT v) AS c FROM hits GROUP BY x ORDER BY c DESC LIMIT 3 OFFSET 2;'
    Path('q').write_text((sql + '\n') * 3)
    assert run('bench', '--db=rank.db', 'q') == [f'{k}\t{k}' for k in (598,597,596)] * 3
    Path('q').write_text(sql.replace('c DESC', 'c ASC'))
    assert run('bench', '--db=rank.db', 'q') == [f'{k}\t{k}' for k in (3,4,5)]
    Path('q').write_text(sql.replace('ORDER BY', 'HAVING COUNT(DISTINCT v) < 15 ORDER BY'))
    assert run('bench', '--db=rank.db', 'q') == [f'{k}\t{k}' for k in (12,11,10)]
    Path('q').write_text('SELECT v, x, COUNT(*) AS c, SUM(x) FROM hits GROUP BY v, x ORDER BY c DESC LIMIT 10;')
    rows = run('bench', '--db=rank.db', 'q')
    assert len(rows) == 10
    for row in rows:
        v, x, count, total = map(int, row.split('\t'))
        assert count == 1 and total == x == nums[v]
    # More than 32 groups, enough unique keys to grow the 64 hash tables,
    # and winners that repeat after the first batch of views is released.
    keys = [f'k{i:06d}' for i in range(210000)]
    pq.write_table(pa.table({
        'bucket': [i // 4096 for i in range(len(keys))] + [99] * 5,
        'rankval': [0] * len(keys) + [1] * 5,
        'URL': keys + [keys[-1], keys[-1], keys[0], keys[0], keys[1]],
        'Referer': ['https://example.org/z'] * len(keys) + ['https://example.org/a'] * 5,
    }), 'partition.parquet')
    saved_rows = os.environ.get('ZHDB_RG_ROWS')
    os.environ['ZHDB_RG_ROWS'] = '4096'
    try:
        run('copy', 'partition.parquet', 'partition')
    finally:
        if saved_rows is None:
            os.environ.pop('ZHDB_RG_ROWS')
        else:
            os.environ['ZHDB_RG_ROWS'] = saved_rows
    Path('q').write_text(queries[28] + '\n' + queries[33].replace('LIMIT 10', 'LIMIT 3'))
    assert run('bench', '--db=partition', 'q') == [
        'example.org\t21.0\t210005\thttps://example.org/a',
        'k000000\t3', 'k209999\t3', 'k000001\t2']
    # The offset cuts through a tie spanning all string partitions.
    Path('q').write_text("SELECT URL, count(*) AS c FROM hits WHERE bucket >= 0 "
                         "GROUP BY URL ORDER BY c DESC LIMIT 3 OFFSET 1000;")
    assert run('bench', '--db=partition', 'q') == [f'k{i:06d}\t1' for i in range(999, 1002)]
    # Reuse only dictionary translations. Vary K and test ties across batches.
    Path('q').write_text('\n'.join(queries[33].replace('LIMIT 10', f'LIMIT {k}') for k in (3, 2, 3)))
    winners = ['k000000\t3', 'k209999\t3', 'k000001\t2']
    assert run('bench', '--db=partition', 'q') == winners + winners[:2] + winners
    Path('q').write_text(
        "SELECT rankval, URL FROM hits WHERE URL <> '' ORDER BY rankval, URL DESC LIMIT 2;\n"
        "SELECT URL FROM hits ORDER BY rankval DESC, URL LIMIT 3;")
    assert run('bench', '--db=partition', 'q') == [
        '0\tk209999', '0\tk209998', 'k000000', 'k000000', 'k000001']
    # The best block only supplies five qualifying rows. It cannot prune
    # the next block until K rows have been found.
    Path('q').write_text(
        "SELECT URL FROM hits ORDER BY bucket DESC, URL LIMIT 6;\n"
        "SELECT URL FROM hits WHERE rankval = 0 ORDER BY bucket DESC, URL DESC LIMIT 2;")
    assert run('bench', '--db=partition', 'q') == [
        'k000000', 'k000000', 'k000001', 'k209999', 'k209999', 'k208896',
        'k209999', 'k209998']
    # Local K ends inside a tie. Later frames and later groups can win.
    # Alternate directions to exercise shared offsets without reusing text.
    n = 262147
    keys = [f'{(i * 773) % n:06d}' + 'z' * 22 for i in range(n)]
    ranks = [(i * 97 % 131072) // 17 for i in range(n)]
    pq.write_table(pa.table(dict(k=ranks, s=keys, pos=range(n))), 'framed.parquet')
    run('copy', 'framed.parquet', 'framed.db')
    # Equal strings from different local dictionaries retain their multiplicity.
    labels = [None, '', 'a', 'z', 'a', 'z', 'm'] * 40000
    for start in (0, 131072, 262144):
        labels[start:start+2] = ['A', 'zz']
    pq.write_table(pa.table(dict(s=labels)), 'ties.parquet')
    run('copy', 'ties.parquet', 'ties.db')
    orders = ['ASC', 'DESC'] * 3
    Path('q').write_text('\n'.join(
        f"SELECT s FROM hits WHERE s <> '' ORDER BY s {order} LIMIT 7;" for order in orders))
    assert run('bench', '--db=ties.db', 'q') == (['A'] * 3 + ['a'] * 4 + ['zz'] * 3 + ['z'] * 4) * 3
    # Vary K across cached page bounds, including ties in discarded pages.
    Path('q').write_text("\n".join(
        f"SELECT s FROM hits WHERE s <> '' ORDER BY s {order} LIMIT {k};"
        for k in (7, 1, 2, 4) for order in ('ASC', 'DESC')))
    assert run('bench', '--db=ties.db', 'q') == [
        x for k in (7, 1, 2, 4) for seq in (['A'] * 3 + ['a'] * 4, ['zz'] * 3 + ['z'] * 4)
        for x in seq[:k]]
    queries_top = []
    expected = []
    for direction, sign in [('ASC', 1), ('DESC', -1)]:
        queries_top.append(f"SELECT k,s FROM hits WHERE s <> '' ORDER BY k {direction}, s DESC LIMIT 10;")
        best = heapq.nlargest(10, zip(ranks, keys), key=lambda pair: (-sign * pair[0], pair[1]))
        expected.extend(f'{k}\t{v}' for k, v in best)
    Path('q').write_text('\n'.join(queries_top * 3))
    assert run('bench', '--db=framed.db', 'q') == expected * 3
    # Read the same nonzero frame repeatedly, then switch frames and
    # cross a 1 MiB boundary inside a single 28-byte string.
    indices = [120000, 120001, 120000, 10, 9362, 37449, 120001]
    Path('q').write_text('\n'.join(
        f"SELECT s FROM hits WHERE pos = {i} AND s LIKE '%z%' ORDER BY pos LIMIT 1;"
        for i in indices))
    assert run('bench', '--db=framed.db', 'q') == [keys[i] for i in indices]
    # Revisit cached frames with new rows and a string spanning two frames.
    batches = [[1, 37449, 90000], [37449, 90001], [2, 37449, 90002], [37449], [3, 9300, 9362, 9363, 18000], [4, 9301, 9362, 9364, 18001]]
    Path('q').write_text('\n'.join(
        f"SELECT s FROM hits WHERE pos IN ({','.join(map(str, batch))}) ORDER BY pos LIMIT 5;"
        for batch in batches))
    assert run('bench', '--db=framed.db', 'q') == [keys[i] for batch in batches for i in batch]
    strings = ['x' * i + 'abc' + 'x' * 20 for i in range(35)] + ['abXc' * 10, None, '']
    pq.write_table(pa.table({'s': strings, 'n': [None, *range(37)]}), 'vectors.parquet')
    run('copy', 'vectors.parquet', 'vectors')
    Path('q').write_text(
        "SELECT count(*) FROM hits WHERE s LIKE '%abc%';\n"
        "SELECT sum(n), sum(n+1), min(n), max(n) FROM hits;")
    assert run('bench', '--db=vectors', 'q') == ['35', '666\t703\t0\t36']
    # Warm complete pages with different predicates, then exercise cache hits.
    # Cover signed byte bins, a skewed key and a non-multiple-of-four tail.
    skew = [0] * 131072 + [-128, -1, 0, 127] * 301 + [0] * 4001
    pq.write_table(pa.table({'k': skew}), 'skew.parquet')
    run('copy', 'skew.parquet', 'skew.db')
    Path('q').write_text(
        "SELECT count(*) FROM hits WHERE k <> 0;\n"
        "SELECT count(*) FROM hits WHERE k < 0;\n"
        "SELECT k, count(*) FROM hits WHERE k <> -1 GROUP BY k ORDER BY count(*) DESC;\n"
        "SELECT sum(k) FROM hits;")
    rows = run('bench', '--db=skew.db', 'q')
    assert rows[:2] == ['903', '602'] and rows[-1] == '-602', rows
    assert sorted(rows[2:-1]) == ['-128\t301', '0\t135374', '127\t301'], rows
    # The bounded count reduction must preserve offsets after many trims.
    pq.write_table(pa.table({'k': [str(i) for i in range(70) for _ in range(i+1)],
                             'flag': [1] * 2485}), 'offset.parquet')
    run('copy', 'offset.parquet', 'offset.db')
    Path('q').write_text('SELECT k, COUNT(*) AS c FROM hits WHERE flag = 1 GROUP BY k ORDER BY c DESC LIMIT 3 OFFSET 5;')
    assert run('bench', '--db=offset.db', 'q') == ['64\t65', '63\t64', '62\t63']
    Path('schema').write_text('#schema: id:int\tlabel:text\n')
    Path('data.tsv').write_text('7\tgreen\n8\t\\N')
    os.environ['ZHDB_ROW_GROUPS'] = '1'
    run('copy', 'data.tsv', 'db', '--schema=schema')
    Path('q').write_text('SELECT sum(id), count(label) FROM hits;')
    assert run('bench', '--db=db', 'q') == ['15\t1']
    # Generic REGEXP_REPLACE grouping (including a non-matching pattern)
    Path('q').write_text(r"""SELECT REGEXP_REPLACE(Referer, '^https://([a-z])\.test/.*$', 'host-\1') AS k, AVG(length(Referer)) AS l, COUNT(*) AS c, MIN(Referer) FROM hits WHERE Referer <> '' GROUP BY k HAVING COUNT(*) > 0 ORDER BY l DESC LIMIT 25;""")
    rows = run('bench', '--db=hosts', 'q')
    assert sorted((r.split('\t')[0], r.split('\t')[2]) for r in rows) == [
        ('host-a', '8192'), ('host-b', '4096')], rows
    Path('q').write_text(r"""SELECT REGEXP_REPLACE(Referer, '^http://([^/]+)/.*$', 'X\1') AS k, AVG(length(Referer)) AS l, COUNT(*) AS c, MIN(Referer) FROM hits WHERE Referer <> '' GROUP BY k HAVING COUNT(*) > 0 ORDER BY l DESC LIMIT 25;""")
    rows = run('bench', '--db=hosts', 'q')
    assert sorted((r.split('\t')[0], r.split('\t')[2]) for r in rows) == [
        ('https://a.test/x', '8192'), ('https://b.test/y', '4096')], rows
    # Distinct source strings coalesce across dictionary pages. Check weighted
    # counts, lengths and minima even after many intervening keys.
    labels = [f'{i:05d}' for i in range(9001)]
    samples = [f'{key}/{suffix}' for suffix in ('zz', 'aa', 'zz', 'bb') for key in labels]
    samples += [f'{i:05d}/' + 'x' * (i + 3) for i in range(17)]
    pq.write_table(pa.table({'tag': samples * 5}), 'many.parquet')
    run('copy', 'many.parquet', 'many.db')
    query = r"""SELECT REGEXP_REPLACE(tag, '^([^/]+)/.*$', 'key-\1') AS k, AVG(length(tag)) AS l, COUNT(*) AS c, MIN(tag) FROM hits WHERE tag <> '' GROUP BY k HAVING COUNT(*) > 20 ORDER BY l DESC LIMIT 25;"""
    Path('q').write_text((query + '\n') * 3)
    got = run('bench', '--db=many.db', 'q')
    assert len(got) == 51, got[:3]
    for i, row in zip(list(reversed(range(17))) * 3, got):
        key, avg, count, minimum = row.split('\t')
        assert (key, float(avg), count, minimum) == (f'key-{i:05d}', (41 + i) / 5, '25', f'{i:05d}/aa'), row
    maximum = query.replace('MIN(tag)', 'MAX(tag)')
    Path('q').write_text((query + '\n' + maximum + '\n') * 3)
    expected_max = [r.rsplit('\t', 1)[0] + f'\t{i:05d}/zz'
                    for i, r in zip(reversed(range(17)), got)]
    assert run('bench', '--db=many.db', 'q') == (got[:17] + expected_max) * 3
    # Alternate a captured slice with an allocated replacement on warm pages.
    capture = query.replace("key-", "")
    Path('q').write_text((capture + '\n' + query + '\n') * 3)
    expected = got[:17]
    assert run('bench', '--db=many.db', 'q') == ([r[4:] for r in expected] + expected) * 3
    # Integer epoch-day columns are normalized only when listed explicitly.
    saved_dates = os.environ.get('ZHDB_PARQUET_DATE_COLUMNS')
    os.environ['ZHDB_PARQUET_DATE_COLUMNS'] = 'EventDate,OtherDate'
    try:
        pq.write_table(pa.table({'EventDate': pa.array([19539, 19540], pa.int32()),
                                 'OtherDate': pa.array([19541, 19542], pa.int32()),
                                 'v': [1, 2]}), 'dates.parquet')
        run('copy', 'dates.parquet', 'dates.db')
    finally:
        if saved_dates is None:
            os.environ.pop('ZHDB_PARQUET_DATE_COLUMNS', None)
        else:
            os.environ['ZHDB_PARQUET_DATE_COLUMNS'] = saved_dates
    Path('q').write_text('SELECT EventDate, OtherDate, v FROM hits ORDER BY v;')
    assert run('bench', '--db=dates.db', 'q') == [
        '2023-07-01\t2023-07-03\t1', '2023-07-02\t2023-07-04\t2']
print('row group checks passed')
