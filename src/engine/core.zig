const std = @import("std");
const engine_mod = @import("../engine.zig");
const sql = @import("../sql.zig");
const Value = engine_mod.Value;
const Column = engine_mod.Column;
const Table = engine_mod.Table;
const ColType = engine_mod.ColType;
const EngineError = engine_mod.EngineError;
const isAggName = engine_mod.isAggName;
const setDiag = engine_mod.setDiag;

pub fn findCol(t: *Table, name: []const u8) ?usize {
    return findColSlice(t.cols, name);
}

pub fn findColSlice(cols: []Column, name: []const u8) ?usize {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.');
    for (cols, 0..) |c, i| {
        if (dot) |d| {
            const q = name[0..d];
            const base = name[d + 1 ..];
            if ((c.source.len > 0 and std.ascii.eqlIgnoreCase(c.source, q)) or
                (c.table_name.len > 0 and std.ascii.eqlIgnoreCase(c.table_name, q)))
            {
                if (std.ascii.eqlIgnoreCase(c.name, base)) return i;
            }
            continue;
        }
        if (columnMatches(c.name, name)) return i;
    }
    if (dot) |d| {
        const base = name[d + 1 ..];
        var found: ?usize = null;
        for (cols, 0..) |c, i| {
            if (std.ascii.eqlIgnoreCase(c.name, base)) {
                if (found != null) return null;
                found = i;
            }
        }
        return found;
    }
    return null;
}

pub fn columnMatches(col: []const u8, ref: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(col, ref)) return true;
    if (std.mem.lastIndexOfScalar(u8, ref, '.')) |dot| {
        return std.ascii.eqlIgnoreCase(col, ref[dot + 1 ..]);
    }
    return false;
}

pub fn baseColName(n: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, n, '.')) |d| n[d + 1 ..] else n;
}

pub fn colName(e: *sql.Expr) ?[]const u8 {
    return switch (e.*) {
        .column => |n| n,
        .column_idx => |c| c.name,
        else => null,
    };
}

pub fn keyHash(v: Value) u64 {
    return switch (v) {
        .int => |i| std.hash.Wyhash.hash(0, std.mem.asBytes(&i)),
        .uint => |i| std.hash.Wyhash.hash(6, std.mem.asBytes(&i)),
        .float => |f| std.hash.Wyhash.hash(1, std.mem.asBytes(&f)),
        .text => |t| std.hash.Wyhash.hash(2, t),
        .boolean => |b| if (b) 3 else 4,
        .null => 5,
    };
}

pub fn appendKey(alloc: std.mem.Allocator, key: *std.ArrayList(u8), v: Value) !void {
    switch (v) {
        .null => try key.appendSlice(alloc, "N"),
        .int => |i| {
            var buf: [8]u8 = undefined;
            std.mem.writeInt(i64, &buf, i, .little);
            try key.append(alloc, 'I');
            try key.appendSlice(alloc, &buf);
        },
        .uint => |i| {
            var buf: [8]u8 = undefined;
            std.mem.writeInt(u64, &buf, i, .little);
            try key.append(alloc, 'U');
            try key.appendSlice(alloc, &buf);
        },
        .float => |f| {
            var buf: [8]u8 = undefined;
            std.mem.writeInt(u64, &buf, @bitCast(f), .little);
            try key.append(alloc, 'F');
            try key.appendSlice(alloc, &buf);
        },
        .boolean => |b| try key.appendSlice(alloc, if (b) "T" else "B"),
        .text => |s| {
            try key.append(alloc, 'S');
            try key.appendSlice(alloc, s);
        },
    }
    try key.append(alloc, 0x1f);
}

pub fn keyCol(t: *Table, e: *sql.Expr) ?usize {
    return switch (e.*) {
        .column => |n| blk: {
            for (t.cols, 0..) |c, i| {
                if (columnMatches(c.name, n)) break :blk i;
            }
            break :blk null;
        },
        .column_idx => |c| c.idx,
        else => null,
    };
}

pub fn typeName(ty: ColType) []const u8 {
    return switch (ty) {
        .int => "int",
        .boolean => "boolean",
        .float => "double",
        .text, .date, .timestamp => "text",
    };
}

pub fn tableIsNull(t: *const Table, ci: usize, ri: usize) bool {
    if (t.nulls.len <= ci) return false;
    const bits = t.nulls[ci] orelse return false;
    if (ri / 8 >= bits.len) return false;
    return (bits[ri / 8] >> @intCast(ri % 8)) & 1 == 0;
}

pub fn tableSetNull(a: std.mem.Allocator, t: *Table, ci: usize, ri: usize, is_null: bool) !void {
    if (t.nulls.len <= ci) return;
    if (t.nulls[ci] == null) {
        if (!is_null) return;
        const bits = try a.alloc(u8, @max((t.rows.items.len + 7) / 8, ri / 8 + 1));
        @memset(bits, 0xff);
        t.nulls[ci] = bits;
    } else if (is_null and ri / 8 >= t.nulls[ci].?.len) {
        const old = t.nulls[ci].?;
        const nw = ri / 8 + 1;
        const grown = try a.alloc(u8, nw);
        @memset(grown, 0xff);
        @memcpy(grown[0..old.len], old);
        a.free(old);
        t.nulls[ci] = grown;
    }
    const bits = t.nulls[ci].?;
    if (is_null) {
        bits[ri / 8] &= ~(@as(u8, 1) << @intCast(ri % 8));
    } else {
        bits[ri / 8] |= @as(u8, 1) << @intCast(ri % 8);
    }
}

pub fn storedSentinel(ty: ColType) Value {
    return switch (ty) {
        .float => .{ .float = 0 },
        .text, .date, .timestamp => .{ .text = "" },
        else => .{ .int = 0 },
    };
}

pub fn materializeRow(alloc: std.mem.Allocator, t: *const Table, ri: usize) ![]Value {
    const row = try alloc.alloc(Value, t.cols.len);
    const src = t.rows.items[ri];
    const ncopy = @min(src.len, t.cols.len);
    @memcpy(row[0..ncopy], src[0..ncopy]);
    var ci: usize = ncopy;
    while (ci < t.cols.len) : (ci += 1) row[ci] = .null;
    ci = 0;
    while (ci < t.cols.len) : (ci += 1) {
        if (tableIsNull(t, ci, ri)) {
            row[ci] = .null;
            continue;
        }
        if (t.cols[ci].is_numeric and row[ci] == .float) {
            const f = row[ci].float;
            if (f == @trunc(f) and @abs(f) < 9.0e18) row[ci] = .{ .int = @intFromFloat(f) };
        }
    }
    return row;
}

pub fn ctIdOf(t: *const Table, ri: usize) u32 {
    if (ri < t.ctid.items.len) return t.ctid.items[ri];
    return @intCast(ri);
}

/// Builds one output row for a join. The per-column null bitmap is the source of
/// truth for NULLs, so raw row cells (typed sentinels such as "" or 0) must be
/// converted to `.null` here; copying rows verbatim silently turns NULL into an
/// empty string / zero after a join. Either side may be null for outer rows.
pub fn joinRow(gpa: std.mem.Allocator, lt: *Table, lri: ?usize, rt: *Table, rri: ?usize) ![]Value {
    const row = try gpa.alloc(Value, lt.cols.len + rt.cols.len);
    var ci: usize = 0;
    while (ci < lt.cols.len) : (ci += 1) {
        row[ci] = if (lri) |ri| cellValueFromRow(lt, ci, ri) else .null;
    }
    while (ci < row.len) : (ci += 1) {
        row[ci] = if (rri) |ri| cellValueFromRow(rt, ci - lt.cols.len, ri) else .null;
    }
    return row;
}

/// Mirrors `.null` cells back into a table's null bitmap after rows were built
/// from another source (join temp tables), matching dml's insert bookkeeping.
pub fn syncNullsFromRows(gpa: std.mem.Allocator, t: *Table) void {
    for (t.rows.items, 0..) |row, ri| {
        for (row, 0..) |v, ci| {
            if (v == .null) tableSetNull(gpa, t, ci, ri, true) catch {};
        }
    }
}

pub fn ensureVersionArrays(gpa: std.mem.Allocator, t: *Table) !void {
    const n = t.rows.items.len;
    if (t.ctid.items.len < n) {
        const old = t.ctid.items.len;
        try t.ctid.resize(gpa, n);
        var i = old;
        while (i < n) : (i += 1) t.ctid.items[i] = @intCast(i);
    }
    if (t.xmin.items.len < n) {
        const old = t.xmin.items.len;
        try t.xmin.resize(gpa, n);
        @memset(t.xmin.items[old..], 0);
    }
    if (t.xmax.items.len < n) {
        const old = t.xmax.items.len;
        try t.xmax.resize(gpa, n);
        @memset(t.xmax.items[old..], 0);
    }
    if (t.cmin.items.len < n) {
        const old = t.cmin.items.len;
        try t.cmin.resize(gpa, n);
        @memset(t.cmin.items[old..], 0);
    }
    if (t.ctid_num.items.len < n) {
        const old = t.ctid_num.items.len;
        try t.ctid_num.resize(gpa, n);
        var i = old;
        while (i < n) : (i += 1) {
            t.ctid_num.items[i] = t.next_ctid_num;
            t.next_ctid_num +%= 1;
        }
    }
}

pub fn appendStoredRow(gpa: std.mem.Allocator, t: *Table, vals: []const Value) !usize {
    const row = try gpa.alloc(Value, t.cols.len);
    errdefer gpa.free(row);
    var ci: usize = 0;
    while (ci < t.cols.len) : (ci += 1) {
        const v: Value = if (ci < vals.len) vals[ci] else defaultValue(t.cols[ci].ty);
        row[ci] = if (v == .null) storedSentinel(t.cols[ci].ty) else v;
    }
    const ri = t.rows.items.len;
    if (t.xmin.items.len < ri) {
        const old = t.xmin.items.len;
        try t.xmin.resize(gpa, ri);
        @memset(t.xmin.items[old..], 0);
    }
    if (t.xmax.items.len < ri) {
        const old = t.xmax.items.len;
        try t.xmax.resize(gpa, ri);
        @memset(t.xmax.items[old..], 0);
    }
    try t.rows.append(gpa, row);
    try t.xmin.append(gpa, 0);
    try t.xmax.append(gpa, 0);
    try t.cmin.append(gpa, 0);
    try t.ctid_num.append(gpa, 0);
    ci = 0;
    while (ci < t.cols.len) : (ci += 1) {
        if (ci < vals.len and vals[ci] == .null) {
            if (std.c.getenv("ZHDB_DBG_NULL") != null) std.debug.print("[null] {s} col={d} ri={d}\n", .{ t.name, ci, ri });
            try tableSetNull(gpa, t, ci, ri, true);
        }
    }
    return ri;
}

