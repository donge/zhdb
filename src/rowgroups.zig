// ZRG1 is read-only. The index borrows the mmap, query tables own decoded data.
const std = @import("std");
const db = @import("engine.zig");
const c = @import("columnar.zig");
const storage = @import("storage.zig");
const sql = @import("sql.zig");
const regex_compiled = @import("regex_compiled.zig");
const pool = @import("workers.zig");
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
        return self.dict[a..b];
    }
    fn code(self: StrView, row: usize) u32 {
        return switch (self.width) {
            1 => self.codes[row],
            2 => std.mem.readInt(u16, self.codes[row * 2 ..][0..2], .little),
            else => std.mem.readInt(u32, self.codes[row * 4 ..][0..4], .little),
        };
    }
    fn histogram(v: StrView, counts: []u32) !void {
        @memset(counts, 0);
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
                    if (id >= counts.len) return error.BadSnapshot;
                    counts[id] += 1;
                }
            },
            else => return error.BadSnapshot,
        }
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
    return strViewOf(scratch.items, g.rows, b.width, b.mask);
}

fn containsBytes(text: []const u8, lit: []const u8) bool {
    if (lit.len < 2) return std.mem.indexOf(u8, text, lit) != null;
    const V = @Vector(16, u8);
    var pos: usize = 0;
    while (pos + lit.len + 15 <= text.len) : (pos += 16) {
        const first: V = text[pos..][0..16].*;
        const last: V = text[pos + lit.len - 1 ..][0..16].*;
        var mask = @as(u16, @bitCast(first == @as(V, @splat(lit[0])))) & @as(u16, @bitCast(last == @as(V, @splat(lit[lit.len - 1]))));
        while (mask != 0) : (mask &= mask - 1) {
            if (std.mem.eql(u8, text[pos + @ctz(mask) ..][0..lit.len], lit)) return true;
        }
    }
    return std.mem.indexOf(u8, text[pos..], lit) != null;
}

fn containsPattern(pat: []const u8) ?[]const u8 {
    if (pat.len < 2 or pat[0] != '%' or pat[pat.len - 1] != '%') return null;
    const lit = pat[1 .. pat.len - 1];
    return if (std.mem.indexOfAny(u8, lit, "%_\\") == null) lit else null;
}
fn fastLike(text: []const u8, pat: []const u8) bool {
    if (std.mem.indexOfAny(u8, pat, "%_\\") == null) return std.mem.eql(u8, text, pat);
    if (containsPattern(pat)) |lit| return containsBytes(text, lit);
    if (pat.len >= 1 and pat[0] == '%' and std.mem.indexOfAny(u8, pat[1..], "%_\\") == null) {
        return std.mem.endsWith(u8, text, pat[1..]);
    }
    if (pat.len >= 1 and pat[pat.len - 1] == '%' and std.mem.indexOfAny(u8, pat[0 .. pat.len - 1], "%_\\") == null) {
        return std.mem.startsWith(u8, text, pat[0 .. pat.len - 1]);
    }
    return db.likeMatch(text, pat);
}

fn colName(e: *const sql.Expr) ?[]const u8 {
    return switch (e.*) {
        .column => |n| n,
        .column_idx => |v| v.name,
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
                const values: V = @bitCast(page.values[i * width ..][0..32].*);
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
        StrPred => (if (needle) |lit| containsBytes(text, lit) else fastLike(text, pred.pat)) != pred.negated,
        []const u8 => containsBytes(text, pred),
        else => strCmp(text, pred.op, pred.lit),
    };
}

fn filterStrings(rows: []u32, v: StrView, pred: anytype, a: Alloc) ![]u32 {
    const matches = try a.alloc(bool, if (v.sparse or rows.len < v.n / 2) 0 else v.n);
    defer a.free(matches);
    const needle = if (@TypeOf(pred) == StrPred) containsPattern(pred.pat) else null;
    for (matches, 0..) |*m, id| m.* = matchesString(v.str(id), pred, needle);
    var n: usize = 0;
    for (rows) |row| {
        if (!v.valid(row)) continue;
        const id = v.code(row);
        if (id >= v.n) return error.BadSnapshot;
        const ok = if (matches.len == 0) matchesString(v.str(id), pred, needle) else matches[id];
        if (ok) {
            rows[n] = row;
            n += 1;
        }
    }
    return rows[0..n];
}

