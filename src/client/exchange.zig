//! Request registration, wire exchanges and serialized writes.
const std = @import("std");
const posix = std.posix;
const core = @import("core.zig");
const protocol = @import("../protocol.zig");
const net = @import("../net.zig");
const Client = core.Client;
const Error = core.Error;
const QueryOptions = core.QueryOptions;
const meter = core.meter;
const ioError = core.ioError;
const reader_poll_ms = core.reader_poll_ms;
const reader = @import("reader.zig");

pub const PendingQuery = struct {
    request: protocol.Message,
    stop_write: std.atomic.Value(bool) = .init(false),
    mutex: std.Thread.Mutex = .{},
    cond: std.Thread.Condition = .{},
    done: bool = false,
    result: ?(Error![]u8) = null,
};

/// Sends a query for `host` and `record_type`.
pub fn query(
    self: *Client,
    host: protocol.Name,
    record_type: protocol.RecordType,
    opts: QueryOptions,
) Error!protocol.Parsed(protocol.Message) {
    const request = meter(self).begin(record_type);
    errdefer |err| request.fail(err);
    const result = try queryMessage(self, host, record_type, opts);
    request.response(result.value.header.options);
    return result;
}

// Only the outermost DNS call owns the timer. ID retries and transport
// fallback use these internal paths without starting a second query.
pub fn queryMessage(self: *Client, host: protocol.Name, record_type: protocol.RecordType, opts: QueryOptions) Error!protocol.Parsed(protocol.Message) {
    var flags: protocol.Options = if (self.is_multicast) .{} else .{ .rd = true };
    if (opts.options) |extra| flags = flags.merge(extra);

    const q = [_]protocol.Question{.{ .name = host, .type = record_type }};
    var msg = protocol.Message{
        .header = .{ .options = flags },
        .questions = &q,
    };
    for (0..64) |_| {
        msg.header.id = std.crypto.random.int(u16);
        if (self.is_multicast and msg.header.id == 0) continue;
        return sendParsed(self, msg, opts) catch |err| switch (err) {
            error.TransactionInUse => continue,
            else => return err,
        };
    }
    return error.TransactionInUse;
}

/// Sends a DNS `Message` and returns the parsed matching response.
pub fn send(
    self: *Client,
    msg: protocol.Message,
    opts: QueryOptions,
) Error!protocol.Parsed(protocol.Message) {
    const request = meter(self).beginMessage(msg);
    errdefer |err| request.fail(err);
    const result = try sendParsed(self, msg, opts);
    request.response(result.value.header.options);
    return result;
}

fn sendParsed(self: *Client, msg: protocol.Message, opts: QueryOptions) Error!protocol.Parsed(protocol.Message) {
    const raw = try exchange(self, msg, opts);
    defer self.allocator.free(raw);
    return protocol.Message.parse(self.allocator, raw);
}

/// Sends a DNS `Message` and returns the raw wire bytes of the matching response.
pub fn sendRaw(
    self: *Client,
    msg: protocol.Message,
    opts: QueryOptions,
) Error![]u8 {
    const request = meter(self).beginMessage(msg);
    errdefer |err| request.fail(err);
    const result = try exchange(self, msg, opts);
    request.raw(result);
    return result;
}

