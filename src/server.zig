const std = @import("std");
const tls = @import("tls.zig");
const build_options = @import("build_options");

const Router = @import("router.zig").Router;
const Action = @import("router.zig").Action;
const RequestParser = @import("parser.zig").RequestParser;
const RequestBodyReader = @import("parser.zig").RequestBodyReader;
const Request = @import("request.zig").Request;
const parseHeaders = @import("request.zig").parseHeaders;
const http = @import("http.zig");
const Headers = http.Headers;
const Response = @import("response.zig").Response;
const ServerConfig = @import("config.zig").ServerConfig;
const default_listeners = @import("config.zig").default_listeners;
const RequestBuffersPool = @import("server/request_buffers.zig").RequestBuffersPool;
const RequestBuffers = @import("server/request_buffers.zig").RequestBuffers;
const Executor = @import("middleware.zig").Executor;
const Middleware = @import("middleware.zig").Middleware;
const Transport = @import("transport.zig").Transport;
const have_auto_cancel = @import("deadline.zig").have_auto_cancel;
const Watch = @import("deadline.zig").Watch;
const Timer = @import("deadline.zig").Timer;
const MiddlewareConfig = @import("middleware.zig").MiddlewareConfig;
const cgroup = @import("cgroup.zig");
const somaxconn = @import("somaxconn.zig").somaxconn;

const log = std.log.scoped(.dusty);

/// How long the accept loop waits after failing for want of a file
/// descriptor or memory, doubling up to the cap. Short enough that a brief
/// shortage costs a little latency, capped so a sustained one settles into
/// one attempt a second rather than a spin.
const min_accept_backoff_ms = 5;
const max_accept_backoff_ms = 1000;

/// How often an accept loop holding a connection it has no task for tries
/// again, when no other connection closes sooner.
const spawn_retry_interval: std.Io.Duration = .fromMilliseconds(100);

/// Walks all X-Forwarded-For fields as one comma-separated list. Repeated
/// fields are equivalent to one combined field, in their wire order.
const ForwardedForIterator = struct {
    headers: Headers.Iterator,
    addresses: ?std.mem.SplitIterator(u8, .scalar) = null,

    fn init(headers: *const Headers) ForwardedForIterator {
        return .{ .headers = headers.iterator() };
    }

    fn next(self: *ForwardedForIterator) ?[]const u8 {
        while (true) {
            if (self.addresses) |*addresses| {
                if (addresses.next()) |address| return std.mem.trim(u8, address, " \t");
                self.addresses = null;
            }

            const header = self.headers.next() orelse return null;
            if (std.ascii.eqlIgnoreCase(header.key, "X-Forwarded-For")) {
                self.addresses = std.mem.splitScalar(u8, header.value, ',');
            }
        }
    }
};

/// Returns the address `trusted_proxy_hops` hops away from this server. The
/// socket peer is hop zero, so hop one is the rightmost forwarded address.
/// Rejecting the whole chain on malformed input fails closed to the peer.
fn forwardedRemoteAddress(headers: *const Headers, trusted_proxy_hops: usize) ?std.Io.net.IpAddress {
    if (trusted_proxy_hops == 0) return null;

    var count: usize = 0;
    var counting = ForwardedForIterator.init(headers);
    while (counting.next()) |text| {
        if (text.len == 0) return null;
        count += 1;
    }
    if (count < trusted_proxy_hops) return null;

    const wanted = count - trusted_proxy_hops;
    var index: usize = 0;
    var selected: ?std.Io.net.IpAddress = null;
    var parsing = ForwardedForIterator.init(headers);
    while (parsing.next()) |text| : (index += 1) {
        const address = std.Io.net.IpAddress.parse(text, 0) catch return null;
        if (index == wanted) selected = address;
    }
    return selected;
}

fn remoteAddress(peer: std.Io.net.IpAddress, headers: *const Headers, trusted_proxy_hops: usize) std.Io.net.IpAddress {
    return forwardedRemoteAddress(headers, trusted_proxy_hops) orelse peer;
}

/// Primed into each pooled request arena, so an ordinary request is served
/// without growing it. The arena makes its node about 1.5 times this, which
/// stays within a 16K slab class of `std.heap.SmpAllocator`. A request that
/// needs more grows it, and keeps up to `request.arena_retain_limit` of it.
const request_arena_reserve = 10 * 1024;

/// Requests further apart than this release the connection's request buffers
/// between them.
const release_buffers_after_idle_ns = 500 * std.time.ns_per_ms;

/// What a connection without request buffers reads the start of a request
/// into before it takes a set. An ordinary head fits, so it moves across in
/// one copy.
const idle_read_buffer_len = 1024;

/// Leaves the pooled read buffer, which also holds the pool's header, room
/// for what the idle read buffer took.
const min_request_buffer_size = 2 * idle_read_buffer_len;

/// An injected TLS module may have no in-place writer; its writer then goes
/// through the request write buffer.
const tls_in_place = build_options.use_tls and tls.has_writer_in_place;

