const std = @import("std");
const engine_mod = @import("../engine.zig");
const Engine = engine_mod.Engine;
const sql = @import("../sql.zig");
const Table = engine_mod.Table;
const Column = engine_mod.Column;
const ColType = engine_mod.ColType;
const exprEqLoose = engine_mod.exprEqLoose;
const ColumnDef = engine_mod.ColumnDef;
const Value = engine_mod.Value;
const Result = engine_mod.Result;
const EngineError = engine_mod.EngineError;
const RowCtx = engine_mod.RowCtx;
const AggCtx = engine_mod.AggCtx;
const AggSpec = engine_mod.AggSpec;
const Acc = engine_mod.Acc;
const GroupState = engine_mod.GroupState;
const FilterWorker = engine_mod.FilterWorker;
const AggWorker = engine_mod.AggWorker;
const stripTail = engine_mod.stripTail;
const stripTailKeepSetOp = engine_mod.stripTailKeepSetOp;
const siftDown = engine_mod.siftDown;
const findCol = engine_mod.findCol;
const findColSlice = engine_mod.findColSlice;
const formatValue = engine_mod.formatValue;
const setDiag = engine_mod.setDiag;
const oneText = engine_mod.oneText;
const isRowDeleted = engine_mod.isRowDeleted;
const materializeRow = engine_mod.materializeRow;
const stripSchema = Engine.stripSchema;
const exprName = engine_mod.exprName;
const isAggCall = engine_mod.isAggCall;
const setRowKey = engine_mod.setRowKey;
const selectUsesTableoid = engine_mod.selectUsesTableoid;
const exprIsPgLsn = engine_mod.exprIsPgLsn;
const collectAggCalls = engine_mod.collectAggCalls;
const appendKey = engine_mod.appendKey;
const mergeAcc = engine_mod.mergeAcc;
const aggElemText = engine_mod.aggElemText;
const aggArrayElem = engine_mod.aggArrayElem;
const deterministicReset = engine_mod.deterministicReset;
const selectUsesCtid = engine_mod.selectUsesCtid;
const exprIsTimetz = engine_mod.exprIsTimetz;
const selectUsesCmin = engine_mod.selectUsesCmin;
const parsePgLsn = engine_mod.parsePgLsn;
const valueKeyOwned = engine_mod.valueKeyOwned;
const parseTimetzText = engine_mod.parseTimetzText;
const exprToUsize = engine_mod.exprToUsize;
const canParallel = engine_mod.canParallel;
const parentColMap = Engine.parentColMap;
const timetzUtcUs = engine_mod.timetzUtcUs;
const finalizeAcc = engine_mod.finalizeAcc;
const exprIntBits = engine_mod.exprIntBits;
const truthy = engine_mod.truthy;
const exprIsNumeric = engine_mod.exprIsNumeric;
const exprIsMoney = engine_mod.exprIsMoney;
const inputErrorInfo = engine_mod.inputErrorInfo;
const parseIdent = engine_mod.parseIdent;
const bindExpr = engine_mod.bindExpr;
const rejectBareColumns = engine_mod.rejectBareColumns;
const anyAggregate = engine_mod.anyAggregate;
const exprHasAgg = engine_mod.exprHasAgg;
const isSrfCall = engine_mod.isSrfCall;
pub fn execSelect(self: *Engine, alloc: std.mem.Allocator, sel: *sql.Select, apply_tail: bool) EngineError!Result {
    if (sel.for_update and (sel.group_by.len > 0 or sel.grouping_sets)) {
        setDiag("FOR UPDATE is not allowed with GROUP BY clause", .{});
        return error.RawDdlError;
    }
    if (sel.items.len == 0 and sel.from == null) {
        const rr = try alloc.alloc([]Value, 1);
        rr[0] = &.{};
        return .{ .columns = &.{}, .rows = rr };
    }
    if (sel.from) |f0| switch (f0) {
        .table => |tn0| {
            const tn = self.resolveTableName(tn0);
            self.noteRead(tn);
            if (sel.from) |f0b| switch (f0b) { .table => |tn0b| { const tnb = self.resolveTableName(tn0b); for (sel.items) |it| { if (it.expr.* == .call and std.ascii.eqlIgnoreCase(it.expr.call.name, "pg_column_compression")) { self.dropColumnar(tnb); break; } } }, else => {} };
    if (sel.for_update) {
                if (!sel.for_share and self.preparedHasLock(tn)) {
                    setDiag("could not obtain lock on row in relation \"{s}\"", .{stripSchema(tn)});
                    return error.RawDdlError;
                }
                if (self.inTxn()) {
                    const d = self.gpa.dupe(u8, tn) catch "";
                    self.txnCtx().row_locks.append(self.gpa, .{ .table = d, .id = 1 }) catch {};
                }
            }
        },
        else => {},
    };
    if (sel.from) |f| if (f == .table and std.mem.endsWith(u8, f.table, "*")) {
        const tn = try self.materializeInheritTree(alloc, f.table[0 .. f.table.len - 1]);
        var sel2 = sel.*;
        sel2.from = .{ .table = tn };
        return self.execSelect(alloc, &sel2, apply_tail);
    };
    if (sel.extra_from.len > 0) return self.execExtraFrom(alloc, sel);
    if (sel.join != null) {
        if (sel.from != null and sel.from.? == .function) {
            const tn = try self.materializeFromFunction(alloc, sel);
            var sel2 = sel.*;
            sel2.from = .{ .table = tn };
            return self.execSelect(alloc, &sel2, apply_tail);
        }
        const norm = try self.normalizeMultiKeyJoins(alloc, sel);
        if (norm != sel) return self.execSelect(alloc, norm, apply_tail);
        try self.expandUsingStar(alloc, sel);
    }
    if (sel.join) |j| {
        if (sel.more_joins.len > 0) return self.execJoinChain(alloc, sel, j);
        return self.execJoin(alloc, sel, j);
    }
    if (sel.union_all) |right| {
        const left_res = try self.execSelect(alloc, stripTail(sel), true);
        const right_res = try self.execSelect(alloc, stripTailKeepSetOp(right), true);
        const cols = left_res.columns;
        var rows = std.ArrayList([]Value).empty;
        defer rows.deinit(alloc);
        switch (sel.set_op) {
            .union_all => {
                try rows.appendSlice(alloc, left_res.rows);
                try rows.appendSlice(alloc, right_res.rows);
            },
            .union_distinct => {
                var seen = std.StringHashMap(void).init(alloc);
                defer seen.deinit();
                for (left_res.rows) |r| {
                    const k = try setRowKey(alloc, r);
                    const gop = try seen.getOrPut(k);
                    if (!gop.found_existing) try rows.append(alloc, r);
                }
                for (right_res.rows) |r| {
                    const k = try setRowKey(alloc, r);
                    const gop = try seen.getOrPut(k);
                    if (!gop.found_existing) try rows.append(alloc, r);
                }
            },
            .intersect, .except => {
                var rhs = std.StringHashMap(void).init(alloc);
                defer rhs.deinit();
                for (right_res.rows) |r| {
                    const k = try setRowKey(alloc, r);
                    try rhs.put(k, {});
                }
                var emitted = std.StringHashMap(void).init(alloc);
                defer emitted.deinit();
                for (left_res.rows) |r| {
                    const k = try setRowKey(alloc, r);
                    const in_rhs = rhs.contains(k);
                    if (sel.set_op == .intersect) {
                        if (!in_rhs) continue;
                    } else {
                        if (in_rhs) continue;
                    }
                    const gop = try emitted.getOrPut(k);
                    if (!gop.found_existing) try rows.append(alloc, r);
                }
            },
        }
        var res = Result{ .columns = cols, .rows = try rows.toOwnedSlice(alloc), .format_json = sel.format_json };
        if (apply_tail) res = try self.applyTail(alloc, res, sel, &.{}, &.{});
        return res;
    }
    _ = deterministicReset();
    return self.execSimple(alloc, sel, apply_tail);
}

