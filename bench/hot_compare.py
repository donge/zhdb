"""Compare two local builds on one immutable snapshot. Write per-query CSV."""
import argparse
import csv
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('base', type=Path)
parser.add_argument('candidate', type=Path)
parser.add_argument('snapshot', type=Path)
parser.add_argument('--candidate-snapshot', type=Path, help='Use a separately loaded snapshot for the candidate')
parser.add_argument('--rounds', type=int, default=1)
parser.add_argument('--queries', type=int, nargs='+', choices=range(1, 44), metavar='N')
args = parser.parse_args()
queries = (Path(__file__).resolve().parents[1] / 'clickbench/zhdb/queries.sql').read_text().splitlines()
assert len(queries) == 43
env = dict(os.environ, ZHDB_TABLE='hits', ZHDB_CLICKBENCH_COMPLIANT='1', ZHDB_RESULT_CACHE='0')
out = csv.writer(sys.stdout)
out.writerow(['round', 'query', 'build', 'first_ms', 'second_ms', 'third_ms'])
with tempfile.TemporaryDirectory() as folder:
    sql = Path(folder) / 'repeat.sql'
    for r in range(args.rounds):
        for i, query in enumerate(queries, 1):
            if args.queries and i not in args.queries:
                continue
            sql.write_text((query + '\n') * 3)
            builds = [('base', args.base), ('candidate', args.candidate)]
            for label, binary in (builds if (r+i) % 2 else builds[::-1]):
                snapshot = args.candidate_snapshot if label == 'candidate' and args.candidate_snapshot else args.snapshot
                result = subprocess.run([binary.resolve(), 'bench', f'--db={snapshot}', sql],
                                        capture_output=True, env=env)
                times = re.findall(rb'^q\d+\s+([.\d]+) ms\s+(\d+) rows', result.stderr, re.M)
                if result.returncode or len(times) != 3 or len({n for _, n in times}) != 1:
                    raise RuntimeError((label, i, result.stderr[-500:]))
                out.writerow([r, i, label, *(float(ms) for ms, _ in times)])
                sys.stdout.flush()