fn exchange(self: *Client, msg: protocol.Message, opts: QueryOptions) Error![]u8 {
    const deadline = if (opts.operation) |op| op.deadline else net.Deadline.init(opts.timeout_ms orelse self.default_timeout_ms);
    var stack_buf: [512]u8 = undefined;
    var heap_buf: ?[]u8 = null;
    defer if (heap_buf) |b| self.allocator.free(b);

    const encoded = msg.encodeInto(&stack_buf) catch |err| switch (err) {
        error.MessageTooLarge => blk: {
            const allocated = try msg.encodeAlloc(self.allocator);
            heap_buf = allocated;
            break :blk allocated;
        },
        else => return err,
    };

    var pending: PendingQuery = .{ .request = msg };
    const id = msg.header.id;

    {
        self.cache_mutex.lock();
        defer self.cache_mutex.unlock();
        if (self.closed.load(.acquire)) return error.Cancelled;
        if (self.disconnected.load(.acquire)) return error.ConnectionClosed;
        if (opts.operation) |op| try op.check();
        const entry = try self.pending_unicast.getOrPut(self.allocator, id);
        if (entry.found_existing) return error.TransactionInUse;
        entry.value_ptr.* = &pending;
    }

    defer {
        self.cache_mutex.lock();
        _ = self.pending_unicast.remove(id);
        self.cache_mutex.unlock();
    }
    if (self.socket == null) return exchangeUdp(self, &pending, encoded, deadline);
    writeEncoded(self, encoded, deadline, &pending.stop_write) catch |err| {
        pending.mutex.lock();
        defer pending.mutex.unlock();
        pending.done = true;
        if (pending.result) |res| {
            if (res) |bytes| self.allocator.free(bytes) else |_| {}
        }
        return err;
    };

    pending.mutex.lock();
    defer pending.mutex.unlock();
    while (!pending.done) {
        const left = deadline.remaining();
        if (deadline.cancelled() or left == 0) {
            pending.done = true;
            return if (deadline.cancelled()) error.Cancelled else error.Timeout;
        }
        // A fallback has its own condition variable. Bound the wait
        // so cancellation on the parent reaches this child as well.
        const wait = if (deadline.generation != null and deadline.generation != &self.cancel_epoch)
            @min(left, reader_poll_ms * std.time.ns_per_ms)
        else
            left;
        pending.cond.timedWait(&pending.mutex, wait) catch |err| switch (err) {
            error.Timeout => continue,
        };
    }
    return pending.result orelse error.Cancelled;
}

fn exchangeUdp(self: *Client, pending: *PendingQuery, encoded: []const u8, deadline: net.Deadline) Error![]u8 {
    const sock = posix.socket(self.server.any.family, posix.SOCK.DGRAM | posix.SOCK.NONBLOCK, posix.IPPROTO.UDP) catch |err| return core.socketError(err);
    defer net.closeSocket(sock);
    net.disableUdpConnReset(sock);
    net.connectUntil(sock, self.server, deadline) catch |err| return ioError(err);
    net.writeUntil(sock, encoded, null, deadline, &pending.stop_write, false) catch |err| return ioError(err);
    meter(self).sent(.udp, encoded.len);
    var buf: [65535]u8 = undefined;
    while (true) {
        pending.mutex.lock();
        const cancelled = pending.done;
        pending.mutex.unlock();
        if (cancelled) return error.Cancelled;
        const ms = try deadline.pollMs();
        if (!(net.waitReadable(sock, ms) catch return error.NetworkError)) continue;
        const len = net.recv(sock, &buf, 0) catch |err| switch (err) {
            error.WouldBlock => continue,
            else => return error.NetworkError,
        };
        const matched = reader.matches(pending.request, buf[0..len]);
        meter(self).received(.udp, buf[0..len], matched);
        if (matched) return self.allocator.dupe(u8, buf[0..len]);
    }
}

pub fn writeEncoded(self: *Client, encoded: []const u8, deadline: net.Deadline, stop: *const std.atomic.Value(bool)) Error!void {
    while (!self.write_mutex.tryLock()) {
        if (deadline.cancelled()) return error.Cancelled;
        if (stop.load(.acquire)) return error.Cancelled;
        if (self.closed.load(.acquire)) return error.Cancelled;
        const left = deadline.remaining();
        if (left == 0) return error.Timeout;
        std.Thread.sleep(@min(left, std.time.ns_per_ms));
    }
    defer self.write_mutex.unlock();
    if (self.closed.load(.acquire)) return error.Cancelled;
    if (self.disconnected.load(.acquire)) return error.ConnectionClosed;
    if (stop.load(.acquire)) return error.Cancelled;
    if (deadline.remaining() == 0) return error.Timeout;
    if (self.transport == .udp) {
        net.writeUntil(self.socket.?, encoded, self.server, deadline, stop, false) catch |err| return ioError(err);
        meter(self).sent(.mdns, encoded.len);
        return;
    }
    const framed = try protocol.encodeFrame(self.allocator, encoded);
    defer self.allocator.free(framed);
    net.writeUntil(self.socket.?, framed, null, deadline, stop, false) catch |err| {
        reader.disconnect(self, ioError(err));
        return ioError(err);
    };
    meter(self).sent(.tcp, encoded.len);
}
