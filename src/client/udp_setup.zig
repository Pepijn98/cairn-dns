//! Unicast UDP setup owns each socket until its first and only send.
//! Keep the write outside the retry loop, even when it reports SystemResources.
const rt = @import("../runtime.zig");
const std = @import("std");
const core = @import("core.zig");
const net = @import("../net.zig");
const Socket = @import("../socket.zig").socket_t;
const Stop = std.atomic.Value(bool);

pub const Native = struct {
    fn create(_: Native, server: std.Io.net.IpAddress) core.Error!Socket {
        const posix = @import("../socket.zig");
        const sock = posix.socket(posix.family(&server), posix.SOCK.DGRAM | posix.SOCK.NONBLOCK, posix.IPPROTO.UDP) catch |err| return core.socketError(err);
        net.disableUdpConnReset(sock);
        return sock;
    }

    fn connect(_: Native, sock: Socket, server: std.Io.net.IpAddress, deadline: net.Deadline) core.Error!void {
        net.connectUntil(sock, server, deadline) catch |err| return core.ioError(err);
    }

    fn close(_: Native, sock: Socket) void {
        net.closeSocket(sock);
    }

    fn wait(_: Native, ns: u64) void {
        rt.sleep(ns);
    }

    fn write(_: Native, sock: Socket, bytes: []const u8, deadline: net.Deadline, stop: *const Stop) core.Error!void {
        net.writeUntil(sock, bytes, null, deadline, stop, false) catch |err| return core.ioError(err);
    }
};

fn check(stop: *const Stop, deadline: net.Deadline) core.Error!void {
    if (stop.load(.acquire) or deadline.cancelled()) return error.Cancelled;
    if (deadline.remaining() == 0) return error.Timeout;
}

fn attempt(io: anytype, server: std.Io.net.IpAddress, deadline: net.Deadline) core.Error!Socket {
    const sock = try io.create(server);
    errdefer io.close(sock);
    try io.connect(sock, server, deadline);
    return sock;
}

fn open(io: anytype, client: *core.Client, deadline: net.Deadline, stop: *const Stop) core.Error!Socket {
    var retries: u8 = 0;
    var resource_errors: u16 = 0; // Initial attempt plus up to 255 retries.
    errdefer if (resource_errors != 0) core.meter(client).recordUdpSetup(resource_errors, retries, false);
    try check(stop, deadline);
    while (true) {
        const sock = attempt(io, client.server, deadline) catch |err| {
            if (err != error.SystemResources) return err;
            resource_errors += 1;
            try check(stop, deadline);
            if (retries == client.udp_socket_retries) return err;
            if (retries != 0) {
                io.wait(@min(std.time.ns_per_ms, deadline.remaining()));
                try check(stop, deadline);
            }
            retries += 1;
            continue;
        };
        if (retries != 0) core.meter(client).recordUdpSetup(resource_errors, retries, true);
        return sock;
    }
}

pub fn send(io: anytype, client: *core.Client, bytes: []const u8, deadline: net.Deadline, stop: *const Stop) core.Error!Socket {
    const sock = try open(io, client, deadline, stop);
    errdefer io.close(sock);
    try io.write(sock, bytes, deadline, stop);
    core.meter(client).sent(.udp, bytes.len);
    return sock;
}

const testing = std.testing;

