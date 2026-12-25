const std = @import("std");
const protocol = @import("protocol.zig");

pub const Transport = enum { udp, tcp, mdns };

pub const Traffic = struct {
    sent: u64 = 0,
    received: u64 = 0,
    bytes_sent: u64 = 0,
    bytes_received: u64 = 0,
    ignored: u64 = 0,
};

pub const Outcomes = struct {
    ok: u64 = 0,
    dns_error: u64 = 0,
    truncated: u64 = 0,
    timeout: u64 = 0,
    cancelled: u64 = 0,
    empty_collection: u64 = 0,
    failed: u64 = 0,
};

pub const QueryTypes = struct {
    a: u64 = 0,
    aaaa: u64 = 0,
    cname: u64 = 0,
    ns: u64 = 0,
    mx: u64 = 0,
    ptr: u64 = 0,
    soa: u64 = 0,
    srv: u64 = 0,
    txt: u64 = 0,
    any: u64 = 0,
    other: u64 = 0,

    fn increment(self: *QueryTypes, kind: ?protocol.RecordType) void {
        if (kind) |record_type| {
            switch (record_type) {
                inline .a, .aaaa, .cname, .ns, .mx, .ptr, .soa, .srv, .txt, .any => |k| @field(self, @tagName(k)) +|= 1,
                else => self.other +|= 1,
            }
        } else self.other +|= 1;
    }
};

fn ratio(numerator: u64, denominator: u64) f64 {
    if (denominator == 0) return 0;
    return @as(f64, @floatFromInt(numerator)) / @as(f64, @floatFromInt(denominator));
}

/// Duration of a query or a TCP phase, including unsuccessful attempts.
pub const Latency = struct {
    pub const bounds_us = [_]u64{
        50,      100,     250,     500,       1_000,     2_500,     5_000,      10_000,     25_000, 50_000,
        100_000, 250_000, 500_000, 1_000_000, 2_500_000, 5_000_000, 10_000_000, 30_000_000,
    };

    count: u64 = 0,
    sum_ns: u64 = 0,
    min_ns: u64 = 0,
    max_ns: u64 = 0,
    /// Non-cumulative counts. The last bucket is above the last finite bound.
    buckets: [bounds_us.len + 1]u64 = @splat(0),

    pub fn observe(self: *Latency, ns: u64) void {
        if (self.count == 0 or ns < self.min_ns) self.min_ns = ns;
        self.max_ns = @max(self.max_ns, ns);
        self.sum_ns +|= ns;
        self.count +|= 1;
        var index: usize = 0;
        while (index < bounds_us.len and ns > bounds_us[index] * std.time.ns_per_us) index += 1;
        self.buckets[index] +|= 1;
    }

    pub fn meanMs(self: *const Latency) f64 {
        return ratio(self.sum_ns, self.count) / std.time.ns_per_ms;
    }

    /// Nearest-rank bucket upper bound, capped at the observed maximum.
    /// Returns zero before the first completion.
    pub fn percentileMs(self: *const Latency, comptime p: u8) f64 {
        if (p == 0 or p > 100) @compileError("percentile must be between 1 and 100");
        const rank = (@as(u128, self.count) * p + 99) / 100;
        var cumulative: u64 = 0;
        for (bounds_us, self.buckets[0..bounds_us.len]) |bound, n| {
            cumulative +|= n;
            if (cumulative >= rank) return ratio(@min(self.max_ns, bound * std.time.ns_per_us), std.time.ns_per_ms);
        }
        return ratio(self.max_ns, std.time.ns_per_ms);
    }
};

const TcpOutcome = enum { ok, failed, timeout, cancelled };

/// A completed TCP connection attempt or UDP-to-TCP retry.
pub const TcpSample = struct {
    outcome: TcpOutcome,
    ns: u64,

    pub fn connection(start: std.time.Instant, err: ?anyerror) TcpSample {
        return .{
            .ns = elapsed(start, std.time.Instant.now() catch unreachable),
            .outcome = if (err) |e| switch (e) {
                error.Timeout => .timeout,
                error.Cancelled => .cancelled,
                else => .failed,
            } else .ok,
        };
    }
};

