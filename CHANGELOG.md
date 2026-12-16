<!-- SPDX-License-Identifier: MIT OR Apache-2.0 -->

# Changelog

All notable changes to `termprims` are documented in this file.

## [0.1.1] - 2026-12-15

Release tooling and packaging hardening patch release (no runtime API changes).

### Added

- **Release workflows and verification (`.github/workflows/`):**
  - Read-only `release.yml` artifact workflow (tag verification, npm tarball, source archive, credential-free crate verification, CycloneDX SBOM).
  - Read-only `crates-verify.yml` manual crate package verification workflow.
  - Environment-gated `registry-publish.yml` workflow for npm OIDC Trusted Publishing (`publish-npm` environment with required reviewer and `v*` tag policy).
- **Release ceremony and verification scripts (`scripts/`, `config/release/`):**
  - Reviewed workflow digest lockfile (`config/release/release-workflow.sha256`) and `release-workflow-pin.py` check.
  - Inert release source check (`release-source-check.py`), signed tag ceremony scripts (`release-tag.sh`, `verify-pinned-tag.sh`, `release-validate-pin.sh`, `release-restore-tag-ref.sh`), crate credential provider (`release-cargo-provider.py`), published release staging (`release-stage-published.sh`), and registry byte/provenance verification (`release-verify-registries.py`).
  - Bare-name npm redirector packager (`pack-npm-redirector.sh`), local public-surface scan script (`surface-scan.sh`), and release tooling unit test suite (`release-tooling.test.sh`).

### Changed

- **Crate packaging (`crates/termprims/`):**
  - Added self-contained `crates/termprims/README.md` with a byte-equality sync check against root `README.md` so `crates/termprims/Cargo.toml` does not reference parent directories.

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
