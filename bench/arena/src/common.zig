//! Shared by the arena benchmarks.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

/// Monotonic time in nanoseconds.
pub fn now() u64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// Peak resident memory of this process, in KiB.
pub fn peakRss() usize {
    var ru: std.os.linux.rusage = undefined;
    _ = std.os.linux.getrusage(std.os.linux.rusage.SELF, &ru);
    return @intCast(ru.maxrss);
}

/// Wraps an allocator and counts what passes through it: bytes held now,
/// the most held, and the number of allocations.
pub const Counting = struct {
    inner: Allocator,
    live: usize = 0,
    peak: usize = 0,
    calls: usize = 0,
    pub fn allocator(c: *Counting) Allocator {
        return .{ .ptr = c, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn add(c: *Counting, n: usize) void {
        c.live += n;
        c.peak = @max(c.peak, c.live);
    }
    fn alloc(ctx: *anyopaque, n: usize, al: Alignment, ra: usize) ?[*]u8 {
        const c: *Counting = @ptrCast(@alignCast(ctx));
        const p = c.inner.rawAlloc(n, al, ra) orelse return null;
        c.calls += 1;
        c.add(n);
        return p;
    }
    fn resize(ctx: *anyopaque, m: []u8, al: Alignment, n: usize, ra: usize) bool {
        const c: *Counting = @ptrCast(@alignCast(ctx));
        if (!c.inner.rawResize(m, al, n, ra)) return false;
        c.live -= m.len;
        c.add(n);
        return true;
    }
    fn remap(ctx: *anyopaque, m: []u8, al: Alignment, n: usize, ra: usize) ?[*]u8 {
        const c: *Counting = @ptrCast(@alignCast(ctx));
        const p = c.inner.rawRemap(m, al, n, ra) orelse return null;
        c.live -= m.len;
        c.add(n);
        return p;
    }
    fn free(ctx: *anyopaque, m: []u8, al: Alignment, ra: usize) void {
        const c: *Counting = @ptrCast(@alignCast(ctx));
        c.live -= m.len;
        c.inner.rawFree(m, al, ra);
    }
};
