//! The simplest single-threaded bump arena, as a baseline.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const Bump = @This();

child: Allocator,
cur: usize = 0,
end: usize = 0,
buffers: ?*Buf = null,
capacity: usize = 0,
const Buf = struct { next: ?*Buf, len: usize };

pub const ResetMode = union(enum) { free_all, retain_capacity, retain_with_limit: usize };

pub fn init(child: Allocator) Bump {
    return .{ .child = child };
}
pub fn deinit(self: *Bump) void {
    self.freeAll();
}
fn freeAll(self: *Bump) void {
    var it = self.buffers;
    while (it) |b| {
        it = b.next;
        const raw: [*]u8 = @ptrCast(b);
        self.child.rawFree(raw[0..b.len], .of(Buf), @returnAddress());
    }
    self.buffers = null;
    self.capacity = 0;
    self.cur = 0;
    self.end = 0;
}
/// Like std: one buffer of the total capacity, up to the limit.
pub fn reset(self: *Bump, mode: ResetMode) bool {
    const limit: usize = switch (mode) {
        .free_all => 0,
        .retain_capacity => std.math.maxInt(usize),
        .retain_with_limit => |l| l,
    };
    const first = self.buffers orelse return true;
    if (first.next == null and first.len <= limit) {
        self.cur = @intFromPtr(first) + @sizeOf(Buf);
        return true;
    }
    const total = @min(limit, self.capacity);
    self.freeAll();
    if (total > @sizeOf(Buf)) _ = self.grow(total) orelse return false;
    return true;
}
pub fn queryCapacity(self: *const Bump) usize {
    return self.capacity;
}
pub fn allocator(self: *Bump) Allocator {
    return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
}
fn grow(self: *Bump, size: usize) ?void {
    const raw = self.child.rawAlloc(size, .of(Buf), @returnAddress()) orelse return null;
    const b: *Buf = @ptrCast(@alignCast(raw));
    b.* = .{ .next = self.buffers, .len = size };
    self.buffers = b;
    self.capacity += size;
    self.cur = @intFromPtr(raw) + @sizeOf(Buf);
    self.end = @intFromPtr(raw) + size;
}
fn alloc(ctx: *anyopaque, n: usize, alignment: Alignment, ra: usize) ?[*]u8 {
    _ = ra;
    const self: *Bump = @ptrCast(@alignCast(ctx));
    var start = alignment.forward(self.cur);
    if (start + n > self.end) {
        @branchHint(.unlikely);
        const last = if (self.buffers) |b| b.len else 0;
        const need = n + alignment.toByteUnits() + @sizeOf(Buf);
        self.grow(@max(4096, (last + need) * 3 / 2)) orelse return null;
        start = alignment.forward(self.cur);
    }
    self.cur = start + n;
    return @ptrFromInt(start);
}
fn resize(ctx: *anyopaque, m: []u8, alignment: Alignment, n: usize, ra: usize) bool {
    _ = alignment;
    _ = ra;
    const self: *Bump = @ptrCast(@alignCast(ctx));
    const p = @intFromPtr(m.ptr);
    if (p + m.len == self.cur) {
        if (p + n > self.end) return false;
        self.cur = p + n;
        return true;
    }
    return n <= m.len;
}
fn remap(ctx: *anyopaque, m: []u8, alignment: Alignment, n: usize, ra: usize) ?[*]u8 {
    return if (resize(ctx, m, alignment, n, ra)) m.ptr else null;
}
fn free(ctx: *anyopaque, m: []u8, alignment: Alignment, ra: usize) void {
    _ = alignment;
    _ = ra;
    const self: *Bump = @ptrCast(@alignCast(ctx));
    if (@intFromPtr(m.ptr) + m.len == self.cur) self.cur = @intFromPtr(m.ptr);
}
