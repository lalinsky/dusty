//! pg.zig queries against a real Postgres, and `req.json` on bodies read
//! the way Dusty reads them, with each arena set up and reset the way the
//! request pool does it. Needs DATABASE_URL; creates `arena_bench_users`.

const std = @import("std");
const pg = @import("pg");
const Allocator = std.mem.Allocator;
const StdArena = std.heap.ArenaAllocator;
const OldArena = @import("OldHoleArena.zig");
const NewArena = @import("dusty").Arena;
const common = @import("common.zig");
const Counting = common.Counting;
const now = common.now;

const retain_limit = 1024 * 1024;
const arena_size = 8 * 1024;

const Kind = enum { std, old, new };
fn ArenaOf(comptime kind: Kind) type {
    return switch (kind) {
        .std => StdArena,
        .old => OldArena,
        .new => NewArena,
    };
}
/// Each arena set up the way Dusty's request pool does (or would).
fn make(comptime kind: Kind, child: Allocator) !ArenaOf(kind) {
    switch (kind) {
        .std => {
            var a = StdArena.init(child);
            _ = try a.allocator().alloc(u8, arena_size);
            _ = a.reset(.retain_capacity);
            return a;
        },
        .old => return OldArena.initCapacity(child, arena_size),
        .new => {
            var a = NewArena.init(child);
            a.min_buffer_size = arena_size;
            return a;
        },
    }
}

// ---- workloads ------------------------------------------------------------

const User = struct { id: i32, name: []const u8, email: []const u8, bio: []const u8 };

/// The todo example's query loop: rows appended to a list, strings duped.
fn queryUsers(pool: *pg.Pool, arena: Allocator, limit: i32) !usize {
    var result = try pool.query("SELECT id, name, email, bio FROM arena_bench_users ORDER BY id LIMIT $1", .{limit});
    defer result.deinit();
    var list: std.ArrayList(User) = .empty;
    while (try result.next()) |row| {
        try list.append(arena, .{
            .id = try row.get(i32, 0),
            .name = try arena.dupe(u8, try row.get([]const u8, 1)),
            .email = try arena.dupe(u8, try row.get([]const u8, 2)),
            .bio = try arena.dupe(u8, try row.get([]const u8, 3)),
        });
    }
    return list.items.len;
}

/// Same, with the statement's own arena nested in the request arena.
fn queryUsersNested(pool: *pg.Pool, arena: Allocator, limit: i32) !usize {
    var total: usize = 0;
    for (0..4) |_| {
        var result = try pool.queryOpts("SELECT id, name, email, bio FROM arena_bench_users ORDER BY id LIMIT $1", .{limit}, .{ .allocator = arena });
        defer result.deinit();
        var list: std.ArrayList(User) = .empty;
        while (try result.next()) |row| {
            try list.append(arena, .{
                .id = try row.get(i32, 0),
                .name = try arena.dupe(u8, try row.get([]const u8, 1)),
                .email = try arena.dupe(u8, try row.get([]const u8, 2)),
                .bio = try arena.dupe(u8, try row.get([]const u8, 3)),
            });
        }
        total += list.items.len;
    }
    return total;
}

const JUser = struct {
    id: u64,
    name: []const u8,
    email: []const u8,
    bio: []const u8,
    tags: []const []const u8,
    scores: []const f64,
};
const Doc = struct { users: []const JUser, ids: []const u64 };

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
        for (0..1 + next(&s) % 6) |_| try w.writeAll("Some words about \\\"this\\\" person.\\n");
        try w.writeAll("\",\"tags\":[");
        for (0..next(&s) % 6) |t| {
            if (t != 0) try w.writeAll(",");
            try w.print("\"tag-{d}\"", .{next(&s) % 1000});
        }
        try w.writeAll("],\"scores\":[");
        for (0..next(&s) % 12) |t| {
            if (t != 0) try w.writeAll(",");
            try w.print("{d}.{d}", .{ next(&s) % 100, next(&s) % 1000 });
        }
        try w.writeAll("]}");
    }
    try w.writeAll("],\"ids\":[");
    for (0..n * 4) |i| {
        if (i != 0) try w.writeAll(",");
        try w.print("{d}", .{next(&s)});
    }
    try w.writeAll("]}");
    return aw.toOwnedSlice();
}

/// What `req.json(T)` does: the body is read into the arena as it arrives,
/// then parsed with default options.
fn jsonBody(comptime T: type, arena: Allocator, wire: []const u8) !usize {
    var body: std.ArrayList(u8) = .empty;
    var rest = wire;
    while (rest.len != 0) {
        const n = @min(rest.len, 16 * 1024);
        try body.appendSlice(arena, rest[0..n]);
        rest = rest[n..];
    }
    const bytes = try body.toOwnedSlice(arena);
    const v = try std.json.parseFromSliceLeaky(T, arena, bytes, .{});
    return if (T == Doc) v.users.len else v.object.count();
}

