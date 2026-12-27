"""Apply identical probes to the two pinned checkouts and private Zig lib copies."""
from pathlib import Path
import shutil
import sys

repo, lib = map(Path, sys.argv[1:])
src = repo / "src"
client = src / "client"
shutil.copyfile(Path(__file__).with_name("probe.zig"), src / "probe.zig")


def replace(file, old, new):
    text = file.read_text(encoding="utf-8")
    if text.count(old) != 1:
        raise ValueError(f"{file}: expected one occurrence of {old!r}")
    file.write_text(text.replace(old, new), encoding="utf-8", newline="\n")


def around(file, needle, before="", after=""):
    line, = [line for line in file.read_text(encoding="utf-8").splitlines() if needle in line]
    indent = line[:len(line) - len(line.lstrip())]
    lines = [*before.splitlines(), line.strip(), *after.splitlines()]
    replace(file, line + "\n", "".join(indent + s + "\n" for s in lines))


def time_line(file, needle, metric):
    around(file, needle, f"const p_{metric} = probe.now();",
           f"probe.finish(.{metric}, p_{metric});")


# Zig 0.17 renamed both enum conversion builtins.
if not (src / "runtime.zig").exists():
    replace(src / "probe.zig", "@backingInt(metric)", "@intFromEnum(metric)")
    replace(src / "probe.zig", "@fromBackingInt(@intCast(idx))", "@enumFromInt(idx)")

# Limit only the instrumented run to the two 100% fresh-fallback rows.
# The separate stock binary runs the full Phase 1 pool suite.
around(src / "root.zig", "pub const protocol =", after='pub const probe = @import("probe.zig");')
around(repo / "examples/stats.zig", 'const dns = @import("dns");', after="pub const probe = dns.probe;")
pool = repo / "examples/pool_benchmark.zig"
around(pool, 'const dns = @import("dns");', after="const probe = dns.probe;")
around(pool, "const addresses = try batch.", "const p_lookup = probe.now();")
around(pool, "batch.client.allocator.free(addresses);", after="probe.finish(.lookup, p_lookup);")
replace(pool, """        for ([_]usize{ 100, 10, 1 }) |every| {
            for ([_]u16{ 0, 1, 4 }) |limit| {
                if (callers == 1 and limit == 1) continue;
                _ = try trial(allocator, handler, out, callers, every, limit, &samples);
            }
        }
    }""", """        _ = try trial(allocator, handler, out, callers, 1, 0, &samples);
        try probe.report(out, callers);
    }
    try probe.threads(out);""")

for name in ("core", "fallback", "reader", "exchange", "udp_setup"):
    around(client / (name + ".zig"), 'const std = @import("std");',
           after='const probe = @import("../probe.zig");')
udp = client / "udp_setup.zig"
time_line(udp, "const sock = try io.create(server);", "udp_socket")
time_line(udp, "try io.connect(sock, server, deadline);", "udp_connect")

fallback = client / "fallback.zig"
around(fallback, "const tcp = try core.connectWithDeadline",
       "const p_setup = probe.now();\ndefer probe.finish(.fallback, p_setup);")
replace(fallback, "    defer tcp.deinit();", """    probe.finish(.setup, p_setup);
    defer {
        const p_deinit = probe.now();
        tcp.deinit();
        probe.finish(.teardown, p_deinit);
    }
    const p_exchange = probe.now();
    defer probe.finish(.exchange, p_exchange);""")

core = client / "core.zig"
time_line(core, "posix.SOCK.STREAM |", "tcp_socket")
time_line(core, "net.setKeepAlive(sock);", "keepalive")
time_line(core, "connectTcpUntil(sock,", "tcp_connect")
around(core, "self.reader_thread = switch",
       "probe.role = .reader;\ndefer probe.role = .off;\nconst p_reader = probe.now();")