// Simulate socket handles and faults without changing production clients or
// relying on OS port allocation. Each successful create must own a new handle.
const Fake = struct {
    creation_errors: u8 = 0,
    connect_errors: u8 = 0,
    terminal: ?core.Error = null,
    write_error: ?core.Error = null,
    cancel_on_connect: ?*Stop = null,
    cancel_on_wait: ?*std.atomic.Value(u64) = null,
    creates: usize = 0,
    connects: usize = 0,
    closes: usize = 0,
    writes: usize = 0,
    live: ?Socket = null,
    wait_ns: u64 = 0,
    expire_on_wait: ?net.Deadline = null,

    fn create(self: *Fake, _: std.Io.net.IpAddress) core.Error!Socket {
        std.debug.assert(self.live == null);
        self.creates += 1;
        if (self.creation_errors > 0) {
            self.creation_errors -= 1;
            return error.SystemResources;
        }
        const sock: Socket = if (net.is_windows) @ptrFromInt(self.creates * 16) else @intCast(self.creates);
        self.live = sock;
        return sock;
    }

    fn connect(self: *Fake, sock: Socket, _: std.Io.net.IpAddress, _: net.Deadline) core.Error!void {
        std.debug.assert(self.live == sock);
        self.connects += 1;
        if (self.cancel_on_connect) |stop| stop.store(true, .release);
        if (self.connect_errors > 0) {
            self.connect_errors -= 1;
            return error.SystemResources;
        }
        if (self.terminal) |err| return err;
    }

    fn close(self: *Fake, sock: Socket) void {
        std.debug.assert(self.live == sock);
        self.live = null;
        self.closes += 1;
    }

    fn wait(self: *Fake, ns: u64) void {
        self.wait_ns += ns;
        if (self.expire_on_wait) |deadline| {
            while (deadline.remaining() != 0) rt.sleep(std.time.ns_per_ms);
        }
        if (self.cancel_on_wait) |epoch| _ = epoch.fetchAdd(1, .acq_rel);
    }

    fn write(self: *Fake, sock: Socket, _: []const u8, _: net.Deadline, _: *const Stop) core.Error!void {
        std.debug.assert(self.live == sock);
        self.writes += 1;
        if (self.write_error) |err| return err;
    }

    fn run(self: *Fake, client: *core.Client, deadline: net.Deadline, stop: *const Stop) !void {
        const sock = try send(self, client, "query", deadline, stop);
        self.close(sock);
    }
};

fn testClient(retries: u8) !*core.Client {
    return core.Client.connect(testing.allocator, .{
        .server = try std.Io.net.IpAddress.parse("127.0.0.1", 53),
        .udp_socket_retries = retries,
    });
}

test "UDP socket recovery closes each failed socket and sends only once" {
    const stop = Stop.init(false);
    for (0..3) |errors| {
        const client = try testClient(2);
        defer client.deinit();
        var io = Fake{ .connect_errors = @intCast(errors) };
        try io.run(client, net.Deadline.init(1000), &stop);
        try testing.expectEqual(errors + 1, io.creates);
        try testing.expectEqual(io.creates, io.closes);
        try testing.expectEqual(if (errors == 2) @as(u64, std.time.ns_per_ms) else 0, io.wait_ns);
        try testing.expectEqual(1, io.writes);
        try testing.expectEqual(1, client.stats().udp.sent);
        try testing.expectEqual(5, client.stats().udp.bytes_sent);
        const s = client.stats();
        try testing.expectEqual(errors, s.udp_socket_resource_errors);
        try testing.expectEqual(errors, s.udp_socket_retries);
        try testing.expectEqual(@as(u64, @intFromBool(errors != 0)), s.udp_socket_recoveries);
        try testing.expectEqual(0, s.udp_socket_retry_failures);
        try testing.expectEqual(if (errors == 0) @as(f64, 0) else 100, s.udpSocketRecoveryPercent());
    }
}

test "UDP creation failures share the retry limit with connect failures" {
    const client = try testClient(2);
    defer client.deinit();
    const stop = Stop.init(false);
    var io = Fake{ .creation_errors = 1, .connect_errors = 2 };
    try testing.expectError(error.SystemResources, io.run(client, net.Deadline.init(1000), &stop));
    const s = client.stats();
    try testing.expectEqual(3, s.udp_socket_resource_errors);
    try testing.expectEqual(2, s.udp_socket_retries);
    try testing.expectEqual(0, s.udp_socket_recoveries);
    try testing.expectEqual(1, s.udp_socket_retry_failures);
    try testing.expectEqual(3, io.creates);
    try testing.expectEqual(2, io.closes);
    try testing.expectEqual(0, io.writes);
    try testing.expectEqual(0, client.stats().udp.sent);
}

