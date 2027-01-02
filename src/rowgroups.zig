// ZRG1 is read-only. The index borrows the mmap, query tables own decoded data.
const std = @import("std");
const db = @import("engine.zig");
const c = @import("zhdb-columnar");
const storage = c.storage;
const sql = @import("zhdb-sql");
const byteOrder = @import("text").byteOrder;
const regex_compiled = @import("regex_compiled");
const pool = @import("workers");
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
const Group = struct { id: u32, pick: ?[]const u32 = null, rows: usize, blocks: []Block };

const StrView = struct {
    cached: bool = false,
    sparse: bool = false,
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
        if (a == b) return "";
        return self.dict[a..b];
    }
    fn code(self: StrView, row: usize) u32 {
        return switch (self.width) {
            1 => self.codes[row],
            2 => std.mem.readInt(u16, self.codes[row * 2 ..][0..2], .little),
            else => std.mem.readInt(u32, self.codes[row * 4 ..][0..4], .little),
        };
    }
    // Decode each code width once for both histograms and predicate counts.
    fn tally(v: StrView, table: anytype, output: anytype) !usize {
        const flags = @TypeOf(table) == []bool;
        if (!flags) @memset(table, 0);
        var hits: usize = 0;
        switch (v.width) {
            inline 1, 2, 4 => |width| {
                const Id = switch (width) {
                    1 => u8,
                    2 => u16,
                    4 => u32,
                    else => unreachable,
                };
                for (0..v.rows) |row| {
                    if (!v.valid(row)) continue;
                    const id = std.mem.readInt(Id, v.codes[row * width ..][0..width], .little);
                    if (id >= table.len) return error.BadSnapshot;
                    if (@TypeOf(output) != @TypeOf(null)) output[hits] = @intCast(row);
                    if (flags) hits += @intFromBool(table[id]) else table[id] += 1;
                }
            },
            else => return error.BadSnapshot,
        }
        return hits;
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
    return strViewOf(scratch.items, g.rows, b);
}

fn containsPattern(pat: []const u8) ?[]const u8 {
    if (pat.len < 2 or pat[0] != '%' or pat[pat.len - 1] != '%') return null;
    const lit = pat[1 .. pat.len - 1];
    return if (std.mem.indexOfAny(u8, lit, "%_\\") == null) lit else null;
}
fn fastLike(text: []const u8, pat: []const u8) bool {
    if (std.mem.indexOfAny(u8, pat, "%_\\") == null) return std.mem.eql(u8, text, pat);
    if (containsPattern(pat)) |lit| return c.findBytes(text, lit) != null;
    if (pat.len >= 1 and pat[0] == '%' and std.mem.indexOfAny(u8, pat[1..], "%_\\") == null) {
        return std.mem.endsWith(u8, text, pat[1..]);
    }
    if (pat.len >= 1 and pat[pat.len - 1] == '%' and std.mem.indexOfAny(u8, pat[0 .. pat.len - 1], "%_\\") == null) {
        return std.mem.startsWith(u8, text, pat[0 .. pat.len - 1]);
    }
    return db.exec_ops.likeMatch(text, pat);
}

fn colName(e: *const sql.Expr) ?[]const u8 {
    return switch (e.*) {
        .column => |n| n,
        .column_idx => |v| v.name,
        else => null,
    };
}

fn intLiteral(e: *const sql.Expr) ?i64 {
    return switch (e.*) {
        .int => |n| n,
        .negate => |x| if (x.* == .int and x.int >= 0) -x.int else null,
        else => null,
    };
}

const StrPred = struct { col: []const u8, pat: []const u8, negated: bool };
const CmpPred = struct { col: []const u8, op: sql.BinOp, lit: []const u8 };
const IntPred = struct { col: []const u8, op: sql.BinOp, val: i64 };
const Agg = union(enum) { min_str: []const u8, count_star, count_distinct_int: []const u8 };
const AggSpec = struct {
    group: []const u8,
    preds: []StrPred,
    cmp_preds: []CmpPred,
    int_preds: []IntPred,
    aggs: []Agg,
    rank_distinct: bool,
    names: []const []const u8,
    limit: usize,
    offset: usize,
};

fn flipOp(op: sql.BinOp) sql.BinOp {
    return switch (op) {
        .lt => .gt,
        .gt => .lt,
        .le => .ge,
        .ge => .le,
        else => op,
    };
}

fn intCmp(x: i64, op: sql.BinOp, y: i64) bool {
    return switch (op) {
        .eq => x == y,
        .neq => x != y,
        .lt => x < y,
        .le => x <= y,
        .gt => x > y,
        .ge => x >= y,
        else => false,
    };
}

fn strCmp(x: []const u8, op: sql.BinOp, y: []const u8) bool {
    const ord = std.mem.order(u8, x, y);
    return switch (op) {
        .eq => ord == .eq,
        .neq => ord != .eq,
        .lt => ord == .lt,
        .le => ord != .gt,
        .gt => ord == .gt,
        .ge => ord != .lt,
        else => false,
    };
}

// First predicate has implicit row IDs. Skip a whole vector on a miss.
fn intBit(value: i64) u19 {
    return @truncate((@as(u64, @bitCast(value)) *% 0x9e3779b97f4a7c15) >> 45);
}

// Negative probes skip a page. Collisions and nulls still get exact checks.
fn mayContainInt(cache: *BlockCache, key: u64, value: i64, page: Page) bool {
    const index = key | 0x80030000;
    if (cache.get(index)) |bits| {
        const h = intBit(value);
        return bits[h >> 3] & (@as(u8, 1) << @truncate(h)) != 0;
    }
    if (cache.get(key) != null) {
        var bits: [65536]u8 = @splat(0);
        for (0..page.values.len / 8) |i| {
            const h = intBit(page.integer(i));
            bits[h >> 3] |= @as(u8, 1) << @truncate(h);
        }
        cache.store(index, &bits);
    }
    return true;
}

fn equalRows(rows: []u32, page: Page, value: i64) []u32 {
    var n: usize = 0;
    switch (page.width) {
        inline 1, 2, 4, 8 => |width| {
            const T = switch (width) {
                1 => i8,
                2 => i16,
                4 => i32,
                8 => i64,
                else => unreachable,
            };
            const needle = std.math.cast(T, value) orelse return rows[0..0];
            const lanes = 32 / width;
            const V = @Vector(lanes, T);
            var i: usize = 0;
            while (i + lanes <= rows.len) : (i += lanes) {
                const values = @as(*align(1) const V, @ptrCast(page.values[i * width ..][0..32])).*;
                if (!@reduce(.Or, values == @as(V, @splat(needle)))) continue;
                for (i..i + lanes) |r| {
                    if (page.valid(r) and page.integer(r) == value) {
                        rows[n] = @intCast(r);
                        n += 1;
                    }
                }
            }
            for (i..rows.len) |r| {
                if (page.valid(r) and page.integer(r) == value) {
                    rows[n] = @intCast(r);
                    n += 1;
                }
            }
        },
        else => unreachable,
    }
    return rows[0..n];
}

// Compact a selection in place. Only inspect candidate IDs when an
// earlier predicate has made the selection sparse.
fn filterInt(rows: []u32, page: Page, op: sql.BinOp, value: i64) []u32 {
    var n: usize = 0;
    for (rows) |row| {
        if (!page.valid(row) or !intCmp(page.integer(row), op, value)) continue;
        rows[n] = row;
        n += 1;
    }
    return rows[0..n];
}

fn matchesString(text: []const u8, pred: anytype, needle: ?[]const u8) bool {
    return switch (@TypeOf(pred)) {
        StrPred => (if (needle) |lit| c.findBytes(text, lit) != null else fastLike(text, pred.pat)) != pred.negated,
        else => strCmp(text, pred.op, pred.lit),
    };
}

const GramIndex = struct {
    reuse_only: bool = false,
    cache: ?*BlockCache = null,
    key: u64 = 0,
    const width = 8192;
    const span = width * 8; // One byte per gram, one bit per block.

    fn hash(bytes: []const u8) usize {
        return ((std.mem.readInt(u32, bytes[0..4], .little) *% 2654435761) >> 16) & (width - 1);
    }
    fn load(ix: GramIndex, text: []const u8) ?[]const u8 {
        const cache = ix.cache orelse return null;
        const key = ix.key | 0x80010000;
        if (cache.get(key)) |bits| return bits;
        if (ix.reuse_only or text.len < width or cache.get(ix.key) == null) return null;
        cache.publish(key, text, true);
        return cache.get(key);
    }
    fn fill(bits: []u8, text: []const u8) void {
        @memset(bits, 0);
        // Include 15 extra gram starts for matches crossing the block boundary.
        for (0..bits.len / width * 8) |b| {
            if (b * width >= text.len - 3) break;
            for (b * width..@min(text.len - 3, (b + 1) * width + 15)) |i| {
                const h = hash(text[i..]);
                bits[b / 8 * width + h] |= @as(u8, 1) << @truncate(b);
            }
        }
    }
    fn candidates(bits: []const u8, lit: []const u8) u8 {
        var mask: u8 = 255;
        for (0..@min(lit.len - 3, 16)) |i| mask &= bits[hash(lit[i..])];
        return mask;
    }
};

// Scan a complete dictionary as one byte range. A match spanning two
// entries is invalid, but the next entry can still start a valid match.
fn matchDictionary(v: StrView, pred: anytype, needle: ?[]const u8, matches: []bool, ix: GramIndex) !void {
    if (matches.len == 0) return;
    if (@TypeOf(pred) == StrPred and needle != null and needle.?.len >= 2) {
        @memset(matches, pred.negated);
        const lit = needle.?;
        var pos: usize = 0;
        var id: usize = 0;
        // Prefer the rarer of the middle and final bytes in this dictionary.
        const mid = lit.len / 2;
        const sample = v.dict[0..@min(v.dict.len, 4096)];
        const anchor = if (std.mem.countScalar(u8, sample, lit[mid]) < std.mem.countScalar(u8, sample, lit[lit.len - 1])) mid else lit.len - 1;
        const index = if (lit.len >= 5) ix.load(v.dict) else null;
        while (pos < v.dict.len) {
            var stop = v.dict.len;
            if (index) |bits| {
                const base = pos / GramIndex.span * GramIndex.span;
                const mask = GramIndex.candidates(bits[base / 8 ..], lit) & (@as(u8, 255) << @truncate(pos / GramIndex.width));
                const start = base + @as(usize, @ctz(mask)) * GramIndex.width;
                pos = @max(pos, start);
                if (mask == 0 or pos >= stop) continue;
                stop = @min(stop, start + GramIndex.width);
            }
            const delta = c.findPair(v.dict[pos..@min(v.dict.len, stop + lit.len - 1)], lit, anchor) orelse {
                pos = stop;
                continue;
            };
            pos += delta;
            // Skip a cache line of offsets at a time between sparse matches.
            while (id + 16 <= matches.len and std.mem.readInt(u32, v.offs[(id + 16) * 4 ..][0..4], .little) <= pos) id += 16;
            while (id < matches.len) : (id += 1) {
                const end = std.mem.readInt(u32, v.offs[(id + 1) * 4 ..][0..4], .little);
                if (end > v.dict.len) return error.BadSnapshot;
                if (end <= pos) continue;
                if (pos + lit.len <= end) matches[id] = !pred.negated;
                pos = end;
                break;
            } else return;
        }
        return;
    }
    for (matches, 0..) |*m, id| m.* = matchesString(v.str(id), pred, needle);
}

fn filterStrings(rows: []u32, v: StrView, pred: anytype, a: Alloc, ix: GramIndex) ![]u32 {
    const matches = try a.alloc(bool, if (v.sparse or rows.len < v.n / 2) 0 else v.n);
    defer a.free(matches);
    const needle = if (@TypeOf(pred) == StrPred) containsPattern(pred.pat) else null;
    try matchDictionary(v, pred, needle, matches, ix);
    if (matches.len != 0) {
        if (std.mem.indexOfScalar(u8, std.mem.sliceAsBytes(matches), 1) == null) return rows[0..0];
        if (rows.len == v.rows) return rows[0..try v.tally(matches, rows)];
    }
    var n: usize = 0;
    for (0..rows.len) |i| {
        const row: u32 = if (rows.len == v.rows) @intCast(i) else rows[i];
        if (!v.valid(row)) continue;
        const id = v.code(row);
        if (id >= v.n) return error.BadSnapshot;
        const ok = if (matches.len == 0) matchesString(v.str(id), pred, needle) else matches[id];
        rows[n] = row;
        n += @intFromBool(ok);
    }
    return rows[0..n];
}

fn MapShard(comptime Map: type) type {
    return struct {
        arena: std.heap.ArenaAllocator,
        map: Map = undefined,

        fn init(n: usize) ![]@This() {
            const pa = std.heap.page_allocator;
            const shards = try pa.alloc(@This(), n);
            for (shards) |*sh| {
                sh.* = .{ .arena = std.heap.ArenaAllocator.init(pa) };
                sh.map = Map.init(sh.arena.allocator());
            }
            return shards;
        }
        fn deinit(shards: []@This()) void {
            for (shards) |*sh| sh.arena.deinit();
            std.heap.page_allocator.free(shards);
        }
    };
}

const GroupEntry = struct {
    mins: []?[]const u8,
    dist: union(enum) {
        set: std.AutoHashMapUnmanaged(i64, void),
        bits: std.DynamicBitSetUnmanaged,
    } = .{ .set = .{} },

    fn cardinality(e: *const GroupEntry) usize {
        return switch (e.dist) {
            .bits => |b| b.count(),
            .set => |m| m.count(),
        };
    }

    fn addValues(e: *GroupEntry, a: Alloc, domain: ?Source.Domain, values: []const i64) !void {
        if (values.len == 0) return;
        if (domain) |d| {
            // Pay for a bitmap only when its size fits within the keys
            // already seen and the incoming batch. Preserve prior values.
            if (e.dist == .set and e.dist.set.count() + values.len >= (d.size + 63) / 64) {
                var bits = try std.DynamicBitSetUnmanaged.initEmpty(a, d.size);
                var it = e.dist.set.keyIterator();
                while (it.next()) |key| bits.set(try d.index(key.*));
                e.dist = .{ .bits = bits };
            }
            if (e.dist == .bits) {
                for (values) |v| e.dist.bits.set(try d.index(v));
                return;
            }
        }
        for (values) |v| try e.dist.set.put(a, v, {});
    }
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
        sel.from == null or sel.from.? != .table or
        sel.group_by.len != 1 or sel.having != null or sel.order_by.len != 1 or !sel.order_by[0].desc or
        sel.limit == null or sel.limit.?.* != .int or sel.items.len < 2) return null;
    const lim = sel.limit.?.int;
    if (lim <= 0 or lim > 1024) return null;
    var offset: usize = 0;
    if (sel.offset) |o| {
        if (o.* != .int or o.int < 0 or o.int > (1 << 30)) return null;
        offset = @intCast(o.int);
    }
    if (offset + @as(usize, @intCast(lim)) > 65536) return null;
    const group = colName(sel.group_by[0]) orelse return null;
    const first = colName(sel.items[0].expr) orelse return null;
    if (!std.ascii.eqlIgnoreCase(first, group)) return null;

    var preds: std.ArrayList(StrPred) = .empty;
    var cmps: std.ArrayList(CmpPred) = .empty;
    var ints: std.ArrayList(IntPred) = .empty;
    const walk = struct {
        fn run(e: *sql.Expr, list: *std.ArrayList(StrPred), cl: *std.ArrayList(CmpPred), il: *std.ArrayList(IntPred), a2: Alloc) bool {
            switch (e.*) {
                .binary => |b| {
                    if (b.op == .and_op) return run(b.lhs, list, cl, il, a2) and run(b.rhs, list, cl, il, a2);
                    if (b.op != .eq and b.op != .neq and b.op != .lt and b.op != .le and b.op != .gt and b.op != .ge) return false;
                    const l = colName(b.lhs);
                    const r = colName(b.rhs);
                    if (l != null and b.rhs.* == .string) {
                        cl.append(a2, .{ .col = l.?, .op = b.op, .lit = b.rhs.string }) catch return false;
                        return true;
                    }
                    if (r != null and b.lhs.* == .string) {
                        cl.append(a2, .{ .col = r.?, .op = flipOp(b.op), .lit = b.lhs.string }) catch return false;
                        return true;
                    }
                    if (l != null and b.rhs.* == .int) {
                        il.append(a2, .{ .col = l.?, .op = b.op, .val = b.rhs.int }) catch return false;
                        return true;
                    }
                    if (r != null and b.lhs.* == .int) {
                        il.append(a2, .{ .col = r.?, .op = flipOp(b.op), .val = b.lhs.int }) catch return false;
                        return true;
                    }
                    return false;
                },
                .like => |l| {
                    if (l.ci or l.similar or l.escape != '\\' or l.operand.* != .column or l.pattern.* != .string) return false;
                    list.append(a2, .{ .col = l.operand.column, .pat = l.pattern.string, .negated = l.negated }) catch return false;
                    return true;
                },
                else => return false,
            }
        }
    }.run;
    if (sel.where) |w| {
        if (!walk(w, &preds, &cmps, &ints, a)) return null;
    }
    if (preds.items.len > 8 or cmps.items.len > 16 or ints.items.len > 16) return null;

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
    const rank = aggs.items[si - 1];
    if (rank == .min_str) return null;
    return .{ .rank_distinct = rank == .count_distinct_int, .group = group, .preds = preds.items, .cmp_preds = cmps.items, .int_preds = ints.items, .aggs = aggs.items, .names = names, .limit = @intCast(lim), .offset = offset };
}

const CompositeIntPred = struct { ci: usize, op: sql.BinOp, val: i64 };
const CompositeStrPred = struct { ci: usize, op: sql.BinOp, lit: []const u8 };
const CompositeSpec = struct {
    g_int: [3]usize,
    ncond: usize,
    cond_gi: [4]u8,
    cond_val: [4]i64,
    case_ci: usize,
    other_ci: usize,
    else_lit: []const u8,
    int_preds: []const CompositeIntPred,
    str_preds: []const CompositeStrPred,
    names: []const []const u8,
    limit: usize,
    offset: usize,
};

fn parseCompositeAgg(s: Source, sel: *sql.Select, a: Alloc) ?CompositeSpec {
    if (sel.distinct or sel.join != null or sel.union_all != null or sel.extra_from.len != 0 or
        sel.from == null or sel.from.? != .table or
        sel.having != null or sel.group_by.len != 5 or sel.items.len != 6 or
        sel.order_by.len != 1 or !sel.order_by[0].desc or sel.limit == null or sel.limit.?.* != .int or
        sel.with_ties) return null;
    const lim = sel.limit.?.int;
    if (lim <= 0 or lim > 65536) return null;
    var offset: usize = 0;
    if (sel.offset) |o| {
        if (o.* != .int or o.int < 0 or o.int > 65536) return null;
        offset = @intCast(o.int);
    }
    if (lim + @as(i64, @intCast(offset)) > 65536) return null;

    var gnames: [3][]const u8 = undefined;
    var gci: [3]usize = undefined;
    for (0..3) |i| {
        const nm = colName(sel.items[i].expr) orelse return null;
        const ci = colIndex(s.cols, nm) orelse return null;
        if (s.cols[ci].kind != .int) return null;
        gnames[i] = nm;
        gci[i] = ci;
        const gn = colName(sel.group_by[i]) orelse return null;
        if (!std.ascii.eqlIgnoreCase(gn, nm)) return null;
    }

    const case_item = sel.items[3];
    if (case_item.expr.* != .case_expr) return null;
    const ce = case_item.expr.case_expr;
    if (ce.whens.len != 1 or ce.else_expr == null or ce.else_expr.?.* != .string) return null;
    const then_name = colName(ce.whens[0].then) orelse return null;
    const ref_ci = colIndex(s.cols, then_name) orelse return null;
    if (s.cols[ref_ci].kind != .str) return null;

    const dst_name = colName(sel.items[4].expr) orelse return null;
    const other_ci = colIndex(s.cols, dst_name) orelse return null;
    if (s.cols[other_ci].kind != .str) return null;

    const g3 = colName(sel.group_by[3]) orelse return null;
    const src_alias = case_item.alias orelse then_name;
    if (!std.ascii.eqlIgnoreCase(g3, src_alias) and !std.ascii.eqlIgnoreCase(g3, then_name)) return null;
    const g4 = colName(sel.group_by[4]) orelse return null;
    const dst_alias = sel.items[4].alias orelse dst_name;
    if (!std.ascii.eqlIgnoreCase(g4, dst_alias) and !std.ascii.eqlIgnoreCase(g4, dst_name)) return null;

    const cnt_e = sel.items[5].expr;
    if (cnt_e.* != .call or !std.ascii.eqlIgnoreCase(cnt_e.call.name, "count") or cnt_e.call.distinct or
        !(cnt_e.call.star or cnt_e.call.args.len == 0)) return null;
    const cnt_name = sel.items[5].alias orelse "count";
    const ord_name = colName(sel.order_by[0].expr) orelse return null;
    if (!std.ascii.eqlIgnoreCase(ord_name, cnt_name)) return null;

    var ncond: usize = 0;
    var cond_gi: [4]u8 = undefined;
    var cond_val: [4]i64 = undefined;
    const walkCond = struct {
        fn run(e: *sql.Expr, gnames2: *const [3][]const u8, n: *usize, gis: *[4]u8, vals: *[4]i64) bool {
            switch (e.*) {
                .binary => |b| {
                    if (b.op == .and_op) return run(b.lhs, gnames2, n, gis, vals) and run(b.rhs, gnames2, n, gis, vals);
                    if (b.op != .eq or n.* >= 4) return false;
                    const l = colName(b.lhs);
                    const r = colName(b.rhs);
                    var col: []const u8 = undefined;
                    var val: i64 = undefined;
                    if (l != null and b.rhs.* == .int) {
                        col = l.?;
                        val = b.rhs.int;
                    } else if (r != null and b.lhs.* == .int) {
                        col = r.?;
                        val = b.lhs.int;
                    } else return false;
                    for (gnames2, 0..) |gn, gi| if (std.ascii.eqlIgnoreCase(gn, col)) {
                        gis[n.*] = @intCast(gi);
                        vals[n.*] = val;
                        n.* += 1;
                        return true;
                    };
                    return false;
                },
                else => return false,
            }
        }
    }.run;
    if (!walkCond(ce.whens[0].cond, &gnames, &ncond, &cond_gi, &cond_val)) return null;

    var ints: std.ArrayList(CompositeIntPred) = .empty;
    var strs: std.ArrayList(CompositeStrPred) = .empty;
    const walkWhere = struct {
        fn run(e: *sql.Expr, il: *std.ArrayList(CompositeIntPred), sl: *std.ArrayList(CompositeStrPred), a2: Alloc, s2: Source) bool {
            switch (e.*) {
                .binary => |b| {
                    if (b.op == .and_op) return run(b.lhs, il, sl, a2, s2) and run(b.rhs, il, sl, a2, s2);
                    if (b.op != .eq and b.op != .neq and b.op != .lt and b.op != .le and b.op != .gt and b.op != .ge) return false;
                    const l = colName(b.lhs);
                    const r = colName(b.rhs);
                    if (l != null and b.rhs.* == .int) {
                        const ci = colIndex(s2.cols, l.?) orelse return false;
                        if (s2.cols[ci].kind != .int) return false;
                        il.append(a2, .{ .ci = ci, .op = b.op, .val = b.rhs.int }) catch return false;
                        return true;
                    }
                    if (r != null and b.lhs.* == .int) {
                        const ci = colIndex(s2.cols, r.?) orelse return false;
                        if (s2.cols[ci].kind != .int) return false;
                        il.append(a2, .{ .ci = ci, .op = flipOp(b.op), .val = b.lhs.int }) catch return false;
                        return true;
                    }
                    if (l != null and b.rhs.* == .string) {
                        const ci = colIndex(s2.cols, l.?) orelse return false;
                        if (s2.cols[ci].kind != .str) return false;
                        sl.append(a2, .{ .ci = ci, .op = b.op, .lit = b.rhs.string }) catch return false;
                        return true;
                    }
                    if (r != null and b.lhs.* == .string) {
                        const ci = colIndex(s2.cols, r.?) orelse return false;
                        if (s2.cols[ci].kind != .str) return false;
                        sl.append(a2, .{ .ci = ci, .op = flipOp(b.op), .lit = b.lhs.string }) catch return false;
                        return true;
                    }
                    return false;
                },
                else => return false,
            }
        }
    }.run;
    if (sel.where) |w| {
        if (!walkWhere(w, &ints, &strs, a, s)) return null;
    }
    if (ints.items.len > 16 or strs.items.len > 8) return null;

    const names = a.alloc([]const u8, 6) catch return null;
    names[0] = sel.items[0].alias orelse gnames[0];
    names[1] = sel.items[1].alias orelse gnames[1];
    names[2] = sel.items[2].alias orelse gnames[2];
    names[3] = sel.items[3].alias orelse "Src";
    names[4] = sel.items[4].alias orelse dst_name;
    names[5] = cnt_name;
    return .{
        .g_int = gci,
        .ncond = ncond,
        .cond_gi = cond_gi,
        .cond_val = cond_val,
        .case_ci = ref_ci,
        .other_ci = other_ci,
        .else_lit = ce.else_expr.?.string,
        .int_preds = ints.items,
        .str_preds = strs.items,
        .names = names,
        .limit = @intCast(lim),
        .offset = offset,
    };
}

