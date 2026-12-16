# SPDX-License-Identifier: MIT OR Apache-2.0

SHELL := /usr/bin/env bash
.DEFAULT_GOAL := check

PYTHON ?= python3
VERSION := $(shell tr -d '[:space:]' < VERSION)
CRATE ?= termprims

.PHONY: help version all build test clean fmt fmt-check lint clippy test-rust
.PHONY: deps-check deps-cooling deny version-check spec-check yaml-check json-check
.PHONY: anchors-check workflow-pin-check release-source-check fmt-yaml lint-yaml
.PHONY: release-tooling-test tooling-test surface-scan doctor doctor-dev doctor-dx
.PHONY: pack-npm-redirector conformance-check conformance-rust conformance-both
.PHONY: ts-check check precommit prepush pr-final
.PHONY: release-check release-github-preflight release-preflight
.PHONY: release-prepare-tag-message release-tag release-push-tag release-verify-tag
.PHONY: release-verify-remote-tag release-record-anchor release-export-pin
.PHONY: release-validate-pin release-insert-anchors release-tag-source-check
.PHONY: release-crates-fetch release-crate-dry-run release-crate-publish
.PHONY: release-crates-clean release-clean release-download release-notes
.PHONY: release-checksums release-create-draft release-stage release-sign
.PHONY: release-verify release-upload release-publish release
.PHONY: release-stage-published release-verify-registries

# -----------------------------------------------------------------------------
# Standard & DX targets
# -----------------------------------------------------------------------------

help: ## Show available targets
	@awk 'BEGIN {FS = ":.*## "} /^[a-zA-Z0-9_.-]+:.*## / {printf "  %-28s %s\n", $$1, $$2}' $(MAKEFILE_LIST)

version: ## Print repository VERSION
	@echo "$(VERSION)"

all: build test ## Build and test Rust + TypeScript

build: ## Build Rust workspace and TypeScript bindings (if node_modules present)
	cargo build --workspace --all-targets --all-features
	@if [ -d bindings/typescript/node_modules ]; then \
		(cd bindings/typescript && npm run build); \
	fi

test: test-rust conformance-both ts-check ## Run Rust, conformance, and TypeScript test suites

clean: release-clean ## Remove build and local release scratch artifacts
	cargo clean
	rm -rf bindings/typescript/dist

fmt: ## Format Rust and YAML files (using .yamlfmt if installed)
	cargo fmt --all
	@if command -v yamlfmt >/dev/null 2>&1; then \
		yamlfmt .; \
	else \
		echo "fmt: skipping yamlfmt (not found on PATH)"; \
	fi

fmt-check: ## Verify Rust formatting (and YAML formatting when yamlfmt is installed)
	cargo fmt --all -- --check
	@if command -v yamlfmt >/dev/null 2>&1; then \
		yamlfmt -lint .; \
	else \
		echo "fmt-check: skipping yamlfmt (not found on PATH)"; \
	fi

fmt-yaml: ## Format YAML files with yamlfmt (.yamlfmt)
	yamlfmt .

lint-yaml: ## Lint YAML formatting and syntax with yamlfmt and yamllint (.yamlfmt + .yamllint)
	yamlfmt -lint .
	yamllint --strict -c .yamllint .github/ .goneat/ .fulmen/repo.yaml .yamlfmt .yamllint

clippy: ## Run Rust clippy with warnings denied
	cargo clippy --workspace --all-targets --all-features -- -D warnings

lint: clippy ## Run Rust clippy and optional DX linters (goneat assess if installed)
	@if command -v goneat >/dev/null 2>&1; then \
		goneat assess --categories lint --check --fail-on medium --ci-summary --log-level warn --output /dev/null; \
	else \
		echo "lint: skipping goneat assess (not found on PATH)"; \
	fi

test-rust: ## Run Rust workspace tests
	cargo test --workspace --all-targets --all-features

deps-check: ## Enforce leaf and zero-runtime-dependency boundary
	bash scripts/deps-check.sh

deps-cooling: ## Run goneat dependency license and cooling policy check (.goneat/dependencies.yaml)
	goneat dependencies --cooling --licenses

