#!/bin/bash
# ClickBench driver for zhdb.
#
# The shared driver (../lib/benchmark-common.sh) installs the system, downloads
# the official dataset, runs ./load once, then executes every query three times
# with a stop/drop_caches/start cold cycle before the first try.
export BENCH_DOWNLOAD_SCRIPT="${BENCH_DOWNLOAD_SCRIPT-download-hits-tsv}"
# zhdb keeps a durable snapshot and serves the PostgreSQL protocol on localhost.
export BENCH_RESTARTABLE=yes
export BENCH_DURABLE=yes
# Opening the 100M snapshot takes tens of seconds on a cold page cache.
export BENCH_CHECK_TIMEOUT="${BENCH_CHECK_TIMEOUT:-1800}"
# Never let one pathological query consume the whole machine budget. A capped
# query is recorded as null by the driver, which is the documented behaviour
# for queries a system cannot finish.
export BENCH_QUERY_TIMEOUT="${BENCH_QUERY_TIMEOUT:-1800}"
exec ../lib/benchmark-common.sh
