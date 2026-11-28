const std = @import("std");

const http = @import("http.zig");
const RouteInfo = @import("router.zig").RouteInfo;
const RequestParser = @import("parser.zig").RequestParser;
const RequestBodyReader = @import("parser.zig").RequestBodyReader;
const Transport = @import("transport.zig").Transport;
const ParseError = @import("parser.zig").ParseError;
const ServerConfig = @import("config.zig").ServerConfig;
const Listener = @import("config.zig").Listener;
const body_read_reserve = @import("config.zig").body_read_reserve;
const Response = @import("response.zig").Response;
pub const Cookie = @import("cookie.zig").Cookie;
const build_options = @import("build_options");
const json_lib = if (build_options.json) @import("json") else struct {};
const msgpack_lib = if (build_options.msgpack) @import("msgpack") else struct {};

const placeholder_listener: Listener = .{ .address = .{ .ip = .{ .ip4 = .unspecified(0) } } };

/// The per-request data an app declares as `App.RequestContext`, or an
/// empty struct when it declares none.
pub fn RequestContext(comptime App: type) type {
    if (App == void or !@hasDecl(App, "RequestContext")) return struct {};
    const S = App.RequestContext;
    if (@typeInfo(S) != .@"struct") @compileError(@typeName(App) ++ ".RequestContext must be a struct");
    const info = @typeInfo(S).@"struct";
    // Zig 0.17 split `fields` into parallel arrays.
    if (@hasField(@TypeOf(info), "fields")) {
        for (info.fields) |f| {
            if (f.default_value_ptr == null) @compileError(@typeName(App) ++ ".RequestContext." ++ f.name ++ " needs a default value");
        }
    } else {
        for (info.field_names, info.field_attrs) |name, attrs| {
            if (attrs.default_value_ptr == null) @compileError(@typeName(App) ++ ".RequestContext." ++ name ++ " needs a default value");
        }
    }
    return S;
}

const ContextPtr = struct {
    ptr: ?*anyopaque,
    tag: if (std.debug.runtime_safety) ?*const anyopaque else void,

    pub const empty: ContextPtr = .{ .ptr = null, .tag = if (std.debug.runtime_safety) null else {} };

    pub fn init(comptime T: type, ptr: *T) ContextPtr {
        return .{ .ptr = ptr, .tag = if (std.debug.runtime_safety) tagOf(T) else {} };
    }

    pub inline fn get(self: ContextPtr, comptime T: type) *T {
        const ptr = self.ptr orelse @panic("request has no context attached");
        if (std.debug.runtime_safety and self.tag != tagOf(T)) {
            @panic("request context read as " ++ @typeName(T) ++ ", which is not the server's");
        }
        return @ptrCast(@alignCast(ptr));
    }

    /// A distinct address for each type, so a cast back from `*anyopaque`
    /// can be checked.
    fn tagOf(comptime T: type) *const anyopaque {
        return &struct {
            // Captured so each `T` gets its own struct, and its own `byte`.
            const Type = T;
            var byte: u8 = 0;
        }.byte;
    }
};

