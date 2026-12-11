const std = @import("std");
extern "c" fn malloc_trim(pad: usize) c_int;
const builtin = @import("builtin");
extern "c" fn malloc_zone_pressure_relief(zone: ?*anyopaque, goal: usize) usize;
const sql = @import("sql.zig");
const engine_mod = @import("engine.zig");
const columnar_mod = @import("columnar.zig");
const pg = @import("pg.zig");
const jit = @import("jit");
const columnar = @import("columnar.zig");
const storage = @import("storage.zig");
const tls_mod = @import("tls");
const lockmgr = @import("lockmgr");
const mutex_alloc = @import("mutex_alloc");
const text_mod = @import("text");
const datetime = @import("datetime");
const mmap_alloc = @import("mmap_alloc");
const Value = @import("value").Value;
const usage =
    \\zhdb - a PostgreSQL-wire-compatible SQL engine written in Zig 0.17
    \\
    \\Usage:
    \\  zhdb serve [--port=5432]
    \\  zhdb run <file.sql> [--json]
    \\  zhdb query "<sql>"
    \\  zhdb load <file.tsv>        # first line: #schema: name:type<TAB>...
    \\  zhdb bench <queries.txt> [--repeat=N]
    \\  zhdb stat <db.zdb>          # catalog + block index + compression ratio
    \\  zhdb lookup --db=<db.zdb> --column=<name> --value=<int> [--hi=<int>] [--index=<idx>] [--cache=<pages>]\n    \\  zhdb index  --db=<db.zdb> --column=<name> --out=<idx>   # sorted key index\n    \\  zhdb scan --db=<db.zdb> --column=<name> --agg=count|sum|min|max [--filter-col= --filter-op= --filter-value=]
    \\  zhdb jitbench --load=<tsv>   # JIT vs Zig kernel comparison
    \\  zhdb version
    \\
;
pub fn main(init: std.process.Init) !void {
    const gpa: std.mem.Allocator = if (std.c.getenv("ZHDB_LIBC_ALLOC") != null) std.heap.c_allocator else std.heap.smp_allocator;
    const io = init.io;
    const safe = mutex_alloc.MutexAlloc.init(io, gpa);
    const engine_gpa = safe.allocator();
    const stdout = std.Io.File.stdout();
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, gpa);
    defer args.deinit();
    _ = args.next();
    const cmd = args.next() orelse {
        try stdout.writeStreamingAll(io, usage);
        return;
    };
    var load_mm: ?*mmap_alloc.MmapAlloc = null;
    defer if (load_mm) |m| m.deinit();
    var serve_mm: ?*mmap_alloc.MmapAlloc = null;
    defer if (serve_mm) |m| m.deinit();
    var engine = engine_mod.Engine.init(if (std.c.getenv("ZHDB_SMP_ENGINE") != null) gpa else engine_gpa);
    engine.io = io;
    defer {
        ltrace(io, "engine-deinit-start");
        engine.deinit();
        ltrace(io, "engine-deinit-done");
    }
    if (std.mem.eql(u8, cmd, "serve")) {
        var port: u16 = 5432;
        var load_path: ?[]const u8 = null;
        var db_path: ?[]const u8 = null;
        var wal_path: ?[]const u8 = null;
        var password: ?[]const u8 = null;
        var mem_budget: u64 = std.math.maxInt(u64);
        var use_tls = false;
        var use_scram = false;
        var writeback = false;
        var gc_ms: u64 = 0;
        while (args.next()) |a| {
            if (std.mem.startsWith(u8, a, "--port=")) port = std.fmt.parseInt(u16, a["--port=".len..], 10) catch 5432;
            if (std.mem.startsWith(u8, a, "--load=")) load_path = a["--load=".len..];
            if (std.mem.startsWith(u8, a, "--db=")) db_path = a["--db=".len..];
            if (std.mem.startsWith(u8, a, "--wal=")) wal_path = a["--wal=".len..];
            if (std.mem.startsWith(u8, a, "--password=")) password = a["--password=".len..];
            if (std.mem.startsWith(u8, a, "--mem-budget=")) mem_budget = text_mod.parseSize(a["--mem-budget=".len..]) catch std.math.maxInt(u64);
            if (std.mem.eql(u8, a, "--tls")) use_tls = true;
            if (std.mem.eql(u8, a, "--scram-sha-256")) use_scram = true;
            if (std.mem.eql(u8, a, "--writeback")) writeback = true;
            if (std.mem.startsWith(u8, a, "--gc-ms=")) gc_ms = std.fmt.parseInt(u64, a["--gc-ms=".len..], 10) catch 0;
        }
        var lazy: ?storage.Db = null;
        var guard_obj: PageGuard = undefined;
        var guard_thread: ?std.Thread = null;
        var guard_stop = std.atomic.Value(bool).init(false);
        defer {
            guard_stop.store(true, .release);
            if (guard_thread) |th| th.join();
        }
        if (db_path) |dp| {
            const f0 = try std.Io.Dir.cwd().openFile(io, dp, .{});
            const fsize = (try f0.stat(io)).size;
            f0.close(io);
            if (std.c.getenv("ZHDB_MMAP_SERVE") != null) {
                const sz_text = std.mem.span(std.c.getenv("ZHDB_MMAP_SERVE").?);
                const sz = text_mod.parseSize(sz_text) catch (64 << 30);
                const mp = try std.fmt.allocPrint(gpa, "{s}.serve-mmap", .{dp});
                serve_mm = try mmap_alloc.MmapAlloc.init(io, mp, sz);
                std.debug.print("[serve] mmap-backed table {d} MB at {s}", .{ sz / (1024 * 1024), mp });
                {
                    const lim_mb: usize = blk: {
                        const v = std.c.getenv("ZHDB_PAGE_GUARD_MB") orelse break :blk 0;
                        break :blk std.fmt.parseInt(usize, std.mem.span(v), 10) catch 0;
                    };
                    if (lim_mb > 0) {
                        guard_obj = .{ .io = io, .map = serve_mm.?.map, .limit = lim_mb << 20, .stop = &guard_stop };
                        guard_thread = std.Thread.spawn(.{ .stack_size = 1 << 20 }, PageGuard.run, .{&guard_obj}) catch null;
                    }
                }
                const serve_drop = blk: {
                    const v = std.c.getenv("ZHDB_SERVE_DROP") orelse break :blk true;
                    const sv = std.mem.span(v);
                    break :blk !(sv.len == 1 and sv[0] == '0');
                };
                try loadSnapshot(&engine, io, serve_mm.?.allocator(), dp, if (serve_drop) serve_mm else null);
                if (std.c.getenv("ZHDB_PROF") != null) {
                    if (engine.columnarTable("hits")) |t| {
                        var data_b: usize = 0;
                        var enc_b: usize = 0;
                        var dict_b: usize = 0;
                        var ids_b: usize = 0;
                        for (t.data) |d| switch (d) {
                            .ints => data_b += t.nrows * 8,
                            .ints8 => data_b += t.nrows,
                            .ints16 => data_b += t.nrows * 2,
                            .ints32 => data_b += t.nrows * 4,
                            .floats => data_b += t.nrows * 8,
                            .strs => |sd| {
                                dict_b += sd.bytes.len;
                                data_b += sd.offsets.len * 4;
                                ids_b += sd.dict_ids.len * 4;
                            },
                        };
                        for (t.enc) |oe| if (oe) |e| {
                            enc_b += e.ids.len * 4 + e.first.len * 4 + e.counts.len * 4 + e.rank.len * 4 + e.byrank.len * 4;
                        };
                        std.debug.print("[mem] 100m data={d} MB dict_raw={d} MB ids={d} MB enc={d} MB total={d} MB arena_used={d} MB arena_req={d} MB", .{ data_b >> 20, dict_b >> 20, ids_b >> 20, enc_b >> 20, (data_b + dict_b + ids_b + enc_b) >> 20, serve_mm.?.used >> 20, t.arena.req >> 20 });
                    }
                }
                guard_stop.store(true, .release);
                if (guard_thread) |th| {
                    th.join();
                    guard_thread = null;
                }
            } else if (fsize > mem_budget) {
                const f1 = try std.Io.Dir.cwd().openFile(io, dp, .{});
                lazy = try storage.Db.open(gpa, io, f1, fsize, 64);
                std.debug.print("[plan] lazy mode: {s} is {d} MB > budget {d} MB -> streaming aggregates\n", .{
                    dp,
                    fsize / (1024 * 1024),
                    mem_budget / (1024 * 1024),
                });
            } else {
                try loadSnapshot(&engine, io, gpa, dp, null);
            }
        } else if (load_path) |lp| try loadFile(&engine, io, gpa, lp);
        if (wal_path) |wp| {
            engine.openWal(wp);
            const n = try engine.replayWal(io, gpa);
            std.debug.print("wal replayed: {d} statements from {s}\n", .{ n, wp });
        }
        var server = pg.Server{
            .engine = &engine,
            .password = password,
            .lazy_db = if (lazy) |*l| l else null,
            .tls = use_tls,
            .scram = use_scram,
            .db_path = db_path,
            .writeback = writeback,
            .gc_interval_ms = gc_ms,
            .page_map = if (serve_mm) |m| m.map else null,
        };
        engine.background_gc = gc_ms > 0;
        try pg.serve(&server, io, port);
    } else if (std.mem.eql(u8, cmd, "run")) {
        const path = args.next() orelse {
            try stdout.writeStreamingAll(io, usage);
            return;
        };
        var force_json = false;
        while (args.next()) |a| {
            if (std.mem.eql(u8, a, "--json")) force_json = true;
        }
        const src = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 * 1024 * 1024));
        defer gpa.free(src);
        var out = std.ArrayList(u8).empty;
        defer out.deinit(gpa);
        const had_error = try runScript(&engine, io, gpa, src, force_json, &out);
        try stdout.writeStreamingAll(io, out.items);
        if (had_error) std.process.exit(1);
    } else if (std.mem.eql(u8, cmd, "query")) {
        const q = args.next() orelse {
            try stdout.writeStreamingAll(io, usage);
            return;
        };
        var out = std.ArrayList(u8).empty;
        defer out.deinit(gpa);
        const had_error = try runScript(&engine, io, gpa, q, false, &out);
        try stdout.writeStreamingAll(io, out.items);
        if (had_error) std.process.exit(1);
    } else if (std.mem.eql(u8, cmd, "load")) {
        const path = args.next() orelse {
            try stdout.writeStreamingAll(io, usage);
            return;
        };
        try loadFile(&engine, io, gpa, path);
    } else if (std.mem.eql(u8, cmd, "resave")) {
        const src = args.next() orelse {
            try stdout.writeStreamingAll(io, usage);
            return;
        };
        const dst = args.next() orelse {
            try stdout.writeStreamingAll(io, usage);
            return;
        };
        try loadSnapshot(&engine, io, gpa, src, null);
        const rt = engine.columnarTable("hits") orelse return error.TableNotFound;
        var rbuf = std.ArrayList(u8).empty;
        defer rbuf.deinit(gpa);
        const rt0 = std.Io.Clock.now(.awake, io).nanoseconds;
        try rt.save(gpa, &rbuf);
        const rt1 = std.Io.Clock.now(.awake, io).nanoseconds;
        try writeFileChunked(io, dst, rbuf.items);
        std.debug.print("resaved {s} -> {s}: {d} bytes, encode {d:.3} s\n", .{ src, dst, rbuf.items.len, @as(f64, @floatFromInt(rt1 - rt0)) / 1e9 });
    } else if (std.mem.eql(u8, cmd, "copy")) {
        const src = args.next() orelse {
            try stdout.writeStreamingAll(io, usage);
            return;
        };
        const dst = args.next() orelse {
            try stdout.writeStreamingAll(io, usage);
            return;
        };
        if (std.c.getenv("ZHDB_FUSED_LOAD") != null) {
            try loadFileFusedToSnapshot(io, gpa, src, dst);
            return;
        }
        var load_gpa = gpa;
        if (std.c.getenv("ZHDB_MMAP_LOAD")) |size_text| {
            const dir = std.fs.path.dirname(dst) orelse ".";
            const stamp = std.Io.Clock.now(.awake, io).nanoseconds;
            const tmp_path = try std.fmt.allocPrint(gpa, "{s}/.zhdb-load-{d}.mmap", .{ dir, stamp });
            const mmap_size = text_mod.parseSize(std.mem.span(size_text)) catch (64 << 30);
            load_mm = try mmap_alloc.MmapAlloc.init(io, tmp_path, mmap_size);
            load_gpa = load_mm.?.allocator();
        }
        if (std.c.getenv("ZHDB_COL_LOAD") != null) {
            try loadFileColumnar(&engine, io, load_gpa, src);
        } else {
            try loadFile(&engine, io, gpa, src);
        }
        if (std.c.getenv("ZHDB_SKIP_SAVE") == null) try saveSnapshot(&engine, io, gpa, "hits", dst);
    } else if (std.mem.eql(u8, cmd, "radixbench")) {
        var db_path: ?[]const u8 = null;
        while (args.next()) |a| {
            if (std.mem.startsWith(u8, a, "--db=")) db_path = a["--db=".len..];
        }
        const path = db_path orelse return error.MissingDb;
        var eng = engine_mod.Engine.init(engine_gpa);
        eng.io = io;
        defer eng.deinit();
        try loadSnapshot(&eng, io, gpa, path, null);
        const t = eng.columnarTable("hits") orelse return error.TableNotFound;
        const ci = t.find("WatchID") orelse return error.UnknownColumn;
        const n = t.nrows;
        const keys = try gpa.alloc(u64, n);
        defer gpa.free(keys);
        for (0..n) |i| {
            var v = t.data[ci].intAt(i);
            v ^= v >> 33;
            v *%= @as(i64, @bitCast(@as(u64, 0xff51afd7ed558ccd)));
            v ^= v >> 33;
            keys[i] = @bitCast(v);
        }
        const t0 = std.Io.Clock.now(.awake, io).nanoseconds;
        try columnar_mod.radixSortU64Parallel(gpa, keys, 8);
        const ms = @as(f64, @floatFromInt(std.Io.Clock.now(.awake, io).nanoseconds - t0)) / 1e6;
        var sorted = true;
        for (1..n) |i| if (keys[i] < keys[i - 1]) {
            sorted = false;
        };
        std.debug.print("radixbench: n={d} ms={d:.1} sorted={}\n", .{ n, ms, sorted });
    } else if (std.mem.eql(u8, cmd, "partload")) {
        const src = args.next() orelse {
            try stdout.writeStreamingAll(io, usage);
            return;
        };
        const outdir = args.next() orelse {
            try stdout.writeStreamingAll(io, usage);
            return;
        };
        var rows_per: usize = 1_000_000;
        var jobs: usize = @min(@max(std.Thread.getCpuCount() catch 4, 1), 16);
        while (args.next()) |a| {
            if (std.mem.startsWith(u8, a, "--rows=")) rows_per = std.fmt.parseInt(usize, a["--rows=".len..], 10) catch rows_per;
            if (std.mem.startsWith(u8, a, "--jobs=")) jobs = std.fmt.parseInt(usize, a["--jobs=".len..], 10) catch jobs;
        }
        if (rows_per == 0) rows_per = 1_000_000;
        try partLoad(io, gpa, src, outdir, rows_per, @max(jobs, 1), false, false, null);
    } else if (std.mem.eql(u8, cmd, "partloadraw")) {
        const src = args.next() orelse {
            try stdout.writeStreamingAll(io, usage);
            return;
        };
        const outdir = args.next() orelse {
            try stdout.writeStreamingAll(io, usage);
            return;
        };
        var rows_per: usize = 1_000_000;
        var jobs: usize = @min(@max(std.Thread.getCpuCount() catch 4, 1), 16);
        var schema_path: ?[]const u8 = null;
        while (args.next()) |a| {
            if (std.mem.startsWith(u8, a, "--rows=")) rows_per = std.fmt.parseInt(usize, a["--rows=".len..], 10) catch rows_per;
            if (std.mem.startsWith(u8, a, "--jobs=")) jobs = std.fmt.parseInt(usize, a["--jobs=".len..], 10) catch jobs;
            if (std.mem.startsWith(u8, a, "--schema=")) schema_path = a["--schema=".len..];
        }
        if (rows_per == 0) rows_per = 1_000_000;
        std.Io.Dir.cwd().createDirPath(io, outdir) catch {};
        try partLoad(io, gpa, src, outdir, rows_per, @max(jobs, 1), true, true, schema_path);
    } else if (std.mem.eql(u8, cmd, "partquery")) {
        const parts_dir = args.next() orelse {
            try stdout.writeStreamingAll(io, usage);
            return;
        };
        const query_text = args.next() orelse {
            try stdout.writeStreamingAll(io, usage);
            return;
        };
        var jobs: usize = @min(@max(std.Thread.getCpuCount() catch 4, 1), 16);
        while (args.next()) |a| {
            if (std.mem.startsWith(u8, a, "--jobs=")) jobs = std.fmt.parseInt(usize, a["--jobs=".len..], 10) catch jobs;
        }
        try partQuery(io, gpa, parts_dir, query_text, @max(jobs, 1));
    } else if (std.mem.eql(u8, cmd, "partraw")) {
        const zdb_dir = args.next() orelse {
            try stdout.writeStreamingAll(io, usage);
            return;
        };
        const raw_dir = args.next() orelse {
            try stdout.writeStreamingAll(io, usage);
            return;
        };
        try partRaw(io, gpa, zdb_dir, raw_dir);
    } else if (std.mem.eql(u8, cmd, "partglobal")) {
        const raw_dir = args.next() orelse {
            try stdout.writeStreamingAll(io, usage);
            return;
        };
        const out_dir = args.next() orelse {
            try stdout.writeStreamingAll(io, usage);
            return;
        };
        try partGlobal(io, gpa, raw_dir, out_dir);
    } else if (std.mem.eql(u8, cmd, "benchglobal")) {
        const gdir = args.next() orelse {
            try stdout.writeStreamingAll(io, usage);
            return;
        };
        const queries_path = args.next() orelse {
            try stdout.writeStreamingAll(io, usage);
            return;
        };
        var repeat: usize = 1;
        while (args.next()) |a| {
            if (std.mem.startsWith(u8, a, "--repeat=")) repeat = std.fmt.parseInt(usize, a["--repeat=".len..], 10) catch repeat;
        }
        try benchGlobal(io, gpa, gdir, queries_path, @max(repeat, 1));
    } else if (std.mem.eql(u8, cmd, "partbenchraw")) {
        const raw_dir = args.next() orelse {
            try stdout.writeStreamingAll(io, usage);
            return;
        };
        const queries_path = args.next() orelse {
            try stdout.writeStreamingAll(io, usage);
            return;
        };
        var jobs: usize = @min(@max(std.Thread.getCpuCount() catch 4, 1), 16);
        var repeat: usize = 1;
        while (args.next()) |a| {
            if (std.mem.startsWith(u8, a, "--jobs=")) jobs = std.fmt.parseInt(usize, a["--jobs=".len..], 10) catch jobs;
            if (std.mem.startsWith(u8, a, "--repeat=")) repeat = std.fmt.parseInt(usize, a["--repeat=".len..], 10) catch repeat;
        }
        try partBenchRaw(io, gpa, raw_dir, queries_path, @max(repeat, 1), @max(jobs, 1));
    } else if (std.mem.eql(u8, cmd, "partbench")) {
        const parts_dir = args.next() orelse {
            try stdout.writeStreamingAll(io, usage);
            return;
        };
        const queries_path = args.next() orelse {
            try stdout.writeStreamingAll(io, usage);
            return;
        };
        var jobs: usize = @min(@max(std.Thread.getCpuCount() catch 4, 1), 16);
        var repeat: usize = 1;
        while (args.next()) |a| {
            if (std.mem.startsWith(u8, a, "--jobs=")) jobs = std.fmt.parseInt(usize, a["--jobs=".len..], 10) catch jobs;
            if (std.mem.startsWith(u8, a, "--repeat=")) repeat = std.fmt.parseInt(usize, a["--repeat=".len..], 10) catch repeat;
        }
        try partBench(io, gpa, parts_dir, queries_path, @max(repeat, 1), @max(jobs, 1));
    } else if (std.mem.eql(u8, cmd, "bench")) {
        var repeat: usize = 1;
        var load_path: ?[]const u8 = null;
        var db_path: ?[]const u8 = null;
        var mem_budget: u64 = std.math.maxInt(u64);
        var path: ?[]const u8 = null;
        while (args.next()) |a| {
            if (std.mem.startsWith(u8, a, "--repeat=")) {
                repeat = std.fmt.parseInt(usize, a["--repeat=".len..], 10) catch 1;
            } else if (std.mem.startsWith(u8, a, "--load=")) {
                load_path = a["--load=".len..];
            } else if (std.mem.startsWith(u8, a, "--db=")) {
                db_path = a["--db=".len..];
            } else if (std.mem.startsWith(u8, a, "--mem-budget=")) {
                mem_budget = text_mod.parseSize(a["--mem-budget=".len..]) catch std.math.maxInt(u64);
            } else {
                path = a;
            }
        }
        if (path == null) {
            try stdout.writeStreamingAll(io, usage);
            return;
        }
        if (db_path) |dp| {
            const f0 = try std.Io.Dir.cwd().openFile(io, dp, .{});
            const fsize = (try f0.stat(io)).size;
            f0.close(io);
            if (fsize > mem_budget) {
                const f1 = try std.Io.Dir.cwd().openFile(io, dp, .{});
                defer f1.close(io);
                var db = try storage.Db.open(gpa, io, f1, fsize, 64);
                defer db.deinit();
                std.debug.print("[plan] lazy bench: {d} MB > budget {d} MB\n", .{ fsize / (1024 * 1024), mem_budget / (1024 * 1024) });
                try benchFileLazy(&db, io, gpa, path.?, repeat);
                return;
            }
            if (std.c.getenv("ZHDB_PROJ") != null) {
                try benchProjected(&engine, io, gpa, dp, path.?, repeat);
                return;
            }
            try loadSnapshot(&engine, io, gpa, dp, null);
        } else if (load_path) |lp| {
            if (std.c.getenv("ZHDB_COL_LOAD") != null) {
                try loadFileColumnar(&engine, io, gpa, lp);
            } else {
                try loadFile(&engine, io, gpa, lp);
            }
            if (std.c.getenv("ZHDB_BENCH_DROP_ROWS") != null) engine.dropRowsForBench("hits");
        }
        ltrace(io, "bench-start");
        try benchFile(&engine, io, gpa, path.?, repeat);
        ltrace(io, "bench-done");
    } else if (std.mem.eql(u8, cmd, "stat")) {
        const path = args.next() orelse {
            try stdout.writeStreamingAll(io, usage);
            return;
        };
        const file = try std.Io.Dir.cwd().openFile(io, path, .{});
        defer file.close(io);
        const size = (try file.stat(io)).size;
        var db = try storage.Db.open(gpa, io, file, size, 8);
        defer db.deinit();
        var out = std.ArrayList(u8).empty;
        defer out.deinit(gpa);
        const head = try std.fmt.allocPrint(gpa, "zhdb db {s}: version {d}, {d} rows, {d} cols, {d} bytes\n", .{ path, db.version, db.nrows, db.cols.len, size });
        defer gpa.free(head);
        try out.appendSlice(gpa, head);
        for (db.cols, 0..) |c, ci| {
            var data_bytes: u64 = 0;
            for (c.blocks) |b| data_bytes += b.dlen;
            if (c.kind == .str) data_bytes += c.dict_clen;
            if (c.int_dict) |d| data_bytes += d.len * 8;
            const kind: []const u8 = switch (c.kind) {
                .int => "int",
                .float => "float",
                .str => "text",
            };
            const line = try std.fmt.allocPrint(gpa, "  {d:>2} {s:<20} {s:<6} blocks={d:<4} data={d:>10} ({d:.1}% of file)\n", .{
                ci,
                c.name,
                kind,
                c.blocks.len,
                data_bytes,
                @as(f64, @floatFromInt(data_bytes)) * 100.0 / @as(f64, @floatFromInt(size)),
            });
            defer gpa.free(line);
            try out.appendSlice(gpa, line);
        }
        try stdout.writeStreamingAll(io, out.items);
    } else if (std.mem.eql(u8, cmd, "index")) {
        var db_path: ?[]const u8 = null;
        var column: ?[]const u8 = null;
        var out_path: ?[]const u8 = null;
        var embed = false;
        while (args.next()) |a| {
            if (std.mem.startsWith(u8, a, "--db=")) db_path = a["--db=".len..];
            if (std.mem.startsWith(u8, a, "--column=")) column = a["--column=".len..];
            if (std.mem.startsWith(u8, a, "--out=")) out_path = a["--out=".len..];
            if (std.mem.eql(u8, a, "--embed")) embed = true;
        }
        const path = db_path orelse {
            try stdout.writeStreamingAll(io, usage);
            return;
        };
        const col = column orelse {
            try stdout.writeStreamingAll(io, usage);
            return;
        };
        const outp = out_path orelse {
            try stdout.writeStreamingAll(io, usage);
            return;
        };
        if (embed) {
            const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(4 * 1024 * 1024 * 1024));
            defer gpa.free(bytes);
            const t = if (comptime builtin.os.tag == .linux) try columnar_mod.Table.loadBytesDropping(gpa, bytes) else try columnar_mod.Table.loadBytes(gpa, bytes);
            defer t.destroy(gpa);
            const ci2 = t.find(col) orelse {
                try stdout.writeStreamingAll(io, "no such column\n");
                return;
            };
            const vals = switch (t.data[ci2]) {
                .ints => |v| v,
                else => {
                    try stdout.writeStreamingAll(io, "index: only int columns\n");
                    return;
                },
            };
            if (t.keyidx.len == 0) {
                t.keyidx = try t.arena.allocator().alloc(?*columnar_mod.KeyIndex, t.cols.len);
                @memset(t.keyidx, null);
            }
            const t0 = std.Io.Clock.now(.awake, io).nanoseconds;
            t.keyidx[ci2] = try columnar_mod.KeyIndex.build(t.arena.allocator(), vals, t.block_rows);
            const dt = @as(f64, @floatFromInt(std.Io.Clock.now(.awake, io).nanoseconds - t0)) / 1e6;
            var buf = std.ArrayList(u8).empty;
            defer buf.deinit(gpa);
            try t.save(gpa, &buf);
            const dst = out_path orelse path;
            const outf = try std.Io.Dir.cwd().createFile(io, dst, .{});
            defer outf.close(io);
            try outf.writeStreamingAll(io, buf.items);
            const line = try std.fmt.allocPrint(gpa, "embedded index {s}.{s}: keys={d} rows={d} bytes={d} build={d:.1} ms -> {s}\n", .{
                path, col, t.keyidx[ci2].?.keys.len, t.keyidx[ci2].?.rows.len, buf.items.len, dt, dst,
            });
            defer gpa.free(line);
            try stdout.writeStreamingAll(io, line);
            return;
        }
        const file = try std.Io.Dir.cwd().openFile(io, path, .{});
        defer file.close(io);
        const size = (try file.stat(io)).size;
        var db = try storage.Db.open(gpa, io, file, size, 64);
        defer db.deinit();
        const ci = db.findColumn(col) orelse {
            try stdout.writeStreamingAll(io, "no such column\n");
            return;
        };
        const t0 = std.Io.Clock.now(.awake, io).nanoseconds;
        var idx = try storage.Index.build(&db, ci, gpa);
        defer idx.deinit();
        const dt = @as(f64, @floatFromInt(std.Io.Clock.now(.awake, io).nanoseconds - t0)) / 1e6;
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(gpa);
        try idx.serialize(gpa, &buf);
        const out_file = try std.Io.Dir.cwd().createFile(io, outp, .{});
        defer out_file.close(io);
        try out_file.writeStreamingAll(io, buf.items);
        const line = try std.fmt.allocPrint(gpa, "index {s}.{s}: keys={d} rows={d} bytes={d} build={d:.1} ms -> {s}\n", .{
            path,
            col,
            idx.keys.len,
            idx.rows.len,
            buf.items.len,
            dt,
            outp,
        });
        defer gpa.free(line);
        try stdout.writeStreamingAll(io, line);
    } else if (std.mem.eql(u8, cmd, "lookup")) {
        var db_path: ?[]const u8 = null;
        var column: ?[]const u8 = null;
        var value: i64 = 0;
        var hi: ?i64 = null;
        var index_path: ?[]const u8 = null;
        var cache_pages: usize = 16;
        while (args.next()) |a| {
            if (std.mem.startsWith(u8, a, "--db=")) {
                db_path = a["--db=".len..];
            } else if (std.mem.startsWith(u8, a, "--column=")) {
                column = a["--column=".len..];
            } else if (std.mem.startsWith(u8, a, "--value=")) {
                value = std.fmt.parseInt(i64, a["--value=".len..], 10) catch 0;
            } else if (std.mem.startsWith(u8, a, "--hi=")) {
                hi = std.fmt.parseInt(i64, a["--hi=".len..], 10) catch null;
            } else if (std.mem.startsWith(u8, a, "--index=")) {
                index_path = a["--index=".len..];
            } else if (std.mem.startsWith(u8, a, "--cache=")) {
                cache_pages = std.fmt.parseInt(usize, a["--cache=".len..], 10) catch 16;
            }
        }
        const path = db_path orelse {
            try stdout.writeStreamingAll(io, usage);
            return;
        };
        const col = column orelse {
            try stdout.writeStreamingAll(io, usage);
            return;
        };
        const file = try std.Io.Dir.cwd().openFile(io, path, .{});
        defer file.close(io);
        const size = (try file.stat(io)).size;
        var db = try storage.Db.open(gpa, io, file, size, cache_pages);
        defer db.deinit();
        const ci = db.findColumn(col) orelse {
            try stdout.writeStreamingAll(io, "no such column\n");
            return;
        };
        const cand = try db.candidates(ci, value, hi orelse value, gpa);
        defer gpa.free(cand);
        var matched: usize = 0;
        var via_index = false;
        var index_keys: usize = 0;
        var index_rows: usize = 0;
        if (index_path) |ip| {
            const ibytes = try std.Io.Dir.cwd().readFileAlloc(io, ip, gpa, .limited(1024 * 1024 * 1024));
            defer gpa.free(ibytes);
            var idx = try storage.Index.load(gpa, ibytes);
            defer idx.deinit();
            via_index = true;
            index_keys = idx.keys.len;
            index_rows = idx.rows.len;
            var rowids = std.ArrayList(u32).empty;
            defer rowids.deinit(gpa);
            try idx.range(value, hi orelse value, &rowids);
            var last_block: i64 = -1;
            const buf = try gpa.alloc(i64, storage.max_block_rows);
            defer gpa.free(buf);
            for (rowids.items) |rid| {
                const bi: i64 = @intCast(rid / storage.max_block_rows);
                if (bi == last_block) continue;
                last_block = bi;
                const b = db.cols[ci].blocks[@intCast(bi)];
                try db.readIntBlock(ci, @intCast(bi), buf);
                const start: usize = @intCast(rid % storage.max_block_rows);
                _ = start;
                const rows_n: usize = b.rows;
                for (buf[0..rows_n]) |v| {
                    const keep = if (hi) |h| (v >= value and v <= h) else (v == value);
                    if (keep) matched += 1;
                }
            }
        } else if (hi) |h| {
            const buf = try gpa.alloc(i64, storage.max_block_rows);
            defer gpa.free(buf);
            for (cand) |bi| {
                try db.readIntBlock(ci, bi, buf);
                const rows_n: usize = db.cols[ci].blocks[bi].rows;
                for (buf[0..rows_n]) |v| {
                    if (v >= value and v <= h) matched += 1;
                }
            }
        } else {
            matched = try db.countEqual(ci, value);
        }
        var out = std.ArrayList(u8).empty;
        defer out.deinit(gpa);
        const line1 = if (hi) |h| try std.fmt.allocPrint(gpa, "lookup {s} in [{d}, {d}]\n", .{ col, value, h }) else try std.fmt.allocPrint(gpa, "lookup {s} = {d}\n", .{ col, value });
        defer gpa.free(line1);
        try out.appendSlice(gpa, line1);
        const line2 = try std.fmt.allocPrint(gpa, "  matched rows : {d}\n", .{matched});
        defer gpa.free(line2);
        try out.appendSlice(gpa, line2);
        const line3 = if (via_index) try std.fmt.allocPrint(gpa, "  index        : keys={d} postings={d} (used for lookup)\n", .{ index_keys, index_rows }) else try std.fmt.allocPrint(gpa, "  blocks       : {d} of {d} examined (sparse index pruned {d})\n", .{
            cand.len,
            db.blockCount(ci),
            db.blockCount(ci) - cand.len,
        });
        defer gpa.free(line3);
        try out.appendSlice(gpa, line3);
        const line4 = try std.fmt.allocPrint(gpa, "  page cache   : {d} pages x {d} KiB, hits={d} misses={d} evictions={d}\n", .{
            cache_pages, storage.page_size / 1024, db.pool.stats.hits, db.pool.stats.misses, db.pool.stats.evictions,
        });
        defer gpa.free(line4);
        try out.appendSlice(gpa, line4);
        try stdout.writeStreamingAll(io, out.items);
    } else if (std.mem.eql(u8, cmd, "stream")) {
        var db_path: ?[]const u8 = null;
        var sql_text: ?[]const u8 = null;
        var cache_pages: usize = 8;
        var auto_pick = false;
        while (args.next()) |a| {
            if (std.mem.startsWith(u8, a, "--db=")) {
                db_path = a["--db=".len..];
            } else if (std.mem.startsWith(u8, a, "--cache=")) {
                cache_pages = std.fmt.parseInt(usize, a["--cache=".len..], 10) catch 8;
            } else if (std.mem.eql(u8, a, "--auto")) {
                auto_pick = true;
            } else {
                sql_text = a;
            }
        }
        const path = db_path orelse {
            try stdout.writeStreamingAll(io, usage);
            return;
        };
        const text = sql_text orelse {
            try stdout.writeStreamingAll(io, usage);
            return;
        };
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a2 = arena.allocator();
        var parser = sql.Parser.init(a2, text) catch {
            try stdout.writeStreamingAll(io, "syntax error\n");
            return;
        };
        const stmt = parser.parseStatement() catch {
            try stdout.writeStreamingAll(io, "syntax error\n");
            return;
        };
        if (stmt != .select) {
            try stdout.writeStreamingAll(io, "stream: only SELECT is supported\n");
            return;
        }
        const sel = stmt.select;
        switch (sel.from orelse {
            try stdout.writeStreamingAll(io, "stream: need FROM\n");
            return;
        }) {
            .table => {},
            else => {
                try stdout.writeStreamingAll(io, "stream: table only\n");
                return;
            },
        }
        const KeyName = []const u8;
        const AggItem = struct { kind: storage.Agg, col: ?KeyName, distinct: bool, avg: bool };
        var keys = std.ArrayList(KeyName).empty;
        defer keys.deinit(gpa);
        var aggs = std.ArrayList(AggItem).empty;
        defer aggs.deinit(gpa);
        for (sel.items) |it| {
            switch (it.expr.*) {
                .call => |c| {
                    var kind: storage.Agg = undefined;
                    var avg = false;
                    if (std.ascii.eqlIgnoreCase(c.name, "sum")) {
                        kind = .sum;
                    } else if (std.ascii.eqlIgnoreCase(c.name, "min")) {
                        kind = .min;
                    } else if (std.ascii.eqlIgnoreCase(c.name, "max")) {
                        kind = .max;
                    } else if (std.ascii.eqlIgnoreCase(c.name, "avg")) {
                        kind = .sum;
                        avg = true;
                    } else if (std.ascii.eqlIgnoreCase(c.name, "count")) {
                        kind = .count;
                    } else {
                        try stdout.writeStreamingAll(io, "stream: count/sum/min/max/avg only\n");
                        return;
                    }
                    var col: ?KeyName = null;
                    if (c.args.len == 1) {
                        col = switch (c.args[0].*) {
                            .column => |n| n,
                            .column_idx => |ci| ci.name,
                            else => null,
                        };
                        if (col == null) {
                            try stdout.writeStreamingAll(io, "stream: aggregate needs a plain column\n");
                            return;
                        }
                    } else if (kind != .count) {
                        try stdout.writeStreamingAll(io, "stream: aggregate needs a column\n");
                        return;
                    }
                    try aggs.append(gpa, .{ .kind = kind, .col = col, .distinct = c.distinct, .avg = avg });
                },
                .column => |n| try keys.append(gpa, n),
                .column_idx => |ci| try keys.append(gpa, ci.name),
                else => {
                    try stdout.writeStreamingAll(io, "stream: keys must be plain columns\n");
                    return;
                },
            }
        }
        if (aggs.items.len == 0) {
            try stdout.writeStreamingAll(io, "stream: need at least one aggregate\n");
            return;
        }
        if (keys.items.len > 0 and sel.group_by.len != keys.items.len) {
            try stdout.writeStreamingAll(io, "stream: GROUP BY must list the selected keys\n");
            return;
        }
        const file = try std.Io.Dir.cwd().openFile(io, path, .{});
        defer file.close(io);
        const size = (try file.stat(io)).size;
        var db = try storage.Db.open(gpa, io, file, size, cache_pages);
        defer db.deinit();
        var filter: ?storage.ScanFilter = null;
        var str_filter: ?storage.StrFilter = null;
        if (sel.where) |w| {
            if (w.* != .binary) {
                try stdout.writeStreamingAll(io, "stream: predicate must be a single comparison\n");
                return;
            }
            const b = w.binary;
            const col_e = if (b.lhs.* == .int or b.lhs.* == .string) b.rhs else b.lhs;
            const val_e = if (col_e == b.lhs) b.rhs else b.lhs;
            const cname = switch (col_e.*) {
                .column => |n| n,
                .column_idx => |c| c.name,
                else => {
                    try stdout.writeStreamingAll(io, "stream: predicate needs a column\n");
                    return;
                },
            };
            const fci = db.findColumn(cname) orelse {
                try stdout.writeStreamingAll(io, "stream: unknown filter column\n");
                return;
            };
            if (val_e.* == .string) {
                if (b.op != .eq and b.op != .neq) {
                    try stdout.writeStreamingAll(io, "stream: string predicate supports = / <>\n");
                    return;
                }
                str_filter = .{ .ci = fci, .want = val_e.string, .negated = b.op == .neq };
            } else {
                if (val_e.* != .int) {
                    try stdout.writeStreamingAll(io, "stream: predicate literal must be int\n");
                    return;
                }
                const op: storage.Op = switch (b.op) {
                    .eq => .eq,
                    .neq => .neq,
                    .lt => .lt,
                    .gt => .gt,
                    .le => .le,
                    .ge => .ge,
                    else => {
                        try stdout.writeStreamingAll(io, "stream: unsupported operator\n");
                        return;
                    },
                };
                filter = .{ .ci = fci, .op = op, .k = val_e.int };
            }
        }
        const key_idx = try gpa.alloc(usize, keys.items.len);
        defer gpa.free(key_idx);
        for (keys.items, 0..) |kn, i| {
            key_idx[i] = db.findColumn(kn) orelse {
                try stdout.writeStreamingAll(io, "stream: unknown key column\n");
                return;
            };
        }
        const specs = try gpa.alloc(storage.AggSpec, aggs.items.len);
        defer gpa.free(specs);
        for (aggs.items, 0..) |ai, i| {
            const ci: ?usize = if (ai.col) |n| db.findColumn(n) orelse {
                try stdout.writeStreamingAll(io, "stream: unknown aggregate column\n");
                return;
            } else null;
            specs[i] = .{ .kind = ai.kind, .col = ci, .distinct = ai.distinct, .avg = ai.avg };
        }
        if (auto_pick) {
            var bytes: u64 = 0;
            for (key_idx) |ci| {
                var n: usize = 0;
                for (db.cols[ci].blocks) |b| n += b.dlen;
                bytes += n;
            }
            for (specs) |sp| {
                if (sp.col) |ci| {
                    for (db.cols[ci].blocks) |b| bytes += b.dlen;
                }
            }
            const use_mem = bytes < 2 * 1024 * 1024 and db.nrows < 100_000;
            std.debug.print("[plan] stream-cost: rows={d} bytes={d} -> {s}\n", .{
                db.nrows,
                bytes,
                if (use_mem) "in-memory" else "streaming",
            });
            if (use_mem) {
                db.deinit();
                var eng = engine_mod.Engine.init(engine_gpa);
                eng.io = io;
                defer eng.deinit();
                try loadSnapshot(&eng, io, gpa, path, null);
                const res = try eng.exec(a2, stmt);
                var fmt = std.heap.ArenaAllocator.init(gpa);
                defer fmt.deinit();
                const fa = fmt.allocator();
                var out2 = std.ArrayList(u8).empty;
                defer out2.deinit(gpa);
                for (res.rows) |row| {
                    for (row, 0..) |v, i| {
                        if (i > 0) try out2.append(gpa, '\t');
                        const sv = try engine_mod.formatValue(fa, v);
                        try out2.appendSlice(gpa, sv);
                    }
                    try out2.append(gpa, '\n');
                }
                try stdout.writeStreamingAll(io, out2.items);
                return;
            }
        }
        var limit: usize = 10;
        if (sel.limit) |le| {
            if (le.* == .int and le.int > 0) limit = @intCast(le.int);
        }
        var desc = true;
        var order_spec: usize = 0;
        for (sel.order_by) |ob| {
            desc = ob.desc;
            switch (ob.expr.*) {
                .int => |n| {
                    const nn: usize = @intCast(n);
                    if (nn > keys.items.len and nn - keys.items.len <= specs.len) order_spec = nn - keys.items.len - 1;
                },
                .column => |alias| {
                    var agg_i: usize = 0;
                    for (sel.items) |it| {
                        const is_agg = it.expr.* == .call;
                        const name = it.alias orelse {
                            if (is_agg) agg_i += 1;
                            continue;
                        };
                        if (is_agg and std.ascii.eqlIgnoreCase(name, alias)) order_spec = agg_i;
                        if (is_agg) agg_i += 1;
                    }
                },
                .call => |c| {
                    for (aggs.items, 0..) |ai, i| {
                        if (ai.kind == .count and std.ascii.eqlIgnoreCase(c.name, "count")) order_spec = i;
                        if (std.ascii.eqlIgnoreCase(c.name, "sum") and ai.kind == .sum and !ai.avg) order_spec = i;
                        if (std.ascii.eqlIgnoreCase(c.name, "min") and ai.kind == .min) order_spec = i;
                        if (std.ascii.eqlIgnoreCase(c.name, "max") and ai.kind == .max) order_spec = i;
                        if (std.ascii.eqlIgnoreCase(c.name, "avg") and ai.avg) order_spec = i;
                    }
                },
                else => {},
            }
        }
        const t0 = std.Io.Clock.now(.awake, io).nanoseconds;
        const rows = db.streamGroupMulti(a2, key_idx, specs, filter, str_filter, limit, order_spec, desc) catch |e| {
            const msg = try std.fmt.allocPrint(gpa, "stream error: {s}\n", .{@errorName(e)});
            defer gpa.free(msg);
            try stdout.writeStreamingAll(io, msg);
            return;
        };
        const dt = @as(f64, @floatFromInt(std.Io.Clock.now(.awake, io).nanoseconds - t0)) / 1e6;
        var out = std.ArrayList(u8).empty;
        defer out.deinit(gpa);
        for (rows) |r| {
            if (keys.items.len > 0) {
                for (r.key) |ch| {
                    try out.append(gpa, if (ch == 0x1f) '\t' else ch);
                }
                try out.append(gpa, '\t');
            }
            for (specs, 0..) |sp, j| {
                if (j > 0) try out.append(gpa, '\t');
                if (sp.avg) {
                    const t = try std.fmt.allocPrint(gpa, "{d}", .{r.fl[j]});
                    defer gpa.free(t);
                    try out.appendSlice(gpa, t);
                } else {
                    const t = try std.fmt.allocPrint(gpa, "{d}", .{r.vals[j]});
                    defer gpa.free(t);
                    try out.appendSlice(gpa, t);
                }
            }
            try out.append(gpa, '\n');
        }
        std.debug.print("stream-group: rows={d} {d:.2} ms cache={d} hits={d} misses={d}\n", .{
            rows.len,
            dt,
            cache_pages,
            db.pool.stats.hits,
            db.pool.stats.misses,
        });
        try stdout.writeStreamingAll(io, out.items);
    } else if (std.mem.eql(u8, cmd, "scan")) {
        var db_path: ?[]const u8 = null;
        var column: ?[]const u8 = null;
        var agg_name: []const u8 = "count";
        var filter_col: ?[]const u8 = null;
        var filter_op_name: []const u8 = "eq";
        var filter_value: i64 = 0;
        var has_filter = false;
        var cache_pages: usize = 8;
        while (args.next()) |a| {
            if (std.mem.startsWith(u8, a, "--db=")) {
                db_path = a["--db=".len..];
            } else if (std.mem.startsWith(u8, a, "--column=")) {
                column = a["--column=".len..];
            } else if (std.mem.startsWith(u8, a, "--agg=")) {
                agg_name = a["--agg=".len..];
            } else if (std.mem.startsWith(u8, a, "--filter-col=")) {
                filter_col = a["--filter-col=".len..];
            } else if (std.mem.startsWith(u8, a, "--filter-op=")) {
                filter_op_name = a["--filter-op=".len..];
            } else if (std.mem.startsWith(u8, a, "--filter-value=")) {
                filter_value = std.fmt.parseInt(i64, a["--filter-value=".len..], 10) catch 0;
                has_filter = true;
            } else if (std.mem.startsWith(u8, a, "--cache=")) {
                cache_pages = std.fmt.parseInt(usize, a["--cache=".len..], 10) catch 8;
            }
        }
        const path = db_path orelse {
            try stdout.writeStreamingAll(io, usage);
            return;
        };
        const col = column orelse "UserID";
        const file = try std.Io.Dir.cwd().openFile(io, path, .{});
        defer file.close(io);
        const size = (try file.stat(io)).size;
        var db = try storage.Db.open(gpa, io, file, size, cache_pages);
        defer db.deinit();
        const ci = db.findColumn(col) orelse {
            try stdout.writeStreamingAll(io, "no such column\n");
            return;
        };
        const agg: storage.Agg = if (std.mem.eql(u8, agg_name, "sum")) .sum else if (std.mem.eql(u8, agg_name, "min"))
            .min
        else if (std.mem.eql(u8, agg_name, "max")) .max else .count;
        var filter: ?storage.ScanFilter = null;
        if (has_filter) {
            const fci = db.findColumn(filter_col orelse col) orelse {
                try stdout.writeStreamingAll(io, "no such filter column\n");
                return;
            };
            const op: storage.Op = if (std.mem.eql(u8, filter_op_name, "ne") or std.mem.eql(u8, filter_op_name, "<>")) .neq else if (std.mem.eql(u8, filter_op_name, "lt")) .lt else if (std.mem.eql(u8, filter_op_name, "gt")) .gt else if (std.mem.eql(u8, filter_op_name, "le")) .le else if (std.mem.eql(u8, filter_op_name, "ge"))
                .ge
            else
                .eq;
            filter = .{ .ci = fci, .op = op, .k = filter_value };
        }
        const t0 = std.Io.Clock.now(.awake, io).nanoseconds;
        const res = db.streamAgg(ci, agg, filter, null) catch |e| {
            const msg = try std.fmt.allocPrint(gpa, "stream error: {s}\n", .{@errorName(e)});
            defer gpa.free(msg);
            try stdout.writeStreamingAll(io, msg);
            return;
        };
        const dt = @as(f64, @floatFromInt(std.Io.Clock.now(.awake, io).nanoseconds - t0)) / 1e6;
        var out = std.ArrayList(u8).empty;
        defer out.deinit(gpa);
        const lines = [_][]const u8{
            try std.fmt.allocPrint(gpa, "stream {s}({s}){s}\n", .{
                agg_name, col, if (filter != null) " WHERE filter" else "",
            }),
            try std.fmt.allocPrint(gpa, "  rows   : {d}\n", .{res.count}),
            try std.fmt.allocPrint(gpa, "  sum    : {d}\n", .{res.sum}),
            try std.fmt.allocPrint(gpa, "  min    : {d}   max: {d}\n", .{ res.min, res.max }),
            try std.fmt.allocPrint(gpa, "  blocks : {d} of {d} decoded\n", .{ res.blocks_read, db.blockCount(ci) }),
            try std.fmt.allocPrint(gpa, "  time   : {d:.3} ms\n", .{dt}),
            try std.fmt.allocPrint(gpa, "  cache  : {d} pages, hits={d} misses={d} evictions={d}\n", .{
                cache_pages,
                db.pool.stats.hits,
                db.pool.stats.misses,
                db.pool.stats.evictions,
            }),
        };
        defer for (lines) |l| gpa.free(l);
        for (lines) |l| try out.appendSlice(gpa, l);
        try stdout.writeStreamingAll(io, out.items);
    } else if (std.mem.eql(u8, cmd, "jitbench")) {
        var load_path: ?[]const u8 = null;
        while (args.next()) |a| {
            if (std.mem.startsWith(u8, a, "--load=")) load_path = a["--load=".len..];
        }
        if (load_path) |lp| try loadFileColumnar(&engine, io, gpa, lp);
        try jitBench(&engine, io, gpa);
    } else if (std.mem.eql(u8, cmd, "jitloop")) {
        var load_path: ?[]const u8 = null;
        var kernel: []const u8 = "neon16";
        var iters: usize = 100;
        while (args.next()) |a| {
            if (std.mem.startsWith(u8, a, "--load=")) load_path = a["--load=".len..];
            if (std.mem.startsWith(u8, a, "--kernel=")) kernel = a["--kernel=".len..];
            if (std.mem.startsWith(u8, a, "--iters=")) iters = std.fmt.parseInt(usize, a["--iters=".len..], 10) catch 100;
        }
        if (load_path) |lp| try loadFileColumnar(&engine, io, gpa, lp);
        try jitLoop(&engine, gpa, kernel, iters);
    } else if (std.mem.eql(u8, cmd, "jitgroup")) {
        var load_path: ?[]const u8 = null;
        var iters: usize = 20;
        while (args.next()) |a| {
            if (std.mem.startsWith(u8, a, "--load=")) load_path = a["--load=".len..];
            if (std.mem.startsWith(u8, a, "--iters=")) iters = std.fmt.parseInt(usize, a["--iters=".len..], 10) catch 20;
        }
        if (load_path) |lp| try loadFileColumnar(&engine, io, gpa, lp);
        try jitGroup(&engine, gpa, iters);
    } else if (std.mem.eql(u8, cmd, "version") or std.mem.eql(u8, cmd, "--version")) {
        try stdout.writeStreamingAll(io, "zhdb 0.1.0 (Zig 0.17, PostgreSQL 18.1 wire compatible)\n");
    } else {
        try stdout.writeStreamingAll(io, usage);
    }
    ltrace(io, "main-end");
}
fn runScript(engine: *engine_mod.Engine, io: std.Io, gpa: std.mem.Allocator, src: []const u8, force_json: bool, out: *std.ArrayList(u8)) !bool {
    const stmts = try sql.splitStatements(gpa, src);
    defer gpa.free(stmts);
    var had_error = false;
    for (stmts) |text| {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const tt = std.mem.trim(u8, text, " \t\r\n");
        if (std.ascii.startsWithIgnoreCase(tt, "BEGIN") or std.ascii.startsWithIgnoreCase(tt, "START TRANSACTION")) {
            engine.beginTxn();
            continue;
        }
        if ((std.ascii.startsWithIgnoreCase(tt, "COMMIT") and !std.ascii.startsWithIgnoreCase(tt, "COMMIT PREPARED")) or std.ascii.startsWithIgnoreCase(tt, "END")) {
            engine.commitTxn(io) catch {};
            continue;
        }
        if (std.ascii.startsWithIgnoreCase(tt, "ROLLBACK") and !std.ascii.startsWithIgnoreCase(tt, "ROLLBACK PREPARED")) {
            engine.rollbackTxn();
            continue;
        }
        if (sql.numericError(text)) |ne| {
            had_error = true;
            const em = sql.numericErrMessage(gpa, ne) catch "numeric literal error";
            try out.appendSlice(gpa, "ERROR: ");
            try out.appendSlice(gpa, em);
            try out.append(gpa, '\n');
            continue;
        }
        var parser = sql.Parser.init(a, text) catch {
            had_error = true;
            try out.appendSlice(gpa, "ERROR: syntax error\n");
            continue;
        };
        const stmt = parser.parseStatement() catch {
            had_error = true;
            try out.appendSlice(gpa, "ERROR: syntax error\n");
            continue;
        };
        const res = engine.exec(a, stmt) catch |e| {
            had_error = true;
            try out.appendSlice(gpa, "ERROR: ");
            try out.appendSlice(gpa, engine_mod.diagMessage() orelse @errorName(e));
            try out.append(gpa, '\n');
            continue;
        };
        if (res.columns.len == 0) continue;
        if (res.format_json or force_json) {
            try emitJson(a, out, gpa, res);
            continue;
        }
        for (res.rows) |row| {
            for (row, 0..) |v, i| {
                if (i > 0) try out.append(gpa, '\t');
                const s = try engine_mod.formatValue(a, v);
                try out.appendSlice(gpa, s);
            }
            try out.append(gpa, '\n');
        }
    }
    return had_error;
}
fn emitJson(alloc: std.mem.Allocator, out: *std.ArrayList(u8), gpa: std.mem.Allocator, res: engine_mod.Result) !void {
    try out.appendSlice(gpa, "{\"meta\":[");
    for (res.columns, 0..) |c, i| {
        if (i > 0) try out.append(gpa, ',');
        const item = try std.fmt.allocPrint(alloc, "{{\"name\":\"{s}\",\"type\":\"String\"}}", .{c});
        try out.appendSlice(gpa, item);
    }
    try out.appendSlice(gpa, "],\"data\":[");
    for (res.rows, 0..) |row, ri| {
        if (ri > 0) try out.append(gpa, ',');
        try out.append(gpa, '{');
        for (row, 0..) |v, ci| {
            if (ci > 0) try out.append(gpa, ',');
            try out.append(gpa, '"');
            try out.appendSlice(gpa, res.columns[ci]);
            try out.appendSlice(gpa, "\":");
            switch (v) {
                .int => |x| {
                    const s = try std.fmt.allocPrint(alloc, "{d}", .{x});
                    try out.appendSlice(gpa, s);
                },
                .uint => |x| {
                    const s = try std.fmt.allocPrint(alloc, "{d}", .{x});
                    try out.appendSlice(gpa, s);
                },
                .float => |x| {
                    const s = try std.fmt.allocPrint(alloc, "{d}", .{x});
                    try out.appendSlice(gpa, s);
                },
                .null => try out.appendSlice(gpa, "null"),
                .boolean => |b| try out.appendSlice(gpa, if (b) "true" else "false"),
                .text => |s| {
                    try out.append(gpa, '"');
                    try out.appendSlice(gpa, s);
                    try out.append(gpa, '"');
                },
            }
        }
        try out.append(gpa, '}');
    }
    const tail = try std.fmt.allocPrint(alloc, "],\"rows\":{d},\"statistics\":{{\"elapsed\":0.001,\"rows_read\":{d},\"bytes_read\":0}}}}\n", .{ res.rows.len, res.rows.len });
    try out.appendSlice(gpa, tail);
}
test "select literal" {
    var engine = engine_mod.Engine.init(std.testing.allocator);
    defer engine.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var parser = try sql.Parser.init(a, "SELECT 1");
    const stmt = try parser.parseStatement();
    const res = try engine.exec(a, stmt);
    try std.testing.expectEqual(@as(usize, 1), res.rows.len);
    try std.testing.expectEqual(@as(i64, 1), res.rows[0][0].int);
}
fn runForTest(engine: *engine_mod.Engine, a: std.mem.Allocator, text: []const u8) !engine_mod.Result {
    var parser = try sql.Parser.init(a, text);
    const stmt = try parser.parseStatement();
    return engine.exec(a, stmt);
}
test "group by and order by" {
    var engine = engine_mod.Engine.init(std.testing.allocator);
    defer engine.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try runForTest(&engine, a, "create table g(grp int, val int)");
    _ = try runForTest(&engine, a, "insert into g values (1,10),(1,20),(2,5),(2,15)");
    const res = try runForTest(&engine, a, "select grp, sum(val) from g group by grp order by grp desc");
    try std.testing.expectEqual(@as(usize, 2), res.rows.len);
    try std.testing.expectEqual(@as(i64, 2), res.rows[0][0].int);
    try std.testing.expectEqual(@as(i64, 20), res.rows[0][1].int);
    try std.testing.expectEqual(@as(i64, 30), res.rows[1][1].int);
}
test "where like and limit" {
    var engine = engine_mod.Engine.init(std.testing.allocator);
    defer engine.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try runForTest(&engine, a, "create table u(id int, url text)");
    _ = try runForTest(&engine, a, "insert into u values (1,'http://google.com'),(2,'http://bing.com'),(3,'https://google.com/x')");
    const res = try runForTest(&engine, a, "select id from u where url like '%google%' order by id limit 2");
    try std.testing.expectEqual(@as(usize, 2), res.rows.len);
    try std.testing.expectEqual(@as(i64, 1), res.rows[0][0].int);
    try std.testing.expectEqual(@as(i64, 3), res.rows[1][0].int);
}
fn parseSchemaDefs(a: std.mem.Allocator, line: []const u8) ![]engine_mod.ColumnDef {
    var list = std.ArrayList(engine_mod.ColumnDef).empty;
    var it = std.mem.splitScalar(u8, line, '\t');
    while (it.next()) |item| {
        const trimmed = std.mem.trim(u8, item, " \r");
        if (trimmed.len == 0) continue;
        const colon = std.mem.indexOfScalar(u8, trimmed, ':') orelse continue;
        try list.append(a, .{
            .name = try a.dupe(u8, std.mem.trim(u8, trimmed[0..colon], " ")),
            .type_name = try a.dupe(u8, std.mem.trim(u8, trimmed[colon + 1 ..], " ")),
        });
    }
    return list.toOwnedSlice(a);
}
fn arenaTrace(ct: *engine_mod.columnar.Table, tag: []const u8) void {
    if (std.c.getenv("ZHDB_LOAD_TRACE") == null) return;
    const A = engine_mod.columnar.ChunkArena;
    const ar: *const A = &ct.arena;
    std.debug.print("[lt] arena {s} head={?*} req={d}MB probe={d} nrows={d}\n", .{ tag, ar.nodes, ar.req / (1 << 20), ar.nodeProbe(1 << 16), ct.nrows });
}
fn ltrace(io: std.Io, tag: []const u8) void {
    if (std.c.getenv("ZHDB_LOAD_TRACE") == null) return;
    const ns: u64 = @intCast(std.Io.Clock.now(.real, io).nanoseconds);
    std.debug.print("[lt] {s} t={d}\n", .{ tag, ns / 1_000_000 });
}
fn cpuUs() u64 {
    if (comptime builtin.os.tag != .linux) return 0;
    const ru = std.posix.getrusage(std.posix.rusage.SELF);
    const u: i64 = @as(i64, ru.utime.sec) * 1_000_000 + ru.utime.usec;
    const k: i64 = @as(i64, ru.stime.sec) * 1_000_000 + ru.stime.usec;
    const t = u + k;
    return if (t > 0) @intCast(t) else 0;
}
fn rssNow() usize {
    const ru = std.posix.getrusage(std.posix.rusage.SELF);
    return @intCast(@max(ru.maxrss, 0));
}
fn writeFileChunked(io: std.Io, path: []const u8, bytes: []const u8) !void {
    const out = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer out.close(io);
    var off: usize = 0;
    while (off < bytes.len) {
        const end = @min(off + (64 << 20), bytes.len);
        try out.writeStreamingAll(io, bytes[off..end]);
        off = end;
    }
}
fn rssLine(io: std.Io, key: []const u8) u64 {
    if (comptime builtin.os.tag != .linux) return 0;
    var buf: [8192]u8 = undefined;
    const f = std.Io.Dir.cwd().openFile(io, "/proc/self/status", .{}) catch return 0;
    defer f.close(io);
    var fr = f.reader(io, &buf);
    const n = fr.interface.readSliceShort(&buf) catch return 0;
    var it = std.mem.splitScalar(u8, buf[0..n], '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, key)) {
            var j = key.len;
            while (j < line.len and (line[j] == 32 or line[j] == 9)) j += 1;
            var v: u64 = 0;
            while (j < line.len and line[j] >= '0' and line[j] <= '9') : (j += 1) v = v * 10 + (line[j] - '0');
            return v;
        }
    }
    return 0;
}
fn logRss(io: std.Io, tag: []const u8) void {
    if (std.c.getenv("ZHDB_PROF") == null) return;
    std.debug.print("  [mem] {s}: rss={d} MB hwm={d} MB\n", .{ tag, rssLine(io, "VmRSS:") / 1024, rssLine(io, "VmHWM:") / 1024 });
}
const PageGuard = struct {
    io: std.Io,
    map: []align(std.heap.page_size_min) u8,
    limit: usize,
    stop: *std.atomic.Value(bool),
    fn run(self: *PageGuard) void {
        while (!self.stop.load(.acquire)) {
            std.Io.sleep(self.io, .{ .nanoseconds = 20_000_000 }, .awake) catch {};
            if (self.stop.load(.acquire)) break;
            var buf: [4096]u8 = undefined;
            const f = std.Io.Dir.cwd().openFile(self.io, "/proc/self/statm", .{}) catch continue;
            var fr = f.reader(self.io, &buf);
            const n = fr.interface.readSliceShort(&buf) catch {
                f.close(self.io);
                continue;
            };
            f.close(self.io);
            var it = std.mem.tokenizeScalar(u8, buf[0..n], ' ');
            _ = it.next() orelse continue;
            const pages_txt = it.next() orelse continue;
            const pages = std.fmt.parseInt(usize, pages_txt, 10) catch continue;
            const rss = pages * std.heap.page_size_min;
            if (rss > self.limit) {
                const ptr: [*]align(std.heap.page_size_min) u8 = self.map.ptr;
                std.posix.madvise(ptr, self.map.len, std.posix.MADV.DONTNEED) catch {};
            }
        }
    }
};

