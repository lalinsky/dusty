const std = @import("std");
const build_options = @import("build_options");
const json_lib = if (build_options.json) @import("json") else struct {};
const msgpack_lib = if (build_options.msgpack) @import("msgpack") else struct {};

const c = @import("llhttp");

pub const Method = enum(c.llhttp_method_t) {
    delete = c.HTTP_DELETE,
    get = c.HTTP_GET,
    head = c.HTTP_HEAD,
    post = c.HTTP_POST,
    put = c.HTTP_PUT,
    connect = c.HTTP_CONNECT,
    options = c.HTTP_OPTIONS,
    trace = c.HTTP_TRACE,
    copy = c.HTTP_COPY,
    lock = c.HTTP_LOCK,
    mkcol = c.HTTP_MKCOL,
    move = c.HTTP_MOVE,
    propfind = c.HTTP_PROPFIND,
    proppatch = c.HTTP_PROPPATCH,
    search = c.HTTP_SEARCH,
    unlock = c.HTTP_UNLOCK,
    bind = c.HTTP_BIND,
    rebind = c.HTTP_REBIND,
    unbind = c.HTTP_UNBIND,
    acl = c.HTTP_ACL,
    report = c.HTTP_REPORT,
    mkactivity = c.HTTP_MKACTIVITY,
    checkout = c.HTTP_CHECKOUT,
    merge = c.HTTP_MERGE,
    msearch = c.HTTP_MSEARCH,
    notify = c.HTTP_NOTIFY,
    subscribe = c.HTTP_SUBSCRIBE,
    unsubscribe = c.HTTP_UNSUBSCRIBE,
    patch = c.HTTP_PATCH,
    purge = c.HTTP_PURGE,
    mkcalendar = c.HTTP_MKCALENDAR,
    link = c.HTTP_LINK,
    unlink = c.HTTP_UNLINK,
    source = c.HTTP_SOURCE,
    pri = c.HTTP_PRI,
    describe = c.HTTP_DESCRIBE,
    announce = c.HTTP_ANNOUNCE,
    setup = c.HTTP_SETUP,
    play = c.HTTP_PLAY,
    pause = c.HTTP_PAUSE,
    teardown = c.HTTP_TEARDOWN,
    get_parameter = c.HTTP_GET_PARAMETER,
    set_parameter = c.HTTP_SET_PARAMETER,
    redirect = c.HTTP_REDIRECT,
    record = c.HTTP_RECORD,
    flush = c.HTTP_FLUSH,
    query = c.HTTP_QUERY,

    pub fn name(self: Method) [:0]const u8 {
        return std.mem.span(c.llhttp_method_name(@intFromEnum(self)));
    }

    pub fn format(self: Method, writer: anytype) !void {
        try writer.writeAll(self.name());
    }
};

test "Method: construct from llhttp_method_t" {
    const method: Method = @enumFromInt(c.HTTP_GET);
    try std.testing.expectEqual(.get, method);
}

test "Method: name" {
    try std.testing.expectEqualStrings("GET", Method.get.name());
    try std.testing.expectEqualStrings("POST", Method.post.name());
    try std.testing.expectEqualStrings("DELETE", Method.delete.name());
}

test "Method: format" {
    var buf: [32]u8 = undefined;
    const result = try std.fmt.bufPrint(&buf, "{f}", .{Method.get});
    try std.testing.expectEqualStrings("GET", result);
}

