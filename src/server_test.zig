const std = @import("std");
const dusty = @import("root.zig");
const loopback_addr: dusty.Address = .{ .ip = .{ .ip4 = .loopback(0) } };
const loopback: []const dusty.Listener = &.{.{ .address = loopback_addr }};

fn testClientServer(comptime App: type, app: *App) !void {
    const io = std.testing.io;
    const TestServer = dusty.Server(App);

    var server = TestServer.init(std.testing.allocator, io, .{ .listeners = loopback }, app);
    defer server.deinit();

    try app.setup(&server);

    var server_future = try io.concurrent(struct {
        fn run(s: *TestServer) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    var client_future = try io.concurrent(struct {
        fn run(s: *TestServer, test_app: *App, _io: std.Io) !void {
            try s.listening.wait(_io);

            const stream = try s.listeners[0].address.ip.connect(_io, .{ .mode = .stream });
            defer stream.close(_io);
            defer stream.shutdown(_io, .both) catch {};

            var write_buf: [1024]u8 = undefined;
            var writer = stream.writer(_io, &write_buf);

            try test_app.makeRequest(&writer.interface);

            var read_buf: [1024]u8 = undefined;
            var reader = stream.reader(_io, &read_buf);
            const response = try reader.interface.takeDelimiterExclusive('\n');

            std.log.info("Response: {s}", .{response});
        }
    }.run, .{ &server, app, io });

    try client_future.await(io);
}

test "Server: POST with body" {
    const TestApp = struct {
        const Self = @This();

        body_received: bool = false,
        received_body: [256]u8 = undefined,
        received_len: usize = 0,

        pub fn setup(app: *Self, server: *dusty.Server(Self)) !void {
            _ = app;
            server.router.post("/test", handlePost);
        }

        pub fn makeRequest(app: *Self, writer: *std.Io.Writer) !void {
            _ = app;
            const request_body = "Hello from test!";
            try writer.print("POST /test HTTP/1.1\r\nHost: localhost\r\nContent-Length: {d}\r\n\r\n{s}", .{ request_body.len, request_body });
            try writer.flush();
        }

        fn handlePost(app: *Self, req: *dusty.Request, res: *dusty.Response) !void {
            var read_buf: [1024]u8 = undefined;
            var reader = try req.reader(&read_buf);

            var writer = std.Io.Writer.fixed(&app.received_body);
            const n = try reader.interface.streamRemaining(&writer);

            app.body_received = true;
            app.received_len = n;

            std.log.info("Received body: {s}", .{app.received_body[0..n]});

            res.body = "OK\n";
        }
    };

    var app: TestApp = .{};
    try testClientServer(TestApp, &app);

    try std.testing.expect(app.body_received);
    try std.testing.expectEqualStrings("Hello from test!", app.received_body[0..app.received_len]);
}

test "Server: a gzip request body reaches the handler decoded" {
    if (!@import("build_options").compression) return error.SkipZigTest;
    const TestApp = struct {
        const Self = @This();

        // "Hello from test!", gzip compressed.
        const gzip_body = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\x03\xf3\x48\xcd\xc9\xc9\x57" ++
            "\x48\x2b\xca\xcf\x55\x28\x49\x2d\x2e\x51\x04\x00\x7c\xe6\xd9\x99\x10\x00\x00\x00";

        received_body: [256]u8 = undefined,
        received_len: usize = 0,

        pub fn setup(app: *Self, server: *dusty.Server(Self)) !void {
            _ = app;
            server.router.post("/gzip", handlePost);
        }

        pub fn makeRequest(app: *Self, writer: *std.Io.Writer) !void {
            _ = app;
            try writer.print(
                "POST /gzip HTTP/1.1\r\nHost: localhost\r\nContent-Encoding: gzip\r\nContent-Length: {d}\r\n\r\n{s}",
                .{ gzip_body.len, gzip_body },
            );
            try writer.flush();
        }

        fn handlePost(app: *Self, req: *dusty.Request, res: *dusty.Response) !void {
            var read_buf: [1024]u8 = undefined;
            var reader = try req.reader(&read_buf);
            var writer = std.Io.Writer.fixed(&app.received_body);
            app.received_len = try reader.interface.streamRemaining(&writer);
            res.body = "OK\n";
        }
    };

    var app: TestApp = .{};
    try testClientServer(TestApp, &app);

    try std.testing.expectEqualStrings("Hello from test!", app.received_body[0..app.received_len]);
}

test "Server: POST with chunked encoding" {
    const TestApp = struct {
        const Self = @This();

        body_received: bool = false,
        received_body: [256]u8 = undefined,
        received_len: usize = 0,

        pub fn setup(app: *Self, server: *dusty.Server(Self)) !void {
            _ = app;
            server.router.post("/chunked", handlePost);
        }

        pub fn makeRequest(app: *Self, writer: *std.Io.Writer) !void {
            _ = app;
            try writer.writeAll("POST /chunked HTTP/1.1\r\n");
            try writer.writeAll("Host: localhost\r\n");
            try writer.writeAll("Transfer-Encoding: chunked\r\n");
            try writer.writeAll("\r\n");
            try writer.flush();

            try writer.writeAll("6\r\n");
            try writer.writeAll("Hello \r\n");
            try writer.flush();

            try writer.writeAll("5\r\n");
            try writer.writeAll("from \r\n");
            try writer.flush();

            try writer.writeAll("D\r\n");
            try writer.writeAll("chunked test!\r\n");
            try writer.flush();

            try writer.writeAll("0\r\n");
            try writer.writeAll("\r\n");
            try writer.flush();
        }

        fn handlePost(app: *Self, req: *dusty.Request, res: *dusty.Response) !void {
            var read_buf: [1024]u8 = undefined;
            var reader = try req.reader(&read_buf);

            var writer = std.Io.Writer.fixed(&app.received_body);
            const n = try reader.interface.streamRemaining(&writer);

            app.body_received = true;
            app.received_len = n;

            std.log.info("Received chunked body: {s}", .{app.received_body[0..n]});

            res.body = "OK\n";
        }
    };

    var app: TestApp = .{};
    try testClientServer(TestApp, &app);

    try std.testing.expect(app.body_received);
    try std.testing.expectEqualStrings("Hello from chunked test!", app.received_body[0..app.received_len]);
}

test "Server: GET with no body" {
    const TestApp = struct {
        const Self = @This();

        reader_tested: bool = false,
        read_len: usize = 0,

        pub fn setup(app: *Self, server: *dusty.Server(Self)) !void {
            _ = app;
            server.router.get("/test", handleGet);
        }

        pub fn makeRequest(app: *Self, writer: *std.Io.Writer) !void {
            _ = app;
            try writer.writeAll("GET /test HTTP/1.1\r\nHost: localhost\r\n\r\n");
            try writer.flush();
        }

        fn handleGet(app: *Self, req: *dusty.Request, res: *dusty.Response) !void {
            var read_buf: [1024]u8 = undefined;
            var reader = try req.reader(&read_buf);

            var body_buf: [256]u8 = undefined;
            var writer = std.Io.Writer.fixed(&body_buf);
            const n = reader.interface.streamRemaining(&writer) catch |err| blk: {
                if (err == error.EndOfStream) break :blk 0;
                return err;
            };

            app.reader_tested = true;
            app.read_len = n;

            std.log.info("Read {d} bytes from GET request body", .{n});

            res.body = "OK\n";
        }
    };

    var app: TestApp = .{};
    try testClientServer(TestApp, &app);

    try std.testing.expect(app.reader_tested);
    try std.testing.expectEqual(0, app.read_len);
}

test "Server: HTTP/1.0 GET request" {
    const TestApp = struct {
        const Self = @This();

        request_handled: bool = false,
        version_major: u16 = 0,
        version_minor: u16 = 0,

        pub fn setup(app: *Self, server: *dusty.Server(Self)) !void {
            _ = app;
            server.router.get("/http10", handleGet);
        }

        pub fn makeRequest(app: *Self, writer: *std.Io.Writer) !void {
            _ = app;
            try writer.writeAll("GET /http10 HTTP/1.0\r\n\r\n");
            try writer.flush();
        }

        fn handleGet(app: *Self, req: *dusty.Request, res: *dusty.Response) !void {
            app.request_handled = true;
            app.version_major = req.version_major;
            app.version_minor = req.version_minor;

            res.body = "HTTP/1.0 OK\n";
        }
    };

    var app: TestApp = .{};
    try testClientServer(TestApp, &app);

    try std.testing.expect(app.request_handled);
    try std.testing.expectEqual(1, app.version_major);
    try std.testing.expectEqual(0, app.version_minor);
}

test "Server: a streamed body to an HTTP/1.0 client is not chunked" {
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback }, {});
    defer server.deinit();

    server.router.get("/stream", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            _ = req;
            var buf: [64]u8 = undefined;
            var body = try res.stream(&buf);
            try body.interface.writeAll("hello ");
            try body.interface.flush();
            try body.interface.writeAll("world");
            try body.end();
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.listening.wait(io);

    const stream = try server.listeners[0].address.ip.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    var write_buf: [256]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    try writer.interface.writeAll("GET /stream HTTP/1.0\r\n\r\n");
    try writer.interface.flush();

    // The body ends when the connection does.
    var read_buf: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    const raw = try reader.interface.allocRemaining(std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(raw);

    try std.testing.expect(std.mem.startsWith(u8, raw, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, raw, "Transfer-Encoding") == null);
    try std.testing.expect(std.mem.indexOf(u8, raw, "Content-Length") == null);
    try std.testing.expect(std.mem.indexOf(u8, raw, "Connection: close\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, raw, "\r\n\r\nhello world"));
}

test "Server: a body echoed through a stream with no buffers" {
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback }, {});
    defer server.deinit();

    server.router.post("/echo", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            var body = try req.reader(&.{});
            if (req.headers.get("Content-Length")) |len| try res.header("Content-Length", len);
            var out = try res.stream(&.{});
            _ = try body.interface.streamRemaining(&out.interface);
            try out.end();
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.listening.wait(io);

    const stream = try server.listeners[0].address.ip.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    var write_buf: [256]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    try writer.interface.writeAll("POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: 11\r\n\r\nhello world" ++
        "POST /echo HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n" ++
        "5\r\nhello\r\n6\r\n again\r\n0\r\n\r\n");
    try writer.interface.flush();

    var read_buf: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    const raw = try reader.interface.allocRemaining(std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(raw);

    const second = std.mem.indexOf(u8, raw[1..], "HTTP/1.1 200 OK\r\n").? + 1;
    try std.testing.expect(std.mem.indexOf(u8, raw[0..second], "Content-Length: 11\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, raw[0..second], "\r\n\r\nhello world"));
    try std.testing.expect(std.mem.indexOf(u8, raw[second..], "Transfer-Encoding: chunked\r\n") != null);

    // How the chunks come back depends on how the server's reads fell, so
    // only what they add up to is checked.
    var rest = raw[second + std.mem.indexOf(u8, raw[second..], "\r\n\r\n").? + 4 ..];
    var echoed: std.ArrayList(u8) = .empty;
    defer echoed.deinit(std.testing.allocator);
    while (true) {
        const line_end = std.mem.indexOf(u8, rest, "\r\n").?;
        const size = try std.fmt.parseInt(usize, rest[0..line_end], 16);
        rest = rest[line_end + 2 ..];
        if (size == 0) break;
        try echoed.appendSlice(std.testing.allocator, rest[0..size]);
        try std.testing.expectEqualStrings("\r\n", rest[size..][0..2]);
        rest = rest[size + 2 ..];
    }
    try std.testing.expectEqualStrings("\r\n", rest);
    try std.testing.expectEqualStrings("hello again", echoed.items);
}

test "Server: WebSocket echo" {
    const io = std.testing.io;

    const TestApp = struct {
        const Self = @This();

        ws_upgraded: bool = false,
        message_received: bool = false,
        received_msg: [256]u8 = undefined,
        received_len: usize = 0,

        pub fn setup(app: *Self, server: *dusty.Server(Self)) !void {
            _ = app;
            server.router.get("/ws", handleWebSocket);
        }

        fn handleWebSocket(app: *Self, req: *dusty.Request, res: *dusty.Response) !void {
            var ws = try res.upgradeWebSocket(req) orelse {
                res.status = .bad_request;
                return;
            };
            defer ws.deinit();

            app.ws_upgraded = true;

            try ws.send(.text, "Welcome!");

            const msg = ws.receive() catch |err| switch (err) {
                error.EndOfStream => return,
                else => return err,
            };

            if (msg.type == .text) {
                app.message_received = true;
                app.received_len = @min(msg.data.len, app.received_msg.len);
                @memcpy(app.received_msg[0..app.received_len], msg.data[0..app.received_len]);
                try ws.send(.text, msg.data);
            }
        }
    };

    var app: TestApp = .{};

    var server = dusty.Server(TestApp).init(std.testing.allocator, io, .{ .listeners = loopback }, &app);
    defer server.deinit();

    try app.setup(&server);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(TestApp)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    var client_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(TestApp), _io: std.Io) !void {
            try s.listening.wait(_io);

            const stream = try s.listeners[0].address.ip.connect(_io, .{ .mode = .stream });
            defer stream.close(_io);
            defer stream.shutdown(_io, .both) catch {};

            var write_buf: [1024]u8 = undefined;
            var writer = stream.writer(_io, &write_buf);
            const w = &writer.interface;

            var read_buf: [1024]u8 = undefined;
            var reader = stream.reader(_io, &read_buf);
            const r = &reader.interface;

            try w.writeAll("GET /ws HTTP/1.1\r\n");
            try w.writeAll("Host: localhost\r\n");
            try w.writeAll("Upgrade: websocket\r\n");
            try w.writeAll("Connection: Upgrade\r\n");
            try w.writeAll("Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n");
            try w.writeAll("Sec-WebSocket-Version: 13\r\n");
            try w.writeAll("\r\n");
            try w.flush();

            var response_buf: [512]u8 = undefined;
            var response_len: usize = 0;
            while (response_len < response_buf.len - 1) {
                const buffered = r.buffered();
                if (buffered.len > 0) {
                    response_buf[response_len] = buffered[0];
                    r.toss(1);
                    response_len += 1;
                    if (response_len >= 4 and
                        response_buf[response_len - 4] == '\r' and
                        response_buf[response_len - 3] == '\n' and
                        response_buf[response_len - 2] == '\r' and
                        response_buf[response_len - 1] == '\n')
                    {
                        break;
                    }
                } else {
                    try r.fillMore();
                }
            }
            const response_str = response_buf[0..response_len];
            try std.testing.expect(std.mem.indexOf(u8, response_str, "101") != null);
            try std.testing.expect(std.mem.indexOf(u8, response_str, "Sec-WebSocket-Accept") != null);

            const readExact = struct {
                fn read(rdr: *std.Io.Reader, dest: []u8) !void {
                    var filled: usize = 0;
                    while (filled < dest.len) {
                        const buffered = rdr.buffered();
                        if (buffered.len > 0) {
                            const to_copy = @min(buffered.len, dest.len - filled);
                            @memcpy(dest[filled..][0..to_copy], buffered[0..to_copy]);
                            rdr.toss(to_copy);
                            filled += to_copy;
                        } else {
                            try rdr.fillMore();
                        }
                    }
                }
            }.read;

            var frame_header: [2]u8 = undefined;
            try readExact(r, &frame_header);
            try std.testing.expectEqual(0x81, frame_header[0]);
            const welcome_len = frame_header[1] & 0x7F;
            const welcome = try std.testing.allocator.alloc(u8, welcome_len);
            defer std.testing.allocator.free(welcome);
            try readExact(r, welcome);
            try std.testing.expectEqualStrings("Welcome!", welcome);

            const masked_hello = [_]u8{
                0x81,
                0x85,
                0x37,
                0xfa,
                0x21,
                0x3d,
                'H' ^ 0x37,
                'e' ^ 0xfa,
                'l' ^ 0x21,
                'l' ^ 0x3d,
                'o' ^ 0x37,
            };
            try w.writeAll(&masked_hello);
            try w.flush();

            try readExact(r, &frame_header);
            try std.testing.expectEqual(0x81, frame_header[0]);
            const echo_len = frame_header[1] & 0x7F;
            const echo = try std.testing.allocator.alloc(u8, echo_len);
            defer std.testing.allocator.free(echo);
            try readExact(r, echo);
            try std.testing.expectEqualStrings("Hello", echo);

            std.log.info("WebSocket test passed: received echo '{s}'", .{echo});
        }
    }.run, .{ &server, io });

    try client_future.await(io);

    try std.testing.expect(app.ws_upgraded);
    try std.testing.expect(app.message_received);
    try std.testing.expectEqualStrings("Hello", app.received_msg[0..app.received_len]);
}

test "Server: void app handlers" {
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback }, {});
    defer server.deinit();

    server.router.get("/test", struct {
        fn handle(res: *dusty.Response) void {
            res.body = "Hello from void app!\n";
        }
    }.handle);

    server.router.post("/echo", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            var read_buf: [1024]u8 = undefined;
            var reader = try req.reader(&read_buf);
            const body = try reader.interface.allocRemaining(req.arena, .limited(1024));
            res.body = try std.fmt.allocPrint(res.arena, "Echo: {s}\n", .{body});
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    var client_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void), _io: std.Io) !void {
            try s.listening.wait(_io);

            const stream = try s.listeners[0].address.ip.connect(_io, .{ .mode = .stream });
            defer stream.close(_io);
            defer stream.shutdown(_io, .both) catch {};

            var write_buf: [1024]u8 = undefined;
            var writer = stream.writer(_io, &write_buf);

            try writer.interface.writeAll("GET /test HTTP/1.1\r\nHost: localhost\r\n\r\n");
            try writer.interface.flush();

            var read_buf: [1024]u8 = undefined;
            var reader = stream.reader(_io, &read_buf);
            const status_line = try reader.interface.takeDelimiterExclusive('\n');

            std.log.info("Response: {s}", .{status_line});
            try std.testing.expect(std.mem.indexOf(u8, status_line, "200 OK") != null);
        }
    }.run, .{ &server, io });

    try client_future.await(io);
}