pub const Request = struct {
    method: http.Method = undefined,
    url: []const u8 = "",
    /// `url` up to the query, decoded. Routes are matched on its segments as
    /// they were split at each literal '/', so an escaped one in it is part
    /// of a segment, not a separator.
    path: []const u8 = "",
    /// `url` after the '?', raw.
    query_string: []const u8 = "",
    version_major: u8 = 0,
    version_minor: u8 = 0,
    headers: http.Headers = .{},
    content_type: ?http.ContentType = null,
    /// The coding the body arrived in. Undone by the body reader unless
    /// `config.decompress` is off, in which case reading the body yields
    /// what the wire carried.
    ///
    /// Once it is being undone the `Content-Encoding` header is removed,
    /// because it would describe the body a handler is about to read as
    /// something it is not. This still says what arrived.
    content_encoding: http.ContentEncoding = .identity,
    /// How long the body was on the wire, when the headers said. Removed
    /// from the headers alongside the coding for the same reason, and kept
    /// here for the same one.
    content_length: ?usize = null,
    /// The route the request matched, null when none did.
    route: ?*const RouteInfo = null,
    /// Decoded, so a value can hold a '/' that arrived escaped.
    params: http.Params = .{},
    query: http.Params = .{},
    /// The client address. This is the socket peer unless
    /// `ServerConfig.trusted_proxy_hops` resolves it through
    /// `X-Forwarded-For`. A Unix socket peer has no address of its own and is
    /// reported as IPv4 loopback, which is what both zio and
    /// `std.Io.Threaded` substitute on accept. A forwarded address has port
    /// zero because the header does not carry the client's source port.
    remote_address: std.Io.net.IpAddress = .{ .ip4 = .unspecified(0) },
    /// The listener the connection came in on: one of those in
    /// `ServerConfig.listeners`, so a handler can compare it against them or
    /// read its address. A placeholder in a request the server did not build.
    listener: *const Listener = &placeholder_listener,
    /// Whether the connection is TLS.
    secure: bool = false,
    /// When the request arrived, by the wall clock. Used for the `Date` header.
    started_at: std.Io.Timestamp = .zero,

    arena: std.mem.Allocator,
    io: std.Io = undefined,

    // Installed by the server for real requests. Kept as a callback so this
    // module does not depend on the server's backend-specific timer type.
    _timeout_context: ?*anyopaque = null,
    _set_timeout: ?*const fn (*anyopaque, std.Io, std.Io.Timeout) void = null,

    // Body reading support
    parser: *RequestParser,
    transport: Transport,
    config: ServerConfig.Request = .{},
    _body: ?[]const u8 = null,
    _body_read: bool = false,
    // Set up on the first body read that calls for decoding, and kept so a
    // second `reader()` does not build a second decoder over the same body.
    _decode: ?*RequestBodyReader.Decode = null,
    _body_reader_taken: bool = false,
    // What the last failed body read failed with.
    _body_err: ?anyerror = null,
    // The non-empty segments of `path`, each a slice of it.
    _segments: []const []const u8 = &.{},
    // Room for what routing a typical request needs, so it takes nothing
    // from the arena. `_segments`, `params` and `query` point into it, so a
    // request must not be moved while it is being served.
    _segment_buf: [16][]const u8 = undefined,
    _param_buf: [8]http.Params.Entry = undefined,
    _query_buf: [16]http.Params.Entry = undefined,
    _fd: http.Params = .{},
    _fd_read: bool = false,
    _mfd: std.StringHashMapUnmanaged(MultipartForm.Entry) = .{},
    _mfd_read: bool = false,
    // The executor's `RequestContext`, attached by the server until the
    // response is written.
    _ctx: ContextPtr = .empty,

    // 100-continue support
    response: ?*Response = null,
    expects_continue: bool = false,

    pub fn reset(self: *Request) void {
        const arena = self.arena;
        const io = self.io;
        const parser = self.parser;
        const transport = self.transport;
        const cfg = self.config;
        const res = self.response;
        const timeout_context = self._timeout_context;
        const set_timeout = self._set_timeout;
        // Belongs to the connection, not the request, so it outlives the
        // reset the way the reader and the parser do.
        const addr = self.remote_address;
        const listener = self.listener;
        const secure = self.secure;
        self.* = .{
            .arena = arena,
            .io = io,
            .parser = parser,
            .transport = transport,
            .config = cfg,
            .response = res,
            .remote_address = addr,
            .listener = listener,
            .secure = secure,
            ._timeout_context = timeout_context,
            ._set_timeout = set_timeout,
        };
    }

    /// The `RequestContext` of this request, as middleware sees it through
    /// `executor.ctx`. Valid until the response has been written.
    pub fn ctx(self: *const Request, comptime App: type) *RequestContext(App) {
        return self._ctx.get(RequestContext(App));
    }

    /// Replaces the deadline for this request. A duration starts now, a
    /// deadline is absolute, and `.none` disables the deadline. The server
    /// installs its normal keepalive deadline after the handler returns.
    ///
    /// Call from the connection's handler task, not concurrently from a task
    /// spawned by the handler.
    pub fn setTimeout(self: *Request, timeout: std.Io.Timeout) void {
        const set = self._set_timeout orelse return;
        set(self._timeout_context.?, self.io, timeout);
    }

    /// The request body: transfer framing undone, and the content coding
    /// too unless `config.decompress` is off. Read through `.interface`,
    /// and `.err` says what an `error.ReadFailed` from it actually was.
    ///
    /// `buffer` is where bytes wait between the connection and the caller,
    /// the way `Response.stream` takes one for the other direction. It is
    /// what `peek` and the `take` family read out of, so size it for the
    /// longest thing they need to see at once; an empty slice is fine for a
    /// caller that only streams or discards.
    ///
    /// One per body. `body` takes it if you have not, so a handler that
    /// streams cannot then ask for the body whole.
    pub fn reader(self: *Request, buffer: []u8) !RequestBodyReader {
        var r = RequestBodyReader.init(self.parser, self.transport, buffer);

        // Once the body is in memory there is nothing left on the wire, and
        // what is cached has already been decoded.
        if (self._body_read) {
            r.interface = .fixed(self._body orelse &.{});
            return r;
        }

        // The buffer belongs to the caller, so a second reader starts empty
        // and whatever the first one had buffered is unreachable -- bytes off
        // the body, with nothing to say they went missing.
        std.debug.assert(!self._body_reader_taken); // one body reader per request

        r.request = self;
        if (self._decode) |decode| {
            r.decode = decode;
        } else if (self.config.decompress) {
            r.startDecoding(self.arena, self.content_encoding) catch |err| {
                self.setBodyError(err);
                return err;
            };
            if (r.decode != null) self.dropEncodedBodyHeaders();
            self._decode = r.decode;
        }

        // Claimed only once there is a reader to claim it for. A coding we
        // cannot undo fails above, and nothing was read; a caller that
        // handles that error has to be able to ask again.
        self._body_reader_taken = true;
        return r;
    }

    /// Both of these describe the body as it arrived, and it is not going
    /// to arrive that way any more: what the handler reads is decoded, and
    /// a longer or shorter number of bytes. Leaving them is how a proxy
    /// comes to forward plain bytes labelled `gzip`. `content_encoding` and
    /// `content_length` keep the answer for a handler that wants it.
    fn dropEncodedBodyHeaders(self: *Request) void {
        _ = self.headers.remove("Content-Encoding");
        _ = self.headers.remove("Content-Length");
    }

    /// Read the entire body into memory. Result is cached for subsequent calls.
    pub fn body(self: *Request) !?[]const u8 {
        if (self._body_read) {
            return self._body;
        }

        // Nothing to stage: `allocRemaining` streams straight into the arena.
        var no_buf: [0]u8 = .{};
        var r = try self.reader(&no_buf);
        const result = r.interface.allocRemaining(self.arena, .limited(self.config.max_body_size)) catch |err| switch (err) {
            error.StreamTooLong => {
                self.setBodyError(error.BodyTooBig);
                return error.BodyTooBig;
            },
            // The interface can only say that a read failed; the reader
            // holds what it was.
            error.ReadFailed => return r.err orelse error.Unexpected,
            else => |e| return e,
        };

        self._body_read = true;
        if (result.len == 0) {
            self._body = null;
            return null;
        }
        self._body = result;
        return result;
    }

    /// Keeps what a body read failed with. When the client is at fault, it
    /// is also recorded as the response's `failure`, which the server
    /// answers if the handler returns that error.
    pub fn setBodyError(self: *Request, err: anyerror) void {
        self._body_err = err;
        const status = bodyErrorStatus(err) orelse return;
        if (self.response) |res| res.failure = .{ .status = status, .cause = err };
    }

    fn bodyErrorStatus(err: anyerror) ?http.Status {
        return switch (err) {
            error.BodyTooBig => .payload_too_large,
            // RFC 9110 15.5.16 names this status for an unsupported content coding.
            error.UnsupportedContentEncoding => .unsupported_media_type,
            error.InvalidChunkSize,
            error.ChunkFramingTooLarge,
            error.InvalidHeaderToken,
            error.ParseFailed,
            error.IncompleteBody,
            error.CorruptInput,
            => .bad_request,
            else => null,
        };
    }

    /// Decodes the body as JSON into `T`, with json.zig, into the request
    /// arena. Null when there is no body. Needs the `json` build option.
    ///
    /// A body has to say it is JSON: `application/json` or
    /// `application/*+json`. Otherwise this fails with `error.NotJson`,
    /// answered with a 415, and a body that does not decode with
    /// `error.InvalidJson`, answered with a 400 whose message names the
    /// json.zig error.
    pub fn json(self: *Request, comptime T: type) !?T {
        if (!build_options.json) @compileError("Request.json needs the json build option");
        const b = try self.body() orelse return null;
        if (!self.isJson()) return self.bodyFail(.unsupported_media_type, error.NotJson, null);
        return json_lib.decodeFromSliceLeaky(T, self.arena, b, .{}) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            // Decoded from a slice, whose reader cannot fail.
            error.ReadFailed => unreachable,
            else => |e| return self.bodyFail(.bad_request, error.InvalidJson, @errorName(e)),
        };
    }

    /// Decodes the body as MessagePack into `T`, with msgpack.zig, into the
    /// request arena. Null when there is no body. Needs the `msgpack` build
    /// option.
    ///
    /// A body has to say it is MessagePack: `application/vnd.msgpack`,
    /// `application/msgpack` or `application/x-msgpack`. Otherwise this
    /// fails with `error.NotMsgpack`, answered with a 415, and a body that
    /// does not decode with `error.InvalidMsgpack`, answered with a 400
    /// whose message names the msgpack.zig error.
    pub fn msgpack(self: *Request, comptime T: type) !?T {
        if (!build_options.msgpack) @compileError("Request.msgpack needs the msgpack build option");
        const b = try self.body() orelse return null;
        if (!self.isMsgpack()) return self.bodyFail(.unsupported_media_type, error.NotMsgpack, null);
        return msgpack_lib.decodeFromSliceLeaky(T, self.arena, b) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => |e| return self.bodyFail(.bad_request, error.InvalidMsgpack, @errorName(e)),
        };
    }

    fn isJson(self: *const Request) bool {
        if (self.content_type == .json) return true;
        const media_type = self.mediaType() orelse return false;
        if (std.ascii.eqlIgnoreCase(media_type, "application/json")) return true;
        return media_type.len > "application/+json".len and
            std.ascii.startsWithIgnoreCase(media_type, "application/") and
            std.ascii.endsWithIgnoreCase(media_type, "+json");
    }

    fn isMsgpack(self: *const Request) bool {
        if (self.content_type == .msgpack) return true;
        const media_type = self.mediaType() orelse return false;
        return std.ascii.eqlIgnoreCase(media_type, "application/msgpack") or
            std.ascii.eqlIgnoreCase(media_type, "application/x-msgpack");
    }

    /// The `Content-Type` without its parameters.
    fn mediaType(self: *const Request) ?[]const u8 {
        const value = self.headers.get("Content-Type") orelse return null;
        const end = std.mem.indexOfScalar(u8, value, ';') orelse value.len;
        return std.mem.trim(u8, value[0..end], " \t");
    }

    /// Records what the client got wrong as the response's `failure`, and
    /// returns the error for the caller to return. Each gets an error of its
    /// own, so a handler that catches it cannot later return one of the same
    /// name from somewhere else and have it answered with this status.
    fn bodyFail(self: *Request, status: http.Status, err: anytype, message: ?[]const u8) @TypeOf(err) {
        if (self.response) |res| res.failure = .{ .status = status, .message = message, .cause = err };
        return err;
    }

    /// Get cookies from the request
    pub fn cookies(self: *const Request) Cookie {
        return .{
            .header = self.headers.get("Cookie") orelse "",
        };
    }

    /// Parse the body as a form (application/x-www-form-urlencoded)
    ///
    /// A request of another content type fails with `error.NotForm`,
    /// answered with a 415, and a form that does not parse with
    /// `error.InvalidForm`, answered with a 400.
    pub fn formData(self: *Request) !*http.Params {
        if (self._fd_read) {
            return &self._fd;
        }

        if (self.content_type != .form) {
            return self.bodyFail(.unsupported_media_type, error.NotForm, null);
        }

        if (try self.body()) |buffer| {
            self.parseForm(buffer) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => |e| return self.bodyFail(.bad_request, error.InvalidForm, @errorName(e)),
            };
        }

        self._fd_read = true;

        return &self._fd;
    }

    fn parseForm(self: *Request, buffer: []const u8) !void {
        var entry_iterator = std.mem.splitScalar(u8, buffer, '&');

        while (entry_iterator.next()) |entry| {
            if (self._fd.count() >= self.config.max_form_count) {
                return error.TooManyFormFields;
            }

            if (std.mem.indexOfScalar(u8, entry, '=')) |separator| {
                const key = try Request.urlUnescape(self.arena, entry[0..separator]);
                const value = try Request.urlUnescape(self.arena, entry[separator + 1 ..]);

                try self._fd.put(self.arena, key, value);
            } else {
                try self._fd.put(self.arena, try Request.urlUnescape(self.arena, entry), "");
            }
        }
    }

    /// Parse the body as a multipart form (multipart/form-data)
    ///
    /// A request of another content type fails with
    /// `error.NotMultipartForm`, answered with a 415, and a form that does
    /// not parse with `error.InvalidForm`, answered with a 400.
    pub fn multiFormData(self: *Request) !*std.StringHashMapUnmanaged(MultipartForm.Entry) {
        if (self._mfd_read) {
            return &self._mfd;
        }

        if (self.content_type != .multipart_form) {
            return self.bodyFail(.unsupported_media_type, error.NotMultipartForm, null);
        }

        if (try self.body()) |buffer| {
            self.parseMultipartForm(buffer) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => |e| return self.bodyFail(.bad_request, error.InvalidForm, @errorName(e)),
            };
        }

        self._mfd_read = true;

        return &self._mfd;
    }

    fn parseMultipartForm(self: *Request, buffer: []const u8) !void {
        // The following chunk of code is from https://github.com/karlseguin/http.zig, see LICENSE for more details.

        var boundary_buf: [72]u8 = undefined;
        const boundary = blk: {
            const directive = (self.headers.get("Content-Type") orelse unreachable)["multipart/form-data".len..];
            for (directive, 0..) |b, i| loop: {
                if (b != ' ' and b != ';') {
                    if (std.ascii.startsWithIgnoreCase(directive[i..], "boundary=")) {
                        const raw_boundary = directive["boundary=".len + i ..];
                        if (raw_boundary.len > 0 and raw_boundary.len <= 70) {
                            boundary_buf[0] = '-';
                            boundary_buf[1] = '-';
                            if (raw_boundary[0] == '"') {
                                if (raw_boundary.len > 2 and raw_boundary[raw_boundary.len - 1] == '"') {
                                    // it's really -2, since we need to strip out the two quotes
                                    // but buf is already at + 2, so they cancel out.
                                    const end = raw_boundary.len;
                                    @memcpy(boundary_buf[2..end], raw_boundary[1 .. raw_boundary.len - 1]);
                                    break :blk boundary_buf[0..end];
                                }
                            } else {
                                const end = 2 + raw_boundary.len;
                                @memcpy(boundary_buf[2..end], raw_boundary);
                                break :blk boundary_buf[0..end];
                            }
                        }
                    }
                    // not valid, break out of the loop so we can return
                    // an error.InvalidMultiPartFormDataHeader
                    break :loop;
                }
            }
            return error.InvalidMultiPartFormDataHeader;
        };

        var entry_it = std.mem.splitSequence(u8, buffer, boundary);

        {
            // We expect the body to begin with a boundary
            const first = entry_it.next() orelse return;
            if (first.len != 0) {
                return error.InvalidMultiPartEncoding;
            }
        }

        while (entry_it.next()) |entry| {
            // body ends with -- after a final boundary
            if (entry.len == 4 and entry[0] == '-' and entry[1] == '-' and entry[2] == '\r' and entry[3] == '\n') {
                break;
            }

            if (self._mfd.count() >= self.config.max_multiform_count) {
                return error.TooManyMultiFormFields;
            }

            if (entry.len < 2 or entry[0] != '\r' or entry[1] != '\n') return error.InvalidMultiPartEncoding;

            // [2..] to skip our boundary's trailing line terminator
            const field = try MultipartForm.parseMultiPartEntry(entry[2..]);
            try self._mfd.put(self.arena, field.name, field.value);
        }

        // End of chunk.
    }

    /// Splits `url` into `path` and `query_string`, and `path` into the
    /// segments the router matches. Each segment is split off at a literal
    /// '/' before it is decoded, and the separators stay where they were, so
    /// a capture of several segments is one slice of `path`. The server
    /// calls this for every request; a request built by hand needs it before
    /// routing.
    pub fn splitTarget(self: *Request) error{ InvalidUrl, OutOfMemory }!void {
        // A plain path is split in the pass that finds its end. These paths
        // are short, and the SIMD searches in `std.mem` cost more to set up
        // than they save.
        var end = self.url.len;
        var slashes: usize = 0;
        var decode = false;
        var len: usize = 0;
        var start: usize = 0;
        for (self.url, 0..) |c, i| {
            switch (c) {
                '/' => {
                    if (i > start and len < self._segment_buf.len) {
                        self._segment_buf[len] = self.url[start..i];
                        len += 1;
                    }
                    start = i + 1;
                    slashes += 1;
                },
                '%' => decode = true,
                '?' => {
                    end = i;
                    break;
                },
                else => {},
            }
        }
        const raw = self.url[0..end];
        self.query_string = if (end < self.url.len) self.url[end + 1 ..] else "";

        if (!decode and slashes < self._segment_buf.len) {
            if (end > start) {
                self._segment_buf[len] = raw[start..];
                len += 1;
            }
            self.path = raw;
            self._segments = self._segment_buf[0..len];
            return;
        }

        const segments = if (slashes < self._segment_buf.len)
            self._segment_buf[0 .. slashes + 1]
        else
            try self.arena.alloc([]const u8, slashes + 1);
        len = 0;
        if (!decode) {
            var it = std.mem.tokenizeScalar(u8, raw, '/');
            while (it.next()) |segment| {
                segments[len] = segment;
                len += 1;
            }
            self.path = raw;
            self._segments = segments[0..len];
            return;
        }

        // Decoding only shrinks, so this is enough.
        const buf = try self.arena.alloc(u8, raw.len);
        var out: usize = 0;
        var it = std.mem.splitScalar(u8, raw, '/');
        while (it.next()) |segment| : (out += 1) {
            const from = out;
            out += try unescapeSegment(buf[out..], segment);
            if (out > from) {
                segments[len] = buf[from..out];
                len += 1;
            }
            if (it.index != null) buf[out] = '/';
        }
        self.path = buf[0 .. out - 1];
        self._segments = segments[0..len];
    }

    /// Decodes one path segment into `out`, which must be at least as long,
    /// and returns the decoded length. RFC 3986 2.1: in a path every '%'
    /// starts an escape of two hex digits, and a '+' is itself.
    pub fn unescapeSegment(out: []u8, segment: []const u8) error{InvalidUrl}!usize {
        var i: usize = 0;
        var n: usize = 0;
        while (i < segment.len) : (n += 1) {
            if (segment[i] == '%') {
                if (!isEscape(segment, i)) return error.InvalidUrl;
                out[n] = decodeHex(segment[i + 1]) << 4 | decodeHex(segment[i + 2]);
                i += 3;
            } else {
                out[n] = segment[i];
                i += 1;
            }
        }
        return n;
    }

    fn isEscape(input: []const u8, i: usize) bool {
        return i + 2 < input.len and std.ascii.isHex(input[i + 1]) and std.ascii.isHex(input[i + 2]);
    }

    /// Unescape a URL-encoded string
    /// Converts %XX hex sequences to bytes and + to space. A '%' that starts
    /// no escape is kept as it is, as the URL Standard has browsers do.
    pub fn urlUnescape(allocator: std.mem.Allocator, input: []const u8) ![]const u8 {
        var has_plus = false;
        var unescaped_len = input.len;

        var in_i: usize = 0;
        while (in_i < input.len) {
            const b = input[in_i];
            if (b == '%' and isEscape(input, in_i)) {
                in_i += 3;
                unescaped_len -= 2;
            } else if (b == '+') {
                has_plus = true;
                in_i += 1;
            } else {
                in_i += 1;
            }
        }

        // no encoding, and no plus. nothing to unescape
        if (unescaped_len == input.len and !has_plus) {
            return input;
        }

        const out = try allocator.alloc(u8, unescaped_len);

        in_i = 0;
        for (0..unescaped_len) |i| {
            const b = input[in_i];
            if (b == '%' and isEscape(input, in_i)) {
                out[i] = decodeHex(input[in_i + 1]) << 4 | decodeHex(input[in_i + 2]);
                in_i += 3;
            } else if (b == '+') {
                out[i] = ' ';
                in_i += 1;
            } else {
                out[i] = b;
                in_i += 1;
            }
        }

        return out;
    }

    fn decodeHex(c: u8) u8 {
        return switch (c) {
            '0'...'9' => c - '0',
            'A'...'F' => c - 'A' + 10,
            'a'...'f' => c - 'a' + 10,
            else => 0,
        };
    }
};

