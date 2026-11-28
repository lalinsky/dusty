const std = @import("std");
const http = @import("http.zig");
const Request = @import("request.zig").Request;
pub const WebSocket = @import("websocket.zig").WebSocket;
pub const CookieOpts = @import("cookie.zig").CookieOpts;
const serializeCookie = @import("cookie.zig").serializeCookie;
const Connection = @import("server.zig").Connection;
const writeDateLine = @import("server.zig").writeDateLine;
const zlib = @import("zlib");
const build_options = @import("build_options");
const json_lib = if (build_options.json) @import("json") else struct {};
const msgpack_lib = if (build_options.msgpack) @import("msgpack") else struct {};

var no_buf: [0]u8 = .{};

pub const EventWriter = struct {
    body: *StreamingBodyWriter,
    line_in_progress: bool,
    interface: std.Io.Writer,
    /// The real cause behind the generic `error.WriteFailed` that the
    /// `std.Io.Writer` interface has to return. An event long enough to
    /// outgrow the stream's buffer reaches the connection while it is
    /// being written, so a caller filling one from a template finds out
    /// here what went wrong rather than only that something did.
    ///
    /// Everything here writes through the stream underneath, so this is
    /// that writer's answer carried up rather than a second one.
    err: ?Error = null,

    /// What the stream underneath can fail with.
    pub const Error = StreamingBodyWriter.Error;

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *EventWriter = @fieldParentPtr("interface", w);
        const total = writeSegments(self, data, splat) catch |err| switch (err) {
            error.WriteFailed => {
                self.err = self.body.err;
                return error.WriteFailed;
            },
        };
        return w.consume(total);
    }

    fn writeSegments(self: *EventWriter, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        var total: usize = 0;
        for (data[0 .. data.len - 1]) |segment| {
            try writeLines(self, segment);
            total += segment.len;
        }
        if (splat > 0) {
            try writeLines(self, data[data.len - 1]);
            total += data[data.len - 1].len;
        }
        return total;
    }

    fn writeLines(self: *EventWriter, bytes: []const u8) std.Io.Writer.Error!void {
        const out = &self.body.interface;
        var rest = bytes;
        while (std.mem.findScalar(u8, rest, '\n')) |idx| {
            if (!self.line_in_progress) try out.writeAll("data: ");
            const line_end = if (idx > 0 and rest[idx - 1] == '\r') idx - 1 else idx;
            try out.writeAll(rest[0..line_end]);
            try out.writeAll("\n");
            self.line_in_progress = false;
            rest = rest[idx + 1 ..];
        }
        if (rest.len > 0) {
            if (!self.line_in_progress) {
                try out.writeAll("data: ");
                self.line_in_progress = true;
            }
            try out.writeAll(rest);
        }
    }

    /// Closes the event and puts it on the wire. Must be called before the
    /// stream is used again.
    pub fn end(self: *EventWriter) Error!void {
        self.finish() catch |err| switch (err) {
            // Nothing to store: `err` is for the cause `drain` cannot
            // return, and this one goes back to the caller.
            error.WriteFailed => return self.body.err orelse error.Unexpected,
        };
    }

    fn finish(self: *EventWriter) std.Io.Writer.Error!void {
        try self.interface.flush();
        const out = &self.body.interface;
        if (self.line_in_progress) try out.writeAll("\n");
        try out.writeAll("\n");
        return out.flush();
    }
};

/// A Server-Sent Events body. The length is not known up front, so the
/// body is chunked: one chunk per event, and a terminator at the end. The
/// peer can then tell a stream that finished from one that was cut, and
/// the connection outlives the stream.
pub const EventStream = struct {
    body: StreamingBodyWriter,

    /// What sending an event can fail with.
    pub const Error = StreamingBodyWriter.Error || error{InvalidEventField};

    pub const Options = struct {
        event: ?[]const u8 = null,
        id: ?[]const u8 = null,
        retry: ?u32 = null,

        /// A CR or LF in either field would close the line early and let
        /// whoever supplied it write the rest of the event itself.
        fn validate(self: Options) error{InvalidEventField}!void {
            if (self.event) |e| if (std.mem.indexOfAny(u8, e, "\r\n") != null) return error.InvalidEventField;
            if (self.id) |id| if (std.mem.indexOfAny(u8, id, "\r\n") != null) return error.InvalidEventField;
        }
    };

    /// Opens an event whose data is written as it is produced. Call `end`
    /// on the result before touching the stream again.
    pub fn startSend(self: *EventStream, opts: Options) Error!EventWriter {
        try opts.validate();
        try self.body.res.resolve(sendFields(&self.body.interface, opts));
        return .{
            .body = &self.body,
            .line_in_progress = false,
            // Unbuffered: the stream underneath is the buffer, and holding
            // bytes here would only copy them twice.
            .interface = .{ .buffer = &no_buf, .vtable = &.{ .drain = &EventWriter.drain } },
        };
    }

    /// Sends one complete event.
    pub fn send(self: *EventStream, data: []const u8, opts: Options) Error!void {
        try opts.validate();
        return self.body.res.resolve(sendEvent(&self.body.interface, data, opts));
    }

    /// The fields that precede the data. Reports the sentinel, as anything
    /// writing to a `std.Io.Writer` does; the public entry points resolve it.
    fn sendFields(w: *std.Io.Writer, opts: Options) std.Io.Writer.Error!void {
        if (opts.event) |e| try w.print("event: {s}\n", .{e});
        if (opts.id) |id| try w.print("id: {s}\n", .{id});
        if (opts.retry) |r| try w.print("retry: {d}\n", .{r});
    }

    fn sendEvent(w: *std.Io.Writer, data: []const u8, opts: Options) std.Io.Writer.Error!void {
        try sendFields(w, opts);
        var it = std.mem.splitScalar(u8, data, '\n');
        while (it.next()) |line| {
            const stripped = if (line.len > 0 and line[line.len - 1] == '\r') line[0 .. line.len - 1] else line;
            try w.print("data: {s}\n", .{stripped});
        }
        try w.writeAll("\n");
        // One event, one write: an event held back is an event the peer
        // has not had, and the next one may be a long way off.
        return w.flush();
    }
};

/// A buffered response body: segments of the request arena, each allocated
/// when the last one fills and never moved. It is collected only so its
/// length is known before the headers go out, so it is never gathered into
/// one piece; it is sent a segment at a time.
///
/// The last segment belongs to whichever `BodyWriter` is open, and its
/// `len` catches up with it when that writer is flushed or ended, or moves
/// to the next segment.
const BodyBuffer = struct {
    segments: std.DoublyLinkedList = .{},
    /// The bytes in every segment but the last.
    sealed_len: usize = 0,

    const first_segment_len = 512;
    const max_segment_len = 64 * 1024;

    /// A segment's header, with its bytes right behind it in the same
    /// allocation.
    const Segment = struct {
        node: std.DoublyLinkedList.Node = .{},
        len: usize = 0,
        capacity: usize,

        fn create(arena: std.mem.Allocator, capacity: usize) std.mem.Allocator.Error!*Segment {
            const size = std.math.add(usize, @sizeOf(Segment), capacity) catch return error.OutOfMemory;
            const memory = try arena.alignedAlloc(u8, .of(Segment), size);
            const segment: *Segment = @ptrCast(memory.ptr);
            segment.* = .{ .capacity = capacity };
            return segment;
        }

        fn fromNode(node: *std.DoublyLinkedList.Node) *Segment {
            return @fieldParentPtr("node", node);
        }

        fn bytes(self: *Segment) []u8 {
            const base: [*]u8 = @ptrCast(self);
            return base[@sizeOf(Segment)..][0..self.capacity];
        }
    };

    /// With the first segment reserved up front: a short body then never
    /// reaches a writer's vtable, and a writer is never unbuffered, which
    /// `std.Io.Writer.sendFileAll` asserts against. The request arena keeps
    /// its memory between a connection's requests, so this is a bump.
    fn init(arena: std.mem.Allocator) std.mem.Allocator.Error!BodyBuffer {
        var self: BodyBuffer = .{};
        self.segments.append(&(try Segment.create(arena, first_segment_len)).node);
        return self;
    }

    fn last(self: *const BodyBuffer) ?*Segment {
        return if (self.segments.last) |node| Segment.fromNode(node) else null;
    }

    fn len(self: *const BodyBuffer) usize {
        return self.sealed_len + if (self.last()) |segment| segment.len else 0;
    }

    /// Sends the segments in order, up to `max_vecs` in one vectored write.
    fn writeTo(self: *const BodyBuffer, out: *std.Io.Writer) std.Io.Writer.Error!void {
        const max_vecs = 8;
        var vecs: [max_vecs][]const u8 = undefined;
        var n: usize = 0;
        var it = self.segments.first;
        while (it) |node| : (it = node.next) {
            const segment = Segment.fromNode(node);
            vecs[n] = segment.bytes()[0..segment.len];
            n += 1;
            if (n == max_vecs) {
                try out.writeVecAll(vecs[0..n]);
                n = 0;
            }
        }
        if (n > 0) try out.writeVecAll(vecs[0..n]);
    }

    /// Forgets the body, keeping the last segment to write into again.
    fn clear(self: *BodyBuffer) void {
        const segment = self.last() orelse return;
        segment.* = .{ .capacity = segment.capacity };
        self.segments = .{};
        self.segments.append(&segment.node);
        self.sealed_len = 0;
    }

    /// Seals what `w` holds, except its last `preserve` bytes, which start
    /// the next segment, and makes that next segment `w`'s buffer, with
    /// room for `needed` more.
    fn nextSegment(
        self: *BodyBuffer,
        arena: std.mem.Allocator,
        w: *std.Io.Writer,
        needed: usize,
        preserve: usize,
    ) std.mem.Allocator.Error!void {
        const filled = w.buffer[0..w.end];
        // Asking to keep more than is buffered keeps all of it, as the
        // default rebase does.
        const kept = @min(preserve, filled.len);
        const keep = filled[filled.len - kept ..];

        // Doubling, so a large body takes few segments, up to a size past
        // which a bigger one saves nothing. Sized by `preserve` rather than
        // what was kept of it: the caller asserts room for both, whatever
        // was actually buffered.
        const next_len = if (w.buffer.len == 0) first_segment_len else @min(max_segment_len, w.buffer.len * 2);
        const size = @max(next_len, std.math.add(usize, needed, preserve) catch return error.OutOfMemory);
        const next = try Segment.create(arena, size);

        if (self.last()) |current| {
            std.debug.assert(w.buffer.ptr == current.bytes().ptr);
            current.len = filled.len - kept;
            if (current.len == 0) {
                // Nothing of it stays: drop it rather than send it empty.
                self.segments.remove(&current.node);
            } else {
                self.sealed_len += current.len;
            }
        }
        @memcpy(next.bytes()[0..keep.len], keep);
        next.len = keep.len;
        self.segments.append(&next.node);
        w.buffer = next.bytes();
        w.end = keep.len;
    }
};

/// Collects a response body without touching the connection.
///
/// The headers are not sent until the whole response is, so middleware
/// running after the handler can still change them, and the body is sent
/// with a `Content-Length`. Storage comes from the response's arena, so
/// there is no size to pick and nothing for the caller to own.
///
/// `interface` writes straight into the response's current body segment,
/// so a short write is a copy and only a write that does not fit reaches
/// the vtable. As with any buffered writer, what was written reaches the
/// response when the writer is flushed, which `end` does. A failure is
/// recorded in `err`, since the interface can only report `WriteFailed`.
///
/// Bytes in earlier segments are no longer in `interface.buffer`, so
/// `std.Io.Writer.undo` can only take back what the current segment holds.
///
/// Use `StreamingBodyWriter` when the body should go out as it is
/// produced. Either way, `end` must be called before the handler returns.
pub const BodyWriter = struct {
    res: *Response,
    /// Where the bytes go: the response's body, or a buffer built beside it.
    buffer: *BodyBuffer,
    interface: std.Io.Writer,
    /// The real cause behind the generic `error.WriteFailed`. Nothing here
    /// talks to the connection, so this is an allocation failure.
    err: ?Error = null,

    pub const Error = std.mem.Allocator.Error;

    const vtable: std.Io.Writer.VTable = .{
        .drain = drain,
        .flush = flush,
        .rebase = rebase,
    };

    fn init(res: *Response) BodyWriter {
        return .into(res, &res.body_buffer);
    }

    fn into(res: *Response, buffer: *BodyBuffer) BodyWriter {
        const segment = buffer.last();
        return .{
            .res = res,
            .buffer = buffer,
            .interface = .{
                .buffer = if (segment) |seg| seg.bytes() else &.{},
                .end = if (segment) |seg| seg.len else 0,
                .vtable = &vtable,
            },
        };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *BodyWriter = @alignCast(@fieldParentPtr("interface", w));
        const pattern = data[data.len - 1];
        var needed: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            needed = std.math.add(usize, needed, bytes.len) catch return self.fail(error.OutOfMemory);
        }
        const splat_len = std.math.mul(usize, pattern.len, splat) catch return self.fail(error.OutOfMemory);
        needed = std.math.add(usize, needed, splat_len) catch return self.fail(error.OutOfMemory);
        // Called only when `data` does not fit in what is left, so move on
        // to a segment it does fit in.
        self.buffer.nextSegment(self.res.arena, w, needed, 0) catch |err| return self.fail(err);

        const start = w.end;
        for (data[0 .. data.len - 1]) |bytes| {
            @memcpy(w.buffer[w.end..][0..bytes.len], bytes);
            w.end += bytes.len;
        }
        switch (pattern.len) {
            0 => {},
            1 => {
                @memset(w.buffer[w.end..][0..splat], pattern[0]);
                w.end += splat;
            },
            else => for (0..splat) |_| {
                @memcpy(w.buffer[w.end..][0..pattern.len], pattern);
                w.end += pattern.len;
            },
        }
        return w.end - start;
    }

    fn rebase(w: *std.Io.Writer, preserve: usize, minimum_len: usize) std.Io.Writer.Error!void {
        const self: *BodyWriter = @alignCast(@fieldParentPtr("interface", w));
        self.buffer.nextSegment(self.res.arena, w, minimum_len, preserve) catch |err| return self.fail(err);
    }

    /// The segments are the storage, so there is nothing to send: flushing
    /// tells the buffer how much of the current one is written.
    fn flush(w: *std.Io.Writer) std.Io.Writer.Error!void {
        const self: *BodyWriter = @alignCast(@fieldParentPtr("interface", w));
        if (self.buffer.last()) |segment| segment.len = w.end;
    }

    fn fail(self: *BodyWriter, err: Error) std.Io.Writer.Error {
        self.err = err;
        return error.WriteFailed;
    }

    /// Marks the body complete. It is sent with the rest of the response,
    /// once the headers have settled.
    pub fn end(self: *BodyWriter) Error!void {
        // Idempotent, so `defer body.end() catch {}` alongside an explicit
        // `end` on the success path is harmless rather than a second body.
        if (!self.res.body_writer_open) return;
        self.res.body_writer_open = false;
        self.res.body_writer_buffering = false;
        // Cannot fail: see `flush`.
        self.interface.flush() catch unreachable;
        // A write that failed was reported then; the body is not complete
        // for having stopped.
        if (self.err) |err| return err;
    }
};

