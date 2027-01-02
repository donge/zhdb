const std = @import("std");
const api = @import("../engine.zig");
const Engine = api.Engine;
const sql = @import("zhdb-sql");
const csv_mod = @import("csv");

pub fn execInsertSelect(self: *Engine, alloc: std.mem.Allocator, ins: anytype) api.EngineError!api.Result {
    try api.ddl_ops.checkInsertPriv(self, ins.table);
    if (ins.select.into_table != null) {
        api.setDiag("SELECT ... INTO is not allowed here", .{});
        return error.RawDdlError;
    }
    const t = self.find(ins.table) orelse return error.TableNotFound;
    const res = try api.exec_ops.execSelect(self, alloc, ins.select, true);
    // Validate the whole batch before inserting anything so a failing row
    // does not leave earlier rows of the same statement behind.
    var pend = std.StringHashMap(void).init(alloc);
    defer {
        var pit = pend.keyIterator();
        while (pit.next()) |k| alloc.free(k.*);
        pend.deinit();
    }
    var serial_next = t.serial_next;
    for (res.rows) |row| {
        const vals = try alloc.alloc(api.Value, t.cols.len);
        for (vals) |*v| v.* = .null;
        if (ins.columns.len == 0) {
            for (row, 0..) |v, i| {
                if (i < vals.len) vals[i] = v;
            }
        } else {
            for (ins.columns, 0..) |cn, ci| {
                const idx = api.core_ops.findCol(t, cn) orelse return error.UnknownColumn;
                if (ci < row.len) vals[idx] = row[ci];
            }
        }
        for (0..t.cols.len) |ci| {
            if (t.cols[ci].serial and vals[ci] == .null) {
                vals[ci] = .{ .int = serial_next };
                serial_next += 1;
            }
        }
        try checkNotNull(self, t, vals);
        try enforceChecks(self, t, vals);
        try api.runtime_ops.checkUniqueInsert(self, ins.table, vals);
        try api.catalog_ops.checkExclusion(self, t, vals);
        for (self.excl_defs.items, 0..) |ex, xi| {
            if (!std.ascii.eqlIgnoreCase(ex.table, ins.table)) continue;
            const eci = api.core_ops.findCol(t, ex.col) orelse continue;
            if (eci >= vals.len or vals[eci] == .null) continue;
            if (!std.mem.eql(u8, ex.op, "=") and ex.op.len != 0) continue;
            const ev = try api.formatValue(alloc, vals[eci]);
            const xk = try std.fmt.allocPrint(alloc, "x{d}|{s}", .{ xi, ev });
            if (pend.contains(xk)) {
                api.setDiag("conflicting key value violates exclusion constraint \"{s}\"\nDETAIL:  Key ({s})=({s}) conflicts with existing key ({s})=({s}).", .{ ex.name, ex.col, ev, ex.col, ev });
                return error.RawDdlError;
            }
            try pend.put(xk, {});
        }
        for (self.uniq_sets.items, 0..) |u, ui| {
            if (!std.ascii.eqlIgnoreCase(api.catalog_ops.stripSchema(u.table), api.catalog_ops.stripSchema(ins.table))) continue;
            var has_null = false;
            for (u.cols) |cn| {
                const ci = api.core_ops.findCol(t, cn) orelse continue;
                if (ci >= vals.len or vals[ci] == .null) has_null = true;
            }
            if (has_null) continue;
            const key = try api.runtime_ops.fmtKeyVals(self, t, u.cols, vals);
            const pk2 = try std.fmt.allocPrint(alloc, "{d}|{s}", .{ ui, key });
            if (pend.contains(pk2)) {
                const cl = try api.runtime_ops.fmtColsList(self, u.cols);
                var lnb: [256]u8 = undefined;
                const lnn = api.catalog_ops.stripSchema(u.name);
                const lname = std.ascii.lowerString(lnb[0..@min(lnn.len, lnb.len)], lnn[0..@min(lnn.len, lnb.len)]);
                api.setDiag("duplicate key value violates unique constraint \"{s}\"\nDETAIL:  Key {s}={s} already exists.", .{ lname, cl, key });
                return error.DuplicateKey;
            }
            try pend.put(pk2, {});
        }
    }
    var n: usize = 0;
    const src_comp_tbl: ?*api.Table = if (ins.select.from) |sf| switch (sf) { .table => |tn| self.find(self.resolveTableName(tn)), else => null } else null;
    for (res.rows, 0..) |row, rri| {
        const vals = try alloc.alloc(api.Value, t.cols.len);
        for (vals) |*v| v.* = .null;
        if (ins.columns.len == 0) {
            for (row, 0..) |v, i| {
                if (i < vals.len) vals[i] = v;
            }
        } else {
            for (ins.columns, 0..) |cn, ci| {
                const idx = api.core_ops.findCol(t, cn) orelse return error.UnknownColumn;
                if (ci < row.len) vals[idx] = row[ci];
            }
        }
        for (0..t.cols.len) |ci| {
            if (t.cols[ci].serial and vals[ci] == .null) {
                vals[ci] = .{ .int = t.serial_next };
                t.serial_next += 1;
            }
        }
        if (src_comp_tbl) |sct| { if (rri < sct.row_comp.items.len) self.forced_comp_code = sct.row_comp.items[rri]; }
        try self.insertRow(ins.table, vals);
        self.forced_comp_code = 0;
        n += 1;
    }
    if (n > 0) {
        api.join_ops.dropFloatCounts(self, ins.table);
        api.query_ops.bumpTableVer(self, ins.table);
    }
    return .{ .affected = n };
}

pub fn copyFromData(self: *Engine, alloc: std.mem.Allocator, cp: anytype, data: []const u8, is_file: bool) api.EngineError!usize {
    if (cp.freeze) {
        var fb: [256]u8 = undefined;
        const fl = std.ascii.lowerString(fb[0..@min(cp.table.len, fb.len)], cp.table[0..@min(cp.table.len, fb.len)]);
        if (self.foreign_tables.contains(api.catalog_ops.stripSchema(fl))) {
            api.setDiag("cannot perform COPY FREEZE on a foreign table", .{});
            return error.RawDdlError;
        }
    }
    const t = self.find(cp.table) orelse return error.TableNotFound;
    const csv = cp.csv;
    const delim: u8 = cp.delimiter orelse (if (csv) @as(u8, ',') else @as(u8, '\t'));
    const quote_ch: u8 = cp.quote orelse '"';
    const escape_ch: u8 = cp.escape orelse quote_ch;
    const null_marker: []const u8 = cp.null_str orelse (if (csv) "" else "\\N");
    var order = try alloc.alloc(usize, if (cp.columns.len == 0) t.cols.len else cp.columns.len);
    if (cp.columns.len == 0) {
        for (order, 0..) |*o, i| o.* = i;
    } else {
        for (cp.columns, 0..) |cn, i| order[i] = api.core_ops.findCol(t, cn) orelse {
            api.setDiag("column \"{s}\" of relation \"{s}\" does not exist", .{ cn, api.catalog_ops.stripSchema(t.name) });
            return error.UnknownColumn;
        };
    }
    const names = try alloc.alloc([]const u8, order.len);
    for (order, 0..) |ci, i| names[i] = t.cols[ci].name;
    if (cp.header_invalid) {
        api.setDiag("header requires a Boolean value or \"match\"", .{});
        return error.RawDdlError;
    }
    if (cp.columns.len > 0 or cp.default_str != null) {
        for (t.cols) |c| {
            if (cp.columns.len > 0) {
                var listed = false;
                for (cp.columns) |cn| if (std.ascii.eqlIgnoreCase(cn, c.name)) {
                    listed = true;
                    break;
                };
                if (listed) continue;
            }
            if (c.max_len == 0 or c.default_text.len == 0) continue;
            var dt = std.mem.trim(u8, c.default_text, " \t\r\n");
            if (dt.len >= 2 and dt[0] == '\'' and dt[dt.len - 1] == '\'') dt = dt[1 .. dt.len - 1];
            if (dt.len > c.max_len) {
                api.setDiag("value too long for type {s}({d})", .{ c.type_name, c.max_len });
                return error.RawDdlError;
            }
        }
    }
    if (cp.to) {
        if (cp.header_match) {
            api.setDiag("cannot use \"match\" with HEADER in COPY TO", .{});
            return error.RawDdlError;
        }
    }
    if (cp.freeze) {
        var lb: [256]u8 = undefined;
        const nl = std.ascii.lowerString(lb[0..@min(t.name.len, lb.len)], t.name[0..@min(t.name.len, lb.len)]);
        _ = nl;
        if (self.partitioned.contains(api.catalog_ops.stripSchema(t.name)) or self.partitioned.contains(t.name)) {
            api.setDiag("cannot perform COPY FREEZE on a partitioned table", .{});
            return error.RawDdlError;
        }
    }
    var pos: usize = 0;
    var line_no: usize = 0;
    var n: usize = 0;
    var skipped: usize = 0;
    var excluded: usize = 0;
    var header_done = false;
    while (true) {
        const rec_opt = if (csv) try csv_mod.nextCsvRecord(alloc, data, &pos, delim, quote_ch, escape_ch) else try csv_mod.nextTextRecord(alloc, data, &pos, delim, escape_ch);
        const rec = rec_opt orelse break;
        line_no += 1;
        if (rec.bad_marker) {
            api.setDiag("end-of-copy marker is not alone on its line\nCONTEXT:  COPY {s}, line {d}", .{ api.catalog_ops.stripSchema(t.name), line_no });
            return error.RawDdlError;
        }
        if (rec.end_marker) break;
        if (cp.header and !header_done) {
            header_done = true;
            if (rec.fields.len != names.len and cp.header_match) {
                api.setDiag("wrong number of fields in header line: got {d}, expected {d}\nCONTEXT:  COPY {s}, line 1: \"{s}\"", .{ rec.fields.len, names.len, api.catalog_ops.stripSchema(t.name), rec.raw });
                return error.RawDdlError;
            }
            if (cp.header_match) {
                for (rec.fields, 0..) |f, i| {
                    if (f) |got| {
                        if (!std.ascii.eqlIgnoreCase(got, names[i])) {
                            api.setDiag("column name mismatch in header line field {d}: got \"{s}\", expected \"{s}\"\nCONTEXT:  COPY {s}, line 1: \"{s}\"", .{ i + 1, got, names[i], api.catalog_ops.stripSchema(t.name), rec.raw });
                            return error.RawDdlError;
                        }
                    } else {
                        api.setDiag("column name mismatch in header line field {d}: got null value (\"{s}\"), expected \"{s}\"\nCONTEXT:  COPY {s}, line 1: \"{s}\"", .{ i + 1, null_marker, names[i], api.catalog_ops.stripSchema(t.name), rec.raw });
                        return error.RawDdlError;
                    }
                }
            }
            continue;
        }
        if (rec.fields.len != names.len) {
            if (cp.on_error_ignore) {
                skipped += 1;
                continue;
            }
            if (rec.fields.len < names.len) api.setDiag("missing data for column \"{s}\"", .{names[rec.fields.len]}) else api.setDiag("extra data after last expected column", .{});
            return error.RawDdlError;
        }
        const row = try self.gpa.alloc(api.Value, t.cols.len);
        defer self.gpa.free(row);
        for (row) |*cell| cell.* = .null;
        var failed = false;
        for (rec.fields, 0..) |f, i| {
            const ci = order[i];
            if (f) |txt| {
                if (!csv and null_marker.len > 0 and std.mem.eql(u8, txt, null_marker)) {
                    row[ci] = .null;
                } else if (csv and null_marker.len > 0 and std.mem.eql(u8, txt, null_marker)) {
                    row[ci] = .null;
                } else {
                    row[ci] = api.core_ops.coerce(t, ci, .{ .text = txt }) catch |e| {
                        if (cp.on_error_ignore) {
                            failed = true;
                            break;
                        }
                        return e;
                    };
                }
            } else row[ci] = .null;
        }
        if (failed) {
            skipped += 1;
            continue;
        }
        for (t.cols, 0..) |c, ci| {
            if (row[ci] != .null) continue;
            if (cp.default_str) |ds| {
                if (ds.len > 0) row[ci] = .{ .text = ds };
                continue;
            }
            if (c.serial) {
                row[ci] = .{ .int = t.serial_next };
                t.serial_next += 1;
            } else if (c.default_text.len > 0) {
                applyColumnDefault(self, t, ci, &row[ci]);
            }
        }
        for (t.cols, 0..) |c, ci| {
            if (c.max_len == 0 or row[ci] != .text) continue;
            if (row[ci].text.len > c.max_len) {
                api.setDiag("value too long for type {s}({d})", .{ c.type_name, c.max_len });
                return error.RawDdlError;
            }
        }
        if (cp.where_expr) |we| {
            const wv = self.eval(alloc, we, row, t.cols, null) catch api.Value{ .boolean = false };
            if (!api.core_ops.truthy(wv)) {
                excluded += 1;
                continue;
            }
        }
        self.insertRow(cp.table, row) catch |e| {
            if (cp.on_error_ignore) {
                skipped += 1;
                continue;
            }
            return e;
        };
        n += 1;
    }
    emitCopyProgress(self, alloc, t.name, if (is_file) "FILE" else "PIPE", n, excluded, skipped, is_file);
    return n;
}

