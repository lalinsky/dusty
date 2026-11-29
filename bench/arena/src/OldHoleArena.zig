//! Arena allocator that reuses large freed chunks ("holes").
//!
//! Two bump heads:
//!   * `cur/end`   - the active region. Every allocation tries this first,
//!                   so the fast path is the same as a plain arena.
//!   * `rcur/rend` - the reserve: untouched buffer space that is set aside
//!                   while the active region is a reclaimed hole.
//!
//! `free` of a chunk >= `min_hole` bytes makes it available again: small
//! allocations are steered into holes (smallest first), which keeps the
//! reserve contiguous for the next large allocation.
//!
//! Not thread-safe.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

const HoleArena = @This();

child: Allocator,
/// Set to false to get a plain bump arena (frees of non-last chunks are dropped).
track_frees: bool = true,
/// Freed chunks smaller than this are not worth tracking.
min_hole: usize = 256,

cur: usize = 0,
end: usize = 0,
rcur: usize = 0,
rend: usize = 0,
/// Caller-owned first buffer (see `initBuffer`).
fixed: []u8 = &.{},
buffers: ?*Buf = null,
capacity: usize = 0,
general_capacity: usize = 0,
retained: usize = 0,
bins: [bin_count]?*Hole = @splat(null),
mask: Mask = 0,

/// Bin i holds holes of 2^(i + bin_shift) bytes up to twice that; the last
/// bin also holds everything larger.
pub const bin_count = 48;
pub const bin_shift = 0;
const Mask = u64;
const BinIndex = std.math.Log2Int(Mask);

fn binOf(len: usize) BinIndex {
    return @intCast(@min(bin_count - 1, @as(usize, std.math.log2_int(usize, len)) -| bin_shift));
}
const first_buf = 4096;

comptime {
    std.debug.assert(@sizeOf(Hole) <= 32);
}

const Buf = struct { next: ?*Buf, len: usize };
const Hole = struct { next: ?*Hole, len: usize };

/// Same shape as `std.heap.ArenaAllocator.ResetMode`.
pub const ResetMode = union(enum) {
    /// Releases every buffer taken from the child allocator.
    free_all,
    /// Keeps enough memory for the largest request seen so far.
    retain_capacity,
    /// Like `retain_capacity`, but keeps at most this many bytes.
    retain_with_limit: usize,
};

pub fn init(child: Allocator) HoleArena {
    return .{ .child = child };
}

/// Starts with one buffer of `size` usable bytes taken from `child`, so the
/// first allocations (and, for a nested arena, the whole lifetime if the
/// hint is good) need nothing more from it.
pub fn initCapacity(child: Allocator, size: usize) Allocator.Error!HoleArena {
    var self = init(child);
    if (size == 0) return self;
    const total = std.math.add(usize, size, @sizeOf(Buf)) catch return error.OutOfMemory;
    _ = self.newBuf(total, @returnAddress()) orelse return error.OutOfMemory;
    self.general_capacity = total;
    self.retained = total;
    self.startOver();
    return self;
}

/// Starts with `buffer`, which the caller owns and must keep alive. It is
/// used first, survives every `reset`, and is never passed to `child`.
pub fn initBuffer(child: Allocator, buffer: []u8) HoleArena {
    var self = init(child);
    self.fixed = buffer;
    self.general_capacity = buffer.len;
    self.startOver();
    return self;
}

pub fn deinit(self: *HoleArena) void {
    self.freeOwned();
    self.* = undefined;
}

fn freeOwned(self: *HoleArena) void {
    var it = self.buffers;
    while (it) |b| {
        it = b.next;
        const raw: [*]u8 = @ptrCast(b);
        self.child.rawFree(raw[0..b.len], .of(Buf), @returnAddress());
    }
    self.buffers = null;
    self.capacity = 0;
}