test "Server: middleware hands the request context to the handler, fresh for each request" {
    const io = std.testing.io;

    const App = struct {
        pub const RequestContext = struct {
            user: ?[]const u8 = null,
        };
    };

    const Auth = struct {
        pub fn execute(_: *const @This(), req: *dusty.Request, _: *dusty.Response, executor: anytype) !void {
            if (req.headers.get("X-User")) |user| executor.ctx.user = user;
            return executor.next();
        }
    };

    var app: App = .{};
    var server = dusty.Server(App).init(std.testing.allocator, io, .{ .listeners = loopback }, &app);
    defer server.deinit();

    var auth: Auth = .{};
    const middlewares = [_]dusty.Middleware(App){.init(&auth)};
    server.router.middlewares = &middlewares;
    server.router.get("/whoami", struct {
        fn handle(res: *dusty.Response, ctx: *App.RequestContext) void {
            res.body = ctx.user orelse "nobody";
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(App)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.listening.wait(io);

    const stream = try server.listeners[0].address.ip.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    defer stream.shutdown(io, .both) catch {};

    var write_buf: [1024]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    var read_buf: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    var status: [64]u8 = undefined;
    var body: [64]u8 = undefined;

    try writer.interface.writeAll("GET /whoami HTTP/1.1\r\nHost: localhost\r\nX-User: alice\r\n\r\n");
    try writer.interface.flush();
    const first = try readResponse(&reader.interface, &status, &body);
    try std.testing.expectEqualStrings("alice", first.body);

    try writer.interface.writeAll("GET /whoami HTTP/1.1\r\nHost: localhost\r\n\r\n");
    try writer.interface.flush();
    const second = try readResponse(&reader.interface, &status, &body);
    try std.testing.expectEqualStrings("nobody", second.body);
}

test "Server: graceful shutdown drain still blocks after an earlier connection closed" {
    const io = std.testing.io;

    const sync = struct {
        var slow_started: std.Io.Event = .unset;
    };
    sync.slow_started = .unset;

    // Short enough to expire long before the 2s handler finishes, so the
    // drain has to give up rather than wait it out.
    var server = dusty.Server(void).init(std.testing.allocator, io, .{
        .listeners = loopback,
        .timeout = .{ .shutdown = .fromMilliseconds(100) },
    }, {});
    defer server.deinit();

    server.router.get("/fast", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            _ = req;
            res.body = "OK";
        }
    }.handle);

    server.router.get("/slow", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            sync.slow_started.set(req.io);
            try req.io.sleep(.fromMilliseconds(2000), .awake);
            res.body = "slow";
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    // cancel() is idempotent, so this is a no-op after the expectError below
    // consumes the future; it only matters if the test fails early.
    defer server_future.cancel(io) catch {};

    try server.listening.wait(io);

    // A connection closes before shutdown begins.
    {
        const stream = try server.listeners[0].address.ip.connect(io, .{ .mode = .stream });
        defer stream.close(io);
        defer stream.shutdown(io, .both) catch {};

        var write_buf: [1024]u8 = undefined;
        var writer = stream.writer(io, &write_buf);
        try writer.interface.writeAll("GET /fast HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
        try writer.interface.flush();

        var read_buf: [1024]u8 = undefined;
        var reader = stream.reader(io, &read_buf);
        const status_line = try reader.interface.takeDelimiterExclusive('\n');
        try std.testing.expect(std.mem.indexOf(u8, status_line, "200 OK") != null);
    }

    // Wait until the server has fully torn down that connection.
    while (server.active_connections.load(.acquire).count != 0) {
        try io.sleep(.fromMilliseconds(1), .awake);
    }

    // Park a slow handler so shutdown has an active connection to drain.
    const slow_stream = try server.listeners[0].address.ip.connect(io, .{ .mode = .stream });
    defer slow_stream.close(io);
    defer slow_stream.shutdown(io, .both) catch {};

    var slow_write_buf: [1024]u8 = undefined;
    var slow_writer = slow_stream.writer(io, &slow_write_buf);
    try slow_writer.interface.writeAll("GET /slow HTTP/1.1\r\nHost: localhost\r\n\r\n");
    try slow_writer.interface.flush();

    try sync.slow_started.wait(io);

    // Graceful shutdown: the drain must block, and give up when its budget
    // runs out rather than wait out the 2s handler. The elapsed time is what
    // shows that -- before the fix the drain spun hot until the handler
    // finished, which took the full two seconds. `listen` reports the
    // cancellation either way; the drain no longer reports how it went.
    const start = std.Io.Timestamp.now(io, .awake);
    try std.testing.expectError(error.Canceled, server_future.cancel(io));
    const elapsed_ns = std.Io.Timestamp.now(io, .awake).nanoseconds - start.nanoseconds;
    try std.testing.expect(elapsed_ns < 1500 * std.time.ns_per_ms);
}

test "Server: 100-continue" {
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback }, {});
    defer server.deinit();

    server.router.post("/upload", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            const body = try req.body();
            res.body = body orelse "";
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    var client_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void), _io: std.Io) !void {
            try s.listening.wait(_io);

            const stream = try s.listeners[0].address.ip.connect(_io, .{ .mode = .stream });
            defer stream.close(_io);
            defer stream.shutdown(_io, .both) catch {};

            var write_buf: [1024]u8 = undefined;
            var writer = stream.writer(_io, &write_buf);

            var read_buf: [1024]u8 = undefined;
            var reader = stream.reader(_io, &read_buf);

            const body = "Hello, World!";
            try writer.interface.print("POST /upload HTTP/1.1\r\nHost: localhost\r\nContent-Length: {d}\r\nExpect: 100-continue\r\n\r\n", .{body.len});
            try writer.interface.flush();

            const continue_line = try reader.interface.takeDelimiterExclusive('\n');
            try std.testing.expect(std.mem.indexOf(u8, continue_line, "100 Continue") != null);
            reader.interface.toss(1);
            _ = try reader.interface.takeDelimiterExclusive('\n');
            reader.interface.toss(1);

            try writer.interface.writeAll(body);
            try writer.interface.flush();

            const status_line = try reader.interface.takeDelimiterExclusive('\n');
            try std.testing.expect(std.mem.indexOf(u8, status_line, "200 OK") != null);
        }
    }.run, .{ &server, io });

    try client_future.await(io);
}

test "Server: no 100 Continue once the response has started" {
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback }, {});
    defer server.deinit();

    server.router.post("/upload", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            var buf: [64]u8 = undefined;
            var body = try res.stream(&buf);
            try body.interface.writeAll("first;");
            try body.interface.flush();
            try body.interface.writeAll((try req.body()) orelse "");
            try body.end();
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.listening.wait(io);

    const stream = try server.listeners[0].address.ip.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    var write_buf: [1024]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    try writer.interface.writeAll("POST /upload HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nContent-Length: 5\r\nExpect: 100-continue\r\n\r\nhello");
    try writer.interface.flush();

    var read_buf: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    var out: [1024]u8 = undefined;
    var out_writer = std.Io.Writer.fixed(&out);
    _ = try reader.interface.streamRemaining(&out_writer);
    const response = out_writer.buffered();

    try std.testing.expectStringStartsWith(response, "HTTP/1.1 200 ");
    try std.testing.expect(std.mem.indexOf(u8, response, "100 Continue") == null);
    try std.testing.expect(std.mem.indexOf(u8, response, "first;") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "hello") != null);
}

fn readResponse(r: *std.Io.Reader, status_buf: []u8, body_buf: []u8) !struct { status: []const u8, body: []const u8 } {
    const status_line = try r.takeDelimiterExclusive('\n');
    const status_len = @min(status_line.len, status_buf.len);
    @memcpy(status_buf[0..status_len], status_line[0..status_len]);
    r.toss(1);

    var content_length: usize = 0;
    while (true) {
        const line = try r.takeDelimiterExclusive('\n');
        r.toss(1);
        const trimmed = if (line.len > 0 and line[line.len - 1] == '\r') line[0 .. line.len - 1] else line;
        if (trimmed.len == 0) break;
        if (std.ascii.startsWithIgnoreCase(trimmed, "content-length:")) {
            const value = std.mem.trim(u8, trimmed["content-length:".len..], " \t");
            content_length = try std.fmt.parseInt(usize, value, 10);
        }
    }

    const body_len = @min(content_length, body_buf.len);
    var got: usize = 0;
    while (got < body_len) {
        if (r.buffered().len == 0) try r.fillMore();
        const buffered = r.buffered();
        const to_copy = @min(buffered.len, body_len - got);
        @memcpy(body_buf[got..][0..to_copy], buffered[0..to_copy]);
        r.toss(to_copy);
        got += to_copy;
    }

    return .{ .status = status_buf[0..status_len], .body = body_buf[0..body_len] };
}

test "Server: keepalive after handler ignores request body" {
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback }, {});
    defer server.deinit();

    server.router.post("/ignore", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            _ = req;
            res.body = "first";
        }
    }.handle);

    server.router.get("/ping", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            _ = req;
            res.body = "second";
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.listening.wait(io);

    const stream = try server.listeners[0].address.ip.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    defer stream.shutdown(io, .both) catch {};

    var write_buf: [1024]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    const w = &writer.interface;

    var read_buf: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    const r = &reader.interface;

    const body = "this body is ignored";
    try w.print("POST /ignore HTTP/1.1\r\nHost: localhost\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body });
    try w.flush();

    var status1: [64]u8 = undefined;
    var body1: [32]u8 = undefined;
    const resp1 = try readResponse(r, &status1, &body1);
    try std.testing.expect(std.mem.indexOf(u8, resp1.status, "200") != null);
    try std.testing.expectEqualStrings("first", resp1.body);

    try w.writeAll("GET /ping HTTP/1.1\r\nHost: localhost\r\n\r\n");
    try w.flush();

    var status2: [64]u8 = undefined;
    var body2: [32]u8 = undefined;
    const resp2 = try readResponse(r, &status2, &body2);
    try std.testing.expect(std.mem.indexOf(u8, resp2.status, "200") != null);
    try std.testing.expectEqualStrings("second", resp2.body);
}

test "Server: keepalive with request buffers given back between requests" {
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{
        .listeners = loopback,
        .request = .{ .keep_buffers_between_requests = false },
    }, {});
    defer server.deinit();

    server.router.post("/echo", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            res.body = (try req.body()) orelse "no body";
        }
    }.handle);
    server.router.get("/header", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            res.body = if (req.headers.get("X-Long")) |v| v[0..8] else "missing";
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.listening.wait(io);

    const stream = try server.listeners[0].address.ip.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    defer stream.shutdown(io, .both) catch {};

    var write_buf: [4096]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    const w = &writer.interface;

    var read_buf: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    const r = &reader.interface;

    var status: [64]u8 = undefined;
    var body: [32]u8 = undefined;

    try w.writeAll("POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\n\r\nfirst");
    try w.flush();
    const resp1 = try readResponse(r, &status, &body);
    try std.testing.expectEqualStrings("first", resp1.body);

    // A head longer than what a connection waits for a request in, so it
    // is read the rest of the way into the set taken again.
    const long_value = "abcdefgh" ++ &@as([2000]u8, @splat('x'));
    try w.writeAll("GET /header HTTP/1.1\r\nHost: localhost\r\nX-Long: " ++ long_value ++ "\r\n\r\n");
    try w.flush();
    const resp2 = try readResponse(r, &status, &body);
    try std.testing.expectEqualStrings("abcdefgh", resp2.body);

    try w.writeAll("POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\n\r\nthird");
    try w.flush();
    const resp3 = try readResponse(r, &status, &body);
    try std.testing.expectEqualStrings("third", resp3.body);
}

