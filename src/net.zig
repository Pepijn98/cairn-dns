const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

pub const is_windows = builtin.os.tag == .windows;

/// Network interface used to pin outbound multicast DNS traffic.
pub const MulticastInterface = struct {
    name: []const u8,
    index: u32,
    address: std.net.Address,
};

pub const IpMreq = extern struct {
    imr_multiaddr: [4]u8,
    imr_interface: [4]u8,
};

pub const Ipv6Mreq = extern struct {
    ipv6mr_multiaddr: [16]u8,
    ipv6mr_interface: u32,
};

const ipproto_ip: i32 = posix.IPPROTO.IP;
const ipproto_ipv6: i32 = if (is_windows) 41 else posix.IPPROTO.IPV6;

const ip_multicast_if: u32 = switch (builtin.os.tag) {
    .linux => 32,
    else => 9,
};
const ip_add_membership: u32 = switch (builtin.os.tag) {
    .linux => 35,
    else => 12,
};
const ipv6_multicast_if: u32 = switch (builtin.os.tag) {
    .linux => 17,
    else => 9,
};
const ipv6_join_group: u32 = switch (builtin.os.tag) {
    .linux => 20,
    else => 12,
};

pub fn closeSocket(sock: posix.socket_t) void {
    if (is_windows) {
        std.os.windows.closesocket(sock) catch {};
    } else {
        posix.close(sock);
    }
}

pub fn setReuseAddr(sock: posix.socket_t) !void {
    const enable: c_int = 1;
    try posix.setsockopt(sock, posix.SOL.SOCKET, posix.SO.REUSEADDR, std.mem.asBytes(&enable));
}

pub fn setReusePort(sock: posix.socket_t) void {
    if (!is_windows and @hasDecl(posix.SO, "REUSEPORT")) {
        const enable: c_int = 1;
        posix.setsockopt(sock, posix.SOL.SOCKET, posix.SO.REUSEPORT, std.mem.asBytes(&enable)) catch {};
    }
}

pub fn setKeepAlive(sock: posix.socket_t) void {
    const enable: c_int = 1;
    posix.setsockopt(sock, posix.SOL.SOCKET, posix.SO.KEEPALIVE, std.mem.asBytes(&enable)) catch {};
}

/// On Windows, prevents ICMP Port Unreachable errors from terminating subsequent UDP reads.
pub fn disableUdpConnReset(sock: posix.socket_t) void {
    if (is_windows) {
        const sio_udp_connreset: u32 = 0x9800000C;
        var behavior: u32 = 0;
        var bytes_returned: u32 = 0;
        _ = std.os.windows.ws2_32.WSAIoctl(
            sock,
            sio_udp_connreset,
            @ptrCast(&behavior),
            @sizeOf(u32),
            null,
            0,
            &bytes_returned,
            null,
            null,
        );
    }
}

pub fn getSockOpt(sock: posix.socket_t, level: i32, optname: u32, opt: []u8) !void {
    if (is_windows) {
        var len: i32 = @intCast(opt.len);
        if (std.os.windows.ws2_32.getsockopt(sock, level, @intCast(optname), opt.ptr, &len) == std.os.windows.ws2_32.SOCKET_ERROR) {
            return error.SocketError;
        }
        return;
    }
    try posix.getsockopt(sock, level, optname, opt);
}

pub fn recvFrom(
    sock: posix.socket_t,
    buf: []u8,
    flags: u32,
    src_addr: ?*posix.sockaddr,
    addr_len: ?*posix.socklen_t,
) !usize {
    if (is_windows) {
        var from_len: i32 = if (addr_len) |l| @intCast(l.*) else 0;
        const from_len_ptr: ?*i32 = if (addr_len != null) &from_len else null;
        const rc = std.os.windows.ws2_32.recvfrom(
            sock,
            buf.ptr,
            @intCast(buf.len),
            @intCast(flags),
            @ptrCast(src_addr),
            from_len_ptr,
        );
        if (rc == std.os.windows.ws2_32.SOCKET_ERROR) {
            return switch (std.os.windows.ws2_32.WSAGetLastError()) {
                .WSAEWOULDBLOCK => error.WouldBlock,
                .WSAECONNRESET => error.ConnectionResetByPeer,
                .WSAETIMEDOUT => error.ConnectionTimedOut,
                .WSAEMSGSIZE => error.MessageTooBig,
                else => error.NetworkError,
            };
        }
        if (addr_len) |l| l.* = @intCast(from_len);
        return @intCast(rc);
    }
    return posix.recvfrom(sock, buf, flags, src_addr, addr_len);
}

