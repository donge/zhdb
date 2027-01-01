const rg = @import("rowgroups.zig");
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
    \\  zhdb copy <file.parquet> <db.zdb>
    \\  zhdb copy <file.tsv> <db.zdb> [--schema=<schema.tsv>]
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
    var index_arena = std.heap.ArenaAllocator.init(gpa);
    defer index_arena.deinit();
    var groups: ?rg.Source = null;
    defer if (groups) |source| std.posix.munmap(source.bytes);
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
            var has_db = true;
            if (std.Io.Dir.cwd().openFile(io, dp, .{})) |f0| {
                f0.close(io);
            } else |err| {
                if (err == error.FileNotFound) has_db = false else return err;
            }
            if (has_db) {
            const f0 = try std.Io.Dir.cwd().openFile(io, dp, .{});
            const fsize = (try f0.stat(io)).size;
            f0.close(io);
            groups = try rg.Source.open(index_arena.allocator(), io, dp);
            if (groups != null) {
                if (writeback or wal_path != null or std.c.getenv("ZHDB_REPLICA_WAL") != null) return error.ReadOnlySnapshot;
            } else if (std.c.getenv("ZHDB_MMAP_SERVE") != null) {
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
                    if (engine.columnarTable(tableNameForPath(dp))) |t| {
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
            }
        } else if (load_path) |lp| try loadFile(&engine, io, gpa, lp, tableNameForPath(lp));
        if (wal_path) |wp| {
            engine.openWal(wp);
            const n = try engine.replayWal(io, gpa);
            std.debug.print("wal replayed: {d} statements from {s}\n", .{ n, wp });
        }
        var server = pg.Server{
            .groups = groups,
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
        if (std.c.getenv("ZHDB_REPLICA_WAL")) |rw| {
            engine.openWal(std.mem.span(rw));
            const applied = try gpa.create(usize);
            applied.* = 0;
            _ = engine.applyWalTail(io, gpa, applied) catch {};
            const RP = struct {
                srv: *pg.Server,
                e: *engine_mod.Engine,
                io: std.Io,
                gpa: std.mem.Allocator,
                applied: *usize,
                fn run(x: *@This()) void {
                    while (true) {
                        x.srv.mutex.lockUncancelable(x.io);
                        _ = x.e.applyWalTail(x.io, x.gpa, x.applied) catch {};
                        x.srv.mutex.unlock(x.io);
                        const ts: std.c.timespec = .{ .sec = 0, .nsec = 100_000_000 };
                        _ = std.c.nanosleep(&ts, null);
                    }
                }
            };
            const rp = try gpa.create(RP);
            rp.* = .{ .srv = &server, .e = &engine, .io = io, .gpa = gpa, .applied = applied };
            _ = std.Thread.spawn(.{}, RP.run, .{rp}) catch null;
        }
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
        try loadFile(&engine, io, gpa, path, tableNameForPath(path));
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
        const rt = engine.columnarTable(tableNameForPath(src)) orelse return error.TableNotFound;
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
        const schema = if (args.next()) |arg| blk: {
            const prefix = "--schema=";
            if (!std.mem.startsWith(u8, arg, prefix) or arg.len == prefix.len or args.next() != null) return error.InvalidArgument;
            break :blk arg[prefix.len..];
        } else null;
        if (std.ascii.endsWithIgnoreCase(src, ".parquet")) {
            if (schema != null) return error.ParquetHasSchema;
            return rg.importFile(io, gpa, src, dst, null);
        }
        if (std.c.getenv("ZHDB_ROW_GROUPS") != null)
            return rg.importFile(io, gpa, src, dst, schema orelse return error.MissingSchema);
        if (schema != null or std.c.getenv("ZHDB_FUSED_LOAD") != null)
            return loadFileFusedToSnapshot(io, gpa, src, dst, schema);
        var load_gpa = gpa;
        if (std.c.getenv("ZHDB_MMAP_LOAD")) |size_text| {
            const dir = std.fs.path.dirname(dst) orelse ".";
            const stamp = std.Io.Clock.now(.awake, io).nanoseconds;
            const tmp_path = try std.fmt.allocPrint(gpa, "{s}/.zhdb-load-{d}.mmap", .{ dir, stamp });
            const mmap_size = text_mod.parseSize(std.mem.span(size_text)) catch (64 << 30);
            load_mm = try mmap_alloc.MmapAlloc.init(io, tmp_path, mmap_size);
            load_gpa = load_mm.?.allocator();
        }
        const copy_table = tableNameForPath(dst);
        if (std.c.getenv("ZHDB_COL_LOAD") != null) {
            try loadFileColumnar(&engine, io, load_gpa, src, copy_table);
        } else {
            try loadFile(&engine, io, gpa, src, copy_table);
        }
        if (std.c.getenv("ZHDB_SKIP_SAVE") == null) try saveSnapshot(&engine, io, gpa, copy_table, dst);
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
            groups = try rg.Source.open(index_arena.allocator(), io, dp);
            if (groups != null) return benchFile(&engine, io, gpa, path.?, repeat, groups);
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
            try loadSnapshot(&engine, io, gpa, dp, null);
        } else if (load_path) |lp| {
            const load_table = tableNameForPath(lp);
            if (std.c.getenv("ZHDB_COL_LOAD") != null) {
                try loadFileColumnar(&engine, io, gpa, lp, load_table);
            } else {
                try loadFile(&engine, io, gpa, lp, load_table);
            }
            if (std.c.getenv("ZHDB_BENCH_DROP_ROWS") != null) engine.dropRowsForBench(load_table);
        }
        ltrace(io, "bench-start");
        try benchFile(&engine, io, gpa, path.?, repeat, null);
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
        const col = column orelse {
            try stdout.writeStreamingAll(io, "missing --column\n");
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
        var value_col: ?[]const u8 = null;
        var filter_col: ?[]const u8 = null;
        while (args.next()) |a| {
            if (std.mem.startsWith(u8, a, "--load=")) load_path = a["--load=".len..];
            if (std.mem.startsWith(u8, a, "--column=")) value_col = a["--column=".len..];
            if (std.mem.startsWith(u8, a, "--filter-column=")) filter_col = a["--filter-column=".len..];
        }
        if (load_path) |lp| try loadFileColumnar(&engine, io, gpa, lp, tableNameForPath(lp));
        try jitBench(&engine, io, gpa, value_col, filter_col, if (load_path) |lp| tableNameForPath(lp) else "data");
    } else if (std.mem.eql(u8, cmd, "jitloop")) {
        var load_path: ?[]const u8 = null;
        var kernel: []const u8 = "neon16";
        var iters: usize = 100;
        var value_col: ?[]const u8 = null;
        while (args.next()) |a| {
            if (std.mem.startsWith(u8, a, "--load=")) load_path = a["--load=".len..];
            if (std.mem.startsWith(u8, a, "--kernel=")) kernel = a["--kernel=".len..];
            if (std.mem.startsWith(u8, a, "--iters=")) iters = std.fmt.parseInt(usize, a["--iters=".len..], 10) catch 100;
            if (std.mem.startsWith(u8, a, "--column=")) value_col = a["--column=".len..];
        }
        if (load_path) |lp| try loadFileColumnar(&engine, io, gpa, lp, tableNameForPath(lp));
        try jitLoop(&engine, gpa, kernel, iters, value_col, if (load_path) |lp| tableNameForPath(lp) else "data");
    } else if (std.mem.eql(u8, cmd, "jitgroup")) {
        var load_path: ?[]const u8 = null;
        var iters: usize = 20;
        var key_col: ?[]const u8 = null;
        while (args.next()) |a| {
            if (std.mem.startsWith(u8, a, "--load=")) load_path = a["--load=".len..];
            if (std.mem.startsWith(u8, a, "--iters=")) iters = std.fmt.parseInt(usize, a["--iters=".len..], 10) catch 20;
            if (std.mem.startsWith(u8, a, "--column=")) key_col = a["--column=".len..];
        }
        if (load_path) |lp| try loadFileColumnar(&engine, io, gpa, lp, tableNameForPath(lp));
        try jitGroup(&engine, gpa, iters, key_col, if (load_path) |lp| tableNameForPath(lp) else "data");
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
test "alter add column keeps columnar rows aligned" {
    var engine = engine_mod.Engine.init(std.testing.allocator);
    defer engine.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try runForTest(&engine, a, "create table ac(id bigint, note text)");
    _ = try runForTest(&engine, a, "insert into ac values (1,'hello'),(2,'world')");
    _ = try runForTest(&engine, a, "alter table ac add extra text");
    _ = try runForTest(&engine, a, "alter table ac add extra text");
    _ = try runForTest(&engine, a, "alter table ac add org varchar(100)");
    const t = engine.find("ac").?;
    try std.testing.expectEqual(@as(usize, 4), t.cols.len);
    try std.testing.expectEqual(@as(usize, 4), t.placeholder.len);
    // Existing rows keep their old width; trailing cells read as NULL.
    for (t.rows.items) |row| try std.testing.expectEqual(@as(usize, 2), row.len);
    const res = try runForTest(&engine, a, "select id, extra from ac order by id");
    try std.testing.expectEqual(@as(usize, 2), res.rows.len);
    try std.testing.expect(res.rows[0][1] == .null);
    engine.beginTxn();
    _ = try runForTest(&engine, a, "update ac set note = 'changed' where id = 1");
    try engine.commitTxn(std.testing.io);
    const res2 = try runForTest(&engine, a, "select id, note, extra from ac order by id");
    try std.testing.expectEqual(@as(usize, 2), res2.rows.len);
    try std.testing.expectEqualStrings("changed", res2.rows[0][1].text);
    try std.testing.expect(res2.rows[0][2] == .null);
    const cols = try runForTest(&engine, a, "select column_name from information_schema.columns where table_name = 'ac' order by ordinal_position");
    try std.testing.expectEqual(@as(usize, 4), cols.rows.len);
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

fn tableNameForPath(path: []const u8) []const u8 {
    if (std.c.getenv("ZHDB_TABLE")) |v| {
        const name = std.mem.span(v);
        if (name.len != 0) return name;
    }
    const base = std.fs.path.basename(path);
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse base.len;
    const stem = base[0..dot];
    return if (stem.len != 0) stem else "data";
}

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
    const table_name = tableNameForPath(path);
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
    try engine.adoptColumnar(table_name, t);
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
    try engine.createIfMissing(table_name, defs);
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
        // Reserve the low hash bits for probing within each shard.
        const idx: usize = h >> @intCast(32 - std.math.log2_int(usize, ns));
        const s = &self.shards[idx];
        s.lock.lockUncancelable(self.io);
        defer s.lock.unlock(self.io);
        const local = try s.dl.internHashed(text, h);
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

fn appendBytesMain(out: *std.ArrayList(u8), alloc: std.mem.Allocator, v: anytype) !void {
    try out.appendSlice(alloc, std.mem.asBytes(v));
}

const lz4 = @import("lz4");

const FusedPart = struct {
    io: std.Io,
    file: std.Io.File,
    gpa: std.mem.Allocator,
    cols: []const engine_mod.columnar.Column,
    kinds: []const @TypeOf(engine_mod.mapType("int")),
    strs: []?*ShardedStr,
    buffers: []std.ArrayList(u8),
    nulls: []?[]u8,
    ncols: usize,
    nparts: usize,
    part: usize,
    start: usize,
    end: usize,
    empty_ids: []?u32 = &.{},
    rows: usize = 0,
    err: ?anyerror = null,

    fn run(w: *FusedPart) void {
        w.parse() catch |e| {
            w.err = e;
        };
    }

    fn parse(w: *FusedPart) !void {
        const ncols = w.ncols;
        w.empty_ids = try w.gpa.alloc(?u32, ncols);
        defer w.gpa.free(w.empty_ids);
        @memset(w.empty_ids, null);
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
                if (got == 0) return error.UnexpectedEndOfFile;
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
            const words = lr / 8 + 1024;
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
            if ((tab == text.len) != (ci + 1 == ncols)) return error.BadColumnCount;
            const cell = text[p..tab];
            const is_null = (cell.len == 2 and cell[0] == '\\' and cell[1] == 'N') or (cell.len == 4 and std.ascii.eqlIgnoreCase(cell, "NULL"));
            if (is_null) try w.setNull(ci, lr);
            switch (w.cols[ci].kind) {
                .str => {
                    const empty = is_null or cell.len == 0;
                    if (empty and w.empty_ids[ci] == null) w.empty_ids[ci] = try w.strs[ci].?.intern("");
                    const ids = std.mem.bytesAsSlice(u32, std.mem.sliceAsBytes(istage[ci * fused_block_rows ..][0..fused_block_rows]));
                    ids[blk] = if (empty) w.empty_ids[ci].? else try w.strs[ci].?.intern(cell);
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
            const start = ci * fused_block_rows;
            const col: columnar.Data = switch (c.kind) {
                .int => .{ .ints = istage[start..][0..rows] },
                .float => .{ .floats = fstage[start..][0..rows] },
                .str => {
                    // Keep only compressed shard IDs until global offsets are known.
                    const raw = std.mem.sliceAsBytes(istage[start..][0..rows])[0 .. rows * 4];
                    const packed_ids = try lz4.compress(w.gpa, raw);
                    defer w.gpa.free(packed_ids);
                    try appendBytesMain(&w.buffers[slot], w.gpa, &@as(u32, @intCast(packed_ids.len)));
                    try w.buffers[slot].appendSlice(w.gpa, packed_ids);
                    continue;
                },
            };
            try columnar.Table.encodeIntBlockInto(col, 0, rows, w.gpa, &w.buffers[slot]);
        }
    }
};

// Each worker encodes its own row range and a stripe of the dictionary.
// ZDB11 accepts independent prefix-compressed chunks in shard order.
const FusedStrEnc = struct {
    ids: []const u8,
    rows: usize,
    width: u8,
    bases: []const u32,
    chunks: []DictChunk,
    part: usize,
    stride: usize,
    alloc: std.mem.Allocator,
    out: std.ArrayList(u8) = .empty,
    err: ?anyerror = null,

    fn run(e: *@This()) void {
        e.encode() catch |err| {
            e.err = err;
        };
    }

    fn encode(e: *@This()) !void {
        var k = e.part;
        while (k < e.chunks.len) : (k += e.stride) try e.chunks[k].encode();
        var scratch: [fused_block_rows]u32 = undefined;
        var src = e.ids;
        var start: usize = 0;
        while (start < e.rows) : (start += fused_block_rows) {
            const block = scratch[0..@min(fused_block_rows, e.rows - start)];
            const len = std.mem.readInt(u32, src[0..4], .little);
            try lz4.decompress(std.mem.sliceAsBytes(block), src[4..][0..len]);
            src = src[4 + len ..];
            for (block) |*id| id.* = e.bases[id.* >> 24] + (id.* & 0xffffff);
            try columnar.Table.encodeStrIdBlockInto(block, e.width, e.alloc, &e.out);
        }
    }
};

const DictChunk = struct {
    soffs: []const u32,
    bytes: []const u8,
    out: []u8 = &.{},
    ulen: usize = 0,
    fn encode(c: *DictChunk) !void {
        const alloc = std.heap.smp_allocator;
        var aw: std.Io.Writer.Allocating = try .initCapacity(alloc, 1 << 16);
        errdefer aw.deinit();
        var win: [std.compress.flate.max_window_len]u8 = undefined;
        var comp = try std.compress.flate.Compress.init(&aw.writer, &win, .raw, .level_1);
        var prev: []const u8 = "";
        var ulen: usize = 0;
        for (0..c.soffs.len - 1) |id| {
            const key = c.bytes[c.soffs[id]..c.soffs[id + 1]];
            var p2: usize = 0;
            const lim = @min(prev.len, key.len);
            while (p2 < lim and prev[p2] == key[p2]) p2 += 1;
            try writeVarintTo(&comp.writer, p2);
            try writeVarintTo(&comp.writer, key.len - p2);
            try comp.writer.writeAll(key[p2..]);
            ulen += varlenLen(p2) + varlenLen(key.len - p2) + (key.len - p2);
            prev = key;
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

fn loadFileFusedToSnapshot(io: std.Io, gpa: std.mem.Allocator, src: []const u8, dst: []const u8, schema: ?[]const u8) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const hf = try std.Io.Dir.cwd().openFile(io, schema orelse src, .{});
    defer hf.close(io);
    var hbuf: [1 << 20]u8 = undefined;
    const hn = try hf.readPositionalAll(io, &hbuf, 0);
    const nl = std.mem.indexOfScalar(u8, hbuf[0..hn], '\n') orelse if (schema != null and hn < hbuf.len) hn else return error.BadHeader;
    const schema_line = if (std.mem.startsWith(u8, hbuf[0..nl], "#schema:")) hbuf["#schema:".len..nl] else return error.BadHeader;
    const defs = try parseSchemaDefs(a, schema_line);
    if (defs.len == 0) return error.BadHeader;
    const hdr_end = if (schema == null) nl + 1 else 0;
    const file = try std.Io.Dir.cwd().openFile(io, src, .{});
    defer file.close(io);
    const fsize: usize = @intCast((try file.stat(io)).size);
    const limit = if (std.c.getenv("ZHDB_STREAM_JOBS")) |v| try std.fmt.parseInt(usize, std.mem.span(v), 10) else 16;
    if (limit == 0 or limit > 64) return error.InvalidJobCount;
    const nparts = @min(limit, 1 + (fsize - hdr_end) / (4 << 20));
    const starts = try a.alloc(usize, nparts + 1);
    starts[0] = hdr_end;
    starts[nparts] = fsize;
    for (1..nparts) |i| {
        var b = hdr_end + i * ((fsize - hdr_end) / nparts);
        var win: [1 << 16]u8 = undefined;
        while (b < fsize) {
            const n = try file.readPositionalAll(io, &win, b);
            if (n == 0) return error.UnexpectedEndOfFile;
            if (std.mem.indexOfScalar(u8, win[0..n], '\n')) |k| {
                b += k + 1;
                break;
            }
            b += n;
        }
        starts[i] = b;
    }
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
    defer for (strs) |entry| {
        if (entry) |sh| {
            sh.deinit(gpa);
            gpa.destroy(sh);
        }
    };
    for (cols, 0..) |c, ci| {
        if (c.kind != .str) continue;
        const sh = try gpa.create(ShardedStr);
        sh.* = try ShardedStr.init(io, gpa, 0, 0);
        strs[ci] = sh;
    }
    const buffers = try a.alloc(std.ArrayList(u8), ncols * nparts);
    for (buffers) |*b| b.* = .empty;
    defer for (buffers) |*b| b.deinit(gpa);
    const nulls = try a.alloc(?[]u8, ncols * nparts);
    defer for (nulls) |mask| if (mask) |b| gpa.free(b);
    @memset(nulls, null);
    const part_rows = try gpa.alloc(usize, nparts);
    defer gpa.free(part_rows);
    const base = try gpa.alloc(usize, nparts);
    defer gpa.free(base);

    const ws = try gpa.alloc(FusedPart, nparts);
    defer gpa.free(ws);
    const ths = try gpa.alloc(?std.Thread, nparts);
    defer gpa.free(ths);
    for (0..nparts) |pi| {
        ws[pi] = .{ .io = io, .file = file, .gpa = gpa, .cols = cols, .kinds = kinds, .strs = strs, .buffers = buffers, .nulls = nulls, .ncols = ncols, .nparts = nparts, .part = pi, .start = starts[pi], .end = starts[pi + 1] };
        ths[pi] = std.Thread.spawn(.{ .stack_size = 8 << 20 }, FusedPart.run, .{&ws[pi]}) catch null;
        if (ths[pi] == null) ws[pi].run();
    }
    for (ths) |mth| if (mth) |th| th.join();
    var nrows: usize = 0;
    for (ws, 0..) |w, pi| {
        if (w.err) |err| return err;
        base[pi] = nrows;
        part_rows[pi] = w.rows;
        nrows += w.rows;
    }
    logRss(io, "fused-after-parse");

    // Merge null bitmaps.
    const valid = try gpa.alloc(?[]u8, ncols);
    defer gpa.free(valid);
    defer for (valid) |mask| if (mask) |b| gpa.free(b);
    @memset(valid, null);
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
        const hn2: u8 = if (valid[ci] != null) 1 else 0;
        try appendBytesMain(&hdr, gpa, &hn2);
    }
    for (0..ncols) |ci| {
        if (valid[ci]) |vb| try hdr.appendSlice(gpa, vb[0..words]);
    }
    try wout.write(hdr.items);

    var nb: usize = 0;
    for (part_rows) |rows| nb += (rows + fused_block_rows - 1) / fused_block_rows;
    const enc = try a.alloc(FusedStrEnc, nparts);
    for (cols, 0..) |c, ci| {
        var head = std.ArrayList(u8).empty;
        defer head.deinit(gpa);
        try appendBytesMain(&head, gpa, &@as(u32, @intCast(nb)));
        const first = ci * nparts;
        if (c.kind != .str) {
            try wout.write(head.items);
            for (buffers[first..][0..nparts]) |*b| {
                try wout.write(b.items);
                b.deinit(gpa);
                b.* = .empty;
            }
            continue;
        }

        const sh = strs[ci].?;
        var bases: [ShardedStr.ns]u32 = undefined;
        var chunks: [ShardedStr.ns]DictChunk = undefined;
        var count: u32 = 0;
        var ndv: u32 = 0;
        var raw_len: u64 = 0;
        for (sh.shards, 0..) |*shard, si| {
            const dl = &shard.dl;
            bases[si] = ndv;
            if (dl.ndv == 0) continue;
            chunks[count] = .{ .soffs = dl.offs[0..dl.ndv + 1], .bytes = dl.bytes[0..dl.used] };
            count += 1;
            ndv += @intCast(dl.ndv);
            raw_len += dl.used;
        }
        if (raw_len > std.math.maxInt(u32)) return error.DictionaryTooLarge;
        const width: u8 = if (ndv <= 1) 0 else @intCast(32 - @clz(ndv - 1));
        for (enc, 0..) |*e, pi| {
            e.* = .{ .ids = buffers[first + pi].items, .rows = part_rows[pi], .width = width, .bases = &bases, .chunks = chunks[0..count], .part = pi, .stride = nparts, .alloc = gpa };
            ths[pi] = std.Thread.spawn(.{}, FusedStrEnc.run, .{e}) catch null;
            if (ths[pi] == null) e.run();
        }
        for (ths) |thread| if (thread) |th| th.join();
        defer for (enc) |*e| e.out.deinit(gpa);
        defer for (chunks[0..count]) |ch| std.heap.smp_allocator.free(ch.out);
        for (enc) |e| if (e.err) |err| return err;
        sh.deinit(gpa);
        gpa.destroy(sh);
        strs[ci] = null;
        for (buffers[first..][0..nparts]) |*b| {
            b.deinit(gpa);
            b.* = .empty;
        }
        try head.append(gpa, 1);
        try appendBytesMain(&head, gpa, &ndv);
        try appendBytesMain(&head, gpa, &count);
        try appendBytesMain(&head, gpa, &raw_len);
        try wout.write(head.items);
        for (chunks[0..count]) |ch| {
            var hd: [9]u8 = undefined;
            hd[0] = 1;
            std.mem.writeInt(u32, hd[1..5], @intCast(ch.ulen), .little);
            std.mem.writeInt(u32, hd[5..9], @intCast(ch.out.len), .little);
            try wout.write(&hd);
            try wout.write(ch.out);
        }
        for (enc) |e| try wout.write(e.out.items);
    }
    var tail: [5]u8 = .{ 0, 0, 0, 0, 0 };
    try wout.write(&tail);
    const st = try out.stat(io);
    std.debug.print("fused snapshot {s}: {d} rows, {d} cols, {d} bytes\n", .{ dst, nrows, ncols, st.size });
    logRss(io, "fused-done");
}

fn loadFileColumnarOnePass2(engine: *engine_mod.Engine, io: std.Io, gpa: std.mem.Allocator, path: []const u8, defs: anytype, table_name: []const u8) !void {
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
    // The head of the file may not be representative of the global row
    // length, so estimate it from 32 spread windows.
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
        // A fixed-size sample can miss rare wide values. Floor staging at i32
        // so the single pass cannot overflow; exact per-column ranges are
        // applied to the final table after the parse, so this costs only
        // transient memory.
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
        // Per-shard density: row length can vary by region, so a global
        // average can mis-size shards and force a full re-read on overflow.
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
    try engine.installColumnarForLoad(table_name, ct);
    arenaTrace(ct, "post-install");
    if (std.c.getenv("ZHDB_ONEPASS2_PROF") != null) std.debug.print("[op2] install done\n", .{});
}

fn loadFileColumnar(engine: *engine_mod.Engine, io: std.Io, gpa: std.mem.Allocator, path: []const u8, table_name: []const u8) !void {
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
    try engine.createIfMissing(table_name, defs);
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
        if (loadFileColumnarOnePass2(engine, io, gpa, path, defs, table_name)) |_| {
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
        try engine.installColumnarForLoad(table_name, pct);
        if (std.c.getenv("ZHDB_DUMMY_ROWS") != null) engine.fillDummyRowsForBench(table_name, tstats.rows);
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
    std.debug.print("loaded {d} rows into columnar {s} in {d:.3} s ({d:.0} rows/s) ct.nrows={d} cap={d}\n", .{ n, table_name, secs, if (secs > 0) @as(f64, @floatFromInt(n)) / secs else 0, ct.nrows, cap });
    const t0 = std.Io.Clock.now(.awake, io).nanoseconds;
    if (comptime builtin.os.tag == .macos) _ = malloc_zone_pressure_relief(null, 0);
    try ct.finalizeLoad();
    if (comptime builtin.os.tag == .macos) _ = malloc_zone_pressure_relief(null, 0);
    try ct.narrowIntColumns();
    if (comptime builtin.os.tag == .macos) _ = malloc_zone_pressure_relief(null, 0);
    const t1 = std.Io.Clock.now(.awake, io).nanoseconds;
    std.debug.print("columnar encodings {d:.3} s\n", .{@as(f64, @floatFromInt(t1 - t0)) / 1e9});
    try engine.installColumnarForLoad(table_name, ct);
    if (std.c.getenv("ZHDB_DUMMY_ROWS") != null) engine.fillDummyRowsForBench(table_name, n);
}
fn loadFile(engine: *engine_mod.Engine, io: std.Io, gpa: std.mem.Allocator, path: []const u8, table_name: []const u8) !void {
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
    try engine.createIfMissing(table_name, defs);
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
        try engine.insertRow(table_name, vals.items);
        n += 1;
    }
    const elapsed_ns = std.Io.Clock.now(.awake, io).nanoseconds - start;
    const secs = @as(f64, @floatFromInt(elapsed_ns)) / 1e9;
    std.debug.print("loaded {d} rows into {s} in {d:.3} s ({d:.0} rows/s)\n", .{ n, table_name, secs, @as(f64, @floatFromInt(n)) / secs });
    const t0 = std.Io.Clock.now(.awake, io).nanoseconds;
    try engine.buildColumnar(table_name);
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
fn benchFile(engine: *engine_mod.Engine, io: std.Io, gpa: std.mem.Allocator, path: []const u8, repeat: usize, groups: ?rg.Source) !void {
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
        var fast_printed = false;
        while (attempt < repeat) : (attempt += 1) {
            _ = qarena.reset(.retain_capacity);
            const a = qarena.allocator();
            const cpu0 = if (qtime) cpuUs() else 0;
            const start = std.Io.Clock.now(.awake, io).nanoseconds;
            var parser = sql.Parser.init(a, q) catch continue;
            const stmt = parser.parseStatement() catch continue;
            var local: engine_mod.Engine = undefined;
            var local_ok = false;
            defer if (local_ok) local.deinit();
            if (groups) |source| {
                var psource = source;
                if (stmt == .select) {
                    if (stmt.select.where) |w| psource = try source.pruneWhere(a, w);
                }
                if (try psource.execute(a, stmt)) |rs| {
                    const raw_ns = std.Io.Clock.now(.awake, io).nanoseconds - start;
                    const ms = @as(f64, @floatFromInt(if (raw_ns > 0 and raw_ns < std.math.maxInt(i64)) @as(i64, @intCast(raw_ns)) else 0)) / 1e6;
                    if (ms < best) best = ms;
                    rows = rs.rows.len;
                    if (rs.rows.len > 0 and !fast_printed) {
                        fast_printed = true;
                        const dump_all = std.c.getenv("ZHDB_DUMP_ALL") != null;
                        const nprint: usize = if (dump_all) rs.rows.len else 1;
                        for (rs.rows[0..nprint]) |row| {
                            var line = std.ArrayList(u8).empty;
                            defer line.deinit(a);
                            for (row, 0..) |v, ci| {
                                if (ci > 0) try line.append(a, '\t');
                                try line.appendSlice(a, try engine_mod.formatValue(a, v));
                            }
                            std.debug.print("   -> {s}\n", .{line.items});
                        }
                    }
                    continue;
                }
                local = engine_mod.Engine.init(gpa);
                local.io = io;
                local_ok = true;
                try psource.prepare(&local, a, parser.toks, stmt);
            }
            const active = if (groups != null) &local else engine;
            const res = active.exec(a, stmt) catch |e| {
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
fn pickIntColumn(ct: *const engine_mod.columnar.Table, requested: ?[]const u8, skip: usize) ?usize {
    if (requested) |name| return ct.find(name);
    var found: usize = 0;
    for (ct.data, 0..) |d, i| {
        if (!d.isInt()) continue;
        if (found == skip) return i;
        found += 1;
    }
    return null;
}

fn jitBench(engine: *engine_mod.Engine, io: std.Io, gpa: std.mem.Allocator, value_col: ?[]const u8, filter_col: ?[]const u8, table_name: []const u8) !void {
    const ct = engine.columnarTable(table_name) orelse {
        std.debug.print("no columnar table\n", .{});
        return;
    };
    const width_idx = pickIntColumn(ct, value_col, 0) orelse {
        std.debug.print("no integer value column\n", .{});
        return;
    };
    const adv_idx = pickIntColumn(ct, filter_col, 1) orelse width_idx;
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
fn jitLoop(engine: *engine_mod.Engine, gpa: std.mem.Allocator, kernel: []const u8, iters: usize, value_col: ?[]const u8, table_name: []const u8) !void {
    const ct = engine.columnarTable(table_name) orelse return;
    const wi = pickIntColumn(ct, value_col, 0) orelse return;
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
fn jitGroup(engine: *engine_mod.Engine, gpa: std.mem.Allocator, iters: usize, key_col: ?[]const u8, table_name: []const u8) !void {
    const ct = engine.columnarTable(table_name) orelse return;
    const wi = pickIntColumn(ct, key_col, 0) orelse return;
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
