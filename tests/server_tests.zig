const rt = dns.net.runtime;
const std = @import("std");
const testing = std.testing;
const dns = @import("dns");
const MockServer = @import("support/mock_server.zig").MockServer;
const CooperativeHandler = @import("support/mock_server.zig").CooperativeHandler;

test "Server start and stop" {
    var mock = MockServer{};
    var srv = dns.Server.init(testing.allocator, .{ .host = "127.0.0.1", .port = 0, .tcp = false }, dns.Handler.init(&mock, MockServer.handle));
    defer srv.deinit();
    try srv.start();
    try testing.expect(srv.udp_port != null);
    srv.stop();
}

test "failed UDP startup rolls back TCP ownership and allows restart" {
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    const listener = try dns.net.sockets.socket(dns.net.sockets.AF.INET, dns.net.sockets.SOCK.DGRAM, dns.net.sockets.IPPROTO.UDP);
    defer dns.net.closeSocket(listener);
    try dns.net.sockets.bind(listener, addr);
    const occupied_port = try dns.net.localPort(listener);
    var mock = MockServer{};
    var server = dns.Server.init(testing.allocator, .{ .host = "127.0.0.1", .port = occupied_port }, dns.Handler.init(&mock, MockServer.handle));
    defer server.deinit();
    if (server.start()) |_| return error.UnexpectedBind else |err| switch (err) {
        error.AddressInUse, error.AccessDenied => {},
        else => return err,
    }
    try testing.expect(server.udp_socket == null and server.tcp_socket == null);
    try testing.expect(server.udp_thread == null and server.tcp_thread == null);
    try testing.expect(server.udp_port == null and server.tcp_port == null);
    server.config.port = 0;
    try server.start();
    const port = try dns.net.localPort(server.tcp_socket.?);
    try testing.expect(port != 0 and port != occupied_port);
    try testing.expectEqual(port, try dns.net.localPort(server.udp_socket.?));
    try testing.expectEqual(port, server.tcp_port.?);
    try testing.expectEqual(port, server.udp_port.?);
}

fn waitForWorkers(server: *dns.Server, n: usize) !void {
    const deadline = dns.net.Deadline.init(2000);
    while (server.tcpWorkerCount() != n) {
        if (deadline.remaining() == 0) return error.WorkerCountTimeout;
        rt.sleep(std.time.ns_per_ms);
    }
}
fn connectPeer(addr: std.Io.net.IpAddress) !dns.net.sockets.socket_t {
    const sock = try dns.net.sockets.socket(dns.net.sockets.AF.INET, dns.net.sockets.SOCK.STREAM, dns.net.sockets.IPPROTO.TCP);
    errdefer dns.net.closeSocket(sock);
    try dns.net.sockets.connect(sock, addr);
    return sock;
}