/// Owns the reader/writer (and, for TLS, the whole TLS + underlying TCP
/// layer) and their buffers for one accepted connection.
///
/// Initialized in place: `tls_conn` stores pointers into
/// `tcp_reader`/`tcp_writer`, and `tls_reader`/`tls_writer` store a pointer
/// back into `tls_conn`, so a `Connection` must never be moved after
/// `initPlain`/`initTls` runs.
pub const Connection = struct {
    io: std.Io,
    stream: std.Io.net.Stream,
    allocator: std.mem.Allocator,

    /// The TLS record buffers, under TLS; empty otherwise.
    tls_buffers: []u8,
    /// Taken from the server's pool when a request arrives, and given back
    /// when the connection goes idle or closes.
    request_buffers: ?*RequestBuffers = null,
    /// Whether the connection is counted in the server's `busy`. It is from
    /// accept, so a handshake in progress is waited for like a request.
    busy: bool = true,
    /// Where request heads are read, set with `useReadBuffer`. The parsed
    /// headers are slices into it, and what a head does not use is what the
    /// body reader reads into, so the reader's view of it shrinks as a
    /// request is parsed; `rewindReader` restores it for the next one.
    /// While a file is sent as a response body, the file reader borrows
    /// what the reader has free past its buffered bytes.
    read_buffer: []u8,

    tcp_reader: std.Io.net.Stream.Reader = undefined,
    tcp_writer: std.Io.net.Stream.Writer = undefined,

    // TLS layer: tcp_reader/tcp_writer above carry ciphertext; tls_conn wraps
    // them, and tls_reader/tls_writer expose the cleartext Reader/Writer used
    // for HTTP I/O.
    tls_conn: ?tls.Connection = null,
    tls_rng: std.Random.IoSource = undefined,
    tls_reader: tls.Connection.Reader = undefined,
    tls_writer: tls.Connection.Writer = undefined,

    // Active reader/writer, whichever path is in use.
    //
    // Public, and bare interfaces, so they can only report
    // `ReadFailed`/`WriteFailed`. That is allowed here because there is no
    // layer above them to lose the answer: `getReadError`/`getWriteError`
    // beside them resolve what actually failed.
    reader: *std.Io.Reader = undefined,
    writer: *std.Io.Writer = undefined,

    /// Whole before anything can fail, so `deinit` is safe after a failed
    /// init. `tls_buffers_len` is how much the TLS layer gets.
    fn init(
        self: *Connection,
        allocator: std.mem.Allocator,
        io: std.Io,
        stream: std.Io.net.Stream,
        tls_buffers_len: usize,
    ) !void {
        self.* = .{
            .io = io,
            .stream = stream,
            .allocator = allocator,
            .tls_buffers = &.{},
            .read_buffer = &.{},
        };
        self.tls_buffers = try allocator.alloc(u8, tls_buffers_len);
    }

    pub fn initPlain(
        self: *Connection,
        allocator: std.mem.Allocator,
        io: std.Io,
        stream: std.Io.net.Stream,
    ) !void {
        try self.init(allocator, io, stream, 0);
        self.tcp_reader = stream.reader(io, &.{});
        self.tcp_writer = stream.writer(io, &.{});
        self.reader = &self.tcp_reader.interface;
        self.writer = &self.tcp_writer.interface;
    }

    pub fn initTls(
        self: *Connection,
        allocator: std.mem.Allocator,
        io: std.Io,
        stream: std.Io.net.Stream,
        listener_tls: *ListenerTls,
    ) !void {
        try self.init(allocator, io, stream, tls.input_buffer_len + tls.output_buffer_len);

        // The tls.Connection points into these for the whole connection.
        const tcp_read_buffer = self.tls_buffers[0..tls.input_buffer_len];
        const tcp_write_buffer = self.tls_buffers[tls.input_buffer_len..][0..tls.output_buffer_len];

        self.tcp_reader = stream.reader(io, tcp_read_buffer);
        self.tcp_writer = stream.writer(io, tcp_write_buffer);
        self.tls_rng = .{ .io = io };
        self.tls_conn = try tls.server(
            &self.tcp_reader.interface,
            &self.tcp_writer.interface,
            listener_tls.serverOptions(allocator, io, self.tls_rng.interface()),
        );
        self.tls_reader = self.tls_conn.?.reader(&.{});
        self.tls_writer = if (tls_in_place) self.tls_conn.?.writerInPlace() else self.tls_conn.?.writer(&.{});
        self.reader = &self.tls_reader.interface;
        self.writer = &self.tls_writer.interface;
    }

    /// Reads into `buffer` from now on, with what the reader holds moved
    /// into it.
    pub fn useReadBuffer(self: *Connection, buffer: []u8) void {
        const r = self.reader;
        const buffered = r.buffered();
        std.debug.assert(buffered.len <= buffer.len);
        @memcpy(buffer[0..buffered.len], buffered);
        r.buffer = buffer;
        r.seek = 0;
        r.end = buffered.len;
        self.read_buffer = buffer;
    }

    /// Writes through `buffer` from now on, until `releaseWriteBuffer`.
    /// Without one, each write goes out as it is made, which is all that
    /// is written between requests: responses that are one constant string.
    /// A TLS writer that writes in place has a buffer of its own, inside the
    /// record being written, and keeps it.
    pub fn useWriteBuffer(self: *Connection, buffer: []u8) void {
        if (tls_in_place and self.tls_conn != null) return;
        std.debug.assert(self.writer.end == 0);
        self.writer.buffer = buffer;
    }

    /// Takes the write buffer back, throwing away what it holds. Every
    /// response is flushed as it ends, so only a failed write leaves
    /// anything, on a connection that is closing.
    pub fn releaseWriteBuffer(self: *Connection) void {
        if (tls_in_place and self.tls_conn != null) return;
        self.writer.buffer = &.{};
        self.writer.end = 0;
    }

    /// Reads into `buffer` from now on, throwing away what the reader holds.
    pub fn replaceReadBuffer(self: *Connection, buffer: []u8) void {
        const r = self.reader;
        r.buffer = buffer;
        r.seek = 0;
        r.end = 0;
        self.read_buffer = buffer;
    }

    /// Gives the reader the whole read buffer back for the next request.
    /// What the last request left unread is the start of the next one,
    /// pipelined behind it, and it moves to the front.
    pub fn rewindReader(self: *Connection) void {
        const r = self.reader;
        // `parseHeaders` left the reader a window past the head, with its
        // positions relative to that window.
        const head_len = self.read_buffer.len - r.buffer.len;
        r.buffer = self.read_buffer;
        r.seek += head_len;
        r.end += head_len;
        // Neither the stream reader nor the TLS reader overrides the
        // default rebase, which is a move within the buffer and cannot
        // fail.
        r.rebase(r.buffer.len) catch unreachable;
    }

    /// For tests: wraps a bare writer with no real TLS/TCP layer behind it.
    /// `tcp_writer.err` is left settable so a test can simulate the real
    /// error a write failure should surface.
    pub fn initWriterForTesting(self: *Connection, w: *std.Io.Writer) void {
        self.* = .{
            .io = std.testing.io,
            .stream = undefined,
            .allocator = undefined,
            .tls_buffers = &.{},
            .read_buffer = &.{},
            .reader = undefined,
            .writer = w,
        };
        self.tcp_reader.err = null;
        self.tcp_writer.err = null;
        self.tcp_writer.write_file_err = null;
    }

    pub fn deinit(self: *Connection) void {
        if (build_options.use_tls) {
            if (self.tls_conn) |*c| tls.deinitConnection(c);
            self.tls_conn = null;
        }
        self.allocator.free(self.tls_buffers);
    }

    /// The protocol the client and server agreed on through ALPN, or null
    /// for a plain connection or a TLS one that negotiated none. Points into
    /// `ServerConfig.Tls.alpn_protocols`.
    pub fn negotiatedProtocol(self: *const Connection) ?[]const u8 {
        if (!build_options.use_tls) return null;
        return if (self.tls_conn) |c| c.alpn_protocol else null;
    }

    /// A borrowed view of the layers above, for the parts of the library
    /// that are shared with the client and so can hold neither `Connection`.
    pub fn transport(self: *Connection) Transport {
        const has_tls = build_options.use_tls and self.tls_conn != null;
        return .{
            .reader = self.reader,
            .writer = self.writer,
            .tcp_reader = &self.tcp_reader,
            .tcp_writer = &self.tcp_writer,
            .tls_reader = if (has_tls) &self.tls_reader else null,
            .tls_writer = if (has_tls) &self.tls_writer else null,
        };
    }

    pub const ReadError = Transport.ReadError;
    pub const WriteError = Transport.WriteError;

    /// The real error behind a generic `error.ReadFailed`, if any was recorded.
    pub fn getReadError(self: *Connection) ?ReadError {
        return self.transport().getReadError();
    }

    /// The real error behind a generic `error.WriteFailed`, if any was
    /// recorded.
    pub fn getWriteError(self: *Connection) ?WriteError {
        return self.transport().getWriteError();
    }

    pub const isPeerGone = Transport.isPeerGone;

    /// Whether a read or write on this connection failed because the peer
    /// is gone. Asked instead of judging an error by its name: a handler's
    /// own `EndOfStream`, from a file or from a std helper at the end of
    /// the body, is spelled like a disconnect and is not one.
    pub fn peerGone(self: *Connection) bool {
        if (self.getWriteError()) |e| if (isPeerGone(e)) return true;
        if (self.getReadError()) |e| if (isPeerGone(e)) return true;
        return false;
    }
};

const DateCache = struct {
    second: i64 = std.math.minInt(i64),
    line: [http.date_line_len]u8 = undefined,
};

threadlocal var date_cache: DateCache = .{};

/// Writes the `Date` header line for the second of `at`, reformatted only
/// when the second changes.
pub fn writeDateLine(w: *std.Io.Writer, at: std.Io.Timestamp) std.Io.Writer.Error!void {
    const dest = try w.writableArray(http.date_line_len);
    // i64 covers 1678 to 2262 and avoids a 128-bit division.
    const ns: i64 = @truncate(at.nanoseconds);
    const second = @divTrunc(ns, std.time.ns_per_s);
    if (second != date_cache.second) {
        http.formatDateLine(&date_cache.line, second);
        date_cache.second = second;
    }
    dest.* = date_cache.line;
}

