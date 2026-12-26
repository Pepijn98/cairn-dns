//! Per-resolver pool for typed UDP queries that need a TCP retry.
//! Only the borrower can read or write a leased socket. A failed exchange
//! retires that stream, so a late reply can never reach a later borrower.
const std = @import("std");
const net = @import("../net.zig");
const metrics = @import("../stats.zig");
const client = @import("core.zig");
const Socket = @import("../socket.zig").socket_t;
const Error = client.Error;
const Open = *const fn (*client.Client, net.Deadline) Error!Socket;

pub const Config = struct {
    /// Only typed lookups on a unicast UDP client use the pool.
    enabled: bool = false,
    /// Positive limit across leased, idle and connecting sockets.
    max_connections: u16 = 4,
    /// Prewarm at connect time and retain this many against idle expiry.
    min_connections: u16 = 0,
    /// Zero retires excess connections as soon as they are returned.
    idle_timeout_ms: u64 = 5_000,
    /// Replays allowed after transport failure on an already reused socket.
    stale_retries: u8 = 1,
};

const Idle = struct {
    sock: Socket,
    expiry: net.Deadline,
};

pub const Lease = struct {
    sock: Socket,
    reused: bool,
};

pub const Pool = struct {
    config: Config,
    open: Open,
    entries: []Idle,
    mutex: std.Thread.Mutex = .{},
    available: std.Thread.Condition = .{},
    expiry_changed: std.Thread.Condition = .{},
    reaper: ?std.Thread = null,
    closed: bool = false,
    counters: metrics.PoolStats = .{},

    pub fn create(owner: *client.Client, config: Config, deadline: net.Deadline, open: Open) Error!*Pool {
        if (config.max_connections == 0 or config.min_connections > config.max_connections) return error.InvalidPoolConfig;
        const allocator = owner.allocator;
        const pool = try allocator.create(Pool);
        errdefer allocator.destroy(pool);
        const entries = try allocator.alloc(Idle, config.max_connections);
        errdefer allocator.free(entries);
        pool.* = .{ .config = config, .open = open, .entries = entries };
        errdefer pool.close();
        for (0..config.min_connections) |_| {
            pool.putIdle(try open(owner, deadline));
            pool.counters.created += 1;
        }
        return pool;
    }

    pub fn destroy(self: *Pool, allocator: std.mem.Allocator) void {
        std.debug.assert(self.closed and self.reaper == null);
        allocator.free(self.entries);
        allocator.destroy(self);
    }

    pub fn snapshot(self: *Pool) metrics.PoolStats {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.counters;
    }

    pub fn wakeWaiters(self: *Pool) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.available.broadcast();
    }

    pub fn close(self: *Pool) void {
        self.mutex.lock();
        self.closed = true;
        self.available.broadcast();
        self.expiry_changed.signal();
        while (self.counters.idle > 0) net.closeSocket(self.popIdle());
        // The parent cancels the shared deadline before entering close().
        while (self.counters.active != 0 or self.counters.connecting != 0)
            self.available.wait(&self.mutex);
        self.mutex.unlock();
        if (self.reaper) |t| {
            t.join();
            self.reaper = null;
        }
    }

    fn putIdle(self: *Pool, sock: Socket) void {
        self.entries[@intCast(self.counters.idle)] = .{ .sock = sock, .expiry = net.Deadline.init(self.config.idle_timeout_ms) };
        self.counters.idle += 1;
    }

    fn popIdle(self: *Pool) Socket {
        self.counters.idle -= 1;
        return self.entries[@intCast(self.counters.idle)].sock;
    }

    // Idle entries are ordered by return time. Borrow the most recent, expire
    // the oldest, and never close a socket held by a caller.
    fn expire(self: *Pool) void {
        const idle: usize = @intCast(self.counters.idle);
        var n: usize = 0;
        while (n < idle and idle - n + self.counters.active > self.config.min_connections and
            self.entries[n].expiry.remaining() == 0) : (n += 1)
        {
            net.closeSocket(self.entries[n].sock);
        }
        if (n != 0) {
            std.mem.copyForwards(Idle, self.entries[0 .. idle - n], self.entries[n..idle]);
            self.counters.idle -= n;
            self.counters.idle_evictions +|= n;
        }
    }

    fn reap(self: *Pool) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (!self.closed) {
            self.expire();
            if (self.counters.idle != 0 and self.counters.idle + self.counters.active > self.config.min_connections) {
                const remaining = self.entries[0].expiry.remaining();
                self.expiry_changed.timedWait(&self.mutex, @min(remaining, std.time.ns_per_hour)) catch {};
            } else {
                self.expiry_changed.wait(&self.mutex);
            }
        }
    }

    pub fn acquire(self: *Pool, op: client.Operation, retry: bool) Error!Lease {
        const start = std.time.Instant.now() catch unreachable;
        self.mutex.lock();
        defer self.mutex.unlock();
        const stats = &self.counters;
        defer stats.acquisition.observe(metrics.elapsed(start, std.time.Instant.now() catch unreachable));
        var exhausted = false;
        var reconnect = retry;
        while (true) {
            try op.check();
            if (self.closed) return error.Cancelled;
            self.expire();
            if (stats.idle != 0) {
                const sock = self.popIdle();
                // There are no outstanding queries on an idle stream. EOF or
                // queued data means we cannot safely give it to another query.
                if (net.waitReadable(sock, 0) catch true) {
                    net.closeSocket(sock);
                    stats.stale_evictions +|= 1;
                    reconnect = true;
                    continue;
                }
                stats.hits +|= 1;
                stats.active += 1;
                return .{ .sock = sock, .reused = true };
            }
            if (stats.active + stats.connecting < self.config.max_connections) break;
            if (!exhausted) {
                stats.exhaustions +|= 1;
                exhausted = true;
            }
            stats.waiting += 1;
            self.available.timedWait(&self.mutex, @min(op.deadline.remaining(), std.time.ns_per_s)) catch {};
            stats.waiting -= 1;
        }

        // Reserve capacity before dropping the lock for a potentially slow dial.
        if (self.reaper == null and self.config.idle_timeout_ms != 0 and self.config.min_connections < self.config.max_connections)
            self.reaper = std.Thread.spawn(.{}, reap, .{self}) catch return error.SystemResources;
        stats.misses +|= 1;
        stats.connecting += 1;
        if (reconnect) stats.reconnect_attempts +|= 1;
        self.mutex.unlock();
        const result = self.open(op.client, op.deadline);
        self.mutex.lock();
        stats.connecting -= 1;
        errdefer self.available.broadcast();
        const sock = result catch |err| {
            if (reconnect) stats.reconnect_failures +|= 1;
            return err;
        };
        stats.created +|= 1;
        errdefer net.closeSocket(sock);
        try op.check();
        if (self.closed) return error.Cancelled;
        stats.active += 1;
        return .{ .sock = sock, .reused = false };
    }

    pub fn release(self: *Pool, lease: Lease, healthy: bool) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.counters.active -= 1;
        if (self.closed or !healthy) {
            net.closeSocket(lease.sock);
            if (!healthy) self.counters.stale_evictions +|= 1;
        } else {
            self.putIdle(lease.sock);
            if (self.config.idle_timeout_ms == 0) self.expire();
            self.expiry_changed.signal();
        }
        self.available.broadcast();
    }
};
