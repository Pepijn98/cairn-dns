const std = @import("std");
const testing = std.testing;
const dns = @import("dns");
const opts = @import("fuzz_options");

// A case number is a complete replay key. Keep the generator local to each
// case so changing the batch size never changes the preceding messages.
test "generated records, incomplete messages and segmented TCP frames" {
    if (opts.cases == 0) return error.EmptyBatch;
    for (0..opts.cases) |i| {
        const seed = opts.seed +% i;
        errdefer std.debug.print("Replay with zig build fuzz -Dfuzz-seed={d} -Dfuzz-cases=1\n", .{seed});
        try exercise(seed);
    }
}

fn exercise(seed: u64) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();
    var payload: [255]u8 = undefined;
    rand.bytes(&payload);
    var label_storage: [1024]u8 = undefined;
    var labels = std.heap.FixedBufferAllocator.init(&label_storage);
    try checkLabel(labels.allocator(), payload[0..rand.intRangeAtMost(usize, 0, 63)]);
    var label: [63]u8 = undefined;
    for (&label) |*c| c.* = 'a' + rand.uintLessThan(u8, 26);
    var name_buf: [128]u8 = undefined;
    const owner = try std.fmt.bufPrint(&name_buf, "{s}.example", .{label[0..rand.intRangeAtMost(usize, 1, 63)]});
    const names = [_][]const u8{ ".", "a\\.b.example", "back\\\\slash.example", "ns.example", "end\\.", owner };
    const target = names[rand.uintLessThan(usize, names.len)];
    const text = payload[0..rand.intRangeAtMost(usize, 0, payload.len)];
    var txt_buf: [264]u8 = undefined;
    const rr = dns.Record{
        .name = owner,
        .ttl = rand.int(u32),
        .data = switch (seed % 10) {
            0 => .{ .a = payload[0..4].* },
            1 => .{ .aaaa = payload[0..16].* },
            2 => .{ .cname = target },
            3 => .{ .ns = target },
            4 => .{ .ptr = target },
            5 => .{ .mx = .{ .preference = rand.int(u16), .exchange = target } },
            6 => .{ .srv = .{ .priority = rand.int(u16), .weight = rand.int(u16), .port = rand.int(u16), .target = target } },
            7 => .{ .soa = .{
                .mname = target,
                .rname = "admin.example",
                .serial = rand.int(u32),
                .refresh = 60,
                .retry = 30,
                .expire = 300,
                .minimum = 10,
            } },
            8 => .{ .txt = try dns.Txt.encodeBuf(&txt_buf, &.{ text, "v=test" }) },
            else => .{ .other = .{ .type = @fromBackingInt(@intCast(65280)), .data = text } },
        },
    };
    const data = [_]dns.Record{rr};
    const section = rand.uintLessThan(u8, 3);
    const msg = dns.Message{
        .header = .{
            .id = rand.int(u16),
            .options = .{ .qr = true, .rd = rand.boolean(), .aa = rand.boolean() },
            .question_count = 1,
            .answer_count = @intFromBool(section == 0),
            .authority_count = @intFromBool(section == 1),
            .additional_count = @intFromBool(section == 2),
        },
        .questions = &.{.{ .name = owner, .type = rr.data.recordType() }},
        .answers = if (section == 0) &data else &.{},
        .authorities = if (section == 1) &data else &.{},
        .additionals = if (section == 2) &data else &.{},
    };
    var buffer: [1024]u8 = undefined;
    const wire = try msg.encodeInto(&buffer);
    var storage: [8192]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    const alloc = fixed.allocator();
    var parsed = try dns.Message.parse(alloc, wire);
    defer parsed.deinit();
    try testing.expectEqualDeep(msg, parsed.value);
    var encoded: [1024]u8 = undefined;
    try testing.expectEqualSlices(u8, wire, try parsed.value.encodeInto(&encoded));

    // The generated wire always ends in a declared record, without padding.
    const cut = rand.uintLessThan(usize, wire.len);
    try expectIncomplete(alloc, wire[0..cut]);
    const frame = try dns.protocol.encodeFrame(alloc, wire);
    defer alloc.free(frame);
    var decoder = dns.FrameDecoder.init(alloc);
    defer decoder.deinit();
    const split = rand.uintLessThan(usize, frame.len);
    try decoder.push(frame[0..split]);
    try testing.expect((try decoder.next(alloc)) == null);
    try decoder.push(frame[split..]);
    const result = (try decoder.next(alloc)) orelse return error.MissingFrame;
    defer alloc.free(result);
    try testing.expectEqualSlices(u8, wire, result);
    try testing.expect((try decoder.next(alloc)) == null);
}

