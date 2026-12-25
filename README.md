# dns (Zig)

Idiomatic Zig 0.15+ DNS client, server, and wire protocol library originally ported from [orlandos-nl/DNSClient](https://github.com/orlandos-nl/DNSClient). Zero external dependencies and no libc requirement on Windows, Linux, or macOS.

## DNS lookup stats

Run `zig build stats -Doptimize=ReleaseSafe -- --summary` to compare lookup
paths against the [loopback resolver](examples/stats.zig). Each run issues
200 sequential queries per row with no pauses. The table shows the median
of each metric across five runs on Windows x86-64 with Zig 0.15.2.

```text
Lookup              Queries       QPS   p50 ms   p95 ms   p99 ms   RX B/q   Fallbacks
A (UDP)                 200    4137.6    0.234    0.316    0.392       43           0
AAAA (UDP)              200    4273.9    0.220    0.298    0.332       55           0
NXDOMAIN (UDP)          200    4217.9    0.233    0.289    0.335       30           0
40 A (TCP reused)       200   18117.1    0.050    0.084    0.116      668           0
40 A (UDP -> TCP)       200    1204.6    0.819    0.972    1.129      696         200
```

All 5,000 lookups returned the expected result, including 1,000 NXDOMAIN
responses for a missing name. No lookup timed out or returned SERVFAIL.

The last two rows fetch the same 40 IPv4 addresses. The 668-byte answer
exceeds the resolver's 512-byte UDP limit. In the final row, the client
receives a 28-byte truncated reply before retrying on a new TCP connection.
`RX B/q` counts DNS payload bytes received per lookup across both transports.
Latency percentiles include the time spent retrying.

On Windows, the client uses Winsock `select` to check whether a TCP connection
succeeded. It reads `SO_ERROR` only on failure. In five paired loopback runs
against commit `7af7387`, median fallback p95 fell from 13.233 to 0.972 ms
and p99 from 23.630 to 1.129 ms.

## Modules & Layout

Exports a single package module named `dns` (`src/root.zig`):

- `src/protocol.zig` — `Header`, `Options` (`packed struct(u16)`), `Opcode`, `Rcode`, `RecordType`, `Class`, `Name` (`[]const u8`), `Question`, `Record` (tagged union `Data`), `Mx`, `Srv`, `Soa`, `Txt` (zero-copy RFC 1035 character strings), `Parsed(T)` (arena-backed decoding), zero-allocation wire name compression, `encodeInto` / `encodeAlloc` / `encode`, and `FrameDecoder` / `encodeFrame`.
- `src/srv.zig` — RFC 2782 SRV ordering (`order`), dot-target handling (`applyDotTarget`), `AdditionalPlan`, and `Resolved`.
- `src/net.zig` — Shared cross-platform UDP/TCP/multicast socket helpers (uses `ws2_32` directly on Windows), reverse-DNS formatters, and `ResolvConf` parser.
- `src/client.zig` — Thread-safe `Client` with background response demultiplexing, `Config`, `QueryOptions`, `query`, `lookupA`, `lookupAaaa`, `lookupSrv`, `resolveSrv`, `srvConnect`, `lookupNs`, `lookupSoa`, `reverseIpv4`, `reverseIpv6`, and `cancelAll`.
- `src/stats.zig` — Per-client snapshots, latency histograms, throughput and Prometheus text export.
- `src/multicast.zig` — RFC 6762 `MulticastClient` (`224.0.0.251:5353` / `ff02::fb:5353`, interface pinning, multi-response `queryMulticast` with `id = 0` and `rd = false`).
- `src/server.zig` — Threaded UDP/TCP `Server` with `Handler.init` (matching `std.Random.init`), per-request arenas, UDP `tc` truncation, and `server_failure` responses on handler errors.

## Build & Test

```sh
zig build
zig build test --summary all
```

Tests run offline. Network integration tests use loopback. The normal suite includes
256 deterministic parser cases, a compressed wire fixture with allocation-failure
checks, and the seed corpus for Zig's native label fuzz target.

### DNS parser fuzz tests

```sh
zig build fuzz --summary all
zig build fuzz -Dfuzz-cases=100000 -Dfuzz-seed=0 -Doptimize=ReleaseSafe
zig build fuzz -Dfuzz-cases=1 -Dfuzz-seed=12345
```

The first seed identifies the first generated message. Each subsequent case increments
it by one. Replay a reported failure with its seed and one case using the same Zig
version and target. The last command shows an example. The bounded generator in
`tests/parser_fuzz.zig` checks all record variants over each ten consecutive seeds,
randomizes section placement, compares decoded values and wire bytes, and checks
truncated input, binary labels and segmented TCP delivery. It uses fixed buffers.
The fixture test also checks every incomplete prefix and allocator failure point.

On Zig hosts with native fuzzing support, `zig build fuzz --fuzz` runs the continuous
binary-label property using Zig's test runner. Stop it with Ctrl+C. The bounded
commands above do not require the continuous engine or any running DNS service.

## Monitoring a client

Run [the loopback demo](examples/stats.zig) to see a table update every ten
queries, followed by TCP setup and fallback timings. Five of the 50 queries
ask for a missing name. Five replies are truncated, so the UDP truncation
rate is 10% and the client retries five times over TCP. See
[DNS lookup stats](#dns-lookup-stats) for a comparison without pauses.

```sh
zig build stats
zig build stats -- --prometheus
```

Both `Client` and `MulticastClient` expose `stats()`. Each call returns an
independent `dns.ClientStats` value. You can poll it from another thread
while queries are running. Stop polling before destroying the client.
The counters use fixed storage and retain no names, addresses or payloads.

```zig
const before = client.stats();
// Run your workload, or wait for the next sampling interval.
const now = client.stats();
std.debug.print("{f}\n", .{now});
std.debug.print("{d:.1} queries/s, p99 {d:.3} ms, {d} NXDOMAIN\n", .{
    now.qpsSince(&before),
    now.latency.percentileMs(99),
    now.responsesFor(.name_error),
});
```

| Field or method | What it measures |
| --- | --- |
| `queries`, `query_types` | Started DNS queries by type. Unknown types and messages without exactly one question count as `other`. |
| `in_flight`, `peak_in_flight` | Current and highest simultaneous queries. |
| `completed()`, `outcomes` | One outcome per completion, including timeouts, cancellations, DNS errors, final truncation, empty multicast collections and other failures. |
| `successPercent()` | Share of completed queries with a complete NOERROR response, including empty answer sets. A nonempty multicast collection counts as OK. |
| `latency` | Lifetime min, max and sum in nanoseconds, plus `meanMs()` and `percentileMs(95)`. Includes failures, fallback and time spent collecting multicast responses. Percentiles use histogram upper bounds capped at the observed maximum. |
| `udp`, `tcp`, `mdns` | Complete sends, received messages, ignored messages and DNS payload bytes. Receive totals include unmatched packets. TCP framing and network headers are excluded. |
| `responsesFor(code)`, `truncated_responses` | Matched response headers before typed lookup processing. Each matched packet counts once even when several multicast queries share it. |
| `udp_truncated_responses`, `udpTruncationPercent()` | Matched unicast UDP replies with TC set, as a count and percentage of matched UDP replies. Includes raw queries. Ignores unmatched packets, TCP and multicast. |
| `tcp_connect` | TCP socket setup and connection establishment, ending before reader startup. Includes the initial direct connection or each fallback connection on a UDP client. |
| `tcp_fallback` | TCP retries from the decision to retry through connection, response, cleanup and typed lookup validation. Excludes the original UDP exchange. |
| `tcp_fallbacks`, `multicast_duplicates` | TCP retries started and duplicate replies suppressed per multicast collection. |

A successful UDP-to-TCP retry contributes **one successful query and two
sends**. SRV discovery counts the SRV query and each follow-up A or AAAA
query separately. A query rejected before sending still has an outcome.
All counters cover one client's lifetime. Only `qpsSince` uses the interval
between snapshots. Rates and latency summaries return zero without samples.

### TCP connections and fallbacks

Sample output from `zig build stats -Doptimize=ReleaseSafe` on Windows.
The connection time is included in the fallback time.

```text
UDP truncated 5/50 (10.0%)

Phase           OK   Failed   Timeout   Cancelled   Mean ms   P95 ms   P99 ms
TCP connect      5        0         0           0     0.396    0.502    0.502
TCP fallback     5        0         0           0     0.815    1.031    1.031
```

Each `dns.TcpStats` snapshot has four mutually exclusive counters. A completed
attempt increments `ok`, `timeout`, `cancelled` or `failed` (all other errors).
Each attempt adds one latency sample. Percentiles use the same histogram
bounds as query latency. For a fallback, `ok` requires
a complete NOERROR result. For example, a TCP connection that returns SERVFAIL
increments `tcp_connect.ok` and `tcp_fallback.failed`. A refused connection
increments both failure counters without sending a TCP query. Raw queries
can record truncation but never trigger automatic fallback.

```zig
const s = client.stats();
std.debug.print("UDP truncated {d:.1}%, connect p95 {d:.3} ms, fallback p99 {d:.3} ms\n", .{
    s.udpTruncationPercent(),
    s.tcp_connect.latency.percentileMs(95),
    s.tcp_fallback.latency.percentileMs(99),
});
const pending = s.tcp_fallbacks - s.tcp_fallback.completed();
std.debug.print("{d} pending retries, {d:.1}% of completed retries succeeded\n", .{
    pending, s.tcp_fallback.successPercent(),
});
```

A failed direct TCP connect returns no client to poll. Share a thread-safe
`dns.TcpConnectMonitor` across calls to `Client.connect` to count those
attempts too. The client borrows the monitor only during the connect call.
Reusing a connection does not add samples. UDP retries stay on the UDP client.

```zig
// Keep this monitor across attempts. Here addr is a std.net.Address.
var monitor: dns.TcpConnectMonitor = .{};
const tcp = dns.Client.connect(allocator, .{
    .server = addr,
    .transport = .tcp,
    .tcp_connect_monitor = &monitor,
}) catch |err| {
    const totals = monitor.stats();
    std.debug.print("{d} TCP failures, {d} timeouts\n", .{ totals.failed, totals.timeout });
    return err;
};
defer tcp.deinit();
```

### Prometheus

Pass an existing `*std.Io.Writer` to `try now.writePrometheus(writer)` and
flush it in your application. Each export describes one client. The library
opens no monitoring port. The exporter uses fixed labels for query type,
outcome, transport and response code.

The `dns_client_tcp_connect` and `dns_client_tcp_fallback` prefixes each expose
`_completed_total{outcome=...}` counters and a `_duration_seconds` histogram.
`dns_client_tcp_fallbacks_total` counts starts. The lifetime gauge
`dns_client_udp_truncation_ratio` ranges from 0 to 1. Use
`dns_client_udp_truncated_responses_total` for a windowed count.
`monitor.writePrometheus(writer)` exports just the TCP connect series. Export
it separately from per-client series to avoid counting the same connect twice.

Example PromQL for a single target follows.

```promql
sum(rate(dns_client_queries_total[5m])) by (type)
histogram_quantile(0.95, sum by (le) (rate(dns_client_query_duration_seconds_bucket[5m])))
histogram_quantile(0.95, sum by (le) (rate(dns_client_tcp_connect_duration_seconds_bucket[5m])))
histogram_quantile(0.99, sum by (le) (rate(dns_client_tcp_fallback_duration_seconds_bucket[5m])))
sum by (outcome) (rate(dns_client_tcp_fallback_completed_total[5m]))
```

## Usage

### Client (UDP / TCP)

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

### System DNS (`/etc/resolv.conf` on POSIX)

```zig
const client = try dns.Client.connectSystem(allocator, .udp);
defer client.deinit();
```

### Encoding & Decoding Messages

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

### Multicast DNS (mDNS)

```zig
const mc = try dns.MulticastClient.connect(allocator, .{});
defer mc.deinit();

var responses = try mc.queryMulticast("_http._tcp.local", .ptr, .{ .timeout_ms = 2_000 });
defer responses.deinit();
```

### DNS Server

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

### Response handling

Unicast UDP uses a fresh connected socket per request. Generated IDs are randomized.
Concurrent explicit requests with the same ID return `error.TransactionInUse`.
Raw `query` exposes the DNS flags and response code. Typed lookups retry truncated
UDP answers over TCP on the same port, follow CNAMEs within the answer section,
and return errors such as `NameError`, `ServerFailure` and `Refused`. A successful
response with no matching records yields an empty slice. With server port zero
and both transports enabled, the server selects one port for both.

In presentation names, escape literal dots as `\.` and backslashes as `\\`.
The parser limits each message to 65535 wire bytes and a 4 MiB logical decode budget.

Query timeouts use a monotonic clock and cover serialization, waiting for the
writer, socket writes and response collection. A TCP fallback shares the
remaining lookup time. After TCP disconnect, create a new client. Call
`close()` to cancel outstanding operations, join the callers, then `deinit()`.
Multicast collection returns `error.Cancelled` when cancelled.

### TCP server limits

| Config field | Default | Behavior |
| --- | ---: | --- |
| `max_tcp_connections` | 128 | Close excess connections before spawning a worker. |
| `tcp_idle_timeout_ms` | 10000 | Allow this long for a complete query between replies. |
| `tcp_write_timeout_ms` | 5000 | Close the connection if a response cannot be written in time. |

Zero means no available slots or an immediately expired deadline. Completed
workers are joined by the accept loop. Shutdown interrupts socket waits, but
application handlers must still return before shutdown can complete.

### Multicast limits

Set `dns.multicast.Config.limits` before starting queries. Defaults allow 16 pending
collections, 128 distinct packets and 2 MiB per collection, with 8 MiB shared
across the client. Accounting includes retained packet bytes, estimated decoded
storage and result entries. Allocator overhead and results already returned to
the caller are separate. Identical packets are collapsed. Exceeding a limit
returns error.CollectionLimit and discards the partial collection.

### Server exposure and UDP limits

The default listen address is now 127.0.0.1. Select the intended interface
explicitly for remote clients. The UDP loop admits up to 1000 datagrams per
one-second window across all senders before decoding. Set
`max_udp_requests_per_second` to change this value. Zero drops all UDP requests.
All UDP replies use `max_udp_size` (default 512, capped at 65507). The server
drops a reply if a truncated header and the echoed questions cannot fit.
Keep UDP handlers short and apply deployment-specific traffic controls upstream.

### SRV operation budgets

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

### Wire decoding policy

`Message.parse` and `Message.parseArena` now default to strict decoding. They
require exact message and structured record lengths. Compression pointers must
refer to an earlier label boundary known to the reader. Unknown RDATA stays
opaque. For legacy inputs, explicitly use `Message.parseWithMode(allocator, bytes, .compatible)`
or `parseArenaWithMode`. Compatibility mode permits trailing bytes and unverified
in-packet pointer targets while retaining bounds, jump and allocation checks.

### Cooperative cancellation

Typed lookups share their parent's cancellation generation during TCP connect,
writes and response waits. Calling `cancelAll()` cancels existing operations
without closing the client to subsequent queries. Fallback waits check the
parent at most every 25 ms while polling. Keep clients alive until callers have
returned. Shared clients and servers require a thread-safe allocator.

UDP and TCP handlers can poll `ctx.cancelled()` during the callback to detect
server shutdown. Use finite waits and return promptly when signalled. Never
retain a request context or operation beyond its callback. Shutdown joins
workers and cannot forcibly terminate a blocked application callback.
