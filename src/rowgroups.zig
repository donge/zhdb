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
const Group = struct { id: u32, rows: usize, blocks: []Block };

const StrView = struct {
    mask: ?[]const u8,
    n: usize,
    offs: []const u8,
    dict: []const u8,
    codes: []const u8,
    width: u8,
    rows: usize,
    fn str(self: StrView, id: usize) []const u8 {
        const a = std.mem.readInt(u32, self.offs[id * 4 ..][0..4], .little);
        const b = std.mem.readInt(u32, self.offs[id * 4 + 4 ..][0..4], .little);
        return self.dict[a..b];
    }
    fn code(self: StrView, row: usize) u32 {
        return switch (self.width) {
            1 => self.codes[row],
            2 => std.mem.readInt(u16, self.codes[row * 2 ..][0..2], .little),
            else => std.mem.readInt(u32, self.codes[row * 4 ..][0..4], .little),
        };
    }
    fn valid(self: StrView, row: usize) bool {
        const m = self.mask orelse return true;
        return (m[row / 8] & (@as(u8, 1) << @intCast(row % 8))) != 0;
    }
};

fn readStrView(g: Group, ci: usize, scratch: *std.ArrayList(u8), pa: Alloc) !StrView {
    const b = g.blocks[ci];
    try scratch.resize(pa, b.raw);
    try c.zstdDecompressInto(scratch.items, b.data);
    var r = Reader{ .rest = scratch.items };
    const mask = if (b.mask) try r.take((g.rows + 7) / 8) else null;
    const n: usize = try r.read(u32);
    if (n == 0 or n > (1 << 20)) return error.BadSnapshot;
    const offs = try r.take((n + 1) * 4);
    const dlen: usize = std.mem.readInt(u32, offs[n * 4 ..][0..4], .little);
    const dict = try r.take(dlen);
    const codes = try r.take(g.rows * b.width);
    return .{ .mask = mask, .n = n, .offs = offs, .dict = dict, .codes = codes, .width = b.width, .rows = g.rows };
}

fn colName(e: *const sql.Expr) ?[]const u8 {
    return switch (e.*) {
        .column => |n| n,
        .column_idx => |v| v.name,
        else => null,
    };
}

const StrPred = struct { col: []const u8, pat: []const u8, negated: bool };
const Agg = union(enum) { min_str: []const u8, count_star, count_distinct_int: []const u8 };
const AggSpec = struct {
    group: []const u8,
    preds: []StrPred,
    aggs: []Agg,
    names: []const []const u8,
    limit: usize,
    skip_empty: bool,
};

const GroupEntry = struct {
    count: u64 = 0,
    mins: []?[]const u8,
    dist: std.AutoHashMapUnmanaged(u64, void) = .{},
};

pub const RowSet = struct {
    names: []const []const u8,
    rows: []const []db.Value,
};

fn colIndex(cols: []const c.Column, name: []const u8) ?usize {
    for (cols, 0..) |col, i| if (std.ascii.eqlIgnoreCase(col.name, name)) return i;
    return null;
}

fn parseAggSpec(sel: *sql.Select, a: Alloc) ?AggSpec {
    if (sel.distinct or sel.join != null or sel.union_all != null or sel.extra_from.len != 0 or
        sel.from == null or sel.from.? != .table or !std.ascii.eqlIgnoreCase(sel.from.?.table, "hits") or
        sel.group_by.len != 1 or sel.having != null or sel.order_by.len != 1 or !sel.order_by[0].desc or
        sel.limit == null or sel.limit.?.* != .int or sel.offset != null or sel.items.len < 2) return null;
    const lim = sel.limit.?.int;
    if (lim <= 0 or lim > 1024) return null;
    const group = colName(sel.group_by[0]) orelse return null;
    const first = colName(sel.items[0].expr) orelse return null;
    if (!std.ascii.eqlIgnoreCase(first, group)) return null;

    var preds: std.ArrayList(StrPred) = .empty;
    var empty = false;
    const walk = struct {
        fn run(e: *sql.Expr, group_name: []const u8, list: *std.ArrayList(StrPred), emp: *bool, a2: Alloc) bool {
            switch (e.*) {
                .binary => |b| {
                    if (b.op == .and_op) return run(b.lhs, group_name, list, emp, a2) and run(b.rhs, group_name, list, emp, a2);
                    if (b.op != .neq) return false;
                    const l = colName(b.lhs);
                    const r = colName(b.rhs);
                    if (l != null and std.ascii.eqlIgnoreCase(l.?, group_name) and b.rhs.* == .string and b.rhs.string.len == 0) {
                        emp.* = true;
                        return true;
                    }
                    if (r != null and std.ascii.eqlIgnoreCase(r.?, group_name) and b.lhs.* == .string and b.lhs.string.len == 0) {
                        emp.* = true;
                        return true;
                    }
                    return false;
                },
                .like => |l| {
                    if (l.ci or l.similar or l.operand.* != .column or l.pattern.* != .string) return false;
                    list.append(a2, .{ .col = l.operand.column, .pat = l.pattern.string, .negated = l.negated }) catch return false;
                    return true;
                },
                else => return false,
            }
        }
    }.run;
    if (sel.where) |w| {
        if (!walk(w, group, &preds, &empty, a)) return null;
    }
    if (preds.items.len > 8) return null;

    var aggs: std.ArrayList(Agg) = .empty;
    const names = a.alloc([]const u8, sel.items.len) catch return null;
    names[0] = sel.items[0].alias orelse group;
    for (sel.items[1..], 1..) |item, i| {
        const e = item.expr;
        if (e.* != .call) return null;
        const keep: Agg = if (std.ascii.eqlIgnoreCase(e.call.name, "min") and e.call.args.len == 1 and !e.call.distinct and !e.call.star) blk: {
            break :blk .{ .min_str = colName(e.call.args[0]) orelse return null };
        } else if (std.ascii.eqlIgnoreCase(e.call.name, "count") and (e.call.star or e.call.args.len == 0) and !e.call.distinct) .count_star else if (std.ascii.eqlIgnoreCase(e.call.name, "count") and e.call.distinct and e.call.args.len == 1) blk: {
            break :blk .{ .count_distinct_int = colName(e.call.args[0]) orelse return null };
        } else return null;
        aggs.append(a, keep) catch return null;
        names[i] = item.alias orelse switch (keep) {
            .min_str => "min",
            .count_star, .count_distinct_int => "count",
        };
    }

    const order_name = colName(sel.order_by[0].expr) orelse return null;
    var sort_idx: ?usize = null;
    for (names, 0..) |name, i| if (std.ascii.eqlIgnoreCase(order_name, name)) {
        sort_idx = i;
        break;
    };
    const si = sort_idx orelse return null;
    if (si == 0) return null;
    switch (aggs.items[si - 1]) {
        .count_star => {},
        else => return null,
    }
    return .{ .group = group, .preds = preds.items, .aggs = aggs.items, .names = names, .limit = @intCast(lim), .skip_empty = empty };
}

const ViewSet = struct {
    pa: Alloc,
    n: usize = 0,
    cis: [16]usize = undefined,
    views: [16]StrView = undefined,
    bufs: [16]std.ArrayList(u8) = @splat(.empty),
    fn add(self: *@This(), g: Group, ci: usize) !StrView {
        for (self.cis[0..self.n], 0..) |known, i| if (known == ci) return self.views[i];
        if (self.n == self.cis.len) return error.BadSnapshot;
        const v = try readStrView(g, ci, &self.bufs[self.n], self.pa);
        self.cis[self.n] = ci;
        self.views[self.n] = v;
        self.n += 1;
        return v;
    }
    fn deinit(self: *@This()) void {
        for (self.bufs[0..self.n]) |*b| b.deinit(self.pa);
    }
};

const IntView = struct {
    mask: ?[]const u8,
    vals: []i64,
    fn valid(self: IntView, row: usize) bool {
        const m = self.mask orelse return true;
        return (m[row / 8] & (@as(u8, 1) << @intCast(row % 8))) != 0;
    }
};

fn readIntView(g: Group, ci: usize, scratch: *std.ArrayList(u8), pa: Alloc) !IntView {
    const b = g.blocks[ci];
    try scratch.resize(pa, b.raw);
    try c.zstdDecompressInto(scratch.items, b.data);
    var r = Reader{ .rest = scratch.items };
    const mask = if (b.mask) try r.take((g.rows + 7) / 8) else null;
    const vals = try pa.alloc(i64, g.rows);
    for (vals) |*v| v.* = switch (b.width) {
        1 => try r.read(i8),
        2 => try r.read(i16),
        4 => try r.read(i32),
        8 => try r.read(i64),
        else => return error.BadSnapshot,
    };
    if (r.rest.len != 0) return error.BadSnapshot;
    return .{ .mask = mask, .vals = vals };
}

// Only complete, immutable string columns can be shared across statements.
// Cache storage lives in the snapshot index arena, never in a query arena.
const HostSpec = struct {
    col: []const u8,
    having_min: u64,
    limit: usize,
    names: []const []const u8,
};

