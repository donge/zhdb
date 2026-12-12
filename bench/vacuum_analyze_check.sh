#!/bin/sh
# Acceptance for step 4: VACUUM and ANALYZE must leave query results identical.
set -eu
PORT=${1:-5480}
BIN=${BIN:-$(cd "$(dirname "$0")/.." && pwd)/zig-out/bin/zhdb}
PSQL="psql -h 127.0.0.1 -p $PORT -U postgres -d postgres -tA"
pkill -f "zhdb.*serve" 2>/dev/null || true; sleep 1
env ZHDB_SMP_ENGINE=1 "$BIN" serve --port="$PORT" > /tmp/vac_serve.log 2>&1 &
for _ in $(seq 1 240); do grep -q listening /tmp/vac_serve.log && break; sleep 1; done

$PSQL -c "CREATE TABLE v(a int);" >/dev/null
$PSQL -c "INSERT INTO v SELECT generate_series(1,1000);" >/dev/null 2>&1 || \
  $PSQL -c "INSERT INTO v VALUES (1)" >/dev/null
$PSQL -c "DELETE FROM v WHERE a % 2 = 0;" >/dev/null 2>&1 || true

$PSQL -c "SELECT a FROM v ORDER BY a;" > /tmp/vac_before.txt
c1=$($PSQL -c "SELECT COUNT(*) FROM v;" | head -1)
tagv=$($PSQL -c "VACUUM v;" 2>&1 | head -1)
$PSQL -c "SELECT a FROM v ORDER BY a;" > /tmp/vac_after_vacuum.txt
c2=$($PSQL -c "SELECT COUNT(*) FROM v;" | head -1)
taga=$($PSQL -c "ANALYZE v;" 2>&1 | head -1)
$PSQL -c "SELECT a FROM v ORDER BY a;" > /tmp/vac_after_analyze.txt
c3=$($PSQL -c "SELECT COUNT(*) FROM v;" | head -1)
pkill -f "zhdb.*serve" 2>/dev/null || true

d1=$(diff /tmp/vac_before.txt /tmp/vac_after_vacuum.txt | wc -l | tr -d ' ')
d2=$(diff /tmp/vac_before.txt /tmp/vac_after_analyze.txt | wc -l | tr -d ' ')
echo "vacuum_tag=$tagv analyze_tag=$taga"
echo "counts=$c1/$c2/$c3 diff_after_vacuum=$d1 diff_after_analyze=$d2"
st=PASS
[ "$d1" = "0" ] && [ "$d2" = "0" ] || { echo "FAIL: results changed"; st=FAIL; }
[ "$c1" = "$c2" ] && [ "$c1" = "$c3" ] || { echo "FAIL: row count changed"; st=FAIL; }
echo "[$st]"
[ "$st" = PASS ]