/// Replies to a request whose head was not accepted, which cannot go
/// through `Response`. The reply carries `Connection: close`, because the
/// rest of that head may still be queued on the socket and there is no
/// framing to skip it by.
fn sendBareStatus(conn: *Connection, status: []const u8) std.Io.Writer.Error!void {
    var buf: [1024]u8 = undefined;
    var reply: std.Io.Writer = .fixed(&buf);
    reply.print("HTTP/1.1 {s}\r\n", .{status}) catch unreachable;
    writeDateLine(&reply, std.Io.Timestamp.now(conn.io, .real)) catch unreachable;
    reply.writeAll("Connection: close\r\n" ++
        "Content-Length: 0\r\n" ++
        "\r\n") catch unreachable;
    const w = conn.writer;
    try w.writeAll(reply.buffered());
    return w.flush();
}

/// How much unread input is thrown away before hanging up on the peer,
/// and how long that is given: a peer that has read the answer hangs up
/// within a round trip, and the request deadline may be off.
const linger_limit: usize = 64 * 1024;
const linger_timeout: std.Io.Duration = .fromSeconds(1);

pub const Address = @import("config.zig").Address;
pub const Listener = @import("config.zig").Listener;

/// A listener's TLS material, loaded once and shared by every connection
/// accepted on it.
const ListenerTls = struct {
    config: *const ServerConfig.Tls,
    auth: tls.CertKeyPair,
    client_ca: ?tls.Trust = null,

    fn load(config: *const ServerConfig.Tls, allocator: std.mem.Allocator, io: std.Io) !ListenerTls {
        if (!build_options.use_tls) {
            log.err("tls is set but the library was built without TLS", .{});
            return error.TlsNotConfigured;
        }
        if (config.client_auth) |client_auth| {
            if (client_auth.ca == .none) {
                log.err("tls.client_auth.ca is .none, so no client certificate could ever verify", .{});
                return error.NoCertificateAuthority;
            }
        }

        var t: ListenerTls = .{
            .config = config,
            .auth = config.certificate.load(allocator, io) catch |err| {
                log.err("Failed to load TLS certificate/key: {}", .{err});
                return err;
            },
        };
        errdefer t.auth.deinit(allocator);

        if (config.client_auth) |client_auth| {
            t.client_ca = client_auth.ca.load(allocator, io) catch |err| {
                log.err("Failed to load client certificate authorities: {}", .{err});
                return err;
            };
        }
        return t;
    }

    fn deinit(t: *ListenerTls, allocator: std.mem.Allocator) void {
        t.auth.deinit(allocator);
        if (t.client_ca) |*ca| ca.deinit(allocator);
    }

    fn serverOptions(t: *ListenerTls, allocator: std.mem.Allocator, io: std.Io, rng: std.Random) tls.ServerOptions {
        return .{
            .allocator = allocator,
            .io = io,
            .auth = &t.auth,
            .client_auth = if (t.client_ca) |*ca| .{ .trust = ca, .mode = t.config.client_auth.?.mode } else null,
            .alpn_protocols = t.config.alpn_protocols,
            .min_version = t.config.min_version,
            .rng = rng,
        };
    }
};

/// A listener while `run` serves it: the socket, and the TLS
/// material every connection accepted on it shares.
pub const ActiveListener = struct {
    /// The entry in `ServerConfig.listeners` this was opened from.
    config: *const Listener,
    /// The bound address. A listener given port zero has its real port
    /// here.
    address: Address,
    server: std.Io.net.Server,
    tls: ?ListenerTls = null,

    fn close(l: *ActiveListener, io: std.Io, allocator: std.mem.Allocator) void {
        l.server.deinit(io);
        if (l.tls) |*t| t.deinit(allocator);
    }
};

fn setRequestTimeout(context: *anyopaque, io: std.Io, timeout: std.Io.Timeout) void {
    const timer: *Timer = @ptrCast(@alignCast(context));
    timer.set(io, timeout);
}

