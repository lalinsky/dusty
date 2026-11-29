//! An arena allocator that reuses freed memory.
//!
//! Like `std.heap.ArenaAllocator`, it hands out memory by bumping a pointer
//! and gives it all back at once. Unlike it, a freed chunk of `min_hole`
//! bytes or more, such as the old buffer of a list that grew, is kept on a
//! size-binned free list and filled by later allocations.
//!
//! Allocations bump `cur` through the active region. Once that is a reused
//! chunk, the untouched rest of the buffer waits as the reserve (`rcur`),
//! for requests too large for the freed chunks.
//!
//! Not thread-safe.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

const Arena = @This();

child: Allocator,
cur: usize = 0,
end: usize = 0,
rcur: usize = 0,
rend: usize = 0,
/// The caller's buffer, from `initBuffer`.
fixed: []u8 = &.{},
buffers: ?*Buf = null,
/// The buffer `initCapacity` took, the last on `buffers`.
initial: ?*Buf = null,
capacity: usize = 0,
/// Sets the size of the next buffer, half of what there is so far.
general_capacity: usize = 0,
/// Bytes handed out and not freed since the last reset, and the most
/// there were.
live: usize = 0,
peak: usize = 0,
/// The buffer `retain_with_limit` merged into last.
merged: ?*Buf = null,
bins: [bin_count]?*Hole = @splat(null),
/// A bit for each bin that has holes.
mask: Mask = 0,

const min_hole = 256;
/// Bin 0 holds holes of `min_hole` up to twice that, each next one doubles,
/// and the last takes everything larger.
const bin_count = 8;
const min_bin = std.math.log2_int(usize, min_hole);
const Mask = u8;
const Bin = std.math.Log2Int(Mask);
const first_buf = 4096;

comptime {
    std.debug.assert(@sizeOf(Hole) <= min_hole);
    std.debug.assert(@bitSizeOf(Mask) == bin_count);
}

const Buf = struct { next: ?*Buf, len: usize };
const Hole = struct { next: ?*Hole, len: usize };

pub const ResetMode = union(enum) {
    /// Back to how the arena was initialized, giving the child allocator
    /// everything taken from it since.
    initial,
    /// Keeps every buffer for the allocations to come.
    retain_capacity,
    /// Keeps at most this many bytes, counting what the arena was
    /// initialized with. What it grew by is merged into one buffer, so
    /// lists that grow the same way next time grow in place.
    retain_with_limit: usize,
};

pub fn init(child: Allocator) Arena {
    return .{ .child = child };
}

/// Starts with a buffer of `size` usable bytes taken from `child`.
pub fn initCapacity(child: Allocator, size: usize) Allocator.Error!Arena {
    var self = init(child);
    if (size == 0) return self;
    const total = std.math.add(usize, size, @sizeOf(Buf)) catch return error.OutOfMemory;
    _ = self.newBuf(total, @returnAddress()) orelse return error.OutOfMemory;
    self.initial = self.buffers;
    self.general_capacity = total;
    self.startOver();
    return self;
}

/// Starts with `buffer`, which the caller owns and must keep alive.
pub fn initBuffer(child: Allocator, buffer: []u8) Arena {
    var self = init(child);
    self.fixed = buffer;
    self.general_capacity = buffer.len;
    self.startOver();
    return self;
}

pub fn deinit(self: *Arena) void {
    self.freeBuffers(null);
    self.* = undefined;
}

pub fn reset(self: *Arena, mode: ResetMode) void {
    switch (mode) {
        .initial => if (self.buffers != self.initial) {
            self.freeBuffers(self.initial);
            self.merged = null;
            self.general_capacity = self.capacity + self.fixed.len;
        },
        .retain_capacity => {},
        .retain_with_limit => |limit| self.retainWithLimit(limit),
    }
    self.startOver();
}

/// Bytes the arena holds, in use or not.
pub fn queryCapacity(self: *const Arena) usize {
    return self.capacity + self.fixed.len;
}

pub fn allocator(self: *Arena) Allocator {
    return .{ .ptr = self, .vtable = &.{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    } };
}

fn newBuf(self: *Arena, size: usize, ra: usize) ?[*]u8 {
    const raw = self.child.rawAlloc(size, .of(Buf), ra) orelse return null;
    const b: *Buf = @ptrCast(@alignCast(raw));
    b.* = .{ .next = self.buffers, .len = size };
    self.buffers = b;
    self.capacity += size;
    return raw;
}

