const std = @import("std");
const engine_mod = @import("../engine.zig");
const Engine = engine_mod.Engine;
const sql = @import("../sql.zig");
const Table = engine_mod.Table;
const Value = engine_mod.Value;
const Result = engine_mod.Result;
const EngineError = engine_mod.EngineError;
const RowIndex = engine_mod.RowIndex;
const valueKeyOwned = engine_mod.valueKeyOwned;
const materializeRow = engine_mod.materializeRow;
const formatTid = engine_mod.formatTid;
const isRowDeleted = engine_mod.isRowDeleted;
const isAggCall = engine_mod.isAggCall;
const exprName = engine_mod.exprName;
const findColSlice = engine_mod.findColSlice;
const oneText = engine_mod.oneText;
const stripSchema = Engine.stripSchema;

pub const CostEst = struct { startup: f64, total: f64, rows: f64, width: u32 };
pub const ScanPlan = struct { kind: enum { seq, index, bitmap } = .seq, idx: ?[]const u8 = null, cost: CostEst };
pub const JoinChoice = struct { nl_total: f64, hj_total: f64, out: f64, use_nl: bool };

pub fn costWidth(self: *Engine, t: *Table) u32 {
    _ = self;
    var w: u32 = 0;
    for (t.cols) |c| w += switch (c.ty) {
        .int => 4,
        .float => 8,
        .boolean => 1,
        else => 32,
    };
    return @max(w, 1);
}

pub fn costSeq(self: *Engine, t: *Table, where: ?*sql.Expr, alias: ?[]const u8) CostEst {
    const n: f64 = @floatFromInt(t.rows.items.len);
    const sel: f64 = if (where != null) self.whereSelectivityAlias(t.name, where, alias) else 1.0;
    const floor: f64 = if (where != null) 1.0 else 0.0;
    const out = @max(if (where != null) n * sel else n, floor);
    const w = self.costWidth(t);
    const bytes = n * @as(f64, @floatFromInt(w));
    const pages = @max(@ceil(bytes / 8192.0), 1.0);
    const total = pages * 1.0 + n * 0.01 + (if (where != null) n * 0.0025 else 0.0);
    return .{ .startup = 0, .total = total, .rows = out, .width = w };
}

pub fn costConstlike(e: *sql.Expr) bool {
    return switch (e.*) {
        .int, .float, .string, .null_lit => true,
        .cast => |c| costConstlike(c.operand),
        else => false,
    };
}

pub fn costPredCol(self: *Engine, t: *Table, where: ?*sql.Expr, alias: ?[]const u8) ?usize {
    const w = where orelse return null;
    if (w.* != .binary) return null;
    const b = w.binary;
    if (b.op != .eq and b.op != .lt and b.op != .le and b.op != .gt and b.op != .ge) return null;
    if (self.tableColOfAlias(t.name, b.lhs, alias)) |ci| {
        if (costConstlike(b.rhs)) return ci;
    }
    if (self.tableColOfAlias(t.name, b.rhs, alias)) |ci| {
        if (costConstlike(b.lhs)) return ci;
    }
    return null;
}

pub fn findIndexForCol(self: *Engine, t: *Table, col: usize) ?[]const u8 {
    const cn = t.cols[col].name;
    var it = self.index_names.iterator();
    while (it.next()) |e| {
        if (!std.ascii.eqlIgnoreCase(stripSchema(e.value_ptr.*), stripSchema(t.name))) continue;
        const m = self.index_meta.get(e.key_ptr.*) orelse continue;
        for (m.cols) |mc| {
            if (mc.include) continue;
            if (std.ascii.eqlIgnoreCase(mc.name, cn)) return e.key_ptr.*;
            break;
        }
    }
    return null;
}

pub fn costIndex(self: *Engine, t: *Table, col: usize, where: ?*sql.Expr, alias: ?[]const u8) CostEst {
    const n: f64 = @floatFromInt(t.rows.items.len);
    const sel = if (where != null) self.whereSelectivityAlias(t.name, where, alias) else 1.0;
    const m = @max(n * sel, 1.0);
    _ = self.ensureColStatQuick(t, col);
    const ndv: f64 = if (col < t.stats.len and t.stats[col].ndv > 0) @floatFromInt(t.stats[col].ndv) else @max(n / 100.0, 1.0);
    const idx_pages = @max(@ceil(ndv * 16.0 / 8192.0), 1.0);
    const startup = 0.29 + 0.01 * std.math.log2(@max(n, 2.0));
    const total = startup + idx_pages * 1.0 + m * (4.0 * 0.5 + 0.0125);
    return .{ .startup = startup, .total = total, .rows = m, .width = self.costWidth(t) };
}

pub fn costBitmapIndex(self: *Engine, t: *Table, col: usize, where: ?*sql.Expr, alias: ?[]const u8) CostEst {
    const n: f64 = @floatFromInt(t.rows.items.len);
    const sel: f64 = if (where != null) self.whereSelectivityAlias(t.name, where, alias) else 1.0;
    const m = @max(n * sel, 1.0);
    _ = self.ensureColStatQuick(t, col);
    const ndv: f64 = if (col < t.stats.len and t.stats[col].ndv > 0) @floatFromInt(t.stats[col].ndv) else @max(n / 100.0, 1.0);
    const idx_pages = @max(@ceil(ndv * 16.0 / 8192.0), 1.0);
    const startup = 0.29 + 0.01 * std.math.log2(@max(n, 2.0));
    return .{ .startup = startup, .total = startup + idx_pages * 1.0 + m * 0.005, .rows = m, .width = 0 };
}

pub fn costBitmap(self: *Engine, t: *Table, col: usize, where: ?*sql.Expr, alias: ?[]const u8) CostEst {
    const n: f64 = @floatFromInt(t.rows.items.len);
    const sel: f64 = if (where != null) self.whereSelectivityAlias(t.name, where, alias) else 1.0;
    const m = @max(n * sel, 1.0);
    const ic = self.costBitmapIndex(t, col, where, alias);
    const w: f64 = @floatFromInt(self.costWidth(t));
    const heap_pages = @max(@ceil(m * w / 8192.0), 1.0);
    const total = ic.total + heap_pages * 1.0 + n * 0.0025 + m * 0.01;
    return .{ .startup = ic.startup, .total = total, .rows = m, .width = self.costWidth(t) };
}

pub fn planScan(self: *Engine, t: *Table, where: ?*sql.Expr, alias: ?[]const u8, seq_off: bool) ScanPlan {
    const seq = self.costSeq(t, where, alias);
    var best = ScanPlan{ .kind = .seq, .cost = seq };
    if (where != null) {
        if (self.costPredCol(t, where, alias)) |ci| {
            if (self.findIndexForCol(t, ci)) |ix| {
                const ic = self.costIndex(t, ci, where, alias);
                const bc = self.costBitmap(t, ci, where, alias);
                if (bc.total < best.cost.total and bc.total <= ic.total) best = .{ .kind = .bitmap, .idx = ix, .cost = bc };
                if (ic.total < best.cost.total) best = .{ .kind = .index, .idx = ix, .cost = ic };
                if (seq_off and best.kind == .seq) {
                    best = if (ic.total <= bc.total) .{ .kind = .index, .idx = ix, .cost = ic } else .{ .kind = .bitmap, .idx = ix, .cost = bc };
                }
            }
        }
    }
    return best;
}

pub fn buildRowIndex(self: *Engine, t: *Table, col: usize) EngineError!*RowIndex {
    if (t.row_idx) |old| {
        old.deinit();
        self.gpa.destroy(old);
        t.row_idx = null;
    }
    const ri = try self.gpa.create(RowIndex);
    ri.* = .{
        .col = col,
        .ver = self.table_ver.get(t.name) orelse 0,
        .map = std.StringHashMap(std.ArrayListUnmanaged(u32)).init(self.gpa),
        .gpa = self.gpa,
    };
    for (t.rows.items, 0..) |row, idx| {
        if (isRowDeleted(t, idx)) continue;
        if (col >= row.len) continue;
        const key = (try valueKeyOwned(self.gpa, row[col])) orelse continue;
        const gop = ri.map.getOrPut(key) catch {
            self.gpa.free(key);
            return error.OutOfMemory;
        };
        if (!gop.found_existing) {
            gop.value_ptr.* = .empty;
        } else self.gpa.free(key);
        gop.value_ptr.append(self.gpa, @intCast(idx)) catch return error.OutOfMemory;
    }
    t.row_idx = ri;
    return ri;
}

pub fn rowIndexFor(self: *Engine, t: *Table, col: usize) EngineError!*RowIndex {
    const ver = self.table_ver.get(t.name) orelse 0;
    if (t.row_idx) |ri| if (ri.col == col and ri.ver == ver) return ri;
    return self.buildRowIndex(t, col);
}

pub fn eqPredInfo(self: *Engine, t: *Table, where: ?*sql.Expr, alias: ?[]const u8) ?struct { col: usize, lit: *sql.Expr } {
    const w = where orelse return null;
    if (w.* != .binary) return null;
    const b = w.binary;
    if (b.op != .eq) return null;
    if (self.tableColOfAlias(t.name, b.lhs, alias)) |ci| if (costConstlike(b.rhs)) return .{ .col = ci, .lit = b.rhs };
    if (self.tableColOfAlias(t.name, b.rhs, alias)) |ci| if (costConstlike(b.lhs)) return .{ .col = ci, .lit = b.lhs };
    return null;
}

