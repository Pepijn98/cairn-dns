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

/// A full DNS message. Section counts are derived from slice lengths when encoding.
pub const Message = struct {
    header: Header = .{},
    questions: []const Question = &.{},
    answers: []const Record = &.{},
    authorities: []const Record = &.{},
    additionals: []const Record = &.{},

    /// Decodes a wire-format DNS message into a `Parsed(Message)` owning a single arena.
    pub fn parse(allocator: Allocator, bytes: []const u8) ProtocolError!Parsed(Message) {
        return parseWithMode(allocator, bytes, .strict);
    }

    pub fn parseWithMode(allocator: Allocator, bytes: []const u8, mode: DecodeMode) ProtocolError!Parsed(Message) {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const value = try parseArenaWithMode(arena.allocator(), bytes, mode);
        return .{ .arena = arena, .value = value };
    }

    /// Decodes a wire-format DNS message using a caller-owned arena or allocator.
    pub fn parseArena(arena: Allocator, bytes: []const u8) ProtocolError!Message {
        return parseArenaWithMode(arena, bytes, .strict);
    }

    pub fn parseArenaWithMode(arena: Allocator, bytes: []const u8, mode: DecodeMode) ProtocolError!Message {
        if (bytes.len > std.math.maxInt(u16)) return error.MessageTooLarge;
        var reader = Reader.init(bytes);
        reader.mode = mode;
        const header = try reader.readHeader();

        // Even a root question needs five bytes and a root RR needs eleven.
        const records = @as(usize, header.answer_count) + header.authority_count + header.additional_count;
        if (@as(usize, header.question_count) * 5 + records * 11 > reader.remaining()) return error.TruncatedData;
        try reader.charge(@as(usize, header.question_count) * @sizeOf(Question));
        const questions = try arena.alloc(Question, header.question_count);
        for (questions) |*q| {
            q.* = try reader.readQuestion(arena);
        }

        const answers = try reader.readRecords(arena, header.answer_count);
        const authorities = try reader.readRecords(arena, header.authority_count);
        const additionals = try reader.readRecords(arena, header.additional_count);
        if (mode == .strict and reader.remaining() != 0) return error.InvalidMessage;

        return .{
            .header = header,
            .questions = questions,
            .answers = answers,
            .authorities = authorities,
            .additionals = additionals,
        };
    }

    /// Encodes this message into a newly allocated byte slice.
    pub fn encodeAlloc(self: Message, allocator: Allocator) ProtocolError![]u8 {
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(allocator);
        try buf.ensureTotalCapacity(allocator, 512);
        var writer = PacketWriter{ .buffer = &buf, .allocator = allocator };
        try writer.writeMessage(self);
        return try buf.toOwnedSlice(allocator);
    }

    /// Encodes this message into `dest` with zero heap allocations.
    pub fn encodeInto(self: Message, dest: []u8) ProtocolError![]u8 {
        var buf = std.ArrayList(u8).initBuffer(dest);
        var writer = PacketWriter{ .buffer = &buf, .allocator = null };
        try writer.writeMessage(self);
        return buf.items;
    }

    /// Encodes this message and streams it to `out`.
    pub fn encode(self: Message, out: *std.Io.Writer) (ProtocolError || std.Io.Writer.Error)!void {
        var stack_buf: [512]u8 = undefined;
        const encoded = try self.encodeInto(&stack_buf);
        try out.writeAll(encoded);
    }
};