/// Writes a response body straight to the connection as it is produced.
///
/// The headers are sent when this is created, so nothing can change them
/// afterwards -- `Response.header` and `Response.setCookie` will report
/// `error.HeadersAlreadySent`. Use `BodyWriter` unless the body really
/// should go out incrementally.
///
/// Framing is decided once, at construction: chunked, unless a
/// `Content-Length` header already says how long the body will be, in
/// which case it is streamed as-is.
pub const StreamingBodyWriter = struct {
    res: *Response,
    interface: std.Io.Writer,
    /// The real cause behind the generic `error.WriteFailed` that the
    /// `std.Io.Writer` interface has to return. Recorded when a write
    /// fails, so a handler that catches one can find out what happened
    /// instead of being told only that it did.
    err: ?Error = null,
    /// Set when the body goes out gzipped: what is written goes through it
    /// on the way to the framing.
    compressor: ?*StreamCompressor = null,
    /// Everything a write to the connection can fail with, resolved to its
    /// cause rather than the `std.Io.Writer` sentinel.
    pub const Error = Response.SendError;

    const vtable: std.Io.Writer.VTable = .{
        .drain = drain,
        .flush = flush,
    };

    fn init(res: *Response, buf: []u8, compressor: ?*StreamCompressor) StreamingBodyWriter {
        return .{
            .res = res,
            .interface = .{ .buffer = buf, .vtable = &vtable },
            .compressor = compressor,
        };
    }

    /// Runs `result`, storing what actually went wrong. `drain` is the one
    /// path that cannot hand the cause back -- the `std.Io.Writer` vtable
    /// fixes its error set -- so this is the one place `err` is written.
    fn record(self: *StreamingBodyWriter, result: std.Io.Writer.Error!void) std.Io.Writer.Error!void {
        self.res.resolve(result) catch |cause| {
            self.err = cause;
            return error.WriteFailed;
        };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *StreamingBodyWriter = @alignCast(@fieldParentPtr("interface", w));
        const pending = w.buffered();
        const total = pending.len + std.Io.Writer.countSplat(data, splat);
        // A zero length chunk is the terminator, so an empty drain must
        // send nothing rather than ending the body early.
        if (total == 0) return 0;

        // A HEAD reports the length its GET would have and sends none of
        // it. The handler still writes, and is still charged for what it
        // wrote, so a declared Content-Length is checked the same way.
        if (!self.res.sendsBody()) {
            self.res.body_sent += total;
            return w.consume(total);
        }

        if (self.compressor) |compressor| {
            // Charged by the compressor for what it sends instead.
            try self.record(compressor.write(pending, data, splat));
            return w.consume(total);
        }

        try self.record(self.res.sendFramed(pending, data, splat, total));
        self.res.body_sent += total;
        return w.consume(total);
    }

    /// A flush of a gzipped body has to reach through zlib, which would
    /// otherwise hold on to what it was given until it had more.
    ///
    /// Writing to the connection does not send anything by itself; this is
    /// what does, along with `end`. It reaches the connection even when
    /// nothing is buffered here: the headers wait there for the first body
    /// bytes, and a flush is how a handler that has none yet sends them
    /// anyway.
    fn flush(w: *std.Io.Writer) std.Io.Writer.Error!void {
        const self: *StreamingBodyWriter = @alignCast(@fieldParentPtr("interface", w));
        if (self.compressor) |compressor| {
            try self.record(compressor.flush(w.buffered()));
            w.end = 0;
        } else {
            try std.Io.Writer.defaultFlush(w);
        }
        try self.record(self.res.conn.writer.flush());
    }

    /// Finishes the body: flushes what is left and, for a chunked body,
    /// writes the terminator. Must be called before the handler returns.
    pub fn end(self: *StreamingBodyWriter) (Error || error{ContentLengthMismatch})!void {
        const res = self.res;
        // Idempotent: a second `end` must not write a second terminator,
        // which the peer would read as the start of the next message.
        if (!res.body_writer_open) return;
        res.body_writer_open = false;
        // From here the bytes already sent are the response, whatever
        // happens next, so `write` must not add a terminator or a body to
        // them.
        res.written = true;
        // If this does not finish cleanly the body is not framed the way
        // its headers promised, and the connection cannot carry another
        // response.
        errdefer res.keepalive = false;

        // Not `interface.flush`, which would send what is left of the body
        // on its own: it goes out with the terminator, in the one flush
        // below.
        if (self.compressor) |compressor| {
            try res.resolve(compressor.finish(self.interface.buffered()));
            self.interface.end = 0;
        } else {
            try res.resolve(std.Io.Writer.defaultFlush(&self.interface));
        }
        if (res.chunked and res.sendsBody()) try res.resolve(res.conn.writer.writeAll("0\r\n\r\n"));
        try res.resolve(res.conn.writer.flush());
        // Sending the wrong number of bytes for a declared length leaves
        // the connection out of sync and the client waiting.
        if (res.content_length) |declared| {
            if (res.body_sent != declared) return error.ContentLengthMismatch;
        }
    }
};

/// Gzips a streamed body between the handler and the framing: what the
/// handler writes goes into `gzip`, and what that produces collects in
/// `out` until there is a chunk's worth. Allocated from the arena, since
/// `gzip` writes into `out` by pointer and the body writer holding this is
/// returned by value.
const StreamCompressor = struct {
    res: *Response,
    gzip: zlib.Compress,
    out: std.Io.Writer,
    out_buffer: [out_buffer_len]u8,

    const out_buffer_len = 4096;

    /// The length is not known up front, so the window cannot be fitted
    /// to it: this is about 64K of arena, where zlib's defaults take 256K.
    const options: zlib.Options = .{
        .level = Response.compression_level,
        .window_bits = 13,
        .mem_level = 6,
    };

    fn create(res: *Response) std.mem.Allocator.Error!*StreamCompressor {
        const self = try res.arena.create(StreamCompressor);
        self.res = res;
        self.out = .{ .buffer = &self.out_buffer, .vtable = &.{ .drain = drainOut } };
        // Unbuffered: the body writer's buffer is in front of it already.
        self.gzip = try .init(res.arena, &self.out, &.{}, .gzip, options);
        return self;
    }

    fn write(self: *StreamCompressor, pending: []const u8, data: []const []const u8, splat: usize) std.Io.Writer.Error!void {
        const w = &self.gzip.writer;
        try w.writeAll(pending);
        for (data[0 .. data.len - 1]) |bytes| try w.writeAll(bytes);
        try w.splatBytesAll(data[data.len - 1], splat);
    }

    fn flush(self: *StreamCompressor, pending: []const u8) std.Io.Writer.Error!void {
        try self.gzip.writer.writeAll(pending);
        try self.gzip.writer.flush();
        try self.out.flush();
    }

    fn finish(self: *StreamCompressor, pending: []const u8) std.Io.Writer.Error!void {
        try self.gzip.writer.writeAll(pending);
        try self.gzip.finish();
        try self.out.flush();
    }

    fn drainOut(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *StreamCompressor = @alignCast(@fieldParentPtr("out", w));
        const pending = w.buffered();
        const total = pending.len + std.Io.Writer.countSplat(data, splat);
        if (total == 0) return 0;
        try self.res.sendFramed(pending, data, splat, total);
        self.res.body_sent += total;
        return w.consume(total);
    }
};

/// Whether a response with this status carries a body at all. A 1xx, a
/// 204 and a 304 do not, so a peer reads whatever follows their head as
/// the next response.
fn statusHasBody(status: http.Status) bool {
    const code = @intFromEnum(status);
    return code >= 200 and status != .no_content and status != .not_modified;
}

