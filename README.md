# zhdb

[Website](https://donge.github.io/zhdb/) · [简体中文](README.zh-CN.md) · [Releases](https://github.com/donge/zhdb/releases) · [Developer guide](docs/guide.md)

**zhdb is a single-node analytical SQL database written in Zig.** It stores data in compressed columns and runs queries from the command line or through PostgreSQL clients such as `psql`.

## Try it

Use Zig 0.17.0. On Ubuntu, install `build-essential libicu-dev libzstd-dev`. On macOS, install Xcode Command Line Tools and run `brew install zstd`.

```sh
git clone --recurse-submodules https://github.com/donge/zhdb.git
cd zhdb
zig build --release=fast
./zig-out/bin/zhdb query 'SELECT 6 * 7 AS answer'
# 42
```

For the PostgreSQL interface, run `./zig-out/bin/zhdb serve --port=5432` on an isolated development machine. The server listens on all interfaces and defaults to trust authentication. Check [compatibility limits](docs/pg-compatibility-gap-and-todo.md) before migrating an application.

For substring filters, zhdb can build an in-memory n-gram index over cached text. It skips blocks that cannot contain the pattern and checks candidate strings against the original predicate.

## ClickBench

**1.948 seconds** for 43 hot queries on 99,997,497 rows and 105 columns. Measured on AWS c8g.4xlarge with the result cache disabled. All 43 outputs matched DuckDB, including ties.

The total takes the faster of runs two and three for each query. First runs totaled 186.93 seconds before startup. These measurements apply to [3686028](https://github.com/donge/zhdb/tree/36860285d7e36c970aed99b62e63cb90a289e87c).

[Raw results](clickbench/zhdb/results/20261231/c8g.4xlarge.json) · [Reproduce](clickbench/zhdb/README.md) · [ClickBench submission](https://github.com/ClickHouse/ClickBench/pull/4660)

[AGPL-3.0](LICENSE) · [Notices](NOTICE)
