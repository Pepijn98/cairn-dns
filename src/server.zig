const std = @import("std");
const posix = std.posix;
const protocol = @import("protocol.zig");
const net = @import("net.zig");

pub const Allocator = std.mem.Allocator;

pub const Transport = enum {
    udp,
    tcp,
};

pub const RequestContext = struct {
    remote_address: std.net.Address,
    transport: Transport,
    running: ?*const std.atomic.Value(bool) = null,

    /// Valid only during handle(). Long-running handlers should poll this
    /// flag and use bounded waits for any external work.
    pub fn cancelled(self: RequestContext) bool {
        const flag = self.running orelse return false;
        return !flag.load(.acquire);
    }
};

/// Query handler interface (matches `std.Random.init` style).
/// Must be safe to invoke concurrently from multiple worker threads.
pub const Handler = struct {
    ptr: *anyopaque,
    queryFn: *const fn (
        ptr: *anyopaque,
        arena: Allocator,
        query: protocol.Message,
        ctx: RequestContext,
    ) anyerror!protocol.Message,

    pub fn init(
        pointer: anytype,
        comptime func: fn (@TypeOf(pointer), Allocator, protocol.Message, RequestContext) anyerror!protocol.Message,
    ) Handler {
        const Ptr = @TypeOf(pointer);
        const gen = struct {
            fn call(ptr: *anyopaque, arena: Allocator, query: protocol.Message, ctx: RequestContext) anyerror!protocol.Message {
                const self: Ptr = @ptrCast(@alignCast(ptr));
                return func(self, arena, query, ctx);
            }
        };
        return .{ .ptr = pointer, .queryFn = gen.call };
    }

    pub fn handle(
        self: Handler,
        arena: Allocator,
        query: protocol.Message,
        ctx: RequestContext,
    ) anyerror!protocol.Message {
        return self.queryFn(self.ptr, arena, query, ctx);
    }
};

pub const Config = struct {
    host: []const u8 = "127.0.0.1",
    port: u16 = 53,
    udp: bool = true,
    tcp: bool = true,
    max_udp_size: usize = 512,
    /// Global fixed window, counted before decoding. Zero drops all packets.
    max_udp_requests_per_second: usize = 1000,
    max_tcp_connections: usize = 128,
    tcp_idle_timeout_ms: u64 = 10_000,
    tcp_write_timeout_ms: u64 = 5_000,
};

const poll_interval_ms: i32 = 25;

