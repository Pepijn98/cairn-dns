# dns for Zig

A client, server and wire codec for DNS over UDP and TCP, with multicast DNS,
SRV discovery and built-in metrics. Targets **Zig 0.17.1** on Windows, Linux and
macOS. [Upgrading from 0.15.2](docs/development.md#moving-from-zig-0152)

[Quick start](#quick-start) · [Usage](docs/usage.md) · [Monitoring](docs/monitoring.md) · [Benchmarks](docs/benchmarks.md) · [Development](docs/development.md)

## DNS lookup stats

The client and resolver ran on the same GitHub runner, so these numbers
exclude internet latency. Each cell shows median **queries/s · p95 in ms** across
five rounds of 200 sequential lookups with Zig 0.17.1 in safe mode.

| Lookup | Windows | Linux | macOS |
| --- | ---: | ---: | ---: |
| A over UDP | 9,794 · 0.118 | 31,479 · 0.032 | 13,659 · 0.100 |
| AAAA over UDP | 9,894 · 0.115 | 32,873 · 0.032 | 12,001 · 0.108 |
| NXDOMAIN over UDP | 10,086 · 0.110 | 33,007 · 0.032 | 13,689 · 0.093 |
| 40 A records, TCP reused | 21,805 · 0.053 | 26,277 · 0.041 | 13,096 · 0.112 |
| 40 A records, UDP → TCP | 1,470 · 0.829 | 3,542 · 0.311 | 3,105 · 0.399 |

The last two rows fetch the same reply. A truncated UDP response requires a
fresh TCP connection unless the client can reuse one. With four callers and
10% fallback, [TCP pooling](docs/usage.md#opt-in-tcp-pooling) cut p95 by 91%
on Windows and 82% on Linux. On macOS, p95 barely changed and throughput fell 17%.

Each runner also completed **one million lookups without a timeout or failure**.

[Full results](docs/benchmarks.md#runner-comparison) · [Stress test and memory](docs/benchmarks.md#sustained-load) · [Methodology](docs/benchmarks.md#reproduce-the-run)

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