/// Disjoint outcomes. Each completion adds one latency observation.
pub const TcpStats = struct {
    ok: u64 = 0,
    failed: u64 = 0,
    timeout: u64 = 0,
    cancelled: u64 = 0,
    latency: Latency = .{},

    fn record(self: *TcpStats, sample: TcpSample) void {
        self.latency.observe(sample.ns);
        switch (sample.outcome) {
            inline else => |o| @field(self, @tagName(o)) +|= 1,
        }
    }

    pub fn completed(self: *const TcpStats) u64 {
        return self.latency.count;
    }

    pub fn successPercent(self: *const TcpStats) f64 {
        return 100 * ratio(self.ok, self.completed());
    }

    fn writePhase(self: *const TcpStats, w: *std.Io.Writer, comptime prefix: []const u8) std.Io.Writer.Error!void {
        const metric = prefix ++ "_completed_total";
        try w.writeAll("# TYPE " ++ metric ++ " counter\n");
        inline for (std.meta.fields(TcpOutcome)) |field| {
            try w.print(metric ++ "{{outcome=\"{s}\"}} {d}\n", .{ field.name, @field(self, field.name) });
        }
        try writeHistogram(w, prefix ++ "_duration_seconds", &self.latency);
    }
};

/// Optional shared totals for direct connects, including attempts that
/// return an error before a Client exists. Never retained by a Client.
pub const TcpConnectMonitor = struct {
    mutex: std.Thread.Mutex = .{},
    value: TcpStats = .{},

    pub fn record(self: *TcpConnectMonitor, sample: TcpSample) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.value.record(sample);
    }

    pub fn stats(self: *TcpConnectMonitor) TcpStats {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.value;
    }

    pub fn writePrometheus(self: *TcpConnectMonitor, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const snapshot = self.stats();
        try snapshot.writePhase(w, "dns_client_tcp_connect");
    }
};

fn writeHistogram(w: *std.Io.Writer, comptime duration: []const u8, latency: *const Latency) std.Io.Writer.Error!void {
    try w.writeAll("# TYPE " ++ duration ++ " histogram\n");
    var cumulative: u64 = 0;
    for (Latency.bounds_us, 0..) |us, index| {
        cumulative +|= latency.buckets[index];
        try w.print(duration ++ "_bucket{{le=\"{d}\"}} {d}\n", .{ ratio(us, std.time.us_per_s), cumulative });
    }
    try w.print(duration ++ "_bucket{{le=\"+Inf\"}} {d}\n", .{latency.count});
    try w.print(duration ++ "_sum {d}\n", .{ratio(latency.sum_ns, std.time.ns_per_s)});
    try w.print(duration ++ "_count {d}\n", .{latency.count});
}

/// Per-client gauges and lifetime totals for pooled TCP retries.
pub const PoolStats = struct {
    active: u64 = 0,
    idle: u64 = 0,
    connecting: u64 = 0,
    waiting: u64 = 0,
    hits: u64 = 0,
    misses: u64 = 0,
    created: u64 = 0,
    idle_evictions: u64 = 0,
    stale_evictions: u64 = 0,
    exhaustions: u64 = 0,
    reconnect_attempts: u64 = 0,
    reconnect_failures: u64 = 0,
    acquisition: Latency = .{},

    pub fn hitPercent(self: *const PoolStats) f64 {
        return 100 * ratio(self.hits, self.hits +| self.misses);
    }

    pub fn missPercent(self: *const PoolStats) f64 {
        return 100 * ratio(self.misses, self.hits +| self.misses);
    }

    fn writePrometheus(self: *const PoolStats, w: *std.Io.Writer) std.Io.Writer.Error!void {
        inline for (.{ "active", "idle", "connecting", "waiting" }) |field| {
            const name = "dns_client_tcp_pool_" ++ field;
            try w.print("# TYPE " ++ name ++ " gauge\n" ++ name ++ " {d}\n", .{@field(self, field)});
        }
        inline for (.{ "hits", "misses", "created", "idle_evictions", "stale_evictions", "exhaustions", "reconnect_attempts", "reconnect_failures" }) |field| {
            const name = "dns_client_tcp_pool_" ++ field ++ "_total";
            try w.print("# TYPE " ++ name ++ " counter\n" ++ name ++ " {d}\n", .{@field(self, field)});
        }
        const decisions = self.hits +| self.misses;
        try w.print("# TYPE dns_client_tcp_pool_hit_ratio gauge\ndns_client_tcp_pool_hit_ratio {d}\n", .{ratio(self.hits, decisions)});
        try w.print("# TYPE dns_client_tcp_pool_miss_ratio gauge\ndns_client_tcp_pool_miss_ratio {d}\n", .{ratio(self.misses, decisions)});
        try writeHistogram(w, "dns_client_tcp_pool_acquisition_duration_seconds", &self.acquisition);
    }
};

