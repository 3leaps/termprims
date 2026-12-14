<!-- SPDX-License-Identifier: MIT OR Apache-2.0 -->

# termprims

Portable, zero-dependency terminal byte-stream interpretation, paste policy
assessment, bounded output projection, and detached-session replay.

Given the same bytes, policy, limits, and time inputs, every supported language
tree reaches the same decision and emits the same bytes.

## Status

**`v0.1.0` (bootstrapping):** Profile B leaf library with parallel native
implementations in Rust (`crates/termprims`) and browser-safe TypeScript ESM
(`bindings/typescript`), validated against a shared, independently authored
conformance suite (`conformance/` and `conformance/v2/`). Pure Go
(`CGO_ENABLED=0`) and pure Python (`py3-none-any`) follow on the same contract.

## Specification

- [Slice 1 Contract Specification](docs/spec/slice-1.md) (`v1-draft-07`)
- [Normative Decoder Transition Table](docs/spec/decoder-transitions.json)
- [Slice 2 Detached-Session Contract Specification](docs/spec/slice-2.md) (`v2-draft-05`)
- [Conformance Suite (v1)](conformance/README.md) and [Detached-Session Catalog (v2)](conformance/v2/README.md)

## License

Dual-licensed under [MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE), at your
option. See [NOTICE](NOTICE).
