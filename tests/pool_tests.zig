const rt = dns.net.runtime;
const std = @import("std");
const testing = std.testing;
const dns = @import("dns");

const Resolver = struct {
    gate: std.Io.Event = .unset,
    dropped: std.atomic.Value(bool) = .init(false),

    fn handle(self: *Resolver, arena: std.mem.Allocator, q: dns.Message, ctx: dns.RequestContext) !dns.Message {
        const name = q.questions[0].name;
        var reply = dns.server.errorResponse(q, .no_error);
        if (ctx.transport == .udp) {
            reply.header.options.tc = !dns.protocol.namesEqual(name, "small.test");
            return reply;
        }
        if (dns.protocol.namesEqual(name, "hold.test")) {
            const deadline = dns.net.Deadline.init(4000);
            while (!self.gate.isSet() and !ctx.cancelled() and deadline.remaining() != 0)
                rt.sleep(std.time.ns_per_ms);
        }
        if (dns.protocol.namesEqual(name, "drop.test") and !self.dropped.swap(true, .acq_rel)) {
            // An unencodable response makes the test server close this stream
            // after reading the query. A second connection receives a valid reply.
            reply.questions = &.{.{ .name = "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx", .type = .a }};
            return reply;
        }
        if (dns.protocol.namesEqual(name, "fail.test")) return dns.server.errorResponse(q, .server_failure);
        if (dns.protocol.namesEqual(name, "wrong.test")) reply.header.id ^= 1;
        const answers = try arena.alloc(dns.Record, 1);
        answers[0] = .{ .name = name, .ttl = 30, .data = .{ .a = .{ 192, 0, 2, 1 } } };
        reply.answers = answers;
        return reply;
    }

    fn server(self: *Resolver) dns.Server {
        return dns.Server.init(testing.allocator, .{ .port = 0 }, dns.Handler.init(self, handle));
    }
};

fn connect(server: *dns.Server, config: dns.TcpPoolConfig, timeout_ms: u64) !*dns.Client {
    return dns.Client.connect(testing.allocator, .{
        .server = try std.Io.net.IpAddress.parse("127.0.0.1", server.udp_port.?),
        .default_timeout_ms = timeout_ms,
        .tcp_pool = config,
    });
}

fn lookup(client: *dns.Client, name: []const u8) !void {
    const addresses = try client.lookupA(name, 53);
    defer testing.allocator.free(addresses);
    try testing.expectEqual(1, addresses.len);
    try testing.expectEqual([4]u8{ 192, 0, 2, 1 }, dns.net.ipv4Octets(addresses[0]));
}

test "pool is opt-in and does not change ordinary UDP or raw query behavior" {
    var handler = Resolver{};
    var server = handler.server();
    defer server.deinit();
    try server.start();
    const c = try connect(&server, .{}, 3000);
    defer c.deinit();
    try lookup(c, "large.test");
    try lookup(c, "large.test");
    try testing.expectEqual(2, c.stats().tcp_connect.ok);
    try testing.expectEqualDeep(dns.TcpPoolStats{}, c.stats().pool);

    const pooled = try connect(&server, .{ .enabled = true }, 3000);
    defer pooled.deinit();
    var raw = try pooled.query("large.test", .a, .{});
    defer raw.deinit();
    try testing.expect(raw.value.header.options.tc);
    const small = try pooled.lookupA("small.test", 53);
    defer testing.allocator.free(small);
    try testing.expectEqual(0, small.len);
    try testing.expectEqual(0, pooled.stats().tcp_connect.completed());
    try testing.expectEqualDeep(dns.TcpPoolStats{}, pooled.stats().pool);
}