/// Serves `/a`, `/b` and `/c` with their names, `/b` from its request body
/// and `/a` for any method without reading one. What a pipelining test
/// needs: enough routes to tell the responses apart, and bodies read and
/// unread for the parser to get past.
const PipelineCtx = struct {
    fn setup(server: *dusty.Server(void)) void {
        server.router.any("/a", struct {
            fn handle(_: *dusty.Request, res: *dusty.Response) !void {
                res.body = "a";
            }
        }.handle);
        server.router.post("/b", struct {
            fn handle(req: *dusty.Request, res: *dusty.Response) !void {
                res.body = (try req.body()) orelse "no body";
            }
        }.handle);
        server.router.get("/c", struct {
            fn handle(_: *dusty.Request, res: *dusty.Response) !void {
                res.body = "c";
            }
        }.handle);
    }
};

/// Sends `requests` in a single write and checks that every response in
/// `expected` comes back, in order, on the same connection.
fn expectPipelinedResponses(
    server: *dusty.Server(void),
    requests: []const u8,
    expected: []const []const u8,
) !void {
    const io = std.testing.io;

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{server});
    defer server_future.cancel(io) catch {};

    try server.listening.wait(io);

    const stream = try server.listeners[0].address.ip.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    defer stream.shutdown(io, .both) catch {};

    var write_buf: [1024]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    try writer.interface.writeAll(requests);
    try writer.interface.flush();

    var read_buf: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buf);

    for (expected) |want| {
        var status: [64]u8 = undefined;
        var body: [64]u8 = undefined;
        const resp = try readResponse(&reader.interface, &status, &body);
        try std.testing.expect(std.mem.indexOf(u8, resp.status, "200") != null);
        try std.testing.expectEqualStrings(want, resp.body);
    }
}

test "Server: pipelined requests are answered in order on one connection" {
    var server = dusty.Server(void).init(std.testing.allocator, std.testing.io, .{ .listeners = loopback }, {});
    defer server.deinit();
    PipelineCtx.setup(&server);

    try expectPipelinedResponses(
        &server,
        "GET /a HTTP/1.1\r\nHost: localhost\r\n\r\n" ++
            "GET /c HTTP/1.1\r\nHost: localhost\r\n\r\n" ++
            "GET /a HTTP/1.1\r\nHost: localhost\r\n\r\n",
        &.{ "a", "c", "a" },
    );
}

test "Server: a pipelined request behind a body is served after it" {
    var server = dusty.Server(void).init(std.testing.allocator, std.testing.io, .{ .listeners = loopback }, {});
    defer server.deinit();
    PipelineCtx.setup(&server);

    try expectPipelinedResponses(
        &server,
        "POST /b HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\n\r\nhello" ++
            "GET /c HTTP/1.1\r\nHost: localhost\r\n\r\n",
        &.{ "hello", "c" },
    );
}

test "Server: a pipelined request behind an unread body is served after it is drained" {
    var server = dusty.Server(void).init(std.testing.allocator, std.testing.io, .{ .listeners = loopback }, {});
    defer server.deinit();
    PipelineCtx.setup(&server);

    // `/a` never reads its body, so the server has to skip it to find the
    // request behind it.
    try expectPipelinedResponses(
        &server,
        "POST /a HTTP/1.1\r\nHost: localhost\r\nContent-Length: 7\r\n\r\nignored" ++
            "GET /c HTTP/1.1\r\nHost: localhost\r\n\r\n",
        &.{ "a", "c" },
    );
}

test "Server: a pipelined head that needs the whole read buffer is served" {
    // The read buffer is a little under 2048 bytes, so two heads of 850
    // bytes arrive in one read. The second parses only if the first has
    // been moved out of its way: what it left the reader would be too small
    // for the reserve the body reader is owed.
    var server = dusty.Server(void).init(std.testing.allocator, std.testing.io, .{
        .listeners = loopback,
        .request = .{ .buffer_size = 2048 },
    }, {});
    defer server.deinit();
    PipelineCtx.setup(&server);

    var requests: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer requests.deinit();
    for (0..2) |_| {
        const prefix = "GET /c HTTP/1.1\r\nHost: localhost\r\nX-Pad: ";
        const suffix = "\r\n\r\n";
        try requests.writer.writeAll(prefix);
        try requests.writer.splatByteAll('A', 850 - prefix.len - suffix.len);
        try requests.writer.writeAll(suffix);
    }

    try expectPipelinedResponses(&server, requests.written(), &.{ "c", "c" });
}

test "Server: a pipelined head that arrives in two parts is served" {
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback }, {});
    defer server.deinit();
    PipelineCtx.setup(&server);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.listening.wait(io);

    const stream = try server.listeners[0].address.ip.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    defer stream.shutdown(io, .both) catch {};

    var write_buf: [1024]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    const w = &writer.interface;

    var read_buf: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    const r = &reader.interface;

    // The start of the second head rides behind the first request, and the
    // rest only comes once the first has been answered.
    try w.writeAll("GET /a HTTP/1.1\r\nHost: localhost\r\n\r\nGET /c HTTP/1.1\r\nHo");
    try w.flush();

    var status1: [64]u8 = undefined;
    var body1: [32]u8 = undefined;
    const resp1 = try readResponse(r, &status1, &body1);
    try std.testing.expectEqualStrings("a", resp1.body);

    try w.writeAll("st: localhost\r\n\r\n");
    try w.flush();

    var status2: [64]u8 = undefined;
    var body2: [32]u8 = undefined;
    const resp2 = try readResponse(r, &status2, &body2);
    try std.testing.expectEqualStrings("c", resp2.body);
}

test "Server: Connection: close on a pipelined request ends the connection after it" {
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback }, {});
    defer server.deinit();
    PipelineCtx.setup(&server);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.listening.wait(io);

    const stream = try server.listeners[0].address.ip.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    defer stream.shutdown(io, .both) catch {};

    var write_buf: [1024]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    try writer.interface.writeAll("GET /a HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n" ++
        "GET /c HTTP/1.1\r\nHost: localhost\r\n\r\n");
    try writer.interface.flush();

    var read_buf: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    const r = &reader.interface;

    var status1: [64]u8 = undefined;
    var body1: [32]u8 = undefined;
    const resp1 = try readResponse(r, &status1, &body1);
    try std.testing.expectEqualStrings("a", resp1.body);

    var status2: [64]u8 = undefined;
    var body2: [32]u8 = undefined;
    try std.testing.expectError(error.EndOfStream, readResponse(r, &status2, &body2));
}

test "Server: a CONNECT ends the connection, its body unserved" {
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback }, {});
    defer server.deinit();
    PipelineCtx.setup(&server);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.listening.wait(io);

    const stream = try server.listeners[0].address.ip.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    defer stream.shutdown(io, .both) catch {};

    // llhttp ends a CONNECT at its head, so the "body" is what follows it.
    const smuggled = "GET /c HTTP/1.1\r\nHost: localhost\r\n\r\n";
    var write_buf: [1024]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    try writer.interface.print("CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\nContent-Length: {d}\r\n\r\n{s}", .{ smuggled.len, smuggled });
    try writer.interface.flush();

    var read_buf: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    const r = &reader.interface;

    var status1: [64]u8 = undefined;
    var body1: [32]u8 = undefined;
    const resp1 = try readResponse(r, &status1, &body1);
    try std.testing.expect(std.mem.indexOf(u8, resp1.status, "404") != null);

    var status2: [64]u8 = undefined;
    var body2: [32]u8 = undefined;
    try std.testing.expectError(error.EndOfStream, readResponse(r, &status2, &body2));
}

test "Server: a handler's own EndOfStream is a 500, not a vanished peer" {
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback }, {});
    defer server.deinit();

    server.router.get("/eof", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            var buf: [64]u8 = undefined;
            var r = try req.reader(&buf);
            // Nothing to read, so the std helper reports the end of the
            // body the way a peer hanging up is spelled.
            _ = try r.interface.takeDelimiterExclusive('\n');
            res.body = "unreachable";
        }
    }.handle);

    server.router.get("/ok", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            _ = req;
            res.body = "ok";
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.listening.wait(io);

    const stream = try server.listeners[0].address.ip.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    defer stream.shutdown(io, .both) catch {};

    var write_buf: [1024]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    const w = &writer.interface;

    var read_buf: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    const r = &reader.interface;

    try w.writeAll("GET /eof HTTP/1.1\r\nHost: localhost\r\n\r\n");
    try w.flush();

    var status1: [64]u8 = undefined;
    var body1: [64]u8 = undefined;
    const resp1 = try readResponse(r, &status1, &body1);
    try std.testing.expect(std.mem.indexOf(u8, resp1.status, "500") != null);

    try w.writeAll("GET /ok HTTP/1.1\r\nHost: localhost\r\n\r\n");
    try w.flush();

    var status2: [64]u8 = undefined;
    var body2: [64]u8 = undefined;
    const resp2 = try readResponse(r, &status2, &body2);
    try std.testing.expect(std.mem.indexOf(u8, resp2.status, "200") != null);
}

test "Server: handler error yields 500 and keeps the connection alive" {
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback }, {});
    defer server.deinit();

    server.router.get("/boom", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            _ = req;
            _ = res;
            return error.Boom;
        }
    }.handle);

    server.router.get("/ok", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            _ = req;
            res.body = "ok";
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.listening.wait(io);

    const stream = try server.listeners[0].address.ip.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    defer stream.shutdown(io, .both) catch {};

    var write_buf: [1024]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    const w = &writer.interface;

    var read_buf: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    const r = &reader.interface;

    // A handler that returns an error must still produce a written 500 response,
    // not tear down the connection with no reply.
    try w.writeAll("GET /boom HTTP/1.1\r\nHost: localhost\r\n\r\n");
    try w.flush();

    var status1: [64]u8 = undefined;
    var body1: [64]u8 = undefined;
    const resp1 = try readResponse(r, &status1, &body1);
    try std.testing.expect(std.mem.indexOf(u8, resp1.status, "500") != null);

    // The connection stays alive, so a subsequent request still works.
    try w.writeAll("GET /ok HTTP/1.1\r\nHost: localhost\r\n\r\n");
    try w.flush();

    var status2: [64]u8 = undefined;
    var body2: [64]u8 = undefined;
    const resp2 = try readResponse(r, &status2, &body2);
    try std.testing.expect(std.mem.indexOf(u8, resp2.status, "200") != null);
    try std.testing.expectEqualStrings("ok", resp2.body);
}

test "Server: an event stream is chunked and leaves the connection reusable" {
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback }, {});
    defer server.deinit();

    server.router.get("/events", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            _ = req;
            var event_buf: [4096]u8 = undefined;
            var events = try res.startEventStream(&event_buf);
            try events.send("first", .{ .event = "tick", .id = "1" });
            try events.send("second", .{});
        }
    }.handle);

    server.router.get("/ok", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            _ = req;
            res.body = "ok";
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.listening.wait(io);

    const stream = try server.listeners[0].address.ip.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    defer stream.shutdown(io, .both) catch {};

    var write_buf: [1024]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    const w = &writer.interface;

    var read_buf: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    const r = &reader.interface;

    try w.writeAll("GET /events HTTP/1.1\r\nHost: localhost\r\n\r\n");
    try w.flush();

    // Read up to the chunked terminator, which is where the stream ends and
    // the connection becomes free for the next request.
    var got: [1024]u8 = undefined;
    var len: usize = 0;
    while (std.mem.indexOf(u8, got[0..len], "0\r\n\r\n") == null) {
        r.fillMore() catch break;
        const buffered = r.buffered();
        if (buffered.len == 0) break;
        const to_copy = @min(buffered.len, got.len - len);
        @memcpy(got[len..][0..to_copy], buffered[0..to_copy]);
        r.toss(to_copy);
        len += to_copy;
    }
    const reply = got[0..len];

    try std.testing.expect(std.mem.indexOf(u8, reply, "Content-Type: text/event-stream") != null);
    try std.testing.expect(std.mem.indexOf(u8, reply, "Transfer-Encoding: chunked") != null);
    try std.testing.expect(std.mem.indexOf(u8, reply, "Content-Length") == null);
    // Each event sits between a chunk header and its trailing CRLF, so it
    // reached the peer on its own rather than when a buffer filled.
    try std.testing.expect(std.mem.indexOf(u8, reply, "\r\nevent: tick\nid: 1\ndata: first\n\n\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, reply, "\r\ndata: second\n\n\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, reply, "0\r\n\r\n"));

    // Chunks end the stream without ending the connection, so the next
    // request on it is still answered.
    try w.writeAll("GET /ok HTTP/1.1\r\nHost: localhost\r\n\r\n");
    try w.flush();

    var status2: [64]u8 = undefined;
    var body2: [64]u8 = undefined;
    const resp2 = try readResponse(r, &status2, &body2);
    try std.testing.expect(std.mem.indexOf(u8, resp2.status, "200") != null);
    try std.testing.expectEqualStrings("ok", resp2.body);
}