fn expectPeerClosed(sock: dns.net.sockets.socket_t) !void {
    try testing.expect(try dns.net.waitReadable(sock, 1500));
    var buf: [1]u8 = undefined;
    const n = dns.net.recv(sock, &buf, 0) catch |err| switch (err) {
        error.ConnectionResetByPeer => return,
        else => return err,
    };
    try testing.expectEqual(@as(usize, 0), n);
}
test "connection limit rejects excess clients and reclaims slots before shutdown" {
    var mock = MockServer{};
    var server = dns.Server.init(testing.allocator, .{ .host = "127.0.0.1", .port = 0, .udp = false, .max_tcp_connections = 1 }, dns.Handler.init(&mock, MockServer.handle));
    defer server.deinit();
    try server.start();
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", server.tcp_port.?);
    {
        const first = try connectPeer(addr);
        defer dns.net.closeSocket(first);
        try waitForWorkers(&server, 1);
        const second = try connectPeer(addr);
        defer dns.net.closeSocket(second);
        try expectPeerClosed(second);
        try testing.expectEqual(@as(usize, 1), server.tcpWorkerCount());
    }
    try waitForWorkers(&server, 0);
    const client = try dns.Client.connect(testing.allocator, .{ .server = addr, .transport = .tcp, .default_timeout_ms = 1000 });
    defer client.deinit();
    var resp = try client.query("test.local", .a, .{});
    defer resp.deinit();
    try testing.expectEqual(@as(usize, 1), resp.value.answers.len);
    server.stop();
    try testing.expectEqual(@as(usize, 0), server.tcpWorkerCount());
}
test "idle deadline reclaims incomplete TCP frames" {
    var mock = MockServer{};
    var server = dns.Server.init(testing.allocator, .{ .host = "127.0.0.1", .port = 0, .udp = false, .tcp_idle_timeout_ms = 150 }, dns.Handler.init(&mock, MockServer.handle));
    defer server.deinit();
    try server.start();
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", server.tcp_port.?);
    const stream = try connectPeer(addr);
    defer dns.net.closeSocket(stream);
    try dns.net.sendAll(stream, &.{0});
    try waitForWorkers(&server, 1);
    try expectPeerClosed(stream);
    try waitForWorkers(&server, 0);
}
test "expired server write deadline closes the stream without a partial reply" {
    var mock = MockServer{};
    var server = dns.Server.init(testing.allocator, .{ .host = "127.0.0.1", .port = 0, .udp = false, .tcp_write_timeout_ms = 0 }, dns.Handler.init(&mock, MockServer.handle));
    defer server.deinit();
    try server.start();
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", server.tcp_port.?);
    const stream = try connectPeer(addr);
    defer dns.net.closeSocket(stream);
    const msg = dns.Message{ .questions = &.{.{ .name = "test.local", .type = .a }} };
    var buf: [512]u8 = undefined;
    const frame = try dns.protocol.encodeFrame(testing.allocator, try msg.encodeInto(&buf));
    defer testing.allocator.free(frame);
    try dns.net.sendAll(stream, frame);
    try expectPeerClosed(stream);
    try waitForWorkers(&server, 0);
}

test "UDP byte limit applies to both handler errors and truncated replies" {
    for ([_]MockServer.Mode{ .fail, .large }) |mode| {
        var mock = MockServer{ .mode = mode };
        var server = dns.Server.init(testing.allocator, .{ .port = 0, .tcp = false, .max_udp_size = 12 }, dns.Handler.init(&mock, MockServer.handle));
        defer server.deinit();
        try server.start();
        const c = try dns.Client.connectIp(testing.allocator, "127.0.0.1", server.udp_port.?, .udp);
        defer c.deinit();
        try testing.expectError(error.Timeout, c.query("big.example", .a, .{ .timeout_ms = 100 }));
    }
}

test "UDP rate window admits one request then drops excess work" {
    var mock = MockServer{};
    var server = dns.Server.init(testing.allocator, .{ .port = 0, .tcp = false, .max_udp_requests_per_second = 1 }, dns.Handler.init(&mock, MockServer.handle));
    defer server.deinit();
    try server.start();
    const c = try dns.Client.connectIp(testing.allocator, "127.0.0.1", server.udp_port.?, .udp);
    defer c.deinit();
    var first = try c.query("test.local", .a, .{ .timeout_ms = 500 });
    defer first.deinit();
    try testing.expectError(error.Timeout, c.query("test.local", .a, .{ .timeout_ms = 100 }));
    rt.sleep(std.time.ns_per_s);
    var next = try c.query("test.local", .a, .{ .timeout_ms = 500 });
    defer next.deinit();
}

test "shutdown signals cooperative UDP handlers" {
    var handler = CooperativeHandler{ .fallback = false };
    var server = dns.Server.init(testing.allocator, .{ .port = 0, .tcp = false }, dns.Handler.init(&handler, CooperativeHandler.handle));
    defer server.deinit();
    try server.start();
    const c = try dns.Client.connectIp(testing.allocator, "127.0.0.1", server.udp_port.?, .udp);
    defer c.deinit();
    try testing.expectError(error.Timeout, c.query("test.local", .a, .{ .timeout_ms = 100 }));
    try handler.entered.waitTimeout(rt.io, rt.timeout(std.time.ns_per_s));
    server.stop();
    try testing.expect(handler.stopped.load(.acquire));
}