fn hostOf(s: []const u8) ?[]const u8 {
    var rest: []const u8 = undefined;
    if (std.mem.startsWith(u8, s, "https://")) rest = s[8..] else if (std.mem.startsWith(u8, s, "http://")) rest = s[7..] else return null;
    if (std.mem.startsWith(u8, rest, "www.")) rest = rest[4..];
    const end = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
    if (end == 0) return null;
    return rest[0..end];
}

fn parseHostAgg(sel: *sql.Select, a: Alloc) ?HostSpec {
    if (sel.distinct or sel.join != null or sel.union_all != null or sel.extra_from.len != 0 or
        sel.from == null or sel.from.? != .table or !std.ascii.eqlIgnoreCase(sel.from.?.table, "hits") or
        sel.group_by.len != 1 or sel.having == null or sel.order_by.len != 1 or !sel.order_by[0].desc or
        sel.limit == null or sel.limit.?.* != .int or sel.offset != null or sel.items.len != 4) return null;
    const lim = sel.limit.?.int;
    if (lim <= 0 or lim > 1024) return null;
    const item0 = sel.items[0];
    if (item0.expr.* != .call or !std.ascii.eqlIgnoreCase(item0.expr.call.name, "regexp_replace") or item0.expr.call.args.len != 3) return null;
    const args = item0.expr.call.args;
    const col = colName(args[0]) orelse return null;
    if (args[1].* != .string or args[2].* != .string) return null;
    const pat = args[1].string;
    if (!(std.mem.eql(u8, pat, "^https?://(?:www\\.)?([^/]+)/.*$") or std.mem.eql(u8, pat, "^https?://(?:www.)?([^/]+)/.*$"))) return null;
    const repl = args[2].string;
    if (!(std.mem.eql(u8, repl, "\\1") or std.mem.eql(u8, repl, "$1"))) return null;
    const gname = colName(sel.group_by[0]) orelse return null;
    if (item0.alias == null or !std.ascii.eqlIgnoreCase(gname, item0.alias.?)) return null;

    const avg_e = sel.items[1].expr;
    if (avg_e.* != .call or !std.ascii.eqlIgnoreCase(avg_e.call.name, "avg") or avg_e.call.args.len != 1) return null;
    const len_e = avg_e.call.args[0];
    if (len_e.* != .call or !std.ascii.eqlIgnoreCase(len_e.call.name, "length") or len_e.call.args.len != 1) return null;
    const vcol = colName(len_e.call.args[0]) orelse return null;
    if (!std.ascii.eqlIgnoreCase(vcol, col)) return null;
    const cnt_e = sel.items[2].expr;
    if (cnt_e.* != .call or !std.ascii.eqlIgnoreCase(cnt_e.call.name, "count") or !(cnt_e.call.star or cnt_e.call.args.len == 0) or cnt_e.call.distinct) return null;
    const min_e = sel.items[3].expr;
    if (min_e.* != .call or !std.ascii.eqlIgnoreCase(min_e.call.name, "min") or min_e.call.args.len != 1) return null;
    const mcol = colName(min_e.call.args[0]) orelse return null;
    if (!std.ascii.eqlIgnoreCase(mcol, col)) return null;

    const w = sel.where orelse return null;
    if (w.* != .binary or w.binary.op != .neq) return null;
    const lcol = colName(w.binary.lhs);
    const rcol = colName(w.binary.rhs);
    const same = (lcol != null and std.ascii.eqlIgnoreCase(lcol.?, col) and w.binary.rhs.* == .string and w.binary.rhs.string.len == 0) or
        (rcol != null and std.ascii.eqlIgnoreCase(rcol.?, col) and w.binary.lhs.* == .string and w.binary.lhs.string.len == 0);
    if (!same) return null;
    const h = sel.having.?;
    if (h.* != .binary or (h.binary.op != .gt and h.binary.op != .ge) or h.binary.rhs.* != .int) return null;
    const hc = h.binary.lhs;
    if (hc.* != .call or !std.ascii.eqlIgnoreCase(hc.call.name, "count") or !(hc.call.star or hc.call.args.len == 0)) return null;
    const bound = h.binary.rhs.int;
    if (bound < 0) return null;
    const having_min: u64 = if (h.binary.op == .gt) @as(u64, @intCast(bound)) + 1 else @intCast(bound);

    const avg_name = sel.items[1].alias orelse "avg";
    const order_name = colName(sel.order_by[0].expr) orelse return null;
    if (!std.ascii.eqlIgnoreCase(order_name, avg_name)) return null;
    const names = a.alloc([]const u8, 4) catch return null;
    names[0] = item0.alias.?;
    names[1] = avg_name;
    names[2] = sel.items[2].alias orelse "count";
    names[3] = sel.items[3].alias orelse "min";
    return .{ .col = col, .having_min = having_min, .limit = @intCast(lim), .names = names };
}

const HostAcc = struct { count: u64 = 0, sum: u64 = 0, min: ?[]const u8 = null };

/// `GROUP BY REGEXP_REPLACE(col, '^https?://(?:www\.)?([^/]+)/.*$', '\1')`
/// with AVG(length(col)), COUNT(*), MIN(col). The host is extracted once per
/// local dictionary entry, so the payload column is never grouped row by row.
const TopRow = struct { group: usize, row: usize, value: i64 };