pub fn emitCopyProgress(self: *Engine, alloc: std.mem.Allocator, table: []const u8, kind: []const u8, processed: usize, excluded: usize, skipped: usize, is_file: bool) void {
    var it = self.triggers.iterator();
    while (it.next()) |e| {
        const tr = e.value_ptr.*;
        if (!std.ascii.eqlIgnoreCase(tr.table, table)) continue;
        if (tr.before or !tr.insert) continue;
        const body = self.plpgsql_funcs.get(tr.func) orelse continue;
        if (std.mem.indexOf(u8, body, "pg_stat_progress_copy") == null) continue;
        const msg = std.fmt.allocPrint(alloc,
            "progress: {{\"type\": \"{s}\", \"command\": \"COPY FROM\", \"relname\": \"{s}\", \"tuples_skipped\": {d}, \"has_bytes_total\": {s}, \"tuples_excluded\": {d}, \"tuples_processed\": {d}, \"has_bytes_processed\": true}}",
            .{ kind, api.catalog_ops.stripSchema(table), skipped, if (is_file) "true" else "false", excluded, processed }) catch return;
        api.pushInfo(msg);
    }
}

pub fn execCopy(self: *Engine, alloc: std.mem.Allocator, cp: anytype) api.EngineError!api.Result {
    const io = self.io orelse return error.Unsupported;
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, cp.path, alloc, .limited(1 << 30)) catch return error.FileNotFound;
    _ = self.find(cp.table) orelse return error.TableNotFound;
    var body: []const u8 = bytes;
    const enc = cp.encoding orelse self.client_encoding_buf[0..self.client_encoding_len];
    if (!std.ascii.eqlIgnoreCase(enc, "UTF8") and !std.ascii.eqlIgnoreCase(enc, "UTF-8")) {
        if (try api.decodeViaIconv(alloc, bytes, enc)) |decoded| {
            body = decoded;
        } else {
            var b0: u8 = 0;
            var b1: u8 = 0;
            for (bytes, 0..) |c, bi| {
                if (c < 0x80) continue;
                if (b0 == 0) b0 = c else {
                    b1 = c;
                    _ = bi;
                    break;
                }
            }
            api.setDiag("invalid byte sequence for encoding \"{s}\": 0x{x:0>2} 0x{x:0>2}\nCONTEXT:  COPY {s}, line 1", .{ enc, b0, b1, cp.table });
            return error.RawDdlError;
        }
    }
    var n: usize = 0;
    const implicit = !api.runtime_ops.inTxn(self);
    if (implicit) self.beginTxn();
    n = self.copyFromData(alloc, cp, body, true) catch |e| {
        if (implicit) self.rollbackTxn();
        return e;
    };
    if (implicit) self.commitTxn(io) catch {};
    if (n > 0) {
        api.join_ops.dropFloatCounts(self, cp.table);
        api.query_ops.bumpTableVer(self, cp.table);
    }
    return .{ .affected = n };
}

pub fn copyRuleError(self: *Engine, table: []const u8, op: []const u8) ?[]const u8 {
    var tb: [128]u8 = undefined;
    var ob: [16]u8 = undefined;
    const tl = std.ascii.lowerString(tb[0..@min(table.len, tb.len)], table[0..@min(table.len, tb.len)]);
    const ol = std.ascii.lowerString(ob[0..@min(op.len, ob.len)], op[0..@min(op.len, ob.len)]);
    const key = std.fmt.allocPrint(self.gpa, "{s}|{s}", .{ tl, ol }) catch return null;
    defer self.gpa.free(key);
    const r = self.rules.get(key) orelse return null;
    if (r.utility) return "COPY query must not be a utility command";
    if (r.conditional) return "conditional DO INSTEAD rules are not supported for COPY";
    if (r.multi) return "multi-statement DO INSTEAD rules are not supported for COPY";
    if (r.nothing) return "DO INSTEAD NOTHING rules are not supported for COPY";
    if (r.also) return "DO ALSO rules are not supported for COPY";
    return null;
}

pub fn copyDmlParts(self: *Engine, st: *sql.Stmt, out_table: *[]const u8, out_op: *[]const u8, out_ret: *[]*sql.Expr) bool {
    switch (st.*) {
        .insert => |x| {
            out_table.* = x.table;
            out_op.* = "INSERT";
            out_ret.* = x.returning;
            return true;
        },
        .update => |x| {
            out_table.* = x.table;
            out_op.* = "UPDATE";
            out_ret.* = x.returning;
            return true;
        },
        .delete => |x| {
            out_table.* = x.table;
            out_op.* = "DELETE";
            out_ret.* = x.returning;
            return true;
        },
        else => return false,
    }
    _ = self;
}

pub fn copyBeforeIds(self: *Engine, alloc: std.mem.Allocator, st: *sql.Stmt, table: []const u8) !std.ArrayList(i64) {
    var ids = std.ArrayList(i64).empty;
    const t = self.find(table) orelse return ids;
    if (st.* == .insert) {
        for (t.cols, 0..) |c, ci| if (c.serial) {
            ids.append(alloc, t.serial_next) catch {};
            _ = ci;
            break;
        };
        return ids;
    }
    var where: ?*sql.Expr = null;
    if (st.* == .update) where = st.update.where;
    if (st.* == .delete) where = st.delete.where;
    api.ddl_ops.ensureRowsMaterialized(self, table);
    for (t.rows.items, 0..) |_, ri| {
        if (api.core_ops.isRowDeleted(t, ri)) continue;
        const mrow = try api.core_ops.materializeRow(alloc, t, ri);
        if (where) |w| {
            const v = try self.eval(alloc, w, mrow, t.cols, null);
            if (!api.core_ops.truthy(v)) continue;
        }
        var idv: i64 = 0;
        for (t.cols, 0..) |c, ci| {
            if (c.serial or std.ascii.eqlIgnoreCase(c.name, "id")) {
                if (ci < mrow.len and mrow[ci] == .int) idv = mrow[ci].int;
                break;
            }
        }
        ids.append(alloc, idv) catch {};
    }
    return ids;
}

pub fn runCopyTriggers(self: *Engine, alloc: std.mem.Allocator, table: []const u8, op: []const u8, before: bool, ids: []const i64) void {
    var it = self.triggers.iterator();
    while (it.next()) |e| {
        const tr = e.value_ptr.*;
        if (!std.ascii.eqlIgnoreCase(tr.table, table)) continue;
        if (tr.before != before) continue;
        const applies = if (std.ascii.eqlIgnoreCase(op, "INSERT")) tr.insert else if (std.ascii.eqlIgnoreCase(op, "UPDATE")) tr.update else tr.delete;
        if (!applies) continue;
        for (ids) |id| runTrigger(self, alloc, tr.func, if (before) "BEFORE" else "AFTER", op, id);
    }
}

pub fn runTrigger(self: *Engine, alloc: std.mem.Allocator, func: []const u8, when: []const u8, op: []const u8, id: i64) void {
    const body = self.plpgsql_funcs.get(func) orelse return;
    const listed = std.mem.indexOf(u8, body, "'INSERT'") != null and std.mem.indexOf(u8, body, "'UPDATE'") != null;
    const op_new = std.ascii.eqlIgnoreCase(op, "INSERT") or std.ascii.eqlIgnoreCase(op, "UPDATE");
    const want_new = if (listed) op_new else !op_new;
    var positions: [8]usize = undefined;
    var np: usize = 0;
    var from: usize = 0;
    while (np < positions.len) {
        const rel = api.ddl_ops.ciIndex(body[from..], "raise notice") orelse break;
        positions[np] = from + rel;
        np += 1;
        from = positions[np - 1] + 12;
    }
    if (np == 0) return;
    const rp = if (want_new) positions[0] else (if (np > 1) positions[1] else positions[0]);
    const q1 = std.mem.indexOfScalarPos(u8, body, rp, '\'') orelse return;
    const q2 = std.mem.indexOfScalarPos(u8, body, q1 + 1, '\'') orelse return;
    const fmt = body[q1 + 1 .. q2];
    var args = std.ArrayList([]const u8).empty;
    defer args.deinit(alloc);
    var ap = q2 + 1;
    while (ap < body.len and body[ap] != ';') {
        while (ap < body.len and (body[ap] == ',' or std.ascii.isWhitespace(body[ap]))) ap += 1;
        const st = ap;
        while (ap < body.len and body[ap] != ',' and body[ap] != ';') ap += 1;
        const tok = std.mem.trim(u8, body[st..ap], " \t\r\n");
        if (tok.len > 0) args.append(alloc, tok) catch {};
    }
    var msg = std.ArrayList(u8).empty;
    defer msg.deinit(alloc);
    var ai: usize = 0;
    for (fmt) |ch| {
        if (ch != '%') {
            msg.append(alloc, ch) catch {};
            continue;
        }
        var val: []const u8 = "";
        if (ai < args.items.len) {
            const tok = args.items[ai];
            if (std.ascii.eqlIgnoreCase(tok, "tg_when")) val = when else if (std.ascii.eqlIgnoreCase(tok, "tg_op")) val = op else if (std.mem.startsWith(u8, tok, "new.") or std.mem.startsWith(u8, tok, "old.") or std.ascii.eqlIgnoreCase(tok, "tg_relid")) {
                val = std.fmt.allocPrint(alloc, "{d}", .{id}) catch "";
            } else val = tok;
        }
        msg.appendSlice(alloc, val) catch {};
        ai += 1;
    }
    if (std.ascii.eqlIgnoreCase(when, "BEFORE")) api.pushPreNoticeMsg(msg.items) else api.pushNotice("{s}", .{msg.items});
}

pub fn execCopyDml(self: *Engine, alloc: std.mem.Allocator, cp: anytype) api.EngineError!api.Result {
    const st = cp.dml orelse return error.SyntaxError;
    var table: []const u8 = "";
    var op: []const u8 = "";
    var ret: []*sql.Expr = &.{};
    if (!copyDmlParts(self, st, &table, &op, &ret)) {
        api.setDiag("COPY query must not be a utility command", .{});
        return error.RawDdlError;
    }
    if (copyRuleError(self, table, op)) |e2| {
        api.setDiag("{s}", .{e2});
        return error.RawDdlError;
    }
    if (ret.len == 0) {
        api.setDiag("COPY query must have a RETURNING clause", .{});
        return error.RawDdlError;
    }
    var ids = copyBeforeIds(self, alloc, st, table) catch std.ArrayList(i64).empty;
    defer ids.deinit(alloc);
    runCopyTriggers(self, alloc, table, op, true, ids.items);
    const res = try api.runtime_ops.execInnerStmt(self, alloc, st);
    var after_ids = std.ArrayList(i64).empty;
    defer after_ids.deinit(alloc);
    for (res.rows) |r| {
        if (r.len > 0 and r[0] == .int) after_ids.append(alloc, r[0].int) catch {};
    }
    runCopyTriggers(self, alloc, table, op, false, if (after_ids.items.len > 0) after_ids.items else ids.items);
    var body = std.ArrayList(u8).empty;
    for (res.rows) |row| try copyRow(self, &body, alloc, row, res.columns, cp, cp.csv);
    return .{ .copy_out = try body.toOwnedSlice(alloc), .copy_cols = res.columns.len, .affected = res.rows.len };
}

pub fn copyCell(self: *Engine, alloc: std.mem.Allocator, v: api.Value, cp: anytype, csv: bool, force: bool) api.EngineError![]const u8 {
    _ = self;
    const delim: u8 = cp.delimiter orelse (if (csv) @as(u8, ',') else @as(u8, '\t'));
    const qch: u8 = cp.quote orelse '"';
    const ech: u8 = cp.escape orelse qch;
    if (v.isNull()) return if (csv) "" else if (cp.null_str) |ns| ns else "\\N";
    const raw = if (v == .boolean) (if (v.boolean) "t" else "f") else try api.formatValue(alloc, v);
    if (!csv) {
        if (cp.null_str) |ns| {
            if (std.mem.eql(u8, raw, ns)) {
                return std.fmt.allocPrint(alloc, "\\{s}", .{ns});
            }
        }
        var ob = std.ArrayList(u8).empty;
        for (raw) |ch| switch (ch) {
            '\\' => try ob.appendSlice(alloc, "\\\\"),
            '\n' => try ob.appendSlice(alloc, "\\n"),
            '\r' => try ob.appendSlice(alloc, "\\r"),
            '\t' => try ob.appendSlice(alloc, "\\t"),
            else => try ob.append(alloc, ch),
        };
        return ob.toOwnedSlice(alloc);
    }
    const need = force or std.mem.indexOfAny(u8, raw, &[_]u8{ delim, qch, '\n', '\r' }) != null;
    if (!need) return raw;
    var b = std.ArrayList(u8).empty;
    try b.append(alloc, qch);
    for (raw) |ch| {
        if (ch == qch or ch == ech) try b.append(alloc, ech);
        try b.append(alloc, ch);
    }
    try b.append(alloc, qch);
    return b.toOwnedSlice(alloc);
}

