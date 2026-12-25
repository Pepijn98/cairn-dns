const std = @import("std");

pub fn ratio(numerator: u64, denominator: u64) f64 {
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