test "Server: handler error after streaming started aborts the connection" {
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback }, {});
    defer server.deinit();

    server.router.get("/bad-stream", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            _ = req;
            // Start streaming, then fail - the headers and first chunk are
            // already on the wire, so the error can't be turned into a 500.
            var body_buf: [64]u8 = undefined;
            var body = try res.stream(&body_buf);
            try body.interface.writeAll("partial");
            try body.interface.flush();
            return error.Boom;
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.listening.wait(io);

    const stream = try server.listeners[0].address.ip.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    defer stream.shutdown(io, .both) catch {};

    var write_buf: [1024]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    const w = &writer.interface;

    var read_buf: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    const r = &reader.interface;

    try w.writeAll("GET /bad-stream HTTP/1.1\r\nHost: localhost\r\n\r\n");
    try w.flush();

    // Read everything the server sends before closing the connection.
    var received: [256]u8 = undefined;
    var received_len: usize = 0;
    while (received_len < received.len) {
        r.fillMore() catch break;
        const buffered = r.buffered();
        if (buffered.len == 0) break;
        const to_copy = @min(buffered.len, received.len - received_len);
        @memcpy(received[received_len..][0..to_copy], buffered[0..to_copy]);
        r.toss(to_copy);
        received_len += to_copy;
    }
    const got = received[0..received_len];

    // The partial chunk was already flushed before the handler errored...
    try std.testing.expect(std.mem.indexOf(u8, got, "partial") != null);
    // ...but the chunked terminator must be absent: the connection was
    // aborted instead of silently completing a truncated, "successful" body.
    try std.testing.expect(std.mem.indexOf(u8, got, "0\r\n\r\n") == null);

    // The connection must not stay alive for reuse.
    w.writeAll("GET /ok HTTP/1.1\r\nHost: localhost\r\n\r\n") catch {};
    w.flush() catch {};
    var status2: [64]u8 = undefined;
    var body2: [32]u8 = undefined;
    _ = readResponse(r, &status2, &body2) catch return;
    return error.TestExpectedConnectionToBeClosed;
}

test "Server: keepalive after handler ignores a compressed request body" {
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback }, {});
    defer server.deinit();

    server.router.post("/ignore", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            _ = req;
            res.body = "first";
        }
    }.handle);

    server.router.get("/ping", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            _ = req;
            res.body = "second";
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.listening.wait(io);

    const stream = try server.listeners[0].address.ip.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    defer stream.shutdown(io, .both) catch {};

    var write_buf: [1024]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    const w = &writer.interface;

    var read_buf: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    const r = &reader.interface;

    // The handler never reads it, so the drain has to throw away the wire
    // bytes -- and the header saying how many there are is one decoding
    // would have removed, had anything asked it to.
    const gzip_body = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\x03\x2b\xc9\xc8\x2c\x56\x48" ++
        "\xca\x4f\xa9\x54\x00\xd2\x99\xe9\x79\xf9\x45\xa9\x29\x00\x79\xf5\xd8\x44\x14\x00\x00\x00";
    try w.print(
        "POST /ignore HTTP/1.1\r\nHost: localhost\r\nContent-Encoding: gzip\r\nContent-Length: {d}\r\n\r\n{s}",
        .{ gzip_body.len, gzip_body },
    );
    try w.flush();

    var status1: [64]u8 = undefined;
    var body1: [32]u8 = undefined;
    const resp1 = try readResponse(r, &status1, &body1);
    try std.testing.expect(std.mem.indexOf(u8, resp1.status, "200") != null);
    try std.testing.expectEqualStrings("first", resp1.body);

    try w.writeAll("GET /ping HTTP/1.1\r\nHost: localhost\r\n\r\n");
    try w.flush();

    var status2: [64]u8 = undefined;
    var body2: [32]u8 = undefined;
    const resp2 = try readResponse(r, &status2, &body2);
    try std.testing.expect(std.mem.indexOf(u8, resp2.status, "200") != null);
    try std.testing.expectEqualStrings("second", resp2.body);
}

test "Server: closes connection when unread body exceeds max_body_size" {
    const io = std.testing.io;

    var server = dusty.Server(void).init(
        std.testing.allocator,
        io,
        .{ .listeners = loopback, .request = .{ .max_body_size = 100 } },
        {},
    );
    defer server.deinit();

    server.router.post("/ignore", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            _ = req;
            res.body = "first";
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.listening.wait(io);

    const stream = try server.listeners[0].address.ip.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    defer stream.shutdown(io, .both) catch {};

    var write_buf: [1024]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    const w = &writer.interface;

    var read_buf: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    const r = &reader.interface;

    const body = &@as([200]u8, @splat('x'));
    try w.print("POST /ignore HTTP/1.1\r\nHost: localhost\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body });
    try w.flush();

    var status1: [64]u8 = undefined;
    var body1: [32]u8 = undefined;
    const resp1 = try readResponse(r, &status1, &body1);
    try std.testing.expect(std.mem.indexOf(u8, resp1.status, "200") != null);
    try std.testing.expectEqualStrings("first", resp1.body);

    w.writeAll("GET /ignore HTTP/1.1\r\nHost: localhost\r\n\r\n") catch {};
    w.flush() catch {};

    var status2: [64]u8 = undefined;
    var body2: [32]u8 = undefined;
    _ = readResponse(r, &status2, &body2) catch return;
    return error.TestExpectedSecondResponseToFail;
}

test "Server: 417 Expectation Failed for unknown Expect value" {
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback }, {});
    defer server.deinit();

    server.router.post("/upload", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            const body = try req.body();
            res.body = body orelse "";
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    var client_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void), _io: std.Io) !void {
            try s.listening.wait(_io);

            const stream = try s.listeners[0].address.ip.connect(_io, .{ .mode = .stream });
            defer stream.close(_io);
            defer stream.shutdown(_io, .both) catch {};

            var write_buf: [1024]u8 = undefined;
            var writer = stream.writer(_io, &write_buf);

            var read_buf: [1024]u8 = undefined;
            var reader = stream.reader(_io, &read_buf);

            try writer.interface.writeAll("POST /upload HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\nExpect: unknown-value\r\n\r\n");
            try writer.interface.flush();

            const status_line = try reader.interface.takeDelimiterExclusive('\n');
            try std.testing.expect(std.mem.indexOf(u8, status_line, "417") != null);
        }
    }.run, .{ &server, io });

    try client_future.await(io);
}
/// Sends `raw` to a server with one GET route at `/` and returns the status
/// line it answers with.
fn statusLineFor(raw: []const u8, out: []u8) ![]const u8 {
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback }, {});
    defer server.deinit();

    server.router.get("/", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            _ = req;
            res.body = "OK";
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    var client_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void), _io: std.Io, request: []const u8, status_out: []u8) ![]const u8 {
            try s.listening.wait(_io);

            const stream = try s.listeners[0].address.ip.connect(_io, .{ .mode = .stream });
            defer stream.close(_io);
            defer stream.shutdown(_io, .both) catch {};

            var write_buf: [1024]u8 = undefined;
            var writer = stream.writer(_io, &write_buf);
            var read_buf: [1024]u8 = undefined;
            var reader = stream.reader(_io, &read_buf);

            try writer.interface.writeAll(request);
            try writer.interface.flush();

            const status_line = try reader.interface.takeDelimiterExclusive('\n');
            @memcpy(status_out[0..status_line.len], status_line);
            return status_out[0..status_line.len];
        }
    }.run, .{ &server, io, raw, out });

    return client_future.await(io);
}

test "Server: a bad percent escape in the path is a 400" {
    var buf: [256]u8 = undefined;
    const status = try statusLineFor("GET /%zz HTTP/1.1\r\nHost: localhost\r\n\r\n", &buf);
    try std.testing.expectStringStartsWith(status, "HTTP/1.1 400 ");
}

test "Server: the path is matched segment by segment, each one decoded" {
    var server = dusty.Server(void).init(std.testing.allocator, std.testing.io, .{ .listeners = loopback }, {});
    defer server.deinit();
    const Echo = struct {
        fn param(req: *dusty.Request, res: *dusty.Response) !void {
            try res.print(.text, "name={s}", .{req.params.get("name").?});
        }
        fn nested(_: *dusty.Request, res: *dusty.Response) !void {
            res.body = "nested";
        }
        fn query(req: *dusty.Request, res: *dusty.Response) !void {
            try res.print(.text, "q={s}", .{req.query.get("q").?});
        }
        fn rest(req: *dusty.Request, res: *dusty.Response) !void {
            try res.print(.text, "rest={s}", .{req.params.get("rest").?});
        }
    };
    server.router.get("/files/:name", Echo.param);
    server.router.get("/files/a/b", Echo.nested);
    server.router.get("/q", Echo.query);
    server.router.get("/raw/*rest", Echo.rest);

    try expectPipelinedResponses(&server, "GET /files/a%2Fb HTTP/1.1\r\nHost: localhost\r\n\r\n" ++
        "GET /files/a/b HTTP/1.1\r\nHost: localhost\r\n\r\n" ++
        "GET /files/john%20doe HTTP/1.1\r\nHost: localhost\r\n\r\n" ++
        "GET /files/a+b HTTP/1.1\r\nHost: localhost\r\n\r\n" ++
        "GET /%66iles/x HTTP/1.1\r\nHost: localhost\r\n\r\n" ++
        // A '%' that starts no escape is kept, as browsers send it.
        "GET /q?q=100% HTTP/1.1\r\nHost: localhost\r\n\r\n" ++
        "GET /raw/a%20b/c%2Fd HTTP/1.1\r\nHost: localhost\r\n\r\n", &.{
        "name=a/b",
        "nested",
        "name=john doe",
        "name=a+b",
        "name=x",
        "q=100%",
        "rest=a b/c/d",
    });
}

test "Server: Query and Header extractors, and a 400 for a missing or bad value" {
    const io = std.testing.io;
    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback }, {});
    defer server.deinit();
    server.router.get("/list", struct {
        fn handle(page: dusty.Query("page", u32), sort: dusty.Query("sort", ?enum { asc, desc }), trace: dusty.Header("X-Trace", ?[]const u8), res: *dusty.Response) !void {
            try res.print(.text, "page={d} sort={s} trace={s}", .{ page.value, if (sort.value) |v| @tagName(v) else "-", trace.value orelse "-" });
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};
    try server.listening.wait(io);

    const stream = try server.listeners[0].address.ip.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    defer stream.shutdown(io, .both) catch {};

    var write_buf: [1024]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    try writer.interface.writeAll("GET /list?page=2&sort=desc HTTP/1.1\r\nHost: x\r\nx-trace: abc\r\n\r\n" ++
        "GET /list?page=3 HTTP/1.1\r\nHost: x\r\n\r\n" ++
        "GET /list HTTP/1.1\r\nHost: x\r\n\r\n" ++
        "GET /list?page=two HTTP/1.1\r\nHost: x\r\n\r\n" ++
        // A value that is there but doesn't parse is a 400 even for an optional one.
        "GET /list?page=1&sort=up HTTP/1.1\r\nHost: x\r\n\r\n");
    try writer.interface.flush();

    var read_buf: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    for ([_]struct { []const u8, []const u8 }{
        .{ "200", "page=2 sort=desc trace=abc" },
        .{ "200", "page=3 sort=- trace=-" },
        .{ "400", "400 Bad Request\n" },
        .{ "400", "400 Bad Request\n" },
        .{ "400", "400 Bad Request\n" },
    }) |want| {
        var status: [64]u8 = undefined;
        var body: [64]u8 = undefined;
        const resp = try readResponse(&reader.interface, &status, &body);
        try std.testing.expect(std.mem.indexOf(u8, resp.status, want[0]) != null);
        try std.testing.expectEqualStrings(want[1], resp.body);
    }
}

test "Server: Body extractor, with an empty body and one too large" {
    const io = std.testing.io;
    var server = dusty.Server(void).init(std.testing.allocator, io, .{
        .listeners = loopback,
        .request = .{ .max_body_size = 8 },
    }, {});
    defer server.deinit();
    server.router.post("/echo", struct {
        fn handle(body: dusty.Body, res: *dusty.Response) !void {
            try res.print(.text, "[{s}]", .{body.value});
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};
    try server.listening.wait(io);

    const stream = try server.listeners[0].address.ip.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    defer stream.shutdown(io, .both) catch {};

    var write_buf: [1024]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    try writer.interface.writeAll("POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n\r\nhello" ++
        "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\n\r\n" ++
        "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 9\r\n\r\n123456789");
    try writer.interface.flush();

    var read_buf: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    for ([_]struct { []const u8, []const u8 }{
        .{ "200", "[hello]" },
        .{ "200", "[]" },
        .{ "413", "413 Content Too Large\n" },
    }) |want| {
        var status: [64]u8 = undefined;
        var body: [64]u8 = undefined;
        const resp = try readResponse(&reader.interface, &status, &body);
        try std.testing.expect(std.mem.indexOf(u8, resp.status, want[0]) != null);
        try std.testing.expectEqualStrings(want[1], resp.body);
    }
}

const ClientErrorApp = struct {
    pub fn uncaughtError(res: *dusty.Response, err: anyerror) void {
        const status = if (res.failure) |f| f.status else .internal_server_error;
        res.status = status;
        res.print(.text, "app {d} {t}", .{ @intFromEnum(status), err }) catch {};
    }

    fn list(_: dusty.Query("page", u32), res: *dusty.Response) void {
        res.body = "OK";
    }

    fn upload(req: *dusty.Request) !void {
        _ = try req.body();
    }

    fn json(req: *dusty.Request) !void {
        _ = try req.jsonValue();
    }

    fn form(req: *dusty.Request) !void {
        _ = try req.formData();
    }
};

fn expectClientErrors(answer_client_errors: bool, want: []const [2][]const u8) !void {
    const io = std.testing.io;
    var app: ClientErrorApp = .{};
    var server = dusty.Server(ClientErrorApp).init(std.testing.allocator, io, .{
        .listeners = loopback,
        .request = .{ .max_body_size = 4, .answer_client_errors = answer_client_errors },
    }, &app);
    defer server.deinit();
    server.router.get("/list", ClientErrorApp.list);
    server.router.post("/upload", ClientErrorApp.upload);
    server.router.post("/json", ClientErrorApp.json);
    server.router.post("/form", ClientErrorApp.form);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(ClientErrorApp)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};
    try server.listening.wait(io);

    const stream = try server.listeners[0].address.ip.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    defer stream.shutdown(io, .both) catch {};

    var write_buf: [1024]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    try writer.interface.writeAll("GET /list?page=x HTTP/1.1\r\nHost: x\r\n\r\n" ++
        "POST /json HTTP/1.1\r\nHost: x\r\nContent-Type: text/plain\r\nContent-Length: 2\r\n\r\n{}" ++
        "POST /json HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{x" ++
        "POST /form HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}" ++
        // The 413 closes the connection, so it goes last.
        "POST /upload HTTP/1.1\r\nHost: x\r\nContent-Length: 8\r\n\r\n12345678");
    try writer.interface.flush();

    var read_buf: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    for (want) |w| {
        var status: [64]u8 = undefined;
        var body: [64]u8 = undefined;
        const resp = try readResponse(&reader.interface, &status, &body);
        try std.testing.expect(std.mem.indexOf(u8, resp.status, w[0]) != null);
        try std.testing.expectEqualStrings(w[1], resp.body);
    }
}

test "Server: what the client got wrong is answered by the server" {
    try expectClientErrors(true, &.{
        .{ "400", "400 Bad Request\n" },
        .{ "415", "415 Unsupported Media Type\n" },
        .{ "400", "400 Bad Request: SyntaxError\n" },
        .{ "415", "415 Unsupported Media Type\n" },
        .{ "413", "413 Content Too Large\n" },
    });
}

test "Server: with answer_client_errors off, uncaughtError answers what the client got wrong" {
    try expectClientErrors(false, &.{
        .{ "400", "app 400 InvalidValue" },
        .{ "415", "app 415 NotJson" },
        .{ "400", "app 400 InvalidJson" },
        .{ "415", "app 415 NotForm" },
        .{ "413", "app 413 BodyTooBig" },
    });
}

/// Sends `head`, then `body_len` bytes of body the server will not read, and
/// returns the status line of the answer. The rest of the answer must end
/// with a FIN: a close with the body unread would be a reset, and the peer
/// could lose the answer to it.
fn statusLineWithUnreadBody(head: []const u8, body_len: usize, chunked: bool, timeouts: bool, out: []u8) ![]const u8 {
    const io = std.testing.io;

    var config: dusty.ServerConfig = .{ .listeners = loopback, .request = .{ .max_body_size = 100 } };
    if (!timeouts) config.timeout = .{ .request = null, .keepalive = null };
    var server = dusty.Server(void).init(std.testing.allocator, io, config, {});
    defer server.deinit();

    const ignore = struct {
        fn handle(_: *dusty.Request, res: *dusty.Response) !void {
            res.body = "OK";
        }
    }.handle;
    server.router.get("/", ignore);
    server.router.post("/", ignore);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    var client_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void), _io: std.Io, request_head: []const u8, len: usize, is_chunked: bool, status_out: []u8) ![]const u8 {
            try s.listening.wait(_io);

            const stream = try s.listeners[0].address.ip.connect(_io, .{ .mode = .stream });
            defer stream.close(_io);

            // All of it in one send, so it is all queued at the server
            // before the answer: a reset then shows up in the reads below
            // rather than in a write.
            var write_buf: [64 * 1024]u8 = undefined;
            var writer = stream.writer(_io, &write_buf);
            var read_buf: [1024]u8 = undefined;
            var reader = stream.reader(_io, &read_buf);

            try writer.interface.writeAll(request_head);
            if (is_chunked) try writer.interface.print("{x}\r\n", .{len});
            try writer.interface.splatByteAll('x', len);
            if (is_chunked) try writer.interface.writeAll("\r\n0\r\n\r\n");
            try writer.interface.flush();

            const status_line = try reader.interface.takeDelimiterExclusive('\n');
            @memcpy(status_out[0..status_line.len], status_line);
            _ = try reader.interface.discardRemaining();
            return status_out[0..status_line.len];
        }
    }.run, .{ &server, io, head, body_len, chunked, out });

    return client_future.await(io);
}

