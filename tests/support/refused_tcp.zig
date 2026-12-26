const std = @import("std");

/// Keep the port occupied without leaving a listener or a bound, unconnected
/// socket. Darwin can silently drop SYNs to the latter. An established stream
/// only matches its existing peer, so new connections get a refusal.
pub const RefusedTcp = struct {
    address: std.net.Address,
    client: std.net.Stream,
    peer: std.net.Stream,

    pub fn init(port: u16) !RefusedTcp {
        const loopback = std.net.Address.initIp4(.{ 127, 0, 0, 1 }, port);
        var listener = try loopback.listen(.{});
        defer listener.deinit();

        const client = try std.net.tcpConnectToAddress(listener.listen_address);
        errdefer client.close();
        const peer = try listener.accept();
        return .{ .address = listener.listen_address, .client = client, .peer = peer.stream };
    }

    pub fn deinit(self: RefusedTcp) void {
        self.client.close();
        self.peer.close();
    }
};
