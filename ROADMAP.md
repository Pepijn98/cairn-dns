# DNSClient roadmap

DNSClient 2.0.0 targets Zig 0.17.1 on Windows, Linux and macOS. The next
priorities are more reliable tests, a standalone DNS tool and simpler access
to records the codec already understands.

The versions below group proposals. Scope and release dates remain open.
See the [wiki roadmap](https://github.com/Pepijn98/DNSClient/wiki/Roadmap)
for CLI examples and the [usage guide](https://github.com/Pepijn98/DNSClient/wiki/Usage)
for features available today.

## Standalone DNS tool

Start with a small `dns` executable that uses the public library API. Build it
alongside the library as an optional target so library users can keep their
existing build. The first prototype can use the current message codec while
the typed lookup helpers take shape.

- [ ] **Look up records.** Support `dns lookup example.com`, record selection,
  an explicit resolver and forced TCP. Show the responding server, DNS status,
  answers and TTLs.
- [ ] **Reverse an address.** Accept IPv4 and IPv6 and display PTR answers.
- [ ] **Inspect a packet offline.** Read a single DNS message from a file and
  report malformed input without contacting a resolver.
- [ ] **Support scripts.** Add JSON output, diagnostics on stderr and documented
  exit codes for invalid input, DNS failures and transport failures.
- [ ] **Validate the first release.** Test against loopback resolvers and saved
  packets on all three platforms. Include truncated UDP replies, cancellation,
  missing names and timeouts. Publish a usage guide with sample output.

Later commands could compare resolvers, trace delegations, monitor a resolver
or serve a local zone. Decide whether the tool needs a separate repository
after the first release.

## Library milestones

### v2.0.1 · Reliability and coverage

- [ ] Reproduce the intermittent Windows port allocation failure in the
  fallback fixture and make port selection reliable.
- [ ] Exercise TCP frame compaction after more than 4 KiB have been consumed,
  with part of the next frame still buffered.
- [ ] Cover multicast send failures, allocation cleanup, oversized messages
  and IPv6 interface selection.
- [ ] Test partial writes, cancellation during backpressure and shutdown with
  active queries using deterministic synchronization.
- [ ] Publish per-file coverage reports and evaluate a separate Linux
  measurement before adding regression warnings.

The initial Windows Debug measurement covered 2,211 of 2,326 executable
lines in `src/` (95.1%). Aim for 97–98% by testing meaningful behavior.
Keep this target advisory. The [coverage badge](README.md#test-coverage)
tracks the latest successful measurement.

### v2.1.0 · Record lookups and EDNS

- [ ] Add `lookupMx`, `lookupTxt`, `lookupCname` and `lookupPtr` with ownership
  rules consistent with the existing typed lookups.
- [ ] Add EDNS(0) support with configurable UDP payload size and tests for
  truncation, malformed options and fallback under the original deadline.
- [ ] Prioritize CAA, SVCB and HTTPS records. Consider NAPTR, TLSA and SSHFP
  as follow-ups. Include round-trip and malformed-input tests for each type.

### v2.2.0 · Optional response cache

- [ ] Keep caching off by default. Bound memory, entry count and TTLs, with
  LRU eviction and explicit invalidation.
- [ ] Handle positive answers, NXDOMAIN and NODATA separately. Test expiry
  using a controllable clock.
- [ ] Coalesce identical in-flight queries while preserving each caller's
  deadline and cancellation. Expose hits, misses, evictions and memory use.
- [ ] Evaluate an explicit policy for serving stale answers.

### v2.3.0 · Multiple resolvers

- [ ] Support ordered failover, round-robin selection and system resolver
  discovery across platforms.
- [ ] Track latency and failures per resolver. Define retryable failures,
  recovery probes and a shared time budget across attempts.

### v2.4.0 · Encrypted transports

- [ ] Evaluate Zig's TLS and HTTP support, then prototype DNS over TLS
  followed by DNS over HTTPS.
- [ ] Verify hostnames and certificates, support custom trust stores and
  bootstrap addresses, and prevent silent fallback to plaintext.
- [ ] Evaluate connection reuse, session resumption and DNS over QUIC.

### v2.5.0 · Server features

- [ ] Add forwarding, local zones, static overrides and wildcard records.
- [ ] Explore domain-based routing, access controls, filtering and per-client
  rate limits.
- [ ] Add graceful configuration reloads, request logging hooks and counters
  for unexpected server errors.

## Tooling and longer-term ideas

- [ ] Schedule extended parser fuzzing and a separate compatibility check
  against Zig development builds. Keep benchmarks manual.
- [ ] Generate API documentation, expand ownership and error-handling guides,
  and publish a protocol support matrix, changelog and tagged release notes.
- [ ] Consider ARM64 Linux and Windows, FreeBSD and constrained-memory builds.
- [ ] Evaluate DNSSEC validation with established cryptographic libraries,
  DNS-SD browsing and advertisement, an asynchronous API and C bindings.

Across milestones, preserve the synchronous API, cancellation, bounded
resource use and end-to-end deadlines. Keep new dependencies optional where
practical and use targeted measurements for performance changes.
