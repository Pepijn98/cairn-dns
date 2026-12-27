# dns for Zig

[![Minimum Zig version 0.17.1](https://img.shields.io/badge/Zig-0.17.1-F7A41D?logo=zig&logoColor=white)](build.zig.zon)
[![Package version 2.0.0](https://img.shields.io/badge/version-2.0.0-007EC6)](build.zig.zon)
[![Documentation wiki](https://img.shields.io/badge/docs-Wiki-8250DF?logo=github&logoColor=white)](https://github.com/Pepijn98/DNSClient/wiki)
[![Windows line coverage 95.1%](https://img.shields.io/badge/Windows%20line%20coverage-95.1%25-2DA44E)](#test-coverage)
[![Protocols UDP, TCP and mDNS](https://img.shields.io/badge/protocols-UDP%20%7C%20TCP%20%7C%20mDNS-008080)](https://github.com/Pepijn98/DNSClient/wiki/Usage)

[![Windows tests](https://github.com/Pepijn98/DNSClient/actions/workflows/tests-windows.yml/badge.svg?branch=master)](https://github.com/Pepijn98/DNSClient/actions/workflows/tests-windows.yml?query=branch%3Amaster)
[![Linux tests](https://github.com/Pepijn98/DNSClient/actions/workflows/tests-linux.yml/badge.svg?branch=master)](https://github.com/Pepijn98/DNSClient/actions/workflows/tests-linux.yml?query=branch%3Amaster)
[![macOS tests](https://github.com/Pepijn98/DNSClient/actions/workflows/tests-macos.yml/badge.svg?branch=master)](https://github.com/Pepijn98/DNSClient/actions/workflows/tests-macos.yml?query=branch%3Amaster)

A client, server and wire codec for DNS over UDP and TCP, with multicast DNS,
SRV discovery and built-in metrics. Targets **Zig 0.17.1** on Windows, Linux and
macOS. [Upgrading from 0.15.2](https://github.com/Pepijn98/DNSClient/wiki/Development#moving-from-zig-0152)

[Quick start](#quick-start) · [Wiki](https://github.com/Pepijn98/DNSClient/wiki) · [Usage](https://github.com/Pepijn98/DNSClient/wiki/Usage) · [Monitoring](https://github.com/Pepijn98/DNSClient/wiki/Monitoring) · [Benchmarks](https://github.com/Pepijn98/DNSClient/wiki/Benchmarks) · [Development](https://github.com/Pepijn98/DNSClient/wiki/Development)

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
10% fallback, [TCP pooling](https://github.com/Pepijn98/DNSClient/wiki/Usage#opt-in-tcp-pooling) cut p95 by 91%
on Windows and 82% on Linux. On macOS, p95 barely changed and throughput fell 17%.

Each runner also completed **one million lookups without a timeout or failure**.

[Full results](https://github.com/Pepijn98/DNSClient/wiki/Benchmarks#runner-comparison) · [Stress test and memory](https://github.com/Pepijn98/DNSClient/wiki/Benchmarks#sustained-load) · [Methodology](https://github.com/Pepijn98/DNSClient/wiki/Benchmarks#reproduce-the-run)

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

## Test coverage

The coverage badge shows a snapshot from [`2f3e7ec`](https://github.com/Pepijn98/DNSClient/commit/2f3e7ec5de0e13ccacc9374dc0d0c00c2fa60404).
On Windows, all 94 Debug tests passed with Zig 0.17.1. OpenCppCoverage 0.9.9.0
recorded hits on 2,211 of 2,326 executable lines in `src/` (95.1%), counting
each line once across all 10 test binaries.

## Guides

| Task | Where to start |
| --- | --- |
| Configure a resolver or reuse connections | [Client examples](https://github.com/Pepijn98/DNSClient/wiki/Usage#client) · [TCP pool settings](https://github.com/Pepijn98/DNSClient/wiki/Usage#opt-in-tcp-pooling) · [Cancellation](https://github.com/Pepijn98/DNSClient/wiki/Usage#cooperative-cancellation) |
| Discover services or parse packets | [SRV](https://github.com/Pepijn98/DNSClient/wiki/Usage#srv-operation-budgets) · [mDNS](https://github.com/Pepijn98/DNSClient/wiki/Usage#multicast-dns) · [Wire format](https://github.com/Pepijn98/DNSClient/wiki/Usage#wire-format) |
| Run a DNS server | [Server example](https://github.com/Pepijn98/DNSClient/wiki/Usage#dns-server) · [UDP limits](https://github.com/Pepijn98/DNSClient/wiki/Usage#server-exposure-and-udp-limits) · [TCP limits](https://github.com/Pepijn98/DNSClient/wiki/Usage#tcp-server-limits) |
| Monitor a client | [Counters and latency](https://github.com/Pepijn98/DNSClient/wiki/Monitoring#reading-a-snapshot) · [Socket health](https://github.com/Pepijn98/DNSClient/wiki/Monitoring#udp-socket-health) · [Prometheus](https://github.com/Pepijn98/DNSClient/wiki/Monitoring#prometheus) |
| Reproduce results or contribute | [Benchmarks](https://github.com/Pepijn98/DNSClient/wiki/Benchmarks) · [Tests and fuzzing](https://github.com/Pepijn98/DNSClient/wiki/Development) · [Source map](https://github.com/Pepijn98/DNSClient/wiki/Development#source-map) |

Originally ported from [orlandos-nl/DNSClient](https://github.com/orlandos-nl/DNSClient).
