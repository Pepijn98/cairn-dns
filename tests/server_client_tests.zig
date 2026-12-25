const std = @import("std");
const testing = std.testing;
const dns = @import("dns");

const MockServer = struct {
    const Mode = enum { normal, fail, large, silent };
    mode: Mode = .normal,

    fn handle(self: *MockServer, arena: std.mem.Allocator, query: dns.Message, _: dns.RequestContext) anyerror!dns.Message {
        switch (self.mode) {
            .fail => return error.DelegateBoom,
            .silent => {
                std.Thread.sleep(200 * std.time.ns_per_ms);
                return error.Timeout;
            },
            .large => {
                const answers = try arena.alloc(dns.Record, 40);
                for (answers, 0..) |*rec, i| {
                    rec.* = .{
                        .name = "big.example",
                        .ttl = 60,
                        .data = .{ .a = .{ 10, 0, 0, @intCast(i) } },
                    };
                }
                return ok(arena, query, answers);
            },
            .normal => {},
        }

        if (query.questions.len == 0) return dns.server.errorResponse(query, .format_error);
        const q = query.questions[0];

        if (dns.protocol.namesEqual(q.name, "wrong.test")) {
            const questions = try arena.dupe(dns.Question, query.questions);
            questions[0].type = .aaaa;
            return .{ .header = .{ .id = query.header.id, .options = .{ .qr = true } }, .questions = questions };
        }
        if (dns.protocol.namesEqual(q.name, "refused.test")) return dns.server.errorResponse(query, .refused);
        if (dns.protocol.namesEqual(q.name, "empty.test")) return ok(arena, query, &.{});
        if (dns.protocol.namesEqual(q.name, "alias.test")) return ok(arena, query, &.{
            .{ .name = "other.test", .ttl = 1, .data = .{ .a = .{ 1, 2, 3, 4 } } },
            .{ .name = "alias.test", .ttl = 1, .data = .{ .cname = "real.test" } },
            .{ .name = "real.test", .class = .ch, .ttl = 1, .data = .{ .a = .{ 1, 2, 3, 5 } } },
            .{ .name = "real.test", .ttl = 1, .data = .{ .a = .{ 127, 0, 0, 1 } } },
        });
        if (q.type == .a and dns.protocol.namesEqual(q.name, "test.local")) {
            return ok(arena, query, &.{.{ .name = q.name, .ttl = 300, .data = .{ .a = .{ 127, 0, 0, 1 } } }});
        }
        if (q.type == .aaaa and dns.protocol.namesEqual(q.name, "tcp.test")) {
            return ok(arena, query, &.{.{ .name = q.name, .ttl = 300, .data = .{ .aaaa = .{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 } } }});
        }
        if (q.type == .a and dns.protocol.namesEqual(q.name, "multi.example")) {
            return ok(arena, query, &.{
                .{ .name = q.name, .ttl = 300, .data = .{ .a = .{ 192, 168, 0, 1 } } },
                .{ .name = q.name, .ttl = 300, .data = .{ .a = .{ 192, 168, 0, 2 } } },
            });
        }
        if (q.type == .a and dns.protocol.namesEqual(q.name, "both.test")) {
            return ok(arena, query, &.{.{ .name = q.name, .ttl = 300, .data = .{ .a = .{ 10, 0, 0, 1 } } }});
        }
        if (q.type == .a and dns.protocol.namesEqual(q.name, "raw.test")) {
            return ok(arena, query, &.{.{ .name = q.name, .ttl = 300, .data = .{ .a = .{ 8, 8, 8, 8 } } }});
        }
        if (q.type == .txt and dns.protocol.namesEqual(q.name, "example.com")) {
            const txt = try dns.Txt.encodeAlloc(arena, &.{"v=spf1"});
            return ok(arena, query, &.{.{ .name = q.name, .ttl = 60, .data = .{ .txt = txt } }});
        }
        if (q.type == .mx and dns.protocol.namesEqual(q.name, "example.com")) {
            return ok(arena, query, &.{.{ .name = q.name, .ttl = 60, .data = .{ .mx = .{ .preference = 10, .exchange = "mail.example.com" } } }});
        }
        if (q.type == .cname and dns.protocol.namesEqual(q.name, "www.example.com")) {
            return ok(arena, query, &.{.{ .name = q.name, .ttl = 60, .data = .{ .cname = "example.com" } }});
        }
        if (q.type == .ns and dns.protocol.namesEqual(q.name, "example.com")) {
            return ok(arena, query, &.{
                .{ .name = q.name, .ttl = 3600, .data = .{ .ns = "elliott.ns.cloudflare.com" } },
                .{ .name = q.name, .ttl = 3600, .data = .{ .ns = "hera.ns.cloudflare.com" } },
            });
        }
        if (q.type == .soa and dns.protocol.namesEqual(q.name, "example.com")) {
            return ok(arena, query, &.{.{ .name = q.name, .ttl = 3600, .data = .{ .soa = .{
                .mname = "elliott.ns.cloudflare.com",
                .rname = "dns.cloudflare.com",
                .serial = 12345,
                .refresh = 10000,
                .retry = 2400,
                .expire = 604800,
                .minimum = 1800,
            } } }});
        }
        if (q.type == .srv and dns.protocol.namesEqual(q.name, "_caldavs._tcp.example.com")) {
            return ok(arena, query, &.{.{ .name = q.name, .ttl = 300, .data = .{ .srv = .{ .priority = 0, .weight = 0, .port = 8443, .target = "cal.example.com" } } }});
        }
        if (q.type == .ptr and dns.protocol.namesEqual(q.name, "4.4.8.8.in-addr.arpa")) {
            return ok(arena, query, &.{.{ .name = q.name, .ttl = 300, .data = .{ .ptr = "dns.google" } }});
        }
        if (q.type == .ptr and dns.protocol.namesEqual(q.name, "222.222.67.208.in-addr.arpa")) {
            return ok(arena, query, &.{
                .{ .name = q.name, .ttl = 300, .data = .{ .ptr = "dns.opendns.com" } },
                .{ .name = q.name, .ttl = 300, .data = .{ .ptr = "dns.sse.cisco.com" } },
                .{ .name = q.name, .ttl = 300, .data = .{ .ptr = "resolver1.opendns.com" } },
                .{ .name = q.name, .ttl = 300, .data = .{ .ptr = "dns.umbrella.com" } },
            });
        }
        if (q.type == .ptr and dns.protocol.namesEqual(q.name, "0.3.0.0.2.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.7.2.c.0.3.0.5.0.1.0.0.2.ip6.arpa")) {
            return ok(arena, query, &.{.{ .name = q.name, .ttl = 300, .data = .{ .ptr = "j.root-servers.net" } }});
        }

        return dns.server.errorResponse(query, .name_error);
    }

    fn ok(arena: std.mem.Allocator, query: dns.Message, answers: []const dns.Record) !dns.Message {
        return .{
            .header = .{ .id = query.header.id, .options = .{ .qr = true } },
            .questions = query.questions,
            .answers = try arena.dupe(dns.Record, answers),
        };
    }
};