pub fn Server(comptime App: type) type {
    const MiddlewareItem = struct {
        middleware: Middleware(App),
        node: std.SinglyLinkedList.Node = .{},
    };

    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        io: std.Io,
        router: Router(App),
        app: if (App == void) void else *App,
        config: ServerConfig,
        /// Open connections, and the accept loops asleep until one closes.
        /// One word, so a loop that registers and then sleeps on the value
        /// it left cannot miss a close: the close either changed the word
        /// first, and the sleep returns at once, or sees the waiter.
        active_connections: std.atomic.Value(ActiveConnections),
        /// What the drain waits on: connections with a request in flight,
        /// from accept or the first byte of a request until they go back to
        /// waiting for one, and whether the drain is on. One word, so a
        /// request arriving as the drain starts is either counted before
        /// the drain looks or refused after seeing the flag: the two
        /// updates are ordered by the word, whichever comes second sees the
        /// first. A connection waiting between requests is not counted; it
        /// has nothing to lose to the cancel that follows the drain.
        busy: std.atomic.Value(Busy),
        /// The listeners being served, in `config.listeners` order. Filled
        /// in before `listening` is set, and empty again once `run` has
        /// returned.
        listeners: []const ActiveListener = &.{},
        /// Set by `run` once every listener is accepting connections. Not set
        /// if `run` fails before that.
        listening: std.Io.Event,
        _middleware_registry: std.SinglyLinkedList,
        request_buffers: RequestBuffersPool,

        /// One accept loop. Several can share a listener's socket, so each
        /// keeps its own error rather than racing the others to store one on
        /// the listener.
        const Acceptor = struct {
            listener: *ActiveListener,
            /// Why this loop gave up, once it has.
            err: ?AcceptError = null,
        };

        const AcceptError = @typeInfo(@typeInfo(@TypeOf(acceptConnections)).@"fn".return_type.?).error_union.error_set;

        const ActiveConnections = packed struct(u32) {
            count: u24 = 0,
            waiters: u8 = 0,
        };

        const Busy = packed struct(u32) {
            count: u31 = 0,
            draining: bool = false,
        };

        pub fn init(allocator: std.mem.Allocator, io: std.Io, config: ServerConfig, app: if (App == void) void else *App) Self {
            return .{
                .allocator = allocator,
                .io = io,
                .router = Router(App).init(allocator),
                .app = app,
                .config = config,
                .active_connections = .init(.{}),
                .busy = .init(.{}),
                .listening = .unset,
                ._middleware_registry = .{},
                .request_buffers = .init(allocator, io, config.request.buffer_size, config.response.write_buffer_size, request_arena_reserve, config.request.arena_retain_limit),
            };
        }

        pub fn deinit(self: *Self) void {
            // Call deinit on all registered middlewares
            var it = self._middleware_registry.first;
            while (it) |node| {
                it = node.next;
                const item: *MiddlewareItem = @fieldParentPtr("node", node);
                item.middleware.deinit();
            }
            self.router.deinit();
            self.request_buffers.deinit();
        }

        /// Creates a middleware instance managed by the server.
        /// The middleware is allocated on the router's arena and will be freed when the server is deinit'd.
        /// Supports middlewares with init(Config) or init(Config, MiddlewareConfig) signatures.
        pub fn middleware(self: *Self, comptime M: type, config: M.Config) !Middleware(App) {
            const arena = self.router.arena.allocator();
            const m = try arena.create(M);
            const init_info = @typeInfo(@TypeOf(M.init)).@"fn";
            // Zig 0.17 replaced `params` with `param_types`.
            const init_param_count = if (@hasField(@TypeOf(init_info), "params")) init_info.params.len else init_info.param_types.len;
            m.* = switch (init_param_count) {
                1 => try M.init(config),
                2 => try M.init(config, MiddlewareConfig{
                    .arena = arena,
                    .allocator = self.allocator,
                }),
                else => @compileError(@typeName(M) ++ ".init must accept 1 or 2 parameters"),
            };

            const mw = Middleware(App).init(m);

            // Register for cleanup on deinit
            const item = try arena.create(MiddlewareItem);
            item.* = .{ .middleware = mw };
            self._middleware_registry.prepend(&item.node);

            return mw;
        }

        /// Accepts on every listener in `config.listeners` until canceled, then
        /// drains the connections in flight. Returns `error.Canceled` whenever
        /// it was canceled, even if it was failing for another reason by then.
        pub fn run(self: *Self) !void {
            self.serve() catch |err| {
                // A cancel that arrived while `serve` failed for another
                // reason is still pending, and is what the caller asked about.
                if (err != error.Canceled) try self.io.checkCancel();
                return err;
            };
        }

        fn serve(self: *Self) !void {
            const cfg_listeners = self.configuredListeners();
            if (self.config.max_connections) |max| {
                if (max == 0) {
                    log.err("config.max_connections is 0, so no connection could ever be served", .{});
                    return error.NoConnectionsAllowed;
                }
                if (max > std.math.maxInt(@FieldType(ActiveConnections, "count"))) {
                    log.err("config.max_connections is above the maximum of {d}; use null for no limit", .{std.math.maxInt(@FieldType(ActiveConnections, "count"))});
                    return error.TooManyConnectionsAllowed;
                }
            }
            if (self.config.request.buffer_size < min_request_buffer_size) {
                log.err("config.request.buffer_size is below the minimum of {d}", .{min_request_buffer_size});
                return error.RequestBufferTooSmall;
            }
            if (self.config.response.write_buffer_size == 0) {
                log.err("config.response.write_buffer_size is 0, which leaves no room to send a file through", .{});
                return error.NoWriteBuffer;
            }

            const cpu_count: usize = for (cfg_listeners) |cfg| {
                if (cfg.acceptors == null) break try cgroup.cpuCount(self.io);
            } else 1;

            var acceptor_count: usize = 0;
            for (cfg_listeners) |cfg| acceptor_count += cfg.acceptorCount(cpu_count);
            // Every accept loop can be a waiter in `active_connections`.
            if (acceptor_count > std.math.maxInt(@FieldType(ActiveConnections, "waiters"))) {
                log.err("The listeners have {d} acceptors in total, above the maximum of {d}", .{ acceptor_count, std.math.maxInt(@FieldType(ActiveConnections, "waiters")) });
                return error.TooManyAcceptors;
            }

            const default_backlog: u31 = for (cfg_listeners) |cfg| {
                if (cfg.kernel_backlog == null) break try somaxconn(self.io);
            } else 0;

            const listeners = try self.allocator.alloc(ActiveListener, cfg_listeners.len);
            defer self.allocator.free(listeners);

            const acceptors = try self.allocator.alloc(Acceptor, acceptor_count);
            defer self.allocator.free(acceptors);

            var opened: usize = 0;
            defer for (listeners[0..opened]) |*l| l.close(self.io, self.allocator);

            for (cfg_listeners, listeners) |*cfg, *l| {
                l.* = try self.open(cfg, cfg.kernel_backlog orelse default_backlog);
                opened += 1;
            }

            var next_acceptor: usize = 0;
            for (listeners) |*l| {
                const n = l.config.acceptorCount(cpu_count);
                for (acceptors[next_acceptor..][0..n]) |*a| a.* = .{ .listener = l };
                next_acceptor += n;
            }

            self.listeners = listeners;
            defer self.listeners = &.{};

            // Set by the first accept loop that exits
            var stopped: std.Io.Event = .unset;

            var connection_tasks: std.Io.Group = .init;
            var accept_tasks: std.Io.Group = .init;
            defer {
                // First stop all the acceptors, so we have no new connections
                accept_tasks.cancel(self.io);
                // Now wait for the existing ones to drain
                self.drainConnections();
                connection_tasks.cancel(self.io);
            }

            for (acceptors) |*a| {
                accept_tasks.concurrent(self.io, acceptLoop, .{ self, a, &connection_tasks, &stopped }) catch |err| {
                    log.err("Failed to spawn the accept loop for {f}: {}", .{ a.listener.address, err });
                    return err;
                };
            }

            self.listening.set(self.io);
            for (listeners) |*l| log.info("Listening on {f}", .{l.address});

            try stopped.wait(self.io);

            // Joined before the errors are read, since a loop still running
            // could be storing its own.
            accept_tasks.cancel(self.io);
            for (acceptors) |*a| {
                if (a.err) |err| return err;
            }

            // Cannot happen: `stopped` is only set by an accept loop that
            // stored its error first, and every loop was joined above.
            unreachable;
        }

        fn configuredListeners(self: *const Self) []const Listener {
            return if (self.config.listeners.len == 0) &default_listeners else self.config.listeners;
        }

        /// Loads the listener's TLS material and binds its socket.
        fn open(self: *Self, cfg: *const Listener, kernel_backlog: u31) !ActiveListener {
            var l: ActiveListener = .{ .config = cfg, .address = cfg.address, .server = undefined };
            if (cfg.tls) |*tls_cfg| l.tls = try ListenerTls.load(tls_cfg, self.allocator, self.io);
            errdefer if (l.tls) |*t| t.deinit(self.allocator);

            l.server = switch (cfg.address) {
                .ip => |ip| try ip.listen(self.io, .{
                    .kernel_backlog = kernel_backlog,
                    .reuse_address = cfg.reuse_address,
                }),
                .unix => |unix| try unix.listen(self.io, .{ .kernel_backlog = kernel_backlog }),
            };
            if (cfg.address == .ip) l.address = .{ .ip = l.server.socket.address };
            return l;
        }

        /// A cancel is the normal end and is reported to nobody: the group
        /// swallows it, and `run` learns of it from its own wait. Anything
        /// else is the listener failing, and stops the whole run.
        fn acceptLoop(
            self: *Self,
            a: *Acceptor,
            connections: *std.Io.Group,
            stopped: *std.Io.Event,
        ) std.Io.Cancelable!void {
            self.acceptConnections(a.listener, connections) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => {
                    log.err("Listener {f} failed: {}", .{ a.listener.address, err });
                    a.err = err;
                    stopped.set(self.io);
                },
            };
        }

        fn acceptConnections(self: *Self, l: *ActiveListener, connections: *std.Io.Group) !void {
            // Grows while accepting keeps failing for want of resources, and
            // is reset by the first connection that gets through.
            var backoff_ms: u64 = 0;

            while (true) {
                try self.waitForConnectionSlot();

                const stream = l.server.accept(self.io) catch |err| switch (err) {
                    // One connection went away between its SYN and our
                    // accept, which says nothing about the listener. Routine
                    // on a public address, where clients reset and scanners
                    // probe, so it is not worth a log line or a pause.
                    error.ConnectionAborted,
                    // Linux reports an error already pending on the new
                    // connection from accept itself (see accept(2)), so it
                    // belongs to one client, not to the listener.
                    error.ProtocolFailure,
                    => continue,
                    // The machine is out of something, for now. Sleeping and
                    // trying again turns that into latency; returning would
                    // turn a condition that clears on its own into an outage
                    // that needs a restart. `NetworkDown` is also a pending
                    // connection error on Linux, and the rest of those
                    // (EHOSTUNREACH, ENETUNREACH, ...) can end up as
                    // `Unexpected`, depending on the `Io` implementation.
                    // `BlockedByFirewall` can also be a security policy
                    // denying every accept, which would spin without a pause.
                    error.ProcessFdQuotaExceeded,
                    error.SystemFdQuotaExceeded,
                    error.SystemResources,
                    error.WouldBlock,
                    error.NetworkDown,
                    error.BlockedByFirewall,
                    error.Unexpected,
                    => {
                        backoff_ms = if (backoff_ms == 0) min_accept_backoff_ms else @min(backoff_ms * 2, max_accept_backoff_ms);
                        log.warn("Accept failed: {}; retrying in {d}ms", .{ err, backoff_ms });
                        // A cancel is taken here, not deferred to the accept
                        // above with `recancel`. That accept keeps failing
                        // for its own reason -- the fd table is full, which
                        // is why we are in the backoff -- and an operation
                        // that completes with a result of its own has the
                        // cancellation re-armed rather than reported, so
                        // deferring would livelock.
                        try self.io.sleep(.fromMilliseconds(@intCast(backoff_ms)), .awake);
                        continue;
                    },
                    // The socket itself is gone, and no retry brings it back.
                    error.SocketNotListening,
                    error.Canceled,
                    => return err,
                };
                backoff_ms = 0;

                self.reserveConnectionSlot() catch |err| {
                    stream.close(self.io);
                    return err;
                };
                _ = self.busy.fetchAdd(.{ .count = 1 }, .acq_rel);
                self.spawnConnection(l, stream, connections) catch |err| {
                    self.finishRequest();
                    self.releaseConnectionSlot();
                    stream.close(self.io);
                    return err;
                };
            }
        }

        /// Starts the task that serves `stream`. When there is none to be
        /// had, the connection is kept and the attempt repeated: a task
        /// frees up when another connection closes, so the loop sleeps
        /// until one does. Not every shortage ends that way, so it also
        /// tries again every `spawn_retry_interval`.
        fn spawnConnection(self: *Self, l: *ActiveListener, stream: std.Io.net.Stream, connections: *std.Io.Group) std.Io.Cancelable!void {
            var waiting = false;
            while (true) {
                connections.concurrent(self.io, handleConnectionWrapper, .{ self, l, stream }) catch |err| {
                    if (!waiting) log.warn("No task to serve a connection: {}; waiting for one", .{err});
                    waiting = true;
                    try self.waitForConnectionClose(.{ .duration = .{ .raw = spawn_retry_interval, .clock = .awake } });
                    continue;
                };
                return;
            }
        }

        /// Waits for the connections already in flight, once the accept
        /// loops have been stopped.
        ///
        /// Runs under cancel protection: this is the shutdown, and a further
        /// cancel arriving mid-drain would abandon connections rather than
        /// finish with them. What bounds it is its own policy below, not
        /// whoever asked it to stop.
        ///
        /// Infallible, so that `run` reports what stopped it rather than a
        /// detail of how the drain went. Connections that
        /// outlast the wait are logged and left to the caller's deferred
        /// `group.cancel`, which tears them down either way.
        fn drainConnections(self: *Self) void {
            const protection = self.io.swapCancelProtection(.blocked);
            defer _ = self.io.swapCancelProtection(protection);

            log.info("Graceful shutdown requested", .{});
            _ = self.busy.fetchOr(.{ .draining = true }, .acq_rel);

            // Turned into a deadline once, so the budget covers the drain as
            // a whole. A per-wait duration would restart it every time a
            // connection closed, and a steady trickle would then hold the
            // shutdown open indefinitely.
            const timeout: std.Io.Timeout = if (self.config.timeout.shutdown) |duration|
                std.Io.Timeout.toDeadline(.{ .duration = .{ .raw = duration, .clock = .awake } }, self.io)
            else
                .none;

            while (true) {
                const state = self.busy.load(.acquire);
                const remaining = state.count;
                if (remaining == 0) return;

                if (timeout.toTimestamp(self.io)) |deadline| {
                    if (std.Io.Clock.Timestamp.now(self.io, .awake).compare(.gte, deadline)) {
                        log.warn("Shutdown timed out with {d} request(s) still in flight", .{remaining});
                        return;
                    }
                }

                log.info("Waiting for {} in-flight request(s) to finish", .{remaining});
                // Wakes when a request finishes, or when the deadline
                // arrives; the loop above decides which happened. Spurious
                // wakeups just re-read the count.
                self.io.futexWaitTimeout(Busy, &self.busy.raw, state, timeout) catch |err| switch (err) {
                    // Cannot happen: protection is blocked for this whole
                    // function, so no Io call here is a cancelation point.
                    error.Canceled => unreachable,
                };
            }
        }

        /// Blocks while every connection slot is taken. Not accepting is the
        /// backpressure: what arrives meanwhile waits in the kernel's accept
        /// queue, `Listener.kernel_backlog` deep.
        fn waitForConnectionSlot(self: *Self) std.Io.Cancelable!void {
            const max = self.config.max_connections orelse return;
            if (self.active_connections.load(.acquire).count < max) return;

            log.debug("At the {d} connection cap; waiting for a slot", .{max});
            var state = self.addWaiter();
            defer self.removeWaiter();
            while (state.count >= max) {
                try self.io.futexWait(ActiveConnections, &self.active_connections.raw, state);
                state = self.active_connections.load(.acquire);
            }
        }

        /// Takes the slot for a connection just accepted. The check above is
        /// what keeps a loop from accepting at the cap, but it is not one
        /// step with this, and every accept loop, on every listener, races
        /// for the same slots. A loop that lost the race waits here, holding its
        /// connection the way the backlog would have, so the cap is exact.
        fn reserveConnectionSlot(self: *Self) std.Io.Cancelable!void {
            const max = self.config.max_connections orelse {
                _ = self.active_connections.fetchAdd(.{ .count = 1 }, .acq_rel);
                return;
            };
            var state = self.active_connections.load(.acquire);
            while (true) {
                if (state.count >= max) {
                    try self.waitForConnectionSlot();
                    state = self.active_connections.load(.acquire);
                    continue;
                }
                var taken = state;
                taken.count += 1;
                state = self.active_connections.cmpxchgWeak(state, taken, .acq_rel, .acquire) orelse return;
            }
        }

        /// Sleeps until a connection closes or `timeout` passes, whichever
        /// is first. Can also return early for no reason.
        fn waitForConnectionClose(self: *Self, timeout: std.Io.Timeout) std.Io.Cancelable!void {
            const state = self.addWaiter();
            defer self.removeWaiter();
            try self.io.futexWaitTimeout(ActiveConnections, &self.active_connections.raw, state, timeout);
        }

        /// Returns the value to sleep on.
        fn addWaiter(self: *Self) ActiveConnections {
            var state = self.active_connections.fetchAdd(.{ .waiters = 1 }, .acq_rel);
            state.waiters += 1;
            return state;
        }

        fn removeWaiter(self: *Self) void {
            _ = self.active_connections.fetchSub(.{ .waiters = 1 }, .acq_rel);
        }

        /// Wakes every accept loop waiting for a connection to close. Waking
        /// one is not enough: it may be a loop that goes back to blocking in
        /// `accept` on an idle listener, while another holds a connection it
        /// cannot serve until it is woken.
        fn releaseConnectionSlot(self: *Self) void {
            const was = self.active_connections.fetchSub(.{ .count = 1 }, .acq_rel);
            if (was.waiters != 0) self.io.futexWake(ActiveConnections, &self.active_connections.raw, std.math.maxInt(u32));
        }

        /// Wakes the drain when this was the last one: zero is the only
        /// count it acts on, so the others are not worth a syscall.
        fn finishRequest(self: *Self) void {
            const was = self.busy.fetchSub(.{ .count = 1 }, .acq_rel);
            if (was.count == 1) self.io.futexWake(Busy, &self.busy.raw, 1);
        }

        fn markIdle(self: *Self, connection: *Connection) void {
            std.debug.assert(connection.busy);
            connection.busy = false;
            self.finishRequest();
        }

        /// False when the drain is on, and the connection stays idle.
        fn markBusy(self: *Self, connection: *Connection) bool {
            const was = self.busy.fetchAdd(.{ .count = 1 }, .acq_rel);
            if (was.draining) {
                self.finishRequest();
                return false;
            }
            connection.busy = true;
            return true;
        }

        const RequestWait = enum {
            arrived,
            peer_gone,
            /// The drain is on. The peer was told so, with a 503, and the
            /// connection is done.
            refused,
        };

        /// Waits for the first byte of a request, with nothing in flight:
        /// the drain does not wait for a connection here, and the cancel
        /// that follows it closes the socket cleanly.
        ///
        /// A connection without request buffers reads into a small buffer on
        /// this frame, and takes a set once a request arrives. Kept off the
        /// request path so the two don't add up on the stack.
        noinline fn waitForRequest(self: *Self, connection: *Connection, timer: *Timer, keepalive: bool) !RequestWait {
            var idle_read_buffer: [idle_read_buffer_len]u8 = undefined;
            if (connection.request_buffers == null) connection.replaceReadBuffer(&idle_read_buffer);
            defer if (connection.request_buffers == null) connection.replaceReadBuffer(&.{});

            self.markIdle(connection);

            connection.reader.fillMore() catch |err| switch (err) {
                error.EndOfStream => return .peer_gone,
                error.ReadFailed => {
                    const e = connection.getReadError() orelse error.Unexpected;
                    if (Connection.isPeerGone(e)) return .peer_gone;
                    return e;
                },
            };

            if (!self.markBusy(connection)) {
                sendBareStatus(connection, "503 Service Unavailable") catch
                    return connection.getWriteError() orelse error.Unexpected;
                return .refused;
            }

            // Before anything else, so the keepalive deadline can't cut short
            // a request that arrived in time.
            if (keepalive) self.armTimer(timer, self.config.timeout.request);
            try self.acquireBuffers(connection);
            return .arrived;
        }

        fn acquireBuffers(self: *Self, connection: *Connection) !void {
            if (connection.request_buffers != null) return;
            const b = try self.request_buffers.acquire(@intFromPtr(connection));
            connection.useReadBuffer(b.read_buffer);
            connection.useWriteBuffer(b.write_buffer);
            connection.request_buffers = b;
        }

        fn releaseBuffers(self: *Self, connection: *Connection) void {
            const b = connection.request_buffers orelse return;
            connection.replaceReadBuffer(&.{});
            connection.releaseWriteBuffer();
            self.request_buffers.release(b);
            connection.request_buffers = null;
        }

        fn handleConnectionWrapper(self: *Self, l: *ActiveListener, stream: std.Io.net.Stream) std.Io.Cancelable!void {
            if (comptime have_auto_cancel) return runConnection(self, l, stream, null);

            if (self.config.timeout.request == null and self.config.timeout.keepalive == null) {
                return runConnection(self, l, stream, null);
            }

            var watch: Watch = .{};
            var future = self.io.concurrent(runConnection, .{ self, l, stream, &watch }) catch |err| {
                log.warn("No task to watch the connection deadline: {}; refusing", .{err});
                self.finishRequest();
                self.releaseConnectionSlot();
                stream.close(self.io);
                return;
            };
            defer future.cancel(self.io);

            watch.wait(self.io) catch |err| switch (err) {
                error.Timeout => {
                    log.debug("Connection exceeded its deadline", .{});
                    return;
                },
                error.Canceled => return error.Canceled,
            };

            // Collected here rather than by the defer, which would put a
            // cancelation request to a task partway through its teardown.
            future.await(self.io);
        }

        /// Runs on this task under zio, on a task of its own otherwise.
        fn runConnection(self: *Self, l: *ActiveListener, stream: std.Io.net.Stream, watch: ?*Watch) void {
            defer if (watch) |w| w.finish(self.io);

            handleConnection(self, l, stream, watch) catch |err| {
                if (err == error.Canceled) {
                    log.debug("Connection canceled", .{});
                    return;
                }
                // A peer disappearing mid-request is ordinary and would drown
                // out the failures worth looking at.
                if (Connection.isPeerGone(err)) {
                    log.debug("Connection closed by peer: {}", .{err});
                } else {
                    log.err("Connection error: {}", .{err});
                }
            };
        }

        /// Hangs up on a peer whose input was not all read, so the peer
        /// still gets the answer. Closing with input unread makes the kernel
        /// send a reset instead of a FIN, and a peer can throw the buffered
        /// answer away when a reset arrives. So the send side is shut first,
        /// which tells the peer there is nothing more to wait for, and what
        /// it sent is thrown away until it hangs up, or `linger_timeout`
        /// passes, or `linger_limit` bytes for a peer that keeps sending.
        ///
        /// Without a deadline to bound the reads, it waits out
        /// `linger_timeout` without reading instead, as Go's net/http does:
        /// time for the peer to read the answer before a reset can arrive.
        ///
        /// Throwing input away needs no request buffers, so the set is given
        /// back first.
        noinline fn lingeringClose(self: *Self, connection: *Connection, timer: *Timer) !void {
            self.releaseBuffers(connection);
            var discard_buffer: [idle_read_buffer_len]u8 = undefined;
            connection.replaceReadBuffer(&discard_buffer);
            defer connection.replaceReadBuffer(&.{});
            return self.linger(connection, connection.reader, timer);
        }

        /// The part of `lingeringClose` that hangs up: shuts the send side,
        /// then throws away what `reader` gets until the peer hangs up. A
        /// failed TLS handshake passes the socket's own reader, since the
        /// TLS layer above it can read no more.
        fn linger(self: *Self, connection: *Connection, reader: *std.Io.Reader, timer: *Timer) !void {
            connection.stream.shutdown(self.io, .send) catch |err| switch (err) {
                error.SocketUnconnected, error.ConnectionResetByPeer, error.ConnectionAborted => return,
                else => |e| return e,
            };
            if (!timer.canBound()) return self.io.sleep(linger_timeout, .awake);
            timer.set(self.io, .{ .duration = .{ .raw = linger_timeout, .clock = .awake } });
            defer timer.clear(self.io);
            _ = reader.discardShort(linger_limit) catch {
                const cause = connection.getReadError() orelse error.Unexpected;
                if (Connection.isPeerGone(cause)) return;
                return cause;
            };
        }

        fn handleConnection(self: *Self, l: *ActiveListener, stream: std.Io.net.Stream, watch: ?*Watch) !void {
            defer self.releaseConnectionSlot();

            var connection: Connection = undefined;
            defer if (connection.busy) self.finishRequest();

            defer stream.close(self.io);
            defer connection.deinit();

            var timer: Timer = .init(watch);
            defer timer.clear(self.io);

            if (l.tls) |*t| {
                if (!try self.handshake(&connection, stream, t, &timer)) return;
            } else {
                try connection.initPlain(self.allocator, self.io, stream);
            }
            return self.serveRequests(l, &connection, &timer);
        }

        /// Runs the handshake under the request deadline, which the request
        /// loop can't cover yet. False when it failed and the connection is
        /// done.
        fn handshake(self: *Self, connection: *Connection, stream: std.Io.net.Stream, t: *ListenerTls, timer: *Timer) !bool {
            self.armTimer(timer, self.config.timeout.request);
            connection.initTls(self.allocator, self.io, stream, t) catch |err| {
                // Widened: built without TLS, the stub's set has neither.
                const e: anyerror = err;
                const cause = switch (e) {
                    error.ReadFailed => connection.getReadError() orelse e,
                    error.WriteFailed => connection.getWriteError() orelse e,
                    else => e,
                };
                if (cause == error.Canceled) {
                    log.debug("TLS handshake canceled", .{});
                    return error.Canceled;
                }
                if (Connection.isPeerGone(cause)) {
                    log.debug("TLS handshake abandoned by peer: {}", .{cause});
                    return false;
                }
                if (cause == error.OutOfMemory) {
                    log.err("TLS handshake failed: {}", .{cause});
                    return false;
                }
                log.info("TLS handshake failed: {}", .{cause});
                // The client may have sent its request already; closing with
                // it unread can lose the alert to a reset.
                try self.linger(connection, &connection.tcp_reader.interface, timer);
                return false;
            };
            return true;
        }

        /// Whether the peer sent, or may still send, input that was not
        /// read: the rest of a body, or a request pipelined behind this one.
        fn hasUnreadInput(connection: *Connection, parser: *RequestParser) bool {
            return !parser.isBodyComplete() or connection.reader.bufferedLen() > 0;
        }

        /// Cleared when `duration` is unset, so an earlier deadline does not
        /// carry into a wait meant to be unbounded.
        fn armTimer(self: *Self, timer: *Timer, duration: ?std.Io.Duration) void {
            if (duration) |d| {
                timer.set(self.io, .{ .duration = .{ .raw = d, .clock = .awake } });
            } else {
                timer.clear(self.io);
            }
        }

        /// Runs the HTTP request loop over a connection: each request is
        /// parsed, served and answered before the next is looked at, so
        /// pipelined requests are answered in order without any more
        /// machinery than a keepalive connection needs.
        fn serveRequests(
            self: *Self,
            l: *const ActiveListener,
            connection: *Connection,
            timer: *Timer,
        ) !void {
            defer self.releaseBuffers(connection);

            // The first request is waited for under the request deadline.
            self.armTimer(timer, self.config.timeout.request);
            switch (try self.waitForRequest(connection, timer, false)) {
                .arrived => {},
                .peer_gone => return,
                .refused => return self.lingeringClose(connection, timer),
            }

            var request_count: usize = 0;
            var last_started_at: std.Io.Timestamp = .zero;

            while (true) {
                request_count += 1;
                const started_at = std.Io.Timestamp.now(self.io, .real);
                const idle = request_count == 1 or last_started_at.durationTo(started_at).nanoseconds > release_buffers_after_idle_ns;
                last_started_at = started_at;

                switch (try self.handleRequest(l, connection, timer, started_at, request_count)) {
                    .keep_alive => {
                        self.request_buffers.resetArena(connection.request_buffers.?);
                        connection.rewindReader();
                    },
                    .close => return,
                    .close_lingering => return self.lingeringClose(connection, timer),
                }

                // A request pipelined behind the last one is already here.
                if (connection.reader.bufferedLen() == 0) {
                    if (idle or !self.config.request.keep_buffers_between_requests) {
                        self.releaseBuffers(connection);
                    }
                    self.armTimer(timer, self.config.timeout.keepalive);
                    switch (try self.waitForRequest(connection, timer, true)) {
                        .arrived => {},
                        .peer_gone => return,
                        .refused => return self.lingeringClose(connection, timer),
                    }
                } else {
                    self.armTimer(timer, self.config.timeout.request);
                }
            }
        }

        const RequestOutcome = enum { keep_alive, close, close_lingering };

        /// Reads one request off the connection, runs its handler and writes
        /// the response.
        noinline fn handleRequest(
            self: *Self,
            l: *const ActiveListener,
            connection: *Connection,
            timer: *Timer,
            started_at: std.Io.Timestamp,
            request_count: usize,
        ) !RequestOutcome {
            var request: Request = .{
                .arena = connection.request_buffers.?.arena.allocator(),
                .io = self.io,
                .transport = connection.transport(),
                .parser = undefined,
                .config = self.config.request,
                .remote_address = connection.stream.socket.address,
                .listener = l,
                .secure = l.tls != null,
                .started_at = started_at,
                ._timeout_context = timer,
                ._set_timeout = setRequestTimeout,
            };

            var parser: RequestParser = undefined;
            try parser.init(&request);
            defer parser.deinit();
            request.parser = &parser;

            parseHeaders(connection.reader, &parser) catch |err| {
                const status = switch (err) {
                    error.EndOfStream => return .close,
                    error.IncompleteRequest => {
                        log.debug("Request head cut short by peer", .{});
                        return .close;
                    },
                    error.ReadFailed => return connection.getReadError() orelse error.Unexpected,
                    error.OutOfMemory => return error.OutOfMemory,
                    error.HeadersTooLarge => blk: {
                        log.debug("Request head did not fit in {d} bytes", .{self.config.request.buffer_size});
                        break :blk if (parser.state.has_url) "431 Request Header Fields Too Large" else "414 URI Too Long";
                    },
                    error.TooManyHeaders => blk: {
                        log.debug("Request had more than {d} headers", .{self.config.request.max_header_count});
                        break :blk "431 Request Header Fields Too Large";
                    },
                    error.UnsupportedVersion => blk: {
                        log.debug("Request had an unsupported HTTP version", .{});
                        break :blk "505 HTTP Version Not Supported";
                    },
                    error.UnsupportedTransferEncoding => blk: {
                        log.debug("Request had an unsupported transfer coding", .{});
                        break :blk "501 Not Implemented";
                    },
                    error.InvalidMethod,
                    error.InvalidUrl,
                    error.InvalidHeaderToken,
                    error.InvalidHeaderValue,
                    error.InvalidVersion,
                    error.InvalidStatus,
                    error.InvalidChunkSize,
                    error.UnexpectedContentLength,
                    error.ClosedConnection,
                    error.ChunkFramingTooLarge,
                    error.InvalidHost,
                    error.ParseFailed,
                    => blk: {
                        log.debug("Malformed request head: {}", .{err});
                        break :blk "400 Bad Request";
                    },
                };
                sendBareStatus(connection, status) catch
                    return connection.getWriteError() orelse error.Unexpected;
                return .close_lingering;
            };

            // This is per request, not per connection: a keepalive
            // connection may carry a different forwarding chain on every
            // request. Starting from the socket peer also makes an absent
            // or invalid chain fail closed instead of retaining the last
            // request's forwarded address.
            request.remote_address = remoteAddress(
                connection.stream.socket.address,
                &request.headers,
                self.config.trusted_proxy_hops,
            );

            log.debug("Received: {f} {s}", .{ request.method, request.url });

            var response = try Response.init(&request, connection, self.config.request.max_header_count);
            defer response.deinit();
            response.head = request.method == .head;
            response.http10 = request.version_major == 1 and request.version_minor == 0;
            request.response = &response;

            // Handle Expect header (100-continue)
            if (request.headers.get("Expect")) |expect| {
                if (std.ascii.eqlIgnoreCase(expect, "100-continue")) {
                    // RFC 9110 10.1.1: ignored in an HTTP/1.0 request.
                    request.expects_continue = !response.http10;
                } else {
                    // Unknown Expect value - return 417
                    response.status = .expectation_failed;
                    response.keepalive = false;
                    try response.write();
                    return if (hasUnreadInput(connection, &parser)) .close_lingering else .close;
                }
            }

            // llhttp ends a CONNECT at its head, Content-Length or not,
            // so whatever follows is not a request.
            if (!parser.shouldKeepAlive() or request.method == .connect) {
                response.keepalive = false;
            }

            // Check if we've reached the request count limit
            if (self.config.timeout.request_count) |max_count| {
                if (request_count >= max_count) {
                    response.keepalive = false;
                }
            }

            const found = self.router.findHandler(&request) catch |err| switch (err) {
                // The request's own doing, and the connection is fine.
                error.TooManyQueryParams => {
                    response.status = .bad_request;
                    response.keepalive = false;
                    try response.write();
                    return if (hasUnreadInput(connection, &parser)) .close_lingering else .close;
                },
                else => |e| return e,
            };
            var executor = Executor(App){
                .req = &request,
                .res = &response,
                .app = self.app,
                .action = if (found) |r| r.action else null,
                .middlewares = if (found) |r| r.middlewares else self.router.middlewares,
                .allow = if (found == null) try self.router.allowedMethods(&request) else null,
            };
            executor.attachCtx();
            defer executor.detachCtx();
            executor.run() catch |err| {
                const cause = switch (err) {
                    error.ReadFailed => connection.getReadError() orelse error.Unexpected,
                    error.WriteFailed => connection.getWriteError() orelse error.Unexpected,
                    else => err,
                };
                executor.complete(cause);
                return cause;
            };

            // A body over `max_body_size` closes the connection even when
            // the reader took all of it, the same as one the drain below
            // gives up on.
            if (request._body_err) |e| {
                if (e == error.BodyTooBig) response.keepalive = false;
            }

            if (!parser.isBodyComplete()) {
                const max = self.config.request.max_body_size;
                const drainable = blk: {
                    // The peer is holding the body until it hears 100
                    // Continue, which was never sent. There is nothing
                    // to drain, and a read would wait for it. A
                    // peer that sent the body anyway is not waiting, and
                    // its body is drained like any other.
                    if (request.expects_continue and connection.reader.bufferedLen() == 0 and parser.state.body.len == 0) break :blk false;
                    // What the wire carried, which is what there is left
                    // to throw away -- and still readable after decoding
                    // took the header off.
                    const n = request.content_length orelse break :blk false;
                    break :blk n <= max;
                };
                if (drainable) {
                    // No decoding: this is throwing the body away to get
                    // back to the connection, and `max` bounds what the
                    // peer sent rather than what it would decode to. No
                    // buffer either: the body is dropped where it lies.
                    var body_reader = RequestBodyReader.init(&parser, connection.transport(), &.{});
                    if (body_reader.interface.discardShort(max + 1)) |consumed| {
                        if (consumed > max) response.keepalive = false;
                    } else |_| {
                        // A cancel is the request timing out, not a body
                        // worth giving up on quietly.
                        if (body_reader.err) |e| if (e == error.Canceled) {
                            executor.complete(error.Canceled);
                            return error.Canceled;
                        };
                        response.keepalive = false;
                    }
                } else {
                    response.keepalive = false;
                }
            }

            if (self.busy.load(.acquire).draining) {
                response.keepalive = false;
            }

            response.write() catch |err| {
                executor.complete(err);
                return err;
            };
            executor.complete(null);

            if (!response.keepalive) {
                // Input after a 101 belongs to the upgraded protocol.
                if (response.status != .switching_protocols and hasUnreadInput(connection, &parser)) {
                    return .close_lingering;
                }
                return .close;
            }
            return .keep_alive;
        }
    };
}

