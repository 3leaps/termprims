#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Verify the published release tag independent of the current main: the remote
# annotated tag object must match any expected anchor, its signature must verify
# against the public pin committed in the tagged commit (fetched into a private
# ref namespace before touching refs/tags/), and GitHub must report it verified.
set -euo pipefail
die() {
	echo "error: $*" >&2
	exit 1
}
tag="${TERMPRIMS_RELEASE_TAG:-}"
approved="${TERMPRIMS_GPG_SIGNING_FINGERPRINT:-}"
[[ "$approved" =~ ^[0-9A-F]{40}$ ]] || die 'approved primary TERMPRIMS_GPG_SIGNING_FINGERPRINT required (40 uppercase hex)'
[[ "$tag" =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] || die 'canonical TERMPRIMS_RELEASE_TAG required'
root="$(cd "$(dirname "$0")/.." && pwd -P)"
cd "$root"
# shellcheck source=scripts/release-decernor.sh
source "$root/scripts/release-decernor.sh"
resolve_release_decernor || die 'the checker is required to verify the published tags'
export RELEASE_DECERNOR_BIN
# shellcheck source=scripts/release-tag-common.sh
source "$root/scripts/release-tag-common.sh"
# shellcheck source=scripts/release-gh.sh
source "$root/scripts/release-gh.sh"
tag_origin || die 'origin must be 3leaps/termprims on GitHub'
remote_object="$(git ls-remote --exit-code origin "refs/tags/$tag" | awk '{print $1}')" || die 'remote release tag is absent'
[[ "$remote_object" =~ ^[0-9a-f]{40}$ ]] || die 'remote tag object is invalid'

expected_object="${TERMPRIMS_EXPECTED_TAG_OBJECT:-}"
expected_commit="${TERMPRIMS_EXPECTED_COMMIT:-}"
if [[ -n "$expected_object" || -n "$expected_commit" ]]; then
	[[ "$expected_object" =~ ^[0-9a-f]{40}$ && "$expected_commit" =~ ^[0-9a-f]{40}$ ]] ||
		die 'expected tag object and commit must both be 40-hex'
	[[ "$remote_object" == "$expected_object" ]] || die 'remote tag object differs from the verified anchor'
fi

staging="refs/termprims-verify/$$.$RANDOM/tags/"
cleanup_staging() { git for-each-ref --format='%(refname)' "${staging%tags/}" | while IFS= read -r ref; do git update-ref -d "$ref"; done; }
trap cleanup_staging EXIT
git fetch --quiet --no-tags origin "+refs/tags/$tag:$staging$tag"
[[ "$(git rev-parse "$staging$tag")" == "$remote_object" ]] || die 'fetched tag differs from remote tag object'
[[ "$(git cat-file -t "$remote_object")" == tag ]] || die 'annotated tag required'
commit="$(git rev-parse "$staging$tag^{}")"
[[ -z "$expected_commit" || "$commit" == "$expected_commit" ]] || die 'tagged commit differs from the verified anchor'

pinned="$(git cat-file blob "$commit:keys/expected-fingerprints.txt" 2>/dev/null | awk '$1=="gpg" {print $2}')" ||
	die 'tagged commit has no fingerprint anchors'
[[ "$pinned" == "$approved" ]] || die 'pin in the tagged commit is not the approved primary'

TERMPRIMS_RELEASE_TAG="$tag" "$root/scripts/verify-pinned-tag.sh" --published --staged-prefix "$staging" >/dev/null ||
	exit 1
tag_json="$(release_gh api "repos/3leaps/termprims/git/tags/$remote_object")" || die "GitHub tag object for $tag unavailable"
jq -e --arg tag "$tag" --arg commit "$commit" \
	'.tag == $tag and .object.type == "commit" and .object.sha == $commit and .verification.verified == true and .verification.reason == "valid"' \
	<<<"$tag_json" >/dev/null || die "GitHub does not report $tag verified"

git update-ref "refs/tags/$tag" "$remote_object"
echo "[ok] published $tag verified against the committed pin and GitHub"
if [[ -n "${TERMPRIMS_ANCHOR_OUT:-}" ]]; then
	printf 'tag=%s\nobject=%s\ncommit=%s\n' "$tag" "$remote_object" "$commit" >"$TERMPRIMS_ANCHOR_OUT"
fi
