//! Prometheus text format for per-client and direct connection statistics.
const std = @import("std");
const stats = @import("../stats.zig");
const ratio = stats.ratio;
const Latency = stats.Latency;

pub fn writePhase(self: *const stats.TcpStats, w: *std.Io.Writer, comptime prefix: []const u8) std.Io.Writer.Error!void {
    const metric = prefix ++ "_completed_total";
    try w.writeAll("# TYPE " ++ metric ++ " counter\n");
    inline for (comptime std.meta.fieldNames(stats.TcpOutcome)) |field| {
        try w.print(metric ++ "{{outcome=\"{s}\"}} {d}\n", .{ field, @field(self, field) });
    }
    try writeHistogram(w, prefix ++ "_duration_seconds", &self.latency);
}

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

fn writePool(self: *const stats.PoolStats, w: *std.Io.Writer) std.Io.Writer.Error!void {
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

pub fn writeSnapshot(self: *const stats.Snapshot, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.writeAll("# TYPE dns_client_queries_total counter\n");
    inline for (comptime std.meta.fieldNames(stats.QueryTypes)) |field| {
        var upper: [field.len]u8 = undefined;
        try w.print("dns_client_queries_total{{type=\"{s}\"}} {d}\n", .{
            std.ascii.upperString(&upper, field), @field(self.query_types, field),
        });
    }
    try w.writeAll("# TYPE dns_client_completed_total counter\n");
    inline for (comptime std.meta.fieldNames(stats.Outcomes)) |field| {
        try w.print("dns_client_completed_total{{outcome=\"{s}\"}} {d}\n", .{
            field, @field(self.outcomes, field),
        });
    }
    inline for (.{ "in_flight", "peak_in_flight" }) |name| {
        try w.print("# TYPE dns_client_" ++ name ++ " gauge\ndns_client_" ++ name ++ " {d}\n", .{@field(self, name)});
    }
    inline for (.{
        "truncated_responses",        "udp_truncated_responses", "tcp_fallbacks",         "multicast_duplicates",
        "udp_socket_resource_errors", "udp_socket_retries",      "udp_socket_recoveries", "udp_socket_retry_failures",
    }) |name| {
        try w.print("# TYPE dns_client_" ++ name ++ "_total counter\ndns_client_" ++ name ++ "_total {d}\n", .{@field(self, name)});
    }
    inline for (comptime std.meta.fieldNames(stats.Traffic)) |field| {
        const metric = "dns_client_" ++ field ++ "_total";
        try w.writeAll("# TYPE " ++ metric ++ " counter\n");
        inline for (comptime std.meta.fieldNames(stats.Transport)) |transport| {
            try w.print(metric ++ "{{transport=\"{s}\"}} {d}\n", .{
                transport, @field(@field(self, transport), field),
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
    try writePhase(&self.tcp_connect, w, "dns_client_tcp_connect");
    try writePhase(&self.tcp_fallback, w, "dns_client_tcp_fallback");
    try writePool(&self.pool, w);
}
