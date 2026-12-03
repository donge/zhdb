#!/usr/bin/env bash
# Build a partitioned snapshot set from the shared ClickBench TSV.
#
#   tests/clickbench_partition_load.sh [rows-per-part] [jobs]
#
# The input is the typed TSV (a #schema: header followed by rows). It is
# split at line boundaries, the schema header is prepended to every part,
# and each part is loaded with ZHDB_COL_LOAD=1 in parallel.
#
# This is a prototype. The parallel load itself is fast (10 x 100k rows in
# 0.96 s), but split dominates (24.8 s for 742 MB on a nearly-full APFS
# volume). The production path is a range-based loader that reads the input
# once; see docs/clickbench-ec2.md.
#
# Environment:
#   CLICKBENCH_DATA   input TSV (default ../bench/hits_10m_25col.tsv)
#   CLICKBENCH_PARTS  output directory (default /tmp/zhdb-parts-<pid>)
#   ZHDB_BIN          zhdb executable (default ../zig-out/bin/zhdb)
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
WS="$(cd "$ROOT/.." && pwd)"
DATA="${CLICKBENCH_DATA:-$WS/bench/hits_10m_25col.tsv}"
OUT="${CLICKBENCH_PARTS:-/tmp/zhdb-parts-$$}"
BIN="${ZHDB_BIN:-$ROOT/zig-out/bin/zhdb}"
ROWS="${1:-1000000}"
JOBS="${2:-16}"

[[ -f "$DATA" ]] || { echo "missing $DATA" >&2; exit 1; }
[[ -x "$BIN" ]] || { echo "missing $BIN" >&2; exit 1; }
mkdir -p "$OUT"
rm -f "$OUT"/part_* "$OUT"/load.log

header="$(head -n 1 "$DATA")"
case "$header" in
    '#schema:'*) ;;
    *) echo "first line is not a #schema: header" >&2; exit 1 ;;
esac

t0="$(date +%s.%N)"
tail -n +2 "$DATA" | split -l "$ROWS" - "$OUT/part_"
for p in "$OUT"/part_*; do
    { printf '%s\n' "$header"; cat "$p"; } > "$p.tsv"
    rm -f "$p"
done
t1="$(date +%s.%N)"

export ZHDB_COL_LOAD=1
ls "$OUT"/part_*.tsv | xargs -P "$JOBS" -I{} sh -c '"$0" copy "$1" "$1.zdb"' "$BIN" {} >"$OUT/load.log" 2>&1
t2="$(date +%s.%N)"

PARTS=$(ls "$OUT"/part_*.zdb | wc -l | tr -d ' ')
BYTES=$(python3 - "$OUT" <<'PY'
import os
import sys
print(sum(os.path.getsize(os.path.join(sys.argv[1], n))
          for n in os.listdir(sys.argv[1]) if n.endswith('.zdb')))
PY
)
SPLIT_S=$(awk -v a="$t0" -v b="$t1" 'BEGIN { printf "%.2f", b - a }')
LOAD_S=$(awk -v a="$t1" -v b="$t2" 'BEGIN { printf "%.2f", b - a }')
TOTAL_S=$(awk -v a="$t0" -v b="$t2" 'BEGIN { printf "%.2f", b - a }')

printf '# parts %s\n# rows_per_part %s\n# jobs %s\n' "$PARTS" "$ROWS" "$JOBS"
printf '# split_s %s\n# load_s %s\n# total_s %s\n# bytes %s\n' "$SPLIT_S" "$LOAD_S" "$TOTAL_S" "$BYTES"