pub const Status = enum(c.llhttp_status_t) {
    @"continue" = c.HTTP_STATUS_CONTINUE,
    switching_protocols = c.HTTP_STATUS_SWITCHING_PROTOCOLS,
    processing = c.HTTP_STATUS_PROCESSING,
    early_hints = c.HTTP_STATUS_EARLY_HINTS,
    response_is_stale = c.HTTP_STATUS_RESPONSE_IS_STALE,
    revalidation_failed = c.HTTP_STATUS_REVALIDATION_FAILED,
    disconnected_operation = c.HTTP_STATUS_DISCONNECTED_OPERATION,
    heuristic_expiration = c.HTTP_STATUS_HEURISTIC_EXPIRATION,
    miscellaneous_warning = c.HTTP_STATUS_MISCELLANEOUS_WARNING,
    ok = c.HTTP_STATUS_OK,
    created = c.HTTP_STATUS_CREATED,
    accepted = c.HTTP_STATUS_ACCEPTED,
    non_authoritative_information = c.HTTP_STATUS_NON_AUTHORITATIVE_INFORMATION,
    no_content = c.HTTP_STATUS_NO_CONTENT,
    reset_content = c.HTTP_STATUS_RESET_CONTENT,
    partial_content = c.HTTP_STATUS_PARTIAL_CONTENT,
    multi_status = c.HTTP_STATUS_MULTI_STATUS,
    already_reported = c.HTTP_STATUS_ALREADY_REPORTED,
    transformation_applied = c.HTTP_STATUS_TRANSFORMATION_APPLIED,
    im_used = c.HTTP_STATUS_IM_USED,
    miscellaneous_persistent_warning = c.HTTP_STATUS_MISCELLANEOUS_PERSISTENT_WARNING,
    multiple_choices = c.HTTP_STATUS_MULTIPLE_CHOICES,
    moved_permanently = c.HTTP_STATUS_MOVED_PERMANENTLY,
    found = c.HTTP_STATUS_FOUND,
    see_other = c.HTTP_STATUS_SEE_OTHER,
    not_modified = c.HTTP_STATUS_NOT_MODIFIED,
    use_proxy = c.HTTP_STATUS_USE_PROXY,
    switch_proxy = c.HTTP_STATUS_SWITCH_PROXY,
    temporary_redirect = c.HTTP_STATUS_TEMPORARY_REDIRECT,
    permanent_redirect = c.HTTP_STATUS_PERMANENT_REDIRECT,
    bad_request = c.HTTP_STATUS_BAD_REQUEST,
    unauthorized = c.HTTP_STATUS_UNAUTHORIZED,
    payment_required = c.HTTP_STATUS_PAYMENT_REQUIRED,
    forbidden = c.HTTP_STATUS_FORBIDDEN,
    not_found = c.HTTP_STATUS_NOT_FOUND,
    method_not_allowed = c.HTTP_STATUS_METHOD_NOT_ALLOWED,
    not_acceptable = c.HTTP_STATUS_NOT_ACCEPTABLE,
    proxy_authentication_required = c.HTTP_STATUS_PROXY_AUTHENTICATION_REQUIRED,
    request_timeout = c.HTTP_STATUS_REQUEST_TIMEOUT,
    conflict = c.HTTP_STATUS_CONFLICT,
    gone = c.HTTP_STATUS_GONE,
    length_required = c.HTTP_STATUS_LENGTH_REQUIRED,
    precondition_failed = c.HTTP_STATUS_PRECONDITION_FAILED,
    payload_too_large = c.HTTP_STATUS_PAYLOAD_TOO_LARGE,
    uri_too_long = c.HTTP_STATUS_URI_TOO_LONG,
    unsupported_media_type = c.HTTP_STATUS_UNSUPPORTED_MEDIA_TYPE,
    range_not_satisfiable = c.HTTP_STATUS_RANGE_NOT_SATISFIABLE,
    expectation_failed = c.HTTP_STATUS_EXPECTATION_FAILED,
    im_a_teapot = c.HTTP_STATUS_IM_A_TEAPOT,
    page_expired = c.HTTP_STATUS_PAGE_EXPIRED,
    enhance_your_calm = c.HTTP_STATUS_ENHANCE_YOUR_CALM,
    misdirected_request = c.HTTP_STATUS_MISDIRECTED_REQUEST,
    unprocessable_entity = c.HTTP_STATUS_UNPROCESSABLE_ENTITY,
    locked = c.HTTP_STATUS_LOCKED,
    failed_dependency = c.HTTP_STATUS_FAILED_DEPENDENCY,
    too_early = c.HTTP_STATUS_TOO_EARLY,
    upgrade_required = c.HTTP_STATUS_UPGRADE_REQUIRED,
    precondition_required = c.HTTP_STATUS_PRECONDITION_REQUIRED,
    too_many_requests = c.HTTP_STATUS_TOO_MANY_REQUESTS,
    request_header_fields_too_large_unofficial = c.HTTP_STATUS_REQUEST_HEADER_FIELDS_TOO_LARGE_UNOFFICIAL,
    request_header_fields_too_large = c.HTTP_STATUS_REQUEST_HEADER_FIELDS_TOO_LARGE,
    login_timeout = c.HTTP_STATUS_LOGIN_TIMEOUT,
    no_response = c.HTTP_STATUS_NO_RESPONSE,
    retry_with = c.HTTP_STATUS_RETRY_WITH,
    blocked_by_parental_control = c.HTTP_STATUS_BLOCKED_BY_PARENTAL_CONTROL,
    unavailable_for_legal_reasons = c.HTTP_STATUS_UNAVAILABLE_FOR_LEGAL_REASONS,
    client_closed_load_balanced_request = c.HTTP_STATUS_CLIENT_CLOSED_LOAD_BALANCED_REQUEST,
    invalid_x_forwarded_for = c.HTTP_STATUS_INVALID_X_FORWARDED_FOR,
    request_header_too_large = c.HTTP_STATUS_REQUEST_HEADER_TOO_LARGE,
    ssl_certificate_error = c.HTTP_STATUS_SSL_CERTIFICATE_ERROR,
    ssl_certificate_required = c.HTTP_STATUS_SSL_CERTIFICATE_REQUIRED,
    http_request_sent_to_https_port = c.HTTP_STATUS_HTTP_REQUEST_SENT_TO_HTTPS_PORT,
    invalid_token = c.HTTP_STATUS_INVALID_TOKEN,
    client_closed_request = c.HTTP_STATUS_CLIENT_CLOSED_REQUEST,
    internal_server_error = c.HTTP_STATUS_INTERNAL_SERVER_ERROR,
    not_implemented = c.HTTP_STATUS_NOT_IMPLEMENTED,
    bad_gateway = c.HTTP_STATUS_BAD_GATEWAY,
    service_unavailable = c.HTTP_STATUS_SERVICE_UNAVAILABLE,
    gateway_timeout = c.HTTP_STATUS_GATEWAY_TIMEOUT,
    http_version_not_supported = c.HTTP_STATUS_HTTP_VERSION_NOT_SUPPORTED,
    variant_also_negotiates = c.HTTP_STATUS_VARIANT_ALSO_NEGOTIATES,
    insufficient_storage = c.HTTP_STATUS_INSUFFICIENT_STORAGE,
    loop_detected = c.HTTP_STATUS_LOOP_DETECTED,
    bandwidth_limit_exceeded = c.HTTP_STATUS_BANDWIDTH_LIMIT_EXCEEDED,
    not_extended = c.HTTP_STATUS_NOT_EXTENDED,
    network_authentication_required = c.HTTP_STATUS_NETWORK_AUTHENTICATION_REQUIRED,
    web_server_unknown_error = c.HTTP_STATUS_WEB_SERVER_UNKNOWN_ERROR,
    web_server_is_down = c.HTTP_STATUS_WEB_SERVER_IS_DOWN,
    connection_timeout = c.HTTP_STATUS_CONNECTION_TIMEOUT,
    origin_is_unreachable = c.HTTP_STATUS_ORIGIN_IS_UNREACHABLE,
    timeout_occured = c.HTTP_STATUS_TIMEOUT_OCCURED,
    ssl_handshake_failed = c.HTTP_STATUS_SSL_HANDSHAKE_FAILED,
    invalid_ssl_certificate = c.HTTP_STATUS_INVALID_SSL_CERTIFICATE,
    railgun_error = c.HTTP_STATUS_RAILGUN_ERROR,
    site_is_overloaded = c.HTTP_STATUS_SITE_IS_OVERLOADED,
    site_is_frozen = c.HTTP_STATUS_SITE_IS_FROZEN,
    identity_provider_authentication_error = c.HTTP_STATUS_IDENTITY_PROVIDER_AUTHENTICATION_ERROR,
    network_read_timeout = c.HTTP_STATUS_NETWORK_READ_TIMEOUT,
    network_connect_timeout = c.HTTP_STATUS_NETWORK_CONNECT_TIMEOUT,

    /// Converts a status code to the value naming it. `Status` is
    /// exhaustive, so `@enumFromInt` on a code it does not name is illegal
    /// behaviour; a code that came from outside -- a URL, a peer -- has to
    /// come through here.
    pub fn fromCode(code: u16) error{InvalidStatusCode}!Status {
        return std.enums.fromInt(Status, code) orelse error.InvalidStatusCode;
    }

    pub fn name(self: Status) [:0]const u8 {
        return std.mem.span(c.llhttp_status_name(@intFromEnum(self)));
    }

    pub fn format(self: Status, writer: anytype) !void {
        try writer.writeAll(self.name());
    }
};

/// What `Response.fail` records: the status to answer with, a message for
/// the client, and the error behind it, for the logs.
pub const Failure = struct {
    status: Status,
    message: ?[]const u8 = null,
    cause: ?anyerror = null,
};

test "Status: construct from llhttp_status_t" {
    const status: Status = @enumFromInt(c.HTTP_STATUS_OK);
    try std.testing.expectEqual(.ok, status);
}

test "Status: fromCode" {
    try std.testing.expectEqual(.ok, try Status.fromCode(200));
    try std.testing.expectEqual(.not_found, try Status.fromCode(404));
    try std.testing.expectEqual(.im_a_teapot, try Status.fromCode(418));
    // Unassigned, past the end of the range, and zero are all codes the
    // enum does not name.
    try std.testing.expectError(error.InvalidStatusCode, Status.fromCode(250));
    try std.testing.expectError(error.InvalidStatusCode, Status.fromCode(600));
    try std.testing.expectError(error.InvalidStatusCode, Status.fromCode(0));
}

test "Status: fromCode round-trips every named status" {
    inline for (comptime std.meta.fieldNames(Status)) |name| {
        const status = @field(Status, name);
        try std.testing.expectEqual(status, try Status.fromCode(comptime @intFromEnum(status)));
    }
}

test "Status: name" {
    try std.testing.expectEqualStrings("OK", Status.ok.name());
    try std.testing.expectEqualStrings("NOT_FOUND", Status.not_found.name());
    try std.testing.expectEqualStrings("INTERNAL_SERVER_ERROR", Status.internal_server_error.name());
}

