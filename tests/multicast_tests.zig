const std = @import("std");
const testing = std.testing;
const posix = std.posix;
const dns = @import("dns");

test "connect with nil interface preserves default IP_MULTICAST_IF" {
    const mc = dns.MulticastClient.connect(testing.allocator, .{}) catch return;
    defer mc.deinit();

    if (mc.ipv4MulticastIf()) |mcast_if| {
        try testing.expectEqual([4]u8{ 0, 0, 0, 0 }, mcast_if);
    } else |_| {}
}

test "connect with loopback IPv4 interface pins IP_MULTICAST_IF" {
    const lo_addr = try std.net.Address.parseIp("127.0.0.1", 0);
    const mc = dns.MulticastClient.connect(testing.allocator, .{
        .interface = .{ .name = "loopback", .index = 1, .address = lo_addr },
    }) catch return;
    defer mc.deinit();

    if (mc.ipv4MulticastIf()) |mcast_if| {
        try testing.expectEqual([4]u8{ 127, 0, 0, 1 }, mcast_if);
    } else |_| {}
}

test "queryMulticast sends ID=0 without RD and collects multiple responses" {
    const allocator = testing.allocator;

    const responder_sock = try posix.socket(posix.AF.INET, posix.SOCK.DGRAM, posix.IPPROTO.UDP);
    defer dns.net.closeSocket(responder_sock);

    const bind_addr = try std.net.Address.parseIp("127.0.0.1", 0);
    try posix.bind(responder_sock, &bind_addr.any, bind_addr.getOsSockLen());
    const port = try dns.net.localPort(responder_sock);

    const Responder = struct {
        fn run(sock: posix.socket_t, alloc: std.mem.Allocator) void {
            var buf: [2048]u8 = undefined;
            var src: std.net.Address = undefined;
            var src_len: posix.socklen_t = @sizeOf(std.net.Address);

            if (!(dns.net.waitReadable(sock, 2000) catch return)) return;
            const n = dns.net.recvFrom(sock, &buf, 0, &src.any, &src_len) catch return;

            var query = dns.Message.parse(alloc, buf[0..n]) catch return;
            defer query.deinit();

            if (query.value.header.id != 0 or query.value.header.options.rd) return;

            for ([_][]const u8{ "printer1.local", "printer2.local" }) |target| {
                const resp = dns.Message{
                    .header = .{ .id = 0, .options = .{ .qr = true } },
                    .answers = &.{
                        .{ .name = "_test._tcp.local", .ttl = 120, .data = .{ .ptr = target } },
                    },
                };
                var out: [512]u8 = undefined;
                const bytes = resp.encodeInto(&out) catch return;
                _ = posix.sendto(sock, bytes, 0, &src.any, src_len) catch return;
            }
        }
    };

    const thread = try std.Thread.spawn(.{}, Responder.run, .{ responder_sock, allocator });
    defer thread.join();

    const target = try std.net.Address.parseIp("127.0.0.1", port);
    const mc = try dns.MulticastClient.connectToAddress(allocator, target, 150);
    defer mc.deinit();

    var responses = try mc.queryMulticast("_test._tcp.local", .ptr, .{});
    defer responses.deinit();

    try testing.expectEqual(@as(usize, 2), responses.value.len);
    const stats = mc.stats();
    try testing.expectEqual(1, stats.queries);
    try testing.expectEqual(1, stats.query_types.ptr);
    try testing.expectEqual(1, stats.outcomes.ok);
    try testing.expectEqual(1, stats.mdns.sent);
    try testing.expectEqual(2, stats.mdns.received);
    try testing.expectEqual(2, stats.responsesFor(.no_error));
    try testing.expectEqual(0, stats.udp.sent);
    try testing.expectEqual(0.0, stats.udpTruncationPercent());
    try testing.expectEqual(0, stats.tcp_connect.completed());
    try testing.expectEqual(0, stats.tcp_fallback.completed());
}

