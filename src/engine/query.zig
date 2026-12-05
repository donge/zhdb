const std = @import("std");
const engine_mod = @import("../engine.zig");
const Engine = engine_mod.Engine;
const sql = @import("../sql.zig");
const columnar = @import("../columnar.zig");
const json = @import("json");
const Table = engine_mod.Table;
const Column = engine_mod.Column;
const Value = engine_mod.Value;
const Result = engine_mod.Result;
const EngineError = engine_mod.EngineError;
const ColumnDef = engine_mod.ColumnDef;
const findCol = engine_mod.findCol;
const findColSlice = engine_mod.findColSlice;
const formatValue = engine_mod.formatValue;
const setDiag = engine_mod.setDiag;
const oneText = engine_mod.oneText;
const materializeRow = engine_mod.materializeRow;
const isRowDeleted = engine_mod.isRowDeleted;
const stripSchema = Engine.stripSchema;
const exprName = engine_mod.exprName;
const exprIntBits = engine_mod.exprIntBits;
const isMoneyText = engine_mod.isMoneyText;
const moneyCents = engine_mod.moneyCents;
const parseTimestampLoose = engine_mod.parseTimestampLoose;
const formatTimestamp = engine_mod.formatTimestamp;
const moneyArith = engine_mod.moneyArith;
const similarMatch = engine_mod.similarMatch;
const likeMatch = engine_mod.likeMatch;
const likeMatchCi = engine_mod.likeMatchCi;
const likeMatchEscape = engine_mod.likeMatchEscape;
const likeMatchCiEscape = engine_mod.likeMatchCiEscape;
const exprEqLoose = engine_mod.exprEqLoose;
const jsonGet = engine_mod.jsonGet;
const exprIsJsonb = engine_mod.exprIsJsonb;
const arrayElement = engine_mod.arrayElement;
const parsePoint = engine_mod.parsePoint;
const parseBox = engine_mod.parseBox;
const parseLseg = engine_mod.parseLseg;
const parsePath = engine_mod.parsePath;
const parseLine = engine_mod.parseLine;
const parseCircle = engine_mod.parseCircle;
const formatPoint = engine_mod.formatPoint;
const isWholeRowRef = engine_mod.isWholeRowRef;
const renderRowText = engine_mod.renderRowText;
const formatCompositeText = engine_mod.formatCompositeText;
const exprIsNumeric = engine_mod.exprIsNumeric;
const exprIsMoney = engine_mod.exprIsMoney;
const castValueMode = engine_mod.castValueMode;

pub fn starJoinAggregate(self: *Engine, alloc: std.mem.Allocator, sel: *sql.Select, fact: []const u8) EngineError!?Result {
    if (sel.join) |j0| {
        if (j0.extra_eqs.len > 0) return null;
        if (j0.left or j0.right) return null;
    }
    for (sel.more_joins) |jj| {
        if (jj.extra_eqs.len > 0) return null;
        if (jj.left or jj.right) return null;
    }
    if (sel.distinct and sel.group_by.len == 0 and sel.items.len > 0) {
        var any_agg = false;
        for (sel.items) |it| {
            if (it.expr.* == .call) any_agg = true;
        }
        if (!any_agg) return null;
    }
    var joins = std.ArrayList(sql.Join).empty;
    defer joins.deinit(self.gpa);
    if (sel.join) |j| try joins.append(self.gpa, j);
    try joins.appendSlice(self.gpa, sel.more_joins);
    if (joins.items.len < 2) return null;
    const ft = self.find(fact) orelse return null;
    const Spec = Engine.FusedSpec;
    var specs = std.ArrayList(Spec).empty;
    defer specs.deinit(self.gpa);
    var key_names = std.ArrayList([]const u8).empty;
    defer key_names.deinit(self.gpa);
    for (sel.items) |it| {
        switch (it.expr.*) {
            .call => |c| {
                var kind: u8 = 0;
                if (std.ascii.eqlIgnoreCase(c.name, "count")) {
                    kind = 1;
                } else if (std.ascii.eqlIgnoreCase(c.name, "sum")) {
                    kind = 2;
                } else if (std.ascii.eqlIgnoreCase(c.name, "min")) {
                    kind = 3;
                } else if (std.ascii.eqlIgnoreCase(c.name, "max")) {
                    kind = 4;
                } else if (std.ascii.eqlIgnoreCase(c.name, "avg")) {
                    kind = 5;
                } else return null;
                var arg: ?*sql.Expr = null;
                if (c.args.len == 1) arg = c.args[0];
                try specs.append(self.gpa, .{ .kind = kind, .expr = arg, .name = c.name });
            },
            .column => |n| try key_names.append(self.gpa, n),
            .column_idx => |c| try key_names.append(self.gpa, c.name),
            else => return null,
        }
    }
    if (specs.items.len == 0) return null;
    if (sel.having) |h| {
        if (!Engine.fusedHavingShape(specs.items, h)) return null;
    }
    const Rel = struct { table: *Table, name: []const u8 };
    const Dim = struct {
        table: *Table,
        src_rel: usize,
        src_col: usize,
        dcol: usize,
        map: std.StringHashMap(std.ArrayList(u32)),
    };
    var rels = std.ArrayList(Rel).empty;
    defer rels.deinit(self.gpa);
    try rels.append(self.gpa, .{ .table = ft, .name = fact });
    var dims = std.ArrayList(Dim).empty;
    defer {
        for (dims.items) |*d| {
            var it = d.map.valueIterator();
            while (it.next()) |v| v.deinit(self.gpa);
            d.map.deinit();
        }
        dims.deinit(self.gpa);
    }
    for (joins.items) |j| {
        if (j.on.* != .binary or j.on.binary.op != .eq) return null;
        const dt = self.find(j.table) orelse return null;
        self.ensureRowsMaterialized(j.table);
        var found_src: ?usize = null;
        var src_col: usize = 0;
        var dcol: usize = 0;
        for (rels.items, 0..) |r, ri| {
            if (Engine.keyColFor(r.table, j.on.binary.lhs, r.name)) |c| {
                src_col = c;
                found_src = ri;
                dcol = Engine.keyColFor(dt, j.on.binary.rhs, j.table) orelse continue;
                break;
            }
            if (Engine.keyColFor(r.table, j.on.binary.rhs, r.name)) |c| {
                src_col = c;
                found_src = ri;
                dcol = Engine.keyColFor(dt, j.on.binary.lhs, j.table) orelse continue;
                break;
            }
        }
        const src_rel = found_src orelse return null;
        var map = std.StringHashMap(std.ArrayList(u32)).init(self.gpa);
        for (dt.rows.items, 0..) |row, ri| {
            if (isRowDeleted(dt, ri) or !self.visibleRow(dt, ri)) continue;
            if (engine_mod.tableIsNull(dt, dcol, ri)) continue;
            const k = try formatValue(alloc, row[dcol]);
            const gop = try map.getOrPut(k);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(self.gpa, @intCast(ri));
        }
        try dims.append(self.gpa, .{ .table = dt, .src_rel = src_rel, .src_col = src_col, .dcol = dcol, .map = map });
        try rels.append(self.gpa, .{ .table = dt, .name = j.table });
    }
    var cols_total: usize = ft.cols.len;
    for (dims.items) |d| cols_total += d.table.cols.len;
    const cols = try alloc.alloc(Column, cols_total);
    @memcpy(cols[0..ft.cols.len], ft.cols);
    var off: usize = ft.cols.len;
    for (dims.items) |d| {
        @memcpy(cols[off .. off + d.table.cols.len], d.table.cols);
        off += d.table.cols.len;
    }
    const joined = try alloc.alloc(Value, cols_total);
    const G = struct { key: []Value, counts: []i64, sums: []i128, mins: []i64, maxs: []i64 };
    var groups = std.ArrayList(G).empty;
    defer groups.deinit(self.gpa);
    var gmap = std.StringHashMap(u32).init(self.gpa);
    defer gmap.deinit();
    var keybuf = std.ArrayList(u8).empty;
    defer keybuf.deinit(alloc);
    var key_cols = try alloc.alloc(usize, key_names.items.len);
    defer alloc.free(key_cols);
    for (key_names.items, 0..) |kn, i| key_cols[i] = findColSlice(cols, kn) orelse return null;
    if (sel.group_by.len != 0 and sel.group_by.len != key_names.items.len) return null;
    const pick = try alloc.alloc(u32, dims.items.len);
    defer alloc.free(pick);
    const Ctx = struct {
        pick: []u32,
        dims: []Dim,
        ft: *Table,
        joined: []Value,
        cols: []Column,
        key_cols: []usize,
        keybuf: *std.ArrayList(u8),
        groups: *std.ArrayList(G),
        gmap: *std.StringHashMap(u32),
        specs: []const Spec,
        engine: *Engine,
        alloc: std.mem.Allocator,
        where: ?*sql.Expr,
        fn rec(c: *@This(), depth: usize, frow: []Value) EngineError!void {
            const d = c.dims[depth];
            const src_row: []Value = if (d.src_rel == 0)
                frow
            else
                c.dims[d.src_rel - 1].table.rows.items[c.pick[d.src_rel - 1]];
            const fv = src_row[d.src_col];
            if (fv == .null) return;
            const k = try formatValue(c.alloc, fv);
            const list = d.map.get(k) orelse return;
            for (list.items) |rid| {
                c.pick[depth] = rid;
                if (depth + 1 < c.dims.len) {
                    try c.rec(depth + 1, frow);
                } else {
                    try c.emit(frow);
                }
            }
        }
        fn emit(c: *@This(), frow: []Value) EngineError!void {
            @memcpy(c.joined[0..c.ft.cols.len], frow);
            var o3: usize = c.ft.cols.len;
            for (c.dims, 0..) |d2, di| {
                for (0..d2.table.cols.len) |ci| c.joined[o3 + ci] = engine_mod.cellValueFromRow(d2.table, ci, c.pick[di]);
                o3 += d2.table.cols.len;
            }
            if (c.where) |w| {
                const keep = try c.engine.eval(c.alloc, w, c.joined, c.cols, null);
                if (!engine_mod.truthy(keep)) return;
            }
            c.keybuf.clearRetainingCapacity();
            for (c.key_cols, 0..) |kc, i| {
                if (i > 0) try c.keybuf.append(c.alloc, 0x1f);
                try c.keybuf.appendSlice(c.alloc, try formatValue(c.alloc, c.joined[kc]));
            }
            var gi: u32 = undefined;
            const gop = try c.gmap.getOrPut(c.keybuf.items);
            if (!gop.found_existing) {
                const kv = try c.alloc.alloc(Value, c.key_cols.len);
                for (c.key_cols, 0..) |kc, i| kv[i] = c.joined[kc];
                gi = @intCast(c.groups.items.len);
                gop.value_ptr.* = gi;
                gop.key_ptr.* = try c.alloc.dupe(u8, c.keybuf.items);
                try c.groups.append(c.engine.gpa, .{
                    .key = kv,
                    .counts = try c.alloc.alloc(i64, c.specs.len),
                    .sums = try c.alloc.alloc(i128, c.specs.len),
                    .mins = try c.alloc.alloc(i64, c.specs.len),
                    .maxs = try c.alloc.alloc(i64, c.specs.len),
                });
                @memset(c.groups.items[gi].counts, 0);
                @memset(c.groups.items[gi].sums, 0);
            } else gi = gop.value_ptr.*;
            const g = &c.groups.items[gi];
            for (c.specs, 0..) |sp, si| {
                const v: Value = if (sp.expr) |e| try c.engine.eval(c.alloc, e, c.joined, c.cols, null) else Value{ .int = 1 };
                if (v == .null) continue;
                const iv: i64 = switch (v) {
                    .int => |x| x,
                    .float => |f| @intFromFloat(f),
                    .text => |t| @intCast(t.len),
                    else => 0,
                };
                g.counts[si] += 1;
                g.sums[si] += iv;
                if (g.counts[si] == 1) {
                    g.mins[si] = iv;
                    g.maxs[si] = iv;
                } else {
                    g.mins[si] = @min(g.mins[si], iv);
                    g.maxs[si] = @max(g.maxs[si], iv);
                }
            }
        }
    };
    const ctx0 = Ctx{
        .pick = pick,
        .dims = dims.items,
        .ft = ft,
        .joined = joined,
        .cols = cols,
        .key_cols = key_cols,
        .keybuf = &keybuf,
        .groups = &groups,
        .gmap = &gmap,
        .specs = specs.items,
        .engine = self,
        .alloc = alloc,
        .where = sel.where,
    };
    var ctx = ctx0;
    for (ft.rows.items, 0..) |_, fri| {
        if (isRowDeleted(ft, fri) or !self.visibleRow(ft, fri)) continue;
        const frow = try materializeRow(alloc, ft, fri);
        defer alloc.free(frow);
        try ctx.rec(0, frow);
    }
    if (std.c.getenv("ZHDB_EXPLAIN") != null) std.debug.print("[plan] fused-stream-aggregate dims={d} groups={d}\n", .{ dims.items.len, groups.items.len });
    var out_cols = std.ArrayList([]const u8).empty;
    var out_rows = std.ArrayList([]Value).empty;
    if (groups.items.len == 0 and key_names.items.len == 0) {
        const row = try alloc.alloc(Value, specs.items.len);
        for (specs.items, 0..) |sp, si| {
            row[si] = if (sp.kind == 1) .{ .int = 0 } else .null;
        }
        try out_rows.append(alloc, row);
    }
    const OrdKey = struct { spec: ?usize, group: ?usize, desc: bool };
    var keys = std.ArrayList(OrdKey).empty;
    defer keys.deinit(alloc);
    for (sel.order_by) |ob| {
        var spec: ?usize = null;
        var group: ?usize = null;
        const desc = ob.desc;
        switch (ob.expr.*) {
            .int => |n| {
                const nn: usize = @intCast(n);
                if (nn >= 1 and nn <= key_names.items.len) {
                    group = nn - 1;
                } else if (nn > key_names.items.len and nn - key_names.items.len <= specs.items.len) {
                    spec = nn - key_names.items.len - 1;
                } else return null;
            },
            .call => |c| {
                var hit = false;
                for (specs.items, 0..) |sp, si| {
                    if (std.ascii.eqlIgnoreCase(sp.name, c.name)) {
                        spec = si;
                        hit = true;
                    }
                }
                if (!hit) return null;
            },
            .column => |alias| {
                var hit = false;
                for (sel.items, 0..) |it, i| {
                    if (it.alias) |a| {
                        if (std.ascii.eqlIgnoreCase(a, alias)) {
                            if (i < key_names.items.len) {
                                group = i;
                            } else {
                                spec = i - key_names.items.len;
                            }
                            hit = true;
                        }
                    }
                }
                if (!hit) {
                    for (key_names.items, 0..) |kn, i| {
                        if (std.ascii.eqlIgnoreCase(kn, alias)) {
                            group = i;
                            hit = true;
                        }
                    }
                }
                if (!hit) return null;
            },
            else => return null,
        }
        try keys.append(alloc, .{ .spec = spec, .group = group, .desc = desc });
    }
    const specValue = struct {
        fn get(g: anytype, sp: anytype, si: usize) f64 {
            return switch (sp.kind) {
                1 => @floatFromInt(g.counts[si]),
                2 => @floatFromInt(g.sums[si]),
                3 => @floatFromInt(g.mins[si]),
                4 => @floatFromInt(g.maxs[si]),
                else => if (g.counts[si] > 0) @as(f64, @floatFromInt(g.sums[si])) / @as(f64, @floatFromInt(g.counts[si])) else 0,
            };
        }
    }.get;
    var order = std.ArrayList(usize).empty;
    defer order.deinit(alloc);
    for (groups.items, 0..) |_, gi| try order.append(alloc, gi);
    if (keys.items.len > 0) {
        const SortCtx = struct {
            groups: []G,
            specs: []const Spec,
            keys: []const OrdKey,
            fn less(c: @This(), a: usize, b: usize) bool {
                for (c.keys) |k| {
                    var av: f64 = 0;
                    var bv: f64 = 0;
                    if (k.spec) |si| {
                        av = specValue(c.groups[a], c.specs[si], si);
                        bv = specValue(c.groups[b], c.specs[si], si);
                    } else if (k.group) |g2| {
                        const ord = Value.order(c.groups[a].key[g2], c.groups[b].key[g2]);
                        av = switch (ord) {
                            .lt => -1,
                            .eq => 0,
                            .gt => 1,
                        };
                        bv = 0;
                    }
                    if (av == bv) continue;
                    return if (k.desc) av > bv else av < bv;
                }
                return a < b;
            }
        };
        std.mem.sort(usize, order.items, SortCtx{ .groups = groups.items, .specs = specs.items, .keys = keys.items }, SortCtx.less);
    }
    var limit: usize = order.items.len;
    if (sel.limit) |le| {
        if (le.* == .int and le.int >= 0) limit = @min(limit, @as(usize, @intCast(le.int)));
    }
    var emitted: usize = 0;
    for (order.items) |gi| {
        if (emitted >= limit) break;
        emitted += 1;
        const g = groups.items[gi];
        if (sel.having) |h| {
            if (!(Engine.fusedHavingOk(specs.items, g, h) orelse true)) continue;
        }
        const row = try alloc.alloc(Value, key_names.items.len + specs.items.len);
        for (g.key, 0..) |kv, i| row[i] = kv;
        for (specs.items, 0..) |sp, si| {
            row[key_names.items.len + si] = switch (sp.kind) {
                1 => .{ .int = g.counts[si] },
                2 => .{ .int = @intCast(g.sums[si]) },
                3 => .{ .int = g.mins[si] },
                4 => .{ .int = g.maxs[si] },
                else => .{ .float = if (g.counts[si] > 0) @as(f64, @floatFromInt(g.sums[si])) / @as(f64, @floatFromInt(g.counts[si])) else 0 },
            };
        }
        try out_rows.append(alloc, row);
    }
    for (sel.items) |it| {
        try out_cols.append(alloc, it.alias orelse switch (it.expr.*) {
            .column => |n| n,
            .call => |c| c.name,
            else => "?column?",
        });
    }
    return .{ .columns = try out_cols.toOwnedSlice(alloc), .rows = try out_rows.toOwnedSlice(alloc) };
}
pub fn materializeJoinSubqueries(self: *Engine, alloc: std.mem.Allocator, sel: *sql.Select, names: *std.ArrayList([]const u8)) EngineError!void {
    if (sel.join) |*j| try self.materializeJoinSubquery(alloc, j, names);
    for (sel.more_joins) |*j| try self.materializeJoinSubquery(alloc, j, names);
}
pub fn materializeJoinSubquery(self: *Engine, alloc: std.mem.Allocator, j: *sql.Join, names: *std.ArrayList([]const u8)) EngineError!void {
    const sub = j.subquery orelse return;
    const res = try self.execSelect(alloc, sub, true);
    const defs = try alloc.alloc(sql.ColumnDef, res.columns.len);
    for (res.columns, 0..) |c, i| {
        var tn: []const u8 = "text";
        for (res.rows) |r| if (i < r.len and r[i] != .null) {
            tn = Engine.valueTypeName(r[i]);
            break;
        };
        defs[i] = .{ .name = if (i < j.alias_cols.len) j.alias_cols[i] else c, .type_name = tn };
    }
    const name = try std.fmt.allocPrint(alloc, "__derived_{d}", .{engine_mod.tls_join_seq});
    engine_mod.tls_join_seq += 1;
    const t = try Table.create(self.gpa, name, defs);
    for (res.rows) |row| _ = try engine_mod.appendStoredRow(self.gpa, t, row);
    try self.tempTables().put(t.name, t);
    try names.append(alloc, t.name);
    j.table = t.name;
    j.subquery = null;
}

