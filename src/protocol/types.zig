const std = @import("std");

pub const Allocator = std.mem.Allocator;

pub const max_label_len: usize = 63;
pub const max_name_len: usize = 255;
pub const max_compression_jumps: usize = 128;
pub const max_compression_offset: usize = 0x3FFF;
pub const header_len: usize = 12;

pub const DecodeMode = enum { strict, compatible };

pub const ProtocolError = error{
    InvalidMessage,
    InvalidLabel,
    InvalidCompressionPointer,
    TruncatedData,
    MessageTooLarge,
    OutOfMemory,
};

/// Owns a decoded value along with the single arena that backs all of its slices
/// (mirrors `std.json.Parsed`). Call `deinit()` once to release all memory.
pub fn Parsed(comptime T: type) type {
    return struct {
        arena: std.heap.ArenaAllocator,
        value: T,

        const Self = @This();

        pub fn deinit(self: *Self) void {
            self.arena.deinit();
        }
    };
}

/// DNS header operation code (RFC 1035 §4.1.1).
pub const Opcode = enum(u4) {
    query = 0,
    iquery = 1,
    status = 2,
    _,
};

/// DNS header response code (RFC 1035 §4.1.1).
pub const Rcode = enum(u4) {
    no_error = 0,
    format_error = 1,
    server_failure = 2,
    name_error = 3,
    not_implemented = 4,
    refused = 5,
    _,
};

/// Flags and codes packed into the 16-bit DNS header options field (RFC 1035 §4.1.1).
pub const Options = packed struct(u16) {
    rcode: Rcode = .no_error,
    /// Checking Disabled (also used for mDNS unauthenticated data acceptable).
    cd: bool = false,
    /// Authentic Data.
    ad: bool = false,
    /// Reserved zero bit.
    z: bool = false,
    /// Recursion Available.
    ra: bool = false,
    /// Recursion Desired.
    rd: bool = false,
    /// Message was truncated.
    tc: bool = false,
    /// Authoritative Answer.
    aa: bool = false,
    opcode: Opcode = .query,
    /// `false` for query, `true` for response.
    qr: bool = false,

    pub fn toU16(self: Options) u16 {
        return @bitCast(self);
    }

    pub fn fromU16(raw: u16) Options {
        return @bitCast(raw);
    }

    pub fn isQuestion(self: Options) bool {
        return !self.qr;
    }

    pub fn merge(self: Options, extra: Options) Options {
        return fromU16(self.toU16() | extra.toU16());
    }
};

/// Fixed 12-byte DNS message header.
pub const Header = struct {
    id: u16 = 0,
    options: Options = .{},
    question_count: u16 = 0,
    answer_count: u16 = 0,
    authority_count: u16 = 0,
    additional_count: u16 = 0,
};

/// IANA DNS resource record type.
pub const RecordType = enum(u16) {
    a = 1,
    ns = 2,
    md = 3,
    mf = 4,
    cname = 5,
    soa = 6,
    mb = 7,
    mg = 8,
    mr = 9,
    null = 10,
    wks = 11,
    ptr = 12,
    hinfo = 13,
    minfo = 14,
    mx = 15,
    txt = 16,
    aaaa = 28,
    srv = 33,

    // Question-exclusive types
    axfr = 252,
    mailb = 253,
    maila = 254,
    any = 255,
    _,
};

/// DNS resource record class.
pub const Class = enum(u16) {
    in = 1,
    ch = 3,
    hs = 4,
    _,
};

/// Canonical dot-separated domain name (`"example.com"`, or `"."` for root).
pub const Name = []const u8;

/// Zero-allocation iterator over the non-empty labels of a dot-separated domain name.
pub const LabelIterator = struct {
    rest: []const u8,

    pub fn init(name: Name) LabelIterator {
        return .{ .rest = name };
    }

    /// Returned labels retain presentation escapes.
    pub fn next(self: *LabelIterator) ?[]const u8 {
        if (self.rest.len == 0) return null;
        var i: usize = 0;
        while (i < self.rest.len) : (i += 1) {
            if (self.rest[i] == '\\' and i + 1 < self.rest.len) {
                i += 1;
                continue;
            }
            if (self.rest[i] == '.') break;
        }
        const label = self.rest[0..i];
        self.rest = self.rest[@min(i + 1, self.rest.len)..];
        return label;
    }
};

