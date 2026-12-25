//! Public DNS client API.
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

test {
    _ = @import("client/udp_setup.zig");
    if (@import("builtin").os.tag == .windows) _ = @import("windows_connect.zig");
}