pub fn recv(sock: posix.socket_t, buf: []u8, flags: u32) !usize {
    if (is_windows) {
        const rc = std.os.windows.ws2_32.recv(sock, buf.ptr, @intCast(buf.len), @intCast(flags));
        if (rc == std.os.windows.ws2_32.SOCKET_ERROR) {
            return switch (std.os.windows.ws2_32.WSAGetLastError()) {
                .WSAEWOULDBLOCK => error.WouldBlock,
                .WSAECONNRESET => error.ConnectionResetByPeer,
                .WSAETIMEDOUT => error.ConnectionTimedOut,
                else => error.NetworkError,
            };
        }
        return @intCast(rc);
    }
    return posix.recv(sock, buf, flags);
}

/// Monotonic time budget shared by the phases of an operation.
pub const Deadline = struct {
    start: std.time.Instant,
    ns: u64,
    /// Borrowed for the duration of a synchronous operation.
    generation: ?*const std.atomic.Value(u64) = null,
    expected_generation: u64 = 0,

    pub fn cancelled(self: Deadline) bool {
        const generation = self.generation orelse return false;
        return generation.load(.acquire) != self.expected_generation;
    }

    pub fn init(ms: u64) Deadline {
        return .{ .start = std.time.Instant.now() catch unreachable, .ns = ms *| std.time.ns_per_ms };
    }
    pub fn remaining(self: Deadline) u64 {
        const now = std.time.Instant.now() catch unreachable;
        if (now.order(self.start) == .lt) return 0;
        return self.ns -| now.since(self.start);
    }
    pub fn milliseconds(self: Deadline) u64 {
        const left = self.remaining();
        return if (left == 0) 0 else 1 + (left - 1) / std.time.ns_per_ms;
    }
    pub fn pollMs(self: Deadline) error{ Timeout, Cancelled }!i32 {
        if (self.cancelled()) return error.Cancelled;
        const ms = self.milliseconds();
        if (ms == 0) return error.Timeout;
        return @intCast(@min(ms, 25));
    }
};

pub fn waitWritable(sock: posix.socket_t, deadline: Deadline) !bool {
    var fds = [_]posix.pollfd{.{ .fd = sock, .events = posix.POLL.OUT, .revents = 0 }};
    return try posix.poll(&fds, try deadline.pollMs()) != 0;
}

pub fn connectUntil(sock: posix.socket_t, addr: std.net.Address, deadline: Deadline) !void {
    if (deadline.cancelled()) return error.Cancelled;
    if (deadline.remaining() == 0) return error.Timeout;
    posix.connect(sock, &addr.any, addr.getOsSockLen()) catch |err| switch (err) {
        error.WouldBlock => {
            while (!try waitWritable(sock, deadline)) {}
            if (deadline.cancelled()) return error.Cancelled;
            var status: c_int = 0;
            try getSockOpt(sock, posix.SOL.SOCKET, posix.SO.ERROR, std.mem.asBytes(&status));
            if (status != 0) return error.NetworkError;
        },
        else => return err,
    };
}

/// Requires a nonblocking socket. The caller must retire a stream on a
/// failed partial write so a later frame cannot be mistaken for its tail.
pub fn writeUntil(sock: posix.socket_t, data: []const u8, dest: ?std.net.Address, deadline: Deadline, active: *const std.atomic.Value(bool), expected: bool) !void {
    var sent: usize = 0;
    while (sent < data.len) {
        if (active.load(.acquire) != expected) return error.Cancelled;
        if (deadline.cancelled()) return error.Cancelled;
        if (deadline.remaining() == 0) return error.Timeout;
        // A peer can close an idle TCP connection just before the next write.
        const flags: u32 = if (!is_windows and @hasDecl(posix.MSG, "NOSIGNAL") and dest == null) posix.MSG.NOSIGNAL else 0;
        const n = posix.sendto(sock, data[sent..], flags, if (dest) |*addr| &addr.any else null, if (dest) |addr| addr.getOsSockLen() else 0) catch |err| switch (err) {
            error.WouldBlock => {
                _ = try waitWritable(sock, deadline);
                continue;
            },
            else => return err,
        };
        if (n == 0 or (dest != null and n != data.len)) return error.ConnectionClosed;
        sent += n;
    }
}

pub fn sendAll(sock: posix.socket_t, data: []const u8) !void {
    var sent: usize = 0;
    while (sent < data.len) {
        const n = try posix.send(sock, data[sent..], 0);
        if (n == 0) return error.ConnectionClosed;
        sent += n;
    }
}

pub fn waitReadable(sock: posix.socket_t, timeout_ms: i32) !bool {
    var fds = [_]posix.pollfd{.{ .fd = sock, .events = posix.POLL.IN, .revents = 0 }};
    const count = try posix.poll(&fds, timeout_ms);
    if (count == 0) return false;
    return (fds[0].revents & (posix.POLL.IN | posix.POLL.ERR | posix.POLL.HUP)) != 0;
}

pub fn localPort(sock: posix.socket_t) !u16 {
    var addr: std.net.Address = undefined;
    var addr_len: posix.socklen_t = @sizeOf(std.net.Address);
    try posix.getsockname(sock, &addr.any, &addr_len);
    return addr.getPort();
}