test "Status: format" {
    var buf: [32]u8 = undefined;
    const result = try std.fmt.bufPrint(&buf, "{f}", .{Status.not_found});
    try std.testing.expectEqualStrings("NOT_FOUND", result);
}

/// Case-insensitive multi-value HTTP header map backed by parallel arrays in a
/// single pre-allocated block.  A 1-byte hash filters most mismatches before
/// the full case-insensitive string compare, keeping the linear scan cheap for
/// the small number of headers in a typical HTTP message.
pub const Headers = struct {
    keys: [][]const u8 = &.{},
    values: [][]const u8 = &.{},
    hashes: []u8 = &.{},
    len: usize = 0,

    const slice_size = @sizeOf([]const u8);
    const slice_align = @alignOf([]const u8);

    const max_count = std.math.maxInt(usize) / (slice_size * 2 + 1);

    pub fn init(allocator: std.mem.Allocator, max: usize) !Headers {
        if (max == 0) return .{};
        const capped = @min(max, max_count);
        const keys_bytes = capped * slice_size;
        const hashes_offset = keys_bytes * 2;
        const total_size = hashes_offset + capped;
        const buf = try allocator.alignedAlloc(u8, std.mem.Alignment.fromByteUnits(slice_align), total_size);
        const keys: [][]const u8 = @as([*][]const u8, @ptrCast(@alignCast(buf.ptr)))[0..capped];
        const values: [][]const u8 = @as([*][]const u8, @ptrCast(@alignCast(buf[keys_bytes..].ptr)))[0..capped];
        return .{ .keys = keys, .values = values, .hashes = buf[hashes_offset..] };
    }

    pub fn deinit(self: *Headers, allocator: std.mem.Allocator) void {
        const max = self.keys.len;
        if (max == 0) return;
        const ptr: [*]align(slice_align) u8 = @ptrCast(@alignCast(self.keys.ptr));
        allocator.free(ptr[0 .. max * slice_size * 2 + max]);
        self.* = .{};
    }

    inline fn hashFn(name: []const u8) u8 {
        if (name.len == 0) return 0;
        return @as(u8, @truncate(name.len)) | (std.ascii.toLower(name[0]) ^ std.ascii.toLower(name[name.len - 1]));
    }

    /// Replaces the value of the first entry matching name (case-insensitive),
    /// or appends a new entry. Returns error.TooManyHeaders if at capacity.
    pub fn put(self: *Headers, name: []const u8, value: []const u8) !void {
        const h = hashFn(name);
        for (self.hashes[0..self.len], 0..) |hh, i| {
            if (hh == h and std.ascii.eqlIgnoreCase(self.keys[i], name)) {
                self.values[i] = value;
                return;
            }
        }
        try self.add(name, value);
    }

    /// Always appends a new entry regardless of existing keys.
    /// Returns error.TooManyHeaders if at capacity.
    pub fn add(self: *Headers, name: []const u8, value: []const u8) !void {
        const i = self.len;
        if (i >= self.keys.len) return error.TooManyHeaders;
        self.keys[i] = name;
        self.values[i] = value;
        self.hashes[i] = hashFn(name);
        self.len = i + 1;
    }

    /// Returns the value of the first matching entry (case-insensitive), or null.
    pub fn get(self: *const Headers, name: []const u8) ?[]const u8 {
        const h = hashFn(name);
        for (self.hashes[0..self.len], 0..) |hh, i| {
            if (hh == h and std.ascii.eqlIgnoreCase(self.keys[i], name)) {
                return self.values[i];
            }
        }
        return null;
    }

    /// Drops every entry matching name (case-insensitive), keeping the
    /// order of the rest. Returns how many went.
    pub fn remove(self: *Headers, name: []const u8) usize {
        const h = hashFn(name);
        var kept: usize = 0;
        for (0..self.len) |i| {
            if (self.hashes[i] == h and std.ascii.eqlIgnoreCase(self.keys[i], name)) continue;
            if (kept != i) {
                self.keys[kept] = self.keys[i];
                self.values[kept] = self.values[i];
                self.hashes[kept] = self.hashes[i];
            }
            kept += 1;
        }
        defer self.len = kept;
        return self.len - kept;
    }

    pub fn count(self: *const Headers) usize {
        return self.len;
    }

    /// The next entry matching `name` at or after `from`, or null.
    fn find(self: *const Headers, name: []const u8, h: u8, from: usize) ?usize {
        for (self.hashes[from..self.len], from..) |hh, i| {
            if (hh == h and std.ascii.eqlIgnoreCase(self.keys[i], name)) return i;
        }
        return null;
    }

    /// Encodes as a JSON object, for json.zig. HTTP lets a name appear
    /// more than once and a JSON object cannot hold the same key twice, so
    /// those become an array rather than a repeated key that a parser would
    /// silently reduce to whichever copy it saw last.
    pub fn jsonWrite(self: Headers, encoder: anytype) !void {
        try encoder.beginObject();
        var first = true;
        for (self.keys[0..self.len], self.hashes[0..self.len], 0..) |name, h, i| {
            // Later copies are written with the first, so skip them here.
            if (self.find(name, h, 0).? != i) continue;
            if (!first) try encoder.comma();
            first = false;

            try encoder.writeKey(name);
            const second = self.find(name, h, i + 1) orelse {
                try encoder.writeStringValue(self.values[i]);
                continue;
            };
            try encoder.beginArray();
            try encoder.writeStringValue(self.values[i]);
            var next: ?usize = second;
            while (next) |j| : (next = self.find(name, h, j + 1)) {
                try encoder.comma();
                try encoder.writeStringValue(self.values[j]);
            }
            try encoder.endArray();
        }
        try encoder.endObject();
    }

    /// The same as `jsonWrite`, for `std.json`.
    pub fn jsonStringify(self: Headers, jw: anytype) !void {
        try jw.beginObject();
        for (self.keys[0..self.len], self.hashes[0..self.len], 0..) |name, h, i| {
            if (self.find(name, h, 0).? != i) continue;

            try jw.objectField(name);
            const second = self.find(name, h, i + 1) orelse {
                try jw.write(self.values[i]);
                continue;
            };
            try jw.beginArray();
            try jw.write(self.values[i]);
            var next: ?usize = second;
            while (next) |j| : (next = self.find(name, h, j + 1)) {
                try jw.write(self.values[j]);
            }
            try jw.endArray();
        }
        try jw.endObject();
    }

    /// Encodes as a MessagePack map, for msgpack.zig, with a repeated name
    /// grouped into an array as `jsonWrite` does.
    pub fn msgpackWrite(self: Headers, packer: anytype) !void {
        var names: usize = 0;
        for (self.keys[0..self.len], self.hashes[0..self.len], 0..) |name, h, i| {
            if (self.find(name, h, 0).? == i) names += 1;
        }
        try packer.writeMapHeader(names);
        for (self.keys[0..self.len], self.hashes[0..self.len], 0..) |name, h, i| {
            if (self.find(name, h, 0).? != i) continue;

            try packer.writeString(name);
            const second = self.find(name, h, i + 1) orelse {
                try packer.writeString(self.values[i]);
                continue;
            };
            var copies: usize = 2;
            var next = self.find(name, h, second + 1);
            while (next) |j| : (next = self.find(name, h, j + 1)) copies += 1;
            try packer.writeArrayHeader(copies);
            try packer.writeString(self.values[i]);
            next = second;
            while (next) |j| : (next = self.find(name, h, j + 1)) {
                try packer.writeString(self.values[j]);
            }
        }
    }

    pub fn iterator(self: *const Headers) Iterator {
        return .{ .keys = self.keys[0..self.len], .values = self.values[0..self.len], .pos = 0 };
    }

    pub const Iterator = struct {
        keys: [][]const u8,
        values: [][]const u8,
        pos: usize,

        pub const Entry = struct {
            key: []const u8,
            value: []const u8,
        };

        pub fn next(self: *Iterator) ?Entry {
            if (self.pos >= self.keys.len) return null;
            const i = self.pos;
            self.pos += 1;
            return .{ .key = self.keys[i], .value = self.values[i] };
        }
    };
};

