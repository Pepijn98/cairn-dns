const std = @import("std");
const testing = std.testing;
const dns = @import("dns");
const MockServer = @import("support/mock_server.zig").MockServer;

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