test "pool reuses a complete DNS exchange and exports independent connection counters" {
    var handler = Resolver{};
    var server = handler.server();
    defer server.deinit();
    try server.start();
    const c = try connect(&server, .{ .enabled = true }, 3000);
    defer c.deinit();
    try lookup(c, "large.test");
    try testing.expectError(error.ServerFailure, lookup(c, "fail.test"));
    try lookup(c, "other.test");
    try lookup(c, "large.test");
    const s = c.stats();
    try testing.expectEqual(4, s.queries);
    try testing.expectEqual(4, s.tcp.sent);
    try testing.expectEqual(4, s.tcp.received);
    try testing.expectEqual(4, s.udp.sent);
    try testing.expectEqual(3, s.tcp_fallback.ok);
    try testing.expectEqual(1, s.tcp_fallback.failed);
    try testing.expectEqual(1, s.tcp_connect.completed());
    try testing.expectEqual(1, s.pool.created);
    try testing.expectEqual(3, s.pool.hits);
    try testing.expectEqual(1, s.pool.misses);
    try testing.expectEqual(75.0, s.pool.hitPercent());
    try testing.expectEqual(25.0, s.pool.missPercent());
    try testing.expectEqual(4, s.pool.acquisition.count);
    try testing.expectEqual(1, s.pool.idle);
    try testing.expectEqual(0, s.pool.active);
    try testing.expectEqual(0, s.pool.reconnect_attempts);
    c.close();
    c.close();
    try testing.expectEqual(0, c.stats().pool.idle);
    var out = std.Io.Writer.Allocating.init(testing.allocator);
    defer out.deinit();
    try s.writePrometheus(&out.writer);
    for ([_][]const u8{
        "dns_client_tcp_pool_hits_total 3\n",
        "dns_client_tcp_pool_hit_ratio 0.75\n",
        "dns_client_tcp_pool_miss_ratio 0.25\n",
        "dns_client_tcp_pool_misses_total 1\n",
        "dns_client_tcp_pool_created_total 1\n",
        "dns_client_tcp_pool_idle 1\n",
        "dns_client_tcp_pool_acquisition_duration_seconds_count 4\n",
        "dns_client_tcp_pool_acquisition_duration_seconds_bucket{le=\"+Inf\"} 4\n",
    }) |line| try testing.expectEqual(1, std.mem.count(u8, out.written(), line));
}

test "pool validates capacity, prewarms the minimum and expires excess sockets without traffic" {
    var handler = Resolver{};
    var server = handler.server();
    defer server.deinit();
    try server.start();
    try testing.expectError(error.InvalidPoolConfig, connect(&server, .{ .enabled = true, .max_connections = 0 }, 3000));
    try testing.expectError(error.InvalidPoolConfig, connect(&server, .{ .enabled = true, .max_connections = 1, .min_connections = 2 }, 3000));
    try testing.expectError(error.InvalidPoolConfig, dns.Client.connect(testing.allocator, .{
        .server = try std.Io.net.IpAddress.parse("127.0.0.1", server.tcp_port.?),
        .transport = .tcp,
        .tcp_pool = .{ .enabled = true },
    }));
    try testing.expectError(error.Timeout, connect(&server, .{ .enabled = true, .min_connections = 1 }, 0));
    const warm = try connect(&server, .{ .enabled = true, .min_connections = 1, .idle_timeout_ms = 0 }, 3000);
    defer warm.deinit();
    try testing.expectEqual(1, warm.stats().pool.idle);
    try lookup(warm, "warm.test");
    try testing.expectEqual(1, warm.stats().pool.hits);
    try testing.expectEqual(1, warm.stats().pool.idle);
    const c = try connect(&server, .{ .enabled = true, .idle_timeout_ms = 50 }, 3000);
    defer c.deinit();
    try lookup(c, "large.test");
    const deadline = dns.net.Deadline.init(2000);
    while (c.stats().pool.idle_evictions == 0 and deadline.remaining() > 0) rt.sleep(std.time.ns_per_ms);
    try testing.expectEqual(1, c.stats().pool.idle_evictions);
    try testing.expectEqual(0, c.stats().pool.idle);
    try lookup(c, "large.test");
    try testing.expectEqual(2, c.stats().pool.created);
    try testing.expectEqual(0, c.stats().pool.reconnect_attempts);
}

test "peer close during a reused exchange obeys stale retry limit and counts one logical retry" {
    for ([_]u8{ 0, 1 }) |limit| {
        var handler = Resolver{};
        var server = handler.server();
        defer server.deinit();
        try server.start();
        const c = try connect(&server, .{ .enabled = true, .stale_retries = limit }, 3000);
        defer c.deinit();
        try lookup(c, "warm.test");
        if (limit == 0) {
            try testing.expectError(error.ConnectionClosed, lookup(c, "drop.test"));
        } else {
            try lookup(c, "drop.test");
        }
        const s = c.stats();
        try testing.expectEqual(2, s.completed());
        try testing.expectEqual(2, s.tcp_fallbacks);
        try testing.expectEqual(2, s.tcp_fallback.completed());
        try testing.expectEqual(1 + limit, s.tcp_fallback.ok);
        try testing.expectEqual(2 + limit, s.tcp.sent);
        try testing.expectEqual(1, s.pool.stale_evictions);
        try testing.expectEqual(limit, s.pool.reconnect_attempts);
        try testing.expectEqual(0, s.pool.reconnect_failures);
        try testing.expectEqual(1 + limit, s.pool.created);
    }
}