pub fn cellValueFromRow(t: *Table, ci: usize, ri: usize) Value {
    if (tableIsNull(t, ci, ri)) return .null;
    if (ri < t.rows.items.len) {
        const row = t.rows.items[ri];
        if (ci >= row.len) return .null;
        const v = row[ci];
        if (v == .null) return .null;
        return v;
    }
    return .null;
}

pub fn isRowDeleted(t: *const Table, ri: usize) bool {
    return ri < t.deleted.items.len and t.deleted.items[ri] != 0;
}

pub fn exprName(e: *sql.Expr) []const u8 {
    if (e.* == .call and std.ascii.eqlIgnoreCase(e.call.name, "__alias") and e.call.args.len == 2 and e.call.args[1].* == .string)
        return e.call.args[1].string;
    return switch (e.*) {
        .column => |c| blk: {
            if (std.mem.lastIndexOfScalar(u8, c, '.')) |d| break :blk c[d + 1 ..];
            break :blk c;
        },
        .column_idx => |c| blk: {
            if (std.mem.lastIndexOfScalar(u8, c.name, '.')) |d| break :blk c.name[d + 1 ..];
            break :blk c.name;
        },
        .call => |c| blk: {
            if (std.mem.startsWith(u8, c.name, "__")) break :blk "?column?";
            if (std.mem.lastIndexOfScalar(u8, c.name, '.')) |d| break :blk c.name[d + 1 ..];
            break :blk c.name;
        },
        .case_expr => "case",
        .cast => |c| blk: {
            switch (c.operand.*) {
                .column => |n| {
                    if (std.mem.lastIndexOfScalar(u8, n, '.')) |d| break :blk n[d + 1 ..];
                    break :blk n;
                },
                .column_idx => |ci| {
                    if (std.mem.lastIndexOfScalar(u8, ci.name, '.')) |d| break :blk ci.name[d + 1 ..];
                    break :blk ci.name;
                },
                .call => |cc| break :blk cc.name,
                else => {},
            }
            var t = c.type_name;
            if (t.len > 0 and t[0] == '"') {
                t = t[1..];
                if (std.mem.indexOfScalar(u8, t, '"')) |q| t = t[0..q];
            }
            if (std.mem.indexOfScalar(u8, t, ' ')) |sp| t = t[0..sp];
            if (std.ascii.eqlIgnoreCase(t, "boolean")) break :blk "bool";
            break :blk t;
        },
        else => "?column?",
    };
}

pub fn anyAggregate(items: []sql.SelectItem) bool {
    for (items) |it| {
        if (exprHasAgg(it.expr)) return true;
    }
    return false;
}

pub fn exprHasAgg(e: *sql.Expr) bool {
    return switch (e.*) {
        .call => |c| blk: {
            if (isAggName(c.name)) break :blk true;
            for (c.args) |a| if (exprHasAgg(a)) break :blk true;
            break :blk false;
        },
        .binary => |b| exprHasAgg(b.lhs) or exprHasAgg(b.rhs),
        .negate => |x| exprHasAgg(x),
        .not => |x| exprHasAgg(x),
        .is_null => |x| exprHasAgg(x.operand),
        .like => |x| exprHasAgg(x.operand) or exprHasAgg(x.pattern),
        .in_list => |x| exprHasAgg(x.operand),
        .between => |x| exprHasAgg(x.operand),
        .cast => |x| exprHasAgg(x.operand),
        .case_expr => |c| blk: {
            for (c.whens) |w| {
                if (exprHasAgg(w.cond) or exprHasAgg(w.then)) break :blk true;
            }
            if (c.else_expr) |el| break :blk exprHasAgg(el);
            break :blk false;
        },
        else => false,
    };
}

pub fn isAggCall(name: []const u8) bool {
    const aggs = [_][]const u8{ "sum", "count", "avg", "min", "max", "bool_and", "bool_or", "every", "string_agg", "array_agg", "json_agg", "jsonb_agg", "stddev", "stddev_pop", "stddev_samp", "variance", "var_pop", "var_samp" };
    for (aggs) |a| if (std.ascii.eqlIgnoreCase(name, a)) return true;
    return false;
}

pub fn referencesQualifier(e: *sql.Expr, table: []const u8, alias: []const u8) bool {
    switch (e.*) {
        .column => |n| {
            if (std.mem.lastIndexOfScalar(u8, n, '.')) |d| {
                const q = n[0..d];
                if (std.ascii.eqlIgnoreCase(q, table) and !std.ascii.eqlIgnoreCase(q, alias)) return true;
            }
            return false;
        },
        .column_idx => |c| {
            if (std.mem.lastIndexOfScalar(u8, c.name, '.')) |d| {
                const q = c.name[0..d];
                if (std.ascii.eqlIgnoreCase(q, table) and !std.ascii.eqlIgnoreCase(q, alias)) return true;
            }
            return false;
        },
        .call => |c| {
            for (c.args) |a| if (referencesQualifier(a, table, alias)) return true;
            return false;
        },
        .binary => |b| return referencesQualifier(b.lhs, table, alias) or referencesQualifier(b.rhs, table, alias),
        .negate, .not, .bitnot => |x| return referencesQualifier(x, table, alias),
        .subscript => |x| return referencesQualifier(x.operand, table, alias) or referencesQualifier(x.index, table, alias),
        .is_null => |x| return referencesQualifier(x.operand, table, alias),
        .cast => |x| return referencesQualifier(x.operand, table, alias),
        .in_list => |x| {
            if (referencesQualifier(x.operand, table, alias)) return true;
            for (x.items) |it| if (referencesQualifier(it, table, alias)) return true;
            return false;
        },
        .between => |x| return referencesQualifier(x.operand, table, alias) or referencesQualifier(x.low, table, alias) or referencesQualifier(x.high, table, alias),
        .like => |x| return referencesQualifier(x.operand, table, alias) or referencesQualifier(x.pattern, table, alias),
        .case_expr => |x| {
            for (x.whens) |w| if (referencesQualifier(w.cond, table, alias) or referencesQualifier(w.then, table, alias)) return true;
            if (x.else_expr) |el| return referencesQualifier(el, table, alias);
            return false;
        },
        else => return false,
    }
}

pub fn rejectBareColumns(e: *sql.Expr, cols: []Column) EngineError!void {
    switch (e.*) {
        .column => |n| {
            const i = findColSlice(cols, n);
            const src = if (i) |idx| cols[idx].source else "";
            const base = if (std.mem.lastIndexOfScalar(u8, n, '.')) |d| n[d + 1 ..] else n;
            if (src.len > 0) setDiag("column \"{s}.{s}\" must appear in the GROUP BY clause or be used in an aggregate function", .{ src, base }) else setDiag("column \"{s}\" must appear in the GROUP BY clause or be used in an aggregate function", .{base});
            return error.UngroupedColumn;
        },
        .column_idx => |c| {
            const i = if (c.idx < cols.len) @as(?usize, c.idx) else null;
            const src = if (i) |idx| cols[idx].source else "";
            const base = if (std.mem.lastIndexOfScalar(u8, c.name, '.')) |d| c.name[d + 1 ..] else c.name;
            if (src.len > 0) setDiag("column \"{s}.{s}\" must appear in the GROUP BY clause or be used in an aggregate function", .{ src, base }) else setDiag("column \"{s}\" must appear in the GROUP BY clause or be used in an aggregate function", .{base});
            return error.UngroupedColumn;
        },
        .call => |c| {
            if (isAggName(c.name)) return;
            for (c.args) |a| try rejectBareColumns(a, cols);
        },
        .binary => |b| {
            try rejectBareColumns(b.lhs, cols);
            try rejectBareColumns(b.rhs, cols);
        },
        .negate, .not, .bitnot => |x| try rejectBareColumns(x, cols),
        .subscript => |x| {
            try rejectBareColumns(x.operand, cols);
            try rejectBareColumns(x.index, cols);
        },
        .is_null => |x| try rejectBareColumns(x.operand, cols),
        .cast => |x| try rejectBareColumns(x.operand, cols),
        .in_list => |x| {
            try rejectBareColumns(x.operand, cols);
            for (x.items) |it| try rejectBareColumns(it, cols);
        },
        .between => |x| {
            try rejectBareColumns(x.operand, cols);
            try rejectBareColumns(x.low, cols);
            try rejectBareColumns(x.high, cols);
        },
        .like => |x| {
            try rejectBareColumns(x.operand, cols);
            try rejectBareColumns(x.pattern, cols);
        },
        .case_expr => |x| {
            for (x.whens) |w| {
                try rejectBareColumns(w.cond, cols);
                try rejectBareColumns(w.then, cols);
            }
            if (x.else_expr) |el| try rejectBareColumns(el, cols);
        },
        else => {},
    }
}

