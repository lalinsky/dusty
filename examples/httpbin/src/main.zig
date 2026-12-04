//! An httpbin-shaped server, used to exercise dusty against off-the-shelf
//! HTTP clients and to give the test suite something to talk to that is not
//! a third party service.
//!
//! The endpoints follow the behaviour documented at https://httpbin.org;
//! the responses are built here rather than copied, so they match in shape
//! rather than byte for byte.
const std = @import("std");
const zio = @import("zio");
const http = @import("dusty");

const Request = http.Request;
const Response = http.Response;

// Points `std.debug` and `std.log` at the same zio `Io` the server runs on, so
// a log line from a handler goes through the event loop rather than parking its
// executor on stderr. Disabled until https://github.com/lalinsky/zio/issues/661
// is fixed: on a backend with no native file writes (kqueue, epoll), a log line
// whose write reaches the thread pool deadlocks the process.
//
// pub const std_options_debug_io = zio.debug_io;

/// httpbin caps these so a stray URL cannot ask for unbounded work.
const max_bytes = 100 * 1024;
const max_stream_lines = 100;
const max_delay_seconds = 10;

const request_timeout: std.Io.Duration = .fromSeconds(max_delay_seconds + 20);
const keepalive_timeout: std.Io.Duration = .fromSeconds(60);

/// The app. It carries no state -- httpbin has none -- and exists so
/// the server can reach `notFound` and `uncaughtError`, which dusty only
/// looks for on an app type.
const App = struct {
    /// Answers a route that does not exist. The default is plain text,
    /// which would be the one response here that a JSON client cannot
    /// read.
    pub fn notFound(_: *App, _: *Request, res: *Response) !void {
        fail(res, .not_found, "Not Found");
    }

    /// Answers a handler that failed. Returns void, so there is nothing to
    /// report a failure of its own to -- `fail` has to be infallible.
    ///
    /// Also answers what the client got wrong, since the server is told not
    /// to, so those come back as JSON too.
    pub fn uncaughtError(_: *App, res: *Response, err: anyerror) void {
        if (res.failure) |f| return switch (f.status) {
            .payload_too_large => fail(res, f.status, "Content Too Large"),
            .unsupported_media_type => fail(res, f.status, "Unsupported Media Type"),
            else => fail(res, f.status, "Bad Request"),
        };
        // The name goes to the log rather than the response: it names an
        // internal failure, and the client can do nothing with it.
        std.log.err("unhandled error: {t}", .{err});
        fail(res, .internal_server_error, "Internal Server Error");
    }
};

/// Answers with an error in the same shape as every other response,
/// rather than the plain text the library falls back to.
///
/// Infallible, because the paths that need it -- `uncaughtError`, and
/// handlers that have already given up -- have nowhere to report a second
/// failure. Serializing loses only if the arena is exhausted, and the
/// plain-text fallback needs no allocation at all.
fn fail(res: *Response, status: http.Status, comptime message: []const u8) void {
    res.status = status;
    res.encode(.json, writeJson, .{ .@"error" = message, .status = @intFromEnum(status) }) catch {
        res.content_type = .text;
        res.body = message ++ "\n";
    };
}

/// Writes `value` as JSON with `std.json`, for `res.encode`. Null
/// optional fields are left out, as httpbin does.
fn writeJson(value: anytype, writer: *std.Io.Writer) !void {
    try std.json.Stringify.value(value, Description.options, writer);
}

/// An address without its port, which is the origin httpbin reports.
/// `IpAddress.format` always writes one, and std has no portless
/// formatter for IPv4.
const Origin = struct {
    address: std.Io.net.IpAddress,

    pub fn format(self: Origin, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self.address) {
            .ip4 => |a| try w.print("{d}.{d}.{d}.{d}", .{
                a.bytes[0], a.bytes[1], a.bytes[2], a.bytes[3],
            }),
            .ip6 => |a| try w.print("{f}", .{std.Io.net.Ip6Address.Unresolved{
                .bytes = a.bytes,
                .interface_name = null,
            }}),
        }
    }

    /// Without this it would serialize as the `IpAddress` union rather
    /// than as the string it prints. Raw, because the quotes are the only
    /// escaping an address can need.
    pub fn jsonStringify(self: Origin, jw: anytype) !void {
        try jw.beginWriteRaw();
        try jw.writer.print("\"{f}\"", .{self});
        jw.endWriteRaw();
    }
};

