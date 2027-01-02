const std = @import("std");
var next_conn_id = std.atomic.Value(u64).init(1);
const builtin = @import("builtin");
const sql = @import("zhdb-sql");
const storage = @import("zhdb-columnar").storage;
const tls_mod = @import("tls");
const lockmgr = @import("lockmgr");
const engine_mod = @import("engine.zig");
const value = @import("value");
const Value = @import("value").Value;
extern "c" fn malloc_trim(pad: usize) c_int;
pub const Server = struct {
    groups: ?@import("rowgroups.zig").Source = null,
    engine: *engine_mod.Engine,
    tls: bool = false,
    db_path: ?[]const u8 = null,
    writeback: bool = false,
    gc_interval_ms: u64 = 0,
    locks: lockmgr.LockMgr = undefined,
    table_rw: std.StringHashMap(*std.Io.RwLock) = undefined,
    table_rw_spin: SpinLock = .{},
    next_stmt_owner: std.atomic.Value(u64) = std.atomic.Value(u64).init(1 << 62),
    lazy_db: ?*storage.Db = null,
    password: ?[]const u8 = null,
    scram: bool = false,
    cancel_map: std.AutoHashMap(u32, *Conn) = undefined,
    cancel_lock: SpinLock = .{},
    scratch_lock: SpinLock = .{},
    scratch: ?std.heap.ArenaAllocator = null,
    next_pid: std.atomic.Value(u32) = std.atomic.Value(u32).init(1000),
    mutex: std.Io.RwLock = .init,
    page_map: ?[]align(std.heap.page_size_min) u8 = null,
};
const MSG_AUTH_OK = 'R';
const MSG_PARAM = 'S';
const MSG_BACKEND_KEY = 'K';
const MSG_READY = 'Z';
const MSG_ROW_DESC = 'T';
const MSG_DATA_ROW = 'D';
const MSG_COMMAND_COMPLETE = 'C';
const MSG_ERROR = 'E';
const MSG_NO_DATA = 'n';
const MSG_CLOSE_COMPLETE = '3';
fn currentRssMb(io: std.Io) usize {
    var buf: [4096]u8 = undefined;
    const f = std.Io.Dir.cwd().openFile(io, "/proc/self/statm", .{}) catch return 0;
    var fr = f.reader(io, &buf);
    const n = fr.interface.readSliceShort(&buf) catch {
        f.close(io);
        return 0;
    };
    f.close(io);
    var it = std.mem.tokenizeScalar(u8, buf[0..n], ' ');
    _ = it.next() orelse return 0;
    const pages_txt = it.next() orelse return 0;
    const pages = std.fmt.parseInt(usize, pages_txt, 10) catch return 0;
    return (pages * std.heap.page_size_min) >> 20;
}

fn dropTablePages(io: std.Io, server: *Server) void {
    if (server.page_map) |m| {
        if (std.c.getenv("ZHDB_DEBUG_DROP") != null) std.debug.print("[drop] invoked, map={d} MB\n", .{m.len >> 20});
        const lim: usize = blk: {
            const v = std.c.getenv("ZHDB_QUERY_DROP_MB") orelse break :blk 10000;
            break :blk std.fmt.parseInt(usize, std.mem.span(v), 10) catch 10000;
        };
        if (lim == 0) return;
        const rss = currentRssMb(io);
        if (std.c.getenv("ZHDB_DEBUG_DROP") != null) std.debug.print("[drop] rss={d} MB limit={d} MB\n", .{ rss, lim });
        if (rss != 0 and rss <= lim) return;
        const ptr: [*]align(std.heap.page_size_min) u8 = m.ptr;
        std.posix.madvise(ptr, m.len, std.posix.MADV.DONTNEED) catch |e| {
            if (std.c.getenv("ZHDB_DEBUG_DROP") != null) std.debug.print("[drop] madvise failed: {s}\n", .{@errorName(e)});
        };
    }
}

pub fn serve(server: *Server, io: std.Io, port: u16) !void {
    engine_mod.setPgFloatStyle(true);
    const addr = try std.Io.net.IpAddress.parse("0.0.0.0", port);
    server.locks = lockmgr.LockMgr.init(std.heap.page_allocator, io);
    server.table_rw = std.StringHashMap(*std.Io.RwLock).init(std.heap.page_allocator);
    server.cancel_map = std.AutoHashMap(u32, *Conn).init(std.heap.page_allocator);
    // Reserve one reusable row-index workspace. Pages are committed on use.
    if (server.groups) |source| {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        const rows = @min(source.rows, 1 << 27);
        _ = arena.allocator().alloc(u64, rows) catch null;
        server.scratch = arena;
    }
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    std.debug.print("zhdb listening on 0.0.0.0:{d}\n", .{port});
    if (server.gc_interval_ms > 0) {
        const g = std.Thread.spawn(.{}, gcLoop, .{ server, io }) catch null;
        if (g) |t| t.detach() else std.debug.print("gc thread failed to start\n", .{});
    }
    while (true) {
        const stream = listener.accept(io) catch |e| {
            std.debug.print("accept failed: {s}\n", .{@errorName(e)});
            continue;
        };
        const t = std.Thread.spawn(.{}, handleConnection, .{ server, io, stream }) catch {
            stream.close(io);
            continue;
        };
        t.detach();
    }
}
const Out = struct {
    io: std.Io,
    stream: std.Io.net.Stream,
    tls: ?*tls_mod.Server = null,
    buf: [16384]u8 = undefined,
    writer: std.Io.Writer = undefined,
    fn init(self: *Out, io: std.Io, stream: std.Io.net.Stream) void {
        self.io = io;
        self.stream = stream;
        self.tls = null;
        self.writer = .{ .buffer = &self.buf, .vtable = &vtable };
    }
    fn emit(self: *Out, bytes: []const u8) !void {
        if (self.tls) |t| {
            try t.writeAll(bytes);
        } else {
            var tmp: [4096]u8 = undefined;
            var sw = self.stream.writer(self.io, &tmp);
            try sw.interface.writeAll(bytes);
            try sw.interface.flush();
        }
    }
    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Out = @alignCast(@fieldParentPtr("writer", w));
        const buffered = w.buffered();
        if (buffered.len > 0) self.emit(buffered) catch return error.WriteFailed;
        var consumed: usize = 0;
        for (data, 0..) |chunk, idx| {
            const times = if (idx + 1 == data.len) @max(splat, 1) else 1;
            var t: usize = 0;
            while (t < times) : (t += 1) {
                self.emit(chunk) catch return error.WriteFailed;
                consumed += chunk.len;
            }
        }
        w.end = 0;
        return consumed;
    }
    const vtable = std.Io.Writer.VTable{ .drain = drain };
};
fn saveTableName(path: []const u8) []const u8 {
    if (std.c.getenv("ZHDB_TABLE")) |v| {
        const name = std.mem.span(v);
        if (name.len != 0) return name;
    }
    const base = std.fs.path.basename(path);
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse base.len;
    const stem = base[0..dot];
    return if (stem.len != 0) stem else "data";
}

