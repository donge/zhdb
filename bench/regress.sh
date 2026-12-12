#!/bin/sh
# pg_regress-style gate: run bench/regress/<name>.sql on a fresh server and
# diff against bench/regress/<name>.out. `--update` rewrites expectations.
set -eu
NAME=${1:?usage: regress.sh <name> [--update]}
PORT=${PORT:-5491}
BIN=${BIN:-$(cd "$(dirname "$0")/.." && pwd)/zig-out/bin/zhdb}
SQL="$(cd "$(dirname "$0")" && pwd)/regress/$NAME.sql"
EXP="$(cd "$(dirname "$0")" && pwd)/regress/$NAME.out"
pkill -f "zhdb.*serve" 2>/dev/null || true; sleep 1
env ZHDB_SMP_ENGINE=1 "$BIN" serve --port="$PORT" > /tmp/regress_serve.log 2>&1 &
for _ in $(seq 1 240); do grep -q listening /tmp/regress_serve.log && break; sleep 1; done
psql -h 127.0.0.1 -p "$PORT" -U postgres -d postgres -tA -f "$SQL" > /tmp/regress_actual.out 2>&1 || true
pkill -f "zhdb.*serve" 2>/dev/null || true
if [ "${2:-}" = "--update" ]; then
  cp /tmp/regress_actual.out "$EXP"; echo "[UPDATED] $EXP"; exit 0
fi
if diff -u "$EXP" /tmp/regress_actual.out; then echo "[PASS] $NAME"; else echo "[FAIL] $NAME"; exit 1; fi