/// Big-endian DNS wire reader with RFC 1035 decompression and bounds checks.
pub const Reader = struct {
    data: []const u8,
    pos: usize = 0,
    mode: DecodeMode = .strict,
    // Compression offsets have 14 bits. Track only confirmed starts of
    // labels, root terminators and pointers in previously decoded names.
    boundaries: std.StaticBitSet(max_compression_offset + 1) = .initEmpty(),

    /// Logical allocation budget per decoded message, excluding allocator overhead.
    allocation_budget: usize = 4 * 1024 * 1024,

    fn charge(self: *Reader, n: usize) ProtocolError!void {
        if (n > self.allocation_budget) return error.MessageTooLarge;
        self.allocation_budget -= n;
    }

    pub fn init(data: []const u8) Reader {
        return .{ .data = data };
    }

    pub fn remaining(self: *const Reader) usize {
        return self.data.len - self.pos;
    }

    pub fn readInt(self: *Reader, comptime T: type) ProtocolError!T {
        const size = @sizeOf(T);
        if (self.pos + size > self.data.len) return error.TruncatedData;
        const val = std.mem.readInt(T, self.data[self.pos..][0..size], .big);
        self.pos += size;
        return val;
    }

    pub fn readBytes(self: *Reader, len: usize) ProtocolError![]const u8 {
        if (len > self.remaining()) return error.TruncatedData;
        const slice = self.data[self.pos .. self.pos + len];
        self.pos += len;
        return slice;
    }

    pub fn readHeader(self: *Reader) ProtocolError!Header {
        return .{
            .id = try self.readInt(u16),
            .options = Options.fromU16(try self.readInt(u16)),
            .question_count = try self.readInt(u16),
            .answer_count = try self.readInt(u16),
            .authority_count = try self.readInt(u16),
            .additional_count = try self.readInt(u16),
        };
    }

    /// Reads and decompresses a DNS domain name into a single slice allocated from `arena`.
    /// Uses a stack scratch buffer to perform at most one allocation per name.
    pub fn readName(self: *Reader, arena: Allocator) ProtocolError!Name {
        var wire_len: usize = 1;
        var scratch: [2 * max_name_len]u8 = undefined;
        var out_len: usize = 0;

        var cur = self.pos;
        var jumped = false;
        var saved_pos: usize = 0;
        var jumps: usize = 0;

        while (true) {
            if (cur >= self.data.len) return error.TruncatedData;
            const len_byte = self.data[cur];
            cur += 1;

            if (len_byte == 0) {
                break;
            } else if (len_byte >= 64) {
                if ((len_byte & 0xC0) != 0xC0) return error.InvalidLabel;
                if (cur >= self.data.len) return error.TruncatedData;
                const low = self.data[cur];
                cur += 1;

                jumps += 1;
                if (jumps > max_compression_jumps) return error.InvalidCompressionPointer;

                if (!jumped) {
                    saved_pos = cur;
                    jumped = true;
                }

                const offset: usize = (@as(usize, len_byte & 0x3F) << 8) | low;
                if (offset >= self.data.len) return error.InvalidCompressionPointer;
                if (self.mode == .strict and (offset >= cur - 2 or !self.boundaries.isSet(offset))) return error.InvalidCompressionPointer;
                cur = offset;
            } else {
                const len: usize = len_byte;
                if (cur + len > self.data.len) return error.TruncatedData;

                wire_len += 1 + len;
                if (wire_len > max_name_len) return error.InvalidLabel;
                if (out_len > 0) {
                    scratch[out_len] = '.';
                    out_len += 1;
                }
                for (self.data[cur .. cur + len]) |c| {
                    if (c == '.' or c == '\\') {
                        scratch[out_len] = '\\';
                        out_len += 1;
                    }
                    scratch[out_len] = c;
                    out_len += 1;
                }
                cur += len;
            }
        }

        if (self.mode == .strict) {
            // Publish only after the entire name has been checked.
            var start = self.pos;
            while (start <= max_compression_offset) {
                self.boundaries.set(start);
                const len = self.data[start];
                if (len == 0 or len >= 64) break;
                start += 1 + @as(usize, len);
            }
        }
        self.pos = if (jumped) saved_pos else cur;
        if (out_len == 0) return ".";
        try self.charge(out_len);
        return try arena.dupe(u8, scratch[0..out_len]);
    }

    pub fn readQuestion(self: *Reader, arena: Allocator) ProtocolError!Question {
        const name = try self.readName(arena);
        const rec_type: RecordType = @enumFromInt(try self.readInt(u16));
        const class: Class = @enumFromInt(try self.readInt(u16));
        return .{ .name = name, .type = rec_type, .class = class };
    }

    pub fn readRecords(self: *Reader, arena: Allocator, count: u16) ProtocolError![]Record {
        if (count > self.remaining() / 11) return error.TruncatedData;
        try self.charge(@as(usize, count) * @sizeOf(Record));
        const records = try arena.alloc(Record, count);
        for (records) |*rec| {
            rec.* = try self.readRecord(arena);
        }
        return records;
    }

    pub fn readRecord(self: *Reader, arena: Allocator) ProtocolError!Record {
        const name = try self.readName(arena);
        const rec_type: RecordType = @enumFromInt(try self.readInt(u16));
        const class: Class = @enumFromInt(try self.readInt(u16));
        const ttl = try self.readInt(u32);
        const rdlength = try self.readInt(u16);

        const rdata_start = self.pos;
        const rdata_end = rdata_start + rdlength;
        if (rdata_end > self.data.len) return error.TruncatedData;
        defer self.pos = rdata_end;
        try self.charge(rdlength);

        const data: Record.Data = switch (rec_type) {
            .a => blk: {
                if (rdlength != 4) return error.InvalidMessage;
                break :blk .{ .a = self.data[rdata_start..][0..4].* };
            },
            .aaaa => blk: {
                if (rdlength != 16) return error.InvalidMessage;
                break :blk .{ .aaaa = self.data[rdata_start..][0..16].* };
            },
            .ns => .{ .ns = try self.readBoundedName(arena, rdata_end) },
            .cname => .{ .cname = try self.readBoundedName(arena, rdata_end) },
            .ptr => .{ .ptr = try self.readBoundedName(arena, rdata_end) },
            .mx => blk: {
                if (rdlength < 3) return error.TruncatedData;
                const preference = try self.readInt(u16);
                const exchange = try self.readBoundedName(arena, rdata_end);
                break :blk .{ .mx = .{ .preference = preference, .exchange = exchange } };
            },
            .srv => blk: {
                if (rdlength < 7) return error.TruncatedData;
                const priority = try self.readInt(u16);
                const weight = try self.readInt(u16);
                const port = try self.readInt(u16);
                const target = try self.readBoundedName(arena, rdata_end);
                break :blk .{ .srv = .{
                    .priority = priority,
                    .weight = weight,
                    .port = port,
                    .target = target,
                } };
            },
            .soa => blk: {
                const mname = try self.readBoundedName(arena, rdata_end);
                const rname = try self.readBoundedName(arena, rdata_end);
                if (self.pos + 20 > rdata_end) return error.TruncatedData;
                break :blk .{ .soa = .{
                    .mname = mname,
                    .rname = rname,
                    .serial = try self.readInt(u32),
                    .refresh = try self.readInt(u32),
                    .retry = try self.readInt(u32),
                    .expire = try self.readInt(u32),
                    .minimum = try self.readInt(u32),
                } };
            },
            .txt => blk: {
                const raw = self.data[rdata_start..rdata_end];
                try validateTxt(raw);
                break :blk .{ .txt = .{ .bytes = try arena.dupe(u8, raw) } };
            },
            else => .{ .other = .{
                .type = rec_type,
                .data = try arena.dupe(u8, self.data[rdata_start..rdata_end]),
            } },
        };

        if (self.mode == .strict) switch (data) {
            // These variants consume the entire RDATA slice directly.
            .a, .aaaa, .txt, .other => {},
            else => if (self.pos != rdata_end) return error.InvalidMessage,
        };
        return .{
            .name = name,
            .class = class,
            .ttl = ttl,
            .data = data,
        };
    }

    fn readBoundedName(self: *Reader, arena: Allocator, rdata_end: usize) ProtocolError!Name {
        const name = try self.readName(arena);
        if (self.pos > rdata_end) return error.InvalidMessage;
        return name;
    }
};

