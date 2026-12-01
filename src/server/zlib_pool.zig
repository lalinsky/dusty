//! The gzip compressors whole response bodies are compressed with, kept by
//! the server and lent to one response at a time. A body is compressed
//! without the task giving up its thread, so there are about as many in
//! use at once as there are threads, however many connections there are.
//! Each size of window has its own, as a compressor's window is fixed
//! when it is made.

const std = @import("std");
const zlib = @import("zlib");

pub const ZlibPool = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    level: zlib.Level,
    classes: [class_count]Class = @splat(.{}),

    pub const min_window_bits = 9;
    pub const max_window_bits = 15;
    const class_count = max_window_bits - min_window_bits + 1;

    const Class = struct {
        mutex: std.Io.Mutex = .init,
        free: std.SinglyLinkedList = .{},
        _: void align(std.atomic.cache_line) = {},
    };

    pub const Compressor = struct {
        gzip: zlib.Compress,
        node: std.SinglyLinkedList.Node = .{},
        window_bits: u4,
        /// What `gzip` points at while it is not lent out: `init` wants an
        /// output, and a borrower resets it onto its own.
        idle: std.Io.Writer,
        idle_buffer: [1]u8,
    };

    pub fn init(allocator: std.mem.Allocator, io: std.Io, level: zlib.Level) ZlibPool {
        return .{ .allocator = allocator, .io = io, .level = level };
    }

    /// Only once every compressor is back.
    pub fn deinit(self: *ZlibPool) void {
        for (&self.classes) |*class| {
            while (class.free.popFirst()) |node| self.destroy(@fieldParentPtr("node", node));
        }
        self.* = undefined;
    }

    /// A compressor with a window of `window_bits`, reset onto `output`.
    pub fn acquire(self: *ZlibPool, window_bits: u4, output: *std.Io.Writer) std.mem.Allocator.Error!*Compressor {
        std.debug.assert(window_bits >= min_window_bits and window_bits <= max_window_bits);
        const class = &self.classes[window_bits - min_window_bits];
        const node = blk: {
            class.mutex.lockUncancelable(self.io);
            defer class.mutex.unlock(self.io);
            break :blk class.free.popFirst();
        };
        const compressor: *Compressor = if (node) |n| @fieldParentPtr("node", n) else try self.create(window_bits);
        compressor.gzip.reset(output);
        return compressor;
    }

    pub fn release(self: *ZlibPool, compressor: *Compressor) void {
        compressor.gzip.reset(&compressor.idle);
        const class = &self.classes[compressor.window_bits - min_window_bits];
        class.mutex.lockUncancelable(self.io);
        defer class.mutex.unlock(self.io);
        class.free.prepend(&compressor.node);
    }

    fn create(self: *ZlibPool, window_bits: u4) std.mem.Allocator.Error!*Compressor {
        const compressor = try self.allocator.create(Compressor);
        errdefer self.allocator.destroy(compressor);
        compressor.* = .{ .gzip = undefined, .window_bits = window_bits, .idle = undefined, .idle_buffer = undefined };
        compressor.idle = .fixed(&compressor.idle_buffer);
        compressor.gzip = try .init(self.allocator, &compressor.idle, &.{}, .gzip, .{
            .level = self.level,
            .window_bits = window_bits,
            // Any less and the symbol buffer ends deflate blocks early
            // enough to cost a few percent on bodies of about 512 bytes.
            .mem_level = @min(window_bits - 6, 8),
        });
        return compressor;
    }

    fn destroy(self: *ZlibPool, compressor: *Compressor) void {
        compressor.gzip.deinit();
        self.allocator.destroy(compressor);
    }
};

test "ZlibPool: a compressor given back is lent again for the same window" {
    if (!@import("build_options").compression) return error.SkipZigTest;
    var pool: ZlibPool = .init(std.testing.allocator, std.testing.io, @enumFromInt(3));
    defer pool.deinit();

    var buf: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    const a = try pool.acquire(10, &out);
    try a.gzip.writer.writeAll("hello hello hello");
    try a.gzip.finish();
    pool.release(a);

    // Another window size is another compressor.
    const b = try pool.acquire(11, &out);
    try std.testing.expect(b != a);
    pool.release(b);

    var buf2: [256]u8 = undefined;
    var out2: std.Io.Writer = .fixed(&buf2);
    const c = try pool.acquire(10, &out2);
    try std.testing.expectEqual(a, c);
    try c.gzip.writer.writeAll("hello hello hello");
    try c.gzip.finish();
    pool.release(c);
    // A reset stream is a whole new gzip member, the same bytes as the first.
    try std.testing.expectEqualSlices(u8, out.buffered(), out2.buffered());
}
