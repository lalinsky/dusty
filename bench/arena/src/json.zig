//! `std.json` parsing of documents of 80 KB, 2 MB and 20 MB into structs
//! and into `std.json.Value`, with every string copied into the arena.
//! Reports time with a fresh arena (cold) and a reused one (warm), the
//! memory one parse takes from the backing allocator, and what a reused
//! arena keeps.

const std = @import("std");
const Allocator = std.mem.Allocator;
const HoleArena = @import("OldHoleArena.zig");
const NewArena = @import("dusty").Arena;
const StdArena = std.heap.ArenaAllocator;
const common = @import("common.zig");
const Counting = common.Counting;
const now = common.now;

const User = struct {
    id: u64,
    name: []const u8,
    email: []const u8,
    bio: []const u8,
    tags: []const []const u8,
    scores: []const f64,
};
const Doc = struct {
    users: []const User,
    matrix: []const f64,
    ids: []const u64,
    names: []const []const u8,
};

/// Builds a document with `n` users plus three long arrays of 40*n entries.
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
    try w.writeAll("],\"matrix\":[");
    for (0..n * 40) |i| {
        if (i != 0) try w.writeAll(",");
        try w.print("{d}.{d}", .{ next(&s) % 10000, next(&s) % 100 });
    }
    try w.writeAll("],\"ids\":[");
    for (0..n * 40) |i| {
        if (i != 0) try w.writeAll(",");
        try w.print("{d}", .{next(&s)});
    }
    try w.writeAll("],\"names\":[");
    for (0..n * 40) |i| {
        if (i != 0) try w.writeAll(",");
        try w.print("\"item name {d}\"", .{next(&s) % 100000});
    }
    try w.writeAll("]}");
    return aw.toOwnedSlice();
}

const opts: std.json.ParseOptions = .{ .allocate = .alloc_always };

fn parse(comptime T: type, a: Allocator, text: []const u8) !usize {
    const v = try std.json.parseFromSliceLeaky(T, a, text, opts);
    return if (T == Doc) v.users.len + v.matrix.len else v.object.count();
}

fn run(comptime A: type, comptime T: type, text: []const u8, iters: usize) !void {
    const child = std.heap.smp_allocator;
    var sink: usize = 0;

    // Live bytes the parsed result itself needs at its peak.
    var live: usize = 0;
    {
        var arena = A.init(child);
        defer arena.deinit();
        var counter: Counting = .{ .inner = arena.allocator() };
        sink += try parse(T, counter.allocator(), text);
        live = counter.peak;
    }
    // Memory taken from the child for one parse into a fresh arena.
    var peak: usize = 0;
    {
        var counter: Counting = .{ .inner = child };
        var arena = A.init(counter.allocator());
        sink += try parse(T, arena.allocator(), text);
        peak = counter.peak;
        arena.deinit();
    }
    var cold: u64 = std.math.maxInt(u64);
    var warm: u64 = std.math.maxInt(u64);
    var retained: usize = 0;
    for (0..5) |_| {
        var t0 = now();
        for (0..iters) |_| {
            var arena = A.init(child);
            sink += try parse(T, arena.allocator(), text);
            arena.deinit();
        }
        cold = @min(cold, (now() - t0) / iters);

        var arena = A.init(child);
        defer arena.deinit();
        for (0..3) |_| {
            sink += try parse(T, arena.allocator(), text);
            _ = arena.reset(.retain_capacity);
        }
        t0 = now();
        for (0..iters) |_| {
            sink += try parse(T, arena.allocator(), text);
            _ = arena.reset(.retain_capacity);
        }
        warm = @min(warm, (now() - t0) / iters);
        retained = arena.queryCapacity();
    }
    std.mem.doNotOptimizeAway(sink);
    std.debug.print("  {s:<6} {s:<6} cold {d:>9} us  warm {d:>9} us  memory {d:>10} B ({d}.{d:0>2}x live)  retained {d:>10} B\n", .{
        if (A == StdArena) "std" else if (A == HoleArena) "old" else "Arena",
        if (T == Doc) "typed" else "Value",
        cold / 1000,
        warm / 1000,
        peak,
        peak / live,
        (peak * 100 / live) % 100,
        retained,
    });
}

pub fn main() !void {
    const gpa = std.heap.smp_allocator;
    inline for (.{ .{ 40, 2000 }, .{ 1000, 100 }, .{ 10000, 10 } }) |cfg| {
        const text = try generate(gpa, cfg[0]);
        defer gpa.free(text);
        std.debug.print("JSON document of {d} bytes\n", .{text.len});
        inline for (.{ Doc, std.json.Value }) |T| {
            try run(StdArena, T, text, cfg[1]);
            try run(HoleArena, T, text, cfg[1]);
            try run(NewArena, T, text, cfg[1]);
        }
    }
}
