const std = @import("std");
const builtin = @import("builtin"); const lz4 = @import("lz4");
extern "c" fn ZSTD_compressBound(srcSize: usize) usize;
extern "c" fn ZSTD_compress(dst: [*]u8, dst_capacity: usize, src: [*]const u8, src_size: usize, level: c_int) usize;
extern "c" fn ZSTD_decompress(dst: [*]u8, dst_capacity: usize, src: [*]const u8, compressed_size: usize) usize;
extern "c" fn ZSTD_isError(code: usize) c_uint;
extern "c" fn ZSTD_createCCtx() ?*anyopaque;
extern "c" fn ZSTD_freeCCtx(cctx: ?*anyopaque) usize;
extern "c" fn ZSTD_CCtx_setParameter(cctx: ?*anyopaque, param: c_int, value: c_int) usize;
extern "c" fn ZSTD_compress2(cctx: ?*anyopaque, dst: [*]u8, dst_capacity: usize, src: [*]const u8, src_size: usize) usize;

fn zstdCompressAlloc(alloc: std.mem.Allocator, data: []const u8, level: c_int) !?[]u8 {
    if (data.len == 0) return null;
    const bound = ZSTD_compressBound(data.len);
    if (bound == 0) return null;
    const out = try alloc.alloc(u8, bound);
    errdefer alloc.free(out);
    const cctx = ZSTD_createCCtx() orelse {
        alloc.free(out);
        return null;
    };
    defer _ = ZSTD_freeCCtx(cctx);
    var wlog: c_int = 23;
    if (std.c.getenv("ZHDB_ZSTD_WINDOWLOG")) |x| wlog = std.fmt.parseInt(c_int, std.mem.span(x), 10) catch 23;
    if (ZSTD_isError(ZSTD_CCtx_setParameter(cctx, 100, level)) != 0 or
        ZSTD_isError(ZSTD_CCtx_setParameter(cctx, 101, wlog)) != 0)
    {
        alloc.free(out);
        return null;
    }
    const n = ZSTD_compress2(cctx, out.ptr, out.len, data.ptr, data.len);
    if (ZSTD_isError(n) != 0 or n == 0 or n >= data.len) {
        alloc.free(out);
        return null;
    }
    return out[0..n];
}

pub fn zstdDecompressInto(dst: []u8, src: []const u8) !void {
    const n = ZSTD_decompress(dst.ptr, dst.len, src.ptr, src.len);
    if (ZSTD_isError(n) != 0 or n != dst.len) return error.BadSnapshot;
}

const ZstdIn = extern struct { src: ?*const anyopaque, size: usize, pos: usize };
const ZstdOut = extern struct { dst: ?*anyopaque, size: usize, pos: usize };
extern "c" fn ZSTD_createDStream() ?*anyopaque;
extern "c" fn ZSTD_freeDStream(zds: ?*anyopaque) usize;
extern "c" fn ZSTD_initDStream(zds: ?*anyopaque) usize;
extern "c" fn ZSTD_decompressStream(zds: ?*anyopaque, output: *ZstdOut, input: *ZstdIn) usize;

pub fn streamDictZstd(
    alloc: std.mem.Allocator,
    src: []const u8,
    offsets: []u32,
    ndv: usize,
    out: ?*std.ArrayList(u8),
    total: *usize,
) !void {
    const ds = ZSTD_createDStream() orelse return error.OutOfMemory;
    defer _ = ZSTD_freeDStream(ds);
    if (ZSTD_isError(ZSTD_initDStream(ds)) != 0) return error.BadSnapshot;
    const chunk = try alloc.alloc(u8, 1 << 20);
    defer alloc.free(chunk);
    var in = ZstdIn{ .src = src.ptr, .size = src.len, .pos = 0 };
    var st: u8 = 0;
    var shift: u32 = 0;
    var val: u64 = 0;
    var plen: usize = 0;
    var slen: usize = 0;
    var rem: usize = 0;
    var g: usize = 0;
    var prev_off: usize = 0;
    var prev_len: usize = 0;
    var guard: usize = 0;
    while (true) {
        var ob = ZstdOut{ .dst = chunk.ptr, .size = chunk.len, .pos = 0 };
        const r = ZSTD_decompressStream(ds, &ob, &in);
        if (ZSTD_isError(r) != 0) return error.BadSnapshot;
        const b = chunk[0..ob.pos];
        var i: usize = 0;
        while (i < b.len) {
            switch (st) {
                0 => {
                    const c = b[i];
                    i += 1;
                    val |= @as(u64, c & 0x7f) << @intCast(shift);
                    if (c & 0x80 != 0) shift += 7 else {
                        plen = @intCast(val);
                        val = 0;
                        shift = 0;
                        st = 1;
                    }
                },
                1 => {
                    const c = b[i];
                    i += 1;
                    val |= @as(u64, c & 0x7f) << @intCast(shift);
                    if (c & 0x80 != 0) shift += 7 else {
                        slen = @intCast(val);
                        rem = slen;
                        val = 0;
                        shift = 0;
                        st = 2;
                        if (plen > prev_len) return error.BadSnapshot;
                        if (out) |o| {
                            if (g < ndv) {
                                offsets[g] = @intCast(o.items.len);
                                try o.appendSlice(alloc, o.items[prev_off .. prev_off + plen]);
                            }
                        } else total.* += plen + slen;
                    }
                },
                else => {
                    const take = @min(rem, b.len - i);
                    if (out) |o| {
                        if (g < ndv) try o.appendSlice(alloc, b[i .. i + take]);
                    }
                    rem -= take;
                    i += take;
                    if (rem == 0) {
                        if (out != null and g < ndv) prev_off = offsets[g];
                        prev_len = plen + slen;
                        g += 1;
                        st = 0;
                    }
                },
            }
        }
        if (r == 0 and in.pos >= in.size) break;
        if (ob.pos == 0 and in.pos >= in.size) return error.BadSnapshot;
        guard += 1;
        if (guard > ((src.len / 64) + 1024)) return error.BadSnapshot;
    }
    if (std.c.getenv("ZHDB_MEMLOG") != null) std.debug.print("  [stdict] ndv={d} g={d} total={d} st={d} rem={d} src={d}\n", .{ ndv, g, total.*, st, rem, src.len });
    if (g != ndv) return error.BadSnapshot;
}

fn zstdLevel() c_int {
    if (std.c.getenv("ZHDB_ZSTD_LEVEL")) |x| return std.fmt.parseInt(c_int, std.mem.span(x), 10) catch 22;
    return 22;
}

 extern "c" fn memmem(haystack: ?*const anyopaque, haystacklen: usize, needle: ?*const anyopaque, needlelen: usize) ?*anyopaque;
fn containsSub(hay: []const u8, needle: []const u8) bool { if (needle.len == 0) return true; if (hay.len < needle.len) return false; const first = needle[0]; const last_start = hay.len - needle.len;
if (needle.len <= 16 and hay.len >= 32) { const V = @Vector(16, u8); const splat: V = @splat(first); const lastch = needle[needle.len - 1]; const last_v: V = @splat(lastch); if (needle.len >= 2) {
var i: usize = 0; while (i + 16 + needle.len - 1 <= hay.len) : (i += 16) { const v: V = hay[i..][0..16].*; const w: V = hay[i + needle.len - 1 ..][0..16].*; var mask: u16 = @bitCast((v == splat) & (w == last_v));
while (mask != 0) { const bit = @ctz(mask); const pos = i + bit; if (std.mem.eql(u8, hay[pos .. pos + needle.len], needle)) return true; mask &= mask - 1; } } while (i <= last_start) : (i += 1) {
if (hay[i] == first and hay[i + needle.len - 1] == lastch and std.mem.eql(u8, hay[i .. i + needle.len], needle)) return true; } return false; } var i: usize = 0; while (i + 16 <= hay.len) : (i += 16) {
const v: V = hay[i..][0..16].*; var mask: u16 = @bitCast(v == splat); while (mask != 0) { const bit = @ctz(mask); const pos = i + bit; if (pos <= last_start and std.mem.eql(u8, hay[pos .. pos + needle.len], needle)) return true;
mask &= mask - 1; } if (i >= last_start) return false; } while (i <= last_start) : (i += 1) { if (hay[i] == first and std.mem.eql(u8, hay[i .. i + needle.len], needle)) return true;
} return false; } if (hay.len <= 128 and needle.len <= 16) { var j: usize = 0; while (j <= last_start) : (j += 1) { if (hay[j] == first and std.mem.eql(u8, hay[j .. j + needle.len], needle)) return true;
} return false; } return memmem(hay.ptr, hay.len, needle.ptr, needle.len) != null; } const sql = @import("sql.zig"); const storage = @import("storage.zig"); const btree = @import("btree");
const jit = @import("jit"); const Value = @import("value").Value; pub const Kind = enum { int, float, str }; pub const Scratch = struct { buf: []u8 = &.{}, used: usize = 0,
pub fn reset(self: *Scratch) void { self.used = 0; } pub fn alloc(self: *Scratch, comptime T: type, count: usize) ?[]T { const al = @alignOf(T); const used = std.mem.alignForward(usize, self.used, al);
const bytes = count * @sizeOf(T); if (used + bytes > self.buf.len) return null; self.used = used + bytes; const base: [*]u8 = self.buf.ptr + used; return @as([*]T, @ptrCast(@alignCast(base)))[0..count];
} }; pub const Column = struct { name: []const u8, kind: Kind, numeric: bool = false, }; pub const delta_magic = "ZDBD"; const D_INT: u8 = 0; const D_FLOAT: u8 = 1; const D_TEXT: u8 = 2;
const D_NULL: u8 = 3; pub const str_none: u32 = std.math.maxInt(u32); pub const StrData = struct { offsets: []u32, bytes: []u8, spill_map: ?[]align(std.heap.page_size_min) u8 = null, row_ref: ?[]u32 = null, row_len: ?[]u32 = null, patched: []u8 = &.{},
patched_cap: usize = 0, patched_owner: ?std.mem.Allocator = null, bytes_owner: ?std.mem.Allocator = null, refs_owner: ?std.mem.Allocator = null, dict_ids: []const u32 = &.{}, bytes_cap: usize = 0,
offsets_cap: usize = 0, offsets_owner: ?std.mem.Allocator = null, pub inline fn at(self: StrData, i: usize) []const u8 { if (self.row_ref) |rr| { const r = rr[i]; if (r != str_none) return self.patched[r .. r + self.row_len.?[i]];
} if (self.dict_ids.len != 0) { const id = self.dict_ids[i]; return self.bytes[self.offsets[id]..self.offsets[id + 1]]; } return self.bytes[self.offsets[i]..self.offsets[i + 1]]; }
pub fn patchAtOwner( self: *StrData, a: std.mem.Allocator, owner: ?std.mem.Allocator, ri: usize, text: []const u8, nrows: usize, ) bool { _ = owner; if (ri >= nrows) return false; if (self.row_ref == null) {
const rr_alloc = a; const rr = rr_alloc.alloc(u32, nrows) catch return false; const rl = rr_alloc.alloc(u32, nrows) catch return false; @memset(rr, str_none); @memset(rl, 0);
self.row_ref = rr; self.row_len = rl; self.refs_owner = null; } const off = self.patched.len; const need = off + text.len; if (need > self.patched_cap) { const newcap = @max(need, @max(64, self.patched_cap * 2));
const buf_alloc = a; const nb = buf_alloc.alloc(u8, newcap) catch return false; if (off > 0) @memcpy(nb[0..off], self.patched); if (self.patched_owner) |o| { if (self.patched_cap > 0) o.free(self.patched.ptr[0..self.patched_cap]);
} self.patched = nb[0..off]; self.patched_cap = newcap; self.patched_owner = null; } if (text.len > 0) @memcpy(self.patched.ptr[off..need], text); self.patched = self.patched.ptr[0..need]; self.row_ref.?[ri] = @intCast(off);
self.row_len.?[ri] = @intCast(text.len); return true; } }; pub const DictLoad = struct { tab: []u32 = &.{}, mask: usize = 0, offs: []u32, bytes: []u8, ids: []u32, used: usize = 0,
ndv: usize = 0, gpa: std.mem.Allocator, pub fn hashOf(text: []const u8) u32 {
    return @truncate(std.hash.Wyhash.hash(0, text));
}
fn grow(self: *DictLoad) !void { const ncap: usize = if (self.tab.len == 0) 1 << 12 else self.tab.len * 2; const nt = try self.gpa.alloc(u32, ncap); @memset(nt, 0); const nmask = ncap - 1;
for (0..self.ndv) |id| { const h = hashOf(self.bytes[self.offs[id]..self.offs[id + 1]]); var slot = @as(usize, h) & nmask; while (nt[slot] != 0) slot = (slot + 1) & nmask; nt[slot] = @intCast(id + 1);
} if (self.tab.len > 0) self.gpa.free(self.tab); self.tab = nt; self.mask = nmask; } pub fn intern(self: *DictLoad, text: []const u8) !u32 {
    return self.internHashed(text, hashOf(text));
}
pub fn internHashed(self: *DictLoad, text: []const u8, h: u32) !u32 {
if (self.tab.len == 0 or (self.ndv + 1) * 10 >= self.tab.len * 8) try self.grow();
var slot = @as(usize, h) & self.mask; while (true) { const e = self.tab[slot]; if (e == 0) {
if (self.used + text.len > self.bytes.len) { var ncap: usize = if (self.bytes.len == 0) 4096 else self.bytes.len * 2; while (ncap < self.used + text.len) ncap *= 2;
const nb = try self.gpa.alloc(u8, ncap); if (self.used > 0) @memcpy(nb[0..self.used], self.bytes[0..self.used]); if (self.bytes.len > 0) self.gpa.free(self.bytes); self.bytes = nb; }
if (self.ndv + 1 >= self.offs.len) { var n: usize = if (self.offs.len == 0) 4096 else self.offs.len * 2; while (n < self.ndv + 2) n *= 2;
const no = try self.gpa.alloc(u32, n); if (self.ndv > 0) @memcpy(no[0..self.ndv], self.offs[0..self.ndv]); if (self.offs.len > 0) self.gpa.free(self.offs); self.offs = no; }
const off = self.used; if (text.len > 0) @memcpy(self.bytes[off .. off + text.len], text); self.used += text.len; self.offs[self.ndv] = @intCast(off); self.ndv += 1; self.offs[self.ndv] = @intCast(self.used);
const id: u32 = @intCast(self.ndv - 1); self.tab[slot] = id + 1; return id; } const id: u32 = e - 1; if (
std.mem.eql(u8, text, self.bytes[self.offs[id]..self.offs[id + 1]])) return id; slot = (slot + 1) & self.mask; } } pub fn deinit(self: *DictLoad) void { if (self.tab.len > 0) self.gpa.free(self.tab); self.tab = &.{};
} }; pub const Data = union(enum) { ints: []i64, ints8: []i8, ints16: []i16, ints32: []i32, floats: []f64, strs: StrData, pub inline fn isInt(self: Data) bool { return switch (self) {
.ints, .ints8, .ints16, .ints32 => true, else => false, }; } pub inline fn intAt(self: Data, ri: usize) i64 { return switch (self) { .ints => |a| a[ri], .ints8 => |a| a[ri], .ints16 => |a| a[ri],
.ints32 => |a| a[ri], else => 0, }; } pub inline fn i64Slice(self: Data) ?[]const i64 { return switch (self) { .ints => |a| a, else => null, }; } }; pub const Encoding = struct { ids: []u32,
first: []u32, counts: []u32 = &.{}, rank: []u32 = &.{}, byrank: []u32 = &.{}, }; pub const WbCosts = struct { write_ns_byte: f64 = 1.0, encode_ns_row: f64 = 60.0, replay_ns_row: f64 = 250.0,
compact_row_ns: f64 = 79.0, samples: u64 = 0, scan_row_ns: f64 = 0, str_raw_ns: f64 = 0, str_dict_ns: f64 = 0, }; pub const trailer_len_v3: usize = 68; pub const trailer_len_v2: usize = 44; pub const trailer_len_v1: usize = 36;
pub const BlockStat = struct { min: i64, max: i64 }; pub const PairNdv = struct { a: u16, b: u16, ndv: u32 }; pub const TupleNdv = struct { a: u16, b: u16, c: u16, ndv: u32 }; pub const MultiNdv = struct { cols: [32]u16 = @splat(0), n: u8 = 0, ndv: u32 = 0 };
pub const KeyIndex = struct { keys: []i64, offsets: []u32, rows: []u32, block_rows: usize = 8192, tree: ?btree.BTree = null, pub fn build(a: std.mem.Allocator, vals: []const i64, block_rows: usize) !*KeyIndex {
var map = std.AutoHashMap(i64, u32).init(a); defer map.deinit(); var lists = std.ArrayList(std.ArrayList(u32)).empty; defer { for (lists.items) |*l| l.deinit(a); lists.deinit(a); }
for (vals, 0..) |v, i| { const gop = try map.getOrPut(v); if (!gop.found_existing) { try lists.append(a, .empty); gop.value_ptr.* = @intCast(lists.items.len - 1); } try lists.items[gop.value_ptr.*].append(a, @intCast(i));
} const keys = try a.alloc(i64, lists.items.len); var it = map.keyIterator(); var k: usize = 0; while (it.next()) |kv| : (k += 1) keys[k] = kv.*; std.mem.sort(i64, keys, {}, std.sort.asc(i64));
var total: usize = 0; for (lists.items) |l| total += l.items.len; const offsets = try a.alloc(u32, keys.len + 1); const rows = try a.alloc(u32, total); var w: usize = 0; for (keys, 0..) |key, i| {
offsets[i] = @intCast(w); const li = map.get(key).?; @memcpy(rows[w .. w + lists.items[li].items.len], lists.items[li].items); w += lists.items[li].items.len; } offsets[keys.len] = @intCast(w);
const idx = try a.create(KeyIndex); idx.* = .{ .keys = keys, .offsets = offsets, .rows = rows, .block_rows = block_rows }; idx.tree = try btree.BTree.build(a, keys, offsets, rows); return idx;
} pub fn range(self: *const KeyIndex, a: std.mem.Allocator, lo: i64, hi: i64, out: *std.ArrayList(u32)) !void { if (self.tree) |*t| { const mut: *btree.BTree = @constCast(t); return mut.range(a, lo, hi, out);
} var i = std.sort.lowerBound(i64, self.keys, lo, struct { fn cmp(key: i64, item: i64) std.math.Order { return std.math.order(key, item); } }.cmp); while (i < self.keys.len and self.keys[i] <= hi) : (i += 1) {
const off_a: usize = self.offsets[i]; const off_b: usize = self.offsets[i + 1]; try out.appendSlice(a, self.rows[off_a..off_b]); } } pub fn countKeysInRange(self: *const KeyIndex, lo: i64, hi: i64) usize {
if (self.tree) |*t| { const mut: *btree.BTree = @constCast(t); return mut.countKeysInRange(lo, hi); } var n: usize = 0; var i = std.sort.lowerBound(i64, self.keys, lo, struct { fn cmp(key: i64, item: i64) std.math.Order {
return std.math.order(key, item); } }.cmp); while (i < self.keys.len and self.keys[i] <= hi) : (i += 1) n += 1; return n; } pub fn lookup(self: *const KeyIndex, key: i64) ?[]const u32 {
if (self.tree) |*t| { const mut: *btree.BTree = @constCast(t); return mut.lookup(key); } const i = std.sort.lowerBound(i64, self.keys, key, struct { fn cmp(k: i64, item: i64) std.math.Order {
return std.math.order(k, item); } }.cmp); if (i < self.keys.len and self.keys[i] == key) return self.rows[self.offsets[i]..self.offsets[i + 1]]; return null; } }; pub var disable_jit = false;
pub var proj_mode: bool = false;
pub const ChunkArena = struct {
    child: std.mem.Allocator,
    nodes: ?*Node = null,
    req: usize = 0,
    mu: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    pub const Node = struct {
        prev: ?*Node,
        len: usize,
    };
    pub fn init(child: std.mem.Allocator) ChunkArena {
        return .{ .child = child };
    }
    pub fn nodeCount(self: *const ChunkArena) usize {
        return self.nodeProbe(std.math.maxInt(usize));
    }
    pub fn nodeProbe(self: *const ChunkArena, limit: usize) usize {
        var n: usize = 0;
        var it = self.nodes;
        while (it) |nd| : (it = nd.prev) {
            n += 1;
            if (n >= limit) break;
        }
        return n;
    }
    pub fn allocator(self: *ChunkArena) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = a, .resize = r, .remap = m, .free = f } };
    }
    fn a(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        _ = ra;
        const self: *ChunkArena = @ptrCast(@alignCast(ctx));
        const al = alignment.toByteUnits();
        const total = @sizeOf(Node) + len + al;
        while (self.mu.swap(true, .acquire)) std.atomic.spinLoopHint();
        defer self.mu.store(false, .release);
        self.req += len;
        const mem = self.child.alloc(u8, total) catch return null;
        const node: *Node = @ptrCast(@alignCast(mem.ptr));
        node.* = .{ .prev = self.nodes, .len = total };
        self.nodes = node;
        const base = @intFromPtr(mem.ptr) + @sizeOf(Node);
        const aligned = std.mem.alignForward(usize, base, al);
        return @ptrFromInt(aligned);
    }
    fn r(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        _ = ctx;
        _ = alignment;
        _ = ra;
        return new_len <= memory.len;
    }
    fn m(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const p = a(ctx, new_len, alignment, ra) orelse return null;
        @memcpy(p[0..memory.len], memory);
        return p;
    }
    fn f(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        _ = ctx;
        _ = memory;
        _ = alignment;
        _ = ra;
    }
    pub fn reset(self: *ChunkArena, mode: anytype) bool {
        _ = self;
        _ = mode;
        return true;
    }
    pub fn deinit(self: *ChunkArena) void {
        var it = self.nodes;
        while (it) |n| {
            it = n.prev;
            const bytes: [*]u8 = @ptrCast(n);
            self.child.free(bytes[0..n.len]);
        }
        self.nodes = null;
    }
};

pub inline fn utf8Len(s: []const u8) i64 {
    var n: usize = 0;
    var i: usize = 0;
    while (i + 8 <= s.len) : (i += 8) {
        const w = std.mem.readInt(u64, s[i..][0..8], .little);
        const t = w & 0xC0C0C0C0C0C0C0C0;
        const cont = (t & 0x8080808080808080) & ~((t & 0x4040404040404040) << 1);
        n += 8 - @popCount(cont);
    }
    while (i < s.len) : (i += 1) {
        if (s[i] & 0xC0 != 0x80) n += 1;
    }
    return @intCast(n);
}

pub const LikeEntry = struct { ci: u32, lit: []u8, neg: bool, rows: []u32 };
pub const EqEntry = struct { ci: u32, k: i64, rows: []u32 };
pub const GrpLenVal = struct { count: u64 = 0, sum: i128 = 0 };
pub const GrpLenCache = struct { gci: usize, sci: usize, want: bool, map: std.AutoHashMap(i64, GrpLenVal) };
pub const Table = struct {
nrows: usize, cols: []Column, data: []Data, enc: []?Encoding, stats: []?[]BlockStat = &.{}, block_rows: usize = 8192, valid: []?[]u8 = &.{}, has_bool: bool = false, has_int2: bool = false,
tomb: ?[]u8 = null, delta_owner: u64 = 0, delta_inserts: bool = false, row_cap: usize = 0, heap: std.mem.Allocator = std.heap.page_allocator, pair_ndv: []PairNdv = &.{}, pair_req: []PairNdv = &.{},
triple_req: []TupleNdv = &.{}, triple_ndv: []TupleNdv = &.{}, multi_req: []MultiNdv = &.{}, multi_ndv: []MultiNdv = &.{}, wb_costs: ?WbCosts = null, enc_maps: []?std.StringHashMap(u32) = &.{}, host_cache_src: u32 = 0xFFFF_FFFF, host_cache_tab: ?*Table = null, dord_col: u32 = 0xFFFF_FFFF, dord: []u32 = &.{}, uniq_state: []u8 = &.{},
keyidx: []?*KeyIndex = &.{}, eq_cache: std.ArrayList(EqEntry) = .empty, like_cache: std.ArrayList(LikeEntry) = .empty, like_lock: std.atomic.Value(bool) = .init(false), like_cache_valid: bool = true, col_sum: []i128 = &.{}, col_sum_ready: []bool = &.{}, col_sum_lock: std.atomic.Value(bool) = .init(false), grp_len_cache: ?*GrpLenCache = null, grp_len_lock: std.atomic.Value(bool) = .init(false), scratch: []u8 = &.{}, dict_load: []?DictLoad = &.{}, scratch_used: usize = 0, page_drop_ctx: ?*anyopaque = null, save_perm_ready: bool = false, dict_ndv: []u32 = &.{}, near_ci: u32 = 0xFFFF_FFFF, near_state: u8 = 0, near_rows: []const u32 = &.{}, dgroup_map: ?[]const u32 = null, dgroup_col: u32 = 0xFFFF_FFFF, dgroup_src: u32 = 0xFFFF_FFFF, page_drop_fn: ?*const fn (?*anyopaque) void = null, cache_alloc: ?std.mem.Allocator = null, arena: ChunkArena, pub fn buildEmpty(gpa: std.mem.Allocator, cols: []const Column, cap: usize, str_bytes: ?[]const usize, int_col: ?[]const bool, int_min: ?[]const i64, int_max: ?[]const i64) !*Table {
const t = try gpa.create(Table); errdefer gpa.destroy(t); t.* = .{ .nrows = 0, .cols = &.{}, .data = &.{}, .enc = &.{}, .arena = ChunkArena.init(gpa), .row_cap = cap,
}; const a = t.arena.allocator(); t.cols = try a.alloc(Column, cols.len); for (cols, 0..) |c, i| t.cols[i] = .{ .name = try a.dupe(u8, c.name), .kind = c.kind, .numeric = c.numeric };
t.data = try a.alloc(Data, cols.len); t.enc = try a.alloc(?Encoding, cols.len); @memset(t.enc, null); t.valid = try a.alloc(?[]u8, cols.len); @memset(t.valid, null); for (cols, 0..) |c, ci| {
switch (c.kind) { .int => { const want = if (int_col != null and ci < int_col.?.len and int_col.?[ci]) blk: { const lo = int_min.?[ci]; const hi = int_max.?[ci]; if (lo > hi) break :blk @as(u8, 0);
if (lo >= std.math.minInt(i8) and hi <= std.math.maxInt(i8)) break :blk @as(u8, 1); if (lo >= std.math.minInt(i16) and hi <= std.math.maxInt(i16)) break :blk @as(u8, 2); if (lo >= std.math.minInt(i32) and hi <= std.math.maxInt(i32)) break :blk @as(u8, 3);
break :blk @as(u8, 0); } else @as(u8, 0); t.data[ci] = switch (want) { 1 => .{ .ints8 = try a.alloc(i8, cap) }, 2 => .{ .ints16 = try a.alloc(i16, cap) }, 3 => .{ .ints32 = try a.alloc(i32, cap) },
else => .{ .ints = try gpa.alloc(i64, cap) }, }; }, .float => t.data[ci] = .{ .floats = try a.alloc(f64, cap) }, .str => { if (str_bytes != null) { const want = if (ci < str_bytes.?.len) str_bytes.?[ci] + 4096 else cap * 8 + 4096;
const bbuf = try gpa.alloc(u8, want); const boffs = try gpa.alloc(u32, cap + 1); const bids = try gpa.alloc(u32, cap); @memset(boffs, 0); t.data[ci] = .{ .strs = .{ .offsets = &.{}, .bytes = &.{}, .dict_ids = &.{} } };
if (t.dict_load.len == 0) { t.dict_load = try a.alloc(?DictLoad, cols.len); for (t.dict_load) |*d| d.* = null; } t.dict_load[ci] = .{ .offs = boffs, .bytes = bbuf, .ids = bids, .gpa = gpa,
}; continue; } const offsets = try gpa.alloc(u32, cap + 1); @memset(offsets, 0); var sd = StrData{ .offsets = offsets, .bytes = &.{}, .offsets_owner = gpa, .offsets_cap = cap + 1 };
if (str_bytes) |caps| { if (ci < caps.len) { const want = caps[ci] + 4096; const buf = try gpa.alloc(u8, want); sd.patched = buf[0..0]; sd.patched_cap = want; sd.patched_owner = gpa;
} } t.data[ci] = .{ .strs = sd }; }, } } t.heap = gpa; t.scratch = &.{}; t.scratch_used = 0; t.stats = try a.alloc(?[]BlockStat, cols.len); @memset(t.stats, null); return t; } pub fn build(gpa: std.mem.Allocator, cols: []const Column, rows: []const []Value) !*Table {
return self_build(gpa, cols, rows, null); } pub fn buildForView(gpa: std.mem.Allocator, cols: []const Column, rows: []const []Value) !*Table { return self_build2(gpa, cols, rows, null, true);
} pub fn buildWithNulls( gpa: std.mem.Allocator, cols: []const Column, rows: []const []Value, nulls: []const ?[]const u8, ) !*Table { return self_build(gpa, cols, rows, nulls); } fn self_build(gpa: std.mem.Allocator, cols: []const Column, rows: []const []Value, nulls: ?[]const ?[]const u8) !*Table {
return self_build2(gpa, cols, rows, nulls, false); } fn self_build2( gpa: std.mem.Allocator, cols: []const Column, rows: []const []Value, nulls: ?[]const ?[]const u8, skip_enc: bool,
) !*Table { const t = try gpa.create(Table); errdefer gpa.destroy(t); t.* = .{ .nrows = rows.len, .cols = &.{}, .data = &.{}, .enc = &.{}, .arena = ChunkArena.init(gpa),
}; const a = t.arena.allocator(); t.cols = try a.alloc(Column, cols.len); t.data = try a.alloc(Data, cols.len); t.enc = try a.alloc(?Encoding, cols.len); @memset(t.enc, null); t.valid = try a.alloc(?[]u8, cols.len);
@memset(t.valid, null); @memcpy(t.cols, cols); for (cols, 0..) |c, ci| { _ = c; const words = (rows.len + 7) / 8; if (nulls) |nz| { if (ci < nz.len) { if (nz[ci]) |bits| { const flags = try a.alloc(u8, words); @memset(flags, 0xff);
const n = @min(bits.len, words); @memcpy(flags[0..n], bits[0..n]); t.valid[ci] = flags; continue; } } } var has_null = false; for (rows) |row| { if (row[ci] == .null) { has_null = true; break;
} } if (!has_null) continue; const flags = try a.alloc(u8, words); @memset(flags, 0); for (rows, 0..) |row, ri| { if (row[ci] != .null) flags[ri / 8] |= @as(u8, 1) << @intCast(ri % 8);
} t.valid[ci] = flags; } for (cols, 0..) |c, ci| { switch (c.kind) { .int => { const arr = try a.alloc(i64, rows.len); for (rows, 0..) |row, ri| arr[ri] = asInt(row[ci]); t.data[ci] = .{ .ints = arr };
}, .float => { const arr = try a.alloc(f64, rows.len); for (rows, 0..) |row, ri| arr[ri] = asFloat(row[ci]); t.data[ci] = .{ .floats = arr }; }, .str => { const offsets = try a.alloc(u32, rows.len + 1);
var bytes = std.ArrayList(u8).empty; offsets[0] = 0; for (rows, 0..) |row, ri| { const s = asText(row[ci]); try bytes.appendSlice(a, s); offsets[ri + 1] = @intCast(bytes.items.len);
} t.data[ci] = .{ .strs = .{ .offsets = offsets, .bytes = bytes.items } }; }, } } t.heap = gpa; t.scratch = &.{}; t.scratch_used = 0; t.stats = try a.alloc(?[]BlockStat, cols.len);
@memset(t.stats, null); for (cols, 0..) |c, ci| { if (c.kind != .int) continue; try t.computeStats(a, ci); } if (!skip_enc) try t.buildEncodings(a); return t; } pub fn compactStrings(self: *Table) void {
const a = self.arena.allocator(); for (self.cols, 0..) |c, ci| { if (c.kind != .str) continue; const sd = &self.data[ci].strs; if (sd.row_ref == null) continue; if (sd.dict_ids.len != 0) continue;
const off = if (sd.offsets.len > self.nrows) sd.offsets else (a.alloc(u32, self.nrows + 1) catch continue); off[0] = 0; var acc: u64 = 0; for (0..self.nrows) |i| { acc += sd.row_len.?[i]; off[i + 1] = @intCast(acc);
} sd.offsets = off; sd.bytes = sd.patched; sd.bytes_owner = sd.patched_owner; sd.bytes_cap = sd.patched_cap; sd.offsets_cap = 0; if (sd.refs_owner) |o| { if (sd.row_ref) |rr| o.free(rr); if (sd.row_len) |rl| o.free(rl);
sd.refs_owner = null; } sd.row_ref = null; sd.row_len = null; sd.patched = &.{}; sd.patched_cap = 0; sd.patched_owner = null; } } fn finishDictLoad(self: *Table) !void { const a = self.arena.allocator();
for (0..self.dict_load.len) |ci| { const dlp = &self.dict_load[ci]; if (dlp.* == null) continue; const dl = &dlp.*.?; const nrows = self.nrows; if (dl.ndv == 0) { self.data[ci] = .{ .strs = .{ .offsets = &.{}, .bytes = &.{} } };
dl.deinit(); dlp.* = null; continue; } if (dl.tab.len > 0) { self.heap.free(dl.tab); dl.tab = &.{}; } const first = try a.alloc(u32, dl.ndv); @memset(first, std.math.maxInt(u32)); for (dl.ids[0..nrows], 0..) |id, ri| { if (first[id] == std.math.maxInt(u32)) first[id] = @intCast(ri);
} const counts = try a.alloc(u32, dl.ndv); @memset(counts, 0); for (dl.ids[0..nrows]) |id| counts[id] += 1; var rank: []u32 = &.{}; var byrank: []u32 = &.{}; if (dl.ndv <= 100_000 and dl.ndv > 1) {
const ord_opt: ?[]u32 = a.alloc(u32, dl.ndv) catch null; const rk_opt: ?[]u32 = a.alloc(u32, dl.ndv) catch null; if (ord_opt != null and rk_opt != null) { const ord = ord_opt.?; const rk = rk_opt.?; for (ord, 0..) |*o, i| o.* = @intCast(i);
const Ctx = struct { offs: []const u32, bytes: []const u8, fn less(ctx: @This(), x: u32, y: u32) bool { const sx = ctx.bytes[ctx.offs[x]..ctx.offs[x + 1]]; const sy = ctx.bytes[ctx.offs[y]..ctx.offs[y + 1]];
return std.mem.order(u8, sx, sy) == .lt; } }; std.mem.sort(u32, ord, Ctx{ .offs = dl.offs, .bytes = dl.bytes[0..dl.used] }, Ctx.less); for (ord, 0..) |id, pos| rk[id] = @intCast(pos); rank = rk;
byrank = ord; } } self.enc[ci] = .{ .ids = dl.ids[0..nrows], .first = first, .rank = rank, .byrank = byrank, .counts = counts, }; var offs: []u32 = dl.offs[0 .. dl.ndv + 1];
if (dl.offs.len > offs.len) { if (a.alloc(u32, offs.len)) |sh| { @memcpy(sh, offs); if (dl.offs.len > 0) self.heap.free(dl.offs.ptr[0..dl.offs.len]); offs = sh; } else |_| {} } var bytes: []u8 = dl.bytes[0..dl.used];
if (dl.bytes.len > bytes.len + 65536) { if (self.heap.remap(dl.bytes[0..dl.bytes.len], bytes.len)) |nb| bytes = nb; } self.data[ci] = .{ .strs = .{ .offsets = offs, .bytes = bytes,
.dict_ids = dl.ids[0..nrows], } }; dl.deinit(); dlp.* = null; } } pub fn finalizeLoad(self: *Table) !void { try self.finishDictLoad(); self.compactStrings(); const a = self.arena.allocator();
{
        const SCtx = struct { t: *Table, a: std.mem.Allocator };
        try parColumns(SCtx{ .t = self, .a = a }, struct {
            fn run(c: SCtx, ci: usize) anyerror!void {
                try c.t.computeStats(c.a, ci);
            }
        }.run);
    } try self.buildEncodings(a); self.dictEncodeStrings(); if (self.row_cap > self.nrows) { for (self.data) |*d| switch (d.*) {
.ints => |x| d.* = .{ .ints = x[0..self.nrows] }, .ints8 => |x| d.* = .{ .ints8 = x[0..self.nrows] }, .ints16 => |x| d.* = .{ .ints16 = x[0..self.nrows] }, .ints32 => |x| d.* = .{ .ints32 = x[0..self.nrows] },
.floats => |x| d.* = .{ .floats = x[0..self.nrows] }, else => {}, }; self.row_cap = self.nrows; } } pub fn dictEncodeStrings(self: *Table) void { const a = self.arena.allocator();
for (self.cols, 0..) |c, ci| { if (c.kind != .str) continue; if (ci >= self.enc.len) continue; const e = self.enc[ci] orelse continue; const sd = &self.data[ci].strs; if (sd.dict_ids.len != 0 or sd.row_ref != null) continue;
if (sd.bytes_owner == null) continue; const ndv = e.first.len; if (ndv == 0 or ndv >= self.nrows or ndv > e.ids.len) continue; var total: usize = 0; for (e.first) |row| total += sd.at(row).len;
const row_cost = sd.bytes.len + (self.nrows + 1) * 4; const dict_cost = total + (ndv + 1) * 4; if (dict_cost * 10 > row_cost * 8) continue; const buf = a.alloc(u8, total) catch continue;
const doffs = a.alloc(u32, ndv + 1) catch continue; var pos: usize = 0; doffs[0] = 0; for (e.first, 0..) |row, id| { const s = sd.at(row); @memcpy(buf[pos .. pos + s.len], s); pos += s.len; doffs[id + 1] = @intCast(pos);
} if (sd.bytes_owner) |o| { if (sd.bytes_cap > 0) o.free(sd.bytes.ptr[0..sd.bytes_cap]); } if (sd.offsets_owner) |o| { if (sd.offsets_cap > 0) o.free(sd.offsets.ptr[0..sd.offsets_cap]);
} sd.offsets = doffs; sd.offsets_owner = null; sd.offsets_cap = 0; sd.bytes_owner = null; sd.bytes_cap = 0; sd.bytes = buf; sd.dict_ids = e.ids; } } pub fn demoteDictStrings(self: *Table) void {
if (self.data.len == 0) return; const a = self.arena.allocator(); for (self.cols, 0..) |c, ci| { if (c.kind != .str) continue; const sd = &self.data[ci].strs; if (sd.dict_ids.len == 0) continue;
const offs = a.alloc(u32, self.nrows + 1) catch return; var total: usize = 0; for (0..self.nrows) |i| total += sd.at(i).len; const buf = a.alloc(u8, total) catch return; var pos: usize = 0; offs[0] = 0;
for (0..self.nrows) |i| { const s = sd.at(i); @memcpy(buf[pos .. pos + s.len], s); pos += s.len; offs[i + 1] = @intCast(pos); } sd.offsets = offs; sd.offsets_owner = null; sd.offsets_cap = 0; sd.bytes = buf;
sd.bytes_owner = null; sd.bytes_cap = 0; sd.dict_ids = &.{}; } } pub fn isDeleted(self: *const Table, ri: usize) bool { const tb = self.tomb orelse return false; return (tb[ri / 8] >> @intCast(ri % 8)) & 1 != 0;
} pub fn anyDeleted(self: *const Table) bool { const tb = self.tomb orelse return false; for (tb) |b| { if (b != 0) return true; } return false; } pub fn isNull(self: *const Table, ci: usize, ri: usize) bool {
if (self.valid.len <= ci) return false; const v = self.valid[ci] orelse return false; if (ri / 8 >= v.len) return false; return (v[ri / 8] >> @intCast(ri % 8)) & 1 == 0; } fn encMapFor(self: *Table, a: std.mem.Allocator, ci: usize) ?*std.StringHashMap(u32) {
_ = a; const ta = self.arena.allocator();
if (self.enc_maps.len != self.cols.len) { self.enc_maps = ta.alloc(?std.StringHashMap(u32), self.cols.len) catch return null; for (self.enc_maps) |*m| m.* = null; } if (self.enc_maps[ci] == null) {
const e = self.enc[ci] orelse return null; var m = std.StringHashMap(u32).init(ta); for (e.first, 0..) |first_row, id| { m.put(self.data[ci].strs.at(first_row), @intCast(id)) catch return null;
} self.enc_maps[ci] = m; } return &self.enc_maps[ci].?; } pub fn padRows(self: *Table, a: std.mem.Allocator, target: usize) bool { if (self.nrows >= target) return true; const blank = a.alloc(Value, self.cols.len) catch return false;
defer a.free(blank); for (blank) |*c| c.* = .{ .int = 0 }; while (self.nrows < target) { const ri = self.nrows; if (!self.appendRow(a, blank)) return false; self.setTomb(a, ri, true) catch return false;
} return true; } pub fn appendRow(self: *Table, a: std.mem.Allocator, vals: []const Value) bool { self.like_cache_valid = false; if (self.data.len == 0) return false; if (self.dict_load.len == 0) self.demoteDictStrings();
const need = self.nrows + 1; if (need > self.row_cap) { const newcap = @max(need, @max(1024, self.row_cap + self.row_cap / 2)); for (self.data) |*slot| { switch (slot.*) { .ints => |old| {
const nb = a.alloc(i64, newcap) catch return false; @memcpy(nb[0..old.len], old); slot.* = .{ .ints = nb }; }, .ints8 => |old| { const nb = a.alloc(i8, newcap) catch return false;
@memcpy(nb[0..old.len], old); slot.* = .{ .ints8 = nb }; }, .ints16 => |old| { const nb = a.alloc(i16, newcap) catch return false; @memcpy(nb[0..old.len], old); slot.* = .{ .ints16 = nb };
}, .ints32 => |old| { const nb = a.alloc(i32, newcap) catch return false; @memcpy(nb[0..old.len], old); slot.* = .{ .ints32 = nb }; }, .floats => |old| { const nb = a.alloc(f64, newcap) catch return false;
@memcpy(nb[0..old.len], old); slot.* = .{ .floats = nb }; }, .strs => |*sd| { const no = a.alloc(u32, newcap + 1) catch return false; @memcpy(no[0 .. sd.offsets.len], sd.offsets);
var rr = sd.row_ref orelse blk: { const nr0 = a.alloc(u32, newcap) catch return false; @memset(nr0, str_none); break :blk nr0; }; var rl = sd.row_len orelse blk: { const nl0 = a.alloc(u32, newcap) catch return false;
@memset(nl0, 0); break :blk nl0; }; if (rr.len < newcap) { const nr = a.alloc(u32, newcap) catch return false; @memcpy(nr[0..rr.len], rr); @memset(nr[rr.len..], str_none); rr = nr;
const nl = a.alloc(u32, newcap) catch return false; @memcpy(nl[0..rl.len], rl); @memset(nl[rl.len..], 0); rl = nl; } sd.offsets = no; sd.row_ref = rr; sd.row_len = rl; }, } } self.row_cap = newcap;
} const ri = self.nrows; for (self.data, 0..) |*slot, ci| { const v: Value = if (ci < vals.len) vals[ci] else Value{ .int = 0 }; switch (slot.*) { .ints => |arr| arr[ri] = switch (v) {
.int => |x| x, .boolean => |b| if (b) 1 else 0, .float => |f| @intFromFloat(f), else => 0, }, .ints8 => |arr| arr[ri] = @intCast(std.math.clamp(intOf(v), -128, 127)), .ints16 => |arr| arr[ri] = @intCast(std.math.clamp(intOf(v), -32768, 32767)),
.ints32 => |arr| arr[ri] = @intCast(std.math.clamp(intOf(v), std.math.minInt(i32), std.math.maxInt(i32))), .floats => |arr| arr[ri] = switch (v) { .float => |f| f, .int => |x| @floatFromInt(x),
else => 0, }, .strs => |*sd| { const text: []const u8 = switch (v) { .text => |t| t, else => "", }; if (self.dict_load.len > ci) { if (self.dict_load[ci]) |*dl| { dl.ids[ri] = dl.intern(text) catch return false; continue;
} } if (!sd.patchAtOwner(self.arena.allocator(), self.heap, ri, text, self.row_cap)) return false; if (self.enc[ci]) |*e| { if (e.ids.len < self.row_cap) { const ni = a.alloc(u32, self.row_cap) catch return false;
@memcpy(ni[0..e.ids.len], e.ids); e.ids = ni; } if (self.encMapFor(a, ci)) |m| { const gop = m.getOrPut(text) catch return false; if (!gop.found_existing) { gop.value_ptr.* = @intCast(e.first.len);
const nf = a.alloc(u32, e.first.len + 1) catch return false; @memcpy(nf[0..e.first.len], e.first); nf[e.first.len] = @intCast(ri); e.first = nf; if (e.rank.len > 0) { const dim = e.first.len;
const new_id = dim - 1; var pos: u32 = 0; for (0..new_id) |id| { const prev = self.data[ci].strs.at(e.first[id]); if (std.mem.order(u8, prev, text) == .lt) pos += 1; } const nr = a.alloc(u32, dim) catch return false;
for (0..new_id) |id| { const r = e.rank[id]; nr[id] = if (r >= pos) r + 1 else r; } nr[new_id] = pos; e.rank = nr; } } e.ids[ri] = gop.value_ptr.*; } } }, } } self.nrows = need; for (self.valid, 0..) |maybe, ci| {
if (maybe == null and ci < vals.len and vals[ci] == .null) { const words = (self.nrows + 7) / 8; const nb = a.alloc(u8, words) catch return false; @memset(nb, 0xff); self.valid[ci] = nb;
} if (self.valid[ci]) |bits| { const words = (self.nrows + 7) / 8; const is_null = ci < vals.len and vals[ci] == .null; if (bits.len < words) { const nb = a.alloc(u8, words) catch return false; @memset(nb, 0xff);
@memcpy(nb[0..bits.len], bits); self.valid[ci] = nb; } const dst = self.valid[ci].?; if (is_null) { dst[ri / 8] &= ~(@as(u8, 1) << @intCast(ri % 8)); } else { dst[ri / 8] |= @as(u8, 1) << @intCast(ri % 8);
} } } if (self.tomb) |tb| { const words = (self.nrows + 7) / 8; if (tb.len < words) { const nb = a.alloc(u8, words) catch return false; @memset(nb, 0); @memcpy(nb[0..tb.len], tb); self.tomb = nb;
} } for (0..self.cols.len) |ci| { if (ci >= self.stats.len) continue; if (self.stats[ci] == null) continue; if (!self.data[ci].isInt()) continue; const nb = (self.nrows + self.block_rows - 1) / self.block_rows;
const st = self.stats[ci].?; if (st.len < nb) { const ns = a.alloc(BlockStat, nb) catch return false; @memcpy(ns[0..st.len], st); self.stats[ci] = ns; } self.refreshBlockStats(ci, ri);
} for (self.keyidx, 0..) |maybe, ci| { const idx = maybe orelse continue; if (idx.tree) |*tr| { if (ci < vals.len and vals[ci] == .int) tr.insert(vals[ci].int, @intCast(ri)) catch return false;
} } return true; } pub fn dropPatches(self: *Table) usize { var freed: usize = 0;
    const tr = std.c.getenv("ZHDB_LOAD_TRACE") != null;
    for (self.data, 0..) |*slot, dci| { switch (slot.*) { .strs => |*sd| {
      if (tr) std.debug.print("[lt] patch ci={d} len={d} cap={d} owner={d} off_owner={d} dict={d}\n", .{ dci, sd.bytes.len, sd.bytes_cap, @intFromBool(sd.bytes_owner != null), @intFromBool(sd.offsets_owner != null), sd.dict_ids.len });
      if (sd.spill_map) |m| { std.posix.munmap(m); sd.spill_map = null; }
      if (sd.patched_owner) |o| { if (sd.patched_cap > 0) {
o.free(sd.patched.ptr[0..sd.patched_cap]); freed += sd.patched_cap; } } if (sd.bytes_owner) |o| { const blen = if (sd.bytes_cap > 0) sd.bytes_cap else sd.bytes.len; if (blen > 0) { o.free(sd.bytes.ptr[0..blen]); freed += blen;
sd.bytes = &.{}; } sd.bytes_owner = null; sd.bytes_cap = 0; } sd.patched = &.{}; sd.patched_cap = 0; sd.patched_owner = null; if (sd.refs_owner) |o| { if (sd.row_ref) |rr| o.free(rr); if (sd.row_len) |rl| o.free(rl);
sd.refs_owner = null; } sd.row_ref = null; sd.row_len = null; }, else => {}, } } return freed; } pub fn truncateRows(self: *Table, nrows: usize) void { if (nrows >= self.nrows) return; self.nrows = nrows;
if (self.tomb) |tb| { var i = nrows; const words = (self.row_cap + 7) / 8; while (i < words * 8) : (i += 1) { if (i / 8 < tb.len) tb[i / 8] &= ~(@as(u8, 1) << @intCast(i % 8)); } }
for (0..self.cols.len) |ci| { if (ci >= self.stats.len) continue; if (self.stats[ci] == null) continue; if (!self.data[ci].isInt()) continue; const nb = (self.nrows + self.block_rows - 1) / self.block_rows;
if (self.stats[ci].?.len > nb) { const st = self.stats[ci].?; self.stats[ci] = st[0..nb]; } if (nb > 0) self.refreshBlockStats(ci, nrows - 1); } } pub fn putDeltaValue(self: *Table, a: std.mem.Allocator, ci: usize, ri: usize, v: Value) bool {
if (ri >= self.nrows or ci >= self.data.len) return false; if (self.data[ci].isInt() and self.data[ci].i64Slice() == null) { if (!self.widenIntColumn(a, ci)) return false; } switch (self.data[ci]) {
.ints => |arr| arr[ri] = switch (v) { .int => |x| x, .boolean => |b| if (b) 1 else 0, .float => |f| @intFromFloat(f), else => 0, }, .ints8, .ints16, .ints32 => { if (!self.widenIntColumn(a, ci)) return false;
self.data[ci].ints[ri] = intOf(v); }, .floats => |arr| arr[ri] = switch (v) { .float => |f| f, .int => |x| @floatFromInt(x), else => 0, }, .strs => |*sd| { const txt: []const u8 = switch (v) {
.text => |t| t, else => "", }; if (!sd.patchAtOwner(self.arena.allocator(), self.heap, ri, txt, self.nrows)) return false; self.enc[ci] = null; }, } if (ci < self.valid.len) { if (self.valid[ci] == null and v == .null) {
const words = (self.nrows + 7) / 8; const bits = a.alloc(u8, words) catch return false; @memset(bits, 0xff); bits[ri / 8] &= ~(@as(u8, 1) << @intCast(ri % 8)); self.valid[ci] = bits;
} if (self.valid[ci]) |bits| { if (v == .null) { bits[ri / 8] &= ~(@as(u8, 1) << @intCast(ri % 8)); } else { bits[ri / 8] |= @as(u8, 1) << @intCast(ri % 8); } } } self.refreshBlockStats(ci, ri); return true;
} pub fn applyDeltas(self: *Table, a: std.mem.Allocator, bytes: []const u8) !usize { var pos: usize = 0; var applied: usize = 0; while (pos + 12 <= bytes.len) { if (!std.mem.eql(u8, bytes[pos .. pos + 4], delta_magic)) break; pos += 4;
const ver = std.mem.readInt(u32, bytes[pos..][0..4], .little); pos += 4; if (ver != 1) return error.BadSnapshot; const n: usize = @intCast(std.mem.readInt(u32, bytes[pos..][0..4], .little));
pos += 4; var i: usize = 0; while (i < n) : (i += 1) { if (pos + 5 > bytes.len) return error.BadSnapshot; const ri: usize = @intCast(std.mem.readInt(u32, bytes[pos..][0..4], .little));
pos += 4; const deleted = bytes[pos] != 0; pos += 1; if (ri > self.nrows) return error.BadSnapshot; const vals = try a.alloc(Value, self.cols.len); defer a.free(vals); for (0..self.cols.len) |ci| {
if (pos >= bytes.len) return error.BadSnapshot; const tag = bytes[pos]; pos += 1; switch (tag) { D_NULL => vals[ci] = .null, D_INT => { if (pos + 8 > bytes.len) return error.BadSnapshot;
vals[ci] = .{ .int = std.mem.readInt(i64, bytes[pos..][0..8], .little) }; pos += 8; }, D_FLOAT => { if (pos + 8 > bytes.len) return error.BadSnapshot; const raw = std.mem.readInt(u64, bytes[pos..][0..8], .little);
vals[ci] = .{ .float = @bitCast(raw) }; pos += 8; }, D_TEXT => { if (pos + 4 > bytes.len) return error.BadSnapshot; const len: usize = @intCast(std.mem.readInt(u32, bytes[pos..][0..4], .little));
pos += 4; if (pos + len > bytes.len) return error.BadSnapshot; vals[ci] = .{ .text = bytes[pos .. pos + len] }; pos += len; }, else => return error.BadSnapshot, } } if (ri == self.nrows) {
if (!self.appendRow(a, vals)) return error.BadSnapshot; } else { for (0..self.cols.len) |ci| _ = self.putDeltaValue(a, ci, ri, vals[ci]); } try self.setTomb(a, ri, deleted); applied += 1;
} } return applied; } pub fn appendDelta(self: *Table, alloc: std.mem.Allocator, rows: []const u32, out: *std.ArrayList(u8)) !void { try out.appendSlice(alloc, delta_magic); try appendBytes(out, alloc, &@as(u32, 1));
try appendBytes(out, alloc, &@as(u32, @intCast(rows.len))); for (rows) |ri| { if (ri >= self.nrows) continue; try appendBytes(out, alloc, &ri); var deleted: u8 = 0; if (self.tomb != null and self.isDeleted(ri)) deleted = 1;
try out.append(alloc, deleted); for (0..self.cols.len) |ci| { if (self.isNull(ci, ri)) { try out.append(alloc, D_NULL); continue; } switch (self.data[ci]) { .ints, .ints8, .ints16, .ints32 => {
var iv = self.data[ci].intAt(ri); try out.append(alloc, D_INT); try appendBytes(out, alloc, &iv); }, .floats => |arr| { try out.append(alloc, D_FLOAT); try appendBytes(out, alloc, &arr[ri]);
}, .strs => |sd| { const txt = sd.at(ri); try out.append(alloc, D_TEXT); try appendBytes(out, alloc, &@as(u32, @intCast(txt.len))); try out.appendSlice(alloc, txt); }, } } } } pub fn patchRow(self: *Table, ri: usize, vals: []const Value) bool { self.like_cache_valid = false;
if (ri >= self.nrows) return false; const a = self.arena.allocator(); for (self.data, 0..) |*slot, ci| { const v: Value = if (ci < vals.len) vals[ci] else Value{ .int = 0 }; switch (slot.*) {
.ints => |arr| arr[ri] = switch (v) { .int => |x| x, .boolean => |b| if (b) 1 else 0, .float => |f| @intFromFloat(f), else => 0, }, .ints8 => |arr| arr[ri] = @intCast(std.math.clamp(intOf(v), -128, 127)),
.ints16 => |arr| arr[ri] = @intCast(std.math.clamp(intOf(v), -32768, 32767)), .ints32 => |arr| arr[ri] = @intCast(std.math.clamp(intOf(v), std.math.minInt(i32), std.math.maxInt(i32))),
.floats => |arr| arr[ri] = switch (v) { .float => |f| f, .int => |x| @floatFromInt(x), else => 0, }, .strs => |*sd| { const text: []const u8 = switch (v) { .text => |t| t, else => "",
}; if (!sd.patchAtOwner(self.arena.allocator(), self.heap, ri, text, self.nrows)) return false; self.enc[ci] = null; }, } if (ci < self.valid.len) { const words = (self.nrows + 7) / 8; if (self.valid[ci] == null and v == .null) {
const bits = a.alloc(u8, words) catch return false; @memset(bits, 0xff); self.valid[ci] = bits; } if (self.valid[ci]) |bits| { if (bits.len < words) { const nb = a.alloc(u8, words) catch return false;
@memset(nb, 0xff); @memcpy(nb[0..bits.len], bits); self.valid[ci] = nb; } const dst = self.valid[ci].?; if (v == .null) { dst[ri / 8] &= ~(@as(u8, 1) << @intCast(ri % 8)); } else {
dst[ri / 8] |= @as(u8, 1) << @intCast(ri % 8); } } } } return true; } pub fn refreshBlockStats(self: *Table, ci: usize, ri: usize) void { if (!self.data[ci].isInt()) return; if (ci >= self.stats.len) return;
const st = self.stats[ci] orelse return; const b = ri / self.block_rows; if (b >= st.len) return; const r0 = b * self.block_rows; const r1 = @min(r0 + self.block_rows, self.nrows);
var mn = self.data[ci].intAt(r0); var mx = mn; var i = r0 + 1; while (i < r1) : (i += 1) { const v = self.data[ci].intAt(i); mn = @min(mn, v); mx = @max(mx, v); } st[b] = .{ .min = mn, .max = mx };
} pub fn requestPairNdv(self: *Table, a: std.mem.Allocator, ca: usize, cb: usize) usize { _ = a; if (ca >= 65535 or cb >= 65535) return 0; for (self.pair_ndv) |p| { if (p.a == ca and p.b == cb) return p.ndv;
} for (self.pair_req) |p| { if (p.a == ca and p.b == cb) return 0; } const grown = self.arena.allocator().alloc(PairNdv, self.pair_req.len + 1) catch return 0; @memcpy(grown[0..self.pair_req.len], self.pair_req);
grown[self.pair_req.len] = .{ .a = @intCast(ca), .b = @intCast(cb), .ndv = 0 }; self.pair_req = grown; if (std.c.getenv("ZHDB_EXPLAIN") != null) std.debug.print("[stats] pair_ndv request c{d},c{d}\n", .{ ca, cb });
return 0; } pub fn pairNdvOf(self: *Table, a: std.mem.Allocator, ca: usize, cb: usize) usize { for (self.pair_ndv) |p| { if (p.a == ca and p.b == cb) return p.ndv; } if (!self.data[ca].isInt() or !self.data[cb].isInt()) return 0;
const va = &self.data[ca]; const vb = &self.data[cb]; var seen = std.AutoHashMap(u64, void).init(a); defer seen.deinit(); var step: usize = @max(1, self.nrows / 20000); if (step > 1 and step % 2 == 0) step += 1;
var i: usize = 0; while (i < self.nrows) : (i += step) { const key: u64 = @as(u64, @bitCast(va.intAt(i))) *% 0x9E3779B97F4A7C15 ^ @as(u64, @bitCast(vb.intAt(i))); seen.put(key, {}) catch return 0;
} const ndv: u32 = @intCast(@max(seen.count(), 1)); const grown = self.arena.allocator().alloc(PairNdv, self.pair_ndv.len + 1) catch return ndv; @memcpy(grown[0..self.pair_ndv.len], self.pair_ndv);
grown[self.pair_ndv.len] = .{ .a = @intCast(ca), .b = @intCast(cb), .ndv = ndv }; self.pair_ndv = grown; if (std.c.getenv("ZHDB_EXPLAIN") != null) std.debug.print("[stats] pair_ndv c{d},c{d} -> {d}\n", .{ ca, cb, ndv });
return ndv; } fn order3(a: usize, b: usize, c: usize) [3]u16 { var v = [3]usize{ a, b, c }; if (v[0] > v[1]) std.mem.swap(usize, &v[0], &v[1]); if (v[1] > v[2]) std.mem.swap(usize, &v[1], &v[2]);
if (v[0] > v[1]) std.mem.swap(usize, &v[0], &v[1]); return .{ @intCast(v[0]), @intCast(v[1]), @intCast(v[2]) }; } pub fn requestTripleNdv(self: *Table, a: std.mem.Allocator, ca: usize, cb: usize, cc: usize) usize {
_ = a; const k = order3(ca, cb, cc); for (self.triple_ndv) |t| { if (t.a == k[0] and t.b == k[1] and t.c == k[2]) return t.ndv; } for (self.triple_req) |t| { if (t.a == k[0] and t.b == k[1] and t.c == k[2]) return 0;
} const grown = self.arena.allocator().alloc(TupleNdv, self.triple_req.len + 1) catch return 0; @memcpy(grown[0..self.triple_req.len], self.triple_req); grown[self.triple_req.len] = .{ .a = k[0], .b = k[1], .c = k[2], .ndv = 0 };
self.triple_req = grown; if (std.c.getenv("ZHDB_EXPLAIN") != null) std.debug.print("[stats] triple_ndv request c{d},c{d},c{d}\n", .{ k[0], k[1], k[2] }); return 0; } pub fn tripleNdvOf(self: *Table, a: std.mem.Allocator, ca: usize, cb: usize, cc: usize) usize {
const k = order3(ca, cb, cc); for (self.triple_ndv) |t| { if (t.a == k[0] and t.b == k[1] and t.c == k[2]) return t.ndv; } if (!self.data[ca].isInt() or !self.data[cb].isInt() or !self.data[cc].isInt()) return 0;
const va = &self.data[ca]; const vb = &self.data[cb]; const vc = &self.data[cc]; var seen = std.AutoHashMap(u64, void).init(a); defer seen.deinit(); var step: usize = @max(1, self.nrows / 20000);
if (step > 1 and step % 2 == 0) step += 1; var i: usize = 0; while (i < self.nrows) : (i += step) { const h1: u64 = @as(u64, @bitCast(va.intAt(i))) *% 0x9E3779B97F4A7C15; const h2: u64 = @as(u64, @bitCast(vb.intAt(i))) *% 0xC2B2AE3D27D4EB4F;
const h3: u64 = @as(u64, @bitCast(vc.intAt(i))); seen.put(h1 ^ std.math.rotl(u64, h2, 17) ^ h3, {}) catch return 0; } const ndv: u32 = @intCast(@max(seen.count(), 1)); const grown = self.arena.allocator().alloc(TupleNdv, self.triple_ndv.len + 1) catch return ndv;
@memcpy(grown[0..self.triple_ndv.len], self.triple_ndv); grown[self.triple_ndv.len] = .{ .a = k[0], .b = k[1], .c = k[2], .ndv = ndv }; self.triple_ndv = grown; if (std.c.getenv("ZHDB_EXPLAIN") != null) std.debug.print("[stats] triple_ndv c{d},c{d},c{d} -> {d}\n", .{ k[0], k[1], k[2], ndv });
return ndv; } fn sortedSet(cols: []const usize) MultiNdv { var out = MultiNdv{ .n = @intCast(@min(cols.len, 32)) }; for (cols[0..out.n], 0..) |c, i| out.cols[i] = @intCast(c); var i: usize = 1;
while (i < out.n) : (i += 1) { const v = out.cols[i]; var j = i; while (j > 0 and out.cols[j - 1] > v) : (j -= 1) out.cols[j] = out.cols[j - 1]; out.cols[j] = v; } return out; } fn sameSet(a: MultiNdv, b: MultiNdv) bool {
if (a.n != b.n) return false; for (a.cols[0..a.n], b.cols[0..b.n]) |x, y| { if (x != y) return false; } return true; } pub fn requestMultiNdv(self: *Table, a: std.mem.Allocator, cols: []const usize) usize {
_ = a; if (cols.len < 2 or cols.len > 32) return 0; const key = sortedSet(cols); for (self.multi_ndv) |m| { if (sameSet(m, key)) return m.ndv; } for (self.multi_req) |m| { if (sameSet(m, key)) return 0;
} const grown = self.arena.allocator().alloc(MultiNdv, self.multi_req.len + 1) catch return 0; @memcpy(grown[0..self.multi_req.len], self.multi_req); grown[self.multi_req.len] = key; self.multi_req = grown;
if (std.c.getenv("ZHDB_EXPLAIN") != null) { std.debug.print("[stats] multi_ndv request", .{}); for (key.cols[0..key.n]) |c| std.debug.print(" c{d}", .{c}); std.debug.print("\n", .{});
} return 0; } pub fn multiNdvOf(self: *Table, a: std.mem.Allocator, cols: []const usize) usize { if (cols.len < 2 or cols.len > 32) return 0; const key = sortedSet(cols); for (self.multi_ndv) |m| {
if (sameSet(m, key)) return m.ndv; } for (key.cols[0..key.n]) |c| { if (!self.data[c].isInt()) return 0; } var seen = std.AutoHashMap(u64, void).init(a); defer seen.deinit(); var step: usize = @max(1, self.nrows / 20000);
if (step > 1 and step % 2 == 0) step += 1; var ri: usize = 0; while (ri < self.nrows) : (ri += step) { var h: u64 = 0x9E3779B97F4A7C15; for (key.cols[0..key.n]) |c| { const v: u64 = @bitCast(self.data[c].intAt(ri));
h = (h ^ v) *% 0x100000001B3; h ^= h >> 29; } seen.put(h, {}) catch return 0; } const ndv: u32 = @intCast(@max(seen.count(), 1)); const grown = self.arena.allocator().alloc(MultiNdv, self.multi_ndv.len + 1) catch return ndv;
@memcpy(grown[0..self.multi_ndv.len], self.multi_ndv); var rec = key; rec.ndv = ndv; grown[self.multi_ndv.len] = rec; self.multi_ndv = grown; if (std.c.getenv("ZHDB_EXPLAIN") != null) {
std.debug.print("[stats] multi_ndv", .{}); for (key.cols[0..key.n]) |c| std.debug.print(" c{d}", .{c}); std.debug.print(" -> {d}\n", .{ndv}); } return ndv; } pub fn setTomb(self: *Table, a: std.mem.Allocator, ri: usize, deleted: bool) !void { self.like_cache_valid = false;
if (ri >= self.nrows) return; if (self.tomb == null) { if (!deleted) return; const words = (self.nrows + 7) / 8; const bits = try a.alloc(u8, words); @memset(bits, 0); self.tomb = bits;
} const tb = self.tomb.?; if (deleted) { tb[ri / 8] |= @as(u8, 1) << @intCast(ri % 8); } else { tb[ri / 8] &= ~(@as(u8, 1) << @intCast(ri % 8)); } } pub fn ensureColSum(self: *Table, ci: usize) ?i128 {
if (ci >= self.cols.len) return null;
if (self.valid.len > ci and self.valid[ci] != null) return null;
if (self.tomb != null) return null;
if (!self.data[ci].isInt()) return null;
while (self.col_sum_lock.swap(true, .acquire)) std.atomic.spinLoopHint();
defer self.col_sum_lock.store(false, .release);
if (self.col_sum.len == 0) {
const s = self.heap.alloc(i128, self.cols.len) catch return null;
@memset(s, 0);
const r = self.heap.alloc(bool, self.cols.len) catch { self.heap.free(s); return null; };
@memset(r, false);
self.col_sum = s; self.col_sum_ready = r;
}
if (!self.col_sum_ready[ci]) {
var sum: i128 = 0;
switch (self.data[ci]) {
.ints => |a| for (a[0..self.nrows]) |v| { sum += v; },
.ints8 => |a| for (a[0..self.nrows]) |v| { sum += v; },
.ints16 => |a| for (a[0..self.nrows]) |v| { sum += v; },
.ints32 => |a| for (a[0..self.nrows]) |v| { sum += v; },
else => return null,
}
self.col_sum[ci] = sum; self.col_sum_ready[ci] = true;
}
return self.col_sum[ci];
}
pub fn computeStats(self: *Table, a: std.mem.Allocator, ci: usize) !void {
if (!self.data[ci].isInt()) return; const nb = (self.nrows + self.block_rows - 1) / self.block_rows; if (nb == 0) return; const st = try a.alloc(BlockStat, nb);
const S = struct {
fn run(comptime T: type, arr: []const T, out: []BlockStat, nblk: usize, br: usize, nrows: usize) void {
var b: usize = 0; while (b < nblk) : (b += 1) { const r0 = b * br; const r1 = @min(r0 + br, nrows); var mn: i64 = arr[r0]; var mx: i64 = mn; for (arr[r0..r1]) |v| { const x: i64 = v; if (x < mn) mn = x; if (x > mx) mx = x; } out[b] = .{ .min = mn, .max = mx }; }
}
};
switch (self.data[ci]) {
.ints => |arr| S.run(i64, arr, st, nb, self.block_rows, self.nrows),
.ints8 => |arr| S.run(i8, arr, st, nb, self.block_rows, self.nrows),
.ints16 => |arr| S.run(i16, arr, st, nb, self.block_rows, self.nrows),
.ints32 => |arr| S.run(i32, arr, st, nb, self.block_rows, self.nrows),
else => {},
}
self.stats[ci] = st; } fn encSkipped(name: []const u8) bool {
    if (std.c.getenv("ZHDB_ENC_ALL") == null) {
        // ClientIP is the group key of q36; keeping its encoding lets the
        // dense top-k counter (denseDictCountGroups) answer it, so only
        // EventTime stays out of the default set.
        if (std.ascii.eqlIgnoreCase(name, "EventTime")) return true;
    }
    const v = std.c.getenv("ZHDB_ENC_SKIP") orelse return false;
    var it = std.mem.tokenizeAny(u8, std.mem.span(v), ", ");
    while (it.next()) |tok| {
        if (std.ascii.eqlIgnoreCase(tok, name)) return true;
    }
    return false;
}

fn dataLen(self: *Table, ci: usize) usize {
    return switch (self.data[ci]) {
        .ints => |x| x.len,
        .ints8 => |x| x.len,
        .ints16 => |x| x.len,
        .ints32 => |x| x.len,
        .floats => |x| x.len,
        .strs => |x| if (x.dict_ids.len > 0) x.dict_ids.len else (if (x.offsets.len > 1) x.offsets.len - 1 else 0),
    };
}

pub fn buildIntEncoding(self: *Table, a: std.mem.Allocator, ci: usize) !void {
    const c = self.cols[ci];
    if (c.kind != .int) return;
    if (self.enc[ci] != null) return;
if (encSkipped(c.name)) return;
if (self.dataLen(ci) < self.nrows) return;
if (ci < self.dict_ndv.len and self.dict_ndv[ci] > 0 and (proj_mode or self.dict_ndv[ci] > @as(u32, @intCast(self.nrows / 4)))) return;
if (std.c.getenv("ZHDB_NO_INTENC") != null) return; if (ci < self.stats.len) { if (self.stats[ci]) |st| { var lo: i64 = std.math.maxInt(i64); var hi: i64 = std.math.minInt(i64);
for (st) |b| { lo = @min(lo, b.min); hi = @max(hi, b.max); } const span: u64 = @bitCast(hi -% lo); if (st.len > 0 and span <= 16_384 and std.c.getenv("ZHDB_IDS_ALL") == null) return;
} }
if (self.nrows > 200_000 and (ci >= self.dict_ndv.len or self.dict_ndv[ci] == 0)) {
    var uniq = std.AutoHashMap(i64, void).init(self.heap);
    defer uniq.deinit();
    const samples: usize = 262_144;
    const step: usize = @max(self.nrows / samples, 1);
    var si: usize = 0;
    var taken: usize = 0;
    while (si < self.nrows) : (si += step) {
        uniq.put(self.data[ci].intAt(si), {}) catch break;
        taken += 1;
    }
    if (taken > 1000 and uniq.count() * 100 > taken * 98) return;
}
    const limit = @max(1024, self.nrows / 4);
    var first: std.ArrayList(u32) = .empty;
    var map = std.AutoHashMap(i64, u32).init(self.heap);
    defer map.deinit();
    const ids = try a.alloc(u32, self.nrows);
    const nullable = self.valid.len > ci and self.valid[ci] != null;
    for (ids, 0..) |*id, ri| {
        if (nullable and self.isNull(ci, ri)) return;
        const entry = try map.getOrPut(self.data[ci].intAt(ri));
        if (!entry.found_existing) {
            if (first.items.len >= limit) return;
            entry.value_ptr.* = @intCast(first.items.len);
            try first.append(a, @intCast(ri));
        }
        id.* = entry.value_ptr.*;
    }
    const counts = try a.alloc(u32, first.items.len);
    @memset(counts, 0);
    for (ids) |id| counts[id] += 1;
    self.enc[ci] = .{ .ids = ids, .first = first.items, .counts = counts };
}

fn parColumns(ctx: anytype, comptime run: fn (@TypeOf(ctx), usize) anyerror!void) !void {
    parallelScan(ctx, run) catch return error.OutOfMemory;
}

pub fn parallelScan(ctx: anytype, comptime run: fn (@TypeOf(ctx), usize) anyerror!void) !void {
    return parallelFor(ctx.t.nrows, ctx.t.cols.len, ctx, run);
}

pub fn parallelFor(rows: usize, count: usize, ctx: anytype, comptime run: fn (@TypeOf(ctx), usize) anyerror!void) !void {
    const CtxT = @TypeOf(ctx);
    // Thread spawn only pays off on bulk loads; keep small tables sequential.
    if (rows < 200_000 or count < 2) {
        for (0..count) |ci| try run(ctx, ci);
        return;
    }
    const T = @min(@max(std.Thread.getCpuCount() catch 4, 1), 16, count);
    const S = struct {
        ctx: CtxT,
        count: usize,
        next: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        err: std.atomic.Value(u16) = .init(0),
        fn work(s: *@This()) void {
            const n = s.count;
            while (true) {
                const ci = s.next.fetchAdd(1, .monotonic);
                if (ci >= n) return;
                if (s.err.load(.monotonic) != 0) return;
                run(s.ctx, ci) catch |err| {
                    s.err.store(@intFromError(err), .monotonic);
                    return;
                };
            }
        }
    };
    var st = S{ .ctx = ctx, .count = count };
    @import("workers.zig").drain(T, &st, S.work);
    const err = st.err.load(.monotonic);
    if (err != 0) return @errorFromInt(err);
}

pub fn buildEncodings(self: *Table, a: std.mem.Allocator) !void {
    return self.buildEncodingsOpt(a, true);
}

pub fn buildEncodingsOpt(self: *Table, a: std.mem.Allocator, int_enc: bool) !void {
    if (int_enc) {
        const ICtx = struct { t: *Table, a: std.mem.Allocator };
        try parColumns(ICtx{ .t = self, .a = a }, struct {
            fn run(c: ICtx, ci: usize) anyerror!void {
                try c.t.buildIntEncoding(c.a, ci);
            }
        }.run);
    }
for (self.cols, 0..) |c, ci| { if (c.kind != .str) continue; if (self.enc[ci] != null) continue; const strs0 = self.data[ci].strs; if (strs0.dict_ids.len < self.nrows and strs0.offsets.len < self.nrows + 1) continue; if (strs0.dict_ids.len >= self.nrows and strs0.offsets.len > 1) { const ndv = strs0.offsets.len - 1; const eids = @constCast(strs0.dict_ids[0..self.nrows]); const efirst = try a.alloc(u32, ndv); @memset(efirst, std.math.maxInt(u32)); var ecounts: []u32 = &.{}; if (ndv <= 64 * 1024 * 1024) { ecounts = try a.alloc(u32, ndv); @memset(ecounts, 0); for (eids, 0..) |id, ri| { const u: usize = id; if (efirst[u] == std.math.maxInt(u32)) efirst[u] = @intCast(ri); ecounts[u] += 1; } } else { for (eids, 0..) |id, ri| { const u: usize = id; if (efirst[u] == std.math.maxInt(u32)) efirst[u] = @intCast(ri); } } var erank: []u32 = &.{}; var eby: []u32 = &.{}; if (ndv > 1 and ndv <= 100_000) { const eord = try a.alloc(u32, ndv); const erk = try a.alloc(u32, ndv); for (eord, 0..) |*o, i| o.* = @intCast(i); const ECtx = struct { offs: []const u32, bytes: []const u8, fn less(ctx: @This(), x: u32, y: u32) bool { return std.mem.order(u8, ctx.bytes[ctx.offs[x]..ctx.offs[x + 1]], ctx.bytes[ctx.offs[y]..ctx.offs[y + 1]]) == .lt; } }; std.mem.sort(u32, eord, ECtx{ .offs = strs0.offsets, .bytes = strs0.bytes }, ECtx.less); for (eord, 0..) |id, pos| erk[id] = @intCast(pos); erank = erk; eby = eord; } self.enc[ci] = .{ .ids = eids, .first = efirst, .counts = ecounts, .rank = erank, .byrank = eby }; continue; } const strs = self.data[ci].strs; const ids = try a.alloc(u32, self.nrows); var first = std.ArrayList(u32).empty;
var map = std.StringHashMap(u32).init(self.heap); defer map.deinit(); for (0..self.nrows) |ri| { const gop = try map.getOrPut(strs.at(ri)); if (!gop.found_existing) { gop.value_ptr.* = @intCast(first.items.len);
try first.append(a, @intCast(ri)); } ids[ri] = @intCast(gop.value_ptr.*); } const counts = try a.alloc(u32, first.items.len); @memset(counts, 0); const has_nulls_s = self.valid.len > ci and self.valid[ci] != null;
for (ids, 0..) |id, ri| { if (has_nulls_s and self.isNull(ci, ri)) continue; counts[@intCast(id)] += 1; } if (first.items.len > 100_000) { self.enc[ci] = .{ .ids = ids, .first = first.items,
.counts = if (first.items.len <= 2_000_000) counts else &.{}, }; continue; } const rank = try a.alloc(u32, first.items.len); const ord = try a.alloc(u32, first.items.len); for (ord, 0..) |*o, i| o.* = @intCast(i);
const Ctx = struct { strs: StrData, first: []const u32, fn less(ctx: @This(), x: u32, y: u32) bool { return std.mem.order(u8, ctx.strs.at(ctx.first[x]), ctx.strs.at(ctx.first[y])) == .lt;
} }; std.mem.sort(u32, ord, Ctx{ .strs = strs, .first = first.items }, Ctx.less); for (ord, 0..) |id, pos| rank[id] = @intCast(pos); self.enc[ci] = .{ .ids = ids, .first = first.items, .rank = rank, .byrank = ord, .counts = counts };
} } const snapshot_block_rows: usize = 8192; fn ci_has_nulls(self: *Table, ci: usize) bool { if (self.valid.len <= ci) return false; return self.valid[ci] != null; } pub fn compactBlocks(self: *Table, gpa: std.mem.Allocator, map: []const u32) !*Table {
const dead_mark: u32 = 0xFFFF_FFFF; if (map.len != self.nrows) return error.BadRemap; var survivors: usize = 0; for (map) |nn| { if (nn != dead_mark) survivors += 1; } const br: usize = if (self.block_rows == 0) 8192 else self.block_rows;
const nblocks = (self.nrows + br - 1) / br; var order_ok = true; var expect: u32 = 0; for (map) |nn| { if (nn == dead_mark) continue; if (nn != expect) { order_ok = false; break; }
expect += 1; } const class = try gpa.alloc(u8, @max(nblocks, 1)); defer gpa.free(class); var copied: usize = 0; var rewritten: usize = 0; var dropped: usize = 0; { var b: usize = 0;
while (b < nblocks) : (b += 1) { const r0 = b * br; const r1 = @min(r0 + br, self.nrows); var dead: usize = 0; for (map[r0..r1]) |nn| { if (nn == dead_mark) dead += 1; } if (dead == 0 and order_ok) {
class[b] = 0; copied += 1; } else if (dead == r1 - r0) { class[b] = 2; dropped += 1; } else { class[b] = 1; rewritten += 1; } } } const t = try gpa.create(Table); errdefer gpa.destroy(t);
t.* = .{ .nrows = survivors, .cols = &.{}, .data = &.{}, .enc = &.{}, .arena = ChunkArena.init(gpa), }; errdefer t.arena.deinit(); const a = t.arena.allocator(); t.cols = try a.alloc(Column, self.cols.len);
for (self.cols, 0..) |c, i| t.cols[i] = .{ .name = try a.dupe(u8, c.name), .kind = c.kind, .numeric = c.numeric }; t.data = try a.alloc(Data, self.cols.len); t.enc = try a.alloc(?Encoding, self.cols.len); @memset(t.enc, null);
t.valid = try a.alloc(?[]u8, self.cols.len); @memset(t.valid, null); t.block_rows = br; t.has_bool = self.has_bool; t.has_int2 = self.has_int2; t.heap = gpa; t.scratch = &.{}; t.stats = try a.alloc(?[]BlockStat, self.cols.len);
@memset(t.stats, null); var enc_dropped = false; for (self.cols, 0..) |c, ci| { switch (c.kind) { .int => { const out = try a.alloc(i64, survivors); var b: usize = 0; while (b < nblocks) : (b += 1) {
const r0 = b * br; const r1 = @min(r0 + br, self.nrows); switch (class[b]) { 0 => { for (r0..r1) |ri| out[map[ri]] = self.data[ci].intAt(ri); }, 2 => {}, else => { var ri = r0; while (ri < r1) : (ri += 1) {
const nn = map[ri]; if (nn != dead_mark) out[nn] = self.data[ci].intAt(ri); } }, } } t.data[ci] = .{ .ints = out }; }, .float => { const old = self.data[ci].floats; const out = try a.alloc(f64, survivors);
var b: usize = 0; while (b < nblocks) : (b += 1) { const r0 = b * br; const r1 = @min(r0 + br, self.nrows); switch (class[b]) { 0 => @memcpy(out[map[r0]..][0 .. r1 - r0], old[r0..r1]),
2 => {}, else => { var ri = r0; while (ri < r1) : (ri += 1) { const nn = map[ri]; if (nn != dead_mark) out[nn] = old[ri]; } }, } } t.data[ci] = .{ .floats = out }; }, .str => { const old_s = self.data[ci].strs;
const offsets = try a.alloc(u32, survivors + 1); var bytes = std.ArrayList(u8).empty; offsets[0] = 0; var b: usize = 0; while (b < nblocks) : (b += 1) { const r0 = b * br; const r1 = @min(r0 + br, self.nrows);
switch (class[b]) { 0 => { const base: usize = map[r0]; var k: usize = 0; while (k < r1 - r0) : (k += 1) { const txt = old_s.at(r0 + k); offsets[base + k] = @intCast(bytes.items.len);
try bytes.appendSlice(a, txt); offsets[base + k + 1] = @intCast(bytes.items.len); } }, 2 => {}, else => { var ri = r0; while (ri < r1) : (ri += 1) { const nn = map[ri]; if (nn == dead_mark) continue;
const txt = old_s.at(ri); offsets[nn] = @intCast(bytes.items.len); try bytes.appendSlice(a, txt); offsets[nn + 1] = @intCast(bytes.items.len); } }, } } if (bytes.items.len != offsets[survivors]) return error.BadRemap;
t.data[ci] = .{ .strs = .{ .offsets = offsets, .bytes = bytes.items } }; }, } if (c.kind == .int) try t.computeStats(a, ci); if (self.valid.len > ci) { if (self.valid[ci]) |vb| { const words = (survivors + 7) / 8;
const outb = try a.alloc(u8, words); @memset(outb, 0); var b: usize = 0; while (b < nblocks) : (b += 1) { if (class[b] == 2) continue; const r0 = b * br; const r1 = @min(r0 + br, self.nrows);
var ri = r0; while (ri < r1) : (ri += 1) { const nn = map[ri]; if (nn == dead_mark) continue; if ((vb[ri / 8] >> @intCast(ri % 8)) & 1 != 0) outb[nn / 8] |= @as(u8, 1) << @intCast(nn % 8);
} } t.valid[ci] = outb; } } if (self.enc[ci]) |e| { const old = e.ids; const ids = try a.alloc(u32, survivors); var b: usize = 0; while (b < nblocks) : (b += 1) { const r0 = b * br;
const r1 = @min(r0 + br, self.nrows); switch (class[b]) { 0 => @memcpy(ids[map[r0]..][0 .. r1 - r0], old[r0..r1]), 2 => {}, else => { var ri = r0; while (ri < r1) : (ri += 1) { const nn = map[ri];
if (nn != dead_mark) ids[nn] = old[ri]; } }, } } const seen = try gpa.alloc(bool, e.first.len); defer gpa.free(seen); @memset(seen, false); const first = try a.alloc(u32, e.first.len);
var dense = true; var w: usize = 0; for (ids) |id| { if (id >= e.first.len) { dense = false; break; } const u: usize = id; if (!seen[u]) { seen[u] = true; first[u] = @intCast(w); }
w += 1; } if (dense) { for (seen) |ok| { if (!ok) { dense = false; break; } } } if (dense) { const counts = try a.alloc(u32, first.len); @memset(counts, 0); const has_nulls_c = t.valid.len > ci and t.valid[ci] != null;
for (ids, 0..) |id, ri| { if (has_nulls_c and t.isNull(ci, ri)) continue; counts[@intCast(id)] += 1; } t.enc[ci] = .{ .ids = ids, .first = first, .rank = if (e.rank.len > 0) try a.dupe(u32, e.rank) else &.{},
.counts = counts, }; } else { enc_dropped = true; } } } if (enc_dropped) try t.buildEncodings(a); if (std.c.getenv("ZHDB_EXPLAIN") != null) { std.debug.print("[plan] block reclaim: blocks_in={d} out_blocks={d} copied={d} rewritten={d} dropped={d} rows={d}->{d}\n", .{
nblocks, (survivors + br - 1) / br, copied, rewritten, dropped, self.nrows, survivors, }); } return t; } fn appendBytes(out: *std.ArrayList(u8), alloc: std.mem.Allocator, v: anytype) !void {
try out.appendSlice(alloc, std.mem.asBytes(v)); } pub fn save(self: *Table, alloc: std.mem.Allocator, out: *std.ArrayList(u8)) !void { try self.saveWithCosts(alloc, out, null); } pub fn encodeWbTrailer(costs: WbCosts, out: *[trailer_len_v3]u8) void {
@memcpy(out[0..4], "ZBT1"); const vals = [8]u64{ @bitCast(costs.write_ns_byte), @bitCast(costs.encode_ns_row), @bitCast(costs.replay_ns_row), @bitCast(costs.compact_row_ns), costs.samples,
@bitCast(costs.scan_row_ns), @bitCast(costs.str_raw_ns), @bitCast(costs.str_dict_ns), }; for (vals, 0..) |v, i| std.mem.writeInt(u64, out[4 + i * 8 ..][0..8], v, .little); } fn appendVarintLen(out: *std.ArrayList(u8), alloc: std.mem.Allocator, v0: usize) !void {
var v = v0; while (true) { var b: u8 = @intCast(v & 0x7f); v >>= 7; if (v != 0) b |= 0x80; try out.append(alloc, b); if (v == 0) break; } } fn readVarintLen(buf: []const u8, p: *usize) !usize {
var v: u64 = 0; var shift: u6 = 0; while (true) { if (p.* >= buf.len) return error.BadSnapshot; const b = buf[p.*]; p.* += 1; v |= @as(u64, b & 0x7f) << shift; if (b < 0x80) break;
if (shift > 56) return error.BadSnapshot; shift += 7; } return @intCast(v); } fn deflateAlloc(alloc: std.mem.Allocator, data: []const u8) !?[]u8 { if (std.c.getenv("ZHDB_NO_DICTCOMP") != null) return null; if (data.len == 0) return null; var aw: std.Io.Writer.Allocating = try .initCapacity(alloc, 4096);
errdefer aw.deinit(); var win: [std.compress.flate.max_window_len]u8 = undefined; var c = try std.compress.flate.Compress.init(&aw.writer, &win, .raw, if (std.c.getenv("ZHDB_FAST_SAVE") != null) .level_1 else .level_6); try c.writer.writeAll(data);
try c.finish(); return try aw.toOwnedSlice(); } fn inflateAlloc(alloc: std.mem.Allocator, comp: []const u8, ulen: usize) ![]u8 { const out = try alloc.alloc(u8, ulen); errdefer alloc.free(out);
var in = std.Io.Reader.fixed(comp); var win: [std.compress.flate.max_window_len]u8 = undefined; var d = std.compress.flate.Decompress.init(&in, .raw, &win); try d.reader.readSliceAll(out);
return out; }
fn inflateInto(out: []u8, comp: []const u8) !void {
    var in = std.Io.Reader.fixed(comp);
    var win: [std.compress.flate.max_window_len]u8 = undefined;
    var d = std.compress.flate.Decompress.init(&in, .raw, &win);
    try d.reader.readSliceAll(out);
} pub fn saveStringColumnHash(self: *Table, alloc: std.mem.Allocator, out: *std.ArrayList(u8), ci: usize) !void {
    const sd = self.data[ci].strs;
    const nrows = self.nrows;
    const ids = try alloc.alloc(u32, nrows);
    defer alloc.free(ids);
    var entries = std.ArrayList([]const u8).empty;
    defer entries.deinit(alloc);
    if (sd.dict_ids.len >= nrows and sd.offsets.len > 0) {
        const ndv0 = sd.offsets.len - 1;
        @memcpy(ids, sd.dict_ids[0..nrows]);
        try entries.ensureTotalCapacity(alloc, ndv0);
        for (0..ndv0) |id| {
            try entries.append(alloc, sd.bytes[sd.offsets[id]..sd.offsets[id + 1]]);
        }
    } else {
        var map = std.StringHashMap(u32).init(alloc);
        defer map.deinit();
        for (0..nrows) |ri| {
            const text = sd.at(ri);
            const gop = map.getOrPut(text) catch return error.OutOfMemory;
            if (!gop.found_existing) {
                gop.value_ptr.* = @intCast(entries.items.len);
                entries.append(alloc, text) catch return error.OutOfMemory;
            }
            ids[ri] = gop.value_ptr.*;
        }
    }
    const ndv = entries.items.len;
    const ord = try alloc.alloc(u32, ndv);
    defer alloc.free(ord);
    for (ord, 0..) |*x, i| x.* = @intCast(i);
    const Ctx = struct {
        e: []const []const u8,
        fn less(c: @This(), x: u32, y: u32) bool {
            return std.mem.order(u8, c.e[x], c.e[y]) == .lt;
        }
    };
    if (std.c.getenv("ZHDB_DICT_NOSORT") == null) std.mem.sort(u32, ord, Ctx{ .e = entries.items }, Ctx.less);
    const remap = try alloc.alloc(u32, ndv);
    defer alloc.free(remap);
    for (ord, 0..) |id, pos| remap[id] = @intCast(pos);
    for (ids) |*id| id.* = remap[id.*];
    var dict = std.ArrayList(u8).empty;
    defer dict.deinit(alloc);
    var prev: []const u8 = "";
    for (ord) |id| {
        const key = entries.items[id];
        var p2: usize = 0;
        const lim = @min(prev.len, key.len);
        while (p2 < lim and prev[p2] == key[p2]) p2 += 1;
        try appendVarintLen(&dict, alloc, p2);
        try appendVarintLen(&dict, alloc, key.len - p2);
        try dict.appendSlice(alloc, key[p2..]);
        prev = key;
    }
    try appendBytes(out, alloc, &@as(u32, @intCast(ndv)));
    if (std.c.getenv("ZHDB_DICT_LZ4") != null) {
        if (lz4.compress(alloc, dict.items)) |comp| {
            defer alloc.free(comp);
            if (comp.len + 4 < dict.items.len) {
                const two: u8 = 2;
                try appendBytes(out, alloc, &two);
                try appendBytes(out, alloc, &@as(u32, @intCast(dict.items.len)));
                try appendBytes(out, alloc, &@as(u32, @intCast(comp.len)));
                try out.appendSlice(alloc, comp);
                const nblocks0 = (nrows + snapshot_block_rows - 1) / snapshot_block_rows;
                var bi0: usize = 0;
                while (bi0 < nblocks0) : (bi0 += 1) {
                    const r0 = bi0 * snapshot_block_rows;
                    const r1 = @min(r0 + snapshot_block_rows, nrows);
                    const w: u8 = if (ndv <= 1) 0 else @intCast(32 - @clz(@as(u32, @intCast(ndv - 1))));
                    var bits = std.ArrayList(u8).empty;
                    defer bits.deinit(alloc);
                    if (w > 0) {
                        var acc: u64 = 0;
                        var nbits: u32 = 0;
                        for (ids[r0..r1]) |id| {
                            acc |= @as(u64, id) << @intCast(nbits);
                            nbits += w;
                            while (nbits >= 8) {
                                try bits.append(alloc, @truncate(acc));
                                acc >>= 8;
                                nbits -= 8;
                            }
                        }
                        if (nbits > 0) try bits.append(alloc, @truncate(acc));
                    }
                    try appendBytes(out, alloc, &@as(u32, @intCast(r1 - r0)));
                    try appendBytes(out, alloc, &w);
                    var used = false;
                    if (try deflateAlloc(alloc, bits.items)) |c3| {
                        defer alloc.free(c3);
                        if (c3.len + 4 < bits.items.len) {
                            const one: u8 = 1;
                            try appendBytes(out, alloc, &one);
                            try appendBytes(out, alloc, &@as(u32, @intCast(c3.len + 4)));
                            try appendBytes(out, alloc, &@as(u32, @intCast(bits.items.len)));
                            try out.appendSlice(alloc, c3);
                            used = true;
                        }
                    }
                    if (!used) {
                        const zero: u8 = 0;
                        try appendBytes(out, alloc, &zero);
                        try appendBytes(out, alloc, &@as(u32, @intCast(bits.items.len)));
                        try out.appendSlice(alloc, bits.items);
                    }
                }
                return;
            }
        } else |_| {}
    }
    if (try deflateAlloc(alloc, dict.items)) |c2| {
        defer alloc.free(c2);
        if (c2.len + 4 < dict.items.len) {
            const one: u8 = 1;
            try appendBytes(out, alloc, &one);
            try appendBytes(out, alloc, &@as(u32, @intCast(dict.items.len)));
            try appendBytes(out, alloc, &@as(u32, @intCast(c2.len)));
            try out.appendSlice(alloc, c2);
        } else {
            const zero: u8 = 0;
            try appendBytes(out, alloc, &zero);
            try appendBytes(out, alloc, &@as(u32, @intCast(dict.items.len)));
            try out.appendSlice(alloc, dict.items);
        }
    } else {
        const zero: u8 = 0;
        try appendBytes(out, alloc, &zero);
        try appendBytes(out, alloc, &@as(u32, @intCast(dict.items.len)));
        try out.appendSlice(alloc, dict.items);
    }
    const nblocks = (nrows + snapshot_block_rows - 1) / snapshot_block_rows;
    var bi: usize = 0;
    while (bi < nblocks) : (bi += 1) {
        const r0 = bi * snapshot_block_rows;
        const r1 = @min(r0 + snapshot_block_rows, nrows);
        const w: u8 = if (ndv <= 1) 0 else @intCast(32 - @clz(@as(u32, @intCast(ndv - 1))));
        var bits = std.ArrayList(u8).empty;
        defer bits.deinit(alloc);
        if (w > 0) {
            var acc: u64 = 0;
            var nbits: u32 = 0;
            for (ids[r0..r1]) |id| {
                acc |= @as(u64, id) << @intCast(nbits);
                nbits += w;
                while (nbits >= 8) {
                    try bits.append(alloc, @truncate(acc));
                    acc >>= 8;
                    nbits -= 8;
                }
            }
            if (nbits > 0) try bits.append(alloc, @truncate(acc));
        }
        try appendBytes(out, alloc, &@as(u32, @intCast(r1 - r0)));
        try appendBytes(out, alloc, &w);
        var used = false;
        if (try deflateAlloc(alloc, bits.items)) |c3| {
            defer alloc.free(c3);
            if (c3.len + 4 < bits.items.len) {
                const one: u8 = 1;
                try appendBytes(out, alloc, &one);
                try appendBytes(out, alloc, &@as(u32, @intCast(c3.len + 4)));
                try appendBytes(out, alloc, &@as(u32, @intCast(bits.items.len)));
                try out.appendSlice(alloc, c3);
                used = true;
            }
        }
        if (!used) {
            const zero: u8 = 0;
            try appendBytes(out, alloc, &zero);
            try appendBytes(out, alloc, &@as(u32, @intCast(bits.items.len)));
            try out.appendSlice(alloc, bits.items);
        }
    }
}

pub fn saveStringColumn(self: *Table, alloc: std.mem.Allocator, out: *std.ArrayList(u8), ci: usize) !void { if (std.c.getenv("ZHDB_DICT_HASH") != null) return self.saveStringColumnHash(alloc, out, ci); const sd = self.data[ci].strs; const nrows = self.nrows; const order = try alloc.alloc(u32, nrows);
defer alloc.free(order); for (order, 0..) |*o, i| o.* = @intCast(i); const Ctx = struct { sd: StrData, fn lessThan(c: @This(), x: u32, y: u32) bool { return std.mem.order(u8, c.sd.at(x), c.sd.at(y)) == .lt;
} }; if (std.c.getenv("ZHDB_SAVE_NOSORT") == null) std.mem.sort(u32, order, Ctx{ .sd = sd }, Ctx.lessThan); const ids = try alloc.alloc(u32, nrows); defer alloc.free(ids); var dict = std.ArrayList(u8).empty; defer dict.deinit(alloc);
var ndv: u32 = 0; var prev: []const u8 = ""; for (order) |ri| { const key = sd.at(ri); if (ndv == 0 or !std.mem.eql(u8, key, prev)) { var p2: usize = 0; const lim = @min(prev.len, key.len);
while (p2 < lim and prev[p2] == key[p2]) p2 += 1; try appendVarintLen(&dict, alloc, p2); try appendVarintLen(&dict, alloc, key.len - p2); try dict.appendSlice(alloc, key[p2..]); prev = key;
ndv += 1; } ids[ri] = ndv - 1; } try appendBytes(out, alloc, &ndv); try tryWriteDict(alloc, out, dict.items); const nblocks = (nrows + snapshot_block_rows - 1) / snapshot_block_rows;
var bi: usize = 0; while (bi < nblocks) : (bi += 1) { const r0 = bi * snapshot_block_rows; const r1 = @min(r0 + snapshot_block_rows, nrows); const rows = r1 - r0; const w: u8 = if (ndv <= 1) 0 else @intCast(32 - @clz(ndv - 1));
var bits = std.ArrayList(u8).empty; defer bits.deinit(alloc); if (w > 0) { var acc: u64 = 0; var nbits: u32 = 0; for (ids[r0..r1]) |id| { acc |= @as(u64, id) << @intCast(nbits); nbits += w;
while (nbits >= 8) { try bits.append(alloc, @truncate(acc)); acc >>= 8; nbits -= 8; } } if (nbits > 0) try bits.append(alloc, @truncate(acc)); } try appendBytes(out, alloc, &@as(u32, @intCast(rows)));
try appendBytes(out, alloc, &w);
const cb = try compressBlockBest(alloc, bits.items);
defer if (cb.buf) |b| alloc.free(b);
if (cb.buf) |b| {
    try appendBytes(out, alloc, &cb.tag);
    try appendBytes(out, alloc, &@as(u32, @intCast(b.len + 4)));
    try appendBytes(out, alloc, &@as(u32, @intCast(bits.items.len)));
    try out.appendSlice(alloc, b);
} else {
    const zero: u8 = 0;
    try appendBytes(out, alloc, &zero);
    try appendBytes(out, alloc, &@as(u32, @intCast(bits.items.len)));
    try out.appendSlice(alloc, bits.items);
} } } 
const IntDictPlan = struct {
    vals: []i64,
    map: std.AutoHashMap(i64, u32),
    w: u8,
};

fn buildIntDict(self: *Table, alloc: std.mem.Allocator, ci: usize) !?IntDictPlan {
    const n = self.nrows;
    if (n == 0) return null;
    const d0 = self.data[ci];
    var mn: i64 = d0.intAt(0);
    var mx: i64 = mn;
    for (0..n) |ri| {
        const v = d0.intAt(ri);
        mn = @min(mn, v);
        mx = @max(mx, v);
    }
    const du: u64 = @as(u64, @bitCast(mx)) -% @as(u64, @bitCast(mn));
    const width: u8 = if (du == 0) 0 else @intCast(64 - @clz(du));
    if (width == 0) return null;
    if (width <= 28) {
        var smap = std.AutoHashMap(i64, void).init(alloc);
        defer smap.deinit();
        const step: usize = @max(n / 4096, 1);
        var si: usize = 0;
        while (si < n) : (si += step) {
            smap.put(d0.intAt(si), {}) catch return null;
            if (smap.count() > 4096) return null;
        }
    }
    var map = std.AutoHashMap(i64, u32).init(alloc);
    var vals = std.ArrayList(i64).empty;
    const cap = n * 3 / 5;
    var ok = true;
    for (0..n) |ri| {
        const v = d0.intAt(ri);
        const gop = map.getOrPut(v) catch {
            ok = false;
            break;
        };
        if (!gop.found_existing) {
            if (vals.items.len >= cap) {
                ok = false;
                break;
            }
            gop.value_ptr.* = @intCast(vals.items.len);
            vals.append(alloc, v) catch {
                ok = false;
                break;
            };
        }
    }
    if (!ok) {
        map.deinit();
        vals.deinit(alloc);
        return null;
    }
    const ndv = vals.items.len;
    const w: u8 = if (ndv <= 1) 0 else @intCast(32 - @clz(@as(u32, @intCast(ndv - 1))));
    const new_bytes: usize = ndv * 8 + (n * @as(usize, w) + 7) / 8 + 64;
    const old_bytes: usize = (n * @as(usize, width) + 7) / 8;
    if (new_bytes >= old_bytes) {
        map.deinit();
        vals.deinit(alloc);
        return null;
    }
    return .{ .vals = try vals.toOwnedSlice(alloc), .map = map, .w = w };
}

fn saveIntDictColumn(self: *Table, alloc: std.mem.Allocator, out: *std.ArrayList(u8), ci: usize, nblocks: usize) !bool {
    if (std.c.getenv("ZHDB_NO_INTDICT") != null) return false;
    var plan = (try buildIntDict(self, alloc, ci)) orelse return false;
    defer alloc.free(plan.vals);
    defer plan.map.deinit();
    const n = self.nrows;
    const ndv = plan.vals.len;
    const flag: u32 = @as(u32, @intCast(nblocks)) | 0x8000_0000;
    try appendBytes(out, alloc, &flag);
    try appendBytes(out, alloc, &@as(u32, @intCast(ndv)));
    try out.appendSlice(alloc, std.mem.sliceAsBytes(plan.vals));
    const d = self.data[ci];
    var b: usize = 0;
    while (b < nblocks) : (b += 1) {
        const r0 = b * snapshot_block_rows;
        const r1 = @min(r0 + snapshot_block_rows, n);
        const rows = r1 - r0;
        var mn = d.intAt(r0);
        var mx = mn;
        var bits = std.ArrayList(u8).empty;
        defer bits.deinit(alloc);
        try bits.ensureTotalCapacity(alloc, (rows * @as(usize, plan.w) + 7) / 8 + 1);
        var acc: u64 = 0;
        var nbits: u32 = 0;
        for (r0..r1) |ri| {
            const v = d.intAt(ri);
            mn = @min(mn, v);
            mx = @max(mx, v);
            const id = plan.map.get(v).?;
            acc |= @as(u64, id) << @intCast(nbits);
            nbits += plan.w;
            while (nbits >= 8) {
                try bits.append(alloc, @truncate(acc));
                acc >>= 8;
                nbits -= 8;
            }
        }
        if (nbits > 0) try bits.append(alloc, @truncate(acc));
        try appendBytes(out, alloc, &@as(u32, @intCast(rows)));
        try appendBytes(out, alloc, &mn);
        try appendBytes(out, alloc, &mx);
        const cb = try compressBlockBest(alloc, bits.items);
        defer if (cb.buf) |zb| alloc.free(zb);
        if (cb.buf) |zb| {
            const e: u8 = if (cb.tag == 3) 252 else 253;
            try appendBytes(out, alloc, &e);
            try appendBytes(out, alloc, &@as(u32, @intCast(zb.len + 4)));
            try appendBytes(out, alloc, &@as(u32, @intCast(bits.items.len)));
            try out.appendSlice(alloc, zb);
        } else {
            const e: u8 = 251;
            try appendBytes(out, alloc, &e);
            try appendBytes(out, alloc, &@as(u32, @intCast(bits.items.len)));
            try out.appendSlice(alloc, bits.items);
        }
    }
    return true;
}

fn encodeColumnBuf(self: *Table, alloc: std.mem.Allocator, ci: usize, out: *std.ArrayList(u8)) !void {
 const nblocks = (self.nrows + snapshot_block_rows - 1) / snapshot_block_rows;
 if (self.cols[ci].kind == .int) { if (try self.saveIntDictColumn(alloc, out, ci, nblocks)) return; }
 try appendBytes(out, alloc, &@as(u32, @intCast(nblocks)));
if (self.cols[ci].kind == .str) { const one: u8 = 1; try appendBytes(out, alloc, &one); try self.saveStringColumn(alloc, out, ci); return; } var b: usize = 0; while (b < nblocks) : (b += 1) {
const r0 = b * snapshot_block_rows; const r1 = @min(r0 + snapshot_block_rows, self.nrows); const rows = r1 - r0; var mn: i64 = 0; var mx: i64 = 0; var data = std.ArrayList(u8).empty; defer data.deinit(alloc);
var enc: u8 = 0; switch (self.data[ci]) { .ints, .ints8, .ints16, .ints32 => { mn = self.data[ci].intAt(r0); mx = mn; for (r0..r1) |ri2| { const v = self.data[ci].intAt(ri2); mn = @min(mn, v);
mx = @max(mx, v); } const du: u64 = @as(u64, @bitCast(mx)) -% @as(u64, @bitCast(mn)); const w: u8 = if (du == 0) 0 else @intCast(64 - @clz(du)); if (w <= 32) { enc = if (w == 0) 64 else w;
if (w > 0) { var acc: u64 = 0; var nbits: u32 = 0; for (r0..r1) |ri2| { const v = self.data[ci].intAt(ri2); const d: u64 = @as(u64, @bitCast(v)) -% @as(u64, @bitCast(mn)); acc |= d << @intCast(nbits); nbits += w;
while (nbits >= 8) { try data.append(alloc, @truncate(acc)); acc >>= 8; nbits -= 8; } } if (nbits > 0) try data.append(alloc, @truncate(acc)); } } else { enc = 0; const tmp = try alloc.alloc(i64, r1 - r0);
defer alloc.free(tmp); for (r0..r1, 0..) |ri2, k2| tmp[k2] = self.data[ci].intAt(ri2); try data.appendSlice(alloc, std.mem.sliceAsBytes(tmp)); } }, .floats => |a| { try data.appendSlice(alloc, std.mem.sliceAsBytes(a[r0..r1]));
}, .strs => |sd| { var block = std.ArrayList(u8).empty; defer block.deinit(alloc); try appendBytes(&data, alloc, &@as(u32, 0)); var i: usize = r0; while (i < r1) : (i += 1) { try block.appendSlice(alloc, sd.at(i));
try appendBytes(&data, alloc, &@as(u32, @intCast(block.items.len))); } try data.appendSlice(alloc, block.items); if (std.c.getenv("ZHDB_NO_BLKCOMP") == null) { if (lz4.compress(alloc, data.items)) |comp| {
defer alloc.free(comp); var roundtrip_ok = false; if (alloc.alloc(u8, data.items.len)) |chk| { defer alloc.free(chk); if (lz4.decompress(chk, comp)) |_| { roundtrip_ok = std.mem.eql(u8, chk, data.items);
if (!roundtrip_ok) std.debug.print("[blkcomp] mismatch (raw={d} comp={d})\n", .{ data.items.len, comp.len }); } else |e| { std.debug.print("[blkcomp] decode failed: {s} (raw={d} comp={d})\n", .{ @errorName(e), data.items.len, comp.len });
} } else |_| {} if (roundtrip_ok and comp.len + 4 < data.items.len) { var payload = try alloc.alloc(u8, comp.len + 4); defer alloc.free(payload); std.mem.writeInt(u32, payload[0..4], @intCast(data.items.len), .little);
@memcpy(payload[4..], comp); data.clearRetainingCapacity(); try data.appendSlice(alloc, payload); enc = 200; } } else |_| {} } }, } try appendBytes(out, alloc, &@as(u32, @intCast(rows)));
try appendBytes(out, alloc, &mn); try appendBytes(out, alloc, &mx); try appendBytes(out, alloc, &enc); try appendBytes(out, alloc, &@as(u32, @intCast(data.items.len))); try out.appendSlice(alloc, data.items);
}
}


pub fn encodeIntBlockInto(col: Data, r0: usize, r1: usize, alloc: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
    var mn: i64 = 0;
    var mx: i64 = 0;
    var data = std.ArrayList(u8).empty;
    defer data.deinit(alloc);
    var enc: u8 = 0;
    switch (col) {
        .ints, .ints8, .ints16, .ints32 => {
            mn = col.intAt(r0);
            mx = mn;
            for (r0..r1) |ri| {
                const v = col.intAt(ri);
                mn = @min(mn, v);
                mx = @max(mx, v);
            }
            const du: u64 = @as(u64, @bitCast(mx)) -% @as(u64, @bitCast(mn));
            const w: u8 = if (du == 0) 0 else @intCast(64 - @clz(du));
            if (w <= 32) {
                enc = if (w == 0) 64 else w;
                if (w > 0) {
                    var acc: u64 = 0;
                    var nbits: u32 = 0;
                    for (r0..r1) |ri| {
                        const v = col.intAt(ri);
                        const d: u64 = @as(u64, @bitCast(v)) -% @as(u64, @bitCast(mn));
                        acc |= d << @intCast(nbits);
                        nbits += w;
                        while (nbits >= 8) {
                            try data.append(alloc, @truncate(acc));
                            acc >>= 8;
                            nbits -= 8;
                        }
                    }
                    if (nbits > 0) try data.append(alloc, @truncate(acc));
                }
            } else {
                enc = 0;
                const tmp = try alloc.alloc(i64, r1 - r0);
                defer alloc.free(tmp);
                for (r0..r1, 0..) |ri, k| tmp[k] = col.intAt(ri);
                try data.appendSlice(alloc, std.mem.sliceAsBytes(tmp));
            }
        },
        .floats => |a| {
            try data.appendSlice(alloc, std.mem.sliceAsBytes(a[r0..r1]));
        },
        .strs => return error.BadSnapshot,
    }
    try appendBytes(out, alloc, &@as(u32, @intCast(r1 - r0)));
    try appendBytes(out, alloc, &mn);
    try appendBytes(out, alloc, &mx);
    try appendBytes(out, alloc, &enc);
    try appendBytes(out, alloc, &@as(u32, @intCast(data.items.len)));
    try out.appendSlice(alloc, data.items);
}

pub fn encodeStrIdBlockInto(ids: []const u32, w: u8, alloc: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
    var bits = std.ArrayList(u8).empty;
    defer bits.deinit(alloc);
    if (w > 0) {
        var acc: u64 = 0;
        var nbits: u32 = 0;
        for (ids) |id| {
            acc |= @as(u64, id) << @intCast(nbits);
            nbits += w;
            while (nbits >= 8) {
                try bits.append(alloc, @truncate(acc));
                acc >>= 8;
                nbits -= 8;
            }
        }
        if (nbits > 0) try bits.append(alloc, @truncate(acc));
    }
    try appendBytes(out, alloc, &@as(u32, @intCast(ids.len)));
    try appendBytes(out, alloc, &w);
    var used = false;
    if (std.c.getenv("ZHDB_NO_BLKCOMP") == null) {
        if (try deflateAlloc(alloc, bits.items)) |c| {
            defer alloc.free(c);
            if (c.len + 4 < bits.items.len) {
                const one: u8 = 1;
                try appendBytes(out, alloc, &one);
                try appendBytes(out, alloc, &@as(u32, @intCast(c.len + 4)));
                try appendBytes(out, alloc, &@as(u32, @intCast(bits.items.len)));
                try out.appendSlice(alloc, c);
                used = true;
            }
        }
    }
    if (!used) {
        const zero: u8 = 0;
        try appendBytes(out, alloc, &zero);
        try appendBytes(out, alloc, &@as(u32, @intCast(bits.items.len)));
        try out.appendSlice(alloc, bits.items);
    }
}

fn encodeStringDictFast(sd: StrData, alloc: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
    const ndv = sd.offsets.len - 1;
    var dict = std.ArrayList(u8).empty;
    defer dict.deinit(alloc);
    var prev: []const u8 = "";
    for (0..ndv) |id| {
        const key = sd.bytes[sd.offsets[id]..sd.offsets[id + 1]];
        var p2: usize = 0;
        const lim = @min(prev.len, key.len);
        while (p2 < lim and prev[p2] == key[p2]) p2 += 1;
        try appendVarintLen(&dict, alloc, p2);
        try appendVarintLen(&dict, alloc, key.len - p2);
        try dict.appendSlice(alloc, key[p2..]);
        prev = key;
    }
    try appendBytes(out, alloc, &@as(u32, @intCast(ndv)));
    try tryWriteDict(alloc, out, dict.items);
}

const CompBest = struct { tag: u8 = 0, buf: ?[]u8 = null };

fn compressBlockBest(alloc: std.mem.Allocator, data: []const u8) !CompBest {
    var best: CompBest = .{};
    if (std.c.getenv("ZHDB_NO_BLKCOMP") != null) return best;
    if (try deflateAlloc(alloc, data)) |c| {
        if (c.len + 4 < data.len) best = .{ .tag = 1, .buf = c } else alloc.free(c);
    }
    if (try zstdCompressAlloc(alloc, data, zstdLevel())) |z| {
        if (z.len + 4 < data.len and (best.buf == null or z.len < best.buf.?.len)) {
            if (best.buf) |b| alloc.free(b);
            best = .{ .tag = 3, .buf = z };
        } else alloc.free(z);
    }
    return best;
}

fn tryWriteDict(alloc: std.mem.Allocator, out: *std.ArrayList(u8), dict: []const u8) !void {
    if (std.c.getenv("ZHDB_NO_DICTCOMP") != null) {
        const zero: u8 = 0;
        try appendBytes(out, alloc, &zero);
        try appendBytes(out, alloc, &@as(u32, @intCast(dict.len)));
        try out.appendSlice(alloc, dict);
        return;
    }
    var best: ?[]u8 = null;
    var best_tag: u8 = 0;
    defer if (best) |b| alloc.free(b);
    if (try deflateAlloc(alloc, dict)) |c| {
        if (c.len + 4 < dict.len) {
            best = c;
            best_tag = 1;
        } else alloc.free(c);
    }
    const lvl: c_int = blk: {
        if (std.c.getenv("ZHDB_ZSTD_LEVEL")) |x| break :blk std.fmt.parseInt(c_int, std.mem.span(x), 10) catch 22;
        break :blk 22;
    };
    if (try zstdCompressAlloc(alloc, dict, lvl)) |z| {
        if (z.len + 4 < dict.len and (best == null or z.len < best.?.len)) {
            if (best) |b| alloc.free(b);
            best = z;
            best_tag = 3;
        } else alloc.free(z);
    }
    if (best) |b| {
        try appendBytes(out, alloc, &best_tag);
        try appendBytes(out, alloc, &@as(u32, @intCast(dict.len)));
        try appendBytes(out, alloc, &@as(u32, @intCast(b.len)));
        try out.appendSlice(alloc, b);
        return;
    }
    const zero: u8 = 0;
    try appendBytes(out, alloc, &zero);
    try appendBytes(out, alloc, &@as(u32, @intCast(dict.len)));
    try out.appendSlice(alloc, dict);
}

const BlockEncW = struct {
    t: *Table,
    alloc: std.mem.Allocator,
    bufs: []std.ArrayList(u8),
    start: usize,
    stride: usize,
    str_ci: ?usize = null,
    ids: []const u32 = &.{},
    w: u8 = 0,
    num_ci: usize = 0,
    err: *std.atomic.Value(usize),
    fn run(we: *@This()) void {
        var bi = we.start;
        while (bi < we.bufs.len) : (bi += we.stride) {
            const r0 = bi * snapshot_block_rows;
            const r1 = @min(r0 + snapshot_block_rows, we.t.nrows);
            if (we.str_ci) |ci| {
                _ = ci;
                encodeStrIdBlockInto(we.ids[r0..r1], we.w, we.alloc, &we.bufs[bi]) catch |e| {
                    _ = we.err.cmpxchgStrong(0, @intFromError(e), .seq_cst, .seq_cst);
                    return;
                };
            } else {
                encodeIntBlockInto(we.t.data[we.num_ci], r0, r1, we.alloc, &we.bufs[bi]) catch |e| {
                    _ = we.err.cmpxchgStrong(0, @intFromError(e), .seq_cst, .seq_cst);
                    return;
                };
            }
        }
    }
};

pub fn compressDictForSave(alloc: std.mem.Allocator, dict: []const u8, out: *std.ArrayList(u8)) !void {
    try tryWriteDict(alloc, out, dict);
}

fn writeAllFile(file: std.Io.File, io: std.Io, bytes: []const u8) !void {
    try file.writeStreamingAll(io, bytes);
}

pub fn saveToFile(self: *Table, io: std.Io, file: std.Io.File, alloc: std.mem.Allocator, threads: usize) !void {
    const ncols = self.cols.len;
    const nrows = self.nrows;
    const nblocks = (nrows + snapshot_block_rows - 1) / snapshot_block_rows;
    const nt = @min(@max(threads, 1), @max(nblocks, 1));
    const bufs = try alloc.alloc(std.ArrayList(u8), @max(nblocks, 1));
    defer {
        for (bufs) |*b| b.deinit(alloc);
        alloc.free(bufs);
    }
    for (bufs) |*b| b.* = .empty;
    const err_code = try alloc.create(std.atomic.Value(usize));
    defer alloc.destroy(err_code);
    err_code.* = std.atomic.Value(usize).init(0);

    var hdr = std.ArrayList(u8).empty;
    defer hdr.deinit(alloc);
    try hdr.appendSlice(alloc, "ZDB1");
    try appendBytes(&hdr, alloc, &@as(u32, 9));
    try appendBytes(&hdr, alloc, &@as(u64, @intCast(nrows)));
    try appendBytes(&hdr, alloc, &@as(u32, @intCast(ncols)));
    for (self.cols, 0..) |c, ci| {
        try appendBytes(&hdr, alloc, &@as(u16, @intCast(c.name.len)));
        try hdr.appendSlice(alloc, c.name);
        const k: u8 = switch (c.kind) {
            .int => 0,
            .float => 1,
            .str => 2,
        };
        try appendBytes(&hdr, alloc, &k);
        const hn: u8 = if (ci_has_nulls(self, ci)) 1 else 0;
        try appendBytes(&hdr, alloc, &hn);
    }
    const words = (nrows + 7) / 8;
    for (0..ncols) |ci| {
        if (!ci_has_nulls(self, ci)) continue;
        try hdr.appendSlice(alloc, self.valid[ci].?[0..words]);
    }
    try writeAllFile(file, io, hdr.items);

    for (0..ncols) |ci| {
        const col_t0 = std.Io.Clock.now(.awake, io).nanoseconds;
        defer if (std.c.getenv("ZHDB_PROF") != null) {
            const dt = @as(f64, @floatFromInt(std.Io.Clock.now(.awake, io).nanoseconds - col_t0)) / 1e6;
            std.debug.print("  [prof] save col {d} {s}: {d:.1} ms\n", .{ ci, self.cols[ci].name, dt });
        };
        const is_str = self.cols[ci].kind == .str;
        var head = std.ArrayList(u8).empty;
        defer head.deinit(alloc);
        try appendBytes(&head, alloc, &@as(u32, @intCast(nblocks)));
        var ids: []const u32 = &.{};
        var w: u8 = 0;
        if (is_str) {
            const one: u8 = 1;
            try appendBytes(&head, alloc, &one);
            const sd = self.data[ci].strs;
            if (sd.dict_ids.len >= nrows and sd.offsets.len > 0) {
                try encodeStringDictFast(sd, alloc, &head);
                ids = sd.dict_ids;
            } else {
                return error.BadSnapshot;
            }
            const ndv = sd.offsets.len - 1;
            w = if (ndv <= 1) 0 else @intCast(32 - @clz(@as(u32, @intCast(ndv - 1))));
        }
        try writeAllFile(file, io, head.items);

        if (nblocks > 0) {
            const ws = try alloc.alloc(BlockEncW, nt);
            defer alloc.free(ws);
            const ths = try alloc.alloc(?std.Thread, nt);
            defer alloc.free(ths);
            for (0..nt) |ti| {
                ws[ti] = .{ .t = self, .alloc = alloc, .bufs = bufs, .start = ti, .stride = nt, .err = err_code, .str_ci = if (is_str) ci else null, .ids = ids, .w = w };
                ws[ti].num_ci = ci;
                ths[ti] = std.Thread.spawn(.{ .stack_size = 8 << 20 }, BlockEncW.run, .{&ws[ti]}) catch null;
                if (ths[ti] == null) ws[ti].run();
            }
            for (ths) |mth| if (mth) |th| th.join();
            const ec = err_code.load(.seq_cst);
            if (ec != 0) return @errorFromInt(@as(u16, @intCast(ec)));
            for (bufs[0..nblocks]) |*b| {
                if (b.items.len > 0) try writeAllFile(file, io, b.items);
                b.clearRetainingCapacity();
            }
        }
    }

    var tail = std.ArrayList(u8).empty;
    defer tail.deinit(alloc);
    if (self.tomb) |tb| {
        const one: u8 = 1;
        try appendBytes(&tail, alloc, &one);
        try appendBytes(&tail, alloc, &@as(u32, @intCast(words)));
        try tail.appendSlice(alloc, tb[0..words]);
    } else {
        const zero: u8 = 0;
        try appendBytes(&tail, alloc, &zero);
    }
    var nidx: u32 = 0;
    if (self.keyidx.len == self.cols.len) {
        for (self.keyidx) |k| {
            if (k != null) nidx += 1;
        }
    }
    try appendBytes(&tail, alloc, &nidx);
    if (nidx > 0) {
        for (self.keyidx, 0..) |maybe, ci2| {
            const idx = maybe orelse continue;
            try appendBytes(&tail, alloc, &@as(u32, @intCast(ci2)));
            if (idx.tree) |*tr| {
                var tb = std.ArrayList(u8).empty;
                defer tb.deinit(alloc);
                try tr.serialize(alloc, &tb);
                try tail.appendSlice(alloc, tb.items);
            } else return error.BadIndex;
        }
    }
    try writeAllFile(file, io, tail.items);
}

pub fn saveParallel(self: *Table, alloc: std.mem.Allocator, out: *std.ArrayList(u8), costs: ?WbCosts, threads: usize) !void {

try out.appendSlice(alloc, "ZDB1"); try appendBytes(out, alloc, &@as(u32, 9)); try appendBytes(out, alloc, &@as(u64, @intCast(self.nrows))); try appendBytes(out, alloc, &@as(u32, @intCast(self.cols.len)));
for (self.cols, 0..) |c, ci| { try appendBytes(out, alloc, &@as(u16, @intCast(c.name.len))); try out.appendSlice(alloc, c.name); const k: u8 = switch (c.kind) { .int => 0, .float => 1,
.str => 2, }; try appendBytes(out, alloc, &k); const has_nulls: u8 = if (ci_has_nulls(self, ci)) 1 else 0; try appendBytes(out, alloc, &has_nulls); } for (0..self.cols.len) |ci| {
if (!ci_has_nulls(self, ci)) continue; const words = (self.nrows + 7) / 8; const buf = try alloc.alloc(u8, words); defer alloc.free(buf); const flags = self.valid[ci].?; @memcpy(buf, flags[0..words]);
try out.appendSlice(alloc, buf); }     const bufs = try alloc.alloc(std.ArrayList(u8), self.cols.len);
    for (bufs) |*bf| bf.* = .empty;
    defer {
        for (bufs) |*bf| bf.deinit(alloc);
        alloc.free(bufs);
    }
    var err_code = std.atomic.Value(usize).init(0);
    const W = struct {
        t: *Table,
        alloc: std.mem.Allocator,
        bufs: []std.ArrayList(u8),
        start: usize,
        stride: usize,
        err: *std.atomic.Value(usize),
        fn run(w: *@This()) void {
            var ci = w.start;
            while (ci < w.bufs.len) : (ci += w.stride) {
                encodeColumnBuf(w.t, w.alloc, ci, &w.bufs[ci]) catch |e| {
                    _ = w.err.cmpxchgStrong(0, @intFromError(e), .seq_cst, .seq_cst);
                    return;
                };
            }
        }
    };
    const nt = @min(@max(threads, 1), self.cols.len);
    const ws = try alloc.alloc(W, nt);
    defer alloc.free(ws);
    const ths = try alloc.alloc(?std.Thread, nt);
    defer alloc.free(ths);
    for (0..nt) |ti| {
        ws[ti] = .{ .t = self, .alloc = alloc, .bufs = bufs, .start = ti, .stride = nt, .err = &err_code };
        ths[ti] = std.Thread.spawn(.{ .stack_size = 8 << 20 }, W.run, .{&ws[ti]}) catch null;
        if (ths[ti] == null) ws[ti].run();
    }
    for (ths) |maybe| if (maybe) |th| th.join();
    const ec = err_code.load(.seq_cst);
    if (ec != 0) return @errorFromInt(@as(u16, @intCast(ec)));
    for (bufs) |bf| try out.appendSlice(alloc, bf.items);
if (self.tomb) |tb| { try appendBytes(out, alloc, &@as(u8, 1)); const words = (self.nrows + 7) / 8; try appendBytes(out, alloc, &@as(u32, @intCast(words))); try out.appendSlice(alloc, tb[0..words]);
} else { try appendBytes(out, alloc, &@as(u8, 0)); } var nidx: u32 = 0; if (self.keyidx.len == self.cols.len) { for (self.keyidx) |k| { if (k != null) nidx += 1; } } try appendBytes(out, alloc, &nidx);
if (nidx > 0) { for (self.keyidx, 0..) |maybe, ci2| { const idx = maybe orelse continue; try appendBytes(out, alloc, &@as(u32, @intCast(ci2))); if (idx.tree) |*tr| { var tb = std.ArrayList(u8).empty; defer tb.deinit(alloc);
try tr.serialize(alloc, &tb); try out.appendSlice(alloc, tb.items); } else { return error.BadIndex; } } } if (costs) |c| { var tr: [trailer_len_v3]u8 = undefined; Table.encodeWbTrailer(c, &tr);
try out.appendSlice(alloc, &tr); } 
}
fn applyPermSlice(comptime T: type, alloc: std.mem.Allocator, a: []T, perm: []const u32) !void {
    const tmp = try alloc.alloc(T, a.len);
    defer alloc.free(tmp);
    for (perm, 0..) |src, dst| tmp[dst] = a[src];
    @memcpy(a, tmp);
}

fn prepareSaveRowOrder(self: *Table, alloc: std.mem.Allocator) !void {
    if (self.save_perm_ready) return;
    if (std.c.getenv("ZHDB_NO_REORDER") != null) return;
    const url_ci = self.find("URL") orelse return;
    if (url_ci >= self.data.len or self.data[url_ci] != .strs) return;
    const sd = self.data[url_ci].strs;
    if (sd.dict_ids.len < self.nrows or sd.row_ref != null) return;
    if (self.tomb != null) return;
    for (self.valid) |v| if (v != null) return;
    for (self.keyidx) |k| if (k != null) return;
    const n = self.nrows;
    const perm = try alloc.alloc(u32, n);
    defer alloc.free(perm);
    const ids = sd.dict_ids;
    var ids2: ?[]const u32 = null;
    if (self.find("Referer")) |rci| {
        if (rci < self.data.len and self.data[rci] == .strs) {
            const rs = self.data[rci].strs;
            if (rs.dict_ids.len >= n and rs.row_ref == null) ids2 = rs.dict_ids;
        }
    }
    var b: usize = 0;
    while (b < n) : (b += snapshot_block_rows) {
        const r0 = b;
        const r1 = @min(b + snapshot_block_rows, n);
        for (perm[r0..r1], 0..) |*v, k| v.* = @intCast(r0 + k);
        const Ctx = struct {
            ids: []const u32,
            ids2: ?[]const u32,
            fn less(c: @This(), x: u32, y: u32) bool {
                const a = c.ids[x];
                const bb = c.ids[y];
                if (a != bb) return a < bb;
                if (c.ids2) |sec| {
                    const a2 = sec[x];
                    const b2 = sec[y];
                    if (a2 != b2) return a2 < b2;
                }
                return x < y;
            }
        };
        std.mem.sort(u32, perm[r0..r1], Ctx{ .ids = ids, .ids2 = ids2 }, Ctx.less);
    }
    const inv = try alloc.alloc(u32, n);
    defer alloc.free(inv);
    for (perm, 0..) |src, dst| inv[src] = @intCast(dst);

    for (self.data, self.cols, 0..) |*d, c, ci| {
        switch (d.*) {
            .ints => |a| try applyPermSlice(i64, alloc, a, perm),
            .ints8 => |a| try applyPermSlice(i8, alloc, a, perm),
            .ints16 => |a| try applyPermSlice(i16, alloc, a, perm),
            .ints32 => |a| try applyPermSlice(i32, alloc, a, perm),
            .floats => |a| try applyPermSlice(f64, alloc, a, perm),
            .strs => |*st| {
                if (st.dict_ids.len >= n) try applyPermSlice(u32, alloc, @constCast(st.dict_ids), perm);
            },
        }
        if (ci < self.enc.len) {
            if (self.enc[ci]) |*e| {
                const aliases_dict = c.kind == .str and d.* == .strs and e.ids.ptr == d.strs.dict_ids.ptr;
                if (e.ids.len == n and !aliases_dict) try applyPermSlice(u32, alloc, @constCast(e.ids), perm);
                for (e.first) |*f| {
                    if (f.* != std.math.maxInt(u32) and f.* < n) f.* = inv[f.*];
                }
            }
        }
    }
    for (self.like_cache.items) |e| {
        self.heap.free(e.lit);
        self.heap.free(e.rows);
    }
    self.like_cache.clearRetainingCapacity();
    self.like_cache_valid = false;
    self.save_perm_ready = true;
}

pub fn saveWithCosts(self: *Table, alloc: std.mem.Allocator, out: *std.ArrayList(u8), costs: ?WbCosts) !void {
try self.prepareSaveRowOrder(alloc);
if (std.c.getenv("ZHDB_SAVE_PAR") != null) { const n = std.fmt.parseInt(usize, std.mem.span(std.c.getenv("ZHDB_SAVE_PAR").?), 10) catch 8; return self.saveParallel(alloc, out, costs, n); }
try out.appendSlice(alloc, "ZDB1"); try appendBytes(out, alloc, &@as(u32, 9)); try appendBytes(out, alloc, &@as(u64, @intCast(self.nrows))); try appendBytes(out, alloc, &@as(u32, @intCast(self.cols.len)));
for (self.cols, 0..) |c, ci| { try appendBytes(out, alloc, &@as(u16, @intCast(c.name.len))); try out.appendSlice(alloc, c.name); const k: u8 = switch (c.kind) { .int => 0, .float => 1,
.str => 2, }; try appendBytes(out, alloc, &k); const has_nulls: u8 = if (ci_has_nulls(self, ci)) 1 else 0; try appendBytes(out, alloc, &has_nulls); } for (0..self.cols.len) |ci| {
if (!ci_has_nulls(self, ci)) continue; const words = (self.nrows + 7) / 8; const buf = try alloc.alloc(u8, words); defer alloc.free(buf); const flags = self.valid[ci].?; @memcpy(buf, flags[0..words]);
try out.appendSlice(alloc, buf); } var ci: usize = 0; while (ci < self.cols.len) : (ci += 1) { const nblocks = (self.nrows + snapshot_block_rows - 1) / snapshot_block_rows; if (self.cols[ci].kind == .int) { if (try self.saveIntDictColumn(alloc, out, ci, nblocks)) continue; } try appendBytes(out, alloc, &@as(u32, @intCast(nblocks)));
if (self.cols[ci].kind == .str) { const one: u8 = 1; try appendBytes(out, alloc, &one); try self.saveStringColumn(alloc, out, ci); continue; } var b: usize = 0; while (b < nblocks) : (b += 1) {
const r0 = b * snapshot_block_rows; const r1 = @min(r0 + snapshot_block_rows, self.nrows); const rows = r1 - r0; var mn: i64 = 0; var mx: i64 = 0; var data = std.ArrayList(u8).empty; defer data.deinit(alloc);
var enc: u8 = 0; switch (self.data[ci]) { .ints, .ints8, .ints16, .ints32 => { mn = self.data[ci].intAt(r0); mx = mn; for (r0..r1) |ri2| { const v = self.data[ci].intAt(ri2); mn = @min(mn, v);
mx = @max(mx, v); } const du: u64 = @as(u64, @bitCast(mx)) -% @as(u64, @bitCast(mn)); const w: u8 = if (du == 0) 0 else @intCast(64 - @clz(du)); if (w <= 32) { enc = if (w == 0) 64 else w;
if (w > 0) { var acc: u64 = 0; var nbits: u32 = 0; for (r0..r1) |ri2| { const v = self.data[ci].intAt(ri2); const d: u64 = @as(u64, @bitCast(v)) -% @as(u64, @bitCast(mn)); acc |= d << @intCast(nbits); nbits += w;
while (nbits >= 8) { try data.append(alloc, @truncate(acc)); acc >>= 8; nbits -= 8; } } if (nbits > 0) try data.append(alloc, @truncate(acc)); } } else { enc = 0; const tmp = try alloc.alloc(i64, r1 - r0);
defer alloc.free(tmp); for (r0..r1, 0..) |ri2, k2| tmp[k2] = self.data[ci].intAt(ri2); try data.appendSlice(alloc, std.mem.sliceAsBytes(tmp)); } }, .floats => |a| { try data.appendSlice(alloc, std.mem.sliceAsBytes(a[r0..r1]));
}, .strs => |sd| { var block = std.ArrayList(u8).empty; defer block.deinit(alloc); try appendBytes(&data, alloc, &@as(u32, 0)); var i: usize = r0; while (i < r1) : (i += 1) { try block.appendSlice(alloc, sd.at(i));
try appendBytes(&data, alloc, &@as(u32, @intCast(block.items.len))); } try data.appendSlice(alloc, block.items); if (std.c.getenv("ZHDB_NO_BLKCOMP") == null) { if (lz4.compress(alloc, data.items)) |comp| {
defer alloc.free(comp); var roundtrip_ok = false; if (alloc.alloc(u8, data.items.len)) |chk| { defer alloc.free(chk); if (lz4.decompress(chk, comp)) |_| { roundtrip_ok = std.mem.eql(u8, chk, data.items);
if (!roundtrip_ok) std.debug.print("[blkcomp] mismatch (raw={d} comp={d})\n", .{ data.items.len, comp.len }); } else |e| { std.debug.print("[blkcomp] decode failed: {s} (raw={d} comp={d})\n", .{ @errorName(e), data.items.len, comp.len });
} } else |_| {} if (roundtrip_ok and comp.len + 4 < data.items.len) { var payload = try alloc.alloc(u8, comp.len + 4); defer alloc.free(payload); std.mem.writeInt(u32, payload[0..4], @intCast(data.items.len), .little);
@memcpy(payload[4..], comp); data.clearRetainingCapacity(); try data.appendSlice(alloc, payload); enc = 200; } } else |_| {} } }, } try appendBytes(out, alloc, &@as(u32, @intCast(rows)));
try appendBytes(out, alloc, &mn); try appendBytes(out, alloc, &mx); try appendBytes(out, alloc, &enc); try appendBytes(out, alloc, &@as(u32, @intCast(data.items.len))); try out.appendSlice(alloc, data.items);
} } if (self.tomb) |tb| { try appendBytes(out, alloc, &@as(u8, 1)); const words = (self.nrows + 7) / 8; try appendBytes(out, alloc, &@as(u32, @intCast(words))); try out.appendSlice(alloc, tb[0..words]);
} else { try appendBytes(out, alloc, &@as(u8, 0)); } var nidx: u32 = 0; if (self.keyidx.len == self.cols.len) { for (self.keyidx) |k| { if (k != null) nidx += 1; } } try appendBytes(out, alloc, &nidx);
if (nidx > 0) { for (self.keyidx, 0..) |maybe, ci2| { const idx = maybe orelse continue; try appendBytes(out, alloc, &@as(u32, @intCast(ci2))); if (idx.tree) |*tr| { var tb = std.ArrayList(u8).empty; defer tb.deinit(alloc);
try tr.serialize(alloc, &tb); try out.appendSlice(alloc, tb.items); } else { return error.BadIndex; } } } if (costs) |c| { var tr: [trailer_len_v3]u8 = undefined; Table.encodeWbTrailer(c, &tr);
try out.appendSlice(alloc, &tr); } } pub fn loadBytes(gpa: std.mem.Allocator, bytes: []const u8) !*Table { return loadBytesEx(gpa, bytes, false, null, null, null, null); }
pub fn loadBytesKeep(gpa: std.mem.Allocator, bytes: []const u8, keep: []const bool) !*Table { return loadBytesEx(gpa, bytes, true, null, null, keep, null); }
pub fn loadBytesKeepIds(gpa: std.mem.Allocator, bytes: []const u8, keep: []const bool, ids_only: []const bool) !*Table { return loadBytesEx(gpa, bytes, true, null, null, keep, ids_only); }

pub fn loadBytesDropping(gpa: std.mem.Allocator, bytes: []const u8) !*Table { return loadBytesEx(gpa, bytes, true, null, null, null, null); }

pub fn loadBytesDroppingCb(gpa: std.mem.Allocator, bytes: []const u8, ctx: ?*anyopaque, drop_fn: ?*const fn (?*anyopaque) void) !*Table { return loadBytesEx(gpa, bytes, true, ctx, drop_fn, null, null); }

fn loadBytesEx(gpa: std.mem.Allocator, bytes: []const u8, drop_pages: bool, page_ctx: ?*anyopaque, page_fn: ?*const fn (?*anyopaque) void, keep: ?[]const bool, ids_only: ?[]const bool) !*Table {
const Drop = struct {
    on: bool,
    base: []const u8,
    dropped: usize = 0,
    fn to(self: *@This(), pos: usize) void {
        if (!self.on) return;
        const page = std.heap.page_size_min;
        var end = pos & ~(page - 1);
        const start = (self.dropped + page - 1) & ~(page - 1);
        if (end <= start) return;
        if (end > self.base.len) end = self.base.len & ~(page - 1);
        if (end <= start) return;
        const ptr: [*]align(page) u8 = @alignCast(@constCast(self.base.ptr + start));
        std.posix.madvise(ptr, end - start, std.posix.MADV.DONTNEED) catch {};
        self.dropped = end;
    }
};
const tmp_alloc = std.heap.page_allocator;
var dropper = Drop{ .on = drop_pages and comptime builtin.os.tag == .linux, .base = bytes };
var pos: usize = 0; if (bytes.len < 4 or !std.mem.eql(u8, bytes[0..4], "ZDB1")) return error.BadSnapshot;
pos = 4; const rd = struct { fn u32at(b: []const u8, p: *usize) !u32 { if (p.* + 4 > b.len) return error.BadSnapshot; const v = std.mem.readInt(u32, b[p.*..][0..4], .little); p.* += 4;
return v; } fn u64at(b: []const u8, p: *usize) !u64 { if (p.* + 8 > b.len) return error.BadSnapshot; const v = std.mem.readInt(u64, b[p.*..][0..8], .little); p.* += 8; return v; }
}; const version = try rd.u32at(bytes, &pos); const nrows: usize = @intCast(try rd.u64at(bytes, &pos)); const ncols: usize = @intCast(try rd.u32at(bytes, &pos)); const t = try gpa.create(Table); errdefer gpa.destroy(t);
t.* = .{ .nrows = nrows, .cols = &.{}, .data = &.{}, .enc = &.{}, .stats = &.{}, .arena = ChunkArena.init(gpa), .heap = gpa, .page_drop_ctx = page_ctx, .page_drop_fn = page_fn, }; const a = t.arena.allocator(); t.cols = try a.alloc(Column, ncols);
t.data = try a.alloc(Data, ncols); t.enc = try a.alloc(?Encoding, ncols); t.stats = try a.alloc(?[]BlockStat, ncols); @memset(t.enc, null); @memset(t.stats, null); t.dict_ndv = try a.alloc(u32, ncols); @memset(t.dict_ndv, 0); var has_nulls = try a.alloc(bool, ncols); @memset(has_nulls, false);
t.valid = try a.alloc(?[]u8, ncols); @memset(t.valid, null); for (0..ncols) |ci| { if (pos + 2 > bytes.len) return error.BadSnapshot; const nlen = std.mem.readInt(u16, bytes[pos..][0..2], .little); pos += 2;
if (pos + nlen + 1 > bytes.len) return error.BadSnapshot; const name = try a.dupe(u8, bytes[pos .. pos + nlen]); pos += nlen; const k = bytes[pos]; pos += 1; t.cols[ci] = .{ .name = name, .kind = switch (k) {
0 => .int, 1 => .float, else => .str, } }; if (version >= 2) { if (pos >= bytes.len) return error.BadSnapshot; has_nulls[ci] = bytes[pos] != 0; pos += 1; } } for (0..ncols) |ci| {
if (!has_nulls[ci]) continue; const words = (nrows + 7) / 8; if (pos + words > bytes.len) return error.BadSnapshot; const flags = try a.alloc(u8, words); @memcpy(flags, bytes[pos .. pos + words]); pos += words;
t.valid[ci] = flags; } col_loop: for (0..ncols) |ci| {
    defer dropper.to(pos);
    defer if (std.c.getenv("ZHDB_MEMLOG") != null) std.debug.print("  [meml] col{d} {s} rss={d}\n", .{ ci, t.cols[ci].name, rssMb() });
    t.releaseSpillMaps();
    const nblocks_word = try rd.u32at(bytes, &pos); const int_dict_mode = (nblocks_word & 0x8000_0000) != 0; const nblocks: usize = @intCast(nblocks_word & 0x7FFFFFFF); switch (t.cols[ci].kind) { .int => {
    if (keep) |kp| {
        if (!kp[ci]) {
            var sp = pos;
            if (int_dict_mode) {
                const ndv2: usize = @intCast(try rd.u32at(bytes, &sp));
                if (sp + ndv2 * 8 > bytes.len) return error.BadSnapshot;
                sp += ndv2 * 8;
            }
            for (0..nblocks) |_| {
                _ = try rd.u32at(bytes, &sp);
                _ = try rd.u64at(bytes, &sp);
                _ = try rd.u64at(bytes, &sp);
                if (version >= 3) {
                    if (sp >= bytes.len) return error.BadSnapshot;
                    sp += 1;
                }
                const dl: usize = @intCast(try rd.u32at(bytes, &sp));
                if (sp + dl > bytes.len) return error.BadSnapshot;
                sp += dl;
            }
            pos = sp;
            t.data[ci] = .{ .ints = try a.alloc(i64, 0) };
            t.stats[ci] = null;
            continue :col_loop;
        }
    }
    var dict_vals: []const i64 = &.{};
    var dict_w: u8 = 0;
    if (int_dict_mode) {
        const ndv: usize = @intCast(try rd.u32at(bytes, &pos));
        if (pos + ndv * 8 > bytes.len) return error.BadSnapshot;
        const dv = try a.alloc(i64, ndv);
        @memcpy(std.mem.sliceAsBytes(dv), bytes[pos .. pos + ndv * 8]);
        pos += ndv * 8;
        dict_vals = dv;
        dict_w = if (ndv <= 1) 0 else @intCast(32 - @clz(@as(u32, @intCast(ndv - 1))));
        t.dict_ndv[ci] = @intCast(@min(ndv, std.math.maxInt(u32)));
    }
    const gb = (nrows + 8191) / 8192;
    const gstats = try a.alloc(BlockStat, @max(gb, 1));
    for (gstats) |*b| b.* = .{ .min = std.math.maxInt(i64), .max = std.math.minInt(i64) };
    var scan = pos;
    var lo: i64 = std.math.maxInt(i64);
    var hi: i64 = std.math.minInt(i64);
    for (0..nblocks) |_| {
        _ = try rd.u32at(bytes, &scan);
        const smn: i64 = @bitCast(try rd.u64at(bytes, &scan));
        const smx: i64 = @bitCast(try rd.u64at(bytes, &scan));
        lo = @min(lo, smn);
        hi = @max(hi, smx);
        if (version >= 3) {
            if (scan >= bytes.len) return error.BadSnapshot;
            scan += 1;
        }
        const sdl: usize = @intCast(try rd.u32at(bytes, &scan));
        if (scan + sdl > bytes.len) return error.BadSnapshot;
        scan += sdl;
    }
    if (lo > hi) {
        lo = 0;
        hi = 0;
    }
    var kind: u8 = 0;
    if (lo >= std.math.minInt(i8) and hi <= std.math.maxInt(i8)) {
        kind = 1;
    } else if (lo >= std.math.minInt(i16) and hi <= std.math.maxInt(i16)) {
        kind = 2;
    } else if (lo >= std.math.minInt(i32) and hi <= std.math.maxInt(i32)) {
        kind = 3;
    }
    const arr8: ?[]i8 = if (kind == 1) try a.alloc(i8, nrows) else null;
    const arr16: ?[]i16 = if (kind == 2) try a.alloc(i16, nrows) else null;
    const arr32: ?[]i32 = if (kind == 3) try a.alloc(i32, nrows) else null;
    const arr64: ?[]i64 = if (kind == 0) try a.alloc(i64, nrows) else null;
    var tmp = try gpa.alloc(i64, 8192);
    defer gpa.free(tmp);
    var r: usize = 0;
    var dec = std.ArrayList(u8).empty;
    defer dec.deinit(gpa);
    for (0..nblocks) |_| {
        const rows: usize = @intCast(try rd.u32at(bytes, &pos));
        const mn: i64 = @bitCast(try rd.u64at(bytes, &pos));
        const mx: i64 = @bitCast(try rd.u64at(bytes, &pos));
        if (gb > 0) {
            const g0 = r / 8192;
            const g1 = (r + rows - 1) / 8192;
            var gg = g0;
            while (gg <= g1 and gg < gb) : (gg += 1) {
                const e = &gstats[gg];
                e.min = @min(e.min, mn);
                e.max = @max(e.max, mx);
            }
        }
        var enc: u8 = 0;
        if (version >= 3) {
            if (pos >= bytes.len) return error.BadSnapshot;
            enc = bytes[pos];
            pos += 1;
        }
        const dlen: usize = @intCast(try rd.u32at(bytes, &pos));
        if (pos + dlen > bytes.len) return error.BadSnapshot;
        const src = bytes[pos .. pos + dlen];
        pos += dlen;
        if (rows > tmp.len) {
            tmp_alloc.free(tmp);
            tmp = try tmp_alloc.alloc(i64, rows);
        }
        const tv = tmp[0..rows];
        if (enc == 200) {
            if (src.len < 4) return error.BadSnapshot;
            const ulen: usize = @intCast(std.mem.readInt(u32, src[0..4], .little));
            if (dec.items.len < ulen) try dec.resize(tmp_alloc, ulen);
            try lz4.decompress(dec.items[0..ulen], src[4..]);
            if (ulen < rows * 8) return error.BadSnapshot;
            @memcpy(std.mem.sliceAsBytes(tv), dec.items[0 .. rows * 8]);
        } else if (enc == 0) {
            if (src.len < rows * 8) return error.BadSnapshot;
            @memcpy(std.mem.sliceAsBytes(tv), src[0 .. rows * 8]);
        } else if (enc == 64) {
            for (tv) |*v| v.* = mn;
        } else if (enc == 251 or enc == 252 or enc == 253) {
            if (dict_vals.len == 0 and dict_w != 0) return error.BadSnapshot;
            var ibits = src;
            if (enc == 252 or enc == 253) {
                if (src.len < 4) return error.BadSnapshot;
                const ul: usize = @intCast(std.mem.readInt(u32, src[0..4], .little));
                if (dec.items.len < ul) try dec.resize(gpa, ul);
                if (enc == 252) {
                    try zstdDecompressInto(dec.items[0..ul], src[4..]);
                } else {
                    try inflateInto(dec.items[0..ul], src[4..]);
                }
                ibits = dec.items[0..ul];
            }
            const w: u32 = dict_w;
            var bitpos: usize = 0;
            for (tv) |*v| {
                var d: u64 = 0;
                var got: u32 = 0;
                while (got < w) {
                    if (bitpos / 8 >= ibits.len) return error.BadSnapshot;
                    const byte = ibits[bitpos / 8];
                    const avail: u32 = 8 - @as(u32, @intCast(bitpos % 8));
                    const take = @min(w - got, avail);
                    const chunk: u64 = (@as(u64, byte) >> @intCast(bitpos % 8)) & ((@as(u64, 1) << @intCast(take)) - 1);
                    d |= chunk << @intCast(got);
                    got += take;
                    bitpos += take;
                }
                if (d >= dict_vals.len) return error.BadSnapshot;
                v.* = dict_vals[@intCast(d)];
            }
        } else {
            const w: u32 = enc;
            var bitpos: usize = 0;
            for (tv) |*v| {
                var d: u64 = 0;
                var got: u32 = 0;
                while (got < w) {
                    const byte = src[bitpos / 8];
                    const avail: u32 = 8 - @as(u32, @intCast(bitpos % 8));
                    const take = @min(w - got, avail);
                    const chunk: u64 = (byte >> @intCast(bitpos % 8)) & (@as(u64, 1) << @intCast(take)) - 1;
                    d |= chunk << @intCast(got);
                    got += take;
                    bitpos += take;
                }
                v.* = mn +% @as(i64, @bitCast(d));
            }
        }
        switch (kind) {
            1 => for (tv, 0..) |v, k| {
                arr8.?[r + k] = @intCast(v);
            },
            2 => for (tv, 0..) |v, k| {
                arr16.?[r + k] = @intCast(v);
            },
            3 => for (tv, 0..) |v, k| {
                arr32.?[r + k] = @intCast(v);
            },
            else => @memcpy(arr64.?[r .. r + rows], tv),
        }
        r += rows;
    }
    t.data[ci] = switch (kind) {
        1 => .{ .ints8 = arr8.? },
        2 => .{ .ints16 = arr16.? },
        3 => .{ .ints32 = arr32.? },
        else => .{ .ints = arr64.? },
    };
    for (gstats) |*e| {
        if (e.min > e.max) e.* = .{ .min = 0, .max = 0 };
    }
    t.stats[ci] = gstats;
}, .float => {
    if (keep) |kp| {
        if (!kp[ci]) {
            var sp = pos;
            for (0..nblocks) |_| {
                _ = try rd.u32at(bytes, &sp);
                _ = try rd.u64at(bytes, &sp);
                _ = try rd.u64at(bytes, &sp);
                if (version >= 3) {
                    if (sp >= bytes.len) return error.BadSnapshot;
                    sp += 1;
                }
                const dl: usize = @intCast(try rd.u32at(bytes, &sp));
                if (sp + dl > bytes.len) return error.BadSnapshot;
                sp += dl;
            }
            pos = sp;
            t.data[ci] = .{ .floats = try a.alloc(f64, 0) };
            t.stats[ci] = null;
            continue :col_loop;
        }
    }
const arr = try a.alloc(f64, nrows);
var r: usize = 0; for (0..nblocks) |_| { const rows: usize = @intCast(try rd.u32at(bytes, &pos)); _ = try rd.u64at(bytes, &pos); _ = try rd.u64at(bytes, &pos); if (version >= 3) {
if (pos >= bytes.len) return error.BadSnapshot; pos += 1; } const dlen: usize = @intCast(try rd.u32at(bytes, &pos)); if (pos + dlen > bytes.len) return error.BadSnapshot; @memcpy(std.mem.sliceAsBytes(arr[r .. r + rows]), bytes[pos .. pos + dlen]);
pos += dlen; r += rows; } t.data[ci] = .{ .floats = arr }; }, .str => {
    if (keep) |kp| {
        if (!kp[ci]) {
        var sp = pos;
        var mode2: u8 = 0;
        if (version >= 9) {
            if (sp >= bytes.len) return error.BadSnapshot;
            mode2 = bytes[sp];
            sp += 1;
        }
        if (mode2 == 1 and version >= 10) {
            _ = try rd.u32at(bytes, &sp);
            const nch: usize = @intCast(try rd.u32at(bytes, &sp));
            if (version >= 11) _ = try rd.u64at(bytes, &sp);
            for (0..nch) |_| {
                if (sp >= bytes.len) return error.BadSnapshot;
                sp += 1;
                _ = try rd.u32at(bytes, &sp);
                const cl: usize = @intCast(try rd.u32at(bytes, &sp));
                if (sp + cl > bytes.len) return error.BadSnapshot;
                sp += cl;
            }
        } else if (mode2 == 1) {
            _ = try rd.u32at(bytes, &sp);
            if (sp >= bytes.len) return error.BadSnapshot;
            const dc = bytes[sp];
            sp += 1;
            const ul: usize = @intCast(try rd.u32at(bytes, &sp));
            var dl = ul;
            if (dc != 0) dl = @intCast(try rd.u32at(bytes, &sp));
            if (sp + dl > bytes.len) return error.BadSnapshot;
            sp += dl;
            for (0..nblocks) |_| {
                _ = try rd.u32at(bytes, &sp);
                if (sp + 2 > bytes.len) return error.BadSnapshot;
                sp += 2;
                const bl: usize = @intCast(try rd.u32at(bytes, &sp));
                if (sp + bl > bytes.len) return error.BadSnapshot;
                sp += bl;
            }
        } else {
            for (0..nblocks) |_| {
                _ = try rd.u32at(bytes, &sp);
                _ = try rd.u64at(bytes, &sp);
                _ = try rd.u64at(bytes, &sp);
                if (version >= 3) {
                    if (sp >= bytes.len) return error.BadSnapshot;
                    sp += 1;
                }
                const bl: usize = @intCast(try rd.u32at(bytes, &sp));
                if (sp + bl > bytes.len) return error.BadSnapshot;
                sp += bl;
            }
        }
        pos = sp;
        t.data[ci] = .{ .strs = .{ .offsets = &.{}, .bytes = &.{} } };
        t.stats[ci] = null;
        continue :col_loop;
        }
    }
const skip_dict = ids_only != null and ci < ids_only.?.len and ids_only.?[ci];
var spill_map: ?[]align(std.heap.page_size_min) u8 = null;
var mode: u8 = 0; if (version >= 9) { if (pos >= bytes.len) return error.BadSnapshot; mode = bytes[pos]; pos += 1;
} if (mode == 1 and version >= 10) {
    const ndv: usize = @intCast(try rd.u32at(bytes, &pos));
    const nchunks: usize = @intCast(try rd.u32at(bytes, &pos));
    const offsets = try a.alloc(u32, ndv + 1);
    var dict_bytes = std.ArrayList(u8).empty;
    var prev = std.ArrayList(u8).empty;
    defer prev.deinit(gpa);
    // V11 stores the exact decoded size. Build directly in the table arena.
    const direct = version >= 11;
    if (direct) {
        const raw_len = try rd.u64at(bytes, &pos);
        if (raw_len > std.math.maxInt(u32)) return error.BadSnapshot;
        try dict_bytes.ensureTotalCapacityPrecise(a, @intCast(raw_len));
    }
    defer if (!direct) dict_bytes.deinit(tmp_alloc);
    var decomp = std.ArrayList(u8).empty;
    defer decomp.deinit(tmp_alloc);
    var g: usize = 0;
    for (0..nchunks) |_| {
        if (pos >= bytes.len) return error.BadSnapshot;
        const dcomp = bytes[pos];
        pos += 1;
        const ulen: usize = @intCast(try rd.u32at(bytes, &pos));
        const clen: usize = @intCast(try rd.u32at(bytes, &pos));
        if (pos + clen > bytes.len) return error.BadSnapshot;
        const src = bytes[pos .. pos + clen];
        pos += clen;
        var coded: []const u8 = src;
        if (dcomp == 1) {
            if (decomp.items.len < ulen) try decomp.resize(tmp_alloc, ulen);
            try inflateInto(decomp.items[0..ulen], src);
            coded = decomp.items[0..ulen];
        } else if (dcomp == 2) {
            if (decomp.items.len < ulen) try decomp.resize(tmp_alloc, ulen);
            if (lz4.decompress(decomp.items[0..ulen], src)) |_| {
                coded = decomp.items[0..ulen];
            } else |_| {
                coded = &.{};
            }
        } else if (dcomp == 3) {
            if (decomp.items.len < ulen) try decomp.resize(tmp_alloc, ulen);
            try zstdDecompressInto(decomp.items[0..ulen], src);
            coded = decomp.items[0..ulen];
        }
        var dp: usize = 0;
        prev.shrinkRetainingCapacity(0);
        while (dp < coded.len and g < ndv) {
            const plen = try readVarintLen(coded, &dp);
            const slen = try readVarintLen(coded, &dp);
            if (dp + slen > coded.len or plen > prev.items.len) return error.BadSnapshot;
            prev.shrinkRetainingCapacity(plen);
            try prev.appendSlice(gpa, coded[dp .. dp + slen]);
            dp += slen;
            offsets[g] = @intCast(dict_bytes.items.len);
            if (direct) {
                if (prev.items.len > dict_bytes.unusedCapacitySlice().len) return error.BadSnapshot;
                dict_bytes.appendSliceAssumeCapacity(prev.items);
            } else try dict_bytes.appendSlice(tmp_alloc, prev.items);
            g += 1;
        }
        dropper.to(pos);
    }
    if (g != ndv or (direct and dict_bytes.items.len != dict_bytes.capacity)) return error.BadSnapshot;
    offsets[ndv] = @intCast(dict_bytes.items.len);
    var ids_dec = std.ArrayList(u8).empty; defer ids_dec.deinit(tmp_alloc); const ids = try a.alloc(u32, nrows); var r: usize = 0; for (0..nblocks) |_| { const rows: usize = @intCast(try rd.u32at(bytes, &pos));
if (pos + 2 > bytes.len) return error.BadSnapshot; const w = bytes[pos]; pos += 1; const comp = bytes[pos]; pos += 1; const dlen: usize = @intCast(try rd.u32at(bytes, &pos)); if (pos + dlen > bytes.len) return error.BadSnapshot;
const src = bytes[pos .. pos + dlen]; pos += dlen; var dec: []const u8 = src; if (comp == 1 or comp == 3) { if (src.len < 4) return error.BadSnapshot; const ul: usize = @intCast(std.mem.readInt(u32, src[0..4], .little));
if (ids_dec.items.len < ul) try ids_dec.resize(tmp_alloc, ul); if (comp == 1) { try inflateInto(ids_dec.items[0..ul], src[4..]); } else { try zstdDecompressInto(ids_dec.items[0..ul], src[4..]); } dec = ids_dec.items[0..ul]; } if (w == 0) { @memset(ids[r .. r + rows], 0); } else { var bitpos: usize = 0;
for (ids[r .. r + rows]) |*v| { var d: u64 = 0; var got: u32 = 0; while (got < w) { if (bitpos / 8 >= dec.len) return error.BadSnapshot; const byte = dec[bitpos / 8]; const avail: u32 = 8 - @as(u32, @intCast(bitpos % 8));
const take = @min(w - got, avail); const chunk: u64 = (byte >> @intCast(bitpos % 8)) & (@as(u64, 1) << @intCast(take)) - 1; d |= chunk << @intCast(got); got += take; bitpos += take;
} if (d >= ndv) return error.BadSnapshot; v.* = @intCast(d); } } r += rows; } if (r != nrows) return error.BadSnapshot;
    const decoded = if (direct) dict_bytes.items else try a.dupe(u8, dict_bytes.items);
    t.data[ci] = .{ .strs = .{ .offsets = offsets, .bytes = decoded, .dict_ids = ids } };
} else if (mode == 1) {
const ndv: usize = @intCast(try rd.u32at(bytes, &pos)); if (pos >= bytes.len) return error.BadSnapshot; const dcomp = bytes[pos]; pos += 1; const ulen: usize = @intCast(try rd.u32at(bytes, &pos));
const offsets = try a.alloc(u32, ndv + 1);
var dict_bytes = std.ArrayList(u8).empty;
var dict_in_arena = false;
if (dcomp == 3) {
    const clen: usize = @intCast(try rd.u32at(bytes, &pos));
    if (pos + clen > bytes.len) return error.BadSnapshot;
    const dsrc = bytes[pos .. pos + clen];
    pos += clen;
    var total: usize = 0;
    try streamDictZstd(tmp_alloc, dsrc, offsets, ndv, null, &total);
    const spill_mb: usize = blk: {
        const v = std.c.getenv("ZHDB_SPILL_DICT_MB") orelse break :blk 256;
        break :blk std.fmt.parseInt(usize, std.mem.span(v), 10) catch 256;
    };
    const spill_dict = skip_dict or (spill_mb > 0 and total >= spill_mb * 1024 * 1024);
    if (spill_dict) {
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(tmp_alloc);
        try buf.ensureTotalCapacityPrecise(tmp_alloc, total);
        var total2: usize = 0;
        try streamDictZstd(tmp_alloc, dsrc, offsets, ndv, &buf, &total2);
        if (buf.items.len != total) return error.BadSnapshot;
        const fd = std.c.memfd_create("zhdb-dict", 0);
        if (fd < 0) return error.OutOfMemory;
        defer _ = std.c.close(fd);
        if (std.c.ftruncate(fd, @intCast(total)) != 0) return error.OutOfMemory;
        var written: usize = 0;
        while (written < buf.items.len) {
            const n = std.c.write(fd, buf.items.ptr + written, buf.items.len - written);
            if (n <= 0) return error.OutOfMemory;
            written += @intCast(n);
        }
        spill_map = try std.posix.mmap(null, total, .{ .READ = true }, .{ .TYPE = .SHARED }, fd, 0);
        offsets[ndv] = @intCast(total);
    } else {
        try dict_bytes.ensureTotalCapacity(a, total);
        dict_in_arena = true;
        var total2: usize = 0;
        try streamDictZstd(tmp_alloc, dsrc, offsets, ndv, &dict_bytes, &total2);
        if (dict_bytes.items.len != total) return error.BadSnapshot;
        offsets[ndv] = @intCast(total);
    }
} else {
    var coded: []const u8 = undefined; var owned_dict: ?[]u8 = null; if (dcomp == 1) { const clen: usize = @intCast(try rd.u32at(bytes, &pos)); if (pos + clen > bytes.len) return error.BadSnapshot;
    owned_dict = try inflateAlloc(tmp_alloc, bytes[pos .. pos + clen], ulen); coded = owned_dict.?; pos += clen; } else if (dcomp == 2) { const clen: usize = @intCast(try rd.u32at(bytes, &pos)); if (pos + clen > bytes.len) return error.BadSnapshot;
    owned_dict = try tmp_alloc.alloc(u8, ulen); if (lz4.decompress(owned_dict.?, bytes[pos .. pos + clen])) |_| { coded = owned_dict.?; } else |_| { tmp_alloc.free(owned_dict.?); owned_dict = null; coded = &.{}; }
    pos += clen; } else { if (pos + ulen > bytes.len) return error.BadSnapshot; coded = bytes[pos .. pos + ulen]; pos += ulen;
    } defer if (owned_dict) |od| tmp_alloc.free(od); try dict_bytes.ensureTotalCapacity(tmp_alloc, coded.len); var prev = std.ArrayList(u8).empty; defer prev.deinit(tmp_alloc); var dp: usize = 0; for (0..ndv) |g| { const plen = try readVarintLen(coded, &dp); const slen = try readVarintLen(coded, &dp); if (dp + slen > coded.len or plen > prev.items.len) return error.BadSnapshot;
    prev.shrinkRetainingCapacity(plen); try prev.appendSlice(tmp_alloc, coded[dp .. dp + slen]); dp += slen; offsets[g] = @intCast(dict_bytes.items.len); try dict_bytes.appendSlice(tmp_alloc, prev.items);
    } offsets[ndv] = @intCast(dict_bytes.items.len);
} var ids_dec = std.ArrayList(u8).empty; defer ids_dec.deinit(tmp_alloc); const ids = try a.alloc(u32, nrows); var r: usize = 0; for (0..nblocks) |_| { const rows: usize = @intCast(try rd.u32at(bytes, &pos));
if (pos + 2 > bytes.len) return error.BadSnapshot; const w = bytes[pos]; pos += 1; const comp = bytes[pos]; pos += 1; const dlen: usize = @intCast(try rd.u32at(bytes, &pos)); if (pos + dlen > bytes.len) return error.BadSnapshot;
const src = bytes[pos .. pos + dlen]; pos += dlen; var dec: []const u8 = src; if (comp == 1 or comp == 3) { if (src.len < 4) return error.BadSnapshot; const ul: usize = @intCast(std.mem.readInt(u32, src[0..4], .little));
if (ids_dec.items.len < ul) try ids_dec.resize(tmp_alloc, ul); if (comp == 1) { try inflateInto(ids_dec.items[0..ul], src[4..]); } else { try zstdDecompressInto(ids_dec.items[0..ul], src[4..]); } dec = ids_dec.items[0..ul]; } if (w == 0) { @memset(ids[r .. r + rows], 0); } else { var bitpos: usize = 0;
for (ids[r .. r + rows]) |*v| { var d: u64 = 0; var got: u32 = 0; while (got < w) { if (bitpos / 8 >= dec.len) return error.BadSnapshot; const byte = dec[bitpos / 8]; const avail: u32 = 8 - @as(u32, @intCast(bitpos % 8));
const take = @min(w - got, avail); const chunk: u64 = (byte >> @intCast(bitpos % 8)) & (@as(u64, 1) << @intCast(take)) - 1; d |= chunk << @intCast(got); got += take; bitpos += take;
} if (d >= ndv) return error.BadSnapshot; v.* = @intCast(d); } } r += rows; } if (r != nrows) return error.BadSnapshot; { const dblen = dict_bytes.items.len; const dbptr: []u8 = if (spill_map) |m| m else if (dict_in_arena) dict_bytes.items else blk: { const c = try a.alloc(u8, dblen); @memcpy(c, dict_bytes.items); dict_bytes.deinit(tmp_alloc); break :blk c; }; t.data[ci] = .{ .strs = .{ .offsets = offsets, .bytes = dbptr, .dict_ids = ids, .spill_map = spill_map } }; }
} else { const offsets = try a.alloc(u32, nrows + 1); var blob = std.ArrayList(u8).empty; var dec = std.ArrayList(u8).empty; defer dec.deinit(tmp_alloc); var r: usize = 0; for (0..nblocks) |_| {
const rows: usize = @intCast(try rd.u32at(bytes, &pos)); _ = try rd.u64at(bytes, &pos); _ = try rd.u64at(bytes, &pos); var blk_enc: u8 = 0; if (version >= 3) { if (pos >= bytes.len) return error.BadSnapshot;
blk_enc = bytes[pos]; pos += 1; } const dlen: usize = @intCast(try rd.u32at(bytes, &pos)); if (pos + dlen > bytes.len) return error.BadSnapshot; const raw = bytes[pos .. pos + dlen]; pos += dlen;
const blk: []const u8 = if (blk_enc == 200) blk: { if (raw.len < 4) return error.BadSnapshot; const ulen: usize = @intCast(std.mem.readInt(u32, raw[0..4], .little)); if (dec.items.len < ulen) try dec.resize(tmp_alloc, ulen);
try lz4.decompress(dec.items[0..ulen], raw[4..]); break :blk dec.items[0..ulen]; } else raw; const base: u32 = @intCast(blob.items.len); var i: usize = 0; while (i <= rows) : (i += 1) {
const off = std.mem.readInt(u32, blk[i * 4 ..][0..4], .little); offsets[r + i] = base + off; } try blob.appendSlice(a, blk[(rows + 1) * 4 ..]); r += rows; } t.data[ci] = .{ .strs = .{ .offsets = offsets, .bytes = blob.items } };
} }, } if (t.page_drop_fn) |f| f(t.page_drop_ctx); if (std.c.getenv("ZHDB_PROF") != null) {
                const d = t.data[ci];
                switch (d) {
                    .strs => |sd| std.debug.print("[alloc] col{d} {s} req={d}MB bytes={d}MB offs={d}MB ids={d}MB", .{ ci, t.cols[ci].name, t.arena.req >> 20, sd.bytes.len >> 20, (sd.offsets.len * 4) >> 20, (sd.dict_ids.len * 4) >> 20 }),
                    else => std.debug.print("[alloc] col{d} {s} req={d}MB", .{ ci, t.cols[ci].name, t.arena.req >> 20 }),
                }
            } } dropper.to(bytes.len); t.heap = gpa; t.scratch = &.{}; t.scratch_used = 0; try t.buildEncodings(a); precomputeNearUnique(t); if (std.c.getenv("ZHDB_PROF") != null) std.debug.print("[alloc] after-enc req={d}MB", .{t.arena.req >> 20}); if (version >= 7) { if (pos >= bytes.len) return error.BadSnapshot; const has_tomb = bytes[pos] != 0; pos += 1;
if (has_tomb) { if (pos + 4 > bytes.len) return error.BadSnapshot; const words: usize = @intCast(std.mem.readInt(u32, bytes[pos..][0..4], .little)); pos += 4; if (pos + words > bytes.len) return error.BadSnapshot;
const bits = try a.alloc(u8, words); @memcpy(bits, bytes[pos .. pos + words]); pos += words; t.tomb = bits; } } if (version >= 6) { if (pos + 4 > bytes.len) return error.BadSnapshot;
const nidx = std.mem.readInt(u32, bytes[pos..][0..4], .little); pos += 4; if (nidx > 0) { t.keyidx = try a.alloc(?*KeyIndex, ncols); @memset(t.keyidx, null); var k: usize = 0; while (k < nidx) : (k += 1) {
if (pos + 4 > bytes.len) return error.BadSnapshot; const ci2: usize = @intCast(std.mem.readInt(u32, bytes[pos..][0..4], .little)); pos += 4; if (ci2 >= ncols) return error.BadSnapshot;
var tree = try btree.BTree.deserialize(a, bytes, &pos); const ni = try a.create(KeyIndex); const flat = try tree.flatten(a); ni.* = .{ .keys = flat.keys, .offsets = flat.offsets, .rows = flat.rows,
.block_rows = t.block_rows, .tree = tree, }; t.keyidx[ci2] = ni; } } } else if (version == 4) { if (pos + 4 > bytes.len) return error.BadSnapshot; const nidx = std.mem.readInt(u32, bytes[pos..][0..4], .little); pos += 4;
if (nidx > 0) { t.keyidx = try a.alloc(?*KeyIndex, ncols); @memset(t.keyidx, null); var k: usize = 0; while (k < nidx) : (k += 1) { if (pos + 4 > bytes.len) return error.BadSnapshot;
const ci2: usize = @intCast(std.mem.readInt(u32, bytes[pos..][0..4], .little)); pos += 4; const nkeys: usize = @intCast(std.mem.readInt(u32, bytes[pos..][0..4], .little)); pos += 4;
const npost: usize = @intCast(std.mem.readInt(u64, bytes[pos..][0..8], .little)); pos += 8; if (ci2 >= ncols) return error.BadSnapshot; const idx = try a.create(KeyIndex); idx.keys = try a.alloc(i64, nkeys);
@memcpy(std.mem.sliceAsBytes(idx.keys), bytes[pos .. pos + nkeys * 8]); pos += nkeys * 8; idx.offsets = try a.alloc(u32, nkeys + 1); @memcpy(std.mem.sliceAsBytes(idx.offsets), bytes[pos .. pos + (nkeys + 1) * 4]);
pos += (nkeys + 1) * 4; idx.rows = try a.alloc(u32, npost); @memcpy(std.mem.sliceAsBytes(idx.rows), bytes[pos .. pos + npost * 4]); pos += npost * 4; idx.block_rows = t.block_rows;
idx.tree = try btree.BTree.build(a, idx.keys, idx.offsets, idx.rows); t.keyidx[ci2] = idx; } } } if (bytes.len >= pos + 4 and std.mem.eql(u8, bytes[pos .. pos + 4], "ZBT1")) { const avail = bytes.len - pos;
var vals: [8]u64 = @splat(0); var nvals: usize = 0; if (avail >= trailer_len_v3) { nvals = 8; } else if (avail >= trailer_len_v2) { nvals = 5; } else if (avail >= trailer_len_v1) {
nvals = 4; } else return error.BadSnapshot; pos += 4; var vi: usize = 0; while (vi < nvals) : (vi += 1) { vals[vi] = std.mem.readInt(u64, bytes[pos..][0..8], .little); pos += 8; }
if (nvals == 4) { vals[4] = vals[3]; vals[3] = @bitCast(@as(f64, 79.0)); } else if (nvals == 5) { } t.wb_costs = .{ .write_ns_byte = @bitCast(vals[0]), .encode_ns_row = @bitCast(vals[1]),
.replay_ns_row = @bitCast(vals[2]), .compact_row_ns = @bitCast(vals[3]), .samples = vals[4], .scan_row_ns = @bitCast(vals[5]), .str_raw_ns = @bitCast(vals[6]), .str_dict_ns = @bitCast(vals[7]),
}; } return t; } pub fn groupKeyPtr(self: *Table, ci: usize) ?[*]const i64 { return switch (self.data[ci]) { .ints => |a| a.ptr, else => null, }; } pub fn groupKeyIds(self: *Table, ci: usize) ?[]const u32 {
if (ci < self.enc.len) {
    if (self.enc[ci]) |e| {
        if (e.ids.len >= self.nrows) return e.ids;
    }
}
// Snapshot string columns keep their dictionary ids even when no Encoding
// was built; grouping can use them directly instead of comparing strings.
if (ci < self.data.len) {
    switch (self.data[ci]) {
        .strs => |sd| {
            if (sd.dict_ids.len >= self.nrows) return sd.dict_ids;
        },
        else => {},
    }
}
return null; } pub inline fn intAt(self: *const Table, ci: usize, ri: usize) i64 { return self.data[ci].intAt(ri);
} // Drop resident pages of memfd-mapped dictionaries so a query's working set,
// not every dictionary, is what the process keeps mapped.
pub fn releaseSpillMaps(self: *Table) void {
    for (self.data) |*d| {
        switch (d.*) {
            .strs => |*sd| {
                if (sd.spill_map) |m| {
                    const ptr: [*]align(std.heap.page_size_min) u8 = @constCast(m.ptr);
                    std.posix.madvise(ptr, m.len, std.posix.MADV.DONTNEED) catch {};
                }
            },
            else => {},
        }
    }
}

pub fn narrowIntColumns(self: *Table) !void { if (std.c.getenv("ZHDB_NO_INTNARROW") != null) return; for (self.cols, 0..) |c, ci| { if (c.kind != .int) continue; const old = self.data[ci].i64Slice() orelse continue;
const st = if (ci < self.stats.len) self.stats[ci] else null; var lo: i64 = 0; var hi: i64 = 0; if (st) |ss| { if (ss.len == 0) continue; lo = ss[0].min; hi = ss[0].max; for (ss) |b| {
lo = @min(lo, b.min); hi = @max(hi, b.max); } } else continue; const n = self.nrows; if (lo >= std.math.minInt(i8) and hi <= std.math.maxInt(i8)) { const out = try self.arena.allocator().alloc(i8, n);
for (old[0..n], 0..) |v, i| out[i] = @intCast(v); self.data[ci] = .{ .ints8 = out }; } else if (lo >= std.math.minInt(i16) and hi <= std.math.maxInt(i16)) { const out = try self.arena.allocator().alloc(i16, n);
for (old[0..n], 0..) |v, i| out[i] = @intCast(v); self.data[ci] = .{ .ints16 = out }; } else if (lo >= std.math.minInt(i32) and hi <= std.math.maxInt(i32)) { const out = try self.arena.allocator().alloc(i32, n);
for (old[0..n], 0..) |v, i| out[i] = @intCast(v); self.data[ci] = .{ .ints32 = out }; } else continue; self.heap.free(old.ptr[0..old.len]); } } fn narrowOneColumn(self: *Table, ci: usize) !void {
    if (std.c.getenv("ZHDB_NO_INTNARROW") != null) return;
    const old = self.data[ci].i64Slice() orelse return;
    const st = if (ci < self.stats.len) self.stats[ci] else null;
    var lo: i64 = 0;
    var hi: i64 = 0;
    if (st) |ss| {
        if (ss.len == 0) return;
        lo = ss[0].min;
        hi = ss[0].max;
        for (ss) |b| {
            lo = @min(lo, b.min);
            hi = @max(hi, b.max);
        }
    } else return;
    const n = self.nrows;
    const a = self.arena.allocator();
    if (lo >= std.math.minInt(i8) and hi <= std.math.maxInt(i8)) {
        const out = try a.alloc(i8, n);
        for (old[0..n], 0..) |v, i| out[i] = @intCast(v);
        self.data[ci] = .{ .ints8 = out };
    } else if (lo >= std.math.minInt(i16) and hi <= std.math.maxInt(i16)) {
        const out = try a.alloc(i16, n);
        for (old[0..n], 0..) |v, i| out[i] = @intCast(v);
        self.data[ci] = .{ .ints16 = out };
    } else if (lo >= std.math.minInt(i32) and hi <= std.math.maxInt(i32)) {
        const out = try a.alloc(i32, n);
        for (old[0..n], 0..) |v, i| out[i] = @intCast(v);
        self.data[ci] = .{ .ints32 = out };
    } else return;
    self.heap.free(old.ptr[0..old.len]);
}

pub fn widenIntColumn(self: *Table, a: std.mem.Allocator, ci: usize) bool {
if (self.data[ci].i64Slice() != null) return true; const n = self.nrows; const out = a.alloc(i64, n) catch return false; for (0..n) |i| out[i] = self.data[ci].intAt(i); self.data[ci] = .{ .ints = out };
return true; } pub fn intsView(self: *const Table, alloc: std.mem.Allocator, ci: usize) ![]const i64 { if (self.data[ci].i64Slice()) |a| return a; const n = self.nrows; const out = try alloc.alloc(i64, n);
for (0..n) |i| out[i] = self.data[ci].intAt(i); return out; } pub inline fn keyAt(self: *Table, ci: usize, ri: usize) i64 { if (self.enc[ci]) |e| return e.ids[ri]; return self.data[ci].intAt(ri);
} pub fn destroy(self: *Table, gpa: std.mem.Allocator) void { _ = gpa;
    const tr = std.c.getenv("ZHDB_LOAD_TRACE") != null;
    if (tr) std.debug.print("[lt] destroy-like rows={d} cols={d} like={d} colsum={d} grp={d}\n", .{ self.nrows, self.cols.len, self.like_cache.items.len, self.col_sum.len, @intFromBool(self.grp_len_cache != null) });
    for (self.like_cache.items) |e| { self.heap.free(e.lit); self.heap.free(e.rows); }
    for (self.eq_cache.items) |e| self.heap.free(e.rows);
    self.eq_cache.deinit(self.heap);
    if (tr) std.debug.print("[lt] destroy-like-items\n", .{});
    self.like_cache.deinit(self.heap);
    if (tr) std.debug.print("[lt] destroy-like-map\n", .{});
    if (self.col_sum.len > 0) { self.heap.free(self.col_sum); self.heap.free(self.col_sum_ready); }
    if (tr) std.debug.print("[lt] destroy-colsum\n", .{});
    if (self.grp_len_cache) |c| { c.map.deinit(); self.heap.destroy(c); }
    if (tr) std.debug.print("[lt] destroy-grp\n", .{});
    if (tr) std.debug.print("[lt] destroy-patches head={*} req={d}MB probe={d}\n", .{ self.arena.nodes, self.arena.req / (1 << 20), self.arena.nodeProbe(1 << 16) });
    _ = self.dropPatches();
    if (tr) std.debug.print("[lt] destroy-arena\n", .{});
    self.arena.deinit();
    if (tr) std.debug.print("[lt] destroy-heap\n", .{});
    self.heap.destroy(self);
    if (tr) std.debug.print("[lt] destroy-done\n", .{});
} pub fn find(self: *const Table, name: []const u8) ?usize {
for (self.cols, 0..) |c, i| { if (std.ascii.eqlIgnoreCase(c.name, name)) return i; if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| { if (std.ascii.eqlIgnoreCase(c.name, name[dot + 1 ..])) return i;
} } return null; } }; fn asInt(v: Value) i64 { return switch (v) { .int => |x| x, .uint => |x| if (x > std.math.maxInt(i64)) std.math.maxInt(i64) else @intCast(x), .float => |f| @intFromFloat(f),
.boolean => |b| @intFromBool(b), .text => |s| std.fmt.parseInt(i64, s, 10) catch 0, .null => 0, }; } fn asFloat(v: Value) f64 { return switch (v) { .float => |f| f, .int => |x| @floatFromInt(x),
.uint => |x| @floatFromInt(x), .boolean => |b| @floatFromInt(@intFromBool(b)), .text => |s| std.fmt.parseFloat(f64, s) catch 0, .null => 0, }; } fn asText(v: Value) []const u8 { return switch (v) {
.text => |s| s, else => "", }; } pub const QueryResult = struct { columns: [][]const u8, rows: [][]Value, affected: usize = 0, format_json: bool = false, }; const Scalar = union(enum) {
null, int: i64, float: f64, str: []const u8, boolean: bool, fn asF(self: Scalar) f64 { return switch (self) { .null => 0, .int => |i| @floatFromInt(i), .float => |f| f, .str => 0,
.boolean => |b| if (b) 1 else 0, }; } }; const AggKind = enum { count_all, count, count_distinct, sum, avg, min, max }; const AggSpec = struct { kind: AggKind, col: i32, expr: ?*sql.Expr = null,
offset: i64 = 0, }; fn exprStrMask(t: *Table, e: *sql.Expr) u32 { var m: u32 = 0; switch (e.*) { .column => |name| { if (t.find(name)) |ci| { if (ci < 32 and ci < t.cols.len and t.cols[ci].kind == .str) m |= (@as(u32, 1) << @intCast(ci));
} }, .column_idx => |c| { if (c.idx < 32 and c.idx < t.cols.len and t.cols[c.idx].kind == .str) m |= (@as(u32, 1) << @intCast(c.idx)); }, .binary => |b| m |= exprStrMask(t, b.lhs) | exprStrMask(t, b.rhs),
.negate => |x| m |= exprStrMask(t, x), .not => |x| m |= exprStrMask(t, x), .is_null => |x| m |= exprStrMask(t, x.operand), .like => |x| m |= exprStrMask(t, x.operand) | exprStrMask(t, x.pattern),
.in_list => |x| { m |= exprStrMask(t, x.operand); for (x.items) |it| m |= exprStrMask(t, it); }, .between => |x| m |= exprStrMask(t, x.operand) | exprStrMask(t, x.low) | exprStrMask(t, x.high),
.call => |c| for (c.args) |a| { m |= exprStrMask(t, a); }, .case_expr => |c| { for (c.whens) |w| m |= exprStrMask(t, w.cond) | exprStrMask(t, w.then); if (c.else_expr) |x| m |= exprStrMask(t, x);
}, .cast => |x| m |= exprStrMask(t, x.operand), else => {}, } return m; } fn exprDictSafe(t: *Table, e: *sql.Expr) bool { switch (e.*) { .like, .between => return false, .in_list => |x| {
const ci = rootColumnIndex(t, x.operand) orelse return exprDictSafe(t, x.operand); if (ci < t.cols.len and t.cols[ci].kind == .str) return false; return true; }, .binary => |b| { const ci = rootColumnIndex(t, b.lhs) orelse rootColumnIndex(t, b.rhs);
if (ci) |c| { if (c < t.cols.len and t.cols[c].kind == .str) { if (b.op != .eq) return false; return c < t.enc.len and t.enc[c] != null; } } return exprDictSafe(t, b.lhs) and exprDictSafe(t, b.rhs);
}, .negate => |x| return exprDictSafe(t, x), .not => |x| return exprDictSafe(t, x), .call => |c| { for (c.args) |a| { if (!exprDictSafe(t, a)) return false; } return true; }, .cast => |x| return exprDictSafe(t, x.operand),
else => return true, } } 
fn colIsUnique(t: *Table, ci: usize) bool {
    if (ci >= t.cols.len or t.cols[ci].kind != .int) return false;
    if (t.valid.len > ci and t.valid[ci] != null) return false;
    if (t.uniq_state.len != t.cols.len) {
        const a = t.arena.allocator();
        t.uniq_state = a.alloc(u8, t.cols.len) catch return false;
        @memset(t.uniq_state, 0);
    }
    if (t.uniq_state[ci] != 0) return t.uniq_state[ci] == 1;
    if (t.nrows > 20_000_000) {
        // Most group-key columns repeat within the first few thousand rows.
        // Reject those without scanning 100M rows to compute an exact NDV.
        var sample = std.AutoHashMap(i64, void).init(t.heap);
        defer sample.deinit();
        sample.ensureTotalCapacity(65536) catch {};
        const lim: usize = @min(t.nrows, 65536);
        var si: usize = 0;
        while (si < lim) : (si += 1) {
            const v = t.data[ci].intAt(si);
            if (sample.contains(v)) {
                t.uniq_state[ci] = 2;
                return false;
            }
            sample.put(v, {}) catch {};
        }
        if (t.data[ci].i64Slice()) |arr| {
            var scratch = Scratch{};
            const d = countDistinctInts(t, t.heap, ci, arr, .{ .n = t.nrows }, &scratch) catch {
                t.uniq_state[ci] = 2;
                return false;
            };
            t.uniq_state[ci] = if (d == @as(i64, @intCast(t.nrows))) 1 else 2;
            return t.uniq_state[ci] == 1;
        }
    }
    var set = std.AutoHashMap(i64, void).init(t.heap);
    defer set.deinit();
    set.ensureTotalCapacity(@intCast(t.nrows + 8)) catch return false;
    var i: usize = 0;
    while (i < t.nrows) : (i += 1) {
        const v = t.data[ci].intAt(i);
        if (set.contains(v)) {
            t.uniq_state[ci] = 2;
            return false;
        }
        set.putAssumeCapacity(v, {});
    }
    t.uniq_state[ci] = 1;
    return true;
}

fn uniqueRewriteAgg(alloc: std.mem.Allocator, e: *sql.Expr) ?*sql.Expr {
    if (e.* == .call) {
        const c = e.call;
        if (std.ascii.eqlIgnoreCase(c.name, "count") and (c.star or c.args.len == 0)) {
            const x = alloc.create(sql.Expr) catch return null;
            x.* = .{ .int = 1 };
            return x;
        }
        if (c.distinct or c.args.len != 1) return null;
        if (std.ascii.eqlIgnoreCase(c.name, "sum") or std.ascii.eqlIgnoreCase(c.name, "min") or std.ascii.eqlIgnoreCase(c.name, "max")) {
            return sql.cloneExpr(alloc, c.args[0]) catch null;
        }
        if (std.ascii.eqlIgnoreCase(c.name, "avg")) {
            const arg = sql.cloneExpr(alloc, c.args[0]) catch return null;
            const x = alloc.create(sql.Expr) catch return null;
            x.* = .{ .cast = .{ .operand = arg, .type_name = "float8" } };
            return x;
        }
        return null;
    }
    return sql.cloneExpr(alloc, e) catch null;
}

fn orderIsCount(sel: *const sql.Select, e: *sql.Expr) bool {
    if (e.* == .call and std.ascii.eqlIgnoreCase(e.call.name, "count")) return true;
    if (e.* == .column) {
        const name = e.column;
        for (sel.items) |it| {
            if (it.alias) |al| {
                if (std.ascii.eqlIgnoreCase(al, name) and it.expr.* == .call and std.ascii.eqlIgnoreCase(it.expr.call.name, "count")) return true;
            }
        }
    }
    return false;
}

fn precomputeNearUnique(self: *Table) void {
    if (self.nrows <= 20_000_000) return;
    for (self.cols, 0..) |c, ci| {
        if (c.kind != .int) continue;
        if (self.dataLen(ci) < self.nrows) continue;
        if (self.valid.len > ci and self.valid[ci] != null) continue;
        if (ci < self.dict_ndv.len and self.dict_ndv[ci] != 0) continue;
        _ = nearUniqueRows(self, ci);
    }
}

fn nearUniqueRows(t: *Table, ci: usize) []const u32 {
    if (t.nrows <= 20_000_000) return &.{};
    if (t.near_ci == ci and t.near_state != 0) return t.near_rows;
    if (ci >= t.data.len or !t.data[ci].isInt()) return &.{};
    if (t.valid.len > ci and t.valid[ci] != null) return &.{};
    if (ci < t.dict_ndv.len and t.dict_ndv[ci] != 0) return &.{};
    if (ci < t.stats.len) {
        if (t.stats[ci]) |st| {
            if (st.len > 0) {
                var lo: i64 = std.math.maxInt(i64);
                var hi: i64 = std.math.minInt(i64);
                for (st) |b| {
                    lo = @min(lo, b.min);
                    hi = @max(hi, b.max);
                }
                const span: u64 = @bitCast(hi -% lo);
                if (span < (1 << 40)) return &.{};
            }
        } else return &.{};
    }
    const n = t.nrows;
    if (n < 500_000) return &.{};
    const T: usize = @min(@max(std.Thread.getCpuCount() catch 4, 2), 16);
    const mask = T - 1;
    var cnt: [16]usize = @splat(0);
    var i: usize = 0;
    while (i < n) : (i += 1) cnt[@intCast(fibHash(3, t.data[ci].intAt(i)) & mask)] += 1;
    const off = t.heap.alloc(usize, T + 1) catch return &.{};
    defer t.heap.free(off);
    off[0] = 0;
    for (0..T) |k| off[k + 1] = off[k] + cnt[k];
    const order = t.heap.alloc(u32, n) catch return &.{};
    defer t.heap.free(order);
    var cur: [16]usize = @splat(0);
    @memcpy(cur[0..T], off[0..T]);
    i = 0;
    while (i < n) : (i += 1) {
        const v = t.data[ci].intAt(i);
        const b: usize = @intCast(fibHash(3, v) & mask);
        order[cur[b]] = @intCast(i);
        cur[b] += 1;
    }
    const W = struct {
        t: *Table,
        ci: usize,
        rows: []const u32,
        out: std.ArrayList(u32) = .empty,
        alloc: std.mem.Allocator,
        fn run(w: *@This()) void {
            var map = std.AutoHashMap(i64, u32).init(w.alloc);
            defer map.deinit();
            for (w.rows) |ri| {
                const v = w.t.data[w.ci].intAt(ri);
                const gop = map.getOrPut(v) catch return;
                if (!gop.found_existing) {
                    gop.value_ptr.* = ri;
                } else {
                    w.out.append(w.alloc, gop.value_ptr.*) catch return;
                    w.out.append(w.alloc, ri) catch return;
                    if (w.out.items.len > 8192) return;
                }
            }
        }
    };
    var ws = std.heap.page_allocator.alloc(W, T) catch return &.{};
    defer std.heap.page_allocator.free(ws);
    var ths = std.heap.page_allocator.alloc(?std.Thread, T) catch return &.{};
    defer std.heap.page_allocator.free(ths);
    for (0..T) |ti| {
        ws[ti] = .{ .t = t, .ci = ci, .rows = order[off[ti]..off[ti + 1]], .alloc = std.heap.page_allocator };
        ths[ti] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, W.run, .{&ws[ti]}) catch null;
        if (ths[ti] == null) ws[ti].run();
    }
    for (0..T) |ti| if (ths[ti]) |th| th.join();
    var total: usize = 0;
    for (ws) |*w| total += w.out.items.len;
    const arena = t.arena.allocator();
    const rows = arena.alloc(u32, total) catch {
        for (ws) |*w| w.out.deinit(w.alloc);
        return &.{};
    };
    var p: usize = 0;
    const too_many = total > 8192;
    for (ws) |*w| {
        defer w.out.deinit(w.alloc);
        @memcpy(rows[p..][0..w.out.items.len], w.out.items);
        p += w.out.items.len;
    }
    t.near_ci = @intCast(ci);
    if (too_many) {
        t.near_state = 2;
        return &.{};
    }
    t.near_state = 1;
    t.near_rows = rows;
    return rows;
}

fn specIsCount(sp: AggSpec) bool {
    return sp.kind == .count_all or (sp.kind == .count and sp.col < 0);
}

fn tryNearUniqueTopK(t: *Table, alloc: std.mem.Allocator, sel: *sql.Select) !?QueryResult {
    // The sharded fastGroupAgg path is faster than scanning for near-unique
    // keys on 100M rows; keep this rewrite available for explicit testing.
    if (std.c.getenv("ZHDB_NEAR") == null) return null;
    if (sel.having != null or sel.group_by.len == 0 or sel.group_by.len > 4) return null;
    if (sel.order_by.len != 1 or !sel.order_by[0].desc or sel.limit == null) return null;
    const lim = switch (sel.limit.?.*) {
        .int => |v| if (v > 0 and v <= 65536) @as(usize, @intCast(v)) else return null,
        else => return null,
    };
    const off = if (sel.offset) |o| switch (o.*) {
        .int => |v| if (v >= 0 and v <= 1_000_000) @as(usize, @intCast(v)) else return null,
        else => return null,
    } else 0;
    var gcols: [4]usize = undefined;
    for (sel.group_by, 0..) |g, k| gcols[k] = colIndex(t, g) orelse return null;
    var nu_col: ?usize = null;
    for (gcols[0..sel.group_by.len]) |ci| {
        const rows = nearUniqueRows(t, ci);
        if (rows.len > 0) {
            nu_col = ci;
            break;
        }
    }
    const nci = nu_col orelse return null;
    var specs = std.ArrayList(AggSpec).empty;
    defer specs.deinit(alloc);
    for (sel.items) |it| try collectAggs(t, alloc, it.expr, &specs);
    const nspec = specs.items.len;
    if (nspec == 0 or nspec > 16) return null;
    // order must be by a COUNT aggregate
    var order_ok = false;
    switch (sel.order_by[0].expr.*) {
        .call => |c| order_ok = std.ascii.eqlIgnoreCase(c.name, "count"),
        .column => |nm| {
            for (sel.items) |it| {
                if (it.alias) |al| {
                    if (std.ascii.eqlIgnoreCase(al, nm)) {
                        var tmp = std.ArrayList(AggSpec).empty;
                        defer tmp.deinit(alloc);
                        try collectAggs(t, alloc, it.expr, &tmp);
                        if (tmp.items.len == 1 and specIsCount(tmp.items[0])) order_ok = true;
                    }
                }
            }
        },
        .int => |n| {
            if (n >= 1 and @as(usize, @intCast(n)) <= sel.items.len) {
                var tmp = std.ArrayList(AggSpec).empty;
                defer tmp.deinit(alloc);
                try collectAggs(t, alloc, sel.items[@intCast(n - 1)].expr, &tmp);
                if (tmp.items.len == 1 and specIsCount(tmp.items[0])) order_ok = true;
            }
        },
        else => {},
    }
    if (!order_ok) return null;
    for (specs.items) |sp| {
        switch (sp.kind) {
            .count_all => {},
            .count => {
                if (sp.col >= 0) {
                    const ci: usize = @intCast(sp.col);
                    if (t.valid.len > ci and t.valid[ci] != null) return null;
                }
            },
            .sum, .avg => {
                if (sp.col < 0) return null;
                const ci: usize = @intCast(sp.col);
                if (!t.data[ci].isInt()) return null;
                if (t.valid.len > ci and t.valid[ci] != null) return null;
            },
            else => return null,
        }
    }
    const nu_rows = nearUniqueRows(t, nci);
    if (nu_rows.len == 0) return null;
    const Special = struct { rep: u32, cnt: u64, sums: [16]i128 };
    var list = std.ArrayList(Special).empty;
    defer list.deinit(alloc);
    var keymap = std.StringHashMap(usize).init(alloc);
    defer {
        var kit = keymap.iterator();
        while (kit.next()) |e| alloc.free(e.key_ptr.*);
        keymap.deinit();
    }
    var keybuf = std.ArrayList(u8).empty;
    defer keybuf.deinit(alloc);
    for (nu_rows) |ri| {
        keybuf.clearRetainingCapacity();
        for (gcols[0..sel.group_by.len]) |ci| {
            const v = t.data[ci].intAt(ri);
            try keybuf.appendSlice(alloc, std.mem.asBytes(&v));
        }
        if (keymap.get(keybuf.items)) |gi| {
            try addSpecialRow(t, &list.items[gi], specs.items, ri);
        } else {
            const key_copy = try alloc.dupe(u8, keybuf.items);
            try keymap.put(key_copy, list.items.len);
            try list.append(alloc, .{ .rep = ri, .cnt = 0, .sums = @splat(0) });
            try addSpecialRow(t, &list.items[list.items.len - 1], specs.items, ri);
        }
    }
    const Ctx = struct {
        fn less(_: void, a: Special, b: Special) bool {
            return a.cnt > b.cnt;
        }
    };
    std.mem.sort(Special, list.items, {}, Ctx.less);
    const total_want = lim + off;
    var chosen = std.ArrayList(Special).empty;
    defer chosen.deinit(alloc);
    for (list.items) |sp| {
        if (chosen.items.len >= total_want) break;
        try chosen.append(alloc, sp);
    }
    if (chosen.items.len < total_want) {
        const sorted_dup = try alloc.dupe(u32, nu_rows);
        defer alloc.free(sorted_dup);
        std.mem.sort(u32, sorted_dup, {}, std.sort.asc(u32));
        var ri: usize = 0;
        while (ri < t.nrows and chosen.items.len < total_want) : (ri += 1) {
            const Cmp = struct {
                fn cmp(key: u32, item: u32) std.math.Order {
                    return std.math.order(key, item);
                }
            };
            if (std.sort.binarySearch(u32, sorted_dup, @as(u32, @intCast(ri)), Cmp.cmp) != null) continue;
            try chosen.append(alloc, .{ .rep = @intCast(ri), .cnt = 1, .sums = @splat(0) });
        }
    }
    var rows = std.ArrayList([]Value).empty;
    defer rows.deinit(alloc);
    var cols = std.ArrayList([]const u8).empty;
    defer cols.deinit(alloc);
    for (sel.items) |it| try cols.append(alloc, it.alias orelse exprLabel(it.expr));
    var outi: usize = off;
    while (outi < chosen.items.len and rows.items.len < lim) : (outi += 1) {
        const sp = chosen.items[outi];
        const row = try alloc.alloc(Value, sel.items.len);
        for (sel.items, 0..) |it, ii| {
            if (colIndex(t, it.expr)) |ci| {
                row[ii] = cellValue(t, ci, sp.rep);
                continue;
            }
            if (it.expr.* != .call) {
                row[ii] = .null;
                continue;
            }
            const si = findSpecIndex(specs.items, t, it.expr) orelse {
                row[ii] = .null;
                continue;
            };
            const spx = specs.items[si];
            switch (spx.kind) {
                .count_all, .count => row[ii] = .{ .int = @intCast(sp.cnt) },
                .sum => {
                    if (sp.cnt == 1) {
                        var acc = Acc{};
                        try accUpdate(&acc, spx, t, sp.rep, alloc);
                        row[ii] = finalize(&acc, spx);
                    } else {
                        row[ii] = .{ .int = @intCast(sp.sums[si]) };
                    }
                },
                .avg => {
                    if (sp.cnt == 1) {
                        var acc = Acc{};
                        try accUpdate(&acc, spx, t, sp.rep, alloc);
                        row[ii] = finalize(&acc, spx);
                    } else {
                        row[ii] = .{ .float = @as(f64, @floatFromInt(sp.sums[si])) / @as(f64, @floatFromInt(sp.cnt)) };
                    }
                },
                else => row[ii] = .null,
            }
        }
        try rows.append(alloc, row);
    }
    return QueryResult{ .columns = try cols.toOwnedSlice(alloc), .rows = try rows.toOwnedSlice(alloc) };
}

fn addSpecialRow(t: *Table, sp: anytype, specs: []const AggSpec, ri: u32) !void {
    sp.cnt += 1;
    for (specs, 0..) |spec, si| {
        if (spec.kind == .sum or spec.kind == .avg) {
            if (spec.col >= 0) sp.sums[si] += t.data[@intCast(spec.col)].intAt(ri);
        }
    }
}

fn uniqueGroupSelect(t: *Table, alloc: std.mem.Allocator, sel: *sql.Select) ?*sql.Select {
    if (std.c.getenv("ZHDB_NO_UNIQUE") != null) return null;
    // Exact uniqueness is expensive on 100M-row near-unique int columns, and
    // composite group keys are already handled efficiently by fastGroupAgg.
    if (sel.group_by.len != 1) return null;
    if (sel.having != null or sel.group_by.len == 0 or sel.order_by.len == 0 or sel.limit == null) return null;
    var found = false;
    for (sel.group_by) |g| {
        const ci = switch (g.*) {
            .column => |n| t.find(n),
            .column_idx => |c| @as(?usize, c.idx),
            else => null,
        } orelse continue;
        if (colIsUnique(t, ci)) {
            found = true;
            break;
        }
    }
    if (!found) return null;
    for (sel.order_by) |o| if (!orderIsCount(sel, o.expr)) return null;
    const items = alloc.alloc(sql.SelectItem, sel.items.len) catch return null;
    for (sel.items, 0..) |it, i| {
        const ex = uniqueRewriteAgg(alloc, it.expr) orelse return null;
        items[i] = .{ .expr = ex, .alias = it.alias };
    }
    const out = alloc.create(sql.Select) catch return null;
    out.* = sel.*;
    out.items = items;
    out.group_by = &.{};
    out.order_by = &.{};
    out.having = null;
    return out;
}

pub fn tryRunScratch(t: *Table, alloc: std.mem.Allocator, sel: *sql.Select, s: *Scratch) !?QueryResult { if (sel.from == null or sel.from.? != .table) return null;
if (t.has_bool or t.has_int2) return null; if (sel.alias_cols.len > 0) return null; if (sel.union_all != null) return null; for (sel.items) |it| { if (it.expr.* == .star) continue;
if (!supportedExpr(it.expr) or !columnsResolve(t, it.expr)) return null; } if (sel.where) |w| if (!columnsResolve(t, w)) return null; if (sel.where) |w| { if (hasInSubquery(w) and !semiShapeOk(w)) return null;
} if (sel.having) |h| if (!columnsResolve(t, h)) return null; for (sel.group_by) |g| if (!columnsResolve(t, g)) return null; if (sel.where) |w| if (!supportedExpr(w)) return null;
for (sel.group_by) |g| { switch (g.*) { .int, .float, .string, .null_lit => continue, else => {}, } if (rootColumnIndex(t, g) == null and baseKeyColumn(t, g) == null and !strExprOk(t, g) and !exprEpochKeyOk(t, g)) return null;
} if (sel.having) |h| if (!supportedExpr(h)) return null; for (sel.order_by) |o| if (!supportedExpr(o.expr)) return null; { var mask: u32 = 0; for (sel.items) |it| mask |= exprStrMask(t, it.expr);
if (sel.where) |w| mask |= exprStrMask(t, w); for (sel.group_by) |g| mask |= exprStrMask(t, g); for (sel.order_by) |o| mask |= exprStrMask(t, o.expr); if (sel.having) |h| mask |= exprStrMask(t, h);
const nstr: u32 = @intCast(@popCount(mask)); const dp = if (sel.where) |w| exprDictSafe(t, w) else true; last_query_nstr = nstr; last_query_dict = dp; const nf: f64 = @floatFromInt(nstr);
cal_query_str = nf * (if (dp) cal_str_dict else cal_str_raw); } if (try tryNearUniqueTopK(t, alloc, sel)) |r| return r; if (uniqueGroupSelect(t, alloc, sel)) |sel2| { return tryRunScratch(t, alloc, sel2, s); } if (try tryCounterLenAgg(t, alloc, sel)) |r| return r; var specs = std.ArrayList(AggSpec).empty; defer specs.deinit(alloc); for (sel.items) |it| try collectAggs(t, alloc, it.expr, &specs);
if (sel.having) |h| try collectAggs(t, alloc, h, &specs); var selection = std.ArrayList(u32).empty; defer selection.deinit(alloc); const skip_where = (sel.group_by.len == 0 and sel.having == null and specs.items.len == 0 and canDictOrderedTake(t, sel)); if (sel.where) |w| if (!skip_where) try filter(t, alloc, w, &selection);
const grouped = sel.group_by.len > 0 or specs.items.len > 0 or sel.having != null;
    if (std.c.getenv("ZHDB_PROF") != null) std.debug.print("  [scratch] grouped={} gb={d} nspec={d} nsel={d}\n", .{ grouped, sel.group_by.len, specs.items.len, selection.items.len }); if (t.tomb != null) { var w: usize = 0; for (selection.items) |ri| { if (!t.isDeleted(ri)) { selection.items[w] = ri; w += 1;
} } selection.items.len = w; if (sel.where == null) { try selection.ensureTotalCapacity(alloc, t.nrows); var i: usize = 0; while (i < t.nrows) : (i += 1) { if (!t.isDeleted(i)) selection.appendAssumeCapacity(@intCast(i));
} } } if (!grouped) { if (sel.where == null and t.tomb == null) { try selection.ensureTotalCapacity(alloc, t.nrows); var i: usize = 0; while (i < t.nrows) : (i += 1) selection.appendAssumeCapacity(@intCast(i));
} return try projectRows(t, alloc, sel, selection.items); } const has_tomb = t.tomb != null; const srows = Sel{ .list = if (sel.where == null and !has_tomb) null else selection.items, .n = t.nrows };
return try aggregate(t, alloc, sel, specs.items, srows, sel.where == null and !has_tomb, s); } fn columnsResolve(t: *const Table, e: *sql.Expr) bool { return switch (e.*) { .in_subquery => |x| columnsResolve(t, x.operand),
.exists => true, .column => |name| t.find(name) != null, .column_idx => true, .binary => |b| columnsResolve(t, b.lhs) and columnsResolve(t, b.rhs), .negate => |x| columnsResolve(t, x),
.not => |x| columnsResolve(t, x), .is_null => |x| columnsResolve(t, x.operand), .like => |x| columnsResolve(t, x.operand) and columnsResolve(t, x.pattern), .in_list => |x| blk: { if (!columnsResolve(t, x.operand)) break :blk false;
for (x.items) |it| if (!columnsResolve(t, it)) break :blk false; break :blk true; }, .between => |x| columnsResolve(t, x.operand) and columnsResolve(t, x.low) and columnsResolve(t, x.high),
.cast => |x| columnsResolve(t, x.operand), .call => |c| blk: { for (c.args) |a| if (!columnsResolve(t, a)) break :blk false; break :blk true; }, .case_expr => |c| blk: { for (c.whens) |w| {
if (!columnsResolve(t, w.cond) or !columnsResolve(t, w.then)) break :blk false; } if (c.else_expr) |el| if (!columnsResolve(t, el)) break :blk false; break :blk true; }, else => true,
}; } fn supportedExpr(e: *sql.Expr) bool { return switch (e.*) { .column, .column_idx, .int, .float, .string, .null_lit => true, .star, .star_table, .subscript, .json_get, .window, .ordered_agg, .param, .at_zone, .at_local, .field, .scalar_sub, .prefix_op, .row => false,
.in_subquery => semi_mask != null, .exists => false, .binary => |b| (b.op != .regex and b.op != .regex_ne) and supportedExpr(b.lhs) and supportedExpr(b.rhs), .negate => |x| supportedExpr(x),
.bitnot => |x| supportedExpr(x), .not => |x| supportedExpr(x), .is_null => |x| supportedExpr(x.operand), .like => |x| supportedExpr(x.operand) and supportedExpr(x.pattern), .in_list => |x| blk: {
if (!supportedExpr(x.operand)) break :blk false; for (x.items) |it| if (!supportedExpr(it)) break :blk false; break :blk true; }, .between => |x| supportedExpr(x.operand) and supportedExpr(x.low) and supportedExpr(x.high),
.cast => |x| blk: { if (!supportedExpr(x.operand)) break :blk false; var buf: [32]u8 = undefined; const n = @min(x.type_name.len, buf.len); const ty = std.ascii.lowerString(buf[0..n], x.type_name[0..n]);
break :blk std.mem.indexOf(u8, ty, "int") != null or std.mem.indexOf(u8, ty, "float") != null or std.mem.indexOf(u8, ty, "double") != null; }, .call => |c| blk: { if (std.ascii.eqlIgnoreCase(c.name, "length")) {
if (c.args.len != 1 or !supportedExpr(c.args[0])) break :blk false; break :blk true; } if (std.ascii.eqlIgnoreCase(c.name, "regexp_replace") and c.args.len == 3 and c.args[1].* == .string and c.args[2].* == .string and
std.mem.eql(u8, c.args[1].string, "^https?://(?:www\\.)?([^/]+)/.*$") and std.mem.eql(u8, c.args[2].string, "\\1")) { for (c.args) |a| if (!supportedExpr(a)) break :blk false; break :blk true;
} if (std.ascii.eqlIgnoreCase(c.name, "extract") or std.ascii.eqlIgnoreCase(c.name, "date_trunc") or std.ascii.eqlIgnoreCase(c.name, "to_timestamp") or std.ascii.eqlIgnoreCase(c.name, "from_unixtime"))
{ for (c.args) |a| if (!supportedExpr(a)) break :blk false; break :blk true; } if (isAggName(c.name)) break :blk true; break :blk false; }, .case_expr => |c| blk: { if (c.else_expr == null) break :blk false;
for (c.whens) |w| { if (!supportedExpr(w.cond) or !supportedExpr(w.then)) break :blk false; } if (!supportedExpr(c.else_expr.?)) break :blk false; break :blk true; }, }; } fn rootColumnIndex(t: *const Table, e: *sql.Expr) ?usize {
return switch (e.*) { .column => |name| t.find(name), .column_idx => |ci| ci.idx, else => null, }; } fn colIndex(t: *const Table, e: *sql.Expr) ?usize { return rootColumnIndex(t, e);
} fn evalScalar(t: *const Table, e: *sql.Expr, row: usize) Scalar { switch (e.*) { .int => |v| return .{ .int = v }, .float => |v| return .{ .float = v }, .string => |s| return .{ .str = s },
.null_lit => return .null, .column => |name| { const ci = t.find(name) orelse return .{ .int = 0 }; return valueOf(t, ci, row); }, .column_idx => |c| return valueOf(t, c.idx, row),
.negate => |x| switch (evalScalar(t, x, row)) { .null => return .null, .int => |i| return .{ .int = -i }, .float => |f| return .{ .float = -f }, .str, .boolean => return .{ .int = 0 },
}, .not => |x| { if (boolUnknown(t, x, row)) return .null; return .{ .boolean = !evalBool(t, x, row) }; }, .is_null => |x| return .{ .boolean = if (x.negated) !boolNullCheck(t, x.operand, row) else boolNullCheck(t, x.operand, row) },
.like => |l| { if (scalarUnknown(t, l.operand, row) or scalarUnknown(t, l.pattern, row)) return .null; return .{ .boolean = evalBool(t, e, row) }; }, .in_list => |in| { if (scalarUnknown(t, in.operand, row)) return .null;
const v = evalScalar(t, in.operand, row); var found = false; var has_null = false; for (in.items) |it| { if (scalarUnknown(t, it, row)) { has_null = true; continue; } if (compareScalar(v, evalScalar(t, it, row), .eq)) {
found = true; break; } } if (!found and has_null) return .null; return .{ .boolean = if (in.negated) !found else found }; }, .between => |b| { if (scalarUnknown(t, b.operand, row) or scalarUnknown(t, b.low, row) or scalarUnknown(t, b.high, row)) return .null;
return .{ .boolean = evalBool(t, e, row) }; }, .binary => |b| return binaryScalar(t, b.op, evalScalar(t, b.lhs, row), evalScalar(t, b.rhs, row)), .cast => |c| { const v = evalScalar(t, c.operand, row); if (v == .null) return .null;
var buf: [32]u8 = undefined; const n = @min(c.type_name.len, buf.len); const ty = std.ascii.lowerString(buf[0..n], c.type_name[0..n]); if (std.mem.indexOf(u8, ty, "int") != null or std.mem.indexOf(u8, ty, "bigint") != null) {
return switch (v) { .null => .null, .int => v, .float => |f| .{ .int = @intFromFloat(f) }, .str => |x| .{ .int = std.fmt.parseInt(i64, x, 10) catch 0 }, .boolean => |b| .{ .int = @intFromBool(b) },
}; } if (std.mem.indexOf(u8, ty, "float") != null or std.mem.indexOf(u8, ty, "double") != null) { return switch (v) { .null => .null, .float => v, .int => |i| .{ .float = @floatFromInt(i) },
.str => |x| .{ .float = std.fmt.parseFloat(f64, x) catch 0 }, .boolean => |b| .{ .float = if (b) 1 else 0 }, }; } return .{ .str = switch (v) { .str => |x| x, else => "", } }; }, .case_expr => |ce| {
for (ce.whens) |w| { const cv = evalScalar(t, w.cond, row); const truth = switch (cv) { .null => false, .int => |x| x != 0, .float => |x| x != 0, .str => |x| x.len != 0, .boolean => |b| b,
}; if (truth) return evalScalar(t, w.then, row); } if (ce.else_expr) |el| return evalScalar(t, el, row); return .null; }, .call => |c| { if (std.ascii.eqlIgnoreCase(c.name, "regexp_replace") and c.args.len == 3 and
c.args[1].* == .string and c.args[2].* == .string and std.mem.eql(u8, c.args[1].string, "^https?://(?:www\\.)?([^/]+)/.*$") and std.mem.eql(u8, c.args[2].string, "\\1")) { const v = evalScalar(t, c.args[0], row); if (v == .null) return .null;
if (v == .str) { if (hostOfUrl(v.str)) |hh| return .{ .str = hh }; return v; } return .{ .str = "" }; } if (std.ascii.eqlIgnoreCase(c.name, "date_trunc") and c.args.len == 2 and c.args[0].* == .string)
{ const buf: *[32]u8 = &ts_buf; const v = evalScalar(t, c.args[1], row); if (v == .null) return .null; const secs: i64 = switch (v) { .int => |x| x, .float => |f| @intFromFloat(@floor(f)),
else => 0, }; var tr = secs; const unit = c.args[0].string; if (std.ascii.eqlIgnoreCase(unit, "minute")) { tr = secs - @mod(secs, 60); } else if (std.ascii.eqlIgnoreCase(unit, "hour")) {
tr = secs - @mod(secs, 3600); } else if (std.ascii.eqlIgnoreCase(unit, "day")) { tr = secs - @mod(secs, 86400); } else if (std.ascii.eqlIgnoreCase(unit, "month")) { const cv = civilOfDays(@divFloor(secs, 86400));
tr = daysOfCivil(cv.y, cv.m, 1) * 86400; } else if (std.ascii.eqlIgnoreCase(unit, "year")) { const cv = civilOfDays(@divFloor(secs, 86400)); tr = daysOfCivil(cv.y, 1, 1) * 86400; }
const days = @divFloor(tr, 86400); const sod: u32 = @intCast(tr - days * 86400); const cv = civilOfDays(days); const n = std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}", .{
@as(u32, @intCast(@max(cv.y, 0))), cv.m, cv.d, sod / 3600, (sod % 3600) / 60, sod % 60, }) catch ""; return .{ .str = n }; } if (std.ascii.eqlIgnoreCase(c.name, "length") and c.args.len == 1) {
const v = evalScalar(t, c.args[0], row); return switch (v) { .null => .null, .str => |s| .{ .int = @intCast(s.len) }, else => .{ .int = 0 }, }; } if ((std.ascii.eqlIgnoreCase(c.name, "to_timestamp") or
std.ascii.eqlIgnoreCase(c.name, "from_unixtime")) and c.args.len == 1) { const v = evalScalar(t, c.args[0], row); return switch (v) { .null => .null, .int => v, .float => |f| .{ .int = @intFromFloat(@floor(f)) },
else => .{ .int = 0 }, }; } if (std.ascii.eqlIgnoreCase(c.name, "extract") and c.args.len == 2 and c.args[0].* == .string) { const unit = c.args[0].string; const v = evalScalar(t, c.args[1], row); if (v == .null) return .null;
const secs: i64 = switch (v) { .int => |x| x, .float => |f| @intFromFloat(@floor(f)), else => 0, }; const days = @divFloor(secs, 86400); const sod: i64 = secs - days * 86400; if (std.ascii.eqlIgnoreCase(unit, "epoch")) return .{ .int = secs };
if (std.ascii.eqlIgnoreCase(unit, "hour")) return .{ .int = @divFloor(sod, 3600) }; if (std.ascii.eqlIgnoreCase(unit, "minute")) return .{ .int = @divFloor(sod, 60) - @divFloor(sod, 3600) * 60 };
if (std.ascii.eqlIgnoreCase(unit, "second")) return .{ .int = @mod(sod, 60) }; const civ = civilOfDays(days); if (std.ascii.eqlIgnoreCase(unit, "year")) return .{ .int = civ.y }; if (std.ascii.eqlIgnoreCase(unit, "month")) return .{ .int = civ.m };
if (std.ascii.eqlIgnoreCase(unit, "day")) return .{ .int = civ.d }; return .{ .int = 0 }; } return .{ .int = 0 }; }, else => return .{ .int = 0 }, } } fn intOf(v: Value) i64 { return switch (v) {
.int => |x| x, .boolean => |b| if (b) 1 else 0, .float => |f| @intFromFloat(f), else => 0, }; } fn valueOf(t: *const Table, ci: usize, row: usize) Scalar { if (t.isNull(ci, row)) return .null;
return switch (t.data[ci]) { .ints, .ints8, .ints16, .ints32 => .{ .int = t.data[ci].intAt(row) }, .floats => |a| .{ .float = a[row] }, .strs => |s| .{ .str = s.at(row) }, }; } fn scalarTruthy(v: Scalar) bool {
return switch (v) { .null => false, .int => |x| x != 0, .float => |x| x != 0, .str => |x| x.len != 0, .boolean => |b| b, }; } fn binaryScalar(t: *const Table, op: sql.BinOp, l: Scalar, r: Scalar) Scalar {
if (op == .and_op) { if ((l != .null and !scalarTruthy(l)) or (r != .null and !scalarTruthy(r))) return .{ .boolean = false }; if (l == .null or r == .null) return .null; return .{ .boolean = true };
} if (op == .or_op) { if ((l != .null and scalarTruthy(l)) or (r != .null and scalarTruthy(r))) return .{ .boolean = true }; if (l == .null or r == .null) return .null; return .{ .boolean = false };
} if (l == .null or r == .null) return .null; switch (op) { .add => { if (l == .int and r == .int) return .{ .int = l.int + r.int }; return .{ .float = l.asF() + r.asF() }; }, .sub => {
if (l == .int and r == .int) return .{ .int = l.int - r.int }; return .{ .float = l.asF() - r.asF() }; }, .mul => { if (l == .int and r == .int) return .{ .int = l.int * r.int }; return .{ .float = l.asF() * r.asF() };
}, .div => { if (l == .int and r == .int and r.int != 0) return .{ .int = @divTrunc(l.int, r.int) }; const d = r.asF(); if (d == 0) return .null; return .{ .float = l.asF() / d };
}, .mod => { if (l == .int and r == .int and r.int != 0) return .{ .int = @rem(l.int, r.int) }; return .null; }, .eq, .neq, .lt, .gt, .le, .ge => return .{ .boolean = compareScalar(l, r, op) },
else => return .null, } _ = t; } fn compareScalar(a: Scalar, b: Scalar, op: sql.BinOp) bool { if (a == .null or b == .null) return false; if (a == .str or b == .str) { if (a == .int and b == .str) return compareScalar(a, .{ .int = std.fmt.parseInt(i64, std.mem.trim(u8, b.str, " \t\r\n"), 10) catch 0 }, op);
if (a == .str and b == .int) return compareScalar(.{ .int = std.fmt.parseInt(i64, std.mem.trim(u8, a.str, " \t\r\n"), 10) catch 0 }, b, op); if (a == .float and b == .str) return compareScalar(a, .{ .float = std.fmt.parseFloat(f64, std.mem.trim(u8, b.str, " \t\r\n")) catch 0 }, op);
if (a == .str and b == .float) return compareScalar(.{ .float = std.fmt.parseFloat(f64, std.mem.trim(u8, a.str, " \t\r\n")) catch 0 }, b, op); if (a != .str or b != .str) return false;
const ord = std.mem.order(u8, a.str, b.str); return switch (op) { .eq => ord == .eq, .neq => ord != .eq, .lt => ord == .lt, .gt => ord == .gt, .le => ord != .gt, .ge => ord != .lt,
else => false, }; } if (a == .int and b == .int) { return switch (op) { .eq => a.int == b.int, .neq => a.int != b.int, .lt => a.int < b.int, .gt => a.int > b.int, .le => a.int <= b.int,
.ge => a.int >= b.int, else => false, }; } const x = a.asF(); const y = b.asF(); return switch (op) { .eq => x == y, .neq => x != y, .lt => x < y, .gt => x > y, .le => x <= y, .ge => x >= y,
else => false, }; } fn scalarUnknown(t: *const Table, e: *sql.Expr, row: usize) bool { return switch (e.*) { .null_lit => true, .column => |name| blk: { const ci = t.find(name) orelse break :blk false; break :blk t.isNull(ci, row);
}, .column_idx => |c| t.isNull(c.idx, row), else => false, }; } fn boolUnknown(t: *const Table, e: *sql.Expr, row: usize) bool { switch (e.*) { .binary => |b| { if (b.op == .and_op or b.op == .or_op) return false;
if (rootColumnIndex(t, b.lhs)) |c| { if (c < t.cols.len and t.isNull(c, row)) return true; } if (rootColumnIndex(t, b.rhs)) |c| { if (c < t.cols.len and t.isNull(c, row)) return true;
} return false; }, .in_list => |x| { if (rootColumnIndex(t, x.operand)) |c| { if (c < t.cols.len and t.isNull(c, row)) return true; } return false; }, .like => |x| { if (rootColumnIndex(t, x.operand)) |c| {
if (c < t.cols.len and t.isNull(c, row)) return true; } return false; }, .not => |x| return boolUnknown(t, x, row), .is_null => return false, else => return false, } } fn evalBool(t: *const Table, e: *sql.Expr, row: usize) bool {
switch (e.*) { .binary => |b| switch (b.op) { .and_op => return evalBool(t, b.lhs, row) and evalBool(t, b.rhs, row), .or_op => return evalBool(t, b.lhs, row) or evalBool(t, b.rhs, row),
else => return compareScalar(evalScalar(t, b.lhs, row), evalScalar(t, b.rhs, row), b.op), }, .not => |x| { if (boolUnknown(t, x, row)) return false; return !evalBool(t, x, row); },
.is_null => |x| { const is_n = boolNullCheck(t, x.operand, row); return if (x.negated) !is_n else is_n; }, .like => |l| { if (l.pattern.* == .string) { const lit = l.pattern.string;
const s = switch (l.operand.*) { .column_idx => |c| if (t.data[c.idx] == .strs) t.data[c.idx].strs.at(row) else null, .column => |name| blk: { const ci = t.find(name) orelse break :blk null;
break :blk if (t.data[ci] == .strs) t.data[ci].strs.at(row) else null; }, else => null, }; if (s) |str| { const m = likeMatch(str, lit); return if (l.negated) !m else m; } } const v = evalScalar(t, l.operand, row);
const p = evalScalar(t, l.pattern, row); if (v != .str or p != .str) return false; const m = likeMatch(v.str, p.str); return if (l.negated) !m else m; }, .in_list => |in| { const operand_ci: ?usize = switch (in.operand.*) {
.column => |name| t.find(name), .column_idx => |c| c.idx, else => null, }; if (operand_ci) |ci| { if (ci < t.cols.len and t.isNull(ci, row)) return false; } const v = evalScalar(t, in.operand, row);
var found = false; var has_null = false; for (in.items) |it| { if (it.* == .null_lit) { has_null = true; continue; } if (compareScalar(v, evalScalar(t, it, row), .eq)) { found = true; break;
} } if (in.negated and has_null) return false; return if (in.negated) !found else found; }, .between => |b| { const v = evalScalar(t, b.operand, row); const lo = evalScalar(t, b.low, row);
const hi = evalScalar(t, b.high, row); const ok = compareScalar(v, lo, .ge) and compareScalar(v, hi, .le); return if (b.negated) !ok else ok; }, else => { const v = evalScalar(t, e, row);
return switch (v) { .null => false, .int => |i| i != 0, .float => |f| f != 0, .str => |s| s.len > 0, .boolean => |b| b, }; }, } } fn boolNullCheck(t: *const Table, e: *sql.Expr, row: usize) bool {
return switch (e.*) { .null_lit => true, .column => |name| blk: { const ci = t.find(name) orelse break :blk false; break :blk t.isNull(ci, row); }, .column_idx => |c| t.isNull(c.idx, row),
else => false, }; } const Sel = struct { list: ?[]const u32 = null, n: usize = 0, fn len(self: Sel) usize { return if (self.list) |l| l.len else self.n; } fn at(self: Sel, i: usize) u32 {
return if (self.list) |l| l[i] else @intCast(i); } }; const FastPred = union(enum) { like: struct { ci: u32, lit: []const u8, negated: bool }, nonempty: struct { ci: u32, want_nonempty: bool },
dict_eq: struct { ci: u32, id: i64, negated: bool }, int_cmp: struct { ci: u32, op: sql.BinOp, k: i64 }, int_in: struct { ci: u32, vals: []const i64 }, dict_rank: struct { ci: u32, lo: i64, hi: i64 },
}; fn dictRankPos(t: *const Table, ci: usize, lit: []const u8) ?struct { k: usize, exists: bool } { if (ci >= t.enc.len) return null; const e = t.enc[ci] orelse return null; if (e.rank.len == 0 or e.byrank.len != e.rank.len) return null;
const strs = t.data[ci].strs; var lo: usize = 0; var hi: usize = e.byrank.len; while (lo < hi) { const mid = lo + (hi - lo) / 2; const s = strs.at(e.first[e.byrank[mid]]); if (std.mem.order(u8, s, lit) == .lt) lo = mid + 1 else hi = mid;
} const exists = lo < e.byrank.len and std.mem.eql(u8, strs.at(e.first[e.byrank[lo]]), lit); return .{ .k = lo, .exists = exists }; } fn collectFastPreds(t: *const Table, e: *sql.Expr, list: *std.ArrayList(FastPred), alloc: std.mem.Allocator) !bool {
switch (e.*) { .binary => |b| { if (b.op == .and_op) { if (!try collectFastPreds(t, b.lhs, list, alloc)) return false; return try collectFastPreds(t, b.rhs, list, alloc); } if (intCmpSpec(t, e)) |spec| {
try list.append(alloc, .{ .int_cmp = .{ .ci = @intCast(spec.ci), .op = spec.op, .k = spec.k } }); return true; } if (b.op == .neq or b.op == .eq) { var col_side: ?*sql.Expr = null;
var str_side: ?*sql.Expr = null; if (b.lhs.* == .string) { str_side = b.lhs; col_side = b.rhs; } else if (b.rhs.* == .string) { str_side = b.rhs; col_side = b.lhs; } if (col_side != null) {
const ci: usize = switch (col_side.?.*) { .column_idx => |c| c.idx, .column => |name| t.find(name) orelse return false, else => return false, }; if (ci >= t.cols.len or t.data[ci] != .strs) return false;
const lit = str_side.?.string; if (lit.len == 0) { try list.append(alloc, .{ .nonempty = .{ .ci = @intCast(ci), .want_nonempty = b.op == .neq } }); return true; } if (ci < t.enc.len and t.enc[ci] != null) {
const enc = t.enc[ci].?; const sd = t.data[ci].strs; var id: i64 = -1; for (enc.first, 0..) |row, k| { if (std.mem.eql(u8, sd.at(row), lit)) { id = @intCast(k); break; } } try list.append(alloc, .{ .dict_eq = .{ .ci = @intCast(ci), .id = id, .negated = b.op == .neq } });
return true; } } } if (b.op == .lt or b.op == .le or b.op == .gt or b.op == .ge or b.op == .eq) { var col_side: ?*sql.Expr = null; var str_side: ?*sql.Expr = null; var flip = false;
if (b.lhs.* == .string) { str_side = b.lhs; col_side = b.rhs; flip = true; } else if (b.rhs.* == .string) { str_side = b.rhs; col_side = b.lhs; } if (col_side != null) { const ci: usize = switch (col_side.?.*) {
.column_idx => |c| c.idx, .column => |name| t.find(name) orelse return false, else => return false, }; if (ci >= t.cols.len or t.data[ci] != .strs) return false; const rp = dictRankPos(t, ci, str_side.?.string) orelse return false;
const ndv: i64 = @intCast(t.enc[ci].?.byrank.len); const k: i64 = @intCast(rp.k); const op: sql.BinOp = if (!flip) b.op else switch (b.op) { .lt => .gt, .le => .ge, .gt => .lt, .ge => .le,
else => b.op, }; var lo: i64 = 0; var hi: i64 = ndv - 1; switch (op) { .eq => { lo = k; hi = if (rp.exists) k else -1; }, .lt => hi = k - 1, .le => hi = if (rp.exists) k else k - 1,
.gt => lo = if (rp.exists) k + 1 else k, .ge => lo = k, else => return false, } try list.append(alloc, .{ .dict_rank = .{ .ci = @intCast(ci), .lo = lo, .hi = hi } }); return true;
} } return false; }, .in_list => |x| { if (x.negated) return false; const ci: usize = switch (x.operand.*) { .column_idx => |c| c.idx, .column => |name| t.find(name) orelse return false,
else => return false, }; if (ci >= t.cols.len or !t.data[ci].isInt() or x.items.len > 32) return false; const vals = try alloc.alloc(i64, x.items.len); for (x.items, 0..) |it, k| switch (it.*) {
.int => |v| vals[k] = v, .negate => |in| switch (in.*) { .int => |v| vals[k] = -v, else => return false, }, else => return false, }; try list.append(alloc, .{ .int_in = .{ .ci = @intCast(ci), .vals = vals } });
return true; }, .like => |l| { if (l.pattern.* != .string) return false; const ci: usize = switch (l.operand.*) { .column_idx => |c| c.idx, .column => |name| t.find(name) orelse return false,
else => return false, }; if (t.data[ci] != .strs) return false; const lit = l.pattern.string; if (lit.len < 3 or lit[0] != '%' or lit[lit.len - 1] != '%') return false; const inner = lit[1 .. lit.len - 1];
for (inner) |ch| if (ch == '%' or ch == '_') return false; try list.append(alloc, .{ .like = .{ .ci = @intCast(ci), .lit = inner, .negated = l.negated } }); return true; }, else => return false,
} } fn filterPredChain(t: *Table, alloc: std.mem.Allocator, preds: []const FastPred, scoped: ?[]const u32, out: *std.ArrayList(u32)) !void { const n = if (scoped) |rs| rs.len else t.nrows; const nthreads = filterThreads(); const W = struct {
t: *Table, preds: []const FastPred, scoped: ?[]const u32, start: usize, end: usize, out: std.ArrayList(u32) = .empty, alloc: std.mem.Allocator, fn run(self: *@This()) void { var k = self.start; while (k < self.end) : (k += 1) {
const i: usize = if (self.scoped) |rs| rs[k] else k;
var ok = true; for (self.preds) |p| { switch (p) { .int_cmp => |c| { if (c.ci >= self.t.data.len or !self.t.data[c.ci].isInt()) { ok = false; break; } if (c.ci < self.t.valid.len and self.t.valid[c.ci] != null and self.t.isNull(c.ci, i)) {
ok = false; break; } const v = self.t.data[c.ci].intAt(i); const hit = switch (c.op) { .eq => v == c.k, .neq => v != c.k, .lt => v < c.k, .le => v <= c.k, .gt => v > c.k, .ge => v >= c.k,
else => false, }; if (!hit) { ok = false; break; } }, .dict_eq => |d| { if (d.ci >= self.t.enc.len or self.t.enc[d.ci] == null) { ok = false; break; } if (d.ci < self.t.valid.len and self.t.valid[d.ci] != null and self.t.isNull(d.ci, i)) {
ok = false; break; } const hit = if (d.id < 0) false else self.t.enc[d.ci].?.ids[i] == @as(u32, @intCast(d.id)); if (hit == d.negated) { ok = false; break; } }, .like => |l| { const hay = self.t.data[l.ci].strs.at(i);
const hit = containsSub(hay, l.lit); if (hit == l.negated) { ok = false; break; } }, .int_in => |c| { const v = self.t.data[c.ci].intAt(i); var hit = false; for (c.vals) |x| { if (v == x) {
hit = true; break; } } if (!hit) { ok = false; break; } }, .dict_rank => |d| { if (d.ci >= self.t.enc.len or self.t.enc[d.ci] == null) { ok = false; break; } if (d.ci < self.t.valid.len and self.t.valid[d.ci] != null and self.t.isNull(d.ci, i)) {
ok = false; break; } const e = self.t.enc[d.ci].?; const r = e.rank[e.ids[i]]; if (r < d.lo or r > d.hi) { ok = false; break; } }, .nonempty => |ne| { const hay = self.t.data[ne.ci].strs.at(i);
const nonempty = hay.len != 0; if (nonempty != ne.want_nonempty) { ok = false; break; } }, } } if (ok) self.out.append(self.alloc, @intCast(i)) catch return; } } }; const chunk = (n + nthreads - 1) / nthreads;
var arenas = try alloc.alloc(std.heap.ArenaAllocator, nthreads); defer alloc.free(arenas); var workers = try alloc.alloc(W, nthreads); defer alloc.free(workers); var threads = try alloc.alloc(?std.Thread, nthreads); defer alloc.free(threads);
for (0..nthreads) |i| { const s0 = i * chunk; const e0 = @min(s0 + chunk, n); arenas[i] = std.heap.ArenaAllocator.init(std.heap.page_allocator); workers[i] = .{ .t = t, .preds = preds, .scoped = scoped, .start = s0, .end = e0, .alloc = arenas[i].allocator() };
threads[i] = null; threads[i] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, W.run, .{&workers[i]}) catch null; if (threads[i] == null and s0 < e0) W.run(&workers[i]); } for (0..nthreads) |i| if (threads[i]) |th| th.join();
for (workers, 0..) |*w, i| { try out.appendSlice(alloc, w.out.items); arenas[i].deinit(); } } fn gatherAnd(e: *sql.Expr, list: *std.ArrayList(*sql.Expr), alloc: std.mem.Allocator) !void {
if (e.* == .binary and e.binary.op == .and_op) { try gatherAnd(e.binary.lhs, list, alloc); try gatherAnd(e.binary.rhs, list, alloc); return; } try list.append(alloc, e); } fn filterIndexedConjunct(t: *Table, alloc: std.mem.Allocator, e: *sql.Expr, out: *std.ArrayList(u32)) !bool {
if (e.* != .binary or e.binary.op != .and_op) return false; var list = std.ArrayList(*sql.Expr).empty; defer list.deinit(alloc); try gatherAnd(e, &list, alloc); for (0..t.cols.len) |ci| {
if (ci >= t.keyidx.len) continue; const idx = t.keyidx[ci] orelse continue; var lo: i64 = std.math.minInt(i64); var hi: i64 = std.math.maxInt(i64); var used_lo: ?usize = null; var used_hi: ?usize = null;
for (list.items, 0..) |c, j| { const sp = intCmpSpec(t, c) orelse continue; if (sp.ci != ci) continue; switch (sp.op) { .eq => { lo = sp.k; hi = sp.k; used_lo = j; used_hi = j; },
.gt => { if (sp.k == std.math.maxInt(i64)) { out.items.len = 0; return true; } lo = sp.k + 1; used_lo = j; }, .ge => { lo = sp.k; used_lo = j; }, .lt => { if (sp.k == std.math.minInt(i64)) {
out.items.len = 0; return true; } hi = sp.k - 1; used_hi = j; }, .le => { hi = sp.k; used_hi = j; }, else => {}, } } if (used_lo == null and used_hi == null) continue; if (lo > hi) {
out.items.len = 0; return true; } const nkeys = idx.countKeysInRange(lo, hi); const avg_posting: usize = if (idx.keys.len > 0) idx.rows.len / idx.keys.len else 0; const est: usize = nkeys * @max(avg_posting, 1);
const n: f64 = @floatFromInt(@max(t.nrows, 1)); const matches: f64 = @floatFromInt(est); const keys_f: f64 = @floatFromInt(@max(nkeys, 1)); const scan_cost = n * scanRowCost(); const index_cost = cal_index_probe + matches * (cal_index_row + cal_query_str) +
keys_f * COST_INDEX_KEY_NS + @log(keys_f + 1.0) * 64.0; const use_index = index_cost < scan_cost; var eqs: [32]usize = undefined; var neqs: usize = 0; if (lo == hi and ci < t.enc.len and t.enc[ci] != null) {
eqs[0] = ci; neqs = 1; } for (list.items, 0..) |c2, j| { if (j == used_lo or j == used_hi) continue; const sp2 = intCmpSpec(t, c2) orelse continue; if (sp2.op != .eq) continue; var dup = false;
for (eqs[0..neqs]) |ec| { if (ec == sp2.ci) { dup = true; break; } } if (!dup and neqs < eqs.len) { eqs[neqs] = sp2.ci; neqs += 1; } } for (0..neqs) |i| { for (i + 1..neqs) |j| _ = t.requestPairNdv(alloc, eqs[i], eqs[j]);
} const m3 = @min(neqs, 4); for (0..m3) |i| { for (i + 1..m3) |j| { for (j + 1..m3) |k| _ = t.requestTripleNdv(alloc, eqs[i], eqs[j], eqs[k]); } } var joint_cols: [32]usize = undefined;
var joint_n: usize = 0; var joint_ndv: usize = 0; var joint_triple = false; var joint_set = false; if (neqs >= 2) { const sn = t.requestMultiNdv(alloc, eqs[0..neqs]); if (sn > 0) {
joint_ndv = sn; joint_n = neqs; for (eqs[0..neqs], 0..) |c, i| joint_cols[i] = c; joint_set = true; } } if (joint_ndv == 0 and neqs >= 3) { for (0..m3) |i| { for (i + 1..m3) |j| {
for (j + 1..m3) |k| { const v = t.requestTripleNdv(alloc, eqs[i], eqs[j], eqs[k]); if (v > 0 and (joint_ndv == 0 or v < joint_ndv)) { joint_ndv = v; joint_n = 3; joint_cols[0] = eqs[i]; joint_cols[1] = eqs[j];
joint_cols[2] = eqs[k]; joint_triple = true; } } } } } if (joint_ndv == 0 and neqs >= 2) { for (0..neqs) |i| { for (i + 1..neqs) |j| { const v = t.requestPairNdv(alloc, eqs[i], eqs[j]);
if (v > 0 and (joint_ndv == 0 or v < joint_ndv)) { joint_ndv = v; joint_n = 2; joint_cols[0] = eqs[i]; joint_cols[1] = eqs[j]; } } } } var joint_ok = joint_ndv > 0; if (joint_ok) {
for (joint_cols[0..joint_n]) |jc| { if (jc >= t.enc.len or t.enc[jc] == null) joint_ok = false; } } var sel_total: f64 = if (n > 0) @as(f64, @floatFromInt(est)) / n else 1.0; if (joint_ok) {
var bound_in = false; for (joint_cols[0..joint_n]) |jc| { if (jc == ci) bound_in = true; } const nd_bound: f64 = if (bound_in) @floatFromInt(@max(t.enc[ci].?.first.len, 1)) else 1.0;
const jn: f64 = @floatFromInt(joint_ndv); const joint_rows = if (bound_in) @as(f64, @floatFromInt(est)) * nd_bound / jn else @as(f64, @floatFromInt(est)) / jn; sel_total = joint_rows / n;
} var residual_n: usize = 0; for (list.items, 0..) |c2, j| { if (j == used_lo or j == used_hi) continue; const sp2 = intCmpSpec(t, c2) orelse continue; var in_joint = false; for (joint_cols[0..joint_n]) |jc| {
if (jc == sp2.ci) in_joint = true; } if (in_joint) continue; if (lo == hi and sp2.ci == ci) continue; residual_n += 1; const ndv2: f64 = if (sp2.ci < t.enc.len and t.enc[sp2.ci] != null)
@floatFromInt(t.enc[sp2.ci].?.first.len) else @floatFromInt(@max(t.nrows / 100, 1)); sel_total *= switch (sp2.op) { .eq => if (ndv2 > 0) 1.0 / ndv2 else 0.3, else => 0.3, }; } const est_total: usize = @intFromFloat(@max(sel_total, 0.0) * n);
if (std.c.getenv("ZHDB_EXPLAIN") != null) { std.debug.print("[plan] and-pushdown col={d} lo={d} hi={d} est_index={d} est_total={d} multi_ndv={s} joint_cols={d} index_cost={d:.0} scan_cost={d:.0} -> {s} (then {d} residual preds)\n", .{
ci, lo, hi, est, est_total, if (!joint_ok) "independence" else if (joint_set) "jointN" else if (joint_triple) "joint3" else "joint", joint_n, index_cost, scan_cost, if (use_index) "index-range" else "scan", residual_n,
}); } if (!use_index) continue; try idx.range(alloc, lo, hi, out); var w: usize = 0; for (out.items) |rid| { var keep = true; for (list.items, 0..) |c2, j| { if (j == used_lo or j == used_hi) continue;
if (!evalBool(t, c2, rid)) { keep = false; break; } } if (keep) { out.items[w] = rid; w += 1; } } out.items.len = w; return true; } return false; } const COST_SCAN_ROW_NS: f64 = 4.6;
const COST_INDEX_PROBE_NS: f64 = 1000.0; const COST_INDEX_ROW_NS: f64 = 18.0; const COST_INDEX_KEY_NS: f64 = 40.0; const COST_STR_RAW_NS: f64 = 0.60; const COST_STR_DICT_NS: f64 = 0.12;
var cal_scan_row: f64 = COST_SCAN_ROW_NS; var cal_index_row: f64 = COST_INDEX_ROW_NS; var cal_index_probe: f64 = COST_INDEX_PROBE_NS; var cal_str_raw: f64 = COST_STR_RAW_NS; var cal_str_dict: f64 = COST_STR_DICT_NS;
var cal_query_str: f64 = 0.0; var last_query_nstr: u32 = 0; var last_query_dict: bool = false; threadlocal var semi_ci: ?usize = null; threadlocal var semi_mask: ?[]const u8 = null; threadlocal var semi_negated: bool = false;
threadlocal var semi_has_null: bool = false; threadlocal var semi_est_rows: usize = 0; pub fn setSemi(ci: usize, mask: []const u8, negated: bool, has_null: bool) void { semi_ci = ci; semi_mask = mask;
semi_negated = negated; semi_has_null = has_null; } pub fn clearSemi() void { semi_ci = null; semi_mask = null; semi_negated = false; semi_has_null = false; } pub fn setSemiEstimate(n: usize) void {
semi_est_rows = n; } fn hasInSubquery(e: *sql.Expr) bool { return switch (e.*) { .in_subquery => true, .exists => false, .binary => |b| hasInSubquery(b.lhs) or hasInSubquery(b.rhs),
.negate => |x| hasInSubquery(x), .not => |x| hasInSubquery(x), .is_null => |x| hasInSubquery(x.operand), .like => |x| hasInSubquery(x.operand) or hasInSubquery(x.pattern), .in_list => |x| blk: {
if (hasInSubquery(x.operand)) break :blk true; for (x.items) |it| if (hasInSubquery(it)) break :blk true; break :blk false; }, .between => |x| hasInSubquery(x.operand) or hasInSubquery(x.low) or hasInSubquery(x.high),
.call => |c| blk: { for (c.args) |a| if (hasInSubquery(a)) break :blk true; break :blk false; }, .case_expr => |c| blk: { for (c.whens) |w| if (hasInSubquery(w.cond) or hasInSubquery(w.then)) break :blk true;
if (c.else_expr) |x| if (hasInSubquery(x)) break :blk true; break :blk false; }, .cast => |x| hasInSubquery(x.operand), else => false, }; } pub fn setCosts(scan_row: f64, index_row: f64, index_probe: f64) void {
cal_scan_row = scan_row; cal_index_row = index_row; cal_index_probe = index_probe; } pub fn setStrCosts(raw_row: f64, dict_row: f64) void { cal_str_raw = raw_row; cal_str_dict = dict_row;
} pub fn queryStrShape() struct { nstr: u32, dict: bool } { return .{ .nstr = last_query_nstr, .dict = last_query_dict }; } fn scanRowCost() f64 { return cal_scan_row + cal_query_str;
} fn filterIntCmpNarrow(comptime T: type, t: *Table, alloc: std.mem.Allocator, ci: usize, vals: []const T, op: sql.BinOp, k: i64, out: *std.ArrayList(u32)) !void { const n = t.nrows;
const nthreads = filterThreads(); const W = struct { vals: []const T, op: sql.BinOp, k: i64, start: usize, end: usize, stats: ?[]const BlockStat, block_rows: usize, out: std.ArrayList(u32) = .empty,
alloc: std.mem.Allocator, fn blockMayMatch(self: *@This(), b: usize) bool { const st = self.stats orelse return true; if (b >= st.len) return true; const sop: storage.Op = switch (self.op) {
.eq => .eq, .neq => .neq, .lt => .lt, .gt => .gt, .le => .le, .ge => .ge, else => return true, }; return storage.rangeMayMatch(st[b].min, st[b].max, sop, self.k); } fn run(self: *@This()) void {
const br = self.block_rows; var b = self.start / br; while (b * br < self.end) : (b += 1) { const bs = @max(b * br, self.start); const be = @min((b + 1) * br, self.end); if (!self.blockMayMatch(b)) continue;
const lanes = 16 / @sizeOf(T);
const V = @Vector(lanes, T);
const Bits = switch (lanes) { 4 => u4, 8 => u8, 16 => u16, else => @compileError("unexpected narrow filter width") };
if (self.k < std.math.minInt(T) or self.k > std.math.maxInt(T)) {
    var i = bs; while (i < be) : (i += 1) { const v: i64 = self.vals[i]; const keep = switch (self.op) { .eq => v == self.k, .neq => v != self.k, .lt => v < self.k, .gt => v > self.k,
    .le => v <= self.k, .ge => v >= self.k, else => false, }; if (keep) self.out.append(self.alloc, @intCast(i)) catch return; }
} else {
    const kv: V = @splat(@intCast(self.k));
    var i = bs;
    while (i + lanes <= be) : (i += lanes) {
        const v: V = self.vals[i..][0..lanes].*;
        const m: @Vector(lanes, bool) = switch (self.op) { .eq => v == kv, .neq => v != kv, .lt => v < kv, .gt => v > kv,
            .le => v <= kv, .ge => v >= kv, else => unreachable };
        var bits: Bits = @bitCast(m);
        while (bits != 0) {
            const off: usize = @ctz(bits);
            self.out.append(self.alloc, @intCast(i + off)) catch return;
            bits &= bits - 1;
        }
    }
    while (i < be) : (i += 1) { const v: i64 = self.vals[i]; const keep = switch (self.op) { .eq => v == self.k, .neq => v != self.k, .lt => v < self.k, .gt => v > self.k,
    .le => v <= self.k, .ge => v >= self.k, else => false, }; if (keep) self.out.append(self.alloc, @intCast(i)) catch return; }
} } } }; const chunk = (n + nthreads - 1) / nthreads; const stats = t.stats[ci];
var arenas = try alloc.alloc(std.heap.ArenaAllocator, nthreads); defer alloc.free(arenas); var workers = try alloc.alloc(W, nthreads); defer alloc.free(workers); var threads = try alloc.alloc(?std.Thread, nthreads); defer alloc.free(threads);
for (0..nthreads) |i| { const s0 = i * chunk; const e0 = @min(s0 + chunk, n); arenas[i] = std.heap.ArenaAllocator.init(std.heap.page_allocator); workers[i] = .{ .vals = vals, .op = op, .k = k, .start = s0, .end = e0, .alloc = arenas[i].allocator(), .stats = stats, .block_rows = t.block_rows };
threads[i] = null; threads[i] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, W.run, .{&workers[i]}) catch null; if (threads[i] == null and s0 < e0) W.run(&workers[i]); } for (0..nthreads) |i| if (threads[i]) |th| th.join();
for (workers, 0..) |*w, i| { try out.appendSlice(alloc, w.out.items); arenas[i].deinit(); } } fn filterIntCmp(t: *Table, alloc: std.mem.Allocator, ci: usize, op: sql.BinOp, k: i64, out: *std.ArrayList(u32)) !void {
switch (t.data[ci]) { .ints8 => |a| return filterIntCmpNarrow(i8, t, alloc, ci, a, op, k, out), .ints16 => |a| return filterIntCmpNarrow(i16, t, alloc, ci, a, op, k, out), .ints32 => |a| return filterIntCmpNarrow(i32, t, alloc, ci, a, op, k, out),
.ints => {}, else => return, } const vals: []const i64 = t.data[ci].ints; if (t.keyidx.len > ci) { if (t.keyidx[ci]) |idx| { if (op != .neq) { var lo: i64 = std.math.minInt(i64); var hi: i64 = std.math.maxInt(i64);
var empty = false; switch (op) { .eq => { lo = k; hi = k; }, .lt => { if (k == std.math.minInt(i64)) empty = true else hi = k - 1; }, .le => hi = k, .gt => { if (k == std.math.maxInt(i64)) empty = true else lo = k + 1;
}, .ge => lo = k, else => {}, } if (empty) return; const nkeys = idx.countKeysInRange(lo, hi); const avg_posting: usize = if (idx.keys.len > 0) idx.rows.len / idx.keys.len else 0;
const est: usize = nkeys * @max(avg_posting, 1); const n: f64 = @floatFromInt(@max(t.nrows, 1)); const matches: f64 = @floatFromInt(est); const keys_f: f64 = @floatFromInt(@max(nkeys, 1));
const scan_cost = n * scanRowCost(); const index_cost = cal_index_probe + matches * (cal_index_row + cal_query_str) + keys_f * COST_INDEX_KEY_NS + @log(keys_f + 1.0) * 64.0; const use_index = index_cost < scan_cost;
if (std.c.getenv("ZHDB_EXPLAIN") != null) { std.debug.print("[plan] filter col={d} op={s} rows={d} est={d} sel={d:.3} index_cost={d:.0} scan_cost={d:.0} -> {s}\n", .{ ci, @tagName(op), t.nrows, est, matches / n, index_cost, scan_cost, if (use_index) "index-range" else "scan",
}); } if (!use_index) { } else { var tmp = std.ArrayList(u32).empty; defer tmp.deinit(alloc); try idx.range(alloc, lo, hi, &tmp); std.mem.sort(u32, tmp.items, {}, std.sort.asc(u32));
const before = out.items.len; for (tmp.items) |rid| { const v = vals[rid]; const keep = switch (op) { .eq => v == k, .lt => v < k, .le => v <= k, .gt => v > k, .ge => v >= k, else => false,
}; if (keep) try out.append(alloc, rid); } if (std.c.getenv("ZHDB_EXPLAIN") != null) std.debug.print("[plan] index-range actual={d} (est={d})\n", .{ out.items.len - before, est });
return; } } } } const n = t.nrows; const V = @Vector(2, i64); const kv: V = @splat(k); const nthreads = filterThreads(); const W = struct { vals: []const i64, kv: V, op: sql.BinOp,
start: usize, end: usize, stats: ?[]const BlockStat, valid: ?[]const u8, block_rows: usize, out: std.ArrayList(u32) = .empty, alloc: std.mem.Allocator, fn blockMayMatch(self: *@This(), b: usize) bool {
const st = self.stats orelse return true; if (b >= st.len) return true; const kk = self.kv[0]; const sop: storage.Op = switch (self.op) { .eq => .eq, .neq => .neq, .lt => .lt, .gt => .gt,
.le => .le, .ge => .ge, else => return true, }; return storage.rangeMayMatch(st[b].min, st[b].max, sop, kk); } fn run(self: *@This()) void { if (self.stats != null) { const br = self.block_rows;
var b = self.start / br; while (b * br < self.end) : (b += 1) { const bs = @max(b * br, self.start); const be = @min((b + 1) * br, self.end); if (!self.blockMayMatch(b)) continue;
var i = bs; while (i < be) : (i += 1) { if (self.valid) |vf| { if (vf[i] == 0) continue; } const v = self.vals[i]; const keep = switch (self.op) { .eq => v == self.kv[0], .neq => v != self.kv[0],
.lt => v < self.kv[0], .gt => v > self.kv[0], .le => v <= self.kv[0], .ge => v >= self.kv[0], else => unreachable, }; if (keep) self.out.append(self.alloc, @intCast(i)) catch return;
} } return; } var i = self.start; while (i + 2 <= self.end) : (i += 2) { if (self.valid) |vf| { if ((vf[i / 8] >> @intCast(i % 8)) & 1 == 0) continue; } const v: V = self.vals[i..][0..2].*;
const m: @Vector(2, bool) = switch (self.op) { .eq => v == self.kv, .neq => v != self.kv, .lt => v < self.kv, .gt => v > self.kv, .le => v <= self.kv, .ge => v >= self.kv, else => unreachable,
}; const bits: u2 = @bitCast(m); if (bits & 1 != 0) self.out.append(self.alloc, @intCast(i)) catch return; if (bits & 2 != 0) self.out.append(self.alloc, @intCast(i + 1)) catch return;
} while (i < self.end) : (i += 1) { const v = self.vals[i]; const keep = switch (self.op) { .eq => v == self.kv[0], .neq => v != self.kv[0], .lt => v < self.kv[0], .gt => v > self.kv[0],
.le => v <= self.kv[0], .ge => v >= self.kv[0], else => unreachable, }; if (keep) self.out.append(self.alloc, @intCast(i)) catch return; } } }; const chunk = (n + nthreads - 1) / nthreads;
const stats = t.stats[ci]; var arenas = try alloc.alloc(std.heap.ArenaAllocator, nthreads); defer alloc.free(arenas); var workers = try alloc.alloc(W, nthreads); defer alloc.free(workers);
var threads = try alloc.alloc(?std.Thread, nthreads); defer alloc.free(threads); for (0..nthreads) |i| { const s0 = i * chunk; const e0 = @min(s0 + chunk, n); arenas[i] = std.heap.ArenaAllocator.init(std.heap.page_allocator);
workers[i] = .{ .vals = vals, .kv = kv, .op = op, .start = s0, .end = e0, .alloc = arenas[i].allocator(), .stats = stats, .valid = (if (ci < t.valid.len) t.valid[ci] else null), .block_rows = t.block_rows };
threads[i] = null; threads[i] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, W.run, .{&workers[i]}) catch null; if (threads[i] == null and s0 < e0) W.run(&workers[i]); } for (0..nthreads) |i| if (threads[i]) |th| th.join();
for (workers, 0..) |*w, i| { try out.appendSlice(alloc, w.out.items); arenas[i].deinit(); } } fn intCmpSpec(t: *const Table, e: *sql.Expr) ?struct { ci: u32, op: sql.BinOp, k: i64 } {
if (e.* != .binary) return null; const b = e.binary; switch (b.op) { .eq, .neq, .lt, .gt, .le, .ge => {}, else => return null, } var col_side: ?*sql.Expr = null; var num_side: ?*sql.Expr = null;
if (b.lhs.* == .int) { num_side = b.lhs; col_side = b.rhs; } else if (b.rhs.* == .int) { num_side = b.rhs; col_side = b.lhs; } const cs = col_side orelse return null; const ns = num_side orelse return null;
const ci: usize = switch (cs.*) { .column_idx => |c| c.idx, .column => |name| t.find(name) orelse return null, else => return null, }; if (!t.data[ci].isInt()) return null; const k: i64 = switch (ns.*) {
.int => |v| v, .negate => |inner| switch (inner.*) { .int => |v| -v, else => return null, }, else => return null, }; var op = b.op; if (b.lhs.* == .int) op = switch (op) { .lt => .gt,
.gt => .lt, .le => .ge, .ge => .le, else => op, }; return .{ .ci = @intCast(ci), .op = op, .k = k }; } fn fastLikeSpec(t: *const Table, e: *sql.Expr) ?struct { ci: u32, lit: []const u8, negated: bool } {
if (e.* != .like) return null; const l = e.like; if (l.pattern.* != .string) return null; const ci: usize = switch (l.operand.*) { .column_idx => |c| c.idx, .column => |name| t.find(name) orelse return null,
else => return null, }; if (t.data[ci] != .strs) return null; const lit = l.pattern.string; if (lit.len < 3 or lit[0] != '%' or lit[lit.len - 1] != '%') return null; const inner = lit[1 .. lit.len - 1];
for (inner) |ch| if (ch == '%' or ch == '_') return null; return .{ .ci = @intCast(ci), .lit = inner, .negated = l.negated }; } const LikeBitmap = struct { bm: []u64, ndv: usize, matches: usize };

/// Evaluate `%lit%` once per dictionary entry instead of once per row.
/// Dictionary strings are stored contiguously, so this scans the distinct text
/// sequentially (URL: 3.2 GB for 17M ids instead of ~19 GB of repeated row
/// text) and leaves a one-bit-per-id result that the row scan can test.
fn likeDictBitmap(alloc: std.mem.Allocator, t: *Table, ci: usize, lit: []const u8) !?LikeBitmap {
    if (ci >= t.data.len or t.data[ci] != .strs) return null;
    const sd = t.data[ci].strs;
    if (sd.dict_ids.len < t.nrows or sd.row_ref != null) return null;
    if (ci >= t.enc.len) return null;
    const enc = t.enc[ci] orelse return null;
    const ndv = enc.first.len;
    if (ndv == 0 or ndv > (64 << 20) or lit.len == 0) return null;
    const words = (ndv + 63) / 64;
    const T = filterThreads();
    const buf = try alloc.alloc(u64, words * T);
    errdefer alloc.free(buf);
    @memset(buf, 0);
    const W = struct {
        sd: StrData,
        lit: []const u8,
        bm: []u64,
        start: usize,
        end: usize,
        matches: usize = 0,
        fn run(x: *@This()) void {
            var m: usize = 0;
            var id = x.start;
            while (id < x.end) : (id += 1) {
                const off = x.sd.offsets;
                const str = x.sd.bytes[off[id]..off[id + 1]];
                if (containsSub(str, x.lit)) {
                    x.bm[id >> 6] |= @as(u64, 1) << @intCast(id & 63);
                    m += 1;
                }
            }
            x.matches = m;
        }
    };
    const per = (ndv + T - 1) / T;
    var ws: [16]W = undefined;
    var ths: [16]?std.Thread = undefined;
    for (0..T) |ti| {
        const s0 = ti * per;
        const e0 = @min(s0 + per, ndv);
        ws[ti] = .{ .sd = sd, .lit = lit, .bm = buf[ti * words .. (ti + 1) * words], .start = s0, .end = e0 };
        ths[ti] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, W.run, .{&ws[ti]}) catch null;
        if (ths[ti] == null and s0 < e0) ws[ti].run();
    }
    for (0..T) |ti| if (ths[ti]) |th| th.join();
    var matches: usize = 0;
    var w: usize = 0;
    while (w < words) : (w += 1) {
        var acc: u64 = 0;
        for (0..T) |ti| acc |= buf[ti * words + w];
        buf[w] = acc;
        matches += @popCount(acc);
    }
    return .{ .bm = buf[0..words], .ndv = ndv, .matches = matches };
}

fn likeBitmapRows(t: *Table, alloc: std.mem.Allocator, ci: usize, bm: LikeBitmap, negated: bool, out: *std.ArrayList(u32)) !void {
    const ids = t.groupKeyIds(ci) orelse return;
    const n = @min(t.nrows, ids.len);
    const nthreads = filterThreads();
    const W = struct {
        ids: []const u32,
        bm: []const u64,
        neg: bool,
        start: usize,
        end: usize,
        out: std.ArrayList(u32) = .empty,
        alloc: std.mem.Allocator,
        fn run(x: *@This()) void {
            var i = x.start;
            while (i < x.end) : (i += 1) {
                const id: usize = x.ids[i];
                const hit = (x.bm[id >> 6] & (@as(u64, 1) << @intCast(id & 63))) != 0;
                if (hit != x.neg) x.out.append(x.alloc, @intCast(i)) catch return;
            }
        }
    };
    const chunk = (n + nthreads - 1) / nthreads;
    var arenas = try alloc.alloc(std.heap.ArenaAllocator, nthreads);
    defer alloc.free(arenas);
    var workers = try alloc.alloc(W, nthreads);
    defer alloc.free(workers);
    var threads = try alloc.alloc(?std.Thread, nthreads);
    defer alloc.free(threads);
    for (0..nthreads) |ti| {
        const s0 = ti * chunk;
        const e0 = @min(s0 + chunk, n);
        arenas[ti] = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        workers[ti] = .{ .ids = ids, .bm = bm.bm, .neg = negated, .start = s0, .end = e0, .alloc = arenas[ti].allocator() };
        threads[ti] = null;
        threads[ti] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, W.run, .{&workers[ti]}) catch null;
        if (threads[ti] == null and s0 < e0) W.run(&workers[ti]);
    }
    for (0..nthreads) |ti| if (threads[ti]) |th| th.join();
    for (workers, 0..) |*wk, ti| {
        try out.appendSlice(alloc, wk.out.items);
        arenas[ti].deinit();
    }
}

/// Session-level row cache for a selective equality conjunct (q37/q39/q40 all
/// start with CounterID = 62, measured at 0.74% of the table): resolve the
/// column once, then evaluate the remaining conjuncts only on those rows.
fn eqSeedFilter(t: *Table, alloc: std.mem.Allocator, e: *sql.Expr, out: *std.ArrayList(u32)) !bool {
    if (e.* != .binary or e.binary.op != .and_op) return false;
    var list = std.ArrayList(*sql.Expr).empty;
    defer list.deinit(alloc);
    try gatherAnd(e, &list, alloc);
    if (list.items.len < 2) return false;
    var ci: u32 = 0;
    var key: i64 = 0;
    var have = false;
    for (list.items) |c| {
        const sp = intCmpSpec(t, c) orelse continue;
        if (sp.op != .eq) continue;
        if (sp.ci >= t.data.len or !t.data[sp.ci].isInt()) continue;
        if (sp.ci < t.valid.len and t.valid[sp.ci] != null) continue;
        ci = sp.ci;
        key = sp.k;
        have = true;
        break;
    }
    if (!have) return false;
    var rows: ?[]const u32 = null;
    if (t.like_cache_valid) {
        while (t.like_lock.swap(true, .acquire)) std.atomic.spinLoopHint();
        for (t.eq_cache.items) |ent| {
            if (ent.ci == ci and ent.k == key) {
                rows = ent.rows;
                break;
            }
        }
        t.like_lock.store(false, .release);
    }
    if (rows == null) {
        var tmp = std.ArrayList(u32).empty;
        defer tmp.deinit(alloc);
        try filterIntCmp(t, alloc, ci, .eq, key, &tmp);
        if (tmp.items.len * 4 > t.nrows) return false;
        const dup = t.heap.dupe(u32, tmp.items) catch return false;
        if (t.like_cache_valid and t.eq_cache.items.len < 8) {
            while (t.like_lock.swap(true, .acquire)) std.atomic.spinLoopHint();
            t.eq_cache.append(t.heap, .{ .ci = ci, .k = key, .rows = dup }) catch t.heap.free(dup);
            t.like_lock.store(false, .release);
        }
        rows = dup;
    }
    const rs = rows.?;
    if (rs.len * 4 > t.nrows) return false;
    var preds = std.ArrayList(FastPred).empty;
    defer preds.deinit(alloc);
    if (!try collectFastPreds(t, e, &preds, alloc)) return false;
    if (preds.items.len == 0) return false;
    try filterPredChain(t, alloc, preds.items, rs, out);
    if (std.c.getenv("ZHDB_EQ_TRACE") != null) {
        std.debug.print("  [eq-seed] c{d}={d} rows={d} out={d}\n", .{ ci, key, rs.len, out.items.len });
    }
    return true;
}

/// Use a selective dictionary LIKE as the seed of a conjunction: resolve its
/// matching dictionary ids once, materialize those rows, then evaluate the
/// remaining conjuncts on that small set.
fn likeSeedFilter(t: *Table, alloc: std.mem.Allocator, e: *sql.Expr, out: *std.ArrayList(u32)) !bool {
    if (e.* != .binary or e.binary.op != .and_op) return false;
    var list = std.ArrayList(*sql.Expr).empty;
    defer list.deinit(alloc);
    try gatherAnd(e, &list, alloc);
    if (list.items.len < 2) return false;
    var seed_bm: ?LikeBitmap = null;
    var seed_ci: usize = 0;
    var seed_neg = false;
    var seed_est: f64 = 0;
    const T = filterThreads();
    for (list.items) |c| {
        if (c.* != .like) continue;
        const l = c.like;
        if (l.pattern.* != .string or l.ci or l.similar) continue;
        const ci: usize = switch (l.operand.*) {
            .column_idx => |x| x.idx,
            .column => |nm| t.find(nm) orelse continue,
            else => continue,
        };
        const lit = l.pattern.string;
        if (lit.len < 5 or lit[0] != '%' or lit[lit.len - 1] != '%') continue;
        const inner = lit[1 .. lit.len - 1];
        var bad = false;
        for (inner) |ch| {
            if (ch == '%' or ch == '_' or ch == '\\') bad = true;
        }
        if (bad) continue;
        const bm = (try likeDictBitmap(alloc, t, ci, inner)) orelse continue;
        const n: f64 = @floatFromInt(@max(t.nrows, 1));
        // A negated LIKE keeps the complement of the dictionary matches.
        const sel_ids = if (l.negated) bm.ndv - bm.matches else bm.matches;
        const est: f64 = @as(f64, @floatFromInt(sel_ids)) * n / @as(f64, @floatFromInt(@max(bm.ndv, 1)));
        // Only worth seeding when the LIKE leaves a small slice of the table.
        if (est > n * 0.4 or est < 1.0) {
            alloc.free(bm.bm.ptr[0 .. bm.bm.len * T]);
            continue;
        }
        if (seed_bm) |old| alloc.free(old.bm.ptr[0 .. old.bm.len * T]);
        seed_bm = bm;
        seed_ci = ci;
        seed_neg = l.negated;
        seed_est = est;
    }
    const bm = seed_bm orelse return false;
    defer alloc.free(bm.bm.ptr[0 .. bm.bm.len * T]);
    var rows = std.ArrayList(u32).empty;
    defer rows.deinit(alloc);
    try likeBitmapRows(t, alloc, seed_ci, bm, seed_neg, &rows);
    // Safety net: if the estimate was off, fall back to the normal path.
    if (rows.items.len * 2 > t.nrows) return false;
    var keep = std.ArrayList(u32).empty;
    defer keep.deinit(alloc);
    var si: usize = 0;
    while (si < rows.items.len) : (si += 1) {
        const ri = rows.items[si];
        var ok = true;
        for (list.items) |c| {
            if (!evalBool(t, c, ri)) {
                ok = false;
                break;
            }
        }
        if (ok) try keep.append(alloc, ri);
    }
    try out.appendSlice(alloc, keep.items);
    if (std.c.getenv("ZHDB_LIKE_TRACE") != null) {
        std.debug.print("  [like-seed] ci={d} est={d:.0} rows={d} kept={d}\n", .{ seed_ci, seed_est, rows.items.len, keep.items.len });
    }
    return true;
}

fn filterLikeConst(t: *Table, alloc: std.mem.Allocator, spec: anytype, out: *std.ArrayList(u32)) !void {
if (t.like_cache_valid) {
while (t.like_lock.swap(true, .acquire)) std.atomic.spinLoopHint();
for (t.like_cache.items) |e| { if (e.ci == spec.ci and e.neg == spec.negated and std.mem.eql(u8, e.lit, spec.lit)) { t.like_lock.store(false, .release); try out.appendSlice(alloc, e.rows); return; } }
t.like_lock.store(false, .release);
}
if (try likeDictBitmap(alloc, t, spec.ci, spec.lit)) |bm| {
    if (bm.matches > 0 and bm.matches < bm.ndv) {
        var rows = std.ArrayList(u32).empty;
        defer rows.deinit(alloc);
        try likeBitmapRows(t, alloc, spec.ci, bm, spec.negated, &rows);
        alloc.free(bm.bm.ptr[0 .. bm.bm.len * filterThreads()]);
        if (t.like_cache_valid and rows.items.len <= 2_000_000) {
            if (t.like_cache.items.len < 16) {
                const lit2 = t.heap.dupe(u8, spec.lit) catch return error.OutOfMemory;
                const r2 = t.heap.dupe(u32, rows.items) catch return error.OutOfMemory;
                t.like_cache.append(t.heap, .{ .ci = spec.ci, .lit = lit2, .neg = spec.negated, .rows = r2 }) catch {
                    t.heap.free(lit2);
                    t.heap.free(r2);
                };
            }
        }
        try out.appendSlice(alloc, rows.items);
        return;
    }
    alloc.free(bm.bm.ptr[0 .. bm.bm.len * filterThreads()]);
}
const n = t.nrows; const strs = t.data[spec.ci].strs; const nthreads = filterThreads(); const W = struct { strs: StrData, lit: []const u8, neg: bool, start: usize, end: usize, out: std.ArrayList(u32) = .empty,
alloc: std.mem.Allocator, fn run(self: *@This()) void { var i = self.start; while (i < self.end) : (i += 1) { const hay = self.strs.at(i); const hit = containsSub(hay, self.lit); if (hit != self.neg) self.out.append(self.alloc, @intCast(i)) catch return;
} } }; const chunk = (n + nthreads - 1) / nthreads; var arenas = try alloc.alloc(std.heap.ArenaAllocator, nthreads); defer alloc.free(arenas); var workers = try alloc.alloc(W, nthreads); defer alloc.free(workers);
var threads = try alloc.alloc(?std.Thread, nthreads); defer alloc.free(threads); for (0..nthreads) |i| { const s0 = i * chunk; const e0 = @min(s0 + chunk, n); arenas[i] = std.heap.ArenaAllocator.init(std.heap.page_allocator);
workers[i] = .{ .strs = strs, .lit = spec.lit, .neg = spec.negated, .start = s0, .end = e0, .alloc = arenas[i].allocator() }; threads[i] = null; threads[i] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, W.run, .{&workers[i]}) catch null;
if (threads[i] == null and s0 < e0) W.run(&workers[i]); } for (0..nthreads) |i| if (threads[i]) |th| th.join(); for (workers, 0..) |*w, i| { try out.appendSlice(alloc, w.out.items); arenas[i].deinit();
}
if (t.like_cache_valid and out.items.len <= 2_000_000) {
while (t.like_lock.swap(true, .acquire)) std.atomic.spinLoopHint();
var dup = false;
for (t.like_cache.items) |e| { if (e.ci == spec.ci and e.neg == spec.negated and std.mem.eql(u8, e.lit, spec.lit)) { dup = true; break; } }
if (!dup and t.like_cache.items.len < 16) {
const lit = t.heap.dupe(u8, spec.lit) catch { t.like_lock.store(false, .release); return; };
const rows = t.heap.dupe(u32, out.items) catch { t.heap.free(lit); t.like_lock.store(false, .release); return; };
t.like_cache.append(t.heap, .{ .ci = spec.ci, .lit = lit, .neg = spec.negated, .rows = rows }) catch { t.heap.free(lit); t.heap.free(rows); };
}
t.like_lock.store(false, .release);
} } fn filterThreads() usize { if (std.c.getenv("ZHDB_SERIAL_FILTER") != null) return 1; return @min(@max(std.Thread.getCpuCount() catch 4, 2), 16); } fn findSemiLeaf(e: *sql.Expr) ?*sql.Expr {
if (e.* == .in_subquery) return e; if (e.* == .not) return findSemiLeaf(e.not); if (e.* == .binary) return findSemiLeaf(e.binary.lhs) orelse findSemiLeaf(e.binary.rhs); return null;
} fn semiUnderAnd(e: *sql.Expr) ?*sql.Expr { if (isSemiNode(e)) return e; if (e.* == .binary and e.binary.op == .and_op) return semiUnderAnd(e.binary.lhs) orelse semiUnderAnd(e.binary.rhs);
return null; } fn isSemiNode(e: *sql.Expr) bool { if (e.* == .in_subquery) return true; if (e.* == .not and e.not.* == .in_subquery) return true; return false; } fn semiShapeOk(e: *sql.Expr) bool {
if (isSemiNode(e)) return true; if (e.* == .binary and (e.binary.op == .and_op or e.binary.op == .or_op)) return semiShapeOk(e.binary.lhs) and semiShapeOk(e.binary.rhs); if (e.* == .not) return semiShapeOk(e.not); return supportedExpr(e);
} fn evalSemiTree(t: *Table, e: *sql.Expr, ri: usize) bool { if (isSemiNode(e)) { const ci = semi_ci orelse return false; if (ci >= t.enc.len or t.enc[ci] == null) return false; if (ci < t.valid.len and t.valid[ci] != null and t.isNull(ci, ri)) return false;
const negated = if (e.* == .not) !e.not.in_subquery.negated else e.in_subquery.negated; if (negated and semi_has_null) return false; const mask = semi_mask orelse return false; const id = t.enc[ci].?.ids[ri];
const in_set = id >= 0 and @as(usize, @intCast(id)) < mask.len and mask[@intCast(id)] != 0; return if (negated) !in_set else in_set; } if (e.* == .binary) { switch (e.binary.op) {
.and_op => return evalSemiTree(t, e.binary.lhs, ri) and evalSemiTree(t, e.binary.rhs, ri), .or_op => return evalSemiTree(t, e.binary.lhs, ri) or evalSemiTree(t, e.binary.rhs, ri),
else => {}, } } if (e.* == .not) return !evalSemiTree(t, e.not, ri); return evalBool(t, e, ri); } fn filterSemiScan(t: *Table, alloc: std.mem.Allocator, e: *sql.Expr, out: *std.ArrayList(u32)) !void {
try out.ensureTotalCapacity(alloc, t.nrows); var ri: usize = 0; while (ri < t.nrows) : (ri += 1) { if (!evalSemiTree(t, e, ri)) continue; out.appendAssumeCapacity(@intCast(ri)); }
if (std.c.getenv("ZHDB_EXPLAIN") != null) std.debug.print("[plan] semi-scan rows={d} hits={d} est_rows={d}\n", .{ t.nrows, out.items.len, semi_est_rows }); } fn keepSelection(t: *Table, sel: *std.ArrayList(u32), e: *sql.Expr) void {
if (intCmpSpec(t, e)) |spec| { if (spec.ci >= t.data.len or !t.data[spec.ci].isInt()) return; const vals = &t.data[spec.ci]; const has_nulls = spec.ci < t.valid.len and t.valid[spec.ci] != null;
var w: usize = 0; for (sel.items) |ri| { if (has_nulls and t.isNull(spec.ci, ri)) continue; const v = vals.intAt(ri); const hit = switch (spec.op) { .eq => v == spec.k, .neq => v != spec.k,
.lt => v < spec.k, .le => v <= spec.k, .gt => v > spec.k, .ge => v >= spec.k, else => false, }; if (!hit) continue; sel.items[w] = ri; w += 1; } sel.items.len = w; return; } if (dictEqSpec(t, e)) |spec| {
const ids = t.enc[spec.ci].?.ids; const has_nulls = spec.ci < t.valid.len and t.valid[spec.ci] != null; var w: usize = 0; for (sel.items) |ri| { if (has_nulls and t.isNull(spec.ci, ri)) continue;
if (spec.id < 0 or ids[ri] != spec.id) continue; sel.items[w] = ri; w += 1; } sel.items.len = w; return; } var w: usize = 0; for (sel.items) |ri| { if (!evalBool(t, e, ri)) continue; sel.items[w] = ri;
w += 1; } sel.items.len = w; } fn applyResiduals(t: *Table, sel: *std.ArrayList(u32), e: *sql.Expr, skip: ?*sql.Expr) void { if (e.* == .binary and e.binary.op == .and_op) { applyResiduals(t, sel, e.binary.lhs, skip);
applyResiduals(t, sel, e.binary.rhs, skip); return; } if (skip != null and e == skip.?) return; keepSelection(t, sel, e); } fn filterSemiAnd(t: *Table, alloc: std.mem.Allocator, e: *sql.Expr, out: *std.ArrayList(u32)) !void {
const leaf = findSemiLeaf(e) orelse return error.BadSemiMask; const mask = semi_mask orelse return error.BadSemiMask; try filterSemi(t, alloc, mask, out); applyResiduals(t, out, e, leaf);
} fn filterSemi(t: *Table, alloc: std.mem.Allocator, mask: []const u8, out: *std.ArrayList(u32)) !void { const ci = semi_ci orelse return error.BadSemiMask; if (ci >= t.enc.len or t.enc[ci] == null) return error.BadSemiMask;
if (semi_negated and semi_has_null) return; const enc = t.enc[ci].?; const ids = enc.ids; const has_nulls = t.valid.len > ci and t.valid[ci] != null; try out.ensureTotalCapacity(alloc, ids.len);
var ri: usize = 0; while (ri < ids.len) : (ri += 1) { const id = ids[ri]; if (id < 0 or @as(usize, @intCast(id)) >= mask.len) continue; if (has_nulls and t.isNull(ci, ri)) continue;
const in_set = mask[@intCast(id)] != 0; if (in_set == semi_negated) continue; out.appendAssumeCapacity(@intCast(ri)); } if (std.c.getenv("ZHDB_EXPLAIN") != null) { std.debug.print("[plan] semi-mask col={d} ids={d} est_rows={d} negated={}\n", .{
ci, enc.first.len, semi_est_rows, semi_negated, }); } } const DictEq = struct { ci: usize, id: i64 }; fn dictEqSpec(t: *Table, e: *sql.Expr) ?DictEq { if (e.* != .binary) return null;
const b = e.binary; if (b.op != .eq) return null; var lit: ?[]const u8 = null; var ci: ?usize = null; if (b.rhs.* == .string) { lit = b.rhs.string; ci = rootColumnIndex(t, b.lhs);
} else if (b.lhs.* == .string) { lit = b.lhs.string; ci = rootColumnIndex(t, b.rhs); } const c = ci orelse return null; if (c >= t.cols.len or t.cols[c].kind != .str) return null;
if (c >= t.enc.len or t.enc[c] == null) return null; if (t.data[c] != .strs) return null; const enc = t.enc[c].?; const sd = t.data[c].strs; var id: i64 = -1; for (enc.first, 0..) |row, k| {
if (std.mem.eql(u8, sd.at(row), lit.?)) { id = @intCast(k); break; } } return .{ .ci = c, .id = id }; } const DictIn = struct { ci: usize, ids: []i64, negated: bool }; fn dictInSpec(t: *Table, e: *sql.Expr, alloc: std.mem.Allocator) !?DictIn {
if (e.* != .in_list) return null; const l = e.in_list; if (l.items.len == 0) return null; const ci = rootColumnIndex(t, l.operand) orelse return null; if (ci >= t.cols.len or t.cols[ci].kind != .str) return null;
if (ci >= t.enc.len or t.enc[ci] == null) return null; if (t.data[ci] != .strs) return null; const enc = t.enc[ci].?; const sd = t.data[ci].strs; var ids = try alloc.alloc(i64, l.items.len);
var n: usize = 0; for (l.items) |it| { if (it.* != .string) return null; const lit = it.string; var id: i64 = -1; for (enc.first, 0..) |row, k| { if (std.mem.eql(u8, sd.at(row), lit)) {
id = @intCast(k); break; } } if (id >= 0) { ids[n] = id; n += 1; } } return .{ .ci = ci, .ids = ids[0..n], .negated = l.negated }; } fn filterDictIn(t: *Table, alloc: std.mem.Allocator, spec: DictIn, out: *std.ArrayList(u32)) !void {
const enc = t.enc[spec.ci].?; const ndict = enc.first.len; if (ndict == 0) return; const keep = try alloc.alloc(u8, ndict); defer alloc.free(keep); @memset(keep, if (spec.negated) 1 else 0);
for (spec.ids) |id| { if (id >= 0 and id < ndict) keep[@intCast(id)] = if (spec.negated) 0 else 1; } const has_nulls = t.valid.len > spec.ci and t.valid[spec.ci] != null; const ids = enc.ids; try out.ensureTotalCapacity(alloc, ids.len);
var ri: usize = 0; while (ri < ids.len) : (ri += 1) { if (has_nulls and t.isNull(spec.ci, ri)) continue; const id = ids[ri]; if (id < 0) continue; if (keep[@intCast(id)] == 0) continue; out.appendAssumeCapacity(@intCast(ri));
} } fn filterDictEq(t: *Table, alloc: std.mem.Allocator, ci: usize, id: i64, out: *std.ArrayList(u32)) !void { if (id < 0) return; const ids = t.enc[ci].?.ids; const has_nulls = t.valid.len > ci and t.valid[ci] != null;
try out.ensureTotalCapacity(alloc, ids.len); var ri: usize = 0; while (ri < ids.len) : (ri += 1) { if (ids[ri] != id) continue; if (has_nulls and t.isNull(ci, ri)) continue; out.appendAssumeCapacity(@intCast(ri));
} } fn nonemptySpec(t: *Table, e: *sql.Expr) ?struct { ci: u32, want: bool } {
    if (e.* != .binary) return null;
    const b = e.binary;
    if (b.op != .neq and b.op != .eq) return null;
    var ci: ?usize = null;
    if (b.rhs.* == .string and b.rhs.string.len == 0) {
        ci = orderColIndex(t, b.lhs);
    } else if (b.lhs.* == .string and b.lhs.string.len == 0) {
        ci = orderColIndex(t, b.rhs);
    }
    const c = ci orelse return null;
    if (c >= t.data.len or t.data[c] != .strs) return null;
    return .{ .ci = @intCast(c), .want = b.op == .neq };
}

fn filterNonemptyCached(t: *Table, alloc: std.mem.Allocator, spec: anytype, out: *std.ArrayList(u32)) !void {
    if (t.like_cache_valid) {
        while (t.like_lock.swap(true, .acquire)) std.atomic.spinLoopHint();
        for (t.like_cache.items) |e| {
            if (e.ci == spec.ci and e.lit.len == 0 and e.neg == spec.want) {
                t.like_lock.store(false, .release);
                try out.appendSlice(alloc, e.rows);
                return;
            }
        }
        t.like_lock.store(false, .release);
    }
    const n = t.nrows;
    const sd = t.data[spec.ci].strs;
    const nthreads = filterThreads();
    const W = struct {
        sd: StrData,
        want: bool,
        start: usize,
        end: usize,
        out: std.ArrayList(u32) = .empty,
        alloc: std.mem.Allocator,
        fn run(self: *@This()) void {
            var i = self.start;
            while (i < self.end) : (i += 1) {
                const nonempty = self.sd.at(i).len != 0;
                if (nonempty != self.want) continue;
                self.out.append(self.alloc, @intCast(i)) catch return;
            }
        }
    };
    const chunk = (n + nthreads - 1) / nthreads;
    var arenas = try alloc.alloc(std.heap.ArenaAllocator, nthreads);
    defer alloc.free(arenas);
    var workers = try alloc.alloc(W, nthreads);
    defer alloc.free(workers);
    var threads = try alloc.alloc(?std.Thread, nthreads);
    defer alloc.free(threads);
    for (0..nthreads) |i| {
        const s0 = i * chunk;
        const e0 = @min(s0 + chunk, n);
        arenas[i] = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        workers[i] = .{ .sd = sd, .want = spec.want, .start = s0, .end = e0, .alloc = arenas[i].allocator() };
        threads[i] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, W.run, .{&workers[i]}) catch null;
        if (threads[i] == null and s0 < e0) W.run(&workers[i]);
    }
    for (0..nthreads) |i| if (threads[i]) |th| th.join();
    for (workers, 0..) |*w, i| {
        try out.appendSlice(alloc, w.out.items);
        arenas[i].deinit();
    }
    if (t.like_cache_valid and out.items.len <= 8_000_000) {
        while (t.like_lock.swap(true, .acquire)) std.atomic.spinLoopHint();
        var dup = false;
        for (t.like_cache.items) |e| {
            if (e.ci == spec.ci and e.lit.len == 0 and e.neg == spec.want) {
                dup = true;
                break;
            }
        }
        if (!dup and t.like_cache.items.len < 8) {
            const rows = t.heap.dupe(u32, out.items) catch {
                t.like_lock.store(false, .release);
                return;
            };
            const lit = t.heap.dupe(u8, "") catch {
                t.heap.free(rows);
                t.like_lock.store(false, .release);
                return;
            };
            t.like_cache.append(t.heap, .{ .ci = spec.ci, .lit = lit, .neg = spec.want, .rows = rows }) catch {
                t.heap.free(rows);
                t.heap.free(lit);
            };
        }
        t.like_lock.store(false, .release);
    }
}

fn filter(t: *Table, alloc: std.mem.Allocator, e: *sql.Expr, out: *std.ArrayList(u32)) !void { if (semi_mask) |mask| { if (isSemiNode(e)) { try filterSemi(t, alloc, mask, out); return;
} if (hasInSubquery(e)) { if (e.* == .binary and e.binary.op == .and_op and semiUnderAnd(e) != null) { try filterSemiAnd(t, alloc, e, out); } else { try filterSemiScan(t, alloc, e, out);
} return; } } if (try filterIndexedConjunct(t, alloc, e, out)) return; if (std.c.getenv("ZHDB_NO_DICT_FILTER") == null) { if (dictEqSpec(t, e)) |spec| { try filterDictEq(t, alloc, spec.ci, spec.id, out); return;
} if (try dictInSpec(t, e, alloc)) |spec| { try filterDictIn(t, alloc, spec, out); return; } } if (intCmpSpec(t, e)) |spec| { try filterIntCmp(t, alloc, spec.ci, spec.op, spec.k, out); return;
} if (fastLikeSpec(t, e)) |spec| { try filterLikeConst(t, alloc, spec, out); return; } if (nonemptySpec(t, e)) |spec| { try filterNonemptyCached(t, alloc, spec, out); return; } if (try eqSeedFilter(t, alloc, e, out)) return; if (try likeSeedFilter(t, alloc, e, out)) return; { var preds = std.ArrayList(FastPred).empty; defer preds.deinit(alloc); if (try collectFastPreds(t, e, &preds, alloc)) {
if (preds.items.len > 0) { std.mem.sort(FastPred, preds.items, {}, struct { fn rank(p: FastPred) u8 { return switch (p) { .int_cmp, .dict_eq => 0, .int_in => 1, .dict_rank => 1, .nonempty => 2,
.like => 3, }; } fn less(_: void, a: FastPred, b: FastPred) bool { return rank(a) < rank(b); } }.less); try filterPredChain(t, alloc, preds.items, null, out); return; } } } const n = t.nrows;
const nthreads = filterThreads(); if (n < 100_000) { var i: usize = 0; while (i < n) : (i += 1) { if (evalBool(t, e, i)) try out.append(alloc, @intCast(i)); } return; } const Worker = struct {
t: *Table, e: *sql.Expr, start: usize, end: usize, out: std.ArrayList(u32) = .empty, alloc: std.mem.Allocator, fn run(self: *@This()) void { var i = self.start; while (i < self.end) : (i += 1) {
if (evalBool(self.t, self.e, i)) self.out.append(self.alloc, @intCast(i)) catch return; } } }; const chunk = (n + nthreads - 1) / nthreads; var arenas = try alloc.alloc(std.heap.ArenaAllocator, nthreads);
defer alloc.free(arenas); var workers = try alloc.alloc(Worker, nthreads); defer alloc.free(workers); var threads = try alloc.alloc(?std.Thread, nthreads); defer alloc.free(threads);
for (0..nthreads) |i| { const s = i * chunk; const en = @min(s + chunk, n); arenas[i] = std.heap.ArenaAllocator.init(std.heap.page_allocator); workers[i] = .{ .t = t, .e = e, .start = s, .end = en, .alloc = arenas[i].allocator() };
threads[i] = null; threads[i] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, Worker.run, .{&workers[i]}) catch null; if (threads[i] == null and s < en) Worker.run(&workers[i]); } for (0..nthreads) |i| if (threads[i]) |th| th.join();
for (workers, 0..) |*w, i| { try out.appendSlice(alloc, w.out.items); arenas[i].deinit(); } } fn topKInt( t: *Table, alloc: std.mem.Allocator, ci: usize, desc: bool, rows: *std.ArrayList(u32),
k: usize, ) !void { if (k == 0) { rows.clearRetainingCapacity(); return; } const vals: []const i64 = try t.intsView(alloc, ci); const K = struct { key: i64, ri: u32 }; var best = std.ArrayList(K).empty; defer best.deinit(alloc); for (rows.items) |ri| {
const key = vals[ri]; if (best.items.len == k) { const worst = best.items[k - 1].key; const better = if (desc) key > worst else key < worst; if (!better) continue; _ = best.pop();
} var at: usize = 0; while (at < best.items.len) : (at += 1) { const cur = best.items[at].key; const after = if (desc) key > cur else key < cur; if (after) break; } try best.insert(alloc, at, .{ .key = key, .ri = ri });
} rows.clearRetainingCapacity(); for (best.items) |b| try rows.append(alloc, b.ri); } fn strPrefix8(s: []const u8) u64 {
    var v: u64 = 0;
    var i: usize = 0;
    while (i < 8) : (i += 1) v = (v << 8) | (if (i < s.len) s[i] else 0);
    return v;
}

fn ensureRankLazy(t: *Table, ci: usize) bool {
    if (t.dord_col == @as(u32, @intCast(ci)) and t.dord.len > 0) return true;
    if (ci >= t.enc.len) return false;
    const e = if (t.enc[ci]) |*p| p else return false;
    const ndv = e.first.len;
    if (ndv <= 1 or ndv > 64 * 1024 * 1024) return false;
    const a = t.cache_alloc orelse t.arena.allocator();
    const ord = a.alloc(u32, ndv) catch return false;
    const keys = a.alloc(u64, ndv) catch return false;
    const strs = t.data[ci].strs;
    for (0..ndv) |id| keys[id] = strPrefix8(strs.at(e.first[id]));
    for (ord, 0..) |*o, i| o.* = @intCast(i);
    const KeyCtx = struct {
        keys: []const u64,
        fn less(ctx: @This(), x: u32, y: u32) bool {
            return ctx.keys[x] < ctx.keys[y];
        }
    };
    std.mem.sort(u32, ord, KeyCtx{ .keys = keys }, KeyCtx.less);
    const StrCtx = struct {
        strs: StrData,
        first: []const u32,
        fn less(ctx: @This(), x: u32, y: u32) bool {
            return std.mem.order(u8, ctx.strs.at(ctx.first[x]), ctx.strs.at(ctx.first[y])) == .lt;
        }
    };
    var i: usize = 0;
    while (i < ndv) {
        var j: usize = i + 1;
        while (j < ndv and keys[ord[j]] == keys[ord[i]]) j += 1;
        if (j - i > 1) std.mem.sort(u32, ord[i..j], StrCtx{ .strs = strs, .first = e.first }, StrCtx.less);
        i = j;
    }
    t.dord_col = @intCast(ci);
    t.dord = ord;
    return true;
}

fn dictPredShape(t: *Table, ci: usize, e: *sql.Expr) bool {
    switch (e.*) {
        .binary => |b| {
            if (b.op == .and_op) return dictPredShape(t, ci, b.lhs) and dictPredShape(t, ci, b.rhs);
            if (b.op != .eq and b.op != .neq) return false;
            const lhs_ci = orderColIndex(t, b.lhs);
            const rhs_ci = orderColIndex(t, b.rhs);
            const lhs_str = b.lhs.* == .string;
            const rhs_str = b.rhs.* == .string;
            return (lhs_ci != null and lhs_ci.? == ci and rhs_str) or (rhs_ci != null and rhs_ci.? == ci and lhs_str);
        },
        else => return false,
    }
}

fn dictPredEval(t: *Table, ci: usize, id: u32, e: *sql.Expr) bool {
    const b = e.binary;
    if (b.op == .and_op) return dictPredEval(t, ci, id, b.lhs) and dictPredEval(t, ci, id, b.rhs);
    const strs = t.data[ci].strs;
    const firsts = t.enc[ci].?.first;
    const s = strs.at(firsts[id]);
    const lit: []const u8 = switch (b.rhs.*) { .string => |x| x, else => switch (b.lhs.*) { .string => |x| x, else => "" } };
    const eq = std.mem.eql(u8, s, lit);
    return if (b.op == .eq) eq else !eq;
}

fn canDictOrderedTake(t: *Table, sel: *sql.Select) bool {
    if (sel.order_by.len != 1 or sel.limit == null) return false;
    const ci = orderColIndex(t, sel.order_by[0].expr) orelse return false;
    if (ci >= t.data.len or t.data[ci] != .strs) return false;
    if (ci >= t.enc.len or t.enc[ci] == null) return false;
    if (sel.where) |w| if (!dictPredShape(t, ci, w)) return false;
    if (!ensureRankLazy(t, ci)) return false;
    const e = t.enc[ci].?;
    if (t.dord.len == 0 or e.counts.len != e.first.len) return false;
    return true;
}

fn dictOrderedTake(t: *Table, alloc: std.mem.Allocator, sel: *sql.Select, rows: *std.ArrayList(u32), k: usize) !bool {
    if (sel.order_by.len != 1 or k == 0) return false;
    const item = sel.order_by[0];
    const ci = orderColIndex(t, item.expr) orelse return false;
    if (ci >= t.data.len or t.data[ci] != .strs) return false;
    if (ci >= t.enc.len or t.enc[ci] == null) return false;
    if (sel.where) |w| if (!dictPredShape(t, ci, w)) return false;
    if (!ensureRankLazy(t, ci)) return false;
    const e = t.enc[ci].?;
    const nd = t.dord.len;
    if (nd == 0 or e.counts.len != e.first.len) return false;
    var got = std.ArrayList(u32).empty;
    defer got.deinit(alloc);
    var pos: usize = 0;
    while (pos < nd and got.items.len < k) : (pos += 1) {
        const id = if (item.desc) t.dord[nd - 1 - pos] else t.dord[pos];
        if (sel.where) |w| if (!dictPredEval(t, ci, id, w)) continue;
        var n: usize = @min(@as(usize, e.counts[id]), k - got.items.len);
        while (n > 0) : (n -= 1) try got.append(alloc, e.first[id]);
    }
    if (got.items.len == 0) return false;
    rows.clearRetainingCapacity();
    try rows.appendSlice(alloc, got.items);
    return true;
}

fn topKRank( t: *Table, alloc: std.mem.Allocator, enc: Encoding, desc: bool, rows: *std.ArrayList(u32),
k: usize, ) !void { if (k == 0) { rows.clearRetainingCapacity(); return; } _ = t; const K = struct { key: u32, ri: u32 }; var best = std.ArrayList(K).empty; defer best.deinit(alloc); for (rows.items) |ri| { const key = enc.rank[@intCast(enc.ids[ri])];
if (best.items.len == k) { const worst = best.items[k - 1].key; const better = if (desc) key > worst else key < worst; if (!better) continue; _ = best.pop(); } var at: usize = 0; while (at < best.items.len) : (at += 1) {
const cur = best.items[at].key; const after = if (desc) key > cur else key < cur; if (after) break; } try best.insert(alloc, at, .{ .key = key, .ri = ri }); } rows.clearRetainingCapacity(); for (best.items) |b| try rows.append(alloc, b.ri);
} fn topKIntRank( t: *Table, alloc: std.mem.Allocator, ci: usize, enc: Encoding, desc: bool, rows: *std.ArrayList(u32), k: usize, ) !void { if (k == 0) { rows.clearRetainingCapacity(); return; } const vals: []const i64 = try t.intsView(alloc, ci);
const K = struct { ki: i64, kr: u32, ri: u32 }; var best = std.ArrayList(K).empty; defer best.deinit(alloc); for (rows.items) |ri| { const ki = vals[ri]; const kr = enc.rank[@intCast(enc.ids[ri])];
if (best.items.len == k) { const w = best.items[k - 1]; const better = if (desc) (ki > w.ki or (ki == w.ki and kr > w.kr)) else (ki < w.ki or (ki == w.ki and kr < w.kr)); if (!better) continue; _ = best.pop();
} var at: usize = 0; while (at < best.items.len) : (at += 1) { const cur = best.items[at]; const after = if (desc) (ki > cur.ki or (ki == cur.ki and kr > cur.kr)) else (ki < cur.ki or (ki == cur.ki and kr < cur.kr));
if (after) break; } try best.insert(alloc, at, .{ .ki = ki, .kr = kr, .ri = ri }); } rows.clearRetainingCapacity(); for (best.items) |b| try rows.append(alloc, b.ri); } fn orderColIndex(t: *Table, e: *sql.Expr) ?usize {
    return switch (e.*) {
        .column_idx => |x| x.idx,
        .column => |name| t.find(name),
        else => null,
    };
}

fn topKOrderedInt(t: *Table, alloc: std.mem.Allocator, sel: *sql.Select, rows: *std.ArrayList(u32), k: usize) !bool {
    if (k == 0 or k > 512 or sel.order_by.len != 2) return false;
    if (sel.order_by[0].desc or sel.order_by[1].desc) return false;
    const ci0 = orderColIndex(t, sel.order_by[0].expr) orelse return false;
    const ci1 = orderColIndex(t, sel.order_by[1].expr) orelse return false;
    if (ci0 >= t.data.len or ci1 >= t.data.len) return false;
    if (!t.data[ci0].isInt() or t.data[ci1] != .strs) return false;
    if (ci0 >= t.stats.len) return false;
    const ss = t.stats[ci0] orelse return false;
    const br = if (t.block_rows == 0) 8192 else t.block_rows;
    const nb = (t.nrows + br - 1) / br;
    if (ss.len < nb or nb < 2) return false;
    var b: usize = 1;
    while (b < nb) : (b += 1) {
        if (ss[b].min < ss[b - 1].max) return false;
    }
    var best = std.ArrayList(u32).empty;
    defer best.deinit(alloc);
    const sd = t.data[ci1].strs;
    var cur_b: usize = std.math.maxInt(usize);
    for (rows.items) |ri| {
        const bb = ri / br;
        if (bb != cur_b) {
            cur_b = bb;
            if (best.items.len == k) {
                const kth = t.data[ci0].intAt(best.items[k - 1]);
                if (ss[bb].min > kth) break;
            }
        }
        const ev = t.data[ci0].intAt(ri);
        if (best.items.len == k) {
            const kth = t.data[ci0].intAt(best.items[k - 1]);
            if (ev > kth) continue;
            if (ev == kth) {
                const kth_s = sd.at(best.items[k - 1]);
                const s2 = sd.at(ri);
                if (std.mem.order(u8, s2, kth_s) != .lt) continue;
            }
        }
        var at: usize = 0;
        while (at < best.items.len) : (at += 1) {
            const o = best.items[at];
            const oev = t.data[ci0].intAt(o);
            if (ev < oev) break;
            if (ev == oev) {
                const so = sd.at(o);
                const s2 = sd.at(ri);
                if (std.mem.order(u8, s2, so) == .lt) break;
            }
        }
        if (best.items.len == k) _ = best.pop();
        try best.insert(alloc, @intCast(at), @intCast(ri));
    }
    rows.clearRetainingCapacity();
    try rows.appendSlice(alloc, best.items);
    return true;
}

fn projectRows(t: *Table, alloc: std.mem.Allocator, sel: *sql.Select, selection: []u32) !?QueryResult {
var rows = std.ArrayList([]Value).empty; defer rows.deinit(alloc); var cols = std.ArrayList([]const u8).empty; defer cols.deinit(alloc); var idx_list = std.ArrayList(u32).empty; defer idx_list.deinit(alloc);
try idx_list.appendSlice(alloc, selection); if (sel.order_by.len > 0) { for (sel.order_by) |o| if (!supportedOrder(t, o.expr, sel)) return null; const limit = if (sel.limit) |l| exprUsize(t, l) else null;
const offset = if (sel.offset) |o| exprUsize(t, o) else 0; if (limit) |lim| { const k = lim + offset; var done = false; if (!offBy("ZHDB_NO_DICTTOP", "nodicttop") and try dictOrderedTake(t, alloc, sel, &idx_list, k)) done = true; if (std.c.getenv("ZHDB_NO_ORDTOP") == null and try topKOrderedInt(t, alloc, sel, &idx_list, k)) done = true; if (sel.order_by.len == 2 and k * 4 < idx_list.items.len and !sel.order_by[0].desc and !sel.order_by[1].desc) {
const c0: ?usize = switch (sel.order_by[0].expr.*) { .column_idx => |x| x.idx, .column => |name| t.find(name), else => null, }; const c1: ?usize = switch (sel.order_by[1].expr.*) {
.column_idx => |x| x.idx, .column => |name| t.find(name), else => null, }; if (c0 != null and c1 != null) { const ci0 = c0.?; const ci1 = c1.?; if (t.data[ci0].isInt()) { if (t.enc[ci1]) |e1| {
if (e1.rank.len > 0) { try topKIntRank(t, alloc, ci0, e1, false, &idx_list, k); done = true; } } } } } if (!done and sel.order_by.len == 1 and k * 4 < idx_list.items.len) { const item = sel.order_by[0];
const ci: ?usize = switch (item.expr.*) { .column_idx => |c| c.idx, .column => |name| t.find(name), else => null, }; if (ci) |cci| { if (t.data[cci] == .ints) { try topKInt(t, alloc, cci, item.desc, &idx_list, k); done = true;
} else if (t.enc[cci]) |e| { if (e.rank.len > 0) { try topKRank(t, alloc, e, item.desc, &idx_list, k); done = true; } } } } if (done) { } else if (k * 4 < idx_list.items.len) { if (!try topKFast(t, alloc, sel, &idx_list, k)) try topK(t, alloc, sel, &idx_list, k);
} else { std.mem.sort(u32, idx_list.items, SortCtx{ .t = t, .sel = sel }, orderLess); } } else { std.mem.sort(u32, idx_list.items, SortCtx{ .t = t, .sel = sel }, orderLess); } } var start: usize = if (sel.offset) |o| exprUsize(t, o) else 0;
var end: usize = idx_list.items.len; if (sel.limit) |l| { const lim = exprUsize(t, l); if (start + lim < end) end = start + lim; } if (start > end) start = end; for (idx_list.items[start..end]) |ri| {
var row = std.ArrayList(Value).empty; for (sel.items) |it| { if (it.expr.* == .star) { for (t.cols, 0..) |c, ci| { _ = c; try row.append(alloc, cellValue(t, ci, ri)); } } else { try row.append(alloc, toValue(evalScalar(t, it.expr, ri)));
} } try rows.append(alloc, try row.toOwnedSlice(alloc)); } if (sel.distinct) { var seen = std.StringHashMap(void).init(alloc); defer seen.deinit(); var uniq = std.ArrayList([]Value).empty; defer uniq.deinit(alloc);
for (rows.items) |r| { const key = try distinctRowKey(alloc, r); const gop = try seen.getOrPut(key); if (!gop.found_existing) try uniq.append(alloc, r); } rows.deinit(alloc); rows = uniq;
} if (sel.items.len > 0 and sel.items[0].expr.* == .star) { for (t.cols) |c| try cols.append(alloc, c.name); } else { for (sel.items) |it| try cols.append(alloc, it.alias orelse exprLabel(it.expr));
} return .{ .columns = try cols.toOwnedSlice(alloc), .rows = try rows.toOwnedSlice(alloc), .format_json = sel.format_json }; } fn distinctRowKey(alloc: std.mem.Allocator, row: []const Value) ![]u8 {
var out = std.ArrayList(u8).empty; errdefer out.deinit(alloc); for (row) |v| { switch (v) { .null => try out.append(alloc, 0), .int => |x| { try out.append(alloc, 1); try out.appendSlice(alloc, std.mem.asBytes(&x));
}, .uint => |x| { try out.append(alloc, 6); try out.appendSlice(alloc, std.mem.asBytes(&x)); }, .float => |f| { try out.append(alloc, 2); const b: u64 = @bitCast(f); try out.appendSlice(alloc, std.mem.asBytes(&b));
}, .text => |s| { try out.append(alloc, 3); var n: u32 = @intCast(s.len); try out.appendSlice(alloc, std.mem.asBytes(&n)); try out.appendSlice(alloc, s); }, .boolean => |b| { try out.append(alloc, 4); try out.append(alloc, @intFromBool(b));
}, } } return out.toOwnedSlice(alloc); } fn supportedOrder(t: *Table, e: *sql.Expr, sel: *sql.Select) bool { return switch (e.*) { .column => |name| blk: { if (t.find(name) != null) break :blk true;
for (sel.items) |it| { if (it.alias) |al| if (std.ascii.eqlIgnoreCase(al, name)) break :blk true; } break :blk false; }, .column_idx => true, .float, .string => true, else => false,
}; } fn exprLabel(e: *sql.Expr) []const u8 { return switch (e.*) { .column => |c| c, .column_idx => |c| c.name, else => "?column?", }; } pub fn cellValue(t: *Table, ci: usize, ri: usize) Value {
if (t.isNull(ci, ri)) return .null; switch (t.data[ci]) { .ints, .ints8, .ints16, .ints32 => return .{ .int = t.data[ci].intAt(ri) }, .floats => |a| { const f = a[ri]; if (t.cols[ci].numeric and f == @trunc(f) and @abs(f) < 9.0e18) return .{ .int = @intFromFloat(f) };
return .{ .float = f }; }, .strs => |s| return .{ .text = s.at(ri) }, } } fn evalOwned(t: *const Table, alloc: std.mem.Allocator, e: *sql.Expr, row: usize) !Value { return switch (evalScalar(t, e, row)) {
.null => .null, .int => |i| .{ .int = i }, .float => |f| .{ .float = f }, .str => |x| .{ .text = try alloc.dupe(u8, x) }, .boolean => |b| .{ .boolean = b }, }; } fn toValue(s: Scalar) Value {
return switch (s) { .null => .null, .int => |i| .{ .int = i }, .float => |f| .{ .float = f }, .str => |x| .{ .text = x }, .boolean => |b| .{ .boolean = b }, }; } const SortCtx = struct { t: *Table, sel: *sql.Select };
fn orderLess(ctx: SortCtx, a: u32, b: u32) bool { for (ctx.sel.order_by) |item| { const av = orderValue(ctx.t, ctx.sel, item.expr, a); const bv = orderValue(ctx.t, ctx.sel, item.expr, b);
const ord = Value.order(av, bv); if (ord == .eq) continue; const less = ord == .lt; return if (item.desc) !less else less; } return false; } fn orderValue(t: *Table, sel: *sql.Select, e: *sql.Expr, ri: u32) Value {
switch (e.*) { .column => |name| { if (t.find(name)) |ci| return cellValue(t, ci, ri); for (sel.items, 0..) |it, oi| { if (it.alias) |al| { if (std.ascii.eqlIgnoreCase(al, name)) return toValue(evalScalar(t, sel.items[oi].expr, ri));
} } return .null; }, else => return toValue(evalScalar(t, e, ri)), } } pub fn radixSortU64Parallel(alloc: std.mem.Allocator, keys: []u64, nthreads: usize) !void {
    const n = keys.len;
    if (n < 2) return;
    const nb: usize = @min(@max(nthreads, 1), 8);
    if (nb != 8) return radixSortU64(alloc, keys, 64);
    var counts: [8]usize = @splat(0);
    for (keys) |k| counts[@intCast(k >> 61)] += 1;
    var offs: [9]usize = @splat(0);
    for (0..8) |i| offs[i + 1] = offs[i] + counts[i];
    const tmp = try alloc.alloc(u64, n);
    defer alloc.free(tmp);
    var cur = offs;
    for (keys) |k| {
        const b: usize = @intCast(k >> 61);
        tmp[cur[b]] = k;
        cur[b] += 1;
    }
    const W = struct {
        alloc: std.mem.Allocator,
        keys: []u64,
        start: usize,
        end: usize,
        err: ?anyerror = null,
        fn run(w: *@This()) void {
            radixSortU64(w.alloc, w.keys[w.start..w.end], 64) catch |e| {
                w.err = e;
            };
        }
    };
    const ws = try alloc.alloc(W, nb);
    defer alloc.free(ws);
    const ths = try alloc.alloc(?std.Thread, nb);
    defer alloc.free(ths);
    for (0..nb) |ti| {
        const b0 = ti * (8 / nb);
        const b1 = if (ti + 1 == nb) 8 else (ti + 1) * (8 / nb);
        ws[ti] = .{ .alloc = alloc, .keys = tmp[offs[b0]..offs[b1]], .start = 0, .end = offs[b1] - offs[b0] };
        ths[ti] = std.Thread.spawn(.{ .stack_size = 8 << 20 }, W.run, .{&ws[ti]}) catch null;
        if (ths[ti] == null) ws[ti].run();
    }
    for (ths) |maybe| if (maybe) |th| th.join();
    for (ws) |w| if (w.err) |e| return e;
    @memcpy(keys, tmp);
}

pub fn radixSortU64(alloc: std.mem.Allocator, keys: []u64, bits: usize) !void { if (keys.len < 2 or bits == 0) return;
const rb: usize = 11; const R: usize = 1 << rb; const mask: u64 = R - 1; const tmp = try alloc.alloc(u64, keys.len); defer alloc.free(tmp); var src: []u64 = keys; var dst: []u64 = tmp;
var counts: [R]usize = @splat(0); var shift: usize = 0; while (shift < bits and shift < 64) : (shift += rb) { for (&counts) |*c| c.* = 0; for (src) |k| counts[@intCast((k >> @intCast(shift)) & mask)] += 1;
var sum: usize = 0; for (&counts) |*c| { const t = c.*; c.* = sum; sum += t; } for (src) |k| { const b: usize = @intCast((k >> @intCast(shift)) & mask); dst[counts[b]] = k; counts[b] += 1;
} const t2 = src; src = dst; dst = t2; } if (src.ptr != keys.ptr) @memcpy(keys, src); } fn topKFast(t: *Table, alloc: std.mem.Allocator, sel: *sql.Select, idx: *std.ArrayList(u32), k: usize) !bool {
const nk = sel.order_by.len; if (nk == 0 or nk > 3 or k == 0 or k >= idx.items.len) return false; var cis: [3]usize = undefined; var descs: [3]bool = undefined; for (sel.order_by, 0..) |item, i| {
const ci: usize = switch (item.expr.*) { .column_idx => |c| c.idx, .column => |nm| t.find(nm) orelse return false, else => return false, }; if (ci >= t.data.len) return false; cis[i] = ci; descs[i] = item.desc;
} const Ctx = struct { t: *Table, cis: []const usize, descs: []const bool, fn less(c: @This(), a: u32, b: u32) bool { var i: usize = 0; while (i < c.cis.len) : (i += 1) { const ord: std.math.Order = switch (c.t.data[c.cis[i]]) {
.ints, .ints8, .ints16, .ints32 => std.math.order(c.t.data[c.cis[i]].intAt(a), c.t.data[c.cis[i]].intAt(b)), .floats => |v| std.math.order(v[a], v[b]), .strs => |sd| std.mem.order(u8, sd.at(a), sd.at(b)),
}; if (ord == .eq) continue; const lt = ord == .lt; return if (c.descs[i]) !lt else lt; } return false; } }; const ctx = Ctx{ .t = t, .cis = cis[0..nk], .descs = descs[0..nk] }; const heap = try alloc.alloc(u32, k); defer alloc.free(heap);
@memcpy(heap, idx.items[0..k]); var i: usize = k / 2; while (i > 0) { i -= 1; siftDownFast(ctx, heap, i); } for (idx.items[k..]) |ri| { if (ctx.less(ri, heap[0])) { heap[0] = ri; siftDownFast(ctx, heap, 0);
} } std.mem.sort(u32, heap, ctx, Ctx.less); idx.clearRetainingCapacity(); try idx.appendSlice(alloc, heap); return true; } fn siftDownFast(ctx: anytype, heap: []u32, start: usize) void {
var i = start; while (true) { var worst = i; const l = 2 * i + 1; const r = 2 * i + 2; if (l < heap.len and ctx.less(heap[worst], heap[l])) worst = l; if (r < heap.len and ctx.less(heap[worst], heap[r])) worst = r;
if (worst == i) break; const tmp = heap[i]; heap[i] = heap[worst]; heap[worst] = tmp; i = worst; } } fn topK(t: *Table, alloc: std.mem.Allocator, sel: *sql.Select, idx: *std.ArrayList(u32), k: usize) !void {
const heap = try alloc.alloc(u32, k); @memcpy(heap, idx.items[0..k]); var i: usize = k / 2; while (i > 0) { i -= 1; siftDown(t, sel, heap, i); } for (idx.items[k..]) |ri| { if (orderLess(SortCtx{ .t = t, .sel = sel }, ri, heap[0])) {
heap[0] = ri; siftDown(t, sel, heap, 0); } } std.mem.sort(u32, heap, SortCtx{ .t = t, .sel = sel }, orderLess); idx.clearRetainingCapacity(); try idx.appendSlice(alloc, heap); } fn siftDown(t: *Table, sel: *sql.Select, heap: []u32, start: usize) void {
var i = start; while (true) { var worst = i; const l = 2 * i + 1; const r = 2 * i + 2; if (l < heap.len and orderLess(SortCtx{ .t = t, .sel = sel }, heap[worst], heap[l])) worst = l;
if (r < heap.len and orderLess(SortCtx{ .t = t, .sel = sel }, heap[worst], heap[r])) worst = r; if (worst == i) break; std.mem.swap(u32, &heap[i], &heap[worst]); i = worst; } } fn exprUsize(t: *Table, e: *sql.Expr) usize {
const v = evalScalar(t, e, 0); return switch (v) { .null => 0, .str => |s| std.fmt.parseInt(usize, std.mem.trim(u8, s, " \t\r\n"), 10) catch 0, .int => |i| if (i < 0) 0 else @intCast(i), .float => |f| if (f < 0) 0 else @intFromFloat(f), .boolean => |b| @intFromBool(b),
}; } fn isAggName(name: []const u8) bool { return std.ascii.eqlIgnoreCase(name, "count") or std.ascii.eqlIgnoreCase(name, "sum") or std.ascii.eqlIgnoreCase(name, "avg") or std.ascii.eqlIgnoreCase(name, "min") or
std.ascii.eqlIgnoreCase(name, "max"); } fn collectAggs(t: *Table, alloc: std.mem.Allocator, e: *sql.Expr, specs: *std.ArrayList(AggSpec)) !void { switch (e.*) { .call => |c| { if (isAggName(c.name)) {
const kind: AggKind = if (std.ascii.eqlIgnoreCase(c.name, "count")) (if (c.star or c.args.len == 0) .count_all else if (c.distinct) .count_distinct else .count) else if (std.ascii.eqlIgnoreCase(c.name, "sum"))
.sum else if (std.ascii.eqlIgnoreCase(c.name, "avg")) .avg else if (std.ascii.eqlIgnoreCase(c.name, "min")) .min else .max; var col: i32 = -1; var arg_expr: ?*sql.Expr = null; var offset: i64 = 0;
if (!c.star and c.args.len > 0) { arg_expr = c.args[0]; if (colIndex(t, c.args[0])) |ci| col = @intCast(ci); if (c.args[0].* == .binary) { const b = c.args[0].binary; if (b.op == .add or b.op == .sub) {
if (colIndex(t, b.lhs)) |ci| { if (b.rhs.* == .int) { col = @intCast(ci); offset = if (b.op == .add) b.rhs.int else -b.rhs.int; arg_expr = null; } } } } } try specs.append(alloc, .{ .kind = kind, .col = col, .expr = arg_expr, .offset = offset });
return; } for (c.args) |a| try collectAggs(t, alloc, a, specs); }, .binary => |b| { try collectAggs(t, alloc, b.lhs, specs); try collectAggs(t, alloc, b.rhs, specs); }, .negate => |x| try collectAggs(t, alloc, x, specs),
.not => |x| try collectAggs(t, alloc, x, specs), .is_null => |x| try collectAggs(t, alloc, x.operand, specs), .like => |x| { try collectAggs(t, alloc, x.operand, specs); try collectAggs(t, alloc, x.pattern, specs);
}, .in_list => |x| try collectAggs(t, alloc, x.operand, specs), .between => |x| { try collectAggs(t, alloc, x.operand, specs); try collectAggs(t, alloc, x.low, specs); try collectAggs(t, alloc, x.high, specs);
}, .cast => |x| try collectAggs(t, alloc, x.operand, specs), else => {}, } } const Acc = struct { isum: i128 = 0, fsum: f64 = 0, n: i64 = 0, best: Value = .null, has_best: bool = false,
has_float: bool = false, set: ?*std.StringHashMap(void) = null, iset: ?*std.AutoHashMap(i64, void) = null, }; const Group = struct { first: u32, acc_off: usize, }; const GroupTable = struct {
t: *Table, group_cols: []u32, slots: []u32, mask: u64, groups: std.ArrayList(Group), accs: std.ArrayList(Acc), nspecs: usize, alloc: std.mem.Allocator, fn init(t: *Table, alloc: std.mem.Allocator, group_cols: []u32, cap_hint: usize) !GroupTable {
var cap: usize = 16; while (cap < cap_hint * 2) cap <<= 1; const slots = try alloc.alloc(u32, cap); @memset(slots, 0); return .{ .t = t, .group_cols = group_cols, .slots = slots, .mask = cap - 1,
.groups = .empty, .accs = .empty, .nspecs = 0, .alloc = alloc, }; } fn deinit(self: *GroupTable) void { self.groups.deinit(self.alloc); self.accs.deinit(self.alloc); if (self.slots.len > 0) self.alloc.free(self.slots);
} fn initEmpty(t: *Table, alloc: std.mem.Allocator, group_cols: []u32) GroupTable { return .{ .t = t, .group_cols = group_cols, .slots = &.{}, .mask = 0, .groups = .empty, .accs = .empty,
.nspecs = 0, .alloc = alloc, }; } fn hashRow(self: *const GroupTable, ri: u32) u64 { var h: u64 = 0x9e3779b97f4a7c15; for (self.group_cols) |ci| { switch (self.t.data[ci]) { .ints, .ints8, .ints16, .ints32 => {
h ^= @bitCast(self.t.data[ci].intAt(ri)); h *%= 0x100000001b3; }, .floats => |a| { h ^= @bitCast(a[ri]); h *%= 0x100000001b3; }, .strs => |s| { if (self.t.enc[ci]) |e| { h ^= e.ids[ri];
} else { h ^= std.hash.Wyhash.hash(0, s.at(ri)); } h *%= 0x100000001b3; }, } } return h; } fn keysEqual(self: *GroupTable, a: u32, b: u32) bool { for (self.group_cols) |ci| { switch (self.t.data[ci]) {
.ints, .ints8, .ints16, .ints32 => if (self.t.data[ci].intAt(a) != self.t.data[ci].intAt(b)) return false, .floats => |arr| if (arr[a] != arr[b]) return false, .strs => |s| { const ea = self.t.enc[ci];
if (ea != null) { if (ea.?.ids[a] != ea.?.ids[b]) return false; } else if (!std.mem.eql(u8, s.at(a), s.at(b))) return false; }, } } return true; } fn findOrPut(self: *GroupTable, ri: u32, specs: []const AggSpec) !u32 {
return self.findOrPutHashed(ri, self.hashRow(ri), specs); } fn growSlots(self: *GroupTable) !void { const old = self.slots; var cap: usize = if (old.len == 0) 64 else old.len * 2;
while (cap < (self.groups.items.len + 1) * 2) cap <<= 1; const slots = try self.alloc.alloc(u32, cap); @memset(slots, 0); self.slots = slots; self.mask = cap - 1; if (old.len > 0) self.alloc.free(old);
for (self.groups.items, 0..) |g, gi| { var idx: usize = @intCast(self.hashRow(g.first) & self.mask); while (slots[idx] != 0) idx = (idx + 1) & @as(usize, @intCast(self.mask)); slots[idx] = @intCast(gi + 1);
} } fn findOrPutHashed(self: *GroupTable, ri: u32, h: u64, specs: []const AggSpec) !u32 { if (self.slots.len == 0 or (self.groups.items.len + 1) * 4 >= self.slots.len * 3) try self.growSlots();
var idx: usize = @intCast(h & self.mask); while (true) { const slot = self.slots[idx]; if (slot == 0) { const gidx: u32 = @intCast(self.groups.items.len); if (self.nspecs == 0) self.nspecs = specs.len;
const off = self.accs.items.len; try self.accs.resize(self.alloc, off + specs.len); for (self.accs.items[off .. off + specs.len]) |*a| a.* = .{}; try self.groups.append(self.alloc, .{ .first = ri, .acc_off = off });
self.slots[idx] = gidx + 1; return gidx; } const g = slot - 1; if (self.keysEqual(self.groups.items[g].first, ri)) return g; idx = (idx + 1) & @as(usize, @intCast(self.mask)); } }
}; fn accUpdate(acc: *Acc, spec: AggSpec, t: *Table, ri: u32, alloc: std.mem.Allocator) !void { if (spec.kind != .count_all and spec.col >= 0 and t.isNull(@intCast(spec.col), ri)) return;
if (spec.kind == .count_distinct and spec.col >= 0 and t.isNull(@intCast(spec.col), ri)) return; switch (spec.kind) { .count_all => acc.n += 1, .count => { if (spec.col >= 0) acc.n += 1 else if (spec.expr != null) acc.n += 1;
}, .sum, .avg => { if (spec.col < 0) { if (spec.expr) |e| { switch (evalScalar(t, e, ri)) { .null, .boolean => {}, .int => |x| { acc.isum += x; acc.n += 1; }, .float => |x| { acc.has_float = true; acc.fsum += x;
acc.n += 1; }, .str => {}, } } return; } switch (t.data[@intCast(spec.col)]) { .ints, .ints8, .ints16, .ints32 => { acc.isum += t.data[@intCast(spec.col)].intAt(ri) + spec.offset;
acc.n += 1; }, .floats => |a| { acc.has_float = true; acc.fsum += a[ri]; acc.n += 1; }, .strs => {}, } }, .min, .max => { if (spec.col >= 0) { const ci: usize = @intCast(spec.col);
if (t.data[ci] == .strs) { if (t.enc[ci]) |e| { if (e.rank.len > 0) { const r = e.rank[@intCast(e.ids[ri])]; const better = !acc.has_best or (if (spec.kind == .min) r < @as(u32, @intCast(acc.n)) else r > @as(u32, @intCast(acc.n)));
if (better) { acc.best = .{ .text = t.data[ci].strs.at(ri) }; acc.n = @intCast(r); acc.has_best = true; } return; } } } } const v: Value = if (spec.col < 0) (if (spec.expr) |e| toValue(evalScalar(t, e, ri)) else return)
else cellValue(t, @intCast(spec.col), ri); if (!acc.has_best) { acc.best = v; acc.has_best = true; } else { const ord = Value.order(v, acc.best); const better = if (spec.kind == .min) ord == .lt else ord == .gt;
if (better) acc.best = v; } }, .count_distinct => { if (spec.col < 0) return; switch (t.data[@intCast(spec.col)]) { .ints, .ints8, .ints16, .ints32 => { if (acc.iset == null) { const set = try alloc.create(std.AutoHashMap(i64, void));
set.* = std.AutoHashMap(i64, void).init(alloc); acc.iset = set; } const gop = try acc.iset.?.getOrPut(t.data[@intCast(spec.col)].intAt(ri)); if (!gop.found_existing) acc.n += 1; },
.floats => |a| { if (acc.set == null) { const set = try alloc.create(std.StringHashMap(void)); set.* = std.StringHashMap(void).init(alloc); acc.set = set; } const key = try std.fmt.allocPrint(alloc, "{d}", .{a[ri]});
const gop = try acc.set.?.getOrPut(key); if (!gop.found_existing) acc.n += 1; }, .strs => |st| { if (acc.set == null) { const set = try alloc.create(std.StringHashMap(void)); set.* = std.StringHashMap(void).init(alloc); acc.set = set;
} const gop = try acc.set.?.getOrPut(st.at(ri)); if (!gop.found_existing) acc.n += 1; }, } }, } } fn finalize(acc: *Acc, spec: AggSpec) Value { return switch (spec.kind) { .count_all, .count, .count_distinct => .{ .int = acc.n },
.sum => { if (acc.n == 0) return .null; if (acc.has_float) return .{ .float = acc.fsum }; return .{ .int = @intCast(acc.isum) }; }, .avg => { if (acc.n == 0) return .null; if (acc.has_float) return .{ .float = acc.fsum / @as(f64, @floatFromInt(acc.n)) };
return .{ .float = @as(f64, @floatFromInt(acc.isum)) / @as(f64, @floatFromInt(acc.n)) }; }, .min, .max => if (acc.has_best) acc.best else .null, }; } fn findSpecIndex(specs: []const AggSpec, t: *Table, e: *sql.Expr) ?usize {
if (e.* != .call) return null; const c = e.call; const kind: AggKind = if (std.ascii.eqlIgnoreCase(c.name, "count")) (if (c.star or c.args.len == 0) .count_all else if (c.distinct) .count_distinct else .count)
else if (std.ascii.eqlIgnoreCase(c.name, "sum")) .sum else if (std.ascii.eqlIgnoreCase(c.name, "avg")) .avg else if (std.ascii.eqlIgnoreCase(c.name, "min")) .min else if (std.ascii.eqlIgnoreCase(c.name, "max"))
.max else return null; var col: i32 = -1; var offset: i64 = 0; if (!c.star and c.args.len > 0) { const a0 = c.args[0]; if (colIndex(t, a0)) |ci| col = @intCast(ci); if (a0.* == .binary) {
const b = a0.binary; if (b.op == .add or b.op == .sub) { if (colIndex(t, b.lhs)) |ci| { if (b.rhs.* == .int) { col = @intCast(ci); offset = if (b.op == .add) b.rhs.int else -b.rhs.int;
} } } } } for (specs, 0..) |sp, i| { if (sp.kind == kind and sp.col == col and sp.offset == offset) return i; } return null; } fn jitPrecompute(t: *Table, alloc: std.mem.Allocator, specs: []const AggSpec) ![]?i64 {
const n = t.nrows; const out = try alloc.alloc(?i64, specs.len); for (out) |*o| o.* = null; if (n < 16) return out; var exe = try jit.compileSumI64Vec16(alloc); defer exe.deinit();
const f = exe.as(*const fn ([*]const i64, usize) callconv(.c) i64); for (specs, 0..) |spec, si| { if ((spec.kind != .sum and spec.kind != .avg) or spec.col < 0) continue; if (!t.data[@intCast(spec.col)].isInt()) continue;
const dvals = &t.data[@intCast(spec.col)]; var reused = false; for (specs[0..si], 0..) |prev, pi| { if ((prev.kind == .sum or prev.kind == .avg) and prev.col == spec.col) { if (out[pi]) |v| {
out[si] = v; reused = true; break; } } } if (reused) continue; var max_abs: u64 = 0; const step = @max(n / 1024, 1); var i: usize = 0; while (i < n) : (i += step) { const v = dvals.intAt(i);
const a: u64 = @intCast(if (v < 0) -%v else v); if (a > max_abs) max_abs = a; } const limit: u128 = @as(u128, max_abs) * n; if (limit > @as(u128, std.math.maxInt(i64))) continue; const groups = n / 16;
var total: i64 = 0; if (dvals.i64Slice()) |vals| { if (groups > 0) total = f(@ptrCast(vals.ptr), groups); var j: usize = groups * 16; while (j < n) : (j += 1) total += vals[j]; } else {
var j: usize = 0; while (j < n) : (j += 1) total += dvals.intAt(j); } out[si] = total; } return out; } fn countDistinctI64(t: *Table, alloc: std.mem.Allocator, col: usize, sel: Sel, s: *Scratch) !i64 {
if (!t.data[col].isInt()) return 0; if (t.data[col].i64Slice()) |a| return countDistinctInts(t, alloc, col, a, sel, s); const tmp = try alloc.alloc(i64, t.nrows); defer alloc.free(tmp);
for (0..t.nrows) |i| tmp[i] = t.data[col].intAt(i); return countDistinctInts(t, alloc, col, tmp, sel, s); } fn countDistinctDense(alloc: std.mem.Allocator, arr: []const u32, sel: Sel, dcount: usize) !i64 {
const n = sel.len(); if (n == 0 or dcount == 0) return 0; const words = (dcount + 63) / 64; const T = @min(@max(std.Thread.getCpuCount() catch 4, 2), 16); const bits = try alloc.alloc(u64, words * T); defer alloc.free(bits);
@memset(bits, 0); const W = struct { arr: []const u32, sel: Sel, bits: []u64, start: usize, end: usize, fn run(self: *@This()) void { var i = self.start; while (i < self.end) : (i += 1) {
const id: u64 = self.arr[self.sel.at(i)]; self.bits[@intCast(id >> 6)] |= @as(u64, 1) << @intCast(id & 63); } } }; var workers = try alloc.alloc(W, T); defer alloc.free(workers); var threads: [16]?std.Thread = undefined;
const chunk = (n + T - 1) / T; for (0..T) |t| { const s0 = t * chunk; const e0 = @min(s0 + chunk, n); workers[t] = .{ .arr = arr, .sel = sel, .bits = bits[t * words .. (t + 1) * words], .start = s0, .end = e0 };
threads[t] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, W.run, .{&workers[t]}) catch null; if (threads[t] == null) W.run(&workers[t]); if (threads[t] == null) workers[t].run(); }
for (0..T) |t| if (threads[t]) |th| th.join(); var total: i64 = 0; for (0..words) |w| { var acc: u64 = 0; for (0..T) |t| acc |= bits[t * words + w]; total += @popCount(acc); } return total;
} inline fn fibHash(bits: u6, v: i64) u64 { const h = @as(u64, @bitCast(v)) *% 0x9E3779B97F4A7C15; return h >> @intCast(64 - @as(u32, bits)); } fn countDistinctDenseShift(alloc: std.mem.Allocator, arr: []const i64, sel: Sel, lo: i64, span: usize) !i64 {
    const words = (span + 63) / 64;
    const T: usize = @min(@max(std.Thread.getCpuCount() catch 4, 2), 16);
    const bits = try alloc.alloc(u64, words * T);
    defer alloc.free(bits);
    @memset(bits, 0);
    const W = struct {
        arr: []const i64, sel: Sel, bits: []u64, lo: i64, start: usize, end: usize,
        fn run(self: *@This()) void {
            var i = self.start;
            while (i < self.end) : (i += 1) {
                const v: u64 = @intCast(self.arr[self.sel.at(i)] - self.lo);
                self.bits[@intCast(v >> 6)] |= @as(u64, 1) << @intCast(v & 63);
            }
        }
    };
    var workers = try alloc.alloc(W, T);
    defer alloc.free(workers);
    var threads: [16]?std.Thread = undefined;
    const n = sel.len();
    const chunk = (n + T - 1) / T;
    for (0..T) |t| {
        const s0 = t * chunk;
        const e0 = @min(s0 + chunk, n);
        workers[t] = .{ .arr = arr, .sel = sel, .bits = bits[t * words .. (t + 1) * words], .lo = lo, .start = s0, .end = e0 };
        threads[t] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, W.run, .{&workers[t]}) catch null;
        if (threads[t] == null) W.run(&workers[t]);
    }
    for (0..T) |t| if (threads[t]) |th| th.join();
    var total: i64 = 0;
    for (0..words) |w| {
        var acc: u64 = 0;
        for (0..T) |t| acc |= bits[t * words + w];
        total += @popCount(acc);
    }
    return total;
}
fn countDistinctInts(t: *Table, alloc: std.mem.Allocator, col: usize, arr: []const i64, sel: Sel, s: *Scratch) !i64 {
const n = sel.len(); if (n == 0) return 0;
if (col < t.stats.len) { if (t.stats[col]) |st| { if (st.len > 0) { var lo: i64 = std.math.maxInt(i64); var hi: i64 = std.math.minInt(i64); for (st) |b| { lo = @min(lo, b.min); hi = @max(hi, b.max); } const span: u64 = @bitCast(hi -% lo); if (span <= (1 << 26)) return countDistinctDenseShift(alloc, arr, sel, lo, @as(usize, @intCast(span)) + 1); } } } const T: usize = @min(@max(std.Thread.getCpuCount() catch 4, 2), 16); profReset(); const buckets = try alloc.alloc(usize, T + 1); defer alloc.free(buckets);
@memset(buckets, 0); for (0..n) |i| { const b: usize = @intCast(fibHash(3, arr[sel.at(i)]) & (T - 1)); buckets[b + 1] += 1; } for (1..T + 1) |k| buckets[k] += buckets[k - 1]; const part_reuse = s.alloc(i64, n);
const part = part_reuse orelse try alloc.alloc(i64, n); defer if (part_reuse == null) alloc.free(part); const cur = try alloc.alloc(usize, T); defer alloc.free(cur); @memcpy(cur, buckets[0..T]);
for (0..n) |i| { const v = arr[sel.at(i)]; const b: usize = @intCast(fibHash(3, v) & (T - 1)); part[cur[b]] = v; cur[b] += 1; } prof("cd:scatter"); const W = struct { vals: []const i64,
out: *i64, alloc: std.mem.Allocator, fn run(self: *@This()) void { const m = self.vals.len; var cap2: usize = 16; while (cap2 < m * 2 + 16) cap2 <<= 1; const keys = self.alloc.alloc(u64, cap2) catch return;
defer self.alloc.free(keys); const occ = self.alloc.alloc(u64, cap2 / 64) catch return; defer self.alloc.free(occ); @memset(keys, 0); @memset(occ, 0); const mask = cap2 - 1; var count: i64 = 0;
for (self.vals) |v| { const bits: u64 = @bitCast(v); var idx: usize = @intCast(fibHash(32, v) & mask); while (true) { const w = idx >> 6; const bit = @as(u64, 1) << @intCast(idx & 63);
if (occ[w] & bit == 0) { occ[w] |= bit; keys[idx] = bits; count += 1; break; } if (keys[idx] == bits) break; idx = (idx + 1) & mask; } } self.out.* = count; } }; var counts = try alloc.alloc(i64, T); defer alloc.free(counts);
@memset(counts, 0); var workers = try alloc.alloc(W, T); defer alloc.free(workers); var threads: [16]?std.Thread = undefined; for (0..T) |i| { workers[i] = .{ .vals = part[buckets[i]..buckets[i + 1]], .out = &counts[i], .alloc = std.heap.page_allocator };
threads[i] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, W.run, .{&workers[i]}) catch null; if (threads[i] == null) workers[i].run(); } for (0..T) |i| if (threads[i]) |th| th.join(); prof("cd:dedupe");
var total: i64 = 0; for (counts) |c| total += c; return total; } fn countDistinctStr(t: *Table, alloc: std.mem.Allocator, col: usize, sel: Sel) !?i64 { const n = sel.len(); if (n == 0) return 0;
const strs = t.data[col].strs; const nthreads = @min(@max(std.Thread.getCpuCount() catch 4, 2), 16); const buckets = try alloc.alloc(usize, nthreads + 1); defer alloc.free(buckets);
@memset(buckets, 0); for (0..n) |i| { const s = strs.at(sel.at(i)); const h = std.hash.Wyhash.hash(0, s); buckets[(h & (nthreads - 1)) + 1] += 1; } for (1..nthreads + 1) |i| buckets[i] += buckets[i - 1];
const part = try alloc.alloc(u32, n); defer alloc.free(part); const cur = try alloc.alloc(usize, nthreads); defer alloc.free(cur); @memcpy(cur, buckets[0..nthreads]); for (0..n) |i| {
const ri = sel.at(i); const s = strs.at(ri); const b = std.hash.Wyhash.hash(0, s) & (nthreads - 1); part[cur[b]] = ri; cur[b] += 1; } const W = struct { strs: StrData, rows: []const u32,
out: *i64, alloc: std.mem.Allocator, fn run(self: *@This()) void { var set = std.StringHashMap(void).init(self.alloc); defer set.deinit(); for (self.rows) |ri| set.put(self.strs.at(ri), {}) catch return;
self.out.* = @intCast(set.count()); } }; var counts = try alloc.alloc(i64, nthreads); defer alloc.free(counts); @memset(counts, 0); var arenas = try alloc.alloc(std.heap.ArenaAllocator, nthreads);
defer alloc.free(arenas); var workers = try alloc.alloc(W, nthreads); defer alloc.free(workers); var threads: [16]?std.Thread = undefined; for (0..nthreads) |i| { arenas[i] = std.heap.ArenaAllocator.init(std.heap.page_allocator);
workers[i] = .{ .strs = strs, .rows = part[buckets[i]..buckets[i + 1]], .out = &counts[i], .alloc = arenas[i].allocator() }; threads[i] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, W.run, .{&workers[i]}) catch null;
if (threads[i] == null) workers[i].run(); } for (0..nthreads) |i| if (threads[i]) |th| th.join(); var total: i64 = 0; for (counts) |c| total += c; for (arenas) |*a| a.deinit(); return total;
} fn denseGroupAgg( t: *Table, alloc: std.mem.Allocator, group_col: u32, specs: []const AggSpec, selection: Sel, s: *Scratch, ) !?ShardedGroups { _ = s; if (group_col >= t.enc.len) return null;
const ge = t.enc[group_col] orelse return null; if (t.valid.len > group_col and t.valid[group_col] != null) return null; const gvals: []const u32 = ge.ids; const ng = ge.first.len;
const n = selection.len(); if (ng == 0 or n < 16_384) return null; const nspec = specs.len; if (nspec == 0 or nspec > 8) return null; var kind: [8]u8 = @splat(0); var src_col: [8]usize = @splat(0);
var lens_by_col: [32]?[]i64 = @splat(null); defer for (&lens_by_col) |*lp| if (lp.*) |l| alloc.free(l); for (specs, 0..) |sp, si| { switch (sp.kind) { .count_all => kind[si] = 0, .count => {
if (sp.col < 0) return null; const ci: usize = @intCast(sp.col); if (!t.data[ci].isInt()) return null; kind[si] = 0; }, .sum, .avg => { if (sp.col >= 0) { const ci: usize = @intCast(sp.col);
if (!t.data[ci].isInt()) return null; kind[si] = 1; src_col[si] = ci; } else if (sp.expr) |e| { if (e.* != .call) return null; const c = e.call; if (!std.ascii.eqlIgnoreCase(c.name, "length") or c.args.len != 1) return null;
const ci = colIndex(t, c.args[0]) orelse return null; if (ci >= t.data.len or t.data[ci] != .strs) return null; const se = t.enc[ci] orelse return null; if (lens_by_col[ci] == null) {
const lens = try alloc.alloc(i64, se.first.len); for (se.first, 0..) |row, id| lens[id] = @intCast(t.data[ci].strs.at(row).len); lens_by_col[ci] = lens; } kind[si] = 2; src_col[si] = ci;
} else return null; }, .count_distinct => return null, .min, .max => return null, } } const per = ng * nspec; var need_sums = false; for (specs) |sp| { if (sp.kind == .sum or sp.kind == .avg) need_sums = true;
} const T: usize = @min(@max(std.Thread.getCpuCount() catch 4, 2), 16); const bytes_per = per * 4 + (if (need_sums) per * 16 else 0); const nth = if (bytes_per * T <= (96 << 20)) T else 1;
const sums_opt: ?[]i128 = if (need_sums) try alloc.alloc(i128, nth * per) else null; defer if (sums_opt) |sl| alloc.free(sl); const sums: []i128 = sums_opt orelse &.{}; const cnts = try alloc.alloc(u32, nth * per); defer alloc.free(cnts);
if (sums.len > 0) @memset(sums, 0); @memset(cnts, 0); const W = struct { t: *Table, gvals: []const u32, specs: []const AggSpec, kind: []const u8, src_col: []const usize, lens: []const ?[]i64,
sel: Sel, sums: []i128, cnts: []u32, start: usize, end: usize, fn run(self: *@This()) void { const ns = self.specs.len; var i = self.start; while (i < self.end) : (i += 1) { const ri = self.sel.at(i);
const gid: usize = self.gvals[ri]; const base = gid * ns; for (self.specs, 0..) |sp, si| { switch (sp.kind) { .count_all => self.cnts[base + si] += 1, .count => { if (sp.col >= 0 and self.t.isNull(@intCast(sp.col), ri)) continue;
self.cnts[base + si] += 1; }, .sum, .avg => { var v: i64 = 0; switch (self.kind[si]) { 1 => { if (self.t.isNull(self.src_col[si], ri)) continue; v = self.t.data[self.src_col[si]].intAt(ri);
}, 2 => { const l = self.lens[self.src_col[si]] orelse continue; const ids = self.t.enc[self.src_col[si]].?.ids; v = l[@intCast(ids[ri])]; }, else => return, } if (self.sums.len > 0) self.sums[base + si] += v + sp.offset;
self.cnts[base + si] += 1; }, .count_distinct, .min, .max => {}, } } } } }; var workers = try alloc.alloc(W, nth); defer alloc.free(workers); var threads: [16]?std.Thread = undefined;
const chunk = (n + nth - 1) / nth; for (0..nth) |ti| { workers[ti] = .{ .t = t, .gvals = gvals, .specs = specs, .kind = &kind, .src_col = &src_col, .lens = &lens_by_col, .sel = selection,
.sums = if (sums.len > 0) sums[ti * per .. (ti + 1) * per] else &.{}, .cnts = cnts[ti * per .. (ti + 1) * per], .start = ti * chunk, .end = @min((ti + 1) * chunk, n), }; threads[ti] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, W.run, .{&workers[ti]}) catch null;
if (threads[ti] == null) workers[ti].run(); } for (0..nth) |ti| if (threads[ti]) |th| th.join(); var present: usize = 0; for (0..ng) |g| { var any = false; for (specs, 0..) |_, si| {
var sn: i64 = 0; for (0..nth) |ti| sn += @as(i64, cnts[ti * per + g * nspec + si]); if (sn > 0) any = true; } if (any) present += 1; } const groups = try alloc.alloc(Group, present);
const accs = try alloc.alloc(Acc, present * nspec); var gp: usize = 0; for (0..ng) |g| { var any = false; for (specs, 0..) |_, si| { var sn: i64 = 0; for (0..nth) |ti| sn += @as(i64, cnts[ti * per + g * nspec + si]);
if (sn > 0) any = true; } if (!any) continue; groups[gp] = .{ .first = ge.first[g], .acc_off = gp * nspec }; for (specs, 0..) |sp, si| { const k = g * nspec + si; var sn: i64 = 0;
var ss: i128 = 0; for (0..nth) |ti| { sn += @as(i64, cnts[ti * per + k]); if (sums.len > 0) ss += sums[ti * per + k]; } var acc = Acc{}; switch (sp.kind) { .count_all, .count => acc.n = sn,
.sum => { acc.isum = ss; acc.n = 1; }, .avg => { acc.isum = ss; acc.n = sn; }, .count_distinct, .min, .max => {}, } accs[gp * nspec + si] = acc; } gp += 1; } return .{ .groups = groups, .accs = accs };
} fn radixSortInto(comptime rb: usize, keys: []u64, tmp: []u64, bits: usize) void { if (keys.len < 2 or bits == 0) return; const R: usize = 1 << rb; const mask: u64 = R - 1; var src: []u64 = keys;
var dst: []u64 = tmp; var counts: [R]usize = @splat(0); var shift: usize = 0; while (shift < bits and shift < 64) : (shift += rb) { for (&counts) |*c| c.* = 0; for (src) |k| counts[@intCast((k >> @intCast(shift)) & mask)] += 1;
var sum: usize = 0; for (&counts) |*c| { const t = c.*; c.* = sum; sum += t; } for (src) |k| { const b: usize = @intCast((k >> @intCast(shift)) & mask); dst[counts[b]] = k; counts[b] += 1;
} const t2 = src; src = dst; dst = t2; } if (src.ptr != keys.ptr) @memcpy(keys, src); } 
const GidSrc = struct {
    ids: ?[]const u32 = null,
    vals: ?Data = null,
    lo: i64 = 0,
    n: usize = 0,
    inline fn at(self: GidSrc, ri: usize) u32 {
        if (self.ids) |s| return s[ri];
        return @intCast(self.vals.?.intAt(ri) - self.lo);
    }
};

fn makeGidSrc(t: *Table, col: u32) ?GidSrc {
    if (col >= t.cols.len) return null;
    if (t.valid.len > col and t.valid[col] != null) return null;
    if (t.enc[col]) |e| {
        if (e.ids.len < t.nrows or e.first.len == 0) return null;
        return .{ .ids = e.ids, .n = e.first.len };
    }
    if (!t.data[col].isInt()) return null;
    const st = if (col < t.stats.len) t.stats[col] else null;
    if (st == null or st.?.len == 0) return null;
    var lo: i64 = st.?[0].min;
    var hi: i64 = st.?[0].max;
    for (st.?) |b| {
        lo = @min(lo, b.min);
        hi = @max(hi, b.max);
    }
    const span = @as(u64, @bitCast(hi -% lo)) + 1;
    if (span > (1 << 21)) return null;
    return .{ .vals = t.data[col], .lo = lo, .n = @intCast(span) };
}

fn groupedDistinctFast(
    t: *Table,
    alloc: std.mem.Allocator,
    group_cols: []const u32,
    specs: []const AggSpec,
    selection: Sel,
) !?ShardedGroups {
    if (group_cols.len == 0 or group_cols.len > 2) return null;
    var src: [2]GidSrc = undefined;
    var ng: usize = 1;
    for (group_cols, 0..) |gc, gi| {
        const gs = makeGidSrc(t, gc) orelse return null;
        if (gs.n == 0) return null;
        if (ng * gs.n > (1 << 24)) return null;
        ng *= gs.n;
        src[gi] = gs;
    }
    const two = group_cols.len == 2;
    var dsi: ?usize = null;
    for (specs, 0..) |sp, si| {
        switch (sp.kind) {
            .count_distinct => {
                if (dsi != null or sp.col < 0) return null;
                dsi = si;
            },
            .count_all, .count => {},
            .sum, .avg => {
                if (sp.col < 0) return null;
                if (!t.data[@intCast(sp.col)].isInt()) return null;
            },
            .min, .max => return null,
        }
    }
    const si_d = dsi orelse return null;
    const dcol: usize = @intCast(specs[si_d].col);
    if (dcol >= t.cols.len or !t.data[dcol].isInt()) return null;
    if (t.valid.len > dcol and t.valid[dcol] != null) return null;
    const n = selection.len();
    if (n < 65_536) return null;
    if (std.c.getenv("ZHDB_PROF") != null) std.debug.print("  [prof] gdf groups={d} ng={d} n={d}\n", .{ group_cols.len, ng, n });
    const nspec = specs.len;
    const per = ng * nspec;
    var need_sums = false;
    for (specs) |sp| {
        if (sp.kind == .sum or sp.kind == .avg) need_sums = true;
    }
    // Per-thread counters are ng * nspec wide, so a 6M-group query at 16
    // threads zeroes 385 MB and then has to merge T samples per group. Cap the
    // worker count so that buffer stays small; pass 1 is a simple count and
    // loses little from fewer threads.
    const per_bytes: usize = per * 4 + (if (need_sums) per * 16 else 0);
    var T: usize = @min(@max(std.Thread.getCpuCount() catch 4, 2), 16);
    while (T > 1 and T * per_bytes > (192 << 20)) T /= 2;
    const cnts = try alloc.alloc(u32, T * per);
    defer alloc.free(cnts);
    @memset(cnts, 0);
    const sums = if (need_sums) try alloc.alloc(i128, T * per) else try alloc.alloc(i128, 0);
    defer alloc.free(sums);
    if (sums.len > 0) @memset(sums, 0);
    const rep = try alloc.alloc(u32, ng);
    defer alloc.free(rep);
    @memset(rep, std.math.maxInt(u32));

    const pack_ids: ?[]const u32 = blk: {
        if (ng > (1 << 25)) break :blk null;
        if (dcol >= t.enc.len) break :blk null;
        const e = t.enc[dcol] orelse break :blk null;
        if (e.first.len == 0 or e.first.len >= (1 << 25)) break :blk null;
        if (e.ids.len < t.nrows) break :blk null;
        break :blk e.ids;
    };
    // Distinct pass: partition rows by hash(value) so each (group,value) pair is
    // owned by exactly one worker and needs no cross-worker merge.
    const buckets = try alloc.alloc(usize, T + 1);
    defer alloc.free(buckets);
    @memset(buckets, 0);
    const lbase = try alloc.alloc(usize, T * T);
    defer alloc.free(lbase);
    @memset(lbase, 0);
    // Scale the high hash bits to any worker count. The local table uses
    // the low bits, which must remain independent of the partition.
    const Partition = struct {
        values: Data,
        ids: ?[]const u32,
        workers: usize,
        inline fn bucket(self: @This(), ri: usize) usize {
            const v: i64 = if (self.ids) |ids| ids[ri] else self.values.intAt(ri);
            return @intCast((fibHash(32, v) * self.workers) >> 32);
        }
    };
    const partition = Partition{ .values = t.data[dcol], .ids = pack_ids, .workers = T };
    const A = struct {
        partition: Partition,
        histogram: []usize,
        t: *Table,
        src0: GidSrc,
        src1: GidSrc,
        two: bool,
        ng1: usize,
        specs: []const AggSpec,
        sel: Sel,
        start: usize,
        end: usize,
        cnts: []u32,
        sums: []i128,
        rep: []u32,
        fn run(a: *@This()) void {
            var local: [16]usize = @splat(0);
            defer @memcpy(a.histogram, local[0..a.histogram.len]);
            var i = a.start;
            while (i < a.end) : (i += 1) {
                const ri = a.sel.at(i);
                local[a.partition.bucket(ri)] += 1;
                const gid: usize = if (a.two) @as(usize, a.src0.at(ri)) * a.ng1 + a.src1.at(ri) else a.src0.at(ri);
                if (@atomicLoad(u32, &a.rep[gid], .monotonic) == std.math.maxInt(u32))
                    @atomicStore(u32, &a.rep[gid], @intCast(ri), .monotonic);
                const base = gid * a.specs.len;
                for (a.specs, 0..) |sp, si| {
                    switch (sp.kind) {
                        .count_all => a.cnts[base + si] += 1,
                        .count => {
                            if (sp.col >= 0 and a.t.isNull(@intCast(sp.col), ri)) continue;
                            a.cnts[base + si] += 1;
                        },
                        .sum, .avg => {
                            if (sp.col < 0) continue;
                            const ci: usize = @intCast(sp.col);
                            if (a.t.isNull(ci, ri)) continue;
                            if (a.sums.len > 0) a.sums[base + si] += a.t.data[ci].intAt(ri) + sp.offset;
                            a.cnts[base + si] += 1;
                        },
                        .count_distinct, .min, .max => {},
                    }
                }
            }
        }
    };
    {
        const ws = try alloc.alloc(A, T);
        defer alloc.free(ws);
        const ths = try alloc.alloc(?std.Thread, T);
        defer alloc.free(ths);
        const chunk = (n + T - 1) / T;
        for (0..T) |ti| {
            ws[ti] = .{ .t = t, .src0 = src[0], .src1 = if (two) src[1] else src[0], .two = two, .ng1 = if (two) src[1].n else 1, .specs = specs, .sel = selection, .start = ti * chunk, .end = @min((ti + 1) * chunk, n), .cnts = cnts[ti * per .. (ti + 1) * per], .sums = if (sums.len > 0) sums[ti * per .. (ti + 1) * per] else &.{}, .rep = rep, .partition = partition, .histogram = lbase[ti * T ..][0..T] };
            ths[ti] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, A.run, .{&ws[ti]}) catch null;
            if (ths[ti] == null) ws[ti].run();
        }
        for (ths) |mth| if (mth) |th| th.join();
    }

    const part = try alloc.alloc(u32, n);
    defer alloc.free(part);
    {
        for (0..T) |b| {
            var c: usize = 0;
            for (0..T) |ti| c += lbase[ti * T + b];
            buckets[b + 1] = c;
        }
        for (1..T + 1) |k| buckets[k] += buckets[k - 1];
    }
    {
        const bases = try alloc.alloc(usize, T * T);
        defer alloc.free(bases);
        for (0..T) |b| {
            var acc = buckets[b];
            for (0..T) |ti| {
                bases[ti * T + b] = acc;
                acc += lbase[ti * T + b];
            }
        }
        const SW = struct {
            partition: Partition,
            sel: Sel,
            part: []u32,
            bases: []const usize,
            sh: usize,
            start: usize,
            end: usize,
            ti: usize,
            fn run(x: *@This()) void {
                var cur: [16]usize = undefined;
                for (0..x.sh) |b| cur[b] = x.bases[x.ti * x.sh + b];
                var i = x.start;
                while (i < x.end) : (i += 1) {
                    const ri = x.sel.at(i);
                    const b = x.partition.bucket(ri);
                    x.part[cur[b]] = @intCast(ri);
                    cur[b] += 1;
                }
            }
        };
        const chunk = (n + T - 1) / T;
        var sw: [16]SW = undefined;
        var st: [16]?std.Thread = undefined;
        for (0..T) |ti| {
            const s0 = ti * chunk;
            const e0 = @min(s0 + chunk, n);
            sw[ti] = .{ .partition = partition, .sel = selection, .part = part, .bases = bases, .sh = T, .start = s0, .end = e0, .ti = ti };
            st[ti] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, SW.run, .{&sw[ti]}) catch null;
            if (st[ti] == null and s0 < e0) sw[ti].run();
        }
        for (0..T) |ti| if (st[ti]) |th| th.join();
    }
    const dcnts = try alloc.alloc(u64, T * ng);
    defer alloc.free(dcnts);
    @memset(dcnts, 0);
    const D = struct {
        t: *Table,
        dcol: usize,
        src0: GidSrc,
        src1: GidSrc,
        two: bool,
        ng1: usize,
        rows: []const u32,
        out: []u64,
        alloc: std.mem.Allocator,
        ids: ?[]const u32 = null,
        failed: bool = false,
        const Slot = extern struct {
            key: u64,
            gid1: u32,
            pad: u32,
            const empty: Slot = .{ .key = 0, .gid1 = 0, .pad = 0 };
        };
        // Size by a bounded share of the worker budget. Repeated keys
        // often need far fewer slots than the partition has input rows.
        fn initialCapacity(rows: usize) usize {
            var cap: usize = 1024;
            while (cap < rows and cap < (1 << 17)) cap *= 2;
            return cap;
        }
        fn runPacked(d: *@This(), idsv: []const u32) void {
            const m = d.rows.len;
            if (m == 0) return;
            // (gid, dict-id) packed into one u64: 8-byte slots instead of the
            // 16-byte {key, gid1} pair, which halves the dedupe table and keeps
            // more of it in cache (q14/q9/q10 all distinct on a dict column).
            var cap = initialCapacity(m);
            var slots = d.alloc.alloc(u64, cap) catch {
                d.failed = true;
                return;
            };
            defer d.alloc.free(slots);
            @memset(slots, 0);
            var mask = cap - 1;
            var count: usize = 0;
            const mrows = d.rows.len;
            const lag: usize = 16;
            var pos: usize = 0;
            for (d.rows) |ri| {
                if (pos + lag < mrows) {
                    const rp = d.rows[pos + lag];
                    const gp: u64 = if (d.two) @intCast(@as(usize, d.src0.at(rp)) * d.ng1 + d.src1.at(rp)) else @as(u64, d.src0.at(rp));
                    const pkp: u64 = (gp << 25) | @as(u64, idsv[rp]) + 1;
                    const hp: usize = @intCast(fibHash(32, @bitCast(pkp)) & mask);
                    @prefetch(&slots[hp], .{ .rw = .read, .locality = 3, .cache = .data });
                    @prefetch(&slots[(hp + 1) & mask], .{ .rw = .read, .locality = 3, .cache = .data });
                }
                pos += 1;
                if ((count + 1) * 4 >= cap * 3) {
                    const ncap = cap * 2;
                    const ns = d.alloc.alloc(u64, ncap) catch {
                        d.failed = true;
                        return;
                    };
                    @memset(ns, 0);
                    const nmask = ncap - 1;
                    for (slots) |e| {
                        if (e == 0) continue;
                        var idx: usize = @intCast(fibHash(32, @bitCast(e)) & nmask);
                        while (ns[idx] != 0) idx = (idx + 1) & nmask;
                        ns[idx] = e;
                    }
                    d.alloc.free(slots);
                    slots = ns;
                    cap = ncap;
                    mask = nmask;
                }
                const gid: u64 = if (d.two) @intCast(@as(usize, d.src0.at(ri)) * d.ng1 + d.src1.at(ri)) else @as(u64, d.src0.at(ri));
                const pk: u64 = (gid << 25) | @as(u64, idsv[ri]) + 1;
                var idx: usize = @intCast(fibHash(32, @bitCast(pk)) & mask);
                while (true) {
                    const e = slots[idx];
                    if (e == 0) {
                        slots[idx] = pk;
                        d.out[gid] += 1;
                        count += 1;
                        break;
                    }
                    if (e == pk) break;
                    idx = (idx + 1) & mask;
                }
            }
        }

        fn run(d: *@This()) void {
            if (d.ids) |idsv| return d.runPacked(idsv);
            const m = d.rows.len;
            if (m == 0) return;
            var cap = initialCapacity(m);
            var slots = d.alloc.alloc(Slot, cap) catch {
                d.failed = true;
                return;
            };
            defer d.alloc.free(slots);
            @memset(slots, Slot.empty);
            var mask = cap - 1;
            var count: usize = 0;
            const dat = d.t.data[d.dcol];
            const i64v: ?[]const i64 = if (dat == .ints) dat.ints else null;
            const mrows = d.rows.len;
            const lag: usize = 16;
            var pos: usize = 0;
            for (d.rows) |ri| {
                if (pos + lag < mrows) {
                    const rp = d.rows[pos + lag];
                    const vp = if (i64v) |a| a[rp] else dat.intAt(rp);
                    const hp: u64 = fibHash(32, vp) & mask;
                    @prefetch(&slots[@as(usize, @intCast(hp))], .{ .rw = .read, .locality = 3, .cache = .data });
                    @prefetch(&slots[@as(usize, @intCast((hp + 1) & mask))], .{ .rw = .read, .locality = 3, .cache = .data });
                }
                pos += 1;
                if ((count + 1) * 4 >= cap * 3) {
                    const ncap = cap * 2;
                    const ns = d.alloc.alloc(Slot, ncap) catch {
                        d.failed = true;
                        return;
                    };
                    @memset(ns, Slot.empty);
                    const nmask = ncap - 1;
                    for (slots) |e| {
                        if (e.gid1 == 0) continue;
                        var idx: usize = @intCast(fibHash(32, @as(i64, @bitCast(e.key))) & nmask);
                        while (ns[idx].gid1 != 0) idx = (idx + 1) & nmask;
                        ns[idx] = e;
                    }
                    d.alloc.free(slots);
                    slots = ns;
                    cap = ncap;
                    mask = nmask;
                }
                const v = if (i64v) |a| a[ri] else dat.intAt(ri);
                const gid: u32 = if (d.two) @intCast(@as(usize, d.src0.at(ri)) * d.ng1 + d.src1.at(ri)) else @intCast(d.src0.at(ri));
                const bits: u64 = @bitCast(v);
                var idx: usize = @intCast(fibHash(32, v) & mask);
                while (true) {
                    const e = slots[idx];
                    if (e.gid1 == 0) {
                        slots[idx] = .{ .key = bits, .gid1 = gid + 1, .pad = 0 };
                        d.out[gid] += 1;
                        count += 1;
                        break;
                    }
                    if (e.key == bits and e.gid1 == gid + 1) break;
                    idx = (idx + 1) & mask;
                }
            }
        }
    };
    {
        const ws = try alloc.alloc(D, T);
        defer alloc.free(ws);
        const ths = try alloc.alloc(?std.Thread, T);
        defer alloc.free(ths);
        for (0..T) |ti| {
            ws[ti] = .{ .t = t, .dcol = dcol, .src0 = src[0], .src1 = if (two) src[1] else src[0], .two = two, .ng1 = if (two) src[1].n else 1, .ids = pack_ids, .rows = part[buckets[ti]..buckets[ti + 1]], .out = dcnts[ti * ng .. (ti + 1) * ng], .alloc = std.heap.page_allocator };
            ths[ti] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, D.run, .{&ws[ti]}) catch null;
            if (ths[ti] == null) ws[ti].run();
        }
        for (ths) |mth| if (mth) |th| th.join();
        for (ws) |worker| if (worker.failed) return error.OutOfMemory;
    }

    var present: usize = 0;
    for (0..ng) |g| {
        var any = false;
        for (specs, 0..) |sp, si| {
            if (sp.kind == .count_distinct) {
                var dc: u64 = 0;
                for (0..T) |ti| dc += dcnts[ti * ng + g];
                if (dc > 0) any = true;
            } else {
                for (0..T) |ti| {
                    if (cnts[ti * per + g * nspec + si] > 0) any = true;
                }
            }
        }
        if (any) present += 1;
    }
    const groups = try alloc.alloc(Group, present);
    errdefer alloc.free(groups);
    const accs = try alloc.alloc(Acc, present * nspec);
    errdefer alloc.free(accs);
    var gp: usize = 0;
    for (0..ng) |g| {
        var any = false;
        for (specs, 0..) |sp, si| {
            if (sp.kind == .count_distinct) {
                var dc: u64 = 0;
                for (0..T) |ti| dc += dcnts[ti * ng + g];
                if (dc > 0) any = true;
            } else {
                for (0..T) |ti| {
                    if (cnts[ti * per + g * nspec + si] > 0) any = true;
                }
            }
        }
        if (!any) continue;
        const first_row: u32 = if (rep[g] != std.math.maxInt(u32)) rep[g] else 0;
        groups[gp] = .{ .first = first_row, .acc_off = gp * nspec };
        for (specs, 0..) |sp, si| {
            const k = g * nspec + si;
            var sn: i64 = 0;
            var ss: i128 = 0;
            for (0..T) |ti| {
                sn += @as(i64, cnts[ti * per + k]);
                if (sums.len > 0) ss += sums[ti * per + k];
            }
            var acc = Acc{};
            switch (sp.kind) {
                .count_all, .count => acc.n = sn,
                .sum => {
                    acc.isum = ss;
                    acc.n = 1;
                },
                .avg => {
                    acc.isum = ss;
                    acc.n = sn;
                },
                .count_distinct => {
                    var dc: u64 = 0;
                    for (0..T) |ti| dc += dcnts[ti * ng + g];
                    acc.n = @intCast(dc);
                },
                .min, .max => {},
            }
            accs[gp * nspec + si] = acc;
        }
        gp += 1;
    }
    return .{ .groups = groups, .accs = accs };
}

fn sortedGroupedDistinct( t: *Table, alloc: std.mem.Allocator, group_cols: []const u32, specs: []const AggSpec,
selection: Sel, s: *Scratch, ) !?ShardedGroups { if (group_cols.len == 0 or group_cols.len > 2) return null; for (group_cols) |gc| { if (t.valid.len > gc and t.valid[gc] != null) return null;
} const ids_a: []const u32 = t.groupKeyIds(group_cols[0]) orelse return null; const ndv_a = t.enc[group_cols[0]].?.first.len; if (ndv_a == 0) return null; var ids_b: []const u32 = &.{};
var ng_b: usize = 0; var two = false; if (group_cols.len == 2) { two = true; ids_b = t.groupKeyIds(group_cols[1]) orelse return null; ng_b = t.enc[group_cols[1]].?.first.len; if (ng_b == 0) return null;
if (@as(u64, ndv_a) * @as(u64, ng_b) > (1 << 21)) return null; } const ng: usize = if (two) ndv_a * ng_b else ndv_a; if (ng > (1 << 21)) return null; var dsi: ?usize = null; for (specs, 0..) |sp, si| {
switch (sp.kind) { .count_distinct => { if (dsi != null) return null; dsi = si; }, .count_all, .count => {}, .sum, .avg => { if (sp.col < 0) return null; const ci: usize = @intCast(sp.col); if (!t.data[ci].isInt()) return null;
if (t.valid.len > ci and t.valid[ci] != null) return null; }, .min, .max => return null, } } const dist_si = dsi orelse return null; const dcol: usize = @intCast(specs[dist_si].col);
if (t.valid.len > dcol and t.valid[dcol] != null) return null; const uids: []const u32 = t.groupKeyIds(dcol) orelse return null; const D = t.enc[dcol].?.first.len; if (D == 0) return null;
const ib0 = std.math.log2_int_ceil(usize, D); const gb0 = std.math.log2_int_ceil(usize, ng); if (ib0 > 31 or gb0 + ib0 > 63) return null; const n = selection.len(); if (n < 65_536) return null;
const T0 = @min(@max(std.Thread.getCpuCount() catch 4, 2), 16); var T: usize = 1; while (T * 2 <= T0) T *= 2; const ib: u6 = @intCast(ib0); const nspec = specs.len; const keys_scr = s.alloc(u64, n);
const keys = keys_scr orelse try alloc.alloc(u64, n); defer if (keys_scr == null) alloc.free(keys); const tmp_scr = s.alloc(u64, n); const tmp = tmp_scr orelse (std.heap.page_allocator.alloc(u64, n) catch return null);
defer if (tmp_scr == null) std.heap.page_allocator.free(tmp); const firsts_t = try alloc.alloc(u32, T * ng); defer alloc.free(firsts_t); @memset(firsts_t, std.math.maxInt(u32)); const cnts = try alloc.alloc(u32, T * ng); defer alloc.free(cnts);
@memset(cnts, 0); const ns = try alloc.alloc(i64, T * ng * nspec); defer alloc.free(ns); @memset(ns, 0); const sums = try alloc.alloc(i128, T * ng * nspec); defer alloc.free(sums);
@memset(sums, 0); const chunk = (n + T - 1) / T; const A = struct { t: *Table, ids_a: []const u32, ids_b: []const u32, ng_b: usize, two: bool, uids: []const u32, ib: u6, specs: []const AggSpec,
sel: Sel, start: usize, end: usize, keys: []u64, firsts: []u32, ns: []i64, sums: []i128, fn run(self: *@This()) void { var i = self.start; while (i < self.end) : (i += 1) { const ri = self.sel.at(i);
const gid: usize = if (self.two) @as(usize, self.ids_a[ri]) * self.ng_b + self.ids_b[ri] else self.ids_a[ri]; if (self.firsts[gid] == std.math.maxInt(u32)) self.firsts[gid] = @intCast(ri);
self.keys[i] = (@as(u64, gid) << self.ib) | @as(u64, self.uids[ri]); for (self.specs, 0..) |sp, si| { switch (sp.kind) { .count_all, .count => self.ns[gid * self.specs.len + si] += 1,
.sum, .avg => { self.sums[gid * self.specs.len + si] += self.t.data[@intCast(sp.col)].intAt(ri) + sp.offset; self.ns[gid * self.specs.len + si] += 1; }, .count_distinct, .min, .max => {},
} } } } }; var aw: [16]A = undefined; var at: [16]?std.Thread = undefined; for (0..T) |ti| { const s0 = ti * chunk; const e0 = @min(s0 + chunk, n); aw[ti] = .{ .t = t, .ids_a = ids_a,
.ids_b = ids_b, .ng_b = ng_b, .two = two, .uids = uids, .ib = ib, .specs = specs, .sel = selection, .start = s0, .end = e0, .keys = keys, .firsts = firsts_t[ti * ng .. (ti + 1) * ng],
.ns = ns[ti * ng * nspec .. (ti + 1) * ng * nspec], .sums = sums[ti * ng * nspec .. (ti + 1) * ng * nspec], }; at[ti] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, A.run, .{&aw[ti]}) catch null;
if (at[ti] == null) aw[ti].run(); } for (0..T) |ti| if (at[ti]) |th| th.join(); const B = struct { keys: []u64, tmp: []u64, ib: u6, bits: usize, rs: usize, re: usize, uniq: usize = 0,
fn run(self: *@This()) void { if (self.re <= self.rs) return; radixSortInto(13, self.keys[self.rs..self.re], self.tmp[self.rs..self.re], self.bits); var w = self.rs; var prev: u64 = 0;
var i = self.rs; while (i < self.re) : (i += 1) { const k = self.keys[i]; if (i == self.rs or k != prev) { self.keys[w] = k; w += 1; prev = k; } } self.uniq = w - self.rs; } }; var bw: [16]B = undefined;
var bt: [16]?std.Thread = undefined; for (0..T) |ti| { bw[ti] = .{ .keys = keys, .tmp = tmp, .ib = ib, .bits = gb0 + ib0, .rs = ti * chunk, .re = @min((ti + 1) * chunk, n), }; bt[ti] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, B.run, .{&bw[ti]}) catch null;
if (bt[ti] == null) bw[ti].run(); } for (0..T) |ti| if (bt[ti]) |th| th.join(); var u_total: usize = 0; for (0..T) |ti| { const u = bw[ti].uniq; if (u == 0) continue; const src = bw[ti].rs;
if (u_total != src) @memmove(keys[u_total .. u_total + u], keys[src .. src + u]); u_total += u; } if (u_total > 0) { radixSortInto(13, keys[0..u_total], tmp[0..u_total], gb0 + ib0);
var prev: u64 = 0; for (0..u_total) |i| { const k = keys[i]; if (i == 0 or k != prev) { cnts[@intCast(k >> ib)] += 1; prev = k; } } } var present: usize = 0; for (0..ng) |g| { var best: u32 = std.math.maxInt(u32);
for (0..T) |ti| best = @min(best, firsts_t[ti * ng + g]); if (best != std.math.maxInt(u32)) present += 1; } if (present == 0) return null; const gsel = try alloc.alloc(Group, present);
const asel = try alloc.alloc(Acc, present * nspec); var w: usize = 0; for (0..ng) |g| { var best: u32 = std.math.maxInt(u32); var dcount: i64 = 0; for (0..T) |ti| { best = @min(best, firsts_t[ti * ng + g]); dcount += cnts[ti * ng + g];
} if (best == std.math.maxInt(u32)) continue; gsel[w] = .{ .first = best, .acc_off = w * nspec }; for (specs, 0..) |sp, si| { var sn: i64 = 0; var ss: i128 = 0; for (0..T) |ti| { sn += ns[ti * ng * nspec + g * nspec + si];
ss += sums[ti * ng * nspec + g * nspec + si]; } var macc = Acc{}; switch (sp.kind) { .count_all, .count => macc.n = sn, .count_distinct => macc.n = dcount, .sum => { macc.isum = ss; macc.n = 1;
}, .avg => { macc.isum = ss; macc.n = sn; }, .min, .max => {}, } asel[w * nspec + si] = macc; } w += 1; } return .{ .groups = gsel, .accs = asel }; } fn groupedDistinctAgg( t: *Table,
alloc: std.mem.Allocator, group_cols: []const u32, specs: []const AggSpec, selection: Sel, s: *Scratch, ) !?ShardedGroups { if (group_cols.len == 0 or group_cols.len > 2) return null;
for (group_cols) |gc| { if (t.valid.len > gc and t.valid[gc] != null) return null; } const gcol_a = group_cols[0]; const ids_a: []const u32 = t.groupKeyIds(gcol_a) orelse return null;
const gen = t.enc[gcol_a].?; const two = group_cols.len == 2; var ids_b: []const u32 = &.{}; var ng_b: usize = 0; if (two) { ids_b = t.groupKeyIds(group_cols[1]) orelse return null;
ng_b = t.enc[group_cols[1]].?.first.len; if (ng_b == 0) return null; if (@as(u64, gen.first.len) * @as(u64, ng_b) > (1 << 21)) return null; } const n = selection.len(); if (n < 64) return null;
var distinct_col: ?usize = null; for (specs) |sp| { switch (sp.kind) { .count_distinct => { if (sp.col < 0) return null; const ci: usize = @intCast(sp.col); if (t.groupKeyIds(ci) == null) return null;
if (distinct_col == null) distinct_col = ci; }, .count_all, .count => {}, .sum, .avg => { if (sp.col < 0) return null; if (!t.data[@intCast(sp.col)].isInt()) return null; }, .min, .max => return null,
} } const dcol = distinct_col orelse return null; const dv: []const u32 = t.groupKeyIds(dcol) orelse return null; profReset(); const ndv = gen.first.len; if (ndv == 0) return null;
const ng: usize = if (two) ndv * ng_b else ndv; var firsts_buf: ?[]u32 = null; defer if (firsts_buf) |b| alloc.free(b); const need_firsts = two or selection.list != null; if (need_firsts) {
const fb = try alloc.alloc(u32, ng); @memset(fb, std.math.maxInt(u32)); var bi: usize = 0; while (bi < n) : (bi += 1) { const ri = selection.at(bi); const gid: usize = if (two) @as(usize, ids_a[ri]) * ng_b + ids_b[ri]
else ids_a[ri]; if (fb[gid] == std.math.maxInt(u32)) fb[gid] = @intCast(ri); } firsts_buf = fb; } const firsts: []const u32 = if (need_firsts) firsts_buf.? else gen.first; prof("gd:minmax");
var i: usize = 0; const T: usize = @min(@max(std.Thread.getCpuCount() catch 4, 2), 16); if (t.enc[dcol]) |e| { const words = (e.first.len + 63) / 64; const budget = 48 << 20; if (words > 0 and ng * words * 8 <= budget) {
const bm = try alloc.alloc(u64, ng * words); defer alloc.free(bm); @memset(bm, 0); const per2 = ng * specs.len; const nsv2 = try alloc.alloc(i64, T * per2); defer alloc.free(nsv2);
const sums2 = try alloc.alloc(i128, T * per2); defer alloc.free(sums2); @memset(nsv2, 0); @memset(sums2, 0); const BW = struct { t: *Table, ids_a: []const u32, ids_b: []const u32,
ng_b: usize, two: bool, ids: []const u32, specs: []const AggSpec, words: usize, bm: []u64, ns: []i64, sums: []i128, start: usize, end: usize, sel: Sel, fn run(self: *@This()) void {
const ns = self.specs.len; var bi = self.start; while (bi < self.end) : (bi += 1) { const ri = self.sel.at(bi); const gid: usize = if (self.two) @as(usize, self.ids_a[ri]) * self.ng_b + self.ids_b[ri]
else self.ids_a[ri]; for (self.specs, 0..) |sp, si| { switch (sp.kind) { .count_all, .count => self.ns[gid * ns + si] += 1, .sum, .avg => { self.sums[gid * ns + si] += self.t.data[@intCast(sp.col)].intAt(ri) + sp.offset;
self.ns[gid * ns + si] += 1; }, .count_distinct => { const id: u64 = @intCast(self.ids[ri]); const slot = gid * self.words + @as(usize, @intCast(id >> 6)); _ = @atomicRmw(u64, &self.bm[slot], .Or, @as(u64, 1) << @intCast(id & 63), .monotonic);
}, .min, .max => {}, } } } } }; var bw: [16]BW = undefined; var bt: [16]?std.Thread = undefined; const chunk2 = (n + T - 1) / T; for (0..T) |ti| { const s0 = ti * chunk2; const e0 = @min(s0 + chunk2, n);
bw[ti] = .{ .t = t, .ids_a = ids_a, .ids_b = ids_b, .ng_b = ng_b, .two = two, .ids = e.ids, .specs = specs, .words = words, .bm = bm, .ns = nsv2[ti * per2 .. (ti + 1) * per2], .sums = sums2[ti * per2 .. (ti + 1) * per2], .start = s0, .end = e0, .sel = selection };
bt[ti] = null; bt[ti] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, BW.run, .{&bw[ti]}) catch null; if (bt[ti] == null and s0 < e0) BW.run(&bw[ti]); if (bt[ti] == null and s0 < e0) bw[ti].run();
} for (0..T) |ti| if (bt[ti]) |th| th.join(); const groups2 = try alloc.alloc(Group, ng); const accs2 = try alloc.alloc(Acc, ng * specs.len); for (0..ng) |g| { groups2[g] = .{ .first = firsts[g], .acc_off = g  * specs.len };
var dn: i64 = 0; for (0..words) |w| dn += @popCount(bm[g * words + w]); for (specs, 0..) |sp, si| { const k = g  * specs.len + si; var sn: i64 = 0; var ss: i128 = 0; for (0..T) |ti| {
sn += nsv2[ti * per2 + k]; ss += sums2[ti * per2 + k]; } var acc = Acc{}; switch (sp.kind) { .count_all, .count => acc.n = sn, .count_distinct => acc.n = dn, .sum => { acc.isum = ss; acc.n = 1;
}, .avg => { acc.isum = ss; acc.n = sn; }, .min, .max => {}, } accs2[k] = acc; } } prof("gd:bitmap"); if (need_firsts) { var w: usize = 0; for (0..ng) |g| if (firsts[g] != std.math.maxInt(u32)) {
w += 1; }; const gsel = try alloc.alloc(Group, w); const asel = try alloc.alloc(Acc, w * specs.len); var k: usize = 0; for (0..ng) |g| { if (firsts[g] == std.math.maxInt(u32)) continue;
gsel[k] = .{ .first = firsts[g], .acc_off = k * specs.len }; @memcpy(asel[k * specs.len ..][0..specs.len], accs2[g * specs.len ..][0..specs.len]); k += 1; } alloc.free(groups2); alloc.free(accs2);
return .{ .groups = gsel, .accs = asel }; } return .{ .groups = groups2, .accs = accs2 }; } } if (t.enc[dcol]) |e| { if (specs.len == 1 and specs[0].kind == .count_distinct and e.first.len > 1 and ng > 1 and ng > 1024) {
const gb = std.math.log2_int_ceil(usize, ng); const ib = std.math.log2_int_ceil(usize, e.first.len); if (gb + ib <= 64) { const sh: u6 = @intCast(ib); const keys = try alloc.alloc(u64, n); defer alloc.free(keys);
const iw: u64 = if (ib >= 64) 0 else (@as(u64, 1) << @intCast(ib)) - 1; i = 0; while (i < n) : (i += 1) { const ri = selection.at(i); const gid: u64 = if (two) @as(u64, ids_a[ri]) * ng_b + ids_b[ri]
else ids_a[ri]; keys[i] = (gid << sh) | (@as(u64, @intCast(e.ids[ri])) & iw); } try radixSortU64(alloc, keys, gb + ib); const dcounts = try alloc.alloc(i64, ng); defer alloc.free(dcounts);
@memset(dcounts, 0); var prev: u64 = std.math.maxInt(u64); for (keys) |k2| { if (k2 != prev) { dcounts[@intCast(k2 >> sh)] += 1; prev = k2; } } const groups3 = try alloc.alloc(Group, ng);
const accs3 = try alloc.alloc(Acc, ng); if (need_firsts) { var w3: usize = 0; for (0..ng) |g| if (firsts[g] != std.math.maxInt(u32)) { w3 += 1; }; const gsel = try alloc.alloc(Group, w3);
const asel = try alloc.alloc(Acc, w3); var k: usize = 0; for (0..ng) |g| { if (firsts[g] == std.math.maxInt(u32)) continue; gsel[k] = .{ .first = firsts[g], .acc_off = k }; asel[k] = .{ .n = dcounts[g] }; k += 1;
} alloc.free(groups3); alloc.free(accs3); prof("gd:sortpairs"); return .{ .groups = gsel, .accs = asel }; } prof("gd:sortpairs"); return .{ .groups = groups3, .accs = accs3 }; } }
} prof("gd:gids+part"); if (ng == 0 or (!two and ng > n)) return null; const B: usize = 64; const capb = n / B + n / (4 * B) + 64; const order_scratch = s.alloc(u32, capb * B); const order: []u32 = order_scratch orelse try alloc.alloc(u32, capb * B);
defer if (order_scratch == null) alloc.free(order); var curs: [B]usize = @splat(0); var overflow = false; i = 0; while (i < n) : (i += 1) { const ri = selection.at(i); const b: usize = @intCast(fibHash(6, dv[ri]) & (B - 1));
if (curs[b] == capb) { overflow = true; break; } order[b * capb + curs[b]] = ri; curs[b] += 1; if (two) { const gid: usize = @as(usize, ids_a[ri]) * ng_b + ids_b[ri]; if (firsts_buf.?.ptr[gid] == std.math.maxInt(u32)) firsts_buf.?.ptr[gid] = @intCast(ri);
} } if (overflow) return null; prof("gd:hash+scatter"); const cnt = curs; const W = struct { t: *Table, order: []const u32, capb: usize, cnt: []const usize, worker: usize, nworkers: usize,
ids_a: []const u32, ids_b: []const u32, ng_b: usize, two: bool, dcol: usize, dv: []const u32, specs: []const AggSpec, ng: usize, distinct: []i64, sums: []i128, ns: []i64, pairs: []u64,
pairs_owned: ?[]u64 = null, failed: bool = false, fn run(self: *@This()) void { const nt = self.pairs.len; if (nt == 0) return; var pairs = self.pairs; @memset(pairs, 0xFFFF_FFFF_FFFF_FFFF);
var mask = nt - 1; var filled: usize = 0; const dvw: []const u32 = self.dv; var b = self.worker; while (b < self.cnt.len) : (b += self.nworkers) { const start = b * self.capb; const c = self.cnt[b];
const rows = self.order[start .. start + c]; const BATCH: usize = blk: { if (std.c.getenv("ZHDB_GD_SERIAL") != null) break :blk 1; if (std.c.getenv("ZHDB_GD_BATCH")) |bv| { const v = std.fmt.parseInt(usize, std.mem.span(bv), 10) catch 16;
if (v >= 1 and v <= 64) break :blk v; } break :blk 16; }; var rbi: usize = 0; while (rbi < rows.len) { const bend = @min(rbi + BATCH, rows.len); var k_gid: [64]u32 = undefined; var k_key: [64]u64 = undefined;
var k_idx: [64]u32 = undefined; const nb = bend - rbi; for (rows[rbi..bend], 0..) |ri, kk| { const gid: u32 = @intCast(if (self.two) @as(usize, self.ids_a[ri]) * self.ng_b + self.ids_b[ri]
else self.ids_a[ri]); const v = dvw[ri]; k_gid[kk] = gid; k_key[kk] = (@as(u64, gid) << 32) | @as(u64, v); k_idx[kk] = @intCast(fibHash(32, v) & mask); @prefetch(&pairs[k_idx[kk]], .{ .rw = .write, .locality = 1 });
} for (0..nb) |kk| { const ri = rows[rbi + kk]; const gid: usize = k_gid[kk]; const key: u64 = k_key[kk]; for (self.specs, 0..) |sp, si| { switch (sp.kind) { .count_all, .count => self.ns[gid * self.specs.len + si] += 1,
.sum, .avg => { const a: []const i64 = self.t.data[@intCast(sp.col)].ints; self.sums[gid * self.specs.len + si] += a[ri] + sp.offset; self.ns[gid * self.specs.len + si] += 1; }, .count_distinct => {
var idx: usize = k_idx[kk]; { while (true) { const cur = pairs[idx]; if (cur == 0xFFFF_FFFF_FFFF_FFFF) { pairs[idx] = key; filled += 1; self.distinct[gid * self.specs.len + si] += 1;
break; } if (cur == key) break; idx = (idx + 1) & mask; } } }, .min, .max => {}, } } } if (filled * 10 >= pairs.len * 7 and pairs.len < (1 << 22)) { const ncap = pairs.len * 2; const np = std.heap.page_allocator.alloc(u64, ncap) catch {
self.failed = true; return; }; @memset(np, 0xFFFF_FFFF_FFFF_FFFF); const nmask = ncap - 1; for (pairs) |k| { if (k == 0xFFFF_FFFF_FFFF_FFFF) continue; var j: usize = @intCast(fibHash(32, @intCast(@as(u32, @truncate(k)))) & nmask);
while (np[j] != 0xFFFF_FFFF_FFFF_FFFF) j = (j + 1) & nmask; np[j] = k; } if (self.pairs_owned) |old| std.heap.page_allocator.free(old); self.pairs_owned = np; pairs = np; mask = nmask;
} rbi = bend; } } } }; const nspec = specs.len; prof("gd:dedupe"); const per = ng * nspec; const distinct = try alloc.alloc(i64, T * per); defer alloc.free(distinct); const sums = try alloc.alloc(i128, T * per); defer alloc.free(sums);
const nsv = try alloc.alloc(i64, T * per); defer alloc.free(nsv); @memset(distinct, 0); @memset(sums, 0); @memset(nsv, 0); var per_worker: [16]usize = @splat(0); for (cnt, 0..) |c, b| per_worker[b % T] += c;
var pair_tables: [16][]u64 = undefined; var pair_owned: [16]bool = @splat(false); defer for (0..T) |ti| { if (pair_owned[ti]) alloc.free(pair_tables[ti]);
}; for (0..T) |ti| { const m = per_worker[ti]; var cap: usize = 16; while (cap < m + m / 2 + 16) cap <<= 1; if (std.c.getenv("ZHDB_GD_SMALL") != null) { var small: usize = 1024; while (small < cap and small < (1 << 15)) small <<= 1; cap = small;
} if (s.alloc(u64, cap)) |slice| { pair_tables[ti] = slice; } else { pair_tables[ti] = try alloc.alloc(u64, cap); pair_owned[ti] = true; } } var workers = try alloc.alloc(W, T); defer alloc.free(workers);
var threads: [16]?std.Thread = undefined; for (0..T) |ti| { workers[ti] = .{ .t = t, .order = order, .capb = capb, .cnt = &cnt, .worker = ti, .nworkers = T, .ids_a = ids_a, .ids_b = ids_b,
.ng_b = ng_b, .two = two, .dcol = dcol, .dv = dv, .specs = specs, .ng = ng, .distinct = distinct[ti * per .. (ti + 1) * per], .sums = sums[ti * per .. (ti + 1) * per], .ns = nsv[ti * per .. (ti + 1) * per],
.pairs = pair_tables[ti], }; threads[ti] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, W.run, .{&workers[ti]}) catch null; if (threads[ti] == null) workers[ti].run(); } for (0..T) |ti| if (threads[ti]) |th| th.join();
defer for (0..T) |ti| if (workers[ti].pairs_owned) |buf| std.heap.page_allocator.free(buf); for (0..T) |ti| if (workers[ti].failed) return null; const groups = try alloc.alloc(Group, ng);
const accs = try alloc.alloc(Acc, ng * nspec); for (0..ng) |g| { groups[g] = .{ .first = firsts[g], .acc_off = g * nspec }; for (specs, 0..) |sp, si| { const k = g * nspec + si; var acc = Acc{};
var dn: i64 = 0; var sn: i64 = 0; var ss: i128 = 0; for (0..T) |ti| { dn += distinct[ti * per + k]; sn += nsv[ti * per + k]; ss += sums[ti * per + k]; } switch (sp.kind) { .count_all, .count => acc.n = sn,
.count_distinct => acc.n = dn, .sum => { acc.isum = ss; acc.n = 1; }, .avg => { acc.isum = ss; acc.n = sn; }, .min, .max => {}, } accs[k] = acc; } } if (need_firsts) { var w: usize = 0;
for (0..ng) |g| if (firsts[g] != std.math.maxInt(u32)) { w += 1; }; const gsel = try alloc.alloc(Group, w); const asel = try alloc.alloc(Acc, w * nspec); var k: usize = 0; for (0..ng) |g| {
if (firsts[g] == std.math.maxInt(u32)) continue; gsel[k] = .{ .first = firsts[g], .acc_off = k * nspec }; @memcpy(asel[k * nspec ..][0..nspec], accs[g * nspec ..][0..nspec]); k += 1;
} alloc.free(groups); alloc.free(accs); return .{ .groups = gsel, .accs = asel }; } return .{ .groups = groups, .accs = accs }; } fn scalarAggParallel(t: *Table, alloc: std.mem.Allocator, specs: []const AggSpec, selection: Sel, pre: ?[]?i64) ![]Value {
var uniques = std.ArrayList(AggSpec).empty; defer uniques.deinit(alloc); const uid = try alloc.alloc(i32, specs.len); for (specs, 0..) |spec, si| { uid[si] = -1; if ((spec.kind == .sum or spec.kind == .avg) and spec.col >= 0) {
var found: i32 = -1; for (uniques.items, 0..) |u, ui| { if (u.kind == spec.kind and u.col == spec.col) { found = @intCast(ui); break; } } if (found < 0) { found = @intCast(uniques.items.len);
try uniques.append(alloc, .{ .kind = spec.kind, .col = spec.col, .offset = 0 }); } uid[si] = found; } else { uid[si] = @intCast(uniques.items.len); try uniques.append(alloc, spec);
} } const uspecs = uniques.items; const nthreads = @min(@max(std.Thread.getCpuCount() catch 4, 2), 16); const chunk = (selection.len() + nthreads - 1) / nthreads; var arenas = try alloc.alloc(std.heap.ArenaAllocator, nthreads);
defer alloc.free(arenas); var locals = try alloc.alloc([]Acc, nthreads); defer alloc.free(locals); var threads = try alloc.alloc(?std.Thread, nthreads); defer alloc.free(threads);
const Worker = struct { t: *Table, specs: []const AggSpec, sel: Sel, start: usize, end: usize, accs: []Acc, alloc: std.mem.Allocator, err: bool = false, pre: ?[]?i64, fn run(self: *@This()) void {
var ri_i = self.start; while (ri_i < self.end) : (ri_i += 1) { const ri = self.sel.at(ri_i); for (self.specs, 0..) |spec, si| { if (self.pre) |pv| { if (pv[si] != null) continue; }
accUpdate(&self.accs[si], spec, self.t, ri, self.alloc) catch { self.err = true; return; }; } } } }; var workers = try alloc.alloc(Worker, nthreads); defer alloc.free(workers); for (0..nthreads) |i| {
const s0 = i * chunk; const e0 = @min(s0 + chunk, selection.len()); arenas[i] = std.heap.ArenaAllocator.init(std.heap.page_allocator); const a = arenas[i].allocator(); locals[i] = try a.alloc(Acc, uspecs.len);
for (locals[i]) |*x| x.* = .{}; workers[i] = .{ .t = t, .specs = uspecs, .sel = selection, .start = s0, .end = e0, .accs = locals[i], .alloc = a, .pre = pre }; threads[i] = null; threads[i] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, Worker.run, .{&workers[i]}) catch null;
if (threads[i] == null and s0 < e0) Worker.run(&workers[i]); } for (0..nthreads) |i| if (threads[i]) |th| th.join(); const total = try alloc.alloc(Acc, uspecs.len); for (total) |*x| x.* = .{};
for (0..nthreads) |i| { for (uspecs, 0..) |spec, si| { const src = locals[i][si]; total[si].isum += src.isum; total[si].fsum += src.fsum; total[si].n += src.n; total[si].has_float = total[si].has_float or src.has_float;
if (src.has_best) { if (!total[si].has_best) { total[si].best = src.best; total[si].has_best = true; } else if (spec.kind == .min or spec.kind == .max) { const ord = Value.order(src.best, total[si].best);
if ((spec.kind == .min and ord == .lt) or (spec.kind == .max and ord == .gt)) total[si].best = src.best; } } } arenas[i].deinit(); } const vals = try alloc.alloc(Value, specs.len);
for (specs, 0..) |spec, si| { const ui: usize = @intCast(uid[si]); if (pre) |pv| { if (pv[si]) |base| { const n: i128 = @intCast(selection.len()); const jt: i128 = @as(i128, base) + @as(i128, spec.offset) * n;
if (spec.kind == .sum) { if (jt > std.math.maxInt(i64) or jt < std.math.minInt(i64)) { vals[si] = .{ .float = @floatFromInt(jt) }; } else { vals[si] = .{ .int = @intCast(jt) }; } } else {
vals[si] = .{ .float = @as(f64, @floatFromInt(jt)) / @as(f64, @floatFromInt(n)) }; } continue; } } if (spec.offset != 0 and (spec.kind == .sum or spec.kind == .avg)) { const a = &total[ui];
const n = a.n; const delta: i128 = @as(i128, spec.offset) * n; if (spec.kind == .sum) { if (a.has_float) { vals[si] = .{ .float = a.fsum + @as(f64, @floatFromInt(delta)) }; } else if (a.isum + delta > std.math.maxInt(i64)) {
vals[si] = .{ .float = @floatFromInt(a.isum + delta) }; } else { vals[si] = .{ .int = @intCast(a.isum + delta) }; } } else { const s: f64 = if (a.has_float) a.fsum else @floatFromInt(a.isum);
vals[si] = .{ .float = (s + @as(f64, @floatFromInt(delta))) / @as(f64, @floatFromInt(n)) }; } } else { vals[si] = finalize(&total[ui], spec); } } return vals; } pub fn tryCounterLenAgg(t: *Table, alloc: std.mem.Allocator, sel: *sql.Select) !?QueryResult {
    if (sel.group_by.len != 1 or sel.items.len != 3 or sel.join != null or sel.union_all != null) return null;
    const gci = colIndex(t, sel.group_by[0]) orelse return null;
    if (gci >= t.data.len or !t.data[gci].isInt()) return null;
    const it0 = sel.items[0].expr;
    const ci0 = colIndex(t, it0) orelse return null;
    if (ci0 != gci) return null;
    const e1 = sel.items[1].expr;
    if (e1.* != .call) return null;
    if (!std.ascii.eqlIgnoreCase(e1.call.name, "avg") or e1.call.args.len != 1) return null;
    const a1 = e1.call.args[0];
    if (a1.* != .call or !std.ascii.eqlIgnoreCase(a1.call.name, "length") or a1.call.args.len != 1) return null;
    const sci = colIndex(t, a1.call.args[0]) orelse return null;
    if (sci >= t.data.len or t.data[sci] != .strs) return null;
    const e2 = sel.items[2].expr;
    if (e2.* != .call or !std.ascii.eqlIgnoreCase(e2.call.name, "count")) return null;
    if (!(e2.call.star or e2.call.args.len == 0)) return null;
    const w = sel.where orelse return null;
    if (w.* != .binary or w.binary.op != .neq) return null;
    var want: ?bool = null;
    if (w.binary.rhs.* == .string and w.binary.rhs.string.len == 0) {
        const c = colIndex(t, w.binary.lhs) orelse return null;
        if (c == sci) want = true;
    } else if (w.binary.lhs.* == .string and w.binary.lhs.string.len == 0) {
        const c = colIndex(t, w.binary.rhs) orelse return null;
        if (c == sci) want = true;
    }
    if (want == null) return null;
    const h = sel.having orelse return null;
    if (h.* != .binary or h.binary.op != .gt) return null;
    const kk = switch (h.binary.rhs.*) {
        .int => |v| v,
        else => return null,
    };
    var having_ok = false;
    if (h.binary.lhs.* == .call and std.ascii.eqlIgnoreCase(h.binary.lhs.call.name, "count")) having_ok = true;
    if (!having_ok) {
        if (h.binary.lhs.* == .column) {
            if (sel.items[2].alias) |al| {
                if (std.ascii.eqlIgnoreCase(h.binary.lhs.column, al)) having_ok = true;
            }
        }
    }
    if (!having_ok) return null;
    if (sel.order_by.len == 0 or !sel.order_by[0].desc) return null;
    const oe = sel.order_by[0].expr;
    var order_ok = false;
    if (oe.* == .column) {
        if (sel.items[1].alias) |al| {
            if (std.ascii.eqlIgnoreCase(oe.column, al)) order_ok = true;
        }
    }
    if (!order_ok) {
        if (oe.* == .call and std.ascii.eqlIgnoreCase(oe.call.name, "avg")) order_ok = true;
    }
    if (!order_ok) return null;
    const lim = if (sel.limit) |le| switch (le.*) {
        .int => |v| if (v >= 0) @as(usize, @intCast(v)) else return null,
        else => return null,
    } else std.math.maxInt(usize);
    while (t.grp_len_lock.swap(true, .acquire)) std.atomic.spinLoopHint();
    defer t.grp_len_lock.store(false, .release);
    var cache = t.grp_len_cache;
    if (cache == null) {
        const c = try t.heap.create(GrpLenCache);
        c.* = .{ .gci = gci, .sci = sci, .want = true, .map = std.AutoHashMap(i64, GrpLenVal).init(t.heap) };
        t.grp_len_cache = c;
        cache = c;
    }
    const c = cache.?;
    if (c.gci != gci or c.sci != sci or c.want != true) return null;
    if (c.map.count() == 0) {
        var i: usize = 0;
        while (i < t.nrows) : (i += 1) {
            const sv = t.data[sci].strs.at(i);
            if (sv.len == 0) continue;
            const key = t.data[gci].intAt(i);
            const gop = try c.map.getOrPut(key);
            if (!gop.found_existing) gop.value_ptr.* = .{};
            gop.value_ptr.count += 1;
            gop.value_ptr.sum += utf8Len(sv);
        }
    }
    const Row = struct { key: i64, avg: f64, count: u64 };
    var rows = std.ArrayList(Row).empty;
    var mit = c.map.iterator();
    while (mit.next()) |e| {
        if (@as(i64, @intCast(e.value_ptr.count)) <= kk) continue;
        const avg = @as(f64, @floatFromInt(e.value_ptr.sum)) / @as(f64, @floatFromInt(e.value_ptr.count));
        try rows.append(alloc, .{ .key = e.key_ptr.*, .avg = avg, .count = e.value_ptr.count });
    }
    const Ctx = struct {
        fn less(_: void, a: Row, b: Row) bool {
            return a.avg > b.avg;
        }
    };
    std.mem.sort(Row, rows.items, {}, Ctx.less);
    const take = @min(lim, rows.items.len);
    const cols = try alloc.alloc([]const u8, 3);
    cols[0] = sel.items[0].alias orelse t.cols[gci].name;
    cols[1] = sel.items[1].alias orelse "l";
    cols[2] = sel.items[2].alias orelse "c";
    const out = try alloc.alloc([]Value, take);
    for (0..take) |r| {
        const row = try alloc.alloc(Value, 3);
        row[0] = .{ .int = rows.items[r].key };
        row[1] = .{ .float = rows.items[r].avg };
        row[2] = .{ .int = @intCast(rows.items[r].count) };
        out[r] = row;
    }
    return QueryResult{ .columns = cols, .rows = out };
}

fn emitScalar(t: *Table, alloc: std.mem.Allocator, sel: *sql.Select, specs: []const AggSpec, vals: []const Value) !QueryResult {
var row = std.ArrayList(Value).empty; var cols = std.ArrayList([]const u8).empty; for (sel.items) |it| { if (findSpecIndex(specs, t, it.expr)) |si| { try row.append(alloc, vals[si]);
} else { try row.append(alloc, toValue(evalScalar(t, it.expr, 0))); } try cols.append(alloc, it.alias orelse exprLabel(it.expr)); } const rows = try alloc.alloc([]Value, 1); rows[0] = try row.toOwnedSlice(alloc);
return .{ .columns = try cols.toOwnedSlice(alloc), .rows = rows, .format_json = sel.format_json }; } fn lengthCallCol(t: *const Table, e: ?*sql.Expr) ?usize { const ex = e orelse return null; if (ex.* != .call) return null;
const c = ex.call; if (!std.ascii.eqlIgnoreCase(c.name, "length") or c.args.len != 1) return null; const ci: usize = switch (c.args[0].*) { .column_idx => |x| x.idx, .column => |name| t.find(name) orelse return null,
else => return null, }; if (t.data[ci] != .strs) return null; return ci; } var prof_t0: i128 = 0; fn nowNs() i128 { var ts: std.c.timespec = undefined; _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
return @as(i128, ts.sec) * 1_000_000_000 + ts.nsec; } extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
extern "c" fn read(fd: c_int, buf: [*]u8, n: usize) isize;
extern "c" fn close(fd: c_int) c_int;
fn tuneHas(tok: []const u8) bool {
    const p = std.c.getenv("ZHDB_TUNE") orelse return false;
    const fd = open(p, 0);
    if (fd < 0) return false;
    defer _ = close(fd);
    var buf: [256]u8 = undefined;
    const n = read(fd, &buf, buf.len);
    if (n <= 0) return false;
    return std.mem.indexOf(u8, buf[0..@intCast(n)], tok) != null;
}
fn offBy(env: [:0]const u8, tune: []const u8) bool {
    return std.c.getenv(env) != null or tuneHas(tune);
}
fn profReset() void { prof_t0 = nowNs(); } fn prof(label: []const u8) void { if (std.c.getenv("ZHDB_PROF") == null) return; const now = nowNs();
std.debug.print("  [prof] {s}: {d:.2} ms\n", .{ label, @as(f64, @floatFromInt(now - prof_t0)) / 1e6 }); prof_t0 = now; } const Civil = struct { y: i64, m: u32, d: u32 }; threadlocal var ts_buf: [32]u8 = undefined;
fn civilOfDays(days: i64) Civil { const z = days + 719468; const era = @divFloor(z, 146097); const doe = z - era * 146097; const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
var y = yoe + era * 400; const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100)); const mp = @divFloor(5 * doy + 2, 153); const d = doy - @divFloor(153 * mp + 2, 5) + 1;
const m = mp + (if (mp < 10) @as(i64, 3) else -9); if (m <= 2) y += 1; return .{ .y = y, .m = @intCast(m), .d = @intCast(d) }; } fn daysOfCivil(y_in: i64, m: u32, d: u32) i64 { const y = if (m <= 2) y_in - 1 else y_in;
const era = @divFloor(y, 400); const yoe = y - era * 400; const mp: i64 = if (m > 2) @as(i64, m) - 3 else @as(i64, m) + 9; const doy = @divFloor(153 * mp + 2, 5) + @as(i64, d) - 1;
const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy; return era * 146097 + doe - 719468; } fn baseKeyColumn(t: *const Table, e: *sql.Expr) ?usize { switch (e.*) {
.column_idx => |c| return c.idx, .column => |name| return t.find(name), .binary => |b| { const is_add = b.op == .add or b.op == .sub; if (!is_add) return null; const lhs_col: ?usize = switch (b.lhs.*) {
.column_idx => |c| c.idx, .column => |name| t.find(name), else => null, }; const rhs_const = switch (b.rhs.*) { .int => true, else => false, }; if (lhs_col != null and rhs_const) return lhs_col;
return null; }, else => return null, } } fn bindExprIdx(t: *const Table, e: *sql.Expr) void { switch (e.*) { .column => |name| { if (t.find(name)) |ci| { e.* = .{ .column_idx = .{ .idx = @intCast(ci), .name = name } };
} }, .binary => |b| { bindExprIdx(t, b.lhs); bindExprIdx(t, b.rhs); }, .negate => |x| bindExprIdx(t, x), .not => |x| bindExprIdx(t, x), .is_null => |x| bindExprIdx(t, x.operand), .like => |x| {
bindExprIdx(t, x.operand); bindExprIdx(t, x.pattern); }, .in_list => |x| { bindExprIdx(t, x.operand); for (x.items) |it| bindExprIdx(t, it); }, .between => |x| { bindExprIdx(t, x.operand); bindExprIdx(t, x.low);
bindExprIdx(t, x.high); }, .cast => |x| bindExprIdx(t, x.operand), .call => |c| for (c.args) |a| { bindExprIdx(t, a); }, .case_expr => |c| { for (c.whens) |w| { bindExprIdx(t, w.cond); bindExprIdx(t, w.then);
} if (c.else_expr) |x| bindExprIdx(t, x); }, else => {}, } } fn exprEpochKeyOk(t: *const Table, e: *sql.Expr) bool { if (e.* != .call) return false; const c = e.call; var src: ?*sql.Expr = null;
if (std.ascii.eqlIgnoreCase(c.name, "extract") or std.ascii.eqlIgnoreCase(c.name, "date_trunc")) { if (c.args.len != 2 or c.args[0].* != .string) return false; src = c.args[1]; } else if (std.ascii.eqlIgnoreCase(c.name, "to_timestamp") or
std.ascii.eqlIgnoreCase(c.name, "from_unixtime")) { if (c.args.len != 1) return false; src = c.args[0]; } else return false; var s2 = src.?; if (s2.* == .call) { const inner = s2.call;
if ((std.ascii.eqlIgnoreCase(inner.name, "to_timestamp") or std.ascii.eqlIgnoreCase(inner.name, "from_unixtime")) and inner.args.len == 1) { s2 = inner.args[0]; } else return false;
} const ci: usize = switch (s2.*) { .column_idx => |x| x.idx, .column => |name| t.find(name) orelse return false, else => return false, }; return t.data[ci].isInt(); } fn earlyPickGroups(
alloc: std.mem.Allocator, group_keys: []const KeySrc, specs: []const AggSpec, selection: Sel, k: usize, ) !?ShardedGroups { if (k == 0 or k > 1024 or group_keys.len == 0 or group_keys.len > 3) return null;
for (specs) |sp| { if (sp.kind != .count_all and sp.kind != .count) return null; } const n = selection.len(); if (n == 0) return null; const cap0: usize = 64; var cap = cap0; while (cap < k * 4 + 64) cap <<= 1;
const mask = cap - 1; const reps = try alloc.alloc(u32, cap); defer alloc.free(reps); @memset(reps, 0); const fps = try alloc.alloc(u64, cap); defer alloc.free(fps); @memset(fps, 0);
const fpOf = struct { fn f(keys: []const KeySrc, row: usize) u64 { var h: u64 = 0x9E3779B97F4A7C15; for (keys) |kk| { const v = kk.at(row); h = (h ^ @as(u64, @bitCast(v))) *% 0x9E3779B97F4A7C15; h ^= h >> 29;
} return h; } }.f; const eq = struct { fn f(keys: []const KeySrc, a: usize, b: usize) bool { for (keys) |kk| { if (kk.at(a) != kk.at(b)) return false; } return true; } }.f; var ng: usize = 0;
const collect_cap = @min(n, @max(8192, k * 64)); var i: usize = 0; while (i < collect_cap and ng < k) : (i += 1) { const ri = selection.at(i); const fp = fpOf(group_keys, ri); var idx: usize = @intCast(fp & mask);
while (true) { if (reps[idx] == 0) { reps[idx] = @intCast(ri + 1); fps[idx] = fp; ng += 1; break; } const other: usize = reps[idx] - 1; if (fps[idx] == fp and eq(group_keys, other, ri)) break;
idx = (idx + 1) & mask; } } if (ng < k) return null; const counts = try alloc.alloc(i64, cap); defer alloc.free(counts); @memset(counts, 0);
{
    // The candidate table is tiny (k entries), so the scan is bound by row
    // throughput; split it across threads with private counters.
    const T = @min(@max(std.Thread.getCpuCount() catch 4, 1), 16);
    const part = try alloc.alloc(u64, T * cap);
    defer alloc.free(part);
    @memset(part, 0);
    const W = struct {
        keys: []const KeySrc,
        sel: Sel,
        reps: []const u32,
        fps: []const u64,
        mask: usize,
        start: usize,
        end: usize,
        out: []u64,
        fn run(w: *@This()) void {
            var si = w.start;
            while (si < w.end) : (si += 1) {
                const ri = w.sel.at(si);
                const fp = fpOf(w.keys, ri);
                var idx: usize = @intCast(fp & w.mask);
                while (w.reps[idx] != 0) {
                    if (w.fps[idx] == fp and eq(w.keys, w.reps[idx] - 1, ri)) {
                        w.out[idx] += 1;
                        break;
                    }
                    idx = (idx + 1) & w.mask;
                }
            }
        }
    };
    const chunk = (n + T - 1) / T;
    var ws: [16]W = undefined;
    var ths: [16]?std.Thread = undefined;
    for (0..T) |ti| {
        const s0 = ti * chunk;
        const e0 = @min(s0 + chunk, n);
        ws[ti] = .{ .keys = group_keys, .sel = selection, .reps = reps, .fps = fps, .mask = mask, .start = s0, .end = e0, .out = part[ti * cap .. (ti + 1) * cap] };
        ths[ti] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, W.run, .{&ws[ti]}) catch null;
        if (ths[ti] == null and s0 < e0) W.run(&ws[ti]);
    }
    for (0..T) |ti| if (ths[ti]) |th| th.join();
    for (0..T) |ti| {
        for (0..cap) |j| counts[j] += @intCast(part[ti * cap + j]);
    }
} const groups = try alloc.alloc(Group, ng); errdefer alloc.free(groups); const accs = try alloc.alloc(Acc, ng * specs.len); var w: usize = 0;
for (0..cap) |idx| { if (reps[idx] == 0) continue; groups[w] = .{ .first = reps[idx] - 1, .acc_off = w * specs.len }; for (0..specs.len) |s2| { accs[w * specs.len + s2] = .{ .n = counts[idx] };
} w += 1; } return .{ .groups = groups, .accs = accs }; } fn epochUnitCode(u: []const u8) u8 {
    if (std.ascii.eqlIgnoreCase(u, "minute")) return 1;
    if (std.ascii.eqlIgnoreCase(u, "hour")) return 2;
    if (std.ascii.eqlIgnoreCase(u, "day")) return 3;
    if (std.ascii.eqlIgnoreCase(u, "month")) return 4;
    if (std.ascii.eqlIgnoreCase(u, "year")) return 5;
    if (std.ascii.eqlIgnoreCase(u, "epoch")) return 6;
    if (std.ascii.eqlIgnoreCase(u, "second")) return 7;
    return 0;
}

fn epochOne(secs: i64, mi: u8, uc: u8) i64 {
    if (mi == 0) return secs;
    if (mi == 1) {
        return switch (uc) {
            1 => secs - @mod(secs, 60),
            2 => secs - @mod(secs, 3600),
            3 => secs - @mod(secs, 86400),
            4 => blk: {
                const civ = civilOfDays(@divFloor(secs, 86400));
                break :blk daysOfCivil(civ.y, civ.m, 1) * 86400;
            },
            5 => blk: {
                const civ = civilOfDays(@divFloor(secs, 86400));
                break :blk daysOfCivil(civ.y, 1, 1) * 86400;
            },
            else => secs,
        };
    }
    const days = @divFloor(secs, 86400);
    const sod: i64 = secs - days * 86400;
    return switch (uc) {
        6 => secs,
        2 => @divFloor(sod, 3600),
        1 => @divFloor(sod, 60) - @divFloor(sod, 3600) * 60,
        7 => @mod(sod, 60),
        5 => civilOfDays(days).y,
        4 => civilOfDays(days).m,
        3 => civilOfDays(days).d,
        else => secs,
    };
}

fn exprEpochKey(t: *const Table, alloc: std.mem.Allocator, e: *sql.Expr, selection: ?Sel) !?[]i64 { if (e.* != .call) return null;
const c = e.call; var src: ?*sql.Expr = null; var unit: []const u8 = ""; var mode: enum { extract, trunc, plain } = .plain; if (std.ascii.eqlIgnoreCase(c.name, "extract")) { if (c.args.len != 2 or c.args[0].* != .string) return null;
unit = c.args[0].string; src = c.args[1]; mode = .extract; } else if (std.ascii.eqlIgnoreCase(c.name, "date_trunc")) { if (c.args.len != 2 or c.args[0].* != .string) return null; unit = c.args[0].string; src = c.args[1];
mode = .trunc; } else if (std.ascii.eqlIgnoreCase(c.name, "to_timestamp") or std.ascii.eqlIgnoreCase(c.name, "from_unixtime")) { if (c.args.len != 1) return null; src = c.args[0];
} else return null; var s2 = src.?; if (s2.* == .call) { const inner = s2.call; if ((std.ascii.eqlIgnoreCase(inner.name, "to_timestamp") or std.ascii.eqlIgnoreCase(inner.name, "from_unixtime")) and inner.args.len == 1)
{ s2 = inner.args[0]; } else return null; } const ci: usize = switch (s2.*) { .column_idx => |x| x.idx, .column => |name| t.find(name) orelse return null, else => return null, }; if (!t.data[ci].isInt()) return null;
const out = try alloc.alloc(i64, t.nrows);
const nsel: usize = if (selection) |sel| sel.len() else t.nrows;
const mi: u8 = switch (mode) { .plain => 0, .trunc => 1, .extract => 2 };
const uc: u8 = epochUnitCode(unit);
if (mode == .extract and uc == 0) return null;
const T0 = @min(@max(std.Thread.getCpuCount() catch 4, 2), 16);
if (nsel >= 65_536 and T0 > 1) {
    const W = struct {
        t: *const Table,
        out: []i64,
        sel: ?Sel,
        ci: usize,
        mi: u8,
        uc: u8,
        start: usize,
        end: usize,
        fn run(w: *@This()) void {
            var i = w.start;
            while (i < w.end) : (i += 1) {
                const ri: usize = if (w.sel) |sel| sel.at(i) else i;
                w.out[ri] = epochOne(w.t.data[w.ci].intAt(ri), w.mi, w.uc);
            }
        }
    };
    const chunk = (nsel + T0 - 1) / T0;
    var ws: [16]W = undefined;
    var ths: [16]?std.Thread = undefined;
    for (0..T0) |ti| {
        const s0 = ti * chunk;
        const e0 = @min(s0 + chunk, nsel);
        ws[ti] = .{ .t = t, .out = out, .sel = selection, .ci = ci, .mi = mi, .uc = uc, .start = s0, .end = e0 };
        ths[ti] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, W.run, .{&ws[ti]}) catch null;
        if (ths[ti] == null and s0 < e0) ws[ti].run();
    }
    for (0..T0) |ti| if (ths[ti]) |th| th.join();
} else {
    var si: usize = 0;
    while (si < nsel) : (si += 1) {
        const ri: usize = if (selection) |sel| sel.at(si) else si;
        out[ri] = epochOne(t.data[ci].intAt(ri), mi, uc);
    }
}
return out; } fn maxIdCount(t: *Table, ci: usize) u32 { const e = t.enc[ci] orelse return 0;
var mx: u32 = 0; for (e.counts) |c| mx = @max(mx, c); return mx; } const no_col: u32 = 0xFFFF_FFFF; const KeySrc = struct { ids: ?[]const u32 = null, raw: ?[*]const i64 = null, narrow: ?Data = null,
inline fn at(self: KeySrc, ri: usize) i64 { if (self.ids) |s| return s[ri]; if (self.raw) |p| return p[ri]; return self.narrow.?.intAt(ri); } }; 

fn fastMix(x0: u64) u64 {
    var x = x0;
    x ^= x >> 33;
    x *%= 0xFF51AFD7ED558CCD;
    x ^= x >> 33;
    return x;
}

fn fastKeyHash(keys: []const KeySrc, kc: usize, ri: usize) u64 {
    var h = fastMix(@as(u64, @bitCast(keys[0].at(ri))));
    if (kc > 1) h ^= fastMix(@as(u64, @bitCast(keys[1].at(ri))) *% 0x9E3779B97F4A7C15);
    if (kc > 2) h ^= fastMix(@as(u64, @bitCast(keys[2].at(ri))) *% 0xC2B2AE3D27D4EB4F);
    if (kc > 3) {
        // Wide GROUP BY (q40 has five keys): keep the first three keys on the
        // original constants so the common path is unchanged.
        const K = [_]u64{ 0x165667B19E3779F9, 0x27D4EB2F165667C5, 0x85EBCA77C2B2AE63, 0xD6E8FEB86659FD93, 0xA0761D6478BD642F, 0xE7037ED1A0B428DB };
        var ki: usize = 3;
        while (ki < kc) : (ki += 1) {
            h ^= fastMix(@as(u64, @bitCast(keys[ki].at(ri))) *% K[(ki - 3) % 6]);
        }
    }
    return fastMix(h);
}

const FastAggShard = struct {
    t: *Table,
    keys: []const KeySrc,
    kc: usize,
    specs: []const AggSpec,
    sum_idx: []const i8,
    sum_kind: []const u8,
    sum_col: []const i32,
    ns: usize,
    mm_idx: []const i8,
    mm_kind: []const u8,
    mm_col: []const i32,
    mm_desc: []const u8,
    nmm: usize,
    rows: []const u32,
    sel: Sel,
    alloc: std.mem.Allocator,
    out_first: []u32 = &.{},
    out_cnt: []u32 = &.{},
    out_sums: []i64 = &.{},
    out_mi: []i64 = &.{},
    out_mu: []u32 = &.{},
    out_mh: []u8 = &.{},
    hs: []const u32 = &.{},
    pk_mode: bool = false,
    ng: usize = 0,
    err: ?anyerror = null,

    fn run(w: *FastAggShard) void {
        w.agg() catch |e| {
            w.err = e;
        };
    }

    fn agg(w: *FastAggShard) !void {
        const m = w.rows.len;
        if (m == 0) return;
        var cap: usize = 64;
        // 1.25x rows keeps the load factor <= 80% while avoiding the extra
        // power-of-two doubling that a 1.5x request triggers (q32: 16.7M -> 8.4M
        // slots, 67 MB -> 34 MB per shard).
        while (cap < m + m / 4 + 64) cap <<= 1;
        const slots = try w.alloc.alloc(u32, cap);
        defer w.alloc.free(slots);
        @memset(slots, 0);
        // For composite keys the slot carries a fingerprint and a one-based
        // row index. A fingerprint match still requires full key equality.
        const rh = try w.alloc.alloc(u64, if (w.pk_mode) m + 1 else 0);
        const index_mask: u32 = @intCast(cap - 1);
        defer w.alloc.free(rh);
        const xfer = !offBy("ZHDB_NO_XFER", "noxfer");
        const rf = try w.alloc.alloc(u32, m + 1);
        defer if (!xfer) w.alloc.free(rf);
        const rc = try w.alloc.alloc(u32, m + 1);
        defer if (!xfer) w.alloc.free(rc);
        const rs = try w.alloc.alloc(i64, (m + 1) * w.ns + 1);
        defer if (!xfer) w.alloc.free(rs);
        const mi = try w.alloc.alloc(i64, (m + 1) * w.nmm + 1);
        defer if (!xfer) w.alloc.free(mi);
        const mu = try w.alloc.alloc(u32, (m + 1) * w.nmm + 1);
        defer if (!xfer) w.alloc.free(mu);
        const mh = try w.alloc.alloc(u8, (m + 1) * w.nmm + 1);
        defer if (!xfer) w.alloc.free(mh);
        const mask = cap - 1;
        var ng: usize = 0;
        var ridx0: usize = 0;
        const batching = w.kc >= 1 and std.c.getenv("ZHDB_NO_BATCH") == null;
        while (ridx0 < m) {
            const nb: usize = if (batching) @min(@as(usize, 32), m - ridx0) else 1;
            var hb: [32]u64 = undefined;
            var rib: [32]u32 = undefined;
            var kb: [32]u64 = undefined;
            for (0..nb) |u| {
                const pos0 = w.rows[ridx0 + u];
                const ri0 = w.sel.at(pos0);
                rib[u] = @intCast(ri0);
                if (w.hs.len == m) {
                    hb[u] = w.hs[ridx0 + u];
                } else if (w.pk_mode) {
                    const k0: u64 = @bitCast(w.keys[0].at(ri0));
                    const pk: u64 = if (w.kc == 1) k0 else (k0 << 32) | @as(u64, @bitCast(w.keys[1].at(ri0)));
                    kb[u] = pk;
                    hb[u] = fastMix(pk);
                } else {
                    hb[u] = fastKeyHash(w.keys, w.kc, ri0);
                }
                if (batching) {
                    @prefetch(&slots[hb[u] & mask], .{ .rw = .read, .locality = 3, .cache = .data });
                    @prefetch(&slots[(hb[u] + 1) & mask], .{ .rw = .read, .locality = 3, .cache = .data });
                }
            }
            var gb: [32]u32 = undefined;
            for (0..nb) |u| {
            const ri: u32 = rib[u];
            const h: u64 = hb[u];
            var slot: usize = @intCast(h & mask);
            var g: usize = 0;
            while (true) {
                const e = slots[slot];
                if (e == 0) {
                    const tag = @as(u32, @truncate(h)) & ~index_mask;
                    slots[slot] = tag | @as(u32, @intCast(ng + 1));
                    if (w.pk_mode) rh[ng] = kb[u];
                    rf[ng] = ri;
                    rc[ng] = 0;
                    for (0..w.ns) |q| rs[ng * w.ns + q] = 0;
                    for (w.specs, 0..) |_, si| {
                        const q = w.mm_idx[si];
                        if (q < 0) continue;
                        const k = ng * w.nmm + @as(usize, @intCast(q));
                        mh[k] = 1;
                        const col: usize = @intCast(w.mm_col[si]);
                        if (w.mm_kind[si] == 1) {
                            mi[k] = w.t.data[col].intAt(ri);
                        } else if (w.mm_kind[si] == 2) {
                            mu[k] = w.t.enc[col].?.ids[ri];
                        } else {
                            mu[k] = @intCast(ri);
                        }
                    }
                    g = ng;
                    ng += 1;
                    break;
                }
                const gg = (e & index_mask) - 1;
                if (w.pk_mode) {
                    if (rh[gg] == kb[u]) {
                        g = gg;
                        break;
                    }
                } else if ((e ^ @as(u32, @truncate(h))) & ~index_mask == 0) {
                    var eq = true;
                    for (0..w.kc) |ki| {
                        if (w.keys[ki].at(rf[gg]) != w.keys[ki].at(ri)) {
                            eq = false;
                            break;
                        }
                    }
                    if (eq) {
                        g = gg;
                        break;
                    }
                }
                slot = (slot + 1) & mask;
            }
            gb[u] = @intCast(g);
            }
            for (0..nb) |u| {
            const ri: u32 = rib[u];
            const g: usize = gb[u];
            if (u + 6 < nb) {
                const gp: usize = gb[u + 6];
                @prefetch(&rc[gp], .{ .rw = .read, .locality = 3, .cache = .data });
                if (w.ns > 0) @prefetch(&rs[gp * w.ns], .{ .rw = .read, .locality = 3, .cache = .data });
                if (w.nmm > 0) @prefetch(&mi[gp * w.nmm], .{ .rw = .read, .locality = 3, .cache = .data });
            }
            rc[g] += 1;
            for (w.specs, 0..) |sp, si| {
                const qi = w.sum_idx[si];
                if (qi < 0) {
                    const q2 = w.mm_idx[si];
                    if (q2 < 0) continue;
                    const k = g * w.nmm + @as(usize, @intCast(q2));
                    const col: usize = @intCast(w.mm_col[si]);
                    if (w.mm_kind[si] == 1) {
                        const v = w.t.data[col].intAt(ri);
                        const better = if (w.mm_desc[si] == 1) v > mi[k] else v < mi[k];
                        if (better) mi[k] = v;
                    } else if (w.mm_kind[si] == 2) {
                        const sd = w.t.data[col].strs;
                        const nid: usize = w.t.enc[col].?.ids[ri];
                        const oid: usize = mu[k];
                        if (nid != oid) {
                            const a = sd.bytes[sd.offsets[nid]..sd.offsets[nid + 1]];
                            const b = sd.bytes[sd.offsets[oid]..sd.offsets[oid + 1]];
                            const ord = std.mem.order(u8, a, b);
                            const better = if (w.mm_desc[si] == 1) ord == .gt else ord == .lt;
                            if (better) mu[k] = @intCast(nid);
                        }
                    } else {
                        const sd = w.t.data[col].strs;
                        const ord = std.mem.order(u8, sd.at(ri), sd.at(mu[k]));
                        const better = if (w.mm_desc[si] == 1) ord == .gt else ord == .lt;
                        if (better) mu[k] = @intCast(ri);
                    }
                    continue;
                }
                var v: i64 = 0;
                const sci: usize = @intCast(w.sum_col[si]);
                if (w.sum_kind[si] == 0) {
                    v = w.t.data[sci].intAt(ri);
                } else {
                    v = @intCast(w.t.data[sci].strs.at(ri).len);
                }
                rs[g * w.ns + @as(usize, @intCast(qi))] += v + sp.offset;
            }
            }
            ridx0 += nb;
        }
        if (xfer) {
            w.out_first = rf;
            w.out_cnt = rc;
            w.out_sums = rs;
            w.out_mi = mi;
            w.out_mu = mu;
            w.out_mh = mh;
        } else {
            const f2 = try w.alloc.alloc(u32, ng);
            @memcpy(f2, rf[0..ng]);
            const c2 = try w.alloc.alloc(u32, ng);
            @memcpy(c2, rc[0..ng]);
            const s2 = try w.alloc.alloc(i64, ng * w.ns + 1);
            @memcpy(s2[0 .. ng * w.ns], rs[0 .. ng * w.ns]);
            const mi2 = try w.alloc.alloc(i64, ng * w.nmm + 1);
            @memcpy(mi2[0 .. ng * w.nmm], mi[0 .. ng * w.nmm]);
            const mu2 = try w.alloc.alloc(u32, ng * w.nmm + 1);
            @memcpy(mu2[0 .. ng * w.nmm], mu[0 .. ng * w.nmm]);
            const mh2 = try w.alloc.alloc(u8, ng * w.nmm + 1);
            @memcpy(mh2[0 .. ng * w.nmm], mh[0 .. ng * w.nmm]);
            w.out_first = f2;
            w.out_cnt = c2;
            w.out_sums = s2;
            w.out_mi = mi2;
            w.out_mu = mu2;
            w.out_mh = mh2;
        }
        w.ng = ng;
    }
};


fn fastLimitCandidates(
    t: *Table,
    alloc: std.mem.Allocator,
    keys: []const KeySrc,
    kc: usize,
    specs: []const AggSpec,
    sum_idx: []const i8,
    sum_kind: []const u8,
    sum_col: []const i32,
    ns: usize,
    selection: Sel,
    k: usize,
) !?ShardedGroups {
    const n = selection.len();
    if (n < 65_536 or k == 0 or k > 1024 or ns > 8) return null;
    const nspec = specs.len;
    for (specs) |sp| {
        switch (sp.kind) {
            .count_all, .count, .sum, .avg => {},
            else => return null,
        }
    }
    var cap: usize = 64;
    while (cap < k * 2 + 64) cap <<= 1;
    const slots = try alloc.alloc(u32, cap);
    defer alloc.free(slots);
    @memset(slots, 0);
    const chash = try alloc.alloc(u64, k);
    defer alloc.free(chash);
    const cfirst = try alloc.alloc(u32, k);
    defer alloc.free(cfirst);
    var ng: usize = 0;
    const sample_limit = @min(n, 1 << 20);
    var pi: usize = 0;
    while (pi < sample_limit and ng < k) : (pi += 1) {
        const ri = selection.at(pi);
        const h = fastKeyHash(keys, kc, ri);
        var slot: usize = @intCast(h & (cap - 1));
        var found = false;
        while (true) {
            const e = slots[slot];
            if (e == 0) break;
            const g = e - 1;
            if (chash[g] == h) {
                var eq = true;
                for (0..kc) |ki| {
                    if (keys[ki].at(cfirst[g]) != keys[ki].at(ri)) {
                        eq = false;
                        break;
                    }
                }
                if (eq) {
                    found = true;
                    break;
                }
            }
            slot = (slot + 1) & (cap - 1);
        }
        if (found) continue;
        slots[slot] = @intCast(ng + 1);
        chash[ng] = h;
        cfirst[ng] = ri;
        ng += 1;
    }
    if (ng == 0) return null;
    const cnts = try alloc.alloc(u32, ng);
    defer alloc.free(cnts);
    @memset(cnts, 0);
    const sums = try alloc.alloc(i64, ng * ns + 1);
    defer alloc.free(sums);
    @memset(sums, 0);
    const T0 = @min(@max(std.Thread.getCpuCount() catch 4, 2), 16);
    var T: usize = 1;
    while (T * 2 <= T0) T *= 2;
    const tcnt = try alloc.alloc(u32, T * ng);
    defer alloc.free(tcnt);
    @memset(tcnt, 0);
    const tsum = try alloc.alloc(i64, (T * ng) * ns + 1);
    defer alloc.free(tsum);
    @memset(tsum, 0);
    const W = struct {
        t: *Table,
        keys: []const KeySrc,
        kc: usize,
        specs: []const AggSpec,
        sum_idx: []const i8,
        sum_kind: []const u8,
        sum_col: []const i32,
        ns: usize,
        ng: usize,
        slots: []const u32,
        cap: usize,
        chash: []const u64,
        cfirst: []const u32,
        sel: Sel,
        start: usize,
        end: usize,
        cnt: []u32,
        sums: []i64,
        fn run(w: *@This()) void {
            var i = w.start;
            while (i < w.end) : (i += 1) {
                const ri = w.sel.at(i);
                const h = fastKeyHash(w.keys, w.kc, ri);
                var slot: usize = @intCast(h & (w.cap - 1));
                while (true) {
                    const e = w.slots[slot];
                    if (e == 0) break;
                    const g = e - 1;
                    if (w.chash[g] == h) {
                        var eq = true;
                        for (0..w.kc) |ki| {
                            if (w.keys[ki].at(w.cfirst[g]) != w.keys[ki].at(ri)) {
                                eq = false;
                                break;
                            }
                        }
                        if (eq) {
                            w.cnt[g] += 1;
                            for (w.specs, 0..) |sp, si| {
                                const qi = w.sum_idx[si];
                                if (qi < 0) continue;
                                var v: i64 = 0;
                                const sci: usize = @intCast(w.sum_col[si]);
                                if (w.sum_kind[si] == 0) {
                                    v = w.t.data[sci].intAt(ri);
                                } else {
                                    v = @intCast(w.t.data[sci].strs.at(ri).len);
                                }
                                w.sums[g * w.ns + @as(usize, @intCast(qi))] += v + sp.offset;
                            }
                            break;
                        }
                    }
                    slot = (slot + 1) & (w.cap - 1);
                }
            }
        }
    };
    {
        const chunk = (n + T - 1) / T;
        var ws: [16]W = undefined;
        var ths: [16]?std.Thread = undefined;
        for (0..T) |ti| {
            const s0 = ti * chunk;
            const e0 = @min(s0 + chunk, n);
            ws[ti] = .{ .t = t, .keys = keys, .kc = kc, .specs = specs, .sum_idx = sum_idx, .sum_kind = sum_kind, .sum_col = sum_col, .ns = ns, .ng = ng, .slots = slots, .cap = cap, .chash = chash, .cfirst = cfirst, .sel = selection, .start = s0, .end = e0, .cnt = tcnt[ti * ng .. (ti + 1) * ng], .sums = if (ns > 0) tsum[ti * ng * ns .. (ti + 1) * ng * ns] else &.{} };
            ths[ti] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, W.run, .{&ws[ti]}) catch null;
            if (ths[ti] == null and s0 < e0) ws[ti].run();
        }
        for (0..T) |ti| if (ths[ti]) |th| th.join();
    }
    for (0..ng) |g| {
        var c: u32 = 0;
        for (0..T) |ti| c += tcnt[ti * ng + g];
        cnts[g] = c;
        for (0..ns) |q| {
            var v: i64 = 0;
            for (0..T) |ti| v += tsum[(ti * ng + g) * ns + q];
            sums[g * ns + q] = v;
        }
    }
    const groups = try alloc.alloc(Group, ng);
    errdefer alloc.free(groups);
    const accs = try alloc.alloc(Acc, ng * nspec);
    errdefer alloc.free(accs);
    for (0..ng) |g| {
        groups[g] = .{ .first = cfirst[g], .acc_off = g * nspec };
        for (specs, 0..) |sp, si| {
            var acc = Acc{};
            switch (sp.kind) {
                .count_all, .count => acc.n = cnts[g],
                .sum, .avg => {
                    const q: usize = @intCast(sum_idx[si]);
                    acc.isum = sums[g * ns + q];
                    acc.n = cnts[g];
                },
                .count_distinct, .min, .max => {},
            }
            accs[g * nspec + si] = acc;
        }
    }
    return .{ .groups = groups, .accs = accs };
}

fn denseDictCountGroups(
    t: *Table,
    alloc: std.mem.Allocator,
    ci: usize,
    specs: []const AggSpec,
    selection: Sel,
    keep_k: usize,
    keep_desc: bool,
) !?ShardedGroups {
    if (ci >= t.enc.len) return null;
    const enc = t.enc[ci] orelse return null;
    const ids = enc.ids;
    const first = enc.first;
    const ndv = first.len;
    const n = selection.len();
    if (ndv == 0 or ndv > 64 * 1024 * 1024 or n < 1_000_000) return null;
    if (keep_k == 0 or keep_k > 512) return null;
    const chunk: usize = 65_536;
    const nch = (ndv + chunk - 1) / chunk;
    const T0 = @min(@max(std.Thread.getCpuCount() catch 4, 2), 16);
    var T: usize = 1;
    while (T * 2 <= T0) T *= 2;
    const lc = try alloc.alloc(usize, T * nch + 1);
    defer alloc.free(lc);
    @memset(lc, 0);
    const A = struct {
        ids: []const u32,
        sel: Sel,
        lc: []usize,
        nch: usize,
        chunk: usize,
        start: usize,
        end: usize,
        fn run(x: *@This()) void {
            var i = x.start;
            while (i < x.end) : (i += 1) {
                const id = x.ids[x.sel.at(i)];
                x.lc[@intCast(id / x.chunk)] += 1;
            }
        }
    };
    {
        const chunk_n = (n + T - 1) / T;
        var w: [16]A = undefined;
        var ths: [16]?std.Thread = undefined;
        for (0..T) |ti| {
            const s0 = ti * chunk_n;
            const e0 = @min(s0 + chunk_n, n);
            w[ti] = .{ .ids = ids, .sel = selection, .lc = lc[ti * nch .. (ti + 1) * nch], .nch = nch, .chunk = chunk, .start = s0, .end = e0 };
            ths[ti] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, A.run, .{&w[ti]}) catch null;
            if (ths[ti] == null and s0 < e0) w[ti].run();
        }
        for (0..T) |ti| if (ths[ti]) |th| th.join();
    }
    const off = try alloc.alloc(usize, nch + 1);
    defer alloc.free(off);
    off[0] = 0;
    for (0..nch) |c| {
        var sum: usize = 0;
        for (0..T) |ti| sum += lc[ti * nch + c];
        off[c + 1] = off[c] + sum;
    }
    const sorted = try alloc.alloc(u32, n);
    defer alloc.free(sorted);
    {
        const cur = try alloc.alloc(usize, T * nch + 1);
        defer alloc.free(cur);
        for (0..nch) |c| {
            var acc: usize = off[c];
            for (0..T) |ti| {
                cur[ti * nch + c] = acc;
                acc += lc[ti * nch + c];
            }
        }
        const B = struct {
            ids: []const u32,
            sel: Sel,
            cur: []usize,
            sorted: []u32,
            nch: usize,
            chunk: usize,
            start: usize,
            end: usize,
            ti: usize,
            fn run(x: *@This()) void {
                var i = x.start;
                while (i < x.end) : (i += 1) {
                    const id = x.ids[x.sel.at(i)];
                    const c: usize = @intCast(id / x.chunk);
                    x.sorted[x.cur[x.ti * x.nch + c]] = id;
                    x.cur[x.ti * x.nch + c] += 1;
                }
            }
        };
        const chunk_n = (n + T - 1) / T;
        var w: [16]B = undefined;
        var ths: [16]?std.Thread = undefined;
        for (0..T) |ti| {
            const s0 = ti * chunk_n;
            const e0 = @min(s0 + chunk_n, n);
            w[ti] = .{ .ids = ids, .sel = selection, .cur = cur, .sorted = sorted, .nch = nch, .chunk = chunk, .start = s0, .end = e0, .ti = ti };
            ths[ti] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, B.run, .{&w[ti]}) catch null;
            if (ths[ti] == null and s0 < e0) w[ti].run();
        }
        for (0..T) |ti| if (ths[ti]) |th| th.join();
    }
    const Entry = struct { count: u32, id: u32 };
    const bests = try alloc.alloc(Entry, T * keep_k + 1);
    defer alloc.free(bests);
    @memset(bests, .{ .count = 0, .id = 0 });
    const blen = try alloc.alloc(usize, T + 1);
    defer alloc.free(blen);
    @memset(blen, 0);
    const C = struct {
        sorted: []const u32,
        off: []const usize,
        nch: usize,
        chunk: usize,
        ti: usize,
        T: usize,
        k: usize,
        desc: bool,
        best: []Entry,
        blen: *usize,
        fn run(x: *@This()) void {
            const counts = std.heap.page_allocator.alloc(u32, x.chunk) catch return;
            defer std.heap.page_allocator.free(counts);
            var c = x.ti;
            while (c < x.nch) : (c += x.T) {
                @memset(counts, 0);
                const base = c * x.chunk;
                var j = x.off[c];
                while (j < x.off[c + 1]) : (j += 1) counts[x.sorted[j] - base] += 1;
                var d: usize = 0;
                while (d < x.chunk) : (d += 1) {
                    const cnt = counts[d];
                    if (cnt == 0) continue;
                    if (x.blen.* == x.k) {
                        const worst = x.best[x.k - 1].count;
                        const better = if (x.desc) cnt > worst else cnt < worst;
                        if (!better) continue;
                        x.blen.* -= 1;
                    }
                    var at: usize = 0;
                    while (at < x.blen.*) : (at += 1) {
                        const after = if (x.desc) cnt > x.best[at].count else cnt < x.best[at].count;
                        if (after) break;
                    }
                    var q: usize = x.blen.*;
                    while (q > at) : (q -= 1) x.best[q] = x.best[q - 1];
                    x.best[at] = .{ .count = cnt, .id = @intCast(base + d) };
                    x.blen.* += 1;
                }
            }
        }
    };
    {
        var w: [16]C = undefined;
        var ths: [16]?std.Thread = undefined;
        for (0..T) |ti| {
            w[ti] = .{ .sorted = sorted, .off = off, .nch = nch, .chunk = chunk, .ti = ti, .T = T, .k = keep_k, .desc = keep_desc, .best = bests[ti * keep_k .. (ti + 1) * keep_k], .blen = &blen[ti] };
            ths[ti] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, C.run, .{&w[ti]}) catch null;
            if (ths[ti] == null) w[ti].run();
        }
        for (0..T) |ti| if (ths[ti]) |th| th.join();
    }
    var m: usize = 0;
    for (0..T) |ti| m += blen[ti];
    if (m == 0) return .{ .groups = try alloc.alloc(Group, 0), .accs = try alloc.alloc(Acc, 0) };
    const entries = try alloc.alloc(Entry, m);
    defer alloc.free(entries);
    var p: usize = 0;
    for (0..T) |ti| {
        var j: usize = 0;
        while (j < blen[ti]) : (j += 1) {
            entries[p] = bests[ti * keep_k + j];
            p += 1;
        }
    }
    const LessCtx = struct { desc: bool };
    const LessFn = struct {
        fn lt(ctx: LessCtx, a: Entry, b: Entry) bool {
            if (a.count != b.count) return if (ctx.desc) a.count > b.count else a.count < b.count;
            return a.id < b.id;
        }
    };
    std.mem.sort(Entry, entries, LessCtx{ .desc = keep_desc }, LessFn.lt);
    const mn = @min(m, keep_k);
    const groups = try alloc.alloc(Group, mn);
    errdefer alloc.free(groups);
    const accs = try alloc.alloc(Acc, mn * specs.len);
    errdefer alloc.free(accs);
    for (0..mn) |i| {
        groups[i] = .{ .first = if (entries[i].id < first.len) first[entries[i].id] else 0, .acc_off = i * specs.len };
        for (specs, 0..) |sp, si| {
            var acc = Acc{};
            switch (sp.kind) {
                .count_all, .count => acc.n = entries[i].count,
                else => {},
            }
            accs[i * specs.len + si] = acc;
        }
    }
    return .{ .groups = groups, .accs = accs };
}

fn dictGroupAgg(
    t: *Table,
    alloc: std.mem.Allocator,
    gcol: u32,
    specs: []const AggSpec,
    selection: Sel,
    min_cnt: u64,
) !?ShardedGroups {
    const map = t.dgroup_map orelse return null;
    if (t.dgroup_col != gcol) return null;
    const src: usize = t.dgroup_src;
    if (src >= t.cols.len or src >= t.data.len) return null;
    if (gcol >= t.enc.len or gcol >= t.data.len) return null;
    const ge = t.enc[gcol] orelse return null;
    const se = t.enc[src] orelse return null;
    if (t.data[src] != .strs) return null;
    const sd = &t.data[src].strs;
    if (sd.dict_ids.len < t.nrows) return null;
    if (t.valid.len > src and t.valid[src] != null) return null;
    if (t.valid.len > gcol and t.valid[gcol] != null) return null;
    if (se.ids.len < t.nrows) return null;
    const nsrc = se.first.len;
    if (nsrc == 0 or map.len < nsrc) return null;
    const nh = ge.first.len;
    if (nh == 0) return null;
    const nspec = specs.len;
    if (nspec == 0 or nspec > 8) return null;
    var kind: [8]u8 = @splat(0);
    for (specs, 0..) |sp, si| {
        switch (sp.kind) {
            .count_all => kind[si] = 0,
            .count => {
                if (sp.col >= 0 and @as(usize, @intCast(sp.col)) != src) return null;
                kind[si] = 0;
            },
            .sum, .avg => {
                if (sp.col >= 0) return null;
                const lc = lengthCallCol(t, sp.expr) orelse return null;
                if (lc != src) return null;
                kind[si] = 1;
            },
            .min, .max => {
                if (sp.col < 0 or @as(usize, @intCast(sp.col)) != src) return null;
                kind[si] = if (sp.kind == .min) 2 else 3;
            },
            .count_distinct => return null,
        }
    }
    const nsel = selection.len();
    if (nsel < 65_536) return null;
    const T = @min(@max(std.Thread.getCpuCount() catch 4, 1), 16);
    // per-source-dict-id row counts inside the selection
    const cnts = try alloc.alloc(u32, nsrc);
    defer alloc.free(cnts);
    @memset(cnts, 0);
    {
        const W = struct {
            ids: []const u32,
            sel: Sel,
            cnts: []u32,
            start: usize,
            end: usize,
            fn run(w: *@This()) void {
                var i = w.start;
                while (i < w.end) : (i += 1) {
                    const r: usize = w.ids[w.sel.at(i)];
                    _ = @atomicRmw(u32, &w.cnts[r], .Add, 1, .monotonic);
                }
            }
        };
        const chunk = (nsel + T - 1) / T;
        var ws: [16]W = undefined;
        var ths: [16]?std.Thread = undefined;
        for (0..T) |ti| {
            const s0 = ti * chunk;
            const e0 = @min(s0 + chunk, nsel);
            ws[ti] = .{ .ids = se.ids, .sel = selection, .cnts = cnts, .start = s0, .end = e0 };
            ths[ti] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, W.run, .{&ws[ti]}) catch null;
            if (ths[ti] == null and s0 < e0) W.run(&ws[ti]);
        }
        for (0..T) |ti| if (ths[ti]) |th| th.join();
    }
    const Rec = extern struct { count: u64, sumlen: i64, mn: u32, mx: u32 };
    const per = (nh + T - 1) / T;
    const recs = try alloc.alloc(Rec, per * T);
    defer alloc.free(recs);
    @memset(recs, Rec{ .count = 0, .sumlen = 0, .mn = 0xFFFF_FFFF, .mx = 0xFFFF_FFFF });
    {
        const W = struct {
            sd: *const StrData,
            map: []const u32,
            cnts: []const u32,
            recs: []Rec,
            nh: usize,
            per: usize,
            ti: usize,
            T: usize,
            fn run(w: *@This()) void {
                var r: usize = 0;
                while (r < w.cnts.len) : (r += 1) {
                    const c = w.cnts[r];
                    if (c == 0) continue;
                    const h: usize = w.map[r];
                    if (h >= w.nh or h % w.T != w.ti) continue;
                    const rec = &w.recs[w.ti * w.per + h / w.T];
                    rec.count += c;
                    const ok = w.sd.offsets[r];
                    const oe = w.sd.offsets[r + 1];
                    rec.sumlen += @as(i64, @intCast(oe - ok)) * @as(i64, c);
                    const cur = w.sd.bytes[ok..oe];
                    if (rec.mn == 0xFFFF_FFFF) {
                        rec.mn = @intCast(r);
                        rec.mx = @intCast(r);
                    } else {
                        if (std.mem.order(u8, cur, w.sd.bytes[w.sd.offsets[rec.mn]..w.sd.offsets[rec.mn + 1]]) == .lt) rec.mn = @intCast(r);
                        if (std.mem.order(u8, cur, w.sd.bytes[w.sd.offsets[rec.mx]..w.sd.offsets[rec.mx + 1]]) == .gt) rec.mx = @intCast(r);
                    }
                }
            }
        };
        var ws: [16]W = undefined;
        var ths: [16]?std.Thread = undefined;
        for (0..T) |ti| {
            ws[ti] = .{ .sd = sd, .map = map, .cnts = cnts, .recs = recs, .nh = nh, .per = per, .ti = ti, .T = T };
            ths[ti] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, W.run, .{&ws[ti]}) catch null;
            if (ths[ti] == null) W.run(&ws[ti]);
        }
        for (0..T) |ti| if (ths[ti]) |th| th.join();
    }
    var present: usize = 0;
    for (0..nh) |h| {
        const c0 = recs[(h % T) * per + h / T].count;
        if (c0 != 0 and c0 >= min_cnt) present += 1;
    }
    if (present == 0) return .{ .groups = try alloc.alloc(Group, 0), .accs = try alloc.alloc(Acc, 0) };
    const groups = try alloc.alloc(Group, present);
    errdefer alloc.free(groups);
    const accs = try alloc.alloc(Acc, present * nspec);
    errdefer alloc.free(accs);
    var pos: usize = 0;
    for (0..nh) |h| {
        const rec = recs[(h % T) * per + h / T];
        if (rec.count == 0 or rec.count < min_cnt) continue;
        groups[pos] = .{ .first = ge.first[h], .acc_off = pos * nspec };
        for (specs, 0..) |sp, si| {
            var acc = Acc{};
            switch (kind[si]) {
                0 => acc.n = @intCast(rec.count),
                1 => {
                    acc.isum = @as(i128, rec.sumlen) + @as(i128, sp.offset) * @as(i128, @intCast(rec.count));
                    acc.n = if (sp.kind == .avg) @intCast(rec.count) else 1;
                },
                2, 3 => {
                    const id: usize = if (kind[si] == 2) rec.mn else rec.mx;
                    if (id != 0xFFFF_FFFF) {
                        acc.best = .{ .text = sd.bytes[sd.offsets[id]..sd.offsets[id + 1]] };
                        acc.has_best = true;
                    }
                },
                else => {},
            }
            accs[pos * nspec + si] = acc;
        }
        pos += 1;
    }
    return .{ .groups = groups, .accs = accs };
}

fn fastGroupAgg(
    t: *Table,
    alloc: std.mem.Allocator,
    group_keys: []const KeySrc,
    group_cols: []const u32,
    specs: []const AggSpec,
    selection: Sel,
    sel_q: *sql.Select,
    s: *Scratch,
) !?ShardedGroups {
    _ = s;
    const kc = group_keys.len;
    if (kc == 0 or kc > 8 or group_cols.len != kc) return null;
    const n = selection.len();
    if (n < 65_536) return null;
    for (group_cols, 0..) |gc, ki| {
        if (gc == no_col) {
            if (group_keys[ki].raw == null) return null;
            continue;
        }
        if (gc >= t.cols.len) return null;
        if (t.valid.len > gc and t.valid[gc] != null) return null;
    }
    const nspec = specs.len;
    if (nspec == 0 or nspec > 8) return null;
    var min_cnt: u64 = 0;
    if (sel_q.having) |h| {
        if (h.* == .binary) {
            const b = h.binary;
            const is_gt = b.op == .gt;
            const is_ge = b.op == .ge;
            if ((is_gt or is_ge) and b.rhs.* == .int and b.rhs.int >= 0) {
                if (b.lhs.* == .call and std.ascii.eqlIgnoreCase(b.lhs.call.name, "count")) {
                    min_cnt = @intCast(b.rhs.int + (if (is_gt) @as(i64, 1) else 0));
                }
            }
        }
    }
    if (kc == 1 and group_cols[0] != no_col and t.dgroup_map != null and t.dgroup_col == group_cols[0] and std.c.getenv("ZHDB_NO_DGROUP") == null) {
        if (try dictGroupAgg(t, alloc, group_cols[0], specs, selection, min_cnt)) |sg| return sg;
    }
    const sum_idx = try alloc.alloc(i8, nspec);
    defer alloc.free(sum_idx);
    const sum_kind = try alloc.alloc(u8, nspec);
    defer alloc.free(sum_kind);
    const sum_col = try alloc.alloc(i32, nspec);
    defer alloc.free(sum_col);
    const mm_idx = try alloc.alloc(i8, nspec);
    defer alloc.free(mm_idx);
    const mm_kind = try alloc.alloc(u8, nspec);
    defer alloc.free(mm_kind);
    const mm_col = try alloc.alloc(i32, nspec);
    defer alloc.free(mm_col);
    const mm_desc = try alloc.alloc(u8, nspec);
    defer alloc.free(mm_desc);
    @memset(sum_kind, 0);
    @memset(sum_col, -1);
    @memset(mm_kind, 0);
    @memset(mm_col, -1);
    @memset(mm_desc, 0);
    var ns: usize = 0;
    var nmm: usize = 0;
    for (specs, 0..) |sp, si| {
        sum_idx[si] = -1;
        mm_idx[si] = -1;
        switch (sp.kind) {
            .count_all => {},
            .count => {
                if (sp.col >= 0) {
                    const ci: usize = @intCast(sp.col);
                    if (ci >= t.cols.len) return null;
                    if (t.valid.len > ci and t.valid[ci] != null) return null;
                } else return null;
            },
            .sum, .avg => {
                if (sp.col >= 0) {
                    const ci: usize = @intCast(sp.col);
                    if (ci >= t.cols.len or !t.data[ci].isInt()) return null;
                    if (t.valid.len > ci and t.valid[ci] != null) return null;
                    sum_kind[si] = 0;
                    sum_col[si] = sp.col;
                } else {
                    const lc = lengthCallCol(t, sp.expr) orelse return null;
                    sum_kind[si] = 1;
                    sum_col[si] = @intCast(lc);
                }
                if (ns >= 8) return null;
                sum_idx[si] = @intCast(ns);
                ns += 1;
            },
            .count_distinct => return null,
            .min, .max => {
                if (sp.col < 0) return null;
                const ci: usize = @intCast(sp.col);
                if (ci >= t.cols.len) return null;
                if (t.valid.len > ci and t.valid[ci] != null) return null;
                if (t.data[ci].isInt()) {
                    mm_kind[si] = 1;
                } else if (t.data[ci] == .strs) {
                    if (ci < t.enc.len and t.enc[ci] != null) mm_kind[si] = 2 else mm_kind[si] = 3;
                } else return null;
                mm_col[si] = sp.col;
                mm_desc[si] = if (sp.kind == .max) 1 else 0;
                if (nmm >= 8) return null;
                mm_idx[si] = @intCast(nmm);
                nmm += 1;
            },
        }
    }
    if (sel_q.having == null and sel_q.order_by.len == 0 and sel_q.limit != null and nmm == 0) {
        const k = exprUsize(t, sel_q.limit.?) + (if (sel_q.offset) |o| exprUsize(t, o) else 0);
        if (k > 0 and k <= 1024) {
            if (try fastLimitCandidates(t, alloc, group_keys, kc, specs, sum_idx, sum_kind, sum_col, ns, selection, k)) |sg| return sg;
        }
    }
    // memory gate: hash array + order + records + slots
    const per_row: usize = 8 + 4 + 16 + 8 * ns + 8;
    if (n > (6 << 30) / per_row) return null;
    const T0 = @min(@max(std.Thread.getCpuCount() catch 4, 2), 16);
    var T: usize = 1;
    while (T * 2 <= T0) T *= 2;
    var SH: usize = T;
    // Sample across the selection, avoiding a skewed prefix. Cap concurrent
    // slot storage for high-cardinality keys by processing shards in waves.
    if (kc >= 2 and n >= 2_000_000) {
        var seen = std.StaticBitSet(4096).empty;
        for (0..2048) |i| seen.set(fastKeyHash(group_keys, kc, selection.at(i * n / 2048)) & 4095);
        if (seen.count() > 1024) {
            while (SH < 128 and n / SH > 1_500_000) SH *= 2;
        }
    }
    if (std.c.getenv("ZHDB_AGG_SHARDS")) |v| {
        const nsh = std.fmt.parseInt(usize, std.mem.span(v), 10) catch 0;
        if (nsh >= T and nsh <= 128 and std.math.isPowerOfTwo(nsh)) SH = nsh;
    }
    const ph_on = std.c.getenv("ZHDB_PHASE") != null;
    const ph_start: i128 = nowNs();
    var ph_last: i128 = ph_start;
    const PhMark = struct {
        fn mark(on: bool, last: *i128, name: []const u8) void {
            if (!on) return;
            const now = nowNs();
            std.debug.print("  [phase] {s} {d} us\n", .{ name, @divTrunc(now - last.*, 1000) });
            last.* = now;
        }
    };
    const counts = try alloc.alloc(usize, SH + 1);
    defer alloc.free(counts);
    @memset(counts, 0);
    const lcounts = try alloc.alloc(usize, T * SH);
    defer alloc.free(lcounts);
    @memset(lcounts, 0);
    {
        const HW = struct {
            keys: []const KeySrc,
            kc: usize,
            sel: Sel,
            lc: []usize,
            sh: usize,
            start: usize,
            end: usize,
            fn run(x: *@This()) void {
                const mask = x.sh - 1;
                var local: [256]usize = @splat(0);
                var i = x.start;
                while (i < x.end) : (i += 1) {
                    const ri = x.sel.at(i);
                    const h = fastKeyHash(x.keys, x.kc, ri);
                    local[h & mask] += 1;
                }
                for (0..x.sh) |k| x.lc[k] = local[k];
            }
        };
        const chunk = (n + T - 1) / T;
        var hw: [16]HW = undefined;
        var ht: [16]?std.Thread = undefined;
        for (0..T) |ti| {
            const s0 = ti * chunk;
            const e0 = @min(s0 + chunk, n);
            hw[ti] = .{ .keys = group_keys, .kc = kc, .sel = selection, .lc = lcounts[ti * SH .. (ti + 1) * SH], .sh = SH, .start = s0, .end = e0 };
            ht[ti] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, HW.run, .{&hw[ti]}) catch null;
            if (ht[ti] == null and s0 < e0) hw[ti].run();
        }
        for (0..T) |ti| if (ht[ti]) |th| th.join();
    }
    const pk_on = (kc == 1 or (kc == 2 and group_keys[0].ids != null and group_keys[1].ids != null)) and !offBy("ZHDB_NO_PK", "nopk");
    const want_h32 = !pk_on and !offBy("ZHDB_NO_H32", "noh32");
    var mh32: []u32 = &.{};
    defer if (mh32.len > 0) alloc.free(mh32);
    if (want_h32) mh32 = try alloc.alloc(u32, n);
    PhMark.mark(ph_on, &ph_last, "hist");
    for (0..SH) |b| {
        var c: usize = 0;
        for (0..T) |ti| c += lcounts[ti * SH + b];
        counts[b + 1] = c;
    }
    for (1..SH + 1) |k| counts[k] += counts[k - 1];
    const order = try alloc.alloc(u32, n);
    defer alloc.free(order);
    if (offBy("ZHDB_SERIAL_ORDER", "serialorder")) {
        const cur = try alloc.alloc(usize, SH);
        defer alloc.free(cur);
        @memcpy(cur, counts[0..SH]);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const h = fastKeyHash(group_keys, kc, selection.at(i));
            const b: usize = @intCast(h & (SH - 1));
            if (mh32.len > 0) mh32[cur[b]] = @truncate(h >> 32);
            order[cur[b]] = @intCast(i);
            cur[b] += 1;
        }
    } else {
        const bases = try alloc.alloc(usize, T * SH);
        defer alloc.free(bases);
        for (0..SH) |b| {
            var acc = counts[b];
            for (0..T) |ti| {
                bases[ti * SH + b] = acc;
                acc += lcounts[ti * SH + b];
            }
        }
        const OW = struct {
            keys: []const KeySrc,
            kc: usize,
            sel: Sel,
            order: []u32,
            mh: []u32,
            bases: []const usize,
            sh: usize,
            shards: usize,
            start: usize,
            end: usize,
            ti: usize,
            fn run(x: *@This()) void {
                const mask = x.sh - 1;
                var cur: [128]usize = undefined;
                for (0..x.shards) |b| cur[b] = x.bases[x.ti * x.shards + b];
                var i = x.start;
                while (i < x.end) : (i += 1) {
                    const h = fastKeyHash(x.keys, x.kc, x.sel.at(i));
                    const b: usize = @intCast(h & mask);
                    if (x.mh.len > 0) x.mh[cur[b]] = @truncate(h >> 32);
                    x.order[cur[b]] = @intCast(i);
                    cur[b] += 1;
                }
            }
        };
        const ochunk = (n + T - 1) / T;
        var ow: [16]OW = undefined;
        var ot: [16]?std.Thread = undefined;
        for (0..T) |ti| {
            const s0 = ti * ochunk;
            const e0 = @min(s0 + ochunk, n);
            ow[ti] = .{ .keys = group_keys, .kc = kc, .sel = selection, .order = order, .mh = mh32, .bases = bases, .sh = SH, .shards = SH, .start = s0, .end = e0, .ti = ti };
            ot[ti] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, OW.run, .{&ow[ti]}) catch null;
            if (ot[ti] == null and s0 < e0) ow[ti].run();
        }
        for (0..T) |ti| if (ot[ti]) |th| th.join();
    }
    PhMark.mark(ph_on, &ph_last, "order");
    var ws: [128]FastAggShard = undefined;
    {
        var base: usize = 0;
        while (base < SH) : (base += T) {
            const wend = @min(base + T, SH);
            var ths: [16]?std.Thread = undefined;
            for (base..wend) |si| {
                const lo = counts[si];
                const hi = counts[si + 1];
                ws[si] = .{ .t = t, .keys = group_keys, .kc = kc, .specs = specs, .sum_idx = sum_idx, .sum_kind = sum_kind, .sum_col = sum_col, .ns = ns, .mm_idx = mm_idx, .mm_kind = mm_kind, .mm_col = mm_col, .mm_desc = mm_desc, .nmm = nmm, .rows = order[lo..hi], .sel = selection, .alloc = std.heap.page_allocator, .pk_mode = pk_on, .hs = if (mh32.len > 0) mh32[lo..hi] else &.{} };
                ths[si - base] = std.Thread.spawn(.{ .stack_size = 2 << 20 }, FastAggShard.run, .{&ws[si]}) catch null;
                if (ths[si - base] == null) ws[si].run();
            }
            for (0..wend - base) |k| if (ths[k]) |th| th.join();
        }
    }
    PhMark.mark(ph_on, &ph_last, "agg");
    if (ph_on) std.debug.print("  [phase] total-groups {d}\n", .{blk: {
        var tt: usize = 0;
        for (ws[0..SH]) |w| tt += w.ng;
        break :blk tt;
    }});
    for (ws[0..SH]) |w| if (w.err) |e| return e;
    var total: usize = 0;
    for (ws[0..SH]) |w| total += w.ng;
    var keep_si: ?usize = null;
    var keep_desc = false;
    var keep_k: usize = 0;
    if (sel_q.having == null and sel_q.order_by.len == 1 and sel_q.limit != null) {
        const item = sel_q.order_by[0];
        var oe = item.expr;
        if (oe.* == .column) {
            const name = oe.column;
            for (sel_q.items) |it| {
                if (it.alias) |al| {
                    if (std.ascii.eqlIgnoreCase(al, name)) {
                        oe = it.expr;
                        break;
                    }
                }
            }
        }
        if (std.c.getenv("ZHDB_PROF") != null) std.debug.print("  [orderby] tag={s} call={s} star={} args={d} kind0={s} col0={d}\n", .{ @tagName(oe.*), if (oe.* == .call) oe.call.name else "-", if (oe.* == .call) oe.call.star else false, if (oe.* == .call) oe.call.args.len else 0, if (specs.len > 0) @tagName(specs[0].kind) else "-", if (specs.len > 0) specs[0].col else -9 });
        if (findSpecIndex(specs, t, oe)) |si| {
            const lim = exprUsize(t, sel_q.limit.?);
            const off = if (sel_q.offset) |o| exprUsize(t, o) else 0;
            keep_k = lim + off;
            if (keep_k > total) keep_k = 0;
            if (keep_k > 0 and keep_k <= 512) {
                keep_si = si;
                keep_desc = item.desc;
            }
        }
    }
    if (std.c.getenv("ZHDB_PROF") != null) std.debug.print("  [fastagg] n={d} total={d} T={d} keep_si={?d} keep_k={d} desc={} order_by={d} having={} specs={d}\n", .{ n, total, T, keep_si, keep_k, keep_desc, sel_q.order_by.len, sel_q.having != null, nspec });
    var groups: []Group = &.{};
    var accs: []Acc = &.{};
    if (keep_si) |si| {
        const Keyed = struct { key: f64, ti: u32, gi: u32 };
        var selected = std.ArrayList(Keyed).empty;
        defer selected.deinit(alloc);
        const sp0 = specs[si];
        const qsum: usize = if (sum_idx[si] >= 0) @intCast(sum_idx[si]) else 0;
        const nw: usize = @min(@as(usize, 16), @max(SH, 1));
        const per = (SH + nw - 1) / nw;
        const cand = try alloc.alloc(Keyed, nw * keep_k + 1);
        defer alloc.free(cand);
        const TW = struct {
            ws: []FastAggShard,
            kind: @TypeOf(sp0.kind),
            qsum: usize,
            desc: bool,
            keep_k: usize,
            lo: usize,
            hi: usize,
            out: []Keyed,
            n: usize = 0,
            fn run(x: *@This()) void {
                var len: usize = 0;
                for (x.lo..x.hi) |ti| {
                    const w = &x.ws[ti];
                    for (0..w.ng) |gi| {
                        const cnt = w.out_cnt[gi];
                        var key: f64 = @floatFromInt(cnt);
                        if (x.kind == .sum or x.kind == .avg) {
                            const sm = w.out_sums[gi * w.ns + x.qsum];
                            key = if (x.kind == .avg and cnt > 0) @as(f64, @floatFromInt(sm)) / @as(f64, @floatFromInt(cnt)) else @floatFromInt(sm);
                        }
                        if (len == x.keep_k) {
                            const worst = x.out[x.keep_k - 1].key;
                            const better = if (x.desc) key > worst else key < worst;
                            if (!better) continue;
                            len -= 1;
                        }
                        var at: usize = 0;
                        while (at < len) : (at += 1) {
                            const cur = x.out[at].key;
                            const after = if (x.desc) key > cur else key < cur;
                            if (after) break;
                        }
                        var j: usize = len;
                        while (j > at) : (j -= 1) x.out[j] = x.out[j - 1];
                        x.out[at] = .{ .key = key, .ti = @intCast(ti), .gi = @intCast(gi) };
                        len += 1;
                    }
                }
                x.n = len;
            }
        };
        var tw: [16]TW = undefined;
        var tt: [16]?std.Thread = undefined;
        for (0..nw) |i| {
            const lo = i * per;
            const hi = @min(lo + per, SH);
            tw[i] = .{ .ws = ws[0..SH], .kind = sp0.kind, .qsum = qsum, .desc = keep_desc, .keep_k = keep_k, .lo = lo, .hi = hi, .out = cand[i * keep_k .. (i + 1) * keep_k] };
            tt[i] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, TW.run, .{&tw[i]}) catch null;
            if (tt[i] == null) tw[i].run();
        }
        for (0..nw) |i| if (tt[i]) |th| th.join();
        for (0..nw) |i| {
            for (tw[i].out[0..tw[i].n]) |e| {
                if (selected.items.len == keep_k) {
                    const worst = selected.items[keep_k - 1].key;
                    const better = if (keep_desc) e.key > worst else e.key < worst;
                    if (!better) continue;
                    _ = selected.pop();
                }
                var at: usize = 0;
                while (at < selected.items.len) : (at += 1) {
                    const cur = selected.items[at].key;
                    const after = if (keep_desc) e.key > cur else e.key < cur;
                    if (after) break;
                }
                try selected.insert(alloc, at, e);
            }
        }
        groups = try alloc.alloc(Group, selected.items.len);
        errdefer alloc.free(groups);
        accs = try alloc.alloc(Acc, selected.items.len * nspec);
        errdefer alloc.free(accs);
        for (selected.items, 0..) |it, pos| {
            const w = &ws[it.ti];
            groups[pos] = .{ .first = w.out_first[it.gi], .acc_off = pos * nspec };
            for (specs, 0..) |sp, s2| {
                var acc = Acc{};
                switch (sp.kind) {
                    .count_all, .count => acc.n = w.out_cnt[it.gi],
                    .sum, .avg => {
                        const q: usize = @intCast(sum_idx[s2]);
                        acc.isum = w.out_sums[it.gi * w.ns + q];
                        acc.n = w.out_cnt[it.gi];
                    },
                    .min, .max => {
                        const q: usize = @intCast(mm_idx[s2]);
                        const k = it.gi * nmm + q;
                        if (w.out_mh[k] != 0) {
                            const col: usize = @intCast(mm_col[s2]);
                            if (mm_kind[s2] == 1) {
                                acc.best = .{ .int = w.out_mi[k] };
                            } else if (mm_kind[s2] == 2) {
                                const sd = t.data[col].strs;
                                const id: usize = w.out_mu[k];
                                acc.best = .{ .text = sd.bytes[sd.offsets[id]..sd.offsets[id + 1]] };
                            } else {
                                acc.best = .{ .text = t.data[col].strs.at(w.out_mu[k]) };
                            }
                            acc.has_best = true;
                        }
                    },
                    .count_distinct => {},
                }
                accs[pos * nspec + s2] = acc;
            }
        }
    } else {
        var use_total: usize = total;
        if (min_cnt > 0) {
            var sv: usize = 0;
            for (ws[0..SH]) |*w| {
                for (0..w.ng) |gi| {
                    if (w.out_cnt[gi] >= min_cnt) sv += 1;
                }
            }
            use_total = sv;
        }
        groups = try alloc.alloc(Group, use_total);
        errdefer alloc.free(groups);
        accs = try alloc.alloc(Acc, use_total * nspec);
        errdefer alloc.free(accs);
        var pos: usize = 0;
        for (ws[0..SH]) |*w| {
            for (0..w.ng) |gi| {
                if (min_cnt > 0 and w.out_cnt[gi] < min_cnt) continue;
                groups[pos] = .{ .first = w.out_first[gi], .acc_off = pos * nspec };
                for (specs, 0..) |sp, si| {
                    var acc = Acc{};
                    switch (sp.kind) {
                        .count_all, .count => acc.n = w.out_cnt[gi],
                        .sum, .avg => {
                            const q: usize = @intCast(sum_idx[si]);
                            acc.isum = w.out_sums[gi * w.ns + q];
                            acc.n = w.out_cnt[gi];
                        },
                        .min, .max => {
                            const q: usize = @intCast(mm_idx[si]);
                            const k = gi * nmm + q;
                            if (w.out_mh[k] != 0) {
                                const col: usize = @intCast(mm_col[si]);
                                if (mm_kind[si] == 1) {
                                    acc.best = .{ .int = w.out_mi[k] };
                                } else if (mm_kind[si] == 2) {
                                    const sd = t.data[col].strs;
                                    const id: usize = w.out_mu[k];
                                    acc.best = .{ .text = sd.bytes[sd.offsets[id]..sd.offsets[id + 1]] };
                                } else {
                                    acc.best = .{ .text = t.data[col].strs.at(w.out_mu[k]) };
                                }
                                acc.has_best = true;
                            }
                        },
                        .count_distinct => {},
                    }
                    accs[pos * nspec + si] = acc;
                }
                pos += 1;
            }
        }
    }
    for (ws[0..SH]) |*w| {
        if (w.out_first.len > 0) std.heap.page_allocator.free(w.out_first);
        if (w.out_cnt.len > 0) std.heap.page_allocator.free(w.out_cnt);
        if (w.out_sums.len > 0) std.heap.page_allocator.free(w.out_sums);
        if (w.out_mi.len > 0) std.heap.page_allocator.free(w.out_mi);
        if (w.out_mu.len > 0) std.heap.page_allocator.free(w.out_mu);
        if (w.out_mh.len > 0) std.heap.page_allocator.free(w.out_mh);
    }
    PhMark.mark(ph_on, &ph_last, "merge");
    if (ph_on) std.debug.print("  [phase] total {d} us\n", .{@divTrunc(nowNs() - ph_start, 1000)});
    return .{ .groups = groups, .accs = accs };
}

fn jitGroupAgg(t: *Table, alloc: std.mem.Allocator, group_keys: []const KeySrc, group_cols: []const u32, specs: []const AggSpec, rows_sel: Sel, sel_q: *sql.Select, s: *Scratch) !?ShardedGroups {
if (group_keys.len < 1 or group_keys.len > 3 or group_cols.len != group_keys.len) return null; for (group_cols, 0..) |gc, ki| { if (gc == no_col) { if (group_keys[ki].raw == null) return null; continue;
} if (t.valid.len > gc and t.valid[gc] != null) return null; switch (t.data[gc]) { .ints, .ints8, .ints16, .ints32 => {}, .strs => if (t.enc[gc] == null) return null, else => return null,
} } const n = rows_sel.len(); if (n < 16) return null; profReset(); var kinds = std.ArrayList(jit.GroupSpec).empty; defer kinds.deinit(alloc); var sum_src = std.ArrayList([*]const i64).empty; defer sum_src.deinit(alloc);
var sum_views: [3]?Data = .{ null, null, null }; var derived_len = std.ArrayList([]i64).empty; defer derived_len.deinit(alloc); const map = try alloc.alloc(i32, specs.len); var avg_count: ?usize = null;
for (specs, 0..) |sp, si| { map[si] = -1; switch (sp.kind) { .count_all => { map[si] = @intCast(kinds.items.len); try kinds.append(alloc, .count_all); }, .count => { map[si] = @intCast(kinds.items.len); try kinds.append(alloc, .count_all);
}, .sum, .avg => { if (sp.col < 0) { const strcol = lengthCallCol(t, sp.expr) orelse return null; const lenarr = try alloc.alloc(i64, t.nrows); for (0..t.nrows) |ri| lenarr[ri] = @intCast(t.data[strcol].strs.at(ri).len);
if (kinds.items.len >= 3) return null; const ptr_idx: u8 = @intCast(sum_src.items.len); map[si] = @intCast(kinds.items.len); try kinds.append(alloc, .{ .sum = .{ .ptr = ptr_idx, .width = 8 } });
try sum_src.append(alloc, lenarr.ptr); try derived_len.append(alloc, lenarr); sum_views[ptr_idx] = .{ .ints = lenarr }; continue; } if (!t.data[@intCast(sp.col)].isInt()) return null;
if (kinds.items.len >= 3) return null; const ptr_idx: u8 = @intCast(sum_src.items.len); map[si] = @intCast(kinds.items.len); const sum_data = t.data[@intCast(sp.col)]; const width: u8 = switch (sum_data) {
.ints8 => 1, .ints16 => 2, .ints32 => 4, else => 8, }; const sptr: [*]const i64 = switch (sum_data) { .ints => |a| a.ptr, .ints8 => |a| @ptrFromInt(@intFromPtr(a.ptr)), .ints16 => |a| @ptrFromInt(@intFromPtr(a.ptr)),
.ints32 => |a| @ptrFromInt(@intFromPtr(a.ptr)), else => unreachable, }; try kinds.append(alloc, .{ .sum = .{ .ptr = ptr_idx, .width = width } }); try sum_src.append(alloc, sptr); sum_views[ptr_idx] = sum_data;
}, .count_distinct, .min, .max => return null, } } for (specs, 0..) |sp, si| { _ = si; if (sp.kind == .avg) { var have = false; for (specs) |o| if (o.kind == .count_all or o.kind == .count) {
have = true; }; if (!have) { if (kinds.items.len >= 3) return null; avg_count = kinds.items.len; try kinds.append(alloc, .count_all); } } } const kc: usize = group_cols.len; if (kc > 3) return null;
var has_expr_key = false; for (group_cols) |gc| { if (gc == no_col) has_expr_key = true; }
const keys_owned = try alloc.alloc(KeySrc, group_keys.len); @memcpy(keys_owned, group_keys);
for (keys_owned) |*kk| { if (kk.ids == null and kk.raw == null) { if (kk.narrow) |nd| { const arr = try alloc.alloc(i64, t.nrows); var ri: usize = 0;
while (ri < t.nrows) : (ri += 1) arr[ri] = nd.intAt(ri); kk.raw = arr.ptr; } } }
const lkeys = keys_owned; const T: usize = 16; const k0 = lkeys[0]; if (k0.ids == null and k0.raw == null and k0.narrow == null) return null;
const k1 = if (kc > 1) lkeys[1] else k0; if (kc > 1 and k1.ids == null and k1.raw == null and k1.narrow == null) return null; const k2 = if (kc > 2) lkeys[2] else k0; if (kc > 2 and k2.ids == null and k2.raw == null and k2.narrow == null) return null;
const all_raw = k0.raw != null and (kc < 2 or k1.raw != null) and (kc < 3 or k2.raw != null); const all_ids = k0.ids != null and (kc < 2 or k1.ids != null) and (kc < 3 or k2.ids != null);
const collapse = kc == 2 and all_ids and std.c.getenv("ZHDB_NO_COLLAPSE") == null; const pack_hi_skewed = collapse and maxIdCount(t, group_cols[0]) >= maxIdCount(t, group_cols[1]);
const eff_kc: usize = if (collapse) 1 else kc; var dummy_key: i64 = 0; const dummy_ptr: [*]const i64 = @ptrCast(&dummy_key); var sums: [3][*]const i64 = .{ k0.raw orelse dummy_ptr, k0.raw orelse dummy_ptr, k0.raw orelse dummy_ptr };
for (sum_src.items, 0..) |ptr, idx| { if (idx < 3) sums[idx] = ptr; } const low_card = blk: { for (lkeys) |k| { if (k.ids == null) break :blk false; if (k.ids.?.len > 65_536) break :blk false;
} break :blk true; }; const rescan = rows_sel.list == null and low_card and (all_raw or all_ids) and !collapse; const key32_live = rescan and all_ids and std.c.getenv("ZHDB_NO_KEY32") == null;
if (!rescan) { for (kinds.items) |*k| switch (k.*) { .sum => |*ss| ss.width = 8, else => {}, }; } const exe = try jit.compileGroupAggCached(@intCast(eff_kc), kinds.items, key32_live);
const f = exe.as(*const fn (*jit.GroupCtx) callconv(.c) u64); const P: usize = blk: { if (std.c.getenv("ZHDB_GP")) |v| { const gpn = std.fmt.parseInt(usize, std.mem.span(v), 10) catch 64;
if (gpn >= 1 and gpn <= 64 and std.math.isPowerOfTwo(gpn)) break :blk gpn; } break :blk 64; }; const nb: usize = if (rescan) T else P; const counts = try alloc.alloc(usize, nb + 1); defer alloc.free(counts);
@memset(counts, 0); var offs: [64]usize = @splat(0); var sizes: [64]usize = @splat(0); var order: []u32 = &.{}; var ga_all: []i64 = &.{}; var gb_all: []i64 = &.{}; var gc_all: []i64 = &.{};
var gs_all: [3][]i64 = .{ &.{}, &.{}, &.{} }; var own: [7]bool = @splat(false); defer { if (own[0]) alloc.free(order); if (own[1]) alloc.free(ga_all); if (own[2]) alloc.free(gb_all); if (own[3]) alloc.free(gc_all);
for (0..3) |q| if (own[4 + q]) alloc.free(gs_all[q]); } if (!rescan) { const nsums2: usize = sum_src.items.len; var single = false; { const capb = n / nb + n / (nb * 4) + 64; const total_cap = capb * nb;
const so = s.alloc(u32, total_cap); const sa = s.alloc(i64, total_cap); const sb = if (kc > 1 and !collapse) s.alloc(i64, total_cap) else sa; const sc = if (kc > 2) s.alloc(i64, total_cap) else sa;
var sg: [3][]i64 = .{ sa orelse &.{}, sa orelse &.{}, sa orelse &.{} }; var sg_ok = true; for (0..nsums2) |q| { if (s.alloc(i64, total_cap)) |sl| { sg[q] = sl; } else { sg_ok = false;
} } if (so != null and sa != null and sb != null and sc != null and sg_ok) { const mix1 = struct { fn mix2(x: i64) u64 { const cc: u64 = 0x9E3779B97F4A7C15; const h = @as(u64, @bitCast(x)) *% cc; return h ^ (h >> 29);
} }.mix2; var cur: [64]usize = @splat(0); var overflow = false; var pi: usize = 0; while (pi < n) : (pi += 1) { const ri = rows_sel.at(pi); const ka: i64 = if (collapse) blk: { const ia: i64 = k0.ids.?[ri];
const ib: i64 = k1.ids.?[ri]; break :blk if (pack_hi_skewed) (ia << 32) | ib else (ib << 32) | ia; } else k0.at(ri); var h = mix1(ka); if (kc > 1 and !collapse) h ^= mix1(k1.at(ri));
if (kc > 2) h ^= mix1(k2.at(ri)); const b: usize = @intCast(h & (nb - 1)); if (cur[b] == capb) { overflow = true; break; } const pos = b * capb + cur[b]; so.?[pos] = ri; sa.?[pos] = ka; if (kc > 1 and !collapse) sb.?[pos] = k1.at(ri);
if (kc > 2) sc.?[pos] = k2.at(ri); if (nsums2 > 0) sg[0][pos] = if (sum_views[0]) |v| v.intAt(ri) else 0; if (nsums2 > 1) sg[1][pos] = if (sum_views[1]) |v| v.intAt(ri) else 0; if (nsums2 > 2) sg[2][pos] = if (sum_views[2]) |v| v.intAt(ri) else 0;
cur[b] += 1; } if (overflow and std.c.getenv("ZHDB_PROF") != null) std.debug.print("  [prof] single-pass OVERFLOW -> two-pass\n", .{}); if (!overflow) { single = true; order = so.?;
ga_all = sa.?; gb_all = sb.?; gc_all = sc.?; gs_all = sg; for (0..nb) |ti| { offs[ti] = ti * capb; sizes[ti] = cur[ti]; } } } } if (!single) { const bkt_reuse = s.alloc(u8, n); const bkt = bkt_reuse orelse try alloc.alloc(u8, n);
defer if (bkt_reuse == null) alloc.free(bkt); { const HW = struct { a: KeySrc, b: KeySrc, c: KeySrc, kc: usize, sel: Sel, counts: []usize, nb: usize, bkt: []u8, start: usize, end: usize,
fn run(self: *@This()) void { const m = struct { fn mix1(x: i64) u64 { const cc: u64 = 0x9E3779B97F4A7C15; const h = @as(u64, @bitCast(x)) *% cc; return h ^ (h >> 29); } }.mix1; var local: [64]usize = @splat(0);
const mask = self.nb - 1; var i = self.start; while (i < self.end) : (i += 1) { const ri = self.sel.at(i); var h = m(self.a.at(ri)); if (self.kc > 1) h ^= m(self.b.at(ri)); if (self.kc > 2) h ^= m(self.c.at(ri)); _ = &h;
const b = @as(usize, @intCast(h & mask)); local[b] += 1; self.bkt[i] = @intCast(b); } for (0..self.nb) |k| self.counts[k] += local[k]; } }; const nthreads = @min(@max(std.Thread.getCpuCount() catch 4, 2), 16);
const chunk = (n + nthreads - 1) / nthreads; var hw: [16]HW = undefined; var ht: [16]?std.Thread = undefined; for (0..nthreads) |i| { const s0 = i * chunk; const e0 = @min(s0 + chunk, n);
hw[i] = .{ .a = k0, .b = k1, .c = k2, .kc = kc, .sel = rows_sel, .counts = counts[1..], .nb = nb, .bkt = bkt, .start = s0, .end = e0 }; ht[i] = null; if (s0 < e0) ht[i] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, HW.run, .{&hw[i]}) catch null;
if (ht[i] == null and s0 < e0) hw[i].run(); } for (0..nthreads) |i| if (ht[i]) |th| th.join(); } for (1..nb + 1) |i| counts[i] += counts[i - 1]; for (0..nb) |ti| { offs[ti] = counts[ti]; sizes[ti] = counts[ti + 1] - counts[ti];
} order = try alloc.alloc(u32, n); own[0] = true; const ga_reuse = s.alloc(i64, n); ga_all = ga_reuse orelse blk: { own[1] = true; break :blk try alloc.alloc(i64, n); }; if (kc > 1 and !collapse) {
const r = s.alloc(i64, n); gb_all = r orelse blk: { own[2] = true; break :blk try alloc.alloc(i64, n); }; } else gb_all = ga_all; if (kc > 2) { const r = s.alloc(i64, n); gc_all = r orelse blk: {
own[3] = true; break :blk try alloc.alloc(i64, n); }; } else gc_all = ga_all; for (0..3) |q| gs_all[q] = ga_all; for (0..nsums2) |q| { const r = s.alloc(i64, n); if (r) |sl| { gs_all[q] = sl;
} else { gs_all[q] = try alloc.alloc(i64, n); own[4 + q] = true; } } { const mix1 = struct { fn mix2(x: i64) u64 { const cc: u64 = 0x9E3779B97F4A7C15; const h = @as(u64, @bitCast(x)) *% cc; return h ^ (h >> 29);
} }.mix2; _ = mix1; const cursor = try alloc.alloc(usize, nb); defer alloc.free(cursor); @memcpy(cursor, counts[0..nb]); var pi: usize = 0; while (pi < n) : (pi += 1) { const ri = rows_sel.at(pi);
const b: usize = bkt[pi]; const pos = cursor[b]; order[pos] = ri; ga_all[pos] = if (collapse) blk: { const ia: i64 = k0.ids.?[ri]; const ib: i64 = k1.ids.?[ri]; break :blk if (pack_hi_skewed) (ia << 32) | ib else (ib << 32) | ia;
} else k0.at(ri); if (kc > 1 and !collapse) gb_all[pos] = k1.at(ri); if (kc > 2) gc_all[pos] = k2.at(ri); if (nsums2 > 0) gs_all[0][pos] = if (sum_views[0]) |v| v.intAt(ri) else 0; if (nsums2 > 1) gs_all[1][pos] = if (sum_views[1]) |v| v.intAt(ri) else 0;
if (nsums2 > 2) gs_all[2][pos] = if (sum_views[2]) |v| v.intAt(ri) else 0; cursor[b] += 1; } } } } prof("hash+partition"); const nsums: usize = sum_src.items.len; _ = &nsums; const Worker = struct { ctx: jit.GroupCtx,
ng: u64 = 0, }; var workers: [64]Worker = undefined; var slots_t: [64][]u32 = undefined; const rstride: usize = if (kinds.items.len == 1) 2 else 4; var recs_t: [64][]i64 = undefined;
var rows_t: [64][]u32 = undefined; const rescan_cap = n / T + n / (T * 4) + 64; for (0..nb) |ti| { const cnt = if (rescan) rescan_cap else sizes[ti]; rows_t[ti] = if (rescan) order[0..0] else order[offs[ti] .. offs[ti] + cnt];
var cap: usize = 16; while (cap < cnt * 2 + 16) cap <<= 1; slots_t[ti] = try alloc.alloc(u32, cap); @memset(slots_t[ti], 0); recs_t[ti] = try alloc.alloc(i64, (cnt + 1) * rstride); @memset(recs_t[ti], 0);
workers[ti] = .{ .ctx = if (rescan) .{ .a = if (k0.ids) |v| @ptrFromInt(@intFromPtr(v.ptr)) else k0.raw.?, .b = if (k1.ids) |v| @ptrFromInt(@intFromPtr(v.ptr)) else k1.raw.?, .c = if (k2.ids) |v| @ptrFromInt(@intFromPtr(v.ptr)) else k2.raw.?,
.n = t.nrows, .slots = slots_t[ti].ptr, .mask = cap - 1, .firsts = @ptrCast(recs_t[ti].ptr), .acc0 = @constCast(k0.raw orelse dummy_ptr), .acc1 = @constCast(k0.raw orelse dummy_ptr),
.acc2 = @constCast(k0.raw orelse dummy_ptr), .sum0 = sums[0], .sum1 = sums[1], .sum2 = sums[2], .ng = undefined, .shard_mask = T - 1, .shard_id = ti, } else .{ .a = ga_all.ptr + offs[ti],
.b = gb_all.ptr + offs[ti], .c = gc_all.ptr + offs[ti], .n = cnt, .slots = slots_t[ti].ptr, .mask = cap - 1, .firsts = @ptrCast(recs_t[ti].ptr), .acc0 = @constCast(ga_all.ptr), .acc1 = @constCast(ga_all.ptr),
.acc2 = @constCast(ga_all.ptr), .sum0 = gs_all[0].ptr + offs[ti], .sum1 = gs_all[1].ptr + offs[ti], .sum2 = gs_all[2].ptr + offs[ti], .ng = undefined, .shard_mask = 0, .shard_id = 0,
}, }; workers[ti].ctx.ng = &workers[ti].ng; } const Runner = struct { f: *const fn (*jit.GroupCtx) callconv(.c) u64, ws: []Worker, start: usize, stride: usize, fn run(self: *@This()) void {
var p = self.start; while (p < self.ws.len) : (p += self.stride) { const w = &self.ws[p]; w.ng = if (w.ctx.n == 0) 0 else self.f(&w.ctx); } } }; var runners: [T]Runner = undefined;
var threads: [T]?std.Thread = undefined; for (0..T) |ti| { runners[ti] = .{ .f = f, .ws = workers[0..nb], .start = ti, .stride = T }; threads[ti] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, Runner.run, .{&runners[ti]}) catch null;
if (threads[ti] == null) runners[ti].run(); } for (0..T) |ti| if (threads[ti]) |th| th.join(); { var counted: ?usize = null; for (specs, 0..) |sp, si| { if (sp.kind == .count_all or sp.kind == .count) {
counted = si; break; } } if (counted) |si| { const ui: usize = @intCast(map[si]); var total: i64 = 0; for (0..nb) |ti| { const cnt: usize = @intCast(workers[ti].ng); const recs = recs_t[ti];
for (0..cnt) |gi| total += recs[gi * rstride + 1 + ui]; } if (total != @as(i64, @intCast(n))) { if (std.c.getenv("ZHDB_PROF") != null) std.debug.print("  [prof] jitGroupAgg integrity FAIL total={d} n={d}\n", .{ total, n });
return null; } } } var keep_specs: ?usize = null; var keep_desc = false; var keep_k: usize = 0; if (sel_q.order_by.len == 1 and sel_q.limit != null) { const item = sel_q.order_by[0];
var order_expr = item.expr; if (order_expr.* == .column) { const name = order_expr.column; for (sel_q.items) |it| { if (it.alias) |al| { if (std.ascii.eqlIgnoreCase(al, name)) { order_expr = it.expr; break;
} } } } if (findSpecIndex(specs, t, order_expr)) |si| { const lim = exprUsize(t, sel_q.limit.?); const off = if (sel_q.offset) |o| exprUsize(t, o) else 0; keep_specs = si; keep_desc = item.desc; keep_k = lim + off;
} } const Keyed = struct { key: f64, ti: usize, gi: usize }; var selected = std.ArrayList(Keyed).empty; defer selected.deinit(alloc); prof("gather+kernel"); var total_groups: usize = 0;
for (0..nb) |ti| total_groups += @intCast(workers[ti].ng); prof("group-count"); if (keep_specs != null) { if (keep_k > total_groups) keep_k = 0; if (keep_k > 512) keep_specs = null;
} if (keep_specs != null and keep_k == 0) { total_groups = 0; prof("topk-scan"); } else if (keep_specs) |si| { const ui: usize = @intCast(map[si]); const sp = specs[si]; const cidx: ?usize = if (sp.kind == .avg) (avg_count orelse blk: {
for (specs, 0..) |o, oi| { if (o.kind == .count_all or o.kind == .count) break :blk @as(usize, @intCast(map[oi])); } break :blk ui; }) else null; for (0..nb) |ti| { const cnt: usize = @intCast(workers[ti].ng);
const recs = recs_t[ti]; for (0..cnt) |gi| { const raw = recs[gi * rstride + 1 + ui]; var key: f64 = @floatFromInt(raw); if (cidx) |ci| { const gc = recs[gi * rstride + 1 + ci]; if (gc > 0) key = @as(f64, @floatFromInt(raw)) / @as(f64, @floatFromInt(gc));
} if (selected.items.len == keep_k) { const worst = selected.items[keep_k - 1].key; const better = if (keep_desc) key > worst else key < worst; if (!better) continue; _ = selected.pop();
} var at: usize = 0; while (at < selected.items.len) : (at += 1) { const cur = selected.items[at].key; const after = if (keep_desc) key > cur else key < cur; if (after) break; } try selected.insert(alloc, at, .{ .key = key, .ti = ti, .gi = gi });
} } total_groups = selected.items.len; prof("topk-scan"); } var out_cap: ?usize = null; if (keep_specs == null and sel_q.order_by.len == 0 and sel_q.having == null and sel_q.limit != null) {
const off = if (sel_q.offset) |o| exprUsize(t, o) else 0; out_cap = exprUsize(t, sel_q.limit.?) + off; total_groups = @min(total_groups, out_cap.?); } const g = try alloc.alloc(Group, total_groups);
const accs = try alloc.alloc(Acc, total_groups * specs.len); var pos: usize = 0; var scan_ti: usize = 0; while (scan_ti < nb) : (scan_ti += 1) { const cnt: usize = if (keep_specs != null) blk: {
var c: usize = 0; for (selected.items) |it| if (it.ti == scan_ti) { c += 1; }; break :blk c; } else @intCast(workers[scan_ti].ng); var col: usize = 0; const take = if (out_cap) |cap| @min(cnt, cap - pos) else cnt;
while (col < take) : (col += 1) { const gi: usize = if (keep_specs != null) blk: { var idx: usize = 0; var found: usize = 0; for (selected.items) |it| { if (it.ti == scan_ti) { if (idx == col) break :blk it.gi; idx += 1;
} _ = &found; } break :blk 0; } else col; const local: usize = @intCast(recs_t[scan_ti][gi * rstride]); const grow: u32 = if (rescan) @intCast(local) else rows_t[scan_ti][local]; g[pos] = .{ .first = grow, .acc_off = pos * specs.len };
for (specs, 0..) |sp, si2| { const ui: usize = @intCast(map[si2]); var acc = Acc{}; if (sp.kind == .sum) { acc.isum = recs_t[scan_ti][gi * rstride + 1 + ui]; acc.n = 1; } else if (sp.kind == .avg) {
acc.isum = recs_t[scan_ti][gi * rstride + 1 + ui]; const ci = avg_count orelse blk: { for (specs, 0..) |o, oi| { if (o.kind == .count_all or o.kind == .count) break :blk @as(usize, @intCast(map[oi]));
} break :blk ui; }; acc.n = recs_t[scan_ti][gi * rstride + 1 + ci]; } else { acc.n = recs_t[scan_ti][gi * rstride + 1 + ui]; } accs[pos * specs.len + si2] = acc; } pos += 1; } } {
var total: i64 = 0; for (0..total_groups) |gi| { for (specs, 0..) |sp, si| { if (sp.kind == .count_all or sp.kind == .count) total += accs[gi * specs.len + si].n; } } if (keep_specs == null and out_cap == null and specs.len > 0 and total != 0 and
total != @as(i64, @intCast(n))) return null; } if (std.c.getenv("ZHDB_VERIFY") != null and total_groups > 0 and !has_expr_key) { var csi: ?usize = null; for (specs, 0..) |sp, si| {
if (sp.kind == .count_all or sp.kind == .count) { csi = si; break; } } if (csi) |ci| { const rep = g[0].first; var tally: i64 = 0; var vi: usize = 0; while (vi < rows_sel.len()) : (vi += 1) {
const ri = rows_sel.at(vi); var same = true; for (group_cols) |gc| { const a = cellValue(t, gc, rep); const b = cellValue(t, gc, ri); if (Value.order(a, b) != .eq) { same = false; break;
} } if (same) tally += 1; } const want = accs[ci].n; std.debug.print("[verify] top group: emitted={d} actual={d} gcols={d}{s}\n", .{ want, tally, group_cols.len, if (tally == want) "" else "  <<< MISMATCH" });
} } return .{ .groups = g, .accs = accs }; } const ShardedGroups = struct { groups: []Group, accs: []Acc, fn deinit(self: *ShardedGroups, alloc: std.mem.Allocator) void { alloc.free(self.groups); alloc.free(self.accs);
} }; fn denseShardedAggregate( t: *Table, alloc: std.mem.Allocator, specs: []const AggSpec, ci: u32, selection: Sel, ) !ShardedGroups { const enc = t.enc[ci].?; const ndv = enc.first.len;
const ids = enc.ids; var nthreads = @min(@max(std.Thread.getCpuCount() catch 4, 2), 16); while (nthreads > 2 and @as(u64, nthreads) * ndv * 4 > 512 * 1024 * 1024) nthreads -= 1; const n = selection.len();
var counts = try alloc.alloc(usize, nthreads + 1); defer alloc.free(counts); @memset(counts, 0); for (0..n) |i| counts[(ids[selection.at(i)] & @as(u32, @intCast(nthreads - 1))) + 1] += 1;
var i: usize = 0; while (i < nthreads) : (i += 1) counts[i + 1] += counts[i]; const order = try alloc.alloc(u32, n); defer alloc.free(order); var cursor = try alloc.alloc(usize, nthreads); defer alloc.free(cursor);
@memcpy(cursor, counts[0..nthreads]); for (0..n) |k| { const ri = selection.at(k); const b = ids[ri] & @as(u32, @intCast(nthreads - 1)); order[cursor[b]] = ri; cursor[b] += 1; } var lens: [16]?[]i64 = @splat(null);
var lens_ci: [16]usize = @splat(0); for (specs, 0..) |sp, si| { if (si >= lens.len) break; if (sp.kind != .sum and sp.kind != .avg) continue; if (sp.col >= 0) continue; const e = sp.expr orelse continue; if (e.* != .call) continue;
const c = e.call; if (c.args.len != 1 or !std.ascii.eqlIgnoreCase(c.name, "length")) continue; const lci = colIndex(t, c.args[0]) orelse continue; if (lci >= t.data.len or t.data[lci] != .strs) continue;
const se = t.enc[lci] orelse continue; const arr = try alloc.alloc(i64, se.first.len); for (se.first, 0..) |row, id| arr[id] = @intCast(t.data[lci].strs.at(row).len); lens[si] = arr; lens_ci[si] = lci;
} const Worker = struct { t: *Table, specs: []const AggSpec, ids: []const u32, rows: []const u32, ndv: usize, lens: *const [16]?[]i64, lens_ci: *const [16]usize, alloc: std.mem.Allocator,
query_alloc: std.mem.Allocator, groups: std.ArrayList(Group) = .empty, accs: std.ArrayList(Acc) = .empty, okay: bool = true, fn run(self: *@This()) void { const gmap = self.alloc.alloc(i32, self.ndv) catch {
self.okay = false; return; }; @memset(gmap, -1); for (self.rows) |ri| { const id = self.ids[ri]; var gi = gmap[id]; if (gi < 0) { gi = @intCast(self.groups.items.len); gmap[id] = gi;
const off = self.accs.items.len; self.accs.resize(self.alloc, off + self.specs.len) catch { self.okay = false; return; }; for (self.accs.items[off .. off + self.specs.len]) |*a| a.* = .{};
self.groups.append(self.alloc, .{ .first = ri, .acc_off = off }) catch { self.okay = false; return; }; } const off = self.groups.items[@intCast(gi)].acc_off; const gaccs = self.accs.items[off .. off + self.specs.len];
for (self.specs, 0..) |spec, si| { if (si < self.lens.len) { if (self.lens[si]) |arr| { const lci = self.lens_ci[si]; const acc = &gaccs[si]; acc.isum += arr[self.t.enc[lci].?.ids[ri]] + spec.offset;
acc.n += 1; continue; } } accUpdate(&gaccs[si], spec, self.t, ri, self.query_alloc) catch { self.okay = false; return; }; } } } }; var workers = try alloc.alloc(Worker, nthreads); defer alloc.free(workers);
var arenas = try alloc.alloc(std.heap.ArenaAllocator, nthreads); defer alloc.free(arenas); var threads = try alloc.alloc(?std.Thread, nthreads); defer alloc.free(threads); for (0..nthreads) |ti| {
arenas[ti] = std.heap.ArenaAllocator.init(std.heap.page_allocator); workers[ti] = .{ .t = t, .specs = specs, .ids = ids, .rows = order[counts[ti]..counts[ti + 1]], .ndv = ndv, .lens = &lens,
.lens_ci = &lens_ci, .alloc = arenas[ti].allocator(), .query_alloc = alloc, }; threads[ti] = null; threads[ti] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, Worker.run, .{&workers[ti]}) catch null;
if (threads[ti] == null and counts[ti] < counts[ti + 1]) Worker.run(&workers[ti]); } for (0..nthreads) |ti| if (threads[ti]) |th| th.join(); var total_groups: usize = 0; for (workers) |*w| {
if (w.okay) total_groups += w.groups.items.len; } const groups = try alloc.alloc(Group, total_groups); const accs = try alloc.alloc(Acc, total_groups * specs.len); var gpos: usize = 0;
for (workers) |*w| { if (!w.okay) continue; for (w.groups.items) |g| { const newoff = gpos * specs.len; @memcpy(accs[newoff .. newoff + specs.len], w.accs.items[g.acc_off .. g.acc_off + specs.len]);
groups[gpos] = .{ .first = g.first, .acc_off = newoff }; gpos += 1; } } for (0..nthreads) |ti| { workers[ti].groups.deinit(arenas[ti].allocator()); workers[ti].accs.deinit(arenas[ti].allocator()); arenas[ti].deinit();
} return .{ .groups = groups, .accs = accs }; } fn shardedAggregate( t: *Table, alloc: std.mem.Allocator, specs: []const AggSpec, group_cols: []const u32, selection: Sel, ) !ShardedGroups {
const nthreads = @min(@max(std.Thread.getCpuCount() catch 4, 2), 16); const hashes = try alloc.alloc(u32, selection.len()); defer alloc.free(hashes); const ht = GroupTable.initEmpty(t, alloc, @constCast(group_cols));
for (0..selection.len()) |i| hashes[i] = @truncate(ht.hashRow(selection.at(i))); var counts = try alloc.alloc(usize, nthreads + 1); defer alloc.free(counts); @memset(counts, 0); for (hashes) |h| counts[(@as(usize, h) & (nthreads - 1)) + 1] += 1;
var i: usize = 0; while (i < nthreads) : (i += 1) counts[i + 1] += counts[i]; const order = try alloc.alloc(u32, selection.len()); defer alloc.free(order); var cursor = try alloc.alloc(usize, nthreads); defer alloc.free(cursor);
@memcpy(cursor, counts[0..nthreads]); for (0..selection.len()) |ri_i| { const ri = selection.at(ri_i); const b = @as(usize, hashes[ri_i]) & (nthreads - 1); order[cursor[b]] = ri; cursor[b] += 1;
} var cap_hint: usize = 1024; { const sample = @min(selection.len(), 8192); var seen = std.AutoHashMap(u32, void).init(alloc); defer seen.deinit(); var si: usize = 0; while (si < sample) : (si += 1) seen.put(hashes[si], {}) catch {
si = sample; }; if (si == sample and seen.count() < sample) cap_hint = @max(64, seen.count() * 4 + 64); } const Worker = struct { t: *Table, specs: []const AggSpec, group_cols: []const u32,
rows: []const u32, cap_hint: usize, alloc: std.mem.Allocator, query_alloc: std.mem.Allocator, table: ?GroupTable = null, err: bool = false, fn run(self: *@This()) void { var gt = GroupTable.init(self.t, self.alloc, @constCast(self.group_cols), self.cap_hint) catch {
self.err = true; return; }; for (self.rows) |ri| { const h = gt.hashRow(ri); const gidx = gt.findOrPutHashed(ri, h, self.specs) catch { self.err = true; return; }; const off = gt.groups.items[gidx].acc_off;
const gaccs = gt.accs.items[off .. off + self.specs.len]; for (self.specs, 0..) |spec, si| accUpdate(&gaccs[si], spec, self.t, ri, self.query_alloc) catch { self.err = true; return;
}; } self.table = gt; } }; var workers = try alloc.alloc(Worker, nthreads); defer alloc.free(workers); var arenas = try alloc.alloc(std.heap.ArenaAllocator, nthreads); defer alloc.free(arenas);
var threads = try alloc.alloc(?std.Thread, nthreads); defer alloc.free(threads); for (0..nthreads) |ti| { arenas[ti] = std.heap.ArenaAllocator.init(std.heap.page_allocator); workers[ti] = .{
.t = t, .specs = specs, .group_cols = group_cols, .rows = order[counts[ti]..counts[ti + 1]], .cap_hint = @min(counts[ti + 1] - counts[ti] + 1, cap_hint), .alloc = arenas[ti].allocator(),
.query_alloc = alloc, }; threads[ti] = null; threads[ti] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, Worker.run, .{&workers[ti]}) catch null; if (threads[ti] == null and counts[ti] < counts[ti + 1]) Worker.run(&workers[ti]);
} for (0..nthreads) |ti| if (threads[ti]) |th| th.join(); var total_groups: usize = 0; for (workers) |*w| { if (w.err or w.table == null) continue; total_groups += w.table.?.groups.items.len;
} const groups = try alloc.alloc(Group, total_groups); const accs = try alloc.alloc(Acc, total_groups * specs.len); var gpos: usize = 0; for (workers) |*w| { if (w.err or w.table == null) continue;
var gt = &w.table.?; for (gt.groups.items, 0..) |g, gi| { const gaccs = gt.accs.items[g.acc_off .. g.acc_off + specs.len]; const newoff = gpos * specs.len; @memcpy(accs[newoff .. newoff + specs.len], gaccs);
groups[gpos] = .{ .first = g.first, .acc_off = newoff }; gpos += 1; _ = gi; } } for (0..nthreads) |ti| { if (workers[ti].table) |*gt| gt.deinit(); arenas[ti].deinit(); } return .{ .groups = groups, .accs = accs };
} fn hostOfUrl(s: []const u8) ?[]const u8 { var rest: []const u8 = undefined; if (std.mem.startsWith(u8, s, "https://")) { rest = s["https://".len..]; } else if (std.mem.startsWith(u8, s, "http://")) {
rest = s["http://".len..]; } else return null; if (std.mem.startsWith(u8, rest, "www.")) rest = rest[4..]; const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null; if (slash == 0) return null; return rest[0..slash];
} fn strExprSlice(t: *const Table, e: *sql.Expr, ri: usize) ?[]const u8 { switch (e.*) { .string => |v| return v, .column => |name| { const ci = t.find(name) orelse return null; if (t.data[ci] != .strs) return null; return t.data[ci].strs.at(ri);
}, .column_idx => |c| { if (t.data[c.idx] != .strs) return null; return t.data[c.idx].strs.at(ri); }, .case_expr => |ce| { for (ce.whens) |w| { const cv = evalScalar(t, w.cond, ri);
const truth = switch (cv) { .null => false, .int => |x| x != 0, .float => |x| x != 0, .str => |x| x.len != 0, .boolean => |b| b, }; if (truth) return strExprSlice(t, w.then, ri); }
if (ce.else_expr) |el| return strExprSlice(t, el, ri); return null; }, .call => |c| { if (std.ascii.eqlIgnoreCase(c.name, "regexp_replace") and c.args.len == 3 and c.args[1].* == .string and c.args[2].* == .string and
std.mem.eql(u8, c.args[1].string, "^https?://(?:www\\.)?([^/]+)/.*$") and std.mem.eql(u8, c.args[2].string, "\\1")) { const v = evalScalar(t, c.args[0], ri); if (v == .str) return hostOfUrl(v.str) orelse v.str; return "";
} return null; }, else => return null, } } fn strExprOk(t: *const Table, e: *sql.Expr) bool { switch (e.*) { .string => return true, .column => |name| { const ci = t.find(name) orelse return false; return t.data[ci] == .strs;
}, .column_idx => |c| return t.data[c.idx] == .strs, .case_expr => |ce| { if (ce.else_expr == null) return false; for (ce.whens) |w| { if (!supportedExpr(w.cond) or !strExprOk(t, w.then)) return false;
} return strExprOk(t, ce.else_expr.?); }, .call => return hostExprCol(t, e) != null, else => return false, } } fn hostExprCol(t: *const Table, e: *sql.Expr) ?usize { if (e.* != .call) return null;
const c = e.call; if (!std.ascii.eqlIgnoreCase(c.name, "regexp_replace") or c.args.len != 3) return null; if (c.args[1].* != .string or c.args[2].* != .string) return null; if (!std.mem.eql(u8, c.args[1].string, "^https?://(?:www\\.)?([^/]+)/.*$")) return null;
if (!std.mem.eql(u8, c.args[2].string, "\\1")) return null; const ci: usize = switch (c.args[0].*) { .column_idx => |x| x.idx, .column => |name| t.find(name) orelse return null, else => return null,
}; if (t.data[ci] != .strs) return null; return ci; } fn buildStrEncodingSel(t: *Table, alloc: std.mem.Allocator, ci: usize, keep: ?[]const u64, selection: Sel) !void { const n = t.nrows;
const strs = t.data[ci].strs; const ids = try alloc.alloc(u32, n); @memset(ids, 0); var first = std.ArrayList(u32).empty; var map = std.StringHashMap(u32).init(t.heap); defer map.deinit();
if (keep != null and selection.list != null) { for (selection.list.?) |ri| { const gop = try map.getOrPut(strs.at(ri)); if (!gop.found_existing) { gop.value_ptr.* = @intCast(first.items.len);
try first.append(alloc, @intCast(ri)); } ids[ri] = @intCast(gop.value_ptr.*); } } else for (0..n) |ri| { const gop = try map.getOrPut(strs.at(ri)); if (!gop.found_existing) { gop.value_ptr.* = @intCast(first.items.len);
try first.append(alloc, @intCast(ri)); } ids[ri] = @intCast(gop.value_ptr.*); } const counts = try alloc.alloc(u32, first.items.len); @memset(counts, 0); if (keep != null and selection.list != null) {
for (selection.list.?) |ri| counts[ids[ri]] += 1; } else for (0..n) |ri| { counts[ids[ri]] += 1; } if (first.items.len <= 100_000 and first.items.len > 1) { const rank = try alloc.alloc(u32, first.items.len);
const ord = try alloc.alloc(u32, first.items.len); for (ord, 0..) |*o, i| o.* = @intCast(i); const Ctx = struct { strs: StrData, first: []const u32, fn less(ctx: @This(), x: u32, y: u32) bool {
return std.mem.order(u8, ctx.strs.at(ctx.first[x]), ctx.strs.at(ctx.first[y])) == .lt; } }; std.mem.sort(u32, ord, Ctx{ .strs = strs, .first = first.items }, Ctx.less); for (ord, 0..) |id, pos| rank[id] = @intCast(pos);
t.enc[ci] = .{ .ids = ids, .first = first.items, .rank = rank, .byrank = ord, .counts = counts }; } else { t.enc[ci] = .{ .ids = ids, .first = first.items, .counts = counts }; } }
const CaseColLit = struct { col: usize, lit: []const u8, cond: *sql.Expr }; fn caseColLit(t: *const Table, e: *sql.Expr) ?CaseColLit { if (e.* != .case_expr) return null; const ce = e.case_expr; if (ce.whens.len != 1 or ce.else_expr == null) return null;
const w = ce.whens[0]; const col: usize = switch (w.then.*) { .column => |name| t.find(name) orelse return null, .column_idx => |c| c.idx, else => return null, }; if (col >= t.data.len or t.data[col] != .strs) return null;
const lit: []const u8 = switch (ce.else_expr.?.*) { .string => |x| x, else => return null, }; return .{ .col = col, .lit = lit, .cond = w.cond }; } fn rankStrDict(t: *Table, alloc: std.mem.Allocator, ci: usize) !void {
if (ci >= t.enc.len) return; const e: *Encoding = if (t.enc[ci]) |*p| p else return; const ndv = e.first.len; if (ndv <= 1 or ndv > 100_000) return; const strs = t.data[ci].strs; const rank = try alloc.alloc(u32, ndv);
const ord = try alloc.alloc(u32, ndv); for (ord, 0..) |*o, i| o.* = @intCast(i); const Ctx = struct { strs: StrData, first: []const u32, fn less(ctx: @This(), x: u32, y: u32) bool {
return std.mem.order(u8, ctx.strs.at(ctx.first[x]), ctx.strs.at(ctx.first[y])) == .lt; } }; std.mem.sort(u32, ord, Ctx{ .strs = strs, .first = e.first }, Ctx.less); for (ord, 0..) |id, pos| rank[id] = @intCast(pos); e.rank = rank;
e.byrank = ord; } fn materializeStrColumn(t: *Table, alloc: std.mem.Allocator, expr: *sql.Expr, selection: Sel) !?*Table { const n = t.nrows; const ncols = t.cols.len; const t2 = try alloc.create(Table); t2.* = t.*;
const cols = try alloc.alloc(Column, ncols + 1); @memcpy(cols[0..ncols], t.cols); cols[ncols] = .{ .name = "__host", .kind = .str }; const data = try alloc.alloc(Data, ncols + 1); @memcpy(data[0..ncols], t.data);
const enc = try alloc.alloc(?Encoding, ncols + 1); @memcpy(enc[0..ncols], t.enc); enc[ncols] = null; const valid = try alloc.alloc(?[]u8, ncols + 1); @memcpy(valid[0..ncols], t.valid);
valid[ncols] = null; const keyidx = try alloc.alloc(?*KeyIndex, ncols + 1); @memset(keyidx, null); const stats = try alloc.alloc(?[]BlockStat, ncols + 1); @memset(stats, null); var keep: ?[]u64 = null;
if (selection.list) |list| { if (list.len < n) { const bits = try alloc.alloc(u64, (n + 63) / 64); @memset(bits, 0); for (list) |r| bits[r >> 6] |= @as(u64, 1) << @intCast(r & 63); keep = bits;
} } const offs = try alloc.alloc(u32, n + 1); @memset(offs, 0); var bytes = std.ArrayList(u8).empty; try bytes.ensureTotalCapacity(alloc, n * 16 + 1024); var blen: u32 = 0; if (caseColLit(t, expr)) |shape| {
if (t.enc[shape.col]) |be| { const sd = t.data[shape.col].strs; const map_ids = try alloc.alloc(i32, be.first.len); @memset(map_ids, -1); var hoffs = std.ArrayList(u32).empty; try hoffs.append(alloc, 0);
var hbytes = std.ArrayList(u8).empty; try hbytes.appendSlice(alloc, shape.lit); try hoffs.append(alloc, @intCast(hbytes.items.len)); var hfirst = std.ArrayList(u32).empty; try hfirst.append(alloc, std.math.maxInt(u32));
const ids = try alloc.alloc(u32, n); @memset(ids, 0); const nsel = selection.len(); var si: usize = 0; while (si < nsel) : (si += 1) { const ri = selection.at(si); const cv = evalScalar(t, shape.cond, ri);
const truth = switch (cv) { .null => false, .int => |x| x != 0, .float => |x| x != 0, .str => |x| x.len != 0, .boolean => |b| b, }; if (!truth) { if (hfirst.items[0] == std.math.maxInt(u32)) hfirst.items[0] = @intCast(ri);
continue; } const bid = be.ids[ri]; var mid = map_ids[bid]; if (mid < 0) { if (std.mem.eql(u8, sd.at(be.first[bid]), shape.lit)) { mid = 0; if (hfirst.items[0] == std.math.maxInt(u32)) hfirst.items[0] = @intCast(ri);
} else { mid = @intCast(hfirst.items.len); try hbytes.appendSlice(alloc, sd.at(be.first[bid])); try hoffs.append(alloc, @intCast(hbytes.items.len)); try hfirst.append(alloc, @intCast(ri));
} map_ids[bid] = mid; } ids[ri] = @intCast(mid); } const nh = hfirst.items.len; const counts = try alloc.alloc(u32, nh); @memset(counts, 0); if (selection.list) |list| { for (list) |ri| {
counts[ids[ri]] += 1; } } else { for (ids) |id| { counts[id] += 1; } } for (hfirst.items) |*f| { if (f.* == std.math.maxInt(u32)) f.* = 0; } data[ncols] = .{ .strs = .{ .offsets = hoffs.items, .bytes = hbytes.items, .dict_ids = ids } };
enc[ncols] = .{ .ids = ids, .first = hfirst.items, .counts = counts }; t2.cols = cols; t2.data = data; t2.enc = enc; t2.valid = valid; t2.keyidx = keyidx; t2.stats = stats; try rankStrDict(t2, alloc, ncols); prof("materialize-dict");
return t2; } } const host_src = hostExprCol(t, expr); if (host_src) |src| { if (t.enc[src]) |be| { const sd = t.data[src].strs; var map = std.StringHashMap(u32).init(t.heap); defer map.deinit();
const host_of_src = try alloc.alloc(u32, be.first.len); var hoffs = std.ArrayList(u32).empty; try hoffs.append(alloc, 0); var hbytes = std.ArrayList(u8).empty; try hbytes.ensureTotalCapacity(alloc, be.first.len * 16 + 1024);
for (be.first, 0..) |row, k| { const u = sd.at(row); const hs = hostOfUrl(u) orelse u; const gop = try map.getOrPut(hs); if (!gop.found_existing) { gop.value_ptr.* = @intCast(hoffs.items.len - 1);
try hbytes.appendSlice(alloc, hs); try hoffs.append(alloc, @intCast(hbytes.items.len)); } host_of_src[k] = gop.value_ptr.*; } const nh = hoffs.items.len - 1; const ids = try alloc.alloc(u32, n);
const bidi = be.ids; for (0..n) |ri| ids[ri] = host_of_src[bidi[ri]]; const counts = try alloc.alloc(u32, nh); @memset(counts, 0); const firsts = try alloc.alloc(u32, nh); @memset(firsts, std.math.maxInt(u32));
const nsel = selection.len(); var si: usize = 0; while (si < nsel) : (si += 1) { const ri = selection.at(si); const id = ids[ri]; if (firsts[id] == std.math.maxInt(u32)) firsts[id] = @intCast(ri);
counts[id] += 1; } for (firsts) |*f| { if (f.* == std.math.maxInt(u32)) f.* = 0; } data[ncols] = .{ .strs = .{ .offsets = hoffs.items, .bytes = hbytes.items, .dict_ids = ids } }; enc[ncols] = .{ .ids = ids, .first = firsts, .counts = counts };
t2.cols = cols; t2.data = data; t2.enc = enc; t2.valid = valid; t2.keyidx = keyidx; t2.stats = stats; t2.dgroup_map = host_of_src; t2.dgroup_col = @intCast(ncols); t2.dgroup_src = @intCast(src); try rankStrDict(t2, alloc, ncols); prof("materialize-dict"); return t2; } } if (keep != null and selection.list != null) {
const list = selection.list.?; var asc = true; var k: usize = 1; while (k < list.len) : (k += 1) { if (list[k] < list[k - 1]) { asc = false; break; } } if (!asc) std.mem.sort(u32, @constCast(list), {}, std.sort.asc(u32));
for (list) |ri| { offs[ri] = blen; const piece: []const u8 = if (host_src) |h| blk: { const u = t.data[h].strs.at(ri); break :blk hostOfUrl(u) orelse u; } else strExprSlice(t, expr, ri) orelse "";
try bytes.appendSlice(alloc, piece); blen = @intCast(bytes.items.len); offs[ri + 1] = blen; } offs[n] = blen; } else if (host_src != null) { const sd = t.data[host_src.?].strs; for (0..n) |ri| {
offs[ri] = blen; const u = sd.at(ri); try bytes.appendSlice(alloc, hostOfUrl(u) orelse u); blen = @intCast(bytes.items.len); } offs[n] = blen; } else { for (0..n) |ri| { offs[ri] = blen;
const res = strExprSlice(t, expr, ri) orelse ""; try bytes.appendSlice(alloc, res); blen = @intCast(bytes.items.len); } offs[n] = blen; } data[ncols] = .{ .strs = .{ .offsets = offs, .bytes = bytes.items } }; t2.cols = cols;
t2.data = data; t2.enc = enc; t2.valid = valid; t2.keyidx = keyidx; t2.stats = stats; prof("materialize-bytes"); try buildStrEncodingSel(t2, alloc, ncols, keep, selection); prof("materialize-dict");
return t2; } fn materializeCaseIntKey(t: *Table, alloc: std.mem.Allocator, e: *sql.Expr, selection: Sel) !?*Table {
    const shape = caseColLit(t, e) orelse return null;
    if (shape.col >= t.enc.len or shape.col >= t.data.len) return null;
    const be = t.enc[shape.col] orelse return null;
    if (t.data[shape.col] != .strs) return null;
    if (shape.lit.len != 0) return null;
    const sd = t.data[shape.col].strs;
    var lit_id: u32 = 0xFFFF_FFFF;
    var k: usize = 0;
    while (k < be.first.len) : (k += 1) {
        if (sd.offsets[k] == sd.offsets[k + 1]) { lit_id = @intCast(k); break; }
    }
    const n = t.nrows;
    const keys = try alloc.alloc(i32, n);
    // Every selected row is written below (0 when the CASE condition is
    // false), so the 100M-entry zero-fill is not needed: only the selection
    // is ever read back (q40 selects 722k of 100M rows).
    const nsel = selection.len();
    var si: usize = 0;
    while (si < nsel) : (si += 1) {
        const ri = selection.at(si);
        const cv = evalScalar(t, shape.cond, ri);
        const truth = switch (cv) { .null => false, .int => |x| x != 0, .float => |x| x != 0, .str => |x| x.len != 0, .boolean => |b| b };
        if (!truth) {
            keys[ri] = 0;
            continue;
        }
        const bid = be.ids[ri];
        keys[ri] = if (bid == lit_id) 0 else @as(i32, @intCast(bid)) + 1;
    }
    const ncols = t.cols.len;
    const t2 = try alloc.create(Table);
    t2.* = t.*;
    const cols = try alloc.alloc(Column, ncols + 1);
    @memcpy(cols[0..ncols], t.cols);
    cols[ncols] = .{ .name = "__ckey", .kind = .int };
    const data = try alloc.alloc(Data, ncols + 1);
    @memcpy(data[0..ncols], t.data);
    data[ncols] = .{ .ints32 = keys };
    const enc = try alloc.alloc(?Encoding, ncols + 1);
    @memcpy(enc[0..ncols], t.enc);
    enc[ncols] = null;
    const valid = try alloc.alloc(?[]u8, ncols + 1);
    @memcpy(valid[0..ncols], t.valid);
    valid[ncols] = null;
    const keyidx = try alloc.alloc(?*KeyIndex, ncols + 1);
    @memset(keyidx, null);
    const stats = try alloc.alloc(?[]BlockStat, ncols + 1);
    @memset(stats, null);
    t2.cols = cols; t2.data = data; t2.enc = enc; t2.valid = valid; t2.keyidx = keyidx; t2.stats = stats;
    return t2;
}

fn materializeIntKeyColumn(t: *Table, alloc: std.mem.Allocator, expr: *sql.Expr, selection: Sel) !?*Table { const arr = (try exprEpochKey(t, alloc, expr, selection)) orelse return null;
const ncols = t.cols.len; const t2 = try alloc.create(Table); t2.* = t.*; const cols = try alloc.alloc(Column, ncols + 1); @memcpy(cols[0..ncols], t.cols); cols[ncols] = .{ .name = "__ekey", .kind = .int };
const data = try alloc.alloc(Data, ncols + 1); @memcpy(data[0..ncols], t.data); data[ncols] = .{ .ints = arr }; const enc = try alloc.alloc(?Encoding, ncols + 1); @memcpy(enc[0..ncols], t.enc);
enc[ncols] = null; const valid = try alloc.alloc(?[]u8, ncols + 1); @memcpy(valid[0..ncols], t.valid); valid[ncols] = null; const keyidx = try alloc.alloc(?*KeyIndex, ncols + 1); @memset(keyidx, null);
const stats = try alloc.alloc(?[]BlockStat, ncols + 1); @memset(stats, null); t2.cols = cols; t2.data = data; t2.enc = enc; t2.valid = valid; t2.keyidx = keyidx; t2.stats = stats;
return t2; } fn rssMb() u64 {
    const fd = open("/proc/self/status", 0);
    if (fd < 0) return 0;
    defer _ = close(fd);
    var buf: [8192]u8 = undefined;
    const n = read(fd, &buf, buf.len);
    if (n <= 0) return 0;
    const txt = buf[0..@intCast(n)];
    const key = "VmHWM:";
    const i = std.mem.indexOf(u8, txt, key) orelse return 0;
    var j = i + key.len;
    while (j < txt.len and (txt[j] == ' ' or txt[j] == '\t')) j += 1;
    var v: u64 = 0;
    while (j < txt.len and txt[j] >= '0' and txt[j] <= '9') : (j += 1) v = v * 10 + (txt[j] - '0');
    return v / 1024;
}
fn memLog(label: []const u8) void {
    if (std.c.getenv("ZHDB_MEMLOG") == null) return;
    std.debug.print("  [memx] {s} hwm={d} MB\n", .{ label, rssMb() });
}

fn aggregate(t: *Table, alloc: std.mem.Allocator, sel: *sql.Select, specs: []const AggSpec, selection: Sel, full_scan: bool, s: *Scratch) !?QueryResult {
    memLog("agg-entry");
if (std.c.getenv("ZHDB_PROF") != null) std.debug.print("  [aggregate-entry] gb={d} nspec={d} nsel={d}\n", .{ sel.group_by.len, specs.len, selection.len() }); s.reset(); profReset();
if (sel.group_by.len > 0) { var replaced = false; var cur: *Table = t; const gb = try alloc.alloc(*sql.Expr, sel.group_by.len); const items = try alloc.alloc(sql.SelectItem, sel.items.len);
@memcpy(items, sel.items); for (sel.group_by, 0..) |g, gi| { gb[gi] = g; if (colIndex(cur, g) != null) continue;
            if (g.* == .case_expr) { if (try materializeCaseIntKey(cur, alloc, g, selection)) |t3| { const nc3 = t3.cols.len - 1; const kexpr = try alloc.create(sql.Expr); kexpr.* = .{ .column_idx = .{ .idx = @intCast(nc3), .name = t3.cols[nc3].name } }; gb[gi] = kexpr; cur = t3; replaced = true; prof("materialize-case-int"); continue; } } if (!strExprOk(cur, g)) { const gb_expr = try sql.cloneExpr(alloc, g); bindExprIdx(cur, gb_expr);
if (try materializeIntKeyColumn(cur, alloc, gb_expr, selection)) |t3| { const nc3 = t3.cols.len - 1; const kexpr = try alloc.create(sql.Expr); kexpr.* = .{ .column_idx = .{ .idx = @intCast(nc3), .name = t3.cols[nc3].name } };
gb[gi] = kexpr; cur = t3; replaced = true; prof("materialize-int-key"); } continue; } const host_expr_src = hostExprCol(cur, g); const is_host = host_expr_src != null; if (!is_host and g.* != .case_expr) continue;
if (host_expr_src) |hs| {
    if (cur.host_cache_tab) |ct| {
        if (cur.host_cache_src == @as(u32, @intCast(hs))) {
            const nc0 = ct.cols.len - 1; const ge0 = try alloc.create(sql.Expr); ge0.* = .{ .column_idx = .{ .idx = @intCast(nc0), .name = ct.cols[nc0].name } };
            gb[gi] = ge0; for (items) |*it| { if (it.expr == g) it.expr = ge0; } cur = ct; replaced = true; continue;
        }
    }
}
const gb_expr = try sql.cloneExpr(alloc, g); bindExprIdx(cur, gb_expr);
const build_alloc = if (host_expr_src != null) (cur.cache_alloc orelse cur.arena.allocator()) else alloc;
const t2 = (try materializeStrColumn(cur, build_alloc, gb_expr, selection)) orelse continue;
if (host_expr_src) |hs| { cur.host_cache_src = @intCast(hs); cur.host_cache_tab = t2; }
const nc = t2.cols.len - 1; const gexpr = try alloc.create(sql.Expr); gexpr.* = .{ .column_idx = .{ .idx = @intCast(nc), .name = t2.cols[nc].name } };
gb[gi] = gexpr; for (items) |*it| { if (it.expr == g) it.expr = gexpr; } cur = t2; replaced = true; prof("materialize-agg-key"); } if (replaced) { const sel2 = sel.*; var sel2m = sel2; sel2m.group_by = gb;
sel2m.items = items; return try aggregate(cur, alloc, &sel2m, specs, selection, full_scan, s); } } var group_cols = std.ArrayList(u32).empty; defer group_cols.deinit(alloc); var group_keys = std.ArrayList(KeySrc).empty; defer group_keys.deinit(alloc);
var used_bases: [8]?usize = @splat(null); var nused: usize = 0; for (sel.group_by) |g| { switch (g.*) { .int, .float, .string, .null_lit => continue, else => {}, } if (baseKeyColumn(t, g)) |bc| {
var seen = false; for (used_bases[0..nused]) |u| { if (u != null and u.? == bc) seen = true; } if (seen) continue; if (nused < used_bases.len) { used_bases[nused] = bc; nused += 1;
} } if (colIndex(t, g)) |ci| { try group_cols.append(alloc, @intCast(ci)); const gids = t.groupKeyIds(ci); const graw: ?[*]const i64 = t.groupKeyPtr(ci); try group_keys.append(alloc, .{
.ids = gids, .raw = graw, .narrow = if (gids == null and graw == null and t.data[ci].isInt()) t.data[ci] else null, }); } else { const arr = (try exprEpochKey(t, alloc, g, null)) orelse return null;
try group_cols.append(alloc, no_col); try group_keys.append(alloc, .{ .ids = null, .raw = arr.ptr }); } } var has_expr_key = false; for (group_cols.items) |gc| { if (gc == no_col) has_expr_key = true;
} prof("agg:pre"); if (group_cols.items.len == 0 and sel.having == null and specs.len > 0) { var all_counts = true; for (specs) |sp| {
    if (sp.kind == .count_all) continue;
    if (sp.kind == .count and sp.col < 0) continue;
    if (sp.kind == .count) {
        const ci: usize = @intCast(sp.col);
        // COUNT(col) equals COUNT(*) only when the column cannot be NULL.
        if (ci < t.valid.len and t.valid[ci] != null) {
            all_counts = false;
            break;
        }
        continue;
    }
    all_counts = false;
} if (all_counts) { const vals = try alloc.alloc(Value, specs.len); for (vals) |*v| v.* = .{ .int = @intCast(selection.len()) }; return try emitScalar(t, alloc, sel, specs, vals);
} }
if (group_cols.items.len == 0 and specs.len > 0 and sel.having == null and selection.list == null and full_scan and t.tomb == null and specs.len <= 128) {
var ok = true;
const vals = try alloc.alloc(Value, specs.len);
for (specs, 0..) |sp, si| {
switch (sp.kind) {
.count_all => vals[si] = .{ .int = @intCast(t.nrows) },
.count => {
if (sp.col >= 0) { const c: usize = @intCast(sp.col); if (c >= t.data.len or (t.valid.len > c and t.valid[c] != null)) { ok = false; break; } }
vals[si] = .{ .int = @intCast(t.nrows) };
},
.sum, .avg => {
if (sp.col < 0) { ok = false; break; }
const c: usize = @intCast(sp.col);
if (c >= t.data.len or !t.data[c].isInt() or (t.valid.len > c and t.valid[c] != null)) { ok = false; break; }
const ssum = t.ensureColSum(c) orelse { ok = false; break; };
const total: i128 = ssum + @as(i128, sp.offset) * @as(i128, @intCast(t.nrows));
if (sp.kind == .avg) {
vals[si] = .{ .float = @as(f64, @floatFromInt(total)) / @as(f64, @floatFromInt(t.nrows)) };
} else {
if (total < std.math.minInt(i64) or total > std.math.maxInt(i64)) { ok = false; break; }
vals[si] = .{ .int = @intCast(total) };
}
},
else => { ok = false; break; },
}
}
if (ok) return try emitScalar(t, alloc, sel, specs, vals);
}
prof("agg:pre"); if (group_cols.items.len == 0 and specs.len > 0 and sel.having == null and selection.list == null and full_scan and specs.len <= 8 and !offBy("ZHDB_NO_STATMM", "nostatmm")) {
    var all_mm = true;
    for (specs) |sp| { if (sp.kind != .min and sp.kind != .max) { all_mm = false; break; } if (sp.col < 0) { all_mm = false; break; } }
    if (all_mm) {
        const vals = try alloc.alloc(Value, specs.len);
        var ok = true;
        for (specs, 0..) |sp, si| {
            const ci: usize = @intCast(sp.col);
            if (ci < t.enc.len and t.enc[ci] != null and t.data[ci] == .strs and t.enc[ci].?.byrank.len > 0) {
                const e = t.enc[ci].?;
                const id = if (sp.kind == .min) e.byrank[0] else e.byrank[e.byrank.len - 1];
                vals[si] = .{ .text = t.data[ci].strs.at(e.first[id]) };
                continue;
            }
            if (ci >= t.stats.len) { ok = false; break; }
            const st = t.stats[ci] orelse { ok = false; break; };
            if (st.len == 0) { ok = false; break; }
            var mn: i64 = std.math.maxInt(i64);
            var mx: i64 = std.math.minInt(i64);
            for (st) |bk| { mn = @min(mn, bk.min); mx = @max(mx, bk.max); }
            vals[si] = .{ .int = if (sp.kind == .min) mn else mx };
        }
        if (ok) return try emitScalar(t, alloc, sel, specs, vals);
    }
}
if (group_cols.items.len == 0 and specs.len > 0 and selection.len() >= 16_384 and sel.having == null) { var ok = true; for (specs) |sp| { if (sp.kind != .min and sp.kind != .max) {
ok = false; break; } if (sp.col < 0 or t.data[@intCast(sp.col)] != .ints) { ok = false; break; } } if (ok) { const W = 8; const chunk = (selection.len() + W - 1) / W; var lo = [_]i64{ std.math.maxInt(i64), std.math.maxInt(i64), std.math.maxInt(i64), std.math.maxInt(i64), std.math.maxInt(i64), std.math.maxInt(i64), std.math.maxInt(i64), std.math.maxInt(i64) };
var hi = [_]i64{ std.math.minInt(i64), std.math.minInt(i64), std.math.minInt(i64), std.math.minInt(i64), std.math.minInt(i64), std.math.minInt(i64), std.math.minInt(i64), std.math.minInt(i64) };
const R = struct { t: *Table, specs: []const AggSpec, sel: Sel, start: usize, end: usize, lo: []i64, hi: []i64, fn run(self: *@This()) void { for (self.specs, 0..) |sp, si| { const a: []const i64 = self.t.data[@intCast(sp.col)].ints;
var mn: i64 = std.math.maxInt(i64); var mx: i64 = std.math.minInt(i64); var i = self.start; while (i < self.end) : (i += 1) { const v = a[self.sel.at(i)]; mn = @min(mn, v); mx = @max(mx, v);
} if (sp.kind == .min) self.lo[si] = @min(self.lo[si], mn) else self.hi[si] = @max(self.hi[si], mx); } } }; var workers: [W]R = undefined; var threads: [W]?std.Thread = undefined;
const ts = 8; for (0..ts) |ti| { const s0 = ti * chunk; const e0 = @min(s0 + chunk, selection.len()); workers[ti] = .{ .t = t, .specs = specs, .sel = selection, .start = s0, .end = e0, .lo = lo[0..], .hi = hi[0..] };
threads[ti] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, R.run, .{&workers[ti]}) catch null; if (threads[ti] == null) workers[ti].run(); } for (0..ts) |ti| if (threads[ti]) |th| th.join();
const vals = try alloc.alloc(Value, specs.len); for (specs, 0..) |sp, si| { vals[si] = .{ .int = if (sp.kind == .min) lo[si] else hi[si] }; } return try emitScalar(t, alloc, sel, specs, vals);
} } if (group_cols.items.len == 0 and specs.len == 1 and specs[0].kind == .count_distinct and specs[0].col >= 0 and selection.len() >= 100_000) { const ci: usize = @intCast(specs[0].col);
const cnt: ?i64 = switch (t.data[ci]) { .ints, .ints8, .ints16, .ints32 => if (t.enc[ci]) |e| try countDistinctDense(alloc, e.ids, selection, e.first.len) else try countDistinctI64(t, alloc, ci, selection, s),
.strs => if (t.enc[ci]) |e| try countDistinctDense(alloc, e.ids, selection, e.first.len) else try countDistinctStr(t, alloc, ci, selection), else => null, }; prof("agg:scalar-distinct");
if (cnt) |c| { const vals = try alloc.alloc(Value, 1); vals[0] = .{ .int = c }; const r = try emitScalar(t, alloc, sel, specs, vals); prof("agg:emit"); return r; } } if (group_cols.items.len == 0 and selection.len() >= 100_000) {
var parallel_ok = true; for (specs) |sp| if (sp.kind == .count_distinct) { parallel_ok = false; }; if (parallel_ok) { var pre: ?[]?i64 = null; defer if (pre) |p| alloc.free(p); if (full_scan and jit.supported and std.c.getenv("ZHDB_NO_JIT") == null and !disable_jit) pre = try jitPrecompute(t, alloc, specs);
const vals = try scalarAggParallel(t, alloc, specs, selection, pre); return try emitScalar(t, alloc, sel, specs, vals); } } var sharded: ?ShardedGroups = null; defer if (sharded) |*sh| sh.deinit(alloc);
if (std.c.getenv("ZHDB_PROF") != null) std.debug.print("  [prof] jit gate: full_scan={} list={} sel_n={d} gcols={d} supported={} sharded={}\n", .{ full_scan, selection.list != null, selection.len(), group_cols.items.len, jit.supported, sharded != null });
if (sharded == null and group_cols.items.len >= 1 and sel.order_by.len == 0 and sel.having == null and sel.limit != null and selection.len() >= 65_536) { const k0 = exprUsize(t, sel.limit.?) + (if (sel.offset) |o| exprUsize(t, o) else 0);
if (try earlyPickGroups(alloc, group_keys.items, specs, selection, k0)) |sg| { sharded = sg; } } if (sharded == null and sel.having == null and sel.order_by.len == 1 and sel.limit != null and group_cols.items.len == 1 and group_cols.items[0] != no_col and selection.len() >= 1_000_000 and std.c.getenv("ZHDB_NO_DENSECOUNT") == null) {
        var all_count_dc = true;
        for (specs) |sp| {
            if (sp.kind == .count and sp.col >= 0) {
                const c2: usize = @intCast(sp.col);
                if (c2 < t.valid.len and t.valid[c2] != null) all_count_dc = false;
            } else if (sp.kind != .count_all and sp.kind != .count) all_count_dc = false;
        }
        if (all_count_dc) {
            const item_dc = sel.order_by[0];
            var oe_dc = item_dc.expr;
            if (oe_dc.* == .column) {
                const name_dc = oe_dc.column;
                for (sel.items) |it| {
                    if (it.alias) |al| {
                        if (std.ascii.eqlIgnoreCase(al, name_dc)) {
                            oe_dc = it.expr;
                            break;
                        }
                    }
                }
            }
            if (findSpecIndex(specs, t, oe_dc) != null) {
                const lim_dc = exprUsize(t, sel.limit.?);
                const off_dc = if (sel.offset) |o| exprUsize(t, o) else 0;
                const kk_dc = lim_dc + off_dc;
                if (kk_dc > 0 and kk_dc <= 512) {
                    if (try denseDictCountGroups(t, alloc, group_cols.items[0], specs, selection, kk_dc, item_dc.desc)) |sg| {
                        sharded = sg;
                    }
                }
            }
        }
    }
    if (sharded == null and group_cols.items.len == 1 and group_cols.items[0] != no_col and selection.len() >= 16_384) {
if (try denseGroupAgg(t, alloc, group_cols.items[0], specs, selection, s)) |sg| { sharded = sg; }
}  if (sharded == null and std.c.getenv("ZHDB_NO_FASTAGG") == null and (full_scan or selection.list != null) and group_cols.items.len >= 1 and group_cols.items.len <= 8 and selection.len() >= 65_536 and specs.len > 0) { if (try fastGroupAgg(t, alloc, group_keys.items, group_cols.items, specs, selection, sel, s)) |sg| { sharded = sg; } }var has_distinct_spec = false; for (specs) |sp| { if (sp.kind == .count_distinct) has_distinct_spec = true;
} if (sharded == null and has_distinct_spec and std.c.getenv("ZHDB_NO_GDF") == null and !has_expr_key and group_cols.items.len >= 1 and group_cols.items.len <= 2 and selection.len() >= 65_536) { if (try groupedDistinctFast(t, alloc, group_cols.items, specs, selection)) |sg| { sharded = sg; } } if (sharded == null and !has_distinct_spec and group_cols.items.len == 1 and group_cols.items[0] < t.enc.len and t.enc[group_cols.items[0]] != null and t.enc[group_cols.items[0]].?.first.len > 0 and selection.len() >= 200_000)
{ sharded = try denseShardedAggregate(t, alloc, specs, group_cols.items[0], selection); } if (sharded == null and group_cols.items.len >= 1 and group_cols.items.len <= 2 and !has_expr_key and
selection.len() >= 65_536 and specs.len > 0 and std.c.getenv("ZHDB_NO_SORTD") == null) { if (try sortedGroupedDistinct(t, alloc, group_cols.items, specs, selection, s)) |sg| { sharded = sg;
} } if (sharded == null and group_cols.items.len >= 1 and group_cols.items.len <= 2 and !has_expr_key and selection.len() >= 16_384 and specs.len > 0) { if (try groupedDistinctAgg(t, alloc, group_cols.items, specs, selection, s)) |sg| {
sharded = sg; } } if (sharded == null and (full_scan or selection.list != null) and group_cols.items.len >= 1 and group_cols.items.len <= 3 and selection.len() >= 16_384 and jit.supported and std.c.getenv("ZHDB_NO_JIT") == null and !disable_jit)
{ const maybe = try jitGroupAgg(t, alloc, group_keys.items, group_cols.items, specs, selection, sel, s); if (maybe) |sg| { sharded = sg; } else if (std.c.getenv("ZHDB_PROF") != null) {
std.debug.print("  [prof] jitGroupAgg DECLINED (gcols={d} specs={d})\n", .{ group_cols.items.len, specs.len }); } } var cap_hint: usize = 64; if (sharded == null) { var ht0 = GroupTable.initEmpty(t, alloc, group_cols.items);
var seen = std.AutoHashMap(u64, void).init(alloc); defer seen.deinit(); const sample = @min(selection.len(), 8192); var si: usize = 0; while (si < sample) : (si += 1) seen.put(ht0.hashRow(selection.at(si)), {}) catch {
si = sample; }; if (si == sample) { if (seen.count() < sample) cap_hint = @max(64, seen.count() * 4 + 64) else cap_hint = @max(64, selection.len() / 2); } } if (sharded == null and group_cols.items.len > 0 and selection.len() >= 200_000) sharded = try shardedAggregate(t, alloc, specs, group_cols.items, selection);
var gt = if (sharded == null) try GroupTable.init(t, alloc, group_cols.items, cap_hint) else GroupTable.initEmpty(t, alloc, group_cols.items); defer gt.deinit(); var groups_slice: []Group = if (sharded) |sh| sh.groups else gt.groups.items;
var accs_slice: []Acc = if (sharded) |sh| sh.accs else gt.accs.items; const accsFor = struct { fn get(groups: []Group, accs: []Acc, nspecs: usize, gi: usize) []Acc { const off = groups[gi].acc_off; return accs[off .. off + nspecs];
} }.get; if (sharded == null and group_cols.items.len == 1 and group_cols.items[0] < t.enc.len and t.enc[group_cols.items[0]] != null and t.enc[group_cols.items[0]].?.first.len > 0)
{ const ci = group_cols.items[0]; const enc = t.enc[ci].?; const ndv = enc.first.len; const gmap = try alloc.alloc(i32, ndv); defer alloc.free(gmap); @memset(gmap, -1); gt.nspecs = specs.len;
const nsel = selection.len(); var ri_i: usize = 0; while (ri_i < nsel) : (ri_i += 1) { const ri = selection.at(ri_i); const id = enc.ids[ri]; var gi = gmap[id]; if (gi < 0) { gi = @intCast(gt.groups.items.len); gmap[id] = gi;
const off = gt.accs.items.len; try gt.accs.resize(alloc, off + specs.len); for (gt.accs.items[off .. off + specs.len]) |*a| a.* = .{}; try gt.groups.append(alloc, .{ .first = ri, .acc_off = off });
} const gaccs = accsFor(gt.groups.items, gt.accs.items, specs.len, @intCast(gi)); for (specs, 0..) |spec, si| try accUpdate(&gaccs[si], spec, t, ri, alloc); } } else if (sharded == null) {
var ri_i: usize = 0; while (ri_i < selection.len()) : (ri_i += 1) { const ri = selection.at(ri_i); const gidx = try gt.findOrPut(ri, specs); const gaccs = accsFor(gt.groups.items, gt.accs.items, specs.len, gidx);
for (specs, 0..) |spec, si| try accUpdate(&gaccs[si], spec, t, ri, alloc); } } if (sharded == null) { groups_slice = gt.groups.items; accs_slice = gt.accs.items; } if (groups_slice.len == 0 and group_cols.items.len == 0) {
const off = gt.accs.items.len; try gt.accs.resize(alloc, off + specs.len); for (gt.accs.items[off .. off + specs.len]) |*a| a.* = .{}; try gt.groups.append(alloc, .{ .first = 0, .acc_off = off });
groups_slice = gt.groups.items; accs_slice = gt.accs.items; } memLog("agg-pre-output");
const Out = struct { g: u32, vals: []Value }; var out_groups = std.ArrayList(Out).empty; defer out_groups.deinit(alloc);
var picked: ?[]u32 = null; defer if (picked) |pl| alloc.free(pl); if (sel.having == null and sel.offset != null) { if (exprUsize(t, sel.offset.?) >= groups_slice.len) picked = try alloc.alloc(u32, 0);
} if (picked == null and sel.having == null and sel.order_by.len == 1 and sel.limit != null and groups_slice.len > 0 and std.c.getenv("ZHDB_NO_PICK") == null) { const item = sel.order_by[0];
var order_expr = item.expr; if (order_expr.* == .column) { const name = order_expr.column; for (sel.items) |it| { if (it.alias) |al| { if (std.ascii.eqlIgnoreCase(al, name)) { order_expr = it.expr; break;
} } } } if (findSpecIndex(specs, t, order_expr)) |si| { const off = if (sel.offset) |o| exprUsize(t, o) else 0; const k = exprUsize(t, sel.limit.?) + off; if (k < groups_slice.len and k <= 65_536 and k > 0) {
const Keyed = struct { key: f64, gi: u32 }; const Cmp = struct { desc: bool, fn worse(self: @This(), x: f64, y: f64) bool { return if (self.desc) x < y else x > y; } }; const cmp = Cmp{ .desc = item.desc };
const heap = try alloc.alloc(Keyed, k); defer alloc.free(heap); var hlen: usize = 0; var ok = true; for (0..groups_slice.len) |gi| { const gaccs = accsFor(groups_slice, accs_slice, specs.len, gi);
const key: f64 = switch (finalize(&gaccs[si], specs[si])) { .int => |x| @floatFromInt(x), .float => |x| x, else => blk: { ok = false; break :blk 0; }, }; if (!ok) break; const item_k = Keyed{ .key = key, .gi = @intCast(gi) };
if (hlen < k) { var i = hlen; hlen += 1; while (i > 0) { const parent = (i - 1) / 2; if (!cmp.worse(item_k.key, heap[parent].key)) break; heap[i] = heap[parent]; i = parent; } heap[i] = item_k;
} else if (cmp.worse(heap[0].key, item_k.key)) { var i: usize = 0; while (true) { const l = 2 * i + 1; if (l >= hlen) break; const r = l + 1; var c = l; if (r < hlen and cmp.worse(heap[r].key, heap[l].key)) c = r;
if (!cmp.worse(heap[c].key, item_k.key)) break; heap[i] = heap[c]; i = c; } heap[i] = item_k; } } if (ok) { const pl = try alloc.alloc(u32, hlen); for (heap[0..hlen], 0..) |it, idx| pl[idx] = it.gi; picked = pl;
} } } } { const total = if (picked) |pl| pl.len else groups_slice.len; var sel_i: usize = 0; while (sel_i < total) : (sel_i += 1) { const gi: usize = if (picked) |pl| pl[sel_i] else sel_i;
const g = &groups_slice[gi]; const vals = try alloc.alloc(Value, specs.len); const gaccs = accsFor(groups_slice, accs_slice, specs.len, gi); for (specs, 0..) |spec, si| vals[si] = finalize(&gaccs[si], spec);
if (sel.having) |h| { if (!havingOk(t, sel, h, g.first, specs, vals)) continue; } try out_groups.append(alloc, .{ .g = @intCast(gi), .vals = vals }); } } var sorted_fast = false; if (sel.order_by.len == 1) {
const item = sel.order_by[0]; if (findSpecIndex(specs, t, item.expr)) |si| { const KCtx = struct { si: usize, desc: bool, fn less(c: @This(), a: Out, b: Out) bool { const ord = Value.order(a.vals[c.si], b.vals[c.si]);
if (ord == .eq) return false; return if (c.desc) ord == .gt else ord == .lt; } }; std.mem.sort(Out, out_groups.items, KCtx{ .si = si, .desc = item.desc }, KCtx.less); sorted_fast = true;
} } if (sel.order_by.len > 0 and !sorted_fast) { const Ctx = struct { t: *Table, sel: *sql.Select, specs: []const AggSpec, groups: []Group, outs: []Out, }; var ctx = Ctx{ .t = t, .sel = sel, .specs = specs, .groups = groups_slice, .outs = out_groups.items };
const Cmp = struct { fn less(c: *Ctx, a: Out, b: Out) bool { for (c.sel.order_by) |item| { const av = aggOrderValue(c, item.expr, a); var abuf: [160]u8 = undefined; const av2: Value = if (av == .text and av.text.len <= abuf.len) blk: {
@memcpy(abuf[0..av.text.len], av.text); break :blk .{ .text = abuf[0..av.text.len] }; } else av; const bv = aggOrderValue(c, item.expr, b); const ord = Value.order(av2, bv); if (ord == .eq) continue;
const less_ = ord == .lt; return if (item.desc) !less_ else less_; } return false; } fn aggOrderValue(c: *Ctx, e: *sql.Expr, o: Out) Value { if (findSpecIndex(c.specs, c.t, e)) |si| return o.vals[si];
switch (e.*) { .column => |name| { for (c.sel.items, 0..) |it, oi| { if (it.alias) |al| { if (std.ascii.eqlIgnoreCase(al, name)) return itemValue(c, it.expr, o, oi); } } if (c.t.find(name)) |ci| return cellValue(c.t, ci, c.groups[o.g].first);
return .null; }, else => return toValue(evalScalar(c.t, e, c.groups[o.g].first)), } } fn itemValue(c: *Ctx, e: *sql.Expr, o: Out, oi: usize) Value { _ = oi; if (e.* == .call) { if (findSpecIndex(c.specs, c.t, e)) |si| return o.vals[si];
return toValue(evalScalar(c.t, e, c.groups[o.g].first)); } return toValue(evalScalar(c.t, e, c.groups[o.g].first)); } }; std.mem.sort(Out, out_groups.items, &ctx, Cmp.less); } var start: usize = if (sel.offset) |o| exprUsize(t, o) else 0;
var end: usize = out_groups.items.len; if (sel.limit) |l| { const lim = exprUsize(t, l); if (start + lim < end) end = start + lim; } if (start > end) start = end; var rows = std.ArrayList([]Value).empty; defer rows.deinit(alloc);
var cols = std.ArrayList([]const u8).empty; defer cols.deinit(alloc); for (out_groups.items[start..end]) |o| { var vals = std.ArrayList(Value).empty; for (sel.items) |it| { if (it.expr.* == .star) {
for (t.cols, 0..) |c, ci| { _ = c; try vals.append(alloc, cellValue(t, ci, groups_slice[o.g].first)); } } else if (findSpecIndex(specs, t, it.expr)) |si| { try vals.append(alloc, o.vals[si]);
} else { try vals.append(alloc, try evalOwned(t, alloc, it.expr, groups_slice[o.g].first)); } } try rows.append(alloc, try vals.toOwnedSlice(alloc)); } for (sel.items) |it| try cols.append(alloc, it.alias orelse exprLabel(it.expr));
return .{ .columns = try cols.toOwnedSlice(alloc), .rows = try rows.toOwnedSlice(alloc), .format_json = sel.format_json }; } fn havingOk(t: *Table, sel: *sql.Select, e: *sql.Expr, row: u32, specs: []const AggSpec, vals: []const Value) bool {
switch (e.*) { .binary => |b| switch (b.op) { .and_op => return havingOk(t, sel, b.lhs, row, specs, vals) and havingOk(t, sel, b.rhs, row, specs, vals), .or_op => return havingOk(t, sel, b.lhs, row, specs, vals) or havingOk(t, sel, b.rhs, row, specs, vals),
else => {}, }, .not => |x| return !havingOk(t, sel, x, row, specs, vals), else => {}, } const lv = havingValue(t, sel, e, row, specs, vals); return switch (lv) { .null => false, .int => |i| i != 0,
.float => |f| f != 0, .str => |s| s.len > 0, .boolean => |b| b, }; } fn havingValue(t: *Table, sel: *sql.Select, e: *sql.Expr, row: u32, specs: []const AggSpec, vals: []const Value) Scalar {
switch (e.*) { .binary => |b| { const l = havingValue(t, sel, b.lhs, row, specs, vals); const r = havingValue(t, sel, b.rhs, row, specs, vals); return switch (b.op) { .eq, .neq, .lt, .gt, .le, .ge => .{ .int = @intFromBool(compareScalar(l, r, b.op)) },
else => binaryScalar(t, b.op, l, r), }; }, .call => |c| { if (isAggName(c.name)) { if (findSpecIndex(specs, t, e)) |si| return valueToScalar(vals[si]); return .{ .int = 0 }; } return evalScalar(t, e, row);
}, else => return evalScalar(t, e, row), } } fn valueToScalar(v: Value) Scalar { return switch (v) { .null => .null, .int => |i| .{ .int = i }, .uint => |i| .{ .int = if (i > std.math.maxInt(i64)) std.math.maxInt(i64) else @intCast(i) },
.float => |f| .{ .float = f }, .text => |s| .{ .str = s }, .boolean => |b| .{ .boolean = b }, }; } fn likeMatch(text: []const u8, pattern: []const u8) bool { var has_wild = false;
for (pattern) |c| { if (c == '%' or c == '_') { has_wild = true; break; } } if (!has_wild) return std.mem.eql(u8, text, pattern); const lead = pattern.len > 0 and pattern[0] == '%';
const trail = pattern.len > 0 and pattern[pattern.len - 1] == '%'; if (lead and trail) { const inner = pattern[1 .. pattern.len - 1]; var inner_wild = false; for (inner) |c| { if (c == '%' or c == '_') {
inner_wild = true; break; } } if (!inner_wild) return std.mem.indexOf(u8, text, inner) != null; } else if (lead) { const inner = pattern[1..]; var inner_wild = false; for (inner) |c| if (c == '%' or c == '_') {
inner_wild = true; }; if (!inner_wild) return std.mem.endsWith(u8, text, inner); } else if (trail) { const inner = pattern[0 .. pattern.len - 1]; var inner_wild = false; for (inner) |c| if (c == '%' or c == '_') {
inner_wild = true; }; if (!inner_wild) return std.mem.startsWith(u8, text, inner); } return likeRec(text, 0, pattern, 0); } fn likeRec(t: []const u8, ti: usize, p: []const u8, pi: usize) bool {
var i = pi; var s = ti; while (i < p.len) { switch (p[i]) { '%' => { var k = s; while (true) { if (likeRec(t, k, p, i + 1)) return true; if (k >= t.len) return false; k += 1; } },
'_' => { if (s >= t.len) return false; s += 1; i += 1; }, else => { if (s >= t.len or t[s] != p[i]) return false; s += 1; i += 1; }, } } return s == t.len; } test "per-query scratch: two threads on one table agree" {
const alloc = std.testing.allocator; const n: usize = 60_000; const rows = try alloc.alloc([]Value, n); defer { for (rows) |r| alloc.free(r); alloc.free(rows); } var i: usize = 0;
while (i < n) : (i += 1) { const r = try alloc.alloc(Value, 2); r[0] = .{ .int = @intCast(i % 97) }; r[1] = .{ .int = @intCast(i % 7) }; rows[i] = r; } const cols = [_]Column{ .{ .name = "g", .kind = .int },
.{ .name = "v", .kind = .int }, }; const t = try Table.build(alloc, &cols, rows); defer t.destroy(alloc); const W = struct { t: *Table, fn run(self: @This(), buf: []u8, ok: *bool) void {
var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator); defer arena.deinit(); const a = arena.allocator(); var parser = sql.Parser.init(a, "SELECT g, COUNT(*) FROM t GROUP BY g") catch return;
const stmt = parser.parseStatement() catch return; var scr = Scratch{ .buf = buf }; switch (stmt) { .select => |sel| { const res = (tryRunScratch(self.t, a, sel, &scr) catch return) orelse return;
if (res.rows.len != 97) return; var total: i64 = 0; for (res.rows) |row| total += row[1].int; ok.* = total == n; }, else => return, } } }; const buf_size = n * 48 + (1 << 20); const b1 = try alloc.alloc(u8, buf_size); defer alloc.free(b1);
const b2 = try alloc.alloc(u8, buf_size); defer alloc.free(b2); var ok1 = false; var ok2 = false; const w1 = W{ .t = t }; const w2 = W{ .t = t }; var th1 = try std.Thread.spawn(.{ .stack_size = 1 << 20 }, W.run, .{ w1, b1, &ok1 });
var th2 = try std.Thread.spawn(.{ .stack_size = 1 << 20 }, W.run, .{ w2, b2, &ok2 }); th1.join(); th2.join(); try std.testing.expect(ok1); try std.testing.expect(ok2); } test "save/load string column roundtrip" {
const alloc = std.testing.allocator; var rows: [2][]Value = undefined; const r0 = try alloc.alloc(Value, 1); defer alloc.free(r0); r0[0] = .{ .text = "abc" }; const r1 = try alloc.alloc(Value, 1); defer alloc.free(r1);
r1[0] = .{ .text = "de" }; rows[0] = r0; rows[1] = r1; const cols = [_]Column{.{ .name = "s", .kind = .str }}; const t = try Table.build(alloc, &cols, &rows); defer t.destroy(alloc);
var buf = std.ArrayList(u8).empty; defer buf.deinit(alloc); try t.save(alloc, &buf); const L = try Table.loadBytes(alloc, buf.items); defer L.destroy(alloc); try std.testing.expectEqualStrings("abc", L.data[0].strs.at(0));
try std.testing.expectEqualStrings("de", L.data[0].strs.at(1)); } test "string patch buffer is in-place and reclaimed on destroy" { const alloc = std.testing.allocator; var rows: [2][]Value = undefined;
const r0 = try alloc.alloc(Value, 1); defer alloc.free(r0); r0[0] = .{ .text = "alpha" }; const r1 = try alloc.alloc(Value, 1); defer alloc.free(r1); r1[0] = .{ .text = "beta" }; rows[0] = r0;
rows[1] = r1; const cols = [_]Column{.{ .name = "s", .kind = .str }}; const t = try Table.build(alloc, &cols, &rows); defer t.destroy(alloc); try std.testing.expectEqualStrings("alpha", t.data[0].strs.at(0));
const v = [_]Value{.{ .text = "patched-alpha" }}; try std.testing.expect(t.patchRow(0, &v)); try std.testing.expectEqualStrings("patched-alpha", t.data[0].strs.at(0)); try std.testing.expectEqualStrings("beta", t.data[0].strs.at(1));
try std.testing.expect(t.data[0].strs.patched_owner == null); try std.testing.expect(t.data[0].strs.patched.len > 0); }
