const std = @import("std");
const types = @import("types.zig");
const Allocator = types.Allocator;
const ProtocolError = types.ProtocolError;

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