/// Threaded UDP/TCP DNS server dispatching incoming queries to a `Handler`.
pub const Server = struct {
    allocator: Allocator,
    config: Config,
    handler: Handler,

    udp_socket: ?posix.socket_t = null,
    tcp_socket: ?posix.socket_t = null,
    udp_port: ?u16 = null,
    tcp_port: ?u16 = null,

    running: std.atomic.Value(bool) = .init(false),
    udp_thread: ?std.Thread = null,
    tcp_thread: ?std.Thread = null,

    workers: ?*Worker = null,
    worker_count: std.atomic.Value(usize) = .init(0),

    // Only the accept loop owns the list. Worker nodes stay at stable
    // addresses until their threads have been joined.
    const Worker = struct {
        thread: std.Thread = undefined,
        done: std.atomic.Value(bool) = .init(false),
        next: ?*Worker = null,
    };
    /// Number of occupied slots, including workers awaiting cleanup.
    pub fn tcpWorkerCount(self: *const Server) usize {
        return self.worker_count.load(.acquire);
    }

    pub fn init(allocator: Allocator, config: Config, handler: Handler) Server {
        return .{
            .allocator = allocator,
            .config = config,
            .handler = handler,
        };
    }

    pub fn start(self: *Server) !void {
        if (self.running.load(.acquire)) return;
        self.running.store(true, .release);
        errdefer {
            self.stop();
            self.udp_port = null;
            self.tcp_port = null;
        }

        self.udp_port = null;
        self.tcp_port = null;
        var addr = try std.net.Address.parseIp(self.config.host, self.config.port);
        // Ephemeral port availability is independent across transports.
        const attempts: usize = if (self.config.port == 0 and self.config.udp and self.config.tcp) 32 else 1;
        for (0..attempts) |i| {
            self.bindSockets(addr) catch |err| switch (err) {
                error.AddressInUse, error.AccessDenied => {
                    if (i + 1 == attempts) return err;
                    // Windows can assign consecutive TCP ports inside a UDP
                    // exclusion larger than our retry budget. Sample the
                    // dynamic port range independently after the first bind.
                    if (net.is_windows) {
                        addr.setPort(std.crypto.random.intRangeAtMost(u16, 49152, 65535));
                    }
                    continue;
                },
                else => return err,
            };
            break;
        }
        if (self.udp_socket) |sock| self.udp_thread = try std.Thread.spawn(.{}, udpLoop, .{ self, sock });
        if (self.tcp_socket) |sock| self.tcp_thread = try std.Thread.spawn(.{}, tcpAcceptLoop, .{ self, sock });
    }

    fn bindSockets(self: *Server, addr: std.net.Address) !void {
        var bind_addr = addr;
        var udp: ?posix.socket_t = null;
        var tcp: ?posix.socket_t = null;
        errdefer if (udp) |sock| net.closeSocket(sock);
        errdefer if (tcp) |sock| net.closeSocket(sock);
        if (self.config.tcp) {
            const sock = try posix.socket(addr.any.family, posix.SOCK.STREAM | posix.SOCK.NONBLOCK, posix.IPPROTO.TCP);
            tcp = sock;
            if (!net.is_windows) try net.setReuseAddr(sock);
            try posix.bind(sock, &bind_addr.any, bind_addr.getOsSockLen());
            try posix.listen(sock, 256);
            bind_addr.setPort(try net.localPort(sock));
        }
        if (self.config.udp) {
            const sock = try posix.socket(addr.any.family, posix.SOCK.DGRAM | posix.SOCK.NONBLOCK, posix.IPPROTO.UDP);
            udp = sock;
            net.disableUdpConnReset(sock);
            try posix.bind(sock, &bind_addr.any, bind_addr.getOsSockLen());
            bind_addr.setPort(try net.localPort(sock));
        }
        // Transfer both sockets together. From here on only stop() closes them.
        self.udp_socket = udp;
        self.tcp_socket = tcp;
        if (udp != null) self.udp_port = bind_addr.getPort();
        if (tcp != null) self.tcp_port = bind_addr.getPort();
    }

    pub fn stop(self: *Server) void {
        self.running.store(false, .release);

        if (self.udp_thread) |t| {
            t.join();
            self.udp_thread = null;
        }
        if (self.udp_socket) |sock| {
            net.closeSocket(sock);
            self.udp_socket = null;
        }

        if (self.tcp_thread) |t| {
            t.join();
            self.tcp_thread = null;
        }
        if (self.tcp_socket) |sock| {
            net.closeSocket(sock);
            self.tcp_socket = null;
        }
    }

    pub fn deinit(self: *Server) void {
        self.stop();
    }

    fn reapWorkers(self: *Server, all: bool) void {
        var link = &self.workers;
        while (link.*) |worker| {
            if (!all and !worker.done.load(.acquire)) {
                link = &worker.next;
                continue;
            }
            worker.thread.join();
            link.* = worker.next;
            self.allocator.destroy(worker);
            _ = self.worker_count.fetchSub(1, .release);
        }
    }

    fn udpLoop(self: *Server, sock: posix.socket_t) void {
        var buf: [65536]u8 = undefined;
        var window = net.Deadline.init(1000);
        var used: usize = 0;
        while (self.running.load(.acquire)) {
            const readable = net.waitReadable(sock, poll_interval_ms) catch {
                if (!self.running.load(.acquire)) break;
                continue;
            };
            if (!readable or !self.running.load(.acquire)) continue;

            var src_addr: std.net.Address = undefined;
            var src_len: posix.socklen_t = @sizeOf(std.net.Address);
            const n = net.recvFrom(sock, &buf, 0, &src_addr.any, &src_len) catch |err| switch (err) {
                error.WouldBlock, error.ConnectionResetByPeer => continue,
                else => {
                    if (!self.running.load(.acquire)) break;
                    continue;
                },
            };

            if (window.remaining() == 0) {
                window = net.Deadline.init(1000);
                used = 0;
            }
            if (used >= self.config.max_udp_requests_per_second) continue;
            used += 1;
            self.handleUdpPacket(sock, buf[0..n], src_addr);
        }
    }

    fn handleUdpPacket(
        self: *Server,
        sock: posix.socket_t,
        packet: []const u8,
        remote: std.net.Address,
    ) void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const aa = arena.allocator();

        // Malformed queries are silently dropped per RFC 1035.
        const query = protocol.Message.parseArena(aa, packet) catch return;
        if (!query.header.options.isQuestion()) return;

        const ctx = RequestContext{ .running = &self.running, .remote_address = remote, .transport = .udp };
        const response = self.handler.handle(aa, query, ctx) catch errorResponse(query, .server_failure);
        // Never serialize more than the configured payload budget. Drop the
        // reply if even the header and echoed questions cannot fit.
        var storage: [65507]u8 = undefined;
        const out = storage[0..@min(storage.len, self.config.max_udp_size)];
        const final_bytes = response.encodeInto(out) catch |err| switch (err) {
            error.MessageTooLarge => blk: {
                var truncated = protocol.Message{ .header = response.header, .questions = query.questions };
                truncated.header.options.tc = true;
                break :blk truncated.encodeInto(out) catch return;
            },
            else => return,
        };
        _ = posix.sendto(sock, final_bytes, 0, &remote.any, remote.getOsSockLen()) catch {};
    }

    fn tcpAcceptLoop(self: *Server, listen_sock: posix.socket_t) void {
        defer self.reapWorkers(true);
        while (self.running.load(.acquire)) {
            self.reapWorkers(false);
            const readable = net.waitReadable(listen_sock, poll_interval_ms) catch {
                if (!self.running.load(.acquire)) break;
                continue;
            };
            if (!readable or !self.running.load(.acquire)) continue;

            var peer: std.net.Address = undefined;
            var peer_len: posix.socklen_t = @sizeOf(std.net.Address);
            const conn_sock = posix.accept(listen_sock, &peer.any, &peer_len, posix.SOCK.NONBLOCK) catch continue;
            self.reapWorkers(false);
            if (self.tcpWorkerCount() >= self.config.max_tcp_connections) {
                net.closeSocket(conn_sock);
                continue;
            }
            const worker = self.allocator.create(Worker) catch {
                net.closeSocket(conn_sock);
                continue;
            };
            worker.* = .{ .next = self.workers };
            net.setKeepAlive(conn_sock);
            worker.thread = std.Thread.spawn(.{}, handleTcpConn, .{ self, worker, conn_sock, peer }) catch {
                self.allocator.destroy(worker);
                net.closeSocket(conn_sock);
                continue;
            };
            self.workers = worker;
            _ = self.worker_count.fetchAdd(1, .release);
        }
    }

    fn handleTcpConn(self: *Server, worker: *Worker, conn_sock: posix.socket_t, remote: std.net.Address) void {
        defer worker.done.store(true, .release);
        defer net.closeSocket(conn_sock);

        var decoder = protocol.FrameDecoder.init(self.allocator);
        defer decoder.deinit();

        var idle = net.Deadline.init(self.config.tcp_idle_timeout_ms);
        var buf: [8192]u8 = undefined;
        while (self.running.load(.acquire)) {
            const readable = net.waitReadable(conn_sock, idle.pollMs() catch break) catch break;
            if (!readable or !self.running.load(.acquire)) continue;

            const n = net.recv(conn_sock, &buf, 0) catch |err| switch (err) {
                error.WouldBlock => continue,
                else => break,
            };
            if (n == 0) break;

            decoder.push(buf[0..n]) catch break;

            while (self.running.load(.acquire)) {
                var arena = std.heap.ArenaAllocator.init(self.allocator);
                defer arena.deinit();
                const aa = arena.allocator();

                const frame = (decoder.next(aa) catch return) orelse break;
                const query = protocol.Message.parseArena(aa, frame) catch return;
                if (!query.header.options.isQuestion()) continue;

                const ctx = RequestContext{ .running = &self.running, .remote_address = remote, .transport = .tcp };
                const response = self.handler.handle(aa, query, ctx) catch errorResponse(query, .server_failure);
                const resp_bytes = response.encodeAlloc(aa) catch return;
                const framed = protocol.encodeFrame(aa, resp_bytes) catch return;
                net.writeUntil(conn_sock, framed, null, net.Deadline.init(self.config.tcp_write_timeout_ms), &self.running, true) catch return;
                // Incomplete frames never extend the idle period.
                idle = net.Deadline.init(self.config.tcp_idle_timeout_ms);
            }
        }
    }
};

/// Helper for building a response message sharing `query`'s ID and questions.
pub fn errorResponse(query: protocol.Message, rcode: protocol.Rcode) protocol.Message {
    return .{
        .header = .{
            .id = query.header.id,
            .options = .{ .qr = true, .rcode = rcode },
        },
        .questions = query.questions,
    };
}
