//! An arena allocator that reuses freed memory.
//!
//! Like `std.heap.ArenaAllocator`, it hands out memory by bumping a pointer
//! and gives it all back at once, and it takes buffers from the child
//! allocator the same way, each half again as large as the last and the
//! allocation together. Unlike it, a freed chunk of `min_hole` bytes or
//! more, such as the old buffer of a list that grew, is kept on a
//! size-binned free list and filled by later allocations.
//!
//! Allocations of `min_large` bytes or more bump through the large region,
//! the newest buffer, where the last one can grow in place. Smaller ones
//! bump through the small region, which is a freed chunk when there is one
//! and a slice off the top of the large region otherwise, so they don't
//! land right after an allocation that is still growing.
//!
//! Not thread-safe.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

const Arena = @This();

child: Allocator,
/// The small region.
cur: usize = 0,
end: usize = 0,
/// The large region.
lcur: usize = 0,
lend: usize = 0,
/// Newest first, so the first is the one the next grows from.
buffers: ?*Buf = null,
bins: [bin_count]?*Hole = @splat(null),
/// A bit for each bin that has holes.
mask: Mask = 0,
/// Holes were added since they were last merged.
unmerged: bool = false,

/// The smallest freed chunk the arena keeps for reuse.
const min_hole = 128;
/// The smallest allocation that goes to the large region.
const min_large = 256;
/// Bin 0 holds holes of `min_hole` up to twice that, each next one doubles,
/// and the last takes everything larger.
const bin_count = 8;
const min_bin = std.math.log2_int(usize, min_hole);
const Mask = u8;
const Bin = std.math.Log2Int(Mask);
/// How much of the large region the small one takes at a time.
const small_slice = 4096;
/// The smallest buffer the arena takes from the child allocator.
const min_buffer_size = 4096;

comptime {
    std.debug.assert(@sizeOf(Hole) <= min_hole);
    std.debug.assert(@bitSizeOf(Mask) >= bin_count);
}

const Buf = struct { next: ?*Buf, len: usize };
const Hole = struct { next: ?*Hole, len: usize };

pub const ResetMode = union(enum) {
    /// Gives the child allocator everything the arena took from it.
    free_all,
    /// Keeps one buffer as large as all the arena took, which the next run
    /// like the last fits in: the largest, grown in place when the child
    /// allocator can, or a new one. The others go back to the child, so
    /// pages that were touched once don't stay resident without being needed.
    retain_capacity,
    /// Like `retain_capacity`, but the buffer kept is at most this many
    /// bytes.
    retain_with_limit: usize,
};

pub fn init(child: Allocator) Arena {
    return .{ .child = child };
}

/// Starts with a buffer of `size` bytes taken from `child`. The arena's
/// bookkeeping is part of it, so a size that matches one of the child's
/// size classes, such as a power of two, is used without waste.
pub fn initCapacity(child: Allocator, size: usize) Allocator.Error!Arena {
    var self = init(child);
    if (size <= @sizeOf(Buf)) return self;
    _ = self.newBuf(size, @returnAddress()) orelse return error.OutOfMemory;
    self.startOver();
    return self;
}

pub fn deinit(self: *Arena) void {
    self.freeBuffers(null);
    self.* = undefined;
}

pub fn reset(self: *Arena, mode: ResetMode) void {
    switch (mode) {
        .free_all => self.freeBuffers(null),
        .retain_capacity => self.retain(std.math.maxInt(usize)),
        .retain_with_limit => |limit| self.retain(limit),
    }
    self.startOver();
}

/// Bytes the arena holds, in use or not.
pub fn queryCapacity(self: *const Arena) usize {
    var capacity: usize = 0;
    var it = self.buffers;
    while (it) |b| : (it = b.next) capacity += b.len;
    return capacity;
}

pub fn allocator(self: *Arena) Allocator {
    return .{ .ptr = self, .vtable = &.{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    } };
}

