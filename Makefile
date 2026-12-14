# SPDX-License-Identifier: MIT OR Apache-2.0

SHELL := /usr/bin/env bash
.DEFAULT_GOAL := check

.PHONY: check precommit test-rust clippy fmt-check deps-check ts-check spec-check conformance-check

check: fmt-check clippy test-rust deps-check spec-check conformance-check ts-check

precommit: fmt-check clippy test-rust deps-check spec-check conformance-check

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

conformance-check:
	uv run --with jsonschema python3 conformance/runner/termprims_conformance.py validate
	uv run --with jsonschema python3 -m unittest conformance.runner.test_runner

ts-check:
	@if [ -d bindings/typescript/node_modules ]; then \
		(cd bindings/typescript && npx tsc --noEmit); \
	else \
		echo "ts-check: skipping tsc (bindings/typescript/node_modules not installed; run npm ci in bindings/typescript)"; \
	fi