/// Headers as a JSON object. A name sent more than once becomes an array,
/// because an object can't hold the same key twice.
const HeadersJson = struct {
    headers: http.Headers,

    pub fn jsonStringify(self: HeadersJson, jw: anytype) !void {
        const all = self.headers.iterator();
        try jw.beginObject();
        for (all.keys, all.values, 0..) |name, value, i| {
            // Later copies are written with the first.
            if (hasName(all.keys[0..i], name)) continue;
            try jw.objectField(name);
            if (!hasName(all.keys[i + 1 ..], name)) {
                try jw.write(value);
                continue;
            }
            try jw.beginArray();
            for (all.keys[i..], all.values[i..]) |other, other_value| {
                if (std.ascii.eqlIgnoreCase(other, name)) try jw.write(other_value);
            }
            try jw.endArray();
        }
        try jw.endObject();
    }

    fn hasName(names: []const []const u8, name: []const u8) bool {
        for (names) |other| {
            if (std.ascii.eqlIgnoreCase(other, name)) return true;
        }
        return false;
    }
};

/// Query or form parameters as a JSON object.
const ParamsJson = struct {
    params: http.Params,

    pub fn jsonStringify(self: ParamsJson, jw: anytype) !void {
        try jw.beginObject();
        for (self.params.entries()) |entry| {
            try jw.objectField(entry.key);
            try jw.write(entry.value);
        }
        try jw.endObject();
    }
};

/// Cookies as a JSON object of name to value.
const CookiesJson = struct {
    cookies: http.Cookie,

    pub fn jsonStringify(self: CookiesJson, jw: anytype) !void {
        try jw.beginObject();
        var it = self.cookies.iterator();
        while (it.next()) |entry| {
            try jw.objectField(entry.name);
            try jw.write(entry.value);
        }
        try jw.endObject();
    }
};

/// httpbin reports an absolute URL, and clients parse it for the host, so
/// rebuild one from the Host header rather than echoing the path.
fn absoluteUrl(req: *Request, res: *Response) ![]const u8 {
    return std.fmt.allocPrint(res.arena, "http://{s}{s}", .{
        req.headers.get("Host") orelse "localhost",
        req.url,
    });
}

/// The shape httpbin answers with. The optional fields are left out
/// entirely when null, so `/get` carries no `data` and only `/anything`
/// reports a `method`; `json` is the exception, and is written as JSON
/// null whenever there was a body to parse.
const Description = struct {
    headers: HeadersJson,
    args: ParamsJson,
    url: []const u8,
    origin: Origin,
    method: ?[]const u8 = null,
    data: ?[]const u8 = null,
    form: ?ParamsJson = null,
    json: ?std.json.Value = null,
    files: ?struct {} = null,
    id: ?usize = null,

    const options: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
};

/// What varies between the endpoints that answer a description.
const Describe = struct {
    body: ?[]const u8 = null,
    with_method: bool = false,
    id: ?usize = null,
};

fn describe(req: *Request, res: *Response, opts: Describe) !Description {
    var desc: Description = .{
        .headers = .{ .headers = req.headers },
        .args = .{ .params = req.query },
        .url = try absoluteUrl(req, res),
        .origin = .{ .address = req.remote_address },
        .method = if (opts.with_method) req.method.name() else null,
        .id = opts.id,
    };
    if (opts.body) |data| {
        desc.data = data;
        desc.form = .{ .params = if (req.content_type == .form) (try req.formData()).* else .{} };
        // Present but null when the body was not JSON, which is what a
        // client checks to see whether its POST round-tripped.
        desc.json = parseJson(res.arena, req, data) orelse .null;
        desc.files = .{};
    }
    return desc;
}

fn parseJson(arena: std.mem.Allocator, req: *Request, data: []const u8) ?std.json.Value {
    if (req.content_type != .json) return null;
    const parsed = std.json.parseFromSlice(std.json.Value, arena, data, .{}) catch return null;
    return parsed.value;
}

