<!-- SPDX-License-Identifier: MIT OR Apache-2.0 -->

# Changelog

All notable changes to `termprims` are documented in this file.

## [0.1.0] - 2026-12-14

### Added

- **Specifications (`docs/spec/`):**
  - Slice 1 contract (`docs/spec/slice-1.md`, `v1-draft-07`) and normative VT500 decoder transition table (`docs/spec/decoder-transitions.json`).
  - Slice 2 detached-session contract (`docs/spec/slice-2.md`, `v2-draft-05`).
- **Conformance Suite (`conformance/`):**
  - 100 v1 cases (stream decoding, mode observation, query classification, paste assessment/preparation, and bounded output projection).
  - 58 v2 detached-session cases (capped ring retention and eviction, ingest-time checkpoints, snapshot/replay and canonical reconciliation, live-handoff filtering, per-screen Kitty keyboard stacks and `modifyOtherKeys`, bounded title extraction and per-viewer coalescing, and inbound bracketed-paste splitting).
  - Versioned JSON schemas and deterministic multi-adapter conformance runner.
- **Rust (`crates/termprims`):**
  - Zero-dependency, `#![forbid(unsafe_code)]` implementation of Slice 1 and Slice 2 primitives with native property and boundary test suites.
- **TypeScript (`bindings/typescript`):**
  - Zero-dependency, pure ES2022 browser-safe ESM implementation of Slice 1 and Slice 2 primitives with native unit and browser smoke tests.
- **CI:**
  - Dual-tree CI gating Rust (Linux, macOS, Windows), TypeScript (Node 20 and 22), both v1 and v2 conformance suites across both adapters, and pinned `yamlprims` / `canonprims` host CLI validation for repository YAML and JSON.