pub fn execCopyTo(self: *Engine, alloc: std.mem.Allocator, cp: anytype) api.EngineError!api.Result {
    if (cp.dml != null) return execCopyDml(self, alloc, cp);
    if (cp.select) |sub| {
        if (sub.into_table != null) {
            api.setDiag("COPY (SELECT INTO) is not supported", .{});
            return error.RawDdlError;
        }
    }
    if (cp.header_match) {
        api.setDiag("cannot use \"match\" with HEADER in COPY TO", .{});
        return error.RawDdlError;
    }
    if (cp.header_invalid) {
        api.setDiag("header requires a Boolean value or \"match\"", .{});
        return error.RawDdlError;
    }
    var body = std.ArrayList(u8).empty;
    var names: []const []const u8 = &.{};
    var ncols: usize = 0;
    var nrows: usize = 0;
    const csv = cp.csv;
    if (cp.select) |sub| {
        const res = try api.exec_ops.execSelect(self, alloc, sub, true);
        names = res.columns;
        ncols = res.columns.len;
        var rows: []const []api.Value = res.rows;
        if ((sub.join != null or sub.more_joins.len > 0) and sub.order_by.len == 0) {
            const sorted = try alloc.dupe([]api.Value, res.rows);
            std.mem.sort([]api.Value, sorted, {}, struct {
                fn less(_: void, a: []api.Value, b: []api.Value) bool {
                    if (a.len == 0 or b.len == 0) return a.len < b.len;
                    return api.ddl_ops.valueLess(a[0], b[0]);
                }
            }.less);
            rows = sorted;
        }
        for (rows) |row| {
            try copyRow(self, &body, alloc, row, names, cp, csv);
            nrows += 1;
        }
    } else {
        var mnb: [128]u8 = undefined;
        const mnl = std.ascii.lowerString(mnb[0..@min(cp.table.len, mnb.len)], cp.table[0..@min(cp.table.len, mnb.len)]);
        if (self.matview_nodata.contains(mnl)) {
            api.setDiag("cannot copy from unpopulated materialized view \"{s}\"\nHINT:  Use the REFRESH MATERIALIZED VIEW command.", .{api.catalog_ops.stripSchema(cp.table)});
            return error.RawDdlError;
        }
        const t = self.find(cp.table) orelse {
            var nb: [128]u8 = undefined;
            const nl = std.ascii.lowerString(nb[0..@min(cp.table.len, nb.len)], cp.table[0..@min(cp.table.len, nb.len)]);
            if (self.views.contains(nl) or self.views.contains(cp.table)) {
                api.setDiag("cannot copy from view \"{s}\"\nHINT:  Try the COPY (SELECT ...) TO variant.", .{cp.table});
                return error.RawDdlError;
            }
            return error.TableNotFound;
        };
        api.ddl_ops.ensureRowsMaterialized(self, cp.table);
        ncols = t.cols.len;
        const cn = try alloc.alloc([]const u8, t.cols.len);
        for (t.cols, 0..) |c, i| cn[i] = c.name;
        names = cn;
        for (t.rows.items, 0..) |_, ri| {
            if (api.core_ops.isRowDeleted(t, ri)) continue;
            // Direct table COPY must respect MVCC visibility: rows superseded
            // by an UPDATE keep their old version in the row buffer.
            if (!api.runtime_ops.visibleRow(self, t, ri)) continue;
            for (0..t.cols.len) |ci| {
                if (ci > 0) try body.append(alloc, cp.delimiter orelse (if (csv) @as(u8, ',') else @as(u8, '\t')));
                const forced = if (ci < names.len) forceQuoted(self, cp, names[ci]) else false;
                try body.appendSlice(alloc, try copyCell(self, alloc, api.core_ops.cellValueFromRow(t, ci, ri), cp, csv, forced));
            }
            try body.append(alloc, '\n');
            nrows += 1;
        }
    }
    var out = std.ArrayList(u8).empty;
    if (cp.header) {
        var first = true;
        for (names) |nm| {
            if (!first) try out.append(alloc, if (csv) ',' else '\t');
            first = false;
            try out.appendSlice(alloc, try copyCell(self, alloc, .{ .text = nm }, cp, csv, false));
        }
        try out.append(alloc, '\n');
    }
    try out.appendSlice(alloc, body.items);
    const data_out = try out.toOwnedSlice(alloc);
    if (cp.to_stdout) return .{ .copy_out = data_out, .copy_cols = ncols, .affected = nrows };
    const io = self.io orelse return error.Unsupported;
    var file = std.Io.Dir.cwd().createFile(io, cp.path, .{}) catch return error.FileNotFound;
    defer file.close(io);
    file.writeStreamingAll(io, data_out) catch return error.FileNotFound;
    return .{ .affected = nrows };
}

pub fn forceQuoted(self: *Engine, cp: anytype, name: []const u8) bool {
    _ = self;
    for (cp.force_quote) |f| {
        if (std.mem.eql(u8, f, "*") or std.ascii.eqlIgnoreCase(f, name)) return true;
    }
    return false;
}

pub fn copyRow(self: *Engine, out: *std.ArrayList(u8), alloc: std.mem.Allocator, row: []const api.Value, names: []const []const u8, cp: anytype, csv: bool) api.EngineError!void {
    for (row, 0..) |v, ci| {
        if (ci > 0) try out.append(alloc, cp.delimiter orelse (if (csv) @as(u8, ',') else @as(u8, '\t')));
        const forced = if (ci < names.len) forceQuoted(self, cp, names[ci]) else false;
        try out.appendSlice(alloc, try copyCell(self, alloc, v, cp, csv, forced));
    }
    try out.append(alloc, '\n');
}

pub fn truncateTree(self: *Engine, alloc: std.mem.Allocator, name: []const u8, depth: usize) api.EngineError!usize {
    const t = self.find(name) orelse return error.TableNotFound;
    const n = t.rows.items.len;
    if (api.runtime_ops.inTxn(self)) {
        api.runtime_ops.txSnapshot(self, self.gpa, t.name) catch {};
        const mine = api.runtime_ops.curTxid(self);
        if (t.xmax.items.len < t.rows.items.len) t.xmax.resize(self.gpa, t.rows.items.len) catch {};
        if (t.deleted.items.len < t.rows.items.len) t.deleted.resize(self.gpa, t.rows.items.len) catch {};
        for (t.rows.items, 0..) |_, ri| {
            if (ri < t.xmax.items.len) t.xmax.items[ri] = mine;
            if (ri < t.deleted.items.len) t.deleted.items[ri] = 1;
        }
    } else {
        if (!t.rows_shared_dummy) for (t.rows.items) |r| self.gpa.free(r);
        t.rows.clearRetainingCapacity();
        _ = t.arena.reset(.retain_capacity);
    }
    api.runtime_ops.dropColumnar(self, name);
    if (depth < 32) {
        var kids = std.ArrayList([]const u8).empty;
        defer kids.deinit(alloc);
        api.catalog_ops.partChildren(self, alloc, api.catalog_ops.stripSchema(t.name), &kids);
        for (kids.items) |kn| _ = truncateTree(self, alloc, kn, depth + 1) catch 0;
    }
    return n;
}

pub fn execInsert(self: *Engine, alloc: std.mem.Allocator, ins: anytype) api.EngineError!api.Result {
    try api.ddl_ops.checkInsertPriv(self, ins.table);
    if (api.runtime_ops.inTxn(self) and api.catalog_ops.preparedWrote(self, ins.table) and api.catalog_ops.txnRead(self, ins.table)) {
        api.setDiag("could not serialize access due to read/write dependencies among transactions\nDETAIL:  Reason code: Canceled on identification as a pivot, during write.\nHINT:  The transaction might succeed if retried.", .{});
        return error.RawDdlError;
    }
    {
        const t0 = self.find(ins.table) orelse return error.TableNotFound;
        for (ins.rows) |ve| {
            if (ins.columns.len > 0 and ve.len != ins.columns.len) {
                if (ve.len < ins.columns.len) api.setDiag("INSERT has more target columns than expressions", .{}) else api.setDiag("INSERT has more expressions than target columns", .{});
                return error.RawDdlError;
            }
            if (ins.columns.len == 0 and ve.len > t0.cols.len) {
                api.setDiag("INSERT has more expressions than target columns", .{});
                return error.RawDdlError;
            }
            try validateInsertNotNull(self, alloc, t0, ins, ve);
        }
    }
    const t = self.find(ins.table) orelse return error.TableNotFound;
    api.ddl_ops.ensureRowsMaterialized(self, ins.table);
    try api.runtime_ops.txSnapshot(self, alloc, ins.table);
    var count: usize = 0;
    var appended_ct = true;
    var reused: usize = 0;
    var ret_rows = std.ArrayList([]api.Value).empty;
    defer ret_rows.deinit(alloc);
    for (ins.rows) |val_exprs| {
        const row = try self.gpa.alloc(api.Value, t.cols.len);
        for (row, 0..) |*cell, ci| cell.* = if (t.ch_defaults) api.core_ops.defaultValue(t.cols[ci].ty) else .null;
        if (ins.columns.len == 0) {
            for (val_exprs, 0..) |ve, i| {
                if (isDefaultExpr(ve)) continue;
                const v = try self.eval(alloc, ve, null, &.{}, null);
                row[i] = try api.core_ops.coerce(t, i, v);
            }
        } else {
            for (ins.columns, 0..) |cname, ci| {
                const idx = api.core_ops.findCol(t, cname) orelse return error.SyntaxError;
                if (isDefaultExpr(val_exprs[ci])) continue;
                const v = try self.eval(alloc, val_exprs[ci], null, &.{}, null);
                row[idx] = try api.core_ops.coerce(t, idx, v);
            }
        }
        // DEFAULT (explicit or due to omitted trailing values) applies the
        // column default / serial sequence.
        for (0..t.cols.len) |ci| {
            if (row[ci] != .null) continue;
            var explicit_default = false;
            var omitted = true;
            if (ins.columns.len > 0) {
                omitted = true;
                for (ins.columns, 0..) |cn, k| {
                    if (!std.ascii.eqlIgnoreCase(cn, t.cols[ci].name)) continue;
                    omitted = false;
                    if (k < val_exprs.len and isDefaultExpr(val_exprs[k])) explicit_default = true;
                }
            } else if (ci < val_exprs.len) {
                omitted = false;
                if (isDefaultExpr(val_exprs[ci])) explicit_default = true;
            }
            if (!omitted and !explicit_default) continue;
            if (t.cols[ci].serial) {
                row[ci] = .{ .int = t.serial_next };
                t.serial_next += 1;
            } else applyColumnDefault(self, t, ci, &row[ci]);
        }
        for (0..t.cols.len) |ci| {
            if (t.cols[ci].serial and row[ci] == .null) {
                row[ci] = .{ .int = t.serial_next };
                t.serial_next += 1;
            }
        }
        {
            const ta = t.arena.allocator();
            for (row) |*cell| {
                if (cell.* == .text) {
                    const oldh = std.hash.Wyhash.hash(0, cell.text);
                    const oldrec = self.text_comp.get(@intFromPtr(cell.text.ptr));
                    const oldcode = if (oldrec != null and oldrec.?.hash == oldh) oldrec.?.code else self.text_comp_content.get(oldh);
                    const nt = try ta.dupe(u8, cell.text);
                    cell.* = .{ .text = nt };
                    if (oldcode) |oc| { const nh = std.hash.Wyhash.hash(0, nt); self.text_comp.put(@intFromPtr(nt.ptr), .{ .code = oc, .hash = nh }) catch {}; self.text_comp_content.put(nh, oc) catch {}; }
                }
            }
        }
        noteSerialValues(t, row);
        api.runtime_ops.noteTextCompression(self, t, row);
        if (std.c.getenv("ZHDB_DBG_STR") != null and count == 0) std.debug.print("[eval] row0 {any}\n", .{row});
        var iplb: [256]u8 = undefined;
        const ipl = std.ascii.lowerString(iplb[0..@min(t.name.len, iplb.len)], t.name[0..@min(t.name.len, iplb.len)]);
        if (self.partitioned.contains(ipl)) {
            if (try api.runtime_ops.routePartition(self, self.gpa, t, row)) |r| {
                defer self.gpa.free(r.row);
                self.insertRow(r.child, r.row) catch |e| {
                    self.gpa.free(row);
                    return e;
                };
                self.gpa.free(row);
                count += 1;
                continue;
            }
            if (api.runtime_ops.routeHashPartition(self, t, row)) |child| { try self.insertRow(child, row); self.gpa.free(row); count += 1; continue; }
        }
        try api.catalog_ops.checkDefaultPartition(self, t, row);
        api.runtime_ops.checkUniqueInsert(self, ins.table, row) catch |e| {
            // ON CONFLICT DO NOTHING: skip the conflicting row.
            if (self.suppress_dup) {
                self.gpa.free(row);
                continue;
            }
            return e;
        };
        api.runtime_ops.checkUnique(self, ins.table, t, row) catch |e| {
            self.gpa.free(row);
            return e;
        };
        if (!api.runtime_ops.inTxn(self) and t.free_slots.items.len > 0 and api.ddl_ops.reuseSlot(self, t, row)) {
            self.gpa.free(row);
            count += 1;
            reused += 1;
            continue;
        }
        // Constraints must be verified before the row becomes visible.
        try checkNotNull(self, t, row);
        try enforceChecks(self, t, row);
        const nri = try api.core_ops.appendStoredRow(self.gpa, t, row);
        const irc = if (self.forced_comp_code != 0) self.forced_comp_code else api.runtime_ops.compCodeForRow(self, t, t.rows.items[nri]);
        api.runtime_ops.setRowComp(self, t, nri, irc);
        self.forced_comp_code = 0;
        t.xmin.items[nri] = api.runtime_ops.curTxid(self);
        api.catalog_ops.stampInsert(self, t, nri);
        api.runtime_ops.markDirty(self, t, nri);
        if (!api.runtime_ops.inTxn(self) and !t.is_temp) {
            if (self.findColumnar(t.name)) |ct| {
                const ca = ct.arena.allocator();
                if (ct.nrows < nri and !ct.padRows(ca, nri)) appended_ct = false;
                if (ct.nrows == nri) {
                    if (!ct.appendRow(ca, row)) appended_ct = false;
                } else {
                    appended_ct = false;
                }
            } else {
                appended_ct = false;
            }
        }
        if (api.runtime_ops.inTxn(self)) {
            if (self.findColumnar(t.name)) |ct| {
                if (ct.delta_owner == 0 or ct.delta_owner == api.runtime_ops.curTxid(self)) {
                    const ca = ct.arena.allocator();
                    if (ct.appendRow(ca, row)) {
                        ct.delta_owner = api.runtime_ops.curTxid(self);
                    } else {
                        ct.delta_inserts = true;
                    }
                } else {
                    ct.delta_inserts = true;
                }
            }
        }
        try api.catalog_ops.checkExclusion(self, t, row);
        if (ins.returning.len > 0) try ret_rows.append(alloc, try alloc.dupe(api.Value, row));
        self.gpa.free(row);
        count += 1;
    }
    if (count > 0) {
        api.join_ops.dropFloatCounts(self, t.name);
        api.query_ops.bumpTableVer(self, t.name);
    }
    if (api.runtime_ops.inTxn(self) and count > 0) api.ddl_ops.txnViewDrop(self, t.name);
    if (count > 0 and !api.runtime_ops.inTxn(self) and !t.is_temp) {
        if (!appended_ct) try self.buildColumnar(t.name);
        if (std.c.getenv("ZHDB_EXPLAIN") != null) {
            var free_segs: usize = 0;
            for (t.seg_free_rows.items) |n| {
                if (n > 0) free_segs += 1;
            }
            std.debug.print("[insert] {s}: reused={d} appended={d} rebuild={} rows={d} free_slots={d} free_segments={d}\n", .{
                t.name,
                reused,
                count - reused,
                !appended_ct,
                t.rows.items.len,
                t.free_slots.items.len - t.free_head,
                free_segs,
            });
        }
    }
    if (ins.returning.len > 0) return try returningResult(self, alloc, t, ins.returning, ret_rows.items);
    return .{ .affected = count };
}

