// Use the same parent to measure both benchmark processes on each OS.
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) return error.MissingCommand;
    var child = try std.process.spawn(init.io, .{
        .argv = args[1..],
        .request_resource_usage_statistics = true,
    });
    defer child.kill(init.io);
    switch (try child.wait(init.io)) {
        .exited => |code| if (code != 0) return error.BenchmarkFailed,
        else => return error.BenchmarkFailed,
    }
    const bytes = child.resource_usage_statistics.getMaxRss() orelse return error.PeakMemoryUnavailable;
    std.debug.print("Peak RSS {d} bytes\n", .{bytes});
}