/// Path parameters and query string values. A string map, with typed
/// lookups for the values that are meant to be numbers.
pub const Params = struct {
    /// Room for the entries, of which the first `len` are set, in the
    /// order they were set. Keys are unique: `put` replaces the value of a
    /// key that is already there.
    buf: []Entry = &.{},
    len: usize = 0,

    pub const Entry = struct {
        key: []const u8,
        value: []const u8,
    };

    pub fn entries(self: *const Params) []const Entry {
        return self.buf[0..self.len];
    }

    pub fn get(self: *const Params, name: []const u8) ?[]const u8 {
        for (self.entries()) |entry| {
            if (std.mem.eql(u8, entry.key, name)) return entry.value;
        }
        return null;
    }

    pub fn count(self: *const Params) usize {
        return self.len;
    }

    /// Room that runs out is replaced with twice as much from `arena`.
    /// The old room is not freed: it belongs to the request's arena, or
    /// to the request itself.
    pub fn put(self: *Params, arena: std.mem.Allocator, key: []const u8, value: []const u8) !void {
        if (self.replace(key, value)) return;
        if (self.len == self.buf.len) {
            const buf = try arena.alloc(Entry, @max(8, self.len * 2));
            @memcpy(buf[0..self.len], self.entries());
            self.buf = buf;
        }
        self.putNewAssumeCapacity(key, value);
    }

    /// Whether `key` was there, and now has `value`.
    pub fn replace(self: *Params, key: []const u8, value: []const u8) bool {
        for (self.buf[0..self.len]) |*entry| {
            if (std.mem.eql(u8, entry.key, key)) {
                entry.value = value;
                return true;
            }
        }
        return false;
    }

    pub fn putNewAssumeCapacity(self: *Params, key: []const u8, value: []const u8) void {
        self.buf[self.len] = .{ .key = key, .value = value };
        self.len += 1;
    }

    /// Null when the value is missing, or is not a `T`.
    pub fn getInt(self: *const Params, comptime T: type, name: []const u8) ?T {
        const raw = self.get(name) orelse return null;
        return std.fmt.parseInt(T, raw, 10) catch null;
    }

    /// Null when the value is missing, is not a `T`, or is not finite:
    /// `parseFloat` reads "nan" and "inf", which are not quantities.
    pub fn getFloat(self: *const Params, comptime T: type, name: []const u8) ?T {
        const raw = self.get(name) orelse return null;
        const value = std.fmt.parseFloat(T, raw) catch return null;
        return if (std.math.isFinite(value)) value else null;
    }

    pub fn iterator(self: *const Params) Iterator {
        return .{ .entries = self.entries() };
    }

    /// Encodes as a JSON object, for json.zig. Keys are unique here, so
    /// unlike `Headers` every value is a plain string.
    pub fn jsonWrite(self: Params, encoder: anytype) !void {
        try encoder.beginObject();
        for (self.entries(), 0..) |entry, i| {
            if (i > 0) try encoder.comma();
            try encoder.writeKey(entry.key);
            try encoder.writeStringValue(entry.value);
        }
        try encoder.endObject();
    }

    /// The same as `jsonWrite`, for `std.json`.
    pub fn jsonStringify(self: Params, jw: anytype) !void {
        try jw.beginObject();
        for (self.entries()) |entry| {
            try jw.objectField(entry.key);
            try jw.write(entry.value);
        }
        try jw.endObject();
    }

    /// Encodes as a MessagePack map of strings, for msgpack.zig.
    pub fn msgpackWrite(self: Params, packer: anytype) !void {
        try packer.writeMapHeader(self.len);
        for (self.entries()) |entry| {
            try packer.writeString(entry.key);
            try packer.writeString(entry.value);
        }
    }

    /// Yields the same `Entry` shape as `Headers.Iterator`, so a loop over
    /// either reads the same.
    pub const Iterator = struct {
        entries: []const Params.Entry,
        index: usize = 0,

        pub const Entry = Params.Entry;

        pub fn next(self: *Iterator) ?Params.Entry {
            if (self.index >= self.entries.len) return null;
            defer self.index += 1;
            return self.entries[self.index];
        }
    };
};

test "Params: getInt" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var params: Params = .{};
    try params.put(arena.allocator(), "n", "42");
    try params.put(arena.allocator(), "neg", "-1");
    try params.put(arena.allocator(), "big", "300");
    try params.put(arena.allocator(), "junk", "12abc");
    try params.put(arena.allocator(), "empty", "");

    try std.testing.expectEqual(@as(?u16, 42), params.getInt(u16, "n"));
    try std.testing.expectEqual(@as(?i32, -1), params.getInt(i32, "neg"));
    // Negative into an unsigned, and a value too wide for the type, are
    // both "not a T" rather than a wrapped number.
    try std.testing.expectEqual(@as(?u16, null), params.getInt(u16, "neg"));
    try std.testing.expectEqual(@as(?u8, null), params.getInt(u8, "big"));
    try std.testing.expectEqual(@as(?u16, null), params.getInt(u16, "junk"));
    try std.testing.expectEqual(@as(?u16, null), params.getInt(u16, "empty"));
    try std.testing.expectEqual(@as(?u16, null), params.getInt(u16, "absent"));
}

test "Params: getFloat" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var params: Params = .{};
    try params.put(arena.allocator(), "half", "0.5");
    try params.put(arena.allocator(), "nan", "nan");
    try params.put(arena.allocator(), "inf", "inf");
    try params.put(arena.allocator(), "junk", "abc");

    try std.testing.expectEqual(@as(?f64, 0.5), params.getFloat(f64, "half"));
    try std.testing.expectEqual(@as(?f64, null), params.getFloat(f64, "nan"));
    try std.testing.expectEqual(@as(?f64, null), params.getFloat(f64, "inf"));
    try std.testing.expectEqual(@as(?f64, null), params.getFloat(f64, "junk"));
    try std.testing.expectEqual(@as(?f64, null), params.getFloat(f64, "absent"));
}

test "Params: iterator yields the same shape as Headers" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var params: Params = .{};
    try params.put(arena.allocator(), "a", "1");

    var it = params.iterator();
    const entry = it.next().?;
    try std.testing.expectEqualStrings("a", entry.key);
    try std.testing.expectEqualStrings("1", entry.value);
    try std.testing.expectEqual(@as(?Params.Iterator.Entry, null), it.next());
}

