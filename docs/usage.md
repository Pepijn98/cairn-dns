# Using the DNS library

[README](../README.md) · [Client](#client) · [TCP pooling](#opt-in-tcp-pooling) · [SRV](#srv-operation-budgets) · [Wire format](#wire-format) · [mDNS](#multicast-dns) · [Server](#dns-server) · [Cancellation](#cooperative-cancellation)

## Client

Import the module as `dns`. The examples below use Zig 0.15 and assume an allocator named `allocator`. Use a thread-safe allocator for concurrent callers. Replace the resolver address with one you trust. Use `.tcp` in place of `.udp` for a persistent TCP connection.

```zig
const std = @import("std");
const dns = @import("dns");

pub fn main() !void {
    var gpa: std.heap.GeneralPurposeAllocator(.{}) = .{};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const client = try dns.Client.connectIp(allocator, "8.8.8.8", 53, .udp);
    defer client.deinit();

    const addrs = try client.lookupA("example.com", 443);
    defer allocator.free(addrs);

    var resp = try client.query("example.com", .txt, .{ .timeout_ms = 5_000 });
    defer resp.deinit();

    var srv = try client.resolveSrv("_xmpp-client._tcp.example.com");
    defer srv.deinit();

    var ptrs = try client.reverseIpv4("8.8.4.4");
    defer ptrs.deinit();
}
```

## System DNS (`/etc/resolv.conf` on POSIX)

```zig
const client = try dns.Client.connectSystem(allocator, .udp);
defer client.deinit();
```

## Response handling

Socket creation and connection errors preserve `error.SystemResources` when
the OS reports resource exhaustion. This includes Windows `WSAENOBUFS`
(10055) during UDP connect. Benchmark lookup errors include the scenario
and query index on stderr.

Unicast UDP uses a fresh connected socket per request. If creating or
connecting the socket returns `error.SystemResources`, the client closes
any failed socket and retries on a new one. `dns.client.Config.udp_socket_retries`
defaults to 2 additional attempts. The first is immediate. Later retries
wait 1 ms each, bounded by the original deadline and cancellation. Set it
to 0 to disable retries. Once a send starts, the client never replays it
for a socket resource error. This policy applies to raw and typed unicast
UDP queries only.

Generated IDs are randomized. Concurrent explicit requests with the same ID
return `error.TransactionInUse`.
Raw `query` exposes the DNS flags and response code. Typed lookups retry truncated
UDP answers over TCP on the same port, follow CNAMEs within the answer section,
and return errors such as `NameError`, `ServerFailure` and `Refused`. A successful
response with no matching records yields an empty slice. With server port zero
and both transports enabled, the server selects one port for both.

In presentation names, escape literal dots as `\.` and backslashes as `\\`.
The parser limits each message to 65535 wire bytes and a 4 MiB logical decode budget.

Query timeouts use a monotonic clock and cover serialization, waiting for the
writer, socket writes and response collection. A TCP fallback shares the
remaining lookup time. After a direct TCP disconnect, create a new client. Call
`close()` to cancel outstanding operations, join the callers, then `deinit()`.
Multicast collection returns `error.Cancelled` when cancelled.

## Opt-in TCP pooling

Enable pooling on a long-lived UDP client when typed lookups frequently
receive truncated replies from the same resolver. Each client owns a separate
pool. Raw `query` calls still return the truncated UDP reply. Direct TCP
clients already reuse their connection.

```zig
const client = try dns.Client.connect(allocator, .{
    .server = try std.net.Address.parseIp("127.0.0.1", 53),
    .transport = .udp,
    .tcp_pool = .{ .enabled = true },
});
defer client.deinit();
```

| `dns.TcpPoolConfig` field | Default | Behavior |
| --- | ---: | --- |
| `enabled` | `false` | Enable TCP reuse for typed UDP fallbacks. |
| `max_connections` | 4 | Cap the total of idle, leased and connecting sockets. Must be positive. |
| `min_connections` | 0 | Open this many sockets at startup within one shared deadline and keep them from expiring due to idleness. Must be at most the cap. Broken sockets are replaced on demand. |
| `idle_timeout_ms` | 5000 | Expire idle sockets above the minimum after this interval. Zero closes excess sockets on return. |
| `stale_retries` | 1 | Maximum replays after a transport failure on a reused socket. Zero disables replay. |

`Client.connect` returns `error.InvalidPoolConfig` for invalid limits or
if pooling is enabled on a direct TCP client. With the default minimum, no TCP socket opens
until the first fallback. Timed expiry uses at most one background thread
per pool, started on demand.

Each fallback borrows the most recently returned usable socket exclusively.
When all slots are busy, callers wait within the original lookup deadline.
Idle sockets with a pending close or unexpected data are discarded before
sending. A failed exchange retires its stream. Timeouts, cancellations and DNS
errors never trigger a replay. A complete DNS error reply allows reuse.

`cancelAll()` wakes queued callers and cancels in-flight operations. Call
`close()` to shut down the pool, join callers, then call `deinit()`.
See [pool monitoring](monitoring.md#pool-monitoring) and the [benchmark results](benchmarks.md#tcp-pooling-benchmarks).

## SRV operation budgets

`dns.client.Config.srv_policy` defaults to 32 SRV records, 256 resolved addresses
and 8 connection attempts. `resolveSrv` and `srvConnect` share one client timeout
across a discovery operation. A denied destination fails the entire plan before
any connector runs. Port zero, unspecified and multicast addresses are rejected.
Private and loopback destinations remain available for local service discovery.
Supply `srv_policy.allow(target, address)` to restrict the network and ports
further. This applies to additional records and follow-up lookups alike.

Connectors can accept a third `dns.client.Operation` argument. Check
`op.check()` for cancellation and use `op.deadline.milliseconds()` for the
remaining I/O budget. Two-argument callbacks still work. The library cannot
interrupt arbitrary callback code or reclaim resources returned by a connector.
Authenticate discovered services separately.

## Wire format

```zig
const msg = dns.Message{
    .header = .{ .id = 0x1234, .options = .{ .rd = true } },
    .questions = &.{.{ .name = "example.com", .type = .a }},
};

var wire: [512]u8 = undefined;
const bytes = try msg.encodeInto(&wire); // zero heap allocations

var parsed = try dns.Message.parse(allocator, bytes);
defer parsed.deinit();
```

## Wire decoding policy

`Message.parse` and `Message.parseArena` default to strict decoding. They
require exact message and structured record lengths. Compression pointers must
refer to an earlier label boundary known to the reader. Unknown RDATA stays
opaque. For legacy inputs, explicitly use `Message.parseWithMode(allocator, bytes, .compatible)`
or `parseArenaWithMode`. Compatibility mode permits trailing bytes and unverified
in-packet pointer targets while retaining bounds, jump and allocation checks.

## Multicast DNS

```zig
const mc = try dns.MulticastClient.connect(allocator, .{});
defer mc.deinit();

var responses = try mc.queryMulticast("_http._tcp.local", .ptr, .{ .timeout_ms = 2_000 });
defer responses.deinit();
```

## Multicast limits

Set `dns.multicast.Config.limits` before starting queries. Defaults allow 16 pending
collections, 128 distinct packets and 2 MiB per collection, with 8 MiB shared
across the client. Accounting includes retained packet bytes, estimated decoded
storage and result entries. Allocator overhead and results already returned to
the caller are separate. Identical packets are collapsed. Exceeding a limit
returns error.CollectionLimit and discards the partial collection.

## DNS Server

```zig
const MyHandler = struct {
    fn handle(_: *MyHandler, _: std.mem.Allocator, query: dns.Message, _: dns.RequestContext) anyerror!dns.Message {
        return dns.server.errorResponse(query, .name_error);
    }
};

var handler = MyHandler{};
var srv = dns.Server.init(allocator, .{
    .host = "127.0.0.1",
    .port = 0,
}, dns.Handler.init(&handler, MyHandler.handle));
defer srv.deinit();
try srv.start();
```

## Server exposure and UDP limits

The default listen address is 127.0.0.1. Select the intended interface
explicitly for remote clients. The UDP loop admits up to 1000 datagrams per
one-second window across all senders before decoding. Set
`max_udp_requests_per_second` to change this value. Zero drops all UDP requests.
All UDP replies use `max_udp_size` (default 512, capped at 65507). The server
drops a reply if a truncated header and the echoed questions cannot fit.
Keep UDP handlers short and apply deployment-specific traffic controls upstream.

## TCP server limits

| Config field | Default | Behavior |
| --- | ---: | --- |
| `max_tcp_connections` | 128 | Close excess connections before spawning a worker. |
| `tcp_idle_timeout_ms` | 10000 | Allow this long for a complete query between replies. |
| `tcp_write_timeout_ms` | 5000 | Close the connection if a response cannot be written in time. |

Zero means no available slots or an immediately expired deadline. Completed
workers are joined by the accept loop. Shutdown interrupts socket waits, but
application handlers must still return before shutdown can complete.

## Cooperative cancellation

Typed lookups share their parent's cancellation generation during TCP connect,
writes and response waits. Calling `cancelAll()` cancels existing operations
without closing the client to subsequent queries. Fallback waits check the
parent at most every 25 ms while polling. Keep clients alive until callers have
returned. Shared clients and servers require a thread-safe allocator.

UDP and TCP handlers can poll `ctx.cancelled()` during the callback to detect
server shutdown. Use finite waits and return promptly when signalled. Never
retain a request context or operation beyond its callback. Shutdown joins
workers and cannot forcibly terminate a blocked application callback.
