//! Run zig build stats, optionally followed by -- --pool, -- --prometheus,
//! -- --summary, -- --benchmark-pool, -- --stress-udp or -- --measure-stress-udp.
//! All traffic stays on loopback. Missing names and TCP retries are intentional.
const rt = dns.net.runtime;
const std = @import("std");
const dns = @import("dns");
const benchmark = @import("pool_benchmark.zig");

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
                    .aaaa => .{ .aaaa = @as([15]u8, @splat(0)) ++ [_]u8{1} },
                    else => return dns.server.errorResponse(request, .not_implemented),
                },
            };
        }
        return .{ .header = .{ .id = request.header.id, .options = .{ .qr = true } }, .questions = request.questions, .answers = answers };
    }
};

// Measure only the stress process, excluding the build runner and compiler.
fn measureStress(init: std.process.Init) !void {
    const exe = try std.process.executablePathAlloc(init.io, init.arena.allocator());
    var child = try std.process.spawn(init.io, .{
        .argv = &.{ exe, "--stress-udp" },
        .request_resource_usage_statistics = true,
    });
    defer child.kill(init.io);
    switch (try child.wait(init.io)) {
        .exited => |code| if (code != 0) return error.StressFailed,
        else => return error.StressFailed,
    }
    const bytes = child.resource_usage_statistics.getMaxRss() orelse return error.PeakMemoryUnavailable;
    std.debug.print("Stress peak RSS: {d} bytes\n", .{bytes});
}

pub fn main(init: std.process.Init) !void {
    const allocator = std.heap.smp_allocator;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2 and std.mem.eql(u8, args[1], "--measure-stress-udp")) return measureStress(init);
    var prometheus = false;
    var pooled = false;
    var summary = false;
    var compare = false;
    var stress = false;
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--prometheus")) {
            prometheus = true;
        } else if (std.mem.eql(u8, arg, "--pool")) {
            pooled = true;
        } else if (std.mem.eql(u8, arg, "--summary")) {
            summary = true;
        } else if (std.mem.eql(u8, arg, "--benchmark-pool")) {
            compare = true;
        } else if (std.mem.eql(u8, arg, "--stress-udp")) {
            stress = true;
        } else return error.ExpectedStatsOption;
    }
    if (((compare or stress) and args.len != 2) or (prometheus and summary)) return error.IncompatibleOptions;

    var resolver = Resolver{};
    const handler = dns.Handler.init(&resolver, Resolver.handle);
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    if (stress) return benchmark.stress(allocator, handler, out);
    if (compare) return benchmark.run(allocator, handler, out);

    var server = dns.Server.init(allocator, .{ .port = 0 }, handler);
    defer server.deinit();
    try server.start();
    if (summary) {
        try printSummary(allocator, server.udp_port.?, out, pooled);
        return out.flush();
    }

    const client = try dns.Client.connect(allocator, .{
        .server = try std.Io.net.IpAddress.parse("127.0.0.1", server.udp_port.?),
        .tcp_pool = .{ .enabled = pooled },
    });
    defer client.deinit();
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
            if (!prometheus) rt.sleep((10 + batch * 5) * std.time.ns_per_ms);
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
        try out.print("UDP truncated {d}/{d} ({d:.1}%)\n\n", .{
            stats.udp_truncated_responses, stats.udp.received - stats.udp.ignored, stats.udpTruncationPercent(),
        });
        try out.writeAll("Phase           OK   Failed   Timeout   Cancelled   Mean ms   P95 ms   P99 ms\n");
        try printPhase(out, "TCP connect", &stats.tcp_connect);
        try printPhase(out, "TCP fallback", &stats.tcp_fallback);
        try benchmark.printHealth(out, stats);
        if (pooled) {
            const pool = stats.pool;
            try out.print("\nPool   Created {d}   Reused {d} ({d:.1}% hits)   Misses {d}   Active {d}   Idle {d}\n", .{
                pool.created, pool.hits, pool.hitPercent(), pool.misses, pool.active, pool.idle,
            });
            try out.print("Acquire p95 {d:.3} ms   Waits {d}   Evicted {d} idle / {d} stale   Reconnects {d} ({d} failed)\n", .{
                pool.acquisition.percentileMs(95), pool.exhaustions, pool.idle_evictions, pool.stale_evictions, pool.reconnect_attempts, pool.reconnect_failures,
            });
        }
    }
    try out.flush();
}

fn printPhase(out: *std.Io.Writer, label: []const u8, stats: *const dns.TcpStats) !void {
    try out.print("{s:<12} {d:5} {d:8} {d:9} {d:11} {d:9.3} {d:8.3} {d:8.3}\n", .{
        label,                  stats.ok,                       stats.failed,                   stats.timeout, stats.cancelled,
        stats.latency.meanMs(), stats.latency.percentileMs(95), stats.latency.percentileMs(99),
    });
}

fn printSummary(allocator: std.mem.Allocator, port: u16, out: *std.Io.Writer, pooled: bool) !void {
    const scenarios = [_]struct {
        label: []const u8,
        name: []const u8 = "demo.test",
        transport: dns.client.Transport = .udp,
        aaaa: bool = false,
        answers: ?usize = 1, // null expects NXDOMAIN
    }{
        .{ .label = "A (UDP)" },
        .{ .label = "AAAA (UDP)", .aaaa = true },
        .{ .label = "NXDOMAIN (UDP)", .name = "missing.test", .answers = null },
        .{ .label = "40 A (TCP reused)", .name = "large.test", .transport = .tcp, .answers = 40 },
        .{ .label = "40 A (UDP -> TCP)", .name = "large.test", .answers = 40 },
    };

    try out.writeAll("Lookup              Queries       QPS   p50 ms   p95 ms   p99 ms   RX B/q   Fallbacks\n");
    for (scenarios) |scenario| {
        const client = try dns.Client.connect(allocator, .{
            .server = try std.Io.net.IpAddress.parse("127.0.0.1", port),
            .transport = scenario.transport,
            .tcp_pool = .{ .enabled = pooled and scenario.transport == .udp },
        });
        defer client.deinit();

        // Time complete lookups, including any TCP retry, without the demo's pauses.
        var samples: [200]u64 = undefined;
        const before = client.stats();
        var previous = rt.now();
        for (&samples, 1..) |*ns, i| {
            errdefer {
                std.debug.print("Lookup benchmark failed (scenario={s}, query={d})\n", .{ scenario.label, i });
                benchmark.reportFailure(client.stats());
            }
            const result = if (scenario.aaaa)
                client.lookupAaaa(scenario.name, 0)
            else
                client.lookupA(scenario.name, 0);
            if (result) |addresses| {
                defer allocator.free(addresses);
                if (scenario.answers != addresses.len) return error.UnexpectedAnswer;
            } else |err| {
                if (err != error.NameError or scenario.answers != null) return err;
            }
            const end = rt.now();
            ns.* = rt.elapsed(previous, end);
            previous = end;
        }
        const now = client.stats();
        const received = now.udp.bytes_received + now.tcp.bytes_received;
        std.mem.sort(u64, &samples, {}, std.sort.asc(u64));
        try out.print("{s:<18} {d:8} {d:9.1} {d:8.3} {d:8.3} {d:8.3} {d:8} {d:11}\n", .{
            scenario.label,
            now.completed(),
            now.qpsSince(&before),
            benchmark.percentileMs(&samples, 50),
            benchmark.percentileMs(&samples, 95),
            benchmark.percentileMs(&samples, 99),
            received / now.completed(),
            now.tcp_fallbacks,
        });
        try out.flush();
    }
}
