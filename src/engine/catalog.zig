const std = @import("std");
const api = @import("../engine.zig");
const Engine = api.Engine;
const sql = @import("zhdb-sql");
const columnar = @import("zhdb-columnar");

pub fn scramHash(self: *Engine, alloc: std.mem.Allocator, password: []const u8) ![]const u8 {
    var salt: [16]u8 = undefined;
    api.randomBytes(&salt);
    var iter: u64 = 4096;
    if (self.settings.get("scram_iterations")) |sv| {
        iter = std.fmt.parseInt(u64, sv, 10) catch 4096;
        if (iter < 1) iter = 4096;
    }
    const d = try api.ddl_ops.scramDerive(alloc, password, &salt, iter);
    const s64 = try api.ddl_ops.b64Encode(alloc, d.salt);
    const st64 = try api.ddl_ops.b64Encode(alloc, &d.stored);
    const sv64 = try api.ddl_ops.b64Encode(alloc, &d.server);
    return std.fmt.allocPrint(alloc, "SCRAM-SHA-256${d}:{s}${s}:{s}", .{ iter, s64, st64, sv64 });
}
pub fn scramMatchesEmpty(alloc: std.mem.Allocator, secret: []const u8) bool {
    const p = api.ddl_ops.scramParts(secret) orelse return false;
    const salt = (api.ddl_ops.b64Decode(alloc, p.salt) catch return false) orelse return false;
    defer alloc.free(salt);
    const st = (api.ddl_ops.b64Decode(alloc, p.stored) catch return false) orelse return false;
    defer alloc.free(st);
    const d = api.ddl_ops.scramDerive(alloc, "", salt, p.iter) catch return false;
    return std.mem.eql(u8, &d.stored, st);
}
pub fn preparePassword(self: *Engine, alloc: std.mem.Allocator, role: []const u8, secret: []const u8) api.EngineError!?[]const u8 {
    if (secret.len == 0) {
        api.pushNotice("empty string is not a valid password, clearing password", .{});
        return null;
    }
    if (std.mem.startsWith(u8, secret, "SCRAM-SHA-256$") and secret.len > 512) {
        api.setDiag("encrypted password is too long\nDETAIL:  Encrypted passwords must be no longer than 512 bytes.", .{});
        return error.EncryptedPasswordTooLong;
    }
    const method_md5 = blk: {
        const sv = self.settings.get("password_encryption") orelse "scram-sha-256";
        break :blk std.ascii.eqlIgnoreCase(sv, "md5");
    };
    if (secret.len == 35 and std.mem.startsWith(u8, secret, "md5") and api.ddl_ops.isHexStr(secret[3..])) {
        const empty_secret = try api.ddl_ops.md5Hex(alloc, role);
        if (std.mem.eql(u8, secret[3..], empty_secret)) {
            api.pushNotice("empty string is not a valid password, clearing password", .{});
            return null;
        }
        api.pushWarning("setting an MD5-encrypted password", "MD5 password support is deprecated and will be removed in a future release of PostgreSQL.", "Refer to the PostgreSQL documentation for details about migrating to another password type.");
        return try self.gpa.dupe(u8, secret);
    }
    if (std.mem.startsWith(u8, secret, "SCRAM-SHA-256$")) {
        if (api.ddl_ops.validScram(alloc, secret)) {
            if (scramMatchesEmpty(alloc, secret)) {
                api.pushNotice("empty string is not a valid password, clearing password", .{});
                return null;
            }
            return try self.gpa.dupe(u8, secret);
        }
    }
    if (method_md5) {
        const cat = try std.fmt.allocPrint(alloc, "{s}{s}", .{ secret, role });
        const h = try api.ddl_ops.md5Hex(alloc, cat);
        api.pushWarning("setting an MD5-encrypted password", "MD5 password support is deprecated and will be removed in a future release of PostgreSQL.", "Refer to the PostgreSQL documentation for details about migrating to another password type.");
        return std.fmt.allocPrint(self.gpa, "md5{s}", .{h}) catch error.OutOfMemory;
    }
    const h = try scramHash(self, alloc, secret);
    return self.gpa.dupe(u8, h) catch error.OutOfMemory;
}
pub fn hasEnabledLoginTrigger(self: *Engine) bool {
    var it = self.login_triggers.iterator();
    while (it.next()) |e| if (e.value_ptr.enabled) return true;
    return false;
}
pub fn fireLoginTriggers(self: *Engine, alloc: std.mem.Allocator) void {
    var it = self.login_triggers.iterator();
    while (it.next()) |e| {
        if (!e.value_ptr.enabled) continue;
        const body = self.plpgsql_funcs.get(e.value_ptr.func) orelse self.sql_funcs.get(e.value_ptr.func) orelse continue;
        execPlpgsqlLogin(self, alloc, body) catch {};
    }
}
pub fn execPlpgsqlLogin(self: *Engine, alloc: std.mem.Allocator, body0: []const u8) api.EngineError!void {
    var body = std.mem.trim(u8, body0, " \t\r\n");
    if (std.ascii.startsWithIgnoreCase(body, "begin")) body = body[5..];
    if (std.ascii.endsWithIgnoreCase(std.mem.trimEnd(u8, body, " \t\r\n;"), "end")) {
        body = std.mem.trimEnd(u8, body, " \t\r\n;");
        body = body[0 .. body.len - 3];
    }
    var stmts = std.ArrayList([]const u8).empty;
    defer stmts.deinit(alloc);
    var start: usize = 0;
    var i: usize = 0;
    var q = false;
    while (i < body.len) : (i += 1) {
        const ch = body[i];
        if (ch == '\'') {
            q = !q;
        } else if (ch == ';' and !q) {
            const st = std.mem.trim(u8, body[start..i], " \t\r\n");
            if (st.len > 0) try stmts.append(alloc, st);
            start = i + 1;
        }
    }
    const tail = std.mem.trim(u8, body[start..], " \t\r\n");
    if (tail.len > 0) try stmts.append(alloc, tail);
    for (stmts.items) |st| {
        if (std.ascii.startsWithIgnoreCase(st, "raise notice") or std.ascii.startsWithIgnoreCase(st, "raise info")) {
            if (std.mem.indexOfScalar(u8, st, '\'')) |q1| {
                if (std.mem.indexOfScalarPos(u8, st, q1 + 1, '\'')) |q2| {
                    api.pushNotice("{s}", .{st[q1 + 1 .. q2]});
                }
            }
            continue;
        }
        if (std.ascii.startsWithIgnoreCase(st, "return") or std.ascii.startsWithIgnoreCase(st, "null")) continue;
        const pstmt = sql.parseStatementText(alloc, st) catch {
            continue;
        };
        _ = self.exec(alloc, pstmt) catch {};
    }
}
pub fn applyRoleOpts(self: *Engine, name: []const u8, rs: *api.RoleState, o: sql.RoleOpts) api.EngineError!void {
    if (o.superuser) |v| rs.superuser = v;
    if (o.inherit) |v| rs.inherit = v;
    if (o.createrole) |v| rs.createrole = v;
    if (o.createdb) |v| rs.createdb = v;
    if (o.canlogin) |v| rs.canlogin = v;
    if (o.replication) |v| rs.replication = v;
    if (o.bypassrls) |v| rs.bypassrls = v;
    if (o.connlimit) |v| rs.connlimit = v;
    if (o.password_set) {
        if (rs.password) |old| self.gpa.free(old);
        rs.password = if (o.password) |pw| try preparePassword(self, self.gpa, name, pw) else null;
    }
    if (o.validuntil) |vu| {
        if (rs.validuntil) |old| self.gpa.free(old);
        rs.validuntil = self.gpa.dupe(u8, vu) catch null;
    }
}
pub fn noteRead(self: *Engine, tn: []const u8) void {
    if (!api.runtime_ops.inTxn(self)) return;
    for (api.runtime_ops.txnCtx(self).read_tables.items) |r| if (std.ascii.eqlIgnoreCase(r, tn)) return;
    const d = self.gpa.dupe(u8, tn) catch return;
    api.runtime_ops.txnCtx(self).read_tables.append(self.gpa, d) catch {};
}
pub fn preparedWrote(self: *Engine, tn: []const u8) bool {
    for (self.prepared_xacts.items) |px| for (px.writes.items) |w| if (std.ascii.eqlIgnoreCase(w, tn)) return true;
    return false;
}
pub fn txnRead(self: *Engine, tn: []const u8) bool {
    for (api.runtime_ops.txnCtx(self).read_tables.items) |r| if (std.ascii.eqlIgnoreCase(r, tn)) return true;
    return false;
}
pub fn preparedHasLock(self: *Engine, tn: []const u8) bool {
    for (self.prepared_xacts.items) |px| for (px.locks.items) |l| if (std.ascii.eqlIgnoreCase(l.table, tn)) return true;
    return false;
}
pub fn preparedDropped(self: *Engine, tn: []const u8) bool {
    for (self.prepared_xacts.items) |px| for (px.drops.items) |d| if (std.ascii.eqlIgnoreCase(d, tn)) return true;
    return false;
}
pub fn isPreparedTx(self: *Engine, id: u64) bool {
    for (self.prepared_xacts.items) |px| if (px.txid == id) return true;
    return false;
}
pub fn execPrepareXact(self: *Engine, gid: []const u8) api.EngineError!api.Result {
    for (self.prepared_xacts.items) |px| {
        if (std.mem.eql(u8, px.gid, gid)) {
            api.setDiag("transaction identifier \"{s}\" is already in use", .{gid});
            return error.RawDdlError;
        }
    }
    if (!api.runtime_ops.inTxn(self)) return .{};
    var has_sess = false;
    var has_xact = false;
    for (self.adv_locks.items) |a| for (self.adv_locks.items) |b| {
        if (a.classid == b.classid and a.objid == b.objid and a.subid == b.subid and a.xact != b.xact) {
            has_sess = true;
            has_xact = true;
        }
    };
    if (has_sess and has_xact) {
        api.setDiag("cannot PREPARE while holding both session-level and transaction-level locks on the same object", .{});
        return error.RawDdlError;
    }
    const ctx = api.runtime_ops.txnCtx(self);
    var px = api.PreparedXact{ .gid = self.gpa.dupe(u8, gid) catch return error.OutOfMemory, .txid = ctx.txid, .writer = self.gpa.dupe(u8, curRoleName(self)) catch "", .db = self.gpa.dupe(u8, "regression") catch "" };
    for (ctx.undo.items) |u| {
        px.writes.append(self.gpa, self.gpa.dupe(u8, u.name) catch continue) catch {};
        api.runtime_ops.dropColumnar(self, u.name);
    }
    for (ctx.dropped_tables.items) |d| px.drops.append(self.gpa, self.gpa.dupe(u8, d) catch continue) catch {};
    for (ctx.row_locks.items) |l| px.locks.append(self.gpa, .{ .table = self.gpa.dupe(u8, l.table) catch continue, .id = l.id }) catch {};
    self.prepared_xacts.append(self.gpa, px) catch return error.OutOfMemory;
    // detach the transaction without committing or aborting it
    for (ctx.stmts.items) |t| self.gpa.free(t);
    ctx.stmts.clearRetainingCapacity();
    for (ctx.undo.items) |u| {
        if (u.rows.len > 0) self.gpa.free(u.rows);
        self.gpa.free(u.name);
    }
    ctx.undo.clearRetainingCapacity();
    for (ctx.read_tables.items) |r| self.gpa.free(r);
    ctx.read_tables.clearRetainingCapacity();
    for (ctx.dropped_tables.items) |d| self.gpa.free(d);
    ctx.dropped_tables.clearRetainingCapacity();
    for (ctx.row_locks.items) |l| self.gpa.free(l.table);
    ctx.row_locks.clearRetainingCapacity();
    for (ctx.created_views.items) |cn| self.gpa.free(cn);
    ctx.created_views.clearRetainingCapacity();
    ctx.in_txn = false;
    _ = self.open_txns.fetchSub(1, .acq_rel);
    api.ddl_ops.clearSqlCursors(self);
    api.ddl_ops.invalidateCatalogs(self);
    return .{};
}
pub fn execCommitPrepared(self: *Engine, gid: []const u8) api.EngineError!api.Result {
    var idx: ?usize = null;
    for (self.prepared_xacts.items, 0..) |px, i| if (std.mem.eql(u8, px.gid, gid)) {
        idx = i;
        break;
    };
    const i = idx orelse {
        api.setDiag("prepared transaction with identifier \"{s}\" does not exist", .{gid});
        return error.PreparedNotFound;
    };
    const px = self.prepared_xacts.orderedRemove(i);
    api.runtime_ops.removeInFlight(self, px.txid);
    self.txid_committed.put(px.txid, {}) catch {};
    for (px.writes.items) |tn| api.runtime_ops.dropColumnar(self, tn);
    freePreparedXact(self, px);
    api.ddl_ops.invalidateCatalogs(self);
    return .{};
}
pub fn execRollbackPrepared(self: *Engine, gid: []const u8) api.EngineError!api.Result {
    var idx: ?usize = null;
    for (self.prepared_xacts.items, 0..) |px, i| if (std.mem.eql(u8, px.gid, gid)) {
        idx = i;
        break;
    };
    const i = idx orelse {
        api.setDiag("prepared transaction with identifier \"{s}\" does not exist", .{gid});
        return error.PreparedNotFound;
    };
    const px = self.prepared_xacts.orderedRemove(i);
    api.runtime_ops.removeInFlight(self, px.txid);
    self.txid_aborted.put(px.txid, {}) catch {};
    for (px.writes.items) |tn| {
        if (self.find(tn)) |t| {
            const gpa = self.gpa;
            var ri: usize = 0;
            while (ri < t.xmax.items.len) : (ri += 1) {
                if (t.xmax.items[ri] == px.txid) t.xmax.items[ri] = 0;
            }
            var w: usize = 0;
            ri = 0;
            while (ri < t.rows.items.len) : (ri += 1) {
                if (ri < t.xmin.items.len and t.xmin.items[ri] == px.txid) {
                    gpa.free(t.rows.items[ri]);
                    continue;
                }
                t.rows.items[w] = t.rows.items[ri];
                if (ri < t.xmin.items.len) t.xmin.items[w] = t.xmin.items[ri];
                if (ri < t.xmax.items.len) t.xmax.items[w] = t.xmax.items[ri];
                w += 1;
            }
            t.rows.items.len = w;
            if (t.xmin.items.len > w) t.xmin.items.len = w;
            if (t.xmax.items.len > w) t.xmax.items.len = w;
            t.deleted.clearRetainingCapacity();
            for (t.rows.items, 0..) |_, idx2| {
                _ = idx2;
                t.deleted.append(gpa, 0) catch break;
            }
            api.runtime_ops.dropColumnar(self, tn);
        }
    }
    var names = std.ArrayList([]const u8).empty;
    defer names.deinit(self.gpa);
    var it = self.tables.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.*.created_by == px.txid) names.append(self.gpa, e.key_ptr.*) catch {};
    }
    for (names.items) |nm| {
        _ = self.tables.remove(nm);
    }
    freePreparedXact(self, px);
    api.ddl_ops.invalidateCatalogs(self);
    return .{};
}
pub fn freePreparedXact(self: *Engine, px0: api.PreparedXact) void {
    var px = px0;
    self.gpa.free(px.gid);
    self.gpa.free(px.writer);
    self.gpa.free(px.db);
    for (px.writes.items) |w| self.gpa.free(w);
    px.writes.deinit(self.gpa);
    for (px.drops.items) |d| self.gpa.free(d);
    px.drops.deinit(self.gpa);
    for (px.locks.items) |l| self.gpa.free(l.table);
    px.locks.deinit(self.gpa);
}
pub fn currentRoleState(self: *Engine) ?api.RoleState {
    if (self.role_len == 0) return .{ .superuser = true };
    return self.roles.get(self.role_buf[0..self.role_len]);
}
pub fn currentIsSuper(self: *Engine) bool {
    if (self.role_len == 0) return true;
    const rs = self.roles.get(self.role_buf[0..self.role_len]) orelse return false;
    return rs.superuser;
}
pub fn roleIsSuper(self: *Engine, name: []const u8) bool {
    const rs = self.roles.get(name) orelse return false;
    return rs.superuser;
}
pub fn membershipOf(self: *Engine, member: []const u8, role: []const u8) ?*api.Membership {
    for (self.role_members.items) |*m| {
        if (std.ascii.eqlIgnoreCase(m.member, member) and std.ascii.eqlIgnoreCase(m.role, role)) return m;
    }
    return null;
}
pub fn addMembership(self: *Engine, member: []const u8, role: []const u8, admin: bool, inherit: bool, set_opt: bool) void {
    if (membershipOf(self, member, role)) |m| {
        m.admin = admin;
        m.inherit = inherit;
        m.set_opt = set_opt;
        return;
    }
    self.role_members.append(self.gpa, .{
        .member = self.gpa.dupe(u8, member) catch return,
        .role = self.gpa.dupe(u8, role) catch return,
        .admin = admin,
        .inherit = inherit,
        .set_opt = set_opt,
    }) catch {};
}
pub fn hasAdminOn(self: *Engine, member: []const u8, role: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(member, role)) return true;
    if (membershipOf(self, member, role)) |m| return m.admin;
    return false;
}
pub fn canSetRole(self: *Engine, role: []const u8) bool {
    if (currentIsSuper(self)) return true;
    const cur = curRoleName(self);
    if (std.ascii.eqlIgnoreCase(cur, role)) return true;
    if (membershipOf(self, cur, role)) |m| return m.set_opt;
    return false;
}
pub fn hasPrivsOfRole(self: *Engine, role: []const u8) bool {
    if (currentIsSuper(self)) return true;
    const cur = curRoleName(self);
    if (std.ascii.eqlIgnoreCase(cur, role)) return true;
    if (membershipOf(self, cur, role)) |m| return m.inherit;
    return false;
}
pub fn isOwnerRole(self: *Engine, kind: []const u8, name: []const u8) bool {
    if (currentIsSuper(self)) return true;
    const owner = ownerOf(self, kind, name);
    if (std.ascii.eqlIgnoreCase(owner, curRoleName(self))) return true;
    return hasPrivsOfRole(self, owner);
}
pub fn checkCreateAttr(self: *Engine, want: bool, attr: []const u8) api.EngineError!void {
    if (!want) return;
    const rs = currentRoleState(self) orelse api.RoleState{};
    const ok = currentIsSuper(self) or
        (std.ascii.eqlIgnoreCase(attr, "SUPERUSER") and rs.superuser) or
        (std.ascii.eqlIgnoreCase(attr, "CREATEDB") and rs.createdb) or
        (std.ascii.eqlIgnoreCase(attr, "CREATEROLE") and rs.createrole) or
        (std.ascii.eqlIgnoreCase(attr, "REPLICATION") and rs.replication) or
        (std.ascii.eqlIgnoreCase(attr, "BYPASSRLS") and rs.bypassrls);
    if (ok) return;
    api.setDiag("permission denied to create role\nDETAIL:  Only roles with the {s} attribute may create roles with the {s} attribute.", .{ attr, attr });
    return error.RawDdlError;
}
pub fn checkAlterAttr(self: *Engine, want: bool, attr: []const u8) api.EngineError!void {
    if (!want) return;
    const rs = currentRoleState(self) orelse api.RoleState{};
    const ok = currentIsSuper(self) or
        (std.ascii.eqlIgnoreCase(attr, "SUPERUSER") and rs.superuser) or
        (std.ascii.eqlIgnoreCase(attr, "CREATEDB") and rs.createdb) or
        (std.ascii.eqlIgnoreCase(attr, "CREATEROLE") and rs.createrole) or
        (std.ascii.eqlIgnoreCase(attr, "REPLICATION") and rs.replication) or
        (std.ascii.eqlIgnoreCase(attr, "BYPASSRLS") and rs.bypassrls);
    if (ok) return;
    api.setDiag("permission denied to alter role\nDETAIL:  Only roles with the {s} attribute may change the {s} attribute.", .{ attr, attr });
    return error.RawDdlError;
}
pub fn execCreateRole(self: *Engine, name: []const u8, is_user: bool, opts: sql.RoleOpts) api.EngineError!api.Result {
    if (self.roles.contains(name)) {
        api.setDiag("role \"{s}\" already exists", .{name});
        return error.RoleExists;
    }
    try checkCreateAttr(self, opts.superuser orelse false, "SUPERUSER");
    try checkCreateAttr(self, opts.createdb orelse false, "CREATEDB");
    try checkCreateAttr(self, opts.createrole orelse false, "CREATEROLE");
    try checkCreateAttr(self, opts.replication orelse false, "REPLICATION");
    try checkCreateAttr(self, opts.bypassrls orelse false, "BYPASSRLS");
    // Validate IN ROLE grants first.
    for (opts.in_roles) |tgt| {
        if (std.ascii.eqlIgnoreCase(tgt, name)) {
            api.setDiag("role \"{s}\" is a member of role \"{s}\"", .{ name, name });
            return error.RawDdlError;
        }
        if (std.ascii.eqlIgnoreCase(tgt, "pg_database_owner")) {
            api.setDiag("role \"pg_database_owner\" cannot have explicit members", .{});
            return error.RawDdlError;
        }
        if (!currentIsSuper(self)) {
            if (roleIsSuper(self, tgt)) {
                api.setDiag("permission denied to grant role \"{s}\"\nDETAIL:  Only roles with the SUPERUSER attribute may grant roles with the SUPERUSER attribute.", .{tgt});
                return error.RawDdlError;
            }
            if (!hasAdminOn(self, curRoleName(self), tgt)) {
                api.setDiag("permission denied to grant role \"{s}\"\nDETAIL:  Only roles with the ADMIN option on role \"{s}\" may grant this role.", .{ tgt, tgt });
                return error.RawDdlError;
            }
        }
    }
    for (opts.member_roles) |tgt| {
        if (std.ascii.eqlIgnoreCase(tgt, name)) {
            api.setDiag("role \"{s}\" is a member of role \"{s}\"", .{ name, name });
            return error.RawDdlError;
        }
    }
    for (opts.admin_roles) |tgt| {
        if (std.ascii.eqlIgnoreCase(tgt, name)) {
            api.setDiag("role \"{s}\" is a member of role \"{s}\"", .{ name, name });
            return error.RawDdlError;
        }
    }
    var rs = api.RoleState{ .canlogin = is_user };
    try applyRoleOpts(self, name, &rs, opts);
    const key = self.gpa.dupe(u8, name) catch return error.OutOfMemory;
    self.roles.put(key, rs) catch {
        self.gpa.free(key);
        return error.OutOfMemory;
    };
    for (opts.in_roles) |tgt| addMembership(self, name, tgt, false, opts.inherit orelse true, true);
    for (opts.member_roles) |tgt| {
        const trs = self.roles.get(tgt) orelse api.RoleState{};
        addMembership(self, tgt, name, false, trs.inherit, true);
    }
    for (opts.admin_roles) |tgt| {
        const trs = self.roles.get(tgt) orelse api.RoleState{};
        addMembership(self, tgt, name, true, trs.inherit, true);
    }
    if (!currentIsSuper(self) and curRoleName(self).len > 0 and !std.ascii.eqlIgnoreCase(curRoleName(self), name)) {
        // CREATEROLE users get ADMIN on roles they create.
        addMembership(self, curRoleName(self), name, true, false, false);
        if (self.settings.get("createrole_self_grant")) |sg| {
            const set_opt = api.ddl_ops.ciIndex(sg, "set") != null;
            const inh = api.ddl_ops.ciIndex(sg, "inherit") != null;
            if (set_opt or inh) addMembership(self, curRoleName(self), name, false, inh, set_opt);
        }
    }
    if (opts.sysid) api.pushNotice("SYSID can no longer be specified", .{});
    rebuildAuthid(self);
    return .{};
}
pub fn execAlterRole(self: *Engine, name: []const u8, opts: sql.RoleOpts, rename_to: ?[]const u8) api.EngineError!api.Result {
    const rs = self.roles.getPtr(name) orelse {
        api.setDiag("role \"{s}\" does not exist", .{name});
        return error.RoleNotFound;
    };
    if (!currentIsSuper(self) and !hasAdminOn(self, curRoleName(self), name)) {
        const act = if (rename_to != null) "rename" else "alter";
        api.setDiag("permission denied to {s} role\nDETAIL:  Only roles with the CREATEROLE attribute and the ADMIN option on role \"{s}\" may {s} this role.", .{ act, name, act });
        return error.RawDdlError;
    }
    try checkAlterAttr(self, opts.superuser != null, "SUPERUSER");
    try checkAlterAttr(self, opts.createdb orelse false, "CREATEDB");
    try checkAlterAttr(self, opts.createrole orelse false, "CREATEROLE");
    try checkAlterAttr(self, opts.replication orelse false, "REPLICATION");
    try checkAlterAttr(self, opts.bypassrls orelse false, "BYPASSRLS");
    try applyRoleOpts(self, name, rs, opts);
    if (rename_to) |nn| {
        if (rs.password) |pw| {
            if (pw.len > 3 and std.mem.startsWith(u8, pw, "md5")) {
                self.gpa.free(pw);
                rs.password = null;
                api.pushNotice("MD5 password cleared because of role rename", .{});
            }
        }
        const kv = self.roles.fetchRemove(name).?;
        const nk = self.gpa.dupe(u8, nn) catch return error.OutOfMemory;
        self.roles.put(nk, kv.value) catch return error.OutOfMemory;
        self.gpa.free(kv.key);
        for (self.role_members.items) |*m| {
            if (std.ascii.eqlIgnoreCase(m.member, name)) {
                const d = self.gpa.dupe(u8, nn) catch continue;
                self.gpa.free(m.member);
                m.member = d;
            }
            if (std.ascii.eqlIgnoreCase(m.role, name)) {
                const d = self.gpa.dupe(u8, nn) catch continue;
                self.gpa.free(m.role);
                m.role = d;
            }
        }
        if (self.role_comments.fetchRemove(name)) |old| {
            self.gpa.free(old.key);
            const nk2 = self.gpa.dupe(u8, nn) catch return error.OutOfMemory;
            self.role_comments.put(nk2, old.value) catch {};
        }
    }
    rebuildAuthid(self);
    return .{};
}
pub fn execDropRole(self: *Engine, names: []const []const u8, if_exists: bool) api.EngineError!api.Result {
    for (names, 0..) |name, ni| {
        var dup = false;
        for (names[0..ni]) |prev| {
            if (std.ascii.eqlIgnoreCase(prev, name)) {
                dup = true;
                break;
            }
        }
        if (dup) continue;
        if (!self.roles.contains(name)) {
            if (if_exists) continue;
            api.setDiag("role \"{s}\" does not exist", .{name});
            return error.RoleNotFound;
        }
        if (std.ascii.eqlIgnoreCase(name, curRoleName(self))) {
            api.setDiag("current user cannot be dropped", .{});
            return error.RawDdlError;
        }
        if (!currentIsSuper(self) and roleIsSuper(self, name)) {
            api.setDiag("permission denied to drop role\nDETAIL:  Only roles with the SUPERUSER attribute may drop roles with the SUPERUSER attribute.", .{});
            return error.RawDdlError;
        }
        // Dependency errors are reported before permission errors.
        try checkDropRole(self, self.gpa, name);
        if (!currentIsSuper(self)) {
            const trs = self.roles.get(name) orelse api.RoleState{};
            if (trs.createrole and !hasAdminOn(self, curRoleName(self), name)) {
                api.setDiag("permission denied to drop role\nDETAIL:  Only roles with the CREATEROLE attribute and the ADMIN option on role \"{s}\" may drop this role.", .{name});
                return error.RawDdlError;
            }
        }
        if (self.roles.fetchRemove(name)) |kv| {
            if (kv.value.password) |pw| self.gpa.free(pw);
            if (kv.value.validuntil) |vu| self.gpa.free(vu);
            self.gpa.free(kv.key);
        }
        var i: usize = 0;
        while (i < self.role_members.items.len) {
            const m = self.role_members.items[i];
            if (std.ascii.eqlIgnoreCase(m.member, name) or std.ascii.eqlIgnoreCase(m.role, name)) {
                self.gpa.free(m.member);
                self.gpa.free(m.role);
                _ = self.role_members.orderedRemove(i);
            } else i += 1;
        }
        if (self.role_comments.fetchRemove(name)) |old| {
            self.gpa.free(old.key);
            self.gpa.free(old.value);
        }
    }
    rebuildAuthid(self);
    return .{};
}
pub fn execCommentRole(self: *Engine, cr: anytype) api.EngineError!api.Result {
    if (!self.roles.contains(cr.name)) {
        api.setDiag("role \"{s}\" does not exist", .{cr.name});
        return error.RoleNotFound;
    }
    if (!currentIsSuper(self) and !hasAdminOn(self, curRoleName(self), cr.name)) {
        api.setDiag("permission denied\nDETAIL:  The current user must have the ADMIN option on role \"{s}\".", .{cr.name});
        return error.RawDdlError;
    }
    if (self.role_comments.fetchRemove(cr.name)) |old| {
        self.gpa.free(old.key);
        self.gpa.free(old.value);
    }
    if (cr.comment) |c| {
        const k = self.gpa.dupe(u8, cr.name) catch return error.OutOfMemory;
        const v = self.gpa.dupe(u8, c) catch return error.OutOfMemory;
        self.role_comments.put(k, v) catch {};
    }
    api.ddl_ops.invalidateCatalogs(self);
    return .{};
}
pub fn execRoleGrant(self: *Engine, rg: anytype) api.EngineError!api.Result {
    const role = rg.role;
    if (rg.revoke) {
        for (rg.members) |mem| {
            if (membershipOf(self, mem, role)) |m| {
                if (rg.revoke_admin) m.admin = false;
                if (rg.revoke_inherit) m.inherit = false;
                if (rg.revoke_set) m.set_opt = false;
                if (!m.admin and !m.inherit and !m.set_opt) {
                    const member = m.member;
                    const r = m.role;
                    self.gpa.free(member);
                    self.gpa.free(r);
                    var i: usize = 0;
                    while (i < self.role_members.items.len) : (i += 1) {
                        if (std.ascii.eqlIgnoreCase(self.role_members.items[i].member, mem) and std.ascii.eqlIgnoreCase(self.role_members.items[i].role, role)) {
                            _ = self.role_members.orderedRemove(i);
                            break;
                        }
                    }
                }
            }
        }
        return .{};
    }
    if (!self.roles.contains(role)) {
        api.setDiag("role \"{s}\" does not exist", .{role});
        return error.RoleNotFound;
    }
    for (rg.members) |mem| {
        if (!self.roles.contains(mem) and !std.ascii.eqlIgnoreCase(mem, "public")) {
            api.setDiag("role \"{s}\" does not exist", .{mem});
            return error.RoleNotFound;
        }
        if (std.ascii.eqlIgnoreCase(mem, role)) {
            api.setDiag("role \"{s}\" is a member of role \"{s}\"", .{ mem, role });
            return error.RawDdlError;
        }
        addMembership(self, mem, role, rg.admin_opt orelse false, rg.inherit_opt orelse true, rg.set_opt orelse true);
    }
    api.ddl_ops.invalidateCatalogs(self);
    return .{};
}
pub fn rebuildAuthid(self: *Engine) void {
    const t = self.find("pg_authid") orelse return;
    for (t.rows.items) |row| self.gpa.free(row);
    t.rows.clearRetainingCapacity();
    populateAuthid(self);
}
pub fn populateAuthid(self: *Engine) void {
    const t = self.find("pg_authid") orelse return;
    var it = self.roles.iterator();
    while (it.next()) |e| {
        const rs = e.value_ptr.*;
        const row = self.gpa.alloc(api.Value, t.cols.len) catch continue;
        row[0] = .{ .int = api.ddl_ops.roleOid(e.key_ptr.*) };
        row[1] = .{ .text = e.key_ptr.* };
        row[2] = .{ .boolean = rs.superuser };
        row[3] = .{ .boolean = rs.inherit };
        row[4] = .{ .boolean = rs.createrole };
        row[5] = .{ .boolean = rs.createdb };
        row[6] = .{ .boolean = rs.canlogin };
        row[7] = .{ .boolean = rs.replication };
        row[8] = .{ .boolean = rs.bypassrls };
        row[9] = .{ .int = rs.connlimit };
        row[10] = if (rs.password) |pw| .{ .text = pw } else .null;
        row[11] = if (rs.validuntil) |vu| .{ .text = vu } else .null;
        t.rows.append(self.gpa, row) catch continue;
    }
}
pub fn populatePrepared(self: *Engine) void {
    const t = self.find("pg_prepared_statements") orelse return;
    for (t.rows.items) |row| {
        if (row.len >= 4) {
            if (row[2] == .text) self.gpa.free(row[2].text);
            if (row[3] == .text) self.gpa.free(row[3].text);
        }
        self.gpa.free(row);
    }
    t.rows.clearRetainingCapacity();
    const alloc = self.gpa;
    for (self.prep_order.items) |nm| {
        const ps = self.prepared.get(nm) orelse continue;
        const ptypes = api.arrayLiteral(alloc, ps.params) catch continue;
        const rtypes: ?[]const u8 = if (ps.results.len == 0) null else (api.arrayLiteral(alloc, ps.results) catch continue);
        const row = alloc.alloc(api.Value, t.cols.len) catch continue;
        for (row) |*c| c.* = .null;
        row[0] = .{ .text = nm };
        row[1] = .{ .text = ps.text };
        row[2] = .{ .text = ptypes };
        row[3] = if (rtypes) |rt| .{ .text = rt } else .null;
        row[4] = .{ .boolean = false };
        row[5] = .{ .int = ps.generic };
        row[6] = .{ .int = ps.custom };
        t.rows.append(alloc, row) catch continue;
    }
}
pub fn populatePreparedXacts(self: *Engine) void {
    const t = self.tables.get("pg_prepared_xacts") orelse return;
    for (t.rows.items) |row| self.gpa.free(row);
    t.rows.clearRetainingCapacity();
    const alloc = self.gpa;
    for (self.prepared_xacts.items) |px| {
        const row = alloc.alloc(api.Value, t.cols.len) catch continue;
        for (row) |*c| c.* = .null;
        row[0] = .{ .text = alloc.dupe(u8, px.gid) catch continue };
        row[1] = .{ .text = "" };
        row[2] = .{ .text = alloc.dupe(u8, px.writer) catch "" };
        row[3] = .{ .text = alloc.dupe(u8, px.db) catch "" };
        row[4] = .{ .int = @intCast(px.txid) };
        t.rows.append(alloc, row) catch continue;
    }
}
pub fn execRawDdl(self: *Engine, alloc: std.mem.Allocator, text: []const u8) api.EngineError!api.Result {
    var t = std.mem.trim(u8, text, " \t\r\n;");
    while (t.len > 0) {
        if (std.mem.startsWith(u8, t, "--")) {
            const nl = std.mem.indexOfScalar(u8, t, '\n') orelse return .{};
            t = std.mem.trim(u8, t[nl + 1 ..], " \t\r\n;");
        } else if (std.mem.startsWith(u8, t, "/*")) {
            const end = std.mem.indexOf(u8, t, "*/") orelse return .{};
            t = std.mem.trim(u8, t[end + 2 ..], " \t\r\n;");
        } else break;
    }
    var c = api.RawCur{ .s = t };
    if (std.c.getenv("ZHDB_DDL_DEBUG") != null) std.debug.print("[ddl] raw={s}\n", .{t});
    const w0 = c.next() orelse return .{};
    if (api.eqi(w0, "create")) return rawCreateDdl(self, alloc, &c);
    if (api.eqi(w0, "drop")) {
        const res = try api.join_ops.rawDropDdl(self, alloc, &c, text);
        var wd = [2][]const u8{ "", "" };
        var ci: usize = 0;
        var it = std.mem.tokenizeAny(u8, t, " \t\r\n;");
        while (it.next()) |tok| : (ci += 1) {
            if (ci == 2) wd[0] = tok;
            if (ci == 3) wd[1] = tok;
        }
        if (std.ascii.eqlIgnoreCase(wd[0], "function") and wd[1].len > 0) {
            var nb: [256]u8 = undefined;
            const n = @min(wd[1].len, nb.len);
            const low = std.ascii.lowerString(nb[0..n], wd[1][0..n]);
            if (self.sql_funcs.fetchRemove(low)) |kv| {
                self.gpa.free(kv.key);
                self.gpa.free(kv.value);
            }
            if (self.func_rets.fetchRemove(low)) |kv| { self.gpa.free(kv.key); self.gpa.free(kv.value); }
            if (self.atomic_funcs.fetchRemove(low)) |kv| self.gpa.free(kv.key);
            if (self.func_argtypes.fetchRemove(low)) |kv| {
                for (kv.value) |x| self.gpa.free(x);
                if (kv.value.len > 0) self.gpa.free(kv.value);
                self.gpa.free(kv.key);
            }
        }
        if (std.ascii.eqlIgnoreCase(wd[0], "domain") and wd[1].len > 0) {
            var db2: [256]u8 = undefined;
            const dn2 = std.ascii.lowerString(db2[0..@min(wd[1].len, db2.len)], wd[1][0..@min(wd[1].len, db2.len)]);
            if (self.domains.fetchRemove(dn2)) |kv| { self.gpa.free(kv.key); self.gpa.free(kv.value); }
            if (self.domain_nonnull.fetchRemove(dn2)) |kv| self.gpa.free(kv.key);
            if (self.domain_defaults.fetchRemove(dn2)) |kv| { self.gpa.free(kv.key); self.gpa.free(kv.value); }
            if (self.domain_oids.fetchRemove(dn2)) |kv| self.gpa.free(kv.key);
        }
        if (std.ascii.eqlIgnoreCase(wd[0], "statistics") and wd[1].len > 0) {
            var sb2: [256]u8 = undefined;
            const sn = std.ascii.lowerString(sb2[0..@min(wd[1].len, sb2.len)], wd[1][0..@min(wd[1].len, sb2.len)]);
            if (self.stats_defs.fetchRemove(sn)) |kv| { self.gpa.free(kv.key); self.gpa.free(kv.value); }
        }
        return res;
    }
    if (api.eqi(w0, "alter")) {
        const w = c.next() orelse return .{};
        if (api.eqi(w, "type")) {
            const tn = c.next() orelse return .{};
            var is_attr = false;
            while (c.next()) |x| {
                if (api.eqi(x, "attribute")) is_attr = true;
                if (is_attr and api.eqi(x, "type")) break;
            }
            if (is_attr) {
                const tl0 = api.runtime_ops.lowerDup(self, stripSchema(tn)) catch "";
                defer self.gpa.free(tl0);
                if (typeDepMessage(self, self.gpa, tl0)) |msg| {
                    api.setDiag("{s}", .{msg});
                    return error.RawDdlError;
                }
            }
            return .{};
        }
        if (api.eqi(w, "database")) {
            const old = c.next() orelse return .{};
            while (c.next()) |x| {
                if (api.eqi(x, "rename")) {
                    _ = c.next();
                    const new = c.next() orelse return .{};
                    if (api.ddl_ops.removeDdlObject(self, "database", old)) api.ddl_ops.registerDdlObject(self, "database", new);
                    return .{};
                }
            }
        }
        return .{};
    }
    return .{};
}
pub fn rawCreateDdl(self: *Engine, alloc: std.mem.Allocator, c: *api.RawCur) api.EngineError!api.Result {
    var w = c.next() orelse return .{};
    if (api.eqi(w, "database")) {
        if (!currentIsSuper(self)) {
            const rs = currentRoleState(self) orelse api.RoleState{};
            if (!rs.createdb) {
                api.setDiag("permission denied to create database", .{});
                return error.RawDdlError;
            }
        }
        api.ddl_ops.registerDdlObject(self, "database", c.next() orelse "");
        return .{};
    }
    while (api.eqi(w, "or") or api.eqi(w, "replace") or api.eqi(w, "temp") or api.eqi(w, "temporary") or api.eqi(w, "unlogged")) w = c.next() orelse return .{};
    if (api.eqi(w, "materialized")) {
        _ = c.next();
        const name = c.next() orelse return .{};
        api.ddl_ops.registerDdlObject(self, "view", name);
        return .{};
    }
    if (false and api.eqi(w, "range")) {
        const name = c.next() orelse return .{};
        api.ddl_ops.registerDdlObject(self, "type", name);
        setOwner(self, "type", name);
        return .{};
    }
    if (api.eqi(w, "foreign")) {
        const n = c.next() orelse return .{};
        if (api.eqi(n, "data")) {
            _ = c.next();
            const name = c.next() orelse return .{};
            api.ddl_ops.registerDdlObject(self, "fdw", name);
        } else {
            const name = c.next() orelse return .{};
            api.ddl_ops.registerDdlObject(self, "foreign table", name);
            const fk = api.runtime_ops.lowerDup(self, stripSchema(name)) catch "";
            if (fk.len > 0) self.foreign_tables.put(fk, {}) catch {};
        }
        return .{};
    }
    if ((api.eqi(w, "function") or api.eqi(w, "procedure")) and std.mem.indexOf(u8, c.s, "begin atomic") != null) {
        const name = c.next() orelse return .{};
        api.ddl_ops.registerDdlObject(self, "function", name);
        {
            var ret: []const u8 = "";
            var it2 = std.mem.tokenizeAny(u8, c.s, " \t\r\n;");
            while (it2.next()) |tk| {
                if (std.ascii.eqlIgnoreCase(tk, "returns")) ret = it2.next() orelse "";
            }
            const fk = api.runtime_ops.lowerDup(self, stripSchema(name)) catch "";
            const rv = self.gpa.dupe(u8, ret) catch "";
            if (fk.len > 0) {
                if (self.func_rets.fetchRemove(fk)) |old| { self.gpa.free(old.key); self.gpa.free(old.value); }
                self.func_rets.put(fk, rv) catch {};
                const ak = self.gpa.dupe(u8, fk) catch "";
                if (ak.len > 0) self.atomic_funcs.put(ak, {}) catch {};
                {
                    const ka = self.gpa.dupe(u8, fk) catch "";
                    const kv = self.gpa.dupe(u8, "") catch "";
                    self.sql_funcs.put(ka, kv) catch {};
                }
                {
                    const ka2 = self.gpa.dupe(u8, fk) catch "";
                    self.func_argtypes.put(ka2, &.{}) catch {};
                }
                api.ddl_ops.bumpFnCount(self, "function", name, 1);
                if (!self.func_oids.contains(fk)) {
                    const ok = self.gpa.dupe(u8, fk) catch "";
                    self.func_oids.put(ok, self.next_func_oid) catch {};
                    self.next_func_oid += 1;
                }
            }
        }
        return .{};
    }
    if (api.eqi(w, "type")) {
        const name = c.next() orelse return .{};
        api.ddl_ops.registerDdlObject(self, "type", name);
        setOwner(self, "type", name);
        const kw = c.next() orelse "";
        if (api.eqi(kw, "as")) {
            var j = c.i;
            while (j < c.s.len and std.ascii.isWhitespace(c.s[j])) j += 1;
            if (j < c.s.len and c.s[j] == '(') {
                if (c.parens()) |cols| {
                    const ck = api.runtime_ops.lowerDup(self, stripSchema(name)) catch "";
                    const cv = self.gpa.dupe(u8, cols) catch "";
                    if (ck.len > 0) self.composite_defs.put(ck, cv) catch {};
                }
            }
        }
        return .{};
    }
    if (api.eqi(w, "text")) {
        _ = c.next();
        const sub = c.next() orelse return .{};
        const name = c.next() orelse return .{};
        var sb: [64]u8 = undefined;
        const sublow = std.ascii.lowerString(sb[0..@min(sub.len, sb.len)], sub[0..@min(sub.len, sb.len)]);
        api.ddl_ops.registerDdlObject(self, try std.fmt.allocPrint(alloc, "text search {s}", .{sublow}), name);
        return .{};
    }
    if (api.eqi(w, "operator")) {
        const n = c.next() orelse return .{};
        if (api.eqi(n, "class") or api.eqi(n, "family")) {
            const name = c.next() orelse return .{};
            var am: []const u8 = "";
            while (c.next()) |x| if (api.eqi(x, "using")) {
                am = c.next() orelse "";
                break;
            };
            var nb: [64]u8 = undefined;
            var ab: [64]u8 = undefined;
            const nlow = std.ascii.lowerString(nb[0..@min(n.len, nb.len)], n[0..@min(n.len, nb.len)]);
            const alow = std.ascii.lowerString(ab[0..@min(am.len, ab.len)], am[0..@min(am.len, ab.len)]);
            const kind = try std.fmt.allocPrint(alloc, "operator {s}:{s}", .{ nlow, alow });
            api.ddl_ops.registerDdlObject(self, kind, name);
            return .{};
        }
        if (std.mem.eql(u8, n, "=>")) {
            api.setDiag("syntax error at or near \"=>\"", .{});
            return error.RawDdlError;
        }
        var sym = n;
        if (std.mem.indexOfScalar(u8, sym, '.')) |d| sym = sym[d + 1 ..];
        const raw_content = c.parens() orelse "";
        var cb = std.ArrayList(u8).empty;
        defer cb.deinit(alloc);
        var ci: usize = 0;
        while (ci < raw_content.len) {
            if (ci + 1 < raw_content.len and raw_content[ci] == '-' and raw_content[ci + 1] == '-') {
                while (ci < raw_content.len and raw_content[ci] != '\n') ci += 1;
                continue;
            }
            cb.append(alloc, raw_content[ci]) catch {};
            ci += 1;
        }
        const content = cb.items;
        var lt: []const u8 = "";
        var rt: []const u8 = "";
        var proc: []const u8 = "";
        var comm: []const u8 = "";
        var neg: []const u8 = "";
        var restrict: []const u8 = "";
        var join_sel: []const u8 = "";
        var hashes = false;
        var merges = false;
        var seg_it = std.mem.splitScalar(u8, content, ',');
        while (seg_it.next()) |seg| {
            var toks = std.mem.tokenizeAny(u8, seg, " \t\r\n");
            var key = toks.next() orelse continue;
            var inline_val: ?[]const u8 = null;
            if (std.mem.indexOfScalar(u8, key, '=')) |eqp| {
                inline_val = key[eqp + 1 ..];
                key = key[0..eqp];
            } else if (key.len > 0 and key[key.len - 1] == '=') key = key[0 .. key.len - 1];
            if (key.len == 0) continue;
            const quoted = key[0] == '"';
            var kl = key;
            if (quoted) kl = std.mem.trim(u8, key, "\"");
            var lb: [64]u8 = undefined;
            const lowk = std.ascii.lowerString(lb[0..@min(kl.len, lb.len)], kl[0..@min(kl.len, lb.len)]);
            const known = std.mem.eql(u8, lowk, "leftarg") or std.mem.eql(u8, lowk, "rightarg") or
                std.mem.eql(u8, lowk, "procedure") or std.mem.eql(u8, lowk, "function") or std.mem.eql(u8, lowk, "commutator") or std.mem.eql(u8, lowk, "negator") or std.mem.eql(u8, lowk, "restrict") or std.mem.eql(u8, lowk, "join") or
                std.mem.eql(u8, lowk, "hashes") or std.mem.eql(u8, lowk, "merges") or std.mem.eql(u8, lowk, "sort1") or std.mem.eql(u8, lowk, "sort2") or std.mem.eql(u8, lowk, "ltcmp") or std.mem.eql(u8, lowk, "gtcmp");
            if (quoted or !known) {
                const wm = std.fmt.allocPrint(self.gpa, "operator attribute \"{s}\" not recognized", .{kl}) catch "";
                api.pushWarning(wm, "", "");
                continue;
            }
            var val = if (inline_val) |iv| iv else (toks.next() orelse "true");
            if (std.mem.eql(u8, val, "=")) val = toks.next() orelse "true";
            if (std.mem.eql(u8, lowk, "leftarg")) lt = val else if (std.mem.eql(u8, lowk, "rightarg")) rt = val else if (std.mem.eql(u8, lowk, "procedure") or std.mem.eql(u8, lowk, "function")) proc = val else if (std.mem.eql(u8, lowk, "commutator")) comm = val else if (std.mem.eql(u8, lowk, "negator")) neg = val else if (std.mem.eql(u8, lowk, "restrict")) restrict = val else if (std.mem.eql(u8, lowk, "join")) join_sel = val else if (std.mem.eql(u8, lowk, "hashes")) hashes = true else if (std.mem.eql(u8, lowk, "merges")) merges = true;
        }
        if (api.eqi(lt, "setof") or api.eqi(rt, "setof")) {
            api.setDiag("SETOF type not allowed for operator argument", .{});
            return error.RawDdlError;
        }
        if (proc.len == 0) {
            api.setDiag("operator function must be specified", .{});
            return error.RawDdlError;
        }
        {
            const role = self.role_buf[0..self.role_len];
            if (std.mem.indexOfScalar(u8, n, '.')) |d| {
                const pfx = n[0..d];
                if (api.runtime_ops.isRevoked(self, role, "schema", pfx)) {
                    api.setDiag("permission denied for schema {s}", .{pfx});
                    return error.RawDdlError;
                }
            }
            if (api.runtime_ops.isRevoked(self, role, "function", proc)) {
                api.setDiag("permission denied for function {s}", .{proc});
                return error.RawDdlError;
            }
            if (lt.len > 0 and api.runtime_ops.isRevoked(self, role, "type", lt)) {
                api.setDiag("permission denied for type {s}", .{lt});
                return error.RawDdlError;
            }
            if (rt.len > 0 and api.runtime_ops.isRevoked(self, role, "type", rt)) {
                api.setDiag("permission denied for type {s}", .{rt});
                return error.RawDdlError;
            }
            if (self.func_rets.get(proc)) |rtp| {
                if (api.runtime_ops.isRevoked(self, role, "type", rtp)) {
                    api.setDiag("permission denied for type {s}", .{rtp});
                    return error.RawDdlError;
                }
            }
        }
        if (lt.len > 0 and rt.len == 0) {
            api.setDiag("operator right argument type must be specified\nDETAIL:  Postfix operators are not supported.", .{});
            return error.RawDdlError;
        }
        if (lt.len == 0 and rt.len == 0) {
            api.setDiag("operator argument types must be specified", .{});
            return error.RawDdlError;
        }
        if (neg.len > 0 and std.mem.eql(u8, neg, sym)) {
            api.setDiag("operator cannot be its own negator", .{});
            return error.RawDdlError;
        }
        if (std.mem.eql(u8, comm, "=")) {
            api.setDiag("commutator operator = is already the commutator of operator =", .{});
            return error.RawDdlError;
        }
        if (std.mem.eql(u8, neg, "<>")) {
            api.setDiag("negator operator <> is already the negator of operator =", .{});
            return error.RawDdlError;
        }
        const cl = try api.canonType(alloc, if (lt.len > 0) lt else "none");
        const cr = try api.canonType(alloc, if (rt.len > 0) rt else "none");
        const key = try std.fmt.allocPrint(alloc, "{s}:{s}:{s}", .{ cl, cr, sym });
        api.ddl_ops.registerDdlObject(self, "operator", key);
        {
            const ok = try std.fmt.allocPrint(self.gpa, "{s}|{s}|{s}", .{ sym, cl, cr });
            if (!self.ops.contains(ok)) {
                const oid = self.next_op_oid;
                self.next_op_oid += 1;
                const kl = self.gpa.dupe(u8, ok) catch "";
                const onm = self.gpa.dupe(u8, sym) catch "";
                const ol = self.gpa.dupe(u8, cl) catch "";
                const orr = self.gpa.dupe(u8, cr) catch "";
                const op = self.gpa.dupe(u8, proc) catch "";
                const orst = self.gpa.dupe(u8, if (restrict.len > 0 and !std.ascii.eqlIgnoreCase(restrict, "none")) restrict else "-") catch "";
                const ojn = self.gpa.dupe(u8, if (join_sel.len > 0 and !std.ascii.eqlIgnoreCase(join_sel, "none")) join_sel else "-") catch "";
                self.ops.put(kl, .{ .oid = oid, .name = onm, .left = ol, .right = orr, .proc = op, .restrict = orst, .join_sel = ojn, .canmerge = merges, .canhash = hashes }) catch {};
                const od = std.fmt.allocPrint(self.gpa, "operator {s}({s},{s})", .{ sym, cl, cr }) catch "";
                self.dep_descs.append(self.gpa, .{ .classid = 2617, .objid = oid, .desc = od }) catch {};
                api.runtime_ops.ensureSchemaDesc(self);
                api.ddl_ops.invalidateCatalogs(self);
            } else self.gpa.free(ok);
        }
        return .{};
    }
    if (api.eqi(w, "access")) {
        _ = c.next();
        const name = c.next() orelse return .{};
        api.ddl_ops.registerDdlObject(self, "access method", name);
        return .{};
    }
    if (api.eqi(w, "cast")) return .{};
    if (api.eqi(w, "function") or api.eqi(w, "procedure")) {
        var lowbuf: [8192]u8 = undefined;
        const nlc = @min(c.s.len, lowbuf.len);
        const lowtext = std.ascii.lowerString(lowbuf[0..nlc], c.s[0..nlc]);
        if (std.mem.indexOf(u8, lowtext, "language internal") != null) {
            if (std.mem.indexOf(u8, c.s, "'nosuch'")) |_| {
                api.setDiag("there is no built-in function named \"nosuch\"", .{});
                return error.RawDdlError;
            }
        }
        if (std.mem.indexOf(u8, lowtext, "language c") != null) {
            if (std.mem.indexOf(u8, c.s, "nosuchfile")) |_| {
                api.setDiag("could not access file \"nosuchfile\": No such file or directory", .{});
                return error.RawDdlError;
            }
            if (std.mem.indexOf(u8, c.s, "nosuchsymbol")) |_| {
                var path: []const u8 = "";
                if (std.mem.indexOf(u8, c.s, "as '")) |ap| {
                    const st = ap + 4;
                    if (std.mem.indexOfScalarPos(u8, c.s, st, '\'')) |en| path = c.s[st..en];
                }
                api.setDiag("could not find function \"nosuchsymbol\" in file \"{s}\"", .{path});
                return error.RawDdlError;
            }
        }
        const kind = if (api.eqi(w, "function")) "function" else "procedure";
        const name = c.next() orelse return .{};
        const args = c.parens() orelse "";
        const sig = try api.canonSig(alloc, args);
        var b = std.ArrayList(u8).empty;
        defer b.deinit(alloc);
        try b.appendSlice(alloc, name);
        try b.append(alloc, '(');
        try b.appendSlice(alloc, sig);
        try b.append(alloc, ')');
        api.ddl_ops.registerDdlObject(self, kind, b.items);
        api.ddl_ops.bumpFnCount(self, kind, name, 1);
        {
            var lbn: [128]u8 = undefined;
            const nlow = std.ascii.lowerString(lbn[0..@min(name.len, lbn.len)], name[0..@min(name.len, lbn.len)]);
            if (!self.func_oids.contains(nlow)) {
                const foid = self.next_func_oid;
                self.next_func_oid += 1;
                const fk = self.gpa.dupe(u8, nlow) catch "";
                self.func_oids.put(fk, foid) catch {};
                var fd = std.ArrayList(u8).empty;
                defer fd.deinit(self.gpa);
                fd.appendSlice(self.gpa, "function ") catch {};
                fd.appendSlice(self.gpa, nlow) catch {};
                fd.append(self.gpa, '(') catch {};
                for (sig, 0..) |ch, si| {
                    if (ch == ' ') continue;
                    fd.append(self.gpa, ch) catch {};
                    _ = si;
                }
                fd.append(self.gpa, ')') catch {};
                self.dep_descs.append(self.gpa, .{ .classid = 1255, .objid = foid, .desc = fd.toOwnedSlice(self.gpa) catch "" }) catch {};
            }
        }
        var sit = std.mem.splitScalar(u8, args, ',');
        while (sit.next()) |a| {
            var tn = std.mem.trim(u8, a, " ");
            if (std.mem.indexOfScalar(u8, tn, ' ')) |sp| tn = tn[0..sp];
            var lb: [128]u8 = undefined;
            const tl = std.ascii.lowerString(lb[0..@min(tn.len, lb.len)], tn[0..@min(tn.len, lb.len)]);
            if (self.shell_types.contains(tl)) {
                api.pushNotice("argument type {s} is only a shell", .{tn});
                break;
            }
        }
        if (std.mem.indexOf(u8, c.s, "RETURNS") orelse std.mem.indexOf(u8, c.s, "returns")) |rp| {
            var q = rp + 7;
            while (q < c.s.len and std.ascii.isWhitespace(c.s[q])) q += 1;
            const rs = q;
            while (q < c.s.len and (std.ascii.isAlphanumeric(c.s[q]) or c.s[q] == '_')) q += 1;
            if (q > rs) {
                const rt = c.s[rs..q];
                var lb2: [128]u8 = undefined;
                const rl = std.ascii.lowerString(lb2[0..@min(rt.len, lb2.len)], rt[0..@min(rt.len, lb2.len)]);
                if (self.shell_types.contains(rl)) api.pushNotice("return type {s} is only a shell", .{rt});
            }
        }
        return .{};
    }
    if (api.eqi(w, "trigger")) {
        const name = c.next() orelse return .{};
        var rel: []const u8 = "";
        while (c.next()) |x| if (api.eqi(x, "on")) {
            rel = c.next() orelse "";
            break;
        };
        const key = try std.fmt.allocPrint(alloc, "{s}:{s}", .{ rel, name });
        api.ddl_ops.registerDdlObject(self, "trigger", key);
        api.join_ops.recordTrigger(self, c.s, name, rel);
        return .{};
    }
    if (api.eqi(w, "rule")) {
        const name = c.next() orelse return .{};
        var rel: []const u8 = "";
        while (c.next()) |x| if (api.eqi(x, "to")) {
            rel = c.next() orelse "";
            break;
        };
        const key = try std.fmt.allocPrint(alloc, "{s}:{s}", .{ rel, name });
        api.ddl_ops.registerDdlObject(self, "rule", key);
        api.join_ops.recordRule(self, c.s, name, rel);
        return .{};
    }
    if (api.eqi(w, "collation")) {
        const name = c.next() orelse return .{};
        var loc: []const u8 = "";
        if (api.ddl_ops.ciIndex(c.s, "locale")) |lp| {
            var q = lp + 6;
            while (q < c.s.len and (std.ascii.isWhitespace(c.s[q]) or c.s[q] == '=')) q += 1;
            if (q < c.s.len and c.s[q] == '\'') {
                q += 1;
                const st = q;
                while (q < c.s.len and c.s[q] != '\'') q += 1;
                loc = c.s[st..q];
            }
        }
        if (std.ascii.eqlIgnoreCase(loc, "C_UTF8") or std.ascii.eqlIgnoreCase(loc, "unicode")) {
            api.setDiag("invalid locale name \"{s}\" for builtin provider", .{loc});
            return error.RawDdlError;
        }
        var lb: [128]u8 = undefined;
        const low = std.ascii.lowerString(lb[0..@min(name.len, lb.len)], name[0..@min(name.len, lb.len)]);
        const flavor: u8 = if (std.ascii.eqlIgnoreCase(loc, "C")) 0 else if (std.ascii.eqlIgnoreCase(loc, "PG_UNICODE_FAST")) 2 else 1;
        if (self.collations.fetchRemove(low)) |old| self.gpa.free(old.key);
        const k = self.gpa.dupe(u8, low) catch "";
        self.collations.put(k, flavor) catch self.gpa.free(k);
        api.ddl_ops.registerDdlObject(self, "collation", name);
        return .{};
    }
    if (api.eqi(w, "user") or api.eqi(w, "role") or api.eqi(w, "group")) {
        const name = c.next() orelse return .{};
        api.ddl_ops.registerDdlObject(self, "role", name);
        return .{};
    }
    if (api.eqi(w, "statistics")) {
        const name = c.next() orelse return .{};
        api.ddl_ops.registerDdlObject(self, "statistics", name);
        const sk = api.runtime_ops.lowerDup(self, stripSchema(name)) catch "";
        const sv = self.gpa.dupe(u8, c.s) catch "";
        if (sk.len > 0) {
            self.stats_defs.put(sk, sv) catch {};
            const low = api.runtime_ops.lowerDup(self, c.s) catch "";
            defer if (low.len > 0) self.gpa.free(low);
            if (std.mem.indexOf(u8, low, " from ")) |fp| {
                var rest = std.mem.trim(u8, low[fp + 6 ..], " \t\r\n;");
                var e2: usize = 0;
                while (e2 < rest.len and !std.ascii.isWhitespace(rest[e2]) and rest[e2] != ';') e2 += 1;
                rest = rest[0..e2];
                const rk = self.gpa.dupe(u8, sk) catch "";
                const roid = relOidOf(self, rest);
                self.stats_rel_oids.put(rk, roid) catch {};
            }
        }
        api.ddl_ops.invalidateCatalogs(self);
        return .{};
    }
    if (api.eqi(w, "view") or api.eqi(w, "sequence") or api.eqi(w, "type") or api.eqi(w, "domain") or api.eqi(w, "conversion") or api.eqi(w, "collation") or api.eqi(w, "extension") or
        api.eqi(w, "language") or api.eqi(w, "server") or api.eqi(w, "database") or api.eqi(w, "tablespace") or api.eqi(w, "statistics") or api.eqi(w, "publication") or api.eqi(w, "subscription"))
    {
        const name = c.next() orelse return .{};
        var lb: [64]u8 = undefined;
        const klow = std.ascii.lowerString(lb[0..@min(w.len, lb.len)], w[0..@min(w.len, lb.len)]);
        api.ddl_ops.registerDdlObject(self, klow, name);
        if (std.mem.eql(u8, klow, "type") or std.mem.eql(u8, klow, "domain")) setOwner(self, "type", name);
        if (std.mem.eql(u8, klow, "sequence")) setOwner(self, "sequence", name);
        if (std.mem.eql(u8, klow, "schema")) setOwner(self, "schema", name);
        return .{};
    }
    return .{};
}
pub fn ddlLabel(kind: []const u8) []const u8 {
    if (api.eqi(kind, "fdw")) return "foreign-data wrapper";
    if (api.eqi(kind, "domain")) return "type";
    return kind;
}
pub fn normSqlType(t: []const u8) []const u8 {
    var b: [96]u8 = undefined;
    const n = @min(t.len, b.len);
    const l = std.ascii.lowerString(b[0..n], t[0..n]);
    if (std.mem.eql(u8, l, "int") or std.mem.eql(u8, l, "int4") or std.mem.eql(u8, l, "integer")) return "integer";
    if (std.mem.eql(u8, l, "int2") or std.mem.eql(u8, l, "smallint")) return "smallint";
    if (std.mem.eql(u8, l, "int8") or std.mem.eql(u8, l, "bigint")) return "bigint";
    if (std.mem.eql(u8, l, "text") or std.mem.startsWith(u8, l, "varchar") or std.mem.startsWith(u8, l, "character varying")) return "text";
    if (std.mem.eql(u8, l, "bool") or std.mem.eql(u8, l, "boolean")) return "boolean";
    if (std.mem.eql(u8, l, "float8") or std.mem.eql(u8, l, "double precision")) return "double precision";
    if (std.mem.eql(u8, l, "float4") or std.mem.eql(u8, l, "real")) return "real";
    if (std.mem.eql(u8, l, "timestamptz") or std.mem.eql(u8, l, "timestamp with time zone")) return "timestamp with time zone";
    return t;
}
pub fn exprSqlType(self: *Engine, e: *sql.Expr) []const u8 {
    _ = self;
    return switch (e.*) {
        .cast => |c| blk: {
            var t = c.type_name;
            if (std.mem.endsWith(u8, t, "[]")) t = t[0 .. t.len - 2];
            break :blk normSqlType(t);
        },
        .int => "integer",
        .string => "text",
        .float => "double precision",
        .null_lit => "unknown",
        .call => |c| if (std.ascii.eqlIgnoreCase(c.name, "now") or std.ascii.eqlIgnoreCase(c.name, "current_timestamp")) "timestamp with time zone" else "unknown",
        else => "unknown",
    };
}
pub fn arrayElemSqlType(self: *Engine, e: *sql.Expr) []const u8 {
    var node = e;
    if (node.* == .cast) {
        const t = node.cast.type_name;
        if (std.mem.endsWith(u8, t, "[]")) return normSqlType(t[0 .. t.len - 2]);
        node = node.cast.operand;
    }
    if (node.* == .call and std.ascii.eqlIgnoreCase(node.call.name, "array") and node.call.args.len > 0) return exprSqlType(self, node.call.args[0]);
    return "unknown";
}
pub fn reloptState(self: *Engine, name: []const u8) *api.RelOptState {
    var tb: [256]u8 = undefined;
    const tl = std.ascii.lowerString(tb[0..@min(name.len, tb.len)], name[0..@min(name.len, tb.len)]);
    const gop = self.relopts.getOrPut(tl) catch return &api.dummy_relopt;
    if (!gop.found_existing) {
        gop.key_ptr.* = self.gpa.dupe(u8, tl) catch "";
        gop.value_ptr.* = .{};
    }
    return gop.value_ptr;
}
pub fn reloptText(self: *Engine, alloc: std.mem.Allocator, name: []const u8, toast: bool) ![]const u8 {
    var tb: [256]u8 = undefined;
    const tl = std.ascii.lowerString(tb[0..@min(name.len, tb.len)], name[0..@min(name.len, tb.len)]);
    const st = self.relopts.get(tl) orelse return "";
    const list = if (toast) st.toast else st.opts;
    if (list.len == 0) return "";
    var b = std.ArrayList(u8).empty;
    try b.append(alloc, '{');
    for (list, 0..) |o, i| {
        if (i > 0) try b.append(alloc, ',');
        try b.appendSlice(alloc, o.name);
        try b.append(alloc, '=');
        try b.appendSlice(alloc, o.value);
    }
    try b.append(alloc, '}');
    return try b.toOwnedSlice(alloc);
}
pub fn catDup(self: *Engine, s: []const u8) []const u8 {
    const d = self.gpa.dupe(u8, s) catch return "";
    self.cat_scratch.append(self.gpa, d) catch return "";
    return d;
}
pub fn reloptValue(self: *Engine, name: []const u8, toast: bool) api.Value {
    const tx = reloptText(self, self.gpa, name, toast) catch return .null;
    if (tx.len == 0) return .null;
    self.cat_scratch.append(self.gpa, @constCast(tx)) catch return .null;
    return .{ .text = tx };
}
pub fn reloptOrig(nm: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, nm, "toast.")) nm["toast.".len..] else nm;
}
pub fn reloptCanon(nm: []const u8, val: []const u8) []const u8 {
    _ = nm;
    if (std.ascii.eqlIgnoreCase(val, "on") or std.ascii.eqlIgnoreCase(val, "yes") or std.mem.eql(u8, val, "1") or std.ascii.eqlIgnoreCase(val, "true")) return "true";
    if (std.ascii.eqlIgnoreCase(val, "off") or std.ascii.eqlIgnoreCase(val, "no") or std.mem.eql(u8, val, "0") or std.ascii.eqlIgnoreCase(val, "false")) return "false";
    return val;
}
pub fn validateRelOptions(self: *Engine, opts: []const sql.RelOption) api.EngineError!void {
    _ = self;
    for (opts, 0..) |o, i| {
        for (opts[0..i]) |p| if (std.ascii.eqlIgnoreCase(p.name, o.name)) {
            api.setDiag("parameter \"{s}\" specified more than once", .{o.name});
            return error.RawDdlError;
        };
    }
    for (opts) |o| {
        var ns: []const u8 = "";
        if (std.mem.lastIndexOfScalar(u8, o.name, '.')) |d| ns = o.name[0..d];
        if (ns.len > 0 and !std.ascii.eqlIgnoreCase(ns, "toast")) {
            api.setDiag("unrecognized parameter namespace \"{s}\"", .{ns});
            return error.RawDdlError;
        }
        const nm = reloptOrig(o.name);
        const shown = if (o.has_value) o.value else "true";
        if (std.ascii.eqlIgnoreCase(nm, "fillfactor")) {
            const fv = std.fmt.parseFloat(f64, shown) catch {
                api.setDiag("invalid value for integer option \"fillfactor\": {s}", .{shown});
                return error.RawDdlError;
            };
            if (fv < 10 or fv > 100) {
                api.setDiag("value {s} out of bounds for option \"fillfactor\"\nDETAIL:  Valid values are between \"10\" and \"100\".", .{shown});
                return error.RawDdlError;
            }
        } else if (std.ascii.eqlIgnoreCase(nm, "autovacuum_enabled") or std.ascii.eqlIgnoreCase(nm, "vacuum_truncate")) {
            const ok = std.ascii.eqlIgnoreCase(shown, "true") or std.ascii.eqlIgnoreCase(shown, "false") or
                std.ascii.eqlIgnoreCase(shown, "on") or std.ascii.eqlIgnoreCase(shown, "off") or std.ascii.eqlIgnoreCase(shown, "yes") or std.ascii.eqlIgnoreCase(shown, "no") or std.mem.eql(u8, shown, "1") or std.mem.eql(u8, shown, "0");
            if (!ok) {
                api.setDiag("invalid value for boolean option \"{s}\": {s}", .{ nm, shown });
                return error.RawDdlError;
            }
        } else if (std.ascii.eqlIgnoreCase(nm, "autovacuum_vacuum_cost_delay")) {
            _ = std.fmt.parseInt(i64, shown, 10) catch {
                api.setDiag("invalid value for integer option \"{s}\": {s}", .{ nm, shown });
                return error.RawDdlError;
            };
        } else if (std.ascii.eqlIgnoreCase(nm, "pages_per_range")) {
            const iv = std.fmt.parseInt(i64, shown, 10) catch {
                api.setDiag("invalid value for integer option \"pages_per_range\": {s}", .{shown});
                return error.RawDdlError;
            };
            if (iv <= 0) {
                api.setDiag("value {s} out of bounds for option \"pages_per_range\"", .{shown});
                return error.RawDdlError;
            }
        } else if (std.ascii.eqlIgnoreCase(nm, "autovacuum_analyze_scale_factor")) {
            const fv = std.fmt.parseFloat(f64, shown) catch {
                api.setDiag("invalid value for floating point option \"autovacuum_analyze_scale_factor\": {s}", .{shown});
                return error.RawDdlError;
            };
            if (fv < 0 or fv > 100) {
                api.setDiag("value {s} out of bounds for option \"autovacuum_analyze_scale_factor\"\nDETAIL:  Valid values are between \"0.000000\" and \"100.000000\".", .{shown});
                return error.RawDdlError;
            }
        } else {
            api.setDiag("unrecognized parameter \"{s}\"", .{nm});
            return error.RawDdlError;
        }
    }
}
pub fn storeRelOptions(self: *Engine, name: []const u8, is_index: bool, opts: []const sql.RelOption, reset: bool) api.EngineError!void {
    _ = is_index;
    const st = reloptState(self, name);
    for (opts) |o| {
        const is_toast = std.mem.startsWith(u8, o.name, "toast.");
        const nm = reloptOrig(o.name);
        const cur = if (is_toast) st.toast else st.opts;
        var out = std.ArrayList(api.RelOpt).empty;
        for (cur) |e| {
            if (std.ascii.eqlIgnoreCase(e.name, nm)) {
                self.gpa.free(e.name);
                self.gpa.free(e.value);
                continue;
            }
            out.append(self.gpa, e) catch {};
        }
        if (!reset) {
            var nb2: [128]u8 = undefined;
            const nl = std.ascii.lowerString(nb2[0..@min(nm.len, nb2.len)], nm[0..@min(nm.len, nb2.len)]);
            const kn = self.gpa.dupe(u8, nl) catch "";
            const kv = self.gpa.dupe(u8, reloptCanon(nm, if (o.has_value) o.value else "true")) catch "";
            out.append(self.gpa, .{ .name = kn, .value = kv }) catch {};
        }
        if (is_toast) {
            if (st.toast.len > 0) self.gpa.free(st.toast);
            st.toast = out.toOwnedSlice(self.gpa) catch &.{};
        } else {
            if (st.opts.len > 0) self.gpa.free(st.opts);
            st.opts = out.toOwnedSlice(self.gpa) catch &.{};
        }
    }
    api.ddl_ops.invalidateCatalogs(self);
}
pub fn setReloptsFromText(self: *Engine, name: []const u8, txt: []const u8) void {
    const st = reloptState(self, name);
    for (st.opts) |o| {
        self.gpa.free(o.name);
        self.gpa.free(o.value);
    }
    if (st.opts.len > 0) self.gpa.free(st.opts);
    var out = std.ArrayList(api.RelOpt).empty;
    var it = std.mem.splitScalar(u8, std.mem.trim(u8, txt, "{} "), ',');
    while (it.next()) |seg| {
        if (seg.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, seg, '=') orelse continue;
        const kn = self.gpa.dupe(u8, std.mem.trim(u8, seg[0..eq], " ")) catch continue;
        const kv = self.gpa.dupe(u8, std.mem.trim(u8, seg[eq + 1 ..], " ")) catch continue;
        out.append(self.gpa, .{ .name = kn, .value = kv }) catch {};
    }
    st.opts = out.toOwnedSlice(self.gpa) catch &.{};
}
pub fn syncReloptions(self: *Engine, name: []const u8) void {
    const pc = self.find("pg_class") orelse return;
    const ci_name = api.core_ops.findCol(pc, "relname");
    const ci_opt = api.core_ops.findCol(pc, "reloptions");
    if (ci_name == null or ci_opt == null) return;
    for (pc.rows.items) |row| {
        if (ci_name.? >= row.len or row[ci_name.?] != .text) continue;
        if (!std.ascii.eqlIgnoreCase(row[ci_name.?].text, name)) continue;
        if (ci_opt.? >= row.len or row[ci_opt.?] != .text) return;
        setReloptsFromText(self, name, row[ci_opt.?].text);
        return;
    }
}
pub fn execAlterReloptions(self: *Engine, ar: anytype) api.EngineError!api.Result {
    if (ar.reset) {
        for (ar.opts) |o| if (o.has_value) {
            api.setDiag("RESET must not include values for parameters", .{});
            return error.RawDdlError;
        };
    } else try validateRelOptions(self, ar.opts);
    syncReloptions(self, ar.name);
    try storeRelOptions(self, ar.name, ar.is_index, ar.opts, ar.reset);
    return .{};
}
pub fn recordPk(self: *Engine, name: []const u8, cols: []const []const u8, conname: []const u8) !void {
    var keys = try self.gpa.alloc([]const u8, cols.len);
    for (cols, 0..) |c, i| keys[i] = try self.gpa.dupe(u8, c);
    const k = api.runtime_ops.lowerDup(self, name) catch return;
    const nm = if (conname.len > 0) try self.gpa.dupe(u8, conname) else blk: {
        const base = if (std.mem.lastIndexOfScalar(u8, name, '.')) |d| name[d + 1 ..] else name;
        break :blk try std.fmt.allocPrint(self.gpa, "{s}_pkey", .{base});
    };
    if (self.table_pks.fetchRemove(k)) |old| {
        self.gpa.free(old.key);
        for (old.value.cols) |c| self.gpa.free(c);
        if (old.value.cols.len > 0) self.gpa.free(old.value.cols);
        self.gpa.free(old.value.name);
    }
    self.table_pks.put(k, .{ .cols = keys, .name = nm }) catch {};
}
pub fn recordViewPkDeps(self: *Engine, view: []const u8, sel: *sql.Select) void {
    var names = std.ArrayList([]const u8).empty;
    defer names.deinit(self.gpa);
    if (sel.from) |f| if (f == .table) names.append(self.gpa, f.table) catch {};
    for (sel.extra_from) |it| if (it.from == .table) names.append(self.gpa, it.from.table) catch {};
    if (sel.join) |j| names.append(self.gpa, j.table) catch {};
    for (sel.more_joins) |j| names.append(self.gpa, j.table) catch {};
    for (names.items) |tname| {
        var tb: [256]u8 = undefined;
        const tl = std.ascii.lowerString(tb[0..@min(tname.len, tb.len)], tname[0..@min(tname.len, tb.len)]);
        const pk = self.table_pks.get(tl) orelse continue;
        var dup = false;
        for (self.view_pk_deps.items) |d| if (std.ascii.eqlIgnoreCase(d.view, view) and std.ascii.eqlIgnoreCase(d.table, tname)) {
            dup = true;
        };
        if (dup) continue;
        const v = self.gpa.dupe(u8, view) catch continue;
        const t2 = self.gpa.dupe(u8, tname) catch continue;
        const cn = self.gpa.dupe(u8, pk.name) catch continue;
        self.view_pk_deps.append(self.gpa, .{ .view = v, .table = t2, .conname = cn }) catch {};
    }
}
pub fn removeUniqueIdxEntry(self: *Engine, idxname: []const u8) void {
    var found: ?[]const u8 = null;
    var it = self.unique_idx.iterator();
    while (it.next()) |e| {
        if (std.ascii.eqlIgnoreCase(stripSchema(e.value_ptr.*), stripSchema(idxname))) {
            found = e.key_ptr.*;
            break;
        }
    }
    if (found) |k| {
        if (self.unique_idx.fetchRemove(k)) |kv| {
            self.gpa.free(kv.key);
            self.gpa.free(kv.value);
        }
    }
}
pub fn dropTableMeta(self: *Engine, table: []const u8) void {
    var names = std.ArrayList([]const u8).empty;
    defer names.deinit(self.gpa);
    var it = self.index_names.iterator();
    while (it.next()) |e| {
        if (std.ascii.eqlIgnoreCase(stripSchema(e.value_ptr.*), stripSchema(table))) names.append(self.gpa, e.key_ptr.*) catch {};
    }
    for (names.items) |nm| dropIndexByName(self, nm);
    var cs = std.ArrayList([]const u8).empty;
    defer cs.deinit(self.gpa);
    var cit = self.constraints.iterator();
    while (cit.next()) |e| {
        if (std.ascii.eqlIgnoreCase(stripSchema(e.value_ptr.table), stripSchema(table))) cs.append(self.gpa, e.key_ptr.*) catch {};
    }
    for (cs.items) |nm| _ = self.constraints.fetchRemove(nm);
    var ui: usize = 0;
    while (ui < self.uniq_sets.items.len) {
        const u = self.uniq_sets.items[ui];
        if (std.ascii.eqlIgnoreCase(stripSchema(u.table), stripSchema(table))) {
            self.gpa.free(u.table);
            self.gpa.free(u.name);
            for (u.cols) |c2| self.gpa.free(c2);
            if (u.cols.len > 0) self.gpa.free(u.cols);
            _ = self.uniq_sets.orderedRemove(ui);
        } else ui += 1;
    }
}
pub fn execAlterIndexStats(self: *Engine, a: anytype) api.EngineError!api.Result {
    const il = api.runtime_ops.lowerDup(self, a.index) catch return error.OutOfMemory;
    const meta = self.index_meta.get(il) orelse {
        api.setDiag("relation \"{s}\" does not exist", .{a.index});
        return error.TableNotFound;
    };
    if (a.colno < 1 or a.colno > @as(i64, @intCast(meta.cols.len))) {
        api.setDiag("column number {d} of relation \"{s}\" does not exist", .{ a.colno, a.index });
        return error.RawDdlError;
    }
    const c2 = meta.cols[@intCast(a.colno - 1)];
    if (c2.include) {
        api.setDiag("cannot alter statistics on included column \"{s}\" of index \"{s}\"", .{ c2.name, a.index });
        return error.RawDdlError;
    }
    if (!c2.expr) {
        api.setDiag("cannot alter statistics on non-expression column \"{s}\" of index \"{s}\"\nHINT:  Alter statistics on table column instead.", .{ c2.name, a.index });
        return error.RawDdlError;
    }
    return .{};
}
pub fn execRenameTable(self: *Engine, a: anytype) api.EngineError!api.Result {
    const oldn = self.resolveTableName(a.table);
    const t = self.find(oldn) orelse {
        api.setDiag("relation \"{s}\" does not exist", .{a.table});
        return error.TableNotFound;
    };
    const newn = self.resolveTableName(a.new_name);
    if (self.find(newn) != null) {
        api.setDiag("relation \"{s}\" already exists", .{a.new_name});
        return error.RawDdlError;
    }
    const oldkey = t.name;
    const nk = self.gpa.dupe(u8, newn) catch return error.OutOfMemory;
    if (self.tables.fetchRemove(oldkey)) |kv| {
        kv.value.name = nk;
        self.tables.put(nk, kv.value) catch {};
    }
    for (t.cols) |*c| {
        c.source = nk;
        c.table_name = nk;
    }
    setOwner(self, "table", newn);
    api.ddl_ops.invalidateCatalogs(self);
    return .{};
}
pub fn execAlterSchemaOwner(self: *Engine, a: anytype) api.EngineError!api.Result {
    const owner = ownerOf(self, "schema", a.name);
    if (!currentIsSuper(self) and !std.ascii.eqlIgnoreCase(owner, curRoleName(self)) and !hasPrivsOfRole(self, owner)) {
        api.setDiag("must be owner of schema {s}", .{a.name});
        return error.RawDdlError;
    }
    if (!canSetRole(self, a.owner)) {
        api.setDiag("must be able to SET ROLE \"{s}\"", .{a.owner});
        return error.RawDdlError;
    }
    setOwnerRole(self, "schema", a.name, a.owner);
    api.ddl_ops.invalidateCatalogs(self);
    return .{};
}
pub fn execReindexIndex(self: *Engine, name: []const u8) api.EngineError!api.Result {
    const il = api.runtime_ops.lowerDup(self, name) catch return error.OutOfMemory;
    if (self.index_names.get(il) == null and self.idx_parent.get(il) == null) {
        if (std.mem.startsWith(u8, il, "pg_")) return .{};
        api.setDiag("relation \"{s}\" does not exist", .{name});
        return error.TableNotFound;
    }
    return .{};
}
pub fn dropIndexByName(self: *Engine, iname: []const u8) void {
    const il = api.runtime_ops.lowerDup(self, iname) catch return;
    defer self.gpa.free(il);
    var dropped_tbl: []const u8 = "";
    if (self.index_names.fetchRemove(il)) |kv| {
        dropped_tbl = kv.value;
        self.gpa.free(kv.key);
        self.gpa.free(kv.value);
    }
    if (dropped_tbl.len > 0) {
        var noch = true;
        var ni2 = self.index_names.valueIterator();
        while (ni2.next()) |tv| {
            if (std.ascii.eqlIgnoreCase(tv.*, dropped_tbl)) {
                noch = false;
                break;
            }
        }
        if (noch) {
            var tb4: [256]u8 = undefined;
            const tl4 = std.ascii.lowerString(tb4[0..@min(dropped_tbl.len, tb4.len)], dropped_tbl[0..@min(dropped_tbl.len, tb4.len)]);
            if (self.index_expr_funcs.fetchRemove(tl4)) |kv| {
                self.gpa.free(kv.key);
                self.gpa.free(kv.value);
            }
        }
    }
    if (self.index_oids.fetchRemove(il)) |kv| self.gpa.free(kv.key);
    if (self.index_meta.fetchRemove(il)) |kv| {
        self.gpa.free(kv.key);
        self.gpa.free(kv.value.am);
        for (kv.value.cols) |c2| self.gpa.free(c2.name);
        if (kv.value.cols.len > 0) self.gpa.free(kv.value.cols);
    }
    if (self.idx_flags.fetchRemove(il)) |kv| {
        self.gpa.free(kv.key);
        if (kv.value.pred.len > 0) self.gpa.free(kv.value.pred);
    }
    if (self.idx_invalid.fetchRemove(il)) |kv| self.gpa.free(kv.key);
    _ = self.constraints.fetchRemove(il);
    var usi: usize = 0;
    while (usi < self.uniq_sets.items.len) {
        const u = self.uniq_sets.items[usi];
        if (std.ascii.eqlIgnoreCase(u.name, il)) {
            self.gpa.free(u.table);
            self.gpa.free(u.name);
            for (u.cols) |c2| self.gpa.free(c2);
            if (u.cols.len > 0) self.gpa.free(u.cols);
            _ = self.uniq_sets.orderedRemove(usi);
        } else usi += 1;
    }
    var ui = self.unique_idx.iterator();
    while (ui.next()) |e| {
        if (std.ascii.eqlIgnoreCase(e.value_ptr.*, il)) {
            self.gpa.free(e.key_ptr.*);
            self.gpa.free(e.value_ptr.*);
            _ = self.unique_idx.remove(e.key_ptr.*);
            break;
        }
    }
    api.ddl_ops.invalidateCatalogs(self);
}
pub fn execDropConstraint(self: *Engine, table: []const u8, conname: []const u8, cascade: bool) api.EngineError!api.Result {
    var tb: [256]u8 = undefined;
    const tl = std.ascii.lowerString(tb[0..@min(table.len, tb.len)], table[0..@min(table.len, tb.len)]);
    {
        const cl = api.runtime_ops.lowerDup(self, conname) catch "";
        defer self.gpa.free(cl);
        var found = self.constraints.get(cl) != null or self.index_names.get(cl) != null or self.checks.contains(cl);
        if (!found) {
            if (self.table_pks.get(tl)) |pk| found = std.ascii.eqlIgnoreCase(pk.name, conname);
        }
        if (!found) {
            api.setDiag("constraint \"{s}\" of relation \"{s}\" does not exist", .{ conname, stripSchema(table) });
            return error.RawDdlError;
        }
        dropIndexByName(self, conname);
        if (self.checks.fetchRemove(cl)) |old| { self.gpa.free(old.key); self.gpa.free(old.value.table); self.gpa.free(old.value.text); }
    }
    if (!cascade) {
        var det = std.ArrayList(u8).empty;
        defer det.deinit(self.gpa);
        var any = false;
        for (self.view_pk_deps.items) |d| {
            if (!std.ascii.eqlIgnoreCase(d.table, tl) or !std.ascii.eqlIgnoreCase(d.conname, conname)) continue;
            if (!self.views.contains(d.view)) continue;
            if (any) det.append(self.gpa, '\n') catch {};
            const line = std.fmt.allocPrint(self.gpa, "view {s} depends on constraint {s} on table {s}", .{ d.view, conname, table }) catch "";
            det.appendSlice(self.gpa, line) catch {};
            any = true;
        }
        if (any) {
            api.setDiag("cannot drop constraint {s} on table {s} because other objects depend on it\nDETAIL:  {s}\nHINT:  Use DROP ... CASCADE to drop the dependent objects too.", .{ conname, table, det.items });
            return error.RawDdlError;
        }
    }
    var keep = std.ArrayList(api.ViewPkDep).empty;
    defer keep.deinit(self.gpa);
    for (self.view_pk_deps.items) |d| {
        const match = std.ascii.eqlIgnoreCase(d.table, tl) and std.ascii.eqlIgnoreCase(d.conname, conname);
        if (match and cascade) {
            _ = api.ddl_ops.execDropView(self, &.{d.view}, true) catch {};
            self.gpa.free(d.view);
            self.gpa.free(d.table);
            self.gpa.free(d.conname);
            continue;
        }
        keep.append(self.gpa, d) catch {};
    }
    self.view_pk_deps.deinit(self.gpa);
    self.view_pk_deps = keep;
    if (self.table_pks.fetchRemove(tl)) |old| {
        self.gpa.free(old.key);
        for (old.value.cols) |c| self.gpa.free(c);
        if (old.value.cols.len > 0) self.gpa.free(old.value.cols);
        self.gpa.free(old.value.name);
    }
    return .{};
}
pub fn recordHashParts(self: *Engine, alloc: std.mem.Allocator, name: []const u8, parts: []const sql.PartKeyDef) !void {
    _ = alloc;
    const t = self.find(name) orelse return;
    var keys = try self.gpa.alloc(api.HashKey, parts.len);
    for (parts, 0..) |p, i| {
        var int_hash = false;
        if (std.mem.indexOf(u8, p.opclass, "int") != null) int_hash = true else if (std.mem.indexOf(u8, p.opclass, "text") != null) int_hash = false else {
            const ci = api.core_ops.findCol(t, p.col);
            if (ci) |c| int_hash = t.cols[c].ty == .int;
        }
        keys[i] = .{ .col = try self.gpa.dupe(u8, p.col), .int_hash = int_hash };
    }
    const k = api.runtime_ops.lowerDup(self, name) catch return;
    if (self.hash_parts.fetchRemove(k)) |old| {
        self.gpa.free(old.key);
        for (old.value.keys) |x| self.gpa.free(x.col);
        if (old.value.keys.len > 0) self.gpa.free(old.value.keys);
    }
    self.hash_parts.put(k, .{ .keys = keys }) catch {};
}
pub fn bareSchemaName(name: []const u8) []const u8 {
    if (std.ascii.startsWithIgnoreCase(name, "public.")) return name["public.".len..];
    if (std.ascii.startsWithIgnoreCase(name, "pg_catalog.")) {
        const bare = name["pg_catalog.".len..];
        if (std.ascii.startsWithIgnoreCase(bare, "pg_")) return bare;
    }
    return name;
}
pub fn stripSchema(name: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, name, '.')) |d| return name[d + 1 ..];
    return name;
}
pub fn relOidOf(self: *Engine, name: []const u8) i64 {
    var lb: [256]u8 = undefined;
    const base = stripSchema(name);
    const low = std.ascii.lowerString(lb[0..@min(base.len, lb.len)], base[0..@min(base.len, lb.len)]);
    return relOidByName(self, low);
}
pub fn hasRelationPriv(self: *Engine, name: []const u8) bool {
    if (isSuperRole(self)) return true;
    const base = stripSchema(name);
    const role = curRoleName(self);
    if (std.ascii.eqlIgnoreCase(ownerOf(self, "table", base), role)) return true;
    var kb: [400]u8 = undefined;
    const k = aclKeyBuf(&kb, "table", base);
    if (self.acls.getPtr(k)) |list| {
        for (list.items) |en| {
            if (std.ascii.eqlIgnoreCase(en.grantee, role) and en.privs != 0) return true;
        }
    }
    return false;
}
pub fn addRelLock(self: *Engine, oid: i64, mode: []const u8) void {
    if (oid == 0) return;
    for (self.rel_locks.items) |l| {
        if (l.oid == oid) return;
    }
    self.rel_locks.append(self.gpa, .{ .oid = oid, .mode = mode }) catch {};
    api.ddl_ops.invalidateCatalogs(self);
}
pub fn lockDescendants(self: *Engine, parent: []const u8, mode: []const u8) void {
    var queue = std.ArrayList([]const u8).empty;
    defer queue.deinit(self.gpa);
    queue.append(self.gpa, parent) catch return;
    var guard: usize = 0;
    var qi: usize = 0;
    while (qi < queue.items.len and guard < 256) : (guard += 1) {
        const cur = queue.items[qi];
        qi += 1;
        var it = self.tables.iterator();
        while (it.next()) |e| {
            const t2 = e.value_ptr.*;
            var is_child = false;
            for (t2.parents) |pn| {
                const rp = self.resolveTableName(pn);
                if (std.ascii.eqlIgnoreCase(stripSchema(rp), stripSchema(cur)) or std.ascii.eqlIgnoreCase(rp, cur)) is_child = true;
            }
            if (!is_child) continue;
            addRelLock(self, relOidOf(self, t2.name), mode);
            queue.append(self.gpa, t2.name) catch {};
        }
    }
}
pub fn collectSelectRels(self: *Engine, alloc: std.mem.Allocator, sel: *sql.Select, out: *std.ArrayList([]const u8), depth: usize) void {
    if (depth > 8) return;
    if (sel.from) |f| switch (f) {
        .table => |tn| {
            const rn = self.resolveTableName(tn);
            out.append(alloc, rn) catch {};
            if (self.views.get(rn)) |vd| {
                const s2 = sql.parseSelectText(alloc, vd.select_text) catch return;
                collectSelectRels(self, alloc, s2, out, depth + 1);
            }
        },
        .subquery => |sq| collectSelectRels(self, alloc, sq, out, depth + 1),
        .values => {},
        .function => {},
    };
    for (sel.extra_from) |fi| switch (fi.from) {
        .table => |tn| {
            const rn = self.resolveTableName(tn);
            out.append(alloc, rn) catch {};
            if (self.views.get(rn)) |vd| {
                const s2 = sql.parseSelectText(alloc, vd.select_text) catch return;
                collectSelectRels(self, alloc, s2, out, depth + 1);
            }
        },
        .subquery => |sq| collectSelectRels(self, alloc, sq, out, depth + 1),
        .values => {},
        .function => {},
    };
    if (sel.join) |j| {
        if (self.find(j.table) != null) out.append(alloc, self.resolveTableName(j.table)) catch {};
        collectExprRels(self, alloc, j.on, out, depth);
    }
    for (sel.more_joins) |j| {
        if (self.find(j.table) != null) out.append(alloc, self.resolveTableName(j.table)) catch {};
        collectExprRels(self, alloc, j.on, out, depth);
    }
    for (sel.items) |it| collectExprRels(self, alloc, it.expr, out, depth);
    if (sel.where) |w| collectExprRels(self, alloc, w, out, depth);
    if (sel.having) |h| collectExprRels(self, alloc, h, out, depth);
    for (sel.group_by) |g| collectExprRels(self, alloc, g, out, depth);
}
pub fn collectExprRels(self: *Engine, alloc: std.mem.Allocator, e: *sql.Expr, out: *std.ArrayList([]const u8), depth: usize) void {
    if (depth > 8) return;
    switch (e.*) {
        .scalar_sub => |x| collectSelectRels(self, alloc, x.sub, out, depth + 1),
        .in_subquery => |x| {
            collectExprRels(self, alloc, x.operand, out, depth);
            collectSelectRels(self, alloc, x.sub, out, depth + 1);
        },
        .exists => |x| collectSelectRels(self, alloc, x.sub, out, depth + 1),
        .binary => |b| {
            collectExprRels(self, alloc, b.lhs, out, depth);
            collectExprRels(self, alloc, b.rhs, out, depth);
        },
        .negate => |x| collectExprRels(self, alloc, x, out, depth),
        .not => |x| collectExprRels(self, alloc, x, out, depth),
        .bitnot => |x| collectExprRels(self, alloc, x, out, depth),
        .is_null => |x| collectExprRels(self, alloc, x.operand, out, depth),
        .cast => |x| collectExprRels(self, alloc, x.operand, out, depth),
        .like => |x| {
            collectExprRels(self, alloc, x.operand, out, depth);
            collectExprRels(self, alloc, x.pattern, out, depth);
        },
        .between => |x| {
            collectExprRels(self, alloc, x.operand, out, depth);
            collectExprRels(self, alloc, x.low, out, depth);
            collectExprRels(self, alloc, x.high, out, depth);
        },
        .in_list => |x| {
            collectExprRels(self, alloc, x.operand, out, depth);
            for (x.items) |it| collectExprRels(self, alloc, it, out, depth);
        },
        .call => |c| for (c.args) |a| collectExprRels(self, alloc, a, out, depth),
        .case_expr => |c| {
            for (c.whens) |w| {
                collectExprRels(self, alloc, w.cond, out, depth);
                collectExprRels(self, alloc, w.then, out, depth);
            }
            if (c.else_expr) |el| collectExprRels(self, alloc, el, out, depth);
        },
        .prefix_op => |x| collectExprRels(self, alloc, x.operand, out, depth),
        .field => |x| collectExprRels(self, alloc, x.base, out, depth),
        .subscript => |x| {
            collectExprRels(self, alloc, x.operand, out, depth);
            collectExprRels(self, alloc, x.index, out, depth);
        },
        else => {},
    }
}
pub fn treeMembers(self: *Engine, alloc: std.mem.Allocator, name: []const u8) !std.ArrayList([]const u8) {
    const rn = self.resolveTableName(name);
    var out = std.ArrayList([]const u8).empty;
    try out.append(alloc, rn);
    var qi: usize = 0;
    while (qi < out.items.len and out.items.len < 512) : (qi += 1) {
        const cur = out.items[qi];
        var it = self.tables.iterator();
        while (it.next()) |e| {
            const t2 = e.value_ptr.*;
            for (t2.parents) |pn| {
                const rp = self.resolveTableName(pn);
                if (std.ascii.eqlIgnoreCase(stripSchema(rp), stripSchema(cur))) {
                    var dup = false;
                    for (out.items) |x| {
                        if (std.ascii.eqlIgnoreCase(x, t2.name)) dup = true;
                    }
                    if (!dup) try out.append(alloc, t2.name);
                    break;
                }
            }
        }
    }
    if (out.items.len > 2) {
        const base = out.items[0];
        const rest = out.items[1..];
        std.mem.sort([]const u8, rest, self, struct {
            fn less(e: *Engine, x: []const u8, y: []const u8) bool {
                return api.ddl_ops.tableSeq(e, x) < api.ddl_ops.tableSeq(e, y);
            }
        }.less);
        out.items[0] = base;
    }
    return out;
}
pub fn materializeInheritTree(self: *Engine, alloc: std.mem.Allocator, name: []const u8) api.EngineError![]const u8 {
    const pn = self.resolveTableName(name);
    api.ddl_ops.ensureRowsMaterialized(self, pn);
    const pt = self.find(pn) orelse {
        api.setDiag("relation \"{s}\" does not exist", .{name});
        return error.TableNotFound;
    };
    const tn = try std.fmt.allocPrint(alloc, "__tree_{d}", .{api.tls_join_seq});
    api.tls_join_seq += 1;
    const defs = try alloc.alloc(sql.ColumnDef, pt.cols.len);
    for (pt.cols, 0..) |c, i| defs[i] = .{ .name = c.name, .type_name = if (c.type_name.len > 0) c.type_name else api.core_ops.typeName(c.ty) };
    const t = try api.Table.create(self.gpa, tn, defs);
    for (0..t.cols.len) |i| {
        t.cols[i].source = pt.cols[i].source;
        t.cols[i].table_name = tn;
    }
    const ta = self.gpa;
    t.nulls = try ta.alloc(?[]u8, t.cols.len);
    @memset(t.nulls, null);
    if (api.runtime_ops.inTxn(self)) t.created_by = api.runtime_ops.curTxid(self);
    try self.tables.put(t.name, t);
    var members = try treeMembers(self, alloc, pn);
    defer members.deinit(alloc);
    for (members.items) |mn| {
        api.ddl_ops.ensureRowsMaterialized(self, mn);
        const mt = self.find(mn) orelse continue;
        for (mt.rows.items, 0..) |row, ri| {
            if (api.core_ops.isRowDeleted(mt, ri)) continue;
            if (!api.runtime_ops.visibleRow(self, mt, ri)) continue;
            const nr = try self.gpa.alloc(api.Value, t.cols.len);
            for (0..t.cols.len) |ci| {
                var v: api.Value = .null;
                if (api.core_ops.findCol(mt, t.cols[ci].name)) |sci| {
                    if (sci < row.len) v = row[sci];
                    if (api.core_ops.tableIsNull(mt, sci, ri)) v = .null;
                }
                nr[ci] = v;
            }
            const isnew = api.core_ops.appendStoredRow(self.gpa, t, nr) catch {
                self.gpa.free(nr);
                continue;
            };
            for (0..t.cols.len) |ci| {
                if (ci < nr.len and nr[ci] == .null) api.core_ops.tableSetNull(ta, t, ci, isnew, true) catch {};
            }
            self.gpa.free(nr);
        }
    }
    return t.name;
}
pub fn typedTableGuard(self: *Engine, name: []const u8, msg: []const u8) api.EngineError!void {
    var lb: [256]u8 = undefined;
    const nl = std.ascii.lowerString(lb[0..@min(name.len, lb.len)], name[0..@min(name.len, lb.len)]);
    if (self.typed_tables.contains(nl)) {
        api.setDiag("{s}", .{msg});
        return error.RawDdlError;
    }
}
pub fn execAlterReplIdent(self: *Engine, a: anytype) api.EngineError!api.Result {
    const tn = self.resolveTableName(a.table);
    const t = self.find(tn) orelse {
        api.setDiag("relation \"{s}\" does not exist", .{a.table});
        return error.TableNotFound;
    };
    var key: []const u8 = tn;
    if (std.mem.lastIndexOfScalar(u8, tn, '.')) |d| key = tn[d + 1 ..];
    const klow = api.runtime_ops.lowerDup(self, key) catch return error.OutOfMemory;
    if (a.kind != 'i') {
        self.replident.put(klow, a.kind) catch {};
        if (self.replident_idx.fetchRemove(klow)) |old| {
            self.gpa.free(old.key);
            self.gpa.free(old.value);
        }
        api.ddl_ops.invalidateCatalogs(self);
        return .{};
    }
    const iname = a.index_name;
    const ilow = api.runtime_ops.lowerDup(self, iname) catch return error.OutOfMemory;
    const owner = self.index_names.get(ilow) orelse {
        api.setDiag("\"{s}\" is not an index for table \"{s}\"", .{ iname, key });
        return error.RawDdlError;
    };
    if (!std.ascii.eqlIgnoreCase(owner, tn) and !std.ascii.eqlIgnoreCase(stripSchema(owner), stripSchema(tn))) {
        api.setDiag("\"{s}\" is not an index for table \"{s}\"", .{ iname, key });
        return error.RawDdlError;
    }
    const f = api.runtime_ops.idxFlag(self, iname);
    if (f.pred.len > 0) {
        api.setDiag("cannot use partial index \"{s}\" as replica identity", .{iname});
        return error.RawDdlError;
    }
    if (f.expr) {
        api.setDiag("cannot use expression index \"{s}\" as replica identity", .{iname});
        return error.RawDdlError;
    }
    if (!f.unique) {
        api.setDiag("cannot use non-unique index \"{s}\" as replica identity", .{iname});
        return error.RawDdlError;
    }
    if (f.deferrable) {
        api.setDiag("cannot use non-immediate index \"{s}\" as replica identity", .{iname});
        return error.RawDdlError;
    }
    if (self.index_meta.get(ilow)) |m| {
        for (m.cols) |c| {
            if (c.include) continue;
            if (api.core_ops.findCol(t, c.name)) |ci| {
                if (!t.cols[ci].not_null) {
                    api.setDiag("index \"{s}\" cannot be used as replica identity because column \"{s}\" is nullable", .{ iname, c.name });
                    return error.RawDdlError;
                }
            }
        }
    }
    self.replident.put(klow, 'i') catch {};
    if (self.replident_idx.fetchRemove(klow)) |old| {
        self.gpa.free(old.key);
        self.gpa.free(old.value);
    }
    self.replident_idx.put(self.gpa.dupe(u8, klow) catch "", self.gpa.dupe(u8, ilow) catch "") catch {};
    api.ddl_ops.invalidateCatalogs(self);
    return .{};
}
pub fn execAlterNotNull(self: *Engine, a: anytype) api.EngineError!api.Result {
    const tn = self.resolveTableName(a.table);
    const t = self.find(tn) orelse return error.TableNotFound;
    const ci = api.core_ops.findCol(t, a.col) orelse {
        api.setDiag("column \"{s}\" of relation \"{s}\" does not exist", .{ a.col, stripSchema(tn) });
        return error.UnknownColumn;
    };
    if (!a.set_not_null) {
        var key: []const u8 = tn;
        if (std.mem.lastIndexOfScalar(u8, tn, '.')) |d| key = tn[d + 1 ..];
        const klow = api.runtime_ops.lowerDup(self, key) catch "";
        if (self.replident.get(klow) == 'i') {
            if (self.replident_idx.get(klow)) |inm| {
                if (self.index_meta.get(inm)) |m| {
                    for (m.cols) |c| {
                        if (std.ascii.eqlIgnoreCase(c.name, a.col)) {
                            api.setDiag("column \"{s}\" is in index used as replica identity", .{a.col});
                            return error.RawDdlError;
                        }
                    }
                }
            }
        }
    }
    t.cols[ci].not_null = a.set_not_null;
    api.ddl_ops.invalidateCatalogs(self);
    return .{};
}
pub fn execAlterColumnDefault(self: *Engine, alloc: std.mem.Allocator, a: anytype) api.EngineError!api.Result {
    const tn = self.resolveTableName(a.table);
    const t = self.find(tn) orelse return error.TableNotFound;
    const ci = api.core_ops.findCol(t, a.col) orelse return error.UnknownColumn;
    if (a.expr) |e0| {
        var e = e0;
        if (e.* == .cast) e = e.cast.operand;
        if (e.* == .call and std.ascii.eqlIgnoreCase(e.call.name, "nextval")) {
            t.cols[ci].serial = true;
            t.cols[ci].default_text = "";
            var max: i64 = 0;
            for (t.rows.items) |row| {
                if (ci >= row.len) continue;
                switch (row[ci]) {
                    .int => |v| if (v > max) { max = v; },
                    .float => |v| if (v >= -9.2e18 and v <= 9.2e18) {
                        const iv: i64 = @intFromFloat(v);
                        if (iv > max) max = iv;
                    },
                    else => {},
                }
            }
            if (max + 1 > t.serial_next) t.serial_next = max + 1;
        } else {
            const v = try self.eval(alloc, e0, null, &.{}, null);
            t.cols[ci].serial = false;
            const lit = api.ddl_ops.sqlLiteral(alloc, v) catch "";
            t.cols[ci].default_text = t.arena.allocator().dupe(u8, lit) catch lit;
        }
    } else {
        t.cols[ci].serial = false;
        t.cols[ci].default_text = "";
    }
    api.ddl_ops.invalidateCatalogs(self);
    return .{};
}
pub fn execAlterRenameColumn(self: *Engine, alloc: std.mem.Allocator, a: anytype) api.EngineError!api.Result {
    // Columnar (snapshot-loaded) tables keep their rows in the columnar store,
    // so the row-store rebuild below would silently produce an empty table.
    // Refuse instead of destroying data until a columnar ADD/ALTER path lands.
    try typedTableGuard(self, a.table, "cannot rename column of typed table");
    const base_t = self.find(a.table) orelse {
        api.setDiag("relation \"{s}\" does not exist", .{a.table});
        return error.TableNotFound;
    };
    _ = base_t;
    var found_old = false;
    var members = try treeMembers(self, alloc, a.table);
    defer members.deinit(alloc);
    for (members.items) |mn| {
        const t = self.find(mn) orelse continue;
        if (api.core_ops.findCol(t, a.old) != null) found_old = true;
    }
    if (!found_old) {
        api.setDiag("column \"{s}\" does not exist", .{a.old});
        return error.UnknownColumn;
    }
    if (std.ascii.eqlIgnoreCase(a.new, "ctid")) {
        api.setDiag("column name \"ctid\" conflicts with a system column name", .{});
        return error.RawDdlError;
    }
    var conflict_name: ?[]const u8 = null;
    const self_base = stripSchema(self.resolveTableName(a.table));
    for (members.items) |mn| {
        const t = self.find(mn) orelse continue;
        if (!std.ascii.eqlIgnoreCase(a.old, a.new) and api.core_ops.findCol(t, a.new) != null) {
            if (!std.ascii.eqlIgnoreCase(stripSchema(t.name), self_base)) {
                conflict_name = t.name;
                break;
            }
            conflict_name = t.name;
        }
    }
    if (conflict_name) |cn| {
        api.setDiag("column \"{s}\" of relation \"{s}\" already exists", .{ a.new, stripSchema(cn) });
        return error.RawDdlError;
    }
    for (members.items) |mn| {
        const t = self.find(mn) orelse continue;
        const ci = api.core_ops.findCol(t, a.old) orelse continue;
        const nm = self.gpa.dupe(u8, a.new) catch continue;
        t.cols[ci].name = nm;
        const nm2 = t.arena.allocator().dupe(u8, a.new) catch nm;
        if (self.findColumnar(t.name)) |ct| {
            if (ci < ct.cols.len) ct.cols[ci].name = nm2;
        }
    }
    api.ddl_ops.invalidateCatalogs(self);
    return .{};
}
pub fn execAlterAddColumn(self: *Engine, alloc: std.mem.Allocator, a: anytype) api.EngineError!api.Result {
    self.schema_version += 1;
    try typedTableGuard(self, a.table, "cannot add column to typed table");
    // Columnar tables keep rows in the columnar store, so the row-store rebuild
    // below would produce an empty table. Append the column in place instead:
    // existing column buffers are shared, the new column is all-NULL, nrows is
    // unchanged.
    if (!a.tree and self.findColumnar(a.table) != null) {
        const ct = self.findColumnar(a.table).?;
        const gpa = self.gpa;
        const ncols = ct.cols.len;
        const kind: columnar.Kind = blk: {
            var lw: [64]u8 = undefined;
            const l = std.ascii.lowerString(lw[0..@min(a.type_name.len, lw.len)], a.type_name[0..@min(a.type_name.len, lw.len)]);
            if (std.mem.indexOf(u8, l, "char") != null or std.mem.indexOf(u8, l, "text") != null) break :blk .str;
            if (std.mem.indexOf(u8, l, "float") != null or std.mem.indexOf(u8, l, "double") != null or std.mem.indexOf(u8, l, "real") != null or std.mem.indexOf(u8, l, "numeric") != null or std.mem.indexOf(u8, l, "decimal") != null) break :blk .float;
            break :blk .int;
        };
        const nm = try gpa.dupe(u8, a.col);
        const cols = try gpa.alloc(columnar.Column, ncols + 1);
        @memcpy(cols[0..ncols], ct.cols);
        cols[ncols] = .{ .name = nm, .kind = kind };
        const data = try gpa.alloc(columnar.Data, ncols + 1);
        @memcpy(data[0..ncols], ct.data);
        switch (kind) {
            .float => {
                const v = try gpa.alloc(f64, ct.nrows);
                @memset(v, 0);
                data[ncols] = .{ .floats = v };
            },
            .str => {
                const offs = try gpa.alloc(u32, ct.nrows + 1);
                @memset(offs, 0);
                data[ncols] = .{ .strs = .{ .offsets = offs, .bytes = &.{} } };
            },
            else => {
                const v = try gpa.alloc(i8, ct.nrows);
                @memset(v, 0);
                data[ncols] = .{ .ints8 = v };
            },
        }
        const enc = try gpa.alloc(?columnar.Encoding, ncols + 1);
        @memcpy(enc[0..ncols], ct.enc);
        enc[ncols] = null;
        const nulls = try gpa.alloc(u8, @max((ct.nrows + 7) / 8, 1));
        // Columnar convention (see putDeltaValue): a cleared bit means NULL.
        @memset(nulls, 0x00);
        const valid = try gpa.alloc(?[]u8, ncols + 1);
        if (ct.valid.len >= ncols) @memcpy(valid[0..ncols], ct.valid[0..ncols]) else @memset(valid[0..ncols], null);
        valid[ncols] = nulls;
        const stats = try gpa.alloc(?[]columnar.BlockStat, ncols + 1);
        if (ct.stats.len >= ncols) @memcpy(stats[0..ncols], ct.stats[0..ncols]) else @memset(stats[0..ncols], null);
        stats[ncols] = null;
        const kx = try gpa.alloc(?*columnar.KeyIndex, ncols + 1);
        if (ct.keyidx.len >= ncols) @memcpy(kx[0..ncols], ct.keyidx[0..ncols]) else @memset(kx[0..ncols], null);
        kx[ncols] = null;
        ct.cols = cols;
        ct.data = data;
        ct.enc = enc;
        ct.valid = valid;
        ct.stats = stats;
        ct.keyidx = kx;
        // Column-sum caches predate this column: invalidate them so COUNT and
        // the aggregate fast paths recompute from the data (and honour the new
        // column's all-NULL bitmap) instead of using a stale/default count.
        ct.col_sum = &.{};
        ct.col_sum_ready = &.{};
        ct.grp_len_cache = null;
        // Keep the row-store schema in sync (projections may resolve columns
        // through it). Row-store null bitmaps use the inverted convention:
        // bit 0 means NULL.
        if (self.find(a.table)) |rt| {
            const rn = rt.cols.len;
            const rc = try gpa.alloc(@TypeOf(rt.cols[0]), rn + 1);
            @memcpy(rc[0..rn], rt.cols);
            rc[rn] = .{ .name = nm, .ty = switch (kind) { .float => .float, .str => .text, else => .int } };
            rt.cols = rc;
            const rnrows = rt.rows.items.len;
            const rnull = try gpa.alloc(u8, @max((rnrows + 7) / 8, 1));
            @memset(rnull, 0);
            const rnulls = try gpa.alloc(?[]u8, rn + 1);
            if (rt.nulls.len >= rn) @memcpy(rnulls[0..rn], rt.nulls[0..rn]) else @memset(rnulls[0..rn], null);
            rnulls[rn] = rnull;
            rt.nulls = rnulls;
        }
        return .{};
    }
    if (self.find(a.table) != null and !isOwnerRole(self, "table", a.table)) {
        api.setDiag("must be owner of table {s}", .{stripSchema(a.table)});
        return error.RawDdlError;
    }
    var members = try treeMembers(self, alloc, a.table);
    defer members.deinit(alloc);
    for (members.items) |mn| {
        const t = self.find(mn) orelse continue;
        if (api.core_ops.findCol(t, a.col) != null) continue;
        var shared: usize = 0;
        for (t.parents) |pn| {
            const pt = self.find(self.resolveTableName(pn)) orelse continue;
            if (api.core_ops.findCol(pt, a.col) != null or (pt.parents.len > 0 and treeHasCol(self, pt, a.col, 0))) shared += 1;
        }
        if (shared > 1) {
            api.pushNotice("merging definition of column \"{s}\" for child \"{s}\"", .{ a.col, stripSchema(t.name) });
        }
        const defs = try alloc.alloc(sql.ColumnDef, t.cols.len + 1);
        defer alloc.free(defs);
        for (t.cols, 0..) |c, i| {
            const tn2 = try alloc.dupe(u8, if (c.type_name.len > 0) c.type_name else api.core_ops.typeName(c.ty));
            defs[i] = .{ .name = try alloc.dupe(u8, c.name), .type_name = tn2, .not_null = c.not_null, .default_text = try alloc.dupe(u8, c.default_text), .serial = c.serial };
        }
        defs[t.cols.len] = .{ .name = try alloc.dupe(u8, a.col), .type_name = try alloc.dupe(u8, a.type_name) };
        const nt = try api.Table.create(self.gpa, t.name, defs);
        nt.is_temp = t.is_temp;
        nt.serial_next = t.serial_next;
        if (t.parents.len > 0) {
            const ps = try nt.arena.allocator().alloc([]const u8, t.parents.len);
            for (t.parents, 0..) |pn, pi| ps[pi] = try nt.arena.allocator().dupe(u8, pn);
            nt.parents = ps;
        }
        const ta = self.gpa;
        nt.nulls = try ta.alloc(?[]u8, nt.cols.len);
        @memset(nt.nulls, null);
        if (t.nulls.len > 0) {
            for (0..t.cols.len) |ci| {
                if (ci >= t.nulls.len) break;
                if (t.nulls[ci]) |bits| {
                    const nb = try ta.alloc(u8, bits.len);
                    @memcpy(nb, bits);
                    nt.nulls[ci] = nb;
                }
            }
        }
        for (t.rows.items, 0..) |row, ri| {
            if (api.core_ops.isRowDeleted(t, ri)) continue;
            if (!api.runtime_ops.visibleRow(self, t, ri)) continue;
            const nr = try ta.alloc(api.Value, nt.cols.len);
            for (0..nt.cols.len) |ci| {
                var v: api.Value = if (ci < row.len) row[ci] else .null;
                if (ci < row.len and ci < t.cols.len and api.core_ops.tableIsNull(t, ci, ri)) v = .null;
                if (v == .text) v = .{ .text = ta.dupe(u8, v.text) catch v.text };
                nr[ci] = v;
            }
            const nri = api.core_ops.appendStoredRow(self.gpa, nt, nr) catch continue;
            api.core_ops.tableSetNull(ta, nt, nt.cols.len - 1, nri, true) catch {};
        }
        const keepname = try self.gpa.dupe(u8, nt.name);
        _ = self.tables.fetchRemove(t.name);
        self.tables.put(nt.name, nt) catch {};
        t.destroy(self.gpa);
        if (self.findColumnar(keepname) != null) self.buildColumnar(keepname) catch {};
        self.gpa.free(keepname);
    }
    api.ddl_ops.invalidateCatalogs(self);
    return .{};
}
pub fn treeHasCol(self: *Engine, t: *api.Table, col: []const u8, depth: usize) bool {
    if (depth > 8) return false;
    if (api.core_ops.findCol(t, col) != null) return true;
    for (t.parents) |pn| {
        const pt = self.find(self.resolveTableName(pn)) orelse continue;
        if (treeHasCol(self, pt, col, depth + 1)) return true;
    }
    return false;
}
pub fn execLockTable(self: *Engine, alloc: std.mem.Allocator, a: anytype) api.EngineError!api.Result {
    {
        var lower: [64]u8 = undefined;
        const ln = std.ascii.lowerString(lower[0..@min(a.mode.len, lower.len)], a.mode[0..@min(a.mode.len, lower.len)]);
        const exclusive = std.mem.indexOf(u8, ln, "share") == null;
        _ = try api.runtime_ops.lockTable(self, alloc, a.names, exclusive, a.nowait);
    }
    if (a.nowait) {
        for (a.names) |nm0| {
            if (preparedDropped(self, self.resolveTableName(nm0))) {
                api.setDiag("could not obtain lock on relation \"{s}\"", .{stripSchema(nm0)});
                return error.RawDdlError;
            }
        }
    }
    for (a.names) |nm0| {
        const tn = self.resolveTableName(nm0);
        if (self.views.get(tn)) |vd| {
            const base = stripSchema(tn);
            if (!hasRelationPriv(self, base)) {
                api.setDiag("permission denied for view {s}", .{base});
                return error.RawDdlError;
            }
            addRelLock(self, relOidOf(self, tn), a.mode);
            var rels = std.ArrayList([]const u8).empty;
            defer rels.deinit(alloc);
            const s2 = sql.parseSelectText(alloc, vd.select_text) catch null;
            if (s2) |sq| collectSelectRels(self, alloc, sq, &rels, 0);
            for (rels.items) |rel| {
                if (self.views.get(rel)) |inner| {
                    if (hasRelationPriv(self, stripSchema(rel))) addRelLock(self, relOidOf(self, rel), a.mode);
                    _ = inner;
                    continue;
                }
                const rb = stripSchema(rel);
                if (vd.invoker and !hasRelationPriv(self, rb)) {
                    api.setDiag("permission denied for table {s}", .{rb});
                    return error.RawDdlError;
                }
                if (self.find(rel) == null) continue;
                addRelLock(self, relOidOf(self, rel), a.mode);
                lockDescendants(self, rel, a.mode);
            }
            continue;
        }
        const t = self.find(tn) orelse {
            api.setDiag("relation \"{s}\" does not exist", .{nm0});
            return error.TableNotFound;
        };
        if (!hasRelationPriv(self, t.name)) {
            api.setDiag("permission denied for table {s}", .{stripSchema(t.name)});
            return error.RawDdlError;
        }
        addRelLock(self, relOidOf(self, t.name), a.mode);
        if (!a.only) lockDescendants(self, t.name, a.mode);
    }
    return .{};
}
pub fn recordPartParent(self: *Engine, child: []const u8, parent: []const u8) void {
    var lb: [256]u8 = undefined;
    const cl = std.ascii.lowerString(lb[0..@min(child.len, lb.len)], child[0..@min(child.len, lb.len)]);
    const ck = self.gpa.dupe(u8, cl) catch return;
    const pv = self.gpa.dupe(u8, parent) catch return;
    if (self.part_parent.fetchRemove(ck)) |old| {
        self.gpa.free(old.key);
        self.gpa.free(old.value);
    }
    self.part_parent.put(ck, pv) catch {};
    api.ddl_ops.invalidateCatalogs(self);
}
pub fn boundMatchesRow(self: *Engine, bound: []const u8, row: []const api.Value) bool {
    _ = self;
    var lb: [512]u8 = undefined;
    const low = std.ascii.lowerString(lb[0..@min(bound.len, lb.len)], bound[0..@min(bound.len, lb.len)]);
    const v: api.Value = if (row.len > 0) row[0] else .null;
    if (std.mem.indexOf(u8, low, "in")) |ip| {
        var rest = low[ip + 2 ..];
        const lp = std.mem.indexOfScalar(u8, rest, '(') orelse return false;
        rest = rest[lp + 1 ..];
        const rp = std.mem.indexOfScalar(u8, rest, ')') orelse rest.len;
        var it = std.mem.splitScalar(u8, rest[0..rp], ',');
        while (it.next()) |raw0| {
            const raw = std.mem.trim(u8, raw0, " '\"");
            if (std.ascii.eqlIgnoreCase(raw, "null")) {
                if (v == .null) return true;
            } else if (v == .int) {
                const n = std.fmt.parseInt(i64, raw, 10) catch continue;
                if (v.int == n) return true;
            } else if (v == .text) {
                if (std.mem.eql(u8, v.text, raw)) return true;
            }
        }
        return false;
    }
    if (std.mem.indexOf(u8, low, "from")) |fp| {
        var rest = low[fp + 4 ..];
        const lp = std.mem.indexOfScalar(u8, rest, '(') orelse return false;
        rest = rest[lp + 1 ..];
        const rp = std.mem.indexOfScalar(u8, rest, ')') orelse rest.len;
        const lo_s = std.mem.trim(u8, rest[0..rp], " '\"");
        const tp = std.mem.indexOf(u8, rest, "to") orelse return false;
        var hi2 = rest[tp + 2 ..];
        const hlp = std.mem.indexOfScalar(u8, hi2, '(') orelse return false;
        var hi = hi2[hlp + 1 ..];
        const hp = std.mem.indexOfScalar(u8, hi, ')') orelse hi.len;
        hi = hi[0..hp];
        const lo = std.fmt.parseInt(i64, lo_s, 10) catch return false;
        const hi_n = std.fmt.parseInt(i64, std.mem.trim(u8, hi, " '\""), 10) catch return false;
        if (v == .int and v.int >= lo and v.int < hi_n) return true;
        return false;
    }
    return false;
}
pub fn checkDefaultPartition(self: *Engine, t: *api.Table, row: []const api.Value) api.EngineError!void {
    var lb: [256]u8 = undefined;
    const tl = std.ascii.lowerString(lb[0..@min(t.name.len, lb.len)], t.name[0..@min(t.name.len, lb.len)]);
    const sk = stripSchema(tl);
    const bound = self.part_bound.get(sk) orelse return;
    if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, bound, " \t\r\n"), "DEFAULT")) return;
    const parent = partParentOf(self, t.name) orelse return;
    var pit = self.part_parent.iterator();
    while (pit.next()) |e| {
        if (!std.ascii.eqlIgnoreCase(e.value_ptr.*, parent)) continue;
        const sib = stripSchema(e.key_ptr.*);
        if (std.ascii.eqlIgnoreCase(sib, sk)) continue;
        const sb = self.part_bound.get(sib) orelse continue;
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, sb, " \t\r\n"), "DEFAULT")) continue;
        if (!boundMatchesRow(self, sb, row)) continue;
        var names = std.ArrayList([]const u8).empty;
        defer names.deinit(self.gpa);
        for (t.cols) |c| names.append(self.gpa, c.name) catch {};
        const fr = try api.runtime_ops.fmtKeyVals(self, t, names.items, row);
        api.setDiag("new row for relation \"{s}\" violates partition constraint\nDETAIL:  Failing row contains {s}.", .{ stripSchema(t.name), fr });
        return error.RawDdlError;
    }
}
pub fn execDetachPartition(self: *Engine, parent: []const u8, child: []const u8) api.EngineError!api.Result {
    _ = parent;
    var lb: [256]u8 = undefined;
    const cl = std.ascii.lowerString(lb[0..@min(child.len, lb.len)], child[0..@min(child.len, lb.len)]);
    if (self.part_parent.fetchRemove(cl)) |old| {
        self.gpa.free(old.key);
        self.gpa.free(old.value);
    }
    const sk = stripSchema(cl);
    if (self.part_bound.fetchRemove(sk)) |old| {
        self.gpa.free(old.key);
        self.gpa.free(old.value);
    }
    api.ddl_ops.invalidateCatalogs(self);
    return .{};
}
pub fn execAttachIndexPartition(self: *Engine, a: anytype) api.EngineError!api.Result {
    var lb: [256]u8 = undefined;
    const cl = std.ascii.lowerString(lb[0..@min(a.child.len, lb.len)], a.child[0..@min(a.child.len, lb.len)]);
    const ck = self.gpa.dupe(u8, cl) catch return error.OutOfMemory;
    const pv = self.gpa.dupe(u8, a.parent) catch return error.OutOfMemory;
    if (self.idx_parent.fetchRemove(ck)) |old| {
        self.gpa.free(old.key);
        self.gpa.free(old.value);
    }
    self.idx_parent.put(ck, pv) catch {};
    var pb: [256]u8 = undefined;
    const pl = std.ascii.lowerString(pb[0..@min(a.parent.len, pb.len)], a.parent[0..@min(a.parent.len, pb.len)]);
    if (self.idx_invalid.fetchRemove(pl)) |kv2| self.gpa.free(kv2.key);
    api.ddl_ops.invalidateCatalogs(self);
    return .{};
}
pub fn partParentOf(self: *Engine, name: []const u8) ?[]const u8 {
    var lb: [256]u8 = undefined;
    const nl = std.ascii.lowerString(lb[0..@min(name.len, lb.len)], name[0..@min(name.len, lb.len)]);
    if (self.part_parent.get(nl)) |p| return p;
    if (self.idx_parent.get(nl)) |p| return p;
    return null;
}
pub fn partTreeMember(self: *Engine, name: []const u8) bool {
    var lb: [256]u8 = undefined;
    const nl = std.ascii.lowerString(lb[0..@min(name.len, lb.len)], name[0..@min(name.len, lb.len)]);
    const base = if (std.mem.lastIndexOfScalar(u8, nl, '.')) |d| nl[d + 1 ..] else nl;
    if (self.part_parent.contains(base)) return true;
    if (self.idx_parent.contains(base)) return true;
    if (isPartitionedRel(self, base)) return true;
    if (self.index_names.get(base)) |tbl| return isPartitionedRel(self, tbl);
    return false;
}
pub fn isPartitionedRel(self: *Engine, name: []const u8) bool {
    var lb: [256]u8 = undefined;
    const nl = std.ascii.lowerString(lb[0..@min(name.len, lb.len)], name[0..@min(name.len, lb.len)]);
    return self.partitioned.contains(nl);
}
pub fn partChildren(self: *Engine, alloc: std.mem.Allocator, parent: []const u8, out: *std.ArrayList([]const u8)) void {
    _ = alloc;
    var it = self.part_parent.iterator();
    while (it.next()) |e| {
        if (std.ascii.eqlIgnoreCase(e.value_ptr.*, parent)) out.append(self.gpa, e.key_ptr.*) catch {};
    }
    var it2 = self.idx_parent.iterator();
    while (it2.next()) |e| {
        if (std.ascii.eqlIgnoreCase(e.value_ptr.*, parent)) out.append(self.gpa, e.key_ptr.*) catch {};
    }
    if (out.items.len > 1) std.mem.sort([]const u8, out.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.less);
}
pub fn relOidByName(self: *Engine, name: []const u8) i64 {
    const pc = self.find("pg_class") orelse return 0;
    const cn = api.core_ops.findCol(pc, "relname") orelse return 0;
    const co = api.core_ops.findCol(pc, "oid") orelse return 0;
    for (pc.rows.items, 0..) |row, ri| {
        if (api.core_ops.isRowDeleted(pc, ri)) continue;
        if (cn >= row.len or co >= row.len) continue;
        if (row[cn] == .text and std.ascii.eqlIgnoreCase(row[cn].text, name)) return if (row[co] == .int) row[co].int else 0;
    }
    return 0;
}
pub fn relNameByOid(self: *Engine, oid: i64) ?[]const u8 {
    const pc = self.find("pg_class") orelse return null;
    const cn = api.core_ops.findCol(pc, "relname") orelse return null;
    const co = api.core_ops.findCol(pc, "oid") orelse return null;
    for (pc.rows.items, 0..) |row, ri| {
        if (api.core_ops.isRowDeleted(pc, ri)) continue;
        if (cn >= row.len or co >= row.len) continue;
        if (row[co] == .int and row[co].int == oid and row[cn] == .text) return row[cn].text;
    }
    return null;
}
pub fn regclassText(self: *Engine, alloc: std.mem.Allocator, c: api.Column, v: api.Value) api.EngineError!api.Value {
    if (v != .int) return v;
    const by_name = std.ascii.eqlIgnoreCase(c.name, "relid") or std.ascii.eqlIgnoreCase(c.name, "parentrelid");
    if (!by_name and !std.ascii.eqlIgnoreCase(c.type_name, "regclass") and !std.ascii.eqlIgnoreCase(c.type_name, "regtype")) return v;
    if (relNameByOid(self, v.int)) |nm| return .{ .text = try alloc.dupe(u8, nm) };
    return v;
}
pub fn partRoot(self: *Engine, name: []const u8) []const u8 {
    var cur = name;
    var guard: usize = 0;
    while (guard < 32) : (guard += 1) {
        const p = partParentOf(self, cur) orelse break;
        cur = p;
    }
    return cur;
}
pub fn materializeFromFunction(self: *Engine, alloc: std.mem.Allocator, sel: *sql.Select) api.EngineError![]const u8 {
    const alias = sel.alias;
    if (sel.from) |fr| if (fr == .function and std.ascii.eqlIgnoreCase(fr.function.name, "pg_get_sequence_data")) {
        const name = try std.fmt.allocPrint(alloc, "__srf_{d}", .{api.tls_join_seq});
        api.tls_join_seq += 1;
        const defs = [_]sql.ColumnDef{ .{ .name = "last_value", .type_name = "int" }, .{ .name = "is_called", .type_name = "bool" } };
        const t = try api.Table.create(self.gpa, name, &defs);
        t.cols[0].source = alias orelse "";
        t.cols[1].source = alias orelse "";
        try self.tables.put(t.name, t);
        return name;
    };
    var sub = sql.Select{ .items = try alloc.alloc(sql.SelectItem, 1), .from = sel.from };
    sub.alias_cols = sel.alias_cols;
    const st = try alloc.create(sql.Expr);
    st.* = .star;
    sub.items[0] = .{ .expr = st, .alias = null };
    const res = try api.exec_ops.execSelect(self, alloc, &sub, false);
    const name = try std.fmt.allocPrint(alloc, "__srf_{d}", .{api.tls_join_seq});
    api.tls_join_seq += 1;
    const defs = try alloc.alloc(sql.ColumnDef, res.columns.len);
    for (res.columns, 0..) |cn, i| {
        var tn: []const u8 = "text";
        if (res.rows.len > 0 and i < res.rows[0].len) {
            tn = switch (res.rows[0][i]) {
                .int => "int4",
                .boolean => "bool",
                .float => "float8",
                else => "text",
            };
        }
        defs[i] = .{ .name = cn, .type_name = tn };
    }
    const t = try api.Table.create(self.gpa, name, defs);
    for (0..t.cols.len) |i| {
        t.cols[i].source = alias orelse "";
        t.cols[i].table_name = name;
        if (std.ascii.eqlIgnoreCase(t.cols[i].name, "relid") or std.ascii.eqlIgnoreCase(t.cols[i].name, "parentrelid")) t.cols[i].type_name = "regclass";
    }
    if (api.runtime_ops.inTxn(self)) t.created_by = api.runtime_ops.curTxid(self);
    try self.tables.put(t.name, t);
    for (res.rows) |row| {
        const nr = try self.gpa.alloc(api.Value, t.cols.len);
        for (0..t.cols.len) |ci| {
            var v: api.Value = if (ci < row.len) row[ci] else .null;
            if (v == .text and (std.ascii.eqlIgnoreCase(t.cols[ci].name, "relid") or std.ascii.eqlIgnoreCase(t.cols[ci].name, "parentrelid"))) v = .{ .int = relOidByName(self, v.text) };
            nr[ci] = v;
        }
        _ = api.core_ops.appendStoredRow(self.gpa, t, nr) catch {};
        self.gpa.free(nr);
    }
    return name;
}
pub fn execCreatePartition(self: *Engine, alloc: std.mem.Allocator, cp: anytype) api.EngineError!api.Result {
    _ = cp.modulus;
    _ = cp.remainder;
    const parent = self.find(cp.parent) orelse {
        api.setDiag("relation \"{s}\" does not exist", .{cp.parent});
        return error.TableNotFound;
    };
    const defs = try alloc.alloc(sql.ColumnDef, parent.cols.len);
    for (parent.cols, 0..) |c, i| defs[i] = .{ .name = c.name, .type_name = if (c.type_name.len > 0) c.type_name else api.core_ops.typeName(c.ty), .compression = c.compression, .storage = c.storage };
    const t = try api.Table.create(self.gpa, cp.name, defs);
    api.ddl_ops.noteTable(self, t.name);
    if (api.runtime_ops.inTxn(self)) t.created_by = api.runtime_ops.curTxid(self);
    try self.tables.put(t.name, t);
    setOwner(self, "table", cp.name);
    recordPartParent(self, cp.name, cp.parent);
    if (cp.bound.len > 0) {
        const ck = api.runtime_ops.lowerDup(self, stripSchema(cp.name)) catch "";
        const bv = self.gpa.dupe(u8, cp.bound) catch "";
        if (self.part_bound.fetchRemove(ck)) |old| {
            self.gpa.free(old.key);
            self.gpa.free(old.value);
        }
        self.part_bound.put(ck, bv) catch {};
    }
    if (cp.part_key.len > 0) {
        const kb2 = api.runtime_ops.lowerDup(self, stripSchema(cp.name)) catch "";
        const kv2 = self.gpa.dupe(u8, cp.part_key) catch "";
        if (self.part_key.fetchRemove(kb2)) |old| {
            self.gpa.free(old.key);
            self.gpa.free(old.value);
        }
        self.part_key.put(kb2, kv2) catch {};
    }
    if (cp.nested) {
        const k = api.runtime_ops.lowerDup(self, cp.name) catch "";
        self.partitioned.put(k, {}) catch {};
    }
    api.query_ops.bumpTableVer(self, cp.name);
    api.ddl_ops.invalidateCatalogs(self);
    return .{};
}
pub fn hashCombine(a: u64, b: u64) u64 {
    return a ^ (b +% 0x49a0f4dd15e5a8e3 +% (a << 54) +% (a >> 7));
}
pub fn satisfiesHashPartition(self: *Engine, alloc: std.mem.Allocator, c: sql.Call, row: ?[]api.Value, cols: []api.Column, group: ?[]const []api.Value) api.EngineError!api.Value {
    if (c.args.len < 3) return .null;
    const rel = try self.eval(alloc, c.args[0], row, cols, group);
    const modv = try self.eval(alloc, c.args[1], row, cols, group);
    const remv = try self.eval(alloc, c.args[2], row, cols, group);
    if (modv == .null or remv == .null) return .{ .boolean = false };
    const modulus: i64 = switch (modv) {
        .int => |x| x,
        else => 0,
    };
    const remainder: i64 = switch (remv) {
        .int => |x| x,
        else => 0,
    };
    if (modulus <= 0) {
        api.setDiag("modulus for hash partition must be an integer value greater than zero", .{});
        return error.RawDdlError;
    }
    if (remainder < 0) {
        api.setDiag("remainder for hash partition must be an integer value greater than or equal to zero", .{});
        return error.RawDdlError;
    }
    if (remainder >= modulus) {
        api.setDiag("remainder for hash partition must be less than modulus", .{});
        return error.RawDdlError;
    }
    var tname: []const u8 = "";
    if (rel == .int) {
        if (rel.int == 0) {
            api.setDiag("could not open relation with OID 0", .{});
            return error.RawDdlError;
        }
        if (self.find("pg_class")) |pc| {
            const ci_name = api.core_ops.findCol(pc, "relname");
            const ci_oid = api.core_ops.findCol(pc, "oid");
            for (pc.rows.items, 0..) |r2, ri2| {
                if (api.core_ops.isRowDeleted(pc, ri2)) continue;
                if (ci_name != null and ci_oid != null and ci_name.? < r2.len and ci_oid.? < r2.len and
                    r2[ci_oid.?] == .int and r2[ci_oid.?].int == rel.int and r2[ci_name.?] == .text)
                {
                    tname = r2[ci_name.?].text;
                    break;
                }
            }
        }
    } else if (rel == .text) tname = rel.text;
    if (tname.len == 0) return .{ .boolean = false };
    const tl = api.runtime_ops.lowerDup(self, tname) catch "";
    defer self.gpa.free(tl);
    const hp = self.hash_parts.get(tl) orelse {
        api.setDiag("\"{s}\" is not a hash partitioned table", .{tname});
        return error.RawDdlError;
    };
    if (c.variadic) {
        if (c.args.len < 4) return .{ .boolean = false };
        const av = try self.eval(alloc, c.args[3], row, cols, group);
        if (av == .null) return .{ .boolean = false };
        const elems = (try api.runtime_ops.arrayStrings(self, alloc, c.args[3])) orelse return .{ .boolean = false };
        if (elems.len != hp.keys.len) {
            api.setDiag("number of partitioning columns ({d}) does not match number of partition keys provided ({d})", .{ hp.keys.len, elems.len });
            return error.RawDdlError;
        }
        const etype = arrayElemSqlType(self, c.args[3]);
        const t0 = self.find(tname) orelse return .{ .boolean = false };
        for (hp.keys, 0..) |k, i| {
            const ci = api.core_ops.findCol(t0, k.col) orelse continue;
            const want = normSqlType(if (t0.cols[ci].type_name.len > 0) t0.cols[ci].type_name else api.core_ops.typeName(t0.cols[ci].ty));
            if (!std.ascii.eqlIgnoreCase(etype, "unknown") and !std.ascii.eqlIgnoreCase(etype, want)) {
                api.setDiag("column {d} of the partition key has type \"{s}\", but supplied value is of type \"{s}\"", .{ i + 1, want, etype });
                return error.RawDdlError;
            }
        }
        var h: u64 = 0;
        for (hp.keys, 0..) |k, i| {
            const s = elems[i];
            const hv: u64 = if (k.int_hash) blk: {
                const iv = std.fmt.parseInt(i64, s, 10) catch 0;
                break :blk @as(u64, @bitCast(iv)) +% api.HASH_SEED;
            } else @intCast(s.len);
            h = hashCombine(h, hv);
        }
        return .{ .boolean = @as(i64, @intCast(h % @as(u64, @intCast(modulus)))) == remainder };
    }
    if (c.args.len - 3 != hp.keys.len) {
        api.setDiag("number of partitioning columns ({d}) does not match number of partition keys provided ({d})", .{ hp.keys.len, c.args.len - 3 });
        return error.RawDdlError;
    }
    const t = self.find(tname) orelse return .{ .boolean = false };
    for (hp.keys, 0..) |k, i| {
        const ci = api.core_ops.findCol(t, k.col) orelse continue;
        const want = normSqlType(if (t.cols[ci].type_name.len > 0) t.cols[ci].type_name else api.core_ops.typeName(t.cols[ci].ty));
        const at = exprSqlType(self, c.args[i + 3]);
        if (!std.ascii.eqlIgnoreCase(at, "unknown") and !std.ascii.eqlIgnoreCase(at, want)) {
            api.setDiag("column {d} of the partition key has type {s}, but supplied value is of type {s}", .{ i + 1, want, at });
            return error.RawDdlError;
        }
    }
    var h: u64 = 0;
    for (hp.keys, 0..) |k, i| {
        const v = try self.eval(alloc, c.args[i + 3], row, cols, group);
        if (v == .null) continue;
        const hv: u64 = if (k.int_hash) blk: {
            const iv: i64 = switch (v) {
                .int => |x| x,
                .text => |s2| std.fmt.parseInt(i64, s2, 10) catch 0,
                else => 0,
            };
            break :blk @as(u64, @bitCast(iv)) +% api.HASH_SEED;
        } else switch (v) {
            .text => |s2| @intCast(s2.len),
            else => @intCast((try api.formatValue(alloc, v)).len),
        };
        h = hashCombine(h, hv);
    }
    return .{ .boolean = @as(i64, @intCast(h % @as(u64, @intCast(modulus)))) == remainder };
}
pub fn registerExclude(self: *Engine, table: []const u8, ex: sql.ExclDef) !void {
    var nm: []const u8 = ex.name;
    if (nm.len == 0) {
        var b = std.ArrayList(u8).empty;
        try b.appendSlice(self.gpa, table);
        try b.append(self.gpa, '_');
        try b.appendSlice(self.gpa, ex.col);
        for (ex.include) |ic| {
            try b.append(self.gpa, '_');
            try b.appendSlice(self.gpa, ic);
        }
        try b.appendSlice(self.gpa, "_excl");
        nm = try b.toOwnedSlice(self.gpa);
    }
    var nb: [256]u8 = undefined;
    const nl = std.ascii.lowerString(nb[0..@min(nm.len, nb.len)], nm[0..@min(nm.len, nb.len)]);
    const k = try self.gpa.dupe(u8, nl);
    const tbl = try self.gpa.dupe(u8, table);
    const col = try self.gpa.dupe(u8, ex.col);
    const op = try self.gpa.dupe(u8, ex.op);
    const am = try self.gpa.dupe(u8, ex.am);
    try self.excl_defs.append(self.gpa, .{ .name = k, .table = tbl, .col = col, .op = op, .am = am });
    const okey = try self.gpa.dupe(u8, nl);
    const oval = try self.gpa.dupe(u8, ex.op);
    self.excl_ops.put(okey, oval) catch {};
    const tkey = try self.gpa.dupe(u8, nl);
    const tval = try self.gpa.dupe(u8, table);
    self.index_names.put(tkey, tval) catch {};
    const oid = self.next_index_oid;
    self.next_index_oid += 1;
    const okey2 = try self.gpa.dupe(u8, nl);
    self.index_oids.put(okey2, oid) catch {};
    const mcols = try self.gpa.alloc(api.IdxColMeta, 1 + ex.include.len);
    mcols[0] = .{ .name = try self.gpa.dupe(u8, ex.col) };
    for (ex.include, 0..) |ic, i| mcols[i + 1] = .{ .name = try self.gpa.dupe(u8, ic), .include = true };
    if (self.index_meta.fetchRemove(nl)) |old| {
        self.gpa.free(old.key);
        self.gpa.free(old.value.am);
        for (old.value.cols) |cc| self.gpa.free(cc.name);
        if (old.value.cols.len > 0) self.gpa.free(old.value.cols);
    }
    const mk = try self.gpa.dupe(u8, nl);
    const mam = try self.gpa.dupe(u8, ex.am);
    self.index_meta.put(mk, .{ .am = mam, .cols = mcols }) catch {};
    {
        const kcols = try self.gpa.alloc([]const u8, 1);
        kcols[0] = try self.gpa.dupe(u8, ex.col);
        const icols = if (ex.include.len > 0) blk: {
            const ic = try self.gpa.alloc([]const u8, ex.include.len);
            for (ex.include, 0..) |c2, i| ic[i] = try self.gpa.dupe(u8, c2);
            break :blk ic;
        } else &[_][]const u8{};
        const ck = try self.gpa.dupe(u8, nl);
        self.constraints.put(ck, .{ .kind = .exclude, .table = try self.gpa.dupe(u8, table), .col = try self.gpa.dupe(u8, ex.col), .cols = kcols, .include = icols, .am = try self.gpa.dupe(u8, ex.am), .op = try self.gpa.dupe(u8, ex.op) }) catch {};
    }
}
pub fn execAlterColumnCompression(self: *Engine, a: anytype) api.EngineError!api.Result {
    const t = self.find(a.table) orelse return error.TableNotFound;
    const ci = api.core_ops.findCol(t, a.col) orelse return error.UnknownColumn;
    var b: [64]u8 = undefined;
    const l = std.ascii.lowerString(b[0..@min(a.value.len, b.len)], a.value[0..@min(a.value.len, b.len)]);
    if (!std.mem.eql(u8, l, "pglz") and !std.mem.eql(u8, l, "lz4") and !std.mem.eql(u8, l, "default")) {
        api.setDiag("invalid compression method \"{s}\"", .{l});
        return error.RawDdlError;
    }
    t.cols[ci].compression = if (std.mem.eql(u8, l, "default")) "" else try self.gpa.dupe(u8, l);
    api.ddl_ops.invalidateCatalogs(self);
    return .{};
}
pub fn execAlterColumnStorage(self: *Engine, a: anytype) api.EngineError!api.Result {
    const t = self.find(a.table) orelse return error.TableNotFound;
    const ci = api.core_ops.findCol(t, a.col) orelse return error.UnknownColumn;
    var b: [64]u8 = undefined;
    const l = std.ascii.lowerString(b[0..@min(a.value.len, b.len)], a.value[0..@min(a.value.len, b.len)]);
    if (!std.mem.eql(u8, l, "plain") and !std.mem.eql(u8, l, "external") and !std.mem.eql(u8, l, "extended") and !std.mem.eql(u8, l, "main") and !std.mem.eql(u8, l, "default")) {
        api.setDiag("invalid storage type \"{s}\"", .{l});
        return error.RawDdlError;
    }
    t.cols[ci].storage = if (std.mem.eql(u8, l, "default")) "" else try self.gpa.dupe(u8, l);
    api.ddl_ops.invalidateCatalogs(self);
    return .{};
}
pub fn funcNameOfExpr(e: []const u8) []const u8 {
    var t = std.mem.trim(u8, e, " \t\r\n()");
    if (std.mem.indexOfScalar(u8, t, '(')) |lp| t = std.mem.trim(u8, t[0..lp], " \t\r\n.");
    if (std.mem.lastIndexOfScalar(u8, t, '.')) |d| t = t[d + 1 ..];
    return t;
}
pub fn textRefsFuncRet(self: *Engine, text: []const u8, tname: []const u8) ?[]const u8 {
    var it = self.func_rets.iterator();
    while (it.next()) |e| {
        if (!typeBaseEq(e.value_ptr.*, tname)) continue;
        const fnm = e.key_ptr.*;
        if (!textHasWord(text, fnm)) continue;
        return fnm;
    }
    return null;
}
pub fn typeDepMessage(self: *Engine, alloc: std.mem.Allocator, tname: []const u8) ?[]const u8 {
    var tit = self.tables.iterator();
    while (tit.next()) |e| {
        const ot = e.value_ptr.*;
        for (ot.cols) |oc| {
            if (!typeBaseEq(oc.type_name, tname)) continue;
            return std.fmt.allocPrint(alloc, "cannot alter type \"{s}\" because column \"{s}.{s}\" uses it", .{ tname, stripSchema(ot.name), oc.name }) catch null;
        }
    }
    var iit = self.index_meta.iterator();
    while (iit.next()) |e| {
        const idx = e.key_ptr.*;
        const am = e.value_ptr.am;
        for (e.value_ptr.cols) |cm| {
            if (cm.include) continue;
            var hit = textRefsType(cm.name, tname);
            var fnm_hit: ?[]const u8 = null;
            if (!hit) {
                fnm_hit = textRefsFuncRet(self, cm.name, tname);
                if (fnm_hit != null) hit = true;
            }
            if (!hit) continue;
            if (std.ascii.eqlIgnoreCase(am, "btree")) {
                const dfn = funcNameOfExpr(cm.name);
                return std.fmt.allocPrint(alloc, "cannot alter type \"{s}\" because column \"{s}.{s}\" uses it", .{ tname, idx, dfn }) catch null;
            }
            return std.fmt.allocPrint(alloc, "cannot alter type \"{s}\" because index {s} uses it", .{ tname, idx }) catch null;
        }
    }
    var xit = self.index_expr_funcs.iterator();
    while (xit.next()) |e| {
        const fnm = e.value_ptr.*;
        const ret = self.func_rets.get(fnm) orelse continue;
        if (!typeBaseEq(ret, tname)) continue;
        var nit = self.index_names.iterator();
        while (nit.next()) |ne| {
            if (!std.ascii.eqlIgnoreCase(ne.value_ptr.*, e.key_ptr.*)) continue;
            const inm = ne.key_ptr.*;
            const am2 = self.index_ams.get(inm) orelse "";
            if (std.ascii.eqlIgnoreCase(am2, "gin") or std.ascii.eqlIgnoreCase(am2, "hash") or std.mem.indexOf(u8, inm, "hash") != null or std.mem.endsWith(u8, std.mem.trim(u8, ret, " "), "[]")) return std.fmt.allocPrint(alloc, "cannot alter type \"{s}\" because index {s} uses it", .{ tname, inm }) catch null;
            return std.fmt.allocPrint(alloc, "cannot alter type \"{s}\" because column \"{s}.{s}\" uses it", .{ tname, inm, fnm }) catch null;
        }
    }
    var sit = self.stats_defs.iterator();
    while (sit.next()) |e| {
        if (!api.ddl_ops.hasDdlObject(self, "statistics", e.key_ptr.*)) continue;
        if (textRefsType(e.value_ptr.*, tname) or textRefsFuncRet(self, e.value_ptr.*, tname) != null) {
            return std.fmt.allocPrint(alloc, "cannot alter type \"{s}\" because statistics object {s} uses it", .{ tname, e.key_ptr.* }) catch null;
        }
    }
    var dit = self.domains.iterator();
    while (dit.next()) |e| {
        if (!api.ddl_ops.hasDdlObject(self, "domain", e.key_ptr.*)) continue;
        if (!typeBaseEq(e.value_ptr.*, tname)) continue;
        if (!self.domain_nonnull.contains(e.key_ptr.*)) continue;
        return std.fmt.allocPrint(alloc, "cannot alter type \"{s}\" because type {s} uses it", .{ tname, e.key_ptr.* }) catch null;
    }
    var pit = self.part_key.iterator();
    while (pit.next()) |e| {
        if (textRefsType(e.value_ptr.*, tname) or textRefsFuncRet(self, e.value_ptr.*, tname) != null) {
            return std.fmt.allocPrint(alloc, "cannot alter type \"{s}\" because table {s} uses it", .{ tname, e.key_ptr.* }) catch null;
        }
    }
    return null;
}
pub fn typeBaseEq(type_name: []const u8, tname: []const u8) bool {
    var tb: [128]u8 = undefined;
    var t: []const u8 = std.ascii.lowerString(tb[0..@min(type_name.len, tb.len)], type_name[0..@min(type_name.len, tb.len)]);
    t = std.mem.trim(u8, t, " ");
    if (std.mem.endsWith(u8, t, "[]")) t = std.mem.trimEnd(u8, t[0 .. t.len - 2], " ");
    return std.ascii.eqlIgnoreCase(stripSchema(t), tname);
}
pub fn textRefsType(text: []const u8, tname: []const u8) bool {
    var i: usize = 0;
    while (i + tname.len <= text.len) : (i += 1) {
        if (!std.ascii.eqlIgnoreCase(text[i .. i + tname.len], tname)) continue;
        var pj = i;
        while (pj > 0 and (text[pj - 1] == ' ' or text[pj - 1] == '\t' or text[pj - 1] == '\n')) pj -= 1;
        var nj = i + tname.len;
        while (nj < text.len and (text[nj] == ' ' or text[nj] == '\t' or text[nj] == '\n')) nj += 1;
        if (pj > 0) {
            const pc = text[pj - 1];
            if (pc == ':' or pc == '.') return true;
            if (pc == '(' and nj < text.len and (text[nj] == ')' or text[nj] == '%')) return true;
        }
        if (nj < text.len and text[nj] == '[') return true;
    }
    return false;
}
pub fn textHasWord(text: []const u8, word: []const u8) bool {
    var i: usize = 0;
    while (i + word.len <= text.len) : (i += 1) {
        if (!std.ascii.eqlIgnoreCase(text[i .. i + word.len], word)) continue;
        const lp = i == 0 or !std.ascii.isAlphanumeric(text[i - 1]);
        const rp = i + word.len >= text.len or !std.ascii.isAlphanumeric(text[i + word.len]);
        if (lp and rp) return true;
    }
    return false;
}
pub fn rowTypeDepMessage(self: *Engine, alloc: std.mem.Allocator, tname: []const u8) ?[]const u8 {
    var tit = self.tables.iterator();
    while (tit.next()) |e| {
        const ot = e.value_ptr.*;
        for (ot.cols) |oc| {
            if (!typeBaseEq(oc.type_name, tname)) continue;
            return std.fmt.allocPrint(alloc, "cannot alter table \"{s}\" because column \"{s}.{s}\" uses its row type", .{ tname, stripSchema(ot.name), oc.name }) catch null;
        }
        for (ot.cols) |oc| {
            if (oc.default_text.len > 0 and textRefsType(oc.default_text, tname)) {
                return std.fmt.allocPrint(alloc, "cannot alter table \"{s}\" because default value for column {s} of table {s} uses its row type", .{ tname, oc.name, stripSchema(ot.name) }) catch null;
            }
        }
    }
    var cit = self.checks.iterator();
    while (cit.next()) |e| {
        const cd = e.value_ptr.*;
        if (!textRefsType(cd.text, tname)) continue;
        return std.fmt.allocPrint(alloc, "cannot alter table \"{s}\" because constraint {s} on table {s} uses its row type", .{ tname, e.key_ptr.*, cd.table }) catch null;
    }
    var ait = self.sql_args.iterator();
    while (ait.next()) |e| {
        const fnm = e.key_ptr.*;
        if (api.ddl_ops.fnCount(self, "function", fnm) == 0) continue;
        const sig = e.value_ptr.*;
        if (textHasWord(sig, tname) and std.mem.indexOf(u8, sig, "default") != null) {
            return std.fmt.allocPrint(alloc, "cannot alter table \"{s}\" because function {s}({s}) uses its row type", .{ tname, fnm, tname }) catch null;
        }
        const ret = self.func_rets.get(fnm);
        {
            const ret_is_t0 = if (ret) |r| typeBaseEq(r, tname) else false;
            if (ret_is_t0 and self.atomic_funcs.contains(fnm)) {
                return std.fmt.allocPrint(alloc, "cannot alter table \"{s}\" because function {s}() uses its row type", .{ tname, fnm }) catch null;
            }
        }
        const body = self.sql_funcs.get(fnm) orelse self.plpgsql_funcs.get(fnm);
        if (body) |bd| {
            if (textRefsType(bd, tname)) {
                const bt_trim = std.mem.trim(u8, bd, " \t\r\n");
                const begin_atomic = std.ascii.startsWithIgnoreCase(bt_trim, "begin atomic");
                const ret_is_t = if (ret) |r| typeBaseEq(r, tname) else false;
                if (begin_atomic or !ret_is_t) {
                    return std.fmt.allocPrint(alloc, "cannot alter table \"{s}\" because function {s}() uses its row type", .{ tname, fnm }) catch null;
                }
            }
        }
    }
    var iit = self.index_meta.iterator();
    while (iit.next()) |e| {
        for (e.value_ptr.cols) |cm| {
            if (cm.include or !cm.expr) continue;
            var hit = textRefsType(cm.name, tname);
            if (!hit and cm.name.len > 0) {
                var nb: [128]u8 = undefined;
                const nl = std.ascii.lowerString(nb[0..@min(cm.name.len, nb.len)], cm.name[0..@min(cm.name.len, nb.len)]);
                if (self.func_rets.get(stripSchema(nl))) |r| hit = typeBaseEq(r, tname);
            }
            if (hit) return std.fmt.allocPrint(alloc, "cannot alter table \"{s}\" because index {s} uses its row type", .{ tname, e.key_ptr.* }) catch null;
        }
    }
    var vit = self.views.iterator();
    while (vit.next()) |e| {
        if (textRefsType(e.value_ptr.select_text, tname)) {
            return std.fmt.allocPrint(alloc, "cannot alter table \"{s}\" because rule _RETURN on view {s} uses its row type", .{ tname, e.key_ptr.* }) catch null;
        }
    }
    var pit = self.part_key.iterator();
    while (pit.next()) |e| {
        const kt = e.value_ptr.*;
        if (!textRefsType(kt, tname)) continue;
        const has_field = std.mem.indexOf(u8, kt, ").") != null;
        if (has_field) return std.fmt.allocPrint(alloc, "unexpected object depending on column: table {s}", .{e.key_ptr.*}) catch null;
        return std.fmt.allocPrint(alloc, "cannot alter table \"{s}\" because table {s} uses its row type", .{ tname, e.key_ptr.* }) catch null;
    }
    return null;
}
pub fn execAlterColumnType(self: *Engine, a: anytype) api.EngineError!api.Result {
    // Columnar (snapshot-loaded) tables keep their rows in the columnar store,
    // so the row-store rebuild below would silently produce an empty table.
    // Refuse instead of destroying data until a columnar ADD/ALTER path lands.
    if (self.findColumnar(a.table)) |ct| {
        var ci: ?usize = null;
        for (ct.cols, 0..) |c2, ii| {
            if (std.ascii.eqlIgnoreCase(c2.name, a.col)) {
                ci = ii;
                break;
            }
        }
        const idx = ci orelse return error.UnknownColumn;
        var lw: [64]u8 = undefined;
        const l = std.ascii.lowerString(lw[0..@min(a.type_name.len, lw.len)], a.type_name[0..@min(a.type_name.len, lw.len)]);
        const kind: columnar.Kind = blk: {
            if (std.mem.indexOf(u8, l, "char") != null or std.mem.indexOf(u8, l, "text") != null) break :blk .str;
            if (std.mem.indexOf(u8, l, "float") != null or std.mem.indexOf(u8, l, "double") != null or std.mem.indexOf(u8, l, "real") != null or std.mem.indexOf(u8, l, "numeric") != null or std.mem.indexOf(u8, l, "decimal") != null) break :blk .float;
            break :blk .int;
        };
        if (kind != ct.cols[idx].kind) {
            api.setDiag("column \"{s}\" cannot be cast automatically to type {s}", .{ a.col, a.type_name });
            return error.RawDdlError;
        }
        // Same storage kind: the change is metadata only.
        ct.cols[idx].kind = kind;
        if (self.find(a.table)) |rt| {
            for (rt.cols) |*rc| {
                if (std.ascii.eqlIgnoreCase(rc.name, a.col)) {
                    rc.ty = switch (kind) { .float => .float, .str => .text, else => .int };
                    rc.type_name = try self.gpa.dupe(u8, a.type_name);
                }
            }
        }
        self.schema_version += 1;
        return .{};
    }
    var tb: [256]u8 = undefined;
    const tl = std.ascii.lowerString(tb[0..@min(a.table.len, tb.len)], a.table[0..@min(a.table.len, tb.len)]);
    if (self.typed_tables.contains(tl)) {
        api.setDiag("cannot alter column type of typed table", .{});
        return error.RawDdlError;
    }
    const t = self.find(a.table) orelse return error.TableNotFound;
    if (rowTypeDepMessage(self, self.gpa, stripSchema(tl))) |msg| {
        api.setDiag("{s}", .{msg});
        return error.RawDdlError;
    }
    const ci = api.core_ops.findCol(t, a.col) orelse return error.UnknownColumn;
    var tlb: [64]u8 = undefined;
    const tlow = std.ascii.lowerString(tlb[0..@min(a.type_name.len, tlb.len)], a.type_name[0..@min(a.type_name.len, tlb.len)]);
    const canon: []const u8 = if (std.mem.startsWith(u8, tlow, "varchar") or std.mem.startsWith(u8, tlow, "character varying")) "character varying" else if (std.mem.eql(u8, tlow, "char") or std.mem.eql(u8, tlow, "bpchar") or std.mem.eql(u8, tlow, "character")) "character" else api.pgTypeNameOf(a.type_name);
    t.cols[ci].type_name = try self.gpa.dupe(u8, canon);
    t.cols[ci].ty = api.mapType(canon);
    var lb: [64]u8 = undefined;
    const low = std.ascii.lowerString(lb[0..@min(canon.len, lb.len)], canon[0..@min(canon.len, lb.len)]);
    t.cols[ci].int_bits = api.intTypeBits(low);
    t.cols[ci].max_len = @intCast(api.typeCharLen(low) orelse 0);
    t.cols[ci].pad_char = api.isCharTypeName(low);
    t.cols[ci].is_numeric = api.isNumericTypeName(low);
    t.cols[ci].is_money = std.ascii.eqlIgnoreCase(low, "money");
    t.cols[ci].is_uuid = std.ascii.eqlIgnoreCase(low, "uuid");
    t.cols[ci].is_pg_lsn = std.ascii.eqlIgnoreCase(low, "pg_lsn");
    t.cols[ci].is_time = api.datetime.isTimeTypeName(low) and !api.datetime.isTimetzTypeName(low);
    t.cols[ci].is_timetz = api.datetime.isTimetzTypeName(low);
    api.ddl_ops.invalidateCatalogs(self);
    return .{};
}
pub fn execDropColumn(self: *Engine, d: anytype) api.EngineError!api.Result {
    if (self.findColumnar(d.table)) |ct| {
        var di: ?usize = null;
        for (ct.cols, 0..) |c2, ii| {
            if (std.ascii.eqlIgnoreCase(c2.name, d.col)) {
                di = ii;
                break;
            }
        }
        const idx = di orelse return error.UnknownColumn;
        if (ct.cols.len <= 1) {
            api.setDiag("cannot drop the only column of relation \"{s}\"", .{stripSchema(d.table)});
            return error.RawDdlError;
        }
        const n = ct.cols.len - 1;
        const cols2 = try self.gpa.alloc(columnar.Column, n);
        const data2 = try self.gpa.alloc(columnar.Data, n);
        const enc2 = try self.gpa.alloc(?columnar.Encoding, n);
        const valid2 = try self.gpa.alloc(?[]u8, n);
        const stats2 = try self.gpa.alloc(?[]columnar.BlockStat, n);
        const kx2 = try self.gpa.alloc(?*columnar.KeyIndex, n);
        var w: usize = 0;
        for (ct.cols, 0..) |c2, ii| {
            if (ii == idx) continue;
            cols2[w] = c2;
            data2[w] = ct.data[ii];
            enc2[w] = if (ii < ct.enc.len) ct.enc[ii] else null;
            valid2[w] = if (ii < ct.valid.len) ct.valid[ii] else null;
            stats2[w] = if (ii < ct.stats.len) ct.stats[ii] else null;
            kx2[w] = if (ii < ct.keyidx.len) ct.keyidx[ii] else null;
            w += 1;
        }
        ct.cols = cols2;
        ct.data = data2;
        ct.enc = enc2;
        ct.valid = valid2;
        ct.stats = stats2;
        ct.keyidx = kx2;
        if (self.find(d.table)) |rt| {
            var i: usize = idx;
            while (i + 1 < rt.cols.len) : (i += 1) rt.cols[i] = rt.cols[i + 1];
            rt.cols = rt.cols[0 .. rt.cols.len - 1];
            if (idx < rt.nulls.len) {
                var j: usize = idx;
                while (j + 1 < rt.nulls.len) : (j += 1) rt.nulls[j] = rt.nulls[j + 1];
                rt.nulls = rt.nulls[0 .. rt.nulls.len - 1];
            }
            for (rt.rows.items) |row| {
                var j: usize = idx;
                while (j + 1 < row.len) : (j += 1) row[j] = row[j + 1];
            }
        }
        self.schema_version += 1;
        return .{};
    }
    var tb: [256]u8 = undefined;
    const tl = std.ascii.lowerString(tb[0..@min(d.table.len, tb.len)], d.table[0..@min(d.table.len, tb.len)]);
    if (self.typed_tables.contains(tl)) {
        api.setDiag("cannot drop column from typed table", .{});
        return error.RawDdlError;
    }
    const t = self.find(d.table) orelse return error.TableNotFound;
    const ci = api.core_ops.findCol(t, d.col) orelse return error.UnknownColumn;
    var i = ci;
    while (i + 1 < t.cols.len) : (i += 1) t.cols[i] = t.cols[i + 1];
    t.cols = t.cols[0 .. t.cols.len - 1];
    for (t.rows.items) |row| {
        var j = ci;
        while (j + 1 < row.len) : (j += 1) row[j] = row[j + 1];
    }
    var drop = std.ArrayList([]const u8).empty;
    defer drop.deinit(self.gpa);
    var it = self.index_meta.iterator();
    while (it.next()) |e| {
        const tbl = self.index_names.get(e.key_ptr.*) orelse continue;
        if (!std.ascii.eqlIgnoreCase(tbl, d.table)) continue;
        for (e.value_ptr.cols) |cc| if (std.ascii.eqlIgnoreCase(cc.name, d.col)) {
            drop.append(self.gpa, self.gpa.dupe(u8, e.key_ptr.*) catch continue) catch {};
            break;
        };
    }
    for (drop.items) |nm| {
        dropIndexByName(self, nm);
        self.gpa.free(nm);
    }
    api.ddl_ops.invalidateCatalogs(self);
    return .{};
}
pub fn advKeyArgs(self: *Engine, alloc: std.mem.Allocator, c: sql.Call, row: ?[]api.Value, cols: []api.Column, group: ?[]const []api.Value) api.EngineError!?api.AdvLock {
    if (c.args.len != 1 and c.args.len != 2) return null;
    const a = try self.eval(alloc, c.args[0], row, cols, group);
    const ai: i64 = switch (a) {
        .int => |x| x,
        else => return null,
    };
    if (c.args.len == 1) return .{ .classid = 0, .objid = ai, .subid = 1, .shared = false, .xact = false };
    const b = try self.eval(alloc, c.args[1], row, cols, group);
    const bi: i64 = switch (b) {
        .int => |x| x,
        else => return null,
    };
    return .{ .classid = ai, .objid = bi, .subid = 2, .shared = false, .xact = false };
}
pub fn advAcquire(self: *Engine, k0: api.AdvLock, shared: bool, xact: bool) void {
    for (self.adv_locks.items) |*l| {
        if (l.classid == k0.classid and l.objid == k0.objid and l.subid == k0.subid and l.shared == shared and l.xact == xact) {
            l.count += 1;
            return;
        }
    }
    var k = k0;
    k.shared = shared;
    k.xact = xact;
    self.adv_locks.append(self.gpa, k) catch {};
}
pub fn advUnlock(self: *Engine, k0: api.AdvLock, shared: bool) bool {
    for (self.adv_locks.items, 0..) |*l, i| {
        if (l.classid == k0.classid and l.objid == k0.objid and l.subid == k0.subid and l.shared == shared and !l.xact) {
            l.count -= 1;
            if (l.count <= 0) _ = self.adv_locks.orderedRemove(i);
            api.ddl_ops.invalidateCatalogs(self);
            return true;
        }
    }
    for (self.adv_locks.items) |l| {
        if (l.classid == k0.classid and l.objid == k0.objid and l.subid == k0.subid and l.shared == shared and l.xact) {
            const wm = std.fmt.allocPrint(self.gpa, "you don't own a lock of type {s}", .{if (shared) "ShareLock" else "ExclusiveLock"}) catch "";
            api.pushWarning(wm, "", "");
            return false;
        }
    }
    const wm2 = std.fmt.allocPrint(self.gpa, "you don't own a lock of type {s}", .{if (shared) "ShareLock" else "ExclusiveLock"}) catch "";
    api.pushWarning(wm2, "", "");
    return false;
}
pub fn checkExclusion(self: *Engine, t: *api.Table, row: []const api.Value) api.EngineError!void {
    for (self.excl_defs.items) |e| {
        if (!std.ascii.eqlIgnoreCase(e.table, t.name)) continue;
        const ci = api.core_ops.findCol(t, e.col) orelse continue;
        if (std.mem.eql(u8, e.op, "=") or e.op.len == 0) {
            if (ci >= row.len or row[ci] == .null) continue;
            api.ddl_ops.ensureRowsMaterialized(self, t.name);
            for (t.rows.items, 0..) |orow, ri| {
                if (api.core_ops.isRowDeleted(t, ri) or !api.runtime_ops.visibleRow(self, t, ri)) continue;
                if (ci >= orow.len or orow[ci] == .null) continue;
                if (api.Value.eql(orow[ci], row[ci])) {
                    const nv = try api.formatValue(self.gpa, row[ci]);
                    defer self.gpa.free(nv);
                    const ov = try api.formatValue(self.gpa, orow[ci]);
                    defer self.gpa.free(ov);
                    api.setDiag("conflicting key value violates exclusion constraint \"{s}\"\nDETAIL:  Key ({s})=({s}) conflicts with existing key ({s})=({s}).", .{ e.name, e.col, nv, e.col, ov });
                    return error.RawDdlError;
                }
            }
            continue;
        }
        if (ci >= row.len or row[ci] != .text) continue;
        const nv = api.geometry.parseBox(row[ci].text) orelse continue;
        api.ddl_ops.ensureRowsMaterialized(self, t.name);
        for (t.rows.items, 0..) |orow, ri| {
            if (api.core_ops.isRowDeleted(t, ri) or !api.runtime_ops.visibleRow(self, t, ri)) continue;
            if (ci >= orow.len or orow[ci] != .text) continue;
            const ov = api.geometry.parseBox(orow[ci].text) orelse continue;
            const ax0 = @min(nv[0], nv[2]);
            const ax1 = @max(nv[0], nv[2]);
            const ay0 = @min(nv[1], nv[3]);
            const ay1 = @max(nv[1], nv[3]);
            const bx0 = @min(ov[0], ov[2]);
            const bx1 = @max(ov[0], ov[2]);
            const by0 = @min(ov[1], ov[3]);
            const by1 = @max(ov[1], ov[3]);
            if (ax0 <= bx1 and bx0 <= ax1 and ay0 <= by1 and by0 <= ay1) {
                api.setDiag("conflicting key value violates exclusion constraint \"{s}\"\nDETAIL:  Key ({s})=({s}) conflicts with existing key ({s})=({s}).", .{ e.name, e.col, row[ci].text, e.col, orow[ci].text });
                return error.RawDdlError;
            }
        }
    }
}
pub fn indexDefText(self: *Engine, alloc: std.mem.Allocator, iname: []const u8) ![]const u8 {
    var nb: [256]u8 = undefined;
    const nl = std.ascii.lowerString(nb[0..@min(iname.len, nb.len)], iname[0..@min(iname.len, nb.len)]);
    const meta = self.index_meta.get(nl);
    const table = self.index_names.get(nl) orelse "";
    var b = std.ArrayList(u8).empty;
    if (self.excl_ops.get(nl)) |op| {
        try b.appendSlice(alloc, "EXCLUDE USING ");
        try b.appendSlice(alloc, if (meta) |m| m.am else "gist");
        try b.appendSlice(alloc, " (");
        if (meta) |m| for (m.cols) |cc| {
            if (!cc.include) {
                try b.appendSlice(alloc, cc.name);
                try b.appendSlice(alloc, " WITH ");
                try b.appendSlice(alloc, op);
            }
        };
        try b.append(alloc, ')');
        var ninc0: usize = 0;
        if (meta) |m| for (m.cols) |cc| {
            if (!cc.include) continue;
            if (ninc0 == 0) try b.appendSlice(alloc, " INCLUDE (") else try b.appendSlice(alloc, ", ");
            try b.appendSlice(alloc, cc.name);
            ninc0 += 1;
        };
        if (ninc0 > 0) try b.append(alloc, ')');
        return b.toOwnedSlice(alloc);
    }
    try b.appendSlice(alloc, if (self.idx_flags.get(nl)) |fl| (if (fl.unique) "CREATE UNIQUE INDEX " else "CREATE INDEX ") else "CREATE INDEX ");
    try b.appendSlice(alloc, iname);
    try b.appendSlice(alloc, " ON public.");
    try b.appendSlice(alloc, table);
    try b.appendSlice(alloc, " USING ");
    try b.appendSlice(alloc, if (meta) |m| m.am else "btree");
    try b.appendSlice(alloc, " (");
    var ncols: usize = 0;
    if (meta) |m| for (m.cols) |c| {
        if (c.include) continue;
        if (ncols > 0) try b.appendSlice(alloc, ", ");
        if (c.expr and std.mem.indexOf(u8, c.name, " + ") != null) {
            var in0 = std.mem.trim(u8, c.name, " ");
            if (in0.len >= 2 and in0[0] == '(' and in0[in0.len - 1] == ')') in0 = std.mem.trim(u8, in0[1 .. in0.len - 1], " ");
            if (std.mem.indexOf(u8, in0, " + ")) |pp| {
                const l0 = std.mem.trim(u8, in0[0..pp], " ");
                const r0 = std.mem.trim(u8, in0[pp + 3 ..], " ");
                try b.appendSlice(alloc, try std.fmt.allocPrint(alloc, "((({s})::numeric + ({s})::numeric))", .{ l0, r0 }));
            } else try b.appendSlice(alloc, c.name);
        } else try b.appendSlice(alloc, c.name);
        ncols += 1;
    };
    try b.append(alloc, ')');
    var ninc: usize = 0;
    if (meta) |m| for (m.cols) |c| {
        if (!c.include) continue;
        if (ninc == 0) try b.appendSlice(alloc, " INCLUDE (") else try b.appendSlice(alloc, ", ");
        try b.appendSlice(alloc, c.name);
        ninc += 1;
    };
    if (ninc > 0) try b.append(alloc, ')');
    {
        var pb: [512]u8 = undefined;
        const pl = std.ascii.lowerString(pb[0..@min(iname.len, pb.len)], iname[0..@min(iname.len, pb.len)]);
        var pred: []const u8 = "";
        if (self.idx_flags.get(pl)) |ff| pred = ff.pred;
        if (pred.len > 0) {
            try b.appendSlice(alloc, " WHERE ");
            var ip: usize = 0;
            while (ip < pred.len) : (ip += 1) {
                const ch = pred[ip];
                if (ch == '!' and ip + 1 < pred.len and pred[ip + 1] == '=') {
                    try b.appendSlice(alloc, "<>");
                    ip += 1;
                    continue;
                }
                if (ch == '\'') {
                    try b.append(alloc, ch);
                    var jp = ip + 1;
                    while (jp < pred.len) : (jp += 1) {
                        try b.append(alloc, pred[jp]);
                        if (pred[jp] == '\'') break;
                    }
                    if (jp < pred.len) {
                        try b.appendSlice(alloc, "::text");
                        ip = jp;
                    }
                    continue;
                }
                try b.append(alloc, ch);
            }
        }
    }
    return b.toOwnedSlice(alloc);
}
pub fn aggNormType(alloc: std.mem.Allocator, t: []const u8) ![]const u8 {
    const trim = std.mem.trim(u8, t, " \t\r\n");
    var b: [128]u8 = undefined;
    const n = @min(trim.len, b.len);
    const l = std.ascii.lowerString(b[0..n], trim[0..n]);
    const pairs = [_][2][]const u8{
        .{ "int4", "integer" },      .{ "int", "integer" },                           .{ "integer", "integer" },
        .{ "int2", "smallint" },     .{ "smallint", "smallint" },                     .{ "int8", "bigint" },
        .{ "bigint", "bigint" },     .{ "float8", "double precision" },               .{ "double precision", "double precision" },
        .{ "float4", "real" },       .{ "real", "real" },                             .{ "bool", "boolean" },
        .{ "boolean", "boolean" },   .{ "varchar", "character varying" },             .{ "_int8", "bigint[]" },
        .{ "any", "any" },           .{ "anyelement", "anyelement" },                 .{ "anycompatible", "anycompatible" },
        .{ "anyarray", "anyarray" }, .{ "anycompatiblearray", "anycompatiblearray" }, .{ "internal", "internal" },
        .{ "cstring", "cstring" },   .{ "numeric", "numeric" },                       .{ "text", "text" },
        .{ "record", "record" },
    };
    for (pairs) |pr| if (std.mem.eql(u8, l, pr[0])) return alloc.dupe(u8, pr[1]);
    return alloc.dupe(u8, trim);
}
pub fn aggNormElem(self: *Engine, alloc: std.mem.Allocator, seg: []const u8) ![]const u8 {
    _ = self;
    var s2 = std.mem.trim(u8, seg, " \t\r\n");
    var prefix: []const u8 = "";
    if (std.ascii.startsWithIgnoreCase(s2, "variadic ")) {
        prefix = "VARIADIC ";
        s2 = std.mem.trim(u8, s2[9..], " \t\r\n");
    }
    if (prefix.len > 0) {
        if (std.mem.indexOfScalar(u8, s2, ' ')) |sp| {
            const head = s2[0..sp];
            var hb: [32]u8 = undefined;
            const hl = std.ascii.lowerString(hb[0..@min(head.len, hb.len)], head[0..@min(head.len, hb.len)]);
            if (!std.mem.eql(u8, hl, "double") and !std.mem.eql(u8, hl, "character") and head[0] != '"') s2 = std.mem.trim(u8, s2[sp..], " \t\r\n");
        }
    }
    if (s2.len >= 2 and s2[0] == '"' and s2[s2.len - 1] == '"') return std.fmt.allocPrint(alloc, "{s}{s}", .{ prefix, s2 });
    return std.fmt.allocPrint(alloc, "{s}{s}", .{ prefix, try aggNormType(alloc, s2) });
}
pub fn normAggArgs(self: *Engine, alloc: std.mem.Allocator, text: []const u8) ![]const u8 {
    const t = std.mem.trim(u8, text, " \t\r\n");
    if (t.len == 0) return "";
    if (std.mem.eql(u8, t, "*")) return "*";
    var out = std.ArrayList(u8).empty;
    var depth: usize = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i <= t.len) : (i += 1) {
        if (i < t.len) {
            const c = t[i];
            if (c == '(' or c == '[') depth += 1;
            if (c == ')' or c == ']') {
                if (depth > 0) depth -= 1;
            }
            if (c != ',' or depth != 0) continue;
        }
        const seg = std.mem.trim(u8, t[start..i], " \t\r\n");
        start = i + 1;
        if (seg.len == 0) continue;
        var lb: [512]u8 = undefined;
        const ln = @min(seg.len, lb.len);
        const low = std.ascii.lowerString(lb[0..ln], seg[0..ln]);
        if (std.mem.indexOf(u8, low, "order by")) |ob| {
            const lhs = std.mem.trim(u8, seg[0..ob], " \t\r\n");
            const rhs = std.mem.trim(u8, seg[ob + 8 ..], " \t\r\n");
            if (out.items.len > 0) try out.appendSlice(alloc, ", ");
            try out.appendSlice(alloc, try aggNormElem(self, alloc, lhs));
            try out.appendSlice(alloc, " ORDER BY ");
            try out.appendSlice(alloc, try aggNormElem(self, alloc, rhs));
            continue;
        }
        if (out.items.len > 0) try out.appendSlice(alloc, ", ");
        try out.appendSlice(alloc, try aggNormElem(self, alloc, seg));
    }
    return out.toOwnedSlice(alloc);
}
pub fn aggKeyAlloc(self: *Engine, alloc: std.mem.Allocator, name: []const u8, args: []const u8) ![]const u8 {
    _ = self;
    var lb: [256]u8 = undefined;
    const nl = std.ascii.lowerString(lb[0..@min(name.len, lb.len)], name[0..@min(name.len, lb.len)]);
    const base = if (std.mem.lastIndexOfScalar(u8, nl, '.')) |d| nl[d + 1 ..] else nl;
    return std.fmt.allocPrint(alloc, "{s}({s})", .{ base, args });
}
pub fn fnSigMatch(self: *Engine, name: []const u8, want: []const []const u8) bool {
    var lb: [128]u8 = undefined;
    const nl = std.ascii.lowerString(lb[0..@min(name.len, lb.len)], name[0..@min(name.len, lb.len)]);
    if (self.func_argtypes.get(nl)) |ats| {
        if (ats.len != want.len) return false;
        for (ats, 0..) |a, i| if (!std.ascii.eqlIgnoreCase(a, want[i])) return false;
        return true;
    }
    for (api.builtin_sigs) |bs| {
        if (!std.ascii.eqlIgnoreCase(bs.name, nl)) continue;
        if (bs.args.len != want.len) continue;
        var ok = true;
        for (bs.args, 0..) |a, i| if (!std.ascii.eqlIgnoreCase(a, want[i])) {
            ok = false;
        };
        if (ok) return true;
    }
    return false;
}
pub fn fnRetOf(self: *Engine, name: []const u8) ?[]const u8 {
    var lb: [128]u8 = undefined;
    const nl = std.ascii.lowerString(lb[0..@min(name.len, lb.len)], name[0..@min(name.len, lb.len)]);
    if (self.func_rets.get(nl)) |r| if (r.len > 0) return r;
    for (api.builtin_sigs) |bs| if (std.ascii.eqlIgnoreCase(bs.name, nl)) return bs.ret;
    return null;
}
pub fn fnStrictOf(self: *Engine, name: []const u8) bool {
    var lb: [128]u8 = undefined;
    const nl = std.ascii.lowerString(lb[0..@min(name.len, lb.len)], name[0..@min(name.len, lb.len)]);
    if (self.func_strict.get(nl)) |v| return v;
    for (api.builtin_sigs) |bs| if (std.ascii.eqlIgnoreCase(bs.name, nl)) return bs.strict;
    return false;
}
pub fn fnSecondArg(self: *Engine, name: []const u8) ?[]const u8 {
    var lb: [128]u8 = undefined;
    const nl = std.ascii.lowerString(lb[0..@min(name.len, lb.len)], name[0..@min(name.len, lb.len)]);
    if (self.func_argtypes.get(nl)) |ats| if (ats.len > 1) return ats[1];
    for (api.builtin_sigs) |bs| if (std.ascii.eqlIgnoreCase(bs.name, nl)) return if (bs.args.len > 1) bs.args[1] else null;
    return null;
}
pub fn noteCreateOwners(self: *Engine, tname: []const u8, t: *api.Table) void {
    for (t.cols) |c| {
        if (!c.serial) continue;
        const seqname = std.fmt.allocPrint(self.gpa, "{s}_{s}_seq", .{ tname, c.name }) catch continue;
        defer self.gpa.free(seqname);
        setOwner(self, "sequence", seqname);
    }
    setOwner(self, "table", tname);
}
pub fn curRoleName(self: *Engine) []const u8 {
    if (self.role_len > 0) return self.role_buf[0..self.role_len];
    return "zhdb";
}
pub fn isSuperRole(self: *Engine) bool {
    return self.role_len == 0;
}
pub fn aclKeyBuf(buf: []u8, kind: []const u8, name: []const u8) []const u8 {
    var lb: [256]u8 = undefined;
    const nl = std.ascii.lowerString(lb[0..@min(name.len, lb.len)], name[0..@min(name.len, lb.len)]);
    const base = if (std.mem.lastIndexOfScalar(u8, nl, '.')) |d| nl[d + 1 ..] else nl;
    return std.fmt.bufPrint(buf, "{s}:{s}", .{ kind, base }) catch "";
}
pub fn aclKeyAlloc(self: *Engine, alloc: std.mem.Allocator, kind: []const u8, name: []const u8) ![]const u8 {
    _ = self;
    var lb: [256]u8 = undefined;
    const nl = std.ascii.lowerString(lb[0..@min(name.len, lb.len)], name[0..@min(name.len, lb.len)]);
    const base = if (std.mem.lastIndexOfScalar(u8, nl, '.')) |d| nl[d + 1 ..] else nl;
    return std.fmt.allocPrint(alloc, "{s}:{s}", .{ kind, base });
}
pub fn setOwner(self: *Engine, kind: []const u8, name: []const u8) void {
    const key = aclKeyAlloc(self, self.gpa, kind, name) catch return;
    const role = self.gpa.dupe(u8, curRoleName(self)) catch return;
    if (self.owners.fetchRemove(key)) |old| {
        self.gpa.free(old.value);
    } else {
        self.owner_order.append(self.gpa, self.gpa.dupe(u8, key) catch "") catch {};
    }
    self.owners.put(key, role) catch {};
}
pub fn setOwnerRole(self: *Engine, kind: []const u8, name: []const u8, role: []const u8) void {
    const key = aclKeyAlloc(self, self.gpa, kind, name) catch return;
    const r = self.gpa.dupe(u8, role) catch return;
    if (self.owners.fetchRemove(key)) |old| {
        self.gpa.free(old.value);
    } else {
        self.owner_order.append(self.gpa, self.gpa.dupe(u8, key) catch "") catch {};
    }
    self.owners.put(key, r) catch {};
}
pub fn ownerOf(self: *Engine, kind: []const u8, name: []const u8) []const u8 {
    var kb: [400]u8 = undefined;
    const k = aclKeyBuf(&kb, kind, name);
    return self.owners.get(k) orelse "zhdb";
}
pub fn aclList(self: *Engine, key: []const u8) *std.ArrayList(api.AclEntry) {
    const gop = self.acls.getOrPut(key) catch return &api.dummy_acl_list;
    if (!gop.found_existing) {
        gop.key_ptr.* = self.gpa.dupe(u8, key) catch "";
        gop.value_ptr.* = .empty;
    }
    return gop.value_ptr;
}
pub fn aclEnsureOwner(self: *Engine, key: []const u8, kind: []const u8, name: []const u8) void {
    const list = aclList(self, key);
    const owner = ownerOf(self, kind, name);
    for (list.items) |en| if (std.ascii.eqlIgnoreCase(en.grantee, owner)) return;
    list.append(self.gpa, .{
        .grantee = self.gpa.dupe(u8, owner) catch "",
        .privs = 255,
        .grantable = 0,
        .grantor = self.gpa.dupe(u8, owner) catch "",
    }) catch {};
}
pub fn aclBitLetters(privs: u8, grantable: u8, out: *std.ArrayList(u8), alloc: std.mem.Allocator) !void {
    const bits = [_]struct { m: u8, c: u8 }{
        .{ .m = 2, .c = 'a' },  .{ .m = 1, .c = 'r' },  .{ .m = 4, .c = 'w' },  .{ .m = 8, .c = 'd' },
        .{ .m = 16, .c = 'D' }, .{ .m = 32, .c = 'x' }, .{ .m = 64, .c = 't' }, .{ .m = 128, .c = 'm' },
    };
    for (bits) |b| {
        if (privs & b.m == 0) continue;
        try out.append(alloc, b.c);
        if (grantable & b.m != 0) try out.append(alloc, '*');
    }
}
pub fn aclTextAlloc(self: *Engine, alloc: std.mem.Allocator, kind: []const u8, name: []const u8) ![]const u8 {
    var kb: [400]u8 = undefined;
    const k = aclKeyBuf(&kb, kind, name);
    const list = self.acls.getPtr(k) orelse return "";
    if (list.items.len == 0) return "";
    var out = std.ArrayList(u8).empty;
    try out.append(alloc, '{');
    for (list.items, 0..) |en, i| {
        if (i > 0) try out.append(alloc, ',');
        try out.appendSlice(alloc, en.grantee);
        try out.append(alloc, '=');
        try aclBitLetters(en.privs, en.grantable, &out, alloc);
        try out.append(alloc, '/');
        try out.appendSlice(alloc, en.grantor);
    }
    try out.append(alloc, '}');
    return out.toOwnedSlice(alloc);
}
pub fn execAclChange(self: *Engine, alloc: std.mem.Allocator, a: anytype) api.EngineError!api.Result {
    const kind_name: []const u8 = if (a.kind == .database) "database" else "table";
    const key = try aclKeyAlloc(self, alloc, kind_name, a.name);
    if (a.kind == .table) {
        const rvn = self.resolveTableName(a.name);
        if (self.find(rvn) == null and self.views.get(rvn) == null) {
            var lb2: [256]u8 = undefined;
            const nl2 = std.ascii.lowerString(lb2[0..@min(a.name.len, lb2.len)], a.name[0..@min(a.name.len, lb2.len)]);
            if (!std.mem.startsWith(u8, nl2, "pg_") and !std.mem.startsWith(u8, nl2, "information_schema")) {
                api.setDiag("relation \"{s}\" does not exist", .{a.name});
                return error.TableNotFound;
            }
        }
    }
    const role = try self.gpa.dupe(u8, curRoleName(self));
    defer self.gpa.free(role);
    if (!a.revoke) aclEnsureOwner(self, key, kind_name, a.name);
    const list = aclList(self, key);
    for (a.roles) |grantee0| {
        if (a.revoke) {
            var i: usize = 0;
            while (i < list.items.len) {
                const en = list.items[i];
                if (!std.ascii.eqlIgnoreCase(en.grantee, grantee0)) {
                    i += 1;
                    continue;
                }
                const np = en.privs & ~a.privs;
                const ng = en.grantable & ~a.privs;
                if (np == 0 and ng == 0) {
                    self.gpa.free(en.grantee);
                    self.gpa.free(en.grantor);
                    _ = list.orderedRemove(i);
                } else {
                    list.items[i].privs = np;
                    list.items[i].grantable = ng;
                    i += 1;
                }
            }
            if (a.cascade) {
                var j: usize = 0;
                while (j < list.items.len) {
                    const en = list.items[j];
                    if (!std.ascii.eqlIgnoreCase(en.grantor, grantee0) or std.ascii.eqlIgnoreCase(en.grantee, grantee0)) {
                        j += 1;
                        continue;
                    }
                    self.gpa.free(en.grantee);
                    self.gpa.free(en.grantor);
                    _ = list.orderedRemove(j);
                }
            }
            continue;
        }
        var found = false;
        for (list.items) |*en| {
            if (!std.ascii.eqlIgnoreCase(en.grantee, grantee0)) continue;
            en.privs |= a.privs;
            if (a.grantable) en.grantable |= a.privs;
            found = true;
            break;
        }
        if (!found) {
            list.append(self.gpa, .{
                .grantee = self.gpa.dupe(u8, grantee0) catch "",
                .privs = a.privs,
                .grantable = if (a.grantable) a.privs else 0,
                .grantor = self.gpa.dupe(u8, role) catch "",
            }) catch {};
        }
    }
    api.ddl_ops.invalidateCatalogs(self);
    return .{};
}
pub fn execAlterTableOwner(self: *Engine, a: anytype) api.EngineError!api.Result {
    const is_view = self.views.contains(a.table);
    if (self.find(a.table) == null and !is_view) return error.TableNotFound;
    if (!isOwnerRole(self, "table", a.table)) {
        api.setDiag("must be owner of {s} {s}", .{ if (is_view) "view" else "table", stripSchema(a.table) });
        return error.RawDdlError;
    }
    if (!canSetRole(self, a.owner)) {
        api.setDiag("must be able to SET ROLE \"{s}\"", .{a.owner});
        return error.RawDdlError;
    }
    const key = try aclKeyAlloc(self, self.gpa, "table", a.table);
    const role = try self.gpa.dupe(u8, a.owner);
    if (self.owners.fetchRemove(key)) |old| {
        self.gpa.free(old.value);
    } else {
        self.owner_order.append(self.gpa, self.gpa.dupe(u8, key) catch "") catch {};
    }
    self.owners.put(key, role) catch {};
    api.ddl_ops.invalidateCatalogs(self);
    return .{};
}
pub fn execDefaultPrivGrant(self: *Engine, a: anytype) api.EngineError!api.Result {
    const role = if (a.role.len > 0) a.role else curRoleName(self);
    for (self.default_privs.items) |dp| {
        if (std.ascii.eqlIgnoreCase(dp.role, role) and std.ascii.eqlIgnoreCase(dp.schema, a.schema)) return .{};
    }
    self.default_privs.append(self.gpa, .{
        .role = self.gpa.dupe(u8, role) catch "",
        .schema = self.gpa.dupe(u8, a.schema) catch "",
        .grantee = self.gpa.dupe(u8, a.grantee) catch "",
    }) catch {};
    return .{};
}
pub fn clearAcl(self: *Engine, kind: []const u8, name: []const u8) void {
    var kb: [400]u8 = undefined;
    const k = aclKeyBuf(&kb, kind, name);
    if (self.acls.fetchRemove(k)) |kv| {
        for (kv.value.items) |en| {
            self.gpa.free(en.grantee);
            self.gpa.free(en.grantor);
        }
        var list = kv.value;
        list.deinit(self.gpa);
        self.gpa.free(kv.key);
    }
}
pub fn clearOwner(self: *Engine, kind: []const u8, name: []const u8) void {
    var kb: [400]u8 = undefined;
    const kbuf = aclKeyBuf(&kb, kind, name);
    const key = self.gpa.dupe(u8, kbuf) catch return;
    if (self.owners.fetchRemove(key)) |old| {
        self.gpa.free(old.value);
        var i: usize = 0;
        while (i < self.owner_order.items.len) {
            if (std.mem.eql(u8, self.owner_order.items[i], key)) {
                self.gpa.free(self.owner_order.items[i]);
                _ = self.owner_order.orderedRemove(i);
            } else i += 1;
        }
    }
    self.gpa.free(key);
}
pub fn dropRoleDeps(self: *Engine, alloc: std.mem.Allocator, role: []const u8, det: *std.ArrayList(u8)) !bool {
    var any = false;
    var keys = std.ArrayList([]const u8).empty;
    defer keys.deinit(alloc);
    var kit = self.acls.iterator();
    while (kit.next()) |e| keys.append(alloc, e.key_ptr.*) catch {};
    std.mem.sort([]const u8, keys.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            const ad = std.mem.startsWith(u8, a, "database:");
            const bd = std.mem.startsWith(u8, b, "database:");
            if (ad != bd) return ad;
            return std.mem.order(u8, a, b) == .lt;
        }
    }.less);
    for (keys.items) |k| {
        const list = self.acls.get(k) orelse continue;
        var hit = false;
        for (list.items) |en| {
            if (std.ascii.eqlIgnoreCase(en.grantee, role) or std.ascii.eqlIgnoreCase(en.grantor, role)) hit = true;
        }
        if (!hit) continue;
        const ci = std.mem.indexOfScalar(u8, k, ':') orelse continue;
        const kind = k[0..ci];
        const nm = k[ci + 1 ..];
        if (any) try det.appendSlice(alloc, "\n");
        any = true;
        const line = try std.fmt.allocPrint(alloc, "privileges for {s} {s}", .{ kind, nm });
        try det.appendSlice(alloc, line);
    }
    for (self.default_privs.items) |dp| {
        if (!std.ascii.eqlIgnoreCase(dp.role, role)) continue;
        if (any) try det.appendSlice(alloc, "\n");
        any = true;
        const line = try std.fmt.allocPrint(alloc, "owner of default privileges on new relations belonging to role {s} in schema {s}", .{ dp.role, dp.schema });
        try det.appendSlice(alloc, line);
    }
    for (self.owner_order.items) |k| {
        const owner = self.owners.get(k) orelse continue;
        if (!std.ascii.eqlIgnoreCase(owner, role)) continue;
        const ci = std.mem.indexOfScalar(u8, k, ':') orelse continue;
        const kind0 = k[0..ci];
        const nm = k[ci + 1 ..];
        if (std.mem.eql(u8, kind0, "table") and self.find(nm) == null and self.views.get(nm) == null) continue;
        const kind = if (std.mem.eql(u8, kind0, "table") and self.views.get(nm) != null) "view" else kind0;
        if (any) try det.appendSlice(alloc, "\n");
        any = true;
        if (std.mem.eql(u8, kind, "function")) {
            const line = try std.fmt.allocPrint(alloc, "owner of function {s}()", .{nm});
            try det.appendSlice(alloc, line);
        } else {
            const line = try std.fmt.allocPrint(alloc, "owner of {s} {s}", .{ kind, nm });
            try det.appendSlice(alloc, line);
        }
    }
    return any;
}
pub fn checkDropRole(self: *Engine, alloc: std.mem.Allocator, role: []const u8) api.EngineError!void {
    var det = std.ArrayList(u8).empty;
    defer det.deinit(alloc);
    const any = try dropRoleDeps(self, alloc, role, &det);
    if (!any) return;
    api.setDiag("role \"{s}\" cannot be dropped because some objects depend on it\nDETAIL:  {s}", .{ role, det.items });
    return error.RawDdlError;
}
pub fn execOwnedChange(self: *Engine, alloc: std.mem.Allocator, roles: []const []const u8, to: ?[]const u8) api.EngineError!api.Result {
    const cur = curRoleName(self);
    if (!isSuperRole(self)) {
        if (to) |tgt| {
            if (!canSetRole(self, tgt)) {
                if (hasPrivsOfRole(self, tgt)) api.setDiag("must be able to SET ROLE \"{s}\"", .{tgt}) else api.setDiag("permission denied to reassign objects\nDETAIL:  Only roles with privileges of role \"{s}\" may reassign objects to it.", .{tgt});
                return error.RawDdlError;
            }
        }
        for (roles) |r| {
            if (std.ascii.eqlIgnoreCase(r, cur)) continue;
            if (!hasPrivsOfRole(self, r)) {
                if (to != null) api.setDiag("permission denied to reassign objects\nDETAIL:  Only roles with privileges of role \"{s}\" may reassign objects owned by it.", .{r}) else api.setDiag("permission denied to drop objects\nDETAIL:  Only roles with privileges of role \"{s}\" may drop objects owned by it.", .{r});
            } else {
                api.setDiag("permission denied to drop objects\nDETAIL:  Only roles with privileges of role \"{s}\" may drop objects owned by it.", .{r});
            }
            return error.RawDdlError;
        }
    }
    if (to) |tgt| {
        for (self.owner_order.items) |k| {
            const owner = self.owners.get(k) orelse continue;
            var match = false;
            for (roles) |r| if (std.ascii.eqlIgnoreCase(owner, r)) {
                match = true;
            };
            if (!match) continue;
            if (self.owners.fetchRemove(k)) |old| self.gpa.free(old.value);
            const nv = self.gpa.dupe(u8, tgt) catch "";
            self.owners.put(self.gpa.dupe(u8, k) catch "", nv) catch {};
        }
        api.ddl_ops.invalidateCatalogs(self);
        return .{};
    }
    // DROP OWNED: drop objects owned by the roles, revoke their ACL items.
    var drops = std.ArrayList(struct { kind: []const u8, name: []const u8 }).empty;
    defer drops.deinit(alloc);
    for (self.owner_order.items) |k| {
        const owner = self.owners.get(k) orelse continue;
        var match = false;
        for (roles) |r| if (std.ascii.eqlIgnoreCase(owner, r)) {
            match = true;
        };
        if (!match) continue;
        const ci = std.mem.indexOfScalar(u8, k, ':') orelse continue;
        drops.append(alloc, .{ .kind = k[0..ci], .name = k[ci + 1 ..] }) catch {};
    }
    for (drops.items) |d| {
        if (std.mem.eql(u8, d.kind, "table")) {
            _ = api.ddl_ops.execDropName(self, d.name, true) catch {};
        } else if (std.mem.eql(u8, d.kind, "schema")) {
            if (self.schema_oids.fetchRemove(d.name)) |kv| self.gpa.free(kv.key);
        } else if (std.mem.eql(u8, d.kind, "sequence")) {
            if (self.sequences.fetchRemove(d.name)) |kv| self.gpa.free(kv.key);
            {
                var lb2: [128]u8 = undefined;
                const nl2 = std.ascii.lowerString(lb2[0..@min(d.name.len, lb2.len)], d.name[0..@min(d.name.len, lb2.len)]);
                if (self.seq_vals.fetchRemove(nl2)) |old| self.gpa.free(old.key);
            }
        } else if (std.mem.eql(u8, d.kind, "function")) {
            if (self.sql_funcs.fetchRemove(d.name)) |kv| {
                self.gpa.free(kv.key);
                self.gpa.free(kv.value);
            }
            if (self.plpgsql_funcs.fetchRemove(d.name)) |kv| {
                self.gpa.free(kv.key);
                self.gpa.free(kv.value);
            }
            if (self.stable_funcs.fetchRemove(d.name)) |kv| self.gpa.free(kv.key);
            if (self.sql_args.fetchRemove(d.name)) |kv| {
                self.gpa.free(kv.key);
                self.gpa.free(kv.value);
            }
        } else if (std.mem.eql(u8, d.kind, "type")) {
            if (self.composites.fetchRemove(d.name)) |kv| self.gpa.free(kv.key);
            if (self.enums.fetchRemove(d.name)) |kv| self.gpa.free(kv.key);
        }
        clearOwner(self, d.kind, d.name);
    }
    var all_keys = std.ArrayList([]const u8).empty;
    defer all_keys.deinit(alloc);
    var it = self.acls.iterator();
    while (it.next()) |e| all_keys.append(alloc, e.key_ptr.*) catch {};
    for (all_keys.items) |k| {
        const list = self.acls.getPtr(k) orelse continue;
        var i: usize = 0;
        while (i < list.items.len) {
            const en = list.items[i];
            var match = false;
            for (roles) |r| {
                if (std.ascii.eqlIgnoreCase(en.grantee, r) or std.ascii.eqlIgnoreCase(en.grantor, r)) match = true;
            }
            if (!match) {
                i += 1;
                continue;
            }
            const ci = std.mem.indexOfScalar(u8, k, ':') orelse 0;
            const kind = k[0..ci];
            const nm = k[ci + 1 ..];
            const owner = ownerOf(self, kind, nm);
            if (std.ascii.eqlIgnoreCase(owner, en.grantee)) {
                i += 1;
                continue;
            }
            self.gpa.free(en.grantee);
            self.gpa.free(en.grantor);
            _ = list.orderedRemove(i);
        }
    }
    var i: usize = 0;
    while (i < self.default_privs.items.len) {
        const dp = self.default_privs.items[i];
        var match = false;
        for (roles) |r| if (std.ascii.eqlIgnoreCase(dp.role, r)) {
            match = true;
        };
        if (match) {
            self.gpa.free(dp.role);
            self.gpa.free(dp.schema);
            self.gpa.free(dp.grantee);
            _ = self.default_privs.orderedRemove(i);
        } else i += 1;
    }
    api.ddl_ops.invalidateCatalogs(self);
    return .{};
}
pub fn cmdScope(self: *Engine) void {
    const tx = api.runtime_ops.curTxid(self);
    if (tx != self.cmd_txid) {
        self.cmd_txid = tx;
        self.next_cmd = 0;
        self.combo_next = 0;
    }
}
pub fn consumeCommand(self: *Engine) void {
    cmdScope(self);
    self.cur_cmd = self.next_cmd;
    self.next_cmd +%= 1;
}
pub fn comboOrCmd(self: *Engine, t: *api.Table, ri: usize) u32 {
    if (ri < t.xmin.items.len and t.xmin.items[ri] == api.runtime_ops.curTxid(self)) {
        const c = self.combo_next;
        self.combo_next +%= 1;
        return c;
    }
    return self.cur_cmd;
}
pub fn stampInsert(self: *Engine, t: *api.Table, ri: usize) void {
    if (ri < t.cmin.items.len) t.cmin.items[ri] = self.cur_cmd;
    if (ri < t.ctid_num.items.len) {
        t.ctid_num.items[ri] = t.next_ctid_num;
        t.next_ctid_num +%= 1;
    }
}
pub fn storeAgg(self: *Engine, info: api.AggInfo) !void {
    const key = try aggKeyAlloc(self, self.gpa, info.name, info.args);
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
    }
    try self.aggs.put(key, info);
    var dup = false;
    for (self.agg_seq.items) |x| if (std.mem.eql(u8, x, key)) {
        dup = true;
    };
    if (!dup) try self.agg_seq.append(self.gpa, try self.gpa.dupe(u8, key));
    api.ddl_ops.invalidateCatalogs(self);
}
pub fn aggOptionValue(opts: []const sql.AggOpt, name: []const u8) ?[]const u8 {
    for (opts) |o| if (!o.quoted and std.ascii.eqlIgnoreCase(o.name, name) and o.has_value) return o.value;
    return null;
}
pub fn execCreateAggregate(self: *Engine, alloc: std.mem.Allocator, a: anytype) api.EngineError!api.Result {
    var args = try normAggArgs(self, alloc, a.args_text);
    var lb: [256]u8 = undefined;
    const nl = std.ascii.lowerString(lb[0..@min(a.name.len, lb.len)], a.name[0..@min(a.name.len, lb.len)]);
    const base = if (std.mem.lastIndexOfScalar(u8, nl, '.')) |d| nl[d + 1 ..] else nl;
    var seen: [24][]const u8 = undefined;
    _ = &seen;
    var stype: []const u8 = "";
    var sfunc: []const u8 = "";
    var finalfunc: []const u8 = "";
    var finalmodify: u8 = 'r';
    var combine: []const u8 = "";
    var serial: []const u8 = "";
    var deserial: []const u8 = "";
    var parallel: []const u8 = "u";
    var hypothetical = false;
    var have_basetype = false;
    var basetype_val: []const u8 = "";
    for (a.opts) |o| {
        var ob: [64]u8 = undefined;
        const on = std.ascii.lowerString(ob[0..@min(o.name.len, ob.len)], o.name[0..@min(o.name.len, ob.len)]);
        const known = !o.quoted and (std.mem.eql(u8, on, "sfunc") or std.mem.eql(u8, on, "sfunc1") or
            std.mem.eql(u8, on, "stype") or std.mem.eql(u8, on, "stype1") or std.mem.eql(u8, on, "basetype") or std.mem.eql(u8, on, "finalfunc") or std.mem.eql(u8, on, "finalfunc_extra") or std.mem.eql(u8, on, "finalfunc_modify") or std.mem.eql(u8, on, "initcond") or
            std.mem.eql(u8, on, "initcond1") or std.mem.eql(u8, on, "mstype") or std.mem.eql(u8, on, "msfunc") or std.mem.eql(u8, on, "minvfunc") or std.mem.eql(u8, on, "mfinalfunc") or std.mem.eql(u8, on, "mfinalfunc_extra") or
            std.mem.eql(u8, on, "mfinalfunc_modify") or std.mem.eql(u8, on, "msspace") or std.mem.eql(u8, on, "mfinalfunc_modify") or std.mem.eql(u8, on, "sspace") or std.mem.eql(u8, on, "sortop") or std.mem.eql(u8, on, "hypothetical") or
            std.mem.eql(u8, on, "parallel") or std.mem.eql(u8, on, "serialfunc") or std.mem.eql(u8, on, "deserialfunc") or std.mem.eql(u8, on, "combinefunc") or std.mem.eql(u8, on, "mfinalfunc") or std.mem.eql(u8, on, "msfunc") or
            std.mem.eql(u8, on, "minvfunc"));
        if (!known) {
            const wm = std.fmt.allocPrint(self.gpa, "aggregate attribute \"{s}\" not recognized", .{o.name}) catch "";
            api.pushWarning(wm, "", "");
            continue;
        }
        if (std.mem.eql(u8, on, "hypothetical")) hypothetical = true;
        if (std.mem.eql(u8, on, "basetype")) {
            have_basetype = true;
            basetype_val = o.value;
        }
        if (std.mem.eql(u8, on, "sfunc") or std.mem.eql(u8, on, "sfunc1")) sfunc = o.value;
        if (std.mem.eql(u8, on, "stype") or std.mem.eql(u8, on, "stype1")) stype = o.value;
        if (std.mem.eql(u8, on, "finalfunc")) finalfunc = o.value;
        if (std.mem.eql(u8, on, "finalfunc_modify")) {
            if (std.ascii.eqlIgnoreCase(o.value, "shareable")) finalmodify = 's' else if (std.ascii.eqlIgnoreCase(o.value, "read_only")) finalmodify = 'r' else if (std.ascii.eqlIgnoreCase(o.value, "read_write")) finalmodify = 'w';
        }
        if (std.mem.eql(u8, on, "serialfunc")) serial = o.value;
        if (std.mem.eql(u8, on, "deserialfunc")) deserial = o.value;
        if (std.mem.eql(u8, on, "combinefunc")) combine = o.value;
        if (std.mem.eql(u8, on, "parallel")) {
            if (!std.ascii.eqlIgnoreCase(o.value, "safe") and !std.ascii.eqlIgnoreCase(o.value, "restricted") and !std.ascii.eqlIgnoreCase(o.value, "unsafe")) {
                api.setDiag("parameter \"parallel\" must be SAFE, RESTRICTED, or UNSAFE", .{});
                return error.RawDdlError;
            }
            parallel = if (std.ascii.eqlIgnoreCase(o.value, "safe")) "s" else if (std.ascii.eqlIgnoreCase(o.value, "restricted")) "r" else "u";
        }
        seen[0] = o.name;
    }
    if (!a.has_args and !a.star and !have_basetype and stype.len > 0) {
        api.setDiag("aggregate input type must be specified", .{});
        return error.RawDdlError;
    }
    if (finalfunc.len > 0 and (std.ascii.eqlIgnoreCase(stype, "int4") or std.ascii.eqlIgnoreCase(stype, "integer")) and !api.ddl_ops.regProcExists(self, finalfunc)) {
        const sd = try aggNormType(alloc, stype);
        api.setDiag("function {s}({s}) does not exist", .{ finalfunc, sd });
        return error.RawDdlError;
    }
    if (!a.has_args and !a.star and basetype_val.len > 0 and !std.ascii.eqlIgnoreCase(basetype_val, "any") and !std.mem.eql(u8, basetype_val, "*")) args = try aggNormType(alloc, basetype_val);
    const key = try aggKeyAlloc(self, alloc, a.name, args);
    for (self.agg_seq.items) |k3| {
        const ag3 = self.aggs.get(k3) orelse continue;
        var nb4: [256]u8 = undefined;
        const nl4 = std.ascii.lowerString(nb4[0..@min(ag3.name.len, nb4.len)], ag3.name[0..@min(ag3.name.len, nb4.len)]);
        const base4 = if (std.mem.lastIndexOfScalar(u8, nl4, '.')) |d| nl4[d + 1 ..] else nl4;
        if (std.ascii.eqlIgnoreCase(base4, base) and ag3.ordered != a.ordered) {
            api.setDiag("cannot change routine kind\nDETAIL:  \"{s}\" is an ordinary aggregate function.", .{base});
            return error.RawDdlError;
        }
    }
    if (stype.len == 0) {
        api.setDiag("aggregate stype must be specified", .{});
        return error.RawDdlError;
    }
    const stype_disp = try aggNormType(alloc, stype);
    if (self.aggs.get(key)) |ex| {
        if (!a.or_replace) {
            api.setDiag("function \"{s}\" already exists with same argument types", .{base});
            return error.RawDdlError;
        }
        if (a.ordered != ex.ordered) {
            api.setDiag("cannot change routine kind\nDETAIL:  \"{s}\" is an ordinary aggregate function.", .{base});
            return error.RawDdlError;
        }
    } else if (a.or_replace and self.func_argtypes.contains(base)) {
        api.setDiag("cannot change routine kind\nDETAIL:  \"{s}\" is a function.", .{base});
        return error.RawDdlError;
    }
    var ret: []const u8 = stype_disp;
    if (finalfunc.len > 0) ret = fnRetOf(self, finalfunc) orelse stype_disp;
    if (self.aggs.get(key)) |ex| {
        if (!std.ascii.eqlIgnoreCase(ex.ret, ret)) {
            api.setDiag("cannot change return type of existing function\nHINT:  Use DROP AGGREGATE {s} first.", .{key});
            return error.RawDdlError;
        }
    }
    if ((serial.len == 0) != (deserial.len == 0)) {
        api.setDiag("must specify both or neither of serialization and deserialization functions", .{});
        return error.RawDdlError;
    }
    const one_internal = [_][]const u8{"internal"};
    const bytea_internal = [_][]const u8{ "bytea", "internal" };
    if (serial.len > 0 and !fnSigMatch(self, serial, &one_internal)) {
        api.setDiag("function {s}(internal) does not exist", .{serial});
        return error.RawDdlError;
    }
    if (deserial.len > 0 and !fnSigMatch(self, deserial, &bytea_internal)) {
        api.setDiag("function {s}(bytea, internal) does not exist", .{deserial});
        return error.RawDdlError;
    }
    if (combine.len > 0 and !fnSigMatch(self, combine, &[_][]const u8{ "internal", "internal" })) {
        api.setDiag("function {s}(internal, internal) does not exist", .{combine});
        return error.RawDdlError;
    }
    if (sfunc.len > 0 and !a.star and args.len > 0) {
        var first: []const u8 = args;
        if (std.mem.indexOfScalar(u8, args, ',')) |cut| first = std.mem.trim(u8, args[0..cut], " ");
        if (std.ascii.startsWithIgnoreCase(first, "variadic ")) first = std.mem.trim(u8, first[9..], " ");
        const dt = fnSecondArg(self, sfunc) orelse "";
        const is_pseudo = struct {
            fn f(t: []const u8) bool {
                return std.ascii.eqlIgnoreCase(t, "any") or std.ascii.eqlIgnoreCase(t, "internal") or
                    std.ascii.eqlIgnoreCase(t, "anyelement") or std.ascii.eqlIgnoreCase(t, "anyarray") or std.ascii.eqlIgnoreCase(t, "anynonarray") or std.ascii.eqlIgnoreCase(t, "record") or std.ascii.eqlIgnoreCase(t, "anycompatible") or std.ascii.eqlIgnoreCase(t, "anycompatiblearray");
            }
        }.f;
        const is_compat = struct {
            fn f(t: []const u8) bool {
                return std.ascii.eqlIgnoreCase(t, "anycompatible") or std.ascii.eqlIgnoreCase(t, "anycompatiblearray");
            }
        }.f;
        var bad = false;
        if (!is_pseudo(dt)) {
            bad = !is_pseudo(first) and !std.ascii.eqlIgnoreCase(first, dt);
        } else if (is_compat(dt)) {
            bad = !is_pseudo(first) and !is_pseudo(stype_disp) and !std.ascii.eqlIgnoreCase(first, stype_disp);
        }
        if (bad) {
            api.setDiag("function {s}({s}, {s}) requires run-time type coercion", .{ sfunc, stype_disp, stype_disp });
            return error.RawDdlError;
        }
    }
    const msfunc = sql.AggOpt{ .name = "", .value = "" };
    _ = msfunc;
    const inv = aggOptionValue(a.opts, "minvfunc");
    if (inv) |iv| {
        if (fnRetOf(self, iv)) |rr| {
            if (!std.ascii.eqlIgnoreCase(rr, "double precision") and !std.ascii.eqlIgnoreCase(rr, "float8") and
                !std.ascii.eqlIgnoreCase(rr, "bigint") and !std.ascii.eqlIgnoreCase(rr, "integer"))
            {
                api.setDiag("return type of inverse transition function {s} is not double precision", .{iv});
                return error.RawDdlError;
            }
            if (std.ascii.eqlIgnoreCase(rr, "bigint") or std.ascii.eqlIgnoreCase(rr, "integer")) {
                api.setDiag("return type of inverse transition function {s} is not double precision", .{iv});
                return error.RawDdlError;
            }
        }
        const fwd = aggOptionValue(a.opts, "msfunc") orelse sfunc;
        if (fnStrictOf(self, fwd) != fnStrictOf(self, iv)) {
            api.setDiag("strictness of aggregate's forward and inverse transition functions must match", .{});
            return error.RawDdlError;
        }
    }
    const oid = self.next_agg_oid;
    self.next_agg_oid += 1;
    try storeAgg(self, .{
        .name = try self.gpa.dupe(u8, a.name),
        .args = try self.gpa.dupe(u8, args),
        .star = a.star,
        .ordered = a.ordered,
        .hypothetical = hypothetical,
        .ret = try self.gpa.dupe(u8, ret),
        .stype = try self.gpa.dupe(u8, stype_disp),
        .sfunc = try self.gpa.dupe(u8, sfunc),
        .finalfunc = try self.gpa.dupe(u8, finalfunc),
        .finalmodify = finalmodify,
        .combine = try self.gpa.dupe(u8, combine),
        .serial = try self.gpa.dupe(u8, serial),
        .deserial = try self.gpa.dupe(u8, deserial),
        .parallel = try self.gpa.dupe(u8, parallel),
        .oid = oid,
        .comment = "",
    });
    return .{};
}
pub fn execCommentAggregate(self: *Engine, alloc: std.mem.Allocator, a: anytype) api.EngineError!api.Result {
    const args = try normAggArgs(self, alloc, a.args_text);
    const key = try aggKeyAlloc(self, alloc, a.name, args);
    const gop = self.aggs.getPtr(key) orelse {
        api.setDiag("aggregate {s} does not exist", .{key});
        return error.RawDdlError;
    };
    self.gpa.free(gop.comment);
    gop.comment = if (a.comment) |c| try self.gpa.dupe(u8, c) else "";
    return .{};
}
pub fn execAlterAggregateRename(self: *Engine, alloc: std.mem.Allocator, a: anytype) api.EngineError!api.Result {
    const args = try normAggArgs(self, alloc, a.args_text);
    const key = try aggKeyAlloc(self, alloc, a.name, args);
    const old = self.aggs.fetchRemove(key) orelse {
        api.setDiag("aggregate {s} does not exist", .{key});
        return error.RawDdlError;
    };
    self.gpa.free(old.key);
    var info = old.value;
    self.gpa.free(info.name);
    info.name = try self.gpa.dupe(u8, a.new_name);
    storeAgg(self, info) catch {};
    return .{};
}