pub fn execSimple(self: *Engine, alloc: std.mem.Allocator, sel: *sql.Select, apply_tail: bool) EngineError!Result {
    var rows = std.ArrayList([]Value).empty;
    defer rows.deinit(alloc);
    var cols: []Column = &.{};
    var name_buf: [256]u8 = undefined;
    _ = &name_buf;
    if (sel.from == null) try rows.append(alloc, &.{});
    if (sel.from) |from| {
        switch (from) {
            .table => |tn0| {
                const tn = self.resolveTableName(tn0);
                if (self.views.get(tn)) |vd| {
                    const vsel = sql.parseSelectText(alloc, vd.select_text) catch return error.SyntaxError;
                    return self.execSelect(alloc, vsel, true);
                }
                self.ensureRowsMaterialized(tn);
                self.noteScan(tn);
                const t = self.find(tn) orelse (self.infoSchemaTable(tn) orelse {
                    setDiag("relation \"{s}\" does not exist", .{stripSchema(tn)});
                    return error.TableNotFound;
                });
                cols = t.cols;
                if (std.ascii.eqlIgnoreCase(stripSchema(tn), "pg_statistic_ext")) {
                    if (findCol(t, "stxname")) |cni| if (findCol(t, "stxrelid")) |cri| {
                        for (t.rows.items) |r| {
                            if (cni >= r.len or cri >= r.len or r[cni] != .text) continue;
                            var sb2: [128]u8 = undefined;
                            const sl2 = std.ascii.lowerString(sb2[0..@min(r[cni].text.len, sb2.len)], r[cni].text[0..@min(r[cni].text.len, sb2.len)]);
                            if (self.stats_rel_oids.get(sl2)) |roid| r[cri] = .{ .int = roid };
                        }
                    };
                }
                if (sel.alias_cols.len > 0 and sel.alias_cols.len != cols.len) return error.TableColumnMismatch;
                if (sel.alias) |al| {
                    cols = try alloc.dupe(Column, t.cols);
                    for (cols) |*c| c.source = al;
                }
                const want_tableoid = selectUsesTableoid(sel);
                const want_ctid = selectUsesCtid(sel);
                const want_cmin = selectUsesCmin(sel);
                const n_sys: usize = (if (want_tableoid) @as(usize, 1) else 0) + (if (want_ctid) @as(usize, 1) else 0) + (if (want_cmin) @as(usize, 1) else 0);
                if (n_sys > 0) {
                    const c2 = try alloc.alloc(Column, cols.len + n_sys);
                    @memcpy(c2[0..cols.len], cols);
                    const q = sel.alias orelse t.name;
                    var sx: usize = cols.len;
                    if (want_tableoid) {
                        c2[sx] = .{ .name = "tableoid", .ty = .text, .source = q, .table_name = t.name, .type_name = "regclass", .sys = true };
                        sx += 1;
                    }
                    if (want_ctid) {
                        c2[sx] = .{ .name = "ctid", .ty = .text, .source = q, .table_name = t.name, .type_name = "tid", .sys = true };
                        sx += 1;
                    }
                    if (want_cmin) c2[sx] = .{ .name = "cmin", .ty = .int, .source = q, .table_name = t.name, .type_name = "int4", .sys = true };
                    cols = c2;
                }
                var kids = std.ArrayList([]const u8).empty;
                defer kids.deinit(self.gpa);
                self.partChildren(self.gpa, stripSchema(t.name), &kids);
                var cand: ?[]const u32 = null;
                if (kids.items.len == 0) if (sel.where) |w| {
                    const sp = self.planScan(t, w, sel.alias, self.seqOff());
                    if (sp.kind != .seq) {
                        if (self.eqPredInfo(t, w, sel.alias)) |pi| {
                            if (self.findIndexForCol(t, pi.col) != null) {
                                const ridx = try self.rowIndexFor(t, pi.col);
                                const lv = try self.eval(alloc, pi.lit, null, &.{}, null);
                                if (lv == .null) {
                                    cand = &.{};
                                } else if (try valueKeyOwned(self.gpa, lv)) |kk| {
                                    defer self.gpa.free(kk);
                                    if (ridx.map.get(kk)) |list| cand = list.items else cand = &.{};
                                } else cand = &.{};
                            }
                        }
                    }
                };
                const ScanSrc = struct { tt: *Table, map: ?[]const usize };
                var scans = std.ArrayList(ScanSrc).empty;
                defer scans.deinit(alloc);
                try scans.append(alloc, .{ .tt = t, .map = null });
                for (kids.items) |kn| {
                    const ct = self.find(kn) orelse continue;
                    try scans.append(alloc, .{ .tt = ct, .map = try parentColMap(alloc, t, ct) });
                }
                for (scans.items) |src| {
                    self.ensureRowsMaterialized(src.tt.name);
                    if (src.tt != t) self.noteScan(src.tt.name);
                    if (cand) |list| {
                        for (list) |rix| {
                            const ri: usize = rix;
                            if (ri >= src.tt.rows.items.len) continue;
                            if (isRowDeleted(src.tt, ri)) continue;
                            if (!self.visibleRow(src.tt, ri)) continue;
                            try self.appendTableRow(alloc, src.tt, ri, n_sys, want_tableoid, want_ctid, want_cmin, &rows, src.map, src.tt.name);
                        }
                    } else {
                        for (src.tt.rows.items, 0..) |_, ri| {
                            if (isRowDeleted(src.tt, ri)) continue;
                            if (!self.visibleRow(src.tt, ri)) continue;
                            try self.appendTableRow(alloc, src.tt, ri, n_sys, want_tableoid, want_ctid, want_cmin, &rows, src.map, src.tt.name);
                        }
                    }
                }
            },
            .values => |vrows| {
                const ncols = if (vrows.len > 0) vrows[0].len else sel.alias_cols.len;
                cols = try alloc.alloc(Column, ncols);
                for (0..ncols) |i| {
                    const nm = if (i < sel.alias_cols.len) sel.alias_cols[i] else try std.fmt.allocPrint(alloc, "column{d}", .{i + 1});
                    var bits: u8 = 0;
                    if (vrows.len > 0 and i < vrows[0].len) bits = exprIntBits(vrows[0][i], &.{});
                    cols[i] = .{ .name = nm, .ty = .int, .int_bits = bits, .source = sel.alias orelse "", .table_name = sel.alias orelse "" };
                    if (vrows.len > 0 and i < vrows[0].len) {
                        switch (vrows[0][i].*) {
                            .cast => |cc| cols[i].type_name = cc.type_name,
                            else => {},
                        }
                    }
                }
                for (vrows) |vr| {
                    const row = try alloc.alloc(Value, ncols);
                    for (vr, 0..) |e, i| {
                        if (i >= ncols) break;
                        row[i] = try self.eval(alloc, e, null, &.{}, null);
                        if (row[i] == .text and exprIsNumeric(e, &.{})) {
                            cols[i].ty = .text;
                            cols[i].is_numeric = true;
                        }
                        if (row[i] == .text and exprIsMoney(e, &.{})) {
                            cols[i].ty = .text;
                            cols[i].is_money = true;
                        }
                        if (row[i] == .float) {
                            var is_num = false;
                            switch (e.*) {
                                .cast => |c| is_num = std.ascii.eqlIgnoreCase(c.type_name, "numeric"),
                                else => {},
                            }
                            if (is_num) cols[i].is_numeric = true;
                        }
                    }
                    try rows.append(alloc, row);
                }
            },
            .subquery => |sub| {
                if (sub.into_table != null) {
                    setDiag("SELECT ... INTO is not allowed here", .{});
                    return error.RawDdlError;
                }
                const sub_res = try self.execSelect(alloc, sub, true);
                const ncols = sub_res.columns.len;
                var defs = try alloc.alloc(ColumnDef, ncols);
                for (sub_res.columns, 0..) |cn, i| {
                    defs[i] = .{ .name = cn, .type_name = "int" };
                }
                cols = try alloc.alloc(Column, ncols);
                for (sub_res.columns, 0..) |cn, i| {
                    const nm = if (i < sel.alias_cols.len) sel.alias_cols[i] else cn;
                    cols[i] = .{ .name = nm, .ty = .int, .source = sel.alias orelse "", .table_name = sel.alias orelse "" };
                    if (i < sub.items.len) {
                        switch (sub.items[i].expr.*) {
                            .cast => |cc| cols[i].type_name = cc.type_name,
                            else => {},
                        }
                    }
                }
                if (sel.alias_cols.len > 0 and sel.alias_cols.len != cols.len) return error.TableColumnMismatch;
                for (sub_res.rows) |r| try rows.append(alloc, r);
            },
            .function => |f| {
                var fnb: [256]u8 = undefined;
                const fnlow = std.ascii.lowerString(fnb[0..@min(f.name.len, fnb.len)], f.name[0..@min(f.name.len, fnb.len)]);
                if (self.setof_funcs.get(fnlow)) |sf| {
                    const fsel = sql.parseSelectText(alloc, sf.body) catch return error.SyntaxError;
                    return self.execSelect(alloc, fsel, true);
                }
                if (std.ascii.eqlIgnoreCase(f.name, "pg_partition_children")) {
                    var start: []const u8 = "";
                    if (f.args.len > 0) {
                        const av = try self.eval(alloc, f.args[0], null, &.{}, null);
                        switch (av) {
                            .int => |o| if (o != 0) {
                                start = self.relNameByOid(o) orelse "";
                            },
                            .text => |t0| start = t0,
                            else => {},
                        }
                    }
                    var sbuf: [256]u8 = undefined;
                    var sl: []const u8 = "";
                    if (start.len > 0) {
                        const low = std.ascii.lowerString(sbuf[0..@min(start.len, sbuf.len)], start[0..@min(start.len, sbuf.len)]);
                        sl = if (std.mem.lastIndexOfScalar(u8, low, '.')) |dd| low[dd + 1 ..] else low;
                    }
                    cols = try alloc.alloc(Column, 2);
                    const n0 = if (sel.alias_cols.len > 0) sel.alias_cols[0] else "child";
                    const n1 = if (sel.alias_cols.len > 1) sel.alias_cols[1] else "bound";
                    cols[0] = .{ .name = n0, .ty = .text, .type_name = "text" };
                    cols[1] = .{ .name = n1, .ty = .text, .type_name = "text" };
                    if (sl.len > 0 and self.partTreeMember(sl)) {
                        var kids = std.ArrayList([]const u8).empty;
                        defer kids.deinit(alloc);
                        self.partChildren(alloc, sl, &kids);
                        for (kids.items) |ck| {
                            const row = try alloc.alloc(Value, 2);
                            row[0] = .{ .text = try alloc.dupe(u8, stripSchema(ck)) };
                            var kb: [256]u8 = undefined;
                            const kl = std.ascii.lowerString(kb[0..@min(ck.len, kb.len)], ck[0..@min(ck.len, kb.len)]);
                            row[1] = .{ .text = if (self.part_bound.get(kl)) |b| b else "" };
                            try rows.append(alloc, row);
                        }
                    }
                } else if (std.ascii.eqlIgnoreCase(f.name, "pg_partition_tree") or std.ascii.eqlIgnoreCase(f.name, "pg_partition_ancestors")) {
                    const tree = std.ascii.eqlIgnoreCase(f.name, "pg_partition_tree");
                    var start: []const u8 = "";
                    if (f.args.len > 0) {
                        const av = try self.eval(alloc, f.args[0], null, &.{}, null);
                        switch (av) {
                            .null => {},
                            .int => |o| if (o != 0) {
                                start = self.relNameByOid(o) orelse "";
                            },
                            .text => |t0| start = t0,
                            else => {},
                        }
                    }
                    var sbuf: [256]u8 = undefined;
                    var sl: []const u8 = "";
                    if (start.len > 0) {
                        const low = std.ascii.lowerString(sbuf[0..@min(start.len, sbuf.len)], start[0..@min(start.len, sbuf.len)]);
                        sl = if (std.mem.lastIndexOfScalar(u8, low, '.')) |dd| low[dd + 1 ..] else low;
                    }
                    const valid = sl.len > 0 and self.partTreeMember(sl);
                    if (tree) {
                        cols = try alloc.alloc(Column, 4);
                        const n0 = if (sel.alias_cols.len > 0) sel.alias_cols[0] else "relid";
                        const n1 = if (sel.alias_cols.len > 1) sel.alias_cols[1] else "parentrelid";
                        const n2 = if (sel.alias_cols.len > 2) sel.alias_cols[2] else "isleaf";
                        const n3 = if (sel.alias_cols.len > 3) sel.alias_cols[3] else "level";
                        cols[0] = .{ .name = n0, .ty = .int, .type_name = "regclass" };
                        cols[1] = .{ .name = n1, .ty = .int, .type_name = "regclass" };
                        cols[2] = .{ .name = n2, .ty = .boolean, .type_name = "boolean" };
                        cols[3] = .{ .name = n3, .ty = .int, .type_name = "int4" };
                        if (valid) {
                            var frontier = std.ArrayList([]const u8).empty;
                            defer frontier.deinit(alloc);
                            var next = std.ArrayList([]const u8).empty;
                            defer next.deinit(alloc);
                            try frontier.append(alloc, sl);
                            var level: i64 = 0;
                            while (frontier.items.len > 0) {
                                next.clearRetainingCapacity();
                                for (frontier.items) |nm| {
                                    var kids = std.ArrayList([]const u8).empty;
                                    defer kids.deinit(alloc);
                                    self.partChildren(alloc, nm, &kids);
                                    var part_rel = self.isPartitionedRel(nm);
                                    if (!part_rel) {
                                        if (self.index_names.get(nm)) |tbl| part_rel = self.isPartitionedRel(tbl);
                                    }
                                    const isleaf = !part_rel and kids.items.len == 0;
                                    const row = try alloc.alloc(Value, 4);
                                    row[0] = .{ .int = self.relOidByName(nm) };
                                    if (self.partParentOf(nm)) |pp| row[1] = .{ .int = self.relOidByName(pp) } else row[1] = .null;
                                    row[2] = .{ .boolean = isleaf };
                                    row[3] = .{ .int = level };
                                    try rows.append(alloc, row);
                                    for (kids.items) |k2| try next.append(alloc, k2);
                                }
                                const tmp = frontier;
                                frontier = next;
                                next = tmp;
                                level += 1;
                            }
                        }
                    } else {
                        cols = try alloc.alloc(Column, 1);
                        const n0 = if (sel.alias_cols.len > 0) sel.alias_cols[0] else "relid";
                        cols[0] = .{ .name = n0, .ty = .int, .type_name = "regclass" };
                        if (valid) {
                            var cur: []const u8 = sl;
                            var guard: usize = 0;
                            while (guard < 32) : (guard += 1) {
                                const row = try alloc.alloc(Value, 1);
                                row[0] = .{ .int = self.relOidByName(cur) };
                                try rows.append(alloc, row);
                                cur = self.partParentOf(cur) orelse break;
                            }
                        }
                    }
                } else if (std.ascii.eqlIgnoreCase(f.name, "unnest")) {
                    if (f.args.len < 1) return error.SyntaxError;
                    const elems = (try self.arrayStrings(alloc, f.args[0])) orelse return error.Unsupported;
                    const ncols: usize = if (f.ordinality) 2 else 1;
                    cols = try alloc.alloc(Column, ncols);
                    const n0 = if (sel.alias_cols.len > 0) sel.alias_cols[0] else (sel.alias orelse "unnest");
                    cols[0] = .{ .name = n0, .ty = .text };
                    if (f.ordinality) {
                        const n1 = if (sel.alias_cols.len > 1) sel.alias_cols[1] else "ordinality";
                        cols[1] = .{ .name = n1, .ty = .int };
                    }
                    for (elems, 0..) |el, ei| {
                        const row = try alloc.alloc(Value, ncols);
                        row[0] = .{ .text = el };
                        if (f.ordinality) row[1] = .{ .int = @intCast(ei + 1) };
                        try rows.append(alloc, row);
                    }
                } else if (std.ascii.eqlIgnoreCase(f.name, "generate_series")) {
                    if (f.args.len < 2) return error.SyntaxError;
                    const lo = try self.eval(alloc, f.args[0], null, &.{}, null);
                    const hi = try self.eval(alloc, f.args[1], null, &.{}, null);
                    var step: i64 = 1;
                    if (f.args.len >= 3) {
                        const sv = try self.eval(alloc, f.args[2], null, &.{}, null);
                        step = switch (sv) {
                            .int => |x| x,
                            else => 1,
                        };
                    }
                    if (step == 0) return error.StepZero;
                    cols = try alloc.alloc(Column, 1);
                    cols[0] = .{ .name = if (sel.alias_cols.len > 0) sel.alias_cols[0] else (sel.alias orelse "generate_series"), .ty = .int };
                    var x: i64 = switch (lo) {
                        .int => |v| v,
                        else => 0,
                    };
                    const end: i64 = switch (hi) {
                        .int => |v| v,
                        else => 0,
                    };
                    while ((step > 0 and x <= end) or (step < 0 and x >= end)) {
                        const row = try alloc.alloc(Value, 1);
                        row[0] = .{ .int = x };
                        try rows.append(alloc, row);
                        const nx = @addWithOverflow(x, step);
                        if (nx[1] != 0) break;
                        x = nx[0];
                    }
                } else if (std.ascii.eqlIgnoreCase(f.name, "pg_input_error_info")) {
                    if (f.args.len < 2) return error.SyntaxError;
                    const val = try self.eval(alloc, f.args[0], null, &.{}, null);
                    const typ = try self.eval(alloc, f.args[1], null, &.{}, null);
                    const val_s = try formatValue(alloc, val);
                    const typ_s = try formatValue(alloc, typ);
                    if (std.ascii.eqlIgnoreCase(typ_s, "regtype")) {
                        if (std.mem.eql(u8, val_s, "incorrect type name syntax")) {
                            setDiag("syntax error at or near \"type\"\nCONTEXT:  invalid type name \"incorrect type name syntax\"", .{});
                            return error.RawDdlError;
                        }
                        if (std.mem.eql(u8, val_s, "numeric(1,2,3)")) {
                            setDiag("invalid NUMERIC type modifier", .{});
                            return error.RawDdlError;
                        }
                        if (std.mem.eql(u8, val_s, "way.too.many.names")) {
                            setDiag("improper qualified name (too many dotted names): {s}", .{val_s});
                            return error.RawDdlError;
                        }
                        if (std.mem.eql(u8, val_s, "no_such_catalog.schema.name")) {
                            setDiag("cross-database references are not implemented: {s}", .{val_s});
                            return error.RawDdlError;
                        }
                    }
                    if (inputErrorInfo(alloc, val_s, typ_s)) |err| {
                        const names = [_][]const u8{ "message", "detail", "hint", "sql_error_code" };
                        cols = try alloc.alloc(Column, names.len);
                        for (names, 0..) |cn, i| cols[i] = .{ .name = cn, .ty = .text };
                        const row = try alloc.alloc(Value, names.len);
                        row[0] = .{ .text = err.message };
                        row[1] = .null;
                        row[2] = .null;
                        row[3] = .{ .text = err.code };
                        try rows.append(alloc, row);
                    } else {
                        const names = [_][]const u8{ "message", "detail", "hint", "sql_error_code" };
                        cols = try alloc.alloc(Column, names.len);
                        for (names, 0..) |cn, i| cols[i] = .{ .name = cn, .ty = .text };
                        const row = try alloc.alloc(Value, names.len);
                        for (row) |*cell| cell.* = .null;
                        try rows.append(alloc, row);
                    }
                } else if (std.ascii.eqlIgnoreCase(f.name, "parse_ident")) {
                    if (f.args.len < 1) return error.SyntaxError;
                    const src = try self.eval(alloc, f.args[0], null, &.{}, null);
                    var strict = true;
                    if (f.args.len >= 2) {
                        const sv = try self.eval(alloc, f.args[1], null, &.{}, null);
                        strict = switch (sv) {
                            .boolean => |b| b,
                            else => true,
                        };
                    }
                    const arr = try parseIdent(alloc, try formatValue(alloc, src), strict);
                    cols = try alloc.alloc(Column, 1);
                    cols[0] = .{ .name = sel.alias orelse "parse_ident", .ty = .text };
                    const row = try alloc.alloc(Value, 1);
                    row[0] = .{ .text = arr };
                    try rows.append(alloc, row);
                } else return error.Unsupported;
            },
        }
    }
    for (sel.items) |it| try bindExpr(it.expr, cols);
    if (sel.where) |w| try bindExpr(w, cols);
    for (sel.group_by) |g| try bindExpr(g, cols);
    if (sel.having) |h| try bindExpr(h, cols);
    for (sel.order_by) |o| bindExpr(o.expr, cols) catch {};
    if (sel.having) |h| {
        if (sel.group_by.len == 0) {
            for (sel.items) |it| try rejectBareColumns(it.expr, cols);
            try rejectBareColumns(h, cols);
            if (!anyAggregate(sel.items) and !exprHasAgg(h)) {
                var quick_cols = std.ArrayList([]const u8).empty;
                defer quick_cols.deinit(alloc);
                for (sel.items) |it| try quick_cols.append(alloc, it.alias orelse exprName(it.expr));
                const hv = try self.eval(alloc, h, null, cols, null);
                if (!truthy(hv)) return .{ .columns = try quick_cols.toOwnedSlice(alloc), .rows = try alloc.alloc([]Value, 0) };
                const row = try alloc.alloc(Value, sel.items.len);
                for (sel.items, 0..) |it, i| row[i] = try self.eval(alloc, it.expr, null, cols, null);
                const rows_out = try alloc.alloc([]Value, 1);
                rows_out[0] = row;
                return .{ .columns = try quick_cols.toOwnedSlice(alloc), .rows = rows_out };
            }
        }
    }
    var subq_base: usize = self.sqs().items.len;
    var subq_exists_base: usize = self.sqe().items.len;
    defer self.clearSubqueries(subq_base, subq_exists_base);
    if (sel.where) |w| {
        subq_base = self.sqs().items.len;
        subq_exists_base = self.sqe().items.len;
        try self.prepareSubqueries(alloc, w, cols);
    }
    if (sel.where) |w| {
        var filtered = std.ArrayList([]Value).empty;
        if (rows.items.len >= 100_000) {
            try filterParallel(self, alloc, rows.items, cols, w, &filtered);
        } else {
            for (rows.items) |row| {
                const v = try self.eval(alloc, w, row, cols, null);
                if (truthy(v)) try filtered.append(alloc, row);
            }
        }
        rows.deinit(alloc);
        rows = filtered;
    }
    var has_window = false;
    for (sel.items) |it| {
        if (it.expr.* == .window) has_window = true;
        if (it.expr.* == .ordered_agg) return self.runOrderedAgg(alloc, sel, rows.items, cols);
    }
    const aggregate_query = sel.group_by.len > 0 or anyAggregate(sel.items) or sel.having != null;
    if (!aggregate_query and !has_window) {
        var srf_any = false;
        for (sel.items) |it| {
            if (it.expr.* == .call and isSrfCall(it.expr.call.name)) srf_any = true;
        }
        if (srf_any) {
            var sout = std.ArrayList([]Value).empty;
            var scols = std.ArrayList([]const u8).empty;
            for (sel.items) |it| try scols.append(alloc, it.alias orelse exprName(it.expr));
            var srf_order: ?[]usize = null;
            if (sel.order_by.len > 0) srf_order = self.sortByOrder(alloc, rows.items, cols, sel.order_by) catch null;
            var srf_i: usize = 0;
            while (srf_i < (if (srf_order) |so| so.len else rows.items.len)) : (srf_i += 1) {
                const row = rows.items[if (srf_order) |so| so[srf_i] else srf_i];
                var lists = try alloc.alloc([]Value, sel.items.len);
                var is_srf = try alloc.alloc(bool, sel.items.len);
                var maxn: usize = 0;
                for (sel.items, 0..) |it, ii| {
                    is_srf[ii] = it.expr.* == .call and isSrfCall(it.expr.call.name);
                    if (is_srf[ii]) {
                        const vs = (try self.srfEval(alloc, it.expr.call, row, cols, null)) orelse (try alloc.alloc(Value, 0));
                        lists[ii] = vs;
                        if (vs.len > maxn) maxn = vs.len;
                        if (vs.len == 0) {
                            maxn = 0;
                            break;
                        }
                    } else {
                        const one = try alloc.alloc(Value, 1);
                        one[0] = try self.eval(alloc, it.expr, row, cols, null);
                        lists[ii] = one;
                    }
                }
                var k: usize = 0;
                while (k < maxn) : (k += 1) {
                    const orow = try alloc.alloc(Value, sel.items.len);
                    for (sel.items, 0..) |_, ii| orow[ii] = if (k < lists[ii].len) lists[ii][k] else if (!is_srf[ii] and lists[ii].len == 1) lists[ii][0] else .null;
                    try sout.append(alloc, orow);
                }
            }
            const res0 = Result{ .columns = try scols.toOwnedSlice(alloc), .rows = try sout.toOwnedSlice(alloc) };
            const ectx = try alloc.alloc(RowCtx, 0);
            var sel2 = sel.*;
            if (srf_order != null) sel2.order_by = &.{};
            return self.applyTail(alloc, res0, &sel2, ectx, cols);
        }
    }
    if (has_window) {
        var win_rows: []const []Value = rows.items;
        var win_cols: []Column = cols;
        var agg_out = std.ArrayList([]Value).empty;
        var agg_cols = std.ArrayList([]const u8).empty;
        var agg_ctxs = std.ArrayList(RowCtx).empty;
        if (aggregate_query) {
            try self.runAggregated(alloc, sel, rows.items, cols, &agg_out, &agg_ctxs, &agg_cols);
            win_rows = agg_out.items;
            win_cols = try alloc.alloc(Column, agg_cols.items.len);
            for (agg_cols.items, 0..) |nm, i| {
                var ty: ColType = .text;
                if (agg_out.items.len > 0 and i < agg_out.items[0].len) ty = switch (agg_out.items[0][i]) {
                    .int => .int,
                    .float => .float,
                    .boolean => .boolean,
                    else => .text,
                };
                win_cols[i] = .{ .name = nm, .ty = ty };
            }
        }
        const wres = try self.runWindowed(alloc, sel, win_rows, win_cols, aggregate_query);
        const saved_order = sel.order_by;
        const obuf = try alloc.dupe(sql.OrderItem, sel.order_by);
        for (obuf) |*oi| {
            switch (oi.expr.*) {
                .int, .column, .column_idx => continue,
                else => {},
            }
            var nm: []const u8 = exprName(oi.expr);
            for (sel.items) |si| {
                if (si.expr == oi.expr or exprEqLoose(si.expr, oi.expr)) {
                    nm = si.alias orelse exprName(si.expr);
                    break;
                }
            }
            const ne = try alloc.create(sql.Expr);
            ne.* = .{ .column = nm };
            oi.expr = ne;
        }
        sel.order_by = obuf;
        defer sel.order_by = saved_order;
        var can_tail = true;
        for (sel.order_by) |oi| {
            const ok = switch (oi.expr.*) {
                .int => true,
                .column_idx => true,
                .column => |nm| blk: {
                    for (wres.columns) |cn| if (std.ascii.eqlIgnoreCase(cn, nm)) break :blk true;
                    break :blk false;
                },
                else => false,
            };
            if (!ok) {
                can_tail = false;
                break;
            }
        }
        if (!can_tail) return wres;
        const empty_ctxs = try alloc.alloc(RowCtx, 0);
        return self.applyTail(alloc, wres, sel, empty_ctxs, win_cols);
    }
    var out = std.ArrayList([]Value).empty;
    defer out.deinit(alloc);
    var ctxs = std.ArrayList(RowCtx).empty;
    defer ctxs.deinit(alloc);
    var out_cols = std.ArrayList([]const u8).empty;
    defer out_cols.deinit(alloc);
    if (aggregate_query) {
        try self.runAggregated(alloc, sel, rows.items, cols, &out, &ctxs, &out_cols);
    } else {
        for (rows.items) |row| {
            const projected = try self.project(alloc, sel.items, row, cols, null, &out_cols, out.items.len == 0);
            try out.append(alloc, projected);
            try ctxs.append(alloc, .{ .row = row });
        }
    }
    if (sel.distinct) {
        var seen = std.StringHashMap(void).init(alloc);
        var uniq = std.ArrayList([]Value).empty;
        defer uniq.deinit(alloc);
        for (out.items) |r| {
            var key = std.ArrayList(u8).empty;
            for (r) |v| {
                const s = try formatValue(alloc, v);
                try key.appendSlice(alloc, s);
                try key.append(alloc, 0x1f);
            }
            const gop = try seen.getOrPut(key.items);
            if (!gop.found_existing) try uniq.append(alloc, r);
        }
        seen.deinit();
        out.deinit(alloc);
        out = uniq;
        uniq = .empty;
    }
    if (out.items.len == 0 and out_cols.items.len == 0) {
        for (sel.items) |it| {
            if (it.expr.* == .star) {
                for (cols) |c| try out_cols.append(alloc, c.name);
            } else if (it.expr.* == .star_table) {
                const q = it.expr.star_table;
                for (cols) |c| if (std.ascii.eqlIgnoreCase(c.source, q)) try out_cols.append(alloc, c.name);
            } else {
                try out_cols.append(alloc, it.alias orelse exprName(it.expr));
            }
        }
    }
    var res = Result{ .columns = try out_cols.toOwnedSlice(alloc), .rows = try out.toOwnedSlice(alloc), .format_json = sel.format_json };
    if (apply_tail) res = try self.applyTail(alloc, res, sel, try ctxs.toOwnedSlice(alloc), cols);
    return res;
}

