# Loopback benchmarks

[README](../README.md) · [Runner comparison](#runner-comparison) · [Reproduce](#reproduce-the-run) · [Lookup stats](#dns-lookup-stats) · [TCP pooling](#tcp-pooling-benchmarks) · [UDP stress test](#udp-socket-stress-test)

These tests run the client and resolver on the same machine. Compare runs on the same host to isolate client changes. A remote resolver adds network delay and its own processing time.

## Runner comparison

[GitHub Actions run 52020045685](https://github.com/Pepijn98/DNSClient/actions/runs/52020045685) · [Commit ab8243c](https://github.com/Pepijn98/DNSClient/commit/ab8243c876bd54ea292af0ada706423831f72f68) · [All 303 measurements (CSV)](benchmarks.csv)

**3,195,000 lookups completed across three runners** on 26 December 2026
using Zig 0.15.2 ReleaseSafe. Linux led for small UDP queries. macOS had the
lowest p95 for a fresh TCP fallback. Pooling had its largest effect on
Windows when four callers shared the client.

| Hosted runner | Processor reported by the VM | Logical CPUs | RAM |
| --- | --- | ---: | ---: |
| Windows Server 2025 | AMD EPYC 7763, x86-64 | 2 | 8.0 GiB |
| Ubuntu 24.04.5 | AMD EPYC 7763, x86-64 | 2 | 7.7 GiB |
| macOS 15.8.3 | Apple M2 Pro, ARM64 | 5 | 14.0 GiB |

Each platform used one VM. CPU architecture, available cores, scheduling
and host load all affect these numbers. Use the same-runner comparisons
below when deciding whether to enable pooling.

### Sequential lookups

Each pair of columns shows median queries per second and p95 latency in
milliseconds across five rounds. The two large-answer rows return the same
40 addresses. Reused TCP starts connected. UDP fallback includes a truncated
reply, a new TCP connection and the retry.

| Lookup | Windows QPS | p95 ms | Linux QPS | p95 ms | macOS QPS | p95 ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| A over UDP | 4,367 | 0.255 | 16,529 | 0.075 | 13,268 | 0.101 |
| AAAA over UDP | 4,462 | 0.250 | 16,660 | 0.076 | 13,409 | 0.099 |
| NXDOMAIN over UDP | 4,458 | 0.247 | 17,253 | 0.076 | 13,419 | 0.102 |
| 40 A records, TCP reused | 9,679 | 0.126 | 14,223 | 0.084 | 11,510 | 0.114 |
| 40 A records, UDP → TCP | 849 | 1.369 | 3,121 | 0.376 | 3,401 | 0.357 |

The fallback throughput ranges overlapped. Linux recorded 3,039–3,192 QPS
and macOS 2,795–3,665 QPS. The median difference is small relative to the
variation on macOS.

### When does pooling help?

Four callers shared one client. Of 800 lookups per round, 80 needed TCP.
Each cell compares **pooling off → up to four connections**. Latency covers
all lookups, including those that finished over UDP.

| Runner | QPS | p95 ms | p99 ms | TCP connections |
| --- | ---: | ---: | ---: | ---: |
| Windows | 4,170 → 7,812 | 6.189 → 0.768 | 10.815 → 2.406 | 80 → 4 |
| Linux | 18,174 → 28,800 | 0.718 → 0.263 | 0.985 → 0.398 | 80 → 3 |
| macOS | 25,213 → 24,492 | 0.388 → 0.309 | 0.468 → 0.461 | 80 → 4 |

- **10% fallback** — Pooling reduced median p95 by 88% on Windows, 63% on
  Linux and 20% on macOS. Median QPS rose 87% and 58% on Windows and Linux,
  respectively, and fell 3% on macOS. Changes compare the five-round medians.
- **1% fallback** — With the same four callers, p95 rose on Windows and
  macOS and fell on Linux. Check your own truncation rate before enabling
  [TCP pooling](usage.md#opt-in-tcp-pooling).
- **100% fallback** — Raising the cap from one to four increased median
  throughput by 36% on Linux and 100% on macOS. On Windows, median QPS
  changed by less than 1% while median waits dropped from 420 to zero.

### Sustained load

Each runner completed **1,000,000 lookups with zero timeouts and zero
failures**. Four callers shared a one-connection pool. All 100,000 TCP
fallbacks succeeded, with 99,999 reuses. No UDP socket setup retries occurred.

| Runner | QPS | p50 ms | p95 ms | p99 ms | Pool waits | MaxRSS |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Windows | 7,473 | 0.463 | 0.839 | 1.126 | 4,070 | 18M |
| Linux | 31,712 | 0.109 | 0.260 | 0.382 | 21,058 | 20M |
| macOS | 12,735 | 0.253 | 0.715 | 1.009 | 14,378 | 182M |

Pool waits count acquisitions that encountered a busy connection. MaxRSS
is Zig's reported peak memory for the benchmark process, including the
resolver and the million-entry timing array. Operating systems account for
memory differently. Repeat the macOS run and track memory over time before
drawing conclusions about the higher peak.

## Reproduce the run

Open [Loopback benchmarks](https://github.com/Pepijn98/DNSClient/actions/workflows/benchmarks.yml)
and select **Run workflow**. Check **Include the million-query UDP stress test**
to repeat the long run. Hardware and results appear in each job's log.

To reproduce locally with Zig 0.15.2, run the first two commands in order
five times, then the third once. The timers exclude compilation.

```sh
zig build stats -Doptimize=ReleaseSafe --summary all -- --summary
zig build stats -Doptimize=ReleaseSafe --summary all -- --benchmark-pool
zig build stats -Doptimize=ReleaseSafe --summary all -- --stress-udp
```

Each round covers five sequential scenarios of 200 lookups each, then
15 pooling scenarios of 800 lookups each. For each metric we take the
median of five reported values. For example, p95 is the median of five
per-round p95s. The stress test is a single measurement per runner.
Each runner uses the same scenario order, so load and accumulated socket
state can influence later rows.

The [CSV](benchmarks.csv) contains all 20 scenarios per round plus the
stress run for each platform. A pool cap of zero disables pooling. Blank
fields are inapplicable or absent from that workload's output.

## DNS lookup stats

The following sections preserve the earlier local Windows measurements
used in the README. They were collected separately from the hosted runs.

Run `zig build stats -Doptimize=ReleaseSafe -- --summary` to compare lookup
paths against the [loopback resolver](../examples/stats.zig). Each run issues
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

## TCP pooling benchmarks

[TCP pooling](usage.md#opt-in-tcp-pooling) is **off by default**. With four concurrent
callers and 10% of replies truncated, enabling it cut p95 from 1.027 to
0.397 ms and reduced TCP connections from 80 to 4. At 1% truncation,
throughput changed little and p95 was slightly higher.

```sh
zig build stats -Doptimize=ReleaseSafe -- --benchmark-pool
```

The [benchmark](../examples/pool_benchmark.zig) starts a fresh loopback resolver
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

## UDP socket stress test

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
other runs. The [regression tests](../src/client/udp_setup.zig) also exercise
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

## Module split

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