pub fn joinMulticastGroupV4(sock: posix.socket_t, group_addr: [4]u8, iface_addr: [4]u8) !void {
    const mreq = IpMreq{ .imr_multiaddr = group_addr, .imr_interface = iface_addr };
    try posix.setsockopt(sock, ipproto_ip, ip_add_membership, std.mem.asBytes(&mreq));
}

pub fn joinMulticastGroupV6(sock: posix.socket_t, group_addr: [16]u8, iface_index: u32) !void {
    const mreq = Ipv6Mreq{ .ipv6mr_multiaddr = group_addr, .ipv6mr_interface = iface_index };
    try posix.setsockopt(sock, ipproto_ipv6, ipv6_join_group, std.mem.asBytes(&mreq));
}

pub fn setIPMulticastIF(sock: posix.socket_t, iface_addr: [4]u8) !void {
    try posix.setsockopt(sock, ipproto_ip, ip_multicast_if, &iface_addr);
}

pub fn getIPMulticastIF(sock: posix.socket_t) ![4]u8 {
    var out: [4]u8 = .{ 0, 0, 0, 0 };
    try getSockOpt(sock, ipproto_ip, ip_multicast_if, &out);
    return out;
}

pub fn setIPv6MulticastIF(sock: posix.socket_t, iface_index: u32) !void {
    try posix.setsockopt(sock, ipproto_ipv6, ipv6_multicast_if, std.mem.asBytes(&iface_index));
}

pub fn getIPv6MulticastIF(sock: posix.socket_t) !u32 {
    var out: u32 = 0;
    try getSockOpt(sock, ipproto_ipv6, ipv6_multicast_if, std.mem.asBytes(&out));
    return out;
}

pub fn ipv4Octets(addr: std.net.Address) [4]u8 {
    return @bitCast(addr.in.sa.addr);
}

/// Prefers the first IPv4 address, falling back to the first entry.
pub fn preferredAddress(addresses: []const std.net.Address) ?std.net.Address {
    for (addresses) |addr| {
        if (addr.any.family == posix.AF.INET) return addr;
    }
    return if (addresses.len > 0) addresses[0] else null;
}

/// Formats `A.B.C.D` into `D.C.B.A.in-addr.arpa` without heap allocation.
pub fn formatReverseIpv4(buf: *[64]u8, octets: [4]u8) []const u8 {
    return std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}.in-addr.arpa", .{
        octets[3], octets[2], octets[1], octets[0],
    }) catch unreachable;
}

/// Formats a 16-byte IPv6 address into the 72-byte reversed-nibble `.ip6.arpa` domain.
pub fn formatReverseIpv6(buf: *[72]u8, addr: [16]u8) []const u8 {
    const hex = "0123456789abcdef";
    var pos: usize = 0;
    var i: usize = 16;
    while (i > 0) {
        i -= 1;
        const b = addr[i];
        if (pos > 0) {
            buf[pos] = '.';
            pos += 1;
        }
        buf[pos] = hex[b & 0x0f];
        buf[pos + 1] = '.';
        buf[pos + 2] = hex[b >> 4];
        pos += 3;
    }
    @memcpy(buf[pos .. pos + 9], ".ip6.arpa");
    return buf[0 .. pos + 9];
}

/// Parsed nameservers from a POSIX `resolv.conf` file.
pub const ResolvConf = struct {
    nameservers: []std.net.Address,

    pub fn parse(allocator: std.mem.Allocator, content: []const u8) !ResolvConf {
        var list: std.ArrayList(std.net.Address) = .empty;
        errdefer list.deinit(allocator);

        const prefix = "nameserver";
        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trimRight(u8, raw_line, "\r");
            if (!std.mem.startsWith(u8, line, prefix)) continue;

            const after = line[prefix.len..];
            const trimmed = std.mem.trimLeft(u8, after, " \t");
            // Require at least one separator character after "nameserver".
            if (trimmed.len == after.len or trimmed.len == 0) continue;

            const ip_str = std.mem.trimRight(u8, trimmed, " \t");
            const addr = std.net.Address.parseIp(ip_str, 53) catch return error.UnableToParseConfig;
            try list.append(allocator, addr);
        }

        return .{ .nameservers = try list.toOwnedSlice(allocator) };
    }

    pub fn readSystem(allocator: std.mem.Allocator) !ResolvConf {
        const file = std.fs.openFileAbsolute("/etc/resolv.conf", .{}) catch return error.UnableToParseConfig;
        defer file.close();
        const content = file.readToEndAlloc(allocator, 1024 * 1024) catch return error.UnableToParseConfig;
        defer allocator.free(content);
        return parse(allocator, content);
    }

    pub fn deinit(self: *ResolvConf, allocator: std.mem.Allocator) void {
        if (self.nameservers.len > 0) allocator.free(self.nameservers);
    }
};