test "Headers: put/get case insensitive" {
    var headers = try Headers.init(std.testing.allocator, 8);
    defer headers.deinit(std.testing.allocator);

    try headers.put("FOO", "bar");

    try std.testing.expectEqualStrings("bar", headers.get("foo").?);
    try std.testing.expectEqualStrings("bar", headers.get("FOO").?);
}

test "Headers: put replaces, add appends" {
    var headers = try Headers.init(std.testing.allocator, 4);
    defer headers.deinit(std.testing.allocator);

    try headers.put("Set-Cookie", "a=1");
    try headers.add("Set-Cookie", "b=2");
    try headers.put("Set-Cookie", "c=3"); // replaces first

    try std.testing.expectEqualStrings("c=3", headers.get("set-cookie").?);
    try std.testing.expectEqual(2, headers.count());

    var it = headers.iterator();
    try std.testing.expectEqualStrings("c=3", it.next().?.value);
    try std.testing.expectEqualStrings("b=2", it.next().?.value);
    try std.testing.expectEqual(null, it.next());
}

test "Headers: error on overflow" {
    var headers = try Headers.init(std.testing.allocator, 1);
    defer headers.deinit(std.testing.allocator);

    try headers.add("A", "1");
    try std.testing.expectError(error.TooManyHeaders, headers.add("B", "2"));
}

// Bytes that would break "Name: Value\r\n" framing on the wire.
const invalid_header_value_bytes = "\r\n\x00";

// RFC 7230 token chars (tchar): the only bytes allowed in a header field-name.
const allowed_header_name_bytes = "!#$%&'*+-.^_`|~" ++
    "0123456789" ++
    "abcdefghijklmnopqrstuvwxyz" ++
    "ABCDEFGHIJKLMNOPQRSTUVWXYZ";

const tchar_table: [256]bool = blk: {
    var table: [256]bool = @splat(false);
    for (allowed_header_name_bytes) |byte| table[byte] = true;
    break :blk table;
};

pub fn validateHeaderName(name: []const u8) error{InvalidHeaderName}!void {
    if (name.len == 0) return error.InvalidHeaderName;
    for (name) |byte| {
        if (!tchar_table[byte]) return error.InvalidHeaderName;
    }
}

pub fn validateHeaderValue(value: []const u8) error{InvalidHeaderValue}!void {
    if (std.mem.indexOfAny(u8, value, invalid_header_value_bytes) != null) return error.InvalidHeaderValue;
}

const day_names = [_][]const u8{ "Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed" };
pub const month_names = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

pub const date_len = "Sun, 06 Nov 1994 08:49:37 GMT".len;

/// IMF-fixdate, the HTTP date format: `Sun, 06 Nov 1994 08:49:37 GMT`. A
/// time before 1970 is given as 1970, and one past 9999 as the end of 9999.
pub fn formatDate(buf: *[date_len]u8, seconds: i64) void {
    const last_second_of_9999 = 253402300799;
    const epoch_seconds: std.time.epoch.EpochSeconds = .{ .secs = @intCast(std.math.clamp(seconds, 0, last_second_of_9999)) };
    const day = epoch_seconds.getEpochDay();
    const year_day = day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = epoch_seconds.getDaySeconds();
    _ = std.fmt.bufPrint(buf, "{s}, {d:0>2} {s} {d} {d:0>2}:{d:0>2}:{d:0>2} GMT", .{
        day_names[day.day % 7],
        month_day.day_index + 1,
        month_names[month_day.month.numeric() - 1],
        year_day.year,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
        day_seconds.getSecondsIntoMinute(),
    }) catch unreachable;
}

const date_prefix = "Date: ";
pub const date_line_len = date_prefix.len + date_len + "\r\n".len;

/// The `Date` header line for a time, as `formatDate` gives it.
pub fn formatDateLine(buf: *[date_line_len]u8, seconds: i64) void {
    buf[0..date_prefix.len].* = date_prefix.*;
    formatDate(buf[date_prefix.len..][0..date_len], seconds);
    buf[date_prefix.len + date_len ..].* = "\r\n".*;
}

test "validateHeaderValue: rejects CR/LF/NUL" {
    try std.testing.expectError(error.InvalidHeaderValue, validateHeaderValue("a\rb"));
    try std.testing.expectError(error.InvalidHeaderValue, validateHeaderValue("a\nb"));
    try std.testing.expectError(error.InvalidHeaderValue, validateHeaderValue("a\x00b"));
    try validateHeaderValue("safe value with spaces and !@#$%");
    try validateHeaderValue("");
}

test "validateHeaderName: rejects empty, whitespace, colon, control" {
    try std.testing.expectError(error.InvalidHeaderName, validateHeaderName(""));
    try std.testing.expectError(error.InvalidHeaderName, validateHeaderName("X-Foo:"));
    try std.testing.expectError(error.InvalidHeaderName, validateHeaderName("X Foo"));
    try std.testing.expectError(error.InvalidHeaderName, validateHeaderName("X-Foo\r"));
    try std.testing.expectError(error.InvalidHeaderName, validateHeaderName("X(Foo)"));
    try std.testing.expectError(error.InvalidHeaderName, validateHeaderName("X,Foo"));
    try validateHeaderName("X-Custom-Header");
}