test "Server start and stop" {
    var mock = MockServer{};
    var srv = dns.Server.init(testing.allocator, .{ .host = "127.0.0.1", .port = 0, .tcp = false }, dns.Handler.init(&mock, MockServer.handle));
    defer srv.deinit();
    try srv.start();
    try testing.expect(srv.udp_port != null);
    srv.stop();
}

test "Simple NXDOMAIN query over UDP" {
    const allocator = testing.allocator;
    var mock = MockServer{};
    var srv = dns.Server.init(allocator, .{ .host = "127.0.0.1", .port = 0, .tcp = false }, dns.Handler.init(&mock, MockServer.handle));
    defer srv.deinit();
    try srv.start();

    const c = try dns.Client.connectIp(allocator, "127.0.0.1", srv.udp_port.?, .udp);
    defer c.deinit();

    var resp = try c.query("test.example", .a, .{});
    defer resp.deinit();
    try testing.expectEqual(dns.Rcode.name_error, resp.value.header.options.rcode);
}

test "UDP A lookup, multiple records, raw query, and NXDOMAIN" {
    const allocator = testing.allocator;
    var mock = MockServer{};
    var srv = dns.Server.init(allocator, .{ .host = "127.0.0.1", .port = 0, .tcp = false }, dns.Handler.init(&mock, MockServer.handle));
    defer srv.deinit();
    try srv.start();

    const c = try dns.Client.connectIp(allocator, "127.0.0.1", srv.udp_port.?, .udp);
    defer c.deinit();

    const single = try c.lookupA("test.local", 80);
    defer allocator.free(single);
    try testing.expectEqual(@as(usize, 1), single.len);
    try testing.expectEqual(@as(u16, 80), single[0].getPort());

    const multi = try c.lookupA("multi.example", 80);
    defer allocator.free(multi);
    try testing.expectEqual(@as(usize, 2), multi.len);

    var raw = try c.query("raw.test", .a, .{});
    defer raw.deinit();
    try testing.expect(raw.value.header.options.qr);
    try testing.expectEqual([4]u8{ 8, 8, 8, 8 }, raw.value.answers[0].data.a);

    var nx = try c.query("nonexistent.local", .a, .{});
    defer nx.deinit();
    try testing.expectEqual(dns.Rcode.name_error, nx.value.header.options.rcode);
}

