const rt = dns.net.runtime;
const std = @import("std");
const testing = std.testing;
const dns = @import("dns");

const ZeroRng = struct {
    fn random(self: *ZeroRng) std.Random {
        return std.Random.init(self, fill);
    }
    fn fill(_: *ZeroRng, buf: []u8) void {
        @memset(buf, 0);
    }
};

const MaxRng = struct {
    fn random(self: *MaxRng) std.Random {
        return std.Random.init(self, fill);
    }
    fn fill(_: *MaxRng, buf: []u8) void {
        @memset(buf, 0xFF);
    }
};

fn srvRec(priority: u16, weight: u16, port: u16, target: dns.Name) dns.Record {
    return .{
        .name = "_service._tcp.example.com",
        .ttl = 60,
        .data = .{ .srv = .{
            .priority = priority,
            .weight = weight,
            .port = port,
            .target = target,
        } },
    };
}

test "RFC 2782 priority ordering" {
    const records = [_]dns.Record{
        srvRec(10, 1, 1, "hi1.example.com"),
        srvRec(0, 1, 1, "lo1.example.com"),
        srvRec(10, 1, 1, "hi2.example.com"),
        srvRec(0, 1, 1, "lo2.example.com"),
    };

    var zero = ZeroRng{};
    const ordered = try dns.srv.order(testing.allocator, &records, zero.random());
    defer testing.allocator.free(ordered);

    try testing.expectEqual(@as(u16, 0), ordered[0].data.srv.priority);
    try testing.expectEqual(@as(u16, 0), ordered[1].data.srv.priority);
    try testing.expectEqual(@as(u16, 10), ordered[2].data.srv.priority);
    try testing.expectEqual(@as(u16, 10), ordered[3].data.srv.priority);
}

test "RFC 2782 weighted selection allows zero weight when mixed" {
    const records = [_]dns.Record{
        srvRec(0, 5, 1, "b.example.com"),
        srvRec(0, 0, 1, "a.example.com"),
    };

    var zero = ZeroRng{};
    const ordered = try dns.srv.order(testing.allocator, &records, zero.random());
    defer testing.allocator.free(ordered);

    try testing.expectEqualStrings("a.example.com", ordered[0].data.srv.target);
}

test "RFC 2782 weighted selection can select positive weight" {
    const records = [_]dns.Record{
        srvRec(0, 0, 1, "a.example.com"),
        srvRec(0, 5, 1, "b.example.com"),
        srvRec(0, 0, 1, "c.example.com"),
    };

    var max = MaxRng{};
    const ordered = try dns.srv.order(testing.allocator, &records, max.random());
    defer testing.allocator.free(ordered);

    try testing.expectEqualStrings("b.example.com", ordered[0].data.srv.target);
}

test "RFC 2782 all zero weights produces permutation" {
    const records = [_]dns.Record{
        srvRec(0, 0, 1, "a.example.com"),
        srvRec(0, 0, 1, "b.example.com"),
        srvRec(0, 0, 1, "c.example.com"),
    };

    var zero = ZeroRng{};
    const ordered = try dns.srv.order(testing.allocator, &records, zero.random());
    defer testing.allocator.free(ordered);

    try testing.expectEqual(records.len, ordered.len);
    var seen_a = false;
    var seen_b = false;
    var seen_c = false;
    for (ordered) |rec| {
        if (std.mem.eql(u8, rec.data.srv.target, "a.example.com")) seen_a = true;
        if (std.mem.eql(u8, rec.data.srv.target, "b.example.com")) seen_b = true;
        if (std.mem.eql(u8, rec.data.srv.target, "c.example.com")) seen_c = true;
    }
    try testing.expect(seen_a and seen_b and seen_c);
}

