//! Objects for work that comes and goes, requests say. `acquire` hands out
//! the object released most recently, so the work stays on as few objects
//! as it needs at once and their memory stays warm. The idle objects left
//! at the bottom are the ones the load no longer needs: one idle longer
//! than `max_idle` is destroyed the next time an object goes back to its
//! shard, so after a peak the pool shrinks to what the load needs now.
//!
//! The caller passes the time to `release` and `trim`, from whichever clock
//! it already reads, the same one every time. An idle server releases
//! nothing, so nothing is destroyed; call `trim` from a timer if it should
//! shrink then too.
//!
//! The idle objects are kept in shards, so that threads mostly take
//! different locks. The pool keeps its bookkeeping outside the objects,
//! which it never moves.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Options = struct {
    shard_count: usize = 16,
};

pub const Config = struct {
    /// How long an object may sit unused before it is destroyed.
    max_idle: Io.Duration = .fromSeconds(30),
};

/// `Hooks` makes and unmakes the objects, and is called from any thread
/// that acquires or releases, outside the pool's locks. Its functions are
/// `pub`, or the pool does not see the optional one:
///
/// - `fn create(*Hooks) !*T`: a new object, when `acquire` finds no idle one.
/// - `fn destroy(*Hooks, *T) void`: frees an object the pool is done with.
/// - `fn recycle(*Hooks, *T) bool`, optional: readies an object for its
///   next use as it is released. One it returns false for is destroyed.
pub fn Pool(comptime T: type, comptime Hooks: type, comptime options: Options) type {
    comptime std.debug.assert(options.shard_count > 0);
    return struct {
        const Self = @This();

        hooks: Hooks,
        /// Holds the shards' bookkeeping, not the objects.
        allocator: Allocator,
        io: Io,
        max_idle_ns: i64,
        shards: [options.shard_count]Shard = @splat(.{}),

        const Entry = struct { object: *T, released_at: i64 };

        const Shard = struct {
            mutex: Io.Mutex = .init,
            /// The idle objects as a ring, from the one released longest
            /// ago at `head` to the one released last.
            ring: []Entry = &.{},
            head: usize = 0,
            len: usize = 0,
            // Each shard's lock on its own cache line.
            _: void align(std.atomic.cache_line) = {},

            fn push(shard: *Shard, gpa: Allocator, entry: Entry) Allocator.Error!void {
                if (shard.len == shard.ring.len) {
                    const ring = try gpa.alloc(Entry, @max(8, shard.ring.len * 2));
                    for (ring[0..shard.len], 0..) |*e, i| e.* = shard.ring[(shard.head + i) % shard.ring.len];
                    gpa.free(shard.ring);
                    shard.ring = ring;
                    shard.head = 0;
                }
                shard.ring[(shard.head + shard.len) % shard.ring.len] = entry;
                shard.len += 1;
            }

            fn popLast(shard: *Shard) ?*T {
                if (shard.len == 0) return null;
                shard.len -= 1;
                return shard.ring[(shard.head + shard.len) % shard.ring.len].object;
            }

            /// The object released longest ago, if it was released at
            /// `cutoff` or before.
            fn popStale(shard: *Shard, cutoff: i64) ?*T {
                if (shard.len == 0) return null;
                const oldest = shard.ring[shard.head];
                if (oldest.released_at > cutoff) return null;
                shard.head = (shard.head + 1) % shard.ring.len;
                shard.len -= 1;
                return oldest.object;
            }
        };

        pub fn init(allocator: Allocator, io: Io, hooks: Hooks, config: Config) Self {
            return .{
                .hooks = hooks,
                .allocator = allocator,
                .io = io,
                .max_idle_ns = @max(0, std.math.lossyCast(i64, config.max_idle.nanoseconds)),
            };
        }

        /// Only once every object is back.
        pub fn deinit(self: *Self) void {
            for (&self.shards) |*shard| {
                while (shard.popLast()) |object| self.hooks.destroy(object);
                self.allocator.free(shard.ring);
            }
            self.* = undefined;
        }

        /// The idle object released last in the shard `key` picks, or a new
        /// one. Pass the same key for the same client, its connection say,
        /// to take back the object it gave back, and the same key again to
        /// `release`.
        pub fn acquire(self: *Self, key: usize) !*T {
            const shard = self.shardFor(key);
            const idle = blk: {
                shard.mutex.lockUncancelable(self.io);
                defer shard.mutex.unlock(self.io);
                break :blk shard.popLast();
            };
            return idle orelse self.hooks.create();
        }

        /// Takes `object` back at time `now`, recycled, and destroys the
        /// shard's oldest idle object if it has been idle too long.
        pub fn release(self: *Self, key: usize, object: *T, now: Io.Timestamp) void {
            if (@hasDecl(Hooks, "recycle") and !self.hooks.recycle(object)) {
                self.hooks.destroy(object);
                return;
            }
            const released_at = nanoseconds(now);
            const shard = self.shardFor(key);
            var stale: ?*T = null;
            var unkept: ?*T = null;
            {
                shard.mutex.lockUncancelable(self.io);
                defer shard.mutex.unlock(self.io);
                stale = shard.popStale(released_at -| self.max_idle_ns);
                // With no room for it, the object is destroyed like a stale one.
                shard.push(self.allocator, .{ .object = object, .released_at = released_at }) catch {
                    unkept = object;
                };
            }
            if (stale) |o| self.hooks.destroy(o);
            if (unkept) |o| self.hooks.destroy(o);
        }

        /// Destroys every object idle for `max_idle` or longer at time `now`.
        pub fn trim(self: *Self, now: Io.Timestamp) void {
            const cutoff = nanoseconds(now) -| self.max_idle_ns;
            for (&self.shards) |*shard| {
                while (true) {
                    const stale = blk: {
                        shard.mutex.lockUncancelable(self.io);
                        defer shard.mutex.unlock(self.io);
                        break :blk shard.popStale(cutoff);
                    } orelse break;
                    self.hooks.destroy(stale);
                }
            }
        }

        /// How many objects wait to be acquired.
        pub fn idleCount(self: *Self) usize {
            var count: usize = 0;
            for (&self.shards) |*shard| {
                shard.mutex.lockUncancelable(self.io);
                defer shard.mutex.unlock(self.io);
                count += shard.len;
            }
            return count;
        }

        fn shardFor(self: *Self, key: usize) *Shard {
            return &self.shards[std.hash.int(key) % options.shard_count];
        }
    };
}

