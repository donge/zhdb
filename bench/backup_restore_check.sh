#!/bin/sh
# Logical backup/restore acceptance:
#   COPY <t> TO STDOUT  ->  COPY <t2> FROM STDIN  must reproduce the rows.
set -eu
PORT=${1:-5490}
BIN=${BIN:-$(cd "$(dirname "$0")/.." && pwd)/zig-out/bin/zhdb}
PSQL="psql -h 127.0.0.1 -p $PORT -U postgres -d postgres"
pkill -f "zhdb.*serve" 2>/dev/null || true; sleep 1
env ZHDB_SMP_ENGINE=1 "$BIN" serve --port="$PORT" > /tmp/bk_serve.log 2>&1 &
for _ in $(seq 1 240); do grep -q listening /tmp/bk_serve.log && break; sleep 1; done

$PSQL -tA -c "CREATE TABLE v(a int);" >/dev/null
$PSQL -tA -c "INSERT INTO v VALUES (1),(2),(3);" >/dev/null
set +e
$PSQL -c "COPY v TO STDOUT" > /tmp/bk.tsv 2>/tmp/bk_export.err
erc=$?
set -e
echo "export_rc=$erc export_bytes=$(wc -c < /tmp/bk.tsv | tr -d ' ')"
$PSQL -tA -c "CREATE TABLE v2(a int);" >/dev/null
set +e
$PSQL -c "COPY v2 FROM STDIN" < /tmp/bk.tsv > /tmp/bk_restore.out 2>/tmp/bk_restore.err
rrc=$?
set -e
echo "restore_rc=$rrc"
$PSQL -tA -c "SELECT a FROM v ORDER BY a;" > /tmp/bk_src.txt
$PSQL -tA -c "SELECT a FROM v2 ORDER BY a;" > /tmp/bk_dst.txt
d=$(diff /tmp/bk_src.txt /tmp/bk_dst.txt | wc -l | tr -d ' ')
echo "src_rows=$(wc -l < /tmp/bk_src.txt | tr -d ' ') dst_rows=$(wc -l < /tmp/bk_dst.txt | tr -d ' ') diff=$d"
pkill -f "zhdb.*serve" 2>/dev/null || true
st=PASS
[ "$erc" = "0" ] && [ "$rrc" = "0" ] && [ "$d" = "0" ] || { echo "FAIL"; st=FAIL; }
echo "[$st]"
[ "$st" = PASS ]