test "TCP connect reports refusal from a bound port without a listener" {
    const posix = std.posix;
    const sock = try posix.socket(posix.AF.INET, posix.SOCK.STREAM, posix.IPPROTO.TCP);
    defer dns.net.closeSocket(sock);
    var addr = try std.net.Address.parseIp("127.0.0.1", 0);
    try posix.bind(sock, &addr.any, addr.getOsSockLen());
    addr.setPort(try dns.net.localPort(sock));

    // A client is never returned, but both attempts remain observable.
    var monitor = dns.TcpConnectMonitor{};
    try testing.expectEqual(0, monitor.stats().completed());
    try testing.expectError(error.Timeout, dns.Client.connect(testing.allocator, .{
        .server = addr,
        .transport = .tcp,
        .default_timeout_ms = 0,
        .tcp_connect_monitor = &monitor,
    }));
    const first = monitor.stats();
    try testing.expectEqual(1, first.timeout);
    try testing.expectError(error.NetworkError, dns.Client.connect(testing.allocator, .{
        .server = addr,
        .transport = .tcp,
        .default_timeout_ms = 5000,
        .tcp_connect_monitor = &monitor,
    }));
    const totals = monitor.stats();
    try testing.expectEqual(1, first.completed());
    try testing.expectEqual(2, totals.completed());
    try testing.expectEqual(0, totals.ok);
    try testing.expectEqual(1, totals.timeout);
    try testing.expectEqual(1, totals.failed);
    var writer = std.Io.Writer.Allocating.init(testing.allocator);
    defer writer.deinit();
    try monitor.writePrometheus(&writer.writer);
    for ([_][]const u8{
        "dns_client_tcp_connect_completed_total{outcome=\"timeout\"} 1\n",
        "dns_client_tcp_connect_completed_total{outcome=\"failed\"} 1\n",
        "dns_client_tcp_connect_duration_seconds_count 2\n",
    }) |line| try testing.expect(std.mem.indexOf(u8, writer.written(), line) != null);
}

test "direct TCP connects contribute once per connection and never per query" {
    var mock = MockServer{};
    var server = dns.Server.init(testing.allocator, .{ .port = 0, .udp = false }, dns.Handler.init(&mock, MockServer.handle));
    defer server.deinit();
    try server.start();
    var monitor = dns.TcpConnectMonitor{};
    for (0..2) |_| {
        const c = try dns.Client.connect(testing.allocator, .{
            .server = try std.net.Address.parseIp("127.0.0.1", server.tcp_port.?),
            .transport = .tcp,
            .tcp_connect_monitor = &monitor,
        });
        defer c.deinit();
        const initial = c.stats();
        try testing.expectEqual(1, initial.tcp_connect.ok);
        try testing.expectEqual(0, initial.queries);
        for (0..2) |_| {
            var reply = try c.query("test.local", .a, .{});
            defer reply.deinit();
        }
        const now = c.stats();
        try testing.expectEqual(2, now.completed());
        try testing.expectEqualDeep(initial.tcp_connect, now.tcp_connect);
        try testing.expectEqual(0, now.tcp_fallback.completed());
        try testing.expectEqual(0.0, now.udpTruncationPercent());
    }
    const totals = monitor.stats();
    try testing.expectEqual(2, totals.ok);
    try testing.expectEqual(2, totals.latency.count);
    try testing.expectEqual(100.0, totals.successPercent());
}

test "TCP AAAA lookup" {
    const allocator = testing.allocator;
    var mock = MockServer{};
    var srv = dns.Server.init(allocator, .{ .host = "127.0.0.1", .port = 0, .udp = false, .tcp = true }, dns.Handler.init(&mock, MockServer.handle));
    defer srv.deinit();
    try srv.start();

    const c = try dns.Client.connectIp(allocator, "127.0.0.1", srv.tcp_port.?, .tcp);
    defer c.deinit();

    const results = try c.lookupAaaa("tcp.test", 443);
    defer allocator.free(results);
    try testing.expectEqual(@as(usize, 1), results.len);
    try testing.expectEqual(@as(u16, 443), results[0].getPort());
}

