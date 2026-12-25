//! Client state, construction, shutdown and the public method set.
const typed = @import("lookup.zig");
const discovery = @import("discovery.zig");
const std = @import("std");
const posix = std.posix;
const protocol = @import("../protocol.zig");
const srv = @import("../srv.zig");
const net = @import("../net.zig");
const metrics = @import("../stats.zig");
const pool_mod = @import("../tcp_pool.zig");
pub const TcpPoolConfig = pool_mod.Config;
const connectTcpUntil = if (net.is_windows) @import("../windows_connect.zig").connectUntil else net.connectUntil;

pub const Allocator = std.mem.Allocator;

pub const Error = error{
    UnableToParseConfig,
    MissingNameservers,
    Cancelled,
    Timeout,
    InvalidIpAddress,
    InvalidPoolConfig,
    SystemResources,
    ConnectionClosed,
    SocketError,
    NetworkError,
    TransactionInUse,
    CollectionLimit,
    ServiceLimit,
    DestinationDenied,
    NameError,
    ServerFailure,
    Refused,
    FormatError,
    NotImplemented,
    ResponseError,
    TruncatedResponse,
} || protocol.ProtocolError;

pub const Transport = enum {
    udp,
    tcp,
};

pub const Config = struct {
    server: std.net.Address,
    transport: Transport = .udp,
    default_timeout_ms: u64 = 30_000,
    srv_policy: srv.Policy = .{},
    /// Shared totals for direct TCP attempts, including failed connects.
    /// Borrowed for the duration of connect() only.
    tcp_connect_monitor: ?*metrics.TcpConnectMonitor = null,
    /// Optional per-client TCP connections for typed unicast UDP retries.
    tcp_pool: TcpPoolConfig = .{},
};

/// Shared across each lookup, follow-up query and cooperative connector.
pub const Operation = struct {
    client: *Client,
    deadline: net.Deadline,

    pub fn check(self: Operation) error{ Timeout, Cancelled }!void {
        if (self.client.closed.load(.acquire) or self.deadline.cancelled()) return error.Cancelled;
        if (self.deadline.remaining() == 0) return error.Timeout;
    }
};

pub const QueryOptions = struct {
    /// Additional header flags merged onto the default query options.
    options: ?protocol.Options = null,
    /// Per-query timeout in milliseconds. Defaults to `Config.default_timeout_ms`.
    timeout_ms: ?u64 = null,
    /// A shared operation takes precedence over a new per-query timer.
    operation: ?Operation = null,
};

const reader_poll_ms: i32 = 25;

const PendingQuery = struct {
    request: protocol.Message,
    stop_write: std.atomic.Value(bool) = .init(false),
    mutex: std.Thread.Mutex = .{},
    cond: std.Thread.Condition = .{},
    done: bool = false,
    result: ?(Error![]u8) = null,
};

pub const MulticastLimits = struct {
    max_pending: usize = 16,
    max_responses: usize = 128,
    max_bytes: usize = 2 * 1024 * 1024,
    max_total_bytes: usize = 8 * 1024 * 1024,
};

const PendingMulticast = struct {
    failure: ?Error = null,
    charged: usize = 0,
    request: protocol.Message,
    stop_write: std.atomic.Value(bool) = .init(false),
    mutex: std.Thread.Mutex = .{},
    cond: std.Thread.Condition = .{},
    cancelled: bool = false,
    responses: std.ArrayList([]u8) = .empty,
};

