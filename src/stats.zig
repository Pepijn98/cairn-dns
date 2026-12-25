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

/// Duration of a complete logical request, including unsuccessful requests.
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

    fn observe(self: *Latency, ns: u64) void {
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
    tcp_fallbacks: u64 = 0,
    multicast_duplicates: u64 = 0,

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
        inline for (.{ "truncated_responses", "tcp_fallbacks", "multicast_duplicates" }) |name| {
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
        const duration = "dns_client_query_duration_seconds";
        try w.writeAll("# TYPE " ++ duration ++ " histogram\n");
        var cumulative: u64 = 0;
        for (Latency.bounds_us, 0..) |us, index| {
            cumulative +|= self.latency.buckets[index];
            try w.print(duration ++ "_bucket{{le=\"{d}\"}} {d}\n", .{ ratio(us, std.time.us_per_s), cumulative });
        }
        try w.print(duration ++ "_bucket{{le=\"+Inf\"}} {d}\n", .{self.completed()});
        try w.print(duration ++ "_sum {d}\n", .{ratio(self.latency.sum_ns, std.time.ns_per_s)});
        try w.print(duration ++ "_count {d}\n", .{self.completed()});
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
        if (flags.tc) self.value.truncated_responses +|= 1;
    }

    pub fn fallback(self: *Store) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.value.tcp_fallbacks +|= 1;
    }

    pub fn duplicate(self: *Store) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.value.multicast_duplicates +|= 1;
    }
};

fn elapsed(start: std.time.Instant, end: std.time.Instant) u64 {
    return if (end.order(start) == .lt) 0 else end.since(start);
}

fn options(packet: []const u8) protocol.Options {
    return protocol.Options.fromU16(std.mem.readInt(u16, packet[2..4], .big));
}

const Outcome = std.meta.FieldEnum(Outcomes);

pub const Request = struct {
    store: *Store,
    start: std.time.Instant,

    pub fn finish(self: Request, outcome: Outcome) void {
        const ns = elapsed(self.start, std.time.Instant.now() catch unreachable);
        self.store.mutex.lock();
        defer self.store.mutex.unlock();
        const value = &self.store.value;
        value.in_flight -= 1;
        value.latency.observe(ns);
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