test "RFC 2782 ordering mirrors dig example" {
    const records = [_]dns.Record{
        srvRec(10, 0, 80, "xmpps.conversations.im"),
        srvRec(5, 0, 5222, "xmpp.conversations.im"),
    };

    const ordered = try dns.srv.order(testing.allocator, &records, null);
    defer testing.allocator.free(ordered);

    try testing.expectEqual(@as(usize, 2), ordered.len);
    try testing.expectEqual(@as(u16, 5), ordered[0].data.srv.priority);
    try testing.expectEqual(@as(u16, 5222), ordered[0].data.srv.port);
    try testing.expectEqualStrings("xmpp.conversations.im", ordered[0].data.srv.target);
    try testing.expectEqual(@as(u16, 10), ordered[1].data.srv.priority);
    try testing.expectEqual(@as(u16, 80), ordered[1].data.srv.port);
}

test "SRV dot target semantics" {
    const single_dot = [_]dns.Record{srvRec(0, 0, 80, ".")};
    try testing.expectError(error.ServiceUnavailable, dns.srv.applyDotTarget(testing.allocator, &single_dot));

    const mixed = [_]dns.Record{
        srvRec(0, 0, 80, "."),
        srvRec(0, 0, 80, "srv.example.com"),
    };
    const filtered = try dns.srv.applyDotTarget(testing.allocator, &mixed);
    defer testing.allocator.free(filtered);
    try testing.expectEqual(@as(usize, 1), filtered.len);
    try testing.expectEqualStrings("srv.example.com", filtered[0].data.srv.target);
}

test "AdditionalPlan matches SRV targets" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const srvs = [_]dns.Record{
        srvRec(0, 0, 80, "a.example.com"),
        srvRec(0, 0, 80, "b.example.com"),
    };
    const both = [_]dns.Record{
        .{ .name = "a.example.com", .ttl = 60, .data = .{ .a = .{ 1, 2, 3, 4 } } },
        .{ .name = "b.example.com", .ttl = 60, .data = .{ .aaaa = .{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 } } },
    };

    const plan1 = try dns.srv.AdditionalPlan.build(aa, &srvs, &both);
    try testing.expectEqual(@as(usize, 0), plan1.targets_needing_lookup.len);
    try testing.expectEqual([4]u8{ 1, 2, 3, 4 }, plan1.addresses_by_target.get("a.example.com").?.items[0].v4);

    const plan2 = try dns.srv.AdditionalPlan.build(aa, &srvs, both[0..1]);
    try testing.expectEqual(@as(usize, 1), plan2.targets_needing_lookup.len);
    try testing.expectEqualStrings("b.example.com", plan2.targets_needing_lookup[0]);
}

test "connectInOrder behavior" {
    const Ctx = struct {
        fn okOnTwo(_: *const @This(), addr: std.Io.net.IpAddress) anyerror![]const u8 {
            if (addr.getPort() == 1) return error.First;
            return "ok";
        }
        fn alwaysFail(_: *const @This(), addr: std.Io.net.IpAddress) anyerror![]const u8 {
            return if (addr.getPort() == 1) error.First else error.Second;
        }
    };
    const ctx = Ctx{};
    const addrs = [_]std.Io.net.IpAddress{
        try std.Io.net.IpAddress.parse("127.0.0.1", 1),
        try std.Io.net.IpAddress.parse("127.0.0.1", 2),
    };

    try testing.expectEqualStrings("ok", try dns.Client.connectInOrder([]const u8, &addrs, &ctx, Ctx.okOnTwo, null));

    var last_err: ?anyerror = null;
    try testing.expectError(
        error.ConnectFailed,
        dns.Client.connectInOrder([]const u8, &addrs, &ctx, Ctx.alwaysFail, &last_err),
    );
    try testing.expectEqual(error.Second, last_err.?);

    try testing.expectError(
        error.NoRecords,
        dns.Client.connectInOrder([]const u8, &.{}, &ctx, Ctx.okOnTwo, null),
    );
}

