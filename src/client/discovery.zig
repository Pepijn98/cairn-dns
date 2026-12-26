//! SRV target resolution and ordered connection attempts under one operation.
const std = @import("std");
const core = @import("core.zig");
const protocol = @import("../protocol.zig");
const srv = @import("../srv.zig");
const Client = core.Client;
const Error = core.Error;
const Operation = core.Operation;
const operation = core.operation;
const typed = @import("lookup.zig");

/// Performs full RFC 2782 SRV resolution:
/// dot-target semantics, priority+weighted ordering, Additional A/AAAA consumption,
/// and fallback A/AAAA lookups for missing targets.
pub fn resolveSrv(
    self: *Client,
    host: protocol.Name,
) (Error || error{ServiceUnavailable})!protocol.Parsed([]srv.Resolved) {
    return resolveSrvUntil(self, host, operation(self));
}

fn resolveSrvUntil(self: *Client, host: protocol.Name, op: Operation) (Error || error{ServiceUnavailable})!protocol.Parsed([]srv.Resolved) {
    var resp = try typed.lookupUntil(self, host, .srv, op);
    defer resp.deinit();
    const policy = self.srv_policy;
    if (resp.value.answers.len > policy.max_targets) return error.ServiceLimit;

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

    var remaining = policy.max_addresses;
    for (plan.targets_needing_lookup) |target| {
        var a_resp = try typed.lookupUntil(self, target, .a, op);
        defer a_resp.deinit();
        var aaaa_resp = try typed.lookupUntil(self, target, .aaaa, op);
        defer aaaa_resp.deinit();

        const added = a_resp.value.answers.len + aaaa_resp.value.answers.len;
        if (added > remaining) return error.ServiceLimit;
        remaining -= added;
        const gop = try plan.addresses_by_target.getOrPut(aa, target);
        if (!gop.found_existing) gop.value_ptr.* = .empty;

        for (a_resp.value.answers) |rec| {
            if (rec.data == .a) try gop.value_ptr.append(aa, .{ .v4 = rec.data.a });
        }
        for (aaaa_resp.value.answers) |rec| {
            if (rec.data == .aaaa) try gop.value_ptr.append(aa, .{ .v6 = rec.data.aaaa });
        }
    }

    var count: usize = 0;
    var resolved: std.ArrayList(srv.Resolved) = .empty;
    try resolved.ensureTotalCapacity(aa, ordered.len);
    for (ordered) |rec| {
        const target_key = try protocol.lowerName(aa, rec.data.srv.target);
        var addrs: std.ArrayList(std.Io.net.IpAddress) = .empty;
        if (plan.addresses_by_target.get(target_key)) |list| {
            for (list.items) |ip| {
                try op.check();
                if (count >= policy.max_addresses) return error.ServiceLimit;
                const dest = ip.toAddress(rec.data.srv.port);
                if (!policy.permits(rec.data.srv.target, dest)) return error.DestinationDenied;
                try addrs.append(aa, dest);
                count += 1;
            }
        }
        try resolved.append(aa, .{
            .record = rec,
            .srv = rec.data.srv,
            .addresses = try addrs.toOwnedSlice(aa),
            .from_additional = from_additional.contains(target_key),
        });
    }

    try op.check();
    return .{ .arena = arena, .value = try resolved.toOwnedSlice(aa) };
}

/// Resolves SRV records and tries connecting to each resolved address in RFC 2782 order.
pub fn srvConnect(
    self: *Client,
    comptime Result: type,
    host: protocol.Name,
    ctx: anytype,
    comptime connector: anytype,
    out_last_error: ?*?anyerror,
) srv.Error!Result {
    const op = operation(self);
    var resolved = resolveSrvUntil(self, host, op) catch |err| switch (err) {
        error.ServiceUnavailable => return error.ServiceUnavailable,
        error.ServiceLimit => return error.ServiceLimit,
        error.DestinationDenied => return error.DestinationDenied,
        error.Cancelled => return error.Cancelled,
        error.Timeout => return error.Timeout,
        else => {
            if (out_last_error) |p| p.* = err;
            return error.ConnectFailed;
        },
    };
    defer resolved.deinit();

    var attempts: usize = 0;
    var last: ?anyerror = null;
    defer if (out_last_error) |out| {
        out.* = last;
    };
    for (resolved.value) |item| {
        for (item.addresses) |addr| {
            try op.check();
            if (attempts >= self.srv_policy.max_attempts) return error.ServiceLimit;
            attempts += 1;
            // Existing two-argument connectors remain supported. New
            // connectors can use the operation to bound their own I/O.
            const signature = switch (@typeInfo(@TypeOf(connector))) {
                .pointer => |p| @typeInfo(p.child).@"fn",
                .@"fn" => |f| f,
                else => @compileError("expected an SRV connector function"),
            };
            const attempt = if (signature.param_types.len == 3)
                connector(ctx, addr, op)
            else
                connector(ctx, addr);
            if (attempt) |value| return value else |err| last = err;
            try op.check();
        }
    }
    return if (attempts == 0) error.NoRecords else error.ConnectFailed;
}

/// Tries connecting to each address in order until one succeeds.
pub fn connectInOrder(
    comptime Result: type,
    addresses: []const std.Io.net.IpAddress,
    ctx: anytype,
    comptime connector: fn (@TypeOf(ctx), std.Io.net.IpAddress) anyerror!Result,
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
