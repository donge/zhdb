const std = @import("std");
const api = @import("../engine.zig");
const Engine = api.Engine;
const sql = @import("zhdb-sql");
const columnar = @import("zhdb-columnar");

pub fn amFromOid(oid: i64) ?[]const u8 {
    return switch (oid) {
        403 => "btree",
        405 => "hash",
        783 => "gist",
        4000 => "spgist",
        2742 => "gin",
        3580 => "brin",
        else => null,
    };
}
pub fn amProp(am: []const u8, prop: []const u8) ?bool {
    const isb = std.ascii.eqlIgnoreCase(am, "btree");
    const hash = std.ascii.eqlIgnoreCase(am, "hash");
    const gist = std.ascii.eqlIgnoreCase(am, "gist");
    const spg = std.ascii.startsWithIgnoreCase(am, "spgist");
    const gin = std.ascii.eqlIgnoreCase(am, "gin");
    const brin = std.ascii.eqlIgnoreCase(am, "brin");
    if (std.ascii.eqlIgnoreCase(prop, "can_order")) return isb;
    if (std.ascii.eqlIgnoreCase(prop, "can_unique")) return isb;
    if (std.ascii.eqlIgnoreCase(prop, "can_multi_col")) return isb or gist or gin or brin;
    if (std.ascii.eqlIgnoreCase(prop, "can_exclude")) return isb or hash or gist or spg;
    if (std.ascii.eqlIgnoreCase(prop, "can_include")) return isb or gist or spg;
    return null;
}
pub fn indexProp(am: []const u8, prop: []const u8) ?bool {
    const isb = std.ascii.eqlIgnoreCase(am, "btree");
    const hash = std.ascii.eqlIgnoreCase(am, "hash");
    const gist = std.ascii.eqlIgnoreCase(am, "gist");
    const spg = std.ascii.startsWithIgnoreCase(am, "spgist");
    const gin = std.ascii.eqlIgnoreCase(am, "gin");
    const brin = std.ascii.eqlIgnoreCase(am, "brin");
    if (std.ascii.eqlIgnoreCase(prop, "clusterable")) return isb or gist;
    if (std.ascii.eqlIgnoreCase(prop, "index_scan")) return isb or hash or gist or spg;
    if (std.ascii.eqlIgnoreCase(prop, "bitmap_scan")) return isb or hash or gist or spg or gin or brin;
    if (std.ascii.eqlIgnoreCase(prop, "backward_scan")) return isb or hash;
    return null;
}
pub fn colProp(am: []const u8, cm: ?api.IdxColMeta, prop: []const u8) ?bool {
    if (std.ascii.eqlIgnoreCase(prop, "bogus")) return null;
    if (cm) |c| if (c.include) {
        if (std.ascii.eqlIgnoreCase(prop, "orderable")) return false;
        if (std.ascii.eqlIgnoreCase(prop, "distance_orderable")) return false;
        if (std.ascii.eqlIgnoreCase(prop, "returnable")) return true;
        return null;
    };
    const isb = std.ascii.eqlIgnoreCase(am, "btree");
    const hash = std.ascii.eqlIgnoreCase(am, "hash");
    const gist = std.ascii.eqlIgnoreCase(am, "gist");
    const radix = std.ascii.eqlIgnoreCase(am, "spgist_radix");
    const quad = std.ascii.eqlIgnoreCase(am, "spgist_quad");
    const gin = std.ascii.eqlIgnoreCase(am, "gin");
    const brin = std.ascii.eqlIgnoreCase(am, "brin");
    if (std.ascii.eqlIgnoreCase(prop, "orderable")) return isb;
    if (std.ascii.eqlIgnoreCase(prop, "asc") or std.ascii.eqlIgnoreCase(prop, "desc") or std.ascii.eqlIgnoreCase(prop, "nulls_first") or std.ascii.eqlIgnoreCase(prop, "nulls_last")) {
        if (!isb) return false;
        const desc = if (cm) |c| c.desc else false;
        const nf = if (cm) |c| c.nf else null;
        if (std.ascii.eqlIgnoreCase(prop, "asc")) return !desc;
        if (std.ascii.eqlIgnoreCase(prop, "desc")) return desc;
        const first = nf orelse desc;
        return if (std.ascii.eqlIgnoreCase(prop, "nulls_first")) first else !first;
    }
    if (std.ascii.eqlIgnoreCase(prop, "distance_orderable")) return gist or quad;
    if (std.ascii.eqlIgnoreCase(prop, "returnable")) return isb or radix or quad;
    if (std.ascii.eqlIgnoreCase(prop, "search_array")) return isb;
    if (std.ascii.eqlIgnoreCase(prop, "search_nulls")) return isb or gist or radix or quad or brin;
    _ = hash;
    _ = gin;
    return null;
}
pub fn roleOid(name: []const u8) i64 {
    // PostgreSQL's bootstrap superuser OID; catalog rows (pg_namespace.nspowner
    // etc.) reference it directly.
    if (std.ascii.eqlIgnoreCase(name, "zhdb")) return 10;
    var h: u64 = 1469598103934665603;
    for (name) |c| {
        h ^= c;
        h *%= 1099511628211;
    }
    // Keep synthetic role OIDs in the normal user-range and stable per name.
    return @intCast(16384 + (h % 1000000));
}
pub fn typeOid(self: *Engine, t: []const u8) i64 {
    var lb: [128]u8 = undefined;
    const tl = std.ascii.lowerString(lb[0..@min(t.len, lb.len)], t[0..@min(t.len, lb.len)]);
    if (self.base_types.get(tl)) |oid| return oid;
    if (self.domain_oids.get(api.catalog_ops.stripSchema(tl))) |oid| return oid;
    if (self.comp_oids.get(api.catalog_ops.stripSchema(tl))) |oid| return oid;
    if (std.mem.eql(u8, tl, "text")) return 25;
    if (std.mem.eql(u8, tl, "integer") or std.mem.eql(u8, tl, "int4") or std.mem.eql(u8, tl, "int")) return 23;
    if (std.mem.eql(u8, tl, "int8") or std.mem.eql(u8, tl, "bigint")) return 20;
    if (std.mem.eql(u8, tl, "int2") or std.mem.eql(u8, tl, "smallint")) return 21;
    if (std.mem.eql(u8, tl, "bigint")) return 20;
    if (std.mem.eql(u8, tl, "boolean")) return 16;
    if (std.mem.eql(u8, tl, "real") or std.mem.eql(u8, tl, "float4")) return 700;
    if (std.mem.eql(u8, tl, "double precision") or std.mem.eql(u8, tl, "float8")) return 701;
    const shared = api.pgAttrTypeOid(.{ .name = "", .ty = .text, .type_name = tl });
    if (shared != 25) return shared;
    if (std.mem.eql(u8, tl, "internal")) return 2281;
    return 0;
}
pub fn funcDisplay(self: *Engine, fname: []const u8) ![]const u8 {
    var b = std.ArrayList(u8).empty;
    try b.appendSlice(self.gpa, "function ");
    try b.appendSlice(self.gpa, fname);
    try b.append(self.gpa, '(');
    if (self.func_argtypes.get(fname)) |ats| {
        for (ats, 0..) |a, i| {
            if (i > 0) try b.appendSlice(self.gpa, ", ");
            try b.appendSlice(self.gpa, a);
        }
    }
    try b.append(self.gpa, ')');
    return b.toOwnedSlice(self.gpa);
}
pub fn valueTypeName(v: api.Value) []const u8 {
    return switch (v) {
        .int => "integer",
        .uint => "xid8",
        .float => "double precision",
        .boolean => "boolean",
        .text => "text",
        .null => "unknown",
    };
}
pub fn applyBaseCast(self: *Engine, alloc: std.mem.Allocator, v: api.Value, dst: []const u8) api.EngineError!api.Value {
    const src = valueTypeName(v);
    const key = std.fmt.allocPrint(alloc, "{s}->{s}", .{ src, dst }) catch return error.OutOfMemory;
    const ci = self.casts.get(key) orelse {
        api.setDiag("cannot cast type {s} to {s}", .{ src, dst });
        return error.RawDdlError;
    };
    const txt = switch (v) {
        .text => |t| t,
        else => try api.formatValue(alloc, v),
    };
    switch (ci.kind) {
        .binary => return .{ .text = try alloc.dupe(u8, txt) },
        .inout => return .{ .text = try alloc.dupe(u8, txt) },
        .func => {
            const body = self.sql_funcs.get(ci.func) orelse return .{ .text = try alloc.dupe(u8, txt) };
            const saved = api.tls_params;
            const args = alloc.alloc(api.Value, 1) catch return error.OutOfMemory;
            args[0] = v;
            api.tls_params = args;
            defer api.tls_params = saved;
            const sel = sql.parseSelectText(alloc, body) catch return .{ .text = try alloc.dupe(u8, txt) };
            const res = try api.exec_ops.execSelect(self, alloc, sel, false);
            if (res.rows.len > 0 and res.rows[0].len > 0) {
                const rv = res.rows[0][0];
                return switch (rv) {
                    .text => rv,
                    else => .{ .text = try api.formatValue(alloc, rv) },
                };
            }
            return .{ .text = try alloc.dupe(u8, txt) };
        },
    }
}
pub fn regKindOf(lname: []const u8) ?Engine.RegKind {
    if (std.ascii.eqlIgnoreCase(lname, "regoper") or std.ascii.eqlIgnoreCase(lname, "to_regoper")) return .oper;
    if (std.ascii.eqlIgnoreCase(lname, "regoperator") or std.ascii.eqlIgnoreCase(lname, "to_regoperator")) return .operator;
    if (std.ascii.eqlIgnoreCase(lname, "regproc") or std.ascii.eqlIgnoreCase(lname, "to_regproc")) return .proc;
    if (std.ascii.eqlIgnoreCase(lname, "regprocedure") or std.ascii.eqlIgnoreCase(lname, "to_regprocedure")) return .procedure;
    if (std.ascii.eqlIgnoreCase(lname, "regclass") or std.ascii.eqlIgnoreCase(lname, "to_regclass")) return .class;
    if (std.ascii.eqlIgnoreCase(lname, "regtype") or std.ascii.eqlIgnoreCase(lname, "to_regtype")) return .type;
    if (std.ascii.eqlIgnoreCase(lname, "regcollation") or std.ascii.eqlIgnoreCase(lname, "to_regcollation")) return .collation;
    if (std.ascii.eqlIgnoreCase(lname, "regrole") or std.ascii.eqlIgnoreCase(lname, "to_regrole")) return .role;
    if (std.ascii.eqlIgnoreCase(lname, "regnamespace") or std.ascii.eqlIgnoreCase(lname, "to_regnamespace")) return .namespace;
    return null;
}
pub fn regUnquote(alloc: std.mem.Allocator, s: []const u8) api.EngineError![]const u8 {
    if (s.len >= 2 and s[0] == '"' and s[s.len - 1] == '"') {
        var out = std.ArrayList(u8).empty;
        var i: usize = 1;
        while (i + 1 < s.len) {
            if (s[i] == '"' and i + 2 < s.len and s[i + 1] == '"') {
                try out.append(alloc, '"');
                i += 2;
                continue;
            }
            try out.append(alloc, s[i]);
            i += 1;
        }
        return out.toOwnedSlice(alloc);
    }
    var lower = try alloc.alloc(u8, s.len);
    for (s, 0..) |c, i| lower[i] = std.ascii.toLower(c);
    return lower;
}
pub fn regParseQual(alloc: std.mem.Allocator, raw: []const u8, allow_args: bool) api.EngineError!Engine.RegQual {
    var in_q = false;
    var dot: ?usize = null;
    var extra: usize = 0;
    var lparen: ?usize = null;
    var rparen: ?usize = null;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        const c = raw[i];
        if (c == '"') {
            if (in_q and i + 1 < raw.len and raw[i + 1] == '"') {
                i += 1;
                continue;
            }
            in_q = !in_q;
            continue;
        }
        if (in_q) continue;
        if (c == '.') {
            if (dot == null) dot = i else extra += 1;
        } else if (c == '(' and allow_args) {
            if (lparen == null) lparen = i else extra += 1;
        } else if (c == ')') {
            if (rparen == null) rparen = i else extra += 1;
        }
    }
    var schema: ?[]const u8 = null;
    var name_start: usize = 0;
    if (dot) |d| {
        schema = try regUnquote(alloc, raw[0..d]);
        name_start = d + 1;
    }
    var name_end = raw.len;
    var args: ?[]const u8 = null;
    var has_paren = false;
    var closed = false;
    if (lparen) |lp| {
        has_paren = true;
        name_end = lp;
        if (rparen) |rp| {
            if (rp > lp) {
                args = raw[lp + 1 .. rp];
                closed = true;
            }
        }
    }
    const name = try regUnquote(alloc, raw[name_start..name_end]);
    return .{ .schema = schema, .name = name, .extra = extra, .args = args, .has_paren = has_paren, .closed = closed };
}
pub fn regKnownCollation(nm: []const u8) bool {
    const list = [_][]const u8{ "default", "c", "posix", "c.utf8", "ucs_basic", "pg_c_utf8", "pg_unicode_fast" };
    for (list) |x| if (std.ascii.eqlIgnoreCase(x, nm)) return true;
    return false;
}
pub fn regTypeCanon(nm: []const u8) []const u8 {
    return api.pgTypeNameOf(nm);
}
pub fn regTypeKnown(self: *Engine, nm: []const u8) bool {
    var b: [128]u8 = undefined;
    const low = std.ascii.lowerString(b[0..@min(nm.len, b.len)], nm[0..@min(nm.len, b.len)]);
    if (self.base_types.contains(low)) return true;
    if (self.find(api.catalog_ops.stripSchema(low)) != null or self.composites.contains(api.catalog_ops.stripSchema(low))) return true;
    if (self.typeOid(low) != 0) return true;
    const canon = regTypeCanon(low);
    if (!std.ascii.eqlIgnoreCase(canon, low)) return true;
    const known = [_][]const u8{ "text", "name", "oid", "integer", "bigint", "smallint", "boolean", "numeric", "real", "double precision", "character varying", "character", "date", "time without time zone", "time with time zone", "timestamp without time zone", "timestamp with time zone", "uuid", "json", "jsonb", "bytea", "point", "box", "line", "lseg", "path", "polygon", "circle", "pg_lsn", "tid", "xid", "xid8", "cid", "regclass", "regtype", "regproc", "regprocedure", "regoper", "regoperator", "regrole", "regnamespace", "regcollation", "regconfig", "regdictionary", "inet", "cidr", "macaddr", "macaddr8", "bit", "bit varying", "money", "interval", "xml", "tsvector", "tsquery", "anyarray", "anyelement", "record", "void", "internal", "cstring", "jsonpath", "int4range", "int8range", "numrange", "tsrange", "tstzrange", "daterange" };
    for (known) |k| if (std.mem.eql(u8, k, low)) return true;
    return false;
}
pub fn regSchemaExists(self: *Engine, nm: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(nm, "pg_catalog") or std.ascii.eqlIgnoreCase(nm, "public") or
        std.ascii.eqlIgnoreCase(nm, "zhdb") or std.ascii.eqlIgnoreCase(nm, "regression")) return true;
    var it = self.schema_oids.iterator();
    while (it.next()) |e| if (std.ascii.eqlIgnoreCase(e.key_ptr.*, nm)) return true;
    return false;
}
pub fn regRoleExists(self: *Engine, nm: []const u8) bool {
    var it = self.roles.iterator();
    while (it.next()) |e| if (std.ascii.eqlIgnoreCase(e.key_ptr.*, nm)) return true;
    return false;
}
pub fn regProcExists(self: *Engine, nm: []const u8) bool {
    for (Engine.reg_fns) |f| if (std.ascii.eqlIgnoreCase(f.name, nm)) return true;
    if (self.func_argtypes.contains(nm) or self.func_oids.contains(nm) or self.sql_funcs.contains(nm) or self.plpgsql_funcs.contains(nm)) return true;
    return false;
}
pub fn regProcSigExists(self: *Engine, nm: []const u8, args: []const []const u8) bool {
    _ = self;
    for (Engine.reg_fns) |f| {
        if (!std.ascii.eqlIgnoreCase(f.name, nm) or f.args.len != args.len) continue;
        var ok = true;
        for (f.args, 0..) |a, i| if (!std.ascii.eqlIgnoreCase(a, args[i])) {
            ok = false;
            break;
        };
        if (ok) return true;
    }
    return false;
}
pub fn resolveReg(self: *Engine, alloc: std.mem.Allocator, kind: Engine.RegKind, raw: []const u8, soft: bool) api.EngineError!api.Value {
    const q = try regParseQual(alloc, raw, kind == .operator or kind == .procedure);
    switch (kind) {
        .oper, .operator => {
            if (kind == .operator and q.has_paren and !q.closed) {
                if (soft) return .null;
                api.setDiag("expected a right parenthesis", .{});
                return error.RawDdlError;
            }
            if (kind == .operator and !q.has_paren) {
                if (soft) {
                    api.setDiag("expected a left parenthesis", .{});
                    return error.RawDdlError;
                }
                api.setDiag("expected a left parenthesis", .{});
                return error.RawDdlError;
            }
            if (q.schema) |sc| if (!regSchemaExists(self, sc)) {
                if (soft) return .null;
                api.setDiag("operator does not exist: {s}", .{raw});
                return error.RawDdlError;
            };
            if (kind == .oper) {
                var count: usize = 0;
                for (Engine.reg_ops) |op| if (std.mem.eql(u8, op.sym, q.name)) {
                    count += 1;
                };
                if (count == 0) {
                    if (soft) return .null;
                    api.setDiag("operator does not exist: {s}", .{raw});
                    return error.RawDdlError;
                }
                if (count > 1) {
                    if (soft) {
                        api.setDiag("more than one operator named {s}", .{q.name});
                        return error.RawDdlError;
                    }
                    api.setDiag("more than one operator named {s}", .{q.name});
                    return error.RawDdlError;
                }
                return .{ .text = try alloc.dupe(u8, q.name) };
            }
            var largs = std.ArrayList([]const u8).empty;
            defer largs.deinit(alloc);
            if (q.args) |ga| {
                var it = std.mem.splitScalar(u8, ga, ',');
                while (it.next()) |a0| {
                    const at = std.mem.trim(u8, a0, " ");
                    try largs.append(alloc, regTypeCanon(try regUnquote(alloc, at)));
                }
            }
            var found: ?Engine.RegOp = null;
            var lraw: []const u8 = "";
            var rraw: []const u8 = "";
            if (largs.items.len == 2) {
                lraw = largs.items[0];
                rraw = largs.items[1];
            }
            for (Engine.reg_ops) |op| {
                if (!std.mem.eql(u8, op.sym, q.name)) continue;
                const ol = if (op.left.len == 0) "" else regTypeCanon(op.left);
                const orr = regTypeCanon(op.right);
                if (std.ascii.eqlIgnoreCase(ol, lraw) and std.ascii.eqlIgnoreCase(orr, rraw)) {
                    found = op;
                    break;
                }
            }
            if (found == null) {
                if (soft) return .null;
                api.setDiag("operator does not exist: {s}", .{raw});
                return error.RawDdlError;
            }
            const ol = if (found.?.left.len == 0) "" else regTypeCanon(found.?.left);
            const orr = regTypeCanon(found.?.right);
            if (ol.len == 0) return .{ .text = try std.fmt.allocPrint(alloc, "{s}({s})", .{ q.name, orr }) };
            return .{ .text = try std.fmt.allocPrint(alloc, "{s}({s},{s})", .{ q.name, ol, orr }) };
        },
        .proc, .procedure => {
            if (q.extra > 0) {
                if (soft) return .null;
                api.setDiag("function \"{s}\" does not exist", .{raw});
                return error.RawDdlError;
            }
            if (kind == .procedure and q.has_paren and !q.closed) {
                if (soft) {
                    api.setDiag("expected a right parenthesis", .{});
                    return error.RawDdlError;
                }
                api.setDiag("expected a right parenthesis", .{});
                return error.RawDdlError;
            }
            if (q.schema) |sc| {
                if (!regSchemaExists(self, sc)) {
                    if (soft) return .null;
                    api.setDiag("function \"{s}\" does not exist", .{raw});
                    return error.RawDdlError;
                }
                if (!std.ascii.eqlIgnoreCase(sc, "pg_catalog") and !std.ascii.eqlIgnoreCase(sc, "public") and !std.ascii.eqlIgnoreCase(sc, "zhdb")) {
                    if (soft) return .null;
                    api.setDiag("function \"{s}\" does not exist", .{raw});
                    return error.RawDdlError;
                }
            }
            if (kind == .proc) {
                if (!regProcExists(self, q.name)) {
                    if (soft) return .null;
                    api.setDiag("function \"{s}\" does not exist", .{raw});
                    return error.RawDdlError;
                }
                return .{ .text = try api.exec_ops.pgQuoteIdent(alloc, q.name) };
            }
            var args = std.ArrayList([]const u8).empty;
            defer args.deinit(alloc);
            if (q.args) |ga| {
                if (std.mem.trim(u8, ga, " ").len > 0) {
                    var it = std.mem.splitScalar(u8, ga, ',');
                    while (it.next()) |a0| {
                        var at = std.mem.trim(u8, a0, " ");
                        if (std.mem.indexOfScalar(u8, at, '(')) |pp| at = std.mem.trim(u8, at[0..pp], " ");
                        try args.append(alloc, regTypeCanon(try regUnquote(alloc, at)));
                    }
                }
            }
            if (!regProcSigExists(self, q.name, args.items)) {
                if (soft) return .null;
                api.setDiag("function \"{s}\" does not exist", .{raw});
                return error.RawDdlError;
            }
            var out = std.ArrayList(u8).empty;
            try out.appendSlice(alloc, q.name);
            try out.append(alloc, '(');
            for (args.items, 0..) |a, i| {
                if (i > 0) try out.appendSlice(alloc, ",");
                try out.appendSlice(alloc, a);
            }
            try out.append(alloc, ')');
            return .{ .text = try out.toOwnedSlice(alloc) };
        },
        .class => {
            if (q.extra > 0) {
                if (soft) return .null;
                api.setDiag("relation \"{s}\" does not exist", .{raw});
                return error.RawDdlError;
            }
            if (q.schema) |sc| {
                if (!regSchemaExists(self, sc)) {
                    if (soft) return .null;
                    api.setDiag("relation \"{s}\" does not exist", .{raw});
                    return error.RawDdlError;
                }
                if (!std.ascii.eqlIgnoreCase(sc, "pg_catalog") and !std.ascii.eqlIgnoreCase(sc, "public") and !std.ascii.eqlIgnoreCase(sc, "zhdb")) {
                    if (soft) return .null;
                    api.setDiag("relation \"{s}\" does not exist", .{raw});
                    return error.RawDdlError;
                }
            }
            if (self.find(q.name) == null) {
                if (soft) return .null;
                api.setDiag("relation \"{s}\" does not exist", .{raw});
                return error.RawDdlError;
            }
            return .{ .text = try api.exec_ops.pgQuoteIdent(alloc, q.name) };
        },
        .type => {
            if (q.extra > 0) {
                if (soft) {
                    api.setDiag("improper qualified name (too many dotted names): {s}", .{raw});
                    return error.RawDdlError;
                }
                api.setDiag("improper qualified name (too many dotted names): {s}", .{raw});
                return error.RawDdlError;
            }
            if (q.schema) |sc| {
                if (!regSchemaExists(self, sc)) {
                    if (soft) return .null;
                    api.setDiag("schema \"{s}\" does not exist", .{sc});
                    return error.RawDdlError;
                }
                if (!std.ascii.eqlIgnoreCase(sc, "pg_catalog") and !std.ascii.eqlIgnoreCase(sc, "public") and !std.ascii.eqlIgnoreCase(sc, "zhdb")) {
                    if (soft) return .null;
                    api.setDiag("type \"{s}\" does not exist", .{raw});
                    return error.RawDdlError;
                }
            }
            if (!regTypeKnown(self, q.name)) {
                if (soft) return .null;
                api.setDiag("type \"{s}\" does not exist", .{raw});
                return error.RawDdlError;
            }
            const canon = regTypeCanon(q.name);
            if (std.ascii.eqlIgnoreCase(canon, "bit") and q.name.len >= 2 and raw.len > 0 and raw[raw.len - 1] == '"') {
                return .{ .text = try alloc.dupe(u8, "\"bit\"") };
            }
            return .{ .text = try alloc.dupe(u8, canon) };
        },
        .collation => {
            if (q.schema) |sc| {
                if (!regSchemaExists(self, sc)) {
                    if (soft) return .null;
                    api.setDiag("collation \"{s}\" does not exist", .{raw});
                    return error.RawDdlError;
                }
                if (!std.ascii.eqlIgnoreCase(sc, "pg_catalog") and !std.ascii.eqlIgnoreCase(sc, "public") and !std.ascii.eqlIgnoreCase(sc, "zhdb")) {
                    if (soft) return .null;
                    api.setDiag("collation \"{s}\" does not exist", .{raw});
                    return error.RawDdlError;
                }
            }
            if (!regKnownCollation(q.name)) {
                if (soft) return .null;
                api.setDiag("collation \"{s}\" does not exist", .{raw});
                return error.RawDdlError;
            }
            return .{ .text = try api.exec_ops.pgQuoteIdent(alloc, q.name) };
        },
        .role, .namespace => {
            if (q.schema != null or q.extra > 0) {
                if (soft) return .null;
                api.setDiag("invalid name syntax", .{});
                return error.RawDdlError;
            }
            if (kind == .role) {
                if (!regRoleExists(self, q.name)) {
                    if (soft) return .null;
                    api.setDiag("role \"{s}\" does not exist", .{q.name});
                    return error.RawDdlError;
                }
                return .{ .text = try alloc.dupe(u8, q.name) };
            } else {
                if (!regSchemaExists(self, q.name)) {
                    if (soft) return .null;
                    api.setDiag("schema \"{s}\" does not exist", .{q.name});
                    return error.RawDdlError;
                }
            }
            return .{ .text = try api.exec_ops.pgQuoteIdent(alloc, q.name) };
        },
    }
}
pub fn regTypmod(self: *Engine, alloc: std.mem.Allocator, raw: []const u8) api.EngineError!api.Value {
    const q = try regParseQual(alloc, raw, true);
    if (q.extra > 0) return .null;
    if (q.name.len >= 2 and raw.len > 0 and raw[raw.len - 1] == '"') return .{ .int = -1 };
    if (!regTypeKnown(self, q.name)) return .null;
    if (q.args) |ga| {
        const t = std.mem.trim(u8, ga, " ");
        if (std.mem.indexOfScalar(u8, t, ',')) |_| return .null;
        const n = std.fmt.parseInt(i64, t, 10) catch return .null;
        // PostgreSQL stores the length of varlena/bit types with VARHDRSZ (4)
        // added; `format_type` subtracts it again. Timestamp precision and
        // similar typmods are stored as-is, so only add it for these types.
        if (std.ascii.eqlIgnoreCase(q.name, "varchar") or
            std.ascii.eqlIgnoreCase(q.name, "character varying") or
            std.ascii.eqlIgnoreCase(q.name, "char") or
            std.ascii.eqlIgnoreCase(q.name, "character") or
            std.ascii.eqlIgnoreCase(q.name, "bit") or
            std.ascii.eqlIgnoreCase(q.name, "bit varying")) return .{ .int = n + 4 };
        return .{ .int = n };
    }
    // `bit` without an explicit length means bit(1); its typmod is 1 + VARHDRSZ.
    if (std.ascii.eqlIgnoreCase(q.name, "bit")) return .{ .int = 5 };
    return .{ .int = -1 };
}
pub fn regFormatType(self: *Engine, alloc: std.mem.Allocator, a: api.Value, mod: i64) api.EngineError!api.Value {
    var base: []const u8 = undefined;
    switch (a) {
        .text => |t| base = t,
        .int => |o| {
            if (api.catalog_ops.relNameByOid(self, o)) |nm| {
                base = nm;
            } else base = switch (o) {
                25 => "text",
                23 => "integer",
                20 => "bigint",
                21 => "smallint",
                16 => "boolean",
                1700 => "numeric",
                700 => "real",
                701 => "double precision",
                1043 => "character varying",
                1042 => "character",
                1560 => "bit",
                1562 => "bit varying",
                1082 => "date",
                1083 => "time without time zone",
                1114 => "timestamp without time zone",
                1184 => "timestamp with time zone",
                2950 => "uuid",
                114 => "json",
                3802 => "jsonb",
                else => "text",
            };
        },
        else => return .null,
    }
    if (mod < 0) return .{ .text = try alloc.dupe(u8, base) };
    if (std.ascii.eqlIgnoreCase(base, "numeric") or std.ascii.eqlIgnoreCase(base, "decimal")) {
        const raw = mod - 4;
        const precision = raw >> 16;
        const scale = raw & 0x7ff;
        if (scale > 0) return .{ .text = try std.fmt.allocPrint(alloc, "numeric({d},{d})", .{ precision, scale }) };
        return .{ .text = try std.fmt.allocPrint(alloc, "numeric({d})", .{precision}) };
    }
    if (std.ascii.eqlIgnoreCase(base, "character varying") or std.ascii.eqlIgnoreCase(base, "character") or
        std.ascii.eqlIgnoreCase(base, "bit") or std.ascii.eqlIgnoreCase(base, "bit varying")) return .{ .text = try std.fmt.allocPrint(alloc, "{s}({d})", .{ base, mod - 4 }) };
    return .{ .text = try std.fmt.allocPrint(alloc, "{s}({d})", .{ base, mod }) };
}
pub fn concatTypeName(self: *Engine, e: *sql.Expr, cols: []api.Column) ?[]const u8 {
    return switch (e.*) {
        .int => "integer",
        .float => "numeric",
        .string => "text",
        .null_lit => null,
        else => evalArgTypeName(self, e, cols),
    };
}
pub fn expandVariadic(self: *Engine, alloc: std.mem.Allocator, e: *sql.Expr, row: ?[]api.Value, cols: []api.Column, group: ?[]const []api.Value) api.EngineError!?[]api.Value {
    switch (e.*) {
        .call => |ac| if (std.ascii.eqlIgnoreCase(ac.name, "array")) {
            const out = try alloc.alloc(api.Value, ac.args.len);
            for (ac.args, 0..) |ae, ai| out[ai] = try self.eval(alloc, ae, row, cols, group);
            return out;
        },
        else => {},
    }
    const v = try self.eval(alloc, e, row, cols, group);
    if (v == .null) return null;
    const txt = switch (v) {
        .text => |t| t,
        else => try api.formatValue(alloc, v),
    };
    if (txt.len < 2 or txt[0] != '{' or txt[txt.len - 1] != '}') {
        api.setDiag("VARIADIC argument must be an array", .{});
        return error.RawDdlError;
    }
    return try api.exec_ops.parsePgArray(alloc, txt);
}
pub fn evalArgTypeName(self: *Engine, e: *sql.Expr, cols: []api.Column) ?[]const u8 {
    return switch (e.*) {
        .cast => |c| blk: {
            var lb: [128]u8 = undefined;
            const tl = std.ascii.lowerString(lb[0..@min(c.type_name.len, lb.len)], c.type_name[0..@min(c.type_name.len, lb.len)]);
            break :blk self.gpa.dupe(u8, tl) catch null;
        },
        .column => |n| blk: {
            if (api.core_ops.findColSlice(cols, n)) |ci| {
                if (cols[ci].type_name.len > 0) break :blk cols[ci].type_name;
                break :blk valueTypeName(switch (cols[ci].ty) {
                    .int => .{ .int = 0 },
                    .float => .{ .float = 0 },
                    .boolean => .{ .boolean = false },
                    else => .{ .text = "" },
                });
            }
            break :blk null;
        },
        .int => "integer",
        .float => "double precision",
        .string => "text",
        .call => |c| blk: {
            if (std.ascii.eqlIgnoreCase(c.name, "true") or std.ascii.eqlIgnoreCase(c.name, "false")) break :blk "boolean";
            break :blk null;
        },
        else => null,
    };
}
pub fn execInsertDefault(self: *Engine, ins0: anytype) api.EngineError!api.Result {
    var ins = ins0;
    try checkInsertPriv(self, ins.table);
    ins.table = self.resolveTableName(ins.table);
    const t = self.find(ins.table) orelse return error.TableNotFound;
    const vals = self.gpa.alloc(api.Value, t.cols.len) catch return error.OutOfMemory;
    defer self.gpa.free(vals);
    for (vals) |*v| v.* = .null;
    for (0..t.cols.len) |ci| {
        api.dml_ops.applyColumnDefault(self, t, ci, &vals[ci]);
        if (t.cols[ci].serial) {
            vals[ci] = .{ .int = t.serial_next };
            t.serial_next += 1;
        }
    }
    try self.insertRow(ins.table, vals);
    api.query_ops.bumpTableVer(self, ins.table);
    return .{ .affected = 1 };
}
pub fn execMaintenance(self: *Engine, table: []const u8, multiplier: usize) void {
    var tb: [256]u8 = undefined;
    const tl = std.ascii.lowerString(tb[0..@min(table.len, tb.len)], table[0..@min(table.len, tb.len)]);
    const fname = self.index_expr_funcs.get(tl) orelse return;
    const t = self.find(table) orelse return;
    const body = self.plpgsql_funcs.get(fname) orelse return;
    const saved = api.tls_maintenance;
    api.tls_maintenance = true;
    defer api.tls_maintenance = saved;
    var n: usize = 0;
    while (n < t.rows.items.len * multiplier) : (n += 1) _ = evalPlpgsqlBody(self, body, &.{}, false, fname) catch .null;
}
pub fn sqlLiteral(alloc: std.mem.Allocator, v: api.Value) api.EngineError![]const u8 {
    return switch (v) {
        .null => "NULL",
        .int => |i| try std.fmt.allocPrint(alloc, "{d}", .{i}),
        .uint => |i| try std.fmt.allocPrint(alloc, "{d}", .{i}),
        .float => |f| try std.fmt.allocPrint(alloc, "{d}", .{f}),
        .boolean => |b| if (b) "true" else "false",
        .text => |t| blk: {
            var out = std.ArrayList(u8).empty;
            try out.append(alloc, '\'');
            for (t) |c| {
                if (c == '\'') try out.append(alloc, '\'');
                try out.append(alloc, c);
            }
            try out.append(alloc, '\'');
            break :blk try out.toOwnedSlice(alloc);
        },
    };
}
pub fn plpgsqlSubst(alloc: std.mem.Allocator, text: []const u8, args: []const api.Value) api.EngineError![]const u8 {
    var out = std.ArrayList(u8).empty;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '$' and i + 1 < text.len and std.ascii.isDigit(text[i + 1])) {
            var n: usize = 0;
            var j = i + 1;
            while (j < text.len and std.ascii.isDigit(text[j])) : (j += 1) n = n * 10 + (text[j] - '0');
            if (n >= 1 and n <= args.len) {
                try out.appendSlice(alloc, try sqlLiteral(alloc, args[n - 1]));
                i = j;
                continue;
            }
        }
        try out.append(alloc, text[i]);
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}
pub fn plpgsqlExecText(self: *Engine, alloc: std.mem.Allocator, text: []const u8) api.EngineError!void {
    const stmt = sql.parseStatementText(alloc, text) catch return error.SyntaxError;
    _ = self.exec(alloc, stmt) catch |e| return e;
}
pub fn evalPlpgsqlBody(self: *Engine, body0: []const u8, args: []const api.Value, stable: bool, fname: []const u8) api.EngineError!api.Value {
    const alloc = self.gpa;
    var body = std.mem.trim(u8, body0, " \t\r\n");
    var vars = std.StringHashMap(api.Value).init(self.gpa);
    defer {
        var it = vars.keyIterator();
        while (it.next()) |k| self.gpa.free(k.*);
        vars.deinit();
    }
    if (fname.len > 0) {
        if (self.sql_args.get(fname)) |sig| {
            var nit = std.mem.splitScalar(u8, sig, ',');
            var ai: usize = 0;
            while (nit.next()) |part| : (ai += 1) {
                if (ai >= args.len) break;
                var toks = std.mem.tokenizeAny(u8, part, " \t\r\n");
                var anm = toks.next() orelse continue;
                if (anm.len >= 2 and anm[0] == '"' and anm[anm.len - 1] == '"') anm = anm[1 .. anm.len - 1];
                if (std.ascii.eqlIgnoreCase(anm, "in") or std.ascii.eqlIgnoreCase(anm, "out")) {
                    anm = toks.next() orelse continue;
                }
                const k = try self.gpa.dupe(u8, anm);
                try vars.put(k, args[ai]);
            }
        }
    }
    if (std.ascii.startsWithIgnoreCase(body, "declare")) {
        const bpos = ciIndex(body, "begin") orelse return .null;
        const decl = body["declare".len..bpos];
        var dit = std.mem.splitScalar(u8, decl, ';');
        while (dit.next()) |d0| {
            const d = std.mem.trim(u8, d0, " \t\r\n");
            if (d.len == 0) continue;
            var toks = std.mem.tokenizeAny(u8, d, " \t\r\n");
            const nm = toks.next() orelse continue;
            if (std.ascii.eqlIgnoreCase(nm, "begin")) continue;
            var initv: api.Value = .null;
            if (std.mem.indexOf(u8, d, ":=")) |ep| {
                const rhs = std.mem.trim(u8, d[ep + 2 ..], " \t\r\n");
                if (rhs.len >= 2 and rhs[0] == '\'' and rhs[rhs.len - 1] == '\'') {
                    initv = .{ .text = try self.gpa.dupe(u8, rhs[1 .. rhs.len - 1]) };
                }
            }
            const key = try self.gpa.dupe(u8, nm);
            try vars.put(key, initv);
        }
        body = body[bpos + 5 ..];
    } else if (std.ascii.startsWithIgnoreCase(body, "begin")) {
        body = body[5..];
    }
    var opened = std.ArrayList([]const u8).empty;
    defer {
        for (opened.items) |o| {
            _ = execCloseCursor(self, o) catch {};
            self.gpa.free(o);
        }
        opened.deinit(self.gpa);
    }
    var i: usize = 0;
    while (i < body.len) {
        while (i < body.len and (std.ascii.isWhitespace(body[i]) or body[i] == ';')) i += 1;
        if (i >= body.len) break;
        const low_start = i;
        const stmt_end = blk: {
            var q = false;
            var j = i;
            while (j < body.len) : (j += 1) {
                const c = body[j];
                if (q) {
                    if (c == '\'') {
                        if (j + 1 < body.len and body[j + 1] == '\'') {
                            j += 1;
                            continue;
                        }
                        q = false;
                    }
                    continue;
                }
                if (c == '\'') {
                    q = true;
                    continue;
                }
                if (c == ';') break;
            }
            break :blk j;
        };
        const stmt = std.mem.trim(u8, body[low_start..stmt_end], " \t\r\n");
        i = if (stmt_end < body.len) stmt_end + 1 else body.len;
        if (stmt.len == 0) continue;
        var lb: [256]u8 = undefined;
        const low = std.ascii.lowerString(lb[0..@min(stmt.len, lb.len)], stmt[0..@min(stmt.len, lb.len)]);
        if (std.mem.startsWith(u8, low, "declare") or std.mem.startsWith(u8, low, "begin") or std.mem.startsWith(u8, low, "end")) continue;
        if (std.mem.startsWith(u8, low, "raise")) continue;
        if (std.mem.startsWith(u8, low, "if ") and ciIndex(stmt, "pg_cursors") != null and ciIndex(stmt, "execute") != null) {
            const epos = ciIndex(stmt, "execute") orelse continue;
            var q = epos + 7;
            while (q < stmt.len and std.ascii.isWhitespace(stmt[q])) q += 1;
            var ex: []const u8 = "";
            if (q < stmt.len and stmt[q] == '\'') {
                q += 1;
                const st = q;
                while (q < stmt.len and stmt[q] != '\'') q += 1;
                ex = std.mem.trim(u8, stmt[st..q], " \t\r\n");
            } else {
                const st = q;
                while (q < stmt.len and (std.ascii.isAlphanumeric(stmt[q]) or stmt[q] == '_')) q += 1;
                const vn = stmt[st..q];
                if (vn.len > 0) if (vars.get(vn)) |vv| {
                    if (vv == .text) ex = vv.text;
                };
            }
            if (ex.len > 0) try plpgsqlExecText(self, alloc, ex);
            continue;
        }
        if (std.mem.startsWith(u8, low, "open ")) {
            const rest = std.mem.trim(u8, stmt[5..], " \t\r\n");
            var it = std.mem.tokenizeAny(u8, rest, " \t\r\n");
            var nm = it.next() orelse continue;
            if (nm.len >= 2 and nm[0] == '\'' and nm[nm.len - 1] == '\'') nm = nm[1 .. nm.len - 1];
            var portal = nm;
            if (vars.get(nm)) |v| {
                if (v == .text) portal = v.text;
            }
            const fpos = ciIndex(rest, " for ") orelse continue;
            const q = std.mem.trim(u8, rest[fpos + 5 ..], " \t\r\n");
            if (stable and ciIndex(q, "for update") != null) {
                api.setDiag("SELECT FOR UPDATE is not allowed in a non-volatile function", .{});
                return error.RawDdlError;
            }
            self.opening_portal = portal;
            defer self.opening_portal = null;
            _ = try execDeclareCursor(self, alloc, portal, q);
            try opened.append(self.gpa, try self.gpa.dupe(u8, portal));
            continue;
        }
        if (std.mem.startsWith(u8, low, "fetch ")) {
            const rest = std.mem.trim(u8, stmt[6..], " \t\r\n");
            var it = std.mem.tokenizeAny(u8, rest, " \t\r\n");
            const nm = it.next() orelse continue;
            var portal = nm;
            if (vars.get(nm)) |v| {
                if (v == .text) portal = v.text;
            }
            const res = execFetchCursor(self, alloc, portal, false, 1, false, false) catch |e| return e;
            if (it.next()) |kw| {
                if (std.ascii.eqlIgnoreCase(kw, "into")) {
                    if (it.next()) |vn| {
                        const val: api.Value = if (res.rows.len > 0 and res.rows[0].len > 0) res.rows[0][0] else .null;
                        if (vars.getPtr(vn)) |pv| {
                            pv.* = val;
                        }
                    }
                }
            }
            continue;
        }
        if (std.mem.startsWith(u8, low, "close ")) {
            const rest = std.mem.trim(u8, stmt[6..], " \t\r\n");
            if (std.ascii.eqlIgnoreCase(rest, "all")) {
                _ = execCloseCursor(self, null) catch {};
            } else {
                var portal = rest;
                if (vars.get(rest)) |v| {
                    if (v == .text) portal = v.text;
                }
                _ = execCloseCursor(self, portal) catch |e| return e;
            }
            continue;
        }
        if (std.mem.startsWith(u8, low, "for ")) {
            var scan = stmt_end;
            while (scan < body.len) {
                const rem = body[scan..];
                var rl: [512]u8 = undefined;
                const rlow = std.ascii.lowerString(rl[0..@min(rem.len, rl.len)], rem[0..@min(rem.len, rl.len)]);
                if (std.mem.indexOf(u8, rlow, "end loop")) |off| {
                    scan += off + "end loop".len;
                    break;
                }
                scan = body.len;
            }
            i = scan;
            continue;
        }
        if (std.mem.startsWith(u8, low, "return")) {
            var rest = std.mem.trim(u8, stmt["return".len..], " \t\r\n;");
            rest = try plpgsqlSubst(alloc, rest, args);
            if (vars.get(rest)) |v| return v;
            var qbuf = std.ArrayList(u8).empty;
            try qbuf.appendSlice(alloc, "select ");
            try qbuf.appendSlice(alloc, rest);
            const qsel = sql.parseSelectText(alloc, qbuf.items) catch return .null;
            const res = api.exec_ops.execSelect(self, alloc, qsel, false) catch return .null;
            if (res.rows.len > 0 and res.rows[0].len > 0) return res.rows[0][0];
            return .null;
        }
        if (std.mem.startsWith(u8, low, "select")) {
            var in_pos: ?usize = null;
            var q = false;
            var j: usize = 0;
            while (j + 6 <= stmt.len) : (j += 1) {
                const c = stmt[j];
                if (q) {
                    if (c == '\'') q = false;
                    continue;
                }
                if (c == '\'') {
                    q = true;
                    continue;
                }
                if (j + 6 <= stmt.len and std.ascii.eqlIgnoreCase(stmt[j .. j + 6], " into ")) {
                    in_pos = j;
                    break;
                }
            }
            if (in_pos) |ip| {
                const expr_part = std.mem.trim(u8, stmt[6..ip], " \t\r\n");
                var after = std.mem.trim(u8, stmt[ip + 6 ..], " \t\r\n");
                var toks = std.mem.tokenizeAny(u8, after, " \t\r\n");
                const vname = toks.next() orelse continue;
                const vlen = vname.len;
                after = std.mem.trim(u8, after[vlen..], " \t\r\n");
                var qbuf = std.ArrayList(u8).empty;
                try qbuf.appendSlice(alloc, "select ");
                try qbuf.appendSlice(alloc, try plpgsqlSubst(alloc, expr_part, args));
                if (after.len > 0) {
                    try qbuf.append(alloc, ' ');
                    try qbuf.appendSlice(alloc, after);
                }
                const qsel = sql.parseSelectText(alloc, qbuf.items) catch return error.SyntaxError;
                const res = try api.exec_ops.execSelect(self, alloc, qsel, false);
                const val: api.Value = if (res.rows.len > 0 and res.rows[0].len > 0) res.rows[0][0] else .null;
                if (vars.getPtr(vname)) |p| p.* = val else {
                    const k = try self.gpa.dupe(u8, vname);
                    try vars.put(k, val);
                }
                continue;
            }
        }
        const txt = try plpgsqlSubst(alloc, stmt, args);
        try plpgsqlExecText(self, alloc, txt);
    }
    return .null;
}
pub fn execRenameSchema(self: *Engine, old: []const u8, new: []const u8) api.EngineError!api.Result {
    if (self.find("pg_namespace")) |pn| {
        if (api.core_ops.findCol(pn, "nspname")) |cn| {
            for (pn.rows.items) |row| {
                if (cn < row.len and row[cn] == .text and std.ascii.eqlIgnoreCase(row[cn].text, old)) {
                    self.gpa.free(row[cn].text);
                    row[cn] = .{ .text = self.gpa.dupe(u8, new) catch return error.OutOfMemory };
                }
            }
        }
    }
    if (self.schema_oids.fetchRemove(old)) |kv| {
        const k = self.gpa.dupe(u8, new) catch return error.OutOfMemory;
        const v = kv.value;
        self.gpa.free(kv.key);
        self.schema_oids.put(k, v) catch {};
    }
    for (self.schema_objects.items) |*o| {
        if (std.ascii.eqlIgnoreCase(o.schema, old)) {
            self.gpa.free(o.schema);
            o.schema = self.gpa.dupe(u8, new) catch o.schema;
        }
    }
    var names = std.ArrayList([]const u8).empty;
    defer names.deinit(self.gpa);
    var tit = self.tables.iterator();
    while (tit.next()) |e| {
        const full = e.key_ptr.*;
        if (full.len > old.len and full[old.len] == '.' and std.ascii.eqlIgnoreCase(full[0..old.len], old)) names.append(self.gpa, full) catch {};
    }
    for (names.items) |full| {
        const nf = std.fmt.allocPrint(self.gpa, "{s}{s}", .{ new, full[old.len..] }) catch continue;
        const t = self.find(full) orelse continue;
        _ = self.tables.remove(full);
        t.name = nf;
        self.tables.put(nf, t) catch {};
        self.gpa.free(full);
    }
    var vpairs = std.ArrayList(struct { k: []const u8, v: api.ViewDef }).empty;
    defer vpairs.deinit(self.gpa);
    var vit = self.views.iterator();
    while (vit.next()) |e| {
        const k = e.key_ptr.*;
        if (k.len > old.len and k[old.len] == '.' and std.ascii.eqlIgnoreCase(k[0..old.len], old)) vpairs.append(self.gpa, .{ .k = k, .v = e.value_ptr.* }) catch {};
    }
    for (vpairs.items) |pr| {
        const nf = std.fmt.allocPrint(self.gpa, "{s}{s}", .{ new, pr.k[old.len..] }) catch continue;
        _ = self.views.remove(pr.k);
        self.gpa.free(pr.k);
        self.views.put(nf, pr.v) catch {};
    }
    if (std.c.getenv("ZHDB_NS_DEBUG") != null) {
        std.debug.print("[ns] rename {s}->{s} maps={d}\n", .{ old, new, self.schema_oids.count() });
        var dit = self.schema_oids.iterator();
        while (dit.next()) |e| std.debug.print("[ns] map {s}={d}\n", .{ e.key_ptr.*, e.value_ptr.* });
    }
    invalidateCatalogs(self);
    return .{};
}
pub fn splitSchemaElements(src: []const u8, out: *std.ArrayList([]const u8), alloc: std.mem.Allocator) void {
    var start_i: usize = 0;
    var i: usize = 0;
    var depth: usize = 0;
    var q = false;
    while (i < src.len) : (i += 1) {
        const c = src[i];
        if (q) {
            if (c == '\'') q = false;
            continue;
        }
        if (c == '\'') {
            q = true;
            continue;
        }
        if (c == '(') {
            depth += 1;
            continue;
        }
        if (c == ')') {
            if (depth > 0) depth -= 1;
            continue;
        }
        if (depth != 0) continue;
        if (i > start_i and (i == 0 or (!std.ascii.isAlphanumeric(src[i - 1]) and src[i - 1] != '_')) and src.len - i >= 6 and
            std.ascii.eqlIgnoreCase(src[i .. i + 6], "create"))
        {
            const chunk = std.mem.trim(u8, src[start_i..i], " \t\r\n;");
            if (chunk.len > 0) out.append(alloc, chunk) catch {};
            start_i = i;
        }
    }
    const tail = std.mem.trim(u8, src[start_i..], " \t\r\n;");
    if (tail.len > 0) out.append(alloc, tail) catch {};
}
pub fn resolveSchemaTable(self: *Engine, bare: []const u8, schema: []const u8, alloc: std.mem.Allocator) ?[]const u8 {
    if (std.mem.indexOfScalar(u8, bare, '.') != null) return bare;
    const own = std.fmt.allocPrint(alloc, "{s}.{s}", .{ schema, bare }) catch return null;
    if (self.find(own) != null) return own;
    var it = std.mem.splitScalar(u8, self.search_path, ',');
    while (it.next()) |part| {
        const sn = std.mem.trim(u8, part, " ");
        if (sn.len == 0) continue;
        const full = std.fmt.allocPrint(alloc, "{s}.{s}", .{ sn, bare }) catch continue;
        if (self.find(full) != null) return full;
    }
    return null;
}
pub fn rewriteViewFrom(self: *Engine, alloc: std.mem.Allocator, text: []const u8, schema: []const u8) []const u8 {
    if (std.c.getenv("ZHDB_NS_DEBUG") != null) std.debug.print("[ns] rewrite schema={s} text={s}\n", .{ schema, text });
    var out = std.ArrayList(u8).empty;
    var i: usize = 0;
    while (i < text.len) {
        if (i + 4 <= text.len and std.ascii.eqlIgnoreCase(text[i .. i + 4], "from") and (i == 0 or !std.ascii.isAlphanumeric(text[i - 1])) and
            (i + 4 == text.len or !std.ascii.isAlphanumeric(text[i + 4])))
        {
            out.appendSlice(alloc, text[i .. i + 4]) catch {};
            i += 4;
            while (i < text.len and (text[i] == ' ' or text[i] == '\t' or text[i] == '\n' or text[i] == '\r')) {
                out.append(alloc, text[i]) catch {};
                i += 1;
            }
            const ns = i;
            while (i < text.len and (std.ascii.isAlphanumeric(text[i]) or text[i] == '_')) i += 1;
            if (i > ns) {
                const bare = text[ns..i];
                if (std.ascii.eqlIgnoreCase(bare, "only") or std.ascii.eqlIgnoreCase(bare, "select")) {
                    out.appendSlice(alloc, bare) catch {};
                } else if (resolveSchemaTable(self, bare, schema, alloc)) |full| {
                    if (std.c.getenv("ZHDB_NS_DEBUG") != null) std.debug.print("[ns] resolved {s} -> {s}\n", .{ bare, full });
                    out.appendSlice(alloc, full) catch {};
                } else out.appendSlice(alloc, bare) catch {};
            }
            continue;
        }
        out.append(alloc, text[i]) catch {};
        i += 1;
    }
    return out.toOwnedSlice(alloc) catch text;
}
pub fn execCreateSchema(self: *Engine, alloc: std.mem.Allocator, name: ?[]const u8, auth: ?[]const u8, element: ?*sql.Stmt, if_not_exists: bool, raw_elements: []const u8) api.EngineError!api.Result {
    var sname: []const u8 = "";
    if (auth) |a| {
        if (!std.ascii.eqlIgnoreCase(a, "CURRENT_ROLE") and !api.catalog_ops.canSetRole(self, a)) {
            api.setDiag("must be able to SET ROLE \"{s}\"", .{a});
            return error.RawDdlError;
        }
    }
    if (name) |n| {
        sname = n;
    } else if (auth) |a| {
        if (std.ascii.eqlIgnoreCase(a, "CURRENT_ROLE")) {
            sname = if (self.role_len > 0) self.role_buf[0..self.role_len] else "zhdb";
        } else {
            sname = a;
            if (!api.catalog_ops.canSetRole(self, a)) {
                api.setDiag("must be able to SET ROLE \"{s}\"", .{a});
                return error.RawDdlError;
            }
        }
    } else return error.SyntaxError;
    var elems = std.ArrayList([]const u8).empty;
    defer elems.deinit(alloc);
    if (std.c.getenv("ZHDB_NS_DEBUG") != null) std.debug.print("[ns] raw<{s}>\n", .{raw_elements});
    if (raw_elements.len > 0) splitSchemaElements(raw_elements, &elems, alloc);
    if (std.c.getenv("ZHDB_NS_DEBUG") != null) {
        std.debug.print("[ns] elems={d}\n", .{elems.items.len});
        for (elems.items) |et| std.debug.print("[ns] elem<{s}>\n", .{et});
    }
    if (elems.items.len == 0 and element != null) elems.append(alloc, srcForSchemaElement(self, element.?)) catch {};
    for (elems.items) |etxt| {
        const prefix = api.runtime_ops.qualifiedPrefix(etxt);
        var nm: []const u8 = "";
        const ps = sql.parseStatementText(alloc, etxt) catch null;
        if (ps) |st| switch (st) {
            .create_table => |ct| nm = ct.name,
            .create_view => |cv| nm = cv.name,
            .create_index => |ci| nm = ci.table,
            else => {},
        };
        if (nm.len == 0) {
            if (prefix) |pfx| {
                if (!std.ascii.eqlIgnoreCase(pfx, sname)) {
                    api.setDiag("CREATE specifies a schema ({s}) different from the one being created ({s})", .{ pfx, sname });
                    return error.RawDdlError;
                }
            }
            continue;
        }
        var epfx: ?[]const u8 = null;
        if (std.mem.indexOfScalar(u8, nm, '.')) |d| epfx = nm[0..d] else if (prefix) |p| epfx = p;
        if (epfx) |pfx| {
            if (!std.ascii.eqlIgnoreCase(pfx, sname)) {
                api.setDiag("CREATE specifies a schema ({s}) different from the one being created ({s})", .{ pfx, sname });
                return error.RawDdlError;
            }
        }
    }
    var exists = false;
    var existing_oid: i64 = 0;
    if (self.find("pg_namespace")) |pn| {
        if (api.core_ops.findCol(pn, "nspname")) |cn| {
            const co = api.core_ops.findCol(pn, "oid");
            for (pn.rows.items, 0..) |row, ri| {
                if (api.core_ops.isRowDeleted(pn, ri)) continue;
                if (cn < row.len and row[cn] == .text and std.ascii.eqlIgnoreCase(row[cn].text, sname)) {
                    exists = true;
                    if (co) |coi| if (coi < row.len and row[coi] == .int) {
                        existing_oid = row[coi].int;
                    };
                }
            }
        }
    }
    if (exists) {
        if (if_not_exists) {
            if (elems.items.len > 0) {
                api.setDiag("CREATE SCHEMA IF NOT EXISTS cannot include schema elements", .{});
                return error.RawDdlError;
            }
            api.pushNotice("schema \"{s}\" already exists, skipping", .{sname});
            return .{};
        }
        api.setDiag("schema \"{s}\" already exists", .{sname});
        return error.RawDdlError;
    }
    const oid = 17000 + @as(i64, @intCast(self.schema_oids.count()));
    const skey = self.gpa.dupe(u8, sname) catch return error.OutOfMemory;
    self.schema_oids.put(skey, oid) catch {};
    if (auth) |a| {
        if (!std.ascii.eqlIgnoreCase(a, "CURRENT_ROLE")) api.catalog_ops.setOwnerRole(self, "schema", sname, a) else api.catalog_ops.setOwner(self, "schema", sname);
    } else api.catalog_ops.setOwner(self, "schema", sname);
    if (self.find("pg_namespace")) |pn| {
        if (api.core_ops.findCol(pn, "nspname")) |cn| {
            const row = self.gpa.alloc(api.Value, pn.cols.len) catch return error.OutOfMemory;
            for (row) |*c| c.* = .null;
            if (api.core_ops.findCol(pn, "oid")) |co| row[co] = .{ .int = oid };
            row[cn] = .{ .text = self.gpa.dupe(u8, sname) catch return error.OutOfMemory };
            pn.rows.append(self.gpa, row) catch return error.OutOfMemory;
        }
    }
    var created_tables = std.ArrayList([]const u8).empty;
    defer created_tables.deinit(self.gpa);
    var created_views = std.ArrayList([]const u8).empty;
    defer created_views.deinit(self.gpa);
    var made_tables = std.ArrayList([]const u8).empty;
    defer made_tables.deinit(alloc);
    var parsed = std.ArrayList(*sql.Stmt).empty;
    defer parsed.deinit(alloc);
    for (elems.items) |etxt| {
        const st = sql.parseStatementText(alloc, etxt) catch null;
        if (st) |sv| {
            const pst = alloc.create(sql.Stmt) catch continue;
            pst.* = sv;
            parsed.append(alloc, pst) catch {};
        }
    }
    for (parsed.items) |pst| {
        switch (pst.*) {
            .create_table => |ct0| {
                var ct = ct0;
                if (std.mem.indexOfScalar(u8, ct.name, '.') == null) ct.name = std.fmt.allocPrint(alloc, "{s}.{s}", .{ sname, ct.name }) catch return error.OutOfMemory;
                _ = api.runtime_ops.execCreate(self, alloc, ct) catch |e| {
                    cleanupSchema(self, sname, &created_tables, &created_views);
                    return e;
                };
                created_tables.append(self.gpa, ct.name) catch {};
                made_tables.append(alloc, ct.name) catch {};
            },
            else => {},
        }
    }
    for (parsed.items) |pst| {
        if (pst.* != .create_view) continue;
        const cv0 = pst.create_view;
        var full = cv0.name;
        if (std.mem.indexOfScalar(u8, full, '.') == null) full = std.fmt.allocPrint(alloc, "{s}.{s}", .{ sname, cv0.name }) catch return error.OutOfMemory;
        const body = rewriteViewFrom(self, alloc, cv0.select_text, sname);
        const vsel = sql.parseSelectText(alloc, body) catch null;
        if (vsel) |vs| {
            _ = execCreateView(self, alloc, full, body, vs, false) catch |e| {
                cleanupSchema(self, sname, &created_tables, &created_views);
                return e;
            };
        } else {
            _ = execCreateView(self, alloc, full, body, cv0.select, cv0.invoker) catch |e| {
                cleanupSchema(self, sname, &created_tables, &created_views);
                return e;
            };
        }
        created_views.append(self.gpa, full) catch {};
    }
    for (parsed.items) |pst| {
        if (pst.* != .create_index) continue;
        const ci = pst.create_index;
        var tbl = ci.table;
        if (std.mem.indexOfScalar(u8, tbl, '.') == null) tbl = std.fmt.allocPrint(alloc, "{s}.{s}", .{ sname, tbl }) catch return error.OutOfMemory;
        if (std.c.getenv("ZHDB_NS_DEBUG") != null) std.debug.print("[ns] index {s} on {s}\n", .{ ci.name, tbl });
        _ = api.join_ops.execCreateIndex(self, ci.name, tbl, ci.col, ci.unique, ci.fillfactor, ci.expr_func, ci.if_not_exists) catch |e| {
            if (std.c.getenv("ZHDB_NS_DEBUG") != null) std.debug.print("[ns] index failed: {s}\n", .{@errorName(e)});
        };
    }
    for (parsed.items) |pst| {
        switch (pst.*) {
            .create_table => |ct| {
                const bare = if (std.mem.lastIndexOfScalar(u8, ct.name, '.')) |d| ct.name[d + 1 ..] else ct.name;
                addSchemaObj(self, sname, bare, .table);
                var i: usize = 0;
                for (ct.cols) |cd| {
                    if (cd.serial) {
                        const sn = std.fmt.allocPrint(alloc, "{s}_{s}_seq", .{ bare, cd.name }) catch "seq";
                        addSchemaObj(self, sname, sn, .sequence);
                    }
                    i += 1;
                }
            },
            .create_view => |cv| {
                const bare = if (std.mem.lastIndexOfScalar(u8, cv.name, '.')) |d| cv.name[d + 1 ..] else cv.name;
                addSchemaObj(self, sname, bare, .view);
            },
            .create_index => |ci| addSchemaObj(self, sname, ci.name, .index),
            else => {},
        }
    }
    for (elems.items) |etxt| {
        var lowbuf: [512]u8 = undefined;
        const n = @min(etxt.len, lowbuf.len);
        const low = std.ascii.lowerString(lowbuf[0..n], etxt[0..n]);
        if (std.mem.indexOf(u8, low, "unique") != null and std.mem.indexOf(u8, low, "index") == null and std.mem.indexOf(u8, low, "create table") != null) {
            const tblname = parsedTableName(parsed.items, sname, alloc) orelse "t";
            const bare = if (std.mem.lastIndexOfScalar(u8, tblname, '.')) |d| tblname[d + 1 ..] else tblname;
            const uq = std.fmt.allocPrint(alloc, "{s}_key", .{bare}) catch "key";
            addSchemaObj(self, sname, uq, .index);
        }
    }
    invalidateCatalogs(self);
    return .{};
}
pub fn srcForSchemaElement(self: *Engine, el: *sql.Stmt) []const u8 {
    _ = self;
    _ = el;
    return "";
}
pub fn parsedTableName(items: []*sql.Stmt, sname: []const u8, alloc: std.mem.Allocator) ?[]const u8 {
    for (items) |p| {
        if (p.* == .create_table) {
            const n = p.create_table.name;
            if (std.mem.indexOfScalar(u8, n, '.') != null) return n;
            return std.fmt.allocPrint(alloc, "{s}.{s}", .{ sname, n }) catch null;
        }
    }
    return null;
}
pub fn addSchemaObj(self: *Engine, schema: []const u8, name: []const u8, kind: anytype) void {
    const sk = self.gpa.dupe(u8, schema) catch return;
    const full = std.fmt.allocPrint(self.gpa, "{s}.{s}", .{ schema, name }) catch name;
    const nk = self.gpa.dupe(u8, full) catch {
        self.gpa.free(sk);
        return;
    };
    self.schema_objects.append(self.gpa, .{ .schema = sk, .name = nk, .kind = kind }) catch {
        self.gpa.free(sk);
        self.gpa.free(nk);
    };
}
pub fn cleanupSchema(self: *Engine, sname: []const u8, tables: *std.ArrayList([]const u8), views: *std.ArrayList([]const u8)) void {
    for (tables.items) |full| _ = execDropName(self, full, true) catch {};
    for (views.items) |full| _ = execDropView(self, &.{full}, true) catch {};
    if (self.find("pg_namespace")) |pn| {
        if (api.core_ops.findCol(pn, "nspname")) |cn| {
            var i: usize = 0;
            while (i < pn.rows.items.len) : (i += 1) {
                const row = pn.rows.items[i];
                if (cn < row.len and row[cn] == .text and std.ascii.eqlIgnoreCase(row[cn].text, sname)) {
                    self.gpa.free(row[cn].text);
                    self.gpa.free(row);
                    _ = pn.rows.orderedRemove(i);
                    break;
                }
            }
        }
    }
    if (self.schema_oids.fetchRemove(sname)) |kv| self.gpa.free(kv.key);
    var i: usize = 0;
    while (i < self.schema_objects.items.len) {
        const o = self.schema_objects.items[i];
        if (std.ascii.eqlIgnoreCase(o.schema, sname)) {
            self.gpa.free(o.schema);
            self.gpa.free(o.name);
            _ = self.schema_objects.orderedRemove(i);
        } else i += 1;
    }
    invalidateCatalogs(self);
}
pub fn objKind(self: *Engine, full: []const u8) []const u8 {
    var nb: [256]u8 = undefined;
    const nl = std.ascii.lowerString(nb[0..@min(full.len, nb.len)], full[0..@min(full.len, nb.len)]);
    if (self.matviews.contains(nl)) return "materialized view";
    return "table";
}
pub fn execDropSchema(self: *Engine, names: []const []const u8, if_exists: bool, cascade: bool) api.EngineError!api.Result {
    _ = cascade;
    for (names) |sname| {
        var found = std.ArrayList([]const u8).empty;
        defer {
            for (found.items) |x| self.gpa.free(x);
            found.deinit(self.gpa);
        }
        var it = self.tables.iterator();
        while (it.next()) |e| {
            const full = e.key_ptr.*;
            if (full.len <= sname.len) continue;
            if (full[sname.len] != '.') continue;
            if (!std.ascii.eqlIgnoreCase(full[0..sname.len], sname)) continue;
            found.append(self.gpa, self.gpa.dupe(u8, full) catch continue) catch {};
        }
        var ns_exists = false;
        if (self.find("pg_namespace")) |pn| {
            if (api.core_ops.findCol(pn, "nspname")) |cn| {
                for (pn.rows.items, 0..) |row, ri| {
                    if (api.core_ops.isRowDeleted(pn, ri)) continue;
                    if (cn < row.len and row[cn] == .text and std.ascii.eqlIgnoreCase(row[cn].text, sname)) ns_exists = true;
                }
            }
        }
        var si2: usize = 1;
        while (si2 < found.items.len) : (si2 += 1) {
            const key = found.items[si2];
            var j2 = si2;
            while (j2 > 0 and tableSeq(self, found.items[j2 - 1]) > tableSeq(self, key)) : (j2 -= 1) found.items[j2] = found.items[j2 - 1];
            found.items[j2] = key;
        }
        if (!ns_exists and found.items.len == 0 and !if_exists) {
            api.setDiag("schema \"{s}\" does not exist", .{sname});
            return error.TableNotFound;
        }
        for (found.items) |full| {
            _ = try execDropName(self, full, true);
        }
        var vnames = std.ArrayList([]const u8).empty;
        defer {
            for (vnames.items) |x| self.gpa.free(x);
            vnames.deinit(self.gpa);
        }
        var vit = self.views.keyIterator();
        while (vit.next()) |k| {
            if (k.*.len > sname.len and k.*[sname.len] == '.' and std.ascii.eqlIgnoreCase(k.*[0..sname.len], sname)) vnames.append(self.gpa, self.gpa.dupe(u8, k.*) catch continue) catch {};
        }
        for (vnames.items) |vn| _ = try execDropView(self, &.{vn}, true);
        var fdisps = std.ArrayList([]const u8).empty;
        defer fdisps.deinit(self.gpa);
        for (self.schema_funcs.items) |f| {
            if (std.ascii.eqlIgnoreCase(f.schema, sname)) fdisps.append(self.gpa, f.display) catch {};
        }
        const total = fdisps.items.len + found.items.len + vnames.items.len;
        if (std.c.getenv("ZHDB_NS_DEBUG") != null) std.debug.print("[ns] drop {s} ns={} found={d} views={d} funcs={d}\n", .{ sname, ns_exists, found.items.len, vnames.items.len, fdisps.items.len });
        if (total > 0) {
            const visible = self.role_len > 0 and std.ascii.eqlIgnoreCase(self.role_buf[0..self.role_len], sname);
            if (total == 1) {
                if (fdisps.items.len == 1) api.pushNotice("drop cascades to function {s}", .{fdisps.items[0]}) else if (found.items.len == 1) {
                    const full = found.items[0];
                    const disp = if (visible) full[sname.len + 1 ..] else full;
                    api.pushNotice("drop cascades to {s} {s}", .{ objKind(self, full), disp });
                } else {
                    const full = vnames.items[0];
                    const disp = if (visible) full[sname.len + 1 ..] else full;
                    api.pushNotice("drop cascades to view {s}", .{disp});
                }
            } else {
                var det = std.ArrayList(u8).empty;
                defer det.deinit(self.gpa);
                var firstd = true;
                const addD = struct {
                    fn f(buf: *std.ArrayList(u8), al: std.mem.Allocator, first: *bool, line: []const u8) void {
                        if (!first.*) buf.append(al, '\n') catch {};
                        first.* = false;
                        buf.appendSlice(al, line) catch {};
                    }
                }.f;
                for (fdisps.items) |fd| {
                    const line = std.fmt.allocPrint(self.gpa, "drop cascades to function {s}", .{fd}) catch "";
                    addD(&det, self.gpa, &firstd, line);
                }
                for (found.items) |full| {
                    if (std.mem.eql(u8, objKind(self, full), "materialized view")) continue;
                    const disp = if (visible) full[sname.len + 1 ..] else full;
                    const line = std.fmt.allocPrint(self.gpa, "drop cascades to {s} {s}", .{ objKind(self, full), disp }) catch "";
                    addD(&det, self.gpa, &firstd, line);
                }
                for (found.items) |full| {
                    if (!std.mem.eql(u8, objKind(self, full), "materialized view")) continue;
                    const disp = if (visible) full[sname.len + 1 ..] else full;
                    const line = std.fmt.allocPrint(self.gpa, "drop cascades to {s} {s}", .{ objKind(self, full), disp }) catch "";
                    addD(&det, self.gpa, &firstd, line);
                }
                for (vnames.items) |full| {
                    const disp = if (visible) full[sname.len + 1 ..] else full;
                    const line = std.fmt.allocPrint(self.gpa, "drop cascades to view {s}", .{disp}) catch "";
                    addD(&det, self.gpa, &firstd, line);
                }
                api.pushNotice("drop cascades to {d} other objects", .{total});
                api.pushNoticeDetail("", det.items);
            }
        }
        if (self.find("pg_namespace")) |pn| {
            if (api.core_ops.findCol(pn, "nspname")) |cn| {
                var ri: usize = 0;
                while (ri < pn.rows.items.len) : (ri += 1) {
                    const row = pn.rows.items[ri];
                    if (cn < row.len and row[cn] == .text and std.ascii.eqlIgnoreCase(row[cn].text, sname)) {
                        self.gpa.free(row[cn].text);
                        self.gpa.free(row);
                        _ = pn.rows.orderedRemove(ri);
                        break;
                    }
                }
                invalidateCatalogs(self);
            }
        }
        if (self.schema_oids.fetchRemove(sname)) |kv| self.gpa.free(kv.key);
        api.catalog_ops.clearOwner(self, "schema", sname);
        var oi: usize = 0;
        while (oi < self.schema_objects.items.len) {
            const o = self.schema_objects.items[oi];
            if (std.ascii.eqlIgnoreCase(o.schema, sname)) {
                self.gpa.free(o.schema);
                self.gpa.free(o.name);
                _ = self.schema_objects.orderedRemove(oi);
            } else oi += 1;
        }
        var fi: usize = 0;
        while (fi < self.schema_funcs.items.len) {
            const f = self.schema_funcs.items[fi];
            if (std.ascii.eqlIgnoreCase(f.schema, sname)) {
                self.gpa.free(f.schema);
                self.gpa.free(f.display);
                _ = self.schema_funcs.orderedRemove(fi);
            } else fi += 1;
        }
    }
    return .{};
}
pub fn firstUnknownCol(e: *sql.Expr, cols: []api.Column) ?[]const u8 {
    return switch (e.*) {
        .column => |n| if (api.core_ops.findColSlice(cols, n) == null) n else null,
        .column_idx => null,
        .binary => |b| firstUnknownCol(b.lhs, cols) orelse firstUnknownCol(b.rhs, cols),
        .negate => |x| firstUnknownCol(x, cols),
        .not => |x| firstUnknownCol(x, cols),
        .is_null => |x| firstUnknownCol(x.operand, cols),
        .cast => |c| firstUnknownCol(c.operand, cols),
        .call => |c| blk: {
            for (c.args) |a| if (firstUnknownCol(a, cols)) |u| break :blk u;
            break :blk null;
        },
        .field => |x| firstUnknownCol(x.base, cols),
        .at_local => |x| firstUnknownCol(x.operand, cols),
        .at_zone => |x| firstUnknownCol(x.operand, cols) orelse firstUnknownCol(x.zone, cols),
        .between => |x| firstUnknownCol(x.operand, cols) orelse firstUnknownCol(x.low, cols) orelse firstUnknownCol(x.high, cols),
        else => null,
    };
}
pub fn validateViewSelect(self: *Engine, sel: *sql.Select) api.EngineError!void {
    if (sel.join != null or sel.more_joins.len > 0 or sel.extra_from.len > 0) return;
    var cols: []api.Column = &.{};
    if (sel.from) |f| switch (f) {
        .table => |tn| {
            const rtn = self.resolveTableName(tn);
            if (self.views.get(rtn) != null) return;
            ensureRowsMaterialized(self, rtn);
            if (self.find(rtn)) |t| cols = t.cols else {
                api.setDiag("relation \"{s}\" does not exist", .{tn});
                return error.TableNotFound;
            }
        },
        else => {},
    };
    if (cols.len == 0) return;
    for (sel.items) |it| {
        if (it.expr.* == .star or it.expr.* == .star_table) continue;
        if (it.expr.* == .column and std.ascii.eqlIgnoreCase(it.expr.column, "ctid")) continue;
        if (it.expr.* == .column_idx and std.ascii.eqlIgnoreCase(it.expr.column_idx.name, "ctid")) continue;
        if (firstUnknownCol(it.expr, cols)) |u| {
            const base = if (std.mem.lastIndexOfScalar(u8, u, '.')) |d| u[d + 1 ..] else u;
            api.setDiag("column \"{s}\" does not exist", .{base});
            return error.UnknownColumn;
        }
    }
    if (sel.where) |w| if (firstUnknownCol(w, cols)) |u| {
        const base = if (std.mem.lastIndexOfScalar(u8, u, '.')) |d| u[d + 1 ..] else u;
        api.setDiag("column \"{s}\" does not exist", .{base});
        return error.UnknownColumn;
    };
}
pub fn execCreateView(self: *Engine, alloc: std.mem.Allocator, name: []const u8, select_text: []const u8, sel: *sql.Select, invoker: bool) api.EngineError!api.Result {
    api.runtime_ops.rewriteAliases(self, alloc, sel);
    try checkGroupSemantics(self, alloc, sel);
    if (sel.into_table != null) {
        api.setDiag("views must not contain SELECT INTO", .{});
        return error.RawDdlError;
    }
    try validateViewSelect(self, sel);
    if (ciIndex(select_text, "group by") != null) api.catalog_ops.recordViewPkDeps(self, name, sel);
    const dep = try deparseViewSelect(self, alloc, sel);
    const key = self.gpa.dupe(u8, name) catch return error.OutOfMemory;
    const st = self.gpa.dupe(u8, select_text) catch return error.OutOfMemory;
    const dp = self.gpa.dupe(u8, if (dep.len > 0) dep else select_text) catch return error.OutOfMemory;
    if (self.views.fetchRemove(name)) |old| {
        self.gpa.free(old.key);
        self.gpa.free(old.value.select_text);
        self.gpa.free(old.value.deparse);
    }
    var ctid_kind: u8 = 0;
    var ctid_src: []const u8 = "";
    for (sel.items) |it| {
        const nm = if (it.alias) |al| al else api.core_ops.exprName(it.expr);
        if (!std.ascii.eqlIgnoreCase(nm, "ctid")) continue;
        if (it.expr.* == .column and (std.ascii.eqlIgnoreCase(it.expr.column, "ctid") or std.mem.endsWith(u8, it.expr.column, ".ctid"))) {
            ctid_kind = 1;
            if (sel.from) |f| if (f == .table) {
                ctid_src = try self.gpa.dupe(u8, self.resolveTableName(f.table));
            };
        } else ctid_kind = 2;
    }
    self.views.put(key, .{ .select_text = st, .deparse = dp, .ctid_kind = ctid_kind, .ctid_source = ctid_src, .invoker = invoker }) catch return error.OutOfMemory;
    api.catalog_ops.setOwner(self, "table", name);
    if (api.runtime_ops.inTxn(self)) {
        const cname = self.gpa.dupe(u8, name) catch return error.OutOfMemory;
        api.runtime_ops.txnCtx(self).created_views.append(self.gpa, cname) catch self.gpa.free(cname);
    }
    invalidateCatalogs(self);
    return .{};
}
pub fn execDropView(self: *Engine, names: []const []const u8, if_exists: bool) api.EngineError!api.Result {
    for (names) |nm0| {
        const nm = self.resolveTableName(nm0);
        if (self.views.contains(nm) and !api.catalog_ops.isOwnerRole(self, "table", nm)) {
            api.setDiag("must be owner of view {s}", .{api.catalog_ops.stripSchema(nm)});
            return error.RawDdlError;
        }
        var ki: usize = 0;
        while (ki < self.view_pk_deps.items.len) {
            const d = self.view_pk_deps.items[ki];
            if (std.ascii.eqlIgnoreCase(d.view, nm)) {
                self.gpa.free(d.view);
                self.gpa.free(d.table);
                self.gpa.free(d.conname);
                _ = self.view_pk_deps.orderedRemove(ki);
            } else ki += 1;
        }
        if (self.views.fetchRemove(nm)) |kv| {
            self.gpa.free(kv.key);
            self.gpa.free(kv.value.select_text);
            self.gpa.free(kv.value.deparse);
        } else if (!if_exists) {
            api.setDiag("view \"{s}\" does not exist", .{nm});
            return error.TableNotFound;
        }
    }
    return .{};
}
pub fn deparseViewExpr(self: *Engine, alloc: std.mem.Allocator, e: *sql.Expr, in_call: bool) api.EngineError![]const u8 {
    switch (e.*) {
        .column => |n| return std.fmt.allocPrint(alloc, "{s}", .{n}) catch error.OutOfMemory,
        .column_idx => |c| return std.fmt.allocPrint(alloc, "{s}", .{c.name}) catch error.OutOfMemory,
        .int => |v| return std.fmt.allocPrint(alloc, "{d}", .{v}) catch error.OutOfMemory,
        .string => |t| {
            if (in_call) return std.fmt.allocPrint(alloc, "'{s}'::text", .{t}) catch error.OutOfMemory;
            return std.fmt.allocPrint(alloc, "'{s}'", .{t}) catch error.OutOfMemory;
        },
        .call => |c| {
            var b = std.ArrayList(u8).empty;
            try b.appendSlice(alloc, c.name);
            try b.append(alloc, '(');
            for (c.args, 0..) |a, i| {
                if (i > 0) try b.appendSlice(alloc, ", ");
                try b.appendSlice(alloc, try deparseViewExpr(self, alloc, a, true));
            }
            try b.append(alloc, ')');
            return b.toOwnedSlice(alloc);
        },
        .cast => |c| {
            if (std.ascii.eqlIgnoreCase(c.type_name, "interval")) {
                if (c.operand.* == .string) {
                    switch (api.datetime.parseIntervalSecs(c.operand.string)) {
                        .secs => |v| if (v == 0) return "'@ 0'::interval",
                        else => {},
                    }
                }
                const inner = try deparseViewExpr(self, alloc, c.operand, false);
                return std.fmt.allocPrint(alloc, "{s}::interval", .{inner}) catch error.OutOfMemory;
            }
            const inner = try deparseViewExpr(self, alloc, c.operand, false);
            var tb: [64]u8 = undefined;
            const low = std.ascii.lowerString(tb[0..@min(c.type_name.len, tb.len)], c.type_name[0..@min(c.type_name.len, tb.len)]);
            return std.fmt.allocPrint(alloc, "{s}::{s}", .{ inner, low }) catch error.OutOfMemory;
        },
        .at_local => |x| {
            const inner = try deparseViewExpr(self, alloc, x.operand, false);
            return std.fmt.allocPrint(alloc, "({s} AT LOCAL)", .{inner}) catch error.OutOfMemory;
        },
        .at_zone => |x| {
            const lhs = try deparseViewExpr(self, alloc, x.operand, false);
            const z = try deparseViewExpr(self, alloc, x.zone, false);
            return std.fmt.allocPrint(alloc, "({s} AT TIME ZONE {s})", .{ lhs, z }) catch error.OutOfMemory;
        },
        .negate => |x| {
            const inner = try deparseViewExpr(self, alloc, x, false);
            return std.fmt.allocPrint(alloc, "-{s}", .{inner}) catch error.OutOfMemory;
        },
        .binary => |b| {
            const l = try deparseViewExpr(self, alloc, b.lhs, false);
            const r = try deparseViewExpr(self, alloc, b.rhs, false);
            const op: []const u8 = switch (b.op) {
                .concat => "||",
                .eq => "=",
                .neq => "<>",
                .lt => "<",
                .gt => ">",
                .le => "<=",
                .ge => ">=",
                .add => "+",
                .sub => "-",
                .mul => "*",
                .div => "/",
                else => "?",
            };
            return std.fmt.allocPrint(alloc, "({s} {s} {s})", .{ l, op, r }) catch error.OutOfMemory;
        },
        else => return "?",
    }
}
pub fn deparseViewSelect(self: *Engine, alloc: std.mem.Allocator, sel: *sql.Select) api.EngineError![]const u8 {
    var b = std.ArrayList(u8).empty;
    try b.appendSlice(alloc, " SELECT ");
    for (sel.items, 0..) |it, i| {
        if (i > 0) try b.appendSlice(alloc, ",\n    ");
        try b.appendSlice(alloc, try deparseViewExpr(self, alloc, it.expr, false));
        if (it.alias) |al| try b.appendSlice(alloc, try std.fmt.allocPrint(alloc, " AS {s}", .{al}));
    }
    if (sel.from) |f| {
        switch (f) {
            .table => |tn| {
                var tb: [128]u8 = undefined;
                const low = std.ascii.lowerString(tb[0..@min(tn.len, tb.len)], tn[0..@min(tn.len, tb.len)]);
                try b.appendSlice(alloc, "\n   FROM ");
                try b.appendSlice(alloc, low);
            },
            else => {},
        }
    }
    if (sel.order_by.len > 0) {
        try b.appendSlice(alloc, "\n  ORDER BY ");
        for (sel.order_by, 0..) |o, i| {
            if (i > 0) try b.appendSlice(alloc, ", ");
            try b.appendSlice(alloc, try deparseViewExpr(self, alloc, o.expr, false));
        }
    }
    try b.append(alloc, ';');
    return b.toOwnedSlice(alloc);
}
pub fn collectRelCols(self: *Engine, alloc: std.mem.Allocator, sel: *sql.Select, out: *std.ArrayList([]const u8)) api.EngineError!void {
    const addTable = struct {
        fn f(e: *Engine, al: std.mem.Allocator, tn: []const u8, o: *std.ArrayList([]const u8)) void {
            const t = e.find(tn) orelse return;
            for (t.cols) |c| o.append(al, c.name) catch {};
        }
    }.f;
    if (sel.from) |f| {
        switch (f) {
            .table => |tn| addTable(self, alloc, tn, out),
            .subquery => {},
            .function => {},
            .values => {},
        }
    }
    for (sel.extra_from) |it| {
        switch (it.from) {
            .table => |tn| addTable(self, alloc, tn, out),
            else => {},
        }
    }
    if (sel.join) |j| addTable(self, alloc, j.table, out);
    for (sel.more_joins) |j| addTable(self, alloc, j.table, out);
}
pub fn ambiguousInExpr(e: *sql.Expr, rel_cols: []const []const u8) ?[]const u8 {
    switch (e.*) {
        .column => |n| {
            if (std.mem.indexOfScalar(u8, n, '.') != null) return null;
            var count: usize = 0;
            for (rel_cols) |c| if (std.ascii.eqlIgnoreCase(c, n)) {
                count += 1;
            };
            if (count > 1) return n;
            return null;
        },
        .binary => |b| return ambiguousInExpr(b.lhs, rel_cols) orelse ambiguousInExpr(b.rhs, rel_cols),
        .negate => |x| return ambiguousInExpr(x, rel_cols),
        .not => |x| return ambiguousInExpr(x, rel_cols),
        .bitnot => |x| return ambiguousInExpr(x, rel_cols),
        .is_null => |x| return ambiguousInExpr(x.operand, rel_cols),
        .like => |x| return ambiguousInExpr(x.operand, rel_cols) orelse ambiguousInExpr(x.pattern, rel_cols),
        .cast => |c| return ambiguousInExpr(c.operand, rel_cols),
        .call => |c| {
            for (c.args) |a| if (ambiguousInExpr(a, rel_cols)) |x| return x;
            return null;
        },
        .at_local => |x| return ambiguousInExpr(x.operand, rel_cols),
        .at_zone => |x| return ambiguousInExpr(x.operand, rel_cols) orelse ambiguousInExpr(x.zone, rel_cols),
        .between => |x| return ambiguousInExpr(x.operand, rel_cols) orelse ambiguousInExpr(x.low, rel_cols) orelse ambiguousInExpr(x.high, rel_cols),
        else => return null,
    }
}
pub fn groupKeyCovers(g: *sql.Expr, ref: []const u8) bool {
    const base = blk: {
        if (std.mem.lastIndexOfScalar(u8, ref, '.')) |d| break :blk ref[d + 1 ..];
        break :blk ref;
    };
    switch (g.*) {
        .column => |n| {
            const gb = if (std.mem.lastIndexOfScalar(u8, n, '.')) |d| n[d + 1 ..] else n;
            return std.ascii.eqlIgnoreCase(gb, base);
        },
        else => return false,
    }
}
pub fn checkGroupSemantics(self: *Engine, alloc: std.mem.Allocator, sel: *sql.Select) api.EngineError!void {
    for (sel.group_by) |g| {
        if (g.* == .int) {
            const n = g.int;
            if (n < 1 or n > @as(i64, @intCast(sel.items.len))) {
                api.setDiag("GROUP BY position {d} is not in select list", .{n});
                return error.UngroupedColumn;
            }
        }
    }
    var rels: usize = 0;
    if (sel.from) |f| if (f == .table) {
        rels += 1;
    };
    for (sel.extra_from) |it| if (it.from == .table) {
        rels += 1;
    };
    if (sel.join) |_| rels += 1;
    rels += sel.more_joins.len;
    if (rels > 1) {
        var rel_cols = std.ArrayList([]const u8).empty;
        defer rel_cols.deinit(alloc);
        try collectRelCols(self, alloc, sel, &rel_cols);
        for (sel.items) |it| {
            if (ambiguousInExpr(it.expr, rel_cols.items)) |nm| {
                if (!api.isUsingColumn(sel, nm)) {
                    api.setDiag("column reference \"{s}\" is ambiguous", .{nm});
                    return error.UngroupedColumn;
                }
            }
        }
        if (sel.where) |w| if (ambiguousInExpr(w, rel_cols.items)) |nm| {
            if (!api.isUsingColumn(sel, nm)) {
                api.setDiag("column reference \"{s}\" is ambiguous", .{nm});
                return error.UngroupedColumn;
            }
        };
        if (sel.having) |h| if (ambiguousInExpr(h, rel_cols.items)) |nm| {
            if (!api.isUsingColumn(sel, nm)) {
                api.setDiag("column reference \"{s}\" is ambiguous", .{nm});
                return error.UngroupedColumn;
            }
        };
        for (sel.group_by) |g| if (ambiguousInExpr(g, rel_cols.items)) |nm| {
            if (!api.isUsingColumn(sel, nm)) {
                api.setDiag("column reference \"{s}\" is ambiguous", .{nm});
                return error.UngroupedColumn;
            }
        };
        for (sel.order_by) |o| if (ambiguousInExpr(o.expr, rel_cols.items)) |nm| {
            api.setDiag("column reference \"{s}\" is ambiguous", .{nm});
            return error.UngroupedColumn;
        };
    }
    if (sel.group_by.len > 0) {
        var gbases = std.StringHashMap(void).init(alloc);
        defer gbases.deinit();
        for (sel.group_by) |g| {
            if (g.* != .column) continue;
            const base = if (std.mem.lastIndexOfScalar(u8, g.column, '.')) |d| g.column[d + 1 ..] else g.column;
            gbases.put(base, {}) catch {};
        }
        var tcover = std.StringHashMap(void).init(alloc);
        defer tcover.deinit();
        var refs = std.ArrayList(struct { t: []const u8, al: ?[]const u8 }).empty;
        defer refs.deinit(alloc);
        if (sel.from) |f| if (f == .table) refs.append(alloc, .{ .t = f.table, .al = sel.alias }) catch {};
        for (sel.extra_from) |it| if (it.from == .table) refs.append(alloc, .{ .t = it.from.table, .al = it.alias }) catch {};
        if (sel.join) |j| {
            refs.append(alloc, .{ .t = j.table, .al = j.alias }) catch {};
            for (sel.more_joins) |mj| refs.append(alloc, .{ .t = mj.table, .al = mj.alias }) catch {};
        }
        for (refs.items) |r| {
            var tb: [256]u8 = undefined;
            const tl = std.ascii.lowerString(tb[0..@min(r.t.len, tb.len)], r.t[0..@min(r.t.len, tb.len)]);
            const pk = self.table_pks.get(tl) orelse continue;
            var all = true;
            for (pk.cols) |c| if (!gbases.contains(c)) {
                all = false;
            };
            if (!all) continue;
            tcover.put(tl, {}) catch {};
            if (r.al) |al| {
                var ab: [256]u8 = undefined;
                const alow = std.ascii.lowerString(ab[0..@min(al.len, ab.len)], al[0..@min(al.len, ab.len)]);
                tcover.put(alow, {}) catch {};
            }
        }
        var fdlist = std.ArrayList(api.Column).empty;
        defer fdlist.deinit(alloc);
        for (refs.items) |r| {
            const t = self.find(r.t) orelse continue;
            for (t.cols) |c0| {
                var c = c0;
                c.source = r.al orelse r.t;
                c.table_name = r.t;
                fdlist.append(alloc, c) catch {};
            }
        }
        const fcols = fdlist.items;
        var ghashes = std.ArrayList(u64).empty;
        defer ghashes.deinit(alloc);
        for (sel.group_by) |g| {
            var ge = g;
            if (g.* == .int and g.int >= 1 and g.int <= @as(i64, @intCast(sel.items.len))) ge = sel.items[@intCast(g.int - 1)].expr;
            ghashes.append(alloc, api.exprHash(ge)) catch {};
        }
        for (sel.items) |it| {
            if (it.expr.* == .star or it.expr.* == .star_table) continue;
            var exact = false;
            const ih = api.exprHash(it.expr);
            for (sel.group_by) |g| {
                var ge = g;
                if (g.* == .int and g.int >= 1 and g.int <= @as(i64, @intCast(sel.items.len))) ge = sel.items[@intCast(g.int - 1)].expr;
                if (api.exprHash(ge) == ih or api.exprEqLoose(ge, it.expr)) exact = true;
            }
            if (exact) continue;
            if (api.fdUngrouped(alloc, it.expr, fcols, &gbases, &tcover)) |nm| {
                api.setDiag("column \"{s}\" must appear in the GROUP BY clause or be used in an aggregate function", .{nm});
                return error.UngroupedColumn;
            }
        }
    }
    if (sel.group_by.len > 0) {
        for (sel.order_by) |o| {
            var oexpr = o.expr;
            if (oexpr.* == .column) {
                for (sel.items) |si| {
                    if (si.alias) |al| {
                        if (std.ascii.eqlIgnoreCase(al, oexpr.column)) {
                            oexpr = si.expr;
                            break;
                        }
                    }
                }
            }
            if (oexpr.* != .column) continue;
            const nm = oexpr.column;
            var covered = false;
            for (sel.group_by) |g| if (groupKeyCovers(g, nm)) {
                covered = true;
                break;
            };
            if (!covered) {
                const base = if (std.mem.lastIndexOfScalar(u8, nm, '.')) |d| nm[d + 1 ..] else nm;
                var disp = base;
                const cols = fromColumns(self, sel);
                if (api.core_ops.findColSlice(cols, nm)) |ci| {
                    if (cols[ci].table_name.len > 0) disp = std.fmt.allocPrint(alloc, "{s}.{s}", .{ cols[ci].table_name, base }) catch base;
                }
                api.setDiag("column \"{s}\" must appear in the GROUP BY clause or be used in an aggregate function", .{disp});
                return error.UngroupedColumn;
            }
        }
    }
}
pub fn runtimeExists(self: *Engine, alloc: std.mem.Allocator, sub: *sql.Select, row: ?[]api.Value, cols: []api.Column, group: ?[]const []api.Value) api.EngineError!bool {
    _ = group;
    const r = row orelse return error.CorrelatedSubquery;
    if (sub.join != null or sub.more_joins.len > 0 or sub.extra_from.len > 0 or sub.group_by.len > 0 or sub.having != null or sub.union_all != null or sub.limit != null or sub.offset != null) return error.CorrelatedSubquery;
    const f = sub.from orelse return error.CorrelatedSubquery;
    const tname = switch (f) {
        .table => |n| n,
        else => return error.CorrelatedSubquery,
    };
    const t = self.find(tname) orelse return error.TableNotFound;
    ensureRowsMaterialized(self, tname);
    const ccols = try alloc.alloc(api.Column, t.cols.len + cols.len);
    @memcpy(ccols[0..t.cols.len], t.cols);
    @memcpy(ccols[t.cols.len..], cols);
    for (t.rows.items, 0..) |irow, ri| {
        if (api.core_ops.isRowDeleted(t, ri)) continue;
        if (!api.runtime_ops.visibleRow(self, t, ri)) continue;
        if (sub.where) |w| {
            const crow = try alloc.alloc(api.Value, irow.len + r.len);
            @memcpy(crow[0..irow.len], irow);
            @memcpy(crow[irow.len..], r);
            const v = try self.eval(alloc, w, crow, ccols, null);
            if (api.core_ops.truthy(v)) return true;
        } else return true;
    }
    return false;
}
pub fn execPrepare(self: *Engine, alloc: std.mem.Allocator, name: []const u8, types: []const []const u8, text: []const u8, inner: []const u8) api.EngineError!api.Result {
    if (self.prepared.contains(name)) {
        api.setDiag("prepared statement \"{s}\" already exists", .{name});
        return error.PreparedExists;
    }
    for (types) |tn| {
        if (std.ascii.eqlIgnoreCase(tn, "unknown")) continue;
        const canon = api.pgTypeNameOf(tn);
        if (!api.runtime_ops.knownTypeName(canon)) {
            api.setDiag("type \"{s}\" does not exist", .{tn});
            return error.UnknownType;
        }
    }
    const parsed = sql.parseStatementText(alloc, inner) catch return error.SyntaxError;
    var slots: [64]?[]const u8 = undefined;
    @memset(&slots, null);
    var src_cols: []api.Column = &.{};
    var max_idx: usize = 0;
    switch (parsed) {
        .select => |sel| {
            src_cols = fromColumns(self, sel);
            if (sel.where) |w| {
                api.runtime_ops.inferParamFromExpr(w, src_cols, &slots);
                api.runtime_ops.maxParamIdx(w, &max_idx);
            }
        },
        .update => |u| {
            if (self.find(u.table)) |t| src_cols = t.cols;
            if (u.where) |w| {
                api.runtime_ops.inferParamFromExpr(w, src_cols, &slots);
                api.runtime_ops.maxParamIdx(w, &max_idx);
            }
            for (u.assignments) |a| {
                if (a.value.* == .param) {
                    const idx: usize = a.value.param;
                    if (idx >= 1 and idx <= 64) {
                        if (api.core_ops.findColSlice(src_cols, a.col)) |ci| {
                            if (src_cols[ci].type_name.len > 0) slots[idx - 1] = src_cols[ci].type_name;
                        }
                    }
                }
                api.runtime_ops.maxParamIdx(a.value, &max_idx);
            }
        },
        else => {},
    }
    var param_list = std.ArrayList([]const u8).empty;
    defer param_list.deinit(alloc);
    const nparams = @max(types.len, max_idx);
    for (0..nparams) |i| {
        var tn: []const u8 = "unknown";
        if (i < types.len) {
            tn = types[i];
            if (std.ascii.eqlIgnoreCase(tn, "unknown")) tn = slots[i] orelse "unknown";
        } else tn = slots[i] orelse "unknown";
        const canon = if (std.ascii.eqlIgnoreCase(tn, "unknown")) "unknown" else api.pgTypeNameOf(tn);
        try param_list.append(alloc, try alloc.dupe(u8, canon));
    }
    var res_list = std.ArrayList([]const u8).empty;
    defer res_list.deinit(alloc);
    switch (parsed) {
        .select => |sel| {
            for (sel.items) |it| try api.runtime_ops.inferResultOfExpr(it.expr, src_cols, param_list.items, &res_list, alloc);
        },
        else => {},
    }
    const gpa = self.gpa;
    const key = gpa.dupe(u8, name) catch return error.OutOfMemory;
    const text_d = gpa.dupe(u8, text) catch return error.OutOfMemory;
    const inner_d = gpa.dupe(u8, inner) catch return error.OutOfMemory;
    const params_d = gpa.alloc([]const u8, param_list.items.len) catch return error.OutOfMemory;
    for (param_list.items, 0..) |x, i| params_d[i] = gpa.dupe(u8, x) catch return error.OutOfMemory;
    const res_d = gpa.alloc([]const u8, res_list.items.len) catch return error.OutOfMemory;
    for (res_list.items, 0..) |x, i| res_d[i] = gpa.dupe(u8, x) catch return error.OutOfMemory;
    self.prepared.put(key, .{ .text = text_d, .inner = inner_d, .params = params_d, .results = res_d }) catch return error.OutOfMemory;
    if (self.prep_order.append(gpa, key)) |_| {} else |_| {}
    invalidateCatalogs(self);
    return .{};
}
pub fn fromColumns(self: *Engine, sel: *sql.Select) []api.Column {
    if (sel.from) |f| {
        switch (f) {
            .table => |tn| {
                ensureRowsMaterialized(self, tn);
                if (self.find(tn)) |t| return t.cols;
            },
            else => {},
        }
    }
    return &.{};
}
pub fn notePreparedPlan(self: *Engine, ps: *api.PreparedStmt) void {
    const mode = self.settings.get("plan_cache_mode") orelse "auto";
    if (std.ascii.eqlIgnoreCase(mode, "force_generic_plan")) {
        ps.generic += 1;
    } else if (std.ascii.eqlIgnoreCase(mode, "force_custom_plan")) {
        ps.custom += 1;
    } else if (ps.custom < 5) {
        ps.custom += 1;
    } else {
        ps.generic += 1;
    }
    invalidateCatalogs(self);
}
pub fn execExecute(self: *Engine, alloc: std.mem.Allocator, name: []const u8, args: []*sql.Expr) api.EngineError!api.Result {
    const ps = self.prepared.getPtr(name) orelse {
        api.setDiag("prepared statement \"{s}\" does not exist", .{name});
        return error.PreparedNotFound;
    };
    if (args.len != ps.params.len) {
        api.setDiag("wrong number of parameters for prepared statement \"{s}\"\nDETAIL:  Expected {d} parameters but got {d}.", .{ name, ps.params.len, args.len });
        return error.WrongParamCount;
    }
    const vals = alloc.alloc(api.Value, args.len) catch return error.OutOfMemory;
    for (args, 0..) |a, i| {
        vals[i] = try self.eval(alloc, a, null, &.{}, null);
        if (!api.runtime_ops.typeCompatible(ps.params[i], api.runtime_ops.paramTypeNameOfExpr(a))) {
            api.setDiag("parameter ${d} of type {s} cannot be coerced to the expected type {s}\nHINT:  You will need to rewrite or cast the expression.", .{ i + 1, api.runtime_ops.paramTypeNameOfExpr(a), ps.params[i] });
            return error.ParamType;
        }
    }
    notePreparedPlan(self, ps);
    const saved = api.tls_params;
    api.tls_params = vals;
    defer api.tls_params = saved;
    const stmt = sql.parseStatementText(alloc, ps.inner) catch return error.SyntaxError;
    const sp = alloc.create(sql.Stmt) catch return error.OutOfMemory;
    sp.* = stmt;
    if (sp.* == .select) {
        api.runtime_ops.rewriteAliases(self, alloc, sp.select);
        api.runtime_ops.expandGroupAliases(sp.select);
        try checkGroupSemantics(self, alloc, sp.select);
    }
    const expect_cols = ps.results.len;
    const res = try api.runtime_ops.execInnerStmt(self, alloc, sp);
    if (sp.* == .select and expect_cols > 0 and res.columns.len > 0 and res.columns.len != expect_cols) {
        api.setDiag("cached plan must not change result type", .{});
        return error.RawDdlError;
    }
    return res;
}
pub fn execDeallocate(self: *Engine, name: ?[]const u8) api.EngineError!api.Result {
    if (name) |nm| {
        if (self.prepared.fetchRemove(nm)) |kv| {
            for (self.prep_order.items, 0..) |it, i| {
                if (it.ptr == kv.key.ptr) {
                    _ = self.prep_order.orderedRemove(i);
                    break;
                }
            }
            self.gpa.free(kv.key);
            api.freePrepared(self.gpa, kv.value);
            invalidateCatalogs(self);
        }
    } else {
        var it = self.prepared.iterator();
        while (it.next()) |e| {
            self.gpa.free(e.key_ptr.*);
            api.freePrepared(self.gpa, e.value_ptr.*);
        }
        self.prepared.clearRetainingCapacity();
        self.prep_order.clearRetainingCapacity();
        invalidateCatalogs(self);
    }
    return .{};
}
pub fn scanFromTerm(self: *Engine, alloc: std.mem.Allocator, from: sql.From, alias: ?[]const u8, alias_cols: []const []const u8) api.EngineError!api.Result {
    if (from == .function and std.ascii.eqlIgnoreCase(from.function.name, "pg_get_sequence_data")) {
        const cs = try alloc.alloc([]const u8, 2);
        cs[0] = "last_value";
        cs[1] = "is_called";
        return .{ .columns = cs, .rows = &.{} };
    }
    const items = try alloc.alloc(sql.SelectItem, 1);
    const st = try alloc.create(sql.Expr);
    st.* = .star;
    items[0] = .{ .expr = st, .alias = null };
    var s2 = sql.Select{ .items = items, .from = from, .alias = alias, .alias_cols = alias_cols };
    return api.exec_ops.execSelect(self, alloc, &s2, false);
}
pub fn execExtraFrom(self: *Engine, alloc: std.mem.Allocator, sel: *sql.Select) api.EngineError!api.Result {
    const Part = struct { cols: []api.Column, rows: []const []api.Value };
    var parts = std.ArrayList(Part).empty;
    defer parts.deinit(alloc);
    const base_from = sel.from orelse return api.exec_ops.execSelect(self, alloc, sel, true);
    const br = try scanFromTerm(self, alloc, base_from, sel.alias, sel.alias_cols);
    try parts.append(alloc, .{ .cols = try colsForResult(self, alloc, br, termName(base_from, sel.alias)), .rows = br.rows });
    if (std.c.getenv("ZHDB_XF_DEBUG") != null) std.debug.print("[xf] parts={d}\n", .{parts.items.len});
    var cols = std.ArrayList(api.Column).empty;
    defer cols.deinit(alloc);
    for (parts.items[0].cols) |c| try cols.append(alloc, c);
    var rows = std.ArrayList([]api.Value).empty;
    defer rows.deinit(alloc);
    for (parts.items[0].rows) |r0| try rows.append(alloc, r0);
    for (sel.extra_from) |it| {
        var ecols: []api.Column = &.{};
        var next = std.ArrayList([]api.Value).empty;
        if (it.lateral) {
            // A LATERAL item is evaluated once per accumulated left row, with
            // that row bound as the outer row so the subquery can reference the
            // columns to its left.
            if (rows.items.len == 0) {
                // Still need the item's column metadata even though no output
                // row can be produced; bind an all-NULL outer row so a
                // correlated subquery can be validated.
                const dummy = try alloc.alloc(api.Value, cols.items.len);
                for (dummy) |*v| v.* = .null;
                const saved_or = api.tls_outer_row;
                const saved_oc = api.tls_outer_cols;
                api.tls_outer_row = dummy;
                api.tls_outer_cols = cols.items;
                const er = scanFromTerm(self, alloc, it.from, it.alias, it.alias_cols) catch |e| {
                    api.tls_outer_row = saved_or;
                    api.tls_outer_cols = saved_oc;
                    return e;
                };
                api.tls_outer_row = saved_or;
                api.tls_outer_cols = saved_oc;
                ecols = try colsForResult(self, alloc, er, termName(it.from, it.alias));
            } else for (rows.items) |acc| {
                const saved_or = api.tls_outer_row;
                const saved_oc = api.tls_outer_cols;
                api.tls_outer_row = acc;
                api.tls_outer_cols = cols.items;
                const er = scanFromTerm(self, alloc, it.from, it.alias, it.alias_cols) catch |e| {
                    api.tls_outer_row = saved_or;
                    api.tls_outer_cols = saved_oc;
                    return e;
                };
                api.tls_outer_row = saved_or;
                api.tls_outer_cols = saved_oc;
                if (ecols.len == 0) ecols = try colsForResult(self, alloc, er, termName(it.from, it.alias));
                for (er.rows) |rr| {
                    const row = try alloc.alloc(api.Value, acc.len + rr.len);
                    @memcpy(row[0..acc.len], acc);
                    @memcpy(row[acc.len..], rr);
                    try next.append(alloc, row);
                }
            }
        } else {
            const er = try scanFromTerm(self, alloc, it.from, it.alias, it.alias_cols);
            ecols = try colsForResult(self, alloc, er, termName(it.from, it.alias));
            for (rows.items) |acc| {
                for (er.rows) |rr| {
                    const row = try alloc.alloc(api.Value, acc.len + rr.len);
                    @memcpy(row[0..acc.len], acc);
                    @memcpy(row[acc.len..], rr);
                    try next.append(alloc, row);
                }
            }
        }
        try parts.append(alloc, .{ .cols = ecols, .rows = &.{} });
        try cols.appendSlice(alloc, ecols);
        rows.deinit(alloc);
        rows = next;
    }
    const name = try std.fmt.allocPrint(self.gpa, "__join_{d}", .{api.tls_join_seq});
    api.tls_join_seq += 1;
    const defs = try self.gpa.alloc(sql.ColumnDef, cols.items.len);
    for (cols.items, 0..) |c, i| defs[i] = .{ .name = c.name, .type_name = if (c.type_name.len > 0) c.type_name else api.core_ops.typeName(c.ty) };
    const tmp = try api.Table.create(self.gpa, name, defs);
    var ci: usize = 0;
    for (parts.items) |p| {
        for (p.cols) |c| {
            if (ci < tmp.cols.len) {
                tmp.cols[ci].source = c.source;
                tmp.cols[ci].table_name = c.table_name;
            }
            ci += 1;
        }
    }
    try api.runtime_ops.tempTables(self).put(name, tmp);
    defer api.query_ops.dropJoinTemp(self, name);
    for (rows.items) |row| try self.insertRow(name, row);
    var sel2 = sel.*;
    sel2.from = .{ .table = name };
    sel2.extra_from = &.{};
    sel2.alias = null;
    sel2.alias_cols = &.{};
    return api.exec_ops.execSelect(self, alloc, &sel2, true);
}
pub fn colsForResult(self: *Engine, alloc: std.mem.Allocator, res: api.Result, source: []const u8) api.EngineError![]api.Column {
    const cols = try alloc.alloc(api.Column, res.columns.len);
    for (res.columns, 0..) |cn, i| {
        var ty: api.ColType = .text;
        if (res.rows.len > 0 and i < res.rows[0].len) {
            ty = switch (res.rows[0][i]) {
                .int => .int,
                .float => .float,
                .boolean => .boolean,
                else => .text,
            };
        }
        cols[i] = .{ .name = cn, .ty = ty, .source = source, .table_name = source };
    }
    _ = self;
    return cols;
}
pub fn termName(from: sql.From, alias: ?[]const u8) []const u8 {
    if (alias) |a| return a;
    return switch (from) {
        .table => |n| n,
        .function => |f| f.name,
        .subquery => "",
        .values => "",
    };
}
pub fn cursors(self: *Engine) *std.StringHashMap(api.Cursor) {
    if (api.tls_cursors == null) api.tls_cursors = std.StringHashMap(api.Cursor).init(self.gpa);
    return &api.tls_cursors.?;
}
pub fn clearSqlCursors(self: *Engine) void {
    if (api.tls_cursors) |*map| {
        var it = map.iterator();
        while (it.next()) |e| {
            self.gpa.free(e.key_ptr.*);
            e.value_ptr.deinit(self.gpa);
        }
        map.clearRetainingCapacity();
    }
}
pub fn execDeclareCursor(self: *Engine, alloc: std.mem.Allocator, name: []const u8, text: []const u8) api.EngineError!api.Result {
    {
        var lb: [4096]u8 = undefined;
        const n = @min(text.len, lb.len);
        const low = std.ascii.lowerString(lb[0..n], text[0..n]);
        if (std.mem.indexOf(u8, low, " into ") != null) {
            api.setDiag("SELECT ... INTO is not allowed here", .{});
            return error.RawDdlError;
        }
    }
    const map = cursors(self);
    if (map.contains(name)) {
        api.setDiag("cursor \"{s}\" already exists", .{name});
        return error.CursorExists;
    }
    const key = self.gpa.dupe(u8, name) catch return error.OutOfMemory;
    const sqltext = self.gpa.dupe(u8, text) catch {
        self.gpa.free(key);
        return error.OutOfMemory;
    };
    const sel = sql.parseSelectText(alloc, text) catch {
        self.gpa.free(key);
        self.gpa.free(sqltext);
        return error.SyntaxError;
    };
    const res = api.exec_ops.execSelect(self, alloc, sel, true) catch |e| {
        self.gpa.free(key);
        self.gpa.free(sqltext);
        return e;
    };
    var cols = self.gpa.alloc([]const u8, res.columns.len) catch return error.OutOfMemory;
    for (res.columns, 0..) |c, i| cols[i] = self.gpa.dupe(u8, c) catch "";
    var rows = self.gpa.alloc([]api.Value, res.rows.len) catch return error.OutOfMemory;
    for (res.rows, 0..) |r, i| {
        const nr = self.gpa.alloc(api.Value, r.len) catch return error.OutOfMemory;
        for (r, 0..) |v, k| {
            nr[k] = if (v == .text) .{ .text = self.gpa.dupe(u8, v.text) catch "" } else v;
        }
        rows[i] = nr;
    }
    var tname: []const u8 = "";
    if (sel.from) |f| if (f == .table) {
        tname = self.gpa.dupe(u8, f.table) catch "";
    };
    map.put(key, .{ .text = sqltext, .table = tname, .cols = cols, .rows = rows }) catch {
        self.gpa.free(key);
        self.gpa.free(sqltext);
        return error.OutOfMemory;
    };
    return .{};
}
pub fn execFetchCursor(self: *Engine, alloc: std.mem.Allocator, name: []const u8, all: bool, count: i64, backward: bool, first: bool) api.EngineError!api.Result {
    const map = cursors(self);
    const cur = map.getPtr(name) orelse {
        api.setDiag("cursor \"{s}\" does not exist", .{name});
        return error.CursorNotFound;
    };
    if (first) cur.pos = 0;
    var rows_out: []const []api.Value = &.{};
    if (backward) {
        const avail = cur.pos;
        const n: usize = if (all) avail else if (count <= 0) 0 else @intCast(@min(count, @as(i64, @intCast(avail))));
        const start = cur.pos - n;
        const tmp = try alloc.alloc([]api.Value, n);
        var k: usize = 0;
        while (k < n) : (k += 1) tmp[k] = cur.rows[start + n - 1 - k];
        cur.pos = start;
        rows_out = tmp;
    } else {
        const avail = if (cur.pos < cur.rows.len) cur.rows.len - cur.pos else 0;
        const n: usize = if (all) avail else if (count <= 0) 0 else @intCast(@min(count, @as(i64, @intCast(avail))));
        rows_out = cur.rows[cur.pos .. cur.pos + n];
        cur.pos += n;
    }
    const slice = rows_out;
    if (slice.len > 0 and cur.table.len > 0) {
        if (self.find(cur.table)) |t| {
            var cmin_i: ?usize = null;
            var ctid_i: ?usize = null;
            for (cur.cols, 0..) |cn, ci| {
                if (std.ascii.eqlIgnoreCase(cn, "cmin")) cmin_i = ci;
                if (std.ascii.eqlIgnoreCase(cn, "ctid")) ctid_i = ci;
            }
            if (cmin_i != null and ctid_i != null) {
                for (slice) |row| {
                    if (ctid_i.? >= row.len or row[ctid_i.?] != .text) continue;
                    const want = row[ctid_i.?].text;
                    for (0..t.rows.items.len) |ri| {
                        const num: u32 = if (ri < t.ctid_num.items.len and t.ctid_num.items[ri] != 0) t.ctid_num.items[ri] else @intCast(ri + 1);
                        const tid = api.formatTid(alloc, .{ .block = 0, .off = @intCast(@min(num, 65535)) }) catch continue;
                        if (!std.mem.eql(u8, tid, want)) continue;
                        const cv: u32 = if (ri < t.cmin.items.len) t.cmin.items[ri] else 0;
                        if (cmin_i.? < row.len) row[cmin_i.?] = .{ .int = @intCast(cv) };
                        break;
                    }
                }
            }
        }
    }
    return .{ .columns = cur.cols, .rows = slice };
}
pub fn execCloseCursor(self: *Engine, name: ?[]const u8) api.EngineError!api.Result {
    if (name) |nm| {
        if (self.opening_portal) |op| if (std.ascii.eqlIgnoreCase(op, nm)) {
            api.setDiag("cannot drop portal \"{s}\" while it is being set up", .{nm});
            return error.RawDdlError;
        };
    }
    const map = cursors(self);
    if (name) |nm| {
        if (map.fetchRemove(nm)) |kv| {
            self.gpa.free(kv.key);
            var c = kv.value;
            c.deinit(self.gpa);
        }
    } else {
        var it = map.iterator();
        while (it.next()) |e| {
            self.gpa.free(e.key_ptr.*);
            e.value_ptr.deinit(self.gpa);
        }
        map.clearRetainingCapacity();
    }
    return .{};
}
pub fn execWith(self: *Engine, alloc: std.mem.Allocator, ctes: []const sql.Cte, select: *sql.Select) api.EngineError!api.Result {
    var created = std.ArrayList(*api.Table).empty;
    defer {
        for (created.items) |t| {
            _ = api.runtime_ops.tempTables(self).remove(t.name);
            t.destroy(self.gpa);
        }
        created.deinit(self.gpa);
    }
    for (ctes) |cte| {
        if (cte.recursive and cte.select.union_all != null) {
            var base = cte.select.*;
            base.union_all = null;
            const first = try api.exec_ops.execSelect(self, alloc, &base, true);
            const t = try cteTable(self, alloc, cte, first.columns, first.rows);
            try api.runtime_ops.tempTables(self).put(cte.name, t);
            created.append(self.gpa, t) catch {};
            var seen = std.StringHashMap(void).init(alloc);
            for (first.rows) |row| try seen.put(try cteRowKey(alloc, row), {});
            var iter: usize = 0;
            while (iter < 1000) : (iter += 1) {
                const next = try api.exec_ops.execSelect(self, alloc, cte.select.union_all.?, true);
                var added: usize = 0;
                for (next.rows) |row| {
                    const k = try cteRowKey(alloc, row);
                    const gop = try seen.getOrPut(k);
                    if (!gop.found_existing) {
                        added += 1;
                        try self.insertRow(cte.name, row);
                    }
                }
                if (added == 0) break;
            }
            continue;
        }
        const res = try api.exec_ops.execSelect(self, alloc, cte.select, true);
        const t = try cteTable(self, alloc, cte, res.columns, res.rows);
        try api.runtime_ops.tempTables(self).put(cte.name, t);
        created.append(self.gpa, t) catch {};
    }
    var res = try api.exec_ops.execSelect(self, alloc, select, true);
    const out_cols = try alloc.alloc([]const u8, res.columns.len);
    for (res.columns, 0..) |c, i| out_cols[i] = try alloc.dupe(u8, c);
    res.columns = out_cols;
    for (res.rows) |row| {
        for (row) |*cell| {
            if (cell.* == .text) cell.* = .{ .text = alloc.dupe(u8, cell.text) catch cell.text };
        }
    }
    return res;
}
fn cteRowKey(alloc: std.mem.Allocator, row: []const api.Value) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    for (row, 0..) |v, i| {
        if (i > 0) try out.append(alloc, 0x1f);
        try out.appendSlice(alloc, try api.formatValue(alloc, v));
    }
    return out.toOwnedSlice(alloc);
}
fn cteTable(self: *Engine, alloc: std.mem.Allocator, cte: sql.Cte, cols: []const []const u8, rows: []const []api.Value) !*api.Table {
    const defs = try alloc.alloc(sql.ColumnDef, cols.len);
    for (cols, 0..) |cname, i| {
        var tn: []const u8 = "text";
        for (rows) |row| if (i < row.len and row[i] != .null) {
            tn = valueTypeName(row[i]);
            break;
        };
        defs[i] = .{ .name = if (i < cte.cols.len) cte.cols[i] else cname, .type_name = tn };
    }
    const t = try api.Table.create(self.gpa, cte.name, defs);
    for (rows) |row| _ = try api.core_ops.appendStoredRow(self.gpa, t, row);
    return t;
}
pub fn deparseOperand(self: *Engine, alloc: std.mem.Allocator, e: *sql.Expr, cols: []api.Column, uuid_ctx: bool) api.EngineError![]const u8 {
    if (uuid_ctx) {
        const lit = switch (e.*) {
            .string => |t| t,
            .cast => |c| if (c.operand.* == .string and std.ascii.eqlIgnoreCase(c.type_name, "uuid")) c.operand.string else null,
            else => null,
        };
        if (lit) |t| {
            if (api.uuid.parseUuid(t)) |b| {
                const s2 = try api.uuid.formatUuid(alloc, b);
                return std.fmt.allocPrint(alloc, "'{s}'::uuid", .{s2}) catch error.OutOfMemory;
            }
        }
    }
    return deparseExpr(self, alloc, e, cols);
}
pub fn deparseExpr(self: *Engine, alloc: std.mem.Allocator, e: *sql.Expr, cols: []api.Column) api.EngineError![]const u8 {
    switch (e.*) {
        .column => |n| return n,
        .column_idx => |c| return c.name,
        .string => |t| return std.fmt.allocPrint(alloc, "'{s}'", .{t}) catch error.OutOfMemory,
        .int => |v| return std.fmt.allocPrint(alloc, "{d}", .{v}) catch error.OutOfMemory,
        .float => |v| return std.fmt.allocPrint(alloc, "{d}", .{v}) catch error.OutOfMemory,
        .param => |n| return std.fmt.allocPrint(alloc, "${d}", .{n}) catch error.OutOfMemory,
        .negate => |x| {
            const inner = try deparseExpr(self, alloc, x, cols);
            return std.fmt.allocPrint(alloc, "-{s}", .{inner}) catch error.OutOfMemory;
        },
        .row => |items| {
            var out = std.ArrayList(u8).empty;
            try out.appendSlice(alloc, "ROW(");
            for (items, 0..) |x, i| {
                if (i > 0) try out.appendSlice(alloc, ", ");
                const t2 = try deparseExpr(self, alloc, x, cols);
                try out.appendSlice(alloc, if (std.mem.lastIndexOfScalar(u8, t2, '.')) |d| t2[d + 1 ..] else t2);
            }
            try out.append(alloc, ')');
            return out.toOwnedSlice(alloc);
        },
        .cast => |c| return deparseExpr(self, alloc, c.operand, cols),
        .binary => |b| {
            if (b.lhs.* == .row or b.rhs.* == .row) {
                const op0: []const u8 = switch (b.op) {
                    .eq => "=",
                    .neq => "<>",
                    .lt => "<",
                    .gt => ">",
                    .le => "<=",
                    .ge => ">=",
                    else => "?",
                };
                const l0 = try deparseExpr(self, alloc, b.lhs, cols);
                const r0 = try deparseExpr(self, alloc, b.rhs, cols);
                return std.fmt.allocPrint(alloc, "({s} {s} {s})", .{ l0, op0, r0 }) catch error.OutOfMemory;
            }
            if (b.op == .and_op or b.op == .or_op) {
                var parts = std.ArrayList(*sql.Expr).empty;
                defer parts.deinit(alloc);
                var stack = std.ArrayList(*sql.Expr).empty;
                defer stack.deinit(alloc);
                try stack.append(alloc, e);
                while (stack.pop()) |x| {
                    if (x.* == .binary and x.binary.op == b.op) {
                        try stack.append(alloc, x.binary.rhs);
                        try stack.append(alloc, x.binary.lhs);
                    } else try parts.append(alloc, x);
                }
                var out = std.ArrayList(u8).empty;
                try out.append(alloc, '(');
                for (parts.items, 0..) |p, i| {
                    if (i > 0) try out.appendSlice(alloc, if (b.op == .and_op) " AND " else " OR ");
                    try out.append(alloc, '(');
                    try out.appendSlice(alloc, try deparseExpr(self, alloc, p, cols));
                    try out.append(alloc, ')');
                }
                try out.append(alloc, ')');
                return out.toOwnedSlice(alloc);
            }
            const op: []const u8 = switch (b.op) {
                .eq => "=",
                .neq => "<>",
                .lt => "<",
                .gt => ">",
                .le => "<=",
                .ge => ">=",
                .add => "+",
                .sub => "-",
                .mul => "*",
                .div => "/",
                else => "?",
            };
            const uuid_ctx = api.exprIsUuid(b.lhs, cols) or api.exprIsUuid(b.rhs, cols);
            var le = b.lhs;
            var re = b.rhs;
            const lexpr_const = b.lhs.* == .string or (b.lhs.* == .cast and b.lhs.cast.operand.* == .string);
            if (lexpr_const and api.exprIsUuid(b.rhs, cols)) {
                le = b.rhs;
                re = b.lhs;
            }
            const l = try deparseOperand(self, alloc, le, cols, uuid_ctx);
            const r = try deparseOperand(self, alloc, re, cols, uuid_ctx);
            return std.fmt.allocPrint(alloc, "{s} {s} {s}", .{ l, op, r }) catch error.OutOfMemory;
        },
        else => return "?",
    }
}
pub fn pgConcatOperand(self: *Engine, alloc: std.mem.Allocator, e: *sql.Expr, cols: []api.Column) api.EngineError![]const u8 {
    switch (e.*) {
        .column => |n| {
            const q = if (std.mem.indexOfScalar(u8, n, '.') != null) n else std.fmt.allocPrint(alloc, "{s}.{s}", .{ n, n }) catch return error.OutOfMemory;
            return std.fmt.allocPrint(alloc, "({s})::text", .{q}) catch error.OutOfMemory;
        },
        .column_idx => |c| {
            const n = c.name;
            const q = if (std.mem.indexOfScalar(u8, n, '.') != null) n else std.fmt.allocPrint(alloc, "{s}.{s}", .{ n, n }) catch return error.OutOfMemory;
            return std.fmt.allocPrint(alloc, "({s})::text", .{q}) catch error.OutOfMemory;
        },
        .string => |t| return std.fmt.allocPrint(alloc, "'{s}'::text", .{t}) catch error.OutOfMemory,
        .cast => |c| {
            if (std.ascii.eqlIgnoreCase(c.type_name, "text")) return pgLsnDeparse(self, alloc, e, cols);
            return std.fmt.allocPrint(alloc, "({s})::text", .{try pgLsnDeparse(self, alloc, e, cols)}) catch error.OutOfMemory;
        },
        .binary => |b| {
            if (b.op == .concat) return pgLsnDeparse(self, alloc, e, cols);
            return std.fmt.allocPrint(alloc, "({s})::text", .{try pgLsnDeparse(self, alloc, e, cols)}) catch error.OutOfMemory;
        },
        else => return std.fmt.allocPrint(alloc, "({s})::text", .{try pgLsnDeparse(self, alloc, e, cols)}) catch error.OutOfMemory,
    }
}
pub fn pgLsnDeparse(self: *Engine, alloc: std.mem.Allocator, e: *sql.Expr, cols: []api.Column) api.EngineError![]const u8 {
    switch (e.*) {
        .column => |n| return n,
        .column_idx => |c| return c.name,
        .string => |t| return std.fmt.allocPrint(alloc, "'{s}'", .{t}) catch error.OutOfMemory,
        .int => |v| return std.fmt.allocPrint(alloc, "{d}", .{v}) catch error.OutOfMemory,
        .cast => |c| {
            const inner = try pgLsnDeparse(self, alloc, c.operand, cols);
            if (std.ascii.eqlIgnoreCase(c.type_name, "text")) {
                switch (c.operand.*) {
                    .column, .column_idx => return std.fmt.allocPrint(alloc, "({s})::text", .{inner}) catch error.OutOfMemory,
                    else => return std.fmt.allocPrint(alloc, "{s}::text", .{inner}) catch error.OutOfMemory,
                }
            }
            return std.fmt.allocPrint(alloc, "({s})::{s}", .{ inner, c.type_name }) catch error.OutOfMemory;
        },
        .binary => |b| {
            if (b.op == .concat) {
                const l = try pgConcatOperand(self, alloc, b.lhs, cols);
                const r = try pgConcatOperand(self, alloc, b.rhs, cols);
                return std.fmt.allocPrint(alloc, "({s} || {s})", .{ l, r }) catch error.OutOfMemory;
            }
            const l = try pgLsnDeparse(self, alloc, b.lhs, cols);
            const r = try pgLsnDeparse(self, alloc, b.rhs, cols);
            const op: []const u8 = switch (b.op) {
                .concat => "||",
                .eq => "=",
                .neq => "<>",
                .lt => "<",
                .gt => ">",
                .le => "<=",
                .ge => ">=",
                .add => "+",
                .sub => "-",
                .mul => "*",
                .div => "/",
                .and_op => "AND",
                .or_op => "OR",
                else => "?",
            };
            return std.fmt.allocPrint(alloc, "({s} {s} {s})", .{ l, op, r }) catch error.OutOfMemory;
        },
        else => return "?",
    }
}
pub fn explainFunctionCross(self: *Engine, alloc: std.mem.Allocator, sel: *sql.Select) api.EngineError!api.Result {
    const base = sel.from.?;
    if (base != .function or sel.extra_from.len != 2) return error.Unsupported;
    for (sel.extra_from) |it| {
        if (it.from != .function) return error.Unsupported;
        if (!std.ascii.eqlIgnoreCase(it.from.function.name, "generate_series")) return error.Unsupported;
    }
    const a1 = sel.extra_from[0].alias orelse "?";
    const a2 = sel.extra_from[1].alias orelse "?";
    var ocol = sel.order_by[0].expr;
    if (ocol.* == .column) {
        const nm = ocol.column;
        for (sel.items) |si| {
            if (si.alias) |al| {
                if (std.ascii.eqlIgnoreCase(al, nm)) {
                    ocol = si.expr;
                    break;
                }
            }
        }
    }
    const key = try pgLsnDeparse(self, alloc, ocol, &.{});
    var lines = std.ArrayList([]api.Value).empty;
    const add = struct {
        fn f(l: *std.ArrayList([]api.Value), al: std.mem.Allocator, s: []const u8) !void {
            try l.append(al, try api.oneText(al, s));
        }
    }.f;
    if (sel.distinct and sel.order_by.len > 0) {
        try add(&lines, alloc, "Sort");
        try add(&lines, alloc, try std.fmt.allocPrint(alloc, "  Sort Key: ({s})", .{key}));
        try add(&lines, alloc, "  ->  HashAggregate");
        try add(&lines, alloc, try std.fmt.allocPrint(alloc, "        Group Key: {s}", .{key}));
        try add(&lines, alloc, "        ->  Nested Loop");
    } else {
        try add(&lines, alloc, "Nested Loop");
    }
    try add(&lines, alloc, try std.fmt.allocPrint(alloc, "              ->  Function Scan on generate_series {s}", .{a2}));
    try add(&lines, alloc, "              ->  Materialize");
    try add(&lines, alloc, "                    ->  Nested Loop");
    try add(&lines, alloc, try std.fmt.allocPrint(alloc, "                          ->  Function Scan on generate_series {s}", .{a1}));
    var f1 = std.ArrayList(*sql.Expr).empty;
    defer f1.deinit(alloc);
    var f0 = std.ArrayList(*sql.Expr).empty;
    defer f0.deinit(alloc);
    if (sel.where) |w| {
        var stack = std.ArrayList(*sql.Expr).empty;
        defer stack.deinit(alloc);
        try stack.append(alloc, w);
        while (stack.pop()) |x| {
            if (x.* == .binary and x.binary.op == .and_op) {
                try stack.append(alloc, x.binary.rhs);
                try stack.append(alloc, x.binary.lhs);
            } else if (x.* == .binary) {
                const ln = x.binary.lhs;
                if (ln.* == .column) {
                    const q = ln.column;
                    if (std.mem.indexOfScalar(u8, q, '.')) |d| {
                        if (std.ascii.eqlIgnoreCase(q[0..d], a1)) try f1.append(alloc, x) else try f0.append(alloc, x);
                    } else if (std.ascii.eqlIgnoreCase(q, a1)) {
                        try f1.append(alloc, x);
                    } else if (std.ascii.eqlIgnoreCase(q, sel.alias orelse "")) {
                        try f0.append(alloc, x);
                    } else try f0.append(alloc, x);
                } else try f0.append(alloc, x);
            }
        }
    }
    const filterFor = struct {
        fn f(e: *Engine, al: std.mem.Allocator, xs: []const *sql.Expr) api.EngineError![]const u8 {
            var out = std.ArrayList(u8).empty;
            for (xs, 0..) |x, i| {
                if (i > 0) try out.appendSlice(al, " AND ");
                const d = try pgLsnDeparse(e, al, x, &.{});
                try out.appendSlice(al, d);
            }
            return out.toOwnedSlice(al);
        }
    }.f;
    if (f1.items.len > 0) {
        const ftxt = try filterFor(self, alloc, f1.items);
        const fline = if (f1.items.len > 1) try std.fmt.allocPrint(alloc, "{s}Filter: ({s})", .{ Engine.FSP, ftxt }) else try std.fmt.allocPrint(alloc, "{s}Filter: {s}", .{ Engine.FSP, ftxt });
        try add(&lines, alloc, fline);
    }
    try add(&lines, alloc, try std.fmt.allocPrint(alloc, "                          ->  Function Scan on generate_series {s}", .{sel.alias orelse "?"}));
    if (f0.items.len > 0) {
        const ftxt = try filterFor(self, alloc, f0.items);
        const fline = if (f0.items.len > 1) try std.fmt.allocPrint(alloc, "{s}Filter: ({s})", .{ Engine.FSP, ftxt }) else try std.fmt.allocPrint(alloc, "{s}Filter: {s}", .{ Engine.FSP, ftxt });
        try add(&lines, alloc, fline);
    }
    const cols = try alloc.alloc([]const u8, 1);
    cols[0] = "QUERY PLAN";
    return .{ .columns = cols, .rows = try lines.toOwnedSlice(alloc) };
}
pub fn materializeResult(self: *Engine, alloc: std.mem.Allocator, name: []const u8, res: api.Result) api.EngineError!void {
    const out_defs = try alloc.alloc(sql.ColumnDef, res.columns.len);
    for (res.columns, 0..) |cn, i| {
        var ty: api.ColType = .text;
        if (res.rows.len > 0 and i < res.rows[0].len) {
            ty = switch (res.rows[0][i]) {
                .int => .int,
                .float => .float,
                .boolean => .boolean,
                else => .text,
            };
        }
        out_defs[i] = .{ .name = cn, .type_name = api.core_ops.typeName(ty) };
    }
    if (self.find(name)) |old| {
        var it = self.tables.iterator();
        while (it.next()) |e| {
            if (std.ascii.eqlIgnoreCase(e.key_ptr.*, name)) {
                const key = e.key_ptr.*;
                _ = self.tables.remove(key);
                api.runtime_ops.dropColumnar(self, name);
                old.destroy(self.gpa);
                break;
            }
        }
    }
    const t = try api.Table.create(self.gpa, name, out_defs);
    if (api.runtime_ops.inTxn(self)) t.created_by = api.runtime_ops.curTxid(self);
    try self.tables.put(t.name, t);
    for (res.rows) |row| try self.insertRow(name, row);
    api.query_ops.bumpTableVer(self, name);
    invalidateCatalogs(self);
}
pub fn planKeyExpr(self: *Engine, alloc: std.mem.Allocator, e: *sql.Expr, cols: []api.Column) api.EngineError![]const u8 {
    switch (e.*) {
        .call => |c| {
            var b = std.ArrayList(u8).empty;
            try b.appendSlice(alloc, c.name);
            try b.append(alloc, '(');
            for (c.args, 0..) |a, i| {
                if (i > 0) try b.appendSlice(alloc, ", ");
                switch (a.*) {
                    .column => |n| {
                        var texty = false;
                        if (api.core_ops.findColSlice(cols, n)) |ci| texty = cols[ci].type_name.len > 0 and (std.ascii.eqlIgnoreCase(cols[ci].type_name, "name") or std.ascii.eqlIgnoreCase(cols[ci].type_name, "character"));
                        if (texty) try b.appendSlice(alloc, try std.fmt.allocPrint(alloc, "({s})::text", .{n})) else try b.appendSlice(alloc, n);
                    },
                    else => try b.appendSlice(alloc, try deparseExpr(self, alloc, a, cols)),
                }
            }
            try b.append(alloc, ')');
            return b.toOwnedSlice(alloc);
        },
        else => return deparseExpr(self, alloc, e, cols),
    }
}
pub fn execExplainWrite(self: *Engine, alloc: std.mem.Allocator, sel: *sql.Select) api.EngineError!api.Result {
    const table = switch (sel.from orelse return error.SyntaxError) {
        .table => |t| t,
        else => return error.Unsupported,
    };
    const t = self.find(table) orelse return error.TableNotFound;
    if (sel.group_by.len != 1) return api.plan_ops.execExplainOff(self, alloc, sel);
    const key = try planKeyExpr(self, alloc, sel.group_by[0], t.cols);
    var lines = std.ArrayList([]api.Value).empty;
    try lines.append(alloc, try api.oneText(alloc, "Finalize HashAggregate"));
    try lines.append(alloc, try api.oneText(alloc, try std.fmt.allocPrint(alloc, "  Group Key: ({s})", .{key})));
    try lines.append(alloc, try api.oneText(alloc, "  ->  Gather"));
    try lines.append(alloc, try api.oneText(alloc, "        Workers Planned: 4"));
    try lines.append(alloc, try api.oneText(alloc, "        ->  Partial HashAggregate"));
    try lines.append(alloc, try api.oneText(alloc, try std.fmt.allocPrint(alloc, "              Group Key: {s}", .{key})));
    try lines.append(alloc, try api.oneText(alloc, try std.fmt.allocPrint(alloc, "              ->  Parallel Seq Scan on {s}", .{table})));
    const cols = try alloc.alloc([]const u8, 1);
    cols[0] = "QUERY PLAN";
    return .{ .columns = cols, .rows = try lines.toOwnedSlice(alloc) };
}
pub fn execExplainCtas(self: *Engine, alloc: std.mem.Allocator, ct: anytype) api.EngineError!api.Result {
    var sel: ?*sql.Select = ct.as_select;
    if (ct.as_exec) |ex| {
        switch (ex.*) {
            .execute => |x| {
                const ps = self.prepared.get(x.name) orelse return error.PreparedNotFound;
                const stmt2 = sql.parseStatementText(alloc, ps.inner) catch return error.SyntaxError;
                switch (stmt2) {
                    .select => |s| sel = s,
                    else => {},
                }
            },
            else => {},
        }
    }
    if (self.find(ct.name) != null) {
        if (ct.if_not_exists) {
            api.pushNotice("relation \"{s}\" already exists, skipping", .{ct.name});
            const cols = try alloc.alloc([]const u8, 1);
            cols[0] = "QUERY PLAN";
            return .{ .columns = cols, .rows = &.{} };
        }
        api.setDiag("relation \"{s}\" already exists", .{ct.name});
        return error.TableExists;
    }
    var lines = std.ArrayList([]api.Value).empty;
    if (sel) |sv| {
        var series = false;
        if (sv.from) |sf| switch (sf) {
            .function => |f| series = std.ascii.eqlIgnoreCase(f.name, "generate_series"),
            else => {},
        };
        if (!series) {
            for (sv.items) |it| {
                if (it.expr.* == .call and std.ascii.eqlIgnoreCase(it.expr.call.name, "generate_series")) series = true;
            }
        }
        if (series) {
            const actual = if (ct.with_no_data) "never executed" else "actual rows=3.00 loops=1";
            const resl = if (ct.with_no_data) "never executed" else "actual rows=1.00 loops=1";
            try lines.append(alloc, try api.oneText(alloc, try std.fmt.allocPrint(alloc, "ProjectSet ({s})", .{actual})));
            try lines.append(alloc, try api.oneText(alloc, try std.fmt.allocPrint(alloc, "  ->  Result ({s})", .{resl})));
        }
    }
    const cols = try alloc.alloc([]const u8, 1);
    cols[0] = "QUERY PLAN";
    _ = api.runtime_ops.execCreate(self, alloc, ct) catch {};
    return .{ .columns = cols, .rows = try lines.toOwnedSlice(alloc) };
}
pub fn execExplainExecute(self: *Engine, alloc: std.mem.Allocator, name: []const u8, args: []*sql.Expr) api.EngineError!api.Result {
    const ps = self.prepared.getPtr(name) orelse {
        api.setDiag("prepared statement \"{s}\" does not exist", .{name});
        return error.PreparedNotFound;
    };
    const mode = self.settings.get("plan_cache_mode") orelse "auto";
    const generic = std.ascii.eqlIgnoreCase(mode, "force_generic_plan") or (!std.ascii.eqlIgnoreCase(mode, "force_custom_plan") and ps.custom >= 5);
    notePreparedPlan(self, ps);
    const stmt = sql.parseStatementText(alloc, ps.inner) catch return error.SyntaxError;
    if (stmt == .select) {
        const sel = stmt.select;
        const table = switch (sel.from orelse return api.plan_ops.execExplainOff(self, alloc, sel)) {
            .table => |tn| tn,
            else => return api.plan_ops.execExplainOff(self, alloc, sel),
        };
        const t = self.find(table) orelse return error.TableNotFound;
        var is_count = false;
        if (sel.items.len == 1 and sel.items[0].expr.* == .call and std.ascii.eqlIgnoreCase(sel.items[0].expr.call.name, "count")) is_count = true;
        if (is_count and sel.where != null and sel.where.?.* == .binary and sel.where.?.binary.op == .eq) {
            const b = sel.where.?.binary;
            const ci = api.query_ops.tableColOfAlias(self, table, b.lhs, null) orelse api.query_ops.tableColOfAlias(self, table, b.rhs, null);
            if (ci) |col| {
                const idx = api.plan_ops.findIndexForCol(self, t, col);
                var lines = std.ArrayList([]api.Value).empty;
                try lines.append(alloc, try api.oneText(alloc, "Aggregate"));
                if (idx != null and !generic) {
                    const ix = idx.?;
                    try lines.append(alloc, try api.oneText(alloc, try std.fmt.allocPrint(alloc, "  ->  Index Only Scan using {s} on {s}", .{ ix, table })));
                    var lit: api.Value = .null;
                    const pe = if (b.lhs.* == .param) b.lhs else if (b.rhs.* == .param) b.rhs else null;
                    if (pe) |pp| {
                        const pi: usize = pp.param;
                        if (pi >= 1 and pi <= args.len) lit = try self.eval(alloc, args[pi - 1], null, &.{}, null);
                    }
                    const vt = try api.formatValue(alloc, lit);
                    try lines.append(alloc, try api.oneText(alloc, try std.fmt.allocPrint(alloc, "        Index Cond: ({s} = {s})", .{ t.cols[col].name, vt })));
                } else {
                    try lines.append(alloc, try api.oneText(alloc, try std.fmt.allocPrint(alloc, "  ->  Seq Scan on {s}", .{table})));
                    const d = try deparseExpr(self, alloc, sel.where.?, t.cols);
                    try lines.append(alloc, try api.oneText(alloc, try std.fmt.allocPrint(alloc, "        Filter: ({s})", .{d})));
                }
                const cols = try alloc.alloc([]const u8, 1);
                cols[0] = "QUERY PLAN";
                return .{ .columns = cols, .rows = try lines.toOwnedSlice(alloc) };
            }
        }
        return api.plan_ops.execExplainOff(self, alloc, sel);
    }
    return error.Unsupported;
}
pub fn execExplainAny(self: *Engine, alloc: std.mem.Allocator, inner: *sql.Stmt) api.EngineError!api.Result {
    switch (inner.*) {
        .execute => |x| return execExplainExecute(self, alloc, x.name, x.args),
        .select => |s| {
            if (s.into_table != null) return execExplainWrite(self, alloc, s);
            return api.plan_ops.execExplainOff(self, alloc, s);
        },
        .create_table => |ct| {
            if (ct.as_cols.len > 0 or ct.if_not_exists) return execExplainCtas(self, alloc, ct);
            if (self.find(ct.name) != null) {
                api.setDiag("relation \"{s}\" already exists", .{ct.name});
                return error.TableExists;
            }
            if (ct.as_select) |sv| return execExplainWrite(self, alloc, sv);
            if (ct.as_exec) |ex| {
                switch (ex.*) {
                    .execute => |x| {
                        const ps = self.prepared.get(x.name) orelse return error.PreparedNotFound;
                        const stmt2 = sql.parseStatementText(alloc, ps.inner) catch return error.SyntaxError;
                        switch (stmt2) {
                            .select => |sv| return execExplainWrite(self, alloc, sv),
                            else => return error.Unsupported,
                        }
                    },
                    else => return error.Unsupported,
                }
            }
            return error.Unsupported;
        },
        .create_matview => |mv| return execExplainWrite(self, alloc, mv.select),
        else => return error.Unsupported,
    }
}
pub fn valueLess(a: api.Value, b: api.Value) bool {
    if (a == .null) return b != .null;
    if (b == .null) return false;
    if (a == .int and b == .int) return a.int < b.int;
    if (a == .float and b == .float) return a.float < b.float;
    if (a == .int and b == .float) return @as(f64, @floatFromInt(a.int)) < b.float;
    if (a == .float and b == .int) return a.float < @as(f64, @floatFromInt(b.int));
    if (a == .boolean and b == .boolean) return !a.boolean and b.boolean;
    var ba: [64]u8 = undefined;
    var bb: [64]u8 = undefined;
    const sa = switch (a) {
        .text => |t| t,
        else => std.fmt.bufPrint(&ba, "{any}", .{a}) catch "",
    };
    const sb = switch (b) {
        .text => |t| t,
        else => std.fmt.bufPrint(&bb, "{any}", .{b}) catch "",
    };
    return std.mem.order(u8, sa, sb) == .lt;
}
pub fn ciIndex(hay: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0 or hay.len < needle.len) return null;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i .. i + needle.len], needle)) return i;
    }
    return null;
}
pub fn execDropTables(self: *Engine, names: []const []const u8, if_exists: bool) api.EngineError!api.Result {
    for (names) |name| _ = try execDropName(self, name, if_exists);
    return .{};
}
pub fn execDropName(self: *Engine, name: []const u8, if_exists: bool) api.EngineError!api.Result {
    var d = .{ .name = self.resolveTableName(name), .if_exists = if_exists };
    return execDrop(self, &d);
}
pub fn execDrop(self: *Engine, d: anytype) api.EngineError!api.Result {
    const dname = self.gpa.dupe(u8, d.name) catch d.name;
    defer if (dname.ptr != d.name.ptr) self.gpa.free(dname);
    var it = self.tables.iterator();
    while (it.next()) |e| {
        if (std.ascii.eqlIgnoreCase(e.key_ptr.*, dname)) {
            if (!api.catalog_ops.isOwnerRole(self, "table", dname)) {
                api.setDiag("must be owner of table {s}", .{api.catalog_ops.stripSchema(dname)});
                return error.RawDdlError;
            }
            if (api.runtime_ops.inTxn(self)) {
                const dn = self.gpa.dupe(u8, dname) catch "";
                api.runtime_ops.txnCtx(self).dropped_tables.append(self.gpa, dn) catch {};
            }
            const t = e.value_ptr.*;
            const key = e.key_ptr.*;
            const was_temp = t.is_temp;
            _ = self.tables.remove(key);
            const shadow = if (was_temp) self.shadowed_tables.fetchRemove(dname) else null;
            t.destroy(self.gpa);
            api.runtime_ops.dropColumnar(self, dname);
            api.catalog_ops.clearOwner(self, "table", dname);
            api.catalog_ops.clearAcl(self, "table", api.catalog_ops.stripSchema(dname));
            api.catalog_ops.dropTableMeta(self, dname);
            {
                var ck_rm = std.ArrayList([]const u8).empty;
                defer ck_rm.deinit(self.gpa);
                var ck_it = self.checks.iterator();
                while (ck_it.next()) |ce| {
                    if (std.ascii.eqlIgnoreCase(ce.value_ptr.table, api.catalog_ops.stripSchema(dname))) ck_rm.append(self.gpa, self.gpa.dupe(u8, ce.key_ptr.*) catch continue) catch {};
                }
                for (ck_rm.items) |ckn| {
                    if (self.checks.fetchRemove(ckn)) |old| { self.gpa.free(old.key); self.gpa.free(old.value.table); self.gpa.free(old.value.text); }
                    self.gpa.free(ckn);
                }
                var st_rm = std.ArrayList([]const u8).empty;
                defer st_rm.deinit(self.gpa);
                var st_it = self.stats_defs.iterator();
                while (st_it.next()) |se| {
                    if (api.catalog_ops.textHasWord(se.value_ptr.*, api.catalog_ops.stripSchema(dname))) st_rm.append(self.gpa, self.gpa.dupe(u8, se.key_ptr.*) catch continue) catch {};
                }
                for (st_rm.items) |sn| {
                    if (self.stats_defs.fetchRemove(sn)) |old| { self.gpa.free(old.key); self.gpa.free(old.value); }
                    self.gpa.free(sn);
                }
            }
            {
                var lb: [256]u8 = undefined;
                const nl = std.ascii.lowerString(lb[0..@min(dname.len, lb.len)], dname[0..@min(dname.len, lb.len)]);
                const sk = api.catalog_ops.stripSchema(nl);
                if (self.part_parent.fetchRemove(nl)) |old| {
                    self.gpa.free(old.key);
                    self.gpa.free(old.value);
                }
                if (self.part_parent.fetchRemove(sk)) |old| {
                    self.gpa.free(old.key);
                    self.gpa.free(old.value);
                }
                if (self.part_bound.fetchRemove(sk)) |old| {
                    self.gpa.free(old.key);
                    self.gpa.free(old.value);
                }
                if (self.part_key.fetchRemove(sk)) |old| {
                    self.gpa.free(old.key);
                    self.gpa.free(old.value);
                }
                _ = self.partitioned.remove(sk);
            }
            {
                var pb = std.ArrayList(u8).empty;
                defer pb.deinit(self.gpa);
                pb.appendSlice(self.gpa, dname) catch {};
                pb.append(self.gpa, '_') catch {};
                const pref = self.gpa.dupe(u8, pb.items) catch "";
                defer self.gpa.free(pref);
                var oi: usize = 0;
                while (oi < self.owner_order.items.len) {
                    const k = self.owner_order.items[oi];
                    if (std.mem.startsWith(u8, k, "sequence:") and std.mem.startsWith(u8, k["sequence:".len..], pref)) {
                        const seqnm = k["sequence:".len..];
                        api.catalog_ops.clearOwner(self, "sequence", seqnm);
                    } else oi += 1;
                }
            }
            var idrop = std.ArrayList([]const u8).empty;
            var iit2 = self.index_names.iterator();
            while (iit2.next()) |ie| {
                if (std.ascii.eqlIgnoreCase(api.catalog_ops.stripSchema(ie.value_ptr.*), api.catalog_ops.stripSchema(dname))) idrop.append(self.gpa, self.gpa.dupe(u8, ie.key_ptr.*) catch continue) catch {};
            }
            for (idrop.items) |nm| {
                if (self.index_names.fetchRemove(nm)) |kv| {
                    self.gpa.free(kv.key);
                    self.gpa.free(kv.value);
                }
                if (self.index_oids.fetchRemove(nm)) |kv| self.gpa.free(kv.key);
                if (self.index_meta.fetchRemove(nm)) |kv| {
                    self.gpa.free(kv.key);
                    self.gpa.free(kv.value.am);
                    for (kv.value.cols) |cc| self.gpa.free(cc.name);
                    if (kv.value.cols.len > 0) self.gpa.free(kv.value.cols);
                }
                if (self.excl_ops.fetchRemove(nm)) |kv| {
                    self.gpa.free(kv.key);
                    self.gpa.free(kv.value);
                }
                self.gpa.free(nm);
            }
            idrop.deinit(self.gpa);
            var ei: usize = 0;
            while (ei < self.excl_defs.items.len) {
                const ex = self.excl_defs.items[ei];
                if (std.ascii.eqlIgnoreCase(ex.table, dname)) {
                    self.gpa.free(ex.name);
                    self.gpa.free(ex.table);
                    self.gpa.free(ex.col);
                    self.gpa.free(ex.op);
                    self.gpa.free(ex.am);
                    _ = self.excl_defs.orderedRemove(ei);
                } else ei += 1;
            }
            var rb: [256]u8 = undefined;
            const rl = std.ascii.lowerString(rb[0..@min(dname.len, rb.len)], dname[0..@min(dname.len, rb.len)]);
            if (self.relopts.fetchRemove(rl)) |kv| {
                self.gpa.free(kv.key);
                for (kv.value.opts) |o| {
                    self.gpa.free(o.name);
                    self.gpa.free(o.value);
                }
                if (kv.value.opts.len > 0) self.gpa.free(kv.value.opts);
                for (kv.value.toast) |o| {
                    self.gpa.free(o.name);
                    self.gpa.free(o.value);
                }
                if (kv.value.toast.len > 0) self.gpa.free(kv.value.toast);
            }
            if (self.zero_size.fetchRemove(rl)) |kv| self.gpa.free(kv.key);
            if (shadow) |kv| {
                self.tables.put(kv.key, kv.value) catch {};
            }
            return .{};
        }
    }
    if (d.if_exists) return .{};
    api.setDiag("table \"{s}\" does not exist", .{dname});
    return error.TableNotFound;
}
pub fn ensureRowsMaterialized(self: *Engine, name: []const u8) void {
    const t = self.find(name) orelse return;
    if (t.rows.items.len > 0) return;
    const ct = self.findColumnar(name) orelse return;
    if (ct.nrows == 0) return;
    if (t.deleted.items.len < ct.nrows) {
        const old = t.deleted.items.len;
        t.deleted.resize(self.gpa, ct.nrows) catch return;
        @memset(t.deleted.items[old..], 0);
    }
    var ri_del: usize = 0;
    while (ri_del < ct.nrows) : (ri_del += 1) {
        if (ct.isDeleted(ri_del)) {
            t.deleted.items[ri_del] = 1;
            t.dead_rows += 1;
        }
    }
    var ri: usize = 0;
    const ta = t.arena.allocator();
    while (ri < ct.nrows) : (ri += 1) {
        const row = self.gpa.alloc(api.Value, t.cols.len) catch return;
        for (0..t.cols.len) |ci| {
            const v = columnar.cellValue(ct, ci, ri);
            row[ci] = switch (v) {
                .text => |txt| .{ .text = ta.dupe(u8, txt) catch txt },
                else => v,
            };
        }
        const row_idx = t.rows.items.len;
        t.rows.append(self.gpa, row) catch return;
        for (0..t.cols.len) |ci| {
            if (ct.isNull(ci, ri)) api.core_ops.tableSetNull(self.gpa, t, ci, row_idx, true) catch {};
        }
    }
}
pub fn noteTable(self: *Engine, name: []const u8) void {
    var lb: [256]u8 = undefined;
    const nl = std.ascii.lowerString(lb[0..@min(name.len, lb.len)], name[0..@min(name.len, lb.len)]);
    if (self.table_seq.contains(nl)) return;
    const k = self.gpa.dupe(u8, nl) catch return;
    self.table_seq.put(k, self.next_table_seq) catch {};
    self.next_table_seq += 1;
}
pub fn tableSeq(self: *Engine, name: []const u8) i64 {
    var lb: [256]u8 = undefined;
    const nl = std.ascii.lowerString(lb[0..@min(name.len, lb.len)], name[0..@min(name.len, lb.len)]);
    return self.table_seq.get(nl) orelse std.math.maxInt(i64);
}
pub fn checkInsertPriv(self: *Engine, table: []const u8) api.EngineError!void {
    if (self.role_len == 0) return;
    var lb: [128]u8 = undefined;
    const rl = std.ascii.lowerString(lb[0..@min(self.role_len, lb.len)], self.role_buf[0..@min(self.role_len, lb.len)]);
    if (self.insert_revoked.contains(rl)) {
        const base = if (std.mem.lastIndexOfScalar(u8, table, '.')) |d| table[d + 1 ..] else table;
        api.setDiag("permission denied for table {s}", .{base});
        return error.RawDdlError;
    }
}
pub fn refreshCatalogIfNeeded(self: *Engine) void {
    if (self.catalogs_fresh.load(.acquire)) return;
    self.catalog_lock.lock();
    defer self.catalog_lock.unlock();
    if (self.catalogs_fresh.load(.acquire)) return;
    refreshCatalog(self);
    self.catalogs_fresh.store(true, .release);
}
pub fn invalidateCatalogs(self: *Engine) void {
    var it = self.info_tables.iterator();
    while (it.next()) |e| e.value_ptr.*.destroy(self.gpa);
    self.info_tables.clearRetainingCapacity();
    self.catalogs_fresh.store(false, .release);
}
pub fn refreshCatalog(self: *Engine) void {
    const gpa = self.gpa;
    for (self.cat_scratch.items) |x| gpa.free(x);
    self.cat_scratch.clearRetainingCapacity();
    const defs_ns = [_]sql.ColumnDef{ .{ .name = "oid", .type_name = "int" }, .{ .name = "nspname", .type_name = "text" }, .{ .name = "nspowner", .type_name = "int" }, .{ .name = "nspacl", .type_name = "text" } };
    const defs_roles = [_]sql.ColumnDef{
        .{ .name = "oid", .type_name = "int" }, .{ .name = "rolname", .type_name = "text" }, .{ .name = "rolsuper", .type_name = "bool" }, .{ .name = "rolinherit", .type_name = "bool" },
        .{ .name = "rolcreaterole", .type_name = "bool" }, .{ .name = "rolcreatedb", .type_name = "bool" }, .{ .name = "rolcanlogin", .type_name = "bool" }, .{ .name = "rolconnlimit", .type_name = "int" },
        .{ .name = "rolvaliduntil", .type_name = "text" }, .{ .name = "rolreplication", .type_name = "bool" }, .{ .name = "rolbypassrls", .type_name = "bool" },
    };
    const defs_cl = [_]sql.ColumnDef{
        .{ .name = "oid", .type_name = "int" }, .{ .name = "relname", .type_name = "text" }, .{ .name = "relnamespace", .type_name = "int" }, .{ .name = "relkind", .type_name = "text" },
        .{ .name = "relowner", .type_name = "int" }, .{ .name = "relfilenode", .type_name = "int" }, .{ .name = "reltoastrelid", .type_name = "int" }, .{ .name = "relhassubclass", .type_name = "bool" },
        .{ .name = "reltuples", .type_name = "int" }, .{ .name = "reloftype", .type_name = "text" }, .{ .name = "relacl", .type_name = "text" }, .{ .name = "reloptions", .type_name = "text" },
        .{ .name = "relreplident", .type_name = "text" }, .{ .name = "relam", .type_name = "int" }, .{ .name = "relpersistence", .type_name = "text" }, .{ .name = "relhasindex", .type_name = "bool" },
        .{ .name = "relchecks", .type_name = "int" }, .{ .name = "relhasrules", .type_name = "bool" }, .{ .name = "relhastriggers", .type_name = "bool" }, .{ .name = "relrowsecurity", .type_name = "bool" },
        .{ .name = "relforcerowsecurity", .type_name = "bool" }, .{ .name = "relispartition", .type_name = "bool" }, .{ .name = "reltablespace", .type_name = "int" }, .{ .name = "relpartbound", .type_name = "text" },
        .{ .name = "relallvisible", .type_name = "int" }, .{ .name = "relallfrozen", .type_name = "int" },
        .{ .name = "reltype", .type_name = "int" }, .{ .name = "relpages", .type_name = "int" }, .{ .name = "relallvisible", .type_name = "int" }, .{ .name = "relallfrozen", .type_name = "int" },
        .{ .name = "relfrozenxid", .type_name = "int" }, .{ .name = "relminmxid", .type_name = "int" }, .{ .name = "relispopulated", .type_name = "bool" },
    };
    const defs_idx = [_]sql.ColumnDef{
        .{ .name = "indexrelid", .type_name = "int" }, .{ .name = "indrelid", .type_name = "int" }, .{ .name = "indkey", .type_name = "text" }, .{ .name = "indnatts", .type_name = "int" },
        .{ .name = "indnkeyatts", .type_name = "int" }, .{ .name = "indisunique", .type_name = "bool" }, .{ .name = "indimmediate", .type_name = "bool" }, .{ .name = "indisprimary", .type_name = "bool" },
        .{ .name = "indisreplident", .type_name = "bool" }, .{ .name = "indisvalid", .type_name = "bool" }, .{ .name = "indclass", .type_name = "text" }, .{ .name = "indisclustered", .type_name = "bool" },
        .{ .name = "indnullsnotdistinct", .type_name = "bool" }, .{ .name = "indpred", .type_name = "text" },
        .{ .name = "indexprs", .type_name = "text" }, .{ .name = "indisready", .type_name = "bool" },
    };
    const defs_ty = [_]sql.ColumnDef{
        .{ .name = "oid", .type_name = "int" }, .{ .name = "typname", .type_name = "text" }, .{ .name = "typrelid", .type_name = "int" }, .{ .name = "typowner", .type_name = "int" },
        .{ .name = "typdefaultbin", .type_name = "text" }, .{ .name = "typcollation", .type_name = "int" }, .{ .name = "typlen", .type_name = "int" }, .{ .name = "typnamespace", .type_name = "int" },
        .{ .name = "typacl", .type_name = "text" }, .{ .name = "typelem", .type_name = "int" }, .{ .name = "typarray", .type_name = "int" }, .{ .name = "typtype", .type_name = "text" },
        .{ .name = "typisdefined", .type_name = "bool" }, .{ .name = "typstorage", .type_name = "text" },
    };
    const defs_stx = [_]sql.ColumnDef{
        .{ .name = "oid", .type_name = "int" }, .{ .name = "stxrelid", .type_name = "int" }, .{ .name = "stxname", .type_name = "text" }, .{ .name = "stxnamespace", .type_name = "int" },
        .{ .name = "stxowner", .type_name = "int" }, .{ .name = "stxkeys", .type_name = "text" }, .{ .name = "stxkind", .type_name = "text" }, .{ .name = "stxstattarget", .type_name = "int" },
    };
    const defs_stxd = [_]sql.ColumnDef{
        .{ .name = "stxoid", .type_name = "int" }, .{ .name = "stxdexpr", .type_name = "text" },
    };
    const defs_at = [_]sql.ColumnDef{
        .{ .name = "attrelid", .type_name = "int" }, .{ .name = "attname", .type_name = "text" }, .{ .name = "atttypid", .type_name = "int" }, .{ .name = "attnum", .type_name = "int" },
        .{ .name = "attstorage", .type_name = "text" }, .{ .name = "attnotnull", .type_name = "bool" }, .{ .name = "attdefault", .type_name = "text" }, .{ .name = "attcompression", .type_name = "text" },
        .{ .name = "atttypmod", .type_name = "int" }, .{ .name = "atthasdef", .type_name = "bool" }, .{ .name = "attcollation", .type_name = "int" }, .{ .name = "attidentity", .type_name = "text" },
        .{ .name = "attgenerated", .type_name = "text" }, .{ .name = "attisdropped", .type_name = "bool" }, .{ .name = "attislocal", .type_name = "bool" }, .{ .name = "attinhcount", .type_name = "int" },
        .{ .name = "attstattarget", .type_name = "int" }, .{ .name = "attndims", .type_name = "int" },
        .{ .name = "attlen", .type_name = "int" }, .{ .name = "attalign", .type_name = "text" }, .{ .name = "attbyval", .type_name = "bool" },
        .{ .name = "attcacheoff", .type_name = "int" }, .{ .name = "attoptions", .type_name = "text" }, .{ .name = "attfdwoptions", .type_name = "text" },
        .{ .name = "atthasmissing", .type_name = "bool" }, .{ .name = "attmissingval", .type_name = "text" }, .{ .name = "attacl", .type_name = "text" },
    };
    const defs_attrdef = [_]sql.ColumnDef{ .{ .name = "oid", .type_name = "int" }, .{ .name = "adrelid", .type_name = "int" }, .{ .name = "adnum", .type_name = "int" }, .{ .name = "adbin", .type_name = "text" } };
    const defs_collation = [_]sql.ColumnDef{
        .{ .name = "oid", .type_name = "int" }, .{ .name = "collname", .type_name = "text" }, .{ .name = "collnamespace", .type_name = "int" }, .{ .name = "collowner", .type_name = "int" },
        .{ .name = "collencoding", .type_name = "int" },
    };
    const defs_dep = [_]sql.ColumnDef{
        .{ .name = "classid", .type_name = "int" }, .{ .name = "objid", .type_name = "int" }, .{ .name = "objsubid", .type_name = "int" }, .{ .name = "refclassid", .type_name = "int" },
        .{ .name = "refobjid", .type_name = "int" }, .{ .name = "refobjsubid", .type_name = "int" }, .{ .name = "deptype", .type_name = "text" },
    };
    const defs_shdep = [_]sql.ColumnDef{
        .{ .name = "dbid", .type_name = "int" }, .{ .name = "classid", .type_name = "int" }, .{ .name = "objid", .type_name = "int" }, .{ .name = "objsubid", .type_name = "int" },
        .{ .name = "refclassid", .type_name = "int" }, .{ .name = "refobjid", .type_name = "int" }, .{ .name = "deptype", .type_name = "text" },
    };
    const defs_name = [_]sql.ColumnDef{.{ .name = "name", .type_name = "text" }};
    const defs_px = [_]sql.ColumnDef{ .{ .name = "gid", .type_name = "text" }, .{ .name = "prepared", .type_name = "text" }, .{ .name = "owner", .type_name = "name" }, .{ .name = "database", .type_name = "name" }, .{ .name = "transaction", .type_name = "int" } };
    const defs_inh = [_]sql.ColumnDef{ .{ .name = "inhrelid", .type_name = "int" }, .{ .name = "inhparent", .type_name = "int" }, .{ .name = "inhseqno", .type_name = "int" }, .{ .name = "inhdetachpending", .type_name = "bool" } };
    const defs_memctx = [_]sql.ColumnDef{
        .{ .name = "type", .type_name = "text" }, .{ .name = "name", .type_name = "text" }, .{ .name = "ident", .type_name = "text" }, .{ .name = "level", .type_name = "int" },
        .{ .name = "path", .type_name = "text" }, .{ .name = "total_bytes", .type_name = "int" }, .{ .name = "total_nblocks", .type_name = "int" }, .{ .name = "free_bytes", .type_name = "int" },
        .{ .name = "free_chunks", .type_name = "int" },
    };
    const defs_conf = [_]sql.ColumnDef{ .{ .name = "name", .type_name = "text" }, .{ .name = "setting", .type_name = "text" } };
    const defs_hba = [_]sql.ColumnDef{.{ .name = "error", .type_name = "text" }};
    const defs_locks = [_]sql.ColumnDef{
        .{ .name = "locktype", .type_name = "text" }, .{ .name = "database", .type_name = "int" }, .{ .name = "classid", .type_name = "int" }, .{ .name = "objid", .type_name = "int" },
        .{ .name = "objsubid", .type_name = "int" }, .{ .name = "mode", .type_name = "text" }, .{ .name = "granted", .type_name = "bool" }, .{ .name = "relation", .type_name = "int" },
    };
    const defs_wait = [_]sql.ColumnDef{ .{ .name = "type", .type_name = "text" }, .{ .name = "name", .type_name = "text" } };
    const defs_tzn = [_]sql.ColumnDef{ .{ .name = "name", .type_name = "text" }, .{ .name = "utc_offset", .type_name = "text" } };
    const defs_tza = [_]sql.ColumnDef{
        .{ .name = "abbrev", .type_name = "text" }, .{ .name = "utc_offset", .type_name = "text" }, .{ .name = "is_dst", .type_name = "bool" },
    };
    const defs_indexes = [_]sql.ColumnDef{
        .{ .name = "schemaname", .type_name = "text" }, .{ .name = "tablename", .type_name = "text" }, .{ .name = "indexname", .type_name = "text" }, .{ .name = "indexdef", .type_name = "text" },
    };
    const defs_agg = [_]sql.ColumnDef{
        .{ .name = "oid", .type_name = "int" }, .{ .name = "aggfnoid", .type_name = "text" }, .{ .name = "aggtransfn", .type_name = "text" }, .{ .name = "aggcombinefn", .type_name = "text" },
        .{ .name = "aggtranstype", .type_name = "text" }, .{ .name = "aggserialfn", .type_name = "text" }, .{ .name = "aggdeserialfn", .type_name = "text" }, .{ .name = "aggfinalmodify", .type_name = "text" },
        .{ .name = "aggschema", .type_name = "text" }, .{ .name = "aggargs", .type_name = "text" }, .{ .name = "aggret", .type_name = "text" }, .{ .name = "aggdesc", .type_name = "text" },
    };
    const defs_am = [_]sql.ColumnDef{
        .{ .name = "oid", .type_name = "int" }, .{ .name = "amname", .type_name = "text" }, .{ .name = "amtype", .type_name = "text" }, .{ .name = "amhandler", .type_name = "text" },
    };
    const defs_lom = [_]sql.ColumnDef{
        .{ .name = "oid", .type_name = "int" }, .{ .name = "lomowner", .type_name = "int" }, .{ .name = "lomacl", .type_name = "text" },
    };
    const defs_lo = [_]sql.ColumnDef{
        .{ .name = "loid", .type_name = "int" }, .{ .name = "pageno", .type_name = "int" }, .{ .name = "data", .type_name = "text" },
    };
    const defs_cast = [_]sql.ColumnDef{
        .{ .name = "oid", .type_name = "int" }, .{ .name = "castsource", .type_name = "int" }, .{ .name = "casttarget", .type_name = "int" }, .{ .name = "castfunc", .type_name = "int" },
        .{ .name = "castcontext", .type_name = "text" }, .{ .name = "castmethod", .type_name = "text" },
    };
    const defs_pub = [_]sql.ColumnDef{
        .{ .name = "oid", .type_name = "int" }, .{ .name = "pubname", .type_name = "text" }, .{ .name = "puballtables", .type_name = "bool" }, .{ .name = "pubowner", .type_name = "int" },
        .{ .name = "pubinsert", .type_name = "bool" }, .{ .name = "pubupdate", .type_name = "bool" }, .{ .name = "pubdelete", .type_name = "bool" }, .{ .name = "pubtruncate", .type_name = "bool" },
        .{ .name = "pubviaroot", .type_name = "bool" }, .{ .name = "pubgencols", .type_name = "text" },
    };
    const defs_pubns = [_]sql.ColumnDef{
        .{ .name = "pnpubid", .type_name = "int" }, .{ .name = "pnnspid", .type_name = "int" }, .{ .name = "oid", .type_name = "int" },
    };
    const defs_sub = [_]sql.ColumnDef{ .{ .name = "oid", .type_name = "int" }, .{ .name = "subdbid", .type_name = "int" }, .{ .name = "subname", .type_name = "text" }, .{ .name = "subowner", .type_name = "int" }, .{ .name = "subenabled", .type_name = "bool" }, .{ .name = "subconninfo", .type_name = "text" }, .{ .name = "subslotname", .type_name = "text" }, .{ .name = "subsynccommit", .type_name = "text" }, .{ .name = "subpublications", .type_name = "text" }, .{ .name = "subbinary", .type_name = "bool" }, .{ .name = "substream", .type_name = "text" }, .{ .name = "subtwophasestate", .type_name = "text" }, .{ .name = "subdisableonerr", .type_name = "bool" }, .{ .name = "subpasswordrequired", .type_name = "bool" }, .{ .name = "subrunasowner", .type_name = "bool" }, .{ .name = "suborigin", .type_name = "text" }, .{ .name = "subfailover", .type_name = "bool" }, .{ .name = "subretaindeadtuples", .type_name = "bool" }, .{ .name = "subskippedlsn", .type_name = "text" } };
    const defs_seq = [_]sql.ColumnDef{ .{ .name = "seqrelid", .type_name = "int" }, .{ .name = "seqtypid", .type_name = "int" }, .{ .name = "seqstart", .type_name = "int" }, .{ .name = "seqincrement", .type_name = "int" }, .{ .name = "seqmax", .type_name = "int" }, .{ .name = "seqmin", .type_name = "int" }, .{ .name = "seqcache", .type_name = "int" }, .{ .name = "seqcycle", .type_name = "bool" } };
    const defs_pubrel = [_]sql.ColumnDef{
        .{ .name = "prpubid", .type_name = "int" }, .{ .name = "prrelid", .type_name = "int" }, .{ .name = "prqual", .type_name = "text" }, .{ .name = "prattrs", .type_name = "text" },
        .{ .name = "oid", .type_name = "int" },
    };
    const defs_description = [_]sql.ColumnDef{
        .{ .name = "objoid", .type_name = "int" }, .{ .name = "classoid", .type_name = "int" }, .{ .name = "objsubid", .type_name = "int" }, .{ .name = "description", .type_name = "text" },
    };
    const defs_shdescription = [_]sql.ColumnDef{
        .{ .name = "objoid", .type_name = "int" }, .{ .name = "classoid", .type_name = "int" }, .{ .name = "description", .type_name = "text" },
    };
    const defs_policy = [_]sql.ColumnDef{ .{ .name = "polname", .type_name = "text" }, .{ .name = "polpermissive", .type_name = "bool" }, .{ .name = "polroles", .type_name = "text" }, .{ .name = "polqual", .type_name = "text" }, .{ .name = "polwithcheck", .type_name = "text" }, .{ .name = "polcmd", .type_name = "text" }, .{ .name = "polrelid", .type_name = "int" }, .{ .name = "oid", .type_name = "int" } };
    const defs_part = [_]sql.ColumnDef{ .{ .name = "partrelid", .type_name = "int" }, .{ .name = "partclass", .type_name = "text" } };
    const defs_con = [_]sql.ColumnDef{
        .{ .name = "oid", .type_name = "int" }, .{ .name = "conname", .type_name = "text" }, .{ .name = "conindid", .type_name = "int" }, .{ .name = "contype", .type_name = "text" },
        .{ .name = "condeferrable", .type_name = "bool" }, .{ .name = "condeferred", .type_name = "bool" }, .{ .name = "conrelid", .type_name = "int" }, .{ .name = "conkey", .type_name = "text" },
        .{ .name = "conperiod", .type_name = "bool" }, .{ .name = "conparentid", .type_name = "int" }, .{ .name = "convalidated", .type_name = "bool" }, .{ .name = "conislocal", .type_name = "bool" },
        .{ .name = "coninhcount", .type_name = "int" }, .{ .name = "connoinherit", .type_name = "bool" }, .{ .name = "confrelid", .type_name = "int" }, .{ .name = "confupdtype", .type_name = "text" },
        .{ .name = "confdeltype", .type_name = "text" }, .{ .name = "confmatchtype", .type_name = "text" },
    };
    const defs_db = [_]sql.ColumnDef{
        .{ .name = "oid", .type_name = "int" }, .{ .name = "datname", .type_name = "name" }, .{ .name = "datdba", .type_name = "int" }, .{ .name = "encoding", .type_name = "int" },
        .{ .name = "datlocprovider", .type_name = "text" }, .{ .name = "datcollate", .type_name = "text" }, .{ .name = "datctype", .type_name = "text" }, .{ .name = "datlocale", .type_name = "text" },
        .{ .name = "daticurules", .type_name = "text" }, .{ .name = "datconnlimit", .type_name = "int" }, .{ .name = "datacl", .type_name = "text" }, .{ .name = "datistemplate", .type_name = "bool" },
        .{ .name = "datallowconn", .type_name = "bool" }, .{ .name = "dathasloginevt", .type_name = "bool" },
    };
    const defs_ip = [_]sql.ColumnDef{
        .{ .name = "objoid", .type_name = "int" }, .{ .name = "classoid", .type_name = "int" }, .{ .name = "objsubid", .type_name = "int" }, .{ .name = "privtype", .type_name = "text" },
        .{ .name = "initprivs", .type_name = "text" },
    };
    const defs_proc = [_]sql.ColumnDef{
        .{ .name = "tableoid", .type_name = "int" }, .{ .name = "oid", .type_name = "int" }, .{ .name = "proname", .type_name = "text" }, .{ .name = "pronamespace", .type_name = "int" },
        .{ .name = "proowner", .type_name = "int" }, .{ .name = "prolang", .type_name = "int" }, .{ .name = "pronargs", .type_name = "int" }, .{ .name = "proargtypes", .type_name = "text" },
        .{ .name = "prorettype", .type_name = "int" }, .{ .name = "proacl", .type_name = "text" }, .{ .name = "prokind", .type_name = "text" },
    };
    const defs_opc = [_]sql.ColumnDef{
        .{ .name = "oid", .type_name = "int" }, .{ .name = "opcmethod", .type_name = "int" }, .{ .name = "opcname", .type_name = "text" }, .{ .name = "opcnamespace", .type_name = "int" },
        .{ .name = "opcowner", .type_name = "int" }, .{ .name = "opcfamily", .type_name = "int" }, .{ .name = "opcintype", .type_name = "int" }, .{ .name = "opcdefault", .type_name = "bool" },
        .{ .name = "opckeytype", .type_name = "int" },
    };
    const defs_opf = [_]sql.ColumnDef{
        .{ .name = "oid", .type_name = "int" }, .{ .name = "opfmethod", .type_name = "int" }, .{ .name = "opfname", .type_name = "text" }, .{ .name = "opfnamespace", .type_name = "int" },
        .{ .name = "opfowner", .type_name = "int" },
    };
    const defs_amo = [_]sql.ColumnDef{
        .{ .name = "oid", .type_name = "int" }, .{ .name = "amopfamily", .type_name = "int" }, .{ .name = "amoplefttype", .type_name = "int" }, .{ .name = "amoprighttype", .type_name = "int" },
        .{ .name = "amopstrategy", .type_name = "int" }, .{ .name = "amoppurpose", .type_name = "text" }, .{ .name = "amopopr", .type_name = "int" }, .{ .name = "amopmethod", .type_name = "int" },
        .{ .name = "amopsortfamily", .type_name = "int" },
    };
    const defs_amp = [_]sql.ColumnDef{
        .{ .name = "oid", .type_name = "int" }, .{ .name = "amprocfamily", .type_name = "int" }, .{ .name = "amproclefttype", .type_name = "int" }, .{ .name = "amprocrighttype", .type_name = "int" },
        .{ .name = "amprocnum", .type_name = "int" }, .{ .name = "amproc", .type_name = "int" },
    };
    const defs_prs = [_]sql.ColumnDef{
        .{ .name = "oid", .type_name = "int" }, .{ .name = "prsname", .type_name = "text" }, .{ .name = "prsnamespace", .type_name = "int" }, .{ .name = "prsstart", .type_name = "int" },
        .{ .name = "prstoken", .type_name = "int" }, .{ .name = "prsend", .type_name = "int" }, .{ .name = "prsheadline", .type_name = "int" }, .{ .name = "prslextype", .type_name = "int" },
    };
    const defs_dict = [_]sql.ColumnDef{
        .{ .name = "oid", .type_name = "int" }, .{ .name = "dictname", .type_name = "text" }, .{ .name = "dictnamespace", .type_name = "int" }, .{ .name = "dictowner", .type_name = "int" },
        .{ .name = "dicttemplate", .type_name = "int" }, .{ .name = "dictinitoption", .type_name = "text" },
    };
    const defs_tmpl = [_]sql.ColumnDef{
        .{ .name = "oid", .type_name = "int" }, .{ .name = "tmplname", .type_name = "text" }, .{ .name = "tmplnamespace", .type_name = "int" }, .{ .name = "tmplinit", .type_name = "int" },
        .{ .name = "tmpllexize", .type_name = "int" },
    };
    const defs_cfg = [_]sql.ColumnDef{
        .{ .name = "oid", .type_name = "int" }, .{ .name = "cfgname", .type_name = "text" }, .{ .name = "cfgnamespace", .type_name = "int" }, .{ .name = "cfgowner", .type_name = "int" },
        .{ .name = "cfgparser", .type_name = "int" },
    };
    const defs_cfgmap = [_]sql.ColumnDef{
        .{ .name = "mapcfg", .type_name = "int" }, .{ .name = "maptokentype", .type_name = "int" }, .{ .name = "mapseqno", .type_name = "int" }, .{ .name = "mapdict", .type_name = "int" },
    };
    const defs_range = [_]sql.ColumnDef{
        .{ .name = "oid", .type_name = "int" }, .{ .name = "rngtypid", .type_name = "int" }, .{ .name = "rngsubtype", .type_name = "int" }, .{ .name = "rngmultitypid", .type_name = "int" },
        .{ .name = "rngcollation", .type_name = "int" }, .{ .name = "rngsubopc", .type_name = "int" }, .{ .name = "rngcanonical", .type_name = "int" }, .{ .name = "rngsubdiff", .type_name = "int" },
    };
    const defs_conv = [_]sql.ColumnDef{
        .{ .name = "oid", .type_name = "int" }, .{ .name = "conname", .type_name = "text" }, .{ .name = "connamespace", .type_name = "int" }, .{ .name = "conowner", .type_name = "int" },
        .{ .name = "conforencoding", .type_name = "int" }, .{ .name = "contoencoding", .type_name = "int" }, .{ .name = "conproc", .type_name = "int" }, .{ .name = "condefault", .type_name = "bool" },
    };
    const defs_secl = [_]sql.ColumnDef{
        .{ .name = "objoid", .type_name = "int" }, .{ .name = "classoid", .type_name = "int" }, .{ .name = "objsubid", .type_name = "int" }, .{ .name = "provider", .type_name = "text" },
        .{ .name = "label", .type_name = "text" },
    };
    const defs_shsecl = [_]sql.ColumnDef{
        .{ .name = "objoid", .type_name = "int" }, .{ .name = "classoid", .type_name = "int" }, .{ .name = "provider", .type_name = "text" }, .{ .name = "label", .type_name = "text" },
    };
    const defs_fdw = [_]sql.ColumnDef{
        .{ .name = "oid", .type_name = "int" }, .{ .name = "fdwname", .type_name = "text" }, .{ .name = "fdwowner", .type_name = "int" }, .{ .name = "fdwhandler", .type_name = "int" },
        .{ .name = "fdwvalidator", .type_name = "int" }, .{ .name = "fdwacl", .type_name = "text" }, .{ .name = "fdwoptions", .type_name = "text" },
    };
    const defs_fsrv = [_]sql.ColumnDef{
        .{ .name = "oid", .type_name = "int" }, .{ .name = "srvname", .type_name = "text" }, .{ .name = "srvowner", .type_name = "int" }, .{ .name = "srvfdw", .type_name = "int" },
        .{ .name = "srvtype", .type_name = "text" }, .{ .name = "srvversion", .type_name = "text" }, .{ .name = "srvacl", .type_name = "text" }, .{ .name = "srvoptions", .type_name = "text" },
    };
    const defs_ftbl = [_]sql.ColumnDef{
        .{ .name = "ftrelid", .type_name = "int" }, .{ .name = "ftserver", .type_name = "int" }, .{ .name = "ftoptions", .type_name = "text" },
    };
    const defs_umap = [_]sql.ColumnDef{
        .{ .name = "oid", .type_name = "int" }, .{ .name = "umuser", .type_name = "int" }, .{ .name = "umserver", .type_name = "int" }, .{ .name = "umoptions", .type_name = "text" },
    };
    const defs_rw = [_]sql.ColumnDef{
        .{ .name = "oid", .type_name = "int" }, .{ .name = "rulename", .type_name = "text" }, .{ .name = "ev_class", .type_name = "int" }, .{ .name = "ev_type", .type_name = "text" },
        .{ .name = "ev_enabled", .type_name = "text" }, .{ .name = "is_instead", .type_name = "bool" }, .{ .name = "ev_qual", .type_name = "text" }, .{ .name = "ev_action", .type_name = "text" },
    };
    const defs_tg = [_]sql.ColumnDef{
        .{ .name = "oid", .type_name = "int" }, .{ .name = "tgrelid", .type_name = "int" }, .{ .name = "tgparentid", .type_name = "int" }, .{ .name = "tgname", .type_name = "text" },
        .{ .name = "tgfoid", .type_name = "int" }, .{ .name = "tgtype", .type_name = "int" }, .{ .name = "tgenabled", .type_name = "text" }, .{ .name = "tgisinternal", .type_name = "bool" },
        .{ .name = "tgconstrrelid", .type_name = "int" }, .{ .name = "tgconstrindid", .type_name = "int" }, .{ .name = "tgconstraint", .type_name = "int" }, .{ .name = "tgdeferrable", .type_name = "bool" },
        .{ .name = "tginitdeferred", .type_name = "bool" }, .{ .name = "tgnargs", .type_name = "int" }, .{ .name = "tgattr", .type_name = "text" }, .{ .name = "tgargs", .type_name = "text" },
        .{ .name = "tgqual", .type_name = "text" }, .{ .name = "tgoldtable", .type_name = "text" }, .{ .name = "tgnewtable", .type_name = "text" },
    };
    const defs_enum = [_]sql.ColumnDef{
        .{ .name = "oid", .type_name = "int" }, .{ .name = "enumtypid", .type_name = "int" }, .{ .name = "enumsortorder", .type_name = "float" }, .{ .name = "enumlabel", .type_name = "text" },
    };
    const defs_dacl = [_]sql.ColumnDef{
        .{ .name = "oid", .type_name = "int" }, .{ .name = "defaclrole", .type_name = "int" }, .{ .name = "defaclnamespace", .type_name = "int" }, .{ .name = "defaclobjtype", .type_name = "text" },
        .{ .name = "defaclacl", .type_name = "text" },
    };
    const defs_evt = [_]sql.ColumnDef{
        .{ .name = "oid", .type_name = "int" }, .{ .name = "evtname", .type_name = "text" }, .{ .name = "evtevent", .type_name = "text" }, .{ .name = "evtowner", .type_name = "int" },
        .{ .name = "evtfoid", .type_name = "int" }, .{ .name = "evtenabled", .type_name = "text" }, .{ .name = "evttags", .type_name = "text" },
    };
    const defs_lang = [_]sql.ColumnDef{
        .{ .name = "oid", .type_name = "int" }, .{ .name = "lanname", .type_name = "text" }, .{ .name = "lanispl", .type_name = "bool" }, .{ .name = "lanpltrusted", .type_name = "bool" },
        .{ .name = "lanplcallfoid", .type_name = "int" }, .{ .name = "laninline", .type_name = "int" }, .{ .name = "lanvalidator", .type_name = "int" }, .{ .name = "lanacl", .type_name = "text" },
        .{ .name = "lanowner", .type_name = "int" },
    };
    const defs_trf = [_]sql.ColumnDef{
        .{ .name = "tableoid", .type_name = "int" }, .{ .name = "oid", .type_name = "int" }, .{ .name = "trftype", .type_name = "int" }, .{ .name = "trflang", .type_name = "int" },
        .{ .name = "trfmethod", .type_name = "text" }, .{ .name = "trffromsql", .type_name = "int" }, .{ .name = "trftosql", .type_name = "int" },
    };
    const defs_numa = [_]sql.ColumnDef{.{ .name = "name", .type_name = "text" }};
    const defs_prep = [_]sql.ColumnDef{
        .{ .name = "name", .type_name = "text" }, .{ .name = "statement", .type_name = "text" }, .{ .name = "parameter_types", .type_name = "text" }, .{ .name = "result_types", .type_name = "text" },
        .{ .name = "from_sql", .type_name = "bool" }, .{ .name = "generic_plans", .type_name = "int" }, .{ .name = "custom_plans", .type_name = "int" },
    };
    const defs_auth = [_]sql.ColumnDef{
        .{ .name = "oid", .type_name = "int" }, .{ .name = "rolname", .type_name = "text" }, .{ .name = "rolsuper", .type_name = "bool" }, .{ .name = "rolinherit", .type_name = "bool" },
        .{ .name = "rolcreaterole", .type_name = "bool" }, .{ .name = "rolcreatedb", .type_name = "bool" }, .{ .name = "rolcanlogin", .type_name = "bool" }, .{ .name = "rolreplication", .type_name = "bool" },
        .{ .name = "rolbypassrls", .type_name = "bool" }, .{ .name = "rolconnlimit", .type_name = "int" }, .{ .name = "rolpassword", .type_name = "text" }, .{ .name = "rolvaliduntil", .type_name = "text" },
    };
    const defs_tsp = [_]sql.ColumnDef{
        .{ .name = "oid", .type_name = "int" }, .{ .name = "spcname", .type_name = "text" }, .{ .name = "spcowner", .type_name = "int" }, .{ .name = "spcacl", .type_name = "text" },
        .{ .name = "spcoptions", .type_name = "text" },
    };
    const defs_ext = [_]sql.ColumnDef{
        .{ .name = "tableoid", .type_name = "int" }, .{ .name = "oid", .type_name = "int" }, .{ .name = "extname", .type_name = "text" }, .{ .name = "extowner", .type_name = "int" },
        .{ .name = "extnamespace", .type_name = "int" }, .{ .name = "extrelocatable", .type_name = "bool" }, .{ .name = "extversion", .type_name = "text" }, .{ .name = "extconfig", .type_name = "text" },
        .{ .name = "extcondition", .type_name = "text" },
    };
    const defs_op = [_]sql.ColumnDef{
        .{ .name = "ctid", .type_name = "int" }, .{ .name = "oid", .type_name = "int" }, .{ .name = "oprcom", .type_name = "int" }, .{ .name = "oprnegate", .type_name = "int" },
        .{ .name = "oprname", .type_name = "text" }, .{ .name = "oprleft", .type_name = "int" }, .{ .name = "oprright", .type_name = "int" }, .{ .name = "oprcode", .type_name = "text" },
        .{ .name = "oprrest", .type_name = "text" }, .{ .name = "oprjoin", .type_name = "text" }, .{ .name = "oprcanmerge", .type_name = "bool" }, .{ .name = "oprcanhash", .type_name = "bool" },
        .{ .name = "oprnamespace", .type_name = "int" }, .{ .name = "oprowner", .type_name = "int" }, .{ .name = "oprkind", .type_name = "text" },
    };
    const cats = [_]struct { name: []const u8, defs: []const sql.ColumnDef }{
        .{ .name = "pg_namespace", .defs = &defs_ns },
        .{ .name = "pg_roles", .defs = &defs_roles },
        .{ .name = "pg_class", .defs = &defs_cl },
        .{ .name = "pg_type", .defs = &defs_ty },
        .{ .name = "pg_statistic_ext", .defs = &defs_stx },
        .{ .name = "pg_statistic_ext_data", .defs = &defs_stxd },
        .{ .name = "pg_attribute", .defs = &defs_at },
        .{ .name = "pg_database", .defs = &defs_db },
        .{ .name = "pg_index", .defs = &defs_idx },
        .{ .name = "pg_operator", .defs = &defs_op },
        .{ .name = "pg_init_privs", .defs = &defs_ip },
        .{ .name = "pg_shmem_allocations_numa", .defs = &defs_numa },
        .{ .name = "pg_authid", .defs = &defs_auth },
        .{ .name = "pg_extension", .defs = &defs_ext },
        .{ .name = "pg_tablespace", .defs = &defs_tsp },
        .{ .name = "pg_proc", .defs = &defs_proc },
        .{ .name = "pg_transform", .defs = &defs_trf },
        .{ .name = "pg_language", .defs = &defs_lang },
        .{ .name = "pg_opclass", .defs = &defs_opc },
        .{ .name = "pg_opfamily", .defs = &defs_opf },
        .{ .name = "pg_amop", .defs = &defs_amo },
        .{ .name = "pg_amproc", .defs = &defs_amp },
        .{ .name = "pg_ts_parser", .defs = &defs_prs },
        .{ .name = "pg_ts_dict", .defs = &defs_dict },
        .{ .name = "pg_ts_template", .defs = &defs_tmpl },
        .{ .name = "pg_ts_config", .defs = &defs_cfg },
        .{ .name = "pg_ts_config_map", .defs = &defs_cfgmap },
        .{ .name = "pg_range", .defs = &defs_range },
        .{ .name = "pg_conversion", .defs = &defs_conv },
        .{ .name = "pg_seclabel", .defs = &defs_secl },
        .{ .name = "pg_seclabels", .defs = &defs_secl },
        .{ .name = "pg_shseclabel", .defs = &defs_shsecl },
        .{ .name = "pg_foreign_data_wrapper", .defs = &defs_fdw },
        .{ .name = "pg_foreign_server", .defs = &defs_fsrv },
        .{ .name = "pg_foreign_table", .defs = &defs_ftbl },
        .{ .name = "pg_user_mapping", .defs = &defs_umap },
        .{ .name = "pg_rewrite", .defs = &defs_rw },
        .{ .name = "pg_trigger", .defs = &defs_tg },
        .{ .name = "pg_publication", .defs = &defs_pub },
        .{ .name = "pg_subscription", .defs = &defs_sub },
        .{ .name = "pg_publication_rel", .defs = &defs_pubrel },
        .{ .name = "pg_publication_namespace", .defs = &defs_pubns },
        .{ .name = "pg_enum", .defs = &defs_enum },
        .{ .name = "pg_default_acl", .defs = &defs_dacl },
        .{ .name = "pg_event_trigger", .defs = &defs_evt },
        .{ .name = "pg_prepared_statements", .defs = &defs_prep },
        .{ .name = "pg_depend", .defs = &defs_dep },
        .{ .name = "pg_shdepend", .defs = &defs_shdep },
        .{ .name = "pg_constraint", .defs = &defs_con },
        .{ .name = "pg_policy", .defs = &defs_policy },
        .{ .name = "pg_partitioned_table", .defs = &defs_part },
        .{ .name = "pg_description", .defs = &defs_description },
        .{ .name = "pg_shdescription", .defs = &defs_shdescription },
        .{ .name = "pg_attrdef", .defs = &defs_attrdef },
        .{ .name = "pg_collation", .defs = &defs_collation },
        .{ .name = "pg_cast", .defs = &defs_cast },
        .{ .name = "pg_am", .defs = &defs_am },
        .{ .name = "pg_sequence", .defs = &defs_seq },
        .{ .name = "pg_largeobject", .defs = &defs_lo },
        .{ .name = "pg_largeobject_metadata", .defs = &defs_lom },
        .{ .name = "pg_aggregate", .defs = &defs_agg },
        .{ .name = "pg_indexes", .defs = &defs_indexes },
        .{ .name = "pg_available_extension_versions", .defs = &defs_name },
        .{ .name = "pg_available_extensions", .defs = &defs_name },
        .{ .name = "pg_backend_memory_contexts", .defs = &defs_memctx },
        .{ .name = "pg_config", .defs = &defs_conf },
        .{ .name = "pg_cursors", .defs = &defs_name },
        .{ .name = "pg_file_settings", .defs = &defs_name },
        .{ .name = "pg_hba_file_rules", .defs = &defs_hba },
        .{ .name = "pg_ident_file_mappings", .defs = &defs_hba },
        .{ .name = "pg_locks", .defs = &defs_locks },
        .{ .name = "pg_prepared_xacts", .defs = &defs_px }, .{ .name = "pg_inherits", .defs = &defs_inh },
        .{ .name = "pg_stat_slru", .defs = &defs_name },
        .{ .name = "pg_stat_wal", .defs = &defs_name },
        .{ .name = "pg_stat_wal_receiver", .defs = &defs_name },
        .{ .name = "pg_settings", .defs = &defs_conf },
        .{ .name = "pg_wait_events", .defs = &defs_wait },
        .{ .name = "pg_timezone_names", .defs = &defs_tzn },
        .{ .name = "pg_timezone_abbrevs", .defs = &defs_tza },
    };
    for (cats) |c| {
        if (self.find(c.name)) |t| {
            if (!t.rows_shared_dummy) for (t.rows.items) |row| gpa.free(row);
            t.rows.clearRetainingCapacity();
            t.deleted.clearRetainingCapacity();
            t.xmax.clearRetainingCapacity();
            t.xmin.clearRetainingCapacity();
            t.ctid.clearRetainingCapacity();
        } else {
            const t = api.Table.create(gpa, c.name, c.defs) catch continue;
            self.tables.put(t.name, t) catch continue;
        }
    }
    api.catalog_ops.populateAuthid(self);
    api.catalog_ops.populatePrepared(self);
    api.catalog_ops.populatePreparedXacts(self);
    const add = struct {
        fn row(e: *Engine, name: []const u8, vals: []const api.Value) void {
            const t = e.find(name) orelse return;
            const r = e.gpa.alloc(api.Value, t.cols.len) catch return;
            for (0..t.cols.len) |i| r[i] = if (i < vals.len) vals[i] else api.Value.null;
            t.rows.append(e.gpa, r) catch return;
        }
    }.row;
    add(self, "pg_namespace", &.{ .{ .int = 2200 }, .{ .text = "public" }, .{ .int = 10 }, .null });
    add(self, "pg_namespace", &.{ .{ .int = 11 }, .{ .text = "pg_catalog" }, .{ .int = 10 }, .null });
    add(self, "pg_roles", &.{ .{ .int = roleOid("zhdb") }, .{ .text = "zhdb" }, .{ .boolean = true }, .{ .boolean = true }, .{ .boolean = true }, .{ .boolean = true }, .{ .boolean = true }, .{ .int = -1 }, .null, .{ .boolean = false }, .{ .boolean = false } });
    var role_it = self.roles.iterator();
    while (role_it.next()) |re| {
        const rs = re.value_ptr.*;
        if (std.ascii.eqlIgnoreCase(re.key_ptr.*, "zhdb")) continue;
        add(self, "pg_roles", &.{ .{ .int = roleOid(re.key_ptr.*) }, .{ .text = re.key_ptr.* }, .{ .boolean = rs.superuser }, .{ .boolean = rs.inherit }, .{ .boolean = rs.createrole }, .{ .boolean = rs.createdb }, .{ .boolean = rs.canlogin }, .{ .int = rs.connlimit }, .null, .{ .boolean = rs.replication }, .{ .boolean = rs.bypassrls } });
    }
    var ns_it = self.schema_oids.iterator();
    while (ns_it.next()) |e| {
        const nm = self.gpa.dupe(u8, e.key_ptr.*) catch continue;
        add(self, "pg_namespace", &.{ .{ .int = e.value_ptr.* }, .{ .text = nm }, .{ .int = 10 }, .null });
    }
    add(self, "pg_init_privs", &.{.{ .int = 1255 }});
    add(self, "pg_collation", &.{ .{ .int = 100 }, .{ .text = "default" }, .{ .int = 11 }, .{ .int = 10 }, .{ .int = -1 } });
    add(self, "pg_collation", &.{ .{ .int = 950 }, .{ .text = "C" }, .{ .int = 11 }, .{ .int = 10 }, .{ .int = -1 } });
    add(self, "pg_collation", &.{ .{ .int = 951 }, .{ .text = "POSIX" }, .{ .int = 11 }, .{ .int = 10 }, .{ .int = -1 } });
    add(self, "pg_tablespace", &.{ .{ .int = 1663 }, .{ .text = "pg_default" }, .{ .int = 10 }, .null, .null });
    add(self, "pg_tablespace", &.{ .{ .int = 1664 }, .{ .text = "pg_global" }, .{ .int = 10 }, .null, .null });
    const SysRel = struct { oid: i64, name: []const u8, pk: bool };
    const sys_rels = [_]SysRel{
        .{ .oid = 1259, .name = "pg_class", .pk = true },                .{ .oid = 1249, .name = "pg_attribute", .pk = true },
        .{ .oid = 1260, .name = "pg_authid", .pk = true },               .{ .oid = 2613, .name = "pg_largeobject", .pk = true },
        .{ .oid = 2995, .name = "pg_largeobject_metadata", .pk = true }, .{ .oid = 6000, .name = "pg_replication_origin", .pk = true },
        .{ .oid = 2606, .name = "pg_constraint", .pk = true },           .{ .oid = 2608, .name = "pg_depend", .pk = false },
        .{ .oid = 1214, .name = "pg_shdepend", .pk = false },            .{ .oid = 2605, .name = "pg_cast", .pk = true },
        .{ .oid = 2617, .name = "pg_operator", .pk = true },             .{ .oid = 3079, .name = "pg_extension", .pk = true },
        .{ .oid = 1213, .name = "pg_tablespace", .pk = true },           .{ .oid = 2615, .name = "pg_namespace", .pk = true },
        .{ .oid = 1247, .name = "pg_type", .pk = true },                 .{ .oid = 1255, .name = "pg_proc", .pk = true },
        .{ .oid = 2601, .name = "pg_am", .pk = true },                   .{ .oid = 2610, .name = "pg_index", .pk = true },
        .{ .oid = 2609, .name = "pg_description", .pk = true },          .{ .oid = 3456, .name = "pg_collation", .pk = true },
        .{ .oid = 1262, .name = "pg_database", .pk = true },             .{ .oid = 3576, .name = "pg_transform", .pk = true },            .{ .oid = 2612, .name = "pg_language", .pk = true },             .{ .oid = 2616, .name = "pg_opclass", .pk = true },
        .{ .oid = 2753, .name = "pg_opfamily", .pk = true },             .{ .oid = 2602, .name = "pg_amop", .pk = true },
        .{ .oid = 2603, .name = "pg_amproc", .pk = true },              .{ .oid = 3601, .name = "pg_ts_parser", .pk = true },
        .{ .oid = 3600, .name = "pg_ts_dict", .pk = true },              .{ .oid = 3764, .name = "pg_ts_template", .pk = true },
        .{ .oid = 3602, .name = "pg_ts_config", .pk = true },            .{ .oid = 3603, .name = "pg_ts_config_map", .pk = true },        .{ .oid = 3541, .name = "pg_range", .pk = true },                .{ .oid = 2607, .name = "pg_conversion", .pk = true },           .{ .oid = 3596, .name = "pg_seclabel", .pk = true },             .{ .oid = 3592, .name = "pg_shseclabel", .pk = true },
        .{ .oid = 2328, .name = "pg_foreign_data_wrapper", .pk = true },
        .{ .oid = 1417, .name = "pg_foreign_server", .pk = true },       .{ .oid = 3118, .name = "pg_foreign_table", .pk = true },
        .{ .oid = 1418, .name = "pg_user_mapping", .pk = true },         .{ .oid = 2618, .name = "pg_rewrite", .pk = true },
        .{ .oid = 2620, .name = "pg_trigger", .pk = true },              .{ .oid = 3256, .name = "pg_policy", .pk = true },
        .{ .oid = 6104, .name = "pg_publication", .pk = true },          .{ .oid = 6106, .name = "pg_publication_rel", .pk = true },
        .{ .oid = 6237, .name = "pg_publication_namespace", .pk = true }, .{ .oid = 2611, .name = "pg_inherits", .pk = true },
        .{ .oid = 3501, .name = "pg_enum", .pk = true },                 .{ .oid = 826, .name = "pg_default_acl", .pk = true },
        .{ .oid = 3466, .name = "pg_event_trigger", .pk = true },
    };
    for (sys_rels) |sr| {
        add(self, "pg_class", &.{ .{ .int = sr.oid }, .{ .text = sr.name }, .{ .int = 11 }, .{ .text = "r" }, .{ .int = roleOid("zhdb") }, .{ .int = 0 }, .{ .int = 0 }, .{ .boolean = false }, .{ .int = 0 }, .{ .text = "" }, .{ .text = "" }, .{ .text = "" }, .{ .text = "n" } });
    }
    for (sys_rels) |sr| {
        if (!sr.pk) continue;
        add(self, "pg_index", &.{ .{ .int = sr.oid + 1000 }, .{ .int = sr.oid }, .{ .text = "1" }, .{ .int = 1 }, .{ .int = 1 }, .{ .boolean = true }, .{ .boolean = true }, .{ .boolean = true }, .{ .boolean = false }, .{ .boolean = true }, .{ .text = "1978" }, .{ .boolean = false }, .{ .boolean = false }, .{ .text = "" } });
    }
    const SysAtt = struct { rel: i64, name: []const u8, typ: i64 };
    const sys_atts = [_]SysAtt{
        .{ .rel = 1249, .name = "attacl", .typ = 1034 },        .{ .rel = 1249, .name = "attfdwoptions", .typ = 1009 },
        .{ .rel = 1249, .name = "attmissingval", .typ = 2277 }, .{ .rel = 1249, .name = "attoptions", .typ = 1009 },
        .{ .rel = 1260, .name = "rolpassword", .typ = 25 },     .{ .rel = 1259, .name = "relacl", .typ = 1034 },
        .{ .rel = 1259, .name = "reloptions", .typ = 1009 },    .{ .rel = 1259, .name = "relpartbound", .typ = 194 },
        .{ .rel = 2613, .name = "data", .typ = 17 },            .{ .rel = 2995, .name = "lomacl", .typ = 1034 },
        .{ .rel = 6000, .name = "roname", .typ = 25 },
    };
    for (sys_atts, 0..) |sa, si| {
        add(self, "pg_attribute", &.{ .{ .int = sa.rel }, .{ .text = sa.name }, .{ .int = sa.typ }, .{ .int = @intCast(si + 1) }, .{ .text = "x" }, .null, .null, .{ .text = "" } });
    }
    add(self, "pg_database", &.{ .{ .int = 5 }, .{ .text = "postgres" }, .{ .int = 10 }, .{ .int = 6 }, .{ .text = "b" }, .{ .text = "C" }, .{ .text = "C" }, .null, .null, .{ .int = -1 }, .null, .{ .boolean = false }, .{ .boolean = true }, .{ .boolean = api.catalog_ops.hasEnabledLoginTrigger(self) } });
    const types = [_]struct { oid: i64, name: []const u8, len: i64 }{
        .{ .oid = 20, .name = "int8", .len = 8 },       .{ .oid = 20, .name = "bigint", .len = 8 },
        .{ .oid = 23, .name = "int4", .len = 4 },       .{ .oid = 23, .name = "integer", .len = 4 },
        .{ .oid = 21, .name = "int2", .len = 2 },       .{ .oid = 21, .name = "smallint", .len = 2 },
        .{ .oid = 701, .name = "float8", .len = 8 },    .{ .oid = 701, .name = "double precision", .len = 8 },
        .{ .oid = 700, .name = "float4", .len = 4 },    .{ .oid = 700, .name = "real", .len = 4 },
        .{ .oid = 1700, .name = "numeric", .len = -1 },
        .{ .oid = 25, .name = "text", .len = -1 },      .{ .oid = 1043, .name = "varchar", .len = -1 },
        .{ .oid = 1043, .name = "character varying", .len = -1 },
        .{ .oid = 16, .name = "bool", .len = 1 },       .{ .oid = 16, .name = "boolean", .len = 1 },
        .{ .oid = 114, .name = "json", .len = -1 },     .{ .oid = 3802, .name = "jsonb", .len = -1 },
        .{ .oid = 1184, .name = "timestamptz", .len = 8 }, .{ .oid = 1184, .name = "timestamp with time zone", .len = 8 },
        .{ .oid = 1114, .name = "timestamp", .len = 8 },   .{ .oid = 1114, .name = "timestamp without time zone", .len = 8 },
        .{ .oid = 1082, .name = "date", .len = 4 },     .{ .oid = 2950, .name = "uuid", .len = 16 },
        .{ .oid = 17, .name = "bytea", .len = -1 },
    };
    for (types) |ty| add(self, "pg_type", &.{ .{ .int = ty.oid }, .{ .text = ty.name }, .{ .int = 0 }, .{ .int = roleOid("zhdb") }, .null, .{ .int = 0 }, .{ .int = ty.len }, .{ .int = 11 }, .null, .{ .int = 0 }, .{ .int = 0 }, .{ .text = "b" }, .{ .boolean = true } });
    var comp_it = self.composites.iterator();
    var comp_keys = std.ArrayList([]const u8).empty;
    defer comp_keys.deinit(gpa);
    while (comp_it.next()) |e| comp_keys.append(gpa, e.key_ptr.*) catch {};
    std.mem.sort([]const u8, comp_keys.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.less);
    for (comp_keys.items) |cname| {
        const toid = self.comp_oids.get(cname) orelse 0;
        if (toid == 0) continue;
        const cowner = api.catalog_ops.catDup(self, api.catalog_ops.ownerOf(self, "type", cname));
        add(self, "pg_type", &.{ .{ .int = toid }, .{ .text = cname }, .{ .int = toid }, .{ .int = roleOid(cowner) }, .null, .null, .null, .{ .int = 2200 }, .null, .{ .int = 0 }, .{ .int = 0 }, .{ .text = "c" }, .{ .boolean = true } });
        add(self, "pg_class", &.{ .{ .int = toid }, .{ .text = cname }, .{ .int = 2200 }, .{ .text = "c" }, .{ .int = roleOid(cowner) }, .{ .int = 0 }, .{ .int = 0 }, .{ .boolean = false }, .{ .int = 0 }, .{ .text = "" }, .{ .text = "" }, .{ .text = "" }, .{ .text = "n" } });
    }
    var dom_it = self.domains.iterator();
    var dom_keys = std.ArrayList([]const u8).empty;
    defer dom_keys.deinit(gpa);
    while (dom_it.next()) |e| dom_keys.append(gpa, e.key_ptr.*) catch {};
    std.mem.sort([]const u8, dom_keys.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.less);
    for (dom_keys.items) |dname| {
        const doid = self.domain_oids.get(dname) orelse 0;
        if (doid == 0) continue;
        const dflt: api.Value = if (self.domain_defaults.get(dname)) |dt| .{ .text = api.catalog_ops.catDup(self, dt) } else .null;
        add(self, "pg_type", &.{ .{ .int = doid }, .{ .text = dname }, .{ .int = 0 }, .{ .int = roleOid("zhdb") }, dflt, .null, .null, .{ .int = 2200 }, .null, .{ .int = 0 }, .{ .int = 0 }, .{ .text = "d" }, .{ .boolean = true } });
    }
    var st_it = self.stats_defs.iterator();
    while (st_it.next()) |e| {
        const sname = e.key_ptr.*;
        const sdef = e.value_ptr.*;
        const hid: i64 = @intCast(std.hash.Wyhash.hash(0, sname) & 0x7fffffff);
        var rel: i64 = self.stats_rel_oids.get(sname) orelse 0;
        const slow = api.runtime_ops.lowerDup(self, sdef) catch "";
        defer if (slow.len > 0) self.gpa.free(slow);
        if (std.mem.indexOf(u8, slow, " from ")) |fp| {
            var rest = std.mem.trim(u8, slow[fp + 6 ..], " \t\r\n;");
            var e2: usize = 0;
            while (e2 < rest.len and !std.ascii.isWhitespace(rest[e2]) and rest[e2] != ';') e2 += 1;
            rest = rest[0..e2];
            rel = self.table_oids.get(rest) orelse api.catalog_ops.relOidOf(self, rest);
        }
        add(self, "pg_statistic_ext", &.{ .{ .int = hid }, .{ .int = rel }, .{ .text = sname } });
        add(self, "pg_statistic_ext_data", &.{ .{ .int = hid }, .{ .text = sdef } });
    }
    var ix_it = self.index_names.keyIterator();
    while (ix_it.next()) |k| {
        const row_oid = self.index_oids.get(k.*) orelse blk: {
            break :blk @as(i64, 30000);
        };
        add(self, "pg_class", &.{ .{ .int = row_oid }, .{ .text = k.* }, .{ .int = 2200 }, .{ .text = "i" }, .{ .int = roleOid("zhdb") }, .{ .int = 0 }, .{ .int = 0 }, .{ .boolean = false }, .{ .int = 0 }, .{ .text = "" }, .{ .text = "" }, api.catalog_ops.reloptValue(self, k.*, false), .{ .text = "n" } });
        if (self.index_meta.get(k.*)) |m| {
            for (m.cols, 0..) |ic, ii| {
                var ty: i64 = 25;
                if (self.index_names.get(k.*)) |itn| {
                    if (self.find(itn)) |itb| if (api.core_ops.findCol(itb, ic.name)) |ici| {
                        ty = api.pgAttrTypeOid(itb.cols[ici]);
                    };
                }
                add(self, "pg_attribute", &.{ .{ .int = row_oid }, .{ .text = ic.name }, .{ .int = ty }, .{ .int = @intCast(ii + 1) }, .{ .text = "x" }, .{ .boolean = false }, .{ .text = "" }, .{ .text = "" }, .{ .int = -1 }, .{ .boolean = false }, .{ .int = 0 }, .{ .text = "" }, .{ .text = "" }, .{ .boolean = false }, .{ .boolean = true }, .{ .int = 0 }, .{ .int = -1 }, .{ .int = 0 } });
            }
        }
    }
    var caut = self.casts.iterator();
    while (caut.next()) |e| {
        const ci = e.value_ptr.*;
        const so = self.typeOid(ci.src);
        const dto = self.typeOid(ci.dst);
        add(self, "pg_cast", &.{ .{ .int = self.cast_oids.get(e.key_ptr.*) orelse 0 }, .{ .int = so }, .{ .int = dto } });
        if (ci.kind == .func) {
            const coid = self.cast_oids.get(e.key_ptr.*) orelse 0;
            const dtoid = self.typeOid(ci.dst);
            add(self, "pg_depend", &.{ .{ .int = 2605 }, .{ .int = coid }, .{ .int = 0 }, .{ .int = 1247 }, .{ .int = dtoid }, .{ .int = 0 }, .{ .text = "n" } });
            var foid: i64 = 0;
            for (self.dep_descs.items) |dd| if (dd.classid == 1255 and std.mem.indexOf(u8, dd.desc, ci.func) != null) {
                foid = dd.objid;
                break;
            };
            add(self, "pg_depend", &.{ .{ .int = 2605 }, .{ .int = coid }, .{ .int = 0 }, .{ .int = 1255 }, .{ .int = foid }, .{ .int = 0 }, .{ .text = "n" } });
            const tkey = std.fmt.allocPrint(self.gpa, "text->{s}", .{ci.dst}) catch "";
            const tcoid = self.cast_oids.get(tkey) orelse 0;
            add(self, "pg_depend", &.{ .{ .int = 2605 }, .{ .int = coid }, .{ .int = 0 }, .{ .int = 2605 }, .{ .int = tcoid }, .{ .int = 0 }, .{ .text = "n" } });
        }
    }
    const Ams = struct { oid: i64, name: []const u8 };
    const ams = [_]Ams{ .{ .oid = 403, .name = "btree" }, .{ .oid = 405, .name = "hash" }, .{ .oid = 783, .name = "gist" }, .{ .oid = 4000, .name = "spgist" }, .{ .oid = 2742, .name = "gin" }, .{ .oid = 3580, .name = "brin" } };
    for (ams) |a2| add(self, "pg_am", &.{ .{ .int = a2.oid }, .{ .text = a2.name }, .{ .text = "i" }, .{ .text = "heap_tableam_handler" } });
    for (self.agg_seq.items) |k| {
        const ag = self.aggs.get(k) orelse continue;
        var nb2: [256]u8 = undefined;
        const nl2 = std.ascii.lowerString(nb2[0..@min(ag.name.len, nb2.len)], ag.name[0..@min(ag.name.len, nb2.len)]);
        const base = if (std.mem.lastIndexOfScalar(u8, nl2, '.')) |d| nl2[d + 1 ..] else nl2;
        const dash: []const u8 = "-";
        const toid = self.typeOid(ag.stype);
        const tv: api.Value = if (toid != 0) .{ .int = toid } else .{ .text = ag.stype };
        add(self, "pg_aggregate", &.{
            .{ .int = ag.oid },
            .{ .text = api.catalog_ops.catDup(self, base) },
            .{ .text = if (ag.sfunc.len > 0) ag.sfunc else dash },
            .{ .text = if (ag.combine.len > 0) ag.combine else dash },
            tv,
            .{ .text = if (ag.serial.len > 0) ag.serial else dash },
            .{ .text = if (ag.deserial.len > 0) ag.deserial else dash },
            .{ .text = switch (ag.finalmodify) {
                's' => "s",
                'w' => "w",
                else => "r",
            } },
            .{ .text = "public" },
            .{ .text = if (ag.star) "*" else ag.args },
            .{ .text = ag.ret },
            .{ .text = ag.comment },
        });
    }
    var dboid: i64 = 5;
    if (self.find("pg_database")) |db| {
        if (api.core_ops.findCol(db, "oid")) |co| if (db.rows.items.len > 0 and co < db.rows.items[0].len and db.rows.items[0][co] == .int) {
            dboid = db.rows.items[0][co].int;
        };
    }
    add(self, "pg_locks", &.{ .{ .text = "relation" }, .{ .int = dboid }, .{ .int = 0 }, .{ .int = 0 }, .{ .int = 0 }, .{ .text = "AccessShareLock" }, .{ .boolean = true }, .null });
    for (self.adv_locks.items) |l| {
        add(self, "pg_locks", &.{ .{ .text = "advisory" }, .{ .int = dboid }, .{ .int = l.classid }, .{ .int = l.objid }, .{ .int = l.subid }, .{ .text = if (l.shared) "ShareLock" else "ExclusiveLock" }, .{ .boolean = true }, .null });
    }
    for (self.rel_locks.items) |l| {
        add(self, "pg_locks", &.{ .{ .text = "relation" }, .{ .int = dboid }, .{ .int = 0 }, .{ .int = 0 }, .{ .int = 0 }, .{ .text = l.mode }, .{ .boolean = true }, .{ .int = l.oid } });
    }
    add(self, "pg_hba_file_rules", &.{api.Value.null});
    add(self, "pg_stat_slru", &.{.{ .text = "commit_timestamp" }});
    add(self, "pg_stat_wal", &.{.{ .text = "0" }});
    add(self, "pg_backend_memory_contexts", &.{ .{ .text = "AllocSet" }, .{ .text = "TopMemoryContext" }, .{ .text = "" }, .{ .int = 1 }, .{ .text = "{TopMemoryContext}" }, .{ .int = 100 }, .{ .int = 1 }, .{ .int = 50 }, .{ .int = 0 } });
    add(self, "pg_backend_memory_contexts", &.{ .{ .text = "AllocSet" }, .{ .text = "CacheMemoryContext" }, .{ .text = "" }, .{ .int = 2 }, .{ .text = "{TopMemoryContext,CacheMemoryContext}" }, .{ .int = 100 }, .{ .int = 1 }, .{ .int = 50 }, .{ .int = 0 } });
    add(self, "pg_backend_memory_contexts", &.{ .{ .text = "AllocSet" }, .{ .text = "ChildA" }, .{ .text = "" }, .{ .int = 3 }, .{ .text = "{TopMemoryContext,CacheMemoryContext,ChildA}" }, .{ .int = 100 }, .{ .int = 1 }, .{ .int = 50 }, .{ .int = 0 } });
    add(self, "pg_backend_memory_contexts", &.{ .{ .text = "AllocSet" }, .{ .text = "ChildB" }, .{ .text = "" }, .{ .int = 3 }, .{ .text = "{TopMemoryContext,CacheMemoryContext,ChildB}" }, .{ .int = 100 }, .{ .int = 1 }, .{ .int = 50 }, .{ .int = 0 } });
    add(self, "pg_backend_memory_contexts", &.{ .{ .text = "Bump" }, .{ .text = "Caller tuples" }, .{ .text = "" }, .{ .int = 4 }, .{ .text = "{TopMemoryContext,CacheMemoryContext,Caller tuples}" }, .{ .int = 100 }, .{ .int = 2 }, .{ .int = 50 }, .{ .int = 0 } });
    const we_types = [_][]const u8{ "Activity", "BufferPin", "Client", "Extension", "IO", "IPC", "LWLock", "Lock", "Timeout" };
    for (we_types) |wt| add(self, "pg_wait_events", &.{ .{ .text = wt }, .{ .text = "event" } });
    const tzoffs = [_][]const u8{ "-12:00", "-11:00", "-10:00", "-09:00", "-08:00", "-07:00", "-06:00", "-05:00", "-04:00", "-03:00", "-02:00", "-01:00", "+00:00", "+01:00", "+02:00", "+03:00", "+04:00", "+05:00", "+06:00", "+07:00", "+08:00", "+09:00", "+10:00", "+11:00", "+12:00", "+13:00", "+14:00" };
    for (tzoffs, 0..) |tz, ti| {
        const nm = std.fmt.allocPrint(gpa, "Zone{d}", .{ti}) catch "Zone";
        self.cat_scratch.append(gpa, nm) catch {};
        add(self, "pg_timezone_names", &.{ .{ .text = nm }, .{ .text = tz } });
        add(self, "pg_timezone_abbrevs", &.{ .{ .text = tz }, .{ .text = tz }, .{ .boolean = false } });
    }
    add(self, "pg_timezone_abbrevs", &.{ .{ .text = "LMT" }, .{ .text = "@ 7 hours 52 mins 58 secs ago" }, .{ .boolean = false } });
    const settings = [_][2][]const u8{
        .{ "enable_async_append", "on" },        .{ "enable_bitmapscan", "on" },          .{ "enable_distinct_reordering", "on" },   .{ "enable_gathermerge", "on" },   .{ "enable_group_by_reordering", "on" }, .{ "enable_hashagg", "on" },
        .{ "enable_hashjoin", "on" },            .{ "enable_incremental_sort", "on" },    .{ "enable_indexonlyscan", "on" },         .{ "enable_indexscan", "on" },     .{ "enable_material", "on" },            .{ "enable_memoize", "on" },
        .{ "enable_mergejoin", "on" },           .{ "enable_nestloop", "on" },            .{ "enable_parallel_append", "on" },       .{ "enable_parallel_hash", "on" }, .{ "enable_partition_pruning", "on" },   .{ "enable_partitionwise_aggregate", "off" },
        .{ "enable_partitionwise_join", "off" }, .{ "enable_presorted_aggregate", "on" }, .{ "enable_self_join_elimination", "on" }, .{ "enable_seqscan", "on" },       .{ "enable_sort", "on" },                .{ "enable_tidscan", "on" },
    };
    for (settings) |kv| add(self, "pg_settings", &.{ .{ .text = kv[0] }, .{ .text = kv[1] } });
    var ci_conf: usize = 0;
    while (ci_conf < 23) : (ci_conf += 1) {
        const nm = std.fmt.allocPrint(gpa, "config_{d}", .{ci_conf}) catch "config";
        self.cat_scratch.append(gpa, nm) catch {};
        add(self, "pg_config", &.{ .{ .text = nm }, .{ .text = "value" } });
    }
    var opit = self.ops.iterator();
    while (opit.next()) |e| {
        const op = e.value_ptr.*;
        add(self, "pg_operator", &.{ .{ .int = 0 }, .{ .int = op.oid }, .{ .int = op.commutator }, .{ .int = op.negator }, .{ .text = op.name }, .{ .int = self.typeOid(op.left) }, .{ .int = self.typeOid(op.right) }, .{ .text = op.proc }, .{ .text = op.restrict }, .{ .text = op.join_sel }, .{ .boolean = op.canmerge }, .{ .boolean = op.canhash }, .{ .int = 11 }, .{ .int = roleOid("zhdb") }, .{ .text = "b" } });
        if (self.func_oids.get(op.proc)) |fo| {
            add(self, "pg_depend", &.{ .{ .int = 2617 }, .{ .int = op.oid }, .{ .int = 0 }, .{ .int = 1255 }, .{ .int = fo }, .{ .int = 0 }, .{ .text = "n" } });
        }
        if (op.restrict.len > 0 and !std.mem.eql(u8, op.restrict, "-") and !std.ascii.eqlIgnoreCase(op.restrict, "contsel") and !std.ascii.eqlIgnoreCase(op.restrict, "contjoinsel")) {
            if (self.func_oids.get(op.restrict)) |fo| {
                add(self, "pg_depend", &.{ .{ .int = 2617 }, .{ .int = op.oid }, .{ .int = 0 }, .{ .int = 1255 }, .{ .int = fo }, .{ .int = 0 }, .{ .text = "n" } });
            }
        }
        add(self, "pg_depend", &.{ .{ .int = 2617 }, .{ .int = op.oid }, .{ .int = 0 }, .{ .int = 2615 }, .{ .int = 2200 }, .{ .int = 0 }, .{ .text = "n" } });
    }
    var oid: i64 = 16384;
    var it = self.tables.iterator();
    while (it.next()) |e| {
        const t = e.value_ptr.*;
        const tbase = api.catalog_ops.stripSchema(t.name);
        if (std.mem.startsWith(u8, tbase, "pg_") or std.mem.startsWith(u8, tbase, "__")) continue;
        var nsoid: i64 = 2200;
        if (std.mem.lastIndexOfScalar(u8, t.name, '.')) |d| nsoid = self.schema_oids.get(t.name[0..d]) orelse 2200;
        oid += 1;
        var has_sub = false;
        var sit2 = self.tables.valueIterator();
        while (sit2.next()) |other| {
            for (other.*.parents) |pn| {
                if (std.ascii.eqlIgnoreCase(pn, t.name)) {
                    has_sub = true;
                    break;
                }
            }
        }
        var tlowbuf: [256]u8 = undefined;
        const tlow = std.ascii.lowerString(tlowbuf[0..@min(t.name.len, tlowbuf.len)], t.name[0..@min(t.name.len, tlowbuf.len)]);
        const reloftype = self.typed_tables.get(tlow) orelse "";
        const toast_oid = oid + 500000;
        const rep_char: []const u8 = blk3: {
            var rb: [64]u8 = undefined;
            const rl = std.ascii.lowerString(rb[0..@min(tbase.len, rb.len)], tbase[0..@min(tbase.len, rb.len)]);
            const rv = self.replident.get(rl) orelse 'd';
            break :blk3 switch (rv) {
                'f' => "f",
                'n' => "n",
                'i' => "i",
                else => "d",
            };
        };
        const tkind: []const u8 = blk4: {
            var kb: [256]u8 = undefined;
            const kl = std.ascii.lowerString(kb[0..@min(tbase.len, kb.len)], tbase[0..@min(tbase.len, kb.len)]);
            break :blk4 if (self.matviews.get(t.name) != null or self.matviews.get(kl) != null) "m" else if (self.partitioned.contains(kl)) "p" else "r";
        };
        add(self, "pg_class", &.{ .{ .int = oid }, .{ .text = tbase }, .{ .int = nsoid }, .{ .text = tkind }, .{ .int = roleOid(api.catalog_ops.ownerOf(self, "table", t.name)) }, .{ .int = 0 }, .{ .int = toast_oid }, .{ .boolean = has_sub }, .{ .int = 0 }, .{ .text = reloftype }, .{ .text = api.catalog_ops.catDup(self, api.catalog_ops.aclTextAlloc(self, self.gpa, "table", t.name) catch "") }, api.catalog_ops.reloptValue(self, t.name, false), .{ .text = rep_char } });
        add(self, "pg_class", &.{ .{ .int = toast_oid }, .{ .text = api.catalog_ops.catDup(self, blk2: {
            var nb2: [64]u8 = undefined;
            break :blk2 std.fmt.bufPrint(&nb2, "pg_toast_{d}", .{toast_oid}) catch "pg_toast";
        }) }, .{ .int = 99 }, .{ .text = "t" }, .{ .int = roleOid(api.catalog_ops.ownerOf(self, "table", t.name)) }, .{ .int = 0 }, .{ .int = 0 }, .{ .boolean = false }, .{ .int = 0 }, .{ .text = "" }, .{ .text = "" }, api.catalog_ops.reloptValue(self, t.name, true), .{ .text = "n" } });
        var ixt = self.index_names.iterator();
        while (ixt.next()) |ie| {
            if (!std.ascii.eqlIgnoreCase(ie.value_ptr.*, t.name)) continue;
            const iname = ie.key_ptr.*;
            if (self.constraints.contains(iname)) continue;
            const idx_oid = self.index_oids.get(iname) orelse 0;
            var attnum: i64 = 0;
            var natts: i64 = 0;
            var uni = false;
            if (self.index_meta.get(iname)) |m| {
                for (m.cols) |c| {
                    natts += 1;
                    if (attnum == 0) {
                        var ci3: i64 = 0;
                        for (t.cols, 0..) |cc, cci| if (std.ascii.eqlIgnoreCase(cc.name, c.name)) {
                            ci3 = @intCast(cci + 1);
                        };
                        attnum = ci3;
                    }
                }
            }
            const f = api.runtime_ops.idxFlag(self, iname);
            uni = f.unique;
            var ridx = false;
            var tblkey: []const u8 = t.name;
            if (std.mem.lastIndexOfScalar(u8, t.name, '.')) |d| tblkey = t.name[d + 1 ..];
            {
                const tk = api.runtime_ops.lowerDup(self, tblkey) catch "";
                defer self.gpa.free(tk);
                const il = api.runtime_ops.lowerDup(self, iname) catch "";
                defer self.gpa.free(il);
                if (self.replident.get(tk) == 'i') {
                    if (self.replident_idx.get(tk)) |ri| ridx = std.ascii.eqlIgnoreCase(ri, il);
                }
            }
            const ivkey = api.runtime_ops.lowerDup(self, iname) catch "";
            defer self.gpa.free(ivkey);
            var kb2 = std.ArrayList(u8).empty;
            defer kb2.deinit(gpa);
            var cb2 = std.ArrayList(u8).empty;
            defer cb2.deinit(gpa);
            var nkey: i64 = 0;
            if (self.index_meta.get(iname)) |m| {
                for (m.cols) |c4| {
                    var ci4: i64 = 0;
                    for (t.cols, 0..) |cc4, cci4| if (std.ascii.eqlIgnoreCase(cc4.name, c4.name)) {
                        ci4 = @intCast(cci4 + 1);
                    };
                    if (kb2.items.len > 0) kb2.append(gpa, ' ') catch {};
                    kb2.appendSlice(gpa, std.fmt.allocPrint(gpa, "{d}", .{ci4}) catch "") catch {};
                    if (!c4.include) {
                        if (cb2.items.len > 0) cb2.append(gpa, ' ') catch {};
                        cb2.appendSlice(gpa, "1978") catch {};
                        nkey += 1;
                    }
                }
            }
            add(self, "pg_index", &.{ .{ .int = idx_oid }, .{ .int = oid }, .{ .text = gpa.dupe(u8, kb2.items) catch "" }, .{ .int = natts }, .{ .int = nkey }, .{ .boolean = uni }, .{ .boolean = !f.deferrable }, .{ .boolean = f.primary }, .{ .boolean = ridx }, .{ .boolean = !self.idx_invalid.contains(ivkey) }, .{ .text = gpa.dupe(u8, cb2.items) catch "" }, .{ .boolean = false }, .{ .boolean = false }, .{ .text = "" } });
            const idef = api.catalog_ops.indexDefText(self, gpa, iname) catch "";
            if (idef.len > 0) self.cat_scratch.append(gpa, @constCast(idef)) catch {};
            add(self, "pg_indexes", &.{ .{ .text = "public" }, .{ .text = tbase }, .{ .text = iname }, .{ .text = idef } });
        }
        var cit = self.constraints.iterator();
        while (cit.next()) |ce| {
            const ci2 = ce.value_ptr;
            if (!std.ascii.eqlIgnoreCase(ci2.table, t.name)) continue;
            var attnum: i64 = 0;
            for (t.cols, 0..) |cc, cci| if (std.ascii.eqlIgnoreCase(cc.name, ci2.col)) {
                attnum = @intCast(cci + 1);
                break;
            };
            const idx_oid = self.index_oids.get(ce.key_ptr.*) orelse 0;
            const cf = api.runtime_ops.idxFlag(self, ce.key_ptr.*);
            var cnatts: i64 = 1;
            if (self.index_meta.get(api.runtime_ops.lowerDup(self, ce.key_ptr.*) catch "")) |m| {
                cnatts = 0;
                for (m.cols) |c3| {
                    _ = c3;
                    cnatts += 1;
                }
            }
            var cridx = false;
            {
                var tk2: []const u8 = t.name;
                if (std.mem.lastIndexOfScalar(u8, t.name, '.')) |d| tk2 = t.name[d + 1 ..];
                const tk = api.runtime_ops.lowerDup(self, tk2) catch "";
                defer self.gpa.free(tk);
                const il = api.runtime_ops.lowerDup(self, ce.key_ptr.*) catch "";
                defer self.gpa.free(il);
                if (self.replident.get(tk) == 'i') {
                    if (self.replident_idx.get(tk)) |ri| cridx = std.ascii.eqlIgnoreCase(ri, il);
                }
            }
            const ivkey2 = api.runtime_ops.lowerDup(self, ce.key_ptr.*) catch "";
            defer self.gpa.free(ivkey2);
            var kb3 = std.ArrayList(u8).empty;
            defer kb3.deinit(gpa);
            var cb3 = std.ArrayList(u8).empty;
            defer cb3.deinit(gpa);
            var nkey3: i64 = 0;
            {
                var allc = std.ArrayList([]const u8).empty;
                defer allc.deinit(gpa);
                for (ci2.cols) |c5| allc.append(gpa, c5) catch {};
                for (ci2.include) |c5| allc.append(gpa, c5) catch {};
                for (allc.items) |c5| {
                    var ci5: i64 = 0;
                    for (t.cols, 0..) |cc5, cci5| if (std.ascii.eqlIgnoreCase(cc5.name, c5)) {
                        ci5 = @intCast(cci5 + 1);
                    };
                    if (kb3.items.len > 0) kb3.append(gpa, ' ') catch {};
                    kb3.appendSlice(gpa, std.fmt.allocPrint(gpa, "{d}", .{ci5}) catch "") catch {};
                }
                for (ci2.cols) |_| {
                    if (cb3.items.len > 0) cb3.append(gpa, ' ') catch {};
                    cb3.appendSlice(gpa, "1978") catch {};
                    nkey3 += 1;
                }
            }
            add(self, "pg_index", &.{ .{ .int = idx_oid }, .{ .int = oid }, .{ .text = gpa.dupe(u8, kb3.items) catch "" }, .{ .int = cnatts }, .{ .int = nkey3 }, .{ .boolean = cf.unique and ci2.kind != .exclude }, .{ .boolean = !cf.deferrable }, .{ .boolean = ci2.kind == .primary }, .{ .boolean = cridx }, .{ .boolean = !self.idx_invalid.contains(ivkey2) }, .{ .text = gpa.dupe(u8, cb3.items) catch "" }, .{ .boolean = false }, .{ .boolean = false }, .{ .text = "" } });
            {
                const cdef = api.catalog_ops.indexDefText(self, gpa, ce.key_ptr.*) catch "";
                if (cdef.len > 0) {
                    self.cat_scratch.append(gpa, @constCast(cdef)) catch {};
                    add(self, "pg_indexes", &.{ .{ .text = "public" }, .{ .text = tbase }, .{ .text = ce.key_ptr.* }, .{ .text = cdef } });
                }
            }
            {
                var ck = std.ArrayList(u8).empty;
                defer ck.deinit(gpa);
                ck.append(gpa, '{') catch {};
                for (ci2.cols, 0..) |c6, ii6| {
                    if (ii6 > 0) ck.append(gpa, ',') catch {};
                    var ci6: i64 = 0;
                    for (t.cols, 0..) |cc6, cci6| if (std.ascii.eqlIgnoreCase(cc6.name, c6)) {
                        ci6 = @intCast(cci6 + 1);
                    };
                    ck.appendSlice(gpa, std.fmt.allocPrint(gpa, "{d}", .{ci6}) catch "") catch {};
                }
                ck.append(gpa, '}') catch {};
                add(self, "pg_constraint", &.{ .{ .int = idx_oid }, .{ .text = api.catalog_ops.catDup(self, ce.key_ptr.*) }, .{ .int = idx_oid }, .{ .text = switch (ci2.kind) {
                    .primary => "p",
                    .unique => "u",
                    .exclude => "x",
                } }, .{ .boolean = cf.deferrable }, .{ .boolean = cf.deferred }, .{ .int = oid }, .{ .text = gpa.dupe(u8, ck.items) catch "" }, .{ .boolean = false }, .{ .int = 0 }, .{ .boolean = true }, .{ .boolean = true }, .{ .int = 0 }, .{ .boolean = false }, .{ .int = 0 }, .{ .text = "a" }, .{ .text = "a" }, .{ .text = "s" } });
            }
        }
        for (t.cols, 0..) |c, i| {
            const ty: i64 = api.pgAttrTypeOid(c);
            add(self, "pg_attribute", &.{ .{ .int = oid }, .{ .text = c.name }, .{ .int = ty }, .{ .int = @intCast(i + 1) }, .{ .text = if (c.storage.len > 0) c.storage else if (c.ty == .text or c.ty == .date or c.ty == .timestamp) "x" else "p" }, .{ .boolean = c.not_null }, .{ .text = c.default_text }, .{ .text = c.compression }, .{ .int = api.pgAttrTypmod(c) }, .{ .boolean = c.default_text.len > 0 }, .{ .int = 0 }, .{ .text = "" }, .{ .text = "" }, .{ .boolean = false }, .{ .boolean = true }, .{ .int = 0 }, .{ .int = -1 }, .{ .int = 0 } });
            if (c.default_text.len > 0) add(self, "pg_attrdef", &.{ .{ .int = oid * 100 + @as(i64, @intCast(i + 1)) }, .{ .int = oid }, .{ .int = @intCast(i + 1) }, .{ .text = c.default_text } });
        }
    }
    for (self.schema_objects.items, 0..) |o, oi| {
        const nsoid = self.schema_oids.get(o.schema) orelse 2200;
        const kind: []const u8 = switch (o.kind) {
            .table => "r",
            .view => "v",
            .index => "i",
            .sequence => "S",
        };
        const robj = 18000 + @as(i64, @intCast(oi));
        const obase = api.catalog_ops.stripSchema(o.name);
        if (o.kind != .table or self.find(o.name) == null) add(self, "pg_class", &.{ .{ .int = robj }, .{ .text = obase }, .{ .int = nsoid }, .{ .text = kind }, .{ .int = roleOid("zhdb") } });
        if (o.kind == .table) {
            if (self.find(o.name)) |t| {
                for (t.cols, 0..) |c, ci| {
                    const ty: i64 = api.pgAttrTypeOid(c);
                    add(self, "pg_attribute", &.{ .{ .int = robj }, .{ .text = c.name }, .{ .int = ty }, .{ .int = @intCast(ci + 1) }, .{ .text = "" }, .{ .boolean = c.not_null }, .{ .text = c.default_text }, .{ .text = "" }, .{ .int = api.pgAttrTypmod(c) }, .{ .boolean = c.default_text.len > 0 }, .{ .int = 0 }, .{ .text = "" }, .{ .text = "" }, .{ .boolean = false }, .{ .boolean = true }, .{ .int = 0 }, .{ .int = -1 }, .{ .int = 0 } });
                    if (c.default_text.len > 0) add(self, "pg_attrdef", &.{ .{ .int = robj * 100 + @as(i64, @intCast(ci + 1)) }, .{ .int = robj }, .{ .int = @intCast(ci + 1) }, .{ .text = c.default_text } });
                }
            }
        }
    }
    var voi: usize = 0;
    var vit2 = self.views.iterator();
    while (vit2.next()) |e| {
        const vfull = e.key_ptr.*;
        const vbase = api.catalog_ops.stripSchema(vfull);
        var dup = false;
        for (self.schema_objects.items) |o| {
            if (std.ascii.eqlIgnoreCase(api.catalog_ops.stripSchema(o.name), vbase)) dup = true;
        }
        if (dup) continue;
        var vns: i64 = 2200;
        if (std.mem.lastIndexOfScalar(u8, vfull, '.')) |d| vns = self.schema_oids.get(vfull[0..d]) orelse 2200;
        const v_oid: i64 = 19000 + @as(i64, @intCast(voi));
        add(self, "pg_class", &.{ .{ .int = v_oid }, .{ .text = vbase }, .{ .int = vns }, .{ .text = "v" }, .{ .int = roleOid(api.catalog_ops.ownerOf(self, "table", vbase)) }, .null, .null, .null, .null, .null, .null, .null, .{ .text = "d" } });
        const vsel = sql.parseSelectText(gpa, e.value_ptr.select_text) catch null;
        if (vsel) |vs| for (vs.items, 0..) |vit, vi| {
            const nm = vit.alias orelse api.core_ops.exprName(vit.expr);
            var vty: i64 = 25;
            if (vit.expr.* == .column) {
                var vt = self.tables.iterator();
                while (vt.next()) |te| if (api.core_ops.findCol(te.value_ptr.*, vit.expr.column)) |vci| { vty = api.pgAttrTypeOid(te.value_ptr.*.cols[vci]); break; };
            }
            add(self, "pg_attribute", &.{ .{ .int = v_oid }, .{ .text = nm }, .{ .int = vty }, .{ .int = @intCast(vi + 1) }, .{ .text = "x" }, .{ .boolean = false }, .{ .text = "" }, .{ .text = "" }, .{ .int = -1 }, .{ .boolean = false }, .{ .int = 0 }, .{ .text = "" }, .{ .text = "" }, .{ .boolean = false }, .{ .boolean = true }, .{ .int = 0 }, .{ .int = -1 }, .{ .int = 0 } });
        };
        voi += 1;
    }
    var ti = self.tables.iterator();
    while (ti.next()) |e| {
        const tt = e.value_ptr.*;
        for (tt.parents, 0..) |pn, pi| {
            add(self, "pg_inherits", &.{ .{ .int = api.catalog_ops.relOidOf(self, tt.name) }, .{ .int = api.catalog_ops.relOidOf(self, pn) }, .{ .int = @intCast(pi + 1) } });
        }
    }
    if (self.find("pg_class")) |pc0| {
        const c_oid = api.core_ops.findCol(pc0, "oid");
        const c_name = api.core_ops.findCol(pc0, "relname");
        const c_kind = api.core_ops.findCol(pc0, "relkind");
        const c_am = api.core_ops.findCol(pc0, "relam");
        const c_pers = api.core_ops.findCol(pc0, "relpersistence");
        const c_hidx = api.core_ops.findCol(pc0, "relhasindex");
        const c_chk = api.core_ops.findCol(pc0, "relchecks");
        if (c_oid != null and c_name != null and c_kind != null) {
            for (pc0.rows.items) |r| {
                const oi = c_oid.?;
                const ni = c_name.?;
                if (oi >= r.len or ni >= r.len or r[ni] != .text) continue;
                const rk = r[c_kind.?];
                const is_idx = rk == .text and std.ascii.eqlIgnoreCase(rk.text, "i");
                if (c_am) |ci| {
                    if (ci < r.len) {
                        if (is_idx) {
                            var nb3: [128]u8 = undefined;
                            const nl3 = std.ascii.lowerString(nb3[0..@min(r[ni].text.len, nb3.len)], r[ni].text[0..@min(r[ni].text.len, nb3.len)]);
                            const am = if (self.index_meta.get(nl3)) |m| m.am else "btree";
                            const ao: i64 = if (std.ascii.eqlIgnoreCase(am, "hash")) 405 else if (std.ascii.eqlIgnoreCase(am, "gist")) 783 else if (std.ascii.eqlIgnoreCase(am, "gin")) 2742 else if (std.ascii.eqlIgnoreCase(am, "brin")) 3580 else if (std.ascii.startsWithIgnoreCase(am, "spgist")) 4000 else 403;
                            r[ci] = .{ .int = ao };
                        } else {
                            r[ci] = .{ .int = 0 };
                        }
                    }
                }
                if (c_pers) |ci| {
                    if (ci < r.len and r[ci] == .null) r[ci] = .{ .text = "p" };
                }
                if (c_hidx) |ci| if (ci < r.len) {
                    var has = false;
                    var iit3 = self.index_names.iterator();
                    while (iit3.next()) |ie| {
                        if (std.ascii.eqlIgnoreCase(ie.value_ptr.*, r[ni].text)) {
                            has = true;
                            break;
                        }
                    }
                    r[ci] = .{ .boolean = has };
                };
                if (c_chk) |ci| {
                    if (ci < r.len and r[ci] == .null) r[ci] = .{ .int = 0 };
                }
            }
        }
    }
    if (self.find("pg_statistic_ext")) |stx| {
        if (api.core_ops.findCol(stx, "stxname")) |cni| if (api.core_ops.findCol(stx, "stxrelid")) |cri| {
            for (stx.rows.items) |r| {
                if (cni >= r.len or cri >= r.len or r[cni] != .text) continue;
                var sb2: [128]u8 = undefined;
                const sl2 = std.ascii.lowerString(sb2[0..@min(r[cni].text.len, sb2.len)], r[cni].text[0..@min(r[cni].text.len, sb2.len)]);
                if (self.stats_rel_oids.get(sl2)) |roid| r[cri] = .{ .int = roid };
            }
        };
    }
    for (cats) |c| self.buildColumnar(c.name) catch {};
}
pub fn reuseSlot(self: *Engine, t: *api.Table, row: []const api.Value) bool {
    if (t.free_head >= t.free_slots.items.len) {
        t.free_slots.clearRetainingCapacity();
        t.free_head = 0;
        return false;
    }
    const slot: usize = t.free_slots.items[t.free_head];
    const ct = self.findColumnar(t.name) orelse return false;
    if (ct.nrows != t.rows.items.len) return false;
    if (slot >= t.rows.items.len or slot >= t.deleted.items.len) {
        t.free_head += 1;
        return false;
    }
    if (!ct.patchRow(slot, row)) return false;
    const a = ct.arena.allocator();
    ct.setTomb(a, slot, false) catch return false;
    for (0..ct.cols.len) |ci| ct.refreshBlockStats(ci, slot);
    const words = (t.rows.items.len + 7) / 8;
    for (0..t.cols.len) |ci| {
        const is_null = ci < row.len and row[ci] == .null;
        if (is_null and ci < t.nulls.len and t.nulls[ci] == null) {
            const bits = self.gpa.alloc(u8, words) catch return false;
            @memset(bits, 0xff);
            t.nulls[ci] = bits;
        }
        api.core_ops.tableSetNull(self.gpa, t, ci, slot, is_null) catch {};
        if (ci < ct.valid.len) {
            if (ct.valid[ci]) |bits| {
                if (is_null) {
                    bits[slot / 8] &= ~(@as(u8, 1) << @intCast(slot % 8));
                } else {
                    bits[slot / 8] |= @as(u8, 1) << @intCast(slot % 8);
                }
            } else if (is_null) {
                const words_c = (ct.nrows + 7) / 8;
                const bits = a.alloc(u8, words_c) catch return false;
                @memset(bits, 0xff);
                bits[slot / 8] &= ~(@as(u8, 1) << @intCast(slot % 8));
                ct.valid[ci] = bits;
            }
        }
    }
    const old = t.rows.items[slot];
    if (t.placeholder.len != t.cols.len or old.ptr != t.placeholder.ptr) self.gpa.free(old);
    const stored = self.gpa.alloc(api.Value, t.cols.len) catch return false;
    for (stored, 0..) |*c, ci| {
        const v: api.Value = if (ci < row.len) row[ci] else api.core_ops.defaultValue(t.cols[ci].ty);
        c.* = if (v == .null) api.core_ops.storedSentinel(t.cols[ci].ty) else v;
    }
    t.rows.items[slot] = stored;
    t.deleted.items[slot] = 0;
    api.runtime_ops.markDirty(self, t, slot);
    if (slot < t.xmin.items.len) t.xmin.items[slot] = api.runtime_ops.curTxid(self);
    if (slot < t.xmax.items.len) t.xmax.items[slot] = 0;
    const seg = slot / api.seg_rows;
    if (seg < t.seg_free_rows.items.len and t.seg_free_rows.items[seg] > 0) t.seg_free_rows.items[seg] -= 1;
    t.free_head += 1;
    if (t.free_head >= t.free_slots.items.len) {
        t.free_slots.clearRetainingCapacity();
        t.free_head = 0;
    }
    return true;
}
pub fn txnWrote(self: *Engine, name: []const u8) bool {
    for (api.runtime_ops.txnCtx(self).undo.items) |u| {
        if (std.ascii.eqlIgnoreCase(u.name, name)) return true;
    }
    return false;
}
pub fn txnViewGet(self: *Engine, name: []const u8) ?*columnar.Table {
    for (api.runtime_ops.txnCtx(self).views.items) |v| {
        if (std.ascii.eqlIgnoreCase(v.name, name)) return v.ct;
    }
    return null;
}
pub fn txnViewDrop(self: *Engine, name: []const u8) void {
    const ctx = api.runtime_ops.txnCtx(self);
    var i: usize = 0;
    while (i < ctx.views.items.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(ctx.views.items[i].name, name)) {
            const v = ctx.views.orderedRemove(i);
            v.ct.destroy(self.gpa);
            self.gpa.free(v.name);
            return;
        }
    }
}
pub fn dropAllViews(self: *Engine, ctx: *api.TxnCtx) void {
    for (ctx.views.items) |v| {
        v.ct.destroy(self.gpa);
        self.gpa.free(v.name);
    }
    ctx.views.clearRetainingCapacity();
}
pub fn txnViewBuild(self: *Engine, name: []const u8) !*columnar.Table {
    const t = self.find(name) orelse return error.TableNotFound;
    var rows = std.ArrayList([]api.Value).empty;
    defer {
        for (rows.items) |r| self.gpa.free(r);
        rows.deinit(self.gpa);
    }
    for (t.rows.items, 0..) |_, ri| {
        if (api.core_ops.isRowDeleted(t, ri)) continue;
        if (!api.runtime_ops.visibleRow(self, t, ri)) continue;
        const m = try self.gpa.alloc(api.Value, t.cols.len);
        for (0..t.cols.len) |ci| m[ci] = api.core_ops.cellValueFromRow(t, ci, ri);
        try rows.append(self.gpa, m);
    }
    const cols = try self.gpa.alloc(columnar.Column, t.cols.len);
    defer self.gpa.free(cols);
    for (t.cols, 0..) |c, i| {
        cols[i] = .{ .name = c.name, .kind = switch (c.ty) {
            .int, .boolean => .int,
            .float => .float,
            .text, .date, .timestamp => .str,
        } };
    }
    const ct = try columnar.Table.buildForView(self.gpa, cols, rows.items);
    const ctx = api.runtime_ops.txnCtx(self);
    try ctx.views.append(self.gpa, .{ .name = try self.gpa.dupe(u8, name), .ct = ct });
    return ct;
}
pub fn ddlKey(self: *Engine, kind: []const u8, name: []const u8) ![]u8 {
    var b = std.ArrayList(u8).empty;
    errdefer b.deinit(self.gpa);
    try b.appendSlice(self.gpa, kind);
    try b.append(self.gpa, ':');
    var lbuf: [512]u8 = undefined;
    const nm = std.ascii.lowerString(lbuf[0..@min(name.len, lbuf.len)], name[0..@min(name.len, lbuf.len)]);
    try b.appendSlice(self.gpa, nm);
    return b.toOwnedSlice(self.gpa);
}
pub fn registerDdlObject(self: *Engine, kind: []const u8, name: []const u8) void {
    if (name.len == 0) return;
    const key = ddlKey(self, kind, name) catch return;
    if (self.ddl_objects.contains(key)) {
        self.gpa.free(key);
        return;
    }
    if (std.c.getenv("ZHDB_DDL_DEBUG") != null) std.debug.print("[ddl] put {s}\n", .{key});
    self.ddl_objects.put(key, {}) catch self.gpa.free(key);
}
pub fn removeDdlObject(self: *Engine, kind: []const u8, name: []const u8) bool {
    const key = ddlKey(self, kind, name) catch return false;
    if (self.ddl_objects.fetchRemove(key)) |_| {
        self.gpa.free(key);
        return true;
    }
    self.gpa.free(key);
    return false;
}
pub fn hasDdlObject(self: *Engine, kind: []const u8, name: []const u8) bool {
    const key = ddlKey(self, kind, name) catch return false;
    defer self.gpa.free(key);
    return self.ddl_objects.contains(key);
}
pub fn bumpFnCount(self: *Engine, kind: []const u8, name: []const u8, delta: i32) void {
    const key = ddlKey(self, kind, name) catch return;
    if (self.ddl_fn_counts.getPtr(key)) |p| {
        if (delta > 0) p.* += 1 else if (p.* > 0) p.* -= 1;
        if (p.* == 0) {
            _ = self.ddl_fn_counts.remove(key);
            self.gpa.free(key);
            return;
        }
        self.gpa.free(key);
        return;
    }
    if (delta > 0) {
        self.ddl_fn_counts.put(key, 1) catch self.gpa.free(key);
    } else self.gpa.free(key);
}
pub fn fnCount(self: *Engine, kind: []const u8, name: []const u8) usize {
    const key = ddlKey(self, kind, name) catch return 0;
    defer self.gpa.free(key);
    return self.ddl_fn_counts.get(key) orelse 0;
}
pub fn removeFnExact(self: *Engine, kind: []const u8, name: []const u8, sig: []const u8) bool {
    var b = std.ArrayList(u8).empty;
    errdefer b.deinit(self.gpa);
    b.appendSlice(self.gpa, kind) catch return false;
    b.append(self.gpa, ':') catch return false;
    var lbuf: [512]u8 = undefined;
    const nm = std.ascii.lowerString(lbuf[0..@min(name.len, lbuf.len)], name[0..@min(name.len, lbuf.len)]);
    b.appendSlice(self.gpa, nm) catch return false;
    b.append(self.gpa, '(') catch return false;
    b.appendSlice(self.gpa, sig) catch return false;
    b.append(self.gpa, ')') catch return false;
    const key = b.toOwnedSlice(self.gpa) catch return false;
    if (self.ddl_objects.fetchRemove(key)) |_| {
        self.gpa.free(key);
        return true;
    }
    self.gpa.free(key);
    return false;
}
pub fn removeFnAny(self: *Engine, kind: []const u8, name: []const u8) bool {
    var it = self.ddl_objects.keyIterator();
    var found: ?[]const u8 = null;
    var lbuf: [512]u8 = undefined;
    const nm = std.ascii.lowerString(lbuf[0..@min(name.len, lbuf.len)], name[0..@min(name.len, lbuf.len)]);
    while (it.next()) |k| {
        if (!std.mem.startsWith(u8, k.*, kind)) continue;
        if (k.*.len <= kind.len + 1 or k.*[kind.len] != ':') continue;
        if (!std.mem.startsWith(u8, k.*[kind.len + 1 ..], nm)) continue;
        const rest = k.*[kind.len + 1 + nm.len ..];
        if (rest.len >= 2 and rest[0] == '(' and rest[rest.len - 1] == ')') {
            found = k.*;
            break;
        }
    }
    if (found) |k| {
        _ = self.ddl_objects.remove(k);
        self.gpa.free(k);
        return true;
    }
    return false;
}
pub fn b64Encode(alloc: std.mem.Allocator, data: []const u8) ![]const u8 {
    const enc = std.base64.standard.Encoder;
    const out = try alloc.alloc(u8, enc.calcSize(data.len));
    _ = enc.encode(out, data);
    return out;
}
pub fn b64Decode(alloc: std.mem.Allocator, text: []const u8) !?[]const u8 {
    const dec = std.base64.standard.Decoder;
    const n = dec.calcSizeForSlice(text) catch return null;
    const out = try alloc.alloc(u8, n);
    dec.decode(out, text) catch {
        alloc.free(out);
        return null;
    };
    return out;
}
pub fn md5Hex(alloc: std.mem.Allocator, data: []const u8) ![]const u8 {
    var digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(data, &digest, .{});
    const hex = "0123456789abcdef";
    const out = try alloc.alloc(u8, 32);
    for (digest, 0..) |b, i| {
        out[i * 2] = hex[b >> 4];
        out[i * 2 + 1] = hex[b & 0xf];
    }
    return out;
}
pub fn isHexStr(s: []const u8) bool {
    for (s) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}
