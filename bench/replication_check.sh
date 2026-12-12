#!/bin/sh
# Start a primary (with WAL) and a replica (same WAL, polling), then verify
# that inserts on the primary become visible on the replica.
set -eu
BIN=${BIN:-$(cd "$(dirname "$0")/.." && pwd)/zig-out/bin/zhdb}
WAL=${WAL:-/tmp/zhdb_repl.wal}
pkill -f "zhdb.*serve" 2>/dev/null || true; sleep 1
rm -f "$WAL"
env ZHDB_SMP_ENGINE=1 "$BIN" serve --port=5510 --wal="$WAL" > /tmp/repl_p.log 2>&1 &
env ZHDB_SMP_ENGINE=1 ZHDB_REPLICA_WAL="$WAL" "$BIN" serve --port=5511 > /tmp/repl_r.log 2>&1 &
sleep 3
python3 "$(dirname "$0")/replication_check.py" 5510 5511
rc=$?
pkill -f "zhdb.*serve" 2>/dev/null || true
exit $rc
