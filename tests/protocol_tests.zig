const std = @import("std");
const testing = std.testing;
const dns = @import("dns");

test "IPv4 and IPv6 formatting" {
    const allocator = testing.allocator;

    const v4 = dns.protocol.ipv4FromU32(0x7F000001);
    const v4_str = try std.fmt.allocPrint(allocator, "{f}", .{dns.Record{
        .name = "lo.local",
        .ttl = 60,
        .data = .{ .a = v4 },
    }});
    defer allocator.free(v4_str);
    try testing.expectEqualStrings("lo.local 60 in A 127.0.0.1", v4_str);

    const v6 = [_]u8{
        0x2a, 0x00, 0x14, 0x50, 0x40, 0x01, 0x08, 0x09,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x20, 0x0e,
    };
    var buf: [39]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try dns.protocol.formatIp6(v6, &w);
    try testing.expectEqualStrings("2a00:1450:4001:0809:0000:0000:0000:200e", w.buffered());

    const addr = std.Io.net.IpAddress{ .ip6 = .{ .bytes = v6, .port = 443 } };
    try testing.expectEqual(@as(u16, 443), addr.getPort());
    try testing.expectEqualSlices(u8, &v6, &addr.ip6.bytes);
}

test "Options packed struct matches RFC 1035 bit layout" {
    const query: dns.Options = .{ .rd = true };
    try testing.expectEqual(@as(u16, 0x0100), query.toU16());
    try testing.expect(query.isQuestion());
    try testing.expect(!query.qr);
    try testing.expectEqual(dns.Rcode.no_error, query.rcode);

    const nxdomain: dns.Options = .{ .qr = true, .aa = true, .rcode = .name_error };
    try testing.expectEqual(@as(u16, 0x8403), nxdomain.toU16());
    try testing.expect(!nxdomain.isQuestion());
    try testing.expectEqual(dns.Rcode.name_error, nxdomain.rcode);

    const refused = dns.Options.fromU16(0x8005);
    try testing.expect(refused.qr);
    try testing.expectEqual(dns.Rcode.refused, refused.rcode);
}

test "Message encodeInto/parse round-trip across all record types with compression" {
    const allocator = testing.allocator;

    var txt_buf: [64]u8 = undefined;
    const txt = try dns.Txt.encodeBuf(&txt_buf, &.{ "v=spf1", "env=prod", "plain" });

    const original = dns.Message{
        .header = .{ .id = 0x1234, .options = .{ .qr = true, .aa = true } },
        .questions = &.{
            .{ .name = "www.example.com", .type = .any },
        },
        .answers = &.{
            .{ .name = "www.example.com", .ttl = 60, .data = .{ .a = .{ 1, 2, 3, 4 } } },
            .{ .name = "www.example.com", .ttl = 120, .data = .{ .aaaa = .{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 } } },
            .{ .name = "www.example.com", .ttl = 300, .data = .{ .txt = txt } },
            .{ .name = "www.example.com", .ttl = 90, .data = .{ .cname = "svc.example.com" } },
            .{ .name = "www.example.com", .ttl = 600, .data = .{ .mx = .{ .preference = 10, .exchange = "mail.example.com" } } },
            .{ .name = "www.example.com", .ttl = 45, .data = .{ .srv = .{ .priority = 5, .weight = 20, .port = 8443, .target = "svc.example.com" } } },
            .{ .name = "www.example.com", .ttl = 60, .data = .{ .ptr = "svc.example.com" } },
            .{ .name = "www.example.com", .ttl = 3600, .data = .{ .ns = "ns1.example.com" } },
            .{ .name = "www.example.com", .ttl = 3600, .data = .{ .soa = .{
                .mname = "ns1.example.com",
                .rname = "admin.example.com",
                .serial = 2026010101,
                .refresh = 7200,
                .retry = 900,
                .expire = 1209600,
                .minimum = 300,
            } } },
            .{ .name = "www.example.com", .ttl = 10, .data = .{ .other = .{ .type = @fromBackingInt(@intCast(99)), .data = "abc" } } },
        },
    };

    var wire_buf: [512]u8 = undefined;
    const encoded = try original.encodeInto(&wire_buf);

    // Ensure suffix compression actually shrank the encoded packet.
    const alloc_encoded = try original.encodeAlloc(allocator);
    defer allocator.free(alloc_encoded);
    try testing.expectEqualSlices(u8, encoded, alloc_encoded);
    try testing.expect(encoded.len < 280);

    var decoded = try dns.Message.parse(allocator, encoded);
    defer decoded.deinit();

    const m = decoded.value;
    try testing.expectEqual(@as(u16, 0x1234), m.header.id);
    try testing.expect(m.header.options.qr);
    try testing.expect(m.header.options.aa);
    try testing.expectEqual(@as(usize, 1), m.questions.len);
    try testing.expectEqualStrings("www.example.com", m.questions[0].name);
    try testing.expectEqual(@as(usize, original.answers.len), m.answers.len);

    try testing.expectEqual([4]u8{ 1, 2, 3, 4 }, m.answers[0].data.a);
    try testing.expectEqual(@as(u8, 0x20), m.answers[1].data.aaaa[0]);

    const parsed_txt = m.answers[2].data.txt;
    try testing.expectEqualStrings("spf1", parsed_txt.get("v").?);
    try testing.expectEqualStrings("prod", parsed_txt.get("env").?);
    try testing.expect(parsed_txt.get("plain") == null);

    var txt_it = parsed_txt.iterator();
    try testing.expectEqualStrings("v=spf1", txt_it.next().?);
    try testing.expectEqualStrings("env=prod", txt_it.next().?);
    try testing.expectEqualStrings("plain", txt_it.next().?);
    try testing.expect(txt_it.next() == null);

    try testing.expectEqualStrings("svc.example.com", m.answers[3].data.cname);
    try testing.expectEqual(@as(u16, 10), m.answers[4].data.mx.preference);
    try testing.expectEqualStrings("mail.example.com", m.answers[4].data.mx.exchange);
    try testing.expectEqual(@as(u16, 8443), m.answers[5].data.srv.port);
    try testing.expectEqualStrings("svc.example.com", m.answers[6].data.ptr);
    try testing.expectEqualStrings("ns1.example.com", m.answers[7].data.ns);
    try testing.expectEqual(@as(u32, 2026010101), m.answers[8].data.soa.serial);
    try testing.expectEqualStrings("abc", m.answers[9].data.other.data);
}