test "Server: a body too large to drain is not answered with a reset" {
    var buf: [256]u8 = undefined;
    for ([_]bool{ true, false }) |timeouts| {
        const status = try statusLineWithUnreadBody("POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 32768\r\n\r\n", 32768, false, timeouts, &buf);
        try std.testing.expectStringStartsWith(status, "HTTP/1.1 200 ");
    }
}

test "Server: an unread chunked body is not answered with a reset" {
    var buf: [256]u8 = undefined;
    for ([_]bool{ true, false }) |timeouts| {
        const status = try statusLineWithUnreadBody("POST / HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n", 32768, true, timeouts, &buf);
        try std.testing.expectStringStartsWith(status, "HTTP/1.1 200 ");
    }
}

/// Sends a chunked POST whose body is `chunks`, to a handler that reads it
/// whole. Returns what the read failed with, if anything, after checking
/// the status of the answer and that the connection is closed behind it.
fn chunkedPost(chunks: []const u8, status: []const u8) !?anyerror {
    const io = std.testing.io;

    const App = struct {
        err: ?anyerror = null,

        fn handle(app: *@This(), req: *dusty.Request, res: *dusty.Response) !void {
            _ = req.body() catch |err| {
                app.err = err;
                return err;
            };
            res.body = "OK";
        }
    };
    var app: App = .{};

    var server = dusty.Server(App).init(std.testing.allocator, io, .{ .listeners = loopback }, &app);
    defer server.deinit();
    server.router.post("/", App.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(App)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    var client_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(App), _io: std.Io, body: []const u8, expected_status: []const u8) !void {
            try s.listening.wait(_io);

            const stream = try s.listeners[0].address.ip.connect(_io, .{ .mode = .stream });
            defer stream.close(_io);

            var write_buf: [1024]u8 = undefined;
            var writer = stream.writer(_io, &write_buf);
            var read_buf: [1024]u8 = undefined;
            var reader = stream.reader(_io, &read_buf);

            try writer.interface.writeAll("POST / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nTransfer-Encoding: chunked\r\n\r\n");
            try writer.interface.writeAll(body);
            try writer.interface.flush();

            const status_line = try reader.interface.takeDelimiterExclusive('\n');
            try std.testing.expectStringStartsWith(status_line, expected_status);
            _ = try reader.interface.discardRemaining();
        }
    }.run, .{ &server, io, chunks, status });

    try client_future.await(io);
    return app.err;
}

test "Server: chunk extensions past the limit fail the body read" {
    const ext: [32 * 1024]u8 = @splat('x');
    const err = try chunkedPost("1;" ++ ext ++ "\r\nX\r\n0\r\n\r\n", "HTTP/1.1 400 ");
    try std.testing.expectEqual(@as(?anyerror, error.ChunkFramingTooLarge), err);
}

test "Server: trailers past the limit fail the body read" {
    // Whitespace before a value reaches no llhttp callback.
    const ows: [32 * 1024]u8 = @splat(' ');
    const err = try chunkedPost("1\r\nX\r\n0\r\nX-Trailer:" ++ ows ++ "v\r\n\r\n", "HTTP/1.1 400 ");
    try std.testing.expectEqual(@as(?anyerror, error.ChunkFramingTooLarge), err);
}

test "Server: leading zeros in a chunk size past the limit fail the body read" {
    const zeros: [32 * 1024]u8 = @splat('0');
    const err = try chunkedPost(zeros ++ "1\r\nX\r\n0\r\n\r\n", "HTTP/1.1 400 ");
    try std.testing.expectEqual(@as(?anyerror, error.ChunkFramingTooLarge), err);
}

test "Server: leading zeros in the last chunk past the limit fail the body read" {
    const zeros: [32 * 1024]u8 = @splat('0');
    const err = try chunkedPost("1\r\nX\r\n" ++ zeros ++ "0\r\n\r\n", "HTTP/1.1 400 ");
    try std.testing.expectEqual(@as(?anyerror, error.ChunkFramingTooLarge), err);
}

test "Server: allowance banked by small chunks does not pay for a large extension" {
    const chunk = "1\r\nx\r\n";
    const ext: [40 * 1024]u8 = @splat('x');
    const tail = "1;" ++ ext ++ "\r\nX\r\n0\r\n\r\n";
    var chunks: [chunk.len * 2000 + tail.len]u8 = undefined;
    for (0..2000) |i| @memcpy(chunks[i * chunk.len ..][0..chunk.len], chunk);
    @memcpy(chunks[chunk.len * 2000 ..], tail);
    const err = try chunkedPost(&chunks, "HTTP/1.1 400 ");
    try std.testing.expectEqual(@as(?anyerror, error.ChunkFramingTooLarge), err);
}

test "Server: a body of many one-byte chunks is read whole" {
    const chunk = "1\r\nx\r\n";
    const last = "0\r\n\r\n";
    var chunks: [chunk.len * 10000 + last.len]u8 = undefined;
    for (0..10000) |i| @memcpy(chunks[i * chunk.len ..][0..chunk.len], chunk);
    @memcpy(chunks[chunk.len * 10000 ..], last);
    const err = try chunkedPost(&chunks, "HTTP/1.1 200 ");
    try std.testing.expectEqual(@as(?anyerror, null), err);
}

/// Sends `raw` to a handler that reads the body whole, with a
/// `max_body_size` of 16, and returns the whole answer up to the close.
fn bodyReadResponse(raw: []const u8, out: []u8) ![]const u8 {
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{
        .listeners = loopback,
        .request = .{ .max_body_size = 16 },
    }, {});
    defer server.deinit();
    server.router.post("/", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            _ = try req.body();
            res.body = "OK";
        }
    }.handle);
    server.router.post("/stream", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            var buf: [64]u8 = undefined;
            var r = try req.reader(&buf);
            _ = try r.interface.discardRemaining();
            res.body = "OK";
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.listening.wait(io);
    const stream = try server.listeners[0].address.ip.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    var write_buf: [1024]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    var reader = stream.reader(io, out);

    try writer.interface.writeAll(raw);
    try writer.interface.flush();

    while (reader.interface.fillMore()) {} else |err| switch (err) {
        error.EndOfStream => {},
        else => return err,
    }
    return reader.interface.buffered();
}

test "Server: a body the client got wrong is answered with a 4xx and a close" {
    var buf: [1024]u8 = undefined;

    var res = try bodyReadResponse("POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 17\r\n\r\nxxxxxxxxxxxxxxxxx", &buf);
    try std.testing.expectStringStartsWith(res, "HTTP/1.1 413 ");
    try std.testing.expect(std.mem.indexOf(u8, res, "\r\nConnection: close\r\n") != null);

    // Refused on the declared length, without waiting for a body that never comes.
    res = try bodyReadResponse("POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 1000000000\r\n\r\n", &buf);
    try std.testing.expectStringStartsWith(res, "HTTP/1.1 413 ");
    try std.testing.expect(std.mem.indexOf(u8, res, "\r\nConnection: close\r\n") != null);

    res = try bodyReadResponse("POST / HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n", &buf);
    try std.testing.expectStringStartsWith(res, "HTTP/1.1 400 ");
    try std.testing.expect(std.mem.indexOf(u8, res, "\r\nConnection: close\r\n") != null);

    res = try bodyReadResponse("POST / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nContent-Encoding: br\r\nContent-Length: 1\r\n\r\nx", &buf);
    try std.testing.expectStringStartsWith(res, "HTTP/1.1 415 ");

    res = try bodyReadResponse("POST /stream HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n", &buf);
    try std.testing.expectStringStartsWith(res, "HTTP/1.1 400 ");
    try std.testing.expect(std.mem.indexOf(u8, res, "\r\nConnection: close\r\n") != null);
}

test "Server: an HTTP/1.0 request with Transfer-Encoding ends the connection after it" {
    var buf: [1024]u8 = undefined;
    const res = try bodyReadResponse("POST / HTTP/1.0\r\nConnection: keep-alive\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nhi\r\n0\r\n\r\n" ++
        "POST / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nContent-Length: 2\r\n\r\nhi", &buf);
    try std.testing.expectStringStartsWith(res, "HTTP/1.1 200 ");
    try std.testing.expect(std.mem.indexOf(u8, res, "\r\nConnection: close\r\n") != null);
    try std.testing.expectEqual(1, std.mem.count(u8, res, "HTTP/1.1 "));
}

test "Server: a 417 before an unread body is not answered with a reset" {
    var buf: [256]u8 = undefined;
    for ([_]bool{ true, false }) |timeouts| {
        const status = try statusLineWithUnreadBody("POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 32768\r\nExpect: unknown-value\r\n\r\n", 32768, false, timeouts, &buf);
        try std.testing.expectStringStartsWith(status, "HTTP/1.1 417 ");
    }
}

test "Server: a 400 before an unread body is not answered with a reset" {
    var buf: [256]u8 = undefined;
    for ([_]bool{ true, false }) |timeouts| {
        const status = try statusLineWithUnreadBody("POST /?" ++ too_many_query_params ++ " HTTP/1.1\r\nHost: localhost\r\nContent-Length: 32768\r\n\r\n", 32768, false, timeouts, &buf);
        try std.testing.expectStringStartsWith(status, "HTTP/1.1 400 ");
    }
}

/// One past the default limit of 32, each under its own name.
const too_many_query_params = blk: {
    var q: []const u8 = "";
    for (0..33) |i| q = q ++ std.fmt.comptimePrint("k{d}=v&", .{i});
    break :blk q;
};

test "Server: too many query parameters is a 400, not a dropped connection" {
    var buf: [256]u8 = undefined;
    const status = try statusLineFor("GET /?" ++ too_many_query_params ++ " HTTP/1.1\r\nHost: localhost\r\n\r\n", &buf);
    try std.testing.expectStringStartsWith(status, "HTTP/1.1 400 ");
}

test "Server: more headers than the limit is a 431, not a dropped connection" {
    // With Host, one past the default limit of 64.
    const headers = comptime blk: {
        @setEvalBranchQuota(100_000);
        var h: []const u8 = "";
        for (0..64) |i| h = h ++ std.fmt.comptimePrint("X-H{d}: v\r\n", .{i});
        break :blk h;
    };
    var buf: [256]u8 = undefined;
    const status = try statusLineFor("GET / HTTP/1.1\r\nHost: localhost\r\n" ++ headers ++ "\r\n", &buf);
    try std.testing.expectStringStartsWith(status, "HTTP/1.1 431 ");
}

test "Server: a request that is not HTTP is a 400 and the connection is closed" {
    var buf: [256]u8 = undefined;
    const status = try statusLineWithUnreadBody("\x16\x03\x01\x02\x00\x01\x00\x01\xfc\x03\x03", 0, false, true, &buf);
    try std.testing.expectStringStartsWith(status, "HTTP/1.1 400 ");
}

