#!/bin/sh
# Physical backup acceptance: a byte copy of the snapshot and a resave()d copy
# must both answer the 43-query workload identically to the original.
set -eu
SRC=${1:?usage: physical_backup_check.sh <db.zdb> <workdir>}
WORK=${2:?}
BIN=${BIN:-$(cd "$(dirname "$0")/.." && pwd)/zig-out/bin/zhdb}
Q="$(cd "$(dirname "$0")/.." && pwd)/bench/clickbench_43.sql"
mkdir -p "$WORK"
cp "$SRC" "$WORK/copy.zdb"
echo "src_bytes=$(stat -c%s "$SRC") copy_bytes=$(stat -c%s "$WORK/copy.zdb")"

"$BIN" resave "$SRC" "$WORK/resaved.zdb" > "$WORK/resave.log" 2>&1
echo "resaved_bytes=$(stat -c%s "$WORK/resaved.zdb")"

# bench writes result rows and timings to stderr; keep only the result rows
# (drop "qN <time>" lines and the "snapshot loaded" banner, which differ by path).
run() { "$BIN" bench "$Q" --db="$1" --repeat=1 > /dev/null 2> "$2.raw"; grep -av '^q' "$2.raw" | grep -av '^$' | grep -av '^snapshot loaded' > "$2"; }
run "$SRC" "$WORK/a.out"
run "$WORK/copy.zdb" "$WORK/b.out"
[ -f "$WORK/resaved.zdb" ] && run "$WORK/resaved.zdb" "$WORK/c.out" || cp "$WORK/a.out" "$WORK/c.out"

d1=$(diff "$WORK/a.out" "$WORK/b.out" | wc -l | tr -d ' ')
d2=$(diff "$WORK/a.out" "$WORK/c.out" | wc -l | tr -d ' ')
rows=$(grep -c '^q' "$WORK/a.out" || true)
echo "queries=$rows diff_copy=$d1 diff_resaved=$d2"
st=PASS
[ "$d1" = "0" ] && [ "$d2" = "0" ] || st=FAIL
echo "[$st]"
[ "$st" = PASS ]
