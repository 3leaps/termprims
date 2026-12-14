# SPDX-License-Identifier: MIT OR Apache-2.0

SHELL := /usr/bin/env bash
.DEFAULT_GOAL := check

.PHONY: check precommit test-rust clippy fmt-check deps-check ts-check spec-check conformance-check conformance-rust conformance-both

check: fmt-check clippy test-rust deps-check spec-check conformance-check conformance-both ts-check

precommit: fmt-check clippy test-rust deps-check spec-check conformance-check conformance-rust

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
	uv run --with jsonschema python3 conformance/runner/termprims_conformance.py --schema-revision v2 validate
	uv run --with jsonschema python3 -m unittest conformance.runner.test_runner

conformance-rust:
	cargo build --example conformance_adapter
	uv run --with jsonschema python3 conformance/runner/termprims_conformance.py check \
		--adapter 'rust=target/debug/examples/conformance_adapter'

conformance-both:
	cargo build --example conformance_adapter
	@if [ -d bindings/typescript/node_modules ]; then \
		(cd bindings/typescript && npm run build) && \
		uv run --with jsonschema python3 conformance/runner/termprims_conformance.py check \
			--adapter 'rust=target/debug/examples/conformance_adapter' \
			--adapter 'typescript=node bindings/typescript/test/adapter.mjs'; \
	else \
		uv run --with jsonschema python3 conformance/runner/termprims_conformance.py check \
			--adapter 'rust=target/debug/examples/conformance_adapter'; \
	fi

ts-check:
	@if [ -d bindings/typescript/node_modules ]; then \
		(cd bindings/typescript && npx tsc --noEmit && npm run build && npm test); \
	else \
		echo "ts-check: skipping tsc/test (bindings/typescript/node_modules not installed; run npm ci in bindings/typescript)"; \
	fi
