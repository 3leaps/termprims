#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Shared synthetic fixtures for the release-tooling tests. Every key is
# generated here in a temporary GPG home; no operator keyring is ever read.

fixture_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
fixture_dir="$(cd "$(mktemp -d)" && pwd -P)"
fixture_cleanup() {
	gpgconf --homedir "$fixture_dir/gpg" --kill all >/dev/null 2>&1 || true
	gpgconf --homedir "$fixture_dir/gpg-other" --kill all >/dev/null 2>&1 || true
	rm -rf "$fixture_dir"
}
trap fixture_cleanup EXIT

fixture_decernor() {
	local bin="${TERMPRIMS_DECERNOR_BIN:-}"
	if [[ -z "$bin" ]]; then
		bin="$(command -v decernor || true)"
	fi
	[[ "$bin" == /* && -x "$bin" ]] || {
		echo 'error: release tooling tests need decernor >= 0.1.8 (set TERMPRIMS_DECERNOR_BIN)' >&2
		exit 1
	}
	python3 -I -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$bin"
}

expect_fail() {
	if "$@" >"$fixture_dir/last.out" 2>&1; then
		echo "error: expected rejection: $*" >&2
		cat "$fixture_dir/last.out" >&2
		exit 1
	fi
}

expect_fail_with() {
	local pattern="$1"
	shift
	expect_fail "$@"
	grep -Eq -- "$pattern" "$fixture_dir/last.out" || {
		echo "error: rejection for '$*' did not mention: $pattern" >&2
		cat "$fixture_dir/last.out" >&2
		exit 1
	}
}

# fixture_keys <home>: primary (certify only) plus one signing subkey.
fixture_keys() {
	local home="$1" primary subkey
	mkdir -m 700 "$home"
	gpg --homedir "$home" --batch --pinentry-mode loopback --passphrase '' \
		--quick-gen-key 'Synthetic release <synthetic@example.invalid>' ed25519 cert 1d >/dev/null 2>&1
	primary="$(gpg --homedir "$home" --batch --with-colons --list-keys | awk -F: '$1=="fpr" {print $10; exit}')"
	gpg --homedir "$home" --batch --pinentry-mode loopback --passphrase '' \
		--quick-add-key "$primary" ed25519 sign 1d >/dev/null 2>&1
	subkey="$(gpg --homedir "$home" --batch --with-colons --with-subkey-fingerprint --list-keys |
		awk -F: '$1=="sub" {s=1; next} s && $1=="fpr" {print $10; exit}')"
	printf '%s %s\n' "$primary" "$subkey"
}

# fixture_minisign_pub <path> <byte>: a structurally valid synthetic public key.
fixture_minisign_pub() {
	python3 -I - "$1" "$2" <<'PY'
import base64
import pathlib
import sys
path, byte = sys.argv[1], int(sys.argv[2])
blob = b'Ed' + bytes([byte]) * 8 + bytes([byte]) * 32
pathlib.Path(path).write_text('untrusted comment: synthetic public key\n' + base64.b64encode(blob).decode() + '\n', encoding='utf-8')
PY
}

fixture_workflow_pin() {
	mkdir -p "$1/.github/workflows" "$1/config/release"
	printf '"on":\n  push:\n    tags: [v*]\npermissions:\n  contents: read\njobs: {}\n' >"$1/.github/workflows/release.yml"
	python3 -I -c 'import hashlib, pathlib, sys; p = pathlib.Path(sys.argv[1]); pathlib.Path(sys.argv[2]).write_text(f"{hashlib.sha256(p.read_bytes()).hexdigest()}  .github/workflows/release.yml\n", encoding="utf-8")' \
		"$1/.github/workflows/release.yml" "$1/config/release/release-workflow.sha256"
}

fixture_repo() {
	local repo="$1" version="$2"
	mkdir -p "$repo/scripts" "$repo/config/release" "$repo/docs/security" "$repo/docs/releases" "$repo/keys" "$repo/crates/termprims/src"
	cp "$fixture_root"/scripts/{release-common.sh,release-gh.sh,release-workflow-pin.py,release-tag-common.sh,release-decernor.sh,release-prepare-tag-message.py,release-tag-body.sh,release-tag.sh,release-verify-tag.sh,release-verify-published-tag.sh,release-source-check.py,committed_tree.py,verify-pinned-tag.sh,validate-release-anchors.sh,release-insert-anchors.sh,install-release-anchors.sh,release-validate-pin.sh,verify-public-keys.sh,verify-staged-public.sh,verify-checksums.sh,verify-signatures.sh,validate-release-assets.sh,generate-checksums.sh,release-publish.sh} "$repo/scripts/"
	cp "$fixture_root"/config/release/tagger-identity.txt "$repo/config/release/"
	cp "$fixture_root"/config/release/publishable-crates.txt "$repo/config/release/"
	printf '%s\n' "$version" >"$repo/VERSION"
	printf '[workspace]\nmembers = ["crates/termprims"]\n[workspace.package]\nversion = "%s"\nrust-version = "1.88.0"\n' "$version" >"$repo/Cargo.toml"
	printf '[package]\nname = "termprims"\nversion.workspace = true\n' >"$repo/crates/termprims/Cargo.toml"
	printf 'pub fn ok() {}\n' >"$repo/crates/termprims/src/lib.rs"
	printf '# Release v%s\n\nSynthetic notes.\n' "$version" >"$repo/docs/releases/v$version.md"
	fixture_workflow_pin "$repo"
	git -C "$repo" init -q -b main
	git -C "$repo" config user.name fixture
	git -C "$repo" config user.email fixture@example.invalid
	git -C "$repo" config commit.gpgsign false
	git -C "$repo" config tag.gpgsign false
	git -C "$repo" remote add origin https://github.com/3leaps/termprims.git
}

fixture_commit() {
	git -C "$1" add -A
	git -C "$1" commit -qm "${2:-fixture}"
}

fixture_messages() {
	local dir="$1" version="$2" tag subject
	shift 2
	mkdir -p "$dir"
	for tag in "$@"; do
		subject="$tag"
		[[ "$tag" == "v$version" ]] && subject="Release $version"
		printf '%s\n\nSynthetic release text.\n\nRole: devlead\nCo-authored-by: Model <noreply@3leaps.net>\nCommitter-of-Record: @3leapsdave\n' \
			"$subject" >"$dir/${tag//\//__}.txt"
	done
}