deny: ## Run cargo-deny advisories, bans, licenses, and sources check
	cargo deny --locked check

version-check: ## Verify VERSION matches Cargo.toml and bindings/typescript/package*.json
	@$(PYTHON) -I -c 'import json, pathlib, sys, tomllib; \
		v = pathlib.Path("VERSION").read_text(encoding="utf-8").strip(); \
		ws = tomllib.loads(pathlib.Path("Cargo.toml").read_text(encoding="utf-8"))["workspace"]; \
		pkg = json.loads(pathlib.Path("bindings/typescript/package.json").read_text(encoding="utf-8")); \
		lock = json.loads(pathlib.Path("bindings/typescript/package-lock.json").read_text(encoding="utf-8")); \
		sites = {"Cargo.toml [workspace.package]": ws["package"]["version"], \
		  "bindings/typescript/package.json": pkg["version"], \
		  "bindings/typescript/package-lock.json": lock["version"], \
		  "bindings/typescript/package-lock.json packages[\"\"]": lock["packages"][""]["version"]}; \
		bad = [f"{k}: {s} != {v}" for k, s in sites.items() if s != v]; \
		print("\n".join(bad)) if bad else print(f"[ok] version-check ({v})"); \
		sys.exit(1 if bad else 0)'

spec-check: ## Validate normative spec JSON table
	$(PYTHON) -I -c 'import json; json.load(open("docs/spec/decoder-transitions.json"))'

yaml-check: ## Validate YAML with pinned yamlprims CLI
	@if [ -n "$(TERMPRIMS_YAMLPRIMS_BIN)" ]; then \
		$(PYTHON) -I -B scripts/yaml-check.py; \
	elif [ "$(TERMPRIMS_PRIMS_TOOLS_REQUIRED)" = "1" ]; then \
		echo "error: TERMPRIMS_YAMLPRIMS_BIN is required when TERMPRIMS_PRIMS_TOOLS_REQUIRED=1" >&2; exit 1; \
	else \
		echo "yaml-check: skipping (set TERMPRIMS_YAMLPRIMS_BIN to absolute path of yamlprims CLI)"; \
	fi

json-check: ## Validate JSON with pinned canonprims CLI
	@if [ -n "$(TERMPRIMS_CANONPRIMS_BIN)" ]; then \
		$(PYTHON) -I -B scripts/json-check.py; \
	elif [ "$(TERMPRIMS_PRIMS_TOOLS_REQUIRED)" = "1" ]; then \
		echo "error: TERMPRIMS_CANONPRIMS_BIN is required when TERMPRIMS_PRIMS_TOOLS_REQUIRED=1" >&2; exit 1; \
	else \
		echo "json-check: skipping (set TERMPRIMS_CANONPRIMS_BIN to absolute path of canonprims CLI)"; \
	fi

anchors-check: ## Validate release trust anchors with pinned decernor CLI
	@if [ -n "$(TERMPRIMS_DECERNOR_BIN)" ]; then \
		bash scripts/validate-release-anchors.sh; \
	elif [ "$(TERMPRIMS_PRIMS_TOOLS_REQUIRED)" = "1" ]; then \
		echo "error: TERMPRIMS_DECERNOR_BIN is required when TERMPRIMS_PRIMS_TOOLS_REQUIRED=1" >&2; exit 1; \
	else \
		echo "anchors-check: skipping (set TERMPRIMS_DECERNOR_BIN to absolute path of decernor CLI)"; \
	fi

workflow-pin-check: ## Verify every workflow matches config/release/release-workflow.sha256 and read-only rules
	$(PYTHON) -I -B scripts/release-workflow-pin.py check

release-source-check: ## Verify release source is inert for Cargo packaging
	$(PYTHON) -I -B scripts/release-source-check.py HEAD

release-tooling-test: ## Run all synthetic release-tooling controls listed in config/release/tooling-suites.txt
	bash scripts/release-tooling-test.sh

tooling-test: release-tooling-test ## Alias for release-tooling-test

