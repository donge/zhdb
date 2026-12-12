#!/bin/sh
# Basic PG feature probe: runs bench/pg_feature_probe.sql and prints which
# probes returned an error (expected constraint errors included).
set -eu
PORT=${1:-5520}
BIN=${BIN:-$(cd "$(dirname "$0")/.." && pwd)/zig-out/bin/zhdb}
pkill -f "zhdb.*serve" 2>/dev/null || true; sleep 1
env ZHDB_SMP_ENGINE=1 "$BIN" serve --port="$PORT" > /tmp/probe_serve.log 2>&1 &
for _ in $(seq 1 240); do grep -q listening /tmp/probe_serve.log && break; sleep 1; done
psql -h 127.0.0.1 -p "$PORT" -U postgres -d postgres -tA \
  -f "$(dirname "$0")/pg_feature_probe.sql" > /tmp/probe.out 2>&1 || true
pkill -f "zhdb.*serve" 2>/dev/null || true
echo "probes=$(grep -c '^M' /tmp/probe.out) errors=$(grep -c 'ERROR' /tmp/probe.out)"
awk '/^M[0-9]/{m=$0} /ERROR/{print m" :: "$0}' /tmp/probe.out