pub const Response = struct {
    status: http.Status = .ok,
    body: []const u8 = "",
    headers: http.Headers = .{},
    content_type: ?http.ContentType = null,
    arena: std.mem.Allocator,
    /// The body, when it is written rather than set with `body`.
    body_buffer: BodyBuffer = .{},
    conn: *Connection,
    written: bool = false,
    headers_written: bool = false,
    keepalive: bool = true,
    chunked: bool = false,
    streaming: bool = false,
    /// The request was a HEAD, so the headers go out describing the body
    /// a GET would have sent, and the body itself does not. Set by the
    /// server; a handler writes its body either way and does not have to
    /// know.
    head: bool = false,
    /// A body writer was handed out and has not been ended yet.
    body_writer_open: bool = false,
    /// The open body writer is a `BodyWriter`, whose length the response
    /// only learns when it ends.
    body_writer_buffering: bool = false,
    /// The request was HTTP/1.0, so the peer does not understand chunked
    /// encoding. Set by the server.
    http10: bool = false,
    /// Length declared before streaming, if any. On the response rather
    /// than the writer so that `write` can still tell whether the body
    /// that went out matched it, even if the writer was abandoned.
    content_length: ?usize = null,
    /// Body bytes handed to the connection by a streaming writer.
    body_sent: usize = 0,
    /// The request this answers.
    request: *const Request,
    /// Send the body gzipped if the request's `Accept-Encoding` allows it.
    /// Settled with the headers: by `stream`, or by `write` for a buffered
    /// body, which goes out as it is when it is short or does not shrink.
    /// Ignored when the handler set its own `Content-Encoding`,
    /// `Content-Length` or `Content-Range`.
    ///
    /// A strong `ETag` goes out weakened, as `W/"..."`, since the bytes
    /// are no longer the ones it named, and that is the form a client
    /// sends back in `If-None-Match`. `Accept-Ranges` is dropped, since a
    /// range would be taken of the gzipped bytes.
    ///
    /// A 304 has no body, but gets the `Vary` and `ETag` of the 200 it
    /// stands in for, assuming that one was gzipped: a 200 short enough
    /// to go out as it was kept its `ETag` strong, which still matches the
    /// weak one under the weak comparison `If-None-Match` uses.
    compress: bool = false,
    /// The body, when it is a file: opened by `sendFile`, sent and closed
    /// by `write`.
    file: ?BodyFile = null,
    /// Runs the middlewares' `onHeaders` before a stream or an upgrade
    /// sends the headers. Set by the executor, which runs them itself for
    /// a buffered body.
    headers_hook: ?HeadersHook = null,
    /// What failed: recorded by `fail`, by a body read the client got
    /// wrong, or by a handler parameter that is missing or doesn't parse.
    /// When the handler returns an error, it is null unless it is the
    /// failure the server is answering. A handler that recovers and
    /// answers by itself leaves it set.
    failure: ?http.Failure = null,

    pub const HeadersHook = struct {
        ptr: *anyopaque,
        call: *const fn (ptr: *anyopaque) HeadersHookError!void,
    };

    /// A middleware's `onHeaders` failed, so the headers were not sent.
    /// The executor kept the hook's own error, and reports that one if the
    /// handler returns this.
    pub const HeadersHookError = error{ HeadersHookFailed, Canceled };

    pub const BodyFile = struct {
        handle: std.Io.File,
        /// Where in the file the body starts, and how much of it there is.
        offset: u64 = 0,
        size: usize,
    };

    /// What shaping a header can fail with. Nothing here touches the
    /// connection: a header set after the headers went out, a name or value
    /// that would not survive the wire, one header too many.
    pub const HeaderError = error{
        HeadersAlreadySent,
        InvalidHeaderName,
        InvalidHeaderValue,
        TooManyHeaders,
    };

    /// What sending bytes to the peer can fail with, resolved to the cause
    /// the connection recorded. `error.WriteFailed` is the `std.Io.Writer`
    /// vtable's sentinel and says nothing a caller can act on, so it does
    /// not appear here; a writer that failed without recording a cause --
    /// a fixed buffer running out, say -- comes back as `Unexpected`.
    pub const SendError = Connection.WriteError || error{Unexpected};

    /// What `write` can fail with. `ContentLengthMismatch` is a body of
    /// another length than a handler-set Content-Length promises;
    /// `InvalidContentLength` is such a header that is not a number.
    pub const WriteError = HeaderError || SendError || error{ ContentLengthMismatch, InvalidContentLength };

    /// A response to `request`, allocating from its arena.
    pub fn init(request: *const Request, conn: *Connection, max_headers: usize) !Response {
        const arena = request.arena;
        return .{
            .arena = arena,
            .body_buffer = try .init(arena),
            .conn = conn,
            .headers = try http.Headers.init(arena, max_headers),
            .request = request,
        };
    }

    /// Closes a file body that `write` never got to send.
    pub fn deinit(self: *Response) void {
        self.closeFile();
    }

    pub const SendFileOptions = struct {
        /// See `std.Io.Dir.OpenFileOptions.resolve_beneath`.
        resolve_beneath: bool = false,
    };

    pub const SendFileError = std.Io.File.OpenError || std.Io.File.StatError || error{ FileTooBig, NotFile };

    /// Makes the file at `sub_path` in `dir` the body. The file is opened
    /// and checked now, so a missing one is reported here, where it can
    /// still become a 404; it goes out after the handler returns, with
    /// whatever headers the handler and middleware have set by then, and
    /// is closed once sent.
    ///
    /// A directory is `error.IsDir`, and anything else that is not a
    /// regular file, such as a device, is `error.NotFile`. Never compressed.
    pub fn sendFile(self: *Response, dir: std.Io.Dir, sub_path: []const u8, options: SendFileOptions) SendFileError!std.Io.File.Stat {
        std.debug.assert(!self.body_writer_open); // body writer already open
        std.debug.assert(!self.headers_written); // body cannot start after the headers
        std.debug.assert(self.body.len == 0 and self.body_buffer.len() == 0); // body already set
        const io = self.conn.io;
        const handle = try dir.openFile(io, sub_path, .{ .resolve_beneath = options.resolve_beneath });
        errdefer handle.close(io);
        const stat = try handle.stat(io);
        switch (stat.kind) {
            .file => {},
            .directory => return error.IsDir,
            else => return error.NotFile,
        }
        const size = std.math.cast(usize, stat.size) orelse return error.FileTooBig;
        self.closeFile();
        self.file = .{ .handle = handle, .size = size };
        return stat;
    }

    fn closeFile(self: *Response) void {
        const body = self.file orelse return;
        body.handle.close(self.conn.io);
        self.file = null;
    }

    pub fn header(self: *Response, name: []const u8, value: []const u8) HeaderError!void {
        // Not a programmer error: middleware that runs after the handler
        // cannot know whether the handler chose to stream.
        if (self.headers_written) return error.HeadersAlreadySent;
        try http.validateHeaderName(name);
        try http.validateHeaderValue(value);
        try self.headers.put(name, value);
    }

    /// A writer that collects the body without touching the connection.
    /// The headers are not sent until the whole response is, so anything
    /// running after the handler can still change them.
    ///
    /// Call `end` on the result before returning from the handler.
    pub fn writer(self: *Response) BodyWriter {
        self.startBody();
        self.body_writer_buffering = true;
        return .init(self);
    }

    /// A writer that commits the headers now and streams the body as it is
    /// written. Chunked, unless a `Content-Length` header says how long the
    /// body will be, in which case it is streamed as-is. An HTTP/1.0 peer
    /// gets neither: the body is streamed as-is and the connection closed
    /// after it.
    ///
    /// The headers are final when this returns, so nothing can change them
    /// afterwards. They are sent together with the first body bytes, so a
    /// body that fits in `buf` goes out in one write, chunked or not; call
    /// `flush` on the result to send
    /// them before there is any body. Call `end` on the result before
    /// returning.
    pub fn stream(self: *Response, buf: []u8) !StreamingBodyWriter {
        try self.runHeadersHook();
        self.startBody();
        // Everything that can fail comes before anything is committed: a
        // handler that gets an error from here still has open headers,
        // and the error response written in their place must not inherit
        // this one's framing or coding.
        var declared: ?usize = null;
        if (self.headers.get("Content-Length")) |v| {
            declared = std.fmt.parseInt(usize, v, 10) catch return error.InvalidContentLength;
        }
        try self.applyContentType();
        var compression = self.negotiateCompression();
        // Without the memory for a compressor the body goes out as it is,
        // as a buffered one does.
        const compressor: ?*StreamCompressor = if (compression == .gzip and self.sendsBody())
            StreamCompressor.create(self) catch blk: {
                compression = .identity;
                break :blk null;
            }
        else
            null;
        self.headers_written = true;

        if (compression != .off) self.addVary();
        if (compression == .gzip) self.markCompressed();
        if (declared) |len| {
            self.content_length = len;
        } else if (self.http10) {
            // Chunked encoding came with HTTP/1.1. Before it, a body of
            // unknown length ends when the connection does. A response
            // that sends no body needs no such end.
            self.streaming = true;
            if (self.sendsBody()) self.keepalive = false;
        } else {
            self.chunked = true;
        }
        // Left in the buffer for the first body bytes to take with them,
        // which is one write instead of two. Unless the peer is waiting for
        // 100 Continue before it sends the body: these headers are what
        // tell it to stop waiting, and a handler reading the body next
        // would otherwise wait on a peer that is waiting on it.
        const peer_waits = self.request.expects_continue;
        if (peer_waits) {
            try self.resolve(self.sendHeaderAlone(self.conn.writer));
        } else {
            try self.resolve(self.sendHeader(self.conn.writer));
        }
        return .init(self, buf, compressor);
    }

    fn runHeadersHook(self: *Response) HeadersHookError!void {
        const hook = self.headers_hook orelse return;
        return hook.call(hook.ptr);
    }

    fn startBody(self: *Response) void {
        std.debug.assert(!self.body_writer_open); // one body writer per response
        std.debug.assert(!self.headers_written); // body cannot start after the headers
        std.debug.assert(self.body.len == 0 and self.body_buffer.len() == 0); // body already set
        self.body_writer_open = true;
    }

    /// Throws away the body written so far. Not while a body writer is
    /// open: its unflushed bytes are its own, and it would put them back.
    pub fn clearWriter(self: *Response) void {
        std.debug.assert(!self.body_writer_buffering);
        self.body_buffer.clear();
    }

    /// Throws away a body that was started but never finished, so a
    /// replacement can be written in its place. `write` prefers the
    /// buffer over `body`, so without this an error response would be
    /// sent with whatever the failed handler had produced so far.
    ///
    /// Only usable while the headers are still open; once they are on the
    /// wire the framing is already promised and the body cannot be
    /// swapped.
    pub fn resetBody(self: *Response) void {
        std.debug.assert(!self.headers_written);
        // An open writer is abandoned with the body: `end` on it does
        // nothing once it is no longer the open one.
        self.body_writer_open = false;
        self.body_writer_buffering = false;
        self.clearWriter();
        self.body = "";
        self.closeFile();
        // Everything that described the old body has to go with it.
        // `content_type` is the usual way to set one, but a handler can
        // write any of these directly, and then a stale Content-Length
        // is worse than a stale type: the headers go out with a length that
        // is already set left alone, so the peer would be told to read a body
        // of the wrong size and the connection would fall out of step.
        self.content_type = null;
        _ = self.headers.remove("Content-Type");
        _ = self.headers.remove("Content-Length");
        _ = self.headers.remove("Content-Encoding");
    }

    /// Records `status` and returns `error.HttpFail`. If a handler or
    /// middleware returns that error, the server answers with `status`
    /// instead of a 500:
    ///
    ///     if (!valid) return res.fail(.unprocessable_entity, .{ .message = "name is required" });
    ///
    /// `message` is for the client, and must live until the response is
    /// written. `cause` is the error behind the failure, for the logs.
    ///
    /// The answer is the same as for other client errors: plain text, or
    /// `uncaughtError` when `answer_client_errors` is off. The body the
    /// handler wrote is thrown away, but headers such as
    /// `WWW-Authenticate` stay. A handler that catches the error and
    /// returns a different one gets the 500.
    pub fn fail(self: *Response, status: http.Status, options: FailOptions) error{HttpFail} {
        self.failure = .{ .status = status, .message = options.message, .cause = options.cause };
        return error.HttpFail;
    }

    pub const FailOptions = struct {
        message: ?[]const u8 = null,
        cause: ?anyerror = null,
    };

    /// Options for `json`: json.zig's, when it is built in.
    pub const JsonOptions = if (build_options.json) json_lib.EncodeOptions else struct {};

    /// Sets the body to `value` encoded as JSON, with json.zig. A type can
    /// shape its encoding with json.zig's `jsonFormat` or `jsonWrite`. Needs
    /// the `json` build option.
    ///
    /// If the encoding fails, what it wrote is discarded, so the handler can
    /// still send something else.
    pub fn json(self: *Response, value: anytype, options: JsonOptions) !void {
        if (!build_options.json) @compileError("Response.json needs the json build option, set `.json = .bundled` in the dusty dependency");
        // The open writer owns the segment being filled, and would write
        // over this, or publish a length past the end of it.
        if (self.body_writer_buffering) return error.BodyWriterOpen;
        var w = self.writer();
        const result = json_lib.encodeWithOptions(value, &w.interface, options);
        return self.endBody(&w, .json, result);
    }

    /// Renders a template into the body, sent as `content_type`, or as
    /// whatever the response already has when it is null.
    /// `template` is either a function whose last parameter is the
    /// `*std.Io.Writer`, called with `args` followed by the writer, or a type
    /// with `render(args, writer: *std.Io.Writer)`, called with `args` as its
    /// first parameter.
    ///
    /// If the template fails, what it wrote is discarded, so the handler can
    /// still send something else.
    pub fn render(self: *Response, content_type: ?http.ContentType, comptime template: anytype, args: RenderArgs(template)) !void {
        var w = self.writer();
        const result = if (@TypeOf(template) == type)
            template.render(args, &w.interface)
        else
            @call(.auto, template, args ++ .{&w.interface});
        return self.endBody(&w, content_type, result);
    }

    /// Encodes `value` as the body, sent as `content_type`, or as whatever
    /// the response already has when it is null. `encodeFn` is a
    /// serializer's write-to-writer function, its parameters told apart by
    /// type: the `*std.Io.Writer` gets the body, a `std.mem.Allocator` the
    /// response's arena, and the one parameter left gets `value`. That takes
    /// json.zig's `json.encode`, msgpack.zig's `msgpack.encode` and
    /// serde.zig's `toWriter` as they are.
    ///
    /// If the encoding fails, what it wrote is discarded, so the handler can
    /// still send something else.
    pub fn encode(self: *Response, content_type: ?http.ContentType, comptime encodeFn: anytype, value: anytype) !void {
        const params = comptime encodeParams(@TypeOf(encodeFn));
        var w = self.writer();
        // Built in place rather than field by field, so a value known only
        // at compile time, such as a struct literal, can be passed.
        const result = switch (params.len) {
            2 => @call(.auto, encodeFn, .{
                encodeArg(params[0], &w.interface, self.arena, value),
                encodeArg(params[1], &w.interface, self.arena, value),
            }),
            3 => @call(.auto, encodeFn, .{
                encodeArg(params[0], &w.interface, self.arena, value),
                encodeArg(params[1], &w.interface, self.arena, value),
                encodeArg(params[2], &w.interface, self.arena, value),
            }),
            else => unreachable,
        };
        return self.endBody(&w, content_type, result);
    }

    const EncodeParam = enum { writer, allocator, value };

    inline fn encodeArg(
        comptime param: EncodeParam,
        out: *std.Io.Writer,
        arena: std.mem.Allocator,
        value: anytype,
    ) switch (param) {
        .writer => *std.Io.Writer,
        .allocator => std.mem.Allocator,
        .value => @TypeOf(value),
    } {
        return switch (param) {
            .writer => out,
            .allocator => arena,
            .value => value,
        };
    }

    fn encodeParams(comptime F: type) []const EncodeParam {
        const types = paramTypes(F);
        var params: [types.len]EncodeParam = undefined;
        var writers = 0;
        var values = 0;
        for (types, &params) |T, *param| {
            param.* = if (T == *std.Io.Writer) .writer else if (T == std.mem.Allocator) .allocator else .value;
            switch (param.*) {
                .writer => writers += 1,
                .allocator => {},
                .value => values += 1,
            }
        }
        if (writers != 1 or values != 1 or types.len > 3) {
            @compileError("encode: expected a *std.Io.Writer parameter and one for the value, besides an optional std.mem.Allocator");
        }
        const final = params;
        return &final;
    }

    /// Ends a body a template or an encoder wrote, throwing it away if it
    /// failed.
    fn endBody(self: *Response, w: *BodyWriter, content_type: ?http.ContentType, result: anytype) !void {
        result catch |err| {
            const ended = w.end();
            self.clearWriter();
            if (err == error.WriteFailed) try ended;
            return err;
        };
        try w.end();
        if (content_type) |value| self.content_type = value;
    }

    /// Formats the body, sent as `content_type`, or as whatever the
    /// response already has when it is null.
    pub fn print(self: *Response, content_type: ?http.ContentType, comptime fmt: []const u8, args: anytype) BodyWriter.Error!void {
        var w = self.writer();
        w.interface.print(fmt, args) catch {
            w.end() catch |err| {
                self.clearWriter();
                return err;
            };
            unreachable; // the body writer records every failure
        };
        try w.end();
        if (content_type) |value| self.content_type = value;
    }

    fn RenderArgs(comptime template: anytype) type {
        if (@TypeOf(template) == type) {
            const params = paramTypes(@TypeOf(template.render));
            if (params.len != 2) @compileError("render: expected " ++ @typeName(template) ++ ".render(args, writer)");
            return params[0] orelse @compileError("render: " ++ @typeName(template) ++ ".render takes anytype args");
        }
        const params = paramTypes(@TypeOf(template));
        if (params.len == 0 or params[params.len - 1] != *std.Io.Writer) {
            @compileError("render: the last parameter must be *std.Io.Writer");
        }
        var types: [params.len - 1]type = undefined;
        for (params[0 .. params.len - 1], &types) |param, *T| {
            T.* = param orelse @compileError("render: template parameters must not be anytype");
        }
        return @Tuple(&types);
    }

    /// Zig 0.17 replaced `params` with `param_types`.
    fn paramTypes(comptime F: type) []const ?type {
        const info = @typeInfo(F).@"fn";
        if (@hasField(@TypeOf(info), "param_types")) return info.param_types;
        var types: [info.params.len]?type = undefined;
        for (info.params, &types) |param, *T| T.* = param.type;
        const final = types;
        return &final;
    }

    /// Sets the body to `value` encoded as MessagePack, with msgpack.zig. A
    /// type can shape its encoding with msgpack.zig's `msgpackWrite`. Needs
    /// the `msgpack` build option.
    ///
    /// If the encoding fails, what it wrote is discarded, so the handler can
    /// still send something else.
    pub fn msgpack(self: *Response, value: anytype) !void {
        if (!build_options.msgpack) @compileError("Response.msgpack needs the msgpack build option, set `.msgpack = .bundled` in the dusty dependency");
        if (self.body_writer_buffering) return error.BodyWriterOpen;
        return self.encode(.msgpack, msgpack_lib.encode, value);
    }

    pub fn setCookie(self: *Response, name: []const u8, value: []const u8, opts: CookieOpts) !void {
        if (self.headers_written) return error.HeadersAlreadySent;
        const serialized = try serializeCookie(self.arena, name, value, opts);
        try http.validateHeaderValue(serialized);
        try self.headers.add("Set-Cookie", serialized);
    }

    /// Opens a Server-Sent Events body.
    ///
    /// `buf` is what an event is assembled in before it goes at the
    /// connection, and since the body is chunked it is also the chunk size,
    /// unless the body is compressed. One write per event is the point, so
    /// size it so an ordinary event does not split across two.
    pub fn startEventStream(self: *Response, buf: []u8) !EventStream {
        try self.header("Content-Type", "text/event-stream");
        try self.header("Cache-Control", "no-cache");
        // Chunked, like any other body of unknown length. An event stream
        // could be delimited by closing the connection instead, but then a
        // peer cannot tell a stream that ended from one that was cut, and
        // the connection is spent either way.
        //
        // A HEAD gets the headers an event stream would have opened with
        // and none of the events; the body writer already drops what it is
        // given for a HEAD, so no send has to ask.
        //
        // The headers go out now rather than with the first event, which
        // may be a long way off: they are what tells the client the stream
        // is open.
        var body = try self.stream(buf);
        body.interface.flush() catch return body.err orelse error.Unexpected;
        return .{ .body = body };
    }

    /// Upgrade HTTP connection to WebSocket.
    /// Returns null if request is not a valid WebSocket upgrade request.
    pub fn upgradeWebSocket(self: *Response, req: *Request) !?WebSocket {
        // Validate upgrade headers
        const upgrade = req.headers.get("Upgrade") orelse return null;
        if (!std.ascii.eqlIgnoreCase(upgrade, "websocket")) return null;

        const connection = req.headers.get("Connection") orelse return null;
        if (std.ascii.findIgnoreCase(connection, "upgrade") == null) return null;

        const version = req.headers.get("Sec-WebSocket-Version") orelse return null;
        if (!std.mem.eql(u8, version, "13")) return null;

        const key = req.headers.get("Sec-WebSocket-Key") orelse return null;

        // Compute accept key
        var accept_key: [28]u8 = undefined;
        WebSocket.computeAcceptKey(key, &accept_key);

        // Before anything is changed, so a hook that fails leaves a
        // response the error path can still replace.
        try self.runHeadersHook();

        // Send 101 Switching Protocols response
        self.status = .switching_protocols;
        try self.header("Upgrade", "websocket");
        try self.header("Connection", "Upgrade");
        try self.header("Sec-WebSocket-Accept", &accept_key);
        self.streaming = true;
        try self.writeHeader();
        // The connection is the WebSocket's now, and whatever the peer sends
        // after the session is not an HTTP request.
        self.keepalive = false;

        var seed: u64 = undefined;
        req.io.random(std.mem.asBytes(&seed));
        // The server's allocator, not the request arena: the arena is not
        // reset while the WebSocket lives, and could not take back what the
        // message arena gives up between batches. `ws.deinit` frees it.
        return WebSocket.init(req.io, self.conn.transport(), self.conn.allocator, seed);
    }

    /// Turns the sentinel a `std.Io.Writer` reports into the cause the
    /// connection recorded. The one place that answer is worked out: every
    /// public entry point on the response and on the body writers over it
    /// funnels its writes through here, so the sentinel never reaches a
    /// caller. Only a `drain`, whose error set the vtable fixes, cannot --
    /// which is what the writers' `err` fields are for.
    fn resolve(self: *Response, result: std.Io.Writer.Error!void) SendError!void {
        result catch |err| switch (err) {
            error.WriteFailed => return self.conn.getWriteError() orelse error.Unexpected,
        };
    }

    /// Puts `content_type` into the headers. Before `headers_written` is
    /// set, so it goes through the same door as every other header rather
    /// than around it.
    fn applyContentType(self: *Response) HeaderError!void {
        if (self.content_type) |content_type| {
            try self.header("Content-Type", content_type.toContentType());
        }
    }

    /// A HEAD sends none of its body, and neither does a status that has
    /// none, whatever the handler wrote.
    fn sendsBody(self: *const Response) bool {
        return !self.head and statusHasBody(self.status);
    }

    /// zlib's levels 4 and up add lazy matching. On JSON bodies of a few KB,
    /// its default of 6 takes half again the CPU of 3 for 12% fewer bytes.
    const compression_level: zlib.Level = @enumFromInt(3);

    /// A buffered body shorter than this is sent as it is, without trying:
    /// gzip adds 18 bytes of its own.
    const min_compress_len = 128;

    /// What `negotiateCompression` settled on.
    const Compression = enum {
        /// Not asked for, or not for this response.
        off,
        /// Applies, but this client does not take gzip. The response still
        /// varies by `Accept-Encoding`.
        identity,
        gzip,
    };

    /// Whether compression applies to this response at all, and if so,
    /// whether the client takes gzip.
    ///
    /// Settles nothing: the headers that say so go on with `addVary` and
    /// `markCompressed`, which have their room reserved here, so that
    /// nothing fails after a response has started claiming a coding.
    fn negotiateCompression(self: *const Response) Compression {
        if (!build_options.compression or !self.compress) return .off;
        if (self.file != null) return .off;
        const not_modified = self.status == .not_modified;
        if (!not_modified and !statusHasBody(self.status)) return .off;
        if (self.status == .partial_content) return .off;
        // The handler framed, coded or cut the body itself.
        if (self.headers.get("Content-Encoding") != null) return .off;
        if (self.headers.get("Content-Length") != null) return .off;
        if (self.headers.get("Content-Range") != null) return .off;

        // Content-Encoding, except on a 304, and Vary if it is not there
        // yet. Without the room the body goes out as it is, which no cache
        // can get wrong.
        var needed: usize = if (not_modified) 0 else 1;
        if (!self.variesByAcceptEncoding()) needed += 1;
        if (self.headers.keys.len - self.headers.len < needed) return .off;

        return if (http.acceptsGzip(&self.request.headers)) .gzip else .identity;
    }

    /// `Vary: *` included, which says the response varies by anything.
    fn variesByAcceptEncoding(self: *const Response) bool {
        var it = self.headers.iterator();
        while (it.next()) |entry| {
            if (!std.ascii.eqlIgnoreCase(entry.key, "Vary")) continue;
            var names = std.mem.splitScalar(u8, entry.value, ',');
            while (names.next()) |item| {
                const name = std.mem.trim(u8, item, " \t");
                if (std.mem.eql(u8, name, "*") or std.ascii.eqlIgnoreCase(name, "Accept-Encoding")) return true;
            }
        }
        return false;
    }

    fn addVary(self: *Response) void {
        if (self.variesByAcceptEncoding()) return;
        self.headers.add("Vary", "Accept-Encoding") catch unreachable; // reserved
    }

    /// Says the body is gzipped. A strong `ETag` promises the same bytes as
    /// the uncompressed body would have, so it is weakened, or dropped if
    /// there is no memory to weaken it with. `Accept-Ranges` goes too: a
    /// range would be taken of the gzipped bytes, which the handler's own
    /// range support knows nothing about.
    ///
    /// A 304 gets the validators of the gzipped 200 it stands in for, but
    /// no `Content-Encoding`: RFC 9110 §15.4.5 leaves representation
    /// metadata off it.
    fn markCompressed(self: *Response) void {
        _ = self.headers.remove("Accept-Ranges");
        if (self.headers.get("ETag")) |etag| {
            if (!std.mem.startsWith(u8, etag, "W/")) {
                if (std.fmt.allocPrint(self.arena, "W/{s}", .{etag})) |weak| {
                    self.headers.put("ETag", weak) catch unreachable; // replaces
                } else |_| {
                    _ = self.headers.remove("ETag");
                }
            }
        }
        if (self.status == .not_modified) return;
        self.headers.add("Content-Encoding", "gzip") catch unreachable; // reserved
    }

    /// Replaces the buffered body with its gzipped form, unless it is short
    /// or would not shrink. A failure to allocate sends the body as it was.
    fn compressBody(self: *Response) void {
        const len = self.bodyLen();
        if (len < min_compress_len) return;
        const compressed = self.deflateBody(len) catch return;
        if (compressed.len() >= len) return;
        self.body_buffer = compressed;
        self.body = "";
        self.markCompressed();
    }

    fn deflateBody(self: *Response, len: usize) (std.mem.Allocator.Error || std.Io.Writer.Error)!BodyBuffer {
        var compressed: BodyBuffer = try .init(self.arena);
        var out: BodyWriter = .into(self, &compressed);
        // Sized to the body, and zlib's memory with it: a window much past
        // the body finds nothing more to match.
        const window_bits: u4 = @intCast(std.math.clamp(std.math.log2_int_ceil(usize, len), 9, 15));
        var gzip = try zlib.Compress.init(self.arena, &out.interface, &.{}, .gzip, .{
            .level = compression_level,
            .window_bits = window_bits,
            // Any less and the symbol buffer ends deflate blocks early
            // enough to cost a few percent on bodies of about 512 bytes.
            .mem_level = @min(window_bits - 6, 8),
        });
        defer gzip.deinit();
        if (self.body_buffer.len() > 0) try self.body_buffer.writeTo(&gzip.writer) else try gzip.writer.writeAll(self.body);
        try gzip.finish();
        try out.interface.flush();
        return compressed;
    }

    /// Body bytes into the connection's buffer, framed as the headers said:
    /// a chunk, or as they are. Nothing is flushed here; `flush` and `end`
    /// on the body writer decide when they go out.
    fn sendFramed(
        self: *Response,
        pending: []const u8,
        data: []const []const u8,
        splat: usize,
        total: usize,
    ) std.Io.Writer.Error!void {
        const out = self.conn.writer;
        if (self.chunked) {
            // 16 hex digits covers any usize, plus the CRLF.
            var size_buf: [18]u8 = undefined;
            try out.writeAll(std.fmt.bufPrint(&size_buf, "{x}\r\n", .{total}) catch unreachable);
        }
        try out.writeAll(pending);
        for (data[0 .. data.len - 1]) |bytes| try out.writeAll(bytes);
        try out.splatBytesAll(data[data.len - 1], splat);
        if (self.chunked) try out.writeAll("\r\n");
    }

    /// Sends the headers ahead of a body that is not buffered: a stream,
    /// or a protocol upgrade. A buffered body goes out with its headers in
    /// `write`, once its length is known.
    fn writeHeader(self: *Response) WriteError!void {
        if (self.headers_written) return;
        try self.applyContentType();
        self.headers_written = true;
        return self.resolve(self.sendHeaderAlone(self.conn.writer));
    }

    /// The headers with nothing behind them. `write` sends them with a body
    /// and flushes once for both, and `stream` leaves them for its first
    /// body bytes; a WebSocket, or a peer waiting for 100 Continue, has
    /// nothing queued, and the headers must not wait in the buffer for
    /// what is the peer's turn to send.
    fn sendHeaderAlone(self: *Response, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try self.sendHeader(w);
        return w.flush();
    }

    /// The header block on the wire. Reports the sentinel, as anything
    /// writing to a `std.Io.Writer` does; the public entry point resolves it.
    fn sendHeader(self: *Response, w: *std.Io.Writer) std.Io.Writer.Error!void {
        // Write status line
        try w.print("HTTP/1.1 {d} {f}\r\n", .{ @intFromEnum(self.status), self.status });
        if (self.headers.get("Date") == null) try writeDateLine(w, self.request.started_at);

        // Write headers
        var iter = self.headers.iterator();
        while (iter.next()) |entry| {
            try w.print("{s}: {s}\r\n", .{ entry.key, entry.value });
        }

        // Write Connection header based on keepalive. HTTP/1.0 is
        // close-by-default, so a 1.0 peer that asked to keep the connection
        // only does so when told it was kept (RFC 9112 §9.3, appendix C.2.2);
        // without this it waits for an EOF that never comes.
        if (!self.keepalive) {
            try w.writeAll("Connection: close\r\n");
        } else if (self.http10) {
            try w.writeAll("Connection: keep-alive\r\n");
        }

        // Framing, for a status that has a body to frame. RFC 9112 §6.1
        // and RFC 9110 §8.6 forbid both headers on a 1xx or 204; a HEAD
        // still reports the length its GET would have.
        if (statusHasBody(self.status)) {
            if (self.chunked) {
                try w.writeAll("Transfer-Encoding: chunked\r\n");
            } else if (!self.streaming) {
                // Write Content-Length if not manually set (skip for streaming responses like SSE)
                const has_content_length = self.headers.get("Content-Length") != null;
                if (!has_content_length) {
                    try w.print("Content-Length: {d}\r\n", .{self.bodyLen()});
                }
            }
        }

        // End of headers (applies to both chunked and non-chunked)
        try w.writeAll("\r\n");
    }

    pub fn write(self: *Response) WriteError!void {
        if (self.written) {
            return;
        }
        // A handler that failed part way through may never have called
        // `end`. Its buffer is gone, so whatever it held is lost either
        // way; recover rather than take the process down, and make sure a
        // started body is still framed correctly.
        if (self.body_writer_open) {
            self.body_writer_open = false;
            // A body writer that was never ended goes out as far as it was
            // last flushed, framed to match.
            self.body_writer_buffering = false;
            // Streaming under way with a declared length: whatever the
            // writer still held is gone with the handler's buffer, so the
            // body is short. Nothing can make it match the length we
            // promised, and the connection must not be reused -- the peer
            // would read the next response as this body. A chunked body
            // needs no such care: `sendBody` terminates it, and a
            // truncated but well framed body is one the peer can finish,
            // though a gzipped one will not decode to the end.
            if (self.headers_written and !self.chunked) {
                if (self.content_length) |declared| {
                    if (self.body_sent != declared) self.keepalive = false;
                }
            }
            // If nothing was sent yet, a buffered body lives in the arena
            // and is still good, so leave it be: an error handler that
            // built a replacement has already cleared it.
        }
        self.written = true;
        defer self.closeFile();

        // Already false for a chunked response: the streaming writer
        // settled the headers when it sent them.
        const send_header = !self.headers_written;
        if (send_header) {
            try self.applyContentType();
            const compression = self.negotiateCompression();
            if (compression != .off) self.addVary();
            if (compression == .gzip) {
                if (self.status == .not_modified) self.markCompressed() else self.compressBody();
            }
            self.headers_written = true;
        }

        // A length promised by a Content-Length the handler set itself: a
        // body of another length cannot be framed as promised, and the
        // connection cannot carry another response after it.
        // A streamed body is the streaming writer's to account for.
        if (self.sendsBody() and !self.chunked and !self.streaming and self.content_length == null) {
            if (try self.declaredLength()) |declared| {
                if (self.bodyLen() != declared) {
                    self.keepalive = false;
                    return error.ContentLengthMismatch;
                }
            }
        }
        if (self.file) |body| {
            if (send_header) try self.resolve(self.sendHeader(self.conn.writer));
            if (self.sendsBody()) try self.sendFileBody(body);
            return self.resolve(self.conn.writer.flush());
        }
        return self.resolve(self.sendBody(self.conn.writer, send_header));
    }

    fn sendFileBody(self: *Response, body: BodyFile) WriteError!void {
        if (body.size == 0) return;
        // The file reader borrows the free end of the read buffer, which
        // nothing reads into while a response is written. An `Io` that
        // sends a file by copying it may copy through this buffer, in
        // chunks of its size, so what is buffered moves to the front first.
        // Without the move it gets whatever is free, which can be less.
        const read = self.conn.reader;
        read.rebase(read.buffer.len) catch {};
        var reader = body.handle.reader(self.conn.io, read.buffer[read.end..]);
        reader.seekTo(body.offset) catch unreachable; // a new reader is positional
        const sent = self.conn.writer.sendFileAll(&reader, .limited(body.size)) catch |err| switch (err) {
            error.WriteFailed => {
                self.keepalive = false;
                return self.conn.getWriteError() orelse error.Unexpected;
            },
            error.ReadFailed => {
                self.keepalive = false;
                if (reader.err) |e| if (e == error.Canceled) return error.Canceled;
                return error.ContentLengthMismatch;
            },
        };
        // The file shrank since it was opened, and the length already went
        // out with the headers.
        if (sent != body.size) {
            self.keepalive = false;
            return error.ContentLengthMismatch;
        }
    }

    /// The Content-Length the handler set, if it did.
    fn declaredLength(self: *const Response) error{InvalidContentLength}!?usize {
        const value = self.headers.get("Content-Length") orelse return null;
        return std.fmt.parseInt(usize, value, 10) catch error.InvalidContentLength;
    }

    /// The length of the body as set so far: what the body writer
    /// collected, else the `body` field.
    fn bodyLen(self: *const Response) usize {
        if (self.file) |body| return body.size;
        const written = self.body_buffer.len();
        return if (written > 0) written else self.body.len;
    }

    /// Whatever this response still owes the peer, on the wire. Reports the
    /// sentinel, as anything writing to a `std.Io.Writer` does; `write`
    /// resolves it.
    fn sendBody(self: *Response, w: *std.Io.Writer, send_header: bool) std.Io.Writer.Error!void {
        if (self.chunked) {
            // A streaming writer sent the headers; all that is left is the
            // terminator, which is body framing and so is not sent for a
            // HEAD either.
            if (self.sendsBody()) try w.writeAll("0\r\n\r\n");
            return w.flush();
        }

        if (send_header) try self.sendHeader(w);

        // Write body (either from buffer or body field). A HEAD response
        // has already reported its length and must stop here.
        if (self.sendsBody()) {
            if (self.body_buffer.len() > 0) {
                try self.body_buffer.writeTo(w);
            } else {
                try w.writeAll(self.body);
            }
        }

        return w.flush();
    }
};

