const rt = dns.net.runtime;
const std = @import("std");
const testing = std.testing;
const dns = @import("dns");
const MockServer = @import("support/mock_server.zig").MockServer;
const CooperativeHandler = @import("support/mock_server.zig").CooperativeHandler;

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

test "Concurrent multi-threaded TCP queries" {
    const allocator = testing.allocator;
    var mock = MockServer{};
    var srv = dns.Server.init(allocator, .{ .host = "127.0.0.1", .port = 0, .udp = false, .tcp = true }, dns.Handler.init(&mock, MockServer.handle));
    defer srv.deinit();
    srv.start() catch |err| {
        std.debug.print("TCP server startup (bind/listen on 127.0.0.1:0) failed: {s}\n", .{@errorName(err)});
        return err;
    };

    const port = srv.tcp_port.?;
    const c = dns.Client.connectIp(allocator, "127.0.0.1", port, .tcp) catch |err| {
        std.debug.print("TCP client connect to 127.0.0.1:{d} failed: {s}\n", .{ port, @errorName(err) });
        return err;
    };
    defer c.deinit();
    errdefer {
        const snapshot = c.stats();
        std.debug.print("TCP port={d} queries={d} sent={d} received={d} completed={d} timed_out={d} in_flight={d}\n", .{
            port,                 snapshot.queries,          snapshot.tcp.sent,  snapshot.tcp.received,
            snapshot.completed(), snapshot.outcomes.timeout, snapshot.in_flight,
        });
    }

    const Worker = struct {
        failure: ?anyerror = null,

        fn run(self: *@This(), client: *dns.Client, id: usize) void {
            for (1..5) |iteration| {
                const res = client.lookupAaaa("tcp.test", 0) catch |err| {
                    self.failure = err;
                    std.debug.print("TCP worker {d}, lookup {d} failed: {s}\n", .{ id, iteration, @errorName(err) });
                    return;
                };
                defer client.allocator.free(res);
                if (res.len != 1) {
                    self.failure = error.UnexpectedAddressCount;
                    std.debug.print("TCP worker {d}, lookup {d}: expected 1 address, found {d}\n", .{ id, iteration, res.len });
                    return;
                }
            }
        }
    };

    var workers: [4]Worker = @splat(.{});
    {
        var threads: [workers.len]std.Thread = undefined;
        var started: usize = 0;
        // Join even on partial startup, before reading stats or closing the client.
        defer for (threads[0..started]) |thread| thread.join();
        for (&workers, 1..) |*worker, id| {
            threads[started] = std.Thread.spawn(.{}, Worker.run, .{ worker, c, id }) catch |err| {
                std.debug.print("TCP worker {d} spawn failed: {s}\n", .{ id, @errorName(err) });
                return err;
            };
            started += 1;
        }
    }
    for (workers) |worker| {
        if (worker.failure) |err| return err;
    }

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
            rt.sleep(30 * std.time.ns_per_ms);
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

test "direct TCP observes external cancellation without a local wakeup" {
    const Worker = struct {
        generation: std.atomic.Value(u64) = .init(0),
        done: std.Io.Event = .unset,
        cancelled: bool = false,

        fn run(self: *@This(), client: *dns.Client) void {
            defer self.done.set(rt.io);
            var deadline = dns.net.Deadline.init(5_000);
            deadline.generation = &self.generation;
            var reply = client.query("external.test", .a, .{
                .operation = .{ .client = client, .deadline = deadline },
            }) catch |err| {
                self.cancelled = err == error.Cancelled;
                return;
            };
            reply.deinit();
        }
    };
    var handler = CooperativeHandler{ .fallback = false };
    var server = dns.Server.init(testing.allocator, .{ .port = 0, .udp = false }, dns.Handler.init(&handler, CooperativeHandler.handle));
    defer server.deinit();
    try server.start();
    const client = try dns.Client.connectIp(testing.allocator, "127.0.0.1", server.tcp_port.?, .tcp);
    defer client.deinit();

    var worker = Worker{};
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ &worker, client });
    defer thread.join();
    try handler.entered.waitTimeout(rt.io, rt.timeout(2 * std.time.ns_per_s));
    // Let the caller enter its response wait. Only change the borrowed generation.
    rt.sleep(50 * std.time.ns_per_ms);
    worker.generation.store(1, .release);
    try worker.done.waitTimeout(rt.io, rt.timeout(std.time.ns_per_s));
    try testing.expect(worker.cancelled);
    const stats = client.stats();
    try testing.expectEqual(1, stats.outcomes.cancelled);
    try testing.expectEqual(0, stats.in_flight);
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
            rt.sleep(std.time.ns_per_ms);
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
        rt.sleep(std.time.ns_per_ms);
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
        fn hold(client: *dns.Client, ready: *std.Io.Event) void {
            client.write_mutex.lock();
            defer client.write_mutex.unlock();
            ready.set(rt.io);
            rt.sleep(150 * std.time.ns_per_ms);
        }
    };
    {
        var ready: std.Io.Event = .unset;
        const t = try std.Thread.spawn(.{}, Holder.hold, .{ c, &ready });
        defer t.join();
        ready.waitUncancelable(rt.io);
        try testing.expectError(error.Timeout, c.query("test.local", .a, .{ .timeout_ms = 20 }));
    }
    var resp = try c.query("test.local", .a, .{});
    defer resp.deinit();
}