pub fn execUpdate(self: *Engine, alloc: std.mem.Allocator, u: anytype) api.EngineError!api.Result {
    const t = self.find(u.table) orelse return error.TableNotFound;
    api.join_ops.dropFloatCounts(self, u.table);
    api.query_ops.bumpTableVer(self, u.table);
    api.ddl_ops.ensureRowsMaterialized(self, u.table);
    try api.runtime_ops.txSnapshot(self, alloc, u.table);
    try api.core_ops.ensureVersionArrays(self.gpa, t);
    const mine = api.runtime_ops.curTxid(self);
    var targets = std.ArrayList(usize).empty;
    defer targets.deinit(self.gpa);
    for (t.rows.items, 0..) |_, ri| {
        if (api.core_ops.isRowDeleted(t, ri)) continue;
        if (!api.runtime_ops.visibleRow(self, t, ri)) continue;
        const mrow = try api.core_ops.materializeRow(alloc, t, ri);
        if (u.where) |w| {
            const v = try self.eval(alloc, w, mrow, t.cols, null);
            if (!api.core_ops.truthy(v)) continue;
        }
        if (ri < t.xmax.items.len) {
            const xm = t.xmax.items[ri];
            if (xm != 0 and xm != mine and api.runtime_ops.isInFlight(self, xm)) return error.SerializationFailure;
        }
        try targets.append(self.gpa, ri);
    }
    if (targets.items.len == 0) return try returningResult(self, alloc, t, u.returning, &.{});
    // Validate all replacement rows before mutating anything, so a
    // constraint failure leaves the table untouched (statement atomicity).
    var news = std.ArrayList([]api.Value).empty;
    defer news.deinit(alloc);
    var pend = std.StringHashMap(void).init(alloc);
    defer {
        var pit = pend.keyIterator();
        while (pit.next()) |k| alloc.free(k.*);
        pend.deinit();
    }
    for (targets.items) |ri| {
        const mrow0 = try api.core_ops.materializeRow(alloc, t, ri);
        const nv0 = try alloc.alloc(api.Value, t.cols.len);
        @memcpy(nv0, mrow0);
        for (u.assignments) |a| {
            const idx = api.core_ops.findCol(t, a.col) orelse return error.UnknownColumn;
            if (isDefaultExpr(a.value)) {
                nv0[idx] = .null;
                if (t.cols[idx].serial) {
                    nv0[idx] = .{ .int = t.serial_next };
                    t.serial_next += 1;
                } else applyColumnDefault(self, t, idx, &nv0[idx]);
                continue;
            }
            const v = try self.eval(alloc, a.value, mrow0, t.cols, null);
            nv0[idx] = try api.core_ops.coerce(t, idx, v);
        }
        try checkNotNull(self, t, nv0);
        try enforceChecks(self, t, nv0);
        try api.runtime_ops.checkUniqueInsertSkip(self, u.table, nv0, ri);
        for (self.uniq_sets.items, 0..) |us, ui2| {
            if (!std.ascii.eqlIgnoreCase(api.catalog_ops.stripSchema(us.table), api.catalog_ops.stripSchema(u.table))) continue;
            var has_null = false;
            for (us.cols) |cn| {
                const ci2 = api.core_ops.findCol(t, cn) orelse continue;
                if (ci2 >= nv0.len or nv0[ci2] == .null) has_null = true;
            }
            if (has_null) continue;
            const key2 = try api.runtime_ops.fmtKeyVals(self, t, us.cols, nv0);
            const pk3 = try std.fmt.allocPrint(alloc, "{d}|{s}", .{ ui2, key2 });
            if (pend.contains(pk3)) {
                const cl2 = try api.runtime_ops.fmtColsList(self, us.cols);
                var lnb2: [256]u8 = undefined;
                const lnn2 = api.catalog_ops.stripSchema(us.name);
                const lname2 = std.ascii.lowerString(lnb2[0..@min(lnn2.len, lnb2.len)], lnn2[0..@min(lnn2.len, lnb2.len)]);
                api.setDiag("duplicate key value violates unique constraint \"{s}\"\nDETAIL:  Key {s}={s} already exists.", .{ lname2, cl2, key2 });
                return error.DuplicateKey;
            }
            try pend.put(pk3, {});
        }
        try news.append(alloc, nv0);
    }
    var n: usize = 0;
    var ret_rows = std.ArrayList([]api.Value).empty;
    defer ret_rows.deinit(alloc);
    for (targets.items, news.items) |ri, newv| {
        if (ri < t.xmax.items.len) t.xmax.items[ri] = mine;
        {
            const ta = t.arena.allocator();
            for (newv) |*cell| {
                if (cell.* == .text) {
                    const oldh = std.hash.Wyhash.hash(0, cell.text);
                    const oldrec = self.text_comp.get(@intFromPtr(cell.text.ptr));
                    const oldcode = if (oldrec != null and oldrec.?.hash == oldh) oldrec.?.code else self.text_comp_content.get(oldh);
                    const nt = try ta.dupe(u8, cell.text);
                    cell.* = .{ .text = nt };
                    if (oldcode) |oc| { const nh = std.hash.Wyhash.hash(0, nt); self.text_comp.put(@intFromPtr(nt.ptr), .{ .code = oc, .hash = nh }) catch {}; self.text_comp_content.put(nh, oc) catch {}; }
                }
            }
        }
        if (ri < t.cmin.items.len) t.cmin.items[ri] = api.catalog_ops.comboOrCmd(self, t, ri);
        const nri = try api.core_ops.appendStoredRow(self.gpa, t, newv);
        api.runtime_ops.setRowComp(self, t, nri, api.runtime_ops.compCodeForRow(self, t, t.rows.items[nri]));
        api.runtime_ops.noteTextCompression(self, t, t.rows.items[nri]);
        for (u.assignments) |asg| {
            if (asg.value.* != .column) continue;
            const qn = asg.value.column;
            const dot = std.mem.indexOfScalar(u8, qn, '.') orelse continue;
            const src = self.find(self.resolveTableName(qn[0..dot])) orelse continue;
            if (src.rows.items.len == 0) continue;
            const ci2 = api.core_ops.findCol(t, asg.col) orelse continue;
            if (ci2 >= t.rows.items[nri].len) continue;
            for (src.rows.items[0]) |sv| {
                if (sv != .text) continue;
                const h = std.hash.Wyhash.hash(0, sv.text);
                var code: ?u8 = null;
                if (self.text_comp.get(@intFromPtr(sv.text.ptr))) |rec| { if (rec.hash == h) code = rec.code; }
                if (code == null) code = self.text_comp_content.get(h);
                if (code) |cc| {
                    const dv = t.rows.items[nri][ci2];
                    if (dv == .text) { const dh = std.hash.Wyhash.hash(0, dv.text); self.text_comp.put(@intFromPtr(dv.text.ptr), .{ .code = cc, .hash = dh }) catch {}; self.text_comp_content.put(dh, cc) catch {}; }
                    api.runtime_ops.setRowComp(self, t, nri, cc);
                }
                break;
            }
        }
        t.xmin.items[nri] = mine;
        api.catalog_ops.stampInsert(self, t, nri);
        if (t.ctid.items.len <= nri) {
            const old = t.ctid.items.len;
            t.ctid.resize(self.gpa, nri + 1) catch {};
            var k = old;
            while (k < nri + 1) : (k += 1) t.ctid.items[k] = @intCast(k);
        }
        const cid = api.core_ops.ctIdOf(t, ri);
        t.ctid.items[nri] = cid;
        api.runtime_ops.markDirty(self, t, cid);
        const was_txn = api.runtime_ops.inTxn(self);
        if (!was_txn) {
            t.dead_rows += 1;
            noteDeadSlot(self, t, ri);
        }
        if (self.findColumnar(t.name)) |ct| {
            if (ct.delta_owner == 0 or ct.delta_owner == mine) {
                if (ct.patchRow(cid, newv)) {
                    for (0..ct.cols.len) |ci| ct.refreshBlockStats(ci, cid);
                    if (was_txn) ct.delta_owner = mine;
                    if (std.c.getenv("ZHDB_EXPLAIN") != null) std.debug.print("[plan] update overlay: row={d} ct={d} owner={d}\n", .{ ri, cid, if (was_txn) mine else 0 });
                }
            }
        }
        if (std.ascii.eqlIgnoreCase(u.table, "pg_class")) {
            var has_opt = false;
            for (u.assignments) |a| if (std.ascii.eqlIgnoreCase(a.col, "reloptions")) {
                has_opt = true;
            };
            if (has_opt) {
                const ci_nm = api.core_ops.findCol(t, "relname");
                const ci_ro = api.core_ops.findCol(t, "reloptions");
                if (ci_nm != null and ci_ro != null and ci_nm.? < newv.len and ci_ro.? < newv.len and newv[ci_nm.?] == .text and newv[ci_ro.?] == .text) {
                    api.catalog_ops.setReloptsFromText(self, newv[ci_nm.?].text, newv[ci_ro.?].text);
                }
            }
        }
        if (u.returning.len > 0) try ret_rows.append(alloc, newv);
        n += 1;
    }
    if (api.runtime_ops.inTxn(self)) api.ddl_ops.txnViewDrop(self, t.name);
    if (std.c.getenv("ZHDB_EXPLAIN") != null) std.debug.print("[plan] update mvcc: {d} versions\n", .{n});
    if (u.returning.len > 0) return try returningResult(self, alloc, t, u.returning, ret_rows.items);
    return .{ .affected = n };
}

