const std = @import("std");
const posix = std.posix;
const protocol = @import("protocol.zig");
const srv = @import("srv.zig");
const net = @import("net.zig");

pub const Allocator = std.mem.Allocator;

pub const Error = error{
    UnableToParseConfig,
    MissingNameservers,
    Cancelled,
    Timeout,
    InvalidIpAddress,
    ConnectionClosed,
    SocketError,
    NetworkError,
} || protocol.ProtocolError;

pub const Transport = enum {
    udp,
    tcp,
};

pub const Config = struct {
    server: std.net.Address,
    transport: Transport = .udp,
    default_timeout_ms: u64 = 30_000,
};

pub const QueryOptions = struct {
    /// Additional header flags merged onto the default query options.
    options: ?protocol.Options = null,
    /// Per-query timeout in milliseconds. Defaults to `Config.default_timeout_ms`.
    timeout_ms: ?u64 = null,
};

const reader_poll_ms: i32 = 25;

const PendingQuery = struct {
    mutex: std.Thread.Mutex = .{},
    cond: std.Thread.Condition = .{},
    done: bool = false,
    result: ?(Error![]u8) = null,
};

const PendingMulticast = struct {
    mutex: std.Thread.Mutex = .{},
    cond: std.Thread.Condition = .{},
    cancelled: bool = false,
    responses: std.ArrayList([]u8) = .empty,
};