surface-scan: ## Run limensafe public-surface hygiene scan
	bash scripts/surface-scan.sh

doctor: ## Check release ceremony host tool versions against .goneat/tools.yaml
	scripts/doctor.sh release

doctor-dev: ## Check development host tool versions against .goneat/tools.yaml
	scripts/doctor.sh dev

doctor-dx: ## Check optional DX tool versions against .goneat/tools.yaml
	scripts/doctor.sh dx

pack-npm-redirector: ## Build the bare npm redirector tarball
	bash scripts/pack-npm-redirector.sh dist/npm-redirector $(VERSION)

conformance-check: ## Validate conformance schemas, catalogs, and runner unit tests
	uv run --with jsonschema python3 conformance/runner/termprims_conformance.py validate
	uv run --with jsonschema python3 conformance/runner/termprims_conformance.py --schema-revision v2 validate
	uv run --with jsonschema python3 -m unittest conformance.runner.test_runner

conformance-rust: ## Run v1 and v2 conformance suites against the Rust adapter
	cargo build --example conformance_adapter
	uv run --with jsonschema python3 conformance/runner/termprims_conformance.py check \
		--adapter 'rust=target/debug/examples/conformance_adapter'
	uv run --with jsonschema python3 conformance/runner/termprims_conformance.py --schema-revision v2 check \
		--adapter 'rust=target/debug/examples/conformance_adapter'

conformance-both: ## Run v1 and v2 conformance suites against Rust and TypeScript adapters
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

ts-check: ## Type-check, build, and test TypeScript bindings
	@if [ -d bindings/typescript/node_modules ]; then \
		(cd bindings/typescript && npx tsc --noEmit && npm run build && npm test); \
	else \
		echo "ts-check: skipping tsc/test (bindings/typescript/node_modules not installed; run npm ci in bindings/typescript)"; \
	fi

check: fmt-check clippy test-rust deps-check version-check spec-check yaml-check json-check anchors-check workflow-pin-check release-source-check release-tooling-test conformance-check conformance-both ts-check ## Full repository quality gate

precommit: fmt-check clippy test-rust deps-check version-check spec-check workflow-pin-check conformance-check conformance-rust ## Fast pre-commit gate

prepush: check surface-scan ## Pre-push gate

pr-final: check ## Final pre-PR gate with required surface scan
	TERMPRIMS_SURFACE_SCAN_REQUIRED=1 bash scripts/surface-scan.sh

# -----------------------------------------------------------------------------
# Release ceremony (PDR-0008 / PDR-0010, single-crate termprims)
# -----------------------------------------------------------------------------
# Release stages must not overlap under `make -j`.
.NOTPARALLEL:

ifneq ($(origin RELEASE_TAG),undefined)
$(error RELEASE_TAG is not accepted; set TERMPRIMS_RELEASE_TAG=vX.Y.Z)
endif
REQUIRE_RELEASE_TAG = @if [ -z "$(TERMPRIMS_RELEASE_TAG)" ]; then \
	echo "error: TERMPRIMS_RELEASE_TAG=vX.Y.Z is required" >&2; exit 1; fi

DIST_RELEASE := dist/release
DIST_PUBLISHED := dist/published
DIST_CRATES := dist/crates
NOTES_NAME := v$(strip $(VERSION))

release-check: version-check ## Package the publishable crate locally (does not publish)
	scripts/check-packages.sh

release-github-preflight: ## Verify publish-npm environment, Tag Publish Protection ruleset, and immutable releases
	scripts/release-github-preflight.sh