pub const ContentType = enum(u32) {
    text,
    html,
    css,
    js,
    xml,
    json,
    msgpack,
    cbor,
    yaml,
    png,
    jpeg,
    webp,
    gif,
    svg,
    ico,
    mp4,
    webm,
    mp3,
    wav,
    ogg,
    woff,
    woff2,
    ttf,
    wasm,
    pdf,
    event_stream,
    form,
    multipart_form,
    unknown,

    /// The type a `Content-Type` value names, in any case and with any
    /// parameters. An `application/...+json` type such as
    /// `application/problem+json` is `.json`, and `application/msgpack` and
    /// `application/x-msgpack` are `.msgpack`.
    pub fn fromContentType(value: []const u8) ContentType {
        const end = std.mem.indexOfScalar(u8, value, ';') orelse value.len;
        const media_type = std.mem.trim(u8, value[0..end], " \t");

        if (media_type.len > "application/+json".len and
            std.ascii.startsWithIgnoreCase(media_type, "application/") and
            std.ascii.endsWithIgnoreCase(media_type, "+json"))
        {
            return .json;
        }

        var main_buffer: [33]u8 = undefined;
        if (media_type.len < 8 or media_type.len > main_buffer.len) {
            return .unknown;
        }
        const main = std.ascii.lowerString(&main_buffer, media_type);
        const hash = std.hash.Fnv1a_32.hash(main);

        if ((hash == comptime std.hash.Fnv1a_32.hash("text/plain")) and std.mem.eql(u8, main, "text/plain")) return .text;
        if ((hash == comptime std.hash.Fnv1a_32.hash("text/html")) and std.mem.eql(u8, main, "text/html")) return .html;
        if ((hash == comptime std.hash.Fnv1a_32.hash("text/css")) and std.mem.eql(u8, main, "text/css")) return .css;
        if ((hash == comptime std.hash.Fnv1a_32.hash("application/javascript")) and std.mem.eql(u8, main, "application/javascript")) return .js;
        if ((hash == comptime std.hash.Fnv1a_32.hash("application/xml")) and std.mem.eql(u8, main, "application/xml")) return .xml;
        if ((hash == comptime std.hash.Fnv1a_32.hash("application/json")) and std.mem.eql(u8, main, "application/json")) return .json;
        if ((hash == comptime std.hash.Fnv1a_32.hash("application/vnd.msgpack")) and std.mem.eql(u8, main, "application/vnd.msgpack")) return .msgpack;
        if ((hash == comptime std.hash.Fnv1a_32.hash("application/msgpack")) and std.mem.eql(u8, main, "application/msgpack")) return .msgpack;
        if ((hash == comptime std.hash.Fnv1a_32.hash("application/x-msgpack")) and std.mem.eql(u8, main, "application/x-msgpack")) return .msgpack;
        if ((hash == comptime std.hash.Fnv1a_32.hash("application/cbor")) and std.mem.eql(u8, main, "application/cbor")) return .cbor;
        if ((hash == comptime std.hash.Fnv1a_32.hash("application/yaml")) and std.mem.eql(u8, main, "application/yaml")) return .yaml;
        if ((hash == comptime std.hash.Fnv1a_32.hash("image/png")) and std.mem.eql(u8, main, "image/png")) return .png;
        if ((hash == comptime std.hash.Fnv1a_32.hash("image/jpeg")) and std.mem.eql(u8, main, "image/jpeg")) return .jpeg;
        if ((hash == comptime std.hash.Fnv1a_32.hash("image/webp")) and std.mem.eql(u8, main, "image/webp")) return .webp;
        if ((hash == comptime std.hash.Fnv1a_32.hash("image/gif")) and std.mem.eql(u8, main, "image/gif")) return .gif;
        if ((hash == comptime std.hash.Fnv1a_32.hash("image/svg+xml")) and std.mem.eql(u8, main, "image/svg+xml")) return .svg;
        if ((hash == comptime std.hash.Fnv1a_32.hash("image/x-icon")) and std.mem.eql(u8, main, "image/x-icon")) return .ico;
        if ((hash == comptime std.hash.Fnv1a_32.hash("video/mp4")) and std.mem.eql(u8, main, "video/mp4")) return .mp4;
        if ((hash == comptime std.hash.Fnv1a_32.hash("video/webm")) and std.mem.eql(u8, main, "video/webm")) return .webm;
        if ((hash == comptime std.hash.Fnv1a_32.hash("audio/mpeg")) and std.mem.eql(u8, main, "audio/mpeg")) return .mp3;
        if ((hash == comptime std.hash.Fnv1a_32.hash("audio/wav")) and std.mem.eql(u8, main, "audio/wav")) return .wav;
        if ((hash == comptime std.hash.Fnv1a_32.hash("audio/ogg")) and std.mem.eql(u8, main, "audio/ogg")) return .ogg;
        if ((hash == comptime std.hash.Fnv1a_32.hash("font/woff")) and std.mem.eql(u8, main, "font/woff")) return .woff;
        if ((hash == comptime std.hash.Fnv1a_32.hash("font/woff2")) and std.mem.eql(u8, main, "font/woff2")) return .woff2;
        if ((hash == comptime std.hash.Fnv1a_32.hash("text/event-stream")) and std.mem.eql(u8, main, "text/event-stream")) return .event_stream;
        if ((hash == comptime std.hash.Fnv1a_32.hash("application/x-www-form-urlencoded")) and std.mem.eql(u8, main, "application/x-www-form-urlencoded")) return .form;
        if ((hash == comptime std.hash.Fnv1a_32.hash("multipart/form-data")) and std.mem.eql(u8, main, "multipart/form-data")) return .multipart_form;
        if ((hash == comptime std.hash.Fnv1a_32.hash("font/ttf")) and std.mem.eql(u8, main, "font/ttf")) return .ttf;
        if ((hash == comptime std.hash.Fnv1a_32.hash("application/wasm")) and std.mem.eql(u8, main, "application/wasm")) return .wasm;
        if ((hash == comptime std.hash.Fnv1a_32.hash("application/pdf")) and std.mem.eql(u8, main, "application/pdf")) return .pdf;

        return .unknown;
    }

    pub fn fromExtension(value: []const u8) ContentType {
        if (value.len == 0) {
            return .unknown;
        }

        const name = if (value[0] == '.') value[1..] else value;
        const hash = std.hash.Fnv1a_32.hash(name);

        if (name.len < 2) {
            return .unknown;
        }

        if ((hash == comptime std.hash.Fnv1a_32.hash("txt")) and std.mem.eql(u8, name, "txt")) return .text;
        if ((hash == comptime std.hash.Fnv1a_32.hash("html")) and std.mem.eql(u8, name, "html")) return .html;
        if ((hash == comptime std.hash.Fnv1a_32.hash("htm")) and std.mem.eql(u8, name, "htm")) return .html;
        if ((hash == comptime std.hash.Fnv1a_32.hash("css")) and std.mem.eql(u8, name, "css")) return .css;
        if ((hash == comptime std.hash.Fnv1a_32.hash("js")) and std.mem.eql(u8, name, "js")) return .js;
        if ((hash == comptime std.hash.Fnv1a_32.hash("mjs")) and std.mem.eql(u8, name, "mjs")) return .js;
        if ((hash == comptime std.hash.Fnv1a_32.hash("xml")) and std.mem.eql(u8, name, "xml")) return .xml;
        if ((hash == comptime std.hash.Fnv1a_32.hash("json")) and std.mem.eql(u8, name, "json")) return .json;
        if ((hash == comptime std.hash.Fnv1a_32.hash("cbor")) and std.mem.eql(u8, name, "cbor")) return .cbor;
        if ((hash == comptime std.hash.Fnv1a_32.hash("yaml")) and std.mem.eql(u8, name, "yaml")) return .yaml;
        if ((hash == comptime std.hash.Fnv1a_32.hash("png")) and std.mem.eql(u8, name, "png")) return .png;
        if ((hash == comptime std.hash.Fnv1a_32.hash("jpg")) and std.mem.eql(u8, name, "jpg")) return .jpeg;
        if ((hash == comptime std.hash.Fnv1a_32.hash("jpeg")) and std.mem.eql(u8, name, "jpeg")) return .jpeg;
        if ((hash == comptime std.hash.Fnv1a_32.hash("webp")) and std.mem.eql(u8, name, "webp")) return .webp;
        if ((hash == comptime std.hash.Fnv1a_32.hash("gif")) and std.mem.eql(u8, name, "gif")) return .gif;
        if ((hash == comptime std.hash.Fnv1a_32.hash("svg")) and std.mem.eql(u8, name, "svg")) return .svg;
        if ((hash == comptime std.hash.Fnv1a_32.hash("ico")) and std.mem.eql(u8, name, "ico")) return .ico;
        if ((hash == comptime std.hash.Fnv1a_32.hash("mp4")) and std.mem.eql(u8, name, "mp4")) return .mp4;
        if ((hash == comptime std.hash.Fnv1a_32.hash("webm")) and std.mem.eql(u8, name, "webm")) return .webm;
        if ((hash == comptime std.hash.Fnv1a_32.hash("mp3")) and std.mem.eql(u8, name, "mp3")) return .mp3;
        if ((hash == comptime std.hash.Fnv1a_32.hash("wav")) and std.mem.eql(u8, name, "wav")) return .wav;
        if ((hash == comptime std.hash.Fnv1a_32.hash("ogg")) and std.mem.eql(u8, name, "ogg")) return .ogg;
        if ((hash == comptime std.hash.Fnv1a_32.hash("woff")) and std.mem.eql(u8, name, "woff")) return .woff;
        if ((hash == comptime std.hash.Fnv1a_32.hash("woff2")) and std.mem.eql(u8, name, "woff2")) return .woff2;
        if ((hash == comptime std.hash.Fnv1a_32.hash("ttf")) and std.mem.eql(u8, name, "ttf")) return .ttf;
        if ((hash == comptime std.hash.Fnv1a_32.hash("wasm")) and std.mem.eql(u8, name, "wasm")) return .wasm;
        if ((hash == comptime std.hash.Fnv1a_32.hash("pdf")) and std.mem.eql(u8, name, "pdf")) return .pdf;

        return .unknown;
    }

    pub fn toContentType(self: ContentType) []const u8 {
        return switch (self) {
            .text => "text/plain; charset=UTF-8",
            .html => "text/html; charset=UTF-8",
            .css => "text/css; charset=UTF-8",
            .js => "application/javascript; charset=UTF-8",
            .xml => "application/xml; charset=UTF-8",
            .json => "application/json; charset=UTF-8",
            .msgpack => "application/vnd.msgpack",
            .cbor => "application/cbor",
            .yaml => "application/yaml; charset=UTF-8",
            .png => "image/png",
            .jpeg => "image/jpeg",
            .webp => "image/webp",
            .gif => "image/gif",
            .svg => "image/svg+xml",
            .ico => "image/x-icon",
            .mp4 => "video/mp4",
            .webm => "video/webm",
            .mp3 => "audio/mpeg",
            .wav => "audio/wav",
            .ogg => "audio/ogg",
            .woff => "font/woff",
            .woff2 => "font/woff2",
            .ttf => "font/ttf",
            .wasm => "application/wasm",
            .pdf => "application/pdf",
            .event_stream => "text/event-stream",
            .form => "application/x-www-form-urlencoded",
            .multipart_form => "multipart/form-data",
            .unknown => "application/octet-stream",
        };
    }
};

