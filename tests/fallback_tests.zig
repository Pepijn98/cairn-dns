const rt = dns.net.runtime;
const std = @import("std");
const testing = std.testing;
const dns = @import("dns");
const MockServer = @import("support/mock_server.zig").MockServer;
const CooperativeHandler = @import("support/mock_server.zig").CooperativeHandler;
const RefusedTcp = @import("support/refused_tcp.zig").RefusedTcp;

test "UDP truncation sets TC flag and handler error returns SERVFAIL" {
    const allocator = testing.allocator;
    var mock = MockServer{ .mode = .large };
    var srv = dns.Server.init(allocator, .{ .host = "127.0.0.1", .port = 0, .max_udp_size = 512 }, dns.Handler.init(&mock, MockServer.handle));
    defer srv.deinit();
    try srv.start();

    const udp_client = try dns.Client.connectIp(allocator, "127.0.0.1", srv.udp_port.?, .udp);
    defer udp_client.deinit();
    const tcp_client = try dns.Client.connectIp(allocator, "127.0.0.1", srv.tcp_port.?, .tcp);
    defer tcp_client.deinit();

    var trunc = try udp_client.query("big.example", .a, .{});
    defer trunc.deinit();
    try testing.expect(trunc.value.header.options.tc);
    try testing.expectEqual(@as(usize, 0), trunc.value.answers.len);

    var full = try tcp_client.query("big.example", .a, .{});
    defer full.deinit();
    try testing.expect(!full.value.header.options.tc);
    try testing.expectEqual(@as(usize, 40), full.value.answers.len);

    const fallback = try udp_client.lookupA("big.example", 80);
    defer allocator.free(fallback);
    try testing.expectEqual(@as(usize, 40), fallback.len);

    mock.mode = .fail;
    try testing.expectError(error.ServerFailure, udp_client.lookupA("fail.example", 80));
    var udp_err = try udp_client.query("fail.example", .a, .{});
    defer udp_err.deinit();
    try testing.expectEqual(dns.Rcode.server_failure, udp_err.value.header.options.rcode);

    var tcp_err = try tcp_client.query("fail.example", .a, .{});
    defer tcp_err.deinit();
    try testing.expectEqual(dns.Rcode.server_failure, tcp_err.value.header.options.rcode);

    const stats = udp_client.stats();
    try testing.expectEqual(4, stats.queries);
    try testing.expectEqual(4, stats.query_types.a);
    try testing.expectEqual(4, stats.completed());
    try testing.expectEqual(1, stats.outcomes.ok);
    try testing.expectEqual(1, stats.outcomes.truncated);
    try testing.expectEqual(2, stats.outcomes.dns_error);
    try testing.expectEqual(25.0, stats.successPercent());
    try testing.expectEqual(4, stats.udp.sent);
    try testing.expectEqual(4, stats.udp.received);
    try testing.expectEqual(1, stats.tcp_fallbacks);
    try testing.expectEqual(1, stats.tcp.sent);
    try testing.expectEqual(1, stats.tcp.received);
    try testing.expectEqual(2, stats.truncated_responses);
    try testing.expectEqual(2, stats.udp_truncated_responses);
    try testing.expectEqual(50.0, stats.udpTruncationPercent());
    try testing.expectEqual(1, stats.tcp_connect.ok);
    try testing.expectEqual(1, stats.tcp_connect.completed());
    try testing.expectEqual(1, stats.tcp_fallback.ok);
    try testing.expectEqual(1, stats.tcp_fallback.completed());
    try testing.expectEqual(100.0, stats.tcp_fallback.successPercent());
    try testing.expect(stats.tcp_connect.latency.sum_ns <= stats.tcp_fallback.latency.sum_ns);
    try testing.expect(stats.tcp_fallback.latency.sum_ns <= stats.latency.max_ns);
    try testing.expectEqual(3, stats.responsesFor(.no_error));
    try testing.expectEqual(2, stats.responsesFor(.server_failure));
    try testing.expectEqual(2, tcp_client.stats().queries);
    try testing.expectEqual(0, tcp_client.stats().tcp_fallbacks);
}

