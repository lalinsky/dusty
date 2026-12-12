const std = @import("std");
const Transport = @import("transport.zig").Transport;

/// An established WebSocket connection (RFC 6455). Obtained from
/// `Response.upgradeWebSocket` on the server side and `Client.connectWebSocket`
/// on the client side; call `deinit` when done.
///
/// One task may call `receive`; any number of tasks may send concurrently.
pub const WebSocket = struct {
    io: std.Io,
    /// The connection underneath, and the only thing that knows why a frame
    /// failed to go out or come in. Shared with both ends of the library,
    /// which hold unrelated `Connection` types.
    transport: Transport,
    gpa: std.mem.Allocator,
    msg_arena: std.heap.ArenaAllocator,
    is_client: bool = false,
    prng: std.Random.DefaultPrng,
    max_message_size: usize = default_max_message_size,
    /// The most the message arena keeps from one batch of messages to the
    /// next. A large message grows it, up to `max_message_size`, and what
    /// it grew past this is given back before the next batch is read.
    arena_retain_limit: usize = default_arena_retain_limit,
    closed: bool = false,
    auto_responded: bool = false,
    fragmented_type: ?MessageType = null,
    /// The message being assembled from fragments, from `gpa`: in the arena,
    /// every time it grew would leave the old copy behind.
    fragmented_data: std.ArrayListUnmanaged(u8) = .empty,
    /// Buffers of fragmented messages returned in this batch, freed with the
    /// arena. The list itself is in the arena.
    fragmented_done: std.ArrayListUnmanaged([]u8) = .empty,
    write_mutex: std.Io.Mutex = .init,
    /// When false, `send` and `ping` skip the flush after writing their
    /// frame, including when sent from other tasks, so frames collect in the
    /// write buffer until `flush`. Bytes still reach the transport whenever
    /// the buffer fills. Pongs sent by `receive` and close frames are always
    /// flushed, taking any buffered frames with them.
    autoflush: bool = true,

    pub const default_max_message_size: usize = 16 * 1024 * 1024; // 16MB
    pub const default_arena_retain_limit: usize = 1024 * 1024; // 1MB

    pub const MessageType = enum(u4) {
        continuation = 0x0,
        text = 0x1,
        binary = 0x2,
        close = 0x8,
        ping = 0x9,
        pong = 0xA,
        _, // Allow unknown opcodes
    };

    pub const Message = struct {
        type: MessageType,
        data: []const u8,
        close_code: ?CloseCode = null,
    };

    pub const CloseCode = enum(u16) {
        normal = 1000,
        going_away = 1001,
        protocol_error = 1002,
        unsupported = 1003,
        no_status = 1005,
        abnormal = 1006,
        invalid_payload = 1007,
        policy_violation = 1008,
        too_large = 1009,
        mandatory_extension = 1010,
        internal_error = 1011,
        _,

        /// Whether a peer may put this code in a close frame: RFC 6455
        /// §7.4 reserves 1005, 1006 and 1015 for local use, and anything
        /// below 1000 or between the registered range and 3000 is not a
        /// code at all.
        fn validOnTheWire(self: CloseCode) bool {
            const v = @intFromEnum(self);
            return (v >= 1000 and v <= 1003) or (v >= 1007 and v <= 1014) or (v >= 3000 and v <= 4999);
        }
    };

    pub const Error = error{
        ReservedFlags,
        LargeControlFrame,
        InvalidOpcode,
        UnexpectedContinuation,
        NestedFragment,
        InvalidUtf8,
        MessageTooLarge,
        UnmaskedClientFrame,
        MaskedServerFrame,
        FragmentedControlFrame,
        InvalidClosePayload,
    };

    const GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

    pub fn init(io: std.Io, transport: Transport, gpa: std.mem.Allocator, seed: u64) WebSocket {
        return .{
            .io = io,
            .transport = transport,
            .gpa = gpa,
            .msg_arena = std.heap.ArenaAllocator.init(gpa),
            .prng = std.Random.DefaultPrng.init(seed),
        };
    }

    /// Free resources. Must be called when done with the WebSocket.
    pub fn deinit(self: *WebSocket) void {
        self.freeFragments();
        self.fragmented_data.deinit(self.gpa);
        self.msg_arena.deinit();
    }

    fn freeFragments(self: *WebSocket) void {
        for (self.fragmented_done.items) |buf| self.gpa.free(buf);
        self.fragmented_done = .empty;
    }

    /// Receive next message. Blocks until message arrives.
    /// Ping frames are handled automatically (pong sent).
    /// Pong frames are ignored.
    /// The returned message data is valid until the next call to receive(),
    /// receiveMany() or tryReceive().
    pub fn receive(self: *WebSocket) !Message {
        self.resetMessages();
        return self.nextMessage();
    }

    /// Like `receive`, but also returns every further message already
    /// complete in the read buffer, without blocking for more. A close
    /// message comes in a batch of its own, so the messages before it can
    /// still be answered. The messages are valid until the next call to
    /// receive(), receiveMany() or tryReceive().
    pub fn receiveMany(self: *WebSocket) ![]const Message {
        self.resetMessages();
        const arena = self.msg_arena.allocator();
        var msgs: std.ArrayListUnmanaged(Message) = .empty;
        try msgs.append(arena, try self.nextMessage());
        while (msgs.getLast().type != .close) {
            const msg = try self.nextBufferedMessage() orelse break;
            try msgs.append(arena, msg);
        }
        return msgs.items;
    }

    /// Like `receive`, but returns null instead of blocking when no whole
    /// message is in the read buffer. A null leaves the previously returned
    /// message valid.
    pub fn tryReceive(self: *WebSocket) !?Message {
        if (bufferedMessage(self.transport.reader.buffered()) == null) return null;
        self.resetMessages();
        return try self.nextMessage();
    }

    /// Reading a close answers it, which ends sending, so a close is left
    /// for the next batch.
    fn nextBufferedMessage(self: *WebSocket) !?Message {
        if (bufferedMessage(self.transport.reader.buffered()) != .data) return null;
        return try self.nextMessage();
    }

    fn nextMessage(self: *WebSocket) !Message {
        return self.readMessage() catch |err| switch (err) {
            // The reads inside can only report the sentinel; the transport
            // knows what actually happened.
            error.ReadFailed => self.transport.getReadError() orelse error.Unexpected,
            else => |e| e,
        };
    }

    fn resetMessages(self: *WebSocket) void {
        self.freeFragments();
        _ = self.msg_arena.reset(.{ .retain_with_limit = self.arena_retain_limit });
        self.auto_responded = false;
    }

    /// Whether `bytes` starts with a whole message, along with any control
    /// frames before or inside it, and which kind.
    fn bufferedMessage(bytes: []const u8) ?enum { data, close } {
        var rest = bytes;
        while (true) {
            if (rest.len < 2) return null;
            const fin = rest[0] & 0x80 != 0;
            const opcode = rest[0] & 0x0F;
            var header_len: usize = 2;
            var payload_len: u64 = rest[1] & 0x7F;
            if (payload_len == 126) {
                if (rest.len < 4) return null;
                payload_len = std.mem.readInt(u16, rest[2..4], .big);
                header_len = 4;
            } else if (payload_len == 127) {
                if (rest.len < 10) return null;
                payload_len = std.mem.readInt(u64, rest[2..10], .big);
                header_len = 10;
            }
            if (rest[1] & 0x80 != 0) header_len += 4;
            if (rest.len < header_len or rest.len - header_len < payload_len) return null;
            rest = rest[header_len + @as(usize, @intCast(payload_len)) ..];
            if (opcode & 0x8 == 0) {
                if (fin) return .data;
            } else if (opcode == @intFromEnum(MessageType.close)) {
                return .close;
            }
        }
    }

    fn readMessage(self: *WebSocket) !Message {
        self.fragmented_data.clearAndFree(self.gpa);
        self.fragmented_type = null;
        while (true) {
            const header = try self.readFrameHeader();
            switch (header.opcode) {
                .continuation => {
                    if (self.fragmented_type == null) {
                        return Error.UnexpectedContinuation;
                    }
                    try self.readFragment(header);
                    if (!header.fin) continue;
                    const msg_type = self.fragmented_type.?;
                    self.fragmented_type = null;
                    const data = try self.takeFragments();
                    if (msg_type == .text and !std.unicode.utf8ValidateSlice(data)) {
                        return Error.InvalidUtf8;
                    }
                    return .{ .type = msg_type, .data = data };
                },
                .text, .binary => {
                    // A message may not begin while another is still in
                    // pieces, whether or not the new one is whole.
                    if (self.fragmented_type != null) {
                        return Error.NestedFragment;
                    }
                    if (!header.fin) {
                        self.fragmented_type = header.opcode;
                        try self.readFragment(header);
                        continue;
                    }
                },
                else => {},
            }

            const frame = try self.readFramePayload(header);
            switch (frame.opcode) {
                .ping => {
                    // Auto-respond with pong
                    try self.writeFrame(.pong, frame.payload, true, true);
                    self.auto_responded = true;
                    continue;
                },
                .pong => {
                    // Ignore pong frames
                    continue;
                },
                .close => {
                    // A code is two bytes; one byte is neither a code nor
                    // nothing.
                    if (frame.payload.len == 1) return Error.InvalidClosePayload;
                    var close_code: ?CloseCode = null;
                    var reason: []const u8 = "";
                    if (frame.payload.len >= 2) {
                        const code = std.mem.readInt(u16, frame.payload[0..2], .big);
                        close_code = @enumFromInt(code);
                        reason = frame.payload[2..];
                    }
                    // Echo the close, unless the peer's code is one that
                    // must not go on the wire; that is answered as the
                    // protocol error it is, with nothing of the peer's
                    // reason behind it.
                    const valid = if (close_code) |code| code.validOnTheWire() else true;
                    if (!valid) {
                        try self.writeClose(.protocol_error, "");
                    } else if (!std.unicode.utf8ValidateSlice(reason)) {
                        // A reason is text, and this one is not.
                        try self.writeClose(.invalid_payload, "");
                        self.auto_responded = true;
                        return Error.InvalidUtf8;
                    } else {
                        try self.writeClose(close_code orelse .normal, reason);
                    }
                    self.auto_responded = true;
                    return .{ .type = .close, .data = reason, .close_code = close_code };
                },
                .text, .binary => {
                    if (frame.opcode == .text and !std.unicode.utf8ValidateSlice(frame.payload)) {
                        return Error.InvalidUtf8;
                    }
                    return .{ .type = frame.opcode, .data = frame.payload };
                },
                .continuation => unreachable,
                _ => return Error.InvalidOpcode,
            }
        }
    }

    /// Send a text or binary message
    pub fn send(self: *WebSocket, msg_type: MessageType, data: []const u8) !void {
        if (msg_type != .text and msg_type != .binary) return Error.InvalidOpcode;
        try self.writeFrame(msg_type, data, true, self.autoflush);
    }

    /// Send a ping frame
    pub fn ping(self: *WebSocket, data: []const u8) !void {
        if (data.len > 125) return Error.LargeControlFrame;
        try self.writeFrame(.ping, data, true, self.autoflush);
    }

    /// Write out whatever is left in the write buffer. Safe to call from
    /// any task. A failure means the connection is unusable, not that a
    /// particular message was lost.
    pub fn flush(self: *WebSocket) !void {
        try self.write_mutex.lock(self.io);
        defer self.write_mutex.unlock(self.io);
        if (self.closed) return error.EndOfStream;
        errdefer self.closed = true;
        return self.resolveWrite(self.transport.writer.flush());
    }

    /// Send close frame and mark connection as closed. Does nothing if a close
    /// frame has already been sent.
    pub fn close(self: *WebSocket, code: CloseCode, reason: []const u8) !void {
        return self.writeClose(code, reason);
    }

    const Frame = struct {
        fin: bool,
        opcode: MessageType,
        payload: []const u8,
    };

    const FrameHeader = struct {
        fin: bool,
        opcode: MessageType,
        masked: bool,
        mask_key: [4]u8,
        len: usize,
    };

    fn readFrame(self: *WebSocket) !Frame {
        return self.readFramePayload(try self.readFrameHeader());
    }

    fn readFrameHeader(self: *WebSocket) !FrameHeader {
        // Read first 2 bytes (header)
        var header: [2]u8 = undefined;
        try self.transport.reader.readSliceAll(&header);

        const fin = (header[0] & 0x80) != 0;
        // RSV1, RSV2, RSV3 must be 0 (we don't support extensions)
        if (header[0] & 0x70 != 0) {
            return Error.ReservedFlags;
        }
        const opcode: MessageType = @enumFromInt(@as(u4, @truncate(header[0] & 0x0F)));
        const masked = (header[1] & 0x80) != 0;

        // RFC 6455 §5.1: server MUST close on unmasked frame from client;
        // client MUST close on masked frame from server.
        if (!self.is_client and !masked) return Error.UnmaskedClientFrame;
        if (self.is_client and masked) return Error.MaskedServerFrame;

        var payload_len: u64 = header[1] & 0x7F;

        // Control frames (close, ping, pong) must have payload <= 125 bytes
        const is_control = switch (opcode) {
            .close, .ping, .pong => true,
            else => false,
        };
        if (is_control and payload_len > 125) {
            return Error.LargeControlFrame;
        }
        if (is_control and !fin) {
            return Error.FragmentedControlFrame;
        }

        // Extended payload length
        if (payload_len == 126) {
            var len_buf: [2]u8 = undefined;
            try self.transport.reader.readSliceAll(&len_buf);
            payload_len = std.mem.readInt(u16, &len_buf, .big);
        } else if (payload_len == 127) {
            var len_buf: [8]u8 = undefined;
            try self.transport.reader.readSliceAll(&len_buf);
            payload_len = std.mem.readInt(u64, &len_buf, .big);
        }

        // Read masking key if present (client -> server messages are masked)
        var mask_key: [4]u8 = undefined;
        if (masked) {
            try self.transport.reader.readSliceAll(&mask_key);
        }

        if (payload_len > self.max_message_size) {
            return Error.MessageTooLarge;
        }
        return .{
            .fin = fin,
            .opcode = opcode,
            .masked = masked,
            .mask_key = mask_key,
            .len = @intCast(payload_len),
        };
    }

    fn readFramePayload(self: *WebSocket, header: FrameHeader) !Frame {
        const payload = try self.msg_arena.allocator().alloc(u8, header.len);
        try self.readPayload(header, payload);
        return .{
            .fin = header.fin,
            .opcode = header.opcode,
            .payload = payload,
        };
    }

    fn readPayload(self: *WebSocket, header: FrameHeader, dest: []u8) !void {
        try self.transport.reader.readSliceAll(dest);
        if (header.masked) {
            for (dest, 0..) |*byte, i| {
                byte.* ^= header.mask_key[i % 4];
            }
        }
    }

    /// Reads a fragment's payload onto the message being assembled.
    fn readFragment(self: *WebSocket, header: FrameHeader) !void {
        const data = &self.fragmented_data;
        if (header.len > self.max_message_size - data.items.len) {
            return Error.MessageTooLarge;
        }
        const needed = data.items.len + header.len;
        if (needed > data.capacity) {
            const grown = @min(@max(needed, data.capacity * 2), self.max_message_size);
            try data.ensureTotalCapacityPrecise(self.gpa, grown);
        }
        try self.readPayload(header, data.unusedCapacitySlice()[0..header.len]);
        data.items.len = needed;
    }

    /// Hands the assembled message's buffer over to the batch, which frees it
    /// on the next receive.
    fn takeFragments(self: *WebSocket) ![]const u8 {
        try self.fragmented_done.ensureUnusedCapacity(self.msg_arena.allocator(), 1);
        const data = self.fragmented_data.items;
        self.fragmented_done.appendAssumeCapacity(self.fragmented_data.allocatedSlice());
        self.fragmented_data = .empty;
        return data;
    }

    /// Turns the sentinel a `std.Io.Writer` reports into the cause the
    /// transport recorded. Every frame leaves through here.
    fn resolveWrite(self: *WebSocket, result: std.Io.Writer.Error!void) !void {
        result catch |err| switch (err) {
            error.WriteFailed => return self.transport.getWriteError() orelse error.Unexpected,
        };
    }

    fn writeFrame(self: *WebSocket, opcode: MessageType, data: []const u8, fin: bool, flush_now: bool) !void {
        try self.write_mutex.lock(self.io);
        defer self.write_mutex.unlock(self.io);
        if (self.closed) return error.EndOfStream;
        return self.resolveWrite(self.writeFrameLocked(opcode, data, fin, flush_now));
    }

    fn writeFrameLocked(self: *WebSocket, opcode: MessageType, data: []const u8, fin: bool, flush_now: bool) std.Io.Writer.Error!void {
        // A half-written frame leaves the peer unable to find the next frame
        // boundary.
        errdefer self.closed = true;

        // First byte: FIN + opcode
        const byte0: u8 = (@as(u8, if (fin) 0x80 else 0x00)) | @intFromEnum(opcode);
        try self.transport.writer.writeByte(byte0);

        // Second byte: mask bit + payload length
        const mask_bit: u8 = if (self.is_client) 0x80 else 0x00;
        if (data.len < 126) {
            try self.transport.writer.writeByte(mask_bit | @as(u8, @intCast(data.len)));
        } else if (data.len <= 65535) {
            try self.transport.writer.writeByte(mask_bit | 126);
            var len_buf: [2]u8 = undefined;
            std.mem.writeInt(u16, &len_buf, @intCast(data.len), .big);
            try self.transport.writer.writeAll(&len_buf);
        } else {
            try self.transport.writer.writeByte(mask_bit | 127);
            var len_buf: [8]u8 = undefined;
            std.mem.writeInt(u64, &len_buf, @intCast(data.len), .big);
            try self.transport.writer.writeAll(&len_buf);
        }

        if (self.is_client) {
            // Client frames must be masked (RFC 6455)
            var mask_key: [4]u8 = undefined;
            self.prng.random().bytes(&mask_key);
            try self.transport.writer.writeAll(&mask_key);

            // XOR payload with mask key
            for (data, 0..) |byte, i| {
                try self.transport.writer.writeByte(byte ^ mask_key[i % 4]);
            }
        } else {
            try self.transport.writer.writeAll(data);
        }
        if (flush_now) try self.transport.writer.flush();
    }

    fn writeClose(self: *WebSocket, code: CloseCode, reason: []const u8) !void {
        try self.write_mutex.lock(self.io);
        defer self.write_mutex.unlock(self.io);
        if (self.closed) return;
        self.closed = true;

        var buf: [127]u8 = undefined;
        std.mem.writeInt(u16, buf[0..2], @intFromEnum(code), .big);
        const reason_len = @min(reason.len, 123);
        @memcpy(buf[2..][0..reason_len], reason[0..reason_len]);
        try self.resolveWrite(self.writeFrameLocked(.close, buf[0 .. 2 + reason_len], true, true));
    }

    /// Compute Sec-WebSocket-Accept value from client key
    pub fn computeAcceptKey(client_key: []const u8, out: *[28]u8) void {
        var hasher = std.crypto.hash.Sha1.init(.{});
        hasher.update(client_key);
        hasher.update(GUID);
        const hash = hasher.finalResult();
        _ = std.base64.standard.Encoder.encode(out, &hash);
    }
};