fn handleIndex(_: *App, _: *Request, res: *Response) !void {
    res.content_type = .text;
    res.body =
        \\dusty httpbin
        \\
        \\  /get                 request, reflected as JSON
        \\  /post                same, for POST, including the body
        \\  /put                 same, for PUT
        \\  /patch               same, for PATCH
        \\  /delete              same, for DELETE
        \\  /anything            same, for any method, which it also reports
        \\  /headers             request headers
        \\  /ip                  origin address
        \\  /user-agent          User-Agent header
        \\  /status/:code        respond with the given status
        \\  /bytes/:n            n bytes, with a Content-Length
        \\  /stream/:n           n JSON lines, chunked
        \\  /stream-bytes/:n     n bytes, chunked
        \\  /sse/:n              n Server-Sent Events, chunked
        \\  /delay/:seconds      respond after a delay
        \\  /cookies             cookies sent by the client
        \\  /cookies/set         set cookies from the query string
        \\
    ;
}

fn handleGet(_: *App, req: *Request, res: *Response) !void {
    try res.encode(.json, writeJson, try describe(req, res, .{}));
}

/// Shared by the methods that carry a body: post, put, patch, delete.
fn handleWithBody(_: *App, req: *Request, res: *Response) !void {
    return sendDescription(req, res, false);
}

fn sendDescription(req: *Request, res: *Response, with_method: bool) !void {
    // Read the body first. Serialising as we go would leave a half written
    // object in the response buffer if this failed, and that fragment
    // would then be sent as the body of the 500.
    const data = (try req.body()) orelse "";
    const desc = describe(req, res, .{ .body = data, .with_method = with_method }) catch |err| switch (err) {
        // A body that does not parse is the client's mistake, not ours.
        error.InvalidForm => return fail(res, .bad_request, "Invalid form body"),
        else => |e| return e,
    };
    try res.encode(.json, writeJson, desc);
}

/// Answers whatever the request method was. Unlike the others this always
/// reports the full shape, including `method` and the body fields, so a
/// GET here still carries an empty `data`/`form`/`json`/`files`.
fn handleAnything(_: *App, req: *Request, res: *Response) !void {
    return sendDescription(req, res, true);
}

fn handleHeaders(_: *App, req: *Request, res: *Response) !void {
    try res.encode(.json, writeJson, .{ .headers = HeadersJson{ .headers = req.headers } });
}

fn handleIp(_: *App, req: *Request, res: *Response) !void {
    try res.encode(.json, writeJson, .{ .origin = Origin{ .address = req.remote_address } });
}

fn handleUserAgent(_: *App, req: *Request, res: *Response) !void {
    try res.encode(.json, writeJson, .{ .user_agent = req.headers.get("User-Agent") orelse "" });
}

fn handleStatus(_: *App, req: *Request, res: *Response) !void {
    const code = req.params.getInt(u16, "code") orelse
        return fail(res, .bad_request, "Invalid status code");
    res.status = http.Status.fromCode(code) catch
        return fail(res, .bad_request, "Unsupported status code");
}

/// Sized up front, so this takes the writer's identity path: the body is
/// streamed with the declared Content-Length and no chunk framing.
fn handleBytes(_: *App, req: *Request, res: *Response) !void {
    const n = @min(req.params.getInt(usize, "n") orelse
        return fail(res, .bad_request, "Invalid count"), max_bytes);

    var len_buf: [24]u8 = undefined;
    try res.header("Content-Length", try std.fmt.bufPrint(&len_buf, "{d}", .{n}));
    try res.header("Content-Type", "application/octet-stream");

    var buf: [4096]u8 = undefined;
    var body = try res.stream(&buf);
    try writeBytes(&body.interface, req, n);
    try body.end();
}

/// Same bytes, but no length up front, so this one is chunked.
fn handleStreamBytes(_: *App, req: *Request, res: *Response) !void {
    const n = @min(req.params.getInt(usize, "n") orelse
        return fail(res, .bad_request, "Invalid count"), max_bytes);
    try res.header("Content-Type", "application/octet-stream");

    var buf: [4096]u8 = undefined;
    var body = try res.stream(&buf);
    try writeBytes(&body.interface, req, n);
    try body.end();
}