/// Forgets every allocation; all memory the arena holds is free again.
fn startOver(self: *HoleArena) void {
    self.bins = @splat(null);
    self.mask = 0;
    self.cur = 0;
    self.end = 0;
    self.rcur = 0;
    self.rend = 0;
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

/// Bytes the arena holds that are currently not in use.
fn unusedBytes(self: *const HoleArena) usize {
    var unused = (self.end - self.cur) + (self.rend - self.rcur);
    for (self.bins) |bin| {
        var it = bin;
        while (it) |h| : (it = h.next) unused += h.len;
    }
    return unused;
}

/// Returns false if a buffer could not be re-allocated; the arena is still
/// usable then, it just starts smaller.
pub fn reset(self: *HoleArena, mode: ResetMode) bool {
    const limit: usize = switch (mode) {
        .free_all => {
            self.freeOwned();
            self.general_capacity = self.fixed.len;
            self.retained = 0;
            self.startOver();
            return true;
        },
        .retain_capacity => std.math.maxInt(usize),
        .retain_with_limit => |l| l,
    };
    const total = self.capacity + self.fixed.len;
    const several = if (self.buffers) |b| b.next != null else false;
    if (!several and total <= limit) {
        self.startOver();
        return true;
    }
    // Replace the buffers with a single one, sized by what was actually
    // used plus some slack. Having needed a second buffer means the
    // retained size was too small, so it always grows, up to the limit.
    const used = total - self.unusedBytes();
    const target = @min(limit, @max(self.retained + self.retained / 8, used + used / 8));
    self.freeOwned();
    self.retained = target;
    var ok = true;
    if (target > self.fixed.len + first_buf) {
        if (self.newBuf(target - self.fixed.len, @returnAddress()) == null) ok = false;
    }
    self.general_capacity = self.capacity + self.fixed.len;
    self.startOver();
    return ok;
}

pub fn queryCapacity(self: *const HoleArena) usize {
    return self.capacity + self.fixed.len;
}

pub fn allocator(self: *HoleArena) Allocator {
    return .{ .ptr = self, .vtable = &.{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    } };
}

fn pushHole(self: *HoleArena, addr: usize, len: usize) void {
    if (len < self.min_hole) return;
    const a = std.mem.alignForward(usize, addr, @alignOf(Hole));
    const l = addr + len - a;
    const bin = binOf(l);
    const h: *Hole = @ptrFromInt(a);
    h.* = .{ .next = self.bins[bin], .len = l };
    self.bins[bin] = h;
    self.mask |= @as(Mask, 1) << bin;
}

fn popBin(self: *HoleArena, bin: BinIndex) *Hole {
    const h = self.bins[bin].?;
    self.bins[bin] = h.next;
    if (h.next == null) self.mask &= ~(@as(Mask, 1) << bin);
    return h;
}

/// Pops a hole that can hold `n` bytes at `alignment`, preferring small ones.
fn popSmallestFit(self: *HoleArena, n: usize, alignment: Alignment) ?*Hole {
    if (self.mask == 0) return null;
    const need = n + alignment.toByteUnits() - 1;
    // Any hole in a bin >= ceil(log2(need)) is guaranteed to fit.
    const sure = @as(usize, std.math.log2_int_ceil(usize, need)) -| bin_shift;
    if (sure < bin_count) {
        const m = self.mask & ~((@as(Mask, 1) << @intCast(sure)) - 1);
        if (m != 0) return self.popBin(@intCast(@ctz(m)));
    }
    // The bin below may still hold one that is big enough, for instance a
    // chunk of exactly this size that was freed earlier. Look at a few.
    const maybe = binOf(n);
    var link: *?*Hole = &self.bins[maybe];
    var tries: usize = 0;
    while (link.*) |h| : (tries += 1) {
        if (tries == 4) break;
        const addr = @intFromPtr(h);
        if (alignment.forward(addr) + n <= addr + h.len) {
            link.* = h.next;
            if (self.bins[maybe] == null) self.mask &= ~(@as(Mask, 1) << maybe);
            return h;
        }
        link = &h.next;
    }
    return null;
}

fn newBuf(self: *HoleArena, size: usize, ra: usize) ?[*]u8 {
    const raw = self.child.rawAlloc(size, .of(Buf), ra) orelse return null;
    const b: *Buf = @ptrCast(@alignCast(raw));
    b.* = .{ .next = self.buffers, .len = size };
    self.buffers = b;
    self.capacity += size;
    return raw;
}

fn alloc(ctx: *anyopaque, n: usize, alignment: Alignment, ra: usize) ?[*]u8 {
    const self: *HoleArena = @ptrCast(@alignCast(ctx));
    const start = alignment.forward(self.cur);
    if (start + n > self.end) {
        @branchHint(.unlikely);
        return self.allocSlow(n, alignment, ra);
    }
    self.cur = start + n;
    return @ptrFromInt(start);
}

inline fn hasReserve(self: *const HoleArena) bool {
    return self.rend != 0;
}

/// Makes [start, end) the active region and allocates n bytes from it.
fn activate(self: *HoleArena, rs: usize, re: usize, n: usize, alignment: Alignment) [*]u8 {
    const start = alignment.forward(rs);
    self.cur = start + n;
    self.end = re;
    return @ptrFromInt(start);
}

fn allocSlow(self: *HoleArena, n: usize, alignment: Alignment, ra: usize) ?[*]u8 {
    @branchHint(.cold);
    const need = n + alignment.toByteUnits() - 1;

    // 1. A reclaimed hole, smallest that fits.
    if (self.popSmallestFit(n, alignment)) |h| {
        if (self.hasReserve()) {
            self.pushHole(self.cur, self.end - self.cur);
        } else {
            // The active region is untouched buffer space: set it aside.
            self.rcur = self.cur;
            self.rend = self.end;
        }
        return self.activate(@intFromPtr(h), @intFromPtr(h) + h.len, n, alignment);
    }

    // 2. The reserve.
    if (self.hasReserve()) {
        const start = alignment.forward(self.rcur);
        if (start + n <= self.rend) {
            if (n >= self.min_hole) {
                // Large: take it from the reserve, keep filling the hole.
                self.rcur = start + n;
                return @ptrFromInt(start);
            }
            // Small and no hole left: go back to bumping the reserve.
            self.pushHole(self.cur, self.end - self.cur);
            const re = self.rend;
            self.rcur = 0;
            self.rend = 0;
            self.cur = start + n;
            self.end = re;
            return @ptrFromInt(start);
        }
    }

    // 3. The child allocator.
    const general = @max(first_buf, self.general_capacity / 2);
    if (need + @sizeOf(Buf) >= general / 2) {
        // Large request: its own buffer; active region and reserve stay.
        const raw = self.newBuf(need + @sizeOf(Buf), ra) orelse return null;
        return @ptrFromInt(alignment.forward(@intFromPtr(raw) + @sizeOf(Buf)));
    }
    const raw = self.newBuf(general, ra) orelse return null;
    self.general_capacity += general;
    self.pushHole(self.cur, self.end - self.cur);
    self.pushHole(self.rcur, self.rend - self.rcur);
    self.rcur = 0;
    self.rend = 0;
    return self.activate(@intFromPtr(raw) + @sizeOf(Buf), @intFromPtr(raw) + general, n, alignment);
}

fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) bool {
    _ = alignment;
    _ = ra;
    const self: *HoleArena = @ptrCast(@alignCast(ctx));
    const p = @intFromPtr(memory.ptr);
    const old_end = p + memory.len;
    if (old_end == self.cur) {
        if (p + new_len > self.end) return false;
        self.cur = p + new_len;
        return true;
    }
    if (old_end == self.rcur) {
        if (p + new_len > self.rend) return false;
        self.rcur = p + new_len;
        return true;
    }
    if (new_len > memory.len) return false;
    if (self.track_frees) self.pushHole(p + new_len, memory.len - new_len);
    return true;
}

fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) ?[*]u8 {
    return if (resize(ctx, memory, alignment, new_len, ra)) memory.ptr else null;
}

fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ra: usize) void {
    _ = alignment;
    _ = ra;
    const self: *HoleArena = @ptrCast(@alignCast(ctx));
    const p = @intFromPtr(memory.ptr);
    const old_end = p + memory.len;
    if (old_end == self.cur) {
        self.cur = p;
        return;
    }
    if (old_end == self.rcur) {
        self.rcur = p;
        return;
    }
    if (!self.track_frees or memory.len < self.min_hole) return;
    if (self.hasReserve()) {
        self.pushHole(p, memory.len);
    } else {
        // First hole: start filling it right away and set the untouched
        // buffer space aside for large allocations.
        self.rcur = self.cur;
        self.rend = self.end;
        self.cur = p;
        self.end = old_end;
    }
}

// ---------------------------------------------------------------------------

const Live = struct { mem: []u8, alignment: Alignment, fill: u8 };

fn check(l: Live) !void {
    for (l.mem) |b| if (b != l.fill) return error.Corrupted;
    if (!l.alignment.check(@intFromPtr(l.mem.ptr))) return error.Misaligned;
}

test "random alloc/free/resize never corrupts live data" {
    const gpa = std.testing.allocator;
    var arena = HoleArena.init(gpa);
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
        _ = arena.reset(.retain_capacity);
    }
}

