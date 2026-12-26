# dns for Zig

A client, server and wire codec for DNS over UDP and TCP, with multicast DNS,
SRV discovery and built-in metrics. Supports Zig 0.15+ on Windows, Linux and
macOS without external dependencies or libc.

[Quick start](#quick-start) · [Usage](docs/usage.md) · [Monitoring](docs/monitoring.md) · [Benchmarks](docs/benchmarks.md) · [Development](docs/development.md)

## DNS lookup stats

Local Windows x86-64 baseline, Zig 0.15.2, ReleaseSafe. Each row shows the median of five
runs of 200 sequential lookups against a local resolver. **All 5,000 lookups
returned the expected result**, including 1,000 NXDOMAIN replies.

| Lookup | Queries/s | p50 ms | p95 ms | p99 ms | RX bytes/query |
| --- | ---: | ---: | ---: | ---: | ---: |
| A over UDP | 4,137.6 | 0.234 | 0.316 | 0.392 | 43 |
| AAAA over UDP | 4,273.9 | 0.220 | 0.298 | 0.332 | 55 |
| NXDOMAIN over UDP | 4,217.9 | 0.233 | 0.289 | 0.335 | 30 |
| 40 A records over reused TCP | 18,117.1 | 0.050 | 0.084 | 0.116 | 668 |
| 40 A records with UDP → TCP fallback | 1,204.6 | 0.819 | 0.972 | 1.129 | 696 |

The last two rows fetch the same answer. It exceeds the resolver’s 512-byte
UDP limit, so every lookup in the last row receives a truncated reply and
opens a new TCP connection. Loopback measurements exclude internet latency.

**When does pooling help?** With four callers and 10% fallback, reusing TCP
connections cut p95 from 1.027 to 0.397 ms and connections from 80 to 4.
At 1% fallback, p95 rose slightly. [Pooling is opt-in](docs/usage.md#opt-in-tcp-pooling).

[Windows, Linux and macOS results](docs/benchmarks.md#runner-comparison) · [Million-query stress test](docs/benchmarks.md#sustained-load) · [Methodology](docs/benchmarks.md#reproduce-the-run)

## Quick start

From the repository root, build the library, run the offline tests and try
the live statistics demo against a loopback resolver.

```sh
zig build
zig build test --summary all
zig build stats
```

### Look up an IPv4 address

Import [the library](src/root.zig) as `dns`. This example sends a query to
`8.8.8.8`. Replace it with your preferred resolver.

```zig
const std = @import("std");
const dns = @import("dns");

pub fn main() !void {
    const allocator = std.heap.page_allocator;
    const client = try dns.Client.connectIp(allocator, "8.8.8.8", 53, .udp);
    defer client.deinit();

    const addresses = try client.lookupA("example.com", 443);
    defer allocator.free(addresses);

    for (addresses) |address| std.debug.print("{f}\n", .{address});
    std.debug.print("{f}\n", .{client.stats()});
}
```

Typed lookups retry truncated UDP answers over TCP within the original
deadline. Use `client.query()` to inspect the raw reply, including its DNS
status and truncation flag.

## Guides

| Task | Where to start |
| --- | --- |
| Configure a resolver or reuse connections | [Client examples](docs/usage.md#client) · [TCP pool settings](docs/usage.md#opt-in-tcp-pooling) · [Cancellation](docs/usage.md#cooperative-cancellation) |
| Discover services or parse packets | [SRV](docs/usage.md#srv-operation-budgets) · [mDNS](docs/usage.md#multicast-dns) · [Wire format](docs/usage.md#wire-format) |
| Run a DNS server | [Server example](docs/usage.md#dns-server) · [UDP limits](docs/usage.md#server-exposure-and-udp-limits) · [TCP limits](docs/usage.md#tcp-server-limits) |
| Monitor a client | [Counters and latency](docs/monitoring.md#reading-a-snapshot) · [Socket health](docs/monitoring.md#udp-socket-health) · [Prometheus](docs/monitoring.md#prometheus) |
| Reproduce results or contribute | [Benchmarks](docs/benchmarks.md) · [Tests and fuzzing](docs/development.md) · [Source map](docs/development.md#source-map) |

Originally ported from [orlandos-nl/DNSClient](https://github.com/orlandos-nl/DNSClient).
