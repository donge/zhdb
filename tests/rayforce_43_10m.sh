#!/usr/bin/env bash
# RayforceDB 3.5.0 side of the 10M/43 ClickBench comparison.
#
#   tests/rayforce_43_10m.sh [cores] [repeat]
#
# Defaults: 8 cores, 3 repeats. The first run converts the shared TSV to a
# 25-column CSV and builds a compressed splayed table under
# $RAYFORCE_WORKDIR (default $TMPDIR/rayforce-clickbench-10m); later runs
# reuse it. The queries are the official ClickBench Rayfall translations in
# tests/rayforce_queries.rfl.
#
# Environment overrides:
#   RAYFORCE_BIN      rayforce executable (default: rayforce in PATH)
#   RAYFORCE_DATA     shared TSV (default: ../bench/hits_10m_25col.tsv)
#   RAYFORCE_WORKDIR  cache directory for hits/ and hits25.csv
#   RAYFORCE_PORT     IPC port (default 5599)
#   DUCKDB_PYTHON     python with duckdb 2.0.1
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
WS="$(cd "$ROOT/.." && pwd)"
BIN="${RAYFORCE_BIN:-$(command -v rayforce || true)}"
DATA="${RAYFORCE_DATA:-$WS/bench/hits_10m_25col.tsv}"
WORK="${RAYFORCE_WORKDIR:-${TMPDIR:-/tmp}/rayforce-clickbench-10m}"
PORT="${RAYFORCE_PORT:-5599}"
CORES="${1:-8}"
REPEAT="${2:-3}"
PY="${DUCKDB_PYTHON:-$WS/.venv-duckdb201/bin/python}"

[[ -n "$BIN" && -x "$BIN" ]] || { echo "rayforce binary not found; set RAYFORCE_BIN" >&2; exit 1; }
[[ -f "$DATA" ]] || { echo "missing $DATA" >&2; exit 1; }
[[ -x "$PY" ]] || { echo "missing $PY (create ../.venv-duckdb201 with duckdb 2.0.1)" >&2; exit 1; }
[[ -f "$HERE/rayforce_queries.rfl" ]] || { echo "missing tests/rayforce_queries.rfl" >&2; exit 1; }

mkdir -p "$WORK"
cd "$WORK"

if [[ ! -d hits ]]; then
    echo "# converting $DATA to 25-column CSV" >&2
    "$PY" - "$DATA" "$WORK/hits25.csv" <<'PY'
import sys

import duckdb

src, dst = sys.argv[1], sys.argv[2]
cols = [
    "UserID", "AdvEngineID", "ResolutionWidth", "SearchPhrase", "EventDate",
    "RegionID", "MobilePhoneModel", "MobilePhone", "SearchEngineID",
    "EventTime", "URL", "Title", "CounterID", "Referer", "WatchID",
    "ClientIP", "IsRefresh", "DontCountHits", "IsLink", "IsDownload",
    "TraficSourceID", "URLHash", "RefererHash", "WindowClientWidth",
    "WindowClientHeight",
]
spec = ", ".join(f"'{c}': 'VARCHAR'" for c in cols)
con = duckdb.connect()
try:
    con.execute(
        f"""
        COPY (
            SELECT UserID, AdvEngineID, ResolutionWidth, SearchPhrase,
                   CAST(EventDate AS DATE) AS EventDate, RegionID,
                   MobilePhoneModel, MobilePhone, SearchEngineID,
                   strftime(to_timestamp(CAST(EventTime AS BIGINT)),
                            '%Y-%m-%d %H:%M:%S') AS EventTime,
                   URL, Title, CounterID, Referer, WatchID, ClientIP,
                   IsRefresh, DontCountHits, IsLink, IsDownload,
                   TraficSourceID, URLHash, RefererHash,
                   WindowClientWidth, WindowClientHeight
              FROM read_csv('{src}', delim='\t', header=false, skip=1,
                            columns={{{spec}}}, quote='', escape='')
        ) TO '{dst}' (FORMAT CSV, HEADER false)
        """
    )
