#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Synthetic tests for decernor checker binding, pin validation, and anchor derivation/install.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd -P)"
# shellcheck source=scripts/release-test-fixture.sh
source "$root/scripts/release-test-fixture.sh"

decernor="$(fixture_decernor)"

# 1. release-decernor.sh refuses missing, relative, symlink, spoofed, and old decernor.
expect_fail_with 'TERMPRIMS_DECERNOR_BIN is required' \
	env -u TERMPRIMS_DECERNOR_BIN bash -c 'source "$1/scripts/release-decernor.sh" && resolve_release_decernor' _ "$root"

ln -s "$decernor" "$fixture_dir/decernor-link"
expect_fail_with 'not a symlink' \
	env TERMPRIMS_DECERNOR_BIN="$fixture_dir/decernor-link" \
	bash -c 'source "$1/scripts/release-decernor.sh" && resolve_release_decernor' _ "$root"

printf '#!/bin/sh\nif [ "$1" = version ] && [ "$2" = -e ]; then\nprintf "Version: 0.1.7\\nCommit: abc\\nBuild Date: 2026\\nGo Version: 1.25\\nGofulmen: v0.1\\nCrucible: v0.1\\n"\nelse\necho "decernor 0.1.7"\nfi\n' >"$fixture_dir/old-decernor"
chmod +x "$fixture_dir/old-decernor"
expect_fail_with 'decernor >= 0.1.8 required' \
	env TERMPRIMS_DECERNOR_BIN="$fixture_dir/old-decernor" \
	bash -c 'source "$1/scripts/release-decernor.sh" && resolve_release_decernor' _ "$root"

# In-repo checker executable is refused BEFORE execution (sentinel must not be created).
repo_probe="$fixture_dir/repo-decernor-check"
fixture_repo "$repo_probe" "0.1.2"
cat >"$repo_probe/fake-decernor" <<EOF
#!/bin/sh
touch "$fixture_dir/in-repo-executed"
echo "decernor 0.1.9"
EOF
chmod +x "$repo_probe/fake-decernor"
expect_fail_with 'must live outside the repository' \
	env TERMPRIMS_DECERNOR_BIN="$repo_probe/fake-decernor" \
	bash -c 'source "$1/scripts/release-decernor.sh" && resolve_release_decernor' _ "$repo_probe"
[[ ! -e "$fixture_dir/in-repo-executed" ]] || {
	echo 'error: in-repo checker was executed before rejection' >&2
	exit 1
}

# Non-git repo root (failed worktree enumeration) fails closed before execution.
nongit="$fixture_dir/nongit"
mkdir -p "$nongit/scripts"
cp "$root/scripts/release-decernor.sh" "$nongit/scripts/"
expect_fail_with 'failed to enumerate repository worktrees' \
	env TERMPRIMS_DECERNOR_BIN="$decernor" \
	bash -c 'source "$1/scripts/release-decernor.sh" && resolve_release_decernor' _ "$nongit"

# Case-insensitive filesystem identity check (when host filesystem folds case).
upper_probe="$(python3 -I -c 'import os, pathlib, sys; p = pathlib.Path(sys.argv[1]); alt = p.parent / p.name.upper(); print(alt if alt.exists() and os.path.samefile(p, alt) else "")' "$repo_probe")"
if [[ -n "$upper_probe" ]]; then
	expect_fail_with 'must live outside the repository' \
		env TERMPRIMS_DECERNOR_BIN="$upper_probe/fake-decernor" \
		bash -c 'source "$1/scripts/release-decernor.sh" && resolve_release_decernor' _ "$repo_probe"
	[[ ! -e "$fixture_dir/in-repo-executed" ]] || {
		echo 'error: case-variant in-repo checker was executed' >&2
		exit 1
	}
fi

# install-release-anchors.sh: rollback preserves pre-existing files & lock contention fails closed.
inst_stage="$fixture_dir/inst-stage"
inst_dest="$fixture_dir/inst-dest"
mkdir -p "$inst_stage" "$inst_dest"
printf 'new-txt\n' >"$inst_stage/expected-fingerprints.txt"
printf 'new-ndjson\n' >"$inst_stage/expected-fingerprints.ndjson"
printf 'existing-txt\n' >"$inst_dest/expected-fingerprints.txt"
expect_fail_with 'never overwritten' "$root/scripts/install-release-anchors.sh" "$inst_stage" "$inst_dest"
[[ "$(cat "$inst_dest/expected-fingerprints.txt")" == "existing-txt" ]] || {
	echo 'error: rollback deleted pre-existing anchor' >&2
	exit 1
}
rm -f "$inst_dest/expected-fingerprints.txt"
mkdir "$inst_dest/.install-anchors.lock"
expect_fail_with 'already in progress' "$root/scripts/install-release-anchors.sh" "$inst_stage" "$inst_dest"
rmdir "$inst_dest/.install-anchors.lock"
expect_fail "$root/scripts/install-release-anchors.sh" "$inst_stage" "$inst_dest" false
[[ ! -e "$inst_dest/expected-fingerprints.txt" && ! -e "$inst_dest/expected-fingerprints.ndjson" && ! -e "$inst_dest/.install-anchors.lock" ]] || {
	echo 'error: rollback left files or lock behind after verify failure' >&2
	exit 1
}

# 2. Pin export/validation + anchor derivation + install refusal on overwrite.
repo="$fixture_dir/repo"
fixture_repo "$repo" "0.1.2"
read -r primary subkey < <(fixture_keys "$fixture_dir/gpg")
gpg --homedir "$fixture_dir/gpg" --batch --armor --export-options export-minimal --export "${subkey}!" \
	>"$repo/docs/security/release-signing-keys.asc"
fixture_minisign_pub "$repo/docs/security/termprims-minisign.pub" 7
printf '%s\n' "$subkey" >"$repo/config/release/signing-subkey.txt"
fixture_commit "$repo" "add synthetic pins"

# Validate --pins-only before anchors exist; without --pins-only must fail.
expect_fail_with 'expected-fingerprints.txt must be committed' \
	env TERMPRIMS_DECERNOR_BIN="$decernor" "$repo/scripts/release-validate-pin.sh"
TERMPRIMS_DECERNOR_BIN="$decernor" "$repo/scripts/release-validate-pin.sh" --pins-only >/dev/null

# Derive and install anchors with release-insert-anchors.sh.
TERMPRIMS_DECERNOR_BIN="$decernor" "$repo/scripts/release-insert-anchors.sh" >/dev/null
fixture_commit "$repo" "add derived anchors"

# Re-running release-insert-anchors.sh refuses overwrite.
expect_fail_with 'anchors are never overwritten' \
	env TERMPRIMS_DECERNOR_BIN="$decernor" "$repo/scripts/release-insert-anchors.sh"

# Full pin + anchor validation passes.
TERMPRIMS_DECERNOR_BIN="$decernor" "$repo/scripts/release-validate-pin.sh" >/dev/null

# Tampered anchor text is rejected.
cp "$repo/keys/expected-fingerprints.txt" "$fixture_dir/bad.txt"
sed 's/^gpg .*/gpg 0000000000000000000000000000000000000000/' "$fixture_dir/bad.txt" >"$fixture_dir/bad2.txt"
expect_fail_with 'anchor text and records differ' \
	env TERMPRIMS_DECERNOR_BIN="$decernor" "$repo/scripts/validate-release-anchors.sh" \
	"$fixture_dir/bad2.txt" "$repo/keys/expected-fingerprints.ndjson" \
	"$repo/docs/security/release-signing-keys.asc" "$repo/docs/security/termprims-minisign.pub"

echo '[ok] release-anchors'
