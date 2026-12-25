const std = @import("std");
const types = @import("types.zig");
const Message = @import("../protocol.zig").Message;
const Allocator = types.Allocator;
const max_label_len = types.max_label_len;
const max_name_len = types.max_name_len;
const max_compression_offset = types.max_compression_offset;
const ProtocolError = types.ProtocolError;
const Name = types.Name;
const LabelIterator = types.LabelIterator;
const isRootName = types.isRootName;
const Record = types.Record;
const validateTxt = types.validateTxt;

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

pub const PacketWriter = struct {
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

    pub fn writeMessage(self: *PacketWriter, msg: Message) ProtocolError!void {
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
