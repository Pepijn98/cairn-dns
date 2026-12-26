const std = @import("std");

/// Keep the port occupied without leaving a listener or a bound, unconnected
/// socket. Darwin can silently drop SYNs to the latter. An established stream
/// only matches its existing peer, so new connections get a refusal.
pub const RefusedTcp = struct {
    address: std.Io.net.IpAddress,
    client: std.Io.net.Stream,
    peer: std.Io.net.Stream,

    pub fn init(port: u16) !RefusedTcp {
        const loopback = std.Io.net.IpAddress{ .ip4 = .loopback(port) };
        var listener = try loopback.listen(std.testing.io, .{});
        defer listener.deinit(std.testing.io);

        const client = try listener.socket.address.connect(std.testing.io, .{ .mode = .stream });
        errdefer client.close(std.testing.io);
        const peer = try listener.accept(std.testing.io);
        return .{ .address = listener.socket.address, .client = client, .peer = peer };
    }

    pub fn deinit(self: RefusedTcp) void {
        self.client.close(std.testing.io);
        self.peer.close(std.testing.io);
    }
};