test {
    _ = RequestParser;
}

test "Server: an empty listener list resolves to the default" {
    var server = Server(void).init(std.testing.allocator, std.testing.io, .{ .listeners = &.{} }, {});
    defer server.deinit();

    const listeners = server.configuredListeners();
    try std.testing.expectEqual(@as(usize, 1), listeners.len);
    const ip = listeners[0].address.ip;
    try std.testing.expect(ip == .ip4);
    try std.testing.expectEqual([4]u8{ 127, 0, 0, 1 }, ip.ip4.bytes);
    try std.testing.expectEqual(@as(u16, 8080), ip.ip4.port);
}

test "trusted proxy hops select X-Forwarded-For from the right" {
    var headers = try Headers.init(std.testing.allocator, 4);
    defer headers.deinit(std.testing.allocator);
    try headers.add("X-Forwarded-For", "192.0.2.99, 203.0.113.10");
    try headers.add("x-forwarded-for", "198.51.100.7");

    const peer = try std.Io.net.IpAddress.parse("127.0.0.1", 4321);

    const direct = remoteAddress(peer, &headers, 0);
    try std.testing.expect(direct.ip4.eql(peer.ip4));

    const one = remoteAddress(peer, &headers, 1);
    try std.testing.expectEqual([4]u8{ 198, 51, 100, 7 }, one.ip4.bytes);
    try std.testing.expectEqual(@as(u16, 0), one.ip4.port);

    const two = remoteAddress(peer, &headers, 2);
    try std.testing.expectEqual([4]u8{ 203, 0, 113, 10 }, two.ip4.bytes);

    const three = remoteAddress(peer, &headers, 3);
    try std.testing.expectEqual([4]u8{ 192, 0, 2, 99 }, three.ip4.bytes);

    // More trusted hops than the proxy supplied cannot establish a client
    // address, so it is safer to expose the connected peer.
    const too_short = remoteAddress(peer, &headers, 4);
    try std.testing.expect(too_short.ip4.eql(peer.ip4));

    // A malformed address anywhere in the chain makes its ordering
    // ambiguous/untrustworthy and likewise falls back to the peer.
    try headers.put("X-Forwarded-For", "not-an-address, 203.0.113.10");
    const malformed = remoteAddress(peer, &headers, 2);
    try std.testing.expect(malformed.ip4.eql(peer.ip4));
}

