const std = @import("std");
pub const Wal = struct {
    path: []const u8,
    buf: std.ArrayList(u8) = .empty,
    flushed: usize = 0,
    pub fn init(path: []const u8) Wal {
        return .{ .path = path };
    }
    pub fn deinit(self: *Wal, gpa: std.mem.Allocator) void {
        self.buf.deinit(gpa);
    }
    pub fn load(self: *Wal, io: std.Io, gpa: std.mem.Allocator) ![]u8 {
        return std.Io.Dir.cwd().readFileAlloc(io, self.path, gpa, .limited(256 * 1024 * 1024)) catch |e| switch (e) {
            error.FileNotFound => try gpa.alloc(u8, 0),
            else => return e,
        };
    }
    pub fn flush(self: *Wal, io: std.Io) !void {
        if (self.buf.items.len <= self.flushed) return;
        const f = try std.Io.Dir.cwd().createFile(io, self.path, .{ .truncate = false });
        defer f.close(io);
        try f.writePositionalAll(io, self.buf.items[self.flushed..], self.flushed);
        // Durability: a commit is only acknowledged after these bytes are on
        // stable storage. Swallowing the error would let the server report
        // success for a write that a crash can lose.
        try f.sync(io);
        self.flushed = self.buf.items.len;
    }
    pub fn appendStmt(self: *Wal, gpa: std.mem.Allocator, text: []const u8) !void {
        var len: [4]u8 = undefined;
        std.mem.writeInt(u32, &len, @intCast(text.len), .little);
        try self.buf.appendSlice(gpa, &len);
        try self.buf.appendSlice(gpa, text);
    }
    pub fn appendCommit(self: *Wal, gpa: std.mem.Allocator) !void {
        try self.buf.appendSlice(gpa, &[_]u8{ 0, 0, 0, 0 });
    }
    pub fn committed(self: *Wal, gpa: std.mem.Allocator, bytes: []const u8) ![][]const u8 {
        _ = self;
        var out = std.ArrayList([]const u8).empty;
        errdefer out.deinit(gpa);
        var pending = std.ArrayList([]const u8).empty;
        defer pending.deinit(gpa);
        var pos: usize = 0;
        while (pos + 4 <= bytes.len) {
            const len = std.mem.readInt(u32, bytes[pos..][0..4], .little);
            pos += 4;
            if (len == 0) {
                for (pending.items) |t| try out.append(gpa, t);
                pending.clearRetainingCapacity();
                continue;
            }
            if (pos + len > bytes.len) break;
            try pending.append(gpa, bytes[pos .. pos + len]);
            pos += len;
        }
        return out.toOwnedSlice(gpa);
    }
};

test "wal: only committed statements are replayed" {
    const a = std.testing.allocator;
    var w = Wal.init("unused");
    defer w.deinit(a);
    try w.appendStmt(a, "INSERT A");
    try w.appendCommit(a);
    try w.appendStmt(a, "INSERT B"); // no commit marker: must not replay
    const out = try w.committed(a, w.buf.items);
    defer a.free(out);
    try std.testing.expectEqual(@as(usize, 1), out.len);
    try std.testing.expectEqualStrings("INSERT A", out[0]);
}

test "wal: torn tail is ignored" {
    const a = std.testing.allocator;
    var w = Wal.init("unused");
    defer w.deinit(a);
    try w.appendStmt(a, "INSERT A");
    try w.appendCommit(a);
    const committed_len = w.buf.items.len;
    try w.appendStmt(a, "INSERT B");
    try w.appendCommit(a);
    // Simulate a crash in the middle of the second record's text.
    const cut = committed_len + 4 + 3;
    const out = try w.committed(a, w.buf.items[0..@min(cut, w.buf.items.len)]);
    defer a.free(out);
    try std.testing.expectEqual(@as(usize, 1), out.len);
    try std.testing.expectEqualStrings("INSERT A", out[0]);
}

test "wal: truncated length prefix is ignored" {
    const a = std.testing.allocator;
    var w = Wal.init("unused");
    defer w.deinit(a);
    try w.appendStmt(a, "INSERT A");
    try w.appendCommit(a);
    try w.buf.appendSlice(a, &[_]u8{ 9, 0 }); // half a length prefix
    const out = try w.committed(a, w.buf.items);
    defer a.free(out);
    try std.testing.expectEqual(@as(usize, 1), out.len);
}