test "Both UDP and TCP enabled across all record types" {
    const allocator = testing.allocator;
    var mock = MockServer{};
    var srv = dns.Server.init(allocator, .{ .host = "127.0.0.1", .port = 0 }, dns.Handler.init(&mock, MockServer.handle));
    defer srv.deinit();
    try srv.start();

    const udp_client = try dns.Client.connectIp(allocator, "127.0.0.1", srv.udp_port.?, .udp);
    defer udp_client.deinit();
    const tcp_client = try dns.Client.connectIp(allocator, "127.0.0.1", srv.tcp_port.?, .tcp);
    defer tcp_client.deinit();

    for ([_]*dns.Client{ udp_client, tcp_client }) |c| {
        const a_res = try c.lookupA("both.test", 80);
        defer allocator.free(a_res);
        try testing.expectEqual(@as(usize, 1), a_res.len);

        var txt = try c.query("example.com", .txt, .{});
        defer txt.deinit();
        try testing.expectEqualStrings("spf1", txt.value.answers[0].data.txt.get("v").?);

        var mx = try c.query("example.com", .mx, .{});
        defer mx.deinit();
        try testing.expectEqual(@as(u16, 10), mx.value.answers[0].data.mx.preference);

        var cname = try c.query("www.example.com", .cname, .{});
        defer cname.deinit();
        try testing.expectEqualStrings("example.com", cname.value.answers[0].data.cname);

        var srvs = try c.lookupSrv("_caldavs._tcp.example.com");
        defer srvs.deinit();
        try testing.expectEqual(@as(usize, 1), srvs.value.len);
        try testing.expectEqual(@as(u16, 8443), srvs.value[0].port);

        var ns = try c.lookupNs("example.com");
        defer ns.deinit();
        try testing.expectEqual(@as(usize, 2), ns.value.len);

        var soa = try c.lookupSoa("example.com");
        defer soa.deinit();
        try testing.expectEqual(@as(usize, 1), soa.value.len);
        try testing.expectEqualStrings("elliott.ns.cloudflare.com", soa.value[0].mname);
    }
}

test "IPv4 and IPv6 reverse lookups and invalid IP error" {
    const allocator = testing.allocator;
    var mock = MockServer{};
    var srv = dns.Server.init(allocator, .{ .host = "127.0.0.1", .port = 0, .tcp = false }, dns.Handler.init(&mock, MockServer.handle));
    defer srv.deinit();
    try srv.start();

    const c = try dns.Client.connectIp(allocator, "127.0.0.1", srv.udp_port.?, .udp);
    defer c.deinit();

    var ptr1 = try c.reverseIpv4("8.8.4.4");
    defer ptr1.deinit();
    try testing.expectEqual(@as(usize, 1), ptr1.value.len);
    try testing.expectEqualStrings("dns.google", ptr1.value[0]);

    var ptr_multi = try c.reverseIpv4("208.67.222.222");
    defer ptr_multi.deinit();
    try testing.expectEqual(@as(usize, 4), ptr_multi.value.len);

    var ptr6 = try c.reverseIpv6("2001:503:c27::2:30");
    defer ptr6.deinit();
    try testing.expectEqual(@as(usize, 1), ptr6.value.len);
    try testing.expectEqualStrings("j.root-servers.net", ptr6.value[0]);

    try testing.expectError(error.InvalidIpAddress, c.reverseIpv6(":::0"));
}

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
    const posix = std.posix;
    var mock = MockServer{ .mode = .large };
    var server = dns.Server.init(testing.allocator, .{ .tcp = false }, dns.Handler.init(&mock, MockServer.handle));
    defer server.deinit();

    // Reserve TCP without listening. Use the same port for the UDP responder,
    // allowing for independent Windows port exclusions on both transports.
    for (0..32) |_| {
        const sock = try posix.socket(posix.AF.INET, posix.SOCK.STREAM, posix.IPPROTO.TCP);
        defer dns.net.closeSocket(sock);
        server.config.port = std.crypto.random.intRangeAtMost(u16, 49152, 65535);
        const addr = try std.net.Address.parseIp("127.0.0.1", server.config.port);
        posix.bind(sock, &addr.any, addr.getOsSockLen()) catch |err| switch (err) {
            error.AddressInUse, error.AccessDenied => continue,
            else => return err,
        };
        server.start() catch |err| switch (err) {
            error.AddressInUse, error.AccessDenied => continue,
            else => return err,
        };
        const c = try dns.Client.createUdp(testing.allocator, addr, 5000, false);
        defer c.deinit();
        try testing.expectError(error.NetworkError, c.lookupA("big.example", 80));
        const stats = c.stats();
        try testing.expectEqual(1, stats.tcp_connect.failed);
        try testing.expectEqual(1, stats.tcp_connect.completed());
        try testing.expectEqual(1, stats.tcp_fallback.failed);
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

test "Concurrent multi-threaded TCP queries" {
    const allocator = testing.allocator;
    var mock = MockServer{};
    var srv = dns.Server.init(allocator, .{ .host = "127.0.0.1", .port = 0, .udp = false, .tcp = true }, dns.Handler.init(&mock, MockServer.handle));
    defer srv.deinit();
    try srv.start();

    const c = try dns.Client.connectIp(allocator, "127.0.0.1", srv.tcp_port.?, .tcp);
    defer c.deinit();

    const Worker = struct {
        fn run(client: *dns.Client, ok: *std.atomic.Value(usize)) void {
            for (0..4) |_| {
                const res = client.lookupAaaa("tcp.test", 0) catch return;
                defer client.allocator.free(res);
                if (res.len == 1) _ = ok.fetchAdd(1, .monotonic);
            }
        }
    };

    var ok: std.atomic.Value(usize) = .init(0);
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Worker.run, .{ c, &ok });
    for (&threads) |*t| t.join();

    try testing.expectEqual(@as(usize, 16), ok.load(.monotonic));
    const stats = c.stats();
    try testing.expectEqual(16, stats.queries);
    try testing.expectEqual(16, stats.query_types.aaaa);
    try testing.expectEqual(16, stats.outcomes.ok);
    try testing.expectEqual(16, stats.tcp.received);
    try testing.expectEqual(16, stats.tcp.sent);
    try testing.expectEqual(0, stats.in_flight);
    try testing.expectEqual(16, stats.completed());
    var samples: u64 = 0;
    for (stats.latency.buckets) |n| samples += n;
    try testing.expectEqual(16, samples);
}

