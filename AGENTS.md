<!-- SPDX-License-Identifier: MIT OR Apache-2.0 -->

# termprims — AI Agent Guide

## Read first

1. This file — repo-specific operational rules
2. `AGENTS.local.md` if present (untracked; machine-local only)
3. `README.md` — product identity
4. `docs/spec/slice-1.md` and `docs/spec/decoder-transitions.json` — normative contract

`termprims` is a **Profile B leaf primitive** with zero runtime dependencies in
every operating tree and `#![forbid(unsafe_code)]` in Rust.

## Quick reference

| Task | Command |
| --- | --- |
| Full gate | `make check` |
| Fast gate | `make precommit` |
| Rust tests | `make test-rust` |
| Leaf dependency check | `make deps-check` |
| Spec JSON check | `make spec-check` |
| TypeScript check | `make ts-check` |

## Rules

- Read `docs/spec/slice-1.md` before changing any implementation. Behavior
  changes start in the specification, then the independently authored
  conformance suite, then all operating trees.
- Never generate conformance expectations from an implementation tree.
- Start every source file with `SPDX-License-Identifier: MIT OR Apache-2.0`.
- Keep all public APIs free of OS/PTY syscalls, wall clocks, environment
  lookups, and sibling prim types.
- Do not add runtime dependencies to Rust crates or `bindings/typescript`.
- Do not write `unsafe` code.
- Do not commit secrets, raw operator terminal captures, internal planning IDs,
  or local paths. See
  [3 Leaps OSS Sensitive Local Data](https://github.com/3leaps/oss-policies/blob/main/SENSITIVE-LOCAL-DATA.md).
- Never push without explicit maintainer approval.