test "Server: a request target too long for the buffer is a 414" {
    var buf: [256]u8 = undefined;
    // The "body" continues the target, there being no end of line.
    const status = try statusLineWithUnreadBody("GET /", 32768, false, true, &buf);
    try std.testing.expectStringStartsWith(status, "HTTP/1.1 414 ");
}

test "Server: a request line not of HTTP/1.x is refused" {
    var buf: [256]u8 = undefined;
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "GET / HTTP/2.0\r\nHost: localhost\r\n\r\n", "HTTP/1.1 505 " },
        .{ "GET / HTTP/3.0\r\nHost: localhost\r\n\r\n", "HTTP/1.1 505 " },
        .{ "GET / HTTP/0.9\r\nHost: localhost\r\n\r\n", "HTTP/1.1 505 " },
        .{ "GET /\r\n\r\n", "HTTP/1.1 505 " },
        .{ "GET / RTSP/1.0\r\nHost: localhost\r\n\r\n", "HTTP/1.1 400 " },
        .{ "GET / RTSP/1.2\r\nHost: localhost\r\n\r\n", "HTTP/1.1 400 " },
    };
    for (cases) |case| {
        const head, const expected = case;
        const status = try statusLineWithUnreadBody(head, 0, false, true, &buf);
        try std.testing.expectStringStartsWith(status, expected);
    }
}

test "Server: an HTTP/1.2 request is served as HTTP/1.1" {
    var buf: [256]u8 = undefined;
    const status = try statusLineFor("GET / HTTP/1.2\r\nHost: localhost\r\n\r\n", &buf);
    try std.testing.expectStringStartsWith(status, "HTTP/1.1 200 ");
}

test "Server: Host is checked as RFC 9112 3.2 asks" {
    var buf: [256]u8 = undefined;
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "GET / HTTP/1.1\r\n\r\n", "HTTP/1.1 400 " },
        .{ "GET / HTTP/1.1\r\nHost: localhost\r\nHost: localhost\r\n\r\n", "HTTP/1.1 400 " },
        .{ "GET / HTTP/1.1\r\nHost: local host\r\n\r\n", "HTTP/1.1 400 " },
        .{ "GET / HTTP/1.0\r\n\r\n", "HTTP/1.1 200 " },
        .{ "GET http://example.com/ HTTP/1.1\r\nHost: localhost\r\n\r\n", "HTTP/1.1 200 " },
        .{ "GET http://user@example.com/ HTTP/1.1\r\nHost: example.com\r\n\r\n", "HTTP/1.1 400 " },
        // No route for either.
        .{ "OPTIONS * HTTP/1.1\r\nHost: localhost\r\n\r\n", "HTTP/1.1 404 " },
        .{ "CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n", "HTTP/1.1 404 " },
        .{ "CONNECT example.com:443 HTTP/1.1\r\n\r\n", "HTTP/1.1 400 " },
    };
    for (cases) |case| {
        const head, const expected = case;
        const status = try statusLineFor(head, &buf);
        std.testing.expectStringStartsWith(status, expected) catch |err| {
            std.debug.print("request: {s}\n", .{head});
            return err;
        };
    }
}

test "Server: a request-target in no form RFC 9112 3.2 allows is a 400" {
    var buf: [256]u8 = undefined;
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "OPTIONS *x HTTP/1.1\r\nHost: localhost\r\n\r\n", "HTTP/1.1 400 " },
        .{ "GET * HTTP/1.1\r\nHost: localhost\r\n\r\n", "HTTP/1.1 400 " },
        .{ "GET /#frag HTTP/1.1\r\nHost: localhost\r\n\r\n", "HTTP/1.1 400 " },
        .{ "GET /?q=1#frag HTTP/1.1\r\nHost: localhost\r\n\r\n", "HTTP/1.1 400 " },
        .{ "CONNECT / HTTP/1.1\r\nHost: localhost\r\n\r\n", "HTTP/1.1 400 " },
        .{ "CONNECT example.com HTTP/1.1\r\nHost: example.com\r\n\r\n", "HTTP/1.1 400 " },
        .{ "CONNECT example.com: HTTP/1.1\r\nHost: example.com\r\n\r\n", "HTTP/1.1 400 " },
        .{ "CONNECT [::1] HTTP/1.1\r\nHost: [::1]\r\n\r\n", "HTTP/1.1 400 " },
        // No route for it.
        .{ "CONNECT [::1]:443 HTTP/1.1\r\nHost: [::1]:443\r\n\r\n", "HTTP/1.1 404 " },
    };
    for (cases) |case| {
        const head, const expected = case;
        const status = try statusLineFor(head, &buf);
        std.testing.expectStringStartsWith(status, expected) catch |err| {
            std.debug.print("request: {s}\n", .{head});
            return err;
        };
    }
}

test "Server: a transfer coding other than a lone chunked is a 501" {
    var buf: [256]u8 = undefined;
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "Transfer-Encoding: chunked\r\n", "HTTP/1.1 200 " },
        .{ "Transfer-Encoding: Chunked\r\n", "HTTP/1.1 200 " },
        .{ "Transfer-Encoding: gzip, chunked\r\n", "HTTP/1.1 501 " },
        .{ "Transfer-Encoding: identity, chunked\r\n", "HTTP/1.1 501 " },
        .{ "Transfer-Encoding: gzip\r\nTransfer-Encoding: chunked\r\n", "HTTP/1.1 501 " },
        // llhttp rejects chunked applied twice before the value is complete.
        .{ "Transfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n", "HTTP/1.1 400 " },
    };
    for (cases) |case| {
        const te, const expected = case;
        var raw_buf: [256]u8 = undefined;
        const raw = try std.fmt.bufPrint(&raw_buf, "GET / HTTP/1.1\r\nHost: localhost\r\n{s}\r\n0\r\n\r\n", .{te});
        const status = try statusLineFor(raw, &buf);
        std.testing.expectStringStartsWith(status, expected) catch |err| {
            std.debug.print("request: {s}\n", .{raw});
            return err;
        };
    }
}

test "Server: an absolute-form target is routed by its path, and its authority is the Host" {
    var server = dusty.Server(void).init(std.testing.allocator, std.testing.io, .{ .listeners = loopback }, {});
    defer server.deinit();
    const Echo = struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            try res.print(.text, "{s} q={s} {s}", .{ req.url, req.query.get("q") orelse "-", req.headers.get("Host").? });
        }
    };
    server.router.get("/", Echo.handle);
    server.router.get("/a/:id", Echo.handle);

    try expectPipelinedResponses(&server, "GET http://example.com/a/1?q=x HTTP/1.1\r\nHost: localhost\r\n\r\n" ++
        "GET https://example.com:8443?q=y HTTP/1.1\r\nHost: localhost\r\n\r\n" ++
        "GET http://example.com HTTP/1.0\r\n\r\n", &.{
        "/a/1?q=x q=x example.com",
        "/?q=y q=y example.com:8443",
        "/ q=- example.com",
    });
}

test "Server: a response written without reading the body does not wait for one held back by Expect" {
    // No POST route, so the 405 is written by nothing that reads the body,
    // and the peer never sends it: it is waiting for 100 Continue.
    var buf: [256]u8 = undefined;
    const status = try statusLineFor("POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 10\r\nExpect: 100-continue\r\n\r\n", &buf);
    try std.testing.expectStringStartsWith(status, "HTTP/1.1 405 ");
}

test "Server: a body sent without waiting for 100 Continue is drained and the connection kept" {
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback }, {});
    defer server.deinit();

    server.router.post("/ignore", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            _ = req;
            res.body = "first";
        }
    }.handle);

    server.router.get("/ping", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            _ = req;
            res.body = "second";
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.listening.wait(io);

    const stream = try server.listeners[0].address.ip.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    defer stream.shutdown(io, .both) catch {};

    var write_buf: [1024]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    const w = &writer.interface;

    var read_buf: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    const r = &reader.interface;

    // Expect, and the body right behind it: the peer is not waiting.
    const body = "this body is ignored";
    try w.print("POST /ignore HTTP/1.1\r\nHost: localhost\r\nContent-Length: {d}\r\nExpect: 100-continue\r\n\r\n{s}", .{ body.len, body });
    try w.flush();

    var status1: [64]u8 = undefined;
    var body1: [32]u8 = undefined;
    const resp1 = try readResponse(r, &status1, &body1);
    try std.testing.expect(std.mem.indexOf(u8, resp1.status, "200") != null);
    try std.testing.expectEqualStrings("first", resp1.body);

    try w.writeAll("GET /ping HTTP/1.1\r\nHost: localhost\r\n\r\n");
    try w.flush();

    var status2: [64]u8 = undefined;
    var body2: [32]u8 = undefined;
    const resp2 = try readResponse(r, &status2, &body2);
    try std.testing.expect(std.mem.indexOf(u8, resp2.status, "200") != null);
    try std.testing.expectEqualStrings("second", resp2.body);
}

test "Server: HEAD is answered by the GET route with no body" {
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback }, {});
    defer server.deinit();

    server.router.get("/thing", struct {
        fn handle(_: *dusty.Request, res: *dusty.Response) !void {
            res.content_type = .text;
            res.body = "0123456789";
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    var client_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void), _io: std.Io) !void {
            try s.listening.wait(_io);
            const stream = try s.listeners[0].address.ip.connect(_io, .{ .mode = .stream });
            defer stream.close(_io);
            defer stream.shutdown(_io, .both) catch {};

            var write_buf: [1024]u8 = undefined;
            var writer = stream.writer(_io, &write_buf);
            var conn_buf: [1024]u8 = undefined;
            var reader = stream.reader(_io, &conn_buf);

            try writer.interface.writeAll("HEAD /thing HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
            try writer.interface.flush();

            var rest: [2048]u8 = undefined;
            var sink: std.Io.Writer = .fixed(&rest);
            _ = reader.interface.streamRemaining(&sink) catch {};
            const got = sink.buffered();

            try std.testing.expect(std.mem.indexOf(u8, got, "HTTP/1.1 200") != null);
            // The length a GET would have reported...
            try std.testing.expect(std.mem.indexOf(u8, got, "Content-Length: 10") != null);
            // ...and none of those bytes.
            try std.testing.expect(std.mem.indexOf(u8, got, "0123456789") == null);
            try std.testing.expect(std.mem.endsWith(u8, got, "\r\n\r\n"));
        }
    }.run, .{ &server, io });

    try client_future.await(io);
}

test "Server: graceful shutdown waits for a connection that finishes in time" {
    const io = std.testing.io;

    const sync = struct {
        var started: std.Io.Event = .unset;
        var finished: bool = false;
    };
    sync.started = .unset;
    sync.finished = false;

    // Comfortably longer than the handler, so the drain has no reason to
    // give up on it.
    var server = dusty.Server(void).init(std.testing.allocator, io, .{
        .listeners = loopback,
        .timeout = .{ .shutdown = .fromMilliseconds(5000) },
    }, {});
    defer server.deinit();

    server.router.get("/slow", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            sync.started.set(req.io);
            try req.io.sleep(.fromMilliseconds(200), .awake);
            sync.finished = true;
            res.body = "slow";
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.listening.wait(io);

    const stream = try server.listeners[0].address.ip.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    defer stream.shutdown(io, .both) catch {};

    var write_buf: [1024]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    try writer.interface.writeAll("GET /slow HTTP/1.1\r\nHost: localhost\r\n\r\n");
    try writer.interface.flush();

    try sync.started.wait(io);

    const start = std.Io.Timestamp.now(io, .awake);
    try std.testing.expectError(error.Canceled, server_future.cancel(io));
    const elapsed_ns = std.Io.Timestamp.now(io, .awake).nanoseconds - start.nanoseconds;

    // Waited for the handler rather than abandoning it, and stopped as soon
    // as it was done rather than sitting out the rest of the budget.
    try std.testing.expect(sync.finished);
    try std.testing.expect(elapsed_ns >= 100 * std.time.ns_per_ms);
    try std.testing.expect(elapsed_ns < 2000 * std.time.ns_per_ms);
}
/// Leaves one connection idle after a request and one that never sent any,
/// shuts the server down with a budget long enough that waiting it out would
/// be unmistakable, and checks that both were closed at once.
fn expectIdleConnectionsClosedOnShutdown(timeout: dusty.ServerConfig.Timeout) !void {
    const io = std.testing.io;

    var config: dusty.ServerConfig = .{ .listeners = loopback, .timeout = timeout };
    config.timeout.shutdown = .fromMilliseconds(5000);
    var server = dusty.Server(void).init(std.testing.allocator, io, config, {});
    defer server.deinit();

    server.router.get("/", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            _ = req;
            res.body = "OK";
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.listening.wait(io);

    // One connection idle after a request, one that never sent any.
    const used = try server.listeners[0].address.ip.connect(io, .{ .mode = .stream });
    defer used.close(io);
    const fresh = try server.listeners[0].address.ip.connect(io, .{ .mode = .stream });
    defer fresh.close(io);

    var write_buf: [256]u8 = undefined;
    var writer = used.writer(io, &write_buf);
    try writer.interface.writeAll("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n");
    try writer.interface.flush();

    var read_buf: [1024]u8 = undefined;
    var reader = used.reader(io, &read_buf);
    var status: [64]u8 = undefined;
    var body: [16]u8 = undefined;
    const resp = try readResponse(&reader.interface, &status, &body);
    try std.testing.expectEqualStrings("OK", resp.body);

    const start = std.Io.Timestamp.now(io, .awake);
    try std.testing.expectError(error.Canceled, server_future.cancel(io));
    const elapsed_ns = std.Io.Timestamp.now(io, .awake).nanoseconds - start.nanoseconds;
    try std.testing.expect(elapsed_ns < 1000 * std.time.ns_per_ms);

    // Both were closed by the server, not abandoned to the cancel.
    try std.testing.expectError(error.EndOfStream, reader.interface.fillMore());
    var fresh_buf: [64]u8 = undefined;
    var fresh_reader = fresh.reader(io, &fresh_buf);
    try std.testing.expectError(error.EndOfStream, fresh_reader.interface.fillMore());
}

test "Server: a request arriving during the shutdown drain is refused, not served" {
    const io = std.testing.io;

    const sync = struct {
        var started: std.Io.Event = .unset;
        var release: std.Io.Event = .unset;
    };
    sync.started = .unset;
    sync.release = .unset;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{
        .listeners = loopback,
        .timeout = .{ .shutdown = .fromMilliseconds(5000) },
    }, {});
    defer server.deinit();

    // Holds the drain open until the test lets it go.
    server.router.get("/slow", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            sync.started.set(req.io);
            try sync.release.wait(req.io);
            res.body = "slow";
        }
    }.handle);
    server.router.get("/", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            _ = req;
            res.body = "OK";
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        // Spelled out so the future can be named below.
        fn run(s: *dusty.Server(void)) anyerror!void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.listening.wait(io);

    const slow = try server.listeners[0].address.ip.connect(io, .{ .mode = .stream });
    defer slow.close(io);
    var slow_write_buf: [256]u8 = undefined;
    var slow_writer = slow.writer(io, &slow_write_buf);
    try slow_writer.interface.writeAll("GET /slow HTTP/1.1\r\nHost: localhost\r\n\r\n");
    try slow_writer.interface.flush();
    try sync.started.wait(io);

    // Idle by the time the drain starts. Its first request is answered
    // before the shutdown, so the server has accepted it and its handler is
    // waiting for the next one; connecting alone would leave it racing the
    // shutdown in the accept queue.
    const idle = try server.listeners[0].address.ip.connect(io, .{ .mode = .stream });
    defer idle.close(io);
    var write_buf: [256]u8 = undefined;
    var writer = idle.writer(io, &write_buf);
    var read_buf: [1024]u8 = undefined;
    var reader = idle.reader(io, &read_buf);
    var status: [64]u8 = undefined;
    var body: [16]u8 = undefined;
    try writer.interface.writeAll("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n");
    try writer.interface.flush();
    const first = try readResponse(&reader.interface, &status, &body);
    try std.testing.expectEqualStrings("OK", first.body);

    // The drain blocks on the slow handler, so it runs on a task of its own.
    var shutdown_future = try io.concurrent(struct {
        fn run(f: *std.Io.Future(anyerror!void), _io: std.Io) !void {
            try std.testing.expectError(error.Canceled, f.cancel(_io));
        }
    }.run, .{ &server_future, io });
    defer shutdown_future.cancel(io) catch {};
    while (!server.busy.load(.acquire).draining) {
        try io.sleep(.fromMilliseconds(1), .awake);
    }

    try writer.interface.writeAll("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n");
    try writer.interface.flush();
    const resp = try readResponse(&reader.interface, &status, &body);
    try std.testing.expectStringStartsWith(resp.status, "HTTP/1.1 503 ");
    try std.testing.expectError(error.EndOfStream, reader.interface.fillMore());

    sync.release.set(io);
    try shutdown_future.await(io);
}

