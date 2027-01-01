# zhdb

[项目主页](https://donge.github.io/zhdb/#zh) · [English](README.md) · [版本下载](https://github.com/donge/zhdb/releases) · [开发指南](docs/guide.zh-CN.md)

**zhdb 是用 Zig 编写的单机分析型 SQL 数据库。** 数据按列压缩存储。你可以直接用命令行查询，也可以用 `psql` 等 PostgreSQL 客户端连接。

## 运行第一条查询

使用 Zig 0.17.0。Ubuntu 需要安装 `build-essential libicu-dev libzstd-dev`。macOS 需要安装 Xcode 命令行工具并运行 `brew install zstd`。

```sh
git clone --recurse-submodules https://github.com/donge/zhdb.git
cd zhdb
zig build --release=fast
./zig-out/bin/zhdb query 'SELECT 6 * 7 AS answer'
# 42
```

在隔离的开发环境中运行 `./zig-out/bin/zhdb serve --port=5432` 可启动 PostgreSQL 协议服务。默认监听所有网络接口并信任连接。迁移应用前请先查看[兼容性限制](docs/pg-compatibility-gap-and-todo.md)。

对包含子串的过滤，zhdb 可在缓存的文本上构建内存 n-gram 索引，跳过不可能匹配的数据块，再用原谓词检查候选字符串。

## ClickBench 实测

在 AWS c8g.4xlarge 上，关闭结果缓存，扫描 99,997,497 行、105 列的数据集，**43 条查询热跑合计 1.948 秒**。全部查询与 DuckDB 核验一致，包含并列结果。

每条查询取第二、三遍耗时的较小值再求和。首遍合计 186.93 秒，另计服务启动时间。以上结果对应[实测版本 3686028](https://github.com/donge/zhdb/tree/36860285d7e36c970aed99b62e63cb90a289e87c)。

[原始数据](clickbench/zhdb/results/20261231/c8g.4xlarge.json) · [复现步骤](clickbench/zhdb/README.md) · [ClickBench 提交记录](https://github.com/ClickHouse/ClickBench/pull/4660)

[AGPL-3.0](LICENSE) · [版权声明](NOTICE)