fn saveSnapshot(engine: *engine_mod.Engine, io: std.Io, gpa: std.mem.Allocator, table: []const u8, path: []const u8) !void {
    const t = engine.columnarTable(table) orelse return error.TableNotFound;
    if (std.c.getenv("ZHDB_STREAM_SAVE") != null) {
        const out = try std.Io.Dir.cwd().createFile(io, path, .{});
        defer out.close(io);
        const nthreads: usize = blk: {
            const v = std.c.getenv("ZHDB_SAVE_PAR") orelse break :blk 16;
            break :blk std.fmt.parseInt(usize, std.mem.span(v), 10) catch 16;
        };
        const t0 = std.Io.Clock.now(.awake, io).nanoseconds;
        logRss(io, "before-stream-save");
        try t.saveToFile(io, out, gpa, nthreads);
        const dt = @as(f64, @floatFromInt(std.Io.Clock.now(.awake, io).nanoseconds - t0)) / 1e9;
        const st = try out.stat(io);
        logRss(io, "after-stream-save");
        std.debug.print("snapshot streamed: {d} bytes in {d:.3} s\n", .{ st.size, dt });
        std.debug.print("snapshot {s}: {d} rows, {d} cols, {d} bytes\n", .{ path, t.nrows, t.cols.len, st.size });
        return;
    }
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(gpa);
    const enc_t0 = std.Io.Clock.now(.awake, io).nanoseconds;
    t.save(gpa, &buf) catch |e| {
        std.debug.print("snapshot encode failed after {d} bytes: {s}\n", .{ buf.items.len, @errorName(e) });
        return e;
    };
    const enc_t1 = std.Io.Clock.now(.awake, io).nanoseconds;
    std.debug.print("snapshot encoded: {d} bytes in {d:.3} s, now writing\n", .{ buf.items.len, @as(f64, @floatFromInt(enc_t1 - enc_t0)) / 1e9 });
    try writeFileChunked(io, path, buf.items);
    std.debug.print("snapshot wrote in {d:.3} s\n", .{@as(f64, @floatFromInt(std.Io.Clock.now(.awake, io).nanoseconds - enc_t1)) / 1e9});
    std.debug.print("snapshot {s}: {d} rows, {d} cols, {d} bytes\n", .{ path, t.nrows, t.cols.len, buf.items.len });
}
fn dropMmapPages(ctx: ?*anyopaque) void {
    const m: *mmap_alloc.MmapAlloc = @ptrCast(@alignCast(ctx.?));
    const ptr: [*]align(std.heap.page_size_min) u8 = m.map.ptr;
    std.posix.madvise(ptr, m.map.len, std.posix.MADV.DONTNEED) catch {};
}

fn loadSnapshot(engine: *engine_mod.Engine, io: std.Io, gpa: std.mem.Allocator, path: []const u8, page_ctx: ?*anyopaque) !void {
    const t0 = std.Io.Clock.now(.awake, io).nanoseconds;
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    const fsize: usize = @intCast((try file.stat(io)).size);
    const bytes = try std.posix.mmap(null, fsize, .{ .READ = true }, .{ .TYPE = .PRIVATE }, file.handle, 0);
    file.close(io);
    const t = if (comptime builtin.os.tag == .linux)
        (if (page_ctx != null)
            try columnar_mod.Table.loadBytesDroppingCb(gpa, bytes, page_ctx, dropMmapPages)
        else if (std.c.getenv("ZHDB_KEEP_MMAP") != null)
            try columnar_mod.Table.loadBytes(gpa, bytes)
        else
            try columnar_mod.Table.loadBytesDropping(gpa, bytes))
    else
        try columnar_mod.Table.loadBytes(gpa, bytes);
    t.narrowIntColumns() catch {};
    const cache_ar = try std.heap.page_allocator.create(std.heap.ArenaAllocator);
    cache_ar.* = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    t.cache_alloc = cache_ar.allocator();
    {
        const dpath = try std.fmt.allocPrint(gpa, "{s}.delta", .{path});
        defer gpa.free(dpath);
        if (std.Io.Dir.cwd().readFileAlloc(io, dpath, gpa, .limited(1 << 30))) |db| {
            defer gpa.free(db);
            const r0 = std.Io.Clock.now(.awake, io).nanoseconds;
            const applied = t.applyDeltas(t.arena.allocator(), db) catch 0;
            const r1 = std.Io.Clock.now(.awake, io).nanoseconds;
            engine.noteReplaySample(applied, r1 - r0);
            if (std.c.getenv("ZHDB_EXPLAIN") != null) std.debug.print("[writeback] replayed {d} delta rows from {s}\n", .{ applied, dpath });
        } else |_| {}
    }
    try engine.adoptColumnar("hits", t);
    engine.wb_full = false;
    if (engine.snapshot_path == null) engine.snapshot_path = try gpa.dupe(u8, path);
    if (t.wb_costs) |c| engine.restoreWbCosts(c) else engine.loadWbCosts(io, gpa, path);
    const ncols = t.cols.len;
    const defs = try gpa.alloc(engine_mod.ColumnDef, ncols);
    defer gpa.free(defs);
    for (t.cols, 0..) |c, i| {
        defs[i] = .{
            .name = c.name,
            .type_name = switch (c.kind) {
                .int => "int",
                .float => "double",
                .str => "text",
            },
        };
    }
    try engine.createIfMissing("hits", defs);
    const dt = @as(f64, @floatFromInt(std.Io.Clock.now(.awake, io).nanoseconds - t0)) / 1e9;
    std.debug.print("snapshot loaded: {s} ({d} rows) in {d:.3} s\n", .{ path, t.nrows, dt });
}
fn parseIntStrict(s: []const u8) ?i64 {
    if (s.len == 0) return null;
    var i: usize = 0;
    var neg = false;
    if (s[0] == '-') {
        neg = true;
        i = 1;
        if (s.len == 1) return null;
    }
    var v: i64 = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c < '0' or c > '9') return null;
        if (v > 922337203685477580) return null;
        v = v * 10 + (c - '0');
    }
    return if (neg) -v else v;
}

fn parseIntFast(s: []const u8) i64 {
    if (s.len == 0) return 0;
    var i: usize = 0;
    var neg = false;
    if (s[0] == '-') {
        neg = true;
        i = 1;
        if (s.len == 1) return 0;
    }
    var v: i64 = 0;
    while (i < s.len) : (i += 1) {
        const d = s[i] -% '0';
        if (d > 9) return std.fmt.parseInt(i64, s, 10) catch 0;
        v = v * 10 + d;
    }
    return if (neg) -v else v;
}
const TextStats = struct {
    caps: []usize,
    rows: usize,
    isint: []bool,
    imin: []i64,
    imax: []i64,
    nparts: usize = 0,
    part_starts: []usize = &.{},
    part_rows: []usize = &.{},
    part_caps: []usize = &.{},
};
fn textColumnBytes(io: std.Io, path: []const u8, defs: anytype, gpa: std.mem.Allocator) !TextStats {
    const caps = try gpa.alloc(usize, defs.len);
    @memset(caps, 0);
    const isint = try gpa.alloc(bool, defs.len);
    const imin = try gpa.alloc(i64, defs.len);
    const imax = try gpa.alloc(i64, defs.len);
    for (defs, 0..) |d, i| {
        isint[i] = switch (engine_mod.mapType(d.type_name)) {
            .int, .boolean => true,
            else => false,
        };
        imin[i] = std.math.maxInt(i64);
        imax[i] = std.math.minInt(i64);
    }
    const empty = TextStats{ .caps = caps, .rows = 0, .isint = isint, .imin = imin, .imax = imax };
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const size: usize = @intCast((try file.stat(io)).size);
    if (size == 0) return empty;
    var probe: [1 << 16]u8 = undefined;
    const hdr_n = try file.readPositionalAll(io, &probe, 0);
    const nl0 = std.mem.indexOfScalar(u8, probe[0..hdr_n], '\n') orelse return empty;
    const hdr_end: usize = nl0 + 1;
    const T: usize = @min(@max(std.Thread.getCpuCount() catch 4, 2), 16);
    const W = struct {
        file: std.Io.File,
        io: std.Io,
        buf: []u8,
        start: usize,
        end: usize,
        ncols: usize,
        caps: []usize,
        isint: []bool,
        imin: []i64,
        imax: []i64,
        rows: usize = 0,
        fn runVec(self: *@This()) void {
            var col: usize = 0;
            var last: usize = 0;
            var carry_len: usize = 0;
            var carry_buf: [72]u8 = undefined;
            var carry_n: usize = 0;
            var pos = self.start;
            const V = @Vector(16, u8);
            const vtab: V = @splat('\t');
            const vnl: V = @splat('\n');
            while (pos < self.end) {
                const want = @min(self.buf.len, self.end - pos);
                const got = self.file.readPositionalAll(self.io, self.buf[0..want], pos) catch return;
                if (got == 0) break;
                pos += got;
                const chunk = self.buf[0..got];
                var i: usize = 0;
                while (i + 16 <= got) : (i += 16) {
                    const v: V = chunk[i..][0..16].*;
                    const m = (v == vtab) | (v == vnl);
                    var bits: u16 = @bitCast(m);
                    while (bits != 0) {
                        const bit: usize = @ctz(bits);
                        const p = i + bit;
                        const is_nl = chunk[p] == '\n';
                        const flen = carry_len + (p - last);
                        if (col < self.ncols) {
                            self.caps[col] += flen;
                            if (self.isint[col]) {
                                if (carry_n == 0) {
                                    if (parseIntStrict(chunk[last..p])) |vv| {
                                        if (vv < self.imin[col]) self.imin[col] = vv;
                                        if (vv > self.imax[col]) self.imax[col] = vv;
                                    }
                                } else {
                                    var tmp: [80]u8 = undefined;
                                    if (carry_n + (p - last) <= tmp.len) {
                                        @memcpy(tmp[0..carry_n], carry_buf[0..carry_n]);
                                        @memcpy(tmp[carry_n..][0 .. p - last], chunk[last..p]);
                                        if (parseIntStrict(tmp[0 .. carry_n + (p - last)])) |vv| {
                                            if (vv < self.imin[col]) self.imin[col] = vv;
                                            if (vv > self.imax[col]) self.imax[col] = vv;
                                        }
                                    }
                                }
                            }
                        }
                        if (is_nl) {
                            self.rows += 1;
                            col = 0;
                        } else col += 1;
                        carry_len = 0;
                        carry_n = 0;
                        last = p + 1;
                        bits &= bits - 1;
                    }
                }
                while (i < got) : (i += 1) {
                    if (chunk[i] == '\t' or chunk[i] == '\n') {
                        const is_nl = chunk[i] == '\n';
                        const flen = carry_len + (i - last);
                        if (col < self.ncols) {
                            self.caps[col] += flen;
                            if (self.isint[col]) {
                                if (carry_n == 0) {
                                    if (parseIntStrict(chunk[last..i])) |vv| {
                                        if (vv < self.imin[col]) self.imin[col] = vv;
                                        if (vv > self.imax[col]) self.imax[col] = vv;
                                    }
                                } else {
                                    var tmp: [80]u8 = undefined;
                                    if (carry_n + (i - last) <= tmp.len) {
                                        @memcpy(tmp[0..carry_n], carry_buf[0..carry_n]);
                                        @memcpy(tmp[carry_n..][0 .. i - last], chunk[last..i]);
                                        if (parseIntStrict(tmp[0 .. carry_n + (i - last)])) |vv| {
                                            if (vv < self.imin[col]) self.imin[col] = vv;
                                            if (vv > self.imax[col]) self.imax[col] = vv;
                                        }
                                    }
                                }
                            }
                        }
                        if (is_nl) {
                            self.rows += 1;
                            col = 0;
                        } else col += 1;
                        carry_len = 0;
                        carry_n = 0;
                        last = i + 1;
                    }
                }
                carry_len += got - last;
                if (col < self.ncols and self.isint[col]) {
                    const t = got - last;
                    if (carry_n + t <= carry_buf.len) {
                        @memcpy(carry_buf[carry_n..][0..t], chunk[last..got]);
                        carry_n += t;
                    } else carry_n = 0;
                }
                last = 0;
            }
            if (carry_len > 0 and col < self.ncols) {
                self.caps[col] += carry_len;
                if (self.isint[col]) {
                    if (parseIntStrict(carry_buf[0..carry_n])) |vv| {
                        if (vv < self.imin[col]) self.imin[col] = vv;
                        if (vv > self.imax[col]) self.imax[col] = vv;
                    }
                }
                self.rows += 1;
            }
        }
        fn run(self: *@This()) void {
            if (std.c.getenv("ZHDB_STATS_SCALAR") == null) {
                self.runVec();
                return;
            }
            var col: usize = 0;
            var seg: usize = 0;
            var cur: u64 = 0;
            var neg = false;
            var bad = false;
            var pos = self.start;
            while (pos < self.end) {
                const want = @min(self.buf.len, self.end - pos);
                const got = self.file.readPositionalAll(self.io, self.buf[0..want], pos) catch return;
                if (got == 0) break;
                for (self.buf[0..got]) |b| {
                    if (b == '\t' or b == '\n') {
                        if (col < self.ncols) {
                            self.caps[col] += seg;
                            if (self.isint[col] and !bad and seg > 0) {
                                if (cur <= 922337203685477580) {
                                    const v: i64 = if (neg) -@as(i64, @intCast(cur)) else @intCast(cur);
                                    if (v < self.imin[col]) self.imin[col] = v;
                                    if (v > self.imax[col]) self.imax[col] = v;
                                }
                            }
                        }
                        if (b == '\n') self.rows += 1;
                        col += 1;
                        if (b == '\n') col = 0;
                        seg = 0;
                        cur = 0;
                        neg = false;
                        bad = false;
                    } else {
                        seg += 1;
                        if (col < self.ncols and self.isint[col]) {
                            if (b >= '0' and b <= '9') {
                                if (cur <= 922337203685477580) cur = cur * 10 + (b - '0') else bad = true;
                            } else if (b == '-' and seg == 1) {
                                neg = true;
                            } else bad = true;
                        }
                    }
                }
                pos += got;
            }
            if (seg > 0) {
                if (col < self.ncols) {
                    self.caps[col] += seg;
                    if (self.isint[col] and !bad and cur <= 922337203685477580) {
                        const v: i64 = if (neg) -@as(i64, @intCast(cur)) else @intCast(cur);
                        if (v < self.imin[col]) self.imin[col] = v;
                        if (v > self.imax[col]) self.imax[col] = v;
                    }
                }
                self.rows += 1;
            }
        }
    };
    const approx = (size - hdr_end) / T;
    var bounds: [17]usize = undefined;
    bounds[0] = hdr_end;
    for (1..T) |i| {
        var b = hdr_end + i * approx;
        var win: [1 << 16]u8 = undefined;
        while (b < size) {
            const n = file.readPositionalAll(io, &win, b) catch 0;
            if (n == 0) break;
            if (std.mem.indexOfScalar(u8, win[0..n], '\n')) |k| {
                b += k + 1;
                break;
            }
            b += n;
        }
        bounds[i] = b;
    }
    bounds[T] = size;
    var workers: [16]W = undefined;
    var threads: [16]?std.Thread = undefined;
    var bufs: [16][]u8 = undefined;
    for (0..T) |i| {
        bufs[i] = try gpa.alloc(u8, 1 << 20);
        const local = try gpa.alloc(usize, defs.len);
        @memset(local, 0);
        const li = try gpa.alloc(bool, defs.len);
        @memcpy(li, isint);
        const lmin = try gpa.alloc(i64, defs.len);
        @memset(lmin, std.math.maxInt(i64));
        const lmax = try gpa.alloc(i64, defs.len);
        @memset(lmax, std.math.minInt(i64));
        workers[i] = .{ .file = file, .io = io, .buf = bufs[i], .start = bounds[i], .end = bounds[i + 1], .ncols = defs.len, .caps = local, .isint = li, .imin = lmin, .imax = lmax };
        threads[i] = null;
        threads[i] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, W.run, .{&workers[i]}) catch null;
        if (threads[i] == null) W.run(&workers[i]);
    }
    for (0..T) |i| if (threads[i]) |th| th.join();
    var rows: usize = 0;
    const part_starts = try gpa.alloc(usize, T + 1);
    const part_rows = try gpa.alloc(usize, T);
    const part_caps = try gpa.alloc(usize, T * defs.len);
    for (0..T + 1) |i| part_starts[i] = bounds[i];
    for (0..T) |i| {
        part_rows[i] = workers[i].rows;
        for (workers[i].caps, 0..) |v, k| {
            caps[k] += v;
            part_caps[i * defs.len + k] = v;
        }
        for (workers[i].imin, 0..) |v, k| if (v < imin[k]) {
            imin[k] = v;
        };
        for (workers[i].imax, 0..) |v, k| if (v > imax[k]) {
            imax[k] = v;
        };
        rows += workers[i].rows;
        gpa.free(workers[i].caps);
        gpa.free(workers[i].isint);
        gpa.free(workers[i].imin);
        gpa.free(workers[i].imax);
        gpa.free(bufs[i]);
    }
    return .{ .caps = caps, .rows = rows, .isint = isint, .imin = imin, .imax = imax, .nparts = T, .part_starts = part_starts, .part_rows = part_rows, .part_caps = part_caps };
}
const StrShard = struct {
    dl: engine_mod.columnar.DictLoad,
    lock: std.Io.Mutex = std.Io.Mutex.init,
};