test "ContentType: parse from Content-Type" {
    try std.testing.expectEqual(ContentType.text, ContentType.fromContentType("text/plain"));
    try std.testing.expectEqual(ContentType.text, ContentType.fromContentType("TEXT/PLAIN"));
    try std.testing.expectEqual(ContentType.jpeg, ContentType.fromContentType("image/jpeg"));
    try std.testing.expectEqual(ContentType.json, ContentType.fromContentType("application/json; charset=UTF-8"));
    try std.testing.expectEqual(ContentType.form, ContentType.fromContentType("application/x-www-form-urlencoded; charset=UTF-8"));
    try std.testing.expectEqual(ContentType.unknown, ContentType.fromContentType(""));
}

test "ContentType: JSON and MessagePack variants" {
    const cases = [_]struct { []const u8, ContentType }{
        .{ "application/json", .json },
        .{ "Application/JSON; charset=utf-8", .json },
        .{ "application/json ; charset=utf-8", .json },
        .{ "application/problem+json", .json },
        .{ "application/vnd.api+json ; charset=utf-8", .json },
        .{ "application/vnd.example.some-long-name.v3+json", .json },
        .{ "application/+json", .unknown },
        .{ "text/json+json", .unknown },
        .{ "application/vnd.msgpack", .msgpack },
        .{ "application/vnd.msgpack ; x=y", .msgpack },
        .{ "application/msgpack", .msgpack },
        .{ "Application/X-MsgPack", .msgpack },
        .{ "text/plain", .text },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case[1], ContentType.fromContentType(case[0]));
    }
}

test "ContentType: parse from file extension" {
    try std.testing.expectEqual(ContentType.text, ContentType.fromExtension("txt"));
    try std.testing.expectEqual(ContentType.text, ContentType.fromExtension(".txt"));
    try std.testing.expectEqual(ContentType.jpeg, ContentType.fromExtension(".jpg"));
    try std.testing.expectEqual(ContentType.jpeg, ContentType.fromExtension(".jpeg"));
    try std.testing.expectEqual(ContentType.unknown, ContentType.fromExtension(""));
}

pub const ContentEncoding = enum {
    identity,
    gzip,
    deflate,
    unknown,

    pub fn fromString(value: []const u8) ContentEncoding {
        if (std.ascii.eqlIgnoreCase(value, "gzip")) return .gzip;
        if (std.ascii.eqlIgnoreCase(value, "x-gzip")) return .gzip;
        if (std.ascii.eqlIgnoreCase(value, "deflate")) return .deflate;
        if (std.ascii.eqlIgnoreCase(value, "identity")) return .identity;
        return .unknown;
    }
};

/// Whether the request's `Accept-Encoding` (RFC 9110 §12.5.3) lets a
/// response be sent gzipped: gzip, or failing that `*`, listed without
/// `q=0`. A field sent on several lines is one list.
pub fn acceptsGzip(headers: *const Headers) bool {
    return acceptsEncoding(headers, "gzip");
}

/// `acceptsGzip` for any content coding, by its registered name. `x-gzip`
/// counts as gzip.
pub fn acceptsEncoding(headers: *const Headers, name: []const u8) bool {
    var wildcard = false;
    var fields = headers.iterator();
    while (fields.next()) |field| {
        if (!std.ascii.eqlIgnoreCase(field.key, "Accept-Encoding")) continue;
        var it = std.mem.splitScalar(u8, field.value, ',');
        while (it.next()) |item| {
            var parts = std.mem.splitScalar(u8, item, ';');
            const coding = std.mem.trim(u8, parts.first(), " \t");
            var accepted = true;
            while (parts.next()) |part| {
                const param = std.mem.trim(u8, part, " \t");
                if (param.len >= 2 and (param[0] == 'q' or param[0] == 'Q') and param[1] == '=') {
                    accepted = !isZeroQuality(std.mem.trim(u8, param[2..], " \t"));
                }
            }
            if (std.ascii.eqlIgnoreCase(coding, name)) return accepted;
            if (std.ascii.eqlIgnoreCase(name, "gzip") and std.ascii.eqlIgnoreCase(coding, "x-gzip")) return accepted;
            if (std.mem.eql(u8, coding, "*")) wildcard = accepted;
        }
    }
    return wildcard;
}

/// "0", "0.", "0.0" up to "0.000".
fn isZeroQuality(value: []const u8) bool {
    if (value.len == 0 or value[0] != '0') return false;
    if (value.len == 1) return true;
    if (value[1] != '.') return false;
    for (value[2..]) |ch| if (ch != '0') return false;
    return true;
}

fn testAcceptsGzip(values: []const []const u8) !bool {
    var headers = try Headers.init(std.testing.allocator, 4);
    defer headers.deinit(std.testing.allocator);
    try headers.add("Host", "example.com");
    for (values) |value| try headers.add("Accept-Encoding", value);
    return acceptsGzip(&headers);
}