/// Replaces the buffers with one as large as all of them together, but at
/// most `limit` bytes.
fn retain(self: *Arena, limit: usize) void {
    var total: usize = 0;
    var keep: ?*Buf = null;
    var it = self.buffers;
    while (it) |b| : (it = b.next) {
        total +|= b.len;
        if (b.len <= limit and (keep == null or b.len > keep.?.len)) keep = b;
    }
    const size = @min(total, limit);
    if (keep) |b| {
        const raw: [*]u8 = @ptrCast(b);
        if (b.len == size or self.child.rawResize(raw[0..b.len], .of(Buf), size, @returnAddress())) {
            b.len = size;
            self.freeBuffers(b);
            return;
        }
    }
    self.freeBuffers(null);
    if (size > @sizeOf(Buf)) _ = self.newBuf(size, @returnAddress());
}

fn newBuf(self: *Arena, size: usize, ra: usize) ?[*]u8 {
    const raw = self.child.rawAlloc(size, .of(Buf), ra) orelse return null;
    const b: *Buf = @ptrCast(@alignCast(raw));
    b.* = .{ .next = self.buffers, .len = size };
    self.buffers = b;
    return raw;
}

/// Gives the child allocator every buffer but `keep`.
fn freeBuffers(self: *Arena, keep: ?*Buf) void {
    var it = self.buffers;
    while (it) |buf| {
        it = buf.next;
        if (buf == keep) continue;
        const raw: [*]u8 = @ptrCast(buf);
        self.child.rawFree(raw[0..buf.len], .of(Buf), @returnAddress());
    }
    self.buffers = keep;
    if (keep) |b| b.next = null;
}

/// The size of the newest buffer, which the next one grows from.
fn lastSize(self: *const Arena) usize {
    return if (self.buffers) |b| b.len else 0;
}

fn usable(b: *Buf) struct { usize, usize } {
    const start = @intFromPtr(b) + @sizeOf(Buf);
    return .{ start, @intFromPtr(b) + b.len };
}

/// Makes all the memory the arena holds free again: the one buffer a reset
/// keeps is the large region, and the small region starts empty.
fn startOver(self: *Arena) void {
    if (self.mask != 0) {
        self.bins = @splat(null);
        self.mask = 0;
    }
    self.unmerged = false;
    self.cur = 0;
    self.end = 0;
    self.lcur = 0;
    self.lend = 0;
    if (self.buffers) |b| {
        std.debug.assert(b.next == null);
        self.lcur, self.lend = usable(b);
    }
}

fn binOf(len: usize) Bin {
    return @intCast(@min(bin_count - 1, std.math.log2_int(usize, len) -| min_bin));
}

fn pushHole(self: *Arena, addr: usize, len: usize) void {
    if (len < min_hole) return;
    const start = std.mem.alignForward(usize, addr, @alignOf(Hole));
    const hole_len = addr + len - start;
    if (hole_len < min_hole) return;
    const bin = binOf(hole_len);
    const hole: *Hole = @ptrFromInt(start);
    hole.* = .{ .next = self.bins[bin], .len = hole_len };
    self.bins[bin] = hole;
    self.mask |= @as(Mask, 1) << bin;
    self.unmerged = true;
}

fn popBin(self: *Arena, bin: Bin) *Hole {
    const hole = self.bins[bin].?;
    self.bins[bin] = hole.next;
    if (hole.next == null) self.mask &= ~(@as(Mask, 1) << bin);
    return hole;
}

/// Takes a hole that holds `n` bytes at `alignment`, from the smallest bin
/// that has one. `need` is `n` with the most padding the alignment can take.
fn popSmallestFit(self: *Arena, n: usize, need: usize, alignment: Alignment) ?*Hole {
    if (self.mask == 0) return null;
    // Every hole in these bins is large enough.
    const sure = std.math.log2_int_ceil(usize, need) -| min_bin;
    if (sure < bin_count) {
        const candidates = self.mask & ~((@as(Mask, 1) << @intCast(sure)) - 1);
        if (candidates != 0) return self.popBin(@intCast(@ctz(candidates)));
    }
    // Some in the bin below may be too. Only the last bin is searched to
    // the end, as nothing above it could have a larger one.
    const bin = binOf(n);
    var link: *?*Hole = &self.bins[bin];
    var tries: usize = 0;
    while (link.*) |hole| : (tries += 1) {
        if (tries == 4 and bin != bin_count - 1) break;
        const addr = @intFromPtr(hole);
        if (alignment.forward(addr) +| n <= addr + hole.len) {
            link.* = hole.next;
            if (self.bins[bin] == null) self.mask &= ~(@as(Mask, 1) << bin);
            return hole;
        }
        link = &hole.next;
    }
    return null;
}