const MultipartForm = struct {
    const Entry = struct { value: []const u8, filename: ?[]const u8 = null };

    // The following chunk of code is from https://github.com/karlseguin/http.zig, see LICENSE for more details.

    const Field = struct {
        name: []const u8,
        value: Entry,
    };

    fn parseMultiPartEntry(entry: []const u8) !Field {
        var pos: usize = 0;
        var attributes: ?ContentDispositionAttributes = null;

        while (true) {
            const end_line_pos = std.mem.indexOfScalarPos(u8, entry, pos, '\n') orelse return error.InvalidMultiPartEncoding;
            const line = entry[pos..end_line_pos];

            pos = end_line_pos + 1;
            if (line.len == 0 or line[line.len - 1] != '\r') return error.InvalidMultiPartEncoding;

            if (line.len == 1) {
                break;
            }

            // we need to look for the name
            if (std.ascii.startsWithIgnoreCase(line, "content-disposition:") == false) {
                continue;
            }

            const value = trimLeadingSpace(line["content-disposition:".len..]);
            if (std.ascii.startsWithIgnoreCase(value, "form-data;") == false) {
                return error.InvalidMultiPartEncoding;
            }

            // constCast is safe here because we know this ultimately comes from one of our buffers
            const value_start = "form-data;".len;
            const value_end = value.len - 1; // remove the trailing \r
            attributes = try getContentDispositionAttributes(@constCast(trimLeadingSpace(value[value_start..value_end])));
        }

        const value = entry[pos..];
        if (value.len < 2 or value[value.len - 2] != '\r' or value[value.len - 1] != '\n') {
            return error.InvalidMultiPartEncoding;
        }

        const attr = attributes orelse return error.InvalidMultiPartEncoding;

        return .{
            .name = attr.name,
            .value = .{
                .value = value[0 .. value.len - 2],
                .filename = attr.filename,
            },
        };
    }

    const ContentDispositionAttributes = struct {
        name: []const u8,
        filename: ?[]const u8 = null,
    };

    fn getContentDispositionAttributes(fields: []u8) !ContentDispositionAttributes {
        var pos: usize = 0;

        var name: ?[]const u8 = null;
        var filename: ?[]const u8 = null;

        while (pos < fields.len) {
            {
                const b = fields[pos];
                if (b == ';' or b == ' ' or b == '\t') {
                    pos += 1;
                    continue;
                }
            }

            const sep = std.mem.indexOfScalarPos(u8, fields, pos, '=') orelse return error.InvalidMultiPartEncoding;
            const field_name = fields[pos..sep];

            // skip the equal
            const value_start = sep + 1;
            if (value_start == fields.len) {
                return error.InvalidMultiPartEncoding;
            }

            var value: []const u8 = undefined;
            if (fields[value_start] != '"') {
                // Search from value_start, not pos: a stray ';' inside the
                // field name (malformed input the parser doesn't reject)
                // would otherwise place value_end before value_start.
                const value_end = std.mem.indexOfScalarPos(u8, fields, value_start, ';') orelse fields.len;
                pos = value_end;
                value = fields[value_start..value_end];
            } else blk: {
                // skip the double quote
                pos = value_start + 1;
                var write_pos = pos;
                while (pos < fields.len) {
                    switch (fields[pos]) {
                        '\\' => {
                            // Trailing backslash with no character to escape.
                            if (pos + 1 >= fields.len) {
                                return error.InvalidMultiPartEncoding;
                            }
                            // supposedly MSIE doesn't always escape \, so if the \ isn't escape
                            // one of the special characters, it must be a single \. This is what Go does.
                            switch (fields[pos + 1]) {
                                // from Go's mime parser func isTSpecial(r rune) bool
                                '(', ')', '<', '>', '@', ',', ';', ':', '"', '/', '[', ']', '?', '=' => |n| {
                                    fields[write_pos] = n;
                                    pos += 1;
                                },
                                else => fields[write_pos] = '\\',
                            }
                        },
                        '"' => {
                            pos += 1;
                            value = fields[value_start + 1 .. write_pos];
                            break :blk;
                        },
                        else => |b| fields[write_pos] = b,
                    }
                    pos += 1;
                    write_pos += 1;
                }
                return error.InvalidMultiPartEncoding;
            }

            if (std.mem.eql(u8, field_name, "name")) {
                name = value;
            } else if (std.mem.eql(u8, field_name, "filename")) {
                filename = value;
            }
        }

        return .{
            .name = name orelse return error.InvalidMultiPartEncoding,
            .filename = filename,
        };
    }

    inline fn trimLeadingSpaceCount(in: []const u8) struct { []const u8, usize } {
        if (in.len > 1 and in[0] == ' ') {
            // very common case
            const n = in[1];
            if (n != ' ' and n != '\t') {
                return .{ in[1..], 1 };
            }
        }

        for (in, 0..) |b, i| {
            if (b != ' ' and b != '\t') return .{ in[i..], i };
        }
        return .{ "", in.len };
    }

    inline fn trimLeadingSpace(in: []const u8) []const u8 {
        const out, _ = trimLeadingSpaceCount(in);
        return out;
    }

    // End of chunk.
};

