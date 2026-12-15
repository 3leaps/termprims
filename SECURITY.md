<!-- SPDX-License-Identifier: MIT OR Apache-2.0 -->

# Security

## Supported versions

`termprims` is pre-1.0. Security fixes ship as a patch release of the latest
minor release line only; earlier minor lines are not patched. Upgrade to the
latest release to receive fixes.

This policy covers every package built from this repository:

- the Rust crate `termprims`;
- the browser-safe TypeScript ESM package `@3leaps/termprims`.

## Reporting a vulnerability

Report suspected vulnerabilities privately to
[security@3leaps.net](mailto:security@3leaps.net), not in a public issue.
Include the affected package and version, the entrypoint and options used, and a
minimal synthetic reproduction when you have one. Do not send credentials or
private configuration.

We aim to acknowledge a report within five business days and to agree on a fix
and disclosure timeline with you. Please keep the details private until a fixed
release is published.

Examples of what to report privately:

- a crash, panic, or abort on any byte input;
- a decode, paste-check, projection, or replay call that does not finish in
  bounded time or memory within its configured limits;
- terminal escape injection, query/clipboard leakage in historical replay, or
  bracketed-paste framing bypass;
- input that the Rust and TypeScript implementations classify differently in a
  way that matters for security;
- a way around release signature or checksum verification.

General questions about the specification can be discussed in public issues
using synthetic examples.

## Resource limits

All entrypoints enforce finite, caller-configurable `Limits` and
`DetachedLimits` with hard built-in ceilings
([Slice 1 specification](docs/spec/slice-1.md),
[Slice 2 specification](docs/spec/slice-2.md)). Neither limit set is a wall-clock
deadline; callers processing untrusted byte streams should also bound chunk
rates and total input externally.

See also [release signing and verification](docs/security/README.md).