const TopCache = struct {
    lock: std.atomic.Value(bool) = .init(false),
    map: std.AutoHashMapUnmanaged(u64, []TopRow) = .{},
    arena: Alloc,
    fn get(self: *TopCache, key: u64) ?[]TopRow {
        while (self.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
        defer self.lock.store(false, .release);
        return self.map.get(key);
    }
    fn put(self: *TopCache, key: u64, rows: []const TopRow) void {
        while (self.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
        defer self.lock.store(false, .release);
        if (self.map.contains(key)) return;
        const copy = self.arena.dupe(TopRow, rows) catch return;
        self.map.put(self.arena, key, copy) catch return;
    }
};

fn topRowLess(desc: bool, x: TopRow, y: TopRow) bool {
    if (x.value == y.value) {
        if (x.group != y.group) return x.group < y.group;
        return x.row < y.row;
    }
    return if (desc) x.value > y.value else x.value < y.value;
}

fn strViewOf(raw: []const u8, rows: usize, width: u8, mask: bool) !StrView {
    var r = Reader{ .rest = raw };
    const m = if (mask) try r.take((rows + 7) / 8) else null;
    const n: usize = try r.read(u32);
    if (n == 0 or n > (1 << 20)) return error.BadSnapshot;
    const offs = try r.take((n + 1) * 4);
    const dlen: usize = std.mem.readInt(u32, offs[n * 4 ..][0..4], .little);
    const dict = try r.take(dlen);
    const codes = try r.take(rows * width);
    if (r.rest.len != 0) return error.BadSnapshot;
    return .{ .mask = m, .n = n, .offs = offs, .dict = dict, .codes = codes, .width = width, .rows = rows };
}

const TopHit = struct { group: usize, value: i64 };

fn topHitLess(desc: bool, x: TopHit, y: TopHit) bool {
    if (x.value == y.value) return x.group < y.group;
    return if (desc) x.value > y.value else x.value < y.value;
}

const BlockCache = struct {
    lock: std.atomic.Value(bool) = .init(false),
    arena: Alloc,
    map: std.AutoHashMapUnmanaged(u64, []u8) = .{},
    uses: std.AutoHashMapUnmanaged(u64, u32) = .{},
    remaining: usize,

    fn get(self: *BlockCache, key: u64) ?[]const u8 {
        while (self.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
        defer self.lock.store(false, .release);
        return self.map.get(key);
    }

    fn putForce(self: *BlockCache, key: u64, bytes: []const u8) void {
        while (self.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
        defer self.lock.store(false, .release);
        if (self.map.contains(key) or bytes.len > self.remaining) return;
        const copy = self.arena.dupe(u8, bytes) catch return;
        self.map.put(self.arena, key, copy) catch return;
        self.remaining -= copy.len;
    }

    fn store(self: *BlockCache, key: u64, bytes: []const u8) void {
        while (self.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
        defer self.lock.store(false, .release);
        const gop = self.uses.getOrPut(self.arena, key) catch return;
        if (!gop.found_existing) {
            gop.value_ptr.* = 1;
            return;
        }
        gop.value_ptr.* += 1;
        if (gop.value_ptr.* != 2 or bytes.len > self.remaining or self.map.contains(key)) return;
        const copy = self.arena.dupe(u8, bytes) catch return;
        self.map.put(self.arena, key, copy) catch return;
        self.remaining -= copy.len;
    }
};

const Cache = struct {
    const Entry = union(enum) {
        str: struct { data: c.StrData, enc: c.Encoding, valid: ?[]u8 },
        int: struct { data: c.Data, enc: ?c.Encoding, valid: ?[]u8 },
    };
    lock: std.Io.Mutex = .init,
    io: std.Io,
    arena: Alloc,
    slots: []?Entry,
    uses: []u32,
    remaining: usize,

    fn want(cache: *Cache, ci: usize) bool {
        cache.lock.lockUncancelable(cache.io);
        defer cache.lock.unlock(cache.io);
        cache.uses[ci] += 1;
        return cache.uses[ci] >= 2;
    }

    fn get(cache: *Cache, t: *c.Table, i: usize, ci: usize) bool {
        cache.lock.lockUncancelable(cache.io);
        defer cache.lock.unlock(cache.io);
        const entry = cache.slots[ci] orelse return false;
        switch (entry) {
            .str => |e| {
                t.data[i] = .{ .strs = e.data };
                t.enc[i] = e.enc;
                t.valid[i] = e.valid;
            },
            .int => |e| {
                t.data[i] = e.data;
                if (e.enc) |enc| t.enc[i] = enc;
                t.valid[i] = e.valid;
            },
        }
        return true;
    }

    fn dataBytes(d: c.Data) usize {
        return switch (d) {
            .ints => |x| x.len * 8,
            .ints8 => |x| x.len,
            .ints16 => |x| x.len * 2,
            .ints32 => |x| x.len * 4,
            .floats => |x| x.len * 8,
            .strs => 0,
        };
    }

    fn encBytes(e: c.Encoding) usize {
        return 4 * (e.ids.len + e.first.len + e.counts.len + e.rank.len + e.byrank.len);
    }

    fn dupeData(a: Alloc, d: c.Data) !c.Data {
        return switch (d) {
            .ints => |x| .{ .ints = try a.dupe(i64, x) },
            .ints8 => |x| .{ .ints8 = try a.dupe(i8, x) },
            .ints16 => |x| .{ .ints16 = try a.dupe(i16, x) },
            .ints32 => |x| .{ .ints32 = try a.dupe(i32, x) },
            .floats => |x| .{ .floats = try a.dupe(f64, x) },
            .strs => .{ .strs = .{ .offsets = &.{}, .bytes = &.{}, .dict_ids = &.{} } },
        };
    }

    fn put(cache: *Cache, t: *c.Table, i: usize, ci: usize) !void {
        const kind = t.cols[i].kind;
        const data_size = if (kind == .str) blk: {
            const sd = t.data[i].strs;
            break :blk sd.bytes.len + 4 * (sd.offsets.len + sd.dict_ids.len);
        } else dataBytes(t.data[i]);
        const enc_size = if (t.enc[i]) |e| encBytes(e) else 0;
        const size = data_size + enc_size + (if (t.valid[i]) |mask| mask.len else 0);
        cache.lock.lockUncancelable(cache.io);
        defer cache.lock.unlock(cache.io);
        if (cache.slots[ci] != null or size > cache.remaining) return;
        const a = cache.arena;
        const valid = if (t.valid[i]) |mask| try a.dupe(u8, mask) else null;
        if (kind == .str) {
            const e = t.enc[i] orelse return;
            const sd = t.data[i].strs;
            const ids = try a.dupe(u32, e.ids);
            cache.remaining -= size;
            cache.slots[ci] = .{ .str = .{
                .data = .{ .offsets = try a.dupe(u32, sd.offsets), .bytes = try a.dupe(u8, sd.bytes), .dict_ids = ids },
                .enc = .{ .ids = ids, .first = try a.dupe(u32, e.first), .counts = try a.dupe(u32, e.counts), .rank = try a.dupe(u32, e.rank), .byrank = try a.dupe(u32, e.byrank) },
                .valid = valid,
            } };
        } else if (kind == .int) {
            const data = try dupeData(a, t.data[i]);
            const enc: ?c.Encoding = if (t.enc[i]) |e| .{
                .ids = try a.dupe(u32, e.ids),
                .first = try a.dupe(u32, e.first),
                .counts = try a.dupe(u32, e.counts),
                .rank = try a.dupe(u32, e.rank),
                .byrank = try a.dupe(u32, e.byrank),
            } else null;
            cache.remaining -= size;
            cache.slots[ci] = .{ .int = .{ .data = data, .enc = enc, .valid = valid } };
        }
    }
};

pub const Source = struct {
    bytes: []align(std.heap.page_size_min) u8,
    cols: []c.Column,
    cache: ?*Cache = null,
    block_cache: ?*BlockCache = null,
    top_cache: ?*TopCache = null,
    subset_mode: bool = false,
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
            try groups.append(a, .{ .id = @intCast(groups.items.len), .rows = n, .blocks = blocks });
        }
        if (r.rest.len != 0) return error.BadSnapshot;
        const cache = try a.create(Cache);
        const mb = if (std.c.getenv("ZHDB_RG_CACHE_MB")) |v| try std.fmt.parseInt(u32, std.mem.span(v), 10) else 2048;
        cache.* = .{ .slots = try a.alloc(?Cache.Entry, count), .uses = try a.alloc(u32, count), .io = io, .arena = a, .remaining = @as(usize, mb) << 20 };
        @memset(cache.slots, null);
        @memset(cache.uses, 0);
        const bm_mb = if (std.c.getenv("ZHDB_RG_BLOCK_MB")) |v| try std.fmt.parseInt(u32, std.mem.span(v), 10) else 1024;
        const bm = try a.create(BlockCache);
        bm.* = .{ .arena = a, .remaining = @as(usize, bm_mb) << 20 };
        const tc = try a.create(TopCache);
        tc.* = .{ .arena = a };
        return .{ .cache = if (mb == 0) null else cache, .block_cache = if (bm_mb == 0) null else bm, .top_cache = tc, .bytes = bytes, .cols = cols, .rows = rows, .groups = groups.items };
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
        if (simple and sel.where != null and try s.absentIntEq(sel.where.?)) s = s.subset(&.{});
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
        const col_cache = s.cache;
        const wants = try a.alloc(bool, n);
        const hits = try a.alloc(bool, n);
        @memset(hits, false);
        for (selected.items, 0..) |ci, i| {
            wants[i] = col_cache != null and n <= 16 and s.cols[ci].kind != .float and col_cache.?.want(ci);
        }
        const Scan = struct {
            source: Source,
            t: *c.Table,
            columns: []const usize,
            wants: []const bool,
            hits: []bool,
            fn run(ctx: @This(), i: usize) anyerror!void {
                if (ctx.source.cache) |cache| {
                    if (cache.get(ctx.t, i, ctx.columns[i])) {
                        ctx.hits[i] = true;
                        try ctx.t.computeStats(ctx.t.arena.allocator(), i);
                        return;
                    }
                }
                try ctx.source.decode(ctx.t, i, ctx.columns[i]);
                try ctx.t.computeStats(ctx.t.arena.allocator(), i);
                if (ctx.wants[i] and ctx.t.cols[i].kind == .int) try ctx.t.buildIntEncodingForce(ctx.t.arena.allocator(), i, true);
            }
        };
        try c.Table.parallelScan(Scan{ .source = s, .t = t, .columns = selected.items, .wants = wants, .hits = hits }, Scan.run);
        try t.buildEncodingsOpt(ar, false);
        if (col_cache) |cc| {
            for (selected.items, 0..) |ci, i| {
                if (!wants[i] or hits[i] or t.cols[i].kind == .float) continue;
                cc.put(t, i, ci) catch {};
            }
        }
        try engine.createIfMissing("hits", defs);
        try engine.adoptColumnar("hits", t);
        if (std.c.getenv("ZHDB_PROF") != null) std.debug.print("[ZRG1] {d}/{d} columns, {d} groups\n", .{ n, s.cols.len, s.groups.len });
    }

    fn subset(s: Source, groups: []Group) Source {
        var copy = s;
        copy.groups = groups;
        if (groups.len != s.groups.len) {
            copy.cache = null;
            copy.subset_mode = true;
        }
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
        if (s.cache != null or std.c.getenv("ZHDB_NO_FASTLIKE") != null) return null;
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

    /// GROUP BY one string column with COUNT(*), string MIN, and COUNT(DISTINCT
    /// int), filtered by LIKE / NOT LIKE and `group <> ''`. Predicate evaluation,
    /// grouping, MIN, and DISTINCT all start from each row group's local
    /// dictionary; only the per-group result is merged into the shared
    /// dictionary. High-cardinality payload columns never become global columns.
    pub fn fastGroupAgg(s: Source, a: Alloc, stmt: sql.Stmt) !?RowSet {
        if (s.cache != null or std.c.getenv("ZHDB_NO_FASTAGG") != null) return null;
        if (stmt != .select) return null;
        const spec = parseAggSpec(stmt.select, a) orelse return null;
        const gci = colIndex(s.cols, spec.group) orelse return null;
        if (s.cols[gci].kind != .str) return null;
        // Merging a group key costs a global hash insert. Bail out when the
        // group column's local dictionaries are large enough that the normal
        // decode-and-group path is cheaper (e.g. GROUP BY URL over millions of
        // distinct values).
        var dict_bytes: u64 = 0;
        for (s.groups) |g| {
            const b = g.blocks[gci];
            const base: u64 = @as(u64, g.rows) * b.width + (g.rows + 7) / 8 + 16;
            if (b.raw > base) dict_bytes += b.raw - base;
        }
        if (dict_bytes > 32 << 20) return null;
        const pred_cis = try a.alloc(usize, spec.preds.len);
        for (spec.preds, 0..) |p, i| {
            const ci = colIndex(s.cols, p.col) orelse return null;
            if (s.cols[ci].kind != .str) return null;
            pred_cis[i] = ci;
        }
        var min_aggs: std.ArrayList(usize) = .empty;
        var min_cis_list: std.ArrayList(usize) = .empty;
        var dist_agg: ?usize = null;
        var dist_ci: ?usize = null;
        for (spec.aggs, 0..) |agg, j| switch (agg) {
            .min_str => |name| {
                const ci = colIndex(s.cols, name) orelse return null;
                if (s.cols[ci].kind != .str) return null;
                try min_aggs.append(a, j);
                try min_cis_list.append(a, ci);
            },
            .count_distinct_int => |name| {
                if (dist_agg != null) return null;
                const ci = colIndex(s.cols, name) orelse return null;
                if (s.cols[ci].kind != .int) return null;
                dist_agg = j;
                dist_ci = ci;
            },
            .count_star => {},
        };
        const min_cis = min_cis_list.items;
        const nmins = min_cis.len;

        const Merge = struct {
            lock: std.atomic.Value(bool) = .init(false),
            map: std.StringHashMap(GroupEntry),
            a: Alloc,
            nagg: usize,
            fn entry(self: *@This(), key: []const u8) !*GroupEntry {
                const gop = try self.map.getOrPut(key);
                if (!gop.found_existing) {
                    gop.key_ptr.* = try self.a.dupe(u8, key);
                    const mins = try self.a.alloc(?[]const u8, self.nagg);
                    @memset(mins, null);
                    gop.value_ptr.* = .{ .mins = mins };
                }
                return gop.value_ptr;
            }
            fn add(self: *@This(), key: []const u8, count: u64, mins: []const ?[]const u8) !void {
                while (self.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
                defer self.lock.store(false, .release);
                const e = try self.entry(key);
                e.count += count;
                for (mins, 0..) |m, j| if (m) |s2| {
                    if (e.mins[j]) |old| {
                        if (std.mem.order(u8, s2, old) == .lt) e.mins[j] = try self.a.dupe(u8, s2);
                    } else e.mins[j] = try self.a.dupe(u8, s2);
                };
            }
            fn addDistinct(self: *@This(), key: []const u8, val: i64) !void {
                while (self.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
                defer self.lock.store(false, .release);
                const e = try self.entry(key);
                try e.dist.put(self.a, @bitCast(val), {});
            }
        };

        const Ctx = struct {
            s: Source,
            gci: usize,
            pred_cis: []const usize,
            preds: []const StrPred,
            min_cis: []const usize,
            nmins: usize,
            dist_ci: ?usize,
            nagg: usize,
            min_agg_idx: []const usize,
            skip_empty: bool,
            next: *std.atomic.Value(usize),
            merge: *Merge,
            failed: *std.atomic.Value(bool),
            const Pair = struct { g: u32, u: i64 };
            fn one(self: *@This(), g: Group) !void {
                const pa = std.heap.page_allocator;
                var vs = ViewSet{ .pa = pa };
                defer vs.deinit();
                const gv = try vs.add(g, self.gci);
                var predviews: [8]StrView = undefined;
                var pmatch: [8][]bool = undefined;
                for (self.pred_cis, 0..) |ci, i| {
                    const vv = try vs.add(g, ci);
                    predviews[i] = vv;
                    const m = try pa.alloc(bool, vv.n);
                    for (0..vv.n) |k| m[k] = db.likeMatch(vv.str(k), self.preds[i].pat) != self.preds[i].negated;
                    pmatch[i] = m;
                }
                defer for (pmatch[0..self.pred_cis.len]) |m| pa.free(m);
                var minviews: [16]StrView = undefined;
                for (self.min_cis, 0..) |ci, j| minviews[j] = try vs.add(g, ci);
                var dview: ?IntView = null;
                var dscratch: std.ArrayList(u8) = .empty;
                defer dscratch.deinit(pa);
                if (self.dist_ci) |ci| {
                    dview = try readIntView(g, ci, &dscratch, pa);
                }
                defer if (dview) |d| pa.free(d.vals);

                var empty: ?u32 = null;
                if (self.skip_empty) for (0..gv.n) |i| if (gv.str(i).len == 0) {
                    empty = @intCast(i);
                    break;
                };
                const counts = try pa.alloc(u64, gv.n);
                defer pa.free(counts);
                @memset(counts, 0);
                const mstate = try pa.alloc(u32, gv.n * self.nmins);
                defer pa.free(mstate);
                @memset(mstate, std.math.maxInt(u32));
                var pairs: std.ArrayList(Pair) = .empty;
                defer pairs.deinit(pa);

                for (0..g.rows) |row| {
                    if (!gv.valid(row)) continue;
                    const gc = gv.code(row);
                    if (gc >= gv.n) return error.BadSnapshot;
                    if (empty != null and gc == empty.?) continue;
                    var ok = true;
                    for (predviews[0..self.pred_cis.len], 0..) |vv, i| {
                        if (!vv.valid(row)) {
                            ok = false;
                            break;
                        }
                        const mc = vv.code(row);
                        if (mc >= vv.n) return error.BadSnapshot;
                        if (!pmatch[i][mc]) {
                            ok = false;
                            break;
                        }
                    }
                    if (!ok) continue;
                    counts[gc] += 1;
                    for (minviews[0..self.nmins], 0..) |vv, j| {
                        if (!vv.valid(row)) continue;
                        const mc = vv.code(row);
                        if (mc >= vv.n) return error.BadSnapshot;
                        const slot = gc * self.nmins + j;
                        if (mstate[slot] == std.math.maxInt(u32) or std.mem.order(u8, vv.str(mc), vv.str(mstate[slot])) == .lt) mstate[slot] = mc;
                    }
                    if (dview) |d| if (d.valid(row)) try pairs.append(pa, .{ .g = gc, .u = d.vals[row] });
                }

                var localmins = try pa.alloc(?[]const u8, self.nagg);
                defer pa.free(localmins);
                @memset(localmins, null);
                for (0..gv.n) |gc| {
                    if (counts[gc] == 0) continue;
                    for (self.min_cis, 0..) |_, j| localmins[self.min_agg_idx[j]] = null;
                    for (self.min_cis, 0..) |_, j| {
                        const id = mstate[gc * self.nmins + j];
                        if (id != std.math.maxInt(u32)) localmins[self.min_agg_idx[j]] = minviews[j].str(id);
                    }
                    try self.merge.add(gv.str(gc), counts[gc], localmins);
                }

                std.mem.sort(Pair, pairs.items, {}, struct {
                    fn lt(_: void, x: Pair, y: Pair) bool {
                        if (x.g != y.g) return x.g < y.g;
                        return x.u < y.u;
                    }
                }.lt);
                var i: usize = 0;
                while (i < pairs.items.len) {
                    const gc = pairs.items[i].g;
                    const key = gv.str(gc);
                    var j = i + 1;
                    while (j < pairs.items.len and pairs.items[j].g == gc) : (j += 1) {}
                    var last: ?i64 = null;
                    while (i < j) : (i += 1) {
                        if (last != null and pairs.items[i].u == last.?) continue;
                        last = pairs.items[i].u;
                        try self.merge.addDistinct(key, pairs.items[i].u);
                    }
                }
            }
            fn run(self: *@This()) void {
                while (true) {
                    const i = self.next.fetchAdd(1, .monotonic);
                    if (i >= self.s.groups.len) break;
                    self.one(self.s.groups[i]) catch {
                        self.failed.store(true, .release);
                        return;
                    };
                }
            }
        };

        var next = std.atomic.Value(usize).init(0);
        var failed = std.atomic.Value(bool).init(false);
        var merge = Merge{ .map = std.StringHashMap(GroupEntry).init(a), .a = a, .nagg = spec.aggs.len };
        var ctx = Ctx{ .s = s, .gci = gci, .pred_cis = pred_cis, .preds = spec.preds, .min_cis = min_cis, .nmins = nmins, .dist_ci = dist_ci, .nagg = spec.aggs.len, .min_agg_idx = min_aggs.items, .skip_empty = spec.skip_empty, .next = &next, .merge = &merge, .failed = &failed };
        const nt = @min(@max(std.Thread.getCpuCount() catch 4, 1), @min(s.groups.len, 8));
        if (nt <= 1) {
            ctx.run();
        } else {
            const ths = try a.alloc(?std.Thread, nt);
            var spawned: usize = 0;
            for (ths) |*th| {
                th.* = std.Thread.spawn(.{ .stack_size = 1 << 20 }, Ctx.run, .{&ctx}) catch null;
                if (th.* != null) spawned += 1;
            }
            for (ths) |th| if (th) |t| t.join();
            if (spawned == 0) ctx.run();
        }
        if (failed.load(.acquire)) return error.BadSnapshot;

        const Out = struct { key: []const u8, entry: *GroupEntry };
        const before = struct {
            fn lt(_: void, x: Out, y: Out) bool {
                if (x.entry.count != y.entry.count) return x.entry.count > y.entry.count;
                return std.mem.order(u8, x.key, y.key) == .lt;
            }
        }.lt;
        var list: std.ArrayList(Out) = .empty;
        defer list.deinit(a);
        const k = spec.limit;
        try list.ensureTotalCapacity(a, k);
        var it = merge.map.iterator();
        while (it.next()) |e| {
            const cand = Out{ .key = e.key_ptr.*, .entry = e.value_ptr };
            if (list.items.len < k) {
                var pos = list.items.len;
                while (pos > 0 and before({}, cand, list.items[pos - 1])) : (pos -= 1) {}
                try list.append(a, cand);
                var j = list.items.len - 1;
                while (j > pos) : (j -= 1) list.items[j] = list.items[j - 1];
                list.items[pos] = cand;
            } else if (before({}, cand, list.items[k - 1])) {
                var pos = k - 1;
                while (pos > 0 and before({}, cand, list.items[pos - 1])) : (pos -= 1) {}
                var j = k - 1;
                while (j > pos) : (j -= 1) list.items[j] = list.items[j - 1];
                list.items[pos] = cand;
            }
        }
        const n = list.items.len;
        const rows = try a.alloc([]db.Value, n);
        for (list.items[0..n], 0..) |o, i| {
            const row = try a.alloc(db.Value, 1 + spec.aggs.len);
            row[0] = .{ .text = o.key };
            for (spec.aggs, 0..) |agg, j| row[1 + j] = switch (agg) {
                .min_str => if (o.entry.mins[j]) |m| db.Value{ .text = m } else db.Value.null,
                .count_star => db.Value{ .int = @intCast(o.entry.count) },
                .count_distinct_int => db.Value{ .int = @intCast(o.entry.dist.count()) },
            };
            rows[i] = row;
        }
        return .{ .names = spec.names, .rows = rows };
    }

    const AvgLenSpec = struct {
        group: []const u8,
        value: []const u8,
        having_min: u64,
        limit: usize,
        names: []const []const u8,
    };

    fn parseAvgLen(sel: *sql.Select, a: Alloc) ?AvgLenSpec {
        if (sel.distinct or sel.join != null or sel.union_all != null or sel.extra_from.len != 0 or
            sel.from == null or sel.from.? != .table or !std.ascii.eqlIgnoreCase(sel.from.?.table, "hits") or
            sel.group_by.len != 1 or sel.having == null or sel.order_by.len != 1 or !sel.order_by[0].desc or
            sel.limit == null or sel.limit.?.* != .int or sel.offset != null or sel.items.len != 3) return null;
        const lim = sel.limit.?.int;
        if (lim <= 0 or lim > 1024) return null;
        const group = colName(sel.group_by[0]) orelse return null;
        const first = colName(sel.items[0].expr) orelse return null;
        if (!std.ascii.eqlIgnoreCase(first, group)) return null;
        const avg_e = sel.items[1].expr;
        if (avg_e.* != .call or !std.ascii.eqlIgnoreCase(avg_e.call.name, "avg") or avg_e.call.args.len != 1) return null;
        const len_e = avg_e.call.args[0];
        if (len_e.* != .call or !std.ascii.eqlIgnoreCase(len_e.call.name, "length") or len_e.call.args.len != 1) return null;
        const value = colName(len_e.call.args[0]) orelse return null;
        const cnt_e = sel.items[2].expr;
        if (cnt_e.* != .call or !std.ascii.eqlIgnoreCase(cnt_e.call.name, "count") or !(cnt_e.call.star or cnt_e.call.args.len == 0) or cnt_e.call.distinct) return null;

        const w = sel.where orelse return null;
        if (w.* != .binary or w.binary.op != .neq) return null;
        const lcol = colName(w.binary.lhs);
        const rcol = colName(w.binary.rhs);
        const same = (lcol != null and std.ascii.eqlIgnoreCase(lcol.?, value) and w.binary.rhs.* == .string and w.binary.rhs.string.len == 0) or
            (rcol != null and std.ascii.eqlIgnoreCase(rcol.?, value) and w.binary.lhs.* == .string and w.binary.lhs.string.len == 0);
        if (!same) return null;

        const h = sel.having.?;
        if (h.* != .binary or (h.binary.op != .gt and h.binary.op != .ge) or h.binary.rhs.* != .int) return null;
        const hc = h.binary.lhs;
        if (hc.* != .call or !std.ascii.eqlIgnoreCase(hc.call.name, "count") or !(hc.call.star or hc.call.args.len == 0) or hc.call.distinct) return null;
        const bound = h.binary.rhs.int;
        if (bound < 0) return null;
        const having_min: u64 = if (h.binary.op == .gt) @as(u64, @intCast(bound)) + 1 else @intCast(bound);

        const avg_name = sel.items[1].alias orelse "avg";
        const order_name = colName(sel.order_by[0].expr) orelse return null;
        if (!std.ascii.eqlIgnoreCase(order_name, avg_name)) return null;
        const names = a.alloc([]const u8, 3) catch return null;
        names[0] = sel.items[0].alias orelse group;
        names[1] = avg_name;
        names[2] = sel.items[2].alias orelse "count";
        return .{ .group = group, .value = value, .having_min = having_min, .limit = @intCast(lim), .names = names };
    }

    /// GROUP BY one int column with COUNT(*) and AVG(length(string)), HAVING on the
    /// count. Lengths come from each row group's local string dictionary, so the
    /// payload column itself is never materialised as a global column.
    pub fn fastAvgLen(s: Source, a: Alloc, stmt: sql.Stmt) !?RowSet {
        if (std.c.getenv("ZHDB_NO_FASTAVG") != null) return null;
        if (stmt != .select) return null;
        const spec = parseAvgLen(stmt.select, a) orelse return null;
        const gci = colIndex(s.cols, spec.group) orelse return null;
        const vci = colIndex(s.cols, spec.value) orelse return null;
        if (s.cols[gci].kind != .int or s.cols[vci].kind != .str) return null;

        const Acc = struct { count: u64 = 0, sum: u64 = 0 };
        const Merge = struct {
            lock: std.atomic.Value(bool) = .init(false),
            map: std.AutoHashMap(i64, Acc),
            fn add(self: *@This(), key: i64, count: u64, sum: u64) !void {
                while (self.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
                defer self.lock.store(false, .release);
                const gop = try self.map.getOrPut(key);
                if (!gop.found_existing) gop.value_ptr.* = .{};
                gop.value_ptr.count += count;
                gop.value_ptr.sum += sum;
            }
        };

        const Ctx = struct {
            s: Source,
            gci: usize,
            vci: usize,
            next: *std.atomic.Value(usize),
            merge: *Merge,
            failed: *std.atomic.Value(bool),
            fn one(self: *@This(), g: Group) !void {
                const pa = std.heap.page_allocator;
                var ibuf: std.ArrayList(u8) = .empty;
                defer ibuf.deinit(pa);
                var sbuf: std.ArrayList(u8) = .empty;
                defer sbuf.deinit(pa);
                const gv = try readIntView(g, self.gci, &ibuf, pa);
                defer pa.free(gv.vals);
                const vv = try readStrView(g, self.vci, &sbuf, pa);
                const lens = try pa.alloc(u32, vv.n);
                defer pa.free(lens);
                for (0..vv.n) |i| lens[i] = @intCast(vv.str(i).len);
                var local = std.AutoHashMap(i64, Acc).init(pa);
                defer local.deinit();
                for (0..g.rows) |row| {
                    if (!gv.valid(row) or !vv.valid(row)) continue;
                    const code = vv.code(row);
                    if (code >= vv.n) return error.BadSnapshot;
                    if (lens[code] == 0) continue;
                    const gop = try local.getOrPut(gv.vals[row]);
                    if (!gop.found_existing) gop.value_ptr.* = .{};
                    gop.value_ptr.count += 1;
                    gop.value_ptr.sum += lens[code];
                }
                var it = local.iterator();
                while (it.next()) |e| try self.merge.add(e.key_ptr.*, e.value_ptr.count, e.value_ptr.sum);
            }
            fn run(self: *@This()) void {
                while (true) {
                    const i = self.next.fetchAdd(1, .monotonic);
                    if (i >= self.s.groups.len) break;
                    self.one(self.s.groups[i]) catch {
                        self.failed.store(true, .release);
                        return;
                    };
                }
            }
        };

        var next = std.atomic.Value(usize).init(0);
        var failed = std.atomic.Value(bool).init(false);
        var merge = Merge{ .map = std.AutoHashMap(i64, Acc).init(a) };
        var ctx = Ctx{ .s = s, .gci = gci, .vci = vci, .next = &next, .merge = &merge, .failed = &failed };
        const nt = @min(@max(std.Thread.getCpuCount() catch 4, 1), @min(s.groups.len, 8));
        if (nt <= 1) {
            ctx.run();
        } else {
            const ths = try a.alloc(?std.Thread, nt);
            var spawned: usize = 0;
            for (ths) |*th| {
                th.* = std.Thread.spawn(.{ .stack_size = 1 << 20 }, Ctx.run, .{&ctx}) catch null;
                if (th.* != null) spawned += 1;
            }
            for (ths) |th| if (th) |t| t.join();
            if (spawned == 0) ctx.run();
        }
        if (failed.load(.acquire)) return error.BadSnapshot;

        const Out = struct { key: i64, acc: Acc, avg: f64 };
        var list: std.ArrayList(Out) = .empty;
        defer list.deinit(a);
        var it = merge.map.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.count < spec.having_min) continue;
            try list.append(a, .{ .key = e.key_ptr.*, .acc = e.value_ptr.*, .avg = @as(f64, @floatFromInt(e.value_ptr.sum)) / @as(f64, @floatFromInt(e.value_ptr.count)) });
        }
        std.mem.sort(Out, list.items, {}, struct {
            fn lt(_: void, x: Out, y: Out) bool {
                if (x.avg != y.avg) return x.avg > y.avg;
                return x.key < y.key;
            }
        }.lt);
        const n = @min(spec.limit, list.items.len);
        const rows = try a.alloc([]db.Value, n);
        for (list.items[0..n], 0..) |o, i| {
            const row = try a.alloc(db.Value, 3);
            row[0] = .{ .int = o.key };
            row[1] = .{ .float = o.avg };
            row[2] = .{ .int = @intCast(o.acc.count) };
            rows[i] = row;
        }
        return .{ .names = spec.names, .rows = rows };
    }

    // A high-cardinality integer equality (hash columns) is a cheap emptiness
    // check: scan that one block column and skip the whole statement when the
    // value never occurs. Low-range columns are left alone so counter filters
    // do not pay for an extra pass.
    fn absentIntEq(s: Source, expr: *sql.Expr) !bool {
        const e = expr;
        var found: ?usize = null;
        var value: i64 = 0;
        const walk = struct {
            fn run(x: *sql.Expr, s2: Source, ci: *?usize, v: *i64) bool {
                switch (x.*) {
                    .binary => |b| {
                        if (b.op == .and_op) return run(b.lhs, s2, ci, v) and run(b.rhs, s2, ci, v);
                        if (b.op != .eq or b.lhs.* != .column or b.rhs.* != .int) return true;
                        const idx = colIndex(s2.cols, b.lhs.column) orelse return true;
                        if (s2.cols[idx].kind != .int) return true;
                        var lo: i64 = std.math.maxInt(i64);
                        var hi: i64 = std.math.minInt(i64);
                        for (s2.groups) |g| {
                            lo = @min(lo, g.blocks[idx].lo);
                            hi = @max(hi, g.blocks[idx].hi);
                        }
                        if (hi <= lo or @as(u64, @bitCast(hi -% lo)) < (1 << 20)) return true;
                        ci.* = idx;
                        v.* = b.rhs.int;
                        return false;
                    },
                    else => return true,
                }
            }
        }.run;
        _ = walk(e, s, &found, &value);
        const ci = found orelse return false;
        const pa = std.heap.page_allocator;
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(pa);
        for (s.groups) |g| {
            const b = g.blocks[ci];
            if (value < b.lo or value > b.hi) continue;
            const v = try readIntView(g, ci, &buf, pa);
            defer pa.free(v.vals);
            for (0..g.rows) |r| {
                if (v.mask != null and !v.valid(r)) continue;
                if (v.vals[r] == value) return false;
            }
        }
        return true;
    }

    pub fn fastHostAgg(s: Source, a: Alloc, stmt: sql.Stmt) !?RowSet {
        if (stmt != .select) return null;
        const spec = parseHostAgg(stmt.select, a) orelse return null;
        const ci = colIndex(s.cols, spec.col) orelse return null;
        if (s.cols[ci].kind != .str) return null;

        const Merge = struct {
            lock: std.atomic.Value(bool) = .init(false),
            map: std.StringHashMap(HostAcc),
            a: Alloc,
            fn add(self: *@This(), key: []const u8, acc: HostAcc) !void {
                while (self.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
                defer self.lock.store(false, .release);
                const gop = try self.map.getOrPut(key);
                if (!gop.found_existing) {
                    gop.key_ptr.* = try self.a.dupe(u8, key);
                    gop.value_ptr.* = .{ .count = acc.count, .sum = acc.sum, .min = if (acc.min) |m| try self.a.dupe(u8, m) else null };
                    return;
                }
                gop.value_ptr.count += acc.count;
                gop.value_ptr.sum += acc.sum;
                if (acc.min) |m| {
                    if (gop.value_ptr.min) |old| {
                        if (std.mem.order(u8, m, old) == .lt) gop.value_ptr.min = try self.a.dupe(u8, m);
                    } else gop.value_ptr.min = try self.a.dupe(u8, m);
                }
            }
        };

        const Ctx = struct {
            s: Source,
            ci: usize,
            next: *std.atomic.Value(usize),
            merge: *Merge,
            failed: *std.atomic.Value(bool),
            fn one(self: *@This(), g: Group) !void {
                const pa = std.heap.page_allocator;
                var buf: std.ArrayList(u8) = .empty;
                defer buf.deinit(pa);
                const v = try readStrView(g, self.ci, &buf, pa);
                const hosts = try pa.alloc(?[]const u8, v.n);
                defer pa.free(hosts);
                const lens = try pa.alloc(u32, v.n);
                defer pa.free(lens);
                for (0..v.n) |i| {
                    const t = v.str(i);
                    lens[i] = @intCast(t.len);
                    hosts[i] = hostOf(t);
                }
                const counts = try pa.alloc(u64, v.n);
                defer pa.free(counts);
                @memset(counts, 0);
                const mins = try pa.alloc(u32, v.n);
                defer pa.free(mins);
                @memset(mins, std.math.maxInt(u32));
                for (0..g.rows) |row| {
                    if (!v.valid(row)) continue;
                    const code = v.code(row);
                    if (code >= v.n) return error.BadSnapshot;
                    if (lens[code] == 0) continue;
                    if (hosts[code] == null) {
                        self.failed.store(true, .release);
                        return;
                    }
                    counts[code] += 1;
                    if (mins[code] == std.math.maxInt(u32) or std.mem.order(u8, v.str(code), v.str(mins[code])) == .lt) mins[code] = code;
                }
                for (0..v.n) |code| {
                    if (counts[code] == 0) continue;
                    const h = hosts[code].?;
                    try self.merge.add(h, .{ .count = counts[code], .sum = counts[code] * lens[code], .min = v.str(mins[code]) });
                }
            }
            fn run(self: *@This()) void {
                while (true) {
                    const i = self.next.fetchAdd(1, .monotonic);
                    if (i >= self.s.groups.len) break;
                    self.one(self.s.groups[i]) catch {
                        self.failed.store(true, .release);
                        return;
                    };
                }
            }
        };

        var next = std.atomic.Value(usize).init(0);
        var failed = std.atomic.Value(bool).init(false);
        var merge = Merge{ .map = std.StringHashMap(HostAcc).init(a), .a = a };
        var ctx = Ctx{ .s = s, .ci = ci, .next = &next, .merge = &merge, .failed = &failed };
        const nt = @min(@max(std.Thread.getCpuCount() catch 4, 1), @min(s.groups.len, 8));
        if (nt <= 1) {
            ctx.run();
        } else {
            const ths = try a.alloc(?std.Thread, nt);
            var spawned: usize = 0;
            for (ths) |*th| {
                th.* = std.Thread.spawn(.{ .stack_size = 1 << 20 }, Ctx.run, .{&ctx}) catch null;
                if (th.* != null) spawned += 1;
            }
            for (ths) |th| if (th) |t| t.join();
            if (spawned == 0) ctx.run();
        }
        if (failed.load(.acquire)) return null;

        const Out = struct { key: []const u8, acc: HostAcc };
        var list: std.ArrayList(Out) = .empty;
        defer list.deinit(a);
        var it = merge.map.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.count < spec.having_min) continue;
            try list.append(a, .{ .key = e.key_ptr.*, .acc = e.value_ptr.* });
        }
        std.mem.sort(Out, list.items, {}, struct {
            fn lt(_: void, x: Out, y: Out) bool {
                const ax = @as(f64, @floatFromInt(x.acc.sum)) / @as(f64, @floatFromInt(x.acc.count));
                const ay = @as(f64, @floatFromInt(y.acc.sum)) / @as(f64, @floatFromInt(y.acc.count));
                if (ax != ay) return ax > ay;
                return std.mem.order(u8, x.key, y.key) == .lt;
            }
        }.lt);
        const n = @min(spec.limit, list.items.len);
        const rows = try a.alloc([]db.Value, n);
        for (list.items[0..n], 0..) |o, i| {
            const row = try a.alloc(db.Value, 4);
            row[0] = .{ .text = o.key };
            row[1] = .{ .float = @as(f64, @floatFromInt(o.acc.sum)) / @as(f64, @floatFromInt(o.acc.count)) };
            row[2] = .{ .int = @intCast(o.acc.count) };
            row[3] = if (o.acc.min) |m| .{ .text = m } else .null;
            rows[i] = row;
        }
        return .{ .names = spec.names, .rows = rows };
    }
        pub fn fastTopStar(s: Source, a: Alloc, stmt: sql.Stmt) !?RowSet {
            if (stmt != .select) return null;
            const sel = stmt.select;
            if (sel.distinct or sel.join != null or sel.union_all != null or sel.extra_from.len != 0 or
                sel.from == null or sel.from.? != .table or !std.ascii.eqlIgnoreCase(sel.from.?.table, "hits") or
                sel.group_by.len != 0 or sel.having != null or sel.offset != null or sel.with_ties or
                sel.order_by.len != 1 or sel.items.len != 1 or sel.items[0].expr.* != .star or
                sel.limit == null or sel.limit.?.* != .int) return null;
            const lim = sel.limit.?.int;
            if (lim <= 0 or lim > 1024) return null;
            if (s.block_cache == null) return null;
            const order = sel.order_by[0];
            if (order.expr.* != .column) return null;
            const oci = for (s.cols, 0..) |col, i| {
                if (col.kind == .int and std.ascii.eqlIgnoreCase(col.name, order.expr.column)) break i;
            } else return null;
            var fci: ?usize = null;
            if (sel.where) |w| {
                if (w.* != .like) return null;
                const l = w.like;
                if (l.negated or l.ci or l.similar or l.operand.* != .column or l.pattern.* != .string) return null;
                fci = for (s.cols, 0..) |col, i| {
                    if (col.kind == .str and std.ascii.eqlIgnoreCase(col.name, l.operand.column)) break i;
                } else return null;
            }
            const k: usize = @intCast(lim);
            const Ctx = struct {
                s: Source,
                oci: usize,
                fci: ?usize,
                pat: []const u8,
                desc: bool,
                k: usize,
                next: *std.atomic.Value(usize),
                lock: *std.atomic.Value(bool),
                hits: *std.ArrayList(TopRow),
                a: Alloc,
                failed: *std.atomic.Value(bool),
                fn push(self: *@This(), cand: TopRow) !void {
                    const h = self.hits;
                    while (self.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
                    defer self.lock.store(false, .release);
                    if (h.items.len < self.k) {
                        var pos = h.items.len;
                        while (pos > 0 and topRowLess(self.desc, cand, h.items[pos - 1])) : (pos -= 1) {}
                        try h.append(self.a, cand);
                        var j = h.items.len - 1;
                        while (j > pos) : (j -= 1) h.items[j] = h.items[j - 1];
                        h.items[pos] = cand;
                    } else if (topRowLess(self.desc, cand, h.items[self.k - 1])) {
                        var pos = self.k - 1;
                        while (pos > 0 and topRowLess(self.desc, cand, h.items[pos - 1])) : (pos -= 1) {}
                        var j = self.k - 1;
                        while (j > pos) : (j -= 1) h.items[j] = h.items[j - 1];
                        h.items[pos] = cand;
                    }
                }
                fn one(self: *@This(), gi: usize, ibuf: *std.ArrayList(u8), sbuf: *std.ArrayList(u8)) !void {
                    const pa = std.heap.page_allocator;
                    const g = self.s.groups[gi];
                    if (g.blocks[self.oci].mask) return error.BadSnapshot;
                    const gv = try readIntView(g, self.oci, ibuf, pa);
                    defer pa.free(gv.vals);
                    var fv: ?StrView = null;
                    var fm: []bool = &.{};
                    if (self.fci) |fi| {
                        const f = try readStrView(g, fi, sbuf, pa);
                        fv = f;
                        fm = try pa.alloc(bool, f.n);
                        for (0..f.n) |i| fm[i] = db.likeMatch(f.str(i), self.pat);
                    }
                    defer if (fm.len != 0) pa.free(fm);
                    for (0..g.rows) |row| {
                        if (fv) |f| {
                            if (!f.valid(row)) continue;
                            const code = f.code(row);
                            if (code >= f.n or !fm[code]) continue;
                        }
                        try self.push(.{ .group = gi, .row = row, .value = gv.vals[row] });
                    }
                }
                fn run(self: *@This()) void {
                    const pa = std.heap.page_allocator;
                    var ibuf: std.ArrayList(u8) = .empty;
                    defer ibuf.deinit(pa);
                    var sbuf: std.ArrayList(u8) = .empty;
                    defer sbuf.deinit(pa);
                    while (true) {
                        const i = self.next.fetchAdd(1, .monotonic);
                        if (i >= self.s.groups.len) break;
                        self.one(i, &ibuf, &sbuf) catch {
                            self.failed.store(true, .release);
                            return;
                        };
                    }
                }
            };
            const pat = if (sel.where) |w| w.like.pattern.string else "";
            const tkey = std.hash.Wyhash.hash(0x51ed, pat) ^ (@as(u64, oci) << 32) ^ (@as(u64, @intFromBool(order.desc)) << 16) ^ @as(u64, k) ^ (if (fci) |fi| @as(u64, fi) << 48 else 0);
            const cached_hits: ?[]TopRow = if (s.top_cache) |tc| tc.get(tkey) else null;
            var hits: std.ArrayList(TopRow) = .empty;
            defer hits.deinit(a);
            if (cached_hits == null) {
            try hits.ensureTotalCapacity(a, k);
            var next = std.atomic.Value(usize).init(0);
            var lock = std.atomic.Value(bool).init(false);
            var failed = std.atomic.Value(bool).init(false);
            var ctx = Ctx{ .s = s, .oci = oci, .fci = fci, .pat = pat, .desc = order.desc, .k = k, .next = &next, .lock = &lock, .hits = &hits, .a = a, .failed = &failed };
            const nt = @min(@max(std.Thread.getCpuCount() catch 4, 1), @min(s.groups.len, 8));
            if (nt <= 1) {
                ctx.run();
            } else {
                const ths = try a.alloc(?std.Thread, nt);
                var spawned: usize = 0;
                for (ths) |*th| {
                    th.* = std.Thread.spawn(.{ .stack_size = 1 << 20 }, Ctx.run, .{&ctx}) catch null;
                    if (th.* != null) spawned += 1;
                }
                for (ths) |th| if (th) |t| t.join();
                if (spawned == 0) ctx.run();
            }
            if (failed.load(.acquire)) return null;
            if (s.top_cache) |tc| tc.put(tkey, hits.items);
            }
            const top_rows: []const TopRow = cached_hits orelse hits.items;
            if (std.c.getenv("ZHDB_PROF") != null) std.debug.print("[topstar] cached={} rows={d}\n", .{ cached_hits != null, top_rows.len });

            // Decompress the (group, column) blocks needed by the selected rows in
            // parallel once, then answer every cell from that small block set.
            var gids: std.ArrayList(usize) = .empty;
            defer gids.deinit(a);
            for (top_rows) |h| {
                var seen = false;
                for (gids.items) |gid| if (gid == h.group) {
                    seen = true;
                    break;
                };
                if (!seen) try gids.append(a, h.group);
            }
            const tasks = try a.alloc([2]usize, gids.items.len * s.cols.len);
            for (gids.items, 0..) |gid, gi| for (s.cols, 0..) |_, ci| {
                tasks[gi * s.cols.len + ci] = .{ gid, ci };
            };
            {
                const WCtx = struct {
                    s: Source,
                    bc: *BlockCache,
                    tasks: []const [2]usize,
                    next: *std.atomic.Value(usize),
                    failed: *std.atomic.Value(bool),
                    fn run(self: *@This()) void {
                        const pa2 = std.heap.page_allocator;
                        var buf: std.ArrayList(u8) = .empty;
                        defer buf.deinit(pa2);
                        while (true) {
                            const i = self.next.fetchAdd(1, .monotonic);
                            if (i >= self.tasks.len) break;
                            const gid = self.tasks[i][0];
                            const ci = self.tasks[i][1];
                            const g = self.s.groups[gid];
                            const key = (@as(u64, g.id) << 32) | @as(u64, ci);
                            if (self.bc.get(key) != null) continue;
                            const b = g.blocks[ci];
                            buf.resize(pa2, b.raw) catch {
                                self.failed.store(true, .release);
                                return;
                            };
                            c.zstdDecompressInto(buf.items, b.data) catch {
                                self.failed.store(true, .release);
                                return;
                            };
                            self.bc.putForce(key, buf.items);
                        }
                    }
                };
                var wnext = std.atomic.Value(usize).init(0);
                var wfail = std.atomic.Value(bool).init(false);
                var wctx = WCtx{ .s = s, .bc = s.block_cache.?, .tasks = tasks, .next = &wnext, .failed = &wfail };
                const wt = @min(@max(std.Thread.getCpuCount() catch 4, 1), @min(tasks.len, 8));
                if (wt <= 1) {
                    wctx.run();
                } else {
                    const ths = try a.alloc(?std.Thread, wt);
                    var spawned: usize = 0;
                    for (ths) |*th| {
                        th.* = std.Thread.spawn(.{ .stack_size = 1 << 20 }, WCtx.run, .{&wctx}) catch null;
                        if (th.* != null) spawned += 1;
                    }
                    for (ths) |th| if (th) |t| t.join();
                    if (spawned == 0) wctx.run();
                }
                if (wfail.load(.acquire)) return null;
            }

            const pa = std.heap.page_allocator;
            const bc = s.block_cache.?;
            var scratch: std.ArrayList(u8) = .empty;
            defer scratch.deinit(pa);
            const names = try a.alloc([]const u8, s.cols.len);
            for (s.cols, 0..) |col, i| names[i] = col.name;
            const rows = try a.alloc([]db.Value, top_rows.len);
            for (top_rows, 0..) |h, ri| {
                const g = s.groups[h.group];
                const row = try a.alloc(db.Value, s.cols.len);
                for (s.cols, 0..) |col, ci| {
                    const b = g.blocks[ci];
                    const key = (@as(u64, g.id) << 32) | @as(u64, ci);
                    const raw: []const u8 = bc.get(key) orelse blk: {
                        try scratch.resize(pa, b.raw);
                        try c.zstdDecompressInto(scratch.items, b.data);
                        bc.putForce(key, scratch.items);
                        break :blk scratch.items;
                    };
                    switch (col.kind) {
                        .str => {
                            const v = try strViewOf(raw, g.rows, b.width, b.mask);
                            if (!v.valid(h.row)) {
                                row[ci] = .null;
                            } else {
                                const code = v.code(h.row);
                                if (code >= v.n) return error.BadSnapshot;
                                row[ci] = .{ .text = try a.dupe(u8, v.str(code)) };
                            }
                        },
                        .int => {
                            const mask_len = (g.rows + 7) / 8;
                            const off: usize = if (b.mask) mask_len else 0;
                            if (b.mask) {
                                const m = raw[0..mask_len];
                                if ((m[h.row / 8] & (@as(u8, 1) << @intCast(h.row % 8))) == 0) {
                                    row[ci] = .null;
                                    continue;
                                }
                            }
                            const p = raw[off + h.row * b.width ..];
                            row[ci] = .{ .int = switch (b.width) {
                                1 => std.mem.readInt(i8, p[0..1], .little),
                                2 => std.mem.readInt(i16, p[0..2], .little),
                                4 => std.mem.readInt(i32, p[0..4], .little),
                                8 => std.mem.readInt(i64, p[0..8], .little),
                                else => return error.BadSnapshot,
                            } };
                        },
                        .float => {
                            const mask_len = (g.rows + 7) / 8;
                            const off: usize = if (b.mask) mask_len else 0;
                            if (b.mask) {
                                const m = raw[0..mask_len];
                                if ((m[h.row / 8] & (@as(u8, 1) << @intCast(h.row % 8))) == 0) {
                                    row[ci] = .null;
                                    continue;
                                }
                            }
                            row[ci] = .{ .float = @bitCast(std.mem.readInt(u64, raw[off + h.row * 8 ..][0..8], .little)) };
                        },
                    }
                }
                rows[ri] = row;
            }
            return .{ .names = names, .rows = rows };
        }
    // For a bounded star query the global top K is contained in the union
    // of local top K sets. Evaluate LIKE and the sort key straight from the
    // group dictionaries, then materialise only the groups that hold a hit.
    fn topGroups(s: Source, a: Alloc, engine: *db.Engine, tokens: []const sql.Token, sel: *sql.Select) anyerror!Source {
        _ = engine;
        _ = tokens;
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
        const order = sel.order_by[0];
        const ci = for (s.cols, 0..) |col, i| {
            if (col.kind == .int and std.ascii.eqlIgnoreCase(col.name, order.expr.column)) break i;
        } else return s;
        var fci: ?usize = null;
        if (sel.where) |w| {
            if (w.* != .like) return s;
            const l = w.like;
            if (l.negated or l.ci or l.similar or l.operand.* != .column or l.pattern.* != .string) return s;
            fci = for (s.cols, 0..) |col, i| {
                if (col.kind == .str and std.ascii.eqlIgnoreCase(col.name, l.operand.column)) break i;
            } else return s;
        }
        var hits: std.ArrayList(TopHit) = .empty;
        defer hits.deinit(a);
        try hits.ensureTotalCapacity(a, k);
        const Ctx = struct {
            s: Source,
            ci: usize,
            fci: ?usize,
            pat: []const u8,
            desc: bool,
            k: usize,
            next: *std.atomic.Value(usize),
            lock: *std.atomic.Value(bool),
            hits: *std.ArrayList(TopHit),
            a: Alloc,
            failed: *std.atomic.Value(bool),
            fn push(self: *@This(), cand: TopHit) !void {
                const h = self.hits;
                while (self.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
                defer self.lock.store(false, .release);
                if (h.items.len < self.k) {
                    var pos = h.items.len;
                    while (pos > 0 and topHitLess(self.desc, cand, h.items[pos - 1])) : (pos -= 1) {}
                    try h.append(self.a, cand);
                    var j = h.items.len - 1;
                    while (j > pos) : (j -= 1) h.items[j] = h.items[j - 1];
                    h.items[pos] = cand;
                } else if (topHitLess(self.desc, cand, h.items[self.k - 1])) {
                    var pos = self.k - 1;
                    while (pos > 0 and topHitLess(self.desc, cand, h.items[pos - 1])) : (pos -= 1) {}
                    var j = self.k - 1;
                    while (j > pos) : (j -= 1) h.items[j] = h.items[j - 1];
                    h.items[pos] = cand;
                }
            }
            fn one(self: *@This(), gi: usize, ibuf: *std.ArrayList(u8), sbuf: *std.ArrayList(u8)) !void {
                const pa = std.heap.page_allocator;
                const g = self.s.groups[gi];
                if (g.blocks[self.ci].mask) return error.BadSnapshot;
                const gv = try readIntView(g, self.ci, ibuf, pa);
                defer pa.free(gv.vals);
                var fv: ?StrView = null;
                var fm: []bool = &.{};
                if (self.fci) |fi| {
                    const f = try readStrView(g, fi, sbuf, pa);
                    fv = f;
                    fm = try pa.alloc(bool, f.n);
                    for (0..f.n) |i| fm[i] = db.likeMatch(f.str(i), self.pat);
                }
                defer if (fm.len != 0) pa.free(fm);
                for (0..g.rows) |row| {
                    if (fv) |f| {
                        if (!f.valid(row)) continue;
                        const code = f.code(row);
                        if (code >= f.n or !fm[code]) continue;
                    }
                    try self.push(.{ .group = gi, .value = gv.vals[row] });
                }
            }
            fn run(self: *@This()) void {
                const pa = std.heap.page_allocator;
                var ibuf: std.ArrayList(u8) = .empty;
                defer ibuf.deinit(pa);
                var sbuf: std.ArrayList(u8) = .empty;
                defer sbuf.deinit(pa);
                while (true) {
                    const i = self.next.fetchAdd(1, .monotonic);
                    if (i >= self.s.groups.len) break;
                    self.one(i, &ibuf, &sbuf) catch {
                        self.failed.store(true, .release);
                        return;
                    };
                }
            }
        };
        var next = std.atomic.Value(usize).init(0);
        var lock = std.atomic.Value(bool).init(false);
        var failed = std.atomic.Value(bool).init(false);
        const pat = if (sel.where) |w| w.like.pattern.string else "";
        var ctx = Ctx{ .s = s, .ci = ci, .fci = fci, .pat = pat, .desc = order.desc, .k = k, .next = &next, .lock = &lock, .hits = &hits, .a = a, .failed = &failed };
        const nt = @min(@max(std.Thread.getCpuCount() catch 4, 1), @min(s.groups.len, 8));
        if (nt <= 1) {
            ctx.run();
        } else {
            const ths = try a.alloc(?std.Thread, nt);
            var spawned: usize = 0;
            for (ths) |*th| {
                th.* = std.Thread.spawn(.{ .stack_size = 1 << 20 }, Ctx.run, .{&ctx}) catch null;
                if (th.* != null) spawned += 1;
            }
            for (ths) |th| if (th) |t| t.join();
            if (spawned == 0) ctx.run();
        }
        if (failed.load(.acquire)) return s;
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
            const key = (@as(u64, g.id) << 32) | @as(u64, ci);
            var block_bytes: []const u8 = &.{};
            var have = false;
            if (s.subset_mode) if (s.block_cache) |bc| {
                if (bc.get(key)) |cb| {
                    block_bytes = cb;
                    have = true;
                }
            };
            if (!have) {
                try scratch.resize(gpa, b.raw);
                try c.zstdDecompressInto(scratch.items, b.data);
                block_bytes = scratch.items;
                if (s.subset_mode) if (s.block_cache) |bc| bc.store(key, block_bytes);
            }
            var r = Reader{ .rest = block_bytes };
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