fn gcLoop(server: *Server, io: std.Io) void {
    while (true) {
        const ns: u64 = server.gc_interval_ms * 1_000_000;
        std.Io.sleep(io, .{ .nanoseconds = @intCast(ns) }, .awake) catch {};
        server.mutex.lockUncancelable(io);
        const n = server.engine.gcTick();
        if (n > 0 and server.writeback) {
            if (server.db_path) |dp| {
                server.engine.saveSnapshotFile(io, std.heap.page_allocator, saveTableName(dp), dp) catch {};
            }
        }
        server.mutex.unlock(io);
        if (n > 0) std.debug.print("[gc] reclaimed {d} table(s)\n", .{n});
    }
}
fn handleConnection(server: *Server, io: std.Io, stream: std.Io.net.Stream) void {
    const cid = next_conn_id.fetchAdd(1, .monotonic);
    engine_mod.lock_owner = cid;
    defer server.engine.releaseLocks();
    engine_mod.setPgFloatStyle(true);
    defer stream.close(io);
    var out = Out{ .io = io, .stream = stream };
    out.init(io, stream);
    var conn = Conn{ .stream = stream, .io = io, .qarena = std.heap.ArenaAllocator.init(std.heap.page_allocator) };
    defer {
        // Retain at most one analytical workspace. No session owns it after handoff.
        if (server.groups != null and conn.qarena.queryCapacity() <= 2 << 30) {
            server.scratch_lock.lock();
            if (server.scratch == null) {
                server.scratch = conn.qarena;
                conn.qarena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            }
            server.scratch_lock.unlock();
        }
        conn.qarena.deinit();
    }
    handleSession(server, io, std.heap.page_allocator, &conn, &out) catch |e| {
        std.debug.print("session ended: {s}\n", .{@errorName(e)});
    };
    server.engine.flushCosts(io);
    out.writer.flush() catch {};
}
const Conn = struct {
    stream: std.Io.net.Stream,
    io: std.Io,
    tls: ?*tls_mod.Server = null,
    buf: [65536]u8 = undefined,
    pos: usize = 0,
    len: usize = 0,
    txn: engine_mod.TxnCtx = .{},
    qarena: std.heap.ArenaAllocator = undefined,
    last_error: bool = false,
    aborted_txn: bool = false,
    txn_recovered: bool = false,
    pid: u32 = 0,
    secret: u32 = 0,
    cancel_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    const max_msg: u32 = 64 * 1024 * 1024;
    fn fill(self: *Conn, want: usize) !void {
        if (self.len - self.pos >= want) return;
        const rem = self.len - self.pos;
        if (rem > 0 and self.pos > 0) std.mem.copyForwards(u8, self.buf[0..rem], self.buf[self.pos..self.len]);
        self.pos = 0;
        self.len = rem;
        while (self.len < want) {
            var n: usize = 0;
            if (self.tls) |t| {
                n = try t.read(self.buf[self.len..]);
            } else {
                var iov = [1][]u8{self.buf[self.len..]};
                const op: std.Io.Operation = .{ .net_read = .{
                    .socket_handle = self.stream.socket.handle,
                    .data = &iov,
                } };
                const res = try self.io.operate(op);
                n = (try res.net_read).data_len;
            }
            if (n == 0) return error.EndOfStream;
            self.len += n;
        }
    }
    fn readExact(self: *Conn, n: usize) ![]u8 {
        if (n > self.buf.len) return error.MessageTooLong;
        try self.fill(n);
        const out = self.buf[self.pos .. self.pos + n];
        self.pos += n;
        return out;
    }
    fn readExactInto(self: *Conn, dst: []u8) !void {
        var off: usize = 0;
        while (off < dst.len) {
            if (self.pos < self.len) {
                const take = @min(self.len - self.pos, dst.len - off);
                @memcpy(dst[off .. off + take], self.buf[self.pos .. self.pos + take]);
                self.pos += take;
                off += take;
                continue;
            }
            var n: usize = 0;
            if (self.tls) |t| {
                n = try t.read(dst[off..]);
            } else {
                var iov = [1][]u8{dst[off..]};
                const op: std.Io.Operation = .{ .net_read = .{
                    .socket_handle = self.stream.socket.handle,
                    .data = &iov,
                } };
                const res = try self.io.operate(op);
                n = (try res.net_read).data_len;
            }
            if (n == 0) return error.EndOfStream;
            off += n;
        }
    }
};
fn checkMd5Password(alloc: std.mem.Allocator, pw: []const u8, user: []const u8, salt: [4]u8, payload: []const u8) bool {
    if (payload.len < 35 or !std.mem.eql(u8, payload[0..3], "md5")) return false;
    var inner_buf: [128]u8 = undefined;
    if (pw.len + user.len > inner_buf.len) return false;
    @memcpy(inner_buf[0..pw.len], pw);
    @memcpy(inner_buf[pw.len .. pw.len + user.len], user);
    var inner: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(inner_buf[0 .. pw.len + user.len], &inner, .{});
    const inner_hex = std.fmt.bytesToHex(inner, .lower);
    var outer_buf: [36]u8 = undefined;
    @memcpy(outer_buf[0..32], &inner_hex);
    @memcpy(outer_buf[32..36], &salt);
    var outer: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(&outer_buf, &outer, .{});
    const outer_hex = std.fmt.bytesToHex(outer, .lower);
    _ = alloc;
    return std.ascii.eqlIgnoreCase(payload[3..35], &outer_hex);
}
fn writeCommandComplete(writer: *std.Io.Writer, tag: []const u8) !void {
    var buf: [256]u8 = undefined;
    if (tag.len + 1 > buf.len) return error.TagTooLong;
    @memcpy(buf[0..tag.len], tag);
    buf[tag.len] = 0;
    try writeMsg(writer, MSG_COMMAND_COMPLETE, buf[0 .. tag.len + 1]);
}
fn writeMsg(writer: *std.Io.Writer, tag: u8, payload: []const u8) !void {
    var lb: [4]u8 = undefined;
    std.mem.writeInt(u32, &lb, @intCast(payload.len + 4), .big);
    try writer.writeAll(&[_]u8{tag});
    try writer.writeAll(&lb);
    try writer.writeAll(payload);
}
fn writeInt32(buf: *std.ArrayList(u8), alloc: std.mem.Allocator, v: i32) !void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(i32, &b, v, .big);
    try buf.appendSlice(alloc, &b);
}
fn handleSession(server: *Server, io: std.Io, alloc: std.mem.Allocator, conn: *Conn, out: *Out) !void {
    const writer = &out.writer;
    var user: []const u8 = "zhdb";
    while (true) {
        const lb = try conn.readExact(4);
        const len = std.mem.readInt(u32, lb[0..4], .big);
        if (len < 8 or len > 1024 * 1024) return error.InvalidStartup;
        const body = try conn.readExact(len - 4);
        const code = std.mem.readInt(u32, body[0..4], .big);
        if (code == 80877102) {
            if (body.len >= 12) {
                const cpid = std.mem.readInt(u32, body[4..8], .big);
                const ckey = std.mem.readInt(u32, body[8..12], .big);
                server.cancel_lock.lock();
                if (server.cancel_map.get(cpid)) |target| {
                    if (target.secret == ckey) target.cancel_requested.store(true, .release);
                }
                server.cancel_lock.unlock();
            }
            return;
        }
        if (code == 80877103 or code == 80877104) {
            if (code == 80877103 and server.tls) {
                try writer.writeAll("S");
                try writer.flush();
                const ts = try alloc.create(tls_mod.Server);
                ts.* = tls_mod.Server.init(io, conn.stream);
                try ts.handshake();
                out.tls = ts;
                conn.tls = ts;
                continue;
            }
            try writer.writeAll("N");
            try writer.flush();
            continue;
        }
        var it = std.mem.splitScalar(u8, body[4..], 0);
        while (it.next()) |k| {
            const v = it.next() orelse break;
            if (std.ascii.eqlIgnoreCase(k, "user") and v.len > 0) user = alloc.dupe(u8, v) catch user;
        }
        break;
    }
    {
        conn.pid = server.next_pid.fetchAdd(1, .monotonic);
        var kb: [4]u8 = undefined;
        io.random(&kb);
        conn.secret = std.mem.readInt(u32, &kb, .big);
        server.cancel_lock.lock();
        server.cancel_map.put(conn.pid, conn) catch {};
        server.cancel_lock.unlock();
    }
    defer {
        server.cancel_lock.lock();
        _ = server.cancel_map.remove(conn.pid);
        server.cancel_lock.unlock();
    }
    if (server.password) |pw| {
        if (server.scram) {
            try scramAuth(server, conn, alloc, io, writer, pw);
        } else {
        var salt: [4]u8 = undefined;
        io.random(&salt);
        var ab = std.ArrayList(u8).empty;
        defer ab.deinit(alloc);
        try writeInt32(&ab, alloc, 5);
        try ab.appendSlice(alloc, &salt);
        try writeMsg(writer, MSG_AUTH_OK, ab.items);
        try writer.flush();
        const hdr = conn.readExact(5) catch return;
        if (hdr[0] != 'p') return error.AuthFailed;
        var hb: [4]u8 = undefined;
        @memcpy(&hb, hdr[1..5]);
        const plen = std.mem.readInt(u32, &hb, .big);
        if (plen < 8 or plen > 1024) return error.AuthFailed;
        const payload = conn.readExact(plen - 4) catch return;
        if (!checkMd5Password(alloc, pw, user, salt, payload)) {
            try sendError(alloc, writer, "28P01", "password authentication failed");
            try writer.flush();
            return error.AuthFailed;
        }
        }
    }
    server.mutex.lockUncancelable(io);
    server.engine.fireLoginTriggers(alloc);
    server.mutex.unlock(io);
    try sendAuthOk(alloc, writer, conn.pid, conn.secret);
    try writer.flush();
    const ProtoStmt = struct { q: []const u8, oids: []const i64 };
    const ProtoPortal = struct { q: []const u8, params: []const ?[]const u8, fmts: []const u16, oids: []const i64 };
    var proto_arena = std.heap.ArenaAllocator.init(alloc);
    defer proto_arena.deinit();
    const pa = proto_arena.allocator();
    var stmts = std.StringHashMap(ProtoStmt).init(pa);
    var portals = std.StringHashMap(ProtoPortal).init(pa);
    while (true) {
        const hdr = conn.readExact(5) catch return;
        const tag: u8 = hdr[0];
        var hb: [4]u8 = undefined;
        @memcpy(&hb, hdr[1..5]);
        const mlen = std.mem.readInt(u32, &hb, .big);
        if (mlen < 4 or mlen > Conn.max_msg) return;
        const need: usize = mlen - 4;
        var heap: ?[]u8 = null;
        var payload: []u8 = undefined;
        if (need > conn.buf.len) {
            heap = alloc.alloc(u8, need) catch return;
            payload = heap.?;
            conn.readExactInto(payload) catch {
                alloc.free(heap.?);
                return;
            };
        } else {
            payload = conn.readExact(need) catch return;
        }
        defer if (heap) |h| alloc.free(h);
        switch (tag) {
            'Q' => {
                const q = std.mem.trimEnd(u8, payload, &[_]u8{0});
                if (isCopyFromStdin(q)) {
                    try handleCopy(server, io, alloc, conn, writer, q);
                } else {
                    try runSimpleQuery(server, io, alloc, conn, writer, q);
                }
            },
            'P' => {
                var it = std.mem.splitScalar(u8, payload, 0);
                const name = it.next() orelse "";
                const q = it.next() orelse "";
                const qz = std.mem.indexOfScalar(u8, payload, 0) orelse payload.len;
                var po = qz + 1;
                const qe = std.mem.indexOfScalarPos(u8, payload, po, 0) orelse payload.len;
                po = qe + 1;
                var oids: []const i64 = &.{};
                if (po + 2 <= payload.len) {
                    const np = std.mem.readInt(u16, payload[po..][0..2], .big);
                    po += 2;
                    const arr = try pa.alloc(i64, np);
                    var oi: usize = 0;
                    while (oi < np and po + 4 <= payload.len) : (oi += 1) {
                        arr[oi] = std.mem.readInt(i32, payload[po..][0..4], .big);
                        po += 4;
                    }
                    oids = arr;
                }
                stmts.put(pa.dupe(u8, name) catch name, .{ .q = pa.dupe(u8, q) catch q, .oids = oids }) catch {};
                try writeMsg(writer, '1', "");
                try writer.flush();
            },
            'B' => {
                var bi: usize = 0;
                const pe = std.mem.indexOfScalarPos(u8, payload, bi, 0) orelse payload.len;
                const portal_name = payload[bi..pe];
                bi = pe + 1;
                const se = std.mem.indexOfScalarPos(u8, payload, bi, 0) orelse payload.len;
                const stmt_name = payload[bi..se];
                bi = se + 1;
                var fmts: []const u16 = &.{};
                if (bi + 2 <= payload.len) {
                    const nfmt = std.mem.readInt(u16, payload[bi..][0..2], .big);
                    bi += 2;
                    const arr = try pa.alloc(u16, nfmt);
                    var fi: usize = 0;
                    while (fi < nfmt and bi + 2 <= payload.len) : (fi += 1) {
                        arr[fi] = std.mem.readInt(u16, payload[bi..][0..2], .big);
                        bi += 2;
                    }
                    fmts = arr;
                }
                var params: []const ?[]const u8 = &.{};
                if (bi + 2 <= payload.len) {
                    const np = std.mem.readInt(u16, payload[bi..][0..2], .big);
                    bi += 2;
                    const arr = try pa.alloc(?[]const u8, np);
                    var pi: usize = 0;
                    while (pi < np and bi + 4 <= payload.len) : (pi += 1) {
                        const vlen = std.mem.readInt(i32, payload[bi..][0..4], .big);
                        bi += 4;
                        if (vlen < 0) {
                            arr[pi] = null;
                        } else {
                            const n: usize = @intCast(vlen);
                            if (bi + n > payload.len) break;
                            arr[pi] = try pa.dupe(u8, payload[bi .. bi + n]);
                            bi += n;
                        }
                    }
                    params = arr;
                }
                const ps = stmts.get(stmt_name) orelse {
                    try sendError(alloc, writer, "26000", "prepared statement does not exist");
                    try writer.flush();
                    continue;
                };
                portals.put(pa.dupe(u8, portal_name) catch portal_name, .{ .q = ps.q, .params = params, .fmts = fmts, .oids = ps.oids }) catch {};
                try writeMsg(writer, '2', "");
                try writer.flush();
            },
            'D' => {
                const kind = payload[0];
                const ne = std.mem.indexOfScalarPos(u8, payload, 1, 0) orelse payload.len;
                const name = payload[1..ne];
                if (kind == 'S') {
                    if (stmts.get(name)) |ps| {
                        try sendParamDescription(alloc, writer, ps.q, ps.oids);
                        try describeQuery(server, io, alloc, writer, ps.q);
                    } else try writeMsg(writer, MSG_NO_DATA, "");
                } else if (kind == 'P') {
                    if (portals.get(name)) |pt| {
                        const text = substituteParams(alloc, pt.q, pt.params, pt.fmts, pt.oids) catch pt.q;
                        defer if (text.ptr != pt.q.ptr) alloc.free(text);
                        try describeQuery(server, io, alloc, writer, text);
                    } else try writeMsg(writer, MSG_NO_DATA, "");
                } else try writeMsg(writer, MSG_NO_DATA, "");
                try writer.flush();
            },
            'E' => {
                const ne = std.mem.indexOfScalarPos(u8, payload, 0, 0) orelse payload.len;
                const name = payload[0..ne];
                if (portals.get(name)) |pt| {
                    const text = substituteParams(alloc, pt.q, pt.params, pt.fmts, pt.oids) catch |e| {
                        if (e == error.BinaryParamUnsupported) {
                            try sendError(alloc, writer, "0A000", "binary parameter format is not supported for this type");
                        } else {
                            try sendError(alloc, writer, "22023", "invalid parameter value");
                        }
                        try writer.flush();
                        continue;
                    };
                    defer if (text.ptr != pt.q.ptr) alloc.free(text);
                    try runSimpleQueryNoReady(server, io, alloc, conn, writer, text, false);
                }
                try writer.flush();
            },
            'S' => {
                try writeMsg(writer, MSG_READY, "I");
                try writer.flush();
            },
            'H' => try writer.flush(),
            'C' => {
                const kind = payload[0];
                const ne = std.mem.indexOfScalarPos(u8, payload, 1, 0) orelse payload.len;
                const name = payload[1..ne];
                if (kind == 'S') _ = stmts.remove(name);
                if (kind == 'P') _ = portals.remove(name);
                try writeMsg(writer, MSG_CLOSE_COMPLETE, "");
                try writer.flush();
            },
            'X' => return,
            else => {},
        }
    }
}
fn hmacSha256(out: *[32]u8, msg: []const u8, key: []const u8) void {
    std.crypto.auth.hmac.sha2.HmacSha256.create(out, msg, key);
}
fn pbkdf2Sha256(pw: []const u8, salt: []const u8, iters: u32, out: *[32]u8) void {
    var msg = std.ArrayList(u8).empty;
    defer msg.deinit(std.heap.page_allocator);
    const a = std.heap.page_allocator;
    msg.appendSlice(a, salt) catch return;
    msg.appendSlice(a, &[_]u8{ 0, 0, 0, 1 }) catch return;
    var u: [32]u8 = undefined;
    hmacSha256(&u, msg.items, pw);
    out.* = u;
    var i: u32 = 2;
    while (i <= iters) : (i += 1) {
        var nu: [32]u8 = undefined;
        hmacSha256(&nu, &u, pw);
        u = nu;
        for (out, u) |*o, x| o.* ^= x;
    }
}
fn b64Alloc(alloc: std.mem.Allocator, src: []const u8) ![]u8 {
    const enc = std.base64.standard.Encoder;
    const out = try alloc.alloc(u8, enc.calcSize(src.len));
    return @constCast(enc.encode(out, src));
}
fn readAuthPayload(conn: *Conn, alloc: std.mem.Allocator) ![]u8 {
    const hdr = conn.readExact(5) catch return error.AuthFailed;
    if (hdr[0] != 'p') return error.AuthFailed;
    var hb: [4]u8 = undefined;
    @memcpy(&hb, hdr[1..5]);
    const plen = std.mem.readInt(u32, &hb, .big);
    if (plen < 4 or plen > 1024 * 1024) return error.AuthFailed;
    const n: usize = plen - 4;
    if (n <= conn.buf.len) return alloc.dupe(u8, conn.readExact(n) catch return error.AuthFailed);
    const out = try alloc.alloc(u8, n);
    conn.readExactInto(out) catch return error.AuthFailed;
    return out;
}
fn scramAuth(server: *Server, conn: *Conn, alloc: std.mem.Allocator, io: std.Io, writer: *std.Io.Writer, pw: []const u8) !void {
    _ = server;
    {
        var b = std.ArrayList(u8).empty;
        defer b.deinit(alloc);
        try writeInt32(&b, alloc, 10);
        try b.appendSlice(alloc, "SCRAM-SHA-256\x00\x00");
        try writeMsg(writer, MSG_AUTH_OK, b.items);
        try writer.flush();
    }
    const first_payload = readAuthPayload(conn, alloc) catch return error.AuthFailed;
    defer alloc.free(first_payload);
    const mz = std.mem.indexOfScalar(u8, first_payload, 0) orelse return error.AuthFailed;
    if (!std.ascii.eqlIgnoreCase(first_payload[0..mz], "SCRAM-SHA-256")) return error.AuthFailed;
    if (mz + 5 > first_payload.len) return error.AuthFailed;
    var dlb: [4]u8 = undefined;
    @memcpy(&dlb, first_payload[mz + 1 .. mz + 5]);
    const dlen: usize = std.mem.readInt(u32, &dlb, .big);
    if (mz + 5 + dlen > first_payload.len) return error.AuthFailed;
    const cfirst = try alloc.dupe(u8, first_payload[mz + 5 .. mz + 5 + dlen]);
    defer alloc.free(cfirst);
    if (cfirst.len < 3 or !std.mem.eql(u8, cfirst[0..3], "n,,")) return error.AuthFailed;
    const cf_bare = cfirst[3..];
    const rp = std.mem.indexOf(u8, cf_bare, "r=") orelse return error.AuthFailed;
    var cnonce = cf_bare[rp + 2 ..];
    if (std.mem.indexOfScalar(u8, cnonce, ',')) |c2| cnonce = cnonce[0..c2];
    var rnd: [18]u8 = undefined;
    io.random(&rnd);
    const snonce = try b64Alloc(alloc, &rnd);
    defer alloc.free(snonce);
    var salt: [16]u8 = undefined;
    io.random(&salt);
    const salt_b64 = try b64Alloc(alloc, &salt);
    defer alloc.free(salt_b64);
    const server_first = try std.fmt.allocPrint(alloc, "r={s}{s},s={s},i=4096", .{ cnonce, snonce, salt_b64 });
    defer alloc.free(server_first);
    {
        var b = std.ArrayList(u8).empty;
        defer b.deinit(alloc);
        try writeInt32(&b, alloc, 11);
        try b.appendSlice(alloc, server_first);
        try writeMsg(writer, MSG_AUTH_OK, b.items);
        try writer.flush();
    }
    const final_payload = readAuthPayload(conn, alloc) catch return error.AuthFailed;
    defer alloc.free(final_payload);
    const pp = std.mem.lastIndexOf(u8, final_payload, ",p=") orelse return error.AuthFailed;
    const cfwo = final_payload[0..pp];
    const proof_b64 = final_payload[pp + 3 ..];
    const auth_msg = try std.fmt.allocPrint(alloc, "{s},{s},{s}", .{ cf_bare, server_first, cfwo });
    defer alloc.free(auth_msg);
    var salted: [32]u8 = undefined;
    pbkdf2Sha256(pw, &salt, 4096, &salted);
    var ckey: [32]u8 = undefined;
    hmacSha256(&ckey, "Client Key", &salted);
    var skey: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&ckey, &skey, .{});
    var csig: [32]u8 = undefined;
    hmacSha256(&csig, auth_msg, &skey);
    var expected: [32]u8 = undefined;
    for (&expected, ckey, csig) |*e, a, b| e.* = a ^ b;
    var got: [32]u8 = undefined;
    const dsz = std.base64.standard.Decoder.calcSizeForSlice(proof_b64) catch return error.AuthFailed;
    if (dsz != 32) return error.AuthFailed;
    std.base64.standard.Decoder.decode(&got, proof_b64) catch return error.AuthFailed;
    if (!std.mem.eql(u8, &expected, &got)) {
        try sendError(alloc, writer, "28P01", "password authentication failed");
        try writer.flush();
        return error.AuthFailed;
    }
    var sk: [32]u8 = undefined;
    hmacSha256(&sk, "Server Key", &salted);
    var ssig: [32]u8 = undefined;
    hmacSha256(&ssig, auth_msg, &sk);
    const v_b64 = try b64Alloc(alloc, &ssig);
    defer alloc.free(v_b64);
    {
        var b = std.ArrayList(u8).empty;
        defer b.deinit(alloc);
        try writeInt32(&b, alloc, 12);
        try b.appendSlice(alloc, "v=");
        try b.appendSlice(alloc, v_b64);
        try writeMsg(writer, MSG_AUTH_OK, b.items);
        try writer.flush();
    }
}
fn sendAuthOk(alloc: std.mem.Allocator, writer: *std.Io.Writer, pid: u32, secret: u32) !void {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    try writeInt32(&buf, alloc, 0);
    try writeMsg(writer, MSG_AUTH_OK, buf.items);
    const params = [_][2][]const u8{
        .{ "server_version", "18.1" },  .{ "server_encoding", "UTF8" },           .{ "client_encoding", "UTF8" }, .{ "DateStyle", "ISO, MDY" },         .{ "TimeZone", "UTC" },
        .{ "integer_datetimes", "on" }, .{ "standard_conforming_strings", "on" }, .{ "is_superuser", "on" },      .{ "session_authorization", "zhdb" },
    };
    for (params) |p| {
        var pb = std.ArrayList(u8).empty;
        defer pb.deinit(alloc);
        try pb.appendSlice(alloc, p[0]);
        try pb.append(alloc, 0);
        try pb.appendSlice(alloc, p[1]);
        try pb.append(alloc, 0);
        try writeMsg(writer, MSG_PARAM, pb.items);
    }
    var kb = std.ArrayList(u8).empty;
    defer kb.deinit(alloc);
    try writeInt32(&kb, alloc, @bitCast(pid));
    try writeInt32(&kb, alloc, @bitCast(secret));
    try writeMsg(writer, MSG_BACKEND_KEY, kb.items);
    var ni: usize = 0;
    while (ni < engine_mod.noticeCount()) : (ni += 1) try sendNotice(alloc, writer, ni);
    try writeMsg(writer, MSG_READY, "I");
}
fn shimStatement(t: []const u8) ?[]const u8 {
    if (std.ascii.startsWithIgnoreCase(t, "COMMIT PREPARED") or std.ascii.startsWithIgnoreCase(t, "ROLLBACK PREPARED") or std.ascii.startsWithIgnoreCase(t, "PREPARE TRANSACTION")) return null;
    const prefixes = [_]struct { p: []const u8, tag: []const u8 }{
        .{ .p = "BEGIN", .tag = "BEGIN" },
        .{ .p = "START TRANSACTION", .tag = "BEGIN" },
        .{ .p = "COMMIT", .tag = "COMMIT" },
        .{ .p = "ROLLBACK", .tag = "ROLLBACK" },
        .{ .p = "END", .tag = "COMMIT" },
        .{ .p = "DISCARD ", .tag = "DISCARD ALL" },
        .{ .p = "LISTEN ", .tag = "LISTEN" },
        .{ .p = "UNLISTEN ", .tag = "UNLISTEN" },
    };
    for (prefixes) |x| {
        if (std.ascii.startsWithIgnoreCase(t, x.p)) return x.tag;
    }
    return null;
}
fn quoteParam(alloc: std.mem.Allocator, out: *std.ArrayList(u8), v: []const u8) !void {
    try out.append(alloc, '\'');
    for (v) |ch| {
        if (ch == '\'') try out.append(alloc, '\'');
        try out.append(alloc, ch);
    }
    try out.append(alloc, '\'');
}
fn numericOid(oid: i64) bool {
    return oid == 20 or oid == 21 or oid == 23 or oid == 26 or oid == 700 or oid == 701 or oid == 16;
}
fn looksNumeric(v: []const u8) bool {
    if (v.len == 0) return false;
    for (v) |ch| if (!std.ascii.isDigit(ch) and ch != '-' and ch != '.' and ch != 'e' and ch != 'E' and ch != '+') return false;
    return true;
}
fn binaryParamLiteral(alloc: std.mem.Allocator, oid: i64, v: []const u8) ![]u8 {
    switch (oid) {
        16 => {
            if (v.len != 1) return error.BinaryParamUnsupported;
            return alloc.dupe(u8, if (v[0] != 0) "TRUE" else "FALSE");
        },
        21 => {
            if (v.len != 2) return error.BinaryParamUnsupported;
            var b: [2]u8 = undefined;
            @memcpy(&b, v);
            return std.fmt.allocPrint(alloc, "{d}", .{std.mem.readInt(i16, &b, .big)});
        },
        23, 26 => {
            if (v.len != 4) return error.BinaryParamUnsupported;
            var b: [4]u8 = undefined;
            @memcpy(&b, v);
            return std.fmt.allocPrint(alloc, "{d}", .{std.mem.readInt(i32, &b, .big)});
        },
        20 => {
            if (v.len != 8) return error.BinaryParamUnsupported;
            var b: [8]u8 = undefined;
            @memcpy(&b, v);
            return std.fmt.allocPrint(alloc, "{d}", .{std.mem.readInt(i64, &b, .big)});
        },
        700 => {
            if (v.len != 4) return error.BinaryParamUnsupported;
            var b: [4]u8 = undefined;
            @memcpy(&b, v);
            const f: f32 = @bitCast(std.mem.readInt(u32, &b, .big));
            return std.fmt.allocPrint(alloc, "{d}", .{f});
        },
        701 => {
            if (v.len != 8) return error.BinaryParamUnsupported;
            var b: [8]u8 = undefined;
            @memcpy(&b, v);
            const f: f64 = @bitCast(std.mem.readInt(u64, &b, .big));
            return std.fmt.allocPrint(alloc, "{d}", .{f});
        },
        25, 1042, 1043, 19 => {
            var out = std.ArrayList(u8).empty;
            try quoteParam(alloc, &out, v);
            return out.toOwnedSlice(alloc);
        },
        2950 => {
            if (v.len != 16) return error.BinaryParamUnsupported;
            return std.fmt.allocPrint(alloc, "'{x:0>8}-{x:0>4}-{x:0>4}-{x:0>4}-{x:0>12}'", .{
                std.mem.readInt(u32, v[0..4], .big),
                std.mem.readInt(u16, v[4..6], .big),
                std.mem.readInt(u16, v[6..8], .big),
                std.mem.readInt(u16, v[8..10], .big),
                (@as(u64, std.mem.readInt(u16, v[10..12], .big)) << 32) | std.mem.readInt(u32, v[12..16], .big),
            });
        },
        else => return error.BinaryParamUnsupported,
    }
}
fn substituteParams(alloc: std.mem.Allocator, q: []const u8, params: []const ?[]const u8, fmts: []const u16, oids: []const i64) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    var changed = false;
    while (i < q.len) {
        if (q[i] == '$' and i + 1 < q.len and std.ascii.isDigit(q[i + 1])) {
            var j = i + 1;
            var n: usize = 0;
            while (j < q.len and std.ascii.isDigit(q[j])) : (j += 1) n = n * 10 + (q[j] - '0');
            const idx = n - 1;
            if (idx < params.len) {
                changed = true;
                const fmt: u16 = if (fmts.len == 1) fmts[0] else if (idx < fmts.len) fmts[idx] else 0;
                if (params[idx]) |v| {
                    if (fmt == 0) {
                        const oid: i64 = if (idx < oids.len) oids[idx] else 0;
                        if (numericOid(oid) and looksNumeric(v)) {
                            try out.appendSlice(alloc, v);
                        } else try quoteParam(alloc, &out, v);
                    } else {
                        const oid: i64 = if (idx < oids.len) oids[idx] else 0;
                        const lit = try binaryParamLiteral(alloc, oid, v);
                        defer alloc.free(lit);
                        try out.appendSlice(alloc, lit);
                    }
                } else {
                    try out.appendSlice(alloc, "NULL");
                }
                i = j;
                continue;
            }
        }
        try out.append(alloc, q[i]);
        i += 1;
    }
    if (!changed) {
        out.deinit(alloc);
        return @constCast(q);
    }
    return out.toOwnedSlice(alloc);
}
const LazyResult = struct {
    names: [][]const u8,
    rows: [][]Value,
};

