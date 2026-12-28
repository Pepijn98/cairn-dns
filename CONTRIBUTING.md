# Contributing to Cairn

Cairn is a DNS library for Zig on Windows, Linux and macOS. A small
reproduction, a regression test or a clearer example can be as useful as a
code change.

## Report a problem or suggest a feature

- **Security concerns** should go through the [security policy](SECURITY.md).
  Keep sensitive details out of issues and pull requests.
- **Bugs** are easiest to investigate with a [bug report](https://github.com/Pepijn98/cairn-dns/issues/new?template=bug_report.yml)
  that others can reproduce with a loopback resolver or a synthetic packet.
  Replace internal hostnames and addresses with examples before posting.
- **Feature requests** should describe what you're trying to do. Check the
  [roadmap](ROADMAP.md) and [existing issues](https://github.com/Pepijn98/cairn-dns/issues)
  first. If you don't find a match, [propose a feature](https://github.com/Pepijn98/cairn-dns/issues/new?template=feature_request.yml)
  with a short example of how you'd use it.

## Build and test

Use **Zig 0.17.1**. Create a branch from `master` and run these commands from
the repository root. The tests use loopback networking and need no public DNS
resolver.

```sh
zig fmt --check build.zig build.zig.zon src tests examples
zig build
zig build test --summary all
zig build test -Doptimize=safe --summary all
```

If a parser test fails, copy the replay command printed by the test. For
example, to rerun just case 42, use `zig build fuzz -Dfuzz-seed=42 -Dfuzz-cases=1`.

## Prepare a pull request

1. Keep the change focused. For a bug fix, add a regression test under
   [tests/](tests/) that fails before the fix. For network tests, use
   [the loopback helpers](tests/support/) where possible.
2. Preserve cancellation and end-to-end deadlines across retries. If you
   change a public API, explain how existing callers are affected and update
   the relevant examples. Keep `.zig` and `.zon` files on LF line endings.
3. Open a pull request against `master`. Explain the problem, link any
   related issue and list the checks and platforms you ran. For performance
   claims, include before-and-after measurements on the same machine.

For documentation-only changes, check the affected examples, links and
headings. The [wiki](https://github.com/Pepijn98/cairn-dns/wiki) lives in a
separate repository, so link any wiki page that also needs an update.
