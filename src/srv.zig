const rt = @import("runtime.zig");
const std = @import("std");
const protocol = @import("protocol.zig");

pub const Allocator = std.mem.Allocator;

/// Errors returned by RFC 2782 SRV resolution and ordered connection attempts.
pub const Error = error{
    /// A single SRV record with target `"."` explicitly marks the service unavailable.
    ServiceUnavailable,
    /// No usable SRV records or resolved addresses were available.
    NoRecords,
    /// All connection attempts failed.
    ConnectFailed,
    Timeout,
    Cancelled,
    ServiceLimit,
    DestinationDenied,
};

pub const Policy = struct {
    max_targets: usize = 32,
    max_addresses: usize = 256,
    max_attempts: usize = 8,
    /// Optional application allowlist, evaluated for every destination.
    allow: ?*const fn (protocol.Name, std.Io.net.IpAddress) bool = null,

    pub fn permits(self: Policy, target: protocol.Name, addr: std.Io.net.IpAddress) bool {
        if (addr.getPort() == 0) return false;
        switch (addr) {
            .ip4 => if (!validV4(addr.ip4.bytes)) return false,
            .ip6 => {
                const ip = addr.ip6.bytes;
                if (ip[0] == 0xff or std.mem.allEqual(u8, &ip, 0)) return false;
                if (std.mem.allEqual(u8, ip[0..10], 0) and ip[10] == 255 and ip[11] == 255 and !validV4(ip[12..16].*)) return false;
            },
        }
        return if (self.allow) |allow| allow(target, addr) else true;
    }

    fn validV4(ip: [4]u8) bool {
        return ip[0] != 0 and ip[0] < 224;
    }
};

/// A resolved SRV target with its associated socket addresses, preserving RFC 2782 order.
pub const Resolved = struct {
    record: protocol.Record,
    srv: protocol.Srv,
    addresses: []const std.Io.net.IpAddress,
    from_additional: bool,
};

/// Orders SRV records per RFC 2782 Section 3 (ascending priority, weighted random within each group).
/// When `rng` is `null`, `rt.random` is used.
pub fn order(
    allocator: Allocator,
    records: []const protocol.Record,
    rng: ?std.Random,
) Allocator.Error![]protocol.Record {
    if (records.len == 0) return &.{};
    const random = rng orelse rt.random;

    var by_priority: std.AutoHashMapUnmanaged(u16, std.ArrayList(protocol.Record)) = .empty;
    defer {
        var it = by_priority.valueIterator();
        while (it.next()) |list| list.deinit(allocator);
        by_priority.deinit(allocator);
    }

    var priorities: std.ArrayList(u16) = .empty;
    defer priorities.deinit(allocator);

    for (records) |rec| {
        const srv_data = switch (rec.data) {
            .srv => |s| s,
            else => continue,
        };
        const gop = try by_priority.getOrPut(allocator, srv_data.priority);
        if (!gop.found_existing) {
            gop.value_ptr.* = .empty;
            try priorities.append(allocator, srv_data.priority);
        }
        try gop.value_ptr.append(allocator, rec);
    }

    std.mem.sort(u16, priorities.items, {}, std.sort.asc(u16));

    var result: std.ArrayList(protocol.Record) = .empty;
    errdefer result.deinit(allocator);
    try result.ensureTotalCapacity(allocator, records.len);

    var selection_order: std.ArrayList(usize) = .empty;
    defer selection_order.deinit(allocator);

    for (priorities.items) |priority| {
        const pool = by_priority.getPtr(priority).?;
        while (pool.items.len > 0) {
            var total_weight: u64 = 0;
            for (pool.items) |item| {
                total_weight += item.data.srv.weight;
            }

            const chosen_index: usize = if (total_weight == 0)
                randomBelow(pool.items.len, random)
            else blk: {
                selection_order.clearRetainingCapacity();
                try selection_order.ensureTotalCapacity(allocator, pool.items.len);
                // RFC 2782: place zero-weight entries first so R == 0 can select them.
                for (pool.items, 0..) |item, i| {
                    if (item.data.srv.weight == 0) try selection_order.append(allocator, i);
                }
                for (pool.items, 0..) |item, i| {
                    if (item.data.srv.weight != 0) try selection_order.append(allocator, i);
                }

                const threshold = randomInclusive(total_weight, random);
                var cumulative: u64 = 0;
                var selected = selection_order.items[selection_order.items.len - 1];
                for (selection_order.items) |idx| {
                    cumulative += pool.items[idx].data.srv.weight;
                    if (cumulative >= threshold) {
                        selected = idx;
                        break;
                    }
                }
                break :blk selected;
            };

            try result.append(allocator, pool.orderedRemove(chosen_index));
        }
    }

    return try result.toOwnedSlice(allocator);
}