fn alloc(ctx: *anyopaque, n: usize, alignment: Alignment, ra: usize) ?[*]u8 {
    const self: *Arena = @ptrCast(@alignCast(ctx));
    if (n < min_large) {
        const start = alignment.forward(self.cur);
        if (start + n > self.end) {
            @branchHint(.unlikely);
            return self.allocSmall(n, alignment, ra);
        }
        self.cur = start + n;
        return @ptrFromInt(start);
    }
    const start = alignment.forward(self.lcur);
    if (start +| n > self.lend) return self.allocLarge(n, alignment, ra);
    self.lcur = start + n;
    return @ptrFromInt(start);
}

/// Moves the small region to `start..end` and takes `n` bytes from it.
fn moveSmall(self: *Arena, start: usize, end: usize, n: usize, alignment: Alignment) [*]u8 {
    self.pushHole(self.cur, self.end - self.cur);
    const aligned = alignment.forward(start);
    self.cur = aligned + n;
    self.end = end;
    return @ptrFromInt(aligned);
}

/// Tries a hole, then a slice off the top of the large region.
fn allocSmall(self: *Arena, n: usize, alignment: Alignment, ra: usize) ?[*]u8 {
    @branchHint(.cold);
    const need = n + alignment.toByteUnits() - 1;
    if (self.popSmallestFit(n, need, alignment)) |hole| {
        const start = @intFromPtr(hole);
        return self.moveSmall(start, start + hole.len, n, alignment);
    }
    if (self.lend - self.lcur < need and !self.grow(need, ra)) return null;
    const end = self.lend;
    self.lend -= @min(@max(small_slice, need), self.lend - self.lcur);
    return self.moveSmall(self.lend, end, n, alignment);
}

/// Tries a hole, then the small region, then a new buffer.
fn allocLarge(self: *Arena, n: usize, alignment: Alignment, ra: usize) ?[*]u8 {
    @branchHint(.cold);
    const need = std.math.add(usize, n, alignment.toByteUnits() - 1) catch return null;
    if (self.popSmallestFit(n, need, alignment)) |hole| {
        const start = alignment.forward(@intFromPtr(hole));
        const end = @intFromPtr(hole) + hole.len;
        self.pushHole(start + n, end - (start + n));
        return @ptrFromInt(start);
    }
    {
        const start = alignment.forward(self.cur);
        if (start +| n <= self.end) {
            self.cur = start + n;
            return @ptrFromInt(start);
        }
    }
    // Merging pays off when old buffers of something that grows lie side by
    // side, which only requests large next to the buffers produce.
    if (self.unmerged and need >= self.lastSize() / 16) {
        self.coalesce();
        return alloc(self, n, alignment, ra);
    }
    if (!self.grow(need, ra)) return null;
    const start = alignment.forward(self.lcur);
    self.lcur = start + n;
    return @ptrFromInt(start);
}

/// Merges holes that touch, so freed chunks that are each too small for a
/// request can hold it together, and gives a hole that touches the large
/// region back to it. Runs only before the arena would take a new buffer.
fn coalesce(self: *Arena) void {
    var list: ?*Hole = null;
    for (&self.bins) |*bin| {
        while (bin.*) |hole| {
            bin.* = hole.next;
            hole.next = list;
            list = hole;
        }
    }
    self.mask = 0;
    var it = sortByAddress(list);
    while (it) |hole| {
        const start = @intFromPtr(hole);
        var end = start + hole.len;
        it = hole.next;
        while (it) |next| : (it = next.next) {
            if (@intFromPtr(next) != end) break;
            end += next.len;
        }
        if (end == self.lcur) {
            self.lcur = start;
        } else if (start == self.lend) {
            self.lend = end;
        } else {
            self.pushHole(start, end - start);
        }
    }
    self.unmerged = false;
}

