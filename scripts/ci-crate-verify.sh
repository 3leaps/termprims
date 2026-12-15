#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Credential-free package verification of one crate, for CI: build and verify
# the crate's package (cargo package --locked) and record the SHA-256 of the
# archive that was verified.
#
# Usage: ci-crate-verify.sh CRATE OUT_DIR
set -euo pipefail

crate="${1:?crate required}"
out="${2:?output directory required}"
root="$(cd "$(dirname "$0")/.." && pwd -P)"

[[ "$out" == /* && ! -e "$out" && ! -L "$out" ]] || {
	echo 'error: OUT_DIR must be an absolute path that does not exist' >&2
	exit 1
}
out_parent="$(cd "$(dirname "$out")" && pwd -P)" || {
	echo 'error: OUT_DIR parent must exist' >&2
	exit 1
}
case "$out_parent" in "$root" | "$root"/*)
	echo 'error: OUT_DIR must be outside the checkout' >&2
	exit 1
	;;
esac
out="$out_parent/$(basename "$out")"

cd "$root"
tag="${TERMPRIMS_RELEASE_TAG:?TERMPRIMS_RELEASE_TAG required}"
version="$(tr -d ' \t\r\n' <VERSION)"
[[ "$tag" == "v$version" ]] || {
	echo "error: $tag does not match VERSION $version" >&2
	exit 1
}
grep -Fxq "$crate" config/release/publishable-crates.txt || {
	echo "error: $crate is not a published crate" >&2
	exit 1
}
commit="$(git rev-parse --verify "refs/tags/$tag^{commit}")"
[[ "$(git rev-parse HEAD)" == "$commit" ]] || {
	echo 'error: HEAD is not the release commit' >&2
	exit 1
}
[[ -z "$(git status --porcelain --untracked-files=all)" ]] || {
	echo 'error: clean checkout required' >&2
	exit 1
}

python3 -I -B scripts/release-source-check.py "$commit"
msrv="$(sed -n 's/^rust-version = "\(.*\)"/\1/p' Cargo.toml | head -1)"
[[ -n "$msrv" ]] || {
	echo 'error: rust-version not found in Cargo.toml' >&2
	exit 1
}

cargo "+$msrv" package --locked -p "$crate"
archive="target/package/$crate-$version.crate"
digest="$(sha256sum "$archive" 2>/dev/null | cut -c1-64 || shasum -a 256 "$archive" | cut -c1-64)"

mkdir "$out"
cp "$archive" "$out/"
python3 -I - "$out/$crate.identity.json" <<PY
import json, sys
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    json.dump({
        "format": "termprims-crate-verification/v0",
        "repository": "3leaps/termprims",
        "tag": "$tag",
        "object": "$(git rev-parse "refs/tags/$tag")",
        "commit": "$commit",
        "crate": "$crate",
        "version": "$version",
        "cargo": "$(cargo "+$msrv" --version)",
        "registry": "${TERMPRIMS_CRATES_REGISTRY:-crates-io}",
        "sha256": "$digest",
        "run_id": "${GITHUB_RUN_ID:-local}",
        "run_attempt": "${GITHUB_RUN_ATTEMPT:-local}",
    }, fh, indent=2, sort_keys=True)
    fh.write("\n")
PY

echo "[ok] verified $crate $version package: sha256 $digest"