test "a refused fallback counts against both TCP phases without a TCP send" {
    var mock = MockServer{ .mode = .large };
    var server = dns.Server.init(testing.allocator, .{ .tcp = false }, dns.Handler.init(&mock, MockServer.handle));
    defer server.deinit();

    // Sample both transports together because Windows can exclude different
    // port ranges for UDP and TCP. Only retry fixture setup.
    for (0..32) |_| {
        server.config.port = rt.random.intRangeAtMost(u16, 49152, 65535);
        const refused = RefusedTcp.init(server.config.port) catch |err| switch (err) {
            error.AddressInUse, error.AccessDenied => continue,
            else => return err,
        };
        defer refused.deinit();
        server.start() catch |err| switch (err) {
            error.AddressInUse, error.AccessDenied => continue,
            else => return err,
        };
        const c = try dns.Client.createUdp(testing.allocator, refused.address, 5000, false);
        defer c.deinit();
        try testing.expectError(error.NetworkError, c.lookupA("big.example", 80));
        const stats = c.stats();
        try testing.expectEqual(1, stats.tcp_connect.failed);
        try testing.expectEqual(0, stats.tcp_connect.timeout);
        try testing.expectEqual(1, stats.tcp_connect.completed());
        try testing.expectEqual(1, stats.tcp_fallback.failed);
        try testing.expectEqual(0, stats.tcp_fallback.timeout);
        try testing.expectEqual(1, stats.tcp_fallback.completed());
        try testing.expectEqual(1, stats.tcp_fallbacks);
        try testing.expectEqual(0, stats.tcp.sent);
        try testing.expectEqual(1, stats.outcomes.failed);
        try testing.expectEqual(100.0, stats.udpTruncationPercent());
        return;
    }
    return error.NoAvailablePort;
}

test "UDP truncation excludes ignored packets and truncated TCP replies" {
    const Handler = struct {
        fn handle(_: *@This(), _: std.mem.Allocator, q: dns.Message, ctx: dns.RequestContext) !dns.Message {
            const name = q.questions[0].name;
            var reply = dns.server.errorResponse(q, .no_error);
            if (dns.protocol.namesEqual(name, "normal.test")) return reply;
            if (dns.protocol.namesEqual(name, "wrong.test")) reply.header.id ^= 1;
            if (ctx.transport == .tcp and dns.protocol.namesEqual(name, "fail.test"))
                return dns.server.errorResponse(q, .server_failure);
            reply.header.options.tc = true;
            return reply;
        }
    };
    var handler = Handler{};
    var server = dns.Server.init(testing.allocator, .{ .port = 0 }, dns.Handler.init(&handler, Handler.handle));
    defer server.deinit();
    try server.start();
    const c = try dns.Client.connectIp(testing.allocator, "127.0.0.1", server.udp_port.?, .udp);
    defer c.deinit();
    try testing.expectError(error.Timeout, c.query("wrong.test", .a, .{ .timeout_ms = 150 }));
    try testing.expectEqual(0.0, c.stats().udpTruncationPercent());
    var reply = try c.query("normal.test", .a, .{});
    defer reply.deinit();
    try testing.expectError(error.TruncatedResponse, c.lookupA("twice.test", 80));
    try testing.expectError(error.ServerFailure, c.lookupA("fail.test", 80));
    const stats = c.stats();
    try testing.expectEqual(4, stats.udp.received);
    try testing.expectEqual(1, stats.udp.ignored);
    try testing.expectEqual(3, stats.truncated_responses);
    try testing.expectEqual(2, stats.udp_truncated_responses);
    try testing.expectApproxEqAbs(200.0 / 3.0, stats.udpTruncationPercent(), 0.0001);
    try testing.expectEqual(2, stats.tcp_connect.ok);
    try testing.expectEqual(2, stats.tcp_fallback.failed);
    try testing.expectEqual(2, stats.tcp_fallback.completed());
    try testing.expectEqual(1, stats.outcomes.truncated);
    try testing.expectEqual(1, stats.outcomes.dns_error);
    try testing.expectEqual(4, stats.completed());
}