const ShardedStr = struct {
    shards: []StrShard,
    io: std.Io,
    const ns: usize = 64;
    fn init(io: std.Io, gpa: std.mem.Allocator, rows_hint: usize, bytes_hint: usize) !ShardedStr {
        const shards = try gpa.alloc(StrShard, ns);
        const cap_hint = rows_hint / ns + 1024;
        const bh = bytes_hint / ns + 4096;
        for (shards) |*s| {
            s.* = .{ .dl = .{ .offs = try gpa.alloc(u32, cap_hint + 1), .bytes = try gpa.alloc(u8, bh), .ids = &.{}, .gpa = gpa } };
        }
        return .{ .shards = shards, .io = io };
    }
    fn intern(self: *ShardedStr, text: []const u8) !u32 {
        const h = engine_mod.columnar.DictLoad.hashOf(text);
        const idx: usize = h % ns;
        const s = &self.shards[idx];
        s.lock.lockUncancelable(self.io);
        defer s.lock.unlock(self.io);
        const local = try s.dl.intern(text);
        if (local >= (1 << 24)) return error.TooManySymbols;
        return (@as(u32, @intCast(idx)) << 24) | local;
    }
    const Finished = struct { offsets: []u32, bytes: []u8, cap: usize };
    fn finish(self: *ShardedStr, gpa: std.mem.Allocator, arena: std.mem.Allocator, nrows: usize, ids: []u32) !Finished {
        var ndv: usize = 0;
        var nbytes: usize = 0;
        for (self.shards) |sh| {
            ndv += sh.dl.ndv;
            nbytes += sh.dl.used;
        }
        const base = try gpa.alloc(u32, ns);
        defer gpa.free(base);
        var oi: usize = 0;
        for (self.shards, 0..) |*sh, si| {
            base[si] = @intCast(oi);
            oi += sh.dl.ndv;
        }
        // Shard-major ids: dense and contiguous, so the final dictionary can
        // be assembled in place while each shard's buffers are released.
        for (ids[0..nrows]) |*pid| {
            const si: usize = pid.* >> 24;
            pid.* = base[si] + (pid.* & 0xFFFFFF);
        }
        const offs = try arena.alloc(u32, ndv + 1);
        const bytes = try gpa.alloc(u8, nbytes + 1);
        offs[0] = 0;
        var bi: usize = 0;
        for (self.shards, 0..) |*sh, si| {
            for (0..sh.dl.ndv) |k| {
                const s0: usize = sh.dl.offs[k];
                const s1: usize = sh.dl.offs[k + 1];
                const str = sh.dl.bytes[s0..s1];
                @memcpy(bytes[bi .. bi + str.len], str);
                bi += str.len;
                offs[base[si] + k + 1] = @intCast(bi);
            }
            if (sh.dl.bytes.len > 0) gpa.free(sh.dl.bytes);
            if (sh.dl.offs.len > 0) gpa.free(sh.dl.offs);
            if (sh.dl.tab.len > 0) gpa.free(sh.dl.tab);
            sh.dl.bytes = &.{};
            sh.dl.offs = &.{};
            sh.dl.tab = &.{};
        }
        return .{ .offsets = offs, .bytes = bytes[0..bi], .cap = nbytes + 1 };
    }
    fn deinit(self: *ShardedStr, gpa: std.mem.Allocator) void {
        for (self.shards) |*s| {
            if (s.dl.tab.len > 0) gpa.free(s.dl.tab);
            if (s.dl.offs.len > 0) gpa.free(s.dl.offs);
            if (s.dl.bytes.len > 0) gpa.free(s.dl.bytes);
        }
        gpa.free(self.shards);
    }
};

const ShardRange = struct {
    io: std.Io,
    file: std.Io.File,
    gpa: std.mem.Allocator,
    ct: *engine_mod.columnar.Table,
    cols: []const engine_mod.columnar.Column,
    kinds: []const @TypeOf(engine_mod.mapType("int")),
    strs: []?*ShardedStr,
    ids: [][]u32,
    start: usize,
    end: usize,
    row_start: usize,
    part_rows: usize,
    nulls: []?[]u8 = &.{},
    err: ?anyerror = null,
};

fn shardNull(w: *ShardRange, ci: usize, lr: usize) !void {
    if (w.nulls[ci] == null) {
        const words = (w.part_rows + 7) / 8;
        const bits = try w.gpa.alloc(u8, @max(words, 1));
        @memset(bits, 0);
        w.nulls[ci] = bits;
    }
    w.nulls[ci].?[lr / 8] |= @as(u8, 1) << @intCast(lr % 8);
}

fn shardLine(w: *ShardRange, line0: []const u8, lr: usize) !void {
    const line = std.mem.trimEnd(u8, line0, "\r");
    if (line.len == 0) return;
    const ri = w.row_start + lr;
    var it = std.mem.splitScalar(u8, line, '\t');
    var ci: usize = 0;
    while (it.next()) |cell| : (ci += 1) {
        if (ci >= w.cols.len) break;
        const c = w.cols[ci];
        const is_null = (cell.len == 2 and cell[0] == '\\' and cell[1] == 'N') or (cell.len == 4 and std.ascii.eqlIgnoreCase(cell, "NULL"));
        if (c.kind == .str) {
            const id = try w.strs[ci].?.intern(if (is_null) "" else cell);
            w.ids[ci][ri] = id;
            if (is_null) try shardNull(w, ci, lr);
            continue;
        }
        var v: i64 = 0;
        var f: f64 = 0;
        var isf = false;
        if (!is_null) {
            const ty = w.kinds[ci];
            if (ty == .timestamp) {
                v = if (cell.len == 0) 0 else (datetime.parseTimestampLoose(cell) orelse 0);
            } else if (ty == .float) {
                f = std.fmt.parseFloat(f64, cell) catch 0;
                isf = true;
            } else {
                v = parseIntFast(cell);
            }
        } else try shardNull(w, ci, lr);
        switch (w.ct.data[ci]) {
            .ints => |arr| arr[ri] = v,
            .ints8 => |arr| arr[ri] = @intCast(v),
            .ints16 => |arr| arr[ri] = @intCast(v),
            .ints32 => |arr| arr[ri] = @intCast(v),
            .floats => |arr| arr[ri] = if (isf) f else @floatFromInt(v),
            .strs => {},
        }
    }
}

fn shardParse(w: *ShardRange) !void {
    const ncols = w.cols.len;
    w.nulls = try w.gpa.alloc(?[]u8, ncols);
    @memset(w.nulls, null);
    var buf = try w.gpa.alloc(u8, 4 << 20);
    defer w.gpa.free(buf);
    var fill: usize = 0;
    var pos = w.start;
    var lr: usize = 0;
    while (true) {
        if (fill == buf.len) {
            const nb = try w.gpa.alloc(u8, buf.len * 2);
            @memcpy(nb[0..fill], buf[0..fill]);
            w.gpa.free(buf);
            buf = nb;
        }
        const want = @min(buf.len - fill, w.end - pos);
        if (want > 0) {
            const got = try w.file.readPositionalAll(w.io, buf[fill .. fill + want], pos);
            if (got == 0 and fill == 0) break;
            pos += got;
            fill += got;
        }
        var si: usize = 0;
        while (true) {
            const rel = std.mem.indexOfScalar(u8, buf[si..fill], '\n') orelse break;
            try shardLine(w, buf[si .. si + rel], lr);
            lr += 1;
            si += rel + 1;
        }
        const rem = fill - si;
        if (rem > 0) std.mem.copyForwards(u8, buf[0..rem], buf[si..fill]);
        fill = rem;
        if (pos >= w.end) {
            if (fill > 0) {
                try shardLine(w, buf[0..fill], lr);
                lr += 1;
                fill = 0;
            }
            break;
        }
    }
}

fn loadFileColumnarSharded(io: std.Io, gpa: std.mem.Allocator, path: []const u8, tstats: TextStats, cols: []const engine_mod.columnar.Column, kinds: []const @TypeOf(engine_mod.mapType("int"))) !*engine_mod.columnar.Table {
    const T = tstats.nparts;
    const n = tstats.rows;
    const ncols = cols.len;
    if (T == 0) return error.NoParts;
    const ct = try engine_mod.columnar.Table.buildEmpty(gpa, cols, n + 1, null, tstats.isint, tstats.imin, tstats.imax);
    errdefer ct.destroy(gpa);
    const a = ct.arena.allocator();
    const strs = try gpa.alloc(?*ShardedStr, ncols);
    @memset(strs, null);
    const ids = try gpa.alloc([]u32, ncols);
    @memset(ids, &.{});
    var freed = false;
    defer if (!freed) {
        for (strs) |sp| if (sp) |sh| {
            sh.deinit(gpa);
            gpa.destroy(sh);
        };
        gpa.free(strs);
        gpa.free(ids);
    };
    for (cols, 0..) |c, ci| {
        if (c.kind != .str) continue;
        const sh = try gpa.create(ShardedStr);
        sh.* = try ShardedStr.init(io, gpa, n, tstats.caps[ci]);
        strs[ci] = sh;
        ids[ci] = try a.alloc(u32, n);
    }
    const bases = try gpa.alloc(usize, T);
    defer gpa.free(bases);
    var acc: usize = 0;
    for (0..T) |r| {
        bases[r] = acc;
        acc += tstats.part_rows[r];
    }
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const ws = try gpa.alloc(ShardRange, T);
    defer gpa.free(ws);
    const ths = try gpa.alloc(?std.Thread, T);
    defer gpa.free(ths);
    for (0..T) |r| {
        ws[r] = .{ .io = io, .file = file, .gpa = gpa, .ct = ct, .cols = cols, .kinds = kinds, .strs = strs, .ids = ids, .start = tstats.part_starts[r], .end = tstats.part_starts[r + 1], .row_start = bases[r], .part_rows = tstats.part_rows[r] };
        ths[r] = std.Thread.spawn(.{ .stack_size = 8 << 20 }, struct {
            fn run(w: *ShardRange) void {
                shardParse(w) catch |e| {
                    w.err = e;
                };
            }
        }.run, .{&ws[r]}) catch null;
        if (ths[r] == null) shardParse(&ws[r]) catch |e| {
            ws[r].err = e;
        };
    }
    for (0..T) |r| if (ths[r]) |th| th.join();
    var ferr: ?anyerror = null;
    for (ws) |w| if (w.err) |e| {
        ferr = e;
    };
    if (ferr) |e| {
        for (ws) |*w| if (w.nulls.len > 0) {
            for (w.nulls) |m| if (m) |b| gpa.free(b);
            gpa.free(w.nulls);
        };
        return e;
    }
    ct.nrows = n;
    ct.row_cap = n + 1;
    for (cols, 0..) |c, ci| {
        if (c.kind != .str) continue;
        const sh = strs[ci].?;
        const f = try sh.finish(gpa, a, n, ids[ci]);
        ct.data[ci] = .{ .strs = .{ .offsets = f.offsets, .bytes = f.bytes, .dict_ids = ids[ci], .bytes_owner = gpa, .bytes_cap = f.cap } };
        const ndv = f.offsets.len - 1;
        const first = try a.alloc(u32, ndv);
        @memset(first, std.math.maxInt(u32));
        var counts: []u32 = &.{};
        if (ndv <= 2_000_000) {
            counts = try a.alloc(u32, ndv);
            @memset(counts, 0);
            for (ids[ci], 0..) |id, ri| {
                if (first[id] == std.math.maxInt(u32)) first[id] = @intCast(ri);
                counts[id] += 1;
            }
        } else {
            for (ids[ci], 0..) |id, ri| {
                if (first[id] == std.math.maxInt(u32)) first[id] = @intCast(ri);
            }
        }
        var rank: []u32 = &.{};
        var byrank: []u32 = &.{};
        if (ndv > 1 and ndv <= 100_000) {
            const ord = try a.alloc(u32, ndv);
            const rk = try a.alloc(u32, ndv);
            for (ord, 0..) |*o, i| o.* = @intCast(i);
            const Ctx = struct {
                offs: []const u32,
                bytes: []const u8,
                fn less(ctx: @This(), x: u32, y: u32) bool {
                    return std.mem.order(u8, ctx.bytes[ctx.offs[x]..ctx.offs[x + 1]], ctx.bytes[ctx.offs[y]..ctx.offs[y + 1]]) == .lt;
                }
            };
            std.mem.sort(u32, ord, Ctx{ .offs = f.offsets, .bytes = f.bytes }, Ctx.less);
            for (ord, 0..) |id, pos| rk[id] = @intCast(pos);
            rank = rk;
            byrank = ord;
        }
        ct.enc[ci] = .{ .ids = ids[ci], .first = first, .counts = counts, .rank = rank, .byrank = byrank };
        sh.deinit(gpa);
        gpa.destroy(sh);
        strs[ci] = null;
    }
    freed = true;
    gpa.free(strs);
    gpa.free(ids);
    for (0..ncols) |ci| {
        var any = false;
        for (ws) |w| if (w.nulls.len > ci and w.nulls[ci] != null) {
            any = true;
            break;
        };
        if (!any) continue;
        const bits = try a.alloc(u8, (n + 7) / 8);
        @memset(bits, 0xff);
        for (ws) |w| {
            if (w.nulls.len <= ci or w.nulls[ci] == null) continue;
            const lb = w.nulls[ci].?;
            for (0..w.part_rows) |i| {
                if (((lb[i / 8] >> @intCast(i % 8)) & 1) != 0) {
                    const ri = w.row_start + i;
                    bits[ri / 8] &= ~(@as(u8, 1) << @intCast(ri % 8));
                }
            }
        }
        ct.valid[ci] = bits;
    }
    for (ws) |*w| {
        if (w.nulls.len > 0) {
            for (w.nulls) |m| if (m) |b| gpa.free(b);
            gpa.free(w.nulls);
        }
    }
    try ct.finalizeLoad();
    return ct;
}


const fused_block_rows: usize = 8192;

fn encodeIntValsBlock(vals: []const i64, alloc: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
    var mn: i64 = vals[0];
    var mx: i64 = vals[0];
    for (vals) |v| {
        mn = @min(mn, v);
        mx = @max(mx, v);
    }
    const du: u64 = @as(u64, @bitCast(mx)) -% @as(u64, @bitCast(mn));
    const w: u8 = if (du == 0) 0 else @intCast(64 - @clz(du));
    try appendBytesMain(out, alloc, &@as(u32, @intCast(vals.len)));
    try appendBytesMain(out, alloc, &mn);
    try appendBytesMain(out, alloc, &mx);
    if (w <= 32) {
        const enc: u8 = if (w == 0) 64 else w;
        try appendBytesMain(out, alloc, &enc);
        var data = std.ArrayList(u8).empty;
        defer data.deinit(alloc);
        if (w > 0) {
            var acc: u64 = 0;
            var nbits: u32 = 0;
            for (vals) |v| {
                const d: u64 = @as(u64, @bitCast(v)) -% @as(u64, @bitCast(mn));
                acc |= d << @intCast(nbits);
                nbits += w;
                while (nbits >= 8) {
                    try data.append(alloc, @truncate(acc));
                    acc >>= 8;
                    nbits -= 8;
                }
            }
            if (nbits > 0) try data.append(alloc, @truncate(acc));
        }
        try appendBytesMain(out, alloc, &@as(u32, @intCast(data.items.len)));
        try out.appendSlice(alloc, data.items);
    } else {
        const enc: u8 = 0;
        try appendBytesMain(out, alloc, &enc);
        const tmp = try alloc.alloc(i64, vals.len);
        defer alloc.free(tmp);
        @memcpy(tmp, vals);
        try appendBytesMain(out, alloc, &@as(u32, @intCast(tmp.len * 8)));
        try out.appendSlice(alloc, std.mem.sliceAsBytes(tmp));
    }
}

fn encodeFloatValsBlock(vals: []const f64, alloc: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
    try appendBytesMain(out, alloc, &@as(u32, @intCast(vals.len)));
    const zero: i64 = 0;
    try appendBytesMain(out, alloc, &zero);
    try appendBytesMain(out, alloc, &zero);
    const enc: u8 = 0;
    try appendBytesMain(out, alloc, &enc);
    try appendBytesMain(out, alloc, &@as(u32, @intCast(vals.len * 8)));
    try out.appendSlice(alloc, std.mem.sliceAsBytes(vals));
}

fn appendBytesMain(out: *std.ArrayList(u8), alloc: std.mem.Allocator, v: anytype) !void {
    try out.appendSlice(alloc, std.mem.asBytes(v));
}

const FusedPart = struct {
    io: std.Io,
    file: std.Io.File,
    gpa: std.mem.Allocator,
    cols: []const engine_mod.columnar.Column,
    kinds: []const @TypeOf(engine_mod.mapType("int")),
    strs: []?*ShardedStr,
    idbufs: []std.ArrayList(u32),
    num_bufs: []std.ArrayList(u8),
    nulls: []?[]u8,
    ncols: usize,
    nparts: usize,
    part: usize,
    start: usize,
    end: usize,
    est_rows: usize,
    rows: usize = 0,
    err: ?anyerror = null,

    fn run(w: *FusedPart) void {
        w.parse() catch |e| {
            w.err = e;
        };
    }

    fn parse(w: *FusedPart) !void {
        const ncols = w.ncols;
        const istage = try w.gpa.alloc(i64, ncols * fused_block_rows);
        defer w.gpa.free(istage);
        const fstage = try w.gpa.alloc(f64, ncols * fused_block_rows);
        defer w.gpa.free(fstage);
        var buf = try w.gpa.alloc(u8, 4 << 20);
        defer w.gpa.free(buf);
        var fill: usize = 0;
        var pos = w.start;
        var lr: usize = 0;
        var blk: usize = 0;
        while (true) {
            if (fill == buf.len) {
                const nb = try w.gpa.alloc(u8, buf.len * 2);
                @memcpy(nb[0..fill], buf[0..fill]);
                w.gpa.free(buf);
                buf = nb;
            }
            const want = @min(buf.len - fill, w.end - pos);
            if (want > 0) {
                const got = try w.file.readPositionalAll(w.io, buf[fill .. fill + want], pos);
                if (got == 0 and fill == 0) break;
                pos += got;
                fill += got;
            }
            var si: usize = 0;
            while (true) {
                const rel = std.mem.indexOfScalar(u8, buf[si..fill], '\n') orelse break;
                try w.line(buf[si .. si + rel], lr, blk, istage, fstage);
                lr += 1;
                blk += 1;
                if (blk == fused_block_rows) {
                    try w.flushBlocks(blk, istage, fstage);
                    blk = 0;
                }
                si += rel + 1;
            }
            const rem = fill - si;
            if (rem > 0) std.mem.copyForwards(u8, buf[0..rem], buf[si..fill]);
            fill = rem;
            if (pos >= w.end) {
                if (fill > 0) {
                    try w.line(buf[0..fill], lr, blk, istage, fstage);
                    lr += 1;
                    blk += 1;
                    fill = 0;
                    if (blk == fused_block_rows) {
                        try w.flushBlocks(blk, istage, fstage);
                        blk = 0;
                    }
                }
                break;
            }
        }
        if (blk > 0) try w.flushBlocks(blk, istage, fstage);
        w.rows = lr;
    }

    fn setNull(w: *FusedPart, ci: usize, lr: usize) !void {
        const slot = ci * w.nparts + w.part;
        if (w.nulls[slot] == null) {
            const words = (w.est_rows + 1024 + 7) / 8 + 8;
            const b = try w.gpa.alloc(u8, words);
            @memset(b, 0xff);
            w.nulls[slot] = b;
        }
        const b = &w.nulls[slot].?;
        if (lr / 8 >= b.*.len) {
            const nlen = @max(b.*.len * 2, lr / 8 + 8);
            const nb = try w.gpa.alloc(u8, nlen);
            @memset(nb, 0xff);
            @memcpy(nb[0..b.*.len], b.*);
            w.gpa.free(b.*);
            b.* = nb;
        }
        b.*[lr / 8] &= ~(@as(u8, 1) << @intCast(lr % 8));
    }

    fn line(w: *FusedPart, text0: []const u8, lr: usize, blk: usize, istage: []i64, fstage: []f64) !void {
        const text = std.mem.trimEnd(u8, text0, "\r");
        var ci: usize = 0;
        var p: usize = 0;
        const ncols = w.ncols;
        while (ci < ncols) {
            const tab = std.mem.indexOfScalarPos(u8, text, p, '\t') orelse text.len;
            const cell = text[p..tab];
            const is_null = (cell.len == 2 and cell[0] == '\\' and cell[1] == 'N') or (cell.len == 4 and std.ascii.eqlIgnoreCase(cell, "NULL"));
            if (is_null) try w.setNull(ci, lr);
            switch (w.cols[ci].kind) {
                .str => {
                    const id = try w.strs[ci].?.intern(if (is_null) "" else cell);
                    try w.idbufs[ci * w.nparts + w.part].append(w.gpa, id);
                },
                .int => {
                    var v: i64 = 0;
                    if (!is_null) {
                        const ty = w.kinds[ci];
                        if (ty == .timestamp) {
                            v = if (cell.len == 0) 0 else (datetime.parseTimestampLoose(cell) orelse 0);
                        } else {
                            v = parseIntFast(cell);
                        }
                    }
                    istage[ci * fused_block_rows + blk] = v;
                },
                .float => {
                    var f: f64 = 0;
                    if (!is_null) f = std.fmt.parseFloat(f64, cell) catch 0;
                    fstage[ci * fused_block_rows + blk] = f;
                },
            }
            ci += 1;
            p = tab + 1;
            if (tab == text.len) break;
        }
    }

    fn flushBlocks(w: *FusedPart, rows: usize, istage: []i64, fstage: []f64) !void {
        for (w.cols, 0..) |c, ci| {
            const slot = ci * w.nparts + w.part;
            switch (c.kind) {
                .int => try encodeIntValsBlock(istage[ci * fused_block_rows .. ci * fused_block_rows + rows], w.gpa, &w.num_bufs[slot]),
                .float => try encodeFloatValsBlock(fstage[ci * fused_block_rows .. ci * fused_block_rows + rows], w.gpa, &w.num_bufs[slot]),
                .str => {},
            }
        }
    }
};

const FusedStrEnc = struct {
    ids: []const u32,
    w: u8,
    bufs: []std.ArrayList(u8),
    start: usize,
    stride: usize,
    alloc: std.mem.Allocator,
    err: *std.atomic.Value(usize),
    fn run(e: *@This()) void {
        var bi = e.start;
        while (bi < e.bufs.len) : (bi += e.stride) {
            const r0 = bi * fused_block_rows;
            const r1 = @min(r0 + fused_block_rows, e.ids.len);
            encodeFusedStrBlock(e.ids[r0..r1], e.w, e.alloc, &e.bufs[bi]) catch |er| {
                _ = e.err.cmpxchgStrong(0, @intFromError(er), .seq_cst, .seq_cst);
                return;
            };
        }
    }
};

fn encodeFusedStrBlock(ids: []const u32, w: u8, alloc: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
    var bits = std.ArrayList(u8).empty;
    defer bits.deinit(alloc);
    if (w > 0) {
        var acc: u64 = 0;
        var nbits: u32 = 0;
        for (ids) |id| {
            acc |= @as(u64, id) << @intCast(nbits);
            nbits += w;
            while (nbits >= 8) {
                try bits.append(alloc, @truncate(acc));
                acc >>= 8;
                nbits -= 8;
            }
        }
        if (nbits > 0) try bits.append(alloc, @truncate(acc));
    }
    try appendBytesMain(out, alloc, &@as(u32, @intCast(ids.len)));
    try appendBytesMain(out, alloc, &w);
    if (std.c.getenv("ZHDB_NO_BLKCOMP") == null) {
        if (try columnar_mod.Table.deflateForSave(alloc, bits.items)) |c| {
            defer alloc.free(c);
            if (c.len + 4 < bits.items.len) {
                const one: u8 = 1;
                try appendBytesMain(out, alloc, &one);
                try appendBytesMain(out, alloc, &@as(u32, @intCast(c.len + 4)));
                try appendBytesMain(out, alloc, &@as(u32, @intCast(bits.items.len)));
                try out.appendSlice(alloc, c);
                return;
            }
        }
    }
    const zero: u8 = 0;
    try appendBytesMain(out, alloc, &zero);
    try appendBytesMain(out, alloc, &@as(u32, @intCast(bits.items.len)));
    try out.appendSlice(alloc, bits.items);
}

const DictChunk = struct {
    soffs: []const u32,
    bytes: []const u8,
    start: usize,
    end: usize,
    out: []u8 = &.{},
    ulen: usize = 0,
    err: ?anyerror = null,
    fn run(c: *DictChunk) void {
        c.encode() catch |e| {
            c.err = e;
        };
    }
    fn encode(c: *DictChunk) !void {
        const alloc = std.heap.smp_allocator;
        var aw: std.Io.Writer.Allocating = try .initCapacity(alloc, 1 << 16);
        errdefer aw.deinit();
        var win: [std.compress.flate.max_window_len]u8 = undefined;
        var comp = try std.compress.flate.Compress.init(&aw.writer, &win, .raw, .level_1);
        var prev = std.ArrayList(u8).empty;
        defer prev.deinit(alloc);
        var ulen: usize = 0;
        for (c.start..c.end) |id| {
            const key = c.bytes[c.soffs[id]..c.soffs[id + 1]];
            var p2: usize = 0;
            const lim = @min(prev.items.len, key.len);
            while (p2 < lim and prev.items[p2] == key[p2]) p2 += 1;
            try writeVarintTo(&comp.writer, p2);
            try writeVarintTo(&comp.writer, key.len - p2);
            try comp.writer.writeAll(key[p2..]);
            ulen += varlenLen(p2) + varlenLen(key.len - p2) + (key.len - p2);
            try prev.resize(alloc, key.len);
            @memcpy(prev.items, key);
        }
        try comp.finish();
        c.out = try aw.toOwnedSlice();
        c.ulen = ulen;
    }
};

fn varlenLen(v0: usize) u64 {
    var v = v0;
    var n: u64 = 1;
    while (v >= 0x80) : (v >>= 7) n += 1;
    return n;
}

fn writeVarintTo(w: *std.Io.Writer, v0: usize) !void {
    var v = v0;
    while (true) {
        var b: u8 = @intCast(v & 0x7f);
        v >>= 7;
        if (v != 0) b |= 0x80;
        try w.writeAll(&[_]u8{b});
        if (v == 0) break;
    }
}

const FusedOut = struct {
    file: std.Io.File,
    io: std.Io,
    pos: u64 = 0,
    fn write(self: *FusedOut, bytes: []const u8) !void {
        try self.file.writeStreamingAll(self.io, bytes);
        self.pos += bytes.len;
    }
};

