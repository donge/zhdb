const std = @import("std");
const native = @import("builtin");
const sql = @import("sql.zig");
pub const columnar = @import("columnar.zig");
pub const Value = @import("value").Value;
const regex_mod = @import("regex");
pub const parseMacaddr = net.parseMacaddr;
pub const formatMacaddr = net.formatMacaddr;
pub const mac8From6 = net.mac8From6;
pub const mac6From8 = net.mac6From8;
pub const formatMacaddr8 = net.formatMacaddr8;
pub const parseMacaddr8 = net.parseMacaddr8;
pub const copyUnescape = csv_mod.copyUnescape;
pub const nextTextRecord = csv_mod.nextTextRecord;
pub const nextCsvRecord = csv_mod.nextCsvRecord;
pub const looksIsoTimestamp = datetime.looksIsoTimestamp;
pub const monthFromName = datetime.monthFromName;
pub const parseTimestampLoose = datetime.parseTimestampLoose;
pub const formatTimestamp = datetime.formatTimestamp;
pub const parseIntervalSecs = datetime.parseIntervalSecs;
pub const civilFromDays = datetime.civilFromDays;
pub const daysFromCivil = datetime.daysFromCivil;
pub const TidVal = struct { block: u32, off: u16 };
pub const Civil = datetime.Civil;
pub const formatEpoch = datetime.formatEpoch;
pub const isTimeTypeName = datetime.isTimeTypeName;
pub const timeTypeScale = datetime.timeTypeScale;
pub const parseTimeRaw = datetime.parseTimeRaw;
pub const formatTime = datetime.formatTime;
pub const isTimetzTypeName = datetime.isTimetzTypeName;
pub const timetzZoneByName = datetime.timetzZoneByName;
pub const parseTimetzText = datetime.parseTimetzText;
pub const formatTimetz = datetime.formatTimetz;
pub const timetzUtcUs = datetime.timetzUtcUs;
pub const looksTimetzText = datetime.looksTimetzText;
pub const utf8NextCp = text_mod.utf8NextCp;
pub const appendCp = text_mod.appendCp;
pub const isWordCp = text_mod.isWordCp;
pub const isCasedCp = text_mod.isCasedCp;
pub const lowerCp = text_mod.lowerCp;
pub const upperCp = text_mod.upperCp;
pub const collationFlavorName = text_mod.collationFlavorName;
pub fn mapCaseStr(alloc: std.mem.Allocator, s: []const u8, kind: text_mod.CaseKind) ![]const u8 {
    return text_mod.mapCase(alloc, s, kind, tls_coll);
}
pub const Dec = decimal.Dec;
pub const parseDec = decimal.parseDec;
pub const decText = decimal.decText;
pub const pow10u = decimal.pow10u;
const geometry = @import("geometry");
const json = @import("json");
pub const parseUuid = uuid.parseUuid;
pub const formatUuid = uuid.formatUuid;
pub const uuidVariantOk = uuid.uuidVariantOk;
pub const uuidExtractTimestamp = uuid.uuidExtractTimestamp;
const net = @import("net");
const hex_mod = @import("hex");
const uuid = @import("uuid");
const csv_mod = @import("csv");
const datetime = @import("datetime");
const text_mod = @import("text");
const decimal = @import("decimal");
const functions_mod = @import("engine/exec.zig");
pub const inputErrorInfo = functions_mod.inputErrorInfo;
pub const pgToCharDate = functions_mod.pgToCharDate;
pub const pgToChar = functions_mod.pgToChar;
pub const gcdLcmTyped = functions_mod.gcdLcmTyped;
pub const exprIsNumeric = functions_mod.exprIsNumeric;
pub const exprIsMoney = functions_mod.exprIsMoney;
pub const exprIsMacaddr8Column = functions_mod.exprIsMacaddr8Column;
pub const exprIsNameColumn = functions_mod.exprIsNameColumn;
pub const likeRec = functions_mod.likeRec;
pub const likeMatchCi = functions_mod.likeMatchCi;
pub const likeMatch = functions_mod.likeMatch;
pub const likeMatchEscape = functions_mod.likeMatchEscape;
pub const likeMatchCiEscape = functions_mod.likeMatchCiEscape;
pub const epochSeconds = functions_mod.epochSeconds;
pub const hostOfUrl = functions_mod.hostOfUrl;
pub const dateParts = functions_mod.dateParts;
pub const reverseUtf8 = functions_mod.reverseUtf8;
pub const pgToDate = functions_mod.pgToDate;
pub const pgFormatString = functions_mod.pgFormatString;
pub const pgQuoteLiteral = functions_mod.pgQuoteLiteral;
pub const pgNeedsQuoteIdent = functions_mod.pgNeedsQuoteIdent;
pub const concatElemText = functions_mod.concatElemText;
pub const isoDateToPostgres = functions_mod.isoDateToPostgres;
pub const aggArrayElem = functions_mod.aggArrayElem;
pub const aggElemText = functions_mod.aggElemText;
pub const pgToCharLiteral = functions_mod.pgToCharLiteral;
pub const pgToCharSpaced = functions_mod.pgToCharSpaced;
pub const pgToCharSG = functions_mod.pgToCharSG;
pub const ordinalSuffix = functions_mod.ordinalSuffix;
pub const pgRoman = functions_mod.pgRoman;
pub const srfEval = functions_mod.srfEval;
pub const evalCall = functions_mod.evalCall;
pub const scalarFunc = functions_mod.scalarFunc;
pub const pgQuoteIdent = functions_mod.pgQuoteIdent;
pub const digitsBefore = functions_mod.digitsBefore;
pub const exprIntBits = functions_mod.exprIntBits;
pub const parsePgArray = functions_mod.parsePgArray;
pub const coerce = @import("engine/core.zig").coerce;
pub const truthy = @import("engine/core.zig").truthy;
pub const exprToUsize = @import("engine/core.zig").exprToUsize;
pub const reAtomEnd = @import("engine/core.zig").reAtomEnd;
pub const reAtomMatch = @import("engine/core.zig").reAtomMatch;
pub const reConsume = @import("engine/core.zig").reConsume;
pub const simpleRegex = @import("engine/core.zig").simpleRegex;
pub const moneyFromCents = @import("engine/core.zig").moneyFromCents;
pub const moneyRint = @import("engine/core.zig").moneyRint;
pub const moneyArith = @import("engine/core.zig").moneyArith;
pub const appendNumWord = @import("engine/core.zig").appendNumWord;
pub const cashWords = @import("engine/core.zig").cashWords;
pub const arrayElemValues = @import("engine/core.zig").arrayElemValues;
pub const applyBinary = @import("engine/core.zig").applyBinary;
pub const roundHalfEven = @import("engine/core.zig").roundHalfEven;
pub const castValue = @import("engine/core.zig").castValue;
pub const castValueMode = @import("engine/core.zig").castValueMode;
pub const fmtKey = @import("engine/core.zig").fmtKey;
pub const formatValue = @import("engine/core.zig").formatValue;
pub const InputErrorInfo = @import("engine/core.zig").InputErrorInfo;
pub const findCol = @import("engine/core.zig").findCol;
pub const findColSlice = @import("engine/core.zig").findColSlice;
pub const columnMatches = @import("engine/core.zig").columnMatches;
pub const baseColName = @import("engine/core.zig").baseColName;
pub const colName = @import("engine/core.zig").colName;
pub const keyHash = @import("engine/core.zig").keyHash;
pub const appendKey = @import("engine/core.zig").appendKey;
pub const keyCol = @import("engine/core.zig").keyCol;
pub const typeName = @import("engine/core.zig").typeName;
pub const tableIsNull = @import("engine/core.zig").tableIsNull;
pub const tableSetNull = @import("engine/core.zig").tableSetNull;
pub const roleOid = @import("engine/ddl.zig").roleOid;
pub const storedSentinel = @import("engine/core.zig").storedSentinel;
pub const materializeRow = @import("engine/core.zig").materializeRow;
pub const ctIdOf = @import("engine/core.zig").ctIdOf;
pub const ensureVersionArrays = @import("engine/core.zig").ensureVersionArrays;
pub const appendStoredRow = @import("engine/core.zig").appendStoredRow;
pub const cellValueFromRow = @import("engine/core.zig").cellValueFromRow;
pub const joinRow = @import("engine/core.zig").joinRow;
pub const syncNullsFromRows = @import("engine/core.zig").syncNullsFromRows;
pub const isRowDeleted = @import("engine/core.zig").isRowDeleted;
pub const exprName = @import("engine/core.zig").exprName;
pub const anyAggregate = @import("engine/core.zig").anyAggregate;
pub const exprHasAgg = @import("engine/core.zig").exprHasAgg;
pub const isAggCall = @import("engine/core.zig").isAggCall;
pub const referencesQualifier = @import("engine/core.zig").referencesQualifier;
pub const rejectBareColumns = @import("engine/core.zig").rejectBareColumns;
pub const defaultValue = @import("engine/core.zig").defaultValue;
pub const geomFloat = geometry.geomFloat;
pub const geomNextNumber = geometry.geomNextNumber;
pub const geomSkipSpace = geometry.geomSkipSpace;
pub const parsePoint = geometry.parsePoint;
pub const parseLseg = geometry.parseLseg;
pub const formatGeomNum = geometry.formatGeomNum;
pub const formatLseg = geometry.formatLseg;
pub const parsePath = geometry.parsePath;
pub const normalizePoint = geometry.normalizePoint;
pub const geomFmtInto = geometry.geomFmtInto;
pub const lineNextNum = geometry.lineNextNum;
pub const parseLine = geometry.parseLine;
pub const formatLine = geometry.formatLine;
pub const parseCircle = geometry.parseCircle;
pub const formatCircle = geometry.formatCircle;
pub const fpeq = geometry.fpeq;
pub const fplt = geometry.fplt;
pub const fpgt = geometry.fpgt;
pub const formatPoint = geometry.formatPoint;
pub const parseBox = geometry.parseBox;
pub const boxContains = geometry.boxContains;
pub const segDist2 = geometry.segDist2;
pub const pathContainsPoint = geometry.pathContainsPoint;
pub const circleOf = geometry.circleOf;
pub const wal_mod = @import("wal.zig");
const lockmgr = @import("lockmgr");
const btree = @import("btree");
pub const ColType = enum { int, float, text, boolean, date, timestamp };
pub fn mapType(name: []const u8) ColType {
    var buf: [64]u8 = undefined;
    const n = @min(name.len, buf.len);
    const lower = std.ascii.lowerString(buf[0..n], name[0..n]);
    if (std.mem.startsWith(u8, lower, "lowcardinality") or
        std.mem.startsWith(u8, lower, "nullable") or std.mem.startsWith(u8, lower, "string") or std.mem.startsWith(u8, lower, "text") or std.mem.startsWith(u8, lower, "varchar") or std.mem.startsWith(u8, lower, "char") or
        std.mem.startsWith(u8, lower, "uuid") or std.mem.startsWith(u8, lower, "json") or std.mem.startsWith(u8, lower, "txid_snapshot") or std.mem.startsWith(u8, lower, "pg_snapshot") or std.mem.startsWith(u8, lower, "xid")) return .text;
    if (std.mem.startsWith(u8, lower, "float") or std.mem.startsWith(u8, lower, "double") or std.mem.startsWith(u8, lower, "real") or std.mem.startsWith(u8, lower, "decimal") or std.mem.startsWith(u8, lower, "numeric")) return .float;
    if (std.mem.startsWith(u8, lower, "bool")) return .boolean;
    if (std.mem.startsWith(u8, lower, "\"char\"")) return .text;
    if (std.mem.startsWith(u8, lower, "date") and !std.mem.startsWith(u8, lower, "datetime")) return .date;
    if (std.mem.startsWith(u8, lower, "datetime") or std.mem.startsWith(u8, lower, "timestamp")) return .timestamp;
    if (std.mem.startsWith(u8, lower, "name") or std.mem.startsWith(u8, lower, "bytea") or
        std.mem.startsWith(u8, lower, "point") or std.mem.startsWith(u8, lower, "path") or std.mem.startsWith(u8, lower, "line") or std.mem.startsWith(u8, lower, "lseg") or std.mem.startsWith(u8, lower, "box") or std.mem.startsWith(u8, lower, "polygon") or
        std.mem.startsWith(u8, lower, "circle") or std.mem.startsWith(u8, lower, "inet") or std.mem.startsWith(u8, lower, "cidr") or std.mem.startsWith(u8, lower, "macaddr") or std.mem.startsWith(u8, lower, "bit") or std.mem.startsWith(u8, lower, "money") or
        std.mem.startsWith(u8, lower, "interval") or std.mem.startsWith(u8, lower, "timetz") or std.mem.startsWith(u8, lower, "time")) return .text;
    return .int;
}
pub const Column = struct {
    name: []const u8,
    ty: ColType,
    source: []const u8 = "",
    table_name: []const u8 = "",
    type_name: []const u8 = "",
    decl_type: []const u8 = "",
    not_null: bool = false,
    default_text: []const u8 = "",
    collation: []const u8 = "",
    compression: []const u8 = "",
    storage: []const u8 = "",
    max_len: u16 = 0,
    pad_char: bool = false,
    is_oid: bool = false,
    int_bits: u8 = 0,
    serial: bool = false,
    is_macaddr: bool = false,
    is_macaddr8: bool = false,
    is_time: bool = false,
    time_scale: u8 = 6,
    is_lseg: bool = false,
    is_path: bool = false,
    is_line: bool = false,
    is_circle: bool = false,
    is_point: bool = false,
    is_name: bool = false,
    is_numeric: bool = false,
    is_money: bool = false,
    is_uuid: bool = false,
    is_pg_lsn: bool = false,
    is_timetz: bool = false,
    sys: bool = false,
};
pub const RoleState = struct {
    superuser: bool = false,
    inherit: bool = true,
    createrole: bool = false,
    createdb: bool = false,
    canlogin: bool = false,
    replication: bool = false,
    bypassrls: bool = false,
    connlimit: i64 = -1,
    password: ?[]const u8 = null,
    validuntil: ?[]const u8 = null,
};
pub const Membership = struct { member: []const u8, role: []const u8, admin: bool = false, inherit: bool = true, set_opt: bool = true };
pub fn isClickHouseTypeName(name: []const u8) bool {
    var buf: [64]u8 = undefined;
    const n = @min(name.len, buf.len);
    const lower = std.ascii.lowerString(buf[0..n], name[0..n]);
    return std.mem.startsWith(u8, lower, "uint") or
        std.mem.startsWith(u8, lower, "int8") or std.mem.startsWith(u8, lower, "int16") or std.mem.startsWith(u8, lower, "int32") or std.mem.startsWith(u8, lower, "int64") or std.mem.startsWith(u8, lower, "float32") or
        std.mem.startsWith(u8, lower, "float64") or std.mem.startsWith(u8, lower, "string");
}
pub const ColumnDef = sql.ColumnDef;
pub const McvEntry = struct { v: i64, freq: f64 };
pub const McvStr = struct { s: []u8, freq: f64 };
pub const NgramStat = struct { g: [3]u8, freq: f64 };
pub const DictEntry = struct { s: []u8, count: u32 };
pub const SuffixStat = struct { s: [3]u8 = @splat(0), len: u8 = 0, freq: f64 = 0 };
pub const GramCount = struct { g: u32, c: u32 };
pub const OrSubSet = struct {
    node: *sql.Expr,
    set: std.StringHashMap(void),
    has_null: bool,
    keys: []*sql.Expr = &.{},
    range_map: ?*std.StringHashMap(RangeBound) = null,
    range_keys: [2]?*sql.Expr = @splat(null),
    range_ops: [2]sql.BinOp = @splat(.ge),
    range_n: u8 = 0,
};
pub const FloatCountEntry = struct { map: std.AutoHashMap(i64, u32) };
pub const OrReq = struct {
    a: *sql.Expr,
    b: *sql.Expr,
    ha: u64 = 0,
    hb: u64 = 0,
    a_cnt: u32 = 0,
    b_cnt: u32 = 0,
    both: u32 = 0,
    sampled: u32 = 0,
    done: bool = false,
    bytes: usize = 0,
    stamp: u64 = 0,
    subs: std.ArrayList(OrSubSet) = .empty,
    ver: u64 = 0,
    tables: [][]const u8 = &.{},
    sub_arena: ?*std.heap.ArenaAllocator = null,
    pred_arena: ?*std.heap.ArenaAllocator = null,
};
pub const KeyCnt = struct { v: i64, c: f64 };
pub const KeyMember = struct { t: []const u8, c: usize };
pub const ChainQual = struct { qual: []const u8, col: usize };
pub fn chainQualCol(t: *Table, quals: []const ChainQual, e: *sql.Expr) ?usize {
    switch (e.*) {
        .column_idx => |c| return c.idx,
        .column => |name| {
            if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| {
                const q = name[0..dot];
                const cn = name[dot + 1 ..];
                for (quals) |m| {
                    if (!std.ascii.eqlIgnoreCase(m.qual, q)) continue;
                    if (m.col < t.cols.len and columnMatches(t.cols[m.col].name, cn)) return m.col;
                }
                return null;
            }
            return keyCol(t, e);
        },
        else => return null,
    }
}
pub const ExprSide = struct {
    t: *Table,
    name: []const u8,
    alias: ?[]const u8 = null,
    quals: ?[]const ChainQual = null,
    pub fn colAt(self: ExprSide, e: *sql.Expr) ?usize {
        if (self.quals) |q| {
            if (chainQualCol(self.t, q, e)) |c| return c;
        }
        return colOfSide(self.t, self.name, self.alias, e);
    }
};
pub fn rebindExprSide(alloc: std.mem.Allocator, e: *sql.Expr, side: ExprSide) ?*sql.Expr {
    const n = alloc.create(sql.Expr) catch return null;
    switch (e.*) {
        .column => |nm| {
            const ci = side.colAt(e) orelse return null;
            n.* = .{ .column_idx = .{ .idx = @intCast(ci), .name = nm } };
        },
        .column_idx => |c| {
            if (c.idx >= side.t.cols.len) return null;
            n.* = .{ .column_idx = c };
        },
        .int => |v| n.* = .{ .int = v },
        .float => |v| n.* = .{ .float = v },
        .string => |v| n.* = .{ .string = v },
        .null_lit => n.* = .null_lit,
        .binary => |b| {
            const l = rebindExprSide(alloc, b.lhs, side) orelse return null;
            const r = rebindExprSide(alloc, b.rhs, side) orelse return null;
            n.* = .{ .binary = .{ .op = b.op, .lhs = l, .rhs = r } };
        },
        .negate => |x| n.* = .{ .negate = rebindExprSide(alloc, x, side) orelse return null },
        .not => |x| n.* = .{ .not = rebindExprSide(alloc, x, side) orelse return null },
        .cast => |c| n.* = .{ .cast = .{
            .operand = rebindExprSide(alloc, c.operand, side) orelse return null,
            .type_name = c.type_name,
        } },
        .call => |c| {
            const args = alloc.alloc(*sql.Expr, c.args.len) catch return null;
            for (c.args, 0..) |x, i| args[i] = rebindExprSide(alloc, x, side) orelse return null;
            n.* = .{ .call = .{ .name = c.name, .args = args, .distinct = c.distinct, .star = c.star } };
        },
        .case_expr => |c| {
            const whens = alloc.alloc(sql.Case.When, c.whens.len) catch return null;
            for (c.whens, 0..) |w, i| {
                whens[i] = .{
                    .cond = rebindExprSide(alloc, w.cond, side) orelse return null,
                    .then = rebindExprSide(alloc, w.then, side) orelse return null,
                };
            }
            n.* = .{ .case_expr = .{
                .whens = whens,
                .else_expr = if (c.else_expr) |x| rebindExprSide(alloc, x, side) orelse return null else null,
            } };
        },
        .is_null => |x| n.* = .{ .is_null = .{
            .operand = rebindExprSide(alloc, x.operand, side) orelse return null,
            .negated = x.negated,
        } },
        .like => |x| n.* = .{ .like = .{
            .operand = rebindExprSide(alloc, x.operand, side) orelse return null,
            .pattern = rebindExprSide(alloc, x.pattern, side) orelse return null,
            .negated = x.negated,
        } },
        .in_list => |x| {
            const items = alloc.alloc(*sql.Expr, x.items.len) catch return null;
            for (x.items, 0..) |it, i| items[i] = rebindExprSide(alloc, it, side) orelse return null;
            n.* = .{ .in_list = .{
                .operand = rebindExprSide(alloc, x.operand, side) orelse return null,
                .items = items,
                .negated = x.negated,
            } };
        },
        .between => |x| n.* = .{ .between = .{
            .operand = rebindExprSide(alloc, x.operand, side) orelse return null,
            .low = rebindExprSide(alloc, x.low, side) orelse return null,
            .high = rebindExprSide(alloc, x.high, side) orelse return null,
            .negated = x.negated,
        } },
        else => return null,
    }
    return n;
}
pub fn rebindCombined(
    alloc: std.mem.Allocator,
    e: *sql.Expr,
    lside: ExprSide,
    rside: ExprSide,
    nl: usize,
) ?*sql.Expr {
    const n = alloc.create(sql.Expr) catch return null;
    switch (e.*) {
        .column => |nm| {
            if (lside.colAt(e)) |ci| {
                n.* = .{ .column_idx = .{ .idx = @intCast(ci), .name = nm } };
            } else if (rside.colAt(e)) |ci| {
                n.* = .{ .column_idx = .{ .idx = @intCast(nl + ci), .name = nm } };
            } else return null;
        },
        .column_idx => |c| {
            if (c.idx < nl) {
                n.* = .{ .column_idx = c };
            } else if (c.idx - nl < rside.t.cols.len) {
                n.* = .{ .column_idx = c };
            } else return null;
        },
        .int => |v| n.* = .{ .int = v },
        .float => |v| n.* = .{ .float = v },
        .string => |v| n.* = .{ .string = v },
        .null_lit => n.* = .null_lit,
        .binary => |b| {
            const l = rebindCombined(alloc, b.lhs, lside, rside, nl) orelse return null;
            const r = rebindCombined(alloc, b.rhs, lside, rside, nl) orelse return null;
            n.* = .{ .binary = .{ .op = b.op, .lhs = l, .rhs = r } };
        },
        .negate => |x| n.* = .{ .negate = rebindCombined(alloc, x, lside, rside, nl) orelse return null },
        .not => |x| n.* = .{ .not = rebindCombined(alloc, x, lside, rside, nl) orelse return null },
        .cast => |c| n.* = .{ .cast = .{
            .operand = rebindCombined(alloc, c.operand, lside, rside, nl) orelse return null,
            .type_name = c.type_name,
        } },
        .call => |c| {
            const args = alloc.alloc(*sql.Expr, c.args.len) catch return null;
            for (c.args, 0..) |x, i| {
                args[i] = rebindCombined(alloc, x, lside, rside, nl) orelse return null;
            }
            n.* = .{ .call = .{ .name = c.name, .args = args, .distinct = c.distinct, .star = c.star } };
        },
        .case_expr => |c| {
            const whens = alloc.alloc(sql.Case.When, c.whens.len) catch return null;
            for (c.whens, 0..) |w, i| {
                whens[i] = .{
                    .cond = rebindCombined(alloc, w.cond, lside, rside, nl) orelse return null,
                    .then = rebindCombined(alloc, w.then, lside, rside, nl) orelse return null,
                };
            }
            n.* = .{ .case_expr = .{
                .whens = whens,
                .else_expr = if (c.else_expr) |x| rebindCombined(alloc, x, lside, rside, nl) orelse return null else null,
            } };
        },
        .is_null => |x| n.* = .{ .is_null = .{
            .operand = rebindCombined(alloc, x.operand, lside, rside, nl) orelse return null,
            .negated = x.negated,
        } },
        .like => |x| n.* = .{ .like = .{
            .operand = rebindCombined(alloc, x.operand, lside, rside, nl) orelse return null,
            .pattern = rebindCombined(alloc, x.pattern, lside, rside, nl) orelse return null,
            .negated = x.negated,
        } },
        .in_list => |x| {
            const items = alloc.alloc(*sql.Expr, x.items.len) catch return null;
            for (x.items, 0..) |it, i| {
                items[i] = rebindCombined(alloc, it, lside, rside, nl) orelse return null;
            }
            n.* = .{ .in_list = .{
                .operand = rebindCombined(alloc, x.operand, lside, rside, nl) orelse return null,
                .items = items,
                .negated = x.negated,
            } };
        },
        .between => |x| n.* = .{ .between = .{
            .operand = rebindCombined(alloc, x.operand, lside, rside, nl) orelse return null,
            .low = rebindCombined(alloc, x.low, lside, rside, nl) orelse return null,
            .high = rebindCombined(alloc, x.high, lside, rside, nl) orelse return null,
            .negated = x.negated,
        } },
        else => return null,
    }
    return n;
}
pub const KeyDist = struct {
    vals: [48]KeyCnt = undefined,
    svals: [48][]const u8 = undefined,
    is_str: bool = false,
    is_float: bool = false,
    n: usize = 0,
    res_rows: f64 = 0,
    res_ndv: f64 = 1,
    rows: f64 = 0,
    min: i64 = 0,
    max: i64 = 0,
    kmin: u64 = 0,
    kmax: u64 = 0,
    members: [10]KeyMember = undefined,
    nm: usize = 0,
    valid: bool = false,
    scaled: bool = false,
};
pub fn scaleKeyDist(d: KeyDist, m: f64) KeyDist {
    var out = d;
    out.rows *= m;
    out.res_rows *= m;
    var i: usize = 0;
    while (i < out.n) : (i += 1) out.vals[i].c *= m;
    out.scaled = true;
    return out;
}
pub const OrSubq = struct {
    expr: *sql.Expr,
    set: *std.StringHashMap(void),
    has_null: bool,
    keys: []*sql.Expr = &.{},
    range_map: ?*std.StringHashMap(RangeBound) = null,
    range_keys: [2]?*sql.Expr = @splat(null),
    range_ops: [2]sql.BinOp = @splat(.ge),
    range_n: u8 = 0,
};
pub threadlocal var or_subq: ?[]const OrSubq = null;
pub fn appendKeyPart(list: *std.ArrayList(u8), v: Value, alloc: std.mem.Allocator) !bool {
    switch (v) {
        .text => |t| try list.appendSlice(alloc, t),
        .uint => |i| try list.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{d}", .{i})),
        .int => |i| {
            var b: [32]u8 = undefined;
            const x = std.fmt.bufPrint(&b, "{d}", .{i}) catch return false;
            try list.appendSlice(alloc, x);
        },
        .float => |f| {
            var b: [64]u8 = undefined;
            const x = std.fmt.bufPrint(&b, "{d}", .{f}) catch return false;
            try list.appendSlice(alloc, x);
        },
        .boolean => |x| try list.appendSlice(alloc, if (x) "true" else "false"),
        .null => return false,
    }
    return true;
}
pub threadlocal var eval_key_buf: std.ArrayList(u8) = .empty;
pub fn mixHash(h0: u64, v: u64) u64 {
    return (h0 ^ v) *% 1099511628211;
}
pub fn mixStr(h0: u64, s: []const u8) u64 {
    var h = h0;
    for (s) |b| h = mixHash(h, b);
    return h;
}
pub fn exprHash(e: *sql.Expr) u64 {
    var h: u64 = 0xcbf29ce484222325;
    switch (e.*) {
        .column => |n| {
            h = mixHash(h, 1);
            h = mixStr(h, n);
        },
        .column_idx => |c| {
            h = mixHash(h, 2);
            h = mixHash(h, c.idx);
        },
        .int => |v| {
            h = mixHash(h, 3);
            h = mixHash(h, @bitCast(v));
        },
        .row => |items| {
            h = mixHash(h, 90);
            for (items) |x| h = mixHash(h, exprHash(x));
        },
        .param => |x| {
            h = mixHash(h, 25);
            h = mixHash(h, x);
        },
        .prefix_op => |x| {
            h = mixHash(h, 30);
            h = mixStr(h, x.name);
            h = mixHash(h, exprHash(x.operand));
        },
        .scalar_sub => |x| {
            h = mixHash(h, 29);
            h = mixHash(h, selectHash(x.sub));
        },
        .field => |x| {
            h = mixHash(h, 28);
            h = mixHash(h, exprHash(x.base));
            h = mixStr(h, x.name);
        },
        .at_local => |x| {
            h = mixHash(h, 26);
            h = mixHash(h, exprHash(x.operand));
        },
        .at_zone => |x| {
            h = mixHash(h, 27);
            h = mixHash(h, exprHash(x.operand));
            h = mixHash(h, exprHash(x.zone));
        },
        .float => |v| {
            h = mixHash(h, 4);
            h = mixHash(h, @bitCast(v));
        },
        .string => |v| {
            h = mixHash(h, 5);
            h = mixStr(h, v);
        },
        .null_lit => h = mixHash(h, 6),
        .star => h = mixHash(h, 7),
        .star_table => |q| {
            h = mixHash(h, 8);
            h = mixStr(h, q);
        },
        .binary => |b| {
            h = mixHash(h, 8);
            h = mixHash(h, @backingInt(b.op));
            h = mixHash(h, exprHash(b.lhs));
            h = mixHash(h, exprHash(b.rhs));
        },
        .negate => |x| {
            h = mixHash(h, 9);
            h = mixHash(h, exprHash(x));
        },
        .subscript => |x| {
            h = mixHash(h, 21);
            h = mixHash(h, exprHash(x.operand));
            h = mixHash(h, exprHash(x.index));
        },
        .window => |w| {
            h = mixHash(h, 23);
            h = mixStr(h, w.name);
            for (w.args) |a| h = mixHash(h, exprHash(a));
        },
        .ordered_agg => |w| {
            h = mixHash(h, 24);
            h = mixHash(h, exprHash(w.arg));
        },
        .json_get => |x| {
            h = mixHash(h, 22);
            h = mixHash(h, exprHash(x.operand));
            h = mixHash(h, exprHash(x.key));
            h = mixHash(h, if (x.as_text) @as(u64, 1) else 0);
        },
        .bitnot => |x| {
            h = mixHash(h, 20);
            h = mixHash(h, exprHash(x));
        },
        .not => |x| {
            h = mixHash(h, 10);
            h = mixHash(h, exprHash(x));
        },
        .is_null => |x| {
            h = mixHash(h, 11);
            h = mixHash(h, if (x.negated) 1 else 0);
            h = mixHash(h, exprHash(x.operand));
        },
        .like => |x| {
            h = mixHash(h, 12);
            h = mixHash(h, if (x.negated) 1 else 0);
            h = mixHash(h, exprHash(x.operand));
            h = mixHash(h, exprHash(x.pattern));
        },
        .in_list => |x| {
            h = mixHash(h, 13);
            h = mixHash(h, if (x.negated) 1 else 0);
            h = mixHash(h, exprHash(x.operand));
            for (x.items) |it| h = mixHash(h, exprHash(it));
        },
        .between => |x| {
            h = mixHash(h, 14);
            h = mixHash(h, if (x.negated) 1 else 0);
            h = mixHash(h, exprHash(x.operand));
            h = mixHash(h, exprHash(x.low));
            h = mixHash(h, exprHash(x.high));
        },
        .in_subquery => |x| {
            h = mixHash(h, 15);
            h = mixHash(h, if (x.negated) 1 else 0);
            h = mixHash(h, exprHash(x.operand));
            h = mixHash(h, selectHash(x.sub));
        },
        .exists => |x| {
            h = mixHash(h, 16);
            h = mixHash(h, if (x.negated) 1 else 0);
            h = mixHash(h, selectHash(x.sub));
        },
        .cast => |x| {
            h = mixHash(h, 17);
            h = mixStr(h, x.type_name);
            h = mixHash(h, exprHash(x.operand));
        },
        .call => |c| {
            h = mixHash(h, 18);
            h = mixStr(h, c.name);
            for (c.args) |a| h = mixHash(h, exprHash(a));
        },
        .case_expr => |c| {
            h = mixHash(h, 19);
            for (c.whens) |w| {
                h = mixHash(h, exprHash(w.cond));
                h = mixHash(h, exprHash(w.then));
            }
            if (c.else_expr) |x| h = mixHash(h, exprHash(x));
        },
    }
    return h;
}
pub fn collectSelectTables(sel: *sql.Select, list: *std.ArrayList([]const u8), alloc: std.mem.Allocator) void {
    if (sel.from) |f| {
        switch (f) {
            .table => |n| list.append(alloc, n) catch {},
            .subquery => |sq| collectSelectTables(sq, list, alloc),
            .function => {},
            .values => {},
        }
    }
    if (sel.join) |j| list.append(alloc, j.table) catch {};
    for (sel.more_joins) |j| list.append(alloc, j.table) catch {};
}
pub fn exprBytesOf(e: *sql.Expr) usize {
    var n: usize = 24;
    switch (e.*) {
        .column => |x| n += x.len,
        .column_idx => |c| n += c.name.len,
        .string => |x| n += x.len,
        .star_table => |q| n += q.len,
        .binary => |b| n += exprBytesOf(b.lhs) + exprBytesOf(b.rhs),
        .negate => |x| n += exprBytesOf(x),
        .not => |x| n += exprBytesOf(x),
        .is_null => |x| n += exprBytesOf(x.operand),
        .like => |x| n += exprBytesOf(x.operand) + exprBytesOf(x.pattern),
        .in_list => |x| {
            n += exprBytesOf(x.operand);
            for (x.items) |it| n += exprBytesOf(it);
        },
        .between => |x| n += exprBytesOf(x.operand) + exprBytesOf(x.low) + exprBytesOf(x.high),
        .cast => |x| n += exprBytesOf(x.operand) + x.type_name.len,
        .call => |c| {
            n += c.name.len;
            for (c.args) |a| n += exprBytesOf(a);
        },
        .case_expr => |c| {
            for (c.whens) |w| n += exprBytesOf(w.cond) + exprBytesOf(w.then);
            if (c.else_expr) |x| n += exprBytesOf(x);
        },
        .in_subquery => |x| n += exprBytesOf(x.operand),
        else => {},
    }
    return n;
}
pub fn selectHash(s: *sql.Select) u64 {
    var h: u64 = 0x9e3779b97f4a7c15;
    if (s.from) |f| {
        switch (f) {
            .table => |n| {
                h = mixHash(h, 1);
                h = mixStr(h, n);
            },
            .subquery => |sub| {
                h = mixHash(h, 2);
                h = mixHash(h, selectHash(sub));
            },
            .function => |fnf| {
                h = mixHash(h, 3);
                h = mixStr(h, fnf.name);
            },
            .values => h = mixHash(h, 9),
        }
    }
    for (s.items) |it| h = mixHash(h, exprHash(it.expr));
    if (s.where) |w| h = mixHash(h, exprHash(w));
    return h;
}
pub fn regexNeedsVm(pat: []const u8) bool {
    for (pat) |ch| switch (ch) {
        '(', ')', '[', ']', '\\', '{', '}', '|', '+', '?' => return true,
        else => {},
    };
    return false;
}
pub fn regexIsMatch(alloc: std.mem.Allocator, hay: []const u8, pat: []const u8) bool {
    const r = regex_mod.replace(alloc, hay, pat, "") catch return false;
    if (r) |x| {
        alloc.free(x);
        return true;
    }
    return false;
}
pub fn regexMatch(alloc: std.mem.Allocator, hay: []const u8, pat: []const u8) bool {
    if (std.mem.indexOfScalar(u8, pat, '|') != null and std.mem.indexOfScalar(u8, pat, '[') == null) {
        var alts = std.ArrayList([]const u8).empty;
        defer {
            for (alts.items) |x| alloc.free(x);
            alts.deinit(alloc);
        }
        collectSimilar(alloc, pat, &alts, 0) catch return false;
        if (alts.items.len > 1) {
            for (alts.items) |alt| if (regexIsMatch(alloc, hay, alt)) return true;
            return false;
        }
    }
    if (std.mem.indexOf(u8, pat, "[[") != null or std.mem.indexOf(u8, pat, "\\d") != null or std.mem.indexOf(u8, pat, "\\D") != null or
        std.mem.indexOf(u8, pat, "\\w") != null or std.mem.indexOf(u8, pat, "\\W") != null or std.mem.indexOf(u8, pat, "\\s") != null or std.mem.indexOf(u8, pat, "\\S") != null)
        return simpleRegex(alloc, .{ .text = hay }, .{ .text = pat });
    if (regexNeedsVm(pat)) return regexIsMatch(alloc, hay, pat);
    return simpleRegex(alloc, .{ .text = hay }, .{ .text = pat });
}
pub fn similarRegex(alloc: std.mem.Allocator, pat: []const u8) ![]u8 {
    var b = std.ArrayList(u8).empty;
    errdefer b.deinit(alloc);
    try b.append(alloc, '^');
    var i: usize = 0;
    while (i < pat.len) : (i += 1) {
        const ch = pat[i];
        switch (ch) {
            '%' => try b.appendSlice(alloc, ".*"),
            '_' => try b.append(alloc, '.'),
            '\\' => {
                if (i + 1 < pat.len) {
                    i += 1;
                    try b.append(alloc, '\\');
                    try b.append(alloc, pat[i]);
                } else try b.appendSlice(alloc, "\\\\");
            },
            '(', ')', '[', ']', '*', '+', '?' => try b.append(alloc, ch),
            '.', '^', '$', '{', '}', '|' => {
                try b.append(alloc, '\\');
                try b.append(alloc, ch);
            },
            else => try b.append(alloc, ch),
        }
    }
    try b.append(alloc, '$');
    return b.toOwnedSlice(alloc);
}
pub fn collectSimilar(alloc: std.mem.Allocator, pat: []const u8, out: *std.ArrayList([]const u8), depth: usize) !void {
    if (depth > 8 or out.items.len >= 64) return;
    // top-level alternation
    var i: usize = 0;
    var d: usize = 0;
    var started = false;
    var start: usize = 0;
    while (i < pat.len) : (i += 1) {
        const ch = pat[i];
        if (ch == '\\') {
            i += 1;
            continue;
        }
        if (ch == '(') d += 1 else if (ch == ')') d -= 1 else if (ch == '|' and d == 0) {
            if (!started) {
                started = true;
                start = 0;
            }
            try collectSimilar(alloc, pat[start..i], out, depth + 1);
            start = i + 1;
        }
    }
    if (started) {
        try collectSimilar(alloc, pat[start..], out, depth + 1);
        return;
    }
    // find first group containing top-level '|'
    i = 0;
    while (i < pat.len) : (i += 1) {
        if (pat[i] == '\\') {
            i += 1;
            continue;
        }
        if (pat[i] != '(') continue;
        var j = i + 1;
        var gd: usize = 1;
        var has_alt = false;
        while (j < pat.len and gd > 0) : (j += 1) {
            const ch = pat[j];
            if (ch == '\\') {
                j += 1;
                continue;
            }
            if (ch == '(') gd += 1 else if (ch == ')') {
                gd -= 1;
                if (gd == 0) break;
            } else if (ch == '|' and gd == 1) has_alt = true;
        }
        if (!has_alt or gd != 0) continue;
        const inner = pat[i + 1 .. j];
        var k: usize = 0;
        var sd: usize = 0;
        var st: usize = 0;
        while (k <= inner.len) : (k += 1) {
            const at_end = k == inner.len;
            if (!at_end and inner[k] == '\\') {
                k += 1;
                continue;
            }
            if (!at_end and inner[k] == '(') sd += 1;
            if (!at_end and inner[k] == ')') sd -= 1;
            if (at_end or (inner[k] == '|' and sd == 0)) {
                const np = try std.fmt.allocPrint(alloc, "{s}{s}{s}", .{ pat[0..i], inner[st..k], pat[j + 1 ..] });
                defer alloc.free(np);
                try collectSimilar(alloc, np, out, depth + 1);
                st = k + 1;
            }
        }
        return;
    }
    try out.append(alloc, try alloc.dupe(u8, pat));
}
pub fn similarMatch(alloc: std.mem.Allocator, text: []const u8, pat: []const u8) bool {
    var alts = std.ArrayList([]const u8).empty;
    defer {
        for (alts.items) |x| alloc.free(x);
        alts.deinit(alloc);
    }
    collectSimilar(alloc, pat, &alts, 0) catch return false;
    for (alts.items) |alt| {
        const rx = similarRegex(alloc, alt) catch continue;
        defer alloc.free(rx);
        if (regexIsMatch(alloc, text, rx)) return true;
    }
    return false;
}
pub fn regexMatchValues(a: Value, b: Value) bool {
    var ba: [64]u8 = undefined;
    var bb: [64]u8 = undefined;
    const hay = switch (a) {
        .text => |t| t,
        .int => |i| std.fmt.bufPrint(&ba, "{d}", .{i}) catch return false,
        .uint => |i| std.fmt.bufPrint(&ba, "{d}", .{i}) catch return false,
        .float => |f| std.fmt.bufPrint(&ba, "{d}", .{f}) catch return false,
        .boolean => |x| if (x) "true" else "false",
        .null => return false,
    };
    const pat = switch (b) {
        .text => |t| t,
        .int => |i| std.fmt.bufPrint(&bb, "{d}", .{i}) catch return false,
        .uint => |i| std.fmt.bufPrint(&bb, "{d}", .{i}) catch return false,
        .float => |f| std.fmt.bufPrint(&bb, "{d}", .{f}) catch return false,
        .boolean => |x| if (x) "true" else "false",
        .null => return false,
    };
    return regexMatch(std.heap.page_allocator, hay, pat);
}
pub fn numericKeyAt(ct: *columnar.Table, ci: usize, row: usize) ?i64 {
    if (ci >= ct.data.len) return null;
    return switch (ct.data[ci]) {
        .ints => |v| if (row < v.len) v[row] else null,
        .floats => |v| if (row < v.len) f64Key(v[row]) else null,
        else => null,
    };
}
pub fn f64Key(x: f64) i64 {
    const xz: f64 = if (x == 0.0) 0.0 else x;
    const bits: u64 = @bitCast(xz);
    const mask: u64 = if (bits & (1 << 63) != 0) 0xFFFF_FFFF_FFFF_FFFF else 0x8000_0000_0000_0000;
    return @bitCast(bits ^ mask);
}
pub fn f64FromKey(k: i64) f64 {
    const bits: u64 = @bitCast(k);
    const mask: u64 = if (bits & (1 << 63) != 0) 0x8000_0000_0000_0000 else 0xFFFF_FFFF_FFFF_FFFF;
    const orig: u64 = bits ^ mask;
    return @bitCast(orig);
}
pub fn distStrKey(s: []const u8) u64 {
    var h: u64 = 0;
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        const b: u64 = if (i < s.len) s[i] else 0;
        h = (h << 8) | b;
    }
    return h;
}
pub fn keyDistKnows(d: KeyDist, t: []const u8, c: usize) bool {
    for (d.members[0..d.nm]) |m| {
        if (m.c == c and std.ascii.eqlIgnoreCase(m.t, t)) return true;
    }
    return false;
}
pub fn colOfSide(t: *Table, tname: []const u8, alias: ?[]const u8, e: *sql.Expr) ?usize {
    switch (e.*) {
        .column => |n| {
            if (std.mem.lastIndexOfScalar(u8, n, '.')) |dot| {
                const q = n[0..dot];
                if (std.mem.startsWith(u8, tname, "__join_")) return findColSlice(t.cols, n);
                const qb = if (std.mem.lastIndexOfScalar(u8, q, '.')) |d| q[d + 1 ..] else q;
                const ok = std.ascii.eqlIgnoreCase(q, tname) or std.ascii.eqlIgnoreCase(qb, tname) or
                    std.ascii.eqlIgnoreCase(q, Engine.stripSchema(tname)) or std.ascii.eqlIgnoreCase(qb, Engine.stripSchema(tname)) or
                    (alias != null and (std.ascii.eqlIgnoreCase(q, alias.?) or std.ascii.eqlIgnoreCase(qb, alias.?)));
                if (!ok) return null;
                return findCol(t, n[dot + 1 ..]);
            }
            return findCol(t, n);
        },
        .column_idx => |c| if (c.idx < t.cols.len) return c.idx else return null,
        .subscript => |x| return colOfSide(t, tname, alias, x.operand),
        else => return null,
    }
}
pub fn keyColOfJoin(t: *Table, tname: []const u8, alias: ?[]const u8, on: *sql.Expr) ?usize {
    if (on.* != .binary) return null;
    return colOfSide(t, tname, alias, on.binary.lhs) orelse colOfSide(t, tname, alias, on.binary.rhs);
}
pub fn joinKeyDist(l: KeyDist, r: KeyDist) KeyDist {
    var out = KeyDist{};
    if (!l.valid or !r.valid) return out;
    if (l.is_str != r.is_str) return out;
    out.is_str = l.is_str;
    out.is_float = l.is_float;
    out.scaled = l.scaled or r.scaled;
    const llo: f64 = if (l.is_str) @floatFromInt(l.kmin) else if (l.is_float) f64FromKey(l.min) else @floatFromInt(l.min);
    const lhi: f64 = if (l.is_str) @floatFromInt(l.kmax) else if (l.is_float) f64FromKey(l.max) else @floatFromInt(l.max);
    const rlo: f64 = if (r.is_str) @floatFromInt(r.kmin) else if (r.is_float) f64FromKey(r.min) else @floatFromInt(r.min);
    const rhi: f64 = if (r.is_str) @floatFromInt(r.kmax) else if (r.is_float) f64FromKey(r.max) else @floatFromInt(r.max);
    const sl = lhi - llo + 1.0;
    const sr = rhi - rlo + 1.0;
    const lo = @max(llo, rlo);
    const hi = @min(lhi, rhi);
    const ov = @max(hi - lo + 1.0, 0.0);
    const domain = @min(ov / @max(@min(sl, sr), 1.0), 1.0);
    out.min = @intFromFloat(lo);
    out.max = @intFromFloat(hi);
    out.kmin = @intFromFloat(lo);
    out.kmax = @intFromFloat(hi);
    out.valid = true;
    if (domain <= 0) {
        out.rows = 0;
        return out;
    }
    var pairs: f64 = 0;
    var i: usize = 0;
    while (i < l.n) : (i += 1) {
        const lv = if (l.is_str) l.svals[i] else "";
        const lk: f64 = if (l.is_str) @floatFromInt(distStrKey(lv)) else @floatFromInt(l.vals[i].v);
        var cr: f64 = 0;
        var j: usize = 0;
        while (j < r.n) : (j += 1) {
            if (l.is_str) {
                if (std.mem.eql(u8, lv, r.svals[j])) {
                    cr = r.vals[j].c;
                    break;
                }
            } else if (l.vals[i].v == r.vals[j].v) {
                cr = r.vals[j].c;
                break;
            }
        }
        if (cr == 0 and lk >= rlo and lk <= rhi and r.res_ndv > 0) cr = r.res_rows / r.res_ndv;
        const pr = l.vals[i].c * cr;
        if (pr > 0) {
            pairs += pr;
            if (out.n < out.vals.len) {
                out.vals[out.n] = .{ .v = l.vals[i].v, .c = pr };
                out.svals[out.n] = lv;
                out.n += 1;
            }
        }
    }
    i = 0;
    while (i < r.n) : (i += 1) {
        const rv = if (r.is_str) r.svals[i] else "";
        const rk: f64 = if (r.is_str) @floatFromInt(distStrKey(rv)) else @floatFromInt(r.vals[i].v);
        var in_l = false;
        var j: usize = 0;
        while (j < l.n) : (j += 1) {
            if (l.is_str) {
                if (std.mem.eql(u8, rv, l.svals[j])) {
                    in_l = true;
                    break;
                }
            } else if (r.vals[i].v == l.vals[j].v) {
                in_l = true;
                break;
            }
        }
        if (in_l or rk < llo or rk > lhi or l.res_ndv <= 0) continue;
        const cl = l.res_rows / l.res_ndv;
        const pr = cl * r.vals[i].c;
        if (pr > 0) {
            pairs += pr;
            if (out.n < out.vals.len) {
                out.vals[out.n] = .{ .v = r.vals[i].v, .c = pr };
                out.svals[out.n] = rv;
                out.n += 1;
            }
        }
    }
    pairs += l.res_rows * r.res_rows * domain / @max(l.res_ndv, r.res_ndv);
    out.rows = pairs;
    var explicit_sum: f64 = 0;
    for (out.vals[0..out.n]) |e| explicit_sum += e.c;
    out.res_rows = @max(pairs - explicit_sum, 0.0);
    out.res_ndv = @max(@min(l.res_ndv, r.res_ndv), 1.0);
    for (l.members[0..l.nm]) |m| {
        if (out.nm < out.members.len) {
            out.members[out.nm] = m;
            out.nm += 1;
        }
    }
    for (r.members[0..r.nm]) |m| {
        if (out.nm < out.members.len) {
            out.members[out.nm] = m;
            out.nm += 1;
        }
    }
    return out;
}
pub const ColStat = struct {
    ndv: usize = 0,
    nulls: usize = 0,
    min: i64 = 0,
    max: i64 = 0,
    mcv: []McvEntry = &.{},
    hist: []i64 = &.{},
    hist_ndv: []u32 = &.{},
    hist_lo: []i64 = &.{},
    hist_hi: []i64 = &.{},
    mcv_mass: f64 = 0,
    mcv_str: []McvStr = &.{},
    mcv_str_mass: f64 = 0,
    hist_str: [][]u8 = &.{},
    hist_str_ndv: []u32 = &.{},
    hist_str_lo: [][]u8 = &.{},
    hist_str_hi: [][]u8 = &.{},
    dict: []DictEntry = &.{},
    dict_sampled: bool = false,
    dict_sample_rows: usize = 0,
    rows_nonnull: usize = 0,
    res_min: []u8 = &.{},
    res_max: []u8 = &.{},
    res_hist: [][]u8 = &.{},
    res_hist_ndv: []u32 = &.{},
    res_hist_mass: []u32 = &.{},
    res_sub: [][]u8 = &.{},
    res_sub_mass: []u32 = &.{},
    res_sub_ndv: []u32 = &.{},
    res_sub_cum: []u32 = &.{},
    res_cdf_vals: [][]u8 = &.{},
    res_cdf_cum: []u32 = &.{},
    min_str: []u8 = &.{},
    max_str: []u8 = &.{},
    ngram: []NgramStat = &.{},
    suf: []SuffixStat = &.{},
};
pub const COST_SCAN_ROW_NS: f64 = 4.6;
pub const COST_COMPACT_ROW_NS: f64 = 79.0;
pub const COST_TOMB_FACTOR: f64 = 4.0;
pub const seg_rows: usize = 8192;
pub const SpinLock = struct {
    flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    pub fn lock(self: *SpinLock) void {
        while (self.flag.swap(true, .acquire)) std.atomic.spinLoopHint();
    }
    pub fn unlock(self: *SpinLock) void {
        self.flag.store(false, .release);
    }
};
pub threadlocal var tls_txn: ?*TxnCtx = null;
pub threadlocal var tls_agg_exprs: []const *sql.Expr = &.{};
pub threadlocal var tls_temp_tables: ?std.StringHashMap(*Table) = null;
pub const Cursor = struct {
    text: []const u8,
    table: []const u8 = "",
    cols: [][]const u8,
    rows: [][]Value,
    pos: usize = 0,
    pub fn deinit(self: *Cursor, gpa: std.mem.Allocator) void {
        gpa.free(self.text);
        if (self.table.len > 0) gpa.free(self.table);
        for (self.cols) |c| {
            gpa.free(c);
        }
        if (self.cols.len > 0) gpa.free(self.cols);
        for (self.rows) |r| {
            for (r) |v| if (v == .text) gpa.free(v.text);
            if (r.len > 0) gpa.free(r);
        }
        if (self.rows.len > 0) gpa.free(self.rows);
    }
};
pub threadlocal var tls_cursors: ?std.StringHashMap(Cursor) = null;
pub threadlocal var tls_force_row: bool = false;
pub threadlocal var tls_sqlfn_depth: usize = 0;
pub threadlocal var tls_coll: u8 = 1;
pub threadlocal var tls_params: ?[]Value = null;
pub threadlocal var tls_row_arg: ?[]Value = null;
pub threadlocal var tls_row_arg_cols: []Column = &.{};
pub threadlocal var tls_outer_row: ?[]Value = null;
pub threadlocal var tls_outer_cols: []Column = &.{};
pub threadlocal var tls_maintenance: bool = false;
pub threadlocal var tls_notice_store: [16][512]u8 = undefined;
pub threadlocal var tls_notice_slices: [16][]const u8 = undefined;
pub threadlocal var tls_notice_detail_store: [16][2048]u8 = undefined;
pub threadlocal var tls_notice_detail: [16][]const u8 = undefined;
pub threadlocal var tls_notice_hint_store: [16][2048]u8 = undefined;
pub threadlocal var tls_notice_hint: [16][]const u8 = undefined;
pub threadlocal var tls_notice_warn: [16]bool = undefined;
pub threadlocal var tls_notice_pre: [16]bool = undefined;
pub threadlocal var tls_notice_info: [16]bool = undefined;
pub threadlocal var tls_notice_n: usize = 0;
/// PostgreSQL float output drops the trailing ".0" (a float8 3.0 prints "3");
/// the ClickHouse-style local CLI (`zhdb run`) keeps it for its legacy corpus.
pub threadlocal var pg_float_style: bool = false;
pub fn setPgFloatStyle(v: bool) void {
    pg_float_style = v;
}
pub fn noticeIsWarning(i: usize) bool {
    if (i >= tls_notice_n) return false;
    return tls_notice_warn[i];
}
pub fn noticeIsPre(i: usize) bool {
    if (i >= tls_notice_n) return false;
    return tls_notice_pre[i];
}
pub fn noticeIsInfo(i: usize) bool {
    if (i >= tls_notice_n) return false;
    return tls_notice_info[i];
}
pub fn pushInfo(msg: []const u8) void {
    if (tls_notice_n >= tls_notice_slices.len) return;
    const i = tls_notice_n;
    const n = @min(msg.len, tls_notice_store[i].len);
    @memcpy(tls_notice_store[i][0..n], msg[0..n]);
    tls_notice_slices[i] = tls_notice_store[i][0..n];
    tls_notice_detail[i] = "";
    tls_notice_hint[i] = "";
    tls_notice_warn[i] = false;
    tls_notice_info[i] = true;
    tls_notice_n += 1;
}
pub fn noticeDetail(i: usize) []const u8 {
    if (i >= tls_notice_n) return "";
    return tls_notice_detail[i];
}
pub fn noticeHint(i: usize) []const u8 {
    if (i >= tls_notice_n) return "";
    return tls_notice_hint[i];
}
pub fn clearNotices() void {
    tls_notice_n = 0;
}
pub fn noticeCount() usize {
    return tls_notice_n;
}
pub fn noticeAt(i: usize) []const u8 {
    if (i >= tls_notice_n) return "";
    return tls_notice_slices[i];
}
pub fn pushNotice(comptime fmt: []const u8, args: anytype) void {
    if (tls_notice_n >= tls_notice_slices.len) return;
    const s = std.fmt.bufPrint(&tls_notice_store[tls_notice_n], fmt, args) catch return;
    tls_notice_slices[tls_notice_n] = s;
    tls_notice_detail[tls_notice_n] = "";
    tls_notice_hint[tls_notice_n] = "";
    tls_notice_warn[tls_notice_n] = false;
    tls_notice_info[tls_notice_n] = false;
    tls_notice_pre[tls_notice_n] = false;
    tls_notice_n += 1;
}
pub fn pushPreNoticeMsg(msg: []const u8) void {
    if (tls_notice_n >= tls_notice_slices.len) return;
    const n = @min(msg.len, tls_notice_store[tls_notice_n].len);
    @memcpy(tls_notice_store[tls_notice_n][0..n], msg[0..n]);
    tls_notice_slices[tls_notice_n] = tls_notice_store[tls_notice_n][0..n];
    tls_notice_detail[tls_notice_n] = "";
    tls_notice_hint[tls_notice_n] = "";
    tls_notice_warn[tls_notice_n] = false;
    tls_notice_info[tls_notice_n] = false;
    tls_notice_pre[tls_notice_n] = true;
    tls_notice_n += 1;
}
pub fn pushNoticeDetail(comptime msg: []const u8, detail: []const u8) void {
    if (tls_notice_n >= tls_notice_slices.len) return;
    const i = tls_notice_n;
    tls_notice_slices[i] = msg;
    const dl: usize = @min(detail.len, tls_notice_detail_store[i].len);
    @memcpy(tls_notice_detail_store[i][0..dl], detail[0..dl]);
    tls_notice_detail[i] = tls_notice_detail_store[i][0..dl];
    tls_notice_hint[i] = "";
    tls_notice_warn[i] = false;
    tls_notice_info[i] = false;
    tls_notice_pre[i] = false;
    tls_notice_n += 1;
}
pub fn pushWarning(msg: []const u8, detail: []const u8, hint: []const u8) void {
    if (tls_notice_n >= tls_notice_slices.len) return;
    const i = tls_notice_n;
    tls_notice_slices[i] = msg;
    const dl: usize = @min(detail.len, tls_notice_detail_store[i].len);
    @memcpy(tls_notice_detail_store[i][0..dl], detail[0..dl]);
    tls_notice_detail[i] = tls_notice_detail_store[i][0..dl];
    const hl: usize = @min(hint.len, tls_notice_hint_store[i].len);
    @memcpy(tls_notice_hint_store[i][0..hl], hint[0..hl]);
    tls_notice_hint[i] = tls_notice_hint_store[i][0..hl];
    tls_notice_warn[i] = true;
    tls_notice_info[i] = false;
    tls_notice_pre[i] = false;
    tls_notice_n += 1;
}
pub threadlocal var tls_temp_columnar: ?std.StringHashMap(*columnar.Table) = null;
pub const StmtState = struct {
    sets: std.ArrayList(SubqSet) = .empty,
    exists: std.ArrayList(SubqExists) = .empty,
    corr: std.ArrayList(CorrPlan) = .empty,
};
pub threadlocal var tls_state_storage: StmtState = .{};
pub fn stmtState() *StmtState {
    return &tls_state_storage;
}
pub threadlocal var tls_join_seq: usize = 0;
pub threadlocal var tls_kept_join: ?[]const u8 = null;
pub threadlocal var tls_diag_buf: [512]u8 = undefined;
pub threadlocal var tls_diag_len: usize = 0;
pub fn setDiag(comptime fmt: []const u8, args: anytype) void {
    tls_diag_len = (std.fmt.bufPrint(&tls_diag_buf, fmt, args) catch return).len;
}
pub fn diagMessage() ?[]const u8 {
    return if (tls_diag_len > 0) tls_diag_buf[0..tls_diag_len] else null;
}
/// Map an engine error to the SQLSTATE a PostgreSQL client expects. The wire
/// layer used to report every engine failure as `42000`, which breaks ORM and
/// driver error handling. Error tags are authoritative; diagnostics are used
/// only for the generic `RawDdlError` tag, which covers many DDL failures.
pub fn sqlStateFor(e: anyerror) []const u8 {
    const name = @errorName(e);
    const by_error = [_]struct { []const u8, []const u8 }{
        .{ "DivisionByZero", "22012" },         .{ "StepZero", "22012" },
        .{ "DuplicateKey", "23505" },           .{ "TableNotFound", "42P01" },
        .{ "UnknownColumn", "42703" },          .{ "TableExists", "42P07" },
        .{ "SyntaxError", "42601" },            .{ "InvalidIdentifier", "42601" },
        .{ "ValueTooLong", "22001" },           .{ "ChannelNameTooLong", "22001" },
        .{ "EncryptedPasswordTooLong", "22001" }, .{ "OidOutOfRange", "22003" },
        .{ "IntOutOfRange", "22003" },          .{ "SmallintOutOfRange", "22003" },
        .{ "IntegerOutOfRange", "22003" },      .{ "BigintOutOfRange", "22003" },
        .{ "InvalidFloatOverflow", "22003" },   .{ "NumericOverflow", "22003" },
        .{ "MoneyOutOfRange", "22003" },        .{ "UuidOutOfRange", "22003" },
        .{ "PgLsnOutOfRange", "22003" },        .{ "InvalidInt", "22P02" },
        .{ "InvalidNumeric", "22P02" },         .{ "InvalidBoolean", "22P02" },
        .{ "InvalidMoney", "22P02" },           .{ "InvalidUuid", "22P02" },
        .{ "InvalidPgLsn", "22P02" },           .{ "InvalidTime", "22P02" },
        .{ "InvalidTimetz", "22P02" },          .{ "InvalidMacaddr", "22P02" },
        .{ "InvalidMacaddr8", "22P02" },        .{ "InvalidLseg", "22P02" },
        .{ "InvalidPath", "22P02" },            .{ "InvalidLine", "22P02" },
        .{ "InvalidLineSpec", "22P02" },        .{ "InvalidCircle", "22P02" },
        .{ "InvalidPoint", "22P02" },           .{ "JsonInvalid", "22P02" },
        .{ "JsonUnsupportedUnicode", "22P02" }, .{ "JsonpathUnsupportedUnicode", "22P02" },
        .{ "TimeOutOfRange", "22008" },         .{ "UuidIntervalInfinite", "22008" },
        .{ "ExtractUnitError", "22008" },       .{ "TimeOperatorNotUnique", "42725" },
        .{ "ParamType", "42804" },              .{ "NotAnIntColumn", "42804" },
        .{ "TableColumnMismatch", "42804" },    .{ "UngroupedColumn", "42803" },
        .{ "WrongParamCount", "07001" },        .{ "UnknownType", "42704" },
        .{ "RoleNotFound", "42704" },           .{ "RoleExists", "42710" },
        .{ "PreparedExists", "42P05" },         .{ "PreparedNotFound", "26000" },
        .{ "CursorExists", "42P03" },           .{ "CursorNotFound", "34000" },
        .{ "SecurityLabelUnavailable", "0A000" }, .{ "Unsupported", "0A000" },
        .{ "UnsupportedJoin", "0A000" },        .{ "CorrelatedSubquery", "0A000" },
        .{ "SerializationFailure", "40001" },   .{ "StackDepthExceeded", "54001" },
        .{ "TooManyColumns", "54011" },         .{ "OutOfMemory", "53200" },
        .{ "FileNotFound", "58P01" },           .{ "PglzDecompressFailed", "XX000" },
        .{ "InvalidChannelName", "22023" },     .{ "InvalidSizeUnit", "22023" },
        .{ "NormalizeForm", "22023" },          .{ "JsonpathInvalid", "22023" },
        .{ "InvalidPasswordSetting", "22023" }, .{ "InvalidSize", "22P02" },
        .{ "InvalidUnicodeEscape", "22025" },   .{ "InvalidOid", "38P00" },
    };
    for (by_error) |m| {
        if (std.mem.eql(u8, name, m[0])) return m[1];
    }
    const msg = diagMessage() orelse return "42000";
    const by_msg = [_]struct { []const u8, []const u8 }{
        .{ "null value in column", "23502" },
        .{ "check constraint", "23514" },
        .{ "foreign key", "23503" },
        .{ "duplicate key value", "23505" },
        .{ "permission denied", "42501" },
        // More specific patterns must precede the generic "does not exist".
        .{ "operator does not exist", "42883" },
        .{ "function does not exist", "42883" },
        .{ "does not exist", "42P01" },
        .{ "cannot cast", "42846" },
        .{ "unsupported", "0A000" },
        .{ "not implemented", "0A000" },
    };
    for (by_msg) |m| {
        if (std.mem.indexOf(u8, msg, m[0]) != null) return m[1];
    }
    return "42000";
}
pub threadlocal var pgtn_buf: [64]u8 = undefined;
pub fn pgTypeNameOf(type_name: []const u8) []const u8 {
    const buf = &pgtn_buf;
    const n = @min(type_name.len, buf.len);
    var base: []const u8 = std.ascii.lowerString(buf[0..n], type_name[0..n]);
    if (std.mem.indexOfScalar(u8, base, '(')) |p| base = std.mem.trimEnd(u8, base[0..p], " ");
    if (std.mem.endsWith(u8, base, "[]")) base = std.mem.trimEnd(u8, base[0 .. base.len - 2], " ");
    if (std.mem.eql(u8, base, "int") or std.mem.eql(u8, base, "int4") or std.mem.eql(u8, base, "integer") or std.mem.eql(u8, base, "serial") or std.mem.eql(u8, base, "serial4")) return "integer";
    if (std.mem.eql(u8, base, "int2") or std.mem.eql(u8, base, "smallint") or std.mem.eql(u8, base, "smallserial") or std.mem.eql(u8, base, "serial2")) return "smallint";
    if (std.mem.eql(u8, base, "int8") or std.mem.eql(u8, base, "bigint") or std.mem.eql(u8, base, "bigserial") or std.mem.eql(u8, base, "serial8")) return "bigint";
    if (std.mem.eql(u8, base, "float4") or std.mem.eql(u8, base, "real")) return "real";
    if (std.mem.eql(u8, base, "float8") or std.mem.eql(u8, base, "float") or std.mem.eql(u8, base, "double")) return "double precision";
    if (std.mem.eql(u8, base, "bool") or std.mem.eql(u8, base, "boolean")) return "boolean";
    if (std.mem.startsWith(u8, base, "varchar") or std.mem.startsWith(u8, base, "character varying")) return "character varying";
    if (std.mem.startsWith(u8, base, "char") or std.mem.startsWith(u8, base, "character")) return "character";
    if (std.mem.startsWith(u8, base, "numeric") or std.mem.startsWith(u8, base, "decimal")) return "numeric";
    if (std.mem.eql(u8, base, "timestamp with time zone") or std.mem.eql(u8, base, "timestamptz")) return "timestamp with time zone";
    if (std.mem.eql(u8, base, "time with time zone") or std.mem.eql(u8, base, "timetz")) return "time with time zone";
    if (std.mem.eql(u8, base, "text")) return "text";
    if (std.mem.eql(u8, base, "name")) return "name";
    if (std.mem.eql(u8, base, "path")) return "path";
    if (std.mem.eql(u8, base, "oid")) return "oid";
    if (std.mem.eql(u8, base, "uuid")) return "uuid";
    if (std.mem.eql(u8, base, "json")) return "json";
    if (std.mem.eql(u8, base, "jsonb")) return "jsonb";
    if (std.mem.eql(u8, base, "money")) return "money";
    if (std.mem.eql(u8, base, "bytea")) return "bytea";
    if (std.mem.eql(u8, base, "interval")) return "interval";
    if (std.mem.eql(u8, base, "unknown")) return "unknown";
    if (std.mem.eql(u8, base, "timestamp")) return "timestamp without time zone";
    if (std.mem.eql(u8, base, "time")) return "time without time zone";
    return base;
}
pub fn compositeFieldNeedsQuote(f: []const u8) bool {
    if (f.len == 0) return true;
    for (f) |ch| if (ch == ',' or ch == '(' or ch == ')' or ch == '"' or ch == '\\' or ch == ' ') return true;
    return false;
}
pub fn formatCompositeText(alloc: std.mem.Allocator, raw: []const u8) ![]const u8 {
    var in = std.mem.trim(u8, raw, " \t\r\n");
    if (in.len >= 2 and in[0] == '(' and in[in.len - 1] == ')') in = in[1 .. in.len - 1];
    var fields = std.ArrayList([]const u8).empty;
    defer fields.deinit(alloc);
    var cur = std.ArrayList(u8).empty;
    defer cur.deinit(alloc);
    var quoted = false;
    var i: usize = 0;
    while (i < in.len) : (i += 1) {
        const ch = in[i];
        if (quoted) {
            if (ch == '"') {
                if (i + 1 < in.len and in[i + 1] == '"') {
                    try cur.append(alloc, '"');
                    i += 1;
                } else quoted = false;
            } else if (ch == '\\' and i + 1 < in.len) {
                try cur.append(alloc, in[i + 1]);
                i += 1;
            } else try cur.append(alloc, ch);
            continue;
        }
        if (ch == '"') {
            quoted = true;
        } else if (ch == ',') {
            try fields.append(alloc, try cur.toOwnedSlice(alloc));
            cur = .empty;
        } else if (ch == '\\' and i + 1 < in.len) {
            try cur.append(alloc, in[i + 1]);
            i += 1;
        } else try cur.append(alloc, ch);
    }
    try fields.append(alloc, try cur.toOwnedSlice(alloc));
    var out = std.ArrayList(u8).empty;
    try out.append(alloc, '(');
    for (fields.items, 0..) |f, fi| {
        if (fi > 0) try out.append(alloc, ',');
        if (compositeFieldNeedsQuote(f)) {
            try out.append(alloc, '"');
            for (f) |ch| {
                if (ch == '"' or ch == '\\') try out.append(alloc, ch);
                try out.append(alloc, ch);
            }
            try out.append(alloc, '"');
        } else try out.appendSlice(alloc, f);
    }
    try out.append(alloc, ')');
    return out.toOwnedSlice(alloc);
}
pub fn isTempName(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "__");
}
pub const RowIndex = struct {
    col: usize,
    ver: u64,
    map: std.StringHashMap(std.ArrayListUnmanaged(u32)),
    gpa: std.mem.Allocator,
    pub fn deinit(self: *RowIndex) void {
        var it = self.map.iterator();
        while (it.next()) |e| {
            self.gpa.free(e.key_ptr.*);
            e.value_ptr.deinit(self.gpa);
        }
        self.map.deinit();
    }
};
pub fn valueKeyOwned(gpa: std.mem.Allocator, v: Value) !?[]u8 {
    return switch (v) {
        .null => null,
        .text => |t| try gpa.dupe(u8, t),
        .int => |i| try std.fmt.allocPrint(gpa, "{d}", .{i}),
        .uint => |i| try std.fmt.allocPrint(gpa, "{d}", .{i}),
        .float => |f| try std.fmt.allocPrint(gpa, "{d}", .{f}),
        .boolean => |b| try gpa.dupe(u8, if (b) "t" else "f"),
    };
}
pub const SelFeedback = struct { name: []const u8, factor: f64 };
pub const ScanCount = struct { name: []const u8, count: usize };
pub const Table = struct {
    rows_shared_dummy: bool = false,
    name: []const u8,
    created_by: u64 = 0,
    cols: []Column,
    ch_defaults: bool = false,
    is_temp: bool = false,
    serial_next: i64 = 1,
    parents: []const []const u8 = &.{},
    rows: std.ArrayList([]Value),
    arena: std.heap.ArenaAllocator,
    stats: []ColStat = &.{},
    or_req: std.ArrayList(OrReq) = .empty,
    or_bytes: usize = 0,
    row_idx: ?*RowIndex = null,
    deleted: std.ArrayList(u8) = .empty,
    ctid: std.ArrayList(u32) = .empty,
    cmin: std.ArrayList(u32) = .empty,
    ctid_num: std.ArrayList(u32) = .empty,
    next_ctid_num: u32 = 1,
    dead_rows: usize = 0,
    seg_dead: std.ArrayList(u32) = .empty,
    seg_dirty: std.ArrayList(u8) = .empty,
    free_segments: std.ArrayList(u32) = .empty,
    free_slots: std.ArrayList(u32) = .empty,
    free_head: usize = 0,
    seg_free_rows: std.ArrayList(u32) = .empty,
    placeholder: []Value = &.{},
    nulls: []?[]u8 = &.{},
    row_comp: std.ArrayList(u8) = .empty,
    xmin: std.ArrayList(u64) = .empty,
    xmax: std.ArrayList(u64) = .empty,
    pub fn create(gpa: std.mem.Allocator, name: []const u8, defs: []const ColumnDef) !*Table {
        const t = try gpa.create(Table);
        t.* = .{
            .name = try gpa.dupe(u8, name),
            .cols = try gpa.alloc(Column, defs.len),
            .rows = .empty,
            .arena = std.heap.ArenaAllocator.init(gpa),
        };
        t.nulls = try gpa.alloc(?[]u8, defs.len);
        @memset(t.nulls, null);
        t.placeholder = try gpa.alloc(Value, defs.len);
        for (t.placeholder) |*c| c.* = .{ .int = 0 };
        for (defs, 0..) |d, i| {
            t.cols[i] = .{
                .name = try gpa.dupe(u8, d.name),
                .ty = mapType(d.type_name),
                .source = t.name,
                .table_name = t.name,
                .type_name = try gpa.dupe(u8, pgTypeNameOf(d.type_name)),
                .decl_type = if (d.type_name.len > 0) try gpa.dupe(u8, d.type_name) else "",
                .not_null = d.not_null,
                .collation = if (d.collation.len > 0) (try gpa.dupe(u8, d.collation)) else "",
                .compression = if (d.compression.len > 0) (try gpa.dupe(u8, d.compression)) else "",
                .storage = if (d.storage.len > 0) (try gpa.dupe(u8, d.storage)) else "",
                .default_text = if (d.default_text.len > 0) (try gpa.dupe(u8, d.default_text)) else if (d.serial) blk: {
                    const base = if (std.mem.lastIndexOfScalar(u8, name, '.')) |dd| name[dd + 1 ..] else name;
                    break :blk try std.fmt.allocPrint(gpa, "nextval('{s}_{s}_seq'::regclass)", .{ base, d.name });
                } else "",
                .max_len = @intCast(typeCharLen(d.type_name) orelse 0),
                .pad_char = isCharTypeName(d.type_name),
                .is_oid = isOidTypeName(d.type_name),
                .int_bits = intTypeBits(d.type_name),
                .is_numeric = std.ascii.eqlIgnoreCase(d.type_name, "numeric") or std.ascii.eqlIgnoreCase(d.type_name, "decimal"),
                .is_money = std.ascii.eqlIgnoreCase(d.type_name, "money"),
                .is_uuid = std.ascii.eqlIgnoreCase(d.type_name, "uuid"),
                .is_pg_lsn = std.ascii.eqlIgnoreCase(d.type_name, "pg_lsn"),
                .serial = d.serial,
                .is_macaddr = std.ascii.eqlIgnoreCase(d.type_name, "macaddr"),
                .is_macaddr8 = std.ascii.eqlIgnoreCase(d.type_name, "macaddr8"),
                .is_time = isTimeTypeName(d.type_name) and !isTimetzTypeName(d.type_name),
                .is_timetz = isTimetzTypeName(d.type_name),
                .time_scale = timeTypeScale(d.type_name),
                .is_lseg = std.ascii.eqlIgnoreCase(d.type_name, "lseg"),
                .is_path = std.ascii.eqlIgnoreCase(d.type_name, "path"),
                .is_line = std.ascii.eqlIgnoreCase(d.type_name, "line"),
                .is_circle = std.ascii.eqlIgnoreCase(d.type_name, "circle"),
                .is_point = std.ascii.eqlIgnoreCase(d.type_name, "point"),
                .is_name = std.ascii.eqlIgnoreCase(d.type_name, "name"),
            };
            if (isClickHouseTypeName(d.type_name)) t.ch_defaults = true;
        }
        return t;
    }
    pub fn destroy(self: *Table, gpa: std.mem.Allocator) void {
        self.row_comp.deinit(gpa);
        for (self.rows.items) |row| {
            if (self.placeholder.len == self.cols.len and row.ptr == self.placeholder.ptr) continue;
            gpa.free(row);
        }
        self.rows.deinit(gpa);
        if (self.placeholder.len > 0) gpa.free(self.placeholder);
        self.seg_dead.deinit(gpa);
        self.cmin.deinit(gpa);
        self.ctid_num.deinit(gpa);
        self.seg_dirty.deinit(gpa);
        self.free_segments.deinit(gpa);
        self.free_slots.deinit(gpa);
        self.seg_free_rows.deinit(gpa);
        for (self.or_req.items) |*r| {
            for (r.subs.items) |*ss| {
                ss.set.deinit();
                if (ss.range_map) |m0| {
                    m0.deinit();
                    gpa.destroy(m0);
                    ss.range_map = null;
                }
            }
            r.subs.deinit(gpa);
            if (r.sub_arena) |ar| {
                ar.deinit();
                gpa.destroy(ar);
            }
            if (r.pred_arena) |ar| {
                ar.deinit();
                gpa.destroy(ar);
            }
        }
        self.or_req.deinit(gpa);
        if (self.row_idx) |ri| {
            ri.deinit();
            gpa.destroy(ri);
            self.row_idx = null;
        }
        for (self.nulls) |maybe| {
            if (maybe) |bits| gpa.free(bits);
        }
        if (self.nulls.len > 0) gpa.free(self.nulls);
        self.deleted.deinit(gpa);
        self.ctid.deinit(gpa);
        self.xmin.deinit(gpa);
        self.xmax.deinit(gpa);
        for (self.stats) |st| {
            if (st.mcv.len > 0) gpa.free(st.mcv);
            if (st.hist.len > 0) gpa.free(st.hist);
            if (st.hist_ndv.len > 0) gpa.free(st.hist_ndv);
            if (st.hist_lo.len > 0) gpa.free(st.hist_lo);
            if (st.hist_hi.len > 0) gpa.free(st.hist_hi);
            for (st.mcv_str) |m| gpa.free(m.s);
            if (st.mcv_str.len > 0) gpa.free(st.mcv_str);
            for (st.hist_str) |h| gpa.free(h);
            if (st.hist_str.len > 0) gpa.free(st.hist_str);
            if (st.min_str.len > 0) gpa.free(st.min_str);
            if (st.max_str.len > 0) gpa.free(st.max_str);
            if (st.ngram.len > 0) gpa.free(st.ngram);
            if (st.suf.len > 0) gpa.free(st.suf);
            if (st.hist_str_ndv.len > 0) gpa.free(st.hist_str_ndv);
        }
        if (self.stats.len > 0) gpa.free(self.stats);
        for (self.cols) |c| {
            gpa.free(c.name);
            if (c.type_name.len > 0) gpa.free(c.type_name);
            if (c.decl_type.len > 0) gpa.free(c.decl_type);
            if (c.default_text.len > 0) gpa.free(c.default_text);
        }
        gpa.free(self.cols);
        gpa.free(self.name);
        self.arena.deinit();
        gpa.destroy(self);
    }
};
pub const Result = struct {
    columns: []const []const u8 = &.{},
    rows: []const []Value = &.{},
    affected: usize = 0,
    format_json: bool = false,
    copy_out: ?[]const u8 = null,
    copy_cols: usize = 0,
};
pub const TblLock = struct { name: []const u8, exclusive: bool, owner: u64 };
/// Set per connection thread by the wire layer so lock ownership never races
/// between concurrent sessions.
pub threadlocal var lock_owner: u64 = 0;