const ParseHeadersError = std.Io.Reader.Error || ParseError ||
    error{ IncompleteRequest, HeadersTooLarge, OutOfMemory };

/// Parse HTTP headers from a reader and prepare for body reading.
///
/// The head is bounded by `reader.buffer`, less `body_read_reserve`: it is
/// never tossed while it is being parsed, because the header slices point
/// into it, so whatever it does not use is all the body reader will have.
/// A head is accepted exactly when it fits in that much.
///
/// Returns error.EndOfStream if connection closed cleanly with no data.
/// Returns error.IncompleteRequest if connection closed mid-request.
/// Returns error.HeadersTooLarge if the head does not fit.
pub fn parseHeaders(reader: *std.Io.Reader, parser: *RequestParser) ParseHeadersError!void {
    // The arena is reset between requests, and may be another pooled set's
    // by the next one, so the headers are allocated for each.
    parser.request.headers = try http.Headers.init(parser.request.arena, parser.request.config.max_header_count);
    var parsed_len: usize = 0;
    while (!parser.state.headers_complete) {
        const buffered = reader.buffered();
        const unparsed = buffered[parsed_len..];
        if (unparsed.len > 0) {
            parser.feed(unparsed) catch |err| switch (err) {
                error.Paused => {
                    const consumed = parser.getConsumedBytes(unparsed.ptr);
                    parsed_len += consumed;
                    continue;
                },
                else => |e| return e,
            };
            parsed_len += unparsed.len;
            continue;
        }
        // Every buffered byte has been consumed as head and it is still
        // open, so filling again is the only way forward -- and doing so
        // would eat into the reserve. `fillMore` on a buffer with no room
        // asks its rebase to free a byte that nothing can free, and asserts.
        if (reader.buffer.len - reader.end < body_read_reserve) return error.HeadersTooLarge;
        reader.fillMore() catch |err| switch (err) {
            error.EndOfStream => {
                if (parsed_len == 0) return error.EndOfStream;
                return error.IncompleteRequest;
            },
            else => |e| return e,
        };
    }
    // A fill is free to use every byte it was given room for, so a head can
    // still finish inside the reserve even though the check above passed
    // each time it ran. What is left is all the body reader gets, and
    // `BodyReader.stream` can no more fill a zero-length buffer than the
    // loop above could -- so the head is over the limit either way.
    if (reader.buffer.len - parsed_len < body_read_reserve) return error.HeadersTooLarge;

    if (parser.state.absolute_form and !std.mem.startsWith(u8, parser.request.url, "/")) {
        const url = parser.request.url;
        parser.request.url = if (url.len == 0) "/" else try std.mem.concat(parser.request.arena, u8, &.{ "/", url });
    }
    try parser.request.splitTarget();

    reader.toss(parsed_len);
    parser.resumeParsing();

    // Shorten buffer so body reading doesn't overwrite header data.
    // Headers remain valid in buffer[0..headers_len], body uses the rest.
    std.debug.assert(reader.seek == parsed_len);
    const headers_len = reader.seek;
    reader.buffer = reader.buffer[headers_len..];
    reader.end -= headers_len;
    reader.seek = 0;

    // Feed empty buffer to advance state machine for bodyless requests
    parser.feed(&.{}) catch |err| switch (err) {
        error.Paused => {},
        else => |e| return e,
    };
}

/// A reader over `raw` with `body_read_reserve` bytes of slack past it, the
/// way a connection's read buffer has slack past the head it just parsed.
/// `Reader.fixed` alone leaves none, and a head with nothing behind it is
/// rejected -- the body reader would have nowhere to read into.
fn fixedMessageReader(gpa: std.mem.Allocator, raw: []const u8) !std.Io.Reader {
    const backing = try gpa.alloc(u8, raw.len + body_read_reserve);
    @memcpy(backing[0..raw.len], raw);
    var r: std.Io.Reader = .fixed(backing);
    r.end = raw.len;
    return r;
}

test "Request.splitTarget: more segments than fit in the request" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var req: Request = .{ .arena = arena.allocator(), .parser = undefined, .transport = undefined, .url = "/0/1/2/3/4/5/6/7/8/9/10/11/12/13/14/15/16/17//18/19?x" };
    try req.splitTarget();

    try std.testing.expectEqualStrings("x", req.query_string);
    try std.testing.expectEqual(20, req._segments.len);
    for (req._segments, 0..) |segment, i| {
        var buf: [2]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "{d}", .{i}), segment);
    }
}

test "Request.splitTarget: segments are split at a literal '/' and decoded in place" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var req: Request = .{ .arena = arena.allocator(), .parser = undefined, .transport = undefined, .url = "/a%2Fb//c%20d/e+f/?q=1%" };
    try req.splitTarget();

    try std.testing.expectEqualStrings("/a/b//c d/e+f/", req.path);
    try std.testing.expectEqualStrings("q=1%", req.query_string);
    try std.testing.expectEqual(3, req._segments.len);
    try std.testing.expectEqualStrings("a/b", req._segments[0]);
    try std.testing.expectEqualStrings("c d", req._segments[1]);
    try std.testing.expectEqualStrings("e+f", req._segments[2]);

    for ([_][]const u8{ "/%", "/a%2", "/%zz/b", "/%2/b" }) |url| {
        req.url = url;
        try std.testing.expectError(error.InvalidUrl, req.splitTarget());
    }
}

test "Request.setTimeout: forwards relative, absolute, and disabled deadlines" {
    const Probe = struct {
        calls: usize = 0,
        last: std.Io.Timeout = .none,

        fn set(context: *anyopaque, _: std.Io, timeout: std.Io.Timeout) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            self.last = timeout;
        }
    };

    var probe: Probe = .{};
    var req: Request = .{
        .arena = std.testing.allocator,
        .io = std.testing.io,
        .parser = undefined,
        .transport = undefined,
        ._timeout_context = &probe,
        ._set_timeout = Probe.set,
    };

    req.setTimeout(.{ .duration = .{ .raw = .fromSeconds(7), .clock = .awake } });
    try std.testing.expectEqual(std.Io.Duration.fromSeconds(7), probe.last.duration.raw);

    const deadline = std.Io.Clock.Timestamp.now(std.testing.io, .real).addDuration(.{
        .raw = .fromSeconds(11),
        .clock = .real,
    });
    req.setTimeout(.{ .deadline = deadline });
    try std.testing.expectEqual(deadline, probe.last.deadline);

    req.setTimeout(.none);
    try std.testing.expect(probe.last == .none);
    try std.testing.expectEqual(@as(usize, 3), probe.calls);
}