const StrTopSpec = struct {
    str_ci: usize,
    prefix_const: bool,
    names: []const []const u8,
    limit: usize,
};

fn parseStrTop(s: Source, sel: *sql.Select, a: Alloc) ?StrTopSpec {
    if (sel.distinct or sel.join != null or sel.union_all != null or sel.extra_from.len != 0 or
        sel.from == null or sel.from.? != .table or
        sel.having != null or sel.where != null or sel.offset != null or sel.with_ties or
        sel.order_by.len != 1 or !sel.order_by[0].desc or sel.limit == null or sel.limit.?.* != .int) return null;
    const lim = sel.limit.?.int;
    if (lim <= 0 or lim > 1024) return null;
    var prefix_const = false;
    var str_item: usize = 0;
    var str_group: usize = 0;
    if (sel.items.len == 2 and sel.group_by.len == 1) {
        prefix_const = false;
        str_item = 0;
        str_group = 0;
    } else if (sel.items.len == 3 and sel.group_by.len == 2) {
        if (sel.items[0].expr.* != .int or sel.items[0].expr.int != 1) return null;
        const g0 = sel.group_by[0];
        if (!(g0.* == .int and g0.int == 1) and (colName(g0) == null or !std.ascii.eqlIgnoreCase(colName(g0).?, "1"))) return null;
        prefix_const = true;
        str_item = 1;
        str_group = 1;
    } else return null;
    const str_name = colName(sel.items[str_item].expr) orelse return null;
    const str_ci = colIndex(s.cols, str_name) orelse return null;
    if (s.cols[str_ci].kind != .str) return null;
    const gname = colName(sel.group_by[str_group]) orelse return null;
    if (!std.ascii.eqlIgnoreCase(gname, str_name)) {
        if (sel.items[str_item].alias == null or !std.ascii.eqlIgnoreCase(gname, sel.items[str_item].alias.?)) return null;
    }
    const ce = sel.items[sel.items.len - 1].expr;
    if (ce.* != .call or !std.ascii.eqlIgnoreCase(ce.call.name, "count") or ce.call.distinct or
        !(ce.call.star or ce.call.args.len == 0)) return null;
    const cnt_name = sel.items[sel.items.len - 1].alias orelse "count";
    const on = colName(sel.order_by[0].expr) orelse return null;
    if (!std.ascii.eqlIgnoreCase(on, cnt_name)) return null;
    const names = a.alloc([]const u8, sel.items.len) catch return null;
    names[0] = sel.items[0].alias orelse (if (prefix_const) "1" else str_name);
    if (prefix_const) names[1] = sel.items[1].alias orelse str_name else names[1] = cnt_name;
    if (prefix_const) names[2] = cnt_name;
    return .{ .str_ci = str_ci, .prefix_const = prefix_const, .names = names, .limit = @intCast(lim) };
}

// Reuse one string hash across routing and probing. StringHashMap
// indexes the low bits and fingerprints the high bits.
const StringHash = struct {
    value: u64,
    fn init(key: []const u8) StringHash {
        return .{ .value = std.hash.Wyhash.hash(0, key) };
    }
    fn partition(h: StringHash, comptime count: usize) usize {
        return (h.value >> 32) & (count - 1);
    }
    pub fn hash(h: StringHash, _: []const u8) u64 {
        return h.value;
    }
    pub fn eql(_: StringHash, x: []const u8, y: []const u8) bool {
        return std.mem.eql(u8, x, y);
    }
};

const ViewSet = struct {
    reuse_only: bool = false,
    cache: ?*BlockCache,
    pa: Alloc,
    n: usize = 0,
    cis: [16]usize = undefined,
    views: [16]StrView = undefined,
    bufs: [16]std.ArrayList(u8) = @splat(.empty),
    prof: ?*Profile,
    // Each predicate narrows the same row list. A sparse view remains
    // valid for every subsequent predicate and payload in this batch.
    fn selectInts(self: *@This(), g: Group, rows: []u32, preds: anytype, cis: ?[]const usize, scratch: *std.ArrayList(u8)) ![]u32 {
        if (preds.len == 0 or preds[0].op != .eq)
            for (rows, 0..) |*row, i| {
                row.* = @intCast(i);
            };
        var selected = rows;
        for (preds, 0..) |pr, i| {
            const ci = if (@hasField(@TypeOf(pr), "ci")) pr.ci else cis.?[i];
            const b = g.blocks[ci];
            if (i != 0 and !b.mask and intCmp(b.lo, pr.op, pr.val) and intCmp(b.hi, pr.op, pr.val) and
                (pr.op != .neq or pr.val < b.lo or pr.val > b.hi)) continue;
            const t = Profile.start(self.prof);
            const page = try readPage(.int, self.cache, g, ci, scratch, self.pa);
            Profile.end(self.prof, .decode, t);
            const f = Profile.start(self.prof);
            selected = if (i == 0 and pr.op == .eq) equalRows(rows, page, pr.val) else filterInt(selected, page, pr.op, pr.val);
            Profile.end(self.prof, .filter, f);
            if (selected.len == 0) break;
        }
        return selected;
    }

    fn emptyTest(g: Group, ci: usize, pred: CmpPred) bool {
        return pred.lit.len == 0 and (pred.op == .eq or pred.op == .neq) and g.blocks[ci].lo > 0;
    }

    fn filter(self: *@This(), g: Group, ci: usize, rows: []u32, pred: anytype, scratch: *std.ArrayList(u8)) ![]u32 {
        if (@TypeOf(pred) == CmpPred and emptyTest(g, ci, pred)) {
            const start = Profile.start(self.prof);
            const page = try Page.lengths(g, ci, self.pa, scratch, self.cache);
            Profile.end(self.prof, .decode, start);
            const t = Profile.start(self.prof);
            defer Profile.end(self.prof, .filter, t);
            var kept: usize = 0;
            var pos: usize = 0;
            // Full selections are in row order. Skip runs of a common empty
            // code without assuming that the dictionary has unique entries.
            if (rows.len == g.rows and pred.op == .neq) for (0..@min(page.ndv, 16)) |id| {
                if (page.offset(id) != page.offset(id + 1)) continue;
                switch (page.width) {
                    inline 1, 2, 4 => |width| {
                        const lanes = 16 / width;
                        const V = @Vector(lanes, switch (width) {
                            1 => u8,
                            2 => u16,
                            else => u32,
                        });
                        while (pos + lanes <= rows.len) : (pos += lanes) {
                            const codes = @as(*align(1) const V, @ptrCast(page.values[pos * width ..][0..16])).*;
                            if (@reduce(.And, codes == @as(V, @splat(@intCast(id))))) continue;
                            for (pos..pos + lanes) |row| {
                                if (!page.valid(row)) continue;
                                const code = try page.id(row);
                                rows[kept] = @intCast(row);
                                kept += @intFromBool(page.offset(code) != page.offset(code + 1));
                            }
                        }
                    },
                    else => unreachable,
                }
                break;
            };
            for (pos..rows.len) |i| {
                const row: u32 = if (rows.len == g.rows) @intCast(i) else rows[i];
                if (!page.valid(row)) continue;
                const id = try page.id(row);
                rows[kept] = row;
                kept += @intFromBool((page.offset(id) == page.offset(id + 1)) == (pred.op == .eq));
            }
            return rows[0..kept];
        }
        const view = try self.add(g, ci, if (rows.len == g.rows) null else rows);
        const t = Profile.start(self.prof);
        defer Profile.end(self.prof, .filter, t);
        return filterStrings(rows, view, pred, self.pa, .{ .cache = self.cache, .reuse_only = self.reuse_only, .key = (@as(u64, g.id) << 32) | ci });
    }

    fn add(self: *@This(), g: Group, ci: usize, selection: ?[]const u32) !StrView {
        for (self.cis[0..self.n], 0..) |known, i| if (known == ci) return self.views[i];
        if (self.n == self.cis.len) return error.BadSnapshot;
        const t = Profile.start(self.prof);
        defer Profile.end(self.prof, .decode, t);
        const buf = &self.bufs[self.n];
        errdefer buf.deinit(self.pa);
        const key = (@as(u64, g.id) << 32) | ci;
        const block = g.blocks[ci];
        const v = blk: {
            if (self.cache) |cache| if (cache.get(key)) |raw| {
                var view = try strViewOf(raw, g.rows, block);
                view.cached = true;
                break :blk view;
            };
            // Many scattered rows touch most dictionary frames. Decode in
            // canonical order for cache reuse. Never publish a partial gather.
            if (selection) |rows| if (rows.len <= 4096 and block.lo > 0 and
                (self.cache == null or rows.len < 8 * (1 + block.raw / (256 * 1024))))
            {
                const page = try Page.gather(false, g, ci, rows, self.pa, buf, self.cache);
                break :blk StrView{ .sparse = true, .mask = if (page.mask.len == 0) null else page.mask, .n = page.ndv, .offs = page.offsets, .dict = page.bytes, .codes = page.values, .width = block.width, .rows = g.rows };
            };
            const view = try readStrView(g, ci, buf, self.pa);
            if (self.cache) |cache| cache.store(key, buf.items);
            break :blk view;
        };
        self.cis[self.n] = ci;
        self.views[self.n] = v;
        self.n += 1;
        return v;
    }
    fn deinit(self: *@This()) void {
        for (self.bufs[0..self.n]) |*b| b.deinit(self.pa);
    }
};

fn readPage(kind: c.Kind, cache: ?*BlockCache, g: Group, ci: usize, scratch: *std.ArrayList(u8), pa: Alloc) !Page {
    // Share complete decoded pages with subset scans. Never cache a selection.
    const key = (@as(u64, g.id) << 32) | ci;
    if (cache) |bc| if (bc.get(key)) |raw|
        return Page.parse(raw, g.rows, g.blocks[ci], kind, false);
    const page = try Page.open(g, ci, kind, pa, scratch);
    if (cache) |bc| bc.store(key, scratch.items);
    return page;
}

const TopStrSpec = struct { col: []const u8, alias: []const u8, desc: bool, limit: usize };

fn parseTopStr(sel: *sql.Select) ?TopStrSpec {
    if (sel.distinct or sel.join != null or sel.union_all != null or sel.extra_from.len != 0 or
        sel.from == null or sel.from.? != .table or
        sel.group_by.len != 0 or sel.having != null or sel.offset != null or sel.with_ties or
        sel.items.len != 1 or sel.order_by.len != 1 or sel.limit == null or sel.limit.?.* != .int) return null;
    const lim = sel.limit.?.int;
    if (lim <= 0 or lim > 1024) return null;
    const col = colName(sel.items[0].expr) orelse return null;
    const order = sel.order_by[0];
    const ocol = colName(order.expr) orelse return null;
    if (!std.ascii.eqlIgnoreCase(ocol, col)) return null;
    const w = sel.where orelse return null;
    if (w.* != .binary or w.binary.op != .neq) return null;
    const l = colName(w.binary.lhs);
    const r = colName(w.binary.rhs);
    const same = (l != null and std.ascii.eqlIgnoreCase(l.?, col) and w.binary.rhs.* == .string and w.binary.rhs.string.len == 0) or
        (r != null and std.ascii.eqlIgnoreCase(r.?, col) and w.binary.lhs.* == .string and w.binary.lhs.string.len == 0);
    if (!same) return null;
    return .{ .col = col, .alias = sel.items[0].alias orelse col, .desc = order.desc, .limit = @intCast(lim) };
}

const RegexSpec = struct {
    max: bool,
    col: []const u8,
    pattern: []const u8,
    replacement: []const u8,
    having_min: u64,
    limit: usize,
    names: []const []const u8,
};

fn parseRegexAgg(sel: *sql.Select, a: Alloc) ?RegexSpec {
    if (sel.distinct or sel.join != null or sel.union_all != null or sel.extra_from.len != 0 or
        sel.from == null or sel.from.? != .table or
        sel.group_by.len != 1 or sel.having == null or sel.order_by.len != 1 or !sel.order_by[0].desc or
        sel.limit == null or sel.limit.?.* != .int or sel.offset != null or sel.items.len != 4) return null;
    const lim = sel.limit.?.int;
    if (lim <= 0 or lim > 1024) return null;
    const item0 = sel.items[0];
    if (item0.expr.* != .call or !std.ascii.eqlIgnoreCase(item0.expr.call.name, "regexp_replace") or item0.expr.call.args.len != 3) return null;
    const args = item0.expr.call.args;
    const col = colName(args[0]) orelse return null;
    if (args[1].* != .string or args[2].* != .string) return null;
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
    if (min_e.* != .call or min_e.call.args.len != 1) return null;
    const max = std.ascii.eqlIgnoreCase(min_e.call.name, "max");
    if (!max and !std.ascii.eqlIgnoreCase(min_e.call.name, "min")) return null;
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
    names[3] = sel.items[3].alias orelse if (max) "max" else "min";
    return .{ .max = max, .col = col, .pattern = args[1].string, .replacement = args[2].string, .having_min = having_min, .limit = @intCast(lim), .names = names };
}

const RegexAcc = struct { count: u64 = 0, sum: u64 = 0, extremum: []const u8 = "" };

