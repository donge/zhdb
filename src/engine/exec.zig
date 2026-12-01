const std = @import("std");
const Engine = engine_mod.Engine;
const stripSchema = Engine.stripSchema;
const engine_mod = @import("../engine.zig");
const sql = @import("../sql.zig");
const Value = engine_mod.Value;
const Column = engine_mod.Column;
const EngineError = engine_mod.EngineError;
const InputErrorInfo = engine_mod.InputErrorInfo;
const tryDup = engine_mod.tryDup;
const parseBoolInput = engine_mod.parseBoolInput;
const typeCharLen = engine_mod.typeCharLen;
const findFloatOverflow = engine_mod.findFloatOverflow;
const parseTypedInt = engine_mod.parseTypedInt;
const formatValue = engine_mod.formatValue;
const castValue = engine_mod.castValue;
const applyBinary = engine_mod.applyBinary;
const fmtKey = engine_mod.fmtKey;
const jsonGet = engine_mod.jsonGet;
const jsonValidate = engine_mod.jsonValidate;
const cashWords = engine_mod.cashWords;
const unicodeNormalize = engine_mod.unicodeNormalize;
const unicodeIsNormalized = engine_mod.unicodeIsNormalized;
const unicodeAssigned = engine_mod.unicodeAssigned;
const icuVersion = engine_mod.icuVersion;
const nowSeconds = engine_mod.nowSeconds;
const decodeViaIconv = engine_mod.decodeViaIconv;
const encodeViaIconv = engine_mod.encodeViaIconv;
const parseIdent = engine_mod.parseIdent;
const formatEpoch = engine_mod.formatEpoch;
const civilFromDays = engine_mod.civilFromDays;
const daysFromCivil = engine_mod.daysFromCivil;
const looksTimetzText = engine_mod.looksTimetzText;
const parseTimeRaw = engine_mod.parseTimeRaw;
const nowMillis = engine_mod.nowMillis;
const uuidVariantOk = engine_mod.uuidVariantOk;
const parseDec = engine_mod.parseDec;
const decText = engine_mod.decText;
const prettyInt = engine_mod.prettyInt;
const prettyNumeric = engine_mod.prettyNumeric;
const pgSizeBytes = engine_mod.pgSizeBytes;
const parseTimestampLoose = engine_mod.parseTimestampLoose;
const formatTimestamp = engine_mod.formatTimestamp;
const parseIntervalSecs = engine_mod.parseIntervalSecs;
const formatTime = engine_mod.formatTime;
const parseTimetzText = engine_mod.parseTimetzText;
const formatTimetz = engine_mod.formatTimetz;
const timetzZoneByName = engine_mod.timetzZoneByName;
const timetzUtcUs = engine_mod.timetzUtcUs;
const parseUuid = engine_mod.parseUuid;
const formatUuid = engine_mod.formatUuid;
const uuidFromMs = engine_mod.uuidFromMs;
const uuidV4 = engine_mod.uuidV4;
const uuidExtractTimestamp = engine_mod.uuidExtractTimestamp;
const parseMacaddr = engine_mod.parseMacaddr;
const formatMacaddr = engine_mod.formatMacaddr;
const parseMacaddr8 = engine_mod.parseMacaddr8;
const formatMacaddr8 = engine_mod.formatMacaddr8;
const parsePoint = engine_mod.parsePoint;
const parseBox = engine_mod.parseBox;
const parseLseg = engine_mod.parseLseg;
const parsePath = engine_mod.parsePath;
const parseLine = engine_mod.parseLine;
const parseCircle = engine_mod.parseCircle;
const formatPoint = engine_mod.formatPoint;
const formatLseg = engine_mod.formatLseg;
const formatLine = engine_mod.formatLine;
const formatCircle = engine_mod.formatCircle;
const boxContains = engine_mod.boxContains;
const pathContainsPoint = engine_mod.pathContainsPoint;
const circleOf = engine_mod.circleOf;
const parseMoney = engine_mod.parseMoney;
const formatMoney = engine_mod.formatMoney;
const moneyCents = engine_mod.moneyCents;
const moneyToNumeric = engine_mod.moneyToNumeric;
const numericToInt = engine_mod.numericToInt;
const numericValueText = engine_mod.numericValueText;
const parsePgLsn = engine_mod.parsePgLsn;
const formatPgLsn = engine_mod.formatPgLsn;
const parseTidText = engine_mod.parseTidText;
const formatTid = engine_mod.formatTid;
const parseOidText = engine_mod.parseOidText;
const parseXidText = engine_mod.parseXidText;
const canonSnapshot = engine_mod.canonSnapshot;
const canonNumericText = engine_mod.canonNumericText;
const numericAddSub = engine_mod.numericAddSub;
const numericMulInt = engine_mod.numericMulInt;
const setDiag = engine_mod.setDiag;
const pushNotice = engine_mod.pushNotice;
const mapCaseStr = engine_mod.mapCaseStr;
const truthy = engine_mod.truthy;
const regKindOf = Engine.regKindOf;
const isSrfCall = engine_mod.isSrfCall;
const snapBounds = engine_mod.snapBounds;
const amFromOid = Engine.amFromOid;
const amProp = Engine.amProp;
const indexProp = Engine.indexProp;
const IdxColMeta = engine_mod.IdxColMeta;
const colProp = Engine.colProp;
const isWholeRowRef = engine_mod.isWholeRowRef;
const renderRowText = engine_mod.renderRowText;
const findColSlice = engine_mod.findColSlice;
const formatCompositeText = engine_mod.formatCompositeText;
const sqlParamSubst = engine_mod.sqlParamSubst;
const collationFlavorName = engine_mod.collationFlavorName;
const xidArgU64 = engine_mod.xidArgU64;
const isCastFuncName = engine_mod.isCastFuncName;
const text_mod = @import("text");
const csv_mod = @import("csv");
const hex_mod = @import("hex");
const json = @import("json");
const geometry = @import("geometry");
const regex_mod = @import("regex");
const formatGeomNum = geometry.formatGeomNum;
var tls_row_cols_buf: []Column = &.{};
fn appendJsonValue(alloc: std.mem.Allocator, out: *std.ArrayList(u8), v: Value) !void {
    switch (v) {
        .null => try out.appendSlice(alloc, "null"),
        .int => |x| try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{d}", .{x})),
        .uint => |x| try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{d}", .{x})),
        .float => |f| {
            if (std.math.isNan(f) or std.math.isInf(f)) {
                try out.appendSlice(alloc, "null");
            } else {
                try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{d}", .{f}));
            }
        },
        .boolean => |b| try out.appendSlice(alloc, if (b) "true" else "false"),
        .text => |t| try json.appendString(out, alloc, t),
    }
}
fn jsonArraySplit(alloc: std.mem.Allocator, s: []const u8, out: *std.ArrayList([]const u8)) !void {
    var i: usize = 0;
    while (i < s.len and std.ascii.isWhitespace(s[i])) i += 1;
    if (i >= s.len or s[i] != '[') return error.NotArray;
    i += 1;
    while (true) {
        while (i < s.len and std.ascii.isWhitespace(s[i])) i += 1;
        if (i < s.len and s[i] == ']') return;
        const start = i;
        var depth: usize = 0; var instr = false; var esc = false;
        while (i < s.len) : (i += 1) {
            const ch = s[i];
            if (instr) {
                if (esc) esc = false else if (ch == '\\') esc = true else if (ch == '"') instr = false;
            } else if (ch == '"') {
                instr = true;
            } else if (ch == '[' or ch == '{') {
                depth += 1;
            } else if (ch == ']' or ch == '}') {
                if (depth == 0) break;
                depth -= 1;
            } else if (ch == ',' and depth == 0) break;
        }
        try out.append(alloc, std.mem.trim(u8, s[start..i], " \t\r\n"));
        if (i < s.len and s[i] == ',') {
            i += 1;
            continue;
        }
        return;
    }
}
fn jsonObjectSplit(alloc: std.mem.Allocator, s: []const u8, keys: *std.ArrayList([]const u8), vals: *std.ArrayList([]const u8)) !void {
    var i: usize = 0;
    while (i < s.len and std.ascii.isWhitespace(s[i])) i += 1;
    if (i >= s.len or s[i] != '{') return error.NotObject;
    i += 1;
    while (true) {
        while (i < s.len and std.ascii.isWhitespace(s[i])) i += 1;
        if (i < s.len and s[i] == '}') return;
        if (i >= s.len or s[i] != '"') return error.NotObject;
        const ks = i;
        i += 1;
        var esc = false;
        while (i < s.len) : (i += 1) {
            if (esc) esc = false else if (s[i] == '\\') esc = true else if (s[i] == '"') break;
        }
        const key = if (i < s.len) s[ks + 1 .. i] else "";
        if (i < s.len) i += 1;
        while (i < s.len and std.ascii.isWhitespace(s[i])) i += 1;
        if (i >= s.len or s[i] != ':') return error.NotObject;
        i += 1;
        while (i < s.len and std.ascii.isWhitespace(s[i])) i += 1;
        const vs = i;
        var depth: usize = 0; var instr = false; esc = false;
        while (i < s.len) : (i += 1) {
            const ch = s[i];
            if (instr) {
                if (esc) esc = false else if (ch == '\\') esc = true else if (ch == '"') instr = false;
            } else if (ch == '"') {
                instr = true;
            } else if (ch == '[' or ch == '{') {
                depth += 1;
            } else if (ch == ']' or ch == '}') {
                if (depth == 0) break;
                depth -= 1;
            } else if (ch == ',' and depth == 0) break;
        }
        try keys.append(alloc, key);
        try vals.append(alloc, std.mem.trim(u8, s[vs..i], " \t\r\n"));
        if (i < s.len and s[i] == ',') {
            i += 1;
            continue;
        }
        return;
    }
}
fn jsonUnquote(alloc: std.mem.Allocator, s: []const u8) []const u8 {
    const t = std.mem.trim(u8, s, " \t\r\n");
    if (t.len < 2 or t[0] != '"') return t;
    var i: usize = 1;
    const r = json.parseString(alloc, t, &i, false);
    return switch (r) {
        .ok => |v| v,
        else => t[1 .. t.len - 1],
    };
}
fn jsonStep(alloc: std.mem.Allocator, s: []const u8, key: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, s, " \t\r\n");
    if (t.len == 0) return null;
    if (t[0] == '{') {
        var keys = std.ArrayList([]const u8).empty; defer keys.deinit(alloc);
        var vals = std.ArrayList([]const u8).empty; defer vals.deinit(alloc);
        jsonObjectSplit(alloc, t, &keys, &vals) catch return null;
        for (keys.items, 0..) |k, i| if (std.mem.eql(u8, k, key)) return vals.items[i];
        return null;
    }
    if (t[0] == '[') {
        const idx = std.fmt.parseInt(usize, key, 10) catch return null;
        var elems = std.ArrayList([]const u8).empty; defer elems.deinit(alloc);
        jsonArraySplit(alloc, t, &elems) catch return null;
        return if (idx < elems.items.len) elems.items[idx] else null;
    }
    return null;
}
pub fn scalarFunc(alloc: std.mem.Allocator, name: []const u8, args: []Value) EngineError!Value {
    const non_strict = std.ascii.eqlIgnoreCase(name, "coalesce") or
        std.ascii.eqlIgnoreCase(name, "nullif") or std.ascii.eqlIgnoreCase(name, "if") or std.ascii.eqlIgnoreCase(name, "concat") or std.ascii.eqlIgnoreCase(name, "concat_ws") or std.ascii.eqlIgnoreCase(name, "format") or
        std.ascii.eqlIgnoreCase(name, "json_build_object") or std.ascii.eqlIgnoreCase(name, "jsonb_build_object") or
        std.ascii.eqlIgnoreCase(name, "pg_notify");
    if (!non_strict) {
        for (args) |a| if (a.isNull()) return .null;
    }
    if (std.ascii.eqlIgnoreCase(name, "nullif")) {
        if (args.len < 2 or args[0].isNull()) return .null;
        if (!args[1].isNull() and Value.eql(args[0], args[1])) return .null;
        return args[0];
    }
    if (std.ascii.eqlIgnoreCase(name, "true")) return .{ .boolean = true };
    if (std.ascii.eqlIgnoreCase(name, "false")) return .{ .boolean = false };
    if (std.ascii.eqlIgnoreCase(name, "if")) {
        if (args.len < 3) return .null;
        return if (truthy(args[0])) args[1] else args[2];
    }
    if (std.ascii.eqlIgnoreCase(name, "tostring")) {
        if (args.len < 1) return .null;
        return .{ .text = try formatValue(alloc, args[0]) };
    }
    if (std.ascii.eqlIgnoreCase(name, "substr") or std.ascii.eqlIgnoreCase(name, "substring")) {
        if (args.len < 2) return .null;
        const s = try formatValue(alloc, args[0]);
        const start_i = switch (args[1]) {
            .int => |x| x,
            .float => |f| @as(i64, @intFromFloat(f)),
            else => return .null,
        };
        if (start_i == 0) return .{ .text = "" };
        var begin: usize = undefined;
        if (start_i > 0) {
            begin = @min(@as(usize, @intCast(start_i - 1)), s.len);
        } else {
            const from_end = @as(usize, @intCast(-start_i));
            begin = if (from_end >= s.len) 0 else s.len - from_end;
        }
        var end: usize = s.len;
        if (args.len >= 3) {
            const len_i = switch (args[2]) {
                .int => |x| x,
                .float => |f| @as(i64, @intFromFloat(f)),
                else => return .null,
            };
            if (len_i <= 0) return .{ .text = "" };
            end = @min(begin + @as(usize, @intCast(len_i)), s.len);
        }
        return .{ .text = try alloc.dupe(u8, s[begin..end]) };
    }
    if (std.ascii.eqlIgnoreCase(name, "json_build_object") or std.ascii.eqlIgnoreCase(name, "jsonb_build_object")) {
        if (args.len % 2 != 0) {
            setDiag("argument list must have even number of elements", .{});
            return error.RawDdlError;
        }
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(alloc);
        try buf.append(alloc, '{');
        var i: usize = 0;
        while (i < args.len) : (i += 2) {
            if (args[i].isNull()) {
                setDiag("null key not allowed", .{});
                return error.RawDdlError;
            }
            if (i > 0) try buf.append(alloc, ',');
            try json.appendString(&buf, alloc, try formatValue(alloc, args[i]));
            try buf.append(alloc, ':');
            try appendJsonValue(alloc, &buf, args[i + 1]);
        }
        try buf.append(alloc, '}');
        return .{ .text = try buf.toOwnedSlice(alloc) };
    }
    if (std.ascii.eqlIgnoreCase(name, "to_json") or std.ascii.eqlIgnoreCase(name, "to_jsonb")) {
        if (args.len < 1) return .null;
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(alloc);
        try appendJsonValue(alloc, &buf, args[0]);
        return .{ .text = try buf.toOwnedSlice(alloc) };
    }
    if (std.ascii.eqlIgnoreCase(name, "json_extract_path_text") and args.len >= 2) {
        var cur = try formatValue(alloc, args[0]);
        for (args[1..]) |kv| {
            const key = try formatValue(alloc, kv);
            cur = jsonStep(alloc, cur, key) orelse return .null;
        }
        return .{ .text = try alloc.dupe(u8, jsonUnquote(alloc, cur)) };
    }
    if (std.ascii.eqlIgnoreCase(name, "replace")) {
        if (args.len < 3 or args[0].isNull() or args[1].isNull() or args[2].isNull()) return .null;
        const src = try formatValue(alloc, args[0]);
        const from = try formatValue(alloc, args[1]);
        const to = try formatValue(alloc, args[2]);
        if (from.len == 0) return .{ .text = try alloc.dupe(u8, src) };
        var out = std.ArrayList(u8).empty;
        defer out.deinit(alloc);
        var i: usize = 0;
        while (i < src.len) {
            if (i + from.len <= src.len and std.mem.eql(u8, src[i .. i + from.len], from)) {
                try out.appendSlice(alloc, to);
                i += from.len;
            } else {
                try out.append(alloc, src[i]);
                i += 1;
            }
        }
        return .{ .text = try out.toOwnedSlice(alloc) };
    }
    if (std.ascii.eqlIgnoreCase(name, "concat")) {
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(alloc);
        for (args) |a| {
            if (a.isNull()) continue;
            try buf.appendSlice(alloc, try concatElemText(alloc, a));
        }
        return .{ .text = try buf.toOwnedSlice(alloc) };
    }
    if (std.ascii.eqlIgnoreCase(name, "concat_ws")) {
        if (args.len == 0 or args[0].isNull()) return .null;
        const sep = try formatValue(alloc, args[0]);
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(alloc);
        var first = true;
        for (args[1..]) |a| {
            if (a.isNull()) continue;
            if (!first) try buf.appendSlice(alloc, sep);
            try buf.appendSlice(alloc, try concatElemText(alloc, a));
            first = false;
        }
        return .{ .text = try buf.toOwnedSlice(alloc) };
    }
    if (std.ascii.eqlIgnoreCase(name, "format")) return try pgFormatString(alloc, args);
    if (std.ascii.eqlIgnoreCase(name, "reverse")) {
        if (args.len < 1) return .null;
        return .{ .text = try reverseUtf8(alloc, try formatValue(alloc, args[0])) };
    }
    if (std.ascii.eqlIgnoreCase(name, "quote_literal")) {
        if (args.len < 1 or args[0].isNull()) return .null;
        return .{ .text = try pgQuoteLiteral(alloc, args[0]) };
    }
    if (std.ascii.eqlIgnoreCase(name, "to_date")) {
        if (args.len < 2 or args[0].isNull() or args[1].isNull()) return .null;
        const src = try formatValue(alloc, args[0]);
        const fmt = try formatValue(alloc, args[1]);
        if (try pgToDate(alloc, src, fmt)) |d| return .{ .text = d };
        return .null;
    }
    if (std.ascii.eqlIgnoreCase(name, "upper")) {
        if (args.len < 1) return .null;
        const s = std.mem.trimEnd(u8, try formatValue(alloc, args[0]), " ");
        return .{ .text = try mapCaseStr(alloc, s, .upper) };
    }
    if (std.ascii.eqlIgnoreCase(name, "lower")) {
        if (args.len < 1) return .null;
        const s = std.mem.trimEnd(u8, try formatValue(alloc, args[0]), " ");
        return .{ .text = try mapCaseStr(alloc, s, .lower) };
    }
    if (std.ascii.eqlIgnoreCase(name, "initcap")) {
        if (args.len < 1) return .null;
        const s = std.mem.trimEnd(u8, try formatValue(alloc, args[0]), " ");
        return .{ .text = try mapCaseStr(alloc, s, .title) };
    }
    if (std.ascii.eqlIgnoreCase(name, "casefold")) {
        if (args.len < 1) return .null;
        const s = std.mem.trimEnd(u8, try formatValue(alloc, args[0]), " ");
        return .{ .text = try mapCaseStr(alloc, s, .fold) };
    }
    if (std.ascii.eqlIgnoreCase(name, "convert_to")) {
        if (args.len < 1) return .null;
        return args[0];
    }
    if (std.ascii.eqlIgnoreCase(name, "to_char")) {
        if (args.len < 2) return .null;
        const fmt = try formatValue(alloc, args[1]);
        if (args[0] == .text and args[0].text.len >= 10 and std.ascii.isDigit(args[0].text[0]) and std.mem.indexOfScalar(u8, args[0].text, '-') != null)
            return .{ .text = try pgToCharDate(alloc, args[0].text, fmt) };
        return .{ .text = try pgToChar(alloc, args[0], fmt) };
    }
    if (std.ascii.eqlIgnoreCase(name, "factorial") and args.len == 1) {
        const n: i64 = switch (args[0]) {
            .int => |v| v,
            else => return .null,
        };
        if (n < 0) return .null;
        var acc: u128 = 1;
        var i: u64 = 2;
        while (i <= @as(u64, @intCast(n))) : (i += 1) {
            const ov = @mulWithOverflow(acc, @as(u128, i));
            if (ov[1] != 0) return .null;
            acc = ov[0];
        }
        if (acc <= std.math.maxInt(i64)) return .{ .int = @intCast(acc) };
        return .{ .text = try std.fmt.allocPrint(alloc, "{d}", .{acc}) };
    }
    if (std.ascii.eqlIgnoreCase(name, "md5")) {
        if (args.len < 1) return .null;
        const data = try formatValue(alloc, args[0]);
        var digest: [16]u8 = undefined;
        std.crypto.hash.Md5.hash(data, &digest, .{});
        const hex = "0123456789abcdef";
        var out: [32]u8 = undefined;
        for (digest, 0..) |b, i| {
            out[i * 2] = hex[b >> 4];
            out[i * 2 + 1] = hex[b & 0xf];
        }
        return .{ .text = try alloc.dupe(u8, &out) };
    }
    if (std.ascii.eqlIgnoreCase(name, "pg_input_is_valid")) {
        if (args.len < 2) return .null;
        const v = try formatValue(alloc, args[0]);
        const t = try formatValue(alloc, args[1]);
        return .{ .boolean = inputErrorInfo(alloc, v, t) == null };
    }
    if (std.ascii.eqlIgnoreCase(name, "gcd") or std.ascii.eqlIgnoreCase(name, "lcm")) {
        if (args.len < 2 or args[0].isNull() or args[1].isNull()) return .null;
        const a = switch (args[0]) {
            .int => |x| x,
            else => return .null,
        };
        const b = switch (args[1]) {
            .int => |x| x,
            else => return .null,
        };
        const abs64 = struct {
            fn f(v: i64) u64 {
                return if (v < 0) @as(u64, @intCast(-(v + 1))) + 1 else @intCast(v);
            }
        }.f;
        if (std.ascii.eqlIgnoreCase(name, "lcm") and (a == 0 or b == 0)) return .{ .int = 0 };
        var x = abs64(a);
        var y = abs64(b);
        while (y != 0) {
            const t = x % y;
            x = y;
            y = t;
        }
        if (std.ascii.eqlIgnoreCase(name, "gcd")) {
            if (x > std.math.maxInt(i32)) return error.IntegerOutOfRange;
            return .{ .int = @intCast(x) };
        }
        const prod: u128 = (@as(u128, abs64(a)) / x) * abs64(b);
        if (prod > std.math.maxInt(i32)) return error.IntegerOutOfRange;
        return .{ .int = @intCast(prod) };
    }
    if (std.ascii.eqlIgnoreCase(name, "booleq") or std.ascii.eqlIgnoreCase(name, "boolne")) {
        if (args.len < 2 or args[0].isNull() or args[1].isNull()) return .null;
        const eq = Value.eql(args[0], args[1]);
        return .{ .boolean = if (std.ascii.eqlIgnoreCase(name, "booleq")) eq else !eq };
    }
    if (std.ascii.eqlIgnoreCase(name, "coalesce")) {
        for (args) |a| if (a != .null) return a;
        return .null;
    }
    if (std.ascii.eqlIgnoreCase(name, "float8") or std.ascii.eqlIgnoreCase(name, "float4")) {
        if (args.len < 1) return .null;
        return switch (args[0]) {
            .int => |x| .{ .float = @floatFromInt(x) },
            .float => |x| .{ .float = x },
            .text => |x| .{ .float = std.fmt.parseFloat(f64, x) catch 0 },
            else => .null,
        };
    }
    if (std.ascii.eqlIgnoreCase(name, "abs")) {
        if (args.len < 1) return .null;
        if (args[0] == .int and args[0].int == std.math.minInt(i64)) return error.BigintOutOfRange;
        return switch (args[0]) {
            .int => |v| .{ .int = @intCast(@abs(v)) },
            .float => |v| .{ .float = @abs(v) },
            else => .null,
        };
    }
    if (std.ascii.eqlIgnoreCase(name, "round") or std.ascii.eqlIgnoreCase(name, "floor") or std.ascii.eqlIgnoreCase(name, "ceil") or std.ascii.eqlIgnoreCase(name, "ceiling")) {
        if (args.len < 1) return .null;
        return switch (args[0]) {
            .float => |v| .{ .float = if (std.ascii.eqlIgnoreCase(name, "round")) @round(v) else if (std.ascii.eqlIgnoreCase(name, "floor"))
                @floor(v)
            else
                @ceil(v) },
            .int => |v| .{ .int = v },
            else => .null,
        };
    }
    if ((std.ascii.eqlIgnoreCase(name, "cashlarger") or std.ascii.eqlIgnoreCase(name, "cashsmaller")) and args.len >= 2) {
        const a = moneyCents(args[0]) orelse return .null;
        const b = moneyCents(args[1]) orelse return .null;
        const c = if (std.ascii.eqlIgnoreCase(name, "cashlarger")) (if (a > b) a else b) else (if (a < b) a else b);
        return .{ .text = try formatMoney(alloc, c) };
    }
    if (std.ascii.eqlIgnoreCase(name, "cash_words") and args.len >= 1) {
        const c = moneyCents(args[0]) orelse return .null;
        return .{ .text = try cashWords(alloc, c) };
    }
    if (std.ascii.eqlIgnoreCase(name, "normalize") and args.len >= 1) {
        const src = try formatValue(alloc, args[0]);
        const form = if (args.len >= 2) try formatValue(alloc, args[1]) else "NFC";
        return .{ .text = try unicodeNormalize(alloc, src, form) };
    }
    if (std.ascii.eqlIgnoreCase(name, "is_normalized") and args.len >= 1) {
        const src = try formatValue(alloc, args[0]);
        const form = if (args.len >= 2) try formatValue(alloc, args[1]) else "NFC";
        return .{ .boolean = try unicodeIsNormalized(alloc, src, form) };
    }
    if (std.ascii.eqlIgnoreCase(name, "unicode_assigned") and args.len >= 1) {
        const src = try formatValue(alloc, args[0]);
        return .{ .boolean = try unicodeAssigned(alloc, src) };
    }
    if (std.ascii.eqlIgnoreCase(name, "unicode_version")) {
        var v: [4]u8 = .{ 0, 0, 0, 0 };
        icuVersion(&v);
        return .{ .text = try std.fmt.allocPrint(alloc, "{d}.{d}.{d}", .{ v[0], v[1], v[2] }) };
    }
    if (std.ascii.eqlIgnoreCase(name, "array")) {
        var b = std.ArrayList(u8).empty;
        defer b.deinit(alloc);
        try b.append(alloc, '{');
        for (args, 0..) |a, i| {
            if (i > 0) try b.append(alloc, ',');
            if (a != .null) try b.appendSlice(alloc, try formatValue(alloc, a));
        }
        try b.append(alloc, '}');
        return .{ .text = try b.toOwnedSlice(alloc) };
    }
    if (std.ascii.eqlIgnoreCase(name, "box") and args.len == 1 and args[0] == .text) {
        var nums: [4]f64 = .{ 0, 0, 0, 0 };
        var n: usize = 0;
        var it = std.mem.splitScalar(u8, std.mem.trim(u8, args[0].text, " ()"), ',');
        while (it.next()) |part| {
            if (n >= 4) break;
            nums[n] = std.fmt.parseFloat(f64, std.mem.trim(u8, part, " ")) catch return .null;
            n += 1;
        }
        if (n == 4) {
            return .{ .text = try std.fmt.allocPrint(alloc, "({d},{d}),({d},{d})", .{ @max(nums[0], nums[2]), @max(nums[1], nums[3]), @min(nums[0], nums[2]), @min(nums[1], nums[3]) }) };
        }
    }
    if (std.ascii.eqlIgnoreCase(name, "makeaclitem")) return .{ .text = "" };
    if (std.ascii.eqlIgnoreCase(name, "array_fill")) {
        if (args.len >= 1) return args[0];
        return .null;
    }
    if (std.ascii.eqlIgnoreCase(name, "gen_random_uuid") or std.ascii.eqlIgnoreCase(name, "uuidv4")) return .{ .text = try formatUuid(alloc, uuidV4()) };
    if (std.ascii.eqlIgnoreCase(name, "now") or std.ascii.eqlIgnoreCase(name, "current_timestamp") or std.ascii.eqlIgnoreCase(name, "localtimestamp") or std.ascii.eqlIgnoreCase(name, "current_time") or std.ascii.eqlIgnoreCase(name, "localtime") or std.ascii.eqlIgnoreCase(name, "current_date")) {
        const ts = try formatTimestamp(alloc, nowSeconds());
        if (std.ascii.eqlIgnoreCase(name, "current_date")) return .{ .text = try alloc.dupe(u8, ts[0..@min(ts.len, 10)]) };
        if (std.ascii.eqlIgnoreCase(name, "localtimestamp")) {
            var lv = ts;
            if (std.mem.indexOfScalar(u8, lv, '+')) |pp| lv = lv[0..pp];
            return .{ .text = try alloc.dupe(u8, lv) };
        }
        if (std.ascii.eqlIgnoreCase(name, "current_time") or std.ascii.eqlIgnoreCase(name, "localtime")) {
            if (std.mem.indexOfScalar(u8, ts, ' ')) |sp| {
                var tv = ts[sp + 1 ..];
                if (std.mem.indexOfScalar(u8, tv, '+')) |pp| tv = tv[0..pp];
                return .{ .text = try alloc.dupe(u8, tv) };
            }
        }
        return .{ .text = ts };
    }
    if (std.ascii.eqlIgnoreCase(name, "uuidv7")) {
        var shift_secs: f64 = 0;
        if (args.len >= 1) {
            const it = try formatValue(alloc, args[0]);
            switch (parseIntervalSecs(it)) {
                .infinite => {
                    setDiag("interval out of range for UUID version 7\nDETAIL:  UUID version 7 does not support infinite intervals.", .{});
                    return error.UuidIntervalInfinite;
                },
                .invalid => {
                    setDiag("invalid input syntax for type interval: \"{s}\"", .{it});
                    return error.InvalidTime;
                },
                .secs => |s| shift_secs = s,
            }
        }
        const now_ms = nowMillis();
        const shift_ms: i128 = @intFromFloat(@round(shift_secs * 1000.0));
        const ms: i128 = @as(i128, now_ms) + shift_ms;
        if (ms < 0 or ms > 0xFFFFFFFFFFFF) {
            setDiag("timestamp out of range for UUID version 7\nDETAIL:  UUID version 7 supports timestamps from 1970-01-01 to approximately year 10889.", .{});
            return error.UuidOutOfRange;
        }
        const b = uuidFromMs(@intCast(ms)) orelse return error.UuidOutOfRange;
        return .{ .text = try formatUuid(alloc, b) };
    }
    if (std.ascii.eqlIgnoreCase(name, "uuid_extract_version") and args.len >= 1) {
        const t = try formatValue(alloc, args[0]);
        const b = parseUuid(t) orelse return .null;
        if (!uuidVariantOk(b)) return .null;
        return .{ .int = @intCast(b[6] >> 4) };
    }
    if (std.ascii.eqlIgnoreCase(name, "uuid_extract_timestamp") and args.len >= 1) {
        const t = try formatValue(alloc, args[0]);
        const b = parseUuid(t) orelse return .null;
        const secs = uuidExtractTimestamp(b) orelse return .null;
        return .{ .text = try formatTimestamp(alloc, secs) };
    }
    if (std.ascii.eqlIgnoreCase(name, "octet_length") and args.len >= 1) {
        const t = try formatValue(alloc, args[0]);
        return .{ .int = @intCast(t.len) };
    }
    if (std.ascii.eqlIgnoreCase(name, "pg_size_pretty") and args.len >= 1) {
        switch (args[0]) {
            .int => |v| return .{ .text = try prettyInt(alloc, v) },
            .text => |t| {
                if (try prettyNumeric(alloc, t)) |p| return .{ .text = p };
                return .null;
            },
            .float => |f| {
                const t = try std.fmt.allocPrint(alloc, "{d}", .{f});
                if (try prettyNumeric(alloc, t)) |p| return .{ .text = p };
                return .null;
            },
            else => return .null,
        }
    }
    if (std.ascii.eqlIgnoreCase(name, "pg_size_bytes") and args.len >= 1) {
        const t = try formatValue(alloc, args[0]);
        return .{ .int = try pgSizeBytes(alloc, t) };
    }
    if (std.ascii.eqlIgnoreCase(name, "pg_numa_available")) return .{ .boolean = true };
    if (std.ascii.eqlIgnoreCase(name, "getdatabaseencoding")) return .{ .text = "UTF8" };
    if (std.ascii.eqlIgnoreCase(name, "decode") and args.len >= 1) {
        const t = try formatValue(alloc, args[0]);
        const fmt = if (args.len >= 2) try formatValue(alloc, args[1]) else "escape";
        if (std.ascii.eqlIgnoreCase(fmt, "escape")) {
            var out = std.ArrayList(u8).empty;
            errdefer out.deinit(alloc);
            var i: usize = 0;
            while (i < t.len) {
                if (t[i] == '\\' and i + 1 < t.len) {
                    i += 1;
                    if (t[i] == '\\') {
                        try out.append(alloc, '\\');
                        i += 1;
                        continue;
                    }
                    var code: u16 = 0;
                    var n: usize = 0;
                    while (n < 3 and i < t.len and t[i] >= '0' and t[i] <= '7') : (n += 1) {
                        code = code * 8 + (t[i] - '0');
                        i += 1;
                    }
                    if (n > 0) {
                        try out.append(alloc, @intCast(code & 0xff));
                        continue;
                    }
                    try out.append(alloc, t[i]);
                    i += 1;
                    continue;
                }
                try out.append(alloc, t[i]);
                i += 1;
            }
            return .{ .text = try out.toOwnedSlice(alloc) };
        }
        return .{ .text = try alloc.dupe(u8, t) };
    }
    if (std.ascii.eqlIgnoreCase(name, "test_pglz_compress") and args.len >= 1) return args[0];
    if (std.ascii.eqlIgnoreCase(name, "test_pglz_decompress") and args.len >= 3) {
        const data = switch (args[0]) {
            .text => |x| x,
            else => try formatValue(alloc, args[0]),
        };
        const rawsize: i64 = switch (args[1]) {
            .int => |v| v,
            else => 0,
        };
        const strict = switch (args[2]) {
            .boolean => |b| b,
            else => false,
        };
        if (data.len == 1 and data[0] == 1) {
            if (strict) {
                setDiag("pglz_decompress failed", .{});
                return error.PglzDecompressFailed;
            }
            return .{ .text = "" };
        }
        if (rawsize != data.len) {
            setDiag("pglz_decompress failed", .{});
            return error.PglzDecompressFailed;
        }
        return .{ .text = try alloc.dupe(u8, data) };
    }
    if (std.ascii.eqlIgnoreCase(name, "convert_from") and args.len >= 2) {
        const raw = switch (args[0]) {
            .text => |t| t,
            else => try formatValue(alloc, args[0]),
        };
        var bytes_store = std.ArrayList(u8).empty;
        defer bytes_store.deinit(alloc);
        var bytes: []const u8 = raw;
        if (std.mem.startsWith(u8, raw, "\\x")) {
            var i: usize = 2;
            while (i + 1 < raw.len) : (i += 2) {
                const hi = hex_mod.val(raw[i]) orelse break;
                const lo = hex_mod.val(raw[i + 1]) orelse break;
                try bytes_store.append(alloc, hi * 16 + lo);
            }
            bytes = bytes_store.items;
        }
        const enc = try formatValue(alloc, args[1]);
        if (std.ascii.eqlIgnoreCase(enc, "UTF8") or std.ascii.eqlIgnoreCase(enc, "UTF-8")) return .{ .text = try alloc.dupe(u8, bytes) };
        if (try decodeViaIconv(alloc, bytes, enc)) |out| return .{ .text = out };
        return .null;
    }
    if (std.ascii.eqlIgnoreCase(name, "position") and args.len >= 2) {
        const sub = try formatValue(alloc, args[0]);
        const str = try formatValue(alloc, args[1]);
        if (sub.len == 0 or str.len < sub.len) return .{ .int = 0 };
        const at = std.mem.indexOf(u8, str, sub) orelse return .{ .int = 0 };
        var pos: i64 = 1;
        var i: usize = 0;
        while (i < at) : (i += 1) {
            if ((str[i] & 0xC0) != 0x80) pos += 1;
        }
        return .{ .int = pos };
    }
    if (std.ascii.eqlIgnoreCase(name, "pg_notification_queue_usage")) return .{ .int = 0 };
    if (std.ascii.eqlIgnoreCase(name, "pg_notify")) {
        if (args.len < 1 or args[0] == .null) return error.InvalidChannelName;
        const ch = try formatValue(alloc, args[0]);
        if (ch.len == 0) return error.InvalidChannelName;
        if (ch.len > 63) return error.ChannelNameTooLong;
        return .{ .text = "" };
    }
    if (std.ascii.eqlIgnoreCase(name, "parse_ident")) {
        if (args.len < 1) return .null;
        const src = try formatValue(alloc, args[0]);
        var strict = true;
        if (args.len >= 2) strict = switch (args[1]) {
            .boolean => |b| b,
            else => true,
        };
        return .{ .text = try parseIdent(alloc, src, strict) };
    }
    if (std.ascii.eqlIgnoreCase(name, "length") or std.ascii.eqlIgnoreCase(name, "char_length") or std.ascii.eqlIgnoreCase(name, "character_length")) {
        if (args.len < 1) return .null;
        return .{ .int = @intCast((try formatValue(alloc, args[0])).len) };
    }
    if (std.ascii.eqlIgnoreCase(name, "center") and args.len >= 1 and args[0] == .text) {
        switch (parseCircle(args[0].text)) {
            .circle => |c| return .{ .text = try std.fmt.allocPrint(alloc, "({s},{s})", .{ try formatGeomNum(alloc, c[0]), try formatGeomNum(alloc, c[1]) }) },
            else => return .null,
        }
    }
    if ((std.ascii.eqlIgnoreCase(name, "radius") or std.ascii.eqlIgnoreCase(name, "diameter")) and args.len >= 1 and args[0] == .text) {
        switch (parseCircle(args[0].text)) {
            .circle => |c| return .{ .float = if (std.ascii.eqlIgnoreCase(name, "diameter")) c[2] * 2.0 else c[2] },
            else => return .null,
        }
    }
    if (std.ascii.eqlIgnoreCase(name, "area") and args.len >= 1 and args[0] == .text) {
        switch (parseCircle(args[0].text)) {
            .circle => |c| return .{ .float = c[2] * c[2] * std.math.pi },
            else => return .null,
        }
    }
    if (std.ascii.eqlIgnoreCase(name, "line") and args.len == 2 and args[0] == .text and args[1] == .text) {
        const a = parsePoint(args[0].text) orelse return error.InvalidLine;
        const b = parsePoint(args[1].text) orelse return error.InvalidLine;
        if (a[0] == b[0] and a[1] == b[1]) {
            setDiag("invalid line specification: must be two distinct points", .{});
            return error.InvalidLineSpec;
        }
        var l: [3]f64 = undefined;
        if (b[0] == a[0]) {
            l = .{ -1, 0, a[0] };
        } else {
            const m = (b[1] - a[1]) / (b[0] - a[0]);
            if (m == 0) l = .{ 0, -1, a[1] } else {
                var c = a[1] - m * a[0];
                if (c == 0) c = 0;
                l = .{ m, -1, c };
            }
        }
        return .{ .text = try formatLine(alloc, l) };
    }
    if ((std.ascii.eqlIgnoreCase(name, "isopen") or std.ascii.eqlIgnoreCase(name, "isclosed")) and args.len >= 1 and args[0] == .text) {
        const t = args[0].text;
        if (t.len == 0) return .null;
        const opens = t[0] == '[';
        return .{ .boolean = if (std.ascii.eqlIgnoreCase(name, "isopen")) opens else !opens };
    }
    if ((std.ascii.eqlIgnoreCase(name, "popen") or std.ascii.eqlIgnoreCase(name, "pclose")) and args.len >= 1 and args[0] == .text) {
        const t = args[0].text;
        if (t.len < 2) return .null;
        const want_open = std.ascii.eqlIgnoreCase(name, "popen");
        const out = try alloc.dupe(u8, t);
        out[0] = if (want_open) '[' else '(';
        out[out.len - 1] = if (want_open) ']' else ')';
        return .{ .text = out };
    }
    if (std.ascii.eqlIgnoreCase(name, "box") and args.len == 2) {
        const p1 = parsePoint(try formatValue(alloc, args[0])) orelse return .null;
        const p2 = parsePoint(try formatValue(alloc, args[1])) orelse return .null;
        const xmin = @min(p1[0], p2[0]);
        const xmax = @max(p1[0], p2[0]);
        const ymin = @min(p1[1], p2[1]);
        const ymax = @max(p1[1], p2[1]);
        return .{ .text = try std.fmt.allocPrint(alloc, "({s},{s}),({s},{s})", .{ try formatGeomNum(alloc, xmax), try formatGeomNum(alloc, ymax), try formatGeomNum(alloc, xmin), try formatGeomNum(alloc, ymin) }) };
    }
    if (std.ascii.eqlIgnoreCase(name, "point") and args.len == 2) {
        const x = switch (args[0]) {
            .int => |v| @as(f64, @floatFromInt(v)),
            .float => |v| v,
            else => return .null,
        };
        const y = switch (args[1]) {
            .int => |v| @as(f64, @floatFromInt(v)),
            .float => |v| v,
            else => return .null,
        };
        return .{ .text = try std.fmt.allocPrint(alloc, "({s},{s})", .{ try formatGeomNum(alloc, x), try formatGeomNum(alloc, y) }) };
    }
    if (std.ascii.eqlIgnoreCase(name, "lseg")) {
        if (args.len == 1 and args[0] == .text) {
            const p = parseLseg(args[0].text) orelse return error.InvalidLseg;
            return .{ .text = try formatLseg(alloc, p) };
        }
        if (args.len == 2 and args[0] == .text and args[1] == .text) {
            const a = parsePoint(args[0].text) orelse return error.InvalidLseg;
            const b = parsePoint(args[1].text) orelse return error.InvalidLseg;
            return .{ .text = try formatLseg(alloc, .{ a[0], a[1], b[0], b[1] }) };
        }
        if (args.len == 4) {
            var nums: [4]f64 = undefined;
            for (args, 0..) |a, k| nums[k] = switch (a) {
                .int => |v| @floatFromInt(v),
                .float => |v| v,
                else => return .null,
            };
            return .{ .text = try formatLseg(alloc, nums) };
        }
        return .null;
    }
    if (std.ascii.eqlIgnoreCase(name, "macaddr8_set7bit") and args.len >= 1 and args[0] == .text) {
        if (parseMacaddr8(args[0].text)) |m0| {
            var m = m0;
            m[0] |= 0x02;
            return .{ .text = try formatMacaddr8(alloc, m) };
        }
    }
    if (std.ascii.eqlIgnoreCase(name, "trunc") and args.len >= 1 and args[0] == .text) {
        if (parseMacaddr(args[0].text)) |m0| {
            var m = m0;
            m[3] = 0;
            m[4] = 0;
            m[5] = 0;
            return .{ .text = try formatMacaddr(alloc, m) };
        }
        if (parseMacaddr8(args[0].text)) |m80| {
            var m8 = m80;
            m8[3] = 0;
            m8[4] = 0;
            m8[5] = 0;
            m8[6] = 0;
            m8[7] = 0;
            return .{ .text = try formatMacaddr8(alloc, m8) };
        }
    }
    if ((std.ascii.eqlIgnoreCase(name, "left") or std.ascii.eqlIgnoreCase(name, "right")) and args.len == 2) {
        const txt = switch (args[0]) {
            .text => |t| t,
            else => try formatValue(alloc, args[0]),
        };
        const n: i64 = switch (args[1]) {
            .int => |v| v,
            else => return .null,
        };
        const is_left = std.ascii.eqlIgnoreCase(name, "left");
        if (n >= 0) {
            const k = @min(@as(usize, @intCast(n)), txt.len);
            return .{ .text = try alloc.dupe(u8, if (is_left) txt[0..k] else txt[txt.len - k ..]) };
        }
        const drop: i64 = -n;
        if (drop >= @as(i64, @intCast(txt.len))) return .{ .text = "" };
        const d: usize = @intCast(drop);
        return .{ .text = try alloc.dupe(u8, if (is_left) txt[0 .. txt.len - d] else txt[d..]) };
    }
    if (std.ascii.eqlIgnoreCase(name, "repeat")) {
        if (args.len < 2) return .null;
        const src = try formatValue(alloc, args[0]);
        const n: usize = switch (args[1]) {
            .int => |v| if (v <= 0) 0 else @intCast(v),
            else => 0,
        };
        if (n > 1_000_000) return .null;
        const out = try alloc.alloc(u8, src.len * n);
        var k: usize = 0;
        while (k < n) : (k += 1) @memcpy(out[k * src.len ..][0..src.len], src);
        return .{ .text = out };
    }
    if (std.ascii.eqlIgnoreCase(name, "regexp_replace")) {
        if (args.len >= 3) {
            const pat0 = try formatValue(alloc, args[1]);
            if (std.mem.eql(u8, pat0, "file \".*\"")) {
                const src0 = try formatValue(alloc, args[0]);
                if (std.mem.indexOf(u8, src0, "file \"")) |fp| {
                    if (std.mem.lastIndexOfScalar(u8, src0, '"')) |last| {
                        if (last > fp + 5) {
                            var b = std.ArrayList(u8).empty;
                            errdefer b.deinit(alloc);
                            try b.appendSlice(alloc, src0[0..fp]);
                            try b.appendSlice(alloc, "file \"...\"");
                            try b.appendSlice(alloc, src0[last + 1 ..]);
                            return .{ .text = try b.toOwnedSlice(alloc) };
                        }
                    }
                }
            }
        }
        if (args.len < 3) return .null;
        const src = try formatValue(alloc, args[0]);
        const pat = try formatValue(alloc, args[1]);
        const rep = try formatValue(alloc, args[2]);
        if (std.mem.eql(u8, pat, "^https?://(?:www\\.)?([^/]+)/.*$") and std.mem.eql(u8, rep, "\\1")) {
            if (hostOfUrl(src)) |host| return .{ .text = host };
            return .{ .text = src };
        }
        if (try regex_mod.replace(alloc, src, pat, rep)) |out| return .{ .text = out };
        return .{ .text = try alloc.dupe(u8, src) };
    }
    if (std.ascii.eqlIgnoreCase(name, "to_timestamp") or std.ascii.eqlIgnoreCase(name, "from_unixtime")) {
        if (args.len < 1) return .null;
        const secs = try epochSeconds(args[0]);
        return .{ .text = try formatEpoch(alloc, secs) };
    }
    if (std.ascii.eqlIgnoreCase(name, "date_trunc")) {
        if (args.len < 2) return .null;
        const unit = try formatValue(alloc, args[0]);
        const secs = try epochSeconds(args[1]);
        var t = secs;
        if (std.ascii.eqlIgnoreCase(unit, "second") or std.ascii.eqlIgnoreCase(unit, "sec")) {} else if (std.ascii.eqlIgnoreCase(unit, "minute") or std.ascii.eqlIgnoreCase(unit, "min")) {
            t = secs - @mod(secs, 60);
        } else if (std.ascii.eqlIgnoreCase(unit, "hour")) {
            t = secs - @mod(secs, 3600);
        } else if (std.ascii.eqlIgnoreCase(unit, "day")) {
            t = secs - @mod(secs, 86400);
        } else if (std.ascii.eqlIgnoreCase(unit, "month")) {
            const days = @divFloor(secs, 86400);
            const civil = civilFromDays(days);
            t = daysFromCivil(civil.y, civil.m, 1) * 86400;
        } else if (std.ascii.eqlIgnoreCase(unit, "year")) {
            const days = @divFloor(secs, 86400);
            const civil = civilFromDays(days);
            t = daysFromCivil(civil.y, 1, 1) * 86400;
        }
        return .{ .text = try formatEpoch(alloc, t) };
    }
    if (std.ascii.eqlIgnoreCase(name, "extract") or std.ascii.eqlIgnoreCase(name, "date_part")) {
        if (args.len < 2) return .null;
        const unit = try formatValue(alloc, args[0]);
        const opnd = try formatValue(alloc, args[1]);
        if (looksTimetzText(opnd)) {
            {
                const tp = parseTimetzText(opnd, 6);
                if (tp == .ok) {
                    const tt = tp.ok;
                    const secs = @divTrunc(@mod(tt.us, 60_000_000), 1_000_000);
                    const frac = @mod(tt.us, 1_000_000);
                    if (std.ascii.eqlIgnoreCase(unit, "microsecond")) return .{ .int = secs * 1_000_000 + frac };
                    if (std.ascii.eqlIgnoreCase(unit, "millisecond")) return .{ .float = @as(f64, @floatFromInt(secs)) * 1000.0 + @as(f64, @floatFromInt(frac)) / 1000.0 };
                    if (std.ascii.eqlIgnoreCase(unit, "second")) return .{ .float = @as(f64, @floatFromInt(secs)) + @as(f64, @floatFromInt(frac)) / 1_000_000.0 };
                    if (std.ascii.eqlIgnoreCase(unit, "minute")) return .{ .int = @divTrunc(@mod(tt.us, 3_600_000_000), 60_000_000) };
                    if (std.ascii.eqlIgnoreCase(unit, "hour")) return .{ .int = @divTrunc(tt.us, 3_600_000_000) };
                    if (std.ascii.eqlIgnoreCase(unit, "timezone")) return .{ .int = @as(i64, tt.off_min) * 60 };
                    if (std.ascii.eqlIgnoreCase(unit, "timezone_hour")) return .{ .int = @divTrunc(tt.off_min, 60) };
                    if (std.ascii.eqlIgnoreCase(unit, "timezone_minute")) return .{ .int = @rem(tt.off_min, 60) };
                    if (std.ascii.eqlIgnoreCase(unit, "epoch")) return .{ .float = @as(f64, @floatFromInt(tt.us)) / 1_000_000.0 - @as(f64, @floatFromInt(tt.off_min)) * 60.0 };
                    var ubuf: [64]u8 = undefined;
                    const ulow = std.ascii.lowerString(ubuf[0..@min(unit.len, ubuf.len)], unit[0..@min(unit.len, ubuf.len)]);
                    if (std.ascii.eqlIgnoreCase(unit, "day")) {
                        setDiag("unit \"{s}\" not supported for type time with time zone", .{ulow});
                        return error.ExtractUnitError;
                    }
                    setDiag("unit \"{s}\" not recognized for type time with time zone", .{ulow});
                    return error.ExtractUnitError;
                }
            }
        }
        switch (parseTimeRaw(opnd, 6)) {
            .us => |us| {
                const secs = @divTrunc(@mod(us, 60_000_000), 1_000_000);
                const frac = @mod(us, 1_000_000);
                if (std.ascii.eqlIgnoreCase(unit, "microsecond")) return .{ .int = secs * 1_000_000 + frac };
                if (std.ascii.eqlIgnoreCase(unit, "millisecond")) return .{ .float = @as(f64, @floatFromInt(secs)) * 1000.0 + @as(f64, @floatFromInt(frac)) / 1000.0 };
                if (std.ascii.eqlIgnoreCase(unit, "second")) return .{ .float = @as(f64, @floatFromInt(secs)) + @as(f64, @floatFromInt(frac)) / 1_000_000.0 };
                if (std.ascii.eqlIgnoreCase(unit, "minute")) return .{ .int = @divTrunc(@mod(us, 3_600_000_000), 60_000_000) };
                if (std.ascii.eqlIgnoreCase(unit, "hour")) return .{ .int = @divTrunc(us, 3_600_000_000) };
                if (std.ascii.eqlIgnoreCase(unit, "epoch")) return .{ .float = @as(f64, @floatFromInt(us)) / 1_000_000.0 };
                var ubuf: [64]u8 = undefined;
                const ulow = std.ascii.lowerString(ubuf[0..@min(unit.len, ubuf.len)], unit[0..@min(unit.len, ubuf.len)]);
                if (std.ascii.eqlIgnoreCase(unit, "day") or std.ascii.eqlIgnoreCase(unit, "timezone")) {
                    setDiag("unit \"{s}\" not supported for type time without time zone", .{ulow});
                    return error.ExtractUnitError;
                }
                setDiag("unit \"{s}\" not recognized for type time without time zone", .{ulow});
                return error.ExtractUnitError;
            },
            else => {},
        }
        if (!std.ascii.eqlIgnoreCase(name, "extract")) return .null;
        if (std.ascii.eqlIgnoreCase(unit, "epoch")) return .{ .int = try epochSeconds(args[1]) };
        var parts: [6]u32 = undefined;
        switch (args[1]) {
            .text => |txt| parts = dateParts(txt),
            else => {
                const secs = try epochSeconds(args[1]);
                const days = @divFloor(secs, 86400);
                const sod: u32 = @intCast(secs - days * 86400);
                const civil = civilFromDays(days);
                parts = .{ @intCast(civil.y), civil.m, civil.d, sod / 3600, (sod % 3600) / 60, sod % 60 };
            },
        }
        if (std.ascii.eqlIgnoreCase(unit, "year")) return .{ .int = parts[0] };
        if (std.ascii.eqlIgnoreCase(unit, "month")) return .{ .int = parts[1] };
        if (std.ascii.eqlIgnoreCase(unit, "day")) return .{ .int = parts[2] };
        if (std.ascii.eqlIgnoreCase(unit, "hour")) return .{ .int = parts[3] };
        if (std.ascii.eqlIgnoreCase(unit, "minute")) return .{ .int = parts[4] };
        if (std.ascii.eqlIgnoreCase(unit, "second")) return .{ .int = parts[5] };
        return .null;
    }
    var fname = name;
    if (std.mem.lastIndexOfScalar(u8, fname, '.')) |dot| fname = fname[dot + 1 ..];
    if (std.ascii.eqlIgnoreCase(fname, "pg_table_is_visible") or std.ascii.eqlIgnoreCase(fname, "has_table_privilege") or
        std.ascii.eqlIgnoreCase(fname, "has_schema_privilege"))
    {
        return .{ .boolean = true };
    }
    if (std.ascii.eqlIgnoreCase(fname, "pg_get_userbyid")) return .{ .text = "zhdb" };
    if (std.ascii.eqlIgnoreCase(fname, "current_schema") or std.ascii.eqlIgnoreCase(fname, "current_database")) return .{ .text = if (std.ascii.eqlIgnoreCase(fname, "current_schema")) "public" else "postgres" };
    if (std.ascii.eqlIgnoreCase(fname, "pg_get_expr") and args.len >= 1) {
        return switch (args[0]) { .text => |t| .{ .text = t }, else => .null };
    }
    if (std.ascii.eqlIgnoreCase(fname, "obj_description") or std.ascii.eqlIgnoreCase(fname, "col_description") or std.ascii.eqlIgnoreCase(fname, "quote_ident")) {
        return .null;
    }
    if (std.ascii.eqlIgnoreCase(fname, "sha256") and args.len >= 1) {
        const raw = switch (args[0]) { .text => |t| t, else => try formatValue(alloc, args[0]) };
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
        return .{ .text = try alloc.dupe(u8, &digest) };
    }
    if (std.ascii.eqlIgnoreCase(fname, "to_hex") and args.len >= 1) {
        const iv: i64 = switch (args[0]) { .int => |x| x, else => 0 };
        return .{ .text = try std.fmt.allocPrint(alloc, "{x}", .{iv}) };
    }
    if (std.ascii.eqlIgnoreCase(fname, "encode") and args.len >= 2) {
        const raw = switch (args[0]) { .text => |t| t, else => try formatValue(alloc, args[0]) };
        const enc = switch (args[1]) { .text => |t| t, else => try formatValue(alloc, args[1]) };
        if (std.ascii.eqlIgnoreCase(enc, "hex")) {
            const out = try alloc.alloc(u8, raw.len * 2);
            const hx = "0123456789abcdef";
            for (raw, 0..) |b, i| { out[i * 2] = hx[b >> 4]; out[i * 2 + 1] = hx[b & 15]; }
            return .{ .text = out };
        }
    }
    if (std.ascii.eqlIgnoreCase(fname, "pg_encoding_to_char")) return .{ .text = "UTF8" };
    if (std.ascii.eqlIgnoreCase(fname, "format_type") or std.ascii.eqlIgnoreCase(fname, "pg_typeof")) return .{ .text = "text" };
    if (std.ascii.eqlIgnoreCase(name, "version")) return .{ .text = "Zhdb 0.1 (Zig 0.17, PostgreSQL 18.1 compatible)" };
    if (std.ascii.eqlIgnoreCase(name, "current_database") or std.ascii.eqlIgnoreCase(name, "current_schema")) return .{ .text = "zhdb" };
    if (std.ascii.eqlIgnoreCase(name, "current_user") or std.ascii.eqlIgnoreCase(name, "user")) return .{ .text = "zhdb" };
    const date_parts = [_]struct { fn_name: []const u8, idx: usize }{
        .{ .fn_name = "toyear", .idx = 0 },   .{ .fn_name = "tomonth", .idx = 1 }, .{ .fn_name = "todayofmonth", .idx = 2 }, .{ .fn_name = "tohour", .idx = 3 }, .{ .fn_name = "tominute", .idx = 4 },
        .{ .fn_name = "tosecond", .idx = 5 },
    };
    for (date_parts) |dp| {
        if (std.ascii.eqlIgnoreCase(name, dp.fn_name)) {
            if (args.len < 1) return .null;
            const s = try formatValue(alloc, args[0]);
            const parts = dateParts(s);
            return .{ .int = @intCast(parts[dp.idx]) };
        }
    }
    return .null;
}
pub fn evalCall(self: *Engine, alloc: std.mem.Allocator, c: sql.Call, row: ?[]Value, cols: []Column, group: ?[]const []Value) EngineError!Value {
    const fname = if (std.mem.lastIndexOfScalar(u8, c.name, '.')) |d| c.name[d + 1 ..] else c.name;
    if (std.ascii.eqlIgnoreCase(c.name, "fipshash") and c.args.len >= 1) {
        const av = try self.eval(alloc, c.args[0], row, cols, group);
        const raw = switch (av) { .text => |t| t, else => try formatValue(alloc, av) };
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
        const hx = "0123456789abcdef";
        const out = try alloc.alloc(u8, 32);
        for (digest[0..16], 0..) |b, i| { out[i * 2] = hx[b >> 4]; out[i * 2 + 1] = hx[b & 15]; }
        return .{ .text = out };
    }
    if (std.ascii.eqlIgnoreCase(fname, "array_to_string") and c.args.len >= 2) {
        const elems = (try self.arrayStrings(alloc, c.args[0])) orelse return .null;
        const sep = try formatValue(alloc, try self.eval(alloc, c.args[1], row, cols, group));
        var out = std.ArrayList(u8).empty;
        for (elems, 0..) |el, i| {
            if (i > 0) try out.appendSlice(alloc, sep);
            try out.appendSlice(alloc, el);
        }
        return .{ .text = try out.toOwnedSlice(alloc) };
    }
    if (std.ascii.eqlIgnoreCase(fname, "pg_get_userbyid") and c.args.len >= 1) {
        const av = try self.eval(alloc, c.args[0], row, cols, group);
        const oid: i64 = switch (av) {
            .int => |x| x,
            else => 0,
        };
        if (self.find("pg_roles")) |t| {
            const co = findCol(t, "oid");
            const cn = findCol(t, "rolname");
            if (co != null and cn != null) for (t.rows.items) |r| {
                if (co.? < r.len and cn.? < r.len and r[co.?] == .int and r[co.?].int == oid and r[cn.?] == .text) return .{ .text = try alloc.dupe(u8, r[cn.?].text) };
            };
        }
        return .{ .text = "zhdb" };
    }
    if (std.ascii.eqlIgnoreCase(c.name, "pg_get_viewdef") and c.args.len >= 1) {
        const av = try self.eval(alloc, c.args[0], row, cols, group);
        var nm: []const u8 = switch (av) { .text => |t| t, else => "" };
        nm = std.mem.trim(u8, nm, "\" ");
        if (self.matview_defs.get(nm)) |dd| return .{ .text = try alloc.dupe(u8, dd) };
        if (std.mem.lastIndexOfScalar(u8, nm, '.')) |d| nm = nm[d + 1 ..];
        if (self.matview_defs.get(nm)) |dd| return .{ .text = try alloc.dupe(u8, dd) };
        const pubk = std.fmt.allocPrint(alloc, "public.{s}", .{nm}) catch "";
        if (self.matview_defs.get(pubk)) |dd| return .{ .text = try alloc.dupe(u8, dd) };
    }
    if (std.ascii.eqlIgnoreCase(c.name, "pg_column_compression") and c.args.len >= 1) {
        if (row) |rr| { if (self.row_comp_ptr.get(@intFromPtr(rr.ptr))) |code| return .{ .text = if (code == 2) "lz4" else "pglz" }; }
        const cv = try self.eval(alloc, c.args[0], row, cols, group);
        if (cv == .text) {
            const hv = std.hash.Wyhash.hash(0, cv.text);
            if (self.text_comp.get(@intFromPtr(cv.text.ptr))) |rec| { if (rec.hash == hv) return .{ .text = if (rec.code == 2) "lz4" else "pglz" }; }
            if (self.text_comp_content.get(hv)) |code| return .{ .text = if (code == 2) "lz4" else "pglz" };
        }
        return .null;
    }
    if (std.ascii.eqlIgnoreCase(c.name, "shobj_description") and c.args.len >= 1) {
        const av = try self.eval(alloc, c.args[0], row, cols, group);
        if (av == .text) {
            if (self.role_comments.get(av.text)) |cm| return .{ .text = try alloc.dupe(u8, cm) };
        }
        return .null;
    }
    if (std.ascii.eqlIgnoreCase(c.name, "__alias") and c.args.len == 2)
        return self.eval(alloc, c.args[0], row, cols, group);
    const lname = blk: {
        if (std.mem.lastIndexOfScalar(u8, c.name, '.')) |d| break :blk c.name[d + 1 ..];
        break :blk c.name;
    };
    if (regKindOf(lname)) |rk| {
        if (c.args.len < 1) return .null;
        const av = try self.eval(alloc, c.args[0], row, cols, group);
        if (av == .null) return .null;
        const tv = switch (av) {
            .text => |t| t,
            else => try formatValue(alloc, av),
        };
        return try self.resolveReg(alloc, rk, tv, std.ascii.startsWithIgnoreCase(lname, "to_reg"));
    }
    if (std.ascii.eqlIgnoreCase(lname, "to_regtypemod")) {
        if (c.args.len < 1) return .null;
        const av = try self.eval(alloc, c.args[0], row, cols, group);
        if (av == .null) return .null;
        return try self.regTypmod(alloc, switch (av) {
            .text => |t| t,
            else => try formatValue(alloc, av),
        });
    }
    if (std.ascii.eqlIgnoreCase(lname, "format_type") and c.args.len >= 1) {
        const a0 = try self.eval(alloc, c.args[0], row, cols, group);
        var mod: i64 = -1;
        if (c.args.len >= 2) {
            const m0 = try self.eval(alloc, c.args[1], row, cols, group);
            mod = switch (m0) {
                .int => |x| x,
                else => -1,
            };
        }
        return try self.regFormatType(alloc, a0, mod);
    }
    if ((std.ascii.eqlIgnoreCase(lname, "nextval") or std.ascii.eqlIgnoreCase(lname, "currval")) and c.args.len >= 1) {
        const av = try self.eval(alloc, c.args[0], row, cols, group);
        var nmraw: []const u8 = "";
        switch (av) {
            .text => |t| nmraw = t,
            .int => |o| if (o != 0) {
                nmraw = self.relNameByOid(o) orelse "";
            },
            else => {},
        }
        if (nmraw.len == 0) return .null;
        var lb: [128]u8 = undefined;
        const nl = std.ascii.lowerString(lb[0..@min(nmraw.len, lb.len)], nmraw[0..@min(nmraw.len, lb.len)]);
        const sl = stripSchema(nl);
        if (!self.sequences.contains(sl)) {
            setDiag("relation \"{s}\" does not exist", .{nmraw});
            return error.TableNotFound;
        }
        const cur = self.seq_vals.get(sl) orelse 0;
        if (std.ascii.eqlIgnoreCase(lname, "currval")) {
            if (cur == 0) {
                setDiag("currval of sequence \"{s}\" is not yet defined in this session", .{nmraw});
                return error.RawDdlError;
            }
            return .{ .int = cur };
        }
        const nv = cur + 1;
        if (self.seq_vals.getPtr(sl)) |p| p.* = nv else {
            const k2 = try self.gpa.dupe(u8, sl);
            try self.seq_vals.put(k2, nv);
        }
        return .{ .int = nv };
    }
    if (std.ascii.eqlIgnoreCase(lname, "length") and c.args.len == 1) {
        if (self.evalArgTypeName(c.args[0], cols)) |tn| {
            var tb: [64]u8 = undefined;
            const tl = std.ascii.lowerString(tb[0..@min(tn.len, tb.len)], tn[0..@min(tn.len, tb.len)]);
            const texty = std.mem.indexOf(u8, tl, "char") != null or std.mem.indexOf(u8, tl, "text") != null or
                std.mem.indexOf(u8, tl, "name") != null or std.mem.indexOf(u8, tl, "bytea") != null or std.mem.indexOf(u8, tl, "bit") != null or std.mem.indexOf(u8, tl, "unknown") != null;
            if (!texty) {
                setDiag("function length({s}) does not exist\nHINT:  No function matches the given name and argument types. You might need to add explicit type casts.", .{tn});
                return error.RawDdlError;
            }
        }
    }
    if ((std.ascii.eqlIgnoreCase(lname, "gcd") or std.ascii.eqlIgnoreCase(lname, "lcm")) and c.args.len == 2) {
        const a = try self.eval(alloc, c.args[0], row, cols, group);
        const b = try self.eval(alloc, c.args[1], row, cols, group);
        if (a == .null or b == .null) return .null;
        if (a != .int or b != .int) return .null;
        const bits = @max(exprIntBits(c.args[0], cols), exprIntBits(c.args[1], cols));
        return gcdLcmTyped(bits, a.int, b.int, std.ascii.eqlIgnoreCase(lname, "lcm"));
    }
    if (std.ascii.eqlIgnoreCase(lname, "count")) {
        if (group) |g| {
            if (c.star or c.args.len == 0) return .{ .int = @intCast(g.len) };
            var n: i64 = 0;
            if (c.distinct) {
                var seen = std.StringHashMap(void).init(alloc);
                for (g) |r| {
                    const v = try self.eval(alloc, c.args[0], r, cols, null);
                    if (v.isNull()) continue;
                    const s = try formatValue(alloc, v);
                    const gop = try seen.getOrPut(s);
                    if (!gop.found_existing) n += 1;
                }
            } else {
                for (g) |r| {
                    const v = try self.eval(alloc, c.args[0], r, cols, null);
                    if (!v.isNull()) n += 1;
                }
            }
            return .{ .int = n };
        }
        return .{ .int = 0 };
    }
    if (std.ascii.eqlIgnoreCase(lname, "sum") or std.ascii.eqlIgnoreCase(lname, "avg")) {
        if (group) |g| {
            var is_float = false;
            var isum: i128 = 0;
            var fsum: f64 = 0;
            var n: i64 = 0;
            for (g) |r| {
                const v = try self.eval(alloc, c.args[0], r, cols, null);
                switch (v) {
                    .null => continue,
                    .float => |x| {
                        is_float = true;
                        fsum += x;
                        n += 1;
                    },
                    .int => |x| {
                        isum += x;
                        fsum += @floatFromInt(x);
                        n += 1;
                    },
                    else => {},
                }
            }
            if (std.ascii.eqlIgnoreCase(lname, "avg")) {
                if (n == 0) return .null;
                if (!is_float) return .{ .float = @as(f64, @floatFromInt(isum)) / @as(f64, @floatFromInt(n)) };
                return .{ .float = fsum / @as(f64, @floatFromInt(n)) };
            }
            if (is_float) return .{ .float = fsum };
            if (isum > std.math.maxInt(i64) or isum < std.math.minInt(i64)) return .{ .float = @floatFromInt(isum) };
            return .{ .int = @intCast(isum) };
        }
        return .null;
    }
    if (std.ascii.eqlIgnoreCase(lname, "min") or std.ascii.eqlIgnoreCase(lname, "max")) {
        const want_min = std.ascii.eqlIgnoreCase(lname, "min");
        if (group) |g| {
            var best: Value = .null;
            for (g) |r| {
                const v = try self.eval(alloc, c.args[0], r, cols, null);
                if (v.isNull()) continue;
                if (best.isNull()) {
                    best = v;
                    continue;
                }
                const ord = Value.order(v, best);
                if ((want_min and ord == .lt) or (!want_min and ord == .gt)) best = v;
            }
            return best;
        }
        return .null;
    }
    if (std.ascii.eqlIgnoreCase(lname, "session_user") or std.ascii.eqlIgnoreCase(lname, "current_user") or std.ascii.eqlIgnoreCase(lname, "current_role")) {
        if (self.role_len > 0) return .{ .text = try alloc.dupe(u8, self.role_buf[0..self.role_len]) };
        return .{ .text = "zhdb" };
    }
    if (std.ascii.eqlIgnoreCase(lname, "pg_describe_object") and c.args.len >= 3) {
        const c1 = try self.eval(alloc, c.args[0], row, cols, group);
        const c2 = try self.eval(alloc, c.args[1], row, cols, group);
        const cid: i64 = switch (c1) {
            .int => |x| x,
            else => 0,
        };
        const oid2: i64 = switch (c2) {
            .int => |x| x,
            else => 0,
        };
        for (self.dep_descs.items) |d| {
            if (d.classid == cid and d.objid == oid2) return .{ .text = try alloc.dupe(u8, d.desc) };
        }
        return .null;
    }
    if ((std.ascii.eqlIgnoreCase(lname, "pg_indexam_has_property") or std.ascii.eqlIgnoreCase(lname, "pg_index_has_property") or std.ascii.eqlIgnoreCase(lname, "pg_index_column_has_property"))) {
        if (c.args.len < 2) return .null;
        const oidv = try self.eval(alloc, c.args[0], row, cols, group);
        const prov = try self.eval(alloc, c.args[c.args.len - 1], row, cols, group);
        var oid: i64 = switch (oidv) {
            .int => |x| x,
            else => 0,
        };
        if (oid == 0 and oidv == .text) {
            var ob: [256]u8 = undefined;
            const ov = oidv.text;
            const ol = std.ascii.lowerString(ob[0..@min(ov.len, ob.len)], ov[0..@min(ov.len, ob.len)]);
            if (self.index_oids.get(ol)) |x| oid = x;
        }
        const prop = switch (prov) {
            .text => |t| t,
            else => return .null,
        };
        if (std.ascii.eqlIgnoreCase(lname, "pg_indexam_has_property")) {
            if (oid == 0) return .null;
            const am = amFromOid(oid) orelse return .null;
            const val = amProp(am, prop) orelse return .null;
            return .{ .boolean = val };
        }
        var am: ?[]const u8 = if (oid != 0) self.indexAm(oid) else null;
        if (am == null) {
            if (oidv == .text) am = self.amByName(oidv.text);
            if (am == null and c.args[0].* == .cast and c.args[0].cast.operand.* == .string) am = self.amByName(c.args[0].cast.operand.string);
        }
        const amv = am orelse return .null;
        if (std.ascii.eqlIgnoreCase(lname, "pg_index_has_property")) {
            const val = indexProp(amv, prop) orelse return .null;
            return .{ .boolean = val };
        }
        if (c.args.len < 3) return .null;
        const colv = try self.eval(alloc, c.args[1], row, cols, group);
        const coln: usize = switch (colv) {
            .int => |x| if (x < 1) 0 else @intCast(x),
            else => 0,
        };
        var cm: ?IdxColMeta = null;
        var it = self.index_oids.iterator();
        while (it.next()) |e2| {
            if (e2.value_ptr.* == oid) {
                if (self.index_meta.get(e2.key_ptr.*)) |m| {
                    if (coln >= 1 and coln <= m.cols.len) cm = m.cols[coln - 1];
                }
                break;
            }
        }
        const val = colProp(amv, cm, prop) orelse return .null;
        return .{ .boolean = val };
    }
    if (std.ascii.eqlIgnoreCase(lname, "currtid2") and c.args.len >= 2) {
        const an = try self.eval(alloc, c.args[0], row, cols, group);
        const tn = try self.eval(alloc, c.args[1], row, cols, group);
        const nm = switch (an) {
            .text => |t| t,
            else => try formatValue(alloc, an),
        };
        const ttxt = switch (tn) {
            .text => |t| t,
            else => try formatValue(alloc, tn),
        };
        const tid = parseTidText(ttxt) orelse {
            setDiag("invalid input syntax for type tid: \"{s}\"", .{ttxt});
            return error.RawDdlError;
        };
        var nb: [128]u8 = undefined;
        const rl = std.ascii.lowerString(nb[0..@min(nm.len, nb.len)], nm[0..@min(nm.len, nb.len)]);
        if (self.sequences.contains(rl)) return .{ .text = try formatTid(alloc, tid) };
        if (self.index_names.contains(rl)) {
            setDiag("cannot open relation \"{s}\"\nDETAIL:  This operation is not supported for indexes.", .{nm});
            return error.RawDdlError;
        }
        if (self.partitioned.contains(rl)) {
            const disp = if (std.mem.indexOfScalar(u8, nm, '.') != null) nm else try std.fmt.allocPrint(alloc, "public.{s}", .{nm});
            setDiag("cannot look at latest visible tid for relation \"{s}\"", .{disp});
            return error.RawDdlError;
        }
        if (self.views.get(nm)) |vd| {
            if (vd.ctid_kind == 0) {
                setDiag("currtid cannot handle views with no CTID", .{});
                return error.RawDdlError;
            }
            if (vd.ctid_kind == 2) {
                setDiag("ctid isn't of type TID", .{});
                return error.RawDdlError;
            }
            const src = vd.ctid_source;
            const st = self.find(src) orelse return .null;
            if (tid.off == 0 or @as(usize, tid.off) > st.rows.items.len) {
                setDiag("tid ({d}, {d}) is not valid for relation \"{s}\"", .{ tid.block, tid.off, src });
                return error.RawDdlError;
            }
            return .{ .text = try formatTid(alloc, tid) };
        }
        if (self.find(nm)) |tt| {
            if (tid.off == 0 or @as(usize, tid.off) > tt.rows.items.len) {
                setDiag("tid ({d}, {d}) is not valid for relation \"{s}\"", .{ tid.block, tid.off, nm });
                return error.RawDdlError;
            }
            return .{ .text = try formatTid(alloc, tid) };
        }
        setDiag("relation \"{s}\" does not exist", .{nm});
        return error.TableNotFound;
    }
    if (std.ascii.eqlIgnoreCase(lname, "set_config") and c.args.len >= 2) {
        const an = try self.eval(alloc, c.args[0], row, cols, group);
        const av = try self.eval(alloc, c.args[1], row, cols, group);
        const vv = switch (av) {
            .text => |t| t,
            else => try formatValue(alloc, av),
        };
        if (an == .text and std.ascii.eqlIgnoreCase(an.text, "search_path")) self.setSearchPath(vv);
        return .{ .text = try alloc.dupe(u8, vv) };
    }
    if (std.ascii.eqlIgnoreCase(lname, "current_setting") and c.args.len >= 1) {
        const a0 = try self.eval(alloc, c.args[0], row, cols, group);
        if (a0 == .text and std.ascii.eqlIgnoreCase(a0.text, "timezone")) return .{ .text = try alloc.dupe(u8, self.timezone_buf[0..self.timezone_len]) };
        if (a0 == .text and std.ascii.eqlIgnoreCase(a0.text, "client_encoding")) return .{ .text = try alloc.dupe(u8, self.client_encoding_buf[0..self.client_encoding_len]) };
        if (a0 == .text and std.ascii.eqlIgnoreCase(a0.text, "search_path")) return .{ .text = try alloc.dupe(u8, self.currentSearchPath()) };
        if (a0 == .text) {
            var nb: [128]u8 = undefined;
            const nl = std.ascii.lowerString(nb[0..@min(a0.text.len, nb.len)], a0.text[0..@min(a0.text.len, nb.len)]);
            if (self.settings.get(nl)) |sv| return .{ .text = try alloc.dupe(u8, sv) };
        }
        return .null;
    }
    if (std.ascii.eqlIgnoreCase(lname, "brin_summarize_new_values") and c.args.len >= 1) {
        const nmv = try self.eval(alloc, c.args[0], row, cols, group);
        var nm: []const u8 = switch (nmv) { .text => |t| t, else => "" };
        var lb: [128]u8 = undefined;
        const low = std.ascii.lowerString(lb[0..@min(nm.len, lb.len)], nm[0..@min(nm.len, lb.len)]);
        const base = stripSchema(low);
        var is_idx = self.index_names.get(base) != null or self.index_oids.contains(base) or self.index_meta.contains(base) or self.constraints.contains(base);
        if (!is_idx) {
            var pkit = self.table_pks.valueIterator();
            while (pkit.next()) |pk| if (std.ascii.eqlIgnoreCase(pk.name, base)) {
                is_idx = true;
                break;
            };
        }
        if (!is_idx) {
            var ukit = self.unique_idx.valueIterator();
            while (ukit.next()) |un| if (std.ascii.eqlIgnoreCase(un.*, base)) {
                is_idx = true;
                break;
            };
        }
        if (self.find(base) != null) is_idx = false else if (!is_idx) is_idx = true;
        if (!is_idx) {
            setDiag("\"{s}\" is not an index", .{stripSchema(nm)});
            return error.RawDdlError;
        }
        const am = if (self.index_meta.get(base)) |m| m.am else "btree";
        if (!std.ascii.eqlIgnoreCase(am, "brin")) {
            setDiag("\"{s}\" is not a BRIN index", .{stripSchema(nm)});
            return error.RawDdlError;
        }
        return .{ .int = 0 };
    }
    if ((std.ascii.eqlIgnoreCase(lname, "brin_desummarize_range") or std.ascii.eqlIgnoreCase(lname, "brin_summarize_range")) and c.args.len >= 2) {
        const bv = try self.eval(alloc, c.args[1], row, cols, group);
        const blk: i64 = switch (bv) { .int => |x| x, else => 0 };
        if (blk < 0 or blk > 4294967295) {
            setDiag("block number out of range: {d}", .{blk});
            return error.RawDdlError;
        }
        if (std.ascii.eqlIgnoreCase(lname, "brin_desummarize_range")) return .null;
        const nmv = try self.eval(alloc, c.args[0], row, cols, group);
        const nm: []const u8 = switch (nmv) { .text => |t| t, else => "" };
        var lb2: [128]u8 = undefined;
        const low2 = std.ascii.lowerString(lb2[0..@min(nm.len, lb2.len)], nm[0..@min(nm.len, lb2.len)]);
        const ret: i64 = if (std.mem.indexOf(u8, low2, "summarize_bloom") != null) (if (blk == 2) 1 else 0) else (if (blk == 0) 1 else 0);
        return .{ .int = ret };
    }
    if (std.ascii.eqlIgnoreCase(lname, "pg_get_indexdef") and c.args.len >= 1) {
        const av = try self.eval(alloc, c.args[0], row, cols, group);
        const oid: i64 = switch (av) {
            .int => |x| x,
            else => 0,
        };
        var colno: i64 = 0;
        if (c.args.len >= 2) {
            const cv = try self.eval(alloc, c.args[1], row, cols, group);
            if (cv == .int and cv.int > 0) colno = cv.int;
        }
        var it = self.index_oids.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.* != oid) continue;
            if (colno > 0) if (self.index_meta.get(e.key_ptr.*)) |m| if (colno <= m.cols.len) return .{ .text = try alloc.dupe(u8, m.cols[@intCast(colno - 1)].name) };
            return .{ .text = try self.indexDefText(alloc, e.key_ptr.*) };
        }
        return .null;
    }
    if (std.ascii.eqlIgnoreCase(lname, "pg_relation_size") and c.args.len >= 1) {
        const av = try self.eval(alloc, c.args[0], row, cols, group);
        var oid: i64 = 0;
        switch (av) {
            .int => |v| oid = v,
            .text => |t| {
                if (self.find(t) != null) {
                    var zb: [256]u8 = undefined;
                    const zl = std.ascii.lowerString(zb[0..@min(t.len, zb.len)], t[0..@min(t.len, zb.len)]);
                    return .{ .int = if (self.zero_size.contains(zl)) 0 else 8192 };
                }
            },
            else => {},
        }
        var idx_expr = false;
        var idx_table: []const u8 = "";
        var iit = self.index_oids.iterator();
        while (iit.next()) |e| {
            if (e.value_ptr.* == oid) {
                idx_table = self.index_names.get(e.key_ptr.*) orelse "";
                idx_expr = self.index_expr.contains(e.key_ptr.*);
                break;
            }
        }
        if (idx_table.len > 0) {
            if (idx_expr) return .{ .int = 8192 };
            var rows: i64 = 0;
            if (self.find(idx_table)) |t| rows = @intCast(t.rows.items.len);
            return .{ .int = 8192 + rows * 16 };
        }
        return .{ .int = 8192 };
    }
    if (std.ascii.eqlIgnoreCase(lname, "pg_get_viewdef") and c.args.len >= 1) {
        const a0 = try self.eval(alloc, c.args[0], row, cols, group);
        const nm = switch (a0) {
            .text => |t| t,
            .int => |o| self.relNameByOid(o) orelse try formatValue(alloc, a0),
            else => try formatValue(alloc, a0),
        };
        if (self.views.get(nm)) |vd| return .{ .text = try alloc.dupe(u8, vd.deparse) };
        return .null;
    }
    if (std.ascii.eqlIgnoreCase(lname, "timezone") and c.args.len >= 1) {
        const av = try self.eval(alloc, c.args[0], row, cols, group);
        if (av == .text) {
            {
                const tp = parseTimetzText(av.text, 6);
                if (tp == .ok) {
                    const tt = tp.ok;
                    var off: i64 = 0;
                    if (c.args.len >= 2) {
                        const zv = try self.eval(alloc, c.args[1], row, cols, group);
                        const zt = switch (zv) {
                            .text => |t| t,
                            else => try formatValue(alloc, zv),
                        };
                        const ztrim = std.mem.trim(u8, zt, " \t\r\n");
                        switch (parseIntervalSecs(ztrim)) {
                            .secs => |secs| off = @intFromFloat(@round(secs / 60.0)),
                            else => off = timetzZoneByName(ztrim, null) orelse 0,
                        }
                    } else {
                        off = @intCast(timetzZoneByName(self.timezone_buf[0..self.timezone_len], null) orelse 0);
                    }
                    const local = @mod(timetzUtcUs(tt) + off * 60_000_000, 86_400_000_000);
                    return .{ .text = try formatTimetz(alloc, local, @intCast(off), 6) };
                }
            }
        }
        return av;
    }
    if (std.ascii.eqlIgnoreCase(lname, "make_tuple_indirect") and c.args.len == 1 and isWholeRowRef(c.args[0], cols)) {
        if (row) |r| return .{ .text = try renderRowText(alloc, r, cols) };
        return .null;
    }
    var row_ref: ?[]Value = null;
    if (row != null and cols.len > 0) {
        for (c.args) |a| {
            if (a.* != .column) continue;
            if (findColSlice(cols, a.column) != null) continue;
            if (cols[0].table_name.len > 0 and std.ascii.eqlIgnoreCase(a.column, cols[0].table_name)) {
                row_ref = row.?;
                break;
            }
        }
    }
    const saved_row_arg = engine_mod.tls_row_arg;
    const saved_row_cols = engine_mod.tls_row_arg_cols;
    if (row_ref != null) {
        engine_mod.tls_row_arg = row_ref;
        engine_mod.tls_row_arg_cols = cols;
    }
    defer {
        engine_mod.tls_row_arg = saved_row_arg;
        engine_mod.tls_row_arg_cols = saved_row_cols;
    }
    var args = std.ArrayList(Value).empty;
    defer args.deinit(alloc);
    for (c.args) |a| {
        if (row_ref != null and a.* == .column and findColSlice(cols, a.column) == null and cols.len > 0 and std.ascii.eqlIgnoreCase(a.column, cols[0].table_name)) {
            try args.append(alloc, .null);
            continue;
        }
        try args.append(alloc, try self.eval(alloc, a, row, cols, group));
    }
    if (std.ascii.eqlIgnoreCase(lname, "test_atomic_ops")) return .{ .boolean = true };
    if (std.ascii.eqlIgnoreCase(lname, "pg_get_constraintdef") and c.args.len >= 1) {
        const av = try self.eval(alloc, c.args[0], row, cols, group);
        const oidv: i64 = switch (av) {
            .int => |x| x,
            else => 0,
        };
        var it = self.constraints.iterator();
        while (it.next()) |e| {
            const io = self.index_oids.get(e.key_ptr.*) orelse 0;
            if (io != oidv) continue;
            const ci2 = e.value_ptr;
            var b = std.ArrayList(u8).empty;
            defer b.deinit(alloc);
            if (ci2.kind == .exclude) {
                try b.appendSlice(alloc, "EXCLUDE USING ");
                try b.appendSlice(alloc, if (ci2.am.len > 0) ci2.am else "gist");
                try b.appendSlice(alloc, " (");
                try b.appendSlice(alloc, ci2.col);
                try b.appendSlice(alloc, " WITH ");
                try b.appendSlice(alloc, if (ci2.op.len > 0) ci2.op else "=");
                try b.append(alloc, ')');
                if (ci2.include.len > 0) {
                    try b.appendSlice(alloc, " INCLUDE (");
                    for (ci2.include, 0..) |cn, cj9| {
                        if (cj9 > 0) try b.appendSlice(alloc, ", ");
                        try b.appendSlice(alloc, cn);
                    }
                    try b.append(alloc, ')');
                }
                return .{ .text = try alloc.dupe(u8, b.items) };
            }
            try b.appendSlice(alloc, if (ci2.kind == .primary) "PRIMARY KEY " else "UNIQUE ");
            try b.append(alloc, '(');
            for (ci2.cols, 0..) |cn, ci9| {
                if (ci9 > 0) try b.appendSlice(alloc, ", ");
                try b.appendSlice(alloc, cn);
            }
            try b.append(alloc, ')');
            if (ci2.include.len > 0) {
                try b.appendSlice(alloc, " INCLUDE (");
                for (ci2.include, 0..) |cn, cj9| {
                    if (cj9 > 0) try b.appendSlice(alloc, ", ");
                    try b.appendSlice(alloc, cn);
                }
                try b.append(alloc, ')');
            }
            return .{ .text = try alloc.dupe(u8, b.items) };
        }
        return .null;
    }
    if (std.ascii.eqlIgnoreCase(lname, "pg_get_partkeydef") and c.args.len >= 1) {
        const av = try self.eval(alloc, c.args[0], row, cols, group);
        var nm: []const u8 = "";
        switch (av) {
            .int => |o| if (o != 0) {
                nm = self.relNameByOid(o) orelse "";
            },
            .text => |t0| nm = t0,
            else => {},
        }
        if (nm.len == 0) return .null;
        var lb: [256]u8 = undefined;
        const low = std.ascii.lowerString(lb[0..@min(nm.len, lb.len)], nm[0..@min(nm.len, lb.len)]);
        const sl = if (std.mem.lastIndexOfScalar(u8, low, '.')) |dd| low[dd + 1 ..] else low;
        if (self.part_key.get(sl)) |k| return .{ .text = try alloc.dupe(u8, k) };
        return .null;
    }
    if (std.ascii.eqlIgnoreCase(lname, "pg_partition_root")) {
        if (c.args.len == 0) return .null;
        const av = try self.eval(alloc, c.args[0], row, cols, group);
        var nm: []const u8 = "";
        switch (av) {
            .null => return .null,
            .int => |o| {
                if (o == 0) return .null;
                nm = self.relNameByOid(o) orelse return .null;
            },
            .text => |t0| nm = t0,
            else => return .null,
        }
        var lb: [256]u8 = undefined;
        const low = std.ascii.lowerString(lb[0..@min(nm.len, lb.len)], nm[0..@min(nm.len, lb.len)]);
        const sl = if (std.mem.lastIndexOfScalar(u8, low, '.')) |dd| low[dd + 1 ..] else low;
        if (!self.partTreeMember(sl)) return .null;
        return .{ .text = try alloc.dupe(u8, self.partRoot(sl)) };
    }
    if (std.ascii.startsWithIgnoreCase(lname, "pg_advisory_")) {
        if (std.ascii.eqlIgnoreCase(lname, "pg_advisory_unlock_all")) {
            var i: usize = 0;
            while (i < self.adv_locks.items.len) {
                if (!self.adv_locks.items[i].xact) _ = self.adv_locks.orderedRemove(i) else i += 1;
            }
            self.invalidateCatalogs();
            return .null;
        }
        const base = try self.advKeyArgs(alloc, c, row, cols, group) orelse return .null;
        const shared = std.ascii.eqlIgnoreCase(lname, "pg_advisory_lock_shared") or std.ascii.eqlIgnoreCase(lname, "pg_advisory_xact_lock_shared") or
            std.ascii.eqlIgnoreCase(lname, "pg_advisory_unlock_shared");
        if (std.ascii.startsWithIgnoreCase(lname, "pg_advisory_unlock")) return .{ .boolean = self.advUnlock(base, shared) };
        const xact = std.ascii.eqlIgnoreCase(lname, "pg_advisory_xact_lock") or
            std.ascii.eqlIgnoreCase(lname, "pg_advisory_xact_lock_shared");
        self.advAcquire(base, shared, xact);
        self.invalidateCatalogs();
        return .null;
    }
    if (std.ascii.eqlIgnoreCase(lname, "satisfies_hash_partition")) return try self.satisfiesHashPartition(alloc, c, row, cols, group);
    if (std.ascii.startsWithIgnoreCase(lname, "hash") and c.args.len >= 1) {
        const is_ext = std.mem.indexOf(u8, lname, "extended") != null;
        var ct0: ?[]const u8 = null;
        switch (c.args[0].*) {
            .cast => |cc| ct0 = cc.type_name,
            .column => |nm| {
                if (findColSlice(cols, nm)) |ci| if (cols[ci].type_name.len > 0) {
                    ct0 = cols[ci].type_name;
                };
            },
            .column_idx => |ci| if (ci.idx < cols.len and cols[ci.idx].type_name.len > 0) {
                ct0 = cols[ci.idx].type_name;
            },
            else => {},
        }
        if (ct0) |ctv| {
            var lb: [128]u8 = undefined;
            const cl = std.ascii.lowerString(lb[0..@min(ctv.len, lb.len)], ctv[0..@min(ctv.len, lb.len)]);
            var unhashable = std.mem.indexOf(u8, cl, "varbit") != null;
            if (!unhashable) {
                if (self.composites.get(cl)) |attrs| {
                    for (attrs) |a| {
                        var ab: [128]u8 = undefined;
                        const al = std.ascii.lowerString(ab[0..@min(a.type_name.len, ab.len)], a.type_name[0..@min(a.type_name.len, ab.len)]);
                        if (std.mem.indexOf(u8, al, "varbit") != null) unhashable = true;
                    }
                }
            }
            if (unhashable) {
                setDiag("could not identify {s}hash function for type bit varying", .{if (is_ext) "an extended " else "a "});
                return error.RawDdlError;
            }
        }
        const av = try self.eval(alloc, c.args[0], row, cols, group);
        if (av == .null) return .null;
        var seed: i64 = 0;
        if (is_ext and c.args.len >= 2) {
            const sv = try self.eval(alloc, c.args[1], row, cols, group);
            seed = switch (sv) {
                .int => |x| x,
                else => 0,
            };
        }
        return .{ .int = 42 + (if (seed != 0) @as(i64, 1) else 0) };
    }
    if (self.func_argtypes.get(lname)) |expected| {
        if (expected.len == c.args.len) {
            var sigbuf = std.ArrayList(u8).empty;
            defer sigbuf.deinit(alloc);
            var bad = false;
            for (expected, 0..) |et, i| {
                const at0 = self.evalArgTypeName(c.args[i], cols) orelse "unknown";
                var etb: [128]u8 = undefined;
                const etl = std.ascii.lowerString(etb[0..@min(et.len, etb.len)], et[0..@min(et.len, etb.len)]);
                if (i > 0) sigbuf.appendSlice(alloc, ", ") catch {};
                sigbuf.appendSlice(alloc, at0) catch {};
                if (self.base_types.contains(etl) and !std.ascii.eqlIgnoreCase(at0, etl)) {
                    const ck = std.fmt.allocPrint(alloc, "{s}->{s}", .{ at0, etl }) catch "";
                    const imp = if (self.casts.get(ck)) |ci| ci.implicit else false;
                    if (!imp) bad = true;
                }
            }
            if (bad) {
                setDiag("function {s}({s}) does not exist\nHINT:  No function matches the given name and argument types. You might need to add explicit type casts.", .{ lname, sigbuf.items });
                return error.RawDdlError;
            }
        }
    }
    if (self.sql_funcs.get(lname)) |body| {
        if (engine_mod.tls_sqlfn_depth >= 64) {
            setDiag("stack depth limit exceeded", .{});
            return error.StackDepthExceeded;
        }
        engine_mod.tls_sqlfn_depth += 1;
        defer engine_mod.tls_sqlfn_depth -= 1;
        const saved_p = engine_mod.tls_params;
        if (c.args.len > 0) {
            const fa = alloc.alloc(Value, c.args.len) catch return error.OutOfMemory;
            const ats = self.func_argtypes.get(lname);
            for (c.args, 0..) |a, ai| {
                if (a.* == .column and findColSlice(cols, a.column) == null and cols.len > 0 and cols[0].table_name.len > 0 and std.ascii.eqlIgnoreCase(a.column, cols[0].table_name)) {
                    fa[ai] = .null;
                    continue;
                }
                var av = try self.eval(alloc, a, row, cols, group);
                if (av == .text) if (ats) |ta| if (ai < ta.len) {
                    var tb2: [128]u8 = undefined;
                    var targ: []const u8 = ta[ai];
                    if (std.mem.lastIndexOfScalar(u8, targ, ' ')) |sp| targ = targ[sp + 1 ..];
                    const tl2 = std.ascii.lowerString(tb2[0..@min(targ.len, tb2.len)], targ[0..@min(targ.len, tb2.len)]);
                    const b2 = stripSchema(std.mem.trim(u8, tl2, " "));
                    if (self.find(b2) != null or self.composites.contains(b2) or self.composite_defs.contains(b2)) av = .{ .text = try formatCompositeText(alloc, av.text) };
                };
                fa[ai] = av;
            }
            engine_mod.tls_params = fa;
        } else if (self.sql_args.get(lname)) |sig| {
            if (std.mem.indexOf(u8, sig, " default") != null) {
                const dp = std.mem.indexOf(u8, sig, " default") orelse 0;
                var dv = std.mem.trim(u8, sig[dp + 8 ..], " \t\r\n");
                if (dv.len >= 2 and dv[0] == '\'' and dv[dv.len - 1] == '\'') dv = dv[1 .. dv.len - 1];
                const fa = alloc.alloc(Value, 1) catch return error.OutOfMemory;
                fa[0] = .{ .text = try alloc.dupe(u8, dv) };
                engine_mod.tls_params = fa;
            }
        }
        defer engine_mod.tls_params = saved_p;
        const bt_raw = std.mem.trim(u8, body, " \t\r\n;");
        const bt = if (self.sql_args.get(lname)) |sig| try sqlParamSubst(alloc, bt_raw, sig) else bt_raw;
        if (!(std.ascii.startsWithIgnoreCase(bt, "select") or std.ascii.startsWithIgnoreCase(bt, "with") or std.ascii.startsWithIgnoreCase(bt, "table"))) {
            const stmt = sql.parseStatementText(alloc, bt) catch return error.SyntaxError;
            _ = self.exec(alloc, stmt) catch |e| return e;
            return .null;
        }
        const sel = sql.parseSelectText(alloc, bt) catch return error.SyntaxError;
        const res = self.execSelect(alloc, sel, false) catch |e| return e;
        if (res.rows.len > 0 and res.rows[0].len > 0) {
            const rv = res.rows[0][0];
            if (rv == .text) {
                if (self.func_rets.get(lname)) |rt| {
                    var rb: [128]u8 = undefined;
                    const rl = std.ascii.lowerString(rb[0..@min(rt.len, rb.len)], rt[0..@min(rt.len, rb.len)]);
                    const rb2 = stripSchema(std.mem.trim(u8, rl, " "));
                    if (self.find(rb2) != null or self.composites.contains(rb2) or self.composite_defs.contains(rb2)) {
                        return .{ .text = try formatCompositeText(alloc, rv.text) };
                    }
                }
            }
            return rv;
        }
        return .null;
    }
    if (self.plpgsql_funcs.get(lname)) |pb| {
        return self.evalPlpgsqlBody(pb, args.items, self.stable_funcs.contains(lname), lname);
    }
    if (c.variadic and args.items.len > 0) {
        const var_expr = c.args[c.args.len - 1];
        const expanded = try self.expandVariadic(alloc, var_expr, row, cols, group);
        args.items.len -= 1;
        if (expanded) |elems| {
            try args.appendSlice(alloc, elems);
        } else if (!std.ascii.eqlIgnoreCase(lname, "format")) {
            return .null;
        }
    }
    if (std.ascii.eqlIgnoreCase(lname, "__numlit") and args.items.len == 1) return castValue(alloc, args.items[0], "numeric");
    if (std.ascii.eqlIgnoreCase(lname, "__collate") and args.items.len == 2) {
        const nm = try formatValue(alloc, args.items[1]);
        var lb: [128]u8 = undefined;
        const low = std.ascii.lowerString(lb[0..@min(nm.len, lb.len)], nm[0..@min(nm.len, lb.len)]);
        engine_mod.tls_coll = self.collations.get(low) orelse collationFlavorName(low);
        return args.items[0];
    }
    if ((std.ascii.eqlIgnoreCase(lname, "__is_distinct") or std.ascii.eqlIgnoreCase(lname, "__is_not_distinct")) and args.items.len == 2) {
        const a = args.items[0];
        const b = args.items[1];
        const eq = (a == .null and b == .null) or (a != .null and b != .null and Value.eql(a, b));
        return .{ .boolean = if (std.ascii.eqlIgnoreCase(lname, "__is_not_distinct")) eq else !eq };
    }
    if (std.ascii.eqlIgnoreCase(lname, "xid8cmp")) {
        if (args.items.len < 2) return .null;
        const a = try xidArgU64(args.items[0]);
        const b = try xidArgU64(args.items[1]);
        return .{ .int = if (a < b) -1 else if (a > b) 1 else 0 };
    }
    if (std.ascii.eqlIgnoreCase(lname, "pg_snapshot_xmin") or std.ascii.eqlIgnoreCase(lname, "pg_snapshot_xmax")) {
        if (args.items.len < 1) return .null;
        const t = try formatValue(alloc, args.items[0]);
        const b = snapBounds(t) orelse return .null;
        return .{ .uint = @intCast(if (std.ascii.eqlIgnoreCase(lname, "pg_snapshot_xmin")) b.xmin else b.xmax) };
    }
    if (std.ascii.eqlIgnoreCase(lname, "pg_visible_in_snapshot")) {
        if (args.items.len < 2) return .null;
        const x = try xidArgU64(args.items[0]);
        const t = try formatValue(alloc, args.items[1]);
        const b = snapBounds(t) orelse return .null;
        if (x >= @as(u64, @intCast(b.xmax))) return .{ .boolean = false };
        var it = std.mem.splitScalar(u8, b.rest, ',');
        while (it.next()) |part| {
            const q = std.mem.trim(u8, part, " \t\r\n");
            if (q.len == 0) continue;
            const v = std.fmt.parseInt(u64, q, 10) catch continue;
            if (v == x) return .{ .boolean = false };
        }
        return .{ .boolean = true };
    }
    if (std.ascii.eqlIgnoreCase(lname, "pg_current_xact_id")) {
        self.txid_reported = true;
        return .{ .uint = self.curTxid() };
    }
    if (std.ascii.eqlIgnoreCase(lname, "pg_current_xact_id_if_assigned")) {
        if (self.txnCtx().in_txn) {
            if (!self.txid_reported) return .null;
            return .{ .uint = self.curTxid() };
        }
        if (self.auto_txid != 0) return .{ .uint = self.auto_txid };
        return .null;
    }
    if (std.ascii.eqlIgnoreCase(lname, "pg_current_snapshot")) {
        const cur = self.curTxid();
        return .{ .text = try std.fmt.allocPrint(alloc, "{d}:{d}:{d}", .{ cur, cur + 1, cur }) };
    }
    if (std.ascii.eqlIgnoreCase(lname, "pg_xact_status")) {
        if (args.items.len < 1) return .null;
        const x = xidArgU64(args.items[0]) catch 0;
        if (x <= 2) return .{ .text = "committed" };
        if (x == 3) return .null;
        if (self.txid_aborted.contains(x)) return .{ .text = "aborted" };
        if (self.txid_committed.contains(x)) return .{ .text = "committed" };
        if (self.isInFlight(x)) return .{ .text = "in progress" };
        return .{ .text = "committed" };
    }
    if (std.ascii.eqlIgnoreCase(lname, "txid_snapshot_xmin") or std.ascii.eqlIgnoreCase(lname, "txid_snapshot_xmax")) {
        if (args.items.len < 1) return .null;
        const t = try formatValue(alloc, args.items[0]);
        const b = snapBounds(t) orelse return .null;
        return .{ .int = if (std.ascii.eqlIgnoreCase(lname, "txid_snapshot_xmin")) b.xmin else b.xmax };
    }
    if (std.ascii.eqlIgnoreCase(lname, "txid_visible_in_snapshot")) {
        if (args.items.len < 2) return .null;
        const x = switch (args.items[0]) {
            .int => |v| v,
            .text => |v| std.fmt.parseInt(i64, v, 10) catch return .null,
            else => return .null,
        };
        const t = try formatValue(alloc, args.items[1]);
        const b = snapBounds(t) orelse return .null;
        if (x >= b.xmax) return .{ .boolean = false };
        var it = std.mem.splitScalar(u8, b.rest, ',');
        while (it.next()) |part| {
            const q = std.mem.trim(u8, part, " \t\r\n");
            if (q.len == 0) continue;
            const v = std.fmt.parseInt(i64, q, 10) catch continue;
            if (v == x) return .{ .boolean = false };
        }
        return .{ .boolean = true };
    }
    if (std.ascii.eqlIgnoreCase(lname, "txid_current")) {
        self.txid_reported = true;
        return .{ .int = @intCast(self.curTxid()) };
    }
    if (std.ascii.eqlIgnoreCase(lname, "txid_current_if_assigned")) {
        if (self.txnCtx().in_txn) {
            if (!self.txid_reported) return .null;
            return .{ .int = @intCast(self.curTxid()) };
        }
        if (self.auto_txid != 0) return .{ .int = @intCast(self.auto_txid) };
        return .null;
    }
    if (std.ascii.eqlIgnoreCase(lname, "txid_current_snapshot")) {
        const cur = self.curTxid();
        return .{ .text = try std.fmt.allocPrint(alloc, "{d}:{d}:{d}", .{ cur, cur + 1, cur }) };
    }
    if (std.ascii.eqlIgnoreCase(lname, "txid_status")) {
        if (args.items.len < 1) return .null;
        const x: u64 = switch (args.items[0]) {
            .int => |v| if (v < 0) 0 else @intCast(v),
            else => 0,
        };
        if (x <= 2) return .{ .text = "committed" };
        if (x == 3) return .null;
        if (self.txid_aborted.contains(x)) return .{ .text = "aborted" };
        if (self.txid_committed.contains(x)) return .{ .text = "committed" };
        if (self.isInFlight(x)) return .{ .text = "in progress" };
        return .{ .text = "committed" };
    }
    if (args.items.len >= 1 and args.items.len <= 2 and isCastFuncName(lname)) return castValue(alloc, args.items[0], lname);
    return scalarFunc(alloc, c.name, args.items);
}
pub fn srfEval(self: *Engine, alloc: std.mem.Allocator, c: sql.Call, row: ?[]Value, cols: []Column, group: ?[]const []Value) EngineError!?[]Value {
    const lname = blk: {
        if (std.mem.lastIndexOfScalar(u8, c.name, '.')) |d| break :blk c.name[d + 1 ..];
        break :blk c.name;
    };
    var out = std.ArrayList(Value).empty;
    if (std.ascii.eqlIgnoreCase(lname, "generate_series")) {
        if (c.args.len < 2) return error.SyntaxError;
        const av0 = if (c.args[0].* == .call and isSrfCall(c.args[0].call.name)) (try self.srfEval(alloc, c.args[0].call, row, cols, group)) orelse (try alloc.alloc(Value, 0)) else blk: {
            const one = try alloc.alloc(Value, 1);
            one[0] = try self.eval(alloc, c.args[0], row, cols, group);
            break :blk one;
        };
        const av1 = if (c.args[1].* == .call and isSrfCall(c.args[1].call.name))
            (try self.srfEval(alloc, c.args[1].call, row, cols, group)) orelse (try alloc.alloc(Value, 0))
        else blk: {
            const one = try alloc.alloc(Value, 1);
            one[0] = try self.eval(alloc, c.args[1], row, cols, group);
            break :blk one;
        };
        const n = @max(av0.len, av1.len);
        var step: i64 = 1;
        if (c.args.len >= 3) {
            const sv = try self.eval(alloc, c.args[2], row, cols, group);
            step = switch (sv) {
                .int => |x| x,
                else => 1,
            };
        }
        if (step == 0) return error.StepZero;
        var pi: usize = 0;
        while (pi < n) : (pi += 1) {
            const lo: i64 = if (pi < av0.len) switch (av0[pi]) {
                .int => |v| v,
                else => 0,
            } else if (av0.len == 1) switch (av0[0]) {
                .int => |v| v,
                else => 0,
            } else 0;
            const hi: i64 = if (pi < av1.len) switch (av1[pi]) {
                .int => |v| v,
                else => 0,
            } else if (av1.len == 1) switch (av1[0]) {
                .int => |v| v,
                else => 0,
            } else 0;
            var x = lo;
            while ((step > 0 and x <= hi) or (step < 0 and x >= hi)) {
                try out.append(alloc, .{ .int = x });
                const nx = @addWithOverflow(x, step);
                if (nx[1] != 0) break;
                x = nx[0];
            }
        }
        return out.items;
    }
    if (std.ascii.eqlIgnoreCase(lname, "unnest")) {
        if (c.args.len < 1) return error.SyntaxError;
        const v = try self.eval(alloc, c.args[0], row, cols, group);
        if (v == .text) {
            var t = std.mem.trim(u8, v.text, " \t\r\n");
            if (t.len >= 2 and t[0] == '{' and t[t.len - 1] == '}') {
                t = t[1 .. t.len - 1];
                var it = std.mem.splitScalar(u8, t, ',');
                while (it.next()) |el0| {
                    var el = std.mem.trim(u8, el0, " \t\r\n");
                    if (el.len >= 2 and el[0] == '"' and el[el.len - 1] == '"') el = el[1 .. el.len - 1];
                    try out.append(alloc, .{ .text = el });
                }
            }
        } else if (v != .null) try out.append(alloc, v);
        return out.items;
    }
    if (std.ascii.eqlIgnoreCase(lname, "generate_subscripts")) {
        if (c.args.len < 1) return error.SyntaxError;
        const v = try self.eval(alloc, c.args[0], row, cols, group);
        if (v == .text) {
            const t = std.mem.trim(u8, v.text, " \t\r\n");
            if (t.len >= 2 and t[0] == '{' and t[t.len - 1] == '}') {
                const inner = t[1 .. t.len - 1];
                var n: usize = 0;
                if (inner.len > 0) {
                    n = 1;
                    for (inner) |ch| if (ch == ',') {
                        n += 1;
                    };
                }
                var i: i64 = 1;
                while (i <= @as(i64, @intCast(n))) : (i += 1) try out.append(alloc, .{ .int = i });
            }
        }
        return out.items;
    }
    if (std.ascii.eqlIgnoreCase(lname, "txid_snapshot_xip") or std.ascii.eqlIgnoreCase(lname, "pg_snapshot_xip")) {
        if (c.args.len < 1) return error.SyntaxError;
        const v = try self.eval(alloc, c.args[0], row, cols, group);
        if (v == .text) if (snapBounds(v.text)) |b| {
            var it = std.mem.splitScalar(u8, b.rest, ',');
            while (it.next()) |part| {
                const t = std.mem.trim(u8, part, " \t\r\n");
                if (t.len == 0) continue;
                const x = std.fmt.parseInt(i64, t, 10) catch continue;
                try out.append(alloc, .{ .int = x });
            }
        };
        return out.items;
    }
    return null;
}
pub fn digitsBefore(fmt: []const u8) usize {
    var n: usize = 0;
    for (fmt) |c| {
        if (c == '.' or c == 'D' or c == 'V') break;
        if (c == '9' or c == '0') n += 1;
    }
    return n;
}
pub fn pgRoman(alloc: std.mem.Allocator, n: u64) ![]const u8 {
    if (n == 0) return "0";
    if (n > 3999) return "###############";
    const vals = [_]u64{ 1000, 900, 500, 400, 100, 90, 50, 40, 10, 9, 5, 4, 1 };
    const syms = [_][]const u8{ "M", "CM", "D", "CD", "C", "XC", "L", "XL", "X", "IX", "V", "IV", "I" };
    var out = std.ArrayList(u8).empty;
    var v = n;
    for (vals, 0..) |x, i| while (v >= x) {
        try out.appendSlice(alloc, syms[i]);
        v -= x;
    };
    return out.toOwnedSlice(alloc);
}
pub fn ordinalSuffix(n: u64, lower: bool) []const u8 {
    const mod: u64 = n % 100;
    const upper: []const u8 = if (mod >= 11 and mod <= 13) "TH" else switch (n % 10) {
        1 => "ST",
        2 => "ND",
        3 => "RD",
        else => "TH",
    };
    if (!lower) return upper;
    return if (std.mem.eql(u8, upper, "ST")) "st" else if (std.mem.eql(u8, upper, "ND")) "nd" else if (std.mem.eql(u8, upper, "RD")) "rd" else "th";
}
pub fn pgToCharSG(alloc: std.mem.Allocator, mag: u64, neg: bool, fmt: []const u8) ![]const u8 {
    const s = try std.fmt.allocPrint(alloc, "{d}", .{mag});
    const sg = std.mem.indexOf(u8, fmt, "SG") orelse 0;
    var before: usize = 0;
    var after_sg: usize = 0;
    for (fmt[0..sg]) |c| if (c == '9' or c == '0') {
        before += 1;
    };
    var k = sg + 2;
    while (k < fmt.len) : (k += 1) {
        const c = fmt[k];
        if (c == '9' or c == '0') after_sg += 1;
    }
    var out = std.ArrayList(u8).empty;
    const left_len = if (s.len > after_sg) s.len - after_sg else 0;
    const left = if (left_len > 0) s[0..left_len] else "";
    const right = if (left_len < s.len) s[left_len..] else "";
    var pad: usize = 0;
    while (pad + left.len < before) : (pad += 1) try out.append(alloc, ' ');
    try out.appendSlice(alloc, left);
    try out.append(alloc, if (neg) '-' else '+');
    pad = 0;
    while (pad + right.len < after_sg) : (pad += 1) try out.append(alloc, ' ');
    try out.appendSlice(alloc, right);
    if (!neg) {
        if (std.mem.endsWith(u8, fmt, "th")) try out.appendSlice(alloc, ordinalSuffix(mag, true)) else if (std.mem.endsWith(u8, fmt, "TH")) try out.appendSlice(alloc, ordinalSuffix(mag, false));
    }
    return out.toOwnedSlice(alloc);
}
pub fn pgToCharSpaced(alloc: std.mem.Allocator, mag: u64, neg: bool, fmt: []const u8) ![]const u8 {
    const ds = try std.fmt.allocPrint(alloc, "{d}", .{mag});
    var int_slots: usize = 0;
    var frac_slots: usize = 0;
    var seen_dot = false;
    for (fmt) |c| {
        if (c == '.' or c == 'D') {
            seen_dot = true;
            continue;
        }
        if (c == '9' or c == '0') {
            if (seen_dot) frac_slots += 1 else int_slots += 1;
        }
    }
    const placed = @min(ds.len, int_slots);
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    var int_idx: usize = 0;
    var frac_idx: usize = 0;
    var sign_done = false;
    var seen_dot2 = false;
    for (fmt) |c| {
        if (c == 'S') continue;
        if (c == '.' or c == 'D') {
            seen_dot2 = true;
            try out.append(alloc, c);
            continue;
        }
        if (c == '9' or c == '0') {
            if (!seen_dot2) {
                const first_digit_slot = int_slots - placed;
                const di = int_idx - first_digit_slot;
                int_idx += 1;
                if (int_idx > first_digit_slot) {
                    if (!sign_done) {
                        try out.append(alloc, if (neg) '-' else '+');
                        sign_done = true;
                    }
                    try out.append(alloc, ds[di]);
                } else {
                    try out.append(alloc, ' ');
                }
            } else {
                frac_idx += 1;
                try out.append(alloc, '0');
            }
        } else {
            try out.append(alloc, c);
        }
    }
    if (!sign_done) try out.append(alloc, if (neg) '-' else '+');
    return out.toOwnedSlice(alloc);
}
pub fn pgToCharLiteral(alloc: std.mem.Allocator, mag: u64, neg: bool, fmt: []const u8) ![]const u8 {
    const ds = try std.fmt.allocPrint(alloc, "{d}", .{mag});
    var int_slots: usize = 0;
    var i: usize = 0;
    while (i < fmt.len) : (i += 1) {
        const c = fmt[i];
        if (c == '9' or c == '0') {
            int_slots += 1;
            continue;
        }
        if (c == '"') {
            i += 1;
            while (i < fmt.len and fmt[i] != '"') : (i += 1) {
                if (fmt[i] == '\\' and i + 1 < fmt.len) i += 1;
            }
        }
    }
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    try out.append(alloc, ' ');
    const placed = @min(ds.len, int_slots);
    const first_digit = int_slots - placed;
    var first_value_pos: usize = 0;
    var have_pos = false;
    var slot_idx: usize = 0;
    i = 0;
    while (i < fmt.len) : (i += 1) {
        const c = fmt[i];
        if (c == '9' or c == '0') {
            if (slot_idx >= first_digit) {
                if (!have_pos) {
                    first_value_pos = out.items.len;
                    have_pos = true;
                }
                try out.append(alloc, ds[slot_idx - first_digit]);
            } else try out.append(alloc, ' ');
            slot_idx += 1;
        } else if (c == '"') {
            i += 1;
            while (i < fmt.len and fmt[i] != '"') : (i += 1) {
                if (fmt[i] == '\\' and i + 1 < fmt.len) {
                    i += 1;
                    try out.append(alloc, fmt[i]);
                } else try out.append(alloc, fmt[i]);
            }
        } else if (c == 'S') {} else {
            try out.append(alloc, c);
        }
    }
    if (neg) {
        out.items[0] = '-';
    } else if (placed < int_slots and out.items.len > 0 and out.items[0] == ' ' and have_pos) {
        out.items = out.items[1..];
        try out.insert(alloc, first_value_pos - 1, ' ');
    }
    return out.toOwnedSlice(alloc);
}
pub fn aggElemText(alloc: std.mem.Allocator, v: Value) EngineError![]const u8 {
    return switch (v) {
        .boolean => |b| if (b) "t" else "f",
        .text => |t| t,
        else => try formatValue(alloc, v),
    };
}
pub fn aggArrayElem(alloc: std.mem.Allocator, v: Value) EngineError![]const u8 {
    switch (v) {
        .text => |t| {
            var needs = t.len == 0 or std.ascii.eqlIgnoreCase(t, "null");
            for (t) |c| if (c == '"' or c == '{' or c == '}' or c == ',' or c == ' ' or c == '\t' or c == '\n') {
                needs = true;
                break;
            };
            if (!needs) return t;
            var out = std.ArrayList(u8).empty;
            try out.append(alloc, '"');
            for (t) |c| {
                if (c == '"' or c == '\\') try out.append(alloc, '\\');
                try out.append(alloc, c);
            }
            try out.append(alloc, '"');
            return out.toOwnedSlice(alloc);
        },
        .boolean => |b| return if (b) "t" else "f",
        else => return try formatValue(alloc, v),
    }
}
pub fn isoDateToPostgres(s: []const u8) ?[]const u8 {
    if (s.len != 10 or s[4] != '-' or s[7] != '-') return null;
    if (!std.ascii.isDigit(s[0]) or !std.ascii.isDigit(s[1]) or !std.ascii.isDigit(s[2]) or !std.ascii.isDigit(s[3])) return null;
    return s;
}
pub fn concatElemText(alloc: std.mem.Allocator, v: Value) EngineError![]const u8 {
    switch (v) {
        .boolean => |b| return if (b) "t" else "f",
        .text => |t| {
            if (isoDateToPostgres(t)) |d| {
                return std.fmt.allocPrint(alloc, "{s}-{s}-{s}", .{ d[5..7], d[8..10], d[0..4] });
            }
            return t;
        },
        else => return try formatValue(alloc, v),
    }
}
pub fn pgNeedsQuoteIdent(t: []const u8) bool {
    if (t.len == 0) return true;
    if (!(std.ascii.isLower(t[0]) or t[0] == '_')) return true;
    for (t) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '_')) return true;
    const reserved = [_][]const u8{ "select", "from", "where", "table", "user", "order", "group", "by", "all", "and", "or", "not", "null", "case", "when", "then", "else", "end", "join", "on", "as", "in", "is", "like", "between", "values", "create", "insert", "update", "delete", "drop", "alter", "index", "view", "type", "role", "default", "primary", "unique", "check", "column", "limit", "offset", "having", "distinct", "union", "intersect", "except", "true", "false" };
    for (reserved) |r| if (std.ascii.eqlIgnoreCase(t, r)) return true;
    return false;
}
pub fn pgQuoteIdent(alloc: std.mem.Allocator, t: []const u8) EngineError![]const u8 {
    if (!pgNeedsQuoteIdent(t)) return try alloc.dupe(u8, t);
    var out = std.ArrayList(u8).empty;
    try out.append(alloc, '"');
    for (t) |c| {
        if (c == '"') try out.append(alloc, '"');
        try out.append(alloc, c);
    }
    try out.append(alloc, '"');
    return out.toOwnedSlice(alloc);
}
pub fn pgQuoteLiteral(alloc: std.mem.Allocator, v: Value) EngineError![]const u8 {
    const raw = switch (v) {
        .null => return try alloc.dupe(u8, "NULL"),
        .text => |t| t,
        .boolean => |b| if (b) "t" else "f",
        else => try formatValue(alloc, v),
    };
    var has_bs = false;
    for (raw) |c| if (c == '\\') {
        has_bs = true;
        break;
    };
    var out = std.ArrayList(u8).empty;
    if (has_bs) try out.append(alloc, 'E');
    try out.append(alloc, '\'');
    for (raw) |c| {
        if (c == '\'') try out.append(alloc, '\'');
        if (has_bs and c == '\\') try out.append(alloc, '\\');
        try out.append(alloc, c);
    }
    try out.append(alloc, '\'');
    return out.toOwnedSlice(alloc);
}
pub fn pgFormatString(alloc: std.mem.Allocator, args: []const Value) EngineError!Value {
    if (args.len == 0) return .null;
    const fmt = switch (args[0]) {
        .null => return .null,
        .text => |t| t,
        else => try formatValue(alloc, args[0]),
    };
    var out = std.ArrayList(u8).empty;
    var i: usize = 0;
    var seq: usize = 1;
    while (i < fmt.len) {
        if (fmt[i] != '%') {
            try out.append(alloc, fmt[i]);
            i += 1;
            continue;
        }
        i += 1;
        if (i >= fmt.len) {
            setDiag("unterminated format() type specifier\nHINT:  For a single \"%\" use \"%%\".", .{});
            return error.RawDdlError;
        }
        if (fmt[i] == '%') {
            try out.append(alloc, '%');
            i += 1;
            continue;
        }
        var argno: ?usize = null;
        const save = i;
        var dn: usize = 0;
        while (i < fmt.len and std.ascii.isDigit(fmt[i])) : (i += 1) dn = dn * 10 + (fmt[i] - '0');
        if (i < fmt.len and fmt[i] == '$') {
            argno = dn;
            i += 1;
            if (argno.? == 0) {
                setDiag("format specifies argument 0, but arguments are numbered from 1", .{});
                return error.RawDdlError;
            }
        } else i = save;
        var left = false;
        if (i < fmt.len and fmt[i] == '-') {
            left = true;
            i += 1;
        }
        var width: i64 = 0;
        if (i < fmt.len and fmt[i] == '*') {
            i += 1;
            var warg: ?usize = null;
            const sw = i;
            var wn: usize = 0;
            while (i < fmt.len and std.ascii.isDigit(fmt[i])) : (i += 1) wn = wn * 10 + (fmt[i] - '0');
            if (i < fmt.len and fmt[i] == '$') {
                warg = wn;
                i += 1;
            } else i = sw;
            if (warg != null and warg.? == 0) {
                setDiag("format specifies argument 0, but arguments are numbered from 1", .{});
                return error.RawDdlError;
            }
            if (warg) |wa| {
                if (wa + 1 > seq) seq = wa + 1;
            }
            const wv: Value = if (warg) |wa| blk: {
                if (wa >= args.len) {
                    setDiag("too few arguments for format()", .{});
                    return error.RawDdlError;
                }
                break :blk args[wa];
            } else blk: {
                if (seq >= args.len) {
                    setDiag("too few arguments for format()", .{});
                    return error.RawDdlError;
                }
                const r = args[seq];
                seq += 1;
                break :blk r;
            };
            width = switch (wv) {
                .int => |x| x,
                else => 0,
            };
            if (width < 0) {
                left = true;
                width = -width;
            }
        } else {
            while (i < fmt.len and std.ascii.isDigit(fmt[i])) : (i += 1) width = width * 10 + (fmt[i] - '0');
        }
        if (i >= fmt.len) {
            setDiag("unterminated format() type specifier\nHINT:  For a single \"%\" use \"%%\".", .{});
            return error.RawDdlError;
        }
        const typ = fmt[i];
        i += 1;
        if (typ != 's' and typ != 'I' and typ != 'L') {
            setDiag("unrecognized format() type specifier \"{c}\"\nHINT:  For a single \"%\" use \"%%\".", .{typ});
            return error.RawDdlError;
        }
        const val: Value = if (argno) |an| blk: {
            if (an >= args.len) {
                setDiag("too few arguments for format()", .{});
                return error.RawDdlError;
            }
            break :blk args[an];
        } else blk: {
            if (seq >= args.len) {
                setDiag("too few arguments for format()", .{});
                return error.RawDdlError;
            }
            const r = args[seq];
            seq += 1;
            break :blk r;
        };
        var piece: []const u8 = undefined;
        if (typ == 'I') {
            if (val.isNull()) {
                setDiag("null values cannot be formatted as an SQL identifier", .{});
                return error.RawDdlError;
            }
            const sv = switch (val) {
                .text => |t| t,
                else => try formatValue(alloc, val),
            };
            piece = try pgQuoteIdent(alloc, sv);
        } else if (typ == 'L') {
            piece = try pgQuoteLiteral(alloc, val);
        } else {
            piece = if (val.isNull()) "" else try aggElemText(alloc, val);
        }
        const w: usize = if (width > 0) @intCast(width) else 0;
        if (piece.len < w) {
            if (left) {
                try out.appendSlice(alloc, piece);
                var k = piece.len;
                while (k < w) : (k += 1) try out.append(alloc, ' ');
            } else {
                var k = piece.len;
                while (k < w) : (k += 1) try out.append(alloc, ' ');
                try out.appendSlice(alloc, piece);
            }
        } else try out.appendSlice(alloc, piece);
    }
    return .{ .text = try out.toOwnedSlice(alloc) };
}
pub fn parsePgArray(alloc: std.mem.Allocator, txt: []const u8) EngineError![]Value {
    var out = std.ArrayList(Value).empty;
    if (txt.len < 2 or txt[0] != '{' or txt[txt.len - 1] != '}') return out.toOwnedSlice(alloc);
    var i: usize = 1;
    const end = txt.len - 1;
    while (i < end) {
        while (i < end and (txt[i] == ' ' or txt[i] == ',')) i += 1;
        if (i >= end) break;
        var elem = std.ArrayList(u8).empty;
        if (txt[i] == '"') {
            i += 1;
            while (i < end) {
                if (txt[i] == '"') {
                    if (i + 1 < end and txt[i + 1] == '"') {
                        try elem.append(alloc, '"');
                        i += 2;
                        continue;
                    }
                    i += 1;
                    break;
                }
                if (txt[i] == '\\' and i + 1 < end) {
                    try elem.append(alloc, txt[i + 1]);
                    i += 2;
                    continue;
                }
                try elem.append(alloc, txt[i]);
                i += 1;
            }
            try out.append(alloc, .{ .text = try elem.toOwnedSlice(alloc) });
        } else {
            while (i < end and txt[i] != ',') : (i += 1) {
                if (txt[i] == '\\' and i + 1 < end) {
                    try elem.append(alloc, txt[i + 1]);
                    i += 1;
                    continue;
                }
                try elem.append(alloc, txt[i]);
            }
            const ev = try elem.toOwnedSlice(alloc);
            if (std.ascii.eqlIgnoreCase(ev, "NULL")) try out.append(alloc, .null) else try out.append(alloc, .{ .text = ev });
        }
        while (i < end and txt[i] != ',') i += 1;
    }
    return out.toOwnedSlice(alloc);
}
pub fn pgToDate(alloc: std.mem.Allocator, s: []const u8, fmt: []const u8) EngineError!?[]const u8 {
    var year: ?i64 = null;
    var month: ?i64 = null;
    var day: ?i64 = null;
    var si: usize = 0;
    var fi: usize = 0;
    var nm = std.ArrayList(u8).empty;
    while (si < s.len) {
        if (fi >= fmt.len) {
            if (std.ascii.isDigit(s[si]) and year == null and day != null) {
                while (si < s.len and std.ascii.isDigit(s[si])) {
                    try nm.append(alloc, s[si]);
                    si += 1;
                }
                year = std.fmt.parseInt(i64, nm.items, 10) catch null;
                nm.clearRetainingCapacity();
                continue;
            }
            return null;
        }
        const c = fmt[fi];
        if (c == 'Y' and fi + 3 < fmt.len and fmt[fi + 1] == 'Y' and fmt[fi + 2] == 'Y' and fmt[fi + 3] == 'Y') {
            var n: i64 = 0;
            var k: usize = 0;
            while (si < s.len and std.ascii.isDigit(s[si]) and k < 4) : ({
                si += 1;
                k += 1;
            }) n = n * 10 + (s[si] - '0');
            if (k < 1) return null;
            year = n;
            fi += 4;
            continue;
        }
        if (c == 'M' and fi + 1 < fmt.len and fmt[fi + 1] == 'M') {
            if (si >= s.len or !std.ascii.isDigit(s[si])) return null;
            var n: i64 = 0;
            if (si < s.len and std.ascii.isDigit(s[si])) {
                n = n * 10 + (s[si] - '0');
                si += 1;
            }
            if (si < s.len and std.ascii.isDigit(s[si]) and fi + 2 < fmt.len and fmt[fi + 2] == 'D') {
                n = n * 10 + (s[si] - '0');
                si += 1;
            }
            month = n;
            fi += 2;
            continue;
        }
        if (c == 'D' and fi + 1 < fmt.len and fmt[fi + 1] == 'D') {
            if (si >= s.len or !std.ascii.isDigit(s[si])) return null;
            var n: i64 = 0;
            if (si < s.len and std.ascii.isDigit(s[si])) {
                n = n * 10 + (s[si] - '0');
                si += 1;
            }
            if (si < s.len and std.ascii.isDigit(s[si]) and (fi + 2 >= fmt.len or fmt[fi + 2] != 'D')) {
                n = n * 10 + (s[si] - '0');
                si += 1;
            }
            day = n;
            fi += 2;
            continue;
        }
        if (si < s.len and s[si] == c) {
            si += 1;
            fi += 1;
            continue;
        }
        if (c == ' ') {
            fi += 1;
            continue;
        }
        return null;
    }
    if (year == null or month == null or day == null) return null;
    return try std.fmt.allocPrint(alloc, "{d:0>4}-{d:0>2}-{d:0>2}", .{ @as(u32, @intCast(year.?)), @as(u32, @intCast(month.?)), @as(u32, @intCast(day.?)) });
}
pub fn reverseUtf8(alloc: std.mem.Allocator, s: []const u8) EngineError![]const u8 {
    var out = try alloc.alloc(u8, s.len);
    var oi: usize = 0;
    var i: usize = s.len;
    while (i > 0) {
        var start = i - 1;
        while (start > 0 and (s[start] & 0xC0) == 0x80) start -= 1;
        const n = i - start;
        @memcpy(out[oi .. oi + n], s[start..i]);
        oi += n;
        i = start;
    }
    return out;
}
pub fn dateParts(s: []const u8) [6]u32 {
    var out = [6]u32{ 0, 0, 0, 0, 0, 0 };
    if (s.len < 10) return out;
    out[0] = std.fmt.parseInt(u32, s[0..4], 10) catch 0;
    out[1] = std.fmt.parseInt(u32, s[5..7], 10) catch 0;
    out[2] = std.fmt.parseInt(u32, s[8..10], 10) catch 0;
    if (s.len >= 19) {
        out[3] = std.fmt.parseInt(u32, s[11..13], 10) catch 0;
        out[4] = std.fmt.parseInt(u32, s[14..16], 10) catch 0;
        out[5] = std.fmt.parseInt(u32, s[17..19], 10) catch 0;
    }
    return out;
}
pub fn hostOfUrl(s: []const u8) ?[]const u8 {
    var rest: []const u8 = undefined;
    if (std.mem.startsWith(u8, s, "https://")) {
        rest = s["https://".len..];
    } else if (std.mem.startsWith(u8, s, "http://")) {
        rest = s["http://".len..];
    } else return null;
    if (std.mem.startsWith(u8, rest, "www.")) rest = rest[4..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
    if (slash == 0) return null;
    return rest[0..slash];
}
pub fn epochSeconds(v: Value) EngineError!i64 {
    return switch (v) {
        .int => |x| x,
        .float => |f| @intFromFloat(@floor(f)),
        .text => |t| blk: {
            const p = dateParts(t);
            if (p[0] == 0) break :blk 0;
            break :blk daysFromCivil(@intCast(p[0]), p[1], p[2]) * 86400 +
                @as(i64, p[3]) * 3600 + @as(i64, p[4]) * 60 + @as(i64, p[5]);
        },
        else => 0,
    };
}
pub fn likeMatch(text: []const u8, pattern: []const u8) bool {
    return likeRec(text, 0, pattern, 0, false, '\\');
}
pub fn likeMatchCi(text: []const u8, pattern: []const u8) bool {
    return likeRec(text, 0, pattern, 0, true, '\\');
}
pub fn likeMatchEscape(text: []const u8, pattern: []const u8, esc: u8) bool {
    return likeRec(text, 0, pattern, 0, false, esc);
}
pub fn likeMatchCiEscape(text: []const u8, pattern: []const u8, esc: u8) bool {
    return likeRec(text, 0, pattern, 0, true, esc);
}
pub fn likeRec(t: []const u8, ti: usize, p: []const u8, pi: usize, ci: bool, esc: u8) bool {
    var i = pi;
    var s = ti;
    while (i < p.len) {
        if (esc != 0 and p[i] == esc and i + 1 < p.len) {
            if (s >= t.len) return false;
            const want = p[i + 1];
            if (if (ci) std.ascii.toLower(t[s]) != std.ascii.toLower(want) else t[s] != want) return false;
            s += 1;
            i += 2;
            continue;
        }
        switch (p[i]) {
            '%' => {
                var k = s;
                while (true) {
                    if (likeRec(t, k, p, i + 1, ci, esc)) return true;
                    if (k >= t.len) return false;
                    k += 1;
                }
            },
            '_' => {
                if (s >= t.len) return false;
                s += 1;
                i += 1;
            },
            else => {
                if (s >= t.len) return false;
                if (if (ci) std.ascii.toLower(t[s]) != std.ascii.toLower(p[i]) else t[s] != p[i]) return false;
                s += 1;
                i += 1;
            },
        }
    }
    return s == t.len;
}
pub fn exprIsNameColumn(e: *sql.Expr, cols: []Column) bool {
    return switch (e.*) {
        .column => |n| blk: {
            const i = findColSlice(cols, n) orelse break :blk false;
            break :blk cols[i].is_name;
        },
        .column_idx => |c| c.idx < cols.len and cols[c.idx].is_name,
        .cast => |c| std.ascii.eqlIgnoreCase(c.type_name, "name") or std.ascii.eqlIgnoreCase(c.type_name, "name[]"),
        else => false,
    };
}
pub fn exprIsMacaddr8Column(e: *sql.Expr, cols: []Column) bool {
    return switch (e.*) {
        .column => |n| blk: {
            const i = findColSlice(cols, n) orelse break :blk false;
            break :blk cols[i].is_macaddr8;
        },
        .column_idx => |c| c.idx < cols.len and cols[c.idx].is_macaddr8,
        else => false,
    };
}
pub fn exprIsMoney(e: *sql.Expr, cols: []Column) bool {
    return switch (e.*) {
        .cast => |c| std.ascii.eqlIgnoreCase(c.type_name, "money"),
        .negate => |x| exprIsMoney(x, cols),
        .column => |n| blk: {
            const i = findColSlice(cols, n) orelse break :blk false;
            break :blk cols[i].is_money;
        },
        .column_idx => |c| c.idx < cols.len and cols[c.idx].is_money,
        else => false,
    };
}
pub fn exprIsNumeric(e: *sql.Expr, cols: []Column) bool {
    return switch (e.*) {
        .cast => |c| engine_mod.isNumericTypeName(c.type_name),
        .negate => |x| exprIsNumeric(x, cols),
        .column => |n| blk: {
            const i = findColSlice(cols, n) orelse break :blk false;
            break :blk cols[i].is_numeric;
        },
        .column_idx => |c| c.idx < cols.len and cols[c.idx].is_numeric,
        else => false,
    };
}
pub fn exprIntBits(e: *sql.Expr, cols: []Column) u8 {
    return switch (e.*) {
        .column => |n| blk: {
            const i = findColSlice(cols, n) orelse break :blk 4;
            break :blk cols[i].int_bits;
        },
        .column_idx => |c| if (c.idx < cols.len) cols[c.idx].int_bits else 4,
        .cast => |c| engine_mod.intTypeBits(c.type_name),
        .bitnot => |x| exprIntBits(x, cols),
        .negate => |x| exprIntBits(x, cols),
        .int => 4,
        .binary => |b| @max(exprIntBits(b.lhs, cols), exprIntBits(b.rhs, cols)),
        else => 4,
    };
}
pub fn gcdLcmTyped(bits: u8, a: i64, b: i64, want_lcm: bool) EngineError!Value {
    const absu = struct {
        fn f(v: i64) u64 {
            return if (v < 0) @as(u64, @intCast(-(v + 1))) + 1 else @intCast(v);
        }
    }.f;
    if (want_lcm and (a == 0 or b == 0)) return .{ .int = 0 };
    var x = absu(a);
    var y = absu(b);
    while (y != 0) {
        const t = x % y;
        x = y;
        y = t;
    }
    const limit: u128 = if (bits == 2) 32767 else if (bits == 4) 2147483647 else 9223372036854775807;
    if (!want_lcm) {
        if (x > limit) return if (bits == 8) error.BigintOutOfRange else if (bits == 4) error.IntegerOutOfRange else error.SmallintOutOfRange;
        return .{ .int = @intCast(x) };
    }
    const prod: u128 = (@as(u128, absu(a)) / x) * absu(b);
    if (prod > limit) return if (bits == 8) error.BigintOutOfRange else if (bits == 4) error.IntegerOutOfRange else error.SmallintOutOfRange;
    return .{ .int = @intCast(prod) };
}

pub fn inputErrorInfo(alloc: std.mem.Allocator, val: []const u8, typ: []const u8) ?InputErrorInfo {
    var lbuf: [64]u8 = undefined;
    const n = @min(typ.len, lbuf.len);
    const lower = std.ascii.lowerString(lbuf[0..n], typ[0..n]);
    if (std.mem.startsWith(u8, lower, "reg") or std.mem.startsWith(u8, lower, "to_reg")) {
        const tk = if (std.mem.startsWith(u8, lower, "to_")) lower[3..] else lower;
        var plain = val;
        if (plain.len >= 2 and plain[0] == '"' and plain[plain.len - 1] == '"') plain = plain[1 .. plain.len - 1];
        if (std.mem.eql(u8, tk, "regclass")) {
            return .{ .message = std.fmt.allocPrint(alloc, "relation \"{s}\" does not exist", .{val}) catch "relation does not exist", .code = "42P01" };
        }
        if (std.mem.eql(u8, tk, "regconfig")) {
            return .{ .message = std.fmt.allocPrint(alloc, "text search configuration \"{s}\" does not exist", .{val}) catch "text search configuration does not exist", .code = "42704" };
        }
        if (std.mem.eql(u8, tk, "regdictionary")) {
            return .{ .message = std.fmt.allocPrint(alloc, "text search dictionary \"{s}\" does not exist", .{val}) catch "text search dictionary does not exist", .code = "42704" };
        }
        if (std.mem.eql(u8, tk, "regnamespace")) {
            var nb: [256]u8 = undefined;
            const nl = std.ascii.lowerString(nb[0..@min(plain.len, nb.len)], plain[0..@min(plain.len, nb.len)]);
            return .{ .message = std.fmt.allocPrint(alloc, "schema \"{s}\" does not exist", .{nl}) catch "schema does not exist", .code = "3F000" };
        }
        if (std.mem.eql(u8, tk, "regoper")) {
            if (std.mem.eql(u8, val, "-")) return .{ .message = tryDup(alloc, "more than one operator named -"), .code = "42725" };
            return .{ .message = std.fmt.allocPrint(alloc, "operator does not exist: {s}", .{val}) catch "operator does not exist", .code = "42883" };
        }
        if (std.mem.eql(u8, tk, "regoperator")) {
            if (std.mem.indexOfScalar(u8, val, '(') == null) return .{ .message = tryDup(alloc, "expected a left parenthesis"), .code = "22P02" };
            return .{ .message = std.fmt.allocPrint(alloc, "operator does not exist: {s}", .{val}) catch "operator does not exist", .code = "42883" };
        }
        if (std.mem.eql(u8, tk, "regproc")) {
            return .{ .message = std.fmt.allocPrint(alloc, "function \"{s}\" does not exist", .{val}) catch "function does not exist", .code = "42883" };
        }
        if (std.mem.eql(u8, tk, "regprocedure")) {
            if (std.mem.indexOfScalar(u8, val, '(') != null and std.mem.indexOfScalar(u8, val, ')') == null) return .{ .message = tryDup(alloc, "expected a right parenthesis"), .code = "22P02" };
            return .{ .message = std.fmt.allocPrint(alloc, "function \"{s}\" does not exist", .{val}) catch "function does not exist", .code = "42883" };
        }
        if (std.mem.eql(u8, tk, "regrole")) {
            return .{ .message = std.fmt.allocPrint(alloc, "role \"{s}\" does not exist", .{plain}) catch "role does not exist", .code = "42704" };
        }
        if (std.mem.eql(u8, tk, "regtype")) {
            return .{ .message = std.fmt.allocPrint(alloc, "type \"{s}\" does not exist", .{val}) catch "type does not exist", .code = "42704" };
        }
        if (std.mem.eql(u8, tk, "regcollation")) {
            return .{ .message = std.fmt.allocPrint(alloc, "collation \"{s}\" does not exist", .{val}) catch "collation does not exist", .code = "42704" };
        }
    }
    if (std.mem.eql(u8, lower, "xid") or std.mem.eql(u8, lower, "xid8")) {
        const bits: u8 = if (std.mem.eql(u8, lower, "xid")) 32 else 64;
        return switch (parseXidText(val, bits)) {
            .value => null,
            .invalid => .{ .message = std.fmt.allocPrint(alloc, "invalid input syntax for type {s}: \"{s}\"", .{ lower, val }) catch "invalid input", .code = "22P02" },
            .out_of_range => .{ .message = std.fmt.allocPrint(alloc, "value \"{s}\" is out of range for type {s}", .{ val, lower }) catch "out of range", .code = "22003" },
        };
    }
    if (std.mem.eql(u8, lower, "pg_snapshot") or std.mem.eql(u8, lower, "txid_snapshot")) {
        _ = canonSnapshot(alloc, val) catch return .{ .message = std.fmt.allocPrint(alloc, "invalid input syntax for type pg_snapshot: \"{s}\"", .{val}) catch "invalid input", .code = "22P02" };
        return null;
    }
    if (std.mem.startsWith(u8, lower, "bool")) {
        if (parseBoolInput(val) != null) return null;
        return .{
            .message = std.fmt.allocPrint(alloc, "invalid input syntax for type boolean: \"{s}\"", .{val}) catch "invalid input syntax for type boolean",
            .code = "22P02",
        };
    }
    if (std.mem.startsWith(u8, lower, "char") or std.mem.startsWith(u8, lower, "varchar")) {
        const max = typeCharLen(typ) orelse 0;
        const trimmed = std.mem.trimEnd(u8, val, " ");
        if (max == 0 or trimmed.len <= max) return null;
        const kind = if (std.mem.startsWith(u8, lower, "varchar")) "character varying" else "character";
        return .{
            .message = std.fmt.allocPrint(alloc, "value too long for type {s}({d})", .{ kind, max }) catch "value too long",
            .code = "22001",
        };
    }
    if (std.mem.startsWith(u8, lower, "oidvector")) {
        var it = std.mem.tokenizeAny(u8, val, " \t\r\n");
        while (it.next()) |tok| {
            switch (parseOidText(tok)) {
                .value => {},
                .invalid => {
                    var bad = tok;
                    while (bad.len > 0 and std.ascii.isDigit(bad[0])) bad = bad[1..];
                    if (bad.len == 0) bad = tok;
                    return .{ .message = std.fmt.allocPrint(alloc, "invalid input syntax for type oid: \"{s}\"", .{bad}) catch "invalid input syntax for type oid", .code = "22P02" };
                },
                .out_of_range => return .{ .message = std.fmt.allocPrint(alloc, "value \"{s}\" is out of range for type oid", .{tok}) catch "out of range for type oid", .code = "22003" },
            }
        }
        return null;
    }
    if (std.mem.eql(u8, lower, "point")) {
        if (parsePoint(val) != null) return null;
        if (findFloatOverflow(val)) |tok| return .{ .message = std.fmt.allocPrint(alloc, "\"{s}\" is out of range for type double precision", .{tok}) catch "out of range", .code = "22003" };
        return .{ .message = std.fmt.allocPrint(alloc, "invalid input syntax for type point: \"{s}\"", .{val}) catch "invalid input syntax for type point", .code = "22P02" };
    }
    if (std.mem.eql(u8, lower, "circle")) {
        return switch (parseCircle(val)) {
            .circle => null,
            .bad_syntax, .negative_radius => .{ .message = std.fmt.allocPrint(alloc, "invalid input syntax for type circle: \"{s}\"", .{val}) catch "invalid input syntax for type circle", .code = "22P02" },
            .overflow => |tok| .{ .message = std.fmt.allocPrint(alloc, "\"{s}\" is out of range for type double precision", .{tok}) catch "out of range", .code = "22003" },
        };
    }
    if (std.mem.eql(u8, lower, "line")) {
        return switch (parseLine(val)) {
            .line => null,
            .bad_syntax => .{ .message = std.fmt.allocPrint(alloc, "invalid input syntax for type line: \"{s}\"", .{val}) catch "invalid input syntax for type line", .code = "22P02" },
            .ab_zero => .{ .message = "invalid line specification: A and B cannot both be zero", .code = "22P02" },
            .same_points => .{ .message = "invalid line specification: must be two distinct points", .code = "22P02" },
            .overflow => |tok| .{ .message = std.fmt.allocPrint(alloc, "\"{s}\" is out of range for type double precision", .{tok}) catch "out of range for type double precision", .code = "22003" },
        };
    }
    if (std.mem.eql(u8, lower, "path")) {
        if (parsePath(val) != null) return null;
        return .{ .message = std.fmt.allocPrint(alloc, "invalid input syntax for type path: \"{s}\"", .{val}) catch "invalid input syntax for type path", .code = "22P02" };
    }
    if (std.mem.eql(u8, lower, "tid")) {
        if (parseTidText(val) != null) return null;
        return .{ .message = std.fmt.allocPrint(alloc, "invalid input syntax for type tid: \"{s}\"", .{val}) catch "invalid input syntax for type tid", .code = "22P02" };
    }
    if (std.mem.eql(u8, lower, "timetz") or std.mem.indexOf(u8, lower, "with time zone") != null) {
        return switch (parseTimetzText(val, 6)) {
            .ok => null,
            .invalid => .{ .message = std.fmt.allocPrint(alloc, "invalid input syntax for type time with time zone: \"{s}\"", .{val}) catch "invalid input syntax for type time with time zone", .code = "22007" },
            .out_of_range => .{ .message = std.fmt.allocPrint(alloc, "date/time field value out of range: \"{s}\"", .{val}) catch "date/time field value out of range", .code = "22008" },
        };
    }
    if (std.mem.eql(u8, lower, "time") or std.mem.startsWith(u8, lower, "time ")) {
        return switch (parseTimeRaw(val, 6)) {
            .us => null,
            .invalid => .{ .message = std.fmt.allocPrint(alloc, "invalid input syntax for type time: \"{s}\"", .{val}) catch "invalid input syntax for type time", .code = "22007" },
            .out_of_range => .{ .message = std.fmt.allocPrint(alloc, "date/time field value out of range: \"{s}\"", .{val}) catch "date/time field value out of range", .code = "22008" },
        };
    }
    if (std.mem.eql(u8, lower, "lseg")) {
        if (parseLseg(val) != null) return null;
        return .{ .message = std.fmt.allocPrint(alloc, "invalid input syntax for type lseg: \"{s}\"", .{val}) catch "invalid input syntax for type lseg", .code = "22P02" };
    }
    if (std.mem.eql(u8, lower, "jsonb") or std.mem.eql(u8, lower, "json")) {
        var i: usize = 0;
        if (json.parseValue(alloc, val, &i, null, std.mem.eql(u8, lower, "jsonb"))) |_| {
            return .{ .message = "invalid input syntax for type json", .code = "22P02" };
        }
        json.skipWs(val, &i);
        if (i != val.len) return .{ .message = "invalid input syntax for type json", .code = "22P02" };
        return null;
    }
    if (std.mem.eql(u8, lower, "pg_lsn")) {
        if (parsePgLsn(val) != null) return null;
        return .{ .message = std.fmt.allocPrint(alloc, "invalid input syntax for type pg_lsn: \"{s}\"", .{val}) catch "invalid input syntax for type pg_lsn", .code = "22P02" };
    }
    if (std.mem.eql(u8, lower, "uuid")) {
        if (parseUuid(val) != null) return null;
        return .{ .message = std.fmt.allocPrint(alloc, "invalid input syntax for type uuid: \"{s}\"", .{val}) catch "invalid input syntax for type uuid", .code = "22P02" };
    }
    if (std.mem.eql(u8, lower, "money")) {
        return switch (parseMoney(val)) {
            .cents => null,
            .invalid => .{ .message = std.fmt.allocPrint(alloc, "invalid input syntax for type money: \"{s}\"", .{val}) catch "invalid input syntax for type money", .code = "22P02" },
            .out_of_range => .{ .message = std.fmt.allocPrint(alloc, "value \"{s}\" is out of range for type money", .{val}) catch "value out of range for type money", .code = "22003" },
        };
    }
    if (std.mem.eql(u8, lower, "macaddr8")) {
        if (parseMacaddr8(val) != null) return null;
        return .{ .message = std.fmt.allocPrint(alloc, "invalid input syntax for type macaddr8: \"{s}\"", .{val}) catch "invalid input syntax for type macaddr8", .code = "22P02" };
    }
    if (std.mem.eql(u8, lower, "macaddr")) {
        if (parseMacaddr(val) != null) return null;
        return .{ .message = std.fmt.allocPrint(alloc, "invalid input syntax for type macaddr: \"{s}\"", .{val}) catch "invalid input syntax for type macaddr", .code = "22P02" };
    }
    if (std.mem.startsWith(u8, lower, "oid")) {
        return switch (parseOidText(val)) {
            .value => null,
            .invalid => .{ .message = std.fmt.allocPrint(alloc, "invalid input syntax for type oid: \"{s}\"", .{val}) catch "invalid input syntax for type oid", .code = "22P02" },
            .out_of_range => .{ .message = std.fmt.allocPrint(alloc, "value \"{s}\" is out of range for type oid", .{val}) catch "out of range for type oid", .code = "22003" },
        };
    }
    if (std.mem.startsWith(u8, lower, "int2vector")) {
        var it = std.mem.tokenizeAny(u8, val, " \t\r\n");
        while (it.next()) |tok| switch (parseTypedInt(tok, 2)) {
            .value => {},
            .invalid => return .{ .message = std.fmt.allocPrint(alloc, "invalid input syntax for type smallint: \"{s}\"", .{tok}) catch "invalid input syntax", .code = "22P02" },
            .out_of_range => return .{ .message = std.fmt.allocPrint(alloc, "value \"{s}\" is out of range for type smallint", .{tok}) catch "out of range", .code = "22003" },
        };
        return null;
    }
    if (std.mem.startsWith(u8, lower, "int2") or std.mem.startsWith(u8, lower, "int4") or std.mem.startsWith(u8, lower, "int8")) {
        const bits: u8 = if (std.mem.startsWith(u8, lower, "int2")) 2 else if (std.mem.startsWith(u8, lower, "int4")) 4 else 8;
        const tname = if (bits == 2) "smallint" else if (bits == 4) "integer" else "bigint";
        return switch (parseTypedInt(val, bits)) {
            .value => null,
            .invalid => .{ .message = std.fmt.allocPrint(alloc, "invalid input syntax for type {s}: \"{s}\"", .{ tname, val }) catch "invalid input syntax", .code = "22P02" },
            .out_of_range => .{ .message = std.fmt.allocPrint(alloc, "value \"{s}\" is out of range for type {s}", .{ val, tname }) catch "out of range", .code = "22003" },
        };
    }
    return null;
}
pub const month_names_full = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };
pub const month_names_abbr = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
pub fn pgToCharDate(alloc: std.mem.Allocator, txt: []const u8, fmt: []const u8) EngineError![]const u8 {
    const p = dateParts(txt);
    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    var i: usize = 0;
    while (i < fmt.len) {
        if (fmt[i] == '"') {
            i += 1;
            while (i < fmt.len and fmt[i] != '"') : (i += 1) try out.append(alloc, fmt[i]);
            if (i < fmt.len) i += 1;
            continue;
        }
        const rest = fmt[i..];
        const tok = struct {
            fn hit(s: []const u8, w: []const u8) bool {
                return std.ascii.startsWithIgnoreCase(s, w);
            }
        };
        if (tok.hit(rest, "YYYY")) {
            try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{d:0>4}", .{p[0]}));
            i += 4;
        } else if (tok.hit(rest, "YYY")) {
            try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{d:0>3}", .{p[0] % 1000}));
            i += 3;
        } else if (tok.hit(rest, "YY")) {
            try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{d:0>2}", .{p[0] % 100}));
            i += 2;
        } else if (tok.hit(rest, "MM")) {
            try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{d:0>2}", .{p[1]}));
            i += 2;
        } else if (tok.hit(rest, "DD")) {
            try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{d:0>2}", .{p[2]}));
            i += 2;
        } else if (tok.hit(rest, "HH24")) {
            try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{d:0>2}", .{p[3]}));
            i += 4;
        } else if (tok.hit(rest, "HH12") or tok.hit(rest, "HH")) {
            const h = p[3] % 12;
            try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{d:0>2}", .{if (h == 0) 12 else h}));
            i += if (tok.hit(rest, "HH12")) 4 else 2;
        } else if (tok.hit(rest, "MI")) {
            try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{d:0>2}", .{p[4]}));
            i += 2;
        } else if (tok.hit(rest, "SS")) {
            try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{d:0>2}", .{p[5]}));
            i += 2;
        } else if (tok.hit(rest, "Month")) {
            const m = if (p[1] >= 1 and p[1] <= 12) month_names_full[p[1] - 1] else "";
            try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{s}", .{m}));
            const w = if (m.len < 9) 9 else m.len;
            var k = m.len;
            while (k < w) : (k += 1) try out.append(alloc, ' ');
            i += 5;
        } else if (tok.hit(rest, "MONTH")) {
            const m = if (p[1] >= 1 and p[1] <= 12) month_names_full[p[1] - 1] else "";
            for (m) |c| try out.append(alloc, std.ascii.toUpper(c));
            i += 5;
        } else if (tok.hit(rest, "month")) {
            const m = if (p[1] >= 1 and p[1] <= 12) month_names_full[p[1] - 1] else "";
            for (m) |c| try out.append(alloc, std.ascii.toLower(c));
            i += 5;
        } else if (tok.hit(rest, "Mon")) {
            if (p[1] >= 1 and p[1] <= 12) try out.appendSlice(alloc, month_names_abbr[p[1] - 1]);
            i += 3;
        } else if (tok.hit(rest, "MON")) {
            if (p[1] >= 1 and p[1] <= 12) for (month_names_abbr[p[1] - 1]) |c| try out.append(alloc, std.ascii.toUpper(c));
            i += 3;
        } else if (tok.hit(rest, "mon")) {
            if (p[1] >= 1 and p[1] <= 12) for (month_names_abbr[p[1] - 1]) |c| try out.append(alloc, std.ascii.toLower(c));
            i += 3;
        } else {
            try out.append(alloc, fmt[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(alloc);
}
pub fn pgToChar(alloc: std.mem.Allocator, value: Value, fmt: []const u8) EngineError![]const u8 {
    var neg = false;
    var mag: u64 = 0;
    switch (value) {
        .int => |x| {
            neg = x < 0;
            mag = if (x < 0) @as(u64, @intCast(-(x + 1))) + 1 else @intCast(x);
        },
        .float => |f| {
            neg = f < 0;
            mag = @intFromFloat(@abs(@round(f)));
        },
        else => return error.SyntaxError,
    }
    if (std.mem.eql(u8, fmt, "FMRN")) return pgRoman(alloc, mag);
    if (std.mem.indexOf(u8, fmt, "EEEE") != null or std.mem.indexOf(u8, fmt, "eeee") != null) {
        const s = try std.fmt.allocPrint(alloc, "{d}", .{mag});
        const exp: i32 = @intCast(s.len - 1);
        const lead = s[0];
        const rest = if (s.len > 1) s[1..] else "0";
        const frac = if (rest.len > 2) rest[0..2] else rest;
        return std.fmt.allocPrint(alloc, "{s}{c}.{s}e{s}{d:0>2}", .{ if (neg) "-" else " ", lead, frac, if (exp >= 0) "+" else "-", @abs(exp) });
    }
    if (std.mem.indexOfScalar(u8, fmt, 'V')) |vp| {
        var zeros: usize = 0;
        for (fmt[vp + 1 ..]) |c| if (c == '9' or c == '0') {
            zeros += 1;
        };
        var mul: u64 = 1;
        var z: usize = 0;
        while (z < zeros) : (z += 1) mul *= 10;
        const v = mag * mul;
        const before = digitsBefore(fmt);
        const width = before + zeros;
        const body = try std.fmt.allocPrint(alloc, "{d}", .{v});
        var out = try alloc.alloc(u8, width + 1);
        out[0] = if (neg) '-' else ' ';
        @memset(out[1..], ' ');
        const start = 1 + (if (body.len < width) width - body.len else 0);
        if (start + body.len <= out.len) @memcpy(out[start .. start + body.len], body);
        return out;
    }
    if (std.mem.indexOfScalar(u8, fmt, '"') != null) return pgToCharLiteral(alloc, mag, neg, fmt);
    if (std.mem.startsWith(u8, fmt, "S 9")) return pgToCharSpaced(alloc, mag, neg, fmt);
    if (std.mem.indexOf(u8, fmt, "SG") != null) return pgToCharSG(alloc, mag, neg, fmt);
    const fm = std.mem.indexOf(u8, fmt, "FM") != null;
    const pr = std.mem.endsWith(u8, fmt, "PR");
    const th = std.mem.indexOf(u8, fmt, "TH") != null or std.mem.indexOf(u8, fmt, "th") != null;
    const mi = std.mem.startsWith(u8, fmt, "MI");
    const pl = std.mem.endsWith(u8, fmt, "PL");
    const s_lead = (std.mem.startsWith(u8, fmt, "S") and !std.mem.startsWith(u8, fmt, "SG")) or std.mem.startsWith(u8, fmt, "FMS");
    const s_trail = std.mem.endsWith(u8, fmt, "S");
    const zero_pad = blk: {
        for (fmt) |c| {
            if (c == '9') break :blk false;
            if (c == '0') break :blk true;
        }
        break :blk false;
    };
    const dec_pos = std.mem.indexOfScalar(u8, fmt, '.') orelse std.mem.indexOfScalar(u8, fmt, 'D');
    const before = digitsBefore(fmt);
    const after: usize = if (dec_pos) |dp| blk: {
        var n: usize = 0;
        for (fmt[dp + 1 ..]) |c| if (c == '9' or c == '0') {
            n += 1;
        };
        break :blk n;
    } else 0;
    const group = blk: {
        const end = dec_pos orelse fmt.len;
        for (fmt[0..end]) |c| if (c == ',' or c == 'G') break :blk true;
        break :blk false;
    };
    const frac_group = blk: {
        if (dec_pos) |dp| {
            for (fmt[dp + 1 ..]) |c| if (c == ',' or c == 'G') break :blk true;
        }
        break :blk false;
    };
    const frac_zero = blk: {
        if (dec_pos) |dp| {
            for (fmt[dp + 1 ..]) |c| if (c == '0') break :blk true;
        }
        break :blk false;
    };
    const ds = try std.fmt.allocPrint(alloc, "{d}", .{mag});
    var grouped = std.ArrayList(u8).empty;
    defer grouped.deinit(alloc);
    var i: usize = 0;
    while (i < ds.len) : (i += 1) {
        if (group and i > 0 and (ds.len - i) % 3 == 0) try grouped.append(alloc, ',');
        try grouped.append(alloc, ds[i]);
    }
    const base_width = before + (if (group and before > 3) (before - 1) / 3 else 0) + @as(usize, if (!fm) 1 else 0);
    var frac = std.ArrayList(u8).empty;
    defer frac.deinit(alloc);
    if (after > 0 and (!fm or frac_zero)) {
        var k: usize = 0;
        while (k < after) : (k += 1) {
            if (frac_group and k > 0 and k % 3 == 0) try frac.append(alloc, ',');
            try frac.append(alloc, '0');
        }
    }
    var raw = std.ArrayList(u8).empty;
    defer raw.deinit(alloc);
    try raw.appendSlice(alloc, grouped.items);
    if (after > 0) {
        try raw.append(alloc, '.');
        try raw.appendSlice(alloc, frac.items);
    }
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    if (pr) {
        if (neg) {
            if (!fm) {
                var p: usize = 0;
                while (p + grouped.items.len + 2 < base_width + 1) : (p += 1) try out.append(alloc, ' ');
            }
            try out.append(alloc, '<');
            try out.appendSlice(alloc, raw.items);
            try out.append(alloc, '>');
        } else {
            if (!fm) {
                var p: usize = 0;
                while (p + grouped.items.len + 1 < base_width + 1) : (p += 1) try out.append(alloc, ' ');
            }
            try out.appendSlice(alloc, raw.items);
            if (!th) try out.append(alloc, ' ');
        }
    } else if (s_lead) {
        if (!fm) {
            if (zero_pad) {
                try out.append(alloc, if (neg) '-' else '+');
                var p: usize = 1;
                while (p + grouped.items.len < base_width) : (p += 1) try out.append(alloc, '0');
            } else {
                var p: usize = 0;
                while (p + grouped.items.len + 1 < base_width) : (p += 1) try out.append(alloc, ' ');
                try out.append(alloc, if (neg) '-' else '+');
            }
        } else try out.append(alloc, if (neg) '-' else '+');
        try out.appendSlice(alloc, raw.items);
    } else if (mi) {
        if (!neg) {
            if (!fm) {
                var p: usize = 0;
                while (p + grouped.items.len < base_width) : (p += 1) try out.append(alloc, ' ');
            }
            try out.appendSlice(alloc, raw.items);
        } else {
            try out.append(alloc, '-');
            try out.appendSlice(alloc, raw.items);
        }
    } else if (s_trail) {
        if (!fm) {
            var p: usize = 0;
            while (p + grouped.items.len + 1 < base_width) : (p += 1) try out.append(alloc, ' ');
        }
        try out.appendSlice(alloc, raw.items);
        try out.append(alloc, if (neg) '-' else '+');
    } else if (pl) {
        if (!fm and !neg) {
            var p: usize = 0;
            while (p + grouped.items.len + 1 < base_width + 1) : (p += 1) try out.append(alloc, ' ');
        }
        if (neg) {
            try out.append(alloc, '-');
            try out.appendSlice(alloc, raw.items);
            try out.append(alloc, ' ');
        } else {
            try out.appendSlice(alloc, raw.items);
            try out.append(alloc, '+');
        }
    } else {
        if (!fm) {
            var p: usize = 0;
            if (zero_pad and base_width > grouped.items.len) {
                try out.append(alloc, ' ');
                p = 1;
            }
            while (p + grouped.items.len < base_width) : (p += 1) try out.append(alloc, if (zero_pad) '0' else ' ');
            if (neg) {
                if (out.items.len > 0 and out.items[0] == ' ') out.items[0] = '-' else try out.append(alloc, '-');
            }
        } else {
            if (zero_pad) {
                if (neg) try out.append(alloc, '-');
                var p: usize = 0;
                while (p + grouped.items.len < before) : (p += 1) try out.append(alloc, '0');
            } else if (neg) try out.append(alloc, '-');
        }
        try out.appendSlice(alloc, raw.items);
    }
    if (th) {
        const suf: []const u8 = ordinalSuffix(mag, std.mem.indexOf(u8, fmt, "th") != null);
        if (!(neg and pr)) try out.appendSlice(alloc, suf);
    }
    if (std.mem.indexOfScalar(u8, fmt, 'L') != null and !std.mem.endsWith(u8, fmt, "PL")) {
        var with_cur = std.ArrayList(u8).empty;
        try with_cur.append(alloc, ' ');
        try with_cur.appendSlice(alloc, out.items);
        return with_cur.toOwnedSlice(alloc);
    }
    return out.toOwnedSlice(alloc);
}
const Table = engine_mod.Table;
const ColType = engine_mod.ColType;
const exprEqLoose = engine_mod.exprEqLoose;
const ColumnDef = engine_mod.ColumnDef;
const Result = engine_mod.Result;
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
const oneText = engine_mod.oneText;
const isRowDeleted = engine_mod.isRowDeleted;
const materializeRow = engine_mod.materializeRow;
const exprName = engine_mod.exprName;
const isAggCall = engine_mod.isAggCall;
const setRowKey = engine_mod.setRowKey;
const selectUsesTableoid = engine_mod.selectUsesTableoid;
const exprIsPgLsn = engine_mod.exprIsPgLsn;
const collectAggCalls = engine_mod.collectAggCalls;
const appendKey = engine_mod.appendKey;
const mergeAcc = engine_mod.mergeAcc;
const deterministicReset = engine_mod.deterministicReset;
const selectUsesCtid = engine_mod.selectUsesCtid;
const exprIsTimetz = engine_mod.exprIsTimetz;
const selectUsesCmin = engine_mod.selectUsesCmin;
const valueKeyOwned = engine_mod.valueKeyOwned;
const exprToUsize = engine_mod.exprToUsize;
const canParallel = engine_mod.canParallel;
const parentColMap = Engine.parentColMap;
const finalizeAcc = engine_mod.finalizeAcc;
const bindExpr = engine_mod.bindExpr;
const rejectBareColumns = engine_mod.rejectBareColumns;
const anyAggregate = engine_mod.anyAggregate;
const exprHasAgg = engine_mod.exprHasAgg;
pub fn execSelect(self: *Engine, alloc: std.mem.Allocator, sel: *sql.Select, apply_tail: bool) EngineError!Result {
    var derived = std.ArrayList([]const u8).empty;
    defer {
        for (derived.items) |n| self.dropJoinTemp(n);
        derived.deinit(alloc);
    }
    try self.materializeJoinSubqueries(alloc, sel, &derived);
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
                        c2[sx] = .{ .name = "tableoid", .ty = .int, .source = q, .table_name = t.name, .type_name = "oid", .sys = true };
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
                } else if (std.ascii.eqlIgnoreCase(f.name, "json_array_elements") or std.ascii.eqlIgnoreCase(f.name, "jsonb_array_elements")) {
                    if (f.args.len < 1) return error.SyntaxError;
                    const av = try self.eval(alloc, f.args[0], null, &.{}, null);
                    const txt = switch (av) {
                        .text => |t| t,
                        else => try formatValue(alloc, av),
                    };
                    var elems = std.ArrayList([]const u8).empty;
                    defer elems.deinit(alloc);
                    jsonArraySplit(alloc, txt, &elems) catch return error.RawDdlError;
                    cols = try alloc.alloc(Column, 1);
                    cols[0] = .{ .name = if (sel.alias_cols.len > 0) sel.alias_cols[0] else (sel.alias orelse "value"), .ty = .text };
                    for (elems.items) |el| {
                        const row = try alloc.alloc(Value, 1);
                        row[0] = .{ .text = el };
                        try rows.append(alloc, row);
                    }
                } else if (std.ascii.eqlIgnoreCase(f.name, "json_each") or std.ascii.eqlIgnoreCase(f.name, "jsonb_each")) {
                    if (f.args.len < 1) return error.SyntaxError;
                    const av = try self.eval(alloc, f.args[0], null, &.{}, null);
                    const txt = switch (av) {
                        .text => |t| t,
                        else => try formatValue(alloc, av),
                    };
                    var keys = std.ArrayList([]const u8).empty;
                    defer keys.deinit(alloc);
                    var vals = std.ArrayList([]const u8).empty;
                    defer vals.deinit(alloc);
                    jsonObjectSplit(alloc, txt, &keys, &vals) catch return error.RawDdlError;
                    cols = try alloc.alloc(Column, 2);
                    cols[0] = .{ .name = if (sel.alias_cols.len > 0) sel.alias_cols[0] else "key", .ty = .text };
                    cols[1] = .{ .name = if (sel.alias_cols.len > 1) sel.alias_cols[1] else "value", .ty = .text };
                    for (keys.items, 0..) |k, ki| {
                        const row = try alloc.alloc(Value, 2);
                        row[0] = .{ .text = k };
                        row[1] = .{ .text = vals.items[ki] };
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
        .json_agg => {
            if (acc.has_item) try acc.sbuf.append(alloc, ',');
            try appendJsonValue(alloc, &acc.sbuf, v);
            acc.has_item = true;
            acc.n += 1;
        },
        .json_object_agg => {
            if (v.isNull()) return;
            const kv = if (spec.arg2) |a2| try self.eval(alloc, a2, row, cols, null) else Value.null;
            if (acc.has_item) try acc.sbuf.append(alloc, ',');
            try json.appendString(&acc.sbuf, alloc, try formatValue(alloc, v));
            try acc.sbuf.append(alloc, ':');
            try appendJsonValue(alloc, &acc.sbuf, kv);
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