fn writeBytes(w: *std.Io.Writer, req: *Request, n: usize) !void {
    // Deterministic only when asked, as httpbin does: a client uses ?seed
    // to fetch the same bytes twice, and expects fresh bytes without it.
    const seed: u64 = req.query.getInt(u64, "seed") orelse seed: {
        var value: u64 = undefined;
        req.io.random(std.mem.asBytes(&value));
        break :seed value;
    };

    var prng: std.Random.DefaultPrng = .init(seed);
    const rand = prng.random();
    var chunk: [1024]u8 = undefined;
    var left = n;
    while (left > 0) {
        const take = @min(left, chunk.len);
        rand.bytes(chunk[0..take]);
        try w.writeAll(chunk[0..take]);
        left -= take;
    }
}

/// One JSON object per line, flushed as it goes, so a client sees the
/// response arrive in pieces rather than all at once.
fn handleStream(_: *App, req: *Request, res: *Response) !void {
    const n = @min(req.params.getInt(usize, "n") orelse
        return fail(res, .bad_request, "Invalid count"), max_stream_lines);
    res.content_type = .json;

    var buf: [4096]u8 = undefined;
    var body = try res.stream(&buf);
    for (0..n) |i| {
        // A fresh serialiser per line: each line is its own JSON document,
        // and Stringify refuses to start a second one.
        var w: std.json.Stringify = .{ .writer = &body.interface, .options = Description.options };
        try w.write(try describe(req, res, .{ .id = i }));
        try body.interface.writeByte('\n');
        // Each line goes out as its own chunk, so the client sees the
        // response arrive in pieces.
        try body.interface.flush();
    }
    try body.end();
}

fn handleDelay(_: *App, req: *Request, res: *Response) !void {
    // httpbin accepts fractions here, and clients use them to keep tests
    // quick.
    const requested = req.params.getFloat(f64, "seconds") orelse
        return fail(res, .bad_request, "Invalid delay");
    const seconds = @min(@max(requested, 0), @as(f64, max_delay_seconds));
    // Cancellable: a request timeout or a shutdown surfaces here as
    // error.Canceled rather than holding the connection open.
    try req.io.sleep(.fromNanoseconds(@intFromFloat(seconds * std.time.ns_per_s)), .real);
    // Registered for every method, and httpbin reflects the body here the
    // same way /post does.
    return sendDescription(req, res, false);
}

fn handleSse(_: *App, req: *Request, res: *Response) !void {
    const n = @min(req.params.getInt(usize, "n") orelse
        return fail(res, .bad_request, "Invalid count"), max_stream_lines);

    var event_buf: [4096]u8 = undefined;
    var events = try res.startEventStream(&event_buf);
    for (0..n) |i| {
        var id_buf: [24]u8 = undefined;
        var data_buf: [64]u8 = undefined;
        const id = try std.fmt.bufPrint(&id_buf, "{d}", .{i});
        const data = try std.fmt.bufPrint(&data_buf, "{{\"id\": {d}}}", .{i});
        // Each send is one chunk, so the client sees each event as it is
        // produced rather than when a buffer happens to fill.
        try events.send(data, .{ .event = "tick", .id = id });
    }
}

fn handleCookies(_: *App, req: *Request, res: *Response) !void {
    try res.encode(.json, writeJson, .{ .cookies = CookiesJson{ .cookies = req.cookies() } });
}

fn handleCookiesSet(_: *App, req: *Request, res: *Response) !void {
    // Check the whole batch first. Setting as we go meant a bad entry
    // answered 400 with the Set-Cookie headers of the entries before it
    // still attached, so the client was told no and handed cookies anyway.
    var check = req.query.iterator();
    while (check.next()) |entry| {
        http.validateCookieName(entry.key) catch return fail(res, .bad_request, "Invalid cookie name");
        http.validateCookieValue(entry.value) catch return fail(res, .bad_request, "Invalid cookie value");
    }

    var it = req.query.iterator();
    while (it.next()) |entry| {
        try res.setCookie(entry.key, entry.value, .{ .path = "/" });
    }
    res.status = .found;
    try res.header("Location", "/cookies");
}

