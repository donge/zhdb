const std = @import("std");

/// A small compiled backtracking regex engine. The supported syntax matches
/// the regex module in zhdb-support: literals, escapes, classes, groups,
/// anchors, `.`, `?`, `*`, and `+`.
pub const Op = union(enum) {
    ch: u8,
    any,
    line_tail,
    until: u8,
    capture_until: struct { slot: u8, ch: u8 },
    class: struct { neg: bool, bits: [32]u8 },
    save: u8,
    split: [2]u32,
    jmp: u32,
    bol,
    eol,
    match,
};

const absent = std.math.maxInt(usize);
const Caps = [18]usize;

pub const Regex = struct {
    ops: []Op,
    anchored_start: bool = false,

    pub fn compile(alloc: std.mem.Allocator, pattern: []const u8) !Regex {
        var c = Compiler{ .p = .{ .ops = .empty }, .pat = pattern, .alloc = alloc };
        errdefer c.p.ops.deinit(alloc);
        c.parseSeq();
        if (c.err) return error.OutOfMemory;
        if (c.p.ncap > 9) return error.UnsupportedPattern;
        _ = c.emit(.match);
        if (c.err) return error.OutOfMemory;
        const ops = try c.p.ops.toOwnedSlice(alloc);
        // [^d]+ followed by its delimiter has exactly one possible end.
        // Keep interior instructions reachable from other branch targets.
        for (ops, 0..) |op, i| {
            if (op != .class or !op.class.neg or i + 2 >= ops.len) continue;
            if (ops[i + 1] != .split or ops[i + 1].split[0] != i or ops[i + 1].split[1] != i + 2) continue;
            var j = i + 2;
            while (j < ops.len and ops[j] == .save) j += 1;
            if (j == ops.len or ops[j] != .ch) continue;
            var bits: [32]u8 = @splat(0);
            addBit(&bits, ops[j].ch);
            if (!std.mem.eql(u8, &bits, &op.class.bits)) continue;
            ops[i] = .{ .until = ops[j].ch };
            if (i > 0 and j == i + 3 and ops[i - 1] == .save) {
                const slot = ops[i - 1].save;
                if (slot % 2 == 0 and ops[i + 2].save == slot + 1)
                    ops[i - 1] = .{ .capture_until = .{ .slot = slot, .ch = ops[j].ch } };
            }
        }
        return .{
            .ops = ops,
            .anchored_start = ops.len > 0 and ops[0] == .bol,
        };
    }

    pub fn deinit(self: *Regex, alloc: std.mem.Allocator) void {
        alloc.free(self.ops);
        self.* = undefined;
    }

    /// Replace the first match of `self` in `text` and return a view of the
    /// result. When the replacement is a single capture group covering the
    /// whole match, the result borrows `text` without allocating. Returns null
    /// when there is no match (SQL callers keep the original source).
    pub fn replaceView(self: *const Regex, alloc: std.mem.Allocator, text: []const u8, replacement: []const u8) !?[]const u8 {
        return self.render(alloc, text, replacement, true);
    }

    /// Owned-string variant used by callers that need to free the result.
    pub fn replace(self: *const Regex, alloc: std.mem.Allocator, text: []const u8, replacement: []const u8) !?[]u8 {
        return self.render(alloc, text, replacement, false);
    }

    fn render(self: *const Regex, alloc: std.mem.Allocator, text: []const u8, replacement: []const u8, comptime borrow: bool) !?(if (borrow) []const u8 else []u8) {
        var caps: Caps = @splat(absent);
        var start: usize = 0;
        const last = if (self.anchored_start) 0 else text.len;
        const end = while (start <= last) : (start += 1) {
            var runner = Runner{ .prog = self.ops, .text = text, .caps = &caps, .limit = 20_000 };
            if (runner.run(0, start)) |e| break e;
        } else return null;
        if (borrow and replacement.len == 2 and replacement[0] == '\\' and replacement[1] >= '1' and replacement[1] <= '9' and
            start == 0 and end == text.len)
        {
            const g: usize = replacement[1] - '0';
            const cs = caps[(g - 1) * 2];
            const ce = caps[(g - 1) * 2 + 1];
            if (cs <= ce and ce <= text.len) return text[cs..ce];
            return "";
        }
        var out = std.ArrayList(u8).empty;
        defer out.deinit(alloc);
        try out.appendSlice(alloc, text[0..start]);
        var i: usize = 0;
        while (i < replacement.len) : (i += 1) {
            const ch = replacement[i];
            if (ch == '\\' and i + 1 < replacement.len and replacement[i + 1] >= '0' and replacement[i + 1] <= '9') {
                const g: usize = replacement[i + 1] - '0';
                i += 1;
                if (g > 0 and g <= 9) {
                    const cs = caps[(g - 1) * 2];
                    const ce = caps[(g - 1) * 2 + 1];
                    if (cs <= ce and ce <= text.len) {
                        try out.appendSlice(alloc, text[cs..ce]);
                    }
                }
                continue;
            }
            try out.append(alloc, ch);
        }
        try out.appendSlice(alloc, text[end..]);
        return try out.toOwnedSlice(alloc);
    }
};