/// Thread-safe UDP/TCP DNS client with background response demultiplexing by transaction ID.
/// Call `deinit()` when finished.
pub const Client = struct {
    allocator: Allocator,
    socket: posix.socket_t,
    server: std.net.Address,
    transport: Transport,
    default_timeout_ms: u64,
    is_multicast: bool,

    next_id: std.atomic.Value(u16) = .init(0),
    closed: std.atomic.Value(bool) = .init(false),
    socket_closed: bool = false,

    write_mutex: std.Thread.Mutex = .{},
    cache_mutex: std.Thread.Mutex = .{},
    pending_unicast: std.AutoHashMapUnmanaged(u16, *PendingQuery) = .empty,
    pending_multicast: std.AutoHashMapUnmanaged(u16, *PendingMulticast) = .empty,

    reader_thread: ?std.Thread = null,

    /// Connects using a `Config`.
    pub fn connect(allocator: Allocator, config: Config) Error!*Client {
        return switch (config.transport) {
            .udp => createUdp(allocator, config.server, config.default_timeout_ms, false),
            .tcp => blk: {
                const sock = posix.socket(config.server.any.family, posix.SOCK.STREAM, posix.IPPROTO.TCP) catch return error.SocketError;
                errdefer net.closeSocket(sock);
                net.setKeepAlive(sock);
                posix.connect(sock, &config.server.any, config.server.getOsSockLen()) catch return error.NetworkError;
                break :blk initWithSocket(allocator, sock, config.server, .tcp, config.default_timeout_ms, false);
            },
        };
    }

    /// Connects to an IP string and port (typically `53`).
    pub fn connectIp(
        allocator: Allocator,
        ip: []const u8,
        port: u16,
        transport: Transport,
    ) Error!*Client {
        const addr = std.net.Address.parseIp(ip, port) catch return error.InvalidIpAddress;
        return connect(allocator, .{ .server = addr, .transport = transport });
    }

    /// Connects to the preferred system nameserver from `/etc/resolv.conf` (POSIX).
    pub fn connectSystem(allocator: Allocator, transport: Transport) Error!*Client {
        var conf = net.ResolvConf.readSystem(allocator) catch return error.UnableToParseConfig;
        defer conf.deinit(allocator);
        const addr = net.preferredAddress(conf.nameservers) orelse return error.MissingNameservers;
        return connect(allocator, .{ .server = addr, .transport = transport });
    }

    /// Connects to the preferred address in `servers`.
    pub fn connectAny(
        allocator: Allocator,
        servers: []const std.net.Address,
        transport: Transport,
    ) Error!*Client {
        const addr = net.preferredAddress(servers) orelse return error.MissingNameservers;
        return connect(allocator, .{ .server = addr, .transport = transport });
    }

    pub fn createUdp(
        allocator: Allocator,
        server: std.net.Address,
        default_timeout_ms: u64,
        is_multicast: bool,
    ) Error!*Client {
        const family = server.any.family;
        const sock = posix.socket(family, posix.SOCK.DGRAM, posix.IPPROTO.UDP) catch return error.SocketError;
        errdefer net.closeSocket(sock);

        net.disableUdpConnReset(sock);
        net.setReuseAddr(sock) catch return error.SocketError;
        net.setReusePort(sock);

        const bind_addr = if (family == posix.AF.INET)
            std.net.Address.initIp4(.{ 0, 0, 0, 0 }, 0)
        else
            std.net.Address.initIp6(.{0} ** 16, 0, 0, 0);

        posix.bind(sock, &bind_addr.any, bind_addr.getOsSockLen()) catch return error.SocketError;
        return initWithSocket(allocator, sock, server, .udp, default_timeout_ms, is_multicast);
    }

    fn initWithSocket(
        allocator: Allocator,
        sock: posix.socket_t,
        server: std.net.Address,
        transport: Transport,
        default_timeout_ms: u64,
        is_multicast: bool,
    ) Error!*Client {
        const self = try allocator.create(Client);
        errdefer allocator.destroy(self);

        self.* = .{
            .allocator = allocator,
            .socket = sock,
            .server = server,
            .transport = transport,
            .default_timeout_ms = default_timeout_ms,
            .is_multicast = is_multicast,
        };

        self.reader_thread = std.Thread.spawn(.{}, readerLoop, .{self}) catch return error.NetworkError;
        return self;
    }

    /// Cancels pending queries, stops the reader thread, and closes the socket. Idempotent.
    pub fn close(self: *Client) void {
        self.closed.store(true, .release);
        self.cancelAll();

        if (self.reader_thread) |t| {
            t.join();
            self.reader_thread = null;
        }
        if (!self.socket_closed) {
            net.closeSocket(self.socket);
            self.socket_closed = true;
        }
    }

    /// Closes the client and frees its memory.
    pub fn deinit(self: *Client) void {
        self.close();
        self.pending_unicast.deinit(self.allocator);
        self.pending_multicast.deinit(self.allocator);
        const alloc = self.allocator;
        alloc.destroy(self);
    }

    /// Fails all in-flight queries with `error.Cancelled`.
    pub fn cancelAll(self: *Client) void {
        self.failAllPending(error.Cancelled);
    }

    /// Sends a query for `host` and `record_type`.
    pub fn query(
        self: *Client,
        host: protocol.Name,
        record_type: protocol.RecordType,
        opts: QueryOptions,
    ) Error!protocol.Parsed(protocol.Message) {
        const id = self.next_id.fetchAdd(1, .monotonic) +% 1;
        var flags: protocol.Options = if (self.is_multicast) .{} else .{ .rd = true };
        if (opts.options) |extra| flags = flags.merge(extra);

        const q = [_]protocol.Question{.{ .name = host, .type = record_type }};
        const msg = protocol.Message{
            .header = .{ .id = id, .options = flags },
            .questions = &q,
        };
        return self.send(msg, opts);
    }

    /// Sends a DNS `Message` and returns the parsed matching response.
    pub fn send(
        self: *Client,
        msg: protocol.Message,
        opts: QueryOptions,
    ) Error!protocol.Parsed(protocol.Message) {
        const raw = try self.sendRaw(msg, opts);
        defer self.allocator.free(raw);
        return protocol.Message.parse(self.allocator, raw);
    }

    /// Sends a DNS `Message` and returns the raw wire bytes of the matching response.
    pub fn sendRaw(
        self: *Client,
        msg: protocol.Message,
        opts: QueryOptions,
    ) Error![]u8 {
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

        var pending: PendingQuery = .{};
        const id = msg.header.id;

        {
            self.cache_mutex.lock();
            defer self.cache_mutex.unlock();
            if (self.closed.load(.acquire)) return error.Cancelled;
            try self.pending_unicast.put(self.allocator, id, &pending);
        }

        self.writeEncoded(encoded) catch |err| {
            self.cache_mutex.lock();
            const removed = self.pending_unicast.fetchRemove(id);
            pending.mutex.lock();
            if (removed == null and pending.done) {
                if (pending.result) |res| {
                    if (res) |bytes| self.allocator.free(bytes) else |_| {}
                }
            }
            pending.mutex.unlock();
            self.cache_mutex.unlock();
            return err;
        };

        const timeout_ms = opts.timeout_ms orelse self.default_timeout_ms;
        const deadline_ns = nowNs() +| (timeout_ms *| std.time.ns_per_ms);

        pending.mutex.lock();
        while (!pending.done) {
            const now = nowNs();
            if (now >= deadline_ns) break;
            pending.cond.timedWait(&pending.mutex, deadline_ns - now) catch |err| switch (err) {
                error.Timeout => break,
            };
        }
        pending.mutex.unlock();

        // Synchronize removal under `cache_mutex` before `pending` leaves stack scope.
        self.cache_mutex.lock();
        _ = self.pending_unicast.fetchRemove(id);
        pending.mutex.lock();
        const done = pending.done;
        const result = pending.result;
        pending.result = null;
        pending.mutex.unlock();
        self.cache_mutex.unlock();

        if (!done) return error.Timeout;
        return result orelse error.Cancelled;
    }

    /// Sends a multicast DNS message and collects all responses received within `timeout_ms`.
    pub fn sendMulticast(
        self: *Client,
        msg: protocol.Message,
        timeout_ms: u64,
    ) Error!protocol.Parsed([]protocol.Message) {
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

        var pending: PendingMulticast = .{};
        defer {
            for (pending.responses.items) |buf| self.allocator.free(buf);
            pending.responses.deinit(self.allocator);
        }

        const id = msg.header.id;
        {
            self.cache_mutex.lock();
            defer self.cache_mutex.unlock();
            if (self.closed.load(.acquire)) return error.Cancelled;
            try self.pending_multicast.put(self.allocator, id, &pending);
        }

        self.writeEncoded(encoded) catch |err| {
            self.cache_mutex.lock();
            _ = self.pending_multicast.fetchRemove(id);
            self.cache_mutex.unlock();
            return err;
        };

        const deadline_ns = nowNs() +| (timeout_ms *| std.time.ns_per_ms);

        pending.mutex.lock();
        while (!pending.cancelled) {
            const now = nowNs();
            if (now >= deadline_ns) break;
            pending.cond.timedWait(&pending.mutex, deadline_ns - now) catch |err| switch (err) {
                error.Timeout => break,
            };
        }
        pending.mutex.unlock();

        self.cache_mutex.lock();
        _ = self.pending_multicast.fetchRemove(id);
        pending.mutex.lock();
        const raw_count = pending.responses.items.len;
        pending.mutex.unlock();
        self.cache_mutex.unlock();

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        const aa = arena.allocator();

        var parsed_list: std.ArrayList(protocol.Message) = .empty;
        try parsed_list.ensureTotalCapacity(aa, raw_count);
        for (pending.responses.items) |raw| {
            const parsed = protocol.Message.parseArena(aa, raw) catch continue;
            try parsed_list.append(aa, parsed);
        }

        return .{ .arena = arena, .value = try parsed_list.toOwnedSlice(aa) };
    }

    fn writeEncoded(self: *Client, encoded: []const u8) Error!void {
        self.write_mutex.lock();
        defer self.write_mutex.unlock();

        if (self.closed.load(.acquire)) return error.Cancelled;

        switch (self.transport) {
            .udp => {
                const n = posix.sendto(
                    self.socket,
                    encoded,
                    0,
                    &self.server.any,
                    self.server.getOsSockLen(),
                ) catch return error.NetworkError;
                if (n != encoded.len) return error.NetworkError;
            },
            .tcp => {
                const framed = try protocol.encodeFrame(self.allocator, encoded);
                defer self.allocator.free(framed);
                net.sendAll(self.socket, framed) catch return error.NetworkError;
            },
        }
    }

    /// Resolves A records for `host` into socket addresses with `port`.
    /// Caller owns the returned slice and frees it with `allocator.free`.
    pub fn lookupA(self: *Client, host: protocol.Name, port: u16) Error![]std.net.Address {
        var resp = try self.query(host, .a, .{});
        defer resp.deinit();

        var out: std.ArrayList(std.net.Address) = .empty;
        errdefer out.deinit(self.allocator);
        for (resp.value.answers) |rec| {
            if (rec.data == .a) {
                try out.append(self.allocator, std.net.Address.initIp4(rec.data.a, port));
            }
        }
        return try out.toOwnedSlice(self.allocator);
    }

    /// Resolves AAAA records for `host` into socket addresses with `port`.
    /// Caller owns the returned slice and frees it with `allocator.free`.
    pub fn lookupAaaa(self: *Client, host: protocol.Name, port: u16) Error![]std.net.Address {
        var resp = try self.query(host, .aaaa, .{});
        defer resp.deinit();

        var out: std.ArrayList(std.net.Address) = .empty;
        errdefer out.deinit(self.allocator);
        for (resp.value.answers) |rec| {
            if (rec.data == .aaaa) {
                try out.append(self.allocator, std.net.Address.initIp6(rec.data.aaaa, port, 0, 0));
            }
        }
        return try out.toOwnedSlice(self.allocator);
    }

    /// Returns raw SRV records as received without RFC 2782 ordering or dot-target handling.
    pub fn lookupSrv(self: *Client, host: protocol.Name) Error!protocol.Parsed([]protocol.Srv) {
        var resp = try self.query(host, .srv, .{});
        errdefer resp.deinit();
        const aa = resp.arena.allocator();

        var out: std.ArrayList(protocol.Srv) = .empty;
        for (resp.value.answers) |rec| {
            if (rec.data == .srv) try out.append(aa, rec.data.srv);
        }
        return .{ .arena = resp.arena, .value = try out.toOwnedSlice(aa) };
    }

    /// Performs full RFC 2782 SRV resolution:
    /// dot-target semantics, priority+weighted ordering, Additional A/AAAA consumption,
    /// and fallback A/AAAA lookups for missing targets.
    pub fn resolveSrv(
        self: *Client,
        host: protocol.Name,
    ) (Error || error{ServiceUnavailable})!protocol.Parsed([]srv.Resolved) {
        var resp = try self.query(host, .srv, .{});
        defer resp.deinit();

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        const aa = arena.allocator();

        var srv_records: std.ArrayList(protocol.Record) = .empty;
        for (resp.value.answers) |rec| {
            if (rec.data == .srv) {
                try srv_records.append(aa, .{
                    .name = try aa.dupe(u8, rec.name),
                    .class = rec.class,
                    .ttl = rec.ttl,
                    .data = .{ .srv = .{
                        .priority = rec.data.srv.priority,
                        .weight = rec.data.srv.weight,
                        .port = rec.data.srv.port,
                        .target = try aa.dupe(u8, rec.data.srv.target),
                    } },
                });
            }
        }

        const filtered = try srv.applyDotTarget(aa, srv_records.items);
        const ordered = try srv.order(aa, filtered, null);
        var plan = try srv.AdditionalPlan.build(aa, ordered, resp.value.additionals);

        var from_additional: std.StringHashMapUnmanaged(void) = .empty;
        var key_it = plan.addresses_by_target.keyIterator();
        while (key_it.next()) |k| {
            try from_additional.put(aa, k.*, {});
        }

        for (plan.targets_needing_lookup) |target| {
            var a_resp = try self.query(target, .a, .{});
            defer a_resp.deinit();
            var aaaa_resp = try self.query(target, .aaaa, .{});
            defer aaaa_resp.deinit();

            const gop = try plan.addresses_by_target.getOrPut(aa, target);
            if (!gop.found_existing) gop.value_ptr.* = .empty;

            for (a_resp.value.answers) |rec| {
                if (rec.data == .a) try gop.value_ptr.append(aa, .{ .v4 = rec.data.a });
            }
            for (aaaa_resp.value.answers) |rec| {
                if (rec.data == .aaaa) try gop.value_ptr.append(aa, .{ .v6 = rec.data.aaaa });
            }
        }

        var resolved: std.ArrayList(srv.Resolved) = .empty;
        try resolved.ensureTotalCapacity(aa, ordered.len);
        for (ordered) |rec| {
            const target_key = try protocol.lowerName(aa, rec.data.srv.target);
            var addrs: std.ArrayList(std.net.Address) = .empty;
            if (plan.addresses_by_target.get(target_key)) |list| {
                for (list.items) |ip| {
                    try addrs.append(aa, ip.toAddress(rec.data.srv.port));
                }
            }
            try resolved.append(aa, .{
                .record = rec,
                .srv = rec.data.srv,
                .addresses = try addrs.toOwnedSlice(aa),
                .from_additional = from_additional.contains(target_key),
            });
        }

        return .{ .arena = arena, .value = try resolved.toOwnedSlice(aa) };
    }

    /// Resolves SRV records and tries connecting to each resolved address in RFC 2782 order.
    pub fn srvConnect(
        self: *Client,
        comptime Result: type,
        host: protocol.Name,
        ctx: anytype,
        comptime connector: fn (@TypeOf(ctx), std.net.Address) anyerror!Result,
        out_last_error: ?*?anyerror,
    ) srv.Error!Result {
        var resolved = self.resolveSrv(host) catch |err| switch (err) {
            error.ServiceUnavailable => return error.ServiceUnavailable,
            else => {
                if (out_last_error) |p| p.* = err;
                return error.ConnectFailed;
            },
        };
        defer resolved.deinit();

        var addrs: std.ArrayList(std.net.Address) = .empty;
        defer addrs.deinit(self.allocator);
        for (resolved.value) |item| {
            addrs.appendSlice(self.allocator, item.addresses) catch |err| {
                if (out_last_error) |p| p.* = err;
                return error.ConnectFailed;
            };
        }

        return connectInOrder(Result, addrs.items, ctx, connector, out_last_error);
    }

    /// Tries connecting to each address in order until one succeeds.
    pub fn connectInOrder(
        comptime Result: type,
        addresses: []const std.net.Address,
        ctx: anytype,
        comptime connector: fn (@TypeOf(ctx), std.net.Address) anyerror!Result,
        out_last_error: ?*?anyerror,
    ) srv.Error!Result {
        if (addresses.len == 0) return error.NoRecords;

        var last_err: ?anyerror = null;
        for (addresses) |addr| {
            if (connector(ctx, addr)) |val| {
                return val;
            } else |err| {
                last_err = err;
            }
        }
        if (out_last_error) |p| p.* = last_err;
        return error.ConnectFailed;
    }

    /// Requests NS records for `domain`.
    pub fn lookupNs(self: *Client, domain: protocol.Name) Error!protocol.Parsed([]protocol.Name) {
        var resp = try self.query(domain, .ns, .{});
        errdefer resp.deinit();
        const aa = resp.arena.allocator();

        var out: std.ArrayList(protocol.Name) = .empty;
        for (resp.value.answers) |rec| {
            if (rec.data == .ns) try out.append(aa, rec.data.ns);
        }
        return .{ .arena = resp.arena, .value = try out.toOwnedSlice(aa) };
    }

    /// Requests SOA records for `domain`.
    pub fn lookupSoa(self: *Client, domain: protocol.Name) Error!protocol.Parsed([]protocol.Soa) {
        var resp = try self.query(domain, .soa, .{});
        errdefer resp.deinit();
        const aa = resp.arena.allocator();

        var out: std.ArrayList(protocol.Soa) = .empty;
        for (resp.value.answers) |rec| {
            if (rec.data == .soa) try out.append(aa, rec.data.soa);
        }
        return .{ .arena = resp.arena, .value = try out.toOwnedSlice(aa) };
    }

    /// Requests PTR records for an IPv4 address string (e.g. `"8.8.4.4"`).
    pub fn reverseIpv4(self: *Client, ip: []const u8) Error!protocol.Parsed([]protocol.Name) {
        const addr = std.net.Ip4Address.parse(ip, 0) catch return error.InvalidIpAddress;
        var buf: [64]u8 = undefined;
        const domain = net.formatReverseIpv4(&buf, @bitCast(addr.sa.addr));
        return self.lookupPtr(domain);
    }

    /// Requests PTR records for an IPv6 address string (standard or compressed).
    pub fn reverseIpv6(self: *Client, ip: []const u8) Error!protocol.Parsed([]protocol.Name) {
        const addr = std.net.Ip6Address.parse(ip, 0) catch return error.InvalidIpAddress;
        var buf: [72]u8 = undefined;
        const domain = net.formatReverseIpv6(&buf, addr.sa.addr);
        return self.lookupPtr(domain);
    }

    fn lookupPtr(self: *Client, domain: protocol.Name) Error!protocol.Parsed([]protocol.Name) {
        var resp = try self.query(domain, .ptr, .{});
        errdefer resp.deinit();
        const aa = resp.arena.allocator();

        var out: std.ArrayList(protocol.Name) = .empty;
        for (resp.value.answers) |rec| {
            if (rec.data == .ptr) try out.append(aa, rec.data.ptr);
        }
        return .{ .arena = resp.arena, .value = try out.toOwnedSlice(aa) };
    }

    fn readerLoop(self: *Client) void {
        switch (self.transport) {
            .udp => self.udpReaderLoop(),
            .tcp => self.tcpReaderLoop(),
        }
    }

    fn udpReaderLoop(self: *Client) void {
        var buf: [65536]u8 = undefined;
        while (!self.closed.load(.acquire)) {
            const readable = net.waitReadable(self.socket, reader_poll_ms) catch {
                if (self.closed.load(.acquire)) break;
                continue;
            };
            if (!readable or self.closed.load(.acquire)) continue;

            const n = net.recvFrom(self.socket, &buf, 0, null, null) catch |err| switch (err) {
                error.WouldBlock, error.ConnectionResetByPeer => continue,
                else => {
                    if (self.closed.load(.acquire)) break;
                    continue;
                },
            };
            if (n < protocol.header_len) continue;
            self.dispatchResponse(buf[0..n]);
        }
    }

    fn tcpReaderLoop(self: *Client) void {
        var decoder = protocol.FrameDecoder.init(self.allocator);
        defer decoder.deinit();

        var buf: [8192]u8 = undefined;
        while (!self.closed.load(.acquire)) {
            const readable = net.waitReadable(self.socket, reader_poll_ms) catch {
                self.failAllPending(error.NetworkError);
                break;
            };
            if (!readable or self.closed.load(.acquire)) continue;

            const n = net.recv(self.socket, &buf, 0) catch |err| switch (err) {
                error.WouldBlock => continue,
                else => {
                    if (!self.closed.load(.acquire)) self.failAllPending(error.ConnectionClosed);
                    break;
                },
            };
            if (n == 0) {
                if (!self.closed.load(.acquire)) self.failAllPending(error.ConnectionClosed);
                break;
            }

            decoder.push(buf[0..n]) catch {
                self.failAllPending(error.OutOfMemory);
                break;
            };

            while (true) {
                const frame = (decoder.next(self.allocator) catch {
                    self.failAllPending(error.OutOfMemory);
                    return;
                }) orelse break;
                defer self.allocator.free(frame);
                if (frame.len >= protocol.header_len) self.dispatchResponse(frame);
            }
        }
    }

    fn dispatchResponse(self: *Client, packet: []const u8) void {
        const id = std.mem.readInt(u16, packet[0..2], .big);
        const options = protocol.Options.fromU16(std.mem.readInt(u16, packet[2..4], .big));
        if (!options.qr) return;

        self.cache_mutex.lock();
        defer self.cache_mutex.unlock();

        // RFC 6762 §18.1: mDNS responses have ID=0, so deliver them to all pending multicast queries.
        var handled_by_multicast = false;
        if (id == 0) {
            if (self.pending_multicast.count() > 0) {
                var it = self.pending_multicast.valueIterator();
                while (it.next()) |mq_ptr| {
                    const mq = mq_ptr.*;
                    const copy = self.allocator.dupe(u8, packet) catch continue;
                    mq.mutex.lock();
                    mq.responses.append(self.allocator, copy) catch self.allocator.free(copy);
                    mq.mutex.unlock();
                }
                handled_by_multicast = true;
            }
        } else if (self.pending_multicast.get(id)) |mq| {
            if (self.allocator.dupe(u8, packet)) |copy| {
                mq.mutex.lock();
                mq.responses.append(self.allocator, copy) catch self.allocator.free(copy);
                mq.mutex.unlock();
            } else |_| {}
            handled_by_multicast = true;
        }

        if (handled_by_multicast) return;

        if (self.pending_unicast.fetchRemove(id)) |kv| {
            const q = kv.value;
            const copy = self.allocator.dupe(u8, packet) catch null;
            q.mutex.lock();
            if (!q.done) {
                q.result = copy orelse error.OutOfMemory;
                q.done = true;
                q.cond.signal();
            } else if (copy) |bytes| {
                self.allocator.free(bytes);
            }
            q.mutex.unlock();
        }
    }

    fn failAllPending(self: *Client, err: Error) void {
        self.cache_mutex.lock();
        defer self.cache_mutex.unlock();

        var it = self.pending_unicast.valueIterator();
        while (it.next()) |q_ptr| {
            const q = q_ptr.*;
            q.mutex.lock();
            if (!q.done) {
                if (q.result) |res| {
                    if (res) |bytes| self.allocator.free(bytes) else |_| {}
                }
                q.result = err;
                q.done = true;
                q.cond.signal();
            }
            q.mutex.unlock();
        }
        self.pending_unicast.clearRetainingCapacity();

        var mc_it = self.pending_multicast.valueIterator();
        while (mc_it.next()) |mq_ptr| {
            const mq = mq_ptr.*;
            mq.mutex.lock();
            mq.cancelled = true;
            mq.cond.signal();
            mq.mutex.unlock();
        }
        self.pending_multicast.clearRetainingCapacity();
    }
};

fn nowNs() u64 {
    const ts = std.time.nanoTimestamp();
    return if (ts <= 0) 0 else @intCast(ts);
}
