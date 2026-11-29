//! mimalloc as the backing allocator for arenas, and a mimalloc heap used
//! as the arena itself. Runs one scenario with one variant per process, so
//! that peak resident memory can be read for each:
//!
//!     mimalloc <app|app_sub|json_struct|json_value> <variant>
//!
//! Built only with -Dmimalloc=<path to a mimalloc checkout>.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const app = @import("requests.zig");
const StdArena = std.heap.ArenaAllocator;
const Bump = @import("Bump.zig");
const HoleNew = @import("dusty").Arena;
const HoleOld = @import("OldHoleArena.zig");
const common = @import("common.zig");
const now = common.now;
const peakRss = common.peakRss;

const mi_heap_t = opaque {};
extern fn mi_heap_new() ?*mi_heap_t;
extern fn mi_heap_destroy(heap: *mi_heap_t) void;
extern fn mi_heap_malloc_aligned(heap: *mi_heap_t, size: usize, alignment: usize) ?[*]u8;
extern fn mi_heap_realloc_aligned(heap: *mi_heap_t, p: ?*anyopaque, newsize: usize, alignment: usize) ?[*]u8;
extern fn mi_malloc_aligned(size: usize, alignment: usize) ?[*]u8;
extern fn mi_realloc_aligned(p: ?*anyopaque, newsize: usize, alignment: usize) ?[*]u8;
extern fn mi_expand(p: ?*anyopaque, newsize: usize) ?*anyopaque;
extern fn mi_free(p: ?*anyopaque) void;

/// A mimalloc first-class heap as a Zig allocator: individual frees are
/// honoured, and deinit frees whatever is left in one go.
const MiHeap = struct {
    heap: *mi_heap_t,
    pub fn init(_: Allocator) MiHeap {
        return .{ .heap = mi_heap_new().? };
    }
    pub fn deinit(self: *MiHeap) void {
        mi_heap_destroy(self.heap);
    }
    pub fn reset(self: *MiHeap, _: anytype) void {
        mi_heap_destroy(self.heap);
        self.heap = mi_heap_new().?;
    }
    pub fn allocator(self: *MiHeap) Allocator {
        return .{ .ptr = self.heap, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, n: usize, al: Alignment, _: usize) ?[*]u8 {
        return mi_heap_malloc_aligned(@ptrCast(ctx), n, al.toByteUnits());
    }
    fn resize(_: *anyopaque, m: []u8, _: Alignment, n: usize, _: usize) bool {
        return mi_expand(m.ptr, n) != null;
    }
    fn remap(ctx: *anyopaque, m: []u8, al: Alignment, n: usize, _: usize) ?[*]u8 {
        return mi_heap_realloc_aligned(@ptrCast(ctx), m.ptr, n, al.toByteUnits());
    }
    fn free(_: *anyopaque, m: []u8, _: Alignment, _: usize) void {
        mi_free(m.ptr);
    }
};

/// mimalloc's global malloc as a backing allocator for arenas.
const mi_backing: Allocator = .{ .ptr = undefined, .vtable = &.{
    .alloc = struct {
        fn f(_: *anyopaque, n: usize, al: Alignment, _: usize) ?[*]u8 {
            return mi_malloc_aligned(n, al.toByteUnits());
        }
    }.f,
    .resize = struct {
        fn f(_: *anyopaque, m: []u8, _: Alignment, n: usize, _: usize) bool {
            return mi_expand(m.ptr, n) != null;
        }
    }.f,
    .remap = struct {
        fn f(_: *anyopaque, m: []u8, al: Alignment, n: usize, _: usize) ?[*]u8 {
            return mi_realloc_aligned(m.ptr, n, al.toByteUnits());
        }
    }.f,
    .free = struct {
        fn f(_: *anyopaque, m: []u8, _: Alignment, _: usize) void {
            mi_free(m.ptr);
        }
    }.f,
} };

const JUser = struct { id: u64, name: []const u8, email: []const u8, bio: []const u8, tags: []const []const u8, scores: []const f64 };
const Doc = struct { users: []const JUser, matrix: []const f64, ids: []const u64, names: []const []const u8 };

fn generate(gpa: Allocator, n: usize) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    const w = &aw.writer;
    var s: u64 = 42;
    const next = struct {
        fn f(x: *u64) u64 {
            x.* = x.* *% 6364136223846793005 +% 1442695040888963407;
            return x.* >> 33;
        }
    }.f;
    try w.writeAll("{\"users\":[");
    for (0..n) |i| {
        if (i != 0) try w.writeAll(",");
        try w.print("{{\"id\":{d},\"name\":\"User Number {d}\",\"email\":\"user{d}@example.com\",\"bio\":\"", .{ i, i, i });
        for (0..3 + next(&s) % 12) |_| try w.writeAll("Some words about \\\"this\\\" person.\\n");
        try w.writeAll("\",\"tags\":[");
        for (0..next(&s) % 9) |t| {
            if (t != 0) try w.writeAll(",");
            try w.print("\"tag-{d}\"", .{next(&s) % 1000});
        }
        try w.writeAll("],\"scores\":[");
        for (0..next(&s) % 40) |t| {
            if (t != 0) try w.writeAll(",");
            try w.print("{d}.{d}", .{ next(&s) % 100, next(&s) % 1000 });
        }
        try w.writeAll("]}");
    }
    inline for (.{ "matrix", "ids", "names" }, 0..) |key, k| {
        try w.print("],\"{s}\":[", .{key});
        for (0..n * 40) |i| {
            if (i != 0) try w.writeAll(",");
            switch (k) {
                0 => try w.print("{d}.{d}", .{ next(&s) % 10000, next(&s) % 100 }),
                1 => try w.print("{d}", .{next(&s)}),
                else => try w.print("\"item name {d}\"", .{next(&s) % 100000}),
            }
        }
    }
    try w.writeAll("]}");
    return aw.toOwnedSlice();
}