fn retainWithLimit(self: *Arena, limit: usize) void {
    const base = self.fixed.len + if (self.initial) |b| b.len else 0;
    var count: usize = 0;
    var grown: usize = 0;
    var it = self.buffers;
    while (it) |b| : (it = b.next) {
        if (b == self.initial) continue;
        count += 1;
        grown += b.len;
    }
    if (count == 0 or (count == 1 and base + grown <= limit)) return;
    // Sized for the most that was in use rather than for every buffer the
    // arena grew through. Bytes lost to padding and small frees are not
    // counted, so if that was too little, the next time it is everything.
    var size = grown;
    if (self.merged == null or !self.holds(self.merged.?)) {
        size = @min(size, (self.peak -| base) + @sizeOf(Buf));
    }
    size = @min(size, limit -| base);
    self.freeBuffers(self.initial);
    self.merged = null;
    // Without it the arena only grows again, so a failure is no worse.
    if (size >= first_buf and self.newBuf(size, @returnAddress()) != null) {
        self.merged = self.buffers;
    }
    self.general_capacity = self.capacity + self.fixed.len;
}

fn holds(self: *const Arena, buf: *Buf) bool {
    var it = self.buffers;
    while (it) |b| : (it = b.next) if (b == buf) return true;
    return false;
}

fn freeBuffers(self: *Arena, keep: ?*Buf) void {
    var it = self.buffers;
    while (it) |b| {
        it = b.next;
        if (b == keep) continue;
        const raw: [*]u8 = @ptrCast(b);
        self.child.rawFree(raw[0..b.len], .of(Buf), @returnAddress());
    }
    self.buffers = keep;
    self.capacity = 0;
    if (keep) |b| {
        b.next = null;
        self.capacity = b.len;
    }
}

/// Makes all the memory the arena holds free again: one buffer is the
/// active region, the others are holes.
fn startOver(self: *Arena) void {
    if (self.mask != 0) {
        self.bins = @splat(null);
        self.mask = 0;
    }
    self.cur = 0;
    self.end = 0;
    self.rcur = 0;
    self.rend = 0;
    self.live = 0;
    self.peak = 0;
    if (self.fixed.len != 0) {
        self.cur = @intFromPtr(self.fixed.ptr);
        self.end = self.cur + self.fixed.len;
    }
    var it = self.buffers;
    while (it) |b| : (it = b.next) {
        const start = @intFromPtr(b) + @sizeOf(Buf);
        const len = b.len - @sizeOf(Buf);
        if (self.end == 0) {
            self.cur = start;
            self.end = start + len;
        } else self.pushHole(start, len);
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

fn hasReserve(self: *const Arena) bool {
    return self.rcur < self.rend;
}

/// What is left of the active region becomes the reserve, or a hole if
/// there is a reserve already.
fn retireActive(self: *Arena) void {
    if (self.hasReserve()) {
        self.pushHole(self.cur, self.end - self.cur);
    } else {
        self.rcur = self.cur;
        self.rend = self.end;
    }
}

/// Makes `start..end` the active region and takes `n` bytes from it.
fn activate(self: *Arena, start: usize, end: usize, n: usize, alignment: Alignment) [*]u8 {
    const aligned = alignment.forward(start);
    self.cur = aligned + n;
    self.end = end;
    return @ptrFromInt(aligned);
}

fn alloc(ctx: *anyopaque, n: usize, alignment: Alignment, ra: usize) ?[*]u8 {
    const self: *Arena = @ptrCast(@alignCast(ctx));
    const start = alignment.forward(self.cur);
    if (start +| n > self.end) {
        @branchHint(.unlikely);
        const p = self.allocSlow(n, alignment, ra) orelse return null;
        self.track(self.live + n);
        return p;
    }
    self.cur = start + n;
    self.track(self.live + n);
    return @ptrFromInt(start);
}

inline fn track(self: *Arena, live: usize) void {
    self.live = live;
    self.peak = @max(self.peak, live);
}

/// Tries a hole, then the reserve, then the child allocator.
fn allocSlow(self: *Arena, n: usize, alignment: Alignment, ra: usize) ?[*]u8 {
    @branchHint(.cold);
    const need = std.math.add(usize, n, alignment.toByteUnits() - 1) catch return null;
    const own = std.math.add(usize, need, @sizeOf(Buf)) catch return null;

    if (self.popSmallestFit(n, need, alignment)) |hole| {
        self.retireActive();
        const start = @intFromPtr(hole);
        return self.activate(start, start + hole.len, n, alignment);
    }

    if (self.hasReserve()) {
        const start = alignment.forward(self.rcur);
        if (start +| n <= self.rend) {
            // A large one leaves the active hole to the small ones.
            if (n >= min_hole) {
                self.rcur = start + n;
                return @ptrFromInt(start);
            }
            self.pushHole(self.cur, self.end - self.cur);
            const rend = self.rend;
            self.rcur = 0;
            self.rend = 0;
            return self.activate(start, rend, n, alignment);
        }
    }

    const general = @max(first_buf, self.general_capacity / 2);
    if (own >= general / 2) {
        // Gets a buffer of its own, and the active region stays.
        const raw = self.newBuf(own, ra) orelse return null;
        return @ptrFromInt(alignment.forward(@intFromPtr(raw) + @sizeOf(Buf)));
    }
    const raw = self.newBuf(general, ra) orelse return null;
    self.general_capacity += general;
    self.pushHole(self.cur, self.end - self.cur);
    self.pushHole(self.rcur, self.rend - self.rcur);
    self.rcur = 0;
    self.rend = 0;
    const start = @intFromPtr(raw);
    return self.activate(start + @sizeOf(Buf), start + general, n, alignment);
}

fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) bool {
    _ = alignment;
    _ = ra;
    const self: *Arena = @ptrCast(@alignCast(ctx));
    const start = @intFromPtr(memory.ptr);
    const old_end = start + memory.len;
    if (old_end == self.cur) {
        if (start +| new_len > self.end) return false;
        self.cur = start + new_len;
    } else if (old_end == self.rcur) {
        if (start +| new_len > self.rend) return false;
        self.rcur = start + new_len;
    } else {
        if (new_len > memory.len) return false;
        self.pushHole(start + new_len, memory.len - new_len);
    }
    self.track(self.live - memory.len + new_len);
    return true;
}

fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) ?[*]u8 {
    return if (resize(ctx, memory, alignment, new_len, ra)) memory.ptr else null;
}

fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ra: usize) void {
    _ = alignment;
    _ = ra;
    const self: *Arena = @ptrCast(@alignCast(ctx));
    self.live -= memory.len;
    const start = @intFromPtr(memory.ptr);
    const old_end = start + memory.len;
    if (old_end == self.cur) {
        self.cur = start;
    } else if (old_end == self.rcur) {
        self.rcur = start;
    } else if (memory.len < min_hole) {
        return;
    } else if (self.hasReserve()) {
        self.pushHole(start, memory.len);
    } else {
        // The first hole is filled right away.
        self.retireActive();
        self.cur = start;
        self.end = old_end;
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
            7 => .initial,
            3, 5 => .{ .retain_with_limit = 64 * 1024 },
            else => .retain_capacity,
        });
    }
}

test "initCapacity serves the hinted size from one child allocation" {
    var counting: CountingChild = .{ .inner = std.testing.allocator };
    var arena: Arena = try .initCapacity(counting.allocator(), 16 * 1024);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]ResetMode{ .retain_capacity, .initial, .initial }) |mode| {
        for (0..160) |_| _ = try a.alloc(u8, 100);
        try std.testing.expectEqual(1, counting.allocs);
        arena.reset(mode);
    }
    // What it grew by is given back, the initial buffer is not.
    const initial = arena.queryCapacity();
    _ = try a.alloc(u8, 100_000);
    arena.reset(.initial);
    try std.testing.expectEqual(initial, arena.queryCapacity());
    _ = try a.alloc(u8, 16 * 1024);
    try std.testing.expectEqual(2, counting.allocs);
}

test "initBuffer uses the caller's buffer first and goes back to it on reset" {
    var counting: CountingChild = .{ .inner = std.testing.allocator };
    var storage: [8192]u8 align(16) = undefined;
    var arena: Arena = .initBuffer(counting.allocator(), &storage);
    defer arena.deinit();
    const a = arena.allocator();
    const lo = @intFromPtr(&storage);
    for (0..3) |_| {
        const p = try a.alloc(u8, 4000);
        try std.testing.expect(@intFromPtr(p.ptr) >= lo and @intFromPtr(p.ptr) + 4000 <= lo + storage.len);
        try std.testing.expectEqual(0, counting.allocs);
        arena.reset(.initial);
    }
    // Overflow goes to the child, and is kept or given back.
    _ = try a.alloc(u8, 100_000);
    try std.testing.expect(arena.queryCapacity() > 100_000);
    arena.reset(.retain_capacity);
    try std.testing.expect(arena.queryCapacity() > 100_000);
    arena.reset(.initial);
    try std.testing.expectEqual(8192, arena.queryCapacity());
}

test "retain_capacity stops asking the child, initial gives everything back" {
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
    arena.reset(.initial);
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
    var storage: [8192]u8 align(16) = undefined;
    var arena: Arena = .initBuffer(counting.allocator(), &storage);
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
            // Once out of the caller's buffer, and not again.
            try std.testing.expect(copies <= 2);
        }
        const grown = arena.queryCapacity();
        arena.reset(.{ .retain_with_limit = 1024 * 1024 });
        // Sized for what was in use, not for every buffer it grew through.
        if (round == 0) try std.testing.expect(arena.queryCapacity() < grown);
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

test "a size that overflows the address space is out of memory" {
    var storage: [4096]u8 = undefined;
    var arena: Arena = .initBuffer(std.testing.failing_allocator, &storage);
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

test "retain_capacity finds a large hole wherever it is on the list" {
    var arena: Arena = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The first rounds may still add a buffer, after that the large one has
    // to be found behind the smaller holes.
    var capacity: usize = 0;
    for (0..10) |round| {
        for (0..6) |_| _ = try a.alloc(u8, 40 * 1024);
        _ = try a.alloc(u8, 200 * 1024);
        if (round >= 4) try std.testing.expectEqual(capacity, arena.queryCapacity());
        capacity = arena.queryCapacity();
        arena.reset(.retain_capacity);
    }
}