test "Query timeout and cancelAll" {
    const allocator = testing.allocator;
    var mock = MockServer{ .mode = .silent };
    var srv = dns.Server.init(allocator, .{ .host = "127.0.0.1", .port = 0, .tcp = false }, dns.Handler.init(&mock, MockServer.handle));
    defer srv.deinit();
    try srv.start();

    const c = try dns.Client.connectIp(allocator, "127.0.0.1", srv.udp_port.?, .udp);
    defer c.deinit();

    try testing.expectError(error.Timeout, c.query("slow.example", .a, .{ .timeout_ms = 40 }));

    const Canceller = struct {
        fn run(client: *dns.Client) void {
            std.Thread.sleep(30 * std.time.ns_per_ms);
            client.cancelAll();
        }
    };
    const t = try std.Thread.spawn(.{}, Canceller.run, .{c});
    defer t.join();

    try testing.expectError(error.Cancelled, c.query("cancel.example", .a, .{ .timeout_ms = 5_000 }));
    const stats = c.stats();
    try testing.expectEqual(2, stats.queries);
    try testing.expectEqual(1, stats.outcomes.timeout);
    try testing.expectEqual(1, stats.outcomes.cancelled);
    try testing.expectEqual(0, stats.in_flight);
    try testing.expectEqual(0, stats.responsesFor(.no_error));
    try testing.expect(stats.latency.max_ns > 0);
}

test "validate echoed questions and distinguish DNS status, owner and class" {
    var mock = MockServer{};
    var server = dns.Server.init(testing.allocator, .{ .host = "127.0.0.1", .port = 0 }, dns.Handler.init(&mock, MockServer.handle));
    defer server.deinit();
    try server.start();
    for ([_]dns.client.Transport{ .udp, .tcp }) |transport| {
        const c = try dns.Client.connectIp(testing.allocator, "127.0.0.1", server.udp_port.?, transport);
        defer c.deinit();
        try testing.expectError(error.Timeout, c.query("wrong.test", .a, .{ .timeout_ms = 100 }));
        try testing.expectError(error.NameError, c.lookupA("absent.test", 0));
        try testing.expectError(error.Refused, c.lookupAaaa("refused.test", 0));
        const empty = try c.lookupA("empty.test", 0);
        defer testing.allocator.free(empty);
        try testing.expectEqual(@as(usize, 0), empty.len);
        const addresses = try c.lookupA("alias.test", 0);
        defer testing.allocator.free(addresses);
        try testing.expectEqual(@as(usize, 1), addresses.len);
        try testing.expectEqual([4]u8{ 127, 0, 0, 1 }, dns.net.ipv4Octets(addresses[0]));
        const stats = c.stats();
        const traffic = if (transport == .udp) stats.udp else stats.tcp;
        try testing.expectEqual(1, traffic.ignored);
        try testing.expectEqual(5, traffic.received);
        try testing.expectEqual(2, stats.responsesFor(.no_error));
        try testing.expectEqual(1, stats.responsesFor(.name_error));
        try testing.expectEqual(1, stats.responsesFor(.refused));
        try testing.expectEqual(2, stats.outcomes.ok);
        try testing.expectEqual(2, stats.outcomes.dns_error);
        try testing.expectEqual(1, stats.outcomes.timeout);
    }
}