pub fn execJoinChain(self: *Engine, alloc: std.mem.Allocator, sel: *sql.Select, first: sql.Join) EngineError!Result {
    if (std.c.getenv("ZHDB_DBG_JOIN2") != null) std.debug.print("[chain] start first={s} more={d}\n", .{ first.table, sel.more_joins.len });
    const lname = switch (sel.from.?) {
        .table => |n| self.resolveTableName(n),
        else => return error.UnsupportedJoin,
    };
    var pending = std.ArrayList(sql.Join).empty;
    defer pending.deinit(self.gpa);
    try pending.append(self.gpa, first);
    try pending.appendSlice(self.gpa, sel.more_joins);
    // Schema-qualified names (`public.x`, `pg_catalog.pg_class`) must be
    // canonicalized before the chain builds its temp tables, otherwise the
    // column qualifiers of later steps no longer match.
    for (pending.items) |*j| j.table = self.resolveTableName(j.table);
    if (std.c.getenv("ZHDB_NO_FUSE") == null) {
        if (try self.starJoinAggregate(alloc, sel, lname)) |res| return res;
    }
    self.calibrateCostsFor(self.findColumnar(lname));
    var filter_names = std.ArrayList([]const u8).empty;
    defer filter_names.deinit(self.gpa);
    try filter_names.append(self.gpa, lname);
    for (pending.items) |j| try filter_names.append(self.gpa, j.table);
    if (std.c.getenv("ZHDB_DBG_DP") != null) std.debug.print("[chain] buildJoinFilters...\n", .{});
    const join_filters = try self.buildJoinFilters(alloc, sel, filter_names.items);
    if (std.c.getenv("ZHDB_DBG_DP") != null) std.debug.print("[chain] buildJoinFilters ok\n", .{});
    self.ensureStats(lname);
    for (pending.items) |j| self.ensureStats(j.table);
    if (std.c.getenv("ZHDB_DBG_DP") != null) std.debug.print("[chain] stats ok tables={d}\n", .{pending.items.len});
    const m = @min(pending.items.len, 8);
    const nmask: usize = @as(usize, 1) << @intCast(m);
    var cost: [256]f64 = undefined;
    for (&cost) |*c| c.* = std.math.inf(f64);
    var rows: [256]f64 = @splat(0);
    var tie: [256]f64 = @splat(std.math.inf(f64));
    var prev: [256]u16 = @splat(0);
    var added: [256]u8 = @splat(255);
    var key_rng: [256]?[2]i64 = undefined;
    for (&key_rng) |*r| r.* = null;
    var kd: [256]engine_mod.KeyDist = undefined;
    for (&kd) |*x| x.* = .{};
    const start_rows: f64 = @as(f64, @floatFromInt((self.find(lname) orelse return error.TableNotFound).rows.items.len)) * self.whereSelectivity(lname, sel.where);
    cost[0] = 0;
    rows[0] = start_rows;
    var mask: usize = 0;
    while (mask < nmask) : (mask += 1) {
        if (std.math.isInf(cost[mask])) continue;
        var i: usize = 0;
        while (i < m) : (i += 1) {
            const bit: usize = @as(usize, 1) << @intCast(i);
            if (mask & bit != 0) continue;
            const j = pending.items[i];
            const earlier = (@as(usize, 1) << @intCast(i)) - 1;
            if ((j.left or j.right) and (mask & earlier) != earlier) continue;
            var connected = self.joinConnects(lname, sel.alias, j);
            if (!connected) {
                var k: usize = 0;
                while (k < m) : (k += 1) {
                    if (mask & (@as(usize, 1) << @intCast(k)) == 0) continue;
                    if (self.joinConnects(pending.items[k].table, pending.items[k].alias, j)) {
                        connected = true;
                        break;
                    }
                }
            }
            if (!connected) continue;
            const rn: f64 = @floatFromInt((self.find(j.table) orelse continue).rows.items.len);
            const ndv = self.joinNdv(j, lname, sel.where, key_rng[mask]);
            const base_sel: f64 = if (ndv > 0) 1.0 / ndv else 0.1;
            const jsel: f64 = base_sel * self.selCorrection(j.table);
            if (std.c.getenv("ZHDB_DBG_DP") != null) std.debug.print("[dp] mask={d} +{s} ndv={d:.1} rng={any} jsel={d:.6}\n", .{ mask, j.table, ndv, key_rng[mask], jsel });
            const nxt = mask | bit;
            var mask_has_extra = false;
            var me: usize = 0;
            while (me < m) : (me += 1) {
                if (mask & (@as(usize, 1) << @intCast(me)) == 0) continue;
                if (pending.items[me].extra_eqs.len > 0) {
                    mask_has_extra = true;
                    break;
                }
            }
            var cand_kd = engine_mod.KeyDist{};
            var new_rows: f64 = 0;
            var dup_ok = false;
            var dp_rows_set = false;
            var ct_name_o: ?[]const u8 = null;
            var ct_alias_o: ?[]const u8 = null;
            if (j.on.* == .binary) {
                var ct_name: []const u8 = lname;
                var ct_alias: ?[]const u8 = sel.alias;
                var ct_ok = self.joinConnects(lname, sel.alias, j);
                if (!ct_ok) {
                    var kk: usize = 0;
                    while (kk < m) : (kk += 1) {
                        if (mask & (@as(usize, 1) << @intCast(kk)) == 0) continue;
                        if (self.joinConnects(pending.items[kk].table, pending.items[kk].alias, j)) {
                            ct_name = pending.items[kk].table;
                            ct_alias = pending.items[kk].alias;
                            ct_ok = true;
                            break;
                        }
                    }
                }
                if (ct_ok) {
                    ct_name_o = ct_name;
                    ct_alias_o = ct_alias;
                    if (self.find(ct_name)) |ctt| {
                        if (self.find(j.table)) |jtt| {
                            if (engine_mod.keyColOfJoin(ctt, ct_name, ct_alias, j.on)) |ck| {
                                if (engine_mod.keyColOfJoin(jtt, j.table, j.alias, j.on)) |jk| {
                                    const jd = self.baseKeyDist(j.table, jk, self.whereSelectivity(j.table, sel.where));
                                    var ld = engine_mod.KeyDist{};
                                    var scaled_from = false;
                                    var exact_pair: ?engine_mod.KeyDist = null;
                                    if (mask == 0) {
                                        if (self.find(lname)) |ltx| {
                                            if (self.exactJoinedDist(ltx, ck, jtt, jk)) |ed| exact_pair = ed;
                                        }
                                        ld = if (exact_pair) |ed| ed else self.baseKeyDist(lname, ck, self.whereSelectivity(lname, sel.where));
                                    } else if (!mask_has_extra and kd[mask].valid and engine_mod.keyDistKnows(kd[mask], ct_name, ck)) {
                                        if (self.classJoinPairs(kd[mask].members[0..kd[mask].nm], jtt, jk)) |jn| {
                                            cand_kd = jn.kd;
                                            new_rows = jn.pairs;
                                            dup_ok = true;
                                            dp_rows_set = true;
                                            scaled_from = true;
                                        } else {
                                            ld = kd[mask];
                                        }
                                    } else if (mask != 0) {
                                        var got = false;
                                        const allow_scan = std.c.getenv("ZHDB_NO_FANOUT") == null;
                                        if (allow_scan and mask_has_extra) {
                                            if (self.multiKeyStarFanout(ct_name, ct_alias, lname, sel.alias, pending.items, mask, m, ck, jtt, jk)) |jn| {
                                                cand_kd = jn.kd;
                                                new_rows = jn.pairs;
                                                dup_ok = true;
                                                dp_rows_set = true;
                                                scaled_from = true;
                                                got = true;
                                            } else if (self.multiKeyTreeFanout(ct_name, ct_alias, lname, sel.alias, pending.items, mask, m, ck, jtt, jk)) |jn| {
                                                cand_kd = jn.kd;
                                                new_rows = jn.pairs;
                                                dup_ok = true;
                                                dp_rows_set = true;
                                                scaled_from = true;
                                                got = true;
                                            }
                                        } else if (allow_scan) {
                                            if (self.treeFanoutJoin(ct_name, ct_alias, lname, sel.alias, pending.items, mask, m, ck, jtt, jk)) |jn| {
                                                cand_kd = jn.kd;
                                                new_rows = jn.pairs;
                                                dup_ok = true;
                                                dp_rows_set = true;
                                                scaled_from = true;
                                                got = true;
                                            } else if (self.maskFanoutJoin(ct_name, ct_alias, lname, sel.alias, pending.items, mask, m, ck, jtt, jk)) |jn| {
                                                cand_kd = jn.kd;
                                                new_rows = jn.pairs;
                                                dup_ok = true;
                                                dp_rows_set = true;
                                                scaled_from = true;
                                                got = true;
                                            } else if (self.hubFanoutJoin(ct_name, ct_alias, lname, sel.alias, pending.items, mask, m, ck, jtt, jk)) |jn| {
                                                cand_kd = jn.kd;
                                                new_rows = jn.pairs;
                                                dup_ok = true;
                                                dp_rows_set = true;
                                                scaled_from = true;
                                                got = true;
                                            }
                                        }
                                        for (kd[mask].members[0..kd[mask].nm]) |mem| {
                                            if (got) break;
                                            if (!allow_scan or mask_has_extra) break;
                                            if (!std.ascii.eqlIgnoreCase(mem.t, ct_name)) continue;
                                            if (mem.c == ck) continue;
                                            if (self.switchedJoinPairs(ctt, kd[mask].members[0..kd[mask].nm], mem.c, ck, jtt, jk)) |jn| {
                                                cand_kd = jn.kd;
                                                new_rows = jn.pairs;
                                                dup_ok = true;
                                                dp_rows_set = true;
                                                scaled_from = true;
                                                got = true;
                                                break;
                                            }
                                            if (self.switchedKeyDist(ctt, kd[mask], mem.c, ck)) |sd| {
                                                ld = sd;
                                                got = true;
                                                break;
                                            }
                                        }
                                        if (!got) {
                                            const bd = self.baseKeyDist(ct_name, ck, 1.0);
                                            const ct_rows: f64 = @floatFromInt(ctt.rows.items.len);
                                            if (bd.valid and ct_rows > 0 and rows[mask] > 0) {
                                                ld = engine_mod.scaleKeyDist(bd, rows[mask] / ct_rows);
                                                scaled_from = true;
                                            }
                                        } else {
                                            scaled_from = true;
                                        }
                                    }
                                    if (exact_pair) |ed| {
                                        cand_kd = ed;
                                        new_rows = ed.rows;
                                        dup_ok = true;
                                        dp_rows_set = true;
                                    } else if (!dup_ok and !dp_rows_set and !mask_has_extra and ld.valid and mask != 0 and scaled_from) {
                                        if (self.joinDistWithBase(ld, jtt, jk)) |jn| {
                                            cand_kd = jn.kd;
                                            new_rows = jn.pairs;
                                            dup_ok = true;
                                            dp_rows_set = true;
                                        }
                                    }
                                    if (!dup_ok and !dp_rows_set and ld.valid and jd.valid) {
                                        cand_kd = engine_mod.joinKeyDist(ld, jd);
                                        if (cand_kd.valid) {
                                            new_rows = cand_kd.rows;
                                            dup_ok = true;
                                            if (!cand_kd.scaled and !scaled_from) {
                                                if (self.exactKeyProduct(cand_kd.members[0..cand_kd.nm], sel.where)) |prod| {
                                                    new_rows = prod;
                                                    if (std.c.getenv("ZHDB_DBG_DP") != null) std.debug.print("[dp] exact-product members={d} -> {d:.0}\n", .{ cand_kd.nm, prod });
                                                } else if (std.c.getenv("ZHDB_DBG_DP") != null) {
                                                    std.debug.print("[dp] exact-product null members={d}\n", .{cand_kd.nm});
                                                }
                                            }
                                            if (scaled_from and std.c.getenv("ZHDB_DBG_DP") != null) {
                                                const ctr: f64 = @floatFromInt(ctt.rows.items.len);
                                                std.debug.print("[dp] prov-scaled ct={s} ck={d} mult={d:.3} members={d} -> {d:.0}\n", .{
                                                    ct_name,
                                                    ck,
                                                    if (ctr > 0) rows[mask] / ctr else 1,
                                                    cand_kd.nm,
                                                    new_rows,
                                                });
                                            }
                                        }
                                    }
                                    if (!dup_ok) {
                                        if (self.estimateJoinPairs(ctt, ck, jtt, jk)) |pe| {
                                            const ct_rows: f64 = @floatFromInt(ctt.rows.items.len);
                                            if (ct_rows > 0) {
                                                new_rows = pe * rows[mask] / ct_rows * self.whereSelectivity(j.table, sel.where);
                                                dp_rows_set = true;
                                                if (std.c.getenv("ZHDB_DBG_DP") != null) std.debug.print("[dp] pair-scaled +{s} pairs={d:.0} rows={d:.0}\n", .{ j.table, pe, new_rows });
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            if (!dup_ok and !dp_rows_set) new_rows = rows[mask] * rn * self.whereSelectivity(j.table, sel.where) * jsel;
            if (j.extra_eqs.len > 0) {
                if (ct_name_o) |ctn| {
                    if (self.find(ctn)) |ctt2| {
                        if (self.find(j.table)) |jtt2| {
                            new_rows *= self.extraEstimate(
                                alloc,
                                j,
                                ctt2,
                                ctn,
                                ct_alias_o,
                                null,
                                jtt2,
                                j.table,
                                j.alias,
                            );
                        }
                    }
                }
            }
            if (std.c.getenv("ZHDB_DBG_DP") != null) std.debug.print("[dp] dup mask={d} +{s} ok={} rows={d:.0}\n", .{ mask, j.table, dup_ok, new_rows });
            const c = cost[mask] + new_rows;
            const better = c < cost[nxt] - 1e-9 or (@abs(c - cost[nxt]) <= 1e-9 and rn < tie[nxt]);
            if (better) {
                cost[nxt] = c;
                rows[nxt] = new_rows;
                tie[nxt] = rn;
                prev[nxt] = @intCast(mask);
                added[nxt] = @intCast(i);
                kd[nxt] = if (dup_ok) cand_kd else .{};
                var rng: ?[2]i64 = key_rng[mask];
                if (rng == null) {
                    if (self.find(lname)) |lt3| {
                        const lk = engine_mod.keyCol(lt3, j.on.binary.lhs) orelse engine_mod.keyCol(lt3, j.on.binary.rhs);
                        if (lk) |k3| {
                            if (k3 < lt3.stats.len and lt3.stats[k3].ndv > 0) rng = .{ lt3.stats[k3].min, lt3.stats[k3].max };
                        }
                    }
                }
                if (self.find(j.table)) |jt| {
                    const rk = engine_mod.keyCol(jt, j.on.binary.lhs) orelse engine_mod.keyCol(jt, j.on.binary.rhs);
                    if (rk) |k4| {
                        if (k4 < jt.stats.len and jt.stats[k4].ndv > 0) {
                            const rmin = jt.stats[k4].min;
                            const rmax = jt.stats[k4].max;
                            rng = if (rng) |r0| .{ @max(r0[0], rmin), @min(r0[1], rmax) } else .{ rmin, rmax };
                        }
                    }
                }
                key_rng[nxt] = rng;
            }
        }
    }
    const full: usize = nmask - 1;
    if (std.math.isInf(cost[full])) {
        if (std.c.getenv("ZHDB_DBG_DP") != null) {
            std.debug.print("[dp] no plan lname={s} alias={?s} m={d} pending:", .{ lname, sel.alias, m });
            for (pending.items) |pj| std.debug.print(" {s}/{?s}", .{ pj.table, pj.alias });
            std.debug.print("\n", .{});
        }
        return error.UnsupportedJoin;
    }
    var seq = std.ArrayList(usize).empty;
    defer seq.deinit(self.gpa);
    var walk: usize = full;
    while (walk != 0) {
        try seq.append(self.gpa, added[walk]);
        walk = prev[walk];
    }
    std.mem.reverse(usize, seq.items);
    // USING joins (and their multi-column extra equalities) are sensitive to
    // reordering: a later ON may reference a table that the cost-based order
    // has not joined yet. Execute such chains in the declared order.
    var force_original = false;
    for (pending.items) |jj| if (jj.using_cols.len > 0 or jj.extra_eqs.len > 1) {
        force_original = true;
        break;
    };
    if (force_original) {
        seq.clearRetainingCapacity();
        for (0..pending.items.len) |oi| try seq.append(self.gpa, oi);
    }
    var cur: []const u8 = lname;
    var cur_tmp = false;
    var cur_range: ?[2]i64 = null;
    var cur_quals = std.ArrayList(engine_mod.ChainQual).empty;
    defer cur_quals.deinit(self.gpa);
    if (self.find(lname)) |lt0| {
        for (lt0.cols, 0..) |_, ci0| {
            if (sel.alias) |al| cur_quals.append(self.gpa, .{ .qual = al, .col = ci0 }) catch {};
            cur_quals.append(self.gpa, .{ .qual = lname, .col = ci0 }) catch {};
        }
    }
    var exec_est: f64 = rows[full];
    var order = std.ArrayList([]const u8).empty;
    defer order.deinit(self.gpa);
    try order.append(self.gpa, lname);
    if (std.c.getenv("ZHDB_EXPLAIN") != null) std.debug.print("[plan] join dp tables={d} est_rows={d:.0} work={d:.0}\n", .{ m + 1, rows[full], cost[full] });
    for (seq.items, 0..) |i, step_idx| {
        const j = pending.items[i];
        if (std.c.getenv("ZHDB_EXPLAIN") != null) std.debug.print("[plan] join step {s} + {s}\n", .{ cur, j.table });
        var j2 = j;
        if (j.on.* == .binary and j.on.binary.op == .eq) {
            if (self.find(cur)) |cur_t0| {
                const lci = engine_mod.chainQualCol(cur_t0, cur_quals.items, j.on.binary.lhs);
                const rci = engine_mod.chainQualCol(cur_t0, cur_quals.items, j.on.binary.rhs);
                const which_left = (lci != null and rci == null);
                const pick: ?usize = if (which_left) lci else if (rci != null and lci == null) rci else null;
                if (pick) |idx| {
                    if (sql.cloneExpr(alloc, j.on)) |on2| {
                        if (alloc.create(sql.Expr)) |nd| {
                            const orig = if (which_left) j.on.binary.lhs else j.on.binary.rhs;
                            const nm: []const u8 = switch (orig.*) {
                                .column => |x| x,
                                else => "",
                            };
                            nd.* = .{ .column_idx = .{ .idx = @intCast(idx), .name = nm } };
                            if (which_left) on2.binary.lhs = nd else on2.binary.rhs = nd;
                            j2 = .{
                                .table = j.table,
                                .on = on2,
                                .left = j.left,
                                .right = j.right,
                                .alias = j.alias,
                                .extra_eqs = j.extra_eqs,
                            };
                        } else |_| {}
                    } else |_| {}
                }
            }
        }
        const is_last = step_idx + 1 == seq.items.len;
        if (is_last and !j.left and !j.right and std.c.getenv("ZHDB_NO_CHAIN_STREAM") == null and sel.where == null and sel.having == null and !sel.distinct and engine_mod.selWantsView(sel)) {
            var agg_sel = sel.*;
            agg_sel.from = .{ .table = cur };
            agg_sel.join = j2;
            agg_sel.more_joins = &.{};
            if (self.find(cur)) |lt2| {
                if (self.find(j.table)) |rt2| {
                    if (try self.joinAggregate(alloc, &agg_sel, j2, cur, lt2, rt2)) |res| {
                        const needs_empty_row = res.rows.len == 0 and sel.group_by.len == 0 and sel.having == null;
                        if (!needs_empty_row) {
                            if (std.c.getenv("ZHDB_EXPLAIN") != null) std.debug.print("[plan] join stream-aggregate tail rows={d}\n", .{res.rows.len});
                            if (cur_tmp) self.dropJoinTemp(cur);
                            return res;
                        }
                    }
                }
            }
        }
        var step = sel.*;
        step.from = .{ .table = cur };
        step.join = j2;
        step.more_joins = &.{};
        step.where = null;
        step.group_by = &.{};
        step.having = null;
        step.order_by = &.{};
        step.limit = null;
        step.offset = null;
        const cur_t = self.find(cur) orelse return error.TableNotFound;
        const next_t = self.find(j.table) orelse return error.TableNotFound;
        const cur_rows: f64 = @floatFromInt(cur_t.rows.items.len);
        const rn2: f64 = @floatFromInt(next_t.rows.items.len);
        const ndv2 = self.joinNdvAlias(j, lname, sel.where, cur_range, if (std.ascii.eqlIgnoreCase(cur, lname)) sel.alias else null, j.alias);
        const base2: f64 = if (ndv2 > 0) 1.0 / ndv2 else 0.1;
        const cur_sel = self.whereSelectivity(cur, sel.where);
        const next_sel = self.whereSelectivity(j.table, sel.where);
        var pair_est: ?f64 = null;
        if (j.on.* == .binary) {
            const lk = engine_mod.chainQualCol(cur_t, cur_quals.items, j.on.binary.lhs) orelse engine_mod.chainQualCol(cur_t, cur_quals.items, j.on.binary.rhs);
            const rl = engine_mod.colOfSide(next_t, j.table, j.alias, j.on.binary.lhs);
            const rr = engine_mod.colOfSide(next_t, j.table, j.alias, j.on.binary.rhs);
            const rk = rl orelse rr;
            if (lk != null and rk != null) pair_est = self.estimateJoinPairs(cur_t, lk.?, next_t, rk.?);
        }
        var step_est = if (pair_est) |pe| pe * cur_sel * next_sel else cur_rows * cur_sel * rn2 * next_sel * base2 * self.selCorrection(j.table);
        if (j.extra_eqs.len > 0) {
            const lalias2: ?[]const u8 = if (std.ascii.eqlIgnoreCase(cur, lname)) sel.alias else null;
            step_est *= self.extraEstimate(
                alloc,
                j,
                cur_t,
                cur,
                lalias2,
                cur_quals.items,
                next_t,
                j.table,
                j.alias,
            );
        }
        exec_est = step_est;
        var cur_filt: ?*sql.Expr = null;
        for (filter_names.items, 0..) |nm2, fi| {
            if (std.ascii.eqlIgnoreCase(nm2, cur)) {
                cur_filt = join_filters[fi];
                break;
            }
        }
        var next_filt: ?*sql.Expr = null;
        for (filter_names.items, 0..) |nm2, fi| {
            if (std.ascii.eqlIgnoreCase(nm2, j.table)) {
                next_filt = join_filters[fi];
                break;
            }
        }
        if (j.left or j.right) {
            cur_filt = null;
            next_filt = null;
        }
        if (std.c.getenv("ZHDB_DBG_DP") != null) std.debug.print("[chain] step -> {s}\n", .{j2.table});
        _ = try self.execJoinImpl(alloc, &step, j2, false, cur_filt, next_filt, cur_quals.items);
        const next = engine_mod.tls_kept_join orelse return error.UnsupportedJoin;
        const step_actual: usize = if (self.tempTables().get(next)) |tp| tp.rows.items.len else 0;
        self.recordJoinFeedback(j.table, step_est, step_actual);
        if (std.c.getenv("ZHDB_EXPLAIN") != null) {
            std.debug.print("[plan] join step {s} est={d:.0} actual={d} sel_corr={d:.3}\n", .{
                j.table, step_est, step_actual, self.selCorrection(j.table),
            });
        }
        if (self.find(j.table)) |jt| {
            const rk = engine_mod.keyCol(jt, j.on.binary.lhs) orelse engine_mod.keyCol(jt, j.on.binary.rhs);
            if (rk) |k4| {
                if (k4 < jt.stats.len and jt.stats[k4].ndv > 0) {
                    if (cur_range == null) {
                        if (self.find(cur)) |lt3| {
                            const lk = engine_mod.keyCol(lt3, j.on.binary.lhs) orelse engine_mod.keyCol(lt3, j.on.binary.rhs);
                            if (lk) |k3| {
                                if (k3 < lt3.stats.len and lt3.stats[k3].ndv > 0) cur_range = .{ lt3.stats[k3].min, lt3.stats[k3].max };
                            }
                        }
                    }
                    const rmin = jt.stats[k4].min;
                    const rmax = jt.stats[k4].max;
                    cur_range = if (cur_range) |r0| .{ @max(r0[0], rmin), @min(r0[1], rmax) } else .{ rmin, rmax };
                }
            }
        }
        {
            const base_len = cur_t.cols.len;
            if (j.alias) |al| {
                for (next_t.cols, 0..) |_, ci1| {
                    cur_quals.append(self.gpa, .{ .qual = al, .col = base_len + ci1 }) catch {};
                }
            }
            for (next_t.cols, 0..) |_, ci1| {
                cur_quals.append(self.gpa, .{ .qual = j.table, .col = base_len + ci1 }) catch {};
            }
        }
        if (cur_tmp) self.dropJoinTemp(cur);
        cur = next;
        cur_tmp = true;
        try order.append(self.gpa, j.table);
    }
    if (std.c.getenv("ZHDB_EXPLAIN") != null) {
        const actual = if (self.tempTables().get(cur)) |tp| tp.rows.items.len else 0;
        std.debug.print("[plan] join rows est={d:.0} actual={d} (dp est {d:.0})\n", .{ exec_est, actual, rows[full] });
    }
    if (std.c.getenv("ZHDB_EXPLAIN") != null) {
        std.debug.print("[plan] join order:", .{});
        for (order.items) |nm2| std.debug.print(" {s}", .{nm2});
        std.debug.print("\n", .{});
    }
    defer if (cur_tmp) self.dropJoinTemp(cur);
    var final = sel.*;
    final.from = .{ .table = cur };
    final.join = null;
    final.more_joins = &.{};
    final.alias = null;
    final.alias_cols = &.{};
    return self.execSelect(alloc, &final, true);
}
pub fn joinConnects(self: *Engine, cur: []const u8, cur_alias: ?[]const u8, j: sql.Join) bool {
    if (joinEqConnects(self, cur, cur_alias, j.table, j.alias, j.on)) return true;
    // The parser may keep a constant conjunct as j.on and store the actual
    // two-table equality in extra_eqs.
    for (j.extra_eqs) |e| {
        if (joinEqConnects(self, cur, cur_alias, j.table, j.alias, e)) return true;
    }
    return false;
}
fn joinEqConnects(self: *Engine, cur: []const u8, cur_alias: ?[]const u8, jtable: []const u8, jalias: ?[]const u8, e: *sql.Expr) bool {
    if (e.* != .binary or e.binary.op != .eq) return false;
    const lt = self.find(cur) orelse return false;
    const rt = self.find(jtable) orelse return false;
    const a_in_cur = engine_mod.colOfSide(lt, cur, cur_alias, e.binary.lhs) != null;
    const b_in_cur = engine_mod.colOfSide(lt, cur, cur_alias, e.binary.rhs) != null;
    const a_in_new = engine_mod.colOfSide(rt, jtable, jalias, e.binary.lhs) != null;
    const b_in_new = engine_mod.colOfSide(rt, jtable, jalias, e.binary.rhs) != null;
    if (std.c.getenv("ZHDB_DBG_DP") != null) std.debug.print("[connect] cur={s}/{?s} new={s}/{?s} a={}{} b={}{}\n", .{ cur, cur_alias, jtable, jalias, a_in_cur, a_in_new, b_in_cur, b_in_new });
    return (a_in_cur and b_in_new) or (b_in_cur and a_in_new);
}
pub fn tableColOf(self: *Engine, table: []const u8, e: *sql.Expr) ?usize {
    return self.tableColOfAlias(table, e, null);
}
pub fn tableColOfAlias(self: *Engine, table: []const u8, e: *sql.Expr, alias: ?[]const u8) ?usize {
    const t = self.find(table) orelse return null;
    return switch (e.*) {
        .column => |name| blk: {
            if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| {
                const q = name[0..dot];
                const qb = stripSchema(q);
                const ok = std.ascii.eqlIgnoreCase(q, table) or std.ascii.eqlIgnoreCase(qb, table) or
                    std.ascii.eqlIgnoreCase(q, stripSchema(table)) or std.ascii.eqlIgnoreCase(qb, stripSchema(table)) or
                    (alias != null and (std.ascii.eqlIgnoreCase(q, alias.?) or std.ascii.eqlIgnoreCase(qb, alias.?)));
                if (!ok) break :blk null;
                break :blk findCol(t, name[dot + 1 ..]);
            }
            break :blk findCol(t, name);
        },
        .column_idx => |c| c.idx,
        else => null,
    };
}
pub fn isLiteral(e: *sql.Expr) bool {
    return e.* == .int or e.* == .float or e.* == .string or e.* == .null_lit;
}
pub fn filterEqColAlias(self: *Engine, where: ?*sql.Expr, table: []const u8, alias: ?[]const u8) ?usize {
    const e = where orelse return null;
    switch (e.*) {
        .binary => |b| {
            if (b.op == .and_op) return self.filterEqColAlias(b.lhs, table, alias) orelse self.filterEqColAlias(b.rhs, table, alias);
            if (b.op != .eq) return null;
            if (self.tableColOfAlias(table, b.lhs, alias)) |ci| {
                if (isLiteral(b.rhs)) return ci;
            }
            if (self.tableColOfAlias(table, b.rhs, alias)) |ci| {
                if (isLiteral(b.lhs)) return ci;
            }
            return null;
        },
        else => return null,
    }
}
pub fn exprTables(self: *Engine, e: *sql.Expr, names: []const []const u8, owner: *?usize, ok: *bool) void {
    if (!ok.*) return;
    switch (e.*) {
        .column => |name| {
            var idx: ?usize = null;
            if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| {
                for (names, 0..) |nm, i| {
                    if (std.ascii.eqlIgnoreCase(nm, name[0..dot])) {
                        idx = i;
                        break;
                    }
                }
                if (idx == null) {
                    ok.* = false;
                    return;
                }
                if (self.find(names[idx.?])) |t| {
                    if (findCol(t, name[dot + 1 ..]) == null) {
                        ok.* = false;
                        return;
                    }
                }
            } else {
                var count: usize = 0;
                for (names, 0..) |nm, i| {
                    if (self.find(nm)) |t| {
                        if (findCol(t, name) != null) {
                            count += 1;
                            idx = i;
                        }
                    }
                }
                if (count != 1) {
                    ok.* = false;
                    return;
                }
            }
            if (owner.*) |o| {
                if (o != idx.?) ok.* = false;
            } else owner.* = idx;
        },
        .column_idx => ok.* = false,
        .binary => |b| {
            self.exprTables(b.lhs, names, owner, ok);
            self.exprTables(b.rhs, names, owner, ok);
        },
        .negate => |x| self.exprTables(x, names, owner, ok),
        .not => |x| self.exprTables(x, names, owner, ok),
        .is_null => |x| self.exprTables(x.operand, names, owner, ok),
        .like => |x| {
            self.exprTables(x.operand, names, owner, ok);
            self.exprTables(x.pattern, names, owner, ok);
        },
        .in_list => |x| {
            self.exprTables(x.operand, names, owner, ok);
            for (x.items) |it| self.exprTables(it, names, owner, ok);
        },
        .between => |x| {
            self.exprTables(x.operand, names, owner, ok);
            self.exprTables(x.low, names, owner, ok);
            self.exprTables(x.high, names, owner, ok);
        },
        .call => |c| for (c.args) |a| self.exprTables(a, names, owner, ok),
        .in_subquery, .exists, .star, .star_table => ok.* = false,
        else => {},
    }
}
pub fn assignConjuncts(self: *Engine, alloc: std.mem.Allocator, e: *sql.Expr, names: []const []const u8, out: []?*sql.Expr) !void {
    switch (e.*) {
        .binary => |b| {
            if (b.op == .and_op) {
                try self.assignConjuncts(alloc, b.lhs, names, out);
                try self.assignConjuncts(alloc, b.rhs, names, out);
                return;
            }
        },
        else => {},
    }
    var owner: ?usize = null;
    var ok = true;
    self.exprTables(e, names, &owner, &ok);
    if (!ok or owner == null) return;
    const i = owner.?;
    if (out[i]) |prev| {
        const n = try alloc.create(sql.Expr);
        n.* = .{ .binary = .{ .op = .and_op, .lhs = prev, .rhs = e } };
        out[i] = n;
    } else out[i] = e;
}
pub fn buildJoinFilters(self: *Engine, alloc: std.mem.Allocator, sel: *sql.Select, names: []const []const u8) ![]?*sql.Expr {
    const out = try alloc.alloc(?*sql.Expr, names.len);
    @memset(out, null);
    if (sel.where) |w| try self.assignConjuncts(alloc, w, names, out);
    if (std.c.getenv("ZHDB_NO_JOIN_BIND") == null) {
        for (out, 0..) |maybe, i| {
            const tree = maybe orelse continue;
            const t = self.find(names[i]) orelse {
                out[i] = null;
                continue;
            };
            const copy = sql.cloneExpr(alloc, tree) catch {
                out[i] = null;
                continue;
            };
            engine_mod.bindExpr(copy, t.cols) catch {
                out[i] = null;
                continue;
            };
            out[i] = copy;
        }
    }
    return out;
}
pub fn statEqSel(st: engine_mod.ColStat, k: i64) f64 {
    for (st.mcv) |m| {
        if (m.v == k) return m.freq;
    }
    const rest = @as(f64, @floatFromInt(@max(st.ndv - st.mcv.len, 1)));
    return @max(1.0 - st.mcv_mass, 1e-9) / rest;
}
pub fn statLtFrac(st: engine_mod.ColStat, k: i64) f64 {
    if (st.hist.len < 2) return 0.5;
    var lo: usize = 0;
    while (lo < st.hist.len and st.hist[lo] < k) : (lo += 1) {}
    const denom: f64 = @floatFromInt(st.hist.len - 1);
    return std.math.clamp(@as(f64, @floatFromInt(lo)) / denom, 0.0, 1.0);
}
pub fn statStrEqSel(st: engine_mod.ColStat, s: []const u8) f64 {
    for (st.mcv_str) |m| {
        if (std.mem.eql(u8, m.s, s)) return m.freq;
    }
    const rest = @as(f64, @floatFromInt(@max(st.ndv - st.mcv_str.len, 1)));
    return @max(1.0 - st.mcv_str_mass, 1e-9) / rest;
}
pub fn statStrLtFrac(st: engine_mod.ColStat, s: []const u8) f64 {
    if (st.hist_str.len < 2) return 0.5;
    var lo: usize = 0;
    while (lo < st.hist_str.len and std.mem.order(u8, st.hist_str[lo], s) == .lt) : (lo += 1) {}
    const denom: f64 = @floatFromInt(st.hist_str.len - 1);
    return std.math.clamp(@as(f64, @floatFromInt(lo)) / denom, 0.0, 1.0);
}
pub fn filterEqLitAlias(self: *Engine, where: ?*sql.Expr, table: []const u8, alias: ?[]const u8) ?struct { ci: usize, lit: Value } {
    const e = where orelse return null;
    switch (e.*) {
        .binary => |b| {
            if (b.op == .and_op) return self.filterEqLitAlias(b.lhs, table, alias) orelse self.filterEqLitAlias(b.rhs, table, alias);
            if (b.op != .eq) return null;
            if (self.tableColOfAlias(table, b.lhs, alias)) |ci| {
                if (b.rhs.* == .int) return .{ .ci = ci, .lit = .{ .int = b.rhs.int } };
                if (b.rhs.* == .string) return .{ .ci = ci, .lit = .{ .text = b.rhs.string } };
            }
            if (self.tableColOfAlias(table, b.rhs, alias)) |ci| {
                if (b.lhs.* == .int) return .{ .ci = ci, .lit = .{ .int = b.lhs.int } };
                if (b.lhs.* == .string) return .{ .ci = ci, .lit = .{ .text = b.lhs.string } };
            }
            return null;
        },
        else => return null,
    }
}
pub fn ngramFreq(st: engine_mod.ColStat, a: u8, b: u8, c: u8) ?f64 {
    for (st.ngram) |n| {
        if (n.g[0] == a and n.g[1] == b and n.g[2] == c) return n.freq;
    }
    return null;
}
pub fn suffixFreq(st: engine_mod.ColStat, s: []const u8) ?f64 {
    if (s.len == 0 or s.len > 3) return null;
    for (st.suf) |e| {
        if (e.len != s.len) continue;
        var ok = true;
        for (s, 0..) |ch, i| {
            if (e.s[i] != ch) {
                ok = false;
                break;
            }
        }
        if (ok) return e.freq;
    }
    return null;
}
pub fn runSel(st: engine_mod.ColStat, run: []const u8) f64 {
    if (run.len >= 3) {
        var sel: f64 = 1.0;
        var found: usize = 0;
        var k: usize = 0;
        while (k + 3 <= run.len) : (k += 1) {
            if (ngramFreq(st, run[k], run[k + 1], run[k + 2])) |f| {
                if (f > 0) {
                    if (found == 0 or f < sel) sel = f;
                    found += 1;
                }
            }
        }
        if (found > 0) return sel;
    }
    if (suffixFreq(st, run)) |f| return f;
    return 0.05;
}
pub fn statInfixLikeSel(st: engine_mod.ColStat, pat: []const u8) f64 {
    var best: []const u8 = "";
    var last: []const u8 = "";
    var start: usize = 0;
    var i: usize = 0;
    while (i <= pat.len) : (i += 1) {
        if (i == pat.len or pat[i] == '%' or pat[i] == '_') {
            const run = pat[start..i];
            if (run.len > 0) last = run;
            if (run.len > best.len) best = run;
            start = i + 1;
        }
    }
    if (best.len == 0) return 1.0;
    var sel = runSel(st, best);
    if (last.len > 0 and last.len <= 3 and !std.mem.eql(u8, last, best)) {
        if (suffixFreq(st, last)) |tf| sel *= tf;
    }
    return std.math.clamp(sel, 1e-4, 1.0);
}
pub fn statLikeSel(st: engine_mod.ColStat, pat: []const u8) f64 {
    var star: ?usize = null;
    for (pat, 0..) |ch, i| {
        if (ch == '%' or ch == '_') {
            star = i;
            break;
        }
    }
    const sp = star orelse return statStrEqSel(st, pat);
    if (sp == 0 or sp + 1 != pat.len or pat[sp] != '%') return statInfixLikeSel(st, pat);
    const prefix = pat[0..sp];
    if (prefix.len == 0) return 1.0;
    var buf: [256]u8 = undefined;
    if (prefix.len > buf.len) return 0.1;
    @memcpy(buf[0..prefix.len], prefix);
    var ulen = prefix.len;
    while (ulen > 0) {
        ulen -= 1;
        if (buf[ulen] < 0xFF) {
            buf[ulen] += 1;
            ulen += 1;
            break;
        }
    }
    if (ulen == 0) return 1.0;
    const upper = buf[0..ulen];
    const lo = statStrLtFrac(st, prefix);
    const hi = statStrLtFrac(st, upper);
    var sel = @max(hi - lo, 0.0);
    var m: f64 = 0;
    for (st.mcv_str) |e| {
        if (e.s.len >= prefix.len and std.mem.eql(u8, e.s[0..prefix.len], prefix)) m += e.freq;
    }
    sel = @max(sel, m);
    return std.math.clamp(sel, 1e-6, 1.0);
}
pub fn ensureColStatQuick(self: *Engine, t: *Table, ci: usize) bool {
    if (ci >= t.cols.len) return false;
    if (ci < t.stats.len and (t.stats[ci].ndv > 0 or t.stats[ci].min != t.stats[ci].max)) return true;
    const ct = self.findColumnar(t.name) orelse return false;
    if (ci >= ct.cols.len) return false;
    if (t.stats.len != t.cols.len) {
        const grown = self.gpa.alloc(engine_mod.ColStat, t.cols.len) catch return false;
        @memset(grown, .{});
        const n = @min(t.stats.len, grown.len);
        @memcpy(grown[0..n], t.stats[0..n]);
        if (t.stats.len > 0) self.gpa.free(t.stats);
        t.stats = grown;
    }
    var st = t.stats[ci];
    if (ci < ct.enc.len and ct.enc[ci] != null) st.ndv = ct.enc[ci].?.first.len;
    switch (ct.data[ci]) {
        .ints => |v| {
            if (v.len > 0) {
                st.min = v[0];
                st.max = v[0];
                for (v[1..]) |x| {
                    st.min = @min(st.min, x);
                    st.max = @max(st.max, x);
                }
                if (st.ndv == 0) st.ndv = @intCast(@min(v.len, 20000));
            }
        },
        .floats => |v| {
            var have = false;
            for (v) |x| {
                if (std.math.isNan(x)) continue;
                const k = engine_mod.f64Key(x);
                if (!have) {
                    st.min = k;
                    st.max = k;
                    have = true;
                } else {
                    st.min = @min(st.min, k);
                    st.max = @max(st.max, k);
                }
            }
            if (have and st.ndv == 0) st.ndv = @intCast(@min(v.len, 20000));
        },
        else => {},
    }
    t.stats[ci] = st;
    return st.ndv > 0;
}
pub fn orExprSupported(e: *sql.Expr) bool {
    return switch (e.*) {
        .column, .column_idx, .int, .float, .string, .null_lit => true,
        .binary => |b| orExprSupported(b.lhs) and orExprSupported(b.rhs),
        .negate => |x| orExprSupported(x),
        .not => |x| orExprSupported(x),
        .is_null => |x| orExprSupported(x.operand),
        .in_list => |x| blk: {
            if (!orExprSupported(x.operand)) break :blk false;
            for (x.items) |it| if (!orExprSupported(it)) break :blk false;
            break :blk true;
        },
        .between => |x| orExprSupported(x.operand) and orExprSupported(x.low) and orExprSupported(x.high),
        .like => |x| orExprSupported(x.operand) and orExprSupported(x.pattern),
        .in_subquery => |x| orExprSupported(x.operand),
        .call => |c| blk: {
            for (c.args) |a| if (!orExprSupported(a)) break :blk false;
            break :blk true;
        },
        else => false,
    };
}
pub fn dupeStringLits(alloc: std.mem.Allocator, e: *sql.Expr) void {
    switch (e.*) {
        .string => |txt| e.* = .{ .string = alloc.dupe(u8, txt) catch txt },
        .binary => |b| {
            dupeStringLits(alloc, b.lhs);
            dupeStringLits(alloc, b.rhs);
        },
        .negate => |x| dupeStringLits(alloc, x),
        .not => |x| dupeStringLits(alloc, x),
        .is_null => |x| dupeStringLits(alloc, x.operand),
        .like => |x| {
            dupeStringLits(alloc, x.operand);
            dupeStringLits(alloc, x.pattern);
        },
        .in_list => |x| {
            dupeStringLits(alloc, x.operand);
            for (x.items) |it| dupeStringLits(alloc, it);
        },
        .between => |x| {
            dupeStringLits(alloc, x.operand);
            dupeStringLits(alloc, x.low);
            dupeStringLits(alloc, x.high);
        },
        .call => |c| for (c.args) |a| dupeStringLits(alloc, a),
        else => {},
    }
}
pub fn orExprSame(a: *sql.Expr, b: *sql.Expr) bool {
    if (std.meta.activeTag(a.*) != std.meta.activeTag(b.*)) return false;
    return switch (a.*) {
        .column => |n| std.mem.eql(u8, n, b.column),
        .column_idx => |c| c.idx == b.column_idx.idx,
        .int => |v| v == b.int,
        .float => |v| v == b.float,
        .string => |v| std.mem.eql(u8, v, b.string),
        .null_lit => true,
        .binary => |x| x.op == b.binary.op and
            orExprSame(x.lhs, b.binary.lhs) and orExprSame(x.rhs, b.binary.rhs),
        .negate => |x| orExprSame(x, b.negate),
        .not => |x| orExprSame(x, b.not),
        .is_null => |x| x.negated == b.is_null.negated and orExprSame(x.operand, b.is_null.operand),
        .in_list => |x| blk: {
            const y = b.in_list;
            if (x.negated != y.negated or x.items.len != y.items.len) break :blk false;
            if (!orExprSame(x.operand, y.operand)) break :blk false;
            for (x.items, y.items) |e1, e2| {
                if (!orExprSame(e1, e2)) break :blk false;
            }
            break :blk true;
        },
        .between => |x| x.negated == b.between.negated and orExprSame(x.operand, b.between.operand) and orExprSame(x.low, b.between.low) and orExprSame(x.high, b.between.high),
        .like => |x| x.negated == b.like.negated and orExprSame(x.operand, b.like.operand) and orExprSame(x.pattern, b.like.pattern),
        else => false,
    };
}
pub fn crossAliasOr(e: *sql.Expr, al: ?[]const u8, ar: ?[]const u8, table: []const u8) bool {
    if (al == null or ar == null) return false;
    return switch (e.*) {
        .binary => |b| blk: {
            if (b.op == .or_op) {
                const l_l = exprBelongsTo(b.lhs, table, al);
                const l_r = exprBelongsTo(b.lhs, table, ar);
                const r_l = exprBelongsTo(b.rhs, table, al);
                const r_r = exprBelongsTo(b.rhs, table, ar);
                if ((l_l and !l_r and r_r and !r_l) or (l_r and !l_l and r_l and !r_r)) break :blk true;
            }
            break :blk crossAliasOr(b.lhs, al, ar, table) or crossAliasOr(b.rhs, al, ar, table);
        },
        .not => |x| crossAliasOr(x, al, ar, table),
        else => false,
    };
}
pub fn orUnionOnTable(self: *Engine, t: *Table, where: *sql.Expr) ?f64 {
    var tmp = std.heap.ArenaAllocator.init(self.gpa);
    defer tmp.deinit();
    const bound = sql.cloneExpr(tmp.allocator(), where) catch return null;
    engine_mod.bindExpr(bound, t.cols) catch return null;
    const ct = self.findColumnar(t.name);
    var n: usize = t.rows.items.len;
    if (n == 0) {
        if (ct) |c| n = c.nrows else return null;
    }
    if (n == 0) return null;
    var step: usize = @max(1, n / 20000);
    if (step > 1 and step % 2 == 0) step += 1;
    var i: usize = 0;
    var samp: u32 = 0;
    var hits: u32 = 0;
    if (t.rows.items.len > 0) {
        while (i < n) : (i += step) {
            samp += 1;
            if (engine_mod.evalPredRow(bound, t.rows.items[i])) hits += 1;
        }
    } else if (ct) |c| {
        while (i < n) : (i += step) {
            samp += 1;
            if (engine_mod.evalPredCtx(.{ .col = c }, bound, i)) hits += 1;
        }
    }
    if (samp == 0) return null;
    const frac = @as(f64, @floatFromInt(hits)) / @as(f64, @floatFromInt(samp));
    if (std.c.getenv("ZHDB_EXPLAIN") != null) std.debug.print("[stats] {s}: cross-alias or union hits={d}/{d} = {d:.4}\n", .{ t.name, hits, samp, frac });
    return frac;
}
pub fn selfJoinUnionPairs(self: *Engine, t: *Table, where: *sql.Expr, key_col: usize) ?f64 {
    const ct = self.findColumnar(t.name) orelse return null;
    if (key_col >= ct.cols.len or key_col >= ct.data.len) return null;
    const n = ct.nrows;
    if (n == 0) return null;
    var tmp = std.heap.ArenaAllocator.init(self.gpa);
    defer tmp.deinit();
    const bound = sql.cloneExpr(tmp.allocator(), where) catch return null;
    engine_mod.bindExpr(bound, t.cols) catch return null;
    const Agg = struct { f: u32 = 0, u: u32 = 0 };
    const cap: usize = 500_000;
    var pairs: f64 = 0;
    switch (ct.data[key_col]) {
        .ints, .ints8, .ints16, .ints32 => {
            var m = std.AutoHashMap(i64, Agg).init(self.gpa);
            defer m.deinit();
            var ri: usize = 0;
            while (ri < n) : (ri += 1) {
                if (ct.isDeleted(ri) or ct.isNull(key_col, ri)) continue;
                const gop = m.getOrPut(ct.data[key_col].intAt(ri)) catch return null;
                if (!gop.found_existing) {
                    if (m.count() > cap) return null;
                    gop.value_ptr.* = .{};
                }
                gop.value_ptr.f += 1;
                if (engine_mod.evalPredCtx(.{ .col = ct }, bound, ri)) gop.value_ptr.u += 1;
            }
            var it = m.valueIterator();
            while (it.next()) |a| pairs += @as(f64, @floatFromInt(a.u)) * @as(f64, @floatFromInt(a.f));
        },
        .floats => |v| {
            var m = std.AutoHashMap(i64, Agg).init(self.gpa);
            defer m.deinit();
            var ri: usize = 0;
            while (ri < n) : (ri += 1) {
                if (ct.isDeleted(ri) or ct.isNull(key_col, ri)) continue;
                const gop = m.getOrPut(engine_mod.f64Key(v[ri])) catch return null;
                if (!gop.found_existing) {
                    if (m.count() > cap) return null;
                    gop.value_ptr.* = .{};
                }
                gop.value_ptr.f += 1;
                if (engine_mod.evalPredCtx(.{ .col = ct }, bound, ri)) gop.value_ptr.u += 1;
            }
            var it = m.valueIterator();
            while (it.next()) |a| pairs += @as(f64, @floatFromInt(a.u)) * @as(f64, @floatFromInt(a.f));
        },
        .strs => |sd| {
            var m = std.StringHashMap(Agg).init(self.gpa);
            defer m.deinit();
            var ri: usize = 0;
            while (ri < n) : (ri += 1) {
                if (ct.isDeleted(ri) or ct.isNull(key_col, ri)) continue;
                const gop = m.getOrPut(sd.at(ri)) catch return null;
                if (!gop.found_existing) {
                    if (m.count() > cap) return null;
                    gop.value_ptr.* = .{};
                }
                gop.value_ptr.f += 1;
                if (engine_mod.evalPredCtx(.{ .col = ct }, bound, ri)) gop.value_ptr.u += 1;
            }
            var it = m.valueIterator();
            while (it.next()) |a| pairs += @as(f64, @floatFromInt(a.u)) * @as(f64, @floatFromInt(a.f));
        },
    }
    if (std.c.getenv("ZHDB_EXPLAIN") != null) std.debug.print("[stats] {s}: self-join cross-alias pairs={d:.0} (per-key)\n", .{ t.name, pairs });
    return pairs;
}
pub fn exprBelongsTo(e: *sql.Expr, table: []const u8, alias: ?[]const u8) bool {
    return switch (e.*) {
        .column => |n| blk: {
            if (std.mem.lastIndexOfScalar(u8, n, '.')) |dot| {
                const q = n[0..dot];
                break :blk std.ascii.eqlIgnoreCase(q, table) or (alias != null and std.ascii.eqlIgnoreCase(q, alias.?));
            }
            break :blk true;
        },
        .binary => |b| exprBelongsTo(b.lhs, table, alias) and exprBelongsTo(b.rhs, table, alias),
        .negate => |x| exprBelongsTo(x, table, alias),
        .not => |x| exprBelongsTo(x, table, alias),
        .is_null => |x| exprBelongsTo(x.operand, table, alias),
        .like => |x| exprBelongsTo(x.operand, table, alias) and exprBelongsTo(x.pattern, table, alias),
        .in_list => |x| blk: {
            if (!exprBelongsTo(x.operand, table, alias)) break :blk false;
            for (x.items) |it| if (!exprBelongsTo(it, table, alias)) break :blk false;
            break :blk true;
        },
        .between => |x| exprBelongsTo(x.operand, table, alias) and exprBelongsTo(x.low, table, alias) and exprBelongsTo(x.high, table, alias),
        .cast => |x| exprBelongsTo(x.operand, table, alias),
        .call => |c| blk: {
            for (c.args) |a| if (!exprBelongsTo(a, table, alias)) break :blk false;
            break :blk true;
        },
        else => true,
    };
}
pub fn collectInSubqueries(e: *sql.Expr, out: *std.ArrayList(*sql.Expr), alloc: std.mem.Allocator) void {
    switch (e.*) {
        .in_subquery => |x| {
            for (out.items) |p| {
                if (p == e) return;
            }
            out.append(alloc, e) catch return;
            collectInSubqueries(x.operand, out, alloc);
        },
        .binary => |b| {
            collectInSubqueries(b.lhs, out, alloc);
            collectInSubqueries(b.rhs, out, alloc);
        },
        .negate => |x| collectInSubqueries(x, out, alloc),
        .not => |x| collectInSubqueries(x, out, alloc),
        .is_null => |x| collectInSubqueries(x.operand, out, alloc),
        .like => |x| {
            collectInSubqueries(x.operand, out, alloc);
            collectInSubqueries(x.pattern, out, alloc);
        },
        .in_list => |x| {
            collectInSubqueries(x.operand, out, alloc);
            for (x.items) |it| collectInSubqueries(it, out, alloc);
        },
        .between => |x| {
            collectInSubqueries(x.operand, out, alloc);
            collectInSubqueries(x.low, out, alloc);
            collectInSubqueries(x.high, out, alloc);
        },
        .call => |c| for (c.args) |a| collectInSubqueries(a, out, alloc),
        .case_expr => |c| {
            for (c.whens) |w| {
                collectInSubqueries(w.cond, out, alloc);
                collectInSubqueries(w.then, out, alloc);
            }
            if (c.else_expr) |x| collectInSubqueries(x, out, alloc);
        },
        .cast => |x| collectInSubqueries(x.operand, out, alloc),
        else => {},
    }
}
pub fn destroyOrReqSubs(self: *Engine, r: *engine_mod.OrReq) void {
    if (r.pred_arena) |ar| {
        ar.deinit();
        self.gpa.destroy(ar);
        r.pred_arena = null;
    }
    for (r.subs.items) |*ss| {
        ss.set.deinit();
        if (ss.range_map) |m0| {
            m0.deinit();
            self.gpa.destroy(m0);
            ss.range_map = null;
        }
    }
    r.subs.deinit(self.gpa);
    if (r.sub_arena) |ar| {
        ar.deinit();
        self.gpa.destroy(ar);
        r.sub_arena = null;
    }
}
pub fn materializeRangeMap(
    self: *Engine,
    acc: *engine_mod.RangeAcc,
    key_arena: std.mem.Allocator,
) ?*std.StringHashMap(engine_mod.RangeBound) {
    const map = self.gpa.create(std.StringHashMap(engine_mod.RangeBound)) catch return null;
    map.* = std.StringHashMap(engine_mod.RangeBound).init(self.gpa);
    const no_keys = std.c.getenv("ZHDB_NO_IVL_KEYS") != null;
    var budget: usize = engine_mod.RANGE_KEY_BUDGET;
    var str_budget: usize = engine_mod.RANGE_STR_BUDGET;
    var stored: usize = 0;
    var stored_str: usize = 0;
    var it = acc.nums.iterator();
    while (it.next()) |e| {
        const vals = e.value_ptr.*;
        if (vals.items.len == 0) continue;
        var w: usize = 0;
        for (vals.items) |x| {
            if (std.math.isNan(x)) continue;
            vals.items[w] = x;
            w += 1;
        }
        if (w == 0) continue;
        std.mem.sort(f64, vals.items[0..w], {}, std.sort.asc(f64));
        var u: usize = 1;
        for (vals.items[1..w]) |x| {
            if (x != vals.items[u - 1]) {
                vals.items[u] = x;
                u += 1;
            }
        }
        var keys: []const f64 = &.{};
        if (!no_keys and u <= budget) {
            if (key_arena.dupe(f64, vals.items[0..u])) |ks| {
                keys = ks;
                budget -= u;
                stored += u;
            } else |_| {}
        } else if (!no_keys) {
            budget = 0;
        }
        const dup = key_arena.dupe(u8, e.key_ptr.*) catch continue;
        map.put(dup, .{
            .lo = vals.items[0],
            .hi = vals.items[u - 1],
            .keys = keys,
        }) catch {};
    }
    var it2 = acc.strs.iterator();
    while (it2.next()) |e| {
        const vals = e.value_ptr.*;
        if (vals.items.len == 0) continue;
        std.mem.sort([]const u8, vals.items, {}, struct {
            fn gt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.gt);
        var u: usize = 1;
        for (vals.items[1..]) |x| {
            if (!std.mem.eql(u8, x, vals.items[u - 1])) {
                vals.items[u] = x;
                u += 1;
            }
        }
        var bytes: usize = 0;
        for (vals.items[0..u]) |x| bytes += x.len;
        var skeys: []const []const u8 = &.{};
        if (!no_keys and bytes <= str_budget) {
            if (key_arena.alloc([]const u8, u)) |sl| {
                var ok_all = true;
                for (vals.items[0..u], 0..) |x, i| {
                    sl[i] = key_arena.dupe(u8, x) catch {
                        ok_all = false;
                        break;
                    };
                }
                if (ok_all) {
                    skeys = sl;
                    str_budget -= bytes;
                    stored_str += bytes;
                }
            } else |_| {}
        } else if (!no_keys) {
            str_budget = 0;
        }
        const dup = key_arena.dupe(u8, e.key_ptr.*) catch continue;
        map.put(dup, .{
            .is_str = true,
            .slo = key_arena.dupe(u8, vals.items[0]) catch &.{},
            .shi = key_arena.dupe(u8, vals.items[u - 1]) catch &.{},
            .skeys = skeys,
        }) catch {};
    }
    if (std.c.getenv("ZHDB_EXPLAIN") != null and (acc.nums.count() > 0 or acc.strs.count() > 0)) {
        std.debug.print("[stats] ivl keys values={d} stored={d}/{d} str_bytes={d}/{d}\n", .{
            acc.nums.count() + acc.strs.count(),
            stored,
            engine_mod.RANGE_KEY_BUDGET,
            stored_str,
            engine_mod.RANGE_STR_BUDGET,
        });
    }
    return map;
}
pub fn buildRangeOrSubSet(
    self: *Engine,
    t: *Table,
    ss: *engine_mod.OrSubSet,
    x: anytype,
    ta: std.mem.Allocator,
    key_arena: std.mem.Allocator,
    inner_key: *sql.Expr,
    outer_key: *sql.Expr,
    op: sql.BinOp,
    preds: []*sql.Expr,
) bool {
    const sub = x.sub;
    if (sub.items.len != 1) return false;
    var sub2 = sub.*;
    sub2.items = ta.alloc(sql.SelectItem, 2) catch return false;
    sub2.items[0] = .{ .expr = sub.items[0].expr, .alias = null };
    sub2.items[1] = .{ .expr = inner_key, .alias = null };
    sub2.where = engine_mod.andAll(ta, preds) catch return false;
    sub2.order_by = &.{};
    sub2.limit = null;
    sub2.offset = null;
    sub2.distinct = false;
    const res = self.execSelect(ta, &sub2, false) catch return false;
    if (res.columns.len < 2) return false;
    if (ss.range_map) |old_map| {
        old_map.deinit();
        self.gpa.destroy(old_map);
    }
    var acc = engine_mod.RangeAcc.init(ta);
    defer acc.deinit(ta);
    for (res.rows) |row| {
        if (row[0] == .null) {
            ss.has_null = true;
            continue;
        }
        if (row[1] == .null) continue;
        var key = std.ArrayList(u8).empty;
        defer key.deinit(ta);
        const ok = engine_mod.appendKeyPart(&key, row[0], ta) catch false;
        if (!ok) continue;
        switch (row[1]) {
            .int => |i| acc.addNum(ta, key.items, @floatFromInt(i)),
            .uint => |i| acc.addNum(ta, key.items, @floatFromInt(i)),
            .float => |f| if (!std.math.isNan(f)) acc.addNum(ta, key.items, f),
            .boolean => |b| acc.addNum(ta, key.items, @floatFromInt(@intFromBool(b))),
            .text => |tv2| acc.addStr(ta, key.items, tv2),
            .null => {},
        }
    }
    const map = self.materializeRangeMap(&acc, key_arena) orelse return false;
    const kc = sql.cloneExprDeep(key_arena, outer_key) catch {
        map.deinit();
        self.gpa.destroy(map);
        return false;
    };
    engine_mod.bindExpr(kc, t.cols) catch {
        map.deinit();
        self.gpa.destroy(map);
        return false;
    };
    ss.range_map = map;
    ss.range_keys[0] = kc;
    ss.range_ops[0] = op;
    ss.range_n = 1;
    ss.set.clearRetainingCapacity();
    ss.keys = &.{};
    return true;
}
pub fn buildOrSubSet(
    self: *Engine,
    t: *Table,
    ss: *engine_mod.OrSubSet,
    key_arena: std.mem.Allocator,
    persist: std.mem.Allocator,
) bool {
    const x = switch (ss.node.*) {
        .in_subquery => |q| q,
        else => return false,
    };
    ss.set.clearRetainingCapacity();
    ss.has_null = false;
    ss.keys = &.{};
    if (ss.range_map) |m0| {
        m0.deinit();
        self.gpa.destroy(m0);
        ss.range_map = null;
    }
    ss.range_keys = @splat(null);
    ss.range_n = 0;
    var tmp = std.heap.ArenaAllocator.init(self.gpa);
    defer tmp.deinit();
    const ta = tmp.allocator();
    if (engine_mod.checkSubqueryScope(x.sub)) |_| {
        const res = self.execSelect(ta, x.sub, false) catch return false;
        if (res.columns.len == 0) return false;
        for (res.rows) |row| {
            if (row[0] == .null) {
                ss.has_null = true;
                continue;
            }
            var key = std.ArrayList(u8).empty;
            defer key.deinit(ta);
            const ok = engine_mod.appendKeyPart(&key, row[0], ta) catch false;
            if (!ok) continue;
            const dup = key_arena.dupe(u8, key.items) catch continue;
            ss.set.put(dup, {}) catch {};
        }
        return true;
    } else |_| {}
    const sub = x.sub;
    if (sub.join != null or sub.group_by.len != 0 or sub.having != null or sub.union_all != null) return false;
    const allowed = engine_mod.scopeNames(ta, sub) catch return false;
    if (sub.items.len != 1 or engine_mod.refsOuter(sub.items[0].expr, allowed)) return false;
    var outer_keys = std.ArrayList(*sql.Expr).empty;
    var inner_items = std.ArrayList(*sql.Expr).empty;
    var preds = std.ArrayList(*sql.Expr).empty;
    outer_keys.append(ta, x.operand) catch return false;
    inner_items.append(ta, sub.items[0].expr) catch return false;
    var range_cs: [2]?engine_mod.RangeCorr = @splat(null);
    var range_n: u8 = 0;
    if (sub.where) |w| {
        const ok = engine_mod.splitCorrelated(ta, w, allowed, &outer_keys, &inner_items, &preds, &range_cs, &range_n) catch false;
        if (!ok) {
            var inner_r: ?*sql.Expr = null;
            var outer_r: ?*sql.Expr = null;
            var rop: ?sql.BinOp = null;
            var rpreds = std.ArrayList(*sql.Expr).empty;
            const ok2 = engine_mod.splitRangeCorrelated(ta, w, allowed, &inner_r, &outer_r, &rop, &rpreds) catch false;
            if (ok2 and inner_r != null and outer_r != null and rop != null) return self.buildRangeOrSubSet(t, ss, x, ta, key_arena, inner_r.?, outer_r.?, rop.?, rpreds.items);
            return false;
        }
    }
    if (outer_keys.items.len == 0) return false;
    if (range_n == 2) {
        const a = range_cs[0].?.inner;
        const b = range_cs[1].?.inner;
        if (engine_mod.exprHash(a) != engine_mod.exprHash(b)) return false;
    }
    const nkeys = inner_items.items.len;
    const nproj = nkeys + (if (range_n > 0) @as(usize, 1) else 0);
    var sub2 = sub.*;
    sub2.items = ta.alloc(sql.SelectItem, nproj) catch return false;
    for (inner_items.items, 0..) |it, i| sub2.items[i] = .{ .expr = it, .alias = null };
    if (range_n > 0) sub2.items[nkeys] = .{ .expr = range_cs[0].?.inner, .alias = null };
    sub2.where = engine_mod.andAll(ta, preds.items) catch return false;
    sub2.order_by = &.{};
    sub2.limit = null;
    sub2.offset = null;
    sub2.distinct = false;
    const res = self.execSelect(ta, &sub2, false) catch return false;
    if (res.columns.len < nproj) return false;
    if (range_n > 0) {
        var acc = engine_mod.RangeAcc.init(ta);
        defer acc.deinit(ta);
        for (res.rows) |row| {
            var any_null = false;
            for (row) |v| {
                if (v == .null) any_null = true;
            }
            if (any_null) {
                ss.has_null = true;
                continue;
            }
            var key = std.ArrayList(u8).empty;
            defer key.deinit(ta);
            var key_ok = true;
            for (row[0..nkeys], 0..) |v, i| {
                if (i > 0) key.append(ta, 0x1f) catch {
                    key_ok = false;
                    break;
                };
                const okk = engine_mod.appendKeyPart(&key, v, ta) catch false;
                if (!okk) {
                    key_ok = false;
                    break;
                }
            }
            if (!key_ok) continue;
            switch (row[nkeys]) {
                .int => |i| acc.addNum(ta, key.items, @floatFromInt(i)),
                .uint => |i| acc.addNum(ta, key.items, @floatFromInt(i)),
                .float => |f| if (!std.math.isNan(f)) acc.addNum(ta, key.items, f),
                .boolean => |b| acc.addNum(ta, key.items, @floatFromInt(@intFromBool(b))),
                .text => |tv2| acc.addStr(ta, key.items, tv2),
                .null => {},
            }
        }
        const map = self.materializeRangeMap(&acc, key_arena) orelse return false;
        var ok_all = true;
        var i: usize = 0;
        while (i < range_n) : (i += 1) {
            const rc = range_cs[i].?;
            const rkc = sql.cloneExprDeep(key_arena, rc.outer) catch {
                ok_all = false;
                break;
            };
            engine_mod.bindExpr(rkc, t.cols) catch {
                ok_all = false;
                break;
            };
            ss.range_keys[i] = rkc;
            ss.range_ops[i] = rc.op;
        }
        if (!ok_all) {
            map.deinit();
            self.gpa.destroy(map);
            return false;
        }
        ss.range_n = range_n;
        ss.range_map = map;
    } else {
        for (res.rows) |row| {
            var any_null = false;
            for (row) |v| {
                if (v == .null) any_null = true;
            }
            if (any_null) {
                ss.has_null = true;
                continue;
            }
            var key = std.ArrayList(u8).empty;
            defer key.deinit(ta);
            for (row, 0..) |v, i| {
                if (i > 0) key.append(ta, 0x1f) catch return false;
                const ok = engine_mod.appendKeyPart(&key, v, ta) catch false;
                if (!ok) {
                    any_null = true;
                    break;
                }
            }
            if (any_null) continue;
            const dup = key_arena.dupe(u8, key.items) catch continue;
            ss.set.put(dup, {}) catch {};
        }
    }
    const keys = key_arena.alloc(*sql.Expr, outer_keys.items.len) catch return false;
    for (outer_keys.items, 0..) |k, i| {
        const kc = sql.cloneExprDeep(key_arena, k) catch return false;
        engine_mod.bindExpr(kc, t.cols) catch return false;
        keys[i] = kc;
    }
    ss.keys = keys;
    _ = persist;
    return true;
}
pub fn refreshOrReq(self: *Engine, t: *Table, r: *engine_mod.OrReq) void {
    r.done = false;
    r.sampled = 0;
    r.a_cnt = 0;
    r.b_cnt = 0;
    r.both = 0;
    if (r.subs.items.len > 0) {
        if (r.sub_arena) |ar| {
            _ = ar.reset(.retain_capacity);
            const ka = ar.allocator();
            for (r.subs.items) |*ss| {
                _ = self.buildOrSubSet(t, ss, ka, ka);
            }
        }
    }
    r.ver = self.orReqVers(r);
    {
        const nb = self.orReqBytes(r);
        t.or_bytes = t.or_bytes -| r.bytes;
        t.or_bytes += nb;
        r.bytes = nb;
    }
    if (std.c.getenv("ZHDB_EXPLAIN") != null) {
        std.debug.print("[stats] {s}: or pair refreshed tables={d} sets={d} bytes={d}\n", .{
            t.name,
            r.tables.len,
            r.subs.items.len,
            r.bytes,
        });
    }
    self.measureOrReq(t, r);
}
pub fn measureOrReq(self: *Engine, t: *Table, r: *engine_mod.OrReq) void {
    if (r.done) return;
    const prev_subq = engine_mod.or_subq;
    defer engine_mod.or_subq = prev_subq;
    var matches = std.ArrayList(engine_mod.OrSubq).empty;
    defer matches.deinit(self.gpa);
    for (r.subs.items) |*ss| {
        matches.append(self.gpa, .{
            .expr = ss.node,
            .set = &ss.set,
            .has_null = ss.has_null,
            .keys = ss.keys,
            .range_map = ss.range_map,
            .range_keys = ss.range_keys,
            .range_ops = ss.range_ops,
            .range_n = ss.range_n,
        }) catch {};
    }
    if (matches.items.len > 0) engine_mod.or_subq = matches.items;
    const ct = self.findColumnar(t.name);
    var n: usize = t.rows.items.len;
    if (n == 0) {
        if (ct) |c| n = c.nrows else return;
    }
    if (n == 0) return;
    var step: usize = @max(1, n / 20000);
    if (step > 1 and step % 2 == 0) step += 1;
    var i: usize = 0;
    var samp: u32 = 0;
    var ac: u32 = 0;
    var bc: u32 = 0;
    var bo: u32 = 0;
    if (t.rows.items.len > 0) {
        while (i < n) : (i += step) {
            const row = t.rows.items[i];
            const av = engine_mod.evalPredRow(r.a, row);
            const bv = engine_mod.evalPredRow(r.b, row);
            samp += 1;
            if (av) {
                ac += 1;
                if (bv) bo += 1;
            }
            if (bv) bc += 1;
        }
    } else if (ct) |c| {
        while (i < n) : (i += step) {
            const av = engine_mod.evalPredCtx(.{ .col = c }, r.a, i);
            const bv = engine_mod.evalPredCtx(.{ .col = c }, r.b, i);
            samp += 1;
            if (av) {
                ac += 1;
                if (bv) bo += 1;
            }
            if (bv) bc += 1;
        }
    }
    r.a_cnt = ac;
    r.b_cnt = bc;
    r.both = bo;
    r.sampled = samp;
    r.done = samp > 0;
    if (std.c.getenv("ZHDB_EXPLAIN") != null and samp > 0) {
        std.debug.print("[stats] {s}: lazy or pair a={d} b={d} both={d} sampled={d} (columnar={})\n", .{
            t.name,
            ac,
            bc,
            bo,
            samp,
            t.rows.items.len == 0,
        });
    }
}
pub fn bumpTableVer(self: *Engine, name: []const u8) void {
    const gop = self.table_ver.getOrPut(name) catch return;
    if (!gop.found_existing) {
        gop.key_ptr.* = self.gpa.dupe(u8, name) catch {
            _ = self.table_ver.remove(name);
            return;
        };
        gop.value_ptr.* = 1;
    } else {
        gop.value_ptr.* +%= 1;
    }
}
pub fn orReqVers(self: *Engine, r: *const engine_mod.OrReq) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (r.tables) |n| {
        h = engine_mod.mixStr(h, n);
        h = engine_mod.mixHash(h, self.table_ver.get(n) orelse 0);
    }
    return h;
}
pub fn orMemBudget(self: *Engine) usize {
    _ = self;
    if (std.c.getenv("ZHDB_OR_MEM")) |v| {
        return std.fmt.parseInt(usize, std.mem.span(v), 10) catch engine_mod.OR_MEM_BUDGET;
    }
    return engine_mod.OR_MEM_BUDGET;
}
pub fn nextOrStamp(self: *Engine) u64 {
    self.or_tick +%= 1;
    return self.or_tick;
}
pub fn orReqBytes(self: *Engine, r: *const engine_mod.OrReq) usize {
    _ = self;
    var n: usize = 128 + engine_mod.exprBytesOf(r.a) + engine_mod.exprBytesOf(r.b);
    for (r.subs.items) |ss| {
        n += 96;
        var it = ss.set.keyIterator();
        while (it.next()) |k| n += k.len + 24;
        if (ss.range_map) |m0| {
            n += m0.count() * 96;
            var mit = m0.iterator();
            while (mit.next()) |e| {
                n += e.value_ptr.keys.len * 8;
                n += e.value_ptr.skeys.len * 16;
                for (e.value_ptr.skeys) |sk| n += sk.len;
            }
        }
    }
    return n;
}
pub fn evictOrReq(self: *Engine, t: *Table, need: usize) void {
    const budget = self.orMemBudget();
    var evicted: usize = 0;
    while (t.or_req.items.len > 0 and t.or_bytes + need > budget) {
        var bi: usize = 0;
        var bs: u64 = std.math.maxInt(u64);
        for (t.or_req.items, 0..) |r, i| {
            if (r.stamp < bs) {
                bs = r.stamp;
                bi = i;
            }
        }
        var ev = t.or_req.swapRemove(bi);
        t.or_bytes -= @min(t.or_bytes, ev.bytes);
        self.destroyOrReqSubs(&ev);
        evicted += 1;
    }
    if (std.c.getenv("ZHDB_EXPLAIN") != null and evicted > 0) {
        std.debug.print("[stats] {s}: or cache evicted={d} resident={d} bytes={d} budget={d}\n", .{
            t.name,
            evicted,
            t.or_req.items.len,
            t.or_bytes,
            budget,
        });
    }
}
pub fn orJointFrac(self: *Engine, t: *Table, lhs: *sql.Expr, rhs: *sql.Expr) ?f64 {
    if (std.c.getenv("ZHDB_NO_OR_STATS") != null) return null;
    if (!orExprSupported(lhs) or !orExprSupported(rhs)) return null;
    const ha = engine_mod.exprHash(lhs);
    const hb = engine_mod.exprHash(rhs);
    for (t.or_req.items) |*r| {
        if (!((r.ha == ha and r.hb == hb) or (r.ha == hb and r.hb == ha))) continue;
        r.stamp = self.nextOrStamp();
        if (self.orReqVers(r) != r.ver) self.refreshOrReq(t, r);
        if (!r.done) self.measureOrReq(t, r);
        if (!r.done or r.sampled == 0) return null;
        const smp: f64 = @floatFromInt(r.sampled);
        const a: f64 = @floatFromInt(r.a_cnt);
        const b: f64 = @floatFromInt(r.b_cnt);
        const both: f64 = @floatFromInt(r.both);
        return (a + b - both) / smp;
    }
    const pred_arena = self.gpa.create(std.heap.ArenaAllocator) catch return null;
    pred_arena.* = std.heap.ArenaAllocator.init(self.gpa);
    const arena = pred_arena.allocator();
    const ra = sql.cloneExpr(arena, lhs) catch {
        pred_arena.deinit();
        self.gpa.destroy(pred_arena);
        return null;
    };
    dupeStringLits(arena, ra);
    engine_mod.bindExpr(ra, t.cols) catch {
        pred_arena.deinit();
        self.gpa.destroy(pred_arena);
        return null;
    };
    const rb = sql.cloneExpr(arena, rhs) catch {
        pred_arena.deinit();
        self.gpa.destroy(pred_arena);
        return null;
    };
    dupeStringLits(arena, rb);
    engine_mod.bindExpr(rb, t.cols) catch {
        pred_arena.deinit();
        self.gpa.destroy(pred_arena);
        return null;
    };
    var req = engine_mod.OrReq{ .a = ra, .b = rb, .ha = ha, .hb = hb, .pred_arena = pred_arena };
    var nodes = std.ArrayList(*sql.Expr).empty;
    defer nodes.deinit(self.gpa);
    collectInSubqueries(ra, &nodes, self.gpa);
    collectInSubqueries(rb, &nodes, self.gpa);
    const key_arena = self.gpa.create(std.heap.ArenaAllocator) catch return null;
    key_arena.* = std.heap.ArenaAllocator.init(self.gpa);
    req.sub_arena = key_arena;
    var tbl_names = std.ArrayList([]const u8).empty;
    defer tbl_names.deinit(self.gpa);
    tbl_names.append(self.gpa, t.name) catch {};
    for (nodes.items) |se| {
        switch (se.*) {
            .in_subquery => |*x| {
                const deep = sql.cloneSelectDeep(arena, x.sub) catch {
                    self.destroyOrReqSubs(&req);
                    return null;
                };
                x.sub = deep;
                engine_mod.collectSelectTables(deep, &tbl_names, self.gpa);
            },
            else => continue,
        }
        var ss = engine_mod.OrSubSet{
            .node = se,
            .set = std.StringHashMap(void).init(self.gpa),
            .has_null = false,
        };
        if (!self.buildOrSubSet(t, &ss, key_arena.allocator(), arena)) {
            ss.set.deinit();
            self.destroyOrReqSubs(&req);
            return null;
        }
        req.subs.append(self.gpa, ss) catch {
            ss.set.deinit();
            self.destroyOrReqSubs(&req);
            return null;
        };
    }
    {
        const names = arena.alloc([]const u8, tbl_names.items.len) catch {
            self.destroyOrReqSubs(&req);
            return null;
        };
        @memcpy(names, tbl_names.items);
        req.tables = names;
        req.ver = self.orReqVers(&req);
    }
    req.bytes = self.orReqBytes(&req);
    req.stamp = self.nextOrStamp();
    self.evictOrReq(t, req.bytes);
    t.or_req.append(self.gpa, req) catch {
        self.destroyOrReqSubs(&req);
        return null;
    };
    t.or_bytes += req.bytes;
    if (std.c.getenv("ZHDB_EXPLAIN") != null) {
        std.debug.print("[stats] or request recorded (resident={d} bytes={d} budget={d})\n", .{
            t.or_req.items.len,
            t.or_bytes,
            self.orMemBudget(),
        });
    }
    const back = &t.or_req.items[t.or_req.items.len - 1];
    self.measureOrReq(t, back);
    if (back.done and back.sampled > 0) {
        const smp: f64 = @floatFromInt(back.sampled);
        const a: f64 = @floatFromInt(back.a_cnt);
        const b: f64 = @floatFromInt(back.b_cnt);
        const both: f64 = @floatFromInt(back.both);
        return (a + b - both) / smp;
    }
    return null;
}
pub fn whereSelectivity(self: *Engine, table: []const u8, where: ?*sql.Expr) f64 {
    return self.whereSelectivityAlias(table, where, null);
}
pub fn whereSelectivityAlias(self: *Engine, table: []const u8, where: ?*sql.Expr, alias: ?[]const u8) f64 {
    const e = where orelse return 1.0;
    const t = self.find(table) orelse return 1.0;
    switch (e.*) {
        .like => |l| {
            if (l.pattern.* == .string) {
                if (self.tableColOfAlias(table, l.operand, alias)) |ci| {
                    if (ci < t.stats.len) {
                        const sel = statLikeSel(t.stats[ci], l.pattern.string);
                        if (std.c.getenv("ZHDB_EXPLAIN") != null) std.debug.print("[plan] like col={d} pat={s} sel={d:.3} mcv={d} hist={d}\n", .{ ci, l.pattern.string, sel, t.stats[ci].mcv_str.len, t.stats[ci].hist_str.len });
                        return if (l.negated) @max(1.0 - sel, 1e-6) else sel;
                    }
                }
            }
            return 1.0;
        },
        .in_list => |l| {
            const ci = self.tableColOfAlias(table, l.operand, alias) orelse return 1.0;
            _ = self.ensureColStatQuick(t, ci);
            if (ci >= t.stats.len) return 1.0;
            const st = t.stats[ci];
            var sel: f64 = 0;
            for (l.items) |it| {
                switch (it.*) {
                    .int => |v| sel += statEqSel(st, v),
                    .string => |v| sel += statStrEqSel(st, v),
                    else => {},
                }
            }
            sel = std.math.clamp(sel, 0.0, 1.0);
            return if (l.negated) @max(1.0 - sel, 1e-6) else sel;
        },
        .between => |bt| {
            const ci = self.tableColOfAlias(table, bt.operand, alias) orelse return 1.0;
            _ = self.ensureColStatQuick(t, ci);
            if (ci >= t.stats.len) return 1.0;
            const st = t.stats[ci];
            var sel: f64 = 0.3;
            if (bt.low.* == .int and bt.high.* == .int and st.hist.len >= 2) {
                const lo = bt.low.int;
                const hi = bt.high.int;
                sel = @max(statLtFrac(st, hi + 1) - statLtFrac(st, lo), 0.0);
            } else if (bt.low.* == .string and bt.high.* == .string and st.hist_str.len >= 2) {
                const lo = statStrLtFrac(st, bt.low.string);
                const hi = statStrLtFrac(st, bt.high.string) + statStrEqSel(st, bt.high.string);
                sel = @max(hi - lo, 0.0);
            }
            sel = std.math.clamp(sel, 0.0, 1.0);
            return if (bt.negated) @max(1.0 - sel, 1e-6) else sel;
        },
        .binary => |b| {
            if (b.op == .or_op) {
                const a_here = exprBelongsTo(b.lhs, table, alias);
                const b_here = exprBelongsTo(b.rhs, table, alias);
                if (!a_here and !b_here) return 1.0;
                if (!b_here) return self.whereSelectivityAlias(table, b.lhs, alias);
                if (!a_here) return self.whereSelectivityAlias(table, b.rhs, alias);
                if (self.orJointFrac(t, b.lhs, b.rhs)) |union_frac| {
                    return std.math.clamp(union_frac, 0.0, 1.0);
                }
                const sa = self.whereSelectivityAlias(table, b.lhs, alias);
                const sb = self.whereSelectivityAlias(table, b.rhs, alias);
                return std.math.clamp(sa + sb - sa * sb, 0.0, 1.0);
            }
            if (b.op == .and_op) return self.whereSelectivityAlias(table, b.lhs, alias) * self.whereSelectivityAlias(table, b.rhs, alias);
            const col = self.tableColOfAlias(table, b.lhs, alias) orelse self.tableColOfAlias(table, b.rhs, alias) orelse return 1.0;
            _ = self.ensureColStatQuick(t, col);
            const has_stats = col < t.stats.len and t.stats[col].ndv > 0;
            const ndv: f64 = if (has_stats) @floatFromInt(t.stats[col].ndv) else @floatFromInt(@max(t.rows.items.len / 100, 1));
            const slit: ?[]const u8 = blk: {
                if (b.rhs.* == .string and self.tableColOfAlias(table, b.lhs, alias) != null) break :blk b.rhs.string;
                if (b.lhs.* == .string and self.tableColOfAlias(table, b.rhs, alias) != null) break :blk b.lhs.string;
                break :blk null;
            };
            if (has_stats and slit != null) {
                const sst = t.stats[col];
                const col_left_s = self.tableColOfAlias(table, b.lhs, alias) != null;
                if (sst.dict.len > 0 and !sst.dict_sampled) {
                    const pred = Engine.KeyPred{ .op = if (col_left_s) b.op else flipCmp(b.op), .lit = .{ .text = slit.? } };
                    var pass: f64 = 0;
                    var tot: f64 = 0;
                    for (sst.dict) |de| {
                        const c = @as(f64, @floatFromInt(de.count));
                        tot += c;
                        if (predPassStr(pred, de.s)) pass += c;
                    }
                    if (tot > 0) return std.math.clamp(pass / tot, 1e-6, 1.0);
                }
                if (sst.dict.len > 0) {
                    const pred = Engine.KeyPred{ .op = if (col_left_s) b.op else flipCmp(b.op), .lit = .{ .text = slit.? } };
                    const fs = self.filterSelFor(t, col, pred);
                    return std.math.clamp(fs.sel, 1e-6, 1.0);
                }
                if (b.op == .eq) return statStrEqSel(sst, slit.?);
                var sop = b.op;
                if (!col_left_s) sop = switch (sop) {
                    .lt => .gt,
                    .le => .ge,
                    .gt => .lt,
                    .ge => .le,
                    else => sop,
                };
                const s = slit.?;
                const lt = statStrLtFrac(sst, s);
                const eqf = statStrEqSel(sst, s);
                const frac: f64 = switch (sop) {
                    .lt => lt,
                    .le => @min(lt + eqf, 1.0),
                    .gt => @max(1.0 - (lt + eqf), 0.0),
                    .ge => @max(1.0 - lt, 0.0),
                    .neq => 1.0 - eqf,
                    else => 0.3,
                };
                return std.math.clamp(frac, 1e-6, 1.0);
            }
            const col_is_float = col < t.cols.len and t.cols[col].ty == .float;
            const litKey = struct {
                fn get(eng: *Engine, tb: []const u8, al: ?[]const u8, x: *sql.Expr, isf: bool) ?i64 {
                    _ = eng;
                    _ = tb;
                    _ = al;
                    return switch (x.*) {
                        .int => |v| if (isf) engine_mod.f64Key(@floatFromInt(v)) else v,
                        .float => |v| if (isf) engine_mod.f64Key(v) else null,
                        .negate => |nx| switch (nx.*) {
                            .int => |v| if (isf) engine_mod.f64Key(@floatFromInt(-v)) else -v,
                            .float => |v| if (isf) engine_mod.f64Key(-v) else null,
                            else => null,
                        },
                        else => null,
                    };
                }
            }.get;
            if (b.op == .eq) {
                const lit0: ?i64 = blk: {
                    if (self.tableColOfAlias(table, b.lhs, alias) != null) {
                        if (litKey(self, table, alias, b.rhs, col_is_float)) |k| break :blk k;
                    }
                    if (self.tableColOfAlias(table, b.rhs, alias) != null) {
                        if (litKey(self, table, alias, b.lhs, col_is_float)) |k| break :blk k;
                    }
                    break :blk null;
                };
                if (has_stats and lit0 != null) return statEqSel(t.stats[col], lit0.?);
                return if (ndv > 0) 1.0 / ndv else 0.3;
            }
            if (has_stats) {
                const st = t.stats[col];
                const col_left = self.tableColOfAlias(table, b.lhs, alias) != null;
                const lit: ?i64 = blk: {
                    const x = if (col_left) b.rhs else b.lhs;
                    switch (x.*) {
                        .int => |v| break :blk if (col_is_float) engine_mod.f64Key(@floatFromInt(v)) else v,
                        .float => |v| if (col_is_float) break :blk engine_mod.f64Key(v),
                        .negate => |nx| switch (nx.*) {
                            .int => |v| break :blk if (col_is_float) engine_mod.f64Key(@floatFromInt(-v)) else -v,
                            .float => |v| if (col_is_float) break :blk engine_mod.f64Key(-v),
                            else => {},
                        },
                        else => {},
                    }
                    break :blk null;
                };
                if (lit) |k| {
                    const lo: f64 = @floatFromInt(st.min);
                    const hi: f64 = @floatFromInt(st.max);
                    const rng: f64 = @max(hi - lo + 1.0, 1.0);
                    const kf: f64 = @floatFromInt(k);
                    var op = b.op;
                    if (!col_left) op = switch (op) {
                        .lt => .gt,
                        .le => .ge,
                        .gt => .lt,
                        .ge => .le,
                        else => op,
                    };
                    const stx = t.stats[col];
                    const hist_ok = stx.hist.len >= 2;
                    const eq_k = statEqSel(stx, k);
                    if (col_is_float) {
                        const vmin = engine_mod.f64FromKey(stx.min);
                        const vmax = engine_mod.f64FromKey(stx.max);
                        const rngv = @max(vmax - vmin, 1e-12);
                        const kv = engine_mod.f64FromKey(k);
                        const lt_f = std.math.clamp((kv - vmin) / rngv, 0.0, 1.0);
                        const frac_f: f64 = switch (op) {
                            .lt => lt_f,
                            .le => @min(lt_f + eq_k, 1.0),
                            .gt => @max(1.0 - lt_f - eq_k, 0.0),
                            .ge => @max(1.0 - lt_f, 0.0),
                            .neq => 1.0 - eq_k,
                            else => 0.3,
                        };
                        return std.math.clamp(frac_f, 0.0, 1.0);
                    }
                    const lt_k = if (hist_ok) statLtFrac(stx, k) else (kf - lo) / rng;
                    const frac: f64 = switch (op) {
                        .lt => lt_k,
                        .le => if (col_is_float) @min(lt_k + eq_k, 1.0) else if (hist_ok) statLtFrac(stx, k + 1) else (kf - lo + 1.0) / rng,
                        .gt => if (col_is_float) @max(1.0 - lt_k - eq_k, 0.0) else if (hist_ok) 1.0 - statLtFrac(stx, k + 1) else (hi - kf) / rng,
                        .ge => if (col_is_float) @max(1.0 - lt_k, 0.0) else if (hist_ok) 1.0 - statLtFrac(stx, k) else (hi - kf + 1.0) / rng,
                        .neq => 1.0 - eq_k,
                        else => 0.3,
                    };
                    return std.math.clamp(frac, 0.0, 1.0);
                }
            }
            return 0.3;
        },
        else => return 1.0,
    }
}
pub fn filteredKeyNdv(self: *Engine, table: []const u8, k: usize, f: usize) usize {
    const t = self.find(table) orelse return 0;
    const base: usize = if (k < t.stats.len and t.stats[k].ndv > 0) t.stats[k].ndv else 0;
    var nf: usize = 0;
    if (f < t.stats.len and t.stats[f].ndv > 0) nf = t.stats[f].ndv;
    if (nf == 0) {
        if (self.findColumnar(table)) |ct| {
            if (f < ct.enc.len and ct.enc[f] != null) nf = ct.enc[f].?.first.len;
        }
    }
    var pair: usize = 0;
    if (self.findColumnar(table)) |ct| pair = ct.requestPairNdv(self.gpa, k, f);
    const filtered: usize = if (pair > 0 and nf > 0) @max(pair / nf, 1) else 0;
    if (std.c.getenv("ZHDB_EXPLAIN") != null) {
        std.debug.print("[plan] join ndv {s}: key=c{d} filter=c{d} base={d} pair={d} ndv_f={d} -> {d}\n", .{
            table,
            k,
            f,
            base,
            pair,
            nf,
            if (filtered > 0) filtered else base,
        });
    }
    return if (filtered > 0) filtered else base;
}
pub fn predBoundsStr(st: engine_mod.ColStat, p: ?Engine.KeyPred, out: *[2][]const u8) void {
    out[0] = st.min_str;
    out[1] = st.max_str;
    if (p) |q| {
        if (q.lit == .text) {
            const v = q.lit.text;
            switch (q.op) {
                .eq => {
                    out[0] = v;
                    out[1] = v;
                },
                .ge, .gt => {
                    if (std.mem.order(u8, v, out[0]) == .gt) out[0] = v;
                },
                .le, .lt => {
                    if (std.mem.order(u8, v, out[1]) == .lt) out[1] = v;
                },
                else => {},
            }
        }
    }
}
pub fn flipCmp(op: sql.BinOp) sql.BinOp {
    return switch (op) {
        .lt => .gt,
        .le => .ge,
        .gt => .lt,
        .ge => .le,
        else => op,
    };
}
pub fn keyPredAlias(self: *Engine, where: ?*sql.Expr, table: []const u8, key: usize, alias: ?[]const u8) ?Engine.KeyPred {
    const e = where orelse return null;
    switch (e.*) {
        .binary => |b| {
            if (b.op == .and_op) return self.keyPredAlias(b.lhs, table, key, alias) orelse self.keyPredAlias(b.rhs, table, key, alias);
            const col_is_float = if (self.find(table)) |t|
                (key < t.cols.len and t.cols[key].ty == .float)
            else
                false;
            var lit: ?Value = null;
            var col_left = false;
            if (self.tableColOfAlias(table, b.lhs, alias)) |ci| {
                if (ci == key) {
                    switch (b.rhs.*) {
                        .int => |x| lit = .{ .int = if (col_is_float) engine_mod.f64Key(@floatFromInt(x)) else x },
                        .float => |x| {
                            if (col_is_float) lit = .{ .int = engine_mod.f64Key(x) };
                        },
                        .string => |x| lit = .{ .text = x },
                        else => {},
                    }
                    col_left = true;
                }
            }
            if (lit == null) {
                if (self.tableColOfAlias(table, b.rhs, alias)) |ci| {
                    if (ci == key) {
                        switch (b.lhs.*) {
                            .int => |x| lit = .{ .int = if (col_is_float) engine_mod.f64Key(@floatFromInt(x)) else x },
                            .float => |x| {
                                if (col_is_float) lit = .{ .int = engine_mod.f64Key(x) };
                            },
                            .string => |x| lit = .{ .text = x },
                            else => {},
                        }
                    }
                }
            }
            const v = lit orelse return null;
            return .{ .op = if (col_left) b.op else flipCmp(b.op), .lit = v };
        },
        else => return null,
    }
}
pub fn predSelInt(st: engine_mod.ColStat, p: Engine.KeyPred) f64 {
    const v = switch (p.lit) {
        .int => |x| x,
        else => return 1.0,
    };
    return switch (p.op) {
        .eq => statEqSel(st, v),
        .neq => @max(1.0 - statEqSel(st, v), 1e-6),
        .lt => statLtFrac(st, v),
        .le => statLtFrac(st, v + 1),
        .gt => @max(1.0 - statLtFrac(st, v + 1), 1e-6),
        .ge => @max(1.0 - statLtFrac(st, v), 1e-6),
        else => 1.0,
    };
}
pub fn predPassInt(p: ?Engine.KeyPred, x: i64) bool {
    const q = p orelse return true;
    const v = switch (q.lit) {
        .int => |y| y,
        else => return true,
    };
    return switch (q.op) {
        .eq => x == v,
        .neq => x != v,
        .lt => x < v,
        .le => x <= v,
        .gt => x > v,
        .ge => x >= v,
        else => true,
    };
}
pub fn predSelStr(st: engine_mod.ColStat, p: Engine.KeyPred) f64 {
    const v = switch (p.lit) {
        .text => |x| x,
        else => return 1.0,
    };
    const lt = statStrLtFrac(st, v);
    const eq = statStrEqSel(st, v);
    return switch (p.op) {
        .eq => eq,
        .neq => @max(1.0 - eq, 1e-6),
        .lt => lt,
        .le => @min(lt + eq, 1.0),
        .gt => @max(1.0 - lt - eq, 1e-6),
        .ge => @max(1.0 - lt, 1e-6),
        else => 1.0,
    };
}
pub fn predPassStr(p: ?Engine.KeyPred, s: []const u8) bool {
    const q = p orelse return true;
    const v = switch (q.lit) {
        .text => |x| x,
        else => return true,
    };
    const ord = std.mem.order(u8, s, v);
    return switch (q.op) {
        .eq => ord == .eq,
        .neq => ord != .eq,
        .lt => ord == .lt,
        .le => ord != .gt,
        .gt => ord == .gt,
        .ge => ord != .lt,
        else => true,
    };
}
pub fn histPosLt(st: engine_mod.ColStat, x: i64) f64 {
    var lo: usize = 0;
    while (lo < st.hist.len and st.hist[lo] < x) : (lo += 1) {}
    return @floatFromInt(lo);
}
pub fn histNdvInRange(st: engine_mod.ColStat, p: Engine.KeyPred) f64 {
    const nb = st.hist_ndv.len;
    if (nb == 0) return 0;
    const v = switch (p.lit) {
        .int => |x| x,
        else => return 0,
    };
    var a: f64 = 0;
    var b: f64 = @floatFromInt(nb);
    switch (p.op) {
        .eq, .neq => return 1,
        .lt => b = histPosLt(st, v),
        .le => b = histPosLt(st, v + 1),
        .gt => a = histPosLt(st, v + 1),
        .ge => a = histPosLt(st, v),
        else => return 0,
    }
    if (b <= a) return 1;
    if (st.hist_lo.len == nb and st.hist_hi.len == nb) {
        var flo: i64 = std.math.minInt(i64);
        var fhi: i64 = std.math.maxInt(i64);
        switch (p.op) {
            .lt => fhi = std.math.sub(i64, v, 1) catch return 1,
            .le => fhi = v,
            .gt => flo = std.math.add(i64, v, 1) catch return 1,
            .ge => flo = v,
            else => return 1,
        }
        if (flo > fhi) return 1;
        var sum2: f64 = 0;
        var j: usize = 0;
        while (j < nb) : (j += 1) {
            const b_lo = st.hist_lo[j];
            const b_hi = st.hist_hi[j];
            if (b_hi < b_lo) continue;
            const lo3 = @max(b_lo, flo);
            const hi3 = @min(b_hi, fhi);
            if (hi3 < lo3) continue;
            const span: f64 = @floatFromInt(@max(b_hi - b_lo + 1, 1));
            const ovl: f64 = @floatFromInt(hi3 - lo3 + 1);
            sum2 += (ovl / span) * @as(f64, @floatFromInt(st.hist_ndv[j]));
        }
        return @max(sum2, 1.0);
    }
    var sum: f64 = 0;
    var i: usize = 0;
    while (i < nb) : (i += 1) {
        const lo2 = @as(f64, @floatFromInt(i));
        const hi2 = lo2 + 1.0;
        const ov = @min(b, hi2) - @max(a, lo2);
        if (ov > 0) sum += ov * @as(f64, @floatFromInt(st.hist_ndv[i]));
    }
    return @max(sum, 1.0);
}
pub fn histStrPosLt(st: engine_mod.ColStat, s: []const u8) f64 {
    var lo: usize = 0;
    while (lo < st.hist_str.len and std.mem.order(u8, st.hist_str[lo], s) == .lt) : (lo += 1) {}
    return @floatFromInt(lo);
}
pub fn histStrPosLe(st: engine_mod.ColStat, s: []const u8) f64 {
    var lo: usize = 0;
    while (lo < st.hist_str.len and std.mem.order(u8, st.hist_str[lo], s) != .gt) : (lo += 1) {}
    return @floatFromInt(lo);
}
pub fn strKey(s: []const u8) u64 {
    var h: u64 = 0;
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        const b: u64 = if (i < s.len) s[i] else 0;
        h = (h << 8) | b;
    }
    return h;
}
pub fn histStrNdvInRange(st: engine_mod.ColStat, p: Engine.KeyPred) f64 {
    const nb = st.hist_str_ndv.len;
    if (nb == 0) return 0;
    const v = switch (p.lit) {
        .text => |x| x,
        else => return 0,
    };
    var a: f64 = 0;
    var b: f64 = @floatFromInt(nb);
    switch (p.op) {
        .eq, .neq => return 1,
        .lt => b = histStrPosLt(st, v),
        .le => b = histStrPosLe(st, v),
        .gt => a = histStrPosLe(st, v),
        .ge => a = histStrPosLt(st, v),
        else => return 0,
    }
    if (b <= a) return 1;
    var sum: f64 = 0;
    var i: usize = 0;
    while (i < nb) : (i += 1) {
        const lo2 = @as(f64, @floatFromInt(i));
        const hi2 = lo2 + 1.0;
        const ov = @min(b, hi2) - @max(a, lo2);
        if (ov > 0) sum += ov * @as(f64, @floatFromInt(st.hist_str_ndv[i]));
    }
    return @max(sum, 1.0);
}
pub fn filterSelFor(self: *Engine, t: *Table, ci: usize, p: ?Engine.KeyPred) Engine.FilterSel {
    _ = self;
    if (ci >= t.stats.len or ci >= t.cols.len) return .{ .sel = 1.0, .map_pass = 0.0, .res_frac = 0.0 };
    const st = t.stats[ci];
    const is_str = t.cols[ci].ty == .text or t.cols[ci].ty == .date or t.cols[ci].ty == .timestamp;
    if (is_str and st.dict.len > 0) {
        var pass_c: f64 = 0;
        var all_c: f64 = 0;
        var pass_n: usize = 0;
        for (st.dict) |e| {
            const c = @as(f64, @floatFromInt(e.count));
            all_c += c;
            if (predPassStr(p, e.s)) {
                pass_c += c;
                pass_n += 1;
            }
        }
        if (st.dict_sampled) {
            if (st.dict_sample_rows == 0 or st.ndv == 0) return .{ .sel = 1.0, .map_pass = 0.0, .res_frac = 0.0 };
            const samp: f64 = @floatFromInt(st.dict_sample_rows);
            const ndv_f: f64 = @floatFromInt(st.ndv);
            var sing: usize = 0;
            var pass_sing: usize = 0;
            for (st.dict) |e| {
                if (e.count != 1) continue;
                sing += 1;
                if (predPassStr(p, e.s)) pass_sing += 1;
            }
            const rep_c = all_c - @as(f64, @floatFromInt(sing));
            const rep_pass = pass_c - @as(f64, @floatFromInt(pass_sing));
            const sing_f: f64 = @floatFromInt(sing);
            const pass_sing_f: f64 = @floatFromInt(pass_sing);
            const full_scan = st.dict_sample_rows >= t.rows.items.len;
            const sing_mass = if (full_scan) sing_f / samp else sing_f / ndv_f;
            const pass_sing_mass = if (full_scan) pass_sing_f / samp else pass_sing_f / ndv_f;
            const map_all = std.math.clamp(rep_c / samp + sing_mass, 0.0, 1.0);
            const map_pass = @min(std.math.clamp(rep_pass / samp + pass_sing_mass, 0.0, 1.0), map_all);
            const res_all = @max(1.0 - map_all, 0.0);
            var rmass = resMassFrac(st, p);
            if (pass_n == 0 and p != null and p.?.op == .eq) {
                const rest_ndv = @max(ndv_f - @as(f64, @floatFromInt(st.dict.len)), 1.0);
                rmass = 1.0 / rest_ndv;
            }
            const sel = @max(map_pass + res_all * rmass, 1e-9);
            return .{
                .sel = sel,
                .map_pass = @min(map_pass, sel),
                .res_frac = std.math.clamp(1.0 - @min(map_pass, sel) / sel, 0.0, 1.0),
                .sampled = true,
                .has_map = true,
            };
        }
        if (all_c <= 0) return .{ .sel = 1.0, .map_pass = 0.0, .res_frac = 0.0 };
        const sel = @max(pass_c / all_c, 1e-9);
        return .{ .sel = sel, .map_pass = sel, .res_frac = 0.0, .has_map = true };
    }
    const sel = @max(if (p) |q| (if (is_str) predSelStr(st, q) else predSelInt(st, q)) else 1.0, 1e-6);
    return .{ .sel = sel, .map_pass = 0.0, .res_frac = 1.0 };
}
pub fn resNdvInRange(st: engine_mod.ColStat, p: ?Engine.KeyPred) f64 {
    const nb = st.res_hist_ndv.len;
    if (nb == 0 or st.res_hist.len != nb + 1) return 0;
    var flo: u64 = 0;
    var fhi: u64 = std.math.maxInt(u64);
    if (p) |q| {
        if (q.lit == .text) {
            const v = q.lit.text;
            switch (q.op) {
                .eq, .neq => return 1,
                .lt => fhi = strKey(v) -| 1,
                .le => fhi = strKey(v),
                .gt => flo = strKey(v) +| 1,
                .ge => flo = strKey(v),
                else => {},
            }
        }
    }
    const per: usize = if (use_sub_possible(st, nb)) st.res_sub.len / nb - 1 else 0;
    const use_sub = per > 0 and std.c.getenv("ZHDB_NO_RES_SUB") == null;
    const n_iter: usize = if (use_sub) st.res_sub_ndv.len else nb;
    var sum: f64 = 0;
    var i: usize = 0;
    while (i < n_iter) : (i += 1) {
        var lo_b: usize = i;
        var hi_b: usize = i + 1;
        if (use_sub) {
            const b = i / per;
            const s2 = i % per;
            lo_b = b * (per + 1) + s2;
            hi_b = lo_b + 1;
        }
        const klo = strKey(if (use_sub) st.res_sub[lo_b] else st.res_hist[i]);
        const khi = strKey(if (use_sub) st.res_sub[hi_b] else st.res_hist[i + 1]);
        if (khi < klo) continue;
        const lo3 = @max(klo, flo);
        const hi3 = @min(khi, fhi);
        if (hi3 < lo3) continue;
        const span: f64 = @as(f64, @floatFromInt(khi)) - @as(f64, @floatFromInt(klo)) + 1.0;
        const ovl: f64 = @as(f64, @floatFromInt(hi3)) - @as(f64, @floatFromInt(lo3)) + 1.0;
        const ndv_i: f64 = if (use_sub)
            @floatFromInt(st.res_sub_ndv[i])
        else
            @floatFromInt(st.res_hist_ndv[i]);
        sum += (ovl / span) * ndv_i;
    }
    return @max(sum, 1.0);
}
pub fn use_sub_possible(st: engine_mod.ColStat, nb: usize) bool {
    if (nb == 0 or st.res_sub.len == 0) return false;
    if (st.res_sub.len % nb != 0) return false;
    const per = st.res_sub.len / nb;
    if (per < 2) return false;
    return st.res_sub_mass.len == nb * (per - 1);
}
pub fn resSubKey(st: engine_mod.ColStat, g: usize, per: usize) []const u8 {
    return st.res_sub[(g / per) * (per + 1) + (g % per)];
}
pub fn resSubEndKey(st: engine_mod.ColStat, g: usize, per: usize) []const u8 {
    return st.res_sub[(g / per) * (per + 1) + (g % per) + 1];
}
pub fn resExactFrac(st: engine_mod.ColStat, op: sql.BinOp, v: []const u8) ?f64 {
    const n = st.res_cdf_vals.len;
    if (n == 0 or st.res_cdf_cum.len != n) return null;
    var lo: usize = 0;
    var hi: usize = n;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (std.mem.order(u8, st.res_cdf_vals[mid], v) == .lt) lo = mid + 1 else hi = mid;
    }
    const total = @as(f64, @floatFromInt(st.res_cdf_cum[n - 1]));
    if (total <= 0) return null;
    const lt = if (lo == 0) 0.0 else @as(f64, @floatFromInt(st.res_cdf_cum[lo - 1]));
    var eq: f64 = 0;
    if (lo < n and std.mem.eql(u8, st.res_cdf_vals[lo], v)) eq = @as(f64, @floatFromInt(st.res_cdf_cum[lo])) - lt;
    return switch (op) {
        .lt => lt / total,
        .le => (lt + eq) / total,
        .gt => 1.0 - (lt + eq) / total,
        .ge => 1.0 - lt / total,
        .eq => 0.0,
        else => null,
    };
}
pub fn resSubCdf(st: engine_mod.ColStat, v: []const u8, per: usize) f64 {
    const nsub = st.res_sub_mass.len;
    if (nsub == 0 or st.res_sub_cum.len != nsub or per == 0) return 0.5;
    var g: usize = 0;
    var hi: usize = nsub;
    while (g < hi) {
        const mid = g + (hi - g) / 2;
        const end = resSubEndKey(st, mid, per);
        if (std.mem.order(u8, end, v) != .gt) g = mid + 1 else hi = mid;
    }
    const total = @as(f64, @floatFromInt(st.res_sub_cum[nsub - 1]));
    if (total <= 0) return 0.5;
    var mass: f64 = if (g == 0) 0.0 else @floatFromInt(st.res_sub_cum[g - 1]);
    if (g < nsub) {
        const bstart = resSubKey(st, g, per);
        if (std.mem.order(u8, bstart, v) != .gt) {
            const bend = resSubEndKey(st, g, per);
            const sk = strKey(bstart);
            const ek = strKey(bend);
            const bm = @as(f64, @floatFromInt(st.res_sub_mass[g]));
            if (ek > sk) {
                const kv = strKey(v);
                const frac = std.math.clamp(
                    @as(f64, @floatFromInt(kv -| sk)) / @as(f64, @floatFromInt(ek - sk)),
                    0.0,
                    1.0,
                );
                mass += frac * bm;
            } else {
                mass += 0.5 * bm;
            }
        }
    }
    return std.math.clamp(mass / total, 0.0, 1.0);
}
pub fn resMassFrac(st: engine_mod.ColStat, p: ?Engine.KeyPred) f64 {
    const nb = st.res_hist_ndv.len;
    if (nb == 0 or st.res_hist.len != nb + 1) return 1.0;
    if (p == null or p.?.lit != .text) return 1.0;
    const v = p.?.lit.text;
    var flo: u64 = 0;
    var fhi: u64 = std.math.maxInt(u64);
    switch (p.?.op) {
        .lt => fhi = strKey(v) -| 1,
        .le => fhi = strKey(v),
        .gt => flo = strKey(v) +| 1,
        .ge => flo = strKey(v),
        .eq => return 0.0,
        else => {},
    }
    if (std.c.getenv("ZHDB_NO_RES_MASS") != null) {
        var lo_idx: f64 = 0;
        var hi_idx: f64 = @floatFromInt(nb);
        switch (p.?.op) {
            .lt => {
                var i: usize = 0;
                while (i < st.res_hist.len and std.mem.order(u8, st.res_hist[i], v) == .lt) : (i += 1) {}
                hi_idx = @floatFromInt(i);
            },
            .le => {
                var i: usize = 0;
                while (i < st.res_hist.len and std.mem.order(u8, st.res_hist[i], v) != .gt) : (i += 1) {}
                hi_idx = @floatFromInt(i);
            },
            .gt => {
                var i: usize = 0;
                while (i < st.res_hist.len and std.mem.order(u8, st.res_hist[i], v) != .gt) : (i += 1) {}
                lo_idx = @floatFromInt(i);
            },
            .ge => {
                var i: usize = 0;
                while (i < st.res_hist.len and std.mem.order(u8, st.res_hist[i], v) == .lt) : (i += 1) {}
                lo_idx = @floatFromInt(i);
            },
            else => {},
        }
        const nbf: f64 = @floatFromInt(nb);
        const frac = (@min(hi_idx, nbf) - @min(lo_idx, hi_idx)) / nbf;
        return std.math.clamp(frac, 0.0, 1.0);
    }
    if (resExactFrac(st, p.?.op, v)) |f| {
        if (std.c.getenv("ZHDB_DBG_MASS") != null) std.debug.print("[mass-exact] n={d} frac={d:.6}\n", .{ st.res_cdf_vals.len, f });
        return std.math.clamp(f, 0.0, 1.0);
    }
    const per: usize = if (use_sub_possible(st, nb)) st.res_sub.len / nb - 1 else 0;
    const use_sub = per > 0 and std.c.getenv("ZHDB_NO_RES_SUB") == null;
    if (use_sub) {
        const cdf = resSubCdf(st, v, per);
        const frac: f64 = switch (p.?.op) {
            .lt, .le => cdf,
            .gt, .ge => 1.0 - cdf,
            .eq => 0.0,
            else => 1.0,
        };
        if (std.c.getenv("ZHDB_DBG_MASS") != null) std.debug.print("[mass-cdf] sub={d} cdf={d:.6} frac={d:.6}\n", .{ st.res_sub_mass.len, cdf, frac });
        return std.math.clamp(frac, 0.0, 1.0);
    }
    var total: f64 = 0;
    var hit: f64 = 0;
    const n_iter: usize = nb;
    var i: usize = 0;
    while (i < n_iter) : (i += 1) {
        const mass: f64 = if (i >= st.res_hist_mass.len)
            1.0
        else
            @floatFromInt(st.res_hist_mass[i]);
        total += mass;
        const klo = strKey(st.res_hist[i]);
        const khi = strKey(st.res_hist[i + 1]);
        if (khi <= klo) {
            if (klo >= flo and klo <= fhi) hit += mass;
            continue;
        }
        const lo3 = @max(klo, flo);
        const hi3 = @min(khi - 1, fhi);
        if (hi3 < lo3) continue;
        const span: f64 = @floatFromInt(khi - klo);
        const ovl: f64 = @floatFromInt(hi3 - lo3 + 1);
        hit += (ovl / span) * mass;
    }
    if (total <= 0) return 1.0;
    return std.math.clamp(hit / total, 0.0, 1.0);
}
pub fn colStatFullScan(st: engine_mod.ColStat, t: *Table) bool {
    return st.dict_sample_rows > 0 and st.dict_sample_rows >= t.rows.items.len;
}
pub fn statScale(st: engine_mod.ColStat, t: *Table) f64 {
    if (st.dict_sample_rows > 0 and st.dict_sample_rows < t.rows.items.len) return @as(f64, @floatFromInt(t.rows.items.len)) / @as(f64, @floatFromInt(st.dict_sample_rows));
    return 1.0;
}
pub fn pairCount(ca: f64, cb: f64, sa: f64, sb: f64) f64 {
    if (ca <= 0 or cb <= 0) return 0;
    const a_known = ca > 1.5;
    const b_known = cb > 1.5;
    if (a_known and b_known) return (ca * sa) * (cb * sb);
    if (a_known) return (ca * sa) * cb;
    if (b_known) return ca * (cb * sb);
    return ca * cb;
}
pub fn mapPairsScaled(a: engine_mod.ColStat, b: engine_mod.ColStat, ap: ?Engine.KeyPred, bp: ?Engine.KeyPred, sa: f64, sb: f64) f64 {
    var pairs: f64 = 0;
    for (a.dict) |x| {
        if (!predPassStr(ap, x.s)) continue;
        for (b.dict) |y| {
            if (!predPassStr(bp, y.s)) continue;
            if (std.mem.eql(u8, x.s, y.s)) pairs += pairCount(@floatFromInt(x.count), @floatFromInt(y.count), sa, sb);
        }
    }
    return pairs;
}
pub fn cdfPairs(self: *Engine, a: engine_mod.ColStat, b: engine_mod.ColStat, ap: ?Engine.KeyPred, bp: ?Engine.KeyPred, sa: f64, sb: f64) ?f64 {
    if (a.res_cdf_vals.len == 0 or b.res_cdf_vals.len == 0) return null;
    if (a.res_cdf_cum.len != a.res_cdf_vals.len or b.res_cdf_cum.len != b.res_cdf_vals.len) return null;
    var pairs: f64 = 0;
    for (a.dict) |x| {
        if (!predPassStr(ap, x.s)) continue;
        for (b.dict) |y| {
            if (!predPassStr(bp, y.s)) continue;
            if (std.mem.eql(u8, x.s, y.s)) pairs += pairCount(@floatFromInt(x.count), @floatFromInt(y.count), sa, sb);
        }
    }
    {
        var i: usize = 0;
        var j: usize = 0;
        const na = a.res_cdf_vals.len;
        const nb = b.res_cdf_vals.len;
        while (i < na and j < nb) {
            const ord = std.mem.order(u8, a.res_cdf_vals[i], b.res_cdf_vals[j]);
            switch (ord) {
                .lt => i += 1,
                .gt => j += 1,
                .eq => {
                    if (predPassStr(ap, a.res_cdf_vals[i]) and predPassStr(bp, b.res_cdf_vals[j])) {
                        const ca: f64 = @floatFromInt(a.res_cdf_cum[i] - (if (i > 0) a.res_cdf_cum[i - 1] else 0));
                        const cb: f64 = @floatFromInt(b.res_cdf_cum[j] - (if (j > 0) b.res_cdf_cum[j - 1] else 0));
                        pairs += pairCount(ca, cb, sa, sb);
                    }
                    i += 1;
                    j += 1;
                },
            }
        }
    }
    var mb = std.StringHashMap(u32).init(self.gpa);
    defer mb.deinit();
    for (b.dict) |x| mb.put(x.s, x.count) catch {};
    var ma = std.StringHashMap(u32).init(self.gpa);
    defer ma.deinit();
    for (a.dict) |x| ma.put(x.s, x.count) catch {};
    if (b.dict.len > 0) {
        for (a.res_cdf_vals, 0..) |v, i| {
            if (!predPassStr(ap, v)) continue;
            const cb = mb.get(v) orelse continue;
            if (!predPassStr(bp, v)) continue;
            const ca: f64 = @floatFromInt(a.res_cdf_cum[i] - (if (i > 0) a.res_cdf_cum[i - 1] else 0));
            pairs += pairCount(ca, @floatFromInt(cb), sa, sb);
        }
    }
    if (a.dict.len > 0) {
        for (b.res_cdf_vals, 0..) |v, i| {
            if (!predPassStr(bp, v)) continue;
            const ca = ma.get(v) orelse continue;
            if (!predPassStr(ap, v)) continue;
            const cb: f64 = @floatFromInt(b.res_cdf_cum[i] - (if (i > 0) b.res_cdf_cum[i - 1] else 0));
            pairs += pairCount(@floatFromInt(ca), cb, sa, sb);
        }
    }
    return pairs;
}
pub fn joinSelFiltered(
    self: *Engine,
    lt: ?*Table,
    cj2: ?usize,
    rt: *Table,
    ci: usize,
    where: ?*sql.Expr,
    ndv_l0: usize,
    ndv_r0: usize,
    lrange: ?[2]i64,
    lalias: ?[]const u8,
    ralias: ?[]const u8,
) f64 {
    var ndv_l = ndv_l0;
    var ndv_r = ndv_r0;
    if (ndv_l == 0) ndv_l = 1;
    if (ndv_r == 0) ndv_r = 1;
    const ltab = lt orelse return 1.0 / @as(f64, @floatFromInt(@max(ndv_l, ndv_r)));
    const lk = cj2 orelse return 1.0 / @as(f64, @floatFromInt(@max(ndv_l, ndv_r)));
    if (lk >= ltab.cols.len or ci >= rt.cols.len) return 1.0 / @as(f64, @floatFromInt(@max(ndv_l, ndv_r)));
    const l_is_str = ltab.cols[lk].ty == .text or ltab.cols[lk].ty == .date or ltab.cols[lk].ty == .timestamp;
    const r_is_str = rt.cols[ci].ty == .text or rt.cols[ci].ty == .date or rt.cols[ci].ty == .timestamp;
    if (l_is_str != r_is_str) return 1.0 / @as(f64, @floatFromInt(@max(ndv_l, ndv_r)));
    const lst = if (lk < ltab.stats.len) ltab.stats[lk] else engine_mod.ColStat{};
    const rst = if (ci < rt.stats.len) rt.stats[ci] else engine_mod.ColStat{};
    const lp = self.keyPredAlias(where, ltab.name, lk, lalias);
    const rp = self.keyPredAlias(where, rt.name, ci, ralias);
    const fl = self.filterSelFor(ltab, lk, lp);
    const fr = self.filterSelFor(rt, ci, rp);
    const lsel = fl.sel;
    const rsel = fr.sel;
    if (l_is_str and r_is_str and lst.dict_sampled and rst.dict_sampled and colStatFullScan(lst, ltab) and colStatFullScan(rst, rt)) {
        const sa = statScale(lst, ltab);
        const sb = statScale(rst, rt);
        if (self.cdfPairs(lst, rst, lp, rp, sa, sb)) |pairs| {
            const denom = @as(f64, @floatFromInt(ltab.rows.items.len)) * lsel * @as(f64, @floatFromInt(rt.rows.items.len)) * rsel;
            if (denom > 0) {
                const sel = pairs / denom;
                if (std.c.getenv("ZHDB_EXPLAIN") != null) {
                    std.debug.print("[plan] join cdf-exact pairs={d:.0} scale={d:.2}/{d:.2} sel={d:.6}\n", .{
                        pairs, sa, sb, sel,
                    });
                }
                return @max(sel, 1e-9);
            }
        }
    }
    if (l_is_str and r_is_str and lst.dict.len > 0 and rst.dict.len > 0) {
        var nl: f64 = 0;
        var nr: f64 = 0;
        for (lst.dict) |a| {
            if (predPassStr(lp, a.s)) nl += @as(f64, @floatFromInt(a.count));
        }
        for (rst.dict) |b| {
            if (predPassStr(rp, b.s)) nr += @as(f64, @floatFromInt(b.count));
        }
        if (nl > 0 and nr > 0) {
            var num: f64 = 0;
            if (lst.dict.len * rst.dict.len <= 262_144) {
                for (lst.dict) |a| {
                    if (!predPassStr(lp, a.s)) continue;
                    for (rst.dict) |b| {
                        if (!predPassStr(rp, b.s)) continue;
                        if (std.mem.eql(u8, a.s, b.s)) num += @as(f64, @floatFromInt(a.count)) * @as(f64, @floatFromInt(b.count));
                    }
                }
            } else {
                var map = std.StringHashMap(u32).init(self.gpa);
                defer map.deinit();
                const small = if (lst.dict.len <= rst.dict.len) lst.dict else rst.dict;
                for (small) |a| map.put(a.s, a.count) catch {};
                const big = if (lst.dict.len <= rst.dict.len) rst.dict else lst.dict;
                const big_is_r = lst.dict.len <= rst.dict.len;
                for (big) |b| {
                    const pass = if (big_is_r) predPassStr(rp, b.s) else predPassStr(lp, b.s);
                    if (!pass) continue;
                    if (map.get(b.s)) |c| {
                        num += @as(f64, @floatFromInt(c)) * @as(f64, @floatFromInt(b.count));
                    }
                }
            }
            const sel_map = num / (nl * nr);
            if (lst.dict_sampled or rst.dict_sampled) {
                const cov_l = if (fl.sel > 0) @min(fl.map_pass / fl.sel, 1.0) else 0.0;
                const cov_r = if (fr.sel > 0) @min(fr.map_pass / fr.sel, 1.0) else 0.0;
                var rest_l: f64 = @max(@as(f64, @floatFromInt(ndv_l)) - @as(f64, @floatFromInt(lst.dict.len)), 1.0);
                var rest_r: f64 = @max(@as(f64, @floatFromInt(ndv_r)) - @as(f64, @floatFromInt(rst.dict.len)), 1.0);
                if (lst.res_hist_ndv.len > 0) rest_l = @max(rest_l, resNdvInRange(lst, lp));
                if (rst.res_hist_ndv.len > 0) rest_r = @max(rest_r, resNdvInRange(rst, rp));
                var res_ov: f64 = 1.0;
                if (lst.res_min.len > 0 and rst.res_min.len > 0) {
                    const inter = std.mem.order(u8, lst.res_min, rst.res_max) != .gt and std.mem.order(u8, rst.res_min, lst.res_max) != .gt;
                    if (!inter) res_ov = 1e-9;
                }
                const rows_l: f64 = @floatFromInt(ltab.rows.items.len);
                const rows_r: f64 = @floatFromInt(rt.rows.items.len);
                const mps = mapPairsScaled(lst, rst, lp, rp, statScale(lst, ltab), statScale(rst, rt));
                const use_old = std.c.getenv("ZHDB_OLD_SAMPMAP") != null;
                const map_term = if (!use_old and mps > 0) mps / @max(rows_l * lsel * rows_r * rsel, 1e-9) else cov_l * cov_r * sel_map;
                const sel = map_term + fl.res_frac * fr.res_frac * res_ov / @max(rest_l, rest_r);
                if (std.c.getenv("ZHDB_EXPLAIN") != null) {
                    std.debug.print("[plan] join cdf-sampled map_pairs={d:.0} old={d:.6} sel={d:.6}\n", .{
                        mps,
                        cov_l * cov_r * sel_map,
                        sel,
                    });
                }
                return @max(sel, 1e-9);
            }
            if (std.c.getenv("ZHDB_EXPLAIN") != null) {
                std.debug.print("[plan] join exact-dict nl={d:.0} nr={d:.0} matches={d:.0} sel={d:.6}\n", .{
                    nl,
                    nr,
                    num,
                    sel_map,
                });
            }
            return @max(sel_map, 1e-9);
        }
    }
    var sm: f64 = 0;
    var l_mcv_surv: f64 = 0;
    var r_mcv_surv: f64 = 0;
    var l_mcv_surv_n: usize = 0;
    var r_mcv_surv_n: usize = 0;
    const l_mcv_n: usize = if (l_is_str) lst.mcv_str.len else lst.mcv.len;
    const r_mcv_n: usize = if (r_is_str) rst.mcv_str.len else rst.mcv.len;
    if (l_is_str) {
        for (lst.mcv_str) |a| {
            if (!predPassStr(lp, a.s)) continue;
            l_mcv_surv += a.freq;
            l_mcv_surv_n += 1;
            for (rst.mcv_str) |b| {
                if (!predPassStr(rp, b.s)) continue;
                if (std.mem.eql(u8, a.s, b.s)) sm += (a.freq / lsel) * (b.freq / rsel);
            }
        }
        for (rst.mcv_str) |b| {
            if (predPassStr(rp, b.s)) {
                r_mcv_surv += b.freq;
                r_mcv_surv_n += 1;
            }
        }
    } else {
        for (lst.mcv) |a| {
            if (!predPassInt(lp, a.v)) continue;
            l_mcv_surv += a.freq;
            l_mcv_surv_n += 1;
            for (rst.mcv) |b| {
                if (!predPassInt(rp, b.v)) continue;
                if (a.v == b.v) sm += (a.freq / lsel) * (b.freq / rsel);
            }
        }
        for (rst.mcv) |b| {
            if (predPassInt(rp, b.v)) {
                r_mcv_surv += b.freq;
                r_mcv_surv_n += 1;
            }
        }
    }
    const l_rest = @max(lsel - l_mcv_surv, 0.0) / lsel;
    const r_rest = @max(rsel - r_mcv_surv, 0.0) / rsel;
    if (l_mcv_n == 0 and r_mcv_n == 0) {
        var sel = 1.0 / @as(f64, @floatFromInt(@max(ndv_l, ndv_r)));
        if (l_is_str and r_is_str and lk < ltab.stats.len and ci < rt.stats.len and
            lst.min_str.len > 0 and rst.min_str.len > 0)
        {
            var lb: [2][]const u8 = undefined;
            var rb: [2][]const u8 = undefined;
            predBoundsStr(lst, lp, &lb);
            predBoundsStr(rst, rp, &rb);
            const llo = @as(f64, @floatFromInt(strKey(lb[0])));
            const lhi = @as(f64, @floatFromInt(strKey(lb[1])));
            const rlo = @as(f64, @floatFromInt(strKey(rb[0])));
            const rhi = @as(f64, @floatFromInt(strKey(rb[1])));
            const sl = @max(lhi - llo + 1.0, 1.0);
            const sr = @max(rhi - rlo + 1.0, 1.0);
            const ovl = @max(@min(lhi, rhi) - @max(llo, rlo) + 1.0, 0.0);
            const domain = @min(ovl / @max(@min(sl, sr), 1.0), 1.0);
            sel = domain / @as(f64, @floatFromInt(@max(ndv_l, ndv_r)));
        } else if (lk < ltab.stats.len and ci < rt.stats.len and ltab.stats[lk].ndv > 0 and rt.stats[ci].ndv > 0) {
            const a_min = if (lrange) |r| r[0] else ltab.stats[lk].min;
            const a_max = if (lrange) |r| r[1] else ltab.stats[lk].max;
            const b_min = rt.stats[ci].min;
            const b_max = rt.stats[ci].max;
            const is_float_key = ltab.cols[lk].ty == .float or rt.cols[ci].ty == .float;
            const alo: f64 = if (is_float_key) engine_mod.f64FromKey(a_min) else @floatFromInt(a_min);
            const ahi: f64 = if (is_float_key) engine_mod.f64FromKey(a_max) else @floatFromInt(a_max);
            const blo: f64 = if (is_float_key) engine_mod.f64FromKey(b_min) else @floatFromInt(b_min);
            const bhi: f64 = if (is_float_key) engine_mod.f64FromKey(b_max) else @floatFromInt(b_max);
            const lo2 = @max(alo, blo);
            const hi2 = @min(ahi, bhi);
            const rl2 = @max(ahi - alo + 1.0, 1.0);
            const rr2 = @max(bhi - blo + 1.0, 1.0);
            if (hi2 >= lo2) {
                const ov2 = hi2 - lo2 + 1.0;
                const dl = @as(f64, @floatFromInt(ndv_l)) / rl2;
                const dr = @as(f64, @floatFromInt(ndv_r)) / rr2;
                const common = @min(ov2 * @max(dl, dr), @as(f64, @floatFromInt(@min(ndv_l, ndv_r))));
                sel = common / (@as(f64, @floatFromInt(ndv_l)) * @as(f64, @floatFromInt(ndv_r)));
            } else {
                sel = 1e-9;
            }
        }
        return @max(sel, 1e-9);
    }
    const l_full_rest = @max(1.0 - lst.mcv_mass, 1e-9);
    const r_full_rest = @max(1.0 - rst.mcv_mass, 1e-9);
    var rest_ndv_l = @max(@as(f64, @floatFromInt(ndv_l)) - @as(f64, @floatFromInt(l_mcv_n)), 1.0) * (l_rest / l_full_rest);
    var rest_ndv_r = @max(@as(f64, @floatFromInt(ndv_r)) - @as(f64, @floatFromInt(r_mcv_n)), 1.0) * (r_rest / r_full_rest);
    if (lp != null and !l_is_str and lst.hist_ndv.len > 0) {
        if (lp.?.op != .eq and lp.?.op != .neq) {
            const hi_n = @min(histNdvInRange(lst, lp.?), @as(f64, @floatFromInt(ndv_l)));
            rest_ndv_l = @max(hi_n - @as(f64, @floatFromInt(l_mcv_surv_n)), 1.0);
        }
    }
    if (rp != null and !r_is_str and rst.hist_ndv.len > 0) {
        if (rp.?.op != .eq and rp.?.op != .neq) {
            const hi_n = @min(histNdvInRange(rst, rp.?), @as(f64, @floatFromInt(ndv_r)));
            rest_ndv_r = @max(hi_n - @as(f64, @floatFromInt(r_mcv_surv_n)), 1.0);
        }
    }
    if (lp != null and l_is_str and lst.hist_str_ndv.len > 0) {
        if (lp.?.op != .eq and lp.?.op != .neq) {
            const hi_n = @min(histStrNdvInRange(lst, lp.?), @as(f64, @floatFromInt(ndv_l)));
            rest_ndv_l = @max(hi_n - @as(f64, @floatFromInt(l_mcv_surv_n)), 1.0);
        }
    }
    if (rp != null and r_is_str and rst.hist_str_ndv.len > 0) {
        if (rp.?.op != .eq and rp.?.op != .neq) {
            const hi_n = @min(histStrNdvInRange(rst, rp.?), @as(f64, @floatFromInt(ndv_r)));
            rest_ndv_r = @max(hi_n - @as(f64, @floatFromInt(r_mcv_surv_n)), 1.0);
        }
    }
    const rest_ndv = @max(@max(rest_ndv_l, rest_ndv_r), 1.0);
    var mixed: f64 = 0;
    if (l_is_str) {
        for (lst.mcv_str) |a| {
            if (!predPassStr(lp, a.s)) continue;
            var in_other_mcv = false;
            for (rst.mcv_str) |b| {
                if (std.mem.eql(u8, a.s, b.s)) {
                    in_other_mcv = true;
                    break;
                }
            }
            if (!in_other_mcv) mixed += (a.freq / lsel) * (r_rest / rest_ndv_r);
        }
        for (rst.mcv_str) |b| {
            if (!predPassStr(rp, b.s)) continue;
            var in_other_mcv = false;
            for (lst.mcv_str) |a| {
                if (std.mem.eql(u8, a.s, b.s)) {
                    in_other_mcv = true;
                    break;
                }
            }
            if (!in_other_mcv) mixed += (b.freq / rsel) * (l_rest / rest_ndv_l);
        }
    } else {
        for (lst.mcv) |a| {
            if (!predPassInt(lp, a.v)) continue;
            var in_other_mcv = false;
            for (rst.mcv) |b| {
                if (a.v == b.v) {
                    in_other_mcv = true;
                    break;
                }
            }
            if (!in_other_mcv) mixed += (a.freq / lsel) * (r_rest / rest_ndv_r);
        }
        for (rst.mcv) |b| {
            if (!predPassInt(rp, b.v)) continue;
            var in_other_mcv = false;
            for (lst.mcv) |a| {
                if (a.v == b.v) {
                    in_other_mcv = true;
                    break;
                }
            }
            if (!in_other_mcv) mixed += (b.freq / rsel) * (l_rest / rest_ndv_l);
        }
    }
    var range_factor: f64 = 1.0;
    if (l_is_str and lk < ltab.stats.len and ci < rt.stats.len and lst.min_str.len > 0 and rst.min_str.len > 0) {
        var a_lo: []const u8 = lst.min_str;
        var a_hi: []const u8 = lst.max_str;
        if (lp) |p2| {
            if (p2.lit == .text) {
                const sv = p2.lit.text;
                switch (p2.op) {
                    .ge, .eq, .gt => a_lo = sv,
                    .le, .lt => a_hi = sv,
                    else => {},
                }
            }
        }
        var b_lo: []const u8 = rst.min_str;
        var b_hi: []const u8 = rst.max_str;
        if (rp) |p2| {
            if (p2.lit == .text) {
                const sv = p2.lit.text;
                switch (p2.op) {
                    .ge, .eq, .gt => b_lo = sv,
                    .le, .lt => b_hi = sv,
                    else => {},
                }
            }
        }
        const inter = std.mem.order(u8, a_lo, b_hi) != .gt and std.mem.order(u8, b_lo, a_hi) != .gt;
        if (!inter) range_factor = 1e-9;
    }
    if (!l_is_str and lk < ltab.stats.len and ci < rt.stats.len) {
        const a_lo = if (lp) |p2| (switch (p2.lit) {
            .int => |x| (switch (p2.op) {
                .ge, .eq => x,
                .gt => x + 1,
                else => ltab.stats[lk].min,
            }),
            else => ltab.stats[lk].min,
        }) else ltab.stats[lk].min;
        const a_hi = if (lp) |p2| (switch (p2.lit) {
            .int => |x| (switch (p2.op) {
                .le, .eq => x,
                .lt => x - 1,
                else => ltab.stats[lk].max,
            }),
            else => ltab.stats[lk].max,
        }) else ltab.stats[lk].max;
        const b_lo = if (rp) |p2| (switch (p2.lit) {
            .int => |x| (switch (p2.op) {
                .ge, .eq => x,
                .gt => x + 1,
                else => rt.stats[ci].min,
            }),
            else => rt.stats[ci].min,
        }) else rt.stats[ci].min;
        const b_hi = if (rp) |p2| (switch (p2.lit) {
            .int => |x| (switch (p2.op) {
                .le, .eq => x,
                .lt => x - 1,
                else => rt.stats[ci].max,
            }),
            else => rt.stats[ci].max,
        }) else rt.stats[ci].max;
        const lo3 = @max(a_lo, b_lo);
        const hi3 = @min(a_hi, b_hi);
        if (hi3 < lo3) {
            range_factor = 1e-9;
        } else {
            const ol: f64 = @floatFromInt(hi3 - lo3 + 1);
            const rl3: f64 = @floatFromInt(@max(a_hi - a_lo + 1, 1));
            const rr3: f64 = @floatFromInt(@max(b_hi - b_lo + 1, 1));
            range_factor = ol / @min(rl3, rr3);
        }
    }
    const sel = range_factor * (sm + mixed) + l_rest * r_rest * range_factor / rest_ndv;
    if (std.c.getenv("ZHDB_EXPLAIN") != null) {
        std.debug.print("[plan] join-sel lsel={d:.3} rsel={d:.3} lrest={d:.3} rrest={d:.3} rest_ndv={d:.1} sm={d:.5} mixed={d:.5} sel={d:.5}\n", .{
            lsel,
            rsel,
            l_rest,
            r_rest,
            rest_ndv,
            sm,
            mixed,
            sel,
        });
    }
    return @max(sel, 1e-9);
}
pub fn joinNdv(self: *Engine, j: sql.Join, other: ?[]const u8, where: ?*sql.Expr, lrange: ?[2]i64) f64 {
    return self.joinNdvAlias(j, other, where, lrange, null, null);
}
pub fn joinNdvAlias(
    self: *Engine,
    j: sql.Join,
    other: ?[]const u8,
    where: ?*sql.Expr,
    lrange: ?[2]i64,
    lalias: ?[]const u8,
    ralias: ?[]const u8,
) f64 {
    const rt = self.find(j.table) orelse return 0;
    const ci = engine_mod.keyCol(rt, j.on.binary.lhs) orelse engine_mod.keyCol(rt, j.on.binary.rhs) orelse return 0;
    _ = self.ensureColStatQuick(rt, ci);
    var ndv_r: usize = 0;
    if (ci < rt.stats.len and rt.stats[ci].ndv > 0) ndv_r = rt.stats[ci].ndv;
    if (self.filterEqColAlias(where, j.table, ralias)) |fc| {
        if (fc != ci) {
            const f = self.filteredKeyNdv(j.table, ci, fc);
            if (f > 0) ndv_r = f;
        }
    }
    var ndv_l: usize = 0;
    if (other) |on| {
        if (self.find(on)) |lt| {
            const cj = engine_mod.keyCol(lt, j.on.binary.lhs) orelse engine_mod.keyCol(lt, j.on.binary.rhs) orelse null;
            if (cj) |c2| {
                _ = self.ensureColStatQuick(lt, c2);
                if (c2 < lt.stats.len and lt.stats[c2].ndv > 0) ndv_l = lt.stats[c2].ndv;
                if (self.filterEqColAlias(where, on, lalias)) |fc| {
                    if (fc != c2) {
                        const f = self.filteredKeyNdv(on, c2, fc);
                        if (f > 0) ndv_l = f;
                    }
                }
            }
        }
    }
    if (ndv_l > 0 and ndv_r > 0) {
        var ltab: ?*Table = null;
        var lkey_col: ?usize = null;
        if (other) |on| {
            if (self.find(on)) |lt| {
                ltab = lt;
                lkey_col = engine_mod.keyCol(lt, j.on.binary.lhs) orelse engine_mod.keyCol(lt, j.on.binary.rhs);
            }
        }
        const sel = self.joinSelFiltered(ltab, lkey_col, rt, ci, where, ndv_l, ndv_r, lrange, lalias, ralias);
        if (std.c.getenv("ZHDB_EXPLAIN") != null) std.debug.print("[plan] join sel={d:.6} ndv_l={d} ndv_r={d} lkey={?d}\n", .{ sel, ndv_l, ndv_r, lkey_col });
        return @max(@min(1.0 / @max(sel, 1e-9), 1e9), 1.0);
    }
    return if (ndv_l > 0) @floatFromInt(ndv_l) else @floatFromInt(ndv_r);
}
pub fn dropJoinTemp(self: *Engine, name: []const u8) void {
    const tmp = self.tempTables().get(name) orelse return;
    _ = self.tempTables().remove(name);
    const tc = self.tempColumnar();
    if (tc.fetchRemove(name)) |kv| kv.value.destroy(self.gpa);
    for (tmp.rows.items) |row| self.gpa.free(row);
    tmp.rows.deinit(self.gpa);
    self.gpa.free(tmp.name);
}
pub fn emitOuterNulls(
    gpa: std.mem.Allocator,
    out: *std.ArrayList([]Value),
    lt: *Table,
    rt: *Table,
    lrow: ?[]Value,
    rrow: ?[]Value,
) !void {
    const row = try gpa.alloc(Value, lt.cols.len + rt.cols.len);
    if (lrow) |l| {
        @memcpy(row[0..lt.cols.len], l);
        for (lt.cols.len..row.len) |i| row[i] = .null;
    } else {
        for (0..lt.cols.len) |i| row[i] = .null;
        if (rrow) |r| @memcpy(row[lt.cols.len..], r);
    }
    try out.append(gpa, row);
}
pub fn prepareSubqueries(self: *Engine, alloc: std.mem.Allocator, e: *sql.Expr, cols: []Column) EngineError!void {
    switch (e.*) {
        .binary => |b| {
            try self.prepareSubqueries(alloc, b.lhs, cols);
            try self.prepareSubqueries(alloc, b.rhs, cols);
        },
        .not => |x| try self.prepareSubqueries(alloc, x, cols),
        .in_subquery => |x| {
            try self.prepareSubqueries(alloc, x.operand, cols);
            if (engine_mod.checkSubqueryScope(x.sub)) |_| {} else |_| {
                if (try self.prepareCorrelated(alloc, e, x.sub, x.operand, cols, x.negated, true)) return;
                return error.CorrelatedSubquery;
            }
            if (try self.inSubqueryFromIndex(alloc, e, x.sub, x.negated)) return;
            const res = try self.execSelect(alloc, x.sub, false);
            var set = std.StringHashMap(void).init(self.gpa);
            var has_null = false;
            if (res.columns.len > 0) {
                for (res.rows) |r| {
                    if (r[0] == .null) {
                        has_null = true;
                        continue;
                    }
                    const k = try formatValue(alloc, r[0]);
                    const gop = try set.getOrPut(k);
                    if (!gop.found_existing) gop.key_ptr.* = try self.gpa.dupe(u8, k);
                }
            }
            try self.sqs().append(std.heap.page_allocator, .{
                .expr = e,
                .set = set,
                .has_null = has_null,
                .negated = x.negated,
            });
        },
        .exists => |x| {
            if (engine_mod.checkSubqueryScope(x.sub)) |_| {} else |_| {
                if (try self.prepareCorrelated(alloc, e, x.sub, null, cols, x.negated, false)) return;
                return;
            }
            const res = try self.execSelect(alloc, x.sub, false);
            try self.sqe().append(std.heap.page_allocator, .{ .expr = e, .val = res.rows.len > 0 });
        },
        .negate => |x| try self.prepareSubqueries(alloc, x, cols),
        .is_null => |x| try self.prepareSubqueries(alloc, x.operand, cols),
        .like => |x| {
            try self.prepareSubqueries(alloc, x.operand, cols);
            try self.prepareSubqueries(alloc, x.pattern, cols);
        },
        .in_list => |x| {
            try self.prepareSubqueries(alloc, x.operand, cols);
            for (x.items) |it| try self.prepareSubqueries(alloc, it, cols);
        },
        .between => |x| {
            try self.prepareSubqueries(alloc, x.operand, cols);
            try self.prepareSubqueries(alloc, x.low, cols);
            try self.prepareSubqueries(alloc, x.high, cols);
        },
        .cast => |x| try self.prepareSubqueries(alloc, x.operand, cols),
        .call => |c| for (c.args) |a| try self.prepareSubqueries(alloc, a, cols),
        .case_expr => |c| {
            for (c.whens) |w| {
                try self.prepareSubqueries(alloc, w.cond, cols);
                try self.prepareSubqueries(alloc, w.then, cols);
            }
            if (c.else_expr) |el| try self.prepareSubqueries(alloc, el, cols);
        },
        else => {},
    }
}
pub fn inSubqueryFromIndex(self: *Engine, alloc: std.mem.Allocator, e: *sql.Expr, sub: *sql.Select, negated: bool) EngineError!bool {
    if (sub.join != null or sub.group_by.len != 0 or sub.having != null or sub.order_by.len != 0 or
        sub.limit != null or sub.offset != null or sub.union_all != null or sub.where != null) return false;
    if (sub.items.len != 1) return false;
    const col_name = switch (sub.items[0].expr.*) {
        .column => |n| n,
        .column_idx => |c| c.name,
        else => return false,
    };
    const from = sub.from orelse return false;
    if (from != .table) return false;
    const ct = self.findColumnar(from.table) orelse return false;
    const ci = ct.find(col_name) orelse return false;
    if (ct.keyidx.len <= ci) return false;
    const idx = ct.keyidx[ci] orelse return false;
    var set = std.StringHashMap(void).init(self.gpa);
    for (idx.keys) |k| {
        const ks = try std.fmt.allocPrint(alloc, "{d}", .{k});
        const gop = try set.getOrPut(ks);
        if (!gop.found_existing) gop.key_ptr.* = try self.gpa.dupe(u8, ks);
    }
    try self.sqs().append(std.heap.page_allocator, .{
        .expr = e,
        .set = set,
        .has_null = false,
        .negated = negated,
    });
    return true;
}
pub fn joinAggregate(
    self: *Engine,
    alloc: std.mem.Allocator,
    sel: *sql.Select,
    j: sql.Join,
    lname: []const u8,
    lt: *Table,
    rt: *Table,
) EngineError!?Result {
    if (sel.where != null or sel.having != null or sel.distinct or j.extra_eqs.len > 0) return null;
    const Spec = struct { kind: sql.BinOp, expr: ?*sql.Expr, name: []const u8 };
    var specs = std.ArrayList(Spec).empty;
    defer specs.deinit(self.gpa);
    var key_names = std.ArrayList([]const u8).empty;
    defer key_names.deinit(self.gpa);
    for (sel.items) |it| {
        switch (it.expr.*) {
            .call => |c| {
                if (c.distinct) return null;
                var kind: sql.BinOp = undefined;
                if (std.ascii.eqlIgnoreCase(c.name, "count")) {
                    kind = .eq;
                } else if (std.ascii.eqlIgnoreCase(c.name, "sum")) {
                    kind = .lt;
                } else if (std.ascii.eqlIgnoreCase(c.name, "min")) {
                    kind = .gt;
                } else if (std.ascii.eqlIgnoreCase(c.name, "max")) {
                    kind = .le;
                } else if (std.ascii.eqlIgnoreCase(c.name, "avg")) {
                    kind = .ge;
                } else return null;
                var arg: ?*sql.Expr = null;
                if (c.args.len == 1) {
                    arg = c.args[0];
                } else if (!std.ascii.eqlIgnoreCase(c.name, "count")) {
                    return null;
                }
                try specs.append(self.gpa, .{ .kind = kind, .expr = arg, .name = c.name });
            },
            .column => |n| try key_names.append(self.gpa, n),
            .column_idx => |c| try key_names.append(self.gpa, c.name),
            else => return null,
        }
    }
    if (specs.items.len == 0) return null;
    if (sel.group_by.len != 0 and sel.group_by.len != key_names.items.len) return null;
    const lhs = j.on.binary.lhs;
    const rhs = j.on.binary.rhs;
    var lcol: usize = undefined;
    var rcol: usize = undefined;
    const lhs_l = engine_mod.colOfSide(lt, lname, sel.alias, lhs);
    const lhs_r = engine_mod.colOfSide(rt, j.table, j.alias, lhs);
    const rhs_l = engine_mod.colOfSide(lt, lname, sel.alias, rhs);
    const rhs_r = engine_mod.colOfSide(rt, j.table, j.alias, rhs);
    if (lhs_l != null and rhs_r != null) {
        lcol = lhs_l.?;
        rcol = rhs_r.?;
    } else if (rhs_l != null and lhs_r != null) {
        lcol = rhs_l.?;
        rcol = lhs_r.?;
    } else return null;
    var map = std.StringHashMap(std.ArrayList(u32)).init(self.gpa);
    defer {
        var it = map.valueIterator();
        while (it.next()) |v| v.deinit(self.gpa);
        map.deinit();
    }
    for (rt.rows.items, 0..) |row, ri| {
        if (isRowDeleted(rt, ri)) continue;
        if (!self.visibleRow(rt, ri)) continue;
        if (engine_mod.tableIsNull(rt, rcol, ri)) continue;
        const k = try formatValue(alloc, row[rcol]);
        const gop = try map.getOrPut(k);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(self.gpa, @intCast(ri));
    }
    const cols = try alloc.alloc(Column, lt.cols.len + rt.cols.len);
    for (lt.cols, 0..) |c, i| cols[i] = c;
    for (rt.cols, 0..) |c, i| cols[lt.cols.len + i] = c;
    const joined = try alloc.alloc(Value, cols.len);
    const G = struct {
        key: []Value,
        counts: []i64,
        sums: []i128,
        mins: []i64,
        maxs: []i64,
    };
    var groups = std.ArrayList(G).empty;
    var gmap = std.StringHashMap(u32).init(self.gpa);
    defer gmap.deinit();
    var keybuf = std.ArrayList(u8).empty;
    defer keybuf.deinit(alloc);
    var out_rows = std.ArrayList([]Value).empty;
    var out_cols = std.ArrayList([]const u8).empty;
    var key_cols = try alloc.alloc(usize, key_names.items.len);
    for (key_names.items, 0..) |kn, i| {
        key_cols[i] = findColSlice(cols, kn) orelse return null;
    }
    for (lt.rows.items, 0..) |lrow, lri| {
        if (isRowDeleted(lt, lri)) continue;
        if (!self.visibleRow(lt, lri)) continue;
        if (engine_mod.tableIsNull(lt, lcol, lri)) continue;
        const k = try formatValue(alloc, lrow[lcol]);
        const list = map.get(k) orelse continue;
        for (list.items) |ri| {
            for (0..lt.cols.len) |ci| joined[ci] = engine_mod.cellValueFromRow(lt, ci, lri);
            for (0..rt.cols.len) |ci| joined[lt.cols.len + ci] = engine_mod.cellValueFromRow(rt, ci, ri);
            keybuf.clearRetainingCapacity();
            for (key_cols, 0..) |kc, i| {
                if (i > 0) try keybuf.append(alloc, 0x1f);
                try keybuf.appendSlice(alloc, try formatValue(alloc, joined[kc]));
            }
            var gi: u32 = undefined;
            const gop = try gmap.getOrPut(keybuf.items);
            if (!gop.found_existing) {
                const key_vals = try alloc.alloc(Value, key_cols.len);
                for (key_cols, 0..) |kc, i| key_vals[i] = joined[kc];
                gi = @intCast(groups.items.len);
                gop.value_ptr.* = gi;
                gop.key_ptr.* = try alloc.dupe(u8, keybuf.items);
                try groups.append(self.gpa, .{
                    .key = key_vals,
                    .counts = try alloc.alloc(i64, specs.items.len),
                    .sums = try alloc.alloc(i128, specs.items.len),
                    .mins = try alloc.alloc(i64, specs.items.len),
                    .maxs = try alloc.alloc(i64, specs.items.len),
                });
                @memset(groups.items[gi].counts, 0);
                @memset(groups.items[gi].sums, 0);
            } else {
                gi = gop.value_ptr.*;
            }
            const g = &groups.items[gi];
            for (specs.items, 0..) |sp, si| {
                const v: Value = if (sp.expr) |e| try self.eval(alloc, e, joined, cols, null) else Value{ .int = 1 };
                if (v == .null) continue;
                const iv: i64 = switch (v) {
                    .int => |x| x,
                    .float => |f| @intFromFloat(f),
                    .text => |t| @intCast(t.len),
                    else => 0,
                };
                g.counts[si] += 1;
                g.sums[si] += iv;
                if (g.counts[si] == 1) {
                    g.mins[si] = iv;
                    g.maxs[si] = iv;
                } else {
                    g.mins[si] = @min(g.mins[si], iv);
                    g.maxs[si] = @max(g.maxs[si], iv);
                }
            }
        }
    }
    var order_idx: ?usize = null;
    var order_desc = true;
    for (sel.order_by) |ob| {
        order_desc = ob.desc;
        switch (ob.expr.*) {
            .int => |n| {
                const nn: usize = @intCast(n);
                if (nn > key_names.items.len and nn - key_names.items.len <= specs.items.len) order_idx = nn - key_names.items.len - 1;
            },
            .call => |c| {
                for (specs.items, 0..) |sp, i| {
                    if (std.ascii.eqlIgnoreCase(sp.name, c.name)) order_idx = i;
                }
            },
            .column => |alias| {
                for (sel.items, 0..) |it, i| {
                    if (it.alias) |a| {
                        if (std.ascii.eqlIgnoreCase(a, alias) and i >= key_names.items.len) order_idx = i - key_names.items.len;
                    }
                }
            },
            else => {},
        }
    }
    if (order_idx) |oi| {
        const Ctx = struct {
            idx: usize,
            desc: bool,
            fn less(ctx: @This(), a: G, b: G) bool {
                const av: i128 = a.sums[ctx.idx];
                const bv: i128 = b.sums[ctx.idx];
                if (av != bv) return if (ctx.desc) av > bv else av < bv;
                var i: usize = 0;
                while (i < a.key.len and i < b.key.len) : (i += 1) {
                    const ord = Value.order(a.key[i], b.key[i]);
                    if (ord == .eq) continue;
                    return if (ctx.desc) ord == .gt else ord == .lt;
                }
                return a.key.len < b.key.len;
            }
        };
        std.mem.sort(G, groups.items, Ctx{ .idx = oi, .desc = order_desc }, Ctx.less);
    }
    var limit: usize = groups.items.len;
    if (sel.limit) |le| {
        if (le.* == .int and le.int >= 0) limit = @min(limit, @as(usize, @intCast(le.int)));
    }
    for (sel.items) |it| {
        try out_cols.append(alloc, it.alias orelse switch (it.expr.*) {
            .column => |n| n,
            .call => |c| c.name,
            else => "?column?",
        });
    }
    var produced: usize = 0;
    for (groups.items) |g| {
        if (produced >= limit) break;
        produced += 1;
        const row = try alloc.alloc(Value, key_names.items.len + specs.items.len);
        for (g.key, 0..) |kv, i| row[i] = kv;
        for (specs.items, 0..) |sp, si| {
            row[key_names.items.len + si] = if (std.ascii.eqlIgnoreCase(sp.name, "count")) .{ .int = g.counts[si] } else if (std.ascii.eqlIgnoreCase(sp.name, "sum")) .{ .int = @intCast(g.sums[si]) } else if (std.ascii.eqlIgnoreCase(sp.name, "min")) .{ .int = g.mins[si] } else if (std.ascii.eqlIgnoreCase(sp.name, "max")) .{ .int = g.maxs[si] } else .{ .float = if (g.counts[si] > 0) @as(f64, @floatFromInt(g.sums[si])) / @as(f64, @floatFromInt(g.counts[si])) else 0 };
        }
        try out_rows.append(alloc, row);
    }
    return .{
        .columns = try out_cols.toOwnedSlice(alloc),
        .rows = try out_rows.toOwnedSlice(alloc),
    };
}
pub fn execRangeJoin(self: *Engine, alloc: std.mem.Allocator, sel: *sql.Select, j: sql.Join) EngineError!Result {
    const lname = switch (sel.from.?) {
        .table => |n| n,
        else => return error.UnsupportedJoin,
    };
    const lt = self.find(lname) orelse return error.TableNotFound;
    const rt = self.find(j.table) orelse return error.TableNotFound;
    self.ensureRowsMaterialized(lname);
    self.ensureRowsMaterialized(j.table);
    const b = j.on.binary;
    const lhs = b.lhs;
    const rhs = b.rhs;
    const lhs_left = engine_mod.keyCol(lt, lhs) != null;
    const lhs_right = engine_mod.keyCol(rt, lhs) != null;
    const rhs_left = engine_mod.keyCol(lt, rhs) != null;
    const rhs_right = engine_mod.keyCol(rt, rhs) != null;
    var lcol: usize = undefined;
    var rcol: usize = undefined;
    var op = b.op;
    if (lhs_left and rhs_right) {
        lcol = engine_mod.keyCol(lt, lhs) orelse return error.UnknownColumn;
        rcol = engine_mod.keyCol(rt, rhs) orelse return error.UnknownColumn;
    } else if (lhs_right and rhs_left) {
        lcol = engine_mod.keyCol(lt, rhs) orelse return error.UnknownColumn;
        rcol = engine_mod.keyCol(rt, lhs) orelse return error.UnknownColumn;
        op = switch (op) {
            .lt => .gt,
            .gt => .lt,
            .le => .ge,
            .ge => .le,
            else => op,
        };
    } else {
        return error.UnsupportedJoin;
    }
    var ridx: ?*columnar.KeyIndex = null;
    if (self.findColumnar(j.table)) |ct| {
        if (ct.keyidx.len > rcol) ridx = ct.keyidx[rcol];
    }
    var out_rows = std.ArrayList([]Value).empty;
    var rids = std.ArrayList(u32).empty;
    defer rids.deinit(self.gpa);
    for (lt.rows.items, 0..) |lrow, lri| {
        if (!self.visibleRow(lt, lri)) continue;
        const lv = if (engine_mod.tableIsNull(lt, lcol, lri)) Value.null else lrow[lcol];
        var matched = false;
        if (lv == .int and ridx != null) {
            const k = lv.int;
            const maxi = std.math.maxInt(i64);
            const mini = std.math.minInt(i64);
            var lo: i64 = mini;
            var hi: i64 = maxi;
            var empty = false;
            switch (op) {
                .lt => {
                    if (k == maxi) empty = true else lo = k + 1;
                },
                .le => lo = k,
                .gt => {
                    if (k == mini) empty = true else hi = k - 1;
                },
                .ge => hi = k,
                else => empty = true,
            }
            if (!empty) {
                rids.clearRetainingCapacity();
                try ridx.?.range(self.gpa, lo, hi, &rids);
                for (rids.items) |ri| {
                    if (ri >= rt.rows.items.len or rt.rows.items[ri].len != rt.cols.len) continue;
                    matched = true;
                    try out_rows.append(self.gpa, try engine_mod.joinRow(self.gpa, lt, lri, rt, ri));
                }
            }
        } else {
            if (lt.rows.items.len * rt.rows.items.len > 100_000_000) return error.UnsupportedJoin;
            for (rt.rows.items, 0..) |rrow, rri| {
                if (isRowDeleted(rt, rri)) continue;
                if (!self.visibleRow(rt, rri)) continue;
                const rv = if (engine_mod.tableIsNull(rt, rcol, rri)) Value.null else rrow[rcol];
                if (lv == .null or rv == .null) continue;
                const ord = Value.order(lv, rv);
                const keep = switch (op) {
                    .lt => ord == .lt,
                    .gt => ord == .gt,
                    .le => ord != .gt,
                    .ge => ord != .lt,
                    else => false,
                };
                if (!keep) continue;
                matched = true;
                try out_rows.append(self.gpa, try engine_mod.joinRow(self.gpa, lt, lri, rt, rri));
            }
        }
        if (!matched and j.left) try out_rows.append(self.gpa, try engine_mod.joinRow(self.gpa, lt, lri, rt, null));
    }
    const name = try std.fmt.allocPrint(self.gpa, "__join_{d}", .{engine_mod.tls_join_seq});
    engine_mod.tls_join_seq += 1;
    const defs = try self.gpa.alloc(sql.ColumnDef, lt.cols.len + rt.cols.len);
    defer self.gpa.free(defs);
    for (0..lt.cols.len) |i| defs[i] = .{ .name = lt.cols[i].name, .type_name = engine_mod.typeName(lt.cols[i].ty) };
    for (0..rt.cols.len) |i| defs[lt.cols.len + i] = .{ .name = rt.cols[i].name, .type_name = engine_mod.typeName(rt.cols[i].ty) };
    const tmp = try Table.create(self.gpa, name, defs);
    for (0..lt.cols.len) |i| {
        tmp.cols[i].source = if (std.mem.startsWith(u8, lname, "__join_")) lt.cols[i].source else (sel.alias orelse lname);
        tmp.cols[i].table_name = if (lt.cols[i].table_name.len > 0) lt.cols[i].table_name else lname;
    }
    for (0..rt.cols.len) |i| {
        tmp.cols[lt.cols.len + i].source = (j.alias orelse j.table);
        tmp.cols[lt.cols.len + i].table_name = if (rt.cols[i].table_name.len > 0) rt.cols[i].table_name else j.table;
    }
    tmp.rows = out_rows;
    engine_mod.syncNullsFromRows(self.gpa, tmp);
    try self.tempTables().put(name, tmp);
    defer {
        _ = self.tempTables().remove(name);
        const tc = self.tempColumnar();
        if (tc.fetchRemove(name)) |kv| kv.value.destroy(self.gpa);
        for (tmp.rows.items) |row| self.gpa.free(row);
        tmp.rows.deinit(self.gpa);
        self.gpa.free(name);
    }
    self.buildColumnar(name) catch {};
    var sel2 = sel.*;
    sel2.from = .{ .table = name };
    sel2.join = null;
    sel2.alias = null;
    sel2.alias_cols = &.{};
    return self.execSelect(alloc, &sel2, true);
}
pub fn prepareCorrelated(
    self: *Engine,
    alloc: std.mem.Allocator,
    e: *sql.Expr,
    sub: *sql.Select,
    in_operand: ?*sql.Expr,
    cols: []Column,
    negated: bool,
    for_in: bool,
) EngineError!bool {
    if (sub.join != null or sub.group_by.len != 0 or sub.having != null or sub.union_all != null) return false;
    const allowed = try engine_mod.scopeNames(alloc, sub);
    defer alloc.free(allowed);
    var outer_keys = std.ArrayList(*sql.Expr).empty;
    var inner_items = std.ArrayList(*sql.Expr).empty;
    if (in_operand) |op| {
        if (sub.items.len != 1 or engine_mod.refsOuter(sub.items[0].expr, allowed)) return false;
        try outer_keys.append(alloc, op);
        try inner_items.append(alloc, sub.items[0].expr);
    }
    var preds = std.ArrayList(*sql.Expr).empty;
    var eq_ok = true;
    var range_cs: [2]?engine_mod.RangeCorr = @splat(null);
    var range_n: u8 = 0;
    if (sub.where) |w| {
        eq_ok = engine_mod.splitCorrelated(alloc, w, allowed, &outer_keys, &inner_items, &preds, &range_cs, &range_n) catch false;
    }
    if (!eq_ok) {
        if (in_operand == null or sub.items.len != 1) return false;
        var inner_r: ?*sql.Expr = null;
        var outer_r: ?*sql.Expr = null;
        var rop: ?sql.BinOp = null;
        var rpreds = std.ArrayList(*sql.Expr).empty;
        if (sub.where) |w| {
            const ok2 = engine_mod.splitRangeCorrelated(alloc, w, allowed, &inner_r, &outer_r, &rop, &rpreds) catch false;
            if (!ok2) return false;
        }
        if (inner_r == null or outer_r == null or rop == null) return false;
        var sub2 = sub.*;
        sub2.items = try alloc.alloc(sql.SelectItem, 2);
        sub2.items[0] = .{ .expr = sub.items[0].expr, .alias = null };
        sub2.items[1] = .{ .expr = inner_r.?, .alias = null };
        sub2.where = try engine_mod.andAll(alloc, rpreds.items);
        sub2.order_by = &.{};
        sub2.limit = null;
        sub2.offset = null;
        sub2.distinct = false;
        const res = try self.execSelect(alloc, &sub2, false);
        var acc = engine_mod.RangeAcc.init(alloc);
        defer acc.deinit(alloc);
        var has_null = false;
        for (res.rows) |r| {
            if (r[0] == .null) {
                has_null = true;
                continue;
            }
            if (r[1] == .null) continue;
            const kstr = try engine_mod.fmtKey(alloc, r[0]);
            switch (r[1]) {
                .int => |i| acc.addNum(alloc, kstr, @floatFromInt(i)),
                .uint => |i| acc.addNum(alloc, kstr, @floatFromInt(i)),
                .float => |f| if (!std.math.isNan(f)) acc.addNum(alloc, kstr, f),
                .boolean => |b| acc.addNum(alloc, kstr, @floatFromInt(@intFromBool(b))),
                .text => |tv2| acc.addStr(alloc, kstr, tv2),
                .null => {},
            }
        }
        try engine_mod.bindExpr(outer_r.?, cols);
        const mp = self.materializeRangeMap(&acc, self.gpa) orelse return false;
        try self.corrList().append(std.heap.page_allocator, .{
            .expr = e,
            .keys = &.{},
            .set = std.StringHashMap(void).init(self.gpa),
            .negated = negated,
            .for_in = for_in,
            .has_null = has_null,
            .range_map = mp,
            .range_keys = .{ outer_r.?, null },
            .range_ops = .{ rop.?, .ge },
            .range_n = 1,
            .operand = in_operand.?,
        });
        return true;
    }
    if (outer_keys.items.len == 0) return false;
    if (range_n == 2 and engine_mod.exprHash(range_cs[0].?.inner) != engine_mod.exprHash(range_cs[1].?.inner)) return false;
    const nkeys = inner_items.items.len;
    const nproj = nkeys + (if (range_n > 0) @as(usize, 1) else 0);
    var sub2 = sub.*;
    sub2.items = try alloc.alloc(sql.SelectItem, nproj);
    for (inner_items.items, 0..) |it, i| sub2.items[i] = .{ .expr = it, .alias = null };
    if (range_n > 0) sub2.items[nkeys] = .{ .expr = range_cs[0].?.inner, .alias = null };
    sub2.where = try engine_mod.andAll(alloc, preds.items);
    sub2.order_by = &.{};
    sub2.limit = null;
    sub2.offset = null;
    sub2.distinct = false;
    const res = try self.execSelect(alloc, &sub2, false);
    var set = std.StringHashMap(void).init(self.gpa);
    var has_null = false;
    var acc = engine_mod.RangeAcc.init(alloc);
    defer acc.deinit(alloc);
    var rmap: ?*std.StringHashMap(engine_mod.RangeBound) = null;
    for (res.rows) |r| {
        var key = std.ArrayList(u8).empty;
        defer key.deinit(alloc);
        var any_null = false;
        for (r) |v| {
            if (v == .null) any_null = true;
        }
        if (any_null) {
            has_null = true;
            continue;
        }
        for (r[0..nkeys], 0..) |v, i| {
            if (i > 0) try key.append(alloc, 0x1f);
            try key.appendSlice(alloc, try engine_mod.fmtKey(alloc, v));
        }
        if (range_n > 0) {
            switch (r[nkeys]) {
                .int => |i| acc.addNum(alloc, key.items, @floatFromInt(i)),
                .uint => |i| acc.addNum(alloc, key.items, @floatFromInt(i)),
                .float => |f| if (!std.math.isNan(f)) acc.addNum(alloc, key.items, f),
                .boolean => |b| acc.addNum(alloc, key.items, @floatFromInt(@intFromBool(b))),
                .text => |tv2| acc.addStr(alloc, key.items, tv2),
                .null => {},
            }
        } else {
            const gop = try set.getOrPut(key.items);
            if (!gop.found_existing) gop.key_ptr.* = try self.gpa.dupe(u8, key.items);
        }
    }
    if (range_n > 0) rmap = self.materializeRangeMap(&acc, self.gpa) orelse return false;
    for (outer_keys.items) |k| try engine_mod.bindExpr(k, cols);
    {
        var ri: usize = 0;
        while (ri < range_n) : (ri += 1) try engine_mod.bindExpr(range_cs[ri].?.outer, cols);
    }
    try self.corrList().append(std.heap.page_allocator, .{
        .expr = e,
        .keys = try outer_keys.toOwnedSlice(alloc),
        .set = set,
        .negated = negated,
        .for_in = for_in,
        .has_null = has_null,
        .range_map = rmap,
        .range_keys = .{ if (range_n > 0) range_cs[0].?.outer else null, if (range_n > 1) range_cs[1].?.outer else null },
        .range_ops = .{ if (range_n > 0) range_cs[0].?.op else .ge, if (range_n > 1) range_cs[1].?.op else .ge },
        .range_n = range_n,
        .operand = null,
    });
    return true;
}
pub fn corrMatch(self: *Engine, alloc: std.mem.Allocator, cp: *const engine_mod.CorrPlan, row: ?[]Value, cols: []Column, group: ?[]const []Value) EngineError!bool {
    if (cp.range_map) |rm| {
        var kbuf = std.ArrayList(u8).empty;
        defer kbuf.deinit(alloc);
        if (cp.keys.len > 0) {
            for (cp.keys, 0..) |k, i| {
                const v = try self.eval(alloc, k, row, cols, group);
                if (v == .null) return false;
                if (i > 0) try kbuf.append(alloc, 0x1f);
                try kbuf.appendSlice(alloc, try engine_mod.fmtKey(alloc, v));
            }
        } else {
            const v = try self.eval(alloc, cp.operand.?, row, cols, group);
            if (v == .null) return false;
            try kbuf.appendSlice(alloc, try engine_mod.fmtKey(alloc, v));
        }
        const bound = rm.get(kbuf.items) orelse {
            if (cp.for_in and cp.negated and cp.has_null) return false;
            return cp.negated;
        };
        if (bound.is_str) {
            var has_lo = false;
            var lo_s: []const u8 = &.{};
            var lo_strict = false;
            var has_hi = false;
            var hi_s: []const u8 = &.{};
            var hi_strict = false;
            var ri: usize = 0;
            while (ri < cp.range_n) : (ri += 1) {
                const rk = cp.range_keys[ri] orelse return false;
                const ko = try self.eval(alloc, rk, row, cols, group);
                if (ko == .null) return false;
                if (ko != .text) return false;
                const sv = ko.text;
                switch (cp.range_ops[ri]) {
                    .ge, .gt => {
                        const strict = cp.range_ops[ri] == .gt;
                        if (!has_lo) {
                            has_lo = true;
                            lo_s = sv;
                            lo_strict = strict;
                        } else switch (std.mem.order(u8, sv, lo_s)) {
                            .gt => {
                                lo_s = sv;
                                lo_strict = strict;
                            },
                            .eq => lo_strict = lo_strict or strict,
                            .lt => {},
                        }
                    },
                    .le, .lt => {
                        const strict = cp.range_ops[ri] == .lt;
                        if (!has_hi) {
                            has_hi = true;
                            hi_s = sv;
                            hi_strict = strict;
                        } else switch (std.mem.order(u8, sv, hi_s)) {
                            .lt => {
                                hi_s = sv;
                                hi_strict = strict;
                            },
                            .eq => hi_strict = hi_strict or strict,
                            .gt => {},
                        }
                    },
                    else => return false,
                }
            }
            const sh_hit = bound.hitsStrRange(has_lo, lo_s, lo_strict, has_hi, hi_s, hi_strict);
            if (cp.for_in and cp.negated and cp.has_null and !sh_hit) return false;
            return if (cp.negated) !sh_hit else sh_hit;
        }
        var lower: f64 = -std.math.inf(f64);
        var lower_strict = false;
        var upper: f64 = std.math.inf(f64);
        var upper_strict = false;
        var ri: usize = 0;
        while (ri < cp.range_n) : (ri += 1) {
            const rk = cp.range_keys[ri] orelse return false;
            const ko = try self.eval(alloc, rk, row, cols, group);
            if (ko == .null) return false;
            const kv: f64 = switch (ko) {
                .int => |i| @floatFromInt(i),
                .float => |f| f,
                .boolean => |b| @floatFromInt(@intFromBool(b)),
                else => return false,
            };
            switch (cp.range_ops[ri]) {
                .ge, .gt => {
                    const strict = cp.range_ops[ri] == .gt;
                    if (kv > lower) {
                        lower = kv;
                        lower_strict = strict;
                    } else if (kv == lower) {
                        lower_strict = lower_strict or strict;
                    }
                },
                .le, .lt => {
                    const strict = cp.range_ops[ri] == .lt;
                    if (kv < upper) {
                        upper = kv;
                        upper_strict = strict;
                    } else if (kv == upper) {
                        upper_strict = upper_strict or strict;
                    }
                },
                else => return false,
            }
        }
        const hit = bound.hits(lower, lower_strict, upper, upper_strict);
        if (cp.for_in and cp.negated and cp.has_null and !hit) return false;
        return if (cp.negated) !hit else hit;
    }
    var key = std.ArrayList(u8).empty;
    defer key.deinit(alloc);
    var any_null = false;
    for (cp.keys, 0..) |k, i| {
        const v = try self.eval(alloc, k, row, cols, group);
        if (v == .null) any_null = true;
        if (i > 0) try key.append(alloc, 0x1f);
        if (v != .null) try key.appendSlice(alloc, try formatValue(alloc, v));
    }
    if (any_null) return if (cp.for_in) false else !cp.negated;
    const has = cp.set.contains(key.items);
    if (cp.for_in and cp.negated and cp.has_null and !has) return false;
    return if (cp.negated) !has else has;
}
pub fn clearSubqueries(self: *Engine, sets_base: usize, exists_base: usize) void {
    while (self.sqs().items.len > sets_base) {
        var si = self.sqs().pop().?;
        var it = si.set.keyIterator();
        while (it.next()) |k| self.gpa.free(k.*);
        si.set.deinit();
    }
    while (self.sqe().items.len > exists_base) _ = self.sqe().pop();
    while (self.corrList().items.len > 0) {
        var cp = self.corrList().pop().?;
        var it = cp.set.keyIterator();
        while (it.next()) |k| self.gpa.free(k.*);
        cp.set.deinit();
        if (cp.range_map) |m0| {
            var kit = m0.iterator();
            while (kit.next()) |e| {
                if (e.value_ptr.keys.len > 0) self.gpa.free(@constCast(e.value_ptr.keys));
                if (e.value_ptr.skeys.len > 0) {
                    for (e.value_ptr.skeys) |sk| self.gpa.free(@constCast(sk));
                    self.gpa.free(@constCast(e.value_ptr.skeys));
                }
                if (e.value_ptr.is_str) {
                    self.gpa.free(@constCast(e.value_ptr.slo));
                    self.gpa.free(@constCast(e.value_ptr.shi));
                }
                self.gpa.free(e.key_ptr.*);
            }
            m0.deinit();
            self.gpa.destroy(m0);
        }
    }
}
pub fn infoSchemaTable(self: *Engine, name: []const u8) ?*Table {
    var lb: [128]u8 = undefined;
    const nl = std.ascii.lowerString(lb[0..@min(name.len, lb.len)], name[0..@min(name.len, lb.len)]);
    if (std.ascii.eqlIgnoreCase(nl, "pg_tables") or std.ascii.eqlIgnoreCase(nl, "pg_catalog.pg_tables")) {
        if (self.info_tables.get(nl)) |t| return t;
        const defs_pgt = [_]sql.ColumnDef{
            .{ .name = "schemaname", .type_name = "text" }, .{ .name = "tablename", .type_name = "text" },
            .{ .name = "tableowner", .type_name = "text" }, .{ .name = "tablespace", .type_name = "text" },
            .{ .name = "hasindexes", .type_name = "bool" }, .{ .name = "hasrules", .type_name = "bool" },
            .{ .name = "hastriggers", .type_name = "bool" }, .{ .name = "rowsecurity", .type_name = "bool" },
        };
        const t = Table.create(self.gpa, name, &defs_pgt) catch return null;
        var it = self.tables.iterator();
        while (it.next()) |e| {
            const tt = e.value_ptr.*;
            const base_name = stripSchema(tt.name);
            if (std.mem.startsWith(u8, base_name, "pg_") or std.mem.startsWith(u8, base_name, "__")) continue;
            // Tables created by an in-doubt prepared transaction are hidden from
            // find()/SELECT/INSERT; the catalog views must hide them too or GORM's
            // HasTable() believes the table exists and skips CREATE TABLE.
            if (tt.created_by != 0 and self.isPreparedTx(tt.created_by)) continue;
            const schema = if (std.mem.lastIndexOfScalar(u8, tt.name, '.')) |d| tt.name[0..d] else "public";
            _ = engine_mod.appendStoredRow(self.gpa, t, &.{
                .{ .text = schema }, .{ .text = base_name }, .{ .text = "zhdb" }, .{ .text = "" },
                .{ .boolean = false }, .{ .boolean = false }, .{ .boolean = false }, .{ .boolean = false },
            }) catch continue;
        }
        const key = self.gpa.dupe(u8, nl) catch return t;
        self.info_tables.put(key, t) catch {};
        return t;
    }
    if (!std.mem.startsWith(u8, nl, "information_schema.")) return null;
    if (self.info_tables.get(nl)) |t| return t;
    const base = nl["information_schema.".len..];
    const defs_tables = [_]sql.ColumnDef{
        .{ .name = "table_schema", .type_name = "text" }, .{ .name = "table_name", .type_name = "text" }, .{ .name = "table_type", .type_name = "text" },
    };
    const defs_columns = [_]sql.ColumnDef{
        .{ .name = "table_schema", .type_name = "text" },          .{ .name = "table_name", .type_name = "text" },
        .{ .name = "column_name", .type_name = "text" },           .{ .name = "ordinal_position", .type_name = "int" },
        .{ .name = "column_default", .type_name = "text" },        .{ .name = "is_nullable", .type_name = "text" },
        .{ .name = "data_type", .type_name = "text" },             .{ .name = "udt_name", .type_name = "text" },
        .{ .name = "character_maximum_length", .type_name = "int" }, .{ .name = "numeric_precision", .type_name = "int" },
        .{ .name = "numeric_scale", .type_name = "int" }, .{ .name = "table_catalog", .type_name = "text" },
        .{ .name = "numeric_precision_radix", .type_name = "int" },
        .{ .name = "datetime_precision", .type_name = "int" }, .{ .name = "identity_increment", .type_name = "text" },
    };
    const defs_schemata = [_]sql.ColumnDef{
        .{ .name = "catalog_name", .type_name = "text" }, .{ .name = "schema_name", .type_name = "text" }, .{ .name = "schema_owner", .type_name = "text" },
    };
    const defs_cons = [_]sql.ColumnDef{
        .{ .name = "constraint_catalog", .type_name = "text" }, .{ .name = "constraint_schema", .type_name = "text" },
        .{ .name = "constraint_name", .type_name = "text" },    .{ .name = "table_catalog", .type_name = "text" },
        .{ .name = "table_schema", .type_name = "text" },       .{ .name = "table_name", .type_name = "text" },
        .{ .name = "constraint_type", .type_name = "text" },
    };
    const defs_ccu = [_]sql.ColumnDef{
        .{ .name = "constraint_catalog", .type_name = "text" }, .{ .name = "constraint_schema", .type_name = "text" },
        .{ .name = "constraint_name", .type_name = "text" },    .{ .name = "table_catalog", .type_name = "text" },
        .{ .name = "table_schema", .type_name = "text" },       .{ .name = "table_name", .type_name = "text" },
        .{ .name = "column_name", .type_name = "text" },
    };
    const defs_kcu = [_]sql.ColumnDef{
        .{ .name = "table_schema", .type_name = "text" }, .{ .name = "table_name", .type_name = "text" },
        .{ .name = "column_name", .type_name = "text" },  .{ .name = "ordinal_position", .type_name = "int" },
    };
    const defs_stats = [_]sql.ColumnDef{
        .{ .name = "table_schema", .type_name = "text" }, .{ .name = "table_name", .type_name = "text" }, .{ .name = "index_name", .type_name = "text" },
    };
    const defs: ?[]const sql.ColumnDef = if (std.mem.eql(u8, base, "tables")) &defs_tables else if (std.mem.eql(u8, base, "columns")) &defs_columns else if (std.mem.eql(u8, base, "schemata")) &defs_schemata else if (std.mem.eql(u8, base, "table_constraints")) &defs_cons else if (std.mem.eql(u8, base, "key_column_usage")) &defs_kcu else if (std.mem.eql(u8, base, "statistics")) &defs_stats else if (std.mem.eql(u8, base, "constraint_column_usage")) &defs_ccu else null;
    const dd = defs orelse return null;
    const t = Table.create(self.gpa, name, dd) catch return null;
    if (std.mem.eql(u8, base, "tables") or std.mem.eql(u8, base, "columns")) {
        var it = self.tables.iterator();
        while (it.next()) |e| {
            const tt = e.value_ptr.*;
            const base_name = stripSchema(tt.name);
            if (std.mem.startsWith(u8, base_name, "pg_") or std.mem.startsWith(u8, base_name, "__")) continue;
            // See pg_tables above: in-doubt prepared-transaction tables are not
            // visible to find(), so they must not be listed here either.
            if (tt.created_by != 0 and self.isPreparedTx(tt.created_by)) continue;
            const schema = if (std.mem.lastIndexOfScalar(u8, tt.name, '.')) |d| tt.name[0..d] else "public";
            if (std.mem.eql(u8, base, "tables")) {
                _ = engine_mod.appendStoredRow(self.gpa, t, &.{ .{ .text = schema }, .{ .text = base_name }, .{ .text = "BASE TABLE" } }) catch continue;
            } else {
                for (tt.cols, 0..) |c, ci| {
                    const tn = if (c.type_name.len > 0) c.type_name else engine_mod.typeName(c.ty);
                    _ = engine_mod.appendStoredRow(self.gpa, t, &.{ .{ .text = schema }, .{ .text = base_name }, .{ .text = c.name }, .{ .int = @intCast(ci + 1) }, if (c.default_text.len > 0) .{ .text = c.default_text } else .null, .{ .text = if (c.not_null) "NO" else "YES" }, .{ .text = tn }, .{ .text = tn }, if (c.max_len > 0) .{ .int = c.max_len } else .null, .null, .null, .{ .text = "postgres" } }) catch continue;
                }
            }
        }
    }
    const key = self.gpa.dupe(u8, nl) catch return t;
    self.info_tables.put(key, t) catch {};
    return t;
}
pub fn eval(self: *Engine, alloc: std.mem.Allocator, e: *sql.Expr, row: ?[]Value, cols: []Column, group: ?[]const []Value) EngineError!Value {
    switch (e.*) {
        .column_idx => |ci| {
            if (row) |r| {
                if (ci.idx < r.len) {
                    if (ci.idx < cols.len and cols[ci.idx].collation.len > 0) {
                        var lb: [128]u8 = undefined;
                        const cl = cols[ci.idx].collation;
                        const low = std.ascii.lowerString(lb[0..@min(cl.len, lb.len)], cl[0..@min(cl.len, lb.len)]);
                        engine_mod.tls_coll = self.collations.get(low) orelse engine_mod.collationFlavorName(low);
                    }
                    return r[ci.idx];
                }
            }
            return Value.null;
        },
        .int => |v| return .{ .int = v },
        .float => |v| return .{ .float = v },
        .row => return .null,
        .param => |x| {
            if (engine_mod.tls_params) |ps| {
                if (x >= 1 and x <= ps.len) return ps[x - 1];
            }
            return .null;
        },
        .prefix_op => |x| {
            const av = try self.eval(alloc, x.operand, row, cols, group);
            const args = try alloc.alloc(Value, 1);
            args[0] = av;
            return engine_mod.scalarFunc(alloc, "factorial", args);
        },
        .scalar_sub => |x| {
            const saved_or = engine_mod.tls_outer_row;
            const saved_oc = engine_mod.tls_outer_cols;
            engine_mod.tls_outer_row = row;
            engine_mod.tls_outer_cols = cols;
            defer {
                engine_mod.tls_outer_row = saved_or;
                engine_mod.tls_outer_cols = saved_oc;
            }
            const sub_res = self.execSelect(alloc, x.sub, false) catch return .null;
            if (sub_res.rows.len > 0 and sub_res.rows[0].len > 0) return sub_res.rows[0][0];
            return .null;
        },
        .field => |x| {
            if (x.base.* == .param and engine_mod.tls_row_arg != null) {
                if (findColSlice(engine_mod.tls_row_arg_cols, x.name)) |ci| {
                    const rr = engine_mod.tls_row_arg.?;
                    if (ci < rr.len) return rr[ci];
                }
                return .null;
            }
            if (x.base.* == .call and (std.ascii.eqlIgnoreCase(x.base.call.name, "json_each") or std.ascii.eqlIgnoreCase(x.base.call.name, "jsonb_each")) and x.base.call.args.len > 0) {
                const av = try self.eval(alloc, x.base.call.args[0], row, cols, group);
                const txt = switch (av) {
                    .text => |t| t,
                    else => try formatValue(alloc, av),
                };
                var keys = std.ArrayList([]const u8).empty; defer keys.deinit(alloc);
                var vals = std.ArrayList([]const u8).empty; defer vals.deinit(alloc);
                json.objectSplit(alloc, txt, &keys, &vals) catch return .null;
                if (keys.items.len == 0) return .null;
                if (std.ascii.eqlIgnoreCase(x.name, "key")) return .{ .text = try alloc.dupe(u8, keys.items[0]) };
                if (std.ascii.eqlIgnoreCase(x.name, "value")) return .{ .text = try alloc.dupe(u8, vals.items[0]) };
            }
            _ = try self.eval(alloc, x.base, row, cols, group);
            return .null;
        },
        .at_local => |x| {
            const v = try self.eval(alloc, x.operand, row, cols, group);
            if (v != .text) return v;
            const p = switch (engine_mod.parseTimetzText(v.text, 6)) {
                .ok => |t| t,
                else => return v,
            };
            const off: i64 = @intCast(engine_mod.timetzZoneByName(self.timezone_buf[0..self.timezone_len], null) orelse 0);
            const local = @mod(engine_mod.timetzUtcUs(p) + off * 60_000_000, 86_400_000_000);
            return .{ .text = try engine_mod.formatTimetz(alloc, local, @intCast(off), 6) };
        },
        .at_zone => |x| {
            const v = try self.eval(alloc, x.operand, row, cols, group);
            const zv = try self.eval(alloc, x.zone, row, cols, group);
            if (v != .text) return v;
            const p = switch (engine_mod.parseTimetzText(v.text, 6)) {
                .ok => |t| t,
                else => return v,
            };
            const ztext = switch (zv) {
                .text => |t| t,
                else => try formatValue(alloc, zv),
            };
            var off: i64 = 0;
            const ztrim = std.mem.trim(u8, ztext, " \t\r\n");
            if (std.mem.indexOfScalar(u8, ztrim, ':') != null and std.mem.indexOfScalar(u8, ztrim, ' ') == null and
                (std.mem.indexOfScalar(u8, ztrim, '+') == null and std.mem.indexOfScalar(u8, ztrim, '-') == null))
            {
                switch (engine_mod.parseIntervalSecs(ztrim)) {
                    .secs => |secs| off = @intFromFloat(@round(secs / 60.0)),
                    else => {},
                }
            } else if (std.ascii.startsWithIgnoreCase(ztrim, "UTC") or std.ascii.startsWithIgnoreCase(ztrim, "GMT")) {
                if (ztrim.len > 3 and (ztrim[3] == '+' or ztrim[3] == '-')) {
                    const sign: i64 = if (ztrim[3] == '-') 1 else -1;
                    var mm: i64 = 0;
                    var rest2 = ztrim[4..];
                    if (std.mem.indexOfScalar(u8, rest2, ':')) |c2| {
                        const hh = std.fmt.parseInt(i64, rest2[0..c2], 10) catch 0;
                        mm = std.fmt.parseInt(i64, rest2[c2 + 1 ..], 10) catch 0;
                        off = sign * (hh * 60 + mm);
                    } else {
                        _ = &rest2;
                        const hh = std.fmt.parseInt(i64, ztrim[4..], 10) catch 0;
                        off = sign * hh * 60;
                    }
                } else off = 0;
            } else {
                off = engine_mod.timetzZoneByName(ztrim, null) orelse 0;
            }
            const local = @mod(engine_mod.timetzUtcUs(p) + off * 60_000_000, 86_400_000_000);
            return .{ .text = try engine_mod.formatTimetz(alloc, local, @intCast(off), 6) };
        },
        .string => |s| return .{ .text = s },
        .null_lit => return .null,
        .star, .star_table => return .null,
        .column => |name| {
            const idx = findColSlice(cols, name);
            if (idx == null) {
                if (engine_mod.tls_outer_row) |orow| if (findColSlice(engine_mod.tls_outer_cols, name)) |oi| if (oi < orow.len) return orow[oi];
            }
            if (row) |r| {
                if (idx) |ci| {
                    if (ci < r.len) {
                        if (cols[ci].collation.len > 0) {
                            var lb: [128]u8 = undefined;
                            const low = std.ascii.lowerString(lb[0..@min(cols[ci].collation.len, lb.len)], cols[ci].collation[0..@min(cols[ci].collation.len, lb.len)]);
                            engine_mod.tls_coll = self.collations.get(low) orelse engine_mod.collationFlavorName(low);
                        }
                        return r[ci];
                    }
                }
                return error.UnknownColumn;
            }
            return Value.null;
        },
        .negate => |op| {
            const v = try self.eval(alloc, op, row, cols, group);
            if (v == .int) {
                const bits = exprIntBits(op, cols);
                if ((bits == 8 and v.int == std.math.minInt(i64)) or (bits == 4 and v.int == std.math.minInt(i32)) or (bits == 2 and v.int == std.math.minInt(i16))) {
                    return if (bits == 8) error.BigintOutOfRange else if (bits == 4) error.IntegerOutOfRange else error.SmallintOutOfRange;
                }
            }
            return switch (v) {
                .int => |x| .{ .int = -x },
                .float => |x| .{ .float = -x },
                .text => |t| blk: {
                    var d = engine_mod.parseDec(t) orelse break :blk .null;
                    d.neg = !d.neg;
                    break :blk .{ .text = try engine_mod.decText(alloc, d) };
                },
                else => .null,
            };
        },
        .bitnot => |op| {
            const v = try self.eval(alloc, op, row, cols, group);
            if (v == .text) {
                if (engine_mod.parseMacaddr(v.text)) |m0| {
                    var m = m0;
                    for (&m) |*b| b.* = ~b.*;
                    return .{ .text = try engine_mod.formatMacaddr(alloc, m) };
                }
                if (engine_mod.parseMacaddr8(v.text)) |m80| {
                    var m8 = m80;
                    for (&m8) |*b| b.* = ~b.*;
                    return .{ .text = try engine_mod.formatMacaddr8(alloc, m8) };
                }
            }
            return switch (v) {
                .int => |x| .{ .int = ~x },
                else => .null,
            };
        },
        .not => |op| {
            const v = try self.eval(alloc, op, row, cols, group);
            if (v == .null) return .null;
            return .{ .boolean = !engine_mod.truthy(v) };
        },
        .binary => |b| {
            if (b.rhs.* == .call and (std.ascii.eqlIgnoreCase(b.rhs.call.name, "any") or std.ascii.eqlIgnoreCase(b.rhs.call.name, "all") or std.ascii.eqlIgnoreCase(b.rhs.call.name, "some")) and b.rhs.call.args.len == 1) {
                const lv0 = try self.eval(alloc, b.lhs, row, cols, group);
                if (lv0 == .null) return .null;
                const arrv = try self.eval(alloc, b.rhs.call.args[0], row, cols, group);
                const atxt = switch (arrv) {
                    .text => |t| t,
                    else => try formatValue(alloc, arrv),
                };
                const elems = try engine_mod.arrayElemValues(alloc, atxt);
                const is_all = std.ascii.eqlIgnoreCase(b.rhs.call.name, "all");
                var any_hit = false;
                var any_null = false;
                for (elems) |el| {
                    if (el == .null) {
                        any_null = true;
                        continue;
                    }
                    const rv0 = try engine_mod.applyBinary(alloc, b.op, lv0, el);
                    if (rv0 == .boolean and rv0.boolean) any_hit = true;
                }
                if (is_all) {
                    for (elems) |el| {
                        if (el == .null) continue;
                        const rv0 = try engine_mod.applyBinary(alloc, b.op, lv0, el);
                        if (!(rv0 == .boolean and rv0.boolean)) return .{ .boolean = false };
                    }
                    return if (any_null) .null else .{ .boolean = true };
                }
                if (any_hit) return .{ .boolean = true };
                if (any_null) return .null;
                return .{ .boolean = false };
            }
            if (b.op == .concat) {
                const lnl = b.lhs.* == .call and std.ascii.eqlIgnoreCase(b.lhs.call.name, "__numlit");
                const rnl = b.rhs.* == .call and std.ascii.eqlIgnoreCase(b.rhs.call.name, "__numlit");
                if ((lnl and b.rhs.* == .int) or (rnl and b.lhs.* == .int)) {
                    const msg = if (lnl) "operator does not exist: numeric || integer" else "operator does not exist: integer || numeric";
                    setDiag("{s}\nHINT:  No operator matches the given name and argument types. You might need to add explicit type casts.", .{msg});
                    return error.RawDdlError;
                }
                const lt0 = self.concatTypeName(b.lhs, cols);
                const rt0 = self.concatTypeName(b.rhs, cols);
                if (lt0 != null and rt0 != null) {
                    var lb: [64]u8 = undefined;
                    var rb: [64]u8 = undefined;
                    const lt = std.ascii.lowerString(lb[0..@min(lt0.?.len, lb.len)], lt0.?[0..@min(lt0.?.len, lb.len)]);
                    const rt = std.ascii.lowerString(rb[0..@min(rt0.?.len, rb.len)], rt0.?[0..@min(rt0.?.len, rb.len)]);
                    const lok = std.mem.indexOf(u8, lt, "text") != null or std.mem.indexOf(u8, lt, "char") != null or
                        std.mem.indexOf(u8, lt, "name") != null or std.mem.indexOf(u8, lt, "[]") != null;
                    const rok = std.mem.indexOf(u8, rt, "text") != null or std.mem.indexOf(u8, rt, "char") != null or
                        std.mem.indexOf(u8, rt, "name") != null or std.mem.indexOf(u8, rt, "[]") != null;
                    if (!lok and !rok) {
                        setDiag("operator does not exist: {s} || {s}\nHINT:  No operator matches the given name and argument types. You might need to add explicit type casts.", .{ lt0.?, rt0.? });
                        return error.RawDdlError;
                    }
                }
            }
            if (b.lhs.* == .row and b.rhs.* == .row) {
                const lrow = b.lhs.row;
                const rrow = b.rhs.row;
                const nmin = @min(lrow.len, rrow.len);
                var ci2: usize = 0;
                while (ci2 < nmin) : (ci2 += 1) {
                    const av = try self.eval(alloc, lrow[ci2], row, cols, group);
                    const bv = try self.eval(alloc, rrow[ci2], row, cols, group);
                    if (av == .null or bv == .null) return .null;
                    const ord = Value.order(av, bv);
                    if (ord == .eq) continue;
                    return .{ .boolean = switch (b.op) {
                        .lt, .le => ord == .lt,
                        .gt, .ge => ord == .gt,
                        .eq => false,
                        .neq => true,
                        else => false,
                    } };
                }
                return .{ .boolean = switch (b.op) {
                    .lt, .gt, .neq => false,
                    else => true,
                } };
            }
            const l = try self.eval(alloc, b.lhs, row, cols, group);
            const r = try self.eval(alloc, b.rhs, row, cols, group);
            var lv = l;
            var rv = r;
            if ((b.op == .lt or b.op == .le or b.op == .gt or b.op == .ge) and engine_mod.isXidCast(b.lhs) and engine_mod.isXidCast(b.rhs)) {
                const sym: []const u8 = switch (b.op) {
                    .lt => "<",
                    .le => "<=",
                    .gt => ">",
                    .ge => ">=",
                    else => "",
                };
                setDiag("operator does not exist: xid {s} xid\nHINT:  No operator matches the given name and argument types. You might need to add explicit type casts.", .{sym});
                return error.RawDdlError;
            }
            if ((b.op == .eq or b.op == .neq or b.op == .lt or b.op == .gt or b.op == .le or b.op == .ge) and cols.len > 0) {
                if (r == .text and engine_mod.exprIsNameColumn(b.lhs, cols)) {
                    rv = .{ .text = r.text[0..@min(r.text.len, 63)] };
                } else if (l == .text and engine_mod.exprIsNameColumn(b.rhs, cols)) {
                    lv = .{ .text = l.text[0..@min(l.text.len, 63)] };
                }
                if (r == .text and engine_mod.exprIsMacaddr8Column(b.lhs, cols)) {
                    if (engine_mod.parseMacaddr8(r.text)) |m| rv = .{ .text = try engine_mod.formatMacaddr8(alloc, m) };
                } else if (l == .text and engine_mod.exprIsMacaddr8Column(b.rhs, cols)) {
                    if (engine_mod.parseMacaddr8(l.text)) |m| lv = .{ .text = try engine_mod.formatMacaddr8(alloc, m) };
                }
            }
            const ltimetz = engine_mod.exprIsTimetz(b.lhs, cols) or (l == .text and engine_mod.looksTimetzText(l.text) and engine_mod.exprIsTimetz(b.rhs, cols));
            const rtimetz = engine_mod.exprIsTimetz(b.rhs, cols) or (r == .text and engine_mod.looksTimetzText(r.text) and engine_mod.exprIsTimetz(b.lhs, cols));
            if ((b.op == .eq or b.op == .neq or b.op == .lt or b.op == .gt or b.op == .le or b.op == .ge) and l == .text and r == .text and (ltimetz or rtimetz)) {
                const pa = switch (engine_mod.parseTimetzText(l.text, 6)) {
                    .ok => |tt| tt,
                    else => null,
                };
                const pb = switch (engine_mod.parseTimetzText(r.text, 6)) {
                    .ok => |tt| tt,
                    else => null,
                };
                if (pa) |a| {
                    if (pb) |c2| {
                        const ord = std.math.order(engine_mod.timetzUtcUs(a), engine_mod.timetzUtcUs(c2));
                        return .{ .boolean = switch (b.op) {
                            .eq => ord == .eq,
                            .neq => ord != .eq,
                            .lt => ord == .lt,
                            .gt => ord == .gt,
                            .le => ord != .gt,
                            .ge => ord != .lt,
                            else => unreachable,
                        } };
                    }
                }
            }
            if (b.op == .add and ltimetz and rtimetz) {
                setDiag("operator does not exist: time with time zone + time with time zone\nHINT:  No operator matches the given name and argument types. You might need to add explicit type casts.", .{});
                return error.TimeOperatorNotUnique;
            }
            const llsn = engine_mod.exprIsPgLsn(b.lhs, cols) or (l == .text and engine_mod.parsePgLsn(l.text) != null and engine_mod.exprIsPgLsn(b.rhs, cols));
            const rlsn = engine_mod.exprIsPgLsn(b.rhs, cols) or (r == .text and engine_mod.parsePgLsn(r.text) != null and engine_mod.exprIsPgLsn(b.lhs, cols));
            if ((b.op == .eq or b.op == .neq or b.op == .lt or b.op == .gt or b.op == .le or b.op == .ge) and l == .text and r == .text and (llsn or rlsn)) {
                if (engine_mod.parsePgLsn(l.text)) |a| {
                    if (engine_mod.parsePgLsn(r.text)) |c2| {
                        const ord = std.math.order(a, c2);
                        return .{ .boolean = switch (b.op) {
                            .eq => ord == .eq,
                            .neq => ord != .eq,
                            .lt => ord == .lt,
                            .gt => ord == .gt,
                            .le => ord != .gt,
                            .ge => ord != .lt,
                            else => unreachable,
                        } };
                    }
                }
            }
            if (b.op == .sub and l == .text and r == .text and llsn and rlsn) {
                if (engine_mod.parsePgLsn(l.text)) |a| {
                    if (engine_mod.parsePgLsn(r.text)) |c2| {
                        const diff: i128 = @as(i128, a) - @as(i128, c2);
                        return .{ .text = try std.fmt.allocPrint(alloc, "{d}", .{diff}) };
                    }
                }
            }
            if (b.op == .add or b.op == .sub) {
                const is_sub = b.op == .sub;
                if (llsn and !rlsn) {
                    if (engine_mod.parsePgLsn(l.text)) |a| {
                        const nm = switch (r) {
                            .text => |t| t,
                            .int => |x| try std.fmt.allocPrint(alloc, "{d}", .{x}),
                            else => "",
                        };
                        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, nm, " "), "NaN")) {
                            setDiag("cannot {s} NaN {s} pg_lsn", .{ if (is_sub) "subtract" else "add", if (is_sub) "from" else "to" });
                            return error.InvalidPgLsn;
                        }
                        if (engine_mod.lsnNumericDelta(nm)) |d| {
                            const signed: i128 = if (is_sub) @as(i128, a) - d else @as(i128, a) + d;
                            if (signed < 0 or signed > std.math.maxInt(u64)) {
                                setDiag("pg_lsn out of range", .{});
                                return error.PgLsnOutOfRange;
                            }
                            return .{ .text = try engine_mod.formatPgLsn(alloc, @intCast(signed)) };
                        }
                    }
                } else if (rlsn and !llsn and !is_sub) {
                    if (engine_mod.parsePgLsn(r.text)) |a| {
                        const nm = switch (l) {
                            .text => |t| t,
                            .int => |x| try std.fmt.allocPrint(alloc, "{d}", .{x}),
                            else => "",
                        };
                        if (engine_mod.lsnNumericDelta(nm)) |d| {
                            const signed: i128 = @as(i128, a) + d;
                            if (signed < 0 or signed > std.math.maxInt(u64)) {
                                setDiag("pg_lsn out of range", .{});
                                return error.PgLsnOutOfRange;
                            }
                            return .{ .text = try engine_mod.formatPgLsn(alloc, @intCast(signed)) };
                        }
                    }
                }
            }
            if ((b.op == .eq or b.op == .neq or b.op == .lt or b.op == .gt or b.op == .le or b.op == .ge) and l == .text and r == .text and (engine_mod.exprIsUuid(b.lhs, cols) or engine_mod.exprIsUuid(b.rhs, cols))) {
                if (engine_mod.parseUuid(l.text)) |a| {
                    if (engine_mod.parseUuid(r.text)) |c2| {
                        const ord = std.mem.order(u8, &a, &c2);
                        return .{ .boolean = switch (b.op) {
                            .eq => ord == .eq,
                            .neq => ord != .eq,
                            .lt => ord == .lt,
                            .gt => ord == .gt,
                            .le => ord != .gt,
                            .ge => ord != .lt,
                            else => unreachable,
                        } };
                    }
                }
            }
            const lmoney = engine_mod.exprIsMoney(b.lhs, cols) or (l == .text and isMoneyText(l.text));
            const rmoney = engine_mod.exprIsMoney(b.rhs, cols) or (r == .text and isMoneyText(r.text));
            if ((b.op == .eq or b.op == .neq or b.op == .lt or b.op == .gt or b.op == .le or b.op == .ge) and l == .text and r == .text and lmoney and rmoney) {
                if (moneyCents(l)) |lc| {
                    if (moneyCents(r)) |rc| {
                        const ord = std.math.order(lc, rc);
                        return .{ .boolean = switch (b.op) {
                            .eq => ord == .eq,
                            .neq => ord != .eq,
                            .lt => ord == .lt,
                            .gt => ord == .gt,
                            .le => ord != .gt,
                            .ge => ord != .lt,
                            else => unreachable,
                        } };
                    }
                }
            }
            if ((b.op == .eq or b.op == .neq or b.op == .lt or b.op == .gt or b.op == .le or b.op == .ge) and l == .text and r == .text) {
                if (parseTimestampLoose(l.text)) |lt| {
                    if (parseTimestampLoose(r.text)) |rt| {
                        const ord = std.math.order(lt, rt);
                        return .{ .boolean = switch (b.op) {
                            .eq => ord == .eq,
                            .neq => ord != .eq,
                            .lt => ord == .lt,
                            .gt => ord == .gt,
                            .le => ord != .gt,
                            .ge => ord != .lt,
                            else => unreachable,
                        } };
                    }
                }
            }
            if (b.op == .add and l == .text and r == .text) {
                if (parseTimestampLoose(l.text)) |lt| {
                    switch (engine_mod.parseIntervalSecs(r.text)) {
                        .secs => |secs| return .{ .text = try formatTimestamp(alloc, lt + @as(i64, @intFromFloat(@round(secs)))) },
                        else => {},
                    }
                }
            }
            if (b.op == .add or b.op == .sub or b.op == .mul or b.op == .div) {
                if (try moneyArith(alloc, b.op, l, r, lmoney, rmoney)) |mv| return mv;
            }
            const arith0 = b.op == .add or b.op == .sub or b.op == .mul or b.op == .div or b.op == .mod;
            if (arith0 and l == .int and r == .int) {
                const bits0 = @max(exprIntBits(b.lhs, cols), exprIntBits(b.rhs, cols));
                if ((b.op == .div or b.op == .mod) and r.int == 0) return error.DivisionByZero;
                if (bits0 == 8) {
                    if ((b.op == .div or b.op == .mod) and l.int == std.math.minInt(i64) and r.int == -1) {
                        if (b.op == .div) return error.BigintOutOfRange;
                        return .{ .int = 0 };
                    }
                    const p: i128 = switch (b.op) {
                        .add => @as(i128, l.int) + @as(i128, r.int),
                        .sub => @as(i128, l.int) - @as(i128, r.int),
                        .mul => @as(i128, l.int) * @as(i128, r.int),
                        else => 0,
                    };
                    if (b.op == .add or b.op == .sub or b.op == .mul) {
                        if (p < std.math.minInt(i64) or p > std.math.maxInt(i64)) return error.BigintOutOfRange;
                        return .{ .int = @intCast(p) };
                    }
                }
            }
            const res = try engine_mod.applyBinary(alloc, b.op, lv, rv);
            const arith = b.op == .add or b.op == .sub or b.op == .mul or b.op == .div;
            if (arith and res == .int) {
                const bits = @max(exprIntBits(b.lhs, cols), exprIntBits(b.rhs, cols));
                if (bits == 2 and (res.int < -32768 or res.int > 32767)) return error.SmallintOutOfRange;
                if (bits == 4 and (res.int < -2147483648 or res.int > 2147483647)) return error.IntegerOutOfRange;
            }
            return res;
        },
        .is_null => |n| {
            const v = try self.eval(alloc, n.operand, row, cols, group);
            const is_null = v.isNull();
            return .{ .boolean = if (n.negated) !is_null else is_null };
        },
        .like => |l| {
            const v = try self.eval(alloc, l.operand, row, cols, group);
            const p = try self.eval(alloc, l.pattern, row, cols, group);
            if (v.isNull() or p.isNull()) return .null;
            const vs = try formatValue(alloc, v);
            const ps = try formatValue(alloc, p);
            const m = if (l.similar) similarMatch(alloc, vs, ps) else if (l.ci) likeMatchCiEscape(vs, ps, l.escape) else likeMatchEscape(vs, ps, l.escape);
            return .{ .boolean = if (l.negated) !m else m };
        },
        .in_list => |in| {
            const v = try self.eval(alloc, in.operand, row, cols, group);
            if (v == .null) return .null;
            var found = false;
            var has_null = false;
            for (in.items) |it| {
                const cand = try self.eval(alloc, it, row, cols, group);
                if (cand == .null) {
                    has_null = true;
                    continue;
                }
                const cv = if (v == .int and cand == .text) Value{ .int = std.fmt.parseInt(i64, std.mem.trim(u8, cand.text, " \t\r\n"), 10) catch 0 } else cand;
                if (Value.eql(v, cv)) {
                    found = true;
                    break;
                }
            }
            if (!found and has_null) return .null;
            return .{ .boolean = if (in.negated) !found else found };
        },
        .between => |bt| {
            const v = try self.eval(alloc, bt.operand, row, cols, group);
            const lo = try self.eval(alloc, bt.low, row, cols, group);
            const hi = try self.eval(alloc, bt.high, row, cols, group);
            if (v.isNull() or lo.isNull() or hi.isNull()) return .null;
            const ge = Value.order(v, lo) != .lt;
            const le = Value.order(v, hi) != .gt;
            const ok = ge and le;
            return .{ .boolean = if (bt.negated) !ok else ok };
        },
        .window => return .null,
        .ordered_agg => |w| {
            if (self.agg_ctx) |ctx| {
                for (ctx.exprs, 0..) |x, i| {
                    if (x == e or exprEqLoose(x, e)) return ctx.vals[i];
                }
            }
            _ = w;
            return .null;
        },
        .json_get => |x| {
            const v = try self.eval(alloc, x.operand, row, cols, group);
            const kv = try self.eval(alloc, x.key, row, cols, group);
            if (v != .text) return .null;
            var kb: [32]u8 = undefined;
            const ks = switch (kv) {
                .text => |t| t,
                .int => |n| std.fmt.bufPrint(&kb, "{d}", .{n}) catch return .null,
                .uint => |n| std.fmt.bufPrint(&kb, "{d}", .{n}) catch return .null,
                else => return .null,
            };
            return try jsonGet(alloc, v.text, ks, x.as_text, exprIsJsonb(x.operand, cols));
        },
        .subscript => |x| {
            const v = try self.eval(alloc, x.operand, row, cols, group);
            const iv = try self.eval(alloc, x.index, row, cols, group);
            if (v != .text or iv != .int) return .null;
            if (v.text.len > 0 and v.text[0] == '{') return .{ .text = arrayElement(v.text, iv.int) orelse return .null };
            const pt = parsePoint(v.text) orelse return .null;
            return switch (iv.int) {
                0 => .{ .float = pt[0] },
                1 => .{ .float = pt[1] },
                else => .null,
            };
        },
        .cast => |c| {
            if (std.ascii.eqlIgnoreCase(c.type_name, "regrole")) {
                const cv = try self.eval(alloc, c.operand, row, cols, group);
                const ctxt = switch (cv) {
                    .text => |x| x,
                    else => try formatValue(alloc, cv),
                };
                return try self.resolveReg(alloc, .role, ctxt, false);
            }
            if (std.mem.endsWith(u8, c.type_name, "[]")) {
                var nb: [64]u8 = undefined;
                const bl = c.type_name[0 .. c.type_name.len - 2];
                const bl2 = std.ascii.lowerString(nb[0..@min(bl.len, nb.len)], bl[0..@min(bl.len, nb.len)]);
                const keep_text = !std.mem.eql(u8, bl2, "name") and !std.mem.startsWith(u8, bl2, "char") and !std.mem.startsWith(u8, bl2, "varchar");
                if (keep_text) {
                    const av0 = try self.eval(alloc, c.operand, row, cols, group);
                    if (av0 == .null) return .null;
                    if (av0 == .text) return av0;
                    return .{ .text = try formatValue(alloc, av0) };
                }
            }
            if (std.ascii.eqlIgnoreCase(c.type_name, "text") and isWholeRowRef(c.operand, cols)) {
                if (row) |r| return .{ .text = try renderRowText(alloc, r, cols) };
                return .null;
            }
            const v = try self.eval(alloc, c.operand, row, cols, group);
            {
                var tlb: [128]u8 = undefined;
                const tl = std.ascii.lowerString(tlb[0..@min(c.type_name.len, tlb.len)], c.type_name[0..@min(c.type_name.len, tlb.len)]);
                if (self.base_types.contains(tl)) return self.applyBaseCast(alloc, v, tl);
            }
            if (std.ascii.eqlIgnoreCase(c.type_name, "regnamespace")) {
                if (v == .text) {
                    if (self.find("pg_namespace")) |pn| {
                        const ci_name = findCol(pn, "nspname");
                        const ci_oid = findCol(pn, "oid");
                        for (pn.rows.items, 0..) |r3, ri3| {
                            if (isRowDeleted(pn, ri3)) continue;
                            if (ci_name != null and ci_oid != null and ci_name.? < r3.len and ci_oid.? < r3.len) {
                                if (r3[ci_name.?] == .text and std.ascii.eqlIgnoreCase(r3[ci_name.?].text, v.text)) return r3[ci_oid.?];
                            }
                        }
                    }
                }
                return v;
            }
            if (std.ascii.eqlIgnoreCase(c.type_name, "regoperator")) {
                if (v == .text) {
                    const s0 = v.text;
                    if (std.mem.indexOfScalar(u8, s0, '(')) |lp| {
                        const nm = s0[0..lp];
                        var rest = s0[lp + 1 ..];
                        if (std.mem.indexOfScalar(u8, rest, ')')) |rp| rest = rest[0..rp];
                        const comma = std.mem.indexOfScalar(u8, rest, ',') orelse return .null;
                        var lt0 = std.mem.trim(u8, rest[0..comma], " ");
                        var rt0 = std.mem.trim(u8, rest[comma + 1 ..], " ");
                        if (std.ascii.eqlIgnoreCase(lt0, "bool")) lt0 = "boolean";
                        if (std.ascii.eqlIgnoreCase(rt0, "bool")) rt0 = "boolean";
                        const key = std.fmt.allocPrint(alloc, "{s}|{s}|{s}", .{ nm, lt0, rt0 }) catch "";
                        if (self.ops.get(key)) |op| return .{ .int = op.oid };
                    }
                }
                return .null;
            }
            if (std.ascii.eqlIgnoreCase(c.type_name, "regproc")) {
                if (v == .int) {
                    var fo_it = self.func_oids.iterator();
                    while (fo_it.next()) |fe| if (fe.value_ptr.* == v.int) return .{ .text = try alloc.dupe(u8, fe.key_ptr.*) };
                    var ag_it2 = self.aggs.iterator();
                    while (ag_it2.next()) |ae| if (ae.value_ptr.oid == v.int) return .{ .text = try alloc.dupe(u8, ae.value_ptr.name) };
                    return .{ .text = "-" };
                }
                return v;
            }
            if (std.ascii.eqlIgnoreCase(c.type_name, "regclass") or std.ascii.eqlIgnoreCase(c.type_name, "regtype")) {
                if (v == .int and std.ascii.eqlIgnoreCase(c.type_name, "regtype")) {
                    const nm: ?[]const u8 = switch (v.int) {
                        1034 => "aclitem[]",
                        1009 => "text[]",
                        2277 => "anyarray",
                        194 => "pg_node_tree",
                        17 => "bytea",
                        19 => "name",
                        25 => "text",
                        1043 => "character varying",
                        1042 => "character",
                        23 => "integer",
                        16 => "boolean",
                        701 => "double precision",
                        2278 => "void",
                        2950 => "uuid",
                        3220 => "pg_lsn",
                        2281 => "internal",
                        1700 => "numeric",
                        20 => "bigint",
                        21 => "smallint",
                        603 => "box",
                        600 => "point",
                        601 => "lseg",
                        602 => "path",
                        604 => "polygon",
                        628 => "line",
                        718 => "circle",
                        else => null,
                    };
                    if (nm) |t| return .{ .text = t };
                }
                if (v == .int and std.ascii.eqlIgnoreCase(c.type_name, "regclass")) {
                    if (self.relNameByOid(v.int)) |nm| return .{ .text = try alloc.dupe(u8, nm) };
                }
                if (v == .text) {
                    var tb: [128]u8 = undefined;
                    const tl = std.ascii.lowerString(tb[0..@min(v.text.len, tb.len)], v.text[0..@min(v.text.len, tb.len)]);
                    if (self.base_types.get(tl)) |toid| return .{ .int = toid };
                    if (self.typeOid(tl) != 0) return .{ .int = self.typeOid(tl) };
                    if (self.find("pg_class")) |pc| {
                        const ci_name = findCol(pc, "relname");
                        const ci_oid = findCol(pc, "oid");
                        for (pc.rows.items, 0..) |r2, ri2| {
                            if (isRowDeleted(pc, ri2)) continue;
                            if (ci_name != null and ci_oid != null and ci_name.? < r2.len and ci_oid.? < r2.len) {
                                if (r2[ci_name.?] == .text and std.ascii.eqlIgnoreCase(r2[ci_name.?].text, v.text)) return r2[ci_oid.?];
                            }
                        }
                    }
                }
                return v;
            }
            {
                var cb: [128]u8 = undefined;
                var ctl: []const u8 = std.ascii.lowerString(cb[0..@min(c.type_name.len, cb.len)], c.type_name[0..@min(c.type_name.len, cb.len)]);
                ctl = std.mem.trim(u8, ctl, " ");
                if (std.mem.endsWith(u8, ctl, "[]")) ctl = std.mem.trimEnd(u8, ctl[0 .. ctl.len - 2], " ");
                const cbase = stripSchema(ctl);
                if (self.find(cbase) != null or self.composites.contains(cbase) or self.composite_defs.contains(cbase)) {
                    if (v == .text) return .{ .text = try formatCompositeText(alloc, v.text) };
                }
            }
            const numeric_mode = exprIsNumeric(c.operand, cols);
            return castValueMode(alloc, v, c.type_name, numeric_mode);
        },
        .case_expr => |c| {
            for (c.whens) |w| {
                const cond = try self.eval(alloc, w.cond, row, cols, group);
                if (engine_mod.truthy(cond)) return self.eval(alloc, w.then, row, cols, group);
            }
            if (c.else_expr) |el| return self.eval(alloc, el, row, cols, group);
            return .null;
        },
        .in_subquery => |x| {
            for (self.corrList().items) |*cp| {
                if (cp.expr == e) return .{ .boolean = try self.corrMatch(alloc, cp, row, cols, group) };
            }
            const lhs = try self.eval(alloc, x.operand, row, cols, group);
            if (lhs == .null) return .null;
            const key = try formatValue(alloc, lhs);
            for (self.sqs().items) |si| {
                if (si.expr != e) continue;
                const has = si.set.contains(key);
                if (!has and si.has_null) return .null;
                return .{ .boolean = if (si.negated) !has else has };
            }
            return .{ .boolean = false };
        },
        .exists => |x| {
            for (self.corrList().items) |*cp| {
                if (cp.expr == e) return .{ .boolean = try self.corrMatch(alloc, cp, row, cols, group) };
            }
            for (self.sqe().items) |ei| {
                if (ei.expr == e) return .{ .boolean = if (x.negated) !ei.val else ei.val };
            }
            if (row != null) {
                const hit = self.runtimeExists(alloc, x.sub, row, cols, group) catch false;
                return .{ .boolean = if (x.negated) !hit else hit };
            }
            return .{ .boolean = false };
        },
        .call => |c| {
            if (self.agg_ctx) |ctx| {
                for (ctx.exprs, 0..) |x, i| {
                    if (x == e or exprEqLoose(x, e)) return ctx.vals[i];
                }
            }
            return self.evalCall(alloc, c, row, cols, group);
        },
    }
}