test "Label decompression rejects cycles and reserved prefixes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var r1 = dns.protocol.Reader.init(&.{ 0xC0, 0x00 });
    try testing.expectError(error.InvalidCompressionPointer, r1.readName(arena.allocator()));

    var r2 = dns.protocol.Reader.init(&.{ 0x40, 0x00 });
    try testing.expectError(error.InvalidLabel, r2.readName(arena.allocator()));
}

test "FrameDecoder handles split and coalesced frames" {
    const allocator = testing.allocator;

    const f1 = try dns.protocol.encodeFrame(allocator, "hello");
    defer allocator.free(f1);
    const f2 = try dns.protocol.encodeFrame(allocator, "world!");
    defer allocator.free(f2);

    var dec = dns.FrameDecoder.init(allocator);
    defer dec.deinit();

    try dec.push(f1[0..3]);
    try testing.expect((try dec.next(allocator)) == null);
    try dec.push(f1[3..]);
    try dec.push(f2);

    const out1 = (try dec.next(allocator)).?;
    defer allocator.free(out1);
    try testing.expectEqualStrings("hello", out1);

    const out2 = (try dec.next(allocator)).?;
    defer allocator.free(out2);
    try testing.expectEqualStrings("world!", out2);

    try testing.expect((try dec.next(allocator)) == null);
}

test "ResolvConf parses IPv4, IPv6, CRLF, and rejects missing separator" {
    const allocator = testing.allocator;
    const text =
        "# comment\n" ++
        "search example.local\n" ++
        "nameserver 1.1.1.1\n" ++
        "nameserver\t2606:4700:4700::1111\r\n" ++
        "nameserver8.8.8.8\n";

    var conf = try dns.ResolvConf.parse(allocator, text);
    defer conf.deinit(allocator);

    try testing.expectEqual(@as(usize, 2), conf.nameservers.len);
    try testing.expectEqual(@as(u16, 53), conf.nameservers[0].getPort());
    try testing.expectEqual([4]u8{ 1, 1, 1, 1 }, dns.net.ipv4Octets(conf.nameservers[0]));
    try testing.expectEqual(@as(u16, 53), conf.nameservers[1].getPort());
}

test "Reverse DNS name formatters" {
    var v4_buf: [64]u8 = undefined;
    try testing.expectEqualStrings(
        "4.4.8.8.in-addr.arpa",
        dns.net.formatReverseIpv4(&v4_buf, .{ 8, 8, 4, 4 }),
    );

    const ip6 = try std.Io.net.Ip6Address.parse("2001:503:c27::2:30", 0);
    var v6_buf: [72]u8 = undefined;
    try testing.expectEqualStrings(
        "0.3.0.0.2.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.7.2.c.0.3.0.5.0.1.0.0.2.ip6.arpa",
        dns.net.formatReverseIpv6(&v6_buf, ip6.bytes),
    );
}