/// A self-contained, point-in-time copy of one client's lifetime statistics.
/// No domain names, addresses, payloads or client pointers are retained.
pub const Snapshot = struct {
    elapsed_ns: u64 = 0,
    queries: u64 = 0,
    in_flight: u64 = 0,
    peak_in_flight: u64 = 0,
    outcomes: Outcomes = .{},
    query_types: QueryTypes = .{},
    latency: Latency = .{},
    udp: Traffic = .{},
    tcp: Traffic = .{},
    mdns: Traffic = .{},
    rcodes: [16]u64 = @splat(0),
    truncated_responses: u64 = 0,
    udp_truncated_responses: u64 = 0,
    tcp_connect: TcpStats = .{},
    tcp_fallbacks: u64 = 0,
    tcp_fallback: TcpStats = .{},
    pool: PoolStats = .{},
    multicast_duplicates: u64 = 0,

    /// Includes raw queries. Ignores unmatched datagrams, TCP and multicast.
    pub fn udpTruncationPercent(self: *const Snapshot) f64 {
        return 100 * self.udpTruncationRatio();
    }

    fn udpTruncationRatio(self: *const Snapshot) f64 {
        return ratio(self.udp_truncated_responses, self.udp.received -| self.udp.ignored);
    }

    pub fn responsesFor(self: *const Snapshot, code: protocol.Rcode) u64 {
        return self.rcodes[@intFromEnum(code)];
    }

    pub fn completed(self: *const Snapshot) u64 {
        return self.latency.count;
    }

    pub fn successPercent(self: *const Snapshot) f64 {
        return 100 * ratio(self.outcomes.ok, self.latency.count);
    }

    /// Started queries per second between two snapshots of the same client.
    pub fn qpsSince(self: *const Snapshot, earlier: *const Snapshot) f64 {
        return ratio(self.queries -| earlier.queries, self.elapsed_ns -| earlier.elapsed_ns) * std.time.ns_per_s;
    }

    /// Compact log line. Print a snapshot with the "{f}" format specifier.
    pub fn format(self: Snapshot, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d} queries, {d} active, {d:.1}% OK, {d} timeouts, {d:.3} ms mean, {d:.3} ms p95, {d} TCP fallbacks", .{
            self.queries,          self.in_flight,                self.successPercent(), self.outcomes.timeout,
            self.latency.meanMs(), self.latency.percentileMs(95), self.tcp_fallbacks,
        });
    }

    /// Prometheus text exposition for a single client. The caller owns and
    /// flushes the writer. Labels come exclusively from bounded enumerations.
    pub fn writePrometheus(self: *const Snapshot, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll("# TYPE dns_client_queries_total counter\n");
        inline for (std.meta.fields(QueryTypes)) |field| {
            var upper: [field.name.len]u8 = undefined;
            try w.print("dns_client_queries_total{{type=\"{s}\"}} {d}\n", .{
                std.ascii.upperString(&upper, field.name), @field(self.query_types, field.name),
            });
        }
        try w.writeAll("# TYPE dns_client_completed_total counter\n");
        inline for (std.meta.fields(Outcomes)) |field| {
            try w.print("dns_client_completed_total{{outcome=\"{s}\"}} {d}\n", .{
                field.name, @field(self.outcomes, field.name),
            });
        }
        inline for (.{ "in_flight", "peak_in_flight" }) |name| {
            try w.print("# TYPE dns_client_" ++ name ++ " gauge\ndns_client_" ++ name ++ " {d}\n", .{@field(self, name)});
        }
        inline for (.{ "truncated_responses", "udp_truncated_responses", "tcp_fallbacks", "multicast_duplicates" }) |name| {
            try w.print("# TYPE dns_client_" ++ name ++ "_total counter\ndns_client_" ++ name ++ "_total {d}\n", .{@field(self, name)});
        }
        inline for (std.meta.fields(Traffic)) |field| {
            const metric = "dns_client_" ++ field.name ++ "_total";
            try w.writeAll("# TYPE " ++ metric ++ " counter\n");
            inline for (std.meta.fields(Transport)) |transport| {
                try w.print(metric ++ "{{transport=\"{s}\"}} {d}\n", .{
                    transport.name, @field(@field(self, transport.name), field.name),
                });
            }
        }
        try w.writeAll("# TYPE dns_client_responses_total counter\n");
        const codes = [_][]const u8{
            "NOERROR", "FORMERR", "SERVFAIL", "NXDOMAIN", "NOTIMP", "REFUSED",
            "6",       "7",       "8",        "9",        "10",     "11",
            "12",      "13",      "14",       "15",
        };
        for (codes, self.rcodes) |code, n| {
            try w.print("dns_client_responses_total{{rcode=\"{s}\"}} {d}\n", .{ code, n });
        }
        try w.writeAll("# TYPE dns_client_udp_truncation_ratio gauge\n");
        try w.print("dns_client_udp_truncation_ratio {d}\n", .{self.udpTruncationRatio()});
        try writeHistogram(w, "dns_client_query_duration_seconds", &self.latency);
        try self.tcp_connect.writePhase(w, "dns_client_tcp_connect");
        try self.tcp_fallback.writePhase(w, "dns_client_tcp_fallback");
        try self.pool.writePrometheus(w);
    }
};

