"""Prepare a split-process local benchmark on a disposable 0.17.1 checkout."""
from pathlib import Path
import sys

repo = Path(sys.argv[1])
stats = repo / "examples/stats.zig"
pool = repo / "examples/pool_benchmark.zig"



def between(text, start, end, replacement):
    i = text.index(start)
    j = text.index(end, i)
    return text[:i] + replacement + text[j:]


# Preserve each revision's argument handling, output writer and Resolver.
root = stats.read_text(encoding="utf-8")
root = between(root, "    var prometheus = false;", "    var resolver = Resolver{};", "")
root = root[:root.index("    if (stress) return benchmark.stress")] + r'''
    if (args.len == 2 and std.mem.eql(u8, args[1], "serve")) {
        var server = dns.Server.init(allocator, .{ .port = 0, .max_udp_requests_per_second = 8000 }, handler);
        {
            defer server.deinit();
            try server.start();
            if (server.tcp_port.? != server.udp_port.?) return error.PortMismatch;
            try out.print("READY {d}\n", .{server.udp_port.?});
            try out.flush();
            // The controller releases the server after the client exits.
            var signal: [1]u8 = undefined;
            if (try std.Io.File.stdin().readStreaming(init.io, &.{&signal}) != 1 or signal[0] != 'x')
                return error.ControllerDisconnected;
        }
        if (server.tcpWorkerCount() != 0) return error.WorkersRemaining;
        try out.writeAll("STOPPED\n");
        return out.flush();
    }
    if (args.len != 5) return error.ExpectedTrial;
    const port = try std.fmt.parseInt(u16, args[1], 10);
    const callers = try std.fmt.parseInt(usize, args[2], 10);
    if (callers != 1 and callers != 4) return error.InvalidCallers;
    const n = try std.fmt.parseInt(usize, args[3], 10);
    if (n != 800 and n != 8000) return error.InvalidSize;
    const udp = std.mem.eql(u8, args[4], "udp");
    const pooled = std.mem.eql(u8, args[4], "pool");
    if (!udp and !pooled and !std.mem.eql(u8, args[4], "fresh")) return error.UnknownMode;
    const samples = try allocator.alloc(u64, n);
    defer allocator.free(samples);
    _ = try benchmark.trial(allocator, port, out, callers, if (udp) n + 1 else 1, if (pooled) 4 else 0, samples);
    try out.flush();
}
'''
stats.write_text(root, encoding="utf-8")

text = pool.read_text(encoding="utf-8")
text = text.replace("fn trial(allocator: std.mem.Allocator, handler: dns.Handler,",
                    "pub fn trial(allocator: std.mem.Allocator, port: u16,")
text = between(text, "    // The local stress run", "    const client = try dns.Client.connect", "")
text = text.replace("server.udp_port.?", "port")
text = between(text, "    std.mem.sort(u64, samples", "    return s;", r'''
    const fallbacks = samples.len / every;
    if (s.completed() != samples.len or s.in_flight != 0 or s.outcomes.timeout != 0 or
        s.outcomes.failed != 0 or s.udp_socket_resource_errors != 0 or
        s.udp.received != samples.len or s.udp.ignored != 0 or s.tcp.ignored != 0 or
        s.udp_truncated_responses != fallbacks or s.tcp.received != fallbacks or
        s.tcp_fallback.completed() != fallbacks or s.tcp_connect.completed() != s.tcp_connect.ok)
        return error.UnexpectedStats;
    if (limit == 0 and (s.tcp_connect.ok != fallbacks or s.pool.hits != 0 or s.pool.misses != 0))
        return error.UnexpectedFreshStats;
    if (limit != 0 and (s.tcp_connect.ok == 0 or s.tcp_connect.ok > callers or
        s.pool.hits + s.tcp_connect.ok != fallbacks)) return error.UnexpectedReuse;

    // Output only after the workers join. Keep each caller's original order.
    try out.print("RESULT {d} {d} {d} {d} {d} {d}\n", .{
        callers, s.outcomes.ok, s.tcp_fallback.ok, s.tcp_connect.ok, s.pool.hits, duration,
    });
    for (samples) |ns| try out.print("{d} ", .{ns});
    try out.writeByte('\n');
    try out.flush();
''')
pool.write_text(text[:text.index("pub fn printHealth(")], encoding="utf-8")