test "Request: no std.Io.Reader sentinel escapes the body-reading API" {
    // `ReadFailed` says only that a read failed, which the caller knew when
    // it called. None of these may report it.
    const ErrorSetOf = struct {
        fn f(comptime func: anytype) type {
            return @typeInfo(@typeInfo(@TypeOf(func)).@"fn".return_type.?).error_union.error_set;
        }
    }.f;
    // `json` and `msgpack` are generic, so an instance of each stands in.
    const json_errors = if (build_options.json) ErrorSetOf(struct {
        fn f(r: *Request) !?u8 {
            return r.json(u8);
        }
    }.f) else error{};
    const msgpack_errors = if (build_options.msgpack) ErrorSetOf(struct {
        fn f(r: *Request) !?u8 {
            return r.msgpack(u8);
        }
    }.f) else error{};
    inline for (.{
        ErrorSetOf(Request.body),
        json_errors,
        msgpack_errors,
        ErrorSetOf(Request.formData),
        ErrorSetOf(Request.multiFormData),
        // The wrapper a streaming caller resolves through, not just the
        // functions that resolve for them.
        RequestBodyReader.Error,
    }) |Set| {
        inline for (comptime std.meta.fieldNames(Set)) |e_name| {
            try std.testing.expect(!std.mem.eql(u8, e_name, "ReadFailed"));
            // Not a sentinel, but not a cause either: the body layer calls a
            // stream that stopped early `IncompleteBody`, and `EndOfStream`
            // here would be read as the peer having hung up.
            try std.testing.expect(!std.mem.eql(u8, e_name, "EndOfStream"));
        }
    }
}

test "Request.body: basic POST" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const raw_request = "POST /test HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\n\r\nhello";
    var reader = try fixedMessageReader(arena.allocator(), raw_request);

    var req: Request = .{
        .arena = arena.allocator(),
        .transport = .{ .reader = &reader, .writer = undefined },
        .parser = undefined,
    };

    var parser: RequestParser = undefined;
    try parser.init(&req);
    defer parser.deinit();
    req.parser = &parser;

    try parseHeaders(&reader, &parser);

    const body = try req.body();
    try std.testing.expectEqualStrings("hello", body.?);
}

test "Request.body: built without zlib, a coded body is refused" {
    if (@import("build_options").compression) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const raw_request = "POST /test HTTP/1.1\r\nHost: localhost\r\nContent-Encoding: gzip\r\nContent-Length: 5\r\n\r\nhello";
    var reader = try fixedMessageReader(arena.allocator(), raw_request);

    var req: Request = .{
        .arena = arena.allocator(),
        .transport = .{ .reader = &reader, .writer = undefined },
        .parser = undefined,
    };

    var parser: RequestParser = undefined;
    try parser.init(&req);
    defer parser.deinit();
    req.parser = &parser;
    try parseHeaders(&reader, &parser);

    try std.testing.expectError(error.UnsupportedContentEncoding, req.body());
}

test "Request.json: decodes the body into a type" {
    if (comptime !build_options.json) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const body = "{\"name\":\"Ann\",\"age\":30}";
    const raw_request = std.fmt.comptimePrint("POST /test HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n", .{body.len}) ++ body;
    var reader = try fixedMessageReader(arena.allocator(), raw_request);

    var req: Request = .{
        .arena = arena.allocator(),
        .transport = .{ .reader = &reader, .writer = undefined },
        .parser = undefined,
    };
    var parser: RequestParser = undefined;
    try parser.init(&req);
    defer parser.deinit();
    req.parser = &parser;
    try parseHeaders(&reader, &parser);

    const User = struct { name: []const u8, age: u32 };
    const user = (try req.json(User)).?;
    try std.testing.expectEqualStrings("Ann", user.name);
    try std.testing.expectEqual(30, user.age);
}

test "Request.msgpack: decodes the body into a type, and a truncated one fails" {
    if (comptime !build_options.msgpack) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const User = struct { name: []const u8, age: u32 };
    // {"name": "Ann", "age": 30}
    const body = "\x82\xa4name\xa3Ann\xa3age\x1e";
    inline for (.{ body, body[0 .. body.len - 1] }, 0..) |b, i| {
        const raw_request = std.fmt.comptimePrint("POST /test HTTP/1.1\r\nHost: x\r\nContent-Type: application/vnd.msgpack\r\nContent-Length: {d}\r\n\r\n", .{b.len}) ++ b;
        var reader = try fixedMessageReader(arena.allocator(), raw_request);
        var req: Request = .{
            .arena = arena.allocator(),
            .transport = .{ .reader = &reader, .writer = undefined },
            .parser = undefined,
        };
        var parser: RequestParser = undefined;
        try parser.init(&req);
        defer parser.deinit();
        req.parser = &parser;
        try parseHeaders(&reader, &parser);

        if (i == 0) {
            const user = (try req.msgpack(User)).?;
            try std.testing.expectEqualStrings("Ann", user.name);
            try std.testing.expectEqual(30, user.age);
        } else {
            try std.testing.expectError(error.InvalidMsgpack, req.msgpack(User));
        }
    }
}

test "Request.body: a gzip request body is decoded" {
    if (!@import("build_options").compression) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // "hello", gzip compressed.
    const gzip_hello = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\x03\xcb\x48\xcd\xc9\xc9\x07\x00\x86\xa6\x10\x36\x05\x00\x00\x00";
    const raw_request = "POST /test HTTP/1.1\r\nHost: localhost\r\nContent-Encoding: gzip\r\nContent-Length: 25\r\n\r\n" ++ gzip_hello;
    var reader = try fixedMessageReader(arena.allocator(), raw_request);

    var req: Request = .{
        .arena = arena.allocator(),
        .transport = .{ .reader = &reader, .writer = undefined },
        .parser = undefined,
    };

    var parser: RequestParser = undefined;
    try parser.init(&req);
    defer parser.deinit();
    req.parser = &parser;

    try parseHeaders(&reader, &parser);

    try std.testing.expectEqual(http.ContentEncoding.gzip, req.content_encoding);
    const body = try req.body();
    try std.testing.expectEqualStrings("hello", body.?);
}

test "Request.body: a chunked gzip body is unwrapped by both layers" {
    if (!@import("build_options").compression) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // "Hello from test!" gzipped, then cut across three chunks -- so the
    // decoder is fed from a stream whose framing it cannot see.
    const chunked_gzip = "6\r\n\x1f\x8b\x08\x00\x00\x00\r\n" ++
        "e\r\n\x00\x00\x02\x03\xf3\x48\xcd\xc9\xc9\x57\x48\x2b\xca\xcf\r\n" ++
        "10\r\n\x55\x28\x49\x2d\x2e\x51\x04\x00\x7c\xe6\xd9\x99\x10\x00\x00\x00\r\n" ++
        "0\r\n\r\n";
    const raw_request = "POST /test HTTP/1.1\r\nHost: localhost\r\nContent-Encoding: gzip\r\n" ++
        "Transfer-Encoding: chunked\r\n\r\n" ++ chunked_gzip;
    var reader = try fixedMessageReader(arena.allocator(), raw_request);

    var req: Request = .{
        .arena = arena.allocator(),
        .transport = .{ .reader = &reader, .writer = undefined },
        .parser = undefined,
    };

    var parser: RequestParser = undefined;
    try parser.init(&req);
    defer parser.deinit();
    req.parser = &parser;

    try parseHeaders(&reader, &parser);

    const body = try req.body();
    try std.testing.expectEqualStrings("Hello from test!", body.?);
    // zlib stops at the gzip footer and never asks for the end of the body,
    // so the message is complete without that read.
    try std.testing.expect(parser.isBodyComplete());
}

/// Serves `source` into the reader's buffer, as much as fits each time, the
/// way a socket read does when the peer is ahead. That is what puts a fill
/// boundary at the end of the buffer.
const SourceReader = struct {
    source: []const u8,
    pos: usize = 0,
    interface: std.Io.Reader,

    fn init(source: []const u8, buffer: []u8) SourceReader {
        return .{
            .source = source,
            .interface = .{
                .vtable = &.{ .stream = stream, .readVec = readVec },
                .buffer = buffer,
                .seek = 0,
                .end = 0,
            },
        };
    }

    fn readVec(r: *std.Io.Reader, data: [][]u8) std.Io.Reader.Error!usize {
        _ = data;
        const self: *SourceReader = @fieldParentPtr("interface", r);
        const rest = self.source[self.pos..];
        if (rest.len == 0) return error.EndOfStream;
        const dest = r.buffer[r.end..];
        const n = @min(dest.len, rest.len);
        @memcpy(dest[0..n], rest[0..n]);
        r.end += n;
        self.pos += n;
        return 0;
    }

    // The body reader only ever fills; nothing here streams.
    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        _ = r;
        _ = w;
        _ = limit;
        return error.EndOfStream;
    }
};

test "Request.body: a chunked trailer split across a buffer wrap is dropped, not asserted on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // The body region is what the head leaves of the buffer. The body is
    // sized so the region ends inside the trailer name: the first fill
    // stops there, the body reader drains it, and the next fill lands at
    // the start of the buffer with the rest of the name.
    const head = "POST /test HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n";
    const region = 2048;
    const data = &@as([2033]u8, @splat('a'));
    const body = "7f1\r\n" ++ data ++ "\r\n0\r\n" ++ "X-Trailer: value\r\n\r\n";
    comptime std.debug.assert(("7f1\r\n" ++ data ++ "\r\n0\r\n" ++ "X-Tra").len == region);

    var buffer: [head.len + region]u8 = undefined;
    var source = SourceReader.init(head ++ body, &buffer);

    var req: Request = .{
        .arena = arena.allocator(),
        .transport = .{ .reader = &source.interface, .writer = undefined },
        .parser = undefined,
    };

    var parser: RequestParser = undefined;
    try parser.init(&req);
    defer parser.deinit();
    req.parser = &parser;

    try parseHeaders(&source.interface, &parser);

    try std.testing.expectEqualStrings(data, (try req.body()).?);
    try std.testing.expectEqual(null, req.headers.get("X-Trailer"));
}