test "cancelAll propagates into an active TCP fallback and stop joins cooperative handler" {
    const Worker = struct {
        fn run(client: *dns.Client, done: *std.Io.Event, cancelled: *bool) void {
            defer done.set(rt.io);
            const addresses = client.lookupA("test.local", 80) catch |err| {
                cancelled.* = err == error.Cancelled;
                return;
            };
            client.allocator.free(addresses);
        }
    };
    var handler = CooperativeHandler{ .fallback = true };
    var server = dns.Server.init(testing.allocator, .{ .port = 0 }, dns.Handler.init(&handler, CooperativeHandler.handle));
    defer server.deinit();
    try server.start();
    const c = try dns.Client.connectIp(testing.allocator, "127.0.0.1", server.udp_port.?, .udp);
    defer c.deinit();
    var done: std.Io.Event = .unset;
    var cancelled = false;
    const t = try std.Thread.spawn(.{}, Worker.run, .{ c, &done, &cancelled });
    defer t.join();
    try handler.entered.waitTimeout(rt.io, rt.timeout(2 * std.time.ns_per_s));
    const during = c.stats();
    try testing.expectEqual(1, during.in_flight);
    try testing.expectEqual(1, during.tcp_connect.ok);
    try testing.expectEqual(1, during.tcp_fallbacks);
    try testing.expectEqual(0, during.tcp_fallback.completed());
    c.cancelAll();
    try done.waitTimeout(rt.io, rt.timeout(std.time.ns_per_s));
    try testing.expect(cancelled);
    const stats = c.stats();
    try testing.expectEqual(1, stats.queries);
    try testing.expectEqual(1, stats.tcp_fallbacks);
    try testing.expectEqual(1, stats.tcp.sent);
    try testing.expectEqual(1, stats.tcp_fallback.cancelled);
    try testing.expectEqual(0, stats.tcp_fallback.failed);
    try testing.expectEqual(1, stats.tcp_fallback.completed());
    try testing.expectEqualDeep(during.tcp_connect, stats.tcp_connect);
    try testing.expectEqual(1, stats.outcomes.cancelled);
    try testing.expectEqual(0, stats.in_flight);
    // A new request on the same client uses the next generation.
    var fresh = try c.query("test.local", .a, .{ .timeout_ms = 500 });
    defer fresh.deinit();
    try testing.expect(fresh.value.header.options.tc);
    server.stop();
    try testing.expect(handler.stopped.load(.acquire));
    try testing.expectEqual(@as(usize, 0), server.tcpWorkerCount());
}

test "a TCP response timeout is a fallback timeout, not a connection timeout" {
    var handler = CooperativeHandler{ .fallback = true };
    var server = dns.Server.init(testing.allocator, .{ .port = 0 }, dns.Handler.init(&handler, CooperativeHandler.handle));
    defer server.deinit();
    try server.start();
    const c = try dns.Client.createUdp(testing.allocator, try std.Io.net.IpAddress.parse("127.0.0.1", server.udp_port.?), 500, false);
    defer c.deinit();
    try testing.expectError(error.Timeout, c.lookupA("test.local", 80));
    const stats = c.stats();
    try testing.expect(handler.entered.isSet());
    try testing.expectEqual(1, stats.outcomes.timeout);
    try testing.expectEqual(1, stats.tcp_connect.ok);
    try testing.expectEqual(0, stats.tcp_connect.timeout);
    try testing.expectEqual(1, stats.tcp_fallback.timeout);
    try testing.expectEqual(1, stats.tcp_fallback.completed());
    try testing.expectEqual(0, stats.tcp_fallback.failed);
    try testing.expectEqual(0.0, stats.tcp_fallback.successPercent());
}