fn validateTxt(raw: []const u8) ProtocolError!void {
    var pos: usize = 0;
    while (pos < raw.len) {
        const len: usize = raw[pos];
        pos += 1;
        if (pos + len > raw.len) return error.TruncatedData;
        pos += len;
    }
}

/// Zero-allocation DNS name compression table referencing suffixes already written
/// directly in the output wire buffer.
const NameTable = struct {
    offsets: [64]u16 = undefined,
    len: usize = 0,

    fn record(self: *NameTable, offset: usize) void {
        if (self.len < self.offsets.len and offset <= max_compression_offset) {
            self.offsets[self.len] = @intCast(offset);
            self.len += 1;
        }
    }

    fn find(self: *const NameTable, packet: []const u8, suffix: Name) ?u16 {
        for (self.offsets[0..self.len]) |off| {
            if (wireNameMatches(packet, off, suffix)) return off;
        }
        return null;
    }
};

fn wireNameMatches(packet: []const u8, start_offset: usize, domain: Name) bool {
    var pos = start_offset;
    var suffix = domain;
    var jumps: usize = 0;

    while (true) {
        if (pos >= packet.len) return false;
        const len_byte = packet[pos];
        if (len_byte == 0) return suffix.len == 1 and suffix[0] == 0;
        if ((len_byte & 0xC0) == 0xC0) {
            if (pos + 1 >= packet.len) return false;
            jumps += 1;
            if (jumps > 32) return false;
            pos = (@as(usize, len_byte & 0x3F) << 8) | packet[pos + 1];
            continue;
        }
        if (len_byte >= 64) return false;
        const len: usize = len_byte;
        if (pos + 1 + len > packet.len) return false;
        if (suffix[0] != len) return false;
        const expected = suffix[1 .. 1 + len];
        suffix = suffix[1 + len ..];
        if (!std.ascii.eqlIgnoreCase(packet[pos + 1 .. pos + 1 + len], expected)) return false;
        pos += 1 + len;
    }
}

