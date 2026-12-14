<!-- SPDX-License-Identifier: MIT OR Apache-2.0 -->

# termprims

Portable, zero-dependency terminal byte-stream interpretation, paste policy
assessment, and bounded output projection.

Given the same bytes, policy, limits, and time inputs, every supported language
tree reaches the same decision and emits the same bytes.

## Status

**Bootstrapping (`v0.1.0`):** Profile B leaf library with parallel native
implementations in Rust (`crates/termprims`) and browser-safe TypeScript ESM
(`bindings/typescript`), validated against a shared, independently authored
conformance suite (`conformance/`). Pure Go (`CGO_ENABLED=0`) and pure Python
(`py3-none-any`) follow on the same contract.

## Specification

- [Slice 1 Contract Specification](docs/spec/slice-1.md)
- [Normative Decoder Transition Table](docs/spec/decoder-transitions.json)

## License

Dual-licensed under [MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE), at your
option. See [NOTICE](NOTICE).