fn lazyKeyPart(key: []const u8, idx: usize) []const u8 {
    var it = std.mem.splitScalar(u8, key, 0x1f);
    var i: usize = 0;
    while (it.next()) |p| : (i += 1) {
        if (i == idx) return p;
    }
    return "";
}

fn lazyQuery(db: *storage.Db, stmt: sql.Stmt, arena: std.mem.Allocator) !LazyResult {
    if (stmt != .select) return error.LazyModeOnlyAggregates;
    const sel = stmt.select;
    if (db.planLazy(sel)) |plan| {
        const r = try db.streamAgg(plan.ci, plan.agg, plan.filter, null);
        const v: Value = if (plan.avg)
            .{ .float = if (r.count > 0) @as(f64, @floatFromInt(r.sum)) / @as(f64, @floatFromInt(r.count)) else 0 }
        else switch (plan.agg) {
            .count => .{ .int = @intCast(r.count) },
            .sum => .{ .int = @intCast(r.sum) },
            .min => .{ .int = r.min },
            .max => .{ .int = r.max },
        };
        const names = try arena.alloc([]const u8, 1);
        names[0] = "?column?";
        const row = try arena.alloc(Value, 1);
        row[0] = v;
        const rows = try arena.alloc([]Value, 1);
        rows[0] = row;
        return .{ .names = names, .rows = rows };
    } else |e| {
        if (e != error.NotLazyEligible) return e;
    }
    const p = try db.planLazyGroup(arena, sel);
    const grows = try db.streamGroupMulti(arena, p.key_cols, p.specs, p.filter, p.str_filter, p.limit, p.order_spec, p.desc);
    const names = try arena.alloc([]const u8, sel.items.len);
    for (sel.items, 0..) |it, i| {
        names[i] = it.alias orelse switch (it.expr.*) {
            .column => |n| n,
            .column_idx => |c| c.name,
            .call => |c| c.name,
            else => "?column?",
        };
    }
    const rows = try arena.alloc([]Value, grows.len);
    for (grows, 0..) |g, ri| {
        const row = try arena.alloc(Value, sel.items.len);
        for (sel.items, 0..) |_, i| {
            if (p.item_key[i]) |ki| {
                const txt = lazyKeyPart(g.key, ki);
                const ci = p.key_cols[ki];
                row[i] = if (db.cols[ci].kind == .int)
                    .{ .int = std.fmt.parseInt(i64, txt, 10) catch 0 }
                else
                    .{ .text = txt };
            } else if (p.item_spec[i]) |si| {
                row[i] = if (p.specs[si].avg) .{ .float = g.fl[si] } else .{ .int = @intCast(g.vals[si]) };
            } else {
                row[i] = .null;
            }
        }
        rows[ri] = row;
    }
    return .{ .names = names, .rows = rows };
}