pub fn execDelete(self: *Engine, alloc: std.mem.Allocator, d: anytype) api.EngineError!api.Result {
    if (self.find(d.table) == null) {
        api.setDiag("relation \"{s}\" does not exist", .{d.table});
        return error.TableNotFound;
    }
    if (d.alias) |al| {
        if (d.where) |w| {
            if (api.core_ops.referencesQualifier(w, d.table, al)) return error.InvalidTableAlias;
        }
    }
    if (self.find(d.table)) |_| api.join_ops.dropFloatCounts(self, d.table);
    if (self.find(d.table)) |_| api.query_ops.bumpTableVer(self, d.table);
    const t = self.find(d.table) orelse return error.TableNotFound;
    var del_cols_storage: ?[]api.Column = null;
    if (d.alias) |al| {
        const copy = try alloc.dupe(api.Column, t.cols);
        for (copy) |*c| c.source = al;
        del_cols_storage = copy;
    }
    const del_cols = del_cols_storage orelse t.cols;
    api.ddl_ops.ensureRowsMaterialized(self, d.table);
    try api.runtime_ops.txSnapshot(self, alloc, d.table);
    try api.core_ops.ensureVersionArrays(self.gpa, t);
    const ct = self.findColumnar(d.table);
    if (t.deleted.items.len < t.rows.items.len) {
        const old_len = t.deleted.items.len;
        try t.deleted.resize(self.gpa, t.rows.items.len);
        @memset(t.deleted.items[old_len..], 0);
    }
    if (ct) |c| {
        if (c.tomb == null) {
            const a = c.arena.allocator();
            const bits = try a.alloc(u8, (c.nrows + 7) / 8);
            @memset(bits, 0);
            c.tomb = bits;
        }
    }
    var removed: usize = 0;
    var ret_rows = std.ArrayList([]api.Value).empty;
    defer ret_rows.deinit(alloc);
    var idx_dirty: [32]bool = @splat(false);
    for (t.rows.items, 0..) |row, ri| {
        if (api.core_ops.isRowDeleted(t, ri)) continue;
        const mrow = try api.core_ops.materializeRow(alloc, t, ri);
        if (d.where) |w| {
            const v = try self.eval(alloc, w, mrow, del_cols, null);
            if (!api.core_ops.truthy(v)) continue;
        }
        if (!api.runtime_ops.inTxn(self)) {
            if (t.deleted.items.len < ri + 1) {
                const old_len = t.deleted.items.len;
                try t.deleted.resize(self.gpa, t.rows.items.len);
                @memset(t.deleted.items[old_len..], 0);
            }
            t.deleted.items[ri] = 1;
        }
        if (ri < t.xmax.items.len) t.xmax.items[ri] = api.runtime_ops.curTxid(self);
        if (ri < t.cmin.items.len) t.cmin.items[ri] = api.catalog_ops.comboOrCmd(self, t, ri);
        if (d.returning.len > 0) try ret_rows.append(alloc, mrow);
        removed += 1;
        api.runtime_ops.markDirty(self, t, api.core_ops.ctIdOf(t, ri));
        if (!api.runtime_ops.inTxn(self)) {
            t.dead_rows += 1;
            noteDeadSlot(self, t, ri);
        }
        if (ct) |c| {
            if (c.delta_owner == 0) c.delta_owner = api.runtime_ops.curTxid(self);
            const cid = api.core_ops.ctIdOf(t, ri);
            c.tomb.?[cid / 8] |= @as(u8, 1) << @intCast(cid % 8);
            for (c.keyidx, 0..) |maybe, ci| {
                if (maybe == null or ci >= row.len or ci >= idx_dirty.len) continue;
                const idx = maybe.?;
                if (idx.tree) |*tr| {
                    if (row[ci] == .int) {
                        _ = tr.remove(row[ci].int, @intCast(ri)) catch false;
                        idx_dirty[ci] = true;
                    }
                }
            }
        }
    }
    if (removed > 0) {
        if (ct) |c| {
            for (c.keyidx, 0..) |maybe, ci| {
                if (maybe == null or ci >= idx_dirty.len or !idx_dirty[ci]) continue;
                const idx = maybe.?;
                if (idx.tree) |*tr| {
                    const a2 = c.arena.allocator();
                    if (tr.flatten(a2)) |flat| {
                        idx.keys = flat.keys;
                        idx.offsets = flat.offsets;
                        idx.rows = flat.rows;
                    } else |_| {}
                }
            }
        }
        if (std.c.getenv("ZHDB_EXPLAIN") != null) std.debug.print("[plan] delete tombstones: {d} rows\n", .{removed});
        if (api.runtime_ops.inTxn(self)) {} else {
            const freed = reclaimFreeSegments(self, t);
            if (freed > 0 and std.c.getenv("ZHDB_EXPLAIN") != null) std.debug.print("[reclaim] {s}: {d} rows of whole segments registered for reuse\n", .{ d.table, freed });
            if (!self.background_gc) maybeAutoVacuum(self, d.table);
        }
        if (api.runtime_ops.inTxn(self)) api.ddl_ops.txnViewDrop(self, d.table);
    }
    if (d.returning.len > 0) return try returningResult(self, alloc, t, d.returning, ret_rows.items);
    if (d.returning.len > 0) return try returningResult(self, alloc, t, d.returning, ret_rows.items);
    return .{ .affected = removed };
}

pub fn returningResult(self: *Engine, alloc: std.mem.Allocator, t: *api.Table, ret: []*sql.Expr, rrows: []const []api.Value) api.EngineError!api.Result {
    if (ret.len == 0) return .{ .affected = rrows.len };
    var exps = std.ArrayList(*sql.Expr).empty;
    defer exps.deinit(alloc);
    for (ret) |e| switch (e.*) {
        .star, .star_table => for (t.cols) |c| {
            const ne = try alloc.create(sql.Expr);
            ne.* = .{ .column = c.name };
            try exps.append(alloc, ne);
        },
        else => try exps.append(alloc, e),
    };
    const cols = try alloc.alloc([]const u8, exps.items.len);
    for (exps.items, 0..) |e, i| cols[i] = api.core_ops.exprName(e);
    const out = try alloc.alloc([]api.Value, rrows.len);
    for (rrows, 0..) |row, ri| {
        const orow = try alloc.alloc(api.Value, exps.items.len);
        for (exps.items, 0..) |e, ci| orow[ci] = try self.eval(alloc, e, row, t.cols, null);
        out[ri] = orow;
    }
    return .{ .columns = cols, .rows = out, .affected = rrows.len };
}

pub fn isDefaultExpr(e: *sql.Expr) bool {
    return e.* == .call and std.ascii.eqlIgnoreCase(e.call.name, "__default");
}

pub fn noteSerialValues(t: *api.Table, row: []const api.Value) void {
    for (t.cols, 0..) |c, ci| {
        if (!c.serial or ci >= row.len) continue;
        switch (row[ci]) {
            .int => |v| if (v >= t.serial_next) {
                t.serial_next = v + 1;
            },
            .uint => |v| if (v <= 9223372036854775807) {
                const iv: i64 = @intCast(v);
                if (iv >= t.serial_next) t.serial_next = iv + 1;
            },
            .float => |v| if (v >= -9.2e18 and v <= 9.2e18) {
                const iv: i64 = @intFromFloat(v);
                if (iv >= t.serial_next) t.serial_next = iv + 1;
            },
            else => {},
        }
    }
}
pub fn applyColumnDefault(self: *Engine, t: *api.Table, ci: usize, cell: *api.Value) void {
    _ = self;
    if (cell.* != .null) return;
    var dt = std.mem.trim(u8, t.cols[ci].default_text, " \t\r\n");
    if (dt.len == 0) return;
    if (std.mem.eql(u8, dt, "NULL")) return;
    if (dt.len >= 2 and dt[0] == '\'') {
        if (dt[dt.len - 1] == '\'') {
            cell.* = .{ .text = dt[1 .. dt.len - 1] };
            return;
        }
    }
    if (std.ascii.eqlIgnoreCase(dt, "true")) {
        cell.* = .{ .boolean = true };
        return;
    }
    if (std.ascii.eqlIgnoreCase(dt, "false")) {
        cell.* = .{ .boolean = false };
        return;
    }
    if (std.fmt.parseInt(i64, dt, 10)) |iv| {
        cell.* = .{ .int = iv };
        return;
    } else |_| {}
    if (std.fmt.parseFloat(f64, dt)) |fv| {
        cell.* = .{ .float = fv };
        return;
    } else |_| {}
}

pub fn validateInsertNotNull(self: *Engine, alloc: std.mem.Allocator, t: *api.Table, ins: anytype, exprs: []*sql.Expr) api.EngineError!void {
    const row = try alloc.alloc(api.Value, t.cols.len);
    for (row) |*c| c.* = .null;
    if (ins.columns.len == 0) {
        for (exprs, 0..) |e, i| if (i < row.len) {
            row[i] = try self.eval(alloc, e, null, &.{}, null);
        };
    } else {
        for (ins.columns, 0..) |cn, i| {
            if (i >= exprs.len) break;
            const idx = api.core_ops.findCol(t, cn) orelse return error.SyntaxError;
            if (isDefaultExpr(exprs[i])) continue;
            row[idx] = try self.eval(alloc, exprs[i], null, &.{}, null);
        }
    }
    for (0..t.cols.len) |ci| {
        var explicit_default = false;
        var omitted = true;
        if (ins.columns.len > 0) {
            for (ins.columns, 0..) |cn, k| {
                if (!std.ascii.eqlIgnoreCase(cn, t.cols[ci].name)) continue;
                omitted = false;
                if (k < exprs.len and isDefaultExpr(exprs[k])) explicit_default = true;
            }
        } else if (ci < exprs.len) {
            omitted = false;
            if (isDefaultExpr(exprs[ci])) explicit_default = true;
        }
        if (row[ci] == .null and (omitted or explicit_default)) {
            if (t.cols[ci].serial) row[ci] = .{ .int = 0 } else applyColumnDefault(self, t, ci, &row[ci]);
        }
    }
    for (t.cols, 0..) |c, ci| {
        if (row[ci] == .null and c.default_text.len > 0 and !c.serial) {
            applyColumnDefault(self, t, ci, &row[ci]);
        }
        if (!c.not_null or row[ci] != .null) continue;
        if (c.serial or c.default_text.len > 0) continue;
        try checkNotNull(self, t, row);
        try enforceChecks(self, t, row);
    }
}

pub fn checkNotNull(self: *Engine, t: *api.Table, row: []const api.Value) api.EngineError!void {
    for (t.cols, 0..) |c, i| {
        if (!c.not_null or i >= row.len or row[i] != .null) continue;
        var det = std.ArrayList(u8).empty;
        defer det.deinit(self.gpa);
        det.append(self.gpa, '(') catch {};
        for (row, 0..) |v, k| {
            if (k > 0) det.appendSlice(self.gpa, ", ") catch {};
            if (v == .null) det.appendSlice(self.gpa, "null") catch {} else det.appendSlice(self.gpa, api.formatValue(self.gpa, v) catch "") catch {};
        }
        det.append(self.gpa, ')') catch {};
        api.setDiag("null value in column \"{s}\" of relation \"{s}\" violates not-null constraint\nDETAIL:  Failing row contains {s}.", .{ c.name, t.name, det.items });
        return error.RawDdlError;
    }
}
const columnar = @import("zhdb-columnar");

pub const DeadBlocks = struct { rows: usize = 0, full: usize = 0, partial: usize = 0 };

pub fn savepointCreate(self: *Engine, name: []const u8) !void {
    var sp = api.Savepoint{ .name = try self.gpa.dupe(u8, name) };
    errdefer sp.deinit(self.gpa);
    var it = self.tables.valueIterator();
    while (it.next()) |tp| {
        const t = tp.*;
        if (std.mem.startsWith(u8, t.name, "pg_")) continue;
        const dn = t.deleted.items.len;
        var sn = api.TableSnap{
            .t = t,
            .rows_len = t.rows.items.len,
            .dead_rows = t.dead_rows,
        };
        sn.deleted = try self.gpa.dupe(u8, t.deleted.items[0..dn]);
        sn.xmax = try self.gpa.dupe(u64, t.xmax.items);
        try sp.tables.append(self.gpa, sn);
    }
    try self.savepoints.append(self.gpa, sp);
}

pub fn savepointRollbackTo(self: *Engine, name: []const u8) void {
    var idx: ?usize = null;
    var i: usize = self.savepoints.items.len;
    while (i > 0) {
        i -= 1;
        if (std.ascii.eqlIgnoreCase(self.savepoints.items[i].name, name)) {
            idx = i;
            break;
        }
    }
    const at = idx orelse return;
    while (self.savepoints.items.len > at + 1) {
        var last = self.savepoints.pop().?;
        last.deinit(self.gpa);
    }
    const sp = &self.savepoints.items[at];
    for (sp.tables.items) |sn| {
        const t = sn.t;
        var r = sn.rows_len;
        while (r < t.rows.items.len) : (r += 1) self.gpa.free(t.rows.items[r]);
        if (t.rows.items.len > sn.rows_len) t.rows.shrinkRetainingCapacity(sn.rows_len);
        t.deleted.clearRetainingCapacity();
        t.deleted.appendSlice(self.gpa, sn.deleted) catch {};
        t.xmax.clearRetainingCapacity();
        t.xmax.appendSlice(self.gpa, sn.xmax) catch {};
        while (t.xmin.items.len > t.rows.items.len) _ = t.xmin.pop();
        while (t.cmin.items.len > t.rows.items.len) _ = t.cmin.pop();
        while (t.ctid_num.items.len > t.rows.items.len) _ = t.ctid_num.pop();
        while (t.ctid.items.len > t.rows.items.len) _ = t.ctid.pop();
        t.dead_rows = sn.dead_rows;
    }
    api.ddl_ops.invalidateCatalogs(self);
}

pub fn savepointRelease(self: *Engine, name: []const u8) void {
    var idx: ?usize = null;
    var i: usize = self.savepoints.items.len;
    while (i > 0) {
        i -= 1;
        if (std.ascii.eqlIgnoreCase(self.savepoints.items[i].name, name)) {
            idx = i;
            break;
        }
    }
    const at = idx orelse return;
    while (self.savepoints.items.len > at) {
        var last = self.savepoints.pop().?;
        last.deinit(self.gpa);
    }
}

pub fn gcTick(self: *Engine) usize {
    var reclaimed: usize = 0;
    var names = std.ArrayList([]const u8).empty;
    defer names.deinit(self.gpa);
    var it = self.tables.iterator();
    while (it.next()) |e| {
        const nm = e.value_ptr.*.name;
        if (std.mem.startsWith(u8, nm, "pg_")) continue;
        names.append(self.gpa, nm) catch continue;
    }
    for (names.items) |nm| {
        var t = self.find(nm) orelse continue;
        if (t.rows.items.len == 0) {
            if (self.findColumnar(nm)) |ct| {
                if (ct.nrows > 0 and ct.anyDeleted()) api.ddl_ops.ensureRowsMaterialized(self, nm);
            }
            t = self.find(nm) orelse continue;
        }
        if (t.rows.items.len < 64) continue;
        const db = deadBlocks(self, t);
        const dense = compactionWorthIt(self, nm, db);
        if (dense) {
            if (std.c.getenv("ZHDB_EXPLAIN") != null) {
                const rows = t.rows.items.len;
                std.debug.print("[gc] {s}: dead={d}/{d} ({d:.1}%) full_blocks={d} partial_blocks={d} -> block compaction\n", .{
                    nm, db.rows, rows, if (rows > 0) @as(f64, @floatFromInt(db.rows)) / @as(f64, @floatFromInt(rows)) * 100.0 else 0, db.full, db.partial,
                });
            }
            compactTable(self, nm);
            reclaimed += 1;
            break;
        }
        if (t.dead_rows * 8 >= t.rows.items.len and t.dead_rows >= 64) {
            const st = reclaimSegments(self, nm);
            const dropped = truncateDeadTail(self, nm);
            if (st.rows + dropped > 0) reclaimed += 1;
            break;
        }
    }
    return reclaimed;
}

