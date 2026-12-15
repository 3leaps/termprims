#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Create the signed annotated release tag locally at HEAD (never pushes).
#
# Requires:
#   TERMPRIMS_PGP_KEY_ID       OpenPGP signing key/subkey id (with trailing '!' recommended)
#   TERMPRIMS_DECERNOR_BIN     absolute path to decernor >= 0.1.8
#   TERMPRIMS_YAMLPRIMS_BIN    absolute path to yamlprims CLI
#
# Optional:
#   TERMPRIMS_TAG_MESSAGE      custom tag annotation (defaults to "Release termprims vX.Y.Z")
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd -P)"
cd "$root"

die() {
	echo "error: $*" >&2
	exit 1
}

: "${TERMPRIMS_PGP_KEY_ID:?set TERMPRIMS_PGP_KEY_ID to the OpenPGP signing key id}"
: "${TERMPRIMS_DECERNOR_BIN:?set TERMPRIMS_DECERNOR_BIN to the absolute path of decernor}"
: "${TERMPRIMS_YAMLPRIMS_BIN:?set TERMPRIMS_YAMLPRIMS_BIN to the absolute path of yamlprims}"

[[ -z "$(git status --porcelain --untracked-files=all)" ]] || die 'working tree must be clean before tagging'

version="$(tr -d ' \t\r\n' <"$root/VERSION")"
[[ "$version" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] || die "invalid VERSION: $version"
tag="v$version"

[[ -z "$(git show-ref --tags "refs/tags/$tag" || true)" ]] || die "local tag $tag already exists"
[[ -z "$(git ls-remote --tags origin "refs/tags/$tag" 2>/dev/null || true)" ]] || die "remote tag $tag already exists"

"$root/scripts/release-validate-pin.sh" >/dev/null
python3 -I -B "$root/scripts/release-workflow-pin.py" verify-commit HEAD >/dev/null
python3 -I -B "$root/scripts/release-source-check.py" HEAD >/dev/null

identity="$(tr -d '\r\n' <"$root/config/release/tagger-identity.txt")"
[[ "$identity" =~ ^(.+)[[:space:]]\<([^>]+)\>$ ]] || die 'malformed config/release/tagger-identity.txt'
tagger_name="${BASH_REMATCH[1]}"
tagger_email="${BASH_REMATCH[2]}"

msg="${TERMPRIMS_TAG_MESSAGE:-Release termprims $tag}"
GIT_COMMITTER_NAME="$tagger_name" GIT_COMMITTER_EMAIL="$tagger_email" \
	git -c gpg.format=openpgp -c gpg.program=gpg -c gpg.openpgp.program=gpg \
	tag -s -a -u "$TERMPRIMS_PGP_KEY_ID" -m "$msg" "$tag" HEAD

TERMPRIMS_RELEASE_TAG="$tag" "$root/scripts/verify-pinned-tag.sh"
echo "[ok] signed tag $tag created locally at $(git rev-parse HEAD); nothing was pushed"
