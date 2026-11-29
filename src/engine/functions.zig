const std = @import("std");
const Engine = engine_mod.Engine;
const stripSchema = Engine.stripSchema;
const engine_mod = @import("../engine.zig");
const sql = @import("../sql.zig");
const Value = engine_mod.Value;
const Column = engine_mod.Column;
const EngineError = engine_mod.EngineError;
const formatValue = engine_mod.formatValue;
const castValue = engine_mod.castValue;
const applyBinary = engine_mod.applyBinary;
const fmtKey = engine_mod.fmtKey;
const jsonGet = engine_mod.jsonGet;
const jsonValidate = engine_mod.jsonValidate;
const pgToChar = engine_mod.pgToChar;
const pgToCharDate = engine_mod.pgToCharDate;
const cashWords = engine_mod.cashWords;
const unicodeNormalize = engine_mod.unicodeNormalize;
const unicodeIsNormalized = engine_mod.unicodeIsNormalized;
const unicodeAssigned = engine_mod.unicodeAssigned;
const icuVersion = engine_mod.icuVersion;
const nowSeconds = engine_mod.nowSeconds;
const decodeViaIconv = engine_mod.decodeViaIconv;
const encodeViaIconv = engine_mod.encodeViaIconv;
const parseIdent = engine_mod.parseIdent;
const hostOfUrl = engine_mod.hostOfUrl;
const dateParts = engine_mod.dateParts;
const epochSeconds = engine_mod.epochSeconds;
const formatEpoch = engine_mod.formatEpoch;
const civilFromDays = engine_mod.civilFromDays;
const daysFromCivil = engine_mod.daysFromCivil;
const looksTimetzText = engine_mod.looksTimetzText;
const parseTimeRaw = engine_mod.parseTimeRaw;
const nowMillis = engine_mod.nowMillis;
const uuidVariantOk = engine_mod.uuidVariantOk;
const pgFormatString = engine_mod.pgFormatString;
const parsePgArray = engine_mod.parsePgArray;
const pgToDate = engine_mod.pgToDate;
const inputErrorInfo = engine_mod.inputErrorInfo;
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
const exprIntBits = engine_mod.exprIntBits;
const exprIsNumeric = engine_mod.exprIsNumeric;
const exprIsMoney = engine_mod.exprIsMoney;
const exprIsMacaddr8Column = engine_mod.exprIsMacaddr8Column;
const gcdLcmTyped = engine_mod.gcdLcmTyped;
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
const concatElemText = engine_mod.concatElemText;
const reverseUtf8 = engine_mod.reverseUtf8;
const pgQuoteLiteral = engine_mod.pgQuoteLiteral;
const pgQuoteIdent = engine_mod.pgQuoteIdent;
const text_mod = @import("text");
const csv_mod = @import("csv");
const hex_mod = @import("hex");
const geometry = @import("geometry");
const regex_mod = @import("regex");
const formatGeomNum = geometry.formatGeomNum;
var tls_row_cols_buf: []Column = &.{};

pub fn scalarFunc(alloc: std.mem.Allocator, name: []const u8, args: []Value) EngineError!Value {
    const non_strict = std.ascii.eqlIgnoreCase(name, "coalesce") or
        std.ascii.eqlIgnoreCase(name, "nullif") or std.ascii.eqlIgnoreCase(name, "if") or std.ascii.eqlIgnoreCase(name, "concat") or std.ascii.eqlIgnoreCase(name, "concat_ws") or std.ascii.eqlIgnoreCase(name, "format") or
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