fn loadFileFusedToSnapshot(io: std.Io, gpa: std.mem.Allocator, src: []const u8, dst: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const hf = try std.Io.Dir.cwd().openFile(io, src, .{});
    var hbuf: [1 << 20]u8 = undefined;
    const hn = try hf.readPositionalAll(io, &hbuf, 0);
    hf.close(io);
    const nl = std.mem.indexOfScalar(u8, hbuf[0..hn], '\n') orelse return error.BadHeader;
    const schema_line = if (std.mem.startsWith(u8, hbuf[0..nl], "#schema:")) hbuf["#schema:".len..nl] else return error.BadHeader;
    const defs = try parseSchemaDefs(a, schema_line);
    const hdr_end = nl + 1;
    const bf = try std.Io.Dir.cwd().openFile(io, src, .{});
    const fsize: usize = @intCast((try bf.stat(io)).size);
    const nparts: usize = 16;
    const starts = try gpa.alloc(usize, nparts + 1);
    defer gpa.free(starts);
    starts[0] = hdr_end;
    starts[nparts] = fsize;
    if (fsize > hdr_end) {
        const span = (fsize - hdr_end) / nparts;
        for (1..nparts) |i| {
            var b = hdr_end + i * span;
            var win: [1 << 16]u8 = undefined;
            while (b < fsize) {
                const n2 = bf.readPositionalAll(io, &win, b) catch 0;
                if (n2 == 0) break;
                if (std.mem.indexOfScalar(u8, win[0..n2], '\n')) |k| {
                    b += k + 1;
                    break;
                }
                b += n2;
            }
            starts[i] = @min(b, fsize);
        }
        for (1..nparts + 1) |i| {
            if (starts[i] < starts[i - 1]) starts[i] = starts[i - 1];
        }
    } else {
        for (1..nparts) |i| starts[i] = hdr_end;
    }
    const ests = try gpa.alloc(usize, nparts);
    defer gpa.free(ests);
    var est_total: usize = 0;
    for (0..nparts) |pi| {
        const s0 = starts[pi];
        const s1 = starts[pi + 1];
        const len = s1 - s0;
        var est = len / 300 + 1024;
        if (len > 0) {
            var win: [1 << 16]u8 = undefined;
            const n2 = bf.readPositionalAll(io, &win, s0) catch 0;
            var lines: usize = 0;
            for (win[0..n2]) |b| if (b == '\n') {
                lines += 1;
            };
            if (lines > 0) {
                const avg = n2 / lines;
                est = len / @max(avg, 20) + 4096;
            }
        }
        ests[pi] = est;
        est_total += est;
    }
    bf.close(io);
    logRss(io, "fused-after-stats");

    const ncols = defs.len;
    const cols = try a.alloc(engine_mod.columnar.Column, ncols);
    const kinds = try a.alloc(@TypeOf(engine_mod.mapType("int")), ncols);
    for (defs, 0..) |d, ci| {
        kinds[ci] = engine_mod.mapType(d.type_name);
        cols[ci] = .{ .name = d.name, .kind = switch (kinds[ci]) {
            .int, .boolean, .timestamp => .int,
            .float => .float,
            else => .str,
        } };
    }
    const strs = try a.alloc(?*ShardedStr, ncols);
    @memset(strs, null);
    for (cols, 0..) |c, ci| {
        if (c.kind != .str) continue;
        const sh = try gpa.create(ShardedStr);
        sh.* = try ShardedStr.init(io, gpa, est_total, 0);
        strs[ci] = sh;
    }
    const idbufs = try gpa.alloc(std.ArrayList(u32), ncols * nparts);
    defer gpa.free(idbufs);
    for (idbufs) |*b| b.* = .empty;
    for (0..nparts) |pi| {
        for (cols, 0..) |c, ci| {
            if (c.kind == .str) try idbufs[ci * nparts + pi].ensureTotalCapacity(gpa, ests[pi] + 1024);
        }
    }
    const num_bufs = try gpa.alloc(std.ArrayList(u8), ncols * nparts);
    defer gpa.free(num_bufs);
    for (num_bufs) |*b| b.* = .empty;
    for (0..nparts) |pi| {
        for (cols, 0..) |c, ci| {
            if (c.kind == .str) continue;
            try num_bufs[ci * nparts + pi].ensureTotalCapacity(gpa, ests[pi] * 8 + 4096);
        }
    }
    const nulls = try gpa.alloc(?[]u8, ncols * nparts);
    @memset(nulls, null);
    const part_rows = try gpa.alloc(usize, nparts);
    defer gpa.free(part_rows);
    @memset(part_rows, 0);
    const base = try gpa.alloc(usize, nparts);
    defer gpa.free(base);
    @memset(base, 0);

    const file = try std.Io.Dir.cwd().openFile(io, src, .{});
    defer file.close(io);
    const ws = try gpa.alloc(FusedPart, nparts);
    defer gpa.free(ws);
    const ths = try gpa.alloc(?std.Thread, nparts);
    defer gpa.free(ths);
    for (0..nparts) |pi| {
        ws[pi] = .{ .io = io, .file = file, .gpa = gpa, .cols = cols, .kinds = kinds, .strs = strs, .idbufs = idbufs, .num_bufs = num_bufs, .nulls = nulls, .ncols = ncols, .nparts = nparts, .part = pi, .start = starts[pi], .end = starts[pi + 1], .est_rows = ests[pi] };
        ths[pi] = std.Thread.spawn(.{ .stack_size = 8 << 20 }, FusedPart.run, .{&ws[pi]}) catch null;
        if (ths[pi] == null) ws[pi].run();
    }
    for (ths) |mth| if (mth) |th| th.join();
    var ferr: ?anyerror = null;
    for (ws) |w| if (w.err) |e| {
        ferr = e;
    };
    if (ferr) |e| return e;
    var nrows: usize = 0;
    for (0..nparts) |pi| {
        part_rows[pi] = ws[pi].rows;
        nrows += part_rows[pi];
    }
    {
        var acc: usize = 0;
        for (0..nparts) |pi| {
            base[pi] = acc;
            acc += part_rows[pi];
        }
    }
    const ids = try a.alloc([]u32, ncols);
    @memset(ids, &.{});
    for (cols, 0..) |c, ci| {
        if (c.kind != .str) continue;
        ids[ci] = try gpa.alloc(u32, nrows);
        var off: usize = 0;
        for (0..nparts) |pi| {
            const b = &idbufs[ci * nparts + pi];
            @memcpy(ids[ci][off .. off + b.items.len], b.items);
            off += b.items.len;
            b.deinit(gpa);
            b.* = .empty;
        }
        if (off != nrows) return error.BadPartRows;
    }
    logRss(io, "fused-after-parse");

    // Merge null bitmaps.
    const valid = try gpa.alloc(?[]u8, ncols);
    defer gpa.free(valid);
    @memset(valid, null);
    const has_null = try a.alloc(bool, ncols);
    @memset(has_null, false);
    const words = (nrows + 7) / 8;
    for (0..ncols) |ci| {
        var any = false;
        for (0..nparts) |pi| {
            if (nulls[ci * nparts + pi] != null) {
                any = true;
                break;
            }
        }
        if (!any) continue;
        has_null[ci] = true;
        const bits = try gpa.alloc(u8, words);
        @memset(bits, 0xff);
        for (0..nparts) |pi| {
            const nb = nulls[ci * nparts + pi] orelse continue;
            const pr = part_rows[pi];
            const rb = base[pi];
            for (0..pr) |i| {
                if (((nb[i / 8] >> @intCast(i % 8)) & 1) == 0) {
                    const ri = rb + i;
                    bits[ri / 8] &= ~(@as(u8, 1) << @intCast(ri % 8));
                }
            }
        }
        valid[ci] = bits;
    }

    // Finish string dictionaries (dense ids) and free interner shards.
    const soffs = try a.alloc([]u32, ncols);
    const sbytes = try a.alloc([]u8, ncols);
    const sndv = try a.alloc(usize, ncols);
    for (cols, 0..) |c, ci| {
        if (c.kind != .str) continue;
        const sh = strs[ci].?;
        const f = try sh.finish(gpa, gpa, nrows, ids[ci]);
        soffs[ci] = f.offsets;
        sbytes[ci] = f.bytes;
        sndv[ci] = f.offsets.len - 1;
        sh.deinit(gpa);
        gpa.destroy(sh);
        strs[ci] = null;
    }
    logRss(io, "fused-after-dict");

    // Write the snapshot: header, null masks, then columns in order.
    const out = try std.Io.Dir.cwd().createFile(io, dst, .{});
    defer out.close(io);
    var wout = FusedOut{ .file = out, .io = io };
    var hdr = std.ArrayList(u8).empty;
    defer hdr.deinit(gpa);
    try hdr.appendSlice(gpa, "ZDB1");
    try appendBytesMain(&hdr, gpa, &@as(u32, 11));
    try appendBytesMain(&hdr, gpa, &@as(u64, @intCast(nrows)));
    try appendBytesMain(&hdr, gpa, &@as(u32, @intCast(ncols)));
    for (cols, 0..) |c, ci| {
        try appendBytesMain(&hdr, gpa, &@as(u16, @intCast(c.name.len)));
        try hdr.appendSlice(gpa, c.name);
        const k: u8 = switch (c.kind) {
            .int => 0,
            .float => 1,
            .str => 2,
        };
        try appendBytesMain(&hdr, gpa, &k);
        const hn2: u8 = if (has_null[ci]) 1 else 0;
        try appendBytesMain(&hdr, gpa, &hn2);
    }
    for (0..ncols) |ci| {
        if (valid[ci]) |vb| try hdr.appendSlice(gpa, vb[0..words]);
    }
    try wout.write(hdr.items);

    const nt: usize = 16;
    for (cols, 0..) |c, ci| {
        var head = std.ArrayList(u8).empty;
        defer head.deinit(gpa);
        if (c.kind == .str) {
            const w: u8 = if (sndv[ci] <= 1) 0 else @intCast(32 - @clz(@as(u32, @intCast(sndv[ci] - 1))));
            const nblocks = (nrows + fused_block_rows - 1) / fused_block_rows;
            try appendBytesMain(&head, gpa, &@as(u32, @intCast(nblocks)));
            const one: u8 = 1;
            try appendBytesMain(&head, gpa, &one);
            try appendBytesMain(&head, gpa, &@as(u32, @intCast(sndv[ci])));
            const nchunks: usize = @min(nt, @max(@as(usize, 1), (sndv[ci] + 499_999) / 500_000));
            try appendBytesMain(&head, gpa, &@as(u32, @intCast(nchunks)));
            try appendBytesMain(&head, gpa, &@as(u64, @intCast(sbytes[ci].len)));
            try wout.write(head.items);
            const chunks = try gpa.alloc(DictChunk, nchunks);
            defer gpa.free(chunks);
            const cths = try gpa.alloc(?std.Thread, nchunks);
            defer gpa.free(cths);
            for (0..nchunks) |k| {
                const s0 = k * sndv[ci] / nchunks;
                const s1 = (k + 1) * sndv[ci] / nchunks;
                chunks[k] = .{ .soffs = soffs[ci], .bytes = sbytes[ci], .start = s0, .end = s1 };
                cths[k] = std.Thread.spawn(.{ .stack_size = 4 << 20 }, DictChunk.run, .{&chunks[k]}) catch null;
                if (cths[k] == null) chunks[k].run();
            }
            for (cths) |mth| if (mth) |th| th.join();
            var cerr: ?anyerror = null;
            for (chunks) |ch| if (ch.err) |e| {
                cerr = e;
            };
            if (cerr) |e| return e;
            for (chunks) |*ch| {
                var hd: [5]u8 = undefined;
                hd[0] = 1;
                std.mem.writeInt(u32, hd[1..5], @intCast(ch.ulen), .little);
                try wout.write(&hd);
                var cl: [4]u8 = undefined;
                std.mem.writeInt(u32, &cl, @intCast(ch.out.len), .little);
                try wout.write(&cl);
                try wout.write(ch.out);
                std.heap.smp_allocator.free(ch.out);
                ch.out = &.{};
            }
            gpa.free(sbytes[ci]);
            sbytes[ci] = &.{};
            const bufs = try gpa.alloc(std.ArrayList(u8), nblocks);
            defer {
                for (bufs) |*b| b.deinit(gpa);
                gpa.free(bufs);
            }
            for (bufs) |*b| b.* = .empty;
            const errv = try gpa.create(std.atomic.Value(usize));
            defer gpa.destroy(errv);
            errv.* = std.atomic.Value(usize).init(0);
            const nth = @min(nt, @max(nblocks, 1));
            const ews = try gpa.alloc(FusedStrEnc, nth);
            defer gpa.free(ews);
            const eths = try gpa.alloc(?std.Thread, nth);
            defer gpa.free(eths);
            for (0..nth) |ti| {
                ews[ti] = .{ .ids = ids[ci], .w = w, .bufs = bufs, .start = ti, .stride = nth, .alloc = gpa, .err = errv };
                eths[ti] = std.Thread.spawn(.{ .stack_size = 8 << 20 }, FusedStrEnc.run, .{&ews[ti]}) catch null;
                if (eths[ti] == null) ews[ti].run();
            }
            for (eths) |mth| if (mth) |th| th.join();
            if (errv.load(.seq_cst) != 0) return @errorFromInt(@as(u16, @intCast(errv.load(.seq_cst))));
            for (bufs[0..nblocks]) |*b| {
                if (b.items.len > 0) try wout.write(b.items);
                b.clearRetainingCapacity();
            }
        } else {
            var nb: usize = 0;
            for (0..nparts) |pi| nb += (part_rows[pi] + fused_block_rows - 1) / fused_block_rows;
            try appendBytesMain(&head, gpa, &@as(u32, @intCast(nb)));
            try wout.write(head.items);
            for (0..nparts) |pi| {
                const b = &num_bufs[ci * nparts + pi];
                if (b.items.len > 0) try wout.write(b.items);
                b.clearRetainingCapacity();
            }
        }
    }
    var tail: [5]u8 = .{ 0, 0, 0, 0, 0 };
    try wout.write(&tail);
    const st = try out.stat(io);
    std.debug.print("fused snapshot {s}: {d} rows, {d} cols, {d} bytes\n", .{ dst, nrows, ncols, st.size });
    logRss(io, "fused-done");
}

fn loadFileColumnarOnePass2(engine: *engine_mod.Engine, io: std.Io, gpa: std.mem.Allocator, path: []const u8, defs: anytype) !void {
    const ncols = defs.len;
    const cols = try gpa.alloc(engine_mod.columnar.Column, ncols);
    defer gpa.free(cols);
    const kinds = try gpa.alloc(@TypeOf(engine_mod.mapType("int")), ncols);
    defer gpa.free(kinds);
    const isint = try gpa.alloc(bool, ncols);
    defer gpa.free(isint);
    for (defs, 0..) |d, i| {
        kinds[i] = engine_mod.mapType(d.type_name);
        cols[i] = .{ .name = d.name, .kind = switch (kinds[i]) {
            .int, .boolean => .int,
            .float => .float,
            else => .str,
        } };
        isint[i] = cols[i].kind == .int;
    }
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const size: usize = @intCast((try file.stat(io)).size);
    var probe: [1 << 16]u8 = undefined;
    const hdr_n = try file.readPositionalAll(io, &probe, 0);
    const nl0 = std.mem.indexOfScalar(u8, probe[0..hdr_n], '\n') orelse return error.BadHeader;
    const hdr_end: usize = nl0 + 1;
    const smin = try gpa.alloc(i64, ncols);
    defer gpa.free(smin);
    const smax = try gpa.alloc(i64, ncols);
    defer gpa.free(smax);
    @memset(smin, std.math.maxInt(i64));
    @memset(smax, std.math.minInt(i64));
    var avg_row: usize = 440;
    {
        const sample_end = @min(size, hdr_end + (64 << 20));
        var pos = hdr_end;
        var line = std.ArrayList(u8).empty;
        defer line.deinit(gpa);
        var buf: [1 << 20]u8 = undefined;
        var rows: usize = 0;
        while (pos < sample_end) {
            const want = @min(buf.len, sample_end - pos);
            const got = try file.readPositionalAll(io, buf[0..want], pos);
            if (got == 0) break;
            pos += got;
            for (buf[0..got]) |b| {
                if (b == '\n') {
                    if (line.items.len > 0) {
                        var ci: usize = 0;
                        var it = std.mem.splitScalar(u8, line.items, '\t');
                        while (it.next()) |cell| : (ci += 1) {
                            if (ci >= ncols) break;
                            if (kinds[ci] == .int) {
                                const v = parseIntFast(cell);
                                if (v < smin[ci]) smin[ci] = v;
                                if (v > smax[ci]) smax[ci] = v;
                            }
                        }
                        rows += 1;
                        line.clearRetainingCapacity();
                    }
                } else if (b != '\r') try line.append(gpa, b);
            }
        }
        if (line.items.len > 0) rows += 1;
        if (rows == 0) return error.BadHeader;
        avg_row = @max((pos - hdr_end) / rows, 32);
    }
    // The head of the file is not representative (SearchPhrase density
    // changes), so estimate the global row length from 32 spread windows.
    {
        const total = size - hdr_end;
        const win: usize = 4 << 20;
        const nsamp: usize = 32;
        var bytes_seen: usize = 0;
        var nls: usize = 0;
        var mbuf: [1 << 20]u8 = undefined;
        var k: usize = 0;
        while (k < nsamp) : (k += 1) {
            const off = hdr_end + total * k / nsamp;
            const end = @min(off + win, size);
            var p2 = off;
            while (p2 < end) {
                const want = @min(mbuf.len, end - p2);
                const got = try file.readPositionalAll(io, mbuf[0..want], p2);
                if (got == 0) break;
                p2 += got;
                bytes_seen += got;
                for (mbuf[0..got]) |b| {
                    if (b == '\n') nls += 1;
                }
            }
        }
        if (nls > 0) avg_row = @max(bytes_seen / nls, 32);
    }
    const widths = try gpa.alloc(u8, ncols);
    defer gpa.free(widths);
    const wmin = try gpa.alloc(i64, ncols);
    defer gpa.free(wmin);
    const wmax = try gpa.alloc(i64, ncols);
    defer gpa.free(wmax);
    for (0..ncols) |ci| {
        widths[ci] = 0;
        wmin[ci] = 0;
        wmax[ci] = 0;
        if (cols[ci].kind == .str) continue;
        const mn = smin[ci];
        const mx = smax[ci];
        if (mn <= mx and mn >= std.math.minInt(i8) and mx <= std.math.maxInt(i8)) {
            widths[ci] = 2;
            wmin[ci] = std.math.minInt(i16);
            wmax[ci] = std.math.maxInt(i16);
        } else if (mn <= mx and mn >= std.math.minInt(i16) and mx <= std.math.maxInt(i16)) {
            widths[ci] = 3;
            wmin[ci] = std.math.minInt(i32);
            wmax[ci] = std.math.maxInt(i32);
        } else if (mn <= mx and mn >= std.math.minInt(i32) and mx <= std.math.maxInt(i32)) {
            widths[ci] = 4;
            wmin[ci] = std.math.minInt(i64);
            wmax[ci] = std.math.maxInt(i64);
        } else {
            widths[ci] = 4;
            wmin[ci] = std.math.minInt(i64);
            wmax[ci] = std.math.maxInt(i64);
        }
        // The 64 MB head sample can miss rare wide values (100M CounterID hits
        // 245438 outside the sampled window). Floor staging at i32 so the
        // single pass cannot overflow; exact per-column ranges are applied to
        // the final table after the parse, so this costs only transient memory.
        if (widths[ci] < 3 and std.c.getenv("ZHDB_OP2_NO_I32FLOOR") == null) {
            widths[ci] = 3;
            wmin[ci] = std.math.minInt(i32);
            wmax[ci] = std.math.maxInt(i32);
        }
    }
    ltrace(io, "op2-sampled");
    const t_parse0 = std.Io.Clock.now(.awake, io).nanoseconds;
    const T: usize = @min(@max(std.Thread.getCpuCount() catch 4, 2), 16);
    const approx = if (size > hdr_end) (size - hdr_end) / T else 0;
    var bounds: [17]usize = undefined;
    bounds[0] = hdr_end;
    for (1..T) |i| {
        var b = hdr_end + i * approx;
        var win: [1 << 16]u8 = undefined;
        while (b < size) {
            const n = file.readPositionalAll(io, &win, b) catch 0;
            if (n == 0) break;
            if (std.mem.indexOfScalar(u8, win[0..n], '\n')) |k| {
                b += k + 1;
                break;
            }
            b += n;
        }
        bounds[i] = b;
    }
    bounds[T] = size;
    const strs = try gpa.alloc(?*ShardedStr, ncols);
    defer gpa.free(strs);
    for (0..ncols) |ci| {
        strs[ci] = null;
        if (cols[ci].kind != .str) continue;
        const sh = try gpa.create(ShardedStr);
        sh.* = try ShardedStr.init(io, gpa, 1_000_000, 0);
        strs[ci] = sh;
    }
    const Buf = union(enum) { i8: []i8, i16: []i16, i32: []i32, i64: []i64, ids: []u32 };
    const W = struct {
        file: std.Io.File,
        io: std.Io,
        gpa: std.mem.Allocator,
        start: usize,
        end: usize,
        ncols: usize,
        kinds: []const @TypeOf(engine_mod.mapType("int")),
        strs: []?*ShardedStr,
        bufs: []Buf,
        imin: []i64,
        imax: []i64,
        rows_est: usize,
        rows: usize = 0,
        bad_col: i32 = -1,
        err: ?anyerror = null,
        fn run(self: *@This()) void {
            self.runInner() catch |e| {
                self.err = e;
            };
        }
        fn growRows(self: *@This()) !void {
            self.rows_est = self.rows_est * 13 / 10 + 65536;
            for (0..self.ncols) |ci| {
                switch (self.bufs[ci]) {
                    .i8 => |old| self.bufs[ci] = .{ .i8 = try self.gpa.realloc(old, self.rows_est + 1) },
                    .i16 => |old| self.bufs[ci] = .{ .i16 = try self.gpa.realloc(old, self.rows_est + 1) },
                    .i32 => |old| self.bufs[ci] = .{ .i32 = try self.gpa.realloc(old, self.rows_est + 1) },
                    .i64 => |old| self.bufs[ci] = .{ .i64 = try self.gpa.realloc(old, self.rows_est + 1) },
                    .ids => |old| self.bufs[ci] = .{ .ids = try self.gpa.realloc(old, self.rows_est + 1) },
                }
            }
        }
        fn widenBad(self: *@This()) !void {
            const ci: usize = @intCast(self.bad_col);
            if (ci >= self.ncols) return error.BadColumn;
            switch (self.bufs[ci]) {
                .i8 => |old| {
                    if (old.len > 0) self.gpa.free(old);
                    self.bufs[ci] = .{ .i64 = try self.gpa.alloc(i64, self.rows_est + 1) };
                },
                .i16 => |old| {
                    if (old.len > 0) self.gpa.free(old);
                    self.bufs[ci] = .{ .i64 = try self.gpa.alloc(i64, self.rows_est + 1) };
                },
                .i32 => |old| {
                    if (old.len > 0) self.gpa.free(old);
                    self.bufs[ci] = .{ .i64 = try self.gpa.alloc(i64, self.rows_est + 1) };
                },
                .i64, .ids => return error.Overflow,
            }
        }
        fn runInner(self: *@This()) !void {
            var attempt: usize = 0;
            while (true) : (attempt += 1) {
                self.runOnce() catch |e| {
                    if (e == error.OverflowRows and attempt < 8) {
                        try self.growRows();
                        continue;
                    }
                    if (e == error.Overflow and attempt < 10) {
                        try self.widenBad();
                        continue;
                    }
                    return e;
                };
                return;
            }
        }
        fn runOnce(self: *@This()) !void {
            var col: usize = 0;
            var last: usize = 0;
            var carry: [4096]u8 = undefined;
            var cn: usize = 0;
            var ri: usize = 0;
            var pos = self.start;
            const V = @Vector(16, u8);
            const vtab: V = @splat('\t');
            const vnl: V = @splat('\n');
            while (pos < self.end) {
                const want = @min(1 << 20, self.end - pos);
                var buf: [1 << 20]u8 = undefined;
                const got = try self.file.readPositionalAll(self.io, buf[0..want], pos);
                if (got == 0) break;
                pos += got;
                const chunk = buf[0..got];
                var i: usize = 0;
                while (i + 16 <= got) : (i += 16) {
                    const v: V = chunk[i..][0..16].*;
                    const m = (v == vtab) | (v == vnl);
                    var bits: u16 = @bitCast(m);
                    while (bits != 0) {
                        const bit: usize = @ctz(bits);
                        const p = i + bit;
                        const is_nl = chunk[p] == '\n';
                        try self.doField(col, chunk[last..p], carry[0..cn], ri);
                        if (is_nl) {
                            ri += 1;
                            if (ri > self.rows_est) try self.growRows();
                            col = 0;
                        } else col += 1;
                        cn = 0;
                        last = p + 1;
                        bits &= bits - 1;
                    }
                }
                while (i < got) : (i += 1) {
                    if (chunk[i] == '\t' or chunk[i] == '\n') {
                        const is_nl = chunk[i] == '\n';
                        try self.doField(col, chunk[last..i], carry[0..cn], ri);
                        if (is_nl) {
                            ri += 1;
                            if (ri > self.rows_est) try self.growRows();
                            col = 0;
                        } else col += 1;
                        cn = 0;
                        last = i + 1;
                    }
                }
                const tail = got - last;
                if (cn + tail > carry.len) return error.FieldTooLong;
                @memcpy(carry[cn..][0..tail], chunk[last..got]);
                cn += tail;
                last = 0;
            }
            if (cn > 0) {
                try self.doField(col, "", carry[0..cn], ri);
                ri += 1;
                if (ri > self.rows_est) try self.growRows();
            }
            self.rows = ri;
        }
        inline fn fastField(self: *@This(), col: usize, bytes: []const u8, ri: usize) !void {
            if (col >= self.ncols) return;
            const b = self.bufs[col];
            switch (b) {
                .ids => |a| {
                    const sh = self.strs[col] orelse return error.BadColumn;
                    a[ri] = try sh.intern(bytes);
                },
                else => {
                    const v: i64 = if (self.kinds[col] == .float) @intFromFloat(std.fmt.parseFloat(f64, bytes) catch 0) else parseIntFast(bytes);
                    switch (b) {
                        .i8 => |a| {
                            if (v < std.math.minInt(i8) or v > std.math.maxInt(i8)) {
                                self.bad_col = @intCast(col);
                                return error.Overflow;
                            }
                            a[ri] = @intCast(v);
                        },
                        .i16 => |a| {
                            if (v < std.math.minInt(i16) or v > std.math.maxInt(i16)) {
                                self.bad_col = @intCast(col);
                                return error.Overflow;
                            }
                            a[ri] = @intCast(v);
                        },
                        .i32 => |a| {
                            if (v < std.math.minInt(i32) or v > std.math.maxInt(i32)) {
                                self.bad_col = @intCast(col);
                                return error.Overflow;
                            }
                            a[ri] = @intCast(v);
                        },
                        .i64 => |a| a[ri] = v,
                        .ids => {},
                    }
                    if (v < self.imin[col]) self.imin[col] = v;
                    if (v > self.imax[col]) self.imax[col] = v;
                },
            }
        }
        fn slowField(self: *@This(), col: usize, part: []const u8, carry: []const u8, ri: usize) !void {
            var tmp: [4200]u8 = undefined;
            if (carry.len + part.len > tmp.len) return error.FieldTooLong;
            @memcpy(tmp[0..carry.len], carry);
            @memcpy(tmp[carry.len..][0..part.len], part);
            try self.fastField(col, tmp[0 .. carry.len + part.len], ri);
        }
        inline fn doField(self: *@This(), col: usize, part: []const u8, carry: []const u8, ri: usize) !void {
            if (carry.len == 0) return self.fastField(col, part, ri);
            return self.slowField(col, part, carry, ri);
        }
    };
    var ws = try gpa.alloc(W, T);
    defer gpa.free(ws);
    var ths = try gpa.alloc(?std.Thread, T);
    defer gpa.free(ths);
    for (0..T) |i| {
        const shard_bytes = bounds[i + 1] - bounds[i];
        // Per-shard density: row length varies by region (early ClickBench rows
        // carry long SearchPhrase values), so a global average mis-sizes shards
        // and forces a full shard re-read on overflow.
        const rows_est = shard_bytes / avg_row + 4096;
        const bufs = try gpa.alloc(Buf, ncols);
        for (0..ncols) |ci| {
            bufs[ci] = .{ .ids = &.{} };
            switch (widths[ci]) {
                1 => bufs[ci] = .{ .i8 = try gpa.alloc(i8, rows_est + 1) },
                2 => bufs[ci] = .{ .i16 = try gpa.alloc(i16, rows_est + 1) },
                3 => bufs[ci] = .{ .i32 = try gpa.alloc(i32, rows_est + 1) },
                4 => bufs[ci] = .{ .i64 = try gpa.alloc(i64, rows_est + 1) },
                else => bufs[ci] = .{ .ids = try gpa.alloc(u32, rows_est + 1) },
            }
        }
        const imin = try gpa.alloc(i64, ncols);
        const imax = try gpa.alloc(i64, ncols);
        @memset(imin, std.math.maxInt(i64));
        @memset(imax, std.math.minInt(i64));
        ws[i] = .{ .file = file, .io = io, .gpa = gpa, .start = bounds[i], .end = bounds[i + 1], .ncols = ncols, .kinds = kinds, .strs = strs, .bufs = bufs, .imin = imin, .imax = imax, .rows_est = rows_est };
        ths[i] = std.Thread.spawn(.{ .stack_size = 8 << 20 }, W.run, .{&ws[i]}) catch null;
        if (ths[i] == null) W.run(&ws[i]);
    }
    for (0..T) |i| if (ths[i]) |th| th.join();
    if (std.c.getenv("ZHDB_ONEPASS2_PROF") != null) {
        std.debug.print("[op2] parse {d:.2} s\n", .{@as(f64, @floatFromInt(std.Io.Clock.now(.awake, io).nanoseconds - t_parse0)) / 1e9});
        var est_sum: usize = 0;
        for (ws) |*w| est_sum += w.rows_est;
        std.debug.print("[op2] avg_row={d} rows_est_total={d}\n", .{ avg_row, est_sum });
    }
    var rows: usize = 0;
    for (ws) |*w| {
        if (w.err) |e| {
            for (ws) |*w2| {
                for (0..ncols) |ci| switch (w2.bufs[ci]) {
                    .i8 => |s| if (s.len > 0) gpa.free(s),
                    .i16 => |s| if (s.len > 0) gpa.free(s),
                    .i32 => |s| if (s.len > 0) gpa.free(s),
                    .i64 => |s| if (s.len > 0) gpa.free(s),
                    .ids => |s| if (s.len > 0) gpa.free(s),
                };
                gpa.free(w2.bufs);
                gpa.free(w2.imin);
                gpa.free(w2.imax);
            }
            for (strs) |ms| {
                if (ms) |sh| {
                    sh.deinit(gpa);
                    gpa.destroy(sh);
                }
            }
            return e;
        }
        rows += w.rows;
    }
    // Exact ranges measured by the workers: build the flat table at its final
    // narrow width so the merge never holds a wide copy.
    const gmin = try gpa.alloc(i64, ncols);
    defer gpa.free(gmin);
    const gmax = try gpa.alloc(i64, ncols);
    defer gpa.free(gmax);
    for (0..ncols) |ci| {
        var lo: i64 = std.math.maxInt(i64);
        var hi: i64 = std.math.minInt(i64);
        for (ws) |*w| {
            lo = @min(lo, w.imin[ci]);
            hi = @max(hi, w.imax[ci]);
        }
        gmin[ci] = lo;
        gmax[ci] = hi;
    }
    const t_merge0 = std.Io.Clock.now(.awake, io).nanoseconds;
    const ct = try engine_mod.columnar.Table.buildEmpty(gpa, cols, rows + 1, null, isint, gmin, gmax);
    ct.nrows = rows;
    ct.row_cap = rows + 1;
    for (0..ncols) |ci| {
        if (cols[ci].kind == .str) continue;
        var off: usize = 0;
        for (ws) |*w| {
            const n = w.rows;
            // Destination drives the write: buildEmpty already picked the final
            // narrow width from the exact column range, while staging is i32/i64.
            switch (ct.data[ci]) {
                .ints8 => |dst| switch (w.bufs[ci]) {
                    .i32 => |src| { for (0..n) |k| dst[off + k] = @intCast(src[k]); },
                    .i64 => |src| { for (0..n) |k| dst[off + k] = @intCast(src[k]); },
                    else => {},
                },
                .ints16 => |dst| switch (w.bufs[ci]) {
                    .i32 => |src| { for (0..n) |k| dst[off + k] = @intCast(src[k]); },
                    .i64 => |src| { for (0..n) |k| dst[off + k] = @intCast(src[k]); },
                    else => {},
                },
                .ints32 => |dst| switch (w.bufs[ci]) {
                    .i32 => |src| @memcpy(dst[off .. off + n], src[0..n]),
                    .i64 => |src| { for (0..n) |k| dst[off + k] = @intCast(src[k]); },
                    else => {},
                },
                .ints => |dst| switch (w.bufs[ci]) {
                    .i64 => |src| @memcpy(dst[off .. off + n], src[0..n]),
                    .i32 => |src| { for (0..n) |k| dst[off + k] = src[k]; },
                    else => {},
                },
                else => {},
            }
            // Release this part of the wide staging right away.
            switch (w.bufs[ci]) {
                .i8 => |src| if (src.len > 0) gpa.free(src),
                .i16 => |src| if (src.len > 0) gpa.free(src),
                .i32 => |src| if (src.len > 0) gpa.free(src),
                .i64 => |src| if (src.len > 0) gpa.free(src),
                .ids => {},
            }
            w.bufs[ci] = .{ .ids = &.{} };
            off += n;
        }
    }
    if (std.c.getenv("ZHDB_ONEPASS2_PROF") != null) std.debug.print("[op2] merge ints {d:.2} s\n", .{@as(f64, @floatFromInt(std.Io.Clock.now(.awake, io).nanoseconds - t_merge0)) / 1e9});
    for (0..ncols) |ci| {
        if (cols[ci].kind != .str) continue;
        const sh = strs[ci] orelse continue;
        const ids_all = try gpa.alloc(u32, rows);
        var oi: usize = 0;
        for (ws) |*w| {
            const src = w.bufs[ci].ids;
            @memcpy(ids_all[oi .. oi + w.rows], src[0..w.rows]);
            oi += w.rows;
            if (src.len > 0) gpa.free(src);
            w.bufs[ci] = .{ .ids = &.{} };
        }
        const f = try sh.finish(gpa, ct.arena.allocator(), rows, ids_all);
        ct.data[ci] = .{ .strs = .{ .offsets = f.offsets, .bytes = f.bytes, .dict_ids = ids_all, .bytes_owner = gpa, .bytes_cap = f.cap } };
        gpa.destroy(sh);
    }
    for (ws) |*w| {
        for (0..ncols) |ci| switch (w.bufs[ci]) {
            .i8 => |s| if (s.len > 0) gpa.free(s),
            .i16 => |s| if (s.len > 0) gpa.free(s),
            .i32 => |s| if (s.len > 0) gpa.free(s),
            .i64 => |s| if (s.len > 0) gpa.free(s),
            .ids => |s| if (s.len > 0) gpa.free(s),
        };
        gpa.free(w.bufs);
        gpa.free(w.imin);
        gpa.free(w.imax);
    }
    if (std.c.getenv("ZHDB_ONEPASS2_PROF") != null) std.debug.print("[op2] merge done\n", .{});
    const tf0 = std.Io.Clock.now(.awake, io).nanoseconds;
    arenaTrace(ct, "pre-finalize");
    try ct.finalizeLoad();
    arenaTrace(ct, "post-finalize");
    const tf1 = std.Io.Clock.now(.awake, io).nanoseconds;
    if (std.c.getenv("ZHDB_ONEPASS2_PROF") != null) std.debug.print("[op2] finalize {d:.2} s\n", .{@as(f64, @floatFromInt(tf1 - tf0)) / 1e9});
    try ct.narrowIntColumns();
    arenaTrace(ct, "post-narrow");
    try engine.installColumnarForLoad("hits", ct);
    arenaTrace(ct, "post-install");
    if (std.c.getenv("ZHDB_ONEPASS2_PROF") != null) std.debug.print("[op2] install done\n", .{});
}

fn loadFileColumnar(engine: *engine_mod.Engine, io: std.Io, gpa: std.mem.Allocator, path: []const u8) !void {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var rbuf: [1 << 20]u8 = undefined;
    var r = file.reader(io, &rbuf);
    const rd = &r.interface;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const header = (rd.takeDelimiterInclusive('\n') catch return error.BadHeader);
    const schema_line = if (std.mem.startsWith(u8, header, "#schema:")) header["#schema:".len..] else return error.BadHeader;
    const defs = try parseSchemaDefs(a, schema_line);
    try engine.createIfMissing("hits", defs);
    var cols = try a.alloc(engine_mod.columnar.Column, defs.len);
    for (defs, 0..) |d, i| {
        cols[i] = .{ .name = d.name, .kind = switch (engine_mod.mapType(d.type_name)) {
            .int, .boolean => .int,
            .float => .float,
            .timestamp => .int,
            else => .str,
        } };
    }
    var cap: usize = 1024;
    if (std.c.getenv("ZHDB_COL_ROWS")) |v| {
        cap = std.fmt.parseInt(usize, std.mem.span(v), 10) catch cap;
    }
    logRss(io, "load-start");
    ltrace(io, "load-schema");
    if (std.c.getenv("ZHDB_NO_ONEPASS2") == null) {
        if (loadFileColumnarOnePass2(engine, io, gpa, path, defs)) |_| {
            ltrace(io, "op2-returned");
            return;
        } else |e| {
            std.debug.print("onepass2 failed: {s}; falling back to two-pass\n", .{@errorName(e)});
        }
    }
    const tstats = try textColumnBytes(io, path, defs, gpa);
    logRss(io, "after-stats");
    defer gpa.free(tstats.caps);
    defer if (tstats.part_starts.len > 0) gpa.free(tstats.part_starts);
    defer if (tstats.part_rows.len > 0) gpa.free(tstats.part_rows);
    defer if (tstats.part_caps.len > 0) gpa.free(tstats.part_caps);
    const rep: usize = blk: {
        const v = std.c.getenv("ZHDB_LOAD_REPEAT") orelse break :blk 1;
        break :blk std.fmt.parseInt(usize, std.mem.span(v), 10) catch 1;
    };
    if (std.c.getenv("ZHDB_COL_ROWS") == null) cap = tstats.rows * rep + 1;
    const str_caps = tstats.caps;
    defer gpa.free(tstats.isint);
    defer gpa.free(tstats.imin);
    defer gpa.free(tstats.imax);
    const kinds = try a.alloc(@TypeOf(engine_mod.mapType("int")), defs.len);
    for (defs, 0..) |d, i| kinds[i] = engine_mod.mapType(d.type_name);
    const use_par = if (rep > 1 or std.c.getenv("ZHDB_NO_PAR_LOAD") != null) false else (std.c.getenv("ZHDB_PAR_LOAD") != null or tstats.rows >= 2_000_000);
    if (use_par and tstats.nparts > 1) {
        const pstart = std.Io.Clock.now(.awake, io).nanoseconds;
        const pct = try loadFileColumnarSharded(io, gpa, path, tstats, cols, kinds);
        const psecs = @as(f64, @floatFromInt(std.Io.Clock.now(.awake, io).nanoseconds - pstart)) / 1e9;
        std.debug.print("sharded-loaded {d} rows in {d:.3} s\n", .{ tstats.rows, psecs });
        logRss(io, "after-sharded-parse");
        if (std.c.getenv("ZHDB_PROF") != null) {
            var tot_dict: usize = 0;
            var tot_ids: usize = 0;
            var tot_num: usize = 0;
            for (pct.cols, 0..) |c, ci| switch (c.kind) {
                .str => {
                    const sd = pct.data[ci].strs;
                    std.debug.print("  [mem] str {s}: ndv={d} dict={d} MB ids={d} MB offs={d} MB\n", .{ c.name, sd.offsets.len - 1, sd.bytes.len >> 20, (sd.dict_ids.len * 4) >> 20, (sd.offsets.len * 4) >> 20 });
                    tot_dict += sd.bytes.len;
                    tot_ids += sd.dict_ids.len * 4 + sd.offsets.len * 4;
                },
                .int => tot_num += pct.nrows * switch (pct.data[ci]) {
                    .ints => @as(usize, 8),
                    .ints8 => 1,
                    .ints16 => 2,
                    .ints32 => 4,
                    else => 0,
                },
                .float => tot_num += pct.nrows * 8,
            };
            std.debug.print("  [mem] totals: dict={d} MB ids+offs={d} MB numeric={d} MB\n", .{ tot_dict >> 20, tot_ids >> 20, tot_num >> 20 });
        }
        try pct.narrowIntColumns();
        if (comptime builtin.os.tag == .macos) _ = malloc_zone_pressure_relief(null, 0);
        try engine.installColumnarForLoad("hits", pct);
        if (std.c.getenv("ZHDB_DUMMY_ROWS") != null) engine.fillDummyRowsForBench("hits", tstats.rows);
        return;
    }
    const ct = try engine_mod.columnar.Table.buildEmpty(gpa, cols, cap, str_caps, tstats.isint, tstats.imin, tstats.imax);
    const vals = try a.alloc(engine_mod.Value, defs.len);
    const start = std.Io.Clock.now(.awake, io).nanoseconds;
    var n: usize = 0;
    var pass: usize = 0;
    while (pass < rep) : (pass += 1) {
        const pf = try std.Io.Dir.cwd().openFile(io, path, .{});
        defer pf.close(io);
        var pbuf: [1 << 20]u8 = undefined;
        var pr = pf.reader(io, &pbuf);
        const prd = &pr.interface;
        _ = prd.takeDelimiterInclusive('\n') catch return error.BadHeader;
        while (true) {
            const line = prd.takeDelimiterInclusive('\n') catch break;
            if (line.len == 0) break;
            const trimmed = std.mem.trimEnd(u8, line, "\r\n");
            if (trimmed.len == 0) continue;
            if (n >= cap) return error.OutOfMemory;
            var it = std.mem.splitScalar(u8, trimmed, '\t');
            var ci: usize = 0;
            while (it.next()) |cell| : (ci += 1) {
                if (ci >= defs.len) break;
                if (cell.len == 2 and cell[0] == '\\' and cell[1] == 'N') {
                    vals[ci] = .null;
                    continue;
                }
                if (cell.len == 4 and std.ascii.eqlIgnoreCase(cell, "NULL")) {
                    vals[ci] = .null;
                    continue;
                }
                const ty = kinds[ci];
                if (ty == .timestamp) {
                    vals[ci] = if (cell.len == 0) .null else .{ .int = datetime.parseTimestampLoose(cell) orelse 0 };
                } else if (ty == .text or ty == .date) {
                    vals[ci] = .{ .text = cell };
                } else {
                    vals[ci] = .{ .int = parseIntFast(cell) };
                }
            }
            if (!ct.appendRow(ct.arena.allocator(), vals[0..defs.len])) return error.OutOfMemory;
            n += 1;
        }
    }
    const elapsed_ns = std.Io.Clock.now(.awake, io).nanoseconds - start;
    const secs = @as(f64, @floatFromInt(elapsed_ns)) / 1e9;
    std.debug.print("loaded {d} rows into columnar hits in {d:.3} s ({d:.0} rows/s) ct.nrows={d} cap={d}\n", .{ n, secs, if (secs > 0) @as(f64, @floatFromInt(n)) / secs else 0, ct.nrows, cap });
    const t0 = std.Io.Clock.now(.awake, io).nanoseconds;
    if (comptime builtin.os.tag == .macos) _ = malloc_zone_pressure_relief(null, 0);
    try ct.finalizeLoad();
    if (comptime builtin.os.tag == .macos) _ = malloc_zone_pressure_relief(null, 0);
    try ct.narrowIntColumns();
    if (comptime builtin.os.tag == .macos) _ = malloc_zone_pressure_relief(null, 0);
    const t1 = std.Io.Clock.now(.awake, io).nanoseconds;
    std.debug.print("columnar encodings {d:.3} s\n", .{@as(f64, @floatFromInt(t1 - t0)) / 1e9});
    try engine.installColumnarForLoad("hits", ct);
    if (std.c.getenv("ZHDB_DUMMY_ROWS") != null) engine.fillDummyRowsForBench("hits", n);
}
const PartCtx = struct {
    io: std.Io,
    bytes: []const u8,
    defs: []const engine_mod.ColumnDef,
    starts: []const usize,
    outdir: []const u8,
    gpa: std.mem.Allocator,
    raw: bool = false,
    fast: bool = false,
    rows_per: usize = 0,
    next: usize = 0,
    mu: std.Io.Mutex = std.Io.Mutex.init,
    err: ?anyerror = null,

    fn nextIndex(self: *PartCtx) ?usize {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.err != null) return null;
        if (self.next + 1 >= self.starts.len) return null;
        const i = self.next;
        self.next += 1;
        return i;
    }

    fn fail(self: *PartCtx, e: anyerror) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.err == null) self.err = e;
    }
};