/// The bytes on the wire with the `Date` line after the status line taken
/// out, once checked to be there.
fn withoutDate(written: []u8) ![]const u8 {
    const status_end = (std.mem.indexOf(u8, written, "\r\n") orelse return error.TestUnexpectedResult) + 2;
    const rest = written[status_end..];
    try std.testing.expect(rest.len >= http.date_line_len);
    try std.testing.expectStringStartsWith(rest, "Date: ");
    try std.testing.expectStringEndsWith(rest[0..http.date_line_len], " GMT\r\n");
    std.mem.copyForwards(u8, rest, rest[http.date_line_len..]);
    return written[0 .. written.len - http.date_line_len];
}

/// The body a response has collected, in one piece, for comparing.
fn testBody(response: *const Response, buf: []u8) ![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    try response.body_buffer.writeTo(&w);
    return w.buffered();
}

fn testRequest(arena: std.mem.Allocator) Request {
    return .{ .arena = arena, .parser = undefined, .transport = undefined };
}

test "Response: body used when buffer is empty" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    response.body = "body content";

    // Don't write to buffer
    try std.testing.expectEqual(0, response.body_buffer.len());

    // Body should be used
    try std.testing.expectEqualStrings("body content", response.body);
}

test "Response: write() with body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    response.body = "Hello World";

    try response.write();

    const written = conn_writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, written, "HTTP/1.1 200") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "Content-Length: 11") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "Hello World") != null);
}