fn nanoseconds(t: Io.Timestamp) i64 {
    return std.math.lossyCast(i64, t.nanoseconds);
}

const testing = std.testing;

const TestHooks = struct {
    gpa: Allocator,
    created: usize = 0,
    destroyed: usize = 0,
    /// Released objects with a value above this are refused.
    max_value: u32 = std.math.maxInt(u32),

    pub fn create(h: *TestHooks) Allocator.Error!*u32 {
        const object = try h.gpa.create(u32);
        object.* = 0;
        h.created += 1;
        return object;
    }

    pub fn destroy(h: *TestHooks, object: *u32) void {
        h.gpa.destroy(object);
        h.destroyed += 1;
    }

    pub fn recycle(h: *TestHooks, object: *u32) bool {
        return object.* <= h.max_value;
    }
};

const TestPool = Pool(u32, TestHooks, .{ .shard_count = 4 });

fn at(seconds: i64) Io.Timestamp {
    return .fromNanoseconds(@as(i96, seconds) * std.time.ns_per_s);
}

test "Pool: the object released last is the next one acquired" {
    var pool: TestPool = .init(testing.allocator, testing.io, .{ .gpa = testing.allocator }, .{});
    defer pool.deinit();

    const a = try pool.acquire(1);
    const b = try pool.acquire(1);
    try testing.expect(a != b);
    pool.release(1, a, at(0));
    pool.release(1, b, at(0));
    try testing.expectEqual(b, try pool.acquire(1));
    try testing.expectEqual(a, try pool.acquire(1));
    pool.release(1, a, at(0));
    pool.release(1, b, at(0));
    try testing.expectEqual(2, pool.idleCount());
    try testing.expectEqual(2, pool.hooks.created);
}

test "Pool: an object idle too long is destroyed when another one is released" {
    var pool: TestPool = .init(testing.allocator, testing.io, .{ .gpa = testing.allocator }, .{ .max_idle = .fromSeconds(30) });
    defer pool.deinit();

    const a = try pool.acquire(1);
    const b = try pool.acquire(1);
    const c = try pool.acquire(1);
    pool.release(1, a, at(0));
    pool.release(1, b, at(29));
    try testing.expectEqual(2, pool.idleCount());
    pool.release(1, c, at(30));
    try testing.expectEqual(2, pool.idleCount());
    try testing.expectEqual(1, pool.hooks.destroyed);
    try testing.expectEqual(c, try pool.acquire(1));
    try testing.expectEqual(b, try pool.acquire(1));
    pool.release(1, b, at(30));
    pool.release(1, c, at(30));
}

test "Pool: trim destroys the objects idle too long" {
    var pool: TestPool = .init(testing.allocator, testing.io, .{ .gpa = testing.allocator }, .{ .max_idle = .fromSeconds(30) });
    defer pool.deinit();

    // Two keys that land on different shards.
    var other: usize = 2;
    while (pool.shardFor(other) == pool.shardFor(1)) other += 1;

    const a = try pool.acquire(1);
    const b = try pool.acquire(other);
    pool.release(1, a, at(0));
    pool.release(other, b, at(20));
    pool.trim(at(40));
    try testing.expectEqual(1, pool.idleCount());
    try testing.expectEqual(b, try pool.acquire(other));
    pool.release(other, b, at(40));
}

test "Pool: an object recycle refuses is destroyed" {
    var pool: TestPool = .init(testing.allocator, testing.io, .{ .gpa = testing.allocator, .max_value = 10 }, .{});
    defer pool.deinit();

    const a = try pool.acquire(1);
    a.* = 11;
    pool.release(1, a, at(0));
    try testing.expectEqual(0, pool.idleCount());
    try testing.expectEqual(1, pool.hooks.destroyed);
}

test "Pool: the idle objects keep their order when the ring grows wrapped around" {
    var pool: TestPool = .init(testing.allocator, testing.io, .{ .gpa = testing.allocator }, .{ .max_idle = .fromSeconds(1) });
    defer pool.deinit();

    var objects: [12]*u32 = undefined;
    for (&objects) |*o| o.* = try pool.acquire(1);
    // Each of these destroys the one before, so the oldest moves along the ring.
    for (objects[0..3], 0..) |o, i| pool.release(1, o, at(@intCast(10 * i)));
    for (objects[3..]) |o| pool.release(1, o, at(20));
    try testing.expectEqual(10, pool.idleCount());
    var i: usize = objects.len;
    while (i > 2) {
        i -= 1;
        try testing.expectEqual(objects[i], try pool.acquire(1));
    }
    for (objects[2..]) |o| pool.release(1, o, at(20));
}