fn partWorker(ctx: *PartCtx) void {
    while (ctx.nextIndex()) |i| {
        if (ctx.raw) {
            const ct = blk: {
                if (ctx.fast) {
                    break :blk buildPartTableFast(ctx.gpa, ctx.bytes, ctx.starts[i], ctx.starts[i + 1], ctx.defs, ctx.rows_per) catch |e| {
                        ctx.fail(e);
                        return;
                    };
                }
                break :blk buildPartTable(ctx.io, ctx.gpa, ctx.bytes, ctx.starts[i], ctx.starts[i + 1], ctx.defs) catch |e| {
                    ctx.fail(e);
                    return;
                };
            };
            defer ct.destroy(ctx.gpa);
            writeRawPart(ctx.io, ctx.gpa, ct, ctx.outdir, i) catch |e| {
                ctx.fail(e);
                return;
            };
            continue;
        }
        const path = std.fmt.allocPrint(ctx.gpa, "{s}/part_{d:0>3}.zdb", .{ ctx.outdir, i }) catch |e| {
            ctx.fail(e);
            return;
        };
        defer ctx.gpa.free(path);
        buildPartRange(ctx.io, ctx.gpa, ctx.bytes, ctx.starts[i], ctx.starts[i + 1], ctx.defs, path) catch |e| {
            ctx.fail(e);
            return;
        };
    }
}

fn rangeStats(bytes: []const u8, start: usize, end: usize, defs: []const engine_mod.ColumnDef, gpa: std.mem.Allocator) !TextStats {
    const caps = try gpa.alloc(usize, defs.len);
    @memset(caps, 0);
    const isint = try gpa.alloc(bool, defs.len);
    const imin = try gpa.alloc(i64, defs.len);
    const imax = try gpa.alloc(i64, defs.len);
    for (defs, 0..) |d, i| {
        isint[i] = switch (engine_mod.mapType(d.type_name)) {
            .int, .boolean => true,
            else => false,
        };
        imin[i] = std.math.maxInt(i64);
        imax[i] = std.math.minInt(i64);
    }
    var rows: usize = 0;
    var pos = start;
    while (pos < end) {
        const nl = std.mem.indexOfScalarPos(u8, bytes, pos, '\n') orelse end;
        const line = std.mem.trimEnd(u8, bytes[pos..nl], "\r");
        pos = if (nl < end) nl + 1 else end;
        if (line.len == 0) continue;
        var ci: usize = 0;
        var it = std.mem.splitScalar(u8, line, '\t');
        while (it.next()) |cell| : (ci += 1) {
            if (ci >= defs.len) break;
            caps[ci] += cell.len;
            if (isint[ci] and cell.len > 0 and !std.mem.eql(u8, cell, "\\N") and !std.ascii.eqlIgnoreCase(cell, "NULL")) {
                const v = parseIntFast(cell);
                if (v < imin[ci]) imin[ci] = v;
                if (v > imax[ci]) imax[ci] = v;
            }
        }
        rows += 1;
    }
    return .{ .caps = caps, .rows = rows, .isint = isint, .imin = imin, .imax = imax };
}

fn buildPartTableFast(gpa: std.mem.Allocator, bytes: []const u8, start: usize, end: usize, defs: []const engine_mod.ColumnDef, rows: usize) !*columnar_mod.Table {
    const cols = try gpa.alloc(columnar_mod.Column, defs.len);
    defer gpa.free(cols);
    for (defs, 0..) |d, i| {
        cols[i] = .{ .name = d.name, .kind = switch (engine_mod.mapType(d.type_name)) {
            .int, .boolean => .int,
            .float => .float,
            .timestamp => .int,
            else => .str,
        } };
    }
    const caps = try gpa.alloc(usize, defs.len);
    defer gpa.free(caps);
    for (cols, 0..) |c, i| caps[i] = if (c.kind == .str) 1 << 20 else 0;
    const ct = try columnar_mod.Table.buildEmpty(gpa, cols, rows + 1, caps, null, null, null);
    errdefer ct.destroy(gpa);
    const vals = try gpa.alloc(Value, defs.len);
    defer gpa.free(vals);
    var pos = start;
    while (pos < end) {
        const nl = std.mem.indexOfScalarPos(u8, bytes, pos, '\n') orelse end;
        const line = std.mem.trimEnd(u8, bytes[pos..nl], "\r");
        pos = if (nl < end) nl + 1 else end;
        if (line.len == 0) continue;
        for (vals) |*v| v.* = .null;
        var ci: usize = 0;
        var it = std.mem.splitScalar(u8, line, '\t');
        while (it.next()) |cell| : (ci += 1) {
            if (ci >= defs.len) break;
            if (std.mem.eql(u8, cell, "\\N") or std.ascii.eqlIgnoreCase(cell, "NULL")) continue;
            const ty = engine_mod.mapType(defs[ci].type_name);
            if (ty == .timestamp) {
                vals[ci] = .{ .int = datetime.parseTimestampLoose(cell) orelse 0 };
            } else if (ty == .text or ty == .date) {
                vals[ci] = .{ .text = cell };
            } else {
                vals[ci] = .{ .int = parseIntFast(cell) };
            }
        }
        if (!ct.appendRow(ct.arena.allocator(), vals)) return error.OutOfMemory;
    }
    try ct.finalizeLoad();
    return ct;
}

fn buildPartTable(io: std.Io, gpa: std.mem.Allocator, bytes: []const u8, start: usize, end: usize, defs: []const engine_mod.ColumnDef) !*columnar_mod.Table {
    _ = io;
    const st = try rangeStats(bytes, start, end, defs, gpa);
    defer gpa.free(st.caps);
    defer gpa.free(st.isint);
    defer gpa.free(st.imin);
    defer gpa.free(st.imax);

    const cols = try gpa.alloc(columnar_mod.Column, defs.len);
    defer gpa.free(cols);
    for (defs, 0..) |d, i| {
        cols[i] = .{ .name = d.name, .kind = switch (engine_mod.mapType(d.type_name)) {
            .int, .boolean => .int,
            .float => .float,
            .timestamp => .int,
            else => .str,
        } };
    }
    const ct = try columnar_mod.Table.buildEmpty(gpa, cols, st.rows + 1, st.caps, st.isint, st.imin, st.imax);
    errdefer ct.destroy(gpa);
    const vals = try gpa.alloc(Value, defs.len);
    defer gpa.free(vals);

    var pos = start;
    var n: usize = 0;
    while (pos < end) {
        const nl = std.mem.indexOfScalarPos(u8, bytes, pos, '\n') orelse end;
        const line = std.mem.trimEnd(u8, bytes[pos..nl], "\r");
        pos = if (nl < end) nl + 1 else end;
        if (line.len == 0) continue;
        for (vals) |*v| v.* = .null;
        var ci: usize = 0;
        var it = std.mem.splitScalar(u8, line, '\t');
        while (it.next()) |cell| : (ci += 1) {
            if (ci >= defs.len) break;
            if (std.mem.eql(u8, cell, "\\N") or std.ascii.eqlIgnoreCase(cell, "NULL")) continue;
            const ty = engine_mod.mapType(defs[ci].type_name);
            if (ty == .timestamp) {
                vals[ci] = .{ .int = datetime.parseTimestampLoose(cell) orelse 0 };
            } else if (ty == .text or ty == .date) {
                vals[ci] = .{ .text = cell };
            } else {
                vals[ci] = .{ .int = parseIntFast(cell) };
            }
        }
        if (!ct.appendRow(ct.arena.allocator(), vals)) return error.OutOfMemory;
        n += 1;
    }
    try ct.finalizeLoad();
    try ct.narrowIntColumns();
    return ct;
}

fn buildPartRange(io: std.Io, gpa: std.mem.Allocator, bytes: []const u8, start: usize, end: usize, defs: []const engine_mod.ColumnDef, path: []const u8) !void {
    const ct = try buildPartTable(io, gpa, bytes, start, end, defs);
    defer ct.destroy(gpa);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(gpa);
    try ct.save(gpa, &buf);
    try writeFileChunked(io, path, buf.items);
    std.debug.print("part {s}: {d} rows, {d} bytes\n", .{ path, ct.nrows, buf.items.len });
}

fn partLoad(io: std.Io, gpa: std.mem.Allocator, src: []const u8, outdir: []const u8, rows_per: usize, jobs: usize, raw: bool, fast: bool, schema_path: ?[]const u8) !void {
    const file = try std.Io.Dir.cwd().openFile(io, src, .{});
    const fsize: usize = @intCast((try file.stat(io)).size);
    const bytes = try std.posix.mmap(null, fsize, .{ .READ = true }, .{ .TYPE = .PRIVATE }, file.handle, 0);
    file.close(io);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var data_start: usize = 0;
    var header: []const u8 = undefined;
    if (schema_path) |sp| {
        const sb = try std.Io.Dir.cwd().readFileAlloc(io, sp, a, .limited(1 << 20));
        header = std.mem.trimEnd(u8, sb, "\r\n");
        if (!std.mem.startsWith(u8, header, "#schema:")) return error.BadHeader;
        data_start = 0;
    } else {
        const nl = std.mem.indexOfScalar(u8, bytes, '\n') orelse return error.BadHeader;
        header = bytes[0..nl];
        if (!std.mem.startsWith(u8, header, "#schema:")) return error.BadHeader;
        data_start = nl + 1;
    }
    const defs = try parseSchemaDefs(a, header["#schema:".len..]);

    var starts = std.ArrayList(usize).empty;
    defer starts.deinit(gpa);
    try starts.append(gpa, data_start);
    var pos = data_start;
    var rows: usize = 0;
    while (std.mem.indexOfScalarPos(u8, bytes, pos, '\n')) |x| {
        pos = x + 1;
        rows += 1;
        if (rows % rows_per == 0) try starts.append(gpa, pos);
    }
    if (starts.items[starts.items.len - 1] != bytes.len) try starts.append(gpa, bytes.len);
    if (starts.items.len < 2) return error.NoRows;

    std.Io.Dir.cwd().createDirPath(io, outdir) catch |e| switch (e) {
        error.PathAlreadyExists => {},
        else => return e,
    };

    var ctx = PartCtx{
        .io = io,
        .bytes = bytes,
        .defs = defs,
        .starts = starts.items,
        .outdir = outdir,
        .gpa = gpa,
        .raw = raw,
        .fast = fast,
        .rows_per = rows_per,
    };
    const nthreads = @min(jobs, starts.items.len - 1);
    const threads = try gpa.alloc(?std.Thread, nthreads);
    defer gpa.free(threads);
    var spawned: usize = 0;
    for (0..nthreads) |i| {
        threads[i] = std.Thread.spawn(.{ .stack_size = 8 << 20 }, partWorker, .{&ctx}) catch null;
        if (threads[i] != null) spawned += 1;
    }
    if (spawned == 0) {
        partWorker(&ctx);
    } else {
        for (threads) |maybe| if (maybe) |th| th.join();
    }
    if (ctx.err) |e| return e;
    std.debug.print("partload: {d} parts, rows_per_part={d}, jobs={d}\n", .{ starts.items.len - 1, rows_per, nthreads });
}
const PartResult = struct { rows: [][]Value };
const BucketSink = struct {
    bufs: [64]std.ArrayList(u8) = @splat(std.ArrayList(u8).empty),
    mu: std.Io.Mutex = std.Io.Mutex.init,
    dir: []const u8 = "",
    rounds: usize = 0,
    mem_bytes: usize = 0,
    budget: usize = 512 << 20,

    fn init(io: std.Io, gpa: std.mem.Allocator) !BucketSink {
        var sk = BucketSink{};
        if (std.c.getenv("ZHDB_BUCKET_MEM")) |v| {
            const mb = std.fmt.parseInt(usize, std.mem.span(v), 10) catch 512;
            sk.budget = mb << 20;
        }
        const ts = std.Io.Clock.now(.awake, io).nanoseconds;
        sk.dir = try std.fmt.allocPrint(gpa, ".zhdb_buckets_{d}", .{ts});
        std.Io.Dir.cwd().createDirPath(io, sk.dir) catch {};
        return sk;
    }

    fn spillLocked(self: *BucketSink, io: std.Io, gpa: std.mem.Allocator) !void {
        for (&self.bufs, 0..) |*b, bi| {
            if (b.items.len == 0) continue;
            const path = try std.fmt.allocPrint(gpa, "{s}/b{d}_{d}.bin", .{ self.dir, bi, self.rounds });
            defer gpa.free(path);
            try writeFileChunked(io, path, b.items);
            b.clearRetainingCapacity();
        }
        self.rounds += 1;
        self.mem_bytes = 0;
    }

    fn deinit(self: *BucketSink, io: std.Io, gpa: std.mem.Allocator) void {
        for (&self.bufs) |*b| b.deinit(gpa);
        if (self.dir.len > 0) {
            std.Io.Dir.cwd().deleteTree(io, self.dir) catch {};
            gpa.free(self.dir);
        }
    }
};
var part_quiet = false;

const PartQueryCtx = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    paths: []const []const u8,
    query: []const u8,
    results: []?PartResult,
    nrows: []usize,
    distinct_items: []const usize = &.{},
    key_idx: []const usize = &.{},
    distinct_sets: []std.StringHashMap(void) = &.{},
    col_map: []const usize = &.{},
    ncols: usize = 0,
    row_mode: bool = false,
    row_vis: []usize = &.{},
    row_key_idx: []usize = &.{},
    row_key_desc: []const bool = &.{},
    row_key_ready: bool = false,
    engines: ?[]*engine_mod.Engine = null,
    sink: ?*BucketSink = null,
    agg_idx: []const usize = &.{},
    next: usize = 0,
    mu: std.Io.Mutex = std.Io.Mutex.init,
    err: ?anyerror = null,

    fn nextIndex(self: *PartQueryCtx) ?usize {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.err != null) return null;
        if (self.next >= self.paths.len) return null;
        const i = self.next;
        self.next += 1;
        return i;
    }

    fn fail(self: *PartQueryCtx, e: anyerror) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.err == null) self.err = e;
    }
};

fn partQueryWorker(ctx: *PartQueryCtx) void {
    while (ctx.nextIndex()) |i| {
        var arena = std.heap.ArenaAllocator.init(ctx.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var parser = sql.Parser.init(a, ctx.query) catch |e| {
            ctx.fail(e);
            return;
        };
        var stmt = parser.parseStatement() catch |e| {
            ctx.fail(e);
            return;
        };
        if (stmt != .select) {
            ctx.fail(error.NotSelect);
            return;
        }
        const base_sel = stmt.select;
        if (!ctx.row_mode) {
            stmt.select.order_by = &.{};
            stmt.select.limit = null;
            stmt.select.offset = null;
            stmt.select.having = null;
        }

        var own: engine_mod.Engine = undefined;
        var use_own = false;
        const eng: *engine_mod.Engine = if (ctx.engines) |es| es[i] else blk: {
            own = engine_mod.Engine.init(ctx.gpa);
            own.io = ctx.io;
            use_own = true;
            break :blk &own;
        };
        defer if (use_own) own.deinit();
        if (use_own) {
            loadSnapshot(eng, ctx.io, ctx.gpa, ctx.paths[i], null) catch |e| {
                ctx.fail(e);
                return;
            };
        }
        ctx.nrows[i] = if (eng.columnarTable("hits")) |t| t.nrows else 0;

        if (ctx.row_mode) {
            var rsel = stmt.select.*;
            if (eng.columnarTable("hits")) |ct| {
                var exp_items = std.ArrayList(sql.SelectItem).empty;
                for (rsel.items) |it| {
                    switch (it.expr.*) {
                        .star, .star_table => {
                            for (ct.cols) |col| {
                                const ce = a.create(sql.Expr) catch {
                                    ctx.fail(error.OutOfMemory);
                                    return;
                                };
                                const cname = a.dupe(u8, col.name) catch {
                                    ctx.fail(error.OutOfMemory);
                                    return;
                                };
                                ce.* = .{ .column = cname };
                                exp_items.append(a, .{ .expr = ce, .alias = null }) catch {
                                    ctx.fail(error.OutOfMemory);
                                    return;
                                };
                            }
                        },
                        else => exp_items.append(a, it) catch {
                            ctx.fail(error.OutOfMemory);
                            return;
                        },
                    }
                }
                rsel.items = exp_items.items;
            }
            const row_vis = rsel.items.len;
            var extra = std.ArrayList(*sql.Expr).empty;
            defer extra.deinit(a);
            for (rsel.order_by) |o| {
                if (partOrderIndex(&rsel, o.expr) != null) continue;
                const ce = sql.cloneExpr(a, o.expr) catch {
                    ctx.fail(error.OutOfMemory);
                    return;
                };
                extra.append(a, ce) catch {
                    ctx.fail(error.OutOfMemory);
                    return;
                };
            }
            if (extra.items.len > 0) {
                const items = a.alloc(sql.SelectItem, rsel.items.len + extra.items.len) catch {
                    ctx.fail(error.OutOfMemory);
                    return;
                };
                @memcpy(items[0..rsel.items.len], rsel.items);
                for (extra.items, 0..) |e, k| items[rsel.items.len + k] = .{ .expr = e, .alias = null };
                rsel.items = items;
            }
            ctx.mu.lockUncancelable(ctx.io);
            if (!ctx.row_key_ready) {
                var hid: usize = 0;
                for (rsel.order_by, 0..) |o, oi| {
                    if (partOrderIndex(&rsel, o.expr)) |ci| {
                        ctx.row_key_idx[oi] = ci;
                    } else {
                        ctx.row_key_idx[oi] = row_vis + hid;
                        hid += 1;
                    }
                }
                ctx.row_key_ready = true;
            }
            ctx.mu.unlock(ctx.io);
            const orig_off = exprIndex(rsel.offset) orelse 0;
            const orig_lim = exprIndex(rsel.limit);
            rsel.order_by = &.{};
            rsel.limit = null;
            rsel.offset = null;

            const rres = eng.exec(a, .{ .select = &rsel }) catch |e| {
                ctx.fail(e);
                return;
            };
            ctx.row_vis[i] = if (rres.columns.len >= extra.items.len) rres.columns.len - extra.items.len else 0;
            if (rres.rows.len == 0) {
                ctx.results[i] = .{ .rows = ctx.gpa.alloc([]Value, 0) catch {
                    ctx.fail(error.OutOfMemory);
                    return;
                } };
                continue;
            }

            var refs = ctx.gpa.alloc(RowRef, rres.rows.len) catch {
                ctx.fail(error.OutOfMemory);
                return;
            };
            defer ctx.gpa.free(refs);
            for (rres.rows, 0..) |row, ri| refs[ri] = .{ .part = i, .row = row };
            sortRowRefs(refs, ctx.row_key_idx, ctx.row_key_desc);
            const keep = if (orig_lim) |lim| @min(refs.len, orig_off + lim) else refs.len;
            const rows = ctx.gpa.alloc([]Value, keep) catch {
                ctx.fail(error.OutOfMemory);
                return;
            };
            for (refs[0..keep], 0..) |ref, ri| {
                const vals = ctx.gpa.alloc(Value, ref.row.len) catch {
                    ctx.fail(error.OutOfMemory);
                    return;
                };
                for (ref.row, 0..) |v, j| {
                    vals[j] = switch (v) {
                        .text => |str| .{ .text = ctx.gpa.dupe(u8, str) catch {
                            ctx.fail(error.OutOfMemory);
                            return;
                        } },
                        else => v,
                    };
                }
                rows[ri] = vals;
            }
            ctx.results[i] = .{ .rows = rows };
            continue;
        }

        // Clone the expressions used by the DISTINCT subqueries before the
        // main EXEC binds (and rewrites) the shared expression nodes.
        const dsels = a.alloc(?sql.Select, ctx.distinct_items.len) catch {
            ctx.fail(error.OutOfMemory);
            return;
        };
        @memset(dsels, null);
        for (ctx.distinct_items, 0..) |item_idx, si| {
            const call = base_sel.items[item_idx].expr.call;
            if (call.args.len == 0) {
                ctx.fail(error.UnsupportedPartitionShape);
                return;
            }
            const arg = sql.cloneExpr(a, call.args[0]) catch {
                ctx.fail(error.OutOfMemory);
                return;
            };
            const items = a.alloc(sql.SelectItem, ctx.key_idx.len + 1) catch {
                ctx.fail(error.OutOfMemory);
                return;
            };
            for (ctx.key_idx, 0..) |ki, ii| {
                const ce = sql.cloneExpr(a, base_sel.items[ki].expr) catch {
                    ctx.fail(error.OutOfMemory);
                    return;
                };
                items[ii] = .{ .expr = ce, .alias = base_sel.items[ki].alias };
            }
            items[ctx.key_idx.len] = .{ .expr = arg, .alias = null };
            const gb = a.alloc(*sql.Expr, ctx.key_idx.len + 1) catch {
                ctx.fail(error.OutOfMemory);
                return;
            };
            for (ctx.key_idx, 0..) |_, ii| gb[ii] = items[ii].expr;
            gb[ctx.key_idx.len] = arg;
            var dsel = base_sel.*;
            dsel.items = items;
            dsel.group_by = gb;
            dsel.having = null;
            dsel.order_by = &.{};
            dsel.limit = null;
            dsel.offset = null;
            dsel.union_all = null;
            if (base_sel.where) |w| {
                dsel.where = sql.cloneExpr(a, w) catch {
                    ctx.fail(error.OutOfMemory);
                    return;
                };
            }
            dsels[si] = dsel;
        }

        const main_res: ?engine_mod.Result = if (ctx.ncols > 0) blk: {
            if (ctx.ncols == base_sel.items.len) {
                break :blk eng.exec(a, stmt) catch |e| {
                    ctx.fail(e);
                    return;
                };
            }
            var fitems = a.alloc(sql.SelectItem, ctx.ncols) catch {
                ctx.fail(error.OutOfMemory);
                return;
            };
            var fw: usize = 0;
            for (base_sel.items, 0..) |it, ii| {
                if (ctx.col_map[ii] != std.math.maxInt(usize)) {
                    fitems[fw] = it;
                    fw += 1;
                }
            }
            var main_sel = stmt.select;
            main_sel.items = fitems;
            break :blk eng.exec(a, .{ .select = main_sel }) catch |e| {
                ctx.fail(e);
                return;
            };
        } else null;

        if (main_res) |res| {
            if (ctx.sink) |sk| {
                var local: [64]std.ArrayList(u8) = @splat(std.ArrayList(u8).empty);
                defer for (&local) |*l| l.deinit(ctx.gpa);
                for (res.rows) |row| {
                    if (row.len < ctx.ncols) continue;
                    var lkb = std.ArrayList(u8).empty;
                    defer lkb.deinit(ctx.gpa);
                    for (ctx.key_idx) |ki| appendKey(ctx.gpa, &lkb, row[ctx.col_map[ki]]) catch {
                        ctx.fail(error.OutOfMemory);
                        return;
                    };
                    const h = std.hash.Wyhash.hash(0, lkb.items);
                    const lb = &local[h & 63];
                    appU32(ctx.gpa, lb, @intCast(lkb.items.len)) catch {
                        ctx.fail(error.OutOfMemory);
                        return;
                    };
                    lb.appendSlice(ctx.gpa, lkb.items) catch {
                        ctx.fail(error.OutOfMemory);
                        return;
                    };
                    for (ctx.agg_idx) |ai| appendKey(ctx.gpa, lb, row[ctx.col_map[ai]]) catch {
                        ctx.fail(error.OutOfMemory);
                        return;
                    };
                }
                sk.mu.lockUncancelable(ctx.io);
                for (0..64) |bi| {
                    sk.bufs[bi].appendSlice(ctx.gpa, local[bi].items) catch {
                        sk.mu.unlock(ctx.io);
                        ctx.fail(error.OutOfMemory);
                        return;
                    };
                    sk.mem_bytes += local[bi].items.len;
                }
                if (sk.mem_bytes > sk.budget) sk.spillLocked(ctx.io, ctx.gpa) catch {
                    sk.mu.unlock(ctx.io);
                    ctx.fail(error.OutOfMemory);
                    return;
                };
                sk.mu.unlock(ctx.io);
                ctx.results[i] = null;
                continue;
            }
            if (res.rows.len == 0) {
                ctx.results[i] = .{ .rows = ctx.gpa.alloc([]Value, 0) catch {
                    ctx.fail(error.OutOfMemory);
                    return;
                } };
            } else {
                const rows = ctx.gpa.alloc([]Value, res.rows.len) catch {
                    ctx.fail(error.OutOfMemory);
                    return;
                };
                for (res.rows, 0..) |row, ri| {
                    const vals = ctx.gpa.alloc(Value, row.len) catch {
                        ctx.fail(error.OutOfMemory);
                        return;
                    };
                    for (row, 0..) |v, j| {
                        vals[j] = switch (v) {
                            .text => |str| .{ .text = ctx.gpa.dupe(u8, str) catch {
                                ctx.fail(error.OutOfMemory);
                                return;
                            } },
                            else => v,
                        };
                    }
                    rows[ri] = vals;
                }
                ctx.results[i] = .{ .rows = rows };
            }
        } else {
            ctx.results[i] = .{ .rows = ctx.gpa.alloc([]Value, 0) catch {
                ctx.fail(error.OutOfMemory);
                return;
            } };
        }

        for (dsels, 0..) |*maybe, si| {
            const dsel = if (maybe.*) |*dp| dp else continue;
            const dres = eng.exec(a, .{ .select = dsel }) catch |e| {
                ctx.fail(e);
                return;
            };
            for (dres.rows) |row| {
                if (row.len < ctx.key_idx.len + 1) continue;
                var gbuf = std.ArrayList(u8).empty;
                defer gbuf.deinit(ctx.gpa);
                for (0..ctx.key_idx.len) |ki| {
                    appendKey(ctx.gpa, &gbuf, row[ki]) catch {
                        ctx.fail(error.OutOfMemory);
                        return;
                    };
                }
                const glen: u32 = @intCast(gbuf.items.len);
                var full = std.ArrayList(u8).empty;
                defer full.deinit(ctx.gpa);
                full.appendSlice(ctx.gpa, std.mem.asBytes(&glen)) catch {
                    ctx.fail(error.OutOfMemory);
                    return;
                };
                full.appendSlice(ctx.gpa, gbuf.items) catch {
                    ctx.fail(error.OutOfMemory);
                    return;
                };
                appendKey(ctx.gpa, &full, row[ctx.key_idx.len]) catch {
                    ctx.fail(error.OutOfMemory);
                    return;
                };
                const key = ctx.gpa.dupe(u8, full.items) catch {
                    ctx.fail(error.OutOfMemory);
                    return;
                };
                ctx.mu.lockUncancelable(ctx.io);
                const put_res = ctx.distinct_sets[si].put(key, {});
                ctx.mu.unlock(ctx.io);
                put_res catch {
                    ctx.fail(error.OutOfMemory);
                    return;
                };
            }
        }
    }
}

fn listPartPaths(io: std.Io, gpa: std.mem.Allocator, dir_path: []const u8) ![][]const u8 {
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var names = std.ArrayList([]const u8).empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".zdb")) continue;
        try names.append(gpa, try gpa.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.less);
    const paths = try gpa.alloc([]const u8, names.items.len);
    for (names.items, 0..) |n, i| paths[i] = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir_path, n });
    return paths;
}

const AccKind = enum { count, sum, avg, min, max, distinct };
const Acc = struct {
    kind: AccKind,
    sum: f64 = 0,
    n: f64 = 0,
    val: Value = .null,
    init: bool = false,
    is_float: bool = false,
};

fn partQuery(io: std.Io, gpa: std.mem.Allocator, dir_path: []const u8, query: []const u8, jobs: usize) !void {
    const paths = try listPartPaths(io, gpa, dir_path);
    defer {
        for (paths) |p| gpa.free(p);
        gpa.free(paths);
    }
    try partQueryImpl(io, gpa, paths, query, jobs, null);
}

const EngineLoadCtx = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    paths: []const []const u8,
    slots: []?*engine_mod.Engine,
    next: usize = 0,
    mu: std.Io.Mutex = std.Io.Mutex.init,
    err: ?anyerror = null,

    fn nextIndex(self: *EngineLoadCtx) ?usize {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.err != null) return null;
        if (self.next >= self.paths.len) return null;
        const i = self.next;
        self.next += 1;
        return i;
    }

    fn fail(self: *EngineLoadCtx, e: anyerror) void {
        self.mu.lockUncancelable(self.io);
        if (self.err == null) self.err = e;
        self.mu.unlock(self.io);
    }
};

fn engineLoadWorker(ctx: *EngineLoadCtx) void {
    while (ctx.nextIndex()) |i| {
        const ep = ctx.gpa.create(engine_mod.Engine) catch {
            ctx.fail(error.OutOfMemory);
            return;
        };
        ep.* = engine_mod.Engine.init(ctx.gpa);
        ep.io = ctx.io;
        loadSnapshot(ep, ctx.io, ctx.gpa, ctx.paths[i], null) catch |e| {
            ep.deinit();
            ctx.gpa.destroy(ep);
            ctx.fail(e);
            return;
        };
        ctx.slots[i] = ep;
    }
}

fn loadPartEngines(io: std.Io, gpa: std.mem.Allocator, paths: []const []const u8, jobs: usize) ![]*engine_mod.Engine {
    const slots = try gpa.alloc(?*engine_mod.Engine, paths.len);
    defer gpa.free(slots);
    @memset(slots, null);
    var ctx = EngineLoadCtx{ .io = io, .gpa = gpa, .paths = paths, .slots = slots };
    const nthreads = @min(@max(jobs, 1), paths.len);
    const threads = try gpa.alloc(?std.Thread, nthreads);
    defer gpa.free(threads);
    var spawned: usize = 0;
    for (0..nthreads) |i| {
        threads[i] = std.Thread.spawn(.{ .stack_size = 8 << 20 }, engineLoadWorker, .{&ctx}) catch null;
        if (threads[i] != null) spawned += 1;
    }
    if (spawned == 0) {
        engineLoadWorker(&ctx);
    } else {
        for (threads) |maybe| if (maybe) |th| th.join();
    }
    if (ctx.err) |e| {
        for (slots) |maybe| if (maybe) |ep| {
            ep.deinit();
            gpa.destroy(ep);
        };
        return e;
    }
    const out = try gpa.alloc(*engine_mod.Engine, paths.len);
    for (slots, 0..) |maybe, i| out[i] = maybe.?;
    return out;
}

fn partBench(io: std.Io, gpa: std.mem.Allocator, dir_path: []const u8, queries_path: []const u8, repeat: usize, jobs: usize) !void {
    const paths = try listPartPaths(io, gpa, dir_path);
    defer {
        for (paths) |p| gpa.free(p);
        gpa.free(paths);
    }
    if (paths.len == 0) return error.NoSnapshotParts;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try std.Io.Dir.cwd().readFileAlloc(io, queries_path, a, .limited(64 * 1024 * 1024));

    const t0 = std.Io.Clock.now(.awake, io).nanoseconds;
    const engines = try loadPartEngines(io, gpa, paths, jobs);
    defer {
        for (engines) |ep| {
            ep.deinit();
            gpa.destroy(ep);
        }
        gpa.free(engines);
    }
    const load_ms = @as(f64, @floatFromInt(std.Io.Clock.now(.awake, io).nanoseconds - t0)) / 1e6;
    std.debug.print("partbench: {d} parts, load {d:.3} ms, jobs={d}\n", .{ paths.len, load_ms, jobs });

    part_quiet = std.c.getenv("ZHDB_PB_SHOW") == null;
    defer part_quiet = false;
    for (0..@max(repeat, 1)) |_| {
        var qi: usize = 0;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \r\t");
            if (line.len == 0) continue;
            qi += 1;
            const s0 = std.Io.Clock.now(.awake, io).nanoseconds;
            partQueryImpl(io, gpa, paths, line, jobs, engines) catch |e| {
                std.debug.print("q{d}\tERROR {s}\n", .{ qi, @errorName(e) });
                continue;
            };
            const ms = @as(f64, @floatFromInt(std.Io.Clock.now(.awake, io).nanoseconds - s0)) / 1e6;
            std.debug.print("q{d}\t{d:.3} ms\n", .{ qi, ms });
        }
    }
}

fn freePartResult(gpa: std.mem.Allocator, pr: PartResult) void {
    for (pr.rows) |row| {
        for (row) |v| if (v == .text) gpa.free(v.text);
        gpa.free(row);
    }
    gpa.free(pr.rows);
}

fn freePartResults(gpa: std.mem.Allocator, results: []?PartResult) void {
    for (results) |maybe| {
        const pr = maybe orelse continue;
        freePartResult(gpa, pr);
    }
}