// Tests
test "WebSocket: computeAcceptKey" {
    // Test vector from RFC 6455
    var accept: [28]u8 = undefined;
    WebSocket.computeAcceptKey("dGhlIHNhbXBsZSBub25jZQ==", &accept);
    try std.testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", &accept);
}

test "WebSocket: writeFrame text" {
    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var reader: std.Io.Reader = .fixed("");

    var ws = WebSocket.init(std.testing.io, .{ .writer = &conn_writer, .reader = &reader }, std.testing.allocator, 0);
    defer ws.deinit();
    try ws.writeFrame(.text, "Hello", true, true);

    const written = conn_writer.buffered();
    // FIN + text opcode
    try std.testing.expectEqual(0x81, written[0]);
    // Length = 5
    try std.testing.expectEqual(5, written[1]);
    // Payload
    try std.testing.expectEqualStrings("Hello", written[2..7]);
}

test "WebSocket: writeFrame binary with medium length" {
    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var reader: std.Io.Reader = .fixed("");

    var ws = WebSocket.init(std.testing.io, .{ .writer = &conn_writer, .reader = &reader }, std.testing.allocator, 0);
    defer ws.deinit();

    const payload = &@as([200]u8, @splat('x'));
    try ws.writeFrame(.binary, payload, true, true);

    const written = conn_writer.buffered();
    // FIN + binary opcode
    try std.testing.expectEqual(0x82, written[0]);
    // Extended length indicator
    try std.testing.expectEqual(126, written[1]);
    // 2-byte length
    try std.testing.expectEqual(200, std.mem.readInt(u16, written[2..4], .big));
}