const PacketWriter = struct {
    buffer: *std.ArrayList(u8),
    allocator: ?Allocator,
    names: NameTable = .{},

    fn appendByte(self: *PacketWriter, byte: u8) ProtocolError!void {
        if (self.allocator) |alloc| {
            try self.buffer.append(alloc, byte);
        } else {
            self.buffer.appendBounded(byte) catch return error.MessageTooLarge;
        }
    }

    fn appendSlice(self: *PacketWriter, bytes: []const u8) ProtocolError!void {
        if (self.allocator) |alloc| {
            try self.buffer.appendSlice(alloc, bytes);
        } else {
            self.buffer.appendSliceBounded(bytes) catch return error.MessageTooLarge;
        }
    }

    fn writeInt(self: *PacketWriter, comptime T: type, value: T) ProtocolError!void {
        var bytes: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &bytes, value, .big);
        try self.appendSlice(&bytes);
    }

    fn writeMessage(self: *PacketWriter, msg: Message) ProtocolError!void {
        if (msg.questions.len > std.math.maxInt(u16) or
            msg.answers.len > std.math.maxInt(u16) or
            msg.authorities.len > std.math.maxInt(u16) or
            msg.additionals.len > std.math.maxInt(u16))
        {
            return error.MessageTooLarge;
        }

        try self.writeInt(u16, msg.header.id);
        try self.writeInt(u16, msg.header.options.toU16());
        try self.writeInt(u16, @intCast(msg.questions.len));
        try self.writeInt(u16, @intCast(msg.answers.len));
        try self.writeInt(u16, @intCast(msg.authorities.len));
        try self.writeInt(u16, @intCast(msg.additionals.len));

        for (msg.questions) |q| {
            try self.writeName(q.name);
            try self.writeInt(u16, @intFromEnum(q.type));
            try self.writeInt(u16, @intFromEnum(q.class));
        }

        for (msg.answers) |rec| try self.writeRecord(rec);
        for (msg.authorities) |rec| try self.writeRecord(rec);
        for (msg.additionals) |rec| try self.writeRecord(rec);
    }

    fn writeName(self: *PacketWriter, name: Name) ProtocolError!void {
        return self.writeNameMode(name, true);
    }

    fn writeNameMode(self: *PacketWriter, name: Name, compress: bool) ProtocolError!void {
        // Validate the expanded form before compression can hide an oversized suffix.
        var wire: [max_name_len]u8 = undefined;
        var used: usize = 0;
        var it = LabelIterator.init(name);
        if (!isRootName(name)) while (it.next()) |label| {
            if (label.len == 0 or used >= wire.len - 1) return error.InvalidLabel;
            const start = used;
            used += 1;
            var i: usize = 0;
            while (i < label.len) : (i += 1) {
                if (label[i] == '\\') {
                    i += 1;
                    if (i == label.len or (label[i] != '.' and label[i] != '\\')) return error.InvalidLabel;
                }
                if (used >= wire.len - 1 or used - start > max_label_len) return error.InvalidLabel;
                wire[used] = label[i];
                used += 1;
            }
            wire[start] = @intCast(used - start - 1);
        };
        wire[used] = 0;
        var pos: usize = 0;
        while (pos < used) {
            if (compress) {
                if (self.names.find(self.buffer.items, wire[pos .. used + 1])) |offset| {
                    return self.writeInt(u16, offset | 0xC000);
                }
            }
            self.names.record(self.buffer.items.len);
            const end = pos + 1 + wire[pos];
            try self.appendSlice(wire[pos..end]);
            pos = end;
        }
        try self.appendByte(0);
    }

    fn writeRecord(self: *PacketWriter, rec: Record) ProtocolError!void {
        try self.writeName(rec.name);
        try self.writeInt(u16, @intFromEnum(rec.data.recordType()));
        try self.writeInt(u16, @intFromEnum(rec.class));
        try self.writeInt(u32, rec.ttl);

        const len_offset = self.buffer.items.len;
        try self.writeInt(u16, 0);

        switch (rec.data) {
            .a => |octets| try self.appendSlice(&octets),
            .aaaa => |addr| try self.appendSlice(&addr),
            .ns => |target| try self.writeName(target),
            .cname => |target| try self.writeName(target),
            .ptr => |target| try self.writeName(target),
            .mx => |mx| {
                try self.writeInt(u16, mx.preference);
                try self.writeName(mx.exchange);
            },
            .srv => |s| {
                try self.writeInt(u16, s.priority);
                try self.writeInt(u16, s.weight);
                try self.writeInt(u16, s.port);
                try self.writeNameMode(s.target, false); // RFC 2782
            },
            .soa => |soa| {
                try self.writeName(soa.mname);
                try self.writeName(soa.rname);
                try self.writeInt(u32, soa.serial);
                try self.writeInt(u32, soa.refresh);
                try self.writeInt(u32, soa.retry);
                try self.writeInt(u32, soa.expire);
                try self.writeInt(u32, soa.minimum);
            },
            .txt => |txt| {
                try validateTxt(txt.bytes);
                try self.appendSlice(txt.bytes);
            },
            .other => |o| try self.appendSlice(o.data),
        }

        const rdata_len = self.buffer.items.len - (len_offset + 2);
        if (rdata_len > std.math.maxInt(u16)) return error.MessageTooLarge;
        std.mem.writeInt(u16, self.buffer.items[len_offset..][0..2], @intCast(rdata_len), .big);
    }
};