pub const RowCtx = struct {
    row: ?[]Value,
    group: ?[]const []Value = null,
    agg: ?[]const Value = null,
    agg_exprs: []const *sql.Expr = &.{},
};
pub const AggCtx = struct {
    exprs: []const *sql.Expr,
    vals: []const Value,
};
pub const AggKind = enum { count_all, count, count_distinct, sum, avg, min, max, string_agg, array_agg, json_agg, json_object_agg };
pub const AggSpec = struct {
    expr: *sql.Expr,
    kind: AggKind,
    arg: ?*sql.Expr,
    arg_idx: i32 = -1,
    arg2: ?*sql.Expr = null,
};
pub const Acc = struct {
    isum: i128 = 0,
    fsum: f64 = 0,
    n: i64 = 0,
    best: Value = .null,
    has_best: bool = false,
    has_float: bool = false,
    set: ?*std.StringHashMap(void) = null,
    sbuf: std.ArrayList(u8) = .empty,
    has_item: bool = false,
};
pub const GroupState = struct {
    first: ?[]Value = null,
    accs: []Acc,
};
extern "c" fn iconv_open(tocode: [*:0]const u8, fromcode: [*:0]const u8) ?*anyopaque;
extern "c" fn iconv(cd: ?*anyopaque, inbuf: *?[*]u8, inbytesleft: *usize, outbuf: *?[*]u8, outbytesleft: *usize) usize;
extern "c" fn iconv_close(cd: ?*anyopaque) c_int;
pub fn encodeViaIconv(alloc: std.mem.Allocator, bytes: []const u8, to_enc: []const u8) !?[]const u8 {
    return convertViaIconv(alloc, bytes, "UTF-8", to_enc);
}
pub fn decodeViaIconv(alloc: std.mem.Allocator, bytes: []const u8, from: []const u8) !?[]const u8 {
    return convertViaIconv(alloc, bytes, from, "UTF-8");
}
pub fn convertViaIconv(alloc: std.mem.Allocator, bytes: []const u8, from_enc: []const u8, to_enc: []const u8) !?[]const u8 {
    var fbuf: [32]u8 = undefined;
    var tbuf: [32]u8 = undefined;
    if (from_enc.len >= fbuf.len or to_enc.len >= tbuf.len) return null;
    _ = std.ascii.upperString(fbuf[0..from_enc.len], from_enc);
    _ = std.ascii.upperString(tbuf[0..to_enc.len], to_enc);
    for (fbuf[0..from_enc.len]) |*c| if (c.* == '_') {
        c.* = '-';
    };
    for (tbuf[0..to_enc.len]) |*c| if (c.* == '-') {
        c.* = '-';
    };
    fbuf[from_enc.len] = 0;
    tbuf[to_enc.len] = 0;
    const fz: [*:0]const u8 = @ptrCast(&fbuf);
    const tz: [*:0]const u8 = @ptrCast(&tbuf);
    const cd = iconv_open(tz, fz) orelse return null;
    defer _ = iconv_close(cd);
    var inbuf: [*]u8 = @constCast(bytes.ptr);
    var inleft: usize = bytes.len;
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    var tmp: [4096]u8 = undefined;
    while (inleft > 0) {
        var inptr: ?[*]u8 = inbuf;
        var outptr: ?[*]u8 = &tmp;
        var outleft: usize = tmp.len;
        const r = iconv(cd, &inptr, &inleft, &outptr, &outleft);
        try out.appendSlice(alloc, tmp[0 .. tmp.len - outleft]);
        if (r == std.math.maxInt(usize)) {
            if (outleft == 0) continue;
            return null;
        }
        inbuf = inptr orelse break;
    }
    return try out.toOwnedSlice(alloc);
}
pub const EngineError = error{ TableNotFound, TableExists, ValueTooLong, InvalidOid, OidOutOfRange, InvalidBoolean, InvalidInt, IntOutOfRange, SmallintOutOfRange, IntegerOutOfRange, BigintOutOfRange, StepZero, DivisionByZero, TableColumnMismatch, UngroupedColumn, InvalidTableAlias, InvalidMacaddr, InvalidLseg, InvalidPath, InvalidLine, InvalidLineSpec, InvalidCircle, InvalidPoint, InvalidIdentifier, InvalidFloatOverflow, SecurityLabelUnavailable, InvalidChannelName, ChannelNameTooLong, InvalidMacaddr8, InvalidTime, TimeOutOfRange, TimeOperatorNotUnique, ExtractUnitError, PglzDecompressFailed, RawDdlError, DuplicateKey, CursorExists, CursorNotFound, StackDepthExceeded, PreparedExists, PreparedNotFound, WrongParamCount, ParamType, UnknownType, RoleExists, RoleNotFound, NormalizeForm, JsonInvalid, JsonUnsupportedUnicode, InvalidMoney, MoneyOutOfRange, InvalidNumeric, InvalidSize, InvalidSizeUnit, NumericOverflow, InvalidUuid, UuidOutOfRange, UuidIntervalInfinite, InvalidPgLsn, PgLsnOutOfRange, InvalidTimetz, InvalidPasswordSetting, EncryptedPasswordTooLong, InvalidUnicodeEscape, JsonpathInvalid, JsonpathUnsupportedUnicode, SyntaxError, OutOfMemory, TooManyColumns, UnknownColumn, Unsupported, UnsupportedJoin, FileNotFound, CorrelatedSubquery, NotAnIntColumn, SerializationFailure };
pub const SubqSet = struct {
    expr: *sql.Expr,
    set: std.StringHashMap(void),
    has_null: bool,
    negated: bool,
};
pub const SubqExists = struct { expr: *sql.Expr, val: bool };
pub const CorrPlan = struct {
    expr: *sql.Expr,
    keys: []*sql.Expr,
    set: std.StringHashMap(void),
    negated: bool,
    for_in: bool,
    has_null: bool,
    range_map: ?*std.StringHashMap(RangeBound) = null,
    range_keys: [2]?*sql.Expr = @splat(null),
    range_ops: [2]sql.BinOp = @splat(.ge),
    range_n: u8 = 0,
    operand: ?*sql.Expr = null,
};
pub const TxnView = struct { name: []const u8, ct: *columnar.Table };
pub const RowLock = struct { table: []const u8, id: i64 };
pub const PreparedXact = struct { gid: []const u8, txid: u64, writer: []const u8, db: []const u8, writes: std.ArrayList([]const u8) = .empty, drops: std.ArrayList([]const u8) = .empty, locks: std.ArrayList(RowLock) = .empty };
pub const MyRowLock = struct { table: []const u8, id: i64 };
pub const TxnCtx = struct {
    in_txn: bool = false,
    txid: u64 = 0,
    snapshot: u64 = 0,
    stmts: std.ArrayList([]u8) = .empty,
    undo: std.ArrayList(Undo) = .empty,
    views: std.ArrayList(TxnView) = .empty,
    created_views: std.ArrayList([]const u8) = .empty,
    read_tables: std.ArrayList([]const u8) = .empty,
    dropped_tables: std.ArrayList([]const u8) = .empty,
    row_locks: std.ArrayList(MyRowLock) = .empty,
    prev_timezone: ?[]const u8 = null,
    prev_search_path: ?[]const u8 = null,
};
pub const Undo = struct {
    name: []const u8,
    rows: []([]Value),
};
pub const OR_MEM_BUDGET: usize = 4 << 20;
pub fn setRowKey(alloc: std.mem.Allocator, row: []const Value) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    try out.ensureTotalCapacity(alloc, row.len * 9 + 8);
    for (row) |v| {
        switch (v) {
            .null => try out.append(alloc, 0),
            .int => |x| {
                try out.append(alloc, 1);
                try out.appendSlice(alloc, &std.mem.toBytes(x));
            },
            .uint => |x| {
                try out.append(alloc, 6);
                try out.appendSlice(alloc, &std.mem.toBytes(x));
            },
            .float => |f| {
                try out.append(alloc, 2);
                const b: u64 = @bitCast(f);
                try out.appendSlice(alloc, &std.mem.toBytes(b));
            },
            .boolean => |b| {
                try out.append(alloc, 3);
                try out.append(alloc, @intFromBool(b));
            },
            .text => |t| {
                try out.append(alloc, 4);
                const l: u32 = @intCast(t.len);
                try out.appendSlice(alloc, &std.mem.toBytes(l));
                try out.appendSlice(alloc, t);
            },
        }
    }
    return out.toOwnedSlice(alloc);
}
pub fn isNumericTypeName(type_name: []const u8) bool {
    var buf: [64]u8 = undefined;
    const n = @min(type_name.len, buf.len);
    const lower = std.ascii.lowerString(buf[0..n], type_name[0..n]);
    return std.mem.startsWith(u8, lower, "numeric") or std.mem.startsWith(u8, lower, "decimal");
}
pub const JsonErrInfo = json.ErrorInfo;
pub fn jsonContext(alloc: std.mem.Allocator, src: []const u8, term0: usize) EngineError![]const u8 {
    const term = @min(term0, src.len);
    var start: usize = 0;
    while (term - start >= 50) start += 1;
    if (start <= 3) start = 0;
    const prefix: []const u8 = if (start > 0) "..." else "";
    const suffix: []const u8 = if (term < src.len and src[term] != '\n' and src[term] != '\r') "..." else "";
    return std.fmt.allocPrint(alloc, "JSON data, line 1: {s}{s}{s}", .{ prefix, src[start..term], suffix }) catch return error.OutOfMemory;
}
pub fn jsonRaise(alloc: std.mem.Allocator, src: []const u8, e: JsonErrInfo) EngineError {
    const ctx = jsonContext(alloc, src, e.term) catch "JSON data, line 1: ";
    if (e.unsupported) {
        setDiag("unsupported Unicode escape sequence\nDETAIL:  {s}\nCONTEXT:  {s}", .{ e.detail, ctx });
        return error.JsonUnsupportedUnicode;
    }
    setDiag("invalid input syntax for type json\nDETAIL:  {s}\nCONTEXT:  {s}", .{ e.detail, ctx });
    return error.JsonInvalid;
}
pub fn jsonValidate(alloc: std.mem.Allocator, src: []const u8, canonical: bool) EngineError!?[]const u8 {
    var i: usize = 0;
    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    if (json.parseValue(alloc, src, &i, if (canonical) &out else null, canonical)) |e| return jsonRaise(alloc, src, e);
    json.skipWs(src, &i);
    if (i != src.len) return jsonRaise(alloc, src, .{ .detail = "invalid input syntax for type json", .term = i, .unsupported = false });
    if (!canonical) return alloc.dupe(u8, src) catch error.OutOfMemory;
    return out.toOwnedSlice(alloc) catch error.OutOfMemory;
}
pub fn exprIsJsonb(e: *sql.Expr, cols: []Column) bool {
    _ = cols;
    return switch (e.*) {
        .cast => |c| std.ascii.eqlIgnoreCase(c.type_name, "jsonb"),
        else => false,
    };
}
pub const JsonRawVal = struct { text: []const u8, start: usize };
pub fn jsonObjectValue(alloc: std.mem.Allocator, src: []const u8, key: []const u8) EngineError!?JsonRawVal {
    var i: usize = 0;
    json.skipWs(src, &i);
    if (i >= src.len or src[i] != '{') return null;
    i += 1;
    json.skipWs(src, &i);
    if (i < src.len and src[i] == '}') return null;
    while (true) {
        json.skipWs(src, &i);
        const k = switch (json.parseString(alloc, src, &i, false)) {
            .err => |e| return jsonRaise(alloc, src, e),
            .ok => |d| d,
        };
        json.skipWs(src, &i);
        if (i >= src.len or src[i] != ':') return null;
        i += 1;
        json.skipWs(src, &i);
        const vstart = i;
        if (json.parseValue(alloc, src, &i, null, false)) |e| return jsonRaise(alloc, src, e);
        const vend = i;
        if (std.mem.eql(u8, k, key)) return .{ .text = src[vstart..vend], .start = vstart };
        json.skipWs(src, &i);
        if (i < src.len and src[i] == ',') {
            i += 1;
            continue;
        }
        return null;
    }
}
fn jsonArrayValue(alloc: std.mem.Allocator, src: []const u8, idx: i64) EngineError!?JsonRawVal {
    var i: usize = 0;
    json.skipWs(src, &i);
    if (i >= src.len or src[i] != '[') return null;
    i += 1;
    var starts = std.ArrayList(usize).empty;
    var ends = std.ArrayList(usize).empty;
    defer starts.deinit(alloc);
    defer ends.deinit(alloc);
    json.skipWs(src, &i);
    if (i < src.len and src[i] == ']') return null;
    while (true) {
        json.skipWs(src, &i);
        const st = i;
        if (json.parseValue(alloc, src, &i, null, false)) |e| return jsonRaise(alloc, src, e);
        try starts.append(alloc, st);
        try ends.append(alloc, i);
        json.skipWs(src, &i);
        if (i < src.len and src[i] == ',') {
            i += 1;
            continue;
        }
        if (i < src.len and src[i] == ']') break;
        return null;
    }
    const n: i64 = @intCast(starts.items.len);
    const k = if (idx < 0) n + idx else idx;
    if (k < 0 or k >= n) return null;
    const ui: usize = @intCast(k);
    return .{ .text = src[starts.items[ui]..ends.items[ui]], .start = starts.items[ui] };
}