test "initCapacity serves the hinted size from one child allocation" {
    var counting: CountingChild = .{ .inner = std.testing.allocator };
    var arena = try HoleArena.initCapacity(counting.allocator(), 16 * 1024);
    defer arena.deinit();
    const a = arena.allocator();
    for (0..2) |_| {
        for (0..160) |_| _ = try a.alloc(u8, 100);
        try std.testing.expectEqual(1, counting.allocs);
        try std.testing.expect(arena.reset(.retain_capacity));
    }
}

test "initBuffer uses the caller's buffer first and keeps it across reset" {
    var counting: CountingChild = .{ .inner = std.testing.allocator };
    var storage: [8192]u8 align(16) = undefined;
    var arena = HoleArena.initBuffer(counting.allocator(), &storage);
    defer arena.deinit();
    const a = arena.allocator();
    const lo = @intFromPtr(&storage);
    for (0..3) |_| {
        const p = try a.alloc(u8, 4000);
        try std.testing.expect(@intFromPtr(p.ptr) >= lo and @intFromPtr(p.ptr) + 4000 <= lo + storage.len);
        try std.testing.expectEqual(0, counting.allocs);
        _ = arena.reset(.{ .retain_with_limit = 8192 });
    }
    // Overflow goes to the child, and the limit gives it back.
    _ = try a.alloc(u8, 100_000);
    try std.testing.expect(arena.queryCapacity() > 100_000);
    _ = arena.reset(.{ .retain_with_limit = 8192 });
    try std.testing.expectEqual(8192, arena.queryCapacity());
}

test "retain_with_limit shrinks, retain_capacity converges to one buffer" {
    var counting: CountingChild = .{ .inner = std.testing.allocator };
    var arena = HoleArena.init(counting.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    for (0..2000) |_| _ = try a.alloc(u8, 100);
    _ = arena.reset(.{ .retain_with_limit = 50_000 });
    try std.testing.expect(arena.queryCapacity() <= 50_000);
    var steady: usize = 0;
    for (0..40) |_| {
        const before = counting.allocs;
        for (0..2000) |_| _ = try a.alloc(u8, 100);
        _ = arena.reset(.retain_capacity);
        steady = counting.allocs - before;
    }
    try std.testing.expectEqual(0, steady);
}

test "a nested arena's buffer is reused by the parent after deinit" {
    var parent = try HoleArena.initCapacity(std.testing.allocator, 64 * 1024);
    defer parent.deinit();
    const before = parent.queryCapacity();
    for (0..50) |_| {
        var nested = try HoleArena.initCapacity(parent.allocator(), 16 * 1024);
        for (0..100) |_| _ = try nested.allocator().alloc(u8, 150);
        _ = try parent.allocator().alloc(u8, 64);
        nested.deinit();
    }
    try std.testing.expectEqual(before, parent.queryCapacity());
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
    var arena = HoleArena.init(counting.allocator());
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