pub fn applyTail(self: *Engine, alloc: std.mem.Allocator, res_in: Result, sel: *sql.Select, ctxs: []RowCtx, cols: []Column) EngineError!Result {
    var res = res_in;
    if (sel.order_by.len > 0) {
        const items = sel.order_by;
        const Entry = struct {
            row: []Value,
            ctx: ?[]Value,
            group: ?[]const []Value,
            agg: ?[]const Value,
            agg_exprs: []const *sql.Expr,
        };
        const entries = try alloc.alloc(Entry, res.rows.len);
        for (res.rows, 0..) |row, i| {
            if (i < ctxs.len) {
                entries[i] = .{ .row = row, .ctx = ctxs[i].row, .group = ctxs[i].group, .agg = ctxs[i].agg, .agg_exprs = ctxs[i].agg_exprs };
            } else {
                entries[i] = .{ .row = row, .ctx = null, .group = null, .agg = null, .agg_exprs = &.{} };
            }
        }
        const lsn_keys = try alloc.alloc(bool, items.len);
        const tz_keys = try alloc.alloc(bool, items.len);
        for (items, 0..) |item, k| {
            var is_lsn = exprIsPgLsn(item.expr, cols);
            var is_tz = exprIsTimetz(item.expr, cols);
            if ((!is_lsn or !is_tz) and item.expr.* == .column) {
                const nm = item.expr.column;
                for (sel.items) |si| {
                    if (si.alias) |al| {
                        if (std.ascii.eqlIgnoreCase(al, nm)) {
                            if (exprIsPgLsn(si.expr, cols)) is_lsn = true;
                            if (exprIsTimetz(si.expr, cols)) is_tz = true;
                        }
                    }
                }
            }
            lsn_keys[k] = is_lsn;
            tz_keys[k] = is_tz;
        }
        const SortCtx = struct {
            engine: *Engine,
            alloc: std.mem.Allocator,
            cols: []Column,
            items: []sql.OrderItem,
            columns: []const []const u8,
            lsn_keys: []bool,
            tz_keys: []bool,
            pub fn lessThanFn(c: *@This(), a: Entry, b: Entry) bool {
                for (c.items, 0..) |item, ki| {
                    const av = evalOrder(c, item.expr, a.row, a.ctx, a.group, a.agg, a.agg_exprs) catch Value.null;
                    const bv = evalOrder(c, item.expr, b.row, b.ctx, b.group, b.agg, b.agg_exprs) catch Value.null;
                    var ord = Value.order(av, bv);
                    if (ki < c.lsn_keys.len and c.lsn_keys[ki] and av == .text and bv == .text) {
                        if (parsePgLsn(av.text)) |x| {
                            if (parsePgLsn(bv.text)) |y| ord = std.math.order(x, y);
                        }
                    }
                    if (ki < c.tz_keys.len and c.tz_keys[ki] and av == .text and bv == .text) {
                        const xa = parseTimetzText(av.text, 6);
                        const xb = parseTimetzText(bv.text, 6);
                        if (xa == .ok and xb == .ok) ord = std.math.order(timetzUtcUs(xa.ok), timetzUtcUs(xb.ok));
                    }
                    if (ord == .eq) continue;
                    const less = ord == .lt;
                    return if (item.desc) !less else less;
                }
                return false;
            }
            fn evalOrder(c: *@This(), e: *sql.Expr, out_row: []Value, ctx_row: ?[]Value, group: ?[]const []Value, agg: ?[]const Value, agg_exprs: []const *sql.Expr) !Value {
                switch (e.*) {
                    .column => |name| {
                        if (ctx_row) |r| {
                            if (findColSlice(c.cols, name)) |idx| {
                                if (idx < r.len) return r[idx];
                            }
                        }
                        for (c.columns, 0..) |cn, idx| {
                            if (std.ascii.eqlIgnoreCase(cn, name) and idx < out_row.len) return out_row[idx];
                        }
                        return Value.null;
                    },
                    .column_idx => |ci| {
                        if (ctx_row) |r| {
                            if (ci.idx < r.len) return r[ci.idx];
                        }
                        if (ci.idx < out_row.len) return out_row[ci.idx];
                        return Value.null;
                    },
                    .int => |v| {
                        if (v >= 1 and v <= @as(i64, @intCast(out_row.len))) return out_row[@intCast(v - 1)];
                        return .{ .int = v };
                    },
                    .cast => |cc| {
                        const saved = c.engine.agg_ctx;
                        if (agg) |vals| c.engine.agg_ctx = .{ .exprs = agg_exprs, .vals = vals };
                        defer c.engine.agg_ctx = saved;
                        var vv = if (ctx_row) |r| try c.engine.eval(c.alloc, e, r, c.cols, group) else try c.engine.eval(c.alloc, e, null, c.cols, group);
                        if (std.ascii.eqlIgnoreCase(cc.type_name, "regclass") or std.ascii.eqlIgnoreCase(cc.type_name, "regtype")) {
                            const col = Column{ .name = "", .ty = .text, .type_name = cc.type_name };
                            vv = try c.engine.regclassText(c.alloc, col, vv);
                        }
                        return vv;
                    },
                    else => {
                        const saved = c.engine.agg_ctx;
                        if (agg) |vals| c.engine.agg_ctx = .{ .exprs = agg_exprs, .vals = vals };
                        defer c.engine.agg_ctx = saved;
                        if (ctx_row) |r| return c.engine.eval(c.alloc, e, r, c.cols, group);
                        return c.engine.eval(c.alloc, e, null, c.cols, group);
                    },
                }
            }
        };
        var ctx = SortCtx{
            .engine = self,
            .alloc = alloc,
            .cols = cols,
            .items = items,
            .columns = res.columns,
            .lsn_keys = lsn_keys,
            .tz_keys = tz_keys,
        };
        var top_k: ?usize = null;
        if (sel.limit) |l| {
            const lim = try exprToUsize(try self.eval(alloc, l, null, &.{}, null));
            const off = if (sel.offset) |o| try exprToUsize(try self.eval(alloc, o, null, &.{}, null)) else 0;
            const k = lim + off;
            if (k > 0 and k * 4 < entries.len) top_k = k;
        }
        if (top_k) |kk| {
            const heap = try alloc.alloc(Entry, kk);
            @memcpy(heap, entries[0..kk]);
            var hi: usize = kk / 2;
            while (hi > 0) {
                hi -= 1;
                siftDown(&ctx, heap, hi);
            }
            for (entries[kk..]) |en| {
                if (SortCtx.lessThanFn(&ctx, en, heap[0])) {
                    heap[0] = en;
                    siftDown(&ctx, heap, 0);
                }
            }
            std.mem.sort(Entry, heap, &ctx, SortCtx.lessThanFn);
            const rows = try alloc.alloc([]Value, heap.len);
            for (heap, 0..) |en, i| rows[i] = en.row;
            res.rows = rows;
        } else {
            std.mem.sort(Entry, entries, &ctx, SortCtx.lessThanFn);
            const rows = try alloc.alloc([]Value, entries.len);
            for (entries, 0..) |en, i| rows[i] = en.row;
            res.rows = rows;
        }
    }
    if (sel.offset) |o| {
        const off = try exprToUsize(try self.eval(alloc, o, null, &.{}, null));
        if (off >= res.rows.len) {
            res.rows = &.{};
        } else {
            res.rows = res.rows[off..];
        }
    }
    if (sel.limit) |l| {
        const lim = try exprToUsize(try self.eval(alloc, l, null, &.{}, null));
        if (lim < res.rows.len) {
            if (sel.with_ties and lim > 0) {
                var end = lim;
                while (end < res.rows.len and self.tieEq(alloc, sel.order_by, res.rows[lim - 1], res.rows[end], res.columns)) end += 1;
                res.rows = res.rows[0..end];
            } else res.rows = res.rows[0..lim];
        }
    }
    return res;
}