fn sortByAddress(list: ?*Hole) ?*Hole {
    const head = list orelse return null;
    if (head.next == null) return head;
    // Split in the middle, sort both halves and merge them.
    var slow = head;
    var fast = head.next;
    while (fast) |f| {
        fast = f.next orelse break;
        fast = fast.?.next;
        slow = slow.next.?;
    }
    const second = slow.next;
    slow.next = null;
    var a = sortByAddress(head);
    var b = sortByAddress(second);
    var sorted: ?*Hole = null;
    var tail = &sorted;
    while (a != null and b != null) {
        const take = if (@intFromPtr(a.?) < @intFromPtr(b.?)) &a else &b;
        const hole = take.*.?;
        take.* = hole.next;
        tail.* = hole;
        tail = &hole.next;
    }
    tail.* = a orelse b;
    return sorted;
}

/// Makes a new buffer with room for `need` bytes the large region, sized
/// like `std.heap.ArenaAllocator` sizes its nodes: half again as large as
/// the last one and `need` together.
fn grow(self: *Arena, need: usize, ra: usize) bool {
    const own = std.math.add(usize, need, @sizeOf(Buf)) catch return false;
    const sum = std.math.add(usize, self.lastSize(), own) catch return false;
    const size = @max(min_buffer_size, std.math.add(usize, sum, sum / 2) catch sum);
    const raw = self.newBuf(size, ra) orelse return false;
    self.pushHole(self.lcur, self.lend - self.lcur);
    self.lcur = @intFromPtr(raw) + @sizeOf(Buf);
    self.lend = @intFromPtr(raw) + size;
    return true;
}

fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) bool {
    _ = alignment;
    _ = ra;
    const self: *Arena = @ptrCast(@alignCast(ctx));
    const start = @intFromPtr(memory.ptr);
    const old_end = start + memory.len;
    if (old_end == self.lcur) {
        if (start +| new_len > self.lend) return false;
        self.lcur = start + new_len;
        return true;
    }
    if (old_end == self.cur) {
        if (start +| new_len > self.end) return false;
        self.cur = start + new_len;
        return true;
    }
    if (new_len > memory.len) return false;
    self.pushHole(start + new_len, memory.len - new_len);
    return true;
}

fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) ?[*]u8 {
    return if (resize(ctx, memory, alignment, new_len, ra)) memory.ptr else null;
}

fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ra: usize) void {
    _ = alignment;
    _ = ra;
    const self: *Arena = @ptrCast(@alignCast(ctx));
    const start = @intFromPtr(memory.ptr);
    const old_end = start + memory.len;
    if (old_end == self.lcur) {
        self.lcur = start;
    } else if (old_end == self.cur) {
        self.cur = start;
    } else {
        self.pushHole(start, memory.len);
    }
}

const Live = struct { mem: []u8, alignment: Alignment, fill: u8 };

fn check(l: Live) !void {
    for (l.mem) |b| if (b != l.fill) return error.Corrupted;
    if (!l.alignment.check(@intFromPtr(l.mem.ptr))) return error.Misaligned;
}

test "random alloc/free/resize never corrupts live data" {
    const gpa = std.testing.allocator;
    var arena: Arena = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var s: u64 = 0x9E3779B97F4A7C15;
    var live: std.ArrayList(Live) = .empty;
    defer live.deinit(gpa);

    for (0..40) |round| {
        for (0..20_000) |i| {
            s = s *% 6364136223846793005 +% 1442695040888963407;
            const r = s >> 33;
            const op = r % 10;
            if (op < 5 or live.items.len == 0) {
                const big = (r >> 4) % 8 == 0;
                const len = 1 + (r >> 8) % @as(u64, if (big) 20_000 else 300);
                const al: Alignment = @enumFromInt((r >> 24) % 7);
                const p = a.rawAlloc(len, al, 0) orelse return error.OutOfMemory;
                const fill: u8 = @truncate(i *% 31 +% round);
                @memset(p[0..len], fill);
                try live.append(gpa, .{ .mem = p[0..len], .alignment = al, .fill = fill });
            } else if (op < 8) {
                const idx = (r >> 8) % live.items.len;
                const l = live.swapRemove(idx);
                try check(l);
                a.rawFree(l.mem, l.alignment, 0);
            } else {
                const idx = (r >> 8) % live.items.len;
                const l = &live.items[idx];
                try check(l.*);
                const new_len = 1 + (r >> 20) % (l.mem.len * 2);
                if (a.rawResize(l.mem, l.alignment, new_len, 0)) {
                    l.mem = l.mem.ptr[0..new_len];
                    @memset(l.mem, l.fill);
                }
            }
        }
        for (live.items) |l| try check(l);
        live.clearRetainingCapacity();
        arena.reset(switch (round % 8) {
            7 => .free_all,
            3, 5 => .{ .retain_with_limit = 64 * 1024 },
            else => .retain_capacity,
        });
    }
}