test "Server: graceful shutdown closes idle connections without waiting out the budget" {
    try expectIdleConnectionsClosedOnShutdown(.{});
}

test "Server: graceful shutdown closes idle connections with no deadlines configured" {
    try expectIdleConnectionsClosedOnShutdown(.{ .request = null, .keepalive = null });
}

test "Server: request resolves the client through a trusted proxy" {
    const io = std.testing.io;

    const App = struct {
        seen: [2]?std.Io.net.IpAddress = @splat(null),
        count: usize = 0,
    };
    var app: App = .{};

    var server = dusty.Server(App).init(std.testing.allocator, io, .{ .listeners = loopback, .trusted_proxy_hops = 1 }, &app);
    defer server.deinit();

    server.router.get("/whoami", struct {
        fn handle(c: *App, req: *dusty.Request, res: *dusty.Response) !void {
            if (c.count < c.seen.len) c.seen[c.count] = req.remote_address;
            c.count += 1;
            res.body = "OK\n";
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(App)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    var client_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(App), _io: std.Io) !void {
            try s.listening.wait(_io);

            const stream = try s.listeners[0].address.ip.connect(_io, .{ .mode = .stream });
            defer stream.close(_io);
            defer stream.shutdown(_io, .both) catch {};

            var write_buf: [1024]u8 = undefined;
            var writer = stream.writer(_io, &write_buf);
            var conn_buf: [1024]u8 = undefined;
            var reader = stream.reader(_io, &conn_buf);

            // Two requests on one connection. The first has no forwarding
            // chain and therefore falls back to the peer. The second must be
            // resolved afresh rather than inheriting the first request's
            // address through the keepalive reset.
            try writer.interface.writeAll("GET /whoami HTTP/1.1\r\nHost: localhost\r\n\r\n");
            try writer.interface.flush();
            try readOneResponse(&reader.interface);

            try writer.interface.writeAll("GET /whoami HTTP/1.1\r\nHost: localhost\r\nX-Forwarded-For: 192.0.2.25\r\nConnection: close\r\n\r\n");
            try writer.interface.flush();
            var rest: [2048]u8 = undefined;
            var sink: std.Io.Writer = .fixed(&rest);
            _ = reader.interface.streamRemaining(&sink) catch {};
            try std.testing.expect(std.mem.indexOf(u8, sink.buffered(), "HTTP/1.1 200") != null);
        }

        fn readOneResponse(r: *std.Io.Reader) !void {
            var content_length: usize = 0;
            while (true) {
                const line = std.mem.trimEnd(u8, try r.takeDelimiterExclusive('\n'), "\r");
                if (line.len == 0) break;
                const prefix = "Content-Length: ";
                if (std.ascii.startsWithIgnoreCase(line, prefix)) {
                    content_length = try std.fmt.parseInt(usize, line[prefix.len..], 10);
                }
            }
            _ = try r.take(content_length);
        }
    }.run, .{ &server, io });

    try client_future.await(io);

    try std.testing.expectEqual(@as(usize, 2), app.count);
    const peer = app.seen[0] orelse return error.HandlerNeverRan;
    try std.testing.expect(peer == .ip4);
    try std.testing.expectEqual([4]u8{ 127, 0, 0, 1 }, peer.ip4.bytes);
    try std.testing.expect(peer.ip4.port != 0);

    const forwarded = app.seen[1] orelse return error.HandlerNeverRan;
    try std.testing.expect(forwarded == .ip4);
    try std.testing.expectEqual([4]u8{ 192, 0, 2, 25 }, forwarded.ip4.bytes);
    try std.testing.expectEqual(@as(u16, 0), forwarded.ip4.port);
}

test "Server: client_auth with ca .none is rejected by run" {
    if (!@import("build_options").use_tls) return error.SkipZigTest;
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{
        .listeners = &.{.{
            .address = loopback_addr,
            .tls = .{
                .certificate = .{ .file = .{ .cert_path = "examples/certs/cert.pem", .key_path = "examples/certs/key.pem" } },
                .client_auth = .{ .ca = .none },
            },
        }},
    }, {});
    defer server.deinit();

    try std.testing.expectError(error.NoCertificateAuthority, server.run());
}

test "Server: run serves every listener and tells the handler which one" {
    const io = std.testing.io;

    const listeners = [_]dusty.Listener{
        .{ .address = loopback_addr },
        .{ .address = loopback_addr },
    };
    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = &listeners }, {});
    defer server.deinit();

    const Handler = struct {
        var first: *const dusty.Listener = undefined;
        var second: *const dusty.Listener = undefined;

        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            try std.testing.expect(!req.secure);
            if (req.listener.config == first) {
                res.body = "first";
            } else {
                try std.testing.expect(req.listener.config == second);
                res.body = "second";
            }
        }
    };
    Handler.first = &listeners[0];
    Handler.second = &listeners[1];
    server.router.get("/", Handler.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.listening.wait(io);
    try std.testing.expectEqual(2, server.listeners.len);
    try std.testing.expect(server.listeners[0].address.ip.getPort() != server.listeners[1].address.ip.getPort());

    for (server.listeners, [_][]const u8{ "first", "second" }) |l, expected| {
        const stream = try l.address.ip.connect(io, .{ .mode = .stream });
        defer stream.close(io);
        defer stream.shutdown(io, .both) catch {};

        var write_buf: [256]u8 = undefined;
        var writer = stream.writer(io, &write_buf);
        try writer.interface.writeAll("GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
        try writer.interface.flush();

        var read_buf: [1024]u8 = undefined;
        var reader = stream.reader(io, &read_buf);
        var status: [64]u8 = undefined;
        var body: [16]u8 = undefined;
        const resp = try readResponse(&reader.interface, &status, &body);
        try std.testing.expectStringStartsWith(resp.status, "HTTP/1.1 200 ");
        try std.testing.expectEqualStrings(expected, resp.body);
    }

    try std.testing.expectError(error.Canceled, server_future.cancel(io));
    try std.testing.expectEqual(0, server.listeners.len);
}

test "Server: a listener that fails to open releases the ones opened before it" {
    if (!@import("build_options").use_tls) return error.SkipZigTest;
    const io = std.testing.io;

    // A fixed port, so the second attempt to bind it below proves the first
    // listener's socket was closed when the second listener failed.
    var probe = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{ .reuse_address = true });
    const addr: dusty.Address = .{ .ip = probe.socket.address };
    probe.deinit(io);

    var server = dusty.Server(void).init(std.testing.allocator, io, .{
        .listeners = &.{
            .{ .address = addr },
            .{
                .address = loopback_addr,
                .tls = .{ .certificate = .{ .file = .{ .cert_path = "examples/certs/missing.pem", .key_path = "examples/certs/key.pem" } } },
            },
        },
    }, {});
    defer server.deinit();

    try std.testing.expectError(error.FileNotFound, server.run());

    var again = try addr.ip.listen(io, .{ .reuse_address = true });
    again.deinit(io);
}

test "Server: a listener with tls set is refused when TLS is compiled out" {
    if (@import("build_options").use_tls) return error.SkipZigTest;
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{
        .listeners = &.{.{
            .address = loopback_addr,
            .tls = .{ .certificate = .{ .file = .{ .cert_path = "examples/certs/cert.pem", .key_path = "examples/certs/key.pem" } } },
        }},
    }, {});
    defer server.deinit();

    try std.testing.expectError(error.TlsNotConfigured, server.run());
}

test "Server: graceful shutdown waits for a request in flight on a later listener" {
    const io = std.testing.io;

    const sync = struct {
        var started: std.Io.Event = .unset;
        var finished: bool = false;
    };
    sync.started = .unset;
    sync.finished = false;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{
        .listeners = &.{ .{ .address = loopback_addr }, .{ .address = loopback_addr } },
        .timeout = .{ .shutdown = .fromMilliseconds(5000) },
    }, {});
    defer server.deinit();

    server.router.get("/slow", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            sync.started.set(req.io);
            try req.io.sleep(.fromMilliseconds(200), .awake);
            sync.finished = true;
            res.body = "slow";
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.listening.wait(io);

    const stream = try server.listeners[1].address.ip.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    defer stream.shutdown(io, .both) catch {};

    var write_buf: [256]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    try writer.interface.writeAll("GET /slow HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
    try writer.interface.flush();

    try sync.started.wait(io);
    try std.testing.expectError(error.Canceled, server_future.cancel(io));
    try std.testing.expect(sync.finished);

    var read_buf: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    var status: [64]u8 = undefined;
    var body: [16]u8 = undefined;
    const resp = try readResponse(&reader.interface, &status, &body);
    try std.testing.expectStringStartsWith(resp.status, "HTTP/1.1 200 ");
    try std.testing.expectEqualStrings("slow", resp.body);
}

test "Server: a request head too large for the buffer gets 431, not a panic" {
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback }, {});
    defer server.deinit();

    server.router.get("/", struct {
        fn handle(_: *dusty.Request, res: *dusty.Response) !void {
            res.body = "OK";
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            s.run() catch |err| {
                if (err != error.Canceled) return err;
            };
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    var client_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void), _io: std.Io) !void {
            try s.listening.wait(_io);

            const stream = try s.listeners[0].address.ip.connect(_io, .{ .mode = .stream });
            defer stream.close(_io);

            // Comfortably past the default buffer_size,
            // in one header so max_header_count is not what rejects it. The
            // server answers and hangs up part way through, without reading
            // the rest, so these writes are allowed to fail; what is asserted
            // is the response.
            var write_buf: [1024]u8 = undefined;
            var writer = stream.writer(_io, &write_buf);
            writer.interface.writeAll("GET / HTTP/1.1\r\nHost: a\r\nX-Big: ") catch {};
            writer.interface.splatByteAll('A', 20000) catch {};
            writer.interface.writeAll("\r\n\r\n") catch {};
            writer.interface.flush() catch {};

            var read_buf: [1024]u8 = undefined;
            var reader = stream.reader(_io, &read_buf);
            const status_line = try reader.interface.takeDelimiterExclusive('\n');
            try std.testing.expectEqualStrings(
                "HTTP/1.1 431 Request Header Fields Too Large\r",
                status_line,
            );
            // The server hangs up with a FIN, not a reset, although it
            // never read the whole head: the rest of the answer arrives
            // and the end of it is clean.
            _ = try reader.interface.discardRemaining();
        }
    }.run, .{ &server, io });

    try client_future.await(io);
}

test "Server: a peer that will not hang up after a 431 is hung up on anyway" {
    const io = std.testing.io;

    // No request deadline, so the drain's own is what ends it.
    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback, .timeout = .{ .request = null } }, {});
    defer server.deinit();

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            s.run() catch |err| {
                if (err != error.Canceled) return err;
            };
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    var client_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void), _io: std.Io) !void {
            try s.listening.wait(_io);

            const stream = try s.listeners[0].address.ip.connect(_io, .{ .mode = .stream });
            defer stream.close(_io);

            var write_buf: [1024]u8 = undefined;
            var writer = stream.writer(_io, &write_buf);
            writer.interface.writeAll("GET / HTTP/1.1\r\nHost: a\r\nX-Big: ") catch {};
            writer.interface.splatByteAll('A', 20000) catch {};
            writer.interface.writeAll("\r\n\r\n") catch {};
            writer.interface.flush() catch {};

            var read_buf: [1024]u8 = undefined;
            var reader = stream.reader(_io, &read_buf);
            const status_line = try reader.interface.takeDelimiterExclusive('\n');
            try std.testing.expectEqualStrings(
                "HTTP/1.1 431 Request Header Fields Too Large\r",
                status_line,
            );
            // The server's half-close is the end of what it sends.
            _ = try reader.interface.discardRemaining();
            // Keep the connection open and keep sending: a write is taken
            // while the server is still draining, and refused once the
            // drain deadline has passed and the server has closed.
            var probes: usize = 0;
            while (probes < 100) : (probes += 1) {
                try _io.sleep(.fromMilliseconds(50), .awake);
                writer.interface.writeByte('B') catch break;
                writer.interface.flush() catch break;
            }
            try std.testing.expect(probes < 100);
        }
    }.run, .{ &server, io });

    try client_future.await(io);
}