test "acceptsGzip" {
    try std.testing.expect(try testAcceptsGzip(&.{"gzip"}));
    try std.testing.expect(try testAcceptsGzip(&.{"deflate, gzip;q=0.5, br"}));
    try std.testing.expect(try testAcceptsGzip(&.{"x-gzip"}));
    try std.testing.expect(try testAcceptsGzip(&.{"GZIP ; Q=1"}));
    try std.testing.expect(try testAcceptsGzip(&.{"*"}));
    try std.testing.expect(try testAcceptsGzip(&.{"br, *;q=0.1"}));
    try std.testing.expect(!try testAcceptsGzip(&.{""}));
    try std.testing.expect(!try testAcceptsGzip(&.{"identity"}));
    try std.testing.expect(!try testAcceptsGzip(&.{"deflate, br"}));
    try std.testing.expect(!try testAcceptsGzip(&.{"gzip;q=0"}));
    try std.testing.expect(!try testAcceptsGzip(&.{"gzip;q=0.000"}));
    try std.testing.expect(!try testAcceptsGzip(&.{"*, gzip;q=0"}));
    try std.testing.expect(!try testAcceptsGzip(&.{"*;q=0"}));
    try std.testing.expect(try testAcceptsGzip(&.{"gzip;q=0.001"}));
    try std.testing.expect(try testAcceptsGzip(&.{ "br", "gzip" }));
    try std.testing.expect(!try testAcceptsGzip(&.{ "*", "gzip;q=0" }));
    try std.testing.expect(!try testAcceptsGzip(&.{}));
}

test "ContentEncoding: fromString" {
    try std.testing.expectEqual(ContentEncoding.identity, ContentEncoding.fromString("identity"));
    try std.testing.expectEqual(ContentEncoding.gzip, ContentEncoding.fromString("gzip"));
    try std.testing.expectEqual(ContentEncoding.gzip, ContentEncoding.fromString("x-gzip"));
    try std.testing.expectEqual(ContentEncoding.gzip, ContentEncoding.fromString("GZIP"));
    try std.testing.expectEqual(ContentEncoding.deflate, ContentEncoding.fromString("deflate"));
    try std.testing.expectEqual(ContentEncoding.unknown, ContentEncoding.fromString("br"));
    try std.testing.expectEqual(ContentEncoding.unknown, ContentEncoding.fromString("zstd"));
}

test "Headers: remove" {
    var headers = try Headers.init(std.testing.allocator, 8);
    defer headers.deinit(std.testing.allocator);

    try headers.put("Content-Type", "application/json");
    try headers.put("Host", "example.com");
    try headers.add("X-Tag", "a");
    try headers.add("X-Tag", "b");

    // Case-insensitive, and every copy goes.
    try std.testing.expectEqual(@as(usize, 1), headers.remove("content-type"));
    try std.testing.expectEqual(@as(?[]const u8, null), headers.get("Content-Type"));
    try std.testing.expectEqual(@as(usize, 2), headers.remove("X-Tag"));
    try std.testing.expectEqual(@as(usize, 0), headers.remove("X-Tag"));
    try std.testing.expectEqual(@as(usize, 0), headers.remove("Never-Set"));

    // What is left keeps its order and its values.
    try std.testing.expectEqual(@as(usize, 1), headers.count());
    try std.testing.expectEqualStrings("example.com", headers.get("Host").?);
}

test "Headers: remove compacts so later entries stay reachable" {
    var headers = try Headers.init(std.testing.allocator, 8);
    defer headers.deinit(std.testing.allocator);

    try headers.put("A", "1");
    try headers.put("B", "2");
    try headers.put("C", "3");
    _ = headers.remove("A");

    try std.testing.expectEqualStrings("2", headers.get("B").?);
    try std.testing.expectEqualStrings("3", headers.get("C").?);

    var it = headers.iterator();
    try std.testing.expectEqualStrings("B", it.next().?.key);
    try std.testing.expectEqualStrings("C", it.next().?.key);
    try std.testing.expectEqual(@as(?Headers.Iterator.Entry, null), it.next());
}
/// Checks `jsonStringify`, and `jsonWrite` when json.zig is built in.
fn expectJson(expected: []const u8, value: anytype) !void {
    var buf: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try std.json.Stringify.value(value, .{}, &out);
    try std.testing.expectEqualStrings(expected, out.buffered());
    if (build_options.json) {
        out = .fixed(&buf);
        try json_lib.encode(value, &out);
        try std.testing.expectEqualStrings(expected, out.buffered());
    }
}

fn expectMsgpack(expected: []const u8, value: anytype) !void {
    var buf: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try msgpack_lib.encode(value, &out);
    try std.testing.expectEqualSlices(u8, expected, out.buffered());
}

test "Headers: JSON" {
    var headers = try Headers.init(std.testing.allocator, 8);
    defer headers.deinit(std.testing.allocator);

    try headers.put("Host", "example.com");
    try headers.put("Accept", "*/*");
    try expectJson(
        \\{"Host":"example.com","Accept":"*/*"}
    , headers);
}

test "Headers: JSON groups a repeated name into an array" {
    var headers = try Headers.init(std.testing.allocator, 8);
    defer headers.deinit(std.testing.allocator);

    try headers.add("Host", "example.com");
    try headers.add("X-Tag", "a");
    try headers.add("X-Tag", "b");
    try headers.add("X-Tag", "c");
    // The array is written where the name first appeared, and the name is
    // never repeated as a second key.
    try expectJson(
        \\{"Host":"example.com","X-Tag":["a","b","c"]}
    , headers);
}

test "Headers: JSON groups case-insensitively" {
    var headers = try Headers.init(std.testing.allocator, 8);
    defer headers.deinit(std.testing.allocator);

    try headers.add("X-Tag", "a");
    try headers.add("x-tag", "b");
    try expectJson(
        \\{"X-Tag":["a","b"]}
    , headers);
}

test "Headers: JSON escapes names and values" {
    var headers = try Headers.init(std.testing.allocator, 8);
    defer headers.deinit(std.testing.allocator);

    try headers.put("X-Quote", "a\"b");
    try expectJson(
        \\{"X-Quote":"a\"b"}
    , headers);
}

test "Headers: JSON of an empty map" {
    const headers: Headers = .{};
    try expectJson("{}", headers);
}

test "Headers: msgpackWrite groups a repeated name into an array" {
    if (comptime !build_options.msgpack) return error.SkipZigTest;
    var headers = try Headers.init(std.testing.allocator, 8);
    defer headers.deinit(std.testing.allocator);

    try headers.add("Host", "a.b");
    try headers.add("X-Tag", "a");
    try headers.add("x-tag", "b");
    try expectMsgpack(&.{
        0x82, // map of 2
        0xa4,
        'H',
        'o',
        's',
        't',
        0xa3,
        'a',
        '.',
        'b',
        0xa5, 'X', '-', 'T', 'a', 'g', 0x92, 0xa1, 'a', 0xa1, 'b', // array of 2
    }, headers);

    const empty: Headers = .{};
    try expectMsgpack(&.{0x80}, empty);
}

test "Params: msgpackWrite" {
    if (comptime !build_options.msgpack) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var params: Params = .{};
    try params.put(arena.allocator(), "a", "1");
    try expectMsgpack(&.{ 0x81, 0xa1, 'a', 0xa1, '1' }, params);
}

test "Params: JSON" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var params: Params = .{};
    try params.put(arena.allocator(), "a", "1");
    try expectJson(
        \\{"a":"1"}
    , params);

    const empty: Params = .{};
    try expectJson("{}", empty);
}