test "Response: write() only writes once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    response.body = "First";

    try response.write();
    const first_len = conn_writer.end;

    // Try writing again with different body
    response.body = "Second";
    try response.write();

    // Should still be the same length (no second write)
    try std.testing.expectEqual(first_len, conn_writer.end);
}

test "Response: writeHeader() basic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    response.status = .created;
    try response.header("X-Custom", "value");
    response.body = "Hello";

    try response.writeHeader();

    const written = conn_writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, written, "HTTP/1.1 201") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "X-Custom: value") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "Content-Length: 5") != null);
    // Body should not be written yet
    try std.testing.expect(std.mem.indexOf(u8, written, "Hello") == null);
}

test "Response: writeHeader() only writes once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    response.body = "Test";

    try response.writeHeader();
    const first_len = conn_writer.end;

    // Try writing header again with different status
    response.status = .bad_request;
    try response.writeHeader();

    // Should still be the same length (no second write)
    try std.testing.expectEqual(first_len, conn_writer.end);
}

test "Response: write() after writeHeader() doesn't duplicate headers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    response.body = "Body content";

    // Write headers first
    try response.writeHeader();
    const header_len = conn_writer.end;

    // Now write the full response (should only add body)
    try response.write();
    const full_len = conn_writer.end;

    // Check that body was added
    const written = conn_writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, written, "Body content") != null);

    // Length should have increased by body length only
    try std.testing.expect(full_len > header_len);
    try std.testing.expectEqual(header_len + "Body content".len, full_len);
}

test "Response: keepalive defaults to true" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    try std.testing.expectEqual(true, response.keepalive);

    response.body = "test";
    try response.write();

    const written = conn_writer.buffered();
    // Should not have Connection: close header when keepalive is true
    try std.testing.expect(std.mem.indexOf(u8, written, "Connection: close") == null);
}

test "Response: Connection close header when keepalive is false" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    response.keepalive = false;
    response.body = "test";

    try response.write();

    const written = conn_writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, written, "Connection: close") != null);
}

test "Response: chunked flag defaults to false" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    const response = try Response.init(&request, &connection, 32);
    try std.testing.expectEqual(false, response.chunked);
}

test "BodyWriter: sends nothing until the response is written" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);

    var body = response.writer();
    try body.interface.writeAll("Hello, ");
    try body.interface.writeAll("World!");
    try body.end();

    // The headers are still open: nothing has gone out yet.
    try std.testing.expectEqual(@as(usize, 0), conn_writer.end);
    try std.testing.expect(!response.headers_written);
    try response.header("X-Late", "still allowed");

    try response.write();
    const written = conn_writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, written, "Content-Length: 13") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "X-Late: still allowed") != null);
    try std.testing.expect(std.mem.endsWith(u8, written, "Hello, World!"));
    try std.testing.expect(!response.chunked);
}

test "BodyWriter: a body larger than one write still arrives whole" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);

    var body = response.writer();
    for (0..100) |i| try body.interface.print("{d},", .{i});
    try body.end();
    try response.write();

    const written = conn_writer.buffered();
    try std.testing.expect(std.mem.endsWith(u8, written, "97,98,99,"));
    try std.testing.expect(!response.chunked);
}

test "StreamingBodyWriter: sends the headers immediately and chunks the body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);

    var body_buf: [1024]u8 = undefined;
    var body = try response.stream(&body_buf);
    try std.testing.expect(response.headers_written);
    // Too late for anyone to change them now.
    try std.testing.expectError(error.HeadersAlreadySent, response.header("X-Late", "no"));

    try body.interface.writeAll("first");
    try body.interface.flush();
    try body.interface.writeAll("second");
    try body.end();

    try std.testing.expectEqualStrings(
        "HTTP/1.1 200 OK\r\n" ++
            "Transfer-Encoding: chunked\r\n" ++
            "\r\n" ++
            "5\r\nfirst\r\n" ++
            "6\r\nsecond\r\n" ++
            "0\r\n\r\n",
        try withoutDate(conn_writer.buffered()),
    );
}

test "StreamingBodyWriter: writes between flushes are framed as one chunk" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);

    var body_buf: [1024]u8 = undefined;
    var body = try response.stream(&body_buf);
    try body.interface.writeAll("aaa");
    try body.interface.writeAll("bbb");
    try body.interface.print("{d}", .{42});
    try body.end();

    // One chunk for all three writes, not three.
    try std.testing.expect(std.mem.endsWith(u8, conn_writer.buffered(), "8\r\naaabbb42\r\n0\r\n\r\n"));
}

test "StreamingBodyWriter: an empty flush does not terminate the body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);

    var body_buf: [1024]u8 = undefined;
    var body = try response.stream(&body_buf);
    try body.interface.writeAll("first");
    try body.interface.flush();
    // Nothing buffered: a zero length chunk here would end the body early.
    try body.interface.flush();
    try body.interface.writeAll("second");
    try body.end();

    try std.testing.expect(std.mem.endsWith(
        u8,
        conn_writer.buffered(),
        "5\r\nfirst\r\n6\r\nsecond\r\n0\r\n\r\n",
    ));
}

test "StreamingBodyWriter: a declared Content-Length streams without chunk framing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    try response.header("Content-Length", "11");

    var body_buf: [4]u8 = undefined;
    var body = try response.stream(&body_buf);
    try body.interface.writeAll("hello ");
    try body.interface.writeAll("world");
    try body.end();

    try std.testing.expect(!response.chunked);
    try std.testing.expectEqualStrings(
        "HTTP/1.1 200 OK\r\n" ++
            "Content-Length: 11\r\n" ++
            "\r\n" ++
            "hello world",
        try withoutDate(conn_writer.buffered()),
    );
}

test "StreamingBodyWriter: reports a body that does not match the declared length" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    try response.header("Content-Length", "11");

    var body_buf: [64]u8 = undefined;
    var body = try response.stream(&body_buf);
    try body.interface.writeAll("short");
    try std.testing.expectError(error.ContentLengthMismatch, body.end());
}

test "StreamingBodyWriter: rejects a Content-Length it cannot parse" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    // A proxy can forward whatever an upstream sent.
    try response.header("Content-Length", "99999999999999999999999999");

    var body_buf: [64]u8 = undefined;
    try std.testing.expectError(error.InvalidContentLength, response.stream(&body_buf));
}

test "StreamingBodyWriter: stream reports the real error, not error.WriteFailed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // Too small to hold the headers, so streaming fails at the start.
    var buf: [4]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);
    connection.tcp_writer.err = error.ConnectionResetByPeer;

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    var body_buf: [64]u8 = undefined;
    try std.testing.expectError(error.ConnectionResetByPeer, response.stream(&body_buf));
}

test "StreamingBodyWriter: end reports the real error, not error.WriteFailed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // What a successful stream puts on the wire before `end` appends the
    // terminator. The failing pass below gets exactly that much room, so the
    // terminator is the first write with nowhere to go.
    const upto_end = blk: {
        var buf: [1024]u8 = undefined;
        var conn_writer: std.Io.Writer = .fixed(&buf);

        var connection: Connection = undefined;
        connection.initWriterForTesting(&conn_writer);

        const request = testRequest(arena.allocator());
        var response = try Response.init(&request, &connection, 32);
        var body_buf: [64]u8 = undefined;
        var body = try response.stream(&body_buf);
        try body.interface.writeAll("hello");
        try body.interface.flush();
        break :blk conn_writer.end;
    };

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(buf[0..upto_end]);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);
    connection.tcp_writer.err = error.ConnectionResetByPeer;

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    var body_buf: [64]u8 = undefined;
    var body = try response.stream(&body_buf);
    try body.interface.writeAll("hello");
    try body.interface.flush();

    try std.testing.expectError(error.ConnectionResetByPeer, body.end());
    // A body that could not be framed as promised cannot share the connection.
    try std.testing.expectEqual(false, response.keepalive);
}

test "Response: write reports the real error, not error.WriteFailed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // Too small to hold the status line, so the first write has nowhere to go.
    var buf: [4]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);
    connection.tcp_writer.err = error.ConnectionResetByPeer;

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    response.body = "hello";

    try std.testing.expectError(error.ConnectionResetByPeer, response.write());
}

test "Response: writeHeader reports the real error, not error.WriteFailed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [4]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);
    connection.tcp_writer.err = error.ConnectionResetByPeer;

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    try std.testing.expectError(error.ConnectionResetByPeer, response.writeHeader());
}

test "Response: a write that recorded no cause reports Unexpected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // The buffer fills with nothing behind it to blame, so there is no
    // cause to resolve to.
    var buf: [4]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    response.body = "hello";

    try std.testing.expectError(error.Unexpected, response.write());
}

test "Response: no std.Io.Writer sentinel escapes the public write API" {
    // `error.WriteFailed` says only that a write failed, which the caller
    // already knew when it called us. Everything below reaches the
    // connection, and none of it may report the sentinel.
    const ErrorSetOf = struct {
        fn f(comptime func: anytype) type {
            return @typeInfo(@typeInfo(@TypeOf(func)).@"fn".return_type.?).error_union.error_set;
        }
    }.f;
    inline for (.{
        Response.WriteError,
        ErrorSetOf(Response.writeHeader),
        ErrorSetOf(Response.write),
        ErrorSetOf(Response.stream),
        ErrorSetOf(Response.startEventStream),
        ErrorSetOf(Response.upgradeWebSocket),
        EventStream.Error,
        EventWriter.Error,
    }) |Set| {
        inline for (comptime std.meta.fieldNames(Set)) |e_name| {
            try std.testing.expect(!std.mem.eql(u8, e_name, "WriteFailed"));
        }
    }
}

test "BodyWriter: end is idempotent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);

    var body = response.writer();
    try body.interface.writeAll("hello");
    try body.end();
    // The `defer body.end() catch {}` that pairs with the line above.
    try body.end();
    try response.write();

    try std.testing.expect(std.mem.endsWith(u8, conn_writer.buffered(), "\r\n\r\nhello"));
}

test "StreamingBodyWriter: end does not write a second terminator" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);

    var body_buf: [64]u8 = undefined;
    var body = try response.stream(&body_buf);
    try body.interface.writeAll("hello");
    try body.end();
    try body.end();

    const written = conn_writer.buffered();
    try std.testing.expect(std.mem.endsWith(u8, written, "5\r\nhello\r\n0\r\n\r\n"));
    // Exactly one terminator.
    try std.testing.expectEqual(
        @as(?usize, null),
        std.mem.indexOfPos(u8, written, std.mem.indexOf(u8, written, "0\r\n\r\n").? + 1, "0\r\n\r\n"),
    );
}

test "Response: an abandoned buffered body goes out as far as it was flushed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);

    var body = response.writer();
    try body.interface.writeAll("hello");
    try body.interface.flush();
    try body.interface.writeAll(" world");
    // Handler returns without calling end, or flushing again.
    try response.write();

    const written = conn_writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, written, "Content-Length: 5\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, written, "\r\n\r\nhello"));
}

test "Response: an abandoned short body closes the connection" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    try response.header("Content-Length", "11");

    var body_buf: [64]u8 = undefined;
    var body = try response.stream(&body_buf);
    try body.interface.writeAll("hello world");
    // Handler returns without end, so the body never leaves its buffer.
    try response.write();

    try std.testing.expectEqual(@as(usize, 0), response.body_sent);
    // The peer would read the next response as this body, so the
    // connection must not be reused.
    try std.testing.expect(!response.keepalive);
}

test "Response: an abandoned chunked body is still terminated" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);

    var body_buf: [64]u8 = undefined;
    var body = try response.stream(&body_buf);
    try body.interface.writeAll("hello");
    try body.interface.flush();
    // Handler returns without end.
    try response.write();

    // Truncated, but framed: the peer knows where the body ended.
    try std.testing.expect(std.mem.endsWith(u8, conn_writer.buffered(), "0\r\n\r\n"));
    try std.testing.expect(response.keepalive);
}

test "StreamingBodyWriter: a failed end does not let write add to the body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    try response.header("Content-Length", "11");

    var body_buf: [64]u8 = undefined;
    var body = try response.stream(&body_buf);
    // What an error handler would leave behind after the body started.
    response.body = "error body";
    try body.interface.writeAll("short");
    try std.testing.expectError(error.ContentLengthMismatch, body.end());

    const after_end = conn_writer.end;
    // The `catch {}` half of `defer body.end() catch {}`: the response is
    // finished either way, so this must add nothing.
    try response.write();
    try std.testing.expectEqual(after_end, conn_writer.end);
    try std.testing.expect(!response.keepalive);
}

test "StreamingBodyWriter: a failed end does not leave a second terminator" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);

    var body_buf: [64]u8 = undefined;
    var body = try response.stream(&body_buf);
    try body.interface.writeAll("hello");
    try body.end();

    const written = conn_writer.buffered();
    try response.write();
    // Already finished, so nothing more goes out.
    try std.testing.expectEqualStrings(written, conn_writer.buffered());
}

