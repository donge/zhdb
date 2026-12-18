"""Run with a Python environment containing PyArrow after zig build."""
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
    # The first pass partitions raw integers. Later passes can group by
    # cached dictionary IDs. Repeated values span workers and both keys.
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
    assert magic == 0x184D2A51 and size == 8
    data[directory + 8 + size] ^= 255
    Path('damaged').write_bytes(data)
    assert run('bench', '--db=damaged', 'q') == ['7\t600001.0\t2']
    Path('q').write_text("SELECT COUNT(*) FROM hits WHERE URL LIKE 'a_';")
    assert run('bench', '--db=split', 'q') == ['1']
    run('bench', '--db=damaged', 'q', fail=True)
    # A sparse projection reads the code and only the second text page.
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
    # Verify SUM follows the right group after local COUNT TopK compaction.
    nums = [k for k in range(1, 601) for _ in range(k)]
    pq.write_table(pa.table(dict(x=nums,y=[k+1 for k in nums])), 'compact.parquet')
    run('copy', 'compact.parquet', 'compact.db')
    Path('q').write_text('SELECT x, y, count(*) AS c, sum(y) FROM hits GROUP BY x, y ORDER BY c DESC LIMIT 3 OFFSET 2;')
    assert run('bench', '--db=compact.db', 'q') == [
        f'{k}\t{k+1}\t{k}\t{k*(k+1)}' for k in (598,597,596)]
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
    strings = ['x' * i + 'abc' + 'x' * 20 for i in range(35)] + ['abXc' * 10, None, '']
    pq.write_table(pa.table({'s': strings, 'n': [None, *range(37)]}), 'vectors.parquet')
    run('copy', 'vectors.parquet', 'vectors')
    Path('q').write_text(
        "SELECT count(*) FROM hits WHERE s LIKE '%abc%';\n"
        "SELECT sum(n), sum(n+1), min(n), max(n) FROM hits;")
    assert run('bench', '--db=vectors', 'q') == ['35', '666\t703\t0\t36']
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