finally:
    con.close()
PY
    rm -rf hits
    cat > load25.rfl <<'RFL'
(set names [
  UserID AdvEngineID ResolutionWidth SearchPhrase EventDate RegionID
  MobilePhoneModel MobilePhone SearchEngineID EventTime URL Title CounterID
  Referer WatchID ClientIP IsRefresh DontCountHits IsLink IsDownload
  TraficSourceID URLHash RefererHash WindowClientWidth WindowClientHeight
])
(set types [
  I64 I16 I32 SYM DATE I32 SYM I64 I16 TIMESTAMP SYM SYM I32 SYM I64
  I32 I16 I16 I16 I16 I16 I64 I64 I16 I16
])
(.csv.splayed {compress: true} names types "hits25.csv" "hits")
(exit 0)
RFL
    "$BIN" load25.rfl
fi

if pgrep -f "rayforce .* -p $PORT" >/dev/null 2>&1; then
    echo "a rayforce server is already listening on $PORT; set RAYFORCE_PORT" >&2
    exit 1
fi

rm -f server.ready "$WORK/time.txt" "$WORK/ms.txt"
if /usr/bin/time -l true >/dev/null 2>&1; then
    TIME_ARGS=(-l -o "$WORK/time.txt")
else
    TIME_ARGS=(-v -o "$WORK/time.txt")
fi
RAYFORCE_PORT="$PORT" RAYFORCE_REQUIRE_TABLE=1 \
    /usr/bin/time "${TIME_ARGS[@]}" "$BIN" -c "$CORES" -p "$PORT" \
    "$HERE/rayforce_server.rfl" > server.log 2>&1 &
SERVER_PID=$!
cleanup() {
    local child
    child="$(pgrep -P "$SERVER_PID" 2>/dev/null || true)"
    if [[ -n "$child" ]]; then
        kill $child 2>/dev/null || true
    else
        kill "$SERVER_PID" 2>/dev/null || true
    fi
    wait "$SERVER_PID" 2>/dev/null || true
}
trap cleanup EXIT
for _ in $(seq 1 600); do
    [[ -f server.ready ]] && break
    sleep 0.5
done
if [[ ! -f server.ready ]]; then
    echo "rayforce server did not become ready" >&2
    cat server.log >&2 || true
    exit 1
fi

: > times.tsv
for r in $(seq 1 "$REPEAT"); do
    n=0
    while IFS= read -r q; do
        [[ -z "$q" || "$q" == \;* ]] && continue
        n=$((n + 1))
        printf '%s\n' "$q" > query.rfl.in
        rm -f "$WORK/ms.txt"
        RAYFORCE_PORT="$PORT" RAYFORCE_QUERY="$WORK/query.rfl.in" \
            RAYFORCE_MS="$WORK/ms.txt" \
            "$BIN" "$HERE/rayforce_query.rfl" >/dev/null
        printf '%s\t%s\t%s\n' "$r" "$n" "$(cat "$WORK/ms.txt")" >> times.tsv
    done < "$HERE/rayforce_queries.rfl"
done

cleanup
trap - EXIT

awk -F'\t' '
    {
        if (!($2 in best) || $3 < best[$2]) best[$2] = $3
    }
    END {
        total = 0
        for (q in best) {
            total += best[q]
            printf "q%d\t%.3f ms\n", q, best[q]
        }
        printf "# total %.1f ms\n", total
    }
' times.tsv

if grep -q 'maximum resident set size' "$WORK/time.txt"; then
    RSS=$(awk '/maximum resident set size/ { print $1 }' "$WORK/time.txt")
else
    RSS=$(awk '/Maximum resident set size/ { print $6 * 1024 }' "$WORK/time.txt")
fi
DISK=$(python3 - "$WORK/hits" <<'PY'
import os
import sys

print(sum(os.path.getsize(os.path.join(root, name))
          for root, _, names in os.walk(sys.argv[1]) for name in names))
PY
)
printf '# cores %s\n# peak %s B\n# disk %s B\n' "$CORES" "$RSS" "$DISK"
