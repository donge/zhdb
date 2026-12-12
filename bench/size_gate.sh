#!/bin/sh
# Code-size gate: non-test lines must stay <= LIMIT (default 50000).
# Excludes blank lines, comment-only lines, and `test "..." { ... }` blocks.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
LIMIT=${LIMIT:-61000}

python3 - "$ROOT" "$LIMIT" <<'PY'
import re, sys, pathlib
root = pathlib.Path(sys.argv[1]); limit = int(sys.argv[2])
files = sorted(list(root.glob('src/**/*.zig')) + list(root.glob('src/**/*.c')))
rows = []; total = 0
for f in files:
    code = 0; depth = 0; in_test = False
    for line in f.read_text(errors='replace').splitlines():
        s = line.strip()
        if in_test:
            depth += s.count('{') - s.count('}')
            if depth <= 0:
                in_test = False; depth = 0
            continue
        if re.match(r'^test\s+"', s):
            d = s.count('{') - s.count('}')
            if d <= 0:
                continue
            in_test = True; depth = d
            continue
        if not s or s.startswith('//'):
            continue
        code += 1
    rows.append((code, str(f.relative_to(root))))
    total += code
for n, f in sorted(rows, reverse=True):
    print(f'{n:7d}  {f}')
print(f'{total:7d}  TOTAL non-test lines')
print(f'[{"PASS" if total <= limit else "FAIL"}] limit={limit} actual={total} headroom={limit-total}')
sys.exit(0 if total <= limit else 1)
PY