release-preflight: ## Pre-tag gate on a clean main synced with origin
	@source scripts/release-decernor.sh && resolve_release_decernor && echo "[ok] checker $$RELEASE_DECERNOR_BIN"
	@test -z "$$(git status --porcelain)" || { echo "error: working tree not clean"; git status --short; exit 1; }
	@for f in "$${CARGO_HOME:-$$HOME/.cargo}/credentials.toml" "$${CARGO_HOME:-$$HOME/.cargo}/credentials"; do \
		test ! -e "$$f" || { echo "error: $$f exists; the release token lives only in TERMPRIMS_CARGO_TOKEN_FILE"; exit 1; }; \
	done
	@test -z "$${CARGO_REGISTRY_TOKEN+x}$${CARGO_REGISTRIES_CRATES_IO_TOKEN+x}" || { echo "error: unset CARGO_REGISTRY_TOKEN"; exit 1; }
	@test "$$(git symbolic-ref --quiet --short HEAD)" = main || { echo "error: release from main"; exit 1; }
	git fetch --quiet origin main
	@test "$$(git rev-parse HEAD)" = "$$(git rev-parse origin/main)" || { echo "error: HEAD differs from origin/main"; exit 1; }
	scripts/release-github-preflight.sh
	$(PYTHON) -I -B scripts/release-prepare-tag-message.py --validate-commit-footer HEAD
	$(PYTHON) -I -B scripts/release-source-check.py HEAD
	$(MAKE) check release-check
	TERMPRIMS_SURFACE_SCAN_REQUIRED=1 TERMPRIMS_SURFACE_SCOPE=release PYTHON=$(PYTHON) scripts/surface-scan.sh
	@test -f "docs/releases/$(NOTES_NAME).md" || { echo "error: docs/releases/$(NOTES_NAME).md is required"; exit 1; }
	@grep -Eq '^## \[$(VERSION)\] - [0-9]{4}-[0-9]{2}-[0-9]{2}$$' CHANGELOG.md || { echo "error: CHANGELOG.md needs a dated heading: ## [$(VERSION)] - YYYY-MM-DD"; exit 1; }
	@! grep -n 'TODO' "docs/releases/$(NOTES_NAME).md" CHANGELOG.md || { echo "error: release notes and changelog must not contain TODO"; exit 1; }
	@echo "[ok] release preflight; next: make release-prepare-tag-message"

release-prepare-tag-message: ## Prepare the tag annotation message (outside the repo)
	$(REQUIRE_RELEASE_TAG)
	scripts/release-tag-operator.sh prepare-message

release-tag: ## Create the release tag, signed and local only
	$(REQUIRE_RELEASE_TAG)
	scripts/release-tag-operator.sh local-tag

release-push-tag: ## Push the verified release tag, then verify it
	$(REQUIRE_RELEASE_TAG)
	scripts/release-tag-operator.sh remote-push

release-verify-tag: ## Verify the local release tag against the committed pin
	$(REQUIRE_RELEASE_TAG)
	scripts/release-verify-tag.sh

release-verify-remote-tag: ## Verify the pushed release tag against the committed pin and GitHub
	$(REQUIRE_RELEASE_TAG)
	scripts/release-verify-published-tag.sh

release-record-anchor: ## Record the approved tag object and commit (no overwrite)
	$(REQUIRE_RELEASE_TAG)
	scripts/release-record-anchor.sh

release-export-pin: ## One time: write the public pins for review (refuses overwrite)
	scripts/release-export-pin.sh

release-validate-pin: ## Validate the committed public pins and anchors
	scripts/release-validate-pin.sh

release-insert-anchors: ## Derive the fingerprint anchors with decernor (refuses overwrite)
	scripts/release-insert-anchors.sh

release-tag-source-check: ## Verify the tagged release source is inert for Cargo
	$(REQUIRE_RELEASE_TAG)
	@commit="$$(git rev-parse --verify --quiet "refs/tags/$(TERMPRIMS_RELEASE_TAG)^{commit}")" || { echo "error: $(TERMPRIMS_RELEASE_TAG) is absent"; exit 1; }; \
	$(PYTHON) -I -B scripts/release-source-check.py "$$commit"

release-crates-fetch: ## Fetch CI crate package verification (default CRATE=termprims)
	$(REQUIRE_RELEASE_TAG)
	scripts/release-crates-fetch.sh "$(TERMPRIMS_RELEASE_TAG)" "$(CRATE)" "$(DIST_CRATES)"

release-crate-dry-run: ## Match local crate archive to CI-verified archive without uploading
	$(REQUIRE_RELEASE_TAG)
	TERMPRIMS_CRATE_RECORDS="$(abspath $(DIST_CRATES))" scripts/release-crate-publish.sh "$(CRATE)"