pub fn maybeAutoVacuum(self: *Engine, name: []const u8) void {
    const t = self.find(name) orelse return;
    if (t.rows.items.len < 64) return;
    if (!self.background_gc and t.dead_rows * 8 >= t.rows.items.len and t.dead_rows >= 64) {
        if (std.c.getenv("ZHDB_EXPLAIN") != null) std.debug.print("[vacuum] {s}: {d} dead rows -> interior compaction\n", .{ name, t.dead_rows });
        compactTable(self, name);
    } else if (std.c.getenv("ZHDB_EXPLAIN") != null and t.free_head < t.free_slots.items.len) {
        std.debug.print("[vacuum] {s}: keep (free segments already hold {d} reusable slots; no rewrite)\n", .{ name, t.free_slots.items.len - t.free_head });
    }
}

pub fn noteDeadSlot(self: *Engine, t: *api.Table, ri: usize) void {
    const seg = ri / api.seg_rows;
    if (t.seg_dead.items.len <= seg) {
        const old = t.seg_dead.items.len;
        t.seg_dead.resize(self.gpa, seg + 1) catch return;
        @memset(t.seg_dead.items[old..], 0);
        const old2 = t.seg_dirty.items.len;
        t.seg_dirty.resize(self.gpa, seg + 1) catch return;
        @memset(t.seg_dirty.items[old2..], 0);
    }
    t.seg_dead.items[seg] += 1;
    if (t.seg_dirty.items[seg] == 0) {
        t.seg_dirty.items[seg] = 1;
        t.free_segments.append(self.gpa, @intCast(seg)) catch {};
    }
}

pub fn noteFreeSlot(self: *Engine, t: *api.Table, ri: usize) void {
    t.free_slots.append(self.gpa, @intCast(ri)) catch return;
    const seg = ri / api.seg_rows;
    if (t.seg_free_rows.items.len <= seg) {
        const old = t.seg_free_rows.items.len;
        t.seg_free_rows.resize(self.gpa, seg + 1) catch return;
        @memset(t.seg_free_rows.items[old..], 0);
    }
    t.seg_free_rows.items[seg] += 1;
}

pub fn sortFreeSlots(self: *Engine, t: *api.Table) void {
    _ = self;
    if (t.free_head > 0) {
        const rem = t.free_slots.items[t.free_head..];
        if (rem.len > 0) std.mem.copyForwards(u32, t.free_slots.items[0..rem.len], rem);
        t.free_slots.items.len = rem.len;
        t.free_head = 0;
    }
    std.mem.sort(u32, t.free_slots.items, {}, std.sort.asc(u32));
}

pub fn reclaimFreeSegments(self: *Engine, t: *api.Table) usize {
    var freed: usize = 0;
    var si: usize = 0;
    var w: usize = 0;
    while (si < t.free_segments.items.len) : (si += 1) {
        const seg = t.free_segments.items[si];
        const lo: usize = @as(usize, seg) * api.seg_rows;
        const hi: usize = @min(lo + api.seg_rows, t.rows.items.len);
        const seg_len = hi - lo;
        const dcount: usize = if (seg < t.seg_dead.items.len) t.seg_dead.items[seg] else 0;
        if (lo >= hi or dcount < seg_len) {
            t.free_segments.items[w] = seg;
            w += 1;
            continue;
        }
        var all_dead = true;
        var ri = lo;
        while (ri < hi and all_dead) : (ri += 1) {
            if (!api.core_ops.isRowDeleted(t, ri)) {
                all_dead = false;
                break;
            }
            const xm: u64 = if (ri < t.xmax.items.len) t.xmax.items[ri] else 0;
            if (xm != 0 and api.runtime_ops.isInFlight(self, xm)) all_dead = false;
        }
        if (!all_dead) {
            t.free_segments.items[w] = seg;
            w += 1;
            continue;
        }
        ri = lo;
        while (ri < hi) : (ri += 1) {
            const row = t.rows.items[ri];
            if (t.placeholder.len == t.cols.len and row.ptr == t.placeholder.ptr) continue;
            self.gpa.free(row);
            t.rows.items[ri] = t.placeholder;
            noteFreeSlot(self, t, ri);
            freed += 1;
        }
        if (t.seg_dead.items.len > seg) t.seg_dead.items[seg] = 0;
        if (t.seg_dirty.items.len > seg) t.seg_dirty.items[seg] = 0;
        if (std.c.getenv("ZHDB_EXPLAIN") != null) std.debug.print("[reclaim] {s}: segment {d} fully free ({d} rows) -> reuse\n", .{ t.name, seg, hi - lo });
    }
    t.free_segments.items.len = w;
    if (t.dead_rows >= freed) t.dead_rows -= freed else t.dead_rows = 0;
    if (freed > 0) sortFreeSlots(self, t);
    return freed;
}

pub fn truncateDeadTail(self: *Engine, name: []const u8) usize {
    const t = self.find(name) orelse return 0;
    var k: usize = 0;
    while (k < t.rows.items.len) : (k += 1) {
        const ri = t.rows.items.len - 1 - k;
        const xm: u64 = if (ri < t.xmax.items.len) t.xmax.items[ri] else 0;
        const dead = api.core_ops.isRowDeleted(t, ri) or (xm != 0 and !api.runtime_ops.isInFlight(self, xm));
        if (!dead) break;
    }
    if (k == 0) return 0;
    var k_dead: usize = 0;
    var i: usize = t.rows.items.len - k;
    while (i < t.rows.items.len) : (i += 1) {
        const row = t.rows.items[i];
        if (t.placeholder.len != t.cols.len or row.ptr != t.placeholder.ptr) {
            self.gpa.free(row);
            k_dead += 1;
        }
    }
    const keep = t.rows.items.len - k;
    t.rows.items.len = keep;
    if (t.deleted.items.len > keep) t.deleted.items.len = keep;
    if (t.xmin.items.len > keep) t.xmin.items.len = keep;
    if (t.xmax.items.len > keep) t.xmax.items.len = keep;
    if (t.dead_rows >= k_dead) t.dead_rows -= k_dead else t.dead_rows = 0;
    t.seg_dead.clearRetainingCapacity();
    t.seg_dirty.clearRetainingCapacity();
    t.free_segments.clearRetainingCapacity();
    var w: usize = 0;
    var si: usize = 0;
    for (t.free_slots.items) |slot| {
        if (slot < keep) {
            t.free_slots.items[w] = slot;
            w += 1;
        }
    }
    t.free_slots.items.len = w;
    t.free_head = 0;
    t.seg_free_rows.clearRetainingCapacity();
    for (t.free_slots.items) |slot| {
        si = slot / api.seg_rows;
        if (t.seg_free_rows.items.len <= si) {
            const old = t.seg_free_rows.items.len;
            t.seg_free_rows.resize(self.gpa, si + 1) catch break;
            @memset(t.seg_free_rows.items[old..], 0);
        }
        t.seg_free_rows.items[si] += 1;
    }
    if (self.findColumnar(name)) |ct| {
        if (ct.nrows > keep) ct.truncateRows(keep);
    }
    return k;
}

pub fn reclaimSegments(self: *Engine, name: []const u8) Engine.ReclaimStats {
    var st = Engine.ReclaimStats{};
    const t = self.find(name) orelse return st;
    for (t.free_segments.items) |seg| {
        const lo: usize = @as(usize, seg) * api.seg_rows;
        const hi: usize = @min(lo + api.seg_rows, t.rows.items.len);
        st.segments += 1;
        var ri = lo;
        while (ri < hi) : (ri += 1) {
            if (!api.core_ops.isRowDeleted(t, ri)) continue;
            const row = t.rows.items[ri];
            if (t.placeholder.len == t.cols.len and row.ptr == t.placeholder.ptr) continue;
            const xm: u64 = if (ri < t.xmax.items.len) t.xmax.items[ri] else 0;
            if (xm != 0 and api.runtime_ops.isInFlight(self, xm)) continue;
            self.gpa.free(row);
            t.rows.items[ri] = t.placeholder;
            noteFreeSlot(self, t, ri);
            st.rows += 1;
        }
        if (t.seg_dead.items.len > seg) t.seg_dead.items[seg] = 0;
        if (t.seg_dirty.items.len > seg) t.seg_dirty.items[seg] = 0;
    }
    t.free_segments.clearRetainingCapacity();
    if (t.dead_rows >= st.rows) t.dead_rows -= st.rows else t.dead_rows = 0;
    if (st.rows > 0) sortFreeSlots(self, t);
    return st;
}

pub fn compactTable(self: *Engine, name: []const u8) void {
    const t = self.find(name) orelse return;
    const rows_before = t.rows.items.len;
    const t_start = api.runtime_ops.nowNs();
    self.wb_full = true;
    self.wb_dirty.clearRetainingCapacity();
    const had_tomb = t.deleted.items.len > 0;
    const had_versions = t.xmax.items.len > 0;
    if (!had_tomb and !had_versions) return;
    var w: usize = 0;
    var remap = std.ArrayList(u32).empty;
    defer remap.deinit(self.gpa);
    remap.resize(self.gpa, t.rows.items.len) catch {};
    @memset(remap.items, 0xFFFF_FFFF);
    for (t.rows.items, 0..) |row, ri| {
        const dead = api.core_ops.isRowDeleted(t, ri) or (ri < t.xmax.items.len and t.xmax.items[ri] != 0 and !api.runtime_ops.isInFlight(self, t.xmax.items[ri]));
        if (dead) {
            if (t.placeholder.len != t.cols.len or row.ptr != t.placeholder.ptr) self.gpa.free(row);
            continue;
        }
        if (w < remap.items.len) remap.items[ri] = @intCast(w);
        t.rows.items[w] = row;
        if (ri < t.xmin.items.len) t.xmin.items[w] = t.xmin.items[ri];
        if (ri < t.xmax.items.len) {
            const xm = t.xmax.items[ri];
            t.xmax.items[w] = if (xm != 0 and api.runtime_ops.isInFlight(self, xm)) xm else 0;
        }
        w += 1;
    }
    t.rows.items.len = w;
    if (t.xmin.items.len > w) t.xmin.items.len = w;
    if (t.xmax.items.len > w) t.xmax.items.len = w;
    t.deleted.clearRetainingCapacity();
    t.dead_rows = 0;
    t.seg_dead.clearRetainingCapacity();
    t.seg_dirty.clearRetainingCapacity();
    t.free_segments.clearRetainingCapacity();
    t.free_slots.clearRetainingCapacity();
    t.free_head = 0;
    t.seg_free_rows.clearRetainingCapacity();
    // Rows store typed sentinels for NULLs; the per-column null bitmap is the
    // source of truth. Remap it together with the surviving rows instead of
    // re-deriving nulls from the sentinel cell values (which would drop every
    // NULL when a transaction commits).
    const nwords = (t.rows.items.len + 7) / 8;
    for (t.nulls, 0..) |slot, ci| {
        const bits = slot orelse continue;
        const nb = self.gpa.alloc(u8, @max(nwords, 1)) catch {
            self.gpa.free(bits);
            t.nulls[ci] = null;
            continue;
        };
        @memset(nb, 0xff);
        var ri: usize = 0;
        while (ri < remap.items.len) : (ri += 1) {
            const nw = remap.items[ri];
            if (nw == 0xFFFF_FFFF) continue;
            if (ri / 8 >= bits.len) continue;
            if ((bits[ri / 8] >> @intCast(ri % 8)) & 1 == 0 and nw / 8 < nb.len) {
                nb[nw / 8] &= ~(@as(u8, 1) << @intCast(nw % 8));
            }
        }
        self.gpa.free(bits);
        t.nulls[ci] = nb;
    }
    for (t.rows.items, 0..) |row, ri| {
        for (0..t.cols.len) |ci| {
            if (row[ci] == .null) api.core_ops.tableSetNull(self.gpa, t, ci, ri, true) catch {};
        }
    }
    self.index_remap = remap.items;
    defer self.index_remap = null;
    self.buildColumnar(name) catch {};
    const dt = api.runtime_ops.nowNs() - t_start;
    if (rows_before > 0 and dt > 0) {
        const sample = @as(f64, @floatFromInt(dt)) / @as(f64, @floatFromInt(rows_before));
        const alpha: f64 = if (self.compact_samples < 4) 0.5 else 0.2;
        self.compact_row_ns = std.math.clamp((1.0 - alpha) * self.compact_row_ns + alpha * sample, 5.0, 5000.0);
        self.compact_samples += 1;
        self.costs_dirty = true;
        if (std.c.getenv("ZHDB_EXPLAIN") != null) {
            std.debug.print("[compact] {s}: rows={d} ns/row={d:.1} (learned {d:.1})\n", .{
                name,
                rows_before,
                sample,
                self.compact_row_ns,
            });
        }
    }
}

pub fn learnAlpha(self: *Engine) f64 {
    return if (self.wb_samples < 6) 0.5 else 0.2;
}

pub fn learnWrite(self: *Engine, bytes: usize, ns: anytype) void {
    if (bytes == 0 or std.c.getenv("ZHDB_WB_NO_LEARN") != null) return;
    const sample = @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(bytes));
    const a = learnAlpha(self);
    self.wb_write_ns_byte = std.math.clamp((1.0 - a) * self.wb_write_ns_byte + a * sample, 0.05, 50.0);
    self.wb_samples += 1;
    self.costs_dirty = true;
}