pub fn appendTableRow(self: *Engine, alloc: std.mem.Allocator, t: *Table, ri: usize, n_sys: usize, want_tableoid: bool, want_ctid: bool, want_cmin: bool, rows: *std.ArrayList([]Value), map: ?[]const usize, src_name: []const u8) EngineError!void {
    const base_row = try materializeRow(alloc, t, ri);
    var br: []Value = base_row;
    if (map) |m| {
        const rb = try alloc.alloc(Value, m.len);
        for (m, 0..) |ci, pi| rb[pi] = if (ci != std.math.maxInt(usize) and ci < base_row.len) base_row[ci] else .null;
        br = rb;
    }
    if (n_sys == 0) {
        try rows.append(alloc, br);
        const code = self.rowCompAt(t, ri);
        if (code != 0) self.row_comp_ptr.put(@intFromPtr(br.ptr), code) catch {};
        return;
    }
    const rr = try alloc.alloc(Value, br.len + n_sys);
    @memcpy(rr[0..br.len], br);
    var sx: usize = br.len;
    if (want_tableoid) {
        // PostgreSQL exposes tableoid as the relation OID, not the name.
        rr[sx] = .{ .int = self.relOidOf(src_name) };
        sx += 1;
    }
    if (want_ctid) {
        const num: u32 = if (ri < t.ctid_num.items.len and t.ctid_num.items[ri] != 0) t.ctid_num.items[ri] else @intCast(ri + 1);
        rr[sx] = .{ .text = try formatTid(alloc, .{ .block = 0, .off = @intCast(@min(num, 65535)) }) };
        sx += 1;
    }
    if (want_cmin) {
        const cv: u32 = if (ri < t.cmin.items.len) t.cmin.items[ri] else 0;
        rr[sx] = .{ .int = @intCast(cv) };
    }
    try rows.append(alloc, rr);
    const code = self.rowCompAt(t, ri);
    if (code != 0) self.row_comp_ptr.put(@intFromPtr(rr.ptr), code) catch {};
}

pub fn costNode(alloc: std.mem.Allocator, label: []const u8, c: CostEst) EngineError![]Value {
    const r: i64 = @intFromFloat(@round(@max(c.rows, 1.0)));
    return oneText(alloc, try std.fmt.allocPrint(alloc, "{s}  (cost={d:.2}..{d:.2} rows={d} width={d})", .{ label, c.startup, c.total, r, c.width }));
}

pub fn seqOff(self: *Engine) bool {
    const sv = self.settings.get("enable_seqscan") orelse return false;
    return std.ascii.eqlIgnoreCase(sv, "off") or std.mem.eql(u8, sv, "0") or std.ascii.eqlIgnoreCase(sv, "false");
}

pub fn explainCosts(self: *Engine, alloc: std.mem.Allocator, sel: *sql.Select) EngineError!Result {
    if (sel.extra_from.len > 0 or sel.more_joins.len > 0 or sel.union_all != null or sel.distinct or
        sel.order_by.len > 0 or sel.limit != null or sel.offset != null or sel.group_by.len > 0 or sel.having != null) return error.Unsupported;
    for (sel.items) |it| {
        if (isAggCall(exprName(it.expr)) and it.expr.* == .call) return error.Unsupported;
    }
    if (sel.join) |j| return self.explainJoinCosts(alloc, sel, j);
    const table = switch (sel.from orelse return error.Unsupported) {
        .table => |t| t,
        else => return error.Unsupported,
    };
    const t = self.find(table) orelse return error.TableNotFound;
    const plan = self.planScan(t, sel.where, null, self.seqOff());
    var lines = std.ArrayList([]Value).empty;
    if (plan.kind == .bitmap) {
        const ix = plan.idx.?;
        try lines.append(alloc, try costNode(alloc, try std.fmt.allocPrint(alloc, "Bitmap Heap Scan on {s}", .{table}), plan.cost));
        if (sel.where) |w| {
            const d = try self.deparseExpr(alloc, w, t.cols);
            try lines.append(alloc, try oneText(alloc, try std.fmt.allocPrint(alloc, "  Recheck Cond: ({s})", .{d})));
            const ci2 = self.costPredCol(t, sel.where, null).?;
            const ic = self.costBitmapIndex(t, ci2, sel.where, null);
            try lines.append(alloc, try oneText(alloc, try std.fmt.allocPrint(alloc, "  ->  Bitmap Index Scan on {s}  (cost={d:.2}..{d:.2} rows={d} width=0)", .{ ix, ic.startup, ic.total, @as(i64, @intFromFloat(@round(ic.rows))) })));
            try lines.append(alloc, try oneText(alloc, try std.fmt.allocPrint(alloc, "        Index Cond: ({s})", .{d})));
        }
    } else if (plan.kind == .index) {
        const ix = plan.idx.?;
        try lines.append(alloc, try costNode(alloc, try std.fmt.allocPrint(alloc, "Index Scan using {s} on {s}", .{ ix, table }), plan.cost));
        if (sel.where) |w| {
            const d = try self.deparseExpr(alloc, w, t.cols);
            try lines.append(alloc, try oneText(alloc, try std.fmt.allocPrint(alloc, "  Index Cond: ({s})", .{d})));
        }
    } else {
        try lines.append(alloc, try costNode(alloc, try std.fmt.allocPrint(alloc, "Seq Scan on {s}", .{table}), plan.cost));
        if (sel.where) |w| {
            const d = try self.deparseExpr(alloc, w, t.cols);
            try lines.append(alloc, try oneText(alloc, try std.fmt.allocPrint(alloc, "  Filter: ({s})", .{d})));
        }
    }
    const cols = try alloc.alloc([]const u8, 1);
    cols[0] = "QUERY PLAN";
    return .{ .columns = cols, .rows = try lines.toOwnedSlice(alloc) };
}

pub fn joinChoice(self: *Engine, lt: *Table, rt: *Table, lsel: f64, rsel: f64, ndv: f64) JoinChoice {
    const nl: f64 = @floatFromInt(lt.rows.items.len);
    const nr: f64 = @floatFromInt(rt.rows.items.len);
    const rl = @max(nl * lsel, 1.0);
    const rr = @max(nr * rsel, 1.0);
    const out = @max(rl * rr / @max(ndv, 1.0), 1.0);
    const lc0 = self.costSeq(lt, null, null);
    const rc0 = self.costSeq(rt, null, null);
    const nl_total = lc0.total + rl * (rc0.total + rr * 0.0025);
    const hj_total = rc0.total + lc0.total + (rl + rr) * 0.0025 + out * 0.01;
    return .{ .nl_total = nl_total, .hj_total = hj_total, .out = out, .use_nl = nl_total < hj_total };
}

