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

    // Let the OS choose a usable TCP port. Windows can exclude different
    // ports for UDP, so retry setup if the same port is unavailable there.
    for (0..32) |_| {
        const refused = RefusedTcp.init(0) catch |err| switch (err) {
            error.AddressInUse, error.AccessDenied => continue,
            else => return err,
        };
        defer refused.deinit();
        server.config.port = refused.address.getPort();
        server.start() catch |err| switch (err) {
            error.AddressInUse, error.AccessDenied => continue,
            else => return err,
        };
        try testing.expectEqual(refused.address.getPort(), server.udp_port.?);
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

// Script the TCP peer directly so framing and matching are exercised through
// the public typed UDP lookup, including its original metrics and deadline.
const WirePeer = struct {
    const sockets = dns.net.sockets;
    const Socket = sockets.socket_t;
    const Scenario = enum { replies, malformed, eof, close, timeout };

    fn read(sock: Socket, bytes: []u8) !void {
        var offset: usize = 0;
        while (offset < bytes.len) {
            if (!try dns.net.waitReadable(sock, 3000)) return error.Timeout;
            const n = try dns.net.recv(sock, bytes[offset..], 0);
            if (n == 0) return error.ConnectionClosed;
            offset += n;
        }
    }

    fn listen(server: *dns.Server) !Socket {
        // TCP and UDP port exclusions can differ, especially on Windows.
        for (0..32) |_| {
            const sock = try sockets.socket(sockets.AF.INET, sockets.SOCK.STREAM, sockets.IPPROTO.TCP);
            var owned = true;
            defer if (owned) dns.net.closeSocket(sock);
            try sockets.bind(sock, .{ .ip4 = .loopback(0) });
            try sockets.listen(sock, 1);
            server.config.port = try dns.net.localPort(sock);
            server.start() catch |err| switch (err) {
                error.AddressInUse, error.AccessDenied => continue,
                else => return err,
            };
            owned = false;
            return sock;
        }
        return error.NoAvailablePort;
    }

    const Caller = struct {
        done: std.Io.Event = .unset,
        failure: ?anyerror = null,

        fn run(self: *Caller, c: *dns.Client) void {
            defer self.done.set(rt.io);
            const addresses = c.lookupA("big.example", 53) catch |err| {
                self.failure = err;
                return;
            };
            defer c.allocator.free(addresses);
            if (addresses.len != 1 or !std.mem.eql(u8, &dns.net.ipv4Octets(addresses[0]), &.{ 192, 0, 2, 9 }))
                self.failure = error.UnexpectedAnswer;
        }
    };

    fn exercise(scenario: Scenario) !void {
        var mock = MockServer{ .mode = .large };
        var server = dns.Server.init(testing.allocator, .{ .tcp = false }, dns.Handler.init(&mock, MockServer.handle));
        defer server.deinit();
        const listener = try listen(&server);
        defer dns.net.closeSocket(listener);
        const c = try dns.Client.createUdp(testing.allocator, .{ .ip4 = .loopback(server.udp_port.?) }, if (scenario == .timeout) 750 else 5000, false);
        defer c.deinit();
        var caller = Caller{};
        const thread = try std.Thread.spawn(.{}, Caller.run, .{ &caller, c });
        defer {
            c.close();
            thread.join();
        }
        try testing.expect(try dns.net.waitReadable(listener, 3000));
        var peer: std.Io.net.IpAddress = undefined;
        const sock = try sockets.accept(listener, &peer, 0);
        var open = true;
        defer if (open) dns.net.closeSocket(sock);
        var buf: [512]u8 = undefined;
        try read(sock, buf[0..2]);
        const size = std.mem.readInt(u16, buf[0..2], .big);
        try testing.expect(size <= buf.len);
        try read(sock, buf[0..size]);
        var query = try dns.Message.parse(testing.allocator, buf[0..size]);
        defer query.deinit();

        var received: usize = 0;
        switch (scenario) {
            .replies, .malformed => {
                var response = dns.server.errorResponse(query.value, .no_error);
                response.answers = &.{
                    .{ .name = "other.example", .ttl = 30, .data = .{ .a = .{ 192, 0, 2, 1 } } },
                    .{ .name = "big.example", .ttl = 30, .data = .{ .a = .{ 192, 0, 2, 9 } } },
                };
                if (scenario == .replies) {
                    response.header.id ^= 1;
                    const wrong_id = try dns.protocol.encodeFrame(testing.allocator, try response.encodeInto(&buf));
                    defer testing.allocator.free(wrong_id);
                    response.header.id ^= 1;
                    response.questions = &.{.{ .name = "big.example", .type = .aaaa }};
                    const wrong_question = try dns.protocol.encodeFrame(testing.allocator, try response.encodeInto(&buf));
                    defer testing.allocator.free(wrong_question);
                    response.questions = query.value.questions;
                    try dns.net.sendAll(sock, wrong_id);
                    try dns.net.sendAll(sock, wrong_question);
                    received += wrong_id.len + wrong_question.len - 4;
                }
                const packet = try response.encodeInto(&buf);
                const len = packet.len - @as(usize, @intFromBool(scenario == .malformed));
                const frame = try dns.protocol.encodeFrame(testing.allocator, packet[0..len]);
                defer testing.allocator.free(frame);
                try dns.net.sendAll(sock, frame[0..1]);
                rt.sleep(5 * std.time.ns_per_ms);
                try dns.net.sendAll(sock, frame[1..7]);
                rt.sleep(5 * std.time.ns_per_ms);
                try dns.net.sendAll(sock, frame[7..]);
                received += len;
            },
            .eof => {
                try dns.net.sendAll(sock, &.{ 0, 32, 0 });
                dns.net.closeSocket(sock);
                open = false;
            },
            .close, .timeout => {
                try dns.net.sendAll(sock, &.{0});
                if (scenario == .close) c.close();
            },
        }
        try caller.done.waitTimeout(rt.io, rt.timeout(2 * std.time.ns_per_s));
        const stats = c.stats();
        try testing.expectEqual(1, stats.completed());
        try testing.expectEqual(0, stats.in_flight);
        try testing.expectEqual(1, stats.tcp_connect.ok);
        try testing.expectEqual(1, stats.tcp_fallback.completed());
        try testing.expectEqual(1, stats.tcp.sent);
        try testing.expectEqual(size, stats.tcp.bytes_sent);
        try testing.expectEqual(received, stats.tcp.bytes_received);
        try testing.expectEqualDeep(dns.TcpPoolStats{}, stats.pool);
        switch (scenario) {
            .replies => {
                if (caller.failure) |err| return err;
                try testing.expectEqual(3, stats.tcp.received);
                try testing.expectEqual(2, stats.tcp.ignored);
                try testing.expectEqual(1, stats.tcp_fallback.ok);
            },
            .malformed, .eof => {
                try testing.expect((caller.failure orelse return error.ExpectedFailure) == if (scenario == .eof) error.ConnectionClosed else error.TruncatedData);
                try testing.expectEqual(1, stats.tcp_fallback.failed);
            },
            .close => {
                try testing.expect((caller.failure orelse return error.ExpectedFailure) == error.Cancelled);
                try testing.expectEqual(1, stats.tcp_fallback.cancelled);
            },
            .timeout => {
                try testing.expect((caller.failure orelse return error.ExpectedFailure) == error.Timeout);
                try testing.expectEqual(1, stats.tcp_fallback.timeout);
            },
        }
    }
};

test "fresh fallback ignores mismatches, assembles split frames and filters owners" {
    try WirePeer.exercise(.replies);
}

test "fresh fallback distinguishes malformed DNS from EOF mid-frame" {
    try WirePeer.exercise(.malformed);
    try WirePeer.exercise(.eof);
}

test "fresh fallback cancels or times out with a partial length prefix" {
    try WirePeer.exercise(.close);
    try WirePeer.exercise(.timeout);
}