test "maximum length frames round-trip" {
    const payload = try testing.allocator.alloc(u8, 65535);
    defer testing.allocator.free(payload);
    @memset(payload, 42);
    const frame = try dns.protocol.encodeFrame(testing.allocator, payload);
    defer testing.allocator.free(frame);
    var d = dns.FrameDecoder.init(testing.allocator);
    defer d.deinit();
    try d.push(frame);
    const result = (try d.next(testing.allocator)).?;
    defer testing.allocator.free(result);
    try testing.expectEqualSlices(u8, payload, result);
}
test "impossible section counts are rejected before allocation" {
    var bytes: [12]u8 = @splat(0);
    for ([_]usize{ 4, 6, 8, 10 }) |i| {
        bytes[i + 1] = 1;
        try testing.expectError(error.TruncatedData, dns.Message.parseArena(testing.failing_allocator, &bytes));
        bytes[i + 1] = 0;
    }
}
test "escaped labels preserve boundaries and expanded length" {
    var buf: [512]u8 = undefined;
    const name = "a\\.b.c\\\\d.end\\.";
    const msg = dns.Message{ .questions = &.{ .{ .name = name, .type = .a }, .{ .name = name, .type = .aaaa } } };
    const bytes = try msg.encodeInto(&buf);
    try testing.expectEqual(@as(u8, 3), bytes[12]);
    var parsed = try dns.Message.parse(testing.allocator, bytes);
    defer parsed.deinit();
    try testing.expectEqualStrings(name, parsed.value.questions[1].name);
    try testing.expect(!dns.protocol.namesEqual(name, "a\\.b.c\\\\d.end"));
    const label = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ++ ".";
    const prefix = label ++ label ++ label;
    const valid = dns.Message{ .questions = &.{.{ .name = prefix ++ "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", .type = .a }} };
    const encoded = try valid.encodeInto(&buf);
    var good = try dns.Message.parse(testing.allocator, encoded);
    defer good.deinit();
    const bad = dns.Message{ .questions = &.{.{ .name = prefix ++ "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", .type = .a }} };
    try testing.expectError(error.InvalidLabel, bad.encodeInto(&buf));
    const segment = [_]u8{63} ++ @as([63]u8, @splat(97));
    var over = segment ++ segment ++ segment ++ segment ++ [_]u8{0};
    var reader = dns.protocol.Reader.init(&over);
    try testing.expectError(error.InvalidLabel, reader.readName(testing.failing_allocator));
}
test "SRV targets remain uncompressed even with shared suffix" {
    var buf: [512]u8 = undefined;
    const msg = dns.Message{ .answers = &.{.{ .name = "_svc._tcp.example", .ttl = 1, .data = .{ .srv = .{ .priority = 0, .weight = 1, .port = 80, .target = "host.example" } } }} };
    try testing.expect(std.mem.endsWith(u8, try msg.encodeInto(&buf), "\x04host\x07example\x00"));
}

test "name allocation respects remaining decode budget" {
    var r = dns.protocol.Reader.init("\x03abc\x00");
    r.allocation_budget = 2;
    try testing.expectError(error.MessageTooLarge, r.readName(testing.failing_allocator));
}

test "strict parser requires complete messages and exact structured RDATA" {
    const records = [_]dns.Record.Data{
        .{ .ns = "ns.example" },                                     .{ .cname = "host.example" },                                                      .{ .ptr = "service.example" },
        .{ .mx = .{ .preference = 1, .exchange = "mail.example" } }, .{ .srv = .{ .priority = 1, .weight = 1, .port = 80, .target = "host.example" } }, .{ .soa = .{ .mname = "ns.example", .rname = "admin.example", .serial = 1, .refresh = 2, .retry = 3, .expire = 4, .minimum = 5 } },
    };
    for (records) |record| {
        const message = dns.Message{ .answers = &.{.{ .name = ".", .data = record }} };
        var buf: [512]u8 = undefined;
        const wire = try message.encodeInto(&buf);
        var exact = try dns.Message.parse(testing.allocator, wire);
        defer exact.deinit();
        try testing.expectEqualDeep(record, exact.value.answers[0].data);
        buf[wire.len] = 0;
        const padded = buf[0 .. wire.len + 1];
        try testing.expectError(error.InvalidMessage, dns.Message.parse(testing.allocator, padded));
        var legacy = try dns.Message.parseWithMode(testing.allocator, padded, .compatible);
        defer legacy.deinit();
        // Header, root owner, type, class and TTL precede RDLENGTH.
        const len_field = buf[21..23];
        std.mem.writeInt(u16, len_field, std.mem.readInt(u16, len_field, .big) + 1, .big);
        try testing.expectError(error.InvalidMessage, dns.Message.parse(testing.allocator, padded));
        var compatible = try dns.Message.parseWithMode(testing.allocator, padded, .compatible);
        defer compatible.deinit();
        try testing.expectEqualDeep(record, compatible.value.answers[0].data);
    }
}

test "strict compression follows earlier verified boundaries only" {
    const header = "\x00\x00\x01\x00\x00\x02\x00\x00\x00\x00\x00\x00";
    const question = "\x03www\x07example\x00\x00\x01\x00\x01";
    const suffix = header ++ question ++ "\xc0\x10\x00\x01\x00\x01";
    var valid = try dns.Message.parse(testing.allocator, suffix);
    defer valid.deinit();
    try testing.expectEqualStrings("example", valid.value.questions[1].name);
    const non_label = header ++ question ++ "\xc0\x00\x00\x01\x00\x01";
    const forward = header ++ "\xc0\x12\x00\x01\x00\x01" ++ question;
    for ([_][]const u8{ non_label, forward }) |packet| {
        try testing.expectError(error.InvalidCompressionPointer, dns.Message.parse(testing.allocator, packet));
        var compat = try dns.Message.parseWithMode(testing.allocator, packet, .compatible);
        defer compat.deinit();
        try testing.expectEqual(@as(usize, 2), compat.value.questions.len);
    }
}