pub fn explainJoinCosts(self: *Engine, alloc: std.mem.Allocator, sel: *sql.Select, j: sql.Join) EngineError!Result {
    const lname = switch (sel.from orelse return error.Unsupported) {
        .table => |t| t,
        else => return error.Unsupported,
    };
    const lt = self.find(lname) orelse return error.TableNotFound;
    const rt = self.find(j.table) orelse return error.TableNotFound;
    const nl: f64 = @floatFromInt(lt.rows.items.len);
    const nr: f64 = @floatFromInt(rt.rows.items.len);
    const lsel = if (sel.where != null) self.whereSelectivityAlias(lname, sel.where, sel.alias) else 1.0;
    const rsel = if (sel.where != null) self.whereSelectivityAlias(j.table, sel.where, j.alias) else 1.0;
    const rl = @max(nl * lsel, 1.0);
    const rr = @max(nr * rsel, 1.0);
    var ndv: f64 = @max(@max(nl, nr) / 100.0, 1.0);
    var on_eq = false;
    if (j.on.* == .binary and j.on.binary.op == .eq) {
        on_eq = true;
        const lc = self.tableColOfAlias(lname, j.on.binary.lhs, sel.alias) orelse self.tableColOfAlias(lname, j.on.binary.rhs, sel.alias);
        const rc = self.tableColOfAlias(j.table, j.on.binary.lhs, j.alias) orelse self.tableColOfAlias(j.table, j.on.binary.rhs, j.alias);
        if (lc != null and rc != null) {
            _ = self.ensureColStatQuick(lt, lc.?);
            _ = self.ensureColStatQuick(rt, rc.?);
            const ln: f64 = if (lc.? < lt.stats.len and lt.stats[lc.?].ndv > 0) @floatFromInt(lt.stats[lc.?].ndv) else @max(nl / 100.0, 1.0);
            const rn: f64 = if (rc.? < rt.stats.len and rt.stats[rc.?].ndv > 0) @floatFromInt(rt.stats[rc.?].ndv) else @max(nr / 100.0, 1.0);
            ndv = @max(@min(ln, rn), 1.0);
        }
    }
    const jc = self.joinChoice(lt, rt, lsel, rsel, ndv);
    const out = jc.out;
    const lc0 = self.costSeq(lt, null, null);
    const rc0 = self.costSeq(rt, null, null);
    const nl_start: f64 = 0;
    const nl_total = jc.nl_total;
    const hj_start = rc0.total;
    const hj_total = jc.hj_total;
    const width: u32 = self.costWidth(lt) + self.costWidth(rt);
    const jt: i64 = @intFromFloat(@round(out));
    var lines = std.ArrayList([]Value).empty;
    const use_hash = on_eq and !jc.use_nl;
    if (use_hash) {
        try lines.append(alloc, try oneText(alloc, try std.fmt.allocPrint(alloc, "Hash Join  (cost={d:.2}..{d:.2} rows={d} width={d})", .{ hj_start, hj_total, jt, width })));
        const cd = try self.deparseExpr(alloc, j.on, &.{});
        try lines.append(alloc, try oneText(alloc, try std.fmt.allocPrint(alloc, "  Hash Cond: ({s})", .{cd})));
        try lines.append(alloc, try oneText(alloc, try std.fmt.allocPrint(alloc, "  ->  Seq Scan on {s}  (cost={d:.2}..{d:.2} rows={d} width={d})", .{ lname, lc0.startup, lc0.total, @as(i64, @intFromFloat(@round(rl))), self.costWidth(lt) })));
        try lines.append(alloc, try oneText(alloc, try std.fmt.allocPrint(alloc, "  ->  Hash  (cost={d:.2}..{d:.2} rows={d} width={d})", .{ rc0.total, rc0.total, @as(i64, @intFromFloat(@round(rr))), self.costWidth(rt) })));
        try lines.append(alloc, try oneText(alloc, try std.fmt.allocPrint(alloc, "        ->  Seq Scan on {s}  (cost={d:.2}..{d:.2} rows={d} width={d})", .{ j.table, rc0.startup, rc0.total, @as(i64, @intFromFloat(@round(rr))), self.costWidth(rt) })));
    } else {
        try lines.append(alloc, try oneText(alloc, try std.fmt.allocPrint(alloc, "Nested Loop  (cost={d:.2}..{d:.2} rows={d} width={d})", .{ nl_start, nl_total, jt, width })));
        const cd = try self.deparseExpr(alloc, j.on, &.{});
        try lines.append(alloc, try oneText(alloc, try std.fmt.allocPrint(alloc, "  Join Filter: ({s})", .{cd})));
        try lines.append(alloc, try oneText(alloc, try std.fmt.allocPrint(alloc, "  ->  Seq Scan on {s}  (cost={d:.2}..{d:.2} rows={d} width={d})", .{ lname, lc0.startup, lc0.total, @as(i64, @intFromFloat(@round(rl))), self.costWidth(lt) })));
        try lines.append(alloc, try oneText(alloc, try std.fmt.allocPrint(alloc, "  ->  Seq Scan on {s}  (cost={d:.2}..{d:.2} rows={d} width={d})", .{ j.table, rc0.startup, rc0.total, @as(i64, @intFromFloat(@round(rr))), self.costWidth(rt) })));
    }
    const cols = try alloc.alloc([]const u8, 1);
    cols[0] = "QUERY PLAN";
    return .{ .columns = cols, .rows = try lines.toOwnedSlice(alloc) };
}

pub fn execExplain(self: *Engine, alloc: std.mem.Allocator, sel: *sql.Select, costs: bool) EngineError!Result {
    if (costs) {
        if (self.explainCosts(alloc, sel)) |r| return r else |e| {
            if (e != error.Unsupported) return e;
        }
    }
    return self.execExplainOff(alloc, sel);
}