test "WebSocket: writeClose" {
    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var reader: std.Io.Reader = .fixed("");

    var ws = WebSocket.init(std.testing.io, .{ .writer = &conn_writer, .reader = &reader }, std.testing.allocator, 0);
    defer ws.deinit();
    try ws.writeClose(.normal, "goodbye");

    const written = conn_writer.buffered();
    // FIN + close opcode
    try std.testing.expectEqual(0x88, written[0]);
    // Length = 2 (code) + 7 (reason)
    try std.testing.expectEqual(9, written[1]);
    // Close code 1000
    try std.testing.expectEqual(1000, std.mem.readInt(u16, written[2..4], .big));
    // Reason
    try std.testing.expectEqualStrings("goodbye", written[4..11]);
}

test "WebSocket: readFrame unmasked (client mode)" {

    // A simple unmasked text frame with "Hi" — only valid server-to-client.
    const frame_data = [_]u8{
        0x81, // FIN + text
        0x02, // length = 2
        'H',
        'i',
    };
    var reader: std.Io.Reader = .fixed(&frame_data);

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var ws = WebSocket.init(std.testing.io, .{ .writer = &conn_writer, .reader = &reader }, std.testing.allocator, 0);
    defer ws.deinit();
    ws.is_client = true;
    const frame = try ws.readFrame();

    try std.testing.expect(frame.fin);
    try std.testing.expectEqual(.text, frame.opcode);
    try std.testing.expectEqualStrings("Hi", frame.payload);
}

