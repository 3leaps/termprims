<!-- SPDX-License-Identifier: MIT OR Apache-2.0 -->

# Changelog

All notable changes to `termprims` are documented in this file.

## [0.1.0] - 2026-12-14

Initial public release of `termprims` for Rust and browser-safe TypeScript ESM:
incremental terminal byte-stream decoding and mode observation, two-stage paste
assessment and framing with exact UTF-8 byte ranges, bounded output projection
with discard accounting, and detached-session history retention, snapshot
replay, canonical reconciliation, keyboard protocol tracking, title coalescing,
and inbound paste splitting.

### Added

- **Rust (`crates/termprims`):**
  - Zero-dependency, `#![forbid(unsafe_code)]` implementation of `StreamDecoder`, `StreamObserver`, `assess_paste`, `prepare_paste`, `sanitize_buffer`, `project_plain_text`, `SessionRing`, `filter_live_handoff`, `KeyboardTracker`, `extract_title`, `TitleCoalescer`, and `InboundSplitter`, with native property and boundary test suites.
- **TypeScript (`bindings/typescript`):**
  - Zero-dependency, pure ES2022 browser-safe ESM implementation of the complete API surface with native unit tests and a browser smoke check.
- **Specifications and guides (`docs/`):**
  - Core contract specification (`docs/spec/slice-1.md`, `v1-draft-07`) and normative VT500 decoder transition table (`docs/spec/decoder-transitions.json`).
  - Detached-session contract specification (`docs/spec/slice-2.md`, `v2-draft-05`).
  - Integration guides (`docs/paste-safety.md`, `docs/detached-sessions.md`), security policy (`SECURITY.md`), and release signing/verification documentation (`docs/security/README.md`).
- **Conformance suite (`conformance/`):**
  - 100 core cases and 58 detached-session cases with versioned JSON schemas and a deterministic multi-adapter conformance runner.
- **CI and verification:**
  - Dual-tree CI gating Rust (Linux, macOS, Windows), TypeScript (Node 20 and 22), all 158 conformance cases across both adapters, and pinned `yamlprims`, `canonprims`, and `decernor` host-CLI checks.