test "duplicate explicit ID leaves original request registered" {
    const Worker = struct {
        const msg = dns.Message{ .header = .{ .id = 73 }, .questions = &.{.{ .name = "test.local", .type = .a }} };
        fn run(c: *dns.Client, ok: *bool) void {
            var response = c.send(msg, .{ .timeout_ms = 2000 }) catch return;
            defer response.deinit();
            ok.* = response.value.header.options.rcode == .server_failure;
        }
    };
    var mock = MockServer{ .mode = .silent };
    var server = dns.Server.init(testing.allocator, .{ .host = "127.0.0.1", .port = 0 }, dns.Handler.init(&mock, MockServer.handle));
    defer server.deinit();
    try server.start();
    const c = try dns.Client.connectIp(testing.allocator, "127.0.0.1", server.tcp_port.?, .tcp);
    defer c.deinit();
    var ok = false;
    {
        const t = try std.Thread.spawn(.{}, Worker.run, .{ c, &ok });
        defer t.join();
        for (0..1000) |_| {
            c.cache_mutex.lock();
            const ready = c.pending_unicast.contains(73);
            c.cache_mutex.unlock();
            if (ready) break;
            std.Thread.sleep(std.time.ns_per_ms);
        } else return error.NotRegistered;
        const before = c.stats();
        try testing.expectEqual(1, before.in_flight);
        try testing.expectEqual(0, before.completed());
        try testing.expectError(error.TransactionInUse, c.send(Worker.msg, .{}));
        const after = c.stats();
        try testing.expectEqual(1, after.outcomes.failed);
        try testing.expectEqual(2, after.peak_in_flight);
        try testing.expectEqual(after.queries, after.completed() + after.in_flight);
        try testing.expectEqual(1, before.queries);
    }
    try testing.expect(ok);
}

test "TCP EOF rejects new queries immediately" {
    var mock = MockServer{};
    var server = dns.Server.init(testing.allocator, .{ .host = "127.0.0.1", .port = 0, .udp = false }, dns.Handler.init(&mock, MockServer.handle));
    defer server.deinit();
    try server.start();
    const c = try dns.Client.connectIp(testing.allocator, "127.0.0.1", server.tcp_port.?, .tcp);
    defer c.deinit();
    var resp = try c.query("test.local", .a, .{});
    defer resp.deinit();
    server.stop();
    for (0..1000) |_| {
        if (c.disconnected.load(.acquire)) break;
        std.Thread.sleep(std.time.ns_per_ms);
    } else return error.MissedEof;
    try testing.expectError(error.ConnectionClosed, c.query("test.local", .a, .{ .timeout_ms = 100 }));
}

test "TCP timeout includes write queue and does not consume the connection" {
    var mock = MockServer{};
    var server = dns.Server.init(testing.allocator, .{ .host = "127.0.0.1", .port = 0, .udp = false }, dns.Handler.init(&mock, MockServer.handle));
    defer server.deinit();
    try server.start();
    const c = try dns.Client.connectIp(testing.allocator, "127.0.0.1", server.tcp_port.?, .tcp);
    defer c.deinit();
    const Holder = struct {
        fn hold(client: *dns.Client, ready: *std.Thread.ResetEvent) void {
            client.write_mutex.lock();
            defer client.write_mutex.unlock();
            ready.set();
            std.Thread.sleep(150 * std.time.ns_per_ms);
        }
    };
    {
        var ready: std.Thread.ResetEvent = .{};
        const t = try std.Thread.spawn(.{}, Holder.hold, .{ c, &ready });
        defer t.join();
        ready.wait();
        try testing.expectError(error.Timeout, c.query("test.local", .a, .{ .timeout_ms = 20 }));
    }
    var resp = try c.query("test.local", .a, .{});
    defer resp.deinit();
}