test "WebSocket: readFrame rejects unmasked client frame (server mode)" {
    const frame_data = [_]u8{ 0x81, 0x02, 'H', 'i' };
    var reader: std.Io.Reader = .fixed(&frame_data);
    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var ws = WebSocket.init(std.testing.io, .{ .writer = &conn_writer, .reader = &reader }, std.testing.allocator, 0);
    defer ws.deinit();
    // is_client = false (default) — must reject unmasked input per RFC 6455 §5.1.
    try std.testing.expectError(WebSocket.Error.UnmaskedClientFrame, ws.readFrame());
}

test "WebSocket: readFrame rejects masked server frame (client mode)" {
    const frame_data = [_]u8{
        0x81, 0x82, // FIN + text, masked + length = 2
        0x12, 0x34, 0x56, 0x78, // mask key
        0x5A, 0x5D, // masked payload
    };
    var reader: std.Io.Reader = .fixed(&frame_data);
    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var ws = WebSocket.init(std.testing.io, .{ .writer = &conn_writer, .reader = &reader }, std.testing.allocator, 0);
    defer ws.deinit();
    ws.is_client = true;
    try std.testing.expectError(WebSocket.Error.MaskedServerFrame, ws.readFrame());
}

test "WebSocket: readFrame masked" {

    // A masked text frame with "Hi"
    // Mask key: 0x12, 0x34, 0x56, 0x78
    // 'H' ^ 0x12 = 0x5A, 'i' ^ 0x34 = 0x5D
    const frame_data = [_]u8{
        0x81, // FIN + text
        0x82, // masked + length = 2
        0x12, 0x34, 0x56, 0x78, // mask key
        0x5A, 0x5D, // masked payload
    };
    var reader: std.Io.Reader = .fixed(&frame_data);

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var ws = WebSocket.init(std.testing.io, .{ .writer = &conn_writer, .reader = &reader }, std.testing.allocator, 0);
    defer ws.deinit();
    const frame = try ws.readFrame();

    try std.testing.expect(frame.fin);
    try std.testing.expectEqual(.text, frame.opcode);
    try std.testing.expectEqualStrings("Hi", frame.payload);
}

