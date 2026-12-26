const rt = dns.net.runtime;
const std = @import("std");
const dns = @import("dns");

pub const MockServer = struct {
    pub const Mode = enum { normal, fail, large, silent };
    mode: Mode = .normal,

    pub fn handle(self: *MockServer, arena: std.mem.Allocator, query: dns.Message, _: dns.RequestContext) anyerror!dns.Message {
        switch (self.mode) {
            .fail => return error.DelegateBoom,
            .silent => {
                rt.sleep(200 * std.time.ns_per_ms);
                return error.Timeout;
            },
            .large => {
                const answers = try arena.alloc(dns.Record, 40);
                for (answers, 0..) |*rec, i| {
                    rec.* = .{
                        .name = "big.example",
                        .ttl = 60,
                        .data = .{ .a = .{ 10, 0, 0, @intCast(i) } },
                    };
                }
                return ok(arena, query, answers);
            },
            .normal => {},
        }

        if (query.questions.len == 0) return dns.server.errorResponse(query, .format_error);
        const q = query.questions[0];

        if (dns.protocol.namesEqual(q.name, "wrong.test")) {
            const questions = try arena.dupe(dns.Question, query.questions);
            questions[0].type = .aaaa;
            return .{ .header = .{ .id = query.header.id, .options = .{ .qr = true } }, .questions = questions };
        }
        if (dns.protocol.namesEqual(q.name, "refused.test")) return dns.server.errorResponse(query, .refused);
        if (dns.protocol.namesEqual(q.name, "empty.test")) return ok(arena, query, &.{});
        if (dns.protocol.namesEqual(q.name, "alias.test")) return ok(arena, query, &.{
            .{ .name = "other.test", .ttl = 1, .data = .{ .a = .{ 1, 2, 3, 4 } } },
            .{ .name = "alias.test", .ttl = 1, .data = .{ .cname = "real.test" } },
            .{ .name = "real.test", .class = .ch, .ttl = 1, .data = .{ .a = .{ 1, 2, 3, 5 } } },
            .{ .name = "real.test", .ttl = 1, .data = .{ .a = .{ 127, 0, 0, 1 } } },
        });
        if (q.type == .a and dns.protocol.namesEqual(q.name, "test.local")) {
            return ok(arena, query, &.{.{ .name = q.name, .ttl = 300, .data = .{ .a = .{ 127, 0, 0, 1 } } }});
        }
        if (q.type == .aaaa and dns.protocol.namesEqual(q.name, "tcp.test")) {
            return ok(arena, query, &.{.{ .name = q.name, .ttl = 300, .data = .{ .aaaa = .{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 } } }});
        }
        if (q.type == .a and dns.protocol.namesEqual(q.name, "multi.example")) {
            return ok(arena, query, &.{
                .{ .name = q.name, .ttl = 300, .data = .{ .a = .{ 192, 168, 0, 1 } } },
                .{ .name = q.name, .ttl = 300, .data = .{ .a = .{ 192, 168, 0, 2 } } },
            });
        }
        if (q.type == .a and dns.protocol.namesEqual(q.name, "both.test")) {
            return ok(arena, query, &.{.{ .name = q.name, .ttl = 300, .data = .{ .a = .{ 10, 0, 0, 1 } } }});
        }
        if (q.type == .a and dns.protocol.namesEqual(q.name, "raw.test")) {
            return ok(arena, query, &.{.{ .name = q.name, .ttl = 300, .data = .{ .a = .{ 8, 8, 8, 8 } } }});
        }
        if (q.type == .txt and dns.protocol.namesEqual(q.name, "example.com")) {
            const txt = try dns.Txt.encodeAlloc(arena, &.{"v=spf1"});
            return ok(arena, query, &.{.{ .name = q.name, .ttl = 60, .data = .{ .txt = txt } }});
        }
        if (q.type == .mx and dns.protocol.namesEqual(q.name, "example.com")) {
            return ok(arena, query, &.{.{ .name = q.name, .ttl = 60, .data = .{ .mx = .{ .preference = 10, .exchange = "mail.example.com" } } }});
        }
        if (q.type == .cname and dns.protocol.namesEqual(q.name, "www.example.com")) {
            return ok(arena, query, &.{.{ .name = q.name, .ttl = 60, .data = .{ .cname = "example.com" } }});
        }
        if (q.type == .ns and dns.protocol.namesEqual(q.name, "example.com")) {
            return ok(arena, query, &.{
                .{ .name = q.name, .ttl = 3600, .data = .{ .ns = "elliott.ns.cloudflare.com" } },
                .{ .name = q.name, .ttl = 3600, .data = .{ .ns = "hera.ns.cloudflare.com" } },
            });
        }
        if (q.type == .soa and dns.protocol.namesEqual(q.name, "example.com")) {
            return ok(arena, query, &.{.{ .name = q.name, .ttl = 3600, .data = .{ .soa = .{
                .mname = "elliott.ns.cloudflare.com",
                .rname = "dns.cloudflare.com",
                .serial = 12345,
                .refresh = 10000,
                .retry = 2400,
                .expire = 604800,
                .minimum = 1800,
            } } }});
        }
        if (q.type == .srv and dns.protocol.namesEqual(q.name, "_caldavs._tcp.example.com")) {
            return ok(arena, query, &.{.{ .name = q.name, .ttl = 300, .data = .{ .srv = .{ .priority = 0, .weight = 0, .port = 8443, .target = "cal.example.com" } } }});
        }
        if (q.type == .ptr and dns.protocol.namesEqual(q.name, "4.4.8.8.in-addr.arpa")) {
            return ok(arena, query, &.{.{ .name = q.name, .ttl = 300, .data = .{ .ptr = "dns.google" } }});
        }
        if (q.type == .ptr and dns.protocol.namesEqual(q.name, "222.222.67.208.in-addr.arpa")) {
            return ok(arena, query, &.{
                .{ .name = q.name, .ttl = 300, .data = .{ .ptr = "dns.opendns.com" } },
                .{ .name = q.name, .ttl = 300, .data = .{ .ptr = "dns.sse.cisco.com" } },
                .{ .name = q.name, .ttl = 300, .data = .{ .ptr = "resolver1.opendns.com" } },
                .{ .name = q.name, .ttl = 300, .data = .{ .ptr = "dns.umbrella.com" } },
            });
        }
        if (q.type == .ptr and dns.protocol.namesEqual(q.name, "0.3.0.0.2.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.7.2.c.0.3.0.5.0.1.0.0.2.ip6.arpa")) {
            return ok(arena, query, &.{.{ .name = q.name, .ttl = 300, .data = .{ .ptr = "j.root-servers.net" } }});
        }

        return dns.server.errorResponse(query, .name_error);
    }

    fn ok(arena: std.mem.Allocator, query: dns.Message, answers: []const dns.Record) !dns.Message {
        return .{
            .header = .{ .id = query.header.id, .options = .{ .qr = true } },
            .questions = query.questions,
            .answers = try arena.dupe(dns.Record, answers),
        };
    }
};

pub const CooperativeHandler = struct {
    entered: std.Io.Event = .unset,
    stopped: std.atomic.Value(bool) = .init(false),
    fallback: bool,
    pub fn handle(self: *CooperativeHandler, _: std.mem.Allocator, q: dns.Message, ctx: dns.RequestContext) anyerror!dns.Message {
        if (self.fallback and ctx.transport == .udp) {
            return .{ .header = .{ .id = q.header.id, .options = .{ .qr = true, .tc = true } }, .questions = q.questions };
        }
        self.entered.set(rt.io);
        const guard = dns.net.Deadline.init(2500);
        while (!ctx.cancelled() and guard.remaining() > 0) rt.sleep(std.time.ns_per_ms);
        self.stopped.store(ctx.cancelled(), .release);
        return error.Cancelled;
    }
};
