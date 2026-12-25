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
    host: []const u8 = "0.0.0.0",
    port: u16 = 53,
    udp: bool = true,
    tcp: bool = true,
    max_udp_size: usize = 512,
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

    conn_mutex: std.Thread.Mutex = .{},
    conn_threads: std.ArrayList(std.Thread) = .empty,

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
        var bind_addr = try std.net.Address.parseIp(self.config.host, self.config.port);

        if (self.config.udp) {
            const sock = try posix.socket(bind_addr.any.family, posix.SOCK.DGRAM, posix.IPPROTO.UDP);
            errdefer net.closeSocket(sock);

            net.disableUdpConnReset(sock);
            try net.setReuseAddr(sock);
            try posix.bind(sock, &bind_addr.any, bind_addr.getOsSockLen());

            self.udp_port = try net.localPort(sock);
            self.udp_thread = try std.Thread.spawn(.{}, udpLoop, .{ self, sock });
            self.udp_socket = sock; // No more fallible work in this scope.
        }

        if (self.config.tcp) {
            if (self.udp_port) |port| bind_addr.setPort(port);
            const sock = try posix.socket(bind_addr.any.family, posix.SOCK.STREAM, posix.IPPROTO.TCP);
            errdefer net.closeSocket(sock);

            try net.setReuseAddr(sock);
            try posix.bind(sock, &bind_addr.any, bind_addr.getOsSockLen());
            try posix.listen(sock, 256);

            self.tcp_port = try net.localPort(sock);
            self.tcp_thread = try std.Thread.spawn(.{}, tcpAcceptLoop, .{ self, sock });
            self.tcp_socket = sock; // No more fallible work in this scope.
        }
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

        while (true) {
            self.conn_mutex.lock();
            const maybe_t = self.conn_threads.pop();
            self.conn_mutex.unlock();
            const t = maybe_t orelse break;
            t.join();
        }
    }

    pub fn deinit(self: *Server) void {
        self.stop();
        self.conn_threads.deinit(self.allocator);
    }

    fn udpLoop(self: *Server, sock: posix.socket_t) void {
        var buf: [65536]u8 = undefined;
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

        const ctx = RequestContext{ .remote_address = remote, .transport = .udp };
        const response = self.handler.handle(aa, query, ctx) catch {
            const err_bytes = errorResponse(query, .server_failure).encodeAlloc(aa) catch return;
            _ = posix.sendto(sock, err_bytes, 0, &remote.any, remote.getOsSockLen()) catch {};
            return;
        };

        const resp_bytes = response.encodeAlloc(aa) catch return;
        const final_bytes = if (resp_bytes.len > self.config.max_udp_size) blk: {
            var flags = response.header.options;
            flags.tc = true;
            const truncated = protocol.Message{
                .header = .{ .id = response.header.id, .options = flags },
                .questions = response.questions,
            };
            break :blk truncated.encodeAlloc(aa) catch return;
        } else resp_bytes;

        _ = posix.sendto(sock, final_bytes, 0, &remote.any, remote.getOsSockLen()) catch {};
    }

    fn tcpAcceptLoop(self: *Server, listen_sock: posix.socket_t) void {
        while (self.running.load(.acquire)) {
            const readable = net.waitReadable(listen_sock, poll_interval_ms) catch {
                if (!self.running.load(.acquire)) break;
                continue;
            };
            if (!readable or !self.running.load(.acquire)) continue;

            var peer: std.net.Address = undefined;
            var peer_len: posix.socklen_t = @sizeOf(std.net.Address);
            const conn_sock = posix.accept(listen_sock, &peer.any, &peer_len, 0) catch continue;
            net.setKeepAlive(conn_sock);

            const thread = std.Thread.spawn(.{}, handleTcpConn, .{ self, conn_sock, peer }) catch {
                net.closeSocket(conn_sock);
                continue;
            };

            self.conn_mutex.lock();
            self.conn_threads.append(self.allocator, thread) catch {
                self.conn_mutex.unlock();
                thread.join();
                continue;
            };
            self.conn_mutex.unlock();
        }
    }

    fn handleTcpConn(self: *Server, conn_sock: posix.socket_t, remote: std.net.Address) void {
        defer net.closeSocket(conn_sock);

        var decoder = protocol.FrameDecoder.init(self.allocator);
        defer decoder.deinit();

        var buf: [8192]u8 = undefined;
        while (self.running.load(.acquire)) {
            const readable = net.waitReadable(conn_sock, poll_interval_ms) catch break;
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

                const ctx = RequestContext{ .remote_address = remote, .transport = .tcp };
                const response = self.handler.handle(aa, query, ctx) catch {
                    const err_bytes = errorResponse(query, .server_failure).encodeAlloc(aa) catch return;
                    const framed_err = protocol.encodeFrame(aa, err_bytes) catch return;
                    net.sendAll(conn_sock, framed_err) catch return;
                    continue;
                };

                const resp_bytes = response.encodeAlloc(aa) catch return;
                const framed = protocol.encodeFrame(aa, resp_bytes) catch return;
                net.sendAll(conn_sock, framed) catch return;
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