test "Request: decoding takes the headers that described the encoded body" {
    if (!@import("build_options").compression) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const gzip_hello = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\x03\xcb\x48\xcd\xc9\xc9\x07\x00\x86\xa6\x10\x36\x05\x00\x00\x00";
    const raw_request = "POST /test HTTP/1.1\r\nHost: localhost\r\nContent-Encoding: gzip\r\nContent-Length: 25\r\n\r\n" ++ gzip_hello;
    var reader = try fixedMessageReader(arena.allocator(), raw_request);

    var req: Request = .{
        .arena = arena.allocator(),
        .transport = .{ .reader = &reader, .writer = undefined },
        .parser = undefined,
    };

    var parser: RequestParser = undefined;
    try parser.init(&req);
    defer parser.deinit();
    req.parser = &parser;

    try parseHeaders(&reader, &parser);

    // Both are true of the body until the moment it is decoded.
    try std.testing.expectEqualStrings("gzip", req.headers.get("Content-Encoding").?);
    try std.testing.expectEqualStrings("25", req.headers.get("Content-Length").?);

    const body = try req.body();
    try std.testing.expectEqualStrings("hello", body.?);

    // A handler forwarding these would send five plain bytes labelled as
    // twenty-five gzipped ones.
    try std.testing.expectEqual(@as(?[]const u8, null), req.headers.get("Content-Encoding"));
    try std.testing.expectEqual(@as(?[]const u8, null), req.headers.get("Content-Length"));

    // What arrived is still answerable, just not as a header.
    try std.testing.expectEqual(http.ContentEncoding.gzip, req.content_encoding);
    try std.testing.expectEqual(@as(?usize, 25), req.content_length);
}

test "Request: decoding off leaves the headers alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const gzip_hello = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\x03\xcb\x48\xcd\xc9\xc9\x07\x00\x86\xa6\x10\x36\x05\x00\x00\x00";
    const raw_request = "POST /test HTTP/1.1\r\nHost: localhost\r\nContent-Encoding: gzip\r\nContent-Length: 25\r\n\r\n" ++ gzip_hello;
    var reader = try fixedMessageReader(arena.allocator(), raw_request);

    var req: Request = .{
        .arena = arena.allocator(),
        .transport = .{ .reader = &reader, .writer = undefined },
        .parser = undefined,
        .config = .{ .decompress = false },
    };

    var parser: RequestParser = undefined;
    try parser.init(&req);
    defer parser.deinit();
    req.parser = &parser;

    try parseHeaders(&reader, &parser);
    _ = try req.body();

    // Nothing was undone, so both still describe what the handler has.
    try std.testing.expectEqualStrings("gzip", req.headers.get("Content-Encoding").?);
    try std.testing.expectEqualStrings("25", req.headers.get("Content-Length").?);
}

test "Request.body: decoding off yields what the wire carried" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const gzip_hello = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\x03\xcb\x48\xcd\xc9\xc9\x07\x00\x86\xa6\x10\x36\x05\x00\x00\x00";
    const raw_request = "POST /test HTTP/1.1\r\nHost: localhost\r\nContent-Encoding: gzip\r\nContent-Length: 25\r\n\r\n" ++ gzip_hello;
    var reader = try fixedMessageReader(arena.allocator(), raw_request);

    var req: Request = .{
        .arena = arena.allocator(),
        .transport = .{ .reader = &reader, .writer = undefined },
        .parser = undefined,
        .config = .{ .decompress = false },
    };

    var parser: RequestParser = undefined;
    try parser.init(&req);
    defer parser.deinit();
    req.parser = &parser;

    try parseHeaders(&reader, &parser);

    const body = try req.body();
    try std.testing.expectEqualStrings(gzip_hello, body.?);
}

test "Request.body: a compressed body cut short is a bad body, not a departed peer" {
    if (!@import("build_options").compression) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // A valid gzip stream, truncated. The peer is still there and the HTTP
    // message is whole; it is the compressed stream inside that stops early.
    const cut_gzip = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\x03\xcb\x48\xcd\xc9\xc9";
    const raw_request = "POST /test HTTP/1.1\r\nHost: localhost\r\nContent-Encoding: gzip\r\nContent-Length: 15\r\n\r\n" ++ cut_gzip;
    var reader = try fixedMessageReader(arena.allocator(), raw_request);

    var req: Request = .{
        .arena = arena.allocator(),
        .transport = .{ .reader = &reader, .writer = undefined },
        .parser = undefined,
    };

    var parser: RequestParser = undefined;
    try parser.init(&req);
    defer parser.deinit();
    req.parser = &parser;

    try parseHeaders(&reader, &parser);

    // The decoder calls this `EndOfStream`, which is how a peer that hung up
    // is spelled -- `Transport.isPeerGone` would believe it and tear the
    // connection down rather than answering. The framing half already calls
    // the same condition `IncompleteBody`, and so must this one.
    try std.testing.expectError(error.IncompleteBody, req.body());
    try std.testing.expect(!Transport.isPeerGone(error.IncompleteBody));
}

test "Request.body: a coding we cannot undo is refused rather than guessed at" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const raw_request = "POST /test HTTP/1.1\r\nHost: localhost\r\nContent-Encoding: br\r\nContent-Length: 5\r\n\r\nhello";
    var reader = try fixedMessageReader(arena.allocator(), raw_request);

    var req: Request = .{
        .arena = arena.allocator(),
        .transport = .{ .reader = &reader, .writer = undefined },
        .parser = undefined,
    };

    var parser: RequestParser = undefined;
    try parser.init(&req);
    defer parser.deinit();
    req.parser = &parser;

    try parseHeaders(&reader, &parser);

    // Handing the handler brotli bytes it would read as the body is worse
    // than saying we cannot.
    try std.testing.expectError(error.UnsupportedContentEncoding, req.body());
}

test "Request.body: a body read that failed before it started can be asked for again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const raw_request = "POST /test HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Encoding: br\r\nContent-Length: 5\r\n\r\nhello";
    var reader = try fixedMessageReader(arena.allocator(), raw_request);

    var req: Request = .{
        .arena = arena.allocator(),
        .transport = .{ .reader = &reader, .writer = undefined },
        .parser = undefined,
    };

    var parser: RequestParser = undefined;
    try parser.init(&req);
    defer parser.deinit();
    req.parser = &parser;

    try parseHeaders(&reader, &parser);

    // Nothing was read, so nothing was taken. A handler that answers 415 by
    // way of an error handler that logs the body -- or one that just tries
    // again -- gets the same answer rather than tripping the one-reader
    // assert on a request a peer chose the encoding for.
    try std.testing.expectError(error.UnsupportedContentEncoding, req.body());
    try std.testing.expectError(error.UnsupportedContentEncoding, req.body());
    if (comptime build_options.json) {
        try std.testing.expectError(error.UnsupportedContentEncoding, req.json(u8));
    }
}

test "Request: a streaming read resolves through the reader it hands out" {
    if (!@import("build_options").compression) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const raw_request = "POST /test HTTP/1.1\r\nHost: localhost\r\nContent-Encoding: gzip\r\nContent-Length: 32\r\n\r\n" ++
        ("not a gzip stream at all" ++ "12345678");
    var reader = try fixedMessageReader(arena.allocator(), raw_request);

    var req: Request = .{
        .arena = arena.allocator(),
        .transport = .{ .reader = &reader, .writer = undefined },
        .parser = undefined,
    };

    var parser: RequestParser = undefined;
    try parser.init(&req);
    defer parser.deinit();
    req.parser = &parser;

    try parseHeaders(&reader, &parser);

    // A handler streaming the body never calls `body`, so the reader itself
    // has to answer -- including for a failure in the layer it added.
    var read_buf: [64]u8 = undefined;
    var r = try req.reader(&read_buf);
    var sink_buf: [64]u8 = undefined;
    var sink: std.Io.Writer = .fixed(&sink_buf);
    try std.testing.expectError(error.ReadFailed, r.interface.stream(&sink, .limited(64)));
    try std.testing.expectEqual(error.CorruptInput, r.err.?);
}

test "Request.body: a body cut short is IncompleteBody, not a failed read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // The headers promise five bytes and the peer sends two, then stops.
    const raw_request = "POST /test HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\n\r\nhe";
    var reader = try fixedMessageReader(arena.allocator(), raw_request);

    var req: Request = .{
        .arena = arena.allocator(),
        .transport = .{ .reader = &reader, .writer = undefined },
        .parser = undefined,
    };

    var parser: RequestParser = undefined;
    try parser.init(&req);
    defer parser.deinit();
    req.parser = &parser;

    try parseHeaders(&reader, &parser);

    // Nothing is wrong with the connection, so it has no cause to offer,
    // and nothing is wrong with the framing either: the peer stopped early.
    try std.testing.expectError(error.IncompleteBody, req.body());
}

test "Request.body: a chunked body cut short is IncompleteBody" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // A chunk of five bytes, two of them sent.
    const raw_request = "POST /test HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhe";
    var reader = try fixedMessageReader(arena.allocator(), raw_request);

    var req: Request = .{
        .arena = arena.allocator(),
        .transport = .{ .reader = &reader, .writer = undefined },
        .parser = undefined,
    };

    var parser: RequestParser = undefined;
    try parser.init(&req);
    defer parser.deinit();
    req.parser = &parser;

    try parseHeaders(&reader, &parser);

    try std.testing.expectError(error.IncompleteBody, req.body());
}

