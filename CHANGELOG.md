<!-- SPDX-License-Identifier: MIT OR Apache-2.0 -->

# Changelog

All notable changes to `termprims` are documented in this file.

## [0.1.2] - 2026-12-18

Release tooling, developer-experience, and YAML/editor hygiene patch release (no runtime Rust or TypeScript API changes).

### Added

- **Single-crate release ceremony and verification tooling (`scripts/`, `config/release/`, `docs/security/`):**
  - Explicit external `decernor` checker binding (`release-decernor.sh`), GitHub CLI host/repository guard and preflight verification (`release-gh.sh`, `release-github-preflight.sh`), and signed tag ceremony controls with explicit `TERMPRIMS_RELEASE_TAG` and external `TERMPRIMS_GPG_HOMEDIR`.
  - Release staging, checksum generation, dual OpenPGP + Minisign signing, draft creation/upload, and immutable-release promotion with external pre-publication verification records and post-publication attestation verification (`release-publish.sh`, requiring `gh >= 2.81.0`).
  - Isolated single-crate Cargo publication via credential provider (`release-crate-publish.sh`) and shared hardened standard-library HTTP client (`scripts/release_http.py`) enforcing HTTPS, globally routable unicast destinations, DNS pinning with TLS SNI, non-draining redirects, response size caps, `IncompleteRead` checks, and cancellable end-to-end deadlines.
  - Cryptographic Sigstore provenance and registry byte verification with full retry loops (`release-verify-registries.{sh,py}`) and 14 offline test suites (`config/release/tooling-suites.txt`).
- **Developer experience and dependency policy (`.goneat/`, `scripts/doctor.{sh,py}`, `Makefile`):**
  - Added `.goneat/{dependencies,assess,tools,hooks}.yaml`, `.goneatignore`, host tool doctor (`scripts/doctor.{sh,py}`, `config/doctor-versions.txt`), and standard `Makefile` DX and release targets.
- **Root YAML and editor guardrails (`.yamlfmt`, `.yamllint`, `.editorconfig`, `.github/actionlint.yaml`):**
  - Standardized 2-space YAML indentation and 2-space inline comment padding, added GitHub Actions runner declarations for `actionlint`, formatted workflow files, and refreshed `config/release/release-workflow.sha256`.

### Changed

- **Dependency and metadata alignment:**
  - Updated `deny.toml` to evaluate the all-target workspace graph in sync with `.goneat/dependencies.yaml`.
  - Updated `.fulmen/repo.yaml` bindings metadata and synchronized root and crate `README.md` files.
  - Added `minisign` and explicit `mawk` verification to the Ubuntu CI conformance job.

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
