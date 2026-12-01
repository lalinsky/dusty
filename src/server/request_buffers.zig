//! The memory requests are served with -- the buffer a head is read into
//! and the arena everything else comes from, the write buffer included --
//! in sets that closed connections hand on to new ones.

const std = @import("std");
const Arena = @import("../Arena.zig");
const pool = @import("../pool.zig");

/// Allocated as one with its read buffer, which follows it.
pub const RequestBuffers = struct {
    pool_node: RequestBuffersPool.Node = .{},
    read_buffer: []u8,
    arena: Arena,

    pub const Hooks = struct {
        allocator: std.mem.Allocator,
        read_buffer_len: usize,
        /// The arena's first buffer, which an ordinary request is served
        /// from without growing it.
        arena_capacity: usize,
        /// The most an arena keeps once a request is done with it.
        arena_retain_limit: usize,

        pub fn create(h: *Hooks) std.mem.Allocator.Error!*RequestBuffers {
            const memory = try h.allocator.alignedAlloc(u8, .of(RequestBuffers), h.blockLen());
            errdefer h.allocator.free(memory);
            const buffers: *RequestBuffers = @ptrCast(memory.ptr);
            buffers.* = .{
                .read_buffer = memory[@sizeOf(RequestBuffers)..],
                .arena = try .initCapacity(h.allocator, h.arena_capacity),
            };
            return buffers;
        }

        pub fn destroy(h: *Hooks, buffers: *RequestBuffers) void {
            buffers.arena.deinit();
            const base: [*]align(@alignOf(RequestBuffers)) u8 = @ptrCast(buffers);
            h.allocator.free(base[0..h.blockLen()]);
        }

        pub fn recycle(h: *Hooks, buffers: *RequestBuffers) bool {
            buffers.resetArena(h.arena_retain_limit);
            return true;
        }

        fn blockLen(h: *const Hooks) usize {
            return @sizeOf(RequestBuffers) + h.read_buffer_len;
        }
    };

    /// Empties the arena for the next request, keeping at most
    /// `retain_limit` of it.
    pub fn resetArena(self: *RequestBuffers, retain_limit: usize) void {
        self.arena.reset(.{ .retain_with_limit = retain_limit });
    }
};

pub const RequestBuffersPool = pool.Pool(RequestBuffers, RequestBuffers.Hooks, .{});

test "RequestBuffersPool: an arena grown past the limit gives the rest back" {
    var p: RequestBuffersPool = .init(std.testing.io, .{
        .allocator = std.testing.allocator,
        .read_buffer_len = 128,
        .arena_capacity = 4096,
        .arena_retain_limit = 16 * 1024,
    }, .{});
    defer p.deinit();

    const a = try p.acquire(1);
    try std.testing.expectEqual(128, a.read_buffer.len);
    _ = try a.arena.allocator().alloc(u8, 64 * 1024);
    try std.testing.expect(a.arena.queryCapacity() > 16 * 1024);
    p.release(a, .zero);
    try std.testing.expectEqual(a, try p.acquire(1));
    try std.testing.expectEqual(16 * 1024, a.arena.queryCapacity());
    p.release(a, .zero);
}
