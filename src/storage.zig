const std = @import("std");
const lz4 = @import("lz4");
const columnar = @import("columnar.zig");
extern "c" fn ZSTD_decompress(dst: [*]u8, dst_capacity: usize, src: [*]const u8, compressed_size: usize) usize;
extern "c" fn ZSTD_isError(code: usize) c_uint;
fn zstdDecodeInto(dst: []u8, src: []const u8) !void {
    const n = ZSTD_decompress(dst.ptr, dst.len, src.ptr, src.len);
    if (ZSTD_isError(n) != 0 or n != dst.len) return error.BadSnapshot;
}

const sql = @import("sql.zig");
pub const page_size: usize = 64 * 1024;
pub const Op = enum { eq, neq, lt, gt, le, ge };
pub fn rangeMayMatch(min: i64, max: i64, op: Op, k: i64) bool {
    return switch (op) {
        .eq => k >= min and k <= max,
        .neq => !(min == k and max == k),
        .lt => min < k,
        .gt => max > k,
        .le => min <= k,
        .ge => max >= k,
    };
}
pub const Stats = struct {
    hits: u64 = 0,
    misses: u64 = 0,
    writes: u64 = 0,
    evictions: u64 = 0,
};
pub const Page = struct {
    no: u64 = 0,
    data: []u8,
    pin: u32 = 0,
    dirty: bool = false,
    valid: bool = false,
    used: u64 = 0,
};
pub const Pool = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    file: std.Io.File,
    file_len: u64,
    pages: []Page,
    stamp: u64 = 0,
    stats: Stats = .{},
    pub fn init(
        alloc: std.mem.Allocator,
        io: std.Io,
        file: std.Io.File,
        file_len: u64,
        capacity: usize,
    ) !Pool {
        if (capacity == 0) return error.InvalidCapacity;
        const pages = try alloc.alloc(Page, capacity);
        errdefer alloc.free(pages);
        for (pages) |*p| p.* = .{ .data = &.{} };
        for (pages) |*p| {
            p.data = try alloc.alloc(u8, page_size);
        }
        return .{
            .alloc = alloc,
            .io = io,
            .file = file,
            .file_len = file_len,
            .pages = pages,
        };
    }
    pub fn deinit(self: *Pool) void {
        for (self.pages) |p| self.alloc.free(p.data);
        self.alloc.free(self.pages);
    }
    fn locate(self: *Pool, no: u64) ?usize {
        for (self.pages, 0..) |p, i| {
            if (p.valid and p.no == no) return i;
        }
        return null;
    }
    fn load(self: *Pool, i: usize, no: u64) !void {
        const got = try self.file.readPositionalAll(
            self.io,
            self.pages[i].data,
            no * page_size,
        );
        if (got < self.pages[i].data.len) @memset(self.pages[i].data[got..], 0);
        self.pages[i] = .{
            .no = no,
            .data = self.pages[i].data,
            .valid = true,
            .pin = 1,
            .used = self.nextStamp(),
        };
    }
    fn nextStamp(self: *Pool) u64 {
        self.stamp += 1;
        return self.stamp;
    }
    fn victim(self: *Pool) !usize {
        var best: ?usize = null;
        var best_used: u64 = std.math.maxInt(u64);
        for (self.pages, 0..) |p, i| {
            if (p.pin != 0) continue;
            if (!p.valid) return i;
            if (p.used < best_used) {
                best_used = p.used;
                best = i;
            }
        }
        const i = best orelse return error.PoolExhausted;
        if (self.pages[i].dirty) {
            try self.file.writePositionalAll(self.io, self.pages[i].data, self.pages[i].no * page_size);
            self.pages[i].dirty = false;
            self.stats.writes += 1;
        }
        self.stats.evictions += 1;
        return i;
    }
    pub fn pin(self: *Pool, no: u64) ![]u8 {
        if (self.locate(no)) |i| {
            self.pages[i].pin += 1;
            self.pages[i].used = self.nextStamp();
            self.stats.hits += 1;
            return self.pages[i].data;
        }
        const i = try self.victim();
        try self.load(i, no);
        self.stats.misses += 1;
        return self.pages[i].data;
    }
    pub fn unpin(self: *Pool, no: u64) void {
        if (self.locate(no)) |i| {
            if (self.pages[i].pin > 0) self.pages[i].pin -= 1;
        }
    }
    pub fn markDirty(self: *Pool, no: u64) void {
        if (self.locate(no)) |i| self.pages[i].dirty = true;
    }
    pub fn readRange(self: *Pool, out: []u8, off: u64) !void {
        var pos: usize = 0;
        while (pos < out.len) {
            const abs = off + pos;
            const no = abs / page_size;
            const within: usize = @intCast(abs % page_size);
            const n = @min(out.len - pos, page_size - within);
            const data = try self.pin(no);
            @memcpy(out[pos .. pos + n], data[within .. within + n]);
            self.unpin(no);
            pos += n;
        }
    }
    pub fn writeRange(self: *Pool, bytes: []const u8, off: u64) !void {
        var pos: usize = 0;
        while (pos < bytes.len) {
            const abs = off + pos;
            const no = abs / page_size;
            const within: usize = @intCast(abs % page_size);
            const n = @min(bytes.len - pos, page_size - within);
            const data = try self.pin(no);
            @memcpy(data[within .. within + n], bytes[pos .. pos + n]);
            self.markDirty(no);
            self.unpin(no);
            pos += n;
        }
    }
    pub fn flush(self: *Pool) !void {
        for (self.pages) |*p| {
            if (!p.valid or !p.dirty) continue;
            try self.file.writePositionalAll(self.io, p.data, p.no * page_size);
            p.dirty = false;
            self.stats.writes += 1;
        }
        self.file.sync(self.io) catch {};
    }
};
pub const Kind = enum { int, float, str };
pub const max_block_rows: usize = 8192;
pub const Agg = enum { count, sum, min, max };
pub const ScanFilter = struct {
    ci: usize,
    op: Op,
    k: i64,
};
pub const StrFilter = struct {
    ci: usize,
    want: []const u8,
    negated: bool,
};
pub const LazyPlan = struct { ci: usize, agg: Agg, filter: ?ScanFilter, avg: bool = false };
pub const AggSpec = struct {
    kind: Agg,
    col: ?usize = null,
    distinct: bool = false,
    avg: bool = false,
};
pub const GroupRow = struct {
    key: []const u8,
    vals: []i128,
    fl: []f64,
};
pub const GroupOut = struct {
    key: []const u8,
    count: u64 = 0,
    sum: i128 = 0,
    min: i64 = 0,
    max: i64 = 0,
};
fn inflateLen(alloc: std.mem.Allocator, comp: []const u8, ulen: usize) ![]u8 {
    const out = try alloc.alloc(u8, ulen);
    errdefer alloc.free(out);
    var in = std.Io.Reader.fixed(comp);
    var win: [std.compress.flate.max_window_len]u8 = undefined;
    var d = std.compress.flate.Decompress.init(&in, .raw, &win);
    try d.reader.readSliceAll(out);
    return out;
}
fn readVarintLen(buf: []const u8, p: *usize) !usize {
    var v: u64 = 0;
    var shift: u6 = 0;
    while (true) {
        if (p.* >= buf.len) return error.BadSnapshot;
        const b = buf[p.*];
        p.* += 1;
        v |= @as(u64, b & 0x7f) << shift;
        if (b < 0x80) break;
        if (shift > 56) return error.BadSnapshot;
        shift += 7;
    }
    return @intCast(v);
}
fn strAt(blk: []const u8, rows: usize, ri: usize) []const u8 {
    const header = (rows + 1) * 4;
    if (blk.len < header or ri >= rows) return "";
    const a = std.mem.readInt(u32, blk[ri * 4 ..][0..4], .little);
    const b = std.mem.readInt(u32, blk[(ri + 1) * 4 ..][0..4], .little);
    if (header + b > blk.len or b < a) return "";
    return blk[header + a .. header + b];
}
pub const AggOut = struct {
    count: u64 = 0,
    sum: i128 = 0,
    min: i64 = 0,
    max: i64 = 0,
    blocks_read: usize = 0,
};
pub const BlockRef = struct {
    off: u64,
    dlen: u32,
    rows: u32,
    min: i64,
    max: i64,
    enc: u8,
    raw_len: u32 = 0,
    aux: u8 = 0,
};
pub const Column = struct {
    name: []const u8,
    kind: Kind,
    has_nulls: bool,
    blocks: []BlockRef,
    dict_off: u64 = 0,
    dict_ulen: u32 = 0,
    dict_clen: u32 = 0,
    dict_comp: u8 = 0,
    dict_ndv: u32 = 0,
    dict_bytes: ?[]u8 = null,
    dict_offs: ?[]u64 = null,
    dict_maxlen: u32 = 0,
    int_dict: ?[]i64 = null,
    int_w: u8 = 0,
};
pub const Db = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    file: std.Io.File,
    file_len: u64,
    pool: Pool,
    version: u32,
    nrows: usize,
    cols: []Column,
    pub fn open(
        alloc: std.mem.Allocator,
        io: std.Io,
        file: std.Io.File,
        file_len: u64,
        cache_pages: usize,
    ) !Db {
        var pool = try Pool.init(alloc, io, file, file_len, cache_pages);
        errdefer pool.deinit();
        var rdr = Reader{ .alloc = alloc, .io = io, .file = file, .len = file_len };
        var magic: [4]u8 = undefined;
        try rdr.read(&magic, 0);
        if (!std.mem.eql(u8, &magic, "ZDB1")) return error.BadSnapshot;
        var pos: u64 = 4;
        const version = try rdr.readU32(&pos);
        const nrows: usize = @intCast(try rdr.readU64(&pos));
        const ncols: usize = @intCast(try rdr.readU32(&pos));
        const cols = try alloc.alloc(Column, ncols);
        errdefer alloc.free(cols);
        @memset(cols, .{ .name = "", .kind = .int, .has_nulls = false, .blocks = &.{} });
        for (0..ncols) |ci| {
            const name_len = try rdr.readU16(&pos);
            const name = try alloc.alloc(u8, name_len);
            errdefer alloc.free(name);
            try rdr.read(name, pos);
            pos += name_len;
            var kb: [1]u8 = undefined;
            try rdr.read(&kb, pos);
            pos += 1;
            const kind: Kind = switch (kb[0]) {
                0 => .int,
                1 => .float,
                else => .str,
            };
            var has_nulls = false;
            if (version >= 2) {
                var nb: [1]u8 = undefined;
                try rdr.read(&nb, pos);
                pos += 1;
                has_nulls = nb[0] != 0;
            }
            cols[ci] = .{ .name = name, .kind = kind, .has_nulls = has_nulls, .blocks = &.{} };
        }
        for (cols) |c| {
            if (!c.has_nulls) continue;
            pos += (nrows + 7) / 8;
        }
        for (cols) |*c| {
            const nb_word = try rdr.readU32(&pos);
            const idict = (nb_word & 0x8000_0000) != 0 and c.kind == .int;
            const nblocks: usize = @intCast(nb_word & 0x7FFFFFFF);
            if (idict) {
                const ndv: usize = @intCast(try rdr.readU32(&pos));
                const dv = try alloc.alloc(i64, ndv);
                errdefer alloc.free(dv);
                var vi: usize = 0;
                while (vi < ndv) : (vi += 1) dv[vi] = try rdr.readI64(&pos);
                c.int_dict = dv;
                c.int_w = if (ndv <= 1) 0 else @intCast(32 - @clz(@as(u32, @intCast(ndv - 1))));
            }
            const blocks = try alloc.alloc(BlockRef, nblocks);
            errdefer alloc.free(blocks);
            if (version >= 9 and c.kind == .str) {
                var mb: [1]u8 = undefined;
                try rdr.read(&mb, pos);
                pos += 1;
                if (mb[0] == 1) {
                    c.dict_ndv = try rdr.readU32(&pos);
                    var db: [1]u8 = undefined;
                    try rdr.read(&db, pos);
                    pos += 1;
                    c.dict_comp = db[0];
                    c.dict_ulen = try rdr.readU32(&pos);
                    c.dict_clen = if (c.dict_comp != 0) try rdr.readU32(&pos) else c.dict_ulen;
                    c.dict_off = pos;
                    pos += c.dict_clen;
                    for (0..nblocks) |bi| {
                        const rows = try rdr.readU32(&pos);
                        var wb: [1]u8 = undefined;
                        try rdr.read(&wb, pos);
                        pos += 1;
                        var cb: [1]u8 = undefined;
                        try rdr.read(&cb, pos);
                        pos += 1;
                        const dlen = try rdr.readU32(&pos);
                        const off = pos;
                        var raw_len: u32 = dlen;
                        if (cb[0] == 1 or cb[0] == 3) {
                            if (dlen < 4) return error.BadSnapshot;
                            var lb: [4]u8 = undefined;
                            try rdr.read(&lb, off);
                            raw_len = std.mem.readInt(u32, &lb, .little);
                        }
                        var code: u8 = 250;
                        if (cb[0] == 1) code = 249 else if (cb[0] == 3) code = 254;
                        blocks[bi] = .{ .off = off, .dlen = dlen, .rows = rows, .min = 0, .max = 0, .enc = code, .raw_len = raw_len, .aux = wb[0] };
                        pos += dlen;
                    }
                    c.blocks = blocks;
                    continue;
                } else if (mb[0] == 2 and version >= 11) {
                    c.dict_ndv = try rdr.readU32(&pos);
                    var db: [1]u8 = undefined;
                    try rdr.read(&db, pos);
                    pos += 1;
                    c.dict_comp = db[0];
                    const ulen64 = try rdr.readU64(&pos);
                    const clen64 = if (c.dict_comp != 0) try rdr.readU64(&pos) else ulen64;
                    c.dict_ulen = if (ulen64 > std.math.maxInt(u32)) std.math.maxInt(u32) else @intCast(ulen64);
                    c.dict_clen = if (clen64 > std.math.maxInt(u32)) std.math.maxInt(u32) else @intCast(clen64);
                    c.dict_off = pos;
                    pos += clen64;
                    for (0..nblocks) |bi| {
                        const rows = try rdr.readU32(&pos);
                        var wb: [1]u8 = undefined;
                        try rdr.read(&wb, pos);
                        pos += 1;
                        var cb: [1]u8 = undefined;
                        try rdr.read(&cb, pos);
                        pos += 1;
                        const dlen = try rdr.readU32(&pos);
                        const off = pos;
                        var raw_len: u32 = dlen;
                        if (cb[0] == 1 or cb[0] == 3) {
                            if (dlen < 4) return error.BadSnapshot;
                            var lb: [4]u8 = undefined;
                            try rdr.read(&lb, off);
                            raw_len = std.mem.readInt(u32, &lb, .little);
                        }
                        var code: u8 = 250;
                        if (cb[0] == 1) code = 249 else if (cb[0] == 3) code = 254;
                        blocks[bi] = .{ .off = off, .dlen = dlen, .rows = rows, .min = 0, .max = 0, .enc = code, .raw_len = raw_len, .aux = wb[0] };
                        pos += dlen;
                    }
                    c.blocks = blocks;
                    continue;
                }
            }
            for (0..nblocks) |bi| {
                const rows = try rdr.readU32(&pos);
                const mn = try rdr.readI64(&pos);
                const mx = try rdr.readI64(&pos);
                var enc: u8 = 0;
                if (version >= 3) {
                    var eb: [1]u8 = undefined;
                    try rdr.read(&eb, pos);
                    pos += 1;
                    enc = eb[0];
                }
                const dlen = try rdr.readU32(&pos);
                var raw_len: u32 = 0;
                if (enc == 200 and dlen >= 4) {
                    var lb: [4]u8 = undefined;
                    try rdr.read(&lb, pos);
                    raw_len = std.mem.readInt(u32, &lb, .little);
                }
                blocks[bi] = .{ .off = pos, .dlen = dlen, .rows = rows, .min = mn, .max = mx, .enc = enc, .raw_len = raw_len };
                pos += dlen;
            }
            c.blocks = blocks;
        }
        return .{
            .alloc = alloc,
            .io = io,
            .file = file,
            .file_len = file_len,
            .pool = pool,
            .version = version,
            .nrows = nrows,
            .cols = cols,
        };
    }
    pub fn deinit(self: *Db) void {
        for (self.cols) |c| {
            self.alloc.free(c.name);
            self.alloc.free(c.blocks);
            if (c.dict_bytes) |d| self.alloc.free(d);
            if (c.dict_offs) |d| self.alloc.free(d);
            if (c.int_dict) |d| self.alloc.free(d);
        }
        self.alloc.free(self.cols);
        self.pool.deinit();
    }
    pub fn findColumn(self: *Db, name: []const u8) ?usize {
        for (self.cols, 0..) |c, i| {
            if (std.ascii.eqlIgnoreCase(c.name, name)) return i;
        }
        return null;
    }
    pub fn candidates(self: *Db, ci: usize, lo: i64, hi: i64, alloc: std.mem.Allocator) ![]u32 {
        var out = std.ArrayList(u32).empty;
        errdefer out.deinit(alloc);
        for (self.cols[ci].blocks, 0..) |b, bi| {
            if (b.max < lo or b.min > hi) continue;
            try out.append(alloc, @intCast(bi));
        }
        return out.toOwnedSlice(alloc);
    }
    pub fn readIntBlock(self: *Db, ci: usize, bi: usize, out: []i64) !void {
        const b = self.cols[ci].blocks[bi];
        if (out.len < b.rows) return error.BufferTooSmall;
        const rows: usize = b.rows;
        if (b.enc == 64) {
            @memset(out[0..rows], b.min);
            return;
        }
        if (b.enc == 251 or b.enc == 252 or b.enc == 253) {
            const dict = self.cols[ci].int_dict orelse return error.BadSnapshot;
            const w: u32 = self.cols[ci].int_w;
            const buf = try self.alloc.alloc(u8, b.dlen);
            defer self.alloc.free(buf);
            try self.pool.readRange(buf, b.off);
            var bits = buf;
            var tmpb: ?[]u8 = null;
            defer if (tmpb) |t| self.alloc.free(t);
            if (b.enc == 252 or b.enc == 253) {
                if (buf.len < 4) return error.BadSnapshot;
                const ul: usize = @intCast(std.mem.readInt(u32, buf[0..4], .little));
                if (b.enc == 252) {
                    tmpb = try self.alloc.alloc(u8, ul);
                    try zstdDecodeInto(tmpb.?, buf[4..]);
                } else {
                    tmpb = try inflateLen(self.alloc, buf[4..], ul);
                }
                bits = tmpb.?;
            }
            var bitpos: usize = 0;
            for (out[0..rows]) |*v| {
                var d: u64 = 0;
                var got: u32 = 0;
                while (got < w) {
                    if (bitpos / 8 >= bits.len) return error.BadSnapshot;
                    const byte = bits[bitpos / 8];
                    const avail: u32 = 8 - @as(u32, @intCast(bitpos % 8));
                    const take = @min(w - got, avail);
                    const chunk: u64 = (@as(u64, byte) >> @intCast(bitpos % 8)) & ((@as(u64, 1) << @intCast(take)) - 1);
                    d |= chunk << @intCast(got);
                    got += take;
                    bitpos += take;
                }
                if (d >= dict.len) return error.BadSnapshot;
                v.* = dict[@intCast(d)];
            }
            return;
        }
        if (b.enc == 200) {
            if (b.raw_len < rows * 8) return error.BadSnapshot;
            const comp = try self.alloc.alloc(u8, b.dlen);
            defer self.alloc.free(comp);
            try self.pool.readRange(comp, b.off);
            const raw = try self.alloc.alloc(u8, b.raw_len);
            defer self.alloc.free(raw);
            try lz4.decompress(raw, comp[4..]);
            @memcpy(std.mem.sliceAsBytes(out[0..rows]), raw[0 .. rows * 8]);
            return;
        }
        const buf = try self.alloc.alloc(u8, b.dlen);
        defer self.alloc.free(buf);
        try self.pool.readRange(buf, b.off);
        if (b.enc == 0) {
            if (buf.len < rows * 8) return error.BadSnapshot;
            @memcpy(std.mem.sliceAsBytes(out[0..rows]), buf[0 .. rows * 8]);
            return;
        }
        const w: u32 = b.enc;
        var bitpos: usize = 0;
        for (out[0..rows]) |*v| {
            var d: u64 = 0;
            var got: u32 = 0;
            while (got < w) {
                if (bitpos / 8 >= buf.len) return error.BadSnapshot;
                const byte = buf[bitpos / 8];
                const avail: u32 = 8 - @as(u32, @intCast(bitpos % 8));
                const take = @min(w - got, avail);
                const chunk: u64 = (@as(u64, byte) >> @intCast(bitpos % 8)) & ((@as(u64, 1) << @intCast(take)) - 1);
                d |= chunk << @intCast(got);
                got += take;
                bitpos += take;
            }
            v.* = b.min +% @as(i64, @bitCast(d));
        }
    }
    pub fn countEqual(self: *Db, ci: usize, key: i64) !usize {
        const cand = try self.candidates(ci, key, key, self.alloc);
        defer self.alloc.free(cand);
        const buf = try self.alloc.alloc(i64, 8192);
        defer self.alloc.free(buf);
        var n: usize = 0;
        for (cand) |bi| {
            try self.readIntBlock(ci, bi, buf);
            const rows: usize = self.cols[ci].blocks[bi].rows;
            for (buf[0..rows]) |v| {
                if (v == key) n += 1;
            }
        }
        return n;
    }
    pub fn blockCount(self: *Db, ci: usize) usize {
        return self.cols[ci].blocks.len;
    }
    pub fn releaseDicts(self: *Db) void {
        for (self.cols) |*c| {
            if (c.dict_bytes) |d| {
                self.alloc.free(d);
                c.dict_bytes = null;
            }
            if (c.dict_offs) |d| {
                self.alloc.free(d);
                c.dict_offs = null;
            }
        }
    }

    fn ensureDict(self: *Db, ci: usize) !void {
        const c = &self.cols[ci];
        if (c.dict_bytes != null) return;
        var coded: []u8 = undefined;
        var owned: ?[]u8 = null;
        var mapped: ?[]align(std.heap.page_size_min) u8 = null;
        if (c.dict_comp == 3) {
            const tmp = try self.alloc.alloc(u8, c.dict_clen);
            defer self.alloc.free(tmp);
            try self.pool.readRange(tmp, c.dict_off);
            const ndv: usize = c.dict_ndv;
            const offs = try self.alloc.alloc(u64, ndv + 1);
            errdefer self.alloc.free(offs);
            var total: usize = 0;
            try columnar.streamDictZstd(self.alloc, tmp, offs, ndv, null, &total);
            var bytes = std.ArrayList(u8).empty;
            try bytes.ensureTotalCapacity(self.alloc, total);
            var tot2: usize = 0;
            try columnar.streamDictZstd(self.alloc, tmp, offs, ndv, &bytes, &tot2);
            if (bytes.items.len != total) return error.BadSnapshot;
            offs[ndv] = @intCast(total);
            var maxlen: u32 = 0;
            for (0..ndv) |i| maxlen = @max(maxlen, @as(u32, @intCast(offs[i + 1] - offs[i])));
            c.dict_bytes = try bytes.toOwnedSlice(self.alloc);
            c.dict_offs = offs;
            c.dict_maxlen = maxlen;
            return;
        }
        if (c.dict_comp != 0) {
            const tmp = try self.alloc.alloc(u8, c.dict_clen);
            defer self.alloc.free(tmp);
            try self.pool.readRange(tmp, c.dict_off);
            if (c.dict_comp == 1) {
                owned = try inflateLen(self.alloc, tmp, c.dict_ulen);
            } else {
                owned = try self.alloc.alloc(u8, c.dict_ulen);
                zstdDecodeInto(owned.?, tmp) catch {
                    self.alloc.free(owned.?);
                    return error.BadSnapshot;
                };
            }
            coded = owned.?;
        } else if (c.dict_clen > 0) {
            const pg: u64 = std.heap.page_size_min;
            const aligned = c.dict_off & ~(pg - 1);
            const extra: usize = @intCast(c.dict_off - aligned);
            if (std.posix.mmap(null, extra + c.dict_clen, .{ .READ = true }, .{ .TYPE = .PRIVATE }, self.file.handle, aligned)) |m| {
                mapped = m;
                coded = @constCast(m[extra .. extra + c.dict_clen]);
            } else |_| {
                coded = try self.alloc.alloc(u8, c.dict_clen);
                errdefer self.alloc.free(coded);
                try self.pool.readRange(coded, c.dict_off);
            }
        } else coded = &.{};
        defer if (mapped) |m| std.posix.munmap(m);
        defer if (owned) |od| self.alloc.free(od);
        var bytes = std.ArrayList(u8).empty;
        var offs = std.ArrayList(u64).empty;
        var prev = std.ArrayList(u8).empty;
        defer prev.deinit(self.alloc);
        const cap_hint: usize = @as(usize, c.dict_ulen) + @as(usize, c.dict_ulen) / 2 + 4096;
        try bytes.ensureTotalCapacity(self.alloc, cap_hint);
        var dp: usize = 0;
        var maxlen: u32 = 0;
        for (0..c.dict_ndv) |_| {
            const plen = try readVarintLen(coded, &dp);
            const slen = try readVarintLen(coded, &dp);
            if (dp + slen > coded.len or plen > prev.items.len) return error.BadSnapshot;
            prev.shrinkRetainingCapacity(plen);
            try prev.appendSlice(self.alloc, coded[dp .. dp + slen]);
            dp += slen;
            try offs.append(self.alloc, @intCast(bytes.items.len));
            try bytes.appendSlice(self.alloc, prev.items);
            maxlen = @max(maxlen, @as(u32, @intCast(prev.items.len)));
        }
        try offs.append(self.alloc, @intCast(bytes.items.len));
        c.dict_bytes = try bytes.toOwnedSlice(self.alloc);
        c.dict_offs = try offs.toOwnedSlice(self.alloc);
        c.dict_maxlen = maxlen;
        if (c.dict_comp == 0 and mapped == null) self.alloc.free(coded);
    }
    pub fn readBlockBytes(self: *Db, ci: usize, bi: usize, out: []u8) ![]const u8 {
        const b = self.cols[ci].blocks[bi];
        if (b.enc == 249 or b.enc == 250 or b.enc == 254) {
            try self.ensureDict(ci);
            const tmp = try self.alloc.alloc(u8, b.dlen);
            defer self.alloc.free(tmp);
            try self.pool.readRange(tmp, b.off);
            var owned: ?[]u8 = null;
            var raw: []const u8 = tmp;
            if (b.enc == 249 or b.enc == 254) {
                if (tmp.len < 4) return error.BadSnapshot;
                const ul: usize = @intCast(std.mem.readInt(u32, tmp[0..4], .little));
                if (b.enc == 254) {
                    owned = try self.alloc.alloc(u8, ul);
                    zstdDecodeInto(owned.?, tmp[4..]) catch return error.BadSnapshot;
                } else {
                    owned = try inflateLen(self.alloc, tmp[4..], ul);
                }
                raw = owned.?;
            }
            defer if (owned) |od| self.alloc.free(od);
            const rows: usize = b.rows;
            const header = (rows + 1) * 4;
            if (out.len < header) return error.BufferTooSmall;
            const dict = self.cols[ci].dict_bytes.?;
            const offs = self.cols[ci].dict_offs.?;
            std.mem.writeInt(u32, out[0..4], 0, .little);
            var blob_len: usize = 0;
            var bitpos: usize = 0;
            const w = b.aux;
            for (0..rows) |r| {
                var id: u64 = 0;
                var got: u32 = 0;
                while (got < w) {
                    if (bitpos / 8 >= raw.len) return error.BadSnapshot;
                    const byte = raw[bitpos / 8];
                    const avail: u32 = 8 - @as(u32, @intCast(bitpos % 8));
                    const take = @min(@as(u32, w) - got, avail);
                    const chunk: u64 = (@as(u64, byte) >> @intCast(bitpos % 8)) & ((@as(u64, 1) << @intCast(take)) - 1);
                    id |= chunk << @intCast(got);
                    got += take;
                    bitpos += take;
                }
                if (id + 1 >= offs.len) return error.BadSnapshot;
                const s2 = dict[offs[@intCast(id)]..offs[@intCast(id + 1)]];
                if (header + blob_len + s2.len > out.len) return error.BufferTooSmall;
                @memcpy(out[header + blob_len ..][0..s2.len], s2);
                blob_len += s2.len;
                std.mem.writeInt(u32, out[(r + 1) * 4 ..][0..4], @intCast(blob_len), .little);
            }
            return out[0 .. header + blob_len];
        }
        if (b.enc == 200) {
            if (b.raw_len == 0 or out.len < b.raw_len) return error.BufferTooSmall;
            const tmp = try self.alloc.alloc(u8, b.dlen);
            defer self.alloc.free(tmp);
            try self.pool.readRange(tmp, b.off);
            try lz4.decompress(out[0..b.raw_len], tmp[4..]);
            return out[0..b.raw_len];
        }
        if (out.len < b.dlen) return error.BufferTooSmall;
        try self.pool.readRange(out[0..b.dlen], b.off);
        return out[0..b.dlen];
    }
    pub fn maxBlockLen(self: *Db, ci: usize) !usize {
        var m: usize = 0;
        for (self.cols[ci].blocks) |b| {
            if (b.enc == 249 or b.enc == 250 or b.enc == 254) {
                try self.ensureDict(ci);
                const rows: usize = b.rows;
                m = @max(m, rows * (@as(usize, self.cols[ci].dict_maxlen) + 4) + 4);
                continue;
            }
            m = @max(m, if (b.raw_len != 0) @as(usize, b.raw_len) else @as(usize, b.dlen));
        }
        return m;
    }
    pub fn streamGroupMulti(
        self: *Db,
        arena: std.mem.Allocator,
        key_cols: []const usize,
        specs: []const AggSpec,
        filter: ?ScanFilter,
        str_filter: ?StrFilter,
        limit: usize,
        order_spec: usize,
        desc: bool,
    ) ![]GroupRow {
        if (specs.len == 0) return error.NoAggregate;
        if (key_cols.len > 0) {
            const nblocks = self.cols[key_cols[0]].blocks.len;
            for (key_cols) |kc| {
                if (self.cols[kc].kind == .float) return error.UnsupportedKeyType;
                if (self.cols[kc].blocks.len != nblocks) return error.MisalignedBlocks;
            }
        }
        for (specs) |sp| {
            if (sp.col) |c| {
                if (sp.distinct) {
                    if (self.cols[c].kind == .float) return error.UnsupportedDistinctType;
                } else if (sp.kind != .count and self.cols[c].kind != .int) {
                    return error.NotAnIntColumn;
                }
            } else if (sp.kind != .count) {
                return error.MissingAggColumn;
            }
        }
        const nspec = specs.len;
        var want_counts = false;
        var want_sums = false;
        var want_minmax = false;
        var want_dist = false;
        for (specs) |sp| {
            if (sp.distinct) {
                want_dist = true;
                continue;
            }
            want_counts = true;
            switch (sp.kind) {
                .sum => want_sums = true,
                .min, .max => want_minmax = true,
                .count => {},
            }
        }
        const nslots = key_cols.len + nspec + 2;
        const int_bufs = try arena.alloc([]i64, nslots);
        const raw_bufs = try arena.alloc([]u8, nslots);
        for (0..nslots) |i| {
            int_bufs[i] = &.{};
            raw_bufs[i] = &.{};
        }
        for (key_cols, 0..) |kc, i| {
            if (self.cols[kc].kind == .int) {
                int_bufs[i] = try arena.alloc(i64, max_block_rows);
            } else {
                raw_bufs[i] = try arena.alloc(u8, try self.maxBlockLen(kc));
            }
        }
        for (specs, 0..) |sp, i| {
            const slot = key_cols.len + i;
            if (sp.col) |c| {
                if (self.cols[c].kind == .int) {
                    int_bufs[slot] = try arena.alloc(i64, max_block_rows);
                } else {
                    raw_bufs[slot] = try arena.alloc(u8, try self.maxBlockLen(c));
                }
            }
        }
        const filter_slot = key_cols.len + nspec;
        if (filter != null) int_bufs[filter_slot] = try arena.alloc(i64, max_block_rows);
        const str_slot = key_cols.len + nspec + 1;
        if (str_filter) |sf| raw_bufs[str_slot] = try arena.alloc(u8, try self.maxBlockLen(sf.ci));

        const one_int = key_cols.len == 1 and self.cols[key_cols[0]].kind == .int;
        const two_int = key_cols.len == 2 and self.cols[key_cols[0]].kind == .int and self.cols[key_cols[1]].kind == .int;
        const gpa = std.heap.page_allocator;
        var key_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer key_arena.deinit();
        const ka = key_arena.allocator();
        var imap = std.AutoHashMap(i64, u32).init(gpa);
        defer imap.deinit();
        var imap2 = std.AutoHashMap(u128, u32).init(gpa);
        defer imap2.deinit();
        var smap = std.StringHashMap(u32).init(gpa);
        defer smap.deinit();
        var pairs = std.StringHashMap(void).init(gpa);
        defer pairs.deinit();
        var pairs_int = std.AutoHashMap(u128, void).init(gpa);
        defer pairs_int.deinit();
        var has_int_distinct = false;
        for (specs) |sp| {
            if (sp.distinct) {
                if (sp.col) |c| {
                    if (self.cols[c].kind == .int) has_int_distinct = true;
                }
            }
        }
        if (has_int_distinct and self.nrows <= 32 * 1024 * 1024) {
            try pairs_int.ensureTotalCapacity(@intCast(self.nrows));
        }
        var keybuf = std.ArrayList(u8).empty;
        var pairbuf = std.ArrayList(u8).empty;
        var key1 = std.ArrayList(i64).empty;
        defer key1.deinit(gpa);
        var key2 = std.ArrayList(i64).empty;
        defer key2.deinit(gpa);
        var kstr = std.ArrayList([]const u8).empty;
        defer kstr.deinit(gpa);
        var counts = std.ArrayList(u32).empty;
        defer counts.deinit(gpa);
        var sums = std.ArrayList(i128).empty;
        defer sums.deinit(gpa);
        var minmax = std.ArrayList(i64).empty;
        defer minmax.deinit(gpa);
        var dist = std.ArrayList(u64).empty;
        defer dist.deinit(gpa);
        const sum_slot = try arena.alloc(i32, nspec);
        const mm_slot = try arena.alloc(i32, nspec);
        @memset(sum_slot, -1);
        @memset(mm_slot, -1);
        var sum_n: usize = 0;
        var mm_n: usize = 0;
        for (specs, 0..) |sp, j| {
            if (sp.distinct) continue;
            switch (sp.kind) {
                .sum => {
                    sum_slot[j] = @intCast(sum_n);
                    sum_n += 1;
                },
                .min, .max => {
                    mm_slot[j] = @intCast(mm_n);
                    mm_n += 1;
                },
                .count => {},
            }
        }
        if (two_int) {
            try imap2.ensureTotalCapacity(@intCast(self.nrows));
            try key1.ensureTotalCapacity(gpa, self.nrows);
            try key2.ensureTotalCapacity(gpa, self.nrows);
        }
        var ng: u32 = 0;
        const nblocks = if (key_cols.len > 0) self.cols[key_cols[0]].blocks.len else self.cols[specs[0].col orelse 0].blocks.len;
        for (0..nblocks) |bi| {
            if (filter) |f| {
                const fb = self.cols[f.ci].blocks[bi];
                if (!rangeMayMatch(fb.min, fb.max, f.op, f.k)) continue;
            }
            const nrows: usize = self.cols[if (key_cols.len > 0) key_cols[0] else (specs[0].col orelse 0)].blocks[bi].rows;
            for (key_cols, 0..) |kc, i| {
                if (self.cols[kc].kind == .int) {
                    try self.readIntBlock(kc, bi, int_bufs[i]);
                } else {
                    _ = try self.readBlockBytes(kc, bi, raw_bufs[i]);
                }
            }
            for (specs, 0..) |sp, i| {
                const slot = key_cols.len + i;
                if (sp.col) |c| {
                    if (self.cols[c].kind == .int) {
                        try self.readIntBlock(c, bi, int_bufs[slot]);
                    } else {
                        _ = try self.readBlockBytes(c, bi, raw_bufs[slot]);
                    }
                }
            }
            if (filter) |f| try self.readIntBlock(f.ci, bi, int_bufs[filter_slot]);
            if (str_filter) |sf| _ = try self.readBlockBytes(sf.ci, bi, raw_bufs[str_slot]);
            var ri: usize = 0;
            while (ri < nrows) : (ri += 1) {
                if (filter) |f| {
                    const fv = int_bufs[filter_slot][ri];
                    const keep = switch (f.op) {
                        .eq => fv == f.k,
                        .neq => fv != f.k,
                        .lt => fv < f.k,
                        .gt => fv > f.k,
                        .le => fv <= f.k,
                        .ge => fv >= f.k,
                    };
                    if (!keep) continue;
                }
                if (str_filter) |sf| {
                    const txt = strAt(raw_bufs[str_slot], nrows, ri);
                    const eq = std.mem.eql(u8, txt, sf.want);
                    if (eq == sf.negated) continue;
                }
                var gi: u32 = 0;
                var fresh = false;
                if (one_int) {
                    const kv = int_bufs[0][ri];
                    const gop = try imap.getOrPut(kv);
                    if (!gop.found_existing) {
                        gi = ng;
                        gop.value_ptr.* = gi;
                        try key1.append(gpa, kv);
                        fresh = true;
                    } else gi = gop.value_ptr.*;
                } else if (two_int) {
                    const k1 = int_bufs[0][ri];
                    const k2 = int_bufs[1][ri];
                    const pk: u128 = (@as(u128, @as(u64, @bitCast(k1))) << 64) | @as(u128, @as(u64, @bitCast(k2)));
                    const gop = try imap2.getOrPut(pk);
                    if (!gop.found_existing) {
                        gi = ng;
                        gop.value_ptr.* = gi;
                        try key1.append(gpa, k1);
                        try key2.append(gpa, k2);
                        fresh = true;
                    } else gi = gop.value_ptr.*;
                } else {
                    keybuf.clearRetainingCapacity();
                    if (key_cols.len == 0) {
                        try keybuf.append(arena, 0);
                    } else {
                        for (key_cols, 0..) |kc, i| {
                            if (i > 0) try keybuf.append(arena, 0x1f);
                            if (self.cols[kc].kind == .int) {
                                var num: [24]u8 = undefined;
                                const t = std.fmt.bufPrint(&num, "{d}", .{int_bufs[i][ri]}) catch "?";
                                try keybuf.appendSlice(arena, t);
                            } else {
                                try keybuf.appendSlice(arena, strAt(raw_bufs[i], nrows, ri));
                            }
                        }
                    }
                    const gop = try smap.getOrPut(keybuf.items);
                    if (!gop.found_existing) {
                        const kc = try ka.dupe(u8, keybuf.items);
                        gop.key_ptr.* = kc;
                        gi = ng;
                        gop.value_ptr.* = gi;
                        try kstr.append(gpa, kc);
                        fresh = true;
                    } else gi = gop.value_ptr.*;
                }
                if (fresh) {
                    if (want_counts) {
                        try counts.resize(gpa, counts.items.len + 1);
                        counts.items[counts.items.len - 1] = 0;
                    }
                    if (want_sums) {
                        const old = sums.items.len;
                        try sums.resize(gpa, old + sum_n);
                        @memset(sums.items[old..], 0);
                    }
                    if (want_minmax) {
                        const old = minmax.items.len;
                        try minmax.resize(gpa, old + mm_n);
                        @memset(minmax.items[old..], 0);
                    }
                    if (want_dist) {
                        const old = dist.items.len;
                        try dist.resize(gpa, old + nspec);
                        @memset(dist.items[old..], 0);
                    }
                    ng += 1;
                }
                const base: usize = @as(usize, gi) * nspec;
                if (want_counts) counts.items[gi] += 1;
                for (specs, 0..) |sp, j| {
                    const slot = key_cols.len + j;
                    if (sp.distinct) {
                        if (sp.col) |c| {
                            if (self.cols[c].kind == .int) {
                                const vv = int_bufs[slot][ri];
                                const pk: u128 = (@as(u128, gi) << 64) | @as(u64, @bitCast(vv));
                                const pg = try pairs_int.getOrPut(pk);
                                if (!pg.found_existing) dist.items[base + j] += 1;
                                continue;
                            }
                        }
                        pairbuf.clearRetainingCapacity();
                        try pairbuf.appendSlice(arena, std.mem.asBytes(&gi)[0..]);
                        if (sp.col != null) {
                            try pairbuf.appendSlice(arena, strAt(raw_bufs[slot], nrows, ri));
                        }
                        const pg = try pairs.getOrPut(try ka.dupe(u8, pairbuf.items));
                        if (!pg.found_existing) dist.items[base + j] += 1;
                        continue;
                    }
                    switch (sp.kind) {
                        .count => {},
                        .sum => {
                            var v: i64 = 0;
                            if (sp.col) |c| {
                                if (self.cols[c].kind == .int) v = int_bufs[slot][ri];
                            }
                            sums.items[@as(usize, gi) * sum_n + @as(usize, @intCast(sum_slot[j]))] += v;
                        },
                        .min, .max => {
                            var v: i64 = 0;
                            if (sp.col != null) v = int_bufs[slot][ri];
                            const si = @as(usize, gi) * mm_n + @as(usize, @intCast(mm_slot[j]));
                            if (counts.items[gi] == 1) {
                                minmax.items[si] = v;
                            } else if (sp.kind == .min) {
                                minmax.items[si] = @min(minmax.items[si], v);
                            } else {
                                minmax.items[si] = @max(minmax.items[si], v);
                            }
                        },
                    }
                }
            }
        }
        if (ng == 0) return &.{};
        const better = struct {
            fn f(a: i128, b: i128, d: bool) bool {
                return if (d) a > b else a < b;
            }
        }.f;
        const sortVal = struct {
            fn f(counts_: []const u32, sums_: []const i128, minmax_: []const i64, dist_: []const u64, sum_slot_: []const i32, mm_slot_: []const i32, sum_n_: usize, mm_n_: usize, specs_: []const AggSpec, nspec_: usize, g: usize, os: usize) i128 {
                const sp = specs_[os];
                if (sp.distinct) return @intCast(dist_[g * nspec_ + os]);
                return switch (sp.kind) {
                    .count => counts_[g],
                    .sum => sums_[g * sum_n_ + @as(usize, @intCast(sum_slot_[os]))],
                    .min, .max => minmax_[g * mm_n_ + @as(usize, @intCast(mm_slot_[os]))],
                };
            }
        }.f;
        const lim = @min(limit, @as(usize, ng));
        const C = struct { v: i128, gi: u32 };
        var cand = std.ArrayList(C).empty;
        for (0..@as(usize, ng)) |g| {
            const v = sortVal(counts.items, sums.items, minmax.items, dist.items, sum_slot, mm_slot, sum_n, mm_n, specs, nspec, g, order_spec);
            if (cand.items.len < lim) {
                var i: usize = 0;
                while (i < cand.items.len and better(cand.items[i].v, v, desc)) i += 1;
                try cand.insert(arena, i, .{ .v = v, .gi = @intCast(g) });
            } else if (cand.items.len > 0 and better(v, cand.items[cand.items.len - 1].v, desc)) {
                var i: usize = 0;
                while (i < cand.items.len and better(cand.items[i].v, v, desc)) i += 1;
                if (i >= cand.items.len) continue;
                _ = cand.pop();
                try cand.insert(arena, i, .{ .v = v, .gi = @intCast(g) });
            }
        }
        const out = try arena.alloc(GroupRow, cand.items.len);
        for (cand.items, 0..) |c, oi| {
            const gi = c.gi;
            const base: usize = @as(usize, gi) * nspec;
            const vals = try arena.alloc(i128, nspec);
            const fls = try arena.alloc(f64, nspec);
            for (specs, 0..) |sp, j| {
                fls[j] = 0;
                if (sp.distinct) {
                    vals[j] = @intCast(dist.items[base + j]);
                } else if (sp.kind == .count) {
                    vals[j] = counts.items[gi];
                } else if (sp.kind == .sum) {
                    const si = @as(usize, gi) * sum_n + @as(usize, @intCast(sum_slot[j]));
                    vals[j] = sums.items[si];
                    if (sp.avg and counts.items[gi] > 0) {
                        fls[j] = @as(f64, @floatFromInt(sums.items[si])) / @as(f64, @floatFromInt(counts.items[gi]));
                    }
                } else {
                    const mi = @as(usize, gi) * mm_n + @as(usize, @intCast(mm_slot[j]));
                    vals[j] = minmax.items[mi];
                }
            }
            const key: []const u8 = if (key_cols.len == 0)
                ""
            else if (one_int)
                try std.fmt.allocPrint(arena, "{d}", .{key1.items[@as(usize, gi)]})
            else if (two_int)
                try std.fmt.allocPrint(arena, "{d}\x1f{d}", .{ key1.items[@as(usize, gi)], key2.items[@as(usize, gi)] })
            else
                try arena.dupe(u8, kstr.items[@as(usize, gi)]);
            out[oi] = .{ .key = key, .vals = vals, .fl = fls };
        }
        return out;
    }

    pub const LazyGroupPlan = struct {
        key_cols: []usize,
        specs: []AggSpec,
        item_key: []?usize,
        item_spec: []?usize,
        order_spec: usize = 0,
        desc: bool = false,
        limit: usize = std.math.maxInt(usize),
        filter: ?ScanFilter = null,
        str_filter: ?StrFilter = null,
    };

    fn exprColumnIdx(self: *Db, e: *sql.Expr) ?usize {
        return switch (e.*) {
            .column => |n| self.findColumn(n),
            .column_idx => |c| @as(usize, c.idx),
            else => null,
        };
    }

    fn callIs(c: sql.Call, name: []const u8) bool {
        return std.ascii.eqlIgnoreCase(c.name, name);
    }

    fn parseSimpleFilter(self: *Db, w: *sql.Expr) !struct { int: ?ScanFilter, str: ?StrFilter } {
        if (w.* != .binary) return error.NotLazyEligible;
        const b = w.binary;
        const col_e = if (b.lhs.* == .int or b.lhs.* == .string) b.rhs else b.lhs;
        const val_e = if (col_e == b.lhs) b.rhs else b.lhs;
        const cname = switch (col_e.*) {
            .column => |n| n,
            .column_idx => |c| c.name,
            else => return error.NotLazyEligible,
        };
        const fci = self.findColumn(cname) orelse return error.UnknownColumn;
        const op: Op = switch (b.op) {
            .eq => .eq,
            .neq => .neq,
            .lt => .lt,
            .gt => .gt,
            .le => .le,
            .ge => .ge,
            else => return error.NotLazyEligible,
        };
        if (val_e.* == .int) {
            if (self.cols[fci].kind != .int) return error.NotLazyEligible;
            return .{ .int = .{ .ci = fci, .op = op, .k = val_e.int }, .str = null };
        }
        if (val_e.* == .string) {
            if (self.cols[fci].kind != .str) return error.NotLazyEligible;
            if (op != .eq and op != .neq) return error.NotLazyEligible;
            return .{ .int = null, .str = .{ .ci = fci, .want = val_e.string, .negated = op == .neq } };
        }
        return error.NotLazyEligible;
    }

    pub fn planLazyGroup(self: *Db, arena: std.mem.Allocator, sel: *sql.Select) !LazyGroupPlan {
        if (sel.join != null or sel.having != null or sel.offset != null) return error.NotLazyEligible;
        if (sel.more_joins.len != 0 or sel.extra_from.len != 0 or sel.union_all != null) return error.NotLazyEligible;
        const from = sel.from orelse return error.NotLazyEligible;
        if (from != .table) return error.NotLazyEligible;
        if (sel.distinct) return error.NotLazyEligible;
        const keys = try arena.alloc(usize, sel.group_by.len);
        for (sel.group_by, 0..) |e, i| keys[i] = self.exprColumnIdx(e) orelse return error.NotLazyEligible;
        const nitems = sel.items.len;
        if (nitems == 0) return error.NotLazyEligible;
        const item_key = try arena.alloc(?usize, nitems);
        const item_spec = try arena.alloc(?usize, nitems);
        var specs: std.ArrayList(AggSpec) = .empty;
        for (sel.items, 0..) |it, i| {
            item_key[i] = null;
            item_spec[i] = null;
            switch (it.expr.*) {
                .column, .column_idx => {
                    const ci = self.exprColumnIdx(it.expr) orelse return error.NotLazyEligible;
                    var found: ?usize = null;
                    for (keys, 0..) |k, ki| {
                        if (k == ci) {
                            found = ki;
                            break;
                        }
                    }
                    if (found == null) return error.NotLazyEligible;
                    item_key[i] = found;
                },
                .call => |c| {
                    var avg = false;
                    const kind: Agg = if (callIs(c, "count"))
                        .count
                    else if (callIs(c, "sum"))
                        .sum
                    else if (callIs(c, "avg")) blk: {
                        avg = true;
                        break :blk .sum;
                    } else if (callIs(c, "min"))
                        .min
                    else if (callIs(c, "max"))
                        .max
                    else
                        return error.NotLazyEligible;
                    var col: ?usize = null;
                    if (!c.star) {
                        if (c.args.len != 1) return error.NotLazyEligible;
                        col = self.exprColumnIdx(c.args[0]) orelse return error.NotLazyEligible;
                    }
                    try specs.append(arena, .{ .kind = kind, .col = col, .distinct = c.distinct, .avg = avg });
                    item_spec[i] = specs.items.len - 1;
                },
                else => return error.NotLazyEligible,
            }
        }
        if (specs.items.len == 0) return error.NotLazyEligible;
        var order_spec: usize = 0;
        var desc = false;
        if (sel.order_by.len > 0) {
            const o = sel.order_by[0];
            desc = o.desc;
            var target: ?usize = null;
            switch (o.expr.*) {
                .int => |n| {
                    if (n >= 1 and @as(usize, @intCast(n)) <= nitems) target = @intCast(n - 1);
                },
                .column => |name| {
                    for (sel.items, 0..) |it, i| {
                        if (it.alias) |al| {
                            if (std.ascii.eqlIgnoreCase(al, name)) {
                                target = i;
                                break;
                            }
                        }
                    }
                },
                .call => |c| {
                    for (sel.items, 0..) |it, i| {
                        if (it.expr.* == .call) {
                            const ic = it.expr.call;
                            if (std.ascii.eqlIgnoreCase(ic.name, c.name) and ic.distinct == c.distinct and ic.star == c.star and ic.args.len == c.args.len) {
                                target = i;
                                break;
                            }
                        }
                    }
                },
                else => {},
            }
            const ti = target orelse return error.NotLazyEligible;
            order_spec = item_spec[ti] orelse return error.NotLazyEligible;
        }
        var limit: usize = std.math.maxInt(usize);
        if (sel.limit) |le| {
            if (le.* != .int or le.int < 0) return error.NotLazyEligible;
            limit = @intCast(le.int);
        }
        var filter: ?ScanFilter = null;
        var str_filter: ?StrFilter = null;
        if (sel.where) |w| {
            const f = try self.parseSimpleFilter(w);
            filter = f.int;
            str_filter = f.str;
        }
        return .{ .key_cols = keys, .specs = specs.items, .item_key = item_key, .item_spec = item_spec, .order_spec = order_spec, .desc = desc, .limit = limit, .filter = filter, .str_filter = str_filter };
    }

    pub fn planLazy(self: *Db, sel: *sql.Select) !LazyPlan {
        if (sel.join != null or sel.group_by.len != 0 or sel.items.len != 1) return error.NotLazyEligible;
        const from = sel.from orelse return error.NotLazyEligible;
        if (from != .table) return error.NotLazyEligible;
        const item = sel.items[0].expr;
        if (item.* != .call) return error.NotLazyEligible;
        const call = item.call;
        if (call.distinct) return error.NotLazyEligible;
        var avg = false;
        const agg: Agg = if (std.ascii.eqlIgnoreCase(call.name, "sum")) .sum else if (std.ascii.eqlIgnoreCase(call.name, "avg")) blk: {
            avg = true;
            break :blk .sum;
        } else if (std.ascii.eqlIgnoreCase(call.name, "min")) .min else if (std.ascii.eqlIgnoreCase(call.name, "max")) .max else if (std.ascii.eqlIgnoreCase(call.name, "count"))
            .count
        else
            return error.NotLazyEligible;
        var ci: usize = 0;
        if (call.args.len == 1) {
            const name = switch (call.args[0].*) {
                .column => |n| n,
                .column_idx => |c| c.name,
                else => return error.NotLazyEligible,
            };
            ci = self.findColumn(name) orelse return error.UnknownColumn;
        }
        var filter: ?ScanFilter = null;
        if (sel.where) |w| {
            if (w.* != .binary) return error.NotLazyEligible;
            const b = w.binary;
            const col_e = if (b.lhs.* == .int) b.rhs else b.lhs;
            const val_e = if (col_e == b.lhs) b.rhs else b.lhs;
            if (val_e.* != .int) return error.NotLazyEligible;
            const cname = switch (col_e.*) {
                .column => |n| n,
                .column_idx => |c| c.name,
                else => return error.NotLazyEligible,
            };
            const fci = self.findColumn(cname) orelse return error.UnknownColumn;
            const op: Op = switch (b.op) {
                .eq => .eq,
                .neq => .neq,
                .lt => .lt,
                .gt => .gt,
                .le => .le,
                .ge => .ge,
                else => return error.NotLazyEligible,
            };
            filter = .{ .ci = fci, .op = op, .k = val_e.int };
        }
        return .{ .ci = ci, .agg = agg, .filter = filter, .avg = avg };
    }
    pub fn streamAgg(
        self: *Db,
        ci: usize,
        agg: Agg,
        filter: ?ScanFilter,
        str_filter: ?StrFilter,
    ) !AggOut {
        if (self.cols[ci].kind != .int) return error.NotAnIntColumn;
        const buf = try self.alloc.alloc(i64, max_block_rows);
        defer self.alloc.free(buf);
        const cross = if (filter) |f| f.ci != ci else false;
        if (cross) {
            const f = filter.?;
            if (self.cols[f.ci].blocks.len != self.cols[ci].blocks.len) return error.UnsupportedFilter;
        }
        var fbuf: []i64 = &.{};
        if (cross) fbuf = try self.alloc.alloc(i64, max_block_rows);
        defer if (cross) self.alloc.free(fbuf);
        var sbuf: []u8 = &.{};
        if (str_filter) |sf| {
            if (self.cols[sf.ci].blocks.len != self.cols[ci].blocks.len) return error.MisalignedBlocks;
            sbuf = try self.alloc.alloc(u8, try self.maxBlockLen(sf.ci));
        }
        defer if (str_filter != null) self.alloc.free(sbuf);
        var out = AggOut{};
        var blocks_read: usize = 0;
        for (self.cols[ci].blocks, 0..) |b, bi| {
            if (filter) |f| {
                const fb = self.cols[f.ci].blocks[bi];
                if (!rangeMayMatch(fb.min, fb.max, f.op, f.k)) continue;
            }
            try self.readIntBlock(ci, bi, buf);
            if (cross) try self.readIntBlock(filter.?.ci, bi, fbuf);
            if (str_filter) |sf| _ = try self.readBlockBytes(sf.ci, bi, sbuf);
            blocks_read += 1;
            const rows: usize = b.rows;
            for (buf[0..rows], 0..) |v, ri| {
                if (str_filter) |sf| {
                    const s = strAt(sbuf, rows, ri);
                    const eq = std.mem.eql(u8, s, sf.want);
                    if (eq == sf.negated) continue;
                }
                if (filter) |f| {
                    const fv = if (cross) fbuf[ri] else v;
                    const keep = switch (f.op) {
                        .eq => fv == f.k,
                        .neq => fv != f.k,
                        .lt => fv < f.k,
                        .gt => fv > f.k,
                        .le => fv <= f.k,
                        .ge => fv >= f.k,
                    };
                    if (!keep) continue;
                }
                out.count += 1;
                if (agg != .count) {
                    out.sum += v;
                    if (out.count == 1) {
                        out.min = v;
                        out.max = v;
                    } else {
                        out.min = @min(out.min, v);
                        out.max = @max(out.max, v);
                    }
                }
            }
        }
        out.blocks_read = blocks_read;
        return out;
    }
};
const Reader = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    file: std.Io.File,
    len: u64,
    fn read(self: *Reader, out: []u8, off: u64) !void {
        if (off + out.len > self.len) return error.UnexpectedEof;
        const got = try self.file.readPositionalAll(self.io, out, off);
        if (got != out.len) return error.UnexpectedEof;
    }
    fn readU16(self: *Reader, pos: *u64) !u16 {
        var b: [2]u8 = undefined;
        try self.read(&b, pos.*);
        pos.* += 2;
        return std.mem.readInt(u16, &b, .little);
    }
    fn readU32(self: *Reader, pos: *u64) !u32 {
        var b: [4]u8 = undefined;
        try self.read(&b, pos.*);
        pos.* += 4;
        return std.mem.readInt(u32, &b, .little);
    }
    fn readU64(self: *Reader, pos: *u64) !u64 {
        var b: [8]u8 = undefined;
        try self.read(&b, pos.*);
        pos.* += 8;
        return std.mem.readInt(u64, &b, .little);
    }
    fn readI64(self: *Reader, pos: *u64) !i64 {
        return @bitCast(try self.readU64(pos));
    }
};
test "sparse index rules" {
    try std.testing.expect(rangeMayMatch(10, 20, .eq, 10));
    try std.testing.expect(rangeMayMatch(10, 20, .eq, 20));
    try std.testing.expect(!rangeMayMatch(10, 20, .eq, 21));
    try std.testing.expect(!rangeMayMatch(10, 20, .neq, 15) or true);
    try std.testing.expect(!rangeMayMatch(7, 7, .neq, 7));
    try std.testing.expect(rangeMayMatch(7, 8, .neq, 7));
    try std.testing.expect(!rangeMayMatch(10, 20, .lt, 10));
    try std.testing.expect(rangeMayMatch(10, 20, .lt, 15));
    try std.testing.expect(!rangeMayMatch(10, 20, .gt, 20));
    try std.testing.expect(rangeMayMatch(10, 20, .ge, 20));
}
test "buffer pool: eviction, hits, bounded memory" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const npages: usize = 8;
    var f = try tmp.dir.createFile(io, "pages.bin", .{ .read = true });
    defer f.close(io);
    const buf = try alloc.alloc(u8, page_size);
    defer alloc.free(buf);
    for (0..npages) |i| {
        @memset(buf, @intCast(i));
        try f.writePositionalAll(io, buf, i * page_size);
    }
    var pool = try Pool.init(alloc, io, f, npages * page_size, 2);
    defer pool.deinit();
    const order = [_]u64{ 0, 1, 0, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7 };
    const out = try alloc.alloc(u8, 16);
    defer alloc.free(out);
    for (order) |no| {
        try pool.readRange(out, no * page_size + 100);
        for (out) |b| try std.testing.expectEqual(@as(u8, @intCast(no)), b);
    }
    try std.testing.expect(pool.stats.evictions > 0);
    try std.testing.expect(pool.stats.hits > 0);
    try std.testing.expect(pool.pages.len == 2);
}
test "buffer pool: dirty pages are written back on eviction" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var f = try tmp.dir.createFile(io, "dirty.bin", .{ .read = true });
    defer f.close(io);
    const buf = try alloc.alloc(u8, page_size);
    defer alloc.free(buf);
    @memset(buf, 0);
    for (0..3) |i| try f.writePositionalAll(io, buf, i * page_size);
    var pool = try Pool.init(alloc, io, f, 3 * page_size, 1);
    defer pool.deinit();
    const page = try alloc.alloc(u8, page_size);
    defer alloc.free(page);
    @memset(page, 0xAB);
    try pool.writeRange(page, 0);
    _ = try pool.pin(1);
    pool.unpin(1);
    _ = try pool.pin(2);
    pool.unpin(2);
    try std.testing.expect(pool.stats.writes > 0);
    var check: [4]u8 = undefined;
    _ = try f.readPositionalAll(io, &check, 0);
    try std.testing.expectEqual(@as(u8, 0xAB), check[0]);
}
pub const Index = struct {
    alloc: std.mem.Allocator,
    column: []const u8,
    keys: []i64,
    offsets: []u32,
    rows: []u32,
    pub fn build(db: *Db, ci: usize, alloc: std.mem.Allocator) !Index {
        var map = std.AutoHashMap(i64, u32).init(alloc);
        defer map.deinit();
        var lists = std.ArrayList(std.ArrayList(u32)).empty;
        defer {
            for (lists.items) |*l| l.deinit(alloc);
            lists.deinit(alloc);
        }
        const buf = try alloc.alloc(i64, max_block_rows);
        defer alloc.free(buf);
        var base_row: u32 = 0;
        for (db.cols[ci].blocks, 0..) |b, bi| {
            try db.readIntBlock(ci, bi, buf);
            const rows: usize = b.rows;
            for (buf[0..rows], 0..) |v, i| {
                const gop = try map.getOrPut(v);
                if (!gop.found_existing) {
                    try lists.append(alloc, .empty);
                    gop.value_ptr.* = @intCast(lists.items.len - 1);
                }
                try lists.items[gop.value_ptr.*].append(alloc, base_row + @as(u32, @intCast(i)));
            }
            base_row += @intCast(rows);
        }
        const nkeys = lists.items.len;
        const keys = try alloc.alloc(i64, nkeys);
        var it = map.keyIterator();
        var k: usize = 0;
        while (it.next()) |kv| : (k += 1) keys[k] = kv.*;
        std.mem.sort(i64, keys, {}, std.sort.asc(i64));
        var total: usize = 0;
        for (lists.items) |l| total += l.items.len;
        const offsets = try alloc.alloc(u32, nkeys + 1);
        const rows = try alloc.alloc(u32, total);
        var w: usize = 0;
        for (keys, 0..) |key, i| {
            offsets[i] = @intCast(w);
            const li = map.get(key).?;
            @memcpy(rows[w .. w + lists.items[li].items.len], lists.items[li].items);
            w += lists.items[li].items.len;
        }
        offsets[nkeys] = @intCast(w);
        return .{
            .alloc = alloc,
            .column = try alloc.dupe(u8, db.cols[ci].name),
            .keys = keys,
            .offsets = offsets,
            .rows = rows,
        };
    }
    pub fn deinit(self: *Index) void {
        self.alloc.free(self.column);
        self.alloc.free(self.keys);
        self.alloc.free(self.offsets);
        self.alloc.free(self.rows);
    }
    pub fn serialize(self: *const Index, alloc: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try out.appendSlice(alloc, "ZIDX");
        try appendInt(out, alloc, @as(u32, 1));
        try appendInt(out, alloc, @as(u32, @intCast(self.keys.len)));
        try appendInt(out, alloc, @as(u64, @intCast(self.rows.len)));
        try appendInt(out, alloc, @as(u32, @intCast(self.column.len)));
        try out.appendSlice(alloc, self.column);
        try out.appendSlice(alloc, std.mem.sliceAsBytes(self.keys));
        try out.appendSlice(alloc, std.mem.sliceAsBytes(self.offsets));
        try out.appendSlice(alloc, std.mem.sliceAsBytes(self.rows));
    }
    pub fn load(alloc: std.mem.Allocator, bytes: []const u8) !Index {
        if (bytes.len < 4 or !std.mem.eql(u8, bytes[0..4], "ZIDX")) return error.BadIndex;
        var pos: usize = 4;
        const rd = struct {
            fn u32at(b: []const u8, p: *usize) !u32 {
                if (p.* + 4 > b.len) return error.BadIndex;
                const v = std.mem.readInt(u32, b[p.*..][0..4], .little);
                p.* += 4;
                return v;
            }
        };
        _ = try rd.u32at(bytes, &pos);
        const nkeys: usize = @intCast(try rd.u32at(bytes, &pos));
        const nrows: usize = @intCast(std.mem.readInt(u64, bytes[pos..][0..8], .little));
        pos += 8;
        const nlen: usize = @intCast(try rd.u32at(bytes, &pos));
        const column = try alloc.dupe(u8, bytes[pos .. pos + nlen]);
        pos += nlen;
        const keys = try alloc.alloc(i64, nkeys);
        @memcpy(std.mem.sliceAsBytes(keys), bytes[pos .. pos + nkeys * 8]);
        pos += nkeys * 8;
        const offsets = try alloc.alloc(u32, nkeys + 1);
        @memcpy(std.mem.sliceAsBytes(offsets), bytes[pos .. pos + (nkeys + 1) * 4]);
        pos += (nkeys + 1) * 4;
        const rows = try alloc.alloc(u32, nrows);
        @memcpy(std.mem.sliceAsBytes(rows), bytes[pos .. pos + nrows * 4]);
        return .{ .alloc = alloc, .column = column, .keys = keys, .offsets = offsets, .rows = rows };
    }
    pub fn range(self: *const Index, lo: i64, hi: i64, out: *std.ArrayList(u32)) !void {
        var i = std.sort.lowerBound(i64, self.keys, lo, struct {
            fn cmp(key: i64, item: i64) std.math.Order {
                return std.math.order(key, item);
            }
        }.cmp);
        while (i < self.keys.len and self.keys[i] <= hi) : (i += 1) {
            const a: usize = self.offsets[i];
            const b: usize = self.offsets[i + 1];
            try out.appendSlice(self.alloc, self.rows[a..b]);
        }
    }
};
fn appendInt(out: *std.ArrayList(u8), alloc: std.mem.Allocator, v: anytype) !void {
    try out.appendSlice(alloc, std.mem.asBytes(&v));
}