test "WebSocket: receive handles ping automatically" {

    // Masked ping + masked text (client->server frames per RFC 6455).
    // Mask key: 0x00, 0x00, 0x00, 0x00 — payload bytes therefore equal plaintext.
    const frame_data = [_]u8{
        // Ping frame: FIN+ping, mask+len=4, mask key, masked payload
        0x89, 0x84, 0x00, 0x00, 0x00, 0x00, 'p', 'i', 'n', 'g',
        // Text frame: FIN+text, mask+len=5, mask key, masked payload
        0x81, 0x85, 0x00, 0x00, 0x00, 0x00, 'H', 'e', 'l', 'l',
        'o',
    };
    var reader: std.Io.Reader = .fixed(&frame_data);

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var ws = WebSocket.init(std.testing.io, .{ .writer = &conn_writer, .reader = &reader }, std.testing.allocator, 0);
    defer ws.deinit();
    const msg = try ws.receive();

    // Should skip ping and return text message
    try std.testing.expectEqual(.text, msg.type);
    try std.testing.expectEqualStrings("Hello", msg.data);

    // Check that pong was sent
    const written = conn_writer.buffered();
    try std.testing.expectEqual(0x8A, written[0]); // FIN + pong
    try std.testing.expectEqual(4, written[1]); // length
    try std.testing.expectEqualStrings("ping", written[2..6]);
}

/// A server-side socket fed `frames`, with what it writes in `out`.
fn serverSocketOver(frames: []const u8, reader: *std.Io.Reader, out: *std.Io.Writer) WebSocket {
    reader.* = .fixed(frames);
    return WebSocket.init(std.testing.io, .{ .writer = out, .reader = reader }, std.testing.allocator, 0);
}

test "WebSocket: a whole message in the middle of a fragmented one is a protocol error" {
    // Masked with a zero key, so the payload bytes are the plaintext.
    const frames = [_]u8{
        // Text, FIN clear: the first piece of a message.
        0x01, 0x82, 0x00, 0x00, 0x00, 0x00, 'h', 'i',
        // Text, FIN set: a whole new message before the first is done.
        0x81, 0x82, 0x00, 0x00, 0x00, 0x00, 'n', 'o',
    };
    var reader: std.Io.Reader = undefined;
    var buf: [64]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    var ws = serverSocketOver(&frames, &reader, &out);
    defer ws.deinit();

    try std.testing.expectError(WebSocket.Error.NestedFragment, ws.receive());
}

