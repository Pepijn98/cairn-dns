//! Socket readers, response validation, dispatch and cancellation.
const std = @import("std");
const core = @import("core.zig");
const protocol = @import("../protocol.zig");
const net = @import("../net.zig");
const metrics = @import("../stats.zig");
const Client = core.Client;
const Error = core.Error;
const meter = core.meter;
const reader_poll_ms = core.reader_poll_ms;
const multicast = @import("multicast.zig");

pub fn udpReaderLoop(self: *Client) void {
    var buf: [65536]u8 = undefined;
    while (!self.closed.load(.acquire)) {
        const readable = net.waitReadable(self.socket.?, reader_poll_ms) catch {
            if (self.closed.load(.acquire)) break;
            continue;
        };
        if (!readable or self.closed.load(.acquire)) continue;

        const n = net.recvFrom(self.socket.?, &buf, 0, null, null) catch |err| switch (err) {
            error.WouldBlock, error.ConnectionResetByPeer => continue,
            else => {
                if (self.closed.load(.acquire)) break;
                continue;
            },
        };
        _ = dispatchResponse(self, buf[0..n]);
    }
}

pub fn disconnect(self: *Client, err: Error) void {
    self.disconnected.store(true, .release);
    failAllPending(self, err);
}

pub fn tcpReaderLoop(self: *Client, single_response: bool) void {
    var decoder = protocol.FrameDecoder.init(self.allocator);
    defer decoder.deinit();

    var buf: [8192]u8 = undefined;
    while (!self.closed.load(.acquire) and !self.disconnected.load(.acquire)) {
        const readable = net.waitReadable(self.socket.?, reader_poll_ms) catch {
            disconnect(self, error.NetworkError);
            break;
        };
        if (!readable or self.closed.load(.acquire)) continue;

        const n = net.recv(self.socket.?, &buf, 0) catch |err| switch (err) {
            error.WouldBlock => continue,
            else => {
                if (!self.closed.load(.acquire)) disconnect(self, error.ConnectionClosed);
                break;
            },
        };
        if (n == 0) {
            if (!self.closed.load(.acquire)) disconnect(self, error.ConnectionClosed);
            break;
        }

        decoder.push(buf[0..n]) catch {
            disconnect(self, error.OutOfMemory);
            break;
        };

        while (true) {
            const frame = (decoder.next(self.allocator) catch {
                disconnect(self, error.OutOfMemory);
                return;
            }) orelse break;
            defer self.allocator.free(frame);
            // A fallback has no further queries. Avoid another socket poll
            // while the caller joins this reader after the matching reply.
            const matched = dispatchResponse(self, frame);
            if (single_response and matched) return;
        }
    }
}

/// True when this packet was delivered to a pending query.
fn dispatchResponse(self: *Client, packet: []const u8) bool {
    const transport: metrics.Transport = if (self.is_multicast) .mdns else .tcp;
    if (packet.len < protocol.header_len or packet[2] & 0x80 == 0) {
        meter(self).received(transport, packet, false);
        return false;
    }
    const id = std.mem.readInt(u16, packet[0..2], .big);

    self.cache_mutex.lock();
    defer self.cache_mutex.unlock();

    // Record each incoming message once even when several collections match.
    var matched = false;
    defer meter(self).received(transport, packet, matched);

    if (self.is_multicast) matched = multicast.dispatch(self, id, packet) orelse return false;
    if (self.pending_unicast.get(id)) |q| {
        if (!self.is_multicast and !matches(q.request, packet)) return false;
        const copy = self.allocator.dupe(u8, packet) catch null;
        q.mutex.lock();
        if (!q.done) {
            matched = true;
            q.result = copy orelse error.OutOfMemory;
            q.done = true;
            q.cond.signal();
        } else if (copy) |bytes| {
            self.allocator.free(bytes);
        }
        q.mutex.unlock();
    }
    return matched;
}

pub fn failAllPending(self: *Client, err: Error) void {
    self.cache_mutex.lock();
    defer self.cache_mutex.unlock();

    // Change generations under the registration lock. New operations
    // cannot enter this cancellation pass after observing the new epoch.
    if (err == error.Cancelled) _ = self.cancel_epoch.fetchAdd(1, .acq_rel);
    var it = self.pending_unicast.valueIterator();
    while (it.next()) |q_ptr| {
        const q = q_ptr.*;
        q.mutex.lock();
        if (!q.done) {
            if (q.result) |res| {
                if (res) |bytes| self.allocator.free(bytes) else |_| {}
            }
            q.stop_write.store(true, .release);
            q.result = err;
            q.done = true;
            q.cond.signal();
        }
        q.mutex.unlock();
    }

    var mc_it = self.pending_multicast.keyIterator();
    while (mc_it.next()) |mq_ptr| {
        const mq = mq_ptr.*;
        mq.mutex.lock();
        mq.stop_write.store(true, .release);
        mq.cancelled = true;
        mq.cond.signal();
        mq.mutex.unlock();
    }
}

pub fn matches(request: protocol.Message, packet: []const u8) bool {
    var reader = protocol.Reader.init(packet);
    const h = reader.readHeader() catch return false;
    if (!h.options.qr or h.id != request.header.id or h.options.opcode != request.header.options.opcode or h.question_count != request.questions.len) return false;
    var storage: [512]u8 = undefined;
    for (request.questions) |q| {
        var fba = std.heap.FixedBufferAllocator.init(&storage);
        const echoed = reader.readQuestion(fba.allocator()) catch return false;
        if (echoed.type != q.type or echoed.class != q.class or !protocol.namesEqual(echoed.name, q.name)) return false;
    }
    return true;
}
