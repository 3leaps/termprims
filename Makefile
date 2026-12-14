# SPDX-License-Identifier: MIT OR Apache-2.0

SHELL := /usr/bin/env bash
.DEFAULT_GOAL := check

.PHONY: check precommit test-rust clippy fmt-check deps-check ts-check spec-check

check: fmt-check clippy test-rust deps-check spec-check ts-check

precommit: fmt-check clippy test-rust deps-check spec-check

fmt-check:
	cargo fmt --all -- --check

clippy:
	cargo clippy --workspace --all-targets --all-features -- -D warnings

test-rust:
	cargo test --workspace --all-targets --all-features

deps-check:
	bash scripts/deps-check.sh

spec-check:
	python3 -I -c 'import json; json.load(open("docs/spec/decoder-transitions.json"))'

ts-check:
	@if [ -d bindings/typescript/node_modules ]; then \
		(cd bindings/typescript && npx tsc --noEmit); \
	else \
		echo "ts-check: skipping tsc (bindings/typescript/node_modules not installed; run npm ci in bindings/typescript)"; \
	fi
