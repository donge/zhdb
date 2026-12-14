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
    # Damage the first column of group 1. Projection and group pruning
    # should still work, while reading that block must fail.
    data = bytearray(Path('db').read_bytes())
    pos = 14
    for _ in table.schema:
        pos += 3 + struct.unpack_from('<H', data, pos + 1)[0]
    data[pos + 4 + len(table.schema) * 26] ^= 255
    Path('bad').write_bytes(data)
    Path('q').write_text('SELECT count(*) FROM hits; SELECT sum(cost) FROM hits; SELECT id FROM hits WHERE id = 131074;')
    assert run('bench', '--db=bad', 'q') == ['131075', '181074', '131074']
    Path('q').write_text('SELECT sum(id) FROM hits;')
    run('bench', '--db=bad', 'q', fail=True)
    Path('schema').write_text('#schema: id:int\tlabel:text\n')
    Path('data.tsv').write_text('7\tgreen\n8\t\\N')
    os.environ['ZHDB_ROW_GROUPS'] = '1'
    run('copy', 'data.tsv', 'db', '--schema=schema')
    Path('q').write_text('SELECT sum(id), count(label) FROM hits;')
    assert run('bench', '--db=db', 'q') == ['15\t1']
print('row group checks passed')
