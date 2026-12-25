//! DNS message API and public wire protocol types.
const std = @import("std");
const types = @import("protocol/types.zig");
const reader = @import("protocol/reader.zig");
const PacketWriter = @import("protocol/writer.zig").PacketWriter;
const frame = @import("protocol/frame.zig");

pub const Reader = reader.Reader;
pub const FrameDecoder = frame.FrameDecoder;
pub const encodeFrame = frame.encodeFrame;
pub const Allocator = types.Allocator;
pub const max_label_len = types.max_label_len;
pub const max_name_len = types.max_name_len;
pub const max_compression_jumps = types.max_compression_jumps;
pub const max_compression_offset = types.max_compression_offset;
pub const header_len = types.header_len;
pub const DecodeMode = types.DecodeMode;
pub const ProtocolError = types.ProtocolError;
pub const Parsed = types.Parsed;
pub const Opcode = types.Opcode;
pub const Rcode = types.Rcode;
pub const Options = types.Options;
pub const Header = types.Header;
pub const RecordType = types.RecordType;
pub const Class = types.Class;
pub const Name = types.Name;
pub const LabelIterator = types.LabelIterator;
pub const namesEqual = types.namesEqual;
pub const isRootName = types.isRootName;
pub const lowerName = types.lowerName;
pub const Question = types.Question;
pub const Mx = types.Mx;
pub const Srv = types.Srv;
pub const Soa = types.Soa;
pub const Txt = types.Txt;
pub const Other = types.Other;
pub const Record = types.Record;
pub const formatIp4 = types.formatIp4;
pub const formatIp6 = types.formatIp6;
pub const ipv4FromU32 = types.ipv4FromU32;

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
        return reader.decode(arena, bytes, mode);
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