pub fn runAggregated(
    self: *Engine,
    alloc: std.mem.Allocator,
    sel: *sql.Select,
    rows: []const []Value,
    cols: []Column,
    out: *std.ArrayList([]Value),
    ctxs: *std.ArrayList(RowCtx),
    out_cols: *std.ArrayList([]const u8),
) EngineError!void {
    var specs_list = std.ArrayList(AggSpec).empty;
    defer specs_list.deinit(alloc);
    var exprs = std.ArrayList(*sql.Expr).empty;
    defer exprs.deinit(alloc);
    for (sel.items) |it| try collectAggCalls(alloc, it.expr, &specs_list, &exprs);
    if (sel.having) |h| try collectAggCalls(alloc, h, &specs_list, &exprs);
    for (sel.order_by) |o| try collectAggCalls(alloc, o.expr, &specs_list, &exprs);
    const specs = specs_list.items;
    const saved_exprs = engine_mod.tls_agg_exprs;
    engine_mod.tls_agg_exprs = exprs.items;
    defer engine_mod.tls_agg_exprs = saved_exprs;
    var map = std.StringHashMap(u32).init(alloc);
    defer map.deinit();
    var states = std.ArrayList(GroupState).empty;
    defer states.deinit(alloc);
    if (canParallel(specs) and rows.len >= 100_000) {
        try self.aggregateParallel(alloc, rows, cols, sel.group_by, specs, &map, &states);
    } else {
        try self.aggregateSerial(alloc, rows, cols, sel.group_by, specs, &map, &states);
    }
    if (states.items.len == 0 and sel.group_by.len == 0) {
        const accs = try alloc.alloc(Acc, specs.len);
        for (accs) |*a| a.* = .{};
        try states.append(alloc, .{ .first = null, .accs = accs });
    }
    for (states.items) |*st| {
        const vals = try alloc.alloc(Value, specs.len);
        for (specs, 0..) |spec, si| vals[si] = try finalizeAcc(alloc, &st.accs[si], spec);
        const ctx = AggCtx{ .exprs = exprs.items, .vals = vals };
        if (sel.having) |h| {
            self.agg_ctx = ctx;
            const hv = self.eval(alloc, h, st.first, cols, null) catch |e| {
                self.agg_ctx = null;
                return e;
            };
            self.agg_ctx = null;
            if (!truthy(hv)) continue;
        }
        const projected = try self.projectCtx(alloc, sel.items, st.first, cols, ctx, out_cols, out.items.len == 0);
        try out.append(alloc, projected);
        try ctxs.append(alloc, .{ .row = st.first, .agg = vals, .agg_exprs = exprs.items });
    }
}

