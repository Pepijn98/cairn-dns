"""Convert the pinned pool harness into single-trial client and server roles.

Run on a disposable checkout, either untouched or after Phase 2 probes.
The DNS library, resolver and caller timing loop stay as built for Phase 2.
"""
from pathlib import Path
import sys

repo = Path(sys.argv[1])
stats = repo / "examples/stats.zig"
pool = repo / "examples/pool_benchmark.zig"
probes = repo / "src/probe.zig"


def between(text, start, end, replacement):
    i = text.index(start)
    j = text.index(end, i)
    return text[:i] + replacement + text[j:]


# Preserve each revision's argument handling, output writer and Resolver.
root = stats.read_text(encoding="utf-8")
root = between(root, "    var prometheus = false;", "    var resolver = Resolver{};", "")
root = root[:root.index("    if (stress) return benchmark.stress")] + r'''
    if (args.len == 2 and std.mem.eql(u8, args[1], "serve")) {
        var server = dns.Server.init(allocator, .{ .port = 0 }, handler);
        {
            defer server.deinit();
            try server.start();
            if (server.tcp_port.? != server.udp_port.?) return error.PortMismatch;
            try out.print("READY {d}\n", .{server.udp_port.?});
            try out.flush();
            // The controller releases the server after the client exits.
            var signal: [1]u8 = undefined;
            if (std.os.linux.read(0, &signal, 1) != 1 or signal[0] != 'x')
                return error.ControllerDisconnected;
        }
        if (server.tcpWorkerCount() != 0) return error.WorkersRemaining;
        // SERVER_REPORT
        try out.writeAll("STOPPED\n");
        return out.flush();
    }
    if (args.len != 3) return error.ExpectedPortAndCallers;
    const port = try std.fmt.parseInt(u16, args[1], 10);
    const callers = try std.fmt.parseInt(usize, args[2], 10);
    if (callers != 1 and callers != 4) return error.InvalidCallers;
    var samples: [800]u64 = undefined;
    _ = try benchmark.trial(allocator, port, out, callers, 1, 0, &samples);
    // CLIENT_REPORT
    try out.flush();
}
'''
if probes.exists():
    # The probe buffers now belong to separate processes. Require every
    # expected event on this side and no events belonging to the other.
    p = probes.read_text(encoding="utf-8")
    p = p[:p.index("fn entry(")]
    p = p.replace("callers: usize", "server: bool")
    p = between(p, "        const micro =", "        if (n == 0)", '''        const name = @tagName(metric);
        const remote = std.mem.eql(u8, name, "accept") or std.mem.startsWith(u8, name, "worker_");
        const expected = !std.mem.startsWith(u8, name, "empty_") and remote == server;
        if (n != @as(usize, if (expected) 800 else 0)) return error.InvalidProbeCount;
''')
    p = p.replace("NS {d} {s}", "NS {s}").replace("callers, @tagName(metric)", "name")
    probes.write_text(p, encoding="utf-8")
    root = root.replace("// SERVER_REPORT", "try probe.report(out, true);")
    root = root.replace("// CLIENT_REPORT", "try probe.report(out, false);")
stats.write_text(root, encoding="utf-8")

text = pool.read_text(encoding="utf-8")
text = text.replace("fn trial(allocator: std.mem.Allocator, handler: dns.Handler,",
                    "pub fn trial(allocator: std.mem.Allocator, port: u16,")
text = between(text, "    // The local stress run", "    const client = try dns.Client.connect", "")
text = text.replace("server.udp_port.?", "port")
text = between(text, "    const qps =", "    return s;", r'''    if (s.completed() != samples.len or s.in_flight != 0 or s.tcp_connect.ok != samples.len or
        s.outcomes.timeout != 0 or s.outcomes.failed != 0 or s.udp_socket_resource_errors != 0 or
        s.udp.received != samples.len or s.udp.ignored != 0 or s.tcp.ignored != 0 or
        s.udp_truncated_responses != samples.len or s.tcp.received != samples.len or
        s.tcp_fallback.completed() != samples.len or s.tcp_connect.completed() != samples.len or
        s.pool.hits != 0 or s.pool.misses != 0) return error.UnexpectedStats;
    var total: u64 = 0;
    for (samples) |ns| total += ns;
    try out.print("RESULT {d} {d} {d} {d} {d} {d} {d} {d} {d}\n", .{
        callers, s.outcomes.ok, s.tcp_fallback.ok, s.tcp_connect.ok, duration, total,
        samples[399], samples[759], samples[791],
    });
    try out.flush();
''')
pool.write_text(text[:text.index("pub fn printHealth(")], encoding="utf-8")