pub fn defaultValue(ty: ColType) Value {
    return switch (ty) {
        .int => .{ .int = 0 },
        .float => .{ .float = 0 },
        .text, .date, .timestamp => .{ .text = "" },
        .boolean => .{ .boolean = false },
    };
}
const parseDec = engine_mod.parseDec;
const decText = engine_mod.decText;
const canonNumericText = engine_mod.canonNumericText;
const numericAddSub = engine_mod.numericAddSub;
const numericMulInt = engine_mod.numericMulInt;
const numericToInt = engine_mod.numericToInt;
const parseMacaddr = engine_mod.parseMacaddr;
const formatMacaddr = engine_mod.formatMacaddr;
const parseMacaddr8 = engine_mod.parseMacaddr8;
const formatMacaddr8 = engine_mod.formatMacaddr8;
const parseUuid = engine_mod.parseUuid;
const formatUuid = engine_mod.formatUuid;
const parseTimestampLoose = engine_mod.parseTimestampLoose;
const formatTimestamp = engine_mod.formatTimestamp;
const parseTimeRaw = engine_mod.parseTimeRaw;
const formatTime = engine_mod.formatTime;
const parseTimetzText = engine_mod.parseTimetzText;
const formatTimetz = engine_mod.formatTimetz;
const regexMatch = engine_mod.regexMatch;
const likeMatch = engine_mod.likeMatch;
const likeMatchCi = engine_mod.likeMatchCi;
const inputErrorInfo = engine_mod.inputErrorInfo;
const castJsonpath = engine_mod.castJsonpath;
const parsePgArray = engine_mod.parsePgArray;
const formatGeomNum = engine_mod.formatGeomNum;
const parsePoint = engine_mod.parsePoint;
const formatPoint = engine_mod.formatPoint;
const parseBox = engine_mod.parseBox;
const parseLseg = engine_mod.parseLseg;
const parsePath = engine_mod.parsePath;
const parseLine = engine_mod.parseLine;
const parseCircle = engine_mod.parseCircle;
const formatLseg = engine_mod.formatLseg;
const formatLine = engine_mod.formatLine;
const formatCircle = engine_mod.formatCircle;
const parseXidText = engine_mod.parseXidText;
const formatMoney = engine_mod.formatMoney;
const moneyCents = engine_mod.moneyCents;
const text_mod = @import("text");
const geometry = @import("geometry");
const hex_mod = @import("hex");
const parsePgLsn = engine_mod.parsePgLsn;
const canonSnapshot = engine_mod.canonSnapshot;
const fpeq = geometry.fpeq;
const fpgt = geometry.fpgt;
const fplt = geometry.fplt;
const formatPgLsn = engine_mod.formatPgLsn;
const parseMoney = engine_mod.parseMoney;
const parseIntervalSecs = engine_mod.parseIntervalSecs;
const findFloatOverflow = engine_mod.findFloatOverflow;
const isNumericTypeName = engine_mod.isNumericTypeName;
const parseOidText = engine_mod.parseOidText;
const mapCaseStr = engine_mod.mapCaseStr;
const isMoneyText = engine_mod.isMoneyText;
const parseTypedInt = engine_mod.parseTypedInt;
const moneyToNumeric = engine_mod.moneyToNumeric;
const numericValueText = engine_mod.numericValueText;
const intTypeBits = engine_mod.intTypeBits;
const parseTidText = engine_mod.parseTidText;
const isTimetzTypeName = engine_mod.isTimetzTypeName;
const timeTypeScale = engine_mod.timeTypeScale;
const isTimeTypeName = engine_mod.isTimeTypeName;
const castNameArray = engine_mod.castNameArray;
const mac6From8 = engine_mod.mac6From8;
const parseBoolInput = engine_mod.parseBoolInput;
const mapType = engine_mod.mapType;
const formatTid = engine_mod.formatTid;
const boxContains = geometry.boxContains;
const pathContainsPoint = geometry.pathContainsPoint;
const jsonValidate = engine_mod.jsonValidate;