const Variant = enum { std_smp, std_mi, bump_mi, hole_new_smp, hole_new_mi, hole_old_smp, hole_old_mi, mi_heap };

fn Types(comptime v: Variant) type {
    return switch (v) {
        .std_smp, .std_mi => StdArena,
        .bump_mi => Bump,
        .hole_new_smp, .hole_new_mi => HoleNew,
        .hole_old_smp, .hole_old_mi => HoleOld,
        .mi_heap => MiHeap,
    };
}
fn backing(comptime v: Variant) Allocator {
    return switch (v) {
        .std_smp, .hole_new_smp, .hole_old_smp => std.heap.smp_allocator,
        else => mi_backing,
    };
}

fn runOne(comptime v: Variant, scenario: []const u8, text: []const u8) !void {
    const A = Types(v);
    const child = backing(v);
    var arena = A.init(child);
    defer arena.deinit();
    var sink: usize = 0;
    var best: u64 = std.math.maxInt(u64);
    const eql = std.mem.eql;
    const iters: usize = if (eql(u8, scenario, "app")) 4000 else if (eql(u8, scenario, "app_sub")) 4000 else if (eql(u8, scenario, "json_value")) 30 else 60;
    for (0..4) |_| {
        const t0 = now();
        for (0..iters) |i| {
            if (eql(u8, scenario, "app")) {
                sink += try app.request(A, .flat, arena.allocator(), child, i, 1);
            } else if (eql(u8, scenario, "app_sub")) {
                sink += try app.request(A, .sub_from_backing, arena.allocator(), child, i, 1);
            } else if (eql(u8, scenario, "json_struct")) {
                const d = try std.json.parseFromSliceLeaky(Doc, arena.allocator(), text, .{ .allocate = .alloc_always });
                sink += d.users.len;
            } else {
                const d = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), text, .{ .allocate = .alloc_always });
                sink += d.object.count();
            }
            _ = arena.reset(.{ .retain_with_limit = 1024 * 1024 });
        }
        best = @min(best, (now() - t0) / iters);
    }
    std.mem.doNotOptimizeAway(sink);
    std.debug.print("{s:<12} {s:<13} {d:>8} us  peak RSS {d:>7} KiB\n", .{ scenario, @tagName(v), best / 1000, peakRss() });
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const scenario = args[1];
    const variant = std.meta.stringToEnum(Variant, args[2]).?;
    const text = if (std.mem.startsWith(u8, scenario, "json")) try generate(std.heap.page_allocator, 1000) else "";
    switch (variant) {
        inline else => |v| try runOne(v, scenario, text),
    }
}