test "WebSocket: a fragmented control frame is a protocol error" {
    // Ping with FIN clear.
    const frames = [_]u8{ 0x09, 0x80, 0x00, 0x00, 0x00, 0x00 };
    var reader: std.Io.Reader = undefined;
    var buf: [64]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    var ws = serverSocketOver(&frames, &reader, &out);
    defer ws.deinit();

    try std.testing.expectError(WebSocket.Error.FragmentedControlFrame, ws.receive());
}

test "WebSocket: a close frame with a one-byte payload is a protocol error" {
    const frames = [_]u8{ 0x88, 0x81, 0x00, 0x00, 0x00, 0x00, 0x03 };
    var reader: std.Io.Reader = undefined;
    var buf: [64]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    var ws = serverSocketOver(&frames, &reader, &out);
    defer ws.deinit();

    try std.testing.expectError(WebSocket.Error.InvalidClosePayload, ws.receive());
}

test "WebSocket: a close code that may not be sent is answered with 1002, not echoed" {
    // 1005: reserved for a close with no code, never for the wire. With a
    // reason behind it that is not even UTF-8.
    const frames = [_]u8{ 0x88, 0x83, 0x00, 0x00, 0x00, 0x00, 0x03, 0xED, 0xFF };
    var reader: std.Io.Reader = undefined;
    var buf: [64]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    var ws = serverSocketOver(&frames, &reader, &out);
    defer ws.deinit();

    const msg = try ws.receive();
    try std.testing.expectEqual(.close, msg.type);
    // What arrived is still reported as it was.
    try std.testing.expectEqual(1005, @intFromEnum(msg.close_code.?));
    // What went back is 1002, and none of the peer's reason.
    const written = out.buffered();
    try std.testing.expectEqual(0x88, written[0]);
    try std.testing.expectEqual(2, written[1]);
    try std.testing.expectEqual(1002, std.mem.readInt(u16, written[2..4], .big));
}

test "WebSocket: a close reason that is not UTF-8 is answered with 1007" {
    // 1000 with a reason of one stray continuation byte.
    const frames = [_]u8{ 0x88, 0x83, 0x00, 0x00, 0x00, 0x00, 0x03, 0xE8, 0x80 };
    var reader: std.Io.Reader = undefined;
    var buf: [64]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    var ws = serverSocketOver(&frames, &reader, &out);
    defer ws.deinit();

    try std.testing.expectError(WebSocket.Error.InvalidUtf8, ws.receive());
    const written = out.buffered();
    try std.testing.expectEqual(0x88, written[0]);
    try std.testing.expectEqual(2, written[1]);
    try std.testing.expectEqual(1007, std.mem.readInt(u16, written[2..4], .big));
}

test "WebSocket: readFrame rejects RSV bits" {

    // Frame with RSV1 bit set (0x40)
    const frame_data = [_]u8{
        0xC1, // FIN + RSV1 + text opcode
        0x02,
        'H',
        'i',
    };
    var reader: std.Io.Reader = .fixed(&frame_data);

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var ws = WebSocket.init(std.testing.io, .{ .writer = &conn_writer, .reader = &reader }, std.testing.allocator, 0);
    defer ws.deinit();
    try std.testing.expectError(WebSocket.Error.ReservedFlags, ws.readFrame());
}

test "WebSocket: readFrame rejects large control frame" {

    // Ping frame with 126-byte payload (uses extended length).
    // Test the size limit independent of masking — use client mode so the
    // unmasked frame is otherwise valid.
    const frame_data = [_]u8{
        0x89, // FIN + ping
        126, // extended length indicator
        0x00, 0x7E, // 126 bytes
    } ++ @as([126]u8, @splat(0));
    var reader: std.Io.Reader = .fixed(&frame_data);

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var ws = WebSocket.init(std.testing.io, .{ .writer = &conn_writer, .reader = &reader }, std.testing.allocator, 0);
    defer ws.deinit();
    ws.is_client = true;
    try std.testing.expectError(WebSocket.Error.LargeControlFrame, ws.readFrame());
}

test "WebSocket: writeFrame masked (client mode)" {
    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var reader: std.Io.Reader = .fixed("");

    var ws = WebSocket.init(std.testing.io, .{ .writer = &conn_writer, .reader = &reader }, std.testing.allocator, 0);
    defer ws.deinit();
    ws.is_client = true;
    try ws.writeFrame(.text, "Hello", true, true);

    const written = conn_writer.buffered();
    // FIN + text opcode
    try std.testing.expectEqual(0x81, written[0]);
    // Mask bit set + length = 5
    try std.testing.expectEqual(0x85, written[1]);
    // Bytes 2-5 are the mask key
    const mask_key = written[2..6];
    // Bytes 6-10 are the masked payload
    const masked_payload = written[6..11];
    // Unmask and verify
    var unmasked: [5]u8 = undefined;
    for (&unmasked, 0..) |*byte, i| {
        byte.* = masked_payload[i] ^ mask_key[i % 4];
    }
    try std.testing.expectEqualStrings("Hello", &unmasked);
    // Total length: 1 (header) + 1 (len) + 4 (mask) + 5 (payload) = 11
    try std.testing.expectEqual(11, written.len);
}

