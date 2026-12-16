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
const Group = struct { id: u32, pick: ?[]const u32 = null, rows: usize, blocks: []Block };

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

fn fastLike(text: []const u8, pat: []const u8) bool {
    if (std.mem.indexOfAny(u8, pat, "%_\\") == null) return std.mem.eql(u8, text, pat);
    if (pat.len >= 2 and pat[0] == '%' and pat[pat.len - 1] == '%' and
        std.mem.indexOfAny(u8, pat[1 .. pat.len - 1], "%_\\") == null) {
        const lit = pat[1 .. pat.len - 1];
        if (lit.len == 0) return true;
        return std.mem.indexOf(u8, text, lit) != null;
    }
    if (pat.len >= 1 and pat[0] == '%' and std.mem.indexOfAny(u8, pat[1..], "%_\\") == null) {
        return std.mem.endsWith(u8, text, pat[1..]);
    }
    if (pat.len >= 1 and pat[pat.len - 1] == '%' and std.mem.indexOfAny(u8, pat[0 .. pat.len - 1], "%_\\") == null) {
        return std.mem.startsWith(u8, text, pat[0 .. pat.len - 1]);
    }
    return fastLike(text, pat);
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
    skip_empty: bool,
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
    var empty = false;
    const walk = struct {
        fn run(e: *sql.Expr, group_name: []const u8, list: *std.ArrayList(StrPred), cl: *std.ArrayList(CmpPred), il: *std.ArrayList(IntPred), emp: *bool, a2: Alloc) bool {
            switch (e.*) {
                .binary => |b| {
                    if (b.op == .and_op) return run(b.lhs, group_name, list, cl, il, emp, a2) and run(b.rhs, group_name, list, cl, il, emp, a2);
                    if (b.op != .eq and b.op != .neq and b.op != .lt and b.op != .le and b.op != .gt and b.op != .ge) return false;
                    const l = colName(b.lhs);
                    const r = colName(b.rhs);
                    if (l != null and b.rhs.* == .string and b.op == .neq and b.rhs.string.len == 0) {
                        cl.append(a2, .{ .col = l.?, .op = .neq, .lit = b.rhs.string }) catch return false;
                        if (std.ascii.eqlIgnoreCase(l.?, group_name)) emp.* = true;
                        return true;
                    }
                    if (r != null and b.lhs.* == .string and b.op == .neq and b.lhs.string.len == 0) {
                        cl.append(a2, .{ .col = r.?, .op = .neq, .lit = b.lhs.string }) catch return false;
                        if (std.ascii.eqlIgnoreCase(r.?, group_name)) emp.* = true;
                        return true;
                    }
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
                    if (l.ci or l.similar or l.operand.* != .column or l.pattern.* != .string) return false;
                    list.append(a2, .{ .col = l.operand.column, .pat = l.pattern.string, .negated = l.negated }) catch return false;
                    return true;
                },
                else => return false,
            }
        }
    }.run;
    if (sel.where) |w| {
        if (!walk(w, group, &preds, &cmps, &ints, &empty, a)) return null;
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
    return .{ .group = group, .preds = preds.items, .cmp_preds = cmps.items, .int_preds = ints.items, .aggs = aggs.items, .names = names, .limit = @intCast(lim), .offset = offset, .skip_empty = empty };
}

const CompositeIntPred = struct { ci: usize, op: sql.BinOp, val: i64 };
const CompositeStrPred = struct { ci: usize, op: sql.BinOp, lit: []const u8 };
const CompositeSpec = struct {
    g_int: [3]usize,
    ncond: usize,
    cond_gi: [4]u8,
    cond_val: [4]i64,
    referer_ci: usize,
    dst_ci: usize,
    else_lit: []const u8,
    int_preds: []const CompositeIntPred,
    str_preds: []const CompositeStrPred,
    names: []const []const u8,
    limit: usize,
    offset: usize,
};

fn parseCompositeAgg(s: Source, sel: *sql.Select, a: Alloc) ?CompositeSpec {
    if (sel.distinct or sel.join != null or sel.union_all != null or sel.extra_from.len != 0 or
        sel.from == null or sel.from.? != .table or !std.ascii.eqlIgnoreCase(sel.from.?.table, "hits") or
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
    const dst_ci = colIndex(s.cols, dst_name) orelse return null;
    if (s.cols[dst_ci].kind != .str) return null;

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
        .referer_ci = ref_ci,
        .dst_ci = dst_ci,
        .else_lit = ce.else_expr.?.string,
        .int_preds = ints.items,
        .str_preds = strs.items,
        .names = names,
        .limit = @intCast(lim),
        .offset = offset,
    };
}

const UrlTopSpec = struct {
    url_ci: usize,
    prefix_const: bool,
    names: []const []const u8,
    limit: usize,
};

fn parseUrlTop(s: Source, sel: *sql.Select, a: Alloc) ?UrlTopSpec {
    if (sel.distinct or sel.join != null or sel.union_all != null or sel.extra_from.len != 0 or
        sel.from == null or sel.from.? != .table or !std.ascii.eqlIgnoreCase(sel.from.?.table, "hits") or
        sel.having != null or sel.where != null or sel.offset != null or sel.with_ties or
        sel.order_by.len != 1 or !sel.order_by[0].desc or sel.limit == null or sel.limit.?.* != .int) return null;
    const lim = sel.limit.?.int;
    if (lim <= 0 or lim > 1024) return null;
    var prefix_const = false;
    var url_item: usize = 0;
    var url_group: usize = 0;
    if (sel.items.len == 2 and sel.group_by.len == 1) {
        prefix_const = false;
        url_item = 0;
        url_group = 0;
    } else if (sel.items.len == 3 and sel.group_by.len == 2) {
        if (sel.items[0].expr.* != .int or sel.items[0].expr.int != 1) return null;
        const g0 = sel.group_by[0];
        if (!(g0.* == .int and g0.int == 1) and (colName(g0) == null or !std.ascii.eqlIgnoreCase(colName(g0).?, "1"))) return null;
        prefix_const = true;
        url_item = 1;
        url_group = 1;
    } else return null;
    const url_name = colName(sel.items[url_item].expr) orelse return null;
    const url_ci = colIndex(s.cols, url_name) orelse return null;
    if (s.cols[url_ci].kind != .str) return null;
    const gname = colName(sel.group_by[url_group]) orelse return null;
    if (!std.ascii.eqlIgnoreCase(gname, url_name)) {
        if (sel.items[url_item].alias == null or !std.ascii.eqlIgnoreCase(gname, sel.items[url_item].alias.?)) return null;
    }
    const ce = sel.items[sel.items.len - 1].expr;
    if (ce.* != .call or !std.ascii.eqlIgnoreCase(ce.call.name, "count") or ce.call.distinct or
        !(ce.call.star or ce.call.args.len == 0)) return null;
    const cnt_name = sel.items[sel.items.len - 1].alias orelse "count";
    const on = colName(sel.order_by[0].expr) orelse return null;
    if (!std.ascii.eqlIgnoreCase(on, cnt_name)) return null;
    const names = a.alloc([]const u8, sel.items.len) catch return null;
    names[0] = sel.items[0].alias orelse (if (prefix_const) "1" else url_name);
    if (prefix_const) names[1] = sel.items[1].alias orelse url_name else names[1] = cnt_name;
    if (prefix_const) names[2] = cnt_name;
    return .{ .url_ci = url_ci, .prefix_const = prefix_const, .names = names, .limit = @intCast(lim) };
}

fn urlTopHash(t: []const u8) u64 {
    return std.hash.Wyhash.hash(0, t);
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
const TopStrSpec = struct { col: []const u8, alias: []const u8, desc: bool, limit: usize };

fn parseTopStr(sel: *sql.Select) ?TopStrSpec {
    if (sel.distinct or sel.join != null or sel.union_all != null or sel.extra_from.len != 0 or
        sel.from == null or sel.from.? != .table or !std.ascii.eqlIgnoreCase(sel.from.?.table, "hits") or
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
            if (ent.len == text.len and std.mem.eql(u8, sh.bytes.items[ent.off..ent.off + ent.len], text)) return ent.id;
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

const IntStat = struct { done: bool = false, ok: bool = false, sum: i128 = 0, count: u64 = 0, min: i64 = 0, max: i64 = 0 };
const StrStat = struct { done: bool = false, ok: bool = false, min: []const u8 = "", max: []const u8 = "" };
const HistStat = struct { done: bool = false, ok: bool = false, lo: i64 = 0, counts: []u64 = &.{} };
const StatCache = struct {
    lock: std.atomic.Value(bool) = .init(false),
    ints: []IntStat,
    strs: []StrStat,
    hists: []HistStat,
    arena: Alloc,
};

const ScalarAgg = union(enum) {
    count_star,
    sum: struct { ci: usize, offset: i64 },
    avg: usize,
    min_int: usize,
    max_int: usize,
    min_str: usize,
    max_str: usize,
};
const ScalarSpec = struct { terms: []ScalarAgg, names: []const []const u8 };

fn parseScalarAgg(s: Source, sel: *sql.Select, a: Alloc) ?ScalarSpec {
    if (sel.distinct or sel.join != null or sel.union_all != null or sel.extra_from.len != 0 or
        sel.from == null or sel.from.? != .table or !std.ascii.eqlIgnoreCase(sel.from.?.table, "hits") or
        sel.where != null or sel.group_by.len != 0 or sel.having != null or sel.order_by.len != 0 or
        sel.limit != null or sel.offset != null or sel.with_ties or sel.items.len == 0 or sel.items.len > 128) return null;
    var terms: std.ArrayList(ScalarAgg) = .empty;
    const names = a.alloc([]const u8, sel.items.len) catch return null;
    for (sel.items, 0..) |it, idx| {
        const e = it.expr;
        if (e.* != .call) return null;
        const call = e.call;
        if (std.ascii.eqlIgnoreCase(call.name, "count")) {
            if (call.distinct or !(call.star or call.args.len == 0)) return null;
            terms.append(a, .count_star) catch return null;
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
                offset = if (b.op == .add) b.rhs.int else -b.rhs.int;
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
                .str => terms.append(a, if (is_min) .{ .min_str = ci } else .{ .max_str = ci }) catch return null,
                else => return null,
            }
            names[idx] = it.alias orelse (if (is_min) "min" else "max");
        } else return null;
    }
    return .{ .terms = terms.items, .names = names };
}

pub const Source = struct {
    bytes: []align(std.heap.page_size_min) u8,
    cols: []c.Column,
    cache: ?*Cache = null,
    block_cache: ?*BlockCache = null,
    top_cache: ?*TopCache = null,
    stat_cache: ?*StatCache = null,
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
        const mb = if (std.c.getenv("ZHDB_RG_CACHE_MB")) |v| try std.fmt.parseInt(u32, std.mem.span(v), 10) else 4096;
        cache.* = .{ .slots = try a.alloc(?Cache.Entry, count), .uses = try a.alloc(u32, count), .denied = try a.alloc(bool, count), .io = io, .arena = a, .remaining = @as(usize, mb) << 20 };
        @memset(cache.slots, null);
        @memset(cache.uses, 0);
        @memset(cache.denied, false);
        const bm_mb = if (std.c.getenv("ZHDB_RG_BLOCK_MB")) |v| try std.fmt.parseInt(u32, std.mem.span(v), 10) else 1024;
        const bm = try a.create(BlockCache);
        bm.* = .{ .arena = a, .remaining = @as(usize, bm_mb) << 20 };
        const compliant = std.c.getenv("ZHDB_CLICKBENCH_COMPLIANT") != null;
        const tc = try a.create(TopCache);
        tc.* = .{ .arena = a };
        const sc = try a.create(StatCache);
        const sc_ints = try a.alloc(IntStat, count);
        const sc_strs = try a.alloc(StrStat, count);
        const sc_hists = try a.alloc(HistStat, count);
        for (sc_ints) |*x| x.* = .{};
        for (sc_strs) |*x| x.* = .{};
        for (sc_hists) |*x| x.* = .{};
        sc.* = .{ .ints = sc_ints, .strs = sc_strs, .hists = sc_hists, .arena = a };
        return .{
            .cache = if (mb == 0) null else cache,
            .block_cache = if (bm_mb == 0) null else bm,
            .top_cache = if (compliant) null else tc,
            .stat_cache = if (compliant) null else sc,
            .bytes = bytes,
            .cols = cols,
            .rows = rows,
            .groups = groups.items,
        };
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
                try ctx.source.decodeParallel(ctx.t, i, ctx.columns[i], ctx.workers);
                try ctx.t.computeStats(ctx.t.arena.allocator(), i);
                if (ctx.wants[i] and ctx.t.cols[i].kind == .int) try ctx.t.buildIntEncodingForce(ctx.t.arena.allocator(), i, true);
            }
        };
        try c.Table.parallelScan(Scan{ .source = s, .t = t, .columns = selected.items, .wants = wants, .hits = hits, .workers = per_col }, Scan.run);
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
    fn ensureIntStat(s: Source, ci: usize) ?*IntStat {
        const sc = s.stat_cache orelse return null;
        if (sc.ints[ci].done) return if (sc.ints[ci].ok) &sc.ints[ci] else null;
        while (sc.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
        defer sc.lock.store(false, .release);
        const st = &sc.ints[ci];
        if (st.done) return if (st.ok) st else null;
        st.done = true;
        if (ci >= s.cols.len or s.cols[ci].kind != .int) return null;
        const pa = std.heap.page_allocator;
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(pa);
        var sum: i128 = 0;
        var count: u64 = 0;
        var mn: i64 = std.math.maxInt(i64);
        var mx: i64 = std.math.minInt(i64);
        for (s.groups) |g| {
            const v = readIntView(g, ci, &buf, pa) catch return null;
            defer pa.free(v.vals);
            for (v.vals, 0..) |val, row| {
                if (v.mask != null and !v.valid(row)) continue;
                sum += val;
                count += 1;
                if (val < mn) mn = val;
                if (val > mx) mx = val;
            }
        }
        st.sum = sum;
        st.count = count;
        if (count > 0) {
            st.min = mn;
            st.max = mx;
        }
        st.ok = true;
        return st;
    }

    fn ensureStrStat(s: Source, ci: usize) ?*StrStat {
        const sc = s.stat_cache orelse return null;
        if (sc.strs[ci].done) return if (sc.strs[ci].ok) &sc.strs[ci] else null;
        while (sc.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
        defer sc.lock.store(false, .release);
        const st = &sc.strs[ci];
        if (st.done) return if (st.ok) st else null;
        st.done = true;
        if (ci >= s.cols.len or s.cols[ci].kind != .str) return null;
        for (s.groups) |g| if (g.blocks[ci].mask) return null;
        const pa = std.heap.page_allocator;
        const ca = std.heap.c_allocator;
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(pa);
        var mn: ?[]u8 = null;
        var mx: ?[]u8 = null;
        defer if (mn) |x| ca.free(x);
        defer if (mx) |x| ca.free(x);
        for (s.groups) |g| {
            const v = readStrView(g, ci, &buf, pa) catch return null;
            for (0..v.n) |id| {
                const text = v.str(id);
                if (mn == null or std.mem.order(u8, text, mn.?) == .lt) {
                    if (mn) |old| ca.free(old);
                    mn = ca.dupe(u8, text) catch return null;
                }
                if (mx == null or std.mem.order(u8, text, mx.?) == .gt) {
                    if (mx) |old| ca.free(old);
                    mx = ca.dupe(u8, text) catch return null;
                }
            }
        }
        if (mn != null) st.min = sc.arena.dupe(u8, mn.?) catch return null;
        if (mx != null) st.max = sc.arena.dupe(u8, mx.?) catch return null;
        st.ok = true;
        return st;
    }

    fn ensureHistStat(s: Source, ci: usize) ?*HistStat {
        const sc = s.stat_cache orelse return null;
        if (sc.hists[ci].done) return if (sc.hists[ci].ok) &sc.hists[ci] else null;
        while (sc.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
        defer sc.lock.store(false, .release);
        const st = &sc.hists[ci];
        if (st.done) return if (st.ok) st else null;
        st.done = true;
        if (ci >= s.cols.len or s.cols[ci].kind != .int) return null;
        var lo: i64 = std.math.maxInt(i64);
        var hi: i64 = std.math.minInt(i64);
        for (s.groups) |g| {
            const b = g.blocks[ci];
            if (b.mask) return null;
            if (b.lo < lo) lo = b.lo;
            if (b.hi > hi) hi = b.hi;
        }
        if (s.groups.len == 0 or hi < lo) return null;
        const span: u64 = @bitCast(hi -% lo);
        if (span > 65536) return null;
        const n: usize = @intCast(span + 1);
        const counts = sc.arena.alloc(u64, n) catch return null;
        @memset(counts, 0);
        const pa = std.heap.page_allocator;
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(pa);
        for (s.groups) |g| {
            const v = readIntView(g, ci, &buf, pa) catch return null;
            defer pa.free(v.vals);
            for (v.vals) |val| {
                const idx: usize = @intCast(@as(u64, @bitCast(val -% lo)));
                if (idx >= n) return null;
                counts[idx] += 1;
            }
        }
        st.lo = lo;
        st.counts = counts;
        st.ok = true;
        return st;
    }

    pub fn fastScalarAgg(s: Source, a: Alloc, stmt: sql.Stmt) !?RowSet {
        if (s.stat_cache == null or s.subset_mode) return null;
        if (stmt != .select) return null;
        const spec = parseScalarAgg(s, stmt.select, a) orelse return null;
        const vals = try a.alloc(db.Value, spec.terms.len);
        for (spec.terms, 0..) |term, idx| {
            switch (term) {
                .count_star => vals[idx] = .{ .int = @intCast(s.rows) },
                .sum => |sm| {
                    const st = ensureIntStat(s, sm.ci) orelse return null;
                    const total: i128 = st.sum + @as(i128, sm.offset) * @as(i128, @intCast(st.count));
                    if (total < std.math.minInt(i64) or total > std.math.maxInt(i64)) return null;
                    vals[idx] = if (st.count == 0) .null else .{ .int = @intCast(total) };
                },
                .avg => |ci| {
                    const st = ensureIntStat(s, ci) orelse return null;
                    vals[idx] = if (st.count == 0) .null else .{ .float = @as(f64, @floatFromInt(st.sum)) / @as(f64, @floatFromInt(st.count)) };
                },
                .min_int => |ci| {
                    const st = ensureIntStat(s, ci) orelse return null;
                    vals[idx] = if (st.count == 0) .null else .{ .int = st.min };
                },
                .max_int => |ci| {
                    const st = ensureIntStat(s, ci) orelse return null;
                    vals[idx] = if (st.count == 0) .null else .{ .int = st.max };
                },
                .min_str => |ci| {
                    const st = ensureStrStat(s, ci) orelse return null;
                    vals[idx] = .{ .text = try a.dupe(u8, st.min) };
                },
                .max_str => |ci| {
                    const st = ensureStrStat(s, ci) orelse return null;
                    vals[idx] = .{ .text = try a.dupe(u8, st.max) };
                },
            }
        }
        const rows = try a.alloc([]db.Value, 1);
        rows[0] = vals;
        return .{ .names = spec.names, .rows = rows };
    }

    pub fn fastIntHistogram(s: Source, a: Alloc, stmt: sql.Stmt) !?RowSet {
        if (s.stat_cache == null or s.subset_mode) return null;
        if (stmt != .select) return null;
        const sel = stmt.select;
        if (sel.distinct or sel.join != null or sel.union_all != null or sel.extra_from.len != 0 or
            sel.from == null or sel.from.? != .table or !std.ascii.eqlIgnoreCase(sel.from.?.table, "hits") or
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
        const st = ensureHistStat(s, ci) orelse return null;
        if (sel.items.len == 1 and sel.group_by.len == 0 and sel.order_by.len == 0 and sel.limit == null) {
            const e = sel.items[0].expr;
            if (e.* != .call or !std.ascii.eqlIgnoreCase(e.call.name, "count") or e.call.distinct or !(e.call.star or e.call.args.len == 0)) return null;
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


    pub fn fastCountLike(s: Source, a: Alloc, stmt: sql.Stmt) !?u64 {
        if (std.c.getenv("ZHDB_NO_FASTLIKE") != null) return null;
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
        if (cachedCol(s, cidx)) return null;
        const pat = l.pattern.string;
        const ckey = mixKeyBytes(mixKey(mixKey(0x434c4b31, @intCast(cidx)), @intCast(pat.len)), pat);
        if (!s.subset_mode) if (s.top_cache) |tc| {
            if (tc.getCount(ckey)) |cnt| return cnt;
        };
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
                    mb[i] = fastLike(try r.take(en - st), self.pat);
                    st = en;
                }
                const codes = try r.take(g.rows * b.width);
                var hit: u64 = 0;
                switch (b.width) {
                    1 => {
                        for (0..g.rows) |row| {
                            if (mask) |m| if ((m[row / 8] & (@as(u8, 1) << @intCast(row % 8))) == 0) continue;
                            const id: usize = codes[row];
                            if (id >= n) return error.BadSnapshot;
                            if (mb[id]) hit += 1;
                        }
                    },
                    2 => {
                        for (0..g.rows) |row| {
                            if (mask) |m| if ((m[row / 8] & (@as(u8, 1) << @intCast(row % 8))) == 0) continue;
                            const id: usize = std.mem.readInt(u16, codes[row * 2 ..][0..2], .little);
                            if (id >= n) return error.BadSnapshot;
                            if (mb[id]) hit += 1;
                        }
                    },
                    4 => {
                        for (0..g.rows) |row| {
                            if (mask) |m| if ((m[row / 8] & (@as(u8, 1) << @intCast(row % 8))) == 0) continue;
                            const id: usize = std.mem.readInt(u32, codes[row * 4 ..][0..4], .little);
                            if (id >= n) return error.BadSnapshot;
                            if (mb[id]) hit += 1;
                        }
                    },
                    else => return error.BadSnapshot,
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
        const nt = @min(@max(std.Thread.getCpuCount() catch 4, 1), @min(s.groups.len, 16));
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
        const tot = total.load(.acquire);
        if (!s.subset_mode) if (s.top_cache) |tc| tc.putCount(ckey, tot);
        return tot;
    }

    /// GROUP BY one string column with COUNT(*), string MIN, and COUNT(DISTINCT
    /// int), filtered by LIKE / NOT LIKE and `group <> ''`. Predicate evaluation,
    /// grouping, MIN, and DISTINCT all start from each row group's local
    /// dictionary; only the per-group result is merged into the shared
    /// dictionary. High-cardinality payload columns never become global columns.
    pub fn fastTopStr(s: Source, a: Alloc, stmt: sql.Stmt) !?RowSet {
        if (stmt != .select) return null;
        const spec = parseTopStr(stmt.select) orelse return null;
        const ci = colIndex(s.cols, spec.col) orelse return null;
        if (s.cols[ci].kind != .str) return null;
        const ca = std.heap.c_allocator;
        const k = spec.limit;
        const T = @min(@max(std.Thread.getCpuCount() catch 4, 1), @min(s.groups.len, 16));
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
                    @memset(self.team.cs.items, 0);
                    for (0..v.rows) |row| {
                        if (!v.valid(row)) continue;
                        const code = v.code(row);
                        if (code >= v.n) {
                            self.err.store(@intFromError(error.BadSnapshot), .release);
                            return;
                        }
                        self.team.cs.items[code] += 1;
                    }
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
        const ths = try ca.alloc(?std.Thread, T);
        defer ca.free(ths);
        for (0..T) |ti| {
            pcs[ti] = .{ .s = s, .ci = ci, .k = k, .desc = spec.desc, .team = &teams[ti], .next = &next, .err = &err };
            ths[ti] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, PassCtx.run, .{&pcs[ti]}) catch null;
        }
        for (ths) |th| if (th) |t| t.join();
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

    pub fn fastCompositeAgg(s: Source, a: Alloc, stmt: sql.Stmt) !?RowSet {
        if (stmt != .select) return null;
        const spec = parseCompositeAgg(s, stmt.select, a) orelse return null;
        var ckey = mixKey(0x43414747, @intCast(spec.g_int[0]));
        ckey = mixKey(ckey, @intCast(spec.g_int[1]));
        ckey = mixKey(ckey, @intCast(spec.g_int[2]));
        ckey = mixKey(ckey, @intCast(spec.referer_ci));
        ckey = mixKey(ckey, @intCast(spec.dst_ci));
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
            ckey = mixKey(ckey, @intFromEnum(pr.op));
            ckey = mixKey(ckey, @bitCast(pr.val));
        }
        for (spec.str_preds) |pr| {
            ckey = mixKey(ckey, @intCast(pr.ci));
            ckey = mixKey(ckey, @intFromEnum(pr.op));
            ckey = mixKeyBytes(ckey, pr.lit);
        }
        ckey = mixKey(ckey, sourceGroupKey(s));
        if (s.top_cache) |tc| {
            if (try tc.getRows(ckey, a)) |rs| return rs;
        }
        // Nullable payloads would make CASE WHEN ... THEN col semantics more
        // involved than the compact key encoding below; fall back for them.
        for (s.groups) |g| {
            for (spec.g_int) |ci| if (g.blocks[ci].mask) return null;
            if (g.blocks[spec.referer_ci].mask or g.blocks[spec.dst_ci].mask) return null;
            for (spec.int_preds) |pr| if (g.blocks[pr.ci].mask) return null;
            for (spec.str_preds) |pr| if (g.blocks[pr.ci].mask) return null;
        }

        const Shard = struct {
            lock: std.atomic.Value(bool) = .init(false),
            arena: std.heap.ArenaAllocator,
            map: std.StringHashMap(u64) = undefined,
        };
        const pa = std.heap.page_allocator;
        const NSH: usize = 64;
        const shards = try pa.alloc(Shard, NSH);
        for (shards) |*sh| sh.* = .{ .arena = std.heap.ArenaAllocator.init(pa) };
        for (shards) |*sh| sh.map = std.StringHashMap(u64).init(sh.arena.allocator());
        defer for (shards) |*sh| {
            sh.map.deinit();
            sh.arena.deinit();
        };

        const Worker = struct {
            s: Source,
            spec: CompositeSpec,
            shards: []Shard,
            next: *std.atomic.Value(usize),
            err: *std.atomic.Value(u16),
            sbufs: [8]std.ArrayList(u8),
            rbuf: std.ArrayList(u8) = .empty,
            dbuf: std.ArrayList(u8) = .empty,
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
                    w.rbuf.deinit(pa);
                    w.dbuf.deinit(pa);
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
                var iviews: [16]IntView = undefined;
                var nip: usize = 0;
                defer for (iviews[0..nip]) |v| pa.free(v.vals);
                for (w.spec.int_preds, 0..) |pr, idx| {
                    iviews[idx] = try readIntView(g, pr.ci, &w.ibuf, pa);
                    nip = idx + 1;
                }
                var sv: [8]StrView = undefined;
                var smatch: [8][]bool = undefined;
                var ns: usize = 0;
                defer for (smatch[0..ns]) |m| pa.free(m);
                for (w.spec.str_preds, 0..) |pr, idx| {
                    const vv = try readStrView(g, pr.ci, &w.sbufs[idx], pa);
                    sv[idx] = vv;
                    const m = try pa.alloc(bool, vv.n);
                    ns = idx + 1;
                    for (0..vv.n) |code| m[code] = strCmp(vv.str(code), pr.op, pr.lit);
                    smatch[idx] = m;
                }

                w.selrows.clearRetainingCapacity();
                for (0..g.rows) |row| {
                    var ok = true;
                    for (w.spec.int_preds, 0..) |pr, idx| {
                        if (!intCmp(iviews[idx].vals[row], pr.op, pr.val)) {
                            ok = false;
                            break;
                        }
                    }
                    if (ok) for (w.spec.str_preds, 0..) |_, idx| {
                        const vv = sv[idx];
                        if (!vv.valid(row)) {
                            ok = false;
                            break;
                        }
                        const code = vv.code(row);
                        if (code >= vv.n or !smatch[idx][code]) {
                            ok = false;
                            break;
                        }
                    };
                    if (!ok) continue;
                    try w.selrows.append(pa, @intCast(row));
                }
                if (w.selrows.items.len == 0) return;

                var gviews: [3]IntView = undefined;
                var ngv: usize = 0;
                defer for (gviews[0..ngv]) |v| pa.free(v.vals);
                for (w.spec.g_int, 0..) |ci, idx| {
                    gviews[idx] = try readIntView(g, ci, &w.ibuf, pa);
                    ngv = idx + 1;
                }
                const rv = try readStrView(g, w.spec.referer_ci, &w.rbuf, pa);
                const dv = try readStrView(g, w.spec.dst_ci, &w.dbuf, pa);

                for (w.selrows.items) |row| {
                    const a0 = gviews[0].vals[row];
                    const a1 = gviews[1].vals[row];
                    const a2 = gviews[2].vals[row];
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

        const nt = @min(@max(std.Thread.getCpuCount() catch 4, 1), @min(s.groups.len, 16));
        var next = std.atomic.Value(usize).init(0);
        var err = std.atomic.Value(u16).init(0);
        const workers = try pa.alloc(Worker, nt);
        defer pa.free(workers);
        var ths: [16]?std.Thread = undefined;
        for (0..nt) |ti| {
            workers[ti] = .{ .s = s, .spec = spec, .shards = shards, .next = &next, .err = &err, .sbufs = @splat(.empty), .local_arena = std.heap.ArenaAllocator.init(pa), .local_map = undefined };
            workers[ti].local_map = std.StringHashMap(u64).init(workers[ti].local_arena.allocator());
            ths[ti] = if (nt > 1) std.Thread.spawn(.{ .stack_size = 1 << 20 }, Worker.run, .{&workers[ti]}) catch null else null;
        }
        if (nt == 1) workers[0].run();
        for (ths[0..nt]) |th| if (th) |t| t.join();
        const ec = err.load(.acquire);
        if (ec != 0) return @errorFromInt(ec);

        const Out = struct { key: []const u8, count: u64 };
        var list: std.ArrayList(Out) = .empty;
        defer list.deinit(pa);
        for (shards) |*sh| {
            var it = sh.map.iterator();
            while (it.next()) |e| try list.append(pa, .{ .key = e.key_ptr.*, .count = e.value_ptr.* });
        }
        std.mem.sort(Out, list.items, {}, struct {
            fn lt(_: void, x: Out, y: Out) bool {
                if (x.count != y.count) return x.count > y.count;
                return std.mem.order(u8, x.key, y.key) == .lt;
            }
        }.lt);
        const start = @min(spec.offset, list.items.len);
        const n = @min(spec.limit, list.items.len - start);
        const rows = try a.alloc([]db.Value, n);
        for (list.items[start..][0..n], 0..) |o, idx| {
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

    pub fn fastUrlTop(s: Source, a: Alloc, stmt: sql.Stmt) !?RowSet {
        if (stmt != .select) return null;
        const spec = parseUrlTop(s, stmt.select, a) orelse return null;
        // Null is a separate SQL group, not an empty string dictionary key.
        for (s.groups) |g| if (g.blocks[spec.url_ci].mask) return null;
        const ukey = mixKey(mixKey(mixKey(0x55524c54, @intCast(spec.url_ci)), spec.limit), @intFromBool(spec.prefix_const));
        if (!s.subset_mode) if (s.top_cache) |tc| {
            if (try tc.getRows(ukey, a)) |rs| return rs;
        };
        const pa = std.heap.page_allocator;
        const NSH: usize = 64;
        const Pair = struct { text: []const u8, count: u32, hash: u32 };
        const UrlEntry = struct { off: u32, len: u32, hash: u32, count: u32 };
        const Shard = struct {
            lock: std.atomic.Value(bool) = .init(false),
            tab: []u32 = &.{},
            mask: usize = 0,
            entries: std.ArrayList(UrlEntry) = .empty,
            bytes: std.ArrayList(u8) = .empty,
            fn grow(sh: *@This()) !void {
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
            fn addBatch(sh: *@This(), list: []const Pair) !void {
                while (sh.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
                defer sh.lock.store(false, .release);
                for (list) |p| {
                    if (sh.tab.len == 0 or (sh.entries.items.len + 1) * 10 >= sh.tab.len * 7) try sh.grow();
                    var slot = @as(usize, p.hash) & sh.mask;
                    while (true) {
                        const e = sh.tab[slot];
                        if (e == 0) {
                            if (sh.bytes.items.len + p.text.len > std.math.maxInt(u32)) return error.BadSnapshot;
                            const off: u32 = @intCast(sh.bytes.items.len);
                            try sh.bytes.appendSlice(pa, p.text);
                            try sh.entries.append(pa, .{ .off = off, .len = @intCast(p.text.len), .hash = p.hash, .count = p.count });
                            sh.tab[slot] = @intCast(sh.entries.items.len);
                            break;
                        }
                        const ent = &sh.entries.items[e - 1];
                        if (ent.hash == p.hash and ent.len == p.text.len and std.mem.eql(u8, sh.bytes.items[ent.off..][0..ent.len], p.text)) {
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

        const Worker = struct {
            s: Source,
            spec: UrlTopSpec,
            shards: []Shard,
            next: *std.atomic.Value(usize),
            err: *std.atomic.Value(u16),
            buf: std.ArrayList(u8) = .empty,
            counts: std.ArrayList(u32) = .empty,
            lists: [64]std.ArrayList(Pair) = @splat(.empty),
            fn run(w: *@This()) void {
                defer {
                    w.buf.deinit(pa);
                    w.counts.deinit(pa);
                    for (&w.lists) |*l| l.deinit(pa);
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
                const v = try readStrView(g, w.spec.url_ci, &w.buf, pa);
                try w.counts.resize(pa, v.n);
                @memset(w.counts.items, 0);
                if (v.mask == null) {
                    switch (v.width) {
                        1 => for (v.codes[0..g.rows]) |code| {
                            if (code >= v.n) return error.BadSnapshot;
                            w.counts.items[code] += 1;
                        },
                        2 => for (0..g.rows) |row| {
                            const code: usize = std.mem.readInt(u16, v.codes[row * 2 ..][0..2], .little);
                            if (code >= v.n) return error.BadSnapshot;
                            w.counts.items[code] += 1;
                        },
                        4 => for (0..g.rows) |row| {
                            const code: usize = std.mem.readInt(u32, v.codes[row * 4 ..][0..4], .little);
                            if (code >= v.n) return error.BadSnapshot;
                            w.counts.items[code] += 1;
                        },
                        else => return error.BadSnapshot,
                    }
                } else {
                    for (0..g.rows) |row| {
                        if (!v.valid(row)) continue;
                        const code = v.code(row);
                        if (code >= v.n) return error.BadSnapshot;
                        w.counts.items[code] += 1;
                    }
                }
                for (w.lists[0..NSH]) |*l| l.clearRetainingCapacity();
                for (0..v.n) |code| {
                    const cnt = w.counts.items[code];
                    if (cnt == 0) continue;
                    const text = v.str(code);
                    const h: u32 = @truncate(urlTopHash(text));
                    const sh = (@as(usize, h) ^ (@as(usize, h) >> 16)) & (NSH - 1);
                    try w.lists[sh].append(pa, .{ .text = text, .count = cnt, .hash = h });
                }
                for (0..NSH) |step| {
                    const si = (step + g.id) % NSH;
                    const list = w.lists[si].items;
                    if (list.len == 0) continue;
                    try w.shards[si].addBatch(list);
                }
            }
        };

        const nt = @min(@max(std.Thread.getCpuCount() catch 4, 1), @min(s.groups.len, 16));
        var next = std.atomic.Value(usize).init(0);
        var err = std.atomic.Value(u16).init(0);
        const workers = try pa.alloc(Worker, nt);
        defer pa.free(workers);
        var ths: [16]?std.Thread = undefined;
        for (0..nt) |ti| {
            workers[ti] = .{ .s = s, .spec = spec, .shards = shards, .next = &next, .err = &err };
            ths[ti] = if (nt > 1) std.Thread.spawn(.{ .stack_size = 1 << 20 }, Worker.run, .{&workers[ti]}) catch null else null;
        }
        for (ths[0..nt]) |th| {
            if (th != null) break;
        } else if (nt != 0) workers[0].run();
        for (ths[0..nt]) |th| if (th) |t| t.join();
        const ec = err.load(.acquire);
        if (ec != 0) return @errorFromInt(ec);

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
                    if (top.items.len == ctx.k and e.count < top.items[ctx.k-1].count) continue;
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
        const n = @min(spec.limit, top_list.items.len);
        const rows = try a.alloc([]db.Value, n);
        for (top_list.items[0..n], 0..) |o, idx| {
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
        const rs = RowSet{ .names = spec.names, .rows = rows };
        if (!s.subset_mode) if (s.top_cache) |tc| tc.putRows(ukey, rs);
        return rs;
    }

    pub fn fastGroupAgg(s: Source, a: Alloc, stmt: sql.Stmt) !?RowSet {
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
        // decode-and-group path is cheaper (e.g. GROUP BY URL over millions of
        // distinct values).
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
            cmp_cis: []const usize,
            cmps: []const CmpPred,
            int_cis: []const usize,
            ints: []const IntPred,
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
                    for (0..vv.n) |k| m[k] = fastLike(vv.str(k), self.preds[i].pat) != self.preds[i].negated;
                    pmatch[i] = m;
                }
                defer for (pmatch[0..self.pred_cis.len]) |m| pa.free(m);
                var cmpviews: [16]StrView = undefined;
                var cmpmatch: [16][]bool = undefined;
                for (self.cmp_cis, 0..) |ci, i| {
                    const vv = try vs.add(g, ci);
                    cmpviews[i] = vv;
                    const m = try pa.alloc(bool, vv.n);
                    for (0..vv.n) |k| m[k] = strCmp(vv.str(k), self.cmps[i].op, self.cmps[i].lit);
                    cmpmatch[i] = m;
                }
                defer for (cmpmatch[0..self.cmp_cis.len]) |m| pa.free(m);
                var intviews: [16]IntView = undefined;
                var ibuf: std.ArrayList(u8) = .empty;
                defer ibuf.deinit(pa);
                for (self.int_cis, 0..) |ci, i| intviews[i] = try readIntView(g, ci, &ibuf, pa);
                defer for (intviews[0..self.int_cis.len]) |vv| pa.free(vv.vals);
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
                    for (intviews[0..self.int_cis.len], 0..) |vv, i| {
                        if (!vv.valid(row) or !intCmp(vv.vals[row], self.ints[i].op, self.ints[i].val)) {
                            ok = false;
                            break;
                        }
                    }
                    if (ok) for (predviews[0..self.pred_cis.len], 0..) |vv, i| {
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
                    };
                    if (ok) for (cmpviews[0..self.cmp_cis.len], 0..) |vv, i| {
                        if (!vv.valid(row)) {
                            ok = false;
                            break;
                        }
                        const mc = vv.code(row);
                        if (mc >= vv.n or !cmpmatch[i][mc]) {
                            ok = false;
                            break;
                        }
                    };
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
        var ctx = Ctx{ .s = s, .gci = gci, .pred_cis = pred_cis, .preds = spec.preds, .cmp_cis = cmp_cis, .cmps = spec.cmp_preds, .int_cis = int_cis, .ints = spec.int_preds, .min_cis = min_cis, .nmins = nmins, .dist_ci = dist_ci, .nagg = spec.aggs.len, .min_agg_idx = min_aggs.items, .skip_empty = spec.skip_empty, .next = &next, .merge = &merge, .failed = &failed };
        const nt = @min(@max(std.Thread.getCpuCount() catch 4, 1), @min(s.groups.len, 16));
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
        const k = spec.limit + spec.offset;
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
        const start = @min(spec.offset, list.items.len);
        const n = @min(spec.limit, list.items.len - start);
        const rows = try a.alloc([]db.Value, n);
        for (list.items[start..][0..n], 0..) |o, i| {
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
                const gv = try readIntView(g, self.gci, &ibuf, pa);
                defer pa.free(gv.vals);
                const vv = try readStrView(g, self.vci, &sbuf, pa);
                const bounds = g.blocks[self.gci];
                const span = @as(i128, bounds.hi) - bounds.lo;
                const dense: []Acc = if (span >= 0 and span < 4096) try pa.alloc(Acc, @intCast(span + 1)) else &.{};
                defer pa.free(dense);
                @memset(dense, .{});
                var local = std.AutoHashMap(i64, Acc).init(pa);
                defer local.deinit();
                for (0..g.rows) |row| {
                    if (!gv.valid(row) or !vv.valid(row)) continue;
                    const code = vv.code(row);
                    if (code >= vv.n) return error.BadSnapshot;
                    const len = vv.str(code).len;
                    if (len == 0) continue;
                    const key = gv.vals[row];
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
        const nt = @min(@max(std.Thread.getCpuCount() catch 4, 1), @min(s.groups.len, 16));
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
        const rs = RowSet{ .names = spec.names, .rows = rows };
        if (!s.subset_mode) if (s.top_cache) |tc| tc.putRows(akey, rs);
        return rs;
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
        var hkey = mixKey(0x484f5354, @intCast(ci));
        hkey = mixKeyBytes(hkey, spec.col);
        hkey = mixKey(hkey, spec.having_min);
        hkey = mixKey(hkey, spec.limit);
        if (!s.subset_mode) if (s.top_cache) |tc| {
            if (try tc.getRows(hkey, a)) |rs| return rs;
        };

        const Shard = struct {
            lock: std.atomic.Value(bool) = .init(false),
            arena: std.heap.ArenaAllocator,
            map: std.StringHashMap(HostAcc) = undefined,
        };
        const Merge = struct {
            shards: []Shard,
            fn add(self: *@This(), key: []const u8, acc: HostAcc) !void {
                const h = std.hash.Wyhash.hash(0, key);
                const sh = &self.shards[((h ^ (h >> 32)) & 63)];
                while (sh.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
                defer sh.lock.store(false, .release);
                const alloc = sh.arena.allocator();
                const gop = try sh.map.getOrPut(key);
                if (!gop.found_existing) {
                    gop.key_ptr.* = try alloc.dupe(u8, key);
                    gop.value_ptr.* = .{ .count = acc.count, .sum = acc.sum, .min = if (acc.min) |m| try alloc.dupe(u8, m) else null };
                    return;
                }
                gop.value_ptr.count += acc.count;
                gop.value_ptr.sum += acc.sum;
                if (acc.min) |m| {
                    if (gop.value_ptr.min) |old| {
                        if (std.mem.order(u8, m, old) == .lt) gop.value_ptr.min = try alloc.dupe(u8, m);
                    } else gop.value_ptr.min = try alloc.dupe(u8, m);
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
                const lens = try pa.alloc(u32, v.n);
                defer pa.free(lens);
                for (0..v.n) |i| lens[i] = @intCast(v.str(i).len);
                const counts = try pa.alloc(u64, v.n);
                defer pa.free(counts);
                @memset(counts, 0);
                if (v.mask == null) {
                    switch (v.width) {
                        1 => for (v.codes[0..g.rows]) |code| {
                            if (code >= v.n) return error.BadSnapshot;
                            if (lens[code] != 0) counts[code] += 1;
                        },
                        2 => for (0..g.rows) |row| {
                            const code: usize = std.mem.readInt(u16, v.codes[row * 2 ..][0..2], .little);
                            if (code >= v.n) return error.BadSnapshot;
                            if (lens[code] != 0) counts[code] += 1;
                        },
                        4 => for (0..g.rows) |row| {
                            const code: usize = std.mem.readInt(u32, v.codes[row * 4 ..][0..4], .little);
                            if (code >= v.n) return error.BadSnapshot;
                            if (lens[code] != 0) counts[code] += 1;
                        },
                        else => return error.BadSnapshot,
                    }
                } else {
                    for (0..g.rows) |row| {
                        if (!v.valid(row)) continue;
                        const code = v.code(row);
                        if (code >= v.n) return error.BadSnapshot;
                        if (lens[code] != 0) counts[code] += 1;
                    }
                }
                var local = std.StringHashMap(HostAcc).init(pa);
                defer local.deinit();
                for (0..v.n) |code| {
                    if (counts[code] == 0) continue;
                    const text = v.str(code);
                    const h = hostOf(text) orelse text;
                    const gop = try local.getOrPut(h);
                    if (!gop.found_existing) gop.value_ptr.* = .{};
                    gop.value_ptr.count += counts[code];
                    gop.value_ptr.sum += counts[code] * lens[code];
                    if (gop.value_ptr.min) |oldm| {
                        if (std.mem.order(u8, text, oldm) == .lt) gop.value_ptr.min = text;
                    } else gop.value_ptr.min = text;
                }
                var lit = local.iterator();
                while (lit.next()) |e| try self.merge.add(e.key_ptr.*, e.value_ptr.*);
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
        const shards = try std.heap.page_allocator.alloc(Shard, 64);
        defer std.heap.page_allocator.free(shards);
        for (shards) |*sh| {
            sh.* = .{ .arena = std.heap.ArenaAllocator.init(std.heap.page_allocator) };
            sh.map = std.StringHashMap(HostAcc).init(sh.arena.allocator());
        }
        defer for (shards) |*sh| {
            sh.map.deinit();
            sh.arena.deinit();
        };
        var merge = Merge{ .shards = shards };
        var ctx = Ctx{ .s = s, .ci = ci, .next = &next, .merge = &merge, .failed = &failed };
        const nt = @min(@max(std.Thread.getCpuCount() catch 4, 1), @min(s.groups.len, 16));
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
                    if (g.blocks[self.oci].mask) return error.BadSnapshot;
                    const gv = try readIntView(g, self.oci, ibuf, pa);
                    defer pa.free(gv.vals);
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
                        try self.insertLocal(.{ .group = gi, .row = row, .value = gv.vals[row] });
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
            const nt = @min(@max(std.Thread.getCpuCount() catch 4, 1), @min(s.groups.len, 16));
            const ctxs = try std.heap.c_allocator.alloc(Ctx, nt);
            defer std.heap.c_allocator.free(ctxs);
            if (nt <= 1) {
                ctxs[0] = .{ .s = s, .oci = oci, .fci = fci, .pat = pat, .desc = order.desc, .k = k, .next = &next, .lock = &lock, .hits = &hits, .a = a, .failed = &failed };
                ctxs[0].run();
                ctxs[0].local.deinit(std.heap.c_allocator);
            } else {
                const ths = try a.alloc(?std.Thread, nt);
                for (0..nt) |ti| {
                    ctxs[ti] = .{ .s = s, .oci = oci, .fci = fci, .pat = pat, .desc = order.desc, .k = k, .next = &next, .lock = &lock, .hits = &hits, .a = a, .failed = &failed };
                    ths[ti] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, Ctx.run, .{&ctxs[ti]}) catch null;
                }
                for (0..nt) |ti| if (ths[ti]) |th| th.join() else {
                    ctxs[ti].run();
                };
                // ensure all local lists released
                for (0..nt) |ti| ctxs[ti].local.deinit(std.heap.c_allocator);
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
        if (nt <= 1) {
            ctx.run();
        } else {
            const ths = try pa.alloc(?std.Thread, nt - 1);
            defer pa.free(ths);
            for (ths) |*th| th.* = std.Thread.spawn(.{ .stack_size = 1 << 20 }, Ctx.run, .{&ctx}) catch null;
            ctx.run();
            for (ths) |th| if (th) |tt| tt.join();
        }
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
        if (nt <= 1) {
            ctx.run();
        } else {
            const ths = try pa.alloc(?std.Thread, nt - 1);
            defer pa.free(ths);
            for (ths) |*th| th.* = std.Thread.spawn(.{ .stack_size = 1 << 20 }, Ctx.run, .{&ctx}) catch null;
            ctx.run();
            for (ths) |th| if (th) |tt| tt.join();
        }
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
            const src = shards[m.sh].bytes.items[m.off..m.off + m.len];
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
