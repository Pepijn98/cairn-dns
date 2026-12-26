//! Native nonblocking sockets for transports that share one DNS deadline
//! across polling, writes, reads and TCP fallback.
const std = @import("std");
const builtin = @import("builtin");
const win = builtin.os.tag == .windows;
const linux = builtin.os.tag == .linux;
const ws = @import("winsock.zig");
const sys = std.posix.system;
const native = std.Io.Threaded;
const Address = std.Io.net.IpAddress;
const api = if (win) std.os.windows.ws2_32 else std.posix;
pub const socket_t = if (win) ws.SOCKET else std.posix.socket_t;
pub const AF = api.AF;
pub const IPPROTO = api.IPPROTO;
pub const SOL = api.SOL;
pub const SO = api.SO;
pub const MSG = api.MSG;
pub const POLL = if (win) ws.POLL else std.posix.POLL;
pub const pollfd = if (win) ws.pollfd else std.posix.pollfd;
pub const family = native.posixAddressFamily;
pub const SOCK = struct {
    pub const STREAM = api.SOCK.STREAM;
    pub const DGRAM = api.SOCK.DGRAM;
    pub const NONBLOCK = 1 << 28; // Internal flag, stripped before socket().
};

fn checked(rc: anytype) !usize {
    if (win) {
        if (rc == -1) return ws.lastError();
        return @intCast(rc);
    }
    return switch (std.posix.errno(rc)) {
        .SUCCESS => @intCast(rc),
        .ACCES, .PERM => error.AccessDenied,
        .ADDRINUSE => error.AddressInUse,
        .INTR => error.Interrupted,
        .INPROGRESS, .AGAIN => error.WouldBlock,
        .CONNRESET => error.ConnectionResetByPeer,
        .CONNREFUSED => error.ConnectionRefused,
        .PIPE => error.BrokenPipe,
        .MSGSIZE => error.MessageTooBig,
        .TIMEDOUT => error.ConnectionTimedOut,
        .NOBUFS, .NOMEM, .MFILE, .NFILE => error.SystemResources,
        else => error.NetworkError,
    };
}

fn configure(fd: socket_t, flags: u32) !socket_t {
    errdefer close(fd);
    if (win) {
        if (flags & SOCK.NONBLOCK != 0) {
            var enabled: u32 = 1;
            _ = try checked(ws.ioctlsocket(fd, 0x8004667e, &enabled)); // FIONBIO
        }
    } else if (!linux) {
        _ = try checked(sys.fcntl(fd, std.posix.F.SETFD, @as(c_int, std.posix.FD_CLOEXEC)));
        if (flags & SOCK.NONBLOCK != 0) {
            const nonblock: u32 = @bitCast(std.posix.O{ .NONBLOCK = true });
            _ = try checked(sys.fcntl(fd, std.posix.F.SETFL, nonblock));
        }
    }
    return fd;
}

fn linuxFlags(flags: u32) u32 {
    return api.SOCK.CLOEXEC | if (flags & SOCK.NONBLOCK != 0) @as(u32, api.SOCK.NONBLOCK) else 0;
}

fn winSocket(fd: ws.SOCKET) !socket_t {
    if (@intFromPtr(fd) == std.math.maxInt(usize)) return ws.lastError();
    return fd;
}

pub fn socket(domain: u32, kind: u32, protocol: u32) !socket_t {
    const mode = kind & ~@as(u32, SOCK.NONBLOCK);
    if (win) {
        try ws.ensureStarted();
        return configure(try winSocket(ws.socket(@intCast(domain), @intCast(mode), @intCast(protocol))), kind);
    }
    const flags = if (linux) linuxFlags(kind) else 0;
    return configure(@intCast(try checked(sys.socket(domain, mode | flags, protocol))), kind);
}

pub fn close(fd: socket_t) void {
    if (win) {
        _ = ws.closesocket(fd);
    } else {
        _ = sys.close(fd);
    }
}

