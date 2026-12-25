const std = @import("std");
const posix = std.posix;
const protocol = @import("protocol.zig");
const client_mod = @import("client.zig");
const net = @import("net.zig");

pub const Allocator = std.mem.Allocator;

pub const Config = struct {
    interface: ?net.MulticastInterface = null,
    limits: client_mod.MulticastLimits = .{},
    default_timeout_ms: u64 = 5_000,
};

/// Multicast DNS (mDNS, RFC 6762) client joining `224.0.0.251:5353` or `ff02::fb:5353`.
pub const MulticastClient = struct {
    inner: *client_mod.Client,
    default_timeout_ms: u64,

    pub fn connect(allocator: Allocator, config: Config) client_mod.Error!*MulticastClient {
        const use_ipv6 = if (config.interface) |iface|
            iface.address.any.family == posix.AF.INET6
        else
            false;

        const mcast_addr = if (use_ipv6)
            std.net.Address.parseIp("ff02::fb", 5353) catch return error.InvalidIpAddress
        else
            std.net.Address.parseIp("224.0.0.251", 5353) catch return error.InvalidIpAddress;

        const inner = try client_mod.Client.createUdp(allocator, mcast_addr, config.default_timeout_ms, true);
        errdefer inner.deinit();

        inner.multicast_limits = config.limits;
        if (use_ipv6) {
            const iface_index: u32 = if (config.interface) |iface| iface.index else 0;
            net.joinMulticastGroupV6(inner.socket.?, mcast_addr.in6.sa.addr, iface_index) catch return error.SocketError;
            if (config.interface != null) {
                net.setIPv6MulticastIF(inner.socket.?, iface_index) catch return error.SocketError;
            }
        } else {
            const iface_ip: [4]u8 = if (config.interface) |iface|
                net.ipv4Octets(iface.address)
            else
                .{ 0, 0, 0, 0 };
            net.joinMulticastGroupV4(inner.socket.?, net.ipv4Octets(mcast_addr), iface_ip) catch return error.SocketError;
            if (config.interface != null) {
                net.setIPMulticastIF(inner.socket.?, iface_ip) catch return error.SocketError;
            }
        }

        const self = try allocator.create(MulticastClient);
        self.* = .{ .inner = inner, .default_timeout_ms = config.default_timeout_ms };
        return self;
    }

    /// Creates a multicast client targeting an explicit address (useful for loopback tests).
    pub fn connectToAddress(
        allocator: Allocator,
        address: std.net.Address,
        default_timeout_ms: u64,
    ) client_mod.Error!*MulticastClient {
        const inner = try client_mod.Client.createUdp(allocator, address, default_timeout_ms, true);
        errdefer inner.deinit();

        const self = try allocator.create(MulticastClient);
        self.* = .{ .inner = inner, .default_timeout_ms = default_timeout_ms };
        return self;
    }

    /// Includes both single-response queries and multicast collections.
    pub fn stats(self: *const MulticastClient) @import("stats.zig").Snapshot {
        return self.inner.stats();
    }

    pub fn close(self: *MulticastClient) void {
        self.inner.close();
    }

    pub fn deinit(self: *MulticastClient) void {
        const alloc = self.inner.allocator;
        self.inner.deinit();
        alloc.destroy(self);
    }

    /// Sends an mDNS query (ID `0`, `rd = false` per RFC 6762 §18.1) and collects all responses
    /// arriving within `opts.timeout_ms` (or `Config.default_timeout_ms`).
    pub fn queryMulticast(
        self: *MulticastClient,
        host: protocol.Name,
        record_type: protocol.RecordType,
        opts: client_mod.QueryOptions,
    ) client_mod.Error!protocol.Parsed([]protocol.Message) {
        var flags: protocol.Options = .{};
        if (opts.options) |extra| flags = flags.merge(extra);

        const q = [_]protocol.Question{.{ .name = host, .type = record_type }};
        const msg = protocol.Message{
            .header = .{ .id = 0, .options = flags },
            .questions = &q,
        };
        return self.inner.sendMulticast(msg, opts.timeout_ms orelse self.default_timeout_ms);
    }

    /// Sends a single-response query with `rd = false` and a non-zero transaction ID.
    pub fn query(
        self: *MulticastClient,
        host: protocol.Name,
        record_type: protocol.RecordType,
        opts: client_mod.QueryOptions,
    ) client_mod.Error!protocol.Parsed(protocol.Message) {
        return self.inner.query(host, record_type, opts);
    }

    pub fn ipv4MulticastIf(self: *const MulticastClient) ![4]u8 {
        return net.getIPMulticastIF(self.inner.socket.?);
    }

    pub fn ipv6MulticastIf(self: *const MulticastClient) !u32 {
        return net.getIPv6MulticastIF(self.inner.socket.?);
    }

    pub fn localPort(self: *const MulticastClient) !u16 {
        return net.localPort(self.inner.socket.?);
    }
};
