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
//! Each object is allocated together with the pool's bookkeeping for it,
//! and never moves. The idle ones are kept in shards, so that threads
//! mostly take different locks.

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

/// `Hooks` sets up and tears down the objects in the memory the pool
/// allocates for them, and is called from any thread that acquires or
/// releases, outside the pool's locks. Its functions are `pub`, or the pool
/// does not see the optional one:
///
/// - `fn create(*Hooks, *T) !void`: initializes a new object, when
///   `acquire` finds no idle one.
/// - `fn destroy(*Hooks, *T) void`: deinitializes an object the pool is
///   done with, before the pool frees its memory.
/// - `fn recycle(*Hooks, *T) bool`, optional: readies an object for its
///   next use as it is released. One it returns false for is destroyed.
pub fn Pool(comptime T: type, comptime Hooks: type, comptime options: Options) type {
    comptime std.debug.assert(options.shard_count > 0);
    return struct {
        const Self = @This();

        hooks: Hooks,
        /// Allocates the objects.
        allocator: Allocator,
        io: Io,
        max_idle_ns: i64,
        shards: [options.shard_count]Shard = @splat(.{}),

        const ShardIndex = std.math.IntFittingRange(0, options.shard_count - 1);

        const Item = struct {
            value: T,
            node: std.DoublyLinkedList.Node = .{},
            released_at: i64 = 0,
            /// The shard it was acquired from, and goes back to.
            shard: ShardIndex,
        };

        const Shard = struct {
            mutex: Io.Mutex = .init,
            /// The idle objects, from the one released longest ago to the
            /// one released last.
            idle: std.DoublyLinkedList = .{},
            len: usize = 0,
            // Each shard's lock on its own cache line.
            _: void align(std.atomic.cache_line) = {},

            fn popLast(shard: *Shard) ?*Item {
                const node = shard.idle.popLast() orelse return null;
                shard.len -= 1;
                return @fieldParentPtr("node", node);
            }

            /// The object released longest ago, if it was released at
            /// `cutoff` or before.
            fn popStale(shard: *Shard, cutoff: i64) ?*Item {
                const node = shard.idle.first orelse return null;
                const item: *Item = @fieldParentPtr("node", node);
                if (item.released_at > cutoff) return null;
                shard.idle.remove(node);
                shard.len -= 1;
                return item;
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
                while (shard.popLast()) |item| self.destroy(item);
            }
            self.* = undefined;
        }

        /// The idle object released last in the shard `key` picks, or a new
        /// one. Pass the same key for the same client, its connection say,
        /// to take back the object it gave back.
        pub fn acquire(self: *Self, key: usize) !*T {
            const index: ShardIndex = @intCast(std.hash.int(key) % options.shard_count);
            const shard = &self.shards[index];
            const idle = blk: {
                shard.mutex.lockUncancelable(self.io);
                defer shard.mutex.unlock(self.io);
                break :blk shard.popLast();
            };
            if (idle) |item| return &item.value;
            const item = try self.allocator.create(Item);
            errdefer self.allocator.destroy(item);
            item.* = .{ .value = undefined, .shard = index };
            try self.hooks.create(&item.value);
            return &item.value;
        }

        /// Takes `object` back to the shard it came from at time `now`,
        /// recycled, and destroys the shard's oldest idle object if it has
        /// been idle too long.
        pub fn release(self: *Self, object: *T, now: Io.Timestamp) void {
            const item: *Item = @alignCast(@fieldParentPtr("value", object));
            if (@hasDecl(Hooks, "recycle") and !self.hooks.recycle(object)) {
                self.destroy(item);
                return;
            }
            item.released_at = nanoseconds(now);
            const shard = &self.shards[item.shard];
            const stale = blk: {
                shard.mutex.lockUncancelable(self.io);
                defer shard.mutex.unlock(self.io);
                const stale = shard.popStale(item.released_at -| self.max_idle_ns);
                shard.idle.append(&item.node);
                shard.len += 1;
                break :blk stale;
            };
            if (stale) |s| self.destroy(s);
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
                    self.destroy(stale);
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

        fn destroy(self: *Self, item: *Item) void {
            self.hooks.destroy(&item.value);
            self.allocator.destroy(item);
        }
    };
}

fn nanoseconds(t: Io.Timestamp) i64 {
    return std.math.lossyCast(i64, t.nanoseconds);
}

const testing = std.testing;

const TestHooks = struct {
    created: usize = 0,
    destroyed: usize = 0,
    /// Released objects with a value above this are refused.
    max_value: u32 = std.math.maxInt(u32),

    pub fn create(h: *TestHooks, object: *u32) error{}!void {
        object.* = 0;
        h.created += 1;
    }

    pub fn destroy(h: *TestHooks, object: *u32) void {
        object.* = undefined;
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
    var pool: TestPool = .init(testing.allocator, testing.io, .{}, .{});
    defer pool.deinit();

    const a = try pool.acquire(1);
    const b = try pool.acquire(1);
    try testing.expect(a != b);
    pool.release(a, at(0));
    pool.release(b, at(0));
    try testing.expectEqual(b, try pool.acquire(1));
    try testing.expectEqual(a, try pool.acquire(1));
    pool.release(a, at(0));
    pool.release(b, at(0));
    try testing.expectEqual(2, pool.idleCount());
    try testing.expectEqual(2, pool.hooks.created);
}

test "Pool: an object goes back to the shard it came from" {
    var pool: TestPool = .init(testing.allocator, testing.io, .{}, .{});
    defer pool.deinit();

    // Two keys that land on different shards.
    var other: usize = 2;
    while (std.hash.int(other) % 4 == std.hash.int(@as(usize, 1)) % 4) other += 1;

    const a = try pool.acquire(1);
    pool.release(a, at(0));
    const b = try pool.acquire(other);
    try testing.expect(b != a);
    pool.release(b, at(0));
    try testing.expectEqual(a, try pool.acquire(1));
    pool.release(a, at(0));
}

test "Pool: an object idle too long is destroyed when another one is released" {
    var pool: TestPool = .init(testing.allocator, testing.io, .{}, .{ .max_idle = .fromSeconds(30) });
    defer pool.deinit();

    const a = try pool.acquire(1);
    const b = try pool.acquire(1);
    const c = try pool.acquire(1);
    pool.release(a, at(0));
    pool.release(b, at(29));
    try testing.expectEqual(2, pool.idleCount());
    pool.release(c, at(30));
    try testing.expectEqual(2, pool.idleCount());
    try testing.expectEqual(1, pool.hooks.destroyed);
    try testing.expectEqual(c, try pool.acquire(1));
    try testing.expectEqual(b, try pool.acquire(1));
    pool.release(b, at(30));
    pool.release(c, at(30));
}

test "Pool: trim destroys the objects idle too long" {
    var pool: TestPool = .init(testing.allocator, testing.io, .{}, .{ .max_idle = .fromSeconds(30) });
    defer pool.deinit();

    const a = try pool.acquire(1);
    const b = try pool.acquire(2);
    pool.release(a, at(0));
    pool.release(b, at(20));
    pool.trim(at(40));
    try testing.expectEqual(1, pool.idleCount());
    try testing.expectEqual(b, try pool.acquire(2));
    pool.release(b, at(40));
}

test "Pool: an object recycle refuses is destroyed" {
    var pool: TestPool = .init(testing.allocator, testing.io, .{ .max_value = 10 }, .{});
    defer pool.deinit();

    const a = try pool.acquire(1);
    a.* = 11;
    pool.release(a, at(0));
    try testing.expectEqual(0, pool.idleCount());
    try testing.expectEqual(1, pool.hooks.destroyed);
}

test "Pool: a failed create frees the memory" {
    const Failing = struct {
        pub fn create(_: *@This(), _: *u64) error{Nope}!void {
            return error.Nope;
        }
        pub fn destroy(_: *@This(), _: *u64) void {}
    };
    var pool: Pool(u64, Failing, .{}) = .init(testing.allocator, testing.io, .{}, .{});
    defer pool.deinit();
    try testing.expectError(error.Nope, pool.acquire(1));
}