test "Response: json() with simple object" {
    if (comptime !build_options.json) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    try response.json(.{ .name = "Alice", .age = 30 }, .{});

    var body_buf: [256]u8 = undefined;
    const buffered = try testBody(&response, &body_buf);
    try std.testing.expectEqualStrings("{\"name\":\"Alice\",\"age\":30}", buffered);

    try std.testing.expectEqual(http.ContentType.json, response.content_type);
}

test "Response: json() writes complete response" {
    if (comptime !build_options.json) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    response.status = .created;
    try response.json(.{ .id = 123, .message = "Created" }, .{});
    try response.write();

    const written = conn_writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, written, "HTTP/1.1 201") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "Content-Type: application/json; charset=UTF-8") != null);
    // Check the actual JSON content length: {"id":123,"message":"Created"}
    const expected_json = "{\"id\":123,\"message\":\"Created\"}";
    try std.testing.expect(std.mem.indexOf(u8, written, expected_json) != null);

    // Build expected content-length string
    var cl_buf: [32]u8 = undefined;
    const cl_str = try std.fmt.bufPrint(&cl_buf, "Content-Length: {d}", .{expected_json.len});
    try std.testing.expect(std.mem.indexOf(u8, written, cl_str) != null);
}

test "Response: json() with array" {
    if (comptime !build_options.json) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    const items = [_]i32{ 1, 2, 3, 4, 5 };
    try response.json(items, .{});

    var body_buf: [256]u8 = undefined;
    const buffered = try testBody(&response, &body_buf);
    try std.testing.expectEqualStrings("[1,2,3,4,5]", buffered);
}

test "Response: json() with nested object" {
    if (comptime !build_options.json) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    try response.json(.{
        .user = .{
            .name = "Bob",
            .id = 42,
        },
        .active = true,
    }, .{});

    var body_buf: [256]u8 = undefined;
    const buffered = try testBody(&response, &body_buf);
    try std.testing.expectEqualStrings("{\"user\":{\"name\":\"Bob\",\"id\":42},\"active\":true}", buffered);
}

test "Response: json() leaves out null optional fields" {
    if (comptime !build_options.json) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    const User = struct { name: []const u8, email: ?[]const u8 = null };
    try response.json(User{ .name = "Bob" }, .{});

    var body_buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("{\"name\":\"Bob\"}", try testBody(&response, &body_buf));
}

test "Response: msgpack() sets the body and its content type" {
    if (comptime !build_options.msgpack) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    try response.msgpack(.{ .id = @as(u8, 7) });
    try response.write();

    const written = conn_writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, written, "Content-Type: application/vnd.msgpack\r\n") != null);
    // A map of one: "id" => 7.
    try std.testing.expect(std.mem.endsWith(u8, written, "\r\n\r\n\x81\xa2id\x07"));
}

/// An event stream over a fixed buffer. Built in place: the response points
/// at the connection and the stream at the response, so none of it can be
/// moved once it exists. `events` is what a test is actually after -- what
/// went out behind the headers.
const TestEventStream = struct {
    arena: std.heap.ArenaAllocator,
    conn_writer: std.Io.Writer,
    connection: Connection,
    request: Request,
    response: Response,
    stream: EventStream,
    header_end: usize,
    decoded: [1024]u8,
    event_buf: [4096]u8 = undefined,

    fn init(self: *TestEventStream, buf: []u8) !void {
        self.arena = .init(std.testing.allocator);
        self.conn_writer = .fixed(buf);
        self.connection.initWriterForTesting(&self.conn_writer);
        self.request = testRequest(self.arena.allocator());
        self.response = try Response.init(&self.request, &self.connection, 32);
        self.stream = try self.response.startEventStream(&self.event_buf);
        self.header_end = self.conn_writer.end;
    }

    fn deinit(self: *TestEventStream) void {
        self.arena.deinit();
    }

    /// What went out behind the headers, still chunk-framed.
    fn raw(self: *TestEventStream) []const u8 {
        return self.conn_writer.buffered()[self.header_end..];
    }

    /// The events with the chunk framing peeled off, so a test about how an
    /// event is formatted does not have to spell out chunk sizes. That the
    /// framing is there at all is asserted on its own, below.
    fn events(self: *TestEventStream) ![]const u8 {
        var rest = self.raw();
        var n: usize = 0;
        while (rest.len > 0) {
            const size_end = std.mem.indexOf(u8, rest, "\r\n") orelse return error.TruncatedChunk;
            const size = try std.fmt.parseInt(usize, rest[0..size_end], 16);
            if (size == 0) break;
            const body = rest[size_end + 2 ..];
            if (body.len < size + 2) return error.TruncatedChunk;
            @memcpy(self.decoded[n..][0..size], body[0..size]);
            n += size;
            rest = body[size + 2 ..];
        }
        return self.decoded[0..n];
    }
};

test "EventStream: send with data only" {
    var buf: [1024]u8 = undefined;
    var t: TestEventStream = undefined;
    try t.init(&buf);
    defer t.deinit();

    try t.stream.send("hello world", .{});

    const written = try t.events();
    try std.testing.expectEqualStrings("data: hello world\n\n", written);
}

test "EventStream: send with event name" {
    var buf: [1024]u8 = undefined;
    var t: TestEventStream = undefined;
    try t.init(&buf);
    defer t.deinit();

    try t.stream.send("payload", .{ .event = "update" });

    const written = try t.events();
    try std.testing.expectEqualStrings("event: update\ndata: payload\n\n", written);
}

test "EventStream: send with all options" {
    var buf: [1024]u8 = undefined;
    var t: TestEventStream = undefined;
    try t.init(&buf);
    defer t.deinit();

    try t.stream.send("payload", .{ .event = "update", .id = "42", .retry = 5000 });

    const written = try t.events();
    try std.testing.expectEqualStrings("event: update\nid: 42\nretry: 5000\ndata: payload\n\n", written);
}

test "EventStream: multiple sends" {
    var buf: [1024]u8 = undefined;
    var t: TestEventStream = undefined;
    try t.init(&buf);
    defer t.deinit();

    try t.stream.send("first", .{});
    try t.stream.send("second", .{ .event = "msg" });

    const written = try t.events();
    try std.testing.expectEqualStrings("data: first\n\nevent: msg\ndata: second\n\n", written);
}

test "Response: startEventStream" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    var event_buf: [4096]u8 = undefined;
    var stream = try response.startEventStream(&event_buf);

    try stream.send("connected", .{});

    const written = conn_writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, written, "HTTP/1.1 200") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "Content-Type: text/event-stream") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "Cache-Control: no-cache") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "data: connected\n\n") != null);
    // The stream has no length to declare, so it is chunked -- which is
    // what lets the peer tell a stream that ended from one that was cut,
    // and lets the connection outlive it.
    try std.testing.expect(std.mem.indexOf(u8, written, "Transfer-Encoding: chunked") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "Content-Length") == null);
    try std.testing.expectEqual(true, response.keepalive);
}

test "EventStream: each event is one chunk" {
    var buf: [1024]u8 = undefined;
    var t: TestEventStream = undefined;
    try t.init(&buf);
    defer t.deinit();

    try t.stream.send("hi", .{});
    try t.stream.send("there", .{ .event = "msg" });

    // One chunk per event, so a peer sees each one whole and as soon as it
    // is sent rather than when the buffer happens to fill.
    try std.testing.expectEqualStrings(
        "a\r\ndata: hi\n\n\r\n" ++
            "18\r\nevent: msg\ndata: there\n\n\r\n",
        t.raw(),
    );
}

test "EventStream: send reports the real error, not error.WriteFailed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // What opening the stream puts on the wire. The failing pass below gets
    // exactly that much room, so the first event has nowhere to go.
    const header_len = blk: {
        var probe: [1024]u8 = undefined;
        var probe_writer: std.Io.Writer = .fixed(&probe);
        var probe_conn: Connection = undefined;
        probe_conn.initWriterForTesting(&probe_writer);
        const request = testRequest(arena.allocator());
        var probe_res = try Response.init(&request, &probe_conn, 32);
        var event_buf: [4096]u8 = undefined;
        _ = try probe_res.startEventStream(&event_buf);
        break :blk probe_writer.end;
    };

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(buf[0..header_len]);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);
    connection.tcp_writer.err = error.ConnectionResetByPeer;

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    var event_buf: [4096]u8 = undefined;
    var stream = try response.startEventStream(&event_buf);

    try std.testing.expectError(error.ConnectionResetByPeer, stream.send("hello", .{}));
    try std.testing.expectEqual(error.ConnectionResetByPeer, stream.body.err.?);
}

test "EventWriter: end reports the real error, not error.WriteFailed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const header_len = blk: {
        var probe: [1024]u8 = undefined;
        var probe_writer: std.Io.Writer = .fixed(&probe);
        var probe_conn: Connection = undefined;
        probe_conn.initWriterForTesting(&probe_writer);
        const request = testRequest(arena.allocator());
        var probe_res = try Response.init(&request, &probe_conn, 32);
        var event_buf: [4096]u8 = undefined;
        _ = try probe_res.startEventStream(&event_buf);
        break :blk probe_writer.end;
    };

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(buf[0..header_len]);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);
    connection.tcp_writer.err = error.ConnectionResetByPeer;

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    var event_buf: [4096]u8 = undefined;
    var stream = try response.startEventStream(&event_buf);

    // The event is held in the stream's buffer, so nothing reaches the
    // connection until `end` closes it.
    var w = try stream.startSend(.{});
    try w.interface.writeAll("hello");
    try std.testing.expectError(error.ConnectionResetByPeer, w.end());
}

test "EventWriter: an event too long for the buffer reports the real error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const header_len = blk: {
        var probe: [1024]u8 = undefined;
        var probe_writer: std.Io.Writer = .fixed(&probe);
        var probe_conn: Connection = undefined;
        probe_conn.initWriterForTesting(&probe_writer);
        const request = testRequest(arena.allocator());
        var probe_res = try Response.init(&request, &probe_conn, 32);
        var event_buf: [4096]u8 = undefined;
        _ = try probe_res.startEventStream(&event_buf);
        break :blk probe_writer.end;
    };

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(buf[0..header_len]);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);
    connection.tcp_writer.err = error.ConnectionResetByPeer;

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    var event_buf: [4096]u8 = undefined;
    var stream = try response.startEventStream(&event_buf);
    var w = try stream.startSend(.{});

    // Longer than the stream holds, so it reaches the connection while it
    // is still being written rather than at `end`. That is what a caller
    // filling an event from a template does, and the interface can only
    // tell them the sentinel.
    const long = try arena.allocator().alloc(u8, event_buf.len + 1);
    @memset(long, 'x');

    try std.testing.expectError(error.WriteFailed, w.interface.writeAll(long));
    try std.testing.expectEqual(error.ConnectionResetByPeer, w.err.?);
    // The stream underneath resolved it, and both copies agree.
    try std.testing.expectEqual(error.ConnectionResetByPeer, stream.body.err.?);
}

test "Response: setCookie basic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    try response.setCookie("session", "abc123", .{});
    response.body = "OK";

    try response.write();

    const written = conn_writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, written, "Set-Cookie: session=abc123\r\n") != null);
}

test "Response: setCookie with options" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    try response.setCookie("auth", "token123", .{
        .path = "/",
        .http_only = true,
        .secure = true,
        .same_site = .strict,
    });
    response.body = "OK";

    try response.write();

    const written = conn_writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, written, "Set-Cookie: auth=token123; Path=/; HttpOnly; Secure; SameSite=Strict\r\n") != null);
}

test "Response: header() rejects CRLF in value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    try std.testing.expectError(error.InvalidHeaderValue, response.header("Location", "/ok\r\nX-Evil: 1"));
    try std.testing.expectError(error.InvalidHeaderValue, response.header("X-Foo", "bar\nbaz"));
    try std.testing.expectError(error.InvalidHeaderValue, response.header("X-Foo", "bar\x00baz"));
}

test "Response: header() rejects invalid name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    try std.testing.expectError(error.InvalidHeaderName, response.header("", "value"));
    try std.testing.expectError(error.InvalidHeaderName, response.header("X-Bad\r\n", "value"));
    try std.testing.expectError(error.InvalidHeaderName, response.header("X: Bad", "value"));
    try std.testing.expectError(error.InvalidHeaderName, response.header("X Bad", "value"));
}

test "Response: setCookie rejects a value that would inject a header" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);

    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    // Caught as a bad cookie value now, which is the earlier and narrower
    // of the two checks -- CRLF is not a cookie-octet in the first place.
    try std.testing.expectError(error.InvalidCookieValue, response.setCookie("session", "abc\r\nSet-Cookie: evil=1", .{}));
    try std.testing.expectError(error.InvalidCookieName, response.setCookie("a;Path=/", "v", .{}));
}

test "EventStream: rejects newline in event and id fields" {
    var buf: [1024]u8 = undefined;
    var t: TestEventStream = undefined;
    try t.init(&buf);
    defer t.deinit();

    try std.testing.expectError(error.InvalidEventField, t.stream.send("ok", .{ .event = "bad\nevent" }));
    try std.testing.expectError(error.InvalidEventField, t.stream.send("ok", .{ .id = "bad\rid" }));
}

test "EventStream: multi-line data splits into multiple data lines" {
    var buf: [1024]u8 = undefined;
    var t: TestEventStream = undefined;
    try t.init(&buf);
    defer t.deinit();

    try t.stream.send("line1\nline2", .{});

    const written = try t.events();
    try std.testing.expectEqualStrings("data: line1\ndata: line2\n\n", written);
}

test "EventStream: CRLF line endings stripped in data" {
    var buf: [1024]u8 = undefined;
    var t: TestEventStream = undefined;
    try t.init(&buf);
    defer t.deinit();

    try t.stream.send("line1\r\nline2", .{});

    const written = try t.events();
    try std.testing.expectEqualStrings("data: line1\ndata: line2\n\n", written);
}

test "EventWriter: basic write" {
    var buf: [1024]u8 = undefined;
    var t: TestEventStream = undefined;
    try t.init(&buf);
    defer t.deinit();

    var ew = try t.stream.startSend(.{});
    try ew.interface.writeAll("hello");
    try ew.end();

    try std.testing.expectEqualStrings("data: hello\n\n", try t.events());
}

test "EventWriter: multi-line" {
    var buf: [1024]u8 = undefined;
    var t: TestEventStream = undefined;
    try t.init(&buf);
    defer t.deinit();

    var ew = try t.stream.startSend(.{});
    try ew.interface.writeAll("line1\nline2");
    try ew.end();

    try std.testing.expectEqualStrings("data: line1\ndata: line2\n\n", try t.events());
}

test "EventWriter: print" {
    var buf: [1024]u8 = undefined;
    var t: TestEventStream = undefined;
    try t.init(&buf);
    defer t.deinit();

    var ew = try t.stream.startSend(.{});
    try ew.interface.print("count: {d}", .{42});
    try ew.end();

    try std.testing.expectEqualStrings("data: count: 42\n\n", try t.events());
}