test "failed replacement releases the reserved slot for later lookups" {
    const FailedDial = struct {
        fn open(_: *dns.Client, _: dns.net.Deadline) dns.client.Error!dns.net.sockets.socket_t {
            return error.NetworkError;
        }
    };
    var handler = Resolver{};
    var server = handler.server();
    defer server.deinit();
    try server.start();
    const c = try connect(&server, .{ .enabled = true, .max_connections = 1 }, 3000);
    defer c.deinit();
    try lookup(c, "warm.test");
    // Fail only the replacement dial, without relying on OS connect timeouts.
    const pool = c.pool.?;
    {
        const open = pool.open;
        pool.open = FailedDial.open;
        defer pool.open = open;
        try testing.expectError(error.NetworkError, lookup(c, "drop.test"));
    }
    const s = c.stats();
    try testing.expectEqual(1, s.pool.reconnect_attempts);
    try testing.expectEqual(1, s.pool.reconnect_failures);
    try testing.expectEqual(0, s.pool.active + s.pool.idle + s.pool.connecting);
    try testing.expectEqual(1, s.tcp_fallback.failed);
    try lookup(c, "recovered.test");
    try testing.expectEqual(2, c.stats().pool.created);
    try testing.expectEqual(1, c.stats().pool.idle);
}

test "pool rejects mismatched replies and retires a timed-out stream" {
    var handler = Resolver{};
    var server = handler.server();
    defer server.deinit();
    try server.start();
    const c = try connect(&server, .{ .enabled = true }, 350);
    defer c.deinit();
    try lookup(c, "large.test");
    try testing.expectError(error.Timeout, lookup(c, "wrong.test"));
    try testing.expectEqual(1, c.stats().tcp.ignored);
    try testing.expectEqual(0, c.stats().pool.idle);
    try testing.expectEqual(0, c.stats().pool.reconnect_attempts);
    try lookup(c, "large.test");
    try testing.expectEqual(2, c.stats().pool.created);
}

const Worker = struct {
    name: []const u8 = "hold.test",
    failure: ?anyerror = null,

    fn run(self: *Worker, c: *dns.Client) void {
        lookup(c, self.name) catch |err| {
            self.failure = err;
        };
    }
};

fn waitForPool(c: *dns.Client, active: u64, waiting: u64) !void {
    const guard = dns.net.Deadline.init(2500);
    while (guard.remaining() > 0) {
        const s = c.stats();
        if (s.pool.active == active and s.pool.waiting == waiting and s.tcp.sent >= active) return;
        rt.sleep(std.time.ns_per_ms);
    }
    return error.PoolStateTimeout;
}

test "two exclusive leases serve six callers without oversubscription" {
    var handler = Resolver{};
    var server = handler.server();
    defer server.deinit();
    try server.start();
    const c = try connect(&server, .{ .enabled = true, .max_connections = 2 }, 5000);
    defer c.deinit();
    var workers: [6]Worker = @splat(.{});
    {
        var threads: [6]std.Thread = undefined;
        var started: usize = 0;
        defer {
            handler.gate.set(rt.io);
            for (threads[0..started]) |t| t.join();
        }
        for (&workers) |*w| {
            threads[started] = try std.Thread.spawn(.{}, Worker.run, .{ w, c });
            started += 1;
        }
        try waitForPool(c, 2, 4);
        const busy = c.stats();
        try testing.expectEqual(2, busy.pool.created);
        try testing.expectEqual(0, busy.pool.idle);
        try testing.expectEqual(4, busy.pool.exhaustions);
    }
    for (workers) |w| if (w.failure) |err| return err;
    const s = c.stats();
    try testing.expectEqual(2, s.tcp_connect.ok);
    try testing.expectEqual(6, s.tcp_fallback.ok);
    try testing.expectEqual(6, s.pool.acquisition.count);
    try testing.expectEqual(4, s.pool.hits);
    try testing.expectEqual(2, s.pool.misses);
    try testing.expectEqual(0, s.pool.waiting);
    try testing.expectEqual(0, s.pool.active);
    try testing.expectEqual(2, s.pool.idle);
}