test "MulticastClient query uses non-zero ID and rd=false" {
    const allocator = testing.allocator;

    const responder_sock = try posix.socket(posix.AF.INET, posix.SOCK.DGRAM, posix.IPPROTO.UDP);
    defer dns.net.closeSocket(responder_sock);

    const bind_addr = try std.net.Address.parseIp("127.0.0.1", 0);
    try posix.bind(responder_sock, &bind_addr.any, bind_addr.getOsSockLen());
    const port = try dns.net.localPort(responder_sock);

    const Responder = struct {
        fn run(sock: posix.socket_t, alloc: std.mem.Allocator) void {
            var buf: [2048]u8 = undefined;
            var src: std.net.Address = undefined;
            var src_len: posix.socklen_t = @sizeOf(std.net.Address);

            if (!(dns.net.waitReadable(sock, 2000) catch return)) return;
            const n = dns.net.recvFrom(sock, &buf, 0, &src.any, &src_len) catch return;

            var query = dns.Message.parse(alloc, buf[0..n]) catch return;
            defer query.deinit();

            if (query.value.header.id == 0 or query.value.header.options.rd) return;

            const resp = dns.Message{
                .header = .{ .id = query.value.header.id, .options = .{ .qr = true } },
            };
            var out: [512]u8 = undefined;
            const bytes = resp.encodeInto(&out) catch return;
            _ = posix.sendto(sock, bytes, 0, &src.any, src_len) catch return;
        }
    };

    const thread = try std.Thread.spawn(.{}, Responder.run, .{ responder_sock, allocator });
    defer thread.join();

    const target = try std.net.Address.parseIp("127.0.0.1", port);
    const mc = try dns.MulticastClient.connectToAddress(allocator, target, 1000);
    defer mc.deinit();

    var resp = try mc.query("printer.local", .a, .{});
    defer resp.deinit();
    try testing.expect(resp.value.header.options.qr);
    try testing.expect(resp.value.header.id != 0);
}

test "simultaneous zero-ID multicast requests receive their own answers" {
    const Worker = struct {
        fn run(mc: *dns.MulticastClient, name: []const u8, ok: *bool) void {
            var responses = mc.queryMulticast(name, .ptr, .{}) catch return;
            defer responses.deinit();
            ok.* = responses.value.len == 1 and dns.protocol.namesEqual(name, responses.value[0].answers[0].name);
        }
    };
    const sock = try posix.socket(posix.AF.INET, posix.SOCK.DGRAM, posix.IPPROTO.UDP);
    defer dns.net.closeSocket(sock);
    var addr = try std.net.Address.parseIp("127.0.0.1", 0);
    try posix.bind(sock, &addr.any, addr.getOsSockLen());
    addr.setPort(try dns.net.localPort(sock));
    const mc = try dns.MulticastClient.connectToAddress(testing.allocator, addr, 400);
    defer mc.deinit();
    mc.inner.multicast_limits.max_responses = 1;
    const names = [_][]const u8{ "a.local", "b.local" };
    var ok = [_]bool{ false, false };
    {
        const a = try std.Thread.spawn(.{}, Worker.run, .{ mc, names[0], &ok[0] });
        defer a.join();
        const b = try std.Thread.spawn(.{}, Worker.run, .{ mc, names[1], &ok[1] });
        defer b.join();
        var peer: std.net.Address = undefined;
        var len: posix.socklen_t = @sizeOf(std.net.Address);
        var buf: [512]u8 = undefined;
        for (0..2) |_| {
            try testing.expect(try dns.net.waitReadable(sock, 1000));
            _ = try dns.net.recvFrom(sock, &buf, 0, &peer.any, &len);
        }
        for (names) |name| {
            const response = dns.Message{ .header = .{ .options = .{ .qr = true } }, .answers = &.{.{ .name = name, .ttl = 60, .data = .{ .ptr = "printer.local" } }} };
            for (0..2) |_| _ = try posix.sendto(sock, try response.encodeInto(&buf), 0, &peer.any, len);
        }
    }
    try testing.expect(ok[0] and ok[1]);
    const stats = mc.stats();
    try testing.expectEqual(2, stats.queries);
    try testing.expectEqual(2, stats.peak_in_flight);
    try testing.expectEqual(2, stats.multicast_duplicates);
    try testing.expectEqual(4, stats.mdns.received);
    try testing.expectEqual(0, stats.in_flight);
}

