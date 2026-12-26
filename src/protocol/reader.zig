const std = @import("std");
const types = @import("types.zig");
const Message = @import("../protocol.zig").Message;
const Allocator = types.Allocator;
const max_name_len = types.max_name_len;
const max_compression_jumps = types.max_compression_jumps;
const max_compression_offset = types.max_compression_offset;
const DecodeMode = types.DecodeMode;
const ProtocolError = types.ProtocolError;
const Options = types.Options;
const Header = types.Header;
const RecordType = types.RecordType;
const Class = types.Class;
const Name = types.Name;
const Question = types.Question;
const Record = types.Record;
const validateTxt = types.validateTxt;

pub fn decode(arena: Allocator, bytes: []const u8, mode: DecodeMode) ProtocolError!Message {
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
        const rec_type: RecordType = @fromBackingInt(@intCast(try self.readInt(u16)));
        const class: Class = @fromBackingInt(@intCast(try self.readInt(u16)));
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
        const rec_type: RecordType = @fromBackingInt(@intCast(try self.readInt(u16)));
        const class: Class = @fromBackingInt(@intCast(try self.readInt(u16)));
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