test "Request.body: framing the parser rejects is reported as itself" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // A chunk size that is not a number.
    const raw_request = "POST /test HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\nhello\r\n";
    var reader = try fixedMessageReader(arena.allocator(), raw_request);

    var req: Request = .{
        .arena = arena.allocator(),
        .transport = .{ .reader = &reader, .writer = undefined },
        .parser = undefined,
    };

    var parser: RequestParser = undefined;
    try parser.init(&req);
    defer parser.deinit();
    req.parser = &parser;

    try parseHeaders(&reader, &parser);

    try std.testing.expectError(error.InvalidChunkSize, req.body());
}

test "Request.body: large body over 128 bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const body_content = &@as([256]u8, @splat('A'));
    const raw_request = "POST /test HTTP/1.1\r\nHost: localhost\r\nContent-Length: 256\r\n\r\n" ++ body_content;
    var reader = try fixedMessageReader(arena.allocator(), raw_request);

    var req: Request = .{
        .arena = arena.allocator(),
        .transport = .{ .reader = &reader, .writer = undefined },
        .parser = undefined,
    };

    var parser: RequestParser = undefined;
    try parser.init(&req);
    defer parser.deinit();
    req.parser = &parser;

    try parseHeaders(&reader, &parser);

    const body = try req.body();
    try std.testing.expectEqual(256, body.?.len);
    try std.testing.expectEqualStrings(body_content, body.?);
}

test "Request.cookies: parse cookies from header" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const raw_request = "GET /test HTTP/1.1\r\nHost: localhost\r\nCookie: session=abc123; user=john\r\n\r\n";
    var reader = try fixedMessageReader(arena.allocator(), raw_request);

    var req: Request = .{
        .arena = arena.allocator(),
        .transport = .{ .reader = &reader, .writer = undefined },
        .parser = undefined,
    };

    var parser: RequestParser = undefined;
    try parser.init(&req);
    defer parser.deinit();
    req.parser = &parser;

    try parseHeaders(&reader, &parser);

    const cookies = req.cookies();
    try std.testing.expectEqualStrings("abc123", cookies.get("session").?);
    try std.testing.expectEqualStrings("john", cookies.get("user").?);
    try std.testing.expectEqual(null, cookies.get("missing"));
}

test "Request.msgpack: takes only MessagePack media types" {
    const cases = [_]struct { []const u8, bool }{
        .{ "application/vnd.msgpack", true },
        .{ "application/msgpack; charset=binary", true },
        .{ "Application/X-MsgPack", true },
        .{ "application/json", false },
        .{ "text/plain", false },
    };
    for (cases) |c| {
        var req: Request = .{ .arena = undefined, .transport = undefined, .parser = undefined };
        req.headers = try .init(std.testing.allocator, 1);
        defer req.headers.deinit(std.testing.allocator);
        try req.headers.put("Content-Type", c[0]);
        req.content_type = http.ContentType.fromContentType(c[0]);
        try std.testing.expectEqual(c[1], req.isMsgpack());
    }
}

test "Request.json: takes only JSON media types" {
    const cases = [_]struct { []const u8, bool }{
        .{ "application/json", true },
        .{ "Application/JSON; charset=utf-8", true },
        .{ "application/problem+json", true },
        .{ "application/vnd.api+json ; charset=utf-8", true },
        .{ "application/json ; charset=utf-8", true },
        .{ "application/+json", false },
        .{ "text/plain", false },
        .{ "application/x-www-form-urlencoded", false },
        .{ "text/json+json", false },
    };
    for (cases) |c| {
        var req: Request = .{ .arena = undefined, .transport = undefined, .parser = undefined };
        req.headers = try .init(std.testing.allocator, 1);
        defer req.headers.deinit(std.testing.allocator);
        try req.headers.put("Content-Type", c[0]);
        req.content_type = http.ContentType.fromContentType(c[0]);
        try std.testing.expectEqual(c[1], req.isJson());
    }
    var req: Request = .{ .arena = undefined, .transport = undefined, .parser = undefined };
    try std.testing.expect(!req.isJson());
}

test "Request.formData: basic key and value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const raw_request = "POST /test HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: 15\r\n\r\nfoo=123&bar=abc";
    var reader = try fixedMessageReader(arena.allocator(), raw_request);

    var req: Request = .{
        .arena = arena.allocator(),
        .transport = .{ .reader = &reader, .writer = undefined },
        .parser = undefined,
    };

    var parser: RequestParser = undefined;
    try parser.init(&req);
    defer parser.deinit();
    req.parser = &parser;

    try parseHeaders(&reader, &parser);

    const form_data = try req.formData();
    try std.testing.expectEqualStrings("123", form_data.get("foo").?);
    try std.testing.expectEqualStrings("abc", form_data.get("bar").?);
}

test "Request.formData: URL-encoded key and value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const raw_request = "POST /test HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: 17\r\n\r\nfoo+bar=123%21abc";
    var reader = try fixedMessageReader(arena.allocator(), raw_request);

    var req: Request = .{
        .arena = arena.allocator(),
        .transport = .{ .reader = &reader, .writer = undefined },
        .parser = undefined,
    };

    var parser: RequestParser = undefined;
    try parser.init(&req);
    defer parser.deinit();
    req.parser = &parser;

    try parseHeaders(&reader, &parser);

    const form_data = try req.formData();
    try std.testing.expectEqualStrings("123!abc", form_data.get("foo bar").?);
}

test "Request.formData: entry with no value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const raw_request = "POST /test HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: 3\r\n\r\nfoo";
    var reader = try fixedMessageReader(arena.allocator(), raw_request);

    var req: Request = .{
        .arena = arena.allocator(),
        .transport = .{ .reader = &reader, .writer = undefined },
        .parser = undefined,
    };

    var parser: RequestParser = undefined;
    try parser.init(&req);
    defer parser.deinit();
    req.parser = &parser;

    try parseHeaders(&reader, &parser);

    const form_data = try req.formData();
    try std.testing.expectEqualStrings("", form_data.get("foo").?);
}

test "Request.multiFormData: basic key and value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const raw_request = "POST /test HTTP/1.1\r\nHost: localhost\r\nContent-Type: multipart/form-data; boundary=--boundary123\r\nContent-Length: 155\r\n\r\n----boundary123\r\nContent-Disposition: form-data; name=\"foo\"\r\n\r\n123\r\n----boundary123\r\nContent-Disposition: form-data; name=\"bar\"\r\n\r\nabc\r\n----boundary123--\r\n";
    var reader = try fixedMessageReader(arena.allocator(), raw_request);

    var req: Request = .{
        .arena = arena.allocator(),
        .transport = .{ .reader = &reader, .writer = undefined },
        .parser = undefined,
    };

    var parser: RequestParser = undefined;
    try parser.init(&req);
    defer parser.deinit();
    req.parser = &parser;

    try parseHeaders(&reader, &parser);

    const form_data = try req.multiFormData();
    try std.testing.expectEqualStrings("123", form_data.get("foo").?.value);
    try std.testing.expectEqualStrings("abc", form_data.get("bar").?.value);
}

test "Request.multiFormData: entry with filename" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const raw_request = "POST /test HTTP/1.1\r\nHost: localhost\r\nContent-Type: multipart/form-data; boundary=--boundary123\r\nContent-Length: 133\r\n\r\n----boundary123\r\nContent-Disposition: form-data; name=\"foo\"; filename=\"foo.txt\"\r\nContent-Type: text/plain\r\n\r\n123\r\n----boundary123--\r\n";
    var reader = try fixedMessageReader(arena.allocator(), raw_request);

    var req: Request = .{
        .arena = arena.allocator(),
        .transport = .{ .reader = &reader, .writer = undefined },
        .parser = undefined,
    };

    var parser: RequestParser = undefined;
    try parser.init(&req);
    defer parser.deinit();
    req.parser = &parser;

    try parseHeaders(&reader, &parser);

    const form_data = try req.multiFormData();
    try std.testing.expectEqualStrings("foo.txt", form_data.get("foo").?.filename.?);
}

test "Request.multiFormData: semicolon in attribute name (regression)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // Content-Disposition attribute name containing ';' — the parser
    // searched for the value-terminating ';' from the field-name start
    // instead of from the value start, so value_end could land before
    // value_start and slice [value_start..value_end] panicked.
    const body = "----b\r\nContent-Disposition: form-data; name;x=v\r\n\r\nval\r\n----b--\r\n";
    var cl_buf: [16]u8 = undefined;
    const cl = try std.fmt.bufPrint(&cl_buf, "{d}", .{body.len});

    var req_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer req_buf.deinit(std.testing.allocator);
    try req_buf.appendSlice(std.testing.allocator, "POST /t HTTP/1.1\r\nHost: localhost\r\nContent-Type: multipart/form-data; boundary=--b\r\nContent-Length: ");
    try req_buf.appendSlice(std.testing.allocator, cl);
    try req_buf.appendSlice(std.testing.allocator, "\r\n\r\n");
    try req_buf.appendSlice(std.testing.allocator, body);

    var reader = try fixedMessageReader(arena.allocator(), req_buf.items);

    var req: Request = .{
        .arena = arena.allocator(),
        .transport = .{ .reader = &reader, .writer = undefined },
        .parser = undefined,
    };

    var parser: RequestParser = undefined;
    try parser.init(&req);
    defer parser.deinit();
    req.parser = &parser;

    try parseHeaders(&reader, &parser);

    // Should error out cleanly, not panic.
    _ = req.multiFormData() catch {};
}