const Prog = struct {
    ops: std.ArrayList(Op),
    ncap: u8 = 0,
};

fn addBit(bits: *[32]u8, c: u8) void {
    bits[c / 8] |= @as(u8, 1) << @intCast(c % 8);
}

fn hasBit(bits: *const [32]u8, c: u8) bool {
    return (bits[c / 8] >> @intCast(c % 8)) & 1 != 0;
}

const Compiler = struct {
    p: Prog,
    pat: []const u8,
    i: usize = 0,
    alloc: std.mem.Allocator,
    err: bool = false,

    fn emit(self: *Compiler, op: Op) u32 {
        const pc: u32 = @intCast(self.p.ops.items.len);
        self.p.ops.append(self.alloc, op) catch {
            self.err = true;
        };
        return pc;
    }

    fn peek(self: *Compiler) ?u8 {
        if (self.i >= self.pat.len) return null;
        return self.pat[self.i];
    }

    fn parseClass(self: *Compiler) Op {
        self.i += 1;
        var bits: [32]u8 = @splat(0);
        var neg = false;
        if (self.peek() == @as(u8, '^')) {
            neg = true;
            self.i += 1;
        }
        var first = true;
        while (self.i < self.pat.len) {
            const c = self.pat[self.i];
            if (c == ']' and !first) {
                self.i += 1;
                break;
            }
            first = false;
            var lo = c;
            if (c == '\\' and self.i + 1 < self.pat.len) {
                self.i += 1;
                lo = self.classEscape(self.pat[self.i]);
            }
            self.i += 1;
            if (self.i + 1 < self.pat.len and self.pat[self.i] == '-' and self.pat[self.i + 1] != ']') {
                var hi = self.pat[self.i + 1];
                self.i += 2;
                if (hi == '\\' and self.i < self.pat.len) {
                    hi = self.classEscape(self.pat[self.i]);
                    self.i += 1;
                }
                var x: u16 = lo;
                while (x <= hi) : (x += 1) addBit(&bits, @intCast(x));
            } else {
                addBit(&bits, lo);
            }
        }
        return .{ .class = .{ .neg = neg, .bits = bits } };
    }

    fn classEscape(self: *Compiler, c: u8) u8 {
        _ = self;
        return switch (c) {
            'n' => '\n',
            't' => '\t',
            'r' => '\r',
            else => c,
        };
    }

    fn parseAtom(self: *Compiler) void {
        const c = self.peek() orelse return;
        switch (c) {
            '(' => {
                self.i += 1;
                var cap = true;
                if (self.i + 1 < self.pat.len and self.pat[self.i] == '?' and self.pat[self.i + 1] == ':') {
                    cap = false;
                    self.i += 2;
                }
                var slot: u8 = 0;
                if (cap) {
                    self.p.ncap += 1;
                    slot = self.p.ncap;
                    _ = self.emit(.{ .save = slot * 2 - 2 });
                }
                self.parseSeq();
                if (cap) _ = self.emit(.{ .save = slot * 2 - 1 });
            },
            '[' => _ = self.emit(self.parseClass()),
            '.' => {
                self.i += 1;
                _ = self.emit(.any);
            },
            '^' => {
                self.i += 1;
                _ = self.emit(.bol);
            },
            '$' => {
                self.i += 1;
                _ = self.emit(.eol);
            },
            '\\' => {
                self.i += 1;
                if (self.peek()) |e| {
                    self.i += 1;
                    switch (e) {
                        'd' => {
                            var bits: [32]u8 = @splat(0);
                            var x: u16 = '0';
                            while (x <= '9') : (x += 1) addBit(&bits, @intCast(x));
                            _ = self.emit(.{ .class = .{ .neg = false, .bits = bits } });
                        },
                        'w' => {
                            var bits: [32]u8 = @splat(0);
                            var x: u16 = 'a';
                            while (x <= 'z') : (x += 1) addBit(&bits, @intCast(x));
                            x = 'A';
                            while (x <= 'Z') : (x += 1) addBit(&bits, @intCast(x));
                            x = '0';
                            while (x <= '9') : (x += 1) addBit(&bits, @intCast(x));
                            addBit(&bits, '_');
                            _ = self.emit(.{ .class = .{ .neg = false, .bits = bits } });
                        },
                        's' => {
                            var bits: [32]u8 = @splat(0);
                            addBit(&bits, ' ');
                            addBit(&bits, '\t');
                            addBit(&bits, '\n');
                            addBit(&bits, '\r');
                            _ = self.emit(.{ .class = .{ .neg = false, .bits = bits } });
                        },
                        else => _ = self.emit(.{ .ch = self.classEscape(e) }),
                    }
                }
            },
            else => {
                self.i += 1;
                _ = self.emit(.{ .ch = c });
            },
        }
    }

    fn parseSeq(self: *Compiler) void {
        while (self.i < self.pat.len) {
            const c = self.pat[self.i];
            if (c == ')') {
                self.i += 1;
                return;
            }
            if (c == '?' or c == '*' or c == '+') {
                self.i += 1;
                continue;
            }
            const atom_pc: u32 = @intCast(self.p.ops.items.len);
            self.parseAtom();
            const q = self.peek() orelse return;
            switch (q) {
                '?', '*' => {
                    self.i += 1;
                    // A final .*$ can only succeed by consuming the entire
                    // remainder. No shorter match can satisfy the end anchor.
                    if (q == '*' and self.p.ops.items.len == atom_pc + 1 and self.p.ops.items[atom_pc] == .any and
                        std.mem.eql(u8, self.pat[self.i..], "$"))
                    {
                        self.p.ops.items[atom_pc] = .line_tail;
                        self.i += 1;
                        return;
                    }
                    // Inserting a split before the atom shifts all its internal
                    // branch targets, including jumps to the end of the body.
                    const end = self.emit(.match);
                    if (self.err) return;
                    const ops = self.p.ops.items;
                    @memmove(ops[atom_pc + 1 ..], ops[atom_pc..end]);
                    for (ops[atom_pc + 1 ..]) |*op| switch (op.*) {
                        .split => |*targets| {
                            targets[0] += 1;
                            targets[1] += 1;
                        },
                        .jmp => |*target| target.* += 1,
                        else => {},
                    };
                    ops[atom_pc] = .{ .split = .{ atom_pc + 1, end + 1 + @as(u32, @intFromBool(q == '*')) } };
                    if (q == '*') _ = self.emit(.{ .jmp = atom_pc });
                },
                '+' => {
                    self.i += 1;
                    _ = self.emit(.{ .split = .{ atom_pc, @intCast(self.p.ops.items.len + 1) } });
                },
                else => {},
            }
        }
    }
};

