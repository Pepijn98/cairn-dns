# Development

[README](../README.md) · [Parser tests](#dns-parser-fuzz-tests) · [Source map](#source-map)

## Moving from Zig 0.15.2

- Build with Zig 0.17.1. Use `-Doptimize=debug` (the default) or `-Doptimize=safe`. The CI job labels remain Debug and ReleaseSafe.
- Use `std.Io.net.IpAddress` for resolver addresses, A/AAAA results, server peers and SRV callbacks. Replace `std.net.Address.parseIp(host, port)` with `std.Io.net.IpAddress.parse(host, port)`. `Client.connectIp` still takes a string and port.
- The DNS client stays synchronous. Use `dns.net.Deadline.init(ms)` for a monotonic deadline. The underlying timestamps now use `std.Io.Timestamp`.
- For low-level socket users, `dns.net.recvFrom` takes an optional pointer to an IP address for the sender. The helper handles native socket address lengths internally.

## Build & Test

To test all three platforms, open [Cross-platform tests](https://github.com/Pepijn98/DNSClient/actions/workflows/tests.yml)
on GitHub, choose **Run workflow** and select a branch. The workflow
also runs when its definition changes on `main`. It checks formatting, builds
the library and runs the full suite with Zig 0.17.1 in Debug and ReleaseSafe
on Windows, Ubuntu and macOS. The [migration run](https://github.com/Pepijn98/DNSClient/actions/runs/52024795789)
passed 86 tests per mode on Linux and macOS and 90 on Windows, including
four extra tests for Windows TCP connection setup.

To run the same checks locally, use Zig 0.17.1 from the repository root.

```sh
zig fmt --check build.zig build.zig.zon src tests examples
zig build
zig build -Doptimize=safe
zig build test --summary all
zig build test -Doptimize=safe --summary all
```

Tests run offline. Network integration tests use loopback. The normal suite includes
256 deterministic parser cases, a compressed wire fixture with allocation-failure
checks, and the seed corpus for Zig's native label fuzz target.

The [client](../tests/client_tests.zig), [server](../tests/server_tests.zig),
[fallback](../tests/fallback_tests.zig) and [monitoring](../tests/stats_tests.zig)
suites share [loopback fixtures](../tests/support/mock_server.zig).
[Pooling](../tests/pool_tests.zig), [multicast](../tests/multicast_tests.zig),
[SRV](../tests/srv_tests.zig) and the [wire protocol](../tests/protocol_tests.zig)
have dedicated suites. The internal [client tests](../src/client.zig) include
simulated [UDP setup faults](../src/client/udp_setup.zig) so the retry paths
are tested even when the OS has plenty of free sockets. Register new test roots in [build.zig](../build.zig).

## DNS parser fuzz tests

```sh
zig build fuzz --summary all
zig build fuzz -Dfuzz-cases=100000 -Dfuzz-seed=0 -Doptimize=safe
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

## Source map

Import `dns` through [src/root.zig](../src/root.zig). The package exposes both
short names such as `dns.Client` and `dns.Message` and the existing namespaces
such as `dns.client.Config` and `dns.protocol.Reader`. Applications can keep
using those names as the implementation moves between files.

| Area | Where to start |
| --- | --- |
| [Client API](../src/client.zig) | [Core](../src/client/core.zig) owns client state, connection setup, cancellation and shutdown. |
| Query I/O | [Exchange](../src/client/exchange.zig) registers queries and receives unicast UDP replies. [UDP setup](../src/client/udp_setup.zig) handles socket retries and the first send. The [reader](../src/client/reader.zig) dispatches direct TCP and multicast replies and wakes pending callers. |
| Resolution | [Typed lookups](../src/client/lookup.zig) check DNS status and follow CNAMEs. [Discovery](../src/client/discovery.zig) uses [SRV ordering](../src/srv.zig) and enforces the service policy across follow-up lookups. |
| TCP fallback | [Fallback](../src/client/fallback.zig) retries a truncated UDP reply on the calling thread within the original deadline. The caller owns a fresh socket or an exclusive lease from the optional [pool](../src/client/tcp_pool.zig). |
| Multicast | [MulticastClient](../src/multicast.zig) selects the interface and sends mDNS queries. [Collection](../src/client/multicast.zig) matches, deduplicates and limits responses. |
| [Protocol API](../src/protocol.zig) | [Type definitions](../src/protocol/types.zig) cover headers, names, records and TXT data. The [reader](../src/protocol/reader.zig) validates wire data and bounds allocation. The [writer](../src/protocol/writer.zig) compresses names. [Framing](../src/protocol/frame.zig) handles TCP length prefixes. |
| Monitoring | [Client statistics](../src/stats.zig) track outcomes and [latency histograms](../src/stats/latency.zig). The [Prometheus exporter](../src/stats/prometheus.zig) serializes snapshots. |
| Networking | [Socket helpers](../src/net.zig) cover UDP, TCP, multicast, deadlines and resolver configuration. [Native sockets](../src/socket.zig) and [Winsock bindings](../src/winsock.zig) support [Windows TCP setup](../src/windows_connect.zig). [Runtime helpers](../src/runtime.zig) provide synchronization and monotonic time. |
| Server | [Server](../src/server.zig) runs UDP and TCP handlers with per-request arenas, UDP truncation and connection limits. |
