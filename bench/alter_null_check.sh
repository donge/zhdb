#!/bin/sh
# Regression: ALTER TABLE ... ADD COLUMN on a columnar table must
#   * keep the existing rows (COUNT(*) unchanged),
#   * expose the new column as NULL (COUNT(new_col) == 0).
# Usage: bench/alter_null_check.sh <port> <db.zdb>
set -eu
PORT=${1:-5460}
DB=${2:?usage: alter_null_check.sh <port> <db.zdb>}
BIN=${BIN:-$(cd "$(dirname "$0")/.." && pwd)/zig-out/bin/zhdb}
PSQL="psql -h 127.0.0.1 -p $PORT -U postgres -d postgres -tA"

pkill -f "zhdb.*serve" 2>/dev/null || true
sleep 1
env ZHDB_SMP_ENGINE=1 "$BIN" serve --port="$PORT" --db="$DB" > /tmp/alter_null_serve.log 2>&1 &
for _ in $(seq 1 240); do grep -q listening /tmp/alter_null_serve.log && break; sleep 1; done

before=$($PSQL -c "SELECT COUNT(*) FROM hits;" | head -1)
$PSQL -c "ALTER TABLE hits ADD COLUMN zz int;" >/dev/null
after=$($PSQL -c "SELECT COUNT(*) FROM hits;" | head -1)
nonnull=$($PSQL -c "SELECT COUNT(zz) FROM hits;" | head -1)
pkill -f "zhdb.*serve" 2>/dev/null || true

echo "rows_before=$before rows_after=$after count_zz=$nonnull"
status=PASS
[ "$before" = "$after" ] || { echo "FAIL: ADD COLUMN changed the row count"; status=FAIL; }
[ "$nonnull" = "0" ] || { echo "FAIL: new column should be all NULL (COUNT(zz)=$nonnull)"; status=FAIL; }
echo "[$status]"
[ "$status" = PASS ]