test "EventWriter: with options" {
    var buf: [1024]u8 = undefined;
    var t: TestEventStream = undefined;
    try t.init(&buf);
    defer t.deinit();

    var ew = try t.stream.startSend(.{ .event = "update", .id = "42" });
    try ew.interface.writeAll("payload");
    try ew.end();

    try std.testing.expectEqualStrings("event: update\nid: 42\ndata: payload\n\n", try t.events());
}

test "EventWriter: multiple writes merged into one event" {
    var buf: [1024]u8 = undefined;
    var t: TestEventStream = undefined;
    try t.init(&buf);
    defer t.deinit();

    var ew = try t.stream.startSend(.{});
    try ew.interface.writeAll("foo");
    try ew.interface.writeAll("bar");
    try ew.end();

    try std.testing.expectEqualStrings("data: foobar\n\n", try t.events());
}

test "EventWriter: writeByte" {
    var buf: [1024]u8 = undefined;
    var t: TestEventStream = undefined;
    try t.init(&buf);
    defer t.deinit();

    var ew = try t.stream.startSend(.{});
    try ew.interface.writeByte('A');
    try ew.interface.writeByte('B');
    try ew.interface.writeByte('C');
    try ew.end();

    try std.testing.expectEqualStrings("data: ABC\n\n", try t.events());
}

test "EventWriter: splatBytesAll" {
    var buf: [1024]u8 = undefined;
    var t: TestEventStream = undefined;
    try t.init(&buf);
    defer t.deinit();

    var ew = try t.stream.startSend(.{});
    try ew.interface.splatBytesAll("ab", 3);
    try ew.end();

    try std.testing.expectEqualStrings("data: ababab\n\n", try t.events());
}

test "Response: resetBody replaces a half written body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    response.content_type = .json;
    var body = response.writer();
    try body.interface.writeAll("{\"half\":");
    // The handler fails here, without ever calling `end`.

    response.resetBody();
    response.status = .internal_server_error;
    response.content_type = .text;
    response.body = "500 Internal Server Error\n";
    try response.write();

    const written = conn_writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, written, "500") != null);
    // The fragment must not survive as the body, nor its length as the
    // Content-Length, nor its content type as the type.
    try std.testing.expect(std.mem.indexOf(u8, written, "half") == null);
    try std.testing.expect(std.mem.indexOf(u8, written, "application/json") == null);
    try std.testing.expect(std.mem.indexOf(u8, written, "Content-Length: 26") != null);
    try std.testing.expect(std.mem.endsWith(u8, written, "500 Internal Server Error\n"));
}

test "Response: resetBody drops the headers that described the old body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    // Set directly rather than through `content_type`, which is the case
    // clearing that field alone does not cover.
    try response.header("Content-Type", "application/json");
    try response.header("Content-Length", "8");
    try response.header("X-Request-Id", "abc");
    var body = response.writer();
    try body.interface.writeAll("{\"half\":");

    response.resetBody();
    response.status = .internal_server_error;
    response.body = "oops\n";
    try response.write();

    const written = conn_writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, written, "application/json") == null);
    // The stale length is the dangerous one: the headers go out with a
    // length that is already set left alone, so the peer would read 8 bytes of a 5
    // byte body and take the rest from the next response.
    try std.testing.expect(std.mem.indexOf(u8, written, "Content-Length: 8") == null);
    try std.testing.expect(std.mem.indexOf(u8, written, "Content-Length: 5") != null);
    // Headers that say nothing about the body are left alone.
    try std.testing.expect(std.mem.indexOf(u8, written, "X-Request-Id: abc") != null);
    try std.testing.expect(std.mem.endsWith(u8, written, "oops\n"));
}

test "Response: a stream to an HTTP/1.0 peer is delimited by closing, not chunked" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    response.http10 = true;
    var stream_buf: [64]u8 = undefined;
    var body = try response.stream(&stream_buf);
    try body.interface.writeAll("hello ");
    try body.interface.writeAll("world");
    try body.end();
    try response.write();

    const written = conn_writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, written, "Transfer-Encoding") == null);
    try std.testing.expect(std.mem.indexOf(u8, written, "Content-Length") == null);
    try std.testing.expect(std.mem.indexOf(u8, written, "Connection: close\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, written, "\r\n\r\nhello world"));
    try std.testing.expect(!response.keepalive);
}

test "Response: a HEAD streamed to an HTTP/1.0 peer keeps the connection" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    response.http10 = true;
    response.head = true;
    var stream_buf: [64]u8 = undefined;
    var body = try response.stream(&stream_buf);
    try body.interface.writeAll("hello");
    try body.end();
    try response.write();

    const written = conn_writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, written, "Transfer-Encoding") == null);
    try std.testing.expect(std.mem.indexOf(u8, written, "Connection: close") == null);
    try std.testing.expect(std.mem.indexOf(u8, written, "Connection: keep-alive\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, written, "\r\n\r\n"));
    try std.testing.expect(response.keepalive);
}

test "Response: a kept HTTP/1.0 connection is announced with Connection: keep-alive" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    response.http10 = true;
    response.body = "hello";
    try response.write();

    const written = conn_writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, written, "Connection: keep-alive\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "Content-Length: 5\r\n") != null);
    try std.testing.expect(response.keepalive);
}

test "Response: an HTTP/1.1 response that keeps the connection sends no Connection header" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    response.body = "hello";
    try response.write();

    try std.testing.expect(std.mem.indexOf(u8, conn_writer.buffered(), "Connection:") == null);
}

test "BodyWriter: a body over many segments goes out whole, with its length" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [32 * 1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    var expected: [10_000]u8 = undefined;
    for (&expected, 0..) |*b, i| b.* = @intCast('a' + i % 26);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    var body = response.writer();
    // Short writes, as an encoder makes, crossing every segment boundary.
    var i: usize = 0;
    while (i < expected.len) : (i += 7) {
        try body.interface.writeAll(expected[i..@min(i + 7, expected.len)]);
    }
    try body.end();
    try std.testing.expect(response.body_buffer.segments.len() > 1);
    try std.testing.expectEqual(expected.len, response.body_buffer.len());
    try response.write();

    const written = conn_writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, written, "Content-Length: 10000\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, written, "\r\n\r\n" ++ expected));
}

test "BodyWriter: a body of more segments than one vectored write takes goes out in order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const total = 600 * 1000;
    const out_buf = try arena.allocator().alloc(u8, total + 1024);
    var conn_writer: std.Io.Writer = .fixed(out_buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    var body = response.writer();
    var chunk: [1000]u8 = undefined;
    for (0..total / chunk.len) |i| {
        @memset(&chunk, @intCast('a' + i % 26));
        try body.interface.writeAll(&chunk);
    }
    try body.end();
    try std.testing.expect(response.body_buffer.segments.len() > 8);
    try response.write();

    const written = conn_writer.buffered();
    const start = std.mem.indexOf(u8, written, "\r\n\r\n").? + 4;
    try std.testing.expect(std.mem.indexOf(u8, written[0..start], "Content-Length: 600000\r\n") != null);
    const sent = written[start..];
    try std.testing.expectEqual(total, sent.len);
    for (0..total / chunk.len) |i| {
        try std.testing.expect(std.mem.allEqual(u8, sent[i * chunk.len ..][0..chunk.len], @intCast('a' + i % 26)));
    }
}

test "BodyWriter: a write bigger than any segment, and a long splat" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [256 * 1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const big: [100 * 1024]u8 = @splat('x');
    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    var body = response.writer();
    try body.interface.writeAll("<");
    try body.interface.writeAll(&big);
    try body.interface.splatByteAll('y', 70 * 1024);
    try body.interface.writeAll(">");
    try body.end();
    try response.write();

    const written = conn_writer.buffered();
    const start = std.mem.indexOf(u8, written, "\r\n\r\n").? + 4;
    try std.testing.expect(std.mem.indexOf(u8, written[0..start], "Content-Length: 174082\r\n") != null);
    const sent = written[start..];
    try std.testing.expectEqual(174082, sent.len);
    try std.testing.expectEqualStrings("<", sent[0..1]);
    try std.testing.expect(std.mem.allEqual(u8, sent[1..][0..big.len], 'x'));
    try std.testing.expect(std.mem.allEqual(u8, sent[1 + big.len ..][0 .. 70 * 1024], 'y'));
    try std.testing.expectEqualStrings(">", sent[sent.len - 1 ..]);
}

test "BodyWriter: rebase keeps the bytes it was asked to preserve" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [8 * 1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    var body = response.writer();
    const head: [500]u8 = @splat('h');
    try body.interface.writeAll(&head);
    // Asks for more room than the first segment has left, keeping the last
    // four bytes contiguous with it.
    const slice = try body.interface.writableSliceGreedyPreserve(4, 1000);
    try std.testing.expect(slice.len >= 1000);
    try std.testing.expectEqualStrings("hhhh", body.interface.buffer[body.interface.end - 4 .. body.interface.end]);
    @memset(slice[0..1000], 't');
    body.interface.advance(1000);
    try body.end();
    try response.write();

    const written = conn_writer.buffered();
    const start = std.mem.indexOf(u8, written, "\r\n\r\n").? + 4;
    const sent = written[start..];
    try std.testing.expectEqual(1500, sent.len);
    try std.testing.expect(std.mem.allEqual(u8, sent[0..500], 'h'));
    try std.testing.expect(std.mem.allEqual(u8, sent[500..], 't'));
}

test "BodyWriter: a file streamed into the body arrives whole" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var content: [3000]u8 = undefined;
    for (&content, 0..) |*b, i| b.* = @intCast('0' + i % 10);
    try tmp.dir.writeFile(io, .{ .sub_path = "body.txt", .data = &content });

    var buf: [8 * 1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    var body = response.writer();
    const file = try tmp.dir.openFile(io, "body.txt", .{});
    defer file.close(io);
    var read_buf: [256]u8 = undefined;
    var file_reader = file.reader(io, &read_buf);
    // Asserts a buffered writer, which a fresh body writer must be.
    _ = try body.interface.sendFileAll(&file_reader, .unlimited);
    try body.end();
    try response.write();

    const written = conn_writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, written, "Content-Length: 3000\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, written, "\r\n\r\n" ++ content));
}

test "BodyWriter: rebase asked to preserve more than is buffered keeps it all" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [4 * 1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    var body = response.writer();
    try body.interface.writeAll("abc");
    const slice = try body.interface.writableSliceGreedyPreserve(100, 1000);
    try std.testing.expect(slice.len >= 1000);
    try std.testing.expectEqualStrings("abc", body.interface.buffered());
    @memcpy(slice[0..3], "def");
    body.interface.advance(3);
    try body.end();
    try response.write();

    try std.testing.expect(std.mem.endsWith(u8, conn_writer.buffered(), "Content-Length: 6\r\n\r\nabcdef"));
}

test "Response: json is refused while a body writer is open" {
    if (comptime !build_options.json) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    var body = response.writer();
    try body.interface.writeAll("[");
    try std.testing.expectError(error.BodyWriterOpen, response.json(.{ .a = 1 }, .{}));
    try body.interface.writeAll("]");
    try body.end();
    try response.write();

    try std.testing.expect(std.mem.endsWith(u8, conn_writer.buffered(), "Content-Length: 2\r\n\r\n[]"));
}

test "BodyWriter: resetBody after several segments leaves only the replacement" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    var body = response.writer();
    try body.interface.splatByteAll('y', 300);
    try body.interface.splatByteAll('z', 5000);
    try body.interface.flush();
    try std.testing.expect(response.body_buffer.segments.len() > 1);
    try std.testing.expectEqual(5300, response.body_buffer.len());
    response.resetBody();
    var again = response.writer();
    try again.interface.writeAll("fresh");
    try again.end();
    try response.write();

    const written = conn_writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, written, "Content-Length: 5\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, written, "\r\n\r\nfresh"));
}

test "Response: a handler's own Content-Length must match the buffered body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    try response.header("Content-Length", "10");
    response.body = "hello";
    try std.testing.expectError(error.ContentLengthMismatch, response.write());
    try std.testing.expect(!response.keepalive);
    try std.testing.expectEqual(0, conn_writer.buffered().len);
}

test "Response: a handler's Content-Length that is not a number is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    try response.header("Content-Length", "five");
    response.body = "hello";
    try std.testing.expectError(error.InvalidContentLength, response.write());
    try std.testing.expectEqual(0, conn_writer.buffered().len);
}

test "Response: a 204 carries no Content-Length and no body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    response.status = .no_content;
    // A handler's mistake, which must not reach the wire.
    response.body = "hello";
    try response.write();

    const written = conn_writer.buffered();
    try std.testing.expect(std.mem.startsWith(u8, written, "HTTP/1.1 204 "));
    try std.testing.expect(std.mem.indexOf(u8, written, "Content-Length") == null);
    try std.testing.expect(std.mem.indexOf(u8, written, "hello") == null);
    try std.testing.expect(std.mem.endsWith(u8, written, "\r\n\r\n"));
}

test "Response: a 204 streamed is neither chunked nor terminated" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    response.status = .no_content;
    var stream_buf: [64]u8 = undefined;
    var body = try response.stream(&stream_buf);
    try body.interface.writeAll("hello");
    try body.end();
    try response.write();

    const written = conn_writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, written, "Transfer-Encoding") == null);
    try std.testing.expect(std.mem.indexOf(u8, written, "hello") == null);
    // The head, and nothing after it: no chunk and no terminator.
    try std.testing.expectEqual(written.len, std.mem.indexOf(u8, written, "\r\n\r\n").? + 4);
}

test "Response: a 304 sends no body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    response.status = .not_modified;
    response.body = "hello";
    try response.write();

    const written = conn_writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, written, "Content-Length") == null);
    try std.testing.expect(std.mem.indexOf(u8, written, "hello") == null);
    try std.testing.expect(std.mem.endsWith(u8, written, "\r\n\r\n"));
}

test "Response: a HEAD reports the length but sends no body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    response.head = true;
    response.content_type = .text;
    response.body = "hello";
    try response.write();

    const written = conn_writer.buffered();
    // The headers are the ones a GET would have got.
    try std.testing.expect(std.mem.indexOf(u8, written, "Content-Length: 5") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "text/plain") != null);
    // The body is not.
    try std.testing.expect(std.mem.endsWith(u8, written, "\r\n\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, written, "hello") == null);
}

test "Response: a HEAD sends no body written through the writer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    response.head = true;
    var body = response.writer();
    try body.interface.writeAll("hello");
    try body.end();
    try response.write();

    const written = conn_writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, written, "Content-Length: 5") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "hello") == null);
    try std.testing.expect(std.mem.endsWith(u8, written, "\r\n\r\n"));
}

test "Response: a streamed HEAD sends the framing headers and nothing after" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    response.head = true;

    var body_buf: [64]u8 = undefined;
    var body = try response.stream(&body_buf);
    try body.interface.writeAll("first");
    try body.interface.flush();
    try body.interface.writeAll("second");
    try body.end();

    // Chunked is what a GET would have been, so it is still announced --
    // but no chunk and no terminator follow it.
    try std.testing.expectEqualStrings(
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n",
        try withoutDate(conn_writer.buffered()),
    );
}