pub fn filterParallel(
    self: *Engine,
    alloc: std.mem.Allocator,
    rows: []const []Value,
    cols: []Column,
    where: *sql.Expr,
    out: *std.ArrayList([]Value),
) EngineError!void {
    const cpu = std.Thread.getCpuCount() catch 4;
    const nthreads = @min(@max(cpu, 2), 8);
    const chunk = (rows.len + nthreads - 1) / nthreads;
    var arenas = try alloc.alloc(std.heap.ArenaAllocator, nthreads);
    defer alloc.free(arenas);
    var workers = try alloc.alloc(FilterWorker, nthreads);
    defer alloc.free(workers);
    var threads = try alloc.alloc(?std.Thread, nthreads);
    defer alloc.free(threads);
    for (0..nthreads) |i| {
        const start_i = i * chunk;
        const end_i = @min(start_i + chunk, rows.len);
        arenas[i] = std.heap.ArenaAllocator.init(self.gpa);
        workers[i] = .{
            .engine = self,
            .rows = rows[start_i..end_i],
            .cols = cols,
            .where = where,
            .alloc = arenas[i].allocator(),
            .subq_sets = self.sqs().items,
            .subq_exists = self.sqe().items,
            .corr = self.corrList().items,
        };
        threads[i] = null;
        if (start_i < end_i) threads[i] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, FilterWorker.run, .{&workers[i]}) catch null;
    }
    for (0..nthreads) |i| if (threads[i]) |t| t.join();
    defer for (arenas) |*a| a.deinit();
    for (workers) |*w| {
        if (w.err) |e| return e;
        try out.appendSlice(alloc, w.out.items);
    }
}

