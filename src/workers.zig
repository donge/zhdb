// Process-wide helpers for operators with a shared atomic task cursor.
// The caller always drains the cursor too, so nested and concurrent queries
// never wait for a free slot. Only the lifetime of borrowed contexts is joined.
const std = @import("std");
const c = std.c;
const Slot = struct {
    ready: c.pthread_cond_t = .{},
    started: bool = false,
    job: ?*anyopaque = null,
    invoke: *const fn (*anyopaque) void = undefined,
    pending: *usize = undefined,

    fn loop(slot: *Slot) void {
        _ = c.pthread_mutex_lock(&lock);
        while (true) {
            while (slot.job == null) _ = c.pthread_cond_wait(&slot.ready, &lock);
            _ = c.pthread_mutex_unlock(&lock);
            slot.invoke(slot.job.?);
            _ = c.pthread_mutex_lock(&lock);
            slot.job = null;
            slot.pending.* -= 1;
            if (slot.pending.* == 0) _ = c.pthread_cond_broadcast(&done);
        }
    }
};
var lock: c.pthread_mutex_t = .{};
var done: c.pthread_cond_t = .{};
var slots: [15]Slot = @splat(.{});

pub fn count(tasks: usize) usize {
    return @min(tasks, slots.len + 1, @max(std.Thread.getCpuCount() catch 4, 1));
}

pub fn drain(n: usize, contexts: anytype, comptime run: anytype) void {
    if (n == 0) return;
    const local = @typeInfo(@TypeOf(contexts)).pointer.size == .slice;
    const first = if (local) &contexts[0] else contexts;
    if (n == 1) return run(first);
    const call = struct {
        fn invoke(ptr: *anyopaque) void {
            run(@as(@TypeOf(first), @ptrCast(@alignCast(ptr))));
        }
    };
    var pending: usize = 0;
    _ = c.pthread_mutex_lock(&lock);
    for (&slots) |*slot| {
        if (slot.job != null) continue;
        if (!slot.started) {
            const thread = std.Thread.spawn(.{ .stack_size = 1 << 20 }, Slot.loop, .{slot}) catch break;
            thread.detach();
            slot.started = true;
        }
        pending += 1;
        slot.pending = &pending;
        slot.invoke = call.invoke;
        slot.job = if (local) &contexts[pending] else first;
        _ = c.pthread_cond_signal(&slot.ready);
        if (pending == n - 1) break;
    }
    _ = c.pthread_mutex_unlock(&lock);
    run(first);
    _ = c.pthread_mutex_lock(&lock);
    while (pending != 0) _ = c.pthread_cond_wait(&done, &lock);
    _ = c.pthread_mutex_unlock(&lock);
}
