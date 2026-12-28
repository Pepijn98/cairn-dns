# AGENTS.md

Guidelines for coding agents working on Cairn (`cairn-dns`).

## Project overview

- **Library:** `dns` Zig module (package `cairn_dns`, v2.0.0) — synchronous DNS
  client, server, and wire codec with UDP/TCP, mDNS, SRV discovery, and metrics.
- **Target:** **Zig 0.17.1** on Windows, Linux, and macOS.
- **Dependencies:** None (`build.zig.zon`). Keep new dependencies optional or
  avoided where practical.
- **Related wiki repo:** Documentation and benchmark CSVs live in the
  [Cairn wiki](https://github.com/Pepijn98/cairn-dns/wiki). Its Git remote is
  `https://github.com/Pepijn98/cairn-dns.wiki.git`. When changing docs or
  links across `README.md`, `ROADMAP.md`, and the wiki, verify target pages and
  heading anchors in both repos.

## Build, test, and run commands

Run these commands from the repository root.

```sh
zig build                      # Build static libdns (src/root.zig)
zig build test --summary all   # Unit, loopback integration, and fuzz tests
zig build fuzz                 # Reproducible parser property tests
zig build fuzz -Dfuzz-seed=0 -Dfuzz-cases=256
zig build stats                # Loopback metrics demo (examples/stats.zig)
```

## Repository layout

- `src/` — Library code (`root.zig`, `client.zig`, `server.zig`, `protocol.zig`,
  `srv.zig`, `multicast.zig`, `stats.zig`, `net.zig`, `socket.zig`,
  `runtime.zig`, `windows_connect.zig`, `winsock.zig`, plus `client/`,
  `protocol/`, `stats/`).
- `tests/` — Unit/integration suites (`*_tests.zig`), `parser_fuzz.zig`, and
  `support/`.
- `examples/` — `stats.zig` and `pool_benchmark.zig`.
- `ROADMAP.md` — Proposed milestones and Auger CLI (`auger-dns`) checklist.
- `.github/workflows/` — `tests-windows.yml`, `tests-linux.yml`,
  `tests-macos.yml`, `tests.yml`, `coverage.yml`, `benchmarks.yml`.

## Conventions and constraints

- **Line endings:** `.zig` and `.zon` files MUST use **LF** (enforced in
  `.gitattributes`; `zig fmt` requires LF even with `core.autocrlf=true`).
- **API & runtime invariants:** Preserve the synchronous public API,
  cooperative cancellation, bounded resource consumption, and end-to-end
  deadlines. Keep existing ownership rules consistent across typed lookups.
- **Performance changes:** Back performance changes with targeted measurements;
  keep benchmark runs manual.
- **Git commits:** Use short, imperative subject lines matching existing
  history (e.g., `Add roadmap and link it from README`). Confirm with the user
  before pushing to remote unless already asked.

## Seamless handoff (`HANDOFF.md`)

`HANDOFF.md` at the repo root is local-only (ignored via `.gitignore` and
`.git/info/exclude`). Use it so another agent can take over immediately if a
session hits a usage limit or gets switched mid-task:

1. **At the start** of a multi-step task, overwrite `HANDOFF.md` with the new
   goal, relevant repo paths, and plan.
2. **After each meaningful checkpoint** (before committing/pushing, running long
   commands, or switching phases), update `HANDOFF.md` with what is done, key
   decisions, and the exact next step. Keep it short.
3. **When taking over** (e.g., `"Continue from HANDOFF.md"`), read
   `HANDOFF.md` first, then verify actual state with `git status` and
   `git diff` in the project repository before editing. Repeat these checks in
   the local wiki clone when working on wiki pages or links.
4. **Never write secrets, tokens, or credentials** into `HANDOFF.md`.