test "cancelAll returns Cancelled for pending multicast collection" {
    const addr = try std.net.Address.parseIp("127.0.0.1", 0);
    const sock = try posix.socket(posix.AF.INET, posix.SOCK.DGRAM, posix.IPPROTO.UDP);
    defer dns.net.closeSocket(sock);
    try posix.bind(sock, &addr.any, addr.getOsSockLen());
    var dest = addr;
    dest.setPort(try dns.net.localPort(sock));
    const mc = try dns.MulticastClient.connectToAddress(testing.allocator, dest, 1500);
    defer mc.deinit();
    const Worker = struct {
        fn cancel(client: *dns.Client, receiver: posix.socket_t) void {
            if (dns.net.waitReadable(receiver, 1000) catch return) client.cancelAll();
        }
    };
    const t = try std.Thread.spawn(.{}, Worker.cancel, .{ mc.inner, sock });
    defer t.join();
    try testing.expectError(error.Cancelled, mc.queryMulticast("demo.local", .ptr, .{}));
    try testing.expectEqual(1, mc.stats().outcomes.cancelled);
    var empty = try mc.queryMulticast("demo.local", .ptr, .{ .timeout_ms = 40 });
    defer empty.deinit();
    try testing.expectEqual(1, mc.stats().outcomes.empty_collection);
    try testing.expectEqual(0, mc.stats().outcomes.timeout);
}

test "multicast collection enforces request and shared limits without partial results" {
    const Responder = struct {
        fn run(sock: posix.socket_t) void {
            var peer: std.net.Address = undefined;
            var len: posix.socklen_t = @sizeOf(std.net.Address);
            var buf: [512]u8 = undefined;
            if (!(dns.net.waitReadable(sock, 1500) catch return)) return;
            _ = dns.net.recvFrom(sock, &buf, 0, &peer.any, &len) catch return;
            for ([_][]const u8{ "one.local", "two.local" }) |name| {
                const response = dns.Message{ .header = .{ .options = .{ .qr = true } }, .answers = &.{.{ .name = "demo.local", .ttl = 30, .data = .{ .ptr = name } }} };
                _ = posix.sendto(sock, response.encodeInto(&buf) catch return, 0, &peer.any, len) catch return;
            }
        }
    };
    const sock = try posix.socket(posix.AF.INET, posix.SOCK.DGRAM, posix.IPPROTO.UDP);
    defer dns.net.closeSocket(sock);
    var addr = try std.net.Address.parseIp("127.0.0.1", 0);
    try posix.bind(sock, &addr.any, addr.getOsSockLen());
    addr.setPort(try dns.net.localPort(sock));
    const mc = try dns.MulticastClient.connectToAddress(testing.allocator, addr, 500);
    defer mc.deinit();
    mc.inner.multicast_limits = .{ .max_pending = 0 };
    try testing.expectError(error.CollectionLimit, mc.queryMulticast("demo.local", .ptr, .{}));
    for ([_]dns.client.MulticastLimits{ .{ .max_responses = 1 }, .{ .max_bytes = 1 }, .{ .max_total_bytes = 1 } }) |limits| {
        mc.inner.multicast_limits = limits;
        const t = try std.Thread.spawn(.{}, Responder.run, .{sock});
        defer t.join();
        try testing.expectError(error.CollectionLimit, mc.queryMulticast("demo.local", .ptr, .{}));
        try testing.expectEqual(@as(usize, 0), mc.inner.multicast_bytes);
    }
}