pub fn learnEncode(self: *Engine, rows: usize, ns: anytype) void {
    if (rows == 0 or std.c.getenv("ZHDB_WB_NO_LEARN") != null) return;
    const sample = @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(rows));
    const a = learnAlpha(self);
    self.wb_encode_ns_row = std.math.clamp((1.0 - a) * self.wb_encode_ns_row + a * sample, 1.0, 2000.0);
    self.wb_samples += 1;
    self.costs_dirty = true;
}

pub fn noteReplaySample(self: *Engine, rows: usize, ns: anytype) void {
    if (rows == 0 or std.c.getenv("ZHDB_WB_NO_LEARN") != null) return;
    const sample = @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(rows));
    const a = learnAlpha(self);
    self.wb_replay_ns_row = std.math.clamp((1.0 - a) * self.wb_replay_ns_row + a * sample, 5.0, 20000.0);
    self.wb_samples += 1;
    self.costs_dirty = true;
}

pub fn refreshWbTrailer(self: *Engine, io: std.Io, path: []const u8) void {
    var tr: [columnar.trailer_len_v3]u8 = undefined;
    columnar.Table.encodeWbTrailer(.{
        .write_ns_byte = self.wb_write_ns_byte,
        .encode_ns_row = self.wb_encode_ns_row,
        .replay_ns_row = self.wb_replay_ns_row,
        .compact_row_ns = self.compact_row_ns,
        .samples = self.wb_samples,
        .scan_row_ns = self.cost_scan_row,
        .str_raw_ns = self.cost_str_raw_row,
        .str_dict_ns = self.cost_str_dict_row,
    }, &tr);
    const f = std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write }) catch return;
    defer f.close(io);
    const size = (f.stat(io) catch return).size;
    var has: usize = 0;
    const lens = [3]usize{ columnar.trailer_len_v3, columnar.trailer_len_v2, columnar.trailer_len_v1 };
    for (lens) |l| {
        if (size < l) continue;
        var tail: [4]u8 = undefined;
        const n = f.readPositionalAll(io, &tail, size - l) catch 0;
        if (n == 4 and std.mem.eql(u8, &tail, "ZBT1")) {
            has = l;
            break;
        }
    }
    if (has != 0 and has != columnar.trailer_len_v3) {
        f.setLength(io, size - has + columnar.trailer_len_v3) catch return;
        f.writePositionalAll(io, &tr, size - has) catch return;
        f.sync(io) catch {};
        return;
    }
    const off: u64 = if (has == columnar.trailer_len_v3) size - columnar.trailer_len_v3 else size;
    f.writePositionalAll(io, &tr, off) catch return;
    f.sync(io) catch {};
    if (std.c.getenv("ZHDB_EXPLAIN") != null) {
        std.debug.print("[writeback] trailer refreshed at {d} write={d:.2}ns/B enc={d:.1}ns/row rep={d:.1}ns/row scan={d:.2}ns/row str_raw={d:.2} str_dict={d:.2} samples={d}\n", .{
            off,                self.wb_write_ns_byte, self.wb_encode_ns_row,  self.wb_replay_ns_row,
            self.cost_scan_row, self.cost_str_raw_row, self.cost_str_dict_row, self.wb_samples,
        });
    }
}

pub fn checkpointCosts(self: *Engine, io: std.Io) void {
    if (!self.costs_dirty) return;
    const now = api.runtime_ops.nowNs();
    if (self.last_cost_save_ns != 0 and now >= self.last_cost_save_ns and now - self.last_cost_save_ns < 1_000_000_000) return;
    flushCostsNow(self, io, now);
}

pub fn flushCosts(self: *Engine, io: std.Io) void {
    if (!self.costs_dirty) return;
    flushCostsNow(self, io, api.runtime_ops.nowNs());
}

pub fn flushCostsNow(self: *Engine, io: std.Io, now: u64) void {
    const path = self.snapshot_path orelse return;
    refreshWbTrailer(self, io, path);
    self.costs_dirty = false;
    self.last_cost_save_ns = now;
    if (std.c.getenv("ZHDB_EXPLAIN") != null) {
        std.debug.print("[calib] checkpoint planner costs scan_row={d:.2} str_raw={d:.2} str_dict={d:.2} -> {s}\n", .{
            self.cost_scan_row,
            self.cost_str_raw_row,
            self.cost_str_dict_row,
            path,
        });
    }
}

pub fn restoreWbCosts(self: *Engine, c: columnar.WbCosts) void {
    self.wb_write_ns_byte = std.math.clamp(c.write_ns_byte, 0.05, 50.0);
    self.wb_encode_ns_row = std.math.clamp(c.encode_ns_row, 1.0, 2000.0);
    self.wb_replay_ns_row = std.math.clamp(c.replay_ns_row, 5.0, 20000.0);
    self.compact_row_ns = std.math.clamp(c.compact_row_ns, 5.0, 5000.0);
    self.wb_samples = @intCast(@min(c.samples, 1 << 40));
    var restored_plan = false;
    if (c.scan_row_ns > 0) {
        self.cost_scan_row = std.math.clamp(c.scan_row_ns, 0.3, 12.0);
        restored_plan = true;
    }
    if (c.str_raw_ns > 0) self.cost_str_raw_row = std.math.clamp(c.str_raw_ns, 0.03, 20.0);
    if (c.str_dict_ns > 0) self.cost_str_dict_row = std.math.clamp(c.str_dict_ns, 0.03, 20.0);
    columnar.setCosts(self.cost_scan_row, self.cost_index_row, self.cost_index_probe);
    columnar.setStrCosts(self.cost_str_raw_row, self.cost_str_dict_row);
    if (restored_plan) {
        self.costs_calibrated = true;
        self.costs_restored = true;
    }
    if (std.c.getenv("ZHDB_EXPLAIN") != null) {
        std.debug.print("[writeback] restored costs (snapshot v8) write={d:.2}ns/B enc={d:.1}ns/row rep={d:.1}ns/row compact={d:.1}ns/row samples={d}\n", .{
            self.wb_write_ns_byte,
            self.wb_encode_ns_row,
            self.wb_replay_ns_row,
            self.compact_row_ns,
            self.wb_samples,
        });
        if (restored_plan) {
            std.debug.print("[calib] restored planner costs scan_row={d:.2}ns/row str_raw={d:.2} str_dict={d:.2} (from trailer)\n", .{
                self.cost_scan_row,
                self.cost_str_raw_row,
                self.cost_str_dict_row,
            });
        } else {
            std.debug.print("[calib] planner costs seeded scan_row={d:.2}ns/row str_raw={d:.2} str_dict={d:.2} (trailer predates planner fields)\n", .{
                self.cost_scan_row,
                self.cost_str_raw_row,
                self.cost_str_dict_row,
            });
        }
    }
}

pub fn loadWbCosts(self: *Engine, io: std.Io, gpa: std.mem.Allocator, path: []const u8) void {
    const mp = std.fmt.allocPrint(gpa, "{s}.meta", .{path}) catch return;
    defer gpa.free(mp);
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, mp, gpa, .limited(1 << 20)) catch return;
    defer gpa.free(bytes);
    var it = std.mem.splitScalar(u8, bytes, '\n');
    const head = it.next() orelse return;
    if (!std.mem.startsWith(u8, head, "zhdb-meta")) return;
    while (it.next()) |line| {
        var parts = std.mem.tokenizeScalar(u8, line, ' ');
        const key = parts.next() orelse continue;
        const val = parts.next() orelse continue;
        if (std.mem.eql(u8, key, "write_ns_byte")) {
            self.wb_write_ns_byte = std.fmt.parseFloat(f64, val) catch self.wb_write_ns_byte;
        } else if (std.mem.eql(u8, key, "encode_ns_row")) {
            self.wb_encode_ns_row = std.fmt.parseFloat(f64, val) catch self.wb_encode_ns_row;
        } else if (std.mem.eql(u8, key, "replay_ns_row")) {
            self.wb_replay_ns_row = std.fmt.parseFloat(f64, val) catch self.wb_replay_ns_row;
        } else if (std.mem.eql(u8, key, "samples")) {
            self.wb_samples = std.fmt.parseInt(usize, val, 10) catch self.wb_samples;
        }
    }
    self.wb_write_ns_byte = std.math.clamp(self.wb_write_ns_byte, 0.05, 50.0);
    self.wb_encode_ns_row = std.math.clamp(self.wb_encode_ns_row, 1.0, 2000.0);
    self.wb_replay_ns_row = std.math.clamp(self.wb_replay_ns_row, 5.0, 20000.0);
    if (std.c.getenv("ZHDB_EXPLAIN") != null) {
        std.debug.print("[writeback] restored costs write={d:.2}ns/B enc={d:.1}ns/row rep={d:.1}ns/row samples={d}\n", .{
            self.wb_write_ns_byte, self.wb_encode_ns_row, self.wb_replay_ns_row, self.wb_samples,
        });
    }
}

pub fn saveSnapshotFile(self: *Engine, io: std.Io, gpa: std.mem.Allocator, table: []const u8, path: []const u8) !void {
    const t0 = std.Io.Clock.now(.awake, io).nanoseconds;
    const t = self.findColumnar(table) orelse return error.TableNotFound;
    const READ_NS_PER_BYTE: f64 = 0.8;
    const WRITE_NS_PER_BYTE: f64 = self.wb_write_ns_byte;
    const ENCODE_ROW_NS: f64 = self.wb_encode_ns_row;
    const REPLAY_ROW_NS: f64 = self.wb_replay_ns_row;
    const n_dirty = self.wb_dirty.items.len;
    if (!self.wb_full and n_dirty == 0) return;
    const dpath = try std.fmt.allocPrint(gpa, "{s}.delta", .{path});
    defer gpa.free(dpath);
    var base_bytes: u64 = 0;
    {
        const bf = std.Io.Dir.cwd().openFile(io, path, .{}) catch null;
        if (bf) |f| {
            defer f.close(io);
            const st = f.stat(io) catch null;
            if (st) |stt| base_bytes = stt.size;
        }
    }
    if (!self.wb_full and n_dirty > 0) {
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(gpa);
        var old_len: usize = 0;
        if (std.Io.Dir.cwd().readFileAlloc(io, dpath, gpa, .limited(64 << 20))) |old| {
            defer gpa.free(old);
            old_len = old.len;
            try buf.appendSlice(gpa, old);
        } else |_| {}
        const a0 = std.Io.Clock.now(.awake, io).nanoseconds;
        try t.appendDelta(gpa, self.wb_dirty.items, &buf);
        const a1 = std.Io.Clock.now(.awake, io).nanoseconds;
        const new_section = buf.items.len - old_len;
        const per_row: usize = if (n_dirty > 0) @max(new_section / n_dirty, 1) else 1;
        const delta_rows: usize = if (per_row > 0) old_len / per_row + n_dirty else n_dirty;
        const delta_bytes: f64 = @floatFromInt(buf.items.len);
        const replay_ns = delta_bytes * READ_NS_PER_BYTE + @as(f64, @floatFromInt(delta_rows)) * REPLAY_ROW_NS;
        const rewrite_ns = @as(f64, @floatFromInt(base_bytes + buf.items.len)) * WRITE_NS_PER_BYTE +
            @as(f64, @floatFromInt(t.nrows)) * ENCODE_ROW_NS;
        const ratio_ok = n_dirty * 4 <= t.nrows;
        const have_base = base_bytes > 0;
        var use_delta = ratio_ok and have_base and replay_ns < rewrite_ns;
        var why: []const u8 = if (!ratio_ok) "dirty>25%" else if (!have_base) "no-base" else if (replay_ns >= rewrite_ns) "replay>rewrite" else "cost";
        if (std.c.getenv("ZHDB_DELTA_MAX")) |v| {
            const delta_max = std.fmt.parseInt(usize, std.mem.span(v), 10) catch 0;
            if (delta_max > 0 and buf.items.len > delta_max) {
                use_delta = false;
                why = "ZHDB_DELTA_MAX";
            }
        }
        if (std.c.getenv("ZHDB_EXPLAIN") != null) {
            std.debug.print("[writeback] {s}: policy dirty={d} delta_rows={d} delta_bytes={d} base_bytes={d} replay={d:.1}us rewrite={d:.1}us (write={d:.2}ns/B enc={d:.1}ns/row rep={d:.1}ns/row) -> {s} ({s})\n", .{
                table, n_dirty, delta_rows, buf.items.len, base_bytes, replay_ns / 1000.0, rewrite_ns / 1000.0, WRITE_NS_PER_BYTE, ENCODE_ROW_NS, REPLAY_ROW_NS, if (use_delta) "delta" else "full", why,
            });
        }
        if (use_delta) {
            const f = try std.Io.Dir.cwd().createFile(io, dpath, .{});
            defer f.close(io);
            const w0 = std.Io.Clock.now(.awake, io).nanoseconds;
            try f.writeStreamingAll(io, buf.items);
            const w1 = std.Io.Clock.now(.awake, io).nanoseconds;
            learnEncode(self, n_dirty, a1 - a0);
            learnWrite(self, buf.items.len, w1 - w0);
            refreshWbTrailer(self, io, path);
            self.wb_dirty.clearRetainingCapacity();
            if (std.c.getenv("ZHDB_EXPLAIN") != null) {
                const dt = @as(f64, @floatFromInt(std.Io.Clock.now(.awake, io).nanoseconds - t0)) / 1e6;
                std.debug.print("[writeback] {s}: delta rows={d} bytes={d} {d:.1} ms\n", .{ table, n_dirty, buf.items.len, dt });
            }
            return;
        }
    }
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(gpa);
    const e0 = std.Io.Clock.now(.awake, io).nanoseconds;
    try t.saveWithCosts(gpa, &buf, .{
        .write_ns_byte = self.wb_write_ns_byte,
        .encode_ns_row = self.wb_encode_ns_row,
        .replay_ns_row = self.wb_replay_ns_row,
        .compact_row_ns = self.compact_row_ns,
        .samples = self.wb_samples,
        .scan_row_ns = self.cost_scan_row,
        .str_raw_ns = self.cost_str_raw_row,
        .str_dict_ns = self.cost_str_dict_row,
    });
    const e1 = std.Io.Clock.now(.awake, io).nanoseconds;
    const f = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer f.close(io);
    const w0 = std.Io.Clock.now(.awake, io).nanoseconds;
    try f.writeStreamingAll(io, buf.items);
    const w1 = std.Io.Clock.now(.awake, io).nanoseconds;
    learnEncode(self, t.nrows, e1 - e0);
    learnWrite(self, buf.items.len, w1 - w0);
    refreshWbTrailer(self, io, path);
    self.wb_dirty.clearRetainingCapacity();
    self.wb_full = false;
    std.Io.Dir.cwd().deleteFile(io, dpath) catch {};
    if (std.c.getenv("ZHDB_EXPLAIN") != null) {
        const dt = @as(f64, @floatFromInt(std.Io.Clock.now(.awake, io).nanoseconds - t0)) / 1e6;
        std.debug.print("[writeback] {s}: full rows={d} bytes={d} {d:.1} ms\n", .{ table, t.nrows, buf.items.len, dt });
    }
}