/// Collects everything written, suspending on each drain so another task gets
/// a chance to write into the middle of a frame.
const InterleaveProbe = struct {
    interface: std.Io.Writer,
    io: std.Io,
    out: std.ArrayListUnmanaged(u8) = .empty,
    gpa: std.mem.Allocator,
    buf: [8]u8 = undefined,

    fn init(gpa: std.mem.Allocator, io: std.Io) InterleaveProbe {
        return .{
            .interface = .{
                .vtable = &.{ .drain = drain },
                .buffer = &.{},
            },
            .io = io,
            .gpa = gpa,
        };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *InterleaveProbe = @alignCast(@fieldParentPtr("interface", w));
        self.io.sleep(.fromNanoseconds(1), .awake) catch {};
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            self.out.appendSlice(self.gpa, bytes) catch return error.WriteFailed;
            n += bytes.len;
        }
        const pattern = data[data.len - 1];
        for (0..splat) |_| {
            self.out.appendSlice(self.gpa, pattern) catch return error.WriteFailed;
            n += pattern.len;
        }
        return n;
    }
};

test "WebSocket: concurrent sends do not interleave within a frame" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var probe = InterleaveProbe.init(gpa, io);
    defer probe.out.deinit(gpa);
    var reader: std.Io.Reader = .fixed("");

    var ws = WebSocket.init(io, .{ .writer = &probe.interface, .reader = &reader }, gpa, 0);
    defer ws.deinit();

    const a = &@as([300]u8, @splat('a'));
    const b = &@as([300]u8, @splat('b'));

    var fa = try io.concurrent(struct {
        fn run(s: *WebSocket, payload: []const u8) !void {
            try s.send(.text, payload);
        }
    }.run, .{ &ws, a });
    var fb = try io.concurrent(struct {
        fn run(s: *WebSocket, payload: []const u8) !void {
            try s.send(.text, payload);
        }
    }.run, .{ &ws, b });
    try fa.await(io);
    try fb.await(io);

    // Each payload goes out in one write, so it stays contiguous even when
    // interleaved; only the header gets separated from it. Compare whole frames.
    const header = [_]u8{ 0x80 | @as(u8, @intFromEnum(WebSocket.MessageType.text)), 126, 0x01, 0x2C };
    const frame_a = header ++ a.*;
    const frame_b = header ++ b.*;
    const written = probe.out.items;
    const ab = frame_a ++ frame_b;
    const ba = frame_b ++ frame_a;
    if (!std.mem.eql(u8, written, &ab) and !std.mem.eql(u8, written, &ba)) {
        return error.FrameInterleaved;
    }
}

/// A buffered writer whose drained bytes, what reached the socket, land in `out`.
const SocketProbe = struct {
    interface: std.Io.Writer,
    out: std.ArrayListUnmanaged(u8) = .empty,
    gpa: std.mem.Allocator,

    fn init(gpa: std.mem.Allocator, buffer: []u8) SocketProbe {
        return .{
            .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer },
            .gpa = gpa,
        };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *SocketProbe = @alignCast(@fieldParentPtr("interface", w));
        self.out.appendSlice(self.gpa, w.buffered()) catch return error.WriteFailed;
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            self.out.appendSlice(self.gpa, bytes) catch return error.WriteFailed;
            n += bytes.len;
        }
        for (0..splat) |_| {
            self.out.appendSlice(self.gpa, data[data.len - 1]) catch return error.WriteFailed;
            n += data[data.len - 1].len;
        }
        return n;
    }
};

test "WebSocket: autoflush off leaves frames in the buffer until flush or a pong" {
    const gpa = std.testing.allocator;
    var wbuf: [256]u8 = undefined;
    var probe = SocketProbe.init(gpa, &wbuf);
    defer probe.out.deinit(gpa);

    // Masked ping, then masked text; zero mask keys leave the payloads readable.
    const frames = [_]u8{
        0x89, 0x84, 0, 0, 0, 0, 'p', 'i', 'n', 'g',
        0x81, 0x82, 0, 0, 0, 0, 'h', 'i',
    };
    var reader: std.Io.Reader = undefined;
    var ws = serverSocketOver(&frames, &reader, &probe.interface);
    defer ws.deinit();
    ws.autoflush = false;

    try ws.send(.text, "a");
    try ws.send(.text, "b");
    try std.testing.expectEqual(0, probe.out.items.len);
    try ws.flush();
    try std.testing.expectEqualSlices(u8, &.{ 0x81, 1, 'a', 0x81, 1, 'b' }, probe.out.items);

    probe.out.clearRetainingCapacity();
    try ws.send(.text, "c");
    _ = try ws.receive();
    try std.testing.expectEqualSlices(u8, &.{ 0x81, 1, 'c', 0x8A, 4, 'p', 'i', 'n', 'g' }, probe.out.items);
}

test "WebSocket: receiveMany returns the buffered messages and stops at a partial one" {
    // Masked frames with zero mask keys: "a", a ping, "b" + "c" in two
    // fragments, then the start of a frame whose payload has not arrived.
    const frames = [_]u8{ 0x81, 0x81, 0, 0, 0, 0, 'a' } ++
        [_]u8{ 0x89, 0x80, 0, 0, 0, 0 } ++
        [_]u8{ 0x01, 0x81, 0, 0, 0, 0, 'b' } ++
        [_]u8{ 0x80, 0x81, 0, 0, 0, 0, 'c' } ++
        [_]u8{ 0x81, 0x85, 0, 0 };
    var reader: std.Io.Reader = undefined;
    var buf: [64]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    var ws = serverSocketOver(&frames, &reader, &out);
    defer ws.deinit();

    const msgs = try ws.receiveMany();
    try std.testing.expectEqual(2, msgs.len);
    try std.testing.expectEqualStrings("a", msgs[0].data);
    try std.testing.expectEqualStrings("bc", msgs[1].data);
    try std.testing.expectEqualSlices(u8, &.{ 0x8A, 0 }, out.buffered());

    try std.testing.expectError(error.EndOfStream, ws.receiveMany());
}