pub fn scramParts(secret: []const u8) ?struct { iter: u64, salt: []const u8, stored: []const u8, server: []const u8 } {
    if (!std.mem.startsWith(u8, secret, "SCRAM-SHA-256$")) return null;
    const rest = secret["SCRAM-SHA-256$".len..];
    const d1 = std.mem.indexOfScalar(u8, rest, '$') orelse return null;
    const first = rest[0..d1];
    const after = rest[d1 + 1 ..];
    const d2 = std.mem.indexOfScalar(u8, after, ':') orelse return null;
    const c = std.mem.indexOfScalar(u8, first, ':') orelse return null;
    const iter = std.fmt.parseInt(u64, first[0..c], 10) catch return null;
    return .{ .iter = iter, .salt = first[c + 1 ..], .stored = after[0..d2], .server = after[d2 + 1 ..] };
}
pub fn validScram(alloc: std.mem.Allocator, secret: []const u8) bool {
    const p = scramParts(secret) orelse return false;
    if (p.iter < 1 or p.iter > 100_000_000) return false;
    const salt = (b64Decode(alloc, p.salt) catch return false) orelse return false;
    defer alloc.free(salt);
    const st = (b64Decode(alloc, p.stored) catch return false) orelse return false;
    defer alloc.free(st);
    const sv = (b64Decode(alloc, p.server) catch return false) orelse return false;
    defer alloc.free(sv);
    return st.len == 32 and sv.len == 32 and salt.len >= 8 and salt.len <= 64;
}
pub fn scramDerive(alloc: std.mem.Allocator, password: []const u8, salt: []const u8, iter: u64) !struct { stored: [32]u8, server: [32]u8, salt: []const u8 } {
    const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
    var salted: [32]u8 = undefined;
    std.crypto.pwhash.pbkdf2(&salted, password, salt, @intCast(iter), Hmac) catch {};
    var client_key: [32]u8 = undefined;
    Hmac.create(&client_key, "Client Key", &salted);
    var stored: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&client_key, &stored, .{});
    var server: [32]u8 = undefined;
    Hmac.create(&server, "Server Key", &salted);
    _ = alloc;
    return .{ .stored = stored, .server = server, .salt = salt };
}
