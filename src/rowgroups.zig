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
const Group = struct { rows: usize, blocks: []Block, pick: ?[]const u32 = null };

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
        const mb = if (std.c.getenv("ZHDB_RG_CACHE_MB")) |v| try std.fmt.parseInt(u32, std.mem.span(v), 10) else 512;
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
        var count_only = false;
        if (simple and s.rows > 0) {
            if (try Plan.init(a, s, sel)) |plan| {
                s = try plan.execute(s, a, engine.gpa);
                count_only = plan.count_only;
                if (count_only) sel.where = null;
            }
        }
        var selected: std.ArrayList(usize) = .empty;
        for (s.cols, 0..) |col, i| {
            if (count_only) break;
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
            const n = if (g.pick) |pick| pick.len else g.rows;
            if (kind != .str and g.pick == null and !b.mask and b.width == width) {
                if (b.raw != n * width) return error.BadSnapshot;
                switch (dest.*) {
                    .strs => unreachable,
                    inline else => |arr| try c.zstdDecompressInto(std.mem.sliceAsBytes(arr[pos..][0..n]), b.data),
                }
                pos += n;
                continue;
            }
            const page = try Page.open(g, ci, kind, gpa, &scratch);
            if (b.mask) {
                if (t.valid[i] == null) {
                    t.valid[i] = try a.alloc(u8, (s.rows + 7) / 8);
                    @memset(t.valid[i].?, 255);
                }
                for (0..n) |j| {
                    const row = if (g.pick) |pick| pick[j] else j;
                    if (!page.valid(row)) t.valid[i].?[(pos + j) / 8] &= ~(@as(u8, 1) << @intCast((pos + j) % 8));
                }
            }
            switch (dest.*) {
                .strs => |sd| {
                    const ids = @constCast(sd.dict_ids[pos..][0..n]);
                    const map = try gpa.alloc(u32, page.ndv);
                    defer gpa.free(map);
                    @memset(map, std.math.maxInt(u32));
                    for (ids, 0..) |*id, j| {
                        const row = if (g.pick) |pick| pick[j] else j;
                        const local = try page.id(row);
                        if (map[local] == std.math.maxInt(u32)) {
                            const str = try page.string(local);
                            if (dict.used + str.len > std.math.maxInt(u32)) return error.DictionaryTooLarge;
                            map[local] = try dict.intern(str);
                        }
                        id.* = map[local];
                    }
                },
                .floats => |arr| for (arr[pos..][0..n], 0..) |*v, j| {
                    const row = if (g.pick) |pick| pick[j] else j;
                    v.* = @bitCast(page.integer(row));
                },
                inline else => |arr| for (arr[pos..][0..n], 0..) |*v, j| {
                    const row = if (g.pick) |pick| pick[j] else j;
                    v.* = @intCast(page.integer(row));
                },
            }
            pos += n;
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

// Views into a worker's scratch space. Dictionary values never escape the page.
const Page = struct {
    mask: []const u8,
    values: []const u8,
    width: usize,
    ndv: usize = 0,
    offsets: []const u8 = &.{},
    bytes: []const u8 = &.{},

    fn open(g: Group, ci: usize, kind: c.Kind, a: Alloc, scratch: *std.ArrayList(u8)) !Page {
        const b = g.blocks[ci];
        try scratch.resize(a, b.raw);
        try c.zstdDecompressInto(scratch.items, b.data);
        var r = Reader{ .rest = scratch.items };
        const mask = try r.take(if (b.mask) (g.rows + 7) / 8 else 0);
        var p = Page{ .mask = mask, .width = b.width, .values = undefined };
        if (kind == .str) {
            p.ndv = try r.read(u32);
            if (p.ndv == 0 or p.ndv > g.rows) return error.BadSnapshot;
            p.offsets = try r.take(4 * (p.ndv + 1));
            p.bytes = try r.take(p.offset(p.ndv));
        }
        if (r.rest.len != b.width * g.rows) return error.BadSnapshot;
        p.values = r.rest;
        return p;
    }
    fn valid(p: Page, row: usize) bool {
        return p.mask.len == 0 or p.mask[row / 8] & (@as(u8, 1) << @intCast(row % 8)) != 0;
    }
    fn integer(p: Page, row: usize) i64 {
        const v = p.values[row * p.width ..];
        return switch (p.width) {
            1 => @as(i8, @bitCast(v[0])),
            2 => std.mem.readInt(i16, v[0..2], .little),
            4 => std.mem.readInt(i32, v[0..4], .little),
            8 => std.mem.readInt(i64, v[0..8], .little),
            else => unreachable,
        };
    }
    fn id(p: Page, row: usize) !u32 {
        const v = p.values[row * p.width ..];
        const k: u32 = switch (p.width) {
            1 => v[0],
            2 => std.mem.readInt(u16, v[0..2], .little),
            4 => std.mem.readInt(u32, v[0..4], .little),
            else => unreachable,
        };
        if (k >= p.ndv) return error.BadSnapshot;
        return k;
    }
    fn offset(p: Page, i: usize) usize {
        return std.mem.readInt(u32, p.offsets[i * 4 ..][0..4], .little);
    }
    fn string(p: Page, i: usize) ![]const u8 {
        const lo = p.offset(i);
        const hi = p.offset(i + 1);
        if (hi < lo or hi > p.bytes.len) return error.BadSnapshot;
        return p.bytes[lo..hi];
    }
};

const Predicate = struct {
    ci: usize,
    predicate: union(enum) { int: i64, contains: []const u8 },
    fn parse(s: Source, e: *sql.Expr) ?Predicate {
        if (e.* == .binary) {
            const b = e.binary;
            if (b.op != .eq or b.lhs.* != .column or b.rhs.* != .int) return null;
            for (s.cols, 0..) |col, i| if (col.kind == .int and std.ascii.eqlIgnoreCase(col.name, b.lhs.column))
                return .{ .ci = i, .predicate = .{ .int = b.rhs.int } };
        }
        if (e.* == .like) {
            const l = e.like;
            if (l.negated or l.similar or l.ci or l.escape != '\\' or l.pattern.* != .string or l.operand.* != .column) return null;
            const pat = l.pattern.string;
            if (pat.len < 3 or pat[0] != '%' or pat[pat.len - 1] != '%') return null;
            const needle = pat[1 .. pat.len - 1];
            if (std.mem.indexOfAny(u8, needle, "%_\\") != null) return null;
            for (s.cols, 0..) |col, i| if (col.kind == .str and std.ascii.eqlIgnoreCase(col.name, l.operand.column))
                return .{ .ci = i, .predicate = .{ .contains = needle } };
        }
        return null;
    }
};

const Hit = struct {
    group: usize,
    row: u32,
    key: i64,
    fn less(desc: bool, x: Hit, y: Hit) bool {
        if (x.key != y.key) return if (desc) x.key > y.key else x.key < y.key;
        return x.group < y.group or (x.group == y.group and x.row < y.row);
    }
};
const Part = struct { rows: []u32 = &.{}, hits: []Hit = &.{}, count: usize = 0 };
const Plan = struct {
    filters: std.ArrayList(Predicate) = .empty,
    count_only: bool = false,
    order: ?usize = null,
    desc: bool = false,
    k: usize = 0,

    fn collect(p: *Plan, a: Alloc, s: Source, e: *sql.Expr) !bool {
        if (e.* == .binary and e.binary.op == .and_op) {
            const left = try p.collect(a, s, e.binary.lhs);
            const right = try p.collect(a, s, e.binary.rhs);
            return left and right;
        }
        const pred = Predicate.parse(s, e) orelse return false;
        try p.filters.append(a, pred);
        return true;
    }
    fn init(a: Alloc, s: Source, sel: *sql.Select) !?Plan {
        var p = Plan{};
        const exact = if (sel.where) |w| try p.collect(a, s, w) else true;
        if (exact and sel.items.len == 1 and sel.group_by.len == 0 and !sel.grouping_sets and sel.having == null) {
            const item = sel.items[0].expr.*;
            if (item == .call and item.call.star and std.ascii.eqlIgnoreCase(item.call.name, "count") and sel.order_by.len == 0) p.count_only = true;
            if (item == .star and !sel.distinct and !sel.with_ties and sel.offset == null and sel.limit != null and sel.limit.?.* == .int and sel.limit.?.int > 0 and sel.limit.?.int <= 1024) {
                if (sel.order_by.len == 1 and sel.order_by[0].expr.* == .column) {
                    const o = sel.order_by[0];
                    for (s.cols, 0..) |col, i| if (col.kind == .int and std.ascii.eqlIgnoreCase(col.name, o.expr.column)) {
                        for (s.groups) |g| if (g.blocks[i].mask) return null;
                        p.order = i;
                        p.desc = o.desc;
                        break;
                    };
                }
                if (p.order != null or sel.order_by.len == 0) p.k = @intCast(sel.limit.?.int);
            }
        }
        return if (p.filters.items.len != 0 or p.k > 0) p else null;
    }

    fn execute(p: Plan, s: Source, a: Alloc, gpa: Alloc) !Source {
        const parts = try a.alloc(Part, s.groups.len);
        @memset(parts, .{});
        var group_count = s.groups.len;
        if (p.k > 0 and p.order == null and p.filters.items.len == 0) {
            var total: usize = 0;
            for (s.groups, 0..) |g, i| {
                total += g.rows;
                if (total >= p.k) {
                    group_count = i + 1;
                    break;
                }
            }
        }
        const work = Work{ .plan = p, .groups = s.groups, .parts = parts, .gpa = gpa };
        defer for (parts) |part| {
            gpa.free(part.rows);
            gpa.free(part.hits);
        };
        try c.Table.parallelFor(s.rows, group_count, work, Work.run);
        if (p.order != null) {
            var best: std.ArrayList(Hit) = .empty;
            for (parts) |part| try best.appendSlice(a, part.hits);
            std.mem.sort(Hit, best.items, p.desc, Hit.less);
            for (parts) |*part| part.count = 0;
            for (best.items[0..@min(p.k, best.items.len)]) |hit| {
                const part = &parts[hit.group];
                part.rows[part.count] = hit.row;
                part.count += 1;
            }
        }
        var result = s;
        result.cache = null;
        result.rows = 0;
        var kept: std.ArrayList(Group) = .empty;
        for (parts, s.groups) |part, g| {
            const take = if (p.k == 0) part.count else @min(part.count, p.k - result.rows);
            if (take == 0) continue;
            if (!p.count_only) {
                var group = g;
                group.pick = try a.dupe(u32, part.rows[0..take]);
                try kept.append(a, group);
            }
            result.rows += take;
        }
        result.groups = kept.items;
        return result;
    }

    const Work = struct {
        plan: Plan,
        groups: []Group,
        parts: []Part,
        gpa: Alloc,
        fn run(w: @This(), gi: usize) anyerror!void {
            const g = w.groups[gi];
            const p = w.plan;
            const out = &w.parts[gi];
            var scratch: std.ArrayList(u8) = .empty;
            defer scratch.deinit(w.gpa);
            const rows = try w.gpa.alloc(u32, g.rows);
            defer w.gpa.free(rows);
            var n = g.rows;
            for (rows, 0..) |*v, i| v.* = @intCast(i);
            for (p.filters.items) |pred| {
                const page = try Page.open(g, pred.ci, if (pred.predicate == .int) .int else .str, w.gpa, &scratch);
                const matches = try w.gpa.alloc(bool, page.ndv);
                defer w.gpa.free(matches);
                if (pred.predicate == .contains) for (matches, 0..) |*m, i| {
                    m.* = std.mem.indexOf(u8, try page.string(i), pred.predicate.contains) != null;
                };
                var next: usize = 0;
                for (rows[0..n]) |row| {
                    if (!page.valid(row)) continue;
                    const ok = switch (pred.predicate) {
                        .int => |v| page.integer(row) == v,
                        .contains => matches[try page.id(row)],
                    };
                    if (ok) {
                        rows[next] = row;
                        next += 1;
                    }
                }
                n = next;
                if (n == 0) return;
            }
            out.count = n;
            if (p.count_only) return;
            const take = if (p.k == 0) n else @min(n, p.k);
            out.rows = try w.gpa.dupe(u32, rows[0..take]);
            if (p.order) |ci| {
                const page = try Page.open(g, ci, .int, w.gpa, &scratch);
                // Keep the best K plus at most K challengers. Rows arrive in
                // input order, so a tie never displaces an earlier winner.
                const hits = try w.gpa.alloc(Hit, take * 2);
                defer w.gpa.free(hits);
                var used: usize = 0;
                for (rows[0..n]) |row| {
                    const h = Hit{ .row = row, .group = gi, .key = page.integer(row) };
                    if (used >= take and !Hit.less(p.desc, h, hits[take - 1])) continue;
                    hits[used] = h;
                    used += 1;
                    if (used == take or used == hits.len) {
                        std.mem.sort(Hit, hits[0..used], p.desc, Hit.less);
                        used = take;
                    }
                }
                std.mem.sort(Hit, hits[0..used], p.desc, Hit.less);
                out.hits = try w.gpa.dupe(Hit, hits[0..take]);
            }
        }
    };
};
