#!/bin/bash
# Exercise non-aligned ranges, NULL masks and both schema layouts.
set -euo pipefail
bin=${ZHDB_BIN:-./zig-out/bin/zhdb}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
printf '#schema: id:int\tlabel:text\tvalue:float\tpad:text\n' > "$tmp/schema"
python3 - "$tmp/data" <<'PY'
import sys
with open(sys.argv[1], 'w') as f:
    for i in range(20001):
        label = r'\N' if i % 10 == 0 else 'key' + str(i % 37)
        pad = 'x' * 240
        end = '\r\n' if i < 20000 else ''
        f.write(f'{i}\t{label}\t1.5\t{pad}{end}')
PY
cat "$tmp/schema" "$tmp/data" > "$tmp/inline"
cat > "$tmp/queries" <<'SQL'
SELECT count(*), sum(id), count(label), sum(value) FROM hits;
SELECT id, label FROM hits WHERE id = 19999;
SQL
export ZHDB_STREAM_JOBS=2
"$bin" copy "$tmp/data" "$tmp/separate.zdb" --schema="$tmp/schema"
ZHDB_FUSED_LOAD=1 "$bin" copy "$tmp/inline" "$tmp/inline.zdb"
for db in "$tmp"/*.zdb; do
    result=$("$bin" bench --db="$db" "$tmp/queries" 2>&1)
    echo "$result"
    grep -Fq -- $'-> 20001\t200010000\t18000\t30001.5' <<< "$result"
    grep -Fq -- $'-> 19999\tkey19' <<< "$result"
done
printf '1\tmissing\n' > "$tmp/short"
if "$bin" copy "$tmp/short" "$tmp/bad.zdb" --schema="$tmp/schema"; then
    exit 1
fi