const SrvMock = struct {
    fn handle(_: *SrvMock, _: std.mem.Allocator, query: dns.Message, _: dns.RequestContext) anyerror!dns.Message {
        const q = query.questions[0];

        if (q.type == .srv and dns.protocol.namesEqual(q.name, "_svc._tcp.owner.tld0")) {
            return .{
                .header = .{ .id = query.header.id, .options = .{ .qr = true } },
                .questions = query.questions,
                .answers = &.{
                    .{ .name = "_svc._tcp.owner.tld0", .ttl = 60, .data = .{ .srv = .{ .priority = 0, .weight = 0, .port = 443, .target = "a.alpha.tld1" } } },
                    .{ .name = "_svc._tcp.owner.tld0", .ttl = 60, .data = .{ .srv = .{ .priority = 10, .weight = 0, .port = 443, .target = "b.beta.tld2" } } },
                },
                .additionals = &.{
                    .{ .name = "a.alpha.tld1", .ttl = 60, .data = .{ .a = .{ 192, 0, 2, 1 } } },
                },
            };
        }

        if (q.type == .a and dns.protocol.namesEqual(q.name, "b.beta.tld2")) {
            return .{
                .header = .{ .id = query.header.id, .options = .{ .qr = true } },
                .questions = query.questions,
                .answers = &.{
                    .{ .name = "b.beta.tld2", .ttl = 60, .data = .{ .a = .{ 10, 0, 0, 1 } } },
                },
            };
        }

        if (q.type == .aaaa and dns.protocol.namesEqual(q.name, "b.beta.tld2")) {
            return .{
                .header = .{ .id = query.header.id, .options = .{ .qr = true } },
                .questions = query.questions,
                .answers = &.{
                    .{ .name = "b.beta.tld2", .ttl = 60, .data = .{ .aaaa = .{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 } } },
                },
            };
        }

        if (q.type == .srv and dns.protocol.namesEqual(q.name, "_svc._tcp.example.com")) {
            return .{
                .header = .{ .id = query.header.id, .options = .{ .qr = true } },
                .questions = query.questions,
                .answers = &.{
                    .{ .name = "_svc._tcp.example.com", .ttl = 60, .data = .{ .srv = .{ .priority = 0, .weight = 0, .port = 443, .target = "." } } },
                },
            };
        }

        return dns.server.errorResponse(query, .name_error);
    }
};

test "resolveSrv uses Additional section and falls back for missing targets" {
    const allocator = testing.allocator;
    var mock = SrvMock{};
    var srv = dns.Server.init(allocator, .{ .host = "127.0.0.1", .port = 0, .tcp = false }, dns.Handler.init(&mock, SrvMock.handle));
    defer srv.deinit();
    try srv.start();

    const c = try dns.Client.connectIp(allocator, "127.0.0.1", srv.udp_port.?, .udp);
    defer c.deinit();

    var resolved = try c.resolveSrv("_svc._tcp.owner.tld0");
    defer resolved.deinit();

    try testing.expectEqual(@as(usize, 2), resolved.value.len);

    const first = resolved.value[0];
    try testing.expectEqualStrings("a.alpha.tld1", first.srv.target);
    try testing.expect(first.from_additional);
    try testing.expectEqual(@as(usize, 1), first.addresses.len);
    try testing.expectEqual(@as(u16, 443), first.addresses[0].getPort());
    try testing.expectEqual([4]u8{ 192, 0, 2, 1 }, dns.net.ipv4Octets(first.addresses[0]));

    const second = resolved.value[1];
    try testing.expectEqualStrings("b.beta.tld2", second.srv.target);
    try testing.expect(!second.from_additional);
    try testing.expectEqual(@as(usize, 2), second.addresses.len);
    const stats = c.stats();
    try testing.expectEqual(3, stats.queries);
    try testing.expectEqual(1, stats.query_types.srv);
    try testing.expectEqual(1, stats.query_types.a);
    try testing.expectEqual(1, stats.query_types.aaaa);
}