const Runner = struct {
    prog: []const Op,
    text: []const u8,
    caps: *Caps,
    steps: usize = 0,
    limit: usize,

    fn run(self: *Runner, pc: usize, pos: usize) ?usize {
        self.steps += 1;
        if (self.steps > self.limit) return null;
        var p = pc;
        var s = pos;
        while (true) {
            self.steps += 1;
            if (self.steps > self.limit) return null;
            switch (self.prog[p]) {
                .ch => |c| {
                    if (s >= self.text.len or self.text[s] != c) return null;
                    s += 1;
                    p += 1;
                },
                .capture_until => |c| {
                    // Charge the skipped save, call, delimiter and scan against the step limit.
                    self.steps += 2;
                    const n = std.mem.indexOfScalar(u8, self.text[s..], c.ch) orelse return null;
                    if (n == 0) return null;
                    self.steps += 2;
                    const end = self.run(p + 5, s + n + 1) orelse return null;
                    if (self.caps[c.slot] == absent) {
                        self.caps[c.slot] = s;
                        self.caps[c.slot + 1] = s + n;
                    }
                    return end;
                },
                .until => |ch| {
                    const n = std.mem.indexOfScalar(u8, self.text[s..], ch) orelse return null;
                    if (n == 0) return null;
                    s += n;
                    p += 2;
                },
                .line_tail => {
                    if (std.mem.indexOfScalar(u8, self.text[s..], '\n') != null) return null;
                    s = self.text.len;
                    p += 1;
                },
                .any => {
                    if (s >= self.text.len or self.text[s] == '\n') return null;
                    s += 1;
                    p += 1;
                },
                .class => |cl| {
                    if (s >= self.text.len) return null;
                    const in = hasBit(&cl.bits, self.text[s]);
                    if (in == cl.neg) return null;
                    s += 1;
                    p += 1;
                },
                .save => |slot| {
                    // Only successful paths unwind here. The deepest save wins for repeated groups.
                    const end = self.run(p + 1, s) orelse return null;
                    if (self.caps[slot] == absent) self.caps[slot] = s;
                    return end;
                },
                .split => |t| {
                    // A failed literal branch costs a call and one instruction.
                    const first = self.prog[t[0]];
                    if (first == .ch and (s >= self.text.len or self.text[s] != first.ch)) {
                        self.steps += 2;
                    } else if (self.run(t[0], s)) |e| return e;
                    p = t[1];
                },
                .jmp => |t| p = t,
                .bol => {
                    if (s != 0) return null;
                    p += 1;
                },
                .eol => {
                    if (s != self.text.len) return null;
                    p += 1;
                },
                .match => return s,
            }
        }
    }
};