release-crate-publish: ## Publish crate through the release credential provider (maintainer)
	$(REQUIRE_RELEASE_TAG)
	TERMPRIMS_CRATE_RECORDS="$(abspath $(DIST_CRATES))" scripts/release-crate-publish.sh --publish "$(CRATE)"

release-crates-clean: ## Remove dist/crates
	rm -rf "$(DIST_CRATES)"

release-clean: release-crates-clean ## Remove dist/release, dist/published, their anchors, and dist/crates
	rm -rf "$(DIST_RELEASE)" "$(DIST_RELEASE).anchor" "$(DIST_PUBLISHED)" "$(DIST_PUBLISHED).anchor"

release-download: ## Fetch the exact successful tag-workflow artifacts
	$(REQUIRE_RELEASE_TAG)
	scripts/release-fetch-ci-artifacts.sh "$(TERMPRIMS_RELEASE_TAG)" "$(DIST_RELEASE)"

release-notes: ## Stage cut notes and public material from the tagged commit
	$(REQUIRE_RELEASE_TAG)
	scripts/release-stage-public.sh "$(DIST_RELEASE)"

release-checksums: ## Generate SHA256SUMS and SHA512SUMS
	$(REQUIRE_RELEASE_TAG)
	scripts/generate-checksums.sh "$(DIST_RELEASE)" "$(TERMPRIMS_RELEASE_TAG)"

release-create-draft: ## Create the draft release from the checksummed set
	$(REQUIRE_RELEASE_TAG)
	scripts/release-create-draft.sh "$(TERMPRIMS_RELEASE_TAG)" "$(DIST_RELEASE)"

release-stage: ## Clean -> download -> stage -> checksums -> draft (unsigned; inspect before signing)
	$(REQUIRE_RELEASE_TAG)
	$(MAKE) release-clean
	$(MAKE) release-download
	$(MAKE) release-notes
	$(MAKE) release-checksums
	$(MAKE) release-create-draft
	@echo "[ok] unsigned draft staged in $(DIST_RELEASE); inspect SHA256SUMS, then run: make release-sign release-upload release-publish"

release-sign: ## Sign both checksum manifests with minisign and OpenPGP
	$(REQUIRE_RELEASE_TAG)
	scripts/sign-release-assets.sh "$(TERMPRIMS_RELEASE_TAG)" "$(DIST_RELEASE)"

release-verify: ## Verify checksums, staged public material, and signatures
	$(REQUIRE_RELEASE_TAG)
	scripts/verify-checksums.sh "$(DIST_RELEASE)"
	scripts/verify-staged-public.sh "$(DIST_RELEASE)"
	scripts/verify-signatures.sh "$(DIST_RELEASE)"

release-upload: release-verify ## Upload the signed set to the draft
	scripts/upload-release-assets.sh "$(TERMPRIMS_RELEASE_TAG)" "$(DIST_RELEASE)"

release-publish: ## Promote verified draft and verify immutable published release + attestation (maintainer)
	$(REQUIRE_RELEASE_TAG)
	scripts/release-publish.sh "$(DIST_RELEASE)"

release: ## Clean -> download -> stage -> checksums -> draft -> sign -> upload
	$(REQUIRE_RELEASE_TAG)
	$(MAKE) release-stage
	$(MAKE) release-sign
	$(MAKE) release-upload
	@echo "[ok] signed draft staged; make release-publish promotes and verifies it"

release-stage-published: ## Download and verify the published GitHub release into dist/published
	$(REQUIRE_RELEASE_TAG)
	rm -rf "$(DIST_PUBLISHED)" "$(DIST_PUBLISHED).anchor"
	scripts/release-stage-published.sh "$(TERMPRIMS_RELEASE_TAG)" "$(DIST_PUBLISHED)"

release-verify-registries: ## Verify published registries serve the exact signed release bytes
	$(REQUIRE_RELEASE_TAG)
	scripts/release-verify-registries.sh "$(DIST_PUBLISHED)"