test "Request.multiFormData: trailing backslash in quoted attribute (regression)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // Quoted name value ends with a backslash and no closing quote — the parser
    // currently looks at fields[pos+1] without bounds-checking, panicking on
    // safety-checked builds. Should fail to parse instead.
    const body = "----b\r\nContent-Disposition: form-data; name=\"x\\\r\n\r\nval\r\n----b--\r\n";
    var cl_buf: [16]u8 = undefined;
    const cl = try std.fmt.bufPrint(&cl_buf, "{d}", .{body.len});

    var req_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer req_buf.deinit(std.testing.allocator);
    try req_buf.appendSlice(std.testing.allocator, "POST /t HTTP/1.1\r\nHost: localhost\r\nContent-Type: multipart/form-data; boundary=--b\r\nContent-Length: ");
    try req_buf.appendSlice(std.testing.allocator, cl);
    try req_buf.appendSlice(std.testing.allocator, "\r\n\r\n");
    try req_buf.appendSlice(std.testing.allocator, body);

    var reader = try fixedMessageReader(arena.allocator(), req_buf.items);

    var req: Request = .{
        .arena = arena.allocator(),
        .transport = .{ .reader = &reader, .writer = undefined },
        .parser = undefined,
    };

    var parser: RequestParser = undefined;
    try parser.init(&req);
    defer parser.deinit();
    req.parser = &parser;

    try parseHeaders(&reader, &parser);

    try std.testing.expectError(error.InvalidForm, req.multiFormData());
}

/// A writer with no buffer of its own: everything it is given arrives
/// through `drain`, as the slices the caller had.
const UnbufferedSink = struct {
    out: std.Io.Writer,
    received: [256]u8 = undefined,
    len: usize = 0,
    drains: usize = 0,
    /// Refuse every write.
    fail: bool = false,

    fn init(self: *UnbufferedSink) void {
        self.* = .{ .out = .{ .buffer = &.{}, .vtable = &.{ .drain = drain } } };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *UnbufferedSink = @alignCast(@fieldParentPtr("out", w));
        if (self.fail) return error.WriteFailed;
        // `writeAll` hands over one slice at a time.
        std.debug.assert(data.len == 1 and splat == 1);
        @memcpy(self.received[self.len..][0..data[0].len], data[0]);
        self.len += data[0].len;
        self.drains += 1;
        return data[0].len;
    }
};

fn testStreamingRequest(arena: std.mem.Allocator, raw: []const u8, reader: *std.Io.Reader, req: *Request, parser: *RequestParser) !void {
    reader.* = try fixedMessageReader(arena, raw);
    req.* = .{
        .arena = arena,
        .transport = .{ .reader = reader, .writer = undefined },
        .parser = undefined,
    };
    try parser.init(req);
    req.parser = parser;
    try parseHeaders(reader, parser);
}

test "Request: a body streams into a writer with no buffer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const raw_request = "POST /test HTTP/1.1\r\nHost: localhost\r\nContent-Length: 11\r\n\r\nhello world";
    var reader: std.Io.Reader = undefined;
    var req: Request = undefined;
    var parser: RequestParser = undefined;
    try testStreamingRequest(arena.allocator(), raw_request, &reader, &req, &parser);
    defer parser.deinit();

    var sink: UnbufferedSink = undefined;
    sink.init();
    var r = try req.reader(&.{});
    try std.testing.expectEqual(11, try r.interface.streamRemaining(&sink.out));
    try std.testing.expectEqualStrings("hello world", sink.received[0..sink.len]);
    // Handed over as it lay in the connection's buffer, in one piece.
    try std.testing.expectEqual(1, sink.drains);
}

test "Request: a chunked body streams into a writer with no buffer, one slice per chunk" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const raw_request = "POST /test HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n" ++
        "5\r\nhello\r\n1\r\n \r\n5\r\nworld\r\n0\r\n\r\n";
    var reader: std.Io.Reader = undefined;
    var req: Request = undefined;
    var parser: RequestParser = undefined;
    try testStreamingRequest(arena.allocator(), raw_request, &reader, &req, &parser);
    defer parser.deinit();

    var sink: UnbufferedSink = undefined;
    sink.init();
    var r = try req.reader(&.{});
    try std.testing.expectEqual(11, try r.interface.streamRemaining(&sink.out));
    try std.testing.expectEqualStrings("hello world", sink.received[0..sink.len]);
    try std.testing.expectEqual(3, sink.drains);
}

test "Request: a streaming read gives no more than the limit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const raw_request = "POST /test HTTP/1.1\r\nHost: localhost\r\nContent-Length: 11\r\n\r\nhello world";
    var reader: std.Io.Reader = undefined;
    var req: Request = undefined;
    var parser: RequestParser = undefined;
    try testStreamingRequest(arena.allocator(), raw_request, &reader, &req, &parser);
    defer parser.deinit();

    var sink: UnbufferedSink = undefined;
    sink.init();
    var r = try req.reader(&.{});
    try std.testing.expectEqual(4, try r.interface.stream(&sink.out, .limited(4)));
    try std.testing.expectEqualStrings("hell", sink.received[0..sink.len]);
    // The rest is still there for the next read.
    try std.testing.expectEqual(7, try r.interface.streamRemaining(&sink.out));
    try std.testing.expectEqualStrings("hello world", sink.received[0..sink.len]);
}

test "Request: a write that fails leaves the body for the next read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const raw_request = "POST /test HTTP/1.1\r\nHost: localhost\r\nContent-Length: 11\r\n\r\nhello world";
    var reader: std.Io.Reader = undefined;
    var req: Request = undefined;
    var parser: RequestParser = undefined;
    try testStreamingRequest(arena.allocator(), raw_request, &reader, &req, &parser);
    defer parser.deinit();

    var sink: UnbufferedSink = undefined;
    sink.init();
    sink.fail = true;
    var r = try req.reader(&.{});
    try std.testing.expectError(error.WriteFailed, r.interface.stream(&sink.out, .unlimited));
    // The writer's failure, not the reader's, and not the peer's.
    try std.testing.expectEqual(null, r.err);
    try std.testing.expectEqual(null, req._body_err);

    // Nothing was lost: the bytes the write refused are still there.
    sink.fail = false;
    try std.testing.expectEqual(11, try r.interface.streamRemaining(&sink.out));
    try std.testing.expectEqualStrings("hello world", sink.received[0..sink.len]);
}

test "Request: the message is complete once its last body byte is read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const requests = [_][]const u8{
        "POST /test HTTP/1.1\r\nHost: localhost\r\nContent-Length: 11\r\n\r\nhello world",
        "POST /test HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n" ++
            "5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n",
    };
    for (requests) |raw_request| {
        var reader: std.Io.Reader = undefined;
        var req: Request = undefined;
        var parser: RequestParser = undefined;
        try testStreamingRequest(arena.allocator(), raw_request, &reader, &req, &parser);
        defer parser.deinit();

        // Exactly the body, and no read that would find its end.
        var sink: UnbufferedSink = undefined;
        sink.init();
        var r = try req.reader(&.{});
        try r.interface.streamExact(&sink.out, 11);
        try std.testing.expectEqualStrings("hello world", sink.received[0..sink.len]);
        try std.testing.expect(parser.isBodyComplete());
    }
}

test "Request: bad framing after the last read slice is reported as itself" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // The second chunk's extension is long, and then broken. It is parsed
    // as soon as the first chunk is handed over, and reported on the read
    // after; charging its framing twice on the way would call it too large.
    const extension = try arena.allocator().alloc(u8, 9000);
    @memset(extension, 'a');
    const raw_request = try std.mem.concat(arena.allocator(), u8, &.{
        "POST /test HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n",
        "5\r\nhello\r\n5;",
        extension,
        "\x01\r\n",
    });
    var reader: std.Io.Reader = undefined;
    var req: Request = undefined;
    var parser: RequestParser = undefined;
    try testStreamingRequest(arena.allocator(), raw_request, &reader, &req, &parser);
    defer parser.deinit();

    var sink: UnbufferedSink = undefined;
    sink.init();
    var r = try req.reader(&.{});
    try r.interface.streamExact(&sink.out, 5);
    try std.testing.expectError(error.ReadFailed, r.interface.stream(&sink.out, .unlimited));

    // The same request read in one go, where nothing is fed twice.
    var whole_reader: std.Io.Reader = undefined;
    var whole_req: Request = undefined;
    var whole_parser: RequestParser = undefined;
    try testStreamingRequest(arena.allocator(), raw_request, &whole_reader, &whole_req, &whole_parser);
    defer whole_parser.deinit();
    const expected = if (whole_req.body()) |_| unreachable else |err| err;

    try std.testing.expect(expected != error.ChunkFramingTooLarge);
    try std.testing.expectEqual(expected, r.err.?);
}

test "Request: a body is discarded without a buffer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const requests = [_][]const u8{
        "POST /test HTTP/1.1\r\nHost: localhost\r\nContent-Length: 11\r\n\r\nhello world",
        "POST /test HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n" ++
            "5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n",
    };
    for (requests) |raw_request| {
        var reader: std.Io.Reader = undefined;
        var req: Request = undefined;
        var parser: RequestParser = undefined;
        try testStreamingRequest(arena.allocator(), raw_request, &reader, &req, &parser);
        defer parser.deinit();

        var r = try req.reader(&.{});
        // Part of it, then the rest: what a short discard leaves is still
        // there for the next one.
        try std.testing.expectEqual(3, try r.interface.discardShort(3));
        try std.testing.expectEqual(8, try r.interface.discardRemaining());
        try std.testing.expect(parser.isBodyComplete());
    }
}
