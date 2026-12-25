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

### TCP pooling benchmarks

[TCP pooling](#opt-in-tcp-pooling) is **off by default**. With four concurrent
callers and 10% of replies truncated, enabling it cut p95 from 1.027 to
0.397 ms and reduced TCP connections from 80 to 4. At 1% truncation,
throughput changed little and p95 was slightly higher.

```sh
zig build stats -Doptimize=ReleaseSafe -- --benchmark-pool
```

<details>
<summary>All 15 scenarios and measurement details</summary>

The [benchmark](examples/pool_benchmark.zig) starts a fresh loopback resolver
and UDP client for each row. Each row covers 800 lookups split evenly across
callers. Small answers contain one address and large answers require a TCP
retry to fetch 40 addresses. Timings include the first connection. Percentiles
use measured times across **all** lookups in the row. Each column shows its
median across five runs on Windows x86-64 with Zig 0.15.2.

```text
Callers  Fallback   Cap       QPS   p50 ms   p95 ms   p99 ms  Connects    Hits   Waits
      1        1%   off    3961.7    0.239    0.301    0.961        8       0       0
      1        1%     4    4189.9    0.227    0.320    0.371        1       7       0
      1       10%   off    3214.9    0.248    0.851    0.961       80       0       0
      1       10%     4    4041.5    0.235    0.339    0.394        1      79       0
      1      100%   off    1262.6    0.778    0.914    1.059      800       0       0
      1      100%     4    3287.6    0.295    0.384    0.478        1     799       0
      4        1%   off   13523.5    0.278    0.366    0.940        8       0       0
      4        1%     1   13040.3    0.274    0.370    0.502        1       7       3
      4        1%     4   13802.4    0.271    0.374    0.499        3       5       0
      4       10%   off   10086.9    0.289    1.027    1.214       80       0       0
      4       10%     1   12935.9    0.282    0.409    0.603        1      79      14
      4       10%     4   13515.0    0.274    0.397    0.579        4      76       0
      4      100%   off    3549.9    1.103    1.360    1.736      800       0       0
      4      100%     1   10351.5    0.369    0.499    0.617        1     799     332
      4      100%     4    9308.5    0.410    0.511    0.616        4     796       0
```

The command prints cap `0` for disabled pooling. Hits count reused connections
and waits count acquisitions that encountered a full pool. One socket gave
the highest throughput at 100% fallback, but 332 of 800 acquisitions had to
wait. Four sockets avoided queueing. All 60,000 lookups returned the expected
answer count. Real results depend on network latency, resolver behavior and
how often another fallback arrives before a connection expires.

</details>

### UDP socket stress test

```sh
zig build stats -Doptimize=ReleaseSafe -- --stress-udp
```

This loopback run shares one UDP client across four callers for 1,000,000
lookups. Every tenth query needs TCP and the pool allows one connection.
The benchmark raises the UDP rate limit only on its own loopback server.
It checks each answer count, transport totals and retry accounting and
returns an error if a lookup fails.

One Windows x86-64 run with Zig 0.15.2 completed all 1,000,000 lookups
with one UDP send per lookup, 100,000 successful TCP fallbacks, one TCP
connection and zero timeouts. All 11 socket setup resource errors recovered
on the first retry. These errors occurred naturally and may be absent on
other runs. The [regression tests](src/client/udp_setup.zig) also exercise
forced failures, cancellation and deadline expiry.

```text
     QPS   p50 ms   p95 ms   p99 ms   Resource errors   Retries   Recovered   Failed retries
 14511.6    0.263    0.392    0.489                11        11          11                0
```

<details>
<summary>UDP recovery benchmark comparison</summary>

Five complete pairs of `--summary` and `--benchmark-pool` runs compared
the recovery build with `677d74c` on Windows x86-64, Zig 0.15.2 ReleaseSafe.
An incomplete pair was rerun after the baseline returned `NetworkError`.
Median UDP A throughput moved from 3,851 to 3,815 QPS. The four-caller,
one-connection scenario with 10% fallback varied more, dropping from
11,507 to 9,581 QPS.

A follow-up used the same baseline benchmark code for both builds, running
only the four pooled scenarios below in 16 alternating pairs. Each row
covered 800 lookups per run. The QPS change is the median of the percentage
changes within individual pairs. The latency columns show median p99 in ms.

| Callers | Fallback | Cap | Paired QPS change | p99 before | p99 after |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 10% | 4 | +1.2% | 0.452 | 0.437 |
| 4 | 10% | 1 | −3.6% | 0.650 | 0.678 |
| 4 | 10% | 4 | −3.8% | 0.624 | 0.618 |
| 4 | 100% | 1 | −3.9% | 0.626 | 0.675 |

The concurrent cases were slower on balance, though each scenario had
both faster and slower runs. The comparison does not isolate a cause.

</details>

## Modules & Layout

Import `dns` through [src/root.zig](src/root.zig). The package exposes both
short names such as `dns.Client` and `dns.Message` and the existing namespaces
such as `dns.client.Config` and `dns.protocol.Reader`. Applications can keep
using those names as the implementation moves between files.

| Area | Where to start |
| --- | --- |
| [Client API](src/client.zig) | [Core](src/client/core.zig) owns client state, connection setup, cancellation and shutdown. |
| Query I/O | [Exchange](src/client/exchange.zig) registers queries and receives unicast UDP replies. [UDP setup](src/client/udp_setup.zig) handles socket retries and the first send. The [reader](src/client/reader.zig) dispatches TCP and multicast replies and wakes pending callers. |
| Resolution | [Typed lookups](src/client/lookup.zig) check DNS status and follow CNAMEs. [Discovery](src/client/discovery.zig) uses [SRV ordering](src/srv.zig) and enforces the service policy across follow-up lookups. |
| TCP fallback | [Fallback](src/client/fallback.zig) retries a truncated UDP reply within the original deadline. The optional [pool](src/client/tcp_pool.zig) manages exclusive leases and idle expiry. |
| Multicast | [MulticastClient](src/multicast.zig) selects the interface and sends mDNS queries. [Collection](src/client/multicast.zig) matches, deduplicates and limits responses. |
| [Protocol API](src/protocol.zig) | [Type definitions](src/protocol/types.zig) cover headers, names, records and TXT data. The [reader](src/protocol/reader.zig) validates wire data and bounds allocation. The [writer](src/protocol/writer.zig) compresses names. [Framing](src/protocol/frame.zig) handles TCP length prefixes. |
| Monitoring | [Client statistics](src/stats.zig) track outcomes and [latency histograms](src/stats/latency.zig). The [Prometheus exporter](src/stats/prometheus.zig) serializes snapshots. |
| Networking | [Socket helpers](src/net.zig) cover UDP, TCP, multicast, deadlines and resolver configuration. [Windows TCP setup](src/windows_connect.zig) uses Winsock. |
| Server | [Server](src/server.zig) runs UDP and TCP handlers with per-request arenas, UDP truncation and connection limits. |

## Build & Test

```sh
zig build
zig build test --summary all
zig build test -Doptimize=ReleaseSafe --summary all
```

Tests run offline. Network integration tests use loopback. The normal suite includes
256 deterministic parser cases, a compressed wire fixture with allocation-failure
checks, and the seed corpus for Zig's native label fuzz target.

The [client](tests/client_tests.zig), [server](tests/server_tests.zig),
[fallback](tests/fallback_tests.zig) and [monitoring](tests/stats_tests.zig)
suites share [loopback fixtures](tests/support/mock_server.zig).
[Pooling](tests/pool_tests.zig), [multicast](tests/multicast_tests.zig),
[SRV](tests/srv_tests.zig) and the [wire protocol](tests/protocol_tests.zig)
have dedicated suites. The internal [client tests](src/client.zig) include
simulated [UDP setup faults](src/client/udp_setup.zig) so the retry paths
are tested even when the OS has plenty of free sockets. Register new test roots in [build.zig](build.zig).

<details>
<summary>Performance check for the module split</summary>

Five paired Windows x86-64 runs compared `c5b2ab2` with `0e0522c` using Zig
0.15.2 in ReleaseSafe mode. The builds took turns running first.
The `--summary` and `--benchmark-pool` workloads above covered 65,000
lookups per build across 20 scenarios. Selected medians are shown below.
Latency is in milliseconds across all queries in each scenario.

| Workload | QPS before | QPS after | Change | p95 before → after | p99 before → after |
| --- | ---: | ---: | ---: | ---: | ---: |
| A over UDP | 4,111.1 | 4,193.1 | +2.0% | 0.327 → 0.315 | 0.414 → 0.388 |
| AAAA over UDP | 4,247.1 | 4,038.9 | -4.9% | 0.315 → 0.331 | 0.374 → 0.390 |
| NXDOMAIN over UDP | 4,197.4 | 4,170.7 | -0.6% | 0.319 → 0.320 | 0.365 → 0.370 |
| 40 A over reused TCP | 16,391.8 | 17,176.2 | +4.8% | 0.088 → 0.088 | 0.129 → 0.099 |
| 40 A with fresh TCP fallback | 1,180.3 | 1,197.6 | +1.5% | 1.039 → 1.013 | 1.105 → 1.105 |
| 4 callers, 1% fallback, cap 4 | 14,149.3 | 14,286.3 | +1.0% | 0.367 → 0.356 | 0.529 → 0.536 |
| 4 callers, 10% fallback, cap 1 | 13,303.7 | 13,194.8 | -0.8% | 0.405 → 0.387 | 0.589 → 0.778 |
| 4 callers, 10% fallback, cap 4 | 12,868.2 | 13,518.1 | +5.1% | 0.417 → 0.393 | 0.557 → 0.567 |
| 4 callers, 100% fallback, cap 4 | 9,633.3 | 9,402.5 | -2.4% | 0.491 → 0.503 | 0.589 → 0.612 |

Two scenarios had larger differences in the first comparison. In 20 more
pairs running only those scenarios, median AAAA throughput went from
4,190 to 4,242 QPS. With four callers, 10% fallback and a one-connection
cap, median p99 went from 0.533 to 0.559 ms. The smaller gap in the repeat
runs makes the size of that tail latency change uncertain.

Repeated runs open thousands of short-lived TCP connections. One pair was
rerun after the original build returned `NetworkError` and Windows showed
over 15,000 loopback sockets in `TIME_WAIT`. Only complete pairs are included.
Allow time for sockets to expire between batches. Loopback measurements vary
with host load and scheduling.

</details>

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
zig build stats -- --pool
zig build stats -- --pool --prometheus
zig build stats -Doptimize=ReleaseSafe -- --summary --pool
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
| `tcp_connect` | TCP socket setup and connection establishment, ending before reader startup. Includes direct connects, prewarming and actual fallback connection attempts. Reuse adds no sample. |
| `tcp_fallback` | TCP retries from the decision to retry through connection, response, cleanup and typed lookup validation. Excludes the original UDP exchange. |
| `tcp_fallbacks`, `multicast_duplicates` | TCP retries started and duplicate replies suppressed per multicast collection. |

A successful UDP-to-TCP retry normally contributes **one successful query
and two sends**. Replaying a query on a replacement stream can add another
TCP send within that same fallback. SRV discovery counts the SRV query and each follow-up A or AAAA
query separately. A query rejected before sending still has an outcome.
All counters cover one client's lifetime. Only `qpsSince` uses the interval
between snapshots. Rates and latency summaries return zero without samples.

### UDP socket health

The demo prints socket setup totals. Read the same fields from `client.stats()`.
Each unicast UDP setup publishes its counters together when it finishes.
Retrying setup adds to the original lookup latency. It does not increment the
query count or send another DNS packet.

| Field | What it counts |
| --- | --- |
| `udp_socket_resource_errors` | Each `SystemResources` error during UDP socket creation or connect, including the initial attempt and errors with retries disabled. |
| `udp_socket_retries` | Additional setup attempts actually started. |
| `udp_socket_recoveries` | Setups that succeeded after at least one retry, counted once each. |
| `udp_socket_retry_failures` | Setups that ended unsuccessfully after starting a retry, including cancellation or timeout. |
| `udpSocketRecoveryPercent()` | Recoveries divided by recoveries plus failed retry sequences, as a percentage. Returns zero without samples. |

A setup that succeeds on its third attempt adds two resource errors, two
retries and one recovery. A later write or response failure affects the DNS
outcome separately. See [response handling](#response-handling) for the retry
limit and [the loopback stress test](#udp-socket-stress-test) for a longer run.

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

### Pool monitoring

With `--pool` the demo normally completes five fallbacks with one TCP connect
and four hits (80% reuse). Inspect `client.stats().pool` for a
`dns.TcpPoolStats` snapshot. Disabled pools report zeros.

| Field or method | What it measures |
| --- | --- |
| `active`, `idle`, `connecting`, `waiting` | Leased sockets, available sockets, in-progress connects and queued callers. |
| `created` | Successful connections including prewarming. |
| `hits`, `misses` | A hit leases an idle socket. A miss starts a new connection attempt, including failed attempts and excluding prewarming. |
| `hitPercent()`, `missPercent()` | Lifetime percentages of hits plus misses. Both return zero before the first decision. |
| `acquisition` | Time to obtain a socket, including queueing and connecting. Includes failed acquisitions. Use `acquisition.percentileMs(95)`. |
| `exhaustions` | Acquisitions that had to wait for capacity, counted once each. |
| `idle_evictions`, `stale_evictions` | Sockets expired by policy and streams discarded after a failed health check or incomplete exchange, including cancellation or timeout. |
| `reconnect_attempts`, `reconnect_failures` | Replacement connection attempts after stale streams and how many failed to connect. |

Watch `waiting`, `exhaustions` and acquisition p95 together when tuning the cap.
A high hit rate can coexist with long waits for a busy socket.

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

The `dns_client_tcp_pool_` prefix covers the four live gauges above, the
`hit_ratio` and `miss_ratio` gauges (0 to 1), counters named after the fields
with a `_total` suffix, and the `acquisition_duration_seconds` histogram.

The four [UDP setup counters](#udp-socket-health) use their field names
with the `dns_client_` prefix and `_total` suffix. Check recoveries alongside
failures. A timeout or cancellation before the first retry can leave a
resource error without either outcome.

Example PromQL for a single target follows.

```promql
sum(rate(dns_client_queries_total[5m])) by (type)
histogram_quantile(0.95, sum by (le) (rate(dns_client_query_duration_seconds_bucket[5m])))
histogram_quantile(0.95, sum by (le) (rate(dns_client_tcp_connect_duration_seconds_bucket[5m])))
histogram_quantile(0.99, sum by (le) (rate(dns_client_tcp_fallback_duration_seconds_bucket[5m])))
sum by (outcome) (rate(dns_client_tcp_fallback_completed_total[5m]))
histogram_quantile(0.95, sum by (le) (rate(dns_client_tcp_pool_acquisition_duration_seconds_bucket[5m])))
rate(dns_client_tcp_pool_exhaustions_total[5m])
rate(dns_client_udp_socket_resource_errors_total[5m])
increase(dns_client_udp_socket_retry_failures_total[5m])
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

### Opt-in TCP pooling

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
See [pool monitoring](#pool-monitoring) and the [benchmark results](#tcp-pooling-benchmarks).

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
