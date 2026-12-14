// ZRG1 is read-only. The index borrows the mmap, query tables own decoded data.
const std = @import("std");
const db = @import("engine.zig");
const c = @import("columnar.zig");
const storage = @import("storage.zig");
const sql = @import("sql.zig");
const Alloc = std.mem.Allocator;

pub fn importFile(io: std.Io, a: Alloc, src: []const u8, dst: []const u8, schema: ?[]const u8) !void {
    const python = if (std.c.getenv("ZHDB_PYTHON")) |v| std.mem.span(v) else "python3";
    const r = try std.process.run(a, io, .{ .argv = &.{ python, "-c", @embedFile("rowgroups.py"), src, dst, schema orelse "" } });
    defer a.free(r.stderr);
    defer a.free(r.stdout);
    std.debug.print("{s}{s}", .{ r.stdout, r.stderr });
    if (r.term != .exited or r.term.exited != 0) return error.ImportFailed;
}

const Reader = struct {
    rest: []const u8,
    fn take(r: *Reader, n: usize) ![]const u8 {
        if (n > r.rest.len) return error.BadSnapshot;
        const b = r.rest[0..n];
        r.rest = r.rest[n..];
        return b;
    }
    fn read(r: *Reader, comptime T: type) !T {
        return std.mem.readInt(T, (try r.take(@sizeOf(T)))[0..@sizeOf(T)], .little);
    }
};

const Block = struct { width: u8, mask: bool, lo: i64, hi: i64, raw: usize, data: []const u8 };
const Group = struct { rows: usize, blocks: []Block };

// Only complete, immutable string columns can be shared across statements.
// Cache storage lives in the snapshot index arena, never in a query arena.
const Cache = struct {
    const Entry = struct { data: c.StrData, enc: c.Encoding, valid: ?[]u8 };
    lock: std.Io.Mutex = .init,
    io: std.Io,
    arena: Alloc,
    slots: []?Entry,
    remaining: usize,

    fn get(cache: *Cache, t: *c.Table, i: usize, ci: usize) bool {
        cache.lock.lockUncancelable(cache.io);
        defer cache.lock.unlock(cache.io);
        const entry = cache.slots[ci] orelse return false;
        t.data[i] = .{ .strs = entry.data };
        t.enc[i] = entry.enc;
        t.valid[i] = entry.valid;
        return true;
    }

    fn put(cache: *Cache, t: *c.Table, i: usize, ci: usize) !void {
        const e = t.enc[i] orelse return;
        const sd = t.data[i].strs;
        const size = sd.bytes.len + 4 * (sd.offsets.len + e.ids.len + e.first.len + e.counts.len + e.rank.len + e.byrank.len) +
            (if (t.valid[i]) |mask| mask.len else 0);
        cache.lock.lockUncancelable(cache.io);
        defer cache.lock.unlock(cache.io);
        if (cache.slots[ci] != null or size > cache.remaining) return;
        cache.remaining -= size;
        const a = cache.arena;
        const ids = try a.dupe(u32, e.ids);
        cache.slots[ci] = .{
            .data = .{ .offsets = try a.dupe(u32, sd.offsets), .bytes = try a.dupe(u8, sd.bytes), .dict_ids = ids },
            .enc = .{ .ids = ids, .first = try a.dupe(u32, e.first), .counts = try a.dupe(u32, e.counts), .rank = try a.dupe(u32, e.rank), .byrank = try a.dupe(u32, e.byrank) },
            .valid = if (t.valid[i]) |mask| try a.dupe(u8, mask) else null,
        };
    }
};

