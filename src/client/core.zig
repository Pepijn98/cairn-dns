//! Client state, construction, shutdown and the public method set.
const reader = @import("reader.zig");
const exchange = @import("exchange.zig");
const typed = @import("lookup.zig");
const discovery = @import("discovery.zig");
const std = @import("std");
const posix = @import("../socket.zig");
const protocol = @import("../protocol.zig");
const srv = @import("../srv.zig");
const net = @import("../net.zig");
const metrics = @import("../stats.zig");
const multicast = @import("multicast.zig");
const pool_mod = @import("tcp_pool.zig");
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

const default_udp_socket_retries = 2;

pub const Config = struct {
    server: std.Io.net.IpAddress,
    transport: Transport = .udp,
    default_timeout_ms: u64 = 30_000,
    srv_policy: srv.Policy = .{},
    /// Extra attempts for pre-send UDP resource failures. Zero disables retries.
    udp_socket_retries: u8 = default_udp_socket_retries,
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

pub const reader_poll_ms: i32 = 25;

pub const MulticastLimits = struct {
    max_pending: usize = 16,
    max_responses: usize = 128,
    max_bytes: usize = 2 * 1024 * 1024,
    max_total_bytes: usize = 8 * 1024 * 1024,
};

/// Per-query UDP sockets and a shared reader for TCP or multicast.
/// Call `deinit()` when finished.
pub const Client = struct {
    allocator: Allocator,
    socket: ?posix.socket_t,
    server: std.Io.net.IpAddress,
    transport: Transport,
    default_timeout_ms: u64,
    is_multicast: bool,
    srv_policy: srv.Policy = .{},
    udp_socket_retries: u8 = default_udp_socket_retries,
    cancel_epoch: std.atomic.Value(u64) = .init(0),

    closed: std.atomic.Value(bool) = .init(false),
    disconnected: std.atomic.Value(bool) = .init(false),
    close_mutex: std.Thread.Mutex = .{},
    socket_closed: bool = false,

    write_mutex: std.Thread.Mutex = .{},
    cache_mutex: std.Thread.Mutex = .{},
    pending_unicast: std.AutoHashMapUnmanaged(u16, *exchange.PendingQuery) = .empty,
    multicast_limits: MulticastLimits = .{},
    multicast_bytes: usize = 0,
    pending_multicast: std.AutoHashMapUnmanaged(*multicast.PendingMulticast, void) = .empty,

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

    fn openTcp(server: std.Io.net.IpAddress, deadline: net.Deadline) Error!posix.socket_t {
        const sock = posix.socket(posix.family(&server), posix.SOCK.STREAM | posix.SOCK.NONBLOCK, posix.IPPROTO.TCP) catch |err| return socketError(err);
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
        client.udp_socket_retries = config.udp_socket_retries;
        return client;
    }

    /// Connects to an IP string and port (typically `53`).
    pub fn connectIp(
        allocator: Allocator,
        ip: []const u8,
        port: u16,
        transport: Transport,
    ) Error!*Client {
        const addr = std.Io.net.IpAddress.parse(ip, port) catch return error.InvalidIpAddress;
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
        servers: []const std.Io.net.IpAddress,
        transport: Transport,
    ) Error!*Client {
        const addr = net.preferredAddress(servers) orelse return error.MissingNameservers;
        return connect(allocator, .{ .server = addr, .transport = transport });
    }

    pub fn createUdp(
        allocator: Allocator,
        server: std.Io.net.IpAddress,
        default_timeout_ms: u64,
        is_multicast: bool,
    ) Error!*Client {
        // Unicast requests use independent connected UDP sockets (peer filtering
        // and a fresh OS-selected source port for every concurrent request).
        if (!is_multicast) return initWithSocket(allocator, null, server, .udp, default_timeout_ms, false, null);
        const family = posix.family(&server);
        const sock = posix.socket(family, posix.SOCK.DGRAM | posix.SOCK.NONBLOCK, posix.IPPROTO.UDP) catch |err| return socketError(err);
        errdefer net.closeSocket(sock);

        net.disableUdpConnReset(sock);
        net.setReuseAddr(sock) catch return error.SocketError;
        net.setReusePort(sock);

        const bind_addr = if (family == posix.AF.INET)
            std.Io.net.IpAddress{ .ip4 = .unspecified(0) }
        else
            std.Io.net.IpAddress{ .ip6 = .unspecified(0) };

        posix.bind(sock, bind_addr) catch return error.SocketError;
        return initWithSocket(allocator, sock, server, .udp, default_timeout_ms, is_multicast, null);
    }

    fn initWithSocket(
        allocator: Allocator,
        sock: ?posix.socket_t,
        server: std.Io.net.IpAddress,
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
                .udp => std.Thread.spawn(.{}, reader.udpReaderLoop, .{self}),
                .tcp => std.Thread.spawn(.{}, reader.tcpReaderLoop, .{ self, fallback_parent != null }),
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
        reader.failAllPending(self, error.Cancelled);
        if (self.pool) |pool| pool.wakeWaiters();
    }

    pub const query = exchange.query;
    pub const send = exchange.send;
    pub const sendRaw = exchange.sendRaw;
    pub const sendMulticast = multicast.sendMulticast;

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

pub const connectWithDeadline = Client.connectWithDeadline;

pub fn socketError(err: anyerror) Error {
    return if (err == error.SystemResources) error.SystemResources else error.SocketError;
}

pub fn ioError(err: anyerror) Error {
    return switch (err) {
        error.SystemResources => error.SystemResources,
        error.Cancelled => error.Cancelled,
        error.Timeout, error.ConnectionTimedOut => error.Timeout,
        error.ConnectionClosed, error.ConnectionResetByPeer, error.BrokenPipe => error.ConnectionClosed,
        else => error.NetworkError,
    };
}