test "failed UDP startup rolls back TCP ownership and allows restart" {
    const addr = try std.net.Address.parseIp("127.0.0.1", 0);
    const listener = try std.posix.socket(std.posix.AF.INET, std.posix.SOCK.DGRAM, std.posix.IPPROTO.UDP);
    defer dns.net.closeSocket(listener);
    try std.posix.bind(listener, &addr.any, addr.getOsSockLen());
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
        std.Thread.sleep(std.time.ns_per_ms);
    }
}
fn expectPeerClosed(sock: std.posix.socket_t) !void {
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
    const addr = try std.net.Address.parseIp("127.0.0.1", server.tcp_port.?);
    {
        const first = try std.net.tcpConnectToAddress(addr);
        defer first.close();
        try waitForWorkers(&server, 1);
        const second = try std.net.tcpConnectToAddress(addr);
        defer second.close();
        try expectPeerClosed(second.handle);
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
    const addr = try std.net.Address.parseIp("127.0.0.1", server.tcp_port.?);
    const stream = try std.net.tcpConnectToAddress(addr);
    defer stream.close();
    try stream.writeAll(&.{0});
    try waitForWorkers(&server, 1);
    try expectPeerClosed(stream.handle);
    try waitForWorkers(&server, 0);
}
test "expired server write deadline closes the stream without a partial reply" {
    var mock = MockServer{};
    var server = dns.Server.init(testing.allocator, .{ .host = "127.0.0.1", .port = 0, .udp = false, .tcp_write_timeout_ms = 0 }, dns.Handler.init(&mock, MockServer.handle));
    defer server.deinit();
    try server.start();
    const addr = try std.net.Address.parseIp("127.0.0.1", server.tcp_port.?);
    const stream = try std.net.tcpConnectToAddress(addr);
    defer stream.close();
    const msg = dns.Message{ .questions = &.{.{ .name = "test.local", .type = .a }} };
    var buf: [512]u8 = undefined;
    const frame = try dns.protocol.encodeFrame(testing.allocator, try msg.encodeInto(&buf));
    defer testing.allocator.free(frame);
    try stream.writeAll(frame);
    try expectPeerClosed(stream.handle);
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
    std.Thread.sleep(std.time.ns_per_s);
    var next = try c.query("test.local", .a, .{ .timeout_ms = 500 });
    defer next.deinit();
}

const CooperativeHandler = struct {
    entered: std.Thread.ResetEvent = .{},
    stopped: std.atomic.Value(bool) = .init(false),
    fallback: bool,
    fn handle(self: *CooperativeHandler, _: std.mem.Allocator, q: dns.Message, ctx: dns.RequestContext) anyerror!dns.Message {
        if (self.fallback and ctx.transport == .udp) {
            return .{ .header = .{ .id = q.header.id, .options = .{ .qr = true, .tc = true } }, .questions = q.questions };
        }
        self.entered.set();
        const guard = dns.net.Deadline.init(2500);
        while (!ctx.cancelled() and guard.remaining() > 0) std.Thread.sleep(std.time.ns_per_ms);
        self.stopped.store(ctx.cancelled(), .release);
        return error.Cancelled;
    }
};

test "cancelAll propagates into an active TCP fallback and stop joins cooperative handler" {
    const Worker = struct {
        fn run(client: *dns.Client, done: *std.Thread.ResetEvent, cancelled: *bool) void {
            defer done.set();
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
    var done: std.Thread.ResetEvent = .{};
    var cancelled = false;
    const t = try std.Thread.spawn(.{}, Worker.run, .{ c, &done, &cancelled });
    defer t.join();
    try handler.entered.timedWait(2 * std.time.ns_per_s);
    const during = c.stats();
    try testing.expectEqual(1, during.in_flight);
    try testing.expectEqual(1, during.tcp_connect.ok);
    try testing.expectEqual(1, during.tcp_fallbacks);
    try testing.expectEqual(0, during.tcp_fallback.completed());
    c.cancelAll();
    try done.timedWait(std.time.ns_per_s);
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
    const c = try dns.Client.createUdp(testing.allocator, try std.net.Address.parseIp("127.0.0.1", server.udp_port.?), 500, false);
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

test "shutdown signals cooperative UDP handlers" {
    var handler = CooperativeHandler{ .fallback = false };
    var server = dns.Server.init(testing.allocator, .{ .port = 0, .tcp = false }, dns.Handler.init(&handler, CooperativeHandler.handle));
    defer server.deinit();
    try server.start();
    const c = try dns.Client.connectIp(testing.allocator, "127.0.0.1", server.udp_port.?, .udp);
    defer c.deinit();
    try testing.expectError(error.Timeout, c.query("test.local", .a, .{ .timeout_ms = 100 }));
    try handler.entered.timedWait(std.time.ns_per_s);
    server.stop();
    try testing.expect(handler.stopped.load(.acquire));
}

test "raw and parsed statistics count exact DNS bytes and survive client teardown" {
    var mock = MockServer{};
    var server = dns.Server.init(testing.allocator, .{ .port = 0 }, dns.Handler.init(&mock, MockServer.handle));
    defer server.deinit();
    try server.start();
    for ([_]dns.client.Transport{ .udp, .tcp }) |transport| {
        const msg = dns.Message{ .header = .{ .id = 42 }, .questions = &.{.{ .name = "raw.test", .type = .a }} };
        var buf: [512]u8 = undefined;
        const request_len = (try msg.encodeInto(&buf)).len;
        const snapshot: dns.ClientStats = blk: {
            const c = try dns.Client.connectIp(testing.allocator, "127.0.0.1", server.tcp_port.?, transport);
            defer c.deinit();
            const initial = c.stats();
            try testing.expectEqual(0, initial.queries);
            try testing.expectEqual(0.0, initial.latency.meanMs());
            try testing.expectEqual(0.0, initial.successPercent());
            const raw = try c.sendRaw(msg, .{});
            defer testing.allocator.free(raw);
            var parsed = try c.send(msg, .{});
            defer parsed.deinit();
            const now = c.stats();
            const traffic = if (transport == .tcp) now.tcp else now.udp;
            try testing.expectEqual(2 * request_len, traffic.bytes_sent);
            try testing.expectEqual(2 * raw.len, traffic.bytes_received);
            try testing.expectEqual(2, traffic.sent);
            try testing.expectEqual(2, now.responsesFor(.no_error));
            try testing.expect(now.qpsSince(&initial) > 0);
            try testing.expectEqual(0.0, now.qpsSince(&now));
            break :blk now;
        };
        try testing.expectEqual(2, snapshot.queries);
        try testing.expectEqual(100.0, snapshot.successPercent());
        try testing.expect(snapshot.latency.min_ns <= snapshot.latency.max_ns);
    }
}

test "TCP histograms, disjoint outcomes and UDP truncation ratio export independently" {
    var sample = dns.ClientStats{};
    try testing.expectEqual(0.0, sample.udpTruncationPercent());
    try testing.expectEqual(0.0, sample.tcp_fallback.successPercent());
    try testing.expectEqual(0.0, sample.tcp_connect.latency.percentileMs(99));
    sample.udp = .{ .received = 5, .ignored = 1 };
    sample.udp_truncated_responses = 2;
    sample.tcp_fallbacks = 2;
    sample.tcp_connect.ok = 2;
    sample.tcp_connect.latency = .{ .count = 2, .sum_ns = 120_000, .max_ns = 80_000 };
    sample.tcp_connect.latency.buckets[0] = 1;
    sample.tcp_connect.latency.buckets[1] = 1;
    sample.tcp_fallback.ok = 1;
    sample.tcp_fallback.timeout = 1;
    sample.tcp_fallback.latency = .{ .count = 2, .sum_ns = 3_000_000, .max_ns = 2_000_000 };
    sample.tcp_fallback.latency.buckets[4] = 1;
    sample.tcp_fallback.latency.buckets[5] = 1;
    try testing.expectEqual(0.08, sample.tcp_connect.latency.percentileMs(95));
    try testing.expectEqual(2.0, sample.tcp_fallback.latency.percentileMs(99));
    try testing.expectEqual(50.0, sample.tcp_fallback.successPercent());

    var writer = std.Io.Writer.Allocating.init(testing.allocator);
    defer writer.deinit();
    try sample.writePrometheus(&writer.writer);
    for ([_][]const u8{
        "dns_client_udp_truncated_responses_total 2\n",
        "dns_client_udp_truncation_ratio 0.5\n",
        "dns_client_tcp_fallbacks_total 2\n",
        "dns_client_tcp_connect_completed_total{outcome=\"ok\"} 2\n",
        "dns_client_tcp_connect_duration_seconds_bucket{le=\"0.0001\"} 2\n",
        "dns_client_tcp_connect_duration_seconds_count 2\n",
        "dns_client_tcp_fallback_completed_total{outcome=\"ok\"} 1\n",
        "dns_client_tcp_fallback_completed_total{outcome=\"timeout\"} 1\n",
        "dns_client_tcp_fallback_duration_seconds_bucket{le=\"0.001\"} 1\n",
        "dns_client_tcp_fallback_duration_seconds_bucket{le=\"+Inf\"} 2\n",
        "dns_client_tcp_fallback_duration_seconds_sum 0.003\n",
        "dns_client_tcp_fallback_duration_seconds_count 2\n",
        "dns_client_query_duration_seconds_count 0\n",
    }) |line| try testing.expectEqual(1, std.mem.count(u8, writer.written(), line));
}

test "snapshot percentiles, rates and cumulative Prometheus histogram" {
    var sample = dns.ClientStats{ .queries = 4, .elapsed_ns = 2 * std.time.ns_per_s, .in_flight = 1 };
    sample.query_types.a = 4;
    sample.outcomes.ok = 2;
    sample.outcomes.timeout = 1;
    sample.latency.count = 3;
    sample.latency.sum_ns = 550_000;
    sample.latency.max_ns = 400_000;
    sample.latency.buckets[0] = 1;
    sample.latency.buckets[1] = 1;
    sample.latency.buckets[3] = 1;
    sample.rcodes[0] = 2;
    try testing.expectEqual(2.0, sample.qpsSince(&.{}));
    try testing.expectEqual(0.1, sample.latency.percentileMs(50));
    try testing.expectEqual(0.4, sample.latency.percentileMs(95));
    try testing.expectEqual(0.0, (dns.ClientStats{}).latency.percentileMs(99));
    var writer = std.Io.Writer.Allocating.init(testing.allocator);
    defer writer.deinit();
    try sample.writePrometheus(&writer.writer);
    const text = writer.written();
    for ([_][]const u8{
        "dns_client_queries_total{type=\"A\"} 4\n",
        "dns_client_completed_total{outcome=\"timeout\"} 1\n",
        "dns_client_in_flight 1\n",
        "dns_client_responses_total{rcode=\"NOERROR\"} 2\n",
        "dns_client_query_duration_seconds_bucket{le=\"0.0001\"} 2\n",
        "dns_client_query_duration_seconds_bucket{le=\"+Inf\"} 3\n",
        "dns_client_query_duration_seconds_count 3\n",
    }) |line| try testing.expect(std.mem.indexOf(u8, text, line) != null);
    var buf: [256]u8 = undefined;
    const summary = try std.fmt.bufPrint(&buf, "{f}", .{sample});
    try testing.expect(std.mem.indexOf(u8, summary, "66.7% OK") != null);
}