pub const Source = struct {
    bytes: []align(std.heap.page_size_min) u8,
    cols: []c.Column,
    cache: ?*Cache = null,
    groups: []Group,
    rows: usize,

    pub fn open(a: Alloc, io: std.Io, path: []const u8) !?Source {
        const f = try std.Io.Dir.cwd().openFile(io, path, .{});
        defer f.close(io);
        var magic: [4]u8 = undefined;
        if (try f.readPositionalAll(io, &magic, 0) != 4 or !std.mem.eql(u8, &magic, "ZRG1")) return null;
        const bytes = try std.posix.mmap(null, @intCast((try f.stat(io)).size), .{ .READ = true }, .{ .TYPE = .PRIVATE }, f.handle, 0);
        errdefer std.posix.munmap(bytes);
        var r = Reader{ .rest = bytes[4..] };
        const rows = try r.read(u64);
        const count = try r.read(u16);
        if (count == 0 or count > 4096 or rows > std.math.maxInt(u32)) return error.BadSnapshot;
        const cols = try a.alloc(c.Column, count);
        for (cols) |*col| {
            const k = try r.read(u8);
            const name = try r.take(try r.read(u16));
            if (k > 2 or name.len == 0) return error.BadSnapshot;
            col.* = .{ .name = name, .kind = @fromBackingInt(@intCast(k)) };
        }
        var groups: std.ArrayList(Group) = .empty;
        var left = rows;
        while (left > 0) {
            const n = try r.read(u32);
            if (n == 0 or n > left) return error.BadSnapshot;
            left -= n;
            var headers = Reader{ .rest = try r.take(@as(usize, count) * 26) };
            const blocks = try a.alloc(Block, count);
            for (blocks, cols) |*b, col| {
                const w = try headers.read(u8);
                const mask = try headers.read(u8);
                const raw = try headers.read(u32);
                if ((w != 1 and w != 2 and w != 4 and w != 8) or mask > 1 or raw > 1 << 30) return error.BadSnapshot;
                if ((col.kind == .float and w != 8) or (col.kind == .str and w == 8)) return error.BadSnapshot;
                b.* = .{ .width = w, .mask = mask == 1, .raw = raw, .data = try r.take(try headers.read(u32)), .lo = try headers.read(i64), .hi = try headers.read(i64) };
            }
            try groups.append(a, .{ .rows = n, .blocks = blocks });
        }
        if (r.rest.len != 0) return error.BadSnapshot;
        const cache = try a.create(Cache);
        const mb = if (std.c.getenv("ZHDB_RG_CACHE_MB")) |v| try std.fmt.parseInt(u32, std.mem.span(v), 10) else 1024;
        cache.* = .{ .slots = try a.alloc(?Cache.Entry, count), .io = io, .arena = a, .remaining = @as(usize, mb) << 20 };
        @memset(cache.slots, null);
        return .{ .cache = if (mb == 0) null else cache, .bytes = bytes, .cols = cols, .rows = rows, .groups = groups.items };
    }

    // Each PG statement gets its own engine so a concurrent projection cannot
    // invalidate borrowed strings while a response is being written.
    pub fn prepare(source: Source, engine: *db.Engine, a: Alloc, tokens: []const sql.Token, stmt: sql.Stmt) !void {
        if (stmt != .select) return error.ReadOnlySnapshot;
        const sel = stmt.select;
        if (sel.into_table != null or sel.for_update) return error.ReadOnlySnapshot;
        var all = sel.union_all != null or sel.join != null or sel.extra_from.len != 0 or
            (sel.from != null and sel.from.? != .table) or sel.alias_cols.len != 0;
        var selects: usize = 0;
        for (tokens) |tok| if (tok.kind == .ident and !tok.quoted and std.ascii.eqlIgnoreCase(tok.text, "select")) {
            selects += 1;
        };
        if (selects > 1) all = true;
        const simple = !all and sel.from != null and std.ascii.eqlIgnoreCase(sel.from.?.table, "hits");
        for (stmt.select.items) |item| switch (item.expr.*) {
            .star, .star_table => all = true,
            else => {},
        };
        var s = source;
        if (simple and sel.where != null) s = try source.prune(a, sel.where.?);
        if (simple and all and s.groups.len > 1) s = try s.topGroups(a, engine, tokens, sel);
        var selected: std.ArrayList(usize) = .empty;
        for (s.cols, 0..) |col, i| {
            if (all) {
                try selected.append(a, i);
                continue;
            }
            for (tokens) |tok| {
                if (tok.kind == .ident and std.ascii.eqlIgnoreCase(tok.text, col.name)) {
                    try selected.append(a, i);
                    break;
                }
            }
        }
        const n = selected.items.len;
        const gpa = engine.gpa;
        const t = try c.Table.buildEmpty(gpa, &.{}, 0, null, null, null, null);
        errdefer t.destroy(gpa);
        const ar = t.arena.allocator();
        t.nrows = s.rows;
        t.row_cap = s.rows;
        t.cols = try ar.alloc(c.Column, n);
        t.data = try ar.alloc(c.Data, n);
        @memset(t.data, .{ .ints = &.{} });
        t.enc = try ar.alloc(?c.Encoding, n);
        @memset(t.enc, null);
        t.stats = try ar.alloc(?[]c.BlockStat, n);
        @memset(t.stats, null);
        t.valid = try ar.alloc(?[]u8, n);
        @memset(t.valid, null);
        const defs = try a.alloc(db.ColumnDef, n);
        for (selected.items, 0..) |ci, i| {
            const col = s.cols[ci];
            t.cols[i] = col;
            defs[i] = .{ .name = col.name, .type_name = switch (col.kind) {
                .int => "int",
                .float => "double",
                .str => "text",
            } };
        }
        const Scan = struct {
            source: Source,
            t: *c.Table,
            columns: []const usize,
            fn run(ctx: @This(), i: usize) anyerror!void {
                if (ctx.source.cache) |cache| {
                    if (ctx.t.cols[i].kind == .str and cache.get(ctx.t, i, ctx.columns[i])) return;
                }
                try ctx.source.decode(ctx.t, i, ctx.columns[i]);
                try ctx.t.computeStats(ctx.t.arena.allocator(), i);
            }
        };
        try c.Table.parallelScan(Scan{ .source = s, .t = t, .columns = selected.items }, Scan.run);
        try t.buildEncodings(ar);
        if (s.cache) |cache| {
            for (selected.items, 0..) |ci, i| if (t.cols[i].kind == .str) {
                cache.put(t, i, ci) catch {};
            };
        }
        try engine.createIfMissing("hits", defs);
        try engine.adoptColumnar("hits", t);
        if (std.c.getenv("ZHDB_PROF") != null) std.debug.print("[ZRG1] {d}/{d} columns, {d} groups\n", .{ n, s.cols.len, s.groups.len });
    }

    fn subset(s: Source, groups: []Group) Source {
        var copy = s;
        copy.groups = groups;
        if (groups.len != s.groups.len) copy.cache = null;
        copy.rows = 0;
        for (groups) |g| copy.rows += g.rows;
        return copy;
    }

    // Only push down a single comparison on a base table. SQL still evaluates
    // the predicate on every surviving row.
    fn prune(s: Source, a: Alloc, expr: *sql.Expr) !Source {
        if (expr.* != .binary) return s;
        const b = expr.binary;
        if (b.lhs.* != .column or b.rhs.* != .int) return s;
        const op: storage.Op = switch (b.op) {
            .eq => .eq,
            .neq => .neq,
            .lt => .lt,
            .gt => .gt,
            .le => .le,
            .ge => .ge,
            else => return s,
        };
        for (s.cols, 0..) |col, i| {
            if (col.kind != .int or !std.ascii.eqlIgnoreCase(col.name, b.lhs.column)) continue;
            var kept: std.ArrayList(Group) = .empty;
            for (s.groups) |g| {
                const block = g.blocks[i];
                if (storage.rangeMayMatch(block.lo, block.hi, op, b.rhs.int)) try kept.append(a, g);
            }
            return s.subset(kept.items);
        }
        return s;
    }

    /// COUNT(*) with one case-sensitive `col LIKE 'literal'` predicate can be
    /// answered from each group's local dictionary: evaluate the pattern once
    /// per dictionary entry, then count the matching codes. This avoids
    /// interning every URL/Referer into the global dictionary.
    pub fn fastCountLike(s: Source, a: Alloc, stmt: sql.Stmt) !?u64 {
        if (stmt != .select) return null;
        const sel = stmt.select;
        if (sel.join != null or sel.union_all != null or sel.extra_from.len != 0 or sel.from == null or sel.from.? != .table or
            sel.group_by.len != 0 or sel.order_by.len != 0 or sel.having != null or sel.limit != null or sel.offset != null or
            sel.distinct or sel.items.len != 1 or !std.ascii.eqlIgnoreCase(sel.from.?.table, "hits")) return null;
        const e = sel.items[0].expr;
        if (e.* != .call or !std.ascii.eqlIgnoreCase(e.call.name, "count") or !(e.call.star or e.call.args.len == 0) or e.call.distinct) return null;
        const w = sel.where orelse return null;
        if (w.* != .like) return null;
        const l = w.like;
        if (l.negated or l.ci or l.similar or l.operand.* != .column or l.pattern.* != .string) return null;
        var ci: ?usize = null;
        for (s.cols, 0..) |col, i| if (col.kind == .str and std.ascii.eqlIgnoreCase(col.name, l.operand.column)) {
            ci = i;
            break;
        };
        const cidx = ci orelse return null;
        const pat = l.pattern.string;
        const Ctx = struct {
            s: Source, ci: usize, pat: []const u8,
            next: *std.atomic.Value(usize), total: *std.atomic.Value(u64), failed: *std.atomic.Value(bool),
            fn one(self: *@This(), g: Group, scratch: *std.ArrayList(u8)) !u64 {
                const pa = std.heap.page_allocator;
                const b = g.blocks[self.ci];
                try scratch.resize(pa, b.raw);
                try c.zstdDecompressInto(scratch.items, b.data);
                var r = Reader{ .rest = scratch.items };
                const mask = if (b.mask) try r.take((g.rows + 7) / 8) else null;
                const n: usize = try r.read(u32);
                if (n == 0 or n > (1 << 20)) return error.BadSnapshot;
                const offs = try r.take((n + 1) * 4);
                const mb = try pa.alloc(bool, n);
                defer pa.free(mb);
                var st: usize = 0;
                for (0..n) |i| {
                    const en = std.mem.readInt(u32, offs[i * 4 + 4 ..][0..4], .little);
                    if (en < st) return error.BadSnapshot;
                    mb[i] = db.likeMatch(try r.take(en - st), self.pat);
                    st = en;
                }
                var hit: u64 = 0;
                for (0..g.rows) |row| {
                    const id: usize = switch (b.width) {
                        1 => try r.read(u8),
                        2 => try r.read(u16),
                        4 => try r.read(u32),
                        else => return error.BadSnapshot,
                    };
                    if (id >= n) return error.BadSnapshot;
                    if (mask) |m| if ((m[row / 8] & (@as(u8, 1) << @intCast(row % 8))) == 0) continue;
                    if (mb[id]) hit += 1;
                }
                return hit;
            }
            fn run(self: *@This()) void {
                var scratch = std.ArrayList(u8).empty;
                defer scratch.deinit(std.heap.page_allocator);
                var t: u64 = 0;
                while (true) {
                    const i = self.next.fetchAdd(1, .monotonic);
                    if (i >= self.s.groups.len) break;
                    t += self.one(self.s.groups[i], &scratch) catch {
                        self.failed.store(true, .release);
                        return;
                    };
                }
                _ = self.total.fetchAdd(t, .monotonic);
            }
        };
        var next = std.atomic.Value(usize).init(0);
        var total = std.atomic.Value(u64).init(0);
        var failed = std.atomic.Value(bool).init(false);
        var ctx = Ctx{ .s = s, .ci = cidx, .pat = pat, .next = &next, .total = &total, .failed = &failed };
        const nt = @min(@max(std.Thread.getCpuCount() catch 4, 1), @min(s.groups.len, 8));
        if (nt <= 1) {
            ctx.run();
        } else {
            const ths = try a.alloc(?std.Thread, nt);
            defer a.free(ths);
            var spawned: usize = 0;
            for (0..nt) |i| ths[i] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, Ctx.run, .{&ctx}) catch null;
            for (ths) |th| if (th) |t| {
                t.join();
                spawned += 1;
            };
            if (spawned == 0) ctx.run();
        }
        if (failed.load(.acquire)) return error.BadSnapshot;
        return total.load(.acquire);
    }

    // For a bounded star query the global top K is contained in the union
    // of local top K sets. Probe only the sort and filter columns first.
    fn topGroups(s: Source, a: Alloc, engine: *db.Engine, tokens: []const sql.Token, sel: *sql.Select) anyerror!Source {
        if (sel.limit == null or sel.limit.?.* != .int or sel.offset != null or sel.with_ties or sel.distinct or sel.group_by.len != 0 or sel.having != null or sel.items.len != 1 or sel.items[0].expr.* != .star) return s;
        const limit = sel.limit.?.int;
        if (limit <= 0 or limit > 1024) return s;
        const k: usize = @intCast(limit);
        if (sel.order_by.len == 0 and sel.where == null) {
            var n: usize = 0;
            for (s.groups, 0..) |g, i| {
                n += g.rows;
                if (n >= k) return s.subset(s.groups[0 .. i + 1]);
            }
            return s;
        }
        if (sel.order_by.len != 1 or sel.order_by[0].expr.* != .column) return s;
        if (sel.where) |w| {
            if (w.* != .like or w.like.operand.* != .column or w.like.pattern.* != .string) return s;
        }
        const order = sel.order_by[0];
        const ci = for (s.cols, 0..) |col, i| {
            if (col.kind == .int and std.ascii.eqlIgnoreCase(col.name, order.expr.column)) break i;
        } else return s;
        const Hit = struct {
            group: usize,
            value: i64,
            fn less(desc: bool, x: @This(), y: @This()) bool {
                if (x.value == y.value) return x.group < y.group;
                return if (desc) x.value > y.value else x.value < y.value;
            }
        };
        var hits: std.ArrayList(Hit) = .empty;
        try hits.ensureTotalCapacity(a, k * 2);
        for (s.groups, 0..) |g, i| {
            if (g.blocks[ci].mask) return s;
            var tmp = std.heap.ArenaAllocator.init(engine.gpa);
            defer tmp.deinit();
            var probe = db.Engine.init(engine.gpa);
            probe.io = engine.io;
            defer probe.deinit();
            const q = try sql.cloneSelectDeep(tmp.allocator(), sel);
            q.items[0].expr = q.order_by[0].expr;
            const st = sql.Stmt{ .select = q };
            try s.subset(s.groups[i..][0..1]).prepare(&probe, tmp.allocator(), tokens, st);
            const res = try probe.exec(tmp.allocator(), st);
            for (res.rows) |row| {
                if (row.len != 1 or row[0] != .int) return s;
                try hits.append(a, .{ .group = i, .value = row[0].int });
            }
            std.mem.sort(Hit, hits.items, order.desc, Hit.less);
            if (hits.items.len > k) hits.shrinkRetainingCapacity(k);
        }
        var kept: std.ArrayList(Group) = .empty;
        for (s.groups, 0..) |g, i| {
            for (hits.items) |h| if (h.group == i) {
                try kept.append(a, g);
                break;
            };
        }
        return s.subset(kept.items);
    }

    fn decode(s: Source, t: *c.Table, i: usize, ci: usize) !void {
        const a = t.arena.allocator();
        const gpa = t.heap;
        const kind = s.cols[ci].kind;
        var width: u8 = 1;
        for (s.groups) |g| width = @max(width, g.blocks[ci].width);
        const dest = &t.data[i];
        dest.* = switch (kind) {
            .int => switch (width) {
                1 => .{ .ints8 = try a.alloc(i8, s.rows) },
                2 => .{ .ints16 = try a.alloc(i16, s.rows) },
                4 => .{ .ints32 = try a.alloc(i32, s.rows) },
                else => .{ .ints = try a.alloc(i64, s.rows) },
            },
            .float => .{ .floats = try a.alloc(f64, s.rows) },
            .str => .{ .strs = .{ .offsets = &.{}, .bytes = &.{}, .dict_ids = try a.alloc(u32, s.rows) } },
        };
        var dict = c.DictLoad{ .gpa = gpa, .offs = &.{}, .ids = &.{}, .bytes = &.{} };
        defer dict.deinit();
        errdefer gpa.free(dict.bytes);
        defer gpa.free(dict.offs);
        var scratch: std.ArrayList(u8) = .empty;
        defer scratch.deinit(gpa);
        var pos: usize = 0;
        for (s.groups) |g| {
            const b = g.blocks[ci];
            try scratch.resize(gpa, b.raw);
            try c.zstdDecompressInto(scratch.items, b.data);
            var r = Reader{ .rest = scratch.items };
            if (b.mask) {
                if (t.valid[i] == null) {
                    t.valid[i] = try a.alloc(u8, (s.rows + 7) / 8);
                    @memset(t.valid[i].?, 255);
                }
                const mask = try r.take((g.rows + 7) / 8);
                for (0..g.rows) |j| if (mask[j / 8] & (@as(u8, 1) << @intCast(j % 8)) == 0) {
                    const row = pos + j;
                    t.valid[i].?[row / 8] &= ~(@as(u8, 1) << @intCast(row % 8));
                };
            }
            switch (dest.*) {
                .strs => |sd| try decodeStrings(&dict, @constCast(sd.dict_ids[pos..][0..g.rows]), &r, b.width),
                inline else => |arr| {
                    const out = arr[pos..][0..g.rows];
                    if (b.width == width or kind == .float) {
                        const raw = std.mem.sliceAsBytes(out);
                        @memcpy(raw, try r.take(raw.len));
                    } else if (comptime @TypeOf(arr[0]) != f64) {
                        for (out) |*v| v.* = @intCast(switch (b.width) {
                            1 => @as(i32, try r.read(i8)),
                            2 => @as(i32, try r.read(i16)),
                            4 => try r.read(i32),
                            else => return error.BadSnapshot,
                        });
                    }
                },
            }
            if (r.rest.len != 0) return error.BadSnapshot;
            pos += g.rows;
        }
        if (kind == .str) {
            const sd = &dest.strs;
            sd.offsets = try a.alloc(u32, dict.ndv + 1);
            if (dict.ndv == 0) sd.offsets[0] = 0 else @memcpy(sd.offsets, dict.offs[0 .. dict.ndv + 1]);
            sd.bytes = dict.bytes[0..dict.used];
            sd.bytes_cap = dict.bytes.len;
            sd.bytes_owner = gpa;
        }
    }
};

fn decodeStrings(dict: *c.DictLoad, ids: []u32, r: *Reader, width: u8) !void {
    const n: usize = try r.read(u32);
    if (n == 0 or n > ids.len) return error.BadSnapshot;
    const offsets = try r.take((n + 1) * 4);
    const map = try dict.gpa.alloc(u32, n);
    defer dict.gpa.free(map);
    var start: usize = 0;
    for (map, 1..) |*id, k| {
        const end = std.mem.readInt(u32, offsets[k * 4 ..][0..4], .little);
        if (end < start or dict.used + (end - start) > std.math.maxInt(u32)) return error.BadSnapshot;
        id.* = try dict.intern(try r.take(end - start));
        start = end;
    }
    for (ids) |*id| {
        const local: u32 = switch (width) {
            1 => try r.read(u8),
            2 => try r.read(u16),
            4 => try r.read(u32),
            else => return error.BadSnapshot,
        };
        if (local >= n) return error.BadSnapshot;
        id.* = map[local];
    }
}