test "WebSocket: fragmented messages in one batch keep their data" {
    // Masked frames with zero mask keys: "ab" and "cd", each in two fragments.
    const frames = [_]u8{ 0x01, 0x81, 0, 0, 0, 0, 'a' } ++
        [_]u8{ 0x80, 0x81, 0, 0, 0, 0, 'b' } ++
        [_]u8{ 0x02, 0x81, 0, 0, 0, 0, 'c' } ++
        [_]u8{ 0x80, 0x81, 0, 0, 0, 0, 'd' };
    var reader: std.Io.Reader = undefined;
    var buf: [64]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    var ws = serverSocketOver(&frames, &reader, &out);
    defer ws.deinit();

    const msgs = try ws.receiveMany();
    try std.testing.expectEqual(2, msgs.len);
    try std.testing.expectEqual(.text, msgs[0].type);
    try std.testing.expectEqualStrings("ab", msgs[0].data);
    try std.testing.expectEqual(.binary, msgs[1].type);
    try std.testing.expectEqualStrings("cd", msgs[1].data);
}

test "WebSocket: a fragmented message over max_message_size is refused" {
    // Masked frames with zero mask keys: three one-byte fragments.
    const frames = [_]u8{ 0x01, 0x81, 0, 0, 0, 0, 'a' } ++
        [_]u8{ 0x00, 0x81, 0, 0, 0, 0, 'b' } ++
        [_]u8{ 0x80, 0x81, 0, 0, 0, 0, 'c' };
    var reader: std.Io.Reader = undefined;
    var buf: [64]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    var ws = serverSocketOver(&frames, &reader, &out);
    defer ws.deinit();
    ws.max_message_size = 2;

    try std.testing.expectError(WebSocket.Error.MessageTooLarge, ws.receive());
}

test "WebSocket: receiveMany leaves a close for the next batch" {
    // Masked frames with zero mask keys: "a", then a close with code 1000.
    const frames = [_]u8{ 0x81, 0x81, 0, 0, 0, 0, 'a' } ++
        [_]u8{ 0x88, 0x82, 0, 0, 0, 0, 0x03, 0xE8 };
    var reader: std.Io.Reader = undefined;
    var buf: [64]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    var ws = serverSocketOver(&frames, &reader, &out);
    defer ws.deinit();

    const msgs = try ws.receiveMany();
    try std.testing.expectEqual(1, msgs.len);
    try ws.send(.text, msgs[0].data);

    const close = try ws.receiveMany();
    try std.testing.expectEqual(1, close.len);
    try std.testing.expectEqual(.close, close[0].type);
    try std.testing.expectEqualSlices(u8, &.{ 0x81, 1, 'a', 0x88, 2, 0x03, 0xE8 }, out.buffered());
}

test "WebSocket: tryReceive returns null at a partial message and keeps the last one" {
    // Masked frames with zero mask keys: "a", then the first fragment of a
    // message whose last fragment has not arrived.
    const frames = [_]u8{ 0x81, 0x81, 0, 0, 0, 0, 'a' } ++
        [_]u8{ 0x01, 0x81, 0, 0, 0, 0, 'b' };
    var reader: std.Io.Reader = undefined;
    var buf: [64]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    var ws = serverSocketOver(&frames, &reader, &out);
    defer ws.deinit();

    const msg = (try ws.tryReceive()).?;
    try std.testing.expectEqualStrings("a", msg.data);
    try std.testing.expectEqual(null, try ws.tryReceive());
    try std.testing.expectEqualStrings("a", msg.data);
}

test "WebSocket: send reports the real error, not error.WriteFailed" {
    // Too small to hold the frame, so the payload has nowhere to go.
    var buf: [4]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var reader: std.Io.Reader = .fixed("");

    // No socket, but something beneath the writer that recorded a cause --
    // which is all the transport is consulted for.
    var tcp_writer: std.Io.net.Stream.Writer = undefined;
    tcp_writer.err = error.ConnectionResetByPeer;

    var ws = WebSocket.init(std.testing.io, .{
        .writer = &conn_writer,
        .reader = &reader,
        .tcp_writer = &tcp_writer,
    }, std.testing.allocator, 0);
    defer ws.deinit();

    try std.testing.expectError(error.ConnectionResetByPeer, ws.send(.text, &@as([64]u8, @splat('x'))));
}

test "WebSocket: no std.Io sentinel escapes its public API" {
    // `ReadFailed`/`WriteFailed` say only that a read or write failed, which
    // the caller knew when it called. Neither may leave these.
    const ErrorSetOf = struct {
        fn f(comptime func: anytype) type {
            return @typeInfo(@typeInfo(@TypeOf(func)).@"fn".return_type.?).error_union.error_set;
        }
    }.f;
    inline for (.{
        ErrorSetOf(WebSocket.send),
        ErrorSetOf(WebSocket.ping),
        ErrorSetOf(WebSocket.flush),
        ErrorSetOf(WebSocket.close),
        ErrorSetOf(WebSocket.receive),
        ErrorSetOf(WebSocket.receiveMany),
        ErrorSetOf(WebSocket.tryReceive),
    }) |Set| {
        inline for (comptime std.meta.fieldNames(Set)) |e_name| {
            try std.testing.expect(!std.mem.eql(u8, e_name, "WriteFailed"));
            try std.testing.expect(!std.mem.eql(u8, e_name, "ReadFailed"));
        }
    }
}