test "cancel and close unblock both queued and active borrowers" {
    for ([_]bool{ false, true }) |close| {
        var handler = Resolver{};
        var server = handler.server();
        defer server.deinit();
        try server.start();
        const c = try connect(&server, .{ .enabled = true, .max_connections = 1 }, 5000);
        defer c.deinit();
        var first = Worker{};
        var next = Worker{};
        {
            const a = try std.Thread.spawn(.{}, Worker.run, .{ &first, c });
            defer a.join();
            const b = try std.Thread.spawn(.{}, Worker.run, .{ &next, c });
            defer b.join();
            errdefer handler.gate.set(rt.io);
            try waitForPool(c, 1, 1);
            if (close) c.close() else c.cancelAll();
        }
        handler.gate.set(rt.io);
        try testing.expectEqual(error.Cancelled, first.failure.?);
        try testing.expectEqual(error.Cancelled, next.failure.?);
        const s = c.stats();
        try testing.expectEqual(2, s.tcp_fallback.cancelled);
        try testing.expectEqual(2, s.pool.acquisition.count);
        try testing.expectEqual(0, s.pool.active + s.pool.idle + s.pool.waiting + s.pool.connecting);
        try testing.expectEqual(0, s.pool.reconnect_attempts);
        if (!close) {
            try lookup(c, "other.test");
            try testing.expectEqual(2, c.stats().pool.created);
        }
    }
}

test "pool checkout expires under the original operation deadline" {
    var handler = Resolver{};
    var server = handler.server();
    defer server.deinit();
    try server.start();
    const c = try connect(&server, .{ .enabled = true, .max_connections = 1 }, 500);
    defer c.deinit();
    // Hold the sole slot without a request timer racing the waiting lookup.
    const pool = c.pool.?;
    const op = dns.client.Operation{ .client = c, .deadline = dns.net.Deadline.init(3000) };
    try lookup(c, "large.test");
    {
        const lease = try pool.acquire(op, false);
        defer pool.release(lease, true);
        try testing.expectError(error.Timeout, lookup(c, "large.test"));
        const s = c.stats();
        try testing.expectEqual(1, s.pool.exhaustions);
        try testing.expectEqual(0, s.pool.waiting);
        try testing.expectEqual(1, s.tcp_fallback.timeout);
        try testing.expectEqual(1, s.tcp.sent);
        try testing.expectEqual(1, s.tcp_connect.completed());
    }
    try lookup(c, "large.test");
    try testing.expectEqual(1, c.stats().pool.created);
}

test "an idle peer FIN is evicted before reuse and a replacement is opened" {
    var handler = Resolver{};
    var server = handler.server();
    defer server.deinit();
    server.config.tcp_idle_timeout_ms = 100;
    try server.start();
    const c = try connect(&server, .{ .enabled = true }, 3000);
    defer c.deinit();
    try lookup(c, "large.test");

    // A worker can reply before the server counts it. Wait for EOF on the
    // idle connection itself, keeping the reaper from closing it mid-check.
    {
        const pool = c.pool.?;
        pool.mutex.lock();
        defer pool.mutex.unlock();
        try testing.expectEqual(1, pool.counters.idle);
        const sock = pool.entries[0].sock;
        try testing.expect(try dns.net.waitReadable(sock, 2500));
        var byte: [1]u8 = undefined;
        try testing.expectEqual(0, try dns.net.recv(sock, &byte, dns.net.sockets.MSG.PEEK));
    }

    try lookup(c, "large.test");
    const s = c.stats();
    try testing.expectEqual(0, s.pool.hits);
    try testing.expectEqual(1, s.pool.stale_evictions);
    try testing.expectEqual(1, s.pool.reconnect_attempts);
    try testing.expectEqual(0, s.pool.reconnect_failures);
    try testing.expectEqual(2, s.tcp_connect.ok);
    try testing.expectEqual(2, s.tcp_fallback.ok);
}