test "compiled regexp_replace captures a group" {
    const a = std.testing.allocator;
    var re = try Regex.compile(a, "^([a-z]+)://(?:www\\.)?([^/]+)/.*$");
    defer re.deinit(a);
    const got = try re.replace(a, "https://www.example.com/path?q=1", "\\2");
    defer if (got) |g| a.free(g);
    try std.testing.expectEqualStrings("example.com", got.?);
    const miss = try re.replace(a, "no url here", "\\2");
    try std.testing.expect(miss == null);
}

test "compiled regexp_replace partial match preserves prefix and suffix" {
    const a = std.testing.allocator;
    var re = try Regex.compile(a, "[0-9]+");
    defer re.deinit(a);
    const got = try re.replace(a, "a12b", "X");
    defer if (got) |g| a.free(g);
    try std.testing.expectEqualStrings("aXb", got.?);
}

test "anchored wildcard tail handles empty, multiline and long inputs" {
    const a = std.testing.allocator;
    var re = try Regex.compile(a, "^(x).*$");
    defer re.deinit(a);
    try std.testing.expectEqualStrings("x", (try re.replaceView(a, "x", "\\1")).?);
    try std.testing.expect(try re.replaceView(a, "xabc\ndef", "\\1") == null);
    try std.testing.expectEqualStrings("x", (try re.replaceView(a, &@as([65536]u8, @splat('x')), "\\1")).?);
}

test "delimiter scan preserves captures and requires a nonempty run" {
    const a = std.testing.allocator;
    var re = try Regex.compile(a, "^([^:]+):.*$");
    defer re.deinit(a);
    try std.testing.expectEqualStrings("ab", (try re.replaceView(a, "ab:c:d", "\\1")).?);
    try std.testing.expect(try re.replaceView(a, ":c", "\\1") == null);
    try std.testing.expect(try re.replaceView(a, "abc", "\\1") == null);
    var repeated = try Regex.compile(a, "^(?:([^:]+):)+end$");
    defer repeated.deinit(a);
    try std.testing.expectEqualStrings("bc", (try repeated.replaceView(a, "a:bc:end", "\\1")).?);
}

test "owned and borrowed replacements handle absent and ninth captures" {
    const a = std.testing.allocator;
    var re = try Regex.compile(a, "^(a)?(b)(c)(d)(e)(f)(g)(h)(i)$");
    defer re.deinit(a);
    const owned = (try re.replace(a, "bcdefghi", "\\1-\\9")).?;
    defer a.free(owned);
    try std.testing.expectEqualStrings("-i", owned);
    try std.testing.expectEqualStrings("i", (try re.replaceView(a, "abcdefghi", "\\9")).?);
}

test "nested repetition keeps internal branch targets" {
    const a = std.testing.allocator;
    var re = try Regex.compile(a, "^(ab+c)?(d)$");
    defer re.deinit(a);
    try std.testing.expectEqualStrings("abbbc", (try re.replaceView(a, "abbbcd", "\\1")) orelse "");
    try std.testing.expectEqualStrings("d", (try re.replaceView(a, "d", "\\2")) orelse "");
    var repeated = try Regex.compile(a, "^(?:ab?c)*(d)$");
    defer repeated.deinit(a);
    try std.testing.expectEqualStrings("d", (try repeated.replaceView(a, "acabcd", "\\1")) orelse "");
    var inner = try Regex.compile(a, "^(ab*c)?d$");
    defer inner.deinit(a);
    try std.testing.expectEqualStrings("abbc", (try inner.replaceView(a, "abbcd", "\\1")) orelse "");
}

test "failed starts discard captures and repeated groups keep the last match" {
    const a = std.testing.allocator;
    var re = try Regex.compile(a, "(a)?([bc])+d");
    defer re.deinit(a);
    const out = (try re.replace(a, "abXbcd", "<\\1-\\2>")).?;
    defer a.free(out);
    try std.testing.expectEqualStrings("abX<-c>", out);
}

test "optional literal preserves fallback and charges failed branch" {
    const a = std.testing.allocator;
    var re = try Regex.compile(a, "a?a");
    defer re.deinit(a);
    var caps: Caps = @splat(absent);
    var runner = Runner{ .prog = re.ops, .text = "a", .caps = &caps, .limit = 20 };
    try std.testing.expectEqual(@as(?usize, 1), runner.run(0, 0));
    runner.text = "b";
    runner.steps = 0;
    try std.testing.expect(runner.run(0, 0) == null);
    try std.testing.expectEqual(@as(usize, 5), runner.steps);
}
