# Monitoring a client

[README](../README.md) · [Counters](#reading-a-snapshot) · [UDP](#udp-socket-health) · [TCP](#tcp-connections-and-fallbacks) · [Pool](#pool-monitoring) · [Prometheus](#prometheus)

Run [the loopback demo](../examples/stats.zig) to see a table update every ten
queries, followed by TCP setup and fallback timings. Five of the 50 queries
ask for a missing name. Five replies are truncated, so the UDP truncation
rate is 10% and the client retries five times over TCP. See
[DNS lookup stats](benchmarks.md#dns-lookup-stats) for a comparison without pauses.

```sh
zig build stats
zig build stats -- --prometheus
zig build stats -- --pool
zig build stats -- --pool --prometheus
zig build stats -Doptimize=ReleaseSafe -- --summary --pool
```

## Reading a snapshot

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

## UDP socket health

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
outcome separately. See [response handling](usage.md#response-handling) for the retry
limit and [the loopback stress test](benchmarks.md#udp-socket-stress-test) for a longer run.

## TCP connections and fallbacks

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

## Pool monitoring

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

## Prometheus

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
