# Serialization

Dusty reads and writes JSON bodies with [json.zig](https://github.com/lalinsky/json.zig), and
MessagePack bodies with [msgpack.zig](https://github.com/lalinsky/msgpack.zig). Both generate the
code for your types at compile time. They are optional, so turn them on in `build.zig`:

```zig
const dusty_dep = b.dependency("dusty", .{
    .target = target,
    .optimize = optimize,
    .json = .bundled,
    .msgpack = .bundled,
});
```

See [Build Options](../build-options.md) for how to use your own copy of either library. If you'd
rather use `std.json`, you don't need either option. [Using std.json](#using-stdjson) shows how.

## Encoding

`res.json` sets the body to a value encoded as JSON, and `res.msgpack` as MessagePack. This handler
from [examples/todo](https://github.com/lalinsky/dusty/tree/main/examples/todo) sends the list of
to-dos:

```zig
--8<-- "examples/todo/src/main.zig:api"
```

The second argument to `res.json` is json.zig's encode options. Optional fields that are null are
left out of the JSON. `res.msgpack` sends the body as `application/vnd.msgpack`.

If encoding fails, what it wrote is thrown away. The handler can still send something else.

## Decoding

`req.json(T)` and `req.msgpack(T)` decode the body into a `T`, and return null when there is no
body. The value is allocated from the request arena.

```zig
const UserInput = struct {
    name: []const u8,
    email: ?[]const u8 = null,
};

fn updateUser(id: http.Path("id", u64), req: *http.Request, res: *http.Response) !void {
    const input = try req.json(UserInput) orelse return res.fail(.bad_request, .{ .message = "missing body" });
    const user = try saveUser(id.value, input);
    try res.json(user, .{});
}
```

JSON has to be sent as `application/json`, or as an `application/...+json` type such as
`application/problem+json`. MessagePack has to be sent as `application/vnd.msgpack`,
`application/msgpack` or `application/x-msgpack`. `req.content_type` is `.json` or `.msgpack` for
all of them. A body sent with a different content type fails with `error.NotJson` or
`error.NotMsgpack`, and the server answers with a 415. A body that doesn't decode, or doesn't match
the type, fails with `error.InvalidJson` or `error.InvalidMsgpack`, and the server answers with a
400. Unknown fields are rejected by default. The json.zig documentation shows how to skip them.

## Custom Encoding

`http.json` and `http.msgpack` are the libraries Dusty was built with. Use them when a type shapes
its own encoding, with json.zig's `jsonFormat` or `jsonWrite`, or msgpack.zig's `msgpackWrite`, so
the type and Dusty agree on the version.

`Headers`, `Params` and `Cookie` encode as objects in both formats. A header that appears more than
once becomes an array.

## JSON or MessagePack

A handler can pick the format from the request's `Accept` header:

```zig
fn getUser(
    id: http.Path("id", u64),
    accept: http.Header("Accept", ?[]const u8),
    res: *http.Response,
) !void {
    const user = try loadUser(id.value);
    const wants_msgpack = std.mem.indexOf(u8, accept.value orelse "", "msgpack") != null;
    if (wants_msgpack) {
        try res.msgpack(user);
    } else {
        try res.json(user, .{});
    }
}
```

## Other Serializers

[`res.encode`](../../apidocs/#http.Response.encode) writes a value as the body with any serializer's
function that writes to a `std.Io.Writer`. Here it is with `std.json`:

```zig
fn writeJson(value: anytype, writer: *std.Io.Writer) !void {
    try std.json.Stringify.value(value, .{ .emit_null_optional_fields = false }, writer);
}

fn getUser(id: http.Path("id", u64), res: *http.Response) !void {
    const user = try loadUser(id.value);
    try res.encode(.json, writeJson, user);
}
```

The first argument is the content type, then the encode function, then the value. `res.encode` tells
the function's parameters apart by their types. It passes the `*std.Io.Writer` for the body, the
value, and a `std.mem.Allocator` if the function takes one. So
[serde.zig](https://github.com/OrlovEvgeny/serde.zig)'s `toWriter` works as it is.

## Using std.json

`std.json` works without any build option. Encode with `res.encode` and a function like `writeJson`
above, and parse `req.body()` yourself:

```zig
fn updateUser(id: http.Path("id", u64), req: *http.Request, res: *http.Response) !void {
    const body = try req.body() orelse return res.fail(.bad_request, .{ .message = "missing body" });
    const input = std.json.parseFromSliceLeaky(UserInput, req.arena, body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return res.fail(.bad_request, .{ .message = "invalid JSON" }),
    };
    const user = try saveUser(id.value, input);
    try res.encode(.json, writeJson, user);
}
```

Unlike `req.json`, this doesn't look at the content type. Check `req.content_type == .json` if you
care about it. `Headers`, `Params` and `Cookie` have `jsonStringify`, so they encode the same way
with `std.json` as with json.zig.

json.zig decodes into types, and has nothing like `std.json.Value`. For JSON of no fixed shape, use
`std.json` this way even when json.zig is turned on.

## Next Steps

- [Requests](requests.md) covers reading the body in other ways.
- [Middleware](middleware.md) covers code that runs around the handlers.
