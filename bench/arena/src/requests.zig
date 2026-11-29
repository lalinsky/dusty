//! A request shaped like a handler that calls three backends (an HTTP
//! service, Redis, Postgres) and builds a response from what they return.
//! Compares where the scratch memory of each call comes from: the request
//! arena itself, a sub-arena from the backing allocator, or a sub-arena
//! nested in the request arena.

const std = @import("std");
const Allocator = std.mem.Allocator;
const StdArena = std.heap.ArenaAllocator;
const Arena = @import("dusty").Arena;
const OldHoleArena = @import("OldHoleArena.zig");
const Bump = @import("Bump.zig");
const common = @import("common.zig");
const Counting = common.Counting;
const now = common.now;

const Rng = struct {
    s: u64,
    fn below(r: *Rng, n: u64) usize {
        r.s = r.s *% 6364136223846793005 +% 1442695040888963407;
        return @intCast((r.s >> 33) % n);
    }
};

pub const Item = struct { key: []u8, value: []u8 };

/// A backend call: `count` records parsed into `scratch` (raw replies, a
/// growing list), of which a compact summary is copied to `keep`.
fn collect(scratch: Allocator, keep: Allocator, rng: *Rng, count: usize, value_len: usize) ![]Item {
    var raw: std.ArrayList(Item) = .empty;
    for (0..count) |_| {
        const key = try scratch.alloc(u8, 16 + rng.below(16));
        @memset(key, 'k');
        const value = try scratch.alloc(u8, value_len / 2 + rng.below(value_len));
        @memset(value, 'v');
        try raw.append(scratch, .{ .key = key, .value = value });
    }
    const out = try keep.alloc(Item, count / 4);
    for (out, 0..) |*o, i| o.* = .{ .key = try keep.dupe(u8, raw.items[i * 4].key), .value = try keep.dupe(u8, raw.items[i * 4].value[0..32]) };
    return out;
}

pub const Mode = enum { flat, sub_from_backing, sub_nested };

/// One request: an HTTP call, a Redis call, a Postgres call, a response.
pub fn request(comptime A: type, comptime mode: Mode, req: Allocator, backing: Allocator, seed: u64, scale: usize) !usize {
    var rng: Rng = .{ .s = seed };
    var response: std.ArrayList(u8) = .empty;
    inline for (.{ .{ 20, 2000 }, .{ 100, 200 }, .{ 500, 150 } }) |call| {
        const items = switch (mode) {
            .flat => try collect(req, req, &rng, call[0] * scale, call[1]),
            .sub_from_backing, .sub_nested => blk: {
                var sub = A.init(if (mode == .sub_nested) req else backing);
                defer sub.deinit();
                break :blk try collect(sub.allocator(), req, &rng, call[0] * scale, call[1]);
            },
        };
        for (items) |it| {
            try response.appendSlice(req, it.key);
            try response.appendSlice(req, it.value);
        }
    }
    return response.items.len;
}

fn run(comptime name: []const u8, comptime A: type, comptime mode: Mode, backing: Allocator, scale: usize) !void {
    const iters: usize = 4000 / scale;
    var counter: Counting = .{ .inner = backing };
    var arena = A.init(counter.allocator());
    defer arena.deinit();
    var sink: usize = 0;
    for (0..iters / 4) |i| {
        sink += try request(A, mode, arena.allocator(), counter.allocator(), i, scale);
        _ = arena.reset(.{ .retain_with_limit = 1024 * 1024 });
    }
    var best: u64 = std.math.maxInt(u64);
    var peak: usize = 0;
    var n: usize = 0;
    const c0 = counter.calls;
    for (0..5) |_| {
        const t0 = now();
        for (0..iters) |i| {
            counter.peak = counter.live;
            sink += try request(A, mode, arena.allocator(), counter.allocator(), i, scale);
            peak += counter.peak;
            n += 1;
            _ = arena.reset(.{ .retain_with_limit = 1024 * 1024 });
        }
        best = @min(best, (now() - t0) / iters);
    }
    std.mem.doNotOptimizeAway(sink);
    std.debug.print("  {s:<44} {d:>7} us/req  peak {d:>8} B  backing allocs/req {d}\n", .{ name, best / 1000, peak / n, (counter.calls - c0) / n });
}

pub fn main() !void {
    const smp = std.heap.smp_allocator;
    const libc = std.heap.c_allocator;
    for ([_]usize{ 1, 4 }) |scale| {
        std.debug.print("backend data x{d}\n", .{scale});
        try run("std arena, no sub-arenas, smp", StdArena, .flat, smp, scale);
        try run("std arena, no sub-arenas, libc", StdArena, .flat, libc, scale);
        try run("std arenas, sub-arenas from smp", StdArena, .sub_from_backing, smp, scale);
        try run("std arenas, sub-arenas from libc", StdArena, .sub_from_backing, libc, scale);
        try run("std arenas, sub-arenas nested, smp", StdArena, .sub_nested, smp, scale);
        try run("bump arena, no sub-arenas, smp", Bump, .flat, smp, scale);
        try run("old hole arena, no sub-arenas, smp", OldHoleArena, .flat, smp, scale);
        try run("Arena, no sub-arenas, smp", Arena, .flat, smp, scale);
        try run("Arena, sub-arenas nested, smp", Arena, .sub_nested, smp, scale);
        try run("Arena, sub-arenas nested, libc", Arena, .sub_nested, libc, scale);
    }
}
