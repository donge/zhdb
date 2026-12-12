#!/bin/sh
# Performance regression gate.
#
#   bench/perf_gate.sh [--update] [--db=<snapshot.zdb>] [--tsv=<hits.tsv>] [--repeat=N]
#
# Measures (all optional, whatever inputs are available):
#   resave_ms   wall time of `zhdb resave <db> <tmp>`   (snapshot write path)
#   size_bytes  produced snapshot size                  (disk metric proxy)
#   hot_ms      sum of per-query minima over bench/clickbench_43.sql
#   peak_rss_mb `/usr/bin/time -v` maximum resident set during the bench run
#
# Compares against bench/perf_baseline.json. Any metric worse than its
# threshold fails the gate (exit 1). `--update` rewrites the baseline.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
BIN=${BIN:-$ROOT/zig-out/bin/zhdb}
DB=${DB:-}
TSV=${TSV:-}
REPEAT=${REPEAT:-3}
BASE=$ROOT/bench/perf_baseline.json
# allowed regression per metric (fractions)
T_LOAD=${T_LOAD:-0.10}
T_SIZE=${T_SIZE:-0.05}
T_HOT=${T_HOT:-0.10}
T_RSS=${T_RSS:-0.10}
UPDATE=0
for a in "$@"; do
  case "$a" in
    --update) UPDATE=1 ;;
    --db=*) DB=${a#--db=} ;;
    --tsv=*) TSV=${a#--tsv=} ;;
    --repeat=*) REPEAT=${a#--repeat=} ;;
    *) echo "unknown arg: $a" >&2; exit 2 ;;
  esac
done
WORK=$(mktemp -d 2>/dev/null || echo /tmp/zhdb_gate)
mkdir -p "$WORK"

resave_ms=0; size_bytes=0; hot_ms=0; rss_mb=0
if [ -n "$DB" ]; then
  t0=$(date +%s%N)
  "$BIN" resave "$DB" "$WORK/out.zdb" >/dev/null 2>&1
  t1=$(date +%s%N)
  resave_ms=$(( (t1 - t0) / 1000000 ))
  size_bytes=$(stat -c%s "$WORK/out.zdb" 2>/dev/null || stat -f%z "$WORK/out.zdb")
  "$BIN" bench "$ROOT/bench/clickbench_43.sql" --db="$DB" --repeat="$REPEAT" \
      > "$WORK/hot.out" 2> "$WORK/hot.err"
  hot_ms=$(awk -F'\t' '/^q[0-9]+\t/ { t=$2; sub(/ ms.*/,"",t); s+=t } END { printf "%.1f", s }' "$WORK/hot.out")
  /usr/bin/time -v "$BIN" bench "$ROOT/bench/clickbench_43.sql" --db="$DB" --repeat=1 \
      > /dev/null 2> "$WORK/rss.err" || true
  rss_mb=$(awk '/Maximum resident set size/ { printf "%d", $NF/1024 }' "$WORK/rss.err")
fi
[ -n "$TSV" ] && resave_ms=$resave_ms   # load path exercised by callers via --db

python3 - "$BASE" "$UPDATE" "$resave_ms" "$size_bytes" "$hot_ms" "$rss_mb" \
               "$T_LOAD" "$T_SIZE" "$T_HOT" "$T_RSS" <<'PY'
import json, sys, os
base, update = sys.argv[1], sys.argv[2] == '1'
cur = dict(zip(('resave_ms','size_bytes','hot_ms','peak_rss_mb'), map(float, sys.argv[3:7])))
thr = dict(zip(('resave_ms','size_bytes','hot_ms','peak_rss_mb'), map(float, sys.argv[7:11])))
cur = {k: v for k, v in cur.items() if v > 0}
if update or not os.path.exists(base):
    json.dump(cur, open(base, 'w'), indent=2)
    print('[BASELINE] wrote', base, '->', cur)
    sys.exit(0)
old = json.load(open(base))
ok = True
print(f'{"metric":<14}{"baseline":>12}{"now":>12}{"delta":>9}{"limit":>8}  result')
for k, now in cur.items():
    was = old.get(k)
    if not was:
        print(f'{k:<14}{"-":>12}{now:>12.0f}{"":>9}{"":>8}  (no baseline)'); continue
    d = (now - was) / was
    lim = thr.get(k, 0.10)
    bad = d > lim
    ok = ok and not bad
    print(f'{k:<14}{was:>12.0f}{now:>12.0f}{d*100:>8.1f}%{lim*100:>7.0f}%  {"FAIL" if bad else "ok"}')
print('[PASS]' if ok else '[FAIL]')
sys.exit(0 if ok else 1)
PY