pub fn jsonGet(alloc: std.mem.Allocator, src: []const u8, key: []const u8, as_text: bool, is_jsonb: bool) EngineError!Value {
    var found: ?JsonRawVal = null;
    if (std.fmt.parseInt(i64, key, 10) catch null) |aidx| found = try jsonArrayValue(alloc, src, aidx);
    if (found == null) found = try jsonObjectValue(alloc, src, key);
    const f = found orelse return .null;
    const raw = f.text;
    if (as_text) {
        var i: usize = 0;
        json.skipWs(raw, &i);
        if (i < raw.len and raw[i] == '"') {
            switch (json.parseString(alloc, raw, &i, true)) {
                .err => |e| {
                    var e2 = e;
                    e2.term += f.start;
                    return jsonRaise(alloc, src, e2);
                },
                .ok => |dec| return .{ .text = dec },
            }
        }
        return .{ .text = alloc.dupe(u8, raw) catch return error.OutOfMemory };
    }
    if (!is_jsonb) return .{ .text = alloc.dupe(u8, raw) catch return error.OutOfMemory };
    var i: usize = 0;
    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    if (json.parseValue(alloc, raw, &i, &out, true)) |e| {
        var e2 = e;
        e2.term += f.start;
        return jsonRaise(alloc, src, e2);
    }
    return .{ .text = out.toOwnedSlice(alloc) catch return error.OutOfMemory };
}
pub threadlocal var uuidv7_last_ms: i64 = -1;
pub threadlocal var uuidv7_seq: u32 = 0;
pub fn uuidFromMs(ms0: i64) ?[16]u8 {
    if (ms0 < 0 or ms0 > 0xFFFFFFFFFFFF) return null;
    var ms = ms0;
    if (ms == uuidv7_last_ms) {
        uuidv7_seq += 1;
        if (uuidv7_seq > 0xFFF) {
            ms += 1;
            uuidv7_seq = 0;
        }
    } else if (ms < uuidv7_last_ms) {
        ms = uuidv7_last_ms;
        uuidv7_seq += 1;
    } else {
        uuidv7_seq = 0;
    }
    uuidv7_last_ms = ms;
    if (ms > 0xFFFFFFFFFFFF) return null;
    var b: [16]u8 = undefined;
    randomBytes(&b);
    const u: u64 = @intCast(ms);
    b[0] = @intCast((u >> 40) & 0xff);
    b[1] = @intCast((u >> 32) & 0xff);
    b[2] = @intCast((u >> 24) & 0xff);
    b[3] = @intCast((u >> 16) & 0xff);
    b[4] = @intCast((u >> 8) & 0xff);
    b[5] = @intCast(u & 0xff);
    b[6] = (b[6] & 0x0f) | 0x70;
    b[7] = @intCast(uuidv7_seq & 0xff);
    b[6] = (b[6] & 0xf0) | @as(u8, @intCast((uuidv7_seq >> 8) & 0x0f));
    b[8] = (b[8] & 0x3f) | 0x80;
    return b;
}
pub fn uuidV4() [16]u8 {
    var b: [16]u8 = undefined;
    randomBytes(&b);
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    return b;
}
pub fn parsePgLsn(text: []const u8) ?u64 {
    var t = std.mem.trim(u8, text, " \t\r\n");
    if (t.len == 0) return null;
    if (t.len != text.len) return null;
    const slash = std.mem.indexOfScalar(u8, t, '/') orelse return null;
    const hs = t[0..slash];
    const ls = t[slash + 1 ..];
    if (hs.len == 0 or hs.len > 8 or ls.len == 0 or ls.len > 8) return null;
    var hi: u64 = 0;
    for (hs) |c| {
        const d = std.fmt.charToDigit(c, 16) catch return null;
        hi = hi * 16 + d;
    }
    var lo: u64 = 0;
    for (ls) |c| {
        const d = std.fmt.charToDigit(c, 16) catch return null;
        lo = lo * 16 + d;
    }
    const v = (hi << 32) | lo;
    return v;
}
pub fn formatPgLsn(alloc: std.mem.Allocator, v: u64) ![]const u8 {
    return std.fmt.allocPrint(alloc, "{X}/{X}", .{ v >> 32, v & 0xFFFFFFFF });
}
pub fn exprIsPgLsn(e: *sql.Expr, cols: []Column) bool {
    return switch (e.*) {
        .cast => |c| std.ascii.eqlIgnoreCase(c.type_name, "pg_lsn"),
        .column => |n| blk: {
            const i = findColSlice(cols, n) orelse break :blk false;
            break :blk cols[i].is_pg_lsn;
        },
        .column_idx => |c| c.idx < cols.len and cols[c.idx].is_pg_lsn,
        else => false,
    };
}
pub fn lsnNumericDelta(text: []const u8) ?i128 {
    const s = std.mem.trim(u8, text, " \t\r\n");
    if (s.len == 0) return null;
    const d = parseDec(s) orelse return null;
    const pow = pow10u(d.scale);
    const half = @divTrunc(pow, 2);
    var r: i128 = 0;
    if (d.scale == 0) r = d.unscaled else r = @divTrunc(d.unscaled + half, pow);
    if (d.neg) r = -r;
    return r;
}
pub fn exprIsUuid(e: *sql.Expr, cols: []Column) bool {
    return switch (e.*) {
        .cast => |c| std.ascii.eqlIgnoreCase(c.type_name, "uuid"),
        .column => |n| blk: {
            const i = findColSlice(cols, n) orelse break :blk false;
            break :blk cols[i].is_uuid;
        },
        .column_idx => |c| c.idx < cols.len and cols[c.idx].is_uuid,
        else => false,
    };
}
pub const MoneyParse = union(enum) { cents: i64, invalid, out_of_range: []const u8 };
pub fn isMoneyText(t: []const u8) bool {
    return t.len > 0 and (t[0] == '$' or (t.len > 1 and t[0] == '-' and t[1] == '$'));
}
pub fn formatMoney(alloc: std.mem.Allocator, cents: i64) EngineError![]const u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    var v: u64 = undefined;
    if (cents < 0) {
        try out.append(alloc, '-');
        v = @as(u64, @intCast(-(cents + 1))) + 1;
    } else v = @intCast(cents);
    try out.append(alloc, '$');
    const dollars = v / 100;
    const frac = v % 100;
    const ds = try std.fmt.allocPrint(alloc, "{d}", .{dollars});
    var i: usize = 0;
    while (i < ds.len) : (i += 1) {
        if (i > 0 and (ds.len - i) % 3 == 0) try out.append(alloc, ',');
        try out.append(alloc, ds[i]);
    }
    try out.append(alloc, '.');
    const fbuf = try std.fmt.allocPrint(alloc, "{d:0>2}", .{frac});
    try out.appendSlice(alloc, fbuf);
    return out.toOwnedSlice(alloc);
}
pub fn parseMoney(text: []const u8) MoneyParse {
    var s = std.mem.trimStart(u8, text, " \t\r\n");
    if (std.mem.startsWith(u8, s, "$")) s = s[1..];
    while (s.len > 0 and std.ascii.isWhitespace(s[0])) s = s[1..];
    var sgn: i64 = 1;
    if (std.mem.startsWith(u8, s, "-")) {
        sgn = -1;
        s = s[1..];
    } else if (s.len > 0 and s[0] == '(') {
        sgn = -1;
        s = s[1..];
    } else if (std.mem.startsWith(u8, s, "+")) {
        s = s[1..];
    }
    while (s.len > 0 and std.ascii.isWhitespace(s[0])) s = s[1..];
    if (std.mem.startsWith(u8, s, "$")) s = s[1..];
    while (s.len > 0 and std.ascii.isWhitespace(s[0])) s = s[1..];
    var value: i128 = 0;
    var dec: i64 = 0;
    var seen_dot = false;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (std.ascii.isDigit(c) and (!seen_dot or dec < 2)) {
            value = value * 10 - @as(i128, c - '0');
            if (value < std.math.minInt(i64)) return .{ .out_of_range = text };
            if (seen_dot) dec += 1;
        } else if (c == '.' and !seen_dot) {
            seen_dot = true;
        } else if (c == ',') {
            continue;
        } else break;
    }
    if (i < s.len and std.ascii.isDigit(s[i]) and s[i] >= '5') {
        value -= 1;
        if (value < std.math.minInt(i64)) return .{ .out_of_range = text };
    }
    while (dec < 2) : (dec += 1) {
        value *= 10;
        if (value < std.math.minInt(i64)) return .{ .out_of_range = text };
    }
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (std.ascii.isWhitespace(c) or c == ')' or c == '$') continue;
        if (c == '-') {
            sgn = -1;
            continue;
        }
        if (c == '+') continue;
        return .invalid;
    }
    if (sgn > 0) {
        if (value == std.math.minInt(i64)) return .{ .out_of_range = text };
        return .{ .cents = @intCast(-value) };
    }
    return .{ .cents = @intCast(value) };
}
pub fn moneyCents(v: Value) ?i64 {
    switch (v) {
        .text => |t| return switch (parseMoney(t)) {
            .cents => |c| c,
            else => null,
        },
        .int => |x| return x,
        else => return null,
    }
}
pub fn moneyToNumeric(alloc: std.mem.Allocator, cents: i64) EngineError![]const u8 {
    const m = try formatMoney(alloc, cents);
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    for (m) |c| if (c != '$' and c != ',') try out.append(alloc, c);
    return out.toOwnedSlice(alloc);
}
pub fn canonNumericText(alloc: std.mem.Allocator, text: []const u8) EngineError![]const u8 {
    const d = parseDec(text) orelse {
        setDiag("invalid input syntax for type numeric: \"{s}\"", .{text});
        return error.InvalidNumeric;
    };
    return decText(alloc, d) catch return error.OutOfMemory;
}
pub fn numericValueText(alloc: std.mem.Allocator, v: Value) EngineError!?[]const u8 {
    switch (v) {
        .int => |x| return std.fmt.allocPrint(alloc, "{d}", .{x}) catch error.OutOfMemory,
        .float => |f| {
            if (!std.math.isFinite(f)) {
                setDiag("cannot convert infinity to numeric", .{});
                return error.InvalidNumeric;
            }
            const s = std.fmt.allocPrint(alloc, "{d}", .{f}) catch return error.OutOfMemory;
            if (std.mem.indexOfAny(u8, s, ".eE") == null) return std.fmt.allocPrint(alloc, "{s}.0", .{s}) catch error.OutOfMemory;
            return s;
        },
        .text => |t| return try canonNumericText(alloc, t),
        else => return null,
    }
}
pub fn numericToInt(v: Value, bits: u8) EngineError!Value {
    const d = parseDec(v.text) orelse return error.InvalidInt;
    const pow = pow10u(d.scale);
    var rounded: i128 = 0;
    if (d.scale == 0) {
        rounded = d.unscaled;
    } else {
        const half = @divTrunc(pow, 2);
        rounded = @divTrunc(d.unscaled + half, pow);
    }
    if (d.neg) rounded = -rounded;
    const hi: i128 = if (bits == 2) 32767 else if (bits == 4) 2147483647 else std.math.maxInt(i64);
    const lo: i128 = if (bits == 2) -32768 else if (bits == 4) -2147483648 else std.math.minInt(i64);
    if (rounded < lo or rounded > hi) return if (bits == 2) error.SmallintOutOfRange else if (bits == 4) error.IntegerOutOfRange else error.BigintOutOfRange;
    return .{ .int = @intCast(rounded) };
}
pub fn numericMulInt(alloc: std.mem.Allocator, text: []const u8, m: i128) EngineError!?[]const u8 {
    var d = parseDec(text) orelse return null;
    d.unscaled *= m;
    return decText(alloc, d) catch return error.OutOfMemory;
}
pub fn numericAddSub(alloc: std.mem.Allocator, a: []const u8, b: []const u8, sub: bool) EngineError!?[]const u8 {
    var da = parseDec(a) orelse return null;
    var db = parseDec(b) orelse return null;
    const scale = @max(da.scale, db.scale);
    da.unscaled *= pow10u(scale - da.scale);
    db.unscaled *= pow10u(scale - db.scale);
    if (da.neg) da.unscaled = -da.unscaled;
    if (db.neg) db.unscaled = -db.unscaled;
    var r = if (sub) da.unscaled - db.unscaled else da.unscaled + db.unscaled;
    const neg = r < 0;
    if (neg) r = -r;
    return decText(alloc, .{ .neg = neg, .unscaled = r, .scale = scale }) catch return error.OutOfMemory;
}
pub const SizeUnit = struct { name: []const u8, limit: i128, round: bool, bits: u8 };
pub const size_units = [_]SizeUnit{
    .{ .name = "bytes", .limit = 10 * 1024, .round = false, .bits = 0 },
    .{ .name = "kB", .limit = 20 * 1024 - 1, .round = true, .bits = 10 },
    .{ .name = "MB", .limit = 20 * 1024 - 1, .round = true, .bits = 20 },
    .{ .name = "GB", .limit = 20 * 1024 - 1, .round = true, .bits = 30 },
    .{ .name = "TB", .limit = 20 * 1024 - 1, .round = true, .bits = 40 },
    .{ .name = "PB", .limit = 20 * 1024 - 1, .round = true, .bits = 50 },
};
pub fn halfRounded(x: i128) i128 {
    return @divTrunc(x + (if (x < 0) @as(i128, -1) else @as(i128, 1)), 2);
}
pub fn prettyInt(alloc: std.mem.Allocator, size0: i128) EngineError![]const u8 {
    var size = size0;
    var idx: usize = 0;
    while (idx < size_units.len) : (idx += 1) {
        const u = size_units[idx];
        const abs: i128 = if (size < 0) -size else size;
        const last = idx + 1 >= size_units.len;
        if (last or abs < u.limit) {
            if (u.round) size = halfRounded(size);
            return std.fmt.allocPrint(alloc, "{d} {s}", .{ size, u.name }) catch return error.OutOfMemory;
        }
        const next = size_units[idx + 1];
        const bits: u8 = @intCast(@as(i32, next.bits) - @as(i32, u.bits) - @as(i32, if (next.round) 1 else 0) + @as(i32, if (u.round) 1 else 0));
        size = @divTrunc(size, @as(i128, 1) << @intCast(bits));
    }
    return error.Unsupported;
}
pub fn prettyNumeric(alloc: std.mem.Allocator, text: []const u8) EngineError!?[]const u8 {
    const d = parseDec(text) orelse return null;
    if (d.scale == 0) {
        var v = d.unscaled;
        if (d.neg) v = -v;
        const abs: i128 = if (v < 0) -v else v;
        if (abs < 10240) return std.fmt.allocPrint(alloc, "{d} bytes", .{v}) catch return error.OutOfMemory;
        return try prettyInt(alloc, v);
    }
    const pow = pow10u(d.scale);
    if (d.unscaled < 10240 * pow) {
        const t = try decText(alloc, d);
        return std.fmt.allocPrint(alloc, "{s} bytes", .{t}) catch return error.OutOfMemory;
    }
    var v = @divTrunc(d.unscaled, pow);
    if (d.neg) v = -v;
    return try prettyInt(alloc, v);
}
pub fn pgSizeBytes(alloc: std.mem.Allocator, arg: []const u8) EngineError!i64 {
    _ = alloc;
    var t = arg;
    var sp: usize = 0;
    while (sp < t.len and std.ascii.isWhitespace(t[sp])) sp += 1;
    t = t[sp..];
    var i: usize = 0;
    var have_digits = false;
    if (i < t.len and (t[i] == '-' or t[i] == '+')) i += 1;
    while (i < t.len and std.ascii.isDigit(t[i])) : (i += 1) have_digits = true;
    if (i < t.len and t[i] == '.') {
        i += 1;
        while (i < t.len and std.ascii.isDigit(t[i])) : (i += 1) have_digits = true;
    }
    if (!have_digits) {
        setDiag("invalid size: \"{s}\"", .{arg});
        return error.InvalidSize;
    }
    var exp: i64 = 0;
    var exp_overflow = false;
    if (i < t.len and (t[i] == 'e' or t[i] == 'E')) {
        var j = i + 1;
        var eneg = false;
        if (j < t.len and (t[j] == '+' or t[j] == '-')) {
            eneg = t[j] == '-';
            j += 1;
        }
        const estart = j;
        var ev: i64 = 0;
        while (j < t.len and std.ascii.isDigit(t[j])) : (j += 1) {
            if (ev > 1_000_000_000_000) exp_overflow = true else ev = ev * 10 + (t[j] - '0');
        }
        if (j > estart) {
            exp = if (eneg) -ev else ev;
            i = j;
        }
    }
    if (exp_overflow or exp > 131072 or exp < -131072) {
        setDiag("value overflows numeric format", .{});
        return error.NumericOverflow;
    }
    const num_end = i;
    while (i < t.len and std.ascii.isWhitespace(t[i])) i += 1;
    var unit_bits: u8 = 0;
    if (i < t.len) {
        var uend = t.len;
        while (uend > i and std.ascii.isWhitespace(t[uend - 1])) uend -= 1;
        const unit = t[i..uend];
        var found = false;
        for (size_units) |u| {
            if (std.ascii.eqlIgnoreCase(unit, u.name)) {
                unit_bits = u.bits;
                found = true;
                break;
            }
        }
        if (!found and std.ascii.eqlIgnoreCase(unit, "B")) {
            unit_bits = 0;
            found = true;
        }
        if (!found) {
            setDiag("invalid size: \"{s}\"\nDETAIL:  Invalid size unit: \"{s}\".\nHINT:  Valid units are \"bytes\", \"B\", \"kB\", \"MB\", \"GB\", \"TB\", and \"PB\".", .{ arg, unit });
            return error.InvalidSizeUnit;
        }
    }
    const numstr = t[0..num_end];
    const mant = std.fmt.parseFloat(f64, numstr) catch {
        setDiag("value overflows numeric format", .{});
        return error.NumericOverflow;
    };
    const value = mant * std.math.pow(f64, 2.0, @floatFromInt(unit_bits));
    const hi: f64 = 9223372036854775808.0;
    if (!std.math.isFinite(value) or value >= hi or value < -hi) {
        setDiag("bigint out of range", .{});
        return error.BigintOutOfRange;
    }
    const rounded = @round(value);
    if (rounded >= hi or rounded < -hi) {
        setDiag("bigint out of range", .{});
        return error.BigintOutOfRange;
    }
    return @intFromFloat(rounded);
}
pub const UNormalizer2 = opaque {};
extern "c" fn unorm2_getNFCInstance(err: *i32) ?*const UNormalizer2;
extern "c" fn unorm2_getNFDInstance(err: *i32) ?*const UNormalizer2;
extern "c" fn unorm2_getNFKCInstance(err: *i32) ?*const UNormalizer2;
extern "c" fn unorm2_getNFKDInstance(err: *i32) ?*const UNormalizer2;
extern "c" fn unorm2_normalize(n2: *const UNormalizer2, src: [*]const u16, len: i32, dest: ?[*]u16, cap: i32, err: *i32) i32;
extern "c" fn unorm2_isNormalized(n2: *const UNormalizer2, src: [*]const u16, len: i32, err: *i32) i8;
extern "c" fn u_isdefined(c: i32) i8;
extern "c" fn u_getUnicodeVersion(v: *[4]u8) void;
extern "c" fn zhdb_unorm2_getNFCInstance(err: *i32) ?*const UNormalizer2;
extern "c" fn zhdb_unorm2_getNFDInstance(err: *i32) ?*const UNormalizer2;
extern "c" fn zhdb_unorm2_getNFKCInstance(err: *i32) ?*const UNormalizer2;
extern "c" fn zhdb_unorm2_getNFKDInstance(err: *i32) ?*const UNormalizer2;
extern "c" fn zhdb_unorm2_normalize(n2: *const UNormalizer2, src: [*]const u16, len: i32, dest: ?[*]u16, cap: i32, err: *i32) i32;
extern "c" fn zhdb_unorm2_isNormalized(n2: *const UNormalizer2, src: [*]const u16, len: i32, err: *i32) i8;
extern "c" fn zhdb_u_isdefined(c: i32) i8;
extern "c" fn zhdb_u_getUnicodeVersion(v: *[4]u8) void;
pub fn icuNfc(err: *i32) ?*const UNormalizer2 {
    return if (native.os.tag == .linux) zhdb_unorm2_getNFCInstance(err) else unorm2_getNFCInstance(err);
}
pub fn icuNfd(err: *i32) ?*const UNormalizer2 {
    return if (native.os.tag == .linux) zhdb_unorm2_getNFDInstance(err) else unorm2_getNFDInstance(err);
}
pub fn icuNfkc(err: *i32) ?*const UNormalizer2 {
    return if (native.os.tag == .linux) zhdb_unorm2_getNFKCInstance(err) else unorm2_getNFKCInstance(err);
}
pub fn icuNfkd(err: *i32) ?*const UNormalizer2 {
    return if (native.os.tag == .linux) zhdb_unorm2_getNFKDInstance(err) else unorm2_getNFKDInstance(err);
}
pub fn icuNormalize(n2: *const UNormalizer2, src: [*]const u16, len: i32, dest: ?[*]u16, cap: i32, err: *i32) i32 {
    return if (native.os.tag == .linux) zhdb_unorm2_normalize(n2, src, len, dest, cap, err) else unorm2_normalize(n2, src, len, dest, cap, err);
}
pub fn icuIsNormalized(n2: *const UNormalizer2, src: [*]const u16, len: i32, err: *i32) i8 {
    return if (native.os.tag == .linux) zhdb_unorm2_isNormalized(n2, src, len, err) else unorm2_isNormalized(n2, src, len, err);
}
pub fn icuIsDefined(c: i32) i8 {
    return if (native.os.tag == .linux) zhdb_u_isdefined(c) else u_isdefined(c);
}
pub fn icuVersion(v: *[4]u8) void {
    if (native.os.tag == .linux) zhdb_u_getUnicodeVersion(v) else u_getUnicodeVersion(v);
}
extern "c" fn time(t: ?*i64) i64;
extern "c" fn clock_gettime(clk: c_int, tp: *Timespec) c_int;
pub const Timespec = extern struct { sec: i64, nsec: i64 };
pub fn nowSeconds() i64 {
    return time(null);
}
pub fn nowMillis() i64 {
    var ts: Timespec = undefined;
    _ = clock_gettime(0, &ts);
    return ts.sec * 1000 + @divTrunc(ts.nsec, 1_000_000);
}
pub fn randomBytes(buf: []u8) void {
    if (native.os.tag == .linux) {
        var filled: usize = 0;
        while (filled < buf.len) {
            const rc = std.os.linux.getrandom(buf.ptr + filled, buf.len - filled, 0);
            const signed: isize = @bitCast(rc);
            if (signed <= 0) continue;
            filled += @min(@as(usize, @intCast(signed)), buf.len - filled);
        }
        return;
    }
    if (@TypeOf(std.c.arc4random_buf) != void) {
        std.c.arc4random_buf(buf.ptr, buf.len);
    }
}
pub fn normInstance(form0: []const u8) ?*const UNormalizer2 {
    var buf: [16]u8 = undefined;
    const n = @min(form0.len, buf.len);
    const form = std.ascii.upperString(buf[0..n], form0[0..n]);
    var err: i32 = 0;
    if (std.mem.eql(u8, form, "NFC")) return icuNfc(&err);
    if (std.mem.eql(u8, form, "NFD")) return icuNfd(&err);
    if (std.mem.eql(u8, form, "NFKC")) return icuNfkc(&err);
    if (std.mem.eql(u8, form, "NFKD")) return icuNfkd(&err);
    return null;
}
pub fn utf8ToUtf16(alloc: std.mem.Allocator, s: []const u8) ![]u16 {
    var view = std.unicode.Utf8View.init(s) catch return error.InvalidNumeric;
    var it = view.iterator();
    var out = std.ArrayList(u16).empty;
    defer out.deinit(alloc);
    while (it.nextCodepoint()) |cp| {
        if (cp <= 0xFFFF) {
            try out.append(alloc, @intCast(cp));
        } else {
            const v = cp - 0x10000;
            try out.append(alloc, @intCast(0xD800 + (v >> 10)));
            try out.append(alloc, @intCast(0xDC00 + (v & 0x3FF)));
        }
    }
    return out.toOwnedSlice(alloc);
}
pub fn utf16ToUtf8(alloc: std.mem.Allocator, units: []const u16) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    var i: usize = 0;
    while (i < units.len) {
        var cp: u32 = units[i];
        i += 1;
        if (cp >= 0xD800 and cp <= 0xDBFF and i < units.len) {
            const lo = units[i];
            if (lo >= 0xDC00 and lo <= 0xDFFF) {
                cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                i += 1;
            }
        }
        var ub: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(@intCast(cp), &ub) catch 0;
        try out.appendSlice(alloc, ub[0..n]);
    }
    return out.toOwnedSlice(alloc);
}
pub fn unicodeNormalize(alloc: std.mem.Allocator, s: []const u8, form: []const u8) EngineError![]const u8 {
    const n2 = normInstance(form) orelse {
        setDiag("invalid normalization form: {s}", .{form});
        return error.NormalizeForm;
    };
    const src = utf8ToUtf16(alloc, s) catch return error.OutOfMemory;
    defer alloc.free(src);
    var err: i32 = 0;
    const need = icuNormalize(n2, src.ptr, @intCast(src.len), null, 0, &err);
    if (need < 0 or (err > 0 and err != 15)) return error.Unsupported;
    const dst = alloc.alloc(u16, @intCast(need)) catch return error.OutOfMemory;
    defer alloc.free(dst);
    err = 0;
    const got = icuNormalize(n2, src.ptr, @intCast(src.len), dst.ptr, need, &err);
    if (err > 0 or got < 0) return error.Unsupported;
    return utf16ToUtf8(alloc, dst[0..@intCast(got)]) catch error.OutOfMemory;
}
pub fn unicodeIsNormalized(alloc: std.mem.Allocator, s: []const u8, form: []const u8) EngineError!bool {
    const n2 = normInstance(form) orelse {
        setDiag("invalid normalization form: {s}", .{form});
        return error.NormalizeForm;
    };
    const src = utf8ToUtf16(alloc, s) catch return error.OutOfMemory;
    defer alloc.free(src);
    var err: i32 = 0;
    const r = icuIsNormalized(n2, src.ptr, @intCast(src.len), &err);
    if (err > 0) return error.Unsupported;
    return r != 0;
}
pub fn unicodeAssigned(alloc: std.mem.Allocator, s: []const u8) EngineError!bool {
    var view = std.unicode.Utf8View.init(s) catch return true;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (icuIsDefined(@intCast(cp)) == 0) return false;
    }
    _ = alloc;
    return true;
}
pub const RawCur = struct {
    s: []const u8,
    i: usize = 0,
    pub fn next(self: *RawCur) ?[]const u8 {
        while (self.i < self.s.len and (std.ascii.isWhitespace(self.s[self.i]) or self.s[self.i] == ',' or self.s[self.i] == ';' or self.s[self.i] == '(' or self.s[self.i] == ')')) self.i += 1;
        if (self.i >= self.s.len) return null;
        const st = self.i;
        while (self.i < self.s.len and !(std.ascii.isWhitespace(self.s[self.i]) or self.s[self.i] == ',' or self.s[self.i] == ';' or self.s[self.i] == '(' or self.s[self.i] == ')')) self.i += 1;
        return self.s[st..self.i];
    }
    pub fn parens(self: *RawCur) ?[]const u8 {
        while (self.i < self.s.len and std.ascii.isWhitespace(self.s[self.i])) self.i += 1;
        if (self.i >= self.s.len or self.s[self.i] != '(') return null;
        self.i += 1;
        const st = self.i;
        var depth: usize = 1;
        while (self.i < self.s.len and depth > 0) {
            if (self.s[self.i] == '(') depth += 1;
            if (self.s[self.i] == ')') {
                depth -= 1;
                if (depth == 0) break;
            }
            self.i += 1;
        }
        const out = self.s[st..@min(self.i, self.s.len)];
        if (self.i < self.s.len) self.i += 1;
        return out;
    }
};
pub fn hex4(content: []const u8, at: usize) ?u16 {
    if (at + 4 > content.len) return null;
    var v: u16 = 0;
    for (content[at .. at + 4]) |c| {
        const d = std.fmt.charToDigit(c, 16) catch return null;
        v = v * 16 + d;
    }
    return v;
}
pub fn appendUtf8(out: *std.ArrayList(u8), alloc: std.mem.Allocator, cp: u32) !void {
    if (cp <= 0x7f) try out.append(alloc, @intCast(cp)) else if (cp <= 0x7ff) {
        try out.append(alloc, @intCast(0xc0 | (cp >> 6)));
        try out.append(alloc, @intCast(0x80 | (cp & 0x3f)));
    } else if (cp <= 0xffff) {
        try out.append(alloc, @intCast(0xe0 | (cp >> 12)));
        try out.append(alloc, @intCast(0x80 | ((cp >> 6) & 0x3f)));
        try out.append(alloc, @intCast(0x80 | (cp & 0x3f)));
    } else {
        try out.append(alloc, @intCast(0xf0 | (cp >> 18)));
        try out.append(alloc, @intCast(0x80 | ((cp >> 12) & 0x3f)));
        try out.append(alloc, @intCast(0x80 | ((cp >> 6) & 0x3f)));
        try out.append(alloc, @intCast(0x80 | (cp & 0x3f)));
    }
}
pub fn castJsonpath(alloc: std.mem.Allocator, input: []const u8) EngineError![]const u8 {
    var prefix: []const u8 = "";
    var body = input;
    if (std.mem.startsWith(u8, body, "$.\"")) {
        prefix = "$.\"";
        body = body[3..];
    } else if (body.len > 0 and body[0] == '"') {
        prefix = "\"";
        body = body[1..];
    } else return error.JsonpathInvalid;
    if (body.len == 0 or body[body.len - 1] != '"') return error.JsonpathInvalid;
    const content = body[0 .. body.len - 1];
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < content.len) {
        const c = content[i];
        if (c != '\\') {
            try out.append(alloc, c);
            i += 1;
            continue;
        }
        if (i + 1 >= content.len) {
            try out.append(alloc, '\\');
            i += 1;
            continue;
        }
        if (content[i + 1] == '\\') {
            try out.appendSlice(alloc, "\\\\");
            i += 2;
            continue;
        }
        if (content[i + 1] != 'u') {
            try out.append(alloc, '\\');
            try out.append(alloc, content[i + 1]);
            i += 2;
            continue;
        }
        var digits: usize = 0;
        var cp: ?u16 = null;
        if (i + 2 + 4 <= content.len) {
            cp = hex4(content, i + 2);
            digits = if (cp == null) 0 else 4;
        }
        if (cp == null) {
            var n: usize = 0;
            while (n < 4 and i + 2 + n < content.len and std.ascii.isHex(content[i + 2 + n])) n += 1;
            const near = content[i .. i + 2 + n];
            setDiag("invalid Unicode escape sequence at or near \"{s}\" of jsonpath input", .{near});
            return error.InvalidUnicodeEscape;
        }
        const code = cp.?;
        if (code == 0) {
            setDiag("unsupported Unicode escape sequence\nDETAIL:  \\u0000 cannot be converted to text.", .{});
            return error.JsonpathUnsupportedUnicode;
        }
        if (code >= 0xD800 and code <= 0xDBFF) {
            if (i + 6 + 6 > content.len or content[i + 6] != '\\' or content[i + 7] != 'u' or hex4(content, i + 8) == null) {
                setDiag("invalid input syntax for type jsonpath\nDETAIL:  Unicode low surrogate must follow a high surrogate.", .{});
                return error.JsonpathInvalid;
            }
            const lo = hex4(content, i + 8).?;
            if (lo >= 0xD800 and lo <= 0xDBFF) {
                setDiag("invalid input syntax for type jsonpath\nDETAIL:  Unicode high surrogate must not follow a high surrogate.", .{});
                return error.JsonpathInvalid;
            }
            if (lo < 0xDC00 or lo > 0xDFFF) {
                setDiag("invalid input syntax for type jsonpath\nDETAIL:  Unicode low surrogate must follow a high surrogate.", .{});
                return error.JsonpathInvalid;
            }
            const combined: u32 = 0x10000 + (@as(u32, code - 0xD800) << 10) + (lo - 0xDC00);
            try appendUtf8(&out, alloc, combined);
            i += 12;
            continue;
        }
        if (code >= 0xDC00 and code <= 0xDFFF) {
            setDiag("invalid input syntax for type jsonpath\nDETAIL:  Unicode low surrogate must follow a high surrogate.", .{});
            return error.JsonpathInvalid;
        }
        try appendUtf8(&out, alloc, code);
        i += 6;
    }
    var res = std.ArrayList(u8).empty;
    errdefer res.deinit(alloc);
    try res.appendSlice(alloc, prefix);
    try res.appendSlice(alloc, out.items);
    try res.append(alloc, '"');
    return res.toOwnedSlice(alloc);
}
pub fn eqi(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}
pub fn canonType(alloc: std.mem.Allocator, t0: []const u8) ![]const u8 {
    const t = std.mem.trim(u8, t0, " \t\r\n");
    var name = t;
    var arr = false;
    if (std.mem.endsWith(u8, name, "[]")) {
        arr = true;
        name = std.mem.trim(u8, name[0 .. name.len - 2], " ");
    }
    if (std.mem.lastIndexOfScalar(u8, name, '.')) |d| name = name[d + 1 ..];
    var base: []const u8 = name;
    if (eqi(name, "int") or eqi(name, "int4") or eqi(name, "integer")) base = "integer" else if (eqi(name, "int2")) base = "smallint" else if (eqi(name, "int8")) base = "bigint" else if (eqi(name, "bool")) base = "boolean" else if (eqi(name, "float8")) base = "double precision" else if (eqi(name, "float4")) base = "real" else if (eqi(name, "serial")) base = "integer" else if (eqi(name, "bigserial")) base = "bigint";
    var lbuf: [256]u8 = undefined;
    const low = std.ascii.lowerString(lbuf[0..@min(base.len, lbuf.len)], base[0..@min(base.len, lbuf.len)]);
    if (arr) return std.fmt.allocPrint(alloc, "{s}[]", .{low});
    return alloc.dupe(u8, low);
}
pub fn canonSig(alloc: std.mem.Allocator, args: []const u8) ![]const u8 {
    const a = std.mem.trim(u8, args, " \t\r\n");
    if (a.len == 0) return "";
    if (std.mem.eql(u8, a, "*")) return "*";
    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    var it = std.mem.splitScalar(u8, a, ',');
    var first = true;
    while (it.next()) |part| {
        if (!first) try out.appendSlice(alloc, ", ");
        first = false;
        try out.appendSlice(alloc, try canonType(alloc, part));
    }
    return out.toOwnedSlice(alloc);
}
pub const SetofFunc = struct { body: []const u8, ret: []const u8 };
pub const SchemaObj = struct { schema: []const u8, name: []const u8, kind: enum { table, view, index, sequence } };
pub const SchemaFunc = struct { schema: []const u8, display: []const u8 };
pub const DepDesc = struct { classid: i64, objid: i64, desc: []const u8 };
pub const AdvLock = struct { classid: i64, objid: i64, subid: i64, shared: bool, xact: bool, count: i64 = 1 };
pub const builtin_sigs = [_]struct { name: []const u8, args: []const []const u8, ret: []const u8, strict: bool }{
    .{ .name = "int4pl", .args = &.{ "integer", "integer" }, .ret = "integer", .strict = true },
    .{ .name = "int8pl", .args = &.{ "bigint", "bigint" }, .ret = "bigint", .strict = true },
    .{ .name = "float8pl", .args = &.{ "double precision", "double precision" }, .ret = "double precision", .strict = true },
    .{ .name = "float8mi", .args = &.{ "double precision", "double precision" }, .ret = "double precision", .strict = true },
    .{ .name = "int4larger", .args = &.{ "integer", "integer" }, .ret = "integer", .strict = true },
    .{ .name = "int8inc", .args = &.{"bigint"}, .ret = "bigint", .strict = true },
    .{ .name = "int8inc_any", .args = &.{ "bigint", "any" }, .ret = "bigint", .strict = true },
    .{ .name = "int4_avg_accum", .args = &.{ "bigint[]", "integer" }, .ret = "bigint[]", .strict = true },
    .{ .name = "int8_avg", .args = &.{"bigint[]"}, .ret = "numeric", .strict = true },
    .{ .name = "numeric_avg_accum", .args = &.{ "internal", "numeric" }, .ret = "internal", .strict = true },
    .{ .name = "numeric_avg", .args = &.{"internal"}, .ret = "numeric", .strict = true },
    .{ .name = "numeric_avg_combine", .args = &.{ "internal", "internal" }, .ret = "internal", .strict = true },
    .{ .name = "numeric_avg_serialize", .args = &.{"internal"}, .ret = "bytea", .strict = true },
    .{ .name = "numeric_avg_deserialize", .args = &.{ "bytea", "internal" }, .ret = "internal", .strict = true },
    .{ .name = "numeric_add", .args = &.{ "numeric", "numeric" }, .ret = "numeric", .strict = true },
    .{ .name = "numeric_out", .args = &.{"numeric"}, .ret = "cstring", .strict = true },
    .{ .name = "ordered_set_transition", .args = &.{ "internal", "any" }, .ret = "internal", .strict = true },
    .{ .name = "ordered_set_transition_multi", .args = &.{ "internal", "any" }, .ret = "internal", .strict = true },
    .{ .name = "percentile_disc_final", .args = &.{ "internal", "double precision", "anyelement" }, .ret = "anyelement", .strict = false },
    .{ .name = "rank_final", .args = &.{ "internal", "any" }, .ret = "bigint", .strict = false },
};
pub var dummy_acl_list: std.ArrayList(AclEntry) = .empty;
pub const AclEntry = struct { grantee: []const u8, privs: u8, grantable: u8, grantor: []const u8 };
pub const DefaultPriv = struct { role: []const u8, schema: []const u8, grantee: []const u8 };
pub const TableSnap = struct {
    t: *Table,
    rows_len: usize,
    deleted: []u8 = &.{},
    xmax: []u64 = &.{},
    dead_rows: usize = 0,
};
pub const Savepoint = struct {
    name: []const u8,
    tables: std.ArrayList(TableSnap) = .empty,
    pub fn deinit(self: *Savepoint, gpa: std.mem.Allocator) void {
        gpa.free(self.name);
        for (self.tables.items) |sn| {
            if (sn.deleted.len > 0) gpa.free(sn.deleted);
            if (sn.xmax.len > 0) gpa.free(sn.xmax);
        }
        self.tables.deinit(gpa);
    }
};
pub const AggInfo = struct {
    name: []const u8,
    args: []const u8,
    star: bool,
    ordered: bool,
    hypothetical: bool,
    ret: []const u8,
    stype: []const u8,
    sfunc: []const u8,
    finalfunc: []const u8,
    finalmodify: u8,
    combine: []const u8,
    serial: []const u8,
    deserial: []const u8,
    parallel: []const u8,
    oid: i64,
    comment: []const u8,
};
pub const FnSig = struct { args: []const []const u8, ret: []const u8, strict: bool };
pub const ExclInfo = struct { name: []const u8, table: []const u8, col: []const u8, op: []const u8, am: []const u8 };
pub const HASH_SEED: u64 = 0x7A5B22367996DCFD;
pub const PkInfo = struct { cols: [][]const u8, name: []const u8 };
pub const RelOpt = struct { name: []const u8, value: []const u8 };
pub const RelOptState = struct { opts: []RelOpt = &.{}, toast: []RelOpt = &.{} };
pub var dummy_relopt: RelOptState = .{};
pub const ViewPkDep = struct { view: []const u8, table: []const u8, conname: []const u8 };
pub const HashKey = struct { col: []const u8, int_hash: bool };
pub const HashPart = struct { keys: []HashKey };
pub const RuleInfo = struct {
    name: []const u8,
    event: []const u8,
    table: []const u8,
    also: bool = false,
    nothing: bool = false,
    multi: bool = false,
    conditional: bool = false,
    utility: bool = false,
};
pub const TriggerInfo = struct {
    name: []const u8,
    table: []const u8,
    func: []const u8,
    before: bool = false,
    insert: bool = false,
    update: bool = false,
    delete: bool = false,
};
pub const IdxColMeta = struct { name: []const u8, desc: bool = false, nf: ?bool = null, include: bool = false, expr: bool = false };
pub const IdxMeta = struct { am: []const u8, cols: []IdxColMeta };
pub const IdxFlag = struct { unique: bool = false, primary: bool = false, constraint: bool = false, deferrable: bool = false, deferred: bool = false, expr: bool = false, pred: []const u8 = "" };
pub const OpInfo = struct {
    oid: i64,
    name: []const u8,
    left: []const u8,
    right: []const u8,
    proc: []const u8,
    restrict: []const u8 = "-",
    join_sel: []const u8 = "-",
    commutator: i64 = 0,
    negator: i64 = 0,
    canmerge: bool = false,
    canhash: bool = false,
};
pub const CastInfo = struct {
    src: []const u8,
    dst: []const u8,
    kind: enum { binary, inout, func },
    func: []const u8 = "",
    implicit: bool = false,
};
pub const ConstraintInfo = struct { kind: enum { primary, unique, exclude }, table: []const u8, col: []const u8, cols: []const []const u8 = &.{}, include: []const []const u8 = &.{}, am: []const u8 = "", op: []const u8 = "" };
pub const CheckDef = struct { table: []const u8, text: []const u8 };
pub const Fk = struct { child: []const u8, child_col: []const u8, parent: []const u8, parent_col: []const u8 };
pub const UniqSet = struct { table: []const u8, cols: []const []const u8, name: []const u8, primary: bool = false };
pub const DepEvent = struct { kind: enum { table_typed, function_setof }, name: []const u8, type_name: []const u8 };
pub const EvTrigger = struct {
    func: []const u8,
    enabled: bool = true,
};
pub const ViewDef = struct {
    select_text: []const u8,
    deparse: []const u8,
    ctid_kind: u8 = 0,
    ctid_source: []const u8 = "",
    invoker: bool = false,
};
pub const RelLock = struct { oid: i64, mode: []const u8 };
pub const PreparedStmt = struct {
    text: []const u8,
    inner: []const u8,
    params: []const []const u8,
    results: []const []const u8,
    generic: i64 = 0,
    custom: i64 = 0,
};
pub fn freePrepared(gpa: std.mem.Allocator, ps: PreparedStmt) void {
    gpa.free(ps.text);
    gpa.free(ps.inner);
    for (ps.params) |x| gpa.free(x);
    if (ps.params.len > 0) gpa.free(ps.params);
    for (ps.results) |x| gpa.free(x);
    if (ps.results.len > 0) gpa.free(ps.results);
}
pub fn arrayLiteral(alloc: std.mem.Allocator, items: []const []const u8) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    try out.append(alloc, '{');
    for (items, 0..) |it, i| {
        if (i > 0) try out.append(alloc, ',');
        var quote = it.len == 0;
        for (it) |ch| {
            if (!(std.ascii.isLower(ch) or std.ascii.isDigit(ch) or ch == '_' or ch == ' ')) {
                quote = true;
                break;
            }
        }
        if (!quote and std.mem.indexOfScalar(u8, it, ' ') != null) quote = true;
        if (quote) try out.append(alloc, '"');
        try out.appendSlice(alloc, it);
        if (quote) try out.append(alloc, '"');
    }
    try out.append(alloc, '}');
    return out.toOwnedSlice(alloc);
}
pub fn oneText(alloc: std.mem.Allocator, t: []const u8) ![]Value {
    const row = try alloc.alloc(Value, 1);
    row[0] = .{ .text = t };
    return row;
}
pub const CompRec = struct { code: u8, hash: u64 };
pub const Engine = struct {
    gpa: std.mem.Allocator,
    io: ?std.Io = null,
    or_tick: u64 = 0,
    tables: std.StringHashMap(*Table),
    columnar: std.StringHashMap(*columnar.Table),
    ddl_objects: std.StringHashMap(void),
    ddl_fn_counts: std.StringHashMap(usize),
    roles: std.StringHashMap(RoleState),
    role_members: std.ArrayList(Membership) = .empty,
    role_comments: std.StringHashMap([]const u8) = undefined,
    prepared_xacts: std.ArrayList(PreparedXact) = .empty,
    text_comp: std.AutoHashMap(u64, CompRec) = undefined, text_comp_content: std.AutoHashMap(u64, u8) = undefined,
    row_comp_ptr: std.AutoHashMap(usize, u8) = undefined, forced_comp_code: u8 = 0,
    sql_funcs: std.StringHashMap([]const u8),
    plpgsql_funcs: std.StringHashMap([]const u8),
    stable_funcs: std.StringHashMap(void),
    sql_args: std.StringHashMap([]const u8),
    txid_committed: std.AutoHashMap(u64, void),
    txid_aborted: std.AutoHashMap(u64, void),
    txid_reported: bool = false,
    collations: std.StringHashMap(u8),
    opening_portal: ?[]const u8 = null,
    login_triggers: std.StringHashMap(EvTrigger),
    domains: std.StringHashMap([]const u8),
    composite_defs: std.StringHashMap([]const u8),
    checks: std.StringHashMap(CheckDef),
    domain_nonnull: std.StringHashMap(void),
    domain_oids: std.StringHashMap(i64),
    domain_defaults: std.StringHashMap([]const u8),
    stats_defs: std.StringHashMap([]const u8),
    stats_rel_oids: std.StringHashMap(i64),
    atomic_funcs: std.StringHashMap(void),
    info_tables: std.StringHashMap(*Table),
    index_ams: std.StringHashMap([]const u8),
    composites: std.StringHashMap([]const ColumnDef),
    enums: std.StringHashMap(void),
    typed_tables: std.StringHashMap([]const u8),
    setof_funcs: std.StringHashMap(SetofFunc),
    constraints: std.StringHashMap(ConstraintInfo),
    dep_events: std.ArrayList(DepEvent),
    table_oids: std.StringHashMap(i64),
    search_path: []const u8,
    schema_oids: std.StringHashMap(i64),
    schema_objects: std.ArrayList(SchemaObj),
    index_expr_funcs: std.StringHashMap([]const u8),
    schema_funcs: std.ArrayList(SchemaFunc),
    sequences: std.StringHashMap(void),
    seq_vals: std.StringHashMap(i64),
    partitioned: std.StringHashMap(void),
    shell_types: std.StringHashMap(void),
    base_types: std.StringHashMap(i64),
    casts: std.StringHashMap(CastInfo),
    revoked: std.StringHashMap(void),
    func_rets: std.StringHashMap([]const u8),
    insert_revoked: std.StringHashMap(void),
    table_seq: std.StringHashMap(i64),
    ops: std.StringHashMap(OpInfo),
    index_meta: std.StringHashMap(IdxMeta),
    rules: std.StringHashMap(RuleInfo),
    hash_parts: std.StringHashMap(HashPart),
    table_pks: std.StringHashMap(PkInfo),
    relopts: std.StringHashMap(RelOptState),
    zero_size: std.StringHashMap(void),
    excl_defs: std.ArrayList(ExclInfo),
    aggs: std.StringHashMap(AggInfo),
    agg_seq: std.ArrayList([]const u8),
    func_strict: std.StringHashMap(bool),
    next_agg_oid: i64 = 90000,
    cur_cmd: u32 = 0,
    next_cmd: u32 = 0,
    combo_next: u32 = 0,
    cmd_txid: u64 = 0,
    savepoints: std.ArrayList(Savepoint),
    acls: std.StringHashMap(std.ArrayList(AclEntry)),
    owners: std.StringHashMap([]const u8),
    owner_order: std.ArrayList([]const u8),
    default_privs: std.ArrayList(DefaultPriv),
    comp_oids: std.StringHashMap(i64),
    part_parent: std.StringHashMap([]const u8),
    rel_locks: std.ArrayList(RelLock),
    idx_flags: std.StringHashMap(IdxFlag),
    idx_invalid: std.StringHashMap(void),
    uniq_sets: std.ArrayList(UniqSet),
    part_key: std.StringHashMap([]const u8),
    part_bound: std.StringHashMap([]const u8),
    replident: std.StringHashMap(u8),
    replident_idx: std.StringHashMap([]const u8),
    idx_parent: std.StringHashMap([]const u8),
    adv_locks: std.ArrayList(AdvLock),
    excl_ops: std.StringHashMap([]const u8),
    cat_scratch: std.ArrayList([]const u8),
    view_pk_deps: std.ArrayList(ViewPkDep),
    triggers: std.StringHashMap(TriggerInfo),
    foreign_tables: std.StringHashMap(void) = undefined,
    func_oids: std.StringHashMap(i64),
    next_op_oid: i64 = 28001,
    next_table_seq: i64 = 0,
    func_argtypes: std.StringHashMap([]const []const u8),
    cast_oids: std.StringHashMap(i64),
    dep_descs: std.ArrayList(DepDesc),
    next_cast_oid: i64 = 26001,
    next_func_oid: i64 = 27001,
    next_type_oid: i64 = 20001,
    matviews: std.StringHashMap([]const u8), matview_defs: std.StringHashMap([]const u8) = undefined, matview_nodata: std.StringHashMap(void) = undefined,
    settings: std.StringHashMap([]const u8),
    index_oids: std.StringHashMap(i64),
    index_expr: std.StringHashMap(void),
    next_index_oid: i64 = 30001,
    prepared: std.StringHashMap(PreparedStmt),
    views: std.StringHashMap(ViewDef),
    timezone_buf: [64]u8 = undefined,
    timezone_len: usize = 3,
    role_buf: [64]u8 = undefined,
    role_len: usize = 0,
    prep_order: std.ArrayList([]const u8),
    unique_idx: std.StringHashMap([]const u8),
    index_names: std.StringHashMap([]const u8),
    client_encoding_buf: [32]u8 = [_]u8{ 'U', 'T', 'F', '8', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
    client_encoding_len: usize = 4,
    shadowed_tables: std.StringHashMap(*Table),
    table_ver: std.StringHashMap(u64) = undefined,
    float_counts: std.StringHashMap(FloatCountEntry),
    temp_counts: std.StringHashMap(FloatCountEntry),
    agg_ctx: ?AggCtx = null,
    agg_exprs: []const *sql.Expr = &.{},
    wal: ?wal_mod.Wal = null,
    /// 0 = read committed (default), 1 = repeatable read, 2 = serializable.
    isolation: u8 = 0,
    lock_flag: std.atomic.Value(bool) = .init(false),
    /// Bumped by every executed DDL statement; observable via SHOW schema_version.
    schema_version: u64 = 1,
    fks: std.ArrayListUnmanaged(Fk) = .empty,
    /// True while executing INSERT ... ON CONFLICT DO NOTHING.
    suppress_dup: bool = false,
    tbl_locks: std.ArrayListUnmanaged(TblLock) = .empty,
    txn_lock: SpinLock = .{},
    default_txn: TxnCtx = .{},
    next_txid: u64 = 1,
    open_txns: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    background_gc: bool = false,
    scratch_pool: std.ArrayList([]u8) = .empty,
    scratch_lock: SpinLock = .{},
    id_lock: SpinLock = .{},
    catalog_lock: SpinLock = .{},
    catalogs_fresh: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    wb_dirty: std.ArrayList(u32) = .empty,
    wb_full: bool = true,
    sel_feedback: std.ArrayList(SelFeedback) = .empty,
    mut_rows: usize = 0,
    replaying: bool = false,
    index_remap: ?[]const u32 = null,
    scan_counts: std.ArrayList(ScanCount) = .empty,
    costs_calibrated: bool = false,
    cost_scan_row: f64 = COST_SCAN_ROW_NS,
    cost_index_row: f64 = 18.0,
    cost_index_probe: f64 = 1000.0,
    costs_restored: bool = false,
    snapshot_path: ?[]const u8 = null,
    costs_dirty: bool = false,
    last_cost_save_ns: u64 = 0,
    wb_write_ns_byte: f64 = 1.0,
    wb_encode_ns_row: f64 = 60.0,
    wb_replay_ns_row: f64 = 250.0,
    wb_samples: usize = 0,
    compact_row_ns: f64 = COST_COMPACT_ROW_NS,
    compact_samples: usize = 0,
    scan_samples: usize = 0,
    cost_str_raw_row: f64 = 0.60,
    cost_str_dict_row: f64 = 0.12,
    str_samples_raw: usize = 0,
    str_samples_dict: usize = 0,
    columnar_version: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    in_flight: std.ArrayList(u64) = .empty,
    auto_txid: u64 = 0,
    auto_snapshot: u64 = 0,
    pub const PartitionRoute = struct { child: []const u8, row: []Value };
    pub const DictSemi = struct { ci: usize, mask: []const u8, negated: bool, has_null: bool, est_rows: usize };
    pub const RegKind = enum { oper, operator, proc, procedure, class, type, collation, role, namespace };
    pub const RegQual = struct { schema: ?[]const u8 = null, name: []const u8, extra: usize = 0, args: ?[]const u8 = null, has_paren: bool = false, closed: bool = false };
    pub const RegFn = struct { name: []const u8, args: []const []const u8 };
    pub const reg_fns = [_]RegFn{
        .{ .name = "now", .args = &.{} },
        .{ .name = "abs", .args = &.{"numeric"} },
        .{ .name = "abs", .args = &.{"integer"} },
        .{ .name = "abs", .args = &.{"bigint"} },
        .{ .name = "abs", .args = &.{"smallint"} },
        .{ .name = "abs", .args = &.{"double precision"} },
        .{ .name = "abs", .args = &.{"real"} },
        .{ .name = "length", .args = &.{"text"} },
        .{ .name = "lower", .args = &.{"text"} },
        .{ .name = "upper", .args = &.{"text"} },
        .{ .name = "substr", .args = &.{ "text", "integer" } },
        .{ .name = "substr", .args = &.{ "text", "integer", "integer" } },
        .{ .name = "format", .args = &.{"text"} },
        .{ .name = "concat", .args = &.{} },
        .{ .name = "coalesce", .args = &.{} },
        .{ .name = "count", .args = &.{} },
        .{ .name = "sum", .args = &.{} },
        .{ .name = "avg", .args = &.{} },
        .{ .name = "min", .args = &.{} },
        .{ .name = "max", .args = &.{} },
    };
    pub const RegOp = struct { sym: []const u8, left: []const u8, right: []const u8 };
    pub const reg_ops = [_]RegOp{
        .{ .sym = "||/", .left = "", .right = "double precision" }, .{ .sym = "+", .left = "integer", .right = "integer" },                   .{ .sym = "+", .left = "bigint", .right = "bigint" },
        .{ .sym = "+", .left = "numeric", .right = "numeric" },     .{ .sym = "+", .left = "double precision", .right = "double precision" }, .{ .sym = "-", .left = "integer", .right = "integer" },
        .{ .sym = "-", .left = "bigint", .right = "bigint" },       .{ .sym = "-", .left = "numeric", .right = "numeric" },                   .{ .sym = "-", .left = "double precision", .right = "double precision" },
        .{ .sym = "*", .left = "integer", .right = "integer" },     .{ .sym = "*", .left = "bigint", .right = "bigint" },                     .{ .sym = "*", .left = "numeric", .right = "numeric" },
        .{ .sym = "/", .left = "integer", .right = "integer" },     .{ .sym = "/", .left = "numeric", .right = "numeric" },                   .{ .sym = "=", .left = "integer", .right = "integer" },
        .{ .sym = "=", .left = "text", .right = "text" },           .{ .sym = "<>", .left = "integer", .right = "integer" },                  .{ .sym = "<", .left = "integer", .right = "integer" },
        .{ .sym = ">", .left = "integer", .right = "integer" },     .{ .sym = "<=", .left = "integer", .right = "integer" },                  .{ .sym = ">=", .left = "integer", .right = "integer" },
        .{ .sym = "||", .left = "text", .right = "text" },
    };
    pub const FSP = "                                ";
    pub const ReclaimStats = struct { segments: usize = 0, rows: usize = 0, blocks_dropped: usize = 0 };
    pub const ExtraPlan = struct {
        xl: []const usize = &.{},
        xr: []const usize = &.{},
        nx: usize = 0,
        lf: []const *sql.Expr = &.{},
        nlf: usize = 0,
        rf: []const *sql.Expr = &.{},
        nrf: usize = 0,
        pc: []const *sql.Expr = &.{},
        npc: usize = 0,
        nl: usize = 0,
    };
    pub const JoinedDist = struct { pairs: f64, kd: KeyDist };
    pub const FNode = struct { name: []const u8, alias: ?[]const u8, t: *Table, ct: *columnar.Table };
    pub const FEdge = struct { a: usize, ca: usize, b: usize, cb: usize };
    pub const TupleEntry = struct { map: std.StringHashMap(u32) };
    pub const NeighborFan = struct {
        name: []const u8,
        alias: ?[]const u8,
        t: *Table,
        center_cols: [8]usize = @splat(0),
        other_cols: [8]usize = @splat(0),
        ncols: usize = 0,
        tuple: std.StringHashMap(u32) = undefined,
    };
    pub const MFEdge = struct {
        a: usize,
        b: usize,
        pairs: [8][2]usize = undefined,
        np: usize = 0,
    };
    pub const FusedSpec = struct { kind: u8, expr: ?*sql.Expr, name: []const u8 };
    pub const KeyPred = struct { op: sql.BinOp, lit: Value };
    pub const FilterSel = struct {
        sel: f64 = 1.0,
        map_pass: f64 = 0.0,
        res_frac: f64 = 0.0,
        sampled: bool = false,
        has_map: bool = false,
    };
    pub const costWidth = @import("engine/plan.zig").costWidth;
    pub const costSeq = @import("engine/plan.zig").costSeq;
    pub const costConstlike = @import("engine/plan.zig").costConstlike;
    pub const costPredCol = @import("engine/plan.zig").costPredCol;
    pub const findIndexForCol = @import("engine/plan.zig").findIndexForCol;
    pub const costIndex = @import("engine/plan.zig").costIndex;
    pub const costBitmapIndex = @import("engine/plan.zig").costBitmapIndex;
    pub const costBitmap = @import("engine/plan.zig").costBitmap;
    pub const planScan = @import("engine/plan.zig").planScan;
    pub const buildRowIndex = @import("engine/plan.zig").buildRowIndex;
    pub const rowIndexFor = @import("engine/plan.zig").rowIndexFor;
    pub const eqPredInfo = @import("engine/plan.zig").eqPredInfo;
    pub const appendTableRow = @import("engine/plan.zig").appendTableRow;
    pub const costNode = @import("engine/plan.zig").costNode;
    pub const seqOff = @import("engine/plan.zig").seqOff;
    pub const explainCosts = @import("engine/plan.zig").explainCosts;
    pub const joinChoice = @import("engine/plan.zig").joinChoice;
    pub const explainJoinCosts = @import("engine/plan.zig").explainJoinCosts;
    pub const execExplain = @import("engine/plan.zig").execExplain;
    pub const execExplainOff = @import("engine/plan.zig").execExplainOff;
    pub const execAnalyze = @import("engine/plan.zig").execAnalyze;
    pub const ensureStats = @import("engine/plan.zig").ensureStats;
    pub const enforceChecks = @import("engine/dml.zig").enforceChecks;
    pub const enforceForeignKeys = @import("engine/dml.zig").enforceForeignKeys;
    pub const execInsertSelect = @import("engine/dml.zig").execInsertSelect;
    pub const copyFromData = @import("engine/dml.zig").copyFromData;
    pub const emitCopyProgress = @import("engine/dml.zig").emitCopyProgress;
    pub const execCopy = @import("engine/dml.zig").execCopy;
    pub const copyRuleError = @import("engine/dml.zig").copyRuleError;
    pub const copyDmlParts = @import("engine/dml.zig").copyDmlParts;
    pub const copyBeforeIds = @import("engine/dml.zig").copyBeforeIds;
    pub const runCopyTriggers = @import("engine/dml.zig").runCopyTriggers;
    pub const runTrigger = @import("engine/dml.zig").runTrigger;
    pub const execCopyDml = @import("engine/dml.zig").execCopyDml;
    pub const copyCell = @import("engine/dml.zig").copyCell;
    pub const execCopyTo = @import("engine/dml.zig").execCopyTo;
    pub const forceQuoted = @import("engine/dml.zig").forceQuoted;
    pub const copyRow = @import("engine/dml.zig").copyRow;
    pub const truncateTree = @import("engine/dml.zig").truncateTree;
    pub const execInsert = @import("engine/dml.zig").execInsert;
    pub const execUpdate = @import("engine/dml.zig").execUpdate;
    pub const execDelete = @import("engine/dml.zig").execDelete;
    pub const returningResult = @import("engine/dml.zig").returningResult;
    pub const isDefaultExpr = @import("engine/dml.zig").isDefaultExpr;
    pub const noteSerialValues = @import("engine/dml.zig").noteSerialValues;
    pub const applyColumnDefault = @import("engine/dml.zig").applyColumnDefault;
    pub const validateInsertNotNull = @import("engine/dml.zig").validateInsertNotNull;
    pub const checkNotNull = @import("engine/dml.zig").checkNotNull;
    pub const savepointCreate = @import("engine/dml.zig").savepointCreate;
    pub const savepointRollbackTo = @import("engine/dml.zig").savepointRollbackTo;
    pub const savepointRelease = @import("engine/dml.zig").savepointRelease;
    pub const gcTick = @import("engine/dml.zig").gcTick;
    pub const maybeAutoVacuum = @import("engine/dml.zig").maybeAutoVacuum;
    pub const noteDeadSlot = @import("engine/dml.zig").noteDeadSlot;
    pub const noteFreeSlot = @import("engine/dml.zig").noteFreeSlot;
    pub const sortFreeSlots = @import("engine/dml.zig").sortFreeSlots;
    pub const reclaimFreeSegments = @import("engine/dml.zig").reclaimFreeSegments;
    pub const truncateDeadTail = @import("engine/dml.zig").truncateDeadTail;
    pub const reclaimSegments = @import("engine/dml.zig").reclaimSegments;
    pub const compactTable = @import("engine/dml.zig").compactTable;
    pub const learnAlpha = @import("engine/dml.zig").learnAlpha;
    pub const learnWrite = @import("engine/dml.zig").learnWrite;
    pub const learnEncode = @import("engine/dml.zig").learnEncode;
    pub const noteReplaySample = @import("engine/dml.zig").noteReplaySample;
    pub const refreshWbTrailer = @import("engine/dml.zig").refreshWbTrailer;
    pub const checkpointCosts = @import("engine/dml.zig").checkpointCosts;
    pub const flushCosts = @import("engine/dml.zig").flushCosts;
    pub const flushCostsNow = @import("engine/dml.zig").flushCostsNow;
    pub const restoreWbCosts = @import("engine/dml.zig").restoreWbCosts;
    pub const loadWbCosts = @import("engine/dml.zig").loadWbCosts;
    pub const saveSnapshotFile = @import("engine/dml.zig").saveSnapshotFile;
    pub const compactIfDense = @import("engine/dml.zig").compactIfDense;
    pub const deadBlocks = @import("engine/dml.zig").deadBlocks;
    pub const compactionWorthIt = @import("engine/dml.zig").compactionWorthIt;
    pub const markVacuumSize = @import("engine/dml.zig").markVacuumSize;
    pub const execVacuum = @import("engine/dml.zig").execVacuum;
    pub const evalCall = @import("engine/exec.zig").evalCall;
    pub const srfEval = @import("engine/exec.zig").srfEval;
    pub const execSelect = @import("engine/exec.zig").execSelect;
    pub const execSimple = @import("engine/exec.zig").execSimple;
    pub const applyTail = @import("engine/exec.zig").applyTail;
    pub const runAggregated = @import("engine/exec.zig").runAggregated;
    pub const filterParallel = @import("engine/exec.zig").filterParallel;
    pub const aggregateSerial = @import("engine/exec.zig").aggregateSerial;
    pub const aggregateParallel = @import("engine/exec.zig").aggregateParallel;
    pub const projectCtx = @import("engine/exec.zig").projectCtx;
    pub const updateAcc = @import("engine/exec.zig").updateAcc;
    pub const project = @import("engine/exec.zig").project;
    pub const runWindowed = @import("engine/exec.zig").runWindowed;
    pub const runOrderedAgg = @import("engine/exec.zig").runOrderedAgg;
    pub const tieEq = @import("engine/exec.zig").tieEq;
    pub const sortByOrder = @import("engine/exec.zig").sortByOrder;
    pub const init = @import("engine/runtime.zig").init;
    pub const deinit = @import("engine/runtime.zig").deinit;
    pub const markDirty = @import("engine/runtime.zig").markDirty;
    pub const analyzeAll = @import("engine/runtime.zig").analyzeAll;
    pub const noteScan = @import("engine/runtime.zig").noteScan;
    pub const scansOf = @import("engine/runtime.zig").scansOf;
    pub const nowNs = @import("engine/runtime.zig").nowNs;
    pub const calibrateCostsFor = @import("engine/runtime.zig").calibrateCostsFor;
    pub const selCorrection = @import("engine/runtime.zig").selCorrection;
    pub const recordJoinFeedback = @import("engine/runtime.zig").recordJoinFeedback;
    pub const borrowScratch = @import("engine/runtime.zig").borrowScratch;
    pub const returnScratch = @import("engine/runtime.zig").returnScratch;
    pub const tempTables = @import("engine/runtime.zig").tempTables;
    pub const tempColumnar = @import("engine/runtime.zig").tempColumnar;
    pub const sqs = @import("engine/runtime.zig").sqs;
    pub const sqe = @import("engine/runtime.zig").sqe;
    pub const corrList = @import("engine/runtime.zig").corrList;
    pub const find = @import("engine/runtime.zig").find;
    pub const findRaw = @import("engine/runtime.zig").findRaw;
    pub const createIfMissing = @import("engine/runtime.zig").createIfMissing;
    pub const checkUnique = @import("engine/runtime.zig").checkUnique;
    pub const routeHashPartition = @import("engine/runtime.zig").routeHashPartition;
    pub const partitionKeyExpr = @import("engine/runtime.zig").partitionKeyExpr;
    pub const partitionKeyValue = @import("engine/runtime.zig").partitionKeyValue;
    pub const mapRowToChild = @import("engine/runtime.zig").mapRowToChild;
    pub const parentColMap = @import("engine/runtime.zig").parentColMap;
    pub const routePartition = @import("engine/runtime.zig").routePartition;
    pub const insertRow = @import("engine/runtime.zig").insertRow;
    pub const columnarMatchesRows = @import("engine/runtime.zig").columnarMatchesRows;
    pub const findSemiLeaf = @import("engine/runtime.zig").findSemiLeaf;
    pub const resolveSameColIds = @import("engine/runtime.zig").resolveSameColIds;
    pub const applyIdSet = @import("engine/runtime.zig").applyIdSet;
    pub const maskRows = @import("engine/runtime.zig").maskRows;
    pub const estimateSemiAndTree = @import("engine/runtime.zig").estimateSemiAndTree;
    pub const sameColUnionRows = @import("engine/runtime.zig").sameColUnionRows;
    pub const dictIdOf = @import("engine/runtime.zig").dictIdOf;
    pub const sameColCount = @import("engine/runtime.zig").sameColCount;
    pub const semiUnderAndExpr = @import("engine/runtime.zig").semiUnderAndExpr;
    pub const containsLeaf = @import("engine/runtime.zig").containsLeaf;
    pub const estimateSemiExpr = @import("engine/runtime.zig").estimateSemiExpr;
    pub const walkSemiResiduals = @import("engine/runtime.zig").walkSemiResiduals;
    pub const accumulateResidualSel = @import("engine/runtime.zig").accumulateResidualSel;
    pub const buildDictSemi = @import("engine/runtime.zig").buildDictSemi;
    pub const dropColumnar = @import("engine/runtime.zig").dropColumnar;
    pub const dropRowsForBench = @import("engine/runtime.zig").dropRowsForBench;
    pub const fillDummyRowsForBench = @import("engine/runtime.zig").fillDummyRowsForBench;
    pub const installColumnarForLoad = @import("engine/runtime.zig").installColumnarForLoad;
    pub const buildColumnar = @import("engine/runtime.zig").buildColumnar;
    pub const buildColumnarInner = @import("engine/runtime.zig").buildColumnarInner;
    pub const setTxnContext = @import("engine/runtime.zig").setTxnContext;
    pub const resetTxnContext = @import("engine/runtime.zig").resetTxnContext;
    pub const txnCtx = @import("engine/runtime.zig").txnCtx;
    pub const inTxn = @import("engine/runtime.zig").inTxn;
    pub const snap = @import("engine/runtime.zig").snap;
    pub const curTxid = @import("engine/runtime.zig").curTxid;
    pub const openWal = @import("engine/runtime.zig").openWal;
    pub const replayWal = @import("engine/runtime.zig").replayWal;
    pub const isolationName = @import("engine/runtime.zig").isolationName;
    pub const lockTable = @import("engine/runtime.zig").lockTable;
    pub const releaseLocks = @import("engine/runtime.zig").releaseLocks;
    pub const applyWalTail = @import("engine/runtime.zig").applyWalTail;
    pub const beginAutoSnapshot = @import("engine/runtime.zig").beginAutoSnapshot;
    pub const beginTxn = @import("engine/runtime.zig").beginTxn;
    pub const logStmt = @import("engine/runtime.zig").logStmt;
    pub const clearXactAdv = @import("engine/runtime.zig").clearXactAdv;
    pub const commitTxn = @import("engine/runtime.zig").commitTxn;
    pub const rollbackTxn = @import("engine/runtime.zig").rollbackTxn;
    pub const removeInFlight = @import("engine/runtime.zig").removeInFlight;
    pub const isInFlight = @import("engine/runtime.zig").isInFlight;
    pub const visibleRow = @import("engine/runtime.zig").visibleRow;
    pub const txSnapshot = @import("engine/runtime.zig").txSnapshot;
    pub const adoptColumnar = @import("engine/runtime.zig").adoptColumnar;
    pub const columnarTable = @import("engine/runtime.zig").columnarTable;
    pub const isLazy = @import("engine/runtime.zig").isLazy;
    pub const materialize = @import("engine/runtime.zig").materialize;
    pub const rowCount = @import("engine/runtime.zig").rowCount;
    pub const findColumnar = @import("engine/runtime.zig").findColumnar;
    pub const rewriteAliasExpr = @import("engine/runtime.zig").rewriteAliasExpr;
    pub const rewriteAliases = @import("engine/runtime.zig").rewriteAliases;
    pub const rewriteSelectExprs = @import("engine/runtime.zig").rewriteSelectExprs;
    pub const expandGroupAliases = @import("engine/runtime.zig").expandGroupAliases;
    pub const execGroupingSets = @import("engine/runtime.zig").execGroupingSets;
    pub const clearNotices = @import("engine/runtime.zig").clearNotices;
    pub const exec = @import("engine/runtime.zig").exec;
    pub const isCompressibleTypeName = @import("engine/runtime.zig").isCompressibleTypeName;
    pub const compressionCode = @import("engine/runtime.zig").compressionCode;
    pub const compKey = @import("engine/runtime.zig").compKey;
    pub const compCodeForRow = @import("engine/runtime.zig").compCodeForRow;
    pub const rowCompAt = @import("engine/runtime.zig").rowCompAt;
    pub const setRowComp = @import("engine/runtime.zig").setRowComp;
    pub const noteTextCompression = @import("engine/runtime.zig").noteTextCompression;
    pub const execCreate = @import("engine/runtime.zig").execCreate;
    pub const execInnerStmt = @import("engine/runtime.zig").execInnerStmt;
    pub const paramTypeNameOfExpr = @import("engine/runtime.zig").paramTypeNameOfExpr;
    pub const typeCompatible = @import("engine/runtime.zig").typeCompatible;
    pub const knownTypeName = @import("engine/runtime.zig").knownTypeName;
    pub const maxParamIdx = @import("engine/runtime.zig").maxParamIdx;
    pub const self_maxParamIdx = @import("engine/runtime.zig").self_maxParamIdx;
    pub const inferParamFromExpr = @import("engine/runtime.zig").inferParamFromExpr;
    pub const colTypeOfExpr = @import("engine/runtime.zig").colTypeOfExpr;
    pub const inferResultOfExpr = @import("engine/runtime.zig").inferResultOfExpr;
    pub const qualifiedPrefix = @import("engine/runtime.zig").qualifiedPrefix;
    pub const lowerDup = @import("engine/runtime.zig").lowerDup;
    pub const deparseDefault = @import("engine/runtime.zig").deparseDefault;
    pub const execCreateComposite = @import("engine/runtime.zig").execCreateComposite;
    pub const execCreateEnum = @import("engine/runtime.zig").execCreateEnum;
    pub const execCreateTableOf = @import("engine/runtime.zig").execCreateTableOf;
    pub const execAlterTableTyped = @import("engine/runtime.zig").execAlterTableTyped;
    pub const execDropType = @import("engine/runtime.zig").execDropType;
    pub const setSearchPath = @import("engine/runtime.zig").setSearchPath;
    pub const currentSearchPath = @import("engine/runtime.zig").currentSearchPath;
    pub const resolveCreateName = @import("engine/runtime.zig").resolveCreateName;
    pub const resolveTableName = @import("engine/runtime.zig").resolveTableName;
    pub const isRevoked = @import("engine/runtime.zig").isRevoked;
    pub const ensureSchemaDesc = @import("engine/runtime.zig").ensureSchemaDesc;
    pub const findOpByName = @import("engine/runtime.zig").findOpByName;
    pub const execAlterOperator = @import("engine/runtime.zig").execAlterOperator;
    pub const execDoBlock = @import("engine/runtime.zig").execDoBlock;
    pub const arrayStrings = @import("engine/runtime.zig").arrayStrings;
    pub const setIdxFlag = @import("engine/runtime.zig").setIdxFlag;
    pub const idxFlag = @import("engine/runtime.zig").idxFlag;
    pub const createConstraintIndex = @import("engine/runtime.zig").createConstraintIndex;
    pub const addUniqSet = @import("engine/runtime.zig").addUniqSet;
    pub const fmtKeyVals = @import("engine/runtime.zig").fmtKeyVals;
    pub const fmtColsList = @import("engine/runtime.zig").fmtColsList;
    pub const checkUniqueBuild = @import("engine/runtime.zig").checkUniqueBuild;
    pub const checkUniqueInsert = @import("engine/runtime.zig").checkUniqueInsert;
    pub const checkUniqueInsertSkip = @import("engine/runtime.zig").checkUniqueInsertSkip;
    pub const applyUniqSpecs = @import("engine/runtime.zig").applyUniqSpecs;
    pub const recordIndexMeta = @import("engine/runtime.zig").recordIndexMeta;
    pub const indexAm = @import("engine/runtime.zig").indexAm;
    pub const amByName = @import("engine/runtime.zig").amByName;
    pub const amFromOid = @import("engine/ddl.zig").amFromOid;
    pub const amProp = @import("engine/ddl.zig").amProp;
    pub const indexProp = @import("engine/ddl.zig").indexProp;
    pub const colProp = @import("engine/ddl.zig").colProp;
    pub const typeOid = @import("engine/ddl.zig").typeOid;
    pub const funcDisplay = @import("engine/ddl.zig").funcDisplay;
    pub const valueTypeName = @import("engine/ddl.zig").valueTypeName;
    pub const applyBaseCast = @import("engine/ddl.zig").applyBaseCast;
    pub const regKindOf = @import("engine/ddl.zig").regKindOf;
    pub const regUnquote = @import("engine/ddl.zig").regUnquote;
    pub const regParseQual = @import("engine/ddl.zig").regParseQual;
    pub const regKnownCollation = @import("engine/ddl.zig").regKnownCollation;
    pub const regTypeCanon = @import("engine/ddl.zig").regTypeCanon;
    pub const regTypeKnown = @import("engine/ddl.zig").regTypeKnown;
    pub const regSchemaExists = @import("engine/ddl.zig").regSchemaExists;
    pub const regRoleExists = @import("engine/ddl.zig").regRoleExists;
    pub const regProcExists = @import("engine/ddl.zig").regProcExists;
    pub const regProcSigExists = @import("engine/ddl.zig").regProcSigExists;
    pub const resolveReg = @import("engine/ddl.zig").resolveReg;
    pub const regTypmod = @import("engine/ddl.zig").regTypmod;
    pub const regFormatType = @import("engine/ddl.zig").regFormatType;
    pub const concatTypeName = @import("engine/ddl.zig").concatTypeName;
    pub const expandVariadic = @import("engine/ddl.zig").expandVariadic;
    pub const evalArgTypeName = @import("engine/ddl.zig").evalArgTypeName;
    pub const execInsertDefault = @import("engine/ddl.zig").execInsertDefault;
    pub const execMaintenance = @import("engine/ddl.zig").execMaintenance;
    pub const sqlLiteral = @import("engine/ddl.zig").sqlLiteral;
    pub const plpgsqlSubst = @import("engine/ddl.zig").plpgsqlSubst;
    pub const plpgsqlExecText = @import("engine/ddl.zig").plpgsqlExecText;
    pub const evalPlpgsqlBody = @import("engine/ddl.zig").evalPlpgsqlBody;
    pub const execRenameSchema = @import("engine/ddl.zig").execRenameSchema;
    pub const splitSchemaElements = @import("engine/ddl.zig").splitSchemaElements;
    pub const resolveSchemaTable = @import("engine/ddl.zig").resolveSchemaTable;
    pub const rewriteViewFrom = @import("engine/ddl.zig").rewriteViewFrom;
    pub const execCreateSchema = @import("engine/ddl.zig").execCreateSchema;
    pub const srcForSchemaElement = @import("engine/ddl.zig").srcForSchemaElement;
    pub const parsedTableName = @import("engine/ddl.zig").parsedTableName;
    pub const addSchemaObj = @import("engine/ddl.zig").addSchemaObj;
    pub const cleanupSchema = @import("engine/ddl.zig").cleanupSchema;
    pub const objKind = @import("engine/ddl.zig").objKind;
    pub const execDropSchema = @import("engine/ddl.zig").execDropSchema;
    pub const firstUnknownCol = @import("engine/ddl.zig").firstUnknownCol;
    pub const validateViewSelect = @import("engine/ddl.zig").validateViewSelect;
    pub const execCreateView = @import("engine/ddl.zig").execCreateView;
    pub const execDropView = @import("engine/ddl.zig").execDropView;
    pub const deparseViewExpr = @import("engine/ddl.zig").deparseViewExpr;
    pub const deparseViewSelect = @import("engine/ddl.zig").deparseViewSelect;
    pub const collectRelCols = @import("engine/ddl.zig").collectRelCols;
    pub const ambiguousInExpr = @import("engine/ddl.zig").ambiguousInExpr;
    pub const groupKeyCovers = @import("engine/ddl.zig").groupKeyCovers;
    pub const checkGroupSemantics = @import("engine/ddl.zig").checkGroupSemantics;
    pub const runtimeExists = @import("engine/ddl.zig").runtimeExists;
    pub const execPrepare = @import("engine/ddl.zig").execPrepare;
    pub const fromColumns = @import("engine/ddl.zig").fromColumns;
    pub const notePreparedPlan = @import("engine/ddl.zig").notePreparedPlan;
    pub const execExecute = @import("engine/ddl.zig").execExecute;
    pub const execDeallocate = @import("engine/ddl.zig").execDeallocate;
    pub const scanFromTerm = @import("engine/ddl.zig").scanFromTerm;
    pub const execExtraFrom = @import("engine/ddl.zig").execExtraFrom;
    pub const colsForResult = @import("engine/ddl.zig").colsForResult;
    pub const termName = @import("engine/ddl.zig").termName;
    pub const cursors = @import("engine/ddl.zig").cursors;
    pub const clearSqlCursors = @import("engine/ddl.zig").clearSqlCursors;
    pub const execDeclareCursor = @import("engine/ddl.zig").execDeclareCursor;
    pub const execFetchCursor = @import("engine/ddl.zig").execFetchCursor;
    pub const execCloseCursor = @import("engine/ddl.zig").execCloseCursor;
    pub const execWith = @import("engine/ddl.zig").execWith;
    pub const deparseOperand = @import("engine/ddl.zig").deparseOperand;
    pub const deparseExpr = @import("engine/ddl.zig").deparseExpr;
    pub const pgConcatOperand = @import("engine/ddl.zig").pgConcatOperand;
    pub const pgLsnDeparse = @import("engine/ddl.zig").pgLsnDeparse;
    pub const explainFunctionCross = @import("engine/ddl.zig").explainFunctionCross;
    pub const materializeResult = @import("engine/ddl.zig").materializeResult;
    pub const planKeyExpr = @import("engine/ddl.zig").planKeyExpr;
    pub const execExplainWrite = @import("engine/ddl.zig").execExplainWrite;
    pub const execExplainCtas = @import("engine/ddl.zig").execExplainCtas;
    pub const execExplainExecute = @import("engine/ddl.zig").execExplainExecute;
    pub const execExplainAny = @import("engine/ddl.zig").execExplainAny;
    pub const valueLess = @import("engine/ddl.zig").valueLess;
    pub const ciIndex = @import("engine/ddl.zig").ciIndex;
    pub const execDropTables = @import("engine/ddl.zig").execDropTables;
    pub const execDropName = @import("engine/ddl.zig").execDropName;
    pub const execDrop = @import("engine/ddl.zig").execDrop;
    pub const ensureRowsMaterialized = @import("engine/ddl.zig").ensureRowsMaterialized;
    pub const noteTable = @import("engine/ddl.zig").noteTable;
    pub const tableSeq = @import("engine/ddl.zig").tableSeq;
    pub const checkInsertPriv = @import("engine/ddl.zig").checkInsertPriv;
    pub const refreshCatalogIfNeeded = @import("engine/ddl.zig").refreshCatalogIfNeeded;
    pub const invalidateCatalogs = @import("engine/ddl.zig").invalidateCatalogs;
    pub const refreshCatalog = @import("engine/ddl.zig").refreshCatalog;
    pub const reuseSlot = @import("engine/ddl.zig").reuseSlot;
    pub const txnWrote = @import("engine/ddl.zig").txnWrote;
    pub const txnViewGet = @import("engine/ddl.zig").txnViewGet;
    pub const txnViewDrop = @import("engine/ddl.zig").txnViewDrop;
    pub const dropAllViews = @import("engine/ddl.zig").dropAllViews;
    pub const txnViewBuild = @import("engine/ddl.zig").txnViewBuild;
    pub const ddlKey = @import("engine/ddl.zig").ddlKey;
    pub const registerDdlObject = @import("engine/ddl.zig").registerDdlObject;
    pub const removeDdlObject = @import("engine/ddl.zig").removeDdlObject;
    pub const hasDdlObject = @import("engine/ddl.zig").hasDdlObject;
    pub const bumpFnCount = @import("engine/ddl.zig").bumpFnCount;
    pub const fnCount = @import("engine/ddl.zig").fnCount;
    pub const removeFnExact = @import("engine/ddl.zig").removeFnExact;
    pub const removeFnAny = @import("engine/ddl.zig").removeFnAny;
    pub const b64Encode = @import("engine/ddl.zig").b64Encode;
    pub const b64Decode = @import("engine/ddl.zig").b64Decode;
    pub const md5Hex = @import("engine/ddl.zig").md5Hex;
    pub const isHexStr = @import("engine/ddl.zig").isHexStr;
    pub const scramParts = @import("engine/ddl.zig").scramParts;
    pub const validScram = @import("engine/ddl.zig").validScram;
    pub const scramDerive = @import("engine/ddl.zig").scramDerive;
    pub const scramHash = @import("engine/catalog.zig").scramHash;
    pub const scramMatchesEmpty = @import("engine/catalog.zig").scramMatchesEmpty;
    pub const preparePassword = @import("engine/catalog.zig").preparePassword;
    pub const hasEnabledLoginTrigger = @import("engine/catalog.zig").hasEnabledLoginTrigger;
    pub const fireLoginTriggers = @import("engine/catalog.zig").fireLoginTriggers;
    pub const execPlpgsqlLogin = @import("engine/catalog.zig").execPlpgsqlLogin;
    pub const applyRoleOpts = @import("engine/catalog.zig").applyRoleOpts;
    pub const noteRead = @import("engine/catalog.zig").noteRead;
    pub const preparedWrote = @import("engine/catalog.zig").preparedWrote;
    pub const txnRead = @import("engine/catalog.zig").txnRead;
    pub const preparedHasLock = @import("engine/catalog.zig").preparedHasLock;
    pub const preparedDropped = @import("engine/catalog.zig").preparedDropped;
    pub const isPreparedTx = @import("engine/catalog.zig").isPreparedTx;
    pub const execPrepareXact = @import("engine/catalog.zig").execPrepareXact;
    pub const execCommitPrepared = @import("engine/catalog.zig").execCommitPrepared;
    pub const execRollbackPrepared = @import("engine/catalog.zig").execRollbackPrepared;
    pub const freePreparedXact = @import("engine/catalog.zig").freePreparedXact;
    pub const currentRoleState = @import("engine/catalog.zig").currentRoleState;
    pub const currentIsSuper = @import("engine/catalog.zig").currentIsSuper;
    pub const roleIsSuper = @import("engine/catalog.zig").roleIsSuper;
    pub const membershipOf = @import("engine/catalog.zig").membershipOf;
    pub const addMembership = @import("engine/catalog.zig").addMembership;
    pub const hasAdminOn = @import("engine/catalog.zig").hasAdminOn;
    pub const canSetRole = @import("engine/catalog.zig").canSetRole;
    pub const hasPrivsOfRole = @import("engine/catalog.zig").hasPrivsOfRole;
    pub const isOwnerRole = @import("engine/catalog.zig").isOwnerRole;
    pub const checkCreateAttr = @import("engine/catalog.zig").checkCreateAttr;
    pub const checkAlterAttr = @import("engine/catalog.zig").checkAlterAttr;
    pub const roleExistsOrFail = @import("engine/catalog.zig").roleExistsOrFail;
    pub const execCreateRole = @import("engine/catalog.zig").execCreateRole;
    pub const execAlterRole = @import("engine/catalog.zig").execAlterRole;
    pub const execDropRole = @import("engine/catalog.zig").execDropRole;
    pub const execCommentRole = @import("engine/catalog.zig").execCommentRole;
    pub const execRoleGrant = @import("engine/catalog.zig").execRoleGrant;
    pub const rebuildAuthid = @import("engine/catalog.zig").rebuildAuthid;
    pub const populateAuthid = @import("engine/catalog.zig").populateAuthid;
    pub const populatePrepared = @import("engine/catalog.zig").populatePrepared;
    pub const populatePreparedXacts = @import("engine/catalog.zig").populatePreparedXacts;
    pub const execRawDdl = @import("engine/catalog.zig").execRawDdl;
    pub const rawCreateDdl = @import("engine/catalog.zig").rawCreateDdl;
    pub const ddlLabel = @import("engine/catalog.zig").ddlLabel;
    pub const normSqlType = @import("engine/catalog.zig").normSqlType;
    pub const exprSqlType = @import("engine/catalog.zig").exprSqlType;
    pub const arrayElemSqlType = @import("engine/catalog.zig").arrayElemSqlType;
    pub const reloptState = @import("engine/catalog.zig").reloptState;
    pub const reloptText = @import("engine/catalog.zig").reloptText;
    pub const catDup = @import("engine/catalog.zig").catDup;
    pub const reloptValue = @import("engine/catalog.zig").reloptValue;
    pub const reloptOrig = @import("engine/catalog.zig").reloptOrig;
    pub const reloptCanon = @import("engine/catalog.zig").reloptCanon;
    pub const validateRelOptions = @import("engine/catalog.zig").validateRelOptions;
    pub const storeRelOptions = @import("engine/catalog.zig").storeRelOptions;
    pub const setReloptsFromText = @import("engine/catalog.zig").setReloptsFromText;
    pub const syncReloptions = @import("engine/catalog.zig").syncReloptions;
    pub const execAlterReloptions = @import("engine/catalog.zig").execAlterReloptions;
    pub const recordPk = @import("engine/catalog.zig").recordPk;
    pub const recordViewPkDeps = @import("engine/catalog.zig").recordViewPkDeps;
    pub const removeUniqueIdxEntry = @import("engine/catalog.zig").removeUniqueIdxEntry;
    pub const dropTableMeta = @import("engine/catalog.zig").dropTableMeta;
    pub const execAlterIndexStats = @import("engine/catalog.zig").execAlterIndexStats;
    pub const execRenameTable = @import("engine/catalog.zig").execRenameTable;
    pub const execAlterSchemaOwner = @import("engine/catalog.zig").execAlterSchemaOwner;
    pub const execReindexIndex = @import("engine/catalog.zig").execReindexIndex;
    pub const dropIndexByName = @import("engine/catalog.zig").dropIndexByName;
    pub const execDropConstraint = @import("engine/catalog.zig").execDropConstraint;
    pub const recordHashParts = @import("engine/catalog.zig").recordHashParts;
    pub const bareSchemaName = @import("engine/catalog.zig").bareSchemaName;
    pub const stripSchema = @import("engine/catalog.zig").stripSchema;
    pub const relOidOf = @import("engine/catalog.zig").relOidOf;
    pub const hasRelationPriv = @import("engine/catalog.zig").hasRelationPriv;
    pub const addRelLock = @import("engine/catalog.zig").addRelLock;
    pub const lockDescendants = @import("engine/catalog.zig").lockDescendants;
    pub const collectSelectRels = @import("engine/catalog.zig").collectSelectRels;
    pub const collectExprRels = @import("engine/catalog.zig").collectExprRels;
    pub const treeMembers = @import("engine/catalog.zig").treeMembers;
    pub const materializeInheritTree = @import("engine/catalog.zig").materializeInheritTree;
    pub const typedTableGuard = @import("engine/catalog.zig").typedTableGuard;
    pub const execAlterReplIdent = @import("engine/catalog.zig").execAlterReplIdent;
    pub const execAlterColumnDefault = @import("engine/catalog.zig").execAlterColumnDefault;
    pub const execAlterNotNull = @import("engine/catalog.zig").execAlterNotNull;
    pub const execAlterRenameColumn = @import("engine/catalog.zig").execAlterRenameColumn;
    pub const execAlterAddColumn = @import("engine/catalog.zig").execAlterAddColumn;
    pub const treeHasCol = @import("engine/catalog.zig").treeHasCol;
    pub const execLockTable = @import("engine/catalog.zig").execLockTable;
    pub const recordPartParent = @import("engine/catalog.zig").recordPartParent;
    pub const boundMatchesRow = @import("engine/catalog.zig").boundMatchesRow;
    pub const checkDefaultPartition = @import("engine/catalog.zig").checkDefaultPartition;
    pub const execDetachPartition = @import("engine/catalog.zig").execDetachPartition;
    pub const execAttachIndexPartition = @import("engine/catalog.zig").execAttachIndexPartition;
    pub const partParentOf = @import("engine/catalog.zig").partParentOf;
    pub const partTreeMember = @import("engine/catalog.zig").partTreeMember;
    pub const isPartitionedRel = @import("engine/catalog.zig").isPartitionedRel;
    pub const partChildren = @import("engine/catalog.zig").partChildren;
    pub const relOidByName = @import("engine/catalog.zig").relOidByName;
    pub const relNameByOid = @import("engine/catalog.zig").relNameByOid;
    pub const regclassText = @import("engine/catalog.zig").regclassText;
    pub const partRoot = @import("engine/catalog.zig").partRoot;
    pub const materializeFromFunction = @import("engine/catalog.zig").materializeFromFunction;
    pub const execCreatePartition = @import("engine/catalog.zig").execCreatePartition;
    pub const hashCombine = @import("engine/catalog.zig").hashCombine;
    pub const satisfiesHashPartition = @import("engine/catalog.zig").satisfiesHashPartition;
    pub const registerExclude = @import("engine/catalog.zig").registerExclude;
    pub const execAlterColumnCompression = @import("engine/catalog.zig").execAlterColumnCompression;
    pub const execAlterColumnStorage = @import("engine/catalog.zig").execAlterColumnStorage;
    pub const funcNameOfExpr = @import("engine/catalog.zig").funcNameOfExpr;
    pub const textRefsFuncRet = @import("engine/catalog.zig").textRefsFuncRet;
    pub const typeDepMessage = @import("engine/catalog.zig").typeDepMessage;
    pub const typeBaseEq = @import("engine/catalog.zig").typeBaseEq;
    pub const textRefsType = @import("engine/catalog.zig").textRefsType;
    pub const textHasWord = @import("engine/catalog.zig").textHasWord;
    pub const rowTypeDepMessage = @import("engine/catalog.zig").rowTypeDepMessage;
    pub const execAlterColumnType = @import("engine/catalog.zig").execAlterColumnType;
    pub const execDropColumn = @import("engine/catalog.zig").execDropColumn;
    pub const advKeyArgs = @import("engine/catalog.zig").advKeyArgs;
    pub const advAcquire = @import("engine/catalog.zig").advAcquire;
    pub const advUnlock = @import("engine/catalog.zig").advUnlock;
    pub const checkExclusion = @import("engine/catalog.zig").checkExclusion;
    pub const indexDefText = @import("engine/catalog.zig").indexDefText;
    pub const aggNormType = @import("engine/catalog.zig").aggNormType;
    pub const aggNormElem = @import("engine/catalog.zig").aggNormElem;
    pub const normAggArgs = @import("engine/catalog.zig").normAggArgs;
    pub const aggKeyAlloc = @import("engine/catalog.zig").aggKeyAlloc;
    pub const fnSigMatch = @import("engine/catalog.zig").fnSigMatch;
    pub const fnRetOf = @import("engine/catalog.zig").fnRetOf;
    pub const fnStrictOf = @import("engine/catalog.zig").fnStrictOf;
    pub const fnSecondArg = @import("engine/catalog.zig").fnSecondArg;
    pub const noteCreateOwners = @import("engine/catalog.zig").noteCreateOwners;
    pub const curRoleName = @import("engine/catalog.zig").curRoleName;
    pub const isSuperRole = @import("engine/catalog.zig").isSuperRole;
    pub const aclKeyBuf = @import("engine/catalog.zig").aclKeyBuf;
    pub const aclKeyAlloc = @import("engine/catalog.zig").aclKeyAlloc;
    pub const setOwner = @import("engine/catalog.zig").setOwner;
    pub const setOwnerRole = @import("engine/catalog.zig").setOwnerRole;
    pub const ownerOf = @import("engine/catalog.zig").ownerOf;
    pub const aclList = @import("engine/catalog.zig").aclList;
    pub const aclEnsureOwner = @import("engine/catalog.zig").aclEnsureOwner;
    pub const aclBitLetters = @import("engine/catalog.zig").aclBitLetters;
    pub const aclTextAlloc = @import("engine/catalog.zig").aclTextAlloc;
    pub const execAclChange = @import("engine/catalog.zig").execAclChange;
    pub const execAlterTableOwner = @import("engine/catalog.zig").execAlterTableOwner;
    pub const execDefaultPrivGrant = @import("engine/catalog.zig").execDefaultPrivGrant;
    pub const clearAcl = @import("engine/catalog.zig").clearAcl;
    pub const clearOwner = @import("engine/catalog.zig").clearOwner;
    pub const dropRoleDeps = @import("engine/catalog.zig").dropRoleDeps;
    pub const checkDropRole = @import("engine/catalog.zig").checkDropRole;
    pub const execOwnedChange = @import("engine/catalog.zig").execOwnedChange;
    pub const cmdScope = @import("engine/catalog.zig").cmdScope;
    pub const consumeCommand = @import("engine/catalog.zig").consumeCommand;
    pub const comboOrCmd = @import("engine/catalog.zig").comboOrCmd;
    pub const stampInsert = @import("engine/catalog.zig").stampInsert;
    pub const storeAgg = @import("engine/catalog.zig").storeAgg;
    pub const aggOptionValue = @import("engine/catalog.zig").aggOptionValue;
    pub const execCreateAggregate = @import("engine/catalog.zig").execCreateAggregate;
    pub const execCommentAggregate = @import("engine/catalog.zig").execCommentAggregate;
    pub const execAlterAggregateRename = @import("engine/catalog.zig").execAlterAggregateRename;
    pub const execDropAggregate = @import("engine/join.zig").execDropAggregate;
    pub const recordRule = @import("engine/join.zig").recordRule;
    pub const recordTrigger = @import("engine/join.zig").recordTrigger;
    pub const dropRuleTrigger = @import("engine/join.zig").dropRuleTrigger;
    pub const rawDropDdl = @import("engine/join.zig").rawDropDdl;
    pub const execCreateIndex = @import("engine/join.zig").execCreateIndex;
    pub const splitOnConjuncts = @import("engine/join.zig").splitOnConjuncts;
    pub const appendColKey = @import("engine/join.zig").appendColKey;
    pub const exactExtraRatio = @import("engine/join.zig").exactExtraRatio;
    pub const extraRowOk = @import("engine/join.zig").extraRowOk;
    pub const firstColIn = @import("engine/join.zig").firstColIn;
    pub const colPairSameSel = @import("engine/join.zig").colPairSameSel;
    pub const colEqLitSel = @import("engine/join.zig").colEqLitSel;
    pub const extraConjunctSel = @import("engine/join.zig").extraConjunctSel;
    pub const compareDefaultSel = @import("engine/join.zig").compareDefaultSel;
    pub const extraEstimate = @import("engine/join.zig").extraEstimate;
    pub const flattenAnd = @import("engine/join.zig").flattenAnd;
    pub const foldWhereEq = @import("engine/join.zig").foldWhereEq;
    pub const normalizeMultiKeyJoins = @import("engine/join.zig").normalizeMultiKeyJoins;
    pub const expandUsingStar = @import("engine/join.zig").expandUsingStar;
    pub const execJoin = @import("engine/join.zig").execJoin;
    pub const execCrossJoin = @import("engine/join.zig").execCrossJoin;
    pub const execJoinImpl = @import("engine/join.zig").execJoinImpl;
    pub const pushKeyCand = @import("engine/join.zig").pushKeyCand;
    pub const floatKeyCounts = @import("engine/join.zig").floatKeyCounts;
    pub const dropFloatCounts = @import("engine/join.zig").dropFloatCounts;
    pub const exactKeyProduct = @import("engine/join.zig").exactKeyProduct;
    pub const encValueCounts = @import("engine/join.zig").encValueCounts;
    pub const maskFanoutJoin = @import("engine/join.zig").maskFanoutJoin;
    pub const fanResolveNode = @import("engine/join.zig").fanResolveNode;
    pub const hubFanoutJoin = @import("engine/join.zig").hubFanoutJoin;
    pub const classCountsInto = @import("engine/join.zig").classCountsInto;
    pub const treeMap = @import("engine/join.zig").treeMap;
    pub const treeFanoutJoin = @import("engine/join.zig").treeFanoutJoin;
    pub const classJoinPairs = @import("engine/join.zig").classJoinPairs;
    pub const freeNeighborMaps = @import("engine/join.zig").freeNeighborMaps;
    pub const multiKeyStarFanout = @import("engine/join.zig").multiKeyStarFanout;
    pub const mkFreeTupleMap = @import("engine/join.zig").mkFreeTupleMap;
    pub const mkFreeMaps = @import("engine/join.zig").mkFreeMaps;
    pub const mkTreeMap = @import("engine/join.zig").mkTreeMap;
    pub const multiKeyTreeFanout = @import("engine/join.zig").multiKeyTreeFanout;
    pub const switchedJoinPairs = @import("engine/join.zig").switchedJoinPairs;
    pub const joinDistWithBase = @import("engine/join.zig").joinDistWithBase;
    pub const exactJoinedDist = @import("engine/join.zig").exactJoinedDist;
    pub const exactCountsCached = @import("engine/join.zig").exactCountsCached;
    pub const exactTempCounts = @import("engine/join.zig").exactTempCounts;
    pub const switchedKeyDist = @import("engine/join.zig").switchedKeyDist;
    pub const baseKeyDist = @import("engine/join.zig").baseKeyDist;
    pub const estimateJoinPairs = @import("engine/join.zig").estimateJoinPairs;
    pub const computeTempStats = @import("engine/join.zig").computeTempStats;
    pub const qualifierOf = @import("engine/join.zig").qualifierOf;
    pub const keyColFor = @import("engine/join.zig").keyColFor;
    pub const colExprName = @import("engine/join.zig").colExprName;
    pub const fusedSpecOfCall = @import("engine/join.zig").fusedSpecOfCall;
    pub const fusedAggValue = @import("engine/join.zig").fusedAggValue;
    pub const fusedLiteral = @import("engine/join.zig").fusedLiteral;
    pub const fusedHavingOk = @import("engine/join.zig").fusedHavingOk;
    pub const fusedHavingShape = @import("engine/join.zig").fusedHavingShape;
    pub const starJoinAggregate = @import("engine/query.zig").starJoinAggregate;
    pub const execJoinChain = @import("engine/query.zig").execJoinChain;
    pub const materializeJoinSubqueries = @import("engine/query.zig").materializeJoinSubqueries;
    pub const materializeJoinSubquery = @import("engine/query.zig").materializeJoinSubquery;
    pub const joinConnects = @import("engine/query.zig").joinConnects;
    pub const tableColOf = @import("engine/query.zig").tableColOf;
    pub const tableColOfAlias = @import("engine/query.zig").tableColOfAlias;
    pub const isLiteral = @import("engine/query.zig").isLiteral;
    pub const filterEqColAlias = @import("engine/query.zig").filterEqColAlias;
    pub const exprTables = @import("engine/query.zig").exprTables;
    pub const assignConjuncts = @import("engine/query.zig").assignConjuncts;
    pub const buildJoinFilters = @import("engine/query.zig").buildJoinFilters;
    pub const statEqSel = @import("engine/query.zig").statEqSel;
    pub const statLtFrac = @import("engine/query.zig").statLtFrac;
    pub const statStrEqSel = @import("engine/query.zig").statStrEqSel;
    pub const statStrLtFrac = @import("engine/query.zig").statStrLtFrac;
    pub const filterEqLitAlias = @import("engine/query.zig").filterEqLitAlias;
    pub const ngramFreq = @import("engine/query.zig").ngramFreq;
    pub const suffixFreq = @import("engine/query.zig").suffixFreq;
    pub const runSel = @import("engine/query.zig").runSel;
    pub const statInfixLikeSel = @import("engine/query.zig").statInfixLikeSel;
    pub const statLikeSel = @import("engine/query.zig").statLikeSel;
    pub const ensureColStatQuick = @import("engine/query.zig").ensureColStatQuick;
    pub const orExprSupported = @import("engine/query.zig").orExprSupported;
    pub const dupeStringLits = @import("engine/query.zig").dupeStringLits;
    pub const orExprSame = @import("engine/query.zig").orExprSame;
    pub const crossAliasOr = @import("engine/query.zig").crossAliasOr;
    pub const orUnionOnTable = @import("engine/query.zig").orUnionOnTable;
    pub const selfJoinUnionPairs = @import("engine/query.zig").selfJoinUnionPairs;
    pub const exprBelongsTo = @import("engine/query.zig").exprBelongsTo;
    pub const collectInSubqueries = @import("engine/query.zig").collectInSubqueries;
    pub const destroyOrReqSubs = @import("engine/query.zig").destroyOrReqSubs;
    pub const materializeRangeMap = @import("engine/query.zig").materializeRangeMap;
    pub const buildRangeOrSubSet = @import("engine/query.zig").buildRangeOrSubSet;
    pub const buildOrSubSet = @import("engine/query.zig").buildOrSubSet;
    pub const refreshOrReq = @import("engine/query.zig").refreshOrReq;
    pub const measureOrReq = @import("engine/query.zig").measureOrReq;
    pub const bumpTableVer = @import("engine/query.zig").bumpTableVer;
    pub const orReqVers = @import("engine/query.zig").orReqVers;
    pub const orMemBudget = @import("engine/query.zig").orMemBudget;
    pub const nextOrStamp = @import("engine/query.zig").nextOrStamp;
    pub const orReqBytes = @import("engine/query.zig").orReqBytes;
    pub const evictOrReq = @import("engine/query.zig").evictOrReq;
    pub const orJointFrac = @import("engine/query.zig").orJointFrac;
    pub const whereSelectivity = @import("engine/query.zig").whereSelectivity;
    pub const whereSelectivityAlias = @import("engine/query.zig").whereSelectivityAlias;
    pub const filteredKeyNdv = @import("engine/query.zig").filteredKeyNdv;
    pub const predBoundsStr = @import("engine/query.zig").predBoundsStr;
    pub const flipCmp = @import("engine/query.zig").flipCmp;
    pub const keyPredAlias = @import("engine/query.zig").keyPredAlias;
    pub const predSelInt = @import("engine/query.zig").predSelInt;
    pub const predPassInt = @import("engine/query.zig").predPassInt;
    pub const predSelStr = @import("engine/query.zig").predSelStr;
    pub const predPassStr = @import("engine/query.zig").predPassStr;
    pub const histPosLt = @import("engine/query.zig").histPosLt;
    pub const histNdvInRange = @import("engine/query.zig").histNdvInRange;
    pub const histStrPosLt = @import("engine/query.zig").histStrPosLt;
    pub const histStrPosLe = @import("engine/query.zig").histStrPosLe;
    pub const strKey = @import("engine/query.zig").strKey;
    pub const histStrNdvInRange = @import("engine/query.zig").histStrNdvInRange;
    pub const filterSelFor = @import("engine/query.zig").filterSelFor;
    pub const resNdvInRange = @import("engine/query.zig").resNdvInRange;
    pub const use_sub_possible = @import("engine/query.zig").use_sub_possible;
    pub const resSubKey = @import("engine/query.zig").resSubKey;
    pub const resSubEndKey = @import("engine/query.zig").resSubEndKey;
    pub const resExactFrac = @import("engine/query.zig").resExactFrac;
    pub const resSubCdf = @import("engine/query.zig").resSubCdf;
    pub const resMassFrac = @import("engine/query.zig").resMassFrac;
    pub const colStatFullScan = @import("engine/query.zig").colStatFullScan;
    pub const statScale = @import("engine/query.zig").statScale;
    pub const pairCount = @import("engine/query.zig").pairCount;
    pub const mapPairsScaled = @import("engine/query.zig").mapPairsScaled;
    pub const cdfPairs = @import("engine/query.zig").cdfPairs;
    pub const joinSelFiltered = @import("engine/query.zig").joinSelFiltered;
    pub const joinNdv = @import("engine/query.zig").joinNdv;
    pub const joinNdvAlias = @import("engine/query.zig").joinNdvAlias;
    pub const dropJoinTemp = @import("engine/query.zig").dropJoinTemp;
    pub const emitOuterNulls = @import("engine/query.zig").emitOuterNulls;
    pub const prepareSubqueries = @import("engine/query.zig").prepareSubqueries;
    pub const inSubqueryFromIndex = @import("engine/query.zig").inSubqueryFromIndex;
    pub const joinAggregate = @import("engine/query.zig").joinAggregate;
    pub const execRangeJoin = @import("engine/query.zig").execRangeJoin;
    pub const prepareCorrelated = @import("engine/query.zig").prepareCorrelated;
    pub const corrMatch = @import("engine/query.zig").corrMatch;
    pub const clearSubqueries = @import("engine/query.zig").clearSubqueries;
    pub const infoSchemaTable = @import("engine/query.zig").infoSchemaTable;
    pub const eval = @import("engine/query.zig").eval;
};
pub fn siftDown(ctx: anytype, heap: anytype, start: usize) void {
    const Entry = @TypeOf(heap[0]);
    var i = start;
    while (true) {
        var worst = i;
        const l = 2 * i + 1;
        const r = 2 * i + 2;
        if (l < heap.len and @TypeOf(ctx.*).lessThanFn(ctx, heap[worst], heap[l])) worst = l;
        if (r < heap.len and @TypeOf(ctx.*).lessThanFn(ctx, heap[worst], heap[r])) worst = r;
        if (worst == i) break;
        std.mem.swap(Entry, &heap[i], &heap[worst]);
        i = worst;
    }
}
pub fn stripTailKeepSetOp(sel: *sql.Select) *sql.Select {
    const copy = std.heap.page_allocator.create(sql.Select) catch unreachable;
    copy.* = sel.*;
    copy.order_by = &.{};
    copy.limit = null;
    copy.offset = null;
    copy.format_json = false;
    return copy;
}
pub fn stripTail(sel: *sql.Select) *sql.Select {
    const copy = std.heap.page_allocator.create(sql.Select) catch unreachable;
    copy.* = sel.*;
    copy.union_all = null;
    copy.order_by = &.{};
    copy.limit = null;
    copy.offset = null;
    copy.format_json = false;
    return copy;
}
pub fn deterministicReset() bool {
    return true;
}
pub const FilterWorker = struct {
    engine: *Engine,
    rows: []const []Value,
    cols: []Column,
    where: *sql.Expr,
    alloc: std.mem.Allocator,
    subq_sets: []SubqSet = &.{},
    subq_exists: []SubqExists = &.{},
    corr: []CorrPlan = &.{},
    out: std.ArrayList([]Value) = .empty,
    err: ?EngineError = null,
    pub fn run(self: *FilterWorker) void {
        const st = stmtState();
        st.sets.clearRetainingCapacity();
        st.exists.clearRetainingCapacity();
        st.corr.clearRetainingCapacity();
        st.sets.appendSlice(self.alloc, self.subq_sets) catch {
            self.err = error.OutOfMemory;
            return;
        };
        st.exists.appendSlice(self.alloc, self.subq_exists) catch {
            self.err = error.OutOfMemory;
            return;
        };
        st.corr.appendSlice(self.alloc, self.corr) catch {
            self.err = error.OutOfMemory;
            return;
        };
        defer {
            st.sets.clearRetainingCapacity();
            st.exists.clearRetainingCapacity();
            st.corr.clearRetainingCapacity();
        }
        for (self.rows) |row| {
            const v = self.engine.eval(self.alloc, self.where, row, self.cols, null) catch |e| {
                self.err = e;
                return;
            };
            if (truthy(v)) {
                self.out.append(self.alloc, row) catch |e| {
                    self.err = e;
                    return;
                };
            }
        }
    }
};
pub const AggWorker = struct {
    engine: *Engine,
    rows: []const []Value,
    cols: []Column,
    group_by: []*sql.Expr,
    specs: []const AggSpec,
    alloc: std.mem.Allocator,
    map: std.StringHashMap(u32) = undefined,
    states: std.ArrayList(GroupState) = .empty,
    err: ?EngineError = null,
    pub fn run(self: *AggWorker) void {
        self.map = std.StringHashMap(u32).init(self.alloc);
        var key = std.ArrayList(u8).empty;
        for (self.rows) |row| {
            key.clearRetainingCapacity();
            for (self.group_by) |g| {
                const v = self.engine.eval(self.alloc, g, row, self.cols, null) catch |e| {
                    self.err = e;
                    return;
                };
                appendKey(self.alloc, &key, v) catch |e| {
                    self.err = e;
                    return;
                };
            }
            const gop = self.map.getOrPut(key.items) catch |e| {
                self.err = e;
                return;
            };
            var idx: u32 = undefined;
            if (!gop.found_existing) {
                gop.key_ptr.* = self.alloc.dupe(u8, key.items) catch |e| {
                    self.err = e;
                    return;
                };
                idx = @intCast(self.states.items.len);
                gop.value_ptr.* = idx;
                const accs = self.alloc.alloc(Acc, self.specs.len) catch |e| {
                    self.err = e;
                    return;
                };
                for (accs) |*a| a.* = .{};
                self.states.append(self.alloc, .{ .first = row, .accs = accs }) catch |e| {
                    self.err = e;
                    return;
                };
            } else {
                idx = gop.value_ptr.*;
            }
            const st = &self.states.items[idx];
            for (self.specs, 0..) |spec, si| {
                if (spec.kind != .count_distinct and spec.kind != .string_agg and spec.kind != .array_agg and spec.arg_idx >= 0) {
                    const i: usize = @intCast(spec.arg_idx);
                    const v = if (i < row.len) row[i] else Value.null;
                    updateAccValue(&st.accs[si], spec, v);
                } else {
                    self.engine.updateAcc(self.alloc, &st.accs[si], spec, row, self.cols) catch |e| {
                        self.err = e;
                        return;
                    };
                }
            }
        }
    }
};
pub fn updateAccValue(acc: *Acc, spec: AggSpec, v: Value) void {
    switch (spec.kind) {
        .count_all => acc.n += 1,
        .count => {
            if (!v.isNull()) acc.n += 1;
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
        .count_distinct, .string_agg, .array_agg, .json_agg, .json_object_agg => {},
    }
}
pub fn mergeAcc(alloc: std.mem.Allocator, dst: *Acc, src: Acc, spec: AggSpec) EngineError!void {
    if (spec.kind == .count_distinct) {
        if (src.set) |sset| {
            if (dst.set == null) {
                const set = try alloc.create(std.StringHashMap(void));
                set.* = std.StringHashMap(void).init(alloc);
                dst.set = set;
            }
            var it = sset.iterator();
            while (it.next()) |e| {
                const gop = try dst.set.?.getOrPut(e.key_ptr.*);
                if (!gop.found_existing) dst.n += 1;
            }
        }
        return;
    }
    dst.isum += src.isum;
    dst.fsum += src.fsum;
    dst.n += src.n;
    dst.has_float = dst.has_float or src.has_float;
    if (src.has_best) {
        if (!dst.has_best) {
            dst.best = src.best;
            dst.has_best = true;
        } else {
            const ord = Value.order(src.best, dst.best);
            const better = if (spec.kind == .min) ord == .lt else ord == .gt;
            if (better) dst.best = src.best;
        }
    }
}
pub fn canParallel(specs: []const AggSpec) bool {
    for (specs) |sp| if (sp.kind == .string_agg or sp.kind == .array_agg or sp.kind == .json_agg or sp.kind == .json_object_agg) return false;
    return true;
}
pub fn isAggName(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "count") or std.ascii.eqlIgnoreCase(name, "sum") or std.ascii.eqlIgnoreCase(name, "avg") or std.ascii.eqlIgnoreCase(name, "min") or
        std.ascii.eqlIgnoreCase(name, "max") or std.ascii.eqlIgnoreCase(name, "string_agg") or std.ascii.eqlIgnoreCase(name, "array_agg") or
        std.ascii.eqlIgnoreCase(name, "json_agg") or std.ascii.eqlIgnoreCase(name, "jsonb_agg") or std.ascii.eqlIgnoreCase(name, "json_object_agg");
}
pub fn collectAggCalls(
    alloc: std.mem.Allocator,
    e: *sql.Expr,
    specs: *std.ArrayList(AggSpec),
    exprs: *std.ArrayList(*sql.Expr),
) EngineError!void {
    switch (e.*) {
        .call => |c| {
            if (isAggName(c.name)) {
                for (exprs.items) |x| if (x == e) return;
                const kind: AggKind = if (std.ascii.eqlIgnoreCase(c.name, "count")) (if (c.star or c.args.len == 0) .count_all else if (c.distinct) .count_distinct else .count) else if (std.ascii.eqlIgnoreCase(c.name, "sum"))
                    .sum
                else if (std.ascii.eqlIgnoreCase(c.name, "avg")) .avg else if (std.ascii.eqlIgnoreCase(c.name, "min")) .min else if (std.ascii.eqlIgnoreCase(c.name, "string_agg")) .string_agg else if (std.ascii.eqlIgnoreCase(c.name, "array_agg")) .array_agg else if (std.ascii.eqlIgnoreCase(c.name, "json_agg") or std.ascii.eqlIgnoreCase(c.name, "jsonb_agg")) .json_agg else if (std.ascii.eqlIgnoreCase(c.name, "json_object_agg")) .json_object_agg else .max;
                var arg: ?*sql.Expr = null;
                var arg_idx: i32 = -1;
                var arg2: ?*sql.Expr = null;
                if (!c.star and c.args.len > 0) {
                    const a0 = c.args[0];
                    arg = a0;
                    switch (a0.*) {
                        .column_idx => |ci| arg_idx = @intCast(ci.idx),
                        else => {},
                    }
                    if (c.args.len > 1) arg2 = c.args[1];
                }
                try exprs.append(alloc, e);
                try specs.append(alloc, .{ .expr = e, .kind = kind, .arg = arg, .arg_idx = arg_idx, .arg2 = arg2 });
                return;
            }
            for (c.args) |a| try collectAggCalls(alloc, a, specs, exprs);
        },
        .binary => |b| {
            try collectAggCalls(alloc, b.lhs, specs, exprs);
            try collectAggCalls(alloc, b.rhs, specs, exprs);
        },
        .negate => |x| try collectAggCalls(alloc, x, specs, exprs),
        .not => |x| try collectAggCalls(alloc, x, specs, exprs),
        .is_null => |x| try collectAggCalls(alloc, x.operand, specs, exprs),
        .like => |x| {
            try collectAggCalls(alloc, x.operand, specs, exprs);
            try collectAggCalls(alloc, x.pattern, specs, exprs);
        },
        .in_list => |x| try collectAggCalls(alloc, x.operand, specs, exprs),
        .between => |x| {
            try collectAggCalls(alloc, x.operand, specs, exprs);
            try collectAggCalls(alloc, x.low, specs, exprs);
            try collectAggCalls(alloc, x.high, specs, exprs);
        },
        .cast => |x| try collectAggCalls(alloc, x.operand, specs, exprs),
        .case_expr => |c| {
            for (c.whens) |w| {
                try collectAggCalls(alloc, w.cond, specs, exprs);
                try collectAggCalls(alloc, w.then, specs, exprs);
            }
            if (c.else_expr) |el| try collectAggCalls(alloc, el, specs, exprs);
        },
        else => {},
    }
}
pub fn finalizeAcc(alloc: std.mem.Allocator, acc: *Acc, spec: AggSpec) EngineError!Value {
    switch (spec.kind) {
        .count_all, .count, .count_distinct => return .{ .int = acc.n },
        .sum => {
            if (acc.n == 0) return .null;
            if (acc.has_float) return .{ .float = acc.fsum };
            if (acc.isum > std.math.maxInt(i64) or acc.isum < std.math.minInt(i64)) return .{ .float = @floatFromInt(acc.isum) };
            return .{ .int = @intCast(acc.isum) };
        },
        .avg => {
            if (acc.n == 0) return .null;
            if (acc.has_float) return .{ .float = acc.fsum / @as(f64, @floatFromInt(acc.n)) };
            return .{ .float = @as(f64, @floatFromInt(acc.isum)) / @as(f64, @floatFromInt(acc.n)) };
        },
        .min, .max => return if (acc.has_best) acc.best else .null,
        .string_agg => {
            if (acc.n == 0) return .null;
            return .{ .text = acc.sbuf.items };
        },
        .array_agg => {
            if (acc.n == 0) return .null;
            var out = std.ArrayList(u8).empty;
            try out.append(alloc, '{');
            try out.appendSlice(alloc, acc.sbuf.items);
            try out.append(alloc, '}');
            return .{ .text = try out.toOwnedSlice(alloc) };
        },
        .json_agg => {
            if (acc.n == 0) return .null;
            var out = std.ArrayList(u8).empty;
            try out.append(alloc, '[');
            try out.appendSlice(alloc, acc.sbuf.items);
            try out.append(alloc, ']');
            return .{ .text = try out.toOwnedSlice(alloc) };
        },
        .json_object_agg => {
            if (acc.n == 0) return .null;
            var out = std.ArrayList(u8).empty;
            try out.append(alloc, '{');
            try out.appendSlice(alloc, acc.sbuf.items);
            try out.append(alloc, '}');
            return .{ .text = try out.toOwnedSlice(alloc) };
        },
    }
}
pub fn bindExpr(e: *sql.Expr, cols: []Column) EngineError!void {
    switch (e.*) {
        .column => |name| {
            if (findColSlice(cols, name)) |idx| {
                e.* = .{ .column_idx = .{ .idx = @intCast(idx), .name = name } };
            } else {
                if (tls_outer_row != null and findColSlice(tls_outer_cols, name) != null) return;
                var lb: [256]u8 = undefined;
                const base = if (std.mem.lastIndexOfScalar(u8, name, '.')) |d| name[d + 1 ..] else name;
                _ = &lb;
                setDiag("column \"{s}\" does not exist", .{base});
                return error.UnknownColumn;
            }
        },
        .binary => |b| {
            try bindExpr(b.lhs, cols);
            try bindExpr(b.rhs, cols);
        },
        .param => {},
        .at_local => |x| try bindExpr(x.operand, cols),
        .field => |x| try bindExpr(x.base, cols),
        .scalar_sub => {},
        .prefix_op => |x| try bindExpr(x.operand, cols),
        .at_zone => |x| {
            try bindExpr(x.operand, cols);
            try bindExpr(x.zone, cols);
        },
        .negate => |x| try bindExpr(x, cols),
        .not => |x| try bindExpr(x, cols),
        .is_null => |x| try bindExpr(x.operand, cols),
        .like => |x| {
            try bindExpr(x.operand, cols);
            try bindExpr(x.pattern, cols);
        },
        .in_list => |x| {
            try bindExpr(x.operand, cols);
            for (x.items) |it| try bindExpr(it, cols);
        },
        .between => |x| {
            try bindExpr(x.operand, cols);
            try bindExpr(x.low, cols);
            try bindExpr(x.high, cols);
        },
        .cast => |x| bindExpr(x.operand, cols) catch |err| {
            if (isWholeRowRef(x.operand, cols)) return;
            return err;
        },
        .call => |c| for (c.args) |a| {
            bindExpr(a, cols) catch |err| {
                if (a.* == .column and cols.len > 0 and cols[0].table_name.len > 0 and std.ascii.eqlIgnoreCase(a.column, cols[0].table_name)) continue;
                return err;
            };
        },
        .in_subquery => |x| try bindExpr(x.operand, cols),
        .exists => {},
        .case_expr => |c| {
            for (c.whens) |w| {
                try bindExpr(w.cond, cols);
                try bindExpr(w.then, cols);
            }
            if (c.else_expr) |el| try bindExpr(el, cols);
        },
        else => {},
    }
}
pub fn rowScalar(e: *sql.Expr, row: []const Value) Value {
    return switch (e.*) {
        .column_idx => |c| if (c.idx < row.len) row[c.idx] else .null,
        .column => |n| blk: {
            _ = n;
            break :blk .null;
        },
        .int => |v| .{ .int = v },
        .float => |v| .{ .float = v },
        .string => |s2| .{ .text = s2 },
        .null_lit => .null,
        .negate => |x| switch (rowScalar(x, row)) {
            .int => |v| .{ .int = -v },
            .float => |v| .{ .float = -v },
            else => .null,
        },
        else => .null,
    };
}
pub fn rowOrder(a: Value, b: Value) ?std.math.Order {
    switch (a) {
        .text => |x| {
            const y = switch (b) {
                .text => |t| t,
                else => return null,
            };
            return std.mem.order(u8, x, y);
        },
        else => {},
    }
    const fa: f64 = switch (a) {
        .int => |v| @floatFromInt(v),
        .float => |v| v,
        .boolean => |v| @floatFromInt(@intFromBool(v)),
        else => return null,
    };
    const fb: f64 = switch (b) {
        .int => |v| @floatFromInt(v),
        .float => |v| v,
        .boolean => |v| @floatFromInt(@intFromBool(v)),
        else => return null,
    };
    if (fa < fb) return .lt;
    if (fa > fb) return .gt;
    return .eq;
}
pub fn rowCmp(a: Value, b: Value, op: sql.BinOp) bool {
    if (a == .null or b == .null) return false;
    if (op == .eq) return Value.eql(a, b);
    if (op == .neq) return !Value.eql(a, b);
    const ord = rowOrder(a, b) orelse return false;
    return switch (op) {
        .lt => ord == .lt,
        .le => ord != .gt,
        .gt => ord == .gt,
        .ge => ord != .lt,
        else => false,
    };
}
pub const EvalCtx = union(enum) {
    row: []const Value,
    col: *columnar.Table,
};
pub fn ctxScalar(c: EvalCtx, e: *sql.Expr, idx: usize) Value {
    return switch (e.*) {
        .column_idx => |cc| switch (c) {
            .row => |row| if (cc.idx < row.len) row[cc.idx] else .null,
            .col => |ct| blk: {
                if (cc.idx >= ct.cols.len) break :blk .null;
                if (ct.isNull(cc.idx, idx)) break :blk .null;
                break :blk switch (ct.data[cc.idx]) {
                    .ints, .ints8, .ints16, .ints32 => if (ct.isNull(cc.idx, idx)) .null else .{ .int = ct.data[cc.idx].intAt(idx) },
                    .floats => |v| .{ .float = v[idx] },
                    .strs => |sd| .{ .text = sd.at(idx) },
                };
            },
        },
        .column => .null,
        .int => |v| .{ .int = v },
        .float => |v| .{ .float = v },
        .string => |s2| .{ .text = s2 },
        .null_lit => .null,
        .negate => |x| switch (ctxScalar(c, x, idx)) {
            .int => |v| .{ .int = -v },
            .float => |v| .{ .float = -v },
            else => .null,
        },
        .binary => |b| blk: {
            switch (b.op) {
                .add, .sub, .mul, .div, .mod => {},
                else => break :blk .null,
            }
            const l = ctxScalar(c, b.lhs, idx);
            const r = ctxScalar(c, b.rhs, idx);
            if (l == .null or r == .null) break :blk .null;
            if (l == .int and r == .int) {
                const a = l.int;
                const d = r.int;
                break :blk switch (b.op) {
                    .add => .{ .int = a +% d },
                    .sub => .{ .int = a -% d },
                    .mul => .{ .int = a *% d },
                    .div => if (d == 0) .null else .{ .int = @divTrunc(a, d) },
                    .mod => if (d == 0) .null else .{ .int = @rem(a, d) },
                    else => .null,
                };
            }
            const a = l.asFloat();
            const d = r.asFloat();
            break :blk switch (b.op) {
                .add => .{ .float = a + d },
                .sub => .{ .float = a - d },
                .mul => .{ .float = a * d },
                .div => if (d == 0) .null else .{ .float = a / d },
                .mod => if (d == 0) .null else .{ .float = @mod(a, d) },
                else => .null,
            };
        },
        .cast => |x| switch (ctxScalar(c, x.operand, idx)) {
            .int => |v| if (mapType(x.type_name) == .float) .{ .float = @floatFromInt(v) } else .{ .int = v },
            .float => |v| if (mapType(x.type_name) == .float) .{ .float = v } else .{ .int = @intFromFloat(v) },
            else => |v| v,
        },
        .call => |cl| ctxCall(c, cl.name, cl.args, idx),
        else => .null,
    };
}
pub threadlocal var ctx_str_ring: [4]std.ArrayList(u8) = .{ .empty, .empty, .empty, .empty };
pub threadlocal var ctx_str_pos: usize = 0;
pub fn ctxText(v: Value, buf: *[64]u8) ?[]const u8 {
    return switch (v) {
        .text => |x| x,
        .int => |x| std.fmt.bufPrint(buf, "{d}", .{x}) catch null,
        .uint => |x| std.fmt.bufPrint(buf, "{d}", .{x}) catch null,
        .float => |x| std.fmt.bufPrint(buf, "{d}", .{x}) catch null,
        .boolean => |x| if (x) "true" else "false",
        .null => null,
    };
}
pub fn ctxScratchText(t: []const u8) Value {
    ctx_str_pos = (ctx_str_pos + 1) % ctx_str_ring.len;
    const buf = &ctx_str_ring[ctx_str_pos];
    buf.clearRetainingCapacity();
    buf.appendSlice(std.heap.page_allocator, t) catch return .null;
    return .{ .text = buf.items };
}
pub fn ctxCall(c: EvalCtx, name: []const u8, args: []const *sql.Expr, idx: usize) Value {
    if (std.c.getenv("ZHDB_NO_CTX_FUNCS") != null) return .null;
    var vals: [8]Value = @splat(.null);
    const n = @min(args.len, vals.len);
    for (args[0..n], 0..) |call_arg, i| vals[i] = ctxScalar(c, call_arg, idx);
    if (std.ascii.eqlIgnoreCase(name, "booleq") or std.ascii.eqlIgnoreCase(name, "boolne")) {
        if (n < 2 or vals[0].isNull() or vals[1].isNull()) return .null;
        const eq = Value.eql(vals[0], vals[1]);
        return .{ .boolean = if (std.ascii.eqlIgnoreCase(name, "booleq")) eq else !eq };
    }
    if (std.ascii.eqlIgnoreCase(name, "coalesce")) {
        for (vals[0..n]) |v| if (v != .null) return v;
        return .null;
    }
    if (n == 0) return .null;
    const a = vals[0];
    if (std.ascii.eqlIgnoreCase(name, "length") or std.ascii.eqlIgnoreCase(name, "char_length") or std.ascii.eqlIgnoreCase(name, "character_length")) {
        var b: [64]u8 = undefined;
        const t = ctxText(a, &b) orelse return .null;
        return .{ .int = @intCast(t.len) };
    }
    if (std.ascii.eqlIgnoreCase(name, "abs")) {
        return switch (a) {
            .int => |v| .{ .int = if (v == std.math.minInt(i64)) v else @intCast(@abs(v)) },
            .float => |v| .{ .float = @abs(v) },
            else => .null,
        };
    }
    if (std.ascii.eqlIgnoreCase(name, "round")) {
        return switch (a) {
            .float => |v| .{ .float = @round(v) },
            .int => |v| .{ .int = v },
            else => .null,
        };
    }
    if (std.ascii.eqlIgnoreCase(name, "floor")) {
        return switch (a) {
            .float => |v| .{ .float = @floor(v) },
            .int => |v| .{ .int = v },
            else => .null,
        };
    }
    if (std.ascii.eqlIgnoreCase(name, "ceil") or std.ascii.eqlIgnoreCase(name, "ceiling")) {
        return switch (a) {
            .float => |v| .{ .float = @ceil(v) },
            .int => |v| .{ .int = v },
            else => .null,
        };
    }
    if (std.ascii.eqlIgnoreCase(name, "tostring")) {
        var b: [64]u8 = undefined;
        const t = ctxText(a, &b) orelse return .null;
        return ctxScratchText(t);
    }
    if (std.ascii.eqlIgnoreCase(name, "concat")) {
        ctx_str_pos = (ctx_str_pos + 1) % ctx_str_ring.len;
        const buf = &ctx_str_ring[ctx_str_pos];
        buf.clearRetainingCapacity();
        for (vals[0..n]) |v| {
            if (v == .null) continue;
            var b: [64]u8 = undefined;
            const t = ctxText(v, &b) orelse return .null;
            buf.appendSlice(std.heap.page_allocator, t) catch return .null;
        }
        return .{ .text = buf.items };
    }
    if (std.ascii.eqlIgnoreCase(name, "substr") or std.ascii.eqlIgnoreCase(name, "substring")) {
        if (n < 2) return .null;
        var b: [64]u8 = undefined;
        const t = ctxText(a, &b) orelse return .null;
        const start_i: i64 = switch (vals[1]) {
            .int => |x| x,
            .float => |f| @as(i64, @intFromFloat(f)),
            else => return .null,
        };
        if (start_i == 0) return .{ .text = "" };
        var begin: usize = undefined;
        if (start_i > 0) {
            begin = @min(@as(usize, @intCast(start_i - 1)), t.len);
        } else {
            const from_end = @as(usize, @intCast(-start_i));
            begin = if (from_end >= t.len) 0 else t.len - from_end;
        }
        var end: usize = t.len;
        if (n >= 3) {
            const len_i: i64 = switch (vals[2]) {
                .int => |x| x,
                .float => |f| @as(i64, @intFromFloat(f)),
                else => return .null,
            };
            if (len_i <= 0) return .{ .text = "" };
            end = @min(begin + @as(usize, @intCast(len_i)), t.len);
        }
        return ctxScratchText(t[begin..end]);
    }
    const cdate_parts = [_]struct { fn_name: []const u8, idx: usize }{
        .{ .fn_name = "toyear", .idx = 0 },
        .{ .fn_name = "tomonth", .idx = 1 },
        .{ .fn_name = "todayofmonth", .idx = 2 },
        .{ .fn_name = "tohour", .idx = 3 },
        .{ .fn_name = "tominute", .idx = 4 },
        .{ .fn_name = "tosecond", .idx = 5 },
    };
    for (cdate_parts) |dp| {
        if (std.ascii.eqlIgnoreCase(name, dp.fn_name)) {
            var b: [64]u8 = undefined;
            const t = ctxText(a, &b) orelse return .null;
            const parts = dateParts(t);
            return .{ .int = @intCast(parts[dp.idx]) };
        }
    }
    if (std.ascii.eqlIgnoreCase(name, "lower") or std.ascii.eqlIgnoreCase(name, "upper")) {
        var b: [64]u8 = undefined;
        const t = std.mem.trimEnd(u8, ctxText(a, &b) orelse return .null, " ");
        ctx_str_pos = (ctx_str_pos + 1) % ctx_str_ring.len;
        const buf = &ctx_str_ring[ctx_str_pos];
        buf.clearRetainingCapacity();
        buf.appendSlice(std.heap.page_allocator, t) catch return .null;
        if (std.ascii.eqlIgnoreCase(name, "lower")) {
            for (buf.items) |*ch| ch.* = std.ascii.toLower(ch.*);
        } else {
            for (buf.items) |*ch| ch.* = std.ascii.toUpper(ch.*);
        }
        return .{ .text = buf.items };
    }
    return .null;
}
pub fn evalPredCtx(c: EvalCtx, e: *sql.Expr, idx: usize) bool {
    switch (e.*) {
        .binary => |b| {
            switch (b.op) {
                .and_op => return evalPredCtx(c, b.lhs, idx) and evalPredCtx(c, b.rhs, idx),
                .or_op => return evalPredCtx(c, b.lhs, idx) or evalPredCtx(c, b.rhs, idx),
                else => {},
            }
            if (b.op == .regex or b.op == .regex_ne or b.op == .regex_ci or b.op == .regex_ne_ci) {
                const m = regexMatchValues(ctxScalar(c, b.lhs, idx), ctxScalar(c, b.rhs, idx));
                return if (b.op == .regex_ne or b.op == .regex_ne_ci) !m else m;
            }
            return rowCmp(ctxScalar(c, b.lhs, idx), ctxScalar(c, b.rhs, idx), b.op);
        },
        .not => |x| {
            if (ctxScalar(c, x, idx) == .null) return false;
            return !evalPredCtx(c, x, idx);
        },
        .in_list => |x| {
            const v = ctxScalar(c, x.operand, idx);
            if (v == .null) return false;
            var found = false;
            var has_null = false;
            for (x.items) |it| {
                const cand = ctxScalar(c, it, idx);
                if (cand == .null) {
                    has_null = true;
                    continue;
                }
                if (Value.eql(v, cand)) {
                    found = true;
                    break;
                }
            }
            if (x.negated and has_null) return false;
            return if (x.negated) !found else found;
        },
        .between => |x| {
            const v = ctxScalar(c, x.operand, idx);
            const ok = rowCmp(v, ctxScalar(c, x.low, idx), .ge) and rowCmp(v, ctxScalar(c, x.high, idx), .le);
            return if (x.negated) !ok else ok;
        },
        .is_null => |x| {
            const isn = ctxScalar(c, x.operand, idx) == .null;
            return if (x.negated) !isn else isn;
        },
        .in_subquery => |x| {
            const list = or_subq orelse return false;
            for (list) |m| {
                if (m.expr != e) continue;
                eval_key_buf.clearRetainingCapacity();
                const ka = std.heap.page_allocator;
                if (m.range_map) |rm| {
                    if (m.keys.len > 0) {
                        for (m.keys, 0..) |k, ki| {
                            const comp = ctxScalar(c, k, idx);
                            if (comp == .null) return false;
                            if (ki > 0) eval_key_buf.append(ka, 0x1f) catch return false;
                            const ok = appendKeyPart(&eval_key_buf, comp, ka) catch return false;
                            if (!ok) return false;
                        }
                    } else {
                        const v = ctxScalar(c, x.operand, idx);
                        if (v == .null) return false;
                        const ok = appendKeyPart(&eval_key_buf, v, ka) catch return false;
                        if (!ok) return false;
                    }
                    const bound = rm.get(eval_key_buf.items) orelse {
                        if (x.negated and m.has_null) return false;
                        return x.negated;
                    };
                    if (bound.is_str) {
                        var has_lo = false;
                        var lo_s: []const u8 = &.{};
                        var lo_strict = false;
                        var has_hi = false;
                        var hi_s: []const u8 = &.{};
                        var hi_strict = false;
                        var ri: usize = 0;
                        while (ri < m.range_n) : (ri += 1) {
                            const rk = m.range_keys[ri] orelse return false;
                            const ko = ctxScalar(c, rk, idx);
                            if (ko == .null) return false;
                            if (ko != .text) return false;
                            const sv = ko.text;
                            switch (m.range_ops[ri]) {
                                .ge, .gt => {
                                    const strict = m.range_ops[ri] == .gt;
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
                                    const strict = m.range_ops[ri] == .lt;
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
                        if (x.negated and m.has_null) return false;
                        return if (x.negated) !sh_hit else sh_hit;
                    }
                    var lower: f64 = -std.math.inf(f64);
                    var lower_strict = false;
                    var upper: f64 = std.math.inf(f64);
                    var upper_strict = false;
                    var ri: usize = 0;
                    while (ri < m.range_n) : (ri += 1) {
                        const rk = m.range_keys[ri] orelse return false;
                        const ko = ctxScalar(c, rk, idx);
                        if (ko == .null) return false;
                        const kv: f64 = switch (ko) {
                            .int => |i| @floatFromInt(i),
                            .float => |f| f,
                            .boolean => |b| @floatFromInt(@intFromBool(b)),
                            else => return false,
                        };
                        switch (m.range_ops[ri]) {
                            .ge, .gt => {
                                const strict = m.range_ops[ri] == .gt;
                                if (kv > lower) {
                                    lower = kv;
                                    lower_strict = strict;
                                } else if (kv == lower) {
                                    lower_strict = lower_strict or strict;
                                }
                            },
                            .le, .lt => {
                                const strict = m.range_ops[ri] == .lt;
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
                    if (x.negated and m.has_null) return false;
                    return if (x.negated) !hit else hit;
                }
                if (m.keys.len > 0) {
                    for (m.keys, 0..) |k, ki| {
                        const comp = ctxScalar(c, k, idx);
                        if (comp == .null) return false;
                        if (ki > 0) eval_key_buf.append(ka, 0x1f) catch return false;
                        const ok = appendKeyPart(&eval_key_buf, comp, ka) catch return false;
                        if (!ok) return false;
                    }
                } else {
                    const v = ctxScalar(c, x.operand, idx);
                    if (v == .null) return false;
                    const ok = appendKeyPart(&eval_key_buf, v, ka) catch return false;
                    if (!ok) return false;
                }
                const in_set = m.set.contains(eval_key_buf.items);
                if (x.negated and m.has_null) return false;
                return if (x.negated) !in_set else in_set;
            }
            return false;
        },
        .exists => return false,
        .like => |l| {
            const v = ctxScalar(c, l.operand, idx);
            const pat = ctxScalar(c, l.pattern, idx);
            if (v != .text or pat != .text) return false;
            const m = if (l.similar) similarMatch(std.heap.page_allocator, v.text, pat.text) else if (l.ci) likeMatchCiEscape(v.text, pat.text, l.escape) else likeMatchEscape(v.text, pat.text, l.escape);
            return if (l.negated) !m else m;
        },
        else => {
            const v = ctxScalar(c, e, idx);
            return switch (v) {
                .int => |i| i != 0,
                .float => |f| f != 0,
                .boolean => |b| b,
                else => false,
            };
        },
    }
}
pub fn exprHasSubquery(e: *sql.Expr) bool {
    return switch (e.*) {
        .scalar_sub, .in_subquery, .exists => true,
        .binary => |b| exprHasSubquery(b.lhs) or exprHasSubquery(b.rhs),
        .negate, .bitnot, .not => |x| exprHasSubquery(x),
        .cast => |c| exprHasSubquery(c.operand),
        .is_null => |x| exprHasSubquery(x.operand),
        .like => |x| exprHasSubquery(x.operand) or exprHasSubquery(x.pattern),
        .call => |c| blk: {
            for (c.args) |a| if (exprHasSubquery(a)) break :blk true;
            break :blk false;
        },
        .case_expr => |c| blk: {
            for (c.whens) |w| if (exprHasSubquery(w.cond) or exprHasSubquery(w.then)) break :blk true;
            if (c.else_expr) |x| if (exprHasSubquery(x)) break :blk true;
            break :blk false;
        },
        else => false,
    };
}
pub fn evalPredRow(e: *sql.Expr, row: []const Value) bool {
    return evalPredCtx(.{ .row = row }, e, 0);
}
pub fn pgAttrTypeOid(c: Column) i64 {
    var b: [64]u8 = undefined;
    const n = @min(c.type_name.len, b.len);
    const l = std.ascii.lowerString(b[0..n], c.type_name[0..n]);
    if (std.mem.eql(u8, l, "bigint") or std.mem.eql(u8, l, "int8")) return 20;
    if (std.mem.eql(u8, l, "smallint") or std.mem.eql(u8, l, "int2")) return 21;
    if (std.mem.eql(u8, l, "integer") or std.mem.eql(u8, l, "int4") or std.mem.eql(u8, l, "int")) return 23;
    if (std.mem.startsWith(u8, l, "character varying") or std.mem.startsWith(u8, l, "varchar")) return 1043;
    if (std.mem.eql(u8, l, "character") or std.mem.startsWith(u8, l, "character(") or std.mem.eql(u8, l, "char") or std.mem.startsWith(u8, l, "char(") or std.mem.startsWith(u8, l, "bpchar")) return 1042;
    if (std.mem.startsWith(u8, l, "numeric") or std.mem.startsWith(u8, l, "decimal")) return 1700;
    if (std.mem.startsWith(u8, l, "timestamp")) return if (std.mem.indexOf(u8, l, "with time zone") != null) 1184 else 1114;
    if (std.mem.startsWith(u8, l, "time")) return if (std.mem.indexOf(u8, l, "with time zone") != null) 1266 else 1083;
    if (std.mem.startsWith(u8, l, "date")) return 1082;
    if (std.mem.startsWith(u8, l, "uuid")) return 2950;
    if (std.mem.startsWith(u8, l, "jsonb")) return 3802;
    if (std.mem.startsWith(u8, l, "json")) return 114;
    if (std.mem.startsWith(u8, l, "bytea")) return 17;
    if (std.mem.startsWith(u8, l, "real") or std.mem.startsWith(u8, l, "float4")) return 700;
    if (std.mem.startsWith(u8, l, "double") or std.mem.startsWith(u8, l, "float8")) return 701;
    if (std.mem.eql(u8, l, "box")) return 603;
    if (std.mem.eql(u8, l, "point")) return 600;
    if (std.mem.eql(u8, l, "lseg")) return 601;
    if (std.mem.eql(u8, l, "path")) return 602;
    if (std.mem.eql(u8, l, "polygon")) return 604;
    if (std.mem.eql(u8, l, "line")) return 628;
    if (std.mem.eql(u8, l, "circle")) return 718;
    return switch (c.ty) {
        .int => 23,
        .boolean => 16,
        .float => 701,
        else => 25,
    };
}
pub fn pgAttrTypmod(c: Column) i64 {
    var b: [64]u8 = undefined;
    const src = if (c.decl_type.len > 0) c.decl_type else c.type_name;
    const n = @min(src.len, b.len);
    const l = std.mem.trim(u8, std.ascii.lowerString(b[0..n], src[0..n]), " \t");
    const lp = std.mem.indexOfScalar(u8, l, '(') orelse return -1;
    const rp = std.mem.lastIndexOfScalar(u8, l, ')') orelse return -1;
    if (rp <= lp + 1) return -1;
    const inner = std.mem.trim(u8, l[lp + 1 .. rp], " \t");
    if (std.mem.startsWith(u8, l, "numeric") or std.mem.startsWith(u8, l, "decimal")) {
        const comma = std.mem.indexOfScalar(u8, inner, ',');
        const p = std.fmt.parseInt(i64, std.mem.trim(u8, if (comma) |x| inner[0..x] else inner, " \t"), 10) catch return -1;
        const s = if (comma) |x| std.fmt.parseInt(i64, std.mem.trim(u8, inner[x + 1 ..], " \t"), 10) catch return -1 else 0;
        if (p <= 0) return -1;
        return ((p << 16) | (s & 0x7ff)) + 4;
    }
    const size = std.fmt.parseInt(i64, inner, 10) catch return -1;
    if (std.mem.startsWith(u8, l, "character") or std.mem.startsWith(u8, l, "varchar") or
        std.mem.startsWith(u8, l, "char") or std.mem.startsWith(u8, l, "bit")) return size + 4;
    return size;
}
pub fn selWantsView(sel: *sql.Select) bool {
    if (sel.group_by.len > 0 or sel.having != null or sel.distinct) return true;
    for (sel.items) |it| {
        switch (it.expr.*) {
            .call => |c| {
                const n = c.name;
                if (std.ascii.eqlIgnoreCase(n, "count") or std.ascii.eqlIgnoreCase(n, "sum") or std.ascii.eqlIgnoreCase(n, "min") or std.ascii.eqlIgnoreCase(n, "max") or
                    std.ascii.eqlIgnoreCase(n, "avg")) return true;
            },
            else => {},
        }
    }
    return false;
}
pub fn scopeNames(alloc: std.mem.Allocator, sub: *sql.Select) ![]const []const u8 {
    var list = std.ArrayList([]const u8).empty;
    const add = struct {
        fn f(l: *std.ArrayList([]const u8), al: std.mem.Allocator, name: []const u8) !void {
            var base = name;
            if (std.mem.lastIndexOfScalar(u8, base, '.')) |dot| base = base[dot + 1 ..];
            try l.append(al, base);
        }
    }.f;
    switch (sub.from orelse return try list.toOwnedSlice(alloc)) {
        .table => |t| try add(&list, alloc, t),
        .subquery => {},
        .function => |f| try add(&list, alloc, f.name),
        .values => {},
    }
    if (sub.alias) |a| try add(&list, alloc, a);
    if (sub.join) |j| try add(&list, alloc, j.table);
    return try list.toOwnedSlice(alloc);
}
pub fn refsOuter(e: *sql.Expr, allowed: []const []const u8) bool {
    return switch (e.*) {
        .column => |n| !qualifierAllowed(n, allowed),
        .column_idx => false,
        .binary => |b| refsOuter(b.lhs, allowed) or refsOuter(b.rhs, allowed),
        .negate => |x| refsOuter(x, allowed),
        .not => |x| refsOuter(x, allowed),
        .is_null => |x| refsOuter(x.operand, allowed),
        .like => |x| refsOuter(x.operand, allowed) or refsOuter(x.pattern, allowed),
        .in_list => |x| blk: {
            if (refsOuter(x.operand, allowed)) break :blk true;
            for (x.items) |it| if (refsOuter(it, allowed)) break :blk true;
            break :blk false;
        },
        .between => |x| refsOuter(x.operand, allowed) or refsOuter(x.low, allowed) or refsOuter(x.high, allowed),
        .cast => |x| refsOuter(x.operand, allowed),
        .call => |c| blk: {
            for (c.args) |a| if (refsOuter(a, allowed)) break :blk true;
            break :blk false;
        },
        .case_expr => |c| blk: {
            for (c.whens) |w| {
                if (refsOuter(w.cond, allowed) or refsOuter(w.then, allowed)) break :blk true;
            }
            if (c.else_expr) |el| if (refsOuter(el, allowed)) break :blk true;
            break :blk false;
        },
        .in_subquery => |x| refsOuter(x.operand, allowed),
        else => false,
    };
}
pub fn splitRangeCorrelated(
    alloc: std.mem.Allocator,
    e: *sql.Expr,
    allowed: []const []const u8,
    inner_expr: *?*sql.Expr,
    outer_expr: *?*sql.Expr,
    op_out: *?sql.BinOp,
    preds: *std.ArrayList(*sql.Expr),
) EngineError!bool {
    switch (e.*) {
        .binary => |b| {
            if (b.op == .and_op) {
                if (!try splitRangeCorrelated(alloc, b.lhs, allowed, inner_expr, outer_expr, op_out, preds)) return false;
                return try splitRangeCorrelated(alloc, b.rhs, allowed, inner_expr, outer_expr, op_out, preds);
            }
            if (b.op == .lt or b.op == .le or b.op == .gt or b.op == .ge) {
                const lo = refsOuter(b.lhs, allowed);
                const ro = refsOuter(b.rhs, allowed);
                if (lo and !ro) {
                    if (outer_expr.* != null) return false;
                    outer_expr.* = b.lhs;
                    inner_expr.* = b.rhs;
                    op_out.* = switch (b.op) {
                        .lt => .gt,
                        .le => .ge,
                        .gt => .lt,
                        .ge => .le,
                        else => b.op,
                    };
                    return true;
                }
                if (ro and !lo) {
                    if (outer_expr.* != null) return false;
                    outer_expr.* = b.rhs;
                    inner_expr.* = b.lhs;
                    op_out.* = b.op;
                    return true;
                }
                if (!lo and !ro) {
                    try preds.append(alloc, e);
                    return true;
                }
                return false;
            }
            if (refsOuter(e, allowed)) return false;
            try preds.append(alloc, e);
            return true;
        },
        else => {
            if (refsOuter(e, allowed)) return false;
            try preds.append(alloc, e);
            return true;
        },
    }
}
pub const RangeCorr = struct { inner: *sql.Expr, outer: *sql.Expr, op: sql.BinOp };
pub const RangeBound = struct {
    lo: f64 = 0,
    hi: f64 = 0,
    keys: []const f64 = &.{},
    is_str: bool = false,
    slo: []const u8 = &.{},
    shi: []const u8 = &.{},
    skeys: []const []const u8 = &.{},
    pub fn hits(self: RangeBound, lower: f64, lower_strict: bool, upper: f64, upper_strict: bool) bool {
        if (self.keys.len > 0) {
            var lo: usize = 0;
            var hi: usize = self.keys.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                const k = self.keys[mid];
                const before = if (lower_strict) k <= lower else k < lower;
                if (before) lo = mid + 1 else hi = mid;
            }
            if (lo >= self.keys.len) return false;
            const k = self.keys[lo];
            return if (upper_strict) k < upper else k <= upper;
        }
        const lower_ok = if (lower_strict) self.hi > lower else self.hi >= lower;
        const upper_ok = if (upper_strict) self.lo < upper else self.lo <= upper;
        return lower_ok and upper_ok;
    }
    pub fn hitsStrRange(
        self: RangeBound,
        has_lo: bool,
        lower: []const u8,
        lower_strict: bool,
        has_hi: bool,
        upper: []const u8,
        upper_strict: bool,
    ) bool {
        if (self.skeys.len > 0) {
            var lo: usize = 0;
            if (has_lo) {
                var hi: usize = self.skeys.len;
                while (lo < hi) {
                    const mid = lo + (hi - lo) / 2;
                    const ord = std.mem.order(u8, self.skeys[mid], lower);
                    const before = if (lower_strict) ord != .gt else ord == .lt;
                    if (before) lo = mid + 1 else hi = mid;
                }
            }
            if (lo >= self.skeys.len) return false;
            if (!has_hi) return true;
            const ord2 = std.mem.order(u8, self.skeys[lo], upper);
            return if (upper_strict) ord2 == .lt else ord2 != .gt;
        }
        var ok = true;
        if (has_lo) {
            ok = ok and if (lower_strict) std.mem.order(u8, self.shi, lower) == .gt else std.mem.order(u8, self.shi, lower) != .lt;
        }
        if (has_hi) {
            ok = ok and if (upper_strict) std.mem.order(u8, self.slo, upper) == .lt else std.mem.order(u8, self.slo, upper) != .gt;
        }
        return ok;
    }
};
pub const RangeAcc = struct {
    nums: std.StringHashMap(std.ArrayList(f64)),
    strs: std.StringHashMap(std.ArrayList([]const u8)),
    pub fn init(a: std.mem.Allocator) RangeAcc {
        return .{
            .nums = std.StringHashMap(std.ArrayList(f64)).init(a),
            .strs = std.StringHashMap(std.ArrayList([]const u8)).init(a),
        };
    }
    pub fn deinit(self: *RangeAcc, a: std.mem.Allocator) void {
        var it = self.nums.valueIterator();
        while (it.next()) |v| v.deinit(a);
        self.nums.deinit();
        var it2 = self.strs.valueIterator();
        while (it2.next()) |v| v.deinit(a);
        self.strs.deinit();
    }
    pub fn addNum(self: *RangeAcc, a: std.mem.Allocator, key: []const u8, v: f64) void {
        if (self.nums.getPtr(key)) |l| {
            l.append(a, v) catch {};
            return;
        }
        const kd = a.dupe(u8, key) catch return;
        var l = std.ArrayList(f64).empty;
        l.append(a, v) catch {};
        self.nums.put(kd, l) catch {};
    }
    pub fn addStr(self: *RangeAcc, a: std.mem.Allocator, key: []const u8, v: []const u8) void {
        if (self.strs.getPtr(key)) |l| {
            const vd = a.dupe(u8, v) catch return;
            l.append(a, vd) catch {};
            return;
        }
        const kd = a.dupe(u8, key) catch return;
        const vd = a.dupe(u8, v) catch return;
        var l = std.ArrayList([]const u8).empty;
        l.append(a, vd) catch {};
        self.strs.put(kd, l) catch {};
    }
};
pub const RANGE_MAX: usize = 2;
pub const RANGE_KEY_BUDGET: usize = 8_000_000;
pub const RANGE_STR_BUDGET: usize = 64 << 20;
pub const RES_CDF_BUDGET: usize = 8 << 20;
pub fn splitCorrelated(
    alloc: std.mem.Allocator,
    e: *sql.Expr,
    allowed: []const []const u8,
    outer_keys: *std.ArrayList(*sql.Expr),
    inner_items: *std.ArrayList(*sql.Expr),
    preds: *std.ArrayList(*sql.Expr),
    range_out: *[2]?RangeCorr,
    range_n: *u8,
) EngineError!bool {
    switch (e.*) {
        .binary => |b| {
            if (b.op == .and_op) {
                if (!try splitCorrelated(alloc, b.lhs, allowed, outer_keys, inner_items, preds, range_out, range_n)) return false;
                return try splitCorrelated(alloc, b.rhs, allowed, outer_keys, inner_items, preds, range_out, range_n);
            }
            if (b.op == .lt or b.op == .le or b.op == .gt or b.op == .ge) {
                const lo = refsOuter(b.lhs, allowed);
                const ro = refsOuter(b.rhs, allowed);
                var rc: ?RangeCorr = null;
                if (lo and !ro) {
                    rc = .{
                        .inner = b.rhs,
                        .outer = b.lhs,
                        .op = switch (b.op) {
                            .lt => .gt,
                            .le => .ge,
                            .gt => .lt,
                            .ge => .le,
                            else => b.op,
                        },
                    };
                } else if (ro and !lo) {
                    rc = .{ .inner = b.lhs, .outer = b.rhs, .op = b.op };
                } else if (!lo and !ro) {
                    try preds.append(alloc, e);
                    return true;
                } else return false;
                if (range_n.* >= RANGE_MAX) return false;
                range_out[range_n.*] = rc;
                range_n.* += 1;
                return true;
            }
            if (b.op == .eq) {
                const lo = refsOuter(b.lhs, allowed);
                const ro = refsOuter(b.rhs, allowed);
                if (lo and !ro) {
                    try outer_keys.append(alloc, b.lhs);
                    try inner_items.append(alloc, b.rhs);
                    return true;
                }
                if (ro and !lo) {
                    try outer_keys.append(alloc, b.rhs);
                    try inner_items.append(alloc, b.lhs);
                    return true;
                }
                if (!lo and !ro) {
                    try preds.append(alloc, e);
                    return true;
                }
                return false;
            }
            if (refsOuter(e, allowed)) return false;
            try preds.append(alloc, e);
            return true;
        },
        else => {
            if (refsOuter(e, allowed)) return false;
            try preds.append(alloc, e);
            return true;
        },
    }
}
pub fn andAll(alloc: std.mem.Allocator, preds: []const *sql.Expr) EngineError!?*sql.Expr {
    if (preds.len == 0) return null;
    var acc = preds[0];
    var i: usize = 1;
    while (i < preds.len) : (i += 1) {
        const e = try alloc.create(sql.Expr);
        e.* = .{ .binary = .{ .op = .and_op, .lhs = acc, .rhs = preds[i] } };
        acc = e;
    }
    return acc;
}
pub fn checkSubqueryScope(sub: *sql.Select) EngineError!void {
    var allowed: [4][]const u8 = undefined;
    var n: usize = 0;
    const add = struct {
        fn f(list: *[4][]const u8, count: *usize, name: []const u8) void {
            var base = name;
            if (std.mem.lastIndexOfScalar(u8, base, '.')) |dot| base = base[dot + 1 ..];
            if (count.* < list.len) {
                list[count.*] = base;
                count.* += 1;
            }
        }
    }.f;
    switch (sub.from orelse return) {
        .table => |t| add(&allowed, &n, t),
        .subquery => |sq| {
            _ = sq;
            return;
        },
        .function => |f| add(&allowed, &n, f.name),
        .values => {},
    }
    if (sub.alias) |a| add(&allowed, &n, a);
    if (sub.join) |j| add(&allowed, &n, j.table);
    for (sub.items) |it| try checkExprScope(it.expr, allowed[0..n]);
    if (sub.where) |w| try checkExprScope(w, allowed[0..n]);
    for (sub.group_by) |g| try checkExprScope(g, allowed[0..n]);
    if (sub.having) |h| try checkExprScope(h, allowed[0..n]);
    for (sub.order_by) |o| try checkExprScope(o.expr, allowed[0..n]);
}
pub fn qualifierAllowed(name: []const u8, allowed: []const []const u8) bool {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return true;
    const q = name[0..dot];
    for (allowed) |a| {
        if (std.ascii.eqlIgnoreCase(q, a)) return true;
    }
    return false;
}
pub fn checkExprScope(e: *sql.Expr, allowed: []const []const u8) EngineError!void {
    switch (e.*) {
        .column => |n| {
            if (!qualifierAllowed(n, allowed)) return error.CorrelatedSubquery;
        },
        .binary => |b| {
            try checkExprScope(b.lhs, allowed);
            try checkExprScope(b.rhs, allowed);
        },
        .negate => |x| try checkExprScope(x, allowed),
        .not => |x| try checkExprScope(x, allowed),
        .is_null => |x| try checkExprScope(x.operand, allowed),
        .like => |x| {
            try checkExprScope(x.operand, allowed);
            try checkExprScope(x.pattern, allowed);
        },
        .in_list => |x| {
            try checkExprScope(x.operand, allowed);
            for (x.items) |it| try checkExprScope(it, allowed);
        },
        .between => |x| {
            try checkExprScope(x.operand, allowed);
            try checkExprScope(x.low, allowed);
            try checkExprScope(x.high, allowed);
        },
        .cast => |x| try checkExprScope(x.operand, allowed),
        .call => |c| for (c.args) |a| try checkExprScope(a, allowed),
        .case_expr => |c| {
            for (c.whens) |w| {
                try checkExprScope(w.cond, allowed);
                try checkExprScope(w.then, allowed);
            }
            if (c.else_expr) |el| try checkExprScope(el, allowed);
        },
        .in_subquery => |x| try checkExprScope(x.operand, allowed),
        else => {},
    }
}
pub fn exprEqLoose(a: *sql.Expr, b: *sql.Expr) bool {
    if (std.meta.activeTag(a.*) != std.meta.activeTag(b.*)) return false;
    return switch (a.*) {
        .column => |n| std.ascii.eqlIgnoreCase(baseColName(n), baseColName(b.column)),
        .column_idx => |c| std.ascii.eqlIgnoreCase(baseColName(c.name), baseColName(b.column_idx.name)),
        .int => |x| x == b.int,
        .float => |x| x == b.float,
        .string => |x| std.mem.eql(u8, x, b.string),
        .null_lit => true,
        .binary => |x| x.op == b.binary.op and exprEqLoose(x.lhs, b.binary.lhs) and exprEqLoose(x.rhs, b.binary.rhs),
        .negate => |x| exprEqLoose(x, b.negate),
        .not => |x| exprEqLoose(x, b.not),
        .cast => |c| std.ascii.eqlIgnoreCase(c.type_name, b.cast.type_name) and exprEqLoose(c.operand, b.cast.operand),
        .call => |c| blk: {
            if (!std.ascii.eqlIgnoreCase(c.name, b.call.name) or c.args.len != b.call.args.len) break :blk false;
            for (c.args, 0..) |x, i| if (!exprEqLoose(x, b.call.args[i])) break :blk false;
            break :blk true;
        },
        .between => |x| exprEqLoose(x.operand, b.between.operand) and exprEqLoose(x.low, b.between.low) and exprEqLoose(x.high, b.between.high),
        .is_null => |x| exprEqLoose(x.operand, b.is_null.operand) and x.negated == b.is_null.negated,
        .field => |x| std.ascii.eqlIgnoreCase(x.name, b.field.name) and exprEqLoose(x.base, b.field.base),
        else => false,
    };
}
pub fn isUsingColumn(sel: *sql.Select, nm: []const u8) bool {
    const j = sel.join orelse return false;
    const base = if (std.mem.lastIndexOfScalar(u8, nm, '.')) |d| nm[d + 1 ..] else nm;
    for (j.using_cols) |u| if (std.ascii.eqlIgnoreCase(u, base)) return true;
    return false;
}
pub fn fdUngrouped(alloc: std.mem.Allocator, e: *sql.Expr, cols: []Column, gbases: *std.StringHashMap(void), tcover: *std.StringHashMap(void)) ?[]const u8 {
    return switch (e.*) {
        .column => |nm| blk: {
            const base = if (std.mem.lastIndexOfScalar(u8, nm, '.')) |d| nm[d + 1 ..] else nm;
            if (gbases.contains(base)) break :blk null;
            var ci_opt = findColSlice(cols, nm);
            if (ci_opt == null and std.mem.indexOfScalar(u8, nm, '.') != null) ci_opt = findColSlice(cols, base);
            if (ci_opt) |ci| {
                var tb: [256]u8 = undefined;
                if (cols[ci].table_name.len > 0) {
                    const tl = std.ascii.lowerString(tb[0..@min(cols[ci].table_name.len, tb.len)], cols[ci].table_name[0..@min(cols[ci].table_name.len, tb.len)]);
                    if (tcover.contains(tl)) break :blk null;
                }
                if (cols[ci].source.len > 0) {
                    const sl = std.ascii.lowerString(tb[0..@min(cols[ci].source.len, tb.len)], cols[ci].source[0..@min(cols[ci].source.len, tb.len)]);
                    if (tcover.contains(sl)) break :blk null;
                }
                if (std.mem.indexOfScalar(u8, nm, '.') != null) {
                    if (cols[ci].source.len > 0) break :blk std.fmt.allocPrint(alloc, "{s}.{s}", .{ cols[ci].source, base }) catch nm;
                    break :blk alloc.dupe(u8, nm) catch nm;
                }
                if (cols[ci].source.len > 0) break :blk std.fmt.allocPrint(alloc, "{s}.{s}", .{ cols[ci].source, base }) catch base;
                if (cols[ci].table_name.len > 0) break :blk std.fmt.allocPrint(alloc, "{s}.{s}", .{ cols[ci].table_name, base }) catch base;
                break :blk alloc.dupe(u8, base) catch base;
            }
            break :blk null;
        },
        .call => |c| blk: {
            if (isAggCall(c.name)) break :blk null;
            for (c.args) |a| if (fdUngrouped(alloc, a, cols, gbases, tcover)) |u| break :blk u;
            break :blk null;
        },
        .binary => |b| fdUngrouped(alloc, b.lhs, cols, gbases, tcover) orelse fdUngrouped(alloc, b.rhs, cols, gbases, tcover),
        .negate => |x| fdUngrouped(alloc, x, cols, gbases, tcover),
        .not => |x| fdUngrouped(alloc, x, cols, gbases, tcover),
        .is_null => |x| fdUngrouped(alloc, x.operand, cols, gbases, tcover),
        .cast => |c| fdUngrouped(alloc, c.operand, cols, gbases, tcover),
        .between => |x| fdUngrouped(alloc, x.operand, cols, gbases, tcover) orelse fdUngrouped(alloc, x.low, cols, gbases, tcover) orelse fdUngrouped(alloc, x.high, cols, gbases, tcover),
        .case_expr => |c| blk: {
            for (c.whens) |w| if (fdUngrouped(alloc, w.then, cols, gbases, tcover)) |u| break :blk u;
            if (c.else_expr) |el| if (fdUngrouped(alloc, el, cols, gbases, tcover)) |u| break :blk u;
            break :blk null;
        },
        .window => |w| blk: {
            for (w.args) |a| if (fdUngrouped(alloc, a, cols, gbases, tcover)) |u| break :blk u;
            break :blk null;
        },
        .ordered_agg => null,
        else => null,
    };
}
pub fn isWholeRowRef(e: *sql.Expr, cols: []Column) bool {
    if (e.* != .column) return false;
    const nm = e.column;
    if (findColSlice(cols, nm) != null) return false;
    if (cols.len == 0) return false;
    if (std.ascii.eqlIgnoreCase(nm, cols[0].table_name)) return true;
    if (std.ascii.eqlIgnoreCase(nm, cols[0].source)) return true;
    return false;
}
pub fn recordFieldNeedsQuote(t: []const u8) bool {
    if (t.len == 0) return true;
    for (t) |ch| {
        switch (ch) {
            ',', '(', ')', '"', '\\', ' ', '\t', '\r', '\n' => return true,
            else => {},
        }
    }
    return false;
}
pub fn renderRowText(alloc: std.mem.Allocator, row: []const Value, cols: []Column) ![]const u8 {
    var b = std.ArrayList(u8).empty;
    try b.append(alloc, '(');
    const n = @min(row.len, cols.len);
    for (row[0..n], 0..) |v, i| {
        if (i > 0) try b.append(alloc, ',');
        if (v.isNull()) continue;
        const txt = if (v == .boolean) (if (v.boolean) "t" else "f") else try formatValue(alloc, v);
        if (!recordFieldNeedsQuote(txt)) {
            try b.appendSlice(alloc, txt);
            continue;
        }
        try b.append(alloc, '"');
        for (txt) |ch| {
            if (ch == '"') try b.append(alloc, '"');
            try b.append(alloc, ch);
        }
        try b.append(alloc, '"');
    }
    try b.append(alloc, ')');
    return b.toOwnedSlice(alloc);
}
pub fn parseBoolInput(text: []const u8) ?bool {
    const s = std.mem.trim(u8, text, " \t\r\n");
    const true_vals = [_][]const u8{ "t", "tr", "tru", "true", "y", "ye", "yes", "on", "1" };
    const false_vals = [_][]const u8{ "f", "fa", "fal", "fals", "false", "n", "no", "of", "off", "0" };
    for (true_vals) |v| if (std.ascii.eqlIgnoreCase(s, v)) return true;
    for (false_vals) |v| if (std.ascii.eqlIgnoreCase(s, v)) return false;
    return null;
}
pub fn sqlParamSubst(alloc: std.mem.Allocator, body: []const u8, sig: []const u8) ![]const u8 {
    var names = std.ArrayList([]const u8).empty;
    defer names.deinit(alloc);
    var it = std.mem.splitScalar(u8, sig, ',');
    while (it.next()) |part| {
        var toks = std.mem.tokenizeAny(u8, part, " \t\r\n");
        var nm = toks.next() orelse continue;
        if (nm.len > 0 and nm[0] == '"') nm = nm[1..@max(1, nm.len - 1)];
        if (std.ascii.eqlIgnoreCase(nm, "out") or std.mem.eql(u8, nm, "IN")) continue;
        try names.append(alloc, nm);
    }
    if (names.items.len == 0) return body;
    var out = std.ArrayList(u8).empty;
    var i: usize = 0;
    while (i < body.len) {
        const c = body[i];
        if (c == '\'') {
            const st = i;
            i += 1;
            while (i < body.len) {
                if (body[i] == '\'') {
                    if (i + 1 < body.len and body[i + 1] == '\'') {
                        i += 2;
                        continue;
                    }
                    i += 1;
                    break;
                }
                i += 1;
            }
            try out.appendSlice(alloc, body[st..i]);
            continue;
        }
        if (std.ascii.isAlphabetic(c) or c == '_') {
            const st = i;
            i += 1;
            while (i < body.len and (std.ascii.isAlphanumeric(body[i]) or body[i] == '_')) i += 1;
            const tok = body[st..i];
            var idx: ?usize = null;
            for (names.items, 0..) |nm, k| if (std.ascii.eqlIgnoreCase(nm, tok)) {
                idx = k;
                break;
            };
            if (idx) |k| try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "${d}", .{k + 1})) else try out.appendSlice(alloc, tok);
            continue;
        }
        try out.append(alloc, c);
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}
pub fn xidArgU64(v: Value) !u64 {
    return switch (v) {
        .uint => |x| x,
        .int => |x| if (x < 0) 0 else @intCast(x),
        .text => |t| switch (parseXidText(t, 64)) {
            .value => |x| x,
            else => 0,
        },
        else => 0,
    };
}
pub fn parseXidText(text: []const u8, bits: u8) union(enum) { value: u64, invalid, out_of_range } {
    var s = std.mem.trim(u8, text, " \t\r\n");
    if (s.len == 0) return .invalid;
    var neg = false;
    if (s[0] == '-' or s[0] == '+') {
        neg = s[0] == '-';
        s = s[1..];
    }
    if (s.len == 0) return .invalid;
    var v: u64 = 0;
    if (s.len > 2 and s[0] == '0' and (s[1] == 'x' or s[1] == 'X')) {
        for (s[2..]) |ch| {
            const d = std.fmt.charToDigit(ch, 16) catch return .invalid;
            const ov = @mulWithOverflow(v, @as(u64, 16));
            if (ov[1] != 0) return .out_of_range;
            const ad = @addWithOverflow(ov[0], d);
            if (ad[1] != 0) return .out_of_range;
            v = ad[0];
        }
    } else if (s.len > 1 and s[0] == '0') {
        for (s[1..]) |ch| {
            if (ch < '0' or ch > '7') return .invalid;
            const ov = @mulWithOverflow(v, @as(u64, 8));
            if (ov[1] != 0) return .out_of_range;
            const ad = @addWithOverflow(ov[0], ch - '0');
            if (ad[1] != 0) return .out_of_range;
            v = ad[0];
        }
    } else {
        for (s) |ch| {
            if (ch < '0' or ch > '9') return .invalid;
            const ov = @mulWithOverflow(v, @as(u64, 10));
            if (ov[1] != 0) return .out_of_range;
            const ad = @addWithOverflow(ov[0], ch - '0');
            if (ad[1] != 0) return .out_of_range;
            v = ad[0];
        }
    }
    if (neg) {
        v = 0 -% v;
        if (bits == 32) v &= 0xFFFFFFFF;
    } else if (bits == 32 and v > 0xFFFFFFFF) return .out_of_range;
    return .{ .value = v };
}
pub fn isXidCast(e: *sql.Expr) bool {
    return e.* == .cast and std.ascii.eqlIgnoreCase(e.cast.type_name, "xid");
}
pub fn canonSnapshot(alloc: std.mem.Allocator, text: []const u8) ![]const u8 {
    const s = std.mem.trim(u8, text, " \t\r\n");
    const p1 = std.mem.indexOfScalar(u8, s, ':') orelse return error.Invalid;
    const p2rel = std.mem.indexOfScalar(u8, s[p1 + 1 ..], ':') orelse return error.Invalid;
    const p2 = p1 + 1 + p2rel;
    const xmin = std.fmt.parseInt(i64, s[0..p1], 10) catch return error.Invalid;
    const xmax = std.fmt.parseInt(i64, s[p1 + 1 .. p2], 10) catch return error.Invalid;
    if (xmin <= 0 or xmax <= xmin) return error.Invalid;
    var out = std.ArrayList(u8).empty;
    try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{d}:{d}:", .{ xmin, xmax }));
    const rest = s[p2 + 1 ..];
    var it = std.mem.splitScalar(u8, rest, ',');
    var prev: i64 = std.math.minInt(i64);
    var first = true;
    while (it.next()) |part| {
        const t = std.mem.trim(u8, part, " \t\r\n");
        if (t.len == 0) continue;
        const v = std.fmt.parseInt(i64, t, 10) catch return error.Invalid;
        if (v < xmin or v >= xmax) return error.Invalid;
        if (!first and v < prev) return error.Invalid;
        if (v != prev) {
            if (!first) try out.append(alloc, ',');
            try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{d}", .{v}));
            first = false;
        }
        prev = v;
    }
    return out.toOwnedSlice(alloc);
}
pub fn snapBounds(text: []const u8) ?struct { xmin: i64, xmax: i64, rest: []const u8 } {
    const s = std.mem.trim(u8, text, " \t\r\n");
    const p1 = std.mem.indexOfScalar(u8, s, ':') orelse return null;
    const p2rel = std.mem.indexOfScalar(u8, s[p1 + 1 ..], ':') orelse return null;
    const p2 = p1 + 1 + p2rel;
    const xmin = std.fmt.parseInt(i64, s[0..p1], 10) catch return null;
    const xmax = std.fmt.parseInt(i64, s[p1 + 1 .. p2], 10) catch return null;
    return .{ .xmin = xmin, .xmax = xmax, .rest = s[p2 + 1 ..] };
}
pub fn isSrfCall(n: []const u8) bool {
    return std.ascii.eqlIgnoreCase(n, "generate_series") or std.ascii.eqlIgnoreCase(n, "unnest") or
        std.ascii.eqlIgnoreCase(n, "generate_subscripts") or std.ascii.eqlIgnoreCase(n, "txid_snapshot_xip") or std.ascii.eqlIgnoreCase(n, "pg_snapshot_xip");
}
pub fn isCastFuncName(n: []const u8) bool {
    const names = [_][]const u8{ "int2", "int4", "int8", "smallint", "integer", "bigint", "int", "float4", "float8", "real", "double", "numeric", "decimal", "text", "varchar", "bpchar", "char", "name", "boolean", "bool", "date", "time", "timetz", "timestamp", "timestamptz", "uuid", "bytea", "money", "inet", "cidr", "macaddr", "macaddr8", "json", "jsonb", "xml", "bit", "varbit", "interval", "oid" };
    for (names) |x| if (std.ascii.eqlIgnoreCase(x, n)) return true;
    return false;
}
pub fn intTypeBits(type_name: []const u8) u8 {
    var buf: [64]u8 = undefined;
    const n = @min(type_name.len, buf.len);
    const lower = std.ascii.lowerString(buf[0..n], type_name[0..n]);
    if (std.mem.eql(u8, lower, "int2") or std.mem.eql(u8, lower, "smallint")) return 2;
    if (std.mem.eql(u8, lower, "int4") or std.mem.eql(u8, lower, "integer") or std.mem.eql(u8, lower, "int")) return 4;
    if (std.mem.eql(u8, lower, "int8") or std.mem.eql(u8, lower, "bigint")) return 8;
    return 0;
}
pub fn parseTypedInt(text: []const u8, bits: u8) union(enum) { value: i64, invalid, out_of_range } {
    var s = std.mem.trim(u8, text, " \t\r\n");
    var neg = false;
    if (s.len > 0 and (s[0] == '+' or s[0] == '-')) {
        neg = s[0] == '-';
        s = s[1..];
    }
    if (s.len == 0) return .invalid;
    var base: u8 = 10;
    var had_prefix = false;
    if (s.len >= 2 and s[0] == '0') {
        if (s[1] == 'b' or s[1] == 'B') {
            base = 2;
            s = s[2..];
            had_prefix = true;
        } else if (s[1] == 'o' or s[1] == 'O') {
            base = 8;
            s = s[2..];
            had_prefix = true;
        } else if (s[1] == 'x' or s[1] == 'X') {
            base = 16;
            s = s[2..];
            had_prefix = true;
        }
    }
    if (s.len == 0) return .invalid;
    var v: i128 = 0;
    var prev_us = false;
    for (s, 0..) |c, i| {
        if (c == '_') {
            if (i + 1 == s.len or prev_us) return .invalid;
            if (i == 0 and (!had_prefix or s.len < 2 or s[1] == '_')) return .invalid;
            prev_us = true;
            continue;
        }
        const d: u8 = if (c >= '0' and c <= '9') c - '0' else if (c >= 'a' and c <= 'f') c - 'a' + 10 else if (c >= 'A' and c <= 'F') c - 'A' + 10 else return .invalid;
        if (d >= base) return .invalid;
        v = v * base + d;
        if (v > 0x1_0000_0000_0000_0000) return .out_of_range;
        prev_us = false;
    }
    if (neg) v = -v;
    const lo: i128 = if (bits == 2) -32768 else if (bits == 4) -2147483648 else -9223372036854775808;
    const hi: i128 = if (bits == 2) 32767 else if (bits == 4) 2147483647 else 9223372036854775807;
    if (v < lo or v > hi) return .out_of_range;
    return .{ .value = @intCast(v) };
}
pub fn arrayElement(text: []const u8, one_based: i64) ?[]const u8 {
    if (one_based < 1) return null;
    const s = text;
    if (s.len < 2 or s[0] != '{') return null;
    var idx: i64 = 0;
    var i: usize = 1;
    while (i < s.len) {
        while (i < s.len and std.ascii.isWhitespace(s[i])) i += 1;
        if (i >= s.len or s[i] == '}') return null;
        idx += 1;
        var out = std.ArrayList(u8).empty;
        defer out.deinit(std.heap.page_allocator);
        if (s[i] == '"') {
            i += 1;
            while (i < s.len) {
                if (s[i] == '"') {
                    if (i + 1 < s.len and s[i + 1] == '"') {
                        out.append(std.heap.page_allocator, '"') catch return null;
                        i += 2;
                        continue;
                    }
                    i += 1;
                    break;
                }
                out.append(std.heap.page_allocator, s[i]) catch return null;
                i += 1;
            }
        } else {
            while (i < s.len and s[i] != ',' and s[i] != '}') : (i += 1) out.append(std.heap.page_allocator, s[i]) catch return null;
        }
        if (idx == one_based) return out.toOwnedSlice(std.heap.page_allocator) catch null;
        while (i < s.len and s[i] != ',' and s[i] != '}') i += 1;
        if (i < s.len and s[i] == ',') i += 1;
    }
    return null;
}
pub fn castNameArray(alloc: std.mem.Allocator, input: []const u8) ![]const u8 {
    if (input.len < 2 or input[0] != '{') return alloc.dupe(u8, input);
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    try out.append(alloc, '{');
    var i: usize = 1;
    var first = true;
    while (i < input.len) {
        while (i < input.len and std.ascii.isWhitespace(input[i])) i += 1;
        if (i >= input.len or input[i] == '}') break;
        if (!first) try out.append(alloc, ',');
        first = false;
        var elem = std.ArrayList(u8).empty;
        defer elem.deinit(alloc);
        var quoted = false;
        if (input[i] == '"') {
            quoted = true;
            i += 1;
            while (i < input.len) {
                if (input[i] == '"') {
                    if (i + 1 < input.len and input[i + 1] == '"') {
                        try elem.append(alloc, '"');
                        i += 2;
                        continue;
                    }
                    i += 1;
                    break;
                }
                try elem.append(alloc, input[i]);
                i += 1;
            }
        } else {
            while (i < input.len and input[i] != ',' and input[i] != '}') : (i += 1) try elem.append(alloc, input[i]);
        }
        const cut = @min(elem.items.len, 63);
        if (quoted) {
            try out.append(alloc, '"');
            for (elem.items[0..cut]) |c| {
                if (c == '"') try out.append(alloc, '"');
                try out.append(alloc, c);
            }
            try out.append(alloc, '"');
        } else {
            try out.appendSlice(alloc, elem.items[0..cut]);
        }
        while (i < input.len and input[i] != ',' and input[i] != '}') i += 1;
        if (i < input.len and input[i] == ',') i += 1;
    }
    try out.append(alloc, '}');
    return out.toOwnedSlice(alloc);
}
pub fn identSafe(seg: []const u8) bool {
    if (seg.len == 0) return false;
    if (seg[0] >= '0' and seg[0] <= '9') return false;
    for (seg) |c| {
        if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '_')) return false;
    }
    return true;
}
pub fn parseIdent(alloc: std.mem.Allocator, input: []const u8, strict: bool) EngineError![]const u8 {
    var text = std.mem.trim(u8, input, " \t\r\n");
    if (!strict and std.mem.endsWith(u8, text, "[]")) text = std.mem.trimEnd(u8, text[0 .. text.len - 2], " \t\r\n");
    var segs = std.ArrayList([]const u8).empty;
    defer segs.deinit(alloc);
    var quoted_flags = std.ArrayList(bool).empty;
    defer quoted_flags.deinit(alloc);
    var i: usize = 0;
    while (true) {
        while (i < text.len and (text[i] == ' ' or text[i] == '\t' or text[i] == '\r' or text[i] == '\n')) i += 1;
        if (i >= text.len) {
            if (segs.items.len > 0) {
                setDiag("string is not a valid identifier: \"{s}\"\nDETAIL:  No valid identifier after \".\".", .{input});
                return error.InvalidIdentifier;
            }
            setDiag("string is not a valid identifier: \"{s}\"", .{input});
            return error.InvalidIdentifier;
        }
        if (text[i] == '.') {
            setDiag("string is not a valid identifier: \"{s}\"\nDETAIL:  No valid identifier before \".\".", .{input});
            return error.InvalidIdentifier;
        }
        if (text[i] == '"') {
            i += 1;
            var seg = std.ArrayList(u8).empty;
            while (i < text.len) {
                if (text[i] == '"') {
                    if (i + 1 < text.len and text[i + 1] == '"') {
                        try seg.append(alloc, '"');
                        i += 2;
                        continue;
                    }
                    i += 1;
                    break;
                }
                try seg.append(alloc, text[i]);
                i += 1;
            }
            if (seg.items.len == 0) return error.InvalidIdentifier;
            try segs.append(alloc, try seg.toOwnedSlice(alloc));
            try quoted_flags.append(alloc, true);
        } else {
            const start = i;
            while (i < text.len and !(text[i] == '.' or text[i] == ' ' or text[i] == '\t' or text[i] == '\r' or text[i] == '\n')) i += 1;
            const raw = text[start..i];
            if (raw.len == 0) return error.InvalidIdentifier;
            var valid = std.ascii.isAlphabetic(raw[0]) or raw[0] == '_';
            for (raw[1..]) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '$')) {
                valid = false;
            };
            if (!valid) {
                if (segs.items.len > 0 and raw.len > 0 and raw[0] >= '0' and raw[0] <= '9') {
                    setDiag("string is not a valid identifier: \"{s}\"\nDETAIL:  No valid identifier after \".\".", .{input});
                } else {
                    setDiag("string is not a valid identifier: \"{s}\"", .{input});
                }
                return error.InvalidIdentifier;
            }
            try segs.append(alloc, try alloc.dupe(u8, raw));
            try quoted_flags.append(alloc, false);
        }
        while (i < text.len and (text[i] == ' ' or text[i] == '\t' or text[i] == '\r' or text[i] == '\n')) i += 1;
        if (i < text.len and text[i] == '.') {
            i += 1;
            if (i >= text.len) {
                setDiag("string is not a valid identifier: \"{s}\"\nDETAIL:  No valid identifier after \".\".", .{input});
                return error.InvalidIdentifier;
            }
            continue;
        }
        if (i < text.len) {
            setDiag("string is not a valid identifier: \"{s}\"", .{input});
            return error.InvalidIdentifier;
        }
        break;
    }
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    try out.append(alloc, '{');
    for (segs.items, 0..) |seg0, k| {
        if (k > 0) try out.append(alloc, ',');
        var seg = seg0;
        if (!quoted_flags.items[k]) {
            var lbuf: [512]u8 = undefined;
            if (seg.len <= lbuf.len) seg = std.ascii.lowerString(lbuf[0..seg.len], seg) else seg = try alloc.dupe(u8, seg);
        }
        if (quoted_flags.items[k] or !identSafe(seg)) {
            try out.append(alloc, '"');
            for (seg) |c| {
                if (c == '"') try out.append(alloc, '"');
                try out.append(alloc, c);
            }
            try out.append(alloc, '"');
        } else {
            try out.appendSlice(alloc, seg);
        }
    }
    try out.append(alloc, '}');
    return out.toOwnedSlice(alloc);
}
pub fn findFloatOverflow(text: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (std.ascii.isDigit(c) or c == '-' or c == '+' or c == '.') {
            const start = i;
            while (i < text.len and !(std.ascii.isWhitespace(text[i]) or text[i] == ',' or text[i] == ')' or text[i] == '(' or text[i] == ']')) i += 1;
            const tok = text[start..i];
            if (std.mem.indexOf(u8, tok, "e") != null or std.mem.indexOf(u8, tok, "E") != null) {
                const v = std.fmt.parseFloat(f64, tok) catch continue;
                if (std.math.isInf(v)) return tok;
            }
            continue;
        }
        i += 1;
    }
    return null;
}
pub fn parseTidText(text: []const u8) ?TidVal {
    const s = std.mem.trim(u8, text, " \t\r\n");
    if (s.len < 5 or s[0] != '(' or s[s.len - 1] != ')') return null;
    const inner = s[1 .. s.len - 1];
    const c = std.mem.indexOfScalar(u8, inner, ',') orelse return null;
    const bs = std.mem.trim(u8, inner[0..c], " ");
    const os = std.mem.trim(u8, inner[c + 1 ..], " ");
    if (bs.len == 0 or os.len == 0) return null;
    var block: u32 = 0;
    if (std.mem.eql(u8, bs, "-1")) block = 0xFFFF_FFFF else {
        block = std.fmt.parseInt(u32, bs, 10) catch return null;
    }
    const off = std.fmt.parseInt(u16, os, 10) catch return null;
    return .{ .block = block, .off = off };
}
pub fn formatTid(alloc: std.mem.Allocator, t: TidVal) ![]const u8 {
    return std.fmt.allocPrint(alloc, "({d},{d})", .{ t.block, t.off });
}
pub fn exprUsesCtid(e: *sql.Expr) bool {
    return switch (e.*) {
        .column => |n| std.ascii.eqlIgnoreCase(n, "ctid") or std.mem.endsWith(u8, n, ".ctid"),
        .column_idx => |c| std.ascii.eqlIgnoreCase(c.name, "ctid") or std.mem.endsWith(u8, c.name, ".ctid"),
        .binary => |b| exprUsesCtid(b.lhs) or exprUsesCtid(b.rhs),
        .negate => |x| exprUsesCtid(x),
        .not => |x| exprUsesCtid(x),
        .is_null => |x| exprUsesCtid(x.operand),
        .cast => |c| exprUsesCtid(c.operand),
        .call => |c| blk: {
            for (c.args) |a| if (exprUsesCtid(a)) break :blk true;
            break :blk false;
        },
        .between => |x| exprUsesCtid(x.operand) or exprUsesCtid(x.low) or exprUsesCtid(x.high),
        else => false,
    };
}
pub fn selectUsesCmin(sel: *sql.Select) bool {
    for (sel.items) |it| {
        const nm: ?[]const u8 = switch (it.expr.*) {
            .column => |n| n,
            .column_idx => |c| c.name,
            else => null,
        };
        if (nm) |n| if (std.ascii.eqlIgnoreCase(n, "cmin") or std.mem.endsWith(u8, n, ".cmin")) return true;
    }
    return false;
}
pub fn selectUsesCtid(sel: *sql.Select) bool {
    for (sel.items) |it| if (exprUsesCtid(it.expr)) return true;
    if (sel.where) |w| if (exprUsesCtid(w)) return true;
    for (sel.order_by) |o| if (exprUsesCtid(o.expr)) return true;
    return false;
}
pub fn exprUsesSys(e: *sql.Expr, name: []const u8) bool {
    return switch (e.*) {
        .column => |n| std.ascii.eqlIgnoreCase(n, name) or std.mem.endsWith(u8, n, name),
        .column_idx => |c| std.ascii.eqlIgnoreCase(c.name, name) or std.mem.endsWith(u8, c.name, name),
        .binary => |b| exprUsesSys(b.lhs, name) or exprUsesSys(b.rhs, name),
        .negate => |x| exprUsesSys(x, name),
        .not => |x| exprUsesSys(x, name),
        .is_null => |x| exprUsesSys(x.operand, name),
        .cast => |c| exprUsesSys(c.operand, name),
        .call => |c| blk: {
            for (c.args) |a| if (exprUsesSys(a, name)) break :blk true;
            break :blk false;
        },
        .between => |x| exprUsesSys(x.operand, name) or exprUsesSys(x.low, name) or exprUsesSys(x.high, name),
        else => false,
    };
}
pub fn selectUsesTableoid(sel: *sql.Select) bool {
    for (sel.items) |it| if (exprUsesSys(it.expr, "tableoid")) return true;
    if (sel.where) |w| if (exprUsesSys(w, "tableoid")) return true;
    for (sel.order_by) |o| if (exprUsesSys(o.expr, "tableoid")) return true;
    return false;
}
pub fn exprIsTimetz(e: *sql.Expr, cols: []Column) bool {
    return switch (e.*) {
        .cast => |c| isTimetzTypeName(c.type_name),
        .column => |n| blk: {
            const i = findColSlice(cols, n) orelse break :blk false;
            break :blk cols[i].is_timetz;
        },
        .column_idx => |c| c.idx < cols.len and cols[c.idx].is_timetz,
        else => false,
    };
}
pub fn isOidTypeName(type_name: []const u8) bool {
    var buf: [64]u8 = undefined;
    const n = @min(type_name.len, buf.len);
    const lower = std.ascii.lowerString(buf[0..n], type_name[0..n]);
    return std.mem.startsWith(u8, lower, "oid") and !std.mem.startsWith(u8, lower, "oidvector");
}
pub const OidParse = union(enum) { value: i64, invalid, out_of_range };
pub fn parseOidText(text: []const u8) OidParse {
    const s = std.mem.trim(u8, text, " \t\r\n");
    if (s.len == 0) return .invalid;
    var i: usize = 0;
    if (s[0] == '+' or s[0] == '-') i = 1;
    if (i >= s.len) return .invalid;
    for (s[i..]) |c| if (!std.ascii.isDigit(c)) return .invalid;
    const x = std.fmt.parseInt(i64, s, 10) catch return .out_of_range;
    if (x > 4294967295 or x < -2147483648) return .out_of_range;
    if (x < 0) {
        const u: u32 = @truncate(@as(u64, @bitCast(x)));
        return .{ .value = @as(i64, u) };
    }
    return .{ .value = x };
}
pub fn isCharTypeName(type_name: []const u8) bool {
    var buf: [64]u8 = undefined;
    const n = @min(type_name.len, buf.len);
    const lower = std.ascii.lowerString(buf[0..n], type_name[0..n]);
    if (std.mem.startsWith(u8, lower, "character varying") or std.mem.startsWith(u8, lower, "varchar")) return false;
    return (std.mem.startsWith(u8, lower, "char") or std.mem.startsWith(u8, lower, "bpchar")) and !std.mem.startsWith(u8, lower, "\"char\"");
}
pub fn typeCharLen(type_name: []const u8) ?usize {
    var buf: [64]u8 = undefined;
    const n = @min(type_name.len, buf.len);
    const lower = std.ascii.lowerString(buf[0..n], type_name[0..n]);
    if (std.mem.startsWith(u8, lower, "character varying") or std.mem.startsWith(u8, lower, "varchar")) {
        const vo = std.mem.indexOfScalar(u8, lower, '(') orelse return 0;
        const vc = std.mem.indexOfScalarPos(u8, lower, vo, ')') orelse return null;
        return std.fmt.parseInt(usize, std.mem.trim(u8, lower[vo + 1 .. vc], " "), 10) catch null;
    }
    if (!(std.mem.startsWith(u8, lower, "char") or std.mem.startsWith(u8, lower, "bpchar"))) return null;
    const open = std.mem.indexOfScalar(u8, lower, '(') orelse return if (std.mem.startsWith(u8, lower, "char")) 1 else 0;
    const close = std.mem.indexOfScalarPos(u8, lower, open, ')') orelse return null;
    const digits = std.mem.trim(u8, lower[open + 1 .. close], " ");
    return std.fmt.parseInt(usize, digits, 10) catch null;
}
pub fn tryDup(alloc: std.mem.Allocator, s: []const u8) []const u8 {
    return alloc.dupe(u8, s) catch s;
}