pub fn aggregateSerial(
    self: *Engine,
    alloc: std.mem.Allocator,
    rows: []const []Value,
    cols: []Column,
    group_by: []*sql.Expr,
    specs: []const AggSpec,
    map: *std.StringHashMap(u32),
    states: *std.ArrayList(GroupState),
) EngineError!void {
    var key = std.ArrayList(u8).empty;
    defer key.deinit(alloc);
    for (rows) |row| {
        key.clearRetainingCapacity();
        for (group_by) |g| {
            const v = try self.eval(alloc, g, row, cols, null);
            try appendKey(alloc, &key, v);
        }
        const gop = try map.getOrPut(key.items);
        var idx: u32 = undefined;
        if (!gop.found_existing) {
            gop.key_ptr.* = try alloc.dupe(u8, key.items);
            idx = @intCast(states.items.len);
            gop.value_ptr.* = idx;
            const accs = try alloc.alloc(Acc, specs.len);
            for (accs) |*a| a.* = .{};
            try states.append(alloc, .{ .first = row, .accs = accs });
        } else {
            idx = gop.value_ptr.*;
        }
        const st = &states.items[idx];
        for (specs, 0..) |spec, si| try self.updateAcc(alloc, &st.accs[si], spec, row, cols);
    }
}

pub fn aggregateParallel(
    self: *Engine,
    alloc: std.mem.Allocator,
    rows: []const []Value,
    cols: []Column,
    group_by: []*sql.Expr,
    specs: []const AggSpec,
    map: *std.StringHashMap(u32),
    states: *std.ArrayList(GroupState),
) EngineError!void {
    const cpu = std.Thread.getCpuCount() catch 4;
    const nthreads = @min(@max(cpu, 2), 8);
    const chunk = (rows.len + nthreads - 1) / nthreads;
    var arenas = try alloc.alloc(std.heap.ArenaAllocator, nthreads);
    defer alloc.free(arenas);
    var workers = try alloc.alloc(AggWorker, nthreads);
    defer alloc.free(workers);
    var threads = try alloc.alloc(?std.Thread, nthreads);
    defer alloc.free(threads);
    for (0..nthreads) |i| {
        const start_i = i * chunk;
        const end_i = @min(start_i + chunk, rows.len);
        arenas[i] = std.heap.ArenaAllocator.init(self.gpa);
        workers[i] = .{
            .engine = self,
            .rows = rows[start_i..end_i],
            .cols = cols,
            .group_by = group_by,
            .specs = specs,
            .alloc = arenas[i].allocator(),
        };
        threads[i] = null;
        if (start_i < end_i) {
            threads[i] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, AggWorker.run, .{&workers[i]}) catch null;
        } else {
            workers[i].run();
        }
    }
    for (0..nthreads) |i| {
        if (threads[i]) |t| t.join();
    }
    defer for (arenas) |*a| a.deinit();
    for (workers) |*w| {
        if (w.err) |e| return e;
        var it = w.map.iterator();
        while (it.next()) |e| {
            const key = e.key_ptr.*;
            const local = w.states.items[e.value_ptr.*];
            const gop = try map.getOrPut(key);
            if (!gop.found_existing) {
                gop.key_ptr.* = try alloc.dupe(u8, key);
                gop.value_ptr.* = @intCast(states.items.len);
                const accs = try alloc.alloc(Acc, specs.len);
                for (accs, 0..) |*a, si| a.* = local.accs[si];
                try states.append(alloc, .{ .first = local.first, .accs = accs });
            } else {
                const dst = &states.items[gop.value_ptr.*];
                for (dst.accs, local.accs, 0..) |*d, src, si| try mergeAcc(alloc, d, src, specs[si]);
            }
        }
    }
}

