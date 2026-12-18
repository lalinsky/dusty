//! How many connections a server has open, against the most it may have,
//! and the accept loops asleep until one closes.

const std = @import("std");

pub const ConnectionSlots = struct {
    /// The most connections open at once, or null for no limit.
    max: ?u32,
    /// One word, so a loop that says it is waiting and then sleeps on the
    /// value it left cannot miss a release: the release either changed the
    /// word first, and the sleep returns at once, or sees the waiter.
    state: std.atomic.Value(State) = .init(.{}),

    const State = packed struct(u32) {
        count: u24 = 0,
        waiters: u8 = 0,
    };

    /// The largest `max` there is room to count to.
    pub const max_count = std.math.maxInt(@FieldType(State, "count"));
    /// The most tasks that can wait at once.
    pub const max_waiters = std.math.maxInt(@FieldType(State, "waiters"));

    pub fn count(self: *const ConnectionSlots) u32 {
        return self.state.load(.acquire).count;
    }

    /// Blocks while every slot is taken. A free slot is not held for the
    /// caller; `acquire` is what takes one.
    pub fn waitForFree(self: *ConnectionSlots, io: std.Io) std.Io.Cancelable!void {
        const max = self.max orelse return;
        if (self.state.load(.acquire).count < max) return;

        var state = self.startWaiting();
        defer self.stopWaiting();
        while (state.count >= max) {
            try io.futexWait(State, &self.state.raw, state);
            state = self.state.load(.acquire);
        }
    }

    /// Takes a slot, waiting for one when all are taken.
    pub fn acquire(self: *ConnectionSlots, io: std.Io) std.Io.Cancelable!void {
        const max = self.max orelse {
            _ = self.state.fetchAdd(.{ .count = 1 }, .acq_rel);
            return;
        };
        var state = self.state.load(.acquire);
        while (true) {
            if (state.count >= max) {
                try self.waitForFree(io);
                state = self.state.load(.acquire);
                continue;
            }
            var taken = state;
            taken.count += 1;
            state = self.state.cmpxchgWeak(state, taken, .acq_rel, .acquire) orelse return;
        }
    }

    /// Gives a slot back and wakes everyone waiting. Waking one is not
    /// enough: it may be an accept loop that goes back to blocking in
    /// `accept` on an idle listener, while another holds a connection it
    /// cannot serve until it is woken.
    pub fn release(self: *ConnectionSlots, io: std.Io) void {
        const was = self.state.fetchSub(.{ .count = 1 }, .acq_rel);
        if (was.waiters != 0) io.futexWake(State, &self.state.raw, std.math.maxInt(u32));
    }

    /// Sleeps until a slot is given back or `timeout` passes, whichever is
    /// first. Can also return early for no reason.
    pub fn waitForRelease(self: *ConnectionSlots, io: std.Io, timeout: std.Io.Timeout) std.Io.Cancelable!void {
        const state = self.startWaiting();
        defer self.stopWaiting();
        try io.futexWaitTimeout(State, &self.state.raw, state, timeout);
    }

    /// Returns the value to sleep on.
    fn startWaiting(self: *ConnectionSlots) State {
        var state = self.state.fetchAdd(.{ .waiters = 1 }, .acq_rel);
        state.waiters += 1;
        return state;
    }

    fn stopWaiting(self: *ConnectionSlots) void {
        _ = self.state.fetchSub(.{ .waiters = 1 }, .acq_rel);
    }
};

fn waitUntilWaiting(slots: *ConnectionSlots, io: std.Io) !void {
    while (slots.state.load(.acquire).waiters == 0) {
        try io.sleep(.fromMilliseconds(1), .awake);
    }
}

test "ConnectionSlots: acquire at the limit waits for a release" {
    const io = std.testing.io;
    var slots: ConnectionSlots = .{ .max = 1 };
    try slots.acquire(io);

    var second = try io.concurrent(ConnectionSlots.acquire, .{ &slots, io });
    defer second.cancel(io) catch {};

    try waitUntilWaiting(&slots, io);
    try std.testing.expectEqual(1, slots.count());

    slots.release(io);
    try second.await(io);
    try std.testing.expectEqual(1, slots.count());
    try std.testing.expectEqual(0, slots.state.load(.acquire).waiters);
}

test "ConnectionSlots: a release ends waitForRelease before its timeout" {
    const io = std.testing.io;
    var slots: ConnectionSlots = .{ .max = null };
    try slots.acquire(io);

    const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } };
    var waiter = try io.concurrent(ConnectionSlots.waitForRelease, .{ &slots, io, timeout });
    defer waiter.cancel(io) catch {};

    try waitUntilWaiting(&slots, io);
    const started = std.Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds;
    slots.release(io);
    try waiter.await(io);
    const elapsed = std.Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds - started;

    try std.testing.expect(elapsed < 5 * std.time.ns_per_s);
    try std.testing.expectEqual(0, slots.count());
}
