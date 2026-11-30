//! The memory requests are served with -- the buffer a head is read into,
//! the buffer a response is written through, and the arena everything else
//! comes from -- taken from the server's allocator when a connection has a
//! request to serve, and given back when it goes idle or closes.

const std = @import("std");
const Arena = @import("../Arena.zig");

/// A request's read and write buffers and arena.
pub const RequestBuffers = struct {
    arena: Arena,
    read_buffer: []u8,
    write_buffer: []u8,
};

pub const RequestBufferSets = struct {
    allocator: std.mem.Allocator,
    read_buffer_len: usize,
    write_buffer_len: usize,
    /// The smallest buffer an arena takes.
    arena_size: usize,
    /// The most an arena keeps once a request is done with it, or null
    /// for nothing.
    arena_retain_limit: ?usize,

    pub fn init(allocator: std.mem.Allocator, read_buffer_len: usize, write_buffer_len: usize, arena_size: usize, arena_retain_limit: ?usize) RequestBufferSets {
        return .{
            .allocator = allocator,
            .read_buffer_len = read_buffer_len,
            .write_buffer_len = write_buffer_len,
            .arena_size = arena_size,
            .arena_retain_limit = arena_retain_limit,
        };
    }

    /// Each buffer is its own allocation: a general-purpose allocator keeps
    /// freed ones of its size classes for the next taker, and Zig's
    /// `smp_allocator` maps and unmaps anything over 32K.
    pub fn acquire(self: *const RequestBufferSets) std.mem.Allocator.Error!*RequestBuffers {
        const buffers = try self.allocator.create(RequestBuffers);
        errdefer self.allocator.destroy(buffers);
        const read_buffer = try self.allocator.alloc(u8, self.read_buffer_len);
        errdefer self.allocator.free(read_buffer);
        const write_buffer = try self.allocator.alloc(u8, self.write_buffer_len);
        buffers.* = .{
            .arena = .init(self.allocator),
            .read_buffer = read_buffer,
            .write_buffer = write_buffer,
        };
        buffers.arena.min_buffer_size = self.arena_size;
        return buffers;
    }

    pub fn release(self: *const RequestBufferSets, buffers: *RequestBuffers) void {
        buffers.arena.deinit();
        self.allocator.free(buffers.read_buffer);
        self.allocator.free(buffers.write_buffer);
        self.allocator.destroy(buffers);
    }

    /// Empties a set's arena for the next request, keeping at most
    /// `arena_retain_limit` of it.
    pub fn resetArena(self: *const RequestBufferSets, buffers: *RequestBuffers) void {
        if (self.arena_retain_limit) |limit| {
            buffers.arena.reset(.{ .retain_with_limit = limit });
        } else {
            buffers.arena.reset(.initial);
        }
    }
};

test "RequestBufferSets: an arena keeps what it grew by up to the limit" {
    const sets: RequestBufferSets = .init(std.testing.allocator, 128, 64, 1024, 16 * 1024);

    const a = try sets.acquire();
    defer sets.release(a);
    try std.testing.expectEqual(128, a.read_buffer.len);
    try std.testing.expectEqual(64, a.write_buffer.len);
    _ = try a.arena.allocator().alloc(u8, 100);
    try std.testing.expectEqual(1024, a.arena.queryCapacity());
    _ = try a.arena.allocator().alloc(u8, 4 * 1024);
    sets.resetArena(a);
    const kept = a.arena.queryCapacity();
    try std.testing.expect(kept > 4 * 1024 and kept <= 16 * 1024);

    _ = try a.arena.allocator().alloc(u8, 64 * 1024);
    sets.resetArena(a);
    try std.testing.expectEqual(kept, a.arena.queryCapacity());
}

test "RequestBufferSets: an arena with no limit keeps nothing" {
    const sets: RequestBufferSets = .init(std.testing.allocator, 128, 64, 1024, null);

    const a = try sets.acquire();
    defer sets.release(a);
    _ = try a.arena.allocator().alloc(u8, 100);
    _ = try a.arena.allocator().alloc(u8, 4 * 1024);
    sets.resetArena(a);
    try std.testing.expectEqual(0, a.arena.queryCapacity());
}