fn expectIncomplete(alloc: std.mem.Allocator, bytes: []const u8) !void {
    var message = dns.Message.parse(alloc, bytes) catch |err| switch (err) {
        error.TruncatedData => return,
        else => return err,
    };
    defer message.deinit();
    return error.AcceptedIncompleteMessage;
}

// Independent wire fixture, not produced by the library encoder.
const example = "\x12\x34\x81\x80\x00\x01\x00\x01\x00\x00\x00\x00" ++
    "\x03www\x07example\x00\x00\x01\x00\x01" ++
    "\xc0\x0c\x00\x01\x00\x01\x00\x00\x00\x3c\x00\x04\xc0\x00\x02\x01";

fn parseFixture(allocator: std.mem.Allocator) !void {
    var parsed = try dns.Message.parse(allocator, example);
    defer parsed.deinit();
    try testing.expectEqualStrings("www.example", parsed.value.answers[0].name);
    try testing.expectEqual([4]u8{ 192, 0, 2, 1 }, parsed.value.answers[0].data.a);
    const wire = try parsed.value.encodeAlloc(allocator);
    defer allocator.free(wire);
    try testing.expectEqualSlices(u8, example, wire);
}

test "independent compressed fixture, all prefix lengths and allocation failures" {
    try testing.checkAllAllocationFailures(testing.allocator, parseFixture, .{});
    for (0..example.len) |n| try expectIncomplete(testing.allocator, example[0..n]);
}

// Interpret fuzz input as the payload of a single wire label. This exercises
// binary octets independently of the presentation-name encoder.
fn labelCase(_: void, smith: *testing.Smith) !void {
    var buf: [63]u8 = undefined;
    try checkLabel(testing.allocator, buf[0..smith.slice(&buf)]);
}

fn checkLabel(allocator: std.mem.Allocator, input: []const u8) !void {
    const label = input[0..@min(input.len, 63)];
    var wire: [81]u8 = @splat(0);
    wire[5] = 1;
    wire[12] = @intCast(label.len);
    @memcpy(wire[13..][0..label.len], label);
    const end: usize = if (label.len == 0) 13 else 14 + label.len;
    wire[end + 1] = 1;
    wire[end + 3] = 1;
    const packet = wire[0 .. end + 4];
    var parsed = try dns.Message.parse(allocator, packet);
    defer parsed.deinit();
    var encoded: [81]u8 = undefined;
    try testing.expectEqualSlices(u8, packet, try parsed.value.encodeInto(&encoded));
}

test "fuzz arbitrary DNS label octets with Zig's test runner" {
    // Smith.slice decodes corpus entries as a little-endian u32 length and payload.
    const labels = [_][]const u8{ "", "example", ".", "\\", "a.b", "a\\b", "\x00\xff", "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" };
    const corpus = comptime blk: {
        var entries: [labels.len][]const u8 = undefined;
        for (labels, &entries) |label, *entry| {
            const prefix = std.mem.toBytes(std.mem.nativeToLittle(u32, label.len));
            entry.* = prefix ++ label;
        }
        break :blk entries;
    };
    try testing.fuzz({}, labelCase, .{ .corpus = &corpus });
}