/// Per-query UDP sockets and a shared reader for TCP or multicast.
/// Call `deinit()` when finished.
pub const Client = struct {
    allocator: Allocator,
    socket: ?posix.socket_t,
    server: std.net.Address,
    transport: Transport,
    default_timeout_ms: u64,
    is_multicast: bool,
    srv_policy: srv.Policy = .{},
    cancel_epoch: std.atomic.Value(u64) = .init(0),

    closed: std.atomic.Value(bool) = .init(false),
    disconnected: std.atomic.Value(bool) = .init(false),
    close_mutex: std.Thread.Mutex = .{},
    socket_closed: bool = false,

    write_mutex: std.Thread.Mutex = .{},
    cache_mutex: std.Thread.Mutex = .{},
    pending_unicast: std.AutoHashMapUnmanaged(u16, *PendingQuery) = .empty,
    multicast_limits: MulticastLimits = .{},
    multicast_bytes: usize = 0,
    pending_multicast: std.AutoHashMapUnmanaged(*PendingMulticast, void) = .empty,

    reader_thread: ?std.Thread = null,

    pool: ?*pool_mod.Pool = null,
    stats_store: metrics.Store,
    // A temporary TCP fallback borrows its parent's counters until it is joined.
    parent_store: ?*metrics.Store = null,

    /// Safe to poll during queries. The returned copy survives client teardown.
    pub fn stats(self: *Client) metrics.Snapshot {
        var snapshot = meter(self).snapshot();
        if (self.pool) |pool| snapshot.pool = pool.snapshot();
        return snapshot;
    }

    /// Connects using a `Config`.
    pub fn connect(allocator: Allocator, config: Config) Error!*Client {
        if (config.tcp_pool.enabled and config.transport != .udp) return error.InvalidPoolConfig;
        const deadline = net.Deadline.init(config.default_timeout_ms);
        const client = try Client.connectWithDeadline(allocator, config, deadline, null);
        errdefer client.deinit();
        if (config.tcp_pool.enabled)
            client.pool = try pool_mod.Pool.create(client, config.tcp_pool, deadline, openPooledTcp);
        return client;
    }

    fn openTcp(server: std.net.Address, deadline: net.Deadline) Error!posix.socket_t {
        const sock = posix.socket(server.any.family, posix.SOCK.STREAM | posix.SOCK.NONBLOCK, posix.IPPROTO.TCP) catch return error.SocketError;
        errdefer net.closeSocket(sock);
        net.setKeepAlive(sock);
        connectTcpUntil(sock, server, deadline) catch |err| return ioError(err);
        return sock;
    }

    fn openPooledTcp(self: *Client, deadline: net.Deadline) Error!posix.socket_t {
        const start = std.time.Instant.now() catch unreachable;
        const result = openTcp(self.server, deadline);
        meter(self).recordConnect(metrics.TcpSample.connection(start, if (result) |_| null else |err| err));
        return result;
    }

    fn connectWithDeadline(allocator: Allocator, config: Config, deadline: net.Deadline, fallback_parent: ?*Client) Error!*Client {
        const client = try switch (config.transport) {
            .udp => createUdp(allocator, config.server, config.default_timeout_ms, false),
            .tcp => blk: {
                const start = std.time.Instant.now() catch unreachable;
                const result = openTcp(config.server, deadline);
                const sample = metrics.TcpSample.connection(start, if (result) |_| null else |err| err);
                if (config.tcp_connect_monitor) |monitor| monitor.record(sample);
                if (fallback_parent) |parent| meter(parent).recordConnect(sample);

                const sock = try result;
                errdefer net.closeSocket(sock);
                const tcp = try initWithSocket(allocator, sock, config.server, .tcp, config.default_timeout_ms, false, fallback_parent);
                if (fallback_parent == null) meter(tcp).recordConnect(sample);
                break :blk tcp;
            },
        };
        client.srv_policy = config.srv_policy;
        return client;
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
        // Unicast requests use independent connected UDP sockets (peer filtering
        // and a fresh OS-selected source port for every concurrent request).
        if (!is_multicast) return initWithSocket(allocator, null, server, .udp, default_timeout_ms, false, null);
        const family = server.any.family;
        const sock = posix.socket(family, posix.SOCK.DGRAM | posix.SOCK.NONBLOCK, posix.IPPROTO.UDP) catch return error.SocketError;
        errdefer net.closeSocket(sock);

        net.disableUdpConnReset(sock);
        net.setReuseAddr(sock) catch return error.SocketError;
        net.setReusePort(sock);

        const bind_addr = if (family == posix.AF.INET)
            std.net.Address.initIp4(.{ 0, 0, 0, 0 }, 0)
        else
            std.net.Address.initIp6(.{0} ** 16, 0, 0, 0);

        posix.bind(sock, &bind_addr.any, bind_addr.getOsSockLen()) catch return error.SocketError;
        return initWithSocket(allocator, sock, server, .udp, default_timeout_ms, is_multicast, null);
    }

    fn initWithSocket(
        allocator: Allocator,
        sock: ?posix.socket_t,
        server: std.net.Address,
        transport: Transport,
        default_timeout_ms: u64,
        is_multicast: bool,
        fallback_parent: ?*Client,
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
            .stats_store = metrics.Store.init(),
            .parent_store = if (fallback_parent) |parent| meter(parent) else null,
        };

        if (sock != null) {
            self.reader_thread = switch (transport) {
                .udp => std.Thread.spawn(.{}, udpReaderLoop, .{self}),
                .tcp => std.Thread.spawn(.{}, tcpReaderLoop, .{ self, fallback_parent != null }),
            } catch return error.NetworkError;
        }
        return self;
    }

    /// Cancels pending queries, stops the reader thread, and closes the socket. Idempotent.
    pub fn close(self: *Client) void {
        self.close_mutex.lock();
        defer self.close_mutex.unlock();
        self.closed.store(true, .release);
        self.cancelAll();
        if (self.pool) |pool| pool.close();

        if (self.reader_thread) |t| {
            t.join();
            self.reader_thread = null;
        }
        self.write_mutex.lock();
        defer self.write_mutex.unlock();
        if (!self.socket_closed) {
            if (self.socket) |sock| net.closeSocket(sock);
            self.socket_closed = true;
        }
    }

    /// Closes the client and frees its memory. Join all callers before deinit.
    pub fn deinit(self: *Client) void {
        self.close();
        if (self.pool) |pool| pool.destroy(self.allocator);
        self.pending_unicast.deinit(self.allocator);
        self.pending_multicast.deinit(self.allocator);
        const alloc = self.allocator;
        alloc.destroy(self);
    }

    /// Fails all in-flight queries with `error.Cancelled`.
    pub fn cancelAll(self: *Client) void {
        self.failAllPending(error.Cancelled);
        if (self.pool) |pool| pool.wakeWaiters();
    }

    /// Sends a query for `host` and `record_type`.
    pub fn query(
        self: *Client,
        host: protocol.Name,
        record_type: protocol.RecordType,
        opts: QueryOptions,
    ) Error!protocol.Parsed(protocol.Message) {
        const request = meter(self).begin(record_type);
        errdefer |err| request.fail(err);
        const result = try self.queryMessage(host, record_type, opts);
        request.response(result.value.header.options);
        return result;
    }

    // Only the outermost DNS call owns the timer. ID retries and transport
    // fallback use these internal paths without starting a second query.
    fn queryMessage(self: *Client, host: protocol.Name, record_type: protocol.RecordType, opts: QueryOptions) Error!protocol.Parsed(protocol.Message) {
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
            return self.sendParsed(msg, opts) catch |err| switch (err) {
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
        const result = try self.sendParsed(msg, opts);
        request.response(result.value.header.options);
        return result;
    }

    fn sendParsed(self: *Client, msg: protocol.Message, opts: QueryOptions) Error!protocol.Parsed(protocol.Message) {
        const raw = try self.exchange(msg, opts);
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
        const result = try self.exchange(msg, opts);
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
        if (self.socket == null) return self.exchangeUdp(&pending, encoded, deadline);
        self.writeEncoded(encoded, deadline, &pending.stop_write) catch |err| {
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
        const sock = posix.socket(self.server.any.family, posix.SOCK.DGRAM | posix.SOCK.NONBLOCK, posix.IPPROTO.UDP) catch return error.SocketError;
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
            const matched = matches(pending.request, buf[0..len]);
            meter(self).received(.udp, buf[0..len], matched);
            if (matched) return self.allocator.dupe(u8, buf[0..len]);
        }
    }

    fn matches(request: protocol.Message, packet: []const u8) bool {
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

    /// Sends a multicast DNS message and collects all responses received within `timeout_ms`.
    pub fn sendMulticast(
        self: *Client,
        msg: protocol.Message,
        timeout_ms: u64,
    ) Error!protocol.Parsed([]protocol.Message) {
        const request = meter(self).beginMessage(msg);
        errdefer |err| request.fail(err);
        const result = try self.collectMessages(msg, timeout_ms);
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

        self.writeEncoded(encoded, deadline, &pending.stop_write) catch |err| {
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

    fn ioError(err: anyerror) Error {
        return switch (err) {
            error.Cancelled => error.Cancelled,
            error.Timeout, error.ConnectionTimedOut => error.Timeout,
            error.ConnectionClosed, error.ConnectionResetByPeer, error.BrokenPipe => error.ConnectionClosed,
            else => error.NetworkError,
        };
    }

    fn writeEncoded(self: *Client, encoded: []const u8, deadline: net.Deadline, stop: *const std.atomic.Value(bool)) Error!void {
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
            self.disconnect(ioError(err));
            return ioError(err);
        };
        meter(self).sent(.tcp, encoded.len);
    }

    fn relevant(msg: protocol.Message, resp: protocol.Message) bool {
        for (msg.questions) |q| {
            for (resp.answers) |rec| {
                if (protocol.namesEqual(q.name, rec.name) and (q.type == .any or rec.data.recordType() == q.type or rec.data == .cname)) return true;
            }
        }
        return msg.questions.len == 0;
    }

    fn pooledFallback(self: *Client, pool: *pool_mod.Pool, host: protocol.Name, kind: protocol.RecordType, op: Operation) Error!protocol.Parsed(protocol.Message) {
        var retries: u8 = 0;
        while (true) {
            const lease = try pool.acquire(op, retries != 0);
            var healthy = false;
            defer pool.release(lease, healthy);
            const response = self.exchangePooled(lease.sock, host, kind, op) catch |err| {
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

    // One borrower owns this stream for a complete framed exchange. Read
    // exactly one frame at a time, retaining no buffered data across leases.
    fn exchangePooled(self: *Client, sock: posix.socket_t, host: protocol.Name, kind: protocol.RecordType, op: Operation) Error!protocol.Parsed(protocol.Message) {
        try op.check();
        const msg = protocol.Message{
            .header = .{ .id = std.crypto.random.int(u16), .options = .{ .rd = true } },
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
            const matched = matches(msg, packet);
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
                else => return ioError(err),
            };
            if (n == 0) return error.ConnectionClosed;
            offset += n;
        }
    }

    pub const lookupA = typed.lookupA;
    pub const lookupAaaa = typed.lookupAaaa;
    pub const lookupSrv = typed.lookupSrv;
    pub const lookupNs = typed.lookupNs;
    pub const lookupSoa = typed.lookupSoa;
    pub const reverseIpv4 = typed.reverseIpv4;
    pub const reverseIpv6 = typed.reverseIpv6;

    pub const resolveSrv = discovery.resolveSrv;
    pub const srvConnect = discovery.srvConnect;
    pub const connectInOrder = discovery.connectInOrder;

    fn udpReaderLoop(self: *Client) void {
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
            _ = self.dispatchResponse(buf[0..n]);
        }
    }

    fn disconnect(self: *Client, err: Error) void {
        self.disconnected.store(true, .release);
        self.failAllPending(err);
    }

    fn tcpReaderLoop(self: *Client, single_response: bool) void {
        var decoder = protocol.FrameDecoder.init(self.allocator);
        defer decoder.deinit();

        var buf: [8192]u8 = undefined;
        while (!self.closed.load(.acquire) and !self.disconnected.load(.acquire)) {
            const readable = net.waitReadable(self.socket.?, reader_poll_ms) catch {
                self.disconnect(error.NetworkError);
                break;
            };
            if (!readable or self.closed.load(.acquire)) continue;

            const n = net.recv(self.socket.?, &buf, 0) catch |err| switch (err) {
                error.WouldBlock => continue,
                else => {
                    if (!self.closed.load(.acquire)) self.disconnect(error.ConnectionClosed);
                    break;
                },
            };
            if (n == 0) {
                if (!self.closed.load(.acquire)) self.disconnect(error.ConnectionClosed);
                break;
            }

            decoder.push(buf[0..n]) catch {
                self.disconnect(error.OutOfMemory);
                break;
            };

            while (true) {
                const frame = (decoder.next(self.allocator) catch {
                    self.disconnect(error.OutOfMemory);
                    return;
                }) orelse break;
                defer self.allocator.free(frame);
                // A fallback has no further queries. Avoid another socket poll
                // while the caller joins this reader after the matching reply.
                const matched = self.dispatchResponse(frame);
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

        // RFC 6762 §18.1: mDNS responses have ID=0, so deliver them to all pending multicast queries.
        if (self.is_multicast) {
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
                return false;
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
                    self.collect(mq, packet, response.arena.queryCapacity()) catch |err| {
                        mq.failure = err;
                        mq.cond.signal();
                    };
                }
                mq.mutex.unlock();
            }
        }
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

    fn failAllPending(self: *Client, err: Error) void {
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
};

pub fn meter(self: *Client) *metrics.Store {
    return self.parent_store orelse &self.stats_store;
}

pub fn operation(self: *Client) Operation {
    var deadline = net.Deadline.init(self.default_timeout_ms);
    deadline.generation = &self.cancel_epoch;
    deadline.expected_generation = self.cancel_epoch.load(.acquire);
    return .{ .client = self, .deadline = deadline };
}

pub const queryMessage = Client.queryMessage;
pub const connectWithDeadline = Client.connectWithDeadline;
pub const pooledFallback = Client.pooledFallback;
