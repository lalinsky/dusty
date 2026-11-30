//! The memory requests are served with -- the buffer a head is read into
//! and the arena everything else comes from -- in sets that closed
//! connections hand on to new ones. The free sets are sharded so that
//! connections opening and closing at once mostly take different locks.

const std = @import("std");
const Arena = @import("../Arena.zig");

/// A request's read and write buffers and arena, in one allocation with
/// this header.
pub const RequestBuffers = struct {
    arena: Arena,
    read_buffer: []u8,
    write_buffer: []u8,
    node: std.SinglyLinkedList.Node = .{},
    /// The shard it was taken from, and goes back to.
    shard: u8 = 0,
};

pub const RequestBuffersPool = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    read_buffer_len: usize,
    write_buffer_len: usize,
    /// The smallest buffer an arena takes.
    arena_size: usize,
    /// The most an arena keeps once a request is done with it, or null
    /// for nothing.
    arena_retain_limit: ?usize,
    shards: [shard_count]Shard = @splat(.{}),

    const shard_count = 16;

    const Shard = struct {
        mutex: std.Io.Mutex = .init,
        free: std.SinglyLinkedList = .{},
        // Each shard's lock on its own cache line.
        _: void align(std.atomic.cache_line) = {},
    };

    pub fn init(allocator: std.mem.Allocator, io: std.Io, read_buffer_len: usize, write_buffer_len: usize, arena_size: usize, arena_retain_limit: ?usize) RequestBuffersPool {
        return .{
            .allocator = allocator,
            .io = io,
            .read_buffer_len = read_buffer_len,
            .write_buffer_len = write_buffer_len,
            .arena_size = arena_size,
            .arena_retain_limit = arena_retain_limit,
        };
    }

    /// Only once every set is back.
    pub fn deinit(self: *RequestBuffersPool) void {
        for (&self.shards) |*shard| {
            while (shard.free.popFirst()) |node| self.destroy(@fieldParentPtr("node", node));
        }
        self.* = undefined;
    }

    /// A free set from the shard `key` picks, or a new one if it has none.
    /// The caller passes the same key for the same connection, its address
    /// say, so the sets it gives back are the ones it takes again.
    pub fn acquire(self: *RequestBuffersPool, key: usize) std.mem.Allocator.Error!*RequestBuffers {
        const index: u8 = @intCast(std.hash.int(key) % shard_count);
        const shard = &self.shards[index];
        const node = blk: {
            shard.mutex.lockUncancelable(self.io);
            defer shard.mutex.unlock(self.io);
            break :blk shard.free.popFirst();
        };
        const buffers: *RequestBuffers = if (node) |n| @fieldParentPtr("node", n) else try self.create();
        buffers.shard = index;
        return buffers;
    }

    /// Empties a set's arena for the next request, keeping at most
    /// `arena_retain_limit` of it.
    pub fn resetArena(self: *const RequestBuffersPool, buffers: *RequestBuffers) void {
        if (self.arena_retain_limit) |limit| {
            buffers.arena.reset(.{ .retain_with_limit = limit });
        } else {
            buffers.arena.reset(.initial);
        }
    }

    /// Gives a set back to the shard it was taken from, its arena reset.
    pub fn release(self: *RequestBuffersPool, buffers: *RequestBuffers) void {
        self.resetArena(buffers);
        const shard = &self.shards[buffers.shard];
        shard.mutex.lockUncancelable(self.io);
        defer shard.mutex.unlock(self.io);
        shard.free.prepend(&buffers.node);
    }

    fn create(self: *RequestBuffersPool) std.mem.Allocator.Error!*RequestBuffers {
        const size = std.math.add(usize, @sizeOf(RequestBuffers), self.buffersLen()) catch return error.OutOfMemory;
        const memory = try self.allocator.alignedAlloc(u8, .of(RequestBuffers), size);
        const buffers: *RequestBuffers = @ptrCast(memory.ptr);
        const read_buffer = memory[@sizeOf(RequestBuffers)..][0..self.read_buffer_len];
        buffers.* = .{
            .arena = .init(self.allocator),
            .read_buffer = read_buffer,
            .write_buffer = memory[@sizeOf(RequestBuffers) + read_buffer.len ..],
        };
        buffers.arena.min_buffer_size = self.arena_size;
        return buffers;
    }

    fn destroy(self: *RequestBuffersPool, buffers: *RequestBuffers) void {
        buffers.arena.deinit();
        const base: [*]align(@alignOf(RequestBuffers)) u8 = @ptrCast(buffers);
        self.allocator.free(base[0 .. @sizeOf(RequestBuffers) + self.buffersLen()]);
    }

    fn buffersLen(self: *const RequestBuffersPool) usize {
        return self.read_buffer_len +| self.write_buffer_len;
    }
};

test "RequestBuffersPool: a set given back is the next one taken with the same key" {
    var pool: RequestBuffersPool = .init(std.testing.allocator, std.testing.io, 128, 64, 1024, 16 * 1024);
    defer pool.deinit();

    const a = try pool.acquire(1);
    const b = try pool.acquire(1);
    try std.testing.expect(a != b);
    try std.testing.expectEqual(128, a.read_buffer.len);
    try std.testing.expectEqual(64, a.write_buffer.len);

    pool.release(a);
    pool.release(b);
    try std.testing.expectEqual(b, try pool.acquire(1));
    try std.testing.expectEqual(a, try pool.acquire(1));
    // Both are out, so this one is new.
    const c = try pool.acquire(1);
    try std.testing.expect(c != a and c != b);
    pool.release(a);
    pool.release(b);
    pool.release(c);
}

test "RequestBuffersPool: a set goes back to the shard it came from" {
    var pool: RequestBuffersPool = .init(std.testing.allocator, std.testing.io, 128, 64, 1024, 16 * 1024);
    defer pool.deinit();

    // Two keys that land on different shards.
    var other: usize = 2;
    while (std.hash.int(other) % RequestBuffersPool.shard_count == std.hash.int(@as(usize, 1)) % RequestBuffersPool.shard_count) other += 1;

    const a = try pool.acquire(1);
    pool.release(a);
    // Not on the other key's shard: it gets a new set.
    const b = try pool.acquire(other);
    try std.testing.expect(b != a);
    pool.release(b);
    try std.testing.expectEqual(a, try pool.acquire(1));
    pool.release(a);
}

test "RequestBuffersPool: an arena keeps what it grew by up to the limit" {
    var pool: RequestBuffersPool = .init(std.testing.allocator, std.testing.io, 128, 64, 1024, 16 * 1024);
    defer pool.deinit();

    const a = try pool.acquire(1);
    _ = try a.arena.allocator().alloc(u8, 100);
    try std.testing.expectEqual(1024, a.arena.queryCapacity());
    _ = try a.arena.allocator().alloc(u8, 4 * 1024);
    pool.resetArena(a);
    const kept = a.arena.queryCapacity();
    try std.testing.expect(kept > 4 * 1024 and kept <= 16 * 1024);

    _ = try a.arena.allocator().alloc(u8, 64 * 1024);
    pool.release(a);
    try std.testing.expectEqual(kept, a.arena.queryCapacity());
}

test "RequestBuffersPool: an arena with no limit keeps nothing" {
    var pool: RequestBuffersPool = .init(std.testing.allocator, std.testing.io, 128, 64, 1024, null);
    defer pool.deinit();

    const a = try pool.acquire(1);
    _ = try a.arena.allocator().alloc(u8, 100);
    _ = try a.arena.allocator().alloc(u8, 4 * 1024);
    pool.release(a);
    try std.testing.expectEqual(0, a.arena.queryCapacity());
}
