# SPDX-License-Identifier: MIT OR Apache-2.0

SHELL := /usr/bin/env bash
.DEFAULT_GOAL := check

.PHONY: check precommit test-rust clippy fmt-check deps-check version-check spec-check yaml-check json-check anchors-check workflow-pin-check release-source-check tooling-test surface-scan pack-npm-redirector conformance-check conformance-rust conformance-both ts-check

VERSION := $(shell tr -d '[:space:]' < VERSION)

check: fmt-check clippy test-rust deps-check version-check spec-check yaml-check json-check anchors-check workflow-pin-check release-source-check tooling-test conformance-check conformance-both ts-check

precommit: fmt-check clippy test-rust deps-check version-check spec-check conformance-check conformance-rust

fmt-check:
	cargo fmt --all -- --check

clippy:
	cargo clippy --workspace --all-targets --all-features -- -D warnings

test-rust:
	cargo test --workspace --all-targets --all-features

deps-check:
	bash scripts/deps-check.sh

version-check:
	@test "$(VERSION)" = "$$(sed -n 's/^version = "\(.*\)"/\1/p' Cargo.toml | head -1)" || { echo "VERSION and Cargo.toml differ"; exit 1; }
	@test "$(VERSION)" = "$$(python3 -I -c 'import json; print(json.load(open("bindings/typescript/package.json"))["version"])')" || { echo "VERSION and bindings/typescript/package.json differ"; exit 1; }
	@echo "[ok] version-check ($(VERSION))"

spec-check:
	python3 -I -c 'import json; json.load(open("docs/spec/decoder-transitions.json"))'

yaml-check:
	@if [ -n "$(TERMPRIMS_YAMLPRIMS_BIN)" ]; then \
		python3 -I -B scripts/yaml-check.py; \
	elif [ "$(TERMPRIMS_PRIMS_TOOLS_REQUIRED)" = "1" ]; then \
		echo "error: TERMPRIMS_YAMLPRIMS_BIN is required when TERMPRIMS_PRIMS_TOOLS_REQUIRED=1" >&2; exit 1; \
	else \
		echo "yaml-check: skipping (set TERMPRIMS_YAMLPRIMS_BIN to absolute path of yamlprims CLI)"; \
	fi

json-check:
	@if [ -n "$(TERMPRIMS_CANONPRIMS_BIN)" ]; then \
		python3 -I -B scripts/json-check.py; \
	elif [ "$(TERMPRIMS_PRIMS_TOOLS_REQUIRED)" = "1" ]; then \
		echo "error: TERMPRIMS_CANONPRIMS_BIN is required when TERMPRIMS_PRIMS_TOOLS_REQUIRED=1" >&2; exit 1; \
	else \
		echo "json-check: skipping (set TERMPRIMS_CANONPRIMS_BIN to absolute path of canonprims CLI)"; \
	fi

anchors-check:
	@if [ -n "$(TERMPRIMS_DECERNOR_BIN)" ]; then \
		bash scripts/validate-release-anchors.sh; \
	elif [ "$(TERMPRIMS_PRIMS_TOOLS_REQUIRED)" = "1" ]; then \
		echo "error: TERMPRIMS_DECERNOR_BIN is required when TERMPRIMS_PRIMS_TOOLS_REQUIRED=1" >&2; exit 1; \
	else \
		echo "anchors-check: skipping (set TERMPRIMS_DECERNOR_BIN to absolute path of decernor CLI)"; \
	fi

workflow-pin-check:
	@if [ -n "$(TERMPRIMS_YAMLPRIMS_BIN)" ]; then \
		python3 -I -B scripts/release-workflow-pin.py check; \
	elif [ "$(TERMPRIMS_PRIMS_TOOLS_REQUIRED)" = "1" ]; then \
		echo "error: TERMPRIMS_YAMLPRIMS_BIN is required when TERMPRIMS_PRIMS_TOOLS_REQUIRED=1" >&2; exit 1; \
	else \
		echo "workflow-pin-check: skipping (set TERMPRIMS_YAMLPRIMS_BIN to absolute path of yamlprims CLI)"; \
	fi

release-source-check:
	python3 -I -B scripts/release-source-check.py HEAD

tooling-test:
	bash scripts/release-tooling.test.sh

surface-scan:
	bash scripts/surface-scan.sh

pack-npm-redirector:
	bash scripts/pack-npm-redirector.sh dist/npm-redirector $(VERSION)

conformance-check:
	uv run --with jsonschema python3 conformance/runner/termprims_conformance.py validate
	uv run --with jsonschema python3 conformance/runner/termprims_conformance.py --schema-revision v2 validate
	uv run --with jsonschema python3 -m unittest conformance.runner.test_runner

conformance-rust:
	cargo build --example conformance_adapter
	uv run --with jsonschema python3 conformance/runner/termprims_conformance.py check \
		--adapter 'rust=target/debug/examples/conformance_adapter'
	uv run --with jsonschema python3 conformance/runner/termprims_conformance.py --schema-revision v2 check \
		--adapter 'rust=target/debug/examples/conformance_adapter'

conformance-both:
	cargo build --example conformance_adapter
	@if [ -d bindings/typescript/node_modules ]; then \
		(cd bindings/typescript && npm run build) && \
		uv run --with jsonschema python3 conformance/runner/termprims_conformance.py check \
			--adapter 'rust=target/debug/examples/conformance_adapter' \
			--adapter 'typescript=node bindings/typescript/test/adapter.mjs' && \
		uv run --with jsonschema python3 conformance/runner/termprims_conformance.py --schema-revision v2 check \
			--adapter 'rust=target/debug/examples/conformance_adapter' \
			--adapter 'typescript=node bindings/typescript/test/adapter.mjs'; \
	else \
		uv run --with jsonschema python3 conformance/runner/termprims_conformance.py check \
			--adapter 'rust=target/debug/examples/conformance_adapter' && \
		uv run --with jsonschema python3 conformance/runner/termprims_conformance.py --schema-revision v2 check \
			--adapter 'rust=target/debug/examples/conformance_adapter'; \
	fi

ts-check:
	@if [ -d bindings/typescript/node_modules ]; then \
		(cd bindings/typescript && npx tsc --noEmit && npm run build && npm test); \
	else \
		echo "ts-check: skipping tsc/test (bindings/typescript/node_modules not installed; run npm ci in bindings/typescript)"; \
	fi