test "Response: a streamed HEAD still checks a declared length" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    response.head = true;
    try response.header("Content-Length", "5");

    var body_buf: [64]u8 = undefined;
    var body = try response.stream(&body_buf);
    // The handler wrote what a GET would have, and is held to the length
    // it promised even though none of it went out.
    try body.interface.writeAll("hello");
    try body.end();

    try std.testing.expectEqualStrings(
        "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\n",
        try withoutDate(conn_writer.buffered()),
    );
}

test "Response: a HEAD event stream sends the headers and no events" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    response.head = true;

    var event_buf: [4096]u8 = undefined;
    var stream = try response.startEventStream(&event_buf);
    try stream.send("hello", .{});
    var w = try stream.startSend(.{ .event = "tick" });
    try w.interface.writeAll("more");
    try w.end();

    // The headers a GET would have opened the stream with, and nothing
    // after them.
    const written = conn_writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, written, "text/event-stream") != null);
    try std.testing.expect(std.mem.endsWith(u8, written, "\r\n\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, written, "hello") == null);
    try std.testing.expect(std.mem.indexOf(u8, written, "tick") == null);
    try std.testing.expect(std.mem.indexOf(u8, written, "data:") == null);
}

fn testGzipRequest(arena: std.mem.Allocator) !Request {
    var request = testRequest(arena);
    request.headers = try http.Headers.init(arena, 4);
    try request.headers.put("Accept-Encoding", "gzip");
    return request;
}

test "Response: a stream refused at the headers leaves nothing for the error response" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = try testGzipRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 2);
    response.compress = true;
    response.content_type = .text;
    try response.header("X-A", "1");
    try response.header("X-B", "2");

    var stream_buf: [64]u8 = undefined;
    try std.testing.expectError(error.TooManyHeaders, response.stream(&stream_buf));

    // What `handleError` does with headers that are still open.
    response.resetBody();
    response.status = .internal_server_error;
    response.body = "oops";
    try response.write();

    const written = conn_writer.buffered();
    try std.testing.expect(std.mem.startsWith(u8, written, "HTTP/1.1 500"));
    try std.testing.expect(std.mem.indexOf(u8, written, "Transfer-Encoding") == null);
    try std.testing.expect(std.mem.indexOf(u8, written, "Content-Encoding") == null);
    try std.testing.expect(std.mem.endsWith(u8, written, "\r\n\r\noops"));
}

test "Response: compress without room for its headers sends the body as it is" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = try testGzipRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 1);
    response.compress = true;
    response.body = &@as([300]u8, @splat('a'));
    try response.write();

    const written = conn_writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, written, "Content-Encoding") == null);
    try std.testing.expect(std.mem.indexOf(u8, written, "Vary") == null);
    try std.testing.expect(std.mem.endsWith(u8, written, "\r\n\r\n" ++ &@as([300]u8, @splat('a'))));
}

test "Response: a gzipped body weakens its ETag and drops Accept-Ranges" {
    if (!build_options.compression) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = try testGzipRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 8);
    response.compress = true;
    try response.header("ETag", "\"v1\"");
    try response.header("Accept-Ranges", "bytes");
    response.body = &@as([300]u8, @splat('a'));
    try response.write();

    const written = conn_writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, written, "Content-Encoding: gzip\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "ETag: W/\"v1\"\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "Accept-Ranges") == null);
}

test "Response: a 304 gets the Vary and ETag of a gzipped 200, without its coding" {
    if (!build_options.compression) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = try testGzipRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 8);
    response.compress = true;
    response.status = .not_modified;
    try response.header("ETag", "\"v1\"");
    try response.write();

    const written = conn_writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, written, "Vary: Accept-Encoding\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "ETag: W/\"v1\"\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "Content-Encoding") == null);
}

test "Response: variesByAcceptEncoding matches whole names, and *" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var connection: Connection = undefined;

    const cases = [_]struct { []const u8, bool }{
        .{ "Origin, accept-encoding", true },
        .{ "*", true },
        .{ "X-Accept-Encoding-Hint", false },
    };
    for (cases) |case| {
        const request = testRequest(arena.allocator());
        var response = try Response.init(&request, &connection, 2);
        try response.header("Vary", case[0]);
        try std.testing.expectEqual(case[1], response.variesByAcceptEncoding());
    }
}

test "Response: a stream without the memory for a compressor goes out as it is" {
    if (!build_options.compression) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var failing = std.testing.FailingAllocator.init(arena.allocator(), .{});

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    // The headers built with the real arena; the response allocates from
    // the failing one.
    var request = try testGzipRequest(arena.allocator());
    request.arena = failing.allocator();
    var response = try Response.init(&request, &connection, 8);
    response.compress = true;
    failing.fail_index = failing.alloc_index;

    var stream_buf: [64]u8 = undefined;
    var w = try response.stream(&stream_buf);
    try w.interface.writeAll("hello");
    try w.end();

    const written = conn_writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, written, "Vary: Accept-Encoding\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "Content-Encoding") == null);
    try std.testing.expect(std.mem.endsWith(u8, written, "\r\n\r\n5\r\nhello\r\n0\r\n\r\n"));
}

const test_templates = struct {
    fn greeting(name: []const u8, count: u32, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("<p>{s} x{d}</p>", .{ name, count });
    }

    const Page = struct {
        const Args = struct { []const u8 };

        fn render(args: Args, w: *std.Io.Writer) std.Io.Writer.Error!void {
            try w.print("<h1>{s}</h1>", .{args[0]});
        }
    };

    fn failing(w: *std.Io.Writer) (std.Io.Writer.Error || error{Broken})!void {
        try w.writeAll("partial");
        return error.Broken;
    }
};

test "Response: render calls a function or a template type" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    try response.render(.html, test_templates.greeting, .{ "hi", 3 });
    var body_buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("<p>hi x3</p>", try testBody(&response, &body_buf));
    try std.testing.expectEqual(.html, response.content_type);

    var page = try Response.init(&request, &connection, 32);
    page.content_type = .xml;
    try page.render(null, test_templates.Page, .{"Title"});
    try std.testing.expectEqualStrings("<h1>Title</h1>", try testBody(&page, &body_buf));
    try std.testing.expectEqual(.xml, page.content_type);
}

const test_encoders = struct {
    /// The value first, as json.zig's `json.encode`.
    fn valueFirst(value: anytype, w: *std.Io.Writer) !void {
        try w.print("[{d}]", .{value});
    }

    /// An allocator and the writer first, as serde.zig's `msgpack.toWriter`.
    fn writerFirst(allocator: std.mem.Allocator, w: *std.Io.Writer, value: anytype) !void {
        try w.writeAll(try std.fmt.allocPrint(allocator, "<{d}>", .{value}));
    }
};

test "Response: encode finds the writer, the allocator and the value by type" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);
    var body_buf: [256]u8 = undefined;

    const request = testRequest(arena.allocator());
    var first = try Response.init(&request, &connection, 32);
    try first.encode(.json, test_encoders.valueFirst, 42);
    try std.testing.expectEqualStrings("[42]", try testBody(&first, &body_buf));
    try std.testing.expectEqual(.json, first.content_type);

    var second = try Response.init(&request, &connection, 32);
    try second.encode(.msgpack, test_encoders.writerFirst, @as(u32, 7));
    try std.testing.expectEqualStrings("<7>", try testBody(&second, &body_buf));
    try std.testing.expectEqual(.msgpack, second.content_type);
}

test "Response: a failed render can be replaced" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    try std.testing.expectError(error.Broken, response.render(.html, test_templates.failing, .{}));
    try response.render(.html, test_templates.Page, .{"Fallback"});
    var body_buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("<h1>Fallback</h1>", try testBody(&response, &body_buf));
}

test "Response: print formats the body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    try response.print(.text, "{s} x{d}", .{ "hi", 3 });
    try response.write();

    try std.testing.expect(std.mem.endsWith(u8, conn_writer.buffered(), "Content-Type: text/plain; charset=UTF-8\r\nContent-Length: 5\r\n\r\nhi x3"));
}

test "Response: a Date header for when the request arrived follows the status line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    var request = testRequest(arena.allocator());
    request.started_at = .fromNanoseconds(784111777 * std.time.ns_per_s);
    var response = try Response.init(&request, &connection, 32);
    response.body = "hi";
    try response.write();

    try std.testing.expectStringStartsWith(conn_writer.buffered(), "HTTP/1.1 200 OK\r\nDate: Sun, 06 Nov 1994 08:49:37 GMT\r\n");
}

test "Response: a Date set by the handler is not sent twice" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    try response.header("date", "Sun, 06 Nov 1994 08:49:37 GMT");
    try response.write();

    try std.testing.expectEqualStrings(
        "HTTP/1.1 200 OK\r\ndate: Sun, 06 Nov 1994 08:49:37 GMT\r\nContent-Length: 0\r\n\r\n",
        conn_writer.buffered(),
    );
}

/// A connection writer that counts the writes that reach the wire: a flush
/// of what is buffered is one, however many pieces it was put together
/// from.
const WriteCounter = struct {
    out: std.Io.Writer,
    buf: [1024]u8 = undefined,
    wire: [1024]u8 = undefined,
    wire_len: usize = 0,
    writes: usize = 0,

    fn init(self: *WriteCounter) void {
        self.* = .{ .out = .{ .buffer = &self.buf, .vtable = &.{ .drain = drain } } };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *WriteCounter = @alignCast(@fieldParentPtr("out", w));
        const total = w.end + std.Io.Writer.countSplat(data, splat);
        if (total == 0) return 0;
        self.append(w.buffered());
        for (data[0 .. data.len - 1]) |bytes| self.append(bytes);
        for (0..splat) |_| self.append(data[data.len - 1]);
        self.writes += 1;
        return w.consume(total);
    }

    fn append(self: *WriteCounter, bytes: []const u8) void {
        @memcpy(self.wire[self.wire_len..][0..bytes.len], bytes);
        self.wire_len += bytes.len;
    }

    fn sent(self: *WriteCounter) []u8 {
        return self.wire[0..self.wire_len];
    }
};

test "StreamingBodyWriter: the headers go out with the first body bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var counter: WriteCounter = undefined;
    counter.init();
    var connection: Connection = undefined;
    connection.initWriterForTesting(&counter.out);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    try response.header("Content-Length", "5");

    var body_buf: [64]u8 = undefined;
    var body = try response.stream(&body_buf);
    // Committed, but not sent on their own.
    try std.testing.expect(response.headers_written);
    try std.testing.expectEqual(0, counter.writes);

    try body.interface.writeAll("hello");
    try body.end();

    try std.testing.expectEqual(1, counter.writes);
    try std.testing.expectEqualStrings(
        "HTTP/1.1 200 OK\r\n" ++
            "Content-Length: 5\r\n" ++
            "\r\n" ++
            "hello",
        try withoutDate(counter.sent()),
    );
}

test "StreamingBodyWriter: flush sends the headers before there is any body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var counter: WriteCounter = undefined;
    counter.init();
    var connection: Connection = undefined;
    connection.initWriterForTesting(&counter.out);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);

    var body_buf: [64]u8 = undefined;
    var body = try response.stream(&body_buf);
    try body.interface.flush();

    try std.testing.expectEqual(1, counter.writes);
    try std.testing.expectEqualStrings(
        "HTTP/1.1 200 OK\r\n" ++
            "Transfer-Encoding: chunked\r\n" ++
            "\r\n",
        try withoutDate(counter.sent()),
    );

    // And no zero length chunk to end the body early.
    try body.interface.writeAll("hi");
    try body.end();
    try std.testing.expect(std.mem.endsWith(u8, counter.sent(), "\r\n\r\n2\r\nhi\r\n0\r\n\r\n"));
}

test "StreamingBodyWriter: a peer waiting for 100 Continue gets the headers right away" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var counter: WriteCounter = undefined;
    counter.init();
    var connection: Connection = undefined;
    connection.initWriterForTesting(&counter.out);

    var request = try testGzipRequest(arena.allocator());
    request.expects_continue = true;
    var response = try Response.init(&request, &connection, 32);

    var body_buf: [64]u8 = undefined;
    var body = try response.stream(&body_buf);
    try std.testing.expectEqual(1, counter.writes);
    try body.end();
}

test "Response: startEventStream sends the headers right away" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var counter: WriteCounter = undefined;
    counter.init();
    var connection: Connection = undefined;
    connection.initWriterForTesting(&counter.out);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    var event_buf: [256]u8 = undefined;
    _ = try response.startEventStream(&event_buf);

    try std.testing.expectEqual(1, counter.writes);
    try std.testing.expect(std.mem.startsWith(u8, counter.sent(), "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, counter.sent(), "Content-Type: text/event-stream\r\n") != null);
}

test "StreamingBodyWriter: a short chunked body goes out in one write, terminator included" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var counter: WriteCounter = undefined;
    counter.init();
    var connection: Connection = undefined;
    connection.initWriterForTesting(&counter.out);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);

    var body_buf: [64]u8 = undefined;
    var body = try response.stream(&body_buf);
    try body.interface.writeAll("hello");
    try body.end();

    try std.testing.expectEqual(1, counter.writes);
    try std.testing.expectEqualStrings(
        "HTTP/1.1 200 OK\r\n" ++
            "Transfer-Encoding: chunked\r\n" ++
            "\r\n" ++
            "5\r\nhello\r\n" ++
            "0\r\n\r\n",
        try withoutDate(counter.sent()),
    );
}

test "StreamingBodyWriter: a flush before end still goes out on its own" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var counter: WriteCounter = undefined;
    counter.init();
    var connection: Connection = undefined;
    connection.initWriterForTesting(&counter.out);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);

    var body_buf: [64]u8 = undefined;
    var body = try response.stream(&body_buf);
    try body.interface.writeAll("first");
    try body.interface.flush();
    try std.testing.expectEqual(1, counter.writes);
    try body.interface.writeAll("second");
    try body.end();
    try std.testing.expectEqual(2, counter.writes);
}

test "StreamingBodyWriter: a body bigger than the buffer is not flushed piece by piece" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var counter: WriteCounter = undefined;
    counter.init();
    var connection: Connection = undefined;
    connection.initWriterForTesting(&counter.out);

    const request = testRequest(arena.allocator());
    var response = try Response.init(&request, &connection, 32);
    try response.header("Content-Length", "11");

    // Drained three times over, but sent once, by `end`.
    var body_buf: [4]u8 = undefined;
    var body = try response.stream(&body_buf);
    try body.interface.writeAll("hello ");
    try body.interface.writeAll("world");
    try std.testing.expectEqual(0, counter.writes);
    try body.end();

    try std.testing.expectEqual(1, counter.writes);
    try std.testing.expect(std.mem.endsWith(u8, counter.sent(), "\r\n\r\nhello world"));
}