pub fn bind(fd: socket_t, addr: Address) !void {
    var storage: native.PosixAddress = undefined;
    const len = native.addressToPosix(&addr, &storage);
    _ = try checked(if (win) ws.bind(fd, &storage.any, @intCast(len)) else sys.bind(fd, &storage.any, len));
}

pub fn connect(fd: socket_t, addr: Address) !void {
    var storage: native.PosixAddress = undefined;
    const len = native.addressToPosix(&addr, &storage);
    _ = try checked(if (win) ws.connect(fd, &storage.any, @intCast(len)) else sys.connect(fd, &storage.any, len));
}

pub fn listen(fd: socket_t, backlog: u31) !void {
    _ = try checked(if (win) ws.listen(fd, backlog) else sys.listen(fd, backlog));
}

pub fn accept(fd: socket_t, peer: *Address, flags: u32) !socket_t {
    var storage: native.PosixAddress = undefined;
    var len: std.posix.socklen_t = @sizeOf(native.PosixAddress);
    const client: socket_t = if (win)
        try winSocket(ws.accept(fd, &storage.any, @ptrCast(&len)))
    else if (linux)
        @intCast(try checked(sys.accept4(fd, &storage.any, &len, linuxFlags(flags))))
    else
        @intCast(try checked(sys.accept(fd, &storage.any, &len)));
    peer.* = native.addressFromPosix(&storage);
    return configure(client, flags);
}

pub fn localPort(fd: socket_t) !u16 {
    var storage: native.PosixAddress = undefined;
    var len: std.posix.socklen_t = @sizeOf(native.PosixAddress);
    _ = try checked(if (win) ws.getsockname(fd, &storage.any, @ptrCast(&len)) else sys.getsockname(fd, &storage.any, &len));
    return native.addressFromPosix(&storage).getPort();
}

pub fn setsockopt(fd: socket_t, level: i32, name: u32, data: []const u8) !void {
    if (!win) return std.posix.setsockopt(fd, level, name, data);
    _ = try checked(ws.setsockopt(fd, level, @intCast(name), data.ptr, @intCast(data.len)));
}

pub fn getsockopt(fd: socket_t, level: i32, name: u32, data: []u8) !void {
    var len: std.posix.socklen_t = @intCast(data.len);
    _ = try checked(if (win) ws.getsockopt(fd, level, @intCast(name), data.ptr, @ptrCast(&len)) else sys.getsockopt(fd, level, name, data.ptr, &len));
    if (len != data.len) return error.SocketError;
}

pub fn poll(fds: []pollfd, timeout: i32) !usize {
    if (!win) return std.posix.poll(fds, timeout);
    return checked(ws.WSAPoll(fds.ptr, @intCast(fds.len), timeout));
}

pub fn sendto(fd: socket_t, data: []const u8, flags: u32, address: ?Address) !usize {
    var storage: native.PosixAddress = undefined;
    const len = if (address) |*addr| native.addressToPosix(addr, &storage) else 0;
    const dest = if (address != null) &storage.any else null;
    while (true) {
        return checked(if (win) ws.sendto(fd, data.ptr, @intCast(data.len), @intCast(flags), dest, @intCast(len)) else sys.sendto(fd, data.ptr, data.len, flags, dest, len)) catch |err| switch (err) {
            error.Interrupted => continue,
            else => return err,
        };
    }
}

pub fn recvfrom(fd: socket_t, data: []u8, flags: u32, peer: ?*Address) !usize {
    var storage: native.PosixAddress = undefined;
    var len: std.posix.socklen_t = @sizeOf(native.PosixAddress);
    const src = if (peer != null) &storage.any else null;
    const size = if (peer != null) &len else null;
    while (true) {
        const n = checked(if (win) ws.recvfrom(fd, data.ptr, @intCast(data.len), @intCast(flags), src, @ptrCast(size)) else sys.recvfrom(fd, data.ptr, data.len, flags, src, size)) catch |err| switch (err) {
            error.Interrupted => continue,
            else => return err,
        };
        if (peer) |p| p.* = native.addressFromPosix(&storage);
        return n;
    }
}