fn partQueryImpl(io: std.Io, gpa: std.mem.Allocator, paths: []const []const u8, query: []const u8, jobs: usize, engines: ?[]*engine_mod.Engine) !void {
    if (paths.len == 0) return error.NoSnapshotParts;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var parser = sql.Parser.init(a, query) catch return error.BadQuery;
    const plan = parser.parseStatement() catch return error.BadQuery;
    if (plan != .select) return error.NotSelect;
    const sel = plan.select;
    const grouped = sel.group_by.len != 0;
    var key_idx = std.ArrayList(usize).empty;
    defer key_idx.deinit(gpa);
    var agg_idx = std.ArrayList(usize).empty;
    defer agg_idx.deinit(gpa);
    var distinct_items = std.ArrayList(usize).empty;
    defer distinct_items.deinit(gpa);
    var has_avg = false;
    var has_count = false;
    var row_mode = false;
    const accs = try gpa.alloc(Acc, sel.items.len);
    defer gpa.free(accs);
    @memset(accs, .{ .kind = .count });
    for (sel.items, 0..) |it, i| {
        var is_agg = false;
        if (it.expr.* == .call) {
            const c = it.expr.call;
            is_agg = std.ascii.eqlIgnoreCase(c.name, "count") or std.ascii.eqlIgnoreCase(c.name, "sum") or
                std.ascii.eqlIgnoreCase(c.name, "avg") or std.ascii.eqlIgnoreCase(c.name, "min") or
                std.ascii.eqlIgnoreCase(c.name, "max");
            if (is_agg) {
                if (c.distinct) {
                    accs[i] = .{ .kind = .distinct };
                    try agg_idx.append(gpa, i);
                    try distinct_items.append(gpa, i);
                    continue;
                }
                const kind: AccKind = if (std.ascii.eqlIgnoreCase(c.name, "count"))
                    .count
                else if (std.ascii.eqlIgnoreCase(c.name, "sum"))
                    .sum
                else if (std.ascii.eqlIgnoreCase(c.name, "avg"))
                    .avg
                else if (std.ascii.eqlIgnoreCase(c.name, "min"))
                    .min
                else
                    .max;
                if (kind == .avg) has_avg = true;
                if (kind == .count) has_count = true;
                accs[i] = .{ .kind = kind };
                try agg_idx.append(gpa, i);
                continue;
            }
        }
        if (!grouped) {
            row_mode = true;
            continue;
        }
        switch (it.expr.*) {
            .star, .star_table => return error.UnsupportedPartitionShape,
            else => {},
        }
        try key_idx.append(gpa, i);
    }
    if (row_mode and agg_idx.items.len > 0) return error.UnsupportedPartitionShape;
    if (grouped and agg_idx.items.len == 0) return error.UnsupportedPartitionShape;
    if (grouped and has_avg and !has_count) return error.UnsupportedPartitionShape;

    const col_map = try gpa.alloc(usize, sel.items.len);
    defer gpa.free(col_map);
    var ncols: usize = 0;
    for (sel.items, 0..) |it, i| {
        if (it.expr.* == .call and it.expr.call.distinct and accs[i].kind == .distinct) {
            col_map[i] = std.math.maxInt(usize);
        } else {
            col_map[i] = ncols;
            ncols += 1;
        }
    }

    const results = try gpa.alloc(?PartResult, paths.len);
    defer gpa.free(results);
    @memset(results, null);
    defer freePartResults(gpa, results);
    const nrows = try gpa.alloc(usize, paths.len);
    defer gpa.free(nrows);
    @memset(nrows, 0);
    const row_vis = try gpa.alloc(usize, paths.len);
    defer gpa.free(row_vis);
    @memset(row_vis, 0);
    const row_key_idx = try gpa.alloc(usize, sel.order_by.len);
    defer gpa.free(row_key_idx);
    @memset(row_key_idx, 0);
    const row_key_desc = try gpa.alloc(bool, sel.order_by.len);
    defer gpa.free(row_key_desc);
    for (sel.order_by, 0..) |o, oi| row_key_desc[oi] = o.desc;
    const distinct_sets = try gpa.alloc(std.StringHashMap(void), distinct_items.items.len);
    defer {
        for (distinct_sets) |*m| {
            var kit = m.iterator();
            while (kit.next()) |entry| gpa.free(entry.key_ptr.*);
            m.deinit();
        }
        gpa.free(distinct_sets);
    }
    for (distinct_sets) |*m| m.* = std.StringHashMap(void).init(gpa);

    var sink = try BucketSink.init(io, gpa);
    defer sink.deinit(io, gpa);
    var use_sink = distinct_items.items.len == 0 and sel.having == null and sel.limit != null and sel.order_by.len > 0 and agg_idx.items.len > 0 and key_idx.items.len > 0;
    if (use_sink) {
        for (agg_idx.items) |ai| switch (accs[ai].kind) {
            .count, .sum, .avg => {},
            else => {
                use_sink = false;
            },
        };
    }
    if (use_sink) {
        for (sel.order_by) |o| {
            const ci = partOrderIndex(sel, o.expr) orelse {
                use_sink = false;
                break;
            };
            var is_agg = false;
            for (agg_idx.items) |ai| {
                if (ai == ci) is_agg = true;
            }
            if (!is_agg) {
                use_sink = false;
                break;
            }
        }
    }

    const started = std.Io.Clock.now(.awake, io).nanoseconds;
    var ctx = PartQueryCtx{
        .io = io,
        .gpa = gpa,
        .paths = paths,
        .query = query,
        .results = results,
        .nrows = nrows,
        .sink = if (use_sink) &sink else null,
        .agg_idx = agg_idx.items,
        .distinct_items = distinct_items.items,
        .key_idx = key_idx.items,
        .distinct_sets = distinct_sets,
        .col_map = col_map,
        .ncols = ncols,
        .row_mode = row_mode,
        .row_vis = row_vis,
        .row_key_idx = row_key_idx,
        .row_key_desc = row_key_desc,
        .engines = engines,
    };
    const nthreads = @min(jobs, paths.len);
    const threads = try gpa.alloc(?std.Thread, nthreads);
    defer gpa.free(threads);
    var spawned: usize = 0;
    for (0..nthreads) |i| {
        threads[i] = std.Thread.spawn(.{ .stack_size = 8 << 20 }, partQueryWorker, .{&ctx}) catch null;
        if (threads[i] != null) spawned += 1;
    }
    if (spawned == 0) {
        partQueryWorker(&ctx);
    } else {
        for (threads) |maybe| if (maybe) |th| th.join();
    }
    if (ctx.err) |e| return e;
    if (use_sink) {
        _ = try bucketedGroups(io, gpa, sel, results, accs, key_idx.items, agg_idx.items, col_map, ncols, &sink);
        const elapsed_s = std.Io.Clock.now(.awake, io).nanoseconds - started;
        std.debug.print("partquery: {d} parts, {d:.3} ms\n", .{ paths.len, @as(f64, @floatFromInt(elapsed_s)) / 1e6 });
        return;
    }
    if (row_mode) {
        try outputRows(io, gpa, sel, results, row_vis, row_key_idx, row_key_desc);
        const elapsed_r = std.Io.Clock.now(.awake, io).nanoseconds - started;
        std.debug.print("partquery: {d} parts, {d:.3} ms\n", .{ paths.len, @as(f64, @floatFromInt(elapsed_r)) / 1e6 });
        return;
    }

    if (grouped) {
        try outputGroups(io, gpa, sel, results, accs, key_idx.items, agg_idx.items, distinct_items.items, distinct_sets, col_map, ncols);
        const elapsed_g = std.Io.Clock.now(.awake, io).nanoseconds - started;
        std.debug.print("partquery: {d} parts, {d:.3} ms\n", .{ paths.len, @as(f64, @floatFromInt(elapsed_g)) / 1e6 });
        return;
    }

    for (results, 0..) |maybe, pi| {
        const pr = maybe orelse continue;
        if (pr.rows.len == 0) continue;
        const vals = pr.rows[0];
        if (vals.len < ncols) continue;
        for (accs, 0..) |*acc, i| {
            if (acc.kind == .distinct) continue;
            if (col_map[i] >= vals.len) continue;
            const v = vals[col_map[i]];
            switch (acc.kind) {
                .count, .sum => {
                    if (!acc.init) {
                        acc.is_float = v == .float;
                        acc.init = true;
                    }
                    acc.sum += v.asFloat();
                },
                .avg => {
                    acc.sum += v.asFloat() * @as(f64, @floatFromInt(nrows[pi]));
                    acc.n += @as(f64, @floatFromInt(nrows[pi]));
                    acc.init = true;
                },
                .min => {
                    if (!acc.init or Value.order(v, acc.val) == .lt) acc.val = v;
                    acc.init = true;
                },
                .max => {
                    if (!acc.init or Value.order(v, acc.val) == .gt) acc.val = v;
                    acc.init = true;
                },
                .distinct => {},
            }
        }
    }

    var fmt = std.heap.ArenaAllocator.init(gpa);
    defer fmt.deinit();
    const fa = fmt.allocator();
    var out = std.ArrayList(u8).empty;
    defer out.deinit(gpa);
    for (accs, 0..) |acc, i| {
        if (i > 0) try out.append(gpa, '\t');
        const v: Value = if (acc.kind == .distinct) blk: {
            var si: usize = 0;
            while (si < distinct_items.items.len and distinct_items.items[si] != i) : (si += 1) {}
            const cnt = if (si < distinct_sets.len) distinct_sets[si].count() else 0;
            break :blk .{ .int = @intCast(cnt) };
        } else switch (acc.kind) {
            .count => .{ .int = @intFromFloat(acc.sum) },
            .sum => if (acc.is_float) .{ .float = acc.sum } else .{ .int = @intFromFloat(acc.sum) },
            .avg => .{ .float = if (acc.n > 0) acc.sum / acc.n else 0 },
            .min, .max => acc.val,
            .distinct => unreachable,
        };
        const sv = try engine_mod.formatValue(fa, v);
        try out.appendSlice(gpa, sv);
    }
    try out.append(gpa, '\n');
    if (!part_quiet) try std.Io.File.stdout().writeStreamingAll(io, out.items);
    const elapsed = std.Io.Clock.now(.awake, io).nanoseconds - started;
    std.debug.print("partquery: {d} parts, {d:.3} ms\n", .{ paths.len, @as(f64, @floatFromInt(elapsed)) / 1e6 });
}
fn copyValue(gpa: std.mem.Allocator, v: Value) !Value {
    return switch (v) {
        .text => |s| .{ .text = try gpa.dupe(u8, s) },
        else => v,
    };
}

fn appendKey(gpa: std.mem.Allocator, buf: *std.ArrayList(u8), v: Value) !void {
    switch (v) {
        .null => try buf.append(gpa, 0),
        .int => |x| {
            try buf.append(gpa, 1);
            try buf.appendSlice(gpa, std.mem.asBytes(&x));
        },
        .uint => |x| {
            try buf.append(gpa, 2);
            try buf.appendSlice(gpa, std.mem.asBytes(&x));
        },
        .float => |x| {
            try buf.append(gpa, 3);
            try buf.appendSlice(gpa, std.mem.asBytes(&x));
        },
        .boolean => |x| {
            try buf.append(gpa, 4);
            try buf.append(gpa, @intFromBool(x));
        },
        .text => |s| {
            try buf.append(gpa, 5);
            const n: u32 = @intCast(s.len);
            try buf.appendSlice(gpa, std.mem.asBytes(&n));
            try buf.appendSlice(gpa, s);
        },
    }
}

fn sameExpr(a: *sql.Expr, b: *sql.Expr) bool {
    return switch (a.*) {
        .column => |x| switch (b.*) {
            .column => |y| std.mem.eql(u8, x, y),
            else => false,
        },
        .int => |x| switch (b.*) {
            .int => |y| x == y,
            else => false,
        },
        .string => |x| switch (b.*) {
            .string => |y| std.mem.eql(u8, x, y),
            else => false,
        },
        .call => |x| switch (b.*) {
            .call => |y| blk: {
                if (!std.ascii.eqlIgnoreCase(x.name, y.name) or x.star != y.star or x.distinct != y.distinct or x.args.len != y.args.len) break :blk false;
                for (x.args, y.args) |xa, ya| if (!sameExpr(xa, ya)) break :blk false;
                break :blk true;
            },
            else => false,
        },
        .binary => |x| switch (b.*) {
            .binary => |y| x.op == y.op and sameExpr(x.lhs, y.lhs) and sameExpr(x.rhs, y.rhs),
            else => false,
        },
        .negate => |x| switch (b.*) {
            .negate => |y| sameExpr(x, y),
            else => false,
        },
        .case_expr => |x| switch (b.*) {
            .case_expr => |y| blk: {
                if (x.whens.len != y.whens.len) break :blk false;
                for (x.whens, y.whens) |xw, yw| if (!sameExpr(xw.cond, yw.cond) or !sameExpr(xw.then, yw.then)) break :blk false;
                if ((x.else_expr == null) != (y.else_expr == null)) break :blk false;
                if (x.else_expr) |xe| if (!sameExpr(xe, y.else_expr.?)) break :blk false;
                break :blk true;
            },
            else => false,
        },
        else => false,
    };
}

fn partOrderIndex(sel: *const sql.Select, e: *sql.Expr) ?usize {
    switch (e.*) {
        .int => |n| {
            if (n >= 1 and @as(usize, @intCast(n)) <= sel.items.len) return @intCast(n - 1);
        },
        .column => |name| {
            for (sel.items, 0..) |it, i| {
                if (it.alias) |al| if (std.ascii.eqlIgnoreCase(al, name)) return i;
                if (it.expr.* == .column) {
                    const cn = it.expr.column;
                    if (std.ascii.eqlIgnoreCase(cn, name)) return i;
                }
            }
        },
        else => {},
    }
    for (sel.items, 0..) |it, i| {
        if (sameExpr(it.expr, e)) return i;
    }
    return null;
}

fn exprIndex(e: ?*sql.Expr) ?usize {
    const x = e orelse return null;
    if (x.* == .int and x.int >= 0) return @intCast(x.int);
    return null;
}

fn finalAcc(acc: Acc) Value {
    return switch (acc.kind) {
        .count => .{ .int = @intFromFloat(acc.sum) },
        .sum => if (acc.is_float) .{ .float = acc.sum } else .{ .int = @intFromFloat(acc.sum) },
        .avg => .{ .float = if (acc.n > 0) acc.sum / acc.n else 0 },
        .min, .max => acc.val,
        .distinct => .{ .int = 0 },
    };
}

fn updateAcc(acc: *Acc, v: Value) void {
    switch (acc.kind) {
        .count, .sum => {
            if (!acc.init) {
                acc.is_float = v == .float;
                acc.init = true;
            }
            acc.sum += v.asFloat();
        },
        .min => {
            if (!acc.init or Value.order(v, acc.val) == .lt) acc.val = v;
            acc.init = true;
        },
        .max => {
            if (!acc.init or Value.order(v, acc.val) == .gt) acc.val = v;
            acc.init = true;
        },
        .avg, .distinct => {},
    }
}

const NO_SLOT: u16 = std.math.maxInt(u16);
const Group = struct { key: []const u8, koff: u32, aoff: u32 };

const GView = struct {
    keys: []const Value,
    accs: []const Acc,
    key_slot: []const u16,
    agg_slot: []const u16,
    spec_for_item: []const ?usize,
    distinct_counts: [][]usize,
    fn value(self: GView, g: Group, ci: usize, gi: usize) Value {
        if (ci < self.spec_for_item.len) {
            if (self.spec_for_item[ci]) |si| {
                return .{ .int = @as(i64, @intCast(self.distinct_counts[si][gi])) };
            }
        }
        if (ci < self.agg_slot.len and self.agg_slot[ci] != NO_SLOT) {
            return finalAcc(self.accs[g.aoff + self.agg_slot[ci]]);
        }
        if (ci < self.key_slot.len and self.key_slot[ci] != NO_SLOT) {
            return self.keys[g.koff + self.key_slot[ci]];
        }
        return .null;
    }
};

fn groupValue(sel: *const sql.Select, g: Group, view: GView, gi: usize, e: *sql.Expr) ?Value {
    const idx = partOrderIndex(sel, e) orelse return null;
    return view.value(g, idx, gi);
}

fn havingScalar(sel: *const sql.Select, g: Group, view: GView, gi: usize, e: *sql.Expr) ?Value {
    return switch (e.*) {
        .int => |x| .{ .int = x },
        .float => |x| .{ .float = x },
        .string => |x| .{ .text = x },
        .column, .call => groupValue(sel, g, view, gi, e),
        .negate => |x| blk: {
            const v = havingScalar(sel, g, view, gi, x) orelse break :blk null;
            break :blk switch (v) {
                .int => |n| .{ .int = -n },
                .float => |n| .{ .float = -n },
                else => null,
            };
        },
        else => null,
    };
}

fn havingEval(sel: *const sql.Select, g: Group, view: GView, gi: usize, e: *sql.Expr) bool {
    switch (e.*) {
        .binary => |b| {
            if (b.op == .and_op) return havingEval(sel, g, view, gi, b.lhs) and havingEval(sel, g, view, gi, b.rhs);
            if (b.op == .or_op) return havingEval(sel, g, view, gi, b.lhs) or havingEval(sel, g, view, gi, b.rhs);
            const l = havingScalar(sel, g, view, gi, b.lhs) orelse return true;
            const r = havingScalar(sel, g, view, gi, b.rhs) orelse return true;
            const ord = Value.order(l, r);
            return switch (b.op) {
                .eq => ord == .eq,
                .neq => ord != .eq,
                .lt => ord == .lt,
                .le => ord != .gt,
                .gt => ord == .gt,
                .ge => ord != .lt,
                else => true,
            };
        },
        .not => |x| return !havingEval(sel, g, view, gi, x),
        else => {
            const v = havingScalar(sel, g, view, gi, e) orelse return true;
            return v.asFloat() != 0;
        },
    }
}

const RowRef = struct { part: usize, row: []Value };

fn sortRowRefs(refs: []RowRef, key_idx: []const usize, key_desc: []const bool) void {
    const Ctx = struct {
        key_idx: []const usize,
        key_desc: []const bool,
        fn less(self: @This(), a: RowRef, b: RowRef) bool {
            for (self.key_idx, self.key_desc) |ci, desc| {
                const va = if (ci < a.row.len) a.row[ci] else Value.null;
                const vb = if (ci < b.row.len) b.row[ci] else Value.null;
                const ord = Value.order(va, vb);
                if (ord == .eq) continue;
                return if (desc) ord == .gt else ord == .lt;
            }
            return false;
        }
    };
    if (key_idx.len > 0) std.mem.sort(RowRef, refs, Ctx{ .key_idx = key_idx, .key_desc = key_desc }, Ctx.less);
}

fn outputRows(io: std.Io, gpa: std.mem.Allocator, sel: *const sql.Select, results: []?PartResult, row_vis: []const usize, key_idx: []const usize, key_desc: []const bool) !void {
    var refs = std.ArrayList(RowRef).empty;
    defer refs.deinit(gpa);
    var vis: usize = 0;
    for (results, 0..) |maybe, pi| {
        const pr = maybe orelse continue;
        if (vis == 0 and row_vis[pi] > 0) vis = row_vis[pi];
        for (pr.rows) |row| try refs.append(gpa, .{ .part = pi, .row = row });
    }
    if (vis == 0) vis = if (sel.items.len > 0) sel.items.len else 1;

    sortRowRefs(refs.items, key_idx, key_desc);

    const off = exprIndex(sel.offset) orelse 0;
    const lim = exprIndex(sel.limit) orelse refs.items.len;
    const start = @min(off, refs.items.len);
    const end = @min(start + lim, refs.items.len);

    var fmt = std.heap.ArenaAllocator.init(gpa);
    defer fmt.deinit();
    const fa = fmt.allocator();
    var out = std.ArrayList(u8).empty;
    defer out.deinit(gpa);
    for (refs.items[start..end]) |ref| {
        const ncols = @min(vis, ref.row.len);
        for (ref.row[0..ncols], 0..) |v, ci| {
            if (ci > 0) try out.append(gpa, '\t');
            const sv = try engine_mod.formatValue(fa, v);
            try out.appendSlice(gpa, sv);
        }
        try out.append(gpa, '\n');
    }
    if (!part_quiet) try std.Io.File.stdout().writeStreamingAll(io, out.items);
}

fn outputGroups(io: std.Io, gpa: std.mem.Allocator, sel: *const sql.Select, results: []?PartResult, accs: []const Acc, key_idx: []const usize, agg_idx: []const usize, distinct_items: []const usize, distinct_sets: []const std.StringHashMap(void), col_map: []const usize, ncols: usize) !void {
    if (distinct_items.len == 0 and try bucketedGroups(io, gpa, sel, results, accs, key_idx, agg_idx, col_map, ncols, null)) return;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();
    var groups = std.ArrayList(Group).empty;
    defer groups.deinit(gpa);
    var map = std.StringHashMap(usize).init(gpa);
    defer map.deinit();
    var kb = std.ArrayList(u8).empty;
    defer kb.deinit(gpa);
    var key_store = std.ArrayList(Value).empty;
    defer key_store.deinit(gpa);
    var acc_store = std.ArrayList(Acc).empty;
    defer acc_store.deinit(gpa);
    const key_slot = try gpa.alloc(u16, sel.items.len);
    defer gpa.free(key_slot);
    const agg_slot = try gpa.alloc(u16, sel.items.len);
    defer gpa.free(agg_slot);
    @memset(key_slot, NO_SLOT);
    @memset(agg_slot, NO_SLOT);
    for (key_idx, 0..) |ki, ks| key_slot[ki] = @intCast(ks);
    for (agg_idx, 0..) |ai, as| agg_slot[ai] = @intCast(as);
    var count_idx: ?usize = null;
    for (agg_idx) |ai| {
        if (accs[ai].kind == .count) {
            count_idx = ai;
            break;
        }
    }

    var has_minmax = false;
    for (accs) |acc| if (acc.kind == .min or acc.kind == .max) {
        has_minmax = true;
    };
    for (0..results.len) |pi| {
        const maybe = &results[pi];
        const pr = maybe.* orelse continue;
        for (pr.rows) |row| {
            if (row.len < ncols) continue;
            kb.clearRetainingCapacity();
            for (key_idx) |ki| try appendKey(gpa, &kb, row[col_map[ki]]);
            const gop = try map.getOrPut(kb.items);
            var gi: usize = undefined;
            if (gop.found_existing) {
                gi = gop.value_ptr.*;
            } else {
                gi = groups.items.len;
                const koff: u32 = @intCast(key_store.items.len);
                for (key_idx) |_| try key_store.append(gpa, .null);
                for (key_idx, 0..) |ki, ks| key_store.items[koff + ks] = try copyValue(aa, row[col_map[ki]]);
                const aoff: u32 = @intCast(acc_store.items.len);
                for (agg_idx) |ai| try acc_store.append(gpa, .{ .kind = accs[ai].kind });
                gop.value_ptr.* = gi;
                const key = try aa.dupe(u8, kb.items);
                try groups.append(gpa, .{ .key = key, .koff = koff, .aoff = aoff });
                gop.key_ptr.* = key;
            }
            const g = groups.items[gi];
            for (agg_idx) |ai| {
                if (accs[ai].kind == .distinct) continue;
                const ap = &acc_store.items[g.aoff + agg_slot[ai]];
                if (accs[ai].kind == .avg) {
                    const n = if (count_idx) |ci| row[col_map[ci]].asFloat() else 1;
                    ap.sum += row[col_map[ai]].asFloat() * n;
                    ap.n += n;
                    ap.init = true;
                } else updateAcc(ap, row[col_map[ai]]);
            }
        }
        if (!has_minmax) {
            freePartResult(gpa, pr);
            maybe.* = null;
        }
    }

    const spec_for_item = try gpa.alloc(?usize, sel.items.len);
    defer gpa.free(spec_for_item);
    @memset(spec_for_item, null);
    for (distinct_items, 0..) |it, si| spec_for_item[it] = si;
    const distinct_counts = try gpa.alloc([]usize, distinct_items.len);
    defer {
        for (distinct_counts) |c| gpa.free(c);
        gpa.free(distinct_counts);
    }
    for (distinct_counts, 0..) |*c, si| {
        c.* = try gpa.alloc(usize, groups.items.len);
        @memset(c.*, 0);
        var kit = distinct_sets[si].iterator();
        while (kit.next()) |entry| {
            const k = entry.key_ptr.*;
            if (k.len < 4) continue;
            const glen: usize = std.mem.readInt(u32, k[0..4], .little);
            if (4 + glen > k.len) continue;
            const gkey = k[4 .. 4 + glen];
            const gi = map.get(gkey) orelse continue;
            c.*[gi] += 1;
        }
    }
    const view = GView{
        .keys = key_store.items,
        .accs = acc_store.items,
        .key_slot = key_slot,
        .agg_slot = agg_slot,
        .spec_for_item = spec_for_item,
        .distinct_counts = distinct_counts,
    };

    const idxs = try gpa.alloc(u32, groups.items.len);
    defer gpa.free(idxs);
    for (idxs, 0..) |*x, i| x.* = @intCast(i);
    var keep = std.ArrayList(u32).empty;
    defer keep.deinit(gpa);
    const src: []u32 = if (sel.having) |h| blk: {
        for (idxs) |gi| if (havingEval(sel, groups.items[gi], view, gi, h)) try keep.append(gpa, gi);
        break :blk keep.items;
    } else idxs;

    const off = exprIndex(sel.offset) orelse 0;
    const lim = exprIndex(sel.limit) orelse src.len;
    var top = std.ArrayList(u32).empty;
    defer top.deinit(gpa);
    var final_src: []const u32 = src;
    if (sel.order_by.len > 0) {
        const ocols = try gpa.alloc(usize, sel.order_by.len);
        defer gpa.free(ocols);
        const odesc = try gpa.alloc(bool, sel.order_by.len);
        defer gpa.free(odesc);
        for (sel.order_by, 0..) |o, oi| {
            ocols[oi] = partOrderIndex(sel, o.expr) orelse return error.UnsupportedOrder;
            odesc[oi] = o.desc;
        }
        const Ctx = struct {
            groups: []Group,
            view: GView,
            ocols: []const usize,
            odesc: []const bool,
            fn value(self: @This(), gi: u32, col: usize) Value {
                return self.view.value(self.groups[gi], col, gi);
            }
            fn less(self: @This(), a: u32, b: u32) bool {
                for (self.ocols, self.odesc) |col, desc| {
                    const ord = Value.order(self.value(a, col), self.value(b, col));
                    if (ord == .eq) continue;
                    return if (desc) ord == .gt else ord == .lt;
                }
                return false;
            }
            fn worse(self: @This(), a: u32, b: u32) bool {
                return self.less(b, a);
            }
            fn siftUp(self: @This(), h: []u32, start_i: usize) void {
                var i = start_i;
                while (i > 0) {
                    const p = (i - 1) / 2;
                    if (!self.worse(h[i], h[p])) break;
                    std.mem.swap(u32, &h[i], &h[p]);
                    i = p;
                }
            }
            fn siftDown(self: @This(), h: []u32, start_i: usize) void {
                var i = start_i;
                while (true) {
                    const l = 2 * i + 1;
                    if (l >= h.len) break;
                    var w = l;
                    if (l + 1 < h.len and self.worse(h[l + 1], h[l])) w = l + 1;
                    if (!self.worse(h[w], h[i])) break;
                    std.mem.swap(u32, &h[w], &h[i]);
                    i = w;
                }
            }
        };
        const ctx = Ctx{ .groups = groups.items, .view = view, .ocols = ocols, .odesc = odesc };
        const want = if (sel.limit != null) @min(src.len, off + lim) else src.len;
        if (sel.limit != null and want < src.len) {
            try top.ensureTotalCapacity(gpa, want);
            for (src) |gi| {
                if (top.items.len < want) {
                    top.appendAssumeCapacity(gi);
                    ctx.siftUp(top.items, top.items.len - 1);
                } else if (want > 0 and ctx.less(gi, top.items[0])) {
                    top.items[0] = gi;
                    ctx.siftDown(top.items, 0);
                }
            }
            std.mem.sort(u32, top.items, ctx, Ctx.less);
            final_src = top.items;
        } else {
            std.mem.sort(u32, src, ctx, Ctx.less);
        }
    }

    const start = @min(off, final_src.len);
    const end = @min(start + lim, final_src.len);

    var fmt = std.heap.ArenaAllocator.init(gpa);
    defer fmt.deinit();
    const fa = fmt.allocator();
    var out = std.ArrayList(u8).empty;
    defer out.deinit(gpa);
    for (final_src[start..end]) |gi| {
        const g = groups.items[gi];
        for (sel.items, 0..) |_, ci| {
            if (ci > 0) try out.append(gpa, '\t');
            const v = view.value(g, ci, gi);
            const sv = try engine_mod.formatValue(fa, v);
            try out.appendSlice(gpa, sv);
        }
        try out.append(gpa, '\n');
    }
    if (!part_quiet) try std.Io.File.stdout().writeStreamingAll(io, out.items);
}
fn loadFile(engine: *engine_mod.Engine, io: std.Io, gpa: std.mem.Allocator, path: []const u8) !void {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var rbuf: [1 << 20]u8 = undefined;
    var r = file.reader(io, &rbuf);
    const rd = &r.interface;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const header = (rd.takeDelimiterInclusive('\n') catch return error.BadHeader);
    const schema_line = if (std.mem.startsWith(u8, header, "#schema:")) header["#schema:".len..] else return error.BadHeader;
    const defs0 = try parseSchemaDefs(a, schema_line);
    const defs = try a.alloc(engine_mod.ColumnDef, defs0.len);
    @memcpy(defs, defs0);
    for (defs) |*d| {
        if (std.ascii.eqlIgnoreCase(d.type_name, "int") or std.ascii.eqlIgnoreCase(d.type_name, "integer") or std.ascii.eqlIgnoreCase(d.type_name, "int4")) d.type_name = "bigint";
    }
    try engine.createIfMissing("hits", defs);
    const start = std.Io.Clock.now(.awake, io).nanoseconds;
    var n: usize = 0;
    var vals = std.ArrayList(Value).empty;
    defer vals.deinit(gpa);
    while (true) {
        const line = rd.takeDelimiterInclusive('\n') catch break;
        if (line.len == 0) break;
        const trimmed = std.mem.trimEnd(u8, line, "\r\n");
        if (trimmed.len == 0) continue;
        vals.clearRetainingCapacity();
        var it = std.mem.splitScalar(u8, trimmed, '\t');
        while (it.next()) |cell| {
            if (std.mem.eql(u8, cell, "\\N") or std.ascii.eqlIgnoreCase(cell, "NULL")) {
                try vals.append(gpa, .null);
                continue;
            }
            const ty = if (vals.items.len < defs.len) engine_mod.mapType(defs[vals.items.len].type_name) else .int;
            if (ty == .text or ty == .date or ty == .timestamp) {
                try vals.append(gpa, .{ .text = cell });
            } else {
                const iv = std.fmt.parseInt(i64, cell, 10) catch 0;
                try vals.append(gpa, .{ .int = iv });
            }
        }
        try engine.insertRow("hits", vals.items);
        n += 1;
    }
    const elapsed_ns = std.Io.Clock.now(.awake, io).nanoseconds - start;
    const secs = @as(f64, @floatFromInt(elapsed_ns)) / 1e9;
    std.debug.print("loaded {d} rows into hits in {d:.3} s ({d:.0} rows/s)\n", .{ n, secs, @as(f64, @floatFromInt(n)) / secs });
    const t0 = std.Io.Clock.now(.awake, io).nanoseconds;
    try engine.buildColumnar("hits");
    const t1 = std.Io.Clock.now(.awake, io).nanoseconds;
    std.debug.print("columnar conversion {d:.3} s\n", .{@as(f64, @floatFromInt(t1 - t0)) / 1e9});
}
fn benchFileLazy(db: *storage.Db, io: std.Io, gpa: std.mem.Allocator, path: []const u8, repeat: usize) !void {
    const src = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(8 * 1024 * 1024));
    defer gpa.free(src);
    const stmts = try sql.splitStatements(gpa, src);
    defer gpa.free(stmts);
    if (std.c.getenv("ZHDB_MEMLOG") != null) std.debug.print("[mem] load rss={d} hwm={d} MB\n", .{ rssLine(io, "VmRSS:") / 1024, rssLine(io, "VmHWM:") / 1024 });
    var idx: usize = 0;
    for (stmts) |text| {
        idx += 1;
        const q = std.mem.trim(u8, text, " \t\r\n");
        if (q.len == 0) continue;
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var parser = sql.Parser.init(a, q) catch continue;
        const stmt = parser.parseStatement() catch continue;
        if (stmt != .select) {
            std.debug.print("q{d}\tERROR\tNotLazyEligible\n", .{idx});
            continue;
        }
        const plan = storage.Db.planLazy(db, stmt.select) catch |e| {
            std.debug.print("q{d}\tERROR\t{s}\n", .{ idx, @errorName(e) });
            continue;
        };
        var best: f64 = std.math.inf(f64);
        var out: i128 = 0;
        var avg_val: f64 = 0;
        var attempt: usize = 0;
        while (attempt < repeat) : (attempt += 1) {
            const start = std.Io.Clock.now(.awake, io).nanoseconds;
            const r = db.streamAgg(plan.ci, plan.agg, plan.filter, null) catch |e| {
                std.debug.print("q{d}\tERROR\t{s}\n", .{ idx, @errorName(e) });
                break;
            };
            const raw_ns = std.Io.Clock.now(.awake, io).nanoseconds - start;
            const ns: i64 = if (raw_ns > 0 and raw_ns < std.math.maxInt(i64)) @intCast(raw_ns) else 0;
            const ms = @as(f64, @floatFromInt(ns)) / 1e6;
            if (ms < best) best = ms;
            out = switch (plan.agg) {
                .count => @intCast(r.count),
                .sum => r.sum,
                .min => r.min,
                .max => r.max,
            };
            avg_val = if (r.count > 0) @as(f64, @floatFromInt(r.sum)) / @as(f64, @floatFromInt(r.count)) else 0;
        }
        if (plan.avg) {
            var ab = std.ArrayList(u8).empty;
            defer ab.deinit(gpa);
            try ab.appendSlice(gpa, try engine_mod.formatValue(gpa, .{ .float = avg_val }));
            std.debug.print("   -> {s}\n", .{ab.items});
        } else {
            std.debug.print("   -> {d}\n", .{out});
        }
        std.debug.print("q{d}\t{d:.3} ms\t1 rows\n", .{ idx, best });
    }
}
const ProjCol = struct { name: []const u8, kind: u8 };
const ProjMeta = struct { nrows: usize, cols: []ProjCol };

fn readSnapMeta(a: std.mem.Allocator, bytes: []const u8) !ProjMeta {
    if (bytes.len < 4 or !std.mem.eql(u8, bytes[0..4], "ZDB1")) return error.BadSnapshot;
    var pos: usize = 4;
    _ = std.mem.readInt(u32, bytes[pos..][0..4], .little);
    pos += 4;
    const nrows: usize = @intCast(std.mem.readInt(u64, bytes[pos..][0..8], .little));
    pos += 8;
    const ncols: usize = @intCast(std.mem.readInt(u32, bytes[pos..][0..4], .little));
    pos += 4;
    const cols = try a.alloc(ProjCol, ncols);
    for (0..ncols) |i| {
        const nl: usize = @intCast(std.mem.readInt(u16, bytes[pos..][0..2], .little));
        pos += 2;
        cols[i] = .{ .name = bytes[pos .. pos + nl], .kind = bytes[pos + nl] };
        pos += nl + 1;
        pos += 1; // has_nulls
    }
    return .{ .nrows = nrows, .cols = cols };
}

fn identChar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_';
}

fn scanColRefs(e: *sql.Expr, name: []const u8, safe: *bool, unsafe_ref: *bool) void {
    switch (e.*) {
        .column => |n| {
            if (std.ascii.eqlIgnoreCase(n, name)) unsafe_ref.* = true;
        },
        .column_idx, .int, .float, .param, .string, .null_lit, .star, .star_table => {},
        .binary => |b| {
            scanColRefs(b.lhs, name, safe, unsafe_ref);
            scanColRefs(b.rhs, name, safe, unsafe_ref);
        },
        .negate => |x| scanColRefs(x, name, safe, unsafe_ref),
        .bitnot => |x| scanColRefs(x, name, safe, unsafe_ref),
        .not => |x| scanColRefs(x, name, safe, unsafe_ref),
        .is_null => |x| scanColRefs(x.operand, name, safe, unsafe_ref),
        .like => |x| {
            scanColRefs(x.operand, name, safe, unsafe_ref);
            scanColRefs(x.pattern, name, safe, unsafe_ref);
        },
        .in_list => |x| {
            scanColRefs(x.operand, name, safe, unsafe_ref);
            for (x.items) |it| scanColRefs(it, name, safe, unsafe_ref);
        },
        .between => |x| {
            scanColRefs(x.operand, name, safe, unsafe_ref);
            scanColRefs(x.low, name, safe, unsafe_ref);
            scanColRefs(x.high, name, safe, unsafe_ref);
        },
        .call => |c| {
            for (c.args) |ag| scanColRefs(ag, name, safe, unsafe_ref);
        },
        .cast => |x| scanColRefs(x.operand, name, safe, unsafe_ref),
        .field => |x| scanColRefs(x.base, name, safe, unsafe_ref),
        .subscript => |x| {
            scanColRefs(x.operand, name, safe, unsafe_ref);
            scanColRefs(x.index, name, safe, unsafe_ref);
        },
        .row => |xs| {
            for (xs) |x| scanColRefs(x, name, safe, unsafe_ref);
        },
        .case_expr => |c| {
            for (c.whens) |w| scanColRefs(w.cond, name, safe, unsafe_ref);
            const else_empty = if (c.else_expr) |el| (el.* == .string and el.string.len == 0) else false;
            var then_hits = false;
            for (c.whens) |w| {
                if (w.then.* == .column and std.ascii.eqlIgnoreCase(w.then.column, name)) {
                    then_hits = true;
                } else {
                    scanColRefs(w.then, name, safe, unsafe_ref);
                }
            }
            if (then_hits) {
                if (else_empty and c.whens.len == 1) safe.* = true else unsafe_ref.* = true;
            }
        },
        else => {},
    }
}

fn sqlIdsOnlyMask(a: std.mem.Allocator, sel: *sql.Select, meta: ProjMeta) ![]bool {
    const m = try a.alloc(bool, meta.cols.len);
    @memset(m, false);
    for (meta.cols, 0..) |c, ci| {
        if (c.kind == 0 or c.kind == 1) continue;
        var safe = false;
        var unsafe_ref = false;
        for (sel.items) |it| scanColRefs(it.expr, c.name, &safe, &unsafe_ref);
        for (sel.group_by) |g| scanColRefs(g, c.name, &safe, &unsafe_ref);
        if (sel.where) |w| scanColRefs(w, c.name, &safe, &unsafe_ref);
        if (sel.having) |h| scanColRefs(h, c.name, &safe, &unsafe_ref);
        for (sel.order_by) |o| scanColRefs(o.expr, c.name, &safe, &unsafe_ref);
        if (safe and !unsafe_ref) m[ci] = true;
    }
    return m;
}

fn sqlKeepMask(a: std.mem.Allocator, text: []const u8, meta: ProjMeta) ![]bool {
    const keep = try a.alloc(bool, meta.cols.len);
    @memset(keep, false);
    var i: usize = 0;
    while (i < text.len) {
        if (!identChar(text[i])) {
            i += 1;
            continue;
        }
        const st = i;
        while (i < text.len and identChar(text[i])) i += 1;
        const w = text[st..i];
        for (meta.cols, 0..) |c, ci| {
            if (keep[ci]) continue;
            if (std.ascii.eqlIgnoreCase(w, c.name)) keep[ci] = true;
        }
    }
    return keep;
}

fn starSelect(sel: *sql.Select) bool {
    for (sel.items) |it| {
        switch (it.expr.*) {
            .star, .star_table => return true,
            else => {},
        }
    }
    return false;
}

const StarHit = struct { v: i64, ri: u32 };