pub fn execExplainOff(self: *Engine, alloc: std.mem.Allocator, sel: *sql.Select) EngineError!Result {
    if (sel.extra_from.len > 0) return self.explainFunctionCross(alloc, sel);
    const table = switch (sel.from orelse return error.SyntaxError) {
        .table => |t| t,
        else => return error.Unsupported,
    };
    const t = self.find(table) orelse return error.TableNotFound;
    var lines = std.ArrayList([]Value).empty;
    var is_agg = false;
    for (sel.items) |it| {
        if (it.expr.* == .call and std.ascii.eqlIgnoreCase(it.expr.call.name, "count")) is_agg = true;
    }
    if (!is_agg) {
        const seq_off = blk0: {
            const sv = self.settings.get("enable_seqscan") orelse break :blk0 false;
            break :blk0 std.ascii.eqlIgnoreCase(sv, "off") or std.mem.eql(u8, sv, "0") or std.ascii.eqlIgnoreCase(sv, "false");
        };
        if (sel.where) |w| {
            if (w.* == .binary and w.binary.lhs.* == .row and w.binary.rhs.* == .row and (w.binary.op == .lt or w.binary.op == .le or w.binary.op == .gt or w.binary.op == .ge)) {
                const b0 = w.binary;
                const lrow = b0.lhs.row;
                const rrow = b0.rhs.row;
                var idxname: ?[]const u8 = null;
                var keyn: usize = 0;
                var iit0 = self.index_names.iterator();
                while (iit0.next()) |ie| {
                    if (!std.ascii.eqlIgnoreCase(ie.value_ptr.*, table)) continue;
                    const m0 = self.index_meta.get(ie.key_ptr.*) orelse continue;
                    var k0: usize = 0;
                    var ok0 = true;
                    for (m0.cols) |mc| {
                        if (mc.include) continue;
                        if (k0 >= lrow.len) {
                            ok0 = false;
                            break;
                        }
                        const le = switch (lrow[k0].*) {
                            .column => |n| n,
                            .column_idx => |c| c.name,
                            else => "",
                        };
                        const leaf = if (std.mem.lastIndexOfScalar(u8, le, '.')) |d| le[d + 1 ..] else le;
                        if (leaf.len == 0 or !std.ascii.eqlIgnoreCase(leaf, mc.name)) {
                            ok0 = false;
                            break;
                        }
                        k0 += 1;
                    }
                    if (ok0 and k0 > 0 and k0 <= lrow.len) {
                        idxname = ie.key_ptr.*;
                        keyn = k0;
                        break;
                    }
                }
                if (idxname) |ix| {
                    const op0: []const u8 = switch (b0.op) {
                        .lt => if (keyn < lrow.len) "<=" else "<",
                        .le => "<=",
                        .gt => if (keyn < lrow.len) ">=" else ">",
                        .ge => ">=",
                        else => "",
                    };
                    var lb = std.ArrayList(u8).empty;
                    try lb.appendSlice(alloc, "ROW(");
                    for (lrow[0..keyn], 0..) |x, i| {
                        if (i > 0) try lb.appendSlice(alloc, ", ");
                        const le = switch (x.*) {
                            .column => |n| n,
                            .column_idx => |c| c.name,
                            else => "",
                        };
                        try lb.appendSlice(alloc, if (std.mem.lastIndexOfScalar(u8, le, '.')) |d| le[d + 1 ..] else le);
                    }
                    try lb.append(alloc, ')');
                    var rb = std.ArrayList(u8).empty;
                    try rb.appendSlice(alloc, "ROW(");
                    for (rrow[0..@min(keyn, rrow.len)], 0..) |x, i| {
                        if (i > 0) try rb.appendSlice(alloc, ", ");
                        try rb.appendSlice(alloc, try self.deparseExpr(alloc, x, t.cols));
                    }
                    try rb.append(alloc, ')');
                    const cond = try std.fmt.allocPrint(alloc, "({s} {s} {s})", .{ lb.items, op0, rb.items });
                    const filt = try self.deparseExpr(alloc, w, t.cols);
                    if (sel.limit != null and seq_off) {
                        try lines.append(alloc, try oneText(alloc, "Limit"));
                        try lines.append(alloc, try oneText(alloc, try std.fmt.allocPrint(alloc, "  ->  Index Only Scan using {s} on {s}", .{ ix, table })));
                        try lines.append(alloc, try oneText(alloc, try std.fmt.allocPrint(alloc, "        Index Cond: {s}", .{cond})));
                        try lines.append(alloc, try oneText(alloc, try std.fmt.allocPrint(alloc, "        Filter: {s}", .{filt})));
                    } else {
                        try lines.append(alloc, try oneText(alloc, try std.fmt.allocPrint(alloc, "Bitmap Heap Scan on {s}", .{table})));
                        try lines.append(alloc, try oneText(alloc, try std.fmt.allocPrint(alloc, "  Filter: {s}", .{filt})));
                        try lines.append(alloc, try oneText(alloc, try std.fmt.allocPrint(alloc, "  ->  Bitmap Index Scan on {s}", .{ix})));
                        try lines.append(alloc, try oneText(alloc, try std.fmt.allocPrint(alloc, "        Index Cond: {s}", .{cond})));
                    }
                    const c2 = try alloc.alloc([]const u8, 1);
                    c2[0] = "QUERY PLAN";
                    return .{ .columns = c2, .rows = try lines.toOwnedSlice(alloc) };
                }
            }
            if (w.* == .binary and w.binary.op == .and_op and seq_off) {
                var conj = std.ArrayList(*sql.Expr).empty;
                defer conj.deinit(alloc);
                var stack = std.ArrayList(*sql.Expr).empty;
                defer stack.deinit(alloc);
                try stack.append(alloc, w);
                while (stack.pop()) |x| {
                    if (x.* == .binary and x.binary.op == .and_op) {
                        try stack.append(alloc, x.binary.rhs);
                        try stack.append(alloc, x.binary.lhs);
                    } else try conj.append(alloc, x);
                }
                var iit1 = self.index_names.iterator();
                while (iit1.next()) |ie| {
                    if (!std.ascii.eqlIgnoreCase(ie.value_ptr.*, table)) continue;
                    const m1 = self.index_meta.get(ie.key_ptr.*) orelse continue;
                    var pieces = std.ArrayList([]const u8).empty;
                    defer pieces.deinit(alloc);
                    var all = true;
                    for (m1.cols) |mc| {
                        if (mc.include) continue;
                        var found: ?*sql.Expr = null;
                        for (conj.items) |cj| {
                            if (cj.* != .binary or cj.binary.op != .eq) continue;
                            const cj_l = cj.binary.lhs;
                            const cj_r = cj.binary.rhs;
                            const leafOf = struct {
                                fn f(x: *sql.Expr) ?[]const u8 {
                                    const nm = switch (x.*) {
                                        .column => |n| n,
                                        .column_idx => |c| c.name,
                                        else => return null,
                                    };
                                    return if (std.mem.lastIndexOfScalar(u8, nm, '.')) |d| nm[d + 1 ..] else nm;
                                }
                            }.f;
                            const lf = leafOf(cj_l);
                            const rf = leafOf(cj_r);
                            if ((lf != null and std.ascii.eqlIgnoreCase(lf.?, mc.name)) or (rf != null and std.ascii.eqlIgnoreCase(rf.?, mc.name))) {
                                found = cj;
                                break;
                            }
                        }
                        if (found == null) {
                            all = false;
                            break;
                        }
                        const cj = found.?;
                        var colx = cj.binary.lhs;
                        var valx = cj.binary.rhs;
                        const lf2 = switch (colx.*) {
                            .column => |n| n,
                            .column_idx => |c| c.name,
                            else => "",
                        };
                        const leafl2 = if (std.mem.lastIndexOfScalar(u8, lf2, '.')) |d| lf2[d + 1 ..] else lf2;
                        if (!std.ascii.eqlIgnoreCase(leafl2, mc.name)) {
                            const tx = colx;
                            colx = valx;
                            valx = tx;
                        }
                        const ctype = if (findColSlice(t.cols, mc.name)) |ci3| t.cols[ci3].type_name else "";
                        const vtxt = switch (valx.*) {
                            .int => |v| try std.fmt.allocPrint(alloc, "{d}", .{v}),
                            .float => |v| try std.fmt.allocPrint(alloc, "{d}", .{v}),
                            .string => |v| if (std.ascii.eqlIgnoreCase(ctype, "name")) try std.fmt.allocPrint(alloc, "'{s}'::name", .{v}) else if (std.ascii.eqlIgnoreCase(ctype, "text")) try std.fmt.allocPrint(alloc, "'{s}'::text", .{v}) else try std.fmt.allocPrint(alloc, "'{s}'", .{v}),
                            else => "",
                        };
                        try pieces.append(alloc, try std.fmt.allocPrint(alloc, "({s} = {s})", .{ mc.name, vtxt }));
                    }
                    if (!all or pieces.items.len == 0) continue;
                    var covered = true;
                    for (sel.items) |it| {
                        const nm = switch (it.expr.*) {
                            .column => |n| n,
                            .column_idx => |c| c.name,
                            else => return error.Unsupported,
                        };
                        const leaf = if (std.mem.lastIndexOfScalar(u8, nm, '.')) |d| nm[d + 1 ..] else nm;
                        var inidx = false;
                        for (m1.cols) |mc| if (std.ascii.eqlIgnoreCase(mc.name, leaf)) {
                            inidx = true;
                            break;
                        };
                        if (!inidx) {
                            covered = false;
                            break;
                        }
                    }
                    if (!covered) continue;
                    var cb = std.ArrayList(u8).empty;
                    if (pieces.items.len > 1) try cb.append(alloc, '(');
                    for (pieces.items, 0..) |pc, i| {
                        if (i > 0) try cb.appendSlice(alloc, " AND ");
                        try cb.appendSlice(alloc, pc);
                    }
                    if (pieces.items.len > 1) try cb.append(alloc, ')');
                    try lines.append(alloc, try oneText(alloc, try std.fmt.allocPrint(alloc, "Index Only Scan using {s} on {s}", .{ ie.key_ptr.*, table })));
                    try lines.append(alloc, try oneText(alloc, try std.fmt.allocPrint(alloc, "  Index Cond: {s}", .{cb.items})));
                    const c2 = try alloc.alloc([]const u8, 1);
                    c2[0] = "QUERY PLAN";
                    return .{ .columns = c2, .rows = try lines.toOwnedSlice(alloc) };
                }
            }
            if (w.* == .binary and (w.binary.op == .contains or w.binary.op == .subcontains)) {
                var cname: []const u8 = "";
                const lhs = w.binary.lhs;
                if (lhs.* == .column) cname = if (std.mem.lastIndexOfScalar(u8, lhs.column, '.')) |d| lhs.column[d + 1 ..] else lhs.column else if (lhs.* == .column_idx) cname = if (std.mem.lastIndexOfScalar(u8, lhs.column_idx.name, '.')) |d| lhs.column_idx.name[d + 1 ..] else lhs.column_idx.name;
                const rv = self.eval(alloc, w.binary.rhs, null, &.{}, null) catch Value.null;
                if (cname.len > 0 and rv == .text) {
                    var iname: ?[]const u8 = null;
                    var iit = self.index_names.iterator();
                    while (iit.next()) |e| {
                        if (!std.ascii.eqlIgnoreCase(e.value_ptr.*, table)) continue;
                        if (self.index_meta.get(e.key_ptr.*)) |m| {
                            if (std.ascii.eqlIgnoreCase(m.am, "gist")) {
                                iname = e.key_ptr.*;
                                break;
                            }
                        }
                    }
                    if (iname) |ix| {
                        const op = if (w.binary.op == .contains) "<@" else "@>";
                        const cond = try std.fmt.allocPrint(alloc, "({s} {s} '{s}'::box)", .{ cname, op, rv.text });
                        try lines.append(alloc, try oneText(alloc, try std.fmt.allocPrint(alloc, "Index Only Scan using {s} on {s}", .{ ix, table })));
                        try lines.append(alloc, try oneText(alloc, try std.fmt.allocPrint(alloc, "  Index Cond: {s}", .{cond})));
                        const c2 = try alloc.alloc([]const u8, 1);
                        c2[0] = "QUERY PLAN";
                        return .{ .columns = c2, .rows = try lines.toOwnedSlice(alloc) };
                    }
                }
            }
            if (w.* == .binary and w.binary.op == .eq) {
                var colname: ?[]const u8 = null;
                var lit: ?[]const u8 = null;
                const lhs = w.binary.lhs;
                const rhs = w.binary.rhs;
                if ((lhs.* == .column or lhs.* == .column_idx) and rhs.* == .string) {
                    colname = if (lhs.* == .column) lhs.column else lhs.column_idx.name;
                    lit = rhs.string;
                } else if ((rhs.* == .column or rhs.* == .column_idx) and lhs.* == .string) {
                    colname = if (rhs.* == .column) rhs.column else rhs.column_idx.name;
                    lit = lhs.string;
                }
                if (colname != null and lit != null) {
                    var tbuf: [256]u8 = undefined;
                    const tlow = std.ascii.lowerString(tbuf[0..@min(table.len, tbuf.len)], table[0..@min(table.len, tbuf.len)]);
                    var idx_name: ?[]const u8 = null;
                    var iit = self.index_names.iterator();
                    while (iit.next()) |e| {
                        if (std.ascii.eqlIgnoreCase(e.value_ptr.*, tlow)) {
                            idx_name = e.key_ptr.*;
                            break;
                        }
                    }
                    if (idx_name) |iname| {
                        const ci = findColSlice(t.cols, colname.?) orelse 0;
                        const texty = ci < t.cols.len and t.cols[ci].ty == .text;
                        const cond = if (texty) try std.fmt.allocPrint(alloc, "(({s})::text = '{s}'::text)", .{ colname.?, lit.? }) else try std.fmt.allocPrint(alloc, "({s} = '{s}')", .{ colname.?, lit.? });
                        try lines.append(alloc, try oneText(alloc, try std.fmt.allocPrint(alloc, "Bitmap Heap Scan on {s}", .{table})));
                        try lines.append(alloc, try oneText(alloc, try std.fmt.allocPrint(alloc, "  Recheck Cond: {s}", .{cond})));
                        try lines.append(alloc, try oneText(alloc, try std.fmt.allocPrint(alloc, "  ->  Bitmap Index Scan on {s}", .{iname})));
                        try lines.append(alloc, try oneText(alloc, try std.fmt.allocPrint(alloc, "        Index Cond: {s}", .{cond})));
                        const c2 = try alloc.alloc([]const u8, 1);
                        c2[0] = "QUERY PLAN";
                        return .{ .columns = c2, .rows = try lines.toOwnedSlice(alloc) };
                    }
                }
            }
        }
    }
    if (!is_agg) if (sel.where) |w| {
        if (w.* == .binary and w.binary.op == .eq) {
            var colname: ?[]const u8 = null;
            var iv: i64 = 0;
            const lhs = w.binary.lhs;
            const rhs = w.binary.rhs;
            if ((lhs.* == .column or lhs.* == .column_idx) and rhs.* == .int) {
                colname = if (lhs.* == .column) lhs.column else lhs.column_idx.name;
                iv = rhs.int;
            } else if ((rhs.* == .column or rhs.* == .column_idx) and lhs.* == .int) {
                colname = if (rhs.* == .column) rhs.column else rhs.column_idx.name;
                iv = lhs.int;
            }
            if (colname) |cn0| {
                const cn = if (std.mem.lastIndexOfScalar(u8, cn0, '.')) |d| cn0[d + 1 ..] else cn0;
                var iname: ?[]const u8 = null;
                var iit2 = self.index_names.iterator();
                while (iit2.next()) |ie| {
                    if (!std.ascii.eqlIgnoreCase(ie.value_ptr.*, table)) continue;
                    const m2 = self.index_meta.get(ie.key_ptr.*) orelse continue;
                    if (!std.ascii.eqlIgnoreCase(m2.am, "brin")) continue;
                    for (m2.cols) |mc| if (std.ascii.eqlIgnoreCase(mc.name, cn)) {
                        iname = ie.key_ptr.*;
                        break;
                    };
                    if (iname != null) break;
                }
                if (iname) |ix| {
                    const ci0 = findColSlice(t.cols, cn) orelse 0;
                    var mono = true;
                    var prev: ?i64 = null;
                    for (t.rows.items, 0..) |_, ri| {
                        if (isRowDeleted(t, ri)) continue;
                        const mr = try materializeRow(alloc, t, ri);
                        if (ci0 >= mr.len or mr[ci0] != .int) continue;
                        if (prev) |pv| if (mr[ci0].int < pv) {
                            mono = false;
                            break;
                        };
                        prev = mr[ci0].int;
                    }
                    const cond = try std.fmt.allocPrint(alloc, "({s} = {d})", .{ cn, iv });
                    if (mono) {
                        try lines.append(alloc, try oneText(alloc, try std.fmt.allocPrint(alloc, "Bitmap Heap Scan on {s}", .{table})));
                        try lines.append(alloc, try oneText(alloc, try std.fmt.allocPrint(alloc, "  Recheck Cond: {s}", .{cond})));
                        try lines.append(alloc, try oneText(alloc, try std.fmt.allocPrint(alloc, "  ->  Bitmap Index Scan on {s}", .{ix})));
                        try lines.append(alloc, try oneText(alloc, try std.fmt.allocPrint(alloc, "        Index Cond: {s}", .{cond})));
                    } else {
                        try lines.append(alloc, try oneText(alloc, try std.fmt.allocPrint(alloc, "Seq Scan on {s}", .{table})));
                        try lines.append(alloc, try oneText(alloc, try std.fmt.allocPrint(alloc, "  Filter: {s}", .{cond})));
                    }
                    const c3 = try alloc.alloc([]const u8, 1);
                    c3[0] = "QUERY PLAN";
                    return .{ .columns = c3, .rows = try lines.toOwnedSlice(alloc) };
                }
            }
        }
    };
    if (is_agg) try lines.append(alloc, try oneText(alloc, "Aggregate"));
    const scan = try std.fmt.allocPrint(alloc, "  ->  Seq Scan on {s}", .{table});
    try lines.append(alloc, try oneText(alloc, scan));
    if (sel.where) |w| {
        const d = try self.deparseExpr(alloc, w, t.cols);
        const fl = try std.fmt.allocPrint(alloc, "        Filter: {s}", .{d});
        try lines.append(alloc, try oneText(alloc, fl));
    }
    const cols = try alloc.alloc([]const u8, 1);
    cols[0] = "QUERY PLAN";
    return .{ .columns = cols, .rows = try lines.toOwnedSlice(alloc) };
}
const Column = engine_mod.Column;
const ColStat = engine_mod.ColStat;
const McvEntry = engine_mod.McvEntry;
const McvStr = engine_mod.McvStr;
const NgramStat = engine_mod.NgramStat;
const DictEntry = engine_mod.DictEntry;
const SuffixStat = engine_mod.SuffixStat;
const GramCount = engine_mod.GramCount;
const RES_CDF_BUDGET = engine_mod.RES_CDF_BUDGET;
const RANGE_MAX = engine_mod.RANGE_MAX;
const RANGE_KEY_BUDGET = engine_mod.RANGE_KEY_BUDGET;
const RANGE_STR_BUDGET = engine_mod.RANGE_STR_BUDGET;
const findCol = engine_mod.findCol;
const tableIsNull = engine_mod.tableIsNull;
const f64Key = engine_mod.f64Key;
const formatValue = engine_mod.formatValue;

