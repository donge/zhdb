const std = @import("std");
const engine_mod = @import("../engine.zig");
const Engine = engine_mod.Engine;
const sql = @import("../sql.zig");
const columnar = @import("../columnar.zig");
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

pub fn execDropAggregate(self: *Engine, alloc: std.mem.Allocator, a: anytype) EngineError!Result {
    if (!a.if_exists) {
    var ait = std.mem.splitScalar(u8, a.args_text, ',');
    while (ait.next()) |raw| {
        const t = std.mem.trim(u8, raw, " \t\r\n");
        if (t.len == 0 or std.mem.eql(u8, t, "*")) continue;
        if (!self.regTypeKnown(t)) {
            setDiag("type \"{s}\" does not exist", .{t});
            return error.RawDdlError;
        }
    }
    }
    const args = try self.normAggArgs(alloc, a.args_text);
    const key = try self.aggKeyAlloc(alloc, a.name, args);
    if (self.aggs.fetchRemove(key)) |old| {
        self.gpa.free(old.key);
        const o = old.value;
        self.gpa.free(o.name);
        self.gpa.free(o.args);
        self.gpa.free(o.ret);
        self.gpa.free(o.stype);
        self.gpa.free(o.sfunc);
        self.gpa.free(o.finalfunc);
        self.gpa.free(o.combine);
        self.gpa.free(o.serial);
        self.gpa.free(o.deserial);
        self.gpa.free(o.parallel);
        self.gpa.free(o.comment);
        var si: usize = 0;
        while (si < self.agg_seq.items.len) {
            if (std.mem.eql(u8, self.agg_seq.items[si], key)) {
                self.gpa.free(self.agg_seq.items[si]);
                _ = self.agg_seq.orderedRemove(si);
            } else si += 1;
        }
        self.invalidateCatalogs();
        return .{};
    }
    if (a.if_exists) return .{};
    setDiag("aggregate {s} does not exist", .{key});
    return error.RawDdlError;
}
pub fn recordRule(self: *Engine, txt: []const u8, name: []const u8, rel: []const u8) void {
    const on_i = Engine.ciIndex(txt, " on ") orelse return;
    var rest = std.mem.trim(u8, txt[on_i + 4 ..], " \t\r\n");
    var ev_end: usize = 0;
    while (ev_end < rest.len and !std.ascii.isWhitespace(rest[ev_end])) ev_end += 1;
    if (ev_end == 0) return;
    const event = rest[0..ev_end];
    rest = rest[ev_end..];
    var cond = false;
    const do_i = Engine.ciIndex(rest, " do ") orelse return;
    const before_do = rest[0..do_i];
    if (Engine.ciIndex(before_do, " where ") != null) cond = true;
    var tail = std.mem.trim(u8, rest[do_i + 4 ..], " \t\r\n");
    var also = false;
    if (std.ascii.startsWithIgnoreCase(tail, "also")) {
        also = true;
        tail = std.mem.trim(u8, tail[4..], " \t\r\n");
    } else if (std.ascii.startsWithIgnoreCase(tail, "instead")) {
        tail = std.mem.trim(u8, tail[7..], " \t\r\n");
    }
    const util = std.ascii.startsWithIgnoreCase(tail, "notify");
    const multi = tail.len > 0 and tail[0] == '(';
    const nothing = std.ascii.startsWithIgnoreCase(tail, "nothing");
    var tb: [128]u8 = undefined;
    var eb: [32]u8 = undefined;
    const tl = std.ascii.lowerString(tb[0..@min(rel.len, tb.len)], rel[0..@min(rel.len, tb.len)]);
    const el = std.ascii.lowerString(eb[0..@min(event.len, eb.len)], event[0..@min(event.len, eb.len)]);
    const key = std.fmt.allocPrint(self.gpa, "{s}|{s}", .{ tl, el }) catch return;
    const nm = self.gpa.dupe(u8, name) catch "";
    const ev = self.gpa.dupe(u8, el) catch "";
    const tb2 = self.gpa.dupe(u8, tl) catch "";
    if (self.rules.fetchRemove(key)) |old| {
        self.gpa.free(old.key);
        self.gpa.free(old.value.name);
        self.gpa.free(old.value.event);
        self.gpa.free(old.value.table);
    }
    self.rules.put(key, .{ .name = nm, .event = ev, .table = tb2, .also = also, .nothing = nothing, .multi = multi, .conditional = cond, .utility = util }) catch {};
}
pub fn recordTrigger(self: *Engine, txt: []const u8, name: []const u8, rel: []const u8) void {
    const on_i = Engine.ciIndex(txt, " on ") orelse return;
    const head = txt[0..on_i];
    const before = Engine.ciIndex(head, " before ") != null;
    const ins = Engine.ciIndex(head, "insert") != null;
    const upd = Engine.ciIndex(head, "update") != null;
    const del = Engine.ciIndex(head, "delete") != null;
    var rest = std.mem.trim(u8, txt[on_i + 4 ..], " \t\r\n");
    var te: usize = 0;
    while (te < rest.len and !std.ascii.isWhitespace(rest[te])) te += 1;
    rest = rest[te..];
    var func: []const u8 = "";
    if (Engine.ciIndex(rest, "execute")) |ex| {
        var tail = rest[ex + 7 ..];
        if (Engine.ciIndex(tail, "procedure")) |pp| tail = tail[pp + 9 ..] else if (Engine.ciIndex(tail, "function")) |pf| tail = tail[pf + 8 ..];
        var ft = std.mem.trim(u8, tail, " \t\r\n");
        var fe: usize = 0;
        while (fe < ft.len and (std.ascii.isAlphanumeric(ft[fe]) or ft[fe] == '_' or ft[fe] == '.')) fe += 1;
        func = ft[0..fe];
    }
    if (func.len == 0) return;
    const key = std.fmt.allocPrint(self.gpa, "{s}|{s}", .{ rel, name }) catch return;
    const nm = self.gpa.dupe(u8, name) catch "";
    const tb = self.gpa.dupe(u8, rel) catch "";
    const fnm = self.gpa.dupe(u8, func) catch "";
    if (self.triggers.fetchRemove(key)) |old| {
        self.gpa.free(old.key);
        self.gpa.free(old.value.name);
        self.gpa.free(old.value.table);
        self.gpa.free(old.value.func);
    }
    self.triggers.put(key, .{ .name = nm, .table = tb, .func = fnm, .before = before, .insert = ins, .update = upd, .delete = del }) catch {};
}
pub fn dropRuleTrigger(self: *Engine, kind: []const u8, rel: []const u8, nm: []const u8) void {
    if (engine_mod.eqi(kind, "rule")) {
        var it = self.rules.iterator();
        var victim: ?[]const u8 = null;
        while (it.next()) |e| {
            if (std.ascii.eqlIgnoreCase(e.value_ptr.table, rel) and std.ascii.eqlIgnoreCase(e.value_ptr.name, nm)) {
                victim = e.key_ptr.*;
                break;
            }
        }
        if (victim) |k| {
            const key = self.gpa.dupe(u8, k) catch return;
            if (self.rules.fetchRemove(key)) |old| {
                self.gpa.free(old.key);
                self.gpa.free(old.value.name);
                self.gpa.free(old.value.event);
                self.gpa.free(old.value.table);
            }
            self.gpa.free(key);
        }
    } else {
        var it = self.triggers.iterator();
        var victim: ?[]const u8 = null;
        while (it.next()) |e| {
            if (std.ascii.eqlIgnoreCase(e.value_ptr.table, rel) and std.ascii.eqlIgnoreCase(e.value_ptr.name, nm)) {
                victim = e.key_ptr.*;
                break;
            }
        }
        if (victim) |k| {
            const key = self.gpa.dupe(u8, k) catch return;
            if (self.triggers.fetchRemove(key)) |old| {
                self.gpa.free(old.key);
                self.gpa.free(old.value.name);
                self.gpa.free(old.value.table);
                self.gpa.free(old.value.func);
            }
            self.gpa.free(key);
        }
    }
}
pub fn rawDropDdl(self: *Engine, alloc: std.mem.Allocator, c: *engine_mod.RawCur, text: []const u8) EngineError!Result {
    var w = c.next() orelse return .{};
    if (engine_mod.eqi(w, "tuple") or engine_mod.eqi(w, "instance") or engine_mod.eqi(w, "rewrite")) {
        setDiag("syntax error at or near \"{s}\"", .{w});
        return error.RawDdlError;
    }
    if (engine_mod.eqi(w, "index")) {
        var ifx = false;
        var nm = c.next() orelse {
            setDiag("syntax error at or near \";\"", .{});
            return error.RawDdlError;
        };
        if (nm.len > 0 and std.ascii.isDigit(nm[0])) {
            setDiag("syntax error at or near \"{s}\"", .{nm});
            return error.RawDdlError;
        }
        if (engine_mod.eqi(nm, "concurrently")) nm = c.next() orelse return .{};
        if (engine_mod.eqi(nm, "if")) {
            _ = c.next();
            ifx = true;
            nm = c.next() orelse return .{};
        }
        var full = nm;
        if (std.mem.indexOfScalar(u8, full, ',') != null) full = full[0..std.mem.indexOfScalar(u8, full, ',').?];
        var ilb: [256]u8 = undefined;
        const il = std.ascii.lowerString(ilb[0..@min(full.len, ilb.len)], full[0..@min(full.len, ilb.len)]);
        if (self.index_names.get(il) != null) {
            const tbl = self.index_names.get(il).?;
            if (!self.isOwnerRole("table", tbl)) {
                setDiag("must be owner of index {s}", .{stripSchema(full)});
                return error.RawDdlError;
            }
            self.dropIndexByName(full);
            self.invalidateCatalogs();
            return .{};
        }
        if (!ifx) {
            setDiag("index \"{s}\" does not exist", .{stripSchema(full)});
            return error.TableNotFound;
        }
        return .{};
    }
    if (engine_mod.eqi(w, "materialized")) {
        _ = c.next();
        w = "view";
    } else if (engine_mod.eqi(w, "foreign")) {
        const n = c.next() orelse return .{};
        if (engine_mod.eqi(n, "data")) {
            _ = c.next();
            w = "fdw";
        } else w = "foreign table";
    } else if (engine_mod.eqi(w, "text")) {
        _ = c.next();
        const sub = c.next() orelse return .{};
        w = try std.fmt.allocPrint(alloc, "text search {s}", .{sub});
    } else if (engine_mod.eqi(w, "operator")) {
        const rest0 = std.mem.trim(u8, c.s[c.i..], " \t\r\n;");
        const n = c.next() orelse {
            setDiag("syntax error at or near \";\"", .{});
            return error.RawDdlError;
        };
        if (engine_mod.eqi(n, "class") or engine_mod.eqi(n, "family")) {
            var ifx = false;
            var nm = c.next() orelse return .{};
            if (engine_mod.eqi(nm, "if")) {
                _ = c.next();
                ifx = true;
                nm = c.next() orelse return .{};
            }
            var am: []const u8 = "";
            while (c.next()) |x| if (engine_mod.eqi(x, "using")) {
                am = c.next() orelse "";
                break;
            };
            const builtin = engine_mod.eqi(am, "btree") or engine_mod.eqi(am, "hash") or engine_mod.eqi(am, "gist") or engine_mod.eqi(am, "spgist") or engine_mod.eqi(am, "gin") or engine_mod.eqi(am, "brin");
            if (!builtin) {
                setDiag("access method \"{s}\" does not exist", .{am});
                return error.RawDdlError;
            }
            var nb: [64]u8 = undefined;
            var ab: [64]u8 = undefined;
            const nlow = std.ascii.lowerString(nb[0..@min(n.len, nb.len)], n[0..@min(n.len, nb.len)]);
            const alow = std.ascii.lowerString(ab[0..@min(am.len, ab.len)], am[0..@min(am.len, ab.len)]);
            const kind = try std.fmt.allocPrint(alloc, "operator {s}:{s}", .{ nlow, alow });
            if (!self.removeDdlObject(kind, nm)) {
                if (!ifx) {
                    var nb2: [64]u8 = undefined;
                    const nlow2 = std.ascii.lowerString(nb2[0..@min(n.len, nb2.len)], n[0..@min(n.len, nb2.len)]);
                    setDiag("operator {s} \"{s}\" does not exist for access method \"{s}\"", .{ nlow2, nm, am });
                    return error.RawDdlError;
                }
            }
            return .{};
        }
        if (!engine_mod.eqi(n, "class") and !engine_mod.eqi(n, "family") and !engine_mod.eqi(n, "if")) {
            if (rest0.len == 0) { setDiag("syntax error at or near \";\"", .{}); return error.RawDdlError; }
            if (rest0[0] == '(') { setDiag("syntax error at or near \"(\"", .{}); return error.RawDdlError; }
            const opar = std.mem.indexOfScalar(u8, rest0, '(');
            if (opar == null) {
                const cpos = std.mem.indexOfScalar(u8, rest0, ',');
                setDiag("syntax error at or near \"{s}\"", .{if (cpos != null) "," else ";"});
                return error.RawDdlError;
            }
            const op = opar.?;
            const close = std.mem.indexOfScalarPos(u8, rest0, op + 1, ')') orelse rest0.len;
            const inside = std.mem.trim(u8, rest0[op + 1 .. close], " \t\r\n");
            if (inside.len == 0) { setDiag("syntax error at or near \")\"", .{}); return error.RawDdlError; }
            if (std.mem.indexOfScalar(u8, inside, ',') == null) {
                setDiag("missing argument\nHINT:  Use NONE to denote the missing argument of a unary operator.", .{});
                return error.RawDdlError;
            }
            var pit = std.mem.splitScalar(u8, inside, ',');
            const p1 = std.mem.trim(u8, pit.next() orelse "", " \t\r\n");
            const p2 = std.mem.trim(u8, pit.next() orelse "", " \t\r\n");
            if (p1.len == 0) { setDiag("syntax error at or near \",\"", .{}); return error.RawDdlError; }
            if (p2.len == 0) { setDiag("syntax error at or near \")\"", .{}); return error.RawDdlError; }
            if (!std.ascii.eqlIgnoreCase(p1, "NONE") and !self.regTypeKnown(p1)) { setDiag("type \"{s}\" does not exist", .{p1}); return error.RawDdlError; }
            if (!std.ascii.eqlIgnoreCase(p2, "NONE") and !self.regTypeKnown(p2)) { setDiag("type \"{s}\" does not exist", .{p2}); return error.RawDdlError; }
        }
        var ifx = false;
        var sym = n;
        if (engine_mod.eqi(sym, "if")) {
            _ = c.next();
            ifx = true;
            sym = c.next() orelse return .{};
        }
        const content = c.parens() orelse "";
        var lt: []const u8 = "none";
        var rt: []const u8 = "none";
        if (content.len > 0) {
            var it = std.mem.splitScalar(u8, content, ',');
            lt = std.mem.trim(u8, it.next() orelse "none", " \t\r\n");
            rt = std.mem.trim(u8, it.next() orelse "none", " \t\r\n");
        }
        const key = try std.fmt.allocPrint(alloc, "{s}:{s}:{s}", .{ try engine_mod.canonType(alloc, lt), try engine_mod.canonType(alloc, rt), sym });
        if (!self.removeDdlObject("operator", key)) {
            if (!ifx) {
                if (std.ascii.eqlIgnoreCase(lt, "none")) {
                    setDiag("operator does not exist: {s} {s}", .{ sym, try engine_mod.canonType(alloc, rt) });
                } else if (std.ascii.eqlIgnoreCase(rt, "none")) {
                    setDiag("postfix operators are not supported", .{});
                } else {
                    setDiag("operator does not exist: {s} {s} {s}", .{ try engine_mod.canonType(alloc, lt), sym, try engine_mod.canonType(alloc, rt) });
                }
                return error.RawDdlError;
            }
        }
        return .{};
    } else if (engine_mod.eqi(w, "access")) {
        _ = c.next();
        var ifx = false;
        var name = c.next() orelse return .{};
        if (engine_mod.eqi(name, "if")) {
            _ = c.next();
            ifx = true;
            name = c.next() orelse return .{};
        }
        if (ifx) return .{};
        if (engine_mod.eqi(name, "btree") or engine_mod.eqi(name, "hash") or engine_mod.eqi(name, "gist") or engine_mod.eqi(name, "spgist") or engine_mod.eqi(name, "gin") or engine_mod.eqi(name, "brin")) return .{};
        if (!self.removeDdlObject("access method", name)) {
            setDiag("access method \"{s}\" does not exist", .{name});
            return error.RawDdlError;
        }
        return .{};
    } else if (engine_mod.eqi(w, "cast")) {
        var ifx = false;
        var paren = c.parens() orelse "";
        if (paren.len == 0) {
            if (engine_mod.eqi(c.next() orelse "", "if")) {
                _ = c.next();
                ifx = true;
            }
            paren = c.parens() orelse "";
        }
        var src: []const u8 = "";
        var dst: []const u8 = "";
        if (std.mem.indexOf(u8, paren, " AS ")) |p| {
            src = std.mem.trim(u8, paren[0..p], " ");
            dst = std.mem.trim(u8, paren[p + 4 ..], " ");
        } else if (std.mem.indexOf(u8, paren, " as ")) |p| {
            src = std.mem.trim(u8, paren[0..p], " ");
            dst = std.mem.trim(u8, paren[p + 4 ..], " ");
        }
        const sc = try engine_mod.canonType(alloc, src);
        const dc = try engine_mod.canonType(alloc, dst);
        if (!ifx) {
            setDiag("cast from type {s} to type {s} does not exist", .{ sc, dc });
            return error.RawDdlError;
        }
        return .{};
    } else if (engine_mod.eqi(w, "trigger") or engine_mod.eqi(w, "rule")) {
        const kind = if (engine_mod.eqi(w, "trigger")) "trigger" else "rule";
        var ifx = false;
        var nm = c.next() orelse {
            setDiag("syntax error at or near \";\"", .{});
            return error.RawDdlError;
        };
        if (nm.len > 0 and std.ascii.isDigit(nm[0])) {
            setDiag("syntax error at or near \"{s}\"", .{nm});
            return error.RawDdlError;
        }
        if (engine_mod.eqi(nm, "if")) {
            _ = c.next();
            ifx = true;
            nm = c.next() orelse return .{};
        }
        var rel: []const u8 = "";
        while (c.next()) |x| if (engine_mod.eqi(x, "on")) {
            rel = c.next() orelse "";
            break;
        };
        if (std.mem.indexOfScalar(u8, rel, '.')) |_| {
            if (!ifx) {
                const sp = std.mem.indexOfScalar(u8, rel, '.').?;
                setDiag("schema \"{s}\" does not exist", .{rel[0..sp]});
                return error.RawDdlError;
            }
            return .{};
        }
        if (self.find(rel) == null) {
            if (!ifx) {
                setDiag("relation \"{s}\" does not exist", .{rel});
                return error.RawDdlError;
            }
            return .{};
        }
        const key = try std.fmt.allocPrint(alloc, "{s}:{s}", .{ rel, nm });
        if (!self.removeDdlObject(kind, key)) {
            if (!ifx) {
                setDiag("{s} \"{s}\" for {s} \"{s}\" does not exist", .{ kind, nm, if (engine_mod.eqi(kind, "trigger")) "table" else "relation", rel });
                return error.RawDdlError;
            }
        }
        self.dropRuleTrigger(kind, rel, nm);
        return .{};
    } else if (engine_mod.eqi(w, "function") or engine_mod.eqi(w, "procedure") or engine_mod.eqi(w, "routine") or engine_mod.eqi(w, "aggregate")) {
        const kind0 = if (engine_mod.eqi(w, "function")) "function" else if (engine_mod.eqi(w, "procedure")) "procedure" else if (engine_mod.eqi(w, "routine")) "routine" else "aggregate";
        const restf = std.mem.trim(u8, c.s[c.i..], " \t\r\n;");
        if (restf.len > 0 and restf[0] == '(') {
            setDiag("syntax error at or near \"(\"", .{});
            return error.RawDdlError;
        }
        var ifx = false;
        var nm = c.next() orelse {
            setDiag("syntax error at or near \";\"", .{});
            return error.RawDdlError;
        };
        if (nm.len > 0 and (std.ascii.isDigit(nm[0]) or nm[0] == '(')) {
            setDiag("syntax error at or near \"{s}\"", .{if (nm[0] == '(') "(" else nm});
            return error.RawDdlError;
        }
        if (engine_mod.eqi(nm, "if")) {
            _ = c.next();
            ifx = true;
            nm = c.next() orelse return .{};
        }
        const args = c.parens() orelse "";
        const sig = try engine_mod.canonSig(alloc, args);
        const label = if (engine_mod.eqi(kind0, "aggregate")) "aggregate" else if (engine_mod.eqi(kind0, "function")) "function" else if (engine_mod.eqi(kind0, "procedure")) "procedure" else "routine";
        if (engine_mod.eqi(kind0, "aggregate")) {
            if (!ifx) {
                if (sig.len == 0) setDiag("aggregate {s}(*) does not exist", .{nm}) else setDiag("aggregate {s}({s}) does not exist", .{ nm, sig });
                return error.RawDdlError;
            }
            return .{};
        }
        if (sig.len > 0) {
            var fdep_disp: ?[]const u8 = null;
            var fdep_key: ?[]const u8 = null;
            {
                var vb: [128]u8 = undefined;
                const vlow = std.ascii.lowerString(vb[0..@min(nm.len, vb.len)], nm[0..@min(nm.len, vb.len)]);
                for (self.agg_seq.items) |k2| {
                    const ag = self.aggs.get(k2) orelse continue;
                    const hit = std.ascii.eqlIgnoreCase(ag.sfunc, vlow) or std.ascii.eqlIgnoreCase(ag.finalfunc, vlow) or
                        std.ascii.eqlIgnoreCase(ag.combine, vlow) or std.ascii.eqlIgnoreCase(ag.serial, vlow) or std.ascii.eqlIgnoreCase(ag.deserial, vlow);
                    if (!hit) continue;
                    var nb3: [128]u8 = undefined;
                    const anl = std.ascii.lowerString(nb3[0..@min(ag.name.len, nb3.len)], ag.name[0..@min(ag.name.len, nb3.len)]);
                    const abase = if (std.mem.lastIndexOfScalar(u8, anl, '.')) |d| anl[d + 1 ..] else anl;
                    fdep_disp = std.fmt.allocPrint(self.gpa, "{s}({s})", .{ abase, ag.args }) catch null;
                    fdep_key = k2;
                    break;
                }
            }
            if (fdep_disp != null) {
                const cascade = if (Engine.ciIndex(text, "cascade")) |_| true else false;
                if (!cascade) {
                    setDiag("cannot drop function {s} because other objects depend on it\nDETAIL:  function {s} depends on function {s}\nHINT:  Use DROP ... CASCADE to drop the dependent objects too.", .{ nm, fdep_disp.?, nm });
                    return error.RawDdlError;
                }
                engine_mod.pushNotice("drop cascades to function {s}", .{fdep_disp.?});
                if (fdep_key) |fk| {
                    if (self.aggs.fetchRemove(fk)) |old2| {
                        self.gpa.free(old2.key);
                        const o2 = old2.value;
                        self.gpa.free(o2.name);
                        self.gpa.free(o2.args);
                        self.gpa.free(o2.ret);
                        self.gpa.free(o2.stype);
                        self.gpa.free(o2.sfunc);
                        self.gpa.free(o2.finalfunc);
                        self.gpa.free(o2.combine);
                        self.gpa.free(o2.serial);
                        self.gpa.free(o2.deserial);
                        self.gpa.free(o2.parallel);
                        self.gpa.free(o2.comment);
                    }
                }
            }
            var removed_fn = self.removeFnExact(kind0, nm, sig);
            if (!removed_fn and self.fnCount(kind0, nm) == 1) {
                _ = self.removeFnAny(kind0, nm);
                removed_fn = true;
            }
            if (!removed_fn) {
                if (!ifx) {
                    setDiag("{s} {s}({s}) does not exist", .{ label, nm, sig });
                    return error.RawDdlError;
                }
            } else self.bumpFnCount(kind0, nm, -1);
            return .{};
        }
        var cnt = self.fnCount(kind0, nm);
        if (engine_mod.eqi(kind0, "routine")) cnt = self.fnCount("function", nm) + self.fnCount("procedure", nm);
        if (cnt > 1) {
            setDiag("{s} name \"{s}\" is not unique\nHINT:  Specify the argument list to select the {s} unambiguously.", .{ label, nm, label });
            return error.RawDdlError;
        }
        if (cnt == 1) {
            const k = if (engine_mod.eqi(kind0, "routine")) (if (self.fnCount("function", nm) == 1) "function" else "procedure") else kind0;
            _ = self.removeFnAny(k, nm);
            self.bumpFnCount(k, nm, -1);
            return .{};
        }
        if (!ifx) {
            setDiag("{s} {s}() does not exist", .{ label, nm });
            return error.RawDdlError;
        }
        return .{};
    }
    var ifx = false;
    var nm = c.next() orelse return .{};
    if (engine_mod.eqi(nm, "if")) {
        _ = c.next();
        ifx = true;
        nm = c.next() orelse return .{};
    }
    var lb: [128]u8 = undefined;
    const kind = if (engine_mod.eqi(w, "user") or engine_mod.eqi(w, "role") or engine_mod.eqi(w, "group")) "role" else std.ascii.lowerString(lb[0..@min(w.len, lb.len)], w[0..@min(w.len, lb.len)]);
    if (std.mem.eql(u8, kind, "schema")) {
        self.clearOwner("schema", nm);
        if (self.schema_oids.fetchRemove(nm)) |kv| self.gpa.free(kv.key);
    }
    if (engine_mod.eqi(kind, "role") and self.hasDdlObject("role", nm)) try self.checkDropRole(alloc, nm);
    var missing = !self.removeDdlObject(kind, nm);
    if (engine_mod.eqi(kind, "role")) {
        while (c.next()) |more| {
            if (engine_mod.eqi(more, "cascade") or engine_mod.eqi(more, "restrict")) break;
            _ = self.removeDdlObject("role", more);
        }
    }
    if (missing and !ifx) {
        setDiag("{s} \"{s}\" does not exist", .{ Engine.ddlLabel(kind), nm });
        return error.RawDdlError;
    }
    _ = &missing;
    return .{};
}
pub fn execCreateIndex(self: *Engine, name: []const u8, table: []const u8, col: []const u8, unique: bool, fillfactor: ?i64, expr_func: []const u8, if_not_exists: bool) EngineError!Result {
    if (if_not_exists) {
        var ib: [256]u8 = undefined;
        const il = std.ascii.lowerString(ib[0..@min(name.len, ib.len)], name[0..@min(name.len, ib.len)]);
        if (self.index_names.contains(il)) return .{};
    }
    if (fillfactor) |ff| {
        if (ff < 10 or ff > 100) {
            setDiag("value {d} out of bounds for option \"fillfactor\"\nDETAIL:  Valid values are between \"10\" and \"100\".", .{ff});
            return error.RawDdlError;
        }
    }
    self.registerDdlObject("index", name);
    if (expr_func.len > 0) {
        var tb: [256]u8 = undefined;
        const tl = std.ascii.lowerString(tb[0..@min(table.len, tb.len)], table[0..@min(table.len, tb.len)]);
        const ek = self.gpa.dupe(u8, tl) catch return error.OutOfMemory;
        const ev = self.gpa.dupe(u8, expr_func) catch return error.OutOfMemory;
        if (self.index_expr_funcs.fetchRemove(tl)) |old| {
            self.gpa.free(old.key);
            self.gpa.free(old.value);
        }
        self.index_expr_funcs.put(ek, ev) catch {};
    }
    if (expr_func.len > 0) self.execMaintenance(table, 1);
    {
        var nb: [256]u8 = undefined;
        const nlow = std.ascii.lowerString(nb[0..@min(name.len, nb.len)], name[0..@min(name.len, nb.len)]);
        var tbuf: [256]u8 = undefined;
        const tlow = std.ascii.lowerString(tbuf[0..@min(table.len, tbuf.len)], table[0..@min(table.len, tbuf.len)]);
        const key = self.gpa.dupe(u8, nlow) catch return error.OutOfMemory;
        const tval = self.gpa.dupe(u8, tlow) catch {
            self.gpa.free(key);
            return error.OutOfMemory;
        };
        self.index_names.put(key, tval) catch {
            self.gpa.free(key);
            self.gpa.free(tval);
        };
        if (!self.index_oids.contains(nlow)) {
            const ok = self.gpa.dupe(u8, nlow) catch return error.OutOfMemory;
            self.index_oids.put(ok, self.next_index_oid) catch self.gpa.free(ok);
            self.next_index_oid += 1;
        }
        if (col.len == 0 and !self.index_expr.contains(nlow)) {
            const ek = self.gpa.dupe(u8, nlow) catch return error.OutOfMemory;
            self.index_expr.put(ek, {}) catch self.gpa.free(ek);
        }
    }
    if (unique) {
        var tb: [256]u8 = undefined;
        var cb: [256]u8 = undefined;
        const tlow = std.ascii.lowerString(tb[0..@min(table.len, tb.len)], table[0..@min(table.len, tb.len)]);
        const clow = std.ascii.lowerString(cb[0..@min(col.len, cb.len)], col[0..@min(col.len, cb.len)]);
        const key = std.fmt.allocPrint(self.gpa, "{s}.{s}", .{ tlow, clow }) catch return error.OutOfMemory;
        var nb: [256]u8 = undefined;
        const nlow = std.ascii.lowerString(nb[0..@min(name.len, nb.len)], name[0..@min(name.len, nb.len)]);
        const cname = self.gpa.dupe(u8, nlow) catch return error.OutOfMemory;
        self.unique_idx.put(key, cname) catch {
            self.gpa.free(key);
            self.gpa.free(cname);
            return error.OutOfMemory;
        };
    }
    self.invalidateCatalogs();
    if (col.len == 0) return .{};
    const ct = self.findColumnar(table) orelse {
        if (self.find(table) == null) return error.TableNotFound;
        return .{};
    };
    const ci = ct.find(col) orelse return error.UnknownColumn;
    const vals = switch (ct.data[ci]) {
        .ints => |v| v,
        else => return .{},
    };
    if (ct.keyidx.len == 0) {
        ct.keyidx = try ct.arena.allocator().alloc(?*columnar.KeyIndex, ct.cols.len);
        @memset(ct.keyidx, null);
    }
    ct.keyidx[ci] = try columnar.KeyIndex.build(ct.arena.allocator(), vals, ct.block_rows);
    return .{ .affected = 1 };
}
pub fn splitOnConjuncts(
    alloc: std.mem.Allocator,
    e: *sql.Expr,
    eqs: *std.ArrayList(*sql.Expr),
    others: *std.ArrayList(*sql.Expr),
) EngineError!void {
    if (e.* == .binary and e.binary.op == .and_op) {
        try splitOnConjuncts(alloc, e.binary.lhs, eqs, others);
        try splitOnConjuncts(alloc, e.binary.rhs, eqs, others);
        return;
    }
    if (e.* == .binary and e.binary.op == .eq) {
        try eqs.append(alloc, e);
    } else {
        try others.append(alloc, e);
    }
}
pub fn appendColKey(
    self: *Engine,
    buf: *std.ArrayList(u8),
    ct: *columnar.Table,
    col: usize,
    row: usize,
    alloc: std.mem.Allocator,
) bool {
    _ = self;
    switch (ct.data[col]) {
        .ints, .ints8, .ints16, .ints32 => {
            var b: [8]u8 = undefined;
            std.mem.writeInt(i64, &b, ct.data[col].intAt(row), .little);
            buf.appendSlice(alloc, &b) catch return false;
        },
        .floats => |v| {
            var b: [8]u8 = undefined;
            std.mem.writeInt(i64, &b, engine_mod.f64Key(v[row]), .little);
            buf.appendSlice(alloc, &b) catch return false;
        },
        .strs => |sd| {
            const t = sd.at(row);
            var lb: [4]u8 = undefined;
            std.mem.writeInt(u32, &lb, @intCast(t.len), .little);
            buf.appendSlice(alloc, &lb) catch return false;
            buf.appendSlice(alloc, t) catch return false;
        },
    }
    return true;
}
pub fn exactExtraRatio(
    self: *Engine,
    lt: *Table,
    rt: *Table,
    keys: []const [2]usize,
) ?f64 {
    if (keys.len == 0 or keys.len > 8) return null;
    const lct = self.findColumnar(lt.name) orelse return null;
    const rct = self.findColumnar(rt.name) orelse return null;
    const ln = lct.nrows;
    const rn = rct.nrows;
    if (ln > 2_000_000 or rn > 2_000_000) return null;
    for (keys) |k| {
        if (k[0] >= lct.data.len or k[1] >= rct.data.len) return null;
    }
    var all_map = std.StringHashMap(u32).init(self.gpa);
    defer {
        var it = all_map.keyIterator();
        while (it.next()) |k| self.gpa.free(k.*);
        all_map.deinit();
    }
    var prim_map = std.StringHashMap(u32).init(self.gpa);
    defer {
        var it = prim_map.keyIterator();
        while (it.next()) |k| self.gpa.free(k.*);
        prim_map.deinit();
    }
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(self.gpa);
    var ri: usize = 0;
    while (ri < rn) : (ri += 1) {
        if (rct.isDeleted(ri)) continue;
        var ok = true;
        for (keys) |k| {
            if (rct.isNull(k[1], ri)) {
                ok = false;
                break;
            }
        }
        if (!ok) continue;
        buf.clearRetainingCapacity();
        for (keys) |k| {
            if (!self.appendColKey(&buf, rct, k[1], ri, self.gpa)) return null;
        }
        const gop = all_map.getOrPut(buf.items) catch return null;
        if (!gop.found_existing) {
            gop.key_ptr.* = self.gpa.dupe(u8, buf.items) catch {
                _ = all_map.remove(buf.items);
                return null;
            };
            gop.value_ptr.* = 0;
        }
        gop.value_ptr.* += 1;
        buf.clearRetainingCapacity();
        if (!self.appendColKey(&buf, rct, keys[0][1], ri, self.gpa)) return null;
        const gp2 = prim_map.getOrPut(buf.items) catch return null;
        if (!gp2.found_existing) {
            gp2.key_ptr.* = self.gpa.dupe(u8, buf.items) catch {
                _ = prim_map.remove(buf.items);
                return null;
            };
            gp2.value_ptr.* = 0;
        }
        gp2.value_ptr.* += 1;
        if (all_map.count() > 1_000_000) return null;
    }
    var total: f64 = 0;
    var prim: f64 = 0;
    ri = 0;
    while (ri < ln) : (ri += 1) {
        if (lct.isDeleted(ri)) continue;
        var ok = true;
        for (keys) |k| {
            if (lct.isNull(k[0], ri)) {
                ok = false;
                break;
            }
        }
        if (!ok) continue;
        buf.clearRetainingCapacity();
        for (keys) |k| {
            if (!self.appendColKey(&buf, lct, k[0], ri, self.gpa)) return null;
        }
        if (all_map.get(buf.items)) |c| total += @floatFromInt(c);
        buf.clearRetainingCapacity();
        if (!self.appendColKey(&buf, lct, keys[0][0], ri, self.gpa)) return null;
        if (prim_map.get(buf.items)) |c| prim += @floatFromInt(c);
    }
    if (prim <= 0) return null;
    return total / prim;
}
pub fn extraRowOk(
    self: *Engine,
    alloc: std.mem.Allocator,
    p: Engine.ExtraPlan,
    lrow: []Value,
    rrow: []Value,
    combined: []Value,
) EngineError!bool {
    var qi: usize = 0;
    while (qi < p.nlf) : (qi += 1) {
        if (!engine_mod.evalPredRow(p.lf[qi], lrow)) return false;
    }
    qi = 0;
    while (qi < p.nrf) : (qi += 1) {
        if (!engine_mod.evalPredRow(p.rf[qi], rrow)) return false;
    }
    qi = 0;
    while (qi < p.nx) : (qi += 1) {
        const a = lrow[p.xl[qi]];
        const b2 = rrow[p.xr[qi]];
        if (a == .null or b2 == .null) return false;
        if (!Value.eql(a, b2)) return false;
    }
    if (p.npc > 0) {
        if (p.nl + rrow.len > combined.len or lrow.len > p.nl) return error.UnsupportedJoin;
        @memcpy(combined[0..lrow.len], lrow);
        @memcpy(combined[p.nl .. p.nl + rrow.len], rrow);
        qi = 0;
        while (qi < p.npc) : (qi += 1) {
            const v = try self.eval(alloc, p.pc[qi], combined, &[_]Column{}, null);
            if (!engine_mod.truthy(v)) return false;
        }
    }
    return true;
}
pub fn firstColIn(self: *Engine, side: engine_mod.ExprSide, e: *sql.Expr) ?usize {
    switch (e.*) {
        .column, .column_idx => return side.colAt(e),
        .binary => |b| return self.firstColIn(side, b.lhs) orelse self.firstColIn(side, b.rhs),
        .negate => |x| return self.firstColIn(side, x),
        .not => |x| return self.firstColIn(side, x),
        .cast => |c| return self.firstColIn(side, c.operand),
        .is_null => |x| return self.firstColIn(side, x.operand),
        .like => |x| return self.firstColIn(side, x.operand),
        .between => |x| return self.firstColIn(side, x.operand) orelse self.firstColIn(side, x.low),
        .in_list => |x| return self.firstColIn(side, x.operand),
        .call => |c| {
            for (c.args) |a| {
                if (self.firstColIn(side, a)) |v| return v;
            }
            return null;
        },
        .case_expr => |c| {
            for (c.whens) |w| {
                if (self.firstColIn(side, w.cond)) |v| return v;
                if (self.firstColIn(side, w.then)) |v| return v;
            }
            if (c.else_expr) |x| return self.firstColIn(side, x);
            return null;
        },
        else => return null,
    }
}
pub fn colPairSameSel(self: *Engine, t: *Table, ca: usize, cb: usize) ?f64 {
    const ct = self.findColumnar(t.name) orelse return null;
    const n = ct.nrows;
    if (n == 0 or n > 2_000_000) return null;
    if (ca >= ct.data.len or cb >= ct.data.len) return null;
    var matched: usize = 0;
    var total: usize = 0;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (ct.isDeleted(i) or ct.isNull(ca, i) or ct.isNull(cb, i)) continue;
        const eq = switch (ct.data[ca]) {
            .ints, .ints8, .ints16, .ints32 => switch (ct.data[cb]) {
                .ints, .ints8, .ints16, .ints32 => ct.data[ca].intAt(i) == ct.data[cb].intAt(i),
                .floats => |w| @as(f64, @floatFromInt(ct.data[ca].intAt(i))) == w[i],
                else => false,
            },
            .floats => |v| switch (ct.data[cb]) {
                .floats => |w| v[i] == w[i],
                .ints => |w| v[i] == @as(f64, @floatFromInt(w[i])),
                else => false,
            },
            .strs => |sd| switch (ct.data[cb]) {
                .strs => |sd2| std.mem.eql(u8, sd.at(i), sd2.at(i)),
                else => false,
            },
        };
        total += 1;
        if (eq) matched += 1;
    }
    if (total == 0) return null;
    return @as(f64, @floatFromInt(matched)) / @as(f64, @floatFromInt(total));
}
pub fn colEqLitSel(self: *Engine, t: *Table, ci: usize, lit: *sql.Expr) ?f64 {
    const ct = self.findColumnar(t.name) orelse return null;
    const n = ct.nrows;
    if (n == 0 or n > 2_000_000) return null;
    if (ci >= ct.data.len) return null;
    var matched: usize = 0;
    var total: usize = 0;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (ct.isDeleted(i) or ct.isNull(ci, i)) continue;
        const eq = switch (lit.*) {
            .int => |x| switch (ct.data[ci]) {
                .ints => |v| v[i] == x,
                .floats => |v| v[i] == @as(f64, @floatFromInt(x)),
                else => false,
            },
            .float => |x| switch (ct.data[ci]) {
                .ints => |v| @as(f64, @floatFromInt(v[i])) == x,
                .floats => |v| v[i] == x,
                else => false,
            },
            .string => |x| switch (ct.data[ci]) {
                .strs => |sd| std.mem.eql(u8, sd.at(i), x),
                else => false,
            },
            else => return null,
        };
        total += 1;
        if (eq) matched += 1;
    }
    if (total == 0) return null;
    return @as(f64, @floatFromInt(matched)) / @as(f64, @floatFromInt(total));
}
pub fn extraConjunctSel(
    self: *Engine,
    t: *Table,
    name: []const u8,
    alias: ?[]const u8,
    quals: ?[]const engine_mod.ChainQual,
    e: *sql.Expr,
) f64 {
    if (e.* == .binary and e.binary.op == .eq) {
        const side = engine_mod.ExprSide{ .t = t, .name = name, .alias = alias, .quals = quals };
        const a = side.colAt(e.binary.lhs);
        const b = side.colAt(e.binary.rhs);
        if (a != null and b != null) {
            if (self.colPairSameSel(t, a.?, b.?)) |sel| return std.math.clamp(sel, 1e-9, 1.0);
            _ = self.ensureColStatQuick(t, a.?);
            _ = self.ensureColStatQuick(t, b.?);
            var na: usize = 0;
            var nb: usize = 0;
            if (a.? < t.stats.len) na = t.stats[a.?].ndv;
            if (b.? < t.stats.len) nb = t.stats[b.?].ndv;
            const m = @max(na, nb);
            if (m > 0) return 1.0 / @as(f64, @floatFromInt(m));
        }
        if (a != null and Engine.isLiteral(e.binary.rhs)) {
            if (self.colEqLitSel(t, a.?, e.binary.rhs)) |sel| {
                return std.math.clamp(sel, 1e-9, 1.0);
            }
        } else if (b != null and Engine.isLiteral(e.binary.lhs)) {
            if (self.colEqLitSel(t, b.?, e.binary.lhs)) |sel| {
                return std.math.clamp(sel, 1e-9, 1.0);
            }
        }
    }
    return self.whereSelectivityAlias(name, e, alias);
}
pub fn compareDefaultSel(self: *Engine, e: *sql.Expr) f64 {
    _ = self;
    return switch (e.*) {
        .binary => |b| switch (b.op) {
            .neq => 0.9,
            .lt, .le, .gt, .ge => 1.0 / 3.0,
            else => 0.5,
        },
        .like => 0.1,
        .between => 1.0 / 3.0,
        .is_null => 0.05,
        .in_list => 0.1,
        else => 0.5,
    };
}
pub fn extraEstimate(
    self: *Engine,
    alloc: std.mem.Allocator,
    j: sql.Join,
    lt: *Table,
    lname: []const u8,
    lalias: ?[]const u8,
    lquals: ?[]const engine_mod.ChainQual,
    rt: *Table,
    rname: []const u8,
    ralias: ?[]const u8,
) f64 {
    if (j.extra_eqs.len == 0) return 1.0;
    const lside = engine_mod.ExprSide{ .t = lt, .name = lname, .alias = lalias, .quals = lquals };
    const rside = engine_mod.ExprSide{ .t = rt, .name = rname, .alias = ralias };
    var sel: f64 = 1.0;
    var pair_keys: [8][2]usize = undefined;
    var np: usize = 0;
    for (j.extra_eqs) |e| {
        if (e.* != .binary or e.binary.op != .eq) {
            if (engine_mod.rebindExprSide(alloc, e, lside) != null) {
                sel *= self.extraConjunctSel(lt, lname, lalias, lquals, e);
                continue;
            }
            if (engine_mod.rebindExprSide(alloc, e, rside) != null) {
                sel *= self.extraConjunctSel(rt, rname, ralias, null, e);
                continue;
            }
            if (engine_mod.rebindCombined(alloc, e, lside, rside, lt.cols.len) != null) {
                sel *= self.compareDefaultSel(e);
                continue;
            }
            sel *= 1e-9;
            continue;
        }
        if (engine_mod.rebindExprSide(alloc, e, lside) != null) {
            sel *= self.extraConjunctSel(lt, lname, lalias, lquals, e);
            continue;
        }
        if (engine_mod.rebindExprSide(alloc, e, rside) != null) {
            sel *= self.extraConjunctSel(rt, rname, ralias, null, e);
            continue;
        }
        const ll = lside.colAt(e.binary.lhs);
        const rr = rside.colAt(e.binary.rhs);
        const rl = lside.colAt(e.binary.rhs);
        const lr = rside.colAt(e.binary.lhs);
        var pair: ?[2]usize = null;
        if (ll != null and rr != null) {
            pair = .{ ll.?, rr.? };
        } else if (rl != null and lr != null) {
            pair = .{ rl.?, lr.? };
        }
        if (pair) |pk| {
            if (np >= pair_keys.len) return 0.0;
            pair_keys[np] = pk;
            np += 1;
            continue;
        }
        var el_expr: ?*sql.Expr = null;
        var er_expr: ?*sql.Expr = null;
        if (engine_mod.rebindExprSide(alloc, e.binary.lhs, lside) != null) {
            if (engine_mod.rebindExprSide(alloc, e.binary.rhs, rside) != null) {
                el_expr = e.binary.lhs;
                er_expr = e.binary.rhs;
            }
        } else if (engine_mod.rebindExprSide(alloc, e.binary.rhs, lside) != null) {
            if (engine_mod.rebindExprSide(alloc, e.binary.lhs, rside) != null) {
                el_expr = e.binary.rhs;
                er_expr = e.binary.lhs;
            }
        }
        if (el_expr != null and er_expr != null) {
            const cl = self.firstColIn(lside, el_expr.?);
            const cr = self.firstColIn(rside, er_expr.?);
            if (cl != null and cr != null) {
                _ = self.ensureColStatQuick(lt, cl.?);
                _ = self.ensureColStatQuick(rt, cr.?);
                var na: usize = 0;
                var nb: usize = 0;
                if (cl.? < lt.stats.len) na = lt.stats[cl.?].ndv;
                if (cr.? < rt.stats.len) nb = rt.stats[cr.?].ndv;
                const m = @max(na, nb);
                sel *= if (m > 0) 1.0 / @as(f64, @floatFromInt(m)) else 0.1;
            } else {
                sel *= 0.1;
            }
        } else {
            sel *= 1e-9;
        }
    }
    if (np > 0) {
        var all: [9][2]usize = undefined;
        var have_primary = false;
        if (j.on.* == .binary) {
            const pl = lside.colAt(j.on.binary.lhs);
            const pr = rside.colAt(j.on.binary.rhs);
            const ql = lside.colAt(j.on.binary.rhs);
            const qr = rside.colAt(j.on.binary.lhs);
            if (pl != null and pr != null) {
                all[0] = .{ pl.?, pr.? };
                have_primary = true;
            } else if (ql != null and qr != null) {
                all[0] = .{ ql.?, qr.? };
                have_primary = true;
            }
        }
        if (have_primary) {
            for (pair_keys[0..np], 0..) |pk, i| all[i + 1] = pk;
            if (self.exactExtraRatio(lt, rt, all[0 .. np + 1])) |ratio| {
                sel *= ratio;
            } else {
                for (pair_keys[0..np]) |pk| {
                    _ = self.ensureColStatQuick(lt, pk[0]);
                    _ = self.ensureColStatQuick(rt, pk[1]);
                    var na: usize = 0;
                    var nb: usize = 0;
                    if (pk[0] < lt.stats.len) na = lt.stats[pk[0]].ndv;
                    if (pk[1] < rt.stats.len) nb = rt.stats[pk[1]].ndv;
                    const m = @max(na, nb);
                    if (m > 0) sel *= 1.0 / @as(f64, @floatFromInt(m));
                }
            }
        }
    }
    return sel;
}
pub fn flattenAnd(alloc: std.mem.Allocator, e: *sql.Expr, out: *std.ArrayList(*sql.Expr)) EngineError!void {
    if (e.* == .binary and e.binary.op == .and_op) {
        try flattenAnd(alloc, e.binary.lhs, out);
        try flattenAnd(alloc, e.binary.rhs, out);
        return;
    }
    try out.append(alloc, e);
}
pub fn foldWhereEq(
    self: *Engine,
    w: *sql.Expr,
    lname: []const u8,
    lalias: ?[]const u8,
    j: *sql.Join,
    extra: *std.ArrayList(*sql.Expr),
) bool {
    if (w.* != .binary or w.binary.op != .eq) return false;
    const lt = self.find(lname) orelse return false;
    const rt = self.find(j.table) orelse return false;
    const a1 = engine_mod.colOfSide(lt, lname, lalias, w.binary.lhs);
    const b1 = engine_mod.colOfSide(rt, j.table, j.alias, w.binary.lhs);
    const a2 = engine_mod.colOfSide(lt, lname, lalias, w.binary.rhs);
    const b2 = engine_mod.colOfSide(rt, j.table, j.alias, w.binary.rhs);
    if ((a1 != null and b2 != null) or (a2 != null and b1 != null)) {
        extra.append(self.gpa, w) catch return false;
        return true;
    }
    return false;
}
pub fn normalizeMultiKeyJoins(self: *Engine, alloc: std.mem.Allocator, sel: *sql.Select) EngineError!*sql.Select {
    var changed = false;
    var extra_where = std.ArrayList(*sql.Expr).empty;
    defer extra_where.deinit(alloc);
    const lname = switch (sel.from.?) {
        .table => |nm| nm,
        else => return sel,
    };
    const new_more = try alloc.alloc(sql.Join, sel.more_joins.len);
    var more_extra = try alloc.alloc(std.ArrayList(*sql.Expr), sel.more_joins.len);
    for (more_extra) |*l| l.* = .empty;
    defer for (more_extra) |*l| l.deinit(alloc);
    var first_extra = std.ArrayList(*sql.Expr).empty;
    defer first_extra.deinit(alloc);
    // ON conjuncts containing a subquery cannot be evaluated over the joined
    // row buffer. For inner joins they are equivalent to WHERE predicates, so
    // defer them to the outer filter instead of failing with UnsupportedJoin.
    var deferred = std.ArrayList(*sql.Expr).empty;
    defer deferred.deinit(alloc);
    for (sel.more_joins, 0..) |jj, i| {
        var j = jj;
        if (j.on.* == .binary and j.on.binary.op == .and_op) {
            var eqs = std.ArrayList(*sql.Expr).empty;
            defer eqs.deinit(alloc);
            var others = std.ArrayList(*sql.Expr).empty;
            defer others.deinit(alloc);
            try splitOnConjuncts(alloc, j.on, &eqs, &others);
            if (eqs.items.len >= 1) {
                j.on = eqs.items[0];
                for (eqs.items[1..]) |e| {
                    if (engine_mod.exprHasSubquery(e)) try deferred.append(alloc, e) else try more_extra[i].append(alloc, e);
                }
                for (others.items) |o| {
                    if (engine_mod.exprHasSubquery(o)) try deferred.append(alloc, o) else try more_extra[i].append(alloc, o);
                }
                changed = true;
            }
        }
        new_more[i] = j;
    }
    var first = sel.join.?;
    if (first.on.* == .binary and first.on.binary.op == .and_op) {
        var eqs = std.ArrayList(*sql.Expr).empty;
        defer eqs.deinit(alloc);
        var others = std.ArrayList(*sql.Expr).empty;
        defer others.deinit(alloc);
        try splitOnConjuncts(alloc, first.on, &eqs, &others);
        if (eqs.items.len >= 1) {
            first.on = eqs.items[0];
            for (eqs.items[1..]) |e| {
                if (engine_mod.exprHasSubquery(e)) try deferred.append(alloc, e) else try first_extra.append(alloc, e);
            }
            for (others.items) |o| {
                if (engine_mod.exprHasSubquery(o)) try deferred.append(alloc, o) else try first_extra.append(alloc, o);
            }
            changed = true;
        }
    }
    // The parser stores every ON conjunct after the first in extra_eqs. Move
    // subquery-bearing ones out to WHERE as well (inner joins only; LEFT/RIGHT
    // JOIN rely on ON to decide whether a NULL-extended row is emitted).
    for (new_more) |*j| {
        if (j.extra_eqs.len == 0 or j.left or j.right) continue;
        var kept = std.ArrayList(*sql.Expr).empty;
        for (j.extra_eqs) |e| {
            if (engine_mod.exprHasSubquery(e)) {
                try deferred.append(alloc, e);
                changed = true;
            } else try kept.append(alloc, e);
        }
        if (kept.items.len != j.extra_eqs.len) j.extra_eqs = try alloc.dupe(*sql.Expr, kept.items);
        kept.deinit(alloc);
    }
    if (first.extra_eqs.len > 0 and !first.left and !first.right) {
        var kept = std.ArrayList(*sql.Expr).empty;
        for (first.extra_eqs) |e| {
            if (engine_mod.exprHasSubquery(e)) {
                try deferred.append(alloc, e);
                changed = true;
            } else try kept.append(alloc, e);
        }
        if (kept.items.len != first.extra_eqs.len) first.extra_eqs = try alloc.dupe(*sql.Expr, kept.items);
        kept.deinit(alloc);
    }
    if (sel.where) |w| {
        var parts = std.ArrayList(*sql.Expr).empty;
        defer parts.deinit(alloc);
        try flattenAnd(alloc, w, &parts);
        var kept = std.ArrayList(*sql.Expr).empty;
        defer kept.deinit(alloc);
        for (parts.items) |part| {
            var folded = false;
            if (self.foldWhereEq(part, lname, sel.alias, &first, &first_extra)) {
                folded = true;
            } else {
                var mi: usize = 0;
                while (mi < new_more.len) : (mi += 1) {
                    if (self.foldWhereEq(part, lname, sel.alias, &new_more[mi], &more_extra[mi])) {
                        folded = true;
                        break;
                    }
                }
            }
            if (folded) {
                changed = true;
            } else {
                try kept.append(alloc, part);
            }
        }
        if (changed) {
            extra_where.deinit(alloc);
            extra_where = std.ArrayList(*sql.Expr).empty;
            for (kept.items) |k| try extra_where.append(alloc, k);
        }
    }
    if (!changed and deferred.items.len == 0) return sel;
    for (new_more, 0..) |*j, i| {
        if (more_extra[i].items.len > 0) j.extra_eqs = try alloc.dupe(*sql.Expr, more_extra[i].items);
    }
    if (first_extra.items.len > 0) first.extra_eqs = try alloc.dupe(*sql.Expr, first_extra.items);
    const n = try alloc.create(sql.Select);
    n.* = sel.*;
    n.more_joins = new_more;
    n.join = first;
    var where: ?*sql.Expr = null;
    for (extra_where.items) |w| where = try engine_mod.andAll(alloc, &.{ where orelse w, w });
    for (deferred.items) |w| where = try engine_mod.andAll(alloc, &.{ where orelse w, w });
    n.where = where;
    return n;
}
pub fn expandUsingStar(self: *Engine, alloc: std.mem.Allocator, sel: *sql.Select) EngineError!void {
    const j = sel.join orelse return;
    if (j.using_cols.len == 0) return;
    var has_star = false;
    for (sel.items) |it| if (it.expr.* == .star) {
        has_star = true;
    };
    if (!has_star) return;
    const lname = switch (sel.from orelse return) {
        .table => |n| n,
        else => return,
    };
    const lt = self.find(lname) orelse return;
    const rt = self.find(j.table) orelse return;
    const lq = sel.alias orelse lname;
    const rq = j.alias orelse j.table;
    var items = std.ArrayList(sql.SelectItem).empty;
    for (lt.cols) |c| {
        const e = try alloc.create(sql.Expr);
        e.* = .{ .column = try std.fmt.allocPrint(alloc, "{s}.{s}", .{ lq, c.name }) };
        try items.append(alloc, .{ .expr = e, .alias = null });
    }
    for (rt.cols) |c| {
        var skip = false;
        for (j.using_cols) |u| if (std.ascii.eqlIgnoreCase(u, c.name)) {
            skip = true;
        };
        if (skip) continue;
        const e = try alloc.create(sql.Expr);
        e.* = .{ .column = try std.fmt.allocPrint(alloc, "{s}.{s}", .{ rq, c.name }) };
        try items.append(alloc, .{ .expr = e, .alias = null });
    }
    for (sel.items) |it| {
        if (it.expr.* == .star) continue;
        try items.append(alloc, it);
    }
    sel.items = try items.toOwnedSlice(alloc);
}
pub fn execJoin(self: *Engine, alloc: std.mem.Allocator, sel: *sql.Select, j: sql.Join) EngineError!Result {
    if (j.cross) return self.execCrossJoin(alloc, sel, j);
    const lname = switch (sel.from.?) {
        .table => |n| n,
        else => return error.UnsupportedJoin,
    };
    var names = [_][]const u8{ lname, j.table };
    const filters = try self.buildJoinFilters(alloc, sel, &names);
    if (j.left or j.right) return self.execJoinImpl(alloc, sel, j, true, null, null, null);
    return self.execJoinImpl(alloc, sel, j, true, filters[0], filters[1], null);
}
pub fn execCrossJoin(self: *Engine, alloc: std.mem.Allocator, sel: *sql.Select, j: sql.Join) EngineError!Result {
    const lname = switch (sel.from.?) {
        .table => |n| n,
        else => return error.UnsupportedJoin,
    };
    const lt = self.find(lname) orelse return error.TableNotFound;
    const rt = self.find(j.table) orelse return error.TableNotFound;
    self.ensureRowsMaterialized(lname);
    self.ensureRowsMaterialized(j.table);
    var out_rows = std.ArrayList([]Value).empty;
    for (lt.rows.items, 0..) |_, lri| {
        if (isRowDeleted(lt, lri) or !self.visibleRow(lt, lri)) continue;
        for (rt.rows.items, 0..) |_, rri| {
            if (isRowDeleted(rt, rri) or !self.visibleRow(rt, rri)) continue;
            try out_rows.append(self.gpa, try engine_mod.joinRow(self.gpa, lt, lri, rt, rri));
        }
    }
    const name = try std.fmt.allocPrint(self.gpa, "__join_{d}", .{engine_mod.tls_join_seq});
    engine_mod.tls_join_seq += 1;
    const defs = try self.gpa.alloc(sql.ColumnDef, lt.cols.len + rt.cols.len);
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
    self.buildColumnar(name) catch {};
    defer self.dropJoinTemp(name);
    var sel2 = sel.*;
    sel2.from = .{ .table = name };
    sel2.join = null;
    sel2.more_joins = &.{};
    sel2.alias = null;
    sel2.alias_cols = &.{};
    return self.execSelect(alloc, &sel2, true);
}
fn joinEqCrosses(
    lt: *Table,
    lname: []const u8,
    lalias: ?[]const u8,
    rt: *Table,
    rname: []const u8,
    ralias: ?[]const u8,
    e: *sql.Expr,
) bool {
    if (e.* != .binary or e.binary.op != .eq) return false;
    const lhs_l = engine_mod.colOfSide(lt, lname, lalias, e.binary.lhs);
    const lhs_r = engine_mod.colOfSide(rt, rname, ralias, e.binary.lhs);
    const rhs_l = engine_mod.colOfSide(lt, lname, lalias, e.binary.rhs);
    const rhs_r = engine_mod.colOfSide(rt, rname, ralias, e.binary.rhs);
    return (lhs_l != null and rhs_r != null and !(rhs_l != null and lhs_r != null)) or
        (rhs_l != null and lhs_r != null and !(lhs_l != null and rhs_r != null));
}
pub fn execJoinImpl(
    self: *Engine,
    alloc: std.mem.Allocator,
    sel: *sql.Select,
    j_in: sql.Join,
    finalize: bool,
    lfilt: ?*sql.Expr,
    rfilt: ?*sql.Expr,
    lquals: ?[]const engine_mod.ChainQual,
) EngineError!Result {
    var j = j_in;
    if (std.c.getenv("ZHDB_DBG_JOIN2") != null) std.debug.print("[join] enter table={s} on={any} left={}\n", .{ j.table, j.on.*, j.left });
    const lname = switch (sel.from.?) {
        .table => |n| self.resolveTableName(n),
        else => return error.UnsupportedJoin,
    };
    const lt = self.find(lname) orelse return error.TableNotFound;
    const rt = self.find(j.table) orelse return error.TableNotFound;
    self.ensureRowsMaterialized(lname);
    self.ensureRowsMaterialized(j.table);
    self.noteScan(lname);
    self.noteScan(j.table);
    if (j.on.* != .binary) return error.UnsupportedJoin;
    if (j.on.binary.op != .eq) return self.execRangeJoin(alloc, sel, j);
    // The parser keeps the first ON conjunct as j.on. If that conjunct is not
    // a cross-side equality (e.g. `a.x = 1 AND a.y = b.y`), promote a real join
    // key from extra_eqs and keep the old conjunct as an extra predicate.
    if (!joinEqCrosses(lt, lname, sel.alias, rt, j.table, j.alias, j.on) and j.extra_eqs.len > 0) {
        var chosen: ?usize = null;
        for (j.extra_eqs, 0..) |e, ei| {
            if (joinEqCrosses(lt, lname, sel.alias, rt, j.table, j.alias, e)) {
                chosen = ei;
                break;
            }
        }
        if (chosen) |ci| {
            const old_on = j.on;
            j.on = j.extra_eqs[ci];
            const ne = try alloc.alloc(*sql.Expr, j.extra_eqs.len);
            var k: usize = 0;
            for (j.extra_eqs, 0..) |e, ei| {
                if (ei == ci) continue;
                ne[k] = e;
                k += 1;
            }
            ne[k] = old_on;
            j.extra_eqs = ne[0 .. k + 1];
        }
    }
    // For a LEFT JOIN with an empty right side every left row is emitted with
    // NULLs regardless of the ON condition, so extra predicates can be dropped
    // once the join key has been resolved above.
    if (j.left and !j.right and rt.rows.items.len == 0) j.extra_eqs = &.{};
    if (finalize and !j.left and !j.right) {
        if (try self.joinAggregate(alloc, sel, j, lname, lt, rt)) |res| return res;
    }
    const lhs = j.on.binary.lhs;
    const rhs = j.on.binary.rhs;
    const lhs_l = engine_mod.colOfSide(lt, lname, sel.alias, lhs);
    const lhs_r = engine_mod.colOfSide(rt, j.table, j.alias, lhs);
    const rhs_l = engine_mod.colOfSide(lt, lname, sel.alias, rhs);
    const rhs_r = engine_mod.colOfSide(rt, j.table, j.alias, rhs);
    var lcol: usize = undefined;
    var rcol: usize = undefined;
    if (lhs_l != null and rhs_r != null and !(rhs_l != null and lhs_r != null)) {
        lcol = lhs_l.?;
        rcol = rhs_r.?;
    } else if (rhs_l != null and lhs_r != null and !(lhs_l != null and rhs_r != null)) {
        lcol = rhs_l.?;
        rcol = lhs_r.?;
    } else if (lhs_l != null and rhs_r != null) {
        lcol = lhs_l.?;
        rcol = rhs_r.?;
    } else if (rhs_l != null and lhs_r != null) {
        lcol = rhs_l.?;
        rcol = lhs_r.?;
    } else {
        return error.UnknownColumn;
    }
    const join_ndv = self.joinNdvAlias(j, lname, sel.where, null, sel.alias, j.alias);
    const self_join = std.ascii.eqlIgnoreCase(lname, j.table);
    var cross_union: ?f64 = null;
    var cross_pairs: ?f64 = null;
    if (self_join and sel.where != null and Engine.crossAliasOr(sel.where.?, sel.alias, j.alias, lname)) {
        var lk: ?usize = null;
        if (j.on.* == .binary) lk = engine_mod.keyCol(lt, j.on.binary.lhs) orelse engine_mod.keyCol(lt, j.on.binary.rhs);
        if (lk) |kc| cross_pairs = self.selfJoinUnionPairs(lt, sel.where.?, kc);
        if (cross_pairs == null) cross_union = self.orUnionOnTable(lt, sel.where.?);
    }
    const lsel = if (cross_union != null or cross_pairs != null) 1.0 else self.whereSelectivityAlias(lname, sel.where, sel.alias);
    const rsel = if (cross_union != null or cross_pairs != null) 1.0 else self.whereSelectivityAlias(j.table, sel.where, j.alias);
    if (std.c.getenv("ZHDB_EXPLAIN") != null and sel.where != null) {
        const lrows: f64 = @floatFromInt(lt.rows.items.len);
        const rrows: f64 = @floatFromInt(rt.rows.items.len);
        const jsel: f64 = if (join_ndv > 0) 1.0 / join_ndv else 0.1;
        const extra_sel = self.extraEstimate(alloc, j, lt, lname, sel.alias, null, rt, j.table, j.alias);
        const est_rows = if (cross_pairs) |cp| cp else lrows * lsel * rrows * rsel * jsel * (cross_union orelse 1.0) * extra_sel;
        std.debug.print("[plan] join est_rows={d:.0} ndv={d:.1} cross_union={?d:.4} cross_pairs={?d:.0} (filters applied in the final SELECT)\n", .{
            est_rows,
            join_ndv,
            cross_union,
            cross_pairs,
        });
    }
    const ndv_l: usize = if (lt.stats.len > lcol) lt.stats[lcol].ndv else 0;
    const ndv_r: usize = if (rt.stats.len > rcol) rt.stats[rcol].ndv else 0;
    const cost_l: usize = if (ndv_l > 0) ndv_l else lt.rows.items.len;
    const cost_r: usize = if (ndv_r > 0) ndv_r else rt.rows.items.len;
    var build_left = if (j.left) false else if (j.right) true else cost_l < cost_r;
    if (!j.left and !j.right and std.mem.startsWith(u8, lt.name, "__srf_")) build_left = false;
    if (std.c.getenv("ZHDB_EXPLAIN") != null) {
        std.debug.print("[plan] join build={s} rows_l={d} rows_r={d} ndv_l={d} ndv_r={d} cost_l={d} cost_r={d}\n", .{
            if (build_left) "left" else "right",
            lt.rows.items.len,
            rt.rows.items.len,
            ndv_l,
            ndv_r,
            cost_l,
            cost_r,
        });
    }
    if (std.c.getenv("ZHDB_EXPLAIN") != null) {
        std.debug.print("[plan] join key l={s}(ndv={d}) r={s}(ndv={d}) -> build={s}\n", .{
            lt.cols[lcol].name,
            ndv_l,
            rt.cols[rcol].name,
            ndv_r,
            if (build_left) "left" else "right",
        });
    }
    var xl: [8]usize = @splat(0);
    var xr: [8]usize = @splat(0);
    var nx: usize = 0;
    var lf: [8]*sql.Expr = undefined;
    var nlf: usize = 0;
    var rf: [8]*sql.Expr = undefined;
    var nrf: usize = 0;
    var pc: [8]*sql.Expr = undefined;
    var npc: usize = 0;
    const lside = engine_mod.ExprSide{ .t = lt, .name = lname, .alias = sel.alias, .quals = lquals };
    const rside = engine_mod.ExprSide{ .t = rt, .name = j.table, .alias = j.alias };
    for (j.extra_eqs) |e| {
        if (engine_mod.rebindExprSide(alloc, e, lside)) |bx| {
            if (nlf >= lf.len) return error.UnsupportedJoin;
            lf[nlf] = bx;
            nlf += 1;
            continue;
        }
        if (engine_mod.rebindExprSide(alloc, e, rside)) |bx| {
            if (nrf >= rf.len) return error.UnsupportedJoin;
            rf[nrf] = bx;
            nrf += 1;
            continue;
        }
        if (e.* == .binary and e.binary.op == .eq) {
            const el = lside.colAt(e.binary.lhs);
            const er = rside.colAt(e.binary.lhs);
            const fl = lside.colAt(e.binary.rhs);
            const fr = rside.colAt(e.binary.rhs);
            var li: ?usize = null;
            var ri: ?usize = null;
            if (el != null and fr != null) {
                li = el;
                ri = fr;
            } else if (fl != null and er != null) {
                li = fl;
                ri = er;
            }
            if (li != null and ri != null) {
                if (nx >= xl.len) return error.UnsupportedJoin;
                xl[nx] = li.?;
                xr[nx] = ri.?;
                nx += 1;
                continue;
            }
        }
        if (engine_mod.rebindCombined(alloc, e, lside, rside, lt.cols.len)) |ce| {
            if (npc >= pc.len) return error.UnsupportedJoin;
            pc[npc] = ce;
            npc += 1;
            continue;
        }
        if (std.c.getenv("ZHDB_LENIENT_EXTRAS") != null) continue;
        return error.UnsupportedJoin;
    }
    const extra_plan = Engine.ExtraPlan{
        .xl = &xl,
        .xr = &xr,
        .nx = nx,
        .lf = &lf,
        .nlf = nlf,
        .rf = &rf,
        .nrf = nrf,
        .pc = &pc,
        .npc = npc,
        .nl = lt.cols.len,
    };
    var combined: []Value = &.{};
    if (npc > 0) combined = try self.gpa.alloc(Value, lt.cols.len + rt.cols.len);
    defer if (combined.len > 0) self.gpa.free(combined);
    const build_t = if (build_left) lt else rt;
    const build_col = if (build_left) lcol else rcol;
    const probe_t = if (build_left) rt else lt;
    const probe_col = if (build_left) rcol else lcol;
    const is_full = j.left and j.right;
    var build_matched: []bool = &.{};
    if (is_full) {
        build_matched = try self.gpa.alloc(bool, build_t.rows.items.len);
        @memset(build_matched, false);
    }
    defer if (is_full) self.gpa.free(build_matched);
    const build_filter = if (build_left) lfilt else rfilt;
    const probe_filter = if (build_left) rfilt else lfilt;
    const parts: usize = 256;
    const part_mask: u64 = parts - 1;
    var bparts = try self.gpa.alloc(std.ArrayList(u32), parts);
    defer {
        for (bparts) |*l| l.deinit(self.gpa);
        self.gpa.free(bparts);
    }
    for (bparts) |*l| l.* = .empty;
    var pparts = try self.gpa.alloc(std.ArrayList(u32), parts);
    defer {
        for (pparts) |*l| l.deinit(self.gpa);
        self.gpa.free(pparts);
    }
    for (pparts) |*l| l.* = .empty;
    for (build_t.rows.items, 0..) |row, ri| {
        if (isRowDeleted(build_t, ri)) continue;
        if (!self.visibleRow(build_t, ri)) continue;
        if (engine_mod.tableIsNull(build_t, build_col, ri)) continue;
        if (build_filter) |f| {
            if (!engine_mod.truthy(try self.eval(alloc, f, row, build_t.cols, null))) continue;
        }
        try bparts[engine_mod.keyHash(row[build_col]) & part_mask].append(self.gpa, @intCast(ri));
    }
    var null_probe = std.ArrayList(u32).empty;
    defer null_probe.deinit(self.gpa);
    for (probe_t.rows.items, 0..) |row, ri| {
        if (isRowDeleted(probe_t, ri)) continue;
        if (!self.visibleRow(probe_t, ri)) continue;
        if (probe_filter) |f| {
            if (!engine_mod.truthy(try self.eval(alloc, f, row, probe_t.cols, null))) continue;
        }
        if (engine_mod.tableIsNull(probe_t, probe_col, ri)) {
            try null_probe.append(self.gpa, @intCast(ri));
            continue;
        }
        try pparts[engine_mod.keyHash(row[probe_col]) & part_mask].append(self.gpa, @intCast(ri));
    }
    var out_rows = std.ArrayList([]Value).empty;
    const preserve = std.mem.startsWith(u8, probe_t.name, "__srf_");
    var jc_ndv: f64 = join_ndv;
    if (j.on.* == .binary and j.on.binary.op == .eq) {
        const jl = engine_mod.colOfSide(lt, lname, sel.alias, j.on.binary.lhs) orelse engine_mod.colOfSide(lt, lname, sel.alias, j.on.binary.rhs);
        const jr = engine_mod.colOfSide(rt, j.table, j.alias, j.on.binary.lhs) orelse engine_mod.colOfSide(rt, j.table, j.alias, j.on.binary.rhs);
        if (jl != null and jr != null) {
            _ = self.ensureColStatQuick(lt, jl.?);
            _ = self.ensureColStatQuick(rt, jr.?);
            const ln: f64 = if (jl.? < lt.stats.len and lt.stats[jl.?].ndv > 0) @floatFromInt(lt.stats[jl.?].ndv) else @max(@as(f64, @floatFromInt(lt.rows.items.len)) / 100.0, 1.0);
            const rn: f64 = if (jr.? < rt.stats.len and rt.stats[jr.?].ndv > 0) @floatFromInt(rt.stats[jr.?].ndv) else @max(@as(f64, @floatFromInt(rt.rows.items.len)) / 100.0, 1.0);
            jc_ndv = @max(@min(ln, rn), 1.0);
        }
    }
    const jc_exec = self.joinChoice(lt, rt, lsel, rsel, jc_ndv);
    const nl_exec = jc_exec.use_nl and !j.left and !j.right and j.extra_eqs.len == 0 and !preserve;
    var nl_done = false;
    if (nl_exec) {
        nl_done = true;
        if (std.c.getenv("ZHDB_EXPLAIN") != null) {
            std.debug.print("[plan] join method=nested_loop nl={d:.2} hash={d:.2} out={d:.0}\n", .{ jc_exec.nl_total, jc_exec.hj_total, jc_exec.out });
        }
        for (lt.rows.items, 0..) |lrow, lri| {
            if (isRowDeleted(lt, lri) or !self.visibleRow(lt, lri)) continue;
            if (lfilt) |f| {
                if (!engine_mod.truthy(try self.eval(alloc, f, lrow, lt.cols, null))) continue;
            }
            if (engine_mod.tableIsNull(lt, lcol, lri)) continue;
            for (rt.rows.items, 0..) |rrow, rri| {
                if (isRowDeleted(rt, rri) or !self.visibleRow(rt, rri)) continue;
                if (rfilt) |f| {
                    if (!engine_mod.truthy(try self.eval(alloc, f, rrow, rt.cols, null))) continue;
                }
                if (engine_mod.tableIsNull(rt, rcol, rri)) continue;
                if (!Value.eql(lrow[lcol], rrow[rcol])) continue;
                if (!try self.extraRowOk(alloc, extra_plan, lrow, rrow, combined)) continue;
                try out_rows.append(self.gpa, try engine_mod.joinRow(self.gpa, lt, lri, rt, rri));
            }
        }
    } else if (std.c.getenv("ZHDB_EXPLAIN") != null) {
        std.debug.print("[plan] join method=hash nl={d:.2} hash={d:.2} out={d:.0}\n", .{ jc_exec.nl_total, jc_exec.hj_total, jc_exec.out });
    }
    var ord_pairs = std.ArrayList(struct { i: u32, row: []Value }).empty;
    defer ord_pairs.deinit(self.gpa);
    if (!nl_done) {
        if (j.left or j.right) {
            for (null_probe.items) |pi| {
                const lri_j: ?usize = if (build_left) null else @as(usize, pi);
                const rri_j: ?usize = if (build_left) @as(usize, pi) else null;
                try out_rows.append(self.gpa, try engine_mod.joinRow(self.gpa, lt, lri_j, rt, rri_j));
            }
        }
        var build_idx: ?*columnar.KeyIndex = null;
        if (std.c.getenv("ZHDB_NO_INDEX_JOIN") == null) {
            if (self.findColumnar(build_t.name)) |bct| {
                if (bct.keyidx.len > build_col) {
                    if (bct.keyidx[build_col]) |idx| {
                        const avg_posting: usize = if (idx.keys.len > 0) idx.rows.len / idx.keys.len else 0;
                        const est_matches = probe_t.rows.items.len * avg_posting;
                        const use = avg_posting <= 4 and est_matches <= build_t.rows.items.len * 2;
                        if (std.c.getenv("ZHDB_EXPLAIN") != null) {
                            std.debug.print("[plan] join index: avg_posting={d} est_matches={d} build_rows={d} -> {s}\n", .{
                                avg_posting,
                                est_matches,
                                build_t.rows.items.len,
                                if (use) "index-nl" else "hash",
                            });
                        }
                        if (use) build_idx = idx;
                    }
                }
            }
        }
        if (build_idx) |idx| {
            for (probe_t.rows.items, 0..) |prow, pri| {
                if (isRowDeleted(probe_t, pri)) continue;
                if (!self.visibleRow(probe_t, pri)) continue;
                const kv = if (engine_mod.tableIsNull(probe_t, probe_col, pri)) Value.null else prow[probe_col];
                if (kv == .null) {
                    if (j.left or j.right) {
                        const lri_j: ?usize = if (build_left) null else pri;
                        const rri_j: ?usize = if (build_left) pri else null;
                        try out_rows.append(self.gpa, try engine_mod.joinRow(self.gpa, lt, lri_j, rt, rri_j));
                    }
                    continue;
                }
                var matched = false;
                if (kv == .int) {
                    var rids = std.ArrayList(u32).empty;
                    defer rids.deinit(self.gpa);
                    try idx.range(self.gpa, kv.int, kv.int, &rids);
                    for (rids.items) |bi| {
                        if (build_filter) |f| {
                            if (!engine_mod.truthy(try self.eval(alloc, f, build_t.rows.items[bi], build_t.cols, null))) continue;
                        }
                        const lrow = if (build_left) build_t.rows.items[bi] else prow;
                        const rrow = if (build_left) prow else build_t.rows.items[bi];
                        if (!try self.extraRowOk(alloc, extra_plan, lrow, rrow, combined)) continue;
                        matched = true;
                        const lri_j: usize = if (build_left) @as(usize, bi) else pri;
                        const rri_j: usize = if (build_left) pri else @as(usize, bi);
                        const row = try engine_mod.joinRow(self.gpa, lt, lri_j, rt, rri_j);
                        if (preserve) {
                            try ord_pairs.append(self.gpa, .{ .i = @intCast(pri), .row = row });
                        } else try out_rows.append(self.gpa, row);
                        if (is_full) build_matched[bi] = true;
                    }
                }
                if (!matched and (j.left or j.right)) {
                    const lri_j: ?usize = if (build_left) null else pri;
                    const rri_j: ?usize = if (build_left) pri else null;
                    try out_rows.append(self.gpa, try engine_mod.joinRow(self.gpa, lt, lri_j, rt, rri_j));
                }
            }
        } else {
            const Buckets = std.StringHashMap(std.ArrayList(u32));
            var map = Buckets.init(self.gpa);
            defer map.deinit();
            var p: usize = 0;
            while (p < parts) : (p += 1) {
                if (pparts[p].items.len == 0) continue;
                for (bparts[p].items) |bi| {
                    const row = build_t.rows.items[bi];
                    const k = try formatValue(alloc, row[build_col]);
                    const gop = try map.getOrPut(k);
                    if (!gop.found_existing) gop.value_ptr.* = .empty;
                    try gop.value_ptr.append(self.gpa, bi);
                }
                for (pparts[p].items) |pi| {
                    const prow = probe_t.rows.items[pi];
                    const k = try formatValue(alloc, prow[probe_col]);
                    var matched = false;
                    if (map.get(k)) |list| {
                        for (list.items) |bi| {
                            const lrow = if (build_left) build_t.rows.items[bi] else prow;
                            const rrow = if (build_left) prow else build_t.rows.items[bi];
                            if (!try self.extraRowOk(alloc, extra_plan, lrow, rrow, combined)) continue;
                            matched = true;
                            const lri_j: usize = if (build_left) @as(usize, bi) else pi;
                            const rri_j: usize = if (build_left) pi else @as(usize, bi);
                            const row = try engine_mod.joinRow(self.gpa, lt, lri_j, rt, rri_j);
                            if (preserve) {
                                try ord_pairs.append(self.gpa, .{ .i = pi, .row = row });
                            } else try out_rows.append(self.gpa, row);
                            if (is_full) build_matched[bi] = true;
                        }
                    }
                    if (!matched and (j.left or j.right)) {
                        const lri_j: ?usize = if (build_left) null else @as(usize, pi);
                        const rri_j: ?usize = if (build_left) @as(usize, pi) else null;
                        try out_rows.append(self.gpa, try engine_mod.joinRow(self.gpa, lt, lri_j, rt, rri_j));
                    }
                }
                var it = map.valueIterator();
                while (it.next()) |v| v.deinit(self.gpa);
                map.clearRetainingCapacity();
            }
        }
        if (is_full) {
            for (build_t.rows.items, 0..) |brow, bi| {
                if (build_matched[bi]) continue;
                if (isRowDeleted(build_t, bi)) continue;
                if (!self.visibleRow(build_t, bi)) continue;
                if (build_filter) |f| {
                    if (!engine_mod.truthy(try self.eval(alloc, f, brow, build_t.cols, null))) continue;
                }
                const lri_j: ?usize = if (build_left) @as(usize, bi) else null;
                const rri_j: ?usize = if (build_left) null else @as(usize, bi);
                try out_rows.append(self.gpa, try engine_mod.joinRow(self.gpa, lt, lri_j, rt, rri_j));
            }
        }
    }
    if (ord_pairs.items.len > 0) {
        std.mem.sort(@TypeOf(ord_pairs.items[0]), ord_pairs.items, {}, struct {
            fn less(_: void, a: @TypeOf(ord_pairs.items[0]), b: @TypeOf(ord_pairs.items[0])) bool {
                return a.i < b.i;
            }
        }.less);
        for (ord_pairs.items) |pp| try out_rows.append(self.gpa, pp.row);
    }
    const name = try std.fmt.allocPrint(self.gpa, "__join_{d}", .{engine_mod.tls_join_seq});
    engine_mod.tls_join_seq += 1;
    var rkeep = std.ArrayList(usize).empty;
    defer rkeep.deinit(self.gpa);
    const drop_using = j.using_cols.len > 0 and j.extra_eqs.len == 0;
    if (drop_using) {
        for (rt.cols, 0..) |rc, i| {
            var dup = false;
            for (j.using_cols) |u| if (std.ascii.eqlIgnoreCase(u, rc.name)) {
                dup = true;
            };
            if (!dup) rkeep.append(self.gpa, i) catch {};
        }
        var compact = std.ArrayList([]Value).empty;
        for (out_rows.items) |row| {
            const nr = try self.gpa.alloc(Value, lt.cols.len + rkeep.items.len);
            @memcpy(nr[0..lt.cols.len], row[0..lt.cols.len]);
            for (rkeep.items, 0..) |ri, k| nr[lt.cols.len + k] = row[lt.cols.len + ri];
            compact.append(self.gpa, nr) catch {};
            self.gpa.free(row);
        }
        out_rows.deinit(self.gpa);
        out_rows = compact;
    }
    const rn = if (drop_using) rkeep.items.len else rt.cols.len;
    const defs = try self.gpa.alloc(sql.ColumnDef, lt.cols.len + rn);
    defer self.gpa.free(defs);
    for (0..lt.cols.len) |i| defs[i] = .{ .name = lt.cols[i].name, .type_name = engine_mod.typeName(lt.cols[i].ty) };
    for (0..rn) |i| {
        const oi = if (drop_using) rkeep.items[i] else i;
        defs[lt.cols.len + i] = .{ .name = rt.cols[oi].name, .type_name = engine_mod.typeName(rt.cols[oi].ty) };
    }
    const tmp = try Table.create(self.gpa, name, defs);
    for (0..lt.cols.len) |i| {
        tmp.cols[i].source = if (std.mem.startsWith(u8, lname, "__join_")) lt.cols[i].source else (sel.alias orelse lname);
        tmp.cols[i].table_name = if (lt.cols[i].table_name.len > 0) lt.cols[i].table_name else lname;
    }
    for (0..rn) |i| {
        const oi = if (drop_using) rkeep.items[i] else i;
        tmp.cols[lt.cols.len + i].source = (j.alias orelse j.table);
        tmp.cols[lt.cols.len + i].table_name = if (rt.cols[oi].table_name.len > 0) rt.cols[oi].table_name else j.table;
    }
    tmp.rows = out_rows;
    engine_mod.syncNullsFromRows(self.gpa, tmp);
    self.computeTempStats(tmp);
    try self.tempTables().put(name, tmp);
    self.buildColumnar(name) catch {};
    if (!finalize) {
        engine_mod.tls_kept_join = name;
        return .{ .columns = &.{}, .rows = &.{}, .affected = tmp.rows.items.len };
    }
    defer self.dropJoinTemp(name);
    var sel2 = sel.*;
    sel2.from = .{ .table = name };
    sel2.join = null;
    sel2.more_joins = &.{};
    sel2.alias = null;
    sel2.alias_cols = &.{};
    if (j.extra_eqs.len > 0 and !j.left and !j.right) {
        var extra_where = sel.where;
        for (j.extra_eqs) |e| {
            if (e.* != .binary) continue;
            const el = engine_mod.colOfSide(lt, lname, sel.alias, e.binary.lhs);
            const er = engine_mod.colOfSide(rt, j.table, j.alias, e.binary.lhs);
            const fl = engine_mod.colOfSide(lt, lname, sel.alias, e.binary.rhs);
            const fr = engine_mod.colOfSide(rt, j.table, j.alias, e.binary.rhs);
            var li: ?usize = null;
            var ri: ?usize = null;
            if (el != null and fr != null) {
                li = el;
                ri = fr;
            } else if (fl != null and er != null) {
                li = fl;
                ri = er;
            }
            if (li == null or ri == null) continue;
            const clhs = try alloc.create(sql.Expr);
            clhs.* = .{ .column_idx = .{ .idx = @intCast(li.?), .name = "" } };
            const crhs = try alloc.create(sql.Expr);
            crhs.* = .{ .column_idx = .{ .idx = @intCast(lt.cols.len + ri.?), .name = "" } };
            const cmp = try alloc.create(sql.Expr);
            cmp.* = .{ .binary = .{ .op = .eq, .lhs = clhs, .rhs = crhs } };
            extra_where = try engine_mod.andAll(alloc, &.{ extra_where orelse cmp, cmp });
        }
        sel2.where = extra_where;
    }
    return self.execSelect(alloc, &sel2, true);
}
pub fn pushKeyCand(d: *engine_mod.KeyDist, sv: []const u8, iv: i64, c: f64) void {
    var pos: usize = 0;
    while (pos < d.n and d.vals[pos].c >= c) : (pos += 1) {}
    if (pos >= d.vals.len) return;
    var k: usize = @min(d.n, d.vals.len - 1);
    while (k > pos) : (k -= 1) {
        d.vals[k] = d.vals[k - 1];
        d.svals[k] = d.svals[k - 1];
    }
    d.vals[pos] = .{ .v = iv, .c = c };
    d.svals[pos] = sv;
    if (d.n < d.vals.len) d.n += 1;
}
pub fn floatKeyCounts(self: *Engine, name: []const u8, ct: *columnar.Table, ci: usize) ?*engine_mod.FloatCountEntry {
    var buf: [256]u8 = undefined;
    const key = std.fmt.bufPrint(&buf, "{s}\t{d}", .{ name, ci }) catch return null;
    if (self.float_counts.getPtr(key)) |e| return e;
    if (ci >= ct.data.len or ct.data[ci] != .floats) return null;
    const n = ct.nrows;
    if (n == 0) return null;
    var m = std.AutoHashMap(i64, u32).init(self.gpa);
    const v = ct.data[ci].floats;
    var ri: usize = 0;
    while (ri < n) : (ri += 1) {
        if (ct.isDeleted(ri) or ct.isNull(ci, ri)) continue;
        const x = v[ri];
        if (std.math.isNan(x)) continue;
        const gop = m.getOrPut(engine_mod.f64Key(x)) catch {
            m.deinit();
            return null;
        };
        if (!gop.found_existing) {
            if (m.count() > 2_000_000) {
                m.deinit();
                return null;
            }
            gop.value_ptr.* = 0;
        }
        gop.value_ptr.* += 1;
    }
    if (std.c.getenv("ZHDB_EXPLAIN") != null) std.debug.print("[stats] float-counts {s}.c{d} values={d} (cached)\n", .{ name, ci, m.count() });
    const owned = self.gpa.dupe(u8, key) catch {
        m.deinit();
        return null;
    };
    self.float_counts.put(owned, .{ .map = m }) catch {
        self.gpa.free(owned);
        m.deinit();
        return null;
    };
    return self.float_counts.getPtr(owned);
}
pub fn dropFloatCounts(self: *Engine, name: []const u8) void {
    var keys = std.ArrayList([]const u8).empty;
    defer keys.deinit(self.gpa);
    var it = self.float_counts.keyIterator();
    while (it.next()) |k| {
        const ks = k.*;
        if (ks.len > name.len and std.mem.startsWith(u8, ks, name) and ks[name.len] == '\t') keys.append(self.gpa, ks) catch {};
    }
    for (keys.items) |k| {
        if (self.float_counts.fetchRemove(k)) |kv| {
            var mm = kv.value.map;
            mm.deinit();
            self.gpa.free(kv.key);
        }
    }
}
pub fn exactKeyProduct(self: *Engine, members: []const engine_mod.KeyMember, where: ?*sql.Expr) ?f64 {
    if (members.len == 0 or members.len > 10) return null;
    const Kind = enum { str, num };
    var kind: ?Kind = null;
    var tbls: [10]*Table = undefined;
    var cols: [10]usize = undefined;
    var sels: [10]f64 = undefined;
    var scales: [10]f64 = undefined;
    var res_rows: [10]f64 = undefined;
    var rest_ndv: [10]f64 = undefined;
    var nmaps: [10]?std.AutoHashMap(i64, f64) = @splat(null);
    defer for (&nmaps) |*mp| {
        if (mp.*) |*m2| m2.deinit();
    };
    var sizes: [10]usize = undefined;
    var smallest: usize = 0;
    for (members, 0..) |m, i| {
        const t = self.find(m.t) orelse return null;
        if (m.c >= t.cols.len) return null;
        _ = self.ensureColStatQuick(t, m.c);
        if (m.c >= t.stats.len) return null;
        const st = t.stats[m.c];
        tbls[i] = t;
        cols[i] = m.c;
        sels[i] = self.whereSelectivity(m.t, where);
        if (st.dict.len > 0) {
            if (kind != null and kind.? != .str) return null;
            kind = .str;
            if (st.dict.len > 20000) return null;
            sizes[i] = st.dict.len;
            scales[i] = if (st.dict_sampled and st.dict_sample_rows > 0) @as(f64, @floatFromInt(t.rows.items.len)) / @as(f64, @floatFromInt(st.dict_sample_rows)) else 1.0;
            var kept: f64 = 0;
            for (st.dict) |e| kept += @as(f64, @floatFromInt(e.count)) * scales[i] * sels[i];
            const r: f64 = @as(f64, @floatFromInt(t.rows.items.len)) * sels[i];
            res_rows[i] = if (st.dict_sampled) @max(r - kept, 0.0) else 0.0;
            rest_ndv[i] = @max(@as(f64, @floatFromInt(st.ndv)) - @as(f64, @floatFromInt(st.dict.len)), 1.0);
        } else {
            const ct = self.findColumnar(m.t) orelse return null;
            if (kind != null and kind.? != .num) return null;
            kind = .num;
            var mp = std.AutoHashMap(i64, f64).init(self.gpa);
            var built = false;
            if (m.c < ct.enc.len and ct.enc[m.c] != null) {
                const e = ct.enc[m.c].?;
                if (e.counts.len == e.first.len and e.first.len > 0 and e.first.len <= 20000) {
                    for (e.first, 0..) |row, id| {
                        const val = engine_mod.numericKeyAt(ct, m.c, row) orelse {
                            mp.deinit();
                            return null;
                        };
                        mp.put(val, @as(f64, @floatFromInt(e.counts[id])) * sels[i]) catch {
                            mp.deinit();
                            return null;
                        };
                    }
                    built = true;
                }
            }
            if (!built and t.cols[m.c].ty == .float) {
                const cm = self.floatKeyCounts(m.t, ct, m.c) orelse {
                    mp.deinit();
                    return null;
                };
                var it = cm.map.iterator();
                while (it.next()) |e| {
                    mp.put(e.key_ptr.*, @as(f64, @floatFromInt(e.value_ptr.*)) * sels[i]) catch {
                        mp.deinit();
                        return null;
                    };
                }
                built = true;
            }
            if (!built) {
                mp.deinit();
                return null;
            }
            sizes[i] = mp.count();
            nmaps[i] = mp;
            res_rows[i] = 0.0;
            rest_ndv[i] = 1.0;
        }
        if (sizes[i] < sizes[smallest]) smallest = i;
    }
    if (kind == null) return null;
    if (kind.? == .num) {
        var smi: ?usize = null;
        for (0..members.len) |i| {
            if (nmaps[i] == null) return null;
            if (smi == null or nmaps[i].?.count() < nmaps[smi.?].?.count()) smi = i;
        }
        const si = smi.?;
        var total: f64 = 0;
        var it = nmaps[si].?.iterator();
        while (it.next()) |e| {
            var prod = e.value_ptr.*;
            for (0..members.len) |i| {
                if (i == si) continue;
                const cv = nmaps[i].?.get(e.key_ptr.*) orelse {
                    prod = 0;
                    break;
                };
                prod *= cv;
            }
            total += prod;
        }
        return total;
    }
    var maps: [10]std.StringHashMap(f64) = undefined;
    for (&maps) |*mp| mp.* = std.StringHashMap(f64).init(self.gpa);
    defer for (&maps) |*mp| mp.deinit();
    for (0..members.len) |i| {
        if (i == smallest) continue;
        const st = tbls[i].stats[cols[i]];
        maps[i].ensureTotalCapacity(@intCast(st.dict.len)) catch return null;
        for (st.dict) |e| {
            const c = @as(f64, @floatFromInt(e.count)) * scales[i] * sels[i];
            if (c > 0) maps[i].put(e.s, c) catch return null;
        }
    }
    const base_st = tbls[smallest].stats[cols[smallest]];
    var total: f64 = 0;
    for (base_st.dict) |e| {
        var prod = @as(f64, @floatFromInt(e.count)) * scales[smallest] * sels[smallest];
        if (prod == 0) continue;
        for (0..members.len) |i| {
            if (i == smallest) continue;
            const cv = maps[i].get(e.s) orelse blk: {
                if (res_rows[i] <= 0) {
                    prod = 0;
                    break;
                }
                break :blk res_rows[i] / rest_ndv[i];
            };
            prod *= cv;
        }
        total += prod;
    }
    if (members.len >= 2) {
        var min_ndv: f64 = rest_ndv[0];
        var prod_rows: f64 = 1.0;
        var prod_ndv: f64 = 1.0;
        var any = false;
        for (0..members.len) |i| {
            min_ndv = @min(min_ndv, rest_ndv[i]);
            prod_rows *= res_rows[i];
            prod_ndv *= rest_ndv[i];
            if (res_rows[i] > 0) any = true;
        }
        if (any and prod_ndv > 0) total += min_ndv * prod_rows / prod_ndv;
    }
    return total;
}
pub fn encValueCounts(self: *Engine, ct: *columnar.Table, ci: usize) ?std.AutoHashMap(i64, f64) {
    if (ci >= ct.enc.len or ct.enc[ci] == null) return null;
    const e = ct.enc[ci].?;
    if (e.counts.len != e.first.len or e.first.len == 0) return null;
    var m = std.AutoHashMap(i64, f64).init(self.gpa);
    for (e.first, 0..) |row, id| {
        const val = engine_mod.numericKeyAt(ct, ci, row) orelse {
            m.deinit();
            return null;
        };
        m.put(val, @floatFromInt(e.counts[id])) catch {
            m.deinit();
            return null;
        };
    }
    return m;
}
pub fn maskFanoutJoin(
    self: *Engine,
    center_name: []const u8,
    center_alias: ?[]const u8,
    lname: []const u8,
    lalias: ?[]const u8,
    pending: []sql.Join,
    mask: usize,
    m: usize,
    c_new: usize,
    bt: *Table,
    bc: usize,
) ?Engine.JoinedDist {
    if (std.c.getenv("ZHDB_NO_MASK_FANOUT") != null) return null;
    if (std.c.getenv("ZHDB_NO_SHAPE_FANOUT") != null) return null;
    const t = self.find(center_name) orelse return null;
    const ct = self.findColumnar(t.name) orelse return null;
    if (c_new >= ct.data.len) return null;
    const bct = self.findColumnar(bt.name) orelse return null;
    const bmp = self.exactCountsCached(bt.name, bct, bc) orelse return null;
    _ = self.ensureColStatQuick(bt, bc);
    if (bc >= bt.stats.len) return null;
    var tcols: [8]usize = @splat(0);
    var maps: [8]*engine_mod.FloatCountEntry = undefined;
    var nj: usize = 0;
    var kk: usize = 0;
    while (kk < m) : (kk += 1) {
        if (mask & (@as(usize, 1) << @intCast(kk)) == 0) continue;
        const j = pending[kk];
        if (j.on.* != .binary) return null;
        const tl = engine_mod.colOfSide(t, t.name, center_alias, j.on.binary.lhs);
        const tr = engine_mod.colOfSide(t, t.name, center_alias, j.on.binary.rhs);
        if ((tl != null) == (tr != null)) return null;
        const tside = tl orelse tr.?;
        const other_expr = if (tl != null) j.on.binary.rhs else j.on.binary.lhs;
        var found_other = false;
        var cand: [10]struct { name: []const u8, alias: ?[]const u8 } = undefined;
        var ncand: usize = 0;
        cand[ncand] = .{ .name = lname, .alias = lalias };
        ncand += 1;
        var kb: usize = 0;
        while (kb < m) : (kb += 1) {
            if (mask & (@as(usize, 1) << @intCast(kb)) == 0) continue;
            if (ncand < cand.len) {
                cand[ncand] = .{ .name = pending[kb].table, .alias = pending[kb].alias };
                ncand += 1;
            }
        }
        var ci2: usize = 0;
        while (ci2 < ncand) : (ci2 += 1) {
            const cnm = cand[ci2].name;
            const cal = cand[ci2].alias;
            if (std.ascii.eqlIgnoreCase(cnm, center_name) and ((cal == null and center_alias == null) or
                (cal != null and center_alias != null and std.ascii.eqlIgnoreCase(cal.?, center_alias.?)))) continue;
            const jt = self.find(cnm) orelse continue;
            const jside = engine_mod.colOfSide(jt, cnm, cal, other_expr) orelse continue;
            const jct = self.findColumnar(cnm) orelse continue;
            maps[nj] = self.exactCountsCached(cnm, jct, jside) orelse continue;
            found_other = true;
            break;
        }
        if (!found_other) return null;
        tcols[nj] = tside;
        nj += 1;
    }
    if (nj == 0) return null;
    const n = ct.nrows;
    if (n == 0) return null;
    var acc = std.AutoHashMap(i64, f64).init(self.gpa);
    defer acc.deinit();
    var pairs: f64 = 0;
    var step: usize = if (n <= 2_000_000) 1 else @max(1, n / 20000);
    if (step > 1 and step % 2 == 0) step += 1;
    const scale: f64 = if (step > 1) @floatFromInt(step) else 1.0;
    var ri: usize = 0;
    while (ri < n) : (ri += step) {
        if (ct.isDeleted(ri)) continue;
        var factor: f64 = 1;
        var zi: usize = 0;
        while (zi < nj) : (zi += 1) {
            if (ct.isNull(tcols[zi], ri)) {
                factor = 0;
                break;
            }
            const v = engine_mod.numericKeyAt(ct, tcols[zi], ri) orelse {
                factor = 0;
                break;
            };
            const c = maps[zi].map.get(v) orelse {
                factor = 0;
                break;
            };
            factor *= @floatFromInt(c);
        }
        if (factor <= 0) continue;
        if (ct.isNull(c_new, ri)) continue;
        const vn = engine_mod.numericKeyAt(ct, c_new, ri) orelse continue;
        const cr = bmp.map.get(vn) orelse continue;
        const prod = factor * scale * @as(f64, @floatFromInt(cr));
        pairs += prod;
        const gop = acc.getOrPut(vn) catch continue;
        if (!gop.found_existing) gop.value_ptr.* = 0;
        gop.value_ptr.* += prod;
    }
    if (pairs <= 0) return null;
    var out = engine_mod.KeyDist{};
    out.is_float = bt.cols[bc].ty == .float;
    out.scaled = true;
    out.min = bt.stats[bc].min;
    out.max = bt.stats[bc].max;
    out.rows = pairs;
    out.members[0] = .{ .t = t.name, .c = c_new };
    out.members[1] = .{ .t = bt.name, .c = bc };
    out.nm = 2;
    var it = acc.iterator();
    while (it.next()) |e| pushKeyCand(&out, "", e.key_ptr.*, e.value_ptr.*);
    var explicit_sum: f64 = 0;
    for (out.vals[0..out.n]) |e| explicit_sum += e.c;
    out.res_rows = @max(pairs - explicit_sum, 0.0);
    out.res_ndv = @max(@as(f64, @floatFromInt(bt.stats[bc].ndv)) - @as(f64, @floatFromInt(out.n)), 1.0);
    out.valid = true;
    return .{ .pairs = pairs, .kd = out };
}
pub fn fanResolveNode(nodes: []const Engine.FNode, e: *sql.Expr) ?struct { idx: usize, col: usize } {
    var found: ?usize = null;
    var col: usize = 0;
    for (nodes, 0..) |nd, i| {
        if (engine_mod.colOfSide(nd.t, nd.name, nd.alias, e)) |c| {
            if (found != null) return null;
            found = i;
            col = c;
        }
    }
    if (found) |i| return .{ .idx = i, .col = col };
    return null;
}
pub fn hubFanoutJoin(
    self: *Engine,
    center_name: []const u8,
    center_alias: ?[]const u8,
    lname: []const u8,
    lalias: ?[]const u8,
    pending: []sql.Join,
    mask: usize,
    m: usize,
    c_new: usize,
    bt: *Table,
    bc: usize,
) ?Engine.JoinedDist {
    if (std.c.getenv("ZHDB_NO_MASK_FANOUT") != null) return null;
    if (std.c.getenv("ZHDB_NO_SHAPE_FANOUT") != null) return null;
    var nodes: [9]Engine.FNode = undefined;
    var nn: usize = 0;
    const lt0 = self.find(lname) orelse return null;
    const lct0 = self.findColumnar(lname) orelse return null;
    nodes[nn] = .{ .name = lname, .alias = lalias, .t = lt0, .ct = lct0 };
    nn += 1;
    var kk: usize = 0;
    while (kk < m) : (kk += 1) {
        if (mask & (@as(usize, 1) << @intCast(kk)) == 0) continue;
        const nm = pending[kk].table;
        const nt = self.find(nm) orelse return null;
        const nct = self.findColumnar(nm) orelse return null;
        nodes[nn] = .{ .name = nm, .alias = pending[kk].alias, .t = nt, .ct = nct };
        nn += 1;
    }
    var center_idx: ?usize = null;
    for (nodes[0..nn], 0..) |nd, i| {
        if (!std.ascii.eqlIgnoreCase(nd.name, center_name)) continue;
        const amatch = (nd.alias == null and center_alias == null) or
            (nd.alias != null and center_alias != null and std.ascii.eqlIgnoreCase(nd.alias.?, center_alias.?));
        if (amatch) {
            if (center_idx != null) return null;
            center_idx = i;
        }
    }
    const ci = center_idx orelse return null;
    var edges: [8]Engine.FEdge = undefined;
    var ne: usize = 0;
    kk = 0;
    while (kk < m) : (kk += 1) {
        if (mask & (@as(usize, 1) << @intCast(kk)) == 0) continue;
        const j = pending[kk];
        if (j.on.* != .binary) return null;
        const la = fanResolveNode(nodes[0..nn], j.on.binary.lhs) orelse return null;
        const rb = fanResolveNode(nodes[0..nn], j.on.binary.rhs) orelse return null;
        if (la.idx == rb.idx) return null;
        edges[ne] = .{ .a = la.idx, .ca = la.col, .b = rb.idx, .cb = rb.col };
        ne += 1;
    }
    var hub: ?usize = null;
    var hub_center_edge: ?usize = null;
    var h: usize = 0;
    while (h < nn) : (h += 1) {
        if (h == ci) continue;
        var all = true;
        var ce: ?usize = null;
        for (edges[0..ne], 0..) |e, ei| {
            const touches = e.a == h or e.b == h;
            if (!touches) {
                all = false;
                break;
            }
            const to_center = (e.a == h and e.b == ci) or (e.b == h and e.a == ci);
            if (to_center) {
                if (ce != null) {
                    all = false;
                    break;
                }
                ce = ei;
            }
        }
        if (all and ce != null) {
            hub = h;
            hub_center_edge = ce;
            break;
        }
    }
    const hu = hub orelse return null;
    const cei = hub_center_edge orelse return null;
    const cedge = edges[cei];
    const center_col = if (cedge.a == ci) cedge.ca else cedge.cb;
    const hub_col = if (cedge.a == hu) cedge.ca else cedge.cb;
    const hu_node = nodes[hu];
    if (center_col >= nodes[ci].ct.data.len or hu_node.ct.nrows == 0) return null;
    if (self.findColumnar(bt.name) == null) return null;
    const bct = self.findColumnar(bt.name).?;
    const bmp = self.exactCountsCached(bt.name, bct, bc) orelse return null;
    _ = self.ensureColStatQuick(bt, bc);
    if (bc >= bt.stats.len) return null;
    var branch_cols: [8]usize = @splat(0);
    var branch_maps: [8]*engine_mod.FloatCountEntry = undefined;
    var nb: usize = 0;
    for (edges[0..ne], 0..) |e, ei| {
        if (ei == cei) continue;
        if (e.a != hu and e.b != hu) return null;
        const other = if (e.a == hu) e.b else e.a;
        const hcol = if (e.a == hu) e.ca else e.cb;
        const ocol = if (e.a == hu) e.cb else e.ca;
        const om = self.exactCountsCached(nodes[other].name, nodes[other].ct, ocol) orelse return null;
        branch_maps[nb] = om;
        branch_cols[nb] = hcol;
        nb += 1;
    }
    var acc = std.AutoHashMap(i64, f64).init(self.gpa);
    defer acc.deinit();
    const hn = hu_node.ct.nrows;
    if (hn > 4_000_000) return null;
    var ri: usize = 0;
    while (ri < hn) : (ri += 1) {
        if (hu_node.ct.isDeleted(ri)) continue;
        var w: f64 = 1;
        var bi: usize = 0;
        while (bi < nb) : (bi += 1) {
            if (hu_node.ct.isNull(branch_cols[bi], ri)) {
                w = 0;
                break;
            }
            const v = engine_mod.numericKeyAt(hu_node.ct, branch_cols[bi], ri) orelse {
                w = 0;
                break;
            };
            const c = branch_maps[bi].map.get(v) orelse {
                w = 0;
                break;
            };
            w *= @floatFromInt(c);
        }
        if (w <= 0) continue;
        if (hu_node.ct.isNull(hub_col, ri)) continue;
        const hv = engine_mod.numericKeyAt(hu_node.ct, hub_col, ri) orelse continue;
        const gop = acc.getOrPut(hv) catch continue;
        if (!gop.found_existing) gop.value_ptr.* = 0;
        gop.value_ptr.* += w;
    }
    if (acc.count() == 0) return null;
    const ct = nodes[ci].ct;
    var out_acc = std.AutoHashMap(i64, f64).init(self.gpa);
    defer out_acc.deinit();
    var pairs: f64 = 0;
    const cn = ct.nrows;
    if (cn > 4_000_000) return null;
    const c_new_col = c_new;
    if (c_new_col >= ct.data.len) return null;
    ri = 0;
    while (ri < cn) : (ri += 1) {
        if (ct.isDeleted(ri) or ct.isNull(center_col, ri) or ct.isNull(c_new_col, ri)) continue;
        const cv = engine_mod.numericKeyAt(ct, center_col, ri) orelse continue;
        const w = acc.get(cv) orelse continue;
        if (w <= 0) continue;
        const nv = engine_mod.numericKeyAt(ct, c_new_col, ri) orelse continue;
        const cr = bmp.map.get(nv) orelse continue;
        const prod = w * @as(f64, @floatFromInt(cr));
        pairs += prod;
        const gop = out_acc.getOrPut(nv) catch continue;
        if (!gop.found_existing) gop.value_ptr.* = 0;
        gop.value_ptr.* += prod;
    }
    if (pairs <= 0) return null;
    var out = engine_mod.KeyDist{};
    out.is_float = bt.cols[bc].ty == .float;
    out.scaled = true;
    out.min = bt.stats[bc].min;
    out.max = bt.stats[bc].max;
    out.rows = pairs;
    out.members[0] = .{ .t = nodes[ci].name, .c = c_new };
    out.members[1] = .{ .t = bt.name, .c = bc };
    out.nm = 2;
    var it = out_acc.iterator();
    while (it.next()) |e| pushKeyCand(&out, "", e.key_ptr.*, e.value_ptr.*);
    var explicit_sum: f64 = 0;
    for (out.vals[0..out.n]) |e| explicit_sum += e.c;
    out.res_rows = @max(pairs - explicit_sum, 0.0);
    out.res_ndv = @max(@as(f64, @floatFromInt(bt.stats[bc].ndv)) - @as(f64, @floatFromInt(out.n)), 1.0);
    out.valid = true;
    return .{ .pairs = pairs, .kd = out };
}
pub fn classCountsInto(self: *Engine, members: []const engine_mod.KeyMember, out: *std.AutoHashMap(i64, f64)) bool {
    if (members.len == 0 or members.len > 10) return false;
    var maps: [10]*const std.AutoHashMap(i64, u32) = undefined;
    var smallest: usize = 0;
    for (members, 0..) |m, i| {
        const t = self.find(m.t) orelse return false;
        if (m.c >= t.cols.len) return false;
        if (self.tempTables().get(m.t) != null) {
            if (self.exactTempCounts(t, m.c)) |e| {
                maps[i] = &e.map;
            } else return false;
        } else {
            const ct = self.findColumnar(m.t) orelse return false;
            if (self.exactCountsCached(m.t, ct, m.c)) |e| {
                maps[i] = &e.map;
            } else return false;
        }
        if (maps[i].count() < maps[smallest].count()) smallest = i;
    }
    if (maps[smallest].count() > 2_000_000) return false;
    out.clearRetainingCapacity();
    out.ensureTotalCapacity(@intCast(maps[smallest].count())) catch return false;
    var it = maps[smallest].iterator();
    while (it.next()) |e| {
        var prod: f64 = @floatFromInt(e.value_ptr.*);
        var ok = true;
        for (0..members.len) |i| {
            if (i == smallest) continue;
            const cv = maps[i].get(e.key_ptr.*) orelse {
                ok = false;
                break;
            };
            prod *= @floatFromInt(cv);
        }
        if (!ok or prod <= 0) continue;
        out.put(e.key_ptr.*, prod) catch return false;
    }
    return out.count() > 0;
}
pub fn treeMap(
    self: *Engine,
    nodes: []const Engine.FNode,
    edges: []const Engine.FEdge,
    adj: *const [9][8]usize,
    adjn: *const [9]usize,
    node: usize,
    parent_e: usize,
    depth: usize,
) ?std.AutoHashMap(i64, f64) {
    if (depth > 8) return null;
    const ct = nodes[node].ct;
    const n = ct.nrows;
    if (n > 4_000_000) return null;
    var child_maps: [8]std.AutoHashMap(i64, f64) = undefined;
    var child_cols: [8]usize = @splat(0);
    var child_n: usize = 0;
    var ok = true;
    var ai: usize = 0;
    while (ai < adjn[node]) : (ai += 1) {
        const ei = adj[node][ai];
        if (ei == parent_e) continue;
        const e = edges[ei];
        const child = if (e.a == node) e.b else e.a;
        const ncol = if (e.a == node) e.ca else e.cb;
        const cm = self.treeMap(nodes, edges, adj, adjn, child, ei, depth + 1) orelse {
            ok = false;
            break;
        };
        child_maps[child_n] = cm;
        child_cols[child_n] = ncol;
        child_n += 1;
    }
    if (!ok) {
        for (child_maps[0..child_n]) |*m| m.deinit();
        return null;
    }
    defer for (child_maps[0..child_n]) |*m| m.deinit();
    const e = edges[parent_e];
    const pcol = if (e.a == node) e.ca else e.cb;
    var acc = std.AutoHashMap(i64, f64).init(self.gpa);
    var ri: usize = 0;
    while (ri < n) : (ri += 1) {
        if (ct.isDeleted(ri)) continue;
        var w: f64 = 1;
        var cj: usize = 0;
        while (cj < child_n) : (cj += 1) {
            if (ct.isNull(child_cols[cj], ri)) {
                w = 0;
                break;
            }
            const v = engine_mod.numericKeyAt(ct, child_cols[cj], ri) orelse {
                w = 0;
                break;
            };
            const c = child_maps[cj].get(v) orelse {
                w = 0;
                break;
            };
            w *= c;
        }
        if (w <= 0) continue;
        if (ct.isNull(pcol, ri)) continue;
        const pv = engine_mod.numericKeyAt(ct, pcol, ri) orelse continue;
        const gop = acc.getOrPut(pv) catch continue;
        if (!gop.found_existing) gop.value_ptr.* = 0;
        gop.value_ptr.* += w;
    }
    if (acc.count() == 0) {
        acc.deinit();
        return null;
    }
    return acc;
}
pub fn treeFanoutJoin(
    self: *Engine,
    center_name: []const u8,
    center_alias: ?[]const u8,
    lname: []const u8,
    lalias: ?[]const u8,
    pending: []sql.Join,
    mask: usize,
    m: usize,
    c_new: usize,
    bt: *Table,
    bc: usize,
) ?Engine.JoinedDist {
    if (std.c.getenv("ZHDB_NO_MASK_FANOUT") != null) return null;
    if (std.c.getenv("ZHDB_NO_SHAPE_FANOUT") != null) return null;
    var nodes: [9]Engine.FNode = undefined;
    var nn: usize = 0;
    const lt0 = self.find(lname) orelse return null;
    const lct0 = self.findColumnar(lname) orelse return null;
    nodes[nn] = .{ .name = lname, .alias = lalias, .t = lt0, .ct = lct0 };
    nn += 1;
    var kk: usize = 0;
    while (kk < m) : (kk += 1) {
        if (mask & (@as(usize, 1) << @intCast(kk)) == 0) continue;
        const nm = pending[kk].table;
        const nt = self.find(nm) orelse return null;
        const nct = self.findColumnar(nm) orelse return null;
        nodes[nn] = .{ .name = nm, .alias = pending[kk].alias, .t = nt, .ct = nct };
        nn += 1;
    }
    var ci: ?usize = null;
    for (nodes[0..nn], 0..) |nd, i| {
        if (!std.ascii.eqlIgnoreCase(nd.name, center_name)) continue;
        const amatch = (nd.alias == null and center_alias == null) or (nd.alias != null and center_alias != null and std.ascii.eqlIgnoreCase(nd.alias.?, center_alias.?));
        if (amatch) {
            if (ci != null) return null;
            ci = i;
        }
    }
    const cidx = ci orelse return null;
    var edges: [8]Engine.FEdge = undefined;
    var ne: usize = 0;
    var adj: [9][8]usize = @splat(@splat(0));
    var adjn: [9]usize = @splat(0);
    kk = 0;
    while (kk < m) : (kk += 1) {
        if (mask & (@as(usize, 1) << @intCast(kk)) == 0) continue;
        const j = pending[kk];
        if (j.on.* != .binary) return null;
        const la = fanResolveNode(nodes[0..nn], j.on.binary.lhs) orelse return null;
        const rb = fanResolveNode(nodes[0..nn], j.on.binary.rhs) orelse return null;
        if (la.idx == rb.idx) return null;
        edges[ne] = .{ .a = la.idx, .ca = la.col, .b = rb.idx, .cb = rb.col };
        if (adjn[la.idx] < 8) {
            adj[la.idx][adjn[la.idx]] = ne;
            adjn[la.idx] += 1;
        }
        if (adjn[rb.idx] < 8) {
            adj[rb.idx][adjn[rb.idx]] = ne;
            adjn[rb.idx] += 1;
        }
        ne += 1;
    }
    const ct = nodes[cidx].ct;
    if (c_new >= ct.data.len) return null;
    const bct = self.findColumnar(bt.name) orelse return null;
    const bmp = self.exactCountsCached(bt.name, bct, bc) orelse return null;
    _ = self.ensureColStatQuick(bt, bc);
    if (bc >= bt.stats.len) return null;
    var root_maps: [8]std.AutoHashMap(i64, f64) = undefined;
    var root_cols: [8]usize = @splat(0);
    var root_n: usize = 0;
    var ok = true;
    var ai: usize = 0;
    while (ai < adjn[cidx]) : (ai += 1) {
        const ei = adj[cidx][ai];
        const e = edges[ei];
        const child = if (e.a == cidx) e.b else e.a;
        const ncol = if (e.a == cidx) e.ca else e.cb;
        const cm = self.treeMap(nodes[0..], edges[0..], &adj, &adjn, child, ei, 1) orelse {
            ok = false;
            break;
        };
        root_maps[root_n] = cm;
        root_cols[root_n] = ncol;
        root_n += 1;
    }
    if (!ok) {
        for (root_maps[0..root_n]) |*m2| m2.deinit();
        return null;
    }
    defer for (root_maps[0..root_n]) |*m2| m2.deinit();
    var out_acc = std.AutoHashMap(i64, f64).init(self.gpa);
    defer out_acc.deinit();
    var pairs: f64 = 0;
    const cn = ct.nrows;
    if (cn > 4_000_000) return null;
    var ri: usize = 0;
    while (ri < cn) : (ri += 1) {
        if (ct.isDeleted(ri) or ct.isNull(c_new, ri)) continue;
        var w: f64 = 1;
        var cj: usize = 0;
        while (cj < root_n) : (cj += 1) {
            if (ct.isNull(root_cols[cj], ri)) {
                w = 0;
                break;
            }
            const v = engine_mod.numericKeyAt(ct, root_cols[cj], ri) orelse {
                w = 0;
                break;
            };
            const c = root_maps[cj].get(v) orelse {
                w = 0;
                break;
            };
            w *= c;
        }
        if (w <= 0) continue;
        const nv = engine_mod.numericKeyAt(ct, c_new, ri) orelse continue;
        const cr = bmp.map.get(nv) orelse continue;
        const prod = w * @as(f64, @floatFromInt(cr));
        pairs += prod;
        const gop = out_acc.getOrPut(nv) catch continue;
        if (!gop.found_existing) gop.value_ptr.* = 0;
        gop.value_ptr.* += prod;
    }
    if (pairs <= 0) return null;
    var out = engine_mod.KeyDist{};
    out.is_float = bt.cols[bc].ty == .float;
    out.scaled = true;
    out.min = bt.stats[bc].min;
    out.max = bt.stats[bc].max;
    out.rows = pairs;
    out.members[0] = .{ .t = nodes[cidx].name, .c = c_new };
    out.members[1] = .{ .t = bt.name, .c = bc };
    out.nm = 2;
    var it = out_acc.iterator();
    while (it.next()) |e| pushKeyCand(&out, "", e.key_ptr.*, e.value_ptr.*);
    var explicit_sum: f64 = 0;
    for (out.vals[0..out.n]) |e| explicit_sum += e.c;
    out.res_rows = @max(pairs - explicit_sum, 0.0);
    out.res_ndv = @max(@as(f64, @floatFromInt(bt.stats[bc].ndv)) - @as(f64, @floatFromInt(out.n)), 1.0);
    out.valid = true;
    return .{ .pairs = pairs, .kd = out };
}
pub fn classJoinPairs(self: *Engine, members: []const engine_mod.KeyMember, bt: *Table, bc: usize) ?Engine.JoinedDist {
    if (std.c.getenv("ZHDB_NO_CLASS_SAMEKEY") != null) return null;
    var cls = std.AutoHashMap(i64, f64).init(self.gpa);
    defer cls.deinit();
    if (!self.classCountsInto(members, &cls)) return null;
    var bmp: ?*engine_mod.FloatCountEntry = null;
    if (self.tempTables().get(bt.name) != null) {
        bmp = self.exactTempCounts(bt, bc);
    } else if (self.findColumnar(bt.name)) |bct| {
        bmp = self.exactCountsCached(bt.name, bct, bc);
    }
    const bm = bmp orelse return null;
    _ = self.ensureColStatQuick(bt, bc);
    if (bc >= bt.stats.len) return null;
    var acc = std.AutoHashMap(i64, f64).init(self.gpa);
    defer acc.deinit();
    var pairs: f64 = 0;
    if (cls.count() <= bm.map.count()) {
        var it = cls.iterator();
        while (it.next()) |e| {
            const cb = bm.map.get(e.key_ptr.*) orelse continue;
            const prod = e.value_ptr.* * @as(f64, @floatFromInt(cb));
            pairs += prod;
            const gop = acc.getOrPut(e.key_ptr.*) catch continue;
            if (!gop.found_existing) gop.value_ptr.* = 0;
            gop.value_ptr.* += prod;
        }
    } else {
        var it = bm.map.iterator();
        while (it.next()) |e| {
            const cl = cls.get(e.key_ptr.*) orelse continue;
            const prod = cl * @as(f64, @floatFromInt(e.value_ptr.*));
            pairs += prod;
            const gop = acc.getOrPut(e.key_ptr.*) catch continue;
            if (!gop.found_existing) gop.value_ptr.* = 0;
            gop.value_ptr.* += prod;
        }
    }
    if (pairs <= 0) return null;
    var out = engine_mod.KeyDist{};
    out.is_float = bt.cols[bc].ty == .float;
    out.scaled = true;
    out.min = bt.stats[bc].min;
    out.max = bt.stats[bc].max;
    out.rows = pairs;
    for (members) |mem| {
        if (out.nm < out.members.len) {
            out.members[out.nm] = mem;
            out.nm += 1;
        }
    }
    if (out.nm < out.members.len) {
        out.members[out.nm] = .{ .t = bt.name, .c = bc };
        out.nm += 1;
    }
    var it = acc.iterator();
    while (it.next()) |e| pushKeyCand(&out, "", e.key_ptr.*, e.value_ptr.*);
    var explicit_sum: f64 = 0;
    for (out.vals[0..out.n]) |e| explicit_sum += e.c;
    out.res_rows = @max(pairs - explicit_sum, 0.0);
    out.res_ndv = @max(@as(f64, @floatFromInt(bt.stats[bc].ndv)) - @as(f64, @floatFromInt(out.n)), 1.0);
    out.valid = true;
    return .{ .pairs = pairs, .kd = out };
}
pub fn freeNeighborMaps(self: *Engine, list: []Engine.NeighborFan) void {
    for (list) |*nf| {
        var it = nf.tuple.keyIterator();
        while (it.next()) |k| self.gpa.free(k.*);
        nf.tuple.deinit();
    }
}
pub fn multiKeyStarFanout(
    self: *Engine,
    center_name: []const u8,
    center_alias: ?[]const u8,
    lname: []const u8,
    lalias: ?[]const u8,
    pending: []sql.Join,
    mask: usize,
    m: usize,
    c_new: usize,
    bt: *Table,
    bc: usize,
) ?Engine.JoinedDist {
    if (std.c.getenv("ZHDB_NO_MASK_FANOUT") != null) return null;
    if (std.c.getenv("ZHDB_NO_SHAPE_FANOUT") != null) return null;
    const t = self.find(center_name) orelse return null;
    const ct = self.findColumnar(t.name) orelse return null;
    if (c_new >= ct.data.len) return null;
    const bct = self.findColumnar(bt.name) orelse return null;
    const bmp = self.exactCountsCached(bt.name, bct, bc) orelse return null;
    _ = self.ensureColStatQuick(bt, bc);
    if (bc >= bt.stats.len) return null;
    var nb: [8]Engine.NeighborFan = undefined;
    var nn: usize = 0;
    var kk: usize = 0;
    while (kk < m) : (kk += 1) {
        if (mask & (@as(usize, 1) << @intCast(kk)) == 0) continue;
        const j = pending[kk];
        if (j.on.* != .binary) return null;
        const jt = self.find(j.table) orelse return null;
        const tl = engine_mod.colOfSide(t, t.name, center_alias, j.on.binary.lhs);
        const tr = engine_mod.colOfSide(t, t.name, center_alias, j.on.binary.rhs);
        if ((tl != null) == (tr != null)) return null;
        const tside = tl orelse tr.?;
        const other_expr = if (tl != null) j.on.binary.rhs else j.on.binary.lhs;
        var oname: []const u8 = j.table;
        var oalias: ?[]const u8 = j.alias;
        var ot: *Table = jt;
        var ocol: ?usize = engine_mod.colOfSide(jt, j.table, j.alias, other_expr);
        if (ocol == null) {
            if (self.find(lname)) |lt0| {
                if (engine_mod.colOfSide(lt0, lname, lalias, other_expr)) |c| {
                    oname = lname;
                    oalias = lalias;
                    ot = lt0;
                    ocol = c;
                }
            }
        }
        const orow_col = ocol orelse return null;
        var idx: ?usize = null;
        var bi: usize = 0;
        while (bi < nn) : (bi += 1) {
            const same_name = std.ascii.eqlIgnoreCase(nb[bi].name, oname);
            const same_alias = (nb[bi].alias == null and oalias == null) or (nb[bi].alias != null and oalias != null and std.ascii.eqlIgnoreCase(nb[bi].alias.?, oalias.?));
            if (same_name and same_alias) {
                idx = bi;
                break;
            }
        }
        if (idx == null) {
            idx = nn;
            nb[nn] = .{ .name = oname, .alias = oalias, .t = ot };
            nb[nn].tuple = std.StringHashMap(u32).init(self.gpa);
            nn += 1;
        }
        const ni = idx.?;
        if (nb[ni].ncols >= 8) return null;
        nb[ni].center_cols[nb[ni].ncols] = tside;
        nb[ni].other_cols[nb[ni].ncols] = orow_col;
        nb[ni].ncols += 1;
        for (j.extra_eqs) |e| {
            if (e.* != .binary or e.binary.op != .eq) return null;
            const el = engine_mod.colOfSide(t, t.name, center_alias, e.binary.lhs);
            const er = engine_mod.colOfSide(ot, oname, oalias, e.binary.lhs);
            const fl = engine_mod.colOfSide(t, t.name, center_alias, e.binary.rhs);
            const fr = engine_mod.colOfSide(ot, oname, oalias, e.binary.rhs);
            var ccol: ?usize = null;
            var ocol2: ?usize = null;
            if (el != null and fr != null) {
                ccol = el;
                ocol2 = fr;
            } else if (fl != null and er != null) {
                ccol = fl;
                ocol2 = er;
            }
            if (ccol == null or ocol2 == null) return null;
            if (nb[ni].ncols >= 8) return null;
            nb[ni].center_cols[nb[ni].ncols] = ccol.?;
            nb[ni].other_cols[nb[ni].ncols] = ocol2.?;
            nb[ni].ncols += 1;
        }
        if (nb[ni].t != ot) return null;
    }
    if (nn == 0) return null;
    var ok = true;
    for (nb[0..nn]) |*nf| {
        const nct2 = self.findColumnar(nf.name) orelse {
            ok = false;
            break;
        };
        if (nct2.nrows > 2_000_000) {
            ok = false;
            break;
        }
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(self.gpa);
        var ri: usize = 0;
        while (ri < nct2.nrows) : (ri += 1) {
            if (nct2.isDeleted(ri)) continue;
            var any_null = false;
            for (nf.other_cols[0..nf.ncols]) |oc| {
                if (nct2.isNull(oc, ri)) {
                    any_null = true;
                    break;
                }
            }
            if (any_null) continue;
            buf.clearRetainingCapacity();
            for (nf.other_cols[0..nf.ncols]) |oc| {
                if (!self.appendColKey(&buf, nct2, oc, ri, self.gpa)) {
                    ok = false;
                    break;
                }
            }
            if (!ok) break;
            const gop = nf.tuple.getOrPut(buf.items) catch {
                ok = false;
                break;
            };
            if (!gop.found_existing) {
                gop.key_ptr.* = self.gpa.dupe(u8, buf.items) catch {
                    _ = nf.tuple.remove(buf.items);
                    ok = false;
                    break;
                };
                gop.value_ptr.* = 0;
            }
            gop.value_ptr.* += 1;
            if (nf.tuple.count() > 1_000_000) {
                ok = false;
                break;
            }
        }
        if (!ok) break;
    }
    if (!ok) {
        self.freeNeighborMaps(nb[0..nn]);
        return null;
    }
    defer self.freeNeighborMaps(nb[0..nn]);
    var out_acc = std.AutoHashMap(i64, f64).init(self.gpa);
    defer out_acc.deinit();
    var pairs: f64 = 0;
    const cn = ct.nrows;
    if (cn > 4_000_000) return null;
    var buf2 = std.ArrayList(u8).empty;
    defer buf2.deinit(self.gpa);
    var ri: usize = 0;
    while (ri < cn) : (ri += 1) {
        if (ct.isDeleted(ri) or ct.isNull(c_new, ri)) continue;
        var w: f64 = 1;
        var bi2: usize = 0;
        while (bi2 < nn) : (bi2 += 1) {
            buf2.clearRetainingCapacity();
            for (nb[bi2].center_cols[0..nb[bi2].ncols]) |cc| {
                if (ct.isNull(cc, ri)) {
                    w = 0;
                    break;
                }
                if (!self.appendColKey(&buf2, ct, cc, ri, self.gpa)) {
                    w = 0;
                    break;
                }
            }
            if (w == 0) break;
            const c = nb[bi2].tuple.get(buf2.items) orelse {
                w = 0;
                break;
            };
            w *= @floatFromInt(c);
        }
        if (w <= 0) continue;
        const nv = engine_mod.numericKeyAt(ct, c_new, ri) orelse continue;
        const cr = bmp.map.get(nv) orelse continue;
        const prod = w * @as(f64, @floatFromInt(cr));
        pairs += prod;
        const gop = out_acc.getOrPut(nv) catch continue;
        if (!gop.found_existing) gop.value_ptr.* = 0;
        gop.value_ptr.* += prod;
    }
    if (pairs <= 0) return null;
    var out = engine_mod.KeyDist{};
    out.is_float = bt.cols[bc].ty == .float;
    out.scaled = true;
    out.min = bt.stats[bc].min;
    out.max = bt.stats[bc].max;
    out.rows = pairs;
    out.members[0] = .{ .t = t.name, .c = c_new };
    out.members[1] = .{ .t = bt.name, .c = bc };
    out.nm = 2;
    var it = out_acc.iterator();
    while (it.next()) |e| pushKeyCand(&out, "", e.key_ptr.*, e.value_ptr.*);
    var explicit_sum: f64 = 0;
    for (out.vals[0..out.n]) |e| explicit_sum += e.c;
    out.res_rows = @max(pairs - explicit_sum, 0.0);
    out.res_ndv = @max(@as(f64, @floatFromInt(bt.stats[bc].ndv)) - @as(f64, @floatFromInt(out.n)), 1.0);
    out.valid = true;
    return .{ .pairs = pairs, .kd = out };
}
pub fn mkFreeTupleMap(self: *Engine, map: *std.StringHashMap(u64)) void {
    var it = map.keyIterator();
    while (it.next()) |k| self.gpa.free(k.*);
    map.deinit();
}
pub fn mkFreeMaps(self: *Engine, maps: []std.StringHashMap(u64)) void {
    for (maps) |*mp| self.mkFreeTupleMap(mp);
}
pub fn mkTreeMap(
    self: *Engine,
    nodes: []const Engine.FNode,
    edges: []const Engine.MFEdge,
    adj: *const [9][8]usize,
    adjn: *const [9]usize,
    node: usize,
    parent_e: usize,
    depth: usize,
) ?std.StringHashMap(u64) {
    if (depth > 8) return null;
    const ct = nodes[node].ct;
    const n = ct.nrows;
    if (n > 2_000_000) return null;
    const pe = edges[parent_e];
    if (pe.a != node and pe.b != node) return null;
    const pside: usize = if (pe.a == node) 0 else 1;
    var child_maps: [8]std.StringHashMap(u64) = undefined;
    var child_edges: [8]usize = @splat(0);
    var child_n: usize = 0;
    var ai: usize = 0;
    while (ai < adjn[node]) : (ai += 1) {
        const ei = adj[node][ai];
        if (ei == parent_e) continue;
        const ce = edges[ei];
        if (ce.a != node and ce.b != node) return null;
        const child = if (ce.a == node) ce.b else ce.a;
        if (child == node) return null;
        const cm = self.mkTreeMap(nodes, edges, adj, adjn, child, ei, depth + 1) orelse {
            self.mkFreeMaps(child_maps[0..child_n]);
            return null;
        };
        child_maps[child_n] = cm;
        child_edges[child_n] = ei;
        child_n += 1;
    }
    var acc = std.StringHashMap(u64).init(self.gpa);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(self.gpa);
    var ri: usize = 0;
    while (ri < n) : (ri += 1) {
        if (ct.isDeleted(ri)) continue;
        var w: u64 = 1;
        var cj: usize = 0;
        while (cj < child_n) : (cj += 1) {
            const ce = edges[child_edges[cj]];
            const cside: usize = if (ce.a == node) 0 else 1;
            buf.clearRetainingCapacity();
            var good = true;
            var pi: usize = 0;
            while (pi < ce.np) : (pi += 1) {
                const col = ce.pairs[pi][cside];
                if (ct.isNull(col, ri) or !self.appendColKey(&buf, ct, col, ri, self.gpa)) {
                    good = false;
                    break;
                }
            }
            if (!good) {
                w = 0;
                break;
            }
            const c = child_maps[cj].get(buf.items) orelse {
                w = 0;
                break;
            };
            w *|= c;
        }
        if (w == 0) continue;
        buf.clearRetainingCapacity();
        var good2 = true;
        var pi2: usize = 0;
        while (pi2 < pe.np) : (pi2 += 1) {
            const col = pe.pairs[pi2][pside];
            if (ct.isNull(col, ri) or !self.appendColKey(&buf, ct, col, ri, self.gpa)) {
                good2 = false;
                break;
            }
        }
        if (!good2) continue;
        const owned = self.gpa.dupe(u8, buf.items) catch {
            self.mkFreeMaps(child_maps[0..child_n]);
            self.mkFreeTupleMap(&acc);
            return null;
        };
        const gop = acc.getOrPut(owned) catch {
            self.gpa.free(owned);
            self.mkFreeMaps(child_maps[0..child_n]);
            self.mkFreeTupleMap(&acc);
            return null;
        };
        if (gop.found_existing) {
            self.gpa.free(owned);
        } else {
            gop.value_ptr.* = 0;
        }
        gop.value_ptr.* +|= w;
        if (acc.count() > 1_000_000) {
            self.mkFreeMaps(child_maps[0..child_n]);
            self.mkFreeTupleMap(&acc);
            return null;
        }
    }
    self.mkFreeMaps(child_maps[0..child_n]);
    if (acc.count() == 0) {
        self.mkFreeTupleMap(&acc);
        return null;
    }
    return acc;
}
pub fn multiKeyTreeFanout(
    self: *Engine,
    center_name: []const u8,
    center_alias: ?[]const u8,
    lname: []const u8,
    lalias: ?[]const u8,
    pending: []sql.Join,
    mask: usize,
    m: usize,
    c_new: usize,
    bt: *Table,
    bc: usize,
) ?Engine.JoinedDist {
    if (std.c.getenv("ZHDB_NO_MASK_FANOUT") != null) return null;
    if (std.c.getenv("ZHDB_NO_SHAPE_FANOUT") != null) return null;
    var nodes: [9]Engine.FNode = undefined;
    var nn: usize = 0;
    const lt0 = self.find(lname) orelse return null;
    const lct0 = self.findColumnar(lname) orelse return null;
    nodes[nn] = .{ .name = lname, .alias = lalias, .t = lt0, .ct = lct0 };
    nn += 1;
    var kk: usize = 0;
    while (kk < m) : (kk += 1) {
        if (mask & (@as(usize, 1) << @intCast(kk)) == 0) continue;
        const nm = pending[kk].table;
        if (nn >= nodes.len) return null;
        const nt = self.find(nm) orelse return null;
        const nct = self.findColumnar(nm) orelse return null;
        nodes[nn] = .{ .name = nm, .alias = pending[kk].alias, .t = nt, .ct = nct };
        nn += 1;
    }
    var ci: ?usize = null;
    for (nodes[0..nn], 0..) |nd, i| {
        if (!std.ascii.eqlIgnoreCase(nd.name, center_name)) continue;
        const amatch = (nd.alias == null and center_alias == null) or
            (nd.alias != null and center_alias != null and std.ascii.eqlIgnoreCase(nd.alias.?, center_alias.?));
        if (amatch) {
            if (ci != null) return null;
            ci = i;
        }
    }
    const cidx = ci orelse return null;
    var edges: [8]Engine.MFEdge = undefined;
    var ne: usize = 0;
    var adj: [9][8]usize = @splat(@splat(0));
    var adjn: [9]usize = @splat(0);
    kk = 0;
    while (kk < m) : (kk += 1) {
        if (mask & (@as(usize, 1) << @intCast(kk)) == 0) continue;
        const j = pending[kk];
        if (j.on.* != .binary) return null;
        const la = fanResolveNode(nodes[0..nn], j.on.binary.lhs) orelse return null;
        const rb = fanResolveNode(nodes[0..nn], j.on.binary.rhs) orelse return null;
        if (la.idx == rb.idx) return null;
        if (ne >= edges.len) return null;
        edges[ne] = .{ .a = la.idx, .b = rb.idx };
        edges[ne].pairs[0] = .{ la.col, rb.col };
        edges[ne].np = 1;
        for (j.extra_eqs) |e| {
            if (e.* != .binary or e.binary.op != .eq) return null;
            const xa = fanResolveNode(nodes[0..nn], e.binary.lhs) orelse return null;
            const xb = fanResolveNode(nodes[0..nn], e.binary.rhs) orelse return null;
            var ca: usize = undefined;
            var cb2: usize = undefined;
            if (xa.idx == edges[ne].a and xb.idx == edges[ne].b) {
                ca = xa.col;
                cb2 = xb.col;
            } else if (xa.idx == edges[ne].b and xb.idx == edges[ne].a) {
                ca = xb.col;
                cb2 = xa.col;
            } else return null;
            if (edges[ne].np >= 8) return null;
            edges[ne].pairs[edges[ne].np] = .{ ca, cb2 };
            edges[ne].np += 1;
        }
        if (adjn[la.idx] < 8) {
            adj[la.idx][adjn[la.idx]] = ne;
            adjn[la.idx] += 1;
        }
        if (adjn[rb.idx] < 8) {
            adj[rb.idx][adjn[rb.idx]] = ne;
            adjn[rb.idx] += 1;
        }
        ne += 1;
    }
    const ct = nodes[cidx].ct;
    if (c_new >= ct.data.len) return null;
    const bct = self.findColumnar(bt.name) orelse return null;
    const bmp = self.exactCountsCached(bt.name, bct, bc) orelse return null;
    _ = self.ensureColStatQuick(bt, bc);
    if (bc >= bt.stats.len) return null;
    if (ct.nrows > 2_000_000) return null;
    var root_maps: [8]std.StringHashMap(u64) = undefined;
    var root_edges: [8]usize = @splat(0);
    var root_n: usize = 0;
    var ai: usize = 0;
    while (ai < adjn[cidx]) : (ai += 1) {
        const ei = adj[cidx][ai];
        const ce = edges[ei];
        const child = if (ce.a == cidx) ce.b else ce.a;
        const cm = self.mkTreeMap(nodes[0..nn], edges[0..], &adj, &adjn, child, ei, 1) orelse {
            self.mkFreeMaps(root_maps[0..root_n]);
            return null;
        };
        root_maps[root_n] = cm;
        root_edges[root_n] = ei;
        root_n += 1;
    }
    defer self.mkFreeMaps(root_maps[0..root_n]);
    var out_acc = std.AutoHashMap(i64, f64).init(self.gpa);
    defer out_acc.deinit();
    var pairs: f64 = 0;
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(self.gpa);
    const cn = ct.nrows;
    var ri: usize = 0;
    while (ri < cn) : (ri += 1) {
        if (ct.isDeleted(ri) or ct.isNull(c_new, ri)) continue;
        var w: u64 = 1;
        var cj: usize = 0;
        while (cj < root_n) : (cj += 1) {
            const ce = edges[root_edges[cj]];
            const cside: usize = if (ce.a == cidx) 0 else 1;
            buf.clearRetainingCapacity();
            var good = true;
            var pi: usize = 0;
            while (pi < ce.np) : (pi += 1) {
                const col = ce.pairs[pi][cside];
                if (ct.isNull(col, ri) or !self.appendColKey(&buf, ct, col, ri, self.gpa)) {
                    good = false;
                    break;
                }
            }
            if (!good) {
                w = 0;
                break;
            }
            const c = root_maps[cj].get(buf.items) orelse {
                w = 0;
                break;
            };
            w *|= c;
        }
        if (w == 0) continue;
        const nv = engine_mod.numericKeyAt(ct, c_new, ri) orelse continue;
        const cr = bmp.map.get(nv) orelse continue;
        const prod = @as(f64, @floatFromInt(w)) * @as(f64, @floatFromInt(cr));
        pairs += prod;
        const gop = out_acc.getOrPut(nv) catch continue;
        if (!gop.found_existing) gop.value_ptr.* = 0;
        gop.value_ptr.* += prod;
    }
    if (pairs <= 0) return null;
    var out = engine_mod.KeyDist{};
    out.is_float = bt.cols[bc].ty == .float;
    out.scaled = true;
    out.min = bt.stats[bc].min;
    out.max = bt.stats[bc].max;
    out.rows = pairs;
    out.members[0] = .{ .t = nodes[cidx].name, .c = c_new };
    out.members[1] = .{ .t = bt.name, .c = bc };
    out.nm = 2;
    var it = out_acc.iterator();
    while (it.next()) |e| pushKeyCand(&out, "", e.key_ptr.*, e.value_ptr.*);
    var explicit_sum: f64 = 0;
    for (out.vals[0..out.n]) |e| explicit_sum += e.c;
    out.res_rows = @max(pairs - explicit_sum, 0.0);
    out.res_ndv = @max(@as(f64, @floatFromInt(bt.stats[bc].ndv)) - @as(f64, @floatFromInt(out.n)), 1.0);
    out.valid = true;
    return .{ .pairs = pairs, .kd = out };
}
pub fn switchedJoinPairs(
    self: *Engine,
    t: *Table,
    members: []const engine_mod.KeyMember,
    c_anchor: usize,
    c_new: usize,
    bt: *Table,
    bc: usize,
) ?Engine.JoinedDist {
    if (std.c.getenv("ZHDB_NO_CLASS_FANOUT") != null) return null;
    const ct = self.findColumnar(t.name) orelse return null;
    if (self.findColumnar(bt.name) == null) return null;
    if (c_anchor >= ct.data.len or c_new >= ct.data.len) return null;
    const cntp = self.exactCountsCached(t.name, ct, c_anchor) orelse return null;
    const bct = self.findColumnar(bt.name).?;
    const bmp = self.exactCountsCached(bt.name, bct, bc) orelse return null;
    _ = self.ensureColStatQuick(bt, bc);
    if (bc >= bt.stats.len or bt.stats[bc].ndv == 0) return null;
    var cls = std.AutoHashMap(i64, f64).init(self.gpa);
    defer cls.deinit();
    if (!self.classCountsInto(members, &cls)) return null;
    const n = ct.nrows;
    if (n == 0) return null;
    var acc = std.AutoHashMap(i64, f64).init(self.gpa);
    defer acc.deinit();
    var pairs: f64 = 0;
    const handle_row = struct {
        fn f(
            eng: *Engine,
            acc2: *std.AutoHashMap(i64, f64),
            pairs2: *f64,
            counts2: *const std.AutoHashMap(i64, u32),
            bm2: *const std.AutoHashMap(i64, u32),
            cls2: *const std.AutoHashMap(i64, f64),
            va: i64,
            vn: i64,
            wscale: f64,
        ) void {
            const tcnt = @as(f64, @floatFromInt(counts2.get(va) orelse return));
            if (tcnt <= 0) return;
            const cr = @as(f64, @floatFromInt(bm2.get(vn) orelse return));
            if (cr <= 0) return;
            const kcnt = cls2.get(va) orelse return;
            const w = (kcnt / tcnt) * wscale;
            if (w <= 0) return;
            const prod = w * cr;
            pairs2.* += prod;
            const gop = acc2.getOrPut(vn) catch return;
            if (!gop.found_existing) gop.value_ptr.* = 0;
            gop.value_ptr.* += prod;
            _ = eng;
        }
    }.f;
    var exact_done = false;
    if (std.c.getenv("ZHDB_FAN_SAMPLE") == null and n <= 8_000_000 and c_anchor < ct.enc.len and c_new < ct.enc.len and
        ct.enc[c_anchor] != null and ct.enc[c_new] != null)
    {
        const ea = ct.enc[c_anchor].?;
        const en = ct.enc[c_new].?;
        if (ea.ids.len >= n and en.ids.len >= n) {
            var ri: usize = 0;
            while (ri < n) : (ri += 1) {
                if (ct.isDeleted(ri) or ct.isNull(c_anchor, ri) or ct.isNull(c_new, ri)) continue;
                const ia = ea.ids[ri];
                const inw = en.ids[ri];
                if (ia < 0 or inw < 0) continue;
                const va = engine_mod.numericKeyAt(ct, c_anchor, @intCast(ia)) orelse continue;
                const vn = engine_mod.numericKeyAt(ct, c_new, @intCast(inw)) orelse continue;
                handle_row(self, &acc, &pairs, &cntp.map, &bmp.map, &cls, va, vn, 1.0);
            }
            exact_done = true;
        }
    }
    if (!exact_done) {
        var step: usize = if (n <= 262_144) 1 else @max(1, n / 20000);
        if (step > 1 and step % 2 == 0) step += 1;
        const scale: f64 = if (step > 1) @floatFromInt(step) else 1.0;
        var ri: usize = 0;
        while (ri < n) : (ri += step) {
            if (ct.isDeleted(ri) or ct.isNull(c_anchor, ri) or ct.isNull(c_new, ri)) continue;
            const va = engine_mod.numericKeyAt(ct, c_anchor, ri) orelse continue;
            const vn = engine_mod.numericKeyAt(ct, c_new, ri) orelse continue;
            handle_row(self, &acc, &pairs, &cntp.map, &bmp.map, &cls, va, vn, scale);
        }
    }
    if (pairs <= 0) return null;
    var out = engine_mod.KeyDist{};
    out.is_float = bt.cols[bc].ty == .float;
    out.scaled = true;
    out.min = bt.stats[bc].min;
    out.max = bt.stats[bc].max;
    out.rows = pairs;
    out.members[0] = .{ .t = t.name, .c = c_new };
    out.members[1] = .{ .t = bt.name, .c = bc };
    out.nm = 2;
    var it = acc.iterator();
    while (it.next()) |e| pushKeyCand(&out, "", e.key_ptr.*, e.value_ptr.*);
    var explicit_sum: f64 = 0;
    for (out.vals[0..out.n]) |e| explicit_sum += e.c;
    out.res_rows = @max(pairs - explicit_sum, 0.0);
    out.res_ndv = @max(@as(f64, @floatFromInt(bt.stats[bc].ndv)) - @as(f64, @floatFromInt(out.n)), 1.0);
    out.valid = true;
    return .{ .pairs = pairs, .kd = out };
}
pub fn joinDistWithBase(self: *Engine, dist: engine_mod.KeyDist, t: *Table, c: usize) ?Engine.JoinedDist {
    const ct = self.findColumnar(t.name) orelse return null;
    if (c >= ct.data.len) return null;
    const counts = self.exactCountsCached(t.name, ct, c) orelse return null;
    _ = self.ensureColStatQuick(t, c);
    if (c >= t.stats.len) return null;
    var ex = std.AutoHashMap(i64, f64).init(self.gpa);
    defer ex.deinit();
    for (dist.vals[0..dist.n]) |e| ex.put(e.v, e.c) catch {};
    const res_density = if (dist.res_ndv > 0) dist.res_rows / dist.res_ndv else 0;
    var out = engine_mod.KeyDist{};
    out.is_float = dist.is_float;
    out.scaled = dist.scaled;
    out.min = t.stats[c].min;
    out.max = t.stats[c].max;
    for (dist.members[0..dist.nm]) |mem| {
        if (out.nm < out.members.len) {
            out.members[out.nm] = mem;
            out.nm += 1;
        }
    }
    if (out.nm < out.members.len) {
        out.members[out.nm] = .{ .t = t.name, .c = c };
        out.nm += 1;
    }
    var total: f64 = 0;
    var it = counts.map.iterator();
    while (it.next()) |e| {
        const v = e.key_ptr.*;
        const cr = @as(f64, @floatFromInt(e.value_ptr.*));
        var cl = ex.get(v) orelse 0;
        if (cl == 0 and v >= dist.min and v <= dist.max) cl = res_density;
        if (cl <= 0) continue;
        const prod = cl * cr;
        total += prod;
        pushKeyCand(&out, "", v, prod);
    }
    out.rows = total;
    var explicit_sum: f64 = 0;
    for (out.vals[0..out.n]) |e| explicit_sum += e.c;
    out.res_rows = @max(total - explicit_sum, 0.0);
    out.res_ndv = @max(@as(f64, @floatFromInt(t.stats[c].ndv)) - @as(f64, @floatFromInt(out.n)), 1.0);
    out.valid = true;
    return .{ .pairs = total, .kd = out };
}
pub fn exactJoinedDist(self: *Engine, lt: *Table, lc: usize, rt: *Table, rc: usize) ?engine_mod.KeyDist {
    const lct = self.findColumnar(lt.name) orelse return null;
    const rct = self.findColumnar(rt.name) orelse return null;
    const lmp = self.exactCountsCached(lt.name, lct, lc) orelse return null;
    const rmp = self.exactCountsCached(rt.name, rct, rc) orelse return null;
    _ = self.ensureColStatQuick(lt, lc);
    _ = self.ensureColStatQuick(rt, rc);
    if (lc >= lt.stats.len or rc >= rt.stats.len) return null;
    var out = engine_mod.KeyDist{};
    out.min = @max(lt.stats[lc].min, rt.stats[rc].min);
    out.max = @min(lt.stats[lc].max, rt.stats[rc].max);
    if (out.min > out.max) {
        out.valid = true;
        out.rows = 0;
        out.res_rows = 0;
        out.res_ndv = 1;
        return out;
    }
    var total: f64 = 0;
    var common: usize = 0;
    if (lmp.map.count() <= rmp.map.count()) {
        var it = lmp.map.iterator();
        while (it.next()) |e| {
            const c2 = rmp.map.get(e.key_ptr.*) orelse continue;
            const prod = @as(f64, @floatFromInt(e.value_ptr.*)) * @as(f64, @floatFromInt(c2));
            total += prod;
            common += 1;
            pushKeyCand(&out, "", e.key_ptr.*, prod);
        }
    } else {
        var it = rmp.map.iterator();
        while (it.next()) |e| {
            const c1 = lmp.map.get(e.key_ptr.*) orelse continue;
            const prod = @as(f64, @floatFromInt(e.value_ptr.*)) * @as(f64, @floatFromInt(c1));
            total += prod;
            common += 1;
            pushKeyCand(&out, "", e.key_ptr.*, prod);
        }
    }
    out.rows = total;
    var explicit_sum: f64 = 0;
    for (out.vals[0..out.n]) |e| explicit_sum += e.c;
    out.res_rows = @max(total - explicit_sum, 0.0);
    out.res_ndv = @max(@as(f64, @floatFromInt(common)) - @as(f64, @floatFromInt(out.n)), 1.0);
    out.members[0] = .{ .t = lt.name, .c = lc };
    out.members[1] = .{ .t = rt.name, .c = rc };
    out.nm = 2;
    out.valid = true;
    return out;
}
pub fn exactCountsCached(self: *Engine, name: []const u8, ct: *columnar.Table, ci: usize) ?*engine_mod.FloatCountEntry {
    if (ci >= ct.data.len) return null;
    var buf: [256]u8 = undefined;
    const key = std.fmt.bufPrint(&buf, "{s}\t{d}", .{ name, ci }) catch return null;
    if (self.float_counts.getPtr(key)) |e| return e;
    var m = std.AutoHashMap(i64, u32).init(self.gpa);
    var ok_all = true;
    if (ci < ct.enc.len and ct.enc[ci] != null) {
        const e = ct.enc[ci].?;
        if (e.counts.len != e.first.len) return null;
        for (e.first, 0..) |row, id| {
            const val = engine_mod.numericKeyAt(ct, ci, row) orelse {
                ok_all = false;
                break;
            };
            m.put(val, e.counts[id]) catch {
                ok_all = false;
                break;
            };
        }
    } else {
        const n = ct.nrows;
        if (n == 0 or n > 2_000_000) return null;
        var ri: usize = 0;
        while (ri < n) : (ri += 1) {
            if (ct.isDeleted(ri) or ct.isNull(ci, ri)) continue;
            const val: i64 = switch (ct.data[ci]) {
                .ints => |v| v[ri],
                .floats => |v| if (std.math.isNan(v[ri])) continue else engine_mod.f64Key(v[ri]),
                else => return null,
            };
            const gop = m.getOrPut(val) catch {
                ok_all = false;
                break;
            };
            if (!gop.found_existing) {
                if (m.count() > 1_000_000) {
                    ok_all = false;
                    break;
                }
                gop.value_ptr.* = 0;
            }
            gop.value_ptr.* += 1;
        }
    }
    if (!ok_all) {
        m.deinit();
        return null;
    }
    const owned = self.gpa.dupe(u8, key) catch {
        m.deinit();
        return null;
    };
    self.float_counts.put(owned, .{ .map = m }) catch {
        self.gpa.free(owned);
        m.deinit();
        return null;
    };
    return self.float_counts.getPtr(owned);
}
pub fn exactTempCounts(self: *Engine, t: *Table, ci: usize) ?*engine_mod.FloatCountEntry {
    if (ci >= t.cols.len) return null;
    if (self.tempTables().get(t.name) == null) return null;
    const n = t.rows.items.len;
    if (n == 0 or n > 2_000_000) return null;
    var buf: [256]u8 = undefined;
    const key = std.fmt.bufPrint(&buf, "{s}\t{d}", .{ t.name, ci }) catch return null;
    if (self.temp_counts.getPtr(key)) |e| return e;
    var m = std.AutoHashMap(i64, u32).init(self.gpa);
    var ri: usize = 0;
    while (ri < n) : (ri += 1) {
        const v = t.rows.items[ri][ci];
        const k: i64 = switch (v) {
            .int => |x| x,
            .boolean => |b| @intFromBool(b),
            .float => |f| if (std.math.isNan(f)) continue else engine_mod.f64Key(f),
            else => continue,
        };
        const gop = m.getOrPut(k) catch {
            m.deinit();
            return null;
        };
        if (!gop.found_existing) {
            if (m.count() > 1_000_000) {
                m.deinit();
                return null;
            }
            gop.value_ptr.* = 0;
        }
        gop.value_ptr.* += 1;
    }
    const owned = self.gpa.dupe(u8, key) catch {
        m.deinit();
        return null;
    };
    self.temp_counts.put(owned, .{ .map = m }) catch {
        self.gpa.free(owned);
        m.deinit();
        return null;
    };
    return self.temp_counts.getPtr(owned);
}
pub fn switchedKeyDist(self: *Engine, t: *Table, kd: engine_mod.KeyDist, c_anchor: usize, c_new: usize) ?engine_mod.KeyDist {
    if (c_anchor >= t.cols.len or c_new >= t.cols.len) return null;
    const ct = self.findColumnar(t.name) orelse return null;
    if (c_anchor >= ct.data.len or c_new >= ct.data.len) return null;
    _ = self.ensureColStatQuick(t, c_new);
    if (c_new >= t.stats.len or t.stats[c_new].ndv == 0) return null;
    var counts = self.encValueCounts(ct, c_anchor) orelse return null;
    defer counts.deinit();
    const n = ct.nrows;
    if (n == 0) return null;
    const res_per_val = if (kd.res_ndv > 0) kd.res_rows / kd.res_ndv else 0;
    var weights = std.AutoHashMap(i64, f64).init(self.gpa);
    defer weights.deinit();
    var exact_done = false;
    if (std.c.getenv("ZHDB_FAN_SAMPLE") == null and n <= 8_000_000 and c_anchor < ct.enc.len and c_new < ct.enc.len and ct.enc[c_anchor] != null and ct.enc[c_new] != null) {
        const ea = ct.enc[c_anchor].?;
        const en = ct.enc[c_new].?;
        if (ea.ids.len >= n and en.ids.len >= n and ea.counts.len == ea.first.len and en.counts.len == en.first.len) {
            const fans = self.gpa.alloc(f64, ea.first.len) catch null;
            if (fans) |fo| {
                defer self.gpa.free(fo);
                for (ea.first, 0..) |row, id| {
                    const val = engine_mod.numericKeyAt(ct, c_anchor, row) orelse {
                        fo[id] = 0;
                        continue;
                    };
                    const base = @as(f64, @floatFromInt(ea.counts[id]));
                    var kcnt: f64 = res_per_val;
                    for (kd.vals[0..kd.n]) |e| {
                        if (e.v == val) {
                            kcnt = e.c;
                            break;
                        }
                    }
                    fo[id] = if (base > 0) kcnt / base else 0;
                }
                var ri: usize = 0;
                while (ri < n) : (ri += 1) {
                    if (ct.isDeleted(ri) or ct.isNull(c_anchor, ri) or ct.isNull(c_new, ri)) continue;
                    const ia = ea.ids[ri];
                    const inw = en.ids[ri];
                    if (ia < 0 or inw < 0) continue;
                    const aie: usize = @intCast(ia);
                    const nie: usize = @intCast(inw);
                    if (aie >= fo.len or nie >= en.first.len) continue;
                    const w = fo[aie];
                    if (w <= 0) continue;
                    const val = engine_mod.numericKeyAt(ct, c_new, en.first[nie]) orelse continue;
                    const gop = weights.getOrPut(val) catch continue;
                    if (!gop.found_existing) gop.value_ptr.* = 0;
                    gop.value_ptr.* += w;
                }
                exact_done = true;
            }
        }
    }
    if (!exact_done) {
        var step: usize = if (n <= 262_144) 1 else @max(1, n / 20000);
        if (step > 1 and step % 2 == 0) step += 1;
        var ri: usize = 0;
        while (ri < n) : (ri += step) {
            if (ct.isDeleted(ri) or ct.isNull(c_anchor, ri) or ct.isNull(c_new, ri)) continue;
            const va = engine_mod.numericKeyAt(ct, c_anchor, ri) orelse continue;
            const vn = engine_mod.numericKeyAt(ct, c_new, ri) orelse continue;
            const tcnt = counts.get(va) orelse continue;
            if (tcnt <= 0) continue;
            var kcnt: f64 = 0;
            var found = false;
            for (kd.vals[0..kd.n]) |e| {
                if (e.v == va) {
                    kcnt = e.c;
                    found = true;
                    break;
                }
            }
            if (!found) kcnt = res_per_val;
            const w = (kcnt / tcnt) * (if (step > 1) @as(f64, @floatFromInt(step)) else 1.0);
            if (w <= 0) continue;
            const gop = weights.getOrPut(vn) catch continue;
            if (!gop.found_existing) gop.value_ptr.* = 0;
            gop.value_ptr.* += w;
        }
    }
    if (weights.count() == 0) return null;
    var out = engine_mod.KeyDist{};
    out.is_float = t.cols[c_new].ty == .float;
    out.min = t.stats[c_new].min;
    out.max = t.stats[c_new].max;
    out.rows = kd.rows;
    out.scaled = true;
    out.members[0] = .{ .t = t.name, .c = c_new };
    out.nm = 1;
    var total_w: f64 = 0;
    var it = weights.iterator();
    while (it.next()) |e| {
        total_w += e.value_ptr.*;
        pushKeyCand(&out, "", e.key_ptr.*, e.value_ptr.*);
    }
    if (total_w <= 0) return null;
    var explicit_sum: f64 = 0;
    for (out.vals[0..out.n]) |e| explicit_sum += e.c;
    out.res_rows = @max(kd.rows - explicit_sum, 0.0);
    out.res_ndv = @max(@as(f64, @floatFromInt(t.stats[c_new].ndv)) - @as(f64, @floatFromInt(out.n)), 1.0);
    out.valid = true;
    return out;
}
pub fn baseKeyDist(self: *Engine, tname: []const u8, ci: usize, sel: f64) engine_mod.KeyDist {
    var d = engine_mod.KeyDist{};
    const t = self.find(tname) orelse return d;
    if (ci >= t.cols.len) return d;
    const is_str = t.cols[ci].ty == .text or t.cols[ci].ty == .date or t.cols[ci].ty == .timestamp;
    if (!is_str) switch (t.cols[ci].ty) {
        .int, .boolean, .float => {},
        else => return d,
    };
    _ = self.ensureColStatQuick(t, ci);
    if (ci >= t.stats.len or t.stats[ci].ndv == 0) return d;
    const st = t.stats[ci];
    const rows = @as(f64, @floatFromInt(t.rows.items.len)) * std.math.clamp(sel, 0.0, 1.0);
    if (rows <= 0) return d;
    d.rows = rows;
    d.is_str = is_str;
    d.is_float = t.cols[ci].ty == .float;
    d.members[0] = .{ .t = tname, .c = ci };
    d.nm = 1;
    if (!is_str) {
        d.min = st.min;
        d.max = st.max;
        var mass: f64 = 0;
        for (st.mcv) |e| {
            if (d.n < d.vals.len) {
                d.vals[d.n] = .{ .v = e.v, .c = e.freq * rows };
                d.n += 1;
            }
            mass += e.freq;
        }
        d.res_rows = @max(rows * (1.0 - @min(mass, 1.0)), 0.0);
        d.res_ndv = @max(@as(f64, @floatFromInt(st.ndv)) - @as(f64, @floatFromInt(st.mcv.len)), 1.0);
        d.valid = true;
        return d;
    }
    var any_val: []const u8 = &.{};
    var smin: []const u8 = st.min_str;
    var smax: []const u8 = st.max_str;
    if (st.dict.len > 0) {
        const scale: f64 = if (st.dict_sampled and st.dict_sample_rows > 0)
            @as(f64, @floatFromInt(t.rows.items.len)) / @as(f64, @floatFromInt(st.dict_sample_rows))
        else
            1.0;
        for (st.dict) |e| {
            const c = @as(f64, @floatFromInt(e.count)) * scale * std.math.clamp(sel, 0.0, 1.0);
            if (c <= 0) continue;
            if (any_val.len == 0) any_val = e.s;
            if (smin.len == 0 or std.mem.order(u8, e.s, smin) == .lt) smin = e.s;
            if (smax.len == 0 or std.mem.order(u8, e.s, smax) == .gt) smax = e.s;
            pushKeyCand(&d, e.s, 0, c);
        }
    } else {
        for (st.mcv_str) |e| {
            const c = e.freq * rows;
            if (c <= 0) continue;
            if (any_val.len == 0) any_val = e.s;
            if (smin.len == 0 or std.mem.order(u8, e.s, smin) == .lt) smin = e.s;
            if (smax.len == 0 or std.mem.order(u8, e.s, smax) == .gt) smax = e.s;
            pushKeyCand(&d, e.s, 0, c);
        }
    }
    if (d.n == 0) return d;
    if (smin.len == 0) smin = any_val;
    if (smax.len == 0) smax = any_val;
    d.kmin = engine_mod.distStrKey(smin);
    d.kmax = engine_mod.distStrKey(smax);
    var kept: f64 = 0;
    for (d.vals[0..d.n]) |e| kept += e.c;
    d.res_rows = @max(rows - kept, 0.0);
    d.res_ndv = @max(@as(f64, @floatFromInt(st.ndv)) - @as(f64, @floatFromInt(d.n)), 1.0);
    d.valid = true;
    return d;
}
pub fn estimateJoinPairs(self: *Engine, lt: *Table, lc: usize, rt: *Table, rc: usize) ?f64 {
    const lrows = lt.rows.items.len;
    const rrows = rt.rows.items.len;
    if (lrows == 0 or rrows == 0) return null;
    if (lc >= lt.cols.len or rc >= rt.cols.len) return null;
    _ = self.ensureColStatQuick(lt, lc);
    _ = self.ensureColStatQuick(rt, rc);
    if (lc >= lt.stats.len or rc >= rt.stats.len) return null;
    const lst = lt.stats[lc];
    const rst = rt.stats[rc];
    if (lst.ndv == 0 or rst.ndv == 0) return null;
    const l_is_str = lt.cols[lc].ty == .text or lt.cols[lc].ty == .date or lt.cols[lc].ty == .timestamp;
    const r_is_str = rt.cols[rc].ty == .text or rt.cols[rc].ty == .date or rt.cols[rc].ty == .timestamp;
    if (l_is_str != r_is_str) return null;
    if (l_is_str and r_is_str and lst.dict_sampled and rst.dict_sampled and
        Engine.colStatFullScan(lst, lt) and Engine.colStatFullScan(rst, rt))
    {
        const sa = Engine.statScale(lst, lt);
        const sb = Engine.statScale(rst, rt);
        if (self.cdfPairs(lst, rst, null, null, sa, sb)) |pairs| {
            if (std.c.getenv("ZHDB_EXPLAIN") != null) std.debug.print("[plan] join cdf-exact-unfiltered pairs={d:.0} scale={d:.2}/{d:.2}\n", .{ pairs, sa, sb });
            return pairs;
        }
    }
    if (l_is_str and lst.dict.len > 0 and rst.dict.len > 0 and !lst.dict_sampled and !rst.dict_sampled) {
        var pairs: f64 = 0;
        var map = std.StringHashMap(u32).init(self.gpa);
        defer map.deinit();
        if (lst.dict.len <= rst.dict.len) {
            for (rst.dict) |e| map.put(e.s, e.count) catch return null;
            for (lst.dict) |a| {
                if (map.get(a.s)) |cr| {
                    pairs += @as(f64, @floatFromInt(a.count)) * @as(f64, @floatFromInt(cr));
                }
            }
        } else {
            for (lst.dict) |e| map.put(e.s, e.count) catch return null;
            for (rst.dict) |a| {
                if (map.get(a.s)) |cl| {
                    pairs += @as(f64, @floatFromInt(a.count)) * @as(f64, @floatFromInt(cl));
                }
            }
        }
        if (std.c.getenv("ZHDB_EXPLAIN") != null) {
            std.debug.print("[plan] join dict-exact ldict={d} rdict={d} -> {d:.0}\n", .{
                lst.dict.len,
                rst.dict.len,
                pairs,
            });
        }
        return pairs;
    }
    if (!l_is_str and !r_is_str) {
        const lct0 = self.findColumnar(lt.name);
        const rct0 = self.findColumnar(rt.name);
        if (lct0 != null and rct0 != null) {
            if (self.exactCountsCached(lt.name, lct0.?, lc)) |lm| {
                if (self.exactCountsCached(rt.name, rct0.?, rc)) |rm| {
                    var pairs: f64 = 0;
                    if (lm.map.count() <= rm.map.count()) {
                        var it = lm.map.iterator();
                        while (it.next()) |e| {
                            const cr = rm.map.get(e.key_ptr.*) orelse continue;
                            pairs += @as(f64, @floatFromInt(e.value_ptr.*)) * @as(f64, @floatFromInt(cr));
                        }
                    } else {
                        var it = rm.map.iterator();
                        while (it.next()) |e| {
                            const cl = lm.map.get(e.key_ptr.*) orelse continue;
                            pairs += @as(f64, @floatFromInt(e.value_ptr.*)) * @as(f64, @floatFromInt(cl));
                        }
                    }
                    if (std.c.getenv("ZHDB_EXPLAIN") != null) {
                        std.debug.print("[plan] join val-exact {s}.c{d} x {s}.c{d} -> {d:.0}\n", .{
                            lt.name,
                            lc,
                            rt.name,
                            rc,
                            pairs,
                        });
                    }
                    return pairs;
                }
            }
        }
    }
    if (!l_is_str and !r_is_str and std.c.getenv("ZHDB_NO_TEMP_EXACT") == null) {
        const lt_temp = self.tempTables().get(lt.name) != null;
        const rt_temp = self.tempTables().get(rt.name) != null;
        if (lt_temp != rt_temp) {
            const tt = if (lt_temp) lt else rt;
            const tc = if (lt_temp) lc else rc;
            const bt = if (lt_temp) rt else lt;
            const bc = if (lt_temp) rc else lc;
            if (self.exactTempCounts(tt, tc)) |tm| {
                if (self.findColumnar(bt.name)) |bct| {
                    if (bc < bct.enc.len and bct.enc[bc] != null) {
                        if (self.encValueCounts(bct, bc)) |bm0| {
                            var bm = bm0;
                            defer bm.deinit();
                            var pairs: f64 = 0;
                            if (tm.map.count() <= bm.count()) {
                                var it = tm.map.iterator();
                                while (it.next()) |e| {
                                    const cb = bm.get(e.key_ptr.*) orelse continue;
                                    pairs += @as(f64, @floatFromInt(e.value_ptr.*)) * cb;
                                }
                            } else {
                                var it = bm.iterator();
                                while (it.next()) |e| {
                                    const ct2 = tm.map.get(e.key_ptr.*) orelse continue;
                                    pairs += @as(f64, @floatFromInt(ct2)) * e.value_ptr.*;
                                }
                            }
                            if (std.c.getenv("ZHDB_EXPLAIN") != null) {
                                std.debug.print("[plan] join temp-exact temp={s}.c{d} base={s}.c{d} -> {d:.0}\n", .{
                                    tt.name,
                                    tc,
                                    bt.name,
                                    bc,
                                    pairs,
                                });
                            }
                            return pairs;
                        }
                    }
                }
            }
        }
    }
    if (!l_is_str and !r_is_str) {
        if (self.findColumnar(lt.name)) |lct| {
            if (self.findColumnar(rt.name)) |rct| {
                if (lc < lct.enc.len and rc < rct.enc.len and lct.enc[lc] != null and rct.enc[rc] != null) {
                    const le = lct.enc[lc].?;
                    const re = rct.enc[rc].?;
                    if (le.counts.len == le.first.len and re.counts.len == re.first.len and le.first.len > 0 and re.first.len > 0) {
                        var pairs: f64 = 0;
                        if (le.first.len <= re.first.len) {
                            var map = std.AutoHashMap(i64, u32).init(self.gpa);
                            defer map.deinit();
                            for (re.first, 0..) |row, id| {
                                const val = engine_mod.numericKeyAt(rct, rc, row) orelse return null;
                                map.put(val, re.counts[id]) catch return null;
                            }
                            for (le.first, 0..) |row, id| {
                                const val = engine_mod.numericKeyAt(lct, lc, row) orelse return null;
                                if (map.get(val)) |cr| {
                                    pairs += @as(f64, @floatFromInt(le.counts[id])) * @as(f64, @floatFromInt(cr));
                                }
                            }
                        } else {
                            var map = std.AutoHashMap(i64, u32).init(self.gpa);
                            defer map.deinit();
                            for (le.first, 0..) |row, id| {
                                const val = engine_mod.numericKeyAt(lct, lc, row) orelse return null;
                                map.put(val, le.counts[id]) catch return null;
                            }
                            for (re.first, 0..) |row, id| {
                                const val = engine_mod.numericKeyAt(rct, rc, row) orelse return null;
                                if (map.get(val)) |cl| {
                                    pairs += @as(f64, @floatFromInt(cl)) * @as(f64, @floatFromInt(re.counts[id]));
                                }
                            }
                        }
                        if (std.c.getenv("ZHDB_EXPLAIN") != null) {
                            std.debug.print("[plan] join enc-exact lndv={d} rndv={d} -> {d:.0}\n", .{
                                le.first.len,
                                re.first.len,
                                pairs,
                            });
                        }
                        return pairs;
                    }
                }
            }
        }
        if (lt.cols[lc].ty == .float and rt.cols[rc].ty == .float) {
            if (self.findColumnar(lt.name)) |lct| {
                if (self.findColumnar(rt.name)) |rct| {
                    if (self.floatKeyCounts(lt.name, lct, lc)) |lm| {
                        if (self.floatKeyCounts(rt.name, rct, rc)) |rm| {
                            var pairs: f64 = 0;
                            if (lm.map.count() <= rm.map.count()) {
                                var it = lm.map.iterator();
                                while (it.next()) |e2| {
                                    if (rm.map.get(e2.key_ptr.*)) |cr| {
                                        pairs += @as(f64, @floatFromInt(e2.value_ptr.*)) * @as(f64, @floatFromInt(cr));
                                    }
                                }
                            } else {
                                var it = rm.map.iterator();
                                while (it.next()) |e2| {
                                    if (lm.map.get(e2.key_ptr.*)) |cl| {
                                        pairs += @as(f64, @floatFromInt(e2.value_ptr.*)) * @as(f64, @floatFromInt(cl));
                                    }
                                }
                            }
                            if (std.c.getenv("ZHDB_EXPLAIN") != null) {
                                std.debug.print("[plan] join fenc-exact lndv={d} rndv={d} -> {d:.0}\n", .{
                                    lm.map.count(),
                                    rm.map.count(),
                                    pairs,
                                });
                            }
                            return pairs;
                        }
                    }
                }
            }
        }
    }
    const n_mcv_l: f64 = if (l_is_str) @floatFromInt(lst.mcv_str.len) else @floatFromInt(lst.mcv.len);
    const n_mcv_r: f64 = if (r_is_str) @floatFromInt(rst.mcv_str.len) else @floatFromInt(rst.mcv.len);
    const rest_l = @max(1.0 - (if (l_is_str) lst.mcv_str_mass else lst.mcv_mass), 0.0);
    const rest_r = @max(1.0 - (if (r_is_str) rst.mcv_str_mass else rst.mcv_mass), 0.0);
    const rest_ndv_l = @max(@as(f64, @floatFromInt(lst.ndv)) - n_mcv_l, 1.0);
    const rest_ndv_r = @max(@as(f64, @floatFromInt(rst.ndv)) - n_mcv_r, 1.0);
    if (l_is_str and lst.dict.len > 0 and rst.dict.len > 0 and (lst.dict_sampled or rst.dict_sampled) and std.c.getenv("ZHDB_NO_SAMP_DICT") == null) {
        const lrows_f: f64 = @floatFromInt(lt.rows.items.len);
        const rrows_f: f64 = @floatFromInt(rt.rows.items.len);
        const lscale: f64 = if (lst.dict_sampled and lst.dict_sample_rows > 0)
            lrows_f / @as(f64, @floatFromInt(lst.dict_sample_rows))
        else
            1.0;
        const rscale: f64 = if (rst.dict_sampled and rst.dict_sample_rows > 0) rrows_f / @as(f64, @floatFromInt(rst.dict_sample_rows)) else 1.0;
        const lrest_ndv = @max(@as(f64, @floatFromInt(lst.ndv)) - @as(f64, @floatFromInt(lst.dict.len)), 1.0);
        const rrest_ndv = @max(@as(f64, @floatFromInt(rst.ndv)) - @as(f64, @floatFromInt(rst.dict.len)), 1.0);
        var lkept: f64 = 0;
        for (lst.dict) |e| lkept += @as(f64, @floatFromInt(e.count)) * lscale;
        var rkept: f64 = 0;
        for (rst.dict) |e| rkept += @as(f64, @floatFromInt(e.count)) * rscale;
        const lres = @max(lrows_f - lkept, 0.0);
        const rres = @max(rrows_f - rkept, 0.0);
        var rmap = std.StringHashMap(f64).init(self.gpa);
        defer rmap.deinit();
        rmap.ensureTotalCapacity(@intCast(rst.dict.len)) catch return null;
        for (rst.dict) |e| {
            rmap.put(e.s, @as(f64, @floatFromInt(e.count)) * rscale) catch return null;
        }
        var pairs: f64 = 0;
        for (lst.dict) |a| {
            const ca = @as(f64, @floatFromInt(a.count)) * lscale;
            if (ca <= 0) continue;
            const cr = rmap.get(a.s) orelse blk: {
                if (rres <= 0) break :blk @as(f64, 0);
                if (rst.min_str.len > 0 and (std.mem.order(u8, a.s, rst.min_str) == .lt or std.mem.order(u8, a.s, rst.max_str) == .gt)) break :blk @as(f64, 0);
                break :blk rres / rrest_ndv;
            };
            pairs += ca * cr;
        }
        var lmap = std.StringHashMap(void).init(self.gpa);
        defer lmap.deinit();
        lmap.ensureTotalCapacity(@intCast(lst.dict.len)) catch return null;
        for (lst.dict) |a| lmap.put(a.s, {}) catch return null;
        for (rst.dict) |a| {
            if (lmap.contains(a.s)) continue;
            if (lres <= 0) continue;
            if (lst.min_str.len > 0 and (std.mem.order(u8, a.s, lst.min_str) == .lt or
                std.mem.order(u8, a.s, lst.max_str) == .gt)) continue;
            const cr = @as(f64, @floatFromInt(a.count)) * rscale;
            pairs += (lres / lrest_ndv) * cr;
        }
        var domain: f64 = 1.0;
        if (lst.min_str.len > 0 and rst.min_str.len > 0) {
            const llo = @as(f64, @floatFromInt(engine_mod.distStrKey(lst.min_str)));
            const lhi = @as(f64, @floatFromInt(engine_mod.distStrKey(lst.max_str)));
            const rlo = @as(f64, @floatFromInt(engine_mod.distStrKey(rst.min_str)));
            const rhi = @as(f64, @floatFromInt(engine_mod.distStrKey(rst.max_str)));
            const sl = lhi - llo + 1.0;
            const sr = rhi - rlo + 1.0;
            const ov = @max(@min(lhi, rhi) - @max(llo, rlo) + 1.0, 0.0);
            domain = @min(ov / @max(@min(sl, sr), 1.0), 1.0);
        }
        pairs += domain * lres * rres / @max(lrest_ndv, rrest_ndv);
        if (std.c.getenv("ZHDB_EXPLAIN") != null) {
            std.debug.print("[plan] join samp-dict ldict={d} rdict={d} lscale={d:.2} rscale={d:.2} res={d:.0}/{d:.0} -> {d:.0}\n", .{
                lst.dict.len,
                rst.dict.len,
                lscale,
                rscale,
                lres,
                rres,
                pairs,
            });
        }
        return pairs;
    }
    var mcv_sel: f64 = 0;
    if (!l_is_str) {
        for (lst.mcv) |a| {
            var matched = false;
            for (rst.mcv) |b| {
                if (a.v == b.v) {
                    mcv_sel += a.freq * b.freq;
                    matched = true;
                    break;
                }
            }
            if (!matched and a.v >= rst.min and a.v <= rst.max) mcv_sel += a.freq * rest_r / rest_ndv_r;
        }
        for (rst.mcv) |b| {
            var matched = false;
            for (lst.mcv) |a| {
                if (a.v == b.v) {
                    matched = true;
                    break;
                }
            }
            if (!matched and b.v >= lst.min and b.v <= lst.max) mcv_sel += b.freq * rest_l / rest_ndv_l;
        }
    } else {
        for (lst.mcv_str) |a| {
            var matched = false;
            for (rst.mcv_str) |b| {
                if (std.mem.eql(u8, a.s, b.s)) {
                    mcv_sel += a.freq * b.freq;
                    matched = true;
                    break;
                }
            }
            if (!matched and rst.min_str.len > 0 and rst.max_str.len > 0 and
                std.mem.order(u8, a.s, rst.min_str) != .lt and std.mem.order(u8, a.s, rst.max_str) != .gt)
            {
                mcv_sel += a.freq * rest_r / rest_ndv_r;
            }
        }
        for (rst.mcv_str) |b| {
            var matched = false;
            for (lst.mcv_str) |a| {
                if (std.mem.eql(u8, a.s, b.s)) {
                    matched = true;
                    break;
                }
            }
            if (!matched and lst.min_str.len > 0 and lst.max_str.len > 0 and std.mem.order(u8, b.s, lst.min_str) != .lt and
                std.mem.order(u8, b.s, lst.max_str) != .gt)
            {
                mcv_sel += b.freq * rest_l / rest_ndv_l;
            }
        }
    }
    var domain: f64 = 1.0;
    if (!l_is_str) {
        const isf = lt.cols[lc].ty == .float or rt.cols[rc].ty == .float;
        const llo = if (isf) engine_mod.f64FromKey(lst.min) else @as(f64, @floatFromInt(lst.min));
        const lhi = if (isf) engine_mod.f64FromKey(lst.max) else @as(f64, @floatFromInt(lst.max));
        const rlo = if (isf) engine_mod.f64FromKey(rst.min) else @as(f64, @floatFromInt(rst.min));
        const rhi = if (isf) engine_mod.f64FromKey(rst.max) else @as(f64, @floatFromInt(rst.max));
        const sl = @max(lhi - llo + 1.0, 1.0);
        const sr = @max(rhi - rlo + 1.0, 1.0);
        const ovl = @max(@min(lhi, rhi) - @max(llo, rlo) + 1.0, 0.0);
        if (ovl <= 0) {
            domain = 0.0;
        } else {
            const lndv = @as(f64, @floatFromInt(lst.ndv));
            const rndv = @as(f64, @floatFromInt(rst.ndv));
            const dl = lndv / sl;
            const dr = rndv / sr;
            const common = @min(ovl * @max(dl, dr), @min(lndv, rndv));
            domain = common / @max(@min(lndv, rndv), 1.0);
        }
    } else if (lst.min_str.len > 0 and rst.min_str.len > 0) {
        const llo = @as(f64, @floatFromInt(engine_mod.distStrKey(lst.min_str)));
        const lhi = @as(f64, @floatFromInt(engine_mod.distStrKey(lst.max_str)));
        const rlo = @as(f64, @floatFromInt(engine_mod.distStrKey(rst.min_str)));
        const rhi = @as(f64, @floatFromInt(engine_mod.distStrKey(rst.max_str)));
        const sl = lhi - llo + 1.0;
        const sr = rhi - rlo + 1.0;
        const ov = @max(@min(lhi, rhi) - @max(llo, rlo) + 1.0, 0.0);
        domain = @min(ov / @max(@min(sl, sr), 1.0), 1.0);
    }
    const sel = mcv_sel + domain * rest_l * rest_r / @max(rest_ndv_l, rest_ndv_r);
    const pairs = @as(f64, @floatFromInt(lrows)) * @as(f64, @floatFromInt(rrows)) * sel;
    if (std.c.getenv("ZHDB_EXPLAIN") != null) {
        std.debug.print("[plan] join pairs lrows={d} rrows={d} ndv={d}/{d} mcv={d:.6} rest={d:.4}/{d:.4} rndv={d:.0}/{d:.0} domain={d:.3} -> {d:.0}\n", .{
            lrows,
            rrows,
            lst.ndv,
            rst.ndv,
            mcv_sel,
            rest_l,
            rest_r,
            rest_ndv_l,
            rest_ndv_r,
            domain,
            pairs,
        });
    }
    return pairs;
}
pub fn computeTempStats(self: *Engine, t: *Table) void {
    const n = t.rows.items.len;
    if (n == 0) return;
    if (t.stats.len != t.cols.len) {
        const grown = self.gpa.alloc(engine_mod.ColStat, t.cols.len) catch return;
        @memset(grown, .{});
        const k = @min(t.stats.len, grown.len);
        @memcpy(grown[0..k], t.stats[0..k]);
        if (t.stats.len > 0) self.gpa.free(t.stats);
        t.stats = grown;
    }
    var step: usize = if (n <= 262_144) 1 else @max(1, n / 20000);
    if (step > 1 and step % 2 == 0) step += 1;
    const samp_f_of = struct {
        fn f(nn: usize, sampled: u32) f64 {
            const n_f: f64 = @floatFromInt(nn);
            const s_f: f64 = @floatFromInt(sampled);
            return if (s_f > 0) n_f / s_f else 1.0;
        }
    }.f;
    for (t.cols, 0..) |c, ci| {
        const is_str = c.ty == .text or c.ty == .date or c.ty == .timestamp;
        if (!is_str) switch (c.ty) {
            .int, .boolean, .float => {},
            else => continue,
        };
        if (!is_str) {
            var st = engine_mod.ColStat{};
            var counts = std.AutoHashMap(i64, u32).init(self.gpa);
            defer counts.deinit();
            var sampled: u32 = 0;
            st.min = std.math.maxInt(i64);
            st.max = std.math.minInt(i64);
            var ri: usize = 0;
            while (ri < n) : (ri += step) {
                const v = t.rows.items[ri][ci];
                const x: i64 = switch (v) {
                    .int => |iv| iv,
                    .boolean => |b| @intFromBool(b),
                    .float => |f| if (std.math.isNan(f)) continue else engine_mod.f64Key(f),
                    else => continue,
                };
                const gop = counts.getOrPut(x) catch continue;
                if (!gop.found_existing) gop.value_ptr.* = 0;
                gop.value_ptr.* += 1;
                st.min = @min(st.min, x);
                st.max = @max(st.max, x);
                sampled += 1;
            }
            if (sampled == 0) continue;
            if (st.min > st.max) {
                st.min = 0;
                st.max = 0;
            }
            const d: f64 = @floatFromInt(counts.count());
            var ones: u64 = 0;
            var cit = counts.valueIterator();
            while (cit.next()) |cv| {
                if (cv.* == 1) ones += 1;
            }
            const n_f: f64 = @floatFromInt(n);
            const samp_f: f64 = @floatFromInt(sampled);
            st.ndv = if (sampled >= n) counts.count() else @intFromFloat(@max(d + @as(f64, @floatFromInt(ones)) * (n_f / samp_f - 1.0), d));
            var entries = std.ArrayList(engine_mod.McvEntry).empty;
            defer entries.deinit(self.gpa);
            var it2 = counts.iterator();
            const tot: f64 = @floatFromInt(sampled);
            while (it2.next()) |e| {
                if (e.value_ptr.* < 2) continue;
                entries.append(self.gpa, .{ .v = e.key_ptr.*, .freq = @as(f64, @floatFromInt(e.value_ptr.*)) / tot }) catch {};
            }
            std.mem.sort(engine_mod.McvEntry, entries.items, {}, struct {
                fn gt(_: void, a: engine_mod.McvEntry, b: engine_mod.McvEntry) bool {
                    return a.freq > b.freq;
                }
            }.gt);
            const take = @min(entries.items.len, 16);
            if (take > 0) {
                if (self.gpa.alloc(engine_mod.McvEntry, take)) |m| {
                    @memcpy(m, entries.items[0..take]);
                    st.mcv = m;
                    for (m) |e2| st.mcv_mass += e2.freq;
                    st.mcv_mass = @min(st.mcv_mass, 1.0);
                } else |_| {}
            }
            t.stats[ci] = st;
            continue;
        }
        var st = engine_mod.ColStat{};
        var counts = std.StringHashMap(u32).init(self.gpa);
        defer counts.deinit();
        var sampled: u32 = 0;
        var smin: []const u8 = &.{};
        var smax: []const u8 = &.{};
        var ri: usize = 0;
        while (ri < n) : (ri += step) {
            const v = t.rows.items[ri][ci];
            const s2 = switch (v) {
                .text => |x| x,
                else => continue,
            };
            const gop = counts.getOrPut(s2) catch continue;
            if (!gop.found_existing) gop.value_ptr.* = 0;
            gop.value_ptr.* += 1;
            if (smin.len == 0 or std.mem.order(u8, s2, smin) == .lt) smin = s2;
            if (smax.len == 0 or std.mem.order(u8, s2, smax) == .gt) smax = s2;
            sampled += 1;
        }
        if (sampled == 0) continue;
        var ones: u64 = 0;
        var cit = counts.valueIterator();
        while (cit.next()) |cv| {
            if (cv.* == 1) ones += 1;
        }
        const d: f64 = @floatFromInt(counts.count());
        const scale = samp_f_of(n, sampled);
        st.ndv = if (sampled >= n) counts.count() else @intFromFloat(@max(d + @as(f64, @floatFromInt(ones)) * (scale - 1.0), d));
        st.min_str = self.gpa.dupe(u8, smin) catch &.{};
        st.max_str = self.gpa.dupe(u8, smax) catch &.{};
        var entries = std.ArrayList(engine_mod.McvStr).empty;
        defer {
            for (entries.items) |e3| self.gpa.free(e3.s);
            entries.deinit(self.gpa);
        }
        var it2 = counts.iterator();
        const tot: f64 = @floatFromInt(sampled);
        while (it2.next()) |e| {
            if (e.value_ptr.* < 2) continue;
            const dup = self.gpa.dupe(u8, e.key_ptr.*) catch continue;
            entries.append(self.gpa, .{ .s = dup, .freq = @as(f64, @floatFromInt(e.value_ptr.*)) / tot }) catch {
                self.gpa.free(dup);
            };
        }
        std.mem.sort(engine_mod.McvStr, entries.items, {}, struct {
            fn gt(_: void, a: engine_mod.McvStr, b: engine_mod.McvStr) bool {
                return a.freq > b.freq;
            }
        }.gt);
        const take = @min(entries.items.len, 16);
        if (take > 0) {
            if (self.gpa.alloc(engine_mod.McvStr, take)) |m| {
                @memcpy(m, entries.items[0..take]);
                for (entries.items[0..take]) |*e4| e4.s = &.{};
                st.mcv_str = m;
                for (m) |e2| st.mcv_str_mass += e2.freq;
                st.mcv_str_mass = @min(st.mcv_str_mass, 1.0);
            } else |_| {}
        }
        {
            var dentries = std.ArrayList(engine_mod.DictEntry).empty;
            var dit = counts.iterator();
            while (dit.next()) |e| {
                if (e.value_ptr.* < 2) continue;
                const dup = self.gpa.dupe(u8, e.key_ptr.*) catch continue;
                dentries.append(self.gpa, .{ .s = dup, .count = e.value_ptr.* }) catch {
                    self.gpa.free(dup);
                    continue;
                };
            }
            std.mem.sort(engine_mod.DictEntry, dentries.items, {}, struct {
                fn gt(_: void, a: engine_mod.DictEntry, b: engine_mod.DictEntry) bool {
                    return a.count > b.count;
                }
            }.gt);
            const dtake = @min(dentries.items.len, 512);
            for (dentries.items[dtake..]) |e5| self.gpa.free(e5.s);
            if (dtake > 0) {
                if (self.gpa.alloc(engine_mod.DictEntry, dtake)) |dm| {
                    @memcpy(dm, dentries.items[0..dtake]);
                    st.dict = dm;
                    st.dict_sampled = sampled < n or dtake < counts.count();
                    st.dict_sample_rows = sampled;
                } else |_| {
                    for (dentries.items[0..dtake]) |e5| self.gpa.free(e5.s);
                }
            }
            dentries.deinit(self.gpa);
        }
        t.stats[ci] = st;
    }
}
pub fn qualifierOf(e: *sql.Expr) ?[]const u8 {
    const n: []const u8 = switch (e.*) {
        .column => |x| x,
        .column_idx => |c| c.name,
        else => return null,
    };
    if (std.mem.lastIndexOfScalar(u8, n, '.')) |dot| return n[0..dot];
    return null;
}
pub fn keyColFor(t: *Table, e: *sql.Expr, tname: []const u8) ?usize {
    if (qualifierOf(e)) |q| {
        if (!std.ascii.eqlIgnoreCase(q, tname)) return null;
    }
    return engine_mod.keyCol(t, e);
}
pub fn colExprName(e: *sql.Expr) ?[]const u8 {
    return switch (e.*) {
        .column => |n| n,
        .column_idx => |c| c.name,
        else => null,
    };
}
pub fn fusedSpecOfCall(specs: []const Engine.FusedSpec, c: sql.Call) ?usize {
    for (specs, 0..) |sp, i| {
        if (!std.ascii.eqlIgnoreCase(sp.name, c.name)) continue;
        if (sp.expr != null and c.args.len == 1 and sp.expr.? != c.args[0]) {
            const a = colExprName(sp.expr.?) orelse continue;
            const b = colExprName(c.args[0]) orelse continue;
            if (!std.ascii.eqlIgnoreCase(a, b)) continue;
        }
        return i;
    }
    return null;
}
pub fn fusedAggValue(sp: Engine.FusedSpec, g: anytype, si: usize) f64 {
    return switch (sp.kind) {
        1 => @floatFromInt(g.counts[si]),
        2 => @floatFromInt(g.sums[si]),
        3 => @floatFromInt(g.mins[si]),
        4 => @floatFromInt(g.maxs[si]),
        else => if (g.counts[si] > 0) @as(f64, @floatFromInt(g.sums[si])) / @as(f64, @floatFromInt(g.counts[si])) else 0,
    };
}
pub fn fusedLiteral(e: *sql.Expr) ?f64 {
    return switch (e.*) {
        .int => |v| @floatFromInt(v),
        .float => |v| v,
        else => null,
    };
}
pub fn fusedHavingOk(specs: []const Engine.FusedSpec, g: anytype, e: *sql.Expr) ?bool {
    switch (e.*) {
        .binary => |b| {
            if (b.op == .and_op) {
                const l = fusedHavingOk(specs, g, b.lhs) orelse return null;
                if (!l) return false;
                return fusedHavingOk(specs, g, b.rhs);
            }
            if (b.op == .or_op) {
                const l = fusedHavingOk(specs, g, b.lhs) orelse return null;
                if (l) return true;
                return fusedHavingOk(specs, g, b.rhs);
            }
            var call_idx: ?usize = null;
            var lit: ?f64 = null;
            var flip = false;
            if (b.lhs.* == .call) {
                call_idx = fusedSpecOfCall(specs, b.lhs.call);
                lit = fusedLiteral(b.rhs);
            } else if (b.rhs.* == .call) {
                call_idx = fusedSpecOfCall(specs, b.rhs.call);
                lit = fusedLiteral(b.lhs);
                flip = true;
            }
            const si = call_idx orelse return null;
            const k = lit orelse return null;
            const v = fusedAggValue(specs[si], g, si);
            const op = if (flip) switch (b.op) {
                .lt => sql.BinOp.gt,
                .gt => sql.BinOp.lt,
                .le => sql.BinOp.ge,
                .ge => sql.BinOp.le,
                else => b.op,
            } else b.op;
            return switch (op) {
                .eq => v == k,
                .neq => v != k,
                .lt => v < k,
                .le => v <= k,
                .gt => v > k,
                .ge => v >= k,
                else => null,
            };
        },
        .not => |x| {
            const inner = fusedHavingOk(specs, g, x) orelse return null;
            return !inner;
        },
        else => return null,
    }
}
pub fn fusedHavingShape(specs: []const Engine.FusedSpec, e: *sql.Expr) bool {
    return switch (e.*) {
        .binary => |b| blk: {
            if (b.op == .and_op or b.op == .or_op) break :blk fusedHavingShape(specs, b.lhs) and fusedHavingShape(specs, b.rhs);
            var si: ?usize = null;
            var has_lit = false;
            if (b.lhs.* == .call) {
                si = fusedSpecOfCall(specs, b.lhs.call);
                has_lit = fusedLiteral(b.rhs) != null;
            } else if (b.rhs.* == .call) {
                si = fusedSpecOfCall(specs, b.rhs.call);
                has_lit = fusedLiteral(b.lhs) != null;
            }
            break :blk si != null and has_lit;
        },
        .not => |x| fusedHavingShape(specs, x),
        else => false,
    };
}