const default_port = 8080;

const Options = struct {
    /// -l ADDR
    listen: std.Io.net.IpAddress = .{ .ip4 = .loopback(default_port) },
    /// --trusted-proxy-hops N
    trusted_proxy_hops: usize = 0,
};

/// The value following a flag, or an error naming the flag that is
/// missing one.
fn flagValue(args: *std.process.Args.Iterator, flag: []const u8) ![]const u8 {
    return args.next() orelse {
        std.log.err("{s} needs a value", .{flag});
        return error.InvalidArgument;
    };
}

/// Values are parsed here rather than carried out as text, because the
/// iterator owns the strings and frees them when this returns.
fn parseArgs(init: std.process.Init) !Options {
    var opts: Options = .{};

    var args = try init.minimal.args.iterateAllocator(init.gpa);
    defer args.deinit();
    _ = args.next(); // argv0
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "-l")) {
            // IPv6 has to be bracketed -- `[::1]:8080` -- since the
            // address itself is full of colons.
            const text = try flagValue(&args, arg);
            opts.listen = std.Io.net.IpAddress.parseLiteral(text) catch |err| {
                std.log.err("{s} {s}: {t}", .{ arg, text, err });
                return error.InvalidArgument;
            };
            // An address given without a port parses as port 0, which
            // would listen on whatever the kernel handed out.
            if (opts.listen.getPort() == 0) opts.listen.setPort(default_port);
        } else if (std.mem.eql(u8, arg, "--trusted-proxy-hops")) {
            const text = try flagValue(&args, arg);
            opts.trusted_proxy_hops = std.fmt.parseInt(usize, text, 10) catch |err| {
                std.log.err("{s} {s}: {t}", .{ arg, text, err });
                return error.InvalidArgument;
            };
        } else {
            std.log.warn("ignoring unknown argument: {s}", .{arg});
        }
    }
    return opts;
}

pub fn main(init: std.process.Init) !void {
    // Options:
    //   -l ADDR                  address to listen on (default: 127.0.0.1:8080)
    //   --trusted-proxy-hops N   resolve remote_address through N proxies
    const opts = try parseArgs(init);

    var rt = try zio.Runtime.init(init.gpa, .{ .executors = .auto });
    defer rt.deinit();

    var app: App = .{};
    var server = http.Server(App).init(init.gpa, rt.io(), .{
        .listeners = &.{.{ .address = .{ .ip = opts.listen } }},
        .trusted_proxy_hops = opts.trusted_proxy_hops,
        .request = .{ .answer_client_errors = false },
        .timeout = .{
            .request = request_timeout,
            .keepalive = keepalive_timeout,
        },
    }, &app);
    defer server.deinit();

    // A GET route answers HEAD too, so these need registering once.
    server.router.get("/", handleIndex);
    server.router.get("/get", handleGet);
    server.router.get("/headers", handleHeaders);
    server.router.get("/ip", handleIp);
    server.router.get("/user-agent", handleUserAgent);
    server.router.get("/bytes/:n", handleBytes);
    server.router.get("/stream-bytes/:n", handleStreamBytes);
    server.router.get("/stream/:n", handleStream);
    server.router.get("/sse/:n", handleSse);
    server.router.get("/cookies", handleCookies);
    server.router.get("/cookies/set", handleCookiesSet);

    // httpbin answers these for every method.
    const any_method = .{
        .{ "/status/:code", handleStatus },
        .{ "/delay/:seconds", handleDelay },
        .{ "/anything", handleAnything },
    };
    inline for (any_method) |route| {
        server.router.get(route[0], route[1]);
        server.router.post(route[0], route[1]);
        server.router.put(route[0], route[1]);
        server.router.patch(route[0], route[1]);
        server.router.delete(route[0], route[1]);
    }

    server.router.post("/post", handleWithBody);
    server.router.put("/put", handleWithBody);
    server.router.patch("/patch", handleWithBody);
    server.router.delete("/delete", handleWithBody);

    std.log.info("httpbin on http://{f}", .{opts.listen});
    try server.run();
}