test "UDP setup respects disabled retries and propagates unrelated errors" {
    const stop = Stop.init(false);
    for ([_]u8{ 0, 2 }) |limit| {
        const client = try testClient(limit);
        defer client.deinit();
        const err: core.Error = if (limit == 0) error.SystemResources else error.NetworkError;
        var io = Fake{ .terminal = err };
        try testing.expectError(err, io.run(client, net.Deadline.init(1000), &stop));
        const s = client.stats();
        try testing.expectEqual(@as(u64, @intFromBool(limit == 0)), s.udp_socket_resource_errors);
        try testing.expectEqual(0, s.udp_socket_retries + s.udp_socket_recoveries + s.udp_socket_retry_failures);
        try testing.expectEqual(1, io.creates);
        try testing.expectEqual(1, io.closes);
        try testing.expectEqual(0, io.writes);
    }
}

test "UDP send failures are never retried" {
    const client = try testClient(2);
    defer client.deinit();
    const stop = Stop.init(false);
    var io = Fake{ .write_error = error.SystemResources };
    try testing.expectError(error.SystemResources, io.run(client, net.Deadline.init(1000), &stop));
    try testing.expectEqual(1, io.creates);
    try testing.expectEqual(1, io.closes);
    try testing.expectEqual(1, io.writes);
    try testing.expectEqual(0, client.stats().udp.sent);
    try testing.expectEqual(0, client.stats().udp_socket_resource_errors);
}

test "UDP setup observes the original timeout, pending cancellation and operation generation" {
    const client = try testClient(2);
    defer client.deinit();
    var stop = Stop.init(false);
    var io = Fake{ .connect_errors = 2, .cancel_on_connect = &stop };
    try testing.expectError(error.Timeout, io.run(client, net.Deadline.init(0), &stop));
    try testing.expectEqual(0, io.creates);
    try testing.expectError(error.Cancelled, io.run(client, net.Deadline.init(1000), &stop));
    try testing.expectEqual(1, io.closes);
    stop.store(false, .release);
    io = .{ .connect_errors = 2, .cancel_on_wait = &client.cancel_epoch };
    try testing.expectError(error.Cancelled, io.run(client, core.operation(client).deadline, &stop));
    try testing.expectEqual(2, io.creates);
    try testing.expectEqual(2, io.closes);
    try testing.expectEqual(0, io.writes);
}

test "UDP backoff cannot start another socket after the lookup expires" {
    const client = try testClient(2);
    defer client.deinit();
    const stop = Stop.init(false);
    const deadline = net.Deadline.init(50);
    var io = Fake{ .connect_errors = 2, .expire_on_wait = deadline };
    try testing.expectError(error.Timeout, io.run(client, deadline, &stop));
    try testing.expectEqual(2, io.creates);
    try testing.expectEqual(2, io.closes);
    try testing.expectEqual(0, io.writes);
}

test "UDP health counts one outcome per retried setup and snapshots remain independent" {
    const client = try testClient(2);
    defer client.deinit();
    const stop = Stop.init(false);
    var io = Fake{ .creation_errors = 1, .connect_errors = 1 };
    try io.run(client, net.Deadline.init(1000), &stop);
    const first = client.stats();
    io = .{ .connect_errors = 1, .terminal = error.NetworkError };
    try testing.expectError(error.NetworkError, io.run(client, net.Deadline.init(1000), &stop));
    const s = client.stats();
    try testing.expectEqual(100.0, first.udpSocketRecoveryPercent());
    try testing.expectEqual(50.0, s.udpSocketRecoveryPercent());
    try testing.expectEqual(1, s.udp.sent);
    var out = std.Io.Writer.Allocating.init(testing.allocator);
    defer out.deinit();
    try s.writePrometheus(&out.writer);
    for ([_][]const u8{
        "dns_client_udp_socket_resource_errors_total 3\n",
        "dns_client_udp_socket_retries_total 3\n",
        "dns_client_udp_socket_recoveries_total 1\n",
        "dns_client_udp_socket_retry_failures_total 1\n",
    }) |line| try testing.expectEqual(1, std.mem.count(u8, out.written(), line));
}
