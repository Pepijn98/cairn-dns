//! Synchronous primitives for the library's native threads. No async tasks
//! are submitted to this backend. Cancellation remains owned by DNS operations.
const std = @import("std");
const Io = std.Io;
var backend: Io.Threaded = .init_single_threaded;
pub const io = backend.io();
const source = std.Random.IoSource{ .io = io };
pub const random = source.interface();

pub fn now() Io.Timestamp {
    return Io.Clock.awake.now(io);
}

pub fn elapsed(start: Io.Timestamp, end: Io.Timestamp) u64 {
    return std.math.lossyCast(u64, start.durationTo(end).nanoseconds);
}

pub fn sleep(ns: u64) void {
    const prev = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(prev);
    io.sleep(.fromNanoseconds(ns), .awake) catch unreachable;
}

pub const Mutex = struct {
    inner: Io.Mutex = .init,

    pub fn lock(self: *Mutex) void {
        self.inner.lockUncancelable(io);
    }

    pub fn tryLock(self: *Mutex) bool {
        return self.inner.tryLock();
    }

    pub fn unlock(self: *Mutex) void {
        self.inner.unlock(io);
    }
};

pub const Condition = struct {
    inner: Io.Condition = .init,

    pub fn wait(self: *Condition, mutex: *Mutex) void {
        self.inner.waitUncancelable(io, &mutex.inner);
    }

    pub fn timedWait(self: *Condition, mutex: *Mutex, ns: u64) error{Timeout}!void {
        const prev = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(prev);
        self.inner.waitTimeout(io, &mutex.inner, timeout(ns)) catch |err| switch (err) {
            error.Canceled => unreachable,
            error.Timeout => return error.Timeout,
        };
    }

    pub fn signal(self: *Condition) void {
        self.inner.signal(io);
    }

    pub fn broadcast(self: *Condition) void {
        self.inner.broadcast(io);
    }
};

pub fn timeout(ns: u64) Io.Timeout {
    return .{ .duration = .{ .raw = .fromNanoseconds(ns), .clock = .awake } };
}