fn StringShard(comptime Acc: type) type {
    return struct {
        lock: std.atomic.Value(bool) = .init(false),
        arena: std.heap.ArenaAllocator,
        map: std.StringHashMap(Acc) = undefined,

        fn init(n: usize) ![]@This() {
            const pa = std.heap.page_allocator;
            const shards = try pa.alloc(@This(), n);
            for (shards) |*sh| {
                sh.* = .{ .arena = std.heap.ArenaAllocator.init(pa) };
                sh.map = std.StringHashMap(Acc).init(sh.arena.allocator());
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
    switch (aggs.items[si - 1]) {
        .count_star => {},
        else => return null,
    }
    return .{ .group = group, .preds = preds.items, .cmp_preds = cmps.items, .int_preds = ints.items, .aggs = aggs.items, .names = names, .limit = @intCast(lim), .offset = offset };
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

fn strTopHash(t: []const u8) u64 {
    return std.hash.Wyhash.hash(0, t);
}

const ViewSet = struct {
    cache: ?*BlockCache,
    pa: Alloc,
    n: usize = 0,
    cis: [16]usize = undefined,
    views: [16]StrView = undefined,
    bufs: [16]std.ArrayList(u8) = @splat(.empty),
    prof: ?*Profile,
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
            if (self.cache) |cache| if (cache.get(key)) |raw|
                break :blk try strViewOf(raw, g.rows, block.width, block.mask);
            // Partial gathers may leave holes in the dictionary payload.
            if (selection) |rows| if (rows.len <= 4096 and block.lo > 0) {
                const page = try Page.gather(g, ci, rows, self.pa, buf);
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

fn readIntView(g: Group, ci: usize, scratch: *std.ArrayList(u8), pa: Alloc) !Page {
    return Page.open(g, ci, .int, pa, scratch);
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
    return .{ .col = col, .pattern = args[1].string, .replacement = args[2].string, .having_min = having_min, .limit = @intCast(lim), .names = names };
}

const RegexAcc = struct { count: u64 = 0, sum: u64 = 0, min: ?[]const u8 = null };

/// `GROUP BY REGEXP_REPLACE(col, pattern, replacement)` with
/// AVG(length(col)), COUNT(*), MIN(col). The transformed key is computed once
/// per local dictionary entry, so the payload column is never grouped row by
/// row.
const TopRow = struct { group: usize, row: usize, value: i64 };

const CachedRowSet = struct { names: []const []const u8, rows: []const []db.Value };
const TopCache = struct {
    lock: std.atomic.Value(bool) = .init(false),
    map: std.AutoHashMapUnmanaged(u64, []TopRow) = .{},
    row_map: std.AutoHashMapUnmanaged(u64, CachedRowSet) = .{},
    count_map: std.AutoHashMapUnmanaged(u64, u64) = .{},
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
    capacity: usize,
    lock: std.atomic.Value(bool) = .init(false),
    arena: Alloc,
    map: std.AutoHashMapUnmanaged(u64, []u8) = .{},
    uses: std.AutoHashMapUnmanaged(u64, u32) = .{},
    remaining: usize,

    overflow: ?*Cache = null,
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
        if (gop.value_ptr.* != 2 or self.map.contains(key)) return;
        if (bytes.len > self.remaining) {
            const cache = self.overflow orelse return;
            cache.lock.lockUncancelable(cache.io);
            defer cache.lock.unlock(cache.io);
            const extra = bytes.len - self.remaining;
            if (extra > cache.remaining) return;
            cache.remaining -= extra;
            self.remaining += extra;
        }
        // Reserve under the lock but copy large pages in parallel.
        const copy = self.arena.alloc(u8, bytes.len) catch return;
        self.remaining -= copy.len;
        self.lock.store(false, .release);
        @memcpy(copy, bytes);
        while (self.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
        if (!self.map.contains(key)) self.map.put(self.arena, key, copy) catch return;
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
    const Entry = union(enum) {
        str: struct { data: c.StrData, enc: c.Encoding, valid: ?[]u8 },
        int: struct { data: c.Data, enc: ?c.Encoding, valid: ?[]u8 },
    };
    lock: std.Io.Mutex = .init,
    io: std.Io,
    arena: Alloc,
    slots: []?Entry,
    translations: []?Translation,
    uses: []u32,
    denied: []bool,
    remaining: usize,

    fn want(cache: *Cache, ci: usize) bool {
        cache.lock.lockUncancelable(cache.io);
        defer cache.lock.unlock(cache.io);
        if (cache.denied[ci]) return false;
        cache.uses[ci] += 1;
        return cache.uses[ci] >= 2;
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
        if (cache.slots[ci] != null) return;
        if (size > cache.remaining) {
            cache.denied[ci] = true;
            return;
        }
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
                const T = switch (w) {
                    1 => i8,
                    2 => i16,
                    4 => i32,
                    8 => i64,
                    else => unreachable,
                };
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
    const Phase = enum { decode, filter, hash, merge, gather };
    ns: [5]std.atomic.Value(u64) = @splat(.init(0)),
    fn start(p: ?*Profile) i128 {
        return if (p != null) Source.clockNs() else 0;
    }
    fn end(p: ?*Profile, phase: Phase, since: i128) void {
        if (p) |prof| _ = prof.ns[@backingInt(phase)].fetchAdd(@intCast(Source.clockNs() - since), .monotonic);
    }
    fn report(p: *Profile, op: []const u8, groups: usize, since: i128) void {
        var us: [5]u64 = undefined;
        for (&p.ns, &us) |*ns, *out| out.* = ns.load(.monotonic) / 1000;
        std.debug.print("[ZRG1] {s} groups={d} wall_us={d} worker_us decode={d} filter={d} hash={d} merge={d} gather={d}\n", .{
            op, groups, @divTrunc(Source.clockNs() - since, 1000), us[0], us[1], us[2], us[3], us[4],
        });
    }
};

// Keep K winners and at most K challengers. Between reductions the
// previous Kth entry is a safe cutoff, including the lexical tie break.
fn CountTop(comptime T: type) type {
    return struct {
        buffer: std.ArrayList(T),
        k: usize,

        fn init(a: Alloc, k: usize) !@This() {
            return .{ .buffer = .initBuffer(try a.alloc(T, 2 * k)), .k = k };
        }
        fn before(_: void, x: T, y: T) bool {
            const a = if (@hasField(T, "entry")) x.entry.count else x.count;
            const b = if (@hasField(T, "entry")) y.entry.count else y.count;
            return if (a != b) a > b else std.mem.lessThan(u8, x.key, y.key);
        }
        fn offer(self: *@This(), item: T) void {
            if (self.buffer.items.len >= self.k and !before({}, item, self.buffer.items[self.k - 1])) return;
            self.buffer.appendAssumeCapacity(item);
            if (self.buffer.items.len == self.k or self.buffer.items.len == 2 * self.k) _ = self.finish();
        }
        fn finish(self: *@This()) []T {
            std.mem.sortUnstable(T, self.buffer.items, {}, before);
            self.buffer.items.len = @min(self.buffer.items.len, self.k);
            return self.buffer.items;
        }
    };
}

const CountPair = struct { code: u32, count: u32, hash: u32 };
const RegexPair = struct { key: []const u8, acc: RegexAcc };
const RegexTransform = struct { re: *const regex_compiled.Regex, replacement: []const u8 };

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
        cache.* = .{ .translations = try a.alloc(?Translation, count), .slots = try a.alloc(?Cache.Entry, count), .uses = try a.alloc(u32, count), .denied = try a.alloc(bool, count), .io = io, .arena = a, .remaining = @as(usize, mb) << 20 };
        @memset(cache.translations, null);
        @memset(cache.slots, null);
        @memset(cache.uses, 0);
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
                        try ctx.t.computeStats(ctx.t.arena.allocator(), i);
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
        try c.Table.parallelScan(Scan{ .source = s, .t = t, .columns = selected.items, .sel = sel, .wants = wants, .hits = hits, .workers = per_col }, Scan.run);
        try t.buildEncodingsOpt(ar, false);
        if (col_cache) |cc| {
            for (selected.items, 0..) |ci, i| {
                if (!wants[i] or hits[i] or t.cols[i].kind == .float) continue;
                cc.put(t, i, ci) catch {};
            }
        }
        try engine.createIfMissing(source.table, defs);
        try engine.adoptColumnar(source.table, t);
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
                        const lcol = colName(b.lhs);
                        const rcol = colName(b.rhs);
                        var cn: []const u8 = undefined;
                        var val: i64 = undefined;
                        var op = b.op;
                        if (lcol != null and b.rhs.* == .int) {
                            cn = lcol.?;
                            val = b.rhs.int;
                        } else if (rcol != null and b.lhs.* == .int) {
                            cn = rcol.?;
                            val = b.lhs.int;
                            op = flipOp(b.op);
                        } else return true;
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
                    if (it.* != .int) return true;
                    if (storage.rangeMayMatch(blk.lo, blk.hi, .eq, it.int)) return true;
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

    /// COUNT(*) with one case-sensitive `col LIKE 'literal'` predicate can be
    /// answered from each group's local dictionary: evaluate the pattern once
    /// per dictionary entry, then count the matching codes. This avoids
    /// interning every URL/Referer into the global dictionary.
    // Private state for one statement. SUM(x+c) shares the scan of x.
    fn reduceInts(s: Source, a: Alloc, ci: usize, stats: []?IntStat, bins: []u64, lo: i64) !IntStat {
        if (stats.len != 0) if (stats[ci]) |st| return st;
        const Lane = struct {
            groups: []Group,
            next: *std.atomic.Value(usize),
            ci: usize,
            lo: i64,
            counts: []u64,
            result: IntStat = .{},
            failed: bool = false,
            fn run(l: *@This()) void {
                const pa = std.heap.page_allocator;
                var buf: std.ArrayList(u8) = .empty;
                defer buf.deinit(pa);
                while (true) {
                    const i = l.next.fetchAdd(1, .monotonic);
                    if (i >= l.groups.len) return;
                    const g = l.groups[i];
                    const page = readIntView(g, l.ci, &buf, pa) catch {
                        l.failed = true;
                        return;
                    };
                    if (l.counts.len == 0) {
                        l.result.scan(page, g.rows);
                    } else for (0..g.rows) |r| {
                        const b: u64 = @bitCast(page.integer(r) -% l.lo);
                        if (b >= l.counts.len) {
                            l.failed = true;
                            return;
                        }
                        l.counts[b] += 1;
                    }
                }
            }
        };
        var next = std.atomic.Value(usize).init(0);
        const lanes = try a.alloc(Lane, pool.count(s.groups.len));
        for (lanes) |*l| {
            l.* = .{ .groups = s.groups, .next = &next, .ci = ci, .lo = lo, .counts = try a.alloc(u64, bins.len) };
            @memset(l.counts, 0);
        }
        pool.drain(lanes.len, lanes, Lane.run);
        var st = IntStat{};
        @memset(bins, 0);
        for (lanes) |l| {
            if (l.failed) return error.BadSnapshot;
            for (bins, l.counts) |*b, x| b.* += x;
            st.count += l.result.count;
            st.sum += l.result.sum;
            st.min = @min(st.min, l.result.min);
            st.max = @max(st.max, l.result.max);
        }
        if (stats.len != 0) stats[ci] = st;
        return st;
    }

    fn histogram(s: Source, a: Alloc, ci: usize) !?struct { lo: i64, counts: []u64 } {
        var lo: i64 = std.math.maxInt(i64);
        var hi: i64 = std.math.minInt(i64);
        for (s.groups) |g| {
            const b = g.blocks[ci];
            if (b.mask) return null;
            lo = @min(lo, b.lo);
            hi = @max(hi, b.hi);
        }
        if (hi < lo or @as(i128, hi) - lo > 65536) return null;
        const counts = try a.alloc(u64, @intCast(hi - lo + 1));
        _ = try s.reduceInts(a, ci, &.{}, counts, lo);
        return .{ .lo = lo, .counts = counts };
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
            "fastScalarAgg", "fastIntHistogram", "fastTopStar",  "fastGroupAgg", "fastStrTop",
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
                    const st = try s.reduceInts(a, sm.ci, stats, &.{}, 0);
                    if (st.count > 0 and (@addWithOverflow(st.min, sm.offset)[1] != 0 or @addWithOverflow(st.max, sm.offset)[1] != 0)) return null;
                    const total: i128 = st.sum + @as(i128, sm.offset) * @as(i128, @intCast(st.count));
                    if (total < std.math.minInt(i64) or total > std.math.maxInt(i64)) return null;
                    vals[idx] = if (st.count == 0) .null else .{ .int = @intCast(total) };
                },
                .avg => |ci| {
                    const st = try s.reduceInts(a, ci, stats, &.{}, 0);
                    vals[idx] = if (st.count == 0) .null else .{ .float = @as(f64, @floatFromInt(st.sum)) / @as(f64, @floatFromInt(st.count)) };
                },
                .min_int => |ci| {
                    const st = try s.reduceInts(a, ci, stats, &.{}, 0);
                    vals[idx] = if (st.count == 0) .null else .{ .int = st.min };
                },
                .max_int => |ci| {
                    const st = try s.reduceInts(a, ci, stats, &.{}, 0);
                    vals[idx] = if (st.count == 0) .null else .{ .int = st.max };
                },
                .count_int => |ci| vals[idx] = .{ .int = @intCast((try s.reduceInts(a, ci, stats, &.{}, 0)).count) },
            }
        }
        const rows = try a.alloc([]db.Value, 1);
        rows[0] = vals;
        return .{ .names = spec.names, .rows = rows };
    }

    fn fastIntHistogram(s: Source, a: Alloc, stmt: sql.Stmt) !?RowSet {
        if (s.subset_mode) return null;
        if (stmt != .select) return null;
        const sel = stmt.select;
        if (sel.distinct or sel.join != null or sel.union_all != null or sel.extra_from.len != 0 or
            sel.from == null or sel.from.? != .table or
            sel.having != null or sel.offset != null or sel.with_ties) return null;
        const w = sel.where orelse return null;
        if (w.* != .binary) return null;
        const b = w.binary;
        var ci: usize = undefined;
        var lit: i64 = undefined;
        var op = b.op;
        if (op != .eq and op != .neq and op != .lt and op != .le and op != .gt and op != .ge) return null;
        if (colName(b.lhs)) |nm| {
            if (b.rhs.* != .int) return null;
            ci = colIndex(s.cols, nm) orelse return null;
            lit = b.rhs.int;
        } else if (colName(b.rhs)) |nm| {
            if (b.lhs.* != .int) return null;
            ci = colIndex(s.cols, nm) orelse return null;
            lit = b.lhs.int;
            op = flipOp(op);
        } else return null;
        if (s.cols[ci].kind != .int) return null;
        if (sel.items.len == 1 and sel.group_by.len == 0 and sel.order_by.len == 0 and sel.limit == null) {
            const e = sel.items[0].expr;
            if (e.* != .call or !std.ascii.eqlIgnoreCase(e.call.name, "count") or e.call.distinct or !(e.call.star or e.call.args.len == 0)) return null;
            const st = try s.histogram(a, ci) orelse return null;
            var total: u64 = 0;
            for (st.counts, 0..) |cnt, idx| {
                if (cnt == 0) continue;
                const v = st.lo + @as(i64, @intCast(idx));
                if (intCmp(v, op, lit)) total += cnt;
            }
            const names = try a.alloc([]const u8, 1);
            names[0] = sel.items[0].alias orelse "count";
            const rows = try a.alloc([]db.Value, 1);
            const row = try a.alloc(db.Value, 1);
            row[0] = .{ .int = @intCast(total) };
            rows[0] = row;
            return .{ .names = names, .rows = rows };
        }
        if (sel.items.len == 2 and sel.group_by.len == 1 and sel.order_by.len == 1 and !sel.order_by[0].desc) return null;
        if (sel.items.len != 2 or sel.group_by.len != 1 or sel.order_by.len != 1 or sel.limit != null or !sel.order_by[0].desc) return null;
        const gname = colName(sel.group_by[0]) orelse return null;
        const gci = colIndex(s.cols, gname) orelse return null;
        if (gci != ci) return null;
        const item0 = sel.items[0];
        if (colName(item0.expr)) |nm0| {
            const item_ci = colIndex(s.cols, nm0) orelse return null;
            if (item_ci != ci) return null;
        } else return null;
        const ce = sel.items[1].expr;
        if (ce.* != .call or !std.ascii.eqlIgnoreCase(ce.call.name, "count") or ce.call.distinct or !(ce.call.star or ce.call.args.len == 0)) return null;
        const cnt_name = sel.items[1].alias orelse "count";
        const oe = sel.order_by[0].expr;
        var order_ok = false;
        if (colName(oe)) |on| {
            order_ok = std.ascii.eqlIgnoreCase(on, cnt_name);
        } else if (oe.* == .call) {
            order_ok = std.ascii.eqlIgnoreCase(oe.call.name, "count") and !oe.call.distinct and (oe.call.star or oe.call.args.len == 0);
        }
        if (!order_ok) return null;
        const st = try s.histogram(a, ci) orelse return null;
        const Out = struct { key: i64, count: u64 };
        var list: std.ArrayList(Out) = .empty;
        defer list.deinit(a);
        for (st.counts, 0..) |cnt, idx| {
            if (cnt == 0) continue;
            const v = st.lo + @as(i64, @intCast(idx));
            if (!intCmp(v, op, lit)) continue;
            try list.append(a, .{ .key = v, .count = cnt });
        }
        std.mem.sort(Out, list.items, {}, struct {
            fn lt(_: void, x: Out, y: Out) bool {
                if (x.count != y.count) return x.count > y.count;
                return x.key < y.key;
            }
        }.lt);
        const names = try a.alloc([]const u8, 2);
        names[0] = item0.alias orelse s.cols[ci].name;
        names[1] = cnt_name;
        const rows = try a.alloc([]db.Value, list.items.len);
        for (list.items, 0..) |o, idx| {
            const row = try a.alloc(db.Value, 2);
            row[0] = .{ .int = o.key };
            row[1] = .{ .int = @intCast(o.count) };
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
            next: *std.atomic.Value(usize),
            total: *std.atomic.Value(u64),
            failed: *std.atomic.Value(bool),
            fn one(self: *@This(), g: Group, scratch: *std.ArrayList(u8)) !u64 {
                const pa = std.heap.page_allocator;
                const decode_start = Profile.start(self.s.prof);
                if (self.global) |d| {
                    const page = try Page.lengths(g, self.ci, pa, scratch);
                    Profile.end(self.s.prof, .decode, decode_start);
                    const map = try d.local(g.id, page.ndv);
                    const flags = try pa.alloc(bool, page.ndv);
                    defer pa.free(flags);
                    for (flags, 0..) |*m, id| {
                        const global_id = GlobalDict.at(map, id);
                        if (global_id >= self.matched.len) return error.BadSnapshot;
                        m.* = self.matched[global_id];
                    }
                    var total: u64 = 0;
                    for (0..g.rows) |row| total += @intFromBool(flags[try page.id(row)]);
                    return total;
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
                const lit = containsPattern(self.pat);
                for (matches, 0..) |*m, id| {
                    const text = v.str(id);
                    m.* = if (lit) |needle| containsBytes(text, needle) else fastLike(text, self.pat);
                }
                var hit: u64 = 0;
                for (0..g.rows) |row| {
                    if (!v.valid(row)) continue;
                    const id = v.code(row);
                    if (id >= v.n) return error.BadSnapshot;
                    if (matches[id]) hit += 1;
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
        var ctx = Ctx{ .cacheable = if (s.block_cache) |bc| raw_bytes <= bc.capacity else false, .global = global, .matched = matched, .s = s, .ci = cidx, .pat = pat, .next = &next, .total = &total, .failed = &failed };
        const nt = pool.count(s.groups.len);
        pool.drain(nt, &ctx, Ctx.run);
        if (failed.load(.acquire)) return error.BadSnapshot;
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
        const T = pool.count(s.groups.len);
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

        const PassCtx = struct {
            s: Source,
            ci: usize,
            k: usize,
            desc: bool,
            team: *Team,
            next: *std.atomic.Value(usize),
            err: *std.atomic.Value(u16),
            fn run(self: *@This()) void {
                const pa = std.heap.page_allocator;
                const ca2 = std.heap.c_allocator;
                var buf: std.ArrayList(u8) = .empty;
                defer buf.deinit(pa);
                while (true) {
                    const gi = self.next.fetchAdd(1, .monotonic);
                    if (gi >= self.s.groups.len) break;
                    const v = readStrView(self.s.groups[gi], self.ci, &buf, pa) catch |e| {
                        self.err.store(@intFromError(e), .release);
                        return;
                    };
                    self.team.cs.resize(ca2, v.n) catch |e| {
                        self.err.store(@intFromError(e), .release);
                        return;
                    };
                    v.histogram(self.team.cs.items) catch |e| {
                        self.err.store(@intFromError(e), .release);
                        return;
                    };
                    for (0..v.n) |code| {
                        const cnt = self.team.cs.items[code];
                        if (cnt == 0) continue;
                        const t = v.str(code);
                        if (t.len == 0) continue;
                        topStrAdd(ca2, &self.team.top, self.k, self.desc, t, cnt) catch |e| {
                            self.err.store(@intFromError(e), .release);
                            return;
                        };
                    }
                }
            }
        };
        var next = std.atomic.Value(usize).init(0);
        var err = std.atomic.Value(u16).init(0);
        const pcs = try ca.alloc(PassCtx, T);
        defer ca.free(pcs);
        for (0..T) |ti| {
            pcs[ti] = .{ .s = s, .ci = ci, .k = k, .desc = spec.desc, .team = &teams[ti], .next = &next, .err = &err };
        }
        pool.drain(T, pcs, PassCtx.run);
        const ec = err.load(.acquire);
        if (ec != 0) return @errorFromInt(ec);

        const Cand = struct { s: []const u8, count: u64 };
        var cands: std.ArrayList(Cand) = .empty;
        defer cands.deinit(ca);
        for (teams) |*w| for (w.top.items) |e| try cands.append(ca, .{ .s = e.s, .count = e.count });
        std.mem.sort(Cand, cands.items, spec.desc, struct {
            fn lt(desc: bool, x: Cand, y: Cand) bool {
                return topStrBetter(desc, x.s, y.s);
            }
        }.lt);
        var uniq: std.ArrayList(Cand) = .empty;
        defer uniq.deinit(ca);
        for (cands.items) |cand| {
            if (uniq.items.len > 0 and std.mem.eql(u8, uniq.items[uniq.items.len - 1].s, cand.s)) {
                uniq.items[uniq.items.len - 1].count += cand.count;
            } else try uniq.append(ca, cand);
        }

        const names = try a.alloc([]const u8, 1);
        names[0] = spec.alias;
        var rows: std.ArrayList([]db.Value) = .empty;
        for (uniq.items) |cand| {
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
        const Shard = StringShard(u64);
        const pa = std.heap.page_allocator;
        const NSH = 64;
        const shards = try Shard.init(NSH);
        defer Shard.deinit(shards);

        const Worker = struct {
            s: Source,
            spec: CompositeSpec,
            shards: []Shard,
            next: *std.atomic.Value(usize),
            err: *std.atomic.Value(u16),
            sbufs: [3]std.ArrayList(u8),
            selrows: std.ArrayList(u32) = .empty,
            keybuf: std.ArrayList(u8) = .empty,
            ibuf: std.ArrayList(u8) = .empty,
            local_arena: std.heap.ArenaAllocator,
            local_map: std.StringHashMap(u64),
            fn addShard(sh: *Shard, key: []const u8, cnt: u64) !void {
                while (sh.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
                defer sh.lock.store(false, .release);
                const salloc = sh.arena.allocator();
                const gop = try sh.map.getOrPut(key);
                if (!gop.found_existing) {
                    gop.key_ptr.* = try salloc.dupe(u8, key);
                    gop.value_ptr.* = cnt;
                } else gop.value_ptr.* += cnt;
            }
            fn run(w: *@This()) void {
                defer {
                    for (&w.sbufs) |*b| b.deinit(pa);
                    w.selrows.deinit(pa);
                    w.keybuf.deinit(pa);
                    w.ibuf.deinit(pa);
                    w.local_map.deinit();
                    w.local_arena.deinit();
                }
                while (true) {
                    const gi = w.next.fetchAdd(1, .monotonic);
                    if (gi >= w.s.groups.len) break;
                    w.one(w.s.groups[gi]) catch |e| {
                        w.err.store(@intFromError(e), .release);
                        return;
                    };
                }
                const merge_start = Profile.start(w.s.prof);
                defer Profile.end(w.s.prof, .merge, merge_start);
                var it = w.local_map.iterator();
                while (it.next()) |e| {
                    const key = e.key_ptr.*;
                    const h = std.hash.Wyhash.hash(0, key);
                    const sh = &w.shards[(@as(usize, @truncate(h)) ^ @as(usize, @truncate(h >> 32))) & (NSH - 1)];
                    addShard(sh, key, e.value_ptr.*) catch |e2| {
                        w.err.store(@intFromError(e2), .release);
                        return;
                    };
                }
            }
            fn one(w: *@This(), g: Group) !void {
                // Filter on narrow columns first. Compact in place before
                // opening any grouping columns or variable-length keys.
                try w.selrows.resize(pa, g.rows);
                for (w.selrows.items, 0..) |*row, i| row.* = @intCast(i);
                for (w.spec.int_preds) |pr| {
                    const t = Profile.start(w.s.prof);
                    const v = try readIntView(g, pr.ci, &w.ibuf, pa);
                    Profile.end(w.s.prof, .decode, t);
                    const f = Profile.start(w.s.prof);
                    defer Profile.end(w.s.prof, .filter, f);
                    w.selrows.items = filterInt(w.selrows.items, v, pr.op, pr.val);
                    if (w.selrows.items.len == 0) return;
                }
                for (w.spec.str_preds) |pr| {
                    const t = Profile.start(w.s.prof);
                    const v = try readStrView(g, pr.ci, &w.ibuf, pa);
                    Profile.end(w.s.prof, .decode, t);
                    const f = Profile.start(w.s.prof);
                    defer Profile.end(w.s.prof, .filter, f);
                    w.selrows.items = try filterStrings(w.selrows.items, v, pr, pa);
                    if (w.selrows.items.len == 0) return;
                }
                const decode_start = Profile.start(w.s.prof);
                var gviews: [3]Page = undefined;
                for (w.spec.g_int, 0..) |ci, idx|
                    gviews[idx] = try readIntView(g, ci, &w.sbufs[idx], pa);
                var views = ViewSet{ .pa = pa, .prof = null, .cache = w.s.block_cache };
                defer views.deinit();
                const rv = try views.add(g, w.spec.case_ci, w.selrows.items);
                const dv = try views.add(g, w.spec.other_ci, w.selrows.items);

                Profile.end(w.s.prof, .decode, decode_start);
                const hash_start = Profile.start(w.s.prof);
                defer Profile.end(w.s.prof, .hash, hash_start);
                for (w.selrows.items) |row| {
                    const a0 = gviews[0].integer(row);
                    const a1 = gviews[1].integer(row);
                    const a2 = gviews[2].integer(row);
                    var cond_true = true;
                    for (0..w.spec.ncond) |ci2| {
                        const gidx = w.spec.cond_gi[ci2];
                        const v: i64 = switch (gidx) {
                            0 => a0,
                            1 => a1,
                            else => a2,
                        };
                        if (v != w.spec.cond_val[ci2]) {
                            cond_true = false;
                            break;
                        }
                    }
                    const rcode = rv.code(row);
                    if (rcode >= rv.n) return error.BadSnapshot;
                    const src = if (cond_true) rv.str(rcode) else w.spec.else_lit;
                    const dcode = dv.code(row);
                    if (dcode >= dv.n) return error.BadSnapshot;
                    const dst = dv.str(dcode);

                    w.keybuf.clearRetainingCapacity();
                    var tmp: [8]u8 = undefined;
                    std.mem.writeInt(i64, &tmp, a0, .little);
                    try w.keybuf.appendSlice(pa, &tmp);
                    std.mem.writeInt(i64, &tmp, a1, .little);
                    try w.keybuf.appendSlice(pa, &tmp);
                    std.mem.writeInt(i64, &tmp, a2, .little);
                    try w.keybuf.appendSlice(pa, &tmp);
                    std.mem.writeInt(u32, tmp[0..4], @intCast(src.len), .little);
                    try w.keybuf.appendSlice(pa, tmp[0..4]);
                    try w.keybuf.appendSlice(pa, src);
                    std.mem.writeInt(u32, tmp[0..4], @intCast(dst.len), .little);
                    try w.keybuf.appendSlice(pa, tmp[0..4]);
                    try w.keybuf.appendSlice(pa, dst);

                    const lgop = try w.local_map.getOrPut(w.keybuf.items);
                    if (!lgop.found_existing) {
                        lgop.key_ptr.* = try w.local_arena.allocator().dupe(u8, w.keybuf.items);
                        lgop.value_ptr.* = 1;
                    } else lgop.value_ptr.* += 1;
                }
            }
        };

        const nt = pool.count(s.groups.len);
        var next = std.atomic.Value(usize).init(0);
        var err = std.atomic.Value(u16).init(0);
        const workers = try pa.alloc(Worker, nt);
        defer pa.free(workers);
        for (0..nt) |ti| {
            workers[ti] = .{ .s = s, .spec = spec, .shards = shards, .next = &next, .err = &err, .sbufs = @splat(.empty), .local_arena = std.heap.ArenaAllocator.init(pa), .local_map = undefined };
            workers[ti].local_map = std.StringHashMap(u64).init(workers[ti].local_arena.allocator());
        }
        pool.drain(nt, workers, Worker.run);
        const ec = err.load(.acquire);
        if (ec != 0) return @errorFromInt(ec);

        const Out = struct { key: []const u8, count: u64 };
        const reduction = Profile.start(s.prof);
        var top = try CountTop(Out).init(a, spec.limit + spec.offset);
        for (shards) |*sh| {
            var it = sh.map.iterator();
            while (it.next()) |e| top.offer(.{ .key = e.key_ptr.*, .count = e.value_ptr.* });
        }
        const winners = top.finish();
        Profile.end(s.prof, .merge, reduction);
        const start = @min(spec.offset, winners.len);
        const n = winners.len - start;
        const rows = try a.alloc([]db.Value, n);
        for (winners[start..], 0..) |o, idx| {
            const row = try a.alloc(db.Value, 6);
            const key = o.key;
            row[0] = .{ .int = std.mem.readInt(i64, key[0..8], .little) };
            row[1] = .{ .int = std.mem.readInt(i64, key[8..16], .little) };
            row[2] = .{ .int = std.mem.readInt(i64, key[16..24], .little) };
            const slen = std.mem.readInt(u32, key[24..28], .little);
            const sstart: usize = 28;
            const send = sstart + slen;
            if (send + 4 > key.len) return error.BadSnapshot;
            row[3] = .{ .text = try a.dupe(u8, key[sstart..send]) };
            const dlen = std.mem.readInt(u32, key[send..][0..4], .little);
            const dstart = send + 4;
            if (dstart + dlen > key.len) return error.BadSnapshot;
            row[4] = .{ .text = try a.dupe(u8, key[dstart..][0..dlen]) };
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
                    if (b.blocks) |bc| if (bc.get(page_key)) |raw| break :blk try strViewOf(raw, g.rows, block.width, block.mask);
                    const view = try readStrView(g, b.ci, &lane.buf, pa);
                    if (b.blocks) |bc| bc.store(page_key, lane.buf.items);
                    break :blk view;
                };
                lane.view = v;
                Profile.end(b.prof, .decode, t);
                const h0 = Profile.start(b.prof);
                defer Profile.end(b.prof, .hash, h0);
                try lane.counts.resize(pa, v.n);
                try v.histogram(lane.counts.items);
                for (&lane.lists) |*list| list.clearRetainingCapacity();
                var local = std.StringHashMap(RegexAcc).init(pa);
                defer local.deinit();
                for (lane.counts.items, 0..) |cnt, id| {
                    if (cnt == 0) continue;
                    const text = v.str(id);
                    if (transformed) {
                        if (text.len == 0) continue;
                        const tr = b.transform.?;
                        const key = (try tr.re.replaceView(lane.key_arena.allocator(), text, tr.replacement)) orelse text;
                        const gop = try local.getOrPut(key);
                        if (!gop.found_existing) gop.value_ptr.* = .{};
                        const acc = gop.value_ptr;
                        acc.count += cnt;
                        acc.sum += @as(u64, cnt) * text.len;
                        if (acc.min == null or std.mem.lessThan(u8, text, acc.min.?)) acc.min = text;
                    } else {
                        const h: u32 = @truncate(strTopHash(text));
                        try lane.lists[h >> 26].append(pa, .{ .code = @intCast(id), .count = cnt, .hash = h });
                    }
                }
                if (transformed) {
                    var it = local.iterator();
                    while (it.next()) |e| {
                        const key = e.key_ptr.*;
                        try lane.lists[strTopHash(key) & 63].append(pa, .{ .key = key, .acc = e.value_ptr.* });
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
                        const gop = try sh.map.getOrPut(pair.key);
                        if (!gop.found_existing) {
                            gop.key_ptr.* = try a.dupe(u8, pair.key);
                            gop.value_ptr.* = .{};
                        }
                        const acc = gop.value_ptr;
                        acc.count += pair.acc.count;
                        acc.sum += pair.acc.sum;
                        const m = pair.acc.min.?;
                        if (acc.min == null or std.mem.lessThan(u8, m, acc.min.?)) acc.min = try a.dupe(u8, m);
                    }
                }
            }
        };
        // One borrowed block per worker. Reuse its buffers across batches.
        const lanes = try pa.alloc(Lane, pool.count(s.groups.len));
        defer pa.free(lanes);
        for (lanes) |*lane| lane.* = .{ .key_arena = std.heap.ArenaAllocator.init(pa) };
        defer for (lanes) |*lane| {
            lane.buf.deinit(pa);
            lane.key_arena.deinit();
            lane.counts.deinit(pa);
            for (&lane.lists) |*list| list.deinit(pa);
        };
        var groups = s.groups;
        while (groups.len != 0) {
            const n = @min(groups.len, lanes.len);
            const batch = Batch{ .blocks = if (transformed) s.block_cache else null, .transform = transform, .mapping = mapping, .groups = groups[0..n], .ci = ci, .lanes = lanes[0..n], .shards = shards, .prof = s.prof };
            try c.Table.parallelFor(s.rows, n, batch, Batch.scan);
            try c.Table.parallelFor(s.rows, shards.len, batch, Batch.merge);
            groups = groups[n..];
        }
    }

    fn translatedTop(s: Source, a: Alloc, spec: StrTopSpec, mapping: Translation) !?RowSet {
        const pa = std.heap.page_allocator;
        const totals = try pa.alloc(u32, mapping.ids.len);
        defer pa.free(totals);
        @memset(totals, 0);
        const Scan = struct {
            groups: []Group,
            ci: usize,
            map: Translation,
            counts: []u32,
            fn run(ctx: @This(), gi: usize) anyerror!void {
                var buf: std.ArrayList(u8) = .empty;
                defer buf.deinit(pa);
                const g = ctx.groups[gi];
                const page = try Page.lengths(g, ctx.ci, pa, &buf);
                const ids = ctx.map.slots(gi);
                if (page.ndv > ids.len) return error.BadSnapshot;
                const local = try pa.alloc(u32, page.ndv);
                defer pa.free(local);
                const v = StrView{ .mask = null, .offs = page.offsets, .dict = &.{}, .codes = page.values, .width = @intCast(page.width), .n = page.ndv, .rows = g.rows };
                try v.histogram(local);
                for (local, 0..) |n, id| if (n != 0) {
                    _ = @atomicRmw(u32, &ctx.counts[ids[id]], .Add, n, .monotonic);
                };
            }
        };
        try c.Table.parallelFor(s.rows, s.groups.len, Scan{ .groups = s.groups, .ci = spec.str_ci, .map = mapping, .counts = totals }, Scan.run);
        // Find the kth count, retaining all ties for an exact lexical comparison.
        const Out = struct { key: []const u8, count: u64 };
        var cutoff = try CountTop(Out).init(a, spec.limit);
        for (totals) |n| if (n > 0) {
            if (cutoff.buffer.items.len >= spec.limit and n <= cutoff.buffer.items[spec.limit - 1].count) continue;
            cutoff.offer(.{ .key = "", .count = n });
        };
        const best = cutoff.finish();
        const floor = if (best.len == spec.limit) best[best.len - 1].count else 1;
        var top = try CountTop(Out).init(a, spec.limit);
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(pa);
        var candidates: usize = 0;
        for (s.groups, 0..) |g, gi| {
            var view: ?StrView = null;
            for (totals[mapping.starts[gi]..mapping.starts[gi + 1]], 0..) |n, id| {
                if (n < floor) continue;
                candidates += 1;
                if (candidates > 2 * spec.limit + 64) return null;
                if (view == null) view = try readStrView(g, spec.str_ci, &buf, pa);
                top.offer(.{ .key = try a.dupe(u8, view.?.str(id)), .count = n });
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
        for (spec.preds) |pr| {
            const ci0 = colIndex(s.cols, pr.col) orelse return null;
            all_cached = all_cached and cachedCol(s, ci0);
        }
        for (spec.cmp_preds) |pr| {
            const ci0 = colIndex(s.cols, pr.col) orelse return null;
            all_cached = all_cached and cachedCol(s, ci0);
        }
        for (spec.int_preds) |pr| {
            const ci0 = colIndex(s.cols, pr.col) orelse return null;
            all_cached = all_cached and cachedCol(s, ci0);
        }
        for (spec.aggs) |ag| switch (ag) {
            .min_str => |n| {
                const ci0 = colIndex(s.cols, n) orelse return null;
                all_cached = all_cached and cachedCol(s, ci0);
            },
            .count_distinct_int => |n| {
                const ci0 = colIndex(s.cols, n) orelse return null;
                all_cached = all_cached and cachedCol(s, ci0);
            },
            .count_star => {},
        };
        if (all_cached) return null;
        var only_group_filter = spec.int_preds.len == 0;
        for (spec.preds) |pr| {
            if (!std.ascii.eqlIgnoreCase(pr.col, spec.group)) only_group_filter = false;
        }
        for (spec.cmp_preds) |pr| {
            if (!std.ascii.eqlIgnoreCase(pr.col, spec.group)) only_group_filter = false;
        }
        // Merging a group key costs a global hash insert. Bail out when the
        // group column's local dictionaries are large enough that the normal
        // decode-and-group path is cheaper for a high-cardinality string
        // group column.
        var dict_bytes: u64 = 0;
        for (s.groups) |g| {
            const b = g.blocks[gci];
            const base: u64 = @as(u64, g.rows) * b.width + (g.rows + 7) / 8 + 16;
            if (b.raw > base) dict_bytes += b.raw - base;
        }
        if (only_group_filter and dict_bytes > (32 << 20)) return null;
        const pred_cis = try a.alloc(usize, spec.preds.len);
        for (spec.preds, 0..) |p, i| {
            const ci = colIndex(s.cols, p.col) orelse return null;
            if (s.cols[ci].kind != .str) return null;
            pred_cis[i] = ci;
        }
        const cmp_cis = try a.alloc(usize, spec.cmp_preds.len);
        for (spec.cmp_preds, 0..) |p, i| {
            const ci = colIndex(s.cols, p.col) orelse return null;
            if (s.cols[ci].kind != .str) return null;
            cmp_cis[i] = ci;
        }
        const int_cis = try a.alloc(usize, spec.int_preds.len);
        for (spec.int_preds, 0..) |p, i| {
            const ci = colIndex(s.cols, p.col) orelse return null;
            if (s.cols[ci].kind != .int) return null;
            int_cis[i] = ci;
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
            arena: std.heap.ArenaAllocator,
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
                const e = try self.entry(key);
                e.count += count;
                for (mins, 0..) |m, j| if (m) |s2| {
                    if (e.mins[j]) |old| {
                        if (std.mem.order(u8, s2, old) == .lt) e.mins[j] = try self.a.dupe(u8, s2);
                    } else e.mins[j] = try self.a.dupe(u8, s2);
                };
            }
            fn addDistinct(self: *@This(), key: []const u8, val: i64) !void {
                const e = try self.entry(key);
                try e.dist.put(self.a, @bitCast(val), {});
            }
        };

        // Keep one batch of views alive until every owner has drained it.
        const Pending = struct { key: []const u8, count: u64 = 0, mins: []const ?[]const u8 = &.{}, distinct: ?i64 = null };
        const Lane = struct {
            views: ViewSet,
            arena: std.heap.ArenaAllocator,
            lists: [32]std.ArrayList(Pending) = @splat(.empty),
            fn send(l: *@This(), item: Pending) !void {
                try l.lists[strTopHash(item.key) & 31].append(l.arena.allocator(), item);
            }
        };
        const Ctx = struct {
            s: Source,
            gci: usize,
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
                for (ctx.lanes) |*l| for (l.lists[i].items) |item| {
                    if (item.distinct) |v| try owner.addDistinct(item.key, v) else try owner.add(item.key, item.count, item.mins);
                };
            }
            const Pair = struct { g: u32, u: i64 };
            fn one(self: *const @This(), g: Group, lane: *Lane) !void {
                const pa = std.heap.page_allocator;
                const vs = &lane.views;
                const rows = try pa.alloc(u32, g.rows);
                defer pa.free(rows);
                for (rows, 0..) |*row, i| row.* = @intCast(i);
                var selected = rows;
                var scratch: std.ArrayList(u8) = .empty;
                defer scratch.deinit(pa);
                for (self.int_cis, self.ints) |ci, pr| {
                    selected = filterInt(selected, try readIntView(g, ci, &scratch, pa), pr.op, pr.val);
                    if (selected.len == 0) return;
                }
                for (self.cmp_cis, self.cmps) |ci, pr| {
                    const v = try vs.add(g, ci, if (ci != self.gci and selected.len <= 4096) selected else null);
                    const t = Profile.start(self.s.prof);
                    selected = try filterStrings(selected, v, pr, pa);
                    Profile.end(self.s.prof, .filter, t);
                    if (selected.len == 0) return;
                }
                for (self.pred_cis, self.preds) |ci, pr| {
                    const v = try vs.add(g, ci, if (ci != self.gci and selected.len <= 4096) selected else null);
                    const t = Profile.start(self.s.prof);
                    selected = try filterStrings(selected, v, pr, pa);
                    Profile.end(self.s.prof, .filter, t);
                    if (selected.len == 0) return;
                }
                const gv = try vs.add(g, self.gci, null);
                var minviews: [16]StrView = undefined;
                for (self.min_cis, 0..) |ci, j| minviews[j] = try vs.add(g, ci, selected);
                const dview = if (self.dist_ci) |ci| try readIntView(g, ci, &scratch, pa) else null;

                const h0 = Profile.start(self.s.prof);
                const counts = try pa.alloc(u64, gv.n);
                defer pa.free(counts);
                @memset(counts, 0);
                const mstate = try pa.alloc(u32, gv.n * self.nmins);
                defer pa.free(mstate);
                @memset(mstate, std.math.maxInt(u32));
                var pairs: std.ArrayList(Pair) = .empty;
                defer pairs.deinit(pa);

                for (selected) |row| {
                    if (!gv.valid(row)) continue;
                    const gc = gv.code(row);
                    if (gc >= gv.n) return error.BadSnapshot;
                    counts[gc] += 1;
                    for (minviews[0..self.nmins], 0..) |vv, j| {
                        if (!vv.valid(row)) continue;
                        const mc = vv.code(row);
                        if (mc >= vv.n) return error.BadSnapshot;
                        const slot = gc * self.nmins + j;
                        if (mstate[slot] == std.math.maxInt(u32) or std.mem.order(u8, vv.str(mc), vv.str(mstate[slot])) == .lt) mstate[slot] = mc;
                    }
                    if (dview) |d| if (d.valid(row)) try pairs.append(pa, .{ .g = gc, .u = d.integer(row) });
                }

                Profile.end(self.s.prof, .hash, h0);
                const m0 = Profile.start(self.s.prof);
                defer Profile.end(self.s.prof, .merge, m0);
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
                    try lane.send(.{ .key = gv.str(gc), .count = counts[gc], .mins = if (self.nmins == 0) &.{} else try lane.arena.allocator().dupe(?[]const u8, localmins) });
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
                        try lane.send(.{ .key = key, .distinct = pairs.items[i].u });
                    }
                }
            }
        };
        const pa = std.heap.page_allocator;
        var owners: [32]Merge = undefined;
        for (&owners) |*owner| {
            owner.arena = std.heap.ArenaAllocator.init(pa);
            owner.a = owner.arena.allocator();
            owner.map = std.StringHashMap(GroupEntry).init(owner.a);
            owner.nagg = spec.aggs.len;
        }
        defer for (&owners) |*owner| owner.arena.deinit();
        const lanes = try a.alloc(Lane, pool.count(s.groups.len));
        var groups = s.groups;
        while (groups.len != 0) {
            const batch = lanes[0..@min(groups.len, lanes.len)];
            for (batch) |*l| l.* = .{ .views = .{ .cache = s.block_cache, .pa = pa, .prof = s.prof }, .arena = std.heap.ArenaAllocator.init(pa) };
            defer for (batch) |*l| {
                l.views.deinit();
                l.arena.deinit();
            };
            var ctx = Ctx{ .s = s, .gci = gci, .pred_cis = pred_cis, .preds = spec.preds, .cmp_cis = cmp_cis, .cmps = spec.cmp_preds, .int_cis = int_cis, .ints = spec.int_preds, .min_cis = min_cis, .nmins = nmins, .dist_ci = dist_ci, .nagg = spec.aggs.len, .min_agg_idx = min_aggs.items, .lanes = batch, .owners = &owners };
            ctx.s.groups = groups[0..batch.len];
            try c.Table.parallelFor(s.rows, batch.len, ctx, Ctx.scan);
            try c.Table.parallelFor(s.rows, owners.len, ctx, Ctx.combine);
            groups = groups[batch.len..];
        }

        const Out = struct { key: []const u8, entry: *GroupEntry };
        const reduction = Profile.start(s.prof);
        var top = try CountTop(Out).init(a, spec.limit + spec.offset);
        for (&owners) |*owner| {
            var it = owner.map.iterator();
            while (it.next()) |e| top.offer(.{ .key = e.key_ptr.*, .entry = e.value_ptr });
        }
        const winners = top.finish();
        Profile.end(s.prof, .merge, reduction);
        const start = @min(spec.offset, winners.len);
        const n = winners.len - start;
        const rows = try a.alloc([]db.Value, n);
        for (winners[start..], 0..) |o, i| {
            const row = try a.alloc(db.Value, 1 + spec.aggs.len);
            row[0] = .{ .text = try a.dupe(u8, o.key) };
            for (spec.aggs, 0..) |agg, j| row[1 + j] = switch (agg) {
                .min_str => if (o.entry.mins[j]) |m| db.Value{ .text = try a.dupe(u8, m) } else db.Value.null,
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
            next: *std.atomic.Value(usize),
            merge: *Merge,
            failed: *std.atomic.Value(bool),
            fn one(self: *@This(), g: Group) !void {
                const pa = std.heap.page_allocator;
                var ibuf: std.ArrayList(u8) = .empty;
                defer ibuf.deinit(pa);
                var sbuf: std.ArrayList(u8) = .empty;
                defer sbuf.deinit(pa);
                const t = Profile.start(self.s.prof);
                const gv = try readIntView(g, self.gci, &ibuf, pa);
                const vv = try Page.lengths(g, self.vci, pa, &sbuf);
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
        const nt = pool.count(s.groups.len);
        pool.drain(nt, &ctx, Ctx.run);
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
        const transform = RegexTransform{ .re = &re, .replacement = spec.replacement };
        var hkey = mixKey(0x484f5354, @intCast(ci));
        hkey = mixKeyBytes(hkey, spec.col);
        hkey = mixKeyBytes(hkey, spec.pattern);
        hkey = mixKeyBytes(hkey, spec.replacement);
        hkey = mixKey(hkey, spec.having_min);
        hkey = mixKey(hkey, spec.limit);
        if (!s.subset_mode) if (s.top_cache) |tc| {
            if (try tc.getRows(hkey, a)) |rs| return rs;
        };

        const Shard = StringShard(RegexAcc);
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
            row[3] = if (o.acc.min) |m| .{ .text = try a.dupe(u8, m) } else .null;
            rows[i] = row;
        }
        const rs = RowSet{ .names = spec.names, .rows = rows };
        if (!s.subset_mode) if (s.top_cache) |tc| tc.putRows(hkey, rs);
        return rs;
    }
    fn fastTopStar(s: Source, a: Alloc, stmt: sql.Stmt) !?RowSet {
        if (stmt != .select) return null;
        const sel = stmt.select;
        if (sel.distinct or sel.join != null or sel.union_all != null or sel.extra_from.len != 0 or
            sel.from == null or sel.from.? != .table or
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
            if (l.negated or l.ci or l.similar or l.escape != '\\' or l.operand.* != .column or l.pattern.* != .string) return null;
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
            local: std.ArrayList(TopRow) = .empty,
            fn insertLocal(self: *@This(), cand: TopRow) !void {
                const lan = std.heap.c_allocator;
                const h = &self.local;
                if (h.items.len < self.k) {
                    var pos = h.items.len;
                    while (pos > 0 and topRowLess(self.desc, cand, h.items[pos - 1])) : (pos -= 1) {}
                    try h.append(lan, cand);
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
            fn mergeLocal(self: *@This()) !void {
                if (self.local.items.len == 0) return;
                while (self.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
                defer self.lock.store(false, .release);
                const h = self.hits;
                for (self.local.items) |cand| {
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
            }
            fn one(self: *@This(), gi: usize, ibuf: *std.ArrayList(u8), sbuf: *std.ArrayList(u8)) !void {
                const pa = std.heap.page_allocator;
                const g = self.s.groups[gi];
                const block = g.blocks[self.oci];
                if (block.mask) return error.BadSnapshot;
                // A group's best possible row must beat the worker's kth row.
                if (self.local.items.len == self.k) {
                    const best = TopRow{ .group = gi, .row = 0, .value = if (self.desc) block.hi else block.lo };
                    if (!topRowLess(self.desc, best, self.local.items[self.k - 1])) return;
                }
                const gv = try readIntView(g, self.oci, ibuf, pa);
                var fv: ?StrView = null;
                var fm: []bool = &.{};
                if (self.fci) |fi| {
                    const f = try readStrView(g, fi, sbuf, pa);
                    fv = f;
                    fm = try pa.alloc(bool, f.n);
                    for (0..f.n) |i| fm[i] = fastLike(f.str(i), self.pat);
                }
                defer if (fm.len != 0) pa.free(fm);
                for (0..g.rows) |row| {
                    if (fv) |f| {
                        if (!f.valid(row)) continue;
                        const code = f.code(row);
                        if (code >= f.n or !fm[code]) continue;
                    }
                    try self.insertLocal(.{ .group = gi, .row = row, .value = gv.integer(row) });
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
                self.mergeLocal() catch {
                    self.failed.store(true, .release);
                    return;
                };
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
            const nt = pool.count(s.groups.len);
            const ctxs = try std.heap.c_allocator.alloc(Ctx, nt);
            defer std.heap.c_allocator.free(ctxs);
            for (ctxs) |*ctx| ctx.* = .{ .s = s, .oci = oci, .fci = fci, .pat = pat, .desc = order.desc, .k = k, .next = &next, .lock = &lock, .hits = &hits, .a = a, .failed = &failed };
            pool.drain(nt, ctxs, Ctx.run);
            for (ctxs) |*ctx| ctx.local.deinit(std.heap.c_allocator);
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
            pool.drain(@min(pool.count(tasks.len), 8), &wctx, WCtx.run);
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
            next: *std.atomic.Value(usize),
            err: *std.atomic.Value(u16),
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
            fn run(self: *@This()) void {
                const pa2 = std.heap.page_allocator;
                var scratch: std.ArrayList(u8) = .empty;
                defer scratch.deinit(pa2);
                while (true) {
                    const gi = self.next.fetchAdd(1, .monotonic);
                    if (gi >= self.s.groups.len) break;
                    self.one(gi, &scratch) catch |e| {
                        self.err.store(@intFromError(e), .release);
                        return;
                    };
                }
            }
        };
        var next = std.atomic.Value(usize).init(0);
        var err = std.atomic.Value(u16).init(0);
        var ctx = Ctx{ .s = s, .t = t, .i = i, .ci = ci, .width = width, .dest = dest.*, .starts = starts, .next = &next, .err = &err };
        const nt = @min(workers, s.groups.len);
        pool.drain(nt, &ctx, Ctx.run);
        const ec = err.load(.acquire);
        if (ec != 0) return @errorFromInt(ec);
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
                dict: GlobalDict,
                dest: []u32,
                bases: []usize,
                fn run(x: @This(), gi: usize) anyerror!void {
                    var buf: std.ArrayList(u8) = .empty;
                    defer buf.deinit(pa);
                    const g = x.groups[gi];
                    const page = try Page.lengths(g, x.ci, pa, &buf);
                    const map = try x.dict.local(gi, page.ndv);
                    for (0..page.ndv) |k| if (GlobalDict.at(map, k) >= x.dict.offsets.len - 1) return error.BadSnapshot;
                    for (x.dest[x.bases[gi]..][0..g.rows], 0..) |*id, row| id.* = GlobalDict.at(map, try page.id(row));
                }
            };
            try c.Table.parallelFor(s.rows, s.groups.len, Expand{ .groups = s.groups, .ci = ci, .dict = d, .dest = ids, .bases = starts }, Expand.run);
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
            next: *std.atomic.Value(usize),
            err: *std.atomic.Value(u16),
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
            fn run(self: *@This()) void {
                const pa2 = std.heap.page_allocator;
                var scratch: std.ArrayList(u8) = .empty;
                defer scratch.deinit(pa2);
                while (true) {
                    const gi = self.next.fetchAdd(1, .monotonic);
                    if (gi >= self.s.groups.len) break;
                    self.one(gi, &scratch) catch |e| {
                        self.err.store(@intFromError(e), .release);
                        return;
                    };
                }
            }
        };
        var next = std.atomic.Value(usize).init(0);
        var err = std.atomic.Value(u16).init(0);
        var ctx = Ctx{ .s = s, .t = t, .i = i, .ci = ci, .ids = ids, .starts = starts, .shards = shards, .next_id = &next_id, .next = &next, .err = &err };
        const nt = @min(workers, s.groups.len);
        pool.drain(nt, &ctx, Ctx.run);
        const ec = err.load(.acquire);
        if (ec != 0) return @errorFromInt(ec);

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
            const page = if (kind == .str and g.pick != null)
                try Page.gather(g, ci, g.pick.?, gpa, &scratch)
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

    // Only IDs referenced by rows may be read from this view. Reserve the
    // original address range, but touch only pages intersecting those IDs.
    fn gather(g: Group, ci: usize, rows: []const u32, a: Alloc, scratch: *std.ArrayList(u8)) !Page {
        const b = g.blocks[ci];
        if (rows.len > 4096 or b.lo <= 0) return open(g, ci, .str, a, scratch);
        const first: usize = @as(u32, @truncate(@as(u64, @intCast(b.lo))));
        if (first + 8 > b.data.len) return error.BadSnapshot;
        var index = Reader{ .rest = b.data[first..] };
        const magic = try index.read(u32);
        if (magic != 0x184D2A50 and magic != 0x184D2A51) return open(g, ci, .str, a, scratch);
        try scratch.ensureTotalCapacityPrecise(a, b.raw);
        var page = try lengths(g, ci, a, scratch);
        const text_len = b.raw - scratch.items.len;
        if (page.offset(page.ndv) != text_len) return error.BadSnapshot;
        const stride: usize = if (magic == 0x184D2A50) 256 * 1024 else 1024 * 1024;
        const count = (text_len + stride - 1) / stride;
        if (try index.read(u32) != 4 * count) return error.BadSnapshot;
        const needed = try a.alloc(bool, count);
        defer a.free(needed);
        @memset(needed, false);
        for (rows) |row| {
            const code = try page.id(row);
            const lo = page.offset(code);
            const hi = page.offset(code + 1);
            if (hi < lo or hi > text_len) return error.BadSnapshot;
            if (hi != lo) @memset(needed[lo / stride .. (hi - 1) / stride + 1], true);
        }
        const bytes = scratch.addManyAsSliceAssumeCapacity(text_len);
        var pos = first + 8 + 4 * count;
        const end = b.data.len - @as(usize, @intCast(b.hi));
        for (needed, 0..) |read, i| {
            const size = try index.read(u32);
            if (size == 0 or pos + size > end) return error.BadSnapshot;
            if (read) try c.zstdDecompressInto(bytes[i * stride .. @min(bytes.len, (i + 1) * stride)], b.data[pos..][0..size]);
            pos += size;
        }
        if (pos != end) return error.BadSnapshot;
        page.bytes = bytes;
        return page;
    }

    // Large strings have concatenated Zstd frames. Full scans
    // still decode the original ZRG1 payload with a single call.
    fn lengths(g: Group, ci: usize, a: Alloc, scratch: *std.ArrayList(u8)) !Page {
        const b = g.blocks[ci];
        if (b.lo == 0 and b.hi == 0) return open(g, ci, .str, a, scratch);
        if (b.lo <= 0 or b.hi <= 0 or b.hi >= b.data.len) return error.BadSnapshot;
        const prefix: usize = @intCast(b.lo >> 32);
        const first: usize = @as(u32, @truncate(@as(u64, @intCast(b.lo))));
        const last = b.data.len - @as(usize, @intCast(b.hi));
        const size = g.rows * b.width;
        if (first >= last or prefix + size > b.raw) return error.BadSnapshot;
        try scratch.resize(a, prefix + size);
        try c.zstdDecompressInto(scratch.items[0..prefix], b.data[0..first]);
        try c.zstdDecompressInto(scratch.items[prefix..], b.data[last..]);
        return parse(scratch.items, g.rows, b, .str, true);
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
        if (hi < lo or hi > p.bytes.len) return error.BadSnapshot;
        return p.bytes[lo..hi];
    }
};

const Predicate = struct {
    ci: usize,
    predicate: union(enum) { int: i64, contains: []const u8, text: CmpPred },
    fn parse(s: Source, e: *sql.Expr) ?Predicate {
        if (e.* == .binary) {
            const b = e.binary;
            if ((b.op == .eq or b.op == .neq) and b.lhs.* == .column and b.rhs.* == .string) {
                const ci = colIndex(s.cols, b.lhs.column) orelse return null;
                if (s.cols[ci].kind != .str) return null;
                return .{ .ci = ci, .predicate = .{ .text = .{ .col = b.lhs.column, .op = b.op, .lit = b.rhs.string } } };
            }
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
        std.mem.sort(Predicate, p.filters.items, {}, struct {
            fn less(_: void, x: Predicate, y: Predicate) bool {
                return cost(x) < cost(y);
            }
            fn cost(x: Predicate) u8 {
                return switch (x.predicate) {
                    .int => 0,
                    .text => |v| if (v.lit.len == 0) @as(u8, 1) else 2,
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
        // Visit the most promising blocks first. Preserve original group IDs
        // for stable ties and for the final gather.
        var bound = std.atomic.Value(i64).init(if (p.desc) std.math.minInt(i64) else std.math.maxInt(i64));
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
        const work = Work{ .bound = &bound, .visit = visit, .prof = s.prof, .plan = p, .groups = s.groups, .parts = parts, .gpa = gpa };
        defer for (parts) |part| {
            gpa.free(part.rows);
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
                group.pick = try a.dupe(u32, part.rows[0..take]);
                try kept.append(a, group);
            }
            result.rows += take;
        }
        result.groups = kept.items;
        return result;
    }

    const Work = struct {
        prof: ?*Profile,
        plan: Plan,
        groups: []Group,
        parts: []Part,
        gpa: Alloc,
        bound: *std.atomic.Value(i64),
        visit: []const usize,
        fn run(w: @This(), index_in_queue: usize) anyerror!void {
            const gi = if (w.visit.len == 0) index_in_queue else w.visit[index_in_queue];
            const g = w.groups[gi];
            const p = w.plan;
            if (p.order) |ci| {
                const blk = g.blocks[ci];
                const cutoff = w.bound.load(.monotonic);
                if (if (p.desc) blk.hi < cutoff else blk.lo > cutoff) return;
            }
            const out = &w.parts[gi];
            var scratch: std.ArrayList(u8) = .empty;
            defer scratch.deinit(w.gpa);
            const rows = try w.gpa.alloc(u32, g.rows);
            defer w.gpa.free(rows);
            const dense = p.filters.items.len > 0 and p.filters.items[0].predicate == .int;
            if (!dense) {
                for (rows, 0..) |*v, i| v.* = @intCast(i);
            }
            var selected = rows;
            for (p.filters.items, 0..) |pred, index| {
                const t0 = Profile.start(w.prof);
                switch (pred.predicate) {
                    .int => |v| {
                        const page = try readIntView(g, pred.ci, &scratch, w.gpa);
                        Profile.end(w.prof, .decode, t0);
                        const t = Profile.start(w.prof);
                        selected = if (dense and index == 0) equalRows(rows, page, v) else filterInt(selected, page, .eq, v);
                        Profile.end(w.prof, .filter, t);
                    },
                    inline .contains, .text => |lit| {
                        if (@TypeOf(lit) == CmpPred and lit.lit.len == 0) {
                            const page = try Page.lengths(g, pred.ci, w.gpa, &scratch);
                            var kept: usize = 0;
                            for (selected) |row| {
                                if (!page.valid(row)) continue;
                                const id = try page.id(row);
                                if ((page.offset(id) == page.offset(id + 1)) != (lit.op == .eq)) continue;
                                selected[kept] = row;
                                kept += 1;
                            }
                            selected = selected[0..kept];
                            if (kept == 0) return;
                            continue;
                        }
                        var views = ViewSet{ .pa = w.gpa, .prof = null, .cache = null };
                        defer views.deinit();
                        const view = try views.add(g, pred.ci, selected);
                        Profile.end(w.prof, .decode, t0);
                        const t = Profile.start(w.prof);
                        selected = try filterStrings(selected, view, lit, w.gpa);
                        Profile.end(w.prof, .filter, t);
                    },
                }
                if (selected.len == 0) return;
            }
            const n = selected.len;
            out.count = n;
            if (p.count_only) return;
            const take = if (p.k == 0) n else @min(n, p.k);
            out.rows = try w.gpa.dupe(u32, rows[0..take]);
            if (p.order) |ci| {
                const page = try Page.open(g, ci, .int, w.gpa, &scratch);
                // Keep the best K plus at most K challengers. Rows arrive in
                // input order, so a tie never displaces an earlier winner.
                var buf: std.ArrayList(u8) = .empty;
                defer buf.deinit(w.gpa);
                const tie: ?Page = if (p.tie) |ti| try Page.gather(g, ti, selected, w.gpa, &buf) else null;
                const hits = try w.gpa.alloc(Hit, take * 2);
                defer w.gpa.free(hits);
                var used: usize = 0;
                for (rows[0..n]) |row| {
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
                // Only a complete local K proves a bound. Equal primary
                // keys may still win on a secondary key or input order.
                if (take == p.k) {
                    const kth = hits[take - 1].key;
                    _ = if (p.desc) w.bound.fetchMax(kth, .monotonic) else w.bound.fetchMin(kth, .monotonic);
                }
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