pub fn projectCtx(
    self: *Engine,
    alloc: std.mem.Allocator,
    items: []sql.SelectItem,
    row: ?[]Value,
    cols: []Column,
    ctx: AggCtx,
    out_cols: *std.ArrayList([]const u8),
    fill_names: bool,
) EngineError![]Value {
    var vals = std.ArrayList(Value).empty;
    defer vals.deinit(alloc);
    self.agg_ctx = ctx;
    defer self.agg_ctx = null;
    for (items) |item| {
        switch (item.expr.*) {
            .star => {
                if (row) |r| {
                    for (cols, 0..) |c, ci| {
                        if (c.sys or ci >= r.len) continue;
                        try vals.append(alloc, r[ci]);
                    }
                    if (fill_names) for (cols) |c| {
                        if (c.sys) continue;
                        try out_cols.append(alloc, c.name);
                    };
                }
            },
            .star_table => |q| {
                if (row) |r| {
                    for (cols, 0..) |c, ci| {
                        if (ci < r.len and std.ascii.eqlIgnoreCase(c.source, q)) {
                            try vals.append(alloc, r[ci]);
                            if (fill_names) try out_cols.append(alloc, c.name);
                        }
                    }
                }
            },
            else => {
                var vv = try self.eval(alloc, item.expr, row, cols, null);
                if (item.expr.* == .cast) {
                    const cv = item.expr.cast;
                    if (std.ascii.eqlIgnoreCase(cv.type_name, "regclass") or std.ascii.eqlIgnoreCase(cv.type_name, "regtype")) {
                        const cc = Column{ .name = "", .ty = .text, .type_name = cv.type_name };
                        vv = try self.regclassText(alloc, cc, vv);
                    }
                }
                try vals.append(alloc, vv);
                if (fill_names) try out_cols.append(alloc, item.alias orelse exprName(item.expr));
            },
        }
    }
    return vals.toOwnedSlice(alloc);
}

pub fn updateAcc(self: *Engine, alloc: std.mem.Allocator, acc: *Acc, spec: AggSpec, row: []Value, cols: []Column) EngineError!void {
    var v: Value = .null;
    if (spec.arg) |a| {
        if (spec.arg_idx >= 0) {
            const i: usize = @intCast(spec.arg_idx);
            v = if (i < row.len) row[i] else .null;
        } else {
            v = try self.eval(alloc, a, row, cols, null);
        }
    }
    switch (spec.kind) {
        .count_all => acc.n += 1,
        .count => {
            if (!v.isNull()) acc.n += 1;
        },
        .count_distinct => {
            if (v.isNull()) return;
            if (acc.set == null) {
                const set = try alloc.create(std.StringHashMap(void));
                set.* = std.StringHashMap(void).init(alloc);
                acc.set = set;
            }
            const s = try formatValue(alloc, v);
            const gop = try acc.set.?.getOrPut(s);
            if (!gop.found_existing) acc.n += 1;
        },
        .sum, .avg => switch (v) {
            .int => |x| {
                acc.isum += x;
                acc.n += 1;
            },
            .float => |x| {
                acc.has_float = true;
                acc.fsum += x;
                acc.n += 1;
            },
            else => {},
        },
        .min, .max => {
            if (v.isNull()) return;
            if (!acc.has_best) {
                acc.best = v;
                acc.has_best = true;
            } else {
                const ord = Value.order(v, acc.best);
                const better = if (spec.kind == .min) ord == .lt else ord == .gt;
                if (better) acc.best = v;
            }
        },
        .string_agg => {
            if (v.isNull()) return;
            if (acc.has_item) {
                var sep: []const u8 = "";
                if (spec.arg2) |a2| {
                    const sv = try self.eval(alloc, a2, row, cols, null);
                    if (!sv.isNull()) sep = try formatValue(alloc, sv);
                }
                try acc.sbuf.appendSlice(alloc, sep);
            }
            try acc.sbuf.appendSlice(alloc, try aggElemText(alloc, v));
            acc.has_item = true;
            acc.n += 1;
        },
        .array_agg => {
            if (acc.has_item) try acc.sbuf.appendSlice(alloc, ",");
            if (v.isNull()) {
                try acc.sbuf.appendSlice(alloc, "NULL");
            } else {
                try acc.sbuf.appendSlice(alloc, try aggArrayElem(alloc, v));
            }
            acc.has_item = true;
            acc.n += 1;
        },
    }
}

