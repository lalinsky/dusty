const std = @import("std");

pub const Server = @import("server.zig").Server;
pub const Address = @import("config.zig").Address;
pub const Listener = @import("config.zig").Listener;
pub const ServerConfig = @import("config.zig").ServerConfig;
pub const TlsCa = @import("config.zig").TlsCa;
pub const TlsCertificate = @import("config.zig").TlsCertificate;
pub const TlsPath = @import("config.zig").TlsPath;
pub const TlsVersion = @import("tls.zig").Version;
pub const Router = @import("router.zig").Router;
pub const Action = @import("router.zig").Action;
pub const RouteInfo = @import("router.zig").RouteInfo;
pub const Request = @import("request.zig").Request;
pub const Response = @import("response.zig").Response;
pub const BodyWriter = @import("response.zig").BodyWriter;
pub const StreamingBodyWriter = @import("response.zig").StreamingBodyWriter;
pub const EventStream = @import("response.zig").EventStream;
pub const EventWriter = @import("response.zig").EventWriter;
pub const WebSocket = @import("websocket.zig").WebSocket;
pub const Method = @import("http.zig").Method;
pub const Status = @import("http.zig").Status;
pub const Failure = @import("http.zig").Failure;
pub const Headers = @import("http.zig").Headers;
pub const Params = @import("http.zig").Params;
pub const Path = @import("extract.zig").Path;
pub const Query = @import("extract.zig").Query;
pub const Header = @import("extract.zig").Header;
pub const Body = @import("extract.zig").Body;
pub const ContentType = @import("http.zig").ContentType;
pub const ContentEncoding = @import("http.zig").ContentEncoding;
pub const Cookie = @import("cookie.zig").Cookie;
pub const CookieOpts = @import("cookie.zig").CookieOpts;
pub const validateCookieName = @import("cookie.zig").validateCookieName;
pub const validateCookieValue = @import("cookie.zig").validateCookieValue;
pub const SessionData = @import("middleware/Session.zig").SessionData;
pub const middleware = @import("middleware/middleware.zig");
pub const Middleware = @import("middleware.zig").Middleware;
pub const MiddlewareConfig = @import("middleware.zig").MiddlewareConfig;

pub const Executor = @import("middleware.zig").Executor;

/// json.zig, as `Request.json` and `Response.json` use it, for a type that
/// shapes its encoding (`jsonFormat` returns a `json.StructOptions`) or for
/// encoding JSON outside a response body. Present with the `json` build
/// option.
pub const json = if (@import("build_options").json) @import("json") else struct {};
/// msgpack.zig, as `Request.msgpack` and `Response.msgpack` use it. Present
/// with the `msgpack` build option.
pub const msgpack = if (@import("build_options").msgpack) @import("msgpack") else struct {};
pub const StaticOptions = @import("server/static.zig").StaticOptions;
pub const Precompressed = @import("server/static.zig").Precompressed;
pub const EmbeddedOptions = @import("server/static.zig").EmbeddedOptions;
pub const dev = @import("dev.zig");

// Client
pub const Client = @import("client.zig").Client;
pub const ClientConfig = @import("client.zig").ClientConfig;
pub const TlsConfig = @import("client.zig").TlsConfig;
pub const ClientResponse = @import("client.zig").ClientResponse;
pub const FetchOptions = @import("client.zig").FetchOptions;
pub const WebSocketClient = @import("client.zig").WebSocketClient;
pub const WebSocketUpgradeOptions = @import("client.zig").WebSocketUpgradeOptions;

test {
    std.testing.refAllDecls(@This());
}

// Import tests
comptime {
    _ = @import("server_test.zig");
    _ = @import("server/request_buffers.zig");
    _ = @import("websocket.zig");
    _ = @import("client.zig");
    _ = @import("client_test.zig");
    _ = @import("deadline.zig");
    _ = @import("extract.zig");
    _ = @import("cgroup.zig");
    _ = @import("somaxconn.zig");
    _ = @import("config.zig");
    _ = @import("middleware.zig");
    _ = @import("middleware/middleware.zig");
    _ = @import("server/static.zig");
    _ = @import("server/static_test.zig");
}
