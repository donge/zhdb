"""Run with a Python environment containing PyArrow after zig build."""
import os
import struct
import subprocess
import sys
from pathlib import Path
from tempfile import TemporaryDirectory

import pyarrow as pa
import pyarrow.parquet as pq

bin_path = Path(os.getenv('ZHDB_BIN', 'zig-out/bin/zhdb')).resolve()
os.environ.update(ZHDB_PYTHON=sys.executable, ZHDB_DUMP_ALL='1')


def run(*args, fail=False):
    p = subprocess.run([bin_path, *args], capture_output=True, text=True)
    assert bool(p.returncode) == fail, p.stderr
    return [line[6:] for line in p.stderr.splitlines() if line.startswith('   -> ')]


with TemporaryDirectory() as tmp:
    os.chdir(tmp)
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
    data[pos + 4 + len(table.schema) * 26] ^= 255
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
    Path('q').write_text("""
SELECT URL, COUNT(*) AS c FROM hits GROUP BY URL ORDER BY c DESC LIMIT 2;
SELECT 1, URL, COUNT(*) AS c FROM hits GROUP BY 1, URL ORDER BY c DESC LIMIT 2;
""")
    assert run('bench', '--db=groups', 'q') == [
        'aaa\t65537', 'b\t65536', '1\taaa\t65537', '1\tb\t65536']
    Path('schema').write_text('#schema: id:int\tlabel:text\n')
    Path('data.tsv').write_text('7\tgreen\n8\t\\N')
    os.environ['ZHDB_ROW_GROUPS'] = '1'
    run('copy', 'data.tsv', 'db', '--schema=schema')
    Path('q').write_text('SELECT sum(id), count(label) FROM hits;')
    assert run('bench', '--db=db', 'q') == ['15\t1']
print('row group checks passed')