test "Server: a head that just fits is still served" {
    const io = std.testing.io;

    // 8 KB of header against the 16 KB default: comfortably under, so the
    // guard must not fire early.
    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback }, {});
    defer server.deinit();

    server.router.get("/", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            res.body = req.headers.get("X-Big") orelse "missing";
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            s.run() catch |err| {
                if (err != error.Canceled) return err;
            };
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    var client_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void), _io: std.Io) !void {
            try s.listening.wait(_io);

            const stream = try s.listeners[0].address.ip.connect(_io, .{ .mode = .stream });
            defer stream.close(_io);

            var write_buf: [1024]u8 = undefined;
            var writer = stream.writer(_io, &write_buf);
            try writer.interface.writeAll("GET / HTTP/1.1\r\nHost: a\r\nX-Big: ");
            try writer.interface.splatByteAll('A', 8192);
            try writer.interface.writeAll("\r\n\r\n");
            try writer.interface.flush();

            var read_buf: [1024]u8 = undefined;
            var reader = stream.reader(_io, &read_buf);
            const status_line = try reader.interface.takeDelimiterExclusive('\n');
            try std.testing.expectEqualStrings("HTTP/1.1 200 OK\r", status_line);
        }
    }.run, .{ &server, io });

    try client_future.await(io);
}

/// What the handler saw, so a test can tell a head that was accepted from
/// one that was accepted and then could not read its body.
const HeadBoundaryApp = struct {
    body: [16]u8 = undefined,
    body_len: usize = 0,

    pub fn handle(app: *HeadBoundaryApp, req: *dusty.Request, res: *dusty.Response) !void {
        const b = (try req.body()) orelse "";
        app.body_len = @min(b.len, app.body.len);
        @memcpy(app.body[0..app.body_len], b[0..app.body_len]);
        res.body = "OK";
    }
};

/// Sends a request whose head is exactly `head_len` bytes -- a header value
/// padded so the terminating CRLFCRLF lands on the byte asked for -- with a
/// body behind it, and checks the status line that comes back.
///
/// The body is the point. What the head does not use of the read buffer is
/// all the body reader gets, so a head that parses but leaves nothing behind
/// it fails only once something tries to read one.
fn expectStatusForHeadOfLength(
    head_len: usize,
    expected_status: []const u8,
    expected_body: ?[]const u8,
) !void {
    const io = std.testing.io;
    const S = dusty.Server(HeadBoundaryApp);

    var app: HeadBoundaryApp = .{};
    var server = S.init(std.testing.allocator, io, .{ .listeners = loopback }, &app);
    defer server.deinit();
    server.router.post("/", HeadBoundaryApp.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *S) !void {
            s.run() catch |err| {
                if (err != error.Canceled) return err;
            };
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    var client_future = try io.concurrent(struct {
        fn run(s: *S, len: usize, want: []const u8, _io: std.Io) !void {
            try s.listening.wait(_io);
            const stream = try s.listeners[0].address.ip.connect(_io, .{ .mode = .stream });
            defer stream.close(_io);

            const prefix = "POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\nX-Pad: ";
            const suffix = "\r\n\r\n";
            std.debug.assert(len >= prefix.len + suffix.len);

            // A rejected head is answered part way through and the rest of it
            // never read, so these writes are allowed to fail.
            var write_buf: [1024]u8 = undefined;
            var writer = stream.writer(_io, &write_buf);
            writer.interface.writeAll(prefix) catch {};
            writer.interface.splatByteAll('A', len - prefix.len - suffix.len) catch {};
            writer.interface.writeAll(suffix) catch {};
            writer.interface.writeAll("hello") catch {};
            writer.interface.flush() catch {};

            var read_buf: [1024]u8 = undefined;
            var reader = stream.reader(_io, &read_buf);
            const status_line = try reader.interface.takeDelimiterExclusive('\n');
            try std.testing.expectEqualStrings(want, status_line);
        }
    }.run, .{ &server, head_len, expected_status, io });

    try client_future.await(io);

    if (expected_body) |want| {
        try std.testing.expectEqualStrings(want, app.body[0..app.body_len]);
    }
}

// The read buffer is buffer_size, and the head is accepted exactly when it
// leaves body_read_reserve of it for the body reader that inherits the rest.
const head_buffer_len = 16384 - @sizeOf(@import("server/request_buffers.zig").RequestBuffers);
const head_limit = head_buffer_len - 1024;

test "Server: a head of exactly the limit is served, body and all" {
    try expectStatusForHeadOfLength(head_limit, "HTTP/1.1 200 OK\r", "hello");
}

test "Server: a head one byte over the limit gets 431" {
    try expectStatusForHeadOfLength(head_limit + 1, "HTTP/1.1 431 Request Header Fields Too Large\r", null);
}

test "Server: a head ending exactly at the buffer end gets 431, not a panic" {
    // The head parses cleanly and consumes the reserve with it, so nothing
    // during parsing objects -- the body reader is left a zero-length buffer
    // and panics on the first fill.
    try expectStatusForHeadOfLength(head_buffer_len, "HTTP/1.1 431 Request Header Fields Too Large\r", null);
}

/// Counts how many handlers are in flight at once, so a test can see whether
/// the cap held.
const ConcurrencyApp = struct {
    active: std.atomic.Value(u32) = .init(0),
    peak: std.atomic.Value(u32) = .init(0),
    served: std.atomic.Value(u32) = .init(0),

    pub fn handle(app: *ConcurrencyApp, req: *dusty.Request, res: *dusty.Response) !void {
        const now = app.active.fetchAdd(1, .acq_rel) + 1;
        _ = app.peak.fetchMax(now, .acq_rel);
        // Long enough that the others are all waiting, so the cap is what
        // limits overlap rather than the handlers being too brief to overlap.
        try req.io.sleep(.fromMilliseconds(30), .awake);
        _ = app.active.fetchSub(1, .acq_rel);
        _ = app.served.fetchAdd(1, .acq_rel);
        res.body = "OK";
    }
};

test "Server: max_connections caps overlap without dropping anyone" {
    const io = std.testing.io;
    const S = dusty.Server(ConcurrencyApp);
    const clients = 8;
    const cap = 2;

    var app: ConcurrencyApp = .{};
    var server = S.init(std.testing.allocator, io, .{ .listeners = loopback, .max_connections = cap }, &app);
    defer server.deinit();
    server.router.get("/", ConcurrencyApp.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *S) !void {
            s.run() catch |err| {
                if (err != error.Canceled) return err;
            };
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.listening.wait(io);

    const One = struct {
        fn run(s: *S, _io: std.Io) !void {
            const stream = try s.listeners[0].address.ip.connect(_io, .{ .mode = .stream });
            // Closing is what frees the slot.
            defer stream.close(_io);

            var write_buf: [256]u8 = undefined;
            var writer = stream.writer(_io, &write_buf);
            try writer.interface.writeAll("GET / HTTP/1.1\r\nHost: a\r\n\r\n");
            try writer.interface.flush();

            var read_buf: [256]u8 = undefined;
            var reader = stream.reader(_io, &read_buf);
            const status_line = try reader.interface.takeDelimiterExclusive('\n');
            try std.testing.expectEqualStrings("HTTP/1.1 200 OK\r", status_line);
        }
    };

    const Fut = @TypeOf(try io.concurrent(One.run, .{ &server, io }));
    var futures: [clients]Fut = undefined;
    for (&futures) |*f| f.* = try io.concurrent(One.run, .{ &server, io });
    var first_err: ?anyerror = null;
    for (&futures) |*f| f.await(io) catch |err| {
        if (first_err == null) first_err = err;
    };
    if (first_err) |err| return err;

    try std.testing.expectEqual(@as(u32, clients), app.served.load(.acquire));
    // Equality rather than <=, so this cannot pass by nothing overlapping.
    try std.testing.expectEqual(@as(u32, cap), app.peak.load(.acquire));
}

test "Server: a slot freed on one listener reaches a connection waiting on another" {
    const io = std.testing.io;
    const listeners = [_]dusty.Listener{
        .{ .address = loopback_addr },
        .{ .address = loopback_addr },
    };
    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = &listeners, .max_connections = 1 }, {});
    defer server.deinit();
    server.router.get("/", struct {
        fn handle(_: *dusty.Request, res: *dusty.Response) !void {
            res.body = "OK";
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            s.run() catch |err| {
                if (err != error.Canceled) return err;
            };
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.listening.wait(io);

    const Get = struct {
        fn run(address: dusty.Address, _io: std.Io, served: *std.atomic.Value(bool), hold: ?*std.Io.Event) !void {
            const stream = try address.ip.connect(_io, .{ .mode = .stream });
            defer stream.close(_io);

            var write_buf: [256]u8 = undefined;
            var writer = stream.writer(_io, &write_buf);
            try writer.interface.writeAll("GET / HTTP/1.1\r\nHost: a\r\n\r\n");
            try writer.interface.flush();

            var read_buf: [256]u8 = undefined;
            var reader = stream.reader(_io, &read_buf);
            const status_line = try reader.interface.takeDelimiterExclusive('\n');
            try std.testing.expectEqualStrings("HTTP/1.1 200 OK\r", status_line);
            served.store(true, .release);

            if (hold) |event| try event.wait(_io);
        }
    };

    // The first connection takes the only slot and keeps it, so the first
    // listener's accept loop goes to wait for one.
    var first_served: std.atomic.Value(bool) = .init(false);
    var release_first: std.Io.Event = .unset;
    var first = try io.concurrent(Get.run, .{ server.listeners[0].address, io, &first_served, &release_first });
    defer first.cancel(io) catch {};
    while (!first_served.load(.acquire)) try io.sleep(.fromMilliseconds(10), .awake);
    try io.sleep(.fromMilliseconds(100), .awake);

    // Accepted on the second listener, and held there until a slot frees.
    var second_served: std.atomic.Value(bool) = .init(false);
    var second = try io.concurrent(Get.run, .{ server.listeners[1].address, io, &second_served, null });
    defer second.cancel(io) catch {};
    try io.sleep(.fromMilliseconds(100), .awake);

    release_first.set(io);
    try first.await(io);

    var waited: usize = 0;
    while (!second_served.load(.acquire) and waited < 200) : (waited += 1) {
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try std.testing.expect(second_served.load(.acquire));
    try second.await(io);
}

test "Server: a max_connections of zero is refused by run" {
    const io = std.testing.io;
    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback, .max_connections = 0 }, {});
    defer server.deinit();
    try std.testing.expectError(error.NoConnectionsAllowed, server.run());
}

test "Server: a max_connections too large to count is refused by run" {
    const io = std.testing.io;
    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback, .max_connections = 1 << 24 }, {});
    defer server.deinit();
    try std.testing.expectError(error.TooManyConnectionsAllowed, server.run());
}

test "Server: more than 255 acceptors in total are refused by run" {
    const io = std.testing.io;
    const listeners = [_]dusty.Listener{
        .{ .address = .{ .ip = .{ .ip4 = .loopback(0) } }, .acceptors = 200 },
        .{ .address = .{ .ip = .{ .ip4 = .loopback(0) } }, .acceptors = 56 },
    };
    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = &listeners }, {});
    defer server.deinit();
    try std.testing.expectError(error.TooManyAcceptors, server.run());
}

/// Sends `head` and then stops, holding the connection open, and reports how
/// long the server took to hang up on it. Returns null if the server answered
/// instead of hanging up.
fn millisUntilServerHangsUp(config: dusty.ServerConfig, head: []const u8) !?i64 {
    var cfg = config;
    cfg.listeners = loopback;
    const io = std.testing.io;
    const S = dusty.Server(void);

    var server = S.init(std.testing.allocator, io, cfg, {});
    defer server.deinit();
    server.router.get("/", struct {
        fn handle(_: *dusty.Request, res: *dusty.Response) !void {
            res.body = "OK";
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *S) !void {
            s.run() catch |err| {
                if (err != error.Canceled) return err;
            };
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.listening.wait(io);

    const stream = try server.listeners[0].address.ip.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    var write_buf: [256]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    try writer.interface.writeAll(head);
    try writer.interface.flush();

    const started = std.Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds;

    var read_buf: [256]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    var sink = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer sink.deinit();
    _ = reader.interface.streamRemaining(&sink.writer) catch {};

    if (sink.written().len != 0) return null;
    const ended = std.Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds;
    return @intCast(@divTrunc(ended - started, std.time.ns_per_ms));
}

test "Server: a stalled request head is cut off by timeout.request" {
    // A head that never terminates.
    const elapsed = try millisUntilServerHangsUp(
        .{ .timeout = .{ .request = .fromMilliseconds(150) } },
        "GET / HTTP/1.1\r\nHost: a\r\n",
    ) orelse return error.ServerAnsweredInstead;

    try std.testing.expect(elapsed >= 100);
    try std.testing.expect(elapsed < 3000);
}

test "Server: an idle keepalive connection is cut off by timeout.keepalive" {
    const io = std.testing.io;
    const S = dusty.Server(void);

    var server = S.init(std.testing.allocator, io, .{
        .listeners = loopback,
        .timeout = .{ .keepalive = .fromMilliseconds(150) },
    }, {});
    defer server.deinit();
    server.router.get("/", struct {
        fn handle(_: *dusty.Request, res: *dusty.Response) !void {
            res.body = "OK";
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *S) !void {
            s.run() catch |err| {
                if (err != error.Canceled) return err;
            };
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.listening.wait(io);

    const stream = try server.listeners[0].address.ip.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    var write_buf: [256]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    try writer.interface.writeAll("GET / HTTP/1.1\r\nHost: a\r\n\r\n");
    try writer.interface.flush();

    var read_buf: [256]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    const status_line = try reader.interface.takeDelimiterExclusive('\n');
    try std.testing.expectEqualStrings("HTTP/1.1 200 OK\r", status_line);

    const started = std.Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds;
    var sink = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer sink.deinit();
    _ = reader.interface.streamRemaining(&sink.writer) catch {};
    const elapsed = @divTrunc(std.Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds - started, std.time.ns_per_ms);

    try std.testing.expect(elapsed >= 100);
    try std.testing.expect(elapsed < 3000);
}
