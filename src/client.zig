//! Public DNS client API.
const rt = @import("runtime.zig");
const core = @import("client/core.zig");

pub const TcpPoolConfig = core.TcpPoolConfig;
pub const Allocator = core.Allocator;
pub const Error = core.Error;
pub const Transport = core.Transport;
pub const Config = core.Config;
pub const Operation = core.Operation;
pub const QueryOptions = core.QueryOptions;
pub const MulticastLimits = core.MulticastLimits;
pub const Client = core.Client;

test "socket setup preserves resource exhaustion and existing error categories" {
    const expect = @import("std").testing.expectEqual;
    try expect(error.SystemResources, core.socketError(error.SystemResources));
    try expect(error.SocketError, core.socketError(error.ProtocolNotSupported));
    try expect(error.SystemResources, core.ioError(error.SystemResources));
    try expect(error.NetworkError, core.ioError(error.ConnectionRefused));
    try expect(error.Timeout, core.ioError(error.ConnectionTimedOut));
    try expect(error.Cancelled, core.ioError(error.Cancelled));
    try expect(error.ConnectionClosed, core.ioError(error.ConnectionResetByPeer));
}

test "connection refusal counts as a failure in direct and fallback metrics" {
    try expectConnectOutcome(error.ConnectionRefused, 1, 0);
}

test "connection timeout counts separately from refusal in direct and fallback metrics" {
    try expectConnectOutcome(error.ConnectionTimedOut, 0, 1);
    try expectConnectOutcome(error.Timeout, 0, 1);
}

fn expectConnectOutcome(socket_error: anyerror, failed: u64, timeout: u64) !void {
    const std = @import("std");
    const metrics = @import("stats.zig");
    const expect = std.testing.expectEqual;
    const err = core.ioError(socket_error);
    const sample = metrics.TcpSample.connection(rt.now(), err);
    var direct = metrics.TcpConnectMonitor{};
    direct.record(sample);

    var store = metrics.Store.init();
    var request = store.begin(.a);
    request.startFallback();
    store.recordConnect(sample);
    request.fail(err);

    const stats = store.snapshot();
    for ([_]metrics.TcpStats{ direct.stats(), stats.tcp_connect, stats.tcp_fallback }) |phase| {
        try expect(1, phase.completed());
        try expect(failed, phase.failed);
        try expect(timeout, phase.timeout);
        try expect(0, phase.ok);
        try expect(0, phase.cancelled);
    }
    try expect(1, stats.tcp_fallbacks);
    try expect(1, stats.completed());
    try expect(0, stats.in_flight);
    try expect(failed, stats.outcomes.failed);
    try expect(timeout, stats.outcomes.timeout);
}

test {
    _ = @import("client/udp_setup.zig");
    if (@import("builtin").os.tag == .windows) _ = @import("windows_connect.zig");
}
