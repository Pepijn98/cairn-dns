//! Nonblocking TCP connection establishment on Windows.
const std = @import("std");
const posix = std.posix;
const ws = std.os.windows.ws2_32;
const net = @import("net.zig");

pub fn connectUntil(sock: posix.socket_t, addr: std.net.Address, deadline: net.Deadline) !void {
    if (deadline.cancelled()) return error.Cancelled;
    if (deadline.remaining() == 0) return error.Timeout;
    posix.connect(sock, &addr.any, addr.getOsSockLen()) catch |err| switch (err) {
        error.WouldBlock => return waitForConnect(sock, deadline, Winsock),
        else => return err,
    };
}

const Winsock = struct {
    const select = ws.select;
    const getSockOpt = net.getSockOpt;
};

fn waitForConnect(sock: posix.socket_t, deadline: net.Deadline, api: anytype) !void {
    while (true) {
        const timeout: ws.timeval = .{ .sec = 0, .usec = (try deadline.pollMs()) * std.time.us_per_ms };
        // select overwrites both sets, including on a timeout.
        var writable: ws.fd_set = .{ .fd_count = 1, .fd_array = undefined };
        writable.fd_array[0] = sock;
        var failed = writable;
        const count = api.select(0, null, &writable, &failed, &timeout);
        if (deadline.cancelled()) return error.Cancelled;
        if (count == ws.SOCKET_ERROR) return error.NetworkError;
        if (count == 0) continue;
        if (deadline.remaining() == 0) return error.Timeout;

        // Winsock reports a failed connect in exceptfds. Reading SO_ERROR
        // on a successful connection can stall even after write readiness.
        if (failed.fd_count != 0) {
            var status: c_int = 0;
            try api.getSockOpt(sock, posix.SOL.SOCKET, posix.SO.ERROR, std.mem.asBytes(&status));
            return switch (status) {
                @intFromEnum(ws.WinsockError.WSAECONNREFUSED) => error.ConnectionRefused,
                @intFromEnum(ws.WinsockError.WSAETIMEDOUT) => error.ConnectionTimedOut,
                else => error.NetworkError,
            };
        }
        if (writable.fd_count == 0) return error.NetworkError;
        return;
    }
}

// Simulate readiness so the fast path can be tested without latency thresholds.
const TestWinsock = struct {
    const socket: ws.SOCKET = @ptrFromInt(0x1000);
    event: enum { writable, refused, timed_out, select_error },
    timeouts: usize = 0,
    waits: usize = 0,
    status_reads: usize = 0,
    cancel: ?*std.atomic.Value(u64) = null,

    fn select(self: *TestWinsock, _: i32, _: ?*ws.fd_set, writable: *ws.fd_set, failed: *ws.fd_set, tv: *const ws.timeval) i32 {
        self.waits += 1;
        if (writable.fd_count != 1 or writable.fd_array[0] != socket or
            failed.fd_count != 1 or failed.fd_array[0] != socket) return ws.SOCKET_ERROR;
        if (tv.sec != 0 or tv.usec <= 0 or tv.usec > 25_000) return ws.SOCKET_ERROR;
        writable.fd_count = 0;
        failed.fd_count = 0;
        if (self.waits <= self.timeouts) return 0;
        if (self.cancel) |epoch| epoch.store(1, .release);
        switch (self.event) {
            .writable => writable.fd_count = 1,
            .refused => failed.fd_count = 1,
            .timed_out => {
                // Error readiness must win even if the socket is also writable.
                writable.fd_count = 1;
                failed.fd_count = 1;
                return 2;
            },
            .select_error => return ws.SOCKET_ERROR,
        }
        return 1;
    }

    fn getSockOpt(self: *TestWinsock, sock: ws.SOCKET, level: i32, opt: u32, bytes: []u8) !void {
        self.status_reads += 1;
        try std.testing.expect(sock == socket and level == posix.SOL.SOCKET and opt == posix.SO.ERROR);
        const status: ws.WinsockError = if (self.event == .timed_out) .WSAETIMEDOUT else .WSAECONNREFUSED;
        std.mem.bytesAsValue(c_int, bytes[0..@sizeOf(c_int)]).* = @intFromEnum(status);
    }
};

test "TCP connect resets both sets after a poll timeout and skips SO_ERROR on success" {
    var api = TestWinsock{ .event = .writable, .timeouts = 2 };
    try waitForConnect(TestWinsock.socket, net.Deadline.init(5000), &api);
    try std.testing.expectEqual(3, api.waits);
    try std.testing.expectEqual(0, api.status_reads);
}

test "TCP connect reads SO_ERROR only for an exceptional socket" {
    var refused = TestWinsock{ .event = .refused };
    try std.testing.expectError(error.ConnectionRefused, waitForConnect(TestWinsock.socket, net.Deadline.init(5000), &refused));
    try std.testing.expectEqual(1, refused.status_reads);
    var failed = TestWinsock{ .event = .select_error };
    try std.testing.expectError(error.NetworkError, waitForConnect(TestWinsock.socket, net.Deadline.init(5000), &failed));
    try std.testing.expectEqual(0, failed.status_reads);
}

test "TCP connect does not treat an exceptional writable socket as success" {
    var api = TestWinsock{ .event = .timed_out };
    try std.testing.expectError(error.ConnectionTimedOut, waitForConnect(TestWinsock.socket, net.Deadline.init(5000), &api));
    try std.testing.expectEqual(1, api.status_reads);
}

test "TCP connect honors expiration before waiting and cancellation during readiness" {
    var epoch = std.atomic.Value(u64).init(0);
    var api = TestWinsock{ .event = .writable, .cancel = &epoch };
    try std.testing.expectError(error.Timeout, waitForConnect(TestWinsock.socket, net.Deadline.init(0), &api));
    try std.testing.expectEqual(0, api.waits);
    var deadline = net.Deadline.init(5000);
    deadline.generation = &epoch;
    try std.testing.expectError(error.Cancelled, waitForConnect(TestWinsock.socket, deadline, &api));
    try std.testing.expectEqual(1, api.waits);
}