fn likeNeedle(sel: *sql.Select, col_name: *[]const u8, needle: *[]const u8, ci_mode: *bool) bool {
    const w = sel.where orelse return false;
    const lk = switch (w.*) {
        .like => |x| x,
        else => return false,
    };
    if (lk.negated or lk.similar) return false;
    if (lk.escape != '\\') return false;
    switch (lk.operand.*) {
        .column => |n| col_name.* = n,
        .column_idx => |c| col_name.* = c.name,
        else => return false,
    }
    const pat = switch (lk.pattern.*) {
        .string => |x| x,
        else => return false,
    };
    ci_mode.* = lk.ci;
    if (pat.len < 2 or pat[0] != '%' or pat[pat.len - 1] != '%') return false;
    const mid = pat[1 .. pat.len - 1];
    if (std.mem.indexOfAny(u8, mid, "%_") != null) return false;
    needle.* = mid;
    return true;
}

fn containsCi(hay: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (hay.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn starLateRun(
    a: std.mem.Allocator,
    io: std.Io,
    gpa: std.mem.Allocator,
    db_path: []const u8,
    sel: *sql.Select,
    out: *std.ArrayList([]Value),
) !bool {
    if (sel.limit == null) return false;
    const lim = switch (sel.limit.?.*) {
        .int => |v| v,
        else => return false,
    };
    if (lim <= 0 or lim > 1024) return false;
    var str_name: []const u8 = "";
    var needle: []const u8 = "";
    var ci_mode = false;
    const has_like = likeNeedle(sel, &str_name, &needle, &ci_mode);
    if (!has_like) {
        // `SELECT * FROM hits LIMIT n` (no filter, no ORDER BY): read just the
        // first n rows block-by-block instead of materializing every column.
        if (sel.order_by.len != 0 or sel.where != null) return false;
        const f0 = try std.Io.Dir.cwd().openFile(io, db_path, .{});
        const size0: u64 = (try f0.stat(io)).size;
        var db0 = try storage.Db.open(gpa, io, f0, size0, 8);
        defer db0.deinit();
        defer f0.close(io);
        const take0 = @min(@as(usize, @intCast(lim)), db0.nrows);
        if (std.c.getenv("ZHDB_PROF") != null) std.debug.print("[star] fast-path rows={d}\n", .{take0});
        const rows_out = try a.alloc([]Value, take0);
        for (rows_out) |*rr| rr.* = try a.alloc(Value, db0.cols.len);
        const ibuf0 = try gpa.alloc(i64, 8192);
        defer gpa.free(ibuf0);
        var sbuf0 = try gpa.alloc(u8, 1 << 20);
        defer gpa.free(sbuf0);
        var fb0 = try gpa.alloc(u8, 8192 * 8);
        defer gpa.free(fb0);
        // Column-major fill: read one column's block, then release its
        // dictionary before moving on, so the peak is one dictionary, not all.
        for (db0.cols, 0..) |c, ci2| {
            switch (c.kind) {
                .int => {
                    try db0.readIntBlock(ci2, 0, ibuf0);
                    for (0..take0) |r| rows_out[r][ci2] = .{ .int = ibuf0[r] };
                },
                .float => {
                    const need = db0.cols[ci2].blocks[0].rows * 8;
                    if (fb0.len < need) {
                        gpa.free(fb0);
                        fb0 = try gpa.alloc(u8, need);
                    }
                    const raw = try db0.readBlockBytes(ci2, 0, fb0);
                    for (0..take0) |r| rows_out[r][ci2] = .{ .float = @bitCast(std.mem.readInt(u64, raw[r * 8 ..][0..8], .little)) };
                },
                .str => {
                    const rows2 = db0.cols[ci2].blocks[0].rows;
                    var blob: []const u8 = undefined;
                    while (true) {
                        blob = db0.readBlockBytes(ci2, 0, sbuf0) catch |e| {
                            if (e == error.BufferTooSmall and sbuf0.len < (1 << 30)) {
                                gpa.free(sbuf0);
                                sbuf0 = try gpa.alloc(u8, sbuf0.len * 2);
                                continue;
                            }
                            return e;
                        };
                        break;
                    }
                    for (0..take0) |r| {
                        const o0: usize = std.mem.readInt(u32, blob[r * 4 ..][0..4], .little);
                        const o1: usize = std.mem.readInt(u32, blob[(r + 1) * 4 ..][0..4], .little);
                        const txt = blob[(rows2 + 1) * 4 + o0 .. (rows2 + 1) * 4 + o1];
                        rows_out[r][ci2] = .{ .text = try a.dupe(u8, txt) };
                    }
                    db0.releaseDicts();
                },
            }
        }
        for (rows_out) |rr| try out.append(a, rr);
        return true;
    }
    if (sel.order_by.len != 1) return false;
    const ord = sel.order_by[0];
    if (ord.desc) return false;
    const order_name = switch (ord.expr.*) {
        .column => |n| n,
        .column_idx => |c| c.name,
        else => return false,
    };
    const f = try std.Io.Dir.cwd().openFile(io, db_path, .{});
    const size: u64 = (try f.stat(io)).size;
    var db = try storage.Db.open(gpa, io, f, size, 8);
    defer db.deinit();
    defer f.close(io);
    const sci = db.findColumn(str_name) orelse return false;
    const oci = db.findColumn(order_name) orelse return false;
    if (db.cols[sci].kind != .str or db.cols[oci].kind != .int) return false;
    const nb = db.blockCount(sci);
    var text_cap: usize = 1 << 20;
    var text_buf = try gpa.alloc(u8, text_cap);
    defer gpa.free(text_buf);
    const ord_buf = try gpa.alloc(i64, 8192);
    defer gpa.free(ord_buf);
    var hits = std.ArrayList(StarHit).empty;
    defer hits.deinit(gpa);
    var bi: usize = 0;
    while (bi < nb) : (bi += 1) {
        const rows = db.cols[sci].blocks[bi].rows;
        var blob: []const u8 = undefined;
        while (true) {
            blob = db.readBlockBytes(sci, bi, text_buf) catch |e| {
                if (e == error.BufferTooSmall and text_cap < (1 << 30)) {
                    gpa.free(text_buf);
                    text_cap *= 2;
                    text_buf = try gpa.alloc(u8, text_cap);
                    continue;
                }
                return e;
            };
            break;
        }
        try db.readIntBlock(oci, bi, ord_buf);
        var r: usize = 0;
        while (r < rows) : (r += 1) {
            const o0: usize = std.mem.readInt(u32, blob[r * 4 ..][0..4], .little);
            const o1: usize = std.mem.readInt(u32, blob[(r + 1) * 4 ..][0..4], .little);
            const txt = blob[(rows + 1) * 4 + o0 .. (rows + 1) * 4 + o1];
            const ok = if (ci_mode) containsCi(txt, needle) else std.mem.indexOf(u8, txt, needle) != null;
            if (!ok) continue;
            try hits.append(gpa, .{ .v = ord_buf[r], .ri = @intCast(bi * 8192 + r) });
        }
    }
    const Ctx = struct {
        fn less(_: void, x: StarHit, y: StarHit) bool {
            if (x.v != y.v) return x.v < y.v;
            return x.ri < y.ri;
        }
    };
    std.mem.sort(StarHit, hits.items, {}, Ctx.less);
    const take = @min(@as(usize, @intCast(lim)), hits.items.len);
    const rows_out = try a.alloc([]Value, take);
    for (rows_out) |*rr| rr.* = try a.alloc(Value, db.cols.len);
    const ibuf = try gpa.alloc(i64, 8192);
    defer gpa.free(ibuf);
    var sbuf = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(sbuf);
    var fb = try gpa.alloc(u8, 8192 * 8);
    defer gpa.free(fb);
    // Column-major: one column's blocks at a time, releasing its dictionary
    // before the next column, so the peak is one dictionary instead of all.
    for (db.cols, 0..) |c, ci2| {
        switch (c.kind) {
            .int => {
                var kk: usize = 0;
                while (kk < take) : (kk += 1) {
                    const ri2: usize = hits.items[kk].ri;
                    const qbi = ri2 / 8192;
                    const idx = ri2 % 8192;
                    try db.readIntBlock(ci2, qbi, ibuf);
                    rows_out[kk][ci2] = .{ .int = ibuf[idx] };
                }
            },
            .float => {
                var kk: usize = 0;
                while (kk < take) : (kk += 1) {
                    const ri2: usize = hits.items[kk].ri;
                    const qbi = ri2 / 8192;
                    const idx = ri2 % 8192;
                    const need = db.cols[ci2].blocks[qbi].rows * 8;
                    if (fb.len < need) {
                        gpa.free(fb);
                        fb = try gpa.alloc(u8, need);
                    }
                    const raw = try db.readBlockBytes(ci2, qbi, fb);
                    rows_out[kk][ci2] = .{ .float = @bitCast(std.mem.readInt(u64, raw[idx * 8 ..][0..8], .little)) };
                }
            },
            .str => {
                var kk: usize = 0;
                while (kk < take) : (kk += 1) {
                    const ri2: usize = hits.items[kk].ri;
                    const qbi = ri2 / 8192;
                    const idx = ri2 % 8192;
                    const rows2 = db.cols[ci2].blocks[qbi].rows;
                    var blob: []const u8 = undefined;
                    while (true) {
                        blob = db.readBlockBytes(ci2, qbi, sbuf) catch |e| {
                            if (e == error.BufferTooSmall and sbuf.len < (1 << 30)) {
                                gpa.free(sbuf);
                                sbuf = try gpa.alloc(u8, sbuf.len * 2);
                                continue;
                            }
                            return e;
                        };
                        break;
                    }
                    const o0: usize = std.mem.readInt(u32, blob[idx * 4 ..][0..4], .little);
                    const o1: usize = std.mem.readInt(u32, blob[(idx + 1) * 4 ..][0..4], .little);
                    const txt = blob[(rows2 + 1) * 4 + o0 .. (rows2 + 1) * 4 + o1];
                    rows_out[kk][ci2] = .{ .text = try a.dupe(u8, txt) };
                }
                db.releaseDicts();
            },
        }
    }
    for (rows_out) |rr| try out.append(a, rr);
    return true;
}

fn benchProjected(
    engine: *engine_mod.Engine,
    io: std.Io,
    gpa: std.mem.Allocator,
    db_path: []const u8,
    script: []const u8,
    repeat: usize,
) !void {
    const file = try std.Io.Dir.cwd().openFile(io, db_path, .{});
    const fsize: usize = @intCast((try file.stat(io)).size);
    const bytes = try std.posix.mmap(null, fsize, .{ .READ = true }, .{ .TYPE = .PRIVATE }, file.handle, 0);
    file.close(io);
    var meta_arena = std.heap.ArenaAllocator.init(gpa);
    defer meta_arena.deinit();
    const meta = try readSnapMeta(meta_arena.allocator(), bytes);
    columnar_mod.proj_mode = true;
    const defs = try gpa.alloc(engine_mod.ColumnDef, meta.cols.len);
    defer gpa.free(defs);
    for (meta.cols, 0..) |c, i| defs[i] = .{ .name = c.name, .type_name = switch (c.kind) { 0 => "int", 1 => "double", else => "text" } };
    try engine.createIfMissing("hits", defs);
    const src = try std.Io.Dir.cwd().readFileAlloc(io, script, gpa, .limited(8 * 1024 * 1024));
    defer gpa.free(src);
    const stmts = try sql.splitStatements(gpa, src);
    defer gpa.free(stmts);
    var idx: usize = 0;
    for (stmts) |text| {
        idx += 1;
        const q = std.mem.trim(u8, text, " \t\r\n");
        if (q.len == 0) continue;
        var qarena = std.heap.ArenaAllocator.init(gpa);
        const a = qarena.allocator();
        var parser = sql.Parser.init(a, q) catch continue;
        const stmt = parser.parseStatement() catch continue;
        if (stmt != .select) {
            std.debug.print("q{d}\tERROR\tNotSelect\n", .{idx});
            qarena.deinit();
            continue;
        }
        const sel = stmt.select;
        if (starSelect(sel)) {
            const empty0 = try gpa.create(columnar_mod.Table);
            empty0.* = .{ .nrows = 0, .cols = &.{}, .data = &.{}, .enc = &.{}, .valid = &.{}, .stats = &.{}, .heap = gpa, .arena = columnar_mod.ChunkArena.init(gpa) };
            try engine.adoptColumnar("hits", empty0);
            var out = std.ArrayList([]Value).empty;
            const t0 = std.Io.Clock.now(.awake, io).nanoseconds;
            const ok = starLateRun(a, io, gpa, db_path, sel, &out) catch false;
            const t1 = std.Io.Clock.now(.awake, io).nanoseconds;
            if (!ok) {
                std.debug.print("q{d}\tERROR\tStarShapeUnsupported\n", .{idx});
                qarena.deinit();
                continue;
            }
            for (out.items) |row| {
                var line = std.ArrayList(u8).empty;
                defer line.deinit(a);
                for (row, 0..) |v, ci2| {
                    if (ci2 > 0) try line.append(a, '\t');
                    try line.appendSlice(a, try engine_mod.formatValue(a, v));
                }
                std.debug.print("   -> {s}\n", .{line.items});
            }
            const ms = @as(f64, @floatFromInt(t1 - t0)) / 1e6;
            std.debug.print("q{d}\t{d:.3} ms\t{d} rows\n", .{ idx, ms, out.items.len });
            if (std.c.getenv("ZHDB_MEMLOG") != null) std.debug.print("[mem] q{d} rss={d} hwm={d} MB\n", .{ idx, rssLine(io, "VmRSS:") / 1024, rssLine(io, "VmHWM:") / 1024 });
            qarena.deinit();
            continue;
        }
        const keep = try sqlKeepMask(a, q, meta);
        const ids_only = try sqlIdsOnlyMask(a, sel, meta);
        var any_ids = false;
        for (ids_only) |b| {
            if (b) any_ids = true;
        }
        if (std.c.getenv("ZHDB_PROF") != null) {
            std.debug.print("  [proj] q{d} keep:", .{idx});
            for (meta.cols, 0..) |mc, mi| if (keep[mi]) std.debug.print(" {s}", .{mc.name});
            std.debug.print(" | spill-dict:", .{});
            for (meta.cols, 0..) |mc, mi| if (ids_only[mi]) std.debug.print(" {s}", .{mc.name});
            std.debug.print("\n", .{});
        }
        // drop previous table before loading the next one
        const empty = try gpa.create(columnar_mod.Table);
        empty.* = .{ .nrows = 0, .cols = &.{}, .data = &.{}, .enc = &.{}, .valid = &.{}, .stats = &.{}, .heap = gpa, .arena = columnar_mod.ChunkArena.init(gpa) };
        try engine.adoptColumnar("hits", empty);
        const t0 = std.Io.Clock.now(.awake, io).nanoseconds;
        const t = blk: {
            if (any_ids) {
                break :blk columnar_mod.Table.loadBytesKeepIds(gpa, bytes, keep, ids_only) catch |e| {
                    std.debug.print("q{d}\tERROR\t{s}\n", .{ idx, @errorName(e) });
                    qarena.deinit();
                    continue;
                };
            }
            break :blk columnar_mod.Table.loadBytesKeep(gpa, bytes, keep) catch |e| {
                std.debug.print("q{d}\tERROR\t{s}\n", .{ idx, @errorName(e) });
                qarena.deinit();
                continue;
            };
        };
        t.narrowIntColumns() catch {};
        const ar = try std.heap.page_allocator.create(std.heap.ArenaAllocator);
        ar.* = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        t.cache_alloc = ar.allocator();
        try engine.adoptColumnar("hits", t);
        const t1 = std.Io.Clock.now(.awake, io).nanoseconds;
        if (std.c.getenv("ZHDB_PROF") != null) std.debug.print("  [proj] q{d} load {d:.1} ms\n", .{ idx, @as(f64, @floatFromInt(t1 - t0)) / 1e6 });
        var best: f64 = std.math.inf(f64);
        var rows: usize = 0;
        var attempt: usize = 0;
        const qtime = std.c.getenv("ZHDB_QTIME") != null;
        while (attempt < repeat) : (attempt += 1) {
            _ = qarena.reset(.retain_capacity);
            const ba = qarena.allocator();
            const cpu0 = if (qtime) cpuUs() else 0;
            if (engine.columnarTable("hits")) |ct| ct.releaseSpillMaps();
            const start = std.Io.Clock.now(.awake, io).nanoseconds;
            var p2 = sql.Parser.init(ba, q) catch continue;
            const st2 = p2.parseStatement() catch continue;
            const res = engine.exec(ba, st2) catch |e| {
                std.debug.print("q{d}\tERROR\t{s}\n", .{ idx, @errorName(e) });
                best = -1;
                break;
            };
            const raw_ns = std.Io.Clock.now(.awake, io).nanoseconds - start;
            const ns: i64 = if (raw_ns > 0 and raw_ns < std.math.maxInt(i64)) @intCast(raw_ns) else 0;
            const ms = @as(f64, @floatFromInt(ns)) / 1e6;
            if (qtime) {
                const dcpu = cpuUs() -| cpu0;
                std.debug.print("[cpu] q{d} wall={d:.2}ms cpu={d:.0}ms x={d:.2}\n", .{ idx, ms, @as(f64, @floatFromInt(dcpu)) / 1000.0, if (ms > 0) @as(f64, @floatFromInt(dcpu)) / 1000.0 / ms else 0 });
            }
            if (qtime) {
                const dcpu = cpuUs() -| cpu0;
                std.debug.print("[cpu] q{d} wall={d:.2}ms cpu={d:.0}ms x={d:.2}\n", .{ idx, ms, @as(f64, @floatFromInt(dcpu)) / 1000.0, if (ms > 0) @as(f64, @floatFromInt(dcpu)) / 1000.0 / ms else 0 });
            }
            if (ms < best) best = ms;
            rows = res.rows.len;
            if (res.rows.len > 0) {
                const dump_all = std.c.getenv("ZHDB_DUMP_ALL") != null;
                const nprint: usize = if (dump_all) res.rows.len else 1;
                for (res.rows[0..nprint]) |row| {
                    var line = std.ArrayList(u8).empty;
                    defer line.deinit(ba);
                    for (row, 0..) |v, ci2| {
                        if (ci2 > 0) try line.append(ba, '\t');
                        try line.appendSlice(ba, try engine_mod.formatValue(ba, v));
                    }
                    std.debug.print("   -> {s}\n", .{line.items});
                }
            }
        }
        std.debug.print("q{d}\t{d:.3} ms\t{d} rows\n", .{ idx, best, rows });
        if (std.c.getenv("ZHDB_MEMLOG") != null) std.debug.print("[mem] q{d} rss={d} hwm={d} MB\n", .{ idx, rssLine(io, "VmRSS:") / 1024, rssLine(io, "VmHWM:") / 1024 });
        ar.deinit();
        std.heap.page_allocator.destroy(ar);
        qarena.deinit();
        if (comptime builtin.os.tag == .linux) _ = malloc_trim(0);
    }
}

fn benchFile(engine: *engine_mod.Engine, io: std.Io, gpa: std.mem.Allocator, path: []const u8, repeat: usize) !void {
    const src = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(8 * 1024 * 1024));
    defer gpa.free(src);
    const stmts = try sql.splitStatements(gpa, src);
    defer gpa.free(stmts);
    var idx: usize = 0;
    for (stmts) |text| {
        idx += 1;
        const q = std.mem.trim(u8, text, " \t\r\n");
        if (q.len == 0) continue;
        var best: f64 = std.math.inf(f64);
        var rows: usize = 0;
        var attempt: usize = 0;
        var qarena = std.heap.ArenaAllocator.init(gpa);
        const qtime = std.c.getenv("ZHDB_QTIME") != null;
        while (attempt < repeat) : (attempt += 1) {
            _ = qarena.reset(.retain_capacity);
            const a = qarena.allocator();
            const cpu0 = if (qtime) cpuUs() else 0;
            if (engine.columnarTable("hits")) |ct| ct.releaseSpillMaps();
            const start = std.Io.Clock.now(.awake, io).nanoseconds;
            var parser = sql.Parser.init(a, q) catch continue;
            const stmt = parser.parseStatement() catch continue;
            const res = engine.exec(a, stmt) catch |e| {
                std.debug.print("q{d}\tERROR\t{s}\n", .{ idx, @errorName(e) });
                best = -1;
                break;
            };
            const raw_ns = std.Io.Clock.now(.awake, io).nanoseconds - start;
            const ns: i64 = if (raw_ns > 0 and raw_ns < std.math.maxInt(i64)) @intCast(raw_ns) else 0;
            const ms = @as(f64, @floatFromInt(ns)) / 1e6;
            if (qtime) {
                const dcpu = cpuUs() -| cpu0;
                std.debug.print("[cpu] q{d} wall={d:.2}ms cpu={d:.0}ms x={d:.2}\n", .{ idx, ms, @as(f64, @floatFromInt(dcpu)) / 1000.0, if (ms > 0) @as(f64, @floatFromInt(dcpu)) / 1000.0 / ms else 0 });
            }
            if (ms < best) best = ms;
            rows = res.rows.len;
            if (res.rows.len > 0) {
                const dump_all = std.c.getenv("ZHDB_DUMP_ALL") != null;
                const nprint: usize = if (dump_all) res.rows.len else 1;
                for (res.rows[0..nprint]) |row| {
                    var line = std.ArrayList(u8).empty;
                    defer line.deinit(a);
                    for (row, 0..) |v, ci| {
                        if (ci > 0) try line.append(a, '\t');
                        try line.appendSlice(a, try engine_mod.formatValue(a, v));
                    }
                    std.debug.print("   -> {s}\n", .{line.items});
                }
            }
        }
        qarena.deinit();
        if (comptime builtin.os.tag == .macos) _ = malloc_zone_pressure_relief(null, 0);
        std.debug.print("q{d}\t{d:.3} ms\t{d} rows\n", .{ idx, best, rows });
        if (std.c.getenv("ZHDB_MEMLOG") != null) {
            std.debug.print("[mem] q{d} rss={d} hwm={d} MB\n", .{ idx, rssLine(io, "VmRSS:") / 1024, rssLine(io, "VmHWM:") / 1024 });
        }
    }
}
var clock_calls: u64 = 0;
fn now(io: std.Io) i128 {
    clock_calls +%= 1;
    return std.Io.Clock.now(.awake, io).nanoseconds;
}
var bench_sink: i64 = 0;
fn bestOf(io: std.Io, repeat: usize, ctx: anytype, comptime f: fn (@TypeOf(ctx)) i64) f64 {
    var best: f64 = 1e30;
    var i: usize = 0;
    while (i < repeat) : (i += 1) {
        const t0 = now(io);
        bench_sink +%= f(ctx);
        const delta: i64 = @intCast(now(io) - t0);
        const dt = @as(f64, @floatFromInt(delta)) / 1e6;
        if (dt < best) best = dt;
    }
    return best;
}
const SumCtx = struct { v: []const i64 };
const FilterCtx = struct { v: []const i64, f: []const i64 };
const JitSumCtx = struct { f: *const fn ([*]const i64, usize) callconv(.c) i64, v: []const i64 };
const JitSumVecCtx = struct { f: *const fn ([*]const i64, usize) callconv(.c) i64, v: []const i64, groups: usize };
const JitFilterCtx = struct { f: *const fn ([*]const i64, [*]const i64, usize) callconv(.c) i64, v: []const i64, g: []const i64 };
fn zigSum(ctx: SumCtx) i64 {
    var s: i64 = 0;
    for (ctx.v) |x| s += x;
    return s;
}
fn zigSumFiltered(ctx: FilterCtx) i64 {
    var s: i64 = 0;
    var i: usize = 0;
    while (i < ctx.v.len) : (i += 1) {
        if (ctx.f[i] != 0) s += ctx.v[i];
    }
    return s;
}
fn jitSumRun(c: JitSumCtx) i64 {
    return c.f(@ptrCast(c.v.ptr), c.v.len);
}
fn jitSumVecRun(c: JitSumVecCtx) i64 {
    return c.f(@ptrCast(c.v.ptr), c.groups);
}
fn jitFilterRun(c: JitFilterCtx) i64 {
    return c.f(@ptrCast(c.v.ptr), @ptrCast(c.g.ptr), c.v.len);
}
fn jitInts(gpa: std.mem.Allocator, ct: *engine_mod.columnar.Table, ci: usize) ![]i64 {
    const out = try gpa.alloc(i64, ct.nrows);
    switch (ct.data[ci]) {
        .ints => |a| @memcpy(out, a[0..ct.nrows]),
        .ints8 => |a| {
            for (a[0..ct.nrows], 0..) |v, i| out[i] = v;
        },
        .ints16 => |a| {
            for (a[0..ct.nrows], 0..) |v, i| out[i] = v;
        },
        .ints32 => |a| {
            for (a[0..ct.nrows], 0..) |v, i| out[i] = v;
        },
        else => {
            gpa.free(out);
            return error.NotAnIntColumn;
        },
    }
    return out;
}
fn jitBench(engine: *engine_mod.Engine, io: std.Io, gpa: std.mem.Allocator) !void {
    const ct = engine.columnarTable("hits") orelse {
        std.debug.print("no columnar table\n", .{});
        return;
    };
    const width_idx = ct.find("ResolutionWidth") orelse return;
    const adv_idx = ct.find("AdvEngineID") orelse return;
    const vals_own = try jitInts(gpa, ct, width_idx);
    defer gpa.free(vals_own);
    const filt_own = try jitInts(gpa, ct, adv_idx);
    defer gpa.free(filt_own);
    const vals: []const i64 = vals_own;
    const filt: []const i64 = filt_own;
    const ct0 = now(io);
    var exe_tmp = try jit.compileSumI64(gpa);
    const compile_ns = now(io) - ct0;
    exe_tmp.deinit();
    std.debug.print("jit compile (sum kernel): {d} ns\n", .{compile_ns});
    const zig_ms = bestOf(io, 5, SumCtx{ .v = vals }, zigSum);
    var exe = try jit.compileSumI64(gpa);
    defer exe.deinit();
    const jsum = exe.as(*const fn ([*]const i64, usize) callconv(.c) i64);
    const jit_ms = bestOf(io, 5, JitSumCtx{ .f = jsum, .v = vals }, jitSumRun);
    const zf_ms = bestOf(io, 5, FilterCtx{ .v = vals, .f = filt }, zigSumFiltered);
    var exe2 = try jit.compileSumFilteredI64(gpa, false);
    defer exe2.deinit();
    const jf = exe2.as(*const fn ([*]const i64, [*]const i64, usize) callconv(.c) i64);
    const jf_ms = bestOf(io, 5, JitFilterCtx{ .f = jf, .v = vals, .g = filt }, jitFilterRun);
    var exe3 = try jit.compileSumI64Vec(gpa);
    defer exe3.deinit();
    const jv = exe3.as(*const fn ([*]const i64, usize) callconv(.c) i64);
    const groups = vals.len / 8;
    const jv_ms = bestOf(io, 5, JitSumVecCtx{ .f = jv, .v = vals[0 .. groups * 8], .groups = groups }, jitSumVecRun);
    var exe4 = try jit.compileSumI64Vec16(gpa);
    defer exe4.deinit();
    const jv16 = exe4.as(*const fn ([*]const i64, usize) callconv(.c) i64);
    const groups16 = vals.len / 16;
    const jv16_ms = bestOf(io, 5, JitSumVecCtx{ .f = jv16, .v = vals[0 .. groups16 * 16], .groups = groups16 }, jitSumVecRun);
    std.debug.print("check neon8={d} neon16={d}\n", .{ jv(@ptrCast(vals.ptr), groups), jv16(@ptrCast(vals.ptr), groups16) });
    std.debug.print("rows={d}\n", .{vals.len});
    std.debug.print("sum          zig {d:.3} ms  jit-scalar {d:.3} ms  jit-neon8 {d:.3} ms  jit-neon16 {d:.3} ms\n", .{ zig_ms, jit_ms, jv_ms, jv16_ms });
    std.debug.print("sum filtered zig {d:.3} ms  jit {d:.3} ms\n", .{ zf_ms, jf_ms });
    std.debug.print("sink={d} clocks={d}\n", .{ bench_sink, clock_calls });
}
fn jitLoop(engine: *engine_mod.Engine, gpa: std.mem.Allocator, kernel: []const u8, iters: usize) !void {
    const ct = engine.columnarTable("hits") orelse return;
    const wi = ct.find("ResolutionWidth") orelse return;
    const vals_own = try jitInts(gpa, ct, wi);
    defer gpa.free(vals_own);
    const vals: []const i64 = vals_own;
    var acc: i64 = 0;
    if (std.mem.eql(u8, kernel, "zig")) {
        var i: usize = 0;
        while (i < iters) : (i += 1) {
            var s: i64 = 0;
            for (vals) |v| s += v;
            acc +%= s;
        }
    } else if (std.mem.eql(u8, kernel, "scalar")) {
        var exe = try jit.compileSumI64(gpa);
        defer exe.deinit();
        const f = exe.as(*const fn ([*]const i64, usize) callconv(.c) i64);
        var i: usize = 0;
        while (i < iters) : (i += 1) acc +%= f(@ptrCast(vals.ptr), vals.len);
    } else if (std.mem.eql(u8, kernel, "neon8")) {
        var exe = try jit.compileSumI64Vec(gpa);
        defer exe.deinit();
        const f = exe.as(*const fn ([*]const i64, usize) callconv(.c) i64);
        const groups = vals.len / 8;
        var i: usize = 0;
        while (i < iters) : (i += 1) acc +%= f(@ptrCast(vals.ptr), groups);
    } else {
        var exe = try jit.compileSumI64Vec16(gpa);
        defer exe.deinit();
        const f = exe.as(*const fn ([*]const i64, usize) callconv(.c) i64);
        const groups = vals.len / 16;
        var i: usize = 0;
        while (i < iters) : (i += 1) acc +%= f(@ptrCast(vals.ptr), groups);
    }
    std.debug.print("kernel={s} iters={d} acc={d}\n", .{ kernel, iters, acc });
}
fn jitGroup(engine: *engine_mod.Engine, gpa: std.mem.Allocator, iters: usize) !void {
    const ct = engine.columnarTable("hits") orelse return;
    const wi = ct.find("UserID") orelse return;
    const keys_own = try jitInts(gpa, ct, wi);
    defer gpa.free(keys_own);
    const keys: []const i64 = keys_own;
    const n = keys.len;
    var cap: usize = 16;
    while (cap < n * 2) cap <<= 1;
    const slots = try gpa.alloc(u32, cap);
    const firsts = try gpa.alloc(u32, n);
    const counts = try gpa.alloc(i64, n);
    defer gpa.free(slots);
    defer gpa.free(firsts);
    defer gpa.free(counts);
    var exe = try jit.compileGroupCountI64(gpa);
    defer exe.deinit();
    const f = exe.as(*const fn ([*]const i64, usize, [*]u32, u64, [*]u32, [*]i64, *u64) callconv(.c) u64);
    var ng: u64 = 0;
    var acc: u64 = 0;
    var i: usize = 0;
    while (i < iters) : (i += 1) {
        @memset(slots, 0);
        ng = f(keys.ptr, n, slots.ptr, cap - 1, firsts.ptr, counts.ptr, &ng);
        acc +%= ng;
    }
    var total: i64 = 0;
    for (counts[0..@intCast(ng)]) |x| total += x;
    std.debug.print("groups={d} rows={d} sum_counts={d} iters={d} acc={d}\n", .{ ng, n, total, iters, acc });
}

fn appU16(gpa: std.mem.Allocator, buf: *std.ArrayList(u8), v: u16) !void {
    var b: [2]u8 = undefined;
    std.mem.writeInt(u16, &b, v, .little);
    try buf.appendSlice(gpa, &b);
}
fn appU32(gpa: std.mem.Allocator, buf: *std.ArrayList(u8), v: u32) !void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, v, .little);
    try buf.appendSlice(gpa, &b);
}
fn appU64(gpa: std.mem.Allocator, buf: *std.ArrayList(u8), v: u64) !void {
    var b: [8]u8 = undefined;
    std.mem.writeInt(u64, &b, v, .little);
    try buf.appendSlice(gpa, &b);
}
fn rdU32(bytes: []const u8, p: *usize) !u32 {
    if (p.* + 4 > bytes.len) return error.BadRaw;
    const v = std.mem.readInt(u32, bytes[p.*..][0..4], .little);
    p.* += 4;
    return v;
}
fn rdU64(bytes: []const u8, p: *usize) !u64 {
    if (p.* + 8 > bytes.len) return error.BadRaw;
    const v = std.mem.readInt(u64, bytes[p.*..][0..8], .little);
    p.* += 8;
    return v;
}

const RawMetaCol = struct { name: []const u8, kind: columnar_mod.Kind, width: u8, has_valid: bool };

fn writeRawPart(io: std.Io, gpa: std.mem.Allocator, t: *columnar_mod.Table, dir: []const u8, idx: usize) !void {
    const widths = try gpa.alloc(u8, t.cols.len);
    defer gpa.free(widths);
    for (t.cols, 0..) |c, ci| {
        widths[ci] = 8;
        if (c.kind != .int) continue;
        var lo: i64 = std.math.maxInt(i64);
        var hi: i64 = std.math.minInt(i64);
        var i: usize = 0;
        while (i < t.nrows) : (i += 1) {
            const v = t.data[ci].intAt(i);
            if (v < lo) lo = v;
            if (v > hi) hi = v;
        }
        widths[ci] = if (lo >= -128 and hi <= 127) 1 else if (lo >= -32768 and hi <= 32767) 2 else if (lo >= std.math.minInt(i32) and hi <= std.math.maxInt(i32)) 4 else 8;
    }
    var meta = std.ArrayList(u8).empty;
    defer meta.deinit(gpa);
    try meta.appendSlice(gpa, "ZRW1");
    try appU32(gpa, &meta, 1);
    try appU64(gpa, &meta, t.nrows);
    try appU32(gpa, &meta, @intCast(t.cols.len));
    for (t.cols, 0..) |c, ci| {
        const w = widths[ci];
        const hv = t.valid.len > ci and t.valid[ci] != null;
        try meta.append(gpa, @intFromEnum(c.kind));
        try meta.append(gpa, w);
        try meta.append(gpa, @intFromBool(hv));
        try appU16(gpa, &meta, @intCast(c.name.len));
        try meta.appendSlice(gpa, c.name);
    }
    {
        const mp = try std.fmt.allocPrint(gpa, "{s}/part_{d:0>3}.meta", .{ dir, idx });
        defer gpa.free(mp);
        try writeFileChunked(io, mp, meta.items);
    }
    for (t.cols, 0..) |c, ci| {
        var cb = std.ArrayList(u8).empty;
        defer cb.deinit(gpa);
        switch (c.kind) {
            .int => {
                const w = widths[ci];
                var i: usize = 0;
                if (w == 1) {
                    try cb.resize(gpa, t.nrows);
                    while (i < t.nrows) : (i += 1) cb.items[i] = @bitCast(@as(i8, @truncate(t.data[ci].intAt(i))));
                } else if (w == 2) {
                    try cb.resize(gpa, t.nrows * 2);
                    while (i < t.nrows) : (i += 1) std.mem.writeInt(i16, cb.items[i * 2 ..][0..2], @truncate(t.data[ci].intAt(i)), .little);
                } else if (w == 4) {
                    try cb.resize(gpa, t.nrows * 4);
                    while (i < t.nrows) : (i += 1) std.mem.writeInt(i32, cb.items[i * 4 ..][0..4], @truncate(t.data[ci].intAt(i)), .little);
                } else {
                    try cb.resize(gpa, t.nrows * 8);
                    while (i < t.nrows) : (i += 1) std.mem.writeInt(i64, cb.items[i * 8 ..][0..8], t.data[ci].intAt(i), .little);
                }
            },
            .float => switch (t.data[ci]) {
                .floats => |a| try cb.appendSlice(gpa, std.mem.sliceAsBytes(a)),
                else => {},
            },
            .str => {
                const sd = t.data[ci].strs;
                try cb.append(gpa, 1);
                try cb.appendSlice(gpa, &[_]u8{ 0, 0, 0 });
                if (sd.dict_ids.len != 0) {
                    const ndv: u32 = @intCast(sd.offsets.len - 1);
                    try appU32(gpa, &cb, ndv);
                    try cb.appendSlice(gpa, std.mem.sliceAsBytes(sd.offsets));
                    try appU64(gpa, &cb, sd.bytes.len);
                    try cb.appendSlice(gpa, sd.bytes);
                    while (cb.items.len % 4 != 0) try cb.append(gpa, 0);
                    try cb.appendSlice(gpa, std.mem.sliceAsBytes(sd.dict_ids));
                } else {
                    var map = std.StringHashMap(u32).init(gpa);
                    defer {
                        var kit = map.keyIterator();
                        while (kit.next()) |k| gpa.free(k.*);
                        map.deinit();
                    }
                    var doffs = std.ArrayList(u32).empty;
                    defer doffs.deinit(gpa);
                    var dbytes = std.ArrayList(u8).empty;
                    defer dbytes.deinit(gpa);
                    try doffs.append(gpa, 0);
                    const ids = try gpa.alloc(u32, t.nrows);
                    defer gpa.free(ids);
                    for (0..t.nrows) |ri| {
                        const text = sd.at(ri);
                        const gop = try map.getOrPut(text);
                        if (!gop.found_existing) {
                            gop.value_ptr.* = @intCast(doffs.items.len - 1);
                            gop.key_ptr.* = try gpa.dupe(u8, text);
                            try dbytes.appendSlice(gpa, text);
                            try doffs.append(gpa, @intCast(dbytes.items.len));
                        }
                        ids[ri] = gop.value_ptr.*;
                    }
                    try appU32(gpa, &cb, @intCast(doffs.items.len - 1));
                    try cb.appendSlice(gpa, std.mem.sliceAsBytes(doffs.items));
                    try appU64(gpa, &cb, dbytes.items.len);
                    try cb.appendSlice(gpa, dbytes.items);
                    while (cb.items.len % 4 != 0) try cb.append(gpa, 0);
                    try cb.appendSlice(gpa, std.mem.sliceAsBytes(ids));
                }
            },
        }
        if (cb.items.len == 0) continue;
        const cp = try std.fmt.allocPrint(gpa, "{s}/part_{d:0>3}.c{d:0>2}.bin", .{ dir, idx, ci });
        defer gpa.free(cp);
        try writeFileChunked(io, cp, cb.items);
    }
    for (t.cols, 0..) |c, ci| {
        _ = c;
        if (t.valid.len <= ci or t.valid[ci] == null) continue;
        const vp = try std.fmt.allocPrint(gpa, "{s}/part_{d:0>3}.v{d:0>2}.bin", .{ dir, idx, ci });
        defer gpa.free(vp);
        try writeFileChunked(io, vp, t.valid[ci].?);
    }
}