test "initCapacity serves the hinted size from one child allocation" {
    var counting: CountingChild = .{ .inner = std.testing.allocator };
    var arena: Arena = try .initCapacity(counting.allocator(), 16 * 1024);
    defer arena.deinit();
    try std.testing.expectEqual(16 * 1024, arena.queryCapacity());
    const a = arena.allocator();
    for (0..3) |_| {
        for (0..160) |_| _ = try a.alloc(u8, 100);
        try std.testing.expectEqual(1, counting.allocs);
        arena.reset(.retain_capacity);
    }
    arena.reset(.free_all);
    try std.testing.expectEqual(0, arena.queryCapacity());
}

test "retain_with_limit merges the buffers into one up to the limit" {
    var counting: CountingChild = .{ .inner = std.testing.allocator };
    var arena: Arena = .init(counting.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    for (0..3) |round| {
        const before = counting.allocs;
        for (0..2000) |_| _ = try a.alloc(u8, 100);
        if (round > 0) try std.testing.expectEqual(before, counting.allocs);
        arena.reset(.{ .retain_with_limit = 256 * 1024 });
        try std.testing.expectEqual(null, arena.buffers.?.next);
        try std.testing.expect(arena.queryCapacity() <= 256 * 1024);
    }
    arena.reset(.{ .retain_with_limit = 8192 });
    try std.testing.expectEqual(8192, arena.queryCapacity());
}

test "retain_capacity stops asking the child, free_all gives everything back" {
    var counting: CountingChild = .{ .inner = std.testing.allocator };
    var arena: Arena = .init(counting.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var steady: usize = 0;
    for (0..40) |_| {
        const before = counting.allocs;
        for (0..2000) |_| _ = try a.alloc(u8, 100);
        arena.reset(.retain_capacity);
        steady = counting.allocs - before;
    }
    try std.testing.expectEqual(0, steady);
    arena.reset(.free_all);
    try std.testing.expectEqual(0, arena.queryCapacity());
}

test "a nested arena's buffer is reused by the parent after deinit" {
    var parent: Arena = try .initCapacity(std.testing.allocator, 64 * 1024);
    defer parent.deinit();
    const before = parent.queryCapacity();
    for (0..50) |_| {
        var nested: Arena = try .initCapacity(parent.allocator(), 16 * 1024);
        for (0..100) |_| _ = try nested.allocator().alloc(u8, 150);
        _ = try parent.allocator().alloc(u8, 64);
        nested.deinit();
    }
    try std.testing.expectEqual(before, parent.queryCapacity());
}

test "retain_with_limit lets a list grow in place the next time" {
    var counting: CountingChild = .{ .inner = std.testing.allocator };
    var arena: Arena = .init(counting.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    for (0..3) |round| {
        const before = counting.allocs;
        var list: std.ArrayList(u8) = .empty;
        var copies: usize = 0;
        var last = list.items.ptr;
        for (0..64) |_| {
            try list.appendNTimes(a, 'x', 4096);
            if (list.items.ptr != last) copies += 1;
            last = list.items.ptr;
        }
        if (round > 0) {
            try std.testing.expectEqual(before, counting.allocs);
            // Only when the list is first allocated.
            try std.testing.expectEqual(1, copies);
        }
        arena.reset(.{ .retain_with_limit = 1024 * 1024 });
        try std.testing.expect(arena.queryCapacity() <= 1024 * 1024);
    }
    // What does not fit under the limit is given back.
    arena.reset(.{ .retain_with_limit = 8192 });
    try std.testing.expectEqual(8192, arena.queryCapacity());
}

const CountingChild = struct {
    inner: Allocator,
    allocs: usize = 0,
    fn allocator(c: *CountingChild) Allocator {
        return .{ .ptr = c, .vtable = &.{ .alloc = cAlloc, .resize = cResize, .remap = cRemap, .free = cFree } };
    }
    fn cAlloc(ctx: *anyopaque, n: usize, al: Alignment, ra: usize) ?[*]u8 {
        const c: *CountingChild = @ptrCast(@alignCast(ctx));
        c.allocs += 1;
        return c.inner.rawAlloc(n, al, ra);
    }
    fn cResize(ctx: *anyopaque, m: []u8, al: Alignment, n: usize, ra: usize) bool {
        const c: *CountingChild = @ptrCast(@alignCast(ctx));
        return c.inner.rawResize(m, al, n, ra);
    }
    fn cRemap(ctx: *anyopaque, m: []u8, al: Alignment, n: usize, ra: usize) ?[*]u8 {
        const c: *CountingChild = @ptrCast(@alignCast(ctx));
        return c.inner.rawRemap(m, al, n, ra);
    }
    fn cFree(ctx: *anyopaque, m: []u8, al: Alignment, ra: usize) void {
        const c: *CountingChild = @ptrCast(@alignCast(ctx));
        c.inner.rawFree(m, al, ra);
    }
};

test "a freed chunk is reused by a later request of exactly the same size" {
    var counting: CountingChild = .{ .inner = std.testing.allocator };
    var arena: Arena = .init(counting.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    _ = try a.alloc(u8, 100);
    const big = try a.alignedAlloc(u8, .@"16", 48 * 1024);
    _ = try a.alloc(u8, 100);
    const before = counting.allocs;
    a.free(big);
    for (0..10) |_| {
        const again = try a.alignedAlloc(u8, .@"16", 48 * 1024);
        _ = try a.alloc(u8, 100);
        a.free(again);
    }
    try std.testing.expectEqual(before, counting.allocs);
}

test "freed chunks below the large region's sizes are reused" {
    var arena: Arena = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Like a parser's lists, each freed after something else was allocated
    // behind it. Only the 8-byte allocations stay live.
    for (0..20_000) |_| {
        const list = try a.alloc(u8, 200);
        _ = try a.alloc(u8, 8);
        a.free(list);
    }
    try std.testing.expect(arena.queryCapacity() < 512 * 1024);
}

test "the old buffers of two lists growing in turn merge to hold the next" {
    var arena: Arena = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var x: std.ArrayList(u64) = .empty;
    var y: std.ArrayList(u64) = .empty;
    for (0..100_000) |i| {
        try x.append(a, i);
        try y.append(a, i);
    }
    // Without merging, each old buffer is too small for the next growth and
    // the arena takes about 11MB.
    try std.testing.expect(arena.queryCapacity() < 6 * 1024 * 1024);
}

test "a size that overflows the address space is out of memory" {
    var arena: Arena = try .initCapacity(std.testing.allocator, 4096);
    defer arena.deinit();
    const a = arena.allocator();
    const max = std.math.maxInt(usize);
    const p = try a.alloc(u8, 100);
    try std.testing.expectEqual(null, a.rawAlloc(max, .@"1", 0));
    try std.testing.expectEqual(null, a.rawAlloc(max - 8, .@"16", 0));
    try std.testing.expectEqual(null, a.rawAlloc(max - 64, .@"1", 0));
    try std.testing.expect(!a.rawResize(p, .@"1", max, 0));
    _ = try a.alloc(u8, 100);
    try std.testing.expect(!a.rawResize(p, .@"1", max, 0));
}

test "retain_capacity merges the buffers into one that holds the next run" {
    var counting: CountingChild = .{ .inner = std.testing.allocator };
    var arena: Arena = .init(counting.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    for (0..2000) |_| _ = try a.alloc(u8, 100);
    _ = try a.alloc(u8, 50_000);
    try std.testing.expect(arena.buffers.?.next != null);
    const capacity = arena.queryCapacity();
    arena.reset(.retain_capacity);
    try std.testing.expectEqual(null, arena.buffers.?.next);
    try std.testing.expectEqual(capacity, arena.queryCapacity());
    const before = counting.allocs;
    for (0..2000) |_| _ = try a.alloc(u8, 100);
    _ = try a.alloc(u8, 50_000);
    try std.testing.expectEqual(before, counting.allocs);
}