fn withoutRoot(name: Name) Name {
    if (name.len == 0 or name[name.len - 1] != '.') return name;
    var i = name.len - 1;
    while (i > 0 and name[i - 1] == '\\') i -= 1;
    return if ((name.len - 1 - i) % 2 == 0) name[0 .. name.len - 1] else name;
}

pub fn namesEqual(a: Name, b: Name) bool {
    const trimmed_a = withoutRoot(a);
    const trimmed_b = withoutRoot(b);
    return std.ascii.eqlIgnoreCase(trimmed_a, trimmed_b);
}

/// Returns true when `name` represents the DNS root (`"."` or `""`).
pub fn isRootName(name: Name) bool {
    return name.len == 0 or std.mem.eql(u8, name, ".");
}

/// Copies `name` in lowercase (without trailing dots) into `allocator`.
pub fn lowerName(allocator: Allocator, name: Name) Allocator.Error![]u8 {
    const trimmed = withoutRoot(name);
    const out = try allocator.alloc(u8, trimmed.len);
    for (trimmed, 0..) |c, i| {
        out[i] = std.ascii.toLower(c);
    }
    return out;
}

/// A single entry in the DNS question section.
pub const Question = struct {
    name: Name,
    type: RecordType,
    class: Class = .in,
};

/// Mail exchange (MX) record data.
pub const Mx = struct {
    preference: u16,
    exchange: Name,
};

/// Service (SRV) record data (RFC 2782).
pub const Srv = struct {
    priority: u16,
    weight: u16,
    port: u16,
    target: Name,
};

/// Start of Authority (SOA) record data (RFC 1035 §3.3.13).
pub const Soa = struct {
    mname: Name,
    rname: Name,
    serial: u32,
    refresh: u32,
    retry: u32,
    expire: u32,
    minimum: u32,
};

/// Text (TXT) record data backed directly by RFC 1035 length-prefixed character strings.
pub const Txt = struct {
    bytes: []const u8,

    pub const empty: Txt = .{ .bytes = &.{} };

    pub const Iterator = struct {
        bytes: []const u8,
        pos: usize = 0,

        pub fn next(self: *Iterator) ?[]const u8 {
            if (self.pos >= self.bytes.len) return null;
            const len: usize = self.bytes[self.pos];
            self.pos += 1;
            if (self.pos + len > self.bytes.len) {
                self.pos = self.bytes.len;
                return null;
            }
            const slice = self.bytes[self.pos .. self.pos + len];
            self.pos += len;
            return slice;
        }
    };

    pub fn iterator(self: Txt) Iterator {
        return .{ .bytes = self.bytes };
    }

    /// Returns the value of the first exact `key=value` character string matching `key`.
    pub fn get(self: Txt, key: []const u8) ?[]const u8 {
        var it = self.iterator();
        while (it.next()) |entry| {
            var parts = std.mem.tokenizeScalar(u8, entry, '=');
            const k = parts.next() orelse continue;
            const v = parts.next() orelse continue;
            if (parts.next() != null) continue;
            if (std.mem.eql(u8, k, key)) return v;
        }
        return null;
    }

    /// Encodes strings into RFC 1035 TXT wire format inside `buf`.
    pub fn encodeBuf(buf: []u8, strings: []const []const u8) ProtocolError!Txt {
        var pos: usize = 0;
        for (strings) |s| {
            if (s.len > 255 or pos + 1 + s.len > buf.len) return error.MessageTooLarge;
            buf[pos] = @intCast(s.len);
            pos += 1;
            @memcpy(buf[pos .. pos + s.len], s);
            pos += s.len;
        }
        return .{ .bytes = buf[0..pos] };
    }

    /// Encodes strings into RFC 1035 TXT wire format allocated from `allocator`.
    pub fn encodeAlloc(allocator: Allocator, strings: []const []const u8) ProtocolError!Txt {
        var total: usize = 0;
        for (strings) |s| {
            if (s.len > 255) return error.MessageTooLarge;
            total += 1 + s.len;
        }
        const out = try allocator.alloc(u8, total);
        return encodeBuf(out, strings);
    }
};