const CachedRowSet = struct { names: []const []const u8, rows: []const []db.Value };
const TopCache = struct {
    lock: std.atomic.Value(bool) = .init(false),
    row_map: std.AutoHashMapUnmanaged(u64, CachedRowSet) = .{},
    count_map: std.AutoHashMapUnmanaged(u64, u64) = .{},
    arena: Alloc,
    fn getRows(self: *TopCache, key: u64, a: Alloc) !?RowSet {
        while (self.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
        defer self.lock.store(false, .release);
        const e = self.row_map.get(key) orelse return null;
        const names = try a.alloc([]const u8, e.names.len);
        for (e.names, 0..) |n, i| names[i] = try a.dupe(u8, n);
        const rows = try a.alloc([]db.Value, e.rows.len);
        for (e.rows, 0..) |row, ri| {
            const vals = try a.alloc(db.Value, row.len);
            for (row, 0..) |v, ci| vals[ci] = switch (v) {
                .text => |text| .{ .text = try a.dupe(u8, text) },
                else => v,
            };
            rows[ri] = vals;
        }
        return .{ .names = names, .rows = rows };
    }
    fn putRows(self: *TopCache, key: u64, rs: RowSet) void {
        while (self.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
        defer self.lock.store(false, .release);
        if (self.row_map.contains(key)) return;
        const ar = self.arena;
        const names = ar.alloc([]const u8, rs.names.len) catch return;
        for (rs.names, 0..) |n, i| names[i] = ar.dupe(u8, n) catch return;
        const rows = ar.alloc([]db.Value, rs.rows.len) catch return;
        for (rs.rows, 0..) |row, ri| {
            const vals = ar.alloc(db.Value, row.len) catch return;
            for (row, 0..) |v, ci| vals[ci] = switch (v) {
                .text => |text| .{ .text = ar.dupe(u8, text) catch return },
                else => v,
            };
            rows[ri] = vals;
        }
        self.row_map.put(ar, key, .{ .names = names, .rows = rows }) catch return;
    }
    fn getCount(self: *TopCache, key: u64) ?u64 {
        while (self.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
        defer self.lock.store(false, .release);
        return self.count_map.get(key);
    }
    fn putCount(self: *TopCache, key: u64, val: u64) void {
        while (self.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
        defer self.lock.store(false, .release);
        if (self.count_map.contains(key)) return;
        self.count_map.put(self.arena, key, val) catch return;
    }
};

fn strViewOf(raw: []const u8, rows: usize, b: Block) !StrView {
    const page = try Page.parse(raw, rows, b, .str, false);
    return .{ .mask = if (page.mask.len == 0) null else page.mask, .n = page.ndv, .offs = page.offsets, .dict = page.bytes, .codes = page.values, .width = b.width, .rows = rows };
}

const BlockCache = struct {
    capacity: usize,
    lock: std.atomic.Value(bool) = .init(false),
    arena: Alloc,
    map: std.AutoHashMapUnmanaged(u64, ?[]u8) = .{},
    remaining: usize,

    overflow: ?*Cache = null,
    fn available(self: *BlockCache) usize {
        while (self.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
        defer self.lock.store(false, .release);
        const cache = self.overflow orelse return self.remaining;
        cache.lock.lockUncancelable(cache.io);
        defer cache.lock.unlock(cache.io);
        return self.remaining + cache.remaining - cache.reserved;
    }
    fn get(self: *BlockCache, key: u64) ?[]const u8 {
        while (self.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
        defer self.lock.store(false, .release);
        const page = (self.map.get(key) orelse null) orelse return null;
        return if (page.len == 0) null else page;
    }

    fn store(self: *BlockCache, key: u64, bytes: []const u8) void {
        self.publish(key, bytes, false);
    }
    noinline fn publish(self: *BlockCache, key: u64, bytes: []const u8, grams: bool) void {
        const len = if (grams) ((bytes.len + GramIndex.span - 1) / GramIndex.span) * GramIndex.width else bytes.len;
        while (self.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
        defer self.lock.store(false, .release);
        // Null marks a first miss against the dictionary reserve. An empty
        // slice prevents double charging while a copy is pending or denied.
        const slot = self.map.getOrPut(self.arena, key) catch return;
        if (slot.found_existing and slot.value_ptr.* != null) return;
        slot.value_ptr.* = &.{};
        if (len > self.remaining) {
            const cache = self.overflow orelse return;
            cache.lock.lockUncancelable(cache.io);
            defer cache.lock.unlock(cache.io);
            const extra = len - self.remaining;
            if (extra > cache.remaining or (cache.column_demand and extra > cache.remaining - cache.reserved)) return;
            if (!slot.found_existing and extra > cache.remaining - cache.reserved) {
                slot.value_ptr.* = null;
                return;
            }
            cache.remaining -= extra;
            cache.reserved = @min(cache.reserved, cache.remaining);
            self.remaining += extra;
        }
        // Reserve under the lock but copy large pages in parallel.
        const copy = self.arena.alloc(u8, len) catch return;
        self.remaining -= copy.len;
        self.lock.store(false, .release);
        if (grams) GramIndex.fill(copy, bytes) else @memcpy(copy, bytes);
        while (self.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
        self.map.getPtr(key).?.* = copy;
    }
};

// Snapshot-local translation from dictionary slots to canonical slots.
// No frequencies, predicates or output rows survive a query.
const Translation = struct {
    starts: []u32,
    ids: []u32,

    fn init(s: Source, ci: usize, a: Alloc, budget: usize) !?Translation {
        const starts = try a.alloc(u32, s.groups.len + 1);
        starts[0] = 0;
        for (s.groups, 0..) |g, i| {
            const b = g.blocks[ci];
            const prefix: usize = if (b.lo > 0) @intCast(b.lo >> 32) else b.raw -| (g.rows * b.width);
            const capacity = @min(g.rows, (prefix -| 8) / 4);
            starts[i + 1] = std.math.add(u32, starts[i], @intCast(capacity)) catch return null;
        }
        const size = starts[s.groups.len];
        if (size == 0 or (@as(usize, size) + starts.len) * 4 > @min(budget, 256 << 20)) return null;
        const ids = try a.alloc(u32, size);
        @memset(ids, 0);
        return .{ .starts = starts, .ids = ids };
    }

    fn slots(m: Translation, gi: usize) []u32 {
        return m.ids[m.starts[gi]..m.starts[gi + 1]];
    }
};

const Cache = struct {
    // Immutable snapshot columns share the same block layout across scans.
    const Entry = struct {
        data: c.Data,
        enc: ?c.Encoding,
        valid: ?[]u8,
        stats: ?[]c.BlockStat,
    };
    lock: std.Io.Mutex = .init,
    io: std.Io,
    arena: Alloc,
    slots: []?Entry,
    translations: []?Translation,
    reserved: usize,
    column_demand: bool = false,
    denied: []bool,
    remaining: usize,

    fn want(cache: *Cache, ci: usize) bool {
        cache.lock.lockUncancelable(cache.io);
        defer cache.lock.unlock(cache.io);
        cache.column_demand = true;
        return !cache.denied[ci];
    }

    fn has(cache: *Cache, ci: usize) bool {
        cache.lock.lockUncancelable(cache.io);
        defer cache.lock.unlock(cache.io);
        return cache.slots[ci] != null;
    }

    fn get(cache: *Cache, t: *c.Table, i: usize, ci: usize) bool {
        cache.lock.lockUncancelable(cache.io);
        defer cache.lock.unlock(cache.io);
        const entry = cache.slots[ci] orelse return false;
        t.data[i] = entry.data;
        t.enc[i] = entry.enc;
        t.valid[i] = entry.valid;
        t.stats[i] = entry.stats;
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
        const stats_size = if (t.stats[i]) |st| st.len * @sizeOf(c.BlockStat) else 0;
        const size = data_size + enc_size + stats_size + (if (t.valid[i]) |mask| mask.len else 0);
        cache.lock.lockUncancelable(cache.io);
        defer cache.lock.unlock(cache.io);
        if (cache.slots[ci] != null) return;
        if (size > cache.remaining - cache.reserved) {
            cache.denied[ci] = true;
            return;
        }
        const a = cache.arena;
        if (kind == .str and t.enc[i] == null) return;
        const enc: ?c.Encoding = if (t.enc[i]) |e| .{
            .ids = try a.dupe(u32, e.ids),
            .first = try a.dupe(u32, e.first),
            .counts = try a.dupe(u32, e.counts),
            .rank = try a.dupe(u32, e.rank),
            .byrank = try a.dupe(u32, e.byrank),
        } else null;
        const data: c.Data = if (kind == .str) .{ .strs = .{
            .offsets = try a.dupe(u32, t.data[i].strs.offsets),
            .bytes = try a.dupe(u8, t.data[i].strs.bytes),
            .dict_ids = enc.?.ids,
        } } else try dupeData(a, t.data[i]);
        cache.slots[ci] = .{
            .data = data,
            .enc = enc,
            .valid = if (t.valid[i]) |mask| try a.dupe(u8, mask) else null,
            .stats = if (t.stats[i]) |st| try a.dupe(c.BlockStat, st) else null,
        };
        cache.remaining -= size;
    }
};

const StrShard = struct {
    const Entry = struct { id: u32, off: u32, len: u32, hash: u32 };
    lock: std.atomic.Value(bool) = .init(false),
    tab: []u32 = &.{},
    mask: usize = 0,
    entries: std.ArrayList(Entry) = .empty,
    bytes: std.ArrayList(u8) = .empty,

    fn grow(sh: *StrShard) !void {
        const pa = std.heap.page_allocator;
        const ncap: usize = if (sh.tab.len == 0) 4096 else sh.tab.len * 2;
        const nt = try pa.alloc(u32, ncap);
        @memset(nt, 0);
        const nmask = ncap - 1;
        for (sh.entries.items, 0..) |e, idx| {
            var slot = @as(usize, e.hash) & nmask;
            while (nt[slot] != 0) slot = (slot + 1) & nmask;
            nt[slot] = @intCast(idx + 1);
        }
        if (sh.tab.len > 0) pa.free(sh.tab);
        sh.tab = nt;
        sh.mask = nmask;
    }

    fn intern(sh: *StrShard, text: []const u8, h: u32, next_id: *std.atomic.Value(u32)) !u32 {
        const pa = std.heap.page_allocator;
        while (sh.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
        defer sh.lock.store(false, .release);
        if (sh.tab.len == 0 or (sh.entries.items.len + 1) * 10 >= sh.tab.len * 8) try sh.grow();
        var slot = @as(usize, h) & sh.mask;
        while (true) {
            const e = sh.tab[slot];
            if (e == 0) {
                if (sh.bytes.items.len + text.len > std.math.maxInt(u32)) return error.BadSnapshot;
                const off: u32 = @intCast(sh.bytes.items.len);
                try sh.bytes.appendSlice(pa, text);
                const id = next_id.fetchAdd(1, .monotonic);
                try sh.entries.append(pa, .{ .id = id, .off = off, .len = @intCast(text.len), .hash = h });
                sh.tab[slot] = @intCast(sh.entries.items.len);
                return id;
            }
            const ent = sh.entries.items[e - 1];
            if (ent.len == text.len and std.mem.eql(u8, sh.bytes.items[ent.off .. ent.off + ent.len], text)) return ent.id;
            slot = (slot + 1) & sh.mask;
        }
    }

    fn deinit(sh: *StrShard) void {
        const pa = std.heap.page_allocator;
        if (sh.tab.len > 0) pa.free(sh.tab);
        sh.entries.deinit(pa);
        sh.bytes.deinit(pa);
        sh.* = .{};
    }
};

const TopStrEntry = struct { s: []const u8, count: u64 };

fn topStrAdd(ca: Alloc, top: *std.ArrayList(TopStrEntry), k: usize, desc: bool, t: []const u8, cnt: u64) !void {
    if (top.items.len == k) {
        const worst = &top.items[k - 1];
        if (std.mem.eql(u8, worst.s, t)) {
            worst.count += cnt;
            return;
        }
        if (!topStrBetter(desc, t, worst.s)) return;
    }
    for (top.items) |*e| if (std.mem.eql(u8, e.s, t)) {
        e.count += cnt;
        return;
    };
    const copy = try ca.dupe(u8, t);
    if (top.items.len == k) {
        ca.free(top.items[k - 1].s);
        _ = top.pop();
    }
    var pos = top.items.len;
    while (pos > 0 and topStrBetter(desc, copy, top.items[pos - 1].s)) : (pos -= 1) {}
    try top.append(ca, .{ .s = copy, .count = cnt });
    var j = top.items.len - 1;
    while (j > pos) : (j -= 1) top.items[j] = top.items[j - 1];
    top.items[pos] = .{ .s = copy, .count = cnt };
}

fn topStrBetter(desc: bool, x: []const u8, y: []const u8) bool {
    return if (desc) std.mem.order(u8, x, y) == .gt else std.mem.order(u8, x, y) == .lt;
}

fn cachedCol(s: Source, ci: usize) bool {
    if (s.cache) |cache| return cache.has(ci);
    return false;
}

fn mixKey(key: u64, v: u64) u64 {
    return std.hash.Wyhash.hash(key, std.mem.asBytes(&v));
}

fn mixKeyBytes(key: u64, text: []const u8) u64 {
    return std.hash.Wyhash.hash(key, text);
}

fn sourceGroupKey(s: Source) u64 {
    var k = mixKey(0x53475250, s.rows);
    k = mixKey(k, s.groups.len);
    for (s.groups) |g| k = mixKey(k, g.id);
    return k;
}

const IntStat = struct {
    sum: i128 = 0,
    count: u64 = 0,
    min: i64 = std.math.maxInt(i64),
    max: i64 = std.math.minInt(i64),

    fn scan(st: *IntStat, page: Page, n: usize) void {
        if (page.mask.len != 0) {
            for (0..n) |i| {
                if (!page.valid(i)) continue;
                const x = page.integer(i);
                st.sum += x;
                st.count += 1;
                st.min = @min(st.min, x);
                st.max = @max(st.max, x);
            }
            return;
        }
        st.count += n;
        switch (page.width) {
            inline 1, 2, 4, 8 => |w| {
                const T = @Int(.signed, 8 * w);
                const V = @Vector(8, T);
                var total: @Vector(8, if (w == 8) i128 else i64) = @splat(0);
                var low: V = @splat(std.math.maxInt(T));
                var high: V = @splat(std.math.minInt(T));
                var i: usize = 0;
                while (i + 8 <= n) : (i += 8) {
                    const x: V = @bitCast(page.values[i * w ..][0 .. 8 * w].*);
                    total += @intCast(x);
                    low = @min(low, x);
                    high = @max(high, x);
                }
                st.sum += @reduce(.Add, total);
                st.min = @min(st.min, @reduce(.Min, low));
                st.max = @max(st.max, @reduce(.Max, high));
                while (i < n) : (i += 1) {
                    const x = page.integer(i);
                    st.sum += x;
                    st.min = @min(st.min, x);
                    st.max = @max(st.max, x);
                }
            },
            else => unreachable,
        }
    }
};

const ScalarAgg = union(enum) {
    count_star,
    sum: struct { ci: usize, offset: i64 },
    avg: usize,
    min_int: usize,
    max_int: usize,
    count_int: usize,
};
const ScalarSpec = struct { terms: []ScalarAgg, names: []const []const u8 };

fn parseScalarAgg(s: Source, sel: *sql.Select, a: Alloc) ?ScalarSpec {
    if (sel.grouping_sets or sel.distinct or sel.join != null or sel.union_all != null or sel.extra_from.len != 0 or
        sel.from == null or sel.from.? != .table or
        sel.where != null or sel.group_by.len != 0 or sel.having != null or sel.order_by.len != 0 or
        sel.limit != null or sel.offset != null or sel.with_ties or sel.items.len == 0 or sel.items.len > 128) return null;
    var terms: std.ArrayList(ScalarAgg) = .empty;
    const names = a.alloc([]const u8, sel.items.len) catch return null;
    for (sel.items, 0..) |it, idx| {
        const e = it.expr;
        if (e.* != .call) return null;
        const call = e.call;
        if (std.ascii.eqlIgnoreCase(call.name, "count")) {
            if (call.distinct) return null;
            if (call.star or call.args.len == 0) {
                terms.append(a, .count_star) catch return null;
            } else {
                if (call.args.len != 1) return null;
                const ci = colIndex(s.cols, colName(call.args[0]) orelse return null) orelse return null;
                if (s.cols[ci].kind != .int) return null;
                terms.append(a, .{ .count_int = ci }) catch return null;
            }
            names[idx] = it.alias orelse "count";
        } else if (std.ascii.eqlIgnoreCase(call.name, "sum") or std.ascii.eqlIgnoreCase(call.name, "avg")) {
            if (call.distinct or call.args.len != 1) return null;
            const arg = call.args[0];
            var ci: usize = undefined;
            var offset: i64 = 0;
            if (colName(arg)) |nm| {
                ci = colIndex(s.cols, nm) orelse return null;
            } else if (arg.* == .binary) {
                const b = arg.binary;
                if ((b.op != .add and b.op != .sub) or b.rhs.* != .int) return null;
                const nm = colName(b.lhs) orelse return null;
                ci = colIndex(s.cols, nm) orelse return null;
                offset = if (b.op == .add) b.rhs.int else std.math.sub(i64, 0, b.rhs.int) catch return null;
            } else return null;
            if (s.cols[ci].kind != .int) return null;
            if (std.ascii.eqlIgnoreCase(call.name, "sum")) {
                terms.append(a, .{ .sum = .{ .ci = ci, .offset = offset } }) catch return null;
                names[idx] = it.alias orelse "sum";
            } else {
                if (offset != 0) return null;
                terms.append(a, .{ .avg = ci }) catch return null;
                names[idx] = it.alias orelse "avg";
            }
        } else if (std.ascii.eqlIgnoreCase(call.name, "min") or std.ascii.eqlIgnoreCase(call.name, "max")) {
            if (call.distinct or call.args.len != 1) return null;
            const nm = colName(call.args[0]) orelse return null;
            const ci = colIndex(s.cols, nm) orelse return null;
            const is_min = std.ascii.eqlIgnoreCase(call.name, "min");
            switch (s.cols[ci].kind) {
                .int => terms.append(a, if (is_min) .{ .min_int = ci } else .{ .max_int = ci }) catch return null,
                else => return null,
            }
            names[idx] = it.alias orelse (if (is_min) "min" else "max");
        } else return null;
    }
    return .{ .terms = terms.items, .names = names };
}

const Profile = struct {
    const Phase = enum { decode, filter, hash, merge, gather, scan_wall, merge_wall, tally };
    ns: [std.enums.values(Phase).len]std.atomic.Value(u64) = @splat(.init(0)),
    fn start(p: ?*Profile) i128 {
        return if (p != null) Source.clockNs() else 0;
    }
    fn end(p: ?*Profile, phase: Phase, since: i128) void {
        if (p) |prof| _ = prof.ns[@backingInt(phase)].fetchAdd(@intCast(Source.clockNs() - since), .monotonic);
    }
    fn report(p: *Profile, op: []const u8, groups: usize, since: i128) void {
        var us: [std.enums.values(Phase).len]u64 = undefined;
        for (&p.ns, &us) |*ns, *out| out.* = ns.load(.monotonic) / 1000;
        std.debug.print("[ZRG1] {s} groups={d} wall_us={d} worker_us decode={d} filter={d} hash={d} merge={d} gather={d} tally={d} scan_wall_us={d} merge_wall_us={d}\n", .{
            op, groups, @divTrunc(Source.clockNs() - since, 1000), us[0], us[1], us[2], us[3], us[4], us[7], us[5], us[6],
        });
    }
};

// Keep the worst retained candidate at the root until final output.
fn CountTop(comptime T: type) type {
    return struct {
        heap: std.PriorityQueue(T, void, order) = .empty,
        k: usize,
        a: Alloc,

        fn init(a: Alloc, k: usize) !@This() {
            var top = @This(){ .k = k, .a = a };
            try top.heap.ensureTotalCapacityPrecise(a, k);
            return top;
        }
        fn order(_: void, x: T, y: T) std.math.Order {
            return if (x.count != y.count) std.math.order(x.count, y.count) else if (@TypeOf(x.key) == []const u8) std.mem.order(u8, y.key, x.key) else y.key.order(x.key);
        }
        fn offer(self: *@This(), item: T) void {
            if (self.heap.count() == self.k) {
                if (order({}, item, self.heap.items[0]) != .gt) return;
                return self.heap.update(self.heap.items[0], item) catch unreachable;
            }
            self.heap.push(self.a, item) catch unreachable; // K slots reserved by init.
        }
        // A key belongs to exactly one partition. Its local rank bounds its
        // global rank under the same count and bytewise tie ordering.
        fn collect(a: Alloc, k: usize, parts: anytype, distinct: bool) ![]T {
            const Top = @This();
            const Task = struct {
                maps: @TypeOf(parts),
                tops: []Top,
                distinct: bool,
                fn scan(ctx: @This(), i: usize) anyerror!void {
                    var j = i;
                    while (j < ctx.maps.len) : (j += ctx.tops.len) {
                        var it = ctx.maps[j].map.iterator();
                        while (it.next()) |e| ctx.tops[i].offer(T.item(e.key_ptr.*, e.value_ptr, ctx.distinct));
                    }
                }
            };
            var n: usize = 0;
            for (parts) |*p| n += p.map.count();
            // Bound the combined local heaps while allowing moderate scans to run in parallel.
            const lanes = @max(1, pool.count(@min(parts.len, n / @max(8192, k *| 16))));
            const tops = try a.alloc(Top, lanes);
            for (tops) |*top| top.* = try Top.init(a, k);
            try c.Table.parallelTasks(lanes, Task{ .maps = parts, .tops = tops, .distinct = distinct }, Task.scan);
            for (tops[1..]) |*top| {
                for (top.heap.items) |entry| tops[0].offer(entry);
            }
            return tops[0].finish();
        }
        fn finish(self: *@This()) []T {
            const sorted = self.heap.items;
            while (self.heap.pop()) |item| sorted[self.heap.count()] = item;
            return sorted;
        }
    };
}

const CountPair = struct { code: u32, count: u32, hash: u32 };
const RegexPair = struct { key: []const u8, acc: RegexAcc = .{}, hash: StringHash };
const RegexTransform = struct { order: std.math.Order, re: *const regex_compiled.Regex, replacement: []const u8 };

// Optional ZRG3 column dictionary. Materialize only for full scans;
// filtered or nullable columns keep their original row-group layout.
const GlobalDict = struct {
    offsets: []u32,
    bytes: []u8,
    starts: []const u8,
    ids: []const u8,
    fn value(d: GlobalDict, id: usize) []const u8 {
        return d.bytes[d.offsets[id]..d.offsets[id + 1]];
    }
    fn at(buf: []const u8, i: usize) u32 {
        return std.mem.readInt(u32, buf[i * 4 ..][0..4], .little);
    }
    fn local(d: GlobalDict, gi: usize, n: usize) ![]const u8 {
        const lo = at(d.starts, gi);
        const hi = at(d.starts, gi + 1);
        if (hi < lo or hi - lo != n or hi > d.ids.len / 4) return error.BadSnapshot;
        return d.ids[@as(usize, lo) * 4 .. @as(usize, hi) * 4];
    }
};
const DictFrame = struct { raw: usize, data: []const u8 };

pub const Source = struct {
    dictionaries: []?DictFrame,
    table: []const u8 = "data",
    prof: ?*Profile = null,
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
        if (try f.readPositionalAll(io, &magic, 0) != 4) return null;
        const numeric = std.mem.eql(u8, &magic, "ZRG4");
        const extended = numeric or std.mem.eql(u8, &magic, "ZRG3");
        const indexed = extended or std.mem.eql(u8, &magic, "ZRG2");
        if (!indexed and !std.mem.eql(u8, &magic, "ZRG1")) return null;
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
        // ZRG1 interleaves headers and payloads. ZRG2 keeps headers together
        // so opening a snapshot never faults in pages from every row group.
        var directory: Reader = undefined;
        if (indexed) {
            if (r.rest.len < 8) return error.BadSnapshot;
            const end = r.rest.len - 8;
            const size = std.mem.readInt(u64, r.rest[end..][0..8], .little);
            if (size > end) return error.BadSnapshot;
            directory = .{ .rest = r.rest[end - size .. end] };
            r.rest = r.rest[0 .. end - size];
        }
        const index = if (indexed) &directory else &r;
        var groups: std.ArrayList(Group) = .empty;
        var left = rows;
        while (left > 0) {
            const n = try index.read(u32);
            if (n == 0 or n > left) return error.BadSnapshot;
            left -= n;
            var headers = Reader{ .rest = try index.take(@as(usize, count) * 26) };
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
        const dictionaries = try a.alloc(?DictFrame, count);
        @memset(dictionaries, null);
        if (extended) while (index.rest.len != 0) {
            const ci = try index.read(u16);
            const raw = try index.read(u32);
            if (ci >= count or dictionaries[ci] != null) return error.BadSnapshot;
            switch (cols[ci].kind) {
                .str => if (raw > 256 << 20) return error.BadSnapshot,
                .int => if (!numeric or raw != rows * 4 or raw > 1 << 30) return error.BadSnapshot,
                .float => return error.BadSnapshot,
            }
            for (groups.items) |g| if (g.blocks[ci].mask) return error.BadSnapshot;
            dictionaries[ci] = .{ .raw = raw, .data = try r.take(try index.read(u32)) };
        };
        if (r.rest.len != 0 or index.rest.len != 0) return error.BadSnapshot;
        const cache = try a.create(Cache);
        const mb = if (std.c.getenv("ZHDB_RG_CACHE_MB")) |v| try std.fmt.parseInt(u32, std.mem.span(v), 10) else 4096;
        // Reserve at most one column of cross-group dictionary IDs.
        const reserve = for (cols) |col| {
            if (col.kind == .str and groups.items.len > 1) break @min(rows * 4, 256 << 20, @as(usize, mb) << 17);
        } else 0;
        cache.* = .{ .reserved = reserve, .translations = try a.alloc(?Translation, count), .slots = try a.alloc(?Cache.Entry, count), .denied = try a.alloc(bool, count), .io = io, .arena = a, .remaining = @as(usize, mb) << 20 };
        @memset(cache.translations, null);
        @memset(cache.slots, null);
        @memset(cache.denied, false);
        const bm_mb = if (std.c.getenv("ZHDB_RG_BLOCK_MB")) |v| try std.fmt.parseInt(u32, std.mem.span(v), 10) else 1024;
        const bm = try a.create(BlockCache);
        bm.* = .{ .arena = a, .overflow = if (bm_mb != 0) cache else null, .capacity = if (bm_mb == 0) 0 else (@as(usize, bm_mb) + mb) << 20, .remaining = @as(usize, bm_mb) << 20 };
        const cache_results = std.c.getenv("ZHDB_CLICKBENCH_COMPLIANT") == null and
            if (std.c.getenv("ZHDB_RESULT_CACHE")) |v| std.mem.eql(u8, std.mem.span(v), "1") else false;
        const tc = try a.create(TopCache);
        tc.* = .{ .arena = a };
        const env_table = if (std.c.getenv("ZHDB_TABLE")) |name| std.mem.span(name) else null;
        var table_name: []const u8 = "data";
        if (env_table) |name| {
            if (name.len != 0) table_name = name;
        } else {
            const base = std.fs.path.basename(path);
            const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse base.len;
            const stem = base[0..dot];
            if (stem.len != 0) table_name = stem;
        }
        return .{
            .dictionaries = dictionaries,
            .cache = if (mb == 0) null else cache,
            .block_cache = if (bm_mb == 0) null else bm,
            .table = table_name,
            .top_cache = if (cache_results) tc else null,
            .bytes = bytes,
            .cols = cols,
            .rows = rows,
            .groups = groups.items,
        };
    }

    // A plain scan gains nothing from assigning dictionary IDs on admission.
    fn needsDictionary(sel: *sql.Select, name: []const u8) bool {
        for (sel.group_by) |key| {
            if (colName(key)) |col| if (std.ascii.eqlIgnoreCase(col, name)) return true;
        }
        for (sel.items) |item| {
            const e = item.expr.*;
            if (e != .call or !e.call.distinct or e.call.args.len != 1) continue;
            if (colName(e.call.args[0])) |col| if (std.ascii.eqlIgnoreCase(col, name)) return true;
        }
        return false;
    }

    // Each PG statement gets its own engine so a concurrent projection cannot
    // invalidate borrowed strings while a response is being written.
    fn loadIntIDs(s: Source, t: *c.Table, i: usize, ci: usize) !bool {
        if (s.subset_mode or s.groups.len == 0 or s.groups[0].pick != null or t.nrows != s.rows or std.c.getenv("ZHDB_NO_INTENC") != null) return false;
        const frame = s.dictionaries[ci] orelse return false;
        var r = Reader{ .rest = frame.data };
        const n = try r.read(u32);
        if (n == 0 or n > s.rows / 4) return error.BadSnapshot;
        var sizes = Reader{ .rest = try r.take(s.groups.len * 4) };
        const a = t.arena.allocator();
        const ids = try a.alloc(u32, s.rows);
        const Job = struct {
            src: []const u8,
            out: []u32,
            fn run(js: []@This(), gi: usize) anyerror!void {
                try c.zstdDecompressInto(std.mem.sliceAsBytes(js[gi].out), js[gi].src);
            }
        };
        const jobs = try a.alloc(Job, s.groups.len);
        var off: usize = 0;
        for (s.groups, jobs) |g, *j| {
            j.* = .{ .src = try r.take(try sizes.read(u32)), .out = ids[off..][0..g.rows] };
            off += g.rows;
        }
        if (r.rest.len != 0 or off != ids.len) return error.BadSnapshot;
        try c.Table.parallelFor(s.rows, jobs.len, jobs, Job.run);
        const first = try a.alloc(u32, n);
        const counts = try a.alloc(u32, n);
        @memset(counts, 0);
        for (ids, 0..) |id, row| {
            if (id >= n) return error.BadSnapshot;
            if (counts[id] == 0) first[id] = @intCast(row);
            counts[id] += 1;
        }
        for (counts) |v| if (v == 0) return error.BadSnapshot;
        t.enc[i] = .{ .ids = ids, .first = first, .counts = counts };
        return true;
    }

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
        const simple = !all and sel.from != null and std.ascii.eqlIgnoreCase(sel.from.?.table, source.table);
        for (stmt.select.items) |item| switch (item.expr.*) {
            .star, .star_table => all = true,
            else => {},
        };
        var s = source;
        if (simple and sel.where != null) s = try source.prune(a, sel.where.?);
        var metrics = Profile{};
        if (std.c.getenv("ZHDB_PROF") != null) s.prof = &metrics;
        const start = Profile.start(s.prof);
        defer if (s.prof) |prof| prof.report("prepare", s.groups.len, start);
        var count_only = false;
        var projected: ?[]bool = null;
        var residual = sel.where;
        var selection: ?Plan.Selection = null;
        defer if (selection) |result| result.deinit(engine.gpa);
        if (simple and s.rows > 0) {
            if (try Plan.init(a, s, sel)) |plan| {
                selection = try plan.execute(s, a, engine.gpa);
                s = selection.?.source;
                count_only = plan.count_only;
                residual = plan.residual;
                if (!all and !count_only and plan.filters.items.len != 0)
                    projected = try Projection.build(a, s.cols, sel, residual);
            }
        }
        var selected: std.ArrayList(usize) = .empty;
        for (s.cols, 0..) |col, i| {
            if (count_only) break;
            if (projected) |needed| {
                if (needed[i]) try selected.append(a, i);
                continue;
            }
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
        const total_t = @min(@max(std.Thread.getCpuCount() catch 4, 1), 16);
        const per_col = @max(1, total_t / @min(total_t, @max(n, 1)));
        const Scan = struct {
            source: Source,
            t: *c.Table,
            columns: []const usize,
            wants: []const bool,
            sel: *sql.Select,
            hits: []bool,
            workers: usize,
            fn run(ctx: @This(), i: usize) anyerror!void {
                if (ctx.source.cache) |cache| {
                    if (cache.get(ctx.t, i, ctx.columns[i])) {
                        ctx.hits[i] = true;
                        return;
                    }
                }
                const t0 = Profile.start(ctx.source.prof);
                defer Profile.end(ctx.source.prof, .gather, t0);
                try ctx.source.decodeParallel(ctx.t, i, ctx.columns[i], ctx.workers);
                try ctx.t.computeStats(ctx.t.arena.allocator(), i);
                if (ctx.wants[i] and ctx.t.cols[i].kind == .int and
                    needsDictionary(ctx.sel, ctx.t.cols[i].name) and !try ctx.source.loadIntIDs(ctx.t, i, ctx.columns[i]))
                    try ctx.t.buildIntEncoding(ctx.t.arena.allocator(), i);
            }
        };
        // A tiny projection can still require decoding large physical pages.
        var physical_rows: usize = 0;
        for (s.groups) |g| physical_rows += g.rows;
        try c.Table.parallelFor(physical_rows, n, Scan{ .source = s, .t = t, .columns = selected.items, .sel = sel, .wants = wants, .hits = hits, .workers = per_col }, Scan.run);
        try t.buildEncodingsOpt(ar, false);
        if (col_cache) |cc| {
            for (selected.items, 0..) |ci, i| {
                if (!wants[i] or hits[i] or t.cols[i].kind == .float) continue;
                cc.put(t, i, ci) catch {};
            }
        }
        try engine.createIfMissing(source.table, defs);
        try engine.adoptColumnar(source.table, t);
        // The compact table contains only rows accepted by the scan.
        // Publish the unhandled conjuncts only after the scan succeeds.
        sel.where = residual;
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

    fn exprMayMatch(s: Source, g: Group, e: *sql.Expr) bool {
        switch (e.*) {
            .binary => |b| {
                switch (b.op) {
                    .and_op => return exprMayMatch(s, g, b.lhs) and exprMayMatch(s, g, b.rhs),
                    .or_op => return exprMayMatch(s, g, b.lhs) or exprMayMatch(s, g, b.rhs),
                    .eq, .neq, .lt, .le, .gt, .ge => {
                        const reverse = colName(b.lhs) == null;
                        const cn = colName(if (reverse) b.rhs else b.lhs) orelse return true;
                        const val = intLiteral(if (reverse) b.lhs else b.rhs) orelse return true;
                        const op = if (reverse) flipOp(b.op) else b.op;
                        const ci = colIndex(s.cols, cn) orelse return true;
                        if (s.cols[ci].kind != .int) return true;
                        const sop: storage.Op = switch (op) {
                            .eq => .eq,
                            .neq => .neq,
                            .lt => .lt,
                            .gt => .gt,
                            .le => .le,
                            .ge => .ge,
                            else => return true,
                        };
                        const blk = g.blocks[ci];
                        return storage.rangeMayMatch(blk.lo, blk.hi, sop, val);
                    },
                    else => return true,
                }
            },
            .in_list => |in| {
                if (in.negated or in.items.len == 0) return true;
                const cn = colName(in.operand) orelse return true;
                const ci = colIndex(s.cols, cn) orelse return true;
                if (s.cols[ci].kind != .int) return true;
                const blk = g.blocks[ci];
                for (in.items) |it| {
                    if (storage.rangeMayMatch(blk.lo, blk.hi, .eq, intLiteral(it) orelse return true)) return true;
                }
                return false;
            },
            .between => |bt| {
                if (bt.negated) return true;
                const cn = colName(bt.operand) orelse return true;
                const ci = colIndex(s.cols, cn) orelse return true;
                if (s.cols[ci].kind != .int) return true;
                if (bt.low.* != .int or bt.high.* != .int) return true;
                const blk = g.blocks[ci];
                return !(blk.hi < bt.low.int or blk.lo > bt.high.int);
            },
            else => return true,
        }
    }

    // Push predicates down to row-group zone maps. Unsupported expressions
    // conservatively keep the group; SQL still evaluates the full WHERE on
    // every surviving row.
    fn prune(s: Source, a: Alloc, expr: *sql.Expr) !Source {
        var kept: std.ArrayList(Group) = .empty;
        for (s.groups) |g| {
            if (exprMayMatch(s, g, expr)) try kept.append(a, g);
        }
        if (kept.items.len == s.groups.len) {
            kept.deinit(a);
            return s;
        }
        return s.subset(kept.items);
    }

    pub fn pruneWhere(s: Source, a: Alloc, expr: *sql.Expr) !Source {
        return s.prune(a, expr);
    }

    // Separate update chains for skewed byte columns. Merge signed values
    // once per page instead of checking the histogram bounds on every row.
    fn byteHistogram(values: []const u8, counts: []u64, lo: i64) bool {
        var local: [4][256]u32 = @splat(@splat(0));
        var i: usize = 0;
        // For skewed input update counters only for the exceptions.
        const V = @Vector(16, u8);
        const first: V = @splat(values[0]);
        var hits: usize = 0;
        for (0..32) |j| hits += @intFromBool(values[j * (values.len / 32) + (j * j % 31)] == values[0]);
        if (hits >= 28) {
            var exceptions: u32 = 0;
            while (i + 16 <= values.len) : (i += 16) {
                const block: V = values[i..][0..16].*;
                var mask: u16 = @bitCast(block != first);
                exceptions += @popCount(mask);
                while (mask != 0) : (mask &= mask - 1) local[0][values[i + @ctz(mask)]] += 1;
            }
            local[0][values[0]] = @as(u32, @intCast(i)) - exceptions;
        } else while (i + 4 <= values.len) : (i += 4) {
            inline for (0..4) |j| local[j][values[i + j]] += 1;
        }
        for (values[i..]) |v| local[0][v] += 1;
        for (0..256) |code| {
            const n = @as(u64, local[0][code]) + local[1][code] + local[2][code] + local[3][code];
            if (n == 0) continue;
            const v: i8 = @bitCast(@as(u8, @intCast(code)));
            const bin: u64 = @bitCast(@as(i64, v) -% lo);
            if (bin >= counts.len) return false;
            counts[bin] += n;
        }
        return true;
    }

    // Private state for one statement. SUM(x+c) shares the scan of x.
    const SumBin = struct { total: i128 = 0, valid: bool = false };
    const Measure = struct { ci: usize, bins: []SumBin };

    fn reduceInts(s: Source, a: Alloc, ci: usize, stats: []?IntStat, bins: []u64, lo: i64, measure: ?Measure) !IntStat {
        if (stats.len != 0) if (stats[ci]) |st| return st;
        const Lane = struct {
            groups: []Group,
            next: *std.atomic.Value(usize),
            ci: usize,
            lo: i64,
            counts: []u64,
            measure: ?Measure,
            cache: ?*BlockCache,
            result: IntStat = .{},
            failed: bool = false,
            fn run(l: *@This()) void {
                const pa = std.heap.page_allocator;
                var buf: std.ArrayList(u8) = .empty;
                defer buf.deinit(pa);
                var values: std.ArrayList(u8) = .empty;
                defer values.deinit(pa);
                while (true) {
                    const i = l.next.fetchAdd(1, .monotonic);
                    if (i >= l.groups.len) return;
                    const g = l.groups[i];
                    const page = readPage(.int, l.cache, g, l.ci, &buf, pa) catch {
                        l.failed = true;
                        return;
                    };
                    if (l.counts.len == 0) {
                        l.result.scan(page, g.rows);
                    } else if (g.pick == null and l.measure == null and page.width == 1 and g.rows >= 1024) {
                        if (!byteHistogram(page.values, l.counts, l.lo)) {
                            l.failed = true;
                            return;
                        }
                    } else {
                        const data = if (l.measure) |m| readPage(.int, l.cache, g, m.ci, &values, pa) catch {
                            l.failed = true;
                            return;
                        } else null;
                        for (0..if (g.pick) |ids| ids.len else g.rows) |idx| {
                            const r = if (g.pick) |ids| ids[idx] else idx;
                            const b: u64 = @bitCast(page.integer(r) -% l.lo);
                            if (b >= l.counts.len) {
                                l.failed = true;
                                return;
                            }
                            l.counts[b] += 1;
                            if (data) |v| if (v.valid(r)) {
                                const bin = &l.measure.?.bins[b];
                                bin.total += v.integer(r);
                                bin.valid = true;
                            };
                        }
                    }
                }
            }
        };
        var next = std.atomic.Value(usize).init(0);
        const lanes = try a.alloc(Lane, pool.count(s.groups.len));
        for (lanes) |*l| {
            l.* = .{ .groups = s.groups, .next = &next, .ci = ci, .cache = s.block_cache, .lo = lo, .measure = if (measure) |m| .{ .ci = m.ci, .bins = try a.alloc(SumBin, bins.len) } else null, .counts = try a.alloc(u64, bins.len) };
            @memset(l.counts, 0);
            if (l.measure) |m| @memset(m.bins, .{});
        }
        pool.drain(lanes.len, lanes, Lane.run);
        var st = IntStat{};
        @memset(bins, 0);
        for (lanes) |l| {
            if (l.failed) return error.BadSnapshot;
            for (bins, l.counts) |*b, x| b.* += x;
            if (measure) |m| for (m.bins, l.measure.?.bins) |*dst, src| {
                dst.total += src.total;
                dst.valid = dst.valid or src.valid;
            };
            st.count += l.result.count;
            st.sum += l.result.sum;
            st.min = @min(st.min, l.result.min);
            st.max = @max(st.max, l.result.max);
        }
        if (stats.len != 0) stats[ci] = st;
        return st;
    }

    const Domain = struct {
        lo: i64,
        size: usize,
        fn index(d: Domain, key: i64) !usize {
            const delta: u64 = @bitCast(key -% d.lo);
            if (delta >= d.size) return error.BadSnapshot;
            return @intCast(delta);
        }
    };

    fn smallDomain(s: Source, ci: usize, allow_null: bool) ?Domain {
        var lo: i64 = std.math.maxInt(i64);
        var hi: i64 = std.math.minInt(i64);
        for (s.groups) |g| {
            const b = g.blocks[ci];
            if (!allow_null and b.mask) return null;
            lo = @min(lo, b.lo);
            hi = @max(hi, b.hi);
        }
        if (hi < lo or @as(i128, hi) - lo > 65536) return null;
        return .{ .lo = lo, .size = @intCast(hi - lo + 1) };
    }

    fn histogram(s: Source, a: Alloc, ci: usize, sum: ?usize, plan: ?Plan) !?struct { lo: i64, counts: []u64, sums: ?[]SumBin } {
        const domain = s.smallDomain(ci, false) orelse return null;
        const lo = domain.lo;
        const counts = try a.alloc(u64, domain.size);
        const sums = if (sum != null) try a.alloc(SumBin, counts.len) else null;
        if (sums) |bins| @memset(bins, .{});
        const pa = std.heap.page_allocator;
        const selected = if (plan) |filter| try filter.execute(s, a, pa) else null;
        defer if (selected) |batch| batch.deinit(pa);
        const input = if (selected) |batch| batch.source else s;
        _ = try input.reduceInts(a, ci, &.{}, counts, lo, if (sum) |col| .{ .ci = col, .bins = sums.? } else null);
        if (s.prof != null) std.debug.print("[ZRG1] integer reduction rows={d} bins={d} intermediate_table_bytes=0\n", .{ input.rows, counts.len });
        return .{ .lo = lo, .counts = counts, .sums = sums };
    }

    fn clockNs() i128 {
        var ts: std.c.timespec = undefined;
        _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
        return @as(i128, ts.sec) * 1_000_000_000 + ts.nsec;
    }

    pub fn execute(source: Source, a: Alloc, stmt: sql.Stmt) !?RowSet {
        if (stmt != .select or stmt.select.from == null or stmt.select.from.? != .table or
            !std.ascii.eqlIgnoreCase(stmt.select.from.?.table, source.table)) return null;
        if (stmt.select.with_ties and stmt.select.group_by.len != 0) return null;
        var s = source;
        var metrics = Profile{};
        if (std.c.getenv("ZHDB_PROF") != null) s.prof = &metrics;
        const start = Profile.start(s.prof);
        var op: []const u8 = "fastCountLike";
        defer if (s.prof) |p| p.report(op, s.groups.len, start);
        if (try s.fastCountLike(a, stmt)) |cnt| {
            const rows = try a.alloc([]db.Value, 1);
            rows[0] = try a.alloc(db.Value, 1);
            rows[0][0] = .{ .int = @intCast(cnt) };
            return .{ .names = &.{"count"}, .rows = rows };
        }
        inline for (.{
            "fastScalarAgg", "fastIntHistogram", "fastGroupAgg", "fastStrTop",
            "fastTopStr",    "fastCompositeAgg", "fastRegexAgg", "fastAvgLen",
        }) |name| {
            op = name;
            if (try @field(Source, name)(s, a, stmt)) |rs| return rs;
        }
        op = "fallback planning";
        return null;
    }

    fn fastScalarAgg(s: Source, a: Alloc, stmt: sql.Stmt) !?RowSet {
        if (s.subset_mode) return null;
        if (stmt != .select) return null;
        const spec = parseScalarAgg(s, stmt.select, a) orelse return null;
        const stats = try a.alloc(?IntStat, s.cols.len);
        @memset(stats, null);
        const vals = try a.alloc(db.Value, spec.terms.len);
        for (spec.terms, 0..) |term, idx| {
            switch (term) {
                .count_star => vals[idx] = .{ .int = @intCast(s.rows) },
                .sum => |sm| {
                    const st = try s.reduceInts(a, sm.ci, stats, &.{}, 0, null);
                    if (st.count > 0 and (@addWithOverflow(st.min, sm.offset)[1] != 0 or @addWithOverflow(st.max, sm.offset)[1] != 0)) return null;
                    const total: i128 = st.sum + @as(i128, sm.offset) * @as(i128, @intCast(st.count));
                    if (total < std.math.minInt(i64) or total > std.math.maxInt(i64)) return null;
                    vals[idx] = if (st.count == 0) .null else .{ .int = @intCast(total) };
                },
                .avg => |ci| {
                    const st = try s.reduceInts(a, ci, stats, &.{}, 0, null);
                    vals[idx] = if (st.count == 0) .null else .{ .float = @as(f64, @floatFromInt(st.sum)) / @as(f64, @floatFromInt(st.count)) };
                },
                .min_int => |ci| {
                    const st = try s.reduceInts(a, ci, stats, &.{}, 0, null);
                    vals[idx] = if (st.count == 0) .null else .{ .int = st.min };
                },
                .max_int => |ci| {
                    const st = try s.reduceInts(a, ci, stats, &.{}, 0, null);
                    vals[idx] = if (st.count == 0) .null else .{ .int = st.max };
                },
                .count_int => |ci| vals[idx] = .{ .int = @intCast((try s.reduceInts(a, ci, stats, &.{}, 0, null)).count) },
            }
        }
        const rows = try a.alloc([]db.Value, 1);
        rows[0] = vals;
        return .{ .names = spec.names, .rows = rows };
    }

    fn fastIntHistogram(s: Source, a: Alloc, stmt: sql.Stmt) !?RowSet {
        // Zone-map pruning retains whole groups and stable IDs. Only a
        // row selection would invalidate the full-page histogram.
        for (s.groups) |g| if (g.pick != null) return null;
        if (stmt != .select) return null;
        const sel = stmt.select;
        if (sel.distinct or sel.join != null or sel.union_all != null or sel.extra_from.len != 0 or
            sel.from == null or sel.from.? != .table or
            sel.having != null or sel.offset != null or sel.with_ties) return null;
        if (sel.grouping_sets or sel.alias_cols.len != 0 or sel.limit != null or sel.items.len == 0 or sel.order_by.len > 1) return null;
        const scalar = sel.group_by.len == 0;
        if (sel.group_by.len > 1 or (scalar and (sel.where == null or sel.order_by.len != 0 or sel.items.len != 1))) return null;
        const filter = if (sel.where != null) try Plan.init(a, s, sel) orelse return null else null;
        if (filter) |f| if (f.residual != null or f.filters.items.len == 0) return null;
        const ci = if (scalar) filter.?.filters.items[0].ci else colIndex(s.cols, colName(sel.group_by[0]) orelse return null) orelse return null;
        if (s.cols[ci].kind != .int) return null;
        const start: usize = if (scalar) 0 else 1;
        if (sel.items.len <= start or sel.items.len > start + 2) return null;
        if (!scalar and !std.ascii.eqlIgnoreCase(colName(sel.items[0].expr) orelse return null, s.cols[ci].name)) return null;
        var terms = sel.*;
        terms.items = sel.items[start..];
        terms.group_by = &.{};
        terms.where = null;
        terms.order_by = &.{};
        const spec = parseScalarAgg(s, &terms, a) orelse return null;
        var sum: ?usize = null;
        var count_name: ?[]const u8 = null;
        for (spec.terms, spec.names) |term, name| switch (term) {
            .count_star => count_name = name,
            .sum => |v| {
                if (scalar or v.offset != 0 or sum != null) return null;
                sum = v.ci;
            },
            else => return null,
        };
        var by_count = false;
        if (sel.order_by.len > 0) {
            const order = sel.order_by[0];
            const e = order.expr;
            if (colName(e)) |name| {
                if (std.ascii.eqlIgnoreCase(name, sel.items[0].alias orelse s.cols[ci].name)) {
                    if (order.desc) return null;
                } else if (count_name != null and std.ascii.eqlIgnoreCase(name, count_name.?)) {
                    by_count = true;
                } else return null;
            } else if (e.* == .call and e.call.star and std.ascii.eqlIgnoreCase(e.call.name, "count") and count_name != null) {
                by_count = true;
            } else return null;
            if (by_count and !order.desc) return null;
        }
        // A predicate on the grouping key alone can filter bins after reduction.
        const key_filter = if (filter) |f| if (f.filters.items.len == 1 and f.filters.items[0].ci == ci) f.filters.items[0].predicate else null else null;
        const fold = if (key_filter) |k| k == .int or k == .compare else false;
        if ((!fold or sum != null) and std.c.getenv("ZHDB_NO_DIRECT_AGG") != null) return null;
        if (scalar and !fold) return null;
        const st = try s.histogram(a, ci, sum, if (fold) null else filter) orelse return null;
        const Out = struct { key: i64, count: u64 };
        var list: std.ArrayList(Out) = .empty;
        defer list.deinit(a);
        var total: u64 = 0;
        for (st.counts, 0..) |cnt, idx| {
            if (cnt == 0) continue;
            const v = st.lo + @as(i64, @intCast(idx));
            if (fold) switch (key_filter.?) {
                .int => |lit| if (v != lit) continue,
                .compare => |cmp| if (!intCmp(v, cmp.op, cmp.value)) continue,
                else => unreachable,
            };
            if (scalar) {
                total += cnt;
                continue;
            }
            try list.append(a, .{ .key = v, .count = cnt });
        }
        if (scalar) try list.append(a, .{ .key = st.lo, .count = total });
        if (by_count) std.mem.sort(Out, list.items, {}, struct {
            fn lt(_: void, x: Out, y: Out) bool {
                if (x.count != y.count) return x.count > y.count;
                return x.key < y.key;
            }
        }.lt);
        const names = try a.alloc([]const u8, sel.items.len);
        if (!scalar) names[0] = sel.items[0].alias orelse s.cols[ci].name;
        @memcpy(names[start..], spec.names);
        const rows = try a.alloc([]db.Value, list.items.len);
        for (list.items, 0..) |o, idx| {
            const row = try a.alloc(db.Value, names.len);
            if (!scalar) row[0] = .{ .int = o.key };
            for (spec.terms, row[start..]) |term, *value| {
                if (term == .count_star) {
                    value.* = .{ .int = @intCast(o.count) };
                } else {
                    const bin = st.sums.?[@intCast(o.key - st.lo)];
                    value.* = if (bin.valid) .{ .int = std.math.cast(i64, bin.total) orelse return null } else .null;
                }
            }
            rows[idx] = row;
        }
        return .{ .names = names, .rows = rows };
    }

    fn globalDict(s: Source, ci: usize, a: Alloc) !?GlobalDict {
        if (s.subset_mode or s.groups.len == 0 or s.groups[0].pick != null) return null;
        const frame = s.dictionaries[ci] orelse return null;
        const buf = try a.alloc(u8, frame.raw);
        try c.zstdDecompressInto(buf, frame.data);
        var r = Reader{ .rest = buf };
        const n: usize = try r.read(u32);
        if (n == 0 or n > s.rows or n + 1 > r.rest.len / 4) return error.BadSnapshot;
        const offsets = try a.alloc(u32, n + 1);
        for (offsets, 0..) |*v, i| {
            v.* = try r.read(u32);
            if (if (i == 0) v.* != 0 else v.* < offsets[i - 1]) return error.BadSnapshot;
        }
        const data = try r.take(offsets[n]);
        const starts = try r.take(4 * (s.groups.len + 1));
        if (GlobalDict.at(starts, 0) != 0 or @as(usize, GlobalDict.at(starts, s.groups.len)) * 4 != r.rest.len) return error.BadSnapshot;
        return .{ .offsets = offsets, .bytes = @constCast(data), .starts = starts, .ids = r.rest };
    }

    /// COUNT(*) with one case-sensitive `col LIKE 'literal'` predicate can be
    /// answered from each group's local dictionary: evaluate the pattern once
    /// per dictionary entry, then count the matching codes. This avoids
    /// interning every URL/Referer into the global dictionary.
    fn scanGroups(ctx: anytype, workers: usize) !void {
        const Scan = struct {
            work: @TypeOf(ctx),
            next: std.atomic.Value(usize) = .init(0),
            err: std.atomic.Value(u16) = .init(0),
            fn run(self: *@This()) void {
                var scratch = std.ArrayList(u8).empty;
                defer scratch.deinit(std.heap.page_allocator);
                while (true) {
                    const gi = self.next.fetchAdd(1, .monotonic);
                    if (gi >= self.work.s.groups.len) return;
                    self.work.one(gi, &scratch) catch |e| {
                        self.err.store(@intFromError(e), .release);
                        return;
                    };
                }
            }
        };
        var scan = Scan{ .work = ctx };
        pool.drain(@min(workers, ctx.s.groups.len), &scan, Scan.run);
        const ec = scan.err.load(.acquire);
        if (ec != 0) return @errorFromInt(ec);
    }

    fn fastCountLike(s: Source, a: Alloc, stmt: sql.Stmt) !?u64 {
        if (std.c.getenv("ZHDB_NO_FASTLIKE") != null) return null;
        if (stmt != .select) return null;
        const sel = stmt.select;
        if (sel.join != null or sel.union_all != null or sel.extra_from.len != 0 or sel.from == null or sel.from.? != .table or
            sel.group_by.len != 0 or sel.order_by.len != 0 or sel.having != null or sel.limit != null or sel.offset != null or
            sel.distinct or sel.items.len != 1) return null;
        const e = sel.items[0].expr;
        if (e.* != .call or !std.ascii.eqlIgnoreCase(e.call.name, "count") or !(e.call.star or e.call.args.len == 0) or e.call.distinct) return null;
        const w = sel.where orelse return null;
        if (w.* != .like) return null;
        const l = w.like;
        if (l.negated or l.ci or l.similar or l.escape != '\\' or l.operand.* != .column or l.pattern.* != .string) return null;
        var ci: ?usize = null;
        for (s.cols, 0..) |col, i| if (col.kind == .str and std.ascii.eqlIgnoreCase(col.name, l.operand.column)) {
            ci = i;
            break;
        };
        const cidx = ci orelse return null;
        if (cachedCol(s, cidx)) return null;
        const pat = l.pattern.string;
        const ckey = mixKeyBytes(mixKey(mixKey(0x434c4b31, @intCast(cidx)), @intCast(pat.len)), pat);
        if (!s.subset_mode) if (s.top_cache) |tc| {
            if (tc.getCount(ckey)) |cnt| return cnt;
        };
        // Streaming a column larger than the cache should not crowd out the
        // working set or allocate a fresh decoded buffer per row group.
        var raw_bytes: usize = 0;
        for (s.groups) |g| raw_bytes += g.blocks[cidx].raw;
        const global = try s.globalDict(cidx, a);
        const matched = try a.alloc(bool, if (global) |d| d.offsets.len - 1 else 0);
        if (global) |d| for (matched, 0..) |*m, id| {
            m.* = fastLike(d.value(id), pat);
        };
        const Ctx = struct {
            s: Source,
            ci: usize,
            cacheable: bool,
            global: ?GlobalDict,
            matched: []const bool,
            pat: []const u8,
            total: *std.atomic.Value(u64),
            fn one(self: *@This(), gi: usize, scratch: *std.ArrayList(u8)) !void {
                const g = self.s.groups[gi];
                const pa = std.heap.page_allocator;
                const decode_start = Profile.start(self.s.prof);
                if (self.global) |d| {
                    const page = try Page.lengths(g, self.ci, pa, scratch, self.s.block_cache);
                    Profile.end(self.s.prof, .decode, decode_start);
                    const map = try d.local(g.id, page.ndv);
                    const flags = try pa.alloc(bool, page.ndv);
                    defer pa.free(flags);
                    for (flags, 0..) |*m, id| {
                        const global_id = GlobalDict.at(map, id);
                        if (global_id >= self.matched.len) return error.BadSnapshot;
                        m.* = self.matched[global_id];
                    }
                    const v = StrView{ .mask = null, .n = page.ndv, .offs = page.offsets, .dict = &.{}, .codes = page.values, .width = @intCast(page.width), .rows = g.rows };
                    _ = self.total.fetchAdd(try v.tally(flags, null), .monotonic);
                    return;
                }
                var views = ViewSet{ .pa = pa, .prof = self.s.prof, .cache = self.s.block_cache };
                defer views.deinit();
                const v = if (self.cacheable) try views.add(g, self.ci, null) else blk: {
                    const view = try readStrView(g, self.ci, scratch, pa);
                    Profile.end(self.s.prof, .decode, decode_start);
                    break :blk view;
                };
                const filter_start = Profile.start(self.s.prof);
                defer Profile.end(self.s.prof, .filter, filter_start);
                const matches = try pa.alloc(bool, v.n);
                defer pa.free(matches);
                try matchDictionary(v, StrPred{ .col = "", .pat = self.pat, .negated = false }, containsPattern(self.pat), matches, .{ .cache = self.s.block_cache, .key = (@as(u64, g.id) << 32) | self.ci });
                _ = self.total.fetchAdd(try v.tally(matches, null), .monotonic);
            }
        };
        var total = std.atomic.Value(u64).init(0);
        var ctx = Ctx{ .cacheable = if (s.block_cache) |bc| raw_bytes <= bc.capacity else false, .global = global, .matched = matched, .s = s, .ci = cidx, .pat = pat, .total = &total };
        try scanGroups(&ctx, pool.count(s.groups.len));
        const tot = total.load(.acquire);
        if (!s.subset_mode) if (s.top_cache) |tc| tc.putCount(ckey, tot);
        return tot;
    }

    /// GROUP BY one string column with COUNT(*), string MIN, and COUNT(DISTINCT
    /// int), filtered by LIKE / NOT LIKE and `group <> ''`. Predicate evaluation,
    /// grouping, MIN, and DISTINCT all start from each row group's local
    /// dictionary; only the per-group result is merged into the shared
    /// dictionary. High-cardinality payload columns never become global columns.
    fn fastTopStr(s: Source, a: Alloc, stmt: sql.Stmt) !?RowSet {
        if (stmt != .select) return null;
        const spec = parseTopStr(stmt.select) orelse return null;
        const ci = colIndex(s.cols, spec.col) orelse return null;
        if (s.cols[ci].kind != .str) return null;
        const ca = std.heap.c_allocator;
        const k = spec.limit;
        // Each known nonempty bound represents at least one valid row.
        // Keep all unknown pages, plus the best K known pages (ties interchangeable).
        const PageBound = struct {
            gi: usize,
            best: ?[]const u8 = null,
            fn lt(desc: bool, x: @This(), y: @This()) bool {
                return if (x.best) |t| y.best != null and topStrBetter(desc, t, y.best.?) else y.best != null;
            }
        };
        var pages = try a.alloc(PageBound, s.groups.len);
        var known: usize = 0;
        for (s.groups, pages, 0..) |g, *page, gi| {
            page.* = .{ .gi = gi };
            const cache = s.block_cache orelse continue;
            const key = (@as(u64, g.id) << 32) | ci;
            const bounds = cache.get(key | 0x80020000) orelse continue;
            const raw = cache.get(key) orelse continue;
            const v = try strViewOf(raw, g.rows, g.blocks[ci]);
            const id = std.mem.bytesAsValue([2]u32, bounds[0..8])[@intFromBool(spec.desc)];
            if (id == v.n) continue;
            page.best = v.str(id);
            known += 1;
        }
        if (known > k) {
            std.sort.heap(PageBound, pages, spec.desc, PageBound.lt);
            pages = pages[0 .. pages.len - known + k];
        }
        const T = pool.count(pages.len);
        const Team = struct {
            top: std.ArrayList(TopStrEntry) = .empty,
            cs: std.ArrayList(u32) = .empty,
        };
        const teams = try ca.alloc(Team, T);
        defer ca.free(teams);
        for (teams) |*w| w.* = .{};
        defer for (teams) |*w| {
            for (w.top.items) |e| ca.free(e.s);
            w.top.deinit(ca);
            w.cs.deinit(ca);
        };

        const Pass = struct {
            s: Source,
            ci: usize,
            spec: TopStrSpec,
            teams: []Team,
            pages: []PageBound,
            next: std.atomic.Value(usize) = .init(0),

            fn run(self: *@This(), ti: usize) !void {
                const team = &self.teams[ti];
                while (true) {
                    const index = self.next.fetchAdd(1, .monotonic);
                    if (index >= self.pages.len) break;
                    const gi = self.pages[index].gi;
                    var views = ViewSet{ .cache = self.s.block_cache, .pa = std.heap.page_allocator, .prof = self.s.prof };
                    defer views.deinit();
                    const v = try views.add(self.s.groups[gi], self.ci, null);
                    // Dictionary zone map: nonempty extrema, independent of order and limit.
                    const key = (@as(u64, self.s.groups[gi].id) << 32) | self.ci;
                    const cache = self.s.block_cache;
                    const build = self.pages[index].best == null and cache != null and cache.?.get(key) != null;
                    var ids = [2]u32{ @intCast(v.n), @intCast(v.n) };
                    try team.cs.resize(ca, v.n);
                    _ = try v.tally(team.cs.items, null);
                    for (team.cs.items, 0..) |cnt, code| {
                        if (cnt == 0) continue;
                        const t = v.str(code);
                        if (t.len == 0) continue;
                        if (build) inline for (0..2) |j| {
                            if (ids[j] == v.n or topStrBetter(j != 0, t, v.str(ids[j]))) ids[j] = @intCast(code);
                        };
                        try topStrAdd(ca, &team.top, self.spec.limit, self.spec.desc, t, cnt);
                    }
                    if (build) cache.?.store(key | 0x80020000, std.mem.asBytes(&ids));
                }
            }
        };
        var pass = Pass{ .s = s, .ci = ci, .spec = spec, .teams = teams, .pages = pages };
        try c.Table.parallelFor(s.rows, T, &pass, Pass.run);

        // Equal candidates can emit their multiplicities independently.
        var cands: std.ArrayList(TopStrEntry) = .empty;
        defer cands.deinit(ca);
        for (teams) |*w| try cands.appendSlice(ca, w.top.items);
        std.sort.heap(TopStrEntry, cands.items, spec.desc, struct {
            fn lt(desc: bool, x: TopStrEntry, y: TopStrEntry) bool {
                return topStrBetter(desc, x.s, y.s);
            }
        }.lt);

        const names = try a.alloc([]const u8, 1);
        names[0] = spec.alias;
        var rows: std.ArrayList([]db.Value) = .empty;
        for (cands.items) |cand| {
            if (rows.items.len == k) break;
            var left = @min(cand.count, k - rows.items.len);
            while (left > 0) : (left -= 1) {
                const row = try a.alloc(db.Value, 1);
                row[0] = .{ .text = try a.dupe(u8, cand.s) };
                try rows.append(a, row);
            }
        }
        return .{ .names = names, .rows = try rows.toOwnedSlice(a) };
    }

    fn fastCompositeAgg(s: Source, a: Alloc, stmt: sql.Stmt) !?RowSet {
        if (stmt != .select) return null;
        const spec = parseCompositeAgg(s, stmt.select, a) orelse return null;
        for (s.groups) |g| {
            for (spec.g_int) |ci| if (g.blocks[ci].mask) return null;
            if (g.blocks[spec.case_ci].mask or g.blocks[spec.other_ci].mask) return null;
        }
        var ckey = mixKey(0x43414747, @intCast(spec.g_int[0]));
        ckey = mixKey(ckey, @intCast(spec.g_int[1]));
        ckey = mixKey(ckey, @intCast(spec.g_int[2]));
        ckey = mixKey(ckey, @intCast(spec.case_ci));
        ckey = mixKey(ckey, @intCast(spec.other_ci));
        ckey = mixKey(ckey, spec.limit);
        ckey = mixKey(ckey, spec.offset);
        ckey = mixKey(ckey, spec.ncond);
        for (0..spec.ncond) |i| {
            ckey = mixKey(ckey, spec.cond_gi[i]);
            ckey = mixKey(ckey, @bitCast(spec.cond_val[i]));
        }
        ckey = mixKeyBytes(ckey, spec.else_lit);
        for (spec.int_preds) |pr| {
            ckey = mixKey(ckey, @intCast(pr.ci));
            ckey = mixKey(ckey, @backingInt(pr.op));
            ckey = mixKey(ckey, @bitCast(pr.val));
        }
        for (spec.str_preds) |pr| {
            ckey = mixKey(ckey, @intCast(pr.ci));
            ckey = mixKey(ckey, @backingInt(pr.op));
            ckey = mixKeyBytes(ckey, pr.lit);
        }
        ckey = mixKey(ckey, sourceGroupKey(s));
        if (s.top_cache) |tc| {
            if (try tc.getRows(ckey, a)) |rs| return rs;
        }
        // A snapshot contains at most maxInt(u32) rows.
        // Partition entries stop moving before the maps borrow their keys.
        const Key = struct {
            ints: [3]i64,
            src: []const u8,
            dst: []const u8,
            digest: u64,
            fn order(x: *const @This(), y: *const @This()) std.math.Order {
                // Preserve the old bytewise order of little-endian fields and lengths.
                for (x.ints, y.ints) |a1, b1| if (a1 != b1) return std.math.order(@byteSwap(@as(u64, @bitCast(a1))), @byteSwap(@as(u64, @bitCast(b1))));
                inline for (.{ "src", "dst" }) |name| {
                    const a1 = @field(x, name);
                    const b1 = @field(y, name);
                    if (a1.len != b1.len) return std.math.order(@byteSwap(@as(u32, @intCast(a1.len))), @byteSwap(@as(u32, @intCast(b1.len))));
                    const ord = std.mem.order(u8, a1, b1);
                    if (ord != .eq) return ord;
                }
                return .eq;
            }
        };
        const Context = struct {
            pub fn hash(_: @This(), x: *const Key) u64 {
                return x.digest;
            }
            pub fn eql(_: @This(), x: *const Key, y: *const Key) bool {
                return x.digest == y.digest and x.order(y) == .eq;
            }
        };
        const Shard = MapShard(std.HashMap(*const Key, u32, Context, 80));
        const pa = std.heap.page_allocator;
        const NSH = 64;
        const shards = try Shard.init(NSH);
        defer Shard.deinit(shards);

        const Worker = struct {
            s: Source,
            spec: CompositeSpec,
            next: *std.atomic.Value(usize),
            err: *std.atomic.Value(u16),
            sbufs: [3]std.ArrayList(u8),
            selrows: std.ArrayList(u32) = .empty,
            ibuf: std.ArrayList(u8) = .empty,
            local_arena: std.heap.ArenaAllocator,
            partitions: [NSH]std.ArrayList(struct { key: Key, count: u32 = 1 }) = @splat(.empty),
            fn run(w: *@This()) void {
                defer {
                    for (&w.sbufs) |*b| b.deinit(pa);
                    w.selrows.deinit(pa);
                    w.ibuf.deinit(pa);
                }
                while (true) {
                    const gi = w.next.fetchAdd(1, .monotonic);
                    if (gi >= w.s.groups.len) break;
                    w.one(w.s.groups[gi]) catch |e| {
                        w.err.store(@intFromError(e), .release);
                        return;
                    };
                }
            }
            fn one(w: *@This(), g: Group) !void {
                // Filter on narrow columns first. Compact in place before
                // opening any grouping columns or variable-length keys.
                try w.selrows.resize(pa, g.rows);
                var views = ViewSet{ .pa = pa, .prof = w.s.prof, .cache = w.s.block_cache };
                defer views.deinit();
                w.selrows.items = try views.selectInts(g, w.selrows.items, w.spec.int_preds, null, &w.ibuf);
                if (w.selrows.items.len == 0) return;
                for (w.spec.str_preds) |pr| {
                    w.selrows.items = try views.filter(g, pr.ci, w.selrows.items, pr, &w.ibuf);
                    if (w.selrows.items.len == 0) return;
                }
                const decode_start = Profile.start(w.s.prof);
                var gviews: [3]Page = undefined;
                for (w.spec.g_int, 0..) |ci, idx|
                    gviews[idx] = try readPage(.int, w.s.block_cache, g, ci, &w.sbufs[idx], pa);
                Profile.end(w.s.prof, .decode, decode_start);
                const arena = w.local_arena.allocator();
                var rv = try views.add(g, w.spec.case_ci, w.selrows.items);
                var dv = try views.add(g, w.spec.other_ci, w.selrows.items);
                // Dense selections can retain one dictionary instead of copying keys per row.
                for ([_]*StrView{ &rv, &dv }) |v| {
                    if (v.cached or v.sparse or w.selrows.items.len < v.n) continue;
                    v.dict = try arena.dupe(u8, v.dict);
                    v.cached = true;
                }

                const hash_start = Profile.start(w.s.prof);
                defer Profile.end(w.s.prof, .hash, hash_start);
                // Local codes only identify strings within this page.
                const LocalHit = struct { ints: [3]i64, src: usize, dst: usize, part: usize, index: usize };
                var recent: [1024]?LocalHit = @splat(null);
                const reserve = w.selrows.items.len / NSH;
                for (&w.partitions) |*part| try part.ensureUnusedCapacity(arena, reserve);
                for (w.selrows.items) |row| {
                    var values: [3]i64 = undefined;
                    for (&values, &gviews) |*value, *v| value.* = v.integer(row);
                    const sid: usize = for (0..w.spec.ncond) |j| {
                        if (values[w.spec.cond_gi[j]] != w.spec.cond_val[j]) break rv.n;
                    } else blk: {
                        const code = rv.code(row);
                        if (code >= rv.n) return error.BadSnapshot;
                        break :blk code;
                    };
                    const id = dv.code(row);
                    if (id >= dv.n) return error.BadSnapshot;
                    const slot = &recent[id % recent.len];
                    if (slot.*) |hit| {
                        if (hit.dst == id and hit.src == sid and hit.ints[0] == values[0] and hit.ints[1] == values[1] and hit.ints[2] == values[2]) {
                            w.partitions[hit.part].items[hit.index].count += 1;
                            continue;
                        }
                    }
                    const src = if (sid == rv.n) w.spec.else_lit else rv.str(sid);
                    const dst = dv.str(id);

                    const prefix = std.hash.Wyhash.hash(0, std.mem.asBytes(&values));
                    const hash = StringHash{ .value = std.hash.Wyhash.hash(std.hash.Wyhash.hash(prefix, src), dst) };
                    const key = Key{ .ints = values, .src = if (rv.cached or sid == rv.n) src else try arena.dupe(u8, src), .dst = if (dv.cached) dst else try arena.dupe(u8, dst), .digest = hash.value };
                    const pi = hash.partition(NSH);
                    const part = &w.partitions[pi];
                    slot.* = .{ .ints = values, .src = sid, .dst = id, .part = pi, .index = part.items.len };
                    try part.append(arena, .{ .key = key });
                }
            }
        };

        const nt = pool.count(s.groups.len);
        var next = std.atomic.Value(usize).init(0);
        var err = std.atomic.Value(u16).init(0);
        const workers = try pa.alloc(Worker, nt);
        defer pa.free(workers);
        for (0..nt) |ti| {
            workers[ti] = .{ .s = s, .spec = spec, .next = &next, .err = &err, .sbufs = @splat(.empty), .local_arena = std.heap.ArenaAllocator.init(pa) };
        }
        defer for (workers) |*worker| worker.local_arena.deinit();
        pool.drain(nt, workers, Worker.run);
        const ec = err.load(.acquire);
        if (ec != 0) return @errorFromInt(ec);

        // Each partition has one writer. Borrow immutable keys instead of
        // locking and copying variable-length data for every distinct group.
        const Merge = struct {
            workers: []Worker,
            shards: []Shard,
            fn combine(m: @This(), i: usize) anyerror!void {
                const map = &m.shards[i].map;
                var n: u64 = 0;
                for (m.workers) |*w| n += w.partitions[i].items.len;
                if (n == 0) return;
                if (n < 1 << 30) try map.ensureTotalCapacity(@intCast(n));
                for (m.workers) |*w| {
                    for (w.partitions[i].items) |*e| {
                        const slot = if (n < 1 << 30) map.getOrPutAssumeCapacity(&e.key) else try map.getOrPut(&e.key);
                        if (!slot.found_existing) slot.value_ptr.* = 0;
                        slot.value_ptr.* += e.count;
                    }
                }
            }
        };
        const merge_start = Profile.start(s.prof);
        try c.Table.parallelFor(s.rows, NSH, Merge{ .workers = workers, .shards = shards }, Merge.combine);
        Profile.end(s.prof, .merge, merge_start);
        const Out = struct {
            key: *const Key,
            count: u64,
            fn item(key: *const Key, value: *u32, _: bool) @This() {
                return .{ .key = key, .count = value.* };
            }
        };
        const reduction = Profile.start(s.prof);
        const winners = try CountTop(Out).collect(a, spec.limit + spec.offset, shards, false);
        Profile.end(s.prof, .merge, reduction);
        const start = @min(spec.offset, winners.len);
        const n = winners.len - start;
        const rows = try a.alloc([]db.Value, n);
        for (winners[start..], 0..) |o, idx| {
            const row = try a.alloc(db.Value, 6);
            const key = o.key;
            for (key.ints, 0..) |v, j| row[j] = .{ .int = v };
            row[3] = .{ .text = try a.dupe(u8, key.src) };
            row[4] = .{ .text = try a.dupe(u8, key.dst) };
            row[5] = .{ .int = @intCast(o.count) };
            rows[idx] = row;
        }
        const rs = RowSet{ .names = spec.names, .rows = rows };
        if (s.top_cache) |tc| tc.putRows(ckey, rs);
        return rs;
    }

    // Partition borrowed dictionary IDs in bounded batches. After the scan
    // barrier each shard has one writer, and no view outlives its input.
    fn partitionStrings(s: Source, ci: usize, shards: anytype, comptime transformed: bool, transform: ?RegexTransform, mapping: ?Translation) !void {
        const pa = std.heap.page_allocator;
        const Pair = if (transformed) RegexPair else CountPair;
        const Lane = struct {
            buf: std.ArrayList(u8) = .empty,
            key_arena: std.heap.ArenaAllocator,
            counts: std.ArrayList(u32) = .empty,
            lists: [64]std.ArrayList(Pair) = @splat(.empty),
            view: StrView = undefined,
        };
        const Batch = struct {
            groups: []const Group,
            ci: usize,
            lanes: []Lane,
            mapping: ?Translation,
            shards: @TypeOf(shards),
            transform: ?RegexTransform,
            blocks: ?*BlockCache,
            prof: ?*Profile,

            fn scan(b: @This(), i: usize) anyerror!void {
                const lane = &b.lanes[i];
                _ = lane.key_arena.reset(.retain_capacity);
                const t = Profile.start(b.prof);
                const g = b.groups[i];
                const page_key = (@as(u64, g.id) << 32) | b.ci;
                const block = g.blocks[b.ci];
                const v = blk: {
                    if (b.blocks) |bc| if (bc.get(page_key)) |raw| {
                        var cached = try strViewOf(raw, g.rows, block);
                        cached.cached = true;
                        break :blk cached;
                    };
                    const view = try readStrView(g, b.ci, &lane.buf, pa);
                    if (b.blocks) |bc| bc.store(page_key, lane.buf.items);
                    break :blk view;
                };
                lane.view = v;
                Profile.end(b.prof, .decode, t);
                const h0 = Profile.start(b.prof);
                try lane.counts.resize(pa, v.n);
                _ = try v.tally(lane.counts.items, null);
                Profile.end(b.prof, .tally, h0);
                const h1 = Profile.start(b.prof);
                defer Profile.end(b.prof, .hash, h1);
                for (&lane.lists) |*list| list.clearRetainingCapacity();
                // A collision emits another partial group. The shard merges all
                // contributions with exact string comparisons.
                var recent: [4096]u32 = undefined;
                if (transformed) @memset(&recent, 0);
                const program = if (transformed) b.transform.?.re.prefixProgram(b.transform.?.replacement) else null;
                var clean_end: usize = 0;
                var prefix: []const u8 = "";
                var shard: usize = undefined;
                var index: usize = undefined;
                for (lane.counts.items, 0..) |cnt, id| {
                    if (cnt == 0) continue;
                    const text = v.str(id);
                    if (transformed) {
                        if (text.len == 0) continue;
                        const tr = b.transform.?;
                        const acc = blk: {
                            // Dictionary offsets increase. Only values containing a newline
                            // need the full matcher, even on a mixed page.
                            const end = @intFromPtr(text.ptr) - @intFromPtr(v.dict.ptr) + text.len;
                            if (program != null and end > clean_end) {
                                const start = end - text.len;
                                const limit = @min(v.dict.len, end + 16384);
                                clean_end = std.mem.indexOfScalarPos(u8, v.dict[0..limit], start, '\n') orelse limit;
                            }
                            const linear = if (end <= clean_end) program else null;
                            if (linear != null and prefix.len != 0 and std.mem.startsWith(u8, text, prefix)) break :blk &lane.lists[shard].items[index].acc;
                            const key = if (linear) |ops| regex_compiled.Regex.capturePrefix(ops, text) orelse text else (try tr.re.replaceView(lane.key_arena.allocator(), text, tr.replacement)) orelse text;
                            const hash = StringHash.init(key);
                            const bucket = hash.partition(recent.len);
                            const list = &lane.lists[bucket % lane.lists.len];
                            const slot = &recent[bucket];
                            if (slot.* == 0 or hash.value != list.items[slot.* - 1].hash.value or !std.mem.eql(u8, key, list.items[slot.* - 1].key)) {
                                try list.append(pa, .{ .key = key, .hash = hash });
                                slot.* = @intCast(list.items.len);
                            }
                            if (linear != null and key.len < text.len) {
                                prefix = text[0 .. @intFromPtr(key.ptr) - @intFromPtr(text.ptr) + key.len + 1];
                                shard = bucket % lane.lists.len;
                                index = slot.* - 1;
                            }
                            break :blk &list.items[slot.* - 1].acc;
                        };
                        acc.count += cnt;
                        acc.sum += @as(u64, cnt) * text.len;
                        if (acc.extremum.len == 0 or byteOrder(text, acc.extremum) == tr.order) acc.extremum = text;
                    } else {
                        const h: u32 = @truncate(std.hash.Wyhash.hash(0, text));
                        try lane.lists[h >> 26].append(pa, .{ .code = @intCast(id), .count = cnt, .hash = h });
                    }
                }
            }

            fn merge(b: @This(), si: usize) anyerror!void {
                const t = Profile.start(b.prof);
                defer Profile.end(b.prof, .merge, t);
                const sh = &b.shards[si];
                for (b.lanes, b.groups) |*lane, g| {
                    const list = lane.lists[si].items;
                    if (!transformed) {
                        try sh.addBatch(lane.view, list, b.mapping, g.id);
                        continue;
                    }
                    const a = sh.arena.allocator();
                    for (list) |pair| {
                        const gop = try sh.map.getOrPutAdapted(pair.key, pair.hash);
                        if (!gop.found_existing) {
                            // Captured slices can outlive the lane only on immutable pages.
                            const dict = lane.view.dict;
                            const borrowed = lane.view.cached and @intFromPtr(pair.key.ptr) -% @intFromPtr(dict.ptr) < dict.len;
                            gop.key_ptr.* = if (borrowed) pair.key else try a.dupe(u8, pair.key);
                            gop.value_ptr.* = .{};
                        }
                        const acc = gop.value_ptr;
                        acc.count += pair.acc.count;
                        acc.sum += pair.acc.sum;
                        const m = pair.acc.extremum;
                        if (acc.extremum.len == 0 or byteOrder(m, acc.extremum) == b.transform.?.order) acc.extremum = if (lane.view.cached) m else try a.dupe(u8, m);
                    }
                }
            }
        };
        // Allow work stealing across transformed pages of varying cardinality.
        const lanes = try pa.alloc(Lane, @min(s.groups.len, pool.count(s.groups.len) * (if (transformed) @as(usize, 2) else 1)));
        defer pa.free(lanes);
        for (lanes) |*lane| lane.* = .{ .key_arena = std.heap.ArenaAllocator.init(pa) };
        defer for (lanes) |*lane| {
            lane.buf.deinit(pa);
            lane.key_arena.deinit();
            lane.counts.deinit(pa);
            for (&lane.lists) |*list| list.deinit(pa);
        };
        // Start the heaviest expressions first within the same memory budget.
        const work = try pa.alloc(Group, if (transformed) lanes.len else 0);
        defer pa.free(work);
        var groups = s.groups;
        while (groups.len != 0) {
            const n = @min(groups.len, lanes.len);
            if (transformed) {
                @memcpy(work[0..n], groups[0..n]);
                std.mem.sort(Group, work[0..n], ci, struct {
                    fn larger(col: usize, x: Group, y: Group) bool {
                        return x.blocks[col].raw > y.blocks[col].raw;
                    }
                }.larger);
            }
            const batch = Batch{ .blocks = if (transformed) s.block_cache else null, .transform = transform, .mapping = mapping, .groups = if (transformed) work[0..n] else groups[0..n], .ci = ci, .lanes = lanes[0..n], .shards = shards, .prof = s.prof };
            const scan = Profile.start(s.prof);
            try c.Table.parallelFor(s.rows, n, batch, Batch.scan);
            Profile.end(s.prof, .scan_wall, scan);
            const merge = Profile.start(s.prof);
            try c.Table.parallelFor(s.rows, shards.len, batch, Batch.merge);
            Profile.end(s.prof, .merge_wall, merge);
            groups = groups[n..];
        }
    }

    // Skip batches below the current threshold, including unused canonical slots.
    fn nextCount(counts: []const u32, start: usize, floor: u32) ?usize {
        var i = start;
        while (i + 16 <= counts.len) : (i += 16) {
            const batch: @Vector(16, u32) = counts[i..][0..16].*;
            if (@reduce(.Max, batch) >= floor) break;
        }
        while (i < counts.len) : (i += 1) if (counts[i] >= floor) return i;
        return null;
    }

    fn translatedTop(s: Source, a: Alloc, spec: StrTopSpec, mapping: Translation) !?RowSet {
        const pa = std.heap.page_allocator;
        const totals = try pa.alloc(u32, mapping.ids.len);
        defer pa.free(totals);
        @memset(totals, 0);
        const Scan = struct {
            groups: []Group,
            ci: usize,
            cache: ?*BlockCache,
            map: Translation,
            counts: []u32,
            fn run(ctx: @This(), gi: usize) anyerror!void {
                var buf: std.ArrayList(u8) = .empty;
                defer buf.deinit(pa);
                const g = ctx.groups[gi];
                const page = try Page.lengths(g, ctx.ci, pa, &buf, ctx.cache);
                const ids = ctx.map.slots(gi);
                if (page.ndv > ids.len) return error.BadSnapshot;
                const local = try pa.alloc(u32, page.ndv);
                defer pa.free(local);
                const v = StrView{ .mask = null, .offs = page.offsets, .dict = &.{}, .codes = page.values, .width = @intCast(page.width), .n = page.ndv, .rows = g.rows };
                _ = try v.tally(local, null);
                for (local, 0..) |n, id| if (n != 0) {
                    _ = @atomicRmw(u32, &ctx.counts[ids[id]], .Add, n, .monotonic);
                };
            }
        };
        try c.Table.parallelFor(s.rows, s.groups.len, Scan{ .groups = s.groups, .ci = spec.str_ci, .cache = s.block_cache, .map = mapping, .counts = totals }, Scan.run);
        // Find the kth count, retaining all ties for an exact lexical comparison.
        const Out = struct { key: []const u8, count: u64 };
        var cutoff = try CountTop(Out).init(a, spec.limit);
        var floor: u32 = 1;
        var pos: usize = 0;
        while (nextCount(totals, pos, floor)) |id| {
            pos = id + 1;
            cutoff.offer(.{ .key = "", .count = totals[id] });
            if (cutoff.heap.count() == spec.limit) floor = @as(u32, @intCast(cutoff.heap.items[0].count)) +| 1;
        }
        if (cutoff.heap.count() == spec.limit) floor = @intCast(cutoff.heap.items[0].count);
        var top = try CountTop(Out).init(a, spec.limit);
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(pa);
        var candidates: usize = 0;
        for (s.groups, 0..) |g, gi| {
            const counts = totals[mapping.starts[gi]..mapping.starts[gi + 1]];
            var ids: std.ArrayList(u32) = .empty;
            pos = 0;
            while (nextCount(counts, pos, floor)) |id| {
                pos = id + 1;
                candidates += 1;
                if (candidates > 2 * spec.limit + 64) return null;
                try ids.append(a, @intCast(id));
            }
            if (ids.items.len == 0) continue;
            const page = try Page.gather(true, g, spec.str_ci, ids.items, pa, &buf, s.block_cache);
            for (ids.items) |id| {
                if (id >= page.ndv) return error.BadSnapshot;
                top.offer(.{ .key = try a.dupe(u8, try page.string(id)), .count = counts[id] });
            }
        }
        return try emitCounts(a, spec, top.finish());
    }

    fn fastStrTop(s: Source, a: Alloc, stmt: sql.Stmt) !?RowSet {
        if (stmt != .select) return null;
        const spec = parseStrTop(s, stmt.select, a) orelse return null;
        // Null is a separate SQL group, not an empty string dictionary key.
        for (s.groups) |g| if (g.blocks[spec.str_ci].mask) return null;
        const ukey = mixKey(mixKey(mixKey(0x55524c54, @intCast(spec.str_ci)), spec.limit), @intFromBool(spec.prefix_const));
        if (!s.subset_mode) if (s.top_cache) |tc| {
            if (try tc.getRows(ukey, a)) |rs| return rs;
        };
        const pa = std.heap.page_allocator;
        const NSH: usize = 64;
        const StrEntry = struct { off: u32, len: u32, hash: u32, count: u32, canonical: u32 };
        const Shard = struct {
            tab: []u32 = &.{},
            mask: usize = 0,
            entries: std.ArrayList(StrEntry) = .empty,
            bytes: std.ArrayList(u8) = .empty,
            // The entry index always fits in the low log2(capacity)
            // bits. Store a hash fingerprint in the unused upper bits to
            // reject most collisions before touching the entries array.
            fn slotValue(hash: u32, index: usize, mask: usize) u32 {
                return @intCast((@as(usize, hash) & ~mask) | index);
            }
            fn grow(sh: *@This()) !void {
                const ncap: usize = if (sh.tab.len == 0) 4096 else sh.tab.len * 2;
                const nt = try pa.alloc(u32, ncap);
                @memset(nt, 0);
                const nmask = ncap - 1;
                for (sh.entries.items, 0..) |e, idx| {
                    var slot = @as(usize, e.hash) & nmask;
                    while (nt[slot] != 0) slot = (slot + 1) & nmask;
                    nt[slot] = slotValue(e.hash, idx + 1, nmask);
                }
                if (sh.tab.len > 0) pa.free(sh.tab);
                sh.tab = nt;
                sh.mask = nmask;
            }
            fn addBatch(sh: *@This(), v: StrView, list: []const CountPair, mapping: ?Translation, gi: usize) !void {
                if (mapping) |m| if (v.n > m.slots(gi).len) return error.BadSnapshot;
                for (list, 0..) |p, i| {
                    if (i + 8 < list.len and sh.tab.len != 0) {
                        const next = @as(usize, list[i + 8].hash) & sh.mask;
                        @prefetch(&sh.tab[next], .{ .rw = .read, .locality = 1, .cache = .data });
                    }
                    const text = v.str(p.code);
                    if (sh.tab.len == 0 or (sh.entries.items.len + 1) * 10 >= sh.tab.len * 7) try sh.grow();
                    var slot = @as(usize, p.hash) & sh.mask;
                    while (true) {
                        const e = sh.tab[slot];
                        if (e == 0) {
                            if (sh.bytes.items.len + text.len > std.math.maxInt(u32)) return error.BadSnapshot;
                            const off: u32 = @intCast(sh.bytes.items.len);
                            try sh.bytes.appendSlice(pa, text);
                            const id = if (mapping) |m| m.starts[gi] + p.code else 0;
                            if (mapping) |m| m.slots(gi)[p.code] = id;
                            try sh.entries.append(pa, .{ .off = off, .len = @intCast(text.len), .hash = p.hash, .count = p.count, .canonical = id });
                            sh.tab[slot] = slotValue(p.hash, sh.entries.items.len, sh.mask);
                            break;
                        }
                        if ((@as(usize, e ^ p.hash) & ~sh.mask) != 0) {
                            slot = (slot + 1) & sh.mask;
                            continue;
                        }
                        const ent = &sh.entries.items[(@as(usize, e) & sh.mask) - 1];
                        if (ent.hash == p.hash and ent.len == text.len and std.mem.eql(u8, sh.bytes.items[ent.off..][0..ent.len], text)) {
                            if (mapping) |m| m.slots(gi)[p.code] = ent.canonical;
                            ent.count += p.count;
                            break;
                        }
                        slot = (slot + 1) & sh.mask;
                    }
                }
            }
            fn deinit(sh: *@This()) void {
                if (sh.tab.len > 0) pa.free(sh.tab);
                sh.entries.deinit(pa);
                sh.bytes.deinit(pa);
                sh.* = .{};
            }
        };
        const shards = try pa.alloc(Shard, NSH);
        defer pa.free(shards);
        for (shards) |*sh| sh.* = .{};
        defer for (shards) |*sh| sh.deinit();

        var mapping: ?Translation = null;
        if (s.cache) |cache| {
            cache.lock.lockUncancelable(cache.io);
            const existing = cache.translations[spec.str_ci];
            const budget = cache.remaining;
            cache.lock.unlock(cache.io);
            if (existing) |m| {
                if (try s.translatedTop(a, spec, m)) |rs| return rs;
            } else if (s.groups.len > 1) {
                mapping = try Translation.init(s, spec.str_ci, a, budget);
            }
        }
        try s.partitionStrings(spec.str_ci, shards, false, null, mapping);
        if (mapping) |m| {
            const cache = s.cache.?;
            cache.lock.lockUncancelable(cache.io);
            defer cache.lock.unlock(cache.io);
            const size = (m.ids.len + m.starts.len) * 4;
            if (cache.translations[spec.str_ci] == null and size <= cache.remaining) {
                cache.translations[spec.str_ci] = .{ .ids = try cache.arena.dupe(u32, m.ids), .starts = try cache.arena.dupe(u32, m.starts) };
                cache.remaining -= size;
                cache.reserved -|= size;
            }
        }
        const reduction = Profile.start(s.prof);

        const Out = struct { key: []const u8, count: u64 };
        // Keys have already been merged into disjoint shards. Each shard
        // can discard all but its own K winners before the final reduction.
        const Reduce = struct {
            shards: []Shard,
            winners: []Out,
            k: usize,

            fn before(x: Out, y: Out) bool {
                if (x.count != y.count) return x.count > y.count;
                return std.mem.order(u8, x.key, y.key) == .lt;
            }
            fn insert(top: *std.ArrayList(Out), cand: Out) void {
                if (top.items.len == top.capacity) {
                    if (!before(cand, top.items[top.items.len - 1])) return;
                    top.items.len -= 1;
                }
                var pos = top.items.len;
                top.appendAssumeCapacity(cand);
                while (pos > 0 and before(cand, top.items[pos - 1])) : (pos -= 1)
                    top.items[pos] = top.items[pos - 1];
                top.items[pos] = cand;
            }
            fn run(ctx: @This(), si: usize) anyerror!void {
                const sh = ctx.shards[si];
                var top = std.ArrayList(Out).initBuffer(ctx.winners[si * ctx.k ..][0..ctx.k]);
                for (sh.entries.items) |e| {
                    if (top.items.len == ctx.k and e.count < top.items[ctx.k - 1].count) continue;
                    insert(&top, .{ .key = sh.bytes.items[e.off..][0..e.len], .count = e.count });
                }
            }
        };
        const k = spec.limit;
        const winners = try pa.alloc(Out, NSH * k);
        defer pa.free(winners);
        try c.Table.parallelFor(s.rows, NSH, Reduce{ .shards = shards, .winners = winners, .k = k }, Reduce.run);
        var top_list = std.ArrayList(Out).initBuffer(try a.alloc(Out, k));
        for (shards, 0..) |sh, si| {
            for (winners[si * k ..][0..@min(k, sh.entries.items.len)]) |cand| Reduce.insert(&top_list, cand);
        }
        Profile.end(s.prof, .merge, reduction);
        const rs = try emitCounts(a, spec, top_list.items);
        if (!s.subset_mode) if (s.top_cache) |tc| tc.putRows(ukey, rs);
        return rs;
    }

    fn emitCounts(a: Alloc, spec: StrTopSpec, items: anytype) !RowSet {
        const n = @min(spec.limit, items.len);
        const rows = try a.alloc([]db.Value, n);
        for (items[0..n], 0..) |o, idx| {
            const row = try a.alloc(db.Value, if (spec.prefix_const) 3 else 2);
            if (spec.prefix_const) {
                row[0] = .{ .int = 1 };
                row[1] = .{ .text = try a.dupe(u8, o.key) };
                row[2] = .{ .int = @intCast(o.count) };
            } else {
                row[0] = .{ .text = try a.dupe(u8, o.key) };
                row[1] = .{ .int = @intCast(o.count) };
            }
            rows[idx] = row;
        }
        return .{ .names = spec.names, .rows = rows };
    }

    fn fastGroupAgg(s: Source, a: Alloc, stmt: sql.Stmt) !?RowSet {
        if (std.c.getenv("ZHDB_NO_FASTAGG") != null) return null;
        if (stmt != .select) return null;
        const spec = parseAggSpec(stmt.select, a) orelse return null;
        const gci = colIndex(s.cols, spec.group) orelse return null;
        if (s.cols[gci].kind != .str) return null;
        if (spec.preds.len == 0 and spec.cmp_preds.len == 0 and spec.int_preds.len == 0) return null;
        var all_cached = cachedCol(s, gci);
        var only_group_filter = spec.int_preds.len == 0;
        var rejects_null = false;
        const pred_cis = try a.alloc(usize, spec.preds.len);
        for (spec.preds, 0..) |p, i| {
            const ci = colIndex(s.cols, p.col) orelse return null;
            if (s.cols[ci].kind != .str) return null;
            pred_cis[i] = ci;
            all_cached = all_cached and cachedCol(s, ci);
            only_group_filter = only_group_filter and ci == gci;
            rejects_null = rejects_null or ci == gci;
        }
        const cmp_cis = try a.alloc(usize, spec.cmp_preds.len);
        for (spec.cmp_preds, 0..) |p, i| {
            const ci = colIndex(s.cols, p.col) orelse return null;
            if (s.cols[ci].kind != .str) return null;
            cmp_cis[i] = ci;
            all_cached = all_cached and cachedCol(s, ci);
            only_group_filter = only_group_filter and ci == gci;
            rejects_null = rejects_null or ci == gci;
        }
        const int_cis = try a.alloc(usize, spec.int_preds.len);
        for (spec.int_preds, 0..) |p, i| {
            const ci = colIndex(s.cols, p.col) orelse return null;
            if (s.cols[ci].kind != .int) return null;
            int_cis[i] = ci;
            all_cached = all_cached and cachedCol(s, ci);
        }
        var min_aggs: std.ArrayList(usize) = .empty;
        var min_cis_list: std.ArrayList(usize) = .empty;
        var dist_ci: ?usize = null;
        for (spec.aggs, 0..) |agg, j| switch (agg) {
            .min_str => |name| {
                const ci = colIndex(s.cols, name) orelse return null;
                if (s.cols[ci].kind != .str) return null;
                all_cached = all_cached and cachedCol(s, ci);
                try min_aggs.append(a, j);
                try min_cis_list.append(a, ci);
            },
            .count_distinct_int => |name| {
                if (dist_ci != null) return null;
                const ci = colIndex(s.cols, name) orelse return null;
                if (s.cols[ci].kind != .int) return null;
                all_cached = all_cached and cachedCol(s, ci);
                dist_ci = ci;
            },
            .count_star => {},
        };
        if (all_cached) return null;
        // NULL keys form their own group unless a group predicate rejects them.
        if (!rejects_null) for (s.groups) |g| {
            if (g.blocks[gci].mask) return null;
        };
        // Merging a group key costs a global hash insert. Bail out when the
        // group column's local dictionaries are large enough that the normal
        // decode-and-group path is cheaper for a high-cardinality string
        // group column.
        // If full predicate pages could crowd out the grouping key, let
        // decoded pages claim the cache. Existing summaries remain usable.
        var leading_bytes: u64 = 0;
        var working_set: u64 = 0;
        var dict_bytes: u64 = 0;
        for (s.groups) |g| {
            const b = g.blocks[gci];
            if (pred_cis.len != 0) leading_bytes += g.blocks[pred_cis[0]].raw;
            working_set += b.raw;
            for (pred_cis) |ci| {
                if (ci != gci) working_set += g.blocks[ci].raw;
            }
            const base: u64 = @as(u64, g.rows) * b.width + (g.rows + 7) / 8 + 16;
            if (b.raw > base) dict_bytes += b.raw - base;
        }
        if (only_group_filter and dict_bytes > (32 << 20)) return null;
        const min_cis = min_cis_list.items;
        const nmins = min_cis.len;
        if (nmins > 16) return null;

        // Keep counts inline. Only groups with minima or non-null DISTINCT
        // inputs need variable-sized state, even when the table grows.
        const Slot = struct {
            count: u64 = 0,
            extra: ?*GroupEntry = null,
            fn cardinality(slot: @This()) usize {
                return if (slot.extra) |e| e.cardinality() else 0;
            }
        };
        const Payload = struct { mins: []const ?[]const u8, values: []const i64 };
        const Pending = struct { key: []const u8, hash: StringHash, count: u64, payload: ?*const Payload };
        const Merge = struct {
            arena: std.heap.ArenaAllocator,
            map: std.StringHashMap(Slot),
            domain: ?Domain,
            a: Alloc,
            nagg: usize,
            fn add(self: *@This(), item: Pending, cached: bool) !void {
                const gop = try self.map.getOrPutAdapted(item.key, item.hash);
                if (!gop.found_existing) {
                    gop.key_ptr.* = if (cached) item.key else try self.a.dupe(u8, item.key);
                    gop.value_ptr.* = .{};
                }
                const slot = gop.value_ptr;
                slot.count += item.count;
                const payload = item.payload orelse return;
                if (self.nagg == 0 and payload.values.len == 0) return;
                const e = slot.extra orelse blk: {
                    const state = try self.a.create(GroupEntry);
                    state.* = .{ .mins = try self.a.alloc(?[]const u8, self.nagg) };
                    @memset(state.mins, null);
                    slot.extra = state;
                    break :blk state;
                };
                try e.addValues(self.a, self.domain, payload.values);
                const mins = payload.mins;
                for (mins, 0..) |m, j| if (m) |s2| {
                    if (e.mins[j]) |old| {
                        if (std.mem.order(u8, s2, old) == .lt) e.mins[j] = try self.a.dupe(u8, s2);
                    } else e.mins[j] = try self.a.dupe(u8, s2);
                };
            }
        };

        // Keep one batch of views alive until every owner has drained it.
        const Lane = struct {
            views: ViewSet,
            selected: usize = 0,
            cached: bool = false,
            arena: std.heap.ArenaAllocator,
            lists: [32]std.ArrayList(Pending) = @splat(.empty),
            fn send(l: *@This(), item: Pending) !void {
                try l.lists[item.hash.partition(l.lists.len)].append(l.arena.allocator(), item);
            }
        };
        const Ctx = struct {
            s: Source,
            gci: usize,
            probe_first: bool,
            pred_cis: []const usize,
            preds: []const StrPred,
            cmp_cis: []const usize,
            cmps: []const CmpPred,
            int_cis: []const usize,
            ints: []const IntPred,
            min_cis: []const usize,
            nmins: usize,
            dist_ci: ?usize,
            nagg: usize,
            min_agg_idx: []const usize,
            lanes: []Lane,
            owners: []Merge,
            fn scan(ctx: @This(), i: usize) anyerror!void {
                try ctx.one(ctx.s.groups[i], &ctx.lanes[i]);
            }
            fn combine(ctx: @This(), i: usize) anyerror!void {
                const t = Profile.start(ctx.s.prof);
                defer Profile.end(ctx.s.prof, .merge, t);
                const owner = &ctx.owners[i];
                // Limit speculative growth when lanes share most of their keys.
                var largest: usize = 0;
                var total: usize = 0;
                for (ctx.lanes) |*l| {
                    const n = l.lists[i].items.len;
                    largest = @max(largest, n);
                    total += n;
                }
                const reserve = @min(total, largest * 4, 1 << 29);
                if (reserve > owner.map.count()) try owner.map.ensureTotalCapacity(@intCast(reserve));
                for (ctx.lanes) |*l| for (l.lists[i].items) |item| {
                    try owner.add(item, l.cached);
                };
            }
            fn one(self: *const @This(), g: Group, lane: *Lane) !void {
                // The previous batch has drained. Reuse small working sets only.
                _ = lane.arena.reset(.{ .retain_with_limit = 2 << 20 });
                lane.lists = @splat(.empty);
                lane.selected = 0;
                const pa = lane.arena.allocator();
                const vs = &lane.views;
                // Sparse batches only need the surviving strings until merge.
                var release = true;
                defer if (release) {
                    vs.deinit();
                    vs.n = 0;
                };
                const rows = try pa.alloc(u32, g.rows);
                var scratch: std.ArrayList(u8) = .empty;
                defer scratch.deinit(vs.pa);
                var selected = if (self.ints.len == 0) rows else try vs.selectInts(g, rows, self.ints, self.int_cis, &scratch);
                if (selected.len == 0) return;
                // Probe a positive substring before fetching other columns.
                if (self.probe_first) {
                    selected = try vs.filter(g, self.pred_cis[0], selected, self.preds[0], &scratch);
                    if (selected.len == 0) return;
                }
                for (self.cmp_cis, self.cmps) |ci, pr| {
                    selected = try vs.filter(g, ci, selected, pr, &scratch);
                    if (selected.len == 0) return;
                }
                const skip = @intFromBool(self.probe_first);
                for (self.pred_cis[skip..], self.preds[skip..]) |ci, pr| {
                    selected = try vs.filter(g, ci, selected, pr, &scratch);
                    if (selected.len == 0) return;
                }
                lane.selected = selected.len;
                const gv = try vs.add(g, self.gci, selected);
                lane.cached = gv.cached; // Immutable block pages outlive every batch.
                var minviews: [16]StrView = undefined;
                for (self.min_cis, 0..) |ci, j| minviews[j] = try vs.add(g, ci, selected);
                const dview = if (self.dist_ci) |ci| try readPage(.int, vs.cache, g, ci, &scratch, vs.pa) else null;

                const h0 = Profile.start(self.s.prof);
                // For sparse input let the partition owner combine duplicate
                // keys. Avoid clearing and scanning the whole dictionary.
                const sparse = selected.len * 16 < gv.n;
                const slots = if (sparse) selected.len else gv.n;
                const counts = try pa.alloc(u32, slots);
                @memset(counts, 0);
                const mstate = try pa.alloc(u32, slots * self.nmins);
                @memset(mstate, std.math.maxInt(u32));
                var pending: usize = 0;
                for (selected, 0..) |row, ri| {
                    if (!gv.valid(row)) continue;
                    const code = gv.code(row);
                    if (code >= gv.n) return error.BadSnapshot;
                    const gc = if (sparse) ri else code;
                    pending += @intFromBool(counts[gc] == 0);
                    counts[gc] += 1;
                    for (minviews[0..self.nmins], 0..) |vv, j| {
                        if (!vv.valid(row)) continue;
                        const mc = vv.code(row);
                        if (mc >= vv.n) return error.BadSnapshot;
                        const slot = gc * self.nmins + j;
                        if (mstate[slot] == std.math.maxInt(u32) or std.mem.order(u8, vv.str(mc), vv.str(mstate[slot])) == .lt) mstate[slot] = mc;
                    }
                }
                // Scatter into local dictionary ranges, reserving room for
                // nullable rows. Only the occupied prefix is sent to the owner.
                const values = try pa.alloc(i64, if (dview != null) selected.len else 0);
                const ends = try pa.alloc(usize, if (dview != null) slots else 0);
                if (dview) |d| {
                    var offset: usize = 0;
                    for (ends, counts) |*end, n| {
                        end.* = offset;
                        offset += @intCast(n);
                    }
                    for (selected, 0..) |row, ri| {
                        if (!gv.valid(row) or !d.valid(row)) continue;
                        const end = &ends[if (sparse) ri else gv.code(row)];
                        values[end.*] = d.integer(row);
                        end.* += 1;
                    }
                }

                Profile.end(self.s.prof, .hash, h0);
                const m0 = Profile.start(self.s.prof);
                defer Profile.end(self.s.prof, .merge, m0);
                var localmins = try pa.alloc(?[]const u8, self.nagg);
                @memset(localmins, null);
                // Size by occupied codes, not dictionary size. Skewed lists can grow.
                if (pending >= 32 * lane.lists.len) for (&lane.lists) |*list|
                    try list.ensureTotalCapacityPrecise(pa, (pending + pending / 8) / lane.lists.len);
                release = pending * 32 < g.rows;
                var start: usize = 0;
                for (0..slots) |gc| {
                    if (counts[gc] == 0) continue;
                    for (self.min_cis, 0..) |_, j| localmins[self.min_agg_idx[j]] = null;
                    for (self.min_cis, 0..) |_, j| {
                        const id = mstate[gc * self.nmins + j];
                        if (id == std.math.maxInt(u32)) continue;
                        const text = minviews[j].str(id);
                        localmins[self.min_agg_idx[j]] = if (release and !minviews[j].cached) try pa.dupe(u8, text) else text;
                    }
                    const key = gv.str(if (sparse) gv.code(selected[gc]) else gc);
                    const payload = if (self.nmins == 0 and dview == null) null else blk: {
                        const data = try pa.create(Payload);
                        data.* = .{ .mins = try pa.dupe(?[]const u8, localmins), .values = if (dview != null) values[start..ends[gc]] else &.{} };
                        break :blk data;
                    };
                    try lane.send(.{
                        .key = if (release and !gv.cached) try pa.dupe(u8, key) else key,
                        .hash = StringHash.init(key),
                        .count = counts[gc],
                        .payload = payload,
                    });
                    start += @intCast(counts[gc]);
                }
            }
        };
        const pa = std.heap.page_allocator;
        const domain = if (dist_ci) |ci| s.smallDomain(ci, true) else null;
        var owners: [32]Merge = undefined;
        // A wide DISTINCT set can be dominated by its busiest string key.
        // Prefer parallel encoded sets earlier when only the key is filtered
        // and the cache can hold both decoded columns and their encodings.
        const divisor: usize = if (spec.rank_distinct and only_group_filter and domain == null and s.cache != null) blk: {
            const cache = s.cache.?;
            cache.lock.lockUncancelable(cache.io);
            defer cache.lock.unlock(cache.io);
            // Each key belongs to one of the merge partitions. Switch to
            // parallel sets once the selected rows exceed one partition's share.
            break :blk if (cache.remaining >= dict_bytes + 2 * (4 + 8) * s.rows) owners.len else 4;
        } else 4;
        for (&owners) |*owner| {
            owner.arena = std.heap.ArenaAllocator.init(pa);
            owner.a = owner.arena.allocator();
            owner.map = std.StringHashMap(Slot).init(owner.a);
            owner.domain = domain;
            owner.nagg = if (nmins == 0) 0 else spec.aggs.len;
        }
        defer for (&owners) |*owner| owner.arena.deinit();
        // Let idle workers take another group before the next merge barrier.
        const lanes = try a.alloc(Lane, @min(s.groups.len, 2 * pool.count(s.groups.len)));
        for (lanes) |*l| l.arena = std.heap.ArenaAllocator.init(pa);
        defer for (lanes) |*l| l.arena.deinit();
        var groups = s.groups;
        var scanned: usize = 0;
        var matched: usize = 0;
        // Avoid displacing sparse reads when the full dictionary and its
        // one-bit-per-byte summary cannot fit together.
        const probe_first = spec.preds.len != 0 and !spec.preds[0].negated and containsPattern(spec.preds[0].pat) != null and
            s.block_cache != null and leading_bytes + leading_bytes / 8 <= s.block_cache.?.capacity;
        const pressure = if (s.block_cache) |bc| working_set > bc.capacity else false;
        const budget = if (pressure) s.block_cache.?.available() else 0;
        while (groups.len != 0) {
            // Reuse the first scan as a selectivity probe. Dense DISTINCT
            // benefits from the column engine's encoded sets and bitmaps.
            const probe = spec.rank_distinct and groups.len == s.groups.len;
            const batch = lanes[0..if (probe) 1 else @min(groups.len, lanes.len)];
            // Project charges for touched frames, keeping half a full
            // summary (one bit per byte) free for the remaining batches.
            const reuse = pressure and blk: {
                const free = s.block_cache.?.available();
                const spare = free -| working_set / 16;
                break :blk scanned == 0 or spare == 0 or @as(u128, spare) * scanned < @as(u128, budget -| free) * (s.rows - scanned);
            };
            for (batch) |*l| l.views = .{ .reuse_only = reuse, .cache = s.block_cache, .pa = pa, .prof = s.prof };
            defer for (batch) |*l| l.views.deinit();
            var ctx = Ctx{ .s = s, .gci = gci, .probe_first = probe_first, .pred_cis = pred_cis, .preds = spec.preds, .cmp_cis = cmp_cis, .cmps = spec.cmp_preds, .int_cis = int_cis, .ints = spec.int_preds, .min_cis = min_cis, .nmins = nmins, .dist_ci = dist_ci, .nagg = spec.aggs.len, .min_agg_idx = min_aggs.items, .lanes = batch, .owners = &owners };
            ctx.s.groups = groups[0..batch.len];
            try c.Table.parallelFor(s.rows, batch.len, ctx, Ctx.scan);
            // Recheck before merging each batch in case the first group
            // was unusually sparse. Nothing has been published on fallback.
            var selected: usize = 0;
            for (batch, ctx.s.groups) |*lane, g| {
                scanned += g.rows;
                selected += lane.selected;
            }
            matched += selected;
            if (spec.rank_distinct and matched > scanned / divisor) return null;
            try c.Table.parallelFor(if (selected < 512) 0 else s.rows, owners.len, ctx, Ctx.combine);
            groups = groups[batch.len..];
        }

        const Out = struct {
            key: []const u8,
            count: u64,
            entry: *Slot,
            fn item(key: []const u8, value: *Slot, distinct: bool) @This() {
                return .{ .key = key, .entry = value, .count = if (distinct) value.cardinality() else value.count };
            }
        };
        const reduction = Profile.start(s.prof);
        const winners = try CountTop(Out).collect(a, spec.limit + spec.offset, &owners, spec.rank_distinct);
        Profile.end(s.prof, .merge, reduction);
        const start = @min(spec.offset, winners.len);
        const n = winners.len - start;
        const rows = try a.alloc([]db.Value, n);
        for (winners[start..], 0..) |o, i| {
            const row = try a.alloc(db.Value, 1 + spec.aggs.len);
            row[0] = .{ .text = try a.dupe(u8, o.key) };
            for (spec.aggs, 0..) |agg, j| row[1 + j] = switch (agg) {
                .min_str => if (o.entry.extra.?.mins[j]) |m| db.Value{ .text = try a.dupe(u8, m) } else db.Value.null,
                .count_star => db.Value{ .int = @intCast(o.entry.count) },
                .count_distinct_int => db.Value{ .int = @intCast(o.entry.cardinality()) },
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
            sel.from == null or sel.from.? != .table or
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
    fn fastAvgLen(s: Source, a: Alloc, stmt: sql.Stmt) !?RowSet {
        if (std.c.getenv("ZHDB_NO_FASTAVG") != null) return null;
        if (stmt != .select) return null;
        const spec = parseAvgLen(stmt.select, a) orelse return null;
        const gci = colIndex(s.cols, spec.group) orelse return null;
        const vci = colIndex(s.cols, spec.value) orelse return null;
        if (s.cols[gci].kind != .int or s.cols[vci].kind != .str) return null;
        var akey = mixKey(0x41564c4e, @intCast(gci));
        akey = mixKeyBytes(akey, spec.group);
        akey = mixKeyBytes(akey, spec.value);
        akey = mixKey(akey, spec.having_min);
        akey = mixKey(akey, spec.limit);
        akey = mixKey(akey, @intCast(vci));
        if (!s.subset_mode) if (s.top_cache) |tc| {
            if (try tc.getRows(akey, a)) |rs| return rs;
        };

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
            merge: *Merge,
            fn one(self: *@This(), gi: usize, ibuf: *std.ArrayList(u8)) !void {
                const g = self.s.groups[gi];
                const pa = std.heap.page_allocator;
                var sbuf: std.ArrayList(u8) = .empty;
                defer sbuf.deinit(pa);
                const t = Profile.start(self.s.prof);
                const gv = try readPage(.int, self.s.block_cache, g, self.gci, ibuf, pa);
                const vv = try Page.lengths(g, self.vci, pa, &sbuf, self.s.block_cache);
                Profile.end(self.s.prof, .decode, t);
                const h0 = Profile.start(self.s.prof);
                defer Profile.end(self.s.prof, .hash, h0);
                const bounds = g.blocks[self.gci];
                const span = @as(i128, bounds.hi) - bounds.lo;
                const dense: []Acc = if (span >= 0 and span < 4096) try pa.alloc(Acc, @intCast(span + 1)) else &.{};
                defer pa.free(dense);
                @memset(dense, .{});
                var local = std.AutoHashMap(i64, Acc).init(pa);
                defer local.deinit();
                for (0..g.rows) |row| {
                    if (!gv.valid(row) or !vv.valid(row)) continue;
                    const code = try vv.id(row);
                    const len = std.math.sub(usize, vv.offset(code + 1), vv.offset(code)) catch return error.BadSnapshot;
                    if (len == 0) continue;
                    const key = gv.integer(row);
                    const acc = if (dense.len != 0) blk: {
                        if (key < bounds.lo or key > bounds.hi) return error.BadSnapshot;
                        break :blk &dense[@intCast(key - bounds.lo)];
                    } else blk: {
                        const gop = try local.getOrPut(key);
                        if (!gop.found_existing) gop.value_ptr.* = .{};
                        break :blk gop.value_ptr;
                    };
                    acc.count += 1;
                    acc.sum += len;
                }
                for (dense, 0..) |acc, idx| {
                    if (acc.count > 0) try self.merge.add(bounds.lo + @as(i64, @intCast(idx)), acc.count, acc.sum);
                }
                var it = local.iterator();
                while (it.next()) |e| try self.merge.add(e.key_ptr.*, e.value_ptr.count, e.value_ptr.sum);
            }
        };
        var merge = Merge{ .map = std.AutoHashMap(i64, Acc).init(a) };
        var ctx = Ctx{ .s = s, .gci = gci, .vci = vci, .merge = &merge };
        try scanGroups(&ctx, pool.count(s.groups.len));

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
        const rs = RowSet{ .names = spec.names, .rows = rows };
        if (!s.subset_mode) if (s.top_cache) |tc| tc.putRows(akey, rs);
        return rs;
    }

    // GROUP BY a constant REGEXP_REPLACE expression over one string column,
    // with AVG(length(col)), COUNT(*), and MIN(col). The compiled pattern is
    // evaluated once per local dictionary entry rather than once per row.
    fn fastRegexAgg(s: Source, a: Alloc, stmt: sql.Stmt) !?RowSet {
        if (stmt != .select) return null;
        const spec = parseRegexAgg(stmt.select, a) orelse return null;
        const ci = colIndex(s.cols, spec.col) orelse return null;
        if (s.cols[ci].kind != .str) return null;
        var re = regex_compiled.Regex.compile(a, spec.pattern) catch return null;
        defer re.deinit(a);
        const transform = RegexTransform{ .order = if (spec.max) .gt else .lt, .re = &re, .replacement = spec.replacement };
        var hkey = mixKey(0x484f5354 + @as(u64, @intFromBool(spec.max)), @intCast(ci));
        hkey = mixKeyBytes(hkey, spec.col);
        hkey = mixKeyBytes(hkey, spec.pattern);
        hkey = mixKeyBytes(hkey, spec.replacement);
        hkey = mixKey(hkey, spec.having_min);
        hkey = mixKey(hkey, spec.limit);
        if (!s.subset_mode) if (s.top_cache) |tc| {
            if (try tc.getRows(hkey, a)) |rs| return rs;
        };

        const Shard = MapShard(std.StringHashMap(RegexAcc));
        const shards = try Shard.init(64);
        defer Shard.deinit(shards);
        try s.partitionStrings(ci, shards, true, transform, null);
        const reduction = Profile.start(s.prof);
        defer Profile.end(s.prof, .merge, reduction);

        const Out = struct { key: []const u8, acc: RegexAcc };
        var list: std.ArrayList(Out) = .empty;
        defer list.deinit(a);
        for (shards) |*sh| {
            var it = sh.map.iterator();
            while (it.next()) |e| {
                if (e.value_ptr.count < spec.having_min) continue;
                try list.append(a, .{ .key = e.key_ptr.*, .acc = e.value_ptr.* });
            }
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
            row[0] = .{ .text = try a.dupe(u8, o.key) };
            row[1] = .{ .float = @as(f64, @floatFromInt(o.acc.sum)) / @as(f64, @floatFromInt(o.acc.count)) };
            row[2] = .{ .int = @intCast(o.acc.count) };
            row[3] = .{ .text = try a.dupe(u8, o.acc.extremum) };
            rows[i] = row;
        }
        const rs = RowSet{ .names = spec.names, .rows = rows };
        if (!s.subset_mode) if (s.top_cache) |tc| tc.putRows(hkey, rs);
        return rs;
    }
    fn decodeParallel(s: Source, t: *c.Table, i: usize, ci: usize, workers: usize) !void {
        if ((s.groups.len > 0 and s.groups[0].pick != null) or std.c.getenv("ZHDB_NO_PARDECODE") != null) return s.decode(t, i, ci);
        if (workers <= 1 or s.groups.len <= 1 or t.nrows < 200_000) return s.decode(t, i, ci);
        if (s.cols[ci].kind == .str) return s.decodeStringsParallel(t, i, ci, workers);
        return s.decodeNumericParallel(t, i, ci, workers);
    }

    fn decodeNumericParallel(s: Source, t: *c.Table, i: usize, ci: usize, workers: usize) !void {
        const a = t.arena.allocator();
        const kind = s.cols[ci].kind;
        var width: u8 = 1;
        var any_mask = false;
        for (s.groups) |g| {
            const b = g.blocks[ci];
            width = @max(width, b.width);
            if (b.mask) any_mask = true;
        }
        const dest = &t.data[i];
        dest.* = switch (kind) {
            .int => switch (width) {
                1 => .{ .ints8 = try a.alloc(i8, s.rows) },
                2 => .{ .ints16 = try a.alloc(i16, s.rows) },
                4 => .{ .ints32 = try a.alloc(i32, s.rows) },
                else => .{ .ints = try a.alloc(i64, s.rows) },
            },
            .float => .{ .floats = try a.alloc(f64, s.rows) },
            .str => unreachable,
        };
        if (any_mask) {
            t.valid[i] = try a.alloc(u8, (s.rows + 7) / 8);
            @memset(t.valid[i].?, 255);
        }
        const pa = std.heap.page_allocator;
        const starts = try pa.alloc(usize, s.groups.len);
        defer pa.free(starts);
        {
            var pos: usize = 0;
            for (s.groups, 0..) |g, gi| {
                starts[gi] = pos;
                pos += g.rows;
            }
        }
        const Ctx = struct {
            s: Source,
            t: *c.Table,
            i: usize,
            ci: usize,
            width: u8,
            dest: c.Data,
            starts: []const usize,
            fn fill(self: *@This(), comptime T: type, out: []T, r: *Reader, bw: u8) !void {
                if (T == f64 or bw == self.width) {
                    const raw = std.mem.sliceAsBytes(out);
                    @memcpy(raw, try r.take(raw.len));
                    return;
                }
                for (out) |*v| {
                    const x: i64 = switch (bw) {
                        1 => try r.read(i8),
                        2 => try r.read(i16),
                        4 => try r.read(i32),
                        8 => try r.read(i64),
                        else => return error.BadSnapshot,
                    };
                    v.* = @intCast(x);
                }
            }
            fn one(self: *@This(), gi: usize, scratch: *std.ArrayList(u8)) !void {
                const g = self.s.groups[gi];
                const b = g.blocks[self.ci];
                const key = (@as(u64, g.id) << 32) | @as(u64, self.ci);
                var raw: []const u8 = &.{};
                var have = false;
                if (self.s.subset_mode) if (self.s.block_cache) |bc| {
                    if (bc.get(key)) |cb| {
                        raw = cb;
                        have = true;
                    }
                };
                if (!have) {
                    const pa2 = std.heap.page_allocator;
                    try scratch.resize(pa2, b.raw);
                    try c.zstdDecompressInto(scratch.items, b.data);
                    raw = scratch.items;
                    if (self.s.subset_mode) if (self.s.block_cache) |bc| bc.store(key, raw);
                }
                var r = Reader{ .rest = raw };
                if (b.mask) {
                    const mask = try r.take((g.rows + 7) / 8);
                    const outmask = self.t.valid[self.i].?;
                    const base = self.starts[gi];
                    for (0..g.rows) |j| if (mask[j / 8] & (@as(u8, 1) << @intCast(j % 8)) == 0) {
                        const row = base + j;
                        const keep = ~(@as(u8, 1) << @intCast(row % 8));
                        _ = @atomicRmw(u8, &outmask[row / 8], .And, keep, .monotonic);
                    };
                }
                const off = self.starts[gi];
                switch (self.dest) {
                    .ints8 => |arr| try self.fill(i8, arr[off..][0..g.rows], &r, b.width),
                    .ints16 => |arr| try self.fill(i16, arr[off..][0..g.rows], &r, b.width),
                    .ints32 => |arr| try self.fill(i32, arr[off..][0..g.rows], &r, b.width),
                    .ints => |arr| try self.fill(i64, arr[off..][0..g.rows], &r, b.width),
                    .floats => |arr| try self.fill(f64, arr[off..][0..g.rows], &r, b.width),
                    .strs => unreachable,
                }
                if (r.rest.len != 0) return error.BadSnapshot;
            }
        };
        var ctx = Ctx{ .s = s, .t = t, .i = i, .ci = ci, .width = width, .dest = dest.*, .starts = starts };
        try scanGroups(&ctx, workers);
    }

    fn decodeStringsParallel(s: Source, t: *c.Table, i: usize, ci: usize, workers: usize) !void {
        const a = t.arena.allocator();
        const gpa = t.heap;
        const pa = std.heap.page_allocator;
        const ids = try a.alloc(u32, s.rows);
        t.data[i] = .{ .strs = .{ .offsets = &.{}, .bytes = &.{}, .dict_ids = ids } };
        var any_mask = false;
        for (s.groups) |g| if (g.blocks[ci].mask) {
            any_mask = true;
            break;
        };
        if (any_mask) {
            const valid = try a.alloc(u8, (s.rows + 7) / 8);
            @memset(valid, 255);
            t.valid[i] = valid;
        }
        const starts = try pa.alloc(usize, s.groups.len);
        defer pa.free(starts);
        {
            var pos: usize = 0;
            for (s.groups, 0..) |g, gi| {
                starts[gi] = pos;
                pos += g.rows;
            }
        }
        if (try s.globalDict(ci, a)) |d| {
            const Expand = struct {
                groups: []Group,
                ci: usize,
                cache: ?*BlockCache,
                dict: GlobalDict,
                dest: []u32,
                bases: []usize,
                fn run(x: @This(), gi: usize) anyerror!void {
                    var buf: std.ArrayList(u8) = .empty;
                    defer buf.deinit(pa);
                    const g = x.groups[gi];
                    const page = try Page.lengths(g, x.ci, pa, &buf, x.cache);
                    const map = try x.dict.local(gi, page.ndv);
                    for (0..page.ndv) |k| if (GlobalDict.at(map, k) >= x.dict.offsets.len - 1) return error.BadSnapshot;
                    for (x.dest[x.bases[gi]..][0..g.rows], 0..) |*id, row| id.* = GlobalDict.at(map, try page.id(row));
                }
            };
            try c.Table.parallelFor(s.rows, s.groups.len, Expand{ .groups = s.groups, .ci = ci, .cache = s.block_cache, .dict = d, .dest = ids, .bases = starts }, Expand.run);
            t.data[i].strs.offsets = d.offsets;
            t.data[i].strs.bytes = d.bytes;
            return;
        }
        const NSH: usize = 128;
        const shards = try pa.alloc(StrShard, NSH);
        for (shards) |*sh| sh.* = .{};
        defer {
            for (shards) |*sh| sh.deinit();
            pa.free(shards);
        }
        var next_id = std.atomic.Value(u32).init(0);
        const Ctx = struct {
            s: Source,
            t: *c.Table,
            i: usize,
            ci: usize,
            ids: []u32,
            starts: []const usize,
            shards: []StrShard,
            next_id: *std.atomic.Value(u32),
            fn one(self: *@This(), gi: usize, scratch: *std.ArrayList(u8)) !void {
                const pa2 = std.heap.page_allocator;
                const g = self.s.groups[gi];
                const b = g.blocks[self.ci];
                const key = (@as(u64, g.id) << 32) | @as(u64, self.ci);
                var raw: []const u8 = &.{};
                var have = false;
                if (self.s.subset_mode) if (self.s.block_cache) |bc| {
                    if (bc.get(key)) |cb| {
                        raw = cb;
                        have = true;
                    }
                };
                if (!have) {
                    try scratch.resize(pa2, b.raw);
                    try c.zstdDecompressInto(scratch.items, b.data);
                    raw = scratch.items;
                    if (self.s.subset_mode) if (self.s.block_cache) |bc| bc.store(key, raw);
                }
                var r = Reader{ .rest = raw };
                if (b.mask) {
                    const mask = try r.take((g.rows + 7) / 8);
                    const outmask = self.t.valid[self.i].?;
                    const base = self.starts[gi];
                    for (0..g.rows) |j| if (mask[j / 8] & (@as(u8, 1) << @intCast(j % 8)) == 0) {
                        const row = base + j;
                        const keep = ~(@as(u8, 1) << @intCast(row % 8));
                        _ = @atomicRmw(u8, &outmask[row / 8], .And, keep, .monotonic);
                    };
                }
                const n: usize = try r.read(u32);
                if (n == 0 or n > (1 << 20)) return error.BadSnapshot;
                const offs = try r.take((n + 1) * 4);
                const dlen: usize = std.mem.readInt(u32, offs[n * 4 ..][0..4], .little);
                const dict = try r.take(dlen);
                const codes = try r.take(g.rows * b.width);
                const map = try pa2.alloc(u32, n);
                defer pa2.free(map);
                var start: usize = 0;
                for (0..n) |k| {
                    const end = std.mem.readInt(u32, offs[k * 4 + 4 ..][0..4], .little);
                    if (end < start or end > dlen) return error.BadSnapshot;
                    const text = dict[start..end];
                    const h: u32 = @truncate(std.hash.Wyhash.hash(0, text));
                    const sh = &self.shards[(@as(usize, h) ^ (@as(usize, h) >> 16)) & (self.shards.len - 1)];
                    map[k] = try sh.intern(text, h, self.next_id);
                    start = end;
                }
                const base = self.starts[gi];
                for (0..g.rows) |row| {
                    const local: u32 = switch (b.width) {
                        1 => codes[row],
                        2 => std.mem.readInt(u16, codes[row * 2 ..][0..2], .little),
                        4 => std.mem.readInt(u32, codes[row * 4 ..][0..4], .little),
                        else => return error.BadSnapshot,
                    };
                    if (local >= n) return error.BadSnapshot;
                    self.ids[base + row] = map[local];
                }
            }
        };
        var ctx = Ctx{ .s = s, .t = t, .i = i, .ci = ci, .ids = ids, .starts = starts, .shards = shards, .next_id = &next_id };
        try scanGroups(&ctx, workers);

        const total: usize = next_id.load(.acquire);
        const Meta = struct { sh: u8, off: u32, len: u32 };
        const meta = try pa.alloc(Meta, @max(total, 1));
        defer pa.free(meta);
        for (shards, 0..) |*sh, si| {
            for (sh.entries.items) |e| meta[e.id] = .{ .sh = @intCast(si), .off = e.off, .len = e.len };
        }
        const offsets = try a.alloc(u32, total + 1);
        var tot_bytes: usize = 0;
        for (0..total) |id| {
            offsets[id] = @intCast(tot_bytes);
            tot_bytes += meta[id].len;
        }
        if (tot_bytes > std.math.maxInt(u32)) return error.BadSnapshot;
        offsets[total] = @intCast(tot_bytes);
        const out_bytes = try gpa.alloc(u8, tot_bytes);
        for (0..total) |id| {
            const m = meta[id];
            const src = shards[m.sh].bytes.items[m.off .. m.off + m.len];
            @memcpy(out_bytes[offsets[id]..][0..m.len], src);
        }
        const sd = &t.data[i].strs;
        sd.offsets = offsets;
        sd.bytes = out_bytes;
        sd.bytes_cap = out_bytes.len;
        sd.bytes_owner = gpa;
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
            const page = if (kind == .str and g.pick != null and b.lo > 0)
                try Page.gather(false, g, ci, g.pick.?, gpa, &scratch, s.block_cache)
            else if (g.pick != null)
                try readPage(kind, s.block_cache, g, ci, &scratch, gpa)
            else
                try Page.open(g, ci, kind, gpa, &scratch);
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
                    // Sparse gathers already intern the selected strings. A
                    // local ID map would touch every dictionary slot for a few hits.
                    const map = try gpa.alloc(u32, if (n * 8 < page.ndv) 0 else page.ndv);
                    defer gpa.free(map);
                    @memset(map, std.math.maxInt(u32));
                    for (ids, 0..) |*id, j| {
                        const row = if (g.pick) |pick| pick[j] else j;
                        const local = try page.id(row);
                        if (map.len == 0 or map[local] == std.math.maxInt(u32)) {
                            const str = try page.string(local);
                            if (dict.used + str.len > std.math.maxInt(u32)) return error.DictionaryTooLarge;
                            id.* = try dict.intern(str);
                            if (map.len != 0) map[local] = id.*;
                        } else id.* = map[local];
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

    // Only IDs referenced by rows may be read from this view. Reserve the
    // original address range, but touch only pages intersecting those IDs.
    fn gather(comptime by_id: bool, g: Group, ci: usize, rows: []const u32, a: Alloc, scratch: *std.ArrayList(u8), cache: ?*BlockCache) !Page {
        const b = g.blocks[ci];
        if (cache) |bc| if (bc.get((@as(u64, g.id) << 32) | ci)) |raw|
            return parse(raw, g.rows, b, .str, false);
        if (rows.len > 4096 or b.lo <= 0) return open(g, ci, .str, a, scratch);
        const first: usize = @as(u32, @truncate(@as(u64, @intCast(b.lo))));
        if (first + 8 > b.data.len) return error.BadSnapshot;
        var index = Reader{ .rest = b.data[first..] };
        const magic = try index.read(u32);
        if (magic != 0x184D2A50 and magic != 0x184D2A51) return open(g, ci, .str, a, scratch);
        try scratch.ensureTotalCapacityPrecise(a, b.raw);
        var page = try lengths(g, ci, a, scratch, cache);
        if (page.bytes.len != 0) return page;
        const header_size = @as(usize, @intCast(b.lo >> 32)) + g.rows * b.width;
        const text_len = b.raw - header_size;
        if (page.offset(page.ndv) != text_len) return error.BadSnapshot;
        const stride: usize = if (magic == 0x184D2A50) 256 * 1024 else 1024 * 1024;
        const count = (text_len + stride - 1) / stride;
        if (try index.read(u32) != 4 * count) return error.BadSnapshot;
        // Null means untouched, an empty slice marks a frame to decompress.
        const needed = try a.alloc(?[]const u8, count);
        defer a.free(needed);
        @memset(needed, null);
        const frames = if (count < (1 << 15)) cache else null;
        const bytes = scratch.addManyAsSliceAssumeCapacity(text_len);
        const key_base = (@as(u64, g.id) << 32) | ci;
        for (rows) |row| {
            const code = if (by_id) row else try page.id(row);
            if (code >= page.ndv) return error.BadSnapshot;
            const lo = page.offset(code);
            const hi = page.offset(code + 1);
            if (hi < lo or hi > text_len) return error.BadSnapshot;
            if (hi > lo) for (lo / stride..(hi - 1) / stride + 1) |i| {
                if (needed[i] == null) needed[i] = if (frames) |bc| bc.get(key_base | ((i + 1) << 16)) orelse &.{} else &.{};
                const raw = needed[i].?;
                if (raw.len == 0) continue;
                // Disjoint strings in one cached frame need no intervening bytes.
                const base = i * stride;
                const begin = @max(lo, base);
                const end = @min(hi, base + stride);
                @memcpy(bytes[begin..end], raw[begin - base .. end - base]);
            };
        }
        var pos = first + 8 + 4 * count;
        const end = b.data.len - @as(usize, @intCast(b.hi));
        for (needed, 0..) |frame_data, i| {
            const size = try index.read(u32);
            if (size == 0 or pos + size > end) return error.BadSnapshot;
            if (frame_data != null and frame_data.?.len == 0) {
                const key = key_base | ((i + 1) << 16);
                const frame = bytes[i * stride .. @min(bytes.len, (i + 1) * stride)];
                try c.zstdDecompressInto(frame, b.data[pos..][0..size]);
                if (frames) |bc| bc.store(key, frame);
            }
            pos += size;
        }
        if (pos != end) return error.BadSnapshot;
        page.bytes = bytes;
        return page;
    }

    // Large strings have concatenated Zstd frames. Full scans
    // still decode the original ZRG1 payload with a single call.
    fn lengths(g: Group, ci: usize, a: Alloc, scratch: *std.ArrayList(u8), cache: ?*BlockCache) !Page {
        const b = g.blocks[ci];
        if (cache) |bc| if (bc.get((@as(u64, g.id) << 32) | ci)) |raw|
            return parse(raw, g.rows, b, .str, false);
        if (b.lo == 0 and b.hi == 0) return open(g, ci, .str, a, scratch);
        if (b.lo <= 0 or b.hi <= 0 or b.hi >= b.data.len) return error.BadSnapshot;
        const prefix: usize = @intCast(b.lo >> 32);
        const first: usize = @as(u32, @truncate(@as(u64, @intCast(b.lo))));
        const last = b.data.len - @as(usize, @intCast(b.hi));
        const size = g.rows * b.width;
        if (first >= last or prefix + size > b.raw) return error.BadSnapshot;
        // Column IDs are u16. Reserve bit 31 for the complete metadata
        // frame (validity, offsets and codes), never a partial text page.
        const key = (@as(u64, g.id) << 32) | (1 << 31) | ci;
        if (cache) |bc| if (bc.get(key)) |raw| {
            scratch.clearRetainingCapacity();
            return parse(raw, g.rows, b, .str, true);
        };
        try scratch.resize(a, prefix + size);
        try c.zstdDecompressInto(scratch.items[0..prefix], b.data[0..first]);
        try c.zstdDecompressInto(scratch.items[prefix..], b.data[last..]);
        const page = try parse(scratch.items, g.rows, b, .str, true);
        if (cache) |bc| bc.store(key, scratch.items);
        return page;
    }

    fn open(g: Group, ci: usize, kind: c.Kind, a: Alloc, scratch: *std.ArrayList(u8)) !Page {
        const b = g.blocks[ci];
        try scratch.resize(a, b.raw);
        try c.zstdDecompressInto(scratch.items, b.data);
        return parse(scratch.items, g.rows, b, kind, false);
    }
    fn parse(raw: []const u8, rows: usize, b: Block, kind: c.Kind, skip_dict: bool) !Page {
        var r = Reader{ .rest = raw };
        const mask = try r.take(if (b.mask) (rows + 7) / 8 else 0);
        var p = Page{ .mask = mask, .width = b.width, .values = undefined };
        if (kind == .str) {
            p.ndv = try r.read(u32);
            if (p.ndv == 0 or p.ndv > rows) return error.BadSnapshot;
            p.offsets = try r.take(4 * (p.ndv + 1));
            if (!skip_dict) p.bytes = try r.take(p.offset(p.ndv));
        }
        if (r.rest.len != b.width * rows) return error.BadSnapshot;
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
        if (hi == lo) return "";
        if (hi < lo or hi > p.bytes.len) return error.BadSnapshot;
        return p.bytes[lo..hi];
    }
};

// Dependencies of the operators above the scan. Unsupported expressions
// keep the conservative token projection used by the general SQL engine.
const Projection = struct {
    cols: []const c.Column,
    needed: []bool,

    fn build(a: Alloc, cols: []const c.Column, sel: *sql.Select, residual: ?*sql.Expr) !?[]bool {
        if (sel.grouping_sets) return null;
        var p = Projection{ .cols = cols, .needed = try a.alloc(bool, cols.len) };
        @memset(p.needed, false);
        for (sel.items) |item| if (!p.visit(item.expr)) return null;
        for (sel.group_by) |e| if (!p.visit(e)) return null;
        for (sel.order_by) |o| if (!p.visit(o.expr)) return null;
        for ([_]?*sql.Expr{ residual, sel.having, sel.limit, sel.offset }) |opt| {
            if (opt) |e| if (!p.visit(e)) return null;
        }
        return p.needed;
    }

    fn visit(p: *Projection, e: *sql.Expr) bool {
        switch (e.*) {
            .column => |name| {
                if (colIndex(p.cols, name)) |ci| {
                    p.needed[ci] = true;
                } else if (std.mem.indexOfScalar(u8, name, '.') != null) return false;
            },
            .int, .float, .string, .null_lit, .param => {},
            .binary => |b| return p.visit(b.lhs) and p.visit(b.rhs),
            .negate, .bitnot, .not => |v| return p.visit(v),
            .cast => |v| return p.visit(v.operand),
            .is_null => |v| return p.visit(v.operand),
            .like => |v| return p.visit(v.operand) and p.visit(v.pattern),
            .between => |v| return p.visit(v.operand) and p.visit(v.low) and p.visit(v.high),
            .in_list => |v| {
                if (!p.visit(v.operand)) return false;
                for (v.items) |arg| if (!p.visit(arg)) return false;
            },
            .call => |v| {
                for (v.args) |arg| if (!p.visit(arg)) return false;
            },
            .case_expr => |v| {
                for (v.whens) |w| if (!p.visit(w.cond) or !p.visit(w.then)) return false;
                if (v.else_expr) |other| return p.visit(other);
            },
            else => return false,
        }
        return true;
    }
};

const Predicate = struct {
    ci: usize,
    predicate: union(enum) {
        int: i64,
        compare: struct { op: sql.BinOp, value: i64 },
        values: []const i64,
        contains: StrPred,
        text: CmpPred,
    },
    fn parse(a: Alloc, s: Source, e: *sql.Expr) !?Predicate {
        if (e.* == .in_list) {
            const list = e.in_list;
            if (list.negated or list.operand.* != .column or list.items.len == 0 or list.items.len > 16) return null;
            const ci = colIndex(s.cols, list.operand.column) orelse return null;
            if (s.cols[ci].kind != .int) return null;
            const values = try a.alloc(i64, list.items.len);
            for (list.items, values) |item, *v| v.* = intLiteral(item) orelse return null;
            return .{ .ci = ci, .predicate = .{ .values = values } };
        }
        if (e.* == .binary) {
            const b = e.binary;
            switch (b.op) {
                .eq, .neq, .lt, .le, .gt, .ge => {},
                else => return null,
            }
            if (b.lhs.* != .column) return null;
            const ci = colIndex(s.cols, b.lhs.column) orelse return null;
            if (b.rhs.* == .string and s.cols[ci].kind == .str)
                return .{ .ci = ci, .predicate = .{ .text = .{ .col = b.lhs.column, .op = b.op, .lit = b.rhs.string } } };
            if (s.cols[ci].kind != .int) return null;
            const value = intLiteral(b.rhs) orelse return null;
            if (b.op == .eq) return .{ .ci = ci, .predicate = .{ .int = value } };
            return .{ .ci = ci, .predicate = .{ .compare = .{ .op = b.op, .value = value } } };
        }
        if (e.* == .like) {
            const l = e.like;
            if (l.similar or l.ci or l.escape != '\\' or l.pattern.* != .string or l.operand.* != .column) return null;
            const pat = l.pattern.string;
            if (containsPattern(pat) == null) return null;
            const ci = colIndex(s.cols, l.operand.column) orelse return null;
            if (s.cols[ci].kind == .str)
                return .{ .ci = ci, .predicate = .{ .contains = .{ .col = l.operand.column, .pat = pat, .negated = l.negated } } };
        }
        return null;
    }
};

const Hit = struct {
    group: usize,
    row: u32,
    key: i64,
    text: []const u8 = &.{},
    fn less(plan: Plan, x: Hit, y: Hit) bool {
        if (x.key != y.key) return if (plan.desc) x.key > y.key else x.key < y.key;
        if (plan.tie != null) {
            const cmp = std.mem.order(u8, x.text, y.text);
            if (cmp != .eq) return if (plan.tie_desc) cmp == .gt else cmp == .lt;
        }
        return x.group < y.group or (x.group == y.group and x.row < y.row);
    }
};
const Part = struct { text: []u8 = &.{}, rows: []u32 = &.{}, hits: []Hit = &.{}, count: usize = 0 };
const Plan = struct {
    filters: std.ArrayList(Predicate) = .empty,
    count_only: bool = false,
    order: ?usize = null,
    desc: bool = false,
    k: usize = 0,
    tie: ?usize = null,
    tie_desc: bool = false,

    residual: ?*sql.Expr = null,

    // Split only at AND. An OR or NOT must remain intact unless the scan
    // can evaluate the whole expression with SQL null semantics.
    fn collect(p: *Plan, a: Alloc, s: Source, e: *sql.Expr) !?*sql.Expr {
        if (e.* == .binary and e.binary.op == .and_op) {
            const left = try p.collect(a, s, e.binary.lhs);
            const right = try p.collect(a, s, e.binary.rhs);
            if (left == null) return right;
            if (right == null) return left;
            if (left == e.binary.lhs and right == e.binary.rhs) return e;
            const rest = try a.create(sql.Expr);
            rest.* = .{ .binary = .{ .op = .and_op, .lhs = left.?, .rhs = right.? } };
            return rest;
        }
        const pred = try Predicate.parse(a, s, e) orelse return e;
        try p.filters.append(a, pred);
        return null;
    }
    fn init(a: Alloc, s: Source, sel: *sql.Select) !?Plan {
        var p = Plan{};
        if (sel.where) |w| p.residual = try p.collect(a, s, w);
        const exact = p.residual == null;
        std.mem.sort(Predicate, p.filters.items, {}, struct {
            fn less(_: void, x: Predicate, y: Predicate) bool {
                return cost(x) < cost(y);
            }
            fn cost(x: Predicate) u8 {
                return switch (x.predicate) {
                    .int => 0,
                    .compare, .values => 1,
                    .text => 2,
                    .contains => 3,
                };
            }
        }.less);
        if (exact and sel.items.len > 0 and sel.group_by.len == 0 and !sel.grouping_sets and sel.having == null) {
            const item = sel.items[0].expr.*;
            if (sel.items.len == 1 and item == .call and item.call.star and std.ascii.eqlIgnoreCase(item.call.name, "count") and sel.order_by.len == 0) p.count_only = true;
            const projection = for (sel.items) |field| {
                if (field.alias != null or (field.expr.* != .column and field.expr.* != .star)) break false;
            } else true;
            if (projection and sel.alias_cols.len == 0 and !sel.distinct and !sel.with_ties and sel.offset == null and sel.limit != null and sel.limit.?.* == .int and sel.limit.?.int > 0 and sel.limit.?.int <= 1024) {
                if ((sel.order_by.len == 1 or sel.order_by.len == 2) and sel.order_by[0].expr.* == .column) {
                    const o = sel.order_by[0];
                    for (s.cols, 0..) |col, i| if (col.kind == .int and std.ascii.eqlIgnoreCase(col.name, o.expr.column)) {
                        for (s.groups) |g| if (g.blocks[i].mask) return null;
                        if (sel.order_by.len == 2) {
                            const second = sel.order_by[1];
                            if (second.expr.* != .column) return null;
                            const ti = colIndex(s.cols, second.expr.column) orelse return null;
                            if (s.cols[ti].kind != .str) return null;
                            for (s.groups) |g| if (g.blocks[ti].mask) return null;
                            p.tie = ti;
                            p.tie_desc = second.desc;
                        }
                        p.order = i;
                        p.desc = o.desc;
                        break;
                    };
                }
                if (p.order != null or (item == .star and sel.order_by.len == 0)) p.k = @intCast(sel.limit.?.int);
            }
        }
        // Without bounded gathering, a dense string selection just rebuilds
        // the same dictionary before the executor evaluates the predicate.
        if (p.k == 0 and p.filters.items.len == 1 and p.filters.items[0].predicate == .text) return null;
        return if (p.filters.items.len != 0 or p.k > 0) p else null;
    }

    // Row IDs are borrowed by Group.pick until every projected column has
    // been gathered. Keep the original slices for freeing truncated TopK sets.
    const Selection = struct {
        source: Source,
        parts: []Part,

        fn deinit(result: Selection, gpa: Alloc) void {
            for (result.parts) |part| gpa.free(part.rows);
        }
    };

    fn execute(p: Plan, s: Source, a: Alloc, gpa: Alloc) !Selection {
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
        // Visit the most promising blocks first. Preserve original group IDs
        // for stable ties and for the final gather.
        var bound = Bound{ .key = .init(if (p.desc) std.math.minInt(i64) else std.math.maxInt(i64)) };
        const visit = try a.alloc(usize, if (p.order != null) group_count else 0);
        if (p.order) |ci| {
            for (visit, 0..) |*id, i| id.* = i;
            const Order = struct {
                groups: []Group,
                ci: usize,
                desc: bool,
                fn before(ctx: @This(), x: usize, y: usize) bool {
                    const l = ctx.groups[x].blocks[ctx.ci];
                    const r = ctx.groups[y].blocks[ctx.ci];
                    return if (ctx.desc) l.hi > r.hi else l.lo < r.lo;
                }
            };
            std.mem.sort(usize, visit, Order{ .groups = s.groups, .ci = ci, .desc = p.desc }, Order.before);
        }
        const work = Work{ .cache = s.block_cache, .bound = &bound, .visit = visit, .prof = s.prof, .plan = p, .groups = s.groups, .parts = parts, .gpa = gpa };
        errdefer for (parts) |part| gpa.free(part.rows);
        defer for (parts) |part| {
            gpa.free(part.hits);
            gpa.free(part.text);
        };
        try c.Table.parallelFor(s.rows, group_count, work, Work.run);
        if (p.order != null) {
            var best: std.ArrayList(Hit) = .empty;
            for (parts) |part| try best.appendSlice(a, part.hits);
            std.mem.sort(Hit, best.items, p, Hit.less);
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
                group.pick = part.rows[0..take];
                try kept.append(a, group);
            }
            result.rows += take;
        }
        result.groups = kept.items;
        return .{ .source = result, .parts = parts };
    }

    // Merge primary keys only. A complete global K can prune blocks even
    // when no individual group supplied K rows. Equality never prunes.
    const Bound = struct {
        key: std.atomic.Value(i64),
        lock: std.atomic.Value(bool) = .init(false),
        keys: [1024]i64 = undefined,
        len: usize = 0,

        fn merge(b: *@This(), p: Plan, hits: []const Hit) void {
            if (hits.len == 0) return;
            const cutoff = b.key.load(.monotonic);
            if (if (p.desc) hits[0].key <= cutoff else hits[0].key >= cutoff) return;
            while (b.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
            defer b.lock.store(false, .release);
            var tmp: [1024]i64 = undefined;
            var i: usize = 0;
            var j: usize = 0;
            const n = @min(p.k, b.len + hits.len);
            for (tmp[0..n]) |*v| {
                if (j == hits.len or (i < b.len and (if (p.desc) b.keys[i] > hits[j].key else b.keys[i] < hits[j].key))) {
                    v.* = b.keys[i];
                    i += 1;
                } else {
                    v.* = hits[j].key;
                    j += 1;
                }
            }
            @memcpy(b.keys[0..n], tmp[0..n]);
            b.len = n;
            if (n == p.k) b.key.store(tmp[n - 1], .monotonic);
        }
    };

    const Work = struct {
        cache: ?*BlockCache,
        prof: ?*Profile,
        plan: Plan,
        groups: []Group,
        parts: []Part,
        gpa: Alloc,
        bound: *Bound,
        visit: []const usize,
        fn top(p: Plan, gi: usize, rows: []const u32, page: Page, tie: ?Page, hits: []Hit, take: usize) !void {
            var used: usize = 0;
            const n = if (rows.len != 0) rows.len else page.values.len / page.width;
            for (0..n) |i| {
                const row: u32 = if (rows.len != 0) rows[i] else @intCast(i);
                var h = Hit{ .row = row, .group = gi, .key = page.integer(row) };
                if (tie) |v| {
                    if (used >= take and (if (p.desc) h.key < hits[take - 1].key else h.key > hits[take - 1].key)) continue;
                    h.text = try v.string(try v.id(row));
                }
                if (used >= take and !Hit.less(p, h, hits[take - 1])) continue;
                hits[used] = h;
                used += 1;
                if (used == take or used == hits.len) {
                    std.mem.sort(Hit, hits[0..used], p, Hit.less);
                    used = take;
                }
            }
            std.mem.sort(Hit, hits[0..used], p, Hit.less);
        }

        fn run(w: @This(), index_in_queue: usize) anyerror!void {
            const gi = if (w.visit.len == 0) index_in_queue else w.visit[index_in_queue];
            const g = w.groups[gi];
            const p = w.plan;
            if (p.order) |ci| {
                const blk = g.blocks[ci];
                const cutoff = w.bound.key.load(.monotonic);
                if (if (p.desc) blk.hi < cutoff else blk.lo > cutoff) return;
            }
            const out = &w.parts[gi];
            var scratch: std.ArrayList(u8) = .empty;
            defer scratch.deinit(w.gpa);
            const direct = p.order != null and p.tie == null and p.filters.items.len == 0;
            const rows = try w.gpa.alloc(u32, if (direct) 0 else g.rows);
            defer w.gpa.free(rows);
            const explicit = p.filters.items.len == 0 or switch (p.filters.items[0].predicate) {
                .compare, .values => true,
                else => false,
            };
            if (explicit) {
                for (rows, 0..) |*v, i| v.* = @intCast(i);
            }
            var selected = rows;
            for (p.filters.items, 0..) |pred, index| {
                const t0 = Profile.start(w.prof);
                switch (pred.predicate) {
                    .int => |v| {
                        const page = try readPage(.int, w.cache, g, pred.ci, &scratch, w.gpa);
                        Profile.end(w.prof, .decode, t0);
                        const t = Profile.start(w.prof);
                        const key = (@as(u64, g.id) << 32) | pred.ci;
                        selected = if (index != 0) filterInt(selected, page, .eq, v) else if (page.width == 8 and g.rows >= 65536 and
                            w.cache != null and !mayContainInt(w.cache.?, key, v, page)) rows[0..0] else equalRows(rows, page, v);
                        Profile.end(w.prof, .filter, t);
                    },
                    .compare, .values => {
                        const page = try readPage(.int, w.cache, g, pred.ci, &scratch, w.gpa);
                        Profile.end(w.prof, .decode, t0);
                        const t = Profile.start(w.prof);
                        defer Profile.end(w.prof, .filter, t);
                        if (pred.predicate == .compare) {
                            const cmp = pred.predicate.compare;
                            selected = filterInt(selected, page, cmp.op, cmp.value);
                        } else {
                            var kept: usize = 0;
                            for (selected) |row| {
                                if (!page.valid(row)) continue;
                                const value = page.integer(row);
                                for (pred.predicate.values) |v| if (value == v) {
                                    selected[kept] = row;
                                    kept += 1;
                                    break;
                                };
                            }
                            selected = selected[0..kept];
                        }
                    },
                    inline .contains, .text => |lit| {
                        var views = ViewSet{ .pa = w.gpa, .prof = w.prof, .cache = w.cache };
                        defer views.deinit();
                        selected = try views.filter(g, pred.ci, selected, lit, &scratch);
                    },
                }
                if (selected.len == 0) return;
            }
            const n = if (direct) g.rows else selected.len;
            out.count = n;
            if (p.count_only) return;
            const take = if (p.k == 0) n else @min(n, p.k);
            out.rows = if (p.order != null) try w.gpa.alloc(u32, take) else try w.gpa.dupe(u32, rows[0..take]);
            if (p.order) |ci| {
                const page = try readPage(.int, w.cache, g, ci, &scratch, w.gpa);
                const hits = try w.gpa.alloc(Hit, take * 2);
                defer w.gpa.free(hits);
                var buf: std.ArrayList(u8) = .empty;
                defer buf.deinit(w.gpa);
                var tie: ?Page = null;
                if (p.tie) |ti| {
                    // For framed dictionaries, find a primary-key bound before
                    // touching text. Keep every tie, even beyond the local K.
                    const block = g.blocks[ci];
                    if (g.blocks[ti].lo > 0 and block.lo != block.hi and n > take * 2) {
                        try top(p, gi, selected, page, null, hits, take);
                        const kth = hits[take - 1].key;
                        selected = filterInt(selected, page, if (p.desc) .ge else .le, kth);
                    }
                    tie = try Page.gather(false, g, ti, selected, w.gpa, &buf, w.cache);
                }
                try top(p, gi, selected, page, tie, hits, take);
                w.bound.merge(p, hits[0..take]);
                out.hits = try w.gpa.dupe(Hit, hits[0..take]);
                if (tie != null) {
                    var size: usize = 0;
                    for (out.hits) |hit| size += hit.text.len;
                    out.text = try w.gpa.alloc(u8, size);
                    var dst = out.text;
                    for (out.hits) |*hit| {
                        @memcpy(dst[0..hit.text.len], hit.text);
                        hit.text = dst[0..hit.text.len];
                        dst = dst[hit.text.len..];
                    }
                }
            }
        }
    };
};
