//! The memory requests are served with -- the buffer a head is read into,
//! the buffer a response is written through, and the arena everything else
//! comes from -- taken from the server's allocator when a connection has a
//! request to serve, and given back when it goes idle or closes.

const std = @import("std");

/// A request's read and write buffers and arena.
pub const RequestBuffers = struct {
    arena: std.heap.ArenaAllocator,
    read_buffer: []u8,
    write_buffer: []u8,
};

pub const RequestBufferSets = struct {
    allocator: std.mem.Allocator,
    read_buffer_len: usize,
    write_buffer_len: usize,
    /// Primed into each arena, so an ordinary request is served without
    /// growing it.
    arena_reserve: usize,
    /// The most an arena keeps once a request is done with it, and never
    /// less than `arena_reserve`.
    arena_retain_limit: usize,

    pub fn init(allocator: std.mem.Allocator, read_buffer_len: usize, write_buffer_len: usize, arena_reserve: usize, arena_retain_limit: usize) RequestBufferSets {
        return .{
            .allocator = allocator,
            .read_buffer_len = read_buffer_len,
            .write_buffer_len = write_buffer_len,
            .arena_reserve = arena_reserve,
            .arena_retain_limit = @max(arena_retain_limit, arena_reserve),
        };
    }

    pub fn acquire(self: *const RequestBufferSets) std.mem.Allocator.Error!*RequestBuffers {
        const buffers = try self.allocator.create(RequestBuffers);
        errdefer self.allocator.destroy(buffers);
        const read_buffer = try self.allocator.alloc(u8, self.read_buffer_len);
        errdefer self.allocator.free(read_buffer);
        const write_buffer = try self.allocator.alloc(u8, self.write_buffer_len);
        errdefer self.allocator.free(write_buffer);
        buffers.* = .{
            .arena = .init(self.allocator),
            .read_buffer = read_buffer,
            .write_buffer = write_buffer,
        };
        errdefer buffers.arena.deinit();
        // Reset keeps the memory, as one node the requests are then carved
        // from.
        _ = try buffers.arena.allocator().alloc(u8, self.arena_reserve);
        _ = buffers.arena.reset(.retain_capacity);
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
        _ = buffers.arena.reset(.{ .retain_with_limit = self.arena_retain_limit });
    }
};

test "RequestBufferSets: an arena grown past the limit gives the rest back" {
    const sets: RequestBufferSets = .init(std.testing.allocator, 128, 64, 256, 1024);

    const a = try sets.acquire();
    defer sets.release(a);
    try std.testing.expectEqual(128, a.read_buffer.len);
    try std.testing.expectEqual(64, a.write_buffer.len);
    _ = try a.arena.allocator().alloc(u8, 64 * 1024);
    try std.testing.expect(a.arena.queryCapacity() > 1024);
    sets.resetArena(a);
    try std.testing.expect(a.arena.queryCapacity() <= 1024);
}