/// Opaque RDATA for unsupported or custom record types.
pub const Other = struct {
    type: RecordType,
    data: []const u8,
};

/// A DNS resource record. `data`'s active tag determines the wire record type.
pub const Record = struct {
    name: Name,
    class: Class = .in,
    ttl: u32 = 0,
    data: Data,

    pub const Data = union(enum) {
        a: [4]u8,
        aaaa: [16]u8,
        ns: Name,
        cname: Name,
        ptr: Name,
        mx: Mx,
        txt: Txt,
        srv: Srv,
        soa: Soa,
        other: Other,

        pub fn recordType(self: Data) RecordType {
            return switch (self) {
                .a => .a,
                .aaaa => .aaaa,
                .ns => .ns,
                .cname => .cname,
                .ptr => .ptr,
                .mx => .mx,
                .txt => .txt,
                .srv => .srv,
                .soa => .soa,
                .other => |o| o.type,
            };
        }
    };

    pub fn format(self: Record, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{s} {d} {s} ", .{ self.name, self.ttl, @tagName(self.class) });
        switch (self.data) {
            .a => |octets| try w.print("A {d}.{d}.{d}.{d}", .{ octets[0], octets[1], octets[2], octets[3] }),
            .aaaa => |addr| {
                try w.writeAll("AAAA ");
                try formatIp6(addr, w);
            },
            .ns => |target| try w.print("NS {s}", .{target}),
            .cname => |target| try w.print("CNAME {s}", .{target}),
            .ptr => |target| try w.print("PTR {s}", .{target}),
            .mx => |mx| try w.print("MX {d} {s}", .{ mx.preference, mx.exchange }),
            .srv => |s| try w.print("SRV {d} {d} {d} {s}", .{ s.priority, s.weight, s.port, s.target }),
            .soa => |soa| try w.print("SOA {s} {s} {d}", .{ soa.mname, soa.rname, soa.serial }),
            .txt => try w.writeAll("TXT"),
            .other => |o| try w.print("TYPE{d} ({d} bytes)", .{ @intFromEnum(o.type), o.data.len }),
        }
    }
};

/// Formats an IPv4 address in dotted-quad form into `w`.
pub fn formatIp4(octets: [4]u8, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.print("{d}.{d}.{d}.{d}", .{ octets[0], octets[1], octets[2], octets[3] });
}

/// Formats an IPv6 address in canonical full lowercase expanded form into `w`.
pub fn formatIp6(a: [16]u8, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.print(
        "{x:0>2}{x:0>2}:{x:0>2}{x:0>2}:{x:0>2}{x:0>2}:{x:0>2}{x:0>2}:{x:0>2}{x:0>2}:{x:0>2}{x:0>2}:{x:0>2}{x:0>2}:{x:0>2}{x:0>2}",
        .{
            a[0],  a[1],  a[2],  a[3],
            a[4],  a[5],  a[6],  a[7],
            a[8],  a[9],  a[10], a[11],
            a[12], a[13], a[14], a[15],
        },
    );
}

/// Converts a host-order `u32` (such as `0x7F000001`) into network-order IPv4 octets.
pub fn ipv4FromU32(value: u32) [4]u8 {
    return .{
        @intCast((value >> 24) & 0xff),
        @intCast((value >> 16) & 0xff),
        @intCast((value >> 8) & 0xff),
        @intCast(value & 0xff),
    };
}

pub fn validateTxt(raw: []const u8) ProtocolError!void {
    var pos: usize = 0;
    while (pos < raw.len) {
        const len: usize = raw[pos];
        pos += 1;
        if (pos + len > raw.len) return error.TruncatedData;
        pos += len;
    }
}