const SpinLock = struct {
    flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    fn lock(self: *SpinLock) void {
        while (self.flag.swap(true, .acquire)) std.atomic.spinLoopHint();
    }
    fn unlock(self: *SpinLock) void {
        self.flag.store(false, .release);
    }
};
fn tableRw(server: *Server, name: []const u8) *std.Io.RwLock {
    server.table_rw_spin.lock();
    defer server.table_rw_spin.unlock();
    if (server.table_rw.get(name)) |l| return l;
    const l = std.heap.page_allocator.create(std.Io.RwLock) catch @panic("table lock oom");
    l.* = std.Io.RwLock.init;
    const key = std.heap.page_allocator.dupe(u8, name) catch @panic("table lock oom");
    server.table_rw.put(key, l) catch @panic("table lock oom");
    return l;
}
const Kind = enum {
    read,
    dml,
    other,
};
fn exprHasSubqueryPg(e: *sql.Expr) bool {
    return engine_mod.exprHasSubquery(e);
}
fn dmlHasSubquery(stmt: sql.Stmt) bool {
    return switch (stmt) {
        .insert => |i| blk: {
            for (i.rows) |row| for (row) |e| if (exprHasSubqueryPg(e)) break :blk true;
            break :blk false;
        },
        .update => |u| blk: {
            for (u.assignments) |a| if (exprHasSubqueryPg(a.value)) break :blk true;
            if (u.where) |w| if (exprHasSubqueryPg(w)) break :blk true;
            break :blk false;
        },
        .delete => |d| if (d.where) |w| exprHasSubqueryPg(w) else false,
        else => false,
    };
}
fn collectTables(sel: *sql.Select, out: *[64][]const u8, n: *usize, depth: usize) bool {
    if (depth > 4) return false;
    switch (sel.from orelse return false) {
        .table => |t| {
            if (n.* < out.len) {
                out[n.*] = t;
                n.* += 1;
            } else return false;
        },
        .subquery => |sub| if (!collectTables(sub, out, n, depth + 1)) return false,
        .function => return false,
        .values => return false,
    }
    if (sel.join) |j| {
        if (n.* < out.len) {
            out[n.*] = j.table;
            n.* += 1;
        } else return false;
        if (!collectExprTables(j.on, out, n, depth)) return false;
    }
    if (sel.union_all) |u| if (!collectTables(u, out, n, depth + 1)) return false;
    for (sel.items) |it| if (!collectExprTables(it.expr, out, n, depth)) return false;
    if (sel.where) |w| if (!collectExprTables(w, out, n, depth)) return false;
    if (sel.having) |h| if (!collectExprTables(h, out, n, depth)) return false;
    for (sel.group_by) |g| if (!collectExprTables(g, out, n, depth)) return false;
    for (sel.order_by) |o| if (!collectExprTables(o.expr, out, n, depth)) return false;
    return true;
}
fn collectExprTables(e: *sql.Expr, out: *[64][]const u8, n: *usize, depth: usize) bool {
    switch (e.*) {
        .in_subquery => |x| {
            if (!collectExprTables(x.operand, out, n, depth)) return false;
            return collectTables(x.sub, out, n, depth + 1);
        },
        .exists => |x| return collectTables(x.sub, out, n, depth + 1),
        .binary => |b| return collectExprTables(b.lhs, out, n, depth) and collectExprTables(b.rhs, out, n, depth),
        .negate => |x| return collectExprTables(x, out, n, depth),
        .not => |x| return collectExprTables(x, out, n, depth),
        .call => |c| {
            for (c.args) |a| if (!collectExprTables(a, out, n, depth)) return false;
            return true;
        },
        .case_expr => |c| {
            for (c.whens) |w| {
                if (!collectExprTables(w.cond, out, n, depth)) return false;
                if (!collectExprTables(w.then, out, n, depth)) return false;
            }
            if (c.else_expr) |el| if (!collectExprTables(el, out, n, depth)) return false;
            return true;
        },
        .is_null => |x| return collectExprTables(x.operand, out, n, depth),
        .like => |x| return collectExprTables(x.operand, out, n, depth) and collectExprTables(x.pattern, out, n, depth),
        .in_list => |x| {
            if (!collectExprTables(x.operand, out, n, depth)) return false;
            for (x.items) |it| if (!collectExprTables(it, out, n, depth)) return false;
            return true;
        },
        .between => |x| return collectExprTables(x.operand, out, n, depth) and
            collectExprTables(x.low, out, n, depth) and collectExprTables(x.high, out, n, depth),
        .cast => |x| return collectExprTables(x.operand, out, n, depth),
        else => return true,
    }
}
fn materializeReferenced(server: *Server, io: std.Io, stmt: sql.Stmt) void {
    if (stmt != .select) return;
    var names: [64][]const u8 = undefined;
    var n: usize = 0;
    if (!collectTables(stmt.select, &names, &n, 0)) return;
    var any_lazy = false;
    var any_catalog = false;
    for (0..n) |i| {
        if (server.engine.isLazy(names[i])) any_lazy = true;
        if (std.mem.startsWith(u8, names[i], "pg_")) any_catalog = true;
    }
    if (!any_lazy and !any_catalog) return;
    server.mutex.lockUncancelable(io);
    if (any_catalog) server.engine.refreshCatalogIfNeeded();
    if (any_lazy) {
        for (0..n) |i| {
            if (server.engine.findColumnar(names[i])) |ct| {
                // Small tables keep the row path (lower peak, faster for the 10M suite).
                // Large lazy columnar tables skip the 100M-row Value materialization
                // and are executed by the columnar path directly.
                if (ct.nrows <= 20_000_000) server.engine.materialize(names[i]);
            } else {
                server.engine.materialize(names[i]);
            }
        }
    }
    server.mutex.unlock(io);
}
fn canShareSelect(server: *Server, sel: *sql.Select) bool {
    var names: [64][]const u8 = undefined; var n: usize = 0;
    if (!collectTables(sel, &names, &n, 0) or sel.join != null or sel.more_joins.len > 0 or sel.extra_from.len > 0) return false;
    for (0..n) |i| {
        const nm = names[i];
        if (std.mem.startsWith(u8, nm, "pg_") or std.mem.startsWith(u8, nm, "information_schema.")) return false;
        const rc = server.engine.rowCount(nm) orelse return false;
        if (rc == 0 and server.engine.isLazy(nm)) return false;
    }
    return true;
}
fn classifyStmt(server: *Server, stmt: sql.Stmt) Kind {
    if (stmt == .select and canShareSelect(server, stmt.select)) return .read;
    switch (stmt) {
        .insert, .update, .delete, .truncate, .create_index => {
            if (dmlHasSubquery(stmt)) return .other;
            return .dml;
        },
        else => return .other,
    }
}
fn writeTable(stmt: sql.Stmt) ?[]const u8 {
    return switch (stmt) {
        .insert => |i| i.table,
        .update => |u| u.table,
        .delete => |d| d.table,
        .truncate => |t| t,
        .create_index => |c| c.table,
        .vacuum => |v| v,
        else => null,
    };
}
fn isCopyFromStdin(q: []const u8) bool {
    const t = std.mem.trimStart(u8, q, " \t\r\n");
    if (t.len < 5 or !std.ascii.eqlIgnoreCase(t[0..4], "copy")) return false;
    var i: usize = 4;
    while (i < t.len and std.ascii.isWhitespace(t[i])) i += 1;
    if (i >= t.len or t[i] == '(') return false;
    if (std.mem.indexOf(u8, t, ";") != null) {
        if (std.mem.indexOfScalarPos(u8, t, i, ';') != t.len - 1) return false;
    }
    var lb: [1024]u8 = undefined;
    const n = @min(t.len, lb.len);
    const low = std.ascii.lowerString(lb[0..n], t[0..n]);
    return std.mem.indexOf(u8, low, "from stdin") != null;
}
fn startsWithIgnoreCase(hay: []const u8, needle: []const u8) bool {
    const t = std.mem.trimStart(u8, hay, " \t\r\n");
    return t.len >= needle.len and std.ascii.eqlIgnoreCase(t[0..needle.len], needle);
}
fn handleCopy(
    server: *Server,
    io: std.Io,
    alloc: std.mem.Allocator,
    conn: *Conn,
    writer: *std.Io.Writer,
    q: []const u8,
) !void {
    engine_mod.clearNotices();
    const qtext = try alloc.dupe(u8, q);
    defer alloc.free(qtext);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var parser = sql.Parser.init(a, qtext) catch {
        try sendError(alloc, writer, "42601", "syntax error");
        try writeMsg(writer, MSG_READY, "I");
        try writer.flush();
        return;
    };
    const stmt = parser.parseStatement() catch {
        try sendError(alloc, writer, "42601", "syntax error");
        try writeMsg(writer, MSG_READY, "I");
        try writer.flush();
        return;
    };
    const cp = switch (stmt) {
        .copy => |c| c,
        else => {
            try sendError(alloc, writer, "42601", "COPY: expected FROM");
            try writeMsg(writer, MSG_READY, "I");
            try writer.flush();
            return;
        },
    };
    var data = std.ArrayList(u8).empty;
    defer data.deinit(alloc);
    if (std.ascii.eqlIgnoreCase(cp.path, "stdin")) {
        var body = std.ArrayList(u8).empty;
        defer body.deinit(alloc);
        try body.append(alloc, 0);
        try body.appendSlice(alloc, &[_]u8{ 0, 0 });
        try writeMsg(writer, 'G', body.items);
        try writer.flush();
        while (true) {
            const hdr = conn.readExact(5) catch break;
            const tag = hdr[0];
            var hb: [4]u8 = undefined;
            @memcpy(&hb, hdr[1..5]);
            const mlen = std.mem.readInt(u32, &hb, .big);
            if (mlen < 4) break;
            const payload = conn.readExact(mlen - 4) catch break;
            switch (tag) {
                'd' => try data.appendSlice(alloc, payload),
                'c' => break,
                'f' => {
                    try sendError(alloc, writer, "57014", "COPY aborted");
                    try writeMsg(writer, MSG_READY, "I");
                    try writer.flush();
                    return;
                },
                'H' => try writer.flush(),
                'S' => {},
                else => {},
            }
        }
    } else {
        var path = cp.path;
        if (path.len >= 2 and path[0] == '\'') {
            var endp: usize = 1;
            while (endp < path.len and path[endp] != '\'') endp += 1;
            path = path[1..endp];
        }
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(4 * 1024 * 1024 * 1024)) catch {
            try sendError(alloc, writer, "58030", "COPY: cannot read file");
            try writeMsg(writer, MSG_READY, "I");
            try writer.flush();
            return;
        };
        defer alloc.free(bytes);
        try data.appendSlice(alloc, bytes);
    }
    server.mutex.lockUncancelable(io);
    const in_txn = conn.txn.in_txn;
    server.engine.setTxnContext(&conn.txn);
    if (!in_txn) server.engine.beginTxn();
    const n = server.engine.copyFromData(alloc, cp, data.items, false) catch |e| {
        if (in_txn) {
            conn.aborted_txn = true;
            server.engine.rollbackTxn();
        } else server.engine.rollbackTxn();
        server.engine.resetTxnContext();
        server.mutex.unlock(io);
        var ni2: usize = 0;
        while (ni2 < engine_mod.noticeCount()) : (ni2 += 1) try sendNotice(alloc, writer, ni2);
        try sendError(alloc, writer, engine_mod.sqlStateFor(e), engine_mod.diagMessage() orelse @errorName(e));
        try writeMsg(writer, MSG_READY, "I");
        try writer.flush();
        return;
    };
    if (!in_txn) server.engine.commitTxn(io) catch {};
    server.engine.resetTxnContext();
    server.mutex.unlock(io);
    var ni3: usize = 0;
    while (ni3 < engine_mod.noticeCount()) : (ni3 += 1) try sendNotice(alloc, writer, ni3);
    server.engine.buildColumnar(cp.table) catch {};
    var tag: [64]u8 = undefined;
    const t = std.fmt.bufPrint(&tag, "COPY {d}", .{n}) catch "COPY";
    try writeCommandComplete(writer, t);
    try writeMsg(writer, MSG_READY, "I");
    try writer.flush();
}
fn runSimpleQuery(server: *Server, io: std.Io, alloc: std.mem.Allocator, conn: *Conn, writer: *std.Io.Writer, q: []const u8) !void {
    try runSimpleQueryNoReady(server, io, alloc, conn, writer, q, false);
    try writeMsg(writer, MSG_READY, "I");
    try writer.flush();
}
fn runSimpleQueryNoReady(server: *Server, io: std.Io, alloc: std.mem.Allocator, conn: *Conn, writer: *std.Io.Writer, q: []const u8, binary: bool) !void {
    const stmts = sql.splitStatements(alloc, q) catch {
        try sendError(alloc, writer, "42601", "could not split statements");
        return;
    };
    defer alloc.free(stmts);
    for (stmts) |text| {
        const t = std.mem.trim(u8, text, " \t\r\n");
        if (t.len == 0) continue;
        if (conn.cancel_requested.swap(false, .acquire)) {
            try sendError(alloc, writer, "57014", "canceling statement due to user request");
            return;
        }
        if (std.ascii.startsWithIgnoreCase(t, "BEGIN") or std.ascii.startsWithIgnoreCase(t, "START TRANSACTION")) {
            server.mutex.lockUncancelable(io);
            server.engine.setTxnContext(&conn.txn);
            server.engine.beginTxn();
            server.engine.resetTxnContext();
            server.mutex.unlock(io);
            try writeCommandComplete(writer, "BEGIN");
            continue;
        }
        if ((std.ascii.startsWithIgnoreCase(t, "COMMIT") and !std.ascii.startsWithIgnoreCase(t, "COMMIT PREPARED")) or
            (std.ascii.startsWithIgnoreCase(t, "END") and (t.len == 3 or t[3] == ' ' or t[3] == ';')))
        {
            server.mutex.lockUncancelable(io);
            const was_aborted = conn.aborted_txn;
            engine_mod.clearNotices();
            server.engine.setTxnContext(&conn.txn);
            server.engine.commitTxn(io) catch {};
            if (was_aborted or conn.txn_recovered) engine_mod.clearNotices();
            conn.aborted_txn = false;
            conn.txn_recovered = false;
            conn.last_error = false;
            server.engine.resetTxnContext();
            server.mutex.unlock(io);
            server.locks.releaseAll(conn.txn.txid);
            var ni: usize = 0;
            while (ni < engine_mod.noticeCount()) : (ni += 1) try sendNotice(alloc, writer, ni);
            try writeCommandComplete(writer, "COMMIT");
            continue;
        }
        if (std.ascii.startsWithIgnoreCase(t, "SAVEPOINT")) {
            const nm = std.mem.trim(u8, t["SAVEPOINT".len..], " \t\r\n;");
            server.mutex.lockUncancelable(io);
            server.engine.savepointCreate(nm) catch {};
            server.mutex.unlock(io);
            try writeCommandComplete(writer, "SAVEPOINT");
            continue;
        }
        if (std.ascii.startsWithIgnoreCase(t, "RELEASE")) {
            var nm = std.mem.trim(u8, t["RELEASE".len..], " \t\r\n;");
            if (std.ascii.startsWithIgnoreCase(nm, "SAVEPOINT")) nm = std.mem.trim(u8, nm["SAVEPOINT".len..], " \t\r\n;");
            server.mutex.lockUncancelable(io);
            server.engine.savepointRelease(nm);
            server.mutex.unlock(io);
            try writeCommandComplete(writer, "RELEASE");
            continue;
        }
        if (std.ascii.startsWithIgnoreCase(t, "ROLLBACK TO")) {
            var nm = std.mem.trim(u8, t["ROLLBACK TO".len..], " \t\r\n;");
            if (std.ascii.startsWithIgnoreCase(nm, "SAVEPOINT")) nm = std.mem.trim(u8, nm["SAVEPOINT".len..], " \t\r\n;");
            server.mutex.lockUncancelable(io);
            server.engine.savepointRollbackTo(nm);
            conn.aborted_txn = false;
            conn.txn_recovered = true;
            server.mutex.unlock(io);
            try writeCommandComplete(writer, "ROLLBACK");
            continue;
        }
        if ((std.ascii.startsWithIgnoreCase(t, "ROLLBACK") and !std.ascii.startsWithIgnoreCase(t, "ROLLBACK PREPARED")) or std.ascii.startsWithIgnoreCase(t, "ABORT")) {
            server.mutex.lockUncancelable(io);
            const was_aborted_rb = conn.aborted_txn;
            engine_mod.clearNotices();
            server.engine.setTxnContext(&conn.txn);
            server.engine.rollbackTxn();
            if (was_aborted_rb) engine_mod.clearNotices();
            conn.aborted_txn = false;
            conn.last_error = false;
            conn.txn_recovered = false;
            server.engine.resetTxnContext();
            server.mutex.unlock(io);
            server.locks.releaseAll(conn.txn.txid);
            var ni: usize = 0;
            while (ni < engine_mod.noticeCount()) : (ni += 1) try sendNotice(alloc, writer, ni);
            try writeCommandComplete(writer, "ROLLBACK");
            continue;
        }
        if (conn.aborted_txn) {
            if (std.ascii.startsWithIgnoreCase(t, "PREPARE TRANSACTION")) { conn.aborted_txn = false; conn.txn_recovered = false; continue; }
            try sendError(alloc, writer, "25P02", "current transaction is aborted, commands ignored until end of transaction block");
            continue;
        }
        if (shimStatement(t)) |tag| {
            // BEGIN/COMMIT/ROLLBACK are answered here without going through the
            // engine, so transaction-scoped state (table locks) must be released
            // explicitly at the end of the transaction.
            if (std.mem.eql(u8, tag, "COMMIT") or std.mem.eql(u8, tag, "ROLLBACK")) server.engine.releaseLocks();
            try writeCommandComplete(writer, tag);
            continue;
        }
        if (std.ascii.startsWithIgnoreCase(t, "SHOW ")) {
            const show_name = std.mem.trim(u8, t[5..], " \t\r\n;");
            const is_sp = std.ascii.eqlIgnoreCase(show_name, "search_path");
            const is_iso = std.ascii.eqlIgnoreCase(show_name, "transaction_isolation");
            const is_ver = std.ascii.eqlIgnoreCase(show_name, "server_version");
            const is_sv = std.ascii.eqlIgnoreCase(show_name, "schema_version");
            var cols = [_][]const u8{if (is_sp) "search_path" else "setting"};
            try sendRowDescription(alloc, writer, &cols, null, null, null);
            const sp = server.engine.currentSearchPath();
            var svbuf: [24]u8 = undefined;
            const sv = std.fmt.bufPrint(&svbuf, "{d}", .{server.engine.schema_version}) catch "1";
            const setting: []const u8 = if (is_sp) sp else if (is_iso) server.engine.isolationName() else if (is_ver) "15.0" else if (is_sv) sv else "zhdb";
            var row = [_]value.Value{.{ .text = setting }};
            try sendDataRow(alloc, writer, &row, &.{}, false);
            try writeCommandComplete(writer, "SHOW");
            continue;
        }
        if (server.groups != null and conn.qarena.queryCapacity() == 0) {
            server.scratch_lock.lock();
            if (server.scratch) |arena| conn.qarena = arena;
            server.scratch = null;
            server.scratch_lock.unlock();
        }
        _ = conn.qarena.reset(.retain_capacity);
        const a = conn.qarena.allocator();
        if (sql.numericError(text)) |ne| {
            const em = sql.numericErrMessage(alloc, ne) catch "numeric literal error";
            try sendError(alloc, writer, "42601", em);
            return;
        }
        var parser = sql.Parser.init(a, text) catch {
            try sendError(alloc, writer, "42601", "syntax error");
            return;
        };
        const stmt = parser.parseStatement() catch {
            const et = parser.errTokenText();
            const em = if (et.len == 0) "syntax error at end of input" else try std.fmt.allocPrint(alloc, "syntax error at or near \"{s}\"", .{et});
            try sendErrorAt(alloc, writer, "42601", em, parser.errOffset());
            return;
        };
        if (parser.errTokenText().len != 0 and !std.mem.eql(u8, parser.errTokenText(), ";")) {
            const et = parser.errTokenText();
            const em = try std.fmt.allocPrint(alloc, "syntax error at or near \"{s}\"", .{et});
            try sendErrorAt(alloc, writer, "42601", em, parser.errOffset());
            return;
        }
        if (server.groups) |source| {
            var psource = source;
            if (stmt == .select) {
                if (stmt.select.where) |w| psource = source.pruneWhere(a, w) catch source;
            }
            if (psource.execute(a, stmt) catch null) |rs| {
                const res = engine_mod.Result{ .columns = rs.names, .rows = rs.rows };
                try sendResult(alloc, writer, res, stmt, t, binary, null);
                continue;
            }
            var local = engine_mod.Engine.init(std.heap.smp_allocator);
            local.io = io;
            defer local.deinit();
            psource.prepare(&local, a, parser.toks, stmt) catch |e| {
                try sendError(alloc, writer, "0A000", @errorName(e));
                return;
            };
            const res = local.exec(a, stmt) catch |e| {
                try sendError(alloc, writer, engine_mod.sqlStateFor(e), @errorName(e));
                return;
            };
            try sendResult(alloc, writer, res, stmt, t, binary, stmtColumnOids(&local, a, stmt.select, res.columns));
            continue;
        }
        if (server.lazy_db) |ldb| {
            const res = lazyQuery(ldb, stmt, a) catch |e| {
                ldb.releaseDicts();
                try sendError(alloc, writer, "0A000", @errorName(e));
                continue;
            };
            var sample: []const Value = &.{};
            if (res.rows.len > 0) sample = res.rows[0];
            try sendRowDescription(alloc, writer, res.names, sample, null, null);
            for (res.rows) |row| try sendDataRow(alloc, writer, row, &.{}, false);
            const tag = try std.fmt.allocPrint(alloc, "SELECT {d}", .{res.rows.len});
            try writeCommandComplete(writer, tag);
            ldb.releaseDicts();
            if (comptime builtin.os.tag == .linux) _ = malloc_trim(0);
            continue;
        }
        const wt = writeTable(stmt);
        const owner: u64 = if (conn.txn.in_txn) conn.txn.txid else server.next_stmt_owner.fetchAdd(1, .monotonic);
        if (wt) |name| {
            if (std.c.getenv("ZHDB_EXPLAIN") != null) std.debug.print("[lock] acquire owner={d} table={s} txn={}\n", .{ owner, name, conn.txn.in_txn });
            server.locks.acquire(owner, name, 5_000_000_000) catch |e| {
                if (e == error.DeadlockDetected) {
                    try sendError(alloc, writer, "40P01", "deadlock detected");
                } else if (server.engine.isolation == 2) {
                    // Serializable transactions surface a concurrent write as a
                    // serialization failure, not as a lock timeout.
                    try sendError(alloc, writer, "40001", "could not serialize access due to concurrent update");
                } else {
                    try sendError(alloc, writer, "55P03", "lock timeout");
                }
                return;
            };
        }
        // Blocking LOCK TABLE. This runs outside server.mutex, so a waiter that
        // sleeps here does not stop the holder from reaching COMMIT. LockMgr
        // queues waiters on a condition variable and is released by the
        // existing releaseAll() calls at COMMIT/ROLLBACK.
        if (stmt == .lock_table) {
            const lt = stmt.lock_table;
            var waited: usize = 0;
            for (lt.names) |nm| {
                while (true) {
                    server.locks.acquire(owner, nm, 1_000_000) catch |e| {
                        if (e == error.DeadlockDetected) {
                            try sendError(alloc, writer, "40P01", "deadlock detected");
                            return;
                        }
                        if (e != error.Timeout) break;
                        if (lt.nowait or waited >= 30_000) {
                            try sendError(alloc, writer, "55P03", "lock timeout");
                            return;
                        }
                        const ts: std.c.timespec = .{ .sec = 0, .nsec = 2_000_000 };
                        _ = std.c.nanosleep(&ts, null);
                        waited += 2;
                        continue;
                    };
                    break;
                }
            }
        }
        materializeReferenced(server, io, stmt);
        const kind = classifyStmt(server, stmt);
        const in_txn = conn.txn.in_txn;
        var names: [64][]const u8 = undefined;
        var n_names: usize = 0;
        switch (stmt) {
            .select => |sel| {
                _ = collectTables(sel, &names, &n_names, 0);
            },
            else => {
                if (wt) |n| {
                    names[0] = n;
                    n_names = 1;
                }
            },
        }
        var sort_i: usize = 1;
        while (sort_i < n_names) : (sort_i += 1) {
            const key = names[sort_i];
            var j = sort_i;
            while (j > 0 and std.mem.order(u8, names[j - 1], key) == .gt) : (j -= 1) names[j] = names[j - 1];
            names[j] = key;
        }
        var uniq: usize = 0;
        for (0..n_names) |k| {
            if (uniq > 0 and std.mem.eql(u8, names[uniq - 1], names[k])) continue;
            names[uniq] = names[k];
            uniq += 1;
        }
        n_names = uniq;
        const shared_global = kind != .other;
        if (std.c.getenv("ZHDB_EXPLAIN") != null) std.debug.print("[lock] kind={s} tables={d} shared_global={}\n", .{ @tagName(kind), n_names, shared_global });
        var locks_held: [64]?*std.Io.RwLock = undefined;
        @memset(&locks_held, null);
        var held: usize = 0;
        if (kind == .read or kind == .dml) {
            for (0..n_names) |k| {
                const l = tableRw(server, names[k]);
                if (kind == .dml) l.lockUncancelable(io) else l.lockSharedUncancelable(io);
                locks_held[held] = l;
                held += 1;
            }
        }
        if (shared_global) server.mutex.lockSharedUncancelable(io) else server.mutex.lockUncancelable(io);
        if (in_txn) server.engine.setTxnContext(&conn.txn);
        dropTablePages(io, server);
        server.engine.suppress_dup = containsIgnoreCase(t, "on conflict") and containsIgnoreCase(t, "do nothing");
        const res = server.engine.exec(a, stmt) catch |e| {
            server.engine.suppress_dup = false;
            conn.last_error = true;
            conn.aborted_txn = in_txn and !std.ascii.startsWithIgnoreCase(t, "PREPARE TRANSACTION");
            server.engine.resetTxnContext();
            if (in_txn and conn.txn.in_txn) {
                server.engine.setTxnContext(&conn.txn);
                server.engine.rollbackTxn();
                server.engine.resetTxnContext();
                server.locks.releaseAll(conn.txn.txid);
            }
            if (wt) |name| {
                if (!conn.txn.in_txn) server.locks.release(owner, name);
            }
            if (shared_global) server.mutex.unlockShared(io) else server.mutex.unlock(io);
            for (0..held) |i| {
                const l = locks_held[i].?;
                if (kind == .dml) l.unlock(io) else l.unlockShared(io);
            }
            var ni2: usize = 0;
            while (ni2 < engine_mod.noticeCount()) : (ni2 += 1) try sendNotice(alloc, writer, ni2);
            try sendError(alloc, writer, engine_mod.sqlStateFor(e), engine_mod.diagMessage() orelse @errorName(e));
            return;
        };
        conn.last_error = false;
        if (shared_global) server.mutex.unlockShared(io) else server.mutex.unlock(io);
        for (0..held) |i| {
            const l = locks_held[i].?;
            if (kind == .dml) l.unlock(io) else l.unlockShared(io);
        }
        if (res.copy_out == null) {
            var ni: usize = 0;
            while (ni < engine_mod.noticeCount()) : (ni += 1) try sendNotice(alloc, writer, ni);
        }
        switch (stmt) {
            .select, .explain, .explain_any, .declare_cursor, .fetch_cursor, .close_cursor, .prepare, .execute, .deallocate, .set, .reset, .raw, .copy => {},
            else => server.engine.logStmt(io, t) catch {},
        }
        if (stmt == .prepare_xact) {
            conn.txn.in_txn = false;
            server.locks.releaseAll(conn.txn.txid);
        }
        if (in_txn) server.engine.setTxnContext(&conn.txn);
        if (server.writeback) {
            if (server.db_path) |dp| {
                switch (stmt) {
                    .insert, .update, .delete, .truncate, .create_index, .vacuum => {
                        server.mutex.lockUncancelable(io);
                        server.engine.saveSnapshotFile(io, alloc, saveTableName(dp), dp) catch {};
                        server.mutex.unlock(io);
                    },
                    else => {},
                }
            }
        }
        server.engine.checkpointCosts(io);
        if (in_txn) server.engine.resetTxnContext();
        if (wt) |name| {
            if (!conn.txn.in_txn) server.locks.release(owner, name);
        }
        var stmt_oids: ?[]i32 = null;
        if (stmt == .select) stmt_oids = stmtColumnOids(server.engine, a, stmt.select, res.columns);
        try sendResult(alloc, writer, res, stmt, t, binary, stmt_oids);
    }
}
fn sendResult(alloc: std.mem.Allocator, writer: *std.Io.Writer, res: engine_mod.Result, stmt: sql.Stmt, q: []const u8, binary: bool, stmt_oids: ?[]i32) !void {
    if (res.copy_out) |data| {
        var np: usize = 0;
        while (np < engine_mod.noticeCount()) : (np += 1) {
            if (engine_mod.noticeIsPre(np)) try sendNotice(alloc, writer, np);
        }
        var body = std.ArrayList(u8).empty;
        defer body.deinit(alloc);
        try body.append(alloc, 0);
        var nc: [2]u8 = undefined;
        std.mem.writeInt(u16, &nc, @intCast(res.copy_cols), .big);
        try body.appendSlice(alloc, &nc);
        for (0..res.copy_cols) |_| try body.appendSlice(alloc, &[_]u8{ 0, 0 });
        try writeMsg(writer, 'H', body.items);
        if (data.len > 0) {
            // PostgreSQL sends COPY TO data one row per CopyData message; clients
            // such as libpqxx `stream_from` rely on row boundaries being visible.
            var start: usize = 0;
            while (start < data.len) {
                const end = if (std.mem.indexOfScalarPos(u8, data, start, '\n')) |nl| nl + 1 else data.len;
                try writeMsg(writer, 'd', data[start..end]);
                start = end;
            }
        }
        try writeMsg(writer, 'c', "");
        var nn: usize = 0;
        while (nn < engine_mod.noticeCount()) : (nn += 1) {
            if (!engine_mod.noticeIsPre(nn)) try sendNotice(alloc, writer, nn);
        }
        var tag: [64]u8 = undefined;
        const t = std.fmt.bufPrint(&tag, "COPY {d}", .{res.affected}) catch "COPY";
        try writeCommandComplete(writer, t);
        return;
    }
    if (res.columns.len > 0) {
        const sample = if (res.rows.len > 0) res.rows[0] else null;
        const oids = alloc.alloc(i32, res.columns.len) catch return error.OutOfMemory;
        defer alloc.free(oids);
        for (res.columns, 0..) |c, i| {
            const fo = resultOid(c, if (sample) |r| if (i < r.len) r[i] else null else null, q);
            oids[i] = if (stmt_oids) |so| (if (i < so.len and so[i] != 0) so[i] else fo) else fo;
        }
        if (binary) for (oids) |oid| switch (oid) {
            16, 19, 20, 21, 23, 25, 700, 701, 1042, 1043 => {},
            else => {
                try sendError(alloc, writer, "0A000", "binary result format is not supported for this type");
                return;
            },
        };
        try sendRowDescription(alloc, writer, res.columns, sample, q, oids);
        for (res.rows) |row| try sendDataRow(alloc, writer, row, oids, binary);
        var tag: [64]u8 = undefined;
        const t = if (stmt == .show) @as([]const u8, "SHOW") else std.fmt.bufPrint(&tag, "SELECT {d}", .{res.rows.len}) catch "SELECT";
        try writeCommandComplete(writer, t);
        return;
    }
    const verb: []const u8 = switch (stmt) {
        .insert => "INSERT 0",
        .delete => "DELETE",
        .update => "UPDATE",
        .create_index => "CREATE INDEX",
        .vacuum => "VACUUM",
        .create_table => "CREATE TABLE",
        .drop_table => "DROP TABLE",
        .truncate => "TRUNCATE TABLE",
        .alter_add_column, .alter_column_type, .alter_rename_column, .alter_column_default, .alter_not_null, .alter_column_storage, .alter_column_compression, .alter_reloptions, .alter_replident, .alter_table_typed, .alter_table_owner => "ALTER TABLE",
        .lock_table => "LOCK TABLE",
        .analyze => "ANALYZE",
        .drop_column => "ALTER TABLE",
        .alter_role => "ALTER ROLE",
        .alter_schema_owner, .alter_schema_rename => "ALTER SCHEMA",
        else => "SET",
    };
    var tag: [96]u8 = undefined;
    const t = switch (stmt) {
        .insert, .delete, .update => std.fmt.bufPrint(&tag, "{s} {d}", .{ verb, res.affected }) catch verb,
        else => verb,
    };
    try writeCommandComplete(writer, t);
}
fn paramCount(q: []const u8) usize {
    var max: usize = 0;
    var i: usize = 0;
    while (i + 1 < q.len) : (i += 1) {
        if (q[i] != '$') continue;
        var j = i + 1;
        var n: usize = 0;
        while (j < q.len and std.ascii.isDigit(q[j])) : (j += 1) n = n * 10 + q[j] - '0';
        if (j > i + 1) max = @max(max, n);
    }
    return max;
}
fn sendParamDescription(alloc: std.mem.Allocator, writer: *std.Io.Writer, q: []const u8, oids: []const i64) !void {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    const n: usize = if (oids.len > 0) oids.len else paramCount(q);
    var nb: [2]u8 = undefined;
    std.mem.writeInt(u16, &nb, @intCast(n), .big);
    try buf.appendSlice(alloc, &nb);
    var k: usize = 0;
    while (k < n) : (k += 1) {
        var ob: [4]u8 = undefined;
        const oid: i64 = if (k < oids.len) oids[k] else 0;
        std.mem.writeInt(i32, &ob, @intCast(oid), .big);
        try buf.appendSlice(alloc, &ob);
    }
    try writeMsg(writer, 't', buf.items);
}
fn sampleOid(name: []const u8, v: ?Value) i32 {
    if (v) |x| switch (x) {
        .boolean => return 16,
        .int => return if (std.ascii.eqlIgnoreCase(name, "count") or std.ascii.eqlIgnoreCase(name, "sum") or std.ascii.startsWithIgnoreCase(name, "int8") or std.ascii.startsWithIgnoreCase(name, "bigint")) 20 else 23,
        .float => return 701,
        else => {},
    };
    if (std.ascii.eqlIgnoreCase(name, "now") or std.ascii.eqlIgnoreCase(name, "current_timestamp") or std.ascii.startsWithIgnoreCase(name, "timestamptz")) return 1184;
    if (std.ascii.startsWithIgnoreCase(name, "numeric") or std.ascii.eqlIgnoreCase(name, "avg")) return 1700;
    return 25;
}
fn inferQueryOid(q: []const u8) ?i32 {
    if (std.mem.indexOf(u8, q, "::bigint") != null or std.mem.indexOf(u8, q, "::int8") != null) return 20;
    if (std.mem.indexOf(u8, q, "::int") != null) return 23;
    if (std.mem.indexOf(u8, q, "::timestamptz") != null or std.mem.indexOf(u8, q, "now(") != null) return 1184;
    return null;
}
fn stmtColumnOids(self: *engine_mod.Engine, alloc: std.mem.Allocator, sel: *sql.Select, cols: []const []const u8) ?[]i32 {
    const t = (if (sel.from) |f| if (f == .table) self.find(self.resolveTableName(f.table)) else null else null) orelse return null;
    const out = alloc.alloc(i32, cols.len) catch return null;
    for (cols, 0..) |c, i| {
        out[i] = 0;
        for (t.cols) |tc| if (std.ascii.eqlIgnoreCase(tc.name, c)) {
            out[i] = @intCast(self.typeOid(tc.type_name));
            break;
        };
    }
    return out;
}
fn resultOid(c: []const u8, v: ?Value, q: ?[]const u8) i32 {
    var oid = sampleOid(c, v);
    if (oid == 25 and q != null and q.?.len > 0) {
        if (inferQueryOid(q.?)) |io| oid = io;
    }
    return oid;
}
fn sendRowDescription(alloc: std.mem.Allocator, writer: *std.Io.Writer, columns: []const []const u8, sample: ?[]const Value, q: ?[]const u8, oids: ?[]const i32) !void {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    var n: [2]u8 = undefined;
    std.mem.writeInt(u16, &n, @intCast(columns.len), .big);
    try buf.appendSlice(alloc, &n);
    for (columns, 0..) |c, i| {
        try buf.appendSlice(alloc, c);
        try buf.append(alloc, 0);
        try writeInt32(&buf, alloc, 0);
        var f: [6]u8 = undefined;
        std.mem.writeInt(i16, f[0..2], 0, .big);
        const fallback = resultOid(c, if (sample) |r| if (i < r.len) r[i] else null else null, q);
        const oid = if (oids) |os| (if (i < os.len and os[i] != 0) os[i] else fallback) else fallback;
        std.mem.writeInt(u32, f[2..6], @intCast(oid), .big);
        try buf.appendSlice(alloc, &f);
        var meta: [6]u8 = undefined;
        std.mem.writeInt(i16, meta[0..2], -1, .big);
        std.mem.writeInt(i32, meta[2..6], -1, .big);
        try buf.appendSlice(alloc, &meta);
        try buf.appendSlice(alloc, &[_]u8{ 0, 0 });
    }
    try writeMsg(writer, MSG_ROW_DESC, buf.items);
}
fn sendDataRow(alloc: std.mem.Allocator, writer: *std.Io.Writer, row: []const Value, oids: []const i32, binary: bool) !void {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    var n: [2]u8 = undefined;
    std.mem.writeInt(u16, &n, @intCast(row.len), .big);
    try buf.appendSlice(alloc, &n);
    for (row, 0..) |v, i| {
        if (v.isNull()) {
            try writeInt32(&buf, alloc, -1);
            continue;
        }
        if (binary) {
            const oid = if (i < oids.len) oids[i] else 25;
            var bb: [8]u8 = undefined;
            var heap_txt: ?[]const u8 = null;
            defer if (heap_txt) |h| alloc.free(h);
            const bytes: []const u8 = switch (oid) {
                16 => blk: { bb[0] = @intFromBool(if (v == .boolean) v.boolean else if (v == .int) v.int != 0 else false); break :blk bb[0..1]; },
                21 => blk: { std.mem.writeInt(i16, bb[0..2], @intCast(if (v == .int) v.int else 0), .big); break :blk bb[0..2]; },
                23 => blk: { std.mem.writeInt(i32, bb[0..4], @intCast(if (v == .int) v.int else 0), .big); break :blk bb[0..4]; },
                20 => blk: { std.mem.writeInt(i64, bb[0..8], if (v == .int) v.int else 0, .big); break :blk bb[0..8]; },
                700 => blk: { std.mem.writeInt(u32, bb[0..4], @bitCast(@as(f32, @floatCast(if (v == .float) v.float else 0))), .big); break :blk bb[0..4]; },
                701 => blk: { std.mem.writeInt(u64, bb[0..8], @bitCast(if (v == .float) v.float else 0), .big); break :blk bb[0..8]; },
                else => blk: {
                    const s = engine_mod.formatValue(alloc, v) catch "";
                    if (v == .int or v == .uint or v == .float) heap_txt = s;
                    break :blk s;
                },
            };
            try writeInt32(&buf, alloc, @intCast(bytes.len));
            try buf.appendSlice(alloc, bytes);
            continue;
        }
        var digits: [40]u8 = undefined;
        const s: []const u8 = switch (v) {
            .boolean => |b| if (b) "t" else "f",
            inline .int, .uint => |x| std.fmt.bufPrint(&digits, "{d}", .{x}) catch unreachable,
            else => engine_mod.formatValue(alloc, v) catch "",
        };
        defer if (v == .float) alloc.free(s);
        try writeInt32(&buf, alloc, @intCast(s.len));
        try buf.appendSlice(alloc, s);
    }
    try writeMsg(writer, MSG_DATA_ROW, buf.items);
}
fn sendNotice(alloc: std.mem.Allocator, writer: *std.Io.Writer, idx: usize) !void {
    const sev = if (engine_mod.noticeIsWarning(idx)) "WARNING" else if (engine_mod.noticeIsInfo(idx)) "INFO" else "NOTICE";
    var b = std.ArrayList(u8).empty;
    defer b.deinit(alloc);
    try b.append(alloc, 'S');
    try b.appendSlice(alloc, sev);
    try b.append(alloc, 0);
    try b.append(alloc, 'V');
    try b.appendSlice(alloc, sev);
    try b.append(alloc, 0);
    try b.append(alloc, 'C');
    try b.appendSlice(alloc, "00000");
    try b.append(alloc, 0);
    try b.append(alloc, 'M');
    try b.appendSlice(alloc, engine_mod.noticeAt(idx));
    try b.append(alloc, 0);
    const det = engine_mod.noticeDetail(idx);
    if (det.len > 0) {
        try b.append(alloc, 'D');
        try b.appendSlice(alloc, det);
        try b.append(alloc, 0);
    }
    const hint = engine_mod.noticeHint(idx);
    if (hint.len > 0) {
        try b.append(alloc, 'H');
        try b.appendSlice(alloc, hint);
        try b.append(alloc, 0);
    }
    try b.append(alloc, 0);
    try writeMsg(writer, 'N', b.items);
}
fn sendErrorAt(alloc: std.mem.Allocator, writer: *std.Io.Writer, code: []const u8, msg: []const u8, pos: ?usize) !void {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    try buf.appendSlice(alloc, "SERROR\x00VERROR\x00C");
    try buf.appendSlice(alloc, code);
    try buf.append(alloc, 0);
    try buf.append(alloc, 'M');
    try buf.appendSlice(alloc, msg);
    try buf.append(alloc, 0);
    if (pos) |p| {
        try buf.append(alloc, 'P');
        var nb: [32]u8 = undefined;
        const ns = std.fmt.bufPrint(&nb, "{d}", .{p + 1}) catch "1";
        try buf.appendSlice(alloc, ns);
        try buf.append(alloc, 0);
    }
    try buf.append(alloc, 0);
    try writeMsg(writer, MSG_ERROR, buf.items);
    try writer.flush();
}
fn sendError(alloc: std.mem.Allocator, writer: *std.Io.Writer, code: []const u8, msg: []const u8) !void {
    try sendErrorAt(alloc, writer, code, msg, null);
}
fn describeQuery(server: *Server, io: std.Io, alloc: std.mem.Allocator, writer: *std.Io.Writer, q: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var parser = sql.Parser.init(a, q) catch {
        try writeMsg(writer, MSG_NO_DATA, "");
        return;
    };
    const stmt = parser.parseStatement() catch {
        try writeMsg(writer, MSG_NO_DATA, "");
        return;
    };
    if (server.groups) |source| {
        var local = engine_mod.Engine.init(std.heap.smp_allocator);
        local.io = io;
        defer local.deinit();
        source.prepare(&local, a, parser.toks, stmt) catch return writeMsg(writer, MSG_NO_DATA, "");
        const res = local.exec(a, stmt) catch return writeMsg(writer, MSG_NO_DATA, "");
        return sendRowDescription(alloc, writer, res.columns, if (res.rows.len > 0) res.rows[0] else null, q, stmtColumnOids(&local, a, stmt.select, res.columns));
    }
    if (stmt == .select) {
        server.mutex.lockUncancelable(io);
        dropTablePages(io, server);
        const res = server.engine.exec(a, stmt) catch {
            server.mutex.unlock(io);
            try writeMsg(writer, MSG_NO_DATA, "");
            return;
        };
        var col_oids: ?[]i32 = null;
        if (stmt == .select) col_oids = stmtColumnOids(server.engine, a, stmt.select, res.columns);
        server.mutex.unlock(io);
        try sendRowDescription(alloc, writer, res.columns, if (res.rows.len > 0) res.rows[0] else null, q, col_oids);
    } else {
        try writeMsg(writer, MSG_NO_DATA, "");
    }
    try writer.flush();
}

fn containsIgnoreCase(hay: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or hay.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i .. i + needle.len], needle)) return true;
    }
    return false;
}