// ---- harness ----------------------------------------------------------------

const Stat = struct { ns: u64, peak: usize, retained: usize, calls_x100: usize };

fn measure(comptime kind: Kind, iters: usize, ctx: anytype, comptime work: anytype) !Stat {
    var counter: Counting = .{ .inner = std.heap.smp_allocator };
    var arena = try make(kind, counter.allocator());
    defer arena.deinit();
    var sink: usize = 0;
    for (0..@max(8, iters / 4)) |_| {
        sink += try work(ctx, arena.allocator());
        _ = arena.reset(.{ .retain_with_limit = retain_limit });
    }
    var best: u64 = std.math.maxInt(u64);
    var peak_sum: usize = 0;
    var calls: usize = 0;
    var n: usize = 0;
    for (0..3) |_| {
        const c0 = counter.calls;
        const t0 = now();
        for (0..iters) |_| {
            counter.peak = counter.live;
            sink += try work(ctx, arena.allocator());
            peak_sum += counter.peak;
            n += 1;
            _ = arena.reset(.{ .retain_with_limit = retain_limit });
        }
        best = @min(best, (now() - t0) / iters);
        calls += counter.calls - c0;
    }
    std.mem.doNotOptimizeAway(sink);
    return .{ .ns = best, .peak = peak_sum / n, .retained = counter.live, .calls_x100 = calls * 100 / n };
}

fn report(name: []const u8, comptime fmt: []const u8, args: anytype, stats: [3]Stat) void {
    std.debug.print("{s} " ++ fmt ++ "\n", .{name} ++ args);
    inline for (.{ "std  ", "old  ", "Arena" }, stats) |label, s| {
        std.debug.print("    {s}  {d:>9} us/req  peak {d:>9} B  retained {d:>8} B  child allocs/req {d}.{d:0>2}\n", .{ label, s.ns / 1000, s.peak, s.retained, s.calls_x100 / 100, s.calls_x100 % 100 });
    }
}

const PgCtx = struct { pool: *pg.Pool, limit: i32 };
fn pgWork(ctx: PgCtx, arena: Allocator) !usize {
    return queryUsers(ctx.pool, arena, ctx.limit);
}
fn pgNestedWork(ctx: PgCtx, arena: Allocator) !usize {
    return queryUsersNested(ctx.pool, arena, ctx.limit);
}
fn JsonCtx(comptime T: type) type {
    return struct {
        wire: []const u8,
        fn work(ctx: @This(), arena: Allocator) !usize {
            return jsonBody(T, arena, ctx.wire);
        }
    };
}

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.smp_allocator;
    const url = init.environ_map.get("DATABASE_URL") orelse "postgres://postgres@127.0.0.1:5432/postgres";
    const pool = try pg.Pool.initUri(init.io, gpa, try std.Uri.parse(url), .{ .size = 1 });
    defer pool.deinit();
    _ = try pool.exec(
        \\CREATE TABLE IF NOT EXISTS arena_bench_users AS
        \\SELECT g AS id, 'User Number ' || g AS name, 'user' || g || '@example.com' AS email,
        \\       repeat('Some words about this person. ', 1 + g % 12) AS bio
        \\FROM generate_series(1, 20000) g
    , .{});

    inline for (.{ .{ "query, rows mapped into req.arena", pgWork }, .{ "4 queries, statement arenas nested in req.arena", pgNestedWork } }) |w| {
        for ([_]i32{ 1, 20, 200, 2000, 20000 }) |limit| {
            const iters: usize = switch (limit) {
                1, 20 => 2000,
                200 => 1000,
                2000 => 200,
                else => 20,
            };
            const ctx: PgCtx = .{ .pool = pool, .limit = limit };
            var stats: [3]Stat = undefined;
            inline for (.{ Kind.std, Kind.old, Kind.new }, 0..) |kind, i| stats[i] = try measure(kind, iters, ctx, w[1]);
            report(w[0], "({d} rows)", .{limit}, stats);
        }
    }

    for ([_]usize{ 1, 10, 100, 1000, 3000 }) |users| {
        const wire = try generate(gpa, users);
        defer gpa.free(wire);
        const iters: usize = if (users <= 10) 5000 else if (users <= 100) 1000 else 100;
        inline for (.{ Doc, std.json.Value }) |T| {
            const ctx: JsonCtx(T) = .{ .wire = wire };
            var stats: [3]Stat = undefined;
            inline for (.{ Kind.std, Kind.old, Kind.new }, 0..) |kind, i| stats[i] = try measure(kind, iters, ctx, JsonCtx(T).work);
            report(if (T == Doc) "req.json(struct)" else "req.jsonValue()", "({d} byte body)", .{wire.len}, stats);
        }
    }
}