/// Encodes a DNS payload with a 2-byte big-endian TCP length prefix (RFC 1035 §4.2.2).
pub fn encodeFrame(allocator: Allocator, payload: []const u8) ProtocolError![]u8 {
    if (payload.len > std.math.maxInt(u16)) return error.MessageTooLarge;
    const out = try allocator.alloc(u8, 2 + payload.len);
    std.mem.writeInt(u16, out[0..2], @intCast(payload.len), .big);
    @memcpy(out[2..], payload);
    return out;
}

/// Stateful streaming decoder for 2-byte length-prefixed TCP DNS frames.
pub const FrameDecoder = struct {
    allocator: Allocator,
    buf: std.ArrayList(u8) = .empty,
    read_pos: usize = 0,

    pub fn init(allocator: Allocator) FrameDecoder {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *FrameDecoder) void {
        self.buf.deinit(self.allocator);
    }

    pub fn push(self: *FrameDecoder, bytes: []const u8) Allocator.Error!void {
        if (self.read_pos > 0 and self.read_pos == self.buf.items.len) {
            self.buf.clearRetainingCapacity();
            self.read_pos = 0;
        } else if (self.read_pos > 4096) {
            const rem = self.buf.items[self.read_pos..];
            std.mem.copyForwards(u8, self.buf.items[0..rem.len], rem);
            self.buf.shrinkRetainingCapacity(rem.len);
            self.read_pos = 0;
        }
        try self.buf.appendSlice(self.allocator, bytes);
    }

    /// Pops the next complete frame into `out_allocator`, or returns `null` if more data is needed.
    pub fn next(self: *FrameDecoder, out_allocator: Allocator) Allocator.Error!?[]u8 {
        const avail = self.buf.items[self.read_pos..];
        if (avail.len < 2) return null;
        const frame_len: usize = std.mem.readInt(u16, avail[0..2], .big);
        if (avail.len < 2 + @as(usize, frame_len)) return null;

        const payload = try out_allocator.dupe(u8, avail[2 .. 2 + frame_len]);
        self.read_pos += 2 + @as(usize, frame_len);
        if (self.read_pos == self.buf.items.len) {
            self.buf.clearRetainingCapacity();
            self.read_pos = 0;
        }
        return payload;
    }
};