replace(core, ".{ self, fallback_parent != null }", ".{ self, fallback_parent != null, p_reader }")
around(core, "} catch return error.NetworkError;", after="probe.finish(.reader_spawn, p_reader);")
replace(client / "reader.zig", "single_response: bool) void {",
        "single_response: bool, spawned: u64) void {\n    probe.finish(.reader_entry, spawned);")
around(core, "    t.join();",
       "probe.role = .reader;\nconst p_join = probe.now();",
       "probe.finish(.reader_join, p_join);\nprobe.role = .off;")
replace(core, "if (self.socket) |sock| net.closeSocket(sock);", """if (self.socket) |sock| {
                const p_close = probe.now();
                net.closeSocket(sock);
                probe.finish(.client_close, p_close);
            }""")

exchange = client / "exchange.zig"
around(exchange, "writeEncoded(self, encoded, deadline, &pending", "const p_write = probe.now();")
replace(exchange, "    pending.mutex.lock();\n    defer pending.mutex.unlock();\n    while (!pending.done)", """    probe.finish(.write, p_write);
    pending.mutex.lock();
    defer pending.mutex.unlock();
    while (!pending.done)""")
# Includes pending wait and lock reacquisition, up to return from exchange().
around(exchange, "probe.finish(.write,", after="const p_wait = probe.now();\ndefer probe.finish(.wait_reply, p_wait);")

server = src / "server.zig"
around(server, 'const std = @import("std");', after='const probe = @import("probe.zig");')
time_line(server, "const conn_sock = posix.accept", "accept")
around(server, "const worker = self.allocator.create", "const p_alloc = probe.now();")
around(server, "worker.* = .{ .next = self.workers };", after="probe.finish(.worker_alloc, p_alloc);")
around(server, "worker.thread = std.Thread.spawn", "probe.role = .worker;\ndefer probe.role = .off;\nconst p_worker = probe.now();")
replace(server, ".{ self, worker, conn_sock, peer }", ".{ self, worker, conn_sock, peer, p_worker }")
around(server, "self.workers = worker;", "probe.finish(.worker_spawn, p_worker);")
line, = [s for s in server.read_text(encoding="utf-8").splitlines() if "fn handleTcpConn(" in s]
replace(server, line, line.replace(") void {", ", spawned: u64) void {") + """
        probe.finish(.worker_entry, spawned);""")
around(server, "decoder.push(buf[0..n]) catch break;", "const p_serve = probe.now();")
around(server, "net.writeUntil(conn_sock, framed", after="probe.finish(.worker_serve, p_serve);")
replace(server, "defer net.closeSocket(conn_sock);", """defer {
            const p_close = probe.now();
            net.closeSocket(conn_sock);
            probe.finish(.worker_close, p_close);
        }""")
around(server, "worker.thread.join();", "probe.role = .worker;\nconst p_join = probe.now();",
       "probe.finish(.worker_join, p_join);\nprobe.role = .off;\nconst p_free = probe.now();")
around(server, "self.worker_count.fetchSub", after="probe.finish(.worker_free, p_free);")

# Keep the normal mapping, TLS initialization, clone flags, join and unmap.
# Only the disposable std copy used by the probe executable is edited.
thread = lib / "std/Thread.zig"
around(thread, "const mapped = posix.mmap(",
       'const phase2 = @import("root").probe;\nconst p_map = phase2.now();')
around(thread, "var tls_ptr = linux.tls.prepareArea(",
       'phase2.stage("map", p_map);\nconst p_tls = phase2.now();',
       'phase2.stage("tls", p_tls);')
around(thread, "linux.clone(", "const p_clone = phase2.now();")
replace(thread, ".SUCCESS => return Impl{ .thread = &instance.thread },", """.SUCCESS => {
                phase2.stage("clone", p_clone);
                return Impl{ .thread = &instance.thread };
            },""")
replace(thread, "defer posix.munmap(self.thread.mapped);", """defer {
            const phase2 = @import("root").probe;
            const p_unmap = phase2.now();
            posix.munmap(self.thread.mapped);
            phase2.stage("unmap", p_unmap);
        }""")