inline fn randomBelow(upper: u64, rng: std.Random) usize {
    std.debug.assert(upper > 0);
    return @intCast((@as(u128, rng.int(u64)) * @as(u128, upper)) >> 64);
}

inline fn randomInclusive(upper_inclusive: u64, rng: std.Random) u64 {
    std.debug.assert(upper_inclusive < std.math.maxInt(u64));
    return @intCast((@as(u128, rng.int(u64)) * @as(u128, upper_inclusive + 1)) >> 64);
}

/// Applies RFC 2782 dot-target semantics:
/// - Single SRV record with target `"."` returns `error.ServiceUnavailable`.
/// - Multiple SRV records drop any entries with target `"."`.
pub fn applyDotTarget(
    allocator: Allocator,
    records: []const protocol.Record,
) (error{ServiceUnavailable} || Allocator.Error)![]protocol.Record {
    if (records.len == 1) {
        if (records[0].data == .srv and protocol.isRootName(records[0].data.srv.target)) {
            return error.ServiceUnavailable;
        }
    }

    var filtered: std.ArrayList(protocol.Record) = .empty;
    errdefer filtered.deinit(allocator);
    for (records) |rec| {
        if (rec.data == .srv and !protocol.isRootName(rec.data.srv.target)) {
            try filtered.append(allocator, rec);
        }
    }
    return try filtered.toOwnedSlice(allocator);
}

/// Parsed Additional section address mapping and SRV targets still needing lookup.
pub const AdditionalPlan = struct {
    addresses_by_target: std.StringHashMapUnmanaged(std.ArrayList(IpBytes)),
    targets_needing_lookup: []const []const u8,

    pub const IpBytes = union(enum) {
        v4: [4]u8,
        v6: [16]u8,

        pub fn toAddress(self: IpBytes, port: u16) std.Io.net.IpAddress {
            return switch (self) {
                .v4 => |octets| std.Io.net.IpAddress{ .ip4 = .{ .bytes = octets, .port = port } },
                .v6 => |addr| std.Io.net.IpAddress{ .ip6 = .{ .bytes = addr, .port = port } },
            };
        }
    };

    /// Builds an Additional-section lookup plan using `arena`.
    pub fn build(
        arena: Allocator,
        srv_records: []const protocol.Record,
        additionals: []const protocol.Record,
    ) Allocator.Error!AdditionalPlan {
        var map: std.StringHashMapUnmanaged(std.ArrayList(IpBytes)) = .empty;
        for (additionals) |rec| {
            if (rec.class != .in) continue;
            const ip: IpBytes = switch (rec.data) {
                .a => |octets| .{ .v4 = octets },
                .aaaa => |addr| .{ .v6 = addr },
                else => continue,
            };
            const key = try protocol.lowerName(arena, rec.name);
            const gop = try map.getOrPut(arena, key);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(arena, ip);
        }

        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var missing: std.ArrayList([]const u8) = .empty;
        for (srv_records) |rec| {
            if (rec.data != .srv) continue;
            const target = try protocol.lowerName(arena, rec.data.srv.target);
            const existing = map.get(target);
            if (existing == null or existing.?.items.len == 0) {
                if (!seen.contains(target)) {
                    try seen.put(arena, target, {});
                    try missing.append(arena, target);
                }
            }
        }

        return .{
            .addresses_by_target = map,
            .targets_needing_lookup = try missing.toOwnedSlice(arena),
        };
    }
};