fn partRaw(io: std.Io, gpa: std.mem.Allocator, zdb_dir: []const u8, raw_dir: []const u8) !void {
    const paths = try listPartPaths(io, gpa, zdb_dir);
    defer {
        for (paths) |p| gpa.free(p);
        gpa.free(paths);
    }
    std.Io.Dir.cwd().createDirPath(io, raw_dir) catch {};
    for (paths, 0..) |p, i| {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, p, gpa, .limited(4 * 1024 * 1024 * 1024));
        defer gpa.free(bytes);
        const t = try columnar_mod.Table.loadBytes(gpa, bytes);
        defer t.destroy(gpa);
        t.narrowIntColumns() catch {};
        try writeRawPart(io, gpa, t, raw_dir, i);
        std.debug.print("raw part {d}: {d} rows\n", .{ i, t.nrows });
    }
}

fn mapRawFile(io: std.Io, path: []const u8) ![]u8 {
    const f = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    const sz: usize = @intCast((try f.stat(io)).size);
    if (sz == 0) return &.{};
    return try std.posix.mmap(null, sz, .{ .READ = true }, .{ .TYPE = .PRIVATE }, f.handle, 0);
}

fn loadRawSnapshot(engine: *engine_mod.Engine, io: std.Io, gpa: std.mem.Allocator, dir: []const u8, idx: usize) !void {
    const mp = try std.fmt.allocPrint(gpa, "{s}/part_{d:0>3}.meta", .{ dir, idx });
    defer gpa.free(mp);
    const mb = try std.Io.Dir.cwd().readFileAlloc(io, mp, gpa, .limited(1 << 20));
    defer gpa.free(mb);
    var p: usize = 0;
    if (mb.len < 16 or !std.mem.eql(u8, mb[0..4], "ZRW1")) return error.BadRaw;
    p = 4;
    _ = try rdU32(mb, &p);
    const nrows: usize = @intCast(try rdU64(mb, &p));
    const ncols: usize = @intCast(try rdU32(mb, &p));
    const t = try gpa.create(columnar_mod.Table);
    errdefer gpa.destroy(t);
    t.* = .{ .nrows = nrows, .cols = &.{}, .data = &.{}, .enc = &.{}, .arena = columnar_mod.ChunkArena.init(gpa), .heap = gpa };
    const a = t.arena.allocator();
    t.cols = try a.alloc(columnar_mod.Column, ncols);
    t.data = try a.alloc(columnar_mod.Data, ncols);
    t.enc = try a.alloc(?columnar_mod.Encoding, ncols);
    t.valid = try a.alloc(?[]u8, ncols);
    t.stats = try a.alloc(?[]columnar_mod.BlockStat, ncols);
    @memset(t.enc, null);
    @memset(t.valid, null);
    @memset(t.stats, null);
    var metas = try gpa.alloc(RawMetaCol, ncols);
    defer gpa.free(metas);
    for (0..ncols) |ci| {
        if (p + 4 > mb.len) return error.BadRaw;
        const kind: columnar_mod.Kind = @enumFromInt(mb[p]);
        const w = mb[p + 1];
        const hv = mb[p + 2] != 0;
        p += 3;
        if (p + 2 > mb.len) return error.BadRaw;
        const nl = std.mem.readInt(u16, mb[p..][0..2], .little);
        p += 2;
        if (p + nl > mb.len) return error.BadRaw;
        const name = try a.dupe(u8, mb[p .. p + nl]);
        p += nl;
        t.cols[ci] = .{ .name = name, .kind = kind, .numeric = kind != .str };
        metas[ci] = .{ .name = name, .kind = kind, .width = w, .has_valid = hv };
    }
    for (metas, 0..) |m, ci| {
        if (m.has_valid) {
            const vp = try std.fmt.allocPrint(gpa, "{s}/part_{d:0>3}.v{d:0>2}.bin", .{ dir, idx, ci });
            defer gpa.free(vp);
            t.valid[ci] = @constCast(try mapRawFile(io, vp));
        }
        if (m.kind == .str) {
            const cp = try std.fmt.allocPrint(gpa, "{s}/part_{d:0>3}.c{d:0>2}.bin", .{ dir, idx, ci });
            defer gpa.free(cp);
            const cb = try mapRawFile(io, cp);
            if (cb.len < 4 or cb[0] != 1) return error.BadRaw;
            var q: usize = 4;
            const ndv: usize = @intCast(try rdU32(cb, &q));
            if (q + (ndv + 1) * 4 + 8 > cb.len) return error.BadRaw;
            const offs = @as([]u32, @alignCast(std.mem.bytesAsSlice(u32, cb[q .. q + (ndv + 1) * 4])));
            q += (ndv + 1) * 4;
            const blen: usize = @intCast(try rdU64(cb, &q));
            if (q + blen > cb.len) return error.BadRaw;
            const dict_bytes = cb[q .. q + blen];
            q += blen;
            q = std.mem.alignForward(usize, q, 4);
            if (q + nrows * 4 > cb.len) return error.BadRaw;
            const ids = @as([]u32, @alignCast(std.mem.bytesAsSlice(u32, cb[q .. q + nrows * 4])));
            t.data[ci] = .{ .strs = .{ .offsets = @constCast(offs), .bytes = @constCast(dict_bytes), .dict_ids = ids } };
            const first = try a.alloc(u32, @max(ndv, 1));
            const counts = try a.alloc(u32, @max(ndv, 1));
            @memset(first, 0);
            @memset(counts, 0);
            for (ids, 0..) |id, ri| {
                if (id >= ndv) return error.BadRaw;
                if (counts[id] == 0) first[id] = @intCast(ri);
                counts[id] += 1;
            }
            var srank: []u32 = &.{};
            var sbyrank: []u32 = &.{};
            if (try buildStrRank(a, t.data[ci].strs, first)) |r| {
                srank = r.rank;
                sbyrank = r.byrank;
            }
            t.enc[ci] = .{ .ids = ids, .first = first, .counts = counts, .rank = srank, .byrank = sbyrank };
        } else if (m.kind == .int) {
            const cp = try std.fmt.allocPrint(gpa, "{s}/part_{d:0>3}.c{d:0>2}.bin", .{ dir, idx, ci });
            defer gpa.free(cp);
            const cb = try mapRawFile(io, cp);
            const n = nrows;
            switch (m.width) {
                1 => {
                    if (cb.len >= n) t.data[ci] = .{ .ints8 = @as([]i8, @alignCast(std.mem.bytesAsSlice(i8, cb[0..n]))) };
                },
                2 => {
                    if (cb.len >= n * 2) t.data[ci] = .{ .ints16 = @constCast(@as([]i16, @alignCast(std.mem.bytesAsSlice(i16, cb[0 .. n * 2])))) };
                },
                4 => {
                    if (cb.len >= n * 4) t.data[ci] = .{ .ints32 = @constCast(@as([]i32, @alignCast(std.mem.bytesAsSlice(i32, cb[0 .. n * 4])))) };
                },
                8 => {
                    if (cb.len >= n * 8) t.data[ci] = .{ .ints = @constCast(@as([]i64, @alignCast(std.mem.bytesAsSlice(i64, cb[0 .. n * 8])))) };
                },
                else => return error.BadRaw,
            }
        } else {
            const cp = try std.fmt.allocPrint(gpa, "{s}/part_{d:0>3}.c{d:0>2}.bin", .{ dir, idx, ci });
            defer gpa.free(cp);
            const cb = try mapRawFile(io, cp);
            if (cb.len >= nrows * 8) t.data[ci] = .{ .floats = @constCast(@as([]f64, @alignCast(std.mem.bytesAsSlice(f64, cb[0 .. nrows * 8])))) };
        }
    }
    try engine.adoptColumnar("hits", t);
    const defs = try gpa.alloc(engine_mod.ColumnDef, ncols);
    defer gpa.free(defs);
    for (t.cols, 0..) |c, i| defs[i] = .{ .name = c.name, .type_name = switch (c.kind) {
        .int => "int",
        .float => "double",
        .str => "text",
    } };
    try engine.createIfMissing("hits", defs);
    std.debug.print("raw snapshot loaded: part {d} ({d} rows)\n", .{ idx, nrows });
}

fn listRawParts(io: std.Io, gpa: std.mem.Allocator, dir_path: []const u8) !usize {
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var n: usize = 0;
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.endsWith(u8, entry.name, ".meta")) n += 1;
    }
    _ = gpa;
    return n;
}

fn loadRawEngines(io: std.Io, gpa: std.mem.Allocator, dir: []const u8, nparts: usize) ![]*engine_mod.Engine {
    const out = try gpa.alloc(*engine_mod.Engine, nparts);
    var made: usize = 0;
    errdefer {
        for (out[0..made]) |ep| {
            ep.deinit();
            gpa.destroy(ep);
        }
        gpa.free(out);
    }
    for (0..nparts) |i| {
        const ep = try gpa.create(engine_mod.Engine);
        ep.* = engine_mod.Engine.init(gpa);
        ep.io = io;
        loadRawSnapshot(ep, io, gpa, dir, i) catch |e| {
            ep.deinit();
            gpa.destroy(ep);
            return e;
        };
        out[i] = ep;
        made += 1;
    }
    return out;
}

fn partBenchRaw(io: std.Io, gpa: std.mem.Allocator, dir_path: []const u8, queries_path: []const u8, repeat: usize, jobs: usize) !void {
    const nparts = try listRawParts(io, gpa, dir_path);
    if (nparts == 0) return error.NoSnapshotParts;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try std.Io.Dir.cwd().readFileAlloc(io, queries_path, a, .limited(64 * 1024 * 1024));
    const t0 = std.Io.Clock.now(.awake, io).nanoseconds;
    const engines = try loadRawEngines(io, gpa, dir_path, nparts);
    defer {
        for (engines) |ep| {
            ep.deinit();
            gpa.destroy(ep);
        }
        gpa.free(engines);
    }
    const load_ms = @as(f64, @floatFromInt(std.Io.Clock.now(.awake, io).nanoseconds - t0)) / 1e6;
    std.debug.print("partbenchraw: {d} parts, load {d:.3} ms, jobs={d}\n", .{ nparts, load_ms, jobs });
    const paths = try gpa.alloc([]const u8, nparts);
    defer gpa.free(paths);
    @memset(paths, "");
    part_quiet = std.c.getenv("ZHDB_PB_SHOW") == null;
    defer part_quiet = false;
    for (0..@max(repeat, 1)) |_| {
        var qi: usize = 0;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \r\t");
            if (line.len == 0) continue;
            qi += 1;
            const s0 = std.Io.Clock.now(.awake, io).nanoseconds;
            partQueryImpl(io, gpa, paths, line, jobs, engines) catch |e| {
                std.debug.print("q{d}\tERROR {s}\n", .{ qi, @errorName(e) });
                continue;
            };
            const ms = @as(f64, @floatFromInt(std.Io.Clock.now(.awake, io).nanoseconds - s0)) / 1e6;
            std.debug.print("q{d}\t{d:.3} ms\n", .{ qi, ms });
        }
    }
}

fn rdSerVal(buf: []const u8, p: *usize) !Value {
    if (p.* >= buf.len) return error.BadRaw;
    const tag = buf[p.*];
    p.* += 1;
    switch (tag) {
        0 => return .null,
        1 => {
            if (p.* + 8 > buf.len) return error.BadRaw;
            const v = std.mem.readInt(i64, buf[p.*..][0..8], .little);
            p.* += 8;
            return .{ .int = v };
        },
        3 => {
            if (p.* + 8 > buf.len) return error.BadRaw;
            const v = std.mem.readInt(u64, buf[p.*..][0..8], .little);
            p.* += 8;
            return .{ .float = @bitCast(v) };
        },
        else => return .null,
    }
}

fn bucketedGroups(io: std.Io, gpa: std.mem.Allocator, sel: *const sql.Select, results: []?PartResult, accs: []const Acc, key_idx: []const usize, agg_idx: []const usize, col_map: []const usize, ncols: usize, sink: ?*BucketSink) !bool {
    if (sel.having != null or sel.limit == null or sel.order_by.len == 0) return false;
    if (agg_idx.len == 0) return false;
    for (agg_idx) |ai| switch (accs[ai].kind) {
        .count, .sum, .avg => {},
        else => return false,
    };
    var count_slot: ?usize = null;
    for (agg_idx, 0..) |ai, as| if (accs[ai].kind == .count) {
        count_slot = as;
    };
    const agg_slot = try gpa.alloc(u16, sel.items.len);
    defer gpa.free(agg_slot);
    @memset(agg_slot, NO_SLOT);
    for (agg_idx, 0..) |ai, as| agg_slot[ai] = @intCast(as);
    const order_slot = try gpa.alloc(u16, sel.order_by.len);
    defer gpa.free(order_slot);
    for (sel.order_by, 0..) |o, oi| {
        const ci = partOrderIndex(sel, o.expr) orelse return false;
        if (agg_slot[ci] == NO_SLOT) return false;
        order_slot[oi] = agg_slot[ci];
    }
    const nb: usize = 64;
    var owned: ?[]std.ArrayList(u8) = null;
    const buckets: []std.ArrayList(u8) = if (sink) |sk| sk.bufs[0..] else blk: {
        var total_rows: usize = 0;
        for (results) |m| if (m) |pr| {
            total_rows += pr.rows.len;
        };
        if (total_rows < 200_000) return false;
        const bs = try gpa.alloc(std.ArrayList(u8), nb);
        for (bs) |*b| b.* = .empty;
        owned = bs;
        break :blk bs;
    };
    defer if (owned) |bs| {
        for (bs) |*b| b.deinit(gpa);
        gpa.free(bs);
    };
    var kb = std.ArrayList(u8).empty;
    defer kb.deinit(gpa);

    if (sink == null) {
        for (0..results.len) |pi| {
            const maybe = &results[pi];
            const pr = maybe.* orelse continue;
            for (pr.rows) |row| {
                if (row.len < ncols) continue;
                kb.clearRetainingCapacity();
                for (key_idx) |ki| try appendKey(gpa, &kb, row[col_map[ki]]);
                const h = std.hash.Wyhash.hash(0, kb.items);
                const b = &buckets[h & (nb - 1)];
                try appU32(gpa, b, @intCast(kb.items.len));
                try b.appendSlice(gpa, kb.items);
                for (agg_idx) |ai| try appendKey(gpa, b, row[col_map[ai]]);
            }
            freePartResult(gpa, pr);
            maybe.* = null;
        }
    }

    const off = exprIndex(sel.offset) orelse 0;
    const lim = exprIndex(sel.limit) orelse 0;
    const kk = off + lim;
    var cand_keys = std.ArrayList([]const u8).empty;
    defer cand_keys.deinit(gpa);
    var cand_acc = std.ArrayList(Acc).empty;
    defer cand_acc.deinit(gpa);
    var out_arena = std.heap.ArenaAllocator.init(gpa);
    defer out_arena.deinit();
    const oa = out_arena.allocator();

    for (0..nb) |bi| {
        var combined = std.ArrayList(u8).empty;
        defer combined.deinit(gpa);
        var buf: []const u8 = buckets[bi].items;
        if (sink) |sk| {
            if (sk.rounds > 0) {
                combined.appendSlice(gpa, buf) catch return error.OutOfMemory;
                for (0..sk.rounds) |r| {
                    const path = std.fmt.allocPrint(gpa, "{s}/b{d}_{d}.bin", .{ sk.dir, bi, r }) catch return error.OutOfMemory;
                    defer gpa.free(path);
                    const data = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 32)) catch continue;
                    defer gpa.free(data);
                    combined.appendSlice(gpa, data) catch return error.OutOfMemory;
                }
                buf = combined.items;
            }
        }
        var p: usize = 0;
        var map = std.StringHashMap(u32).init(gpa);
        defer map.deinit();
        var keys = std.ArrayList([]const u8).empty;
        defer keys.deinit(gpa);
        var store = std.ArrayList(Acc).empty;
        defer store.deinit(gpa);
        while (p < buf.len) {
            const klen: usize = try rdU32(buf, &p);
            if (p + klen > buf.len) break;
            const key = buf[p .. p + klen];
            p += klen;
            const gop = try map.getOrPut(key);
            var gi: u32 = undefined;
            if (gop.found_existing) {
                gi = gop.value_ptr.*;
            } else {
                gi = @intCast(keys.items.len);
                gop.value_ptr.* = gi;
                try keys.append(gpa, key);
                for (agg_idx) |ai| try store.append(gpa, .{ .kind = accs[ai].kind });
            }
            var vals: [16]Value = undefined;
            for (agg_idx, 0..) |_, as| vals[as] = try rdSerVal(buf, &p);
            for (agg_idx, 0..) |ai, as| {
                const ap = &store.items[@as(usize, gi) * agg_idx.len + as];
                if (accs[ai].kind == .avg) {
                    const w = if (count_slot) |cs| vals[cs].asFloat() else 1;
                    ap.sum += vals[as].asFloat() * w;
                    ap.n += w;
                    ap.init = true;
                } else updateAcc(ap, vals[as]);
            }
        }
        var idxs = try gpa.alloc(u32, keys.items.len);
        defer gpa.free(idxs);
        for (idxs, 0..) |*x, i| x.* = @intCast(i);
        // single sort key: aggregate slot
        const desc = sel.order_by[0].desc;
        const BC = struct {
            store: []const Acc,
            nagg: usize,
            slot: u16,
            desc: bool,
            fn lt(self: @This(), a: u32, b: u32) bool {
                const aa = finalAcc(self.store[@as(usize, a) * self.nagg + self.slot]);
                const bb = finalAcc(self.store[@as(usize, b) * self.nagg + self.slot]);
                const ord = Value.order(aa, bb);
                if (ord == .eq) return a < b;
                return if (self.desc) ord == .gt else ord == .lt;
            }
        };
        std.mem.sort(u32, idxs, BC{ .store = store.items, .nagg = agg_idx.len, .slot = order_slot[0], .desc = desc }, BC.lt);
        const take = @min(kk, idxs.len);
        for (idxs[0..take]) |gi| {
            try cand_keys.append(gpa, try oa.dupe(u8, keys.items[gi]));
            for (0..agg_idx.len) |as| try cand_acc.append(gpa, store.items[@as(usize, gi) * agg_idx.len + as]);
        }
    }

    const nagg = agg_idx.len;
    var idxs = try gpa.alloc(u32, cand_keys.items.len);
    defer gpa.free(idxs);
    for (idxs, 0..) |*x, i| x.* = @intCast(i);
    const GC = struct {
        store: []const Acc,
        nagg: usize,
        slot: u16,
        desc: bool,
        fn lt(self: @This(), a: u32, b: u32) bool {
            const aa = finalAcc(self.store[@as(usize, a) * self.nagg + self.slot]);
            const bb = finalAcc(self.store[@as(usize, b) * self.nagg + self.slot]);
            const ord = Value.order(aa, bb);
            if (ord == .eq) return a < b;
            return if (self.desc) ord == .gt else ord == .lt;
        }
    };
    std.mem.sort(u32, idxs, GC{ .store = cand_acc.items, .nagg = nagg, .slot = order_slot[0], .desc = sel.order_by[0].desc }, GC.lt);
    const start = @min(off, idxs.len);
    const end = @min(start + lim, idxs.len);
    var fmt = std.heap.ArenaAllocator.init(gpa);
    defer fmt.deinit();
    const fa = fmt.allocator();
    var out = std.ArrayList(u8).empty;
    defer out.deinit(gpa);
    for (idxs[start..end]) |ci| {
        const key = cand_keys.items[ci];
        var kp: usize = 0;
        for (sel.items, 0..) |_, item| {
            if (item > 0) try out.append(gpa, '\t');
            var v: Value = .null;
            if (keySlotOf(key_idx, item)) |_| {
                v = try rdSerVal(key, &kp);
            } else if (agg_slot[item] != NO_SLOT) {
                v = finalAcc(cand_acc.items[@as(usize, ci) * nagg + agg_slot[item]]);
            }
            const sv = try engine_mod.formatValue(fa, v);
            try out.appendSlice(gpa, sv);
        }
        try out.append(gpa, '\n');
    }
    if (!part_quiet) try std.Io.File.stdout().writeStreamingAll(io, out.items);
    return true;
}

fn keySlotOf(keys: []const usize, item: usize) ?usize {
    for (keys, 0..) |k, i| if (k == item) return i;
    return null;
}

fn countAgg(idx: []const usize, accs: []const Acc) ?usize {
    for (idx) |ai| if (accs[ai].kind == .count) return ai;
    return null;
}

const RawMeta = struct { nrows: usize, names: [][]const u8, kinds: []u8, widths: []u8 };

fn readRawMeta(io: std.Io, gpa: std.mem.Allocator, dir: []const u8, idx: usize) !RawMeta {
    const mp = try std.fmt.allocPrint(gpa, "{s}/part_{d:0>3}.meta", .{ dir, idx });
    defer gpa.free(mp);
    const mb = try std.Io.Dir.cwd().readFileAlloc(io, mp, gpa, .limited(1 << 20));
    var p: usize = 4;
    _ = try rdU32(mb, &p);
    const nr: usize = @intCast(try rdU64(mb, &p));
    const nc: usize = @intCast(try rdU32(mb, &p));
    const names = try gpa.alloc([]const u8, nc);
    const kinds = try gpa.alloc(u8, nc);
    const widths = try gpa.alloc(u8, nc);
    for (0..nc) |ci| {
        kinds[ci] = mb[p];
        widths[ci] = mb[p + 1];
        p += 3;
        const nl = std.mem.readInt(u16, mb[p..][0..2], .little);
        p += 2;
        names[ci] = try gpa.dupe(u8, mb[p .. p + nl]);
        p += nl;
    }
    return .{ .nrows = nr, .names = names, .kinds = kinds, .widths = widths };
}

fn partGlobal(io: std.Io, gpa: std.mem.Allocator, raw_dir: []const u8, out_dir: []const u8) !void {
    const nparts = try listRawParts(io, gpa, raw_dir);
    if (nparts == 0) return error.NoSnapshotParts;
    std.Io.Dir.cwd().createDirPath(io, out_dir) catch {};
    var metas = try gpa.alloc(RawMeta, nparts);
    defer {
        for (metas) |m| {
            for (m.names) |n| gpa.free(n);
            gpa.free(m.names);
            gpa.free(m.kinds);
            gpa.free(m.widths);
        }
        gpa.free(metas);
    }
    for (0..nparts) |i| metas[i] = try readRawMeta(io, gpa, raw_dir, i);
    const nc = metas[0].names.len;
    var total: usize = 0;
    for (metas) |m| total += m.nrows;
    var meta = std.ArrayList(u8).empty;
    defer meta.deinit(gpa);
    try meta.appendSlice(gpa, "ZGLB");
    try appU64(gpa, &meta, total);
    try appU32(gpa, &meta, @intCast(nc));
    for (0..nc) |ci| {
        var w: u8 = 1;
        for (metas) |m| w = @max(w, m.widths[ci]);
        const kind = metas[0].kinds[ci];
        try meta.append(gpa, kind);
        try meta.append(gpa, w);
        try appU16(gpa, &meta, @intCast(metas[0].names[ci].len));
        try meta.appendSlice(gpa, metas[0].names[ci]);
    }
    const mp = try std.fmt.allocPrint(gpa, "{s}/meta", .{out_dir});
    defer gpa.free(mp);
    try writeFileChunked(io, mp, meta.items);

    for (0..nc) |ci| {
        const kind = metas[0].kinds[ci];
        var wrote_direct = false;
        var cb = std.ArrayList(u8).empty;
        defer cb.deinit(gpa);
        if (kind == 0 or kind == 1) {
            var w: u8 = 1;
            for (metas) |m| w = @max(w, m.widths[ci]);
            var same = kind == 1;
            if (kind == 0) {
                same = true;
                for (metas) |m| if (m.widths[ci] != w) {
                    same = false;
                };
            }
            if (same) {
                wrote_direct = true;
                const gp = try std.fmt.allocPrint(gpa, "{s}/c{d:0>2}.bin", .{ out_dir, ci });
                defer gpa.free(gp);
                const outf = try std.Io.Dir.cwd().createFile(io, gp, .{});
                defer outf.close(io);
                for (metas, 0..) |m, pi| {
                    const cp = try std.fmt.allocPrint(gpa, "{s}/part_{d:0>3}.c{d:0>2}.bin", .{ raw_dir, pi, ci });
                    defer gpa.free(cp);
                    const data = try std.Io.Dir.cwd().readFileAlloc(io, cp, gpa, .limited(1 << 32));
                    defer gpa.free(data);
                    const need = m.nrows * w;
                    try outf.writeStreamingAll(io, data[0..@min(need, data.len)]);
                }
            } else {
            try cb.ensureTotalCapacity(gpa, total * w);
            for (metas, 0..) |m, pi| {
                const cp = try std.fmt.allocPrint(gpa, "{s}/part_{d:0>3}.c{d:0>2}.bin", .{ raw_dir, pi, ci });
                defer gpa.free(cp);
                const data = try std.Io.Dir.cwd().readFileAlloc(io, cp, gpa, .limited(1 << 32));
                defer gpa.free(data);
                var ri: usize = 0;
                if (kind == 1) {
                    while (ri < m.nrows) : (ri += 1) {
                        const v: f64 = @bitCast(std.mem.readInt(u64, data[ri * 8 ..][0..8], .little));
                        try cb.appendSlice(gpa, std.mem.asBytes(&v));
                    }
                } else {
                    const pw = m.widths[ci];
                    while (ri < m.nrows) : (ri += 1) {
                        const v: i64 = switch (pw) {
                            1 => data[ri],
                            2 => std.mem.readInt(i16, data[ri * 2 ..][0..2], .little),
                            4 => std.mem.readInt(i32, data[ri * 4 ..][0..4], .little),
                            else => std.mem.readInt(i64, data[ri * 8 ..][0..8], .little),
                        };
                        switch (w) {
                            1 => cb.append(gpa, @bitCast(@as(i8, @truncate(v)))) catch return error.OutOfMemory,
                            2 => {
                                var b: [2]u8 = undefined;
                                std.mem.writeInt(i16, &b, @truncate(v), .little);
                                try cb.appendSlice(gpa, &b);
                            },
                            4 => {
                                var b: [4]u8 = undefined;
                                std.mem.writeInt(i32, &b, @truncate(v), .little);
                                try cb.appendSlice(gpa, &b);
                            },
                            else => {
                                var b: [8]u8 = undefined;
                                std.mem.writeInt(i64, &b, v, .little);
                                try cb.appendSlice(gpa, &b);
                            },
                        }
                    }
                }
            }
            }
        } else {
            var dict_map = std.StringHashMap(u32).init(gpa);
            defer {
                var kit = dict_map.keyIterator();
                while (kit.next()) |k| gpa.free(k.*);
                dict_map.deinit();
            }
            var doffs = std.ArrayList(u32).empty;
            defer doffs.deinit(gpa);
            var dbytes = std.ArrayList(u8).empty;
            defer dbytes.deinit(gpa);
            try doffs.append(gpa, 0);
            const ids = try gpa.alloc(u32, total);
            defer gpa.free(ids);
            var row: usize = 0;
            for (metas, 0..) |m, pi| {
                const cp = try std.fmt.allocPrint(gpa, "{s}/part_{d:0>3}.c{d:0>2}.bin", .{ raw_dir, pi, ci });
                defer gpa.free(cp);
                const data = try std.Io.Dir.cwd().readFileAlloc(io, cp, gpa, .limited(1 << 32));
                defer gpa.free(data);
                var q: usize = 4;
                const ndv: usize = @intCast(try rdU32(data, &q));
                const po = @as([]const u32, @alignCast(std.mem.bytesAsSlice(u32, data[q .. q + (ndv + 1) * 4])));
                q += (ndv + 1) * 4;
                const blen: usize = @intCast(try rdU64(data, &q));
                const dict = data[q .. q + blen];
                q = std.mem.alignForward(usize, q + blen, 4);
                const pids = @as([]const u32, @alignCast(std.mem.bytesAsSlice(u32, data[q .. q + m.nrows * 4])));
                for (0..m.nrows) |ri| {
                    const id = pids[ri];
                    const text = dict[po[id]..po[id + 1]];
                    const gop = try dict_map.getOrPut(text);
                    if (!gop.found_existing) {
                        gop.value_ptr.* = @intCast(doffs.items.len - 1);
                        gop.key_ptr.* = try gpa.dupe(u8, text);
                        try dbytes.appendSlice(gpa, text);
                        try doffs.append(gpa, @intCast(dbytes.items.len));
                    }
                    ids[row] = gop.value_ptr.*;
                    row += 1;
                }
            }
            const ndv: u32 = @intCast(doffs.items.len - 1);
            try appU32(gpa, &cb, ndv);
            try cb.appendSlice(gpa, std.mem.sliceAsBytes(doffs.items));
            try appU64(gpa, &cb, dbytes.items.len);
            try cb.appendSlice(gpa, dbytes.items);
            while (cb.items.len % 4 != 0) try cb.append(gpa, 0);
            try cb.appendSlice(gpa, std.mem.sliceAsBytes(ids));
        }
        if (!wrote_direct) {
            const gp = try std.fmt.allocPrint(gpa, "{s}/c{d:0>2}.bin", .{ out_dir, ci });
            defer gpa.free(gp);
            try writeFileChunked(io, gp, cb.items);
            std.debug.print("global col {d}: {d} bytes\n", .{ ci, cb.items.len });
        }
    }
}


const StrRank = struct { rank: []u32, byrank: []u32 };

fn buildStrRank(a: std.mem.Allocator, sd: columnar_mod.StrData, first: []const u32) !?StrRank {
    const ndv = first.len;
    if (ndv < 2 or ndv > 100_000) return null;
    const byrank = try a.alloc(u32, ndv);
    for (byrank, 0..) |*x, i| x.* = @intCast(i);
    const Ctx = struct {
        sd: columnar_mod.StrData,
        first: []const u32,
        fn less(self: @This(), x: u32, y: u32) bool {
            return std.mem.order(u8, self.sd.at(self.first[x]), self.sd.at(self.first[y])) == .lt;
        }
    };
    std.mem.sort(u32, byrank, Ctx{ .sd = sd, .first = first }, Ctx.less);
    const rank = try a.alloc(u32, ndv);
    for (byrank, 0..) |id, pos| rank[id] = @intCast(pos);
    return .{ .rank = rank, .byrank = byrank };
}
fn benchGlobal(io: std.Io, gpa: std.mem.Allocator, dir: []const u8, queries_path: []const u8, repeat: usize) !void {
    const mp = try std.fmt.allocPrint(gpa, "{s}/meta", .{dir});
    defer gpa.free(mp);
    const mb = try std.Io.Dir.cwd().readFileAlloc(io, mp, gpa, .limited(1 << 20));
    var p: usize = 4;
    const total: usize = @intCast(try rdU64(mb, &p));
    const nc: usize = @intCast(try rdU32(mb, &p));
    const t = try gpa.create(columnar_mod.Table);
    t.* = .{ .nrows = total, .cols = &.{}, .data = &.{}, .enc = &.{}, .arena = columnar_mod.ChunkArena.init(gpa), .heap = gpa };
    const a = t.arena.allocator();
    t.cols = try a.alloc(columnar_mod.Column, nc);
    t.data = try a.alloc(columnar_mod.Data, nc);
    t.enc = try a.alloc(?columnar_mod.Encoding, nc);
    t.valid = try a.alloc(?[]u8, nc);
    t.stats = try a.alloc(?[]columnar_mod.BlockStat, nc);
    @memset(t.enc, null);
    @memset(t.valid, null);
    @memset(t.stats, null);
    for (0..nc) |ci| {
        const kind = mb[p];
        const w = mb[p + 1];
        p += 2;
        const nl = std.mem.readInt(u16, mb[p..][0..2], .little);
        p += 2;
        const name = try a.dupe(u8, mb[p .. p + nl]);
        p += nl;
        t.cols[ci] = .{ .name = name, .kind = switch (kind) {
            0 => .int,
            1 => .float,
            else => .str,
        }, .numeric = kind != 2 };
        const cp = try std.fmt.allocPrint(gpa, "{s}/c{d:0>2}.bin", .{ dir, ci });
        defer gpa.free(cp);
        const data = try mapRawFile(io, cp);
        if (kind == 0) {
            if (w == 1) t.data[ci] = .{ .ints8 = @as([]i8, @alignCast(std.mem.bytesAsSlice(i8, data[0..total]))) } else if (w == 2) t.data[ci] = .{ .ints16 = @as([]i16, @alignCast(std.mem.bytesAsSlice(i16, data[0 .. total * 2]))) } else if (w == 4) t.data[ci] = .{ .ints32 = @as([]i32, @alignCast(std.mem.bytesAsSlice(i32, data[0 .. total * 4]))) } else t.data[ci] = .{ .ints = @as([]i64, @alignCast(std.mem.bytesAsSlice(i64, data[0 .. total * 8]))) };
        } else if (kind == 1) {
            t.data[ci] = .{ .floats = @as([]f64, @alignCast(std.mem.bytesAsSlice(f64, data[0 .. total * 8]))) };
        } else {
            var q: usize = 0;
            const ndv: usize = @intCast(try rdU32(data, &q));
            const offs = @as([]u32, @alignCast(std.mem.bytesAsSlice(u32, data[q .. q + (ndv + 1) * 4])));
            q += (ndv + 1) * 4;
            const blen: usize = @intCast(try rdU64(data, &q));
            const dbytes = data[q .. q + blen];
            q = std.mem.alignForward(usize, q + blen, 4);
            const ids = @as([]u32, @alignCast(std.mem.bytesAsSlice(u32, data[q .. q + total * 4])));
            t.data[ci] = .{ .strs = .{ .offsets = @constCast(offs), .bytes = @constCast(dbytes), .dict_ids = ids } };
            const first = try a.alloc(u32, @max(ndv, 1));
            const counts = try a.alloc(u32, @max(ndv, 1));
            @memset(first, 0);
            @memset(counts, 0);
            for (ids, 0..) |id, ri| {
                if (id < ndv) {
                    if (counts[id] == 0) first[id] = @intCast(ri);
                    counts[id] += 1;
                }
            }
            var srank: []u32 = &.{};
            var sbyrank: []u32 = &.{};
            if (try buildStrRank(a, t.data[ci].strs, first)) |r| {
                srank = r.rank;
                sbyrank = r.byrank;
            }
            t.enc[ci] = .{ .ids = ids, .first = first, .counts = counts, .rank = srank, .byrank = sbyrank };
        }
    }
    for (t.cols, 0..) |c, ci| {
        if (c.kind == .int) t.computeStats(a, ci) catch {};
    }
    t.buildEncodings(a) catch {};
    var eng = engine_mod.Engine.init(gpa);
    eng.io = io;
    defer eng.deinit();
    try eng.adoptColumnar("hits", t);
    const defs = try gpa.alloc(engine_mod.ColumnDef, nc);
    defer gpa.free(defs);
    for (t.cols, 0..) |c, i| defs[i] = .{ .name = c.name, .type_name = switch (c.kind) {
        .int => "int",
        .float => "double",
        .str => "text",
    } };
    try eng.createIfMissing("hits", defs);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const qa = arena.allocator();
    const text = try std.Io.Dir.cwd().readFileAlloc(io, queries_path, qa, .limited(64 * 1024 * 1024));
    for (0..@max(repeat, 1)) |_| {
        var qi: usize = 0;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \r\t");
            if (line.len == 0) continue;
            qi += 1;
            var qarena = std.heap.ArenaAllocator.init(gpa);
            defer qarena.deinit();
            const qa2 = qarena.allocator();
            var parser = sql.Parser.init(qa2, line) catch continue;
            const stmt = parser.parseStatement() catch continue;
            const s0 = std.Io.Clock.now(.awake, io).nanoseconds;
            _ = eng.exec(qa2, stmt) catch |e| {
                std.debug.print("q{d}\tERROR {s}\n", .{ qi, @errorName(e) });
                continue;
            };
            const ms = @as(f64, @floatFromInt(std.Io.Clock.now(.awake, io).nanoseconds - s0)) / 1e6;
            std.debug.print("q{d}\t{d:.3} ms\n", .{ qi, ms });
        }
    }
}