// Only counters are protected by this mutex. Never perform network I/O,
// allocate, format output or acquire client locks while holding it.
pub const Store = struct {
    mutex: std.Thread.Mutex = .{},
    origin: std.time.Instant,
    value: Snapshot = .{},

    pub fn init() Store {
        return .{ .origin = std.time.Instant.now() catch unreachable };
    }

    pub fn snapshot(self: *Store) Snapshot {
        self.mutex.lock();
        defer self.mutex.unlock();
        const now = std.time.Instant.now() catch unreachable;
        self.value.elapsed_ns = @max(self.value.elapsed_ns, elapsed(self.origin, now));
        return self.value;
    }

    pub fn begin(self: *Store, kind: ?protocol.RecordType) Request {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.value.queries +|= 1;
        self.value.in_flight += 1;
        self.value.peak_in_flight = @max(self.value.peak_in_flight, self.value.in_flight);
        self.value.query_types.increment(kind);
        return .{ .store = self, .start = std.time.Instant.now() catch unreachable };
    }

    pub fn beginMessage(self: *Store, msg: protocol.Message) Request {
        return self.begin(if (msg.questions.len == 1) msg.questions[0].type else null);
    }

    fn traffic(self: *Store, transport: Transport) *Traffic {
        return switch (transport) {
            inline else => |t| &@field(self.value, @tagName(t)),
        };
    }

    pub fn sent(self: *Store, transport: Transport, bytes: usize) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const t = self.traffic(transport);
        t.sent +|= 1;
        t.bytes_sent +|= bytes;
    }

    pub fn received(self: *Store, transport: Transport, packet: []const u8, matched: bool) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const t = self.traffic(transport);
        t.received +|= 1;
        t.bytes_received +|= packet.len;
        if (!matched) {
            t.ignored +|= 1;
            return;
        }
        const flags = options(packet);
        self.value.rcodes[@intFromEnum(flags.rcode)] +|= 1;
        if (flags.tc) {
            self.value.truncated_responses +|= 1;
            if (transport == .udp) self.value.udp_truncated_responses +|= 1;
        }
    }

    pub fn recordConnect(self: *Store, sample: TcpSample) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.value.tcp_connect.record(sample);
    }

    pub fn duplicate(self: *Store) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.value.multicast_duplicates +|= 1;
    }
};

pub fn elapsed(start: std.time.Instant, end: std.time.Instant) u64 {
    return if (end.order(start) == .lt) 0 else end.since(start);
}

fn options(packet: []const u8) protocol.Options {
    return protocol.Options.fromU16(std.mem.readInt(u16, packet[2..4], .big));
}

const Outcome = std.meta.FieldEnum(Outcomes);

pub const Request = struct {
    store: *Store,
    start: std.time.Instant,
    fallback_start: ?std.time.Instant = null,

    pub fn startFallback(self: *Request) void {
        self.store.mutex.lock();
        defer self.store.mutex.unlock();
        self.store.value.tcp_fallbacks +|= 1;
        self.fallback_start = std.time.Instant.now() catch unreachable;
    }

    pub fn finish(self: Request, outcome: Outcome) void {
        const end = std.time.Instant.now() catch unreachable;
        const ns = elapsed(self.start, end);
        self.store.mutex.lock();
        defer self.store.mutex.unlock();
        const value = &self.store.value;
        value.in_flight -= 1;
        value.latency.observe(ns);
        // Keep the retry and its logical query consistent in concurrent snapshots.
        if (self.fallback_start) |start| {
            value.tcp_fallback.record(.{
                .ns = elapsed(start, end),
                .outcome = switch (outcome) {
                    .ok => .ok,
                    .timeout => .timeout,
                    .cancelled => .cancelled,
                    else => .failed,
                },
            });
        }
        switch (outcome) {
            inline else => |o| @field(value.outcomes, @tagName(o)) +|= 1,
        }
    }

    pub fn fail(self: Request, err: anyerror) void {
        self.finish(switch (err) {
            error.Timeout => .timeout,
            error.Cancelled => .cancelled,
            error.TruncatedResponse => .truncated,
            error.FormatError, error.ServerFailure, error.NameError, error.NotImplemented, error.Refused, error.ResponseError => .dns_error,
            else => .failed,
        });
    }

    pub fn response(self: Request, flags: protocol.Options) void {
        self.finish(if (flags.tc) .truncated else if (flags.rcode != .no_error) .dns_error else .ok);
    }

    pub fn raw(self: Request, packet: []const u8) void {
        self.response(options(packet));
    }
};
