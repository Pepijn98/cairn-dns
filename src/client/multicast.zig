//! Multicast collection, response matching and memory accounting.
const rt = @import("../runtime.zig");
const std = @import("std");
const exchange = @import("exchange.zig");
const core = @import("core.zig");
const protocol = @import("../protocol.zig");
const net = @import("../net.zig");
const Client = core.Client;
const Error = core.Error;
const meter = core.meter;

pub const PendingMulticast = struct {
    failure: ?Error = null,
    charged: usize = 0,
    request: protocol.Message,
    stop_write: std.atomic.Value(bool) = .init(false),
    mutex: rt.Mutex = .{},
    cond: rt.Condition = .{},
    cancelled: bool = false,
    responses: std.ArrayList([]u8) = .empty,
};

/// Sends a multicast DNS message and collects all responses received within `timeout_ms`.
pub fn sendMulticast(
    self: *Client,
    msg: protocol.Message,
    timeout_ms: u64,
) Error!protocol.Parsed([]protocol.Message) {
    const request = meter(self).beginMessage(msg);
    const result = collectMessages(self, msg, timeout_ms) catch |err| {
        request.fail(err);
        return err;
    };
    request.finish(if (result.value.len == 0) .empty_collection else .ok);
    return result;
}

fn collectMessages(self: *Client, msg: protocol.Message, timeout_ms: u64) Error!protocol.Parsed([]protocol.Message) {
    const deadline = net.Deadline.init(timeout_ms);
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

    if (!self.is_multicast) return error.InvalidMessage;
    var pending: PendingMulticast = .{ .request = msg };
    defer {
        for (pending.responses.items) |buf| self.allocator.free(buf);
        pending.responses.deinit(self.allocator);
        self.cache_mutex.lock();
        self.multicast_bytes -= pending.charged;
        self.cache_mutex.unlock();
    }

    {
        self.cache_mutex.lock();
        defer self.cache_mutex.unlock();
        if (self.closed.load(.acquire)) return error.Cancelled;
        if (self.pending_multicast.count() >= self.multicast_limits.max_pending) return error.CollectionLimit;
        try self.pending_multicast.put(self.allocator, &pending, {});
    }

    exchange.writeEncoded(self, encoded, deadline, &pending.stop_write) catch |err| {
        self.cache_mutex.lock();
        _ = self.pending_multicast.remove(&pending);
        self.cache_mutex.unlock();
        return err;
    };

    pending.mutex.lock();
    while (!pending.cancelled and pending.failure == null) {
        const left = deadline.remaining();
        if (left == 0) break;
        pending.cond.timedWait(&pending.mutex, left) catch |err| switch (err) {
            error.Timeout => break,
        };
    }
    pending.mutex.unlock();

    self.cache_mutex.lock();
    _ = self.pending_multicast.remove(&pending);
    pending.mutex.lock();
    const raw_count = pending.responses.items.len;
    const cancelled = pending.cancelled;
    pending.mutex.unlock();
    self.cache_mutex.unlock();

    if (cancelled) return error.Cancelled;
    if (pending.failure) |failure| return failure;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    errdefer arena.deinit();
    const aa = arena.allocator();

    const results = try aa.alloc(protocol.Message, raw_count);
    for (pending.responses.items, results) |raw, *result| result.* = try protocol.Message.parseArena(aa, raw);
    return .{ .arena = arena, .value = results };
}

// Caller holds cache_mutex and the collection mutex. Account for both
// retained wire bytes and the decoded representation before accepting.
fn collect(self: *Client, mq: *PendingMulticast, packet: []const u8, decoded: usize) Error!void {
    for (mq.responses.items) |prior| {
        if (std.mem.eql(u8, prior, packet)) {
            meter(self).duplicate();
            return;
        }
    }
    const charge = packet.len + decoded + @sizeOf(protocol.Message) + @sizeOf([]u8);
    const limits = self.multicast_limits;
    if (mq.responses.items.len >= limits.max_responses or charge > limits.max_bytes -| mq.charged or charge > limits.max_total_bytes -| self.multicast_bytes) return error.CollectionLimit;
    const copy = try self.allocator.dupe(u8, packet);
    errdefer self.allocator.free(copy);
    try mq.responses.append(self.allocator, copy);
    mq.charged += charge;
    self.multicast_bytes += charge;
}

fn relevant(msg: protocol.Message, resp: protocol.Message) bool {
    for (msg.questions) |q| {
        for (resp.answers) |rec| {
            if (protocol.namesEqual(q.name, rec.name) and (q.type == .any or rec.data.recordType() == q.type or rec.data == .cname)) return true;
        }
    }
    return msg.questions.len == 0;
}

/// Caller holds cache_mutex. A malformed packet must also skip unicast delivery.
pub fn dispatch(self: *Client, id: u16, packet: []const u8) ?bool {
    var matched = false;
    // RFC 6762 §18.1: mDNS responses have ID=0, so deliver them to all pending multicast queries.
    var response = protocol.Message.parse(self.allocator, packet) catch |err| {
        if (err == error.OutOfMemory) {
            var waiting = self.pending_multicast.keyIterator();
            while (waiting.next()) |ptr| {
                const mq = ptr.*;
                mq.mutex.lock();
                mq.failure = error.OutOfMemory;
                mq.cond.signal();
                mq.mutex.unlock();
            }
        }
        return null;
    };
    defer response.deinit();
    var it = self.pending_multicast.keyIterator();
    while (it.next()) |ptr| {
        const mq = ptr.*;
        if (id != 0 and mq.request.header.id != id) continue;
        if (!relevant(mq.request, response.value)) continue;
        mq.mutex.lock();
        if (!mq.cancelled and mq.failure == null) {
            matched = true;
            collect(self, mq, packet, response.arena.queryCapacity()) catch |err| {
                mq.failure = err;
                mq.cond.signal();
            };
        }
        mq.mutex.unlock();
    }
    return matched;
}
