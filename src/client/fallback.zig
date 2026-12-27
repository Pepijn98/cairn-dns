//! TCP retries share the UDP lookup deadline and cancellation generation.
const rt = @import("../runtime.zig");
const std = @import("std");
const posix = @import("../socket.zig");
const reader = @import("reader.zig");
const core = @import("core.zig");
const protocol = @import("../protocol.zig");
const net = @import("../net.zig");
const pool_mod = @import("tcp_pool.zig");
const Client = core.Client;
const Error = core.Error;
const Operation = core.Operation;
const meter = core.meter;
const ioError = core.ioError;

pub fn retry(self: *Client, host: protocol.Name, kind: protocol.RecordType, op: Operation) Error!protocol.Parsed(protocol.Message) {
    if (self.pool) |pool| return pooledFallback(self, pool, host, kind, op);
    // This caller exclusively owns the fresh stream, including on partial I/O.
    const sock = try core.openFallbackTcp(self, op.deadline);
    defer net.closeSocket(sock);
    return exchangeOne(self, sock, host, kind, op);
}

fn pooledFallback(self: *Client, pool: *pool_mod.Pool, host: protocol.Name, kind: protocol.RecordType, op: Operation) Error!protocol.Parsed(protocol.Message) {
    var retries: u8 = 0;
    while (true) {
        const lease = try pool.acquire(op, retries != 0);
        var healthy = false;
        defer pool.release(lease, healthy);
        const response = exchangeOne(self, lease.sock, host, kind, op) catch |err| {
            try op.check();
            if (lease.reused and retries < pool.config.stale_retries and
                (err == error.ConnectionClosed or err == error.NetworkError))
            {
                retries += 1;
                continue;
            }
            return err;
        };
        healthy = true;
        return response;
    }
}

// Read exactly one frame at a time until the matching reply. Never retain
// buffered data across leases or let a partial frame outlive this operation.
fn exchangeOne(self: *Client, sock: posix.socket_t, host: protocol.Name, kind: protocol.RecordType, op: Operation) Error!protocol.Parsed(protocol.Message) {
    try op.check();
    const msg = protocol.Message{
        .header = .{ .id = rt.random.int(u16), .options = .{ .rd = true } },
        .questions = &.{.{ .name = host, .type = kind }},
    };
    var buf: [65535]u8 = undefined;
    const encoded = try msg.encodeInto(buf[2..]);
    std.mem.writeInt(u16, buf[0..2], @intCast(encoded.len), .big);
    net.writeUntil(sock, buf[0 .. encoded.len + 2], null, op.deadline, &self.closed, false) catch |err| return ioError(err);
    meter(self).sent(.tcp, encoded.len);
    while (true) {
        try readExact(sock, buf[0..2], op);
        const len = std.mem.readInt(u16, buf[0..2], .big);
        const packet = buf[0..len];
        try readExact(sock, packet, op);
        const matched = reader.matches(msg, packet);
        meter(self).received(.tcp, packet, matched);
        if (matched) return protocol.Message.parse(self.allocator, packet);
    }
}

fn readExact(sock: posix.socket_t, dest: []u8, op: Operation) Error!void {
    var offset: usize = 0;
    while (offset < dest.len) {
        try op.check();
        const n = net.recv(sock, dest[offset..], 0) catch |err| switch (err) {
            error.WouldBlock => {
                _ = net.waitReadable(sock, try op.deadline.pollMs()) catch return error.NetworkError;
                continue;
            },
            // The unpooled TCP reader reports terminal receive failures as
            // ConnectionClosed. Pooled leases retain their retry classification.
            else => return if (op.client.pool == null) error.ConnectionClosed else ioError(err),
        };
        if (n == 0) return error.ConnectionClosed;
        offset += n;
    }
}