/// A Connection with no real transport, in TLS mode, so the error accessors
/// can be driven directly. Only the `err` fields are read.
fn testTlsConnection() Connection {
    var conn: Connection = undefined;
    conn.initWriterForTesting(undefined);
    conn.tls_conn = @as(tls.Connection, undefined);
    conn.tls_reader.err = null;
    conn.tls_writer.err = null;
    return conn;
}

test "Connection: error accessors descend past the TLS layer's generic error" {
    if (!build_options.use_tls) return error.SkipZigTest;

    { // a transport write failure: TLS records WriteFailed, TCP has the cause
        var conn = testTlsConnection();
        conn.tls_writer.err = error.WriteFailed;
        conn.tcp_writer.err = error.ConnectionResetByPeer;
        try std.testing.expectEqual(error.ConnectionResetByPeer, conn.getWriteError().?);
    }
    { // same on the read side
        var conn = testTlsConnection();
        conn.tls_reader.err = error.ReadFailed;
        conn.tcp_reader.err = error.Canceled;
        try std.testing.expectEqual(error.Canceled, conn.getReadError().?);
    }
}

test "Connection: a TLS-level failure is reported as itself" {
    if (!build_options.use_tls) return error.SkipZigTest;

    { // not a transport failure, so there is nothing below to descend to
        var conn = testTlsConnection();
        conn.tls_reader.err = error.TlsBadRecordMac;
        conn.tcp_reader.err = error.ConnectionResetByPeer;
        try std.testing.expectEqual(error.TlsBadRecordMac, conn.getReadError().?);
    }
    { // and with nothing recorded anywhere there is no error to report
        var conn = testTlsConnection();
        try std.testing.expectEqual(@as(?anyerror, null), conn.getWriteError());
    }
}

test "Connection: the placeholders it descends past stay out of its error sets" {
    // `ReadFailed`/`WriteFailed` mean only "the layer below failed", which
    // is what the accessors exist to look past. They must not survive into
    // what a caller can be handed.
    inline for (comptime std.meta.fieldNames(Connection.ReadError)) |e_name| {
        try std.testing.expect(!std.mem.eql(u8, e_name, "ReadFailed"));
    }
    inline for (comptime std.meta.fieldNames(Connection.WriteError)) |e_name| {
        try std.testing.expect(!std.mem.eql(u8, e_name, "WriteFailed"));
    }
}

test "Connection: isPeerGone separates a departed peer from a real failure" {
    try std.testing.expect(Connection.isPeerGone(error.EndOfStream));
    try std.testing.expect(Connection.isPeerGone(error.ConnectionResetByPeer));
    // Closed mid-record: a record was cut, which is worth hearing about.
    try std.testing.expect(!Connection.isPeerGone(error.TlsConnectionTruncated));
    try std.testing.expect(!Connection.isPeerGone(error.TlsBadRecordMac));
    try std.testing.expect(!Connection.isPeerGone(error.Canceled));
}