pub fn compactIfDense(self: *Engine, name: []const u8, dead_hint: usize) usize {
    const t = self.find(name) orelse return 0;
    const rows = t.rows.items.len;
    const dead = @max(t.dead_rows, dead_hint);
    if (rows < 64 or dead == 0) return 0;
    api.runtime_ops.calibrateCostsFor(self, self.findColumnar(name));
    var q: f64 = 20;
    const observed: f64 = @floatFromInt(api.runtime_ops.scansOf(self, name));
    if (observed > q) q = observed;
    if (std.c.getenv("ZHDB_COMPACT_Q")) |v| q = std.fmt.parseFloat(f64, std.mem.span(v)) catch q;
    const n: f64 = @floatFromInt(rows);
    const d: f64 = @floatFromInt(dead);
    const rewrite_cost = n * api.COST_COMPACT_ROW_NS;
    const scan_penalty = d * self.cost_scan_row * api.COST_TOMB_FACTOR;
    const should = scan_penalty * q > rewrite_cost;
    if (std.c.getenv("ZHDB_EXPLAIN") != null) {
        std.debug.print("[vacuum] {s}: dead={d}/{d} ({d:.1}%) penalty/scan={d:.2} ms expected={d:.0} ms rewrite={d:.1} ms q={d:.0} (observed={d}) -> {s}\n", .{
            name,
            dead,
            rows,
            d / n * 100.0,
            scan_penalty / 1e6,
            scan_penalty * q / 1e6,
            rewrite_cost / 1e6,
            q,
            api.runtime_ops.scansOf(self, name),
            if (should) "compact" else "keep",
        });
    }
    if (!should) return 0;
    const before = rows;
    compactTable(self, name);
    const after = (self.find(name) orelse return 0).rows.items.len;
    return before - after;
}

pub fn deadBlocks(self: *Engine, t: *api.Table) DeadBlocks {
    var rows: usize = 0;
    var full: usize = 0;
    var partial: usize = 0;
    const nb = (t.rows.items.len + api.seg_rows - 1) / api.seg_rows;
    var b: usize = 0;
    while (b < nb) : (b += 1) {
        const r0 = b * api.seg_rows;
        const r1 = @min(r0 + api.seg_rows, t.rows.items.len);
        var dead: usize = 0;
        var ri = r0;
        while (ri < r1) : (ri += 1) {
            const xm: u64 = if (ri < t.xmax.items.len) t.xmax.items[ri] else 0;
            const d = api.core_ops.isRowDeleted(t, ri) or (xm != 0 and !api.runtime_ops.isInFlight(self, xm));
            if (d) dead += 1;
        }
        rows += dead;
        const seg_len = r1 - r0;
        if (dead == seg_len and seg_len > 0) full += 1;
        if (seg_len > 0 and dead >= (seg_len + 3) / 4 and dead < seg_len) partial += 1;
    }
    return .{ .rows = rows, .full = full, .partial = partial };
}

pub fn compactionWorthIt(self: *Engine, name: []const u8, db: DeadBlocks) bool {
    _ = db;
    const t = self.find(name) orelse return false;
    const rows = t.rows.items.len;
    if (rows < 64) return false;
    api.runtime_ops.calibrateCostsFor(self, self.findColumnar(name));
    var q: f64 = 20;
    const observed: f64 = @floatFromInt(api.runtime_ops.scansOf(self, name));
    if (observed > q) q = observed;
    if (std.c.getenv("ZHDB_COMPACT_Q")) |v| q = std.fmt.parseFloat(f64, std.mem.span(v)) catch q;
    const nb = (rows + api.seg_rows - 1) / api.seg_rows;
    var should = false;
    var b: usize = 0;
    while (b < nb) : (b += 1) {
        const r0 = b * api.seg_rows;
        const r1 = @min(r0 + api.seg_rows, rows);
        var dead: usize = 0;
        var ri = r0;
        while (ri < r1) : (ri += 1) {
            const xm: u64 = if (ri < t.xmax.items.len) t.xmax.items[ri] else 0;
            if (api.core_ops.isRowDeleted(t, ri) or (xm != 0 and !api.runtime_ops.isInFlight(self, xm))) dead += 1;
        }
        if (dead == 0) continue;
        const blen: f64 = @floatFromInt(r1 - r0);
        const d: f64 = @floatFromInt(dead);
        const rewrite_b = blen * self.compact_row_ns;
        const scan_b = d * self.cost_scan_row * api.COST_TOMB_FACTOR * q;
        const space_b = (d / blen) * rewrite_b;
        const block_pays = dead >= (r1 - r0) or scan_b + space_b > rewrite_b;
        if (block_pays) should = true;
        if (std.c.getenv("ZHDB_EXPLAIN") != null and block_pays) {
            std.debug.print("[gc] {s}: block {d} dead={d}/{d} ({d:.0}%) q={d:.0} rewrite={d:.2}ms scan={d:.2}ms space={d:.2}ms -> compact\n", .{
                name,
                b,
                dead,
                r1 - r0,
                d / blen * 100.0,
                q,
                rewrite_b / 1e6,
                scan_b / 1e6,
                space_b / 1e6,
            });
        }
    }
    if (!should and std.c.getenv("ZHDB_EXPLAIN") != null) {
        var total_dead: usize = 0;
        for (0..rows) |ri| {
            const xm: u64 = if (ri < t.xmax.items.len) t.xmax.items[ri] else 0;
            if (api.core_ops.isRowDeleted(t, ri) or (xm != 0 and !api.runtime_ops.isInFlight(self, xm))) total_dead += 1;
        }
        std.debug.print("[gc] {s}: dead={d}/{d} q={d:.0} -> keep (no block pays off)\n", .{ name, total_dead, rows, q });
    }
    return should;
}

pub fn markVacuumSize(self: *Engine, n: []const u8) void {
    const t = self.find(n) orelse return;
    if (t.rows.items.len > 0) return;
    var tb: [256]u8 = undefined;
    const tl = std.ascii.lowerString(tb[0..@min(n.len, tb.len)], n[0..@min(n.len, tb.len)]);
    if (self.relopts.get(tl)) |st| {
        for (st.opts) |o| if (std.ascii.eqlIgnoreCase(o.name, "vacuum_truncate") and std.ascii.eqlIgnoreCase(o.value, "false")) return;
    }
    const k = self.gpa.dupe(u8, tl) catch return;
    self.zero_size.put(k, {}) catch {};
}

pub fn execVacuum(self: *Engine, name: ?[]const u8) api.EngineError!api.Result {
    if (name) |n| {
        api.ddl_ops.execMaintenance(self, n, 1);
        api.ddl_ops.ensureRowsMaterialized(self, n);
        const db = if (self.find(n)) |tt| deadBlocks(self, tt) else DeadBlocks{};
        var st = reclaimSegments(self, n);
        const dropped = truncateDeadTail(self, n);
        var block_compact = false;
        const compacted = if (db.full > 0) blk: {
            block_compact = true;
            compactTable(self, n);
            break :blk 1;
        } else compactIfDense(self, n, db.rows);
        if (compacted > 0 and std.c.getenv("ZHDB_EXPLAIN") != null) {
            std.debug.print("[vacuum] {s}: {s} ({d} rows)\n", .{
                n, if (block_compact) "block compaction" else "compacted interior", compacted,
            });
        }
        st.blocks_dropped = (dropped + api.seg_rows - 1) / api.seg_rows;
        if (dropped > 0) st.rows += dropped;
        if (std.c.getenv("ZHDB_EXPLAIN") != null) std.debug.print("[vacuum] {s}: segments={d} rows={d} tail_rows={d} blocks_dropped={d}\n", .{ n, st.segments, st.rows - dropped, dropped, st.blocks_dropped });
        markVacuumSize(self, n);
        return .{ .affected = 0 };
    }
    var it = self.tables.iterator();
    while (it.next()) |e| {
        const nm = e.value_ptr.*.name;
        if (std.mem.startsWith(u8, nm, "pg_")) continue;
        api.ddl_ops.ensureRowsMaterialized(self, nm);
        const db = if (self.find(nm)) |tt| deadBlocks(self, tt) else DeadBlocks{};
        const st = reclaimSegments(self, nm);
        const dropped = truncateDeadTail(self, nm);
        markVacuumSize(self, nm);
        var block_compact = false;
        const comp = if (db.full > 0) blk: {
            block_compact = true;
            compactTable(self, nm);
            break :blk 1;
        } else compactIfDense(self, nm, db.rows);
        if (comp > 0 and std.c.getenv("ZHDB_EXPLAIN") != null) {
            std.debug.print("[vacuum] {s}: {s} ({d} rows)\n", .{
                nm,
                if (block_compact) "block compaction" else "compacted interior",
                comp,
            });
        }
        if (st.rows + dropped > 0 and std.c.getenv("ZHDB_EXPLAIN") != null) std.debug.print("[vacuum] {s}: segments={d} rows={d} tail_rows={d}\n", .{ nm, st.segments, st.rows, dropped });
    }
    return .{ .affected = 0 };
}

/// CHECK constraints recorded at DDL time (raw expression text) are evaluated
/// against the new row here; checkNotNull is called from every INSERT/UPDATE
/// path, so attaching it there gives uniform enforcement.
pub fn enforceChecks(self: *Engine, t: *api.Table, row: []const api.Value) api.EngineError!void {
    // Foreign keys are independent of CHECK constraints: evaluate them before
    // the "no checks" fast return.
    try enforceForeignKeys(self, t, row);
    if (self.checks.count() == 0) return;
    var it = self.checks.iterator();
    while (it.next()) |e| {
        const cd = e.value_ptr.*;
        if (!std.ascii.eqlIgnoreCase(cd.table, t.name)) continue;
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var parser = sql.Parser.init(a, cd.text) catch continue;
        const ex = parser.parseExpr() catch continue;
        const v = self.eval(a, ex, @constCast(row), t.cols, null) catch continue;
        const ok = switch (v) {
            .null => true,
            .boolean => |b| b,
            .int => |i| i != 0,
            else => true,
        };
        if (!ok) {
            api.setDiag("new row for relation \"{s}\" violates check constraint \"{s}\"", .{ t.name, e.key_ptr.* });
            return error.RawDdlError;
        }
    }
}

fn fkBase(n: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, n, '.')) |d| n[d + 1 ..] else n;
}

pub fn enforceForeignKeys(self: *Engine, t: *api.Table, row: []const api.Value) api.EngineError!void {
    if (self.fks.items.len == 0) return;
    for (self.fks.items) |fk| {
        if (!std.ascii.eqlIgnoreCase(fkBase(fk.child), fkBase(t.name))) continue;
        const cci = api.core_ops.findCol(t, fk.child_col) orelse continue;
        if (cci >= row.len or row[cci] == .null) continue;
        const pname = if (self.find(fk.parent) != null) fk.parent else fkBase(fk.parent);
        const pt = self.find(pname) orelse continue;
        const pci = api.core_ops.findCol(pt, fk.parent_col) orelse continue;
        var found = false;
        for (pt.rows.items, 0..) |prow, pri| {
            if (api.core_ops.isRowDeleted(pt, pri)) continue;
            if (pci < prow.len and std.meta.eql(prow[pci], row[cci])) {
                found = true;
                break;
            }
        }
        if (!found) {
            if (self.findColumnar(pname)) |ct| {
                if (pci < ct.cols.len) {
                    const pi: usize = @intCast(pci);
                    var ri: usize = 0;
                    while (ri < ct.nrows) : (ri += 1) {
                        if (ct.isNull(pi, ri)) continue;
                        const pv: api.Value = switch (ct.data[pi]) {
                            .ints, .ints8, .ints16, .ints32 => .{ .int = ct.data[pi].intAt(ri) },
                            .floats => |a| .{ .float = a[ri] },
                            .strs => |sd| .{ .text = sd.at(ri) },
                        };
                        if (std.meta.eql(pv, row[cci])) {
                            found = true;
                            break;
                        }
                    }
                }
            }
        }
        if (!found) {
            api.setDiag("insert or update on table \"{s}\" violates foreign key constraint \"{s}_{s}_fkey\"\nDETAIL:  Key is not present in table \"{s}\"", .{ t.name, t.name, fk.child_col, fk.parent });
            return error.RawDdlError;
        }
    }
}
