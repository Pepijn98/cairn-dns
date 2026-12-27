//! Linux-only instrumentation. One fixed-size buffer per metric, drained
//! after all client, reader and server threads have joined.
const std = @import("std");
const linux = std.os.linux;

const Metric = enum {
    lookup,
    udp_socket,
    udp_connect,
    fallback,
    setup,
    tcp_socket,
    keepalive,
    tcp_connect,
    reader_spawn,
    reader_entry,
    reader_map,
    reader_tls,
    reader_clone,
    exchange,
    write,
    wait_reply,
    teardown,
    reader_join,
    reader_unmap,
    client_close,
    accept,
    worker_alloc,
    worker_spawn,
    worker_entry,
    worker_map,
    worker_tls,
    worker_clone,
    worker_serve,
    worker_close,
    worker_join,
    worker_unmap,
    worker_free,
    empty_spawn,
    empty_entry,
    empty_map,
    empty_tls,
    empty_clone,
    empty_join,
    empty_unmap,
};
const Buffer = struct {
    count: std.atomic.Value(usize) = .init(0),
    samples: [800]u64 = undefined,
};
var data: [std.meta.fieldNames(Metric).len]Buffer = @splat(.{});
pub threadlocal var role: enum { off, reader, worker, empty } = .off;

pub fn now() u64 {
    var ts: linux.timespec = undefined;
    if (linux.clock_gettime(.MONOTONIC, &ts) != 0) unreachable;
    return @intCast(ts.sec * 1_000_000_000 + ts.nsec);
}

pub fn finish(metric: Metric, start: u64) void {
    const elapsed = now() - start;
    const buf = &data[@backingInt(metric)];
    const i = buf.count.fetchAdd(1, .monotonic);
    buf.samples[i] = elapsed;
}

// Called from the temporary Thread.zig copy on the spawning or joining thread.
pub fn stage(comptime name: []const u8, start: u64) void {
    switch (role) {
        .off => {},
        .reader => finish(@field(Metric, "reader_" ++ name), start),
        .worker => finish(@field(Metric, "worker_" ++ name), start),
        .empty => finish(@field(Metric, "empty_" ++ name), start),
    }
}

pub fn report(out: *std.Io.Writer, callers: usize) !void {
    for (&data, 0..) |*buf, idx| {
        const metric: Metric = @fromBackingInt(@intCast(idx));
        const n = buf.count.load(.monotonic);
        const micro = std.mem.startsWith(u8, @tagName(metric), "empty_");
        if (n != @as(usize, if (micro == (callers == 0)) 800 else 0)) return error.InvalidProbeCount;
        if (n == 0) continue;
        const values = buf.samples[0..n];
        var total: u64 = 0;
        for (values) |v| total += v;
        std.mem.sort(u64, values, {}, std.sort.asc(u64));
        try out.print("NS {d} {s} {d} {d} {d} {d} {d}\n", .{
            callers, @tagName(metric), n, total, values[399], values[759], values[791],
        });
        buf.count.store(0, .monotonic);
    }
    try out.flush();
}

fn entry(start: u64) void {
    finish(.empty_entry, start);
}

pub fn threads(out: *std.Io.Writer) !void {
    role = .empty;
    defer role = .off;
    for (0..800) |_| {
        const begin = now();
        const t = try std.Thread.spawn(.{}, entry, .{begin});
        finish(.empty_spawn, begin);
        const join = now();
        t.join();
        finish(.empty_join, join);
    }
    try report(out, 0);
}