test "resolveSrv single dot target returns ServiceUnavailable" {
    const allocator = testing.allocator;
    var mock = SrvMock{};
    var srv = dns.Server.init(allocator, .{ .host = "127.0.0.1", .port = 0, .tcp = false }, dns.Handler.init(&mock, SrvMock.handle));
    defer srv.deinit();
    try srv.start();

    const c = try dns.Client.connectIp(allocator, "127.0.0.1", srv.udp_port.?, .udp);
    defer c.deinit();

    try testing.expectError(error.ServiceUnavailable, c.resolveSrv("_svc._tcp.example.com"));
}

test "SRV policy covers additional and looked-up addresses before connecting" {
    const Ctx = struct {
        attempts: usize = 0,
        fn denyAdditional(_: dns.Name, addr: std.Io.net.IpAddress) bool {
            return addr != .ip4 or dns.net.ipv4Octets(addr)[0] != 192;
        }
        fn denyLookup(_: dns.Name, addr: std.Io.net.IpAddress) bool {
            return addr != .ip6;
        }
        fn attempt(self: *@This(), _: std.Io.net.IpAddress) anyerror!void {
            self.attempts += 1;
            return error.Refused;
        }
        fn cancel(_: *@This(), _: std.Io.net.IpAddress, op: dns.client.Operation) anyerror!void {
            op.client.cancelAll();
            return error.Refused;
        }
    };
    var mock = SrvMock{};
    var server = dns.Server.init(testing.allocator, .{ .port = 0, .tcp = false }, dns.Handler.init(&mock, SrvMock.handle));
    defer server.deinit();
    try server.start();
    const c = try dns.Client.connect(testing.allocator, .{ .server = try std.Io.net.IpAddress.parse("127.0.0.1", server.udp_port.?), .srv_policy = .{ .max_targets = 1 } });
    defer c.deinit();
    const name = "_svc._tcp.owner.tld0";
    try testing.expectError(error.ServiceLimit, c.resolveSrv(name));
    c.srv_policy = .{ .max_addresses = 2 };
    try testing.expectError(error.ServiceLimit, c.resolveSrv(name));
    var ctx = Ctx{};
    c.srv_policy = .{ .allow = Ctx.denyAdditional };
    try testing.expectError(error.DestinationDenied, c.srvConnect(void, name, &ctx, Ctx.attempt, null));
    c.srv_policy = .{ .allow = Ctx.denyLookup };
    try testing.expectError(error.DestinationDenied, c.srvConnect(void, name, &ctx, Ctx.attempt, null));
    try testing.expectEqual(@as(usize, 0), ctx.attempts);
    c.srv_policy = .{ .max_attempts = 1 };
    try testing.expectError(error.ServiceLimit, c.srvConnect(void, name, &ctx, Ctx.attempt, null));
    try testing.expectEqual(@as(usize, 1), ctx.attempts);
    try testing.expectError(error.Cancelled, c.srvConnect(void, name, &ctx, Ctx.cancel, null));
}

test "SRV queries share a single deadline" {
    const Delayed = struct {
        mock: SrvMock = .{},
        fn handle(self: *@This(), a: std.mem.Allocator, q: dns.Message, ctx: dns.RequestContext) anyerror!dns.Message {
            rt.sleep(70 * std.time.ns_per_ms);
            return self.mock.handle(a, q, ctx);
        }
    };
    var mock = Delayed{};
    var server = dns.Server.init(testing.allocator, .{ .port = 0, .tcp = false }, dns.Handler.init(&mock, Delayed.handle));
    defer server.deinit();
    try server.start();
    const c = try dns.Client.connect(testing.allocator, .{ .server = try std.Io.net.IpAddress.parse("127.0.0.1", server.udp_port.?), .default_timeout_ms = 160 });
    defer c.deinit();
    try testing.expectError(error.Timeout, c.resolveSrv("_svc._tcp.owner.tld0"));
}
