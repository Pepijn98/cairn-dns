//! Typed lookups, DNS status checks and CNAME filtering.
const std = @import("std");
const fallback = @import("fallback.zig");
const exchange = @import("exchange.zig");
const core = @import("core.zig");
const protocol = @import("../protocol.zig");
const net = @import("../net.zig");
const Client = core.Client;
const Error = core.Error;
const Operation = core.Operation;
const meter = core.meter;
const operation = core.operation;

/// Keep raw query semantics intact. Only typed lookups interpret DNS status.
fn lookup(self: *Client, host: protocol.Name, kind: protocol.RecordType) Error!protocol.Parsed(protocol.Message) {
    return lookupUntil(self, host, kind, operation(self));
}

pub fn lookupUntil(self: *Client, host: protocol.Name, kind: protocol.RecordType, op: Operation) Error!protocol.Parsed(protocol.Message) {
    var request = meter(self).begin(kind);
    const result = lookupResponse(self, host, kind, op, &request) catch |err| {
        request.fail(err);
        return err;
    };
    request.finish(.ok);
    return result;
}

fn lookupResponse(self: *Client, host: protocol.Name, kind: protocol.RecordType, op: Operation, request: *@import("../stats.zig").Request) Error!protocol.Parsed(protocol.Message) {
    try op.check();
    var resp = try exchange.queryMessage(self, host, kind, .{ .operation = op });
    if (resp.value.header.options.tc and self.transport == .udp and !self.is_multicast) {
        resp.deinit();
        try op.check();
        request.startFallback();
        resp = try fallback.retry(self, host, kind, op);
    }
    errdefer resp.deinit();
    try op.check();
    const flags = resp.value.header.options;
    if (flags.tc) return error.TruncatedResponse;
    switch (flags.rcode) {
        .no_error => {},
        .name_error => return error.NameError,
        .server_failure => return error.ServerFailure,
        .refused => return error.Refused,
        .format_error => return error.FormatError,
        .not_implemented => return error.NotImplemented,
        else => return error.ResponseError,
    }
    var owner = host;
    for (0..16) |_| {
        for (resp.value.answers) |rec| {
            if (rec.class == .in and rec.data == .cname and protocol.namesEqual(owner, rec.name)) {
                owner = rec.data.cname;
                break;
            }
        } else break;
    } else return error.InvalidMessage;
    var filtered: std.ArrayList(protocol.Record) = .empty;
    for (resp.value.answers) |rec| {
        if (rec.class == .in and rec.data.recordType() == kind and protocol.namesEqual(owner, rec.name))
            try filtered.append(resp.arena.allocator(), rec);
    }
    resp.value.answers = filtered.items;
    return resp;
}

/// Resolves A records for `host` into socket addresses with `port`.
/// Caller owns the returned slice and frees it with `allocator.free`.
pub fn lookupA(self: *Client, host: protocol.Name, port: u16) Error![]std.Io.net.IpAddress {
    var resp = try lookup(self, host, .a);
    defer resp.deinit();

    var out: std.ArrayList(std.Io.net.IpAddress) = .empty;
    errdefer out.deinit(self.allocator);
    for (resp.value.answers) |rec| {
        if (rec.data == .a) {
            try out.append(self.allocator, std.Io.net.IpAddress{ .ip4 = .{ .bytes = rec.data.a, .port = port } });
        }
    }
    return try out.toOwnedSlice(self.allocator);
}

/// Resolves AAAA records for `host` into socket addresses with `port`.
/// Caller owns the returned slice and frees it with `allocator.free`.
pub fn lookupAaaa(self: *Client, host: protocol.Name, port: u16) Error![]std.Io.net.IpAddress {
    var resp = try lookup(self, host, .aaaa);
    defer resp.deinit();

    var out: std.ArrayList(std.Io.net.IpAddress) = .empty;
    errdefer out.deinit(self.allocator);
    for (resp.value.answers) |rec| {
        if (rec.data == .aaaa) {
            try out.append(self.allocator, std.Io.net.IpAddress{ .ip6 = .{ .bytes = rec.data.aaaa, .port = port } });
        }
    }
    return try out.toOwnedSlice(self.allocator);
}

/// Returns raw SRV records as received without RFC 2782 ordering or dot-target handling.
pub fn lookupSrv(self: *Client, host: protocol.Name) Error!protocol.Parsed([]protocol.Srv) {
    var resp = try lookup(self, host, .srv);
    errdefer resp.deinit();
    const aa = resp.arena.allocator();

    var out: std.ArrayList(protocol.Srv) = .empty;
    for (resp.value.answers) |rec| {
        if (rec.data == .srv) try out.append(aa, rec.data.srv);
    }
    return .{ .arena = resp.arena, .value = try out.toOwnedSlice(aa) };
}

/// Requests NS records for `domain`.
pub fn lookupNs(self: *Client, domain: protocol.Name) Error!protocol.Parsed([]protocol.Name) {
    var resp = try lookup(self, domain, .ns);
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
    var resp = try lookup(self, domain, .soa);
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
    const addr = std.Io.net.Ip4Address.parse(ip, 0) catch return error.InvalidIpAddress;
    var buf: [64]u8 = undefined;
    const domain = net.formatReverseIpv4(&buf, addr.bytes);
    return lookupPtr(self, domain);
}

/// Requests PTR records for an IPv6 address string (standard or compressed).
pub fn reverseIpv6(self: *Client, ip: []const u8) Error!protocol.Parsed([]protocol.Name) {
    const addr = std.Io.net.Ip6Address.parse(ip, 0) catch return error.InvalidIpAddress;
    var buf: [72]u8 = undefined;
    const domain = net.formatReverseIpv6(&buf, addr.bytes);
    return lookupPtr(self, domain);
}

fn lookupPtr(self: *Client, domain: protocol.Name) Error!protocol.Parsed([]protocol.Name) {
    var resp = try lookup(self, domain, .ptr);
    errdefer resp.deinit();
    const aa = resp.arena.allocator();

    var out: std.ArrayList(protocol.Name) = .empty;
    for (resp.value.answers) |rec| {
        if (rec.data == .ptr) try out.append(aa, rec.data.ptr);
    }
    return .{ .arena = resp.arena, .value = try out.toOwnedSlice(aa) };
}