pub fn coerce(t: *Table, idx: usize, v: Value) EngineError!Value {
    if (v == .null) return .null;
    if (std.ascii.eqlIgnoreCase(t.cols[idx].type_name, "xid") or std.ascii.eqlIgnoreCase(t.cols[idx].type_name, "xid8")) {
        const bits: u8 = if (std.ascii.eqlIgnoreCase(t.cols[idx].type_name, "xid")) 32 else 64;
        if (v == .uint) return if (bits == 32) .{ .uint = v.uint & 0xFFFFFFFF } else v;
        const txt = switch (v) {
            .text => |x| x,
            else => try formatValue(t.arena.allocator(), v),
        };
        return switch (parseXidText(txt, bits)) {
            .value => |x| .{ .uint = x },
            .invalid => {
                setDiag("invalid input syntax for type {s}: \"{s}\"", .{ if (bits == 32) "xid" else "xid8", txt });
                return error.RawDdlError;
            },
            .out_of_range => {
                setDiag("value \"{s}\" is out of range for type {s}", .{ txt, if (bits == 32) "xid" else "xid8" });
                return error.RawDdlError;
            },
        };
    }
    if (std.ascii.eqlIgnoreCase(t.cols[idx].type_name, "polygon") and v == .text) {
        const s0 = std.mem.trim(u8, v.text, " \t\r\n");
        const wrapped = s0.len > 2 and s0[0] == '(' and s0[s0.len - 1] == ')' and s0[1] == '(';
        if (!wrapped) return .{ .text = try std.fmt.allocPrint(t.arena.allocator(), "({s})", .{s0}) };
        return .{ .text = v.text };
    }
    if (t.cols[idx].is_numeric and v == .float) {
        const f = v.float;
        if (f == @trunc(f) and @abs(f) < 9.0e18) return .{ .int = @intFromFloat(f) };
    }
    if (t.cols[idx].is_pg_lsn) {
        const raw = switch (v) {
            .text => |x| x,
            else => try formatValue(t.arena.allocator(), v),
        };
        const parsed = parsePgLsn(raw) orelse {
            setDiag("invalid input syntax for type pg_lsn: \"{s}\"", .{raw});
            return error.InvalidPgLsn;
        };
        return .{ .text = try formatPgLsn(t.arena.allocator(), parsed) };
    }
    if (t.cols[idx].is_uuid) {
        const raw = switch (v) {
            .text => |x| x,
            else => try formatValue(t.arena.allocator(), v),
        };
        const b = parseUuid(raw) orelse {
            setDiag("invalid input syntax for type uuid: \"{s}\"", .{raw});
            return error.InvalidUuid;
        };
        return .{ .text = try formatUuid(t.arena.allocator(), b) };
    }
    if (t.cols[idx].is_money) {
        const raw = switch (v) {
            .text => |x| x,
            else => try formatValue(t.arena.allocator(), v),
        };
        switch (parseMoney(raw)) {
            .cents => |c| return .{ .text = try formatMoney(t.arena.allocator(), c) },
            .invalid => {
                setDiag("invalid input syntax for type money: \"{s}\"", .{raw});
                return error.InvalidMoney;
            },
            .out_of_range => {
                setDiag("value \"{s}\" is out of range for type money", .{raw});
                return error.MoneyOutOfRange;
            },
        }
    }
    if (t.cols[idx].is_timetz) {
        const raw = switch (v) {
            .text => |x| x,
            else => try formatValue(t.arena.allocator(), v),
        };
        const sc = t.cols[idx].time_scale;
        switch (parseTimetzText(raw, sc)) {
            .ok => |tt| return .{ .text = try formatTimetz(t.arena.allocator(), tt.us, tt.off_min, sc) },
            .invalid => {
                setDiag("invalid input syntax for type time with time zone: \"{s}\"", .{raw});
                return error.InvalidTimetz;
            },
            .out_of_range => {
                setDiag("date/time field value out of range: \"{s}\"", .{raw});
                return error.TimeOutOfRange;
            },
        }
    }
    if (t.cols[idx].is_time) {
        const raw = switch (v) {
            .text => |x| x,
            else => try formatValue(t.arena.allocator(), v),
        };
        switch (parseTimeRaw(raw, t.cols[idx].time_scale)) {
            .us => |us| return .{ .text = try formatTime(t.arena.allocator(), us, t.cols[idx].time_scale) },
            .invalid => return error.InvalidTime,
            .out_of_range => return error.TimeOutOfRange,
        }
    }
    if (t.cols[idx].is_name) {
        const raw = switch (v) {
            .text => |x| x,
            else => try formatValue(t.arena.allocator(), v),
        };
        const cut = @min(raw.len, 63);
        return .{ .text = try t.arena.allocator().dupe(u8, raw[0..cut]) };
    }
    if (t.cols[idx].is_point) {
        const raw = switch (v) {
            .text => |x| x,
            else => try formatValue(t.arena.allocator(), v),
        };
        if (findFloatOverflow(raw)) |tok| {
            setDiag("\"{s}\" is out of range for type double precision", .{tok});
            return error.InvalidFloatOverflow;
        }
        const p = parsePoint(raw) orelse {
            if (findFloatOverflow(raw)) |tok| {
                setDiag("\"{s}\" is out of range for type double precision", .{tok});
                return error.InvalidFloatOverflow;
            }
            return error.InvalidPoint;
        };
        return .{ .text = try formatPoint(t.arena.allocator(), p) };
    }
    if (t.cols[idx].is_circle) {
        const raw = switch (v) {
            .text => |x| x,
            else => try formatValue(t.arena.allocator(), v),
        };
        switch (parseCircle(raw)) {
            .circle => |c| return .{ .text = try formatCircle(t.arena.allocator(), c) },
            .bad_syntax, .negative_radius => return error.InvalidCircle,
            .overflow => |tok| {
                setDiag("\"{s}\" is out of range for type double precision", .{tok});
                return error.InvalidFloatOverflow;
            },
        }
    }
    if (t.cols[idx].is_line) {
        const raw = switch (v) {
            .text => |x| x,
            else => try formatValue(t.arena.allocator(), v),
        };
        switch (parseLine(raw)) {
            .line => |l| return .{ .text = try formatLine(t.arena.allocator(), l) },
            .bad_syntax => return error.InvalidLine,
            .ab_zero => {
                setDiag("invalid line specification: A and B cannot both be zero", .{});
                return error.InvalidLineSpec;
            },
            .same_points => {
                setDiag("invalid line specification: must be two distinct points", .{});
                return error.InvalidLineSpec;
            },
            .overflow => |tok| {
                setDiag("\"{s}\" is out of range for type double precision", .{tok});
                return error.InvalidFloatOverflow;
            },
        }
    }
    if (t.cols[idx].is_path) {
        const raw = switch (v) {
            .text => |x| x,
            else => try formatValue(t.arena.allocator(), v),
        };
        const p = parsePath(raw) orelse return error.InvalidPath;
        return .{ .text = try t.arena.allocator().dupe(u8, p) };
    }
    if (t.cols[idx].is_lseg) {
        const raw = switch (v) {
            .text => |x| x,
            else => try formatValue(t.arena.allocator(), v),
        };
        const p = parseLseg(raw) orelse return error.InvalidLseg;
        return .{ .text = try formatLseg(t.arena.allocator(), p) };
    }
    if (t.cols[idx].is_macaddr8) {
        const raw = switch (v) {
            .text => |x| x,
            else => try formatValue(t.arena.allocator(), v),
        };
        const m = parseMacaddr8(raw) orelse return error.InvalidMacaddr8;
        return .{ .text = try formatMacaddr8(t.arena.allocator(), m) };
    }
    if (t.cols[idx].is_macaddr) {
        const raw = switch (v) {
            .text => |x| x,
            else => try formatValue(t.arena.allocator(), v),
        };
        const m = parseMacaddr(raw) orelse return error.InvalidMacaddr;
        return .{ .text = try formatMacaddr(t.arena.allocator(), m) };
    }
    if (t.cols[idx].ty == .boolean and v == .text) {
        const b = parseBoolInput(v.text) orelse {
            setDiag("invalid input syntax for type boolean: \"{s}\"", .{v.text});
            return error.InvalidBoolean;
        };
        return .{ .boolean = b };
    }
    const ty = t.cols[idx].ty;
    const out: Value = switch (ty) {
        .int => blk: {
            if (t.cols[idx].is_oid) {
                const s = switch (v) {
                    .text => |x| x,
                    else => try formatValue(t.arena.allocator(), v),
                };
                switch (parseOidText(s)) {
                    .value => |x| break :blk .{ .int = x },
                    .invalid => return error.InvalidOid,
                    .out_of_range => return error.OidOutOfRange,
                }
            }
            if (t.cols[idx].int_bits != 0) {
                const bits = t.cols[idx].int_bits;
                const s = switch (v) {
                    .text => |x| x,
                    else => try formatValue(t.arena.allocator(), v),
                };
                switch (parseTypedInt(s, bits)) {
                    .value => |x| break :blk .{ .int = x },
                    .invalid => return error.InvalidInt,
                    .out_of_range => return error.IntOutOfRange,
                }
            }
            break :blk switch (v) {
                .int => v,
                .uint => |x| .{ .int = if (x > std.math.maxInt(i64)) std.math.maxInt(i64) else @intCast(x) },
                .float => |f| .{ .int = @as(i64, @intFromFloat(f)) },
                .text => |s| .{ .int = std.fmt.parseInt(i64, std.mem.trim(u8, s, " \t\r\n"), 10) catch 0 },
                .boolean => |b| .{ .int = @intFromBool(b) },
                .null => .{ .int = 0 },
            };
        },
        .float => switch (v) {
            .float => v,
            .int => |i| .{ .float = @as(f64, @floatFromInt(i)) },
            .uint => |i| .{ .float = @as(f64, @floatFromInt(i)) },
            .text => |s| .{ .float = std.fmt.parseFloat(f64, std.mem.trim(u8, s, " \t\r\n")) catch 0 },
            .boolean => |b| .{ .float = @as(f64, @floatFromInt(@intFromBool(b))) },
            .null => .{ .float = 0 },
        },
        .text, .date, .timestamp => blk: {
            const raw = switch (v) {
                .text => |x| x,
                .null => "",
                else => try formatValue(t.arena.allocator(), v),
            };
            const max = t.cols[idx].max_len;
            const s2 = if (max > 0) std.mem.trimEnd(u8, raw, " ") else raw;
            if (max > 0 and s2.len > max) return error.ValueTooLong;
            if (t.cols[idx].pad_char and max > s2.len) {
                const padded = try t.arena.allocator().alloc(u8, max);
                @memcpy(padded[0..s2.len], s2);
                @memset(padded[s2.len..], ' ');
                break :blk .{ .text = padded };
            }
            break :blk .{ .text = try t.arena.allocator().dupe(u8, s2) };
        },
        .boolean => switch (v) {
            .boolean => v,
            .int => |i| .{ .boolean = i != 0 },
            .uint => |i| .{ .boolean = i != 0 },
            .float => |f| .{ .boolean = f != 0 },
            .text => .{ .boolean = false },
            .null => .null,
        },
    };
    return out;
}
pub fn truthy(v: Value) bool {
    return switch (v) {
        .boolean => |b| b,
        .int => |i| i != 0,
        .uint => |i| i != 0,
        .float => |f| f != 0,
        .text => |s| s.len > 0,
        .null => false,
    };
}
pub fn exprToUsize(v: Value) EngineError!usize {
    return switch (v) {
        .int => |i| if (i < 0) 0 else @intCast(i),
        .float => |f| if (f < 0) 0 else @intFromFloat(f),
        .text => |t| std.fmt.parseInt(usize, std.mem.trim(u8, t, " \t\r\n"), 10) catch 0,
        else => 0,
    };
}
pub fn reAtomEnd(pat: []const u8, pi: usize) usize {
    var j = pi;
    if (j < pat.len and pat[j] == '\\') j += 2 else if (j < pat.len and pat[j] == '[') {
        j += 1;
        if (j < pat.len and pat[j] == '^') j += 1;
        if (j < pat.len and pat[j] == ']') j += 1;
        while (j < pat.len and pat[j] != ']') j += 1;
        if (j < pat.len) j += 1;
    } else j += 1;
    return @min(j, pat.len);
}
pub fn reAtomMatch(pat: []const u8, pi: usize, c: u8) bool {
    if (pi >= pat.len) return false;
    if (pat[pi] == '.') return true;
    if (pat[pi] == '\\') return pi + 1 < pat.len and pat[pi + 1] == c;
    if (pat[pi] == '[') {
        var j = pi + 1;
        var neg = false;
        if (j < pat.len and pat[j] == '^') {
            neg = true;
            j += 1;
        }
        var hit = false;
        while (j < pat.len and pat[j] != ']') {
            if (j + 2 < pat.len and pat[j + 1] == '-' and pat[j + 2] != ']') {
                if (c >= pat[j] and c <= pat[j + 2]) hit = true;
                j += 3;
            } else {
                if (pat[j] == c) hit = true;
                j += 1;
            }
        }
        return if (neg) !hit else hit;
    }
    return pat[pi] == c;
}
pub fn reConsume(pat: []const u8, pi: usize, hay: []const u8, hi: usize, need_end: bool) bool {
    if (pi >= pat.len) return !need_end or hi == hay.len;
    const ae = reAtomEnd(pat, pi);
    const star = ae < pat.len and pat[ae] == '*';
    if (star) {
        var k = hi;
        while (true) {
            if (reConsume(pat, ae + 1, hay, k, need_end)) return true;
            if (k >= hay.len or !reAtomMatch(pat, pi, hay[k])) break;
            k += 1;
        }
        return false;
    }
    if (hi < hay.len and reAtomMatch(pat, pi, hay[hi])) return reConsume(pat, ae, hay, hi + 1, need_end);
    return false;
}
pub fn simpleRegex(alloc: std.mem.Allocator, hay_v: Value, pat_v: Value) bool {
    const hay = formatValue(alloc, hay_v) catch return false;
    var pat = formatValue(alloc, pat_v) catch return false;
    const classes = [_]struct { tag: []const u8, kind: u8 }{
        .{ .tag = "[[:alnum:]]", .kind = 1 }, .{ .tag = "[[:alpha:]]", .kind = 2 }, .{ .tag = "[[:upper:]]", .kind = 3 }, .{ .tag = "[[:digit:]]", .kind = 4 },
        .{ .tag = "[[:punct:]]", .kind = 5 },
    };
    for (classes) |cl| {
        if (std.mem.indexOf(u8, pat, cl.tag) != null) {
            var i: usize = 0;
            while (i < hay.len) {
                const cp = text_mod.utf8NextCp(hay, &i);
                const ok = switch (cl.kind) {
                    1 => (cp < 0x80 and std.ascii.isAlphanumeric(@intCast(cp))) or (engine_mod.tls_coll != 0 and ((cp >= 0xC0 and cp <= 0x2AF) or (cp >= 0x370 and cp <= 0x3FF) or (cp >= 0x2C60 and cp <= 0x2C7F))),
                    2 => (cp < 0x80 and std.ascii.isAlphabetic(@intCast(cp))) or (engine_mod.tls_coll != 0 and ((cp >= 0xC0 and cp <= 0x2AF) or (cp >= 0x370 and cp <= 0x3FF) or (cp >= 0x2C60 and cp <= 0x2C7F))),
                    3 => cp >= 'A' and cp <= 'Z',
                    4 => cp >= '0' and cp <= '9',
                    5 => if (engine_mod.tls_coll == 2) false else (cp < 0x80 and std.ascii.isPunctuation(@intCast(cp))),
                    else => false,
                };
                if (ok) return true;
            }
            return false;
        }
    }
    if (std.mem.eql(u8, pat, "\\d")) {
        var i: usize = 0;
        while (i < hay.len) {
            const cp = text_mod.utf8NextCp(hay, &i);
            if ((cp >= '0' and cp <= '9') or (engine_mod.tls_coll == 2 and cp == 0xD67)) return true;
        }
        return false;
    }
    if (pat.len >= 5 and pat[0] == '[' and pat[pat.len - 1] == ']' and std.mem.indexOfScalar(u8, pat[1 .. pat.len - 1], '-') != null) {
        var pi: usize = 1;
        const lo = text_mod.utf8NextCp(pat, &pi);
        if (pi < pat.len and pat[pi] == '-') pi += 1;
        const hi = text_mod.utf8NextCp(pat, &pi);
        var hi2: usize = 0;
        while (hi2 < hay.len) {
            const cp = text_mod.utf8NextCp(hay, &hi2);
            if (cp >= lo and cp <= hi) return true;
        }
        return false;
    }
    var anchored_start = false;
    var anchored_end = false;
    if (pat.len > 0 and pat[0] == '^') {
        anchored_start = true;
        pat = pat[1..];
    }
    if (pat.len > 0 and pat[pat.len - 1] == '$' and (pat.len < 2 or pat[pat.len - 2] != '\\')) {
        anchored_end = true;
        pat = pat[0 .. pat.len - 1];
    }
    if (anchored_start) return reConsume(pat, 0, hay, 0, anchored_end);
    var start: usize = 0;
    while (start <= hay.len) : (start += 1) {
        if (reConsume(pat, 0, hay, start, anchored_end)) return true;
    }
    return false;
}
pub fn moneyFromCents(alloc: std.mem.Allocator, x: i128) EngineError!Value {
    if (x < std.math.minInt(i64) or x > std.math.maxInt(i64)) {
        setDiag("money out of range", .{});
        return error.MoneyOutOfRange;
    }
    return .{ .text = try formatMoney(alloc, @intCast(x)) };
}
pub fn moneyRint(alloc: std.mem.Allocator, c: i64, f: f64, div: bool) EngineError!Value {
    if (div and f == 0) return error.DivisionByZero;
    const res = @round(if (div) @as(f64, @floatFromInt(c)) / f else @as(f64, @floatFromInt(c)) * f);
    if (std.math.isNan(res) or !std.math.isFinite(res) or res >= 9223372036854775808.0 or res < -9223372036854775808.0) {
        setDiag("money out of range", .{});
        return error.MoneyOutOfRange;
    }
    return .{ .text = try formatMoney(alloc, @intFromFloat(res)) };
}
pub fn moneyArith(alloc: std.mem.Allocator, op: sql.BinOp, l: Value, r: Value, lm: bool, rm: bool) EngineError!?Value {
    if (!lm and !rm) return null;
    if (op == .add or op == .sub) {
        if (lm and r == .text) {
            const a = moneyCents(l) orelse return null;
            const b = moneyCents(r) orelse return null;
            const v: i128 = if (op == .add) @as(i128, a) + b else @as(i128, a) - b;
            return try moneyFromCents(alloc, v);
        }
        if (rm and l == .text) {
            const a = moneyCents(l) orelse return null;
            const b = moneyCents(r) orelse return null;
            const v: i128 = if (op == .add) @as(i128, a) + b else @as(i128, a) - b;
            return try moneyFromCents(alloc, v);
        }
        return null;
    }
    if (op == .mul) {
        if (lm and r == .int) {
            const a = moneyCents(l) orelse return null;
            return try moneyFromCents(alloc, @as(i128, a) * @as(i128, r.int));
        }
        if (lm and r == .float) {
            const a = moneyCents(l) orelse return null;
            return try moneyRint(alloc, a, r.float, false);
        }
        if (rm and l == .int) {
            const b = moneyCents(r) orelse return null;
            return try moneyFromCents(alloc, @as(i128, l.int) * @as(i128, b));
        }
        if (rm and l == .float) {
            const b = moneyCents(r) orelse return null;
            return try moneyRint(alloc, b, l.float, false);
        }
        return null;
    }
    if (op == .div) {
        if (lm and rm) {
            const a = moneyCents(l) orelse return null;
            const b = moneyCents(r) orelse return null;
            if (b == 0) return error.DivisionByZero;
            return .{ .float = @as(f64, @floatFromInt(a)) / @as(f64, @floatFromInt(b)) };
        }
        if (lm and r == .int) {
            const a = moneyCents(l) orelse return null;
            if (r.int == 0) return error.DivisionByZero;
            if (r.int == -1 and a == std.math.minInt(i64)) {
                setDiag("money out of range", .{});
                return error.MoneyOutOfRange;
            }
            return .{ .text = try formatMoney(alloc, @divTrunc(a, r.int)) };
        }
        if (lm and r == .float) {
            const a = moneyCents(l) orelse return null;
            return try moneyRint(alloc, a, r.float, true);
        }
        return null;
    }
    return null;
}
pub fn appendNumWord(out: *std.ArrayList(u8), alloc: std.mem.Allocator, value: u64) !void {
    const small = [_][]const u8{ "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety" };
    const tu = value % 100;
    if (value <= 20) {
        try out.appendSlice(alloc, small[value]);
        return;
    }
    if (tu == 0) {
        try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{s} hundred", .{small[value / 100]}));
        return;
    }
    if (value > 99) {
        if (value % 10 == 0 and tu > 10) {
            try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{s} hundred {s}", .{ small[value / 100], small[18 + tu / 10] }));
        } else if (tu < 20) {
            try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{s} hundred and {s}", .{ small[value / 100], small[tu] }));
        } else {
            try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{s} hundred {s} {s}", .{ small[value / 100], small[18 + tu / 10], small[tu % 10] }));
        }
    } else {
        if (value % 10 == 0 and tu > 10) {
            try out.appendSlice(alloc, small[18 + tu / 10]);
        } else if (tu < 20) {
            try out.appendSlice(alloc, small[tu]);
        } else {
            try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{s} {s}", .{ small[18 + tu / 10], small[tu % 10] }));
        }
    }
}
pub fn cashWords(alloc: std.mem.Allocator, cents0: i64) EngineError![]const u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    var val: u64 = undefined;
    if (cents0 < 0) {
        val = @as(u64, @intCast(-(cents0 + 1))) + 1;
        try out.appendSlice(alloc, "minus ");
    } else val = @intCast(cents0);
    const dollars = val / 100;
    const m0 = val % 100;
    const m1 = (val / 100) % 1000;
    const m2 = (val / 100000) % 1000;
    const m3 = (val / 100000000) % 1000;
    const m4 = (val / 100000000000) % 1000;
    const m5 = (val / 100000000000000) % 1000;
    const m6 = (val / 100000000000000000) % 1000;
    const groups = [_]struct { n: u64, name: []const u8 }{
        .{ .n = m6, .name = " quadrillion " }, .{ .n = m5, .name = " trillion " }, .{ .n = m4, .name = " billion " }, .{ .n = m3, .name = " million " },
        .{ .n = m2, .name = " thousand " },
    };
    for (groups) |g| {
        if (g.n != 0) {
            try appendNumWord(&out, alloc, g.n);
            try out.appendSlice(alloc, g.name);
        }
    }
    if (m1 != 0) try appendNumWord(&out, alloc, m1);
    if (dollars == 0) try out.appendSlice(alloc, "zero");
    try out.appendSlice(alloc, if (dollars == 1) " dollar and " else " dollars and ");
    try appendNumWord(&out, alloc, m0);
    try out.appendSlice(alloc, if (m0 == 1) " cent" else " cents");
    out.items[0] = std.ascii.toUpper(out.items[0]);
    return out.toOwnedSlice(alloc);
}
pub fn arrayElemValues(alloc: std.mem.Allocator, txt: []const u8) EngineError![]Value {
    var out = std.ArrayList(Value).empty;
    var t = std.mem.trim(u8, txt, " \t\r\n");
    if (t.len >= 2 and t[0] == '{' and t[t.len - 1] == '}') t = t[1 .. t.len - 1];
    var depth: i32 = 0;
    var q = false;
    var st: usize = 0;
    var i: usize = 0;
    while (i <= t.len) : (i += 1) {
        const done = i == t.len;
        const ch = if (done) ',' else t[i];
        if (!done) {
            if (ch == '"') q = !q;
            if (!q) {
                if (ch == '(' or ch == '{') depth += 1 else if (ch == ')' or ch == '}') depth -= 1;
            }
        }
        if (ch == ',' and !q and depth == 0) {
            var el = std.mem.trim(u8, t[st..i], " \t\r\n");
            if (el.len >= 2 and el[0] == '"' and el[el.len - 1] == '"') el = el[1 .. el.len - 1];
            if (el.len == 0) {
                try out.append(alloc, .null);
            } else if (std.fmt.parseInt(i64, el, 10)) |v| {
                try out.append(alloc, .{ .int = v });
            } else |_| {
                if (std.fmt.parseFloat(f64, el)) |f| try out.append(alloc, .{ .float = f }) else |_| try out.append(alloc, .{ .text = el });
            }
            st = i + 1;
        }
    }
    return out.toOwnedSlice(alloc);
}
pub fn applyBinary(alloc: std.mem.Allocator, op: sql.BinOp, l: Value, r: Value) EngineError!Value {
    if (op == .concat) {
        if (l == .null or r == .null) return .null;
        const a = try formatValue(alloc, l);
        const b = try formatValue(alloc, r);
        return .{ .text = std.fmt.allocPrint(alloc, "{s}{s}", .{ a, b }) catch return error.OutOfMemory };
    }
    if (op == .mul or op == .add or op == .sub) {
        if (l == .text and r == .int) {
            if (op == .mul) {
                if (try numericMulInt(alloc, l.text, r.int)) |t| return .{ .text = t };
            } else {
                if (try numericAddSub(alloc, l.text, try std.fmt.allocPrint(alloc, "{d}", .{r.int}), op == .sub)) |t| return .{ .text = t };
            }
        } else if (op == .mul and l == .int and r == .text) {
            if (try numericMulInt(alloc, r.text, l.int)) |t| return .{ .text = t };
        } else if (l == .text and r == .text and (op == .add or op == .sub)) {
            if (try numericAddSub(alloc, l.text, r.text, op == .sub)) |t| return .{ .text = t };
        }
    }
    if (op == .add and l == .text and r == .text) {
        const lt = parseTimeRaw(l.text, 6);
        const rt = parseTimeRaw(r.text, 6);
        if (lt == .us and rt == .us) {
            setDiag("operator is not unique: time without time zone + time without time zone", .{});
            return error.TimeOperatorNotUnique;
        }
    }
    if (op == .dist and l == .text and r == .text) {
        if (parsePoint(l.text)) |lp| {
            if (parsePoint(r.text)) |rp| {
                return .{ .float = std.math.hypot(lp[0] - rp[0], lp[1] - rp[1]) };
            }
        }
        if (geometry.circleOf(l.text)) |lc| {
            if (geometry.circleOf(r.text)) |rc| {
                const dx = lc[0] - rc[0];
                const dy = lc[1] - rc[1];
                var d = std.math.hypot(dx, dy) - (lc[2] + rc[2]);
                if (d < 0) d = 0;
                return .{ .float = d };
            }
        }
        return .null;
    }
    if ((op == .lt or op == .gt or op == .le or op == .ge) and l == .text and r == .text) {
        if (geometry.circleOf(l.text)) |lc| {
            if (geometry.circleOf(r.text)) |rc| {
                const la = lc[2] * lc[2] * std.math.pi;
                const ra = rc[2] * rc[2] * std.math.pi;
                return .{ .boolean = switch (op) {
                    .lt => la < ra,
                    .gt => la > ra,
                    .le => la <= ra,
                    .ge => la >= ra,
                    else => unreachable,
                } };
            }
        }
    }
    switch (op) {
        .above, .below, .peq, .contains, .subcontains => {
            if (l == .text and r == .text) {
                if (op == .peq) {
                    if (parsePoint(l.text)) |lp| {
                        if (parsePoint(r.text)) |rp| return .{ .boolean = fpeq(lp[0], rp[0]) and fpeq(lp[1], rp[1]) };
                    }
                    return .null;
                }
                if (op == .above or op == .below) {
                    if (parsePoint(l.text)) |lp| {
                        if (parsePoint(r.text)) |rp| {
                            return .{ .boolean = if (op == .above) fpgt(lp[1], rp[1]) else fplt(lp[1], rp[1]) };
                        }
                    }
                    return .null;
                }
                if (op == .contains) {
                    if (parseBox(l.text)) |lb| {
                        if (parseBox(r.text)) |rb| {
                            const lx0 = @min(lb[0], lb[2]);
                            const lx1 = @max(lb[0], lb[2]);
                            const ly0 = @min(lb[1], lb[3]);
                            const ly1 = @max(lb[1], lb[3]);
                            const rx0 = @min(rb[0], rb[2]);
                            const rx1 = @max(rb[0], rb[2]);
                            const ry0 = @min(rb[1], rb[3]);
                            const ry1 = @max(rb[1], rb[3]);
                            return .{ .boolean = lx0 >= rx0 and lx1 <= rx1 and ly0 >= ry0 and ly1 <= ry1 };
                        }
                    }
                    const p = parsePoint(l.text) orelse return .null;
                    if (parseBox(r.text)) |b| return .{ .boolean = boxContains(b, p) };
                    return .{ .boolean = pathContainsPoint(alloc, r.text, p) };
                }
                if (op == .subcontains) {
                    if (parseBox(l.text)) |lb| {
                        if (parseBox(r.text)) |rb| {
                            const lx0 = @min(lb[0], lb[2]);
                            const lx1 = @max(lb[0], lb[2]);
                            const ly0 = @min(lb[1], lb[3]);
                            const ly1 = @max(lb[1], lb[3]);
                            const rx0 = @min(rb[0], rb[2]);
                            const rx1 = @max(rb[0], rb[2]);
                            const ry0 = @min(rb[1], rb[3]);
                            const ry1 = @max(rb[1], rb[3]);
                            return .{ .boolean = lx0 >= rx0 and lx1 <= rx1 and ly0 >= ry0 and ly1 <= ry1 };
                        }
                    }
                    const p = parsePoint(r.text) orelse return .null;
                    if (parseBox(l.text)) |b| return .{ .boolean = boxContains(b, p) };
                    return .{ .boolean = pathContainsPoint(alloc, l.text, p) };
                }
            }
            return .null;
        },
        .overlap => {
            if (l == .text and r == .text) {
                if (parseBox(l.text)) |lb| {
                    if (parseBox(r.text)) |rb| {
                        const lxmin = @min(lb[0], lb[2]);
                        const lxmax = @max(lb[0], lb[2]);
                        const lymin = @min(lb[1], lb[3]);
                        const lymax = @max(lb[1], lb[3]);
                        const rxmin = @min(rb[0], rb[2]);
                        const rxmax = @max(rb[0], rb[2]);
                        const rymin = @min(rb[1], rb[3]);
                        const rymax = @max(rb[1], rb[3]);
                        return .{ .boolean = lxmin <= rxmax and rxmin <= lxmax and lymin <= rymax and rymin <= lymax };
                    }
                }
                if (parseBox(l.text)) |a| {
                    if (parseBox(r.text)) |b| {
                        const ax0 = @min(a[0], a[2]);
                        const ax1 = @max(a[0], a[2]);
                        const ay0 = @min(a[1], a[3]);
                        const ay1 = @max(a[1], a[3]);
                        const bx0 = @min(b[0], b[2]);
                        const bx1 = @max(b[0], b[2]);
                        const by0 = @min(b[1], b[3]);
                        const by1 = @max(b[1], b[3]);
                        return .{ .boolean = ax0 <= bx1 and bx0 <= ax1 and ay0 <= by1 and by0 <= ay1 };
                    }
                }
            }
            return .null;
        },
        .band, .bor, .bxor => {
            if (l == .text and r == .text) {
                if (parseMacaddr(l.text)) |lm| {
                    if (parseMacaddr(r.text)) |rm| {
                        var m: [6]u8 = undefined;
                        for (0..6) |i| m[i] = switch (op) {
                            .band => lm[i] & rm[i],
                            .bor => lm[i] | rm[i],
                            .bxor => lm[i] ^ rm[i],
                            else => unreachable,
                        };
                        return .{ .text = try formatMacaddr(alloc, m) };
                    }
                }
                if (parseMacaddr8(l.text)) |lm8| {
                    if (parseMacaddr8(r.text)) |rm8| {
                        var m8: [8]u8 = undefined;
                        for (0..8) |i| m8[i] = switch (op) {
                            .band => lm8[i] & rm8[i],
                            .bor => lm8[i] | rm8[i],
                            .bxor => lm8[i] ^ rm8[i],
                            else => unreachable,
                        };
                        return .{ .text = try formatMacaddr8(alloc, m8) };
                    }
                }
            }
            if (l == .int and r == .int) return .{ .int = switch (op) {
                .band => l.int & r.int,
                .bor => l.int | r.int,
                .bxor => l.int ^ r.int,
                else => unreachable,
            } };
            return .null;
        },
        .and_op => {
            if ((!l.isNull() and !truthy(l)) or (!r.isNull() and !truthy(r))) return .{ .boolean = false };
            if (l.isNull() or r.isNull()) return .null;
            return .{ .boolean = true };
        },
        .or_op => {
            if ((!l.isNull() and truthy(l)) or (!r.isNull() and truthy(r))) return .{ .boolean = true };
            if (l.isNull() or r.isNull()) return .null;
            return .{ .boolean = false };
        },
        .eq, .neq, .lt, .gt, .le, .ge => {
            if (l.isNull() or r.isNull()) return .null;
            var lv = l;
            var rv = r;
            if (l == .int and r == .text) {
                rv = .{ .int = std.fmt.parseInt(i64, std.mem.trim(u8, r.text, " \t\r\n"), 10) catch 0 };
            } else if (l == .text and r == .int) {
                lv = .{ .int = std.fmt.parseInt(i64, std.mem.trim(u8, l.text, " \t\r\n"), 10) catch 0 };
            }
            return .{ .boolean = switch (op) {
                .eq => Value.eql(lv, rv),
                .neq => !Value.eql(lv, rv),
                .lt => Value.order(lv, rv) == .lt,
                .gt => Value.order(lv, rv) == .gt,
                .le => Value.order(lv, rv) != .gt,
                .ge => Value.order(lv, rv) != .lt,
                else => unreachable,
            } };
        },
        .regex => {
            if (l.isNull() or r.isNull()) return .null;
            const hs = try formatValue(alloc, l);
            const ps = try formatValue(alloc, r);
            return .{ .boolean = regexMatch(alloc, hs, ps) };
        },
        .regex_ne => {
            if (l.isNull() or r.isNull()) return .null;
            const hs = try formatValue(alloc, l);
            const ps = try formatValue(alloc, r);
            return .{ .boolean = !regexMatch(alloc, hs, ps) };
        },
        .regex_ci, .regex_ne_ci => {
            if (l.isNull() or r.isNull()) return .null;
            const hs = try formatValue(alloc, l);
            const ps = try formatValue(alloc, r);
            const hl = try mapCaseStr(alloc, hs, .lower);
            const pl = try mapCaseStr(alloc, ps, .lower);
            const hit = regexMatch(alloc, hl, pl);
            return .{ .boolean = if (op == .regex_ci) hit else !hit };
        },
        else => {},
    }
    if (l.isNull() or r.isNull()) return .null;
    const both_int = l == .int and r == .int;
    switch (op) {
        .add => {
            if (both_int) return .{ .int = l.int + r.int };
            if (l == .text and r == .text) {
                const out = try std.fmt.allocPrint(alloc, "{s}{s}", .{ l.text, r.text });
                return .{ .text = out };
            }
            return .{ .float = l.asFloat() + r.asFloat() };
        },
        .sub => {
            if (both_int) return .{ .int = l.int - r.int };
            return .{ .float = l.asFloat() - r.asFloat() };
        },
        .mul => {
            if (both_int) return .{ .int = l.int * r.int };
            return .{ .float = l.asFloat() * r.asFloat() };
        },
        .div => {
            if (l == .text or r == .text) {
                const a: f64 = switch (l) {
                    .text => |t| std.fmt.parseFloat(f64, std.mem.trim(u8, t, " \t\r\n")) catch 0,
                    else => l.asFloat(),
                };
                const b: f64 = switch (r) {
                    .text => |t| std.fmt.parseFloat(f64, std.mem.trim(u8, t, " \t\r\n")) catch 0,
                    else => r.asFloat(),
                };
                if (b == 0) return error.DivisionByZero;
                return .{ .text = try std.fmt.allocPrint(alloc, "{d}", .{a / b}) };
            }
            if (both_int) {
                if (r.int == 0) return error.DivisionByZero;
                return .{ .int = @divTrunc(l.int, r.int) };
            }
            const d = r.asFloat();
            if (d == 0) return error.DivisionByZero;
            return .{ .float = l.asFloat() / d };
        },
        .shl, .shr => {
            if (l == .text and r == .text) {
                if (parsePoint(l.text)) |lp| {
                    if (parsePoint(r.text)) |rp| {
                        return .{ .boolean = if (op == .shl) fplt(lp[0], rp[0]) else fpgt(lp[0], rp[0]) };
                    }
                }
            }
            if (both_int) {
                const sh: u6 = @intCast(@as(u64, @bitCast(r.int)) & 63);
                const u: u64 = @bitCast(l.int);
                const shifted: u64 = if (op == .shl) u << sh else u >> sh;
                return .{ .int = @bitCast(shifted) };
            }
            return .null;
        },
        .mod => {
            if (both_int) {
                if (r.int == 0) return error.DivisionByZero;
                return .{ .int = @rem(l.int, r.int) };
            }
            const d = r.asFloat();
            if (d == 0) return error.DivisionByZero;
            return .{ .float = @mod(l.asFloat(), d) };
        },
        else => return .null,
    }
}
pub fn roundHalfEven(x: f64) i64 {
    const fl = @floor(x);
    const diff = x - fl;
    if (diff < 0.5) return @intFromFloat(fl);
    if (diff > 0.5) return @intFromFloat(fl + 1);
    const i: i64 = @intFromFloat(fl);
    return if (@mod(i, 2) == 0) i else i + 1;
}
pub fn castValue(alloc: std.mem.Allocator, v: Value, type_name: []const u8) EngineError!Value {
    return castValueMode(alloc, v, type_name, false);
}
pub fn castValueMode(alloc: std.mem.Allocator, v: Value, type_name: []const u8, numeric_mode: bool) EngineError!Value {
    if (v == .null) return .null;
    if (std.ascii.eqlIgnoreCase(type_name, "xid") or std.ascii.eqlIgnoreCase(type_name, "xid8")) {
        if (v == .uint) return if (std.ascii.eqlIgnoreCase(type_name, "xid")) .{ .uint = v.uint & 0xFFFFFFFF } else v;
        const t = switch (v) {
            .text => |x| x,
            else => try formatValue(alloc, v),
        };
        const bits: u8 = if (std.ascii.eqlIgnoreCase(type_name, "xid")) 32 else 64;
        switch (parseXidText(t, bits)) {
            .value => |x| return .{ .uint = x },
            .invalid => {
                setDiag("invalid input syntax for type {s}: \"{s}\"", .{ if (bits == 32) "xid" else "xid8", t });
                return error.RawDdlError;
            },
            .out_of_range => {
                setDiag("value \"{s}\" is out of range for type {s}", .{ t, if (bits == 32) "xid" else "xid8" });
                return error.RawDdlError;
            },
        }
    }
    if (std.ascii.eqlIgnoreCase(type_name, "txid_snapshot") or std.ascii.eqlIgnoreCase(type_name, "pg_snapshot")) {
        const t = switch (v) {
            .text => |x| x,
            else => try formatValue(alloc, v),
        };
        if (canonSnapshot(alloc, t)) |out| return .{ .text = out } else |_| {}
        setDiag("invalid input syntax for type pg_snapshot: \"{s}\"", .{t});
        return error.RawDdlError;
    }
    if (std.ascii.eqlIgnoreCase(type_name, "jsonb") or std.ascii.eqlIgnoreCase(type_name, "json")) {
        const t = switch (v) {
            .text => |x| x,
            else => try formatValue(alloc, v),
        };
        const isb = std.ascii.eqlIgnoreCase(type_name, "jsonb");
        const out = (try jsonValidate(alloc, t, isb)) orelse return error.JsonInvalid;
        return .{ .text = out };
    }
    if (std.ascii.eqlIgnoreCase(type_name, "pg_lsn")) {
        const t = switch (v) {
            .text => |x| x,
            else => try formatValue(alloc, v),
        };
        const parsed = parsePgLsn(t) orelse {
            setDiag("invalid input syntax for type pg_lsn: \"{s}\"", .{t});
            return error.InvalidPgLsn;
        };
        return .{ .text = try formatPgLsn(alloc, parsed) };
    }
    if (std.ascii.eqlIgnoreCase(type_name, "uuid")) {
        const t = switch (v) {
            .text => |x| x,
            else => try formatValue(alloc, v),
        };
        const b = parseUuid(t) orelse {
            setDiag("invalid input syntax for type uuid: \"{s}\"", .{t});
            return error.InvalidUuid;
        };
        return .{ .text = try formatUuid(alloc, b) };
    }
    if (std.ascii.eqlIgnoreCase(type_name, "interval")) {
        const t = switch (v) {
            .text => |x| x,
            else => try formatValue(alloc, v),
        };
        return switch (parseIntervalSecs(t)) {
            .invalid => {
                setDiag("invalid input syntax for type interval: \"{s}\"", .{t});
                return error.InvalidTime;
            },
            else => .{ .text = std.mem.trim(u8, t, " \t\r\n") },
        };
    }
    if (std.ascii.eqlIgnoreCase(type_name, "money")) {
        switch (v) {
            .text => |t| switch (parseMoney(t)) {
                .cents => |c| return .{ .text = try formatMoney(alloc, c) },
                .invalid => {
                    setDiag("invalid input syntax for type money: \"{s}\"", .{t});
                    return error.InvalidMoney;
                },
                .out_of_range => {
                    setDiag("value \"{s}\" is out of range for type money", .{t});
                    return error.MoneyOutOfRange;
                },
            },
            .int => |x| {
                const scaled: i128 = @as(i128, x) * 100;
                if (scaled < std.math.minInt(i64) or scaled > std.math.maxInt(i64)) {
                    setDiag("money out of range", .{});
                    return error.MoneyOutOfRange;
                }
                return .{ .text = try formatMoney(alloc, @intCast(scaled)) };
            },
            .float => |f| {
                const scaled = @round(f * 100.0);
                if (!std.math.isFinite(scaled) or scaled >= 9223372036854775808.0 or scaled < -9223372036854775808.0) {
                    setDiag("money out of range", .{});
                    return error.MoneyOutOfRange;
                }
                return .{ .text = try formatMoney(alloc, @intFromFloat(scaled)) };
            },
            else => return error.InvalidMoney,
        }
    }
    if (isNumericTypeName(type_name)) {
        if (v == .text and (std.ascii.eqlIgnoreCase(v.text, "NaN") or std.ascii.eqlIgnoreCase(v.text, "Infinity") or std.ascii.eqlIgnoreCase(v.text, "-Infinity"))) return .{ .text = v.text };
        if (v == .text and isMoneyText(v.text)) {
            if (moneyCents(v)) |c| return .{ .text = try moneyToNumeric(alloc, c) };
        }
        if (v == .text and std.mem.indexOfAny(u8, v.text, "eE") != null) {
            const f = std.fmt.parseFloat(f64, std.mem.trim(u8, v.text, " \t\r\n")) catch return error.InvalidNumeric;
            return .{ .text = try std.fmt.allocPrint(alloc, "{d}", .{f}) };
        }
        const t = (try numericValueText(alloc, v)) orelse return error.InvalidNumeric;
        return .{ .text = t };
    }
    const ib = intTypeBits(type_name);
    if (ib != 0) {
        if (v == .text and numeric_mode) return numericToInt(v, ib);
        if (v == .text) {
            if (std.mem.indexOfAny(u8, v.text, ".eE") != null) {
                const f = std.fmt.parseFloat(f64, std.mem.trim(u8, v.text, " \t\r\n")) catch return error.InvalidInt;
                const lo: f64 = if (ib == 2) -32768 else if (ib == 4) -2147483648 else -9223372036854775808.0;
                const hi: f64 = if (ib == 2) 32767 else if (ib == 4) 2147483647 else 9223372036854775807.0;
                if (f < lo or f > hi) return if (ib == 2) error.SmallintOutOfRange else if (ib == 4) error.IntegerOutOfRange else error.BigintOutOfRange;
                return .{ .int = roundHalfEven(f) };
            }
            switch (parseTypedInt(v.text, ib)) {
                .value => |x| return .{ .int = x },
                .invalid => return error.InvalidInt,
                .out_of_range => return if (ib == 2) error.SmallintOutOfRange else if (ib == 4) error.IntegerOutOfRange else error.BigintOutOfRange,
            }
        }
        if (v == .int) {
            const lo: i64 = if (ib == 2) -32768 else if (ib == 4) -2147483648 else std.math.minInt(i64);
            const hi: i64 = if (ib == 2) 32767 else if (ib == 4) 2147483647 else std.math.maxInt(i64);
            if (v.int < lo or v.int > hi) return if (ib == 2) error.SmallintOutOfRange else if (ib == 4) error.IntegerOutOfRange else error.BigintOutOfRange;
            return v;
        }
        if (v == .float) {
            const lo: f64 = if (ib == 2) -32768 else if (ib == 4) -2147483648 else -9223372036854775808.0;
            const hi: f64 = if (ib == 2) 32767 else if (ib == 4) 2147483647 else 9223372036854775807.0;
            if (v.float < lo or v.float > hi) return if (ib == 2) error.SmallintOutOfRange else if (ib == 4) error.IntegerOutOfRange else error.BigintOutOfRange;
            return .{ .int = if (numeric_mode) @intFromFloat(@round(v.float)) else roundHalfEven(v.float) };
        }
    }
    if (std.ascii.eqlIgnoreCase(type_name, "jsonpath")) {
        const t = switch (v) {
            .text => |x| x,
            else => try formatValue(alloc, v),
        };
        return .{ .text = try castJsonpath(alloc, t) };
    }
    if (std.ascii.eqlIgnoreCase(type_name, "bytea")) {
        const t = switch (v) {
            .text => |x| x,
            else => try formatValue(alloc, v),
        };
        if (std.mem.startsWith(u8, t, "\\x")) {
            var out = std.ArrayList(u8).empty;
            errdefer out.deinit(alloc);
            var i: usize = 2;
            while (i + 1 < t.len) : (i += 2) {
                const hi = hex_mod.val(t[i]) orelse break;
                const lo = hex_mod.val(t[i + 1]) orelse break;
                try out.append(alloc, hi * 16 + lo);
            }
            return .{ .text = try out.toOwnedSlice(alloc) };
        }
        return .{ .text = try alloc.dupe(u8, t) };
    }
    if (std.ascii.eqlIgnoreCase(type_name, "tid")) {
        const t = switch (v) {
            .text => |x| x,
            else => try formatValue(alloc, v),
        };
        const p = parseTidText(t) orelse {
            setDiag("invalid input syntax for type tid: \"{s}\"", .{t});
            return error.RawDdlError;
        };
        return .{ .text = try formatTid(alloc, p) };
    }
    if (isTimetzTypeName(type_name)) {
        const txt = switch (v) {
            .text => |x| x,
            else => try formatValue(alloc, v),
        };
        const sc = timeTypeScale(type_name);
        switch (parseTimetzText(txt, sc)) {
            .ok => |tt| return .{ .text = try formatTimetz(alloc, tt.us, tt.off_min, sc) },
            .invalid => {
                setDiag("invalid input syntax for type time with time zone: \"{s}\"", .{txt});
                return error.InvalidTimetz;
            },
            .out_of_range => {
                setDiag("date/time field value out of range: \"{s}\"", .{txt});
                return error.TimeOutOfRange;
            },
        }
    }
    if (isTimeTypeName(type_name)) {
        const txt = switch (v) {
            .text => |x| x,
            else => try formatValue(alloc, v),
        };
        const sc = timeTypeScale(type_name);
        switch (parseTimeRaw(txt, sc)) {
            .us => |us| return .{ .text = try formatTime(alloc, us, sc) },
            .invalid => return error.InvalidTime,
            .out_of_range => return error.TimeOutOfRange,
        }
    }
    if (std.ascii.eqlIgnoreCase(type_name, "name")) {
        const t = switch (v) {
            .text => |x| x,
            else => try formatValue(alloc, v),
        };
        return .{ .text = try alloc.dupe(u8, t[0..@min(t.len, 63)]) };
    }
    if (std.ascii.eqlIgnoreCase(type_name, "name[]") or std.ascii.eqlIgnoreCase(type_name, "\"name\"[]")) {
        const t = switch (v) {
            .text => |x| x,
            else => try formatValue(alloc, v),
        };
        return .{ .text = try castNameArray(alloc, t) };
    }
    if (std.ascii.eqlIgnoreCase(type_name, "point")) {
        const s = switch (v) {
            .text => |x| x,
            else => try formatValue(alloc, v),
        };
        if (findFloatOverflow(s)) |tok| {
            setDiag("\"{s}\" is out of range for type double precision", .{tok});
            return error.InvalidFloatOverflow;
        }
        const p = parsePoint(s) orelse {
            if (findFloatOverflow(s)) |tok| {
                setDiag("\"{s}\" is out of range for type double precision", .{tok});
                return error.InvalidFloatOverflow;
            }
            return error.InvalidPoint;
        };
        return .{ .text = try formatPoint(alloc, p) };
    }
    if (std.ascii.eqlIgnoreCase(type_name, "circle")) {
        const s = switch (v) {
            .text => |x| x,
            else => try formatValue(alloc, v),
        };
        switch (parseCircle(s)) {
            .circle => |c| return .{ .text = try formatCircle(alloc, c) },
            .bad_syntax, .negative_radius => return error.InvalidCircle,
            .overflow => |tok| {
                setDiag("\"{s}\" is out of range for type double precision", .{tok});
                return error.InvalidFloatOverflow;
            },
        }
    }
    if (std.ascii.eqlIgnoreCase(type_name, "line")) {
        const s = switch (v) {
            .text => |x| x,
            else => try formatValue(alloc, v),
        };
        switch (parseLine(s)) {
            .line => |l| return .{ .text = try formatLine(alloc, l) },
            .bad_syntax => return error.InvalidLine,
            .ab_zero => {
                setDiag("invalid line specification: A and B cannot both be zero", .{});
                return error.InvalidLineSpec;
            },
            .same_points => {
                setDiag("invalid line specification: must be two distinct points", .{});
                return error.InvalidLineSpec;
            },
            .overflow => |tok| {
                setDiag("\"{s}\" is out of range for type double precision", .{tok});
                return error.InvalidFloatOverflow;
            },
        }
    }
    if (std.ascii.eqlIgnoreCase(type_name, "path")) {
        const s = switch (v) {
            .text => |x| x,
            else => try formatValue(alloc, v),
        };
        const p = parsePath(s) orelse return error.InvalidPath;
        return .{ .text = try alloc.dupe(u8, p) };
    }
    if (std.ascii.eqlIgnoreCase(type_name, "lseg")) {
        const s = switch (v) {
            .text => |x| x,
            else => try formatValue(alloc, v),
        };
        const p = parseLseg(s) orelse return error.InvalidLseg;
        return .{ .text = try formatLseg(alloc, p) };
    }
    if (std.ascii.eqlIgnoreCase(type_name, "macaddr8")) {
        const s = switch (v) {
            .text => |x| x,
            else => try formatValue(alloc, v),
        };
        const m = parseMacaddr8(s) orelse return error.InvalidMacaddr8;
        return .{ .text = try formatMacaddr8(alloc, m) };
    }
    if (std.ascii.eqlIgnoreCase(type_name, "macaddr")) {
        const s = switch (v) {
            .text => |x| x,
            else => try formatValue(alloc, v),
        };
        if (parseMacaddr(s)) |m| return .{ .text = try formatMacaddr(alloc, m) };
        const m8 = parseMacaddr8(s) orelse return error.InvalidMacaddr;
        return .{ .text = try formatMacaddr(alloc, mac6From8(m8)) };
    }
    if (std.ascii.eqlIgnoreCase(type_name, "float4") or std.ascii.eqlIgnoreCase(type_name, "real")) {
        const f: f64 = switch (v) {
            .float => |x| x,
            .int => |x| @floatFromInt(x),
            .text => |t| std.fmt.parseFloat(f64, std.mem.trim(u8, t, " \t\r\n")) catch 0,
            else => 0,
        };
        return .{ .float = @as(f64, @as(f32, @floatCast(f))) };
    }
    if (std.ascii.eqlIgnoreCase(type_name, "bool") or std.ascii.eqlIgnoreCase(type_name, "boolean")) {
        return switch (v) {
            .boolean => v,
            .int => |x| .{ .boolean = x != 0 },
            .uint => |x| .{ .boolean = x != 0 },
            .float => |x| .{ .boolean = x != 0 },
            .text => |t| if (parseBoolInput(t)) |b| .{ .boolean = b } else error.InvalidBoolean,
            .null => .null,
        };
    }
    if (std.mem.eql(u8, type_name, "oid")) {
        const s = switch (v) {
            .text => |x| x,
            else => try formatValue(alloc, v),
        };
        return switch (parseOidText(s)) {
            .value => |x| .{ .int = x },
            .invalid => error.InvalidOid,
            .out_of_range => error.OidOutOfRange,
        };
    }
    if (std.mem.eql(u8, type_name, "\"char\"")) {
        const s = switch (v) {
            .text => |x| x,
            else => try formatValue(alloc, v),
        };
        var out = std.ArrayList(u8).empty;
        defer out.deinit(alloc);
        var i: usize = 0;
        while (i < s.len) {
            if (s[i] == '\\' and i + 3 < s.len and s[i + 1] >= '0' and s[i + 1] <= '7' and s[i + 2] >= '0' and s[i + 2] <= '7' and s[i + 3] >= '0' and s[i + 3] <= '7') {
                const code = (s[i + 1] - '0') * 64 + (s[i + 2] - '0') * 8 + (s[i + 3] - '0');
                if (code == 0) break;
                if (code < 128) try out.append(alloc, code) else {
                    try out.appendSlice(alloc, s[i .. i + 4]);
                }
                i += 4;
            } else {
                try out.append(alloc, s[i]);
                i += 1;
            }
        }
        return .{ .text = try out.toOwnedSlice(alloc) };
    }
    const ty = mapType(type_name);
    return switch (ty) {
        .int => switch (v) {
            .int => v,
            .float => |f| .{ .int = if (numeric_mode) @intFromFloat(@round(f)) else roundHalfEven(f) },
            .text => |s| .{ .int = std.fmt.parseInt(i64, s, 10) catch 0 },
            else => .{ .int = 0 },
        },
        .float => switch (v) {
            .float => v,
            .int => |i| .{ .float = @as(f64, @floatFromInt(i)) },
            .text => |s| .{ .float = std.fmt.parseFloat(f64, s) catch 0 },
            else => .{ .float = 0 },
        },
        .text, .date, .timestamp => .{ .text = try formatValue(alloc, v) },
        .boolean => .{ .boolean = truthy(v) },
    };
}
pub fn fmtKey(alloc: std.mem.Allocator, v: Value) EngineError![]const u8 {
    return switch (v) {
        .text => |t| t,
        .int => |i| try std.fmt.allocPrint(alloc, "{d}", .{i}),
        .uint => |i| try std.fmt.allocPrint(alloc, "{d}", .{i}),
        .float => |f| try std.fmt.allocPrint(alloc, "{d}", .{f}),
        .boolean => |b| if (b) "true" else "false",
        .null => "",
    };
}
pub fn formatValue(alloc: std.mem.Allocator, v: Value) EngineError![]const u8 {
    return switch (v) {
        .null => "\\N",
        .int => |i| try std.fmt.allocPrint(alloc, "{d}", .{i}),
        .uint => |i| try std.fmt.allocPrint(alloc, "{d}", .{i}),
        .float => |f| blk: {
            if (f != 0 and (@abs(f) >= 1e15 or @abs(f) < 1e-4)) {
                const se = try std.fmt.allocPrint(alloc, "{e}", .{f});
                if (std.mem.indexOfScalar(u8, se, 'e')) |ep| {
                    if (ep + 1 < se.len and se[ep + 1] != '-' and se[ep + 1] != '+') {
                        const nb = try alloc.alloc(u8, se.len + 1);
                        @memcpy(nb[0 .. ep + 1], se[0 .. ep + 1]);
                        nb[ep + 1] = '+';
                        @memcpy(nb[ep + 2 ..], se[ep + 1 ..]);
                        break :blk nb;
                    }
                }
                break :blk se;
            }
            const s0 = try std.fmt.allocPrint(alloc, "{d}", .{f});
            if (!engine_mod.pg_float_style and std.mem.indexOfAny(u8, s0, ".eE") == null)
                break :blk try std.fmt.allocPrint(alloc, "{s}.0", .{s0});
            break :blk s0;
        },
        .text => |s| s,
        .boolean => |b| if (b) "true" else "false",
    };
}
pub const InputErrorInfo = struct { message: []const u8, code: []const u8 };