pub fn execAnalyze(self: *Engine, name: []const u8) EngineError!Result {
    if (name.len == 0) return .{};
    const t = self.find(name) orelse return error.TableNotFound;
    self.execMaintenance(name, 1);
    self.ensureRowsMaterialized(name);
    const gpa = self.gpa;
    if (t.stats.len != t.cols.len) {
        t.stats = try gpa.alloc(ColStat, t.cols.len);
        @memset(t.stats, .{});
    }
    const ct = self.findColumnar(name);
    for (t.cols, 0..) |c, ci| {
        if (ci < t.stats.len) {
            const prev = t.stats[ci];
            if (prev.mcv.len > 0) gpa.free(prev.mcv);
            if (prev.hist.len > 0) gpa.free(prev.hist);
            if (prev.hist_ndv.len > 0) gpa.free(prev.hist_ndv);
            if (prev.hist_lo.len > 0) gpa.free(prev.hist_lo);
            if (prev.hist_hi.len > 0) gpa.free(prev.hist_hi);
            for (prev.mcv_str) |m| gpa.free(m.s);
            if (prev.mcv_str.len > 0) gpa.free(prev.mcv_str);
            for (prev.hist_str) |x| gpa.free(x);
            if (prev.hist_str.len > 0) gpa.free(prev.hist_str);
            if (prev.hist_str_ndv.len > 0) gpa.free(prev.hist_str_ndv);
            if (prev.min_str.len > 0) gpa.free(prev.min_str);
            if (prev.max_str.len > 0) gpa.free(prev.max_str);
            if (prev.ngram.len > 0) gpa.free(prev.ngram);
            if (prev.suf.len > 0) gpa.free(prev.suf);
            for (prev.dict) |e| gpa.free(e.s);
            if (prev.dict.len > 0) gpa.free(prev.dict);
            if (prev.res_min.len > 0) gpa.free(prev.res_min);
            if (prev.res_max.len > 0) gpa.free(prev.res_max);
            for (prev.res_hist) |x| gpa.free(x);
            if (prev.res_hist.len > 0) gpa.free(prev.res_hist);
            if (prev.res_hist_ndv.len > 0) gpa.free(prev.res_hist_ndv);
            if (prev.res_hist_mass.len > 0) gpa.free(prev.res_hist_mass);
            for (prev.res_sub) |x| gpa.free(x);
            if (prev.res_sub.len > 0) gpa.free(prev.res_sub);
            if (prev.res_sub_mass.len > 0) gpa.free(prev.res_sub_mass);
            if (prev.res_sub_ndv.len > 0) gpa.free(prev.res_sub_ndv);
            if (prev.res_sub_cum.len > 0) gpa.free(prev.res_sub_cum);
            for (prev.res_cdf_vals) |x| gpa.free(x);
            if (prev.res_cdf_vals.len > 0) gpa.free(prev.res_cdf_vals);
            if (prev.res_cdf_cum.len > 0) gpa.free(prev.res_cdf_cum);
        }
        var st = ColStat{};
        if (ct) |tab| {
            if (tab.enc.len > ci) {
                if (tab.enc[ci]) |e| st.ndv = e.first.len;
            }
        }
        st.nulls = 0;
        st.min = std.math.maxInt(i64);
        st.max = std.math.minInt(i64);
        var sampled: usize = 0;
        var seen = std.AutoHashMap(i64, usize).init(gpa);
        defer seen.deinit();
        var vals = std.ArrayList(i64).empty;
        defer vals.deinit(gpa);
        var sseen = std.StringHashMap(usize).init(gpa);
        defer sseen.deinit();
        var svals = std.ArrayList([]const u8).empty;
        defer svals.deinit(gpa);
        var ri: usize = 0;
        var step: usize = if (t.rows.items.len <= 262_144) 1 else @max(1, t.rows.items.len / 20000);
        if (step > 1 and step % 2 == 0) step += 1;
        while (ri < t.rows.items.len) : (ri += step) {
            const v = t.rows.items[ri][ci];
            if (tableIsNull(t, ci, ri)) {
                st.nulls += 1;
                continue;
            }
            sampled += 1;
            switch (v) {
                .int => |x| {
                    st.min = @min(st.min, x);
                    st.max = @max(st.max, x);
                    const gop = seen.getOrPut(x) catch continue;
                    if (!gop.found_existing) gop.value_ptr.* = 0;
                    gop.value_ptr.* += 1;
                    vals.append(gpa, x) catch {};
                },
                .boolean => |x| {
                    const xi: i64 = if (x) 1 else 0;
                    st.min = @min(st.min, xi);
                    st.max = @max(st.max, xi);
                    const gop = seen.getOrPut(xi) catch continue;
                    if (!gop.found_existing) gop.value_ptr.* = 0;
                    gop.value_ptr.* += 1;
                    vals.append(gpa, xi) catch {};
                },
                .float => |x| {
                    if (std.math.isNan(x)) continue;
                    const k = f64Key(x);
                    st.min = @min(st.min, k);
                    st.max = @max(st.max, k);
                    const gop = seen.getOrPut(k) catch continue;
                    if (!gop.found_existing) gop.value_ptr.* = 0;
                    gop.value_ptr.* += 1;
                    vals.append(gpa, k) catch {};
                },
                .text => |x| {
                    const gop = sseen.getOrPut(x) catch continue;
                    if (!gop.found_existing) gop.value_ptr.* = 0;
                    gop.value_ptr.* += 1;
                    svals.append(gpa, x) catch {};
                },
                else => {},
            }
        }
        if (st.ndv == 0 and seen.count() > 0) st.ndv = seen.count();
        if (st.min > st.max) st.min = 0;
        if (st.mcv.len > 0) gpa.free(st.mcv);
        if (st.hist.len > 0) gpa.free(st.hist);
        if (st.hist_ndv.len > 0) gpa.free(st.hist_ndv);
        if (st.hist_lo.len > 0) gpa.free(st.hist_lo);
        if (st.hist_hi.len > 0) gpa.free(st.hist_hi);
        st.mcv = &.{};
        st.hist = &.{};
        st.hist_ndv = &.{};
        st.hist_lo = &.{};
        st.hist_hi = &.{};
        st.mcv_mass = 0;
        const is_int = switch (c.ty) {
            .int, .boolean, .float => true,
            else => false,
        };
        if (is_int and vals.items.len >= 64) {
            const total: f64 = @floatFromInt(sampled);
            var entries = std.ArrayList(McvEntry).empty;
            defer entries.deinit(gpa);
            var it2 = seen.iterator();
            while (it2.next()) |e| {
                const cnt = e.value_ptr.*;
                if (cnt < 2) continue;
                const freq = @as(f64, @floatFromInt(cnt)) / total;
                if (freq < 0.005) continue;
                entries.append(gpa, .{ .v = e.key_ptr.*, .freq = freq }) catch {};
            }
            std.mem.sort(McvEntry, entries.items, {}, struct {
                fn gt(_: void, a: McvEntry, b: McvEntry) bool {
                    return a.freq > b.freq;
                }
            }.gt);
            const take = @min(entries.items.len, 16);
            if (take > 0) {
                if (gpa.alloc(McvEntry, take)) |m| {
                    @memcpy(m, entries.items[0..take]);
                    st.mcv = m;
                    for (m) |e2| st.mcv_mass += e2.freq;
                    st.mcv_mass = @min(st.mcv_mass, 1.0);
                } else |_| {}
            }
            std.mem.sort(i64, vals.items, {}, std.sort.asc(i64));
            const nv = vals.items.len;
            const B: usize = 32;
            var bounds = std.ArrayList(i64).empty;
            defer bounds.deinit(gpa);
            var bpos = std.ArrayList(usize).empty;
            defer bpos.deinit(gpa);
            var bi: usize = 0;
            while (bi <= B) : (bi += 1) {
                const idx = @min((bi * nv) / B, nv - 1);
                bounds.append(gpa, vals.items[idx]) catch {};
                bpos.append(gpa, idx) catch {};
            }
            if (bounds.items.len > 0) {
                if (st.max != std.math.maxInt(i64)) {
                    const last = bounds.items[bounds.items.len - 1];
                    if (last <= st.max) {
                        bounds.append(gpa, st.max + 1) catch {};
                        bpos.append(gpa, nv - 1) catch {};
                    }
                }
                if (gpa.alloc(i64, bounds.items.len)) |h| {
                    @memcpy(h, bounds.items);
                    st.hist = h;
                } else |_| {}
                const nb = bounds.items.len - 1;
                if (nb > 0) {
                    if (gpa.alloc(u32, nb)) |hndv| {
                        const hlo = gpa.alloc(i64, nb) catch null;
                        const hhi = gpa.alloc(i64, nb) catch null;
                        var bj: usize = 0;
                        while (bj < nb) : (bj += 1) {
                            const lo2 = bpos.items[bj];
                            const hi2 = @min(bpos.items[bj + 1] + 1, nv);
                            var distinct: u32 = 0;
                            if (hi2 > lo2) {
                                distinct = 1;
                                var z = lo2 + 1;
                                while (z < hi2) : (z += 1) {
                                    if (vals.items[z] != vals.items[z - 1]) distinct += 1;
                                }
                            }
                            hndv[bj] = distinct;
                            if (hlo != null and hhi != null) {
                                hlo.?[bj] = vals.items[lo2];
                                hhi.?[bj] = vals.items[@min(hi2 - 1, nv - 1)];
                            }
                        }
                        st.hist_ndv = hndv;
                        if (hlo != null and hhi != null) {
                            st.hist_lo = hlo.?;
                            st.hist_hi = hhi.?;
                        } else {
                            if (hlo) |x| gpa.free(x);
                            if (hhi) |x| gpa.free(x);
                        }
                    } else |_| {}
                }
            }
        }
        for (st.mcv_str) |m| gpa.free(m.s);
        if (st.mcv_str.len > 0) gpa.free(st.mcv_str);
        for (st.hist_str) |h| gpa.free(h);
        if (st.hist_str.len > 0) gpa.free(st.hist_str);
        if (st.min_str.len > 0) gpa.free(st.min_str);
        if (st.max_str.len > 0) gpa.free(st.max_str);
        if (st.ngram.len > 0) gpa.free(st.ngram);
        if (st.suf.len > 0) gpa.free(st.suf);
        if (st.hist_str_ndv.len > 0) gpa.free(st.hist_str_ndv);
        for (st.hist_str_lo) |x| gpa.free(x);
        if (st.hist_str_lo.len > 0) gpa.free(st.hist_str_lo);
        for (st.hist_str_hi) |x| gpa.free(x);
        if (st.hist_str_hi.len > 0) gpa.free(st.hist_str_hi);
        for (st.dict) |e| gpa.free(e.s);
        if (st.dict.len > 0) gpa.free(st.dict);
        if (st.res_min.len > 0) gpa.free(st.res_min);
        if (st.res_max.len > 0) gpa.free(st.res_max);
        for (st.res_hist) |x| gpa.free(x);
        if (st.res_hist.len > 0) gpa.free(st.res_hist);
        if (st.res_hist_ndv.len > 0) gpa.free(st.res_hist_ndv);
        if (st.res_hist_mass.len > 0) gpa.free(st.res_hist_mass);
        for (st.res_sub) |x| gpa.free(x);
        if (st.res_sub.len > 0) gpa.free(st.res_sub);
        if (st.res_sub_mass.len > 0) gpa.free(st.res_sub_mass);
        if (st.res_sub_ndv.len > 0) gpa.free(st.res_sub_ndv);
        if (st.res_sub_cum.len > 0) gpa.free(st.res_sub_cum);
        for (st.res_cdf_vals) |x| gpa.free(x);
        if (st.res_cdf_vals.len > 0) gpa.free(st.res_cdf_vals);
        if (st.res_cdf_cum.len > 0) gpa.free(st.res_cdf_cum);
        st.ngram = &.{};
        st.suf = &.{};
        st.hist_str_ndv = &.{};
        st.hist_str_lo = &.{};
        st.hist_str_hi = &.{};
        st.mcv_str = &.{};
        st.hist_str = &.{};
        st.min_str = &.{};
        st.max_str = &.{};
        st.mcv_str_mass = 0;
        if ((c.ty == .text or c.ty == .date or c.ty == .timestamp) and sampled >= 64 and svals.items.len > 0) {
            const total: f64 = @floatFromInt(sampled);
            var sentries = std.ArrayList(McvStr).empty;
            defer sentries.deinit(gpa);
            var sit = sseen.iterator();
            while (sit.next()) |e| {
                const cnt = e.value_ptr.*;
                if (cnt < 2) continue;
                const freq = @as(f64, @floatFromInt(cnt)) / total;
                if (freq < 0.005) continue;
                const dup = gpa.dupe(u8, e.key_ptr.*) catch continue;
                sentries.append(gpa, .{ .s = dup, .freq = freq }) catch gpa.free(dup);
            }
            std.mem.sort(McvStr, sentries.items, {}, struct {
                fn gt(_: void, a: McvStr, b: McvStr) bool {
                    return a.freq > b.freq;
                }
            }.gt);
            const stake = @min(sentries.items.len, 16);
            if (stake > 0) {
                if (gpa.alloc(McvStr, stake)) |m| {
                    @memcpy(m, sentries.items[0..stake]);
                    for (m) |e2| st.mcv_str_mass += e2.freq;
                    st.mcv_str_mass = @min(st.mcv_str_mass, 1.0);
                    st.mcv_str = m;
                    for (sentries.items[stake..]) |e2| gpa.free(e2.s);
                    sentries.items.len = 0;
                } else |_| {
                    for (sentries.items) |e2| gpa.free(e2.s);
                    sentries.items.len = 0;
                }
            } else {
                for (sentries.items) |e2| gpa.free(e2.s);
                sentries.items.len = 0;
            }
            const Ctx = struct {
                fn lt(_: void, a: []const u8, b: []const u8) bool {
                    return std.mem.order(u8, a, b) == .lt;
                }
            };
            std.mem.sort([]const u8, svals.items, {}, Ctx.lt);
            const S = svals.items.len;
            st.min_str = gpa.dupe(u8, svals.items[0]) catch &.{};
            st.max_str = gpa.dupe(u8, svals.items[S - 1]) catch &.{};
            const B: usize = 32;
            var sb = std.ArrayList([]u8).empty;
            defer {
                for (sb.items) |x| gpa.free(x);
                sb.deinit(gpa);
            }
            var spos = std.ArrayList(usize).empty;
            defer spos.deinit(gpa);
            var bi: usize = 0;
            while (bi <= B) : (bi += 1) {
                const idx = @min((bi * S) / B, S - 1);
                const dup2 = gpa.dupe(u8, svals.items[idx]) catch continue;
                sb.append(gpa, dup2) catch gpa.free(dup2);
                spos.append(gpa, idx) catch {};
            }
            if (sb.items.len > 0) {
                const nbounds = sb.items.len;
                if (gpa.alloc([]u8, nbounds)) |h| {
                    @memcpy(h, sb.items);
                    st.hist_str = h;
                    sb.items.len = 0;
                } else |_| {}
                const nb = if (nbounds > 0) nbounds - 1 else 0;
                if (nb > 0 and spos.items.len >= nbounds) {
                    if (gpa.alloc(u32, nb)) |hsn| {
                        const hslo = gpa.alloc([]u8, nb) catch null;
                        const hshi = gpa.alloc([]u8, nb) catch null;
                        var bj: usize = 0;
                        while (bj < nb) : (bj += 1) {
                            const lo2 = spos.items[bj];
                            const hi2 = @min(spos.items[bj + 1] + 1, S);
                            var distinct: u32 = 0;
                            if (hi2 > lo2) {
                                distinct = 1;
                                var z = lo2 + 1;
                                while (z < hi2) : (z += 1) {
                                    if (!std.mem.eql(u8, svals.items[z], svals.items[z - 1])) distinct += 1;
                                }
                            }
                            hsn[bj] = distinct;
                            if (hslo != null and hshi != null) {
                                hslo.?[bj] = gpa.dupe(u8, svals.items[lo2]) catch &.{};
                                hshi.?[bj] = gpa.dupe(u8, svals.items[@min(hi2 - 1, S - 1)]) catch &.{};
                            }
                        }
                        st.hist_str_ndv = hsn;
                        if (hslo != null and hshi != null) {
                            st.hist_str_lo = hslo.?;
                            st.hist_str_hi = hshi.?;
                        } else {
                            if (hslo) |x| gpa.free(x);
                            if (hshi) |x| gpa.free(x);
                        }
                    } else |_| {}
                }
            }
            if (st.ndv > 65_536 and sampled >= 64) {
                var sents = std.ArrayList(DictEntry).empty;
                defer sents.deinit(gpa);
                var sit4 = sseen.iterator();
                while (sit4.next()) |e| {
                    const dup = gpa.dupe(u8, e.key_ptr.*) catch continue;
                    sents.append(gpa, .{ .s = dup, .count = @intCast(e.value_ptr.*) }) catch gpa.free(dup);
                }
                std.mem.sort(DictEntry, sents.items, {}, struct {
                    fn gt(_: void, a: DictEntry, b: DictEntry) bool {
                        return a.count > b.count;
                    }
                }.gt);
                const stk = @min(sents.items.len, 512);
                if (stk > 0) {
                    if (gpa.alloc(DictEntry, stk)) |dm| {
                        @memcpy(dm, sents.items[0..stk]);
                        for (sents.items[stk..]) |e| gpa.free(e.s);
                        sents.items.len = 0;
                        st.dict = dm;
                        st.dict_sampled = true;
                        st.dict_sample_rows = sampled;
                        var mapset = std.StringHashMap(void).init(gpa);
                        defer mapset.deinit();
                        for (dm) |e| mapset.put(e.s, {}) catch {};
                        var rmin: ?[]const u8 = null;
                        var rmax: ?[]const u8 = null;
                        var rvals = std.ArrayList([]const u8).empty;
                        defer rvals.deinit(gpa);
                        for (svals.items) |vv2| {
                            if (mapset.contains(vv2)) continue;
                            if (rmin == null or std.mem.order(u8, vv2, rmin.?) == .lt) rmin = vv2;
                            if (rmax == null or std.mem.order(u8, vv2, rmax.?) == .gt) rmax = vv2;
                            rvals.append(gpa, vv2) catch {};
                        }
                        if (rmin != null and rmax != null) {
                            st.res_min = gpa.dupe(u8, rmin.?) catch &.{};
                            st.res_max = gpa.dupe(u8, rmax.?) catch &.{};
                            const RB: usize = 16;
                            const RS = rvals.items.len;
                            if (RS > 0) {
                                std.mem.sort([]const u8, rvals.items, {}, struct {
                                    fn lt(_: void, a: []const u8, b: []const u8) bool {
                                        return std.mem.order(u8, a, b) == .lt;
                                    }
                                }.lt);
                                const rpos = gpa.alloc(usize, RB + 1) catch null;
                                if (rpos) |rp| {
                                    var bi4: usize = 0;
                                    while (bi4 <= RB) : (bi4 += 1) rp[bi4] = @min((bi4 * RS) / RB, RS - 1);
                                    if (gpa.alloc(u32, RB)) |rndv| {
                                        const rmass = gpa.alloc(u32, RB) catch null;
                                        var bj5: usize = 0;
                                        while (bj5 < RB) : (bj5 += 1) {
                                            const lo4 = rp[bj5];
                                            const hi4 = @min(rp[bj5 + 1] + 1, RS);
                                            var dst: u32 = 0;
                                            if (hi4 > lo4) {
                                                dst = 1;
                                                var z6 = lo4 + 1;
                                                while (z6 < hi4) : (z6 += 1) {
                                                    if (!std.mem.eql(u8, rvals.items[z6], rvals.items[z6 - 1])) dst += 1;
                                                }
                                            }
                                            rndv[bj5] = dst;
                                            if (rmass) |rm| rm[bj5] = @intCast(hi4 - lo4);
                                        }
                                        st.res_hist_ndv = rndv;
                                        if (rmass) |rm| {
                                            st.res_hist_mass = rm;
                                        }
                                    } else |_| {}
                                    if (gpa.alloc([]u8, RB + 1)) |rh| {
                                        var bj6: usize = 0;
                                        while (bj6 <= RB) : (bj6 += 1) rh[bj6] = gpa.dupe(u8, rvals.items[rp[bj6]]) catch &.{};
                                        st.res_hist = rh;
                                    } else |_| {}
                                    {
                                        const SUB: usize = 128;
                                        const nsub = RB * SUB;
                                        const smass = gpa.alloc(u32, nsub) catch null;
                                        const sndv = gpa.alloc(u32, nsub) catch null;
                                        var sub = std.ArrayList([]u8).empty;
                                        var ok = smass != null and sndv != null;
                                        var bb: usize = 0;
                                        while (bb < RB and ok) : (bb += 1) {
                                            const lo5 = rp[bb];
                                            const hi5 = @min(rp[bb + 1] + 1, RS);
                                            const width = hi5 - lo5;
                                            var ss: usize = 0;
                                            while (ss <= SUB) : (ss += 1) {
                                                const idx = lo5 + (ss * width) / SUB;
                                                const cidx = @min(idx, hi5 - 1);
                                                const dup = gpa.dupe(u8, rvals.items[cidx]) catch {
                                                    ok = false;
                                                    break;
                                                };
                                                sub.append(gpa, dup) catch {
                                                    gpa.free(dup);
                                                    ok = false;
                                                    break;
                                                };
                                            }
                                            ss = 0;
                                            while (ss < SUB) : (ss += 1) {
                                                const a0 = lo5 + (ss * width) / SUB;
                                                const a1 = lo5 + ((ss + 1) * width) / SUB;
                                                smass.?[bb * SUB + ss] = @intCast(a1 - a0);
                                                var dst: u32 = 0;
                                                if (a1 > a0) {
                                                    dst = 1;
                                                    var z7 = a0 + 1;
                                                    while (z7 < a1) : (z7 += 1) {
                                                        if (!std.mem.eql(u8, rvals.items[z7], rvals.items[z7 - 1])) dst += 1;
                                                    }
                                                }
                                                sndv.?[bb * SUB + ss] = dst;
                                            }
                                        }
                                        if (ok and sub.items.len == RB * (SUB + 1)) {
                                            if (gpa.alloc(u32, nsub)) |scum| {
                                                var acc: u32 = 0;
                                                var zi: usize = 0;
                                                while (zi < nsub) : (zi += 1) {
                                                    acc += smass.?[zi];
                                                    scum[zi] = acc;
                                                }
                                                st.res_sub_cum = scum;
                                            } else |_| {}
                                            st.res_sub = sub.items;
                                            st.res_sub_mass = smass.?;
                                            st.res_sub_ndv = sndv.?;
                                            sub.items.len = 0;
                                        } else {
                                            for (sub.items) |x| gpa.free(x);
                                            sub.deinit(gpa);
                                            if (smass) |x| gpa.free(x);
                                            if (sndv) |x| gpa.free(x);
                                        }
                                    }
                                    {
                                        var uniq = std.ArrayList([]u8).empty;
                                        var cum = std.ArrayList(u32).empty;
                                        var bytes: usize = 0;
                                        var ui: usize = 0;
                                        var fits = true;
                                        while (ui < RS) {
                                            const v0 = rvals.items[ui];
                                            var uj = ui + 1;
                                            while (uj < RS and std.mem.eql(u8, rvals.items[uj], v0)) uj += 1;
                                            bytes += v0.len + 24;
                                            if (bytes > RES_CDF_BUDGET) {
                                                fits = false;
                                                break;
                                            }
                                            const dup = gpa.dupe(u8, v0) catch {
                                                fits = false;
                                                break;
                                            };
                                            uniq.append(gpa, dup) catch {
                                                gpa.free(dup);
                                                fits = false;
                                                break;
                                            };
                                            const prevc: u32 = if (cum.items.len > 0) cum.items[cum.items.len - 1] else 0;
                                            cum.append(gpa, prevc + @as(u32, @intCast(uj - ui))) catch {
                                                fits = false;
                                                break;
                                            };
                                            ui = uj;
                                        }
                                        if (fits and uniq.items.len > 0 and uniq.items.len == cum.items.len) {
                                            st.res_cdf_vals = uniq.items;
                                            st.res_cdf_cum = cum.items;
                                        } else {
                                            for (uniq.items) |x| gpa.free(x);
                                            uniq.deinit(gpa);
                                            cum.deinit(gpa);
                                        }
                                    }
                                    gpa.free(rp);
                                }
                            }
                        }
                    } else |_| {
                        for (sents.items) |e| gpa.free(e.s);
                        sents.items.len = 0;
                    }
                }
            }
            if (st.ndv > 0 and st.ndv <= 65_536) {
                var dmap = std.StringHashMap(u32).init(gpa);
                defer dmap.deinit();
                var ri2: usize = 0;
                while (ri2 < t.rows.items.len) : (ri2 += 1) {
                    const vv = t.rows.items[ri2][ci];
                    if (vv != .text) continue;
                    const gop = dmap.getOrPut(vv.text) catch continue;
                    if (!gop.found_existing) gop.value_ptr.* = 0;
                    gop.value_ptr.* += 1;
                }
                if (dmap.count() > 0 and dmap.count() <= 65_536) {
                    if (gpa.alloc(DictEntry, dmap.count())) |de| {
                        var it3 = dmap.iterator();
                        var idx3: usize = 0;
                        var okall = true;
                        while (it3.next()) |e| {
                            de[idx3] = .{ .s = gpa.dupe(u8, e.key_ptr.*) catch {
                                okall = false;
                                break;
                            }, .count = e.value_ptr.* };
                            idx3 += 1;
                        }
                        if (okall) {
                            st.dict = de;
                            var tot3: usize = 0;
                            for (de) |e| tot3 += e.count;
                            st.dict_sample_rows = tot3;
                            st.dict_sampled = false;
                        } else {
                            for (de[0..idx3]) |e| gpa.free(e.s);
                            gpa.free(de);
                        }
                    } else |_| {}
                }
            }
            {
                var grams = std.AutoHashMap(u32, u32).init(gpa);
                defer grams.deinit();
                var vseen: [64]u32 = undefined;
                for (svals.items) |v3| {
                    var nseen: usize = 0;
                    const lim = @min(v3.len, 64);
                    if (lim >= 3) {
                        var k3: usize = 0;
                        while (k3 + 3 <= lim) : (k3 += 1) {
                            const g = (@as(u32, v3[k3]) << 16) | (@as(u32, v3[k3 + 1]) << 8) | @as(u32, v3[k3 + 2]);
                            var dup = false;
                            for (vseen[0..nseen]) |x| {
                                if (x == g) {
                                    dup = true;
                                    break;
                                }
                            }
                            if (dup or nseen >= vseen.len) continue;
                            vseen[nseen] = g;
                            nseen += 1;
                            if (grams.count() >= 8192) {
                                if (grams.getPtr(g)) |p| p.* += 1;
                            } else {
                                const gop = grams.getOrPut(g) catch continue;
                                if (!gop.found_existing) gop.value_ptr.* = 0;
                                gop.value_ptr.* += 1;
                            }
                        }
                    }
                }
                var top = std.ArrayList(GramCount).empty;
                defer top.deinit(gpa);
                var git = grams.iterator();
                while (git.next()) |e| {
                    top.append(gpa, .{ .g = e.key_ptr.*, .c = e.value_ptr.* }) catch {};
                }
                std.mem.sort(GramCount, top.items, {}, struct {
                    fn gt(_: void, a: GramCount, b: GramCount) bool {
                        return a.c > b.c;
                    }
                }.gt);
                const ntake = @min(top.items.len, 256);
                if (ntake > 0) {
                    if (gpa.alloc(NgramStat, ntake)) |ns| {
                        for (top.items[0..ntake], 0..) |e, i| {
                            ns[i] = .{
                                .g = .{ @truncate(e.g >> 16), @truncate(e.g >> 8), @truncate(e.g) },
                                .freq = @as(f64, @floatFromInt(e.c)) / total,
                            };
                        }
                        st.ngram = ns;
                    } else |_| {}
                }
                var smap = std.AutoHashMap(u32, u32).init(gpa);
                defer smap.deinit();
                for (svals.items) |v3| {
                    var L: usize = 1;
                    while (L <= 3 and L <= v3.len) : (L += 1) {
                        const start3 = v3.len - L;
                        var key: u32 = @intCast(L);
                        var kk: usize = 0;
                        while (kk < 3) : (kk += 1) {
                            const b: u8 = if (kk < L) v3[start3 + kk] else 0;
                            key = (key << 8) | @as(u32, b);
                        }
                        const gop = smap.getOrPut(key) catch continue;
                        if (!gop.found_existing) gop.value_ptr.* = 0;
                        gop.value_ptr.* += 1;
                    }
                }
                var stop = std.ArrayList(GramCount).empty;
                defer stop.deinit(gpa);
                var sit2 = smap.iterator();
                while (sit2.next()) |e| stop.append(gpa, .{ .g = e.key_ptr.*, .c = e.value_ptr.* }) catch {};
                std.mem.sort(GramCount, stop.items, {}, struct {
                    fn gt(_: void, a: GramCount, b: GramCount) bool {
                        return a.c > b.c;
                    }
                }.gt);
                const stail = @min(stop.items.len, 128);
                if (stail > 0) {
                    if (gpa.alloc(SuffixStat, stail)) |ss| {
                        for (stop.items[0..stail], 0..) |e, i| {
                            ss[i] = .{
                                .len = @truncate(e.g >> 24),
                                .s = .{ @truncate(e.g >> 16), @truncate(e.g >> 8), @truncate(e.g) },
                                .freq = @as(f64, @floatFromInt(e.c)) / total,
                            };
                        }
                        st.suf = ss;
                    } else |_| {}
                }
            }
        }
        t.stats[ci] = st;
    }
    if (ct) |tab| {
        var pairs: usize = 0;
        for (tab.pair_req) |req| {
            _ = tab.pairNdvOf(gpa, req.a, req.b);
            pairs += 1;
            if (pairs >= 4096) break;
        }
        var triples: usize = 0;
        for (tab.triple_req) |req| {
            _ = tab.tripleNdvOf(gpa, req.a, req.b, req.c);
            triples += 1;
            if (triples >= 4096) break;
        }
        var sets: usize = 0;
        for (tab.multi_req) |req| {
            var cols: [8]usize = undefined;
            for (req.cols[0..req.n], 0..) |c, i| cols[i] = c;
            _ = tab.multiNdvOf(gpa, cols[0..req.n]);
            sets += 1;
            if (sets >= 4096) break;
        }
        if (std.c.getenv("ZHDB_EXPLAIN") != null and (tab.pair_req.len + tab.triple_req.len + tab.multi_req.len) > 0) {
            std.debug.print("[stats] {s}: ndv collected {d} pair(s) + {d} triple(s) + {d} set(s) (requested {d}/{d}/{d})\n", .{
                name, pairs, triples, sets, tab.pair_req.len, tab.triple_req.len, tab.multi_req.len,
            });
        }
    }
    {
        var pairs_done: usize = 0;
        for (t.or_req.items) |*r| {
            if (r.done) continue;
            self.measureOrReq(t, r);
            pairs_done += 1;
        }
        if (std.c.getenv("ZHDB_EXPLAIN") != null and pairs_done > 0) {
            std.debug.print("[stats] {s}: or pairs measured={d} resident={d} bytes={d}\n", .{
                name,
                pairs_done,
                t.or_req.items.len,
                t.or_bytes,
            });
        }
    }
    return .{ .affected = 0 };
}

pub fn ensureStats(self: *Engine, name: []const u8) void {
    if (std.mem.startsWith(u8, name, "pg_")) return;
    const t = self.find(name) orelse return;
    if (t.stats.len == t.cols.len and t.rows.items.len > 0) return;
    _ = self.execAnalyze(name) catch {};
}
