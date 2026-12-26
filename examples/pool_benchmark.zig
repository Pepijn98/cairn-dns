//! Serial and concurrent loopback comparisons, including the first connection.
const rt = dns.net.runtime;
const std = @import("std");
const dns = @import("dns");

const Batch = struct {
    client: *dns.Client,
    every: usize,
    ready: std.atomic.Value(usize) = .init(0),
    gate: std.Io.Event = .unset,
};

const Worker = struct {
    samples: []u64,
    failure: ?anyerror = null,
    failed_query: usize = 0,

    fn run(self: *Worker, batch: *Batch) void {
        _ = batch.ready.fetchAdd(1, .release);
        batch.gate.waitUncancelable(rt.io);
        self.measure(batch) catch |err| {
            self.failure = err;
        };
    }

    fn measure(self: *Worker, batch: *Batch) !void {
        var previous = rt.now();
        for (self.samples, 1..) |*ns, i| {
            errdefer self.failed_query = i;
            const large = i % batch.every == 0;
            const addresses = try batch.client.lookupA(if (large) "large.test" else "demo.test", 80);
            const count = addresses.len;
            batch.client.allocator.free(addresses);
            if (count != @as(usize, if (large) 40 else 1)) return error.UnexpectedAnswer;
            const end = rt.now();
            ns.* = rt.elapsed(previous, end);
            previous = end;
        }
    }
};

fn trial(allocator: std.mem.Allocator, handler: dns.Handler, out: *std.Io.Writer, callers: usize, every: usize, limit: u16, samples: []u64) !dns.ClientStats {
    // The local stress run exceeds the default server rate limit.
    var server = dns.Server.init(allocator, .{ .port = 0, .max_udp_requests_per_second = @max(1000, samples.len) }, handler);
    defer server.deinit();
    try server.start();
    const client = try dns.Client.connect(allocator, .{
        .server = try std.Io.net.IpAddress.parse("127.0.0.1", server.udp_port.?),
        .tcp_pool = .{ .enabled = limit != 0, .max_connections = limit },
    });
    defer client.deinit();
    var batch = Batch{ .client = client, .every = every };
    var workers: [4]Worker = undefined;
    var threads: [4]std.Thread = undefined;
    var started: usize = 0;
    errdefer {
        batch.gate.set(rt.io);
        for (threads[0..started]) |t| t.join();
    }
    const size = samples.len / callers;
    for (workers[0..callers], 0..) |*worker, i| {
        worker.* = .{ .samples = samples[i * size ..][0..size] };
        threads[i] = try std.Thread.spawn(.{}, Worker.run, .{ worker, &batch });
        started += 1;
    }
    while (batch.ready.load(.acquire) != callers) rt.sleep(std.time.ns_per_ms);
    const start = rt.now();
    batch.gate.set(rt.io);
    for (threads[0..started]) |t| t.join();
    started = 0;
    const duration = rt.elapsed(start, rt.now());
    const s = client.stats();
    errdefer reportFailure(s);
    for (workers[0..callers], 1..) |w, index| {
        if (w.failure) |err| {
            std.debug.print("Pool benchmark failed with {s} (callers={d}, fallback={d}%, cap={d}, worker={d}, query={d})\n", .{
                @errorName(err), callers, 100 / every, limit, index, w.failed_query,
            });
            return err;
        }
    }

    if (s.outcomes.ok != samples.len or s.tcp_fallback.ok != samples.len / every or
        s.udp.sent != samples.len or s.tcp.sent != samples.len / every) return error.UnexpectedTraffic;
    if (limit != 0 and (s.pool.created > limit or s.pool.hits + s.pool.misses != s.tcp.sent))
        return error.UnexpectedPoolStats;
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    const qps = @as(f64, @floatFromInt(samples.len)) * std.time.ns_per_s / @as(f64, @floatFromInt(duration));
    try out.print("{d:7} {d:8}% {d:5} {d:9.1} {d:8.3} {d:8.3} {d:8.3} {d:8} {d:7} {d:7}\n", .{
        callers,
        100 / every,
        limit,
        qps,
        percentileMs(samples, 50),
        percentileMs(samples, 95),
        percentileMs(samples, 99),
        s.tcp_connect.ok,
        s.pool.hits,
        s.pool.exhaustions,
    });
    try out.flush();
    return s;
}

pub fn reportFailure(s: dns.ClientStats) void {
    std.debug.print("UDP sent={d} received={d} setup resource errors={d} retries={d} recovered={d} retry failures={d} TCP sent={d} fallbacks={d}\n", .{
        s.udp.sent,              s.udp.received,              s.udp_socket_resource_errors, s.udp_socket_retries,
        s.udp_socket_recoveries, s.udp_socket_retry_failures, s.tcp.sent,                   s.tcp_fallbacks,
    });
}

pub fn printHealth(out: *std.Io.Writer, s: dns.ClientStats) !void {
    try out.print("UDP setup   Resource errors {d}   Retries {d}   Recovered {d}   Retry failures {d}", .{
        s.udp_socket_resource_errors, s.udp_socket_retries, s.udp_socket_recoveries, s.udp_socket_retry_failures,
    });
    if (s.udp_socket_recoveries != 0 or s.udp_socket_retry_failures != 0)
        try out.print("   Recovery {d:.1}%", .{s.udpSocketRecoveryPercent()});
    try out.writeByte('\n');
}

const header = "Callers  Fallback   Cap       QPS   p50 ms   p95 ms   p99 ms  Connects    Hits   Waits\n";

pub fn stress(allocator: std.mem.Allocator, handler: dns.Handler, out: *std.Io.Writer) !void {
    const samples = try allocator.alloc(u64, 1_000_000);
    defer allocator.free(samples);
    try out.writeAll(header);
    try out.flush();
    const s = try trial(allocator, handler, out, 4, 10, 1, samples);
    try out.print("Completed {d}   OK {d}   UDP sends {d}   TCP fallbacks {d}   Timeouts {d}   Failed {d}\n", .{
        s.completed(), s.outcomes.ok, s.udp.sent, s.tcp_fallback.ok, s.outcomes.timeout, s.outcomes.failed,
    });
    try printHealth(out, s);
    try out.flush();
    if (s.completed() != samples.len or s.queries != samples.len or s.in_flight != 0 or
        s.udp_socket_retry_failures != 0 or s.udp_socket_resource_errors != s.udp_socket_retries or
        s.udp_socket_recoveries > s.udp_socket_retries) return error.UnexpectedRetryStats;
}

pub fn run(allocator: std.mem.Allocator, handler: dns.Handler, out: *std.Io.Writer) !void {
    var samples: [800]u64 = undefined;
    try out.writeAll(header);
    for ([_]usize{ 1, 4 }) |callers| {
        for ([_]usize{ 100, 10, 1 }) |every| {
            for ([_]u16{ 0, 1, 4 }) |limit| {
                if (callers == 1 and limit == 1) continue;
                _ = try trial(allocator, handler, out, callers, every, limit, &samples);
            }
        }
    }
}

pub fn percentileMs(sorted_ns: []const u64, p: u8) f64 {
    const rank = (sorted_ns.len * p + 99) / 100;
    return @as(f64, @floatFromInt(sorted_ns[rank - 1])) / std.time.ns_per_ms;
}