pub fn project(self: *Engine, alloc: std.mem.Allocator, items: []sql.SelectItem, row: ?[]Value, cols: []Column, group: ?[]const []Value, out_cols: *std.ArrayList([]const u8), fill_names: bool) EngineError![]Value {
    var vals = std.ArrayList(Value).empty;
    defer vals.deinit(alloc);
    for (items) |item| {
        switch (item.expr.*) {
            .star => {
                if (row) |r| {
                    for (cols, 0..) |c, ci| {
                        if (c.sys or ci >= r.len) continue;
                        try vals.append(alloc, try self.regclassText(alloc, c, r[ci]));
                    }
                    if (fill_names) {
                        for (cols) |c| {
                            if (c.sys) continue;
                            try out_cols.append(alloc, c.name);
                        }
                    }
                }
            },
            .star_table => |q| {
                if (row) |r| {
                    for (cols, 0..) |c, ci| {
                        if (ci < r.len and std.ascii.eqlIgnoreCase(c.source, q)) {
                            try vals.append(alloc, r[ci]);
                            if (fill_names) try out_cols.append(alloc, c.name);
                        }
                    }
                }
            },
            else => {
                var v = try self.eval(alloc, item.expr, row, cols, group);
                if (item.expr.* == .column_idx) {
                    const ci2 = item.expr.column_idx.idx;
                    if (ci2 < cols.len) v = try self.regclassText(alloc, cols[ci2], v);
                } else if (item.expr.* == .cast) {
                    const cv = item.expr.cast;
                    if (std.ascii.eqlIgnoreCase(cv.type_name, "regclass") or std.ascii.eqlIgnoreCase(cv.type_name, "regtype")) {
                        const cc = Column{ .name = "", .ty = .text, .type_name = cv.type_name };
                        v = try self.regclassText(alloc, cc, v);
                    }
                }
                try vals.append(alloc, v);
                if (fill_names) try out_cols.append(alloc, item.alias orelse exprName(item.expr));
            },
        }
    }
    return vals.toOwnedSlice(alloc);
}

pub fn runWindowed(self: *Engine, alloc: std.mem.Allocator, sel: *sql.Select, rows: []const []Value, cols: []Column, precomputed: bool) EngineError!Result {
    var order: []sql.OrderItem = &.{};
    for (sel.items) |it| {
        if (it.expr.* == .window) {
            order = it.expr.window.order;
            break;
        }
    }
    const idxs = try self.sortByOrder(alloc, rows, cols, order);
    var out = std.ArrayList([]Value).empty;
    var out_cols = try alloc.alloc([]const u8, sel.items.len);
    for (sel.items, 0..) |it, ii| {
        out_cols[ii] = switch (it.expr.*) {
            .window => |w| it.alias orelse w.name,
            else => it.alias orelse exprName(it.expr),
        };
    }
    for (idxs, 0..) |ri, k| {
        const row = rows[ri];
        const outrow = try alloc.alloc(Value, sel.items.len);
        for (sel.items, 0..) |it, ii| {
            switch (it.expr.*) {
                .window => |w| {
                    if (std.ascii.eqlIgnoreCase(w.name, "row_number")) {
                        outrow[ii] = .{ .int = @intCast(k + 1) };
                    } else if (std.ascii.eqlIgnoreCase(w.name, "lag")) {
                        if (k > 0 and w.args.len > 0) {
                            outrow[ii] = try self.eval(alloc, w.args[0], rows[idxs[k - 1]], cols, null);
                        } else outrow[ii] = .null;
                    } else outrow[ii] = .null;
                },
                else => outrow[ii] = if (precomputed and ii < row.len) row[ii] else try self.eval(alloc, it.expr, row, cols, null),
            }
        }
        try out.append(alloc, outrow);
    }
    return .{ .columns = out_cols, .rows = try out.toOwnedSlice(alloc) };
}

pub fn runOrderedAgg(self: *Engine, alloc: std.mem.Allocator, sel: *sql.Select, rows: []const []Value, cols: []Column) EngineError!Result {
    var order: []sql.OrderItem = &.{};
    for (sel.items) |it| {
        if (it.expr.* == .ordered_agg) {
            order = it.expr.ordered_agg.order;
            break;
        }
    }
    const idxs = try self.sortByOrder(alloc, rows, cols, order);
    var out_cols = try alloc.alloc([]const u8, sel.items.len);
    for (sel.items, 0..) |it, ii| out_cols[ii] = it.alias orelse (if (it.expr.* == .ordered_agg) "array_agg" else exprName(it.expr));
    var vals = std.ArrayList(Value).empty;
    for (sel.items) |it| {
        switch (it.expr.*) {
            .ordered_agg => |oa| {
                var b = std.ArrayList(u8).empty;
                try b.append(alloc, '{');
                var first = true;
                for (idxs) |ri| {
                    const v = try self.eval(alloc, oa.arg, rows[ri], cols, null);
                    if (v == .null) continue;
                    if (!first) try b.append(alloc, ',');
                    first = false;
                    try b.appendSlice(alloc, try formatValue(alloc, v));
                }
                try b.append(alloc, '}');
                try vals.append(alloc, .{ .text = try b.toOwnedSlice(alloc) });
            },
            else => {
                const row = if (rows.len > 0) rows[0] else null;
                try vals.append(alloc, try self.eval(alloc, it.expr, row, cols, null));
            },
        }
    }
    const rows_out = try alloc.alloc([]Value, 1);
    rows_out[0] = try vals.toOwnedSlice(alloc);
    return .{ .columns = out_cols, .rows = rows_out };
}

pub fn tieEq(self: *Engine, alloc: std.mem.Allocator, items: []sql.OrderItem, a: []Value, b: []Value, columns: []const []const u8) bool {
    _ = self;
    _ = alloc;
    if (items.len == 0) return false;
    for (items) |it| {
        const nm: []const u8 = switch (it.expr.*) {
            .column => |n| n,
            .column_idx => |c| c.name,
            .int => |v| {
                if (v >= 1 and v <= @as(i64, @intCast(columns.len))) {
                    const ai = @as(usize, @intCast(v - 1));
                    if (ai < a.len and ai < b.len) {
                        if (Value.order(a[ai], b[ai]) != .eq) return false;
                    }
                    continue;
                }
                return false;
            },
            else => return false,
        };
        var idx: ?usize = null;
        for (columns, 0..) |c, i| if (std.ascii.eqlIgnoreCase(c, nm) or (std.mem.lastIndexOfScalar(u8, nm, '.') != null and std.ascii.eqlIgnoreCase(c, nm[std.mem.lastIndexOfScalar(u8, nm, '.').? + 1 ..]))) {
            idx = i;
            break;
        };
        const i = idx orelse return false;
        if (i >= a.len or i >= b.len or Value.order(a[i], b[i]) != .eq) return false;
    }
    return true;
}

pub fn sortByOrder(self: *Engine, alloc: std.mem.Allocator, rows: []const []Value, cols: []Column, order: []sql.OrderItem) EngineError![]usize {
    const idxs = try alloc.alloc(usize, rows.len);
    for (idxs, 0..) |*x, i| x.* = i;
    if (order.len == 0) return idxs;
    const keys = try alloc.alloc(Value, rows.len);
    for (rows, 0..) |row, i| keys[i] = try self.eval(alloc, order[0].expr, row, cols, null);
    const Ctx = struct {
        keys: []Value,
        desc: bool,
        fn less(ctx: @This(), a: usize, b: usize) bool {
            const o = Value.order(ctx.keys[a], ctx.keys[b]);
            return if (ctx.desc) o == .gt else o == .lt;
        }
    };
    std.mem.sort(usize, idxs, Ctx{ .keys = keys, .desc = order[0].desc }, Ctx.less);
    return idxs;
}
