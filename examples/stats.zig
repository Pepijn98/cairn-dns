//! Run with zig build stats or zig build stats -- --prometheus.
//! All traffic stays on loopback. Missing names and TCP retries are intentional.
const std = @import("std");
const dns = @import("dns");

const Resolver = struct {
    fn handle(_: *Resolver, arena: std.mem.Allocator, request: dns.Message, _: dns.RequestContext) !dns.Message {
        if (request.questions.len != 1) return dns.server.errorResponse(request, .format_error);
        const q = request.questions[0];
        if (dns.protocol.namesEqual(q.name, "missing.test")) return dns.server.errorResponse(request, .name_error);
        // A larger response goes through the server's normal truncation path.
        const count: usize = if (dns.protocol.namesEqual(q.name, "large.test")) 40 else 1;
        const answers = try arena.alloc(dns.Record, count);
        for (answers, 1..) |*answer, i| {
            answer.* = .{
                .name = q.name,
                .ttl = 60,
                .data = switch (q.type) {
                    .a => .{ .a = .{ 192, 0, 2, @intCast(i) } },
                    .aaaa => .{ .aaaa = [_]u8{0} ** 15 ++ [_]u8{1} },
                    else => return dns.server.errorResponse(request, .not_implemented),
                },
            };
        }
        return .{ .header = .{ .id = request.header.id, .options = .{ .qr = true } }, .questions = request.questions, .answers = answers };
    }
};

pub fn main() !void {
    const allocator = std.heap.smp_allocator;
    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);
    const prometheus = args.len == 2 and std.mem.eql(u8, args[1], "--prometheus");
    if (args.len > 1 and !prometheus) return error.ExpectedPrometheusFlag;

    var resolver = Resolver{};
    var server = dns.Server.init(allocator, .{ .host = "127.0.0.1", .port = 0 }, dns.Handler.init(&resolver, Resolver.handle));
    defer server.deinit();
    try server.start();
    const client = try dns.Client.connectIp(allocator, "127.0.0.1", server.udp_port.?, .udp);
    defer client.deinit();

    var buffer: [4096]u8 = undefined;
    var stdout = std.fs.File.stdout().writer(&buffer);
    const out = &stdout.interface;
    var previous = client.stats();
    if (!prometheus) {
        try out.writeAll("DNS client  /  loopback demo\n\n  Queries     QPS       OK     Mean ms     P95 ms   NXDOMAIN   Fallbacks\n");
        try out.flush();
    }
    for (0..5) |batch| {
        for (0..10) |i| {
            switch (i) {
                0 => {
                    var reply = try client.query("missing.test", .a, .{});
                    defer reply.deinit();
                },
                1, 2, 3 => allocator.free(try client.lookupAaaa("demo.test", 80)),
                else => allocator.free(try client.lookupA(if (i == 9) "large.test" else "demo.test", 80)),
            }
            if (!prometheus) std.Thread.sleep((10 + batch * 5) * std.time.ns_per_ms);
        }
        if (!prometheus) {
            const now = client.stats();
            try out.print("{d:9} {d:7.1} {d:7.1}% {d:11.3} {d:10.3} {d:10} {d:11}\n", .{
                now.queries,                  now.qpsSince(&previous),       now.successPercent(), now.latency.meanMs(),
                now.latency.percentileMs(95), now.responsesFor(.name_error), now.tcp_fallbacks,
            });
            try out.flush();
            previous = now;
        }
    }
    const stats = client.stats();
    if (prometheus) {
        try stats.writePrometheus(out);
    } else {
        try out.print("\nA {d}   AAAA {d}   UDP {d}   TCP {d}   Sent {d} B   Received {d} B\n", .{
            stats.query_types.a,                         stats.query_types.aaaa,                              stats.udp.sent, stats.tcp.sent,
            stats.udp.bytes_sent + stats.tcp.bytes_sent, stats.udp.bytes_received + stats.tcp.bytes_received,
        });
    }
    try out.flush();
}
