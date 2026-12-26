//! Winsock calls needed for nonblocking DNS sockets. Zig 0.17 exposes
//! protocol constants and address layouts, but uses AFD for std.Io.
const std = @import("std");
const Addr = std.posix.sockaddr;
pub const SOCKET = *opaque {};
pub const SOCKET_ERROR = -1;
pub const timeval = std.os.windows.ws2_32.timeval;
pub const fd_set = extern struct { fd_count: u32, fd_array: [64]SOCKET };
pub const pollfd = extern struct { fd: SOCKET, events: i16, revents: i16 };
pub const POLL = struct {
    pub const IN = 0x300;
    pub const OUT = 0x10;
    pub const ERR = 1;
    pub const HUP = 2;
};
pub const WinsockError = enum(i32) {
    WSAEINTR = 10004,
    WSAEACCES = 10013,
    WSAEMFILE = 10024,
    WSAEWOULDBLOCK = 10035,
    WSAEINPROGRESS = 10036,
    WSAEMSGSIZE = 10040,
    WSAEADDRINUSE = 10048,
    WSAECONNRESET = 10054,
    WSAENOBUFS = 10055,
    WSAETIMEDOUT = 10060,
    WSAECONNREFUSED = 10061,
    _,
};

extern "ws2_32" fn WSAStartup(version: u16, data: *anyopaque) callconv(.winapi) i32;
pub extern "ws2_32" fn WSAGetLastError() callconv(.winapi) WinsockError;
pub extern "ws2_32" fn socket(af: i32, kind: i32, protocol: i32) callconv(.winapi) SOCKET;
pub extern "ws2_32" fn closesocket(s: SOCKET) callconv(.winapi) i32;
pub extern "ws2_32" fn ioctlsocket(s: SOCKET, cmd: u32, value: *u32) callconv(.winapi) i32;
pub extern "ws2_32" fn WSAIoctl(s: SOCKET, code: u32, input: ?*const anyopaque, inlen: u32, output: ?*anyopaque, outlen: u32, bytes: *u32, ov: ?*anyopaque, callback: ?*anyopaque) callconv(.winapi) i32;
pub extern "ws2_32" fn bind(s: SOCKET, addr: *const Addr, len: i32) callconv(.winapi) i32;
pub extern "ws2_32" fn connect(s: SOCKET, addr: *const Addr, len: i32) callconv(.winapi) i32;
pub extern "ws2_32" fn listen(s: SOCKET, backlog: i32) callconv(.winapi) i32;
pub extern "ws2_32" fn accept(s: SOCKET, addr: *Addr, len: *i32) callconv(.winapi) SOCKET;
pub extern "ws2_32" fn getsockname(s: SOCKET, addr: *Addr, len: *i32) callconv(.winapi) i32;
pub extern "ws2_32" fn getsockopt(s: SOCKET, level: i32, name: i32, data: [*]u8, len: *i32) callconv(.winapi) i32;
pub extern "ws2_32" fn setsockopt(s: SOCKET, level: i32, name: i32, data: [*]const u8, len: i32) callconv(.winapi) i32;
pub extern "ws2_32" fn select(n: i32, read: ?*fd_set, write: ?*fd_set, except: ?*fd_set, timeout: *const timeval) callconv(.winapi) i32;
pub extern "ws2_32" fn WSAPoll(fds: [*]pollfd, count: u32, timeout: i32) callconv(.winapi) i32;
pub extern "ws2_32" fn recvfrom(s: SOCKET, data: [*]u8, len: i32, flags: i32, addr: ?*Addr, addr_len: ?*i32) callconv(.winapi) i32;
pub extern "ws2_32" fn sendto(s: SOCKET, data: [*]const u8, len: i32, flags: i32, addr: ?*const Addr, addr_len: i32) callconv(.winapi) i32;

var ready = std.atomic.Value(bool).init(false);
var starting = std.atomic.Mutex.unlocked;

pub fn ensureStarted() !void {
    if (ready.load(.acquire)) return;
    while (!starting.tryLock()) std.atomic.spinLoopHint();
    defer starting.unlock();
    if (ready.load(.acquire)) return;
    // WSADATA is at most 408 bytes on Win32 and Win64.
    var data: [512]u8 align(8) = undefined;
    if (WSAStartup(0x0202, &data) != 0) return error.SocketError;
    ready.store(true, .release);
}

pub fn lastError() anyerror {
    return switch (WSAGetLastError()) {
        .WSAEACCES => error.AccessDenied,
        .WSAEADDRINUSE => error.AddressInUse,
        .WSAEWOULDBLOCK, .WSAEINPROGRESS => error.WouldBlock,
        .WSAECONNRESET => error.ConnectionResetByPeer,
        .WSAECONNREFUSED => error.ConnectionRefused,
        .WSAEMSGSIZE => error.MessageTooBig,
        .WSAETIMEDOUT => error.ConnectionTimedOut,
        .WSAENOBUFS, .WSAEMFILE => error.SystemResources,
        else => error.NetworkError,
    };
}